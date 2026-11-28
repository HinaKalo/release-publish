package dev.relhub.market.install

import android.content.Context
import android.content.pm.PackageInfo
import android.content.pm.PackageManager
import android.os.Build
import dev.relhub.market.core.Crypto
import dev.relhub.market.core.RelhubException
import java.io.File

/** A package that is already on the device. */
data class InstalledPackage(val packageName: String, val versionCode: Long, val certificateSha256: String?)

/** What the market expects the APK it is about to install to be. */
data class ExpectedApk(
    /** The app id on the server, for messages. */
    val appId: String,
    /** From the signed manifest (or the chosen history record). */
    val versionCode: Long,
    val versionName: String,
    /** The package this app id had last time; null on a first install. */
    val knownPackage: String? = null,
    /** For the market itself: the package name and certificate must match. */
    val requiredPackage: String? = null,
    val requiredCertificate: String? = null,
)

/**
 * Checks an APK before the system installer is asked to run it.
 *
 * The server never sees a package name, so the market can only pin what it can
 * learn locally: the package an app id had last time, and — crucially — the
 * certificate of the installed app. Android's installer refuses an update signed
 * by another key anyway; this check makes the failure a readable message instead
 * of an installer error, and stops a first install from silently becoming a
 * different application.
 */
object ApkVerifier {

    fun verify(context: Context, apk: File, expected: ExpectedApk): String {
        if (!apk.isFile || apk.length() == 0L) {
            throw RelhubException("invalid_argument", "the staged package ${apk.name} is missing")
        }
        val pm = context.packageManager
        val archive = pm.getPackageArchiveInfo(apk.absolutePath, signerFlags())
            ?: throw RelhubException("invalid_argument", "the APK cannot be parsed")
        val packageName = archive.packageName
            ?: throw RelhubException("invalid_argument", "the APK has no package name")
        val versionCode = versionCodeOf(archive)
        if (versionCode != expected.versionCode) {
            throw RelhubException(
                "invalid_argument",
                "the APK is versionCode $versionCode but the release says ${expected.versionCode}",
            )
        }
        expected.knownPackage?.let {
            if (it != packageName) {
                throw RelhubException(
                    "invalid_argument",
                    "app ${expected.appId} was $it before and is $packageName now; refusing to switch package",
                )
            }
        }
        expected.requiredPackage?.let {
            if (it != packageName) {
                throw RelhubException("invalid_argument", "expected package $it, the APK is $packageName")
            }
        }
        val certificate = certificateSha256(archive)
            ?: throw RelhubException("invalid_argument", "the APK is not signed")
        expected.requiredCertificate?.let {
            if (it != certificate) {
                throw RelhubException("invalid_argument", "the APK is signed by another key than the installed app")
            }
        }
        // An app that is already installed may only ever be updated by the same signer.
        val installed = installed(pm, packageName)
        if (installed != null && installed.certificateSha256 != null && installed.certificateSha256 != certificate) {
            throw RelhubException(
                "invalid_argument",
                "$packageName is installed and signed by another key; this package cannot update it",
            )
        }
        return packageName
    }

    fun installed(pm: PackageManager, packageName: String): InstalledPackage? = try {
        val info = pm.getPackageInfo(packageName, signerFlags())
        InstalledPackage(packageName, versionCodeOf(info), certificateSha256(info))
    } catch (_: PackageManager.NameNotFoundException) {
        null
    }

    /** longVersionCode exists from API 28; older devices report only an int. */
    @Suppress("DEPRECATION")
    fun versionCodeOf(info: PackageInfo): Long =
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) info.longVersionCode else info.versionCode.toLong()

    @Suppress("DEPRECATION")
    private fun signerFlags(): Int =
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) PackageManager.GET_SIGNING_CERTIFICATES
        else PackageManager.GET_SIGNATURES

    @Suppress("DEPRECATION")
    fun certificateSha256(info: PackageInfo): String? {
        val signature = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            val signers = info.signingInfo ?: return null
            // A rotated key has history; the current signer is the one that counts.
            signers.apkContentsSigners.firstOrNull()
        } else {
            info.signatures?.firstOrNull()
        } ?: return null
        return Crypto.sha256Hex(signature.toByteArray())
    }
}
