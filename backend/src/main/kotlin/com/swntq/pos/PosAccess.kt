package com.swntq.pos

import com.swntq.common.BadRequest
import com.swntq.common.Conflict
import com.swntq.common.Forbidden
import com.swntq.common.Hashing
import com.swntq.common.NotFound
import com.swntq.common.Unauthorized
import com.swntq.common.args
import com.swntq.identity.SecurityProperties
import com.swntq.merchant.Merchant
import com.swntq.merchant.MerchantService
import org.springframework.jdbc.core.simple.JdbcClient
import org.springframework.security.crypto.argon2.Argon2PasswordEncoder
import org.springframework.stereotype.Service
import org.springframework.transaction.annotation.Propagation
import org.springframework.transaction.annotation.Transactional
import tools.jackson.databind.ObjectMapper
import java.sql.Timestamp
import java.time.Clock
import java.time.Duration
import java.util.UUID
import javax.crypto.Mac
import javax.crypto.spec.SecretKeySpec

/** Staff roles, lowest to highest. ID-07: what each may do is checked on the server, not only hidden in the app. */
enum class StaffRole(val rank: Int) { KITCHEN(0), WAITER(1), CASHIER(2), MANAGER(3), OWNER(4) }

/** [bookable]: takes appointments (services: the barber, the stylist). */
data class Staff(val id: UUID, val merchantId: UUID, val name: String, val role: StaffRole, val active: Boolean, val hasPin: Boolean, val bookable: Boolean = false)

/** Who is acting: the merchant account plus the staff member signed in on the device (the owner when nobody is). */
data class PosActor(val merchant: Merchant, val staff: Staff) {
    val merchantId: UUID get() = merchant.id
    fun atLeast(role: StaffRole) = staff.role.rank >= role.rank
}

/** A manager's PIN typed on the cashier's device to allow one action (void, refund, large discount, cash out). */
data class Approval(val staffId: UUID, val pin: String)

