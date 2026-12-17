package com.swntq.rails

import com.swntq.integrations.Capability
import com.swntq.integrations.Category
import com.swntq.integrations.Env
import com.swntq.integrations.FieldSpec
import com.swntq.integrations.FieldType
import com.swntq.integrations.HealthLevel
import com.swntq.integrations.HealthResult
import com.swntq.integrations.Integration
import com.swntq.integrations.IntegrationConfig
import com.swntq.integrations.IntegrationInfo
import com.swntq.integrations.IntegrationStore
import com.swntq.integrations.TestResult
import com.swntq.integrations.TestStep
import com.swntq.partner.EgyptPostPartnerController
import org.springframework.beans.factory.ObjectProvider
import org.springframework.context.annotation.Primary
import org.springframework.stereotype.Component
import java.net.URI
import java.net.http.HttpClient
import java.net.http.HttpRequest
import java.net.http.HttpResponse
import java.time.Clock
import java.time.Duration
import java.time.LocalDate
import java.util.UUID

/**
 * Egypt Post in the integrations console. Settings and keys are kept per environment:
 *  - SANDBOX: Egypt Post's test endpoint, or SWNTQ's built-in mock when no URL is set (only where the mock is allowed,
 *    i.e. swntq.rails.egypt-post.mode=mock; production runs with mode=live and has no mock at all);
 *  - LIVE: Egypt Post's production endpoint.
 * Which one is in use, and whether payments flow at all, is switched in the console (with a second admin's approval for live).
 */
