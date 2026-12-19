package com.swntq.integrations

import com.swntq.common.args
import com.swntq.console.AuditLog
import com.swntq.console.ConsoleRole
import com.swntq.console.consoleCaller
import jakarta.servlet.http.HttpServletRequest
import org.springframework.jdbc.core.simple.JdbcClient
import org.springframework.stereotype.Service
import org.springframework.web.bind.annotation.GetMapping
import org.springframework.web.bind.annotation.PathVariable
import org.springframework.web.bind.annotation.PostMapping
import org.springframework.web.bind.annotation.RequestBody
import org.springframework.web.bind.annotation.RequestMapping
import org.springframework.web.bind.annotation.RequestParam
import org.springframework.web.bind.annotation.RestController
import tools.jackson.databind.JsonNode
import tools.jackson.databind.ObjectMapper
import tools.jackson.databind.node.ObjectNode
import tools.jackson.databind.node.ArrayNode
import java.sql.Timestamp
import java.time.Clock
import java.time.Instant
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit

data class CallStats(val calls: Long, val success: Long, val declined: Long, val unavailable: Long, val p95Ms: Long?)
data class IntegrationSummary(
    val key: String, val name: String, val category: Category, val description: String, val enabled: Boolean, val activeEnv: Env,
    val health: HealthResult, val capabilities: Set<Capability>, val status: String?, val stats24h: CallStats?, val pendingChanges: Long,
)
data class IntegrationDetail(
    val summary: IntegrationSummary, val fields: List<FieldSpec>, val environments: List<EnvConfigView>, val docs: String?,
)
data class CallView(
    val id: UUID, val at: Instant, val operation: String, val status: String, val externalRef: String?, val amount: Long?,
    val durationMs: Int?, val idempotencyKey: String, val request: Any?, val response: Any?,
)

/** Masks personal and secret data in logged requests before anyone sees them in the console. */
object Masking {
    private val hidden = Regex("(?i)(national|password|secret|token|pin|otp|apikey|api_key|signature|cvv|seed)")
    private val partial = Regex("(?i)(account|phone|mobile|iban|card|msisdn)")
    private val longDigits = Regex("\\d{10,}")

    fun json(raw: String?, mapper: ObjectMapper): Any? {
        if (raw.isNullOrBlank()) return null
        val node = runCatching { mapper.readTree(raw) }.getOrNull() ?: return digits(raw)
        return mapper.convertValue(walk(node, null), Any::class.java)
    }

    private fun walk(n: JsonNode, field: String?): JsonNode {
        when {
            n is ObjectNode -> n.properties().toList().forEach { (k, v) -> n.set(k, walk(v, k)) }
            n is ArrayNode -> (0 until n.size()).forEach { n.set(it, walk(n.get(it), field)) }
            n.isString || n.isNumber -> {
                val v = n.asString()
                return tools.jackson.databind.node.JsonNodeFactory.instance.let { f ->
                    when {
                        field != null && hidden.containsMatchIn(field) -> f.stringNode(if (v == "***") v else "***")
                        field != null && partial.containsMatchIn(field) && v.length > 4 -> f.stringNode("•••• " + v.takeLast(4))
                        n.isString && longDigits.containsMatchIn(v) -> f.stringNode(digits(v))
                        else -> n
                    }
                }
            }
        }
        return n
    }

    fun digits(s: String) = longDigits.replace(s) { "•••• " + it.value.takeLast(4) }
}

@Service
class IntegrationMonitor(private val store: IntegrationStore, private val jdbc: JdbcClient, private val json: ObjectMapper, private val clock: Clock) {
    private val healthCache = ConcurrentHashMap<String, Pair<Instant, HealthResult>>()
    private val executor = Executors.newVirtualThreadPerTaskExecutor()

    fun health(i: Integration): HealthResult {
        val key = i.info.key
        if (!store.enabled(key)) return HealthResult(HealthLevel.OFF, "Switched off")
        healthCache[key]?.takeIf { it.first.plusSeconds(30).isAfter(clock.instant()) }?.let { return it.second }
        val h = runCatching {
            executor.submit<HealthResult> { i.health(store.config(key)) }.get(5, TimeUnit.SECONDS)
        }.getOrElse { HealthResult(HealthLevel.DOWN, "Health check failed: ${it.cause?.message ?: it.message ?: it.javaClass.simpleName}") }
        healthCache[key] = clock.instant() to h
        return h
    }

    fun forget(key: String) = healthCache.remove(key)

    fun stats(i: Integration): CallStats? {
        val name = i.info.callLogName ?: return null
        return jdbc.sql(
            """SELECT COUNT(*), COUNT(*) FILTER (WHERE status = 'SUCCESS'), COUNT(*) FILTER (WHERE status = 'DECLINED'),
               COUNT(*) FILTER (WHERE status = 'UNAVAILABLE'), percentile_disc(0.95) WITHIN GROUP (ORDER BY duration_ms)
               FROM rail_transaction WHERE rail = ? AND created_at > ?""",
        ).args(name, Timestamp.from(clock.instant().minusSeconds(86_400))).query { rs, _ ->
            CallStats(rs.getLong(1), rs.getLong(2), rs.getLong(3), rs.getLong(4), (rs.getObject(5) as Number?)?.toLong())
        }.single()
    }

