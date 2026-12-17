package com.swntq.settlement

import com.swntq.calendar.WorkingDays
import com.swntq.common.CAIRO
import com.swntq.common.NotFound
import com.swntq.common.args
import com.swntq.identity.EgyptPostLinkService
import com.swntq.ledger.AccountType
import com.swntq.ledger.EntryRequest
import com.swntq.ledger.Leg
import com.swntq.ledger.LedgerService
import com.swntq.ledger.OwnerType
import com.swntq.ledger.PlatformAccounts
import com.swntq.ledger.Side
import com.swntq.rails.RailClient
import com.swntq.rails.RailResult
import com.swntq.rails.StatementKind
import com.swntq.rails.TransferRequest
import org.slf4j.LoggerFactory
import org.springframework.format.annotation.DateTimeFormat
import org.springframework.jdbc.core.simple.JdbcClient
import org.springframework.scheduling.annotation.Scheduled
import org.springframework.stereotype.Service
import org.springframework.transaction.support.TransactionTemplate
import org.springframework.web.bind.annotation.GetMapping
import com.swntq.console.AuditLog
import com.swntq.console.consoleCaller
import jakarta.servlet.http.HttpServletRequest
import org.springframework.web.bind.annotation.PathVariable
import org.springframework.web.bind.annotation.PostMapping
import org.springframework.web.bind.annotation.RequestBody
import org.springframework.web.bind.annotation.RequestMapping
import org.springframework.web.bind.annotation.RequestParam
import org.springframework.web.bind.annotation.RestController
import java.sql.Date
import java.time.Clock
import java.time.LocalDate
import java.util.UUID

data class MerchantSettlementResult(
    val businessDate: LocalDate, val merchantsSettled: Int, val paymentsSettled: Int, val grossAmount: Long,
    val merchantFees: Long, val payoutsPaid: Int, val payoutsFailed: Int, val payoutsWithoutAccount: Int,
)

data class SettlementReportView(
    val businessDate: LocalDate, val cashCount: Int, val cashAmount: Long, val cashFees: Long, val debitCount: Int,
    val debitAmount: Long, val debitFees: Long, val expectedNetToBank: Long, val expectedValueDate: LocalDate,
    val submitStatus: String,
)

data class ReconException(
    val id: UUID, val businessDate: LocalDate, val kind: String, val detail: String, val amountOurs: Long?,
    val amountTheirs: Long?, val disputedAmount: Long?, val dueDate: LocalDate?, val status: String,
)

data class ResolveBody(val status: String, val resolution: String)

/**
 * Settlement under the Egypt Post contract.
 *
 * Business date: a transaction's Cairo day rolled forward to a working day (Fri, Sat, holidays move to the next one).
 * Each working-day morning, for the previous business date B:
 *  1. merchants: move B's payments from PENDING to AVAILABLE and transfer AVAILABLE to each merchant's Egypt Post account;
 *  2. report: send Egypt Post the settlement report for B (contract: by the morning of the next working day).
 * On Egypt Post's value date (B + 1 working day):
 *  3. reconcile: match Egypt Post's statement line by line, book what reached the bank, and queue every difference
 *     as an exception due within 3 working days (contract: undisputed amount paid, the rest within 3 working days).
 * Every step is idempotent.
 */
