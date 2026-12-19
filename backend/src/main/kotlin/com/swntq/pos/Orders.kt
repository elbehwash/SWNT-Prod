package com.swntq.pos

import com.swntq.common.BadRequest
import com.swntq.common.Conflict
import com.swntq.common.Forbidden
import com.swntq.common.NotFound
import com.swntq.common.Unprocessable
import com.swntq.common.args
import com.swntq.merchant.MerchantService
import com.swntq.merchant.QrCodes
import com.swntq.payments.IntentPaidHook
import com.swntq.payments.RefundService
import org.springframework.context.ApplicationEventPublisher
import org.springframework.jdbc.core.simple.JdbcClient
import org.springframework.scheduling.annotation.Scheduled
import org.springframework.stereotype.Service
import org.springframework.transaction.annotation.Transactional
import org.springframework.transaction.support.TransactionTemplate
import tools.jackson.databind.ObjectMapper
import java.sql.Date
import java.sql.Timestamp
import java.time.Clock
import java.time.Instant
import java.time.LocalDate
import java.util.UUID

// ---------------------------------------------------------------------------------------------- API shapes

/** A chosen option: group id and choice id from the product's option groups. */
data class ChosenOption(val group: String, val option: String)

/** [qty]: pieces, or grams for products sold by weight. [rx]: the prescription reference, required for prescription items. */
data class LineInput(
    val id: UUID, val productId: UUID, val qty: Int, val options: List<ChosenOption> = emptyList(),
    val note: String? = null, val discountBps: Int = 0, val rx: String? = null,
)

/** The whole order as the device has it. The server prices it from the menu (SYS-01: devices may create orders offline). */
data class OrderInput(
    val service: String = "DINE_IN", val tableId: UUID? = null, val guests: Int? = null, val note: String? = null,
    val discountBps: Int = 0, val lines: List<LineInput> = emptyList(), val approval: Approval? = null,
    /** Optional: the version the device last saw. When given and stale, the request is refused instead of overwriting. */
    val version: Int? = null, val customerName: String? = null,
)

data class OrderLine(
    val id: UUID, val productId: UUID, val name: String, val qty: Int, val unitPrice: Long, val options: List<Map<String, Any?>>,
    val note: String?, val discountBps: Int, val total: Long, val sentQty: Int, val refundedQty: Int, val station: String,
    val voided: Boolean, val voidReason: String?, val unit: String = "EACH", val rxRef: String? = null,
)

data class OrderPayment(
    val id: UUID, val method: String, val amount: Long, val tendered: Long?, val change: Long?, val staffName: String?, val at: Instant,
)

data class OrderRefund(
    val id: UUID, val creditNoteNo: Long, val method: String, val amount: Long, val reason: String, val staffName: String?, val at: Instant,
    /** For a refund to store credit: the code the customer spends later. */
    val creditCode: String? = null,
)

data class KitchenTicketView(
    val id: UUID, val orderId: UUID, val orderNumber: Int, val seq: Int, val station: String, val status: String,
    val tableName: String?, val service: String, val channel: String, val customerName: String?, val note: String?,
    val createdAt: Instant, val lines: List<Map<String, Any?>>,
)

data class Order(
    val id: UUID, val number: Int, val channel: String, val service: String, val status: String, val tableId: UUID?,
    val tableName: String?, val guests: Int?, val sessionId: UUID?, val staffName: String?, val customerName: String?, val note: String?,
    val discountBps: Int, val subtotal: Long, val discount: Long, val serviceCharge: Long, val tax: Long, val total: Long,
    val paid: Long, val refunded: Long, val due: Long, val receiptNo: Long?, val businessDate: LocalDate?, val kitchenStatus: String?,
    val acceptBy: Instant?, val createdAt: Instant, val paidAt: Instant?, val version: Int, val lines: List<OrderLine>,
    val payments: List<OrderPayment>, val refunds: List<OrderRefund>,
    val merchantName: String? = null, val intentId: UUID? = null, val qr: String? = null,
    /** The ETA e-receipt for this sale, once the merchant issues them. */
    val eReceipt: com.swntq.integrations.EReceiptView? = null,
)

data class CashPaymentBody(val id: UUID, val amount: Long, val tendered: Long? = null)
data class QrBody(val amount: Long? = null)
data class SplitBody(val newOrderId: UUID, val lines: List<Map<String, Any>>)
data class RefundLine(val lineId: UUID, val qty: Int)
/** [method]: CASH, SWNTQ (back to the customer's wallet) or CREDIT (store credit for an exchange). */
data class RefundBody(val id: UUID, val lines: List<RefundLine> = emptyList(), val amount: Long? = null, val method: String = "CASH", val reason: String, val approval: Approval? = null)
data class CreditPaymentBody(val id: UUID, val code: String, val amount: Long? = null)
data class ReasonBody(val reason: String? = null, val approval: Approval? = null)
data class TransferBody(val tableId: UUID)

/** Live events for the merchant's devices: new online orders, kitchen updates, table changes. */
data class PosNotice(val merchantId: UUID, val name: String, val data: Map<String, Any?>)

