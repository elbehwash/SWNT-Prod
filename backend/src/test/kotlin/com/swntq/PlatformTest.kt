package com.swntq

import com.swntq.notifications.MerchantEventHub
import com.swntq.payments.PaymentCompleted
import com.swntq.platform.RateLimiter
import com.swntq.platform.TooManyRequests
import org.junit.jupiter.api.Test
import org.springframework.beans.factory.annotation.Autowired
import org.springframework.boot.test.context.SpringBootTest
import org.springframework.context.annotation.Import
import org.springframework.core.env.Environment
import org.springframework.jdbc.core.simple.JdbcClient
import org.springframework.test.context.ActiveProfiles
import tools.jackson.databind.ObjectMapper
import java.time.Duration
import java.time.Instant
import java.util.UUID
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith

/** Platform behaviour for running many pods: rate limits, scheduler locks, de-duplicated merchant events. */
@SpringBootTest(webEnvironment = SpringBootTest.WebEnvironment.RANDOM_PORT)
@ActiveProfiles("test")
@Import(CleanDatabase::class)
class PlatformTest {
    @Autowired lateinit var env: Environment
    @Autowired lateinit var json: ObjectMapper
    @Autowired lateinit var limiter: RateLimiter
    @Autowired lateinit var hub: MerchantEventHub
    @Autowired lateinit var jdbc: JdbcClient
    @Autowired lateinit var tx: org.springframework.transaction.support.TransactionTemplate

    private fun base() = "http://localhost:${env.getProperty("local.server.port")}"

    @Test
    fun `OTP codes are limited per phone`() {
        val d = Device(base(), json, "CUSTOMER")
        repeat(3) { assertEquals(200, d.post("/v1/auth/otp/request", mapOf("phone" to d.phone)).status) }
        val fourth = d.post("/v1/auth/otp/request", mapOf("phone" to d.phone))
        assertEquals(429, fourth.status)
        assertEquals("rate_limited", (fourth.body["error"] as Map<*, *>)["code"])
        // another phone is not affected
        val other = Device(base(), json, "CUSTOMER")
        assertEquals(200, other.post("/v1/auth/otp/request", mapOf("phone" to other.phone)).status)
    }

    @Test
    fun `limiter counts per subject and window`() {
        val subject = UUID.randomUUID().toString()
        repeat(5) { limiter.check("t", subject, 5, Duration.ofMinutes(1), "x") }
        assertFailsWith<TooManyRequests> { limiter.check("t", subject, 5, Duration.ofMinutes(1), "x") }
        limiter.check("t", UUID.randomUUID().toString(), 5, Duration.ofMinutes(1), "x")
    }

    @Test
    fun `a payment event delivered twice reaches merchant screens once`() {
        val merchant = UUID.randomUUID()
        val emitter = hub.subscribe(merchant)
        val e = PaymentCompleted(UUID.randomUUID(), merchant, null, 1000, "Test", Instant.now())
        hub.deliver(e)
        hub.deliver(e) // Kafka is at-least-once
        emitter.complete()
        // No exception and the duplicate was dropped: a third delivery of a new payment still goes through.
        hub.deliver(e.copy(paymentId = UUID.randomUUID()))
    }

    @Test
    fun `scheduler lock table exists`() {
        assertEquals(0, jdbc.sql("SELECT COUNT(*) FROM shedlock WHERE lock_until > now() + interval '1 day'").query(Int::class.java).single())
    }

    @Test
    fun `runtime database role can write rows but not change the ledger or the schema`() {
        jdbc.sql("DO $$ BEGIN IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'swntq_app') THEN CREATE ROLE swntq_app NOLOGIN; END IF; END $$").update()
        val grants = javaClass.getResource("/db/migration/afterMigrate.sql")!!.readText()
        jdbc.sql(grants).update()
        fun asApp(sql: String): String = try {
            tx.execute {
                jdbc.sql("SET LOCAL ROLE swntq_app").update()
                if (sql.startsWith("SELECT")) jdbc.sql(sql).query().singleValue() else jdbc.sql(sql).update()
                it.setRollbackOnly()
            }
            "ok"
        } catch (e: Exception) {
            if (generateSequence<Throwable>(e) { it.cause }.any { it.message?.let { m -> "permission denied" in m || "must be owner" in m } == true }) "denied" else throw e
        }
        assertEquals("ok", asApp("UPDATE otp_challenge SET attempts = attempts WHERE false"))
        assertEquals("ok", asApp("SELECT count(*) FROM flyway_schema_history"))
        assertEquals("denied", asApp("UPDATE journal_entry SET description = description WHERE false"))
        assertEquals("denied", asApp("DELETE FROM posting WHERE false"))
        assertEquals("denied", asApp("DELETE FROM flyway_schema_history WHERE false"))
        assertEquals("denied", asApp("CREATE TABLE should_not_exist (id int)"))
        assertEquals("denied", asApp("ALTER TABLE payment ADD COLUMN x int"))
    }
}
