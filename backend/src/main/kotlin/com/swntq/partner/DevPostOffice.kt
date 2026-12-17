package com.swntq.partner

import com.swntq.calendar.WorkingDays
import com.swntq.fees.FeeCodes
import com.swntq.fees.FeeService
import com.swntq.identity.caller
import com.swntq.rails.MockEgyptPostGateway
import org.springframework.boot.autoconfigure.condition.ConditionalOnBean
import org.springframework.context.annotation.Profile
import org.springframework.security.core.annotation.AuthenticationPrincipal
import org.springframework.security.oauth2.jwt.Jwt
import org.springframework.web.bind.annotation.PostMapping
import org.springframework.web.bind.annotation.RequestBody
import org.springframework.web.bind.annotation.RestController
import java.time.Clock
import java.util.UUID

data class SimulateCash(val amount: Long)

/**
 * Development only: plays the post-office clerk so the customer app can be tested without a branch.
 * Exists only with the dev or test profile AND the mock Egypt Post.
 */
@RestController
@Profile("dev", "test")
@ConditionalOnBean(MockEgyptPostGateway::class)
class DevPostOfficeController(
    private val cash: CashCollectionService,
    private val mock: MockEgyptPostGateway,
    private val fees: FeeService,
    private val days: WorkingDays,
    private val clock: Clock,
) {
    @PostMapping("/v1/dev/post-office/cash")
    fun simulate(@AuthenticationPrincipal jwt: Jwt, @RequestBody b: SimulateCash): ConfirmResponse {
        val now = clock.instant()
        val ref = "EPC-" + UUID.randomUUID().toString().take(8)
        mock.recordCashCollection(ref, days.businessDate(now), b.amount, fees.fee(FeeCodes.EGYPT_POST_CASH_COLLECTION, b.amount, now))
        return cash.confirm(ConfirmRequest(ref, jwt.caller().userId.toString(), b.amount, "DEV-01", now))
    }
}
