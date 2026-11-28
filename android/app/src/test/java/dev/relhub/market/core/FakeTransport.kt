package dev.relhub.market.core

import java.io.ByteArrayInputStream

/** A Transport that answers from a lambda and remembers what it was asked. */
class FakeTransport(
    private val handler: (method: String, url: String, headers: Map<String, String>) -> Transport.Response,
) : Transport {

    data class Call(val method: String, val url: String, val headers: Map<String, String>)

    val calls = mutableListOf<Call>()

    override fun open(method: String, url: String, headers: Map<String, String>): Transport.Response {
        calls += Call(method, url, headers)
        return handler(method, url, headers)
    }
}

/** A canned response; the body is a slice of [bytes] unless [text] is given. */
fun response(
    status: Int = 200,
    text: String? = null,
    bytes: ByteArray = ByteArray(0),
    headers: Map<String, String> = emptyMap(),
): Transport.Response {
    val body = text?.toByteArray(Charsets.UTF_8) ?: bytes
    return object : Transport.Response {
        override val status: Int get() = status
        override fun header(name: String): String? = headers[name]
        override val body: java.io.InputStream get() = ByteArrayInputStream(body)
        override fun close() = Unit
    }
}
