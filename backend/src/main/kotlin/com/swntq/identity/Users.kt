package com.swntq.identity

import com.swntq.common.args
import org.springframework.jdbc.core.simple.JdbcClient
import org.springframework.stereotype.Repository
import java.time.Instant
import java.util.UUID

enum class Role { CUSTOMER, MERCHANT, ADMIN }

data class User(
    val id: UUID, val phone: String, val fullName: String?, val role: Role, val kycTier: Int,
    val pinHash: String?, val pinFailed: Int, val pinLockedUntil: Instant?, val externalWalletRef: String?,
)

@Repository
class UserRepository(private val jdbc: JdbcClient) {
    private val cols = "id, phone, full_name, role, kyc_tier, pin_hash, pin_failed, pin_locked_until, external_wallet_ref"

    fun find(id: UUID): User? = jdbc.sql("SELECT $cols FROM app_user WHERE id = ?").param(id).query(::map).optional().orElse(null)

    fun findByPhone(phone: String, role: Role): User? =
        jdbc.sql("SELECT $cols FROM app_user WHERE phone = ? AND role = ?").args(phone, role.name)
            .query(::map).optional().orElse(null)

    fun insert(phone: String, role: Role): User {
        val id = UUID.randomUUID()
        jdbc.sql("INSERT INTO app_user (id, phone, role) VALUES (?, ?, ?) ON CONFLICT (phone, role) DO NOTHING")
            .args(id, phone, role.name).update()
        return findByPhone(phone, role)!!
    }

    fun setPin(id: UUID, hash: String) =
        jdbc.sql("UPDATE app_user SET pin_hash = ?, pin_failed = 0, pin_locked_until = NULL WHERE id = ?").args(hash, id).update()

    fun pinFailed(id: UUID, failed: Int, lockedUntil: Instant?) =
        jdbc.sql("UPDATE app_user SET pin_failed = ?, pin_locked_until = ? WHERE id = ?")
            .args(failed, lockedUntil?.let { java.sql.Timestamp.from(it) }, id).update()

    fun setProfile(id: UUID, fullName: String) = jdbc.sql("UPDATE app_user SET full_name = ? WHERE id = ?").args(fullName, id).update()
    fun setKycTier(id: UUID, tier: Int) = jdbc.sql("UPDATE app_user SET kyc_tier = ? WHERE id = ?").args(tier, id).update()
    fun setExternalWallet(id: UUID, ref: String) =
        jdbc.sql("UPDATE app_user SET external_wallet_ref = ? WHERE id = ?").args(ref, id).update()

    private fun map(rs: java.sql.ResultSet, @Suppress("UNUSED_PARAMETER") n: Int) = User(
        rs.getObject("id", UUID::class.java), rs.getString("phone"), rs.getString("full_name"),
        Role.valueOf(rs.getString("role")), rs.getInt("kyc_tier"), rs.getString("pin_hash"), rs.getInt("pin_failed"),
        rs.getTimestamp("pin_locked_until")?.toInstant(), rs.getString("external_wallet_ref"),
    )
}
