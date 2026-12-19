package com.swntq.platform

import com.swntq.calendar.WorkingDays
import com.swntq.common.CAIRO
import io.micrometer.core.instrument.Gauge
import io.micrometer.core.instrument.MeterRegistry
import org.slf4j.LoggerFactory
import org.springframework.jdbc.core.simple.JdbcClient
import org.springframework.scheduling.annotation.Scheduled
import org.springframework.stereotype.Component
import java.time.Clock
import java.time.LocalDate
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicLong

/**
 * Business gauges for monitoring and alerts (deploy/helm/swntq/templates/monitoring.yaml), read from the database once
 * a minute, never on scrape. Every pod publishes the same values; alerts take max() across pods.
 *
 *  swntq_recon_exceptions_open           differences with Egypt Post not yet closed
 *  swntq_recon_exceptions_overdue        ... past their contract deadline (3 working days)
 *  swntq_daily_report_overdue            daily reports not sent to Egypt Post by 09:00 Cairo on the next working day
 *  swntq_settlement_batches_review       settlement runs that need someone to look (failed payouts)
 *  swntq_eta_receipts_rejected_24h       e-receipts the Tax Authority rejected in the last day
 *  swntq_eta_receipts_backlog            e-receipts waiting more than an hour to be sent
 *  swntq_treasury_alerts_open            prefund alerts nobody acknowledged
 *  swntq_merchant_verifications_waiting  businesses waiting for review
 */
@Component
class BusinessMetrics(private val jdbc: JdbcClient, private val days: WorkingDays, private val clock: Clock, meters: MeterRegistry) {
    private val log = LoggerFactory.getLogger(javaClass)
    private val values = ConcurrentHashMap<String, AtomicLong>()

    init {
        listOf(
            "recon_exceptions_open", "recon_exceptions_overdue", "daily_report_overdue", "settlement_batches_review",
            "eta_receipts_rejected_24h", "eta_receipts_backlog", "treasury_alerts_open", "merchant_verifications_waiting",
        ).forEach { name ->
            val v = values.getOrPut(name) { AtomicLong(0) }
            Gauge.builder("swntq.$name", v) { it.get().toDouble() }.register(meters)
        }
    }

    @Scheduled(fixedDelayString = "\${swntq.metrics.business-interval-ms:60000}", initialDelayString = "\${swntq.metrics.business-initial-delay-ms:5000}")
    fun refresh() {
        try {
            val today = LocalDate.now(clock.withZone(CAIRO))
            set("recon_exceptions_open", count("SELECT COUNT(*) FROM reconciliation_exception WHERE status = 'OPEN'"))
            set("recon_exceptions_overdue", count("SELECT COUNT(*) FROM reconciliation_exception WHERE status = 'OPEN' AND due_date < CURRENT_DATE"))
            set("daily_report_overdue", overdueReports(today))
            set("settlement_batches_review", count("SELECT COUNT(*) FROM settlement_batch WHERE status = 'NEEDS_REVIEW'"))
            set("eta_receipts_rejected_24h", count("SELECT COUNT(*) FROM eta_receipt WHERE status = 'INVALID' AND created_at > now() - INTERVAL '1 day'"))
            set("eta_receipts_backlog", count("SELECT COUNT(*) FROM eta_receipt WHERE status IN ('QUEUED', 'BUILT') AND created_at < now() - INTERVAL '1 hour'"))
            set("treasury_alerts_open", count("SELECT COUNT(*) FROM treasury_alert WHERE NOT acknowledged"))
            set("merchant_verifications_waiting", count("SELECT COUNT(*) FROM merchant_verification WHERE status = 'SUBMITTED'"))
        } catch (e: Exception) {
            log.warn("Could not refresh business metrics", e)
        }
    }

    /** A report for business day B is due by 09:00 Cairo on the working day after B. */
    private fun overdueReports(today: LocalDate): Long {
        val hour = java.time.LocalTime.now(clock.withZone(CAIRO)).hour
        val unsent = jdbc.sql(
            "SELECT business_date FROM settlement_report WHERE submit_status NOT IN ('SUBMITTED', 'SENT') AND business_date > CURRENT_DATE - 30",
        ).query { rs, _ -> rs.getDate(1).toLocalDate() }.list()
        return unsent.count { b -> days.nextWorkingDay(b).let { due -> due < today || (due == today && hour >= 9) } }.toLong()
    }

    private fun count(sql: String): Long = jdbc.sql(sql).query(Long::class.java).single()
    private fun set(name: String, v: Long) = values.getValue(name).set(v)
}
