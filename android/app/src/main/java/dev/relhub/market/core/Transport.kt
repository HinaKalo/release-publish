package dev.relhub.market.core

import java.io.ByteArrayInputStream
import java.io.Closeable
import java.io.IOException
import java.io.InputStream
import java.net.HttpURLConnection
import java.net.SocketTimeoutException
import java.net.URL

/**
 * The bit of HTTP the client needs. Tests inject a fake; the app uses
 * [HttpTransport], which is plain `HttpURLConnection` — no dependency, and the
 * same behaviour on the JVM and on Android.
 */
interface Transport {

    fun open(method: String, url: String, headers: Map<String, String>): Response

    interface Response : Closeable {
        val status: Int
        fun header(name: String): String?
        val body: InputStream
    }
}

/** A Response backed by one request; closing it closes the connection. */
private class UrlConnectionResponse(private val conn: HttpURLConnection) : Transport.Response {
    override val status: Int = conn.responseCode
    override fun header(name: String): String? = conn.getHeaderField(name)
    override val body: InputStream
        get() = (if (status in 200..299) conn.inputStream else conn.errorStream) ?: ByteArrayInputStream(ByteArray(0))

    override fun close() {
        // Draining is not needed: the client always reads what it opens, and
        // keep-alive reuse is HttpURLConnection's business.
        conn.disconnect()
    }
}

class HttpTransport(
    private val connectTimeoutMs: Int = 8_000,
    private val readTimeoutMs: Int = 20_000,
    private val userAgent: String = "relhub-market",
) : Transport {

    override fun open(method: String, url: String, headers: Map<String, String>): Transport.Response {
        val conn = try {
            (URL(url).openConnection() as HttpURLConnection)
        } catch (e: IOException) {
            throw RelhubException(ErrorCodes.NETWORK, "cannot open $url: ${e.message}")
        }
        conn.requestMethod = method
        conn.connectTimeout = connectTimeoutMs
        conn.readTimeout = readTimeoutMs
        conn.instanceFollowRedirects = true
        conn.setRequestProperty("User-Agent", userAgent)
        for ((k, v) in headers) conn.setRequestProperty(k, v)
        try {
            // Reading the status is what actually connects; map the usual
            // transport failures to one retryable code.
            conn.responseCode
        } catch (e: SocketTimeoutException) {
            conn.disconnect()
            throw RelhubException(ErrorCodes.NETWORK, "timeout talking to $url")
        } catch (e: IOException) {
            conn.disconnect()
            throw RelhubException(ErrorCodes.NETWORK, "cannot reach $url: ${e.message}")
        }
        return UrlConnectionResponse(conn)
    }
}
