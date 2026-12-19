package com.swntq.rails

import java.time.LocalDate
import java.util.UUID

/**
 * Calls SWNTQ makes to Egypt Post, shaped on the signed contract (11 Feb 2024) and Annex 2 (11 Feb 2026).
 * Egypt Post builds its side to SWNTQ's specification, so this interface is that specification
 * (docs/egypt-post-api.md describes it on the wire).
 *
 * Calls in the other direction, from Egypt Post to SWNTQ (cash top-up lookup and confirmation at a
 * post office), are in [com.swntq.partner.EgyptPostPartnerController].
 *
 * Services get [RoutingEgyptPostGateway], which sends each call to [MockEgyptPostGateway] or [HttpEgyptPostGateway]
 * as configured in the back-office console (integration `egypt-post`).
 * Rules: every call carries an idempotency key; business outcomes are returned as [RailResult.Declined],
 * never thrown; only technical failures throw or time out (they become [RailResult.Unavailable]).
 */
interface EgyptPostGateway {
    /** Checks a customer's or merchant's Egypt Post current account and the status of their debit mandate. */
    fun linkAccount(req: LinkAccountRequest): RailResult<AccountLink>

    /** Current mandate status for a linked account. */
    fun mandateStatus(accountRef: String): RailResult<MandateStatus>

    /** Balance inquiry: would Egypt Post approve a debit of [amount] from this account now? */
    fun balanceInquiry(accountRef: String, amount: Long): RailResult<Boolean>

    /**
     * In-app payment: debit the customer's Egypt Post account and credit SWNTQ's Egypt Post account.
     * Approved -> [DebitApproved]; insufficient balance or no mandate -> Declined.
     */
    fun debitCustomer(req: DebitRequest): RailResult<DebitApproved>

    /**
     * Undoes an in-app debit (Egypt Post's payment/reverse). Used when SWNTQ cannot record a payment Egypt Post
     * already approved, so the customer is never charged for a payment that does not exist.
     */
    fun reverseDebit(req: ReverseRequest): RailResult<String>

    /** Pays a merchant from SWNTQ's Egypt Post account to the merchant's Egypt Post account. */
    fun transferToAccount(req: TransferRequest): RailResult<TransferReceipt>

    /** Balance of SWNTQ's own Egypt Post account (must cover at least one day of debits). */
    fun swntqAccountBalance(): RailResult<Long>

    /** SWNTQ's daily settlement report, due by the morning of the next working day. */
    fun submitSettlementReport(date: LocalDate, csv: String): RailResult<String>

    /** Egypt Post's statement for a business date: what it recorded and what it transferred to SWNTQ's bank. */
    fun fetchStatement(date: LocalDate): RailResult<EgyptPostStatement>

    fun health(): RailHealth
}

sealed interface RailResult<out T> {
    data class Success<T>(val value: T) : RailResult<T>
    data class Declined(val code: String, val reason: String) : RailResult<Nothing>
    /** [unsupported]: Egypt Post has no API for this operation yet. Not a failure: it never trips the circuit breaker. */
    data class Unavailable(val reason: String, val unsupported: Boolean = false) : RailResult<Nothing>
}

enum class MandateStatus { PENDING, ACTIVE, REJECTED, REVOKED }

data class LinkAccountRequest(
    val idempotencyKey: String, val ownerId: UUID, val nationalId: String, val phone: String, val accountNumber: String,
    val customerName: String? = null,
)
data class AccountLink(val accountRef: String, val accountMasked: String, val mandateStatus: MandateStatus, val mandateRef: String?)

data class DebitRequest(
    val idempotencyKey: String, val accountRef: String, val amount: Long, val reference: String, val businessDate: LocalDate,
    /** Egypt Post's own fee on this debit, kept at source (BenficaryFees on the wire). */
    val beneficiaryFee: Long = 0,
    /** SWNTQ's fee on this payment, for Egypt Post's records (CompanyFees on the wire). */
    val companyFee: Long = 0,
    /** Egypt Post's in-app fee as SWNTQ's fee rules see it. Internal only (never sent): lets the mock book it without a database call. */
    val expectedEgyptPostFee: Long = 0,
)
data class ReverseRequest(val idempotencyKey: String, val accountRef: String, val originalIdempotencyKey: String)
data class DebitApproved(val debitRef: String, val amount: Long)

data class TransferRequest(
    val idempotencyKey: String, val toAccountRef: String, val amount: Long, val reference: String, val businessDate: LocalDate,
)
data class TransferReceipt(val transferRef: String, val amount: Long)

enum class StatementKind { CASH_COLLECTION, IN_APP_DEBIT, MERCHANT_TRANSFER, FEE, BANK_TRANSFER }
data class StatementLine(val ref: String, val kind: StatementKind, val amount: Long)
data class EgyptPostStatement(
    val businessDate: LocalDate,
    val lines: List<StatementLine>,
    /** Net amount Egypt Post transferred (or will transfer) to SWNTQ's bank for this business date. */
    val netToBank: Long,
    val swntqAccountClosingBalance: Long,
)

data class RailHealth(val up: Boolean, val detail: String)
