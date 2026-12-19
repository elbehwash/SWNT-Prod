package com.swntq

import com.swntq.calendar.WorkingDays
import com.swntq.fees.FeeCodes
import com.swntq.fees.FeeService
import com.swntq.fees.NewFeeRule
import org.junit.jupiter.api.Test
import org.springframework.beans.factory.annotation.Autowired
import org.springframework.boot.test.context.SpringBootTest
import org.springframework.context.annotation.Import
import org.springframework.test.context.ActiveProfiles
import java.math.BigDecimal
import java.time.LocalDate
import java.time.OffsetDateTime
import java.time.ZoneOffset
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertTrue

/** Rules taken from the signed Egypt Post contract (11 Feb 2024) and Annex 2 (11 Feb 2026). */
@SpringBootTest
@ActiveProfiles("test")
@Import(CleanDatabase::class)
class ContractRulesTest {
    @Autowired lateinit var fees: FeeService
    @Autowired lateinit var days: WorkingDays

    @Test
    fun `cash collection fee is 0_07 percent plus EGP 1 with an EGP 6 minimum`() {
        assertEquals(600, fees.fee(FeeCodes.EGYPT_POST_CASH_COLLECTION, 50_000))       // EGP 500 -> minimum EGP 6
        assertEquals(600, fees.fee(FeeCodes.EGYPT_POST_CASH_COLLECTION, 714_286))      // about EGP 7,143 -> still EGP 6
        assertEquals(800, fees.fee(FeeCodes.EGYPT_POST_CASH_COLLECTION, 1_000_000))    // EGP 10,000 -> 7 + 1 = EGP 8
        assertEquals(0, fees.fee(FeeCodes.EGYPT_POST_IN_APP_DEBIT, 50_000))            // not agreed yet
        assertEquals(121, fees.merchantFee(12_050, null))                              // 1% default merchant fee (half-up)
        assertEquals(60, fees.merchantFee(12_050, 50))                                 // per-merchant override
    }

    @Test
    fun `a price change applies only from its effective date`() {
        val from = OffsetDateTime.now(ZoneOffset.UTC).plusDays(20)
        val alice = java.util.UUID.randomUUID()
        val bob = java.util.UUID.randomUUID()
        val proposed = fees.propose(alice, NewFeeRule(FeeCodes.EGYPT_POST_IN_APP_DEBIT, rateBps = BigDecimal("10"), fixedAmount = 50, effectiveFrom = from))
        // Not in force until a second admin approves it.
        assertEquals(0, fees.fee(FeeCodes.EGYPT_POST_IN_APP_DEBIT, 100_000, from.plusHours(1).toInstant()))
        val selfApprove = kotlin.runCatching { fees.decide(alice, proposed.id, true) }.exceptionOrNull()
        assertEquals("four_eyes", (selfApprove as com.swntq.common.ApiException).code)
        fees.decide(bob, proposed.id, true)
        assertEquals(0, fees.fee(FeeCodes.EGYPT_POST_IN_APP_DEBIT, 100_000))
        assertEquals(150, fees.fee(FeeCodes.EGYPT_POST_IN_APP_DEBIT, 100_000, from.plusHours(1).toInstant()))
    }

    @Test
    fun `SWNTQ's merchant fee is shared 70-30 with Egypt Post`() {
        val split = fees.merchantFeeSplit(50_000, null)        // EGP 500 sale
        assertEquals(500, split.fee)                           // 1% = EGP 5
        assertEquals(150, split.egyptPostShare)                // 30% of the fee = EGP 1.50
        assertEquals(350, split.swntqShare)                    // SWNTQ keeps EGP 3.50
        val odd = fees.merchantFeeSplit(12_050, null)          // fee 121 -> share 36.3 -> 36
        assertEquals(36, odd.egyptPostShare)
        assertEquals(85, odd.swntqShare)
    }

    @Test
    fun `a rejected or self-approved price never applies`() {
        val from = OffsetDateTime.now(ZoneOffset.UTC).plusDays(30)
        val a = java.util.UUID.randomUUID()
        val r = fees.propose(a, NewFeeRule(FeeCodes.EGYPT_POST_FEE_SHARE, rateBps = BigDecimal("5000"), effectiveFrom = from))
        fees.decide(java.util.UUID.randomUUID(), r.id, false)
        assertEquals(1_500, fees.merchantFeeSplit(500_000, null, from.plusDays(1).toInstant()).egyptPostShare)   // still 30% of EGP 50
        val tooMuch = kotlin.runCatching {
            fees.propose(a, NewFeeRule(FeeCodes.EGYPT_POST_FEE_SHARE, rateBps = BigDecimal("10001"), effectiveFrom = from))
        }.exceptionOrNull()
        assertEquals("invalid_fee", (tooMuch as com.swntq.common.ApiException).code)
    }

    @Test
    fun `working days skip Friday, Saturday and holidays`() {
        val friday = LocalDate.of(2026, 12, 11)
        assertFalse(days.isWorkingDay(friday))
        assertFalse(days.isWorkingDay(friday.plusDays(1)))
        assertEquals(LocalDate.of(2026, 12, 13), days.onOrAfter(friday))               // Friday collections count on Sunday
        assertEquals(LocalDate.of(2026, 12, 13), days.nextWorkingDay(LocalDate.of(2026, 12, 10)))  // Thursday -> Sunday
        assertTrue(days.isHoliday(LocalDate.of(2027, 1, 7)))
        assertEquals(LocalDate.of(2027, 1, 10), days.nextWorkingDay(LocalDate.of(2027, 1, 6)))     // Wed -> skip Thu holiday -> Sun
        assertEquals(LocalDate.of(2026, 12, 16), days.plusWorkingDays(LocalDate.of(2026, 12, 13), 3))
    }

    @Test
    fun `early transfer costs the CBE overnight rate over 360 days`() {
        assertEquals(583, days.earlyTransferCost(1_000_000, BigDecimal("21.0"), 1))   // EGP 10,000 one day early at 21%
    }
}
