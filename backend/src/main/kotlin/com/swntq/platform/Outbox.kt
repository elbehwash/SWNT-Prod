package com.swntq.platform

import com.swntq.notifications.MerchantEventHub
import com.swntq.notifications.PosNoticeRelay
import com.swntq.payments.PaymentCompleted
import com.swntq.pos.PosNotice
import org.apache.kafka.clients.admin.NewTopic
import org.slf4j.LoggerFactory
import org.springframework.boot.autoconfigure.condition.ConditionalOnProperty
import org.springframework.context.annotation.Bean
import org.springframework.context.annotation.Configuration
import org.springframework.context.event.EventListener
import org.springframework.jdbc.core.simple.JdbcClient
import org.springframework.kafka.annotation.KafkaListener
import org.springframework.kafka.config.TopicBuilder
import org.springframework.kafka.core.KafkaTemplate
import org.springframework.scheduling.annotation.Scheduled
import org.springframework.stereotype.Component
import org.springframework.transaction.support.TransactionTemplate
import tools.jackson.databind.ObjectMapper
import java.util.concurrent.TimeUnit

/** Kafka topic for an outbox topic name: payment.completed -> swntq.payment.completed */
fun kafkaTopic(outboxTopic: String) = "swntq.$outboxTopic"

@Configuration
@ConditionalOnProperty(name = ["swntq.kafka.enabled"], havingValue = "true")
class KafkaTopics {
    /** 12 partitions keyed by merchant: per-merchant order is kept and consumers can scale to 12. */
    @Bean
    fun paymentCompletedTopic(): NewTopic = TopicBuilder.name(kafkaTopic("payment.completed")).partitions(12)
        .config("retention.ms", TimeUnit.DAYS.toMillis(7).toString()).build()

    /** POS screen refresh signals (orders, kitchen, tables). No money: short retention, sent straight after commit. */
    @Bean
    fun posNoticeTopic(): NewTopic = TopicBuilder.name(POS_NOTICE_TOPIC).partitions(12)
        .config("retention.ms", TimeUnit.HOURS.toMillis(1).toString()).build()
}

const val POS_NOTICE_TOPIC = "swntq.pos.notice"

/**
 * POS notices (new online order, kitchen ticket, table change) for every API pod: the kitchen screen and the till of
 * one shop are often connected to different pods. Published after the change commits; each pod reads the topic in its
 * own consumer group and pushes to the devices connected to it. A lost notice only delays a screen refresh.
 */
@Component
@ConditionalOnProperty(name = ["swntq.kafka.enabled"], havingValue = "true")
class KafkaPosNotices(
    private val kafka: KafkaTemplate<String, String>,
    private val hub: MerchantEventHub,
    private val json: ObjectMapper,
) : PosNoticeRelay {
    override fun publish(e: PosNotice) {
        kafka.send(POS_NOTICE_TOPIC, e.merchantId.toString(), json.writeValueAsString(e))
    }

    @KafkaListener(
        topics = [POS_NOTICE_TOPIC],
        groupId = "\${swntq.kafka.broadcast-group}-pos",
        properties = ["auto.offset.reset=latest"],
    )
    fun onNotice(payload: String) = hub.deliverPos(json.readValue(payload, PosNotice::class.java))
}

/**
 * Transactional outbox relay. A payment writes its event to outbox_event in the same database transaction as the
 * ledger posting, so an event exists if and only if the money moved. This relay ships those rows to Kafka
 * (at least once; consumers de-duplicate by payment id) and marks them published.
 * SKIP LOCKED lets several relays share the work without sending a row twice at the same time.
 */
@Component
@ConditionalOnProperty(name = ["swntq.kafka.enabled", "swntq.jobs.enabled"], havingValue = "true")
class OutboxRelay(
    private val jdbc: JdbcClient,
    private val kafka: KafkaTemplate<String, String>,
    private val tx: TransactionTemplate,
) {
    private val log = LoggerFactory.getLogger(javaClass)

    @Scheduled(fixedDelayString = "\${swntq.outbox.poll-ms:200}")
    fun relay() {
        while (relayBatch(500) == 500) { /* drain the backlog quickly after a pause */ }
    }

    fun relayBatch(size: Int): Int = tx.execute {
        val rows = jdbc.sql(
            "SELECT id, topic, key, payload FROM outbox_event WHERE published_at IS NULL ORDER BY id LIMIT ? FOR UPDATE SKIP LOCKED",
        ).param(size).query { rs, _ -> listOf(rs.getLong(1), rs.getString(2), rs.getString(3), rs.getString(4)) }.list()
        if (rows.isEmpty()) return@execute 0
        val sends = rows.map { r -> kafka.send(kafkaTopic(r[1] as String), r[2] as String, r[3] as String) }
        sends.forEach { it.get(10, TimeUnit.SECONDS) } // any failure rolls back: rows stay unpublished and are retried
        jdbc.sql("UPDATE outbox_event SET published_at = now() WHERE id = ANY(?)")
            .param(rows.map { it[0] as Long }.toTypedArray()).update()
        rows.size
    }!!.also { if (it > 0) log.debug("Relayed {} outbox events", it) }
}

/**
 * Live "payment received" for merchant screens across all API pods: every pod reads the payment topic in its own
 * consumer group (broadcast) and pushes to the merchant devices connected to it.
 */
@Component
@ConditionalOnProperty(name = ["swntq.kafka.enabled"], havingValue = "true")
class MerchantEventsFromKafka(private val hub: MerchantEventHub, private val json: ObjectMapper) {
    @KafkaListener(
        topics = ["swntq.payment.completed"],
        groupId = "\${swntq.kafka.broadcast-group}",
        properties = ["auto.offset.reset=latest"],
    )
    fun onPayment(payload: String) = hub.deliver(json.readValue(payload, PaymentCompleted::class.java))
}

/** Without Kafka (tests, single pod) the event goes straight from the payment to this pod's merchant screens. */
@Component
@ConditionalOnProperty(name = ["swntq.kafka.enabled"], havingValue = "false", matchIfMissing = true)
class MerchantEventsInProcess(private val hub: MerchantEventHub) {
    @EventListener
    fun onPayment(e: PaymentCompleted) = hub.deliver(e)
}
