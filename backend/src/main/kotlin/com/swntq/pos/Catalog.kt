package com.swntq.pos

import com.swntq.common.BadRequest
import com.swntq.common.CAIRO
import com.swntq.common.Hashing
import com.swntq.common.NotFound
import com.swntq.common.args
import org.springframework.jdbc.core.simple.JdbcClient
import org.springframework.stereotype.Service
import org.springframework.transaction.annotation.Transactional
import tools.jackson.databind.ObjectMapper
import java.time.Clock
import java.time.Instant
import java.time.LocalDate
import java.time.LocalTime
import java.time.ZonedDateTime
import java.util.UUID

// ---------------------------------------------------------------------------------------------- settings

data class PosSettings(
    val pricesIncludeTax: Boolean = true,
    val taxBps: Int = 1400,
    val serviceBps: Int = 0,
    val discountApprovalBps: Int = 1000,
    val dayStartHour: Int = 4,
    val onlineOrdering: Boolean = false,
    val acceptMinutes: Int = 5,
    /** ISO weekday "1" (Monday) .. "7" (Sunday) to ["HH:mm", "HH:mm"]. A day that is missing is closed. Closing after midnight is allowed ("02:00"). */
    val openingHours: Map<String, List<String>> = emptyMap(),
    val receiptHeader: String? = null,
    val receiptFooter: String? = null,
    val taxRegistrationNo: String? = null,
    /** RESTAURANT, CAFE, GROCERY, PHARMACY, RETAIL, SERVICES or OTHER: picks the register layout and the sample catalog. */
    val businessType: String = "RESTAURANT",
    val useTables: Boolean = true,
    val useKitchen: Boolean = true,
    val useAppointments: Boolean = false,
    val slotMinutes: Int = 30,
    val expiryWarnDays: Int = 60,
) {
    /** SYS-04: the business day starts at [dayStartHour] Cairo time, so a sale at 01:30 counts for the day before. */
    fun businessDate(at: Instant): LocalDate = ZonedDateTime.ofInstant(at, CAIRO).minusHours(dayStartHour.toLong()).toLocalDate()

    /** OL-03: whether the shop takes online orders at [at]. */
    fun isOpen(at: Instant): Boolean {
        if (!onlineOrdering) return false
        val now = ZonedDateTime.ofInstant(at, CAIRO)
        fun openOn(day: java.time.DayOfWeek, time: LocalTime, previousDay: Boolean): Boolean {
            val h = openingHours[day.value.toString()] ?: return false
            if (h.size != 2) return false
            val open = LocalTime.parse(h[0]); val close = LocalTime.parse(h[1])
            val overnight = !close.isAfter(open)
            return if (previousDay) overnight && time.isBefore(close)
            else if (overnight) !time.isBefore(open) else !time.isBefore(open) && time.isBefore(close)
        }
        return openOn(now.dayOfWeek, now.toLocalTime(), false) || openOn(now.dayOfWeek.minus(1), now.toLocalTime(), true)
    }
}

// ---------------------------------------------------------------------------------------------- menu

/** [units]: stock units one of these takes (pharmacy: a box = 3 strips). */
data class OptionChoice(val id: String, val name: String, val price: Long = 0, val units: Int = 1)

/** Stock and barcode of one combination of variant choices (retail: size M, colour black). [key] is [Product.variantKey]. */
data class VariantStock(val key: String, val barcode: String? = null, val stock: Int? = null)
/** A variant group (min 1, max 1: e.g. size) or a modifier group (min 0, max n: e.g. extras). */
data class OptionGroup(val id: String, val name: String, val min: Int = 0, val max: Int = 1, val options: List<OptionChoice> = emptyList())

data class Category(val id: UUID, val name: String, val color: String?, val sort: Int, val active: Boolean)

