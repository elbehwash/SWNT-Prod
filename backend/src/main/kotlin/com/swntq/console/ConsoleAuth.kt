package com.swntq.console

import com.swntq.common.BadRequest
import com.swntq.common.Conflict
import com.swntq.common.Forbidden
import com.swntq.common.Hashing
import com.swntq.common.NotFound
import com.swntq.common.Unauthorized
import com.swntq.common.args
import jakarta.servlet.http.HttpServletRequest
import jakarta.servlet.http.HttpServletResponse
import org.slf4j.LoggerFactory
import org.springframework.boot.ApplicationArguments
import org.springframework.boot.ApplicationRunner
import org.springframework.boot.context.properties.ConfigurationProperties
import org.springframework.context.annotation.Configuration
import org.springframework.jdbc.core.simple.JdbcClient
import org.springframework.security.core.context.SecurityContextHolder
import org.springframework.security.crypto.argon2.Argon2PasswordEncoder
import org.springframework.security.oauth2.jose.jws.MacAlgorithm
import org.springframework.security.oauth2.jwt.JwsHeader
import org.springframework.security.oauth2.jwt.Jwt
import org.springframework.security.oauth2.jwt.JwtClaimsSet
import org.springframework.security.oauth2.jwt.NimbusJwtDecoder
import org.springframework.security.oauth2.jwt.NimbusJwtEncoder
import com.nimbusds.jose.jwk.source.ImmutableSecret
import com.swntq.identity.SecurityProperties
import javax.crypto.Mac
import javax.crypto.spec.SecretKeySpec
import org.springframework.security.oauth2.jwt.JwtEncoder
import org.springframework.security.oauth2.jwt.JwtEncoderParameters
import org.springframework.security.oauth2.server.resource.authentication.JwtAuthenticationToken
import org.springframework.stereotype.Component
import org.springframework.stereotype.Service
import org.springframework.transaction.support.TransactionTemplate
import org.springframework.web.bind.annotation.GetMapping
import org.springframework.web.bind.annotation.PathVariable
import org.springframework.web.bind.annotation.PostMapping
import org.springframework.web.bind.annotation.RequestBody
import org.springframework.web.bind.annotation.RequestMapping
import org.springframework.web.bind.annotation.RestController
import org.springframework.web.servlet.HandlerInterceptor
import org.springframework.web.servlet.config.annotation.InterceptorRegistry
import org.springframework.web.servlet.config.annotation.WebMvcConfigurer
import java.sql.Timestamp
import java.time.Clock
import java.time.Duration
import java.time.Instant
import java.util.UUID

/** Console permissions, lowest first: VIEWER reads, OPERATOR runs day-to-day jobs, ADMIN changes configuration. */
enum class ConsoleRole { VIEWER, OPERATOR, ADMIN }

/** A signed-in console user, from the access token. */
data class ConsoleCaller(val adminId: UUID, val sessionId: UUID, val email: String, val role: ConsoleRole, val ip: String?) {
    fun require(min: ConsoleRole) {
        if (role < min) throw Forbidden("console_role", "This needs the ${min.name.lowercase()} role")
    }
}

@ConfigurationProperties("swntq.console")
data class ConsoleProperties(
    val accessTokenMinutes: Long = 15,
    /** A session ends after this long even if active; the user signs in again with their authenticator. */
    val sessionHours: Long = 8,
    val idleMinutes: Long = 30,
    val maxFailedLogins: Int = 5,
    val lockMinutes: Long = 15,
    /** First admin, created at start-up when there is none. The password comes from Vault and must be changed on first sign-in. */
    val bootstrapEmail: String? = null,
    val bootstrapPassword: String? = null,
)

data class LoginBody(val email: String, val password: String)
data class MfaBody(val ticket: String, val code: String)
data class EnrolBody(val ticket: String, val code: String, val newPassword: String? = null)
data class PasswordBody(val currentPassword: String, val newPassword: String)

/** Step 1 answer: a short-lived ticket for step 2, and, when not enrolled yet, the authenticator seed to scan. */
data class LoginStep(
    val ticket: String, val next: String, val totpSecret: String? = null, val totpUri: String? = null,
    val mustChangePassword: Boolean = false,
)
data class ConsoleSession(val accessToken: String, val expiresIn: Long, val me: ConsoleMe)
data class ConsoleMe(val id: UUID, val email: String, val displayName: String, val role: ConsoleRole, val sessionExpiresAt: Instant)

