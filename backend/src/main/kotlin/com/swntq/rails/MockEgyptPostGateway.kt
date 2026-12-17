package com.swntq.rails

import com.swntq.fees.FeeCodes
import com.swntq.fees.FeeService
import org.slf4j.LoggerFactory
import org.springframework.boot.autoconfigure.condition.ConditionalOnProperty
import org.springframework.stereotype.Component
import java.time.LocalDate
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicLong

/**
 * A sandbox stand-in for Egypt Post that follows the signed contract's flows. Idempotent, with latency,
 * and with fixed values that trigger each failure so apps and tests can exercise every path:
 *
 *  - account number ending 0000: debit mandate PENDING; ending 1111: mandate REJECTED
 *  - account number ending 9999: account balance only EGP 10.00 (others start with EGP 5,000)
 *  - debit or transfer of EGP 13.13 (1313 piastres): declined
 *  - debit or transfer of EGP 99.99 (9999 piastres): Egypt Post does not answer (timeout)
 *
 * State lives in memory, so it resets when the backend restarts.
 */
@Component
@ConditionalOnProperty(name = ["swntq.rails.egypt-post.mode"], havingValue = "mock", matchIfMissing = true)
class MockEgyptPostGateway(private val props: RailsProperties, private val fees: FeeService) : EgyptPostGateway {
    private val log = LoggerFactory.getLogger(javaClass)
    private val seq = AtomicLong(100_000)

    private class Account(val ref: String, val number: String, var mandate: MandateStatus, val balance: AtomicLong)
    private val accounts = ConcurrentHashMap<String, Account>()
    private val links = ConcurrentHashMap<String, AccountLink>()
    private val debits = ConcurrentHashMap<String, Pair<LocalDate, DebitApproved>>()
    private val transfers = ConcurrentHashMap<String, Pair<LocalDate, TransferReceipt>>()
    private val cash = ConcurrentHashMap<String, Triple<LocalDate, Long, Long>>()  // ref -> date, amount, fee
    private val reports = ConcurrentHashMap<LocalDate, String>()
    private val swntqAccount = AtomicLong(props.egyptPost.mockOpeningBalance)

    companion object {
        const val DECLINE_AMOUNT = 1313L
        const val TIMEOUT_AMOUNT = 9999L
    }

    override fun linkAccount(req: LinkAccountRequest): RailResult<AccountLink> {
        latency()
        links[req.idempotencyKey]?.let { return RailResult.Success(it) }
        if (!req.accountNumber.matches(Regex("^\\d{10,16}$"))) {
            return RailResult.Declined("invalid_account", "Egypt Post account number must be 10 to 16 digits")
        }
        val mandate = when {
            req.accountNumber.endsWith("0000") -> MandateStatus.PENDING
            req.accountNumber.endsWith("1111") -> MandateStatus.REJECTED
            else -> MandateStatus.ACTIVE
        }
        val opening = if (req.accountNumber.endsWith("9999")) 1_000L else 500_000L
        val acc = accounts.values.firstOrNull { it.number == req.accountNumber }
            ?: Account("EPA-${seq.incrementAndGet()}", req.accountNumber, mandate, AtomicLong(opening)).also { accounts[it.ref] = it }
        val link = AccountLink(acc.ref, "****" + req.accountNumber.takeLast(4), acc.mandate, "MND-${seq.incrementAndGet()}")
        links[req.idempotencyKey] = link
        return RailResult.Success(link)
    }

    override fun mandateStatus(accountRef: String): RailResult<MandateStatus> {
        latency()
        val acc = accounts[accountRef] ?: return RailResult.Declined("unknown_account", "Unknown account")
        return RailResult.Success(acc.mandate)
    }

    override fun balanceInquiry(accountRef: String, amount: Long): RailResult<Boolean> {
        latency()
        val acc = accounts[accountRef] ?: return RailResult.Declined("unknown_account", "Unknown account")
        return RailResult.Success(acc.mandate == MandateStatus.ACTIVE && acc.balance.get() >= amount)
    }

    override fun debitCustomer(req: DebitRequest): RailResult<DebitApproved> {
        latency()
        debits[req.idempotencyKey]?.let { return RailResult.Success(it.second) }
        when (req.amount) {
            DECLINE_AMOUNT -> return RailResult.Declined("debit_rejected", "Egypt Post rejected the debit (mock)")
            TIMEOUT_AMOUNT -> hang()
        }
        val acc = accounts[req.accountRef] ?: return RailResult.Declined("unknown_account", "Unknown account")
        if (acc.mandate != MandateStatus.ACTIVE) return RailResult.Declined("no_mandate", "Debit mandate is not active")
        synchronized(acc) {
            debits[req.idempotencyKey]?.let { return RailResult.Success(it.second) }
            if (acc.balance.get() < req.amount) {
                return RailResult.Declined("insufficient_balance", "Not enough balance in the Egypt Post account")
            }
            acc.balance.addAndGet(-req.amount)
            // In-app debits land in SWNTQ's Egypt Post account; Egypt Post's in-app fee (if any) is taken from it.
            swntqAccount.addAndGet(req.amount - fees.fee(FeeCodes.EGYPT_POST_IN_APP_DEBIT, req.amount))
            val approved = DebitApproved("EPD-${seq.incrementAndGet()}", req.amount)
            debits[req.idempotencyKey] = req.businessDate to approved
            return RailResult.Success(approved)
        }
    }