data class Product(
    val id: UUID, val categoryId: UUID?, val name: String, val description: String?, val price: Long,
    val sku: String?, val barcode: String?, val imageUrl: String?, val options: List<OptionGroup>, val station: String,
    val available: Boolean, val online: Boolean, val trackStock: Boolean, val stockQty: Int?, val sort: Int, val archived: Boolean,
    val kind: String = "GOOD", val unit: String = "EACH", val variants: List<VariantStock> = emptyList(), val trackBatches: Boolean = false,
    val needsPrescription: Boolean = false, val reorderLevel: Int? = null, val durationMinutes: Int? = null,
) {
    /** Groups that make a variant (exactly one choice): size, colour, box or strip. */
    val variantGroups: List<OptionGroup> get() = options.filter { it.min == 1 && it.max == 1 }

    /** Whether stock is kept per variant combination instead of for the product. */
    val stockByVariant: Boolean get() = trackStock && variants.isNotEmpty()

    companion object {
        /** "size:m,colour:black": the variant choices in the product's group order. */
        fun variantKey(groups: List<OptionGroup>, chosen: List<ChosenOption>): String =
            groups.mapNotNull { g -> chosen.firstOrNull { it.group == g.id }?.let { "${g.id}:${it.option}" } }.joinToString(",")
    }
}

data class CategoryBody(val name: String, val color: String? = null, val sort: Int = 0, val active: Boolean = true)
data class ProductBody(
    val categoryId: UUID? = null, val name: String, val description: String? = null, val price: Long,
    val sku: String? = null, val barcode: String? = null, val imageUrl: String? = null, val options: List<OptionGroup> = emptyList(),
    val station: String = "KITCHEN", val available: Boolean = true, val online: Boolean = true,
    val trackStock: Boolean = false, val stockQty: Int? = null, val sort: Int = 0, val archived: Boolean = false,
    val kind: String = "GOOD", val unit: String = "EACH", val variants: List<VariantStock> = emptyList(), val trackBatches: Boolean = false,
    val needsPrescription: Boolean = false, val reorderLevel: Int? = null, val durationMinutes: Int? = null,
)

data class Menu(val categories: List<Category>, val products: List<Product>)

// ---------------------------------------------------------------------------------------------- floors

data class Floor(val id: UUID, val name: String, val sort: Int, val tables: List<DiningTable>)
data class DiningTable(
    val id: UUID, val floorId: UUID, val name: String, val seats: Int, val shape: String, val x: Int, val y: Int,
    val qr: String, val active: Boolean,
    /** Live state for the floor screen. */
    val openOrderId: UUID? = null, val openTotal: Long? = null, val guests: Int? = null, val kitchenStatus: String? = null,
    val since: Instant? = null,
)
data class FloorBody(val name: String, val sort: Int = 0)
data class TableBody(val floorId: UUID, val name: String, val seats: Int = 4, val shape: String = "SQUARE", val x: Int = 0, val y: Int = 0, val active: Boolean = true)

@Service
class CatalogService(private val jdbc: JdbcClient, private val json: ObjectMapper, private val audit: PosAudit, private val access: PosAccess, private val clock: Clock) {

    // ------------------------------------------------------------------ settings

    fun settings(merchantId: UUID): PosSettings =
        jdbc.sql(
            """SELECT prices_include_tax, tax_bps, service_bps, discount_approval_bps, day_start_hour, online_ordering,
                      accept_minutes, opening_hours::text, receipt_header, receipt_footer, tax_registration_no,
                      business_type, use_tables, use_kitchen, use_appointments, slot_minutes, expiry_warn_days
               FROM pos_settings WHERE merchant_id = ?""",
        ).param(merchantId).query { rs, _ ->
            @Suppress("UNCHECKED_CAST")
            PosSettings(
                rs.getBoolean(1), rs.getInt(2), rs.getInt(3), rs.getInt(4), rs.getInt(5), rs.getBoolean(6), rs.getInt(7),
                json.readValue(rs.getString(8), Map::class.java) as Map<String, List<String>>,
                rs.getString(9), rs.getString(10), rs.getString(11),
                rs.getString(12), rs.getBoolean(13), rs.getBoolean(14), rs.getBoolean(15), rs.getInt(16), rs.getInt(17),
            )
        }.optional().orElse(PosSettings())

