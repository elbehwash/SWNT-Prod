package com.swntq.integrations

import com.swntq.common.args
import com.swntq.common.BadRequest
import com.swntq.console.ConsoleCrypto
import com.swntq.identity.caller
import com.swntq.merchant.MerchantService
import com.swntq.pos.CatalogService
import com.swntq.pos.Order
import com.swntq.pos.OrderService
import com.swntq.pos.Pricing
import org.slf4j.LoggerFactory
import org.springframework.boot.autoconfigure.condition.ConditionalOnProperty
import org.springframework.jdbc.core.simple.JdbcClient
import org.springframework.scheduling.annotation.Scheduled
import org.springframework.security.core.annotation.AuthenticationPrincipal
import org.springframework.security.oauth2.jwt.Jwt
import org.springframework.stereotype.Component
import org.springframework.stereotype.Service
import org.springframework.transaction.support.TransactionTemplate
import org.springframework.web.bind.annotation.GetMapping
import org.springframework.web.bind.annotation.PutMapping
import org.springframework.web.bind.annotation.RequestBody
import org.springframework.web.bind.annotation.RequestMapping
import org.springframework.web.bind.annotation.RequestParam
import org.springframework.web.bind.annotation.RestController
import tools.jackson.databind.ObjectMapper
import java.math.BigDecimal
import java.math.RoundingMode
import java.net.URI
import java.net.URLEncoder
import java.net.http.HttpClient
import java.net.http.HttpRequest
import java.net.http.HttpResponse
import java.security.MessageDigest
import java.sql.Timestamp
import java.time.Clock
import java.time.Duration
import java.time.Instant
import java.time.ZoneOffset
import java.time.format.DateTimeFormatter
import java.time.temporal.ChronoUnit
import java.util.HexFormat
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap

// ============================================================================================ document format

/**
 * ETA receipt v1.2 in JSON, with the canonical serialization ETA hashes ("Document Serialization Approach",
 * sdk.invoicing.eta.gov.eg): property names upper-cased and quoted, simple values quoted exactly as written, each
 * array element prefixed by the array's name. Numbers are written with [BigDecimal.toPlainString], the same text in
 * the JSON that is sent and in the serialization, so the hash always matches what ETA receives.
 */
object EtaFormat {
    fun serialize(v: Any?): String = buildString { ser(v, this) }

    private fun ser(v: Any?, out: StringBuilder) {
        when (v) {
            is Map<*, *> -> for ((k, value) in v) {
                val name = k.toString().uppercase()
                if (value is List<*>) {
                    out.append('"').append(name).append('"')
                    for (e in value) { out.append('"').append(name).append('"'); ser(e, out) }
                } else {
                    out.append('"').append(name).append('"'); ser(value, out)
                }
            }
            is List<*> -> v.forEach { ser(it, out) }
            else -> out.append('"').append(text(v)).append('"')
        }
    }

    private fun text(v: Any?): String = when (v) {
        null -> ""
        is BigDecimal -> v.toPlainString()
        else -> v.toString()
    }

    /** Compact JSON with numbers as plain decimals (never exponent notation). */
    fun json(v: Any?): String = buildString { js(v, this) }

    private fun js(v: Any?, out: StringBuilder) {
        when (v) {
            null -> out.append("null")
            is Map<*, *> -> {
                out.append('{')
                v.entries.forEachIndexed { i, (k, value) -> if (i > 0) out.append(','); str(k.toString(), out); out.append(':'); js(value, out) }
                out.append('}')
            }
            is List<*> -> { out.append('['); v.forEachIndexed { i, e -> if (i > 0) out.append(','); js(e, out) }; out.append(']') }
            is BigDecimal -> out.append(v.toPlainString())
            is Number, is Boolean -> out.append(v.toString())
            else -> str(v.toString(), out)
        }
    }

    private fun str(s: String, out: StringBuilder) {
        out.append('"')
        for (c in s) when {
            c == '"' -> out.append("\\\"")
            c == '\\' -> out.append("\\\\")
            c < ' ' -> out.append(String.format("\\u%04x", c.code))
            else -> out.append(c)
        }
        out.append('"')
    }

    /** The receipt's UUID: SHA-256 (hex) of its serialization with header.uuid empty; previousUUID chains it to the last receipt. */
    fun uuid(document: Map<String, Any?>): String {
        @Suppress("UNCHECKED_CAST")
        val header = (document["header"] as Map<String, Any?>) + ("uuid" to "")
        val blank = document + ("header" to header)
        return HexFormat.of().formatHex(MessageDigest.getInstance("SHA-256").digest(serialize(blank).toByteArray(Charsets.UTF_8)))
    }

