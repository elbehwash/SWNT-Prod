package com.swntq.wallet

import com.swntq.identity.EgyptPostLinkService
import com.swntq.identity.EgyptPostLinkView
import com.swntq.identity.UserRepository
import com.swntq.identity.caller
import com.swntq.ledger.AccountType
import com.swntq.ledger.LedgerService
import com.swntq.ledger.OwnerType
import com.swntq.ledger.StatementLine
import com.swntq.payments.LimitsProperties
import com.swntq.payments.TierLimits
import com.swntq.platform.FeaturesProperties
import org.springframework.security.core.annotation.AuthenticationPrincipal
import org.springframework.security.oauth2.jwt.Jwt
import org.springframework.stereotype.Service
import org.springframework.web.bind.annotation.GetMapping
import org.springframework.web.bind.annotation.RequestMapping
import org.springframework.web.bind.annotation.RequestParam
import org.springframework.web.bind.annotation.RestController
import java.util.UUID

/**
 * The customer has two ways to pay:
 *  - the SWNTQ balance, topped up with cash at any post office (Egypt Post confirms each top-up to SWNTQ);
 *  - their Egypt Post current account, debited in real time under the signed debit mandate.
 */
data class WalletView(
    val balance: Long,
    val currency: String,
    val kycTier: Int,
    val limits: TierLimits,
    val egyptPost: EgyptPostLinkView?,
    /** False: there is no SWNTQ balance; the app pays from [egyptPost] and hides the balance and cash top-up. */
    val storedValue: Boolean = true,
)

@Service
class WalletService(
    private val ledger: LedgerService,
    private val users: UserRepository,
    private val limits: LimitsProperties,
    private val links: EgyptPostLinkService,
    private val features: FeaturesProperties,
) {
    fun view(userId: UUID): WalletView {
        val u = users.find(userId)!!
        return WalletView(
            ledger.balance(walletOf(userId)), "EGP", u.kycTier, limits.forTier(u.kycTier), links.get("CUSTOMER", userId), features.storedValue,
        )
    }

    fun history(userId: UUID, limit: Int): List<StatementLine> = ledger.statement(walletOf(userId), limit.coerceIn(1, 100))

    private fun walletOf(userId: UUID) = ledger.accountId(OwnerType.CUSTOMER, userId, AccountType.WALLET)
        ?: ledger.ensureAccount(OwnerType.CUSTOMER, userId, AccountType.WALLET)
}

@RestController
@RequestMapping("/v1/wallet")
class WalletController(private val wallet: WalletService) {
    @GetMapping
    fun view(@AuthenticationPrincipal jwt: Jwt) = wallet.view(jwt.caller().userId)

    @GetMapping("/transactions")
    fun history(@AuthenticationPrincipal jwt: Jwt, @RequestParam(defaultValue = "50") limit: Int) =
        wallet.history(jwt.caller().userId, limit)
}
