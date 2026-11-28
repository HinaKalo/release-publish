package dev.relhub.market.data

import android.content.Context
import dev.relhub.market.BuildConfig
import dev.relhub.market.core.AppInfo
import dev.relhub.market.core.AppOffer
import dev.relhub.market.core.ChannelInfo
import dev.relhub.market.core.CheckResult
import dev.relhub.market.core.Decisions
import dev.relhub.market.core.ErrorCodes
import dev.relhub.market.core.HttpTransport
import dev.relhub.market.core.Manifest
import dev.relhub.market.core.OfferState
import dev.relhub.market.core.Release
import dev.relhub.market.core.ReleaseList
import dev.relhub.market.core.RelhubClient
import dev.relhub.market.core.RelhubException
import dev.relhub.market.core.SelfUpdate
import dev.relhub.market.core.ServerInfo
import dev.relhub.market.install.ApkInstaller
import dev.relhub.market.install.ApkVerifier
import dev.relhub.market.install.ExpectedApk
import java.io.File
import java.util.Base64

/** One app's page: what is offered now and what came before. */
data class AppDetail(
    val app: AppInfo,
    val channel: String,
    val manifest: Manifest?,
    val releases: List<Release>,
    val installedVersionCode: Long?,
    val state: OfferState,
)

/**
 * Everything the market does, in one place: talk to the server, keep the pinned
 * keys honest, stage packages, and hand them to the installer.
 *
 * Reads are open, so there is no token anywhere in this class. Every manifest is
 * verified before it is used, and every package is checked against the signed
 * manifest (size + SHA-256) before it is staged for installation.
 */
