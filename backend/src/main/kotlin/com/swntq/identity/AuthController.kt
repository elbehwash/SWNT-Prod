package com.swntq.identity

import com.swntq.platform.RateLimitProperties
import com.swntq.platform.RateLimiter
import jakarta.servlet.http.HttpServletRequest
import jakarta.validation.Valid
import java.time.Duration
import jakarta.validation.constraints.NotBlank
import jakarta.validation.constraints.Size
import org.springframework.security.core.annotation.AuthenticationPrincipal
import org.springframework.security.oauth2.jwt.Jwt
import org.springframework.web.bind.annotation.GetMapping
import org.springframework.web.bind.annotation.PostMapping
import org.springframework.web.bind.annotation.PutMapping
import org.springframework.web.bind.annotation.RequestBody
import org.springframework.web.bind.annotation.RequestMapping
import org.springframework.web.bind.annotation.RestController

data class OtpRequestBody(@field:NotBlank val phone: String)
data class OtpVerifyBody(
    @field:NotBlank val phone: String,
    @field:NotBlank val code: String,
    val role: Role,
    @field:NotBlank val devicePublicKey: String,
    @field:Size(max = 80) val deviceName: String? = null,
)
data class RefreshBody(@field:NotBlank val refreshToken: String)
data class PinBody(@field:NotBlank val pin: String, val currentPin: String? = null)
data class ProfileBody(@field:NotBlank @field:Size(max = 120) val fullName: String)
data class Me(val userId: String, val phone: String, val fullName: String?, val role: Role, val kycTier: Int, val hasPin: Boolean)

@RestController
@RequestMapping("/v1/auth")
class AuthController(
    private val auth: AuthService,
    private val users: UserRepository,
    private val limiter: RateLimiter,
    private val limits: RateLimitProperties,
) {

    /** Each code is an SMS we pay for: limited per phone and per client address (stops SMS pumping). */
    @PostMapping("/otp/request")
    fun requestOtp(@Valid @RequestBody b: OtpRequestBody, request: HttpServletRequest): OtpRequested {
        val phone = Phone.normalize(b.phone)
        val wait = "Too many codes requested. Try again later"
        limiter.check("otp-phone-10m", phone, limits.otpPerPhonePer10Minutes, Duration.ofMinutes(10), wait)
        limiter.check("otp-phone-day", phone, limits.otpPerPhonePerDay, Duration.ofDays(1), wait)
        limiter.check("otp-ip-hour", request.remoteAddr, limits.otpPerIpPerHour, Duration.ofHours(1), wait)
        return auth.requestOtp(b.phone)
    }

    @PostMapping("/otp/verify")
    fun verifyOtp(@Valid @RequestBody b: OtpVerifyBody) = auth.verifyOtp(b.phone, b.code, b.role, b.devicePublicKey, b.deviceName)

    @PostMapping("/refresh")
    fun refresh(@Valid @RequestBody b: RefreshBody) = auth.refresh(b.refreshToken)

    @PutMapping("/pin")
    fun setPin(@AuthenticationPrincipal jwt: Jwt, @Valid @RequestBody b: PinBody) { auth.setPin(jwt.caller(), b.pin, b.currentPin) }

    @PostMapping("/sign-out")
    fun signOut(@AuthenticationPrincipal jwt: Jwt) { auth.signOut(jwt.caller()) }
}

@RestController
@RequestMapping("/v1/me")
class MeController(private val users: UserRepository) {
    @GetMapping
    fun me(@AuthenticationPrincipal jwt: Jwt): Me {
        val u = users.find(jwt.caller().userId)!!
        return Me(u.id.toString(), u.phone, u.fullName, u.role, u.kycTier, u.pinHash != null)
    }

    @PutMapping
    fun update(@AuthenticationPrincipal jwt: Jwt, @Valid @RequestBody b: ProfileBody): Me {
        users.setProfile(jwt.caller().userId, b.fullName.trim())
        return me(jwt)
    }
}