    @Transactional
    fun saveSettings(actor: PosActor, s: PosSettings): PosSettings {
        access.require(actor, StaffRole.MANAGER)
        if (s.taxBps !in 0..5000 || s.serviceBps !in 0..3000 || s.dayStartHour !in 0..12 || s.acceptMinutes !in 1..60 || s.discountApprovalBps !in 0..10000 ||
            s.businessType !in BUSINESS_TYPES || s.slotMinutes !in setOf(10, 15, 20, 30, 60) || s.expiryWarnDays !in 1..365) {
            throw BadRequest("invalid_settings", "A setting is out of range")
        }
        for ((day, h) in s.openingHours) {
            if (day.toIntOrNull() !in 1..7 || h.size != 2 || h.any { !Regex("^([01]\\d|2[0-3]):[0-5]\\d$").matches(it) }) {
                throw BadRequest("invalid_hours", "Opening hours must look like 09:00 to 23:30")
            }
        }
        jdbc.sql(
            """UPDATE pos_settings SET prices_include_tax = ?, tax_bps = ?, service_bps = ?, discount_approval_bps = ?,
               day_start_hour = ?, online_ordering = ?, accept_minutes = ?, opening_hours = CAST(? AS jsonb),
               receipt_header = ?, receipt_footer = ?, tax_registration_no = ?, business_type = ?, use_tables = ?, use_kitchen = ?,
               use_appointments = ?, slot_minutes = ?, expiry_warn_days = ?, updated_at = now() WHERE merchant_id = ?""",
        ).args(
            s.pricesIncludeTax, s.taxBps, s.serviceBps, s.discountApprovalBps, s.dayStartHour, s.onlineOrdering, s.acceptMinutes,
            json.writeValueAsString(s.openingHours), s.receiptHeader?.take(300), s.receiptFooter?.take(300), s.taxRegistrationNo?.take(40),
            s.businessType, s.useTables, s.useKitchen, s.useAppointments, s.slotMinutes, s.expiryWarnDays,
            actor.merchantId,
        ).update()
        audit.log(actor, "SETTINGS_CHANGED", "settings", null, mapOf("taxBps" to s.taxBps, "serviceBps" to s.serviceBps,
            "pricesIncludeTax" to s.pricesIncludeTax, "onlineOrdering" to s.onlineOrdering, "businessType" to s.businessType))
        return settings(actor.merchantId)
    }

    // ------------------------------------------------------------------ menu

    fun menu(merchantId: UUID, onlineOnly: Boolean = false, includeArchived: Boolean = false): Menu {
        val cats = jdbc.sql("SELECT id, name, color, sort, active FROM pos_category WHERE merchant_id = ? ORDER BY sort, name")
            .param(merchantId).query { rs, _ ->
                Category(rs.getObject(1, UUID::class.java), rs.getString(2), rs.getString(3), rs.getInt(4), rs.getBoolean(5))
            }.list().filter { !onlineOnly || it.active }
        val products = jdbc.sql("$PRODUCT_COLS WHERE merchant_id = ? ORDER BY sort, name").param(merchantId)
            .query { rs, _ -> mapProduct(rs) }.list()
            .filter { (includeArchived || !it.archived) && (!onlineOnly || (it.online && !it.needsPrescription)) }
        return Menu(cats, products)
    }

    fun product(merchantId: UUID, id: UUID): Product? =
        jdbc.sql("$PRODUCT_COLS WHERE merchant_id = ? AND id = ?").args(merchantId, id).query { rs, _ -> mapProduct(rs) }.optional().orElse(null)

    @Transactional
    fun saveCategory(actor: PosActor, id: UUID?, b: CategoryBody): Category {
        access.require(actor, StaffRole.MANAGER)
        if (b.name.isBlank() || b.name.length > 80) throw BadRequest("invalid_name", "Enter a category name up to 80 characters")
        val cid = id ?: UUID.randomUUID()
        val n = jdbc.sql(
            """INSERT INTO pos_category (id, merchant_id, name, color, sort, active) VALUES (?, ?, ?, ?, ?, ?)
               ON CONFLICT (id) DO UPDATE SET name = EXCLUDED.name, color = EXCLUDED.color, sort = EXCLUDED.sort, active = EXCLUDED.active
               WHERE pos_category.merchant_id = EXCLUDED.merchant_id""",
        ).args(cid, actor.merchantId, b.name.trim(), b.color, b.sort, b.active).update()
        if (n == 0) throw NotFound("Category")
        audit.log(actor, if (id == null) "CATEGORY_ADDED" else "CATEGORY_CHANGED", "category", cid.toString(), mapOf("name" to b.name.trim()))
        return menu(actor.merchantId).categories.first { it.id == cid }
    }