data class AdminUserView(
    val id: UUID, val email: String, val displayName: String, val role: ConsoleRole, val active: Boolean,
    val mfaEnrolled: Boolean, val lockedUntil: Instant?, val lastLoginAt: Instant?, val createdAt: Instant,
)
data class NewAdminUser(val email: String, val displayName: String, val role: ConsoleRole)
data class NewAdminUserResult(val user: AdminUserView, val temporaryPassword: String)
data class RoleBody(val role: ConsoleRole)

private data class AdminRow(
    val id: UUID, val email: String, val displayName: String, val role: ConsoleRole, val passwordHash: String,
    val mustChangePassword: Boolean, val totpEnc: String?, val failed: Int, val lockedUntil: Instant?, val lastStep: Long?,
    val active: Boolean, val createdAt: Instant, val lastLoginAt: Instant?,
)

@Service
class ConsoleAuthService(
    private val jdbc: JdbcClient,
    private val jwt: JwtEncoder,
    security: SecurityProperties,
    private val crypto: ConsoleCrypto,
    private val audit: AuditLog,
    private val props: ConsoleProperties,
    private val tx: TransactionTemplate,
    private val clock: Clock,
) {
    private val passwords = Argon2PasswordEncoder.defaultsForSpringSecurity_v5_8()
    /** Sign-in tickets use a key of their own, so a ticket can never pass as an access token anywhere. */
    private val ticketKey = SecretKeySpec(
        Mac.getInstance("HmacSHA256").apply { init(SecretKeySpec(security.jwtSecret.toByteArray(), "HmacSHA256")) }
            .doFinal("console-sign-in-ticket".toByteArray()),
        "HmacSHA256",
    )
    private val ticketEncoder = NimbusJwtEncoder(ImmutableSecret(ticketKey))
    private val ticketDecoder = NimbusJwtDecoder.withSecretKey(ticketKey).macAlgorithm(MacAlgorithm.HS256).build()
    private val cols = "id, email, display_name, role, password_hash, must_change_password, totp_secret_enc, failed_logins, " +
        "locked_until, last_totp_step, active, created_at, last_login_at"
    /** Burns CPU like a real check when the email is unknown, so timing does not reveal which emails exist. */
    private val dummyHash = passwords.encode("not-a-real-password-" + Hashing.randomToken())

    // ------------------------------------------------------------------ sign-in

    fun login(b: LoginBody, ip: String?): LoginStep {
        val email = b.email.trim().lowercase()
        val u = find(email)
        if (u == null || !u.active) {
            passwords.matches(b.password, dummyHash)
            audit.recordAnonymous(email, ip, "LOGIN_FAILED", "console-user:$email", mapOf("reason" to "unknown or disabled"))
            throw Unauthorized("bad_credentials", "Wrong email or password")
        }
        checkLock(u)
        if (!passwords.matches(b.password, u.passwordHash)) {
            failed(u, ip, "wrong password")
            throw Unauthorized("bad_credentials", "Wrong email or password")
        }
        return if (u.totpEnc == null) {
            // First sign-in: enrol an authenticator now. The seed is held only inside the signed, 10-minute ticket.
            val secret = Totp.newSecret()
            LoginStep(
                ticket(u.id, "enrol", Duration.ofMinutes(10), crypto.encrypt(secret, "ticket:${u.id}")),
                "ENROL", secret, Totp.uri(secret, u.email), u.mustChangePassword,
            )
        } else {
            LoginStep(ticket(u.id, "mfa", Duration.ofMinutes(5), null), "MFA", mustChangePassword = u.mustChangePassword)
        }
    }

    fun mfa(b: MfaBody, ip: String?, ua: String?): ConsoleSession {
        val (u, _) = readTicket(b.ticket, "mfa")
        checkLock(u)
        if (u.mustChangePassword) throw Forbidden("password_change_required", "Set a new password first")
        val step = Totp.verify(crypto.decrypt(u.totpEnc!!, "totp:${u.id}"), b.code.trim(), clock.instant().epochSecond)
        if (step == null || (u.lastStep != null && step <= u.lastStep)) {
            failed(u, ip, "wrong authenticator code")
            throw Unauthorized("bad_code", "Wrong or already used code")
        }
        return startSession(u, step, ip, ua)
    }

    fun enrol(b: EnrolBody, ip: String?, ua: String?): ConsoleSession {
        val (u, claims) = readTicket(b.ticket, "enrol")
        checkLock(u)
        if (u.totpEnc != null) throw Conflict("already_enrolled", "Authenticator already set up")
        val secret = crypto.decrypt(claims.getClaimAsString("seed")!!, "ticket:${u.id}")
        val step = Totp.verify(secret, b.code.trim(), clock.instant().epochSecond)
            ?: run { failed(u, ip, "wrong code at enrolment"); throw Unauthorized("bad_code", "Wrong code. Check the time on your phone and try again") }
        if (u.mustChangePassword) {
            val np = b.newPassword ?: throw BadRequest("password_change_required", "Set a new password")
            checkPolicy(np, u.email)
            jdbc.sql("UPDATE admin_user SET password_hash = ?, must_change_password = FALSE WHERE id = ?").args(passwords.encode(np), u.id).update()
        }
        jdbc.sql("UPDATE admin_user SET totp_secret_enc = ? WHERE id = ?").args(crypto.encrypt(secret, "totp:${u.id}"), u.id).update()
        audit.recordAnonymous(u.email, ip, "MFA_ENROLLED", "console-user:${u.email}")
        return startSession(find(u.email)!!, step, ip, ua)
    }

    /** New access token for a live session (the console calls this while the user is active). */
    fun refresh(c: ConsoleCaller): ConsoleSession {
        val u = find(c.email)?.takeIf { it.active } ?: throw Unauthorized("session_ended", "Please sign in again")
        val expires = jdbc.sql("SELECT expires_at FROM admin_session WHERE id = ? AND revoked_at IS NULL").args(c.sessionId)
            .query { rs, _ -> rs.getTimestamp(1).toInstant() }.optional().orElseThrow { Unauthorized("session_ended", "Please sign in again") }
        return ConsoleSession(access(u, c.sessionId, expires), props.accessTokenMinutes * 60, me(u, expires))
    }

    fun signOut(c: ConsoleCaller) {
        jdbc.sql("UPDATE admin_session SET revoked_at = now() WHERE id = ? AND revoked_at IS NULL").args(c.sessionId).update()
        audit.record(c, "SIGN_OUT", "console-user:${c.email}")
    }

    fun changePassword(c: ConsoleCaller, b: PasswordBody) {
        val u = find(c.email)!!
        if (!passwords.matches(b.currentPassword, u.passwordHash)) throw Unauthorized("bad_credentials", "Current password is wrong")
        checkPolicy(b.newPassword, u.email)
        tx.executeWithoutResult {
            jdbc.sql("UPDATE admin_user SET password_hash = ?, must_change_password = FALSE WHERE id = ?").args(passwords.encode(b.newPassword), u.id).update()
            // Other sessions end; this one stays.
            jdbc.sql("UPDATE admin_session SET revoked_at = now() WHERE admin_id = ? AND id <> ? AND revoked_at IS NULL").args(u.id, c.sessionId).update()
            audit.record(c, "PASSWORD_CHANGED", "console-user:${u.email}")
        }
    }

    fun meOf(c: ConsoleCaller): ConsoleMe {
        val expires = jdbc.sql("SELECT expires_at FROM admin_session WHERE id = ?").args(c.sessionId).query { rs, _ -> rs.getTimestamp(1).toInstant() }.single()!!
        return me(find(c.email)!!, expires)
    }

    /** Checked on every console request, so a sign-out, a disabled account or an idle session takes effect at once. */
    fun touch(c: ConsoleCaller): Boolean {
        val idleCutoff = Timestamp.from(clock.instant().minus(Duration.ofMinutes(props.idleMinutes)))
        return jdbc.sql(
            """UPDATE admin_session s SET last_seen_at = now() FROM admin_user u
               WHERE s.id = ? AND s.admin_id = u.id AND u.active AND s.revoked_at IS NULL AND s.expires_at > now() AND s.last_seen_at > ?""",
        ).args(c.sessionId, idleCutoff).update() == 1
    }

    // ------------------------------------------------------------------ staff accounts (ADMIN only)

    fun users(): List<AdminUserView> = jdbc.sql("SELECT $cols FROM admin_user ORDER BY email").query(::map).list().map(::view)

    fun createUser(c: ConsoleCaller, b: NewAdminUser): NewAdminUserResult {
        c.require(ConsoleRole.ADMIN)
        val email = b.email.trim().lowercase()
        if (!email.matches(Regex("^[^@\\s]+@[^@\\s]+\\.[^@\\s]+$"))) throw BadRequest("invalid_email", "Enter a valid email")
        if (b.displayName.isBlank()) throw BadRequest("name_required", "Enter a name")
        val temp = Hashing.randomToken(12)
        val id = UUID.randomUUID()
        return tx.execute {
            if (find(email) != null) throw Conflict("email_taken", "A console user with this email exists")
            jdbc.sql("INSERT INTO admin_user (id, email, display_name, role, password_hash) VALUES (?, ?, ?, ?, ?)")
                .args(id, email, b.displayName.trim().take(80), b.role.name, passwords.encode(temp)).update()
            audit.record(c, "USER_CREATED", "console-user:$email", mapOf("role" to b.role.name))
            NewAdminUserResult(view(find(email)!!), temp)
        }!!
    }

    fun setRole(c: ConsoleCaller, id: UUID, role: ConsoleRole) = adminChange(c, id, "USER_ROLE_CHANGED", mapOf("role" to role.name)) { u ->
        if (u.id == c.adminId) throw BadRequest("own_role", "Ask another admin to change your own role")
        jdbc.sql("UPDATE admin_user SET role = ? WHERE id = ?").args(role.name, id).update()
        endSessions(id)
    }

    fun setActive(c: ConsoleCaller, id: UUID, active: Boolean) =
        adminChange(c, id, if (active) "USER_ENABLED" else "USER_DISABLED", emptyMap()) { u ->
            if (u.id == c.adminId) throw BadRequest("own_account", "You cannot disable your own account")
            jdbc.sql("UPDATE admin_user SET active = ?, failed_logins = 0, locked_until = NULL WHERE id = ?").args(active, id).update()
            if (!active) endSessions(id)
        }

    /** Lost phone: the user enrols a new authenticator at next sign-in, with a new temporary password. */
    fun resetMfa(c: ConsoleCaller, id: UUID): String {
        val temp = Hashing.randomToken(12)
        adminChange(c, id, "USER_MFA_RESET", emptyMap()) { u ->
            if (u.id == c.adminId) throw BadRequest("own_account", "Ask another admin to reset your authenticator")
            jdbc.sql(
                "UPDATE admin_user SET totp_secret_enc = NULL, last_totp_step = NULL, password_hash = ?, must_change_password = TRUE, failed_logins = 0, locked_until = NULL WHERE id = ?",
            ).args(passwords.encode(temp), id).update()
            endSessions(id)
        }
        return temp
    }

    private fun adminChange(c: ConsoleCaller, id: UUID, action: String, detail: Map<String, Any?>, fn: (AdminRow) -> Unit) {
        c.require(ConsoleRole.ADMIN)
        tx.executeWithoutResult {
            val u = jdbc.sql("SELECT $cols FROM admin_user WHERE id = ?").args(id).query(::map).optional().orElseThrow { NotFound("Console user") }!!
            fn(u)
            audit.record(c, action, "console-user:${u.email}", detail)
        }
    }

    private fun endSessions(id: UUID) =
        jdbc.sql("UPDATE admin_session SET revoked_at = now() WHERE admin_id = ? AND revoked_at IS NULL").args(id).update()

    // ------------------------------------------------------------------ bootstrap

    fun bootstrap() {
        val email = props.bootstrapEmail?.trim()?.lowercase()?.takeIf { it.isNotEmpty() } ?: return
        val pw = props.bootstrapPassword ?: return
        if (jdbc.sql("SELECT COUNT(*) FROM admin_user").query(Long::class.java).single()!! > 0) return
        checkPolicy(pw, email)
        jdbc.sql("INSERT INTO admin_user (id, email, display_name, role, password_hash) VALUES (?, ?, 'First admin', 'ADMIN', ?) ON CONFLICT DO NOTHING")
            .args(UUID.randomUUID(), email, passwords.encode(pw)).update()
        audit.recordAnonymous(email, null, "USER_BOOTSTRAPPED", "console-user:$email")
        LoggerFactory.getLogger(javaClass).info("Created the first console admin {}; set up the authenticator at first sign-in", email)
    }

    // ------------------------------------------------------------------ helpers

    private fun startSession(u: AdminRow, step: Long, ip: String?, ua: String?): ConsoleSession {
        val sid = UUID.randomUUID()
        val expires = clock.instant().plus(Duration.ofHours(props.sessionHours))
        tx.executeWithoutResult {
            jdbc.sql("UPDATE admin_user SET failed_logins = 0, locked_until = NULL, last_totp_step = ?, last_login_at = now() WHERE id = ?").args(step, u.id).update()
            jdbc.sql("INSERT INTO admin_session (id, admin_id, expires_at, ip, user_agent) VALUES (?, ?, ?, ?, ?)")
                .args(sid, u.id, Timestamp.from(expires), ip, ua?.take(200)).update()
            audit.recordAnonymous(u.email, ip, "SIGN_IN", "console-user:${u.email}")
        }
        return ConsoleSession(access(u, sid, expires), props.accessTokenMinutes * 60, me(u, expires))
    }

    private fun access(u: AdminRow, sid: UUID, sessionExpires: Instant): String {
        val now = clock.instant()
        val exp = minOf(now.plus(Duration.ofMinutes(props.accessTokenMinutes)), sessionExpires)
        val claims = JwtClaimsSet.builder().issuer("swntq").audience(listOf("console")).subject(u.id.toString())
            .issuedAt(now).expiresAt(exp).claim("role", "ADMIN").claim("crole", u.role.name).claim("did", sid.toString())
            .claim("email", u.email).build()
        return jwt.encode(JwtEncoderParameters.from(JwsHeader.with(MacAlgorithm.HS256).build(), claims)).tokenValue
    }

    private fun ticket(id: UUID, stage: String, ttl: Duration, seed: String?): String {
        val now = clock.instant()
        val b = JwtClaimsSet.builder().issuer("swntq").audience(listOf("console-$stage")).subject(id.toString())
            .issuedAt(now).expiresAt(now.plus(ttl)).claim("stage", stage)
        seed?.let { b.claim("seed", it) }
        return ticketEncoder.encode(JwtEncoderParameters.from(JwsHeader.with(MacAlgorithm.HS256).build(), b.build())).tokenValue
    }

    private fun readTicket(t: String, stage: String): Pair<AdminRow, Jwt> {
        val claims = runCatching { ticketDecoder.decode(t) }.getOrNull()
            ?.takeIf { it.getClaimAsString("stage") == stage && it.audience?.contains("console-$stage") == true }
            ?: throw Unauthorized("ticket_expired", "Sign-in timed out. Start again")
        val u = jdbc.sql("SELECT $cols FROM admin_user WHERE id = ?").args(UUID.fromString(claims.subject)).query(::map).optional().orElse(null)
            ?.takeIf { it.active } ?: throw Unauthorized("ticket_expired", "Sign-in timed out. Start again")
        return u to claims
    }

    private fun checkLock(u: AdminRow) {
        if (u.lockedUntil != null && u.lockedUntil.isAfter(clock.instant())) {
            throw Unauthorized("locked", "Too many failed attempts. Try again after ${props.lockMinutes} minutes")
        }
    }

    private fun failed(u: AdminRow, ip: String?, reason: String) {
        val n = u.failed + 1
        val lock = if (n >= props.maxFailedLogins) Timestamp.from(clock.instant().plus(Duration.ofMinutes(props.lockMinutes))) else null
        tx.executeWithoutResult {
            jdbc.sql("UPDATE admin_user SET failed_logins = ?, locked_until = ? WHERE id = ?").args(if (lock != null) 0 else n, lock, u.id).update()
            audit.recordAnonymous(u.email, ip, if (lock != null) "ACCOUNT_LOCKED" else "LOGIN_FAILED", "console-user:${u.email}", mapOf("reason" to reason))
        }
    }

    private fun checkPolicy(pw: String, email: String) {
        if (pw.length < 12) throw BadRequest("weak_password", "Use at least 12 characters")
        if (pw.lowercase().contains(email.substringBefore('@'))) throw BadRequest("weak_password", "Do not use your email in the password")
        if (pw.toSet().size < 6) throw BadRequest("weak_password", "Use a less repetitive password")
    }

    private fun find(email: String): AdminRow? =
        jdbc.sql("SELECT $cols FROM admin_user WHERE email = ?").args(email.trim().lowercase()).query(::map).optional().orElse(null)

    private fun me(u: AdminRow, expires: Instant) = ConsoleMe(u.id, u.email, u.displayName, u.role, expires)
    private fun view(u: AdminRow) = AdminUserView(u.id, u.email, u.displayName, u.role, u.active, u.totpEnc != null, u.lockedUntil, u.lastLoginAt, u.createdAt)

    private fun map(rs: java.sql.ResultSet, @Suppress("UNUSED_PARAMETER") n: Int) = AdminRow(
        rs.getObject(1, UUID::class.java), rs.getString(2), rs.getString(3), ConsoleRole.valueOf(rs.getString(4)), rs.getString(5),
        rs.getBoolean(6), rs.getString(7), rs.getInt(8), rs.getTimestamp(9)?.toInstant(), rs.getObject(10) as Long?, rs.getBoolean(11),
        rs.getTimestamp(12).toInstant(), rs.getTimestamp(13)?.toInstant(),
    )
}

