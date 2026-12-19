package com.swntq.identity

import com.swntq.common.NotFound
import com.swntq.common.args
import org.springframework.boot.context.properties.ConfigurationProperties
import org.springframework.jdbc.core.simple.JdbcClient
import org.springframework.security.core.annotation.AuthenticationPrincipal
import org.springframework.security.oauth2.jwt.Jwt
import org.springframework.stereotype.Service
import org.springframework.transaction.annotation.Transactional
import org.springframework.web.bind.annotation.DeleteMapping
import org.springframework.web.bind.annotation.GetMapping
import org.springframework.web.bind.annotation.PathVariable
import org.springframework.web.bind.annotation.RequestMapping
import org.springframework.web.bind.annotation.RestController
import java.sql.Timestamp
import java.time.Clock
import java.time.Duration
import java.time.Instant
import java.util.UUID

/**
 * Customer and merchant checks that do not depend on Egypt Post. Amounts in piastres.
 *  - A device signed in for less than [newDeviceHours] on an account that already had another device pays at most
 *    [newDevicePerPayment] per payment and [newDeviceDaily] a day (protects against SIM swap and stolen OTPs).
 *  - A business that is not verified yet takes at most [unverifiedMonthlyCap] a calendar month.
 */
@ConfigurationProperties("swntq.kyc")
data class KycProperties(
    val newDeviceHours: Long = 24,
    val newDevicePerPayment: Long = 100_000,
    val newDeviceDaily: Long = 200_000,
    val unverifiedMonthlyCap: Long = 2_000_000,
)

data class DeviceView(val id: UUID, val name: String?, val createdAt: Instant, val lastSeenAt: Instant?, val current: Boolean, val restrictedUntil: Instant?)

@Service
class DeviceService(private val jdbc: JdbcClient, private val props: KycProperties, private val clock: Clock) {

    fun list(caller: Caller): List<DeviceView> {
        val first = firstDeviceAt(caller.userId)
        return jdbc.sql("SELECT id, name, created_at, last_seen_at FROM device WHERE user_id = ? AND active ORDER BY created_at DESC")
            .param(caller.userId).query { rs, _ ->
                val id = rs.getObject(1, UUID::class.java)
                val created = rs.getTimestamp(3).toInstant()
                DeviceView(id, rs.getString(2), created, rs.getTimestamp(4)?.toInstant(), id == caller.deviceId, restrictedUntil(created, first))
            }.list()
    }

    /** Signs out another device of the same user: it can no longer refresh, sign money requests or pay. */
    @Transactional
    fun revoke(caller: Caller, deviceId: UUID, reason: String = "SIGNED_OUT_BY_USER") {
        val n = jdbc.sql("UPDATE device SET active = FALSE, revoked_reason = ? WHERE id = ? AND user_id = ? AND active")
            .args(reason, deviceId, caller.userId).update()
        if (n == 0) throw NotFound("Device")
        jdbc.sql("UPDATE refresh_token SET revoked = TRUE WHERE device_id = ?").param(deviceId).update()
    }

    /** Until when this device has new-device limits, or null when it has none. */
    fun restrictedUntil(userId: UUID, deviceId: UUID): Instant? {
        val created = jdbc.sql("SELECT created_at FROM device WHERE id = ? AND user_id = ?").args(deviceId, userId)
            .query { rs, _ -> rs.getTimestamp(1).toInstant() }.optional().orElse(null) ?: return null
        return restrictedUntil(created, firstDeviceAt(userId))
    }

    private fun firstDeviceAt(userId: UUID): Instant? =
        jdbc.sql("SELECT MIN(created_at) FROM device WHERE user_id = ?").param(userId).query { rs, _ -> rs.getTimestamp(1)?.toInstant() }.single()

    /** The account's very first device is trusted (it signed up); a later one waits [KycProperties.newDeviceHours]. */
    private fun restrictedUntil(created: Instant, first: Instant?): Instant? {
        if (first == null || !created.isAfter(first)) return null
        val until = created.plus(Duration.ofHours(props.newDeviceHours))
        return until.takeIf { it.isAfter(clock.instant()) }
    }

    fun seen(deviceId: UUID) {
        jdbc.sql("UPDATE device SET last_seen_at = ? WHERE id = ?").args(Timestamp.from(clock.instant()), deviceId).update()
    }
}

@RestController
@RequestMapping("/v1/me/devices")
class DeviceController(private val devices: DeviceService) {
    @GetMapping fun list(@AuthenticationPrincipal jwt: Jwt) = devices.list(jwt.caller())
    @DeleteMapping("/{id}") fun revoke(@AuthenticationPrincipal jwt: Jwt, @PathVariable id: UUID) = devices.revoke(jwt.caller(), id)
}
