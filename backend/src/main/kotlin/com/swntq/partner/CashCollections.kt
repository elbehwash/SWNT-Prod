package com.swntq.partner

import com.swntq.calendar.WorkingDays
import com.swntq.common.BadRequest
import com.swntq.common.Conflict
import com.swntq.common.NotFound
import com.swntq.common.Unprocessable
import com.swntq.common.Unauthorized
import com.swntq.common.PartnerUnavailable
import com.swntq.integrations.IntegrationStore
import com.swntq.rails.EgyptPostIntegration
import com.swntq.common.args
import com.swntq.fees.FeeCodes
import com.swntq.fees.FeeService
import com.swntq.identity.NationalIds
import com.swntq.identity.Phone
import com.swntq.identity.Role
import com.swntq.identity.UserRepository
import com.swntq.ledger.AccountType
import com.swntq.ledger.EntryRequest
import com.swntq.ledger.Leg
import com.swntq.ledger.LedgerService
import com.swntq.ledger.OwnerType
import com.swntq.ledger.PlatformAccounts
import com.swntq.ledger.Side
import com.swntq.payments.LimitsProperties
import com.swntq.rails.RailsProperties
import jakarta.servlet.http.HttpServletRequest
import org.springframework.dao.DuplicateKeyException
import org.springframework.jdbc.core.simple.JdbcClient
import org.springframework.stereotype.Service
import org.springframework.transaction.support.TransactionTemplate
import org.springframework.web.bind.annotation.PostMapping
import org.springframework.web.bind.annotation.RequestBody
import org.springframework.web.bind.annotation.RequestHeader
import org.springframework.web.bind.annotation.RequestMapping
import org.springframework.web.bind.annotation.RestController
import tools.jackson.databind.ObjectMapper
import java.security.MessageDigest
import java.sql.Date
import java.sql.Timestamp
import java.time.Clock
import java.time.Instant
import java.util.Base64
import java.util.UUID
import javax.crypto.Mac
import javax.crypto.spec.SecretKeySpec
import kotlin.math.abs

data class LookupRequest(val nationalId: String? = null, val phone: String? = null)
data class LookupResponse(val customerRef: String, val maskedName: String, val maxAmount: Long)

data class ConfirmRequest(
    val collectionRef: String,
    val customerRef: String,
    val amount: Long,
    val branchCode: String? = null,
    val collectedAt: Instant,
)
data class ConfirmResponse(val status: String, val receiptNumber: String, val fee: Long, val businessDate: String)

/** Cash top-ups taken by a post-office clerk, as the contract describes: lookup, cash, confirmation. */
@Service
class CashCollectionService(
    private val jdbc: JdbcClient,
    private val users: UserRepository,
    private val ids: NationalIds,
    private val ledger: LedgerService,
    private val fees: FeeService,
    private val days: WorkingDays,
    private val limits: LimitsProperties,
    private val tx: TransactionTemplate,
    private val features: com.swntq.platform.FeaturesProperties,
) {
    /** Cash top-ups load a SWNTQ balance, so they exist only where stored value is switched on. */
    private fun requireStoredValue() {
        if (!features.storedValue) throw Unprocessable("stored_value_disabled", "SWNTQ does not take cash top-ups; customers pay from their Egypt Post account")
    }

    fun lookup(req: LookupRequest): LookupResponse {
        requireStoredValue()
        val user = when {
            !req.nationalId.isNullOrBlank() -> jdbc.sql("SELECT id FROM app_user WHERE national_id_hash = ? AND role = 'CUSTOMER'")
                .args(ids.lookupHash(ids.validate(req.nationalId))).query(UUID::class.java).optional().orElse(null)
                ?.let { users.find(it) }
            !req.phone.isNullOrBlank() -> users.findByPhone(Phone.normalize(req.phone), Role.CUSTOMER)
            else -> throw BadRequest("lookup_key_required", "Send a national ID or a phone number")
        } ?: throw NotFound("Customer")
        val wallet = ledger.accountId(OwnerType.CUSTOMER, user.id, AccountType.WALLET) ?: throw NotFound("Customer")
        val room = limits.forTier(user.kycTier).maxBalance - ledger.balance(wallet)
        return LookupResponse(user.id.toString(), mask(user.fullName), room.coerceAtLeast(0))
    }

    /** Idempotent on Egypt Post's collection reference: a repeated confirmation returns the first result. */
    fun confirm(req: ConfirmRequest): ConfirmResponse {
        requireStoredValue()
        if (req.amount <= 0) throw BadRequest("invalid_amount", "Amount must be positive")
        existing(req.collectionRef)?.let { prior ->
            if (prior.second != req.amount) throw Conflict("collection_ref_reused", "This collection reference was used for another amount")
            return prior.first
        }
        val userId = runCatching { UUID.fromString(req.customerRef) }.getOrNull() ?: throw NotFound("Customer")
        val user = users.find(userId)?.takeIf { it.role == Role.CUSTOMER } ?: throw NotFound("Customer")
        val wallet = ledger.accountId(OwnerType.CUSTOMER, user.id, AccountType.WALLET)!!
        val fee = fees.fee(FeeCodes.EGYPT_POST_CASH_COLLECTION, req.amount, req.collectedAt)
        val businessDate = days.businessDate(req.collectedAt)
        return try {
            tx.execute {
                val entry = ledger.post(
                    EntryRequest(
                        "CASH_TOPUP", "cash:${req.collectionRef}",
                        listOf(
                            Leg(PlatformAccounts.EGYPT_POST_IN_TRANSIT, Side.DEBIT, req.amount),
                            Leg(wallet, Side.CREDIT, req.amount),
                            Leg(PlatformAccounts.EGYPT_POST_FEES, Side.DEBIT, fee),
                            Leg(PlatformAccounts.EGYPT_POST_IN_TRANSIT, Side.CREDIT, fee),
                        ).filter { it.amount > 0 },
                        reference = req.collectionRef, description = "Cash top-up at post office ${req.branchCode ?: ""}".trim(),
                    ),
                )
                jdbc.sql(
                    """INSERT INTO cash_collection (id, ep_collection_ref, user_id, amount, ep_fee, branch_code, collected_at,
                       business_date, journal_entry_id) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)""",
                ).args(
                    UUID.randomUUID(), req.collectionRef, user.id, req.amount, fee, req.branchCode,
                    Timestamp.from(req.collectedAt), Date.valueOf(businessDate), entry.id,
                ).update()
            }
            existing(req.collectionRef)!!.first
        } catch (e: DuplicateKeyException) {
            existing(req.collectionRef)!!.first
        }
    }

    private fun existing(ref: String): Pair<ConfirmResponse, Long>? =
        jdbc.sql("SELECT id, amount, ep_fee, business_date FROM cash_collection WHERE ep_collection_ref = ?").args(ref)
            .query { rs, _ ->
                ConfirmResponse("ACCEPTED", rs.getObject(1, UUID::class.java).toString(), rs.getLong(3), rs.getDate(4).toString()) to rs.getLong(2)
            }.optional().orElse(null)

    private fun mask(name: String?): String =
        name?.split(" ")?.filter { it.isNotBlank() }?.joinToString(" ") { it.take(1) + "*".repeat((it.length - 1).coerceAtMost(4)) } ?: "—"
}

