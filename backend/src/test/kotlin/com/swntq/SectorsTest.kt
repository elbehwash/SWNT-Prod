package com.swntq

import com.swntq.common.CAIRO
import com.swntq.treasury.PrefundTransfer
import com.swntq.treasury.TreasuryService
import org.junit.jupiter.api.BeforeEach
import org.junit.jupiter.api.Test
import org.springframework.beans.factory.annotation.Autowired
import org.springframework.boot.test.context.SpringBootTest
import org.springframework.context.annotation.Import
import org.springframework.core.env.Environment
import org.springframework.test.context.ActiveProfiles
import tools.jackson.databind.ObjectMapper
import java.time.LocalDate
import java.util.UUID
import kotlin.test.assertEquals
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue

/** The POS for each business type: grocery (barcodes, weight), pharmacy (batches, prescriptions), retail (variants, exchanges), services (bookings). */
@SpringBootTest(webEnvironment = SpringBootTest.WebEnvironment.RANDOM_PORT)
@ActiveProfiles("test")
@Import(CleanDatabase::class)
@Suppress("UNCHECKED_CAST")
class SectorsTest {
    @Autowired lateinit var env: Environment
    @Autowired lateinit var json: ObjectMapper
    @Autowired lateinit var treasury: TreasuryService

    companion object { private var prefunded = false }

    @BeforeEach
    fun prefund() {
        if (!prefunded) { treasury.recordPrefund(PrefundTransfer(100_000_000, "BANK-OPENING")); prefunded = true }
    }

    private val base get() = "http://localhost:" + env.getProperty("local.server.port")

    /** A shop of [type] with its sample catalog and an open cash drawer. */
    private fun shop(type: String, name: String): Device {
        val m = Device(base, json, "MERCHANT")
        m.signIn()
        assertEquals(200, m.post("/v1/merchant", mapOf("name" to name, "category" to type)).status)
        val me = m.get("/v1/pos/me")
        assertEquals(type, (me.body["settings"] as Map<*, *>)["businessType"])
        assertEquals(200, m.post("/v1/pos/menu/sample", emptyMap<String, Any>()).let { assertEquals(200, it.status, it.toString()); it.status })
        assertEquals(200, m.post("/v1/pos/sessions", mapOf("openingCash" to 100_000)).status)
        return m
    }

    private fun products(m: Device) = (m.get("/v1/pos/menu").body["products"] as List<Map<String, Any?>>).associateBy { it["name"] as String }

    private fun line(productId: Any?, qty: Int, vararg opts: Pair<String, String>, rx: String? = null, id: UUID = UUID.randomUUID()) =
        mapOf("id" to id, "productId" to productId, "qty" to qty, "options" to opts.map { mapOf("group" to it.first, "option" to it.second) }, "rx" to rx)

    private fun sell(m: Device, vararg lines: Map<String, Any?>): Map<String, Any?> {
        val id = UUID.randomUUID()
        val o = m.put("/v1/pos/orders/$id", mapOf("service" to "TAKEAWAY", "lines" to lines.toList()))
        assertEquals(200, o.status, o.toString())
        val paid = m.post("/v1/pos/orders/$id/payments", mapOf("id" to UUID.randomUUID(), "amount" to o.body["total"], "tendered" to o.body["total"]))
        assertEquals("PAID", paid.body["status"], paid.toString())
        return paid.body
    }

    private fun stock(m: Device) = m.get("/v1/pos/stock").list!!

