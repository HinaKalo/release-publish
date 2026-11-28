package dev.relhub.market.ui

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.material3.Button
import androidx.compose.material3.Card
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.FilterChip
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TopAppBar
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp
import dev.relhub.market.BuildConfig

/** Where the server is, which keys are trusted, and how much space the cache takes. */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun SettingsScreen(
    state: MarketUiState,
    onBack: () -> Unit,
    onSaveServer: (String) -> Unit,
    onForgetKeys: () -> Unit,
    onClearCache: () -> Unit,
    onCheckSelf: () -> Unit,
    onChannel: (String) -> Unit,
) {
    var url by remember(state.serverUrl) { mutableStateOf(state.serverUrl) }
    Scaffold(
        topBar = {
            TopAppBar(
                title = { Text("设置") },
                navigationIcon = { IconButton(onClick = onBack) { Icon(Icons.AutoMirrored.Filled.ArrowBack, "返回") } },
            )
        },
    ) { padding ->
        Column(
            Modifier.fillMaxSize().padding(padding).verticalScroll(rememberScrollState()).padding(16.dp),
            verticalArrangement = Arrangement.spacedBy(12.dp),
        ) {
            SectionTitle("服务器")
            OutlinedTextField(
                value = url,
                onValueChange = { url = it },
                label = { Text("服务器地址") },
                singleLine = true,
                modifier = Modifier.fillMaxWidth(),
            )
            Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                Button(onClick = { onSaveServer(url) }, enabled = url.isNotBlank()) { Text("保存并重新连接") }
                OutlinedButton(onClick = { url = state.serverUrl }) { Text("撤销") }
            }
            Text(
                "换成另一台服务器会清空已固定的公钥，下次连接会重新信任一次。",
                style = MaterialTheme.typography.labelSmall,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
            )

            SectionTitle("渠道")
            Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                listOf("stable", "beta").forEach { name ->
                    FilterChip(selected = state.channel == name, onClick = { onChannel(name) }, label = { Text(name) })
                }
            }

            SectionTitle("信任的签名公钥")
            if (state.trustedOnFirstUse) {
                Text(
                    "⚠ 这个安装包里没有内置公钥，首次连接时信任了服务器给出的密钥。想更安全，请用 -PrelhubPublicKeys=<base64> 重新构建。",
                    style = MaterialTheme.typography.labelSmall,
                    color = MaterialTheme.colorScheme.error,
                )
            }
            if (state.pinnedKeys.isEmpty()) EmptyHint("还没有公钥")
            state.pinnedKeys.forEach { Monospace(it) }
            OutlinedButton(onClick = onForgetKeys) { Text("忘记公钥（下次连接重新信任）") }

            SectionTitle("应用市场自身")
            KeyValueRow("应用 ID", state.selfAppId)
            KeyValueRow("版本", "${BuildConfig.VERSION_NAME}（code ${BuildConfig.VERSION_CODE}）")
            KeyValueRow("包名", BuildConfig.APPLICATION_ID)
            Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                OutlinedButton(onClick = onCheckSelf) { Text("检查更新") }
            }
            if (state.selfUpdate.available) {
                state.selfUpdate.manifest?.let {
                    Text("服务器上有 ${it.versionName}（code ${it.versionCode}）", style = MaterialTheme.typography.bodySmall)
                }
            } else {
                Text("已是最新", style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
            }

            SectionTitle("缓存")
            KeyValueRow("已下载", formatSize(state.cacheBytes))
            OutlinedButton(onClick = onClearCache, enabled = state.cacheBytes > 0) { Text("清理已下载的安装包") }

            SectionTitle("关于")
            Card(Modifier.fillMaxWidth()) {
                Column(Modifier.padding(12.dp), verticalArrangement = Arrangement.spacedBy(2.dp)) {
                    Text("读接口开放，写操作需要 token —— 这个应用只读，不保存任何 token。", style = MaterialTheme.typography.bodySmall)
                    Text(
                        "每个清单都用 Ed25519 验签，每个安装包都核对大小和 SHA-256，之后才交给系统安装器。",
                        style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                    )
                }
            }
            TextButton(onClick = onBack) { Text("返回") }
        }
    }
}
