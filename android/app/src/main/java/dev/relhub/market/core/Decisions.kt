package dev.relhub.market.core

import java.io.File

/** What a market row says about one app on one platform. */
enum class OfferState {
    /** Nothing installed and nothing offered. */
    UNAVAILABLE,

    /** The app is not installed at all. */
    NOT_INSTALLED,

    /** The installed build is what the channel offers. */
    UP_TO_DATE,

    /** A newer build exists and the user may skip it. */
    UPDATE,

    /** The channel's forced-update floor is above the installed build. */
    MANDATORY,
}

/** One app as the list shows it. */
data class AppOffer(
    val app: AppInfo,
    val platform: String,
    val channel: String,
    val release: ChannelInfo?,
    val installedVersionCode: Long?,
    val state: OfferState,
) {
    val name: String get() = app.name.ifBlank { app.id }
}

/**
 * The verdict rules, in once place so they are testable without a device:
 * the server's numbers are computed from the signed manifest, never taken from
 * the booleans in the answer.
 */
object Decisions {

    fun state(offered: ChannelInfo?, installedVersionCode: Long?): OfferState = when {
        offered == null -> OfferState.UNAVAILABLE
        installedVersionCode == null -> OfferState.NOT_INSTALLED
        offered.versionCode <= installedVersionCode -> OfferState.UP_TO_DATE
        offered.minVersionCode > installedVersionCode -> OfferState.MANDATORY
        else -> OfferState.UPDATE
    }

    fun offer(
        app: AppInfo,
        platform: String,
        channel: String,
        installedVersionCode: Long?,
    ): AppOffer {
        val release = app.primaryRelease(platform, channel)
        return AppOffer(app, platform, channel, release, installedVersionCode, state(release, installedVersionCode))
    }

    /**
     * Whether the market should offer an update of itself. A build is only
     * offered when the manifest describes the market's own package and is
     * newer; the mandatory flag then comes from the signed floor.
     */
    fun selfUpdate(manifest: Manifest, currentVersionCode: Long): SelfUpdate {
        if (manifest.app.isEmpty()) return SelfUpdate.NONE
        val available = manifest.versionCode > currentVersionCode
        return SelfUpdate(
            available = available,
            mandatory = available && manifest.mandatory(currentVersionCode),
            manifest = if (available) manifest else null,
        )
    }

    /**
     * Which file name a staged package gets. One file per app and versionCode,
     * kept under the app's own directory so a later release cannot overwrite it.
     */
    fun packageFile(packagesDir: File, appId: String, versionCode: Long): File =
        File(File(packagesDir, appId), "$appId-$versionCode.apk")
}

/** The market's opinion about its own next version. */
data class SelfUpdate(
    val available: Boolean,
    val mandatory: Boolean,
    val manifest: Manifest?,
) {
    companion object {
        val NONE = SelfUpdate(available = false, mandatory = false, manifest = null)
    }
}