@Component
class ConsoleBootstrap(private val auth: ConsoleAuthService) : ApplicationRunner {
    override fun run(args: ApplicationArguments) = auth.bootstrap()
}

/** The current console user. Only valid under the console paths (/v1/admin and /v1/console-auth), enforced by the security chain. */
fun consoleCaller(req: HttpServletRequest): ConsoleCaller {
    val token = (SecurityContextHolder.getContext().authentication as? JwtAuthenticationToken)?.token
        ?: throw Unauthorized("not_signed_in", "Please sign in")
    val crole = token.getClaimAsString("crole") ?: throw Forbidden("console_only", "Console sign-in required")
    return ConsoleCaller(
        UUID.fromString(token.subject), UUID.fromString(token.getClaimAsString("did")), token.getClaimAsString("email") ?: "",
        ConsoleRole.valueOf(crole), clientIp(req),
    )
}

/** The client's address as Tomcat resolved it from X-Forwarded-For (right to left, trusted proxies only). Never read the header here: its left end is whatever the client sent. */
fun clientIp(req: HttpServletRequest): String? = req.remoteAddr?.take(64)

/** Ends console requests whose session was signed out, disabled or idle, even if the access token has not expired. */
@Configuration
class ConsoleSessionCheck(private val auth: ConsoleAuthService) : WebMvcConfigurer {
    override fun addInterceptors(registry: InterceptorRegistry) {
        registry.addInterceptor(object : HandlerInterceptor {
            override fun preHandle(request: HttpServletRequest, response: HttpServletResponse, handler: Any): Boolean {
                if (!auth.touch(consoleCaller(request))) throw Unauthorized("session_ended", "Your session ended. Please sign in again")
                return true
            }
        }).addPathPatterns("/v1/admin/**", "/v1/console-auth/**").excludePathPatterns("/v1/console-auth/login", "/v1/console-auth/mfa", "/v1/console-auth/enrol")
    }
}

