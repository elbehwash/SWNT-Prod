package com.swntq

import com.swntq.console.Totp
import com.swntq.partner.EgyptPostPartnerController
import com.swntq.rails.RailClient
import com.swntq.rails.RailResult
import org.junit.jupiter.api.MethodOrderer
import org.junit.jupiter.api.Order
import org.junit.jupiter.api.Test
import org.junit.jupiter.api.TestMethodOrder
import org.springframework.beans.factory.annotation.Autowired
import org.springframework.boot.test.context.SpringBootTest
import org.springframework.context.annotation.Import
import org.springframework.core.env.Environment
import org.springframework.jdbc.core.simple.JdbcClient
import org.springframework.test.context.ActiveProfiles
import tools.jackson.databind.ObjectMapper
import java.net.URI
import java.net.http.HttpClient
import java.net.http.HttpRequest
import java.net.http.HttpResponse
import java.time.Instant
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue

/** The back-office console over real HTTP: sign-in with an authenticator, integrations, two-person approval, audit. */
@SpringBootTest(webEnvironment = SpringBootTest.WebEnvironment.RANDOM_PORT)
@ActiveProfiles("test")
@Import(CleanDatabase::class)
@TestMethodOrder(MethodOrderer.OrderAnnotation::class)
class ConsoleTest {
    @Autowired lateinit var env: Environment
    @Autowired lateinit var json: ObjectMapper
    @Autowired lateinit var rails: RailClient
    @Autowired lateinit var jdbc: JdbcClient

    companion object {
        const val HMAC = "test-egypt-post-hmac-secret-0123456789abcdef"
        const val NEW_HMAC = "rotated-egypt-post-key-abcdefghijklmnopqrstuvwxyz"
        lateinit var first: Device
        lateinit var second: Device
        lateinit var viewer: Device
        var secondPassword = ""
    }

    private val base get() = "http://localhost:" + env.getProperty("local.server.port")
    private fun client() = Device(base, json, "ADMIN")
    private fun code(secret: String, offset: Long = 0) = Totp.code(secret, Totp.step(Instant.now().epochSecond) + offset)

    /** Signs in a console user that has no authenticator yet: enrols one and sets a new password. */
    private fun enrol(email: String, password: String, newPassword: String): Device {
        val d = client()
        val step = d.post("/v1/console-auth/login", mapOf("email" to email, "password" to password))
        assertEquals(200, step.status, step.body.toString())
        assertEquals("ENROL", step.body["next"])
        val secret = step.body["totpSecret"] as String
        assertTrue((step.body["totpUri"] as String).startsWith("otpauth://totp/"))
        val s = d.post("/v1/console-auth/enrol", mapOf("ticket" to step.body["ticket"], "code" to code(secret), "newPassword" to newPassword))
        assertEquals(200, s.status, s.body.toString())
        d.token = s.body["accessToken"] as String
        return d
    }

    private fun partner(path: String, body: Any, secret: String): Int {
        val raw = json.writeValueAsString(body)
        val ts = Instant.now().epochSecond
        val full = "/partner/egypt-post/v1$path"
        val req = HttpRequest.newBuilder(URI(base + full)).header("Content-Type", "application/json")
            .header("X-EP-Timestamp", ts.toString()).header("X-EP-Signature", EgyptPostPartnerController.sign(secret, ts, "POST", full, raw))
            .POST(HttpRequest.BodyPublishers.ofString(raw)).build()
        return HttpClient.newHttpClient().send(req, HttpResponse.BodyHandlers.ofString()).statusCode()
    }

    private fun egyptPost(d: Device = first) = d.get("/v1/admin/integrations/egypt-post").body

