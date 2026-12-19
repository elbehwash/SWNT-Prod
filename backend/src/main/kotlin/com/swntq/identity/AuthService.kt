package com.swntq.identity

import com.swntq.common.args
import com.swntq.common.BadRequest
import com.swntq.common.Forbidden
import com.swntq.common.Hashing
import com.swntq.common.Unauthorized
import com.swntq.ledger.AccountType
import com.swntq.ledger.LedgerService
import com.swntq.ledger.OwnerType
import org.slf4j.LoggerFactory
import org.springframework.jdbc.core.simple.JdbcClient
import org.springframework.security.crypto.argon2.Argon2PasswordEncoder
import org.springframework.security.oauth2.jose.jws.MacAlgorithm
import org.springframework.security.oauth2.jwt.JwsHeader
import org.springframework.security.oauth2.jwt.JwtClaimsSet
import org.springframework.security.oauth2.jwt.JwtEncoder
import org.springframework.security.oauth2.jwt.JwtEncoderParameters
import org.springframework.stereotype.Service
import org.springframework.transaction.annotation.Transactional
import org.springframework.transaction.support.TransactionTemplate
import java.security.KeyFactory
import java.security.spec.X509EncodedKeySpec
import java.sql.Timestamp
import java.time.Clock
import java.time.Duration
import java.util.Base64
import java.util.UUID

data class OtpRequested(val expiresInSeconds: Long, val devCode: String?)

data class Session(
    val accessToken: String, val refreshToken: String, val expiresInSeconds: Long,
    val userId: UUID, val deviceId: UUID, val role: Role, val hasPin: Boolean,
)

