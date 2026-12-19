package com.swntq.notifications

import com.swntq.identity.caller
import com.swntq.merchant.MerchantService
import com.swntq.payments.PaymentCompleted
import com.swntq.pos.PosNotice
import org.springframework.transaction.event.TransactionalEventListener
import org.slf4j.LoggerFactory
import org.springframework.security.core.annotation.AuthenticationPrincipal
import org.springframework.security.oauth2.jwt.Jwt
import org.springframework.stereotype.Component
import org.springframework.web.bind.annotation.GetMapping
import org.springframework.web.bind.annotation.RestController
import org.springframework.web.servlet.mvc.method.annotation.SseEmitter
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.CopyOnWriteArrayList

/**
 * Live "payment received" events for merchant devices over Server-Sent Events.
 * Each pod holds the streams of the devices connected to it. Events reach every pod through Kafka
 * (MerchantEventsFromKafka) or, without Kafka, straight from the payment (MerchantEventsInProcess).
 */
/** Carries POS notices to every API pod (Kafka). Absent without Kafka: notices are then delivered in this pod only. */
fun interface PosNoticeRelay {
    fun publish(e: PosNotice)
}

@Component
class MerchantEventHub(private val relay: org.springframework.beans.factory.ObjectProvider<PosNoticeRelay>) {
    private val log = LoggerFactory.getLogger(javaClass)
    private val emitters = ConcurrentHashMap<UUID, CopyOnWriteArrayList<SseEmitter>>()

    fun subscribe(merchantId: UUID): SseEmitter {
        val emitter = SseEmitter(0L)
        val list = emitters.computeIfAbsent(merchantId) { CopyOnWriteArrayList() }
        list.add(emitter)
        val remove = Runnable { list.remove(emitter) }
        emitter.onCompletion(remove); emitter.onTimeout(remove); emitter.onError { remove.run() }
        emitter.send(SseEmitter.event().name("ready").data("ok"))
        return emitter
    }

    /** Recent payment ids: Kafka delivers at least once, a merchant screen should show each payment once. */
    private val recent = java.util.Collections.newSetFromMap(object : java.util.LinkedHashMap<UUID, Boolean>() {
        override fun removeEldestEntry(eldest: MutableMap.MutableEntry<UUID, Boolean>?) = size > 10_000
    })

    fun deliver(e: PaymentCompleted) {
        if (!synchronized(recent) { recent.add(e.paymentId) }) return
        emitters[e.merchantId]?.forEach { em ->
            try { em.send(SseEmitter.event().name("payment").id(e.paymentId.toString()).data(e)) }
            catch (ex: Exception) { log.debug("Dropping closed merchant stream", ex); em.complete() }
        }
    }

    /** Point-of-sale events (new online orders, kitchen and table changes), sent once the change is committed. */
    @TransactionalEventListener(fallbackExecution = true)
    fun onPos(e: PosNotice) {
        val r = relay.ifAvailable
        if (r == null) deliverPos(e)
        else try { r.publish(e) } catch (ex: Exception) {
            log.warn("POS notice not sent to other pods; delivering here only", ex); deliverPos(e)
        }
    }

    /** Push a POS notice to the merchant devices connected to this pod. */
    fun deliverPos(e: PosNotice) {
        emitters[e.merchantId]?.forEach { em ->
            try { em.send(SseEmitter.event().name(e.name).data(e.data)) }
            catch (ex: Exception) { log.debug("Dropping closed merchant stream", ex); em.complete() }
        }
    }
}

@RestController
class MerchantEventsController(private val hub: MerchantEventHub, private val merchants: MerchantService) {
    @GetMapping("/v1/merchant/events", produces = ["text/event-stream"])
    fun stream(@AuthenticationPrincipal jwt: Jwt): SseEmitter = hub.subscribe(merchants.requireByOwner(jwt.caller().userId).id)
}
