package com.swntq

import com.swntq.ledger.AccountType
import com.swntq.ledger.EntryRequest
import com.swntq.ledger.InsufficientFunds
import com.swntq.ledger.Leg
import com.swntq.ledger.LedgerService
import com.swntq.ledger.OwnerType
import com.swntq.ledger.PlatformAccounts
import com.swntq.ledger.Side
import org.junit.jupiter.api.Test
import org.junit.jupiter.api.assertThrows
import org.springframework.beans.factory.annotation.Autowired
import org.springframework.boot.test.context.SpringBootTest
import org.springframework.context.annotation.Import
import org.springframework.jdbc.core.simple.JdbcClient
import org.springframework.test.context.ActiveProfiles
import java.util.UUID
import java.util.concurrent.Callable
import java.util.concurrent.Executors
import kotlin.test.assertEquals
import kotlin.test.assertTrue

@SpringBootTest
@ActiveProfiles("test")
@Import(CleanDatabase::class)
class LedgerTest {
    @Autowired lateinit var ledger: LedgerService
    @Autowired lateinit var jdbc: JdbcClient

    private fun funded(amount: Long): UUID {
        val wallet = ledger.ensureAccount(OwnerType.CUSTOMER, UUID.randomUUID(), AccountType.WALLET)
        ledger.post(EntryRequest("TOPUP", "t:$wallet", listOf(Leg(PlatformAccounts.EGYPT_POST_IN_TRANSIT, Side.DEBIT, amount), Leg(wallet, Side.CREDIT, amount))))
        return wallet
    }

    @Test
    fun `rejects unbalanced entries`() {
        val w = funded(1000)
        assertThrows<IllegalArgumentException> {
            ledger.post(EntryRequest("X", "u:$w", listOf(Leg(w, Side.DEBIT, 100), Leg(PlatformAccounts.SWNTQ_REVENUE, Side.CREDIT, 99))))
        }
    }

    @Test
    fun `never lets a wallet go negative`() {
        val w = funded(1000)
        assertThrows<InsufficientFunds> {
            ledger.post(EntryRequest("X", "n:$w", listOf(Leg(w, Side.DEBIT, 1001), Leg(PlatformAccounts.SWNTQ_REVENUE, Side.CREDIT, 1001))))
        }
        assertEquals(1000, ledger.balance(w))
    }

    @Test
    fun `same idempotency key posts once`() {
        val w = funded(1000)
        val req = EntryRequest("X", "i:$w", listOf(Leg(w, Side.DEBIT, 300), Leg(PlatformAccounts.SWNTQ_REVENUE, Side.CREDIT, 300)))
        val a = ledger.post(req); val b = ledger.post(req)
        assertEquals(a.id, b.id); assertTrue(b.replayed)
        assertEquals(700, ledger.balance(w))
    }

    @Test
    fun `ledger rows cannot be edited`() {
        funded(500)
        assertThrows<Exception> { jdbc.sql("UPDATE posting SET amount = 1").update() }
        assertThrows<Exception> { jdbc.sql("DELETE FROM journal_entry").update() }
    }

    @Test
    fun `concurrent spending from one wallet never overdraws`() {
        val w = funded(3_000)
        val merchant = ledger.ensureAccount(OwnerType.MERCHANT, UUID.randomUUID(), AccountType.MERCHANT_PENDING)
        val pool = Executors.newFixedThreadPool(16)
        val results = (1..60).map { n ->
            pool.submit(Callable {
                runCatching {
                    ledger.post(EntryRequest("PAY", "c:$w:$n", listOf(Leg(w, Side.DEBIT, 100), Leg(merchant, Side.CREDIT, 100))))
                }.isSuccess
            })
        }.map { it.get() }
        pool.shutdown()
        assertEquals(30, results.count { it })
        assertEquals(0, ledger.balance(w))
        assertEquals(3_000, ledger.balance(merchant))
        val (d, c) = ledger.trialBalance()
        assertEquals(d, c)
    }
}
