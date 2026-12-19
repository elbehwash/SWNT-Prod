package com.swntq.common

import java.security.MessageDigest
import java.security.SecureRandom
import java.util.Base64
import java.util.HexFormat

object Hashing {
    private val random = SecureRandom()

    fun sha256Hex(value: String): String = HexFormat.of().formatHex(sha256(value.toByteArray()))
    fun sha256(bytes: ByteArray): ByteArray = MessageDigest.getInstance("SHA-256").digest(bytes)

    /** Keyed hash: unlike a plain SHA-256, a leaked table of short codes cannot be reversed by trying every value. */
    fun hmacSha256Hex(key: String, value: String): String {
        val mac = javax.crypto.Mac.getInstance("HmacSHA256")
        mac.init(javax.crypto.spec.SecretKeySpec(key.toByteArray(), "HmacSHA256"))
        return HexFormat.of().formatHex(mac.doFinal(value.toByteArray()))
    }

    fun randomToken(bytes: Int = 32): String {
        val b = ByteArray(bytes); random.nextBytes(b)
        return Base64.getUrlEncoder().withoutPadding().encodeToString(b)
    }

    fun randomDigits(n: Int): String = (1..n).joinToString("") { random.nextInt(10).toString() }

    private const val ALPHABET = "ABCDEFGHJKLMNPQRSTUVWXYZ23456789" // no 0/O/1/I to avoid misreads
    fun randomCode(n: Int): String = (1..n).map { ALPHABET[random.nextInt(ALPHABET.length)] }.joinToString("")

    /** Constant-time comparison for secrets. */
    fun safeEquals(a: String, b: String): Boolean = MessageDigest.isEqual(a.toByteArray(), b.toByteArray())
}

/** Binds positional parameters that may be null (Spring's vararg params() rejects nulls in Kotlin). */
fun org.springframework.jdbc.core.simple.JdbcClient.StatementSpec.args(vararg values: Any?) = params(values.toList())
