package com.swntq.payments

import org.springframework.boot.context.properties.ConfigurationProperties

/**
 * Wallet limits per KYC tier, in piastres. PLACEHOLDERS: the real CBE limits must come from Egypt Post
 * (the license holder) before the pilot.
 */
@ConfigurationProperties("swntq.limits")
data class LimitsProperties(
    val tiers: Map<Int, TierLimits> = mapOf(
        1 to TierLimits(perPayment = 500_000, daily = 2_000_000, maxBalance = 3_000_000),
        2 to TierLimits(perPayment = 3_000_000, daily = 6_000_000, maxBalance = 10_000_000),
    ),
    val intentTtlSeconds: Long = 300,
) {
    fun forTier(tier: Int) = tiers[tier] ?: tiers.getValue(1)
}

data class TierLimits(val perPayment: Long, val daily: Long, val maxBalance: Long)
