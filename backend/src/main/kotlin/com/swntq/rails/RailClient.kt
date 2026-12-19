package com.swntq.rails

import com.swntq.common.args
import com.swntq.integrations.IntegrationConfig
import com.swntq.integrations.IntegrationStore
import org.slf4j.LoggerFactory
import org.springframework.jdbc.core.simple.JdbcClient
import org.springframework.stereotype.Component
import tools.jackson.databind.ObjectMapper
import java.time.Clock
import java.time.LocalDate
import java.util.UUID
import java.util.concurrent.CompletableFuture
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.TimeoutException
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicLong

/**
 * Calls Egypt Post with a timeout and a circuit breaker, and records every call in rail_transaction.
 * Services use this, never the gateway directly, so a slow or failing partner cannot stall the platform.
 */
@Component
class RailClient(
    private val gateway: EgyptPostGateway,
    private val store: IntegrationStore,
    private val props: RailsProperties,
    private val jdbc: JdbcClient,
    private val json: ObjectMapper,
    private val clock: Clock,
    private val meters: io.micrometer.core.instrument.MeterRegistry,
) {
    private val log = LoggerFactory.getLogger(javaClass)
    private val executor = Executors.newVirtualThreadPerTaskExecutor()
    private val failures = AtomicInteger(0)
    private val openUntil = AtomicLong(0)
    /** Bulkhead: at most this many Egypt Post calls in flight; a slow partner cannot tie up every request thread. */
    private val inFlight = java.util.concurrent.Semaphore(props.egyptPost.maxConcurrentCalls)

    fun linkAccount(req: LinkAccountRequest) =
        call("LINK_ACCOUNT", req.idempotencyKey, null, req.copy(nationalId = "***")) { gateway.linkAccount(req) }
    fun mandateStatus(ref: String) = call("MANDATE_STATUS", "mandate:$ref:${clock.millis()}", null, ref) { gateway.mandateStatus(ref) }
    fun balanceInquiry(ref: String, amount: Long) =
        call("BALANCE_INQUIRY", "inq:$ref:${clock.millis()}", amount, ref) { gateway.balanceInquiry(ref, amount) }
    fun debitCustomer(req: DebitRequest) = call("DEBIT_CUSTOMER", req.idempotencyKey, req.amount, req) { gateway.debitCustomer(req) }
    fun reverseDebit(req: ReverseRequest) = call("REVERSE_DEBIT", req.idempotencyKey, null, req) { gateway.reverseDebit(req) }
    fun transferToAccount(req: TransferRequest) =
        call("TRANSFER", req.idempotencyKey, req.amount, req) { gateway.transferToAccount(req) }
    fun swntqAccountBalance() = call("SWNTQ_BALANCE", "bal:${clock.millis()}", null, "") { gateway.swntqAccountBalance() }
    fun submitSettlementReport(date: LocalDate, csv: String) =
        call("SETTLEMENT_REPORT", "report:$date", null, date) { gateway.submitSettlementReport(date, csv) }
    fun fetchStatement(date: LocalDate) = call("STATEMENT", "statement:$date", null, date) { gateway.fetchStatement(date) }

    fun breakerOpen(): Boolean = clock.millis() < openUntil.get()

    init {
        io.micrometer.core.instrument.Gauge.builder("swntq.egypt_post.breaker_open", this) { if (it.breakerOpen()) 1.0 else 0.0 }.register(meters)
    }

    private fun <T> call(op: String, key: String, amount: Long?, logged: Any, fn: () -> RailResult<T>): RailResult<T> {
        val started = clock.millis()
        val cfg = store.config(EgyptPostIntegration.KEY)
        val result: RailResult<T> = if (!cfg.enabled) {
            RailResult.Unavailable("Egypt Post is switched off in the console")
        } else if (breakerOpen()) {
            RailResult.Unavailable("Egypt Post circuit open")
        } else if (!inFlight.tryAcquire()) {
            RailResult.Unavailable("Egypt Post busy")
        } else try {
            try {
                val r = CompletableFuture.supplyAsync({ fn() }, executor).get(cfg.long("timeoutMs", 3000), TimeUnit.MILLISECONDS)
                failures.set(0)
                r
            } catch (e: TimeoutException) {
                trip(cfg); RailResult.Unavailable("Egypt Post timed out")
            } catch (e: Exception) {
                if (e.cause is UnsupportedOperationException) {
                    // An operation Egypt Post has no endpoint for yet: say so, and leave the breaker alone so payments keep working.
                    RailResult.Unavailable("Egypt Post has no API for this yet", unsupported = true)
                } else if (e.cause is org.springframework.dao.DataAccessException || e.cause is java.sql.SQLException) {
                    // Our own database was busy, not Egypt Post: refuse this call, but never stop everyone's payments for it.
                    log.warn("Egypt Post call {} could not read SWNTQ's database", op, e)
                    RailResult.Unavailable("SWNTQ is busy. Try again")
                } else {
                    log.warn("Egypt Post call {} failed", op, e)
                    trip(cfg); RailResult.Unavailable("Egypt Post error: ${e.cause?.message ?: e.message}")
                }
            }
        } finally {
            inFlight.release()
        }
        val ms = clock.millis() - started
        record(op, key, amount, logged, result, ms.toInt())
        val status = when (result) {
            is RailResult.Success -> "success"
            is RailResult.Declined -> "declined"
            is RailResult.Unavailable -> if (result.unsupported) "unsupported" else "unavailable"
        }
        meters.counter("swntq.egypt_post.calls", "operation", op, "status", status).increment()
        io.micrometer.core.instrument.Timer.builder("swntq.egypt_post.duration").tag("operation", op).publishPercentileHistogram()
            .register(meters).record(java.time.Duration.ofMillis(ms))
        return result
    }

    private fun trip(cfg: IntegrationConfig) {
        if (failures.incrementAndGet() >= cfg.long("breakerFailureThreshold", 5)) {
            val ms = cfg.long("breakerOpenSeconds", 30) * 1000
            openUntil.set(clock.millis() + ms)
            failures.set(0)
            log.error("Egypt Post circuit opened for {} ms", ms)
        }
    }

    private fun record(op: String, key: String, amount: Long?, req: Any, result: RailResult<*>, ms: Int) {
        val (status, ref) = when (result) {
            is RailResult.Success -> "SUCCESS" to externalRef(result.value)
            is RailResult.Declined -> "DECLINED" to null
            is RailResult.Unavailable -> "UNAVAILABLE" to null
        }
        val response = if (result is RailResult.Success && result.value is EgyptPostStatement) "statement" else json.writeValueAsString(result)
        try {
            jdbc.sql(
                """INSERT INTO rail_transaction (id, rail, operation, idempotency_key, status, external_ref, amount,
                   request, response, duration_ms) VALUES (?, 'EGYPT_POST', ?, ?, ?, ?, ?, ?, ?, ?)""",
            ).args(UUID.randomUUID(), op, key, status, ref, amount, json.writeValueAsString(req), response, ms).update()
        } catch (e: Exception) {
            log.error("Could not record rail transaction {} {}", op, key, e)
        }
    }

    private fun externalRef(v: Any?): String? = when (v) {
        is DebitApproved -> v.debitRef
        is TransferReceipt -> v.transferRef
        is AccountLink -> v.accountRef
        is String -> v
        else -> null
    }
}