@RestController
@RequestMapping("/v1/console-auth")
class ConsoleAuthController(private val auth: ConsoleAuthService) {
    @PostMapping("/login") fun login(@RequestBody b: LoginBody, req: HttpServletRequest) = auth.login(b, clientIp(req))
    @PostMapping("/mfa") fun mfa(@RequestBody b: MfaBody, req: HttpServletRequest) = auth.mfa(b, clientIp(req), req.getHeader("User-Agent"))
    @PostMapping("/enrol") fun enrol(@RequestBody b: EnrolBody, req: HttpServletRequest) = auth.enrol(b, clientIp(req), req.getHeader("User-Agent"))
    @PostMapping("/refresh") fun refresh(req: HttpServletRequest) = auth.refresh(consoleCaller(req))
    @PostMapping("/sign-out") fun signOut(req: HttpServletRequest) = auth.signOut(consoleCaller(req))
    @PostMapping("/password") fun password(@RequestBody b: PasswordBody, req: HttpServletRequest) = auth.changePassword(consoleCaller(req), b)
    @GetMapping("/me") fun me(req: HttpServletRequest) = auth.meOf(consoleCaller(req))
}

@RestController
@RequestMapping("/v1/admin/console-users")
class ConsoleUsersController(private val auth: ConsoleAuthService) {
    @GetMapping fun list() = auth.users()
    @PostMapping fun create(@RequestBody b: NewAdminUser, req: HttpServletRequest) = auth.createUser(consoleCaller(req), b)
    @PostMapping("/{id}/role") fun role(@PathVariable id: UUID, @RequestBody b: RoleBody, req: HttpServletRequest) = auth.setRole(consoleCaller(req), id, b.role)
    @PostMapping("/{id}/disable") fun disable(@PathVariable id: UUID, req: HttpServletRequest) = auth.setActive(consoleCaller(req), id, false)
    @PostMapping("/{id}/enable") fun enable(@PathVariable id: UUID, req: HttpServletRequest) = auth.setActive(consoleCaller(req), id, true)
    @PostMapping("/{id}/reset-mfa") fun resetMfa(@PathVariable id: UUID, req: HttpServletRequest) = mapOf("temporaryPassword" to auth.resetMfa(consoleCaller(req), id))
}