/**
 * Endpoints Egypt Post's branch system calls. Authenticated by mutual TLS at the gateway and an HMAC
 * signature: X-EP-Signature = base64(HMAC-SHA256(secret, timestamp \n METHOD \n path \n body)), X-EP-Timestamp = epoch seconds.
 */
@RestController
@RequestMapping("/partner/egypt-post/v1")
class EgyptPostPartnerController(
    private val service: CashCollectionService,
    private val props: RailsProperties,
    private val store: IntegrationStore,
    private val json: ObjectMapper,
    private val clock: Clock,
) {
    @PostMapping("/customers/lookup")
    fun lookup(@RequestBody raw: String, @RequestHeader("X-EP-Timestamp") ts: Long, @RequestHeader("X-EP-Signature") sig: String, req: HttpServletRequest) =
        verify(raw, ts, sig, req).let { service.lookup(json.readValue(raw, LookupRequest::class.java)) }

    @PostMapping("/collections/confirm")
    fun confirm(@RequestBody raw: String, @RequestHeader("X-EP-Timestamp") ts: Long, @RequestHeader("X-EP-Signature") sig: String, req: HttpServletRequest) =
        verify(raw, ts, sig, req).let { service.confirm(json.readValue(raw, ConfirmRequest::class.java)) }

    private fun verify(raw: String, ts: Long, sig: String, req: HttpServletRequest) {
        // Key and on/off switch come from the back-office console. During a key rotation the previous key
        // is accepted for its grace period, so Egypt Post can switch over without failed top-ups.
        val cfg = store.config(EgyptPostIntegration.KEY)
        if (!cfg.enabled) throw PartnerUnavailable("SWNTQ has paused the Egypt Post integration; retry later")
        val secrets = cfg.secretsForVerification(EgyptPostIntegration.INBOUND_KEY).filter { it.length >= 32 }
        if (secrets.isEmpty()) throw Unauthorized("partner_not_configured", "Partner access is not configured")
        if (abs(clock.instant().epochSecond - ts) > props.egyptPost.inboundMaxSkewSeconds) {
            throw Unauthorized("stale_request", "Request timestamp is too old")
        }
        val ok = secrets.any { MessageDigest.isEqual(sign(it, ts, req.method, req.requestURI, raw).toByteArray(), sig.toByteArray()) }
        if (!ok) throw Unauthorized("bad_signature", "Invalid signature")
    }

    companion object {
        fun sign(secret: String, ts: Long, method: String, path: String, body: String): String =
            Base64.getEncoder().encodeToString(
                Mac.getInstance("HmacSHA256").apply { init(SecretKeySpec(secret.toByteArray(), "HmacSHA256")) }
                    .doFinal("$ts\n${method.uppercase()}\n$path\n$body".toByteArray()),
            )
    }
}
