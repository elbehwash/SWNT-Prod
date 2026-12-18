package com.swntq.payments

import com.swntq.common.args
import com.swntq.common.BadRequest
import com.swntq.common.NotFound
import com.swntq.identity.caller
import com.swntq.merchant.MerchantService
import org.springframework.boot.context.properties.ConfigurationProperties
import org.springframework.jdbc.core.simple.JdbcClient
import org.springframework.security.core.annotation.AuthenticationPrincipal
import org.springframework.security.oauth2.jwt.Jwt
import org.springframework.stereotype.Service
import org.springframework.web.bind.annotation.DeleteMapping
import org.springframework.web.bind.annotation.GetMapping
import org.springframework.web.bind.annotation.PathVariable
import org.springframework.web.bind.annotation.PostMapping
import org.springframework.web.bind.annotation.RequestBody
import org.springframework.web.bind.annotation.RequestMapping
import org.springframework.web.bind.annotation.RequestParam
import org.springframework.web.bind.annotation.RestController
import java.security.SecureRandom
import java.sql.Timestamp
import java.time.Clock
import java.time.Duration
import java.time.Instant
import java.util.UUID

/** [baseUrl]: where a link opens: the customer app's web page, which also hands the link to the installed app. */
@ConfigurationProperties("swntq.links")
data class LinkProperties(
    val baseUrl: String = "https://pay.swntq.com",
    val defaultHours: Long = 72,
    val maxHours: Long = 24 * 30,
)

data class CreateLinkBody(val amount: Long, val note: String? = null, val expiresInHours: Long? = null, val customerPhone: String? = null)

data class PaymentLink(
    val id: UUID, val code: String, val url: String, val amount: Long, val note: String?, val customerPhone: String?,
    val status: IntentStatus, val expiresAt: Instant, val createdAt: Instant, val paidAt: Instant?, val payerName: String?,
    /** Ready-to-send text for WhatsApp or SMS. */
    val shareText: String,
)

/** What anyone holding the link sees before signing in: enough to recognise the request, nothing about the merchant's account. */
data class LinkPreview(val merchantName: String, val amount: Long, val note: String?, val status: IntentStatus, val expiresAt: Instant, val url: String)

/**
 * Payment links: the merchant creates a request for an amount and shares it; the customer opens it in the SWNTQ app
 * and pays from their Egypt Post account like any other payment (same limits, PIN, device signature, fee and share).
 * A link is a payment_intent of kind LINK, so it is paid at most once and the existing payment flow does the rest.
 */
