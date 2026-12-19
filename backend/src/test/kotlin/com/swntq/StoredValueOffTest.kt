package com.swntq

import com.swntq.ledger.LedgerService
import com.swntq.ledger.PlatformAccounts
import com.swntq.payments.RefundService
import com.swntq.rails.MockEgyptPostGateway
import com.swntq.rails.RailResult
import com.swntq.treasury.PrefundTransfer
import com.swntq.treasury.TreasuryService
import org.junit.jupiter.api.Test
import org.springframework.beans.factory.annotation.Autowired
import org.springframework.boot.test.context.SpringBootTest
import org.springframework.context.annotation.Import
import org.springframework.core.env.Environment
import org.springframework.test.context.ActiveProfiles
import tools.jackson.databind.ObjectMapper
import java.util.UUID
import kotlin.test.assertEquals
import kotlin.test.assertNull

/**
 * The default product: no SWNTQ balance. Customers pay straight from their Egypt Post account, SWNTQ's fee is
 * shared with Egypt Post, refunds go back to the Egypt Post account, and cash top-ups are refused.
 */
@SpringBootTest(webEnvironment = SpringBootTest.WebEnvironment.RANDOM_PORT, properties = ["swntq.features.stored-value=false"])
@ActiveProfiles("test")
@Import(CleanDatabase::class)
class StoredValueOffTest {
    @Autowired lateinit var env: Environment
    @Autowired lateinit var json: ObjectMapper
    @Autowired lateinit var ledger: LedgerService
    @Autowired lateinit var refunds: RefundService
    @Autowired lateinit var mock: MockEgyptPostGateway
    @Autowired lateinit var treasury: TreasuryService
    @Autowired lateinit var links: com.swntq.identity.EgyptPostLinkService

    private val base get() = "http://localhost:" + env.getProperty("local.server.port")
    private fun nationalId() = "2900101" + (1_000_000 + kotlin.random.Random.nextInt(8_999_999)).toString()
    private fun err(r: Resp) = (r.body["error"] as Map<*, *>)["code"]

    private fun customer(account: String): Device {
        val c = Device(base, json, "CUSTOMER")
        assertEquals(200, c.signIn().status)
        assertEquals(200, c.put("/v1/me", mapOf("fullName" to "Mona Customer")).status)
        assertEquals(200, c.put("/v1/auth/pin", mapOf("pin" to "482913")).status)
        assertEquals("ACTIVE", c.post("/v1/egypt-post/link", mapOf("nationalId" to nationalId(), "accountNumber" to account)).body["mandateStatus"])
        return c
    }

    private fun merchantCode(c: Device): Pair<Device, Any?> {
        val m = Device(base, json, "MERCHANT")
        assertEquals(200, m.signIn().status)
        assertEquals(200, m.post("/v1/merchant", mapOf("name" to "Cafe Tahrir", "category" to "CAFE")).status)
        m.post("/v1/egypt-post/link", mapOf("nationalId" to nationalId(), "accountNumber" to "100200300" + (100 + kotlin.random.Random.nextInt(800))))
        val qr = m.get("/v1/merchant").body["staticQr"] as String
        return m to c.post("/v1/qr/resolve", mapOf("qr" to qr)).body["merchantCode"]
    }

