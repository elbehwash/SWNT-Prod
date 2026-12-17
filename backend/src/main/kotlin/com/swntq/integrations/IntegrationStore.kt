package com.swntq.integrations

import com.swntq.common.BadRequest
import com.swntq.common.Conflict
import com.swntq.common.Forbidden
import com.swntq.common.NotFound
import com.swntq.common.args
import com.swntq.console.AuditLog
import com.swntq.console.ConsoleCaller
import com.swntq.console.ConsoleCrypto
import com.swntq.console.ConsoleRole
import org.slf4j.LoggerFactory
import org.springframework.beans.factory.ObjectProvider
import org.springframework.boot.ApplicationArguments
import org.springframework.boot.ApplicationRunner
import org.springframework.core.annotation.Order
import org.springframework.jdbc.core.simple.JdbcClient
import org.springframework.stereotype.Component
import org.springframework.stereotype.Service
import org.springframework.transaction.support.TransactionTemplate
import tools.jackson.databind.ObjectMapper
import java.net.URI
import java.sql.Timestamp
import java.time.Clock
import java.time.Duration
import java.time.Instant
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap

enum class ChangeKind { SETTINGS, SECRET, ENABLE, ACTIVE_ENV }
enum class ChangeStatus { PENDING, APPLIED, REJECTED, CANCELLED, EXPIRED }

data class SettingsBody(val settings: Map<String, String>, val reason: String? = null)
data class SecretBody(val value: String, val reason: String? = null)
data class EnableBody(val enabled: Boolean, val reason: String? = null)
data class ActiveEnvBody(val env: Env, val reason: String? = null)
data class DecisionBody(val note: String? = null)

data class DiffLine(val field: String, val label: String, val before: String?, val after: String?)
data class ChangeView(
    val id: UUID, val integrationKey: String, val integrationName: String, val env: Env, val kind: ChangeKind,
    val summary: String, val diff: List<DiffLine>, val reason: String?, val status: ChangeStatus,
    val proposedBy: String, val proposedAt: Instant, val expiresAt: Instant,
    val decidedBy: String?, val decidedAt: Instant?, val decisionNote: String?,
)
data class ChangeOutcome(val status: ChangeStatus, val change: ChangeView)

data class SecretState(
    val name: String, val label: String, val set: Boolean, val fingerprint: String?, val setAt: Instant?, val setBy: String?,
    val previousFingerprint: String?, val previousValidUntil: Instant?,
)
data class EnvConfigView(val env: Env, val settings: Map<String, String>, val secrets: List<SecretState>)

private data class Snapshot(
    val enabled: Boolean, val activeEnv: Env,
    val settings: Map<Env, Map<String, String>>,
    /** env -> name -> ciphertexts (current first, then previous while in grace) */
    val secrets: Map<Env, Map<String, List<String>>>,
    val loadedAt: Instant,
)

/**
 * Holds every integration's configuration and applies changes from the console:
 *  - SANDBOX changes by an admin apply at once;
 *  - LIVE changes, switching an integration on while it is live, and changing which environment is in use
 *    are proposals that a second admin must approve (maker-checker) within 24 hours;
 *  - switching an integration off applies at once (emergency stop), and is audited like everything else.
 * Pods read configuration through a 5-second cache, so an applied change reaches every pod within seconds.
 */
