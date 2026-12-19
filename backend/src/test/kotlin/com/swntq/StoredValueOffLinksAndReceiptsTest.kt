package com.swntq

import com.sun.net.httpserver.HttpServer
import com.swntq.integrations.EtaFormat
import com.swntq.integrations.EtaReceiptService
import com.swntq.integrations.Env
import com.swntq.integrations.IntegrationConfig
import org.junit.jupiter.api.AfterEach
import org.junit.jupiter.api.Test
import org.springframework.beans.factory.annotation.Autowired
import org.springframework.boot.test.context.SpringBootTest
import org.springframework.context.annotation.Import
import org.springframework.core.env.Environment
import org.springframework.test.context.ActiveProfiles
import tools.jackson.databind.ObjectMapper
import java.math.BigDecimal
import java.net.InetSocketAddress
import java.net.URI
import java.net.http.HttpClient
import java.net.http.HttpRequest
import java.net.http.HttpResponse
import java.util.UUID
import java.util.concurrent.CopyOnWriteArrayList
import kotlin.test.assertEquals
import kotlin.test.assertNotNull
import kotlin.test.assertTrue

/**
 * Payment links paid from the Egypt Post account, and ETA e-receipts for POS sales and refunds against a stand-in ETA.
 * Shares StoredValueOffTest's Spring context (same properties) and, like it, runs after the classes whose settlement
 * checks read every payment of the day.
 */
@SpringBootTest(webEnvironment = SpringBootTest.WebEnvironment.RANDOM_PORT, properties = ["swntq.features.stored-value=false"])
@ActiveProfiles("test")
@Import(CleanDatabase::class)
class StoredValueOffLinksAndReceiptsTest {
    @Autowired lateinit var env: Environment
    @Autowired lateinit var json: ObjectMapper
    @Autowired lateinit var receipts: EtaReceiptService

    private val base get() = "http://localhost:" + env.getProperty("local.server.port")
    private fun nationalId() = "2900101" + (1_000_000 + kotlin.random.Random.nextInt(8_999_999)).toString()
    private fun err(r: Resp) = (r.body["error"] as Map<*, *>)["code"]

    private var eta: HttpServer? = null
    @AfterEach fun stop() { eta?.stop(0) }

    @Test
    fun `a payment link is paid once from the Egypt Post account`() {
        val m = Device(base, json, "MERCHANT")
        assertEquals(200, m.signIn().status)
        assertEquals(200, m.post("/v1/merchant", mapOf("name" to "Pharmacy Nour", "category" to "PHARMACY")).status)

        assertEquals("invalid_expiry", err(m.post("/v1/merchant/payment-links", mapOf("amount" to 1_000, "expiresInHours" to 0))))
        val link = m.post("/v1/merchant/payment-links", mapOf("amount" to 12_550, "note" to "Order 77, home delivery", "customerPhone" to "010 1234 5678"))
        assertEquals(200, link.status, link.toString())
        val url = link.body["url"] as String
        assertTrue(url.startsWith("https://pay.swntq.com/l/"))
        assertTrue((link.body["shareText"] as String).contains("EGP 125.50"))
        assertEquals("01012345678", link.body["customerPhone"])

        // Anyone with the link sees who asks and how much, without signing in.
        val code = url.substringAfterLast('/')
        val preview = HttpClient.newHttpClient().send(HttpRequest.newBuilder(URI("$base/v1/links/$code")).GET().build(), HttpResponse.BodyHandlers.ofString())
        assertEquals(200, preview.statusCode())
        assertTrue(preview.body().contains("Pharmacy Nour"))

        val c = Device(base, json, "CUSTOMER")
        assertEquals(200, c.signIn().status)
        c.put("/v1/me", mapOf("fullName" to "Mona Customer"))
        c.put("/v1/auth/pin", mapOf("pin" to "482913"))
        assertEquals("ACTIVE", c.post("/v1/egypt-post/link", mapOf("nationalId" to nationalId(), "accountNumber" to "6000700090")).body["mandateStatus"])

        val payee = c.post("/v1/qr/resolve", mapOf("qr" to url))
        assertEquals(200, payee.status, payee.toString())
        assertEquals(12_550L, payee.body["amount"].long())
        val paid = c.signedPost("/v1/payments", mapOf("intentId" to payee.body["intentId"], "pin" to "482913"))
        assertEquals(200, paid.status, paid.toString())
        assertEquals("EGYPT_POST_ACCOUNT", paid.body["source"])

        val after = m.get("/v1/merchant/payment-links/${link.body["id"]}").body
        assertEquals("PAID", after["status"]); assertEquals("Mona Customer", after["payerName"])
        assertEquals("intent_not_payable", err(c.post("/v1/qr/resolve", mapOf("qr" to url))))
        assertEquals("intent_not_payable", err(c.signedPost("/v1/payments", mapOf("intentId" to payee.body["intentId"], "pin" to "482913"))))

        // A cancelled link cannot be paid.
        val other = m.post("/v1/merchant/payment-links", mapOf("amount" to 5_000)).body
        assertEquals("CANCELLED", m.delete("/v1/merchant/payment-links/${other["id"]}").body["status"])
        assertEquals("intent_not_payable", err(c.post("/v1/qr/resolve", mapOf("qr" to other["url"]))))
        assertEquals(2, m.get("/v1/merchant/payment-links").list!!.size)
    }