    @Test
    fun `pays from Egypt Post by default, splits the fee 70-30 and refunds to the Egypt Post account`() {
        treasury.recordPrefund(PrefundTransfer(100_000_000, "BANK-OPENING-SVO"))
        val c = customer("6000700080")
        val (m, code) = merchantCode(c)

        val wallet = c.get("/v1/wallet").body
        assertEquals(false, wallet["storedValue"])

        val revenueBefore = ledger.balance(PlatformAccounts.SWNTQ_REVENUE)
        val shareBefore = ledger.balance(PlatformAccounts.EGYPT_POST_PAYABLE)

        // No source given: the Egypt Post account is used.
        val r = c.signedPost("/v1/payments", mapOf("merchantCode" to code, "amount" to 50_000, "pin" to "482913"))
        assertEquals(200, r.status, r.toString())
        assertEquals("EGYPT_POST_ACCOUNT", r.body["source"])
        assertNull(r.body["balanceAfter"])
        assertEquals(500L, r.body["fee"].long())                                             // 1% of EGP 500
        assertEquals(49_500L, m.get("/v1/merchant").body["pendingBalance"].long())
        assertEquals(350L, ledger.balance(PlatformAccounts.SWNTQ_REVENUE) - revenueBefore)   // SWNTQ keeps 70%
        assertEquals(150L, ledger.balance(PlatformAccounts.EGYPT_POST_PAYABLE) - shareBefore) // Egypt Post gets 30%

        // The customer's history lists the payment.
        val mine = c.get("/v1/payments").list!!
        assertEquals("Cafe Tahrir", mine.first()["merchantName"])

        // The SWNTQ balance cannot be used.
        val wal = c.signedPost("/v1/payments", mapOf("merchantCode" to code, "amount" to 1_000, "pin" to "482913", "source" to "WALLET"))
        assertEquals("stored_value_disabled", err(wal))
        val cash = c.post("/v1/dev/post-office/cash", mapOf("amount" to 10_000))
        assertEquals(422, cash.status, cash.toString())

        // Half refund: back to the Egypt Post account, with the fee and Egypt Post's share returned in proportion.
        val paymentId = UUID.fromString(r.body["paymentId"] as String)
        val refund = refunds.refund(paymentId, 25_000, "svo-refund-1", "customer returned half")
        assertEquals("EGYPT_POST_ACCOUNT", refund.refundedTo)
        assertNull(refund.walletBalanceAfter)
        assertEquals(250L, refund.feeReturned)
        assertEquals(175L, ledger.balance(PlatformAccounts.SWNTQ_REVENUE) - revenueBefore)
        assertEquals(75L, ledger.balance(PlatformAccounts.EGYPT_POST_PAYABLE) - shareBefore)
        assertEquals(1L, c.get("/v1/payments").list!!.first()["refunded"].long() / 25_000)

        // Replaying the same refund key does not refund twice.
        assertEquals(refund.refundId, refunds.refund(paymentId, 25_000, "svo-refund-1", null).refundId)
    }

    @Test
    fun `Egypt Post's decline leaves nothing behind`() {
        val c = customer("6000709999")          // mock: account holds EGP 10
        val (_, code) = merchantCode(c)
        val r = c.signedPost("/v1/payments", mapOf("merchantCode" to code, "amount" to 50_000, "pin" to "482913"))
        assertEquals("insufficient_funds", err(r))
        assertEquals(0, c.get("/v1/payments").list!!.size)
    }

    @Test
    fun `a debit can be reversed once`() {
        val c = customer("6000700081")
        val (_, code) = merchantCode(c)
        val r = c.signedPost("/v1/payments", mapOf("merchantCode" to code, "amount" to 2_000, "pin" to "482913"), key = "svo-reverse-key-1")
        assertEquals(200, r.status, r.toString())
        val me = c.get("/v1/me").body["userId"] as String
        assertNull((c.get("/v1/egypt-post/link").body["link"] as Map<*, *>)["accountRef"])   // never sent to the app
        val ref = links.get("CUSTOMER", UUID.fromString(me))!!.accountRef
        val key = "pay:$me:svo-reverse-key-1"
        val first = mock.reverseDebit(com.swntq.rails.ReverseRequest("rev-1", ref, key))
        val again = mock.reverseDebit(com.swntq.rails.ReverseRequest("rev-2", ref, key))
        assertEquals((first as RailResult.Success).value, (again as RailResult.Success).value)
        assertEquals("reference_not_found", (mock.reverseDebit(com.swntq.rails.ReverseRequest("rev-3", ref, "nope")) as RailResult.Declined).code)
    }
}
