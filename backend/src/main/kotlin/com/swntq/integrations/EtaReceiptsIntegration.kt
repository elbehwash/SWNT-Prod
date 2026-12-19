package com.swntq.integrations

import org.springframework.stereotype.Component
import java.net.URI
import java.net.URLEncoder
import java.net.http.HttpClient
import java.net.http.HttpRequest
import java.net.http.HttpResponse
import java.time.Duration

/**
 * Egyptian Tax Authority e-receipts (B2C). Registered now so its credentials can be kept and tested in the
 * console; issuing receipts from the POS is a later module. Shows how a new integration plugs in: this class
 * is all it takes for the console to list it with its own settings form, secrets, switch and connection test.
 *
 * Endpoints: ETA's SDK (sdk.invoicing.eta.gov.eg, "eReceipt API" > "Authenticate POS"). Each POS device
 * is registered with ETA and authenticates with client credentials plus its serial and pre-shared key.
 */
@Component
class EtaReceiptsIntegration : Integration {
    companion object { const val KEY = "eta-ereceipt" }

    private val client = HttpClient.newBuilder().connectTimeout(Duration.ofSeconds(5)).followRedirects(HttpClient.Redirect.NEVER).build()

    override val info = IntegrationInfo(
        key = KEY,
        name = "ETA e-receipts",
        category = Category.TAX,
        description = "Sends each POS sale to the Egyptian Tax Authority as an e-receipt (B2C).",
        fields = listOf(
            FieldSpec("identityUrl", "Identity service URL", FieldType.URL, "ETA's token service.", required = true,
                default = "https://id.preprod.eta.gov.eg"),
            FieldSpec("apiUrl", "e-Receipt API URL", FieldType.URL, "ETA's e-receipt API.", required = true,
                default = "https://api.preprod.invoicing.eta.gov.eg"),
            FieldSpec("portalUrl", "Receipt portal URL", FieldType.URL, "Printed in each receipt's QR code so anyone can check the receipt.",
                default = "https://preprod.invoicing.eta.gov.eg"),
            FieldSpec("taxpayerRin", "Taxpayer registration number (RIN)", FieldType.TEXT, "A test POS for the connection test only. Merchants send receipts with their own."),
            FieldSpec("posSerial", "POS serial", FieldType.TEXT, "Serial of the POS registered with ETA."),
            FieldSpec("posOsVersion", "POS OS version", FieldType.TEXT, default = "Android"),
            FieldSpec("clientId", "Client ID", FieldType.TEXT, "From ETA's portal when the POS is registered."),
            FieldSpec("clientSecret", "Client secret", FieldType.SECRET, minLength = 8),
            FieldSpec("preSharedKey", "POS pre-shared key", FieldType.SECRET, minLength = 4),
        ),
        docs = "https://sdk.invoicing.eta.gov.eg/ereceiptapi/01-authenticate-pos/",
        status = "Each merchant enters its own tax registration and POS credentials in the merchant office; these are the shared ETA addresses and a test POS.",
    )

    override fun seed(env: Env): Map<String, String> = super.seed(env) + if (env == Env.LIVE) {
        mapOf("identityUrl" to "https://id.eta.gov.eg", "apiUrl" to "https://api.invoicing.eta.gov.eg", "portalUrl" to "https://invoicing.eta.gov.eg")
    } else emptyMap()

    override fun health(cfg: IntegrationConfig) =
        if (cfg.setting("clientId") == null || cfg.secret("clientSecret") == null) HealthResult(HealthLevel.NOT_CONFIGURED, "No ETA credentials yet")
        else HealthResult(HealthLevel.UP, "Credentials set. Run a connection test to check them with ETA")

    override fun testConnection(cfg: IntegrationConfig): TestResult {
        val id = cfg.setting("clientId"); val secret = cfg.secret("clientSecret")
        if (id == null || secret == null) return TestResult(false, cfg.env, listOf(TestStep("Credentials", false, "Set the client ID and client secret first")))
        val form = mapOf("grant_type" to "client_credentials", "client_id" to id, "client_secret" to secret)
            .entries.joinToString("&") { "${it.key}=${URLEncoder.encode(it.value, Charsets.UTF_8)}" }
        val req = HttpRequest.newBuilder(URI(cfg.setting("identityUrl")!!.trimEnd('/') + "/connect/token"))
            .timeout(Duration.ofSeconds(10)).header("Content-Type", "application/x-www-form-urlencoded")
            .header("posserial", cfg.setting("posSerial") ?: "").header("pososversion", cfg.setting("posOsVersion") ?: "")
            .header("presharedkey", cfg.secret("preSharedKey") ?: "").POST(HttpRequest.BodyPublishers.ofString(form)).build()
        val t0 = System.nanoTime()
        val step = try {
            val r = client.send(req, HttpResponse.BodyHandlers.discarding())
            val ms = (System.nanoTime() - t0) / 1_000_000
            TestStep("Get an access token from ETA", r.statusCode() == 200,
                if (r.statusCode() == 200) "Token issued in $ms ms" else "ETA answered HTTP ${r.statusCode()}", ms)
        } catch (e: Exception) {
            TestStep("Get an access token from ETA", false, "No answer: ${e.javaClass.simpleName}", (System.nanoTime() - t0) / 1_000_000)
        }
        return TestResult(step.ok, cfg.env, listOf(step))
    }
}
