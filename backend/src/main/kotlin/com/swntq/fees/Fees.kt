package com.swntq.fees

import com.swntq.common.BadRequest
import com.swntq.common.Conflict
import com.swntq.common.Forbidden
import com.swntq.common.NotFound
import com.swntq.common.args
import com.swntq.console.ConsoleCaller
import org.springframework.web.bind.annotation.PathVariable
import org.springframework.format.annotation.DateTimeFormat
import org.springframework.jdbc.core.simple.JdbcClient
import org.springframework.stereotype.Service
import org.springframework.web.bind.annotation.GetMapping
import com.swntq.console.AuditLog
import com.swntq.console.consoleCaller
import jakarta.servlet.http.HttpServletRequest
import org.springframework.web.bind.annotation.PostMapping
import org.springframework.web.bind.annotation.RequestBody
import org.springframework.web.bind.annotation.RequestMapping
import org.springframework.web.bind.annotation.RestController
import java.math.BigDecimal
import java.math.RoundingMode
import java.sql.Timestamp
import java.time.Clock
import java.time.Instant
import java.time.OffsetDateTime
import java.util.UUID

object FeeCodes {
    /** What Egypt Post charges SWNTQ for a cash top-up at a post office. */
    const val EGYPT_POST_CASH_COLLECTION = "EGYPT_POST_CASH_COLLECTION"
    /** What Egypt Post charges SWNTQ for debiting a customer's Egypt Post account in the app. Not agreed yet. */
    const val EGYPT_POST_IN_APP_DEBIT = "EGYPT_POST_IN_APP_DEBIT"
    /** What SWNTQ charges the merchant on each payment (default; a merchant may have an override). */
    const val MERCHANT_FEE = "MERCHANT_FEE"
    /**
     * Egypt Post's share of SWNTQ's merchant fee, as a rate of that fee (rate_bps 3000 = 30%). SWNTQ keeps the
     * rest. Only rate_bps is used for this code.
     */
    const val EGYPT_POST_FEE_SHARE = "EGYPT_POST_FEE_SHARE"

    val ALL = setOf(EGYPT_POST_CASH_COLLECTION, EGYPT_POST_IN_APP_DEBIT, MERCHANT_FEE, EGYPT_POST_FEE_SHARE)
}

enum class FeeRuleStatus { PENDING, APPROVED, REJECTED }

data class FeeRule(
    val id: UUID, val code: String, val rateBps: BigDecimal, val fixedAmount: Long, val minAmount: Long?,
    val maxAmount: Long?, val taxBps: BigDecimal, val effectiveFrom: Instant, val note: String?,
    val status: FeeRuleStatus = FeeRuleStatus.APPROVED, val proposedBy: UUID? = null, val decidedBy: UUID? = null,
) {
    /** Fee in piastres for [amount]: percentage + fixed, clamped to min/max, plus tax on the fee. Rounded half-up. */
    fun apply(amount: Long): Long {
        var fee = BigDecimal.valueOf(amount).multiply(rateBps).divide(BigDecimal.valueOf(10_000), 6, RoundingMode.HALF_UP)
            .add(BigDecimal.valueOf(fixedAmount))
        minAmount?.let { if (fee < BigDecimal.valueOf(it)) fee = BigDecimal.valueOf(it) }
        maxAmount?.let { if (fee > BigDecimal.valueOf(it)) fee = BigDecimal.valueOf(it) }
        val tax = fee.multiply(taxBps).divide(BigDecimal.valueOf(10_000), 6, RoundingMode.HALF_UP)
        return fee.add(tax).setScale(0, RoundingMode.HALF_UP).longValueExact()
    }

    /** [amount] times the rate only, rounded half-up: used for shares, where fixed, min, max and tax do not apply. */
    fun shareOf(amount: Long): Long =
        BigDecimal.valueOf(amount).multiply(rateBps).divide(BigDecimal.valueOf(10_000), 0, RoundingMode.HALF_UP).longValueExact()
}