@Component
class EgyptPostIntegration(
    private val props: RailsProperties,
    private val mock: ObjectProvider<MockEgyptPostGateway>,
    private val http: HttpEgyptPostGateway,
) : Integration {
    companion object {
        const val KEY = "egypt-post"
        const val INBOUND_KEY = "inboundSigningKey"
        const val OUTBOUND_KEY = "outboundSigningKey"
    }

    override val info = IntegrationInfo(
        key = KEY,
        name = "Egypt Post",
        category = Category.PAYMENT_RAIL,
        description = "Cash top-ups at post offices, in-app debits from Egypt Post accounts, merchant payouts, T+1 settlement.",
        fields = listOf(
            FieldSpec("baseUrl", "API base URL", FieldType.URL, "Egypt Post's endpoint for this environment. Leave empty in sandbox to use SWNTQ's built-in mock.", requiredInLive = true),
            FieldSpec("enpoPath", "Payment API path", FieldType.TEXT, "Path of Egypt Post's SWNTQ API (register, payment/execute, payment/reverse).", default = "/enpo/swntq"),
            FieldSpec("healthPath", "Health check path", FieldType.TEXT, "Path called by the health check and connection test.", default = "/v1/health"),
            FieldSpec("timeoutMs", "Timeout (ms)", FieldType.NUMBER, "Longest wait for an answer. The contract asks Egypt Post to answer debits within 3 seconds.", required = true, default = "3000", min = 500, max = 30_000),
            FieldSpec("breakerFailureThreshold", "Failures before pausing", FieldType.NUMBER, "Consecutive failures that pause calls (circuit breaker), so a slow partner cannot stall the platform.", required = true, default = "5", min = 1, max = 100),
            FieldSpec("breakerOpenSeconds", "Pause length (seconds)", FieldType.NUMBER, "How long calls stay paused before trying again.", required = true, default = "30", min = 5, max = 3600),
            FieldSpec(OUTBOUND_KEY, "Signing key: SWNTQ to Egypt Post", FieldType.SECRET, "HMAC key SWNTQ signs its requests with.", requiredInLive = true, minLength = 32),
            FieldSpec(INBOUND_KEY, "Signing key: Egypt Post to SWNTQ", FieldType.SECRET, "HMAC key Egypt Post signs cash top-up calls with. After a rotation the old key keeps working for 24 hours.", requiredInLive = true, minLength = 32, rotationGraceHours = 24),
        ),
        capabilities = setOf(Capability.CALL_LOG, Capability.INBOUND_SIGNED, Capability.FEES, Capability.SETTLEMENT, Capability.PREFUND),
        callLogName = "EGYPT_POST",
        docs = "docs/egypt-post-api.md",
    )

    private val startEnv get() = if (props.egyptPost.mode == "live") Env.LIVE else Env.SANDBOX

    override fun initialState() = true to startEnv

    override fun seed(env: Env): Map<String, String> = super.seed(env) + mapOf(
        "timeoutMs" to props.egyptPost.timeoutMs.toString(),
        "breakerFailureThreshold" to props.egyptPost.breakerFailureThreshold.toString(),
        "breakerOpenSeconds" to (props.egyptPost.breakerOpenMs / 1000).coerceAtLeast(5).toString(),
    ) + (if (env == startEnv && props.egyptPost.baseUrl.isNotBlank()) mapOf("baseUrl" to props.egyptPost.baseUrl) else emptyMap())

    /** A key Vault already gave the server keeps working: it becomes the first stored value. */
    override fun seedSecrets(env: Env): Map<String, String> =
        if (env == startEnv && props.egyptPost.inboundHmacSecret.length >= 32) mapOf(INBOUND_KEY to props.egyptPost.inboundHmacSecret) else emptyMap()

    override fun validate(env: Env, settings: Map<String, String>): List<String> =
        if (env == Env.SANDBOX && settings["baseUrl"].isNullOrBlank() && mock.ifAvailable == null) {
            listOf("API base URL: required here, the built-in mock is not available on this server")
        } else emptyList()

    /** The built-in mock serves the sandbox when no URL is set and the server allows it. */
    fun usesMock(cfg: IntegrationConfig) = cfg.env == Env.SANDBOX && cfg.setting("baseUrl") == null && mock.ifAvailable != null

    override fun health(cfg: IntegrationConfig): HealthResult = when {
        usesMock(cfg) -> HealthResult(HealthLevel.UP, "Built-in mock (sandbox). No real money moves.")
        cfg.setting("baseUrl") == null -> HealthResult(HealthLevel.NOT_CONFIGURED, "No API base URL for ${cfg.env.name.lowercase()}")
        else -> http.ping(cfg).let { (ok, detail, _) -> HealthResult(if (ok) HealthLevel.UP else HealthLevel.DOWN, detail) }
    }

    override fun testConnection(cfg: IntegrationConfig): TestResult {
        val steps = mutableListOf<TestStep>()
        if (usesMock(cfg)) {
            val m = mock.getObject()
            val t0 = System.nanoTime()
            val bal = m.swntqAccountBalance()
            steps += TestStep("Reach the built-in mock", true, "Sandbox uses SWNTQ's mock of Egypt Post", ms(t0))
            steps += TestStep("Read SWNTQ's Egypt Post balance", bal is RailResult.Success,
                (bal as? RailResult.Success)?.let { "EGP %,.2f".format(it.value / 100.0) } ?: bal.toString(), ms(t0))
            return TestResult(steps.all { it.ok }, cfg.env, steps)
        }
        if (cfg.setting("baseUrl") == null) return TestResult(false, cfg.env, listOf(TestStep("Configuration", false, "Set the API base URL first")))
        steps += TestStep("Outbound signing key", cfg.secret(OUTBOUND_KEY) != null,
            if (cfg.secret(OUTBOUND_KEY) != null) "Set" else "Not set: Egypt Post will refuse signed calls")
        steps += TestStep("Inbound signing key", cfg.secret(INBOUND_KEY) != null,
            if (cfg.secret(INBOUND_KEY) != null) "Set" else "Not set: cash top-ups from post offices will be refused")
        val (ok, detail, ms) = http.ping(cfg)
        steps += TestStep("Signed call to ${cfg.setting("baseUrl")}${cfg.setting("healthPath") ?: ""}", ok, detail, ms)
        return TestResult(steps.all { it.ok }, cfg.env, steps)
    }

    private fun ms(t0: Long) = (System.nanoTime() - t0) / 1_000_000
}

/**
 * Egypt Post over HTTPS, for its sandbox and production endpoints. Reads URL, timeout and keys from the
 * console's configuration on every call.
 *
 * Wired to Egypt Post's existing XML API ([EnpoXml]): linking an account (register), in-app debits
 * (payment/execute) and reversals (payment/reverse). The rest of [EgyptPostGateway] (mandate status, balance
 * inquiry, transfers to merchants and refunds, SWNTQ's balance, the daily report and statement) does not exist at
 * Egypt Post yet; those calls fail as unavailable until it does (docs/egypt-post-api.md is the specification).
 *
 * Business refusals become [RailResult.Declined]. HTTP errors, unreadable answers and timeouts throw, and
 * [RailClient] turns them into [RailResult.Unavailable].
 */