    @Test
    fun `grocery sells by barcode and by weight, keeps stock in grams and flags low stock`() {
        val m = shop("GROCERY", "Fresh Market")
        val settings = m.get("/v1/pos/settings").body
        assertEquals(false, settings["useTables"]); assertEquals(false, settings["useKitchen"])
        val p = products(m)

        // A packet's barcode finds the product.
        val milk = p["Full-cream milk 1 L"]!!
        val found = m.get("/v1/pos/barcode/${milk["barcode"]}")
        assertEquals(milk["id"], (found.body["product"] as Map<*, *>)["id"]); assertNull(found.body["variantKey"])

        // 1.25 kg of tomatoes at EGP 18/kg = EGP 22.50; quantities are grams.
        val tomatoes = p["Tomatoes"]!!
        assertEquals("KG", tomatoes["unit"])
        val order = sell(m, line(tomatoes["id"], 1250), line(milk["id"], 2))
        val lines = order["lines"] as List<Map<String, Any?>>
        assertEquals(2_250L, lines[0]["total"].long()); assertEquals("KG", lines[0]["unit"])
        assertEquals(2_250L + 9_000L, order["total"].long())
        assertEquals(40_000 - 1_250, stock(m).first { it["name"] == "Tomatoes" }["qty"])

        // Only 3 kg of bananas: 3.5 kg is refused.
        val bananas = m.put("/v1/pos/orders/${UUID.randomUUID()}", mapOf("service" to "TAKEAWAY", "lines" to listOf(line(p["Bananas"]!!["id"], 3_500))))
        assertEquals(422, bananas.status); assertEquals("out_of_stock", bananas.code())

        // Receiving stock and the low-stock list.
        val low = (m.get("/v1/pos/stock/alerts").body["low"] as List<Map<String, Any?>>).map { it["name"] }
        assertTrue("Bananas" in low && "Butter 200 g" in low, low.toString())
        val received = m.post("/v1/pos/stock/receive", mapOf("productId" to p["Bananas"]!!["id"], "qty" to 20_000, "cost" to 2_500))
        assertEquals(23_000, received.body["qty"], received.toString())
        assertEquals(false, received.body["low"])
        val counted = m.post("/v1/pos/stock/adjust", mapOf("productId" to milk["id"], "qty" to 25, "reason" to "COUNT"))
        assertEquals(25, counted.body["qty"])
        val moves = m.get("/v1/pos/stock/moves?productId=${milk["id"]}").list!!.map { it["reason"] to it["qty"] }
        assertEquals(listOf("COUNT" to -3, "SALE" to -2), moves)
    }

    @Test
    fun `pharmacy sells oldest expiry first, never expired stock, by box or strip, and needs a prescription for some items`() {
        val m = shop("PHARMACY", "El Ezaby Corner")
        val p = products(m)
        val para = p["Paracetamol 500 mg"]!!

        // Batches PC2411 (6 strips, expires soonest) and PC2503 (30). A box is 3 strips.
        sell(m, line(para["id"], 2, "pack" to "box"))
        fun batches(name: String): Map<Any?, Any?> = (stock(m).first { it["name"] == name }["batches"] as List<Map<String, Any?>>).associate { it["batchNo"] to it["qty"] }
        assertEquals<Map<Any?, Any?>>(mapOf("PC2503" to 30), batches("Paracetamol 500 mg"))
        val strip = sell(m, line(para["id"], 1, "pack" to "strip"))
        assertEquals<Map<Any?, Any?>>(mapOf("PC2503" to 29), batches("Paracetamol 500 mg"))
        assertEquals(1_500L, strip["total"].long())

        // Cold and flu: 4 strips in an expired batch are not for sale, 20 are.
        val flu = p["Cold and flu tablets"]!!
        val tooMany = m.put("/v1/pos/orders/${UUID.randomUUID()}", mapOf("service" to "TAKEAWAY", "lines" to listOf(line(flu["id"], 21, "pack" to "strip"))))
        assertEquals("out_of_stock", tooMany.code(), tooMany.toString())
        val alerts = m.get("/v1/pos/stock/alerts").body
        assertTrue((alerts["expired"] as List<Map<String, Any?>>).any { it["name"] == "Cold and flu tablets" })
        assertTrue((alerts["expiring"] as List<Map<String, Any?>>).any { it["name"] == "Amlodipine 5 mg" })

        // Prescription items need the prescription reference.
        val amox = p["Amoxicillin 500 mg"]!!
        assertEquals(true, amox["needsPrescription"])
        val noRx = m.put("/v1/pos/orders/${UUID.randomUUID()}", mapOf("service" to "TAKEAWAY", "lines" to listOf(line(amox["id"], 1, "pack" to "box"))))
        assertEquals(422, noRx.status); assertEquals("prescription_required", noRx.code())
        val rx = sell(m, line(amox["id"], 1, "pack" to "box", rx = "Dr. Hassan · Rx 5521"))
        assertEquals("Dr. Hassan · Rx 5521", (rx["lines"] as List<Map<String, Any?>>)[0]["rxRef"])

        // A refunded box goes back into the batch it came from.
        val rxLine = (rx["lines"] as List<Map<String, Any?>>)[0]
        val refund = m.post("/v1/pos/orders/${rx["id"]}/refunds", mapOf("id" to UUID.randomUUID(), "lines" to listOf(mapOf("lineId" to rxLine["id"], "qty" to 1)),
            "method" to "CASH", "reason" to "Wrong strength"))
        assertEquals(200, refund.status, refund.toString())
        assertEquals<Map<Any?, Any?>>(mapOf("AX2504" to 16), batches("Amoxicillin 500 mg"))

        // Receiving a new batch needs a number and a future expiry.
        assertEquals(400, m.post("/v1/pos/stock/receive", mapOf("productId" to flu["id"], "qty" to 10)).status)
        val got = m.post("/v1/pos/stock/receive", mapOf("productId" to flu["id"], "qty" to 10, "batchNo" to "CF2611", "expiresOn" to LocalDate.now(CAIRO).plusYears(2).toString()))
        assertEquals(30, got.body["qty"], got.toString())

        // Prescription items are not offered in the customer app.
        m.put("/v1/pos/settings", m.get("/v1/pos/settings").body + mapOf("onlineOrdering" to true, "openingHours" to (1..7).associate { it.toString() to listOf("00:00", "00:00") }))
        val c = Device(base, json, "CUSTOMER").also { it.signIn() }
        val code = (m.get("/v1/merchant").body["merchant"] as Map<*, *>)["staticQrCode"]
        val shop = c.get("/v1/shops/$code").body
        assertEquals("PHARMACY", shop["category"])
        val online = ((shop["menu"] as Map<*, *>)["products"] as List<Map<String, Any?>>).map { it["name"] }
        assertTrue("Paracetamol 500 mg" in online && "Amoxicillin 500 mg" !in online)
    }

