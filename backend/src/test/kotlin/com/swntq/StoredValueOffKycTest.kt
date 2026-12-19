package com.swntq

import com.swntq.common.BadRequest
import com.swntq.merchant.MerchantVerificationService
import com.swntq.merchant.ReviewBody
import org.junit.jupiter.api.Test
import org.junit.jupiter.api.assertThrows
import org.springframework.beans.factory.annotation.Autowired
import org.springframework.boot.test.context.SpringBootTest
import org.springframework.context.annotation.Import
import org.springframework.core.env.Environment
import org.springframework.jdbc.core.simple.JdbcClient
import org.springframework.test.context.ActiveProfiles
import tools.jackson.databind.ObjectMapper
import java.util.UUID
import kotlin.test.assertEquals
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue

/** Business verification with its monthly cap, new-device limits, device sign-out and stolen refresh tokens. */
@SpringBootTest(webEnvironment = SpringBootTest.WebEnvironment.RANDOM_PORT, properties = ["swntq.features.stored-value=false"])
@ActiveProfiles("test")
@Import(CleanDatabase::class)
class StoredValueOffKycTest {
    @Autowired lateinit var env: Environment
    @Autowired lateinit var json: ObjectMapper
    @Autowired lateinit var kyb: MerchantVerificationService
    @Autowired lateinit var jdbc: JdbcClient

    private val base get() = "http://localhost:" + env.getProperty("local.server.port")
    private fun nationalId() = "2900101" + (1_000_000 + kotlin.random.Random.nextInt(8_999_999)).toString()
    private fun err(r: Resp) = (r.body["error"] as Map<*, *>)["code"]

    private fun customer(phone: String? = null): Device {
        val c = if (phone == null) Device(base, json, "CUSTOMER") else Device(base, json, "CUSTOMER", phone)
        assertEquals(200, c.signIn().status)
        c.put("/v1/me", mapOf("fullName" to "Mona Customer"))
        c.put("/v1/auth/pin", mapOf("pin" to "482913"))
        assertEquals("ACTIVE", c.post("/v1/egypt-post/link", mapOf("nationalId" to nationalId(), "accountNumber" to "62" + (10_000_000 + kotlin.random.Random.nextInt(89_999_999)))).body["mandateStatus"])
        return c
    }

    @Test
    fun `an unverified business takes up to its monthly cap, then pays freely once approved`() {
        val m = Device(base, json, "MERCHANT")
        assertEquals(200, m.signIn().status)
        assertEquals(200, m.post("/v1/merchant", mapOf("name" to "Boutique Leila", "category" to "RETAIL")).status)
        val start = m.get("/v1/merchant/verification")
        assertEquals("UNVERIFIED", start.body["status"])
        assertEquals(2_000_000L, start.body["monthlyCap"].long())

        val form = mutableMapOf<String, Any>(
            "legalName" to "Leila Fashion LLC", "commercialRegNo" to "123456", "taxRegNo" to "123-456-789", "ownerName" to "Leila Hassan",
            "ownerNationalId" to "29001011234567", "governorate" to "giza", "address" to "12 Tahrir St, Dokki",
        )
        assertEquals("invalid_tax_reg", err(m.put("/v1/merchant/verification", form + ("taxRegNo" to "12345"))))
        assertEquals("invalid_governorate", err(m.put("/v1/merchant/verification", form + ("governorate" to "Atlantis"))))
        val sent = m.put("/v1/merchant/verification", form)
        assertEquals(200, sent.status, sent.toString())
        assertEquals("SUBMITTED", sent.body["status"])
        assertEquals("123456789", sent.body["taxRegNo"])
        assertEquals("Giza", sent.body["governorate"])
        assertEquals("4567", sent.body["ownerNationalIdLast4"])
        assertTrue(!sent.toString().contains("29001011234567"))          // the full ID never comes back

        val code = { c: Device -> c.post("/v1/qr/resolve", mapOf("qr" to m.get("/v1/merchant").body["staticQr"])).body["merchantCode"] }
        repeat(4) {
            val c = customer()
            val r = c.signedPost("/v1/payments", mapOf("merchantCode" to code(c), "amount" to 490_000, "pin" to "482913"))
            assertEquals(200, r.status, r.toString())
        }
        val last = customer()
        assertEquals("merchant_not_verified", err(last.signedPost("/v1/payments", mapOf("merchantCode" to code(last), "amount" to 50_000, "pin" to "482913"))))

        val merchantId = UUID.fromString((m.get("/v1/merchant").body["merchant"] as Map<*, *>)["id"] as String)
        assertTrue(kyb.queue("SUBMITTED").any { it.merchantId == merchantId })
        assertThrows<BadRequest> { kyb.review(merchantId, ReviewBody("REJECTED"), UUID.randomUUID()) }      // a rejection says why
        assertEquals("APPROVED", kyb.review(merchantId, ReviewBody("approved", "CR extract and tax card checked"), UUID.randomUUID()).status)
        assertNull(m.get("/v1/merchant/verification").body["monthlyCap"])
        assertEquals(200, last.signedPost("/v1/payments", mapOf("merchantCode" to code(last), "amount" to 50_000, "pin" to "482913")).status)
        assertEquals("already_verified", err(m.put("/v1/merchant/verification", form)))
    }

