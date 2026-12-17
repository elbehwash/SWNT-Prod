package com.swntq

import com.swntq.calendar.WorkingDays
import com.swntq.partner.EgyptPostPartnerController
import com.swntq.rails.MockEgyptPostGateway
import com.swntq.settlement.SettlementService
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
import java.net.URI
import java.net.http.HttpClient
import java.net.http.HttpRequest
import java.net.http.HttpResponse
import java.time.Instant
import java.util.UUID
import kotlin.test.assertEquals
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue

/** The MVP loop over real HTTP, following the Egypt Post contract flows, with the mock Egypt Post. */
@SpringBootTest(webEnvironment = SpringBootTest.WebEnvironment.RANDOM_PORT)
@ActiveProfiles("test")
@Import(CleanDatabase::class)
class PaymentFlowTest {
    @Autowired lateinit var env: Environment
    @Autowired lateinit var json: ObjectMapper
    @Autowired lateinit var settlement: SettlementService
    @Autowired lateinit var treasury: TreasuryService
    @Autowired lateinit var days: WorkingDays
    @Autowired lateinit var mock: MockEgyptPostGateway

    companion object {
        private var prefunded = false
        private const val HMAC = "test-egypt-post-hmac-secret-0123456789abcdef"
    }

    @BeforeEach
    fun prefund() {
        // The mock Egypt Post account opens with EGP 1,000,000; record the matching bank-to-Egypt-Post transfer once.
        if (!prefunded) { treasury.recordPrefund(PrefundTransfer(100_000_000, "BANK-OPENING")); prefunded = true }
    }

    private val base get() = "http://localhost:" + env.getProperty("local.server.port")
    private fun device(role: String) = Device(base, json, role)
    private fun nationalId() = "2900101" + (1_000_000 + kotlin.random.Random.nextInt(8_999_999)).toString()

    private fun customer(cash: Long): Device {
        val c = device("CUSTOMER")
        assertEquals(200, c.signIn().status)
        assertEquals(200, c.put("/v1/me", mapOf("fullName" to "Mona Customer")).status)
        assertEquals(200, c.put("/v1/auth/pin", mapOf("pin" to "482913")).status)
        if (cash > 0) {
            val t = c.post("/v1/dev/post-office/cash", mapOf("amount" to cash))
            assertEquals("ACCEPTED", t.body["status"], t.toString())
        }
        return c
    }

    private fun merchant(name: String, link: Boolean = true): Device {
        val m = device("MERCHANT")
        assertEquals(200, m.signIn().status)
        val r = m.post("/v1/merchant", mapOf("name" to name, "category" to "RESTAURANT"))
        assertEquals(200, r.status, r.toString())
        if (link) {
            val l = m.post("/v1/egypt-post/link", mapOf("nationalId" to nationalId(), "accountNumber" to "100200300" + (100 + kotlin.random.Random.nextInt(800))))
            assertEquals("ACTIVE", l.body["mandateStatus"], l.toString())
        }
        return m
    }

    /** Calls the endpoints Egypt Post's branch system uses, signed as Egypt Post would sign them. */
    private fun partner(path: String, body: Any, secret: String = HMAC): Pair<Int, Map<*, *>> {
        val raw = json.writeValueAsString(body)
        val ts = Instant.now().epochSecond
        val full = "/partner/egypt-post/v1$path"
        val req = HttpRequest.newBuilder(URI(base + full)).header("Content-Type", "application/json")
            .header("X-EP-Timestamp", ts.toString()).header("X-EP-Signature", EgyptPostPartnerController.sign(secret, ts, "POST", full, raw))
            .POST(HttpRequest.BodyPublishers.ofString(raw)).build()
        val r = HttpClient.newHttpClient().send(req, HttpResponse.BodyHandlers.ofString())
        return r.statusCode() to json.readValue(r.body().ifBlank { "{}" }, Map::class.java)
    }

