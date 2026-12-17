package com.swntq.identity

import com.swntq.common.Hashing
import com.swntq.common.Unauthorized
import org.springframework.stereotype.Component
import java.security.KeyFactory
import java.security.Signature
import java.security.spec.X509EncodedKeySpec
import java.util.Base64
import java.util.HexFormat

/**
 * Money-moving requests are signed by a key that never leaves the phone. The server checks the signature
 * against the public key registered for the device in the access token, so a stolen token alone cannot pay.
 *
 * Signed text: METHOD \n PATH \n IDEMPOTENCY-KEY \n hex(SHA-256(body))
 * Signature: ECDSA P-256 with SHA-256, DER encoded, base64, in header X-Device-Signature.
 */
@Component
class DeviceSignatureVerifier(private val auth: AuthService, private val props: SecurityProperties) {

    fun verify(caller: Caller, method: String, path: String, idempotencyKey: String, body: ByteArray, signature: String?) {
        if (!props.requireDeviceSignature) return
        if (signature.isNullOrBlank()) throw Unauthorized("signature_required", "Request must be signed by the device")
        val text = canonical(method, path, idempotencyKey, body)
        val ok = try {
            val key = KeyFactory.getInstance("EC").generatePublic(X509EncodedKeySpec(Base64.getDecoder().decode(auth.devicePublicKey(caller))))
            Signature.getInstance("SHA256withECDSA").run {
                initVerify(key); update(text.toByteArray()); verify(Base64.getDecoder().decode(signature))
            }
        } catch (e: Unauthorized) { throw e } catch (e: Exception) { false }
        if (!ok) throw Unauthorized("bad_signature", "Device signature is not valid")
    }

    companion object {
        fun canonical(method: String, path: String, idempotencyKey: String, body: ByteArray) =
            "${method.uppercase()}\n$path\n$idempotencyKey\n${HexFormat.of().formatHex(Hashing.sha256(body))}"
    }
}