    @Test
    fun `a newly signed-in phone pays small amounts for a day and can sign the old phone out`() {
        val m = Device(base, json, "MERCHANT")
        assertEquals(200, m.signIn().status)
        m.post("/v1/merchant", mapOf("name" to "Kiosk Samir", "category" to "GROCERY"))
        val old = customer()
        val qr = m.get("/v1/merchant").body["staticQr"]
        val code = old.post("/v1/qr/resolve", mapOf("qr" to qr)).body["merchantCode"]
        assertEquals(200, old.signedPost("/v1/payments", mapOf("merchantCode" to code, "amount" to 150_000, "pin" to "482913")).status)

        val fresh = Device(base, json, "CUSTOMER", old.phone)
        assertEquals(200, fresh.signIn().status)
        assertEquals("new_device_limit", err(fresh.signedPost("/v1/payments", mapOf("merchantCode" to code, "amount" to 150_000, "pin" to "482913"))))
        assertEquals(200, fresh.signedPost("/v1/payments", mapOf("merchantCode" to code, "amount" to 20_000, "pin" to "482913")).status)

        val devices = fresh.get("/v1/me/devices").list!!
        assertEquals(2, devices.size)
        val mine = devices.first { it["current"] == true }
        val other = devices.first { it["current"] == false }
        assertNotNull(mine["restrictedUntil"])
        assertNull(other["restrictedUntil"])
        assertEquals(200, fresh.delete("/v1/me/devices/${other["id"]}").status)
        assertEquals("device_revoked", err(old.signedPost("/v1/payments", mapOf("merchantCode" to code, "amount" to 1_000, "pin" to "482913"))))
        assertEquals(1, fresh.get("/v1/me/devices").list!!.size)
    }

    @Test
    fun `a refresh token used twice signs its device out, but two racing refreshes do not`() {
        val c = Device(base, json, "CUSTOMER")
        val first = c.signIn().body["refreshToken"] as String
        val second = c.post("/v1/auth/refresh", mapOf("refreshToken" to first))
        assertEquals(200, second.status)
        assertEquals(401, c.post("/v1/auth/refresh", mapOf("refreshToken" to first)).status)   // a race: the device stays signed in
        val third = c.post("/v1/auth/refresh", mapOf("refreshToken" to second.body["refreshToken"]))
        assertEquals(200, third.status)

        // Later, the first token turns up again: a copy was stolen. The device is signed out and its newest token dies too.
        jdbc.sql("UPDATE refresh_token SET revoked_at = now() - INTERVAL '5 minutes' WHERE revoked_at IS NOT NULL AND device_id = ?")
            .param(UUID.fromString(third.body["deviceId"] as String)).update()
        assertEquals(401, c.post("/v1/auth/refresh", mapOf("refreshToken" to first)).status)
        assertEquals(401, c.post("/v1/auth/refresh", mapOf("refreshToken" to third.body["refreshToken"])).status)
    }
}