@Service
class AuthService(
    private val jdbc: JdbcClient,
    private val users: UserRepository,
    private val sms: SmsSender,
    private val jwt: JwtEncoder,
    private val props: SecurityProperties,
    private val ledger: LedgerService,
    private val tx: TransactionTemplate,
    private val clock: Clock,
) {
    private val log = LoggerFactory.getLogger(javaClass)
    private val argon = Argon2PasswordEncoder.defaultsForSpringSecurity_v5_8()
    private val otpTtl = Duration.ofMinutes(5)
    // Six digits are few: keyed with the pepper so a copy of otp_challenge does not give away live codes.
    private fun otpHash(phone: String, code: String) = Hashing.hmacSha256Hex(props.lookupPepper, "otp:$phone:$code")

    // ------------------------------------------------------------------ OTP sign-in

    @Transactional
    fun requestOtp(rawPhone: String): OtpRequested {
        val phone = Phone.normalize(rawPhone)
        val code = Hashing.randomDigits(6)
        jdbc.sql(
            """INSERT INTO otp_challenge (phone, code_hash, attempts, expires_at) VALUES (?, ?, 0, ?)
               ON CONFLICT (phone) DO UPDATE SET code_hash = EXCLUDED.code_hash, attempts = 0, expires_at = EXCLUDED.expires_at""",
        ).args(phone, otpHash(phone, code), Timestamp.from(clock.instant().plus(otpTtl))).update()
        sms.send(phone, "SWNTQ code: $code. Do not share it with anyone.")
        return OtpRequested(otpTtl.seconds, if (props.otpDevEcho) code else null)
    }

    fun verifyOtp(rawPhone: String, code: String, role: Role, devicePublicKey: String, deviceName: String?): Session {
        if (role == Role.ADMIN) throw Forbidden("role_not_allowed", "Admin accounts cannot sign in here")
        val phone = Phone.normalize(rawPhone)
        validatePublicKey(devicePublicKey)

        val ok = tx.execute {
            val row = jdbc.sql("SELECT code_hash, attempts, expires_at FROM otp_challenge WHERE phone = ? FOR UPDATE")
                .param(phone).query { rs, _ -> Triple(rs.getString(1), rs.getInt(2), rs.getTimestamp(3).toInstant()) }
                .optional().orElse(null) ?: return@execute false
            if (row.second >= 5 || row.third.isBefore(clock.instant())) return@execute false
            if (!Hashing.safeEquals(row.first, otpHash(phone, code))) {
                jdbc.sql("UPDATE otp_challenge SET attempts = attempts + 1 WHERE phone = ?").param(phone).update()
                return@execute false
            }
            jdbc.sql("DELETE FROM otp_challenge WHERE phone = ?").param(phone).update()
            true
        }!!
        if (!ok) throw Unauthorized("invalid_otp", "The code is wrong or expired")

        val user = users.findByPhone(phone, role) ?: onboard(phone, role)
        val deviceId = UUID.randomUUID()
        jdbc.sql("INSERT INTO device (id, user_id, name, public_key) VALUES (?, ?, ?, ?)")
            .args(deviceId, user.id, deviceName?.take(80), devicePublicKey).update()
        return issue(user, deviceId)
    }

    private fun onboard(phone: String, role: Role): User {
        val user = users.insert(phone, role)
        if (role == Role.CUSTOMER) {
            ledger.ensureAccount(OwnerType.CUSTOMER, user.id, AccountType.WALLET)
        }
        return users.find(user.id)!!
    }

    // ------------------------------------------------------------------ tokens

    fun refresh(refreshToken: String): Session {
        val hash = Hashing.sha256Hex(refreshToken)
        val (userId, deviceId) = tx.execute {
            val row = jdbc.sql(
                """SELECT r.user_id, r.device_id FROM refresh_token r JOIN device d ON d.id = r.device_id
                   WHERE r.token_hash = ? AND NOT r.revoked AND r.expires_at > now() AND d.active FOR UPDATE OF r""",
            ).param(hash).query { rs, _ -> rs.getObject(1, UUID::class.java) to rs.getObject(2, UUID::class.java) }
                .optional().orElse(null) ?: return@execute null
            jdbc.sql("UPDATE refresh_token SET revoked = TRUE, revoked_at = now() WHERE token_hash = ?").param(hash).update() // rotation
            jdbc.sql("UPDATE device SET last_seen_at = now() WHERE id = ?").param(row.second).update()
            row
        } ?: run {
            // A refresh token used up more than a minute ago: someone holds a copy. Sign that device out everywhere.
            val reused = jdbc.sql("SELECT device_id FROM refresh_token WHERE token_hash = ? AND revoked AND revoked_at < now() - INTERVAL '1 minute'").param(hash)
                .query(UUID::class.java).optional().orElse(null)
            if (reused != null) {
                log.warn("Refresh token reused for device {}: signing it out", reused)
                jdbc.sql("UPDATE device SET active = FALSE, revoked_reason = 'REFRESH_TOKEN_REUSED' WHERE id = ? AND active").param(reused).update()
                jdbc.sql("UPDATE refresh_token SET revoked = TRUE WHERE device_id = ?").param(reused).update()
            }
            throw Unauthorized("invalid_refresh", "Please sign in again")
        }
        return issue(users.find(userId)!!, deviceId)
    }

    private fun issue(user: User, deviceId: UUID): Session {
        val now = clock.instant()
        val ttl = Duration.ofMinutes(props.accessTokenMinutes)
        val claims = JwtClaimsSet.builder()
            .issuer("swntq").subject(user.id.toString()).issuedAt(now).expiresAt(now.plus(ttl))
            .claim("role", user.role.name).claim("did", deviceId.toString()).build()
        val access = jwt.encode(JwtEncoderParameters.from(JwsHeader.with(MacAlgorithm.HS256).build(), claims)).tokenValue
        val refresh = Hashing.randomToken()
        jdbc.sql("INSERT INTO refresh_token (token_hash, user_id, device_id, expires_at) VALUES (?, ?, ?, ?)")
            .args(Hashing.sha256Hex(refresh), user.id, deviceId, Timestamp.from(now.plus(Duration.ofDays(props.refreshTokenDays))))
            .update()
        return Session(access, refresh, ttl.seconds, user.id, deviceId, user.role, user.pinHash != null)
    }

    fun signOut(caller: Caller) {
        jdbc.sql("UPDATE device SET active = FALSE WHERE id = ? AND user_id = ?").args(caller.deviceId, caller.userId).update()
        jdbc.sql("UPDATE refresh_token SET revoked = TRUE WHERE device_id = ?").param(caller.deviceId).update()
    }

    // ------------------------------------------------------------------ PIN

    fun setPin(caller: Caller, pin: String, currentPin: String?) {
        if (!pin.matches(Regex("^\\d{6}$"))) throw BadRequest("invalid_pin", "PIN must be 6 digits")
        if (pin.toSet().size == 1 || "0123456789".contains(pin) || "9876543210".contains(pin)) {
            throw BadRequest("weak_pin", "Choose a PIN that is not a repeated or sequential number")
        }
        val user = users.find(caller.userId)!!
        if (user.pinHash != null) verifyPin(caller.userId, currentPin ?: "")
        users.setPin(caller.userId, argon.encode(pin)!!)
    }

    /** Checks the PIN with lockout after 5 wrong tries. Runs in its own transaction so failures always count. */
    fun verifyPin(userId: UUID, pin: String) {
        val user = users.find(userId)!!
        val now = clock.instant()
        if (user.pinHash == null) throw Forbidden("pin_not_set", "Set a PIN first")
        if (user.pinLockedUntil?.isAfter(now) == true) throw Forbidden("pin_locked", "Too many wrong PINs. Try again later")
        if (argon.matches(pin, user.pinHash)) {
            if (user.pinFailed > 0) users.pinFailed(userId, 0, null)
            return
        }
        val failed = user.pinFailed + 1
        users.pinFailed(userId, if (failed >= 5) 0 else failed, if (failed >= 5) now.plus(Duration.ofMinutes(30)) else null)
        throw Forbidden("wrong_pin", "Wrong PIN")
    }

    fun devicePublicKey(caller: Caller): String =
        jdbc.sql("SELECT public_key FROM device WHERE id = ? AND user_id = ? AND active")
            .args(caller.deviceId, caller.userId).query(String::class.java).optional()
            .orElseThrow { Unauthorized("device_revoked", "This device is signed out") }

    private fun validatePublicKey(b64: String) {
        try {
            val key = KeyFactory.getInstance("EC").generatePublic(X509EncodedKeySpec(Base64.getDecoder().decode(b64)))
            require(key.algorithm == "EC")
        } catch (e: Exception) {
            throw BadRequest("invalid_device_key", "Device public key must be a base64 X.509 EC P-256 key")
        }
    }
}