/** How SWNTQ's merchant fee on one payment is split between SWNTQ and Egypt Post. */
data class FeeSplit(val fee: Long, val egyptPostShare: Long) {
    val swntqShare: Long get() = fee - egyptPostShare
}

/**
 * Versioned fee tables. Egypt Post may change its prices with 15 days' notice, so prices are never in code:
 * a new price is a new row with a later effective date, and every transaction uses the rule in force at its time.
 */
@Service
class FeeService(private val jdbc: JdbcClient, private val clock: Clock) {

    fun ruleAt(code: String, at: Instant = clock.instant()): FeeRule =
        jdbc.sql(
            """$COLUMNS FROM fee_rule WHERE code = ? AND status = 'APPROVED' AND effective_from <= ?
               ORDER BY effective_from DESC LIMIT 1""",
        ).args(code, Timestamp.from(at)).query { rs, _ -> row(rs) }
            .optional().orElseThrow { IllegalStateException("No fee rule $code in force at $at") }

    fun fee(code: String, amount: Long, at: Instant = clock.instant()): Long = ruleAt(code, at).apply(amount)

    /** Merchant fee: the merchant's own rate if set, otherwise the MERCHANT_FEE rule. */
    fun merchantFee(amount: Long, merchantOverrideBps: Int?, at: Instant = clock.instant()): Long =
        if (merchantOverrideBps != null) {
            BigDecimal.valueOf(amount).multiply(BigDecimal.valueOf(merchantOverrideBps.toLong()))
                .divide(BigDecimal.valueOf(10_000), 0, RoundingMode.HALF_UP).longValueExact()
        } else {
            fee(FeeCodes.MERCHANT_FEE, amount, at)
        }

    /** SWNTQ's merchant fee on [amount] and Egypt Post's share of it, by the rules in force at [at]. */
    fun merchantFeeSplit(amount: Long, merchantOverrideBps: Int?, at: Instant = clock.instant()): FeeSplit {
        val fee = merchantFee(amount, merchantOverrideBps, at)
        val share = ruleAt(FeeCodes.EGYPT_POST_FEE_SHARE, at).shareOf(fee).coerceIn(0, fee)
        return FeeSplit(fee, share)
    }

    fun all(): List<FeeRule> =
        jdbc.sql("$COLUMNS FROM fee_rule ORDER BY code, effective_from").query { rs, _ -> row(rs) }.list()

    /**
     * Proposes a new price. It is used only after a different admin approves it ([approve]), and must start in
     * the future so every past transaction keeps the price it was charged.
     */
    fun propose(by: UUID, body: NewFeeRule): FeeRule {
        if (body.code !in FeeCodes.ALL) throw BadRequest("unknown_fee_code", "Unknown fee code ${body.code}")
        if (body.effectiveFrom.toInstant().isBefore(clock.instant())) {
            throw BadRequest("fee_in_past", "A new price must start in the future, so past transactions keep their price")
        }
        val negative = listOf(body.rateBps.signum(), body.taxBps.signum()).any { it < 0 } ||
            listOfNotNull(body.fixedAmount, body.minAmount, body.maxAmount).any { it < 0 }
        if (negative) throw BadRequest("invalid_fee", "Fees cannot be negative")
        if (body.code == FeeCodes.EGYPT_POST_FEE_SHARE && body.rateBps > BigDecimal.valueOf(10_000)) {
            throw BadRequest("invalid_fee", "Egypt Post's share cannot be more than 100% of the SWNTQ fee")
        }
        if (body.minAmount != null && body.maxAmount != null && body.minAmount > body.maxAmount) {
            throw BadRequest("invalid_fee", "The minimum is above the maximum")
        }
        val id = UUID.randomUUID()
        jdbc.sql(
            """INSERT INTO fee_rule (id, code, rate_bps, fixed_amount, min_amount, max_amount, tax_bps, effective_from, note,
               status, proposed_by) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, 'PENDING', ?)""",
        ).args(
            id, body.code, body.rateBps, body.fixedAmount, body.minAmount, body.maxAmount, body.taxBps,
            Timestamp.from(body.effectiveFrom.toInstant()), body.note, by,
        ).update()
        return get(id)
    }

