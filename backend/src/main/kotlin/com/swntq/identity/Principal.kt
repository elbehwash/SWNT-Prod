package com.swntq.identity

import org.springframework.security.oauth2.jwt.Jwt
import java.util.UUID

/** The signed-in caller, read from the access token. */
data class Caller(val userId: UUID, val deviceId: UUID, val role: Role)

fun Jwt.caller() = Caller(UUID.fromString(subject), UUID.fromString(getClaimAsString("did")!!), Role.valueOf(getClaimAsString("role")!!))