    @Test
    fun `retail keeps stock per size and colour, scans variant barcodes, and exchanges through store credit`() {
        val m = shop("RETAIL", "Cairo Threads")
        val p = products(m)
        val tee = p["Cotton T-shirt"]!!
        val variants = (tee["variants"] as List<Map<String, Any?>>).associateBy { it["key"] }
        assertEquals(12, variants.size)
        val mBlack = variants["size:m,colour:black"]!!
        val scanned = m.get("/v1/pos/barcode/${mBlack["barcode"]}")
        assertEquals("size:m,colour:black", scanned.body["variantKey"])

        // S navy has none left.
        val none = m.put("/v1/pos/orders/${UUID.randomUUID()}", mapOf("service" to "TAKEAWAY", "lines" to listOf(line(tee["id"], 1, "size" to "s", "colour" to "navy"))))
        assertEquals("out_of_stock", none.code(), none.toString())

        val sale = sell(m, line(tee["id"], 2, "size" to "m", "colour" to "black"))
        assertEquals(50_000L, sale["total"].long())
        fun left(key: String) = stock(m).first { it["name"] == "Cotton T-shirt" && it["key"] == key }["qty"]
        assertEquals(mBlack["stock"] as Int - 2, left("size:m,colour:black"))

        // Exchange one for a size L: refund to store credit, then pay the new item with the code.
        val l = (sale["lines"] as List<Map<String, Any?>>)[0]
        val back = m.post("/v1/pos/orders/${sale["id"]}/refunds", mapOf("id" to UUID.randomUUID(), "lines" to listOf(mapOf("lineId" to l["id"], "qty" to 1)),
            "method" to "CREDIT", "reason" to "Exchange for size L"))
        assertEquals(200, back.status, back.toString())
        val code = (back.body["refunds"] as List<Map<String, Any?>>)[0]["creditCode"] as String
        assertTrue(code.startsWith("CR-"))
        assertEquals(mBlack["stock"] as Int - 1, left("size:m,colour:black"))
        assertEquals(25_000L, m.get("/v1/pos/credits/$code").body["balance"].long())

        val exId = UUID.randomUUID()
        val ex = m.put("/v1/pos/orders/$exId", mapOf("service" to "TAKEAWAY", "lines" to listOf(line(tee["id"], 1, "size" to "l", "colour" to "black"))))
        assertEquals(25_000L, ex.body["total"].long())
        val paid = m.post("/v1/pos/orders/$exId/credit", mapOf("id" to UUID.randomUUID(), "code" to code.lowercase()))
        assertEquals("PAID", paid.body["status"], paid.toString())
        assertEquals(0L, m.get("/v1/pos/credits/$code").body["balance"].long())

        val session = m.get("/v1/pos/sessions/current").body["session"] as Map<*, *>
        val report = m.get("/v1/pos/sessions/${session["id"]}/report").body
        assertEquals(25_000L, report["creditSales"].long()); assertEquals(25_000L, report["creditRefunds"].long())
    }