@Service
class PosAccess(
    private val jdbc: JdbcClient,
    private val merchants: MerchantService,
    private val audit: PosAudit,
    security: SecurityProperties,
    private val clock: Clock,
) {
    private val argon = Argon2PasswordEncoder.defaultsForSpringSecurity_v5_8()
    private val tokenKey = SecretKeySpec(Hashing.sha256(("pos-staff:" + security.jwtSecret).toByteArray()), "HmacSHA256")

    /** Resolves the actor for a request from the merchant's session and the optional X-Staff-Token header. */
    fun actor(ownerUserId: UUID, staffToken: String?): PosActor {
        val merchant = merchants.requireByOwner(ownerUserId)
        ensureSetup(merchant)
        val staff = if (staffToken.isNullOrBlank()) owner(merchant.id) else staffFromToken(merchant.id, staffToken)
        if (!staff.active) throw Unauthorized("staff_inactive", "This staff member is no longer active")
        return PosActor(merchant, staff)
    }

    fun require(actor: PosActor, role: StaffRole) {
        if (!actor.atLeast(role)) throw Forbidden("role_required", "Only a ${role.name.lowercase()} or above can do this")
    }

    /**
     * Allows an action that needs [role]: either the actor has it, or a staff member who has it typed their PIN.
     * Returns who approved (the actor or the approver).
     */
    fun approve(actor: PosActor, role: StaffRole, approval: Approval?, what: String): Staff {
        if (actor.atLeast(role)) return actor.staff
        if (approval == null) throw Forbidden("approval_required", "A manager must approve: $what")
        val approver = staff(actor.merchantId, approval.staffId) ?: throw Forbidden("approval_required", "Unknown approver")
        if (approver.role.rank < role.rank || !approver.active) throw Forbidden("approval_required", "${approver.name} cannot approve this")
        verifyPin(approver.id, approval.pin)
        audit.log(actor, "APPROVAL", "staff", approver.id.toString(), mapOf("approver" to approver.name, "for" to what))
        return approver
    }

    // ------------------------------------------------------------------ staff

    fun list(merchantId: UUID): List<Staff> =
        jdbc.sql("SELECT id, merchant_id, name, role, active, pin_hash, bookable FROM pos_staff WHERE merchant_id = ? ORDER BY role DESC, name")
            .param(merchantId).query { rs, _ -> map(rs) }.list()

    fun staff(merchantId: UUID, id: UUID): Staff? =
        jdbc.sql("SELECT id, merchant_id, name, role, active, pin_hash, bookable FROM pos_staff WHERE merchant_id = ? AND id = ?")
            .args(merchantId, id).query { rs, _ -> map(rs) }.optional().orElse(null)

    fun owner(merchantId: UUID): Staff =
        jdbc.sql("SELECT id, merchant_id, name, role, active, pin_hash, bookable FROM pos_staff WHERE merchant_id = ? AND role = 'OWNER' ORDER BY created_at LIMIT 1")
            .param(merchantId).query { rs, _ -> map(rs) }.single()

    @Transactional
    fun create(actor: PosActor, name: String, role: StaffRole, pin: String?, bookable: Boolean = false): Staff {
        require(actor, StaffRole.MANAGER)
        if (role.rank >= StaffRole.MANAGER.rank && !actor.atLeast(StaffRole.OWNER)) {
            throw Forbidden("role_required", "Only the owner can add managers")
        }
        if (name.isBlank() || name.length > 80) throw BadRequest("invalid_name", "Enter a name up to 80 characters")
        // No PIN: the person can take bookings but cannot sign in on the POS until a manager sets one.
        if (pin != null) checkPin(pin)
        val id = UUID.randomUUID()
        jdbc.sql("INSERT INTO pos_staff (id, merchant_id, name, role, pin_hash, bookable) VALUES (?, ?, ?, ?, ?, ?)")
            .args(id, actor.merchantId, name.trim(), role.name, pin?.let { argon.encode(it) } ?: "", bookable).update()
        audit.log(actor, "STAFF_ADDED", "staff", id.toString(), mapOf("name" to name.trim(), "role" to role.name, "bookable" to bookable))
        return staff(actor.merchantId, id)!!
    }

    @Transactional
    fun update(actor: PosActor, id: UUID, name: String?, role: StaffRole?, pin: String?, active: Boolean?, bookable: Boolean? = null): Staff {
        val s = staff(actor.merchantId, id) ?: throw NotFound("Staff member")
        val self = s.id == actor.staff.id
        if (!self) require(actor, StaffRole.MANAGER)
        if ((s.role.rank >= StaffRole.MANAGER.rank || (role?.rank ?: 0) >= StaffRole.MANAGER.rank) && !actor.atLeast(StaffRole.OWNER) && !self) {
            throw Forbidden("role_required", "Only the owner can change managers")
        }
        if (s.role == StaffRole.OWNER && (role != null && role != StaffRole.OWNER || active == false)) {
            throw Conflict("owner_required", "The owner cannot be removed or demoted")
        }
        if (self && role != null && role != s.role) throw Forbidden("role_required", "You cannot change your own role")
        if (pin != null) checkPin(pin)
        jdbc.sql(
            """UPDATE pos_staff SET name = COALESCE(?, name), role = COALESCE(?, role), active = COALESCE(?, active),
               pin_hash = COALESCE(?, pin_hash), pin_failed = CASE WHEN ? THEN 0 ELSE pin_failed END,
               locked_until = CASE WHEN ? THEN NULL ELSE locked_until END, bookable = COALESCE(?, bookable) WHERE id = ?""",
        ).args(name?.trim(), role?.name, active, pin?.let { argon.encode(it) }, pin != null, pin != null, bookable, id).update()
        audit.log(actor, "STAFF_CHANGED", "staff", id.toString(),
            mapOf("name" to name, "role" to role?.name, "active" to active, "pinChanged" to (pin != null), "bookable" to bookable).filterValues { it != null })
        return staff(actor.merchantId, id)!!
    }

    /** Signs a staff member in on a shared device. The token lasts one working shift. */
    fun unlock(merchantId: UUID, staffId: UUID, pin: String): Pair<String, Staff> {
        val s = staff(merchantId, staffId)?.takeIf { it.active } ?: throw NotFound("Staff member")
        if (!s.hasPin) throw Forbidden("pin_not_set", "Set a POS PIN for ${s.name} first")
        verifyPin(s.id, pin)
        val exp = clock.instant().plus(Duration.ofHours(14)).epochSecond
        val body = "${s.id}.$merchantId.$exp"
        return "$body.${sign(body)}" to s
    }

    /** PIN check with lockout after 5 wrong tries; its own transaction so wrong tries always count. */
    @Transactional(propagation = Propagation.REQUIRES_NEW)
    fun verifyPin(staffId: UUID, pin: String) {
        val row = jdbc.sql("SELECT pin_hash, pin_failed, locked_until FROM pos_staff WHERE id = ? FOR UPDATE").param(staffId)
            .query { rs, _ -> Triple(rs.getString(1), rs.getInt(2), rs.getTimestamp(3)?.toInstant()) }.single()
        val now = clock.instant()
        if (row.third?.isAfter(now) == true) throw Forbidden("pin_locked", "Too many wrong PINs. Try again in 15 minutes")
        if (row.first.isNotEmpty() && argon.matches(pin, row.first)) {
            if (row.second > 0) jdbc.sql("UPDATE pos_staff SET pin_failed = 0 WHERE id = ?").param(staffId).update()
            return
        }
        val failed = row.second + 1
        jdbc.sql("UPDATE pos_staff SET pin_failed = ?, locked_until = ? WHERE id = ?")
            .args(if (failed >= 5) 0 else failed, if (failed >= 5) Timestamp.from(now.plus(Duration.ofMinutes(15))) else null, staffId).update()
        throw Forbidden("wrong_pin", "Wrong PIN")
    }

    private fun staffFromToken(merchantId: UUID, token: String): Staff {
        val parts = token.split(".")
        if (parts.size != 4) throw Unauthorized("staff_signed_out", "Sign in with your PIN again")
        val body = parts.take(3).joinToString(".")
        if (!Hashing.safeEquals(sign(body), parts[3])) throw Unauthorized("staff_signed_out", "Sign in with your PIN again")
        if (parts[1] != merchantId.toString() || parts[2].toLong() < clock.instant().epochSecond) {
            throw Unauthorized("staff_signed_out", "Sign in with your PIN again")
        }
        return staff(merchantId, UUID.fromString(parts[0])) ?: throw Unauthorized("staff_signed_out", "Sign in with your PIN again")
    }

    private fun sign(body: String): String {
        val mac = Mac.getInstance("HmacSHA256").apply { init(tokenKey) }
        return java.util.Base64.getUrlEncoder().withoutPadding().encodeToString(mac.doFinal(body.toByteArray()))
    }

    private fun checkPin(pin: String) {
        if (!Regex("^\\d{4,6}$").matches(pin)) throw BadRequest("weak_pin", "The POS PIN is 4 to 6 digits")
        if (pin.toSet().size == 1 || "0123456789".contains(pin) || "9876543210".contains(pin)) {
            throw BadRequest("weak_pin", "Choose a PIN that is not repeated or sequential")
        }
    }

    /** First POS use: an owner staff record (no PIN until set), settings and counters. */
    fun ensureSetup(m: Merchant) {
        // The business type chosen at sign-up sets up the register: tables for restaurants, a kitchen screen for food, a calendar for services.
        val type = m.category.takeIf { it in CatalogService.BUSINESS_TYPES } ?: "OTHER"
        jdbc.sql(
            """INSERT INTO pos_settings (merchant_id, business_type, use_tables, use_kitchen, use_appointments) VALUES (?, ?, ?, ?, ?)
               ON CONFLICT DO NOTHING""",
        ).args(m.id, type, type == "RESTAURANT", type in setOf("RESTAURANT", "CAFE"), type == "SERVICES").update()
        val hasOwner = jdbc.sql("SELECT COUNT(*) FROM pos_staff WHERE merchant_id = ? AND role = 'OWNER'").param(m.id)
            .query(Int::class.java).single()!! > 0
        if (!hasOwner) {
            jdbc.sql("INSERT INTO pos_staff (id, merchant_id, name, role, pin_hash) VALUES (?, ?, ?, 'OWNER', '')")
                .args(UUID.randomUUID(), m.id, "Owner").update()
        }
    }

    private fun map(rs: java.sql.ResultSet) = Staff(
        rs.getObject(1, UUID::class.java), rs.getObject(2, UUID::class.java), rs.getString(3),
        StaffRole.valueOf(rs.getString(4)), rs.getBoolean(5), !rs.getString(6).isNullOrEmpty(), rs.getBoolean(7),
    )
}

