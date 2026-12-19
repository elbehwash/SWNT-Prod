package com.swntq.merchant

import com.swntq.common.BadRequest
import com.swntq.common.CAIRO
import com.swntq.common.Conflict
import com.swntq.common.NotFound
import com.swntq.common.args
import com.swntq.console.AuditLog
import com.swntq.console.consoleCaller
import com.swntq.identity.KycProperties
import com.swntq.identity.NationalIds
import com.swntq.identity.caller
import jakarta.servlet.http.HttpServletRequest
import org.springframework.jdbc.core.simple.JdbcClient
import org.springframework.security.core.annotation.AuthenticationPrincipal
import org.springframework.security.oauth2.jwt.Jwt
import org.springframework.stereotype.Service
import org.springframework.transaction.annotation.Transactional
import org.springframework.web.bind.annotation.GetMapping
import org.springframework.web.bind.annotation.PathVariable
import org.springframework.web.bind.annotation.PostMapping
import org.springframework.web.bind.annotation.PutMapping
import org.springframework.web.bind.annotation.RequestBody
import org.springframework.web.bind.annotation.RequestMapping
import org.springframework.web.bind.annotation.RequestParam
import org.springframework.web.bind.annotation.RestController
import java.sql.Timestamp
import java.time.Clock
import java.time.Instant
import java.time.LocalDate
import java.util.UUID

/** What a business sends to be verified. The owner's national ID is encrypted at rest and never sent back in full. */
data class VerificationBody(
    val legalName: String, val commercialRegNo: String, val taxRegNo: String, val ownerName: String,
    val ownerNationalId: String, val governorate: String, val address: String,
)

data class VerificationView(
    val merchantId: UUID, val merchantName: String?, val status: String, val legalName: String?, val commercialRegNo: String?,
    val taxRegNo: String?, val ownerName: String?, val ownerNationalIdLast4: String?, val governorate: String?, val address: String?,
    val submittedAt: Instant?, val reviewedAt: Instant?, val reviewNote: String?,
    /** Payments taken this calendar month, and the cap that applies until the business is approved (null when approved). */
    val monthVolume: Long = 0, val monthlyCap: Long? = null,
)

data class ReviewBody(val decision: String, val note: String? = null)

/** Egypt's 27 governorates, in English, as the form offers them. */
val GOVERNORATES = listOf(
    "Cairo", "Giza", "Alexandria", "Qalyubia", "Sharqia", "Dakahlia", "Gharbia", "Monufia", "Beheira", "Kafr El Sheikh", "Damietta",
    "Port Said", "Ismailia", "Suez", "Faiyum", "Beni Suef", "Minya", "Asyut", "Sohag", "Qena", "Luxor", "Aswan", "Red Sea",
    "New Valley", "Matrouh", "North Sinai", "South Sinai",
)

/**
 * Business verification (KYB). The owner fills in the business's legal details in the merchant website; a console
 * operator checks them against the papers (commercial register extract, tax card, owner's ID) and approves or
 * rejects with a note. Until approved, a business takes at most [KycProperties.unverifiedMonthlyCap] a month.
 */
