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
        assertEquals(181, fees.merchantFee(12_050, null))                              // 1.5% default merchant fee
        assertEquals(60, fees.merchantFee(12_050, 50))                                 // per-merchant override
    }

    @Test
    fun `a price change applies only from its effective date`() {
        val from = OffsetDateTime.now(ZoneOffset.UTC).plusDays(20)
        fees.add(NewFeeRule(FeeCodes.EGYPT_POST_IN_APP_DEBIT, rateBps = BigDecimal("10"), fixedAmount = 50, effectiveFrom = from))
        assertEquals(0, fees.fee(FeeCodes.EGYPT_POST_IN_APP_DEBIT, 100_000))
        assertEquals(150, fees.fee(FeeCodes.EGYPT_POST_IN_APP_DEBIT, 100_000, from.plusHours(1).toInstant()))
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