/**
 * SYS-02: append-only, hash-chained audit trail per merchant. Who did what, when; nothing financial is deleted.
 * The chain is verified by [verify]; database triggers refuse UPDATE and DELETE.
 */
@Service
class PosAudit(private val jdbc: JdbcClient, private val json: ObjectMapper, private val clock: Clock) {

    @Transactional(propagation = Propagation.REQUIRED)
    fun log(actor: PosActor?, action: String, entity: String, entityId: String?, data: Map<String, Any?> = emptyMap(), merchantId: UUID? = null) {
        val mid = merchantId ?: actor!!.merchantId
        // Serialize writers per merchant so the chain has one order.
        jdbc.sql("SELECT pg_advisory_xact_lock(hashtext(?))").param("pos_audit:$mid").query { _, _ -> 1 }.list()
        val prev = jdbc.sql("SELECT hash FROM pos_audit WHERE merchant_id = ? ORDER BY id DESC LIMIT 1").param(mid)
            .query(String::class.java).optional().orElse("0".repeat(64))
        val payload = canonical(data)
        val at = clock.instant()
        val hash = Hashing.sha256Hex("$prev|$mid|${actor?.staff?.id}|$action|$entity|$entityId|$payload|${at.toEpochMilli()}")
        jdbc.sql(
            """INSERT INTO pos_audit (merchant_id, staff_id, staff_name, action, entity, entity_id, data, prev_hash, hash, created_at)
               VALUES (?, ?, ?, ?, ?, ?, CAST(? AS jsonb), ?, ?, ?)""",
        ).args(mid, actor?.staff?.id, actor?.staff?.name ?: "System", action, entity, entityId, payload, prev, hash, Timestamp.from(at)).update()
    }

