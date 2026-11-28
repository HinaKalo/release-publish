package dev.relhub.market.core

/**
 * The error model of the release-publish API: one code per failure, travelling
 * as `{"error":{"code":...,"message":...}}` over REST.
 */
class RelhubException(
    val code: String,
    message: String,
    /** HTTP status when the failure came from a response, 0 when it is local. */
    val status: Int = 0,
) : Exception(message) {

    override fun toString(): String = "$code: ${message}"
}

object ErrorCodes {
    const val INVALID_ARGUMENT = "invalid_argument"
    const val NOT_FOUND = "not_found"
    const val UNAUTHORIZED = "unauthorized"
    const val FORBIDDEN = "forbidden"
    const val CONFLICT = "conflict"
    const val TOO_LARGE = "too_large"
    const val UNAVAILABLE = "unavailable"
    const val INTERNAL = "internal"

    /** Local codes that never cross the wire, mirroring the Go SDK's checksum error. */
    const val CHECKSUM = "checksum_mismatch"
    const val NETWORK = "network"
    const val PROTOCOL = "protocol"
}

fun httpStatus(code: String): Int = when (code) {
    ErrorCodes.INVALID_ARGUMENT -> 400
    ErrorCodes.NOT_FOUND -> 404
    ErrorCodes.UNAUTHORIZED -> 401
    ErrorCodes.FORBIDDEN -> 403
    ErrorCodes.CONFLICT -> 409
    ErrorCodes.TOO_LARGE -> 413
    ErrorCodes.UNAVAILABLE -> 503
    else -> 500
}

/** The inverse mapping, for responses whose body carries no error (proxies, 404s). */
fun codeFromStatus(status: Int): String = when (status) {
    400 -> ErrorCodes.INVALID_ARGUMENT
    401 -> ErrorCodes.UNAUTHORIZED
    403 -> ErrorCodes.FORBIDDEN
    404 -> ErrorCodes.NOT_FOUND
    409 -> ErrorCodes.CONFLICT
    413 -> ErrorCodes.TOO_LARGE
    502, 503, 504 -> ErrorCodes.UNAVAILABLE
    else -> ErrorCodes.INTERNAL
}

/** Retryable failures: the caller may try the same request again later. */
fun isRetryable(e: Throwable): Boolean = when (e) {
    is RelhubException -> e.code == ErrorCodes.UNAVAILABLE || e.code == ErrorCodes.NETWORK || e.code == ErrorCodes.INTERNAL
    else -> false
}