    @Test
    fun `post office cash top-up follows the contract lookup and confirm flow`() {
        val c = customer(0)
        val nid = nationalId()
        // Customer links an Egypt Post account, which stores the national ID for branch lookup.
        assertEquals(200, c.post("/v1/egypt-post/link", mapOf("nationalId" to nid, "accountNumber" to "5000600070")).status)

        val (s1, found) = partner("/customers/lookup", mapOf("nationalId" to nid))
        assertEquals(200, s1); assertEquals("M*** C****", found["maskedName"])
        val (s2, byPhone) = partner("/customers/lookup", mapOf("phone" to c.phone))
        assertEquals(found["customerRef"], byPhone["customerRef"])

        val ref = "EPC-${UUID.randomUUID()}"
        mock.recordCashCollection(ref, days.businessDate(Instant.now()), 50_000, 600)   // Egypt Post's own record of the cash
        val confirm = mapOf("collectionRef" to ref, "customerRef" to found["customerRef"], "amount" to 50_000,
            "branchCode" to "CAI-012", "collectedAt" to Instant.now().toString())
        val (s3, first) = partner("/collections/confirm", confirm)
        assertEquals(200, s3, first.toString())
        assertEquals(600L, (first["fee"] as Number).toLong())                 // EGP 6 minimum
        val (_, again) = partner("/collections/confirm", confirm)               // Egypt Post retries: same result, no double credit
        assertEquals(first["receiptNumber"], again["receiptNumber"])
        assertEquals(50_000L, c.get("/v1/wallet").body["balance"].long())

        assertEquals(401, partner("/customers/lookup", mapOf("phone" to c.phone), secret = "wrong-secret-0123456789012345678901").first)
        assertEquals(404, partner("/customers/lookup", mapOf("phone" to "01099999999")).first)
    }

    @Test
    fun `customer pays by dynamic QR from the SWNTQ balance`() {
        val c = customer(50_000)
        val m = merchant("Koshary El Tahrir")
        val intent = m.post("/v1/merchant/payment-intents", mapOf("amount" to 12_050, "note" to "Table 4"))
        val payee = c.post("/v1/qr/resolve", mapOf("qr" to intent.body["qr"]))
        assertEquals("Koshary El Tahrir", payee.body["merchantName"])

        val key = UUID.randomUUID().toString()
        val body = mapOf("intentId" to payee.body["intentId"], "pin" to "482913")
        val paid = c.signedPost("/v1/payments", body, key)
        assertEquals(200, paid.status, paid.toString())
        assertEquals(37_950L, paid.body["balanceAfter"].long())
        assertEquals(121L, paid.body["fee"].long())     // 1% of EGP 120.50, half-up
        assertEquals(paid.body["paymentId"], c.signedPost("/v1/payments", body, key).body["paymentId"])   // retry is safe
        assertEquals(37_950L, c.get("/v1/wallet").body["balance"].long())
        assertEquals(409, c.signedPost("/v1/payments", body).status)                                     // already paid
        assertEquals(11_929L, m.get("/v1/merchant").body["pendingBalance"].long())
    }

    @Test
    fun `customer pays from the Egypt Post account under the debit mandate`() {
        val c = customer(0)
        val m = merchant("Bakery Zamalek")
        val code = m.get("/v1/merchant").body["staticQr"] as String
        val merchantCode = c.post("/v1/qr/resolve", mapOf("qr" to code)).body["merchantCode"]

        // Not linked yet
        val notLinked = c.signedPost("/v1/payments", mapOf("merchantCode" to merchantCode, "amount" to 2_500, "pin" to "482913", "source" to "EGYPT_POST_ACCOUNT"))
        assertEquals("egypt_post_not_linked", (notLinked.body["error"] as Map<*, *>)["code"])

        val link = c.post("/v1/egypt-post/link", mapOf("nationalId" to nationalId(), "accountNumber" to "7000800090"))
        assertEquals("ACTIVE", link.body["mandateStatus"])
        assertEquals(2, (c.get("/v1/me").body["kycTier"] as Number).toInt())     // Egypt Post verified the person

        val r = c.signedPost("/v1/payments", mapOf("merchantCode" to merchantCode, "amount" to 2_500, "pin" to "482913", "source" to "EGYPT_POST_ACCOUNT"))
        assertEquals(200, r.status, r.toString())
        assertEquals("EGYPT_POST_ACCOUNT", r.body["source"])
        assertNull(r.body["balanceAfter"])
        assertEquals(2_475L, m.get("/v1/merchant").body["pendingBalance"].long())   // 25.00 - 0.25 fee (1%)

        // Mandate still pending at Egypt Post
        val p = customer(0)
        p.post("/v1/egypt-post/link", mapOf("nationalId" to nationalId(), "accountNumber" to "7000800000"))
        val pending = p.signedPost("/v1/payments", mapOf("merchantCode" to merchantCode, "amount" to 2_500, "pin" to "482913", "source" to "EGYPT_POST_ACCOUNT"))
        assertEquals("mandate_not_active", (pending.body["error"] as Map<*, *>)["code"])

        // Not enough money in the Egypt Post account (mock: account ending 9999 holds EGP 10)
        val poor = customer(0)
        poor.post("/v1/egypt-post/link", mapOf("nationalId" to nationalId(), "accountNumber" to "7000809999"))
        val declined = poor.signedPost("/v1/payments", mapOf("merchantCode" to merchantCode, "amount" to 2_500, "pin" to "482913", "source" to "EGYPT_POST_ACCOUNT"))
        assertEquals(422, declined.status)
        assertEquals("insufficient_funds", (declined.body["error"] as Map<*, *>)["code"])
    }

