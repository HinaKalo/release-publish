package dev.relhub.market.ui

import android.content.pm.PackageInstaller
import androidx.activity.compose.BackHandler
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.IntentSenderRequest
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.lifecycle.viewmodel.compose.viewModel
import dev.relhub.market.install.ApkInstaller

private enum class Route { HOME, DETAIL, SETTINGS }

/**
 * The market itself: list, detail and settings, plus the two things that have to
 * interrupt the user — the system install dialog, and a forced self-update.
 */
@Composable
fun MarketScreen(vm: MarketViewModel = viewModel()) {
    val state by vm.state.collectAsStateWithLifecycle()
    var route by remember { mutableStateOf(Route.HOME) }
    val context = LocalContext.current

    val installLauncher = rememberLauncherForActivityResult(ActivityResultContracts.StartIntentSenderForResult()) { result ->
        val data = result.data
        val status = data?.getIntExtra(ApkInstaller.EXTRA_STATUS, -1) ?: -1
        val message = data?.getStringExtra(ApkInstaller.EXTRA_MESSAGE)
        when {
            status >= 0 -> vm.onInstallResult(status, message)
            result.resultCode == android.app.Activity.RESULT_OK -> vm.onInstallResult(PackageInstaller.STATUS_SUCCESS, null)
            else -> vm.onInstallResult(PackageInstaller.STATUS_FAILURE, "已取消")
        }
    }

    // The view model asks; the activity is the only place allowed to launch.
    LaunchedEffect(state.installPrompt) {
        val prompt = state.installPrompt ?: return@LaunchedEffect
        installLauncher.launch(IntentSenderRequest.Builder(prompt.intentSender).build())
        vm.consumeInstallPrompt()
    }

    BackHandler(enabled = route != Route.HOME) {
        if (route == Route.DETAIL) vm.closeDetail()
        route = Route.HOME
    }

    when (route) {
        Route.HOME -> HomeScreen(
            state = state,
            onRefresh = vm::refresh,
            onSettings = { route = Route.SETTINGS },
            onOpenApp = { id ->
                vm.open(id)
                route = Route.DETAIL
            },
            onInstall = vm::install,
            onInstallSelf = vm::installSelf,
            onChannel = vm::setChannel,
        )

        Route.DETAIL -> {
            val detail = state.detail
            if (detail == null) {
                // Still loading, or the app vanished between screens: go back.
                LaunchedEffect(Unit) { if (!state.detailLoading) route = Route.HOME }
                HomeScreen(
                    state = state,
                    onRefresh = vm::refresh,
                    onSettings = { route = Route.SETTINGS },
                    onOpenApp = vm::open,
                    onInstall = vm::install,
                    onInstallSelf = vm::installSelf,
                    onChannel = vm::setChannel,
                )
            } else {
                DetailScreen(
                    detail = detail,
                    job = state.job,
                    onBack = {
                        vm.closeDetail()
                        route = Route.HOME
                    },
                    onInstall = { vm.install(detail.app.id) },
                    onInstallRelease = { release -> vm.installRelease(detail.app.id, release) },
                )
            }
        }

        Route.SETTINGS -> SettingsScreen(
            state = state,
            onBack = { route = Route.HOME },
            onSaveServer = vm::saveServer,
            onForgetKeys = vm::forgetPinnedKeys,
            onClearCache = vm::clearCache,
            onCheckSelf = { vm.checkSelfUpdate(quiet = false) },
            onChannel = vm::setChannel,
        )
    }

    // A forced self-update blocks the market: it cannot install anything safely
    // with a version the server no longer supports.
    if (state.selfUpdate.mandatory) {
        val manifest = state.selfUpdate.manifest
        AlertDialog(
            onDismissRequest = { },
            title = { Text("应用市场需要更新") },
            text = {
                Column {
                    Text("服务器要求 ${manifest?.versionName ?: "新版本"} 才能继续使用。")
                    manifest?.notes?.takeIf { it.isNotBlank() }?.let {
                        Text(it, style = MaterialTheme.typography.bodySmall, modifier = Modifier.padding(top = 8.dp))
                    }
                    state.job?.let { JobRow(it) }
                }
            },
            confirmButton = {
                TextButton(onClick = vm::installSelf, enabled = state.job == null) { Text("立即更新") }
            },
        )
    }

    if (state.needsInstallPermission) {
        AlertDialog(
            onDismissRequest = vm::dismissPermissionDialog,
            title = { Text("需要安装权限") },
            text = { Text("系统设置里允许「Relhub Market」安装未知来源的应用，之后才能安装下载好的 APK。") },
            confirmButton = {
                TextButton(onClick = {
                    vm.dismissPermissionDialog()
                    context.startActivity(vm.installerSettingsIntent())
                }) { Text("去设置") }
            },
            dismissButton = { TextButton(onClick = vm::dismissPermissionDialog) { Text("稍后") } },
        )
    }

    state.message?.let { text ->
        AlertDialog(
            onDismissRequest = vm::consumeMessage,
            title = { Text("提示") },
            text = { Text(text, modifier = Modifier.fillMaxWidth()) },
            confirmButton = { TextButton(onClick = vm::consumeMessage) { Text("好") } },
        )
    }
    state.error?.let { text ->
        AlertDialog(
            onDismissRequest = vm::consumeMessage,
            title = { Text("出错了") },
            text = { Text(text, modifier = Modifier.fillMaxWidth()) },
            confirmButton = { TextButton(onClick = vm::consumeMessage) { Text("好") } },
        )
    }
}
