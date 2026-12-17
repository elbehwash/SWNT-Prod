package com.swntq

import com.swntq.calendar.WorkingDays
import com.swntq.ledger.LedgerService
import com.swntq.pos.OrderService
import com.swntq.pos.Pricing
import com.swntq.pos.PosSettings
import com.swntq.settlement.SettlementService
import com.swntq.treasury.PrefundTransfer
import com.swntq.treasury.TreasuryService
import org.junit.jupiter.api.BeforeEach
import org.junit.jupiter.api.Test
import org.springframework.beans.factory.annotation.Autowired
import org.springframework.boot.test.context.SpringBootTest
import org.springframework.context.annotation.Import
import org.springframework.core.env.Environment
import org.springframework.jdbc.core.simple.JdbcClient
import org.springframework.test.context.ActiveProfiles
import tools.jackson.databind.ObjectMapper
import java.time.Instant
import java.time.LocalDate
import java.time.ZoneId
import java.util.UUID
import kotlin.test.assertEquals
import kotlin.test.assertNotNull
import kotlin.test.assertTrue

/** The point of sale over real HTTP: menu, tables, staff, sessions, orders, kitchen, payments, refunds, online orders, audit. */
@SpringBootTest(webEnvironment = SpringBootTest.WebEnvironment.RANDOM_PORT)
@ActiveProfiles("test")
@Import(CleanDatabase::class)
class PosFlowTest {
    @Autowired lateinit var env: Environment
    @Autowired lateinit var json: ObjectMapper
    @Autowired lateinit var jdbc: JdbcClient
    @Autowired lateinit var orders: OrderService
    @Autowired lateinit var settlement: SettlementService
    @Autowired lateinit var treasury: TreasuryService
    @Autowired lateinit var ledger: LedgerService
    @Autowired lateinit var days: WorkingDays

    companion object { private var prefunded = false }

    @BeforeEach
    fun prefund() {
        if (!prefunded) { treasury.recordPrefund(PrefundTransfer(100_000_000, "BANK-OPENING")); prefunded = true }
    }

    private val base get() = "http://localhost:" + env.getProperty("local.server.port")

    private fun customer(cash: Long): Device {
        val c = Device(base, json, "CUSTOMER")
        c.signIn()
        c.put("/v1/me", mapOf("fullName" to "Mona Customer"))
        c.put("/v1/auth/pin", mapOf("pin" to "482913"))
        if (cash > 0) assertEquals("ACCEPTED", c.post("/v1/dev/post-office/cash", mapOf("amount" to cash)).body["status"])
        return c
    }

    /** A restaurant with the sample menu and floor plan; the owner has POS PIN 2580. */
    private fun restaurant(): Device {
        val m = Device(base, json, "MERCHANT")
        m.signIn()
        assertEquals(200, m.post("/v1/merchant", mapOf("name" to "Abou Tarek Grill", "category" to "RESTAURANT")).status)
        val me = m.get("/v1/pos/me")
        assertEquals(200, me.status, me.toString())
        @Suppress("UNCHECKED_CAST") val owner = me.body["staff"] as Map<String, Any?>
        assertEquals("OWNER", owner["role"])
        assertEquals(200, m.put("/v1/pos/staff/${owner["id"]}", mapOf("pin" to "2580", "name" to "Tarek")).status)
        val menu = m.post("/v1/pos/menu/sample", emptyMap<String, Any>())
        assertEquals(200, menu.status, menu.toString())
        return m
    }

    @Suppress("UNCHECKED_CAST")
    private fun products(m: Device) = (m.get("/v1/pos/menu").body["products"] as List<Map<String, Any?>>).associateBy { it["name"] as String }

    @Suppress("UNCHECKED_CAST")
    private fun tables(m: Device) = (m.get("/v1/pos/floors").list!!.flatMap { it["tables"] as List<Map<String, Any?>> }).associateBy { it["name"] as String }

