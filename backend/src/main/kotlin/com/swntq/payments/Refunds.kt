package com.swntq.payments

import com.swntq.calendar.WorkingDays
import com.swntq.common.Conflict
import com.swntq.common.NotFound
import com.swntq.common.Unprocessable
import com.swntq.common.args
import com.swntq.ledger.AccountType
import com.swntq.ledger.EntryRequest
import com.swntq.ledger.InsufficientFunds
import com.swntq.ledger.Leg
import com.swntq.ledger.LedgerService
import com.swntq.ledger.OwnerType
import com.swntq.ledger.PlatformAccounts
import com.swntq.ledger.Side
import org.springframework.jdbc.core.simple.JdbcClient
import org.springframework.stereotype.Service
import org.springframework.transaction.annotation.Propagation
import org.springframework.transaction.annotation.Transactional
import java.sql.Date
import java.time.Clock
import java.util.UUID

/**
 * Called inside the payment transaction when a payment request (intent) is paid, so the point of sale records it
 * atomically with the money movement. Throwing aborts the payment: the customer is not charged.
 */
interface IntentPaidHook {
    fun onIntentPaid(intentId: UUID, paymentId: UUID, amount: Long, payerId: UUID, payerName: String?)
}

data class RefundResult(val refundId: UUID, val amount: Long, val feeReturned: Long, val walletBalanceAfter: Long)

/**
 * PAY-08: returns money from a merchant to the customer's SWNTQ wallet, as a new journal entry (never an edit).
 *
 * The merchant's share comes from its pending balance while the payment is unsettled, otherwise from its available
 * balance. The merchant fee is returned in proportion, so the merchant does not pay a fee on refunded sales.
 * Payments made from the customer's Egypt Post account are also refunded to the SWNTQ wallet.
 */
@Service
class RefundService(private val jdbc: JdbcClient, private val ledger: LedgerService, private val days: WorkingDays, private val clock: Clock) {

    fun refundable(paymentId: UUID): Long {
        val p = payment(paymentId)
        return p.amount - refunded(paymentId)
    }

    @Transactional(propagation = Propagation.REQUIRED)
    fun refund(paymentId: UUID, amount: Long, idempotencyKey: String, reason: String?): RefundResult {
        val p = payment(paymentId, lock = true)
        val already = refunded(paymentId)
        if (amount <= 0 || amount > p.amount - already) throw Unprocessable("refund_too_large", "Refund is more than what is left of this payment")
        val feeReturned = Math.floorDiv(p.fee * amount + p.amount / 2, p.amount)
        val merchantShare = amount - feeReturned
        val from = if (p.settledOn == null) AccountType.MERCHANT_PENDING else AccountType.MERCHANT_AVAILABLE
        val wallet = ledger.ensureAccount(OwnerType.CUSTOMER, p.payerId, AccountType.WALLET)
        val legs = buildList {
            if (merchantShare > 0) add(Leg(ledger.accountId(OwnerType.MERCHANT, p.merchantId, from)!!, Side.DEBIT, merchantShare))
            if (feeReturned > 0) add(Leg(PlatformAccounts.SWNTQ_REVENUE, Side.DEBIT, feeReturned))
            add(Leg(wallet, Side.CREDIT, amount))
        }
        val entry = try {
            ledger.post(EntryRequest("REFUND", "refund:$idempotencyKey", legs, reference = paymentId.toString(), description = reason?.take(120)))
        } catch (e: InsufficientFunds) {
            throw Unprocessable("refund_exceeds_balance", "This sale was already paid out to the merchant's Egypt Post account. Refund in cash instead")
        }
        if (entry.replayed) {
            val r = jdbc.sql("SELECT id, amount, fee_returned FROM payment_refund WHERE journal_entry_id = ?").param(entry.id)
                .query { rs, _ -> Triple(rs.getObject(1, UUID::class.java), rs.getLong(2), rs.getLong(3)) }.single()
            return RefundResult(r.first, r.second, r.third, ledger.balance(wallet))
        }
        val id = UUID.randomUUID()
        val now = clock.instant()
        jdbc.sql(
            """INSERT INTO payment_refund (id, payment_id, merchant_id, payer_id, amount, fee_returned, from_account, journal_entry_id,
               business_date, reason) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)""",
        ).args(id, paymentId, p.merchantId, p.payerId, amount, feeReturned, from.name, entry.id, Date.valueOf(days.businessDate(now)), reason?.take(200)).update()
        return RefundResult(id, amount, feeReturned, ledger.balance(wallet))
    }

    private data class P(val merchantId: UUID, val payerId: UUID, val amount: Long, val fee: Long, val settledOn: java.time.LocalDate?)

    private fun payment(id: UUID, lock: Boolean = false): P =
        jdbc.sql("SELECT merchant_id, payer_id, amount, fee, settled_on, status FROM payment WHERE id = ?" + if (lock) " FOR UPDATE" else "")
            .param(id).query { rs, _ ->
                if (rs.getString(6) != "COMPLETED") throw Conflict("payment_not_refundable", "This payment cannot be refunded")
                P(rs.getObject(1, UUID::class.java), rs.getObject(2, UUID::class.java), rs.getLong(3), rs.getLong(4), rs.getDate(5)?.toLocalDate())
            }.optional().orElseThrow { NotFound("Payment") }

    private fun refunded(paymentId: UUID): Long =
        jdbc.sql("SELECT COALESCE(SUM(amount), 0) FROM payment_refund WHERE payment_id = ?").param(paymentId).query(Long::class.java).single()!!
}
