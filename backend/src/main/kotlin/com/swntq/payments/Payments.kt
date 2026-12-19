package com.swntq.payments

import com.swntq.common.args
import com.swntq.common.BadRequest
import com.swntq.common.CAIRO
import com.swntq.common.Conflict
import com.swntq.common.Forbidden
import com.swntq.common.Money
import com.swntq.common.NotFound
import com.swntq.common.Unprocessable
import com.swntq.calendar.WorkingDays
import com.swntq.common.PartnerUnavailable
import com.swntq.fees.FeeCodes
import com.swntq.fees.FeeService
import com.swntq.identity.AuthService
import com.swntq.identity.EgyptPostLinkService
import com.swntq.rails.DebitRequest
import com.swntq.rails.MandateStatus
import com.swntq.rails.RailClient
import com.swntq.rails.RailResult
import com.swntq.rails.ReverseRequest
import com.swntq.identity.UserRepository
import com.swntq.ledger.AccountType
import com.swntq.ledger.EntryRequest
import com.swntq.ledger.Leg
import com.swntq.ledger.LedgerService
import com.swntq.ledger.OwnerType
import com.swntq.ledger.PlatformAccounts
import com.swntq.ledger.Side
import com.swntq.merchant.MerchantService
import com.swntq.merchant.QrCodes
import com.swntq.platform.FeaturesProperties
import org.springframework.context.ApplicationEventPublisher
import org.springframework.dao.DuplicateKeyException
import org.springframework.jdbc.core.simple.JdbcClient
import org.springframework.stereotype.Service
import org.springframework.transaction.support.TransactionTemplate
import tools.jackson.databind.ObjectMapper
import java.sql.Timestamp
import java.time.Clock
import java.time.Instant
import java.time.LocalDate
import java.util.UUID

enum class IntentStatus { CREATED, PAID, EXPIRED, CANCELLED }

data class PaymentIntent(
    val id: UUID, val merchantId: UUID, val amount: Long, val note: String?, val status: IntentStatus,
    val expiresAt: Instant, val qr: String,
)

/** What the customer sees after scanning, before confirming. */
data class Payee(
    val merchantName: String, val merchantCategory: String, val merchantCode: String,
    val intentId: UUID?, val amount: Long?, val note: String?,
)

enum class PaymentSource { WALLET, EGYPT_POST_ACCOUNT }

data class PayRequest(
    val intentId: UUID? = null,
    val merchantCode: String? = null,
    val amount: Long? = null,
    val pin: String,
    /**
     * WALLET: the SWNTQ balance (only where stored value is switched on). EGYPT_POST_ACCOUNT: debit the customer's
     * Egypt Post account now. Missing: the wallet where stored value is on, otherwise the Egypt Post account.
     */
    val source: PaymentSource? = null,
)

data class PaymentReceipt(
    val paymentId: UUID, val merchantId: UUID, val merchantName: String, val amount: Long, val fee: Long,
    val status: String, val at: Instant, val source: PaymentSource,
    /** Egypt Post debit reference when paid from the Egypt Post account. */
    val egyptPostRef: String? = null,
    /** SWNTQ balance after a WALLET payment; null when paid from the Egypt Post account. */
    val balanceAfter: Long?,
)

/** Published after the payment commits; drives the merchant's live "payment received" screen. */
data class PaymentCompleted(
    val paymentId: UUID, val merchantId: UUID, val intentId: UUID?, val amount: Long, val payerName: String?, val at: Instant,
)

