package dev.relhub.market.ui

import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Refresh
import androidx.compose.material.icons.filled.Settings
import androidx.compose.material3.Button
import androidx.compose.material3.Card
import androidx.compose.material3.CardDefaults
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.FilterChip
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Text
import androidx.compose.material3.TopAppBar
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp
import dev.relhub.market.core.AppOffer
import dev.relhub.market.core.OfferState

/** The app list: what the server hosts and what of it is installable here. */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun HomeScreen(
    state: MarketUiState,
    onRefresh: () -> Unit,
    onSettings: () -> Unit,
    onOpenApp: (String) -> Unit,
    onInstall: (String) -> Unit,
    onInstallSelf: () -> Unit,
    onChannel: (String) -> Unit,
) {
    Scaffold(
        topBar = {
            TopAppBar(
                title = {
                    Column {
                        Text("应用市场")
                        Text(
                            state.serverName.ifEmpty { state.serverUrl },
                            style = MaterialTheme.typography.labelSmall,
                            color = MaterialTheme.colorScheme.onSurfaceVariant,
                        )
                    }
                },
                actions = {
                    IconButton(onClick = onRefresh, enabled = !state.loading) { Icon(Icons.Default.Refresh, "刷新") }
                    IconButton(onClick = onSettings) { Icon(Icons.Default.Settings, "设置") }
                },
            )
        },
    ) { padding ->
        Column(Modifier.fillMaxSize().padding(padding)) {
            if (state.selfUpdate.available) {
                SelfUpdateCard(state, onInstallSelf)
            }
            ChannelRow(state.channel, state.offers, onChannel)
            state.job?.let { JobRow(it) }
            state.error?.let {
                Text("⚠ $it", color = MaterialTheme.colorScheme.error, style = MaterialTheme.typography.bodySmall, modifier = Modifier.padding(horizontal = 16.dp))
            }
            when {
                state.loading && state.offers.isEmpty() -> Row(
                    Modifier.fillMaxWidth().padding(24.dp),
                    horizontalArrangement = Arrangement.Center,
                ) { CircularProgressIndicator() }
                state.offers.isEmpty() -> EmptyHint("服务器上没有已注册的应用")
                else -> LazyColumn(Modifier.fillMaxSize()) {
                    items(state.offers, key = { it.app.id }) { offer ->
                        AppRow(offer, job = state.job, onOpen = { onOpenApp(offer.app.id) }, onInstall = { onInstall(offer.app.id) })
                    }
                }
            }
        }
    }
}

@Composable
private fun SelfUpdateCard(state: MarketUiState, onInstallSelf: () -> Unit) {
    val manifest = state.selfUpdate.manifest ?: return
    Card(
        Modifier.fillMaxWidth().padding(horizontal = 12.dp, vertical = 6.dp),
        colors = CardDefaults.cardColors(containerColor = MaterialTheme.colorScheme.primaryContainer),
    ) {
        Row(Modifier.padding(12.dp), verticalAlignment = Alignment.CenterVertically) {
            Column(Modifier.weight(1f)) {
                Text("应用市场 ${manifest.versionName}", style = MaterialTheme.typography.titleSmall)
                Text(
                    if (state.selfUpdate.mandatory) "这是强制更新，装完才能继续使用" else "有新版本可以安装",
                    style = MaterialTheme.typography.bodySmall,
                )
            }
            Button(onClick = onInstallSelf, enabled = state.job == null) { Text("更新") }
        }
    }
}

@Composable
private fun ChannelRow(channel: String, offers: List<AppOffer>, onChannel: (String) -> Unit) {
    val available = (offers.flatMap { o -> o.app.platforms.flatMap { it.channels.keys } } + channel).distinct().sorted()
    Row(
        Modifier.fillMaxWidth().padding(horizontal = 12.dp, vertical = 4.dp),
        horizontalArrangement = Arrangement.spacedBy(8.dp),
    ) {
        available.forEach { name ->
            FilterChip(selected = name == channel, onClick = { onChannel(name) }, label = { Text(name) })
        }
    }
}

@Composable
private fun AppRow(offer: AppOffer, job: JobState?, onOpen: () -> Unit, onInstall: () -> Unit) {
    val android = offer.app.platform(dev.relhub.market.BuildConfig.ANDROID_PLATFORM) != null
    Card(
        Modifier.fillMaxWidth().padding(horizontal = 12.dp, vertical = 4.dp).clickable(onClick = onOpen),
    ) {
        Row(Modifier.padding(12.dp), verticalAlignment = Alignment.CenterVertically) {
            LetterAvatar(offer.name)
            Spacer(Modifier.height(0.dp))
            Column(Modifier.weight(1f).padding(start = 12.dp)) {
                Row(verticalAlignment = Alignment.CenterVertically) {
                    Text(offer.name, style = MaterialTheme.typography.titleMedium)
                    Spacer(Modifier.padding(horizontal = 3.dp))
                    if (android) StateChip(offer.state)
                }
                Text(
                    offer.app.description.ifBlank { offer.app.id },
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                    maxLines = 2,
                )
                offer.release?.let { rel ->
                    Text(
                        "${rel.versionName} · ${formatSize(rel.size)} · ${formatDate(rel.publishedAt)}",
                        style = MaterialTheme.typography.labelSmall,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                    )
                }
                if (!android) {
                    Text(
                        "仅 PC：${offer.app.platforms.joinToString { it.platform }}",
                        style = MaterialTheme.typography.labelSmall,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                    )
                }
            }
            Button(
                onClick = onInstall,
                enabled = android && offer.state != OfferState.UNAVAILABLE && job?.appId != offer.app.id,
            ) {
                Text(
                    when (offer.state) {
                        OfferState.NOT_INSTALLED -> "安装"
                        OfferState.UPDATE -> "更新"
                        OfferState.MANDATORY -> "必须更新"
                        OfferState.UP_TO_DATE -> "重装"
                        OfferState.UNAVAILABLE -> "—"
                    },
                )
            }
        }
    }
}