    fun dec(piastres: Long): BigDecimal = BigDecimal.valueOf(piastres, 2).setScale(5)
    fun r5(v: BigDecimal): BigDecimal = v.setScale(5, RoundingMode.HALF_UP)
}

// ============================================================================================ merchant's ETA profile

data class EtaProfileBody(
    val enabled: Boolean = false, val rin: String, val tradeName: String, val branchCode: String = "0",
    val governate: String, val regionCity: String, val street: String, val buildingNumber: String,
    val activityCode: String, val deviceSerial: String, val osVersion: String = "Android",
    val itemType: String = "EGS", val defaultItemCode: String,
    val clientId: String? = null,
    /** Secrets: sent only to set or change them; never returned. */
    val clientSecret: String? = null, val preSharedKey: String? = null,
)

data class EtaProfile(
    val enabled: Boolean, val rin: String, val tradeName: String, val branchCode: String, val governate: String,
    val regionCity: String, val street: String, val buildingNumber: String, val activityCode: String, val deviceSerial: String,
    val osVersion: String, val itemType: String, val defaultItemCode: String, val clientId: String?,
    val hasClientSecret: Boolean, val hasPreSharedKey: Boolean,
)

data class EtaReceiptRow(
    val id: UUID, val orderId: UUID, val kind: String, val receiptNumber: String, val status: String, val uuid: String?,
    val total: BigDecimal?, val error: String?, val attempts: Int, val issuedAt: Instant?, val createdAt: Instant, val shareUrl: String?,
)

/** What the receipt screens show: printed on the POS slip and in the customer's order. */
data class EReceiptView(val status: String, val receiptNumber: String, val uuid: String?, val shareUrl: String?, val error: String?)

// ============================================================================================ the service

/**
 * ETA e-receipts (B2C) for POS sales and refunds.
 *
 * 1. Queue: when an order is fully paid (or refunded) the POS adds a row, if the merchant has e-receipts switched on.
 * 2. Build: one merchant at a time, in order, each receipt gets its number, issue time, previousUUID and UUID. The JSON
 *    is stored and never rebuilt, because the next receipt's UUID depends on it.
 * 3. Submit: built receipts are sent in batches of up to 50 with the merchant's own POS token. Accepted ones become
 *    SUBMITTED, rejected ones INVALID with ETA's reason. No answer: retried with backoff, the same bytes each time.
 *
 * Nothing here blocks a sale: the POS finishes the sale whether or not ETA answers.
 */