    fun calls(i: Integration, status: String?, operation: String?, before: Instant?, limit: Int): List<CallView> {
        val name = i.info.callLogName ?: return emptyList()
        return jdbc.sql(
            """SELECT id, created_at, operation, status, external_ref, amount, duration_ms, idempotency_key, request, response
               FROM rail_transaction WHERE rail = ? AND (CAST(? AS TEXT) IS NULL OR status = ?) AND (CAST(? AS TEXT) IS NULL OR operation = ?)
               AND (CAST(? AS TIMESTAMPTZ) IS NULL OR created_at < ?) ORDER BY created_at DESC LIMIT ?""",
        ).args(name, status, status, operation, operation, before?.let(Timestamp::from), before?.let(Timestamp::from), limit.coerceIn(1, 200))
            .query { rs, _ ->
                CallView(
                    rs.getObject(1, UUID::class.java), rs.getTimestamp(2).toInstant(), rs.getString(3), rs.getString(4), rs.getString(5),
                    rs.getObject(6) as Long?, rs.getObject(7) as Int?, Masking.digits(rs.getString(8)),
                    Masking.json(rs.getString(9), json), Masking.json(rs.getString(10), json),
                )
            }.list()
    }

    fun summary(i: Integration) = IntegrationSummary(
        i.info.key, i.info.name, i.info.category, i.info.description, store.enabled(i.info.key), store.activeEnv(i.info.key),
        health(i), i.info.capabilities, i.info.status, stats(i), store.pendingCount(i.info.key),
    )
}

@RestController
@RequestMapping("/v1/admin")
class IntegrationController(
    private val store: IntegrationStore,
    private val monitor: IntegrationMonitor,
    private val audit: AuditLog,
) {
    @GetMapping("/integrations")
    fun list() = store.all().map(monitor::summary)

    @GetMapping("/integrations/{key}")
    fun detail(@PathVariable key: String): IntegrationDetail {
        val i = store.get(key)
        return IntegrationDetail(monitor.summary(i), i.info.fields, Env.entries.map { store.envView(key, it) }, i.info.docs)
    }

    @PostMapping("/integrations/{key}/test")
    fun test(@PathVariable key: String, @RequestParam env: Env, req: HttpServletRequest): TestResult {
        val c = consoleCaller(req).also { it.require(ConsoleRole.OPERATOR) }
        val i = store.get(key)
        val r = runCatching { i.testConnection(store.config(key, env)) }
            .getOrElse { TestResult(false, env, listOf(TestStep("Run test", false, it.message ?: it.javaClass.simpleName))) }
        monitor.forget(key)
        audit.record(c, "CONNECTION_TESTED", "integration:$key", mapOf("env" to env.name, "ok" to r.ok))
        return r
    }

    @GetMapping("/integrations/{key}/calls")
    fun calls(
        @PathVariable key: String, @RequestParam(required = false) status: String?, @RequestParam(required = false) operation: String?,
        @RequestParam(required = false) before: Instant?, @RequestParam(defaultValue = "50") limit: Int,
    ) = monitor.calls(store.get(key), status, operation, before, limit)

    @PostMapping("/integrations/{key}/settings/{env}")
    fun settings(@PathVariable key: String, @PathVariable env: Env, @RequestBody b: SettingsBody, req: HttpServletRequest) =
        store.proposeSettings(consoleCaller(req), key, env, b).also { monitor.forget(key) }

    @PostMapping("/integrations/{key}/secrets/{env}/{name}")
    fun secret(@PathVariable key: String, @PathVariable env: Env, @PathVariable name: String, @RequestBody b: SecretBody, req: HttpServletRequest) =
        store.proposeSecret(consoleCaller(req), key, env, name, b).also { monitor.forget(key) }

    @PostMapping("/integrations/{key}/secrets/{env}/{name}/retire-previous")
    fun retire(@PathVariable key: String, @PathVariable env: Env, @PathVariable name: String, req: HttpServletRequest) =
        store.retirePrevious(consoleCaller(req), key, env, name)

    @PostMapping("/integrations/{key}/enabled")
    fun enabled(@PathVariable key: String, @RequestBody b: EnableBody, req: HttpServletRequest) =
        store.proposeEnabled(consoleCaller(req), key, b).also { monitor.forget(key) }

    @PostMapping("/integrations/{key}/active-env")
    fun activeEnv(@PathVariable key: String, @RequestBody b: ActiveEnvBody, req: HttpServletRequest) =
        store.proposeActiveEnv(consoleCaller(req), key, b).also { monitor.forget(key) }

    @GetMapping("/changes")
    fun changes(@RequestParam(required = false) status: ChangeStatus?, @RequestParam(required = false) integration: String?) =
        store.changes(status, integration)

    @PostMapping("/changes/{id}/approve")
    fun approve(@PathVariable id: UUID, @RequestBody(required = false) b: DecisionBody?, req: HttpServletRequest) =
        store.approve(consoleCaller(req), id, b ?: DecisionBody()).also { monitor.forget(it.integrationKey) }

    @PostMapping("/changes/{id}/reject")
    fun reject(@PathVariable id: UUID, @RequestBody b: DecisionBody, req: HttpServletRequest) = store.reject(consoleCaller(req), id, b)

    @PostMapping("/changes/{id}/cancel")
    fun cancel(@PathVariable id: UUID, req: HttpServletRequest) = store.cancel(consoleCaller(req), id)

    @GetMapping("/audit")
    fun audit(
        @RequestParam(required = false) target: String?, @RequestParam(required = false) action: String?,
        @RequestParam(required = false) before: Long?, @RequestParam(defaultValue = "100") limit: Int,
    ) = audit.list(target, action, before, limit)

    @GetMapping("/audit/verify")
    fun verify() = audit.verify()
}
