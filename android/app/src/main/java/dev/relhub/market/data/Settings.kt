package dev.relhub.market.data

import android.content.Context
import dev.relhub.market.BuildConfig

/**
 * Everything the user can change, kept in plain SharedPreferences: no server
 * session exists, so settings are just "where is the server", "which channel do
 * I follow", "which keys do I trust" and "which package is this app id".
 */
class Settings(context: Context) {

    private val prefs = context.getSharedPreferences("relhub-market", Context.MODE_PRIVATE)

    var serverUrl: String
        get() = prefs.getString(KEY_SERVER, null)?.takeIf { it.isNotBlank() } ?: BuildConfig.SERVER_URL
        set(value) = prefs.edit().putString(KEY_SERVER, value.trim().trimEnd('/')).apply()

    var channel: String
        get() = prefs.getString(KEY_CHANNEL, null)?.takeIf { it.isNotBlank() } ?: DEFAULT_CHANNEL
        set(value) = prefs.edit().putString(KEY_CHANNEL, value).apply()

    /** The app id this market publishes itself under, so it can update itself. */
    var selfAppId: String
        get() = prefs.getString(KEY_SELF_APP, null)?.takeIf { it.isNotBlank() } ?: BuildConfig.MARKET_APP_ID
        set(value) = prefs.edit().putString(KEY_SELF_APP, value.trim()).apply()

    /**
     * Trusted Ed25519 keys, base64. Seeded from the build (`-PrelhubPublicKeys`)
     * and extended once by trust-on-first-use when the build carries none — the
     * UI shows which case it is.
     */
    var pinnedKeys: List<String>
        get() {
            val stored = prefs.getStringSet(KEY_PINNED, null)
            if (stored != null) return stored.sorted()
            return BuildConfig.PUBLIC_KEYS.split(',').map(String::trim).filter(String::isNotEmpty)
        }
        set(value) = prefs.edit().putStringSet(KEY_PINNED, value.toSet()).apply()

    val keysFromBuild: List<String>
        get() = BuildConfig.PUBLIC_KEYS.split(',').map(String::trim).filter(String::isNotEmpty)

    /** True when the keys came from the first `/v1/info` answer instead of the build. */
    val trustedOnFirstUse: Boolean
        get() = prefs.getBoolean(KEY_TOFU, false)

    fun pinOnFirstUse(keys: List<String>) {
        pinnedKeys = keys
        prefs.edit().putBoolean(KEY_TOFU, true).apply()
    }

    /** Package name each app id turned out to have, so it cannot change silently. */
    fun packageFor(appId: String): String? = prefs.getString("pkg:$appId", null)

    fun rememberPackage(appId: String, packageName: String) {
        prefs.edit().putString("pkg:$appId", packageName).apply()
    }

    fun forgetPackage(appId: String) {
        prefs.edit().remove("pkg:$appId").apply()
    }

    var lastCheckAt: Long
        get() = prefs.getLong(KEY_LAST_CHECK, 0)
        set(value) = prefs.edit().putLong(KEY_LAST_CHECK, value).apply()

    companion object {
        const val DEFAULT_CHANNEL = "stable"
        private const val KEY_SERVER = "serverUrl"
        private const val KEY_CHANNEL = "channel"
        private const val KEY_SELF_APP = "selfAppId"
        private const val KEY_PINNED = "pinnedKeys"
        private const val KEY_TOFU = "trustedOnFirstUse"
        private const val KEY_LAST_CHECK = "lastCheckAt"
    }
}
