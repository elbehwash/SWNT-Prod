package com.swntq.rails

import org.springframework.boot.context.properties.ConfigurationProperties

@ConfigurationProperties("swntq.rails")
data class RailsProperties(val egyptPost: EgyptPost = EgyptPost()) {
    data class EgyptPost(
        val mode: String = "mock",
        val baseUrl: String = "",
        val timeoutMs: Long = 3000,
        val mockLatencyMs: Long = 50,
        /** Opening balance of SWNTQ's Egypt Post account in the mock (prefunding), piastres. */
        val mockOpeningBalance: Long = 100_000_000,
        /** Shared secret Egypt Post uses to sign its calls to SWNTQ (plus mutual TLS at the gateway). From Vault. */
        val inboundHmacSecret: String = "",
        /** Max age of an inbound request timestamp, to stop replays. */
        val inboundMaxSkewSeconds: Long = 300,
        val breakerFailureThreshold: Int = 5,
        val breakerOpenMs: Long = 30_000,
        val maxConcurrentCalls: Int = 200,
    )
}