@Service
class IntegrationStore(
    private val integrations: ObjectProvider<Integration>,
    private val jdbc: JdbcClient,
    private val crypto: ConsoleCrypto,
    private val audit: AuditLog,
    private val json: ObjectMapper,
    private val tx: TransactionTemplate,
    private val clock: Clock,
) {
    private val log = LoggerFactory.getLogger(javaClass)
    private val cache = ConcurrentHashMap<String, Snapshot>()
    private val cacheTtl = Duration.ofSeconds(5)
    private val approvalWindow = Duration.ofHours(24)

    fun all(): List<Integration> = integrations.orderedStream().toList().sortedBy { it.info.name.lowercase() }
    fun get(key: String): Integration = all().firstOrNull { it.info.key == key } ?: throw NotFound("Integration $key")

    // ------------------------------------------------------------------ registration

    /** Creates rows and seeds defaults for integrations seen for the first time; never overwrites what staff set. */
    fun register() {
        for (i in all()) tx.executeWithoutResult {
            val (enabled, env) = i.initialState()
            val created = jdbc.sql(
                "INSERT INTO integration (key, display_name, category, enabled, active_env) VALUES (?, ?, ?, ?, ?) ON CONFLICT (key) DO NOTHING",
            ).args(i.info.key, i.info.name, i.info.category.name, enabled, env.name).update() == 1
            jdbc.sql("UPDATE integration SET display_name = ?, category = ? WHERE key = ?").args(i.info.name, i.info.category.name, i.info.key).update()
            for (e in Env.entries) {
                for ((name, value) in i.seed(e)) {
                    jdbc.sql("INSERT INTO integration_setting (integration_key, env, name, value) VALUES (?, ?, ?, ?) ON CONFLICT DO NOTHING")
                        .args(i.info.key, e.name, name, value).update()
                }
                for ((name, value) in i.seedSecrets(e)) {
                    val has = jdbc.sql("SELECT COUNT(*) FROM integration_secret WHERE integration_key = ? AND env = ? AND name = ?")
                        .args(i.info.key, e.name, name).query(Long::class.java).single()!! > 0
                    if (!has && value.isNotBlank()) insertSecret(i.info.key, e, name, value, null, null)
                }
            }
            if (created) {
                audit.record(null, "INTEGRATION_REGISTERED", "integration:${i.info.key}", mapOf("enabled" to enabled, "env" to env.name))
                log.info("Registered integration {} ({}, {})", i.info.key, if (enabled) "on" else "off", env)
            }
        }
        cache.clear()
    }

    // ------------------------------------------------------------------ reading configuration

    /** Configuration of the environment in use. */
    fun config(key: String): IntegrationConfig = snapshot(key).let { configOf(key, it, it.activeEnv) }

    fun config(key: String, env: Env): IntegrationConfig = configOf(key, snapshot(key), env)

    fun enabled(key: String) = snapshot(key).enabled
    fun activeEnv(key: String) = snapshot(key).activeEnv

    fun invalidate(key: String) { cache.remove(key) }

    private fun configOf(key: String, s: Snapshot, env: Env) = IntegrationConfig(key, env, s.enabled, s.settings[env].orEmpty()) { name ->
        s.secrets[env]?.get(name).orEmpty().map { crypto.decrypt(it, "secret:$key:${env.name}:$name") }
    }

    private fun snapshot(key: String): Snapshot {
        val now = clock.instant()
        cache[key]?.takeIf { it.loadedAt.plus(cacheTtl).isAfter(now) }?.let { return it }
        val row = jdbc.sql("SELECT enabled, active_env FROM integration WHERE key = ?").args(key)
            .query { rs, _ -> rs.getBoolean(1) to Env.valueOf(rs.getString(2)) }.optional().orElse(null)
        val s = if (row == null) {
            // Not registered yet (start-up): use the integration's own defaults.
            val i = get(key)
            val (en, env) = i.initialState()
            Snapshot(en, env, Env.entries.associateWith { i.seed(it) },
                Env.entries.associateWith { e -> i.seedSecrets(e).mapValues { (n, v) -> listOf(crypto.encrypt(v, "secret:$key:${e.name}:$n")) } }, now)
        } else {
            val settings = Env.entries.associateWith { mutableMapOf<String, String>() }
            jdbc.sql("SELECT env, name, value FROM integration_setting WHERE integration_key = ?").args(key)
                .query { rs, _ -> settings[Env.valueOf(rs.getString(1))]!![rs.getString(2)] = rs.getString(3) }.list()
            val secrets = Env.entries.associateWith { mutableMapOf<String, MutableList<String>>() }
            jdbc.sql(
                """SELECT env, name, ciphertext FROM integration_secret WHERE integration_key = ?
                   AND (status = 'ACTIVE' OR (status = 'PREVIOUS' AND retire_after > ?)) ORDER BY env, name, status, created_at DESC""",
            ).args(key, Timestamp.from(now)).query { rs, _ ->
                secrets[Env.valueOf(rs.getString(1))]!!.getOrPut(rs.getString(2)) { mutableListOf() } += rs.getString(3)
            }.list()
            Snapshot(row.first, row.second, settings, secrets, now)
        }
        cache[key] = s
        return s
    }

    // ------------------------------------------------------------------ views

    fun envView(key: String, env: Env): EnvConfigView {
        val i = get(key)
        val s = snapshot(key)
        val secretFields = i.info.fields.filter { it.type == FieldType.SECRET }
        val rows = jdbc.sql(
            """SELECT s.name, s.status, s.fingerprint, s.created_at, s.retire_after, a.email FROM integration_secret s
               LEFT JOIN admin_user a ON a.id = s.created_by WHERE s.integration_key = ? AND s.env = ? AND s.status IN ('ACTIVE', 'PREVIOUS')
               ORDER BY s.created_at DESC""",
        ).args(key, env.name).query { rs, _ ->
            listOf(rs.getString(1), rs.getString(2), rs.getString(3), rs.getTimestamp(4).toInstant(), rs.getTimestamp(5)?.toInstant(), rs.getString(6))
        }.list()
        val now = clock.instant()
        val secrets = secretFields.map { f ->
            val active = rows.firstOrNull { it[0] == f.name && it[1] == "ACTIVE" }
            val prev = rows.firstOrNull { it[0] == f.name && it[1] == "PREVIOUS" && (it[4] as Instant?)?.isAfter(now) == true }
            SecretState(
                f.name, f.label, active != null, active?.get(2) as String?, active?.get(3) as Instant?, (active?.get(5) as String?) ?: active?.let { "start-up (Vault)" },
                prev?.get(2) as String?, prev?.get(4) as Instant?,
            )
        }
        return EnvConfigView(env, s.settings[env].orEmpty().filterKeys { n -> i.info.fields.any { it.name == n && it.type != FieldType.SECRET } }, secrets)
    }

    // ------------------------------------------------------------------ proposing changes

    fun proposeSettings(c: ConsoleCaller, key: String, env: Env, b: SettingsBody): ChangeOutcome {
        c.require(ConsoleRole.ADMIN)
        val i = get(key)
        val current = snapshot(key).settings[env].orEmpty()
        val changed = b.settings.mapValues { it.value.trim() }.filter { (k, v) -> current[k] != v }
        if (changed.isEmpty()) throw BadRequest("no_change", "Nothing changed")
        val merged = current + changed
        val errors = validateSettings(i, env, changed, merged)
        if (errors.isNotEmpty()) throw BadRequest("invalid_settings", errors.joinToString("; "))
        val diff = changed.map { (k, v) -> DiffLine(k, label(i, k), current[k], v) }
        val payload = mapOf("settings" to changed, "before" to changed.keys.associateWith { current[it] })
        return propose(c, i, env, ChangeKind.SETTINGS, null, "Change ${diff.joinToString { it.label }}", diff, payload, b.reason, env == Env.LIVE)
    }

    fun proposeSecret(c: ConsoleCaller, key: String, env: Env, name: String, b: SecretBody): ChangeOutcome {
        c.require(ConsoleRole.ADMIN)
        val i = get(key)
        val f = i.info.fields.firstOrNull { it.name == name && it.type == FieldType.SECRET } ?: throw NotFound("Secret $name")
        val v = b.value
        if (v != v.trim() || v.isEmpty()) throw BadRequest("invalid_secret", "${f.label}: remove spaces at the start or end")
        if (v.length < f.minLength) throw BadRequest("invalid_secret", "${f.label}: at least ${f.minLength} characters")
        if (v.length > 8192) throw BadRequest("invalid_secret", "${f.label}: too long")
        val fp = crypto.fingerprint(v)
        val before = envView(key, env).secrets.first { it.name == name }.fingerprint
        if (before == fp) throw BadRequest("no_change", "This is already the current value")
        val diff = listOf(DiffLine(name, f.label, before?.let { "fingerprint $it" }, "fingerprint $fp"))
        val payload = mapOf("name" to name, "value" to crypto.encrypt(v, "change:$key:${env.name}:$name"), "fingerprint" to fp)
        return propose(c, i, env, ChangeKind.SECRET, name, (if (before == null) "Set " else "Rotate ") + f.label, diff, payload, b.reason, env == Env.LIVE)
    }

    fun proposeEnabled(c: ConsoleCaller, key: String, b: EnableBody): ChangeOutcome {
        c.require(ConsoleRole.ADMIN)
        val i = get(key)
        val s = snapshot(key)
        if (s.enabled == b.enabled) throw BadRequest("no_change", "Already ${if (b.enabled) "on" else "off"}")
        if (b.enabled) requireReady(i, s.activeEnv)
        val diff = listOf(DiffLine("enabled", "Switched on", s.enabled.toString(), b.enabled.toString()))
        // Switching off is an emergency stop: never waits for a second person.
        val needsApproval = b.enabled && s.activeEnv == Env.LIVE
        return propose(c, i, s.activeEnv, ChangeKind.ENABLE, null, if (b.enabled) "Switch on" else "Switch off", diff,
            mapOf("enabled" to b.enabled), b.reason, needsApproval)
    }

    fun proposeActiveEnv(c: ConsoleCaller, key: String, b: ActiveEnvBody): ChangeOutcome {
        c.require(ConsoleRole.ADMIN)
        val i = get(key)
        val s = snapshot(key)
        if (s.activeEnv == b.env) throw BadRequest("no_change", "Already using ${b.env.name.lowercase()}")
        requireReady(i, b.env)
        val diff = listOf(DiffLine("activeEnv", "Environment in use", s.activeEnv.name, b.env.name))
        return propose(c, i, b.env, ChangeKind.ACTIVE_ENV, null, "Use ${b.env.name.lowercase()}", diff, mapOf("env" to b.env.name), b.reason, true)
    }

    private fun propose(
        c: ConsoleCaller, i: Integration, env: Env, kind: ChangeKind, secretName: String?, summary: String, diff: List<DiffLine>,
        payload: Map<String, Any?>, reason: String?, needsApproval: Boolean,
    ): ChangeOutcome {
        if (needsApproval && reason.isNullOrBlank()) throw BadRequest("reason_required", "Say why, for the approver")
        val id = UUID.randomUUID()
        val full = payload + mapOf("diff" to diff, "reason" to reason?.trim()?.take(300), "secretName" to secretName)
        tx.executeWithoutResult {
            expireOld()
            val clash = jdbc.sql(
                """SELECT COUNT(*) FROM integration_change WHERE integration_key = ? AND status = 'PENDING' AND kind = ?
                   AND (kind IN ('ENABLE', 'ACTIVE_ENV') OR env = ?) AND (CAST(? AS TEXT) IS NULL OR payload::jsonb ->> 'secretName' = ?)""",
            ).args(i.info.key, kind.name, env.name, secretName, secretName).query(Long::class.java).single()!!
            if (clash > 0) throw Conflict("change_pending", "A change of this kind is already waiting for approval. Approve, reject or cancel it first")
            jdbc.sql(
                """INSERT INTO integration_change (id, integration_key, env, kind, summary, payload, status, proposed_by, expires_at)
                   VALUES (?, ?, ?, ?, ?, ?, 'PENDING', ?, ?)""",
            ).args(id, i.info.key, env.name, kind.name, summary, json.writeValueAsString(full), c.adminId, Timestamp.from(clock.instant().plus(approvalWindow))).update()
            audit.record(c, "CHANGE_PROPOSED", "integration:${i.info.key}", mapOf("change" to id.toString(), "env" to env.name, "kind" to kind.name,
                "summary" to summary, "diff" to diff, "reason" to reason, "needsApproval" to needsApproval))
            if (!needsApproval) apply(c, id, selfApplied = true)
        }
        invalidate(i.info.key)
        val v = change(id)
        return ChangeOutcome(v.status, v)
    }

    // ------------------------------------------------------------------ deciding

    fun approve(c: ConsoleCaller, id: UUID, b: DecisionBody): ChangeView {
        c.require(ConsoleRole.ADMIN)
        tx.executeWithoutResult {
            expireOld()
            val (key, proposer) = lockPending(id)
            if (proposer == c.adminId) throw Forbidden("four_eyes", "A second admin must approve a change you proposed")
            apply(c, id, selfApplied = false, note = b.note)
            invalidate(key)
        }
        return change(id)
    }

    fun reject(c: ConsoleCaller, id: UUID, b: DecisionBody): ChangeView = decide(c, id, ChangeStatus.REJECTED, b.note) { proposer ->
        c.require(ConsoleRole.ADMIN)
        if (proposer == c.adminId) throw Forbidden("own_change", "Cancel your own change instead")
        if (b.note.isNullOrBlank()) throw BadRequest("note_required", "Say why it is rejected")
    }

    fun cancel(c: ConsoleCaller, id: UUID): ChangeView = decide(c, id, ChangeStatus.CANCELLED, null) { proposer ->
        if (proposer != c.adminId) throw Forbidden("not_yours", "Only the person who proposed it can cancel it")
    }

    private fun decide(c: ConsoleCaller, id: UUID, to: ChangeStatus, note: String?, check: (UUID) -> Unit): ChangeView {
        tx.executeWithoutResult {
            expireOld()
            val (key, proposer) = lockPending(id)
            check(proposer)
            jdbc.sql("UPDATE integration_change SET status = ?, decided_by = ?, decided_at = now(), decision_note = ? WHERE id = ?")
                .args(to.name, c.adminId, note?.take(300), id).update()
            audit.record(c, "CHANGE_${to.name}", "integration:$key", mapOf("change" to id.toString(), "note" to note))
        }
        return change(id)
    }

    private fun lockPending(id: UUID): Pair<String, UUID> =
        jdbc.sql("SELECT integration_key, proposed_by, status FROM integration_change WHERE id = ? FOR UPDATE").args(id)
            .query { rs, _ -> Triple(rs.getString(1), rs.getObject(2, UUID::class.java), rs.getString(3)) }
            .optional().orElseThrow { NotFound("Change") }!!
            .also { if (it.third != "PENDING") throw Conflict("not_pending", "This change is already ${it.third.lowercase()}") }
            .let { it.first to it.second }

    /** Applies a pending change inside the caller's transaction, checking again that it still makes sense. */
    private fun apply(c: ConsoleCaller, id: UUID, selfApplied: Boolean, note: String? = null) {
        val row = jdbc.sql("SELECT integration_key, env, kind, payload, proposed_by FROM integration_change WHERE id = ?").args(id)
            .query { rs, _ -> listOf(rs.getString(1), rs.getString(2), rs.getString(3), rs.getString(4), rs.getObject(5, UUID::class.java)) }.single()!!
        val key = row[0] as String
        val env = Env.valueOf(row[1] as String)
        val kind = ChangeKind.valueOf(row[2] as String)
        @Suppress("UNCHECKED_CAST") val p = json.readValue(row[3] as String, Map::class.java) as Map<String, Any?>
        val i = get(key)
        invalidate(key)
        when (kind) {
            ChangeKind.SETTINGS -> {
                @Suppress("UNCHECKED_CAST") val settings = p["settings"] as Map<String, String>
                @Suppress("UNCHECKED_CAST") val before = p["before"] as Map<String, String?>
                val now = snapshot(key).settings[env].orEmpty()
                if (before.any { (k, v) -> now[k] != v }) throw Conflict("stale_change", "These settings changed after this was proposed. Reject it and propose again")
                val errors = validateSettings(i, env, settings, now + settings)
                if (errors.isNotEmpty()) throw BadRequest("invalid_settings", errors.joinToString("; "))
                for ((k, v) in settings) {
                    jdbc.sql(
                        """INSERT INTO integration_setting (integration_key, env, name, value, updated_at, updated_by) VALUES (?, ?, ?, ?, now(), ?)
                           ON CONFLICT (integration_key, env, name) DO UPDATE SET value = EXCLUDED.value, updated_at = now(), updated_by = EXCLUDED.updated_by""",
                    ).args(key, env.name, k, v, row[4]).update()
                }
            }
            ChangeKind.SECRET -> {
                val name = p["name"] as String
                val value = crypto.decrypt(p["value"] as String, "change:$key:${env.name}:$name")
                insertSecret(key, env, name, value, row[4] as UUID, if (selfApplied) null else c.adminId)
            }
            ChangeKind.ENABLE -> {
                val on = p["enabled"] as Boolean
                if (on) requireReady(i, snapshot(key).activeEnv)
                jdbc.sql("UPDATE integration SET enabled = ?, updated_at = now() WHERE key = ?").args(on, key).update()
            }
            ChangeKind.ACTIVE_ENV -> {
                requireReady(i, env)
                jdbc.sql("UPDATE integration SET active_env = ?, updated_at = now() WHERE key = ?").args(env.name, key).update()
            }
        }
        jdbc.sql("UPDATE integration_change SET status = 'APPLIED', decided_by = ?, decided_at = now(), decision_note = ? WHERE id = ?")
            .args(c.adminId, note?.take(300), id).update()
        audit.record(c, if (selfApplied) "CHANGE_APPLIED" else "CHANGE_APPROVED", "integration:$key",
            mapOf("change" to id.toString(), "env" to env.name, "kind" to kind.name, "note" to note))
        invalidate(key)
    }

    private fun insertSecret(key: String, env: Env, name: String, value: String, by: UUID?, approvedBy: UUID?) {
        val grace = get(key).info.fields.firstOrNull { it.name == name }?.rotationGraceHours ?: 0
        val now = clock.instant()
        jdbc.sql("UPDATE integration_secret SET status = 'RETIRED' WHERE integration_key = ? AND env = ? AND name = ? AND status = 'PREVIOUS'")
            .args(key, env.name, name).update()
        jdbc.sql(
            "UPDATE integration_secret SET status = ?, retire_after = ? WHERE integration_key = ? AND env = ? AND name = ? AND status = 'ACTIVE'",
        ).args(if (grace > 0) "PREVIOUS" else "RETIRED", if (grace > 0) Timestamp.from(now.plus(Duration.ofHours(grace))) else null, key, env.name, name).update()
        jdbc.sql(
            """INSERT INTO integration_secret (id, integration_key, env, name, ciphertext, fingerprint, status, created_by, approved_by)
               VALUES (?, ?, ?, ?, ?, ?, 'ACTIVE', ?, ?)""",
        ).args(UUID.randomUUID(), key, env.name, name, crypto.encrypt(value, "secret:$key:${env.name}:$name"), crypto.fingerprint(value), by, approvedBy).update()
    }

    /** Ends the grace period of a rotated secret now (e.g. the partner confirmed they switched). */
    fun retirePrevious(c: ConsoleCaller, key: String, env: Env, name: String) {
        c.require(ConsoleRole.ADMIN)
        tx.executeWithoutResult {
            val n = jdbc.sql("UPDATE integration_secret SET status = 'RETIRED' WHERE integration_key = ? AND env = ? AND name = ? AND status = 'PREVIOUS'")
                .args(key, env.name, name).update()
            if (n == 0) throw BadRequest("no_previous", "There is no previous value to retire")
            audit.record(c, "SECRET_PREVIOUS_RETIRED", "integration:$key", mapOf("env" to env.name, "name" to name))
        }
        invalidate(key)
    }

    // ------------------------------------------------------------------ listing changes

    fun changes(status: ChangeStatus?, key: String?, limit: Int = 100): List<ChangeView> {
        expireOldQuietly()
        return jdbc.sql(
            """SELECT c.id FROM integration_change c WHERE (CAST(? AS TEXT) IS NULL OR c.status = ?) AND (CAST(? AS TEXT) IS NULL OR c.integration_key = ?)
               ORDER BY c.proposed_at DESC LIMIT ?""",
        ).args(status?.name, status?.name, key, key, limit.coerceIn(1, 500)).query(UUID::class.java).list().map { change(it!!) }
    }

    fun change(id: UUID): ChangeView = jdbc.sql(
        """SELECT c.id, c.integration_key, c.env, c.kind, c.summary, c.payload, c.status, p.email, c.proposed_at, c.expires_at,
           d.email, c.decided_at, c.decision_note FROM integration_change c JOIN admin_user p ON p.id = c.proposed_by
           LEFT JOIN admin_user d ON d.id = c.decided_by WHERE c.id = ?""",
    ).args(id).query { rs, _ ->
        @Suppress("UNCHECKED_CAST") val p = json.readValue(rs.getString(6), Map::class.java) as Map<String, Any?>
        @Suppress("UNCHECKED_CAST") val diff = (p["diff"] as List<Map<String, Any?>>? ?: emptyList()).map {
            DiffLine(it["field"] as String, it["label"] as String, it["before"] as String?, it["after"] as String?)
        }
        val key = rs.getString(2)
        ChangeView(
            rs.getObject(1, UUID::class.java), key, all().firstOrNull { it.info.key == key }?.info?.name ?: key, Env.valueOf(rs.getString(3)),
            ChangeKind.valueOf(rs.getString(4)), rs.getString(5), diff, p["reason"] as String?, ChangeStatus.valueOf(rs.getString(7)),
            rs.getString(8), rs.getTimestamp(9).toInstant(), rs.getTimestamp(10).toInstant(), rs.getString(11),
            rs.getTimestamp(12)?.toInstant(), rs.getString(13),
        )
    }.optional().orElseThrow { NotFound("Change") }!!

    fun pendingCount(key: String? = null): Long {
        expireOldQuietly()
        return jdbc.sql("SELECT COUNT(*) FROM integration_change WHERE status = 'PENDING' AND (CAST(? AS TEXT) IS NULL OR integration_key = ?)")
            .args(key, key).query(Long::class.java).single()!!
    }

    private fun expireOld() {
        jdbc.sql("UPDATE integration_change SET status = 'EXPIRED', decided_at = now() WHERE status = 'PENDING' AND expires_at < ?")
            .args(Timestamp.from(clock.instant())).update()
    }

    private fun expireOldQuietly() = tx.executeWithoutResult { expireOld() }

    // ------------------------------------------------------------------ rules

    private fun label(i: Integration, name: String) = i.info.fields.firstOrNull { it.name == name }?.label ?: name

    private fun validateSettings(i: Integration, env: Env, changed: Map<String, String>, merged: Map<String, String>): List<String> {
        val errors = mutableListOf<String>()
        for ((k, v) in changed) {
            val f = i.info.fields.firstOrNull { it.name == k }
            if (f == null || f.type == FieldType.SECRET) { errors += "$k: unknown setting"; continue }
            if (v.length > 500) errors += "${f.label}: too long"
            if (v.isEmpty()) {
                if (f.required || (env == Env.LIVE && f.requiredInLive)) errors += "${f.label}: required"
                continue
            }
            when (f.type) {
                FieldType.URL -> {
                    val u = runCatching { URI(v) }.getOrNull()
                    if (u == null || u.host.isNullOrBlank() || u.scheme !in setOf("https", "http")) errors += "${f.label}: not a valid URL"
                    else if (env == Env.LIVE && u.scheme != "https") errors += "${f.label}: live endpoints must use https"
                    else if (u.userInfo != null) errors += "${f.label}: put credentials in a secret, not in the URL"
                }
                FieldType.NUMBER -> {
                    val n = v.toLongOrNull()
                    if (n == null) errors += "${f.label}: must be a whole number"
                    else if ((f.min != null && n < f.min) || (f.max != null && n > f.max)) errors += "${f.label}: between ${f.min} and ${f.max}"
                }
                FieldType.BOOLEAN -> if (v != "true" && v != "false") errors += "${f.label}: true or false"
                FieldType.CHOICE -> if (v !in f.choices) errors += "${f.label}: one of ${f.choices.joinToString()}"
                else -> {}
            }
        }
        if (errors.isEmpty()) errors += i.validate(env, merged)
        return errors
    }

    /** An environment can be put in use only when everything it requires is filled in. */
    private fun requireReady(i: Integration, env: Env) {
        val s = snapshot(i.info.key)
        val missing = i.info.fields.filter { it.required || (env == Env.LIVE && it.requiredInLive) }.filter { f ->
            if (f.type == FieldType.SECRET) s.secrets[env]?.get(f.name).isNullOrEmpty() else s.settings[env]?.get(f.name).isNullOrBlank()
        }
        if (missing.isNotEmpty()) {
            throw BadRequest("not_ready", "${env.name.lowercase().replaceFirstChar { it.uppercase() }} is missing: ${missing.joinToString { it.label }}")
        }
    }
}

@Component
@Order(0)
class IntegrationRegistration(private val store: IntegrationStore) : ApplicationRunner {
    override fun run(args: ApplicationArguments) = store.register()
}