    @Transactional
    fun saveProduct(actor: PosActor, id: UUID?, b: ProductBody): Product {
        access.require(actor, StaffRole.MANAGER)
        validate(b)
        val before = id?.let { product(actor.merchantId, it) ?: throw NotFound("Product") }
        val pid = id ?: UUID.randomUUID()
        jdbc.sql(
            """INSERT INTO pos_product (id, merchant_id, category_id, name, description, price, sku, barcode, image_url, options,
                   station, available, online, track_stock, stock_qty, sort, archived, kind, unit, variants, track_batches,
                   needs_prescription, reorder_level, duration_minutes)
               VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, CAST(? AS jsonb), ?, ?, ?, ?, ?, ?, ?, ?, ?, CAST(? AS jsonb), ?, ?, ?, ?)
               ON CONFLICT (id) DO UPDATE SET category_id = EXCLUDED.category_id, name = EXCLUDED.name,
                   description = EXCLUDED.description, price = EXCLUDED.price, sku = EXCLUDED.sku, barcode = EXCLUDED.barcode,
                   image_url = EXCLUDED.image_url, options = EXCLUDED.options, station = EXCLUDED.station,
                   available = EXCLUDED.available, online = EXCLUDED.online, track_stock = EXCLUDED.track_stock,
                   stock_qty = EXCLUDED.stock_qty, sort = EXCLUDED.sort, archived = EXCLUDED.archived, kind = EXCLUDED.kind,
                   unit = EXCLUDED.unit, variants = EXCLUDED.variants, track_batches = EXCLUDED.track_batches,
                   needs_prescription = EXCLUDED.needs_prescription, reorder_level = EXCLUDED.reorder_level,
                   duration_minutes = EXCLUDED.duration_minutes, updated_at = now()
               WHERE pos_product.merchant_id = EXCLUDED.merchant_id""",
        ).args(
            pid, actor.merchantId, b.categoryId, b.name.trim(), b.description, b.price, b.sku, b.barcode?.trim()?.ifEmpty { null }, b.imageUrl,
            json.writeValueAsString(b.options), b.station, b.available, b.online, b.trackStock,
            // Stock of batch-tracked products is the sum of their batches: it changes by receiving, not by editing the product.
            if (b.trackBatches) before?.stockQty ?: 0 else b.stockQty, b.sort, b.archived,
            b.kind, b.unit, json.writeValueAsString(b.variants), b.trackBatches, b.needsPrescription, b.reorderLevel, b.durationMinutes,
        ).update()
        val data = mutableMapOf<String, Any?>("name" to b.name.trim(), "price" to b.price)
        if (before != null && before.price != b.price) data["oldPrice"] = before.price
        if (before != null && before.archived != b.archived) data["archived"] = b.archived
        if (before != null && before.trackStock && !b.trackBatches && before.stockQty != b.stockQty) data["stock"] = b.stockQty
        audit.log(actor, if (id == null) "PRODUCT_ADDED" else "PRODUCT_CHANGED", "product", pid.toString(), data)
        return product(actor.merchantId, pid)!!
    }

    /** The "sold out" switch: cashiers may flip it during service. */
    @Transactional
    fun setAvailable(actor: PosActor, id: UUID, available: Boolean): Product {
        access.require(actor, StaffRole.CASHIER)
        if (jdbc.sql("UPDATE pos_product SET available = ?, updated_at = now() WHERE id = ? AND merchant_id = ?")
                .args(available, id, actor.merchantId).update() == 0) throw NotFound("Product")
        audit.log(actor, if (available) "PRODUCT_BACK" else "PRODUCT_SOLD_OUT", "product", id.toString())
        return product(actor.merchantId, id)!!
    }