    @Test
    fun `each POS sale and refund becomes a chained ETA e-receipt`() {
        // A stand-in for ETA: issues a token and accepts every receipt.
        val sent = CopyOnWriteArrayList<String>()
        val server = HttpServer.create(InetSocketAddress("127.0.0.1", 0), 0).also { eta = it }
        server.createContext("/connect/token") { ex ->
            val ok = ex.requestHeaders.getFirst("posserial") == "POS-001" && ex.requestHeaders.getFirst("presharedkey") == "psk-1234"
            val b = (if (ok) """{"access_token":"t-1","expires_in":3600}""" else "{}").toByteArray()
            ex.sendResponseHeaders(if (ok) 200 else 400, b.size.toLong()); ex.responseBody.use { it.write(b) }
        }
        server.createContext("/api/v1/receiptsubmissions") { ex ->
            val body = ex.requestBody.readAllBytes().decodeToString()
            sent += body
            val docs = json.readTree(body).path("receipts")
            val accepted = docs.joinToString(",") { """{"uuid":"${it.path("header").path("uuid").asString()}","longId":"L","receiptNumber":"${it.path("header").path("receiptNumber").asString()}"}""" }
            val b = """{"submissionUUID":"S-1","acceptedDocuments":[$accepted],"rejectedDocuments":[]}""".toByteArray()
            ex.sendResponseHeaders(202, b.size.toLong()); ex.responseBody.use { it.write(b) }
        }
        server.start()
        val url = "http://127.0.0.1:${server.address.port}"
        val cfg = IntegrationConfig("eta-ereceipt", Env.SANDBOX, true,
            mapOf("identityUrl" to url, "apiUrl" to url, "portalUrl" to "https://preprod.invoicing.eta.gov.eg")) { emptyList() }

        val m = Device(base, json, "MERCHANT")
        m.signIn()
        assertEquals(200, m.post("/v1/merchant", mapOf("name" to "Cafe Riche", "category" to "CAFE")).status)
        @Suppress("UNCHECKED_CAST") val owner = m.get("/v1/pos/me").body["staff"] as Map<String, Any?>
        assertEquals(200, m.put("/v1/pos/staff/${owner["id"]}", mapOf("pin" to "2580", "name" to "Riche")).status)
        assertEquals(200, m.post("/v1/pos/menu/sample", emptyMap<String, Any>()).status)
        @Suppress("UNCHECKED_CAST")
        val products = (m.get("/v1/pos/menu").body["products"] as List<Map<String, Any?>>).filter { (it["options"] as List<*>).isEmpty() }

        val profile = mapOf("enabled" to true, "rin" to "123456789", "tradeName" to "Cafe Riche", "governate" to "Cairo",
            "regionCity" to "Downtown", "street" to "Talaat Harb", "buildingNumber" to "29", "activityCode" to "5610",
            "deviceSerial" to "POS-001", "defaultItemCode" to "EG-123456789-1001", "clientId" to "client-1")
        assertEquals("invalid_eta_profile", err(m.put("/v1/merchant/eta", profile)))           // no secrets yet
        assertEquals("invalid_eta_profile", err(m.put("/v1/merchant/eta", profile + ("rin" to "12"))))
        val saved = m.put("/v1/merchant/eta", profile + mapOf("clientSecret" to "secret-123", "preSharedKey" to "psk-1234"))
        assertEquals(200, saved.status, saved.toString())
        assertEquals(true, saved.body["hasClientSecret"]); assertEquals(null, saved.body["clientSecret"])

        assertEquals(200, m.post("/v1/pos/sessions", mapOf("openingCash" to 50_000)).status)
        fun sell(qty: Int): Pair<UUID, Map<String, Any?>> {
            val id = UUID.randomUUID()
            val lines = products.take(2).map { mapOf("id" to UUID.randomUUID(), "productId" to it["id"], "qty" to qty) }
            val o = m.put("/v1/pos/orders/$id", mapOf("service" to "TAKEAWAY", "lines" to lines, "discountBps" to 0))
            assertEquals(200, o.status, o.toString())
            val paid = m.post("/v1/pos/orders/$id/payments", mapOf("id" to UUID.randomUUID(), "amount" to o.body["total"]))
            assertEquals("PAID", paid.body["status"], paid.toString())
            return id to paid.body
        }
        val (first, firstOrder) = sell(1)
        val (second, _) = sell(3)
        assertEquals("QUEUED", (m.get("/v1/pos/orders/$first").body["eReceipt"] as Map<*, *>)["status"])

        receipts.run(cfg)
        val r1 = m.get("/v1/pos/orders/$first").body["eReceipt"] as Map<*, *>
        assertEquals("SUBMITTED", r1["status"], r1.toString())
        assertTrue((r1["shareUrl"] as String).startsWith("https://preprod.invoicing.eta.gov.eg/receipts/search/${r1["uuid"]}/share/"))
        assertTrue((r1["shareUrl"] as String).endsWith("IssuerRIN:123456789"))

        @Suppress("UNCHECKED_CAST")
        val docs = sent.flatMap { json.readValue(it, Map::class.java)["receipts"] as List<Map<String, Any?>> }
        assertEquals(2, docs.size)
        val h1 = docs[0]["header"] as Map<*, *>; val h2 = docs[1]["header"] as Map<*, *>
        assertEquals("", h1["previousUUID"])
        assertEquals(h1["uuid"], h2["previousUUID"])                                    // the chain
        // The UUID is the hash of exactly what was sent, with the uuid left empty.
        val exact = tools.jackson.databind.json.JsonMapper.builder()
            .enable(tools.jackson.databind.DeserializationFeature.USE_BIG_DECIMAL_FOR_FLOATS).build()
        @Suppress("UNCHECKED_CAST")
        val asSent = (exact.readValue(sent[0], LinkedHashMap::class.java)["receipts"] as List<Map<String, Any?>>)[0]
        assertEquals(h1["uuid"], EtaFormat.uuid(asSent))
        // ETA's arithmetic adds up, and matches what the customer paid to the piastre.
        val items = docs[0]["itemData"] as List<Map<String, Any?>>
        val total = BigDecimal(docs[0]["totalAmount"].toString())
        assertEquals(0, items.sumOf { BigDecimal(it["total"].toString()) }.compareTo(total))
        assertTrue((total - BigDecimal.valueOf(firstOrder["total"].long(), 2)).abs() <= BigDecimal("0.01"))

        // A refund becomes a return receipt that points at the sale.
        val refund = m.post("/v1/pos/orders/$second/refunds", mapOf("id" to UUID.randomUUID(), "amount" to 1_000, "method" to "CASH",
            "reason" to "Spilled", "approval" to mapOf("staffId" to owner["id"], "pin" to "2580")))
        assertEquals(200, refund.status, refund.toString())
        receipts.run(cfg)
        @Suppress("UNCHECKED_CAST")
        val ret = (json.readValue(sent.last(), Map::class.java)["receipts"] as List<Map<String, Any?>>).single()
        assertEquals("r", (ret["documentType"] as Map<*, *>)["receiptType"])
        assertEquals(h2["uuid"], (ret["header"] as Map<*, *>)["referenceUUID"])
        assertEquals(h2["uuid"], (ret["header"] as Map<*, *>)["previousUUID"])
        val list = m.get("/v1/merchant/eta/receipts").list!!
        assertEquals(3, list.size); assertTrue(list.all { it["status"] == "SUBMITTED" })
        assertEquals(3, (m.get("/v1/merchant/eta").body["counts"] as Map<*, *>)["SUBMITTED"].long().toInt())

        // Sending again changes nothing.
        receipts.run(cfg)
        assertEquals(2, sent.size)
        assertNotNull(r1["receiptNumber"])
    }
}
