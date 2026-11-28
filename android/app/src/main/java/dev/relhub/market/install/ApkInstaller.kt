package dev.relhub.market.install

import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.content.IntentSender
import android.content.pm.PackageInstaller
import android.net.Uri
import android.os.Build
import androidx.core.content.FileProvider
import dev.relhub.market.core.RelhubException
import java.io.File

/**
 * Installing an APK that the market downloaded.
 *
 * The market is a normal sideloaded app, so it cannot install silently: it opens
 * a PackageInstaller session and hands the result back to the user, who confirms
 * the install in the system dialog. That needs `REQUEST_INSTALL_PACKAGES` and the
 * user's "allow this source" permission; [canInstall] answers whether both are in
 * place so the UI can send the user to Settings instead of failing at the end.
 */
class ApkInstaller(private val context: Context) {

    /** A committed session; [intentSender] must be launched by the activity. */
    class Request(val sessionId: Int, val intentSender: IntentSender)

    fun canInstall(): Boolean = context.packageManager.canRequestPackageInstalls()

    fun settingsIntent(): Intent = Intent(
        android.provider.Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
        Uri.parse("package:${context.packageName}"),
    ).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)

    /**
     * Stages [apk] in a session and commits it. Launching the returned
     * [Request.intentSender] shows the system confirmation dialog; its result
     * arrives through `onActivityResult`.
     */
    fun install(apk: File, packageName: String?): Request {
        if (!canInstall()) {
            throw RelhubException("forbidden", "installing from this app is not allowed yet")
        }
        val installer = context.packageManager.packageInstaller
        // MODE_FULL_INSTALL keeps the app's data; the default location is fine.
        val params = PackageInstaller.SessionParams(PackageInstaller.SessionParams.MODE_FULL_INSTALL).apply {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU && packageName != null) {
                setAppPackageName(packageName)
            }
        }
        val sessionId = installer.createSession(params)
        try {
            installer.openSession(sessionId).use { session ->
                apk.inputStream().use { input ->
                    session.openWrite("package", 0, apk.length()).use { out ->
                        input.copyTo(out, 64 * 1024)
                        session.fsync(out)
                    }
                }
                val sender = PendingIntent.getBroadcast(
                    context,
                    sessionId,
                    Intent(ACTION_INSTALL_RESULT).setPackage(context.packageName),
                    PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
                ).intentSender
                session.commit(sender)
                return Request(sessionId, sender)
            }
        } catch (e: Exception) {
            abandon(sessionId)
            throw RelhubException("internal", "cannot start the installer: ${e.message}")
        }
    }

    fun abandon(sessionId: Int) {
        runCatching { context.packageManager.packageInstaller.abandonSession(sessionId) }
    }

    /** Fallback when the session route is refused: let the system open the file. */
    fun openWithInstaller(apk: File) {
        val uri: Uri = FileProvider.getUriForFile(context, "${context.packageName}.files", apk)
        val intent = Intent(Intent.ACTION_VIEW)
            .setDataAndType(uri, "application/vnd.android.package-archive")
            .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_ACTIVITY_NEW_TASK)
        context.startActivity(intent)
    }

    companion object {
        const val ACTION_INSTALL_RESULT = "dev.relhub.market.INSTALL_RESULT"
        const val EXTRA_STATUS = PackageInstaller.EXTRA_STATUS
        const val EXTRA_MESSAGE = PackageInstaller.EXTRA_STATUS_MESSAGE
        const val STATUS_SUCCESS = PackageInstaller.STATUS_SUCCESS

        /** Reads the commit result out of the broadcast the session sends back. */
        fun resultOf(intent: Intent): Pair<Int, String?> =
            intent.getIntExtra(EXTRA_STATUS, PackageInstaller.STATUS_FAILURE) to intent.getStringExtra(EXTRA_MESSAGE)
    }
}