@Service
class MerchantVerificationService(
    private val jdbc: JdbcClient,
    private val merchants: MerchantService,
    private val ids: NationalIds,
    private val props: KycProperties,
    private val clock: Clock,
) {
    fun forOwner(ownerId: UUID): VerificationView = view(merchants.requireByOwner(ownerId).id)

    @Transactional
    fun submit(ownerId: UUID, b: VerificationBody): VerificationView {
        val m = merchants.requireByOwner(ownerId)
        val legal = b.legalName.trim().also { if (it.length !in 2..160) throw BadRequest("invalid_legal_name", "Enter the business's legal name") }
        val cr = b.commercialRegNo.trim().also { if (!it.matches(Regex("^\\d{1,10}$"))) throw BadRequest("invalid_commercial_reg", "The commercial register number is up to 10 digits") }
        val tax = b.taxRegNo.replace("-", "").trim().also { if (!it.matches(Regex("^\\d{9}$"))) throw BadRequest("invalid_tax_reg", "The tax registration number is 9 digits") }
        val owner = b.ownerName.trim().also { if (it.length !in 3..120) throw BadRequest("invalid_owner_name", "Enter the owner's full name") }
        val nid = ids.validate(b.ownerNationalId)
        val gov = GOVERNORATES.firstOrNull { it.equals(b.governorate.trim(), ignoreCase = true) } ?: throw BadRequest("invalid_governorate", "Choose a governorate")
        val address = b.address.trim().also { if (it.length !in 5..300) throw BadRequest("invalid_address", "Enter the business address") }
        val status = jdbc.sql("SELECT status FROM merchant_verification WHERE merchant_id = ?").param(m.id).query(String::class.java).optional().orElse(null)
        if (status == "APPROVED") throw Conflict("already_verified", "This business is already verified. Contact support to change its details")
        jdbc.sql(
            """INSERT INTO merchant_verification (merchant_id, status, legal_name, commercial_reg_no, tax_reg_no, owner_name,
               owner_national_id_hash, owner_national_id_enc, governorate, address, submitted_at)
               VALUES (?, 'SUBMITTED', ?, ?, ?, ?, ?, ?, ?, ?, ?)
               ON CONFLICT (merchant_id) DO UPDATE SET status = 'SUBMITTED', legal_name = EXCLUDED.legal_name,
               commercial_reg_no = EXCLUDED.commercial_reg_no, tax_reg_no = EXCLUDED.tax_reg_no, owner_name = EXCLUDED.owner_name,
               owner_national_id_hash = EXCLUDED.owner_national_id_hash, owner_national_id_enc = EXCLUDED.owner_national_id_enc,
               governorate = EXCLUDED.governorate, address = EXCLUDED.address, submitted_at = EXCLUDED.submitted_at,
               reviewed_by = NULL, reviewed_at = NULL, review_note = NULL""",
        ).args(m.id, legal, cr, tax, owner, ids.lookupHash(nid), ids.encrypt(nid), gov, address, Timestamp.from(clock.instant())).update()
        return view(m.id)
    }

    @Transactional
    fun review(merchantId: UUID, b: ReviewBody, by: UUID): VerificationView {
        val decision = b.decision.uppercase()
        if (decision !in setOf("APPROVED", "REJECTED")) throw BadRequest("invalid_decision", "Approve or reject")
        val note = b.note?.trim()?.take(300)
        if (decision == "REJECTED" && note.isNullOrBlank()) throw BadRequest("note_required", "Say what the business must fix")
        val n = jdbc.sql(
            """UPDATE merchant_verification SET status = ?, reviewed_by = ?, reviewed_at = ?, review_note = ?
               WHERE merchant_id = ? AND status = 'SUBMITTED'""",
        ).args(decision, by, Timestamp.from(clock.instant()), note, merchantId).update()
        if (n == 0) throw Conflict("not_submitted", "This business has nothing waiting for review")
        return view(merchantId)
    }

    fun queue(status: String?): List<VerificationView> =
        jdbc.sql("SELECT merchant_id FROM merchant_verification WHERE (CAST(? AS VARCHAR) IS NULL OR status = ?) ORDER BY submitted_at NULLS LAST LIMIT 200")
            .args(status, status).query(UUID::class.java).list().map { view(it!!) }

    fun isVerified(merchantId: UUID): Boolean =
        jdbc.sql("SELECT COUNT(*) FROM merchant_verification WHERE merchant_id = ? AND status = 'APPROVED'").param(merchantId).query(Long::class.java).single() > 0

    fun monthVolume(merchantId: UUID): Long {
        val start = LocalDate.now(clock.withZone(CAIRO)).withDayOfMonth(1).atStartOfDay(CAIRO).toInstant()
        return jdbc.sql("SELECT COALESCE(SUM(amount), 0) FROM payment WHERE merchant_id = ? AND created_at >= ?")
            .args(merchantId, Timestamp.from(start)).query(Long::class.java).single()
    }

    /** Refuses a payment that would take an unverified business over its monthly cap. Called inside the payment transaction. */
    fun checkCap(merchantId: UUID, amount: Long) {
        if (isVerified(merchantId)) return
        if (monthVolume(merchantId) + amount > props.unverifiedMonthlyCap) {
            throw com.swntq.common.Unprocessable(
                "merchant_not_verified",
                "This shop can't take more payments this month until SWNTQ verifies it. Pay another way, or ask the shop to complete its verification",
            )
        }
    }

    fun view(merchantId: UUID): VerificationView {
        val m = merchants.find(merchantId) ?: throw NotFound("Business")
        val volume = monthVolume(merchantId)
        return jdbc.sql(
            """SELECT status, legal_name, commercial_reg_no, tax_reg_no, owner_name, owner_national_id_enc, governorate, address,
               submitted_at, reviewed_at, review_note FROM merchant_verification WHERE merchant_id = ?""",
        ).param(merchantId).query { rs, _ ->
            val status = rs.getString(1)
            VerificationView(
                merchantId, m.name, status, rs.getString(2), rs.getString(3), rs.getString(4), rs.getString(5),
                rs.getString(6)?.let { ids.decrypt(it).takeLast(4) }, rs.getString(7), rs.getString(8),
                rs.getTimestamp(9)?.toInstant(), rs.getTimestamp(10)?.toInstant(), rs.getString(11),
                volume, if (status == "APPROVED") null else props.unverifiedMonthlyCap,
            )
        }.optional().orElse(
            VerificationView(merchantId, m.name, "UNVERIFIED", null, null, null, null, null, null, null, null, null, null, volume, props.unverifiedMonthlyCap),
        )!!
    }
}

@RestController
@RequestMapping("/v1/merchant/verification")
class MerchantVerificationController(private val kyb: MerchantVerificationService) {
    @GetMapping fun view(@AuthenticationPrincipal jwt: Jwt) = kyb.forOwner(jwt.caller().userId)
    @PutMapping fun submit(@AuthenticationPrincipal jwt: Jwt, @RequestBody b: VerificationBody) = kyb.submit(jwt.caller().userId, b)
    @GetMapping("/governorates") fun governorates() = GOVERNORATES
}

@RestController
@RequestMapping("/v1/admin/merchant-verifications")
class MerchantVerificationAdminController(private val kyb: MerchantVerificationService, private val audit: AuditLog) {
    @GetMapping fun queue(@RequestParam(required = false) status: String?) = kyb.queue(status?.uppercase())
    @GetMapping("/{merchantId}") fun one(@PathVariable merchantId: UUID) = kyb.view(merchantId)

    @PostMapping("/{merchantId}/review")
    fun review(@PathVariable merchantId: UUID, @RequestBody b: ReviewBody, req: HttpServletRequest) = consoleCaller(req).let { c ->
        kyb.review(merchantId, b, c.adminId).also {
            audit.record(c, "MERCHANT_VERIFICATION_${it.status}", "merchant:$merchantId", mapOf("note" to b.note))
        }
    }
}
