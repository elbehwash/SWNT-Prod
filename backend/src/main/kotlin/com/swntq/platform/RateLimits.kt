package com.swntq.platform

import com.swntq.common.ApiException
import io.micrometer.core.instrument.MeterRegistry
import jakarta.servlet.FilterChain
import jakarta.servlet.http.HttpServletRequest
import jakarta.servlet.http.HttpServletResponse
import org.slf4j.LoggerFactory
import org.springframework.beans.factory.ObjectProvider
import org.springframework.boot.context.properties.ConfigurationProperties
import org.springframework.data.redis.core.StringRedisTemplate
import org.springframework.data.redis.core.script.RedisScript
import org.springframework.http.HttpStatus
import org.springframework.security.core.context.SecurityContextHolder
import org.springframework.security.oauth2.jwt.Jwt
import org.springframework.stereotype.Component
import org.springframework.web.filter.OncePerRequestFilter
import java.time.Clock
import java.time.Duration
import java.util.concurrent.ConcurrentHashMap

class TooManyRequests(message: String) : ApiException(HttpStatus.TOO_MANY_REQUESTS, "rate_limited", message)

@ConfigurationProperties("swntq.rate-limits")
data class RateLimitProperties(
    /** Valkey/Redis shared by all pods. Off = each pod counts on its own (tests, single-node dev). */
    val redisEnabled: Boolean = false,
    val anonymousPerIpPerMinute: Int = 120,
    val userPerMinute: Int = 300,
    val paymentsPerUserPerMinute: Int = 20,
    val otpPerPhonePer10Minutes: Int = 3,
    val otpPerPhonePerDay: Int = 10,
    val otpPerIpPerHour: Int = 30,
)

/**
 * Fixed-window counters. With Valkey the count is shared by every API pod; if Valkey is unreachable we fall
 * back to a per-pod counter (still limits, never blocks everyone) and count the fallback in metrics.
 */
@Component
class RateLimiter(
    private val props: RateLimitProperties,
    private val redis: ObjectProvider<StringRedisTemplate>,
    private val meters: MeterRegistry,
    private val clock: Clock,
) {
    private val log = LoggerFactory.getLogger(javaClass)
    private val local = ConcurrentHashMap<String, Long>()
    private val script = RedisScript.of(
        "local n = redis.call('INCR', KEYS[1]) if n == 1 then redis.call('PEXPIRE', KEYS[1], ARGV[1]) end return n",
        Long::class.java,
    )

    /** Counts one hit; throws [TooManyRequests] when [limit] hits in [window] are exceeded. */
    fun check(name: String, subject: String, limit: Int, window: Duration, message: String) {
        val bucket = clock.millis() / window.toMillis()
        val key = "rl:$name:$subject:$bucket"
        val count = count(key, window)
        if (count > limit) {
            meters.counter("swntq.rate_limited", "rule", name).increment()
            throw TooManyRequests(message)
        }
    }

    private fun count(key: String, window: Duration): Long {
        if (props.redisEnabled) {
            try {
                return redis.getObject().execute(script, listOf(key), window.toMillis().toString()) ?: 0
            } catch (e: Exception) {
                meters.counter("swntq.rate_limit_fallback").increment()
                log.warn("Rate limiter: Valkey unreachable, counting locally ({})", e.message)
            }
        }
        if (local.size > 100_000) local.clear() // old windows; a reset only ever loosens limits briefly
        return local.merge(key, 1L, Long::plus)!!
    }
}

/**
 * API-wide limits applied after authentication: per user when signed in, per client IP otherwise,
 * plus a tighter limit on paying. The gateway adds a coarse per-IP limit in front of this.
 */
class ApiRateLimitFilter(private val limiter: RateLimiter, private val props: RateLimitProperties) : OncePerRequestFilter() {
    override fun shouldNotFilter(request: HttpServletRequest) = !request.requestURI.startsWith("/v1/")

    override fun doFilterInternal(request: HttpServletRequest, response: HttpServletResponse, chain: FilterChain) {
        val user = (SecurityContextHolder.getContext().authentication?.principal as? Jwt)?.subject
        val minute = Duration.ofMinutes(1)
        try {
            if (user == null) {
                limiter.check("anon", request.remoteAddr, props.anonymousPerIpPerMinute, minute, "Too many requests. Try again in a minute")
            } else {
                limiter.check("user", user, props.userPerMinute, minute, "Too many requests. Try again in a minute")
                if (request.method == "POST" && request.requestURI == "/v1/payments") {
                    limiter.check("pay", user, props.paymentsPerUserPerMinute, minute, "Too many payments in a short time. Wait a minute")
                }
            }
        } catch (e: TooManyRequests) {
            response.status = 429
            response.setHeader("Retry-After", "60")
            response.contentType = "application/json"
            response.writer.write("""{"error":{"code":"rate_limited","message":"${e.message}"}}""")
            return
        }
        chain.doFilter(request, response)
    }
}