    private fun validate(b: ProductBody) {
        if (b.name.isBlank() || b.name.length > 120) throw BadRequest("invalid_name", "Enter a product name up to 120 characters")
        if (b.price < 0 || b.price > 100_000_000) throw BadRequest("invalid_price", "Enter a price")
        if (b.station !in setOf("KITCHEN", "BAR", "NONE")) throw BadRequest("invalid_station", "Station is KITCHEN, BAR or NONE")
        if (b.options.size > 10) throw BadRequest("invalid_options", "At most 10 option groups")
        if (b.options.map { it.id }.toSet().size != b.options.size) throw BadRequest("invalid_options", "Option group ids must be unique")
        for (g in b.options) {
            if (g.name.isBlank() || g.options.isEmpty() || g.options.size > 30) throw BadRequest("invalid_options", "Each option group needs a name and 1 to 30 choices")
            if (g.min < 0 || g.max < 1 || g.min > g.max || g.min > g.options.size) throw BadRequest("invalid_options", "Check the minimum and maximum of ${g.name}")
            if (g.options.map { it.id }.toSet().size != g.options.size) throw BadRequest("invalid_options", "Choice ids in ${g.name} must be unique")
            if (g.options.any { it.price < 0 || it.name.isBlank() || it.units !in 1..1000 }) throw BadRequest("invalid_options", "Check the choices of ${g.name}")
        }
        if (b.kind !in setOf("GOOD", "SERVICE") || b.unit !in setOf("EACH", "KG")) throw BadRequest("invalid_kind", "Kind is GOOD or SERVICE; unit is EACH or KG")
        if (b.kind == "SERVICE" && (b.durationMinutes ?: 0) !in 5..600) throw BadRequest("invalid_duration", "Enter how long the service takes, 5 to 600 minutes")
        if (b.kind == "SERVICE" && (b.trackStock || b.unit == "KG")) throw BadRequest("invalid_kind", "A service has no stock and is not sold by weight")
        if (b.unit == "KG" && b.options.any { g -> g.options.any { it.units != 1 } }) throw BadRequest("invalid_options", "Items sold by weight cannot have pack sizes")
        if (b.stockQty != null && b.stockQty < 0 || b.reorderLevel != null && b.reorderLevel < 0) throw BadRequest("invalid_stock", "Stock cannot be negative")
        if (b.trackBatches && (!b.trackStock || b.variants.isNotEmpty())) throw BadRequest("invalid_stock", "Batches need stock tracking and work per product, not per variant")
        val barcodes = listOfNotNull(b.barcode?.trim()?.ifEmpty { null }) + b.variants.mapNotNull { it.barcode?.trim()?.ifEmpty { null } }
        if (barcodes.toSet().size != barcodes.size) throw BadRequest("duplicate_barcode", "Each barcode can be used once")
        if (barcodes.any { !Regex("^[0-9A-Za-z-]{4,40}$").matches(it) }) throw BadRequest("invalid_barcode", "A barcode is 4 to 40 letters or digits")
        if (b.variants.isNotEmpty()) {
            val groups = b.options.filter { it.min == 1 && it.max == 1 }
            if (groups.isEmpty()) throw BadRequest("invalid_variants", "Add a variant group (one choice, like size) before variant stock")
            val keys = b.variants.map { it.key }
            if (keys.toSet().size != keys.size) throw BadRequest("invalid_variants", "Each variant appears once")
            for (v in b.variants) {
                val parts = v.key.split(",").map { it.substringBefore(":") to it.substringAfter(":") }
                val ok = parts.size == groups.size && parts.zip(groups).all { (p, g) -> p.first == g.id && g.options.any { it.id == p.second } }
                if (!ok) throw BadRequest("invalid_variants", "Variant ${v.key} does not match the variant groups")
                if (v.stock != null && v.stock < 0) throw BadRequest("invalid_stock", "Stock cannot be negative")
            }
        }
    }