    private fun staff(m: Device, name: String, role: String, pin: String): Device {
        val s = m.post("/v1/pos/staff", mapOf("name" to name, "role" to role, "pin" to pin))
        assertEquals(200, s.status, s.toString())
        val unlocked = m.post("/v1/pos/staff/unlock", mapOf("staffId" to s.body["id"], "pin" to pin))
        assertEquals(200, unlocked.status, unlocked.toString())
        // Same merchant session, different staff on the device.
        return Device(base, json, "MERCHANT").also { it.token = m.token; it.headers["X-Staff-Token"] = unlocked.body["token"] as String; it.headers["X-Staff-Id"] = s.body["id"] as String }
    }

    private fun line(productId: Any?, qty: Int, vararg opts: Pair<String, String>, id: UUID = UUID.randomUUID(), discountBps: Int = 0) =
        mapOf("id" to id, "productId" to productId, "qty" to qty, "options" to opts.map { mapOf("group" to it.first, "option" to it.second) }, "discountBps" to discountBps)

    private fun ownerId(m: Device) = (m.get("/v1/pos/staff").list!!.first { it["role"] == "OWNER" })["id"]

    @Test
    fun `pricing follows the documented rules`() {
        val incl = PosSettings(pricesIncludeTax = true, taxBps = 1400, serviceBps = 1200)
        val t = Pricing.totals(listOf(11_400, 5_700), 1000, true, incl)
        assertEquals(17_100, t.subtotal); assertEquals(1_710, t.discount); assertEquals(1_847, t.serviceCharge)
        assertEquals(17_237, t.total); assertEquals(2_117, t.tax)
        val excl = Pricing.totals(listOf(10_000), 0, false, PosSettings(pricesIncludeTax = false, taxBps = 1400))
        assertEquals(1_400, excl.tax); assertEquals(11_400, excl.total)
        assertEquals(listOf(3_334L, 3_333L, 3_333L), Pricing.splitEvenly(10_000, 3))
        assertEquals(19_000, Pricing.lineTotal(9_500, 2, 0)); assertEquals(17_100, Pricing.lineTotal(9_500, 2, 1000))
    }

