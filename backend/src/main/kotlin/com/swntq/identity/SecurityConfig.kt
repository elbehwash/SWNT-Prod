package com.swntq.identity

import com.swntq.platform.ApiRateLimitFilter
import com.swntq.platform.RateLimitProperties
import com.swntq.platform.RateLimiter
import org.springframework.security.oauth2.server.resource.web.authentication.BearerTokenAuthenticationFilter
import com.nimbusds.jose.jwk.source.ImmutableSecret
import org.springframework.boot.context.properties.ConfigurationProperties
import org.springframework.context.annotation.Bean
import org.springframework.context.annotation.Configuration
import org.springframework.http.HttpMethod
import com.swntq.console.ConsoleRole
import org.springframework.security.config.annotation.web.builders.HttpSecurity
import org.springframework.security.config.http.SessionCreationPolicy
import org.springframework.security.core.authority.SimpleGrantedAuthority
import org.springframework.security.oauth2.jose.jws.MacAlgorithm
import org.springframework.security.oauth2.jwt.JwtDecoder
import org.springframework.security.oauth2.jwt.JwtEncoder
import org.springframework.security.oauth2.jwt.NimbusJwtDecoder
import org.springframework.security.oauth2.jwt.NimbusJwtEncoder
import org.springframework.security.oauth2.server.resource.authentication.JwtAuthenticationConverter
import org.springframework.security.web.SecurityFilterChain
import javax.crypto.spec.SecretKeySpec

@ConfigurationProperties("swntq.security")
data class SecurityProperties(
    /** HMAC key for access tokens, at least 32 bytes. From Vault in production, never committed. */
    val jwtSecret: String,
    val accessTokenMinutes: Long = 15,
    val refreshTokenDays: Long = 30,
    /** Dev only: return the OTP in the API response instead of sending an SMS. */
    val otpDevEcho: Boolean = false,
    /** AES-256 key (base64, 32 bytes) for field-level encryption of national IDs. From Vault in production. */
    val dataKey: String,
    /** HMAC key for national-ID lookup hashes, at least 32 characters. From Vault in production. */
    val lookupPepper: String,
    /** AES-256 key (base64, 32 bytes) for integration secrets and console authenticator seeds. From Vault; falls back to data-key. */
    val configKey: String? = null,
    /** Require a device signature on payment requests. Off only in local tests of raw HTTP. */
    val requireDeviceSignature: Boolean = true,
)

@Configuration
class SecurityConfig(private val props: SecurityProperties, rails: com.swntq.rails.RailsProperties) {
    init {
        // Test switches must never reach real money: refuse to start rather than hand out sign-in codes or skip signatures.
        if (rails.egyptPost.mode == "live") {
            require(!props.otpDevEcho) { "OTP_DEV_ECHO must be false when Egypt Post mode is live" }
            require(props.requireDeviceSignature) { "Device signatures cannot be switched off when Egypt Post mode is live" }
        }
    }
    private val key by lazy {
        require(props.jwtSecret.length >= 32) { "swntq.security.jwt-secret must be at least 32 characters" }
        SecretKeySpec(props.jwtSecret.toByteArray(), "HmacSHA256")
    }

    @Bean
    fun jwtEncoder(): JwtEncoder = NimbusJwtEncoder(ImmutableSecret(key))

    @Bean
    fun jwtDecoder(): JwtDecoder = NimbusJwtDecoder.withSecretKey(key).macAlgorithm(MacAlgorithm.HS256).build()

    @Bean
    fun filterChain(http: HttpSecurity, limiter: RateLimiter, limits: RateLimitProperties): SecurityFilterChain {
        val converter = JwtAuthenticationConverter().apply {
            setJwtGrantedAuthoritiesConverter { jwt ->
                // Console staff carry their console role too (VIEWER < OPERATOR < ADMIN), as ROLE_CONSOLE_<role> and every lower one.
                val console = jwt.getClaimAsString("crole")?.let { ConsoleRole.valueOf(it) }
                listOf(SimpleGrantedAuthority("ROLE_" + jwt.getClaimAsString("role"))) +
                    ConsoleRole.entries.filter { console != null && it <= console }.map { SimpleGrantedAuthority("ROLE_CONSOLE_${it.name}") }
            }
        }
        http
            .csrf { it.disable() } // stateless API with bearer tokens, no cookies
            .sessionManagement { it.sessionCreationPolicy(SessionCreationPolicy.STATELESS) }
            .authorizeHttpRequests {
                it.requestMatchers("/v1/auth/otp/**", "/v1/auth/refresh").permitAll()
                // Health and metrics are served on the separate management port, which only the kubelet
                // and the monitoring namespace can reach (network policy); the public gateway never routes to it.
                it.requestMatchers("/actuator/health", "/actuator/health/**", "/actuator/prometheus").permitAll()
                // Egypt Post's calls are authenticated by HMAC signature (and mutual TLS at the gateway), not by user tokens.
                it.requestMatchers("/partner/egypt-post/**").permitAll()
                // A payment link's preview page: who is asking and how much. Paying still needs the customer's sign-in.
                it.requestMatchers(HttpMethod.GET, "/v1/links/*").permitAll()
                // Back-office console: password + authenticator sign-in is public; everything else needs a console session.
                it.requestMatchers("/v1/console-auth/login", "/v1/console-auth/mfa", "/v1/console-auth/enrol").permitAll()
                it.requestMatchers("/v1/console-auth/**").hasRole("CONSOLE_VIEWER")
                it.requestMatchers(HttpMethod.GET, "/v1/admin/**").hasRole("CONSOLE_VIEWER")
                it.requestMatchers("/v1/admin/fees/**", "/v1/admin/calendar/**", "/v1/admin/console-users/**").hasRole("CONSOLE_ADMIN")
                it.requestMatchers("/v1/admin/**").hasRole("CONSOLE_OPERATOR")
                it.requestMatchers("/v1/merchant/**", "/v1/pos/**").hasRole("MERCHANT")
                it.requestMatchers("/v1/shops/**", "/v1/orders/**", "/v1/bookings/**").hasRole("CUSTOMER")
                it.requestMatchers("/v1/wallet/**", "/v1/payments/**", "/v1/qr/**").hasRole("CUSTOMER")
                it.anyRequest().authenticated()
            }
            .oauth2ResourceServer { rs -> rs.jwt { it.jwtAuthenticationConverter(converter) } }
            .addFilterAfter(ApiRateLimitFilter(limiter, limits), BearerTokenAuthenticationFilter::class.java)
        return http.build()
    }
}
