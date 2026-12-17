package com.swntq.console

import com.swntq.common.Hashing
import com.swntq.common.args
import org.springframework.jdbc.core.simple.JdbcClient
import org.springframework.stereotype.Service
import org.springframework.transaction.annotation.Propagation
import org.springframework.transaction.annotation.Transactional
import tools.jackson.databind.ObjectMapper
import java.sql.Timestamp
import java.time.Clock
import java.time.Instant
import java.time.temporal.ChronoUnit
import java.util.UUID

data class AuditEntry(
    val seq: Long, val at: Instant, val actorId: UUID?, val actorEmail: String?, val action: String, val target: String,
    val detail: Map<String, Any?>, val ip: String?,
)

data class ChainCheck(val ok: Boolean, val checked: Long, val brokenAt: Long?, val detail: String)

/**
 * Append-only, hash-chained log of everything done in the console. Each row's hash covers the previous
 * row's hash, so a row edited or removed directly in the database is detected by [verify]. Rows are
 * written in the caller's transaction (a change and its audit row commit together). The database also
 * refuses UPDATE and DELETE on the table.
 */
@Service
class AuditLog(private val jdbc: JdbcClient, private val json: ObjectMapper, private val clock: Clock) {

    @Transactional(propagation = Propagation.REQUIRED)
    fun record(actor: ConsoleCaller?, action: String, target: String, detail: Map<String, Any?> = emptyMap()) =
        write(actor?.adminId, actor?.email, actor?.ip, action, target, detail)

    @Transactional(propagation = Propagation.REQUIRED)
    fun recordAnonymous(email: String?, ip: String?, action: String, target: String, detail: Map<String, Any?> = emptyMap()) =
        write(null, email, ip, action, target, detail)

    private fun write(actorId: UUID?, email: String?, ip: String?, action: String, target: String, detail: Map<String, Any?>) {
        jdbc.sql("SELECT pg_advisory_xact_lock(7331001)").query().singleRow() // one writer at a time keeps the chain linear
        val prev = jdbc.sql("SELECT hash FROM admin_audit ORDER BY seq DESC LIMIT 1").query(String::class.java).optional().orElse("GENESIS")
        val at = clock.instant().truncatedTo(ChronoUnit.MICROS)
        val detailJson = json.writeValueAsString(detail.toSortedMap())
        val hash = rowHash(prev, at, actorId, email, action, target, detailJson, ip)
        jdbc.sql(
            "INSERT INTO admin_audit (at, actor_id, actor_email, action, target, detail, ip, prev_hash, hash) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)",
        ).args(Timestamp.from(at), actorId, email, action, target, detailJson, ip, prev, hash).update()
    }

    fun list(target: String?, action: String?, beforeSeq: Long?, limit: Int): List<AuditEntry> =
        jdbc.sql(
            """SELECT seq, at, actor_id, actor_email, action, target, detail, ip FROM admin_audit
               WHERE (CAST(? AS TEXT) IS NULL OR target LIKE ?) AND (CAST(? AS TEXT) IS NULL OR action = ?)
               AND (CAST(? AS BIGINT) IS NULL OR seq < ?) ORDER BY seq DESC LIMIT ?""",
        ).args(target, target?.let { "$it%" }, action, action, beforeSeq, beforeSeq, limit.coerceIn(1, 500)).query { rs, _ ->
            @Suppress("UNCHECKED_CAST")
            AuditEntry(
                rs.getLong(1), rs.getTimestamp(2).toInstant(), rs.getObject(3, UUID::class.java), rs.getString(4), rs.getString(5),
                rs.getString(6), json.readValue(rs.getString(7), Map::class.java) as Map<String, Any?>, rs.getString(8),
            )
        }.list()

    /** Walks the whole chain and reports the first row whose hash does not match. */
    fun verify(): ChainCheck {
        var prev = "GENESIS"; var n = 0L
        var broken: Pair<Long, String>? = null
        jdbc.sql("SELECT seq, at, actor_id, actor_email, action, target, detail, ip, prev_hash, hash FROM admin_audit ORDER BY seq")
            .query { rs ->
                if (broken != null) return@query
                n++
                val seq = rs.getLong(1)
                val expected = rowHash(
                    prev, rs.getTimestamp(2).toInstant(), rs.getObject(3, UUID::class.java), rs.getString(4), rs.getString(5),
                    rs.getString(6), rs.getString(7), rs.getString(8),
                )
                when {
                    rs.getString(9) != prev -> broken = seq to "row $seq does not follow row before it (a row was removed or reordered)"
                    rs.getString(10) != expected -> broken = seq to "row $seq was changed after it was written"
                }
                prev = rs.getString(10)
            }
        return broken?.let { ChainCheck(false, n, it.first, it.second) } ?: ChainCheck(true, n, null, "All $n entries intact")
    }

    private fun rowHash(prev: String, at: Instant, actorId: UUID?, email: String?, action: String, target: String, detail: String, ip: String?) =
        Hashing.sha256Hex(listOf(prev, at.toString(), actorId?.toString() ?: "", email ?: "", action, target, detail, ip ?: "").joinToString("\u001f"))
}