    @Test @Order(1)
    fun `staff sign in with password and authenticator, and app users are kept out`() {
        // Unknown email and wrong password get the same answer.
        assertEquals("bad_credentials", (client().post("/v1/console-auth/login", mapOf("email" to "nobody@x.test", "password" to "whatever-123456")).body["error"] as Map<*, *>)["code"])
        // The bootstrap admin must set a new password while enrolling; a weak one is refused.
        val d = client()
        val step = d.post("/v1/console-auth/login", mapOf("email" to "first.admin@swntq.test", "password" to "Bootstrap-Pass-2026!"))
        assertEquals(true, step.body["mustChangePassword"])
        val weak = d.post("/v1/console-auth/enrol", mapOf("ticket" to step.body["ticket"], "code" to code(step.body["totpSecret"] as String), "newPassword" to "short"))
        assertEquals(400, weak.status)
        first = enrol("first.admin@swntq.test", "Bootstrap-Pass-2026!", "Correct-Horse-Battery-77")
        assertEquals("ADMIN", first.get("/v1/console-auth/me").body["role"])

        // Second admin and a viewer, created by the first admin with one-time passwords.
        val a2 = first.post("/v1/admin/console-users", mapOf("email" to "second.admin@swntq.test", "displayName" to "Second", "role" to "ADMIN"))
        assertEquals(200, a2.status, a2.body.toString())
        second = enrol("second.admin@swntq.test", a2.body["temporaryPassword"] as String, "Another-Strong-Pass-88")
        val v = first.post("/v1/admin/console-users", mapOf("email" to "viewer@swntq.test", "displayName" to "Viewer", "role" to "VIEWER"))
        viewer = enrol("viewer@swntq.test", v.body["temporaryPassword"] as String, "Read-Only-Strong-Pass-99")

        // A customer's app token cannot reach the console.
        val customer = Device(base, json, "CUSTOMER").also { it.signIn() }
        assertEquals(403, customer.get("/v1/admin/integrations").status)
        assertEquals(401, client().get("/v1/admin/integrations").status)
    }

    @Test @Order(2)
    fun `wrong codes lock the account and sign-out ends the session at once`() {
        val v = first.post("/v1/admin/console-users", mapOf("email" to "lock.me@swntq.test", "displayName" to "Lock", "role" to "OPERATOR"))
        val d = enrol("lock.me@swntq.test", v.body["temporaryPassword"] as String, "Lock-Me-Strong-Pass-11")
        assertEquals(200, d.get("/v1/admin/integrations").status)
        assertEquals(200, d.post("/v1/console-auth/sign-out", emptyMap<String, Any>()).status)
        assertEquals(401, d.get("/v1/admin/integrations").status)      // same token, session ended

        repeat(5) { client().post("/v1/console-auth/login", mapOf("email" to "lock.me@swntq.test", "password" to "wrong-password-xyz")) }
        val locked = client().post("/v1/console-auth/login", mapOf("email" to "lock.me@swntq.test", "password" to "Lock-Me-Strong-Pass-11"))
        assertEquals("locked", (locked.body["error"] as Map<*, *>)["code"])
    }

    @Test @Order(3)
    fun `integrations are listed from the registry`() {
        val list = viewer.get("/v1/admin/integrations").list!!
        val ep = list.first { it["key"] == "egypt-post" }
        assertEquals(true, ep["enabled"]); assertEquals("SANDBOX", ep["activeEnv"])
        assertEquals("UP", (ep["health"] as Map<*, *>)["level"])
        assertTrue(list.any { it["key"] == "eta-ereceipt" && it["enabled"] == false })

        val detail = egyptPost(viewer)
        @Suppress("UNCHECKED_CAST") val envs = detail["environments"] as List<Map<String, Any?>>
        val sandbox = envs.first { it["env"] == "SANDBOX" }
        @Suppress("UNCHECKED_CAST") val inbound = (sandbox["secrets"] as List<Map<String, Any?>>).first { it["name"] == "inboundSigningKey" }
        assertEquals(true, inbound["set"]); assertEquals("start-up (Vault)", inbound["setBy"])
        assertFalse(json.writeValueAsString(detail).contains(HMAC))       // never shown back

        val test = first.post("/v1/admin/integrations/egypt-post/test?env=SANDBOX", emptyMap<String, Any>())
        assertEquals(true, test.body["ok"], test.body.toString())
        assertEquals(403, viewer.post("/v1/admin/integrations/egypt-post/test?env=SANDBOX", emptyMap<String, Any>()).status)
    }

