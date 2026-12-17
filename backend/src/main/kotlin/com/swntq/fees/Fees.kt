package com.swntq.fees

import com.swntq.common.BadRequest
import com.swntq.common.args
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
}

data class FeeRule(
    val id: UUID, val code: String, val rateBps: BigDecimal, val fixedAmount: Long, val minAmount: Long?,
    val maxAmount: Long?, val taxBps: BigDecimal, val effectiveFrom: Instant, val note: String?,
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
}

/**
 * Versioned fee tables. Egypt Post may change its prices with 15 days' notice, so prices are never in code:
 * a new price is a new row with a later effective date, and every transaction uses the rule in force at its time.
 */
@Service
class FeeService(private val jdbc: JdbcClient, private val clock: Clock) {

    fun ruleAt(code: String, at: Instant = clock.instant()): FeeRule =
        jdbc.sql(
            """SELECT id, code, rate_bps, fixed_amount, min_amount, max_amount, tax_bps, effective_from, note
               FROM fee_rule WHERE code = ? AND effective_from <= ? ORDER BY effective_from DESC LIMIT 1""",
        ).args(code, Timestamp.from(at)).query { rs, _ ->
            FeeRule(
                rs.getObject(1, UUID::class.java), rs.getString(2), rs.getBigDecimal(3), rs.getLong(4),
                rs.getObject(5) as Long?, rs.getObject(6) as Long?, rs.getBigDecimal(7),
                rs.getTimestamp(8).toInstant(), rs.getString(9),
            )
        }.optional().orElseThrow { IllegalStateException("No fee rule $code in force at $at") }

    fun fee(code: String, amount: Long, at: Instant = clock.instant()): Long = ruleAt(code, at).apply(amount)

    /** Merchant fee: the merchant's own rate if set, otherwise the MERCHANT_FEE rule. */
    fun merchantFee(amount: Long, merchantOverrideBps: Int?, at: Instant = clock.instant()): Long =
        if (merchantOverrideBps != null) {
            BigDecimal.valueOf(amount).multiply(BigDecimal.valueOf(merchantOverrideBps.toLong()))
                .divide(BigDecimal.valueOf(10_000), 0, RoundingMode.HALF_UP).longValueExact()
        } else {
            fee(FeeCodes.MERCHANT_FEE, amount, at)
        }

    fun all(): List<FeeRule> =
        jdbc.sql("SELECT id, code, rate_bps, fixed_amount, min_amount, max_amount, tax_bps, effective_from, note FROM fee_rule ORDER BY code, effective_from")
            .query { rs, _ ->
                FeeRule(
                    rs.getObject(1, UUID::class.java), rs.getString(2), rs.getBigDecimal(3), rs.getLong(4),
                    rs.getObject(5) as Long?, rs.getObject(6) as Long?, rs.getBigDecimal(7),
                    rs.getTimestamp(8).toInstant(), rs.getString(9),
                )
            }.list()

    fun add(body: NewFeeRule): FeeRule {
        if (body.code !in setOf(FeeCodes.EGYPT_POST_CASH_COLLECTION, FeeCodes.EGYPT_POST_IN_APP_DEBIT, FeeCodes.MERCHANT_FEE)) {
            throw BadRequest("unknown_fee_code", "Unknown fee code ${body.code}")
        }
        if (body.effectiveFrom.toInstant().isBefore(clock.instant())) {
            throw BadRequest("fee_in_past", "A new price must start in the future, so past transactions keep their price")
        }
        jdbc.sql(
            """INSERT INTO fee_rule (id, code, rate_bps, fixed_amount, min_amount, max_amount, tax_bps, effective_from, note)
               VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)""",
        ).args(
            UUID.randomUUID(), body.code, body.rateBps, body.fixedAmount, body.minAmount, body.maxAmount, body.taxBps,
            Timestamp.from(body.effectiveFrom.toInstant()), body.note,
        ).update()
        return ruleAt(body.code, body.effectiveFrom.toInstant())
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
    @PostMapping fun add(@RequestBody body: NewFeeRule, req: HttpServletRequest) = fees.add(body).also {
        audit.record(consoleCaller(req), "FEE_RULE_ADDED", "fee:${body.code}", mapOf(
            "rateBps" to body.rateBps.toPlainString(), "fixed" to body.fixedAmount, "min" to body.minAmount, "max" to body.maxAmount,
            "taxBps" to body.taxBps.toPlainString(), "from" to body.effectiveFrom.toString(), "note" to body.note,
        ))
    }
}