@Service
class PaymentService(
    private val jdbc: JdbcClient,
    private val ledger: LedgerService,
    private val merchants: MerchantService,
    private val users: UserRepository,
    private val auth: AuthService,
    private val limits: LimitsProperties,
    private val fees: FeeService,
    private val days: WorkingDays,
    private val links: EgyptPostLinkService,
    private val rails: RailClient,
    private val tx: TransactionTemplate,
    private val events: ApplicationEventPublisher,
    private val json: ObjectMapper,
    private val clock: Clock,
    private val intentHooks: List<IntentPaidHook>,
    private val features: FeaturesProperties,
    private val devices: com.swntq.identity.DeviceService,
    private val kyc: com.swntq.identity.KycProperties,
    private val kyb: com.swntq.merchant.MerchantVerificationService,
    private val meters: io.micrometer.core.instrument.MeterRegistry,
) {
    // ------------------------------------------------------------------ merchant side

    fun createIntent(ownerId: UUID, userId: UUID, amount: Long, note: String?): PaymentIntent {
        if (amount <= 0) throw BadRequest("invalid_amount", "Amount must be positive")
        val m = merchants.requireByOwner(ownerId)
        val id = UUID.randomUUID()
        jdbc.sql(
            """INSERT INTO payment_intent (id, merchant_id, amount, note, status, created_by, expires_at)
               VALUES (?, ?, ?, ?, 'CREATED', ?, ?)""",
        ).args(id, m.id, amount, note?.take(140), userId, Timestamp.from(clock.instant().plusSeconds(limits.intentTtlSeconds))).update()
        return intent(id)!!
    }

    fun intentForMerchant(ownerId: UUID, id: UUID): PaymentIntent {
        val m = merchants.requireByOwner(ownerId)
        return intent(id)?.takeIf { it.merchantId == m.id } ?: throw NotFound("Payment request")
    }

    fun cancelIntent(ownerId: UUID, id: UUID) {
        val i = intentForMerchant(ownerId, id)
        jdbc.sql("UPDATE payment_intent SET status = 'CANCELLED' WHERE id = ? AND status = 'CREATED'").param(i.id).update()
    }

    fun merchantPayments(ownerId: UUID, limit: Int): List<Map<String, Any?>> {
        val m = merchants.requireByOwner(ownerId)
        return jdbc.sql(
            """SELECT p.id, p.amount, p.fee, p.status, p.created_at, p.intent_id, u.full_name
               FROM payment p JOIN app_user u ON u.id = p.payer_id WHERE p.merchant_id = ?
               ORDER BY p.created_at DESC LIMIT ?""",
        ).args(m.id, limit.coerceIn(1, 200)).query { rs, _ ->
            mapOf(
                "id" to rs.getObject(1, UUID::class.java), "amount" to rs.getLong(2), "fee" to rs.getLong(3),
                "net" to rs.getLong(2) - rs.getLong(3), "status" to rs.getString(4),
                "at" to rs.getTimestamp(5).toInstant(), "intentId" to rs.getObject(6, UUID::class.java),
                "payerName" to rs.getString(7),
            )
        }.list()
    }

    // ------------------------------------------------------------------ customer side

    fun resolve(qr: String): Payee {
        PaymentLinkService.codeIn(qr)?.let { code ->
            val id = jdbc.sql("SELECT id FROM payment_intent WHERE link_code = ?").param(code).query(UUID::class.java)
                .optional().orElseThrow { NotFound("Payment link") }
            return resolve(QrCodes.forIntent(id))
        }
        val rest = qr.trim().removePrefix(QrCodes.PREFIX)
        return when {
            rest.startsWith("i/") -> {
                val id = runCatching { UUID.fromString(rest.removePrefix("i/")) }.getOrNull() ?: throw NotFound("Payment request")
                val i = intent(id) ?: throw NotFound("Payment request")
                if (i.status != IntentStatus.CREATED || i.expiresAt.isBefore(clock.instant())) {
                    throw Conflict("intent_not_payable", "This payment request is no longer valid")
                }
                val m = merchants.find(i.merchantId)!!
                Payee(m.name, m.category, m.staticQrCode, i.id, i.amount, i.note)
            }
            rest.startsWith("m/") -> {
                val m = merchants.findByCode(rest.removePrefix("m/")) ?: throw NotFound("Merchant")
                Payee(m.name, m.category, m.staticQrCode, null, null, null)
            }
            else -> throw BadRequest("invalid_qr", "This is not an SWNTQ code")
        }
    }

    /**
     * Pays a merchant from the customer's wallet. Safe to retry: the same [idempotencyKey] from the same
     * customer always returns the first result and never charges twice.
     */
    fun pay(payerId: UUID, idempotencyKey: String, body: PayRequest, deviceId: UUID? = null): PaymentReceipt {
        val sample = io.micrometer.core.instrument.Timer.start(meters)
        var result = "error"
        try {
            return payCounted(payerId, idempotencyKey, body, deviceId).also { result = "success" }
        } catch (e: com.swntq.common.ApiException) {
            result = e.code
            throw e
        } finally {
            val source = (body.source ?: if (features.storedValue) PaymentSource.WALLET else PaymentSource.EGYPT_POST_ACCOUNT).name
            meters.counter("swntq.payments", "source", source, "result", result).increment()
            sample.stop(io.micrometer.core.instrument.Timer.builder("swntq.payment.duration").tag("source", source).publishPercentileHistogram().register(meters))
        }
    }

    private fun payCounted(payerId: UUID, idempotencyKey: String, body: PayRequest, deviceId: UUID?): PaymentReceipt {
        if (idempotencyKey.length !in 8..100) throw BadRequest("invalid_idempotency_key", "Idempotency-Key must be 8 to 100 characters")
        val source = body.source ?: if (features.storedValue) PaymentSource.WALLET else PaymentSource.EGYPT_POST_ACCOUNT
        if (source == PaymentSource.WALLET && !features.storedValue) {
            throw Unprocessable("stored_value_disabled", "Pay from your Egypt Post account")
        }
        val req = body.copy(source = source)
        val entryKey = "pay:$payerId:$idempotencyKey"
        existing(entryKey)?.let { return it }

        // Outside the payment transaction so wrong tries are always counted.
        auth.verifyPin(payerId, req.pin)

        val debited = DebitedHolder()
        val (receipt, event) = try {
            tx.execute { payInTx(payerId, entryKey, req, debited, deviceId) }!!
        } catch (e: DuplicateKeyException) {
            return existing(entryKey) ?: throw Conflict("payment_in_progress", "This payment is already being processed")
        } catch (e: Exception) {
            // Egypt Post took the money but SWNTQ could not record the payment: give it back, so the customer is
            // never charged for a payment that does not exist. Same key on retry, so it is reversed at most once.
            debited.accountRef?.let { ref ->
                val r = rails.reverseDebit(ReverseRequest("reverse:$entryKey", ref, entryKey))
                if (r !is RailResult.Success) log.error("Could not reverse Egypt Post debit {} after a failed payment: {}", entryKey, r)
            }
            throw e
        }
        events.publishEvent(event)
        return receipt
    }

    private class DebitedHolder { var accountRef: String? = null }
    private val log = org.slf4j.LoggerFactory.getLogger(javaClass)

    private fun payInTx(payerId: UUID, entryKey: String, req: PayRequest, debited: DebitedHolder, deviceId: UUID?): Pair<PaymentReceipt, PaymentCompleted> {
        val payer = users.find(payerId)!!
        val (merchant, amount, intentId) = when {
            req.intentId != null -> {
                val i = jdbc.sql("SELECT merchant_id, amount, status, expires_at FROM payment_intent WHERE id = ? FOR UPDATE")
                    .param(req.intentId).query { rs, _ ->
                        listOf(rs.getObject(1, UUID::class.java), rs.getLong(2), rs.getString(3), rs.getTimestamp(4).toInstant())
                    }.optional().orElseThrow { NotFound("Payment request") }
                if (i[2] != "CREATED" || (i[3] as Instant).isBefore(clock.instant())) {
                    throw Conflict("intent_not_payable", "This payment request is no longer valid")
                }
                if (req.amount != null && req.amount != i[1]) throw BadRequest("amount_mismatch", "Amount does not match the request")
                Triple(merchants.find(i[0] as UUID)!!, i[1] as Long, req.intentId)
            }
            req.merchantCode != null -> {
                val m = merchants.findByCode(req.merchantCode) ?: throw NotFound("Merchant")
                val a = req.amount ?: throw BadRequest("amount_required", "Enter an amount")
                Triple(m, a, null)
            }
            else -> throw BadRequest("payee_required", "Scan a merchant code first")
        }
        if (amount <= 0) throw BadRequest("invalid_amount", "Amount must be positive")
        if (merchant.ownerId == payerId) throw Forbidden("self_payment", "You cannot pay yourself")

        val tier = limits.forTier(payer.kycTier)
        if (amount > tier.perPayment) {
            throw Unprocessable("limit_per_payment", "Above your per-payment limit of EGP ${Money.toEgp(tier.perPayment)}")
        }
        val dayStart = LocalDate.now(clock.withZone(CAIRO)).atStartOfDay(CAIRO).toInstant()
        val spentToday = jdbc.sql("SELECT COALESCE(SUM(amount), 0) FROM payment WHERE payer_id = ? AND created_at >= ?")
            .args(payerId, Timestamp.from(dayStart)).query(Long::class.java).single()
        if (spentToday + amount > tier.daily) {
            throw Unprocessable("limit_daily", "Above your daily limit of EGP ${Money.toEgp(tier.daily)}")
        }
        // A phone signed in recently on an account that already had one: smaller limits for the first hours (SIM swap, stolen code).
        deviceId?.let { devices.restrictedUntil(payerId, it) }?.let { until ->
            if (amount > kyc.newDevicePerPayment || spentToday + amount > kyc.newDeviceDaily) {
                throw Unprocessable(
                    "new_device_limit",
                    "This phone was signed in recently, so payments above EGP ${Money.toEgp(kyc.newDevicePerPayment)} " +
                        "(EGP ${Money.toEgp(kyc.newDeviceDaily)} a day) wait until ${until.atZone(CAIRO).toLocalDateTime().withNano(0).toString().replace('T', ' ')} Cairo time",
                )
            }
        }
        kyb.checkCap(merchant.id, amount)

        val now = clock.instant()
        val businessDate = days.businessDate(now)
        val split = fees.merchantFeeSplit(amount, merchant.feeBps, now)
        val fee = split.fee
        val pending = ledger.accountId(OwnerType.MERCHANT, merchant.id, AccountType.MERCHANT_PENDING)!!
        val paymentId = UUID.randomUUID()
        val wallet = ledger.accountId(OwnerType.CUSTOMER, payerId, AccountType.WALLET)!!
        var epDebitRef: String? = null
        var epFee = 0L

        // SWNTQ's fee is split at the moment of payment: SWNTQ's part is revenue, Egypt Post's part is owed to it.
        fun MutableList<Leg>.feeLegs() {
            if (split.swntqShare > 0) add(Leg(PlatformAccounts.SWNTQ_REVENUE, Side.CREDIT, split.swntqShare))
            if (split.egyptPostShare > 0) add(Leg(PlatformAccounts.EGYPT_POST_PAYABLE, Side.CREDIT, split.egyptPostShare))
        }
        val legs = when (req.source!!) {
            PaymentSource.WALLET -> buildList {
                add(Leg(wallet, Side.DEBIT, amount))
                add(Leg(pending, Side.CREDIT, amount - fee))
                feeLegs()
            }
            PaymentSource.EGYPT_POST_ACCOUNT -> {
                val link = links.get("CUSTOMER", payerId)
                    ?: throw Unprocessable("egypt_post_not_linked", "Link your Egypt Post account first")
                if (link.mandateStatus != MandateStatus.ACTIVE) {
                    throw Unprocessable("mandate_not_active", "Your Egypt Post debit authorization is not active yet")
                }
                // Same key on every retry, so Egypt Post never debits twice for one payment.
                // Read here, on the request's own connection: the gateway call runs on another thread.
                epFee = fees.fee(FeeCodes.EGYPT_POST_IN_APP_DEBIT, amount, now)
                val debit = rails.debitCustomer(DebitRequest(
                    entryKey, link.accountRef, amount, paymentId.toString(), businessDate,
                    companyFee = fee, expectedEgyptPostFee = epFee,
                ))
                when (debit) {
                    is RailResult.Success -> { epDebitRef = debit.value.debitRef; debited.accountRef = link.accountRef }
                    is RailResult.Declined -> throw Unprocessable(
                        if (debit.code == "insufficient_balance") "insufficient_funds" else "egypt_post_declined", debit.reason,
                    )
                    is RailResult.Unavailable -> throw PartnerUnavailable("Egypt Post did not confirm the payment. Retry to check its status")
                }
                buildList {
                    add(Leg(PlatformAccounts.EGYPT_POST_ACCOUNT, Side.DEBIT, amount))
                    add(Leg(pending, Side.CREDIT, amount - fee))
                    feeLegs()
                    if (epFee > 0) {
                        add(Leg(PlatformAccounts.EGYPT_POST_FEES, Side.DEBIT, epFee))
                        add(Leg(PlatformAccounts.EGYPT_POST_ACCOUNT, Side.CREDIT, epFee))
                    }
                }
            }
        }
        val entry = ledger.post(EntryRequest("PAYMENT", entryKey, legs, reference = epDebitRef ?: paymentId.toString(), description = merchant.name))

        jdbc.sql(
            """INSERT INTO payment (id, intent_id, payer_id, merchant_id, amount, fee, status, journal_entry_id, source,
               ep_debit_ref, ep_fee, ep_share, business_date) VALUES (?, ?, ?, ?, ?, ?, 'COMPLETED', ?, ?, ?, ?, ?, ?)""",
        ).args(paymentId, intentId, payerId, merchant.id, amount, fee, entry.id, req.source.name, epDebitRef, epFee,
            split.egyptPostShare, java.sql.Date.valueOf(businessDate)).update()
        if (intentId != null) {
            jdbc.sql("UPDATE payment_intent SET status = 'PAID' WHERE id = ?").param(intentId).update()
            intentHooks.forEach { it.onIntentPaid(intentId, paymentId, amount, payerId, payer.fullName) }
        }

        val event = PaymentCompleted(paymentId, merchant.id, intentId, amount, payer.fullName, now)
        jdbc.sql("INSERT INTO outbox_event (topic, key, payload) VALUES ('payment.completed', ?, ?)")
            .args(merchant.id.toString(), json.writeValueAsString(event)).update()

        val receipt = PaymentReceipt(
            paymentId, merchant.id, merchant.name, amount, fee, "COMPLETED", now, req.source,
            egyptPostRef = epDebitRef,
            balanceAfter = if (req.source == PaymentSource.WALLET) ledger.balance(wallet) else null,
        )
        return receipt to event
    }

    /** The customer's own payments, newest first, with refunds: their history when there is no SWNTQ balance. */
    fun customerPayments(payerId: UUID, limit: Int): List<Map<String, Any?>> =
        jdbc.sql(
            """SELECT p.id, m.name, m.category, p.amount, p.status, p.source, p.created_at, p.ep_debit_ref,
                      COALESCE((SELECT SUM(r.amount) FROM payment_refund r WHERE r.payment_id = p.id), 0)
               FROM payment p JOIN merchant m ON m.id = p.merchant_id WHERE p.payer_id = ?
               ORDER BY p.created_at DESC LIMIT ?""",
        ).args(payerId, limit.coerceIn(1, 100)).query { rs, _ ->
            mapOf(
                "id" to rs.getObject(1, UUID::class.java), "merchantName" to rs.getString(2), "merchantCategory" to rs.getString(3),
                "amount" to rs.getLong(4), "status" to rs.getString(5), "source" to rs.getString(6),
                "at" to rs.getTimestamp(7).toInstant(), "egyptPostRef" to rs.getString(8), "refunded" to rs.getLong(9),
            )
        }.list()

    private fun existing(entryKey: String): PaymentReceipt? =
        jdbc.sql(
            """SELECT p.id, p.merchant_id, m.name, p.amount, p.fee, p.status, p.created_at, p.source, p.ep_debit_ref,
                      (SELECT po.balance_after FROM posting po JOIN ledger_account a ON a.id = po.account_id
                       WHERE po.entry_id = e.id AND a.type = 'WALLET') AS wallet_after
               FROM journal_entry e JOIN payment p ON p.journal_entry_id = e.id JOIN merchant m ON m.id = p.merchant_id
               WHERE e.idempotency_key = ?""",
        ).param(entryKey).query { rs, _ ->
            PaymentReceipt(
                rs.getObject(1, UUID::class.java), rs.getObject(2, UUID::class.java), rs.getString(3), rs.getLong(4),
                rs.getLong(5), rs.getString(6), rs.getTimestamp(7).toInstant(), PaymentSource.valueOf(rs.getString(8)),
                egyptPostRef = rs.getString(9), balanceAfter = rs.getObject(10) as Long?,
            )
        }.optional().orElse(null)

    private fun intent(id: UUID): PaymentIntent? =
        jdbc.sql("SELECT id, merchant_id, amount, note, status, expires_at FROM payment_intent WHERE id = ?").param(id)
            .query { rs, _ ->
                val status = IntentStatus.valueOf(rs.getString(5))
                val expires = rs.getTimestamp(6).toInstant()
                PaymentIntent(
                    rs.getObject(1, UUID::class.java), rs.getObject(2, UUID::class.java), rs.getLong(3), rs.getString(4),
                    if (status == IntentStatus.CREATED && expires.isBefore(clock.instant())) IntentStatus.EXPIRED else status,
                    expires, QrCodes.forIntent(rs.getObject(1, UUID::class.java)),
                )
            }.optional().orElse(null)
}
