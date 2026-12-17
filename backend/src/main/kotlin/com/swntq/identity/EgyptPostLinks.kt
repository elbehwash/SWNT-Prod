package com.swntq.identity

import com.swntq.common.BadRequest
import com.swntq.common.NotFound
import com.swntq.common.PartnerUnavailable
import com.swntq.common.Unprocessable
import com.swntq.common.args
import com.swntq.merchant.MerchantService
import com.swntq.rails.LinkAccountRequest
import com.swntq.rails.MandateStatus
import com.swntq.rails.RailClient
import com.swntq.rails.RailResult
import org.springframework.dao.DuplicateKeyException
import org.springframework.jdbc.core.simple.JdbcClient
import org.springframework.security.core.annotation.AuthenticationPrincipal
import org.springframework.security.oauth2.jwt.Jwt
import org.springframework.stereotype.Service
import org.springframework.web.bind.annotation.GetMapping
import org.springframework.web.bind.annotation.PostMapping
import org.springframework.web.bind.annotation.RequestBody
import org.springframework.web.bind.annotation.RequestMapping
import org.springframework.web.bind.annotation.RestController
import java.util.UUID

data class EgyptPostLinkView(
    val accountMasked: String,
    val mandateStatus: MandateStatus,
    /** Internal: for the live Egypt Post API it holds the full account number, so it is never sent to the apps. */
    @get:com.fasterxml.jackson.annotation.JsonIgnore val accountRef: String,
)
data class LinkBody(val nationalId: String, val accountNumber: String)

/**
 * The contract requires every customer and merchant to hold an Egypt Post current account and sign a debit
 * mandate. Customers need it to pay from that account in the app; merchants need it to receive payouts.
 */
@Service
class EgyptPostLinkService(
    private val jdbc: JdbcClient,
    private val users: UserRepository,
    private val ids: NationalIds,
    private val rails: RailClient,
    private val merchants: MerchantService,
) {
    fun link(caller: Caller, nationalIdRaw: String, accountNumber: String): EgyptPostLinkView {
        val nationalId = ids.validate(nationalIdRaw)
        val user = users.find(caller.userId)!!
        try {
            jdbc.sql("UPDATE app_user SET national_id_hash = ?, national_id_enc = ? WHERE id = ?")
                .args(ids.lookupHash(nationalId), ids.encrypt(nationalId), user.id).update()
        } catch (e: DuplicateKeyException) {
            throw BadRequest("national_id_in_use", "This national ID is already linked to another account")
        }
        val (ownerType, ownerId) = owner(caller)
        val r = rails.linkAccount(LinkAccountRequest("link:$ownerType:$ownerId:$accountNumber", ownerId, nationalId, user.phone, accountNumber, user.fullName))
        val link = when (r) {
            is RailResult.Success -> r.value
            is RailResult.Declined -> throw Unprocessable(r.code, r.reason)
            is RailResult.Unavailable -> throw PartnerUnavailable("Egypt Post is not reachable. Try again shortly")
        }
        save(ownerType, ownerId, link.accountRef, link.accountMasked, link.mandateStatus, link.mandateRef)
        // An active Egypt Post account means Egypt Post has verified the person at a branch.
        if (link.mandateStatus == MandateStatus.ACTIVE && caller.role == Role.CUSTOMER && user.kycTier < 2) users.setKycTier(user.id, 2)
        return get(ownerType, ownerId)!!
    }

    fun refresh(caller: Caller): EgyptPostLinkView {
        val (ownerType, ownerId) = owner(caller)
        val current = get(ownerType, ownerId) ?: throw NotFound("Egypt Post account")
        when (val r = rails.mandateStatus(current.accountRef)) {
            is RailResult.Success -> jdbc.sql("UPDATE egypt_post_link SET mandate_status = ?, updated_at = now() WHERE owner_type = ? AND owner_id = ?")
                .args(r.value.name, ownerType, ownerId).update()
            else -> throw PartnerUnavailable("Egypt Post is not reachable. Try again shortly")
        }
        return get(ownerType, ownerId)!!
    }

    fun view(caller: Caller): EgyptPostLinkView? = owner(caller).let { get(it.first, it.second) }

    fun get(ownerType: String, ownerId: UUID): EgyptPostLinkView? =
        jdbc.sql("SELECT account_masked, mandate_status, account_ref FROM egypt_post_link WHERE owner_type = ? AND owner_id = ?")
            .args(ownerType, ownerId)
            .query { rs, _ -> EgyptPostLinkView(rs.getString(1), MandateStatus.valueOf(rs.getString(2)), rs.getString(3)) }
            .optional().orElse(null)

    private fun save(ownerType: String, ownerId: UUID, ref: String, masked: String, status: MandateStatus, mandateRef: String?) {
        jdbc.sql(
            """INSERT INTO egypt_post_link (owner_type, owner_id, account_ref, account_masked, mandate_status, mandate_ref)
               VALUES (?, ?, ?, ?, ?, ?) ON CONFLICT (owner_type, owner_id) DO UPDATE SET account_ref = EXCLUDED.account_ref,
               account_masked = EXCLUDED.account_masked, mandate_status = EXCLUDED.mandate_status,
               mandate_ref = EXCLUDED.mandate_ref, updated_at = now()""",
        ).args(ownerType, ownerId, ref, masked, status.name, mandateRef).update()
    }

    private fun owner(caller: Caller): Pair<String, UUID> = when (caller.role) {
        Role.CUSTOMER -> "CUSTOMER" to caller.userId
        Role.MERCHANT -> "MERCHANT" to merchants.requireByOwner(caller.userId).id
        Role.ADMIN -> throw BadRequest("not_supported", "Admins have no Egypt Post account")
    }
}

@RestController
@RequestMapping("/v1/egypt-post/link")
class EgyptPostLinkController(private val links: EgyptPostLinkService) {
    @PostMapping fun link(@AuthenticationPrincipal jwt: Jwt, @RequestBody b: LinkBody) = links.link(jwt.caller(), b.nationalId, b.accountNumber)
    @GetMapping fun view(@AuthenticationPrincipal jwt: Jwt): Map<String, Any?> = mapOf("link" to links.view(jwt.caller()))
    @PostMapping("/refresh") fun refresh(@AuthenticationPrincipal jwt: Jwt) = links.refresh(jwt.caller())
}
