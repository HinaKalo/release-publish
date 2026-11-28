package dev.relhub.market.core

import org.json.JSONObject

/**
 * The signed manifest, the one thing a client must verify: it carries the
 * release a channel offers, that channel's forced-update floor and its notes.
 *
 * [signingPayload] reproduces `relproto.Manifest.signingPayload` byte for byte;
 * one space or line ending too many and every signature fails, so it is covered
 * by vectors generated from the Go code (see `src/test/resources`).
 */
data class Manifest(
    val app: String,
    val platform: String,
    val channel: String,
    val versionCode: Long,
    val versionName: String,
    val file: String,
    val size: Long,
    val sha256: String,
    val minVersionCode: Long,
    val notes: String,
    val publishedAt: String,
    val keyId: String,
    val signature: String,
) {

    /** The exact bytes the server signed. */
    fun signingPayload(): ByteArray {
        val notesHash = Crypto.sha256Hex(notes.toByteArray(Charsets.UTF_8))
        val b = StringBuilder()
        b.append(SIGNATURE_PREFIX).append('\n')
        b.append("app=").append(app).append('\n')
        b.append("platform=").append(platform).append('\n')
        b.append("channel=").append(channel).append('\n')
        b.append("versionCode=").append(versionCode).append('\n')
        b.append("versionName=").append(versionName).append('\n')
        b.append("file=").append(file).append('\n')
        b.append("size=").append(size).append('\n')
        b.append("sha256=").append(sha256).append('\n')
        b.append("minVersionCode=").append(minVersionCode).append('\n')
        b.append("publishedAt=").append(publishedAt).append('\n')
        b.append("notesSha256=").append(notesHash).append('\n')
        return b.toString().toByteArray(Charsets.UTF_8)
    }

    /** Shape check, mirroring `relproto.Manifest.Validate`; not the signature. */
    fun validate() {
        requireField(ValidIds.app(app), "bad app id", app)
        requireField(ValidIds.platform(platform), "bad platform", platform)
        requireField(channel.isNotEmpty() && ValidIds.channel(channel), "bad channel", channel)
        requireField(versionCode >= 1, "versionCode must be positive", versionCode)
        requireField(ValidIds.versionName(versionName), "bad versionName", versionName)
        requireField(ValidIds.fileName(file), "bad file name", file)
        requireField(size in 1..MAX_PACKAGE_BYTES, "size out of range", size)
        requireField(ValidIds.sha256(sha256), "sha256 must be 64 lowercase hex characters", sha256)
        requireField(minVersionCode in 0..versionCode, "minVersionCode must be between 0 and versionCode", minVersionCode)
        requireField(notes.toByteArray(Charsets.UTF_8).size <= MAX_NOTES_BYTES, "notes too long", notes.length)
        requireField(ValidIds.timestamp(publishedAt), "publishedAt is not RFC 3339", publishedAt)
    }

    /**
     * Validates the shape and checks the signature against [keys]. With an empty
     * key list only the shape is checked — the Go SDK does the same, and it is
     * why the market pins keys instead of trusting `/v1/info` every time.
     */
    fun verify(keys: List<ByteArray>) {
        validate()
        if (keys.isEmpty()) return
        val sig = try {
            java.util.Base64.getDecoder().decode(signature)
        } catch (e: IllegalArgumentException) {
            throw RelhubException(ErrorCodes.INVALID_ARGUMENT, "malformed signature")
        }
        val payload = signingPayload()
        for (k in keys) {
            if (Ed25519.verify(k, payload, sig)) return
        }
        throw RelhubException(ErrorCodes.INVALID_ARGUMENT, "signature is not from a trusted release key")
    }

    /** Whether a client at [currentCode] has to install this. */
    fun mandatory(currentCode: Long): Boolean = minVersionCode > currentCode

    /** Version-pinned download path, relative to the API root. */
    fun downloadPath(): String = "v1/apps/$app/$platform/releases/$versionCode/download"

    /**
     * An unsigned manifest for one history entry, used to download an older
     * build the user picked. Same as the Go SDK's `DownloadRelease`: the size and
     * checksum still come from the server, so this path is only safe for files
     * the user deliberately asks for, never for automatic updates.
     */
    companion object {
        const val SIGNATURE_PREFIX = "relhub-release-v1"
        const val MAX_PACKAGE_BYTES: Long = 16L shl 30
        const val MAX_NOTES_BYTES = 8192
        const val DEFAULT_CHANNEL = "stable"

        fun parse(o: JSONObject): Manifest = Manifest(
            app = o.getString("app"),
            platform = o.getString("platform"),
            channel = o.optString("channel"),
            versionCode = o.getLong("versionCode"),
            versionName = o.getString("versionName"),
            file = o.optString("file"),
            size = o.getLong("size"),
            sha256 = o.getString("sha256"),
            minVersionCode = o.optLong("minVersionCode", 0),
            notes = o.optString("notes"),
            publishedAt = o.optString("publishedAt"),
            keyId = o.optString("keyId"),
            signature = o.optString("signature"),
        )

        /** See the class comment: unsigned, for a user-picked history download only. */
        internal fun forRelease(r: Release, channel: String = DEFAULT_CHANNEL): Manifest = Manifest(
            app = r.app,
            platform = r.platform,
            channel = channel,
            versionCode = r.versionCode,
            versionName = r.versionName,
            file = r.file,
            size = r.size,
            sha256 = r.sha256,
            minVersionCode = 0,
            notes = r.notes,
            publishedAt = r.publishedAt,
            keyId = "",
            signature = "",
        )

        private fun requireField(ok: Boolean, message: String, value: Any) {
            if (!ok) throw RelhubException(ErrorCodes.INVALID_ARGUMENT, "$message ($value)")
        }
    }
}

/** Identifier rules, copied from `relproto` so both sides reject the same input. */
object ValidIds {
    private val app = Regex("^[a-z][a-z0-9-]{1,31}$")
    private val platform = Regex("^[a-z0-9][a-z0-9_-]{0,23}$")
    private val channel = Regex("^[a-z][a-z0-9-]{0,15}$")
    private val fileName = Regex("^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$")
    private val sha256 = Regex("^[0-9a-f]{64}$")
    private val timestamp = Regex("^\\d{4}-\\d{2}-\\d{2}T\\d{2}:\\d{2}:\\d{2}(\\.\\d+)?(Z|[+-]\\d{2}:\\d{2})$")

    fun app(s: String) = app.matches(s)
    fun platform(s: String) = platform.matches(s)
    fun channel(s: String) = channel.matches(s)
    fun sha256(s: String) = sha256.matches(s)
    fun timestamp(s: String) = s.length <= 64 && timestamp.matches(s)

    fun fileName(s: String) = fileName.matches(s) && !s.contains("..")

    fun versionName(s: String): Boolean {
        if (s.isEmpty() || s.toByteArray(Charsets.UTF_8).size > 64) return false
        return s.none { it.isISOControl() }
    }

    /**
     * major*10000 + minor*100 + patch (1.6.1 -> 10601), the server's convention
     * when a release is published without an explicit versionCode.
     */
    fun versionCodeFromName(name: String): Long? {
        val m = Regex("^(\\d{1,3})\\.(\\d{1,2})\\.(\\d{1,2})$").find(name) ?: return null
        val (major, minor, patch) = m.destructured
        val code = major.toLong() * 10000 + minor.toLong() * 100 + patch.toLong()
        return if (code >= 1) code else null
    }
}
