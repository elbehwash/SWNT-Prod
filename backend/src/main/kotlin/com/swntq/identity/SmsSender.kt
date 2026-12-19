package com.swntq.identity

import org.slf4j.LoggerFactory
import org.springframework.stereotype.Component

/** Sends SMS. Replace the logging sender with an Egyptian SMS gateway before the pilot. */
interface SmsSender { fun send(phone: String, text: String) }

@Component
class LoggingSmsSender : SmsSender {
    private val log = LoggerFactory.getLogger(javaClass)
    override fun send(phone: String, text: String) {
        log.info("SMS to {}******: {}", phone.take(6), text.replace(Regex("\\d{6}"), "******"))
    }
}
