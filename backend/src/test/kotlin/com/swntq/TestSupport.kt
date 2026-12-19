package com.swntq

import com.swntq.identity.DeviceSignatureVerifier
import org.flywaydb.core.Flyway
import org.springframework.boot.flyway.autoconfigure.FlywayMigrationStrategy
import org.springframework.boot.test.context.TestConfiguration
import org.springframework.context.annotation.Bean
import tools.jackson.databind.ObjectMapper
import java.net.URI
import java.net.http.HttpClient
import java.net.http.HttpRequest
import java.net.http.HttpResponse
import java.security.KeyPair
import java.security.KeyPairGenerator
import java.security.Signature
import java.security.spec.ECGenParameterSpec
import java.util.Base64
import java.util.UUID
import kotlin.random.Random

@TestConfiguration
class CleanDatabase {
    /** Each test JVM starts from an empty database, matching the in-memory Egypt Post mock. */
    @Bean
    fun cleanMigrate() = FlywayMigrationStrategy { f: Flyway -> f.clean(); f.migrate() }
}

data class Resp(val status: Int, val body: Map<String, Any?>, val list: List<Map<String, Any?>>?)

/** A fake phone: holds a device key pair and a session, and signs money requests like the apps do. */
class Device(
    private val baseUrl: String, private val json: ObjectMapper, val role: String,
    val phone: String = "+2010" + Random.nextInt(10_000_000, 99_999_999),
) {
    val keys: KeyPair = KeyPairGenerator.getInstance("EC").apply { initialize(ECGenParameterSpec("secp256r1")) }.generateKeyPair()
    var token: String? = null
    /** Sent with every request, e.g. X-Staff-Token for a staff member signed in on a shared POS device. */
    val headers = mutableMapOf<String, String>()
    private val http = HttpClient.newHttpClient()

    fun signIn(): Resp {
        val otp = post("/v1/auth/otp/request", mapOf("phone" to phone))
        val code = otp.body["devCode"] as String
        val s = post(
            "/v1/auth/otp/verify",
            mapOf(
                "phone" to phone, "code" to code, "role" to role, "deviceName" to "test",
                "devicePublicKey" to Base64.getEncoder().encodeToString(keys.public.encoded),
            ),
        )
        token = s.body["accessToken"] as String?
        return s
    }

    fun get(path: String) = send(HttpRequest.newBuilder(URI(baseUrl + path)).GET(), null)
    fun post(path: String, body: Any) = send(HttpRequest.newBuilder(URI(baseUrl + path)), json.writeValueAsString(body))
    fun put(path: String, body: Any) = send(HttpRequest.newBuilder(URI(baseUrl + path)), json.writeValueAsString(body), "PUT")
    fun delete(path: String) = send(HttpRequest.newBuilder(URI(baseUrl + path)).DELETE(), null)

    /** Signed request, as the apps send for payments and top-ups. */
    fun signedPost(path: String, body: Any, key: String = UUID.randomUUID().toString(), tamper: Boolean = false): Resp {
        val raw = json.writeValueAsString(body)
        val sig = Signature.getInstance("SHA256withECDSA").run {
            initSign(keys.private)
            update(DeviceSignatureVerifier.canonical("POST", path, key, raw.toByteArray()).toByteArray())
            Base64.getEncoder().encodeToString(sign())
        }
        val sent = if (tamper) raw.replace("\"pin\"", "\"pin\" ") else raw
        return send(
            HttpRequest.newBuilder(URI(baseUrl + path)).header("Idempotency-Key", key).header("X-Device-Signature", sig),
            sent,
        )
    }

    private fun send(b: HttpRequest.Builder, body: String?, method: String = "POST"): Resp {
        token?.let { b.header("Authorization", "Bearer $it") }
        headers.forEach { (k, v) -> b.header(k, v) }
        if (body != null) b.header("Content-Type", "application/json").method(method, HttpRequest.BodyPublishers.ofString(body))
        val r = http.send(b.build(), HttpResponse.BodyHandlers.ofString())
        val text = r.body().ifBlank { "{}" }
        return if (text.trimStart().startsWith("[")) {
            @Suppress("UNCHECKED_CAST")
            Resp(r.statusCode(), emptyMap(), json.readValue(text, List::class.java) as List<Map<String, Any?>>)
        } else {
            @Suppress("UNCHECKED_CAST")
            Resp(r.statusCode(), json.readValue(text, Map::class.java) as Map<String, Any?>, null)
        }
    }
}

fun Any?.long(): Long = (this as Number).toLong()
