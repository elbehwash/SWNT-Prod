package com.swntq.pos

import com.swntq.common.BadRequest
import com.swntq.common.Conflict
import com.swntq.common.NotFound
import com.swntq.common.Unprocessable
import com.swntq.common.args
import org.springframework.dao.DuplicateKeyException
import org.springframework.jdbc.core.simple.JdbcClient
import org.springframework.stereotype.Service
import org.springframework.transaction.annotation.Transactional
import java.sql.Date
import java.sql.Timestamp
import java.time.Clock
import java.time.Instant
import java.time.LocalDate
import java.util.UUID

data class PosSession(
    val id: UUID, val number: Int, val staffId: UUID, val staffName: String, val businessDate: LocalDate, val status: String,
    val openingCash: Long, val expectedCash: Long?, val countedCash: Long?, val difference: Long?, val closeNote: String?,
    val openedAt: Instant, val closedAt: Instant?,
)

/** X report while open, Z report once closed (PAY-02, PAY-07). */
data class SessionReport(
    val session: PosSession,
    val kind: String,
    val orders: Int,
    val gross: Long,
    val discounts: Long,
    val serviceCharge: Long,
    val tax: Long,
    val cashSales: Long,
    val swntqSales: Long,
    val cashRefunds: Long,
    val swntqRefunds: Long,
    val cashIn: Long,
    val cashOut: Long,
    val expectedCash: Long,
    val moves: List<Map<String, Any?>>,
    val topProducts: List<Map<String, Any?>>,
    val voids: Int,
    /** Store credit spent on sales and issued on returns (exchanges): no cash moves for either. */
    val creditSales: Long = 0,
    val creditRefunds: Long = 0,
)

data class OpenSessionBody(val openingCash: Long)
data class CashMoveBody(val kind: String, val amount: Long, val reason: String, val approval: Approval? = null)
data class CloseSessionBody(val countedCash: Long, val note: String? = null, val approval: Approval? = null)

