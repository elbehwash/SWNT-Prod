package com.swntq.common

import org.springframework.http.HttpStatus
import org.springframework.http.ResponseEntity
import org.springframework.web.bind.MethodArgumentNotValidException
import org.springframework.web.bind.annotation.ExceptionHandler
import org.springframework.web.bind.annotation.RestControllerAdvice

/** A failure the client can act on. [code] is stable and machine-readable; the apps translate it. */
open class ApiException(val status: HttpStatus, val code: String, message: String) : RuntimeException(message)

open class NotFound(what: String) : ApiException(HttpStatus.NOT_FOUND, "not_found", "$what not found")
open class BadRequest(code: String, message: String) : ApiException(HttpStatus.BAD_REQUEST, code, message)
open class Unauthorized(code: String, message: String) : ApiException(HttpStatus.UNAUTHORIZED, code, message)
open class Forbidden(code: String, message: String) : ApiException(HttpStatus.FORBIDDEN, code, message)
open class Conflict(code: String, message: String) : ApiException(HttpStatus.CONFLICT, code, message)
open class Unprocessable(code: String, message: String) : ApiException(HttpStatus.UNPROCESSABLE_CONTENT, code, message)
open class PartnerUnavailable(message: String) : ApiException(HttpStatus.SERVICE_UNAVAILABLE, "partner_unavailable", message)

data class ErrorBody(val error: ErrorDetail)
data class ErrorDetail(val code: String, val message: String)

@RestControllerAdvice
class ErrorHandler {
    @ExceptionHandler(ApiException::class)
    fun api(e: ApiException) = ResponseEntity.status(e.status).body(ErrorBody(ErrorDetail(e.code, e.message ?: e.code)))

    @ExceptionHandler(MethodArgumentNotValidException::class)
    fun validation(e: MethodArgumentNotValidException): ResponseEntity<ErrorBody> {
        val msg = e.bindingResult.fieldErrors.joinToString("; ") { "${it.field}: ${it.defaultMessage}" }
        return ResponseEntity.badRequest().body(ErrorBody(ErrorDetail("invalid_request", msg)))
    }
}
