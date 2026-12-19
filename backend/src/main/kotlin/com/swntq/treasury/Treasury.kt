package com.swntq.treasury

import com.swntq.common.BadRequest
import com.swntq.common.args
import com.swntq.ledger.EntryRequest
import com.swntq.ledger.Leg
import com.swntq.ledger.LedgerService
import com.swntq.ledger.PlatformAccounts
import com.swntq.ledger.Side
import com.swntq.rails.RailClient
import com.swntq.rails.RailResult
import org.slf4j.LoggerFactory
import org.springframework.boot.context.properties.ConfigurationProperties
import org.springframework.jdbc.core.simple.JdbcClient
import org.springframework.scheduling.annotation.Scheduled
import org.springframework.stereotype.Service
import org.springframework.transaction.annotation.Transactional
import org.springframework.web.bind.annotation.GetMapping
import com.swntq.console.AuditLog
import com.swntq.console.consoleCaller
import jakarta.servlet.http.HttpServletRequest
import org.springframework.web.bind.annotation.PostMapping
import org.springframework.web.bind.annotation.RequestBody
import org.springframework.web.bind.annotation.RequestMapping
import org.springframework.web.bind.annotation.RestController
import java.util.UUID

@ConfigurationProperties("swntq.treasury")
data class TreasuryProperties(
    /** Days of history used to find the busiest day. */
    val lookbackDays: Int = 30,
    /** Never require less than this, even with little history (piastres). */
    val minimumPrefund: Long = 10_000_000,
    /** Warn when the balance is below required x this factor. */
    val warningFactor: Double = 1.2,
)

data class PrefundStatus(
    val balance: Long?, val required: Long, val busiestDayDebits: Long, val busiestDayPayouts: Long,
    val level: String, val detail: String,
)

data class PrefundTransfer(val amount: Long, val bankReference: String)

/**
 * The contract requires SWNTQ's Egypt Post account to hold at least one day of total debits.
 * Required = the busiest day in the look-back window, taking the larger of in-app debits and merchant
 * payouts (the conservative reading until Egypt Post confirms which flows count), and never below a floor.
 */
@Service
class TreasuryService(
    private val jdbc: JdbcClient,
    private val rails: RailClient,
    private val ledger: LedgerService,
    private val props: TreasuryProperties,
) {
    private val log = LoggerFactory.getLogger(javaClass)

    fun status(): PrefundStatus {
        val debits = jdbc.sql(
            """SELECT COALESCE(MAX(t), 0) FROM (SELECT SUM(amount) t FROM payment WHERE source = 'EGYPT_POST_ACCOUNT'
               AND business_date >= CURRENT_DATE - CAST(? AS INTEGER) GROUP BY business_date) x""",
        ).args(props.lookbackDays).query(Long::class.java).single()!!
        val payouts = jdbc.sql(
            """SELECT COALESCE(MAX(t), 0) FROM (SELECT SUM(p.amount) t FROM merchant_payout p JOIN settlement_batch s ON s.id = p.batch_id
               WHERE p.status = 'PAID' AND s.business_date >= CURRENT_DATE - CAST(? AS INTEGER) GROUP BY s.business_date) x""",
        ).args(props.lookbackDays).query(Long::class.java).single()!!
        val required = maxOf(debits, payouts, props.minimumPrefund)
        val balance = (rails.swntqAccountBalance() as? RailResult.Success)?.value
        val (level, detail) = when {
            balance == null -> "UNKNOWN" to "Egypt Post balance not available"
            balance < required -> "CRITICAL" to "Egypt Post account below one day of debits: $balance < $required"
            balance < required * props.warningFactor -> "WARNING" to "Egypt Post account close to the minimum: $balance (required $required)"
            else -> "OK" to "Egypt Post account covers one day of debits"
        }
        return PrefundStatus(balance, required, debits, payouts, level, detail)
    }

    @Scheduled(fixedDelayString = "\${swntq.treasury.check-interval-ms:900000}", initialDelayString = "\${swntq.treasury.initial-delay-ms:60000}")
    @net.javacrumbs.shedlock.spring.annotation.SchedulerLock(name = "treasury-check", lockAtMostFor = "PT10M")
    fun check() {
        val s = runCatching { status() }.getOrElse { log.error("Prefund check failed", it); return }
        if (s.level == "CRITICAL" || s.level == "WARNING") {
            // At most one unacknowledged alert per kind, so operations is not flooded.
            val open = jdbc.sql("SELECT COUNT(*) FROM treasury_alert WHERE kind = ? AND NOT acknowledged").args("PREFUND_${s.level}")
                .query(Int::class.java).single()!!
            if (open == 0) {
                jdbc.sql("INSERT INTO treasury_alert (id, kind, detail, required, available) VALUES (?, ?, ?, ?, ?)")
                    .args(UUID.randomUUID(), "PREFUND_${s.level}", s.detail, s.required, s.balance).update()
            }
            log.warn("Treasury: {}", s.detail)
        }
    }

    /** Records money SWNTQ moved from its bank to its Egypt Post account to keep the prefund level. */
    @Transactional
    fun recordPrefund(t: PrefundTransfer) {
        if (t.amount <= 0 || t.bankReference.isBlank()) throw BadRequest("invalid_prefund", "Amount and bank reference are required")
        ledger.post(
            EntryRequest(
                "PREFUND", "prefund:${t.bankReference}",
                listOf(Leg(PlatformAccounts.EGYPT_POST_ACCOUNT, Side.DEBIT, t.amount), Leg(PlatformAccounts.SWNTQ_BANK, Side.CREDIT, t.amount)),
                reference = t.bankReference, description = "Prefund Egypt Post account",
            ),
        )
    }

    fun alerts(): List<Map<String, Any?>> =
        jdbc.sql("SELECT id, kind, detail, required, available, created_at FROM treasury_alert WHERE NOT acknowledged ORDER BY created_at DESC")
            .query { rs, _ ->
                mapOf("id" to rs.getObject(1, UUID::class.java), "kind" to rs.getString(2), "detail" to rs.getString(3),
                    "required" to rs.getObject(4), "available" to rs.getObject(5), "at" to rs.getTimestamp(6).toInstant())
            }.list()
}

@RestController
@RequestMapping("/v1/admin/treasury")
class TreasuryController(private val treasury: TreasuryService, private val audit: AuditLog) {
    @GetMapping("/prefund") fun status() = treasury.status()
    @PostMapping("/prefund") fun record(@RequestBody t: PrefundTransfer, req: HttpServletRequest) = treasury.recordPrefund(t).also {
        audit.record(consoleCaller(req), "PREFUND_RECORDED", "treasury", mapOf("amount" to t.amount, "bankReference" to t.bankReference))
    }
    @GetMapping("/alerts") fun alerts() = treasury.alerts()
}
