package com.swntq.platform

import org.springframework.boot.context.properties.ConfigurationProperties

/**
 * Product switches set per deployment.
 *
 * [storedValue]: a SWNTQ balance that customers top up with cash at a post office and pay from. Holding customer
 * money may need a Central Bank of Egypt licence, so it is off by default: customers then pay straight from their
 * Egypt Post account, refunds go back to that account, and cash top-ups are refused.
 */
@ConfigurationProperties("swntq.features")
data class FeaturesProperties(
    val storedValue: Boolean = false,
)