    @Test
    fun `settlement pays merchants, reports to Egypt Post and reconciles on working days`() {
        val c = customer(100_000)
        c.post("/v1/egypt-post/link", mapOf("nationalId" to nationalId(), "accountNumber" to "1234567890"))
        val m = merchant("Fool & Falafel")
        val noAccount = merchant("No Account Cafe", link = false)
        val code = m.get("/v1/merchant").body["staticQr"] as String
        val mc = c.post("/v1/qr/resolve", mapOf("qr" to code)).body["merchantCode"]
        assertEquals(200, c.signedPost("/v1/payments", mapOf("merchantCode" to mc, "amount" to 10_000, "pin" to "482913")).status)
        assertEquals(200, c.signedPost("/v1/payments", mapOf("merchantCode" to mc, "amount" to 20_000, "pin" to "482913", "source" to "EGYPT_POST_ACCOUNT")).status)
        val nc = c.post("/v1/qr/resolve", mapOf("qr" to noAccount.get("/v1/merchant").body["staticQr"])).body["merchantCode"]
        assertEquals(200, c.signedPost("/v1/payments", mapOf("merchantCode" to nc, "amount" to 1_000, "pin" to "482913")).status)

        val b = days.businessDate(Instant.now())
        val result = settlement.settleMerchants(b)
        assertTrue(result.payoutsPaid >= 1)
        assertTrue(result.payoutsWithoutAccount >= 1)                       // held until the merchant links an account
        assertEquals(0L, m.get("/v1/merchant").body["availableBalance"].long())
        assertEquals(990L, noAccount.get("/v1/merchant").body["availableBalance"].long())

        val report = settlement.report(b)
        assertEquals("SUBMITTED", report.submitStatus)
        assertEquals(days.nextWorkingDay(b), report.expectedValueDate)
        assertTrue(settlement.reportCsv(b).contains("IN_APP_DEBIT"))

        val exceptions = settlement.reconcile(b)
        assertTrue(exceptions.isEmpty(), exceptions.toString())
        assertTrue(settlement.reconcile(b).isEmpty())                          // re-running is safe

        val prefund = treasury.status()
        assertNotNull(prefund.balance)
        assertEquals("OK", prefund.level, prefund.toString())
    }

    @Test
    fun `security checks block bad requests`() {
        val c = customer(10_000)
        val m = merchant("Pharmacy Dokki", link = false)
        val intentId = m.post("/v1/merchant/payment-intents", mapOf("amount" to 1_000)).body["id"]
        assertEquals(401, c.signedPost("/v1/payments", mapOf("intentId" to intentId, "pin" to "482913"), tamper = true).status)
        val wrong = c.signedPost("/v1/payments", mapOf("intentId" to intentId, "pin" to "111112"))
        assertEquals(403, wrong.status); assertEquals("wrong_pin", (wrong.body["error"] as Map<*, *>)["code"])
        val big = m.post("/v1/merchant/payment-intents", mapOf("amount" to 20_000)).body["id"]
        assertEquals(422, c.signedPost("/v1/payments", mapOf("intentId" to big, "pin" to "482913")).status)
        assertEquals(403, c.post("/v1/merchant/payment-intents", mapOf("amount" to 1)).status)
        assertEquals(403, c.get("/v1/admin/treasury/prefund").status)
        assertEquals(401, device("CUSTOMER").get("/v1/wallet").status)
        assertEquals(400, c.post("/v1/egypt-post/link", mapOf("nationalId" to "123", "accountNumber" to "5000600070")).status)
        assertEquals(10_000L, c.get("/v1/wallet").body["balance"].long())
    }
}