    @Test
    fun `dine-in order with options, kitchen, void approval, split bill, cash and QR payments, refunds and the Z report`() {
        val m = restaurant()
        val p = products(m)
        val t = tables(m)
        val cashier = staff(m, "Salma", "CASHIER", "4826")
        val waiter = staff(m, "Hany", "WAITER", "7391")

        // Staff without a session cannot take cash; sessions belong to one cashier (PAY-02).
        assertEquals(403, waiter.post("/v1/pos/sessions", mapOf("openingCash" to 0)).status)
        val session = cashier.post("/v1/pos/sessions", mapOf("openingCash" to 50_000))
        assertEquals(200, session.status, session.toString())

        // The waiter takes table 3: a large tawook with options, 2 koshari, mint tea.
        val orderId = UUID.randomUUID()
        val tawook = UUID.randomUUID()
        val noSize = waiter.put("/v1/pos/orders/$orderId", mapOf("service" to "DINE_IN", "tableId" to t["3"]!!["id"], "guests" to 3,
            "lines" to listOf(line(p["Chicken shish tawook"]!!["id"], 1, id = tawook))))
        assertEquals("options_required", (noSize.body["error"] as Map<*, *>)["code"])
        val lines = listOf(
            line(p["Chicken shish tawook"]!!["id"], 1, "size" to "l", id = tawook),
            line(p["Koshari"]!!["id"], 2, "size" to "r"),
            line(p["Mint tea"]!!["id"], 1, "sugar" to "med"),
        )
        val order = waiter.put("/v1/pos/orders/$orderId", mapOf("service" to "DINE_IN", "tableId" to t["3"]!!["id"], "guests" to 3, "lines" to lines))
        assertEquals(200, order.status, order.toString())
        assertEquals(22_500L + 13_000 + 2_500, order.body["total"].long())   // prices include VAT, no service charge
        assertEquals("DRAFT", order.body["status"])
        // Same body again: nothing changes (offline replay is safe).
        assertEquals(38_000L, waiter.put("/v1/pos/orders/$orderId", mapOf("service" to "DINE_IN", "tableId" to t["3"]!!["id"], "lines" to lines)).body["total"].long())

        // The floor shows table 3 busy.
        assertEquals(orderId.toString(), tables(m)["3"]!!["openOrderId"])

        // Send to the kitchen: one ticket for the kitchen, one for the bar.
        val sent = waiter.post("/v1/pos/orders/$orderId/send", emptyMap<String, Any>())
        assertEquals("OPEN", sent.body["status"])
        val tickets = m.get("/v1/pos/kitchen").list!!
        assertEquals(setOf("KITCHEN", "BAR"), tickets.map { it["station"] }.toSet())
        val kitchenTicket = tickets.first { it["station"] == "KITCHEN" }
        assertEquals(200, m.post("/v1/pos/kitchen/${kitchenTicket["id"]}", mapOf("status" to "PREPARING")).status)

        // A 15% discount needs a manager; the waiter cannot give it alone (ID-07).
        val discounted = lines.map { if (it["id"] == tawook) it + ("discountBps" to 1500) else it }
        val denied = waiter.put("/v1/pos/orders/$orderId", mapOf("service" to "DINE_IN", "lines" to discounted))
        assertEquals("approval_required", (denied.body["error"] as Map<*, *>)["code"])
        val approved = waiter.put("/v1/pos/orders/$orderId", mapOf("service" to "DINE_IN", "lines" to discounted,
            "approval" to mapOf("staffId" to ownerId(m), "pin" to "2580")))
        assertEquals(200, approved.status, approved.toString())
        assertEquals(38_000L - 3_375, approved.body["total"].long())

        // Removing the tea after it was sent is a void: needs approval and tells the bar.
        val withoutTea = discounted.take(2)
        assertEquals(403, waiter.put("/v1/pos/orders/$orderId", mapOf("service" to "DINE_IN", "lines" to withoutTea)).status)
        val voided = waiter.put("/v1/pos/orders/$orderId", mapOf("service" to "DINE_IN", "lines" to withoutTea,
            "approval" to mapOf("staffId" to ownerId(m), "pin" to "2580")))
        assertEquals(200, voided.status, voided.toString())
        @Suppress("UNCHECKED_CAST") val vLines = voided.body["lines"] as List<Map<String, Any?>>
        assertTrue(vLines.any { it["voided"] == true && (it["name"] as String).startsWith("Mint tea") })
        assertEquals(32_125L, voided.body["total"].long())
        assertTrue(m.get("/v1/pos/kitchen?station=BAR").list!!.any { tk -> (tk["lines"] as List<*>).any { (it as Map<*, *>)["qty"] == -1 } })

        // Split: the second koshari goes on its own bill.
        val koshariLine = vLines.first { (it["name"] as String).startsWith("Koshari") }
        val splitId = UUID.randomUUID()
        val split = cashier.post("/v1/pos/orders/$orderId/split", mapOf("newOrderId" to splitId, "lines" to listOf(mapOf("lineId" to koshariLine["id"], "qty" to 1))))
        assertEquals(200, split.status, split.toString())
        assertEquals(6_500L, split.body["total"].long())
        assertEquals(25_625L, cashier.get("/v1/pos/orders/$orderId").body["total"].long())

        // The split bill is paid in cash: 100 handed over, 35 change. Receipt number 1.
        val cashPay = cashier.post("/v1/pos/orders/$splitId/payments", mapOf("id" to UUID.randomUUID(), "amount" to 6_500, "tendered" to 10_000))
        assertEquals(200, cashPay.status, cashPay.toString())
        assertEquals("PAID", cashPay.body["status"]); assertEquals(1L, cashPay.body["receiptNo"].long())
        assertEquals(3_500L, ((cashPay.body["payments"] as List<*>)[0] as Map<*, *>)["change"].long())

        // The main bill: half cash, half by QR from the customer app (equal split between two guests).
        val (half1, half2) = Pricing.splitEvenly(25_625, 2)
        val payKey = UUID.randomUUID()
        assertEquals(200, cashier.post("/v1/pos/orders/$orderId/payments", mapOf("id" to payKey, "amount" to half1)).status)
        assertEquals(200, cashier.post("/v1/pos/orders/$orderId/payments", mapOf("id" to payKey, "amount" to half1)).status) // retry: once
        val qr = cashier.post("/v1/pos/orders/$orderId/qr", emptyMap<String, Any>())
        assertEquals(half2, qr.body["amount"].long())
        val c = customer(100_000)
        val paid = c.signedPost("/v1/payments", mapOf("intentId" to qr.body["intentId"], "pin" to "482913"))
        assertEquals(200, paid.status, paid.toString())
        val done = cashier.get("/v1/pos/orders/$orderId")
        assertEquals("PAID", done.body["status"]); assertEquals(2L, done.body["receiptNo"].long())
        assertEquals(null, tables(m)["3"]!!["openOrderId"])   // table is free again

        // Refund the tawook by SWNTQ: the waiter cannot, the cashier can with the owner's PIN.
        @Suppress("UNCHECKED_CAST") val tawookLine = (done.body["lines"] as List<Map<String, Any?>>).first { it["id"] == tawook.toString() }
        val refundBody = mapOf("id" to UUID.randomUUID(), "lines" to listOf(mapOf("lineId" to tawookLine["id"], "qty" to 1)), "method" to "SWNTQ", "reason" to "Too salty")
        assertEquals(403, waiter.post("/v1/pos/orders/$orderId/refunds", refundBody).status)
        val tooBig = cashier.post("/v1/pos/orders/$orderId/refunds", refundBody + ("approval" to mapOf("staffId" to ownerId(m), "pin" to "2580")))
        assertEquals("refund_method", (tooBig.body["error"] as Map<*, *>)["code"])   // tawook 19,125 > 12,812 paid by SWNTQ
        val walletBefore = c.get("/v1/wallet").body["balance"].long()
        val r1 = cashier.post("/v1/pos/orders/$orderId/refunds", mapOf("id" to UUID.randomUUID(), "amount" to 5_000, "method" to "SWNTQ",
            "reason" to "Late food", "approval" to mapOf("staffId" to ownerId(m), "pin" to "2580")))
        assertEquals(200, r1.status, r1.toString())
        assertEquals(walletBefore + 5_000, c.get("/v1/wallet").body["balance"].long())
        val r2 = cashier.post("/v1/pos/orders/$orderId/refunds", refundBody + ("method" to "CASH") + ("approval" to mapOf("staffId" to ownerId(m), "pin" to "2580")))
        assertEquals(200, r2.status, r2.toString())
        assertEquals(5_000L + 19_125, r2.body["refunded"].long())
        assertEquals(2L, ((r2.body["refunds"] as List<*>)[1] as Map<*, *>)["creditNoteNo"].long())

        // Cash out needs a manager; then the cashier closes with a count that is EGP 10 short and must explain it.
        val sessionId = session.body["id"]
        assertEquals(403, cashier.post("/v1/pos/sessions/$sessionId/cash", mapOf("kind" to "OUT", "amount" to 2_000, "reason" to "Ice")).status)
        assertEquals(200, cashier.post("/v1/pos/sessions/$sessionId/cash", mapOf("kind" to "OUT", "amount" to 2_000, "reason" to "Ice",
            "approval" to mapOf("staffId" to ownerId(m), "pin" to "2580"))).status)
        val x = cashier.get("/v1/pos/sessions/$sessionId/report")
        assertEquals("X", x.body["kind"])
        val expected = 50_000L + 6_500 + half1 - 19_125 - 2_000
        assertEquals(expected, x.body["expectedCash"].long())
        assertEquals(half2, x.body["swntqSales"].long())
        assertEquals("note_required", (cashier.post("/v1/pos/sessions/$sessionId/close", mapOf("countedCash" to expected - 1_000)).body["error"] as Map<*, *>)["code"])
        val z = cashier.post("/v1/pos/sessions/$sessionId/close", mapOf("countedCash" to expected - 1_000, "note" to "Gave wrong change"))
        assertEquals(200, z.status, z.toString())
        assertEquals("Z", z.body["kind"]); assertEquals(-1_000L, (z.body["session"] as Map<*, *>)["difference"].long())
        assertEquals(2, (z.body["orders"] as Number).toInt())

        // Audit trail: every step, hash chain intact, rows cannot be edited.
        @Suppress("UNCHECKED_CAST") val actions = m.get("/v1/pos/audit?limit=500").list!!.map { it["action"] }
        for (a in listOf("ORDER_OPENED", "SENT_TO_KITCHEN", "APPROVAL", "LINE_VOIDED", "ORDER_SPLIT", "PAYMENT_CASH", "PAYMENT_SWNTQ", "ORDER_PAID", "REFUND", "CASH_OUT", "SESSION_CLOSED")) {
            assertTrue(a in actions, "missing $a in $actions")
        }
        assertEquals(true, m.get("/v1/pos/audit/verify").body["intact"])
        val tamper = runCatching { jdbc.sql("UPDATE pos_audit SET action = 'X'").update() }
        assertTrue(tamper.isFailure)

        // Sales report for today.
        val today = LocalDate.now(ZoneId.of("Africa/Cairo")).minusDays(if (java.time.LocalTime.now(ZoneId.of("Africa/Cairo")).hour < 4) 1 else 0)
        val sales = m.get("/v1/pos/reports/sales?from=$today&to=$today")
        assertEquals(2L, (sales.body["totals"] as Map<*, *>)["orders"].long())

        // Settlement still balances with a wallet refund taken from the pending balance.
        settlement.settleMerchants(days.businessDate(Instant.now()))
        val (d, cr) = ledger.trialBalance()
        assertEquals(d, cr)
    }