@Service
class SettlementService(
    private val jdbc: JdbcClient,
    private val ledger: LedgerService,
    private val links: EgyptPostLinkService,
    private val rails: RailClient,
    private val days: WorkingDays,
    private val tx: TransactionTemplate,
    private val clock: Clock,
) {
    private val log = LoggerFactory.getLogger(javaClass)

    /** 07:00 Cairo every day; does nothing on non-working days. */
    @Scheduled(cron = "\${swntq.settlement.morning-cron:0 0 7 * * *}", zone = "Africa/Cairo")
    @net.javacrumbs.shedlock.spring.annotation.SchedulerLock(name = "settlement-morning", lockAtMostFor = "PT2H")
    fun morning() {
        val today = LocalDate.now(clock.withZone(CAIRO))
        if (!days.isWorkingDay(today)) return
        val b = days.previousWorkingDay(today)
        runCatching { settleMerchants(b) }.onFailure { log.error("Merchant settlement for {} failed", b, it) }
        runCatching { report(b) }.onFailure { log.error("Settlement report for {} failed", b, it) }
    }

    /** 15:00 Cairo on working days: reconcile the business date whose value date is today. */
    @Scheduled(cron = "\${swntq.settlement.afternoon-cron:0 0 15 * * *}", zone = "Africa/Cairo")
    @net.javacrumbs.shedlock.spring.annotation.SchedulerLock(name = "settlement-afternoon", lockAtMostFor = "PT2H")
    fun afternoon() {
        val today = LocalDate.now(clock.withZone(CAIRO))
        if (!days.isWorkingDay(today)) return
        val b = days.previousWorkingDay(today)
        runCatching { reconcile(b) }.onFailure { log.error("Reconciliation for {} failed", b, it) }
    }

    // ------------------------------------------------------------------ 1. merchants

    fun settleMerchants(b: LocalDate): MerchantSettlementResult {
        jdbc.sql("INSERT INTO settlement_batch (id, business_date, status) VALUES (?, ?, 'RUNNING') ON CONFLICT (business_date) DO NOTHING")
            .args(UUID.randomUUID(), Date.valueOf(b)).update()
        val batchId = jdbc.sql("SELECT id FROM settlement_batch WHERE business_date = ?").args(Date.valueOf(b))
            .query(UUID::class.java).single()!!

        val perMerchant = jdbc.sql(
            """SELECT merchant_id, COUNT(*), SUM(amount), SUM(fee) FROM payment
               WHERE settled_on IS NULL AND status = 'COMPLETED' AND business_date <= ? GROUP BY merchant_id""",
        ).args(Date.valueOf(b)).query { rs, _ -> listOf(rs.getObject(1, UUID::class.java), rs.getInt(2), rs.getLong(3), rs.getLong(4)) }.list()

        // Wallet refunds taken from the pending balance reduce what this settlement moves (see RefundService).
        val refundsPending = jdbc.sql(
            """SELECT r.merchant_id, SUM(r.amount - r.fee_returned) FROM payment_refund r JOIN payment p ON p.id = r.payment_id
               WHERE r.settled_on IS NULL AND r.from_account = 'MERCHANT_PENDING' AND p.business_date <= ? GROUP BY r.merchant_id""",
        ).args(Date.valueOf(b)).query { rs, _ -> rs.getObject(1, UUID::class.java) to rs.getLong(2) }.list().toMap()

        var payments = 0; var gross = 0L; var fees = 0L
        for (row in perMerchant) {
            val merchantId = row[0] as UUID
            val net = (row[2] as Long) - (row[3] as Long) - (refundsPending[merchantId] ?: 0L)
            tx.executeWithoutResult {
                if (net > 0) {
                    ledger.post(
                        EntryRequest(
                            "SETTLE", "settle:$b:$merchantId",
                            listOf(
                                Leg(ledger.accountId(OwnerType.MERCHANT, merchantId, AccountType.MERCHANT_PENDING)!!, Side.DEBIT, net),
                                Leg(ledger.accountId(OwnerType.MERCHANT, merchantId, AccountType.MERCHANT_AVAILABLE)!!, Side.CREDIT, net),
                            ),
                            reference = batchId.toString(), description = "Settlement $b",
                        ),
                    )
                }
                jdbc.sql("UPDATE payment SET settled_on = ? WHERE merchant_id = ? AND settled_on IS NULL AND status = 'COMPLETED' AND business_date <= ?")
                    .args(Date.valueOf(b), merchantId, Date.valueOf(b)).update()
                jdbc.sql(
                    """UPDATE payment_refund r SET settled_on = ? FROM payment p WHERE p.id = r.payment_id AND r.merchant_id = ?
                       AND r.settled_on IS NULL AND r.from_account = 'MERCHANT_PENDING' AND p.business_date <= ?""",
                ).args(Date.valueOf(b), merchantId, Date.valueOf(b)).update()
            }
            payments += row[1] as Int; gross += row[2] as Long; fees += row[3] as Long
        }

        var paid = 0; var failed = 0; var noAccount = 0
        for (merchantId in jdbc.sql("SELECT id FROM merchant").query(UUID::class.java).list().filterNotNull()) {
            val available = ledger.accountId(OwnerType.MERCHANT, merchantId, AccountType.MERCHANT_AVAILABLE) ?: continue
            val status = jdbc.sql("SELECT status FROM merchant_payout WHERE batch_id = ? AND merchant_id = ?")
                .args(batchId, merchantId).query(String::class.java).optional().orElse(null)
            if (status == "PAID") continue
            val amount = ledger.balance(available)
            if (amount <= 0) continue
            val link = links.get("MERCHANT", merchantId)
            jdbc.sql(
                """INSERT INTO merchant_payout (id, batch_id, merchant_id, amount, status, destination) VALUES (?, ?, ?, ?, 'PENDING', ?)
                   ON CONFLICT (batch_id, merchant_id) DO UPDATE SET amount = EXCLUDED.amount, destination = EXCLUDED.destination""",
            ).args(UUID.randomUUID(), batchId, merchantId, amount, link?.accountMasked).update()
            if (link == null) {
                jdbc.sql("UPDATE merchant_payout SET status = 'NO_ACCOUNT' WHERE batch_id = ? AND merchant_id = ?").args(batchId, merchantId).update()
                noAccount++
                continue
            }
            val key = "payout:$batchId:$merchantId:$amount"
            when (val r = rails.transferToAccount(TransferRequest(key, link.accountRef, amount, "SWNTQ payout $b", b))) {
                is RailResult.Success -> {
                    tx.executeWithoutResult {
                        ledger.post(
                            EntryRequest(
                                "PAYOUT", key,
                                listOf(Leg(available, Side.DEBIT, amount), Leg(PlatformAccounts.EGYPT_POST_ACCOUNT, Side.CREDIT, amount)),
                                reference = r.value.transferRef, description = "Payout $b",
                            ),
                        )
                        jdbc.sql("UPDATE merchant_payout SET status = 'PAID', external_ref = ? WHERE batch_id = ? AND merchant_id = ?")
                            .args(r.value.transferRef, batchId, merchantId).update()
                    }
                    paid++
                }
                else -> {
                    jdbc.sql("UPDATE merchant_payout SET status = 'FAILED' WHERE batch_id = ? AND merchant_id = ?").args(batchId, merchantId).update()
                    failed++
                }
            }
        }
        jdbc.sql("UPDATE settlement_batch SET status = ?, payments_count = payments_count + ?, gross_amount = gross_amount + ?, fee_amount = fee_amount + ? WHERE id = ?")
            .args(if (failed + noAccount == 0) "PAID_OUT" else "NEEDS_REVIEW", payments, gross, fees, batchId).update()
        return MerchantSettlementResult(b, perMerchant.size, payments, gross, fees, paid, failed, noAccount)
    }

    // ------------------------------------------------------------------ 2. report to Egypt Post

    fun report(b: LocalDate): SettlementReportView {
        val d = Date.valueOf(b)
        val cash = jdbc.sql("SELECT COUNT(*), COALESCE(SUM(amount), 0), COALESCE(SUM(ep_fee), 0) FROM cash_collection WHERE business_date = ?")
            .args(d).query { rs, _ -> Triple(rs.getInt(1), rs.getLong(2), rs.getLong(3)) }.single()!!
        val debit = jdbc.sql(
            "SELECT COUNT(*), COALESCE(SUM(amount), 0), COALESCE(SUM(ep_fee), 0) FROM payment WHERE business_date = ? AND source = 'EGYPT_POST_ACCOUNT'",
        ).args(d).query { rs, _ -> Triple(rs.getInt(1), rs.getLong(2), rs.getLong(3)) }.single()!!
        val expectedNet = cash.second - cash.third
        val valueDate = days.nextWorkingDay(b)

        val csv = buildString {
            appendLine("record,reference,kind,amount_piastres,fee_piastres")
            jdbc.sql("SELECT ep_collection_ref, amount, ep_fee FROM cash_collection WHERE business_date = ? ORDER BY ep_collection_ref").args(d)
                .query { rs, _ -> "D,${rs.getString(1)},CASH_COLLECTION,${rs.getLong(2)},${rs.getLong(3)}" }.list().forEach(::appendLine)
            jdbc.sql("SELECT ep_debit_ref, amount, ep_fee FROM payment WHERE business_date = ? AND source = 'EGYPT_POST_ACCOUNT' ORDER BY ep_debit_ref").args(d)
                .query { rs, _ -> "D,${rs.getString(1)},IN_APP_DEBIT,${rs.getLong(2)},${rs.getLong(3)}" }.list().forEach(::appendLine)
            jdbc.sql(
                """SELECT p.external_ref, p.amount FROM merchant_payout p JOIN settlement_batch s ON s.id = p.batch_id
                   WHERE s.business_date = ? AND p.status = 'PAID' ORDER BY p.external_ref""",
            ).args(d).query { rs, _ -> "D,${rs.getString(1)},MERCHANT_TRANSFER,${rs.getLong(2)},0" }.list().forEach(::appendLine)
            appendLine("T,$b,CASH_TOTAL,${cash.second},${cash.third}")
            appendLine("T,$b,IN_APP_DEBIT_TOTAL,${debit.second},${debit.third}")
            // Egypt Post's share of SWNTQ's merchant fees on this business date (EGYPT_POST_FEE_SHARE), net of refunds.
            val share = jdbc.sql(
                """SELECT COALESCE((SELECT SUM(ep_share) FROM payment WHERE business_date = ?), 0)
                        - COALESCE((SELECT SUM(ep_share_returned) FROM payment_refund WHERE business_date = ?), 0)""",
            ).args(d, d).query(Long::class.java).single()
            appendLine("T,$b,FEE_SHARE_TO_EGYPT_POST,$share,0")
            appendLine("T,$valueDate,EXPECTED_NET_TO_BANK,$expectedNet,0")
        }
        jdbc.sql(
            """INSERT INTO settlement_report (business_date, cash_count, cash_amount, cash_fees, debit_count, debit_amount, debit_fees,
               expected_net_to_bank, expected_value_date, content) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
               ON CONFLICT (business_date) DO UPDATE SET cash_count = EXCLUDED.cash_count, cash_amount = EXCLUDED.cash_amount,
               cash_fees = EXCLUDED.cash_fees, debit_count = EXCLUDED.debit_count, debit_amount = EXCLUDED.debit_amount,
               debit_fees = EXCLUDED.debit_fees, expected_net_to_bank = EXCLUDED.expected_net_to_bank,
               expected_value_date = EXCLUDED.expected_value_date, content = EXCLUDED.content, generated_at = now()""",
        ).args(d, cash.first, cash.second, cash.third, debit.first, debit.second, debit.third, expectedNet, Date.valueOf(valueDate), csv).update()

        val status = if (rails.submitSettlementReport(b, csv) is RailResult.Success) "SUBMITTED" else "FAILED"
        jdbc.sql("UPDATE settlement_report SET submit_status = ?, submitted_at = CASE WHEN ? = 'SUBMITTED' THEN now() END WHERE business_date = ?")
            .args(status, status, d).update()
        return SettlementReportView(b, cash.first, cash.second, cash.third, debit.first, debit.second, debit.third, expectedNet, valueDate, status)
    }

    fun reports(limit: Int): List<SettlementReportView> =
        jdbc.sql(
            """SELECT business_date, cash_count, cash_amount, cash_fees, debit_count, debit_amount, debit_fees, expected_net_to_bank,
               expected_value_date, submit_status FROM settlement_report ORDER BY business_date DESC LIMIT ?""",
        ).args(limit.coerceIn(1, 365)).query { rs, _ ->
            SettlementReportView(
                rs.getDate(1).toLocalDate(), rs.getInt(2), rs.getLong(3), rs.getLong(4), rs.getInt(5), rs.getLong(6), rs.getLong(7),
                rs.getLong(8), rs.getDate(9).toLocalDate(), rs.getString(10),
            )
        }.list()

    fun reportCsv(b: LocalDate): String =
        jdbc.sql("SELECT content FROM settlement_report WHERE business_date = ?").args(Date.valueOf(b)).query(String::class.java)
            .optional().orElseThrow { NotFound("Settlement report") }!!

    // ------------------------------------------------------------------ 3. reconciliation

    fun reconcile(b: LocalDate): List<ReconException> {
        val d = Date.valueOf(b)
        val valueDate = days.nextWorkingDay(b)
        val due = days.plusWorkingDays(valueDate, 3)
        val statement = when (val r = rails.fetchStatement(b)) {
            is RailResult.Success -> r.value
            else -> {
                raise(b, "STATEMENT_UNAVAILABLE", "Egypt Post statement for $b not available: $r", null, null, due)
                return open(b)
            }
        }
        val theirs = statement.lines.groupBy { it.kind }.mapValues { (_, v) -> v.associate { it.ref to it.amount } }

        fun match(kind: StatementKind, ours: Map<String, Long>, label: String) {
            val t = theirs[kind].orEmpty()
            for ((ref, amount) in ours) {
                val their = t[ref]
                when {
                    their == null -> raise(b, "MISSING_AT_EGYPT_POST", "$label $ref is in our records but not in Egypt Post's statement", amount, 0, due)
                    their != amount -> raise(b, "AMOUNT_MISMATCH", "$label $ref: ours $amount, Egypt Post $their", amount, their, due)
                }
            }
            for ((ref, amount) in t - ours.keys) {
                raise(b, "MISSING_IN_SWNTQ", "$label $ref is in Egypt Post's statement but not in our records", 0, amount, due)
            }
        }
        match(
            StatementKind.CASH_COLLECTION,
            jdbc.sql("SELECT ep_collection_ref, amount FROM cash_collection WHERE business_date = ?").args(d)
                .query { rs, _ -> rs.getString(1) to rs.getLong(2) }.list().toMap(),
            "Cash collection",
        )
        match(
            StatementKind.IN_APP_DEBIT,
            jdbc.sql("SELECT ep_debit_ref, amount FROM payment WHERE business_date = ? AND source = 'EGYPT_POST_ACCOUNT'").args(d)
                .query { rs, _ -> rs.getString(1) to rs.getLong(2) }.list().toMap(),
            "In-app debit",
        )
        match(
            StatementKind.MERCHANT_TRANSFER,
            jdbc.sql(
                """SELECT p.external_ref, p.amount FROM merchant_payout p JOIN settlement_batch s ON s.id = p.batch_id
                   WHERE s.business_date = ? AND p.status = 'PAID'""",
            ).args(d).query { rs, _ -> rs.getString(1) to rs.getLong(2) }.list().toMap(),
            "Merchant transfer",
        )

        // Book what reached the bank; any difference from what we expected is disputed and queued.
        val expected = jdbc.sql("SELECT COALESCE(SUM(amount - ep_fee), 0) FROM cash_collection WHERE business_date = ?").args(d)
            .query(Long::class.java).single()!!
        if (statement.netToBank > 0) {
            tx.executeWithoutResult {
                ledger.post(
                    EntryRequest(
                        "BANK_SETTLEMENT", "bank:$b",
                        listOf(
                            Leg(PlatformAccounts.SWNTQ_BANK, Side.DEBIT, statement.netToBank),
                            Leg(PlatformAccounts.EGYPT_POST_IN_TRANSIT, Side.CREDIT, statement.netToBank),
                        ),
                        reference = "value date $valueDate", description = "Egypt Post net settlement for $b",
                    ),
                )
            }
        }
        if (statement.netToBank != expected) {
            raise(b, "NET_SETTLEMENT_DIFFERENCE", "Net to bank for $b: expected $expected, Egypt Post ${statement.netToBank}",
                expected, statement.netToBank, due)
        }
        val ourEpAccount = ledger.balance(PlatformAccounts.EGYPT_POST_ACCOUNT)
        if (ourEpAccount != statement.swntqAccountClosingBalance) {
            raise(b, "EGYPT_POST_ACCOUNT_BALANCE", "SWNTQ Egypt Post account: ledger $ourEpAccount, Egypt Post ${statement.swntqAccountClosingBalance}",
                ourEpAccount, statement.swntqAccountClosingBalance, due)
        }
        val (debits, credits) = ledger.trialBalance()
        if (debits != credits) raise(b, "LEDGER_OUT_OF_BALANCE", "Ledger debits $debits, credits $credits", debits, credits, due)
        return open(b)
    }

    fun open(b: LocalDate? = null): List<ReconException> =
        jdbc.sql(
            """SELECT id, business_date, kind, detail, amount_ours, amount_theirs, disputed_amount, due_date, status
               FROM reconciliation_exception WHERE status = 'OPEN' AND (CAST(? AS DATE) IS NULL OR business_date = ?)
               ORDER BY due_date, created_at""",
        ).args(b?.let(Date::valueOf), b?.let(Date::valueOf)).query { rs, _ ->
            ReconException(
                rs.getObject(1, UUID::class.java), rs.getDate(2).toLocalDate(), rs.getString(3), rs.getString(4),
                rs.getObject(5) as Long?, rs.getObject(6) as Long?, rs.getObject(7) as Long?, rs.getDate(8)?.toLocalDate(), rs.getString(9),
            )
        }.list()

    fun resolve(id: UUID, body: ResolveBody) {
        require(body.status in setOf("RESOLVED", "WRITTEN_OFF")) { "status must be RESOLVED or WRITTEN_OFF" }
        jdbc.sql("UPDATE reconciliation_exception SET status = ?, resolution = ?, resolved_at = now() WHERE id = ? AND status = 'OPEN'")
            .args(body.status, body.resolution.take(200), id).update()
    }

    /** One open exception per (date, detail): re-running reconciliation does not duplicate the queue. */
    private fun raise(b: LocalDate, kind: String, detail: String, ours: Long?, theirs: Long?, due: LocalDate) {
        val exists = jdbc.sql("SELECT COUNT(*) FROM reconciliation_exception WHERE business_date = ? AND detail = ? AND status = 'OPEN'")
            .args(Date.valueOf(b), detail).query(Int::class.java).single()!! > 0
        if (exists) return
        val disputed = if (ours != null && theirs != null) kotlin.math.abs(ours - theirs) else null
        jdbc.sql(
            """INSERT INTO reconciliation_exception (id, business_date, kind, detail, amount_ours, amount_theirs, disputed_amount, due_date)
               VALUES (?, ?, ?, ?, ?, ?, ?, ?)""",
        ).args(UUID.randomUUID(), Date.valueOf(b), kind, detail, ours, theirs, disputed, Date.valueOf(due)).update()
        log.warn("Reconciliation {} {}: {}", b, kind, detail)
    }
}