    @Test @Order(4)
    fun `sandbox changes apply at once, live changes need a second admin`() {
        val s = first.post("/v1/admin/integrations/egypt-post/settings/SANDBOX", mapOf("settings" to mapOf("timeoutMs" to "2500")))
        assertEquals("APPLIED", s.body["status"], s.body.toString())
        assertEquals(403, viewer.post("/v1/admin/integrations/egypt-post/settings/SANDBOX", mapOf("settings" to mapOf("timeoutMs" to "2000"))).status)
        assertEquals(400, first.post("/v1/admin/integrations/egypt-post/settings/SANDBOX", mapOf("settings" to mapOf("timeoutMs" to "1"))).status)

        // Live: plain http refused, reason required, then a proposal.
        assertEquals(400, first.post("/v1/admin/integrations/egypt-post/settings/LIVE", mapOf("settings" to mapOf("baseUrl" to "http://ep.example"), "reason" to "x")).status)
        assertEquals(400, first.post("/v1/admin/integrations/egypt-post/settings/LIVE", mapOf("settings" to mapOf("baseUrl" to "https://api.ep.example"))).status)
        val p = first.post("/v1/admin/integrations/egypt-post/settings/LIVE", mapOf("settings" to mapOf("baseUrl" to "https://api.ep.example"), "reason" to "Endpoint from Egypt Post"))
        assertEquals("PENDING", p.body["status"], p.body.toString())
        val id = (p.body["change"] as Map<*, *>)["id"]
        assertEquals(409, first.post("/v1/admin/integrations/egypt-post/settings/LIVE", mapOf("settings" to mapOf("baseUrl" to "https://b.ep.example"), "reason" to "again")).status)

        assertEquals(403, first.post("/v1/admin/changes/$id/approve", emptyMap<String, Any>()).status)  // not your own
        assertEquals(1, first.get("/v1/admin/changes?status=PENDING").list!!.size)
        val ok = second.post("/v1/admin/changes/$id/approve", mapOf("note" to "Checked with Egypt Post"))
        assertEquals("APPLIED", ok.body["status"], ok.body.toString())
        @Suppress("UNCHECKED_CAST") val live = (egyptPost()["environments"] as List<Map<String, Any?>>).first { it["env"] == "LIVE" }
        assertEquals("https://api.ep.example", (live["settings"] as Map<*, *>)["baseUrl"])

        // Live cannot be put in use while its keys are missing.
        val notReady = first.post("/v1/admin/integrations/egypt-post/active-env", mapOf("env" to "LIVE", "reason" to "go live"))
        assertEquals("not_ready", (notReady.body["error"] as Map<*, *>)["code"])
    }

    @Test @Order(5)
    fun `rotating the inbound key keeps the old one for its grace period`() {
        val lookup = mapOf("phone" to "01099999999")
        assertEquals(404, partner("/customers/lookup", lookup, HMAC))   // signature fine, no such customer
        val r = first.post("/v1/admin/integrations/egypt-post/secrets/SANDBOX/inboundSigningKey", mapOf("value" to NEW_HMAC))
        assertEquals("APPLIED", r.body["status"], r.body.toString())
        assertEquals(404, partner("/customers/lookup", lookup, NEW_HMAC))
        assertEquals(404, partner("/customers/lookup", lookup, HMAC))   // previous key, still in grace
        assertEquals(200, first.post("/v1/admin/integrations/egypt-post/secrets/SANDBOX/inboundSigningKey/retire-previous", emptyMap<String, Any>()).status)
        assertEquals(401, partner("/customers/lookup", lookup, HMAC))
        assertEquals(400, first.post("/v1/admin/integrations/egypt-post/secrets/SANDBOX/inboundSigningKey", mapOf("value" to "too-short")).status)
        // Put the original key back for the other test classes.
        first.post("/v1/admin/integrations/egypt-post/secrets/SANDBOX/inboundSigningKey", mapOf("value" to HMAC))
        assertEquals(404, partner("/customers/lookup", lookup, HMAC))
        val stored = jdbc.sql("SELECT string_agg(ciphertext, '') FROM integration_secret").query(String::class.java).single()!!
        assertFalse(stored.contains("rotated-egypt-post"))
    }