    /** JSON with sorted keys: PostgreSQL's jsonb reorders keys, so the hash must not depend on order. */
    private fun canonical(v: Any?): String {
        fun sort(x: Any?): Any? = when (x) {
            is Map<*, *> -> java.util.TreeMap<String, Any?>().apply { x.forEach { (k, vv) -> put(k.toString(), sort(vv)) } }
            is List<*> -> x.map { sort(it) }
            else -> x
        }
        return json.writeValueAsString(sort(v))
    }

    fun list(merchantId: UUID, limit: Int, before: Long?): List<Map<String, Any?>> =
        jdbc.sql(
            """SELECT id, staff_name, action, entity, entity_id, data::text, created_at, hash FROM pos_audit
               WHERE merchant_id = ? AND (CAST(? AS BIGINT) IS NULL OR id < ?) ORDER BY id DESC LIMIT ?""",
        ).args(merchantId, before, before, limit.coerceIn(1, 500)).query { rs, _ ->
            mapOf(
                "id" to rs.getLong(1), "staffName" to rs.getString(2), "action" to rs.getString(3), "entity" to rs.getString(4),
                "entityId" to rs.getString(5), "data" to json.readValue(rs.getString(6), Map::class.java),
                "at" to rs.getTimestamp(7).toInstant(), "hash" to rs.getString(8),
            )
        }.list()

    /** Recomputes the whole chain. Returns the number of rows checked and the first broken row, if any. */
    fun verify(merchantId: UUID): Map<String, Any?> {
        var prev = "0".repeat(64)
        var count = 0
        var broken: Long? = null
        jdbc.sql("SELECT id, staff_id, action, entity, entity_id, data::text, prev_hash, hash, created_at FROM pos_audit WHERE merchant_id = ? ORDER BY id")
            .param(merchantId).query { rs, _ ->
                if (broken == null) {
                    val data = canonical(json.readValue(rs.getString(6), Map::class.java))
                    val expect = Hashing.sha256Hex(
                        "$prev|$merchantId|${rs.getObject(2, UUID::class.java)}|${rs.getString(3)}|${rs.getString(4)}|${rs.getString(5)}|$data|${rs.getTimestamp(9).toInstant().toEpochMilli()}",
                    )
                    if (rs.getString(7) != prev || rs.getString(8) != expect) broken = rs.getLong(1)
                    prev = rs.getString(8)
                    count++
                }
                1
            }.list()
        return mapOf("rows" to count, "intact" to (broken == null), "brokenAt" to broken)
    }
}