@RestController
@RequestMapping("/v1/admin/settlement")
class SettlementController(private val settlement: SettlementService, private val audit: AuditLog) {
    @PostMapping("/merchants")
    fun merchants(@RequestParam @DateTimeFormat(iso = DateTimeFormat.ISO.DATE) date: LocalDate, req: HttpServletRequest) =
        settlement.settleMerchants(date).also { audit.record(consoleCaller(req), "SETTLEMENT_MERCHANTS_RUN", "settlement:$date", mapOf("payouts" to it.payoutsPaid)) }

    @PostMapping("/report")
    fun report(@RequestParam @DateTimeFormat(iso = DateTimeFormat.ISO.DATE) date: LocalDate, req: HttpServletRequest) =
        settlement.report(date).also { audit.record(consoleCaller(req), "SETTLEMENT_REPORT_SENT", "settlement:$date", mapOf("status" to it.submitStatus)) }

    @GetMapping("/reports")
    fun reports(@RequestParam(defaultValue = "30") limit: Int) = settlement.reports(limit)

    @GetMapping("/report.csv", produces = ["text/csv"])
    fun csv(@RequestParam @DateTimeFormat(iso = DateTimeFormat.ISO.DATE) date: LocalDate) = settlement.reportCsv(date)

    @PostMapping("/reconcile")
    fun reconcile(@RequestParam @DateTimeFormat(iso = DateTimeFormat.ISO.DATE) date: LocalDate, req: HttpServletRequest) =
        settlement.reconcile(date).also { audit.record(consoleCaller(req), "SETTLEMENT_RECONCILED", "settlement:$date", mapOf("exceptions" to it.size)) }

    @GetMapping("/exceptions")
    fun exceptions() = settlement.open()

    @PostMapping("/exceptions/{id}/resolve")
    fun resolve(@PathVariable id: UUID, @RequestBody body: ResolveBody, req: HttpServletRequest) =
        settlement.resolve(id, body).also {
            audit.record(consoleCaller(req), "SETTLEMENT_EXCEPTION_${body.status.uppercase()}", "settlement-exception:$id", mapOf("resolution" to body.resolution))
        }
}