@Service
class PaymentLinkService(
    private val jdbc: JdbcClient,
    private val merchants: MerchantService,
    private val props: LinkProperties,
    private val clock: Clock,
) {
    private val random = SecureRandom()

    fun create(ownerId: UUID, userId: UUID, b: CreateLinkBody): PaymentLink {
        if (b.amount <= 0) throw BadRequest("invalid_amount", "Amount must be positive")
        val hours = b.expiresInHours ?: props.defaultHours
        if (hours !in 1..props.maxHours) throw BadRequest("invalid_expiry", "A link lasts from 1 hour to ${props.maxHours / 24} days")
        val phone = b.customerPhone?.filter { it.isDigit() || it == '+' }?.ifEmpty { null }
        if (phone != null && phone.length !in 8..15) throw BadRequest("invalid_phone", "Check the phone number")
        val m = merchants.requireByOwner(ownerId)
        val id = UUID.randomUUID()
        jdbc.sql(
            """INSERT INTO payment_intent (id, merchant_id, amount, note, status, created_by, expires_at, kind, link_code, customer_phone)
               VALUES (?, ?, ?, ?, 'CREATED', ?, ?, 'LINK', ?, ?)""",
        ).args(id, m.id, b.amount, b.note?.trim()?.take(140)?.ifEmpty { null }, userId,
            Timestamp.from(clock.instant().plus(Duration.ofHours(hours))), newCode(), phone).update()
        return get(ownerId, id)
    }

    fun list(ownerId: UUID, limit: Int): List<PaymentLink> {
        val m = merchants.requireByOwner(ownerId)
        return query("i.merchant_id = ? ORDER BY i.created_at DESC LIMIT ?", m.id, limit.coerceIn(1, 200), merchantName = m.name)
    }

    fun get(ownerId: UUID, id: UUID): PaymentLink {
        val m = merchants.requireByOwner(ownerId)
        return query("i.merchant_id = ? AND i.id = ?", m.id, id, merchantName = m.name).firstOrNull() ?: throw NotFound("Payment link")
    }

    fun cancel(ownerId: UUID, id: UUID): PaymentLink {
        val l = get(ownerId, id)
        jdbc.sql("UPDATE payment_intent SET status = 'CANCELLED' WHERE id = ? AND status = 'CREATED'").param(l.id).update()
        return get(ownerId, id)
    }

    fun preview(code: String): LinkPreview {
        if (!CODE.matches(code)) throw NotFound("Payment link")
        val row = jdbc.sql(
            """SELECT m.name, i.amount, i.note, i.status, i.expires_at FROM payment_intent i JOIN merchant m ON m.id = i.merchant_id
               WHERE i.link_code = ?""",
        ).param(code).query { rs, _ ->
            LinkPreview(rs.getString(1), rs.getLong(2), rs.getString(3), status(rs.getString(4), rs.getTimestamp(5).toInstant()),
                rs.getTimestamp(5).toInstant(), url(code))
        }.optional().orElse(null)
        return row ?: throw NotFound("Payment link")
    }

    fun url(code: String) = props.baseUrl.trimEnd('/') + "/l/" + code

    private fun status(s: String, expires: Instant): IntentStatus {
        val st = IntentStatus.valueOf(s)
        return if (st == IntentStatus.CREATED && expires.isBefore(clock.instant())) IntentStatus.EXPIRED else st
    }

    private fun query(where: String, vararg args: Any, merchantName: String): List<PaymentLink> =
        jdbc.sql(
            """SELECT i.id, i.link_code, i.amount, i.note, i.customer_phone, i.status, i.expires_at, i.created_at, p.created_at, u.full_name
               FROM payment_intent i LEFT JOIN payment p ON p.intent_id = i.id LEFT JOIN app_user u ON u.id = p.payer_id
               WHERE i.kind = 'LINK' AND $where""",
        ).args(*args).query { rs, _ ->
            val code = rs.getString(2); val amount = rs.getLong(3); val note = rs.getString(4)
            PaymentLink(
                rs.getObject(1, UUID::class.java), code, url(code), amount, note, rs.getString(5),
                status(rs.getString(6), rs.getTimestamp(7).toInstant()), rs.getTimestamp(7).toInstant(), rs.getTimestamp(8).toInstant(),
                rs.getTimestamp(9)?.toInstant(), rs.getString(10),
                shareText = buildString {
                    append(merchantName).append(" asks you to pay EGP ").append(com.swntq.common.Money.toEgp(amount))
                    if (note != null) append(" for ").append(note)
                    append(" with SWNTQ: ").append(url(code))
                },
            )
        }.list()

    private fun newCode(): String = buildString { repeat(16) { append(ALPHABET[random.nextInt(ALPHABET.length)]) } }

    companion object {
        private const val ALPHABET = "ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789"
        val CODE = Regex("^[A-Za-z0-9]{16}$")
        /** A link as scanned or pasted: https://pay.swntq.com/l/CODE, swntq://pay/l/CODE, or the bare code. */
        private val IN_TEXT = Regex("(?:^|/l/)([A-Za-z0-9]{16})/?$")
        fun codeIn(text: String): String? = IN_TEXT.find(text.trim())?.groupValues?.get(1)
    }
}

@RestController
@RequestMapping("/v1/merchant/payment-links")
class MerchantPaymentLinkController(private val links: PaymentLinkService) {
    @PostMapping
    fun create(@AuthenticationPrincipal jwt: Jwt, @RequestBody b: CreateLinkBody) = jwt.caller().let { links.create(it.userId, it.userId, b) }

    @GetMapping
    fun list(@AuthenticationPrincipal jwt: Jwt, @RequestParam(defaultValue = "50") limit: Int) = links.list(jwt.caller().userId, limit)

    @GetMapping("/{id}")
    fun get(@AuthenticationPrincipal jwt: Jwt, @PathVariable id: UUID) = links.get(jwt.caller().userId, id)

    @DeleteMapping("/{id}")
    fun cancel(@AuthenticationPrincipal jwt: Jwt, @PathVariable id: UUID) = links.cancel(jwt.caller().userId, id)
}

/** Public: the web page a link opens shows who is asking and how much, then sends the customer into the app to pay. */
@RestController
class PublicPaymentLinkController(private val links: PaymentLinkService) {
    @GetMapping("/v1/links/{code}")
    fun preview(@PathVariable code: String) = links.preview(code)
}