@Service
class EtaReceiptService(
    private val jdbc: JdbcClient,
    private val json: ObjectMapper,
    private val crypto: ConsoleCrypto,
    private val merchants: MerchantService,
    private val catalog: CatalogService,
    private val orders: OrderService,
    private val store: IntegrationStore,
    private val tx: TransactionTemplate,
    private val clock: Clock,
) {
    private val log = LoggerFactory.getLogger(javaClass)
    private val http = HttpClient.newBuilder().connectTimeout(Duration.ofSeconds(5)).followRedirects(HttpClient.Redirect.NEVER).build()
    private val tokens = ConcurrentHashMap<String, Pair<String, Instant>>()

    // ------------------------------------------------------------------ profile (merchant office)

    fun profile(ownerId: UUID): EtaProfile? = profileRow(merchants.requireByOwner(ownerId).id)

    fun saveProfile(ownerId: UUID, b: EtaProfileBody): EtaProfile {
        val m = merchants.requireByOwner(ownerId)
        val errors = buildList {
            if (!Regex("^\\d{9}$").matches(b.rin.trim())) add("The tax registration number (RIN) is 9 digits")
            if (!Regex("^\\d{4}$").matches(b.activityCode.trim())) add("The activity code is 4 digits")
            if (b.itemType !in setOf("EGS", "GS1")) add("Item type is EGS or GS1")
            if (b.tradeName.isBlank() || b.governate.isBlank() || b.regionCity.isBlank() || b.street.isBlank() || b.buildingNumber.isBlank()) {
                add("Enter the trade name and the full branch address")
            }
            if (b.deviceSerial.isBlank()) add("Enter the POS serial registered with ETA")
            if (b.defaultItemCode.isBlank()) add("Enter the item code to use for products without their own")
        }
        if (errors.isNotEmpty()) throw BadRequest("invalid_eta_profile", errors.joinToString(". "))
        val old = jdbc.sql("SELECT client_secret_enc, pre_shared_key_enc FROM merchant_eta_profile WHERE merchant_id = ?").param(m.id)
            .query { rs, _ -> rs.getString(1) to rs.getString(2) }.optional().orElse(null)
        val secret = b.clientSecret?.trim()?.ifEmpty { null }?.let { crypto.encrypt(it, ctx(m.id, "clientSecret")) } ?: old?.first
        val psk = b.preSharedKey?.trim()?.ifEmpty { null }?.let { crypto.encrypt(it, ctx(m.id, "preSharedKey")) } ?: old?.second
        if (b.enabled && (b.clientId.isNullOrBlank() || secret == null || psk == null)) {
            throw BadRequest("invalid_eta_profile", "Enter the client ID, client secret and pre-shared key before switching e-receipts on")
        }
        jdbc.sql(
            """INSERT INTO merchant_eta_profile (merchant_id, enabled, rin, trade_name, branch_code, governate, region_city, street,
                   building_number, activity_code, device_serial, os_version, item_type, default_item_code, client_id, client_secret_enc,
                   pre_shared_key_enc, updated_at)
               VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, now())
               ON CONFLICT (merchant_id) DO UPDATE SET enabled = EXCLUDED.enabled, rin = EXCLUDED.rin, trade_name = EXCLUDED.trade_name,
                   branch_code = EXCLUDED.branch_code, governate = EXCLUDED.governate, region_city = EXCLUDED.region_city,
                   street = EXCLUDED.street, building_number = EXCLUDED.building_number, activity_code = EXCLUDED.activity_code,
                   device_serial = EXCLUDED.device_serial, os_version = EXCLUDED.os_version, item_type = EXCLUDED.item_type,
                   default_item_code = EXCLUDED.default_item_code, client_id = EXCLUDED.client_id,
                   client_secret_enc = EXCLUDED.client_secret_enc, pre_shared_key_enc = EXCLUDED.pre_shared_key_enc, updated_at = now()""",
        ).args(m.id, b.enabled, b.rin.trim(), b.tradeName.trim().take(200), b.branchCode.trim().ifEmpty { "0" }, b.governate.trim(),
            b.regionCity.trim(), b.street.trim(), b.buildingNumber.trim(), b.activityCode.trim(), b.deviceSerial.trim(),
            b.osVersion.trim().ifEmpty { "Android" }, b.itemType, b.defaultItemCode.trim(), b.clientId?.trim()?.ifEmpty { null }, secret, psk).update()
        tokens.remove(m.id.toString())
        return profileRow(m.id)!!
    }

    fun receipts(ownerId: UUID, status: String?, limit: Int): List<EtaReceiptRow> {
        val m = merchants.requireByOwner(ownerId)
        val portal = portalUrl()
        return jdbc.sql(
            """SELECT r.id, r.order_id, r.kind, r.receipt_number, r.status, r.uuid, r.total, r.error, r.attempts, r.issued_at, r.created_at, p.rin
               FROM eta_receipt r LEFT JOIN merchant_eta_profile p ON p.merchant_id = r.merchant_id
               WHERE r.merchant_id = ? AND (CAST(? AS VARCHAR) IS NULL OR r.status = ?) ORDER BY r.created_at DESC LIMIT ?""",
        ).args(m.id, status, status, limit.coerceIn(1, 200)).query { rs, _ ->
            val uuid = rs.getString(6); val issued = rs.getTimestamp(10)?.toInstant(); val total = rs.getBigDecimal(7)
            EtaReceiptRow(rs.getObject(1, UUID::class.java), rs.getObject(2, UUID::class.java), rs.getString(3), rs.getString(4), rs.getString(5),
                uuid, total, rs.getString(8), rs.getInt(9), issued, rs.getTimestamp(11).toInstant(),
                shareUrl(portal, uuid, issued, total, rs.getString(12)))
        }.list()
    }

    fun summary(ownerId: UUID): Map<String, Int> {
        val m = merchants.requireByOwner(ownerId)
        return jdbc.sql("SELECT status, COUNT(*) FROM eta_receipt WHERE merchant_id = ? GROUP BY status").param(m.id)
            .query { rs, _ -> rs.getString(1) to rs.getInt(2) }.list().toMap()
    }

    fun forOrder(orderId: UUID): EReceiptView? = viewFor(jdbc, portalUrl(), orderId)

    // ------------------------------------------------------------------ the work

    /** Builds and submits what is waiting. Called by the job; also directly by tests with their own configuration. */
    fun run(cfg: IntegrationConfig = store.config(EtaReceiptsIntegration.KEY)) {
        if (!cfg.enabled) return
        val merchantsWithWork = jdbc.sql(
            "SELECT DISTINCT merchant_id FROM eta_receipt WHERE status IN ('QUEUED', 'BUILT') AND next_attempt_at <= ? LIMIT 200",
        ).param(Timestamp.from(clock.instant())).query(UUID::class.java).list().filterNotNull()
        for (merchantId in merchantsWithWork) {
            runCatching { build(merchantId) }.onFailure { log.error("Building e-receipts for merchant {} failed", merchantId, it) }
            runCatching { submit(cfg, merchantId) }.onFailure { log.error("Sending e-receipts for merchant {} failed", merchantId, it) }
        }
    }

    /** Gives each queued receipt its place in the merchant's chain, oldest first. The profile row is the chain's lock. */
    fun build(merchantId: UUID) {
        tx.executeWithoutResult {
            val p = jdbc.sql("SELECT enabled, last_uuid FROM merchant_eta_profile WHERE merchant_id = ? FOR UPDATE").param(merchantId)
                .query { rs, _ -> rs.getBoolean(1) to rs.getString(2) }.optional().orElse(null)
            val queued = jdbc.sql(
                "SELECT id, order_id, kind, receipt_number, refund_id FROM eta_receipt WHERE merchant_id = ? AND status = 'QUEUED' ORDER BY created_at, id LIMIT 100",
            ).param(merchantId).query { rs, _ ->
                listOf(rs.getObject(1, UUID::class.java), rs.getObject(2, UUID::class.java), rs.getString(3), rs.getString(4), rs.getObject(5, UUID::class.java))
            }.list()
            if (queued.isEmpty()) return@executeWithoutResult
            if (p == null || !p.first) {
                jdbc.sql("UPDATE eta_receipt SET status = 'SKIPPED', error = 'E-receipts are switched off for this business' WHERE merchant_id = ? AND status = 'QUEUED'")
                    .param(merchantId).update()
                return@executeWithoutResult
            }
            val profile = profileRow(merchantId)!!
            var previous = p.second ?: ""
            for (q in queued) {
                val id = q[0] as UUID; val order = orders.get(merchantId, q[1] as UUID)
                val doc = when (q[2]) {
                    "SALE" -> saleDocument(profile, order, q[3] as String, previous)
                    else -> {
                        val ref = jdbc.sql("SELECT uuid FROM eta_receipt WHERE order_id = ? AND kind = 'SALE' AND uuid IS NOT NULL").param(order.id)
                            .query(String::class.java).optional().orElse(null)
                        if (ref == null) {
                            jdbc.sql("UPDATE eta_receipt SET status = 'SKIPPED', error = 'The sale was never sent to ETA' WHERE id = ?").param(id).update()
                            continue
                        }
                        returnDocument(profile, order, q[4] as UUID, q[3] as String, previous, ref)
                    }
                }
                val uuid = EtaFormat.uuid(doc)
                @Suppress("UNCHECKED_CAST")
                val final = doc + ("header" to ((doc["header"] as Map<String, Any?>) + ("uuid" to uuid)))
                @Suppress("UNCHECKED_CAST")
                val issued = Instant.parse((final["header"] as Map<String, Any?>)["dateTimeIssued"] as String)
                jdbc.sql(
                    "UPDATE eta_receipt SET status = 'BUILT', uuid = ?, previous_uuid = ?, issued_at = ?, body = ?, total = ? WHERE id = ?",
                ).args(uuid, previous.ifEmpty { null }, Timestamp.from(issued), EtaFormat.json(final), final["totalAmount"], id).update()
                previous = uuid
            }
            jdbc.sql("UPDATE merchant_eta_profile SET last_uuid = ? WHERE merchant_id = ?").args(previous, merchantId).update()
        }
    }

    fun submit(cfg: IntegrationConfig, merchantId: UUID) {
        val now = clock.instant()
        val batch = jdbc.sql(
            "SELECT id, uuid, receipt_number, body, attempts FROM eta_receipt WHERE merchant_id = ? AND status = 'BUILT' AND next_attempt_at <= ? ORDER BY created_at, id LIMIT 50",
        ).args(merchantId, Timestamp.from(now)).query { rs, _ ->
            listOf(rs.getObject(1, UUID::class.java), rs.getString(2), rs.getString(3), rs.getString(4), rs.getInt(5))
        }.list()
        if (batch.isEmpty()) return
        val ids = batch.map { it[0] as UUID }
        fun later(error: String) {
            val attempts = (batch.maxOf { it[4] as Int }) + 1
            val wait = Duration.ofSeconds(minOf(3600L, 30L shl minOf(attempts - 1, 7)))
            for (id in ids) {
                jdbc.sql("UPDATE eta_receipt SET attempts = attempts + 1, error = ?, next_attempt_at = ? WHERE id = ?")
                    .args(error.take(500), Timestamp.from(now.plus(wait)), id).update()
            }
        }
        val token = try { token(cfg, merchantId) } catch (e: Exception) { later("Could not sign in to ETA: ${e.message}"); return }
        val body = "{\"receipts\":[" + batch.joinToString(",") { it[3] as String } + "]}"
        val req = HttpRequest.newBuilder(URI(cfg.setting("apiUrl")!!.trimEnd('/') + "/api/v1/receiptsubmissions"))
            .timeout(Duration.ofSeconds(20)).header("Content-Type", "application/json").header("Authorization", "Bearer $token")
            .POST(HttpRequest.BodyPublishers.ofString(body)).build()
        val resp = try { http.send(req, HttpResponse.BodyHandlers.ofString()) } catch (e: Exception) {
            later("No answer from ETA: ${e.javaClass.simpleName}"); return
        }
        if (resp.statusCode() == 401) tokens.remove(merchantId.toString())
        if (resp.statusCode() !in 200..299) {
            // A whole-batch refusal that is not ETA being down (4xx other than 401/429) will not fix itself: mark the batch invalid.
            if (resp.statusCode() in 400..499 && resp.statusCode() !in setOf(401, 408, 429)) {
                for (id in ids) jdbc.sql("UPDATE eta_receipt SET status = 'INVALID', attempts = attempts + 1, error = ? WHERE id = ?")
                    .args("ETA refused the batch (HTTP ${resp.statusCode()}): ${resp.body().take(400)}", id).update()
            } else later("ETA answered HTTP ${resp.statusCode()}")
            return
        }
        val answer = json.readTree(resp.body())
        val submission = answer.path("submissionUUID").asString(null)
        val byUuid = batch.associateBy { it[1] as String }
        val done = mutableSetOf<UUID>()
        for (a in answer.path("acceptedDocuments")) {
            val row = byUuid[a.path("uuid").asString("")] ?: continue
            jdbc.sql("UPDATE eta_receipt SET status = 'SUBMITTED', submission_uuid = ?, long_id = ?, error = NULL, attempts = attempts + 1 WHERE id = ?")
                .args(submission, a.path("longId").asString(null), row[0]).update()
            done += row[0] as UUID
        }
        for (r in answer.path("rejectedDocuments")) {
            val row = byUuid[r.path("uuid").asString("")] ?: batch.firstOrNull { it[2] == r.path("receiptNumber").asString("") } ?: continue
            jdbc.sql("UPDATE eta_receipt SET status = 'INVALID', submission_uuid = ?, error = ?, attempts = attempts + 1 WHERE id = ?")
                .args(submission, r.path("error").toString().take(2000), row[0]).update()
            done += row[0] as UUID
        }
        val missing = ids - done
        if (missing.isNotEmpty()) log.warn("ETA's answer did not mention {} of {} receipts; they will be sent again", missing.size, ids.size)
        for (id in missing) jdbc.sql("UPDATE eta_receipt SET attempts = attempts + 1, next_attempt_at = ? WHERE id = ?")
            .args(Timestamp.from(now.plusSeconds(60)), id).update()
    }

    private fun token(cfg: IntegrationConfig, merchantId: UUID): String {
        tokens[merchantId.toString()]?.let { (t, until) -> if (until.isAfter(clock.instant().plusSeconds(60))) return t }
        val row = jdbc.sql("SELECT client_id, client_secret_enc, pre_shared_key_enc, device_serial, os_version FROM merchant_eta_profile WHERE merchant_id = ?")
            .param(merchantId).query { rs, _ -> listOf(rs.getString(1), rs.getString(2), rs.getString(3), rs.getString(4), rs.getString(5)) }.single()
        val (clientId, secretEnc, pskEnc, serial, os) = row
        require(clientId != null && secretEnc != null && pskEnc != null) { "credentials missing" }
        val form = mapOf("grant_type" to "client_credentials", "client_id" to clientId, "client_secret" to crypto.decrypt(secretEnc, ctx(merchantId, "clientSecret")))
            .entries.joinToString("&") { "${it.key}=${URLEncoder.encode(it.value, Charsets.UTF_8)}" }
        val req = HttpRequest.newBuilder(URI(cfg.setting("identityUrl")!!.trimEnd('/') + "/connect/token"))
            .timeout(Duration.ofSeconds(10)).header("Content-Type", "application/x-www-form-urlencoded")
            .header("posserial", serial!!).header("pososversion", os!!).header("presharedkey", crypto.decrypt(pskEnc, ctx(merchantId, "preSharedKey")))
            .POST(HttpRequest.BodyPublishers.ofString(form)).build()
        val r = http.send(req, HttpResponse.BodyHandlers.ofString())
        require(r.statusCode() == 200) { "HTTP ${r.statusCode()}" }
        val t = json.readTree(r.body())
        val token = t.path("access_token").asString()
        tokens[merchantId.toString()] = token to clock.instant().plusSeconds(t.path("expires_in").asLong(3600))
        return token
    }

    // ------------------------------------------------------------------ documents

    /** One line of a receipt before ETA's arithmetic: [gross] after every discount, [grossBefore] before the line's own discount. */
    private data class Item(val code: String, val name: String, val qty: BigDecimal, val unit: String, val gross: Long, val grossBefore: Long, val internal: String)

    fun saleDocument(p: EtaProfile, o: Order, number: String, previous: String): Map<String, Any?> {
        val s = catalog.settings(o.merchantIdOrThrow())
        val codes = productCodes(o)
        val lines = o.lines.filter { !it.voided && it.qty > 0 }
        // The order discount, spread over the lines in proportion (the last line takes the leftover piastres).
        val base = lines.sumOf { it.total }
        var left = o.discount
        val items = lines.mapIndexed { i, l ->
            val share = if (i == lines.lastIndex) left else if (base == 0L) 0 else Math.floorDiv(o.discount * l.total + base / 2, base)
            left -= share
            Item(codes[l.productId] ?: p.defaultItemCode, l.name, qtyOf(l.qty, l.unit), unitOf(l.unit),
                l.total - share, Pricing.lineTotal(l.unitPrice, l.qty, 0, l.unit), l.productId.toString())
        } + listOfNotNull(
            o.serviceCharge.takeIf { it > 0 }?.let { Item(p.defaultItemCode, "Service charge", BigDecimal.ONE, "EA", it, it, "SERVICE") },
        )
        // Prices before VAT: the order's VAT comes on top of each line.
        val inclusive = s.pricesIncludeTax
        val method = if (o.payments.isNotEmpty() && o.payments.all { it.method == "CASH" }) "C" else "O"
        return document(p, "s", number, previous, o.paidAt ?: clock.instant(), items, s.taxBps, inclusive, method, null)
    }

    fun returnDocument(p: EtaProfile, o: Order, refundId: UUID, number: String, previous: String, referenceUuid: String): Map<String, Any?> {
        val s = catalog.settings(o.merchantIdOrThrow())
        val codes = productCodes(o)
        val (amount, linesJson, at) = jdbc.sql("SELECT amount, lines::text, created_at FROM pos_refund WHERE id = ?").param(refundId)
            .query { rs, _ -> Triple(rs.getLong(1), rs.getString(2), rs.getTimestamp(3).toInstant()) }.single()
        val byId = o.lines.associateBy { it.id }
        @Suppress("UNCHECKED_CAST")
        val chosen = json.readValue(linesJson, List::class.java) as List<Map<String, Any?>>
        val items = if (chosen.isEmpty()) {
            listOf(Item(p.defaultItemCode, "Refund", BigDecimal.ONE, "EA", amount, amount, "REFUND"))
        } else chosen.map { c ->
            val l = byId[UUID.fromString(c["lineId"] as String)]!!
            val value = (c["amount"] as Number).toLong()
            Item(codes[l.productId] ?: p.defaultItemCode, l.name, qtyOf((c["qty"] as Number).toInt(), l.unit), unitOf(l.unit), value, value, l.productId.toString())
        }
        // A refund's line values already include the order's tax, so they are always treated as VAT-inclusive.
        val method = if (o.payments.isNotEmpty() && o.payments.all { it.method == "CASH" }) "C" else "O"
        return document(p, "r", number, previous, at, items, s.taxBps, true, method, referenceUuid)
    }

    private fun document(
        p: EtaProfile, type: String, number: String, previous: String, issued: Instant, items: List<Item>, taxBps: Int,
        inclusive: Boolean, paymentMethod: String, referenceUuid: String?,
    ): Map<String, Any?> {
        val rate = BigDecimal.valueOf(taxBps.toLong(), 2)                 // percent, e.g. 14.00
        val factor = BigDecimal.ONE + BigDecimal.valueOf(taxBps.toLong(), 4)
        var totalSales = BigDecimal.ZERO.setScale(5); var totalDiscount = totalSales; var netAmount = totalSales
        var taxTotal = totalSales; var totalAmount = totalSales
        val itemData = items.map { it ->
            val before = if (inclusive) EtaFormat.r5(EtaFormat.dec(it.grossBefore).divide(factor, 10, RoundingMode.HALF_UP)) else EtaFormat.dec(it.grossBefore)
            val net0 = if (inclusive) EtaFormat.r5(EtaFormat.dec(it.gross).divide(factor, 10, RoundingMode.HALF_UP)) else EtaFormat.dec(it.gross)
            val unitPrice = EtaFormat.r5(before.divide(it.qty, 10, RoundingMode.HALF_UP))
            val totalSale = EtaFormat.r5(unitPrice * it.qty)
            val discount = (totalSale - net0).max(BigDecimal.ZERO.setScale(5))
            val net = totalSale - discount
            val tax = EtaFormat.r5(net * rate / BigDecimal(100))
            val total = net + tax
            totalSales += totalSale; totalDiscount += discount; netAmount += net; taxTotal += tax; totalAmount += total
            linkedMapOf<String, Any?>(
                "internalCode" to it.internal, "description" to it.name.take(500), "itemType" to p.itemType, "itemCode" to it.code,
                "unitType" to it.unit, "quantity" to it.qty.setScale(5), "unitPrice" to unitPrice, "netSale" to net, "totalSale" to totalSale,
                "total" to total,
                "itemDiscountData" to if (discount.signum() > 0) listOf(linkedMapOf("amount" to discount, "description" to "Discount")) else emptyList(),
                "taxableItems" to listOf(linkedMapOf("taxType" to "T1", "amount" to tax, "subType" to "V009", "rate" to rate)),
            )
        }
        val header = linkedMapOf<String, Any?>(
            "dateTimeIssued" to DateTimeFormatter.ISO_INSTANT.format(issued.truncatedTo(ChronoUnit.SECONDS).atOffset(ZoneOffset.UTC).toInstant()),
            "receiptNumber" to number, "uuid" to "", "previousUUID" to previous,
        )
        if (referenceUuid != null) header["referenceUUID"] = referenceUuid
        header["currency"] = "EGP"
        return linkedMapOf(
            "header" to header,
            "documentType" to linkedMapOf("receiptType" to type, "typeVersion" to "1.2"),
            "seller" to linkedMapOf(
                "rin" to p.rin, "companyTradeName" to p.tradeName, "branchCode" to p.branchCode,
                "branchAddress" to linkedMapOf("country" to "EG", "governate" to p.governate, "regionCity" to p.regionCity,
                    "street" to p.street, "buildingNumber" to p.buildingNumber),
                "deviceSerialNumber" to p.deviceSerial, "activityCode" to p.activityCode,
            ),
            "buyer" to linkedMapOf("type" to "P"),
            "itemData" to itemData,
            "totalSales" to totalSales, "totalCommercialDiscount" to BigDecimal.ZERO.setScale(5), "totalItemsDiscount" to totalDiscount,
            "netAmount" to netAmount, "feesAmount" to BigDecimal.ZERO.setScale(5), "totalAmount" to totalAmount,
            "taxTotals" to listOf(linkedMapOf("taxType" to "T1", "amount" to taxTotal)),
            "paymentMethod" to paymentMethod,
        )
    }

    private fun qtyOf(qty: Int, unit: String) = if (unit == "KG") BigDecimal.valueOf(qty.toLong(), 3) else BigDecimal.valueOf(qty.toLong())
    private fun unitOf(unit: String) = if (unit == "KG") "KGM" else "EA"

    private fun productCodes(o: Order): Map<UUID, String> {
        val ids = o.lines.map { it.productId }.distinct()
        if (ids.isEmpty()) return emptyMap()
        return jdbc.sql("SELECT id, eta_item_code FROM pos_product WHERE id = ANY(?) AND eta_item_code IS NOT NULL")
            .param(ids.toTypedArray()).query { rs, _ -> rs.getObject(1, UUID::class.java) to rs.getString(2) }.list().toMap()
    }

    private fun Order.merchantIdOrThrow(): UUID =
        jdbc.sql("SELECT merchant_id FROM pos_order WHERE id = ?").param(id).query(UUID::class.java).single()

    private fun profileRow(merchantId: UUID): EtaProfile? =
        jdbc.sql(
            """SELECT enabled, rin, trade_name, branch_code, governate, region_city, street, building_number, activity_code, device_serial,
                      os_version, item_type, default_item_code, client_id, client_secret_enc IS NOT NULL, pre_shared_key_enc IS NOT NULL
               FROM merchant_eta_profile WHERE merchant_id = ?""",
        ).param(merchantId).query { rs, _ ->
            EtaProfile(rs.getBoolean(1), rs.getString(2), rs.getString(3), rs.getString(4), rs.getString(5), rs.getString(6), rs.getString(7),
                rs.getString(8), rs.getString(9), rs.getString(10), rs.getString(11), rs.getString(12), rs.getString(13), rs.getString(14),
                rs.getBoolean(15), rs.getBoolean(16))
        }.optional().orElse(null)

    private fun ctx(merchantId: UUID, field: String) = "eta:$merchantId:$field"

    private fun portalUrl(): String? = runCatching { store.config(EtaReceiptsIntegration.KEY).setting("portalUrl") }.getOrNull()

    private fun shareUrl(portal: String?, uuid: String?, issued: Instant?, total: BigDecimal?, rin: String?) =
        EtaReceiptService.shareUrl(portal, uuid, issued, total, rin)

    companion object {
        /** The link printed as the receipt's QR code: anyone can check the receipt on ETA's portal. */
        fun shareUrl(portal: String?, uuid: String?, issued: Instant?, total: BigDecimal?, rin: String?): String? {
            if (portal == null || uuid == null || issued == null || total == null || rin == null) return null
            val at = DateTimeFormatter.ISO_INSTANT.format(issued.truncatedTo(ChronoUnit.SECONDS))
            return "${portal.trimEnd('/')}/receipts/search/$uuid/share/$at#Total:${total.toPlainString()},IssuerRIN:$rin"
        }

        /** The order's sale receipt for the receipt screens. */
        fun viewFor(jdbc: JdbcClient, portal: String?, orderId: UUID): EReceiptView? =
            jdbc.sql(
                """SELECT r.status, r.receipt_number, r.uuid, r.issued_at, r.total, r.error, p.rin FROM eta_receipt r
                   LEFT JOIN merchant_eta_profile p ON p.merchant_id = r.merchant_id WHERE r.order_id = ? AND r.kind = 'SALE'""",
            ).param(orderId).query { rs, _ ->
                val uuid = rs.getString(3)
                EReceiptView(rs.getString(1), rs.getString(2), uuid,
                    shareUrl(portal, uuid, rs.getTimestamp(4)?.toInstant(), rs.getBigDecimal(5), rs.getString(7)), rs.getString(6))
            }.optional().orElse(null)

        /** Adds a receipt to the queue if the merchant has e-receipts on. Called inside the POS's own transaction. */
        fun queue(jdbc: JdbcClient, merchantId: UUID, orderId: UUID, kind: String, number: String, refundId: UUID? = null) {
            jdbc.sql(
                """INSERT INTO eta_receipt (id, merchant_id, order_id, refund_id, kind, receipt_number)
                   SELECT ?, ?, ?, ?, ?, ? WHERE EXISTS (SELECT 1 FROM merchant_eta_profile WHERE merchant_id = ? AND enabled)
                   ON CONFLICT DO NOTHING""",
            ).args(UUID.randomUUID(), merchantId, orderId, refundId, kind, number, merchantId).update()
        }
    }
}