    /** Products whose barcode, or one of whose variants' barcodes, is [code]. */
    fun byBarcode(merchantId: UUID, code: String): Pair<Product, VariantStock?>? {
        val c = code.trim()
        val direct = jdbc.sql("SELECT id FROM pos_product WHERE merchant_id = ? AND barcode = ? AND NOT archived LIMIT 1").args(merchantId, c)
            .query(UUID::class.java).optional().orElse(null)
        if (direct != null) return product(merchantId, direct)!! to null
        val id = jdbc.sql(
            """SELECT id FROM pos_product WHERE merchant_id = ? AND NOT archived AND variants @> CAST(? AS jsonb) LIMIT 1""",
        ).args(merchantId, json.writeValueAsString(listOf(mapOf("barcode" to c)))).query(UUID::class.java).optional().orElse(null) ?: return null
        val p = product(merchantId, id)!!
        return p to p.variants.first { it.barcode == c }
    }

    // ------------------------------------------------------------------ floors and tables

    fun floors(merchantId: UUID, live: Boolean = true): List<Floor> {
        val open = if (!live) emptyMap() else jdbc.sql(
            """SELECT DISTINCT ON (table_id) table_id, id, total, guests, kitchen_status, created_at FROM pos_order
               WHERE merchant_id = ? AND table_id IS NOT NULL AND status IN ('DRAFT', 'OPEN', 'SUBMITTED')
               ORDER BY table_id, created_at""",
        ).param(merchantId).query { rs, _ ->
            rs.getObject(1, UUID::class.java) to listOf(rs.getObject(2, UUID::class.java), rs.getLong(3), rs.getObject(4) as Int?, rs.getString(5), rs.getTimestamp(6).toInstant())
        }.list().toMap()
        val tables = jdbc.sql("SELECT id, floor_id, name, seats, shape, x, y, qr_code, active FROM pos_table WHERE merchant_id = ? AND active ORDER BY name")
            .param(merchantId).query { rs, _ ->
                val id = rs.getObject(1, UUID::class.java)
                val o = open[id]
                DiningTable(
                    id, rs.getObject(2, UUID::class.java), rs.getString(3), rs.getInt(4), rs.getString(5), rs.getInt(6), rs.getInt(7),
                    "swntq://table/${rs.getString(8)}", rs.getBoolean(9),
                    o?.get(0) as UUID?, o?.get(1) as Long?, o?.get(2) as Int?, o?.get(3) as String?, o?.get(4) as Instant?,
                )
            }.list().groupBy { it.floorId }
        return jdbc.sql("SELECT id, name, sort FROM pos_floor WHERE merchant_id = ? AND active ORDER BY sort, name").param(merchantId)
            .query { rs, _ -> val id = rs.getObject(1, UUID::class.java); Floor(id, rs.getString(2), rs.getInt(3), tables[id] ?: emptyList()) }
            .list()
    }

    @Transactional
    fun saveFloor(actor: PosActor, id: UUID?, b: FloorBody, active: Boolean = true): Floor {
        access.require(actor, StaffRole.MANAGER)
        if (b.name.isBlank() || b.name.length > 60) throw BadRequest("invalid_name", "Enter a floor name")
        val fid = id ?: UUID.randomUUID()
        val n = jdbc.sql(
            """INSERT INTO pos_floor (id, merchant_id, name, sort, active) VALUES (?, ?, ?, ?, ?)
               ON CONFLICT (id) DO UPDATE SET name = EXCLUDED.name, sort = EXCLUDED.sort, active = EXCLUDED.active
               WHERE pos_floor.merchant_id = EXCLUDED.merchant_id""",
        ).args(fid, actor.merchantId, b.name.trim(), b.sort, active).update()
        if (n == 0) throw NotFound("Floor")
        audit.log(actor, if (id == null) "FLOOR_ADDED" else if (active) "FLOOR_CHANGED" else "FLOOR_REMOVED", "floor", fid.toString(), mapOf("name" to b.name))
        return Floor(fid, b.name.trim(), b.sort, floors(actor.merchantId, live = false).firstOrNull { it.id == fid }?.tables ?: emptyList())
    }