class MarketRepository(
    context: Context,
    private val settings: Settings = Settings(context),
) {
    private val app = context.applicationContext
    private val installer = ApkInstaller(app)
    private val packagesDir = File(app.filesDir, "packages")

    // --- server ---

    fun client(): RelhubClient = RelhubClient(
        settings.serverUrl,
        HttpTransport(),
        settings.pinnedKeys.map(::decodeKey),
    )

    private fun decodeKey(base64: String): ByteArray = try {
        Base64.getDecoder().decode(base64)
    } catch (e: IllegalArgumentException) {
        throw RelhubException("invalid_argument", "the pinned key is not base64")
    }

    /**
     * Trust-on-first-use: a build without pinned keys learns the server's keys
     * once and keeps them. Returns the keys in use afterwards.
     */
    fun ensureTrustedKeys(): List<String> {
        val pinned = settings.pinnedKeys
        if (pinned.isNotEmpty()) return pinned
        val info = RelhubClient(settings.serverUrl, HttpTransport(), emptyList()).info()
        val keys = info.keys.map { it.publicKey }
        if (keys.isEmpty()) throw RelhubException("protocol", "the server published no signing key")
        settings.pinOnFirstUse(keys)
        return keys
    }

    fun serverInfo(): ServerInfo = client().let { c ->
        c.info()
    }

    fun apps(): List<AppInfo> = client().apps()

    fun offers(platform: String = BuildConfig.ANDROID_PLATFORM, channel: String = settings.channel): List<AppOffer> =
        apps().map { offerOf(it, platform, channel) }

    fun offerOf(app: AppInfo, platform: String, channel: String): AppOffer =
        Decisions.offer(app, platform, channel, installedVersionCode(app.id))

    fun detail(appId: String, channel: String = settings.channel, platform: String = BuildConfig.ANDROID_PLATFORM): AppDetail {
        val client = client()
        val appInfo = client.app(appId)
        val manifest = runCatching { client.latest(appId, platform, channel) }
            .getOrElse { e ->
                // No release on that channel is a normal state, not an error.
                if (e is RelhubException && e.code == ErrorCodes.NOT_FOUND) null else throw e
            }
        val history = runCatching { client.releases(appId, platform, limit = 50, includeYanked = true) }
            .getOrElse { e ->
                if (e is RelhubException && e.code == ErrorCodes.NOT_FOUND) ReleaseList(emptyList(), 0) else throw e
            }
        val installed = installedVersionCode(appId)
        val offered = manifest?.let {
            ChannelInfo(it.versionCode, it.versionName, it.size, it.sha256, it.minVersionCode, it.publishedAt, it.notes)
        }
        return AppDetail(
            app = appInfo,
            channel = channel,
            manifest = manifest,
            releases = history.releases,
            installedVersionCode = installed,
            state = Decisions.state(offered, installed),
        )
    }

    /** The verified manifest a channel offers; used right before a download. */
    fun manifestFor(appId: String, channel: String, platform: String = BuildConfig.ANDROID_PLATFORM): Manifest =
        client().latest(appId, platform, channel)

    fun check(appId: String, channel: String, platform: String = BuildConfig.ANDROID_PLATFORM): CheckResult =
        client().check(appId, platform, installedVersionCode(appId) ?: 0, channel)

    /**
     * The market's own update. The server decides nothing here: the manifest is
     * verified, and only a newer versionCode signed by a pinned key is offered.
     */
    fun selfUpdate(channel: String = settings.channel): SelfUpdate {
        val client = client()
        val result = client.check(settings.selfAppId, BuildConfig.ANDROID_PLATFORM, BuildConfig.VERSION_CODE.toLong(), channel)
        val manifest = result.manifest ?: return SelfUpdate.NONE
        return Decisions.selfUpdate(manifest, BuildConfig.VERSION_CODE.toLong())
    }

    // --- downloads and installs ---

    /** Downloads a signed manifest's package and checks it is the APK it claims to be. */
    fun stage(
        appId: String,
        manifest: Manifest,
        onProgress: ((Long, Long) -> Unit)? = null,
    ): File {
        val dest = Decisions.packageFile(packagesDir, appId, manifest.versionCode)
        client().download(manifest, dest, onProgress)
        return verifyStaged(appId, dest, manifest)
    }

    /** Downloads one history entry the user picked (unsigned record, deliberate choice). */
    fun stageHistory(
        appId: String,
        release: Release,
        channel: String,
        onProgress: ((Long, Long) -> Unit)? = null,
    ): File {
        val dest = Decisions.packageFile(packagesDir, appId, release.versionCode)
        client().downloadRelease(release, dest, onProgress)
        return verifyStaged(appId, dest, Manifest.forRelease(release, channel))
    }

    /** Stages the market's own next build; the package and key must be ours. */
    fun stageSelf(manifest: Manifest, onProgress: ((Long, Long) -> Unit)? = null): File {
        val dest = Decisions.packageFile(packagesDir, settings.selfAppId, manifest.versionCode)
        client().download(manifest, dest, onProgress)
        return verifyStaged(settings.selfAppId, dest, manifest, selfInstall = true)
    }

    private fun verifyStaged(appId: String, apk: File, manifest: Manifest, selfInstall: Boolean = false): File {
        val expected = expectedFor(appId, manifest, selfInstall)
        val packageName = ApkVerifier.verify(app, apk, expected)
        settings.rememberPackage(appId, packageName)
        return apk
    }

    private fun expectedFor(appId: String, manifest: Manifest, selfInstall: Boolean): ExpectedApk {
        val installedCert = ApkVerifier.installed(app.packageManager, app.packageName)?.certificateSha256
        return if (selfInstall) {
            ExpectedApk(
                appId = appId,
                versionCode = manifest.versionCode,
                versionName = manifest.versionName,
                knownPackage = app.packageName,
                requiredPackage = app.packageName,
                requiredCertificate = installedCert,
            )
        } else {
            ExpectedApk(
                appId = appId,
                versionCode = manifest.versionCode,
                versionName = manifest.versionName,
                knownPackage = settings.packageFor(appId),
            )
        }
    }

    fun canInstall(): Boolean = installer.canInstall()

    fun installerSettingsIntent() = installer.settingsIntent()

    /** Opens the system install dialog for a staged package. */
    fun installRequest(apk: File, manifest: Manifest, selfInstall: Boolean = false): ApkInstaller.Request {
        val expected = expectedFor(manifest.app, manifest, selfInstall)
        val packageName = ApkVerifier.verify(app, apk, expected)
        settings.rememberPackage(manifest.app, packageName)
        return installer.install(apk, packageName)
    }

    fun abandonInstall(sessionId: Int) = installer.abandon(sessionId)

    fun openWithInstaller(apk: File) = installer.openWithInstaller(apk)

    // --- local state ---

    fun installedVersionCode(appId: String): Long? {
        if (appId == settings.selfAppId) return BuildConfig.VERSION_CODE.toLong()
        val packageName = settings.packageFor(appId) ?: return null
        return ApkVerifier.installed(app.packageManager, packageName)?.versionCode
    }

    fun installedPackageName(appId: String): String? =
        if (appId == settings.selfAppId) app.packageName else settings.packageFor(appId)

    fun cacheBytes(): Long = packagesDir.walkTopDown().filter(File::isFile).sumOf(File::length)

    fun clearCache() {
        packagesDir.walkTopDown().filter(File::isFile).forEach { it.delete() }
    }

    val settingsAccess: Settings get() = settings
}