    @Test
    fun `services take bookings from the app and at the counter, and the visit is paid after`() {
        val m = shop("SERVICES", "Fade Barbers")
        val p = products(m)
        val settings = m.get("/v1/pos/settings").body
        assertEquals(true, settings["useAppointments"])
        m.put("/v1/pos/settings", settings + mapOf("onlineOrdering" to true, "openingHours" to (1..7).associate { it.toString() to listOf("10:00", "22:00") }))
        val bookable = m.get("/v1/pos/staff").list!!.filter { it["bookable"] == true }
        assertEquals(2, bookable.size) // Karim and Youssef; the owner can switch it on in Staff

        val c = Device(base, json, "CUSTOMER").also { it.signIn(); it.put("/v1/me", mapOf("fullName" to "Omar Client")) }
        val code = (m.get("/v1/merchant").body["merchant"] as Map<*, *>)["staticQrCode"]
        val shops = c.get("/v1/shops").list!!
        assertTrue(shops.any { it["code"] == code && it["booking"] == true && it["category"] == "SERVICES" })
        val haircut = p["Haircut"]!!
        val tomorrow = LocalDate.now(CAIRO).plusDays(1)
        val slots = c.get("/v1/shops/$code/slots?productId=${haircut["id"]}&date=$tomorrow").list!!
        assertEquals(24, slots.size) // 10:00 to 21:30 every 30 minutes
        val first = slots[0]
        val karim = bookable.first { it["name"] == "Karim" }

        val id = UUID.randomUUID()
        val booked = c.post("/v1/bookings", mapOf("id" to id, "merchantCode" to code, "productId" to haircut["id"], "staffId" to karim["id"], "startsAt" to first["startsAt"]))
        assertEquals(200, booked.status, booked.toString())
        assertEquals("BOOKED", booked.body["status"]); assertEquals("Omar Client", booked.body["customerName"])
        // Karim is no longer free at 10:00; the others are.
        val after = c.get("/v1/shops/$code/slots?productId=${haircut["id"]}&date=$tomorrow").list!![0]
        assertEquals(listOf("Youssef"), (after["staff"] as List<*>).map { (it as Map<*, *>)["name"] })
        val clash = m.post("/v1/pos/appointments", mapOf("id" to UUID.randomUUID(), "staffId" to karim["id"], "productId" to p["Beard trim"]!!["id"],
            "startsAt" to first["startsAt"], "customerName" to "Walk-in"))
        assertEquals(409, clash.status)

        // At the shop: arrived, then checked out into a bill and paid.
        val day = m.get("/v1/pos/appointments?date=$tomorrow").list!!
        assertEquals(listOf(id.toString()), day.map { it["id"] })
        assertEquals("ARRIVED", m.post("/v1/pos/appointments/$id/status", mapOf("status" to "ARRIVED")).body["status"])
        val bill = m.post("/v1/pos/appointments/$id/checkout", emptyMap<String, Any>())
        assertEquals(15_000L, bill.body["total"].long(), bill.toString())
        assertEquals("Omar Client", bill.body["customerName"])
        assertEquals(bill.body["id"], m.post("/v1/pos/appointments/$id/checkout", emptyMap<String, Any>()).body["id"])
        val paid = m.post("/v1/pos/orders/${bill.body["id"]}/payments", mapOf("id" to UUID.randomUUID(), "amount" to 15_000))
        assertEquals("PAID", paid.body["status"])
        assertEquals("DONE", c.get("/v1/bookings").list!!.first()["status"])

        // A booking the customer cancels frees the time.
        val id2 = UUID.randomUUID()
        assertEquals(200, c.post("/v1/bookings", mapOf("id" to id2, "merchantCode" to code, "productId" to p["Hair colour"]!!["id"], "startsAt" to slots[4]["startsAt"])).status)
        assertEquals("CANCELLED", c.post("/v1/bookings/$id2/cancel", emptyMap<String, Any>()).body["status"])
        assertNotNull(c.get("/v1/shops/$code/slots?productId=${haircut["id"]}&date=$tomorrow").list!!.firstOrNull { it["startsAt"] == slots[4]["startsAt"] && (it["staff"] as List<*>).size == 2 })
    }
}

private fun Resp.code() = (body["error"] as Map<*, *>?)?.get("code")