@Service
class OrderService(
    private val jdbc: JdbcClient,
    private val json: ObjectMapper,
    private val catalog: CatalogService,
    private val stock: StockService,
    private val access: PosAccess,
    private val audit: PosAudit,
    private val sessions: SessionService,
    private val refunds: RefundService,
    private val merchants: MerchantService,
    private val events: ApplicationEventPublisher,
    private val tx: TransactionTemplate,
    private val clock: Clock,
    private val integrations: com.swntq.integrations.IntegrationStore,
) : IntentPaidHook {

    // ------------------------------------------------------------------ reading

    fun get(merchantId: UUID, id: UUID): Order = find(merchantId, id) ?: throw NotFound("Order")

    fun find(merchantId: UUID?, id: UUID): Order? {
        val head = jdbc.sql(
            """SELECT o.id, o.number, o.channel, o.service, o.status, o.table_id, t.name, o.guests, o.session_id, s.name,
                      COALESCE(o.customer_name, u.full_name), o.note, o.discount_bps, o.subtotal, o.discount, o.service_charge, o.tax, o.total,
                      o.paid, o.refunded, o.receipt_no, o.business_date, o.kitchen_status, o.accept_by, o.created_at, o.paid_at,
                      o.version, o.merchant_id, o.intent_id
               FROM pos_order o LEFT JOIN pos_table t ON t.id = o.table_id LEFT JOIN pos_staff s ON s.id = o.staff_id
               LEFT JOIN app_user u ON u.id = o.customer_id
               WHERE o.id = ? AND (CAST(? AS UUID) IS NULL OR o.merchant_id = ?)""",
        ).args(id, merchantId, merchantId).query { rs, _ ->
            val total = rs.getLong(18); val paid = rs.getLong(19)
            val intentId = rs.getObject(29, UUID::class.java)
            Order(
                rs.getObject(1, UUID::class.java), rs.getInt(2), rs.getString(3), rs.getString(4), rs.getString(5),
                rs.getObject(6, UUID::class.java), rs.getString(7), rs.getObject(8) as Int?, rs.getObject(9, UUID::class.java),
                rs.getString(10), rs.getString(11), rs.getString(12), rs.getInt(13), rs.getLong(14), rs.getLong(15), rs.getLong(16),
                rs.getLong(17), total, paid, rs.getLong(20), maxOf(0, total - paid), rs.getObject(21) as Long?,
                rs.getDate(22)?.toLocalDate(), rs.getString(23), rs.getTimestamp(24)?.toInstant(), rs.getTimestamp(25).toInstant(),
                rs.getTimestamp(26)?.toInstant(), rs.getInt(27), emptyList(), emptyList(), emptyList(),
                merchantName = rs.getObject(28, UUID::class.java).toString(), intentId = intentId,
                qr = intentId?.let { QrCodes.forIntent(it) },
            )
        }.optional().orElse(null) ?: return null
        val lines = jdbc.sql(
            """SELECT id, product_id, name, qty, unit_price, options::text, note, discount_bps, total, sent_qty, refunded_qty, station,
                      voided, void_reason, unit, rx_ref FROM pos_order_line WHERE order_id = ? ORDER BY sort, id""",
        ).param(id).query { rs, _ ->
            @Suppress("UNCHECKED_CAST")
            OrderLine(
                rs.getObject(1, UUID::class.java), rs.getObject(2, UUID::class.java), rs.getString(3), rs.getInt(4), rs.getLong(5),
                json.readValue(rs.getString(6), List::class.java) as List<Map<String, Any?>>, rs.getString(7), rs.getInt(8),
                rs.getLong(9), rs.getInt(10), rs.getInt(11), rs.getString(12), rs.getBoolean(13), rs.getString(14),
                rs.getString(15), rs.getString(16),
            )
        }.list()
        val payments = jdbc.sql(
            """SELECT p.id, p.method, p.amount, p.tendered, p.change_due, s.name, p.created_at FROM pos_payment p
               LEFT JOIN pos_staff s ON s.id = p.staff_id WHERE p.order_id = ? ORDER BY p.created_at""",
        ).param(id).query { rs, _ ->
            OrderPayment(rs.getObject(1, UUID::class.java), rs.getString(2), rs.getLong(3), rs.getObject(4) as Long?, rs.getObject(5) as Long?,
                rs.getString(6), rs.getTimestamp(7).toInstant())
        }.list()
        val refundRows = jdbc.sql(
            """SELECT r.id, r.credit_note_no, r.method, r.amount, r.reason, s.name, r.created_at, c.code FROM pos_refund r
               LEFT JOIN pos_staff s ON s.id = r.staff_id LEFT JOIN pos_credit c ON c.id = r.credit_id WHERE r.order_id = ? ORDER BY r.created_at""",
        ).param(id).query { rs, _ ->
            OrderRefund(rs.getObject(1, UUID::class.java), rs.getLong(2), rs.getString(3), rs.getLong(4), rs.getString(5), rs.getString(6),
                rs.getTimestamp(7).toInstant(), rs.getString(8))
        }.list()
        val merchantName = merchants.find(UUID.fromString(head.merchantName!!))?.name
        val portal = runCatching { integrations.config(com.swntq.integrations.EtaReceiptsIntegration.KEY).setting("portalUrl") }.getOrNull()
        return head.copy(lines = lines, payments = payments, refunds = refundRows, merchantName = merchantName,
            eReceipt = com.swntq.integrations.EtaReceiptService.viewFor(jdbc, portal, id))
    }

    fun list(merchantId: UUID, status: String?, date: LocalDate?, limit: Int): List<Order> {
        val ids = jdbc.sql(
            """SELECT id FROM pos_order WHERE merchant_id = ?
               AND (CAST(? AS VARCHAR) IS NULL OR status = ANY(string_to_array(?, ',')))
               AND (CAST(? AS DATE) IS NULL OR COALESCE(business_date, (created_at AT TIME ZONE 'Africa/Cairo')::date) = ?)
               ORDER BY created_at DESC LIMIT ?""",
        ).args(merchantId, status, status, date?.let { Date.valueOf(it) }, date?.let { Date.valueOf(it) }, limit.coerceIn(1, 300))
            .query(UUID::class.java).list()
        return ids.mapNotNull { find(merchantId, it!!) }
    }

    // ------------------------------------------------------------------ taking orders at the POS

    /**
     * Creates or updates a POS order from the device's copy (idempotent: the same body twice changes nothing).
     * Removing or reducing what the kitchen already received is a void and needs a manager (ID-07, SYS-02).
     */
    @Transactional
    fun save(actor: PosActor, id: UUID, input: OrderInput): Order {
        val settings = catalog.settings(actor.merchantId)
        val existing = lock(actor.merchantId, id)
        if (existing != null) {
            if (existing.status !in setOf("DRAFT", "OPEN")) throw Conflict("order_closed", "This order is ${existing.status.lowercase()} and cannot be changed")
            if (input.version != null && input.version != existing.version) throw Conflict("order_changed", "Someone else changed this order. Reload it")
        }
        if (input.service !in setOf("DINE_IN", "TAKEAWAY")) throw BadRequest("invalid_service", "Service is DINE_IN or TAKEAWAY")
        if (input.service == "DINE_IN" && input.tableId == null && existing?.tableId == null) throw BadRequest("table_required", "Choose a table")
        val tableId = if (input.service == "TAKEAWAY") null else input.tableId ?: existing?.tableId
        if (tableId != null) checkTable(actor.merchantId, tableId)
        if (input.lines.map { it.id }.toSet().size != input.lines.size) throw BadRequest("duplicate_line", "Line ids must be unique")

        // Discounts above the limit need a manager.
        val maxDiscount = (input.lines.map { it.discountBps } + input.discountBps).maxOrNull() ?: 0
        if (maxDiscount !in 0..10000) throw BadRequest("invalid_discount", "Discount must be 0 to 100%")
        val oldMax = existing?.let { (it.lines.map { l -> l.discountBps } + it.discountBps).maxOrNull() } ?: 0
        var approver: Staff? = null
        if (maxDiscount > settings.discountApprovalBps && maxDiscount > oldMax) {
            approver = access.approve(actor, StaffRole.MANAGER, input.approval, "a discount of ${maxDiscount / 100}%")
        }

        val orderId = id
        if (existing == null) {
            val number = nextCounter(actor.merchantId, "ORDER").let { ((it - 1) % 999 + 1).toInt() }
            jdbc.sql(
                """INSERT INTO pos_order (id, merchant_id, number, channel, service, status, table_id, guests, staff_id, note, customer_name)
                   VALUES (?, ?, ?, 'POS', ?, 'DRAFT', ?, ?, ?, ?, ?)""",
            ).args(orderId, actor.merchantId, number, input.service, tableId, input.guests, actor.staff.id, input.note?.take(300), input.customerName?.take(120)).update()
            audit.log(actor, "ORDER_OPENED", "order", orderId.toString(), mapOf("number" to number, "service" to input.service, "table" to tableId?.toString()))
        }

        val old = existing?.lines?.associateBy { it.id } ?: emptyMap()
        val incoming = input.lines.associateBy { it.id }
        val voids = mutableListOf<Triple<OrderLine, Int, String>>() // line, qty voided, station

        // Lines that left the order or shrank below what the kitchen has.
        for (o in old.values.filter { !it.voided }) {
            val n = incoming[o.id]
            val newQty = n?.qty ?: 0
            if (newQty < o.sentQty) {
                val a = approver ?: access.approve(actor, StaffRole.MANAGER, input.approval, "removing ${o.name} already sent to the kitchen")
                approver = a
                voids += Triple(o, o.sentQty - newQty, o.station)
            }
            if (n == null) {
                if (o.sentQty > 0) {
                    jdbc.sql("UPDATE pos_order_line SET voided = TRUE, void_reason = ?, sent_qty = 0 WHERE id = ?")
                        .args("Removed", o.id).update()
                } else {
                    // Never sent and never paid: not a financial record yet, so it can go. The audit keeps the trace.
                    jdbc.sql("DELETE FROM pos_ticket_line WHERE line_id = ?").param(o.id).update()
                    jdbc.sql("DELETE FROM pos_order_line WHERE id = ?").param(o.id).update()
                }
                audit.log(actor, if (o.sentQty > 0) "LINE_VOIDED" else "LINE_REMOVED", "order", orderId.toString(),
                    mapOf("product" to o.name, "qty" to o.qty, "approvedBy" to approver?.name))
            }
        }

        input.lines.forEachIndexed { index, l ->
            val product = catalog.product(actor.merchantId, l.productId) ?: throw NotFound("Product")
            checkQty(product, l.qty, online = false)
            val priced = price(product, l.options)
            val prev = old[l.id]
            if (prev != null && prev.productId != l.productId) throw BadRequest("line_product_changed", "A line cannot change its product")
            val added = l.qty - (prev?.qty ?: 0)
            if (added > 0 && (!product.available || product.archived)) throw Unprocessable("product_unavailable", "${product.name} is sold out")
            if (added > 0) stock.check(product, priced.stockKey, l.qty * priced.stockUnits, orderId)
            val rx = l.rx?.trim()?.take(120)?.ifEmpty { null } ?: prev?.rxRef
            if (product.needsPrescription && rx == null) {
                throw Unprocessable("prescription_required", "${product.name} needs a prescription: enter the prescription number or doctor")
            }
            val total = Pricing.lineTotal(priced.unitPrice, l.qty, l.discountBps, product.unit)
            val sent = minOf(prev?.sentQty ?: 0, l.qty)
            jdbc.sql(
                """INSERT INTO pos_order_line (id, order_id, product_id, name, qty, unit_price, options, note, discount_bps, total, sent_qty, station, sort,
                       unit, stock_key, stock_units, rx_ref)
                   VALUES (?, ?, ?, ?, ?, ?, CAST(? AS jsonb), ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                   ON CONFLICT (id) DO UPDATE SET qty = EXCLUDED.qty, unit_price = EXCLUDED.unit_price, options = EXCLUDED.options,
                       name = EXCLUDED.name, note = EXCLUDED.note, discount_bps = EXCLUDED.discount_bps, total = EXCLUDED.total,
                       sent_qty = EXCLUDED.sent_qty, sort = EXCLUDED.sort, stock_key = EXCLUDED.stock_key, stock_units = EXCLUDED.stock_units,
                       rx_ref = EXCLUDED.rx_ref
                   WHERE pos_order_line.order_id = EXCLUDED.order_id AND NOT pos_order_line.voided""",
            ).args(l.id, orderId, product.id, priced.label, l.qty, priced.unitPrice, json.writeValueAsString(priced.snapshot), l.note?.take(200), l.discountBps,
                total, sent, product.station, index, product.unit, priced.stockKey, priced.stockUnits, rx).update()
            if (product.needsPrescription && prev?.rxRef != rx) {
                audit.log(actor, "PRESCRIPTION_ITEM", "order", orderId.toString(), mapOf("product" to product.name, "rx" to rx))
            }
            if (prev != null && prev.discountBps != l.discountBps) {
                audit.log(actor, "LINE_DISCOUNT", "order", orderId.toString(), mapOf("product" to priced.label, "bps" to l.discountBps, "approvedBy" to approver?.name))
            }
        }
        if (voids.isNotEmpty()) ticketFor(actor.merchantId, orderId, voids.map { Triple(it.first.id, -it.second, it.third) })

        val newTable = tableId != existing?.tableId
        jdbc.sql(
            """UPDATE pos_order SET service = ?, table_id = ?, guests = ?, note = ?, discount_bps = ?, customer_name = COALESCE(?, customer_name),
               version = version + 1, updated_at = now() WHERE id = ?""",
        ).args(input.service, tableId, input.guests ?: existing?.guests, input.note?.take(300), input.discountBps, input.customerName?.take(120), orderId).update()
        if (existing != null && existing.discountBps != input.discountBps) {
            audit.log(actor, "ORDER_DISCOUNT", "order", orderId.toString(), mapOf("bps" to input.discountBps, "approvedBy" to approver?.name))
        }
        val o = recompute(actor.merchantId, orderId, settings)
        if (o.total < o.paid) throw Unprocessable("below_paid", "The order total cannot go below what was already paid")
        if (newTable || existing == null) notice(actor.merchantId, "tables", mapOf("orderId" to orderId))
        return o
    }

    /** Sends what the kitchen has not received yet, one ticket per station. */
    @Transactional
    fun sendToKitchen(actor: PosActor, id: UUID): Order {
        val o = lock(actor.merchantId, id) ?: throw NotFound("Order")
        if (o.status !in setOf("DRAFT", "OPEN", "PAID")) throw Conflict("order_closed", "This order is ${o.status.lowercase()}")
        val pending = o.lines.filter { !it.voided && it.qty > it.sentQty && it.station != "NONE" }
        if (pending.isNotEmpty()) {
            ticketFor(actor.merchantId, id, pending.map { Triple(it.id, it.qty - it.sentQty, it.station) })
            audit.log(actor, "SENT_TO_KITCHEN", "order", id.toString(), mapOf("items" to pending.sumOf { it.qty - it.sentQty }))
        }
        // Items with no screen (e.g. bottled water) count as sent.
        jdbc.sql("UPDATE pos_order_line SET sent_qty = qty WHERE order_id = ? AND NOT voided").param(id).update()
        if (o.status == "DRAFT") jdbc.sql("UPDATE pos_order SET status = 'OPEN', version = version + 1 WHERE id = ?").param(id).update()
        return get(actor.merchantId, id)
    }

    /** Moves the order to another table (guests changed tables). */
    @Transactional
    fun transfer(actor: PosActor, id: UUID, tableId: UUID): Order {
        val o = lock(actor.merchantId, id) ?: throw NotFound("Order")
        if (o.status !in setOf("DRAFT", "OPEN")) throw Conflict("order_closed", "This order is ${o.status.lowercase()}")
        checkTable(actor.merchantId, tableId)
        jdbc.sql("UPDATE pos_order SET table_id = ?, service = 'DINE_IN', version = version + 1 WHERE id = ?").args(tableId, id).update()
        audit.log(actor, "ORDER_MOVED", "order", id.toString(), mapOf("from" to o.tableName, "to" to tableId.toString()))
        notice(actor.merchantId, "tables", mapOf("orderId" to id))
        return get(actor.merchantId, id)
    }

    /**
     * Split bill by items: moves the chosen quantities to a new order on the same table, which is paid on its own.
     * (Equal split is done by taking several partial payments on one order.)
     */
    @Transactional
    fun split(actor: PosActor, id: UUID, b: SplitBody): Order {
        val o = lock(actor.merchantId, id) ?: throw NotFound("Order")
        if (o.status !in setOf("DRAFT", "OPEN")) throw Conflict("order_closed", "This order is ${o.status.lowercase()}")
        if (o.paid > 0) throw Conflict("order_partly_paid", "Split before taking any payment")
        if (find(null, b.newOrderId) != null) throw Conflict("order_exists", "That order id is already used")
        val moves = b.lines.map { UUID.fromString(it["lineId"].toString()) to (it["qty"] as Number).toInt() }
        val byId = o.lines.filter { !it.voided }.associateBy { it.id }
        if (moves.isEmpty()) throw BadRequest("nothing_to_split", "Choose the items to move")
        for ((lineId, qty) in moves) {
            val l = byId[lineId] ?: throw NotFound("Line")
            if (qty !in 1..l.qty) throw BadRequest("invalid_qty", "Cannot move $qty of ${l.name}")
        }
        val settings = catalog.settings(actor.merchantId)
        val number = nextCounter(actor.merchantId, "ORDER").let { ((it - 1) % 999 + 1).toInt() }
        jdbc.sql(
            """INSERT INTO pos_order (id, merchant_id, number, channel, service, status, table_id, guests, staff_id, split_from, session_id)
               VALUES (?, ?, ?, 'POS', ?, ?, ?, NULL, ?, ?, ?)""",
        ).args(b.newOrderId, actor.merchantId, number, o.service, o.status, o.tableId, actor.staff.id, id, o.sessionId).update()
        for ((lineId, qty) in moves) {
            val l = byId.getValue(lineId)
            val sentMoved = minOf(qty, l.sentQty)
            if (qty == l.qty) {
                jdbc.sql("UPDATE pos_order_line SET order_id = ? WHERE id = ?").args(b.newOrderId, lineId).update()
            } else {
                jdbc.sql("UPDATE pos_order_line SET qty = qty - ?, sent_qty = sent_qty - ?, total = ? WHERE id = ?")
                    .args(qty, sentMoved, Pricing.lineTotal(l.unitPrice, l.qty - qty, l.discountBps, l.unit), lineId).update()
                jdbc.sql(
                    """INSERT INTO pos_order_line (id, order_id, product_id, name, qty, unit_price, options, note, discount_bps, total, sent_qty, station, sort,
                           unit, stock_key, stock_units, rx_ref)
                       SELECT ?, ?, product_id, name, ?, unit_price, options, note, discount_bps, ?, ?, station, sort, unit, stock_key, stock_units, rx_ref
                       FROM pos_order_line WHERE id = ?""",
                ).args(UUID.randomUUID(), b.newOrderId, qty, Pricing.lineTotal(l.unitPrice, qty, l.discountBps, l.unit), sentMoved, lineId).update()
            }
        }
        recompute(actor.merchantId, id, settings)
        recompute(actor.merchantId, b.newOrderId, settings)
        audit.log(actor, "ORDER_SPLIT", "order", id.toString(), mapOf("newOrder" to b.newOrderId.toString(), "items" to moves.sumOf { it.second }))
        return get(actor.merchantId, b.newOrderId)
    }

    /** Cancels an unpaid order. If the kitchen already has items, a manager approves (void). */
    @Transactional
    fun cancel(actor: PosActor, id: UUID, b: ReasonBody): Order {
        val o = lock(actor.merchantId, id) ?: throw NotFound("Order")
        if (o.status !in setOf("DRAFT", "OPEN")) throw Conflict("order_closed", "This order is ${o.status.lowercase()}")
        if (o.paid > 0) throw Conflict("order_partly_paid", "Refund the payments before cancelling")
        val sent = o.lines.filter { !it.voided && it.sentQty > 0 }
        val approver = if (sent.isNotEmpty()) access.approve(actor, StaffRole.MANAGER, b.approval, "cancelling an order the kitchen has") else null
        if (sent.isNotEmpty()) ticketFor(actor.merchantId, id, sent.map { Triple(it.id, -it.sentQty, it.station) })
        jdbc.sql("UPDATE pos_order SET status = 'CANCELLED', version = version + 1, updated_at = now() WHERE id = ?").param(id).update()
        jdbc.sql("UPDATE payment_intent SET status = 'CANCELLED' WHERE order_id = ? AND status = 'CREATED'").param(id).update()
        audit.log(actor, "ORDER_CANCELLED", "order", id.toString(), mapOf("reason" to (b.reason ?: ""), "total" to o.total, "approvedBy" to approver?.name))
        notice(actor.merchantId, "tables", mapOf("orderId" to id))
        return get(actor.merchantId, id)
    }

    // ------------------------------------------------------------------ payments

    /** Records cash taken for the order into the cashier's open drawer. Retrying with the same id records it once. */
    @Transactional
    fun payCash(actor: PosActor, id: UUID, b: CashPaymentBody): Order {
        val o = lock(actor.merchantId, id) ?: throw NotFound("Order")
        val existing = jdbc.sql("SELECT order_id FROM pos_payment WHERE id = ?").param(b.id).query(UUID::class.java).optional().orElse(null)
        if (existing != null) { if (existing != id) throw Conflict("payment_exists", "That payment id is used"); return get(actor.merchantId, id) }
        if (o.status !in setOf("DRAFT", "OPEN")) throw Conflict("order_closed", "This order is ${o.status.lowercase()}")
        if (o.lines.none { !it.voided }) throw BadRequest("order_empty", "Add items first")
        val session = sessions.requireOpen(actor)
        val due = o.total - o.paid
        if (b.amount <= 0 || b.amount > due) throw BadRequest("invalid_amount", "Take between EGP 0.01 and the amount due")
        val tendered = b.tendered ?: b.amount
        if (tendered < b.amount) throw BadRequest("tendered_too_low", "The cash handed over is less than the amount")
        jdbc.sql(
            """INSERT INTO pos_payment (id, order_id, merchant_id, method, amount, tendered, change_due, session_id, staff_id)
               VALUES (?, ?, ?, 'CASH', ?, ?, ?, ?, ?)""",
        ).args(b.id, id, actor.merchantId, b.amount, tendered, tendered - b.amount, session.id, actor.staff.id).update()
        jdbc.sql("UPDATE pos_order SET paid = paid + ?, session_id = COALESCE(session_id, ?), version = version + 1 WHERE id = ?")
            .args(b.amount, session.id, id).update()
        audit.log(actor, "PAYMENT_CASH", "order", id.toString(), mapOf("amount" to b.amount, "tendered" to tendered, "session" to session.number))
        finalizeIfPaid(actor.merchantId, id, session.id, actor)
        return get(actor.merchantId, id)
    }

    /** Pays with store credit (from an earlier refund): the exchange half of a return. Retrying with the same id pays once. */
    @Transactional
    fun payCredit(actor: PosActor, id: UUID, b: CreditPaymentBody): Order {
        val o = lock(actor.merchantId, id) ?: throw NotFound("Order")
        val existing = jdbc.sql("SELECT order_id FROM pos_payment WHERE id = ?").param(b.id).query(UUID::class.java).optional().orElse(null)
        if (existing != null) { if (existing != id) throw Conflict("payment_exists", "That payment id is used"); return get(actor.merchantId, id) }
        if (o.status !in setOf("DRAFT", "OPEN")) throw Conflict("order_closed", "This order is ${o.status.lowercase()}")
        if (o.lines.none { !it.voided }) throw BadRequest("order_empty", "Add items first")
        val session = sessions.requireOpen(actor)
        val credit = jdbc.sql("SELECT id, balance FROM pos_credit WHERE merchant_id = ? AND code = ? FOR UPDATE")
            .args(actor.merchantId, b.code.trim().uppercase()).query { rs, _ -> rs.getObject(1, UUID::class.java) to rs.getLong(2) }
            .optional().orElseThrow { NotFound("Store credit") }
        val due = o.total - o.paid
        val amount = b.amount ?: minOf(due, credit.second)
        if (credit.second == 0L) throw Unprocessable("credit_used", "This store credit is used up")
        if (amount <= 0 || amount > due || amount > credit.second) throw BadRequest("invalid_amount", "Use up to the credit balance and the amount due")
        jdbc.sql("UPDATE pos_credit SET balance = balance - ? WHERE id = ?").args(amount, credit.first).update()
        jdbc.sql(
            """INSERT INTO pos_payment (id, order_id, merchant_id, method, amount, session_id, staff_id, credit_id)
               VALUES (?, ?, ?, 'CREDIT', ?, ?, ?, ?)""",
        ).args(b.id, id, actor.merchantId, amount, session.id, actor.staff.id, credit.first).update()
        jdbc.sql("UPDATE pos_order SET paid = paid + ?, session_id = COALESCE(session_id, ?), version = version + 1 WHERE id = ?")
            .args(amount, session.id, id).update()
        audit.log(actor, "PAYMENT_CREDIT", "order", id.toString(), mapOf("amount" to amount, "credit" to b.code.trim().uppercase()))
        finalizeIfPaid(actor.merchantId, id, session.id, actor)
        return get(actor.merchantId, id)
    }

    fun credit(merchantId: UUID, code: String): Map<String, Any?> =
        jdbc.sql("SELECT code, amount, balance, created_at FROM pos_credit WHERE merchant_id = ? AND code = ?").args(merchantId, code.trim().uppercase())
            .query { rs, _ -> mapOf("code" to rs.getString(1), "amount" to rs.getLong(2), "balance" to rs.getLong(3), "createdAt" to rs.getTimestamp(4).toInstant()) }
            .optional().orElseThrow { NotFound("Store credit") }

    private fun newCreditCode(): String {
        val alphabet = "ABCDEFGHJKMNPQRSTUVWXYZ23456789"
        val r = java.security.SecureRandom()
        return "CR-" + (1..8).map { alphabet[r.nextInt(alphabet.length)] }.joinToString("")
    }

    /**
     * Asks the customer to pay [QrBody.amount] (default: all that is due) with the SWNTQ app: returns a QR for the
     * customer to scan. The payment lands through [onIntentPaid], in the same transaction as the money movement.
     */
    @Transactional
    fun requestQr(actor: PosActor, id: UUID, b: QrBody): Map<String, Any?> {
        val o = lock(actor.merchantId, id) ?: throw NotFound("Order")
        if (o.status !in setOf("DRAFT", "OPEN")) throw Conflict("order_closed", "This order is ${o.status.lowercase()}")
        if (o.lines.none { !it.voided }) throw BadRequest("order_empty", "Add items first")
        val session = sessions.requireOpen(actor)
        val due = o.total - o.paid
        val amount = b.amount ?: due
        if (amount <= 0 || amount > due) throw BadRequest("invalid_amount", "Ask for between EGP 0.01 and the amount due")
        // One open QR per order: a new one replaces the old.
        jdbc.sql("UPDATE payment_intent SET status = 'CANCELLED' WHERE order_id = ? AND status = 'CREATED'").param(id).update()
        val intentId = UUID.randomUUID()
        val expires = clock.instant().plusSeconds(300)
        jdbc.sql(
            """INSERT INTO payment_intent (id, merchant_id, amount, note, status, created_by, expires_at, order_id, session_id, staff_id)
               VALUES (?, ?, ?, ?, 'CREATED', ?, ?, ?, ?, ?)""",
        ).args(intentId, actor.merchantId, amount, "Order #${o.number}" + (o.tableName?.let { " · Table $it" } ?: ""), actor.merchant.ownerId,
            Timestamp.from(expires), id, session.id, actor.staff.id).update()
        return mapOf("intentId" to intentId, "qr" to QrCodes.forIntent(intentId), "amount" to amount, "expiresAt" to expires, "orderId" to id)
    }

    override fun onIntentPaid(intentId: UUID, paymentId: UUID, amount: Long, payerId: UUID, payerName: String?) {
        val row = jdbc.sql("SELECT order_id, session_id, staff_id, merchant_id FROM payment_intent WHERE id = ?").param(intentId)
            .query { rs, _ -> listOf(rs.getObject(1, UUID::class.java), rs.getObject(2, UUID::class.java), rs.getObject(3, UUID::class.java), rs.getObject(4, UUID::class.java)) }
            .single()
        val orderId = row[0] ?: return
        val merchantId = row[3]!!
        val o = lock(merchantId, orderId)!!
        val isOnline = o.channel == "ONLINE"
        if (isOnline && o.status != "PLACED" || !isOnline && o.status !in setOf("DRAFT", "OPEN")) {
            throw Conflict("order_closed", "This order is ${o.status.lowercase()} and cannot be paid")
        }
        if (amount > o.total - o.paid) throw Conflict("order_overpaid", "This order is already paid")
        jdbc.sql(
            """INSERT INTO pos_payment (id, order_id, merchant_id, method, amount, session_id, staff_id, intent_id, payment_id)
               VALUES (?, ?, ?, 'SWNTQ', ?, ?, ?, ?, ?)""",
        ).args(UUID.randomUUID(), orderId, merchantId, amount, row[1], row[2], intentId, paymentId).update()
        jdbc.sql("UPDATE pos_order SET paid = paid + ?, customer_id = COALESCE(customer_id, ?), session_id = COALESCE(session_id, ?), version = version + 1 WHERE id = ?")
            .args(amount, payerId, row[1], orderId).update()
        audit.log(null, "PAYMENT_SWNTQ", "order", orderId.toString(), mapOf("amount" to amount, "payment" to paymentId.toString(), "payer" to payerName), merchantId)
        if (isOnline) {
            val minutes = catalog.settings(merchantId).acceptMinutes
            jdbc.sql("UPDATE pos_order SET status = 'SUBMITTED', accept_by = ?, updated_at = now() WHERE id = ?")
                .args(Timestamp.from(clock.instant().plusSeconds(minutes * 60L)), orderId).update()
            notice(merchantId, "order_submitted", mapOf("orderId" to orderId, "number" to o.number, "total" to o.total))
        } else {
            finalizeIfPaid(merchantId, orderId, row[1], null)
        }
    }

    /** Fully paid: gapless receipt number (SYS-03), business date, stock, and whatever the kitchen has not got yet. */
    private fun finalizeIfPaid(merchantId: UUID, id: UUID, sessionId: UUID?, actor: PosActor?) {
        val o = get(merchantId, id)
        if (o.paid < o.total || o.status !in setOf("DRAFT", "OPEN")) return
        val settings = catalog.settings(merchantId)
        val receipt = nextCounter(merchantId, "RECEIPT")
        val now = clock.instant()
        val businessDate = sessionId?.let { sessions.businessDate(it) } ?: settings.businessDate(now)
        val pending = o.lines.filter { !it.voided && it.qty > it.sentQty && it.station != "NONE" }
        if (pending.isNotEmpty()) ticketFor(merchantId, id, pending.map { Triple(it.id, it.qty - it.sentQty, it.station) })
        jdbc.sql("UPDATE pos_order_line SET sent_qty = qty WHERE order_id = ? AND NOT voided").param(id).update()
        jdbc.sql("UPDATE pos_order SET status = 'PAID', receipt_no = ?, business_date = ?, paid_at = ?, version = version + 1 WHERE id = ?")
            .args(receipt, Date.valueOf(businessDate), Timestamp.from(now), id).update()
        stock.consume(merchantId, id, actor?.staff?.id)
        com.swntq.integrations.EtaReceiptService.queue(jdbc, merchantId, id, "SALE", receipt.toString())
        audit.log(actor, "ORDER_PAID", "order", id.toString(), mapOf("receipt" to receipt, "total" to o.total), merchantId)
        notice(merchantId, "tables", mapOf("orderId" to id))
    }

    // ------------------------------------------------------------------ refunds

    /**
     * PAY-08: refunds part or all of a paid order, by items or by amount. Cash comes out of the cashier's drawer;
     * SWNTQ goes back to the customer's wallet. Always needs a manager. Issues a credit note number.
     */
    @Transactional
    fun refund(actor: PosActor, id: UUID, b: RefundBody): Order {
        val o = lock(actor.merchantId, id) ?: throw NotFound("Order")
        val dup = jdbc.sql("SELECT order_id FROM pos_refund WHERE id = ?").param(b.id).query(UUID::class.java).optional().orElse(null)
        if (dup != null) { if (dup != id) throw Conflict("refund_exists", "That refund id is used"); return get(actor.merchantId, id) }
        if (o.status != "PAID") throw Conflict("order_not_paid", "Only paid orders can be refunded")
        if (b.reason.isBlank()) throw BadRequest("reason_required", "Enter the reason for the refund")
        if (b.method !in setOf("CASH", "SWNTQ", "CREDIT")) throw BadRequest("invalid_method", "Refund by CASH, SWNTQ or CREDIT")
        val approver = access.approve(actor, StaffRole.MANAGER, b.approval, "a refund")
        val byId = o.lines.associateBy { it.id }
        // Value of the chosen items, with the order's discount, service and tax applied in proportion.
        var amount = 0L
        val lineData = b.lines.map { rl ->
            val l = byId[rl.lineId] ?: throw NotFound("Line")
            if (l.voided || rl.qty < 1 || rl.qty > l.qty - l.refundedQty) throw BadRequest("invalid_qty", "Cannot refund ${rl.qty} of ${l.name}")
            val value = if (o.subtotal == 0L) 0 else Math.floorDiv(Pricing.lineTotal(l.unitPrice, rl.qty, l.discountBps, l.unit) * o.total + o.subtotal / 2, o.subtotal)
            amount += value
            mapOf("lineId" to l.id.toString(), "name" to l.name, "qty" to rl.qty, "amount" to value)
        }
        if (b.lines.isEmpty()) amount = b.amount ?: throw BadRequest("nothing_to_refund", "Choose items or an amount")
        val left = o.paid - o.refunded
        amount = minOf(amount, left)
        if (amount <= 0) throw Unprocessable("refund_too_large", "Nothing left to refund on this order")

        var sessionId: UUID? = null
        var creditId: UUID? = null
        if (b.method == "CREDIT") {
            // Store credit for an exchange: a code the customer spends on the next sale. Nothing leaves the drawer.
            creditId = UUID.randomUUID()
            jdbc.sql("INSERT INTO pos_credit (id, merchant_id, code, amount, balance, order_id) VALUES (?, ?, ?, ?, ?, ?)")
                .args(creditId, actor.merchantId, newCreditCode(), amount, amount, id).update()
        } else if (b.method == "CASH") {
            val s = sessions.requireOpen(actor)
            sessionId = s.id
            if (sessions.expectedCash(s.id) < amount) throw Unprocessable("drawer_short", "There is not enough cash in the drawer")
        } else {
            // Back to the wallet, spread over the order's SWNTQ payments.
            var remaining = amount
            val swntqPaid = jdbc.sql("SELECT payment_id FROM pos_payment WHERE order_id = ? AND method = 'SWNTQ' ORDER BY created_at")
                .param(id).query(UUID::class.java).list().filterNotNull()
            val available = swntqPaid.sumOf { refunds.refundable(it) }
            if (available < amount) throw Unprocessable("refund_method", "Only EGP ${available / 100.0} was paid with SWNTQ; refund the rest in cash")
            for ((i, p) in swntqPaid.withIndex()) {
                if (remaining == 0L) break
                val part = minOf(remaining, refunds.refundable(p))
                if (part > 0) refunds.refund(p, part, "${b.id}:$i", "Refund order #${o.number}: ${b.reason}")
                remaining -= part
            }
        }
        val note = nextCounter(actor.merchantId, "CREDIT_NOTE")
        jdbc.sql(
            """INSERT INTO pos_refund (id, order_id, merchant_id, credit_note_no, method, amount, lines, reason, session_id, staff_id, approved_by, credit_id)
               VALUES (?, ?, ?, ?, ?, ?, CAST(? AS jsonb), ?, ?, ?, ?, ?)""",
        ).args(b.id, id, actor.merchantId, note, b.method, amount, json.writeValueAsString(lineData), b.reason.take(200), sessionId,
            actor.staff.id, approver.id, creditId).update()
        for (rl in b.lines) jdbc.sql("UPDATE pos_order_line SET refunded_qty = refunded_qty + ? WHERE id = ?").args(rl.qty, rl.lineId).update()
        jdbc.sql("UPDATE pos_order SET refunded = refunded + ?, version = version + 1 WHERE id = ?").args(amount, id).update()
        com.swntq.integrations.EtaReceiptService.queue(jdbc, actor.merchantId, id, "RETURN", "R$note", refundId = b.id)
        // Refunded stock goes back on the shelf.
        for (rl in b.lines) stock.restore(actor.merchantId, rl.lineId, rl.qty, actor.staff.id)
        audit.log(actor, "REFUND", "order", id.toString(), mapOf("amount" to amount, "method" to b.method, "creditNote" to note,
            "reason" to b.reason, "approvedBy" to approver.name))
        return get(actor.merchantId, id)
    }

    // ------------------------------------------------------------------ online orders (customer app)

    /** OL-08: the order id comes from the customer's device, so a double tap or a retry places one order. */
    @Transactional
    fun placeOnline(customerId: UUID, customerName: String?, merchantId: UUID, id: UUID, input: OrderInput, tableId: UUID?): Order {
        find(null, id)?.let { if (it.merchantName != null && customerOwns(id, customerId)) return it else throw Conflict("order_exists", "That order id is used") }
        val settings = catalog.settings(merchantId)
        val now = clock.instant()
        if (!settings.onlineOrdering) throw Unprocessable("ordering_off", "This shop does not take orders in the app")
        if (!settings.isOpen(now)) throw Unprocessable("shop_closed", "This shop is closed now")
        if (input.lines.isEmpty()) throw BadRequest("order_empty", "Add items first")
        if (input.lines.size > 50) throw BadRequest("order_too_big", "At most 50 lines")
        val service = if (tableId != null) "DINE_IN" else "TAKEAWAY"
        val number = nextCounter(merchantId, "ORDER").let { ((it - 1) % 999 + 1).toInt() }
        jdbc.sql(
            """INSERT INTO pos_order (id, merchant_id, number, channel, service, status, table_id, customer_id, customer_name, note)
               VALUES (?, ?, ?, 'ONLINE', ?, 'PLACED', ?, ?, ?, ?)""",
        ).args(id, merchantId, number, service, tableId, customerId, customerName?.take(120), input.note?.take(300)).update()
        input.lines.forEachIndexed { index, l ->
            val product = catalog.product(merchantId, l.productId)?.takeIf { it.online && !it.archived } ?: throw NotFound("Product")
            if (!product.available) throw Unprocessable("product_unavailable", "${product.name} is sold out")
            if (product.needsPrescription) throw Unprocessable("prescription_required", "${product.name} needs a prescription: buy it at the pharmacy")
            if (product.kind == "SERVICE" && settings.useAppointments) throw Unprocessable("book_instead", "Book ${product.name} instead")
            checkQty(product, l.qty, online = true)
            val priced = price(product, l.options)
            stock.check(product, priced.stockKey, l.qty * priced.stockUnits, id)
            jdbc.sql(
                """INSERT INTO pos_order_line (id, order_id, product_id, name, qty, unit_price, options, note, total, station, sort, unit, stock_key, stock_units)
                   VALUES (?, ?, ?, ?, ?, ?, CAST(? AS jsonb), ?, ?, ?, ?, ?, ?, ?)""",
            ).args(UUID.randomUUID(), id, product.id, priced.label, l.qty, priced.unitPrice, json.writeValueAsString(priced.snapshot), l.note?.take(200),
                Pricing.lineTotal(priced.unitPrice, l.qty, 0, product.unit), product.station, index, product.unit, priced.stockKey, priced.stockUnits).update()
        }
        val o = recompute(merchantId, id, settings)
        val intentId = UUID.randomUUID()
        val merchant = merchants.find(merchantId)!!
        jdbc.sql(
            """INSERT INTO payment_intent (id, merchant_id, amount, note, status, created_by, expires_at, order_id)
               VALUES (?, ?, ?, ?, 'CREATED', ?, ?, ?)""",
        ).args(intentId, merchantId, o.total, "Order #${o.number}", merchant.ownerId, Timestamp.from(now.plusSeconds(900)), id).update()
        jdbc.sql("UPDATE pos_order SET intent_id = ? WHERE id = ?").args(intentId, id).update()
        audit.log(null, "ONLINE_ORDER_PLACED", "order", id.toString(), mapOf("number" to number, "total" to o.total), merchantId)
        return get(merchantId, id)
    }

    fun customerOrders(customerId: UUID, limit: Int): List<Order> =
        jdbc.sql("SELECT id FROM pos_order WHERE customer_id = ? AND channel = 'ONLINE' ORDER BY created_at DESC LIMIT ?")
            .args(customerId, limit.coerceIn(1, 100)).query(UUID::class.java).list().mapNotNull { find(null, it!!) }

    fun customerOrder(customerId: UUID, id: UUID): Order =
        find(null, id)?.takeIf { customerOwns(id, customerId) } ?: throw NotFound("Order")

    /** OL-09: the row lock decides between the customer cancelling and the merchant accepting at the same moment. */
    @Transactional
    fun cancelByCustomer(customerId: UUID, id: UUID): Order {
        if (!customerOwns(id, customerId)) throw NotFound("Order")
        val merchantId = jdbc.sql("SELECT merchant_id FROM pos_order WHERE id = ?").param(id).query(UUID::class.java).single()!!
        val o = lock(merchantId, id)!!
        when (o.status) {
            "PLACED" -> {
                jdbc.sql("UPDATE pos_order SET status = 'CANCELLED', updated_at = now() WHERE id = ?").param(id).update()
                jdbc.sql("UPDATE payment_intent SET status = 'CANCELLED' WHERE order_id = ? AND status = 'CREATED'").param(id).update()
            }
            "SUBMITTED" -> closeWithRefund(merchantId, o, "CANCELLED", "Cancelled by the customer")
            else -> throw Conflict("order_in_progress", "The shop has already accepted this order")
        }
        audit.log(null, "ONLINE_ORDER_CANCELLED", "order", id.toString(), mapOf("by" to "customer"), merchantId)
        notice(merchantId, "order_cancelled", mapOf("orderId" to id, "number" to o.number))
        return customerOrder(customerId, id)
    }

    /** The merchant accepts a paid online order: it is sent to the kitchen and the receipt is issued. */
    @Transactional
    fun accept(actor: PosActor, id: UUID): Order {
        val o = lock(actor.merchantId, id) ?: throw NotFound("Order")
        if (o.status != "SUBMITTED") throw Conflict("order_not_waiting", "This order is ${o.status.lowercase()}")
        jdbc.sql("UPDATE pos_order SET status = 'OPEN', staff_id = ?, accept_by = NULL WHERE id = ?").args(actor.staff.id, id).update()
        audit.log(actor, "ONLINE_ORDER_ACCEPTED", "order", id.toString(), mapOf("number" to o.number))
        finalizeIfPaid(actor.merchantId, id, null, actor)
        return get(actor.merchantId, id)
    }

    @Transactional
    fun reject(actor: PosActor, id: UUID, reason: String?): Order {
        val o = lock(actor.merchantId, id) ?: throw NotFound("Order")
        if (o.status != "SUBMITTED") throw Conflict("order_not_waiting", "This order is ${o.status.lowercase()}")
        closeWithRefund(actor.merchantId, o, "REJECTED", reason?.takeIf { it.isNotBlank() } ?: "Rejected by the shop")
        audit.log(actor, "ONLINE_ORDER_REJECTED", "order", id.toString(), mapOf("number" to o.number, "reason" to reason))
        return get(actor.merchantId, id)
    }

    /** OL-02: orders the shop did not accept in time are cancelled and refunded; unpaid ones lapse. Runs every 30 s. */
    @Scheduled(fixedDelayString = "\${swntq.pos.expiry-interval-ms:30000}", initialDelayString = "\${swntq.pos.expiry-initial-delay-ms:30000}")
    fun expireOnlineOrders() {
        val now = Timestamp.from(clock.instant())
        val late = jdbc.sql("SELECT id, merchant_id FROM pos_order WHERE status = 'SUBMITTED' AND accept_by < ? LIMIT 100").param(now)
            .query { rs, _ -> rs.getObject(1, UUID::class.java) to rs.getObject(2, UUID::class.java) }.list()
        for ((id, merchantId) in late) {
            tx.executeWithoutResult {
                val o = lock(merchantId, id)!!
                if (o.status == "SUBMITTED" && o.acceptBy?.isBefore(clock.instant()) == true) {
                    closeWithRefund(merchantId, o, "EXPIRED", "The shop did not accept in time")
                    audit.log(null, "ONLINE_ORDER_EXPIRED", "order", id.toString(), mapOf("number" to o.number), merchantId)
                }
            }
        }
        jdbc.sql(
            """UPDATE pos_order SET status = 'CANCELLED', updated_at = now()
               WHERE status = 'PLACED' AND created_at < ? AND NOT EXISTS (SELECT 1 FROM payment_intent i WHERE i.order_id = pos_order.id AND i.status = 'PAID')""",
        ).param(Timestamp.from(clock.instant().minusSeconds(900))).update()
    }

    private fun closeWithRefund(merchantId: UUID, o: Order, status: String, reason: String) {
        jdbc.sql("UPDATE pos_order SET status = ?, accept_by = NULL, updated_at = now(), version = version + 1 WHERE id = ?").args(status, o.id).update()
        val paid = jdbc.sql("SELECT payment_id, amount FROM pos_payment WHERE order_id = ? AND method = 'SWNTQ'").param(o.id)
            .query { rs, _ -> rs.getObject(1, UUID::class.java) to rs.getLong(2) }.list()
        var total = 0L
        for ((paymentId, amount) in paid) { refunds.refund(paymentId, amount, "order:${o.id}:$paymentId", reason); total += amount }
        if (total > 0) {
            val note = nextCounter(merchantId, "CREDIT_NOTE")
            jdbc.sql(
                """INSERT INTO pos_refund (id, order_id, merchant_id, credit_note_no, method, amount, reason) VALUES (?, ?, ?, ?, 'SWNTQ', ?, ?)""",
            ).args(UUID.randomUUID(), o.id, merchantId, note, total, reason).update()
            jdbc.sql("UPDATE pos_order SET refunded = refunded + ? WHERE id = ?").args(total, o.id).update()
        }
    }

    private fun customerOwns(id: UUID, customerId: UUID) =
        jdbc.sql("SELECT COUNT(*) FROM pos_order WHERE id = ? AND customer_id = ?").args(id, customerId).query(Int::class.java).single()!! > 0

    // ------------------------------------------------------------------ kitchen

    fun kitchen(merchantId: UUID, station: String?): List<KitchenTicketView> {
        val tickets = jdbc.sql(
            """SELECT k.id, k.order_id, o.number, k.seq, k.station, k.status, t.name, o.service, o.channel,
                      COALESCE(o.customer_name, u.full_name), o.note, k.created_at
               FROM pos_kitchen_ticket k JOIN pos_order o ON o.id = k.order_id LEFT JOIN pos_table t ON t.id = o.table_id
               LEFT JOIN app_user u ON u.id = o.customer_id
               WHERE k.merchant_id = ? AND (k.status IN ('NEW', 'PREPARING', 'READY') OR (k.status = 'DONE' AND k.updated_at > now() - interval '15 minutes'))
               AND (CAST(? AS VARCHAR) IS NULL OR k.station = ?) ORDER BY k.created_at""",
        ).args(merchantId, station, station).query { rs, _ ->
            KitchenTicketView(
                rs.getObject(1, UUID::class.java), rs.getObject(2, UUID::class.java), rs.getInt(3), rs.getInt(4), rs.getString(5),
                rs.getString(6), rs.getString(7), rs.getString(8), rs.getString(9), rs.getString(10), rs.getString(11),
                rs.getTimestamp(12).toInstant(), emptyList(),
            )
        }.list()
        if (tickets.isEmpty()) return tickets
        val lines = jdbc.sql(
            """SELECT tl.ticket_id, l.name, tl.qty, l.options::text, l.note FROM pos_ticket_line tl JOIN pos_order_line l ON l.id = tl.line_id
               WHERE tl.ticket_id = ANY(?) ORDER BY l.sort""",
        ).param(tickets.map { it.id }.toTypedArray()).query { rs, _ ->
            rs.getObject(1, UUID::class.java) to mapOf(
                "name" to rs.getString(2), "qty" to rs.getInt(3), "options" to json.readValue(rs.getString(4), List::class.java), "note" to rs.getString(5),
            )
        }.list().groupBy({ it.first }, { it.second })
        return tickets.map { it.copy(lines = lines[it.id] ?: emptyList()) }
    }

    @Transactional
    fun setTicketStatus(actor: PosActor, ticketId: UUID, status: String): KitchenTicketView? {
        if (status !in setOf("NEW", "PREPARING", "READY", "DONE")) throw BadRequest("invalid_status", "Status is NEW, PREPARING, READY or DONE")
        val orderId = jdbc.sql("UPDATE pos_kitchen_ticket SET status = ?, updated_at = now() WHERE id = ? AND merchant_id = ? RETURNING order_id")
            .args(status, ticketId, actor.merchantId).query(UUID::class.java).optional().orElseThrow { NotFound("Ticket") }
        val summary = jdbc.sql(
            """SELECT CASE WHEN bool_or(status = 'NEW') THEN 'NEW' WHEN bool_or(status = 'PREPARING') THEN 'PREPARING'
                           WHEN bool_or(status = 'READY') THEN 'READY' ELSE 'DONE' END
               FROM pos_kitchen_ticket WHERE order_id = ? AND status <> 'VOID'""",
        ).param(orderId).query(String::class.java).single()
        jdbc.sql("UPDATE pos_order SET kitchen_status = ? WHERE id = ?").args(summary, orderId).update()
        notice(actor.merchantId, "kitchen", mapOf("orderId" to orderId, "ticketId" to ticketId, "status" to status))
        return kitchen(actor.merchantId, null).firstOrNull { it.id == ticketId }
    }

    // ------------------------------------------------------------------ helpers

    private fun lock(merchantId: UUID, id: UUID): Order? {
        val ok = jdbc.sql("SELECT id FROM pos_order WHERE id = ? AND merchant_id = ? FOR UPDATE").args(id, merchantId)
            .query(UUID::class.java).optional().isPresent
        return if (ok) find(merchantId, id) else {
            if (find(null, id) != null) throw NotFound("Order") // someone else's id
            null
        }
    }

    private fun checkTable(merchantId: UUID, tableId: UUID) {
        val ok = jdbc.sql("SELECT COUNT(*) FROM pos_table WHERE id = ? AND merchant_id = ? AND active").args(tableId, merchantId)
            .query(Int::class.java).single()!! > 0
        if (!ok) throw NotFound("Table")
    }

    private data class Priced(val unitPrice: Long, val snapshot: List<Map<String, Any?>>, val label: String, val stockKey: String, val stockUnits: Int)

    private fun checkQty(p: Product, qty: Int, online: Boolean) {
        if (p.unit == "KG") {
            val max = if (online) 20_000 else 200_000
            if (qty !in 1..max) throw BadRequest("invalid_qty", "Weight must be 1 g to ${max / 1000} kg")
        } else {
            val max = if (online) 99 else 999
            if (qty !in 1..max) throw BadRequest("invalid_qty", "Quantity must be 1 to $max")
        }
    }

    /** Unit price and the snapshot of chosen options, validated against the product's groups (min/max). */
    private fun price(p: Product, chosen: List<ChosenOption>): Priced {
        val groups = p.options.associateBy { it.id }
        chosen.forEach { c ->
            val g = groups[c.group] ?: throw BadRequest("invalid_option", "${p.name} has no option group ${c.group}")
            if (g.options.none { it.id == c.option }) throw BadRequest("invalid_option", "${g.name} has no choice ${c.option}")
        }
        if (chosen.toSet().size != chosen.size) throw BadRequest("invalid_option", "A choice is repeated")
        var unit = p.price
        var units = 1
        val snapshot = mutableListOf<Map<String, Any?>>()
        val variantNames = mutableListOf<String>()
        for (g in p.options) {
            val picks = chosen.filter { it.group == g.id }.map { c -> g.options.first { it.id == c.option } }
            if (picks.size < g.min || picks.size > g.max) {
                throw BadRequest("options_required", if (g.min == 1 && g.max == 1) "Choose a ${g.name.lowercase()} for ${p.name}" else "Choose ${g.min} to ${g.max} of ${g.name} for ${p.name}")
            }
            for (c in picks) {
                unit += c.price
                units *= c.units
                snapshot += mapOf("group" to g.id, "groupName" to g.name, "option" to c.id, "name" to c.name, "price" to c.price, "variant" to (g.min == 1 && g.max == 1))
                if (g.min == 1 && g.max == 1) variantNames += c.name
            }
        }
        val label = if (variantNames.isEmpty()) p.name else "${p.name} (${variantNames.joinToString(", ")})"
        val key = if (p.stockByVariant) Product.variantKey(p.variantGroups, chosen) else ""
        return Priced(unit, snapshot, label.take(160), key, units)
    }

    private fun recompute(merchantId: UUID, id: UUID, s: PosSettings): Order {
        val lines = jdbc.sql("SELECT total FROM pos_order_line WHERE order_id = ? AND NOT voided").param(id).query(Long::class.java).list().filterNotNull()
        val head = jdbc.sql("SELECT discount_bps, service FROM pos_order WHERE id = ?").param(id).query { rs, _ -> rs.getInt(1) to rs.getString(2) }.single()
        val t = Pricing.totals(lines, head.first, head.second == "DINE_IN", s)
        jdbc.sql("UPDATE pos_order SET subtotal = ?, discount = ?, service_charge = ?, tax = ?, total = ?, updated_at = now() WHERE id = ?")
            .args(t.subtotal, t.discount, t.serviceCharge, t.tax, t.total, id).update()
        return get(merchantId, id)
    }

    private fun ticketFor(merchantId: UUID, orderId: UUID, items: List<Triple<UUID, Int, String>>) {
        for ((station, group) in items.filter { it.third != "NONE" && it.second != 0 }.groupBy { it.third }) {
            val seq = jdbc.sql("SELECT COALESCE(MAX(seq), 0) + 1 FROM pos_kitchen_ticket WHERE order_id = ?").param(orderId).query(Int::class.java).single()!!
            val ticketId = UUID.randomUUID()
            jdbc.sql("INSERT INTO pos_kitchen_ticket (id, order_id, merchant_id, seq, station, status) VALUES (?, ?, ?, ?, ?, 'NEW')")
                .args(ticketId, orderId, merchantId, seq, station).update()
            for ((lineId, qty, _) in group) {
                jdbc.sql("INSERT INTO pos_ticket_line (ticket_id, line_id, qty) VALUES (?, ?, ?)").args(ticketId, lineId, qty).update()
                if (qty > 0) jdbc.sql("UPDATE pos_order_line SET sent_qty = sent_qty + ? WHERE id = ?").args(qty, lineId).update()
            }
        }
        jdbc.sql("UPDATE pos_order SET kitchen_status = 'NEW' WHERE id = ?").param(orderId).update()
        notice(merchantId, "kitchen", mapOf("orderId" to orderId))
    }

    fun nextCounter(merchantId: UUID, name: String): Long =
        jdbc.sql(
            """INSERT INTO pos_counter (merchant_id, name, value) VALUES (?, ?, 1)
               ON CONFLICT (merchant_id, name) DO UPDATE SET value = pos_counter.value + 1 RETURNING value""",
        ).args(merchantId, name).query(Long::class.java).single()!!

    private fun notice(merchantId: UUID, name: String, data: Map<String, Any?>) = events.publishEvent(PosNotice(merchantId, name, data))
}