@Component
class HttpEgyptPostGateway(private val store: IntegrationStore, private val clock: Clock) : EgyptPostGateway {
    private val client = HttpClient.newBuilder().connectTimeout(Duration.ofSeconds(3)).followRedirects(HttpClient.Redirect.NEVER).build()

    private fun notYet(): Nothing = throw UnsupportedOperationException("Egypt Post HTTP API not integrated yet")
    private fun cfg() = store.config(EgyptPostIntegration.KEY)

    /** Signed GET of the health path. Returns (ok, detail, milliseconds). */
    fun ping(cfg: IntegrationConfig): Triple<Boolean, String, Long> {
        val base = cfg.setting("baseUrl") ?: return Triple(false, "No API base URL", 0)
        val path = URI(base).path.trimEnd('/') + (cfg.setting("healthPath") ?: "/v1/health")
        val ts = clock.instant().epochSecond
        val req = HttpRequest.newBuilder(URI(base.trimEnd('/') + (cfg.setting("healthPath") ?: "/v1/health")))
            .timeout(Duration.ofMillis(cfg.long("timeoutMs", 3000))).GET().header("X-EP-Timestamp", ts.toString())
        cfg.secret(EgyptPostIntegration.OUTBOUND_KEY)?.let { req.header("X-EP-Signature", EgyptPostPartnerController.sign(it, ts, "GET", path, "")) }
        val t0 = System.nanoTime()
        return try {
            val r = client.send(req.build(), HttpResponse.BodyHandlers.discarding())
            val ms = (System.nanoTime() - t0) / 1_000_000
            Triple(r.statusCode() in 200..299, "HTTP ${r.statusCode()} in $ms ms", ms)
        } catch (e: Exception) {
            Triple(false, "No answer: ${e.javaClass.simpleName}${e.message?.let { ": $it" } ?: ""}", (System.nanoTime() - t0) / 1_000_000)
        }
    }

    override fun linkAccount(req: LinkAccountRequest): RailResult<AccountLink> {
        val name = req.customerName?.takeIf { it.isNotBlank() } ?: return RailResult.Declined("name_required", "Add your full name first")
        val r = EnpoXml.parseRegister(post("register", EnpoXml.register(msgId(), req.nationalId, req.phone, name)))
        if (r.status != EnpoXml.OK && r.status != EnpoXml.ALREADY_REGISTERED) return declined(r.status, r.cause)
        val regId = r.regId ?: throw EnpoXml.XmlError("registered without regID")
        val acc = r.accounts.firstOrNull { it.number == req.accountNumber }
            ?: return RailResult.Declined("account_not_found", "This account number is not registered to this national ID at Egypt Post")
        if (!acc.isCurrent) return RailResult.Declined("not_current_account", "Only an Egypt Post current account can be used for payments")
        // The debit authorization is signed at the post office when the account is registered for SWNTQ (Annex 2).
        return RailResult.Success(AccountLink("ENPO:$regId:${acc.number}", "****" + acc.number.takeLast(4), MandateStatus.ACTIVE, regId))
    }
    override fun mandateStatus(accountRef: String): RailResult<MandateStatus> = notYet()
    override fun balanceInquiry(accountRef: String, amount: Long): RailResult<Boolean> = notYet()
    override fun debitCustomer(req: DebitRequest): RailResult<DebitApproved> {
        val (regId, acct) = parseRef(req.accountRef)
        val r = EnpoXml.parsePayment(post("payment/execute", EnpoXml.execute(
            msgId(), EnpoXml.trxId(req.idempotencyKey), regId, acct, req.amount, req.beneficiaryFee, req.companyFee,
        )))
        return if (r.status == EnpoXml.OK) RailResult.Success(DebitApproved(r.refNum!!, req.amount)) else declined(r.status, r.cause)
    }

    override fun reverseDebit(req: ReverseRequest): RailResult<String> {
        val (regId, _) = parseRef(req.accountRef)
        val r = EnpoXml.parseReverse(post("payment/reverse", EnpoXml.reverse(msgId(), regId, EnpoXml.trxId(req.originalIdempotencyKey))))
        return if (r.status == EnpoXml.OK) RailResult.Success("reversed:" + EnpoXml.trxId(req.originalIdempotencyKey)) else declined(r.status, r.cause)
    }

