package com.swntq.notifications

import com.swntq.pos.PosNotice
import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Test
import org.springframework.beans.factory.support.StaticListableBeanFactory
import tools.jackson.databind.json.JsonMapper
import java.util.UUID

/** POS notices go to every API pod through the relay (Kafka) when there is one, else straight to this pod's devices. */
class PosNoticeFanOutTest {
    private val notice = PosNotice(UUID.randomUUID(), "orders", mapOf("orderId" to "o-1", "table" to 4))

    @Test
    fun `with a relay the notice is published, not delivered locally`() {
        val sent = mutableListOf<PosNotice>()
        val factory = StaticListableBeanFactory().apply { addBean("relay", PosNoticeRelay { sent += it }) }
        MerchantEventHub(factory.getBeanProvider(PosNoticeRelay::class.java)).onPos(notice)
        assertEquals(listOf(notice), sent)
    }

    @Test
    fun `a failing relay falls back to this pod`() {
        val factory = StaticListableBeanFactory().apply { addBean("relay", PosNoticeRelay { error("Kafka down") }) }
        MerchantEventHub(factory.getBeanProvider(PosNoticeRelay::class.java)).onPos(notice) // no exception
    }

    @Test
    fun `a notice survives the trip through Kafka as JSON`() {
        val json = JsonMapper.builder().findAndAddModules().build()
        val back = json.readValue(json.writeValueAsString(notice), PosNotice::class.java)
        assertEquals(notice.merchantId, back.merchantId)
        assertEquals(notice.name, back.name)
        assertEquals(4, back.data["table"])
    }
}
