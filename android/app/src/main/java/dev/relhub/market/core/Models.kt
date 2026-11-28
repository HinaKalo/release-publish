package dev.relhub.market.core

import org.json.JSONArray
import org.json.JSONObject

/** `GET /v1/info`: the server's identity and its trusted signing keys. */
data class ServerInfo(
    val name: String,
    val apiVersion: Int,
    val keys: List<KeyInfo>,
    val time: String,
) {
    val activeKey: KeyInfo? get() = keys.firstOrNull { it.active } ?: keys.firstOrNull()

    companion object {
        fun parse(o: JSONObject): ServerInfo = ServerInfo(
            name = o.getString("name"),
            apiVersion = o.getInt("apiVersion"),
            keys = o.optJSONArray("keys").objects().map(KeyInfo::parse),
            time = o.optString("time"),
        )
    }
}

/** One trusted release-signing public key. */
data class KeyInfo(val keyId: String, val publicKey: String, val active: Boolean) {

    /** The decoded 32-byte Ed25519 key; throws when the server sent garbage. */
    fun bytes(): ByteArray {
        val raw = try {
            java.util.Base64.getDecoder().decode(publicKey.trim())
        } catch (e: IllegalArgumentException) {
            throw RelhubException(ErrorCodes.PROTOCOL, "public key $keyId is not base64")
        }
        if (raw.size != Ed25519.PUBLIC_KEY_SIZE) {
            throw RelhubException(ErrorCodes.PROTOCOL, "public key $keyId is not Ed25519")
        }
        return raw
    }

    companion object {
        fun parse(o: JSONObject): KeyInfo = KeyInfo(
            keyId = o.getString("keyId"),
            publicKey = o.getString("publicKey"),
            active = o.optBoolean("active"),
        )
    }
}

/** What one channel currently offers on one platform, without the signature. */
data class ChannelInfo(
    val versionCode: Long,
    val versionName: String,
    val size: Long,
    val sha256: String,
    val minVersionCode: Long,
    val publishedAt: String,
    val notes: String,
) {
    companion object {
        fun parse(o: JSONObject): ChannelInfo = ChannelInfo(
            versionCode = o.getLong("versionCode"),
            versionName = o.getString("versionName"),
            size = o.getLong("size"),
            sha256 = o.getString("sha256"),
            minVersionCode = o.optLong("minVersionCode", 0),
            publishedAt = o.optString("publishedAt"),
            notes = o.optString("notes"),
        )
    }
}

/** The channels of one platform of one app. */
data class PlatformInfo(val platform: String, val channels: Map<String, ChannelInfo>) {
    companion object {
        fun parse(o: JSONObject): PlatformInfo {
            val chans = o.optJSONObject("channels")
            val map = LinkedHashMap<String, ChannelInfo>()
            if (chans != null) {
                for (name in chans.keys()) map[name] = ChannelInfo.parse(chans.getJSONObject(name))
            }
            return PlatformInfo(o.getString("platform"), map)
        }
    }
}

/** A registered application. */
data class AppInfo(
    val id: String,
    val name: String,
    val description: String,
    val createdAt: String,
    val platforms: List<PlatformInfo>,
) {
    fun platform(name: String): PlatformInfo? = platforms.firstOrNull { it.platform == name }

    /** The best version to show: the requested channel, else stable, else anything. */
    fun primaryRelease(platform: String, channel: String): ChannelInfo? {
        val p = platform(platform) ?: return null
        return p.channels[channel] ?: p.channels[Manifest.DEFAULT_CHANNEL] ?: p.channels.values.firstOrNull()
    }

    companion object {
        fun parse(o: JSONObject): AppInfo = AppInfo(
            id = o.getString("id"),
            name = o.getString("name"),
            description = o.optString("description"),
            createdAt = o.optString("createdAt"),
            platforms = o.optJSONArray("platforms").objects().map(PlatformInfo::parse),
        )
    }
}

/** One published package. Its file never changes; only the yank flag can. */
data class Release(
    val app: String,
    val platform: String,
    val versionCode: Long,
    val versionName: String,
    val file: String,
    val size: Long,
    val sha256: String,
    val notes: String,
    val publishedAt: String,
    val yanked: Boolean,
    val yankReason: String,
) {
    fun downloadPath(): String = "v1/apps/$app/$platform/releases/$versionCode/download"

    companion object {
        fun parse(o: JSONObject): Release = Release(
            app = o.getString("app"),
            platform = o.getString("platform"),
            versionCode = o.getLong("versionCode"),
            versionName = o.getString("versionName"),
            file = o.optString("file"),
            size = o.getLong("size"),
            sha256 = o.getString("sha256"),
            notes = o.optString("notes"),
            publishedAt = o.optString("publishedAt"),
            yanked = o.optBoolean("yanked"),
            yankReason = o.optString("yankReason"),
        )
    }
}

/** One page of a platform's history, newest first. */
data class ReleaseList(val releases: List<Release>, val next: Long) {
    companion object {
        fun parse(o: JSONObject): ReleaseList = ReleaseList(
            releases = o.optJSONArray("releases").objects().map(Release::parse),
            next = o.optLong("next", 0),
        )
    }
}

/**
 * The answer of a check. Only the manifest is signed, so the client recomputes
 * the verdict from it (see [verifyVerdict]) instead of trusting the booleans.
 */
data class CheckResult(
    val app: String,
    val platform: String,
    val channel: String,
    val currentVersionCode: Long,
    val updateAvailable: Boolean,
    val mandatory: Boolean,
    val manifest: Manifest?,
    val downloadPath: String,
    val downloadUrl: String,
) {
    companion object {
        fun parse(o: JSONObject): CheckResult = CheckResult(
            app = o.getString("app"),
            platform = o.getString("platform"),
            channel = o.optString("channel"),
            currentVersionCode = o.optLong("currentVersionCode", 0),
            updateAvailable = o.optBoolean("updateAvailable"),
            mandatory = o.optBoolean("mandatory"),
            manifest = o.optJSONObject("manifest")?.let(Manifest::parse),
            downloadPath = o.optString("downloadPath"),
            downloadUrl = o.optString("downloadUrl"),
        )
    }
}

/** The list envelope of `GET /v1/apps`. */
internal fun JSONArray?.objects(): List<JSONObject> {
    if (this == null) return emptyList()
    val out = ArrayList<JSONObject>(length())
    for (i in 0 until length()) {
        optJSONObject(i)?.let(out::add)
    }
    return out
}
