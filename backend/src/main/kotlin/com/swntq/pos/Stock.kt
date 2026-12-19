package com.swntq.pos

import com.swntq.common.BadRequest
import com.swntq.common.CAIRO
import com.swntq.common.NotFound
import com.swntq.common.Unprocessable
import com.swntq.common.args
import org.springframework.jdbc.core.simple.JdbcClient
import org.springframework.stereotype.Service
import org.springframework.transaction.annotation.Transactional
import tools.jackson.databind.ObjectMapper
import java.sql.Date
import java.time.Clock
import java.time.LocalDate
import java.util.UUID

data class StockBatch(val id: UUID, val batchNo: String, val expiresOn: LocalDate, val qty: Int, val expired: Boolean, val expiringSoon: Boolean)

data class StockItem(
    val productId: UUID, val name: String, val category: String?, val unit: String, val key: String, val variantName: String?,
    val barcode: String?, val qty: Int, val reorderLevel: Int?, val low: Boolean, val batches: List<StockBatch>,
)

data class ReceiveBody(
    val productId: UUID, val key: String = "", val qty: Int, val batchNo: String? = null, val expiresOn: LocalDate? = null,
    val cost: Long? = null, val note: String? = null,
)

/** A stock count or a write-off: [qty] is what is on the shelf now (COUNT) or what is taken off (DAMAGE, EXPIRED). */
data class AdjustBody(val productId: UUID, val key: String = "", val batchId: UUID? = null, val qty: Int, val reason: String = "COUNT", val note: String? = null)

data class StockMove(
    val id: UUID, val productName: String, val key: String, val batchNo: String?, val qty: Int, val reason: String, val note: String?,
    val cost: Long?, val staffName: String?, val at: java.time.Instant, val unit: String = "EACH",
)

/**
 * Stock in units: pieces, or grams for goods sold by weight. A product keeps it in one of three ways:
 * on the product, per variant combination (retail sizes and colours), or in batches with expiry dates (pharmacy),
 * which are sold oldest expiry first and never once expired.
 */
