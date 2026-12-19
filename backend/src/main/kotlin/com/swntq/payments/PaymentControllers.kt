package com.swntq.payments

import com.swntq.common.BadRequest
import com.swntq.identity.DeviceSignatureVerifier
import com.swntq.identity.caller
import jakarta.servlet.http.HttpServletRequest
import org.springframework.security.core.annotation.AuthenticationPrincipal
import org.springframework.security.oauth2.jwt.Jwt
import org.springframework.web.bind.annotation.DeleteMapping
import org.springframework.web.bind.annotation.GetMapping
import org.springframework.web.bind.annotation.PathVariable
import org.springframework.web.bind.annotation.PostMapping
import org.springframework.web.bind.annotation.RequestBody
import org.springframework.web.bind.annotation.RequestHeader
import org.springframework.web.bind.annotation.RequestMapping
import org.springframework.web.bind.annotation.RequestParam
import org.springframework.web.bind.annotation.RestController
import tools.jackson.databind.ObjectMapper
import java.util.UUID

data class CreateIntentBody(val amount: Long, val note: String? = null)
data class ResolveBody(val qr: String)

@RestController
@RequestMapping("/v1/merchant")
class MerchantPaymentController(private val payments: PaymentService) {
    @PostMapping("/payment-intents")
    fun create(@AuthenticationPrincipal jwt: Jwt, @RequestBody b: CreateIntentBody) =
        jwt.caller().let { payments.createIntent(it.userId, it.userId, b.amount, b.note) }

    @GetMapping("/payment-intents/{id}")
    fun get(@AuthenticationPrincipal jwt: Jwt, @PathVariable id: UUID) = payments.intentForMerchant(jwt.caller().userId, id)

    @DeleteMapping("/payment-intents/{id}")
    fun cancel(@AuthenticationPrincipal jwt: Jwt, @PathVariable id: UUID) = payments.cancelIntent(jwt.caller().userId, id)

    @GetMapping("/payments")
    fun list(@AuthenticationPrincipal jwt: Jwt, @RequestParam(defaultValue = "50") limit: Int) =
        payments.merchantPayments(jwt.caller().userId, limit)
}

@RestController
class CustomerPaymentController(
    private val payments: PaymentService,
    private val signatures: DeviceSignatureVerifier,
    private val json: ObjectMapper,
) {
    @GetMapping("/v1/payments")
    fun mine(@AuthenticationPrincipal jwt: Jwt, @RequestParam(defaultValue = "30") limit: Int) =
        payments.customerPayments(jwt.caller().userId, limit)

    @PostMapping("/v1/qr/resolve")
    fun resolve(@RequestBody b: ResolveBody) = payments.resolve(b.qr)

    /**
     * Headers: Idempotency-Key (required, unique per payment attempt), X-Device-Signature (required).
     * The body is read raw so the signature covers exactly the bytes that were sent.
     */
    @PostMapping("/v1/payments")
    fun pay(
        @AuthenticationPrincipal jwt: Jwt,
        @RequestHeader("Idempotency-Key") key: String,
        @RequestHeader("X-Device-Signature", required = false) signature: String?,
        @RequestBody raw: String,
        request: HttpServletRequest,
    ): PaymentReceipt {
        val caller = jwt.caller()
        signatures.verify(caller, "POST", request.requestURI, key, raw.toByteArray(), signature)
        val body = try { json.readValue(raw, PayRequest::class.java) } catch (e: Exception) {
            throw BadRequest("invalid_request", "Malformed payment request")
        }
        return payments.pay(caller.userId, key, body, caller.deviceId)
    }
}
