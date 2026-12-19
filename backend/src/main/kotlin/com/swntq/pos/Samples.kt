package com.swntq.pos

import com.swntq.common.BadRequest
import org.springframework.core.io.ClassPathResource
import org.springframework.jdbc.core.simple.JdbcClient
import org.springframework.stereotype.Service
import org.springframework.transaction.annotation.Transactional
import tools.jackson.databind.ObjectMapper

/**
 * A sample catalog for each business type (resources/pos-samples/<type>.json, the same files the demo app uses), so a new
 * merchant sees the POS working with products like theirs: a menu and floor plan, a café counter, groceries with barcodes
 * and weights, medicines in batches, clothes in sizes and colours, or services with staff who take bookings.
 */
@Service
class SampleService(
    private val jdbc: JdbcClient,
    private val json: ObjectMapper,
    private val catalog: CatalogService,
    private val stock: StockService,
    private val access: PosAccess,
) {
    @Transactional
    fun load(actor: PosActor): Menu {
        access.require(actor, StaffRole.MANAGER)
        val hasProducts = jdbc.sql("SELECT COUNT(*) FROM pos_product WHERE merchant_id = ?").param(actor.merchantId).query(Int::class.java).single()!! > 0
        if (hasProducts) throw BadRequest("menu_not_empty", "The sample can only be loaded into an empty catalog")
        val type = catalog.settings(actor.merchantId).businessType
        @Suppress("UNCHECKED_CAST")
        val sample = ClassPathResource("pos-samples/${type.lowercase()}.json").inputStream.use { json.readValue(it, Map::class.java) } as Map<String, Any?>

        @Suppress("UNCHECKED_CAST")
        (sample["categories"] as List<Map<String, Any?>>).forEachIndexed { ci, c ->
            val cat = catalog.saveCategory(actor, null, CategoryBody(c["name"] as String, c["color"] as String?, ci))
            (c["products"] as List<Map<String, Any?>>).forEachIndexed { pi, raw ->
                val batches = raw["batches"] as List<Map<String, Any?>>? ?: emptyList()
                val body = json.convertValue(raw - "batches", ProductBody::class.java)
                val p = catalog.saveProduct(actor, null, body.copy(categoryId = cat.id, sort = pi))
                for (b in batches) {
                    stock.sampleBatch(actor.merchantId, p.id, b["batchNo"] as String, (b["expiresInDays"] as Number).toLong(), (b["qty"] as Number).toInt())
                }
            }
        }
        @Suppress("UNCHECKED_CAST")
        val floors = sample["floors"] as List<Map<String, Any?>>? ?: emptyList()
        if (floors.isNotEmpty() && catalog.floors(actor.merchantId, live = false).isEmpty()) {
            floors.forEachIndexed { fi, f ->
                val floor = catalog.saveFloor(actor, null, FloorBody(f["name"] as String, fi))
                @Suppress("UNCHECKED_CAST")
                for (t in f["tables"] as List<Map<String, Any?>>) {
                    catalog.saveTable(actor, null, TableBody(floor.id, t["name"] as String, (t["seats"] as Number).toInt(), t["shape"] as String,
                        (t["x"] as Number).toInt(), (t["y"] as Number).toInt()))
                }
            }
        }
        @Suppress("UNCHECKED_CAST")
        val staff = sample["staff"] as List<Map<String, Any?>>? ?: emptyList()
        val existing = access.list(actor.merchantId).map { it.name }.toSet()
        for (s in staff.filter { it["name"] !in existing }) {
            access.create(actor, s["name"] as String, StaffRole.valueOf(s["role"] as String), null, s["bookable"] == true)
        }
        return catalog.menu(actor.merchantId)
    }
}