    private fun msgId() = UUID.randomUUID().toString().replace("-", "").take(20)

    private fun parseRef(ref: String): Pair<String, String> {
        val p = ref.split(':')
        require(p.size == 3 && p[0] == "ENPO") { "Not an Egypt Post account reference" }
        return p[1] to p[2]
    }

    private fun declined(status: Int, cause: String?): RailResult.Declined = when (status) {
        EnpoXml.REGISTRATION_NOT_FOUND -> RailResult.Declined("registration_not_found", cause ?: "Egypt Post does not know this customer")
        EnpoXml.REFERENCE_NOT_FOUND -> RailResult.Declined("reference_not_found", cause ?: "Egypt Post does not know this transaction")
        else -> RailResult.Declined("egypt_post_$status", cause ?: "Egypt Post refused (status $status)")
    }

    /** One XML call. Throws on anything but HTTP 2xx, so the caller treats it as unavailable, never as a refusal. */
    private fun post(op: String, xml: String): String {
        val cfg = cfg()
        val base = cfg.setting("baseUrl") ?: throw IllegalStateException("No Egypt Post API URL")
        val path = URI(base).path.trimEnd('/') + (cfg.setting("enpoPath") ?: "/enpo/swntq").trimEnd('/') + "/" + op
        val ts = clock.instant().epochSecond
        val req = HttpRequest.newBuilder(URI(base.trimEnd('/') + (cfg.setting("enpoPath") ?: "/enpo/swntq").trimEnd('/') + "/" + op))
            .timeout(Duration.ofMillis(cfg.long("timeoutMs", 3000)))
            .header("Content-Type", "application/xml; charset=utf-8").header("Accept", "application/xml")
            .POST(HttpRequest.BodyPublishers.ofString(xml))
        cfg.secret(EgyptPostIntegration.OUTBOUND_KEY)?.let {
            req.header("X-EP-Timestamp", ts.toString()).header("X-EP-Signature", EgyptPostPartnerController.sign(it, ts, "POST", path, xml))
        }
        val r = client.send(req.build(), HttpResponse.BodyHandlers.ofString())
        if (r.statusCode() !in 200..299) throw IllegalStateException("Egypt Post answered HTTP ${r.statusCode()} to $op")
        return r.body()
    }
    override fun transferToAccount(req: TransferRequest): RailResult<TransferReceipt> = notYet()
    override fun swntqAccountBalance(): RailResult<Long> = notYet()
    override fun submitSettlementReport(date: LocalDate, csv: String): RailResult<String> = notYet()
    override fun fetchStatement(date: LocalDate): RailResult<EgyptPostStatement> = notYet()
    override fun health() = ping(cfg()).let { RailHealth(it.first, it.second) }
}

/** The gateway services use: sends each call to the mock or to Egypt Post's endpoint, as configured in the console. */
@Component
@Primary
class RoutingEgyptPostGateway(
    private val store: IntegrationStore,
    private val integration: EgyptPostIntegration,
    private val mock: ObjectProvider<MockEgyptPostGateway>,
    private val http: HttpEgyptPostGateway,
) : EgyptPostGateway {
    private fun target(): EgyptPostGateway =
        if (integration.usesMock(store.config(EgyptPostIntegration.KEY))) mock.getObject() else http

    override fun linkAccount(req: LinkAccountRequest) = target().linkAccount(req)
    override fun mandateStatus(accountRef: String) = target().mandateStatus(accountRef)
    override fun balanceInquiry(accountRef: String, amount: Long) = target().balanceInquiry(accountRef, amount)
    override fun debitCustomer(req: DebitRequest) = target().debitCustomer(req)
    override fun reverseDebit(req: ReverseRequest) = target().reverseDebit(req)
    override fun transferToAccount(req: TransferRequest) = target().transferToAccount(req)
    override fun swntqAccountBalance() = target().swntqAccountBalance()
    override fun submitSettlementReport(date: LocalDate, csv: String) = target().submitSettlementReport(date, csv)
    override fun fetchStatement(date: LocalDate) = target().fetchStatement(date)
    override fun health() = target().health()
}