@Service
class SessionService(
    private val jdbc: JdbcClient,
    private val catalog: CatalogService,
    private val access: PosAccess,
    private val audit: PosAudit,
    private val clock: Clock,
) {
    fun current(actor: PosActor): PosSession? =
        query("s.staff_id = ? AND s.status = 'OPEN'", listOf(actor.staff.id)).firstOrNull()

    fun requireOpen(actor: PosActor): PosSession =
        current(actor) ?: throw Unprocessable("session_required", "Open your cash drawer (session) first")

    fun get(actor: PosActor, id: UUID): PosSession =
        query("s.id = ? AND s.merchant_id = ?", listOf(id, actor.merchantId)).firstOrNull() ?: throw NotFound("Session")

    fun list(actor: PosActor, limit: Int): List<PosSession> {
        access.require(actor, StaffRole.MANAGER)
        return query("s.merchant_id = ?", listOf(actor.merchantId), limit.coerceIn(1, 200))
    }

    fun businessDate(sessionId: UUID): LocalDate =
        jdbc.sql("SELECT business_date FROM pos_session WHERE id = ?").param(sessionId).query { rs, _ -> rs.getDate(1).toLocalDate() }.single()

    @Transactional
    fun open(actor: PosActor, b: OpenSessionBody): PosSession {
        access.require(actor, StaffRole.CASHIER)
        if (b.openingCash < 0 || b.openingCash > 100_000_000) throw BadRequest("invalid_amount", "Enter the cash in the drawer")
        current(actor)?.let { return it }
        val number = jdbc.sql(
            """INSERT INTO pos_counter (merchant_id, name, value) VALUES (?, 'SESSION', 1)
               ON CONFLICT (merchant_id, name) DO UPDATE SET value = pos_counter.value + 1 RETURNING value""",
        ).param(actor.merchantId).query(Long::class.java).single()!!.toInt()
        val id = UUID.randomUUID()
        val now = clock.instant()
        try {
            jdbc.sql(
                """INSERT INTO pos_session (id, merchant_id, staff_id, number, business_date, status, opening_cash, opened_at)
                   VALUES (?, ?, ?, ?, ?, 'OPEN', ?, ?)""",
            ).args(id, actor.merchantId, actor.staff.id, number, Date.valueOf(catalog.settings(actor.merchantId).businessDate(now)),
                b.openingCash, Timestamp.from(now)).update()
        } catch (e: DuplicateKeyException) {
            throw Conflict("session_open", "You already have an open session")
        }
        audit.log(actor, "SESSION_OPENED", "session", id.toString(), mapOf("number" to number, "openingCash" to b.openingCash))
        return get(actor, id)
    }

    /** Cash in (e.g. change float) or out (e.g. paying a supplier). Taking cash out needs a manager. */
    @Transactional
    fun move(actor: PosActor, id: UUID, b: CashMoveBody): SessionReport {
        val s = get(actor, id)
        if (s.status != "OPEN") throw Conflict("session_closed", "This session is closed")
        if (s.staffId != actor.staff.id) access.require(actor, StaffRole.MANAGER)
        if (b.kind !in setOf("IN", "OUT")) throw BadRequest("invalid_kind", "Kind is IN or OUT")
        if (b.amount <= 0) throw BadRequest("invalid_amount", "Enter an amount")
        if (b.reason.isBlank()) throw BadRequest("reason_required", "Enter a reason")
        val approver = if (b.kind == "OUT") access.approve(actor, StaffRole.MANAGER, b.approval, "taking cash out of the drawer") else null
        if (b.kind == "OUT" && expectedCash(id) < b.amount) throw Unprocessable("drawer_short", "There is not enough cash in the drawer")
        val moveId = UUID.randomUUID()
        jdbc.sql("INSERT INTO pos_cash_move (id, session_id, kind, amount, reason, staff_id) VALUES (?, ?, ?, ?, ?, ?)")
            .args(moveId, id, b.kind, b.amount, b.reason.take(200), actor.staff.id).update()
        audit.log(actor, "CASH_${b.kind}", "session", id.toString(), mapOf("amount" to b.amount, "reason" to b.reason, "approvedBy" to approver?.name))
        return report(actor, id)
    }

    /** Z: the cashier counts the drawer. Any shortage or surplus is recorded against the cashier (PAY-07). */
    @Transactional
    fun close(actor: PosActor, id: UUID, b: CloseSessionBody): SessionReport {
        val s = get(actor, id)
        if (s.status != "OPEN") throw Conflict("session_closed", "This session is already closed")
        if (s.staffId != actor.staff.id) access.approve(actor, StaffRole.MANAGER, b.approval, "closing another cashier's session")
        if (b.countedCash < 0) throw BadRequest("invalid_amount", "Enter the cash you counted")
        val open = jdbc.sql("SELECT COUNT(*) FROM pos_order WHERE session_id = ? AND status IN ('DRAFT', 'OPEN') AND paid > 0").param(id)
            .query(Int::class.java).single()!!
        if (open > 0) throw Conflict("orders_open", "$open order(s) in this session are partly paid. Finish them first")
        val expected = expectedCash(id)
        val diff = b.countedCash - expected
        if (diff != 0L && b.note.isNullOrBlank()) throw BadRequest("note_required", "The count is off by EGP ${diff / 100.0}. Add a note")
        jdbc.sql(
            """UPDATE pos_session SET status = 'CLOSED', expected_cash = ?, counted_cash = ?, close_note = ?, closed_at = ?, closed_by = ?
               WHERE id = ? AND status = 'OPEN'""",
        ).args(expected, b.countedCash, b.note?.take(300), Timestamp.from(clock.instant()), actor.staff.id, id).update()
        audit.log(actor, "SESSION_CLOSED", "session", id.toString(), mapOf("expected" to expected, "counted" to b.countedCash, "difference" to diff))
        return report(actor, id)
    }

    fun expectedCash(id: UUID): Long =
        jdbc.sql(
            """SELECT s.opening_cash
                 + COALESCE((SELECT SUM(amount) FROM pos_payment WHERE session_id = s.id AND method = 'CASH'), 0)
                 - COALESCE((SELECT SUM(amount) FROM pos_refund WHERE session_id = s.id AND method = 'CASH'), 0)
                 + COALESCE((SELECT SUM(CASE WHEN kind = 'IN' THEN amount ELSE -amount END) FROM pos_cash_move WHERE session_id = s.id), 0)
               FROM pos_session s WHERE s.id = ?""",
        ).param(id).query(Long::class.java).single()!!

    fun report(actor: PosActor, id: UUID): SessionReport {
        val s = get(actor, id)
        if (s.staffId != actor.staff.id) access.require(actor, StaffRole.MANAGER)
        fun sum(sql: String) = jdbc.sql(sql).param(id).query(Long::class.java).single()!!
        val totals = jdbc.sql(
            """SELECT COUNT(*), COALESCE(SUM(subtotal), 0), COALESCE(SUM(discount), 0), COALESCE(SUM(service_charge), 0), COALESCE(SUM(tax), 0)
               FROM pos_order WHERE session_id = ? AND status = 'PAID'""",
        ).param(id).query { rs, _ -> listOf(rs.getLong(1), rs.getLong(2), rs.getLong(3), rs.getLong(4), rs.getLong(5)) }.single()
        val moves = jdbc.sql(
            """SELECT m.kind, m.amount, m.reason, st.name, m.created_at FROM pos_cash_move m JOIN pos_staff st ON st.id = m.staff_id
               WHERE m.session_id = ? ORDER BY m.created_at""",
        ).param(id).query { rs, _ ->
            mapOf("kind" to rs.getString(1), "amount" to rs.getLong(2), "reason" to rs.getString(3), "staffName" to rs.getString(4), "at" to rs.getTimestamp(5).toInstant())
        }.list()
        val top = jdbc.sql(
            """SELECT l.name, SUM(l.qty), SUM(l.total) FROM pos_order_line l JOIN pos_order o ON o.id = l.order_id
               WHERE o.session_id = ? AND o.status = 'PAID' AND NOT l.voided GROUP BY l.name ORDER BY SUM(l.total) DESC LIMIT 10""",
        ).param(id).query { rs, _ -> mapOf("name" to rs.getString(1), "qty" to rs.getLong(2), "total" to rs.getLong(3)) }.list()
        val voids = jdbc.sql(
            """SELECT COUNT(*) FROM pos_order_line l JOIN pos_order o ON o.id = l.order_id WHERE o.session_id = ? AND l.voided""",
        ).param(id).query(Int::class.java).single()!!
        val cashIn = sum("SELECT COALESCE(SUM(amount), 0) FROM pos_cash_move WHERE session_id = ? AND kind = 'IN'")
        val cashOut = sum("SELECT COALESCE(SUM(amount), 0) FROM pos_cash_move WHERE session_id = ? AND kind = 'OUT'")
        return SessionReport(
            s, if (s.status == "OPEN") "X" else "Z", totals[0].toInt(), totals[1], totals[2], totals[3], totals[4],
            sum("SELECT COALESCE(SUM(amount), 0) FROM pos_payment WHERE session_id = ? AND method = 'CASH'"),
            sum("SELECT COALESCE(SUM(amount), 0) FROM pos_payment WHERE session_id = ? AND method = 'SWNTQ'"),
            sum("SELECT COALESCE(SUM(amount), 0) FROM pos_refund WHERE session_id = ? AND method = 'CASH'"),
            sum("SELECT COALESCE(SUM(amount), 0) FROM pos_refund WHERE session_id = ? AND method = 'SWNTQ'"),
            cashIn, cashOut, s.expectedCash ?: expectedCash(id), moves, top, voids,
            sum("SELECT COALESCE(SUM(amount), 0) FROM pos_payment WHERE session_id = ? AND method = 'CREDIT'"),
            sum("SELECT COALESCE(SUM(r.amount), 0) FROM pos_refund r WHERE r.method = 'CREDIT' AND r.order_id IN (SELECT id FROM pos_order WHERE session_id = ?)"),
        )
    }

    private fun query(where: String, v: List<Any>, limit: Int = 50): List<PosSession> =
        jdbc.sql(
            """SELECT s.id, s.number, s.staff_id, st.name, s.business_date, s.status, s.opening_cash, s.expected_cash, s.counted_cash,
                      s.close_note, s.opened_at, s.closed_at
               FROM pos_session s JOIN pos_staff st ON st.id = s.staff_id WHERE $where ORDER BY s.opened_at DESC LIMIT $limit""",
        ).params(v).query { rs, _ ->
            val expected = rs.getObject(8) as Long?; val counted = rs.getObject(9) as Long?
            PosSession(
                rs.getObject(1, UUID::class.java), rs.getInt(2), rs.getObject(3, UUID::class.java), rs.getString(4),
                rs.getDate(5).toLocalDate(), rs.getString(6), rs.getLong(7), expected, counted,
                if (expected != null && counted != null) counted - expected else null, rs.getString(10),
                rs.getTimestamp(11).toInstant(), rs.getTimestamp(12)?.toInstant(),
            )
        }.list()
}