    @Test
    fun `online order from the customer app is paid, accepted or rejected with a refund, and lapses if not accepted`() {
        val m = restaurant()
        val p = products(m)
        val allDay = (1..7).associate { it.toString() to listOf("00:00", "00:00") }
        val s = m.put("/v1/pos/settings", mapOf("onlineOrdering" to true, "openingHours" to allDay, "acceptMinutes" to 5, "taxBps" to 1400, "pricesIncludeTax" to true))
        assertEquals(200, s.status, s.toString())
        val shopCode = (m.get("/v1/merchant").body["merchant"] as Map<*, *>)["staticQrCode"]

        val c = customer(200_000)
        assertTrue(c.get("/v1/shops").list!!.any { it["code"] == shopCode && it["open"] == true })
        val shop = c.get("/v1/shops/$shopCode")
        assertEquals("Abou Tarek Grill", shop.body["name"])

        // Place and pay: OL-08 the same order id twice is one order.
        val id = UUID.randomUUID()
        val body = mapOf("id" to id, "merchantCode" to shopCode, "lines" to listOf(line(p["Kofta sandwich"]!!["id"], 2, "extras" to "cheese")))
        val placed = c.post("/v1/orders", body)
        assertEquals(200, placed.status, placed.toString())
        assertEquals("PLACED", placed.body["status"]); assertEquals(21_000L, placed.body["total"].long())
        assertEquals(placed.body["number"], c.post("/v1/orders", body).body["number"])
        assertEquals(200, c.signedPost("/v1/payments", mapOf("intentId" to placed.body["intentId"], "pin" to "482913")).status)
        assertEquals("SUBMITTED", c.get("/v1/orders/$id").body["status"])

        // The shop accepts: kitchen ticket, receipt; the customer can no longer cancel (OL-09).
        val accepted = m.post("/v1/pos/orders/$id/accept", emptyMap<String, Any>())
        assertEquals("PAID", accepted.body["status"], accepted.toString())
        assertNotNull(accepted.body["receiptNo"])
        assertEquals("order_in_progress", (c.post("/v1/orders/$id/cancel", emptyMap<String, Any>()).body["error"] as Map<*, *>)["code"])
        assertTrue(m.get("/v1/pos/kitchen").list!!.any { it["orderId"] == id.toString() && it["channel"] == "ONLINE" })

        // A second order is rejected: money back to the wallet.
        val before = c.get("/v1/wallet").body["balance"].long()
        val id2 = UUID.randomUUID()
        val o2 = c.post("/v1/orders", mapOf("id" to id2, "merchantCode" to shopCode, "lines" to listOf(line(p["Basbousa"]!!["id"], 1))))
        c.signedPost("/v1/payments", mapOf("intentId" to o2.body["intentId"], "pin" to "482913"))
        assertEquals(before - 5_000, c.get("/v1/wallet").body["balance"].long())
        assertEquals("REJECTED", m.post("/v1/pos/orders/$id2/reject", mapOf("reason" to "Out of basbousa")).body["status"])
        assertEquals(before, c.get("/v1/wallet").body["balance"].long())

        // A third is not accepted in time (OL-02): expired and refunded.
        val id3 = UUID.randomUUID()
        val o3 = c.post("/v1/orders", mapOf("id" to id3, "merchantCode" to shopCode, "lines" to listOf(line(p["Om Ali"]!!["id"], 1))))
        c.signedPost("/v1/payments", mapOf("intentId" to o3.body["intentId"], "pin" to "482913"))
        jdbc.sql("UPDATE pos_order SET accept_by = now() - interval '1 minute' WHERE id = ?").param(id3).update()
        orders.expireOnlineOrders()
        assertEquals("EXPIRED", c.get("/v1/orders/$id3").body["status"])
        assertEquals(before, c.get("/v1/wallet").body["balance"].long())

        // A table QR places a dine-in order on that table.
        val tableQr = tables(m)["5"]!!["qr"]
        assertEquals("5", c.post("/v1/shops/table", mapOf("qr" to tableQr)).body["tableName"])
        val dine = c.post("/v1/orders", mapOf("id" to UUID.randomUUID(), "tableQr" to tableQr, "lines" to listOf(line(p["Koshari"]!!["id"], 1, "size" to "l"))))
        assertEquals("DINE_IN", dine.body["service"]); assertEquals("5", dine.body["tableName"])

        // Closed shop (OL-03): no orders.
        m.put("/v1/pos/settings", mapOf("onlineOrdering" to true, "openingHours" to emptyMap<String, Any>()))
        assertEquals("shop_closed", (c.post("/v1/orders", body + ("id" to UUID.randomUUID())).body["error"] as Map<*, *>)["code"])
        assertEquals(c.get("/v1/orders").list!!.size, 4)
    }

