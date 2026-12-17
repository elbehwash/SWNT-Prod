package com.swntq.payments

import com.swntq.calendar.WorkingDays
import com.swntq.common.Conflict
import com.swntq.common.NotFound
import com.swntq.common.PartnerUnavailable
import com.swntq.identity.EgyptPostLinkService
import com.swntq.platform.FeaturesProperties
import com.swntq.rails.RailClient
import com.swntq.rails.RailResult
import com.swntq.rails.TransferRequest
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

data class RefundResult(
    val refundId: UUID, val amount: Long, val feeReturned: Long,
    /** The customer's SWNTQ balance after the refund; null when the refund went back to their Egypt Post account. */
    val walletBalanceAfter: Long?,
    val refundedTo: String = "WALLET",
)

/**
 * PAY-08: returns money from a merchant to the customer, as a new journal entry (never an edit).
 *
 * The merchant's share comes from its pending balance while the payment is unsettled, otherwise from its available
 * balance. The merchant fee is returned in proportion, and so is Egypt Post's share of it, so the merchant does not
 * pay a fee on refunded sales.
 *
 * Where to: with stored value switched off, a payment made from the customer's Egypt Post account goes back to that
 * account (SWNTQ's Egypt Post account transfers it). Otherwise the refund goes to the SWNTQ wallet.
 */
@Service
class RefundService(
    private val jdbc: JdbcClient,
    private val ledger: LedgerService,
    private val days: WorkingDays,
    private val clock: Clock,
    private val features: FeaturesProperties,
    private val links: EgyptPostLinkService,
    private val rails: RailClient,
) {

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
        val shareReturned = Math.floorDiv(p.epShare * amount + p.amount / 2, p.amount).coerceAtMost(feeReturned)
        val merchantShare = amount - feeReturned
        val from = if (p.settledOn == null) AccountType.MERCHANT_PENDING else AccountType.MERCHANT_AVAILABLE
        val toPostAccount = !features.storedValue && p.source == "EGYPT_POST_ACCOUNT"
        val postAccountRef = if (toPostAccount) {
            links.get("CUSTOMER", p.payerId)?.accountRef
                ?: throw Unprocessable("egypt_post_not_linked", "The customer's Egypt Post account is no longer linked. Refund in cash instead")
        } else null
        val wallet = if (toPostAccount) null else ledger.ensureAccount(OwnerType.CUSTOMER, p.payerId, AccountType.WALLET)
        val legs = buildList {
            if (merchantShare > 0) add(Leg(ledger.accountId(OwnerType.MERCHANT, p.merchantId, from)!!, Side.DEBIT, merchantShare))
            if (feeReturned - shareReturned > 0) add(Leg(PlatformAccounts.SWNTQ_REVENUE, Side.DEBIT, feeReturned - shareReturned))
            if (shareReturned > 0) add(Leg(PlatformAccounts.EGYPT_POST_PAYABLE, Side.DEBIT, shareReturned))
            add(Leg(wallet ?: PlatformAccounts.EGYPT_POST_ACCOUNT, Side.CREDIT, amount))
        }
        val entry = try {
            ledger.post(EntryRequest("REFUND", "refund:$idempotencyKey", legs, reference = paymentId.toString(), description = reason?.take(120)))
        } catch (e: InsufficientFunds) {
            throw Unprocessable("refund_exceeds_balance", "This sale was already paid out to the merchant's Egypt Post account. Refund in cash instead")
        }
        val refundedTo = if (toPostAccount) "EGYPT_POST_ACCOUNT" else "WALLET"
        if (entry.replayed) {
            val r = jdbc.sql("SELECT id, amount, fee_returned FROM payment_refund WHERE journal_entry_id = ?").param(entry.id)
                .query { rs, _ -> Triple(rs.getObject(1, UUID::class.java), rs.getLong(2), rs.getLong(3)) }.single()
            return RefundResult(r.first, r.second, r.third, wallet?.let(ledger::balance), refundedTo)
        }
        val now = clock.instant()
        val businessDate = days.businessDate(now)
        // Egypt Post moves the money last, inside this transaction: if it declines, nothing above is kept. The key is
        // the refund's own key, so a retry after a timeout cannot transfer twice.
        val transferRef = postAccountRef?.let { ref ->
            when (val t = rails.transferToAccount(TransferRequest("refund:$idempotencyKey", ref, amount, paymentId.toString(), businessDate))) {
                is RailResult.Success -> t.value.transferRef
                is RailResult.Declined -> throw Unprocessable("egypt_post_declined", t.reason)
                is RailResult.Unavailable -> throw PartnerUnavailable("Egypt Post did not confirm the refund. Retry with the same key to check it")
            }
        }
        val id = UUID.randomUUID()
        jdbc.sql(
            """INSERT INTO payment_refund (id, payment_id, merchant_id, payer_id, amount, fee_returned, ep_share_returned, from_account,
               journal_entry_id, business_date, reason, refunded_to, ep_transfer_ref) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)""",
        ).args(id, paymentId, p.merchantId, p.payerId, amount, feeReturned, shareReturned, from.name, entry.id, Date.valueOf(businessDate),
            reason?.take(200), refundedTo, transferRef).update()
        return RefundResult(id, amount, feeReturned, wallet?.let(ledger::balance), refundedTo)
    }

    private data class P(
        val merchantId: UUID, val payerId: UUID, val amount: Long, val fee: Long, val settledOn: java.time.LocalDate?,
        val source: String, val epShare: Long,
    )

    private fun payment(id: UUID, lock: Boolean = false): P =
        jdbc.sql("SELECT merchant_id, payer_id, amount, fee, settled_on, status, source, ep_share FROM payment WHERE id = ?" + if (lock) " FOR UPDATE" else "")
            .param(id).query { rs, _ ->
                if (rs.getString(6) != "COMPLETED") throw Conflict("payment_not_refundable", "This payment cannot be refunded")
                P(rs.getObject(1, UUID::class.java), rs.getObject(2, UUID::class.java), rs.getLong(3), rs.getLong(4), rs.getDate(5)?.toLocalDate(),
                    rs.getString(7), rs.getLong(8))
            }.optional().orElseThrow { NotFound("Payment") }

    private fun refunded(paymentId: UUID): Long =
        jdbc.sql("SELECT COALESCE(SUM(amount), 0) FROM payment_refund WHERE payment_id = ?").param(paymentId).query(Long::class.java).single()!!
}