    @Test @Order(6)
    fun `switching off stops calls both ways at once`() {
        val off = second.post("/v1/admin/integrations/egypt-post/enabled", mapOf("enabled" to false, "reason" to "incident"))
        try {
            assertEquals("APPLIED", off.body["status"], off.body.toString())
            assertTrue(rails.swntqAccountBalance() is RailResult.Unavailable)
            assertEquals(503, partner("/customers/lookup", mapOf("phone" to "01099999999"), HMAC))
            assertEquals("OFF", ((viewer.get("/v1/admin/integrations").list!!.first { it["key"] == "egypt-post" })["health"] as Map<*, *>)["level"])
        } finally {
            val on = second.post("/v1/admin/integrations/egypt-post/enabled", mapOf("enabled" to true))   // sandbox: no approval needed
            assertEquals("APPLIED", on.body["status"])
        }
        assertTrue(rails.swntqAccountBalance() is RailResult.Success)

        // Calls are logged with personal data masked.
        val calls = viewer.get("/v1/admin/integrations/egypt-post/calls?limit=5").list!!
        assertTrue(calls.any { it["operation"] == "SWNTQ_BALANCE" && it["status"] == "SUCCESS" })
        assertTrue(calls.any { it["status"] == "UNAVAILABLE" })
    }

    @Test @Order(7)
    fun `call log masks personal data`() {
        val d = Device(base, json, "CUSTOMER").also { it.signIn() }
        d.put("/v1/me", mapOf("fullName" to "Mask Test"))
        d.post("/v1/egypt-post/link", mapOf("nationalId" to "29001011234567", "accountNumber" to "1234567890123456"))
        val calls = first.get("/v1/admin/integrations/egypt-post/calls?operation=LINK_ACCOUNT").list!!
        val text = json.writeValueAsString(calls)
        assertFalse(text.contains("1234567890123456"))
        assertFalse(text.contains("29001011234567"))
    }

    @Test @Order(8)
    fun `audit log is append-only and detects tampering`() {
        val entries = viewer.get("/v1/admin/audit?limit=200").list!!
        val actions = entries.map { it["action"] }
        listOf("SIGN_IN", "MFA_ENROLLED", "USER_CREATED", "CHANGE_PROPOSED", "CHANGE_APPROVED", "CHANGE_APPLIED", "ACCOUNT_LOCKED", "CONNECTION_TESTED")
            .forEach { assertTrue(it in actions, "missing $it") }
        assertFalse(json.writeValueAsString(entries).contains(NEW_HMAC))
        assertEquals(true, viewer.get("/v1/admin/audit/verify").body["ok"])

        val blocked = runCatching { jdbc.sql("UPDATE admin_audit SET detail = '{}' WHERE seq = 3").update() }
        assertTrue(blocked.isFailure)
        // Someone with database owner rights switches the guard off and edits a row: the chain shows it.
        jdbc.sql("ALTER TABLE admin_audit DISABLE TRIGGER admin_audit_no_change").update()
        jdbc.sql("UPDATE admin_audit SET detail = '{\"edited\":true}' WHERE seq = 3").update()
        jdbc.sql("ALTER TABLE admin_audit ENABLE TRIGGER admin_audit_no_change").update()
        val check = viewer.get("/v1/admin/audit/verify").body
        assertEquals(false, check["ok"]); assertEquals(3, (check["brokenAt"] as Number).toInt())
        assertNotNull(check["detail"]); assertNull(check["nope"])
    }
}