    @Test
    fun `staff roles, PIN lockout, sold out and stock`() {
        val m = restaurant()
        val p = products(m)
        val cashier = staff(m, "Omar", "CASHIER", "1357")
        // Cashiers cannot change the menu or add staff.
        assertEquals(403, cashier.post("/v1/pos/products", mapOf("name" to "X", "price" to 100)).status)
        assertEquals(403, cashier.post("/v1/pos/staff", mapOf("name" to "Y", "role" to "WAITER", "pin" to "8642")).status)
        // Wrong PINs lock the staff member for 15 minutes.
        val omarId = cashier.headers["X-Staff-Id"]
        repeat(5) { assertEquals(403, m.post("/v1/pos/staff/unlock", mapOf("staffId" to omarId, "pin" to "0000")).status) }
        assertEquals("pin_locked", (m.post("/v1/pos/staff/unlock", mapOf("staffId" to omarId, "pin" to "1357")).body["error"] as Map<*, *>)["code"])

        // Sold out: the cashier flips it, nobody can add it.
        val om = p["Om Ali"]!!
        assertEquals(false, cashier.post("/v1/pos/products/${om["id"]}/availability", mapOf("available" to false)).body["available"])
        val o = m.put("/v1/pos/orders/${UUID.randomUUID()}", mapOf("service" to "TAKEAWAY", "lines" to listOf(line(om["id"], 1))))
        assertEquals("product_unavailable", (o.body["error"] as Map<*, *>)["code"])

        // Stock: 48 bottles of water; an order holding 48 blocks a second one (INV-03).
        val water = p["Mineral water"]!!
        val first = UUID.randomUUID()
        assertEquals(200, m.put("/v1/pos/orders/$first", mapOf("service" to "TAKEAWAY", "lines" to listOf(line(water["id"], 48)))).status)
        assertEquals("out_of_stock", (m.put("/v1/pos/orders/${UUID.randomUUID()}", mapOf("service" to "TAKEAWAY", "lines" to listOf(line(water["id"], 1)))).body["error"] as Map<*, *>)["code"])
        m.post("/v1/pos/sessions", mapOf("openingCash" to 0))
        assertEquals("PAID", m.post("/v1/pos/orders/$first/payments", mapOf("id" to UUID.randomUUID(), "amount" to 72_000)).body["status"])
        assertEquals(0, (products(m)["Mineral water"]!!["stockQty"] as Number).toInt())
    }
}