    private val reversals = ConcurrentHashMap<String, String>()

    override fun reverseDebit(req: ReverseRequest): RailResult<String> {
        latency()
        reversals[req.originalIdempotencyKey]?.let { return RailResult.Success(it) }
        val (_, debit) = debits[req.originalIdempotencyKey] ?: return RailResult.Declined("reference_not_found", "No such debit (mock)")
        val acc = accounts[req.accountRef] ?: return RailResult.Declined("registration_not_found", "Unknown account (mock)")
        synchronized(acc) {
            reversals[req.originalIdempotencyKey]?.let { return RailResult.Success(it) }
            acc.balance.addAndGet(debit.amount)
            swntqAccount.addAndGet(-debit.amount)
            return RailResult.Success("EPR-${seq.incrementAndGet()}".also { reversals[req.originalIdempotencyKey] = it })
        }
    }

    override fun transferToAccount(req: TransferRequest): RailResult<TransferReceipt> {
        latency()
        transfers[req.idempotencyKey]?.let { return RailResult.Success(it.second) }
        when (req.amount) {
            DECLINE_AMOUNT -> return RailResult.Declined("transfer_rejected", "Destination account rejected (mock)")
            TIMEOUT_AMOUNT -> hang()
        }
        val to = accounts[req.toAccountRef] ?: return RailResult.Declined("unknown_account", "Unknown account")
        synchronized(swntqAccount) {
            transfers[req.idempotencyKey]?.let { return RailResult.Success(it.second) }
            if (swntqAccount.get() < req.amount) {
                return RailResult.Declined("insufficient_prefund", "SWNTQ's Egypt Post account balance is too low")
            }
            swntqAccount.addAndGet(-req.amount)
            to.balance.addAndGet(req.amount)
            val receipt = TransferReceipt("EPX-${seq.incrementAndGet()}", req.amount)
            transfers[req.idempotencyKey] = req.businessDate to receipt
            return RailResult.Success(receipt)
        }
    }

    override fun swntqAccountBalance(): RailResult<Long> {
        latency()
        return RailResult.Success(swntqAccount.get())
    }

    override fun submitSettlementReport(date: LocalDate, csv: String): RailResult<String> {
        latency()
        reports[date] = csv
        return RailResult.Success("EPR-$date")
    }

    override fun fetchStatement(date: LocalDate): RailResult<EgyptPostStatement> {
        latency()
        val lines = mutableListOf<StatementLine>()
        var net = 0L
        for ((ref, c) in cash) if (c.first == date) {
            lines += StatementLine(ref, StatementKind.CASH_COLLECTION, c.second)
            lines += StatementLine("$ref-FEE", StatementKind.FEE, c.third)
            net += c.second - c.third
        }
        for ((_, d) in debits) if (d.first == date) {
            lines += StatementLine(d.second.debitRef, StatementKind.IN_APP_DEBIT, d.second.amount)
            val fee = fees.fee(FeeCodes.EGYPT_POST_IN_APP_DEBIT, d.second.amount)
            if (fee > 0) lines += StatementLine("${d.second.debitRef}-FEE", StatementKind.FEE, fee)
        }
        for ((_, t) in transfers) if (t.first == date) {
            lines += StatementLine(t.second.transferRef, StatementKind.MERCHANT_TRANSFER, t.second.amount)
        }
        if (net != 0L) lines += StatementLine("EPB-$date", StatementKind.BANK_TRANSFER, net)
        return RailResult.Success(EgyptPostStatement(date, lines.sortedBy { it.ref }, net, swntqAccount.get()))
    }

    override fun health() = RailHealth(true, "mock")

    /** Called by the mock post office (dev only) when a clerk takes cash: Egypt Post's own record of it. */
    fun recordCashCollection(ref: String, businessDate: LocalDate, amount: Long, fee: Long) {
        cash.putIfAbsent(ref, Triple(businessDate, amount, fee))
    }

    /** Test hook: what SWNTQ last reported for a date. */
    fun reportFor(date: LocalDate): String? = reports[date]

    private fun latency() {
        val ms = props.egyptPost.mockLatencyMs
        if (ms > 0) Thread.sleep(ms)
    }

    /** Simulates Egypt Post not answering: waits past the client timeout, then fails without any effect. */
    private fun hang(): Nothing {
        log.info("Mock Egypt Post: simulating a hang")
        Thread.sleep(props.egyptPost.timeoutMs * 2)
        throw IllegalStateException("simulated Egypt Post hang")
    }
}
