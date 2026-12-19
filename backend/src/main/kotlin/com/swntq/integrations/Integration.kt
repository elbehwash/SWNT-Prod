package com.swntq.integrations

/**
 * An outside system SWNTQ talks to: Egypt Post today; ETA e-receipts, an SMS gateway, other payment
 * gateways or an Odoo connector later.
 *
 * To add one: implement this interface as a Spring bean. At start-up the registry creates its row,
 * seeds its default settings for each environment, and the console shows it with a settings form built
 * from [IntegrationInfo.fields], encrypted secrets, switch on/off, sandbox/live, test connection,
 * call log and approvals. Nothing in the console needs changing.
 *
 * The integration reads its configuration through [IntegrationStore.config] on each call, so a change
 * approved in the console takes effect within seconds on every pod, without a redeploy.
 */
interface Integration {
    val info: IntegrationInfo

    /** Quick status for the dashboard. Called at most every 30 seconds; must not move money. */
    fun health(cfg: IntegrationConfig): HealthResult

    /** On-demand check from the console against one environment, step by step. Must not move money. */
    fun testConnection(cfg: IntegrationConfig): TestResult

    /** State when first registered: switched on or off, and which environment is in use. */
    fun initialState(): Pair<Boolean, Env> = false to Env.SANDBOX

    /** Settings to start from for an environment the first time (defaults to each field's default). */
    fun seed(env: Env): Map<String, String> =
        info.fields.filter { it.type != FieldType.SECRET && it.default != null }.associate { it.name to it.default!! }

    /** Secrets to start from (e.g. a value already given to the server by Vault before the console existed). */
    fun seedSecrets(env: Env): Map<String, String> = emptyMap()

    /** Extra checks of a proposed settings change, beyond the field rules (e.g. LIVE must use https). */
    fun validate(env: Env, settings: Map<String, String>): List<String> = emptyList()
}

enum class Env { SANDBOX, LIVE }

enum class Category { PAYMENT_RAIL, TAX, MESSAGING, ERP, OTHER }

/** What the console offers for an integration besides settings and secrets. */
enum class Capability {
    /** Calls are recorded in rail_transaction under [IntegrationInfo.callLogName]. */
    CALL_LOG,
    /** Inbound calls from the partner, signed with a shared secret. */
    INBOUND_SIGNED,
    /** Versioned fee table (fee_rule). */
    FEES,
    /** Daily settlement report, reconciliation and exceptions. */
    SETTLEMENT,
    /** Prefunded account balance monitor. */
    PREFUND,
}

enum class FieldType { TEXT, URL, NUMBER, BOOLEAN, CHOICE, SECRET }

data class FieldSpec(
    val name: String,
    val label: String,
    val type: FieldType,
    val help: String? = null,
    val required: Boolean = false,
    /** Required only in LIVE (e.g. the production endpoint; the sandbox may fall back to the built-in mock). */
    val requiredInLive: Boolean = false,
    val default: String? = null,
    val choices: List<String> = emptyList(),
    val min: Long? = null,
    val max: Long? = null,
    /** For SECRET: shortest accepted value. */
    val minLength: Int = 0,
    /** For SECRET: how long the previous value keeps working after a rotation, so the partner can switch over. */
    val rotationGraceHours: Long = 0,
)

data class IntegrationInfo(
    val key: String,
    val name: String,
    val category: Category,
    val description: String,
    val fields: List<FieldSpec>,
    val capabilities: Set<Capability> = emptySet(),
    /** rail_transaction.rail value for this integration's calls. */
    val callLogName: String? = null,
    /** Where the interface is described (repository path or URL). */
    val docs: String? = null,
    /** Shown when the integration is registered but its module is not built yet. */
    val status: String? = null,
)

/** One environment's configuration, as the integration sees it. Secrets are decrypted only on access. */
class IntegrationConfig(
    val key: String,
    val env: Env,
    val enabled: Boolean,
    val settings: Map<String, String>,
    private val secretLookup: (String) -> List<String>,
) {
    fun setting(name: String): String? = settings[name]?.takeIf { it.isNotBlank() }
    fun long(name: String, fallback: Long): Long = setting(name)?.toLongOrNull() ?: fallback
    fun bool(name: String): Boolean = setting(name) == "true"

    /** The current value of a secret, or null if not set. */
    fun secret(name: String): String? = secretLookup(name).firstOrNull()

    /** Current value first, then the previous one while its rotation grace period lasts (for verifying inbound signatures). */
    fun secretsForVerification(name: String): List<String> = secretLookup(name)
}

enum class HealthLevel { UP, DEGRADED, DOWN, OFF, NOT_CONFIGURED }

data class HealthResult(val level: HealthLevel, val detail: String)

data class TestStep(val name: String, val ok: Boolean, val detail: String, val ms: Long? = null)
data class TestResult(val ok: Boolean, val env: Env, val steps: List<TestStep>)
