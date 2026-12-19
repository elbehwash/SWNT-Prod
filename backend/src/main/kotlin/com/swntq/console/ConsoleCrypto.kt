package com.swntq.console

import com.swntq.identity.SecurityProperties
import org.springframework.stereotype.Component
import java.nio.ByteBuffer
import java.security.SecureRandom
import java.util.Base64
import java.util.HexFormat
import javax.crypto.Cipher
import javax.crypto.Mac
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec

/**
 * Encrypts integration secrets and authenticator seeds at rest (AES-256-GCM), with a key of its own
 * (swntq.security.config-key, from Vault) so a leaked database dump holds no usable credential.
 * The integration key and field name are bound in as associated data: a ciphertext copied to another
 * field or integration fails to decrypt.
 */
@Component
class ConsoleCrypto(props: SecurityProperties) {
    private val key = SecretKeySpec(
        Base64.getDecoder().decode(props.configKey ?: props.dataKey).also {
            require(it.size == 32) { "swntq.security.config-key must be 32 bytes, base64" }
        },
        "AES",
    )
    private val fingerprintKey = SecretKeySpec(("fp:" + props.lookupPepper).toByteArray(), "HmacSHA256")
    private val random = SecureRandom()

    fun encrypt(plain: String, context: String): String {
        val iv = ByteArray(12).also(random::nextBytes)
        val c = Cipher.getInstance("AES/GCM/NoPadding").apply {
            init(Cipher.ENCRYPT_MODE, key, GCMParameterSpec(128, iv)); updateAAD(context.toByteArray())
        }
        return "v1:" + Base64.getEncoder().encodeToString(iv + c.doFinal(plain.toByteArray()))
    }

    fun decrypt(enc: String, context: String): String {
        require(enc.startsWith("v1:")) { "unknown ciphertext version" }
        val all = Base64.getDecoder().decode(enc.removePrefix("v1:"))
        val c = Cipher.getInstance("AES/GCM/NoPadding").apply {
            init(Cipher.DECRYPT_MODE, key, GCMParameterSpec(128, all.copyOfRange(0, 12))); updateAAD(context.toByteArray())
        }
        return String(c.doFinal(all.copyOfRange(12, all.size)))
    }

    /** 8 hex characters of a keyed hash: lets staff compare a value with the partner's without seeing it. */
    fun fingerprint(value: String): String =
        HexFormat.of().formatHex(Mac.getInstance("HmacSHA256").apply { init(fingerprintKey) }.doFinal(value.toByteArray())).take(8)
}

/** Authenticator-app codes (RFC 6238: SHA-1, 6 digits, 30 seconds), as Google Authenticator and Microsoft Authenticator use. */
object Totp {
    private const val ALPHABET = "ABCDEFGHIJKLMNOPQRSTUVWXYZ234567"
    private val random = SecureRandom()

    fun newSecret(): String = base32(ByteArray(20).also(random::nextBytes))

    fun step(epochSeconds: Long) = epochSeconds / 30

    fun code(secret: String, step: Long): String {
        val mac = Mac.getInstance("HmacSHA1").apply { init(SecretKeySpec(unbase32(secret), "HmacSHA1")) }
        val h = mac.doFinal(ByteBuffer.allocate(8).putLong(step).array())
        val o = h[h.size - 1].toInt() and 0xf
        val bin = ((h[o].toInt() and 0x7f) shl 24) or ((h[o + 1].toInt() and 0xff) shl 16) or
            ((h[o + 2].toInt() and 0xff) shl 8) or (h[o + 3].toInt() and 0xff)
        return (bin % 1_000_000).toString().padStart(6, '0')
    }

    /** The matching time step (now, or one step either side for clock drift), or null. */
    fun verify(secret: String, code: String, epochSeconds: Long): Long? {
        if (!code.matches(Regex("^\\d{6}$"))) return null
        val now = step(epochSeconds)
        return (now - 1..now + 1).firstOrNull { java.security.MessageDigest.isEqual(code(secret, it).toByteArray(), code.toByteArray()) }
    }

    fun uri(secret: String, account: String) =
        "otpauth://totp/SWNTQ%20Console:${java.net.URLEncoder.encode(account, Charsets.UTF_8)}?secret=$secret&issuer=SWNTQ%20Console&digits=6&period=30"

    private fun base32(bytes: ByteArray): String {
        val sb = StringBuilder(); var buffer = 0; var bits = 0
        for (b in bytes) {
            buffer = (buffer shl 8) or (b.toInt() and 0xff); bits += 8
            while (bits >= 5) { sb.append(ALPHABET[(buffer shr (bits - 5)) and 31]); bits -= 5 }
        }
        if (bits > 0) sb.append(ALPHABET[(buffer shl (5 - bits)) and 31])
        return sb.toString()
    }

    private fun unbase32(s: String): ByteArray {
        val out = java.io.ByteArrayOutputStream(); var buffer = 0; var bits = 0
        for (ch in s.uppercase().filter { it != '=' && it != ' ' }) {
            buffer = (buffer shl 5) or ALPHABET.indexOf(ch).also { require(it >= 0) { "bad base32" } }; bits += 5
            if (bits >= 8) { out.write((buffer shr (bits - 8)) and 0xff); bits -= 8 }
        }
        return out.toByteArray()
    }
}