    /** Four eyes: the admin who proposed a price cannot approve or reject it. */
    fun decide(by: UUID, id: UUID, approve: Boolean): FeeRule {
        val r = get(id, lock = true)
        if (r.status != FeeRuleStatus.PENDING) throw Conflict("fee_not_pending", "This price was already decided")
        if (r.proposedBy == by) throw Forbidden("four_eyes", "Another admin must decide on a price you proposed")
        if (approve && r.effectiveFrom.isBefore(clock.instant())) {
            throw Conflict("fee_start_passed", "The start date passed while waiting. Propose the price again with a new date")
        }
        jdbc.sql("UPDATE fee_rule SET status = ?, decided_by = ?, decided_at = ? WHERE id = ? AND status = 'PENDING'")
            .args(if (approve) "APPROVED" else "REJECTED", by, Timestamp.from(clock.instant()), id).update()
        return get(id)
    }

    private fun get(id: UUID, lock: Boolean = false): FeeRule =
        jdbc.sql("$COLUMNS FROM fee_rule WHERE id = ?" + if (lock) " FOR UPDATE" else "").args(id).query { rs, _ -> row(rs) }
            .optional().orElseThrow { NotFound("Fee rule") }

    private fun row(rs: java.sql.ResultSet) = FeeRule(
        rs.getObject(1, UUID::class.java), rs.getString(2), rs.getBigDecimal(3), rs.getLong(4),
        rs.getObject(5) as Long?, rs.getObject(6) as Long?, rs.getBigDecimal(7),
        rs.getTimestamp(8).toInstant(), rs.getString(9), FeeRuleStatus.valueOf(rs.getString(10)),
        rs.getObject(11, UUID::class.java), rs.getObject(12, UUID::class.java),
    )

    private companion object {
        const val COLUMNS = "SELECT id, code, rate_bps, fixed_amount, min_amount, max_amount, tax_bps, effective_from, note, status, proposed_by, decided_by"
    }
}

data class NewFeeRule(
    val code: String,
    val rateBps: BigDecimal = BigDecimal.ZERO,
    val fixedAmount: Long = 0,
    val minAmount: Long? = null,
    val maxAmount: Long? = null,
    val taxBps: BigDecimal = BigDecimal.ZERO,
    @field:DateTimeFormat(iso = DateTimeFormat.ISO.DATE_TIME) val effectiveFrom: OffsetDateTime,
    val note: String? = null,
)

@RestController
@RequestMapping("/v1/admin/fees")
class FeeController(private val fees: FeeService, private val audit: AuditLog) {
    @GetMapping fun list() = fees.all()

    @PostMapping fun propose(@RequestBody body: NewFeeRule, req: HttpServletRequest): FeeRule {
        val c = consoleCaller(req)
        return fees.propose(c.adminId, body).also {
            audit.record(c, "FEE_RULE_PROPOSED", "fee:${body.code}", mapOf(
                "rule" to it.id.toString(), "rateBps" to body.rateBps.toPlainString(), "fixed" to body.fixedAmount, "min" to body.minAmount,
                "max" to body.maxAmount, "taxBps" to body.taxBps.toPlainString(), "from" to body.effectiveFrom.toString(), "note" to body.note,
            ))
        }
    }

    @PostMapping("/{id}/approve") fun approve(@PathVariable id: UUID, req: HttpServletRequest) = decide(id, true, consoleCaller(req))
    @PostMapping("/{id}/reject") fun reject(@PathVariable id: UUID, req: HttpServletRequest) = decide(id, false, consoleCaller(req))

    private fun decide(id: UUID, approve: Boolean, c: ConsoleCaller) = fees.decide(c.adminId, id, approve).also {
        audit.record(c, if (approve) "FEE_RULE_APPROVED" else "FEE_RULE_REJECTED", "fee:${it.code}", mapOf("rule" to id.toString()))
    }
}
