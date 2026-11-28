package dev.relhub.market.core

import org.json.JSONException
import org.json.JSONObject
import java.io.File
import java.io.IOException
import java.io.InputStream
import java.net.URLEncoder

/**
 * Client for the release-publish REST API: the same reads the Go SDK performs
 * (`Info`, `Apps`, `Check`, `Latest`, `Releases`) plus a resuming downloader that
 * verifies size and SHA-256 before a file may be installed.
 *
 * Reads are open — the network boundary is the access control — so there is no
 * token here. Manifests are verified against the keys pinned by the caller; the
 * booleans the server sends back are ignored and recomputed from the signature.
 */
class RelhubClient(
    baseUrl: String,
    private val transport: Transport = HttpTransport(),
    /** Base64 Ed25519 keys; empty means "check the shape only", like the Go SDK. */
    val trustedKeys: List<ByteArray> = emptyList(),
) {

    val baseUrl: String = baseUrl.trim().trimEnd('/')

    fun url(path: String): String = "$baseUrl/${path.trimStart('/')}"

    fun info(): ServerInfo = ServerInfo.parse(getJson("v1/info"))

    fun apps(): List<AppInfo> =
        getJson("v1/apps").optJSONArray("apps").objects().map(AppInfo::parse)

    fun app(id: String): AppInfo = AppInfo.parse(getJson("v1/apps/${enc(id)}"))

    /**
     * Asks what a client at [versionCode] may install on [channel], verifies the
     * manifest and recomputes the verdict. Pass 0 to ask for the newest release.
     */
    fun check(
        app: String,
        platform: String,
        versionCode: Long,
        channel: String = Manifest.DEFAULT_CHANNEL,
    ): CheckResult {
        val query = "platform=${enc(platform)}&channel=${enc(channel)}&versionCode=$versionCode"
        val raw = getJson("v1/apps/${enc(app)}/check?$query")
        val result = CheckResult.parse(raw)
        return settle(result, app, platform, channel, versionCode)
    }

    /** The manifest a channel currently offers, verified. */
    fun latest(app: String, platform: String, channel: String = Manifest.DEFAULT_CHANNEL): Manifest {
        val encodedChannel = enc(channel)
        val m = Manifest.parse(getJson("v1/apps/${enc(app)}/${enc(platform)}/latest?channel=$encodedChannel"))
        m.verify(trustedKeys)
        if (m.app != app || m.platform != platform || m.channel != channel) {
            throw RelhubException(
                ErrorCodes.PROTOCOL,
                "the server answered with the manifest of ${m.app}/${m.platform}/${m.channel}",
            )
        }
        return m
    }

    fun releases(
        app: String,
        platform: String,
        limit: Int = 50,
        before: Long = 0,
        includeYanked: Boolean = false,
    ): ReleaseList {
        val q = StringBuilder("limit=$limit")
        if (before > 0) q.append("&before=$before")
        if (includeYanked) q.append("&includeYanked=1")
        return ReleaseList.parse(getJson("v1/apps/${enc(app)}/${enc(platform)}/releases?$q"))
    }

    fun release(app: String, platform: String, versionCode: Long): Release =
        Release.parse(getJson("v1/apps/${enc(app)}/${enc(platform)}/releases/$versionCode"))

    fun healthz(): Boolean {
        transport.open("GET", url("healthz"), emptyMap()).use { r ->
            return r.status == 200
        }
    }

    /**
     * Downloads a manifest's package into [dest], resuming a previous attempt and
     * verifying size and SHA-256. The file only appears under [dest] once it is
     * complete, so a half-written package can never be installed.
     */
    fun download(
        manifest: Manifest,
        dest: File,
        progress: ((done: Long, total: Long) -> Unit)? = null,
    ): File = downloadVerified(manifest.downloadPath(), manifest.size, manifest.sha256, dest, progress)

    /**
     * Downloads one history entry the user picked. The record comes from the open
     * API and is not signed, so this is for deliberate, manual installs only.
     */
    fun downloadRelease(
        release: Release,
        dest: File,
        progress: ((done: Long, total: Long) -> Unit)? = null,
    ): File = downloadVerified(release.downloadPath(), release.size, release.sha256, dest, progress)

    private fun fetch(path: String, offset: Long, sha256: String, headers: MutableMap<String, String>): Transport.Response {
        headers["Accept-Encoding"] = "identity"
        if (offset > 0) {
            headers["Range"] = "bytes=$offset-"
            headers["If-Range"] = "\"$sha256\""
        }
        return transport.open("GET", url(path), headers)
    }

    private val restarts = 2
    private val retries = 3

    private fun downloadVerified(
        path: String,
        size: Long,
        sha256: String,
        dest: File,
        progress: ((Long, Long) -> Unit)?,
    ): File {
        if (dest.isFile && dest.length() == size && Crypto.sha256Hex(dest) == sha256) {
            progress?.invoke(size, size)
            return dest
        }
        val part = File(dest.path + ".part")
        var waitMs = 1_000L
        var attempt = 0
        var restartCount = 0
        while (true) {
            try {
                fetchInto(path, size, sha256, part, progress)
                break
            } catch (e: RestartDownload) {
                if (restartCount++ >= restarts) throw e.cause ?: e
            } catch (e: RelhubException) {
                if (!isRetryable(e) || attempt++ >= retries) throw e
                Thread.sleep(waitMs)
                waitMs *= 2
            }
        }
        val (gotSize, gotHash) = part.length() to Crypto.sha256Hex(part)
        if (gotSize != size || gotHash != sha256) {
            part.delete()
            throw RelhubException(
                ErrorCodes.CHECKSUM,
                "the package does not match its manifest (size $gotSize of $size, sha256 $gotHash)",
            )
        }
        dest.parentFile?.mkdirs()
        if (!part.renameTo(dest)) {
            part.copyTo(dest, overwrite = true)
            part.delete()
        }
        return dest
    }

    private class RestartDownload(cause: Throwable? = null) : Exception(cause)

    private fun fetchInto(
        path: String,
        size: Long,
        sha256: String,
        part: File,
        progress: ((Long, Long) -> Unit)?,
    ) {
        var offset = if (part.isFile) part.length() else 0L
        if (offset > size) offset = 0
        if (offset == size) return // nothing left; the caller verifies it
        val response = fetch(path, offset, sha256, mutableMapOf())
        response.use { r ->
            val truncate: Boolean
            when {
                r.status == 206 && offset > 0 && contentRangeStart(r.header("Content-Range")) == offset -> truncate = false
                r.status == 200 -> truncate = true
                r.status == 416 || r.status == 206 -> {
                    // Either the partial file is longer than the package or the
                    // server answered a Range we did not ask for: start over.
                    part.delete()
                    throw RestartDownload()
                }
                r.status >= 500 || r.status == 429 -> throw statusError(r)
                else -> throw apiError(r)
            }
            // The server names the build it is sending; refuse another one early.
            val advertised = r.header("X-Content-SHA256")
            if (!advertised.isNullOrEmpty() && advertised != sha256) {
                throw RelhubException(
                    ErrorCodes.CHECKSUM,
                    "the server offers a different build ($advertised)",
                )
            }
            if (truncate) offset = 0
            part.parentFile?.mkdirs()
            var done = offset
            val out = java.io.FileOutputStream(part, /* append = */ !truncate)
            out.use { sink ->
                java.io.BufferedOutputStream(sink, 64 * 1024).use { buffered ->
                    copyStream(r.body, buffered) { n ->
                        done += n
                        progress?.invoke(done, size)
                    }
                    buffered.flush()
                }
            }
            if (done < size) {
                throw RelhubException(ErrorCodes.NETWORK, "the download stopped at $done of $size bytes")
            }
        }
    }

    private fun copyStream(input: InputStream, out: java.io.OutputStream, onChunk: (Long) -> Unit) {
        val buffer = ByteArray(64 * 1024)
        while (true) {
            val n = try {
                input.read(buffer)
            } catch (e: IOException) {
                throw RelhubException(ErrorCodes.NETWORK, "the download broke off: ${e.message}")
            }
            if (n < 0) return
            out.write(buffer, 0, n)
            onChunk(n.toLong())
        }
    }

    /** Recomputes everything the server could have lied about. */
    private fun settle(r: CheckResult, app: String, platform: String, channel: String, have: Long): CheckResult {
        val m = r.manifest
            ?: throw RelhubException(ErrorCodes.PROTOCOL, "the server sent no manifest")
        m.verify(trustedKeys)
        if (m.app != app || m.platform != platform || m.channel != channel) {
            throw RelhubException(
                ErrorCodes.PROTOCOL,
                "the server answered with the manifest of ${m.app}/${m.platform}/${m.channel}",
            )
        }
        val available = m.versionCode > have
        return r.copy(
            currentVersionCode = have,
            updateAvailable = available,
            mandatory = available && m.mandatory(have),
            downloadPath = m.downloadPath(),
        )
    }

    // --- plumbing ---

    private fun getJson(path: String): JSONObject {
        transport.open("GET", url(path), mapOf("Accept" to "application/json")).use { r ->
            if (r.status !in 200..299) throw apiError(r)
            val body = readLimited(r.body, MAX_JSON_BYTES)
            val text = String(body, Charsets.UTF_8)
            return try {
                JSONObject(text)
            } catch (e: JSONException) {
                throw RelhubException(ErrorCodes.PROTOCOL, "unreadable answer from $path: ${e.message}")
            }
        }
    }

    private fun readLimited(input: InputStream, limit: Long): ByteArray {
        val out = java.io.ByteArrayOutputStream()
        val buffer = ByteArray(16 * 1024)
        var total = 0L
        while (true) {
            val n = try {
                input.read(buffer)
            } catch (e: IOException) {
                throw RelhubException(ErrorCodes.NETWORK, "the answer broke off: ${e.message}")
            }
            if (n < 0) break
            total += n
            if (total > limit) throw RelhubException(ErrorCodes.PROTOCOL, "the answer is larger than $limit bytes")
            out.write(buffer, 0, n)
        }
        return out.toByteArray()
    }

    private fun apiError(r: Transport.Response): RelhubException {
        val code = codeFromStatus(r.status)
        val text = try {
            readLimited(r.body, 64 * 1024).toString(Charsets.UTF_8)
        } catch (_: Exception) {
            ""
        }
        val (wireCode, message) = parseErrorBody(text)
        return RelhubException(wireCode ?: code, message ?: "HTTP ${r.status}", r.status)
    }

    private fun statusError(r: Transport.Response) =
        RelhubException(codeFromStatus(r.status), "HTTP ${r.status}", r.status)

    private fun enc(s: String): String = URLEncoder.encode(s, "UTF-8")

    companion object {
        const val MAX_JSON_BYTES: Long = 32L shl 20

        /** Pulls `{code, message}` out of an error envelope, or (null, null). */
        internal fun parseErrorBody(text: String): Pair<String?, String?> {
            if (text.isBlank()) return null to null
            return try {
                val err = JSONObject(text).optJSONObject("error")
                if (err == null) null to null
                else err.optString("code").ifEmpty { null } to err.optString("message").ifEmpty { null }
            } catch (_: JSONException) {
                null to null
            }
        }

        /** Start offset of a `bytes 0-…/…` Content-Range, or -1. */
        internal fun contentRangeStart(header: String?): Long {
            if (header == null || !header.startsWith("bytes ")) return -1
            val rest = header.removePrefix("bytes ")
            val dash = rest.indexOf('-')
            if (dash <= 0) return -1
            return rest.substring(0, dash).toLongOrNull() ?: -1
        }
    }
}
