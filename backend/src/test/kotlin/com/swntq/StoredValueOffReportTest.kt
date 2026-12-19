package com.swntq

import com.swntq.calendar.WorkingDays
import com.swntq.common.Conflict
import com.swntq.payments.RefundService
import com.swntq.rails.RailClient
import com.swntq.rails.RailResult
import com.swntq.rails.ReverseRequest
import com.swntq.settlement.MarkSentBody
import com.swntq.settlement.SettlementService
import com.swntq.settlement.csvRow
import org.junit.jupiter.api.Test
import org.junit.jupiter.api.assertThrows
import org.springframework.beans.factory.annotation.Autowired
import org.springframework.boot.test.context.SpringBootTest
import org.springframework.context.annotation.Import
import org.springframework.core.env.Environment
import org.springframework.jdbc.core.simple.JdbcClient
import org.springframework.test.context.ActiveProfiles
import tools.jackson.databind.ObjectMapper
import java.time.Instant
import java.util.UUID
import kotlin.test.assertEquals
import kotlin.test.assertTrue

/** The daily reconciliation file for Egypt Post (version 2), with stored value off. Shares StoredValueOffTest's context. */
@SpringBootTest(webEnvironment = SpringBootTest.WebEnvironment.RANDOM_PORT, properties = ["swntq.features.stored-value=false"])
@ActiveProfiles("test")
@Import(CleanDatabase::class)
class StoredValueOffReportTest {
    @Autowired lateinit var env: Environment
    @Autowired lateinit var json: ObjectMapper
    @Autowired lateinit var refunds: RefundService
    @Autowired lateinit var settlement: SettlementService
    @Autowired lateinit var rails: RailClient
    @Autowired lateinit var days: WorkingDays
    @Autowired lateinit var jdbc: JdbcClient
    @Autowired lateinit var links: com.swntq.identity.EgyptPostLinkService
    @Autowired lateinit var meters: io.micrometer.core.instrument.MeterRegistry
    @Autowired lateinit var business: com.swntq.platform.BusinessMetrics

    private val base get() = "http://localhost:" + env.getProperty("local.server.port")
    private fun nationalId() = "2900101" + (1_000_000 + kotlin.random.Random.nextInt(8_999_999)).toString()

    @Test
    fun `the daily file lists debits by channel, reversals and refunds, with SWNTQ's fee and Egypt Post's share`() {
        val m = Device(base, json, "MERCHANT")
        assertEquals(200, m.signIn().status)
        assertEquals(200, m.post("/v1/merchant", mapOf("name" to "Report Cafe", "category" to "CAFE")).status)
        val c = Device(base, json, "CUSTOMER")
        assertEquals(200, c.signIn().status)
        c.put("/v1/me", mapOf("fullName" to "Mona Customer"))
        c.put("/v1/auth/pin", mapOf("pin" to "482913"))
        assertEquals("ACTIVE", c.post("/v1/egypt-post/link", mapOf("nationalId" to nationalId(), "accountNumber" to "6000700071")).body["mandateStatus"])
        val code = c.post("/v1/qr/resolve", mapOf("qr" to m.get("/v1/merchant").body["staticQr"])).body["merchantCode"]

        val qr = c.signedPost("/v1/payments", mapOf("merchantCode" to code, "amount" to 40_000, "pin" to "482913"), key = "rpt-qr-1")
        assertEquals(200, qr.status, qr.toString())
        val link = m.post("/v1/merchant/payment-links", mapOf("amount" to 7_000))
        val payee = c.post("/v1/qr/resolve", mapOf("qr" to link.body["url"]))
        assertEquals(200, c.signedPost("/v1/payments", mapOf("intentId" to payee.body["intentId"], "pin" to "482913")).status)
        refunds.refund(UUID.fromString(qr.body["paymentId"] as String), 10_000, "rpt-refund-1", "returned one item")

        // A debit Egypt Post approved and SWNTQ reversed: it shows on the file next to the debit.
        val me = c.get("/v1/me").body["userId"] as String
        val ref = links.get("CUSTOMER", UUID.fromString(me))!!.accountRef
        val small = c.signedPost("/v1/payments", mapOf("merchantCode" to code, "amount" to 1_500, "pin" to "482913"), key = "rpt-rev-1")
        assertEquals(200, small.status)
        assertTrue(rails.reverseDebit(ReverseRequest("rpt-reverse-1", ref, "pay:$me:rpt-rev-1")) is RailResult.Success)

        val b = days.businessDate(Instant.now())
        val report = settlement.report(b)
        assertEquals("SUBMITTED", report.submitStatus)               // the mock Egypt Post accepts it
        val csv = settlement.reportCsv(b)
        val lines = csv.lines()
        assertEquals("record,reference,kind,channel,count,amount,ep_fee,swntq_fee,ep_share", lines[0])
        assertTrue(lines[1].startsWith("H,SWNTQ-DAILY-RECON-2,$b,"))
        assertTrue(lines.any { it.contains(",IN_APP_DEBIT,QR,1,40000,") && it.endsWith(",400,120") }, csv)   // 1% fee, 30% to Post
        assertTrue(lines.any { it.contains(",IN_APP_DEBIT,LINK,1,7000,") }, csv)
        assertTrue(lines.any { it.contains(",REVERSED_DEBIT,SYSTEM,1,1500,") }, csv)
        assertTrue(lines.any { it.contains(",REFUND_TO_POST_ACCOUNT,MERCHANT,1,10000,0,100,30") }, csv)
        assertTrue(lines.any { it.startsWith("T,$b,FEE_SHARE_TO_EGYPT_POST,") })
        assertTrue(report.refundCount >= 1 && report.reversalCount >= 1 && report.feeShare > 0)
        assertEquals(64, report.sha256!!.length)

        // The same file again keeps its status; a file Egypt Post has no API for is sent by hand and recorded once.
        assertEquals("SUBMITTED", settlement.report(b).submitStatus)
        jdbc.sql("UPDATE settlement_report SET submit_status = 'READY' WHERE business_date = ?").param(java.sql.Date.valueOf(b)).update()
        val sent = settlement.markSent(b, MarkSentBody("e-mail to Egypt Post settlement desk", "sent 08:40"), UUID.randomUUID())
        assertEquals("SENT", sent.submitStatus)
        assertEquals("e-mail to Egypt Post settlement desk", sent.sentVia)
        assertThrows<Conflict> { settlement.markSent(b, MarkSentBody("again"), UUID.randomUUID()) }

        // What monitoring sees: payments and Egypt Post calls counted by outcome, business gauges from the database.
        assertTrue(meters.get("swntq.payments").tags("source", "EGYPT_POST_ACCOUNT", "result", "success").counter().count() >= 3)
        assertTrue(meters.get("swntq.egypt_post.calls").tags("operation", "DEBIT_CUSTOMER", "status", "success").counter().count() >= 3)
        assertEquals(0.0, meters.get("swntq.egypt_post.breaker_open").gauge().value())
        business.refresh()
        assertTrue(meters.get("swntq.merchant_verifications_waiting").gauge().value() >= 0.0)
        assertEquals(0.0, meters.get("swntq.daily_report_overdue").gauge().value())   // today's file was just sent
    }

    @Test
    fun `csv cells cannot carry spreadsheet formulas or break the columns`() {
        assertEquals("D,'=cmd(),\"a,b\",\"say \"\"hi\"\"\",12", csvRow(listOf("D", "=cmd()", "a,b", "say \"hi\"", 12)))
        assertEquals("T,-5", csvRow(listOf("T", -5L)))               // numbers stay numbers
    }
}