@Component
@ConditionalOnProperty(name = ["swntq.jobs.enabled"], havingValue = "true", matchIfMissing = true)
class EtaReceiptJob(private val receipts: EtaReceiptService) {
    @Scheduled(fixedDelayString = "\${swntq.eta.interval-ms:15000}", initialDelayString = "\${swntq.eta.initial-delay-ms:20000}")
    @net.javacrumbs.shedlock.spring.annotation.SchedulerLock(name = "eta-receipts", lockAtMostFor = "PT5M")
    fun tick() = receipts.run()
}

@RestController
@RequestMapping("/v1/merchant/eta")
class MerchantEtaController(private val receipts: EtaReceiptService) {
    @GetMapping
    fun get(@AuthenticationPrincipal jwt: Jwt) = jwt.caller().userId.let {
        mapOf("profile" to receipts.profile(it), "counts" to receipts.summary(it))
    }

    @PutMapping
    fun save(@AuthenticationPrincipal jwt: Jwt, @RequestBody b: EtaProfileBody) = receipts.saveProfile(jwt.caller().userId, b)

    @GetMapping("/receipts")
    fun list(@AuthenticationPrincipal jwt: Jwt, @RequestParam(required = false) status: String?, @RequestParam(defaultValue = "50") limit: Int) =
        receipts.receipts(jwt.caller().userId, status, limit)
}