    @Transactional
    fun saveTable(actor: PosActor, id: UUID?, b: TableBody): DiningTable {
        access.require(actor, StaffRole.MANAGER)
        if (b.name.isBlank() || b.name.length > 20) throw BadRequest("invalid_name", "Enter a table name up to 20 characters")
        if (b.seats !in 1..50 || b.shape !in setOf("SQUARE", "ROUND", "WIDE") || b.x !in 0..1000 || b.y !in 0..600) {
            throw BadRequest("invalid_table", "Check the seats, shape and position")
        }
        val floorOk = jdbc.sql("SELECT COUNT(*) FROM pos_floor WHERE id = ? AND merchant_id = ?").args(b.floorId, actor.merchantId)
            .query(Int::class.java).single()!! > 0
        if (!floorOk) throw NotFound("Floor")
        val tid = id ?: UUID.randomUUID()
        val n = jdbc.sql(
            """INSERT INTO pos_table (id, floor_id, merchant_id, name, seats, shape, x, y, qr_code, active) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
               ON CONFLICT (id) DO UPDATE SET floor_id = EXCLUDED.floor_id, name = EXCLUDED.name, seats = EXCLUDED.seats,
                   shape = EXCLUDED.shape, x = EXCLUDED.x, y = EXCLUDED.y, active = EXCLUDED.active
               WHERE pos_table.merchant_id = EXCLUDED.merchant_id""",
        ).args(tid, b.floorId, actor.merchantId, b.name.trim(), b.seats, b.shape, b.x, b.y, Hashing.randomCode(10), b.active).update()
        if (n == 0) throw NotFound("Table")
        // Moving a table on the plan is frequent and not worth an audit row; adding, renaming and removing are.
        if (id == null || !b.active) audit.log(actor, if (id == null) "TABLE_ADDED" else "TABLE_REMOVED", "table", tid.toString(), mapOf("name" to b.name))
        return floors(actor.merchantId, live = false).flatMap { it.tables }.firstOrNull { it.id == tid }
            ?: DiningTable(tid, b.floorId, b.name, b.seats, b.shape, b.x, b.y, "", false)
    }

    fun tableByCode(code: String): Pair<UUID, DiningTable>? =
        jdbc.sql("SELECT merchant_id, id, floor_id, name, seats, shape, x, y, qr_code, active FROM pos_table WHERE qr_code = ? AND active")
            .param(code).query { rs, _ ->
                rs.getObject(1, UUID::class.java) to DiningTable(
                    rs.getObject(2, UUID::class.java), rs.getObject(3, UUID::class.java), rs.getString(4), rs.getInt(5), rs.getString(6),
                    rs.getInt(7), rs.getInt(8), "swntq://table/${rs.getString(9)}", rs.getBoolean(10),
                )
            }.optional().orElse(null)

    private fun mapProduct(rs: java.sql.ResultSet): Product {
        val opts = json.readValue(rs.getString(10), Array<OptionGroup>::class.java).toList()
        return Product(
            rs.getObject(1, UUID::class.java), rs.getObject(2, UUID::class.java), rs.getString(3), rs.getString(4), rs.getLong(5),
            rs.getString(6), rs.getString(7), rs.getString(8), opts, rs.getString(9), rs.getBoolean(11), rs.getBoolean(12),
            rs.getBoolean(13), rs.getObject(14) as Int?, rs.getInt(15), rs.getBoolean(16),
            rs.getString(17), rs.getString(18), json.readValue(rs.getString(19), Array<VariantStock>::class.java).toList(),
            rs.getBoolean(20), rs.getBoolean(21), rs.getObject(22) as Int?, rs.getObject(23) as Int?,
        )
    }

    companion object {
        val BUSINESS_TYPES = setOf("RESTAURANT", "CAFE", "GROCERY", "PHARMACY", "RETAIL", "SERVICES", "OTHER")
        private const val PRODUCT_COLS =
            """SELECT id, category_id, name, description, price, sku, barcode, image_url, station, options::text, available, online,
                      track_stock, stock_qty, sort, archived, kind, unit, variants::text, track_batches, needs_prescription,
                      reorder_level, duration_minutes FROM pos_product"""
    }
}