@Service
class StockService(
    private val jdbc: JdbcClient,
    private val json: ObjectMapper,
    private val catalog: CatalogService,
    private val access: PosAccess,
    private val audit: PosAudit,
    private val clock: Clock,
) {
    private fun today(): LocalDate = LocalDate.now(clock.withZone(CAIRO))

    /** Units that can be sold now: for batches, only those not yet expired. Null when the product's stock is not tracked. */
    fun available(p: Product, key: String): Int? {
        if (!p.trackStock) return null
        if (p.stockByVariant) return p.variants.firstOrNull { it.key == key }?.stock ?: 0
        if (p.trackBatches) {
            return jdbc.sql("SELECT COALESCE(SUM(qty), 0) FROM pos_stock_batch WHERE product_id = ? AND expires_on >= ?")
                .args(p.id, Date.valueOf(today())).query(Int::class.java).single()!!
        }
        return p.stockQty ?: 0
    }

    /** INV-03: units of the same product and variant held by other open orders, so the last piece is not sold twice. */
    fun reserved(p: Product, key: String, exceptOrder: UUID): Int =
        jdbc.sql(
            """SELECT COALESCE(SUM(l.qty * l.stock_units), 0) FROM pos_order_line l JOIN pos_order o ON o.id = l.order_id
               WHERE l.product_id = ? AND l.stock_key = ? AND NOT l.voided AND o.id <> ? AND o.status IN ('DRAFT', 'OPEN', 'PLACED', 'SUBMITTED')""",
        ).args(p.id, if (p.stockByVariant) key else "", exceptOrder).query(Int::class.java).single()!!

    fun check(p: Product, key: String, units: Int, orderId: UUID) {
        val have = available(p, key) ?: return
        if (have < reserved(p, key, orderId) + units) {
            val left = maxOf(0, have - reserved(p, key, orderId))
            throw Unprocessable("out_of_stock", if (left == 0) "${p.name} is out of stock" else "Only ${fmt(p, left)} of ${p.name} left")
        }
    }

    /** Takes a paid order's items out of stock. */
    fun consume(merchantId: UUID, orderId: UUID, staffId: UUID?) {
        val lines = jdbc.sql(
            "SELECT id, product_id, qty * stock_units, stock_key FROM pos_order_line WHERE order_id = ? AND NOT voided ORDER BY sort",
        ).param(orderId).query { rs, _ -> Line(rs.getObject(1, UUID::class.java), rs.getObject(2, UUID::class.java), rs.getInt(3), rs.getString(4)) }.list()
        for (l in lines) {
            val p = lockProduct(merchantId, l.productId) ?: continue
            if (!p.trackStock) continue
            when {
                p.stockByVariant -> {
                    setVariantStock(p, l.key) { maxOf(0, it - l.units) }
                    move(merchantId, p.id, l.key, null, -l.units, "SALE", l.id, null, null, staffId)
                }
                p.trackBatches -> {
                    var left = l.units
                    val batches = jdbc.sql(
                        "SELECT id, qty FROM pos_stock_batch WHERE product_id = ? AND qty > 0 AND expires_on >= ? ORDER BY expires_on, received_at FOR UPDATE",
                    ).args(p.id, Date.valueOf(today())).query { rs, _ -> rs.getObject(1, UUID::class.java) to rs.getInt(2) }.list()
                    for ((batchId, qty) in batches) {
                        if (left == 0) break
                        val take = minOf(left, qty)
                        jdbc.sql("UPDATE pos_stock_batch SET qty = qty - ? WHERE id = ?").args(take, batchId).update()
                        move(merchantId, p.id, "", batchId, -take, "SALE", l.id, null, null, staffId)
                        left -= take
                    }
                    if (left > 0) move(merchantId, p.id, "", null, -left, "SALE", l.id, null, "Sold without stock on record", staffId)
                    syncBatchTotal(p.id)
                }
                else -> {
                    jdbc.sql("UPDATE pos_product SET stock_qty = GREATEST(0, COALESCE(stock_qty, 0) - ?) WHERE id = ?").args(l.units, p.id).update()
                    move(merchantId, p.id, "", null, -l.units, "SALE", l.id, null, null, staffId)
                }
            }
        }
    }

    /** Refunded items go back on the shelf; for batches, into the batches they came from. */
    fun restore(merchantId: UUID, lineId: UUID, qty: Int, staffId: UUID?) {
        val l = jdbc.sql("SELECT id, product_id, ? * stock_units, stock_key FROM pos_order_line WHERE id = ?").args(qty, lineId)
            .query { rs, _ -> Line(rs.getObject(1, UUID::class.java), rs.getObject(2, UUID::class.java), rs.getInt(3), rs.getString(4)) }.single()
        val p = lockProduct(merchantId, l.productId) ?: return
        if (!p.trackStock) return
        when {
            p.stockByVariant -> setVariantStock(p, l.key) { it + l.units }
            p.trackBatches -> {
                var left = l.units
                // Taken from these batches (net of earlier refunds), latest expiry first.
                val taken = jdbc.sql(
                    """SELECT m.batch_id, -SUM(m.qty) FROM pos_stock_move m JOIN pos_stock_batch b ON b.id = m.batch_id
                       WHERE m.line_id = ? GROUP BY m.batch_id, b.expires_on HAVING SUM(m.qty) < 0 ORDER BY b.expires_on DESC""",
                ).param(lineId).query { rs, _ -> rs.getObject(1, UUID::class.java) to rs.getInt(2) }.list()
                for ((batchId, q) in taken) {
                    if (left == 0) break
                    val back = minOf(left, q)
                    jdbc.sql("UPDATE pos_stock_batch SET qty = qty + ? WHERE id = ?").args(back, batchId).update()
                    move(merchantId, p.id, "", batchId, back, "REFUND", lineId, null, null, staffId)
                    left -= back
                }
                if (left > 0) move(merchantId, p.id, "", null, left, "REFUND", lineId, null, "No batch on record", staffId)
                syncBatchTotal(p.id)
                return
            }
            else -> jdbc.sql("UPDATE pos_product SET stock_qty = COALESCE(stock_qty, 0) + ? WHERE id = ?").args(l.units, p.id).update()
        }
        move(merchantId, p.id, l.key, null, l.units, "REFUND", lineId, null, null, staffId)
    }

    // ------------------------------------------------------------------ back office

    @Transactional
    fun receive(actor: PosActor, b: ReceiveBody): StockItem {
        access.require(actor, StaffRole.MANAGER)
        val p = lockProduct(actor.merchantId, b.productId) ?: throw NotFound("Product")
        if (!p.trackStock) throw BadRequest("stock_not_tracked", "Turn on stock tracking for ${p.name} first")
        if (b.qty !in 1..10_000_000) throw BadRequest("invalid_qty", "Enter the quantity received")
        if (b.cost != null && b.cost < 0) throw BadRequest("invalid_cost", "Cost cannot be negative")
        var batchId: UUID? = null
        when {
            p.stockByVariant -> {
                if (p.variants.none { it.key == b.key }) throw BadRequest("invalid_variant", "Choose the size or colour received")
                setVariantStock(p, b.key) { it + b.qty }
            }
            p.trackBatches -> {
                val no = b.batchNo?.trim()?.takeIf { it.isNotEmpty() && it.length <= 40 } ?: throw BadRequest("batch_required", "Enter the batch number")
                val exp = b.expiresOn ?: throw BadRequest("expiry_required", "Enter the expiry date")
                if (!exp.isAfter(today())) throw BadRequest("expired", "This batch has already expired")
                batchId = jdbc.sql("SELECT id FROM pos_stock_batch WHERE product_id = ? AND batch_no = ? AND expires_on = ?")
                    .args(p.id, no, Date.valueOf(exp)).query(UUID::class.java).optional().orElse(null)
                if (batchId != null) {
                    jdbc.sql("UPDATE pos_stock_batch SET qty = qty + ? WHERE id = ?").args(b.qty, batchId).update()
                } else {
                    batchId = UUID.randomUUID()
                    jdbc.sql("INSERT INTO pos_stock_batch (id, merchant_id, product_id, batch_no, expires_on, qty) VALUES (?, ?, ?, ?, ?, ?)")
                        .args(batchId, actor.merchantId, p.id, no, Date.valueOf(exp), b.qty).update()
                }
                syncBatchTotal(p.id)
            }
            else -> jdbc.sql("UPDATE pos_product SET stock_qty = COALESCE(stock_qty, 0) + ? WHERE id = ?").args(b.qty, p.id).update()
        }
        move(actor.merchantId, p.id, if (p.stockByVariant) b.key else "", batchId, b.qty, "RECEIVE", null, b.cost, b.note, actor.staff.id)
        audit.log(actor, "STOCK_RECEIVED", "product", p.id.toString(), mapOf("name" to p.name, "qty" to b.qty, "variant" to b.key.ifEmpty { null },
            "batch" to b.batchNo, "cost" to b.cost))
        return items(actor.merchantId, p.id).first { it.key == (if (p.stockByVariant) b.key else "") }
    }

    @Transactional
    fun adjust(actor: PosActor, b: AdjustBody): StockItem {
        access.require(actor, StaffRole.MANAGER)
        if (b.reason !in setOf("COUNT", "DAMAGE", "EXPIRED")) throw BadRequest("invalid_reason", "Reason is COUNT, DAMAGE or EXPIRED")
        if (b.qty < 0 || b.qty > 10_000_000) throw BadRequest("invalid_qty", "Enter a quantity")
        val p = lockProduct(actor.merchantId, b.productId) ?: throw NotFound("Product")
        if (!p.trackStock) throw BadRequest("stock_not_tracked", "Stock is not tracked for ${p.name}")
        val key = if (p.stockByVariant) b.key else ""
        val now: Int = when {
            p.stockByVariant -> p.variants.firstOrNull { it.key == key }?.stock ?: throw BadRequest("invalid_variant", "Choose the variant")
            p.trackBatches -> {
                val id = b.batchId ?: throw BadRequest("batch_required", "Choose the batch")
                jdbc.sql("SELECT qty FROM pos_stock_batch WHERE id = ? AND product_id = ? FOR UPDATE").args(id, p.id).query(Int::class.java)
                    .optional().orElseThrow { NotFound("Batch") }
            }
            else -> p.stockQty ?: 0
        }
        val target = if (b.reason == "COUNT") b.qty else now - b.qty
        if (target < 0) throw BadRequest("invalid_qty", "Only ${fmt(p, now)} on record")
        val delta = target - now
        if (delta == 0) return items(actor.merchantId, p.id).first { it.key == key }
        when {
            p.stockByVariant -> setVariantStock(p, key) { target }
            p.trackBatches -> { jdbc.sql("UPDATE pos_stock_batch SET qty = ? WHERE id = ?").args(target, b.batchId).update(); syncBatchTotal(p.id) }
            else -> jdbc.sql("UPDATE pos_product SET stock_qty = ? WHERE id = ?").args(target, p.id).update()
        }
        move(actor.merchantId, p.id, key, b.batchId, delta, b.reason, null, null, b.note, actor.staff.id)
        audit.log(actor, "STOCK_ADJUSTED", "product", p.id.toString(), mapOf("name" to p.name, "from" to now, "to" to target, "reason" to b.reason,
            "variant" to key.ifEmpty { null }))
        return items(actor.merchantId, p.id).first { it.key == key }
    }

    /** Every tracked product (and variant), with low-stock and expiry flags. */
    fun items(merchantId: UUID, onlyProduct: UUID? = null): List<StockItem> {
        val warnDays = catalog.settings(merchantId).expiryWarnDays
        val today = today()
        val cats = catalog.menu(merchantId).categories.associate { it.id to it.name }
        val products = catalog.menu(merchantId).products.filter { it.trackStock && (onlyProduct == null || it.id == onlyProduct) }
        val batches = if (products.none { it.trackBatches }) emptyMap() else jdbc.sql(
            "SELECT id, product_id, batch_no, expires_on, qty FROM pos_stock_batch WHERE merchant_id = ? AND qty > 0 ORDER BY expires_on",
        ).param(merchantId).query { rs, _ ->
            val exp = rs.getDate(4).toLocalDate()
            rs.getObject(2, UUID::class.java) to StockBatch(rs.getObject(1, UUID::class.java), rs.getString(3), exp, rs.getInt(5),
                exp.isBefore(today), !exp.isBefore(today) && !exp.isAfter(today.plusDays(warnDays.toLong())))
        }.list().groupBy({ it.first }, { it.second })
        return products.flatMap { p ->
            val cat = p.categoryId?.let { cats[it] }
            if (p.stockByVariant) {
                p.variants.map { v ->
                    val qty = v.stock ?: 0
                    StockItem(p.id, p.name, cat, p.unit, v.key, variantName(p, v.key), v.barcode, qty, p.reorderLevel,
                        p.reorderLevel != null && qty <= p.reorderLevel, emptyList())
                }
            } else {
                val bs = batches[p.id] ?: emptyList()
                val qty = if (p.trackBatches) bs.filter { !it.expired }.sumOf { it.qty } else p.stockQty ?: 0
                listOf(StockItem(p.id, p.name, cat, p.unit, "", null, p.barcode, qty, p.reorderLevel, p.reorderLevel != null && qty <= p.reorderLevel, bs))
            }
        }
    }

    fun alerts(merchantId: UUID): Map<String, Any?> {
        val all = items(merchantId)
        return mapOf(
            "low" to all.filter { it.low },
            "expiring" to all.filter { i -> i.batches.any { it.expiringSoon } },
            "expired" to all.filter { i -> i.batches.any { it.expired } },
        )
    }

    fun moves(merchantId: UUID, productId: UUID?, limit: Int): List<StockMove> =
        jdbc.sql(
            """SELECT m.id, p.name, m.stock_key, b.batch_no, m.qty, m.reason, m.note, m.cost, s.name, m.created_at, p.unit
               FROM pos_stock_move m JOIN pos_product p ON p.id = m.product_id LEFT JOIN pos_stock_batch b ON b.id = m.batch_id
               LEFT JOIN pos_staff s ON s.id = m.staff_id
               WHERE m.merchant_id = ? AND (CAST(? AS UUID) IS NULL OR m.product_id = ?) ORDER BY m.created_at DESC LIMIT ?""",
        ).args(merchantId, productId, productId, limit.coerceIn(1, 500)).query { rs, _ ->
            StockMove(rs.getObject(1, UUID::class.java), rs.getString(2), rs.getString(3), rs.getString(4), rs.getInt(5), rs.getString(6),
                rs.getString(7), rs.getObject(8) as Long?, rs.getString(9), rs.getTimestamp(10).toInstant(), rs.getString(11))
        }.list()

    /** Sample batches for the sample catalog: [days] from today, negative for one already expired (to show the alert). */
    fun sampleBatch(merchantId: UUID, productId: UUID, batchNo: String, days: Long, qty: Int) {
        jdbc.sql("INSERT INTO pos_stock_batch (id, merchant_id, product_id, batch_no, expires_on, qty) VALUES (?, ?, ?, ?, ?, ?)")
            .args(UUID.randomUUID(), merchantId, productId, batchNo, Date.valueOf(today().plusDays(days)), qty).update()
        syncBatchTotal(productId)
    }

    // ------------------------------------------------------------------ helpers

    private data class Line(val id: UUID, val productId: UUID, val units: Int, val key: String)

    private fun lockProduct(merchantId: UUID, id: UUID): Product? {
        jdbc.sql("SELECT id FROM pos_product WHERE id = ? AND merchant_id = ? FOR UPDATE").args(id, merchantId).query(UUID::class.java).optional()
        return catalog.product(merchantId, id)
    }

    private fun setVariantStock(p: Product, key: String, f: (Int) -> Int) {
        val updated = p.variants.map { if (it.key == key) it.copy(stock = f(it.stock ?: 0)) else it }
        jdbc.sql("UPDATE pos_product SET variants = CAST(? AS jsonb), stock_qty = ? WHERE id = ?")
            .args(json.writeValueAsString(updated), updated.sumOf { it.stock ?: 0 }, p.id).update()
    }

    private fun syncBatchTotal(productId: UUID) {
        jdbc.sql("UPDATE pos_product SET stock_qty = (SELECT COALESCE(SUM(qty), 0) FROM pos_stock_batch WHERE product_id = ? AND expires_on >= ?) WHERE id = ?")
            .args(productId, Date.valueOf(today()), productId).update()
    }

    private fun move(merchantId: UUID, productId: UUID, key: String, batchId: UUID?, qty: Int, reason: String, lineId: UUID?, cost: Long?, note: String?, staffId: UUID?) {
        jdbc.sql(
            """INSERT INTO pos_stock_move (id, merchant_id, product_id, stock_key, batch_id, qty, reason, line_id, cost, note, staff_id)
               VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)""",
        ).args(UUID.randomUUID(), merchantId, productId, key, batchId, qty, reason, lineId, cost, note?.take(200), staffId).update()
    }

    companion object {
        fun variantName(p: Product, key: String): String =
            key.split(",").mapNotNull { part ->
                val g = p.options.firstOrNull { it.id == part.substringBefore(":") }
                g?.options?.firstOrNull { it.id == part.substringAfter(":") }?.name
            }.joinToString(" · ")

        fun fmt(p: Product, units: Int): String = if (p.unit == "KG") "%.3f kg".format(units / 1000.0) else units.toString()
    }
}
