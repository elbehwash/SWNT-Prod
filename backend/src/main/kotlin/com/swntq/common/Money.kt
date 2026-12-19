package com.swntq.common

import java.math.BigDecimal
import java.math.RoundingMode

/** Amounts travel as piastres (Long). 1 EGP = 100 piastres. */
object Money {
    fun toEgp(piastres: Long): BigDecimal = BigDecimal.valueOf(piastres, 2)

    /** Fee in basis points, rounded half-up to the nearest piastre. */
    fun fee(amount: Long, bps: Int): Long =
        BigDecimal.valueOf(amount).multiply(BigDecimal.valueOf(bps.toLong()))
            .divide(BigDecimal.valueOf(10_000), 0, RoundingMode.HALF_UP).longValueExact()
}
