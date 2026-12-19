package com.swntq.identity

import com.swntq.common.BadRequest
import org.springframework.stereotype.Component
import java.security.SecureRandom
import java.time.LocalDate
import java.util.Base64
import java.util.HexFormat
import javax.crypto.Cipher
import javax.crypto.Mac
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec

/**
 * Egyptian national ID numbers are stored twice, never in clear:
 *  - a keyed HMAC, so a post-office clerk's lookup can find the customer;
 *  - AES-256-GCM ciphertext, readable only by services that need the number (e.g. sending it to Egypt Post).
 * Keys come from Vault in production (swntq.security.data-key, swntq.security.lookup-pepper).
 */
@Component
class NationalIds(props: SecurityProperties) {
    private val aes = SecretKeySpec(Base64.getDecoder().decode(props.dataKey).also {
        require(it.size == 32) { "swntq.security.data-key must be 32 bytes, base64" }
    }, "AES")
    private val pepper = SecretKeySpec(props.lookupPepper.toByteArray().also {
        require(it.size >= 32) { "swntq.security.lookup-pepper must be at least 32 characters" }
    }, "HmacSHA256")
    private val random = SecureRandom()

    /** 14 digits: century (2 = 1900s, 3 = 2000s), YYMMDD birth date, governorate, serial, check digit. */
    fun validate(raw: String): String {
        val id = raw.trim()
        val ok = id.matches(Regex("^[23]\\d{13}$")) && runCatching {
            LocalDate.of((if (id[0] == '2') 1900 else 2000) + id.substring(1, 3).toInt(), id.substring(3, 5).toInt(), id.substring(5, 7).toInt())
        }.isSuccess
        if (!ok) throw BadRequest("invalid_national_id", "Enter the 14-digit national ID number")
        return id
    }

    fun lookupHash(id: String): String =
        HexFormat.of().formatHex(Mac.getInstance("HmacSHA256").apply { init(pepper) }.doFinal(id.toByteArray()))

    fun encrypt(id: String): String {
        val iv = ByteArray(12).also(random::nextBytes)
        val c = Cipher.getInstance("AES/GCM/NoPadding").apply { init(Cipher.ENCRYPT_MODE, aes, GCMParameterSpec(128, iv)) }
        return Base64.getEncoder().encodeToString(iv + c.doFinal(id.toByteArray()))
    }

    fun decrypt(enc: String): String {
        val all = Base64.getDecoder().decode(enc)
        val c = Cipher.getInstance("AES/GCM/NoPadding").apply {
            init(Cipher.DECRYPT_MODE, aes, GCMParameterSpec(128, all.copyOfRange(0, 12)))
        }
        return String(c.doFinal(all.copyOfRange(12, all.size)))
    }
}
