package com.swntq.merchant

import com.swntq.common.args
import com.swntq.common.CAIRO
import com.swntq.common.Conflict
import com.swntq.common.Hashing
import com.swntq.common.NotFound
import com.swntq.identity.caller
import com.swntq.ledger.AccountType
import com.swntq.ledger.LedgerService
import com.swntq.ledger.OwnerType
import jakarta.validation.Valid
import jakarta.validation.constraints.NotBlank
import jakarta.validation.constraints.Pattern
import jakarta.validation.constraints.Size
import org.springframework.jdbc.core.simple.JdbcClient
import org.springframework.security.core.annotation.AuthenticationPrincipal
import org.springframework.security.oauth2.jwt.Jwt
import org.springframework.stereotype.Service
import org.springframework.transaction.annotation.Transactional
import org.springframework.web.bind.annotation.GetMapping
import org.springframework.web.bind.annotation.PostMapping
import org.springframework.web.bind.annotation.RequestBody
import org.springframework.web.bind.annotation.RequestMapping
import org.springframework.web.bind.annotation.RestController
import java.sql.Timestamp
import java.time.Clock
import java.time.LocalDate
import java.util.UUID

data class Merchant(
    val id: UUID, val ownerId: UUID, val name: String, val category: String, val staticQrCode: String,
    /** Per-merchant fee override in basis points; null means the MERCHANT_FEE rule applies. */
    val feeBps: Int?, val payoutIban: String?,
)

data class MerchantDashboard(
    val merchant: Merchant,
    val staticQr: String,
    val pendingBalance: Long,
    val availableBalance: Long,
    val todayCount: Int,
    val todayGross: Long,
    val todayFees: Long,
)

data class RegisterMerchantBody(
    @field:NotBlank @field:Size(max = 120) val name: String,
    @field:Pattern(regexp = "RESTAURANT|CAFE|GROCERY|PHARMACY|RETAIL|SERVICES|OTHER") val category: String,
    @field:Size(max = 40) val payoutIban: String? = null,
)

object QrCodes {
    const val PREFIX = "swntq://pay/"
    fun forMerchant(code: String) = "${PREFIX}m/$code"
    fun forIntent(id: UUID) = "${PREFIX}i/$id"
}

@Service
class MerchantService(private val jdbc: JdbcClient, private val ledger: LedgerService, private val clock: Clock) {

    @Transactional
    fun register(ownerId: UUID, body: RegisterMerchantBody): Merchant {
        if (findByOwner(ownerId) != null) throw Conflict("merchant_exists", "This account already has a business")
        val id = UUID.randomUUID()
        jdbc.sql(
            """INSERT INTO merchant (id, owner_id, name, category, static_qr_code, payout_iban)
               VALUES (?, ?, ?, ?, ?, ?)""",
        ).args(id, ownerId, body.name.trim(), body.category, Hashing.randomCode(10), body.payoutIban).update()
        ledger.ensureAccount(OwnerType.MERCHANT, id, AccountType.MERCHANT_PENDING)
        ledger.ensureAccount(OwnerType.MERCHANT, id, AccountType.MERCHANT_AVAILABLE)
        return find(id)!!
    }

    fun find(id: UUID): Merchant? = query("id = ?", id)
    fun findByOwner(ownerId: UUID): Merchant? = query("owner_id = ?", ownerId)
    fun findByCode(code: String): Merchant? = query("static_qr_code = ?", code)
    fun requireByOwner(ownerId: UUID) = findByOwner(ownerId) ?: throw NotFound("Business")

    fun dashboard(ownerId: UUID): MerchantDashboard {
        val m = requireByOwner(ownerId)
        val start = LocalDate.now(clock.withZone(CAIRO)).atStartOfDay(CAIRO).toInstant()
        val today = jdbc.sql("SELECT COUNT(*), COALESCE(SUM(amount), 0), COALESCE(SUM(fee), 0) FROM payment WHERE merchant_id = ? AND created_at >= ?")
            .args(m.id, Timestamp.from(start)).query { rs, _ -> Triple(rs.getInt(1), rs.getLong(2), rs.getLong(3)) }.single()
        return MerchantDashboard(
            m, QrCodes.forMerchant(m.staticQrCode),
            ledger.balance(ledger.accountId(OwnerType.MERCHANT, m.id, AccountType.MERCHANT_PENDING)!!),
            ledger.balance(ledger.accountId(OwnerType.MERCHANT, m.id, AccountType.MERCHANT_AVAILABLE)!!),
            today.first, today.second, today.third,
        )
    }

    private fun query(where: String, v: Any): Merchant? =
        jdbc.sql("SELECT id, owner_id, name, category, static_qr_code, fee_bps, payout_iban FROM merchant WHERE $where").param(v)
            .query { rs, _ ->
                Merchant(
                    rs.getObject(1, UUID::class.java), rs.getObject(2, UUID::class.java), rs.getString(3), rs.getString(4),
                    rs.getString(5), rs.getObject(6) as Int?, rs.getString(7),
                )
            }.optional().orElse(null)
}

@RestController
@RequestMapping("/v1/merchant")
class MerchantController(private val merchants: MerchantService) {
    @PostMapping
    fun register(@AuthenticationPrincipal jwt: Jwt, @Valid @RequestBody body: RegisterMerchantBody) =
        merchants.register(jwt.caller().userId, body)

    @GetMapping
    fun dashboard(@AuthenticationPrincipal jwt: Jwt) = merchants.dashboard(jwt.caller().userId)
}
