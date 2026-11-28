package dev.relhub.market.ui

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
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.material3.Button
import androidx.compose.material3.Card
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TopAppBar
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp
import dev.relhub.market.core.OfferState
import dev.relhub.market.core.Release
import dev.relhub.market.data.AppDetail

/** One app: what the channel offers now, and everything that came before. */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun DetailScreen(
    detail: AppDetail,
    job: JobState?,
    onBack: () -> Unit,
    onInstall: () -> Unit,
    onInstallRelease: (Release) -> Unit,
) {
    Scaffold(
        topBar = {
            TopAppBar(
                title = { Text(detail.app.name.ifBlank { detail.app.id }) },
                navigationIcon = {
                    IconButton(onClick = onBack) { Icon(Icons.AutoMirrored.Filled.ArrowBack, "返回") }
                },
            )
        },
    ) { padding ->
        LazyColumn(Modifier.fillMaxSize().padding(padding)) {
            item {
                Column(Modifier.fillMaxWidth().padding(16.dp)) {
                    Row(verticalAlignment = Alignment.CenterVertically) {
                        LetterAvatar(detail.app.name.ifBlank { detail.app.id }, size = 52)
                        Column(Modifier.weight(1f).padding(start = 12.dp)) {
                            Text(detail.app.name.ifBlank { detail.app.id }, style = MaterialTheme.typography.titleLarge)
                            Text(
                                "${detail.app.id} · 渠道 ${detail.channel}",
                                style = MaterialTheme.typography.labelSmall,
                                color = MaterialTheme.colorScheme.onSurfaceVariant,
                            )
                        }
                        StateChip(detail.state)
                    }
                    if (detail.app.description.isNotBlank()) {
                        Spacer(Modifier.height(8.dp))
                        Text(detail.app.description, style = MaterialTheme.typography.bodyMedium)
                    }
                    Spacer(Modifier.height(12.dp))
                    detail.manifest?.let { m ->
                        Card(Modifier.fillMaxWidth()) {
                            Column(Modifier.padding(12.dp)) {
                                Row(verticalAlignment = Alignment.CenterVertically) {
                                    Text(m.versionName, style = MaterialTheme.typography.titleMedium)
                                    Spacer(Modifier.padding(horizontal = 4.dp))
                                    CodeTag("code ${m.versionCode}")
                                }
                                KeyValueRow("大小", formatSize(m.size))
                                KeyValueRow("发布", formatDate(m.publishedAt))
                                KeyValueRow("已安装", detail.installedVersionCode?.toString() ?: "未安装")
                                if (m.minVersionCode > 0) {
                                    KeyValueRow("最低要求", "code ${m.minVersionCode}")
                                }
                                NoteBlock(m.notes)
                                Spacer(Modifier.height(6.dp))
                                Monospace("sha256 ${m.sha256}")
                                Spacer(Modifier.height(10.dp))
                                Button(
                                    onClick = onInstall,
                                    enabled = job?.appId != detail.app.id,
                                    modifier = Modifier.fillMaxWidth(),
                                ) {
                                    Text(
                                        when (detail.state) {
                                            OfferState.NOT_INSTALLED -> "安装 ${m.versionName}"
                                            OfferState.UPDATE -> "更新到 ${m.versionName}"
                                            OfferState.MANDATORY -> "必须更新到 ${m.versionName}"
                                            else -> "重新安装 ${m.versionName}"
                                        },
                                    )
                                }
                            }
                        }
                    } ?: EmptyHint("渠道 ${detail.channel} 上还没有发布版本")
                    job?.let { JobRow(it) }
                    SectionTitle("版本历史（含已撤回）")
                }
            }
            if (detail.releases.isEmpty()) {
                item { EmptyHint("没有历史版本") }
            }
            items(detail.releases, key = { "${it.versionCode}-${it.yanked}" }) { release ->
                ReleaseRow(release, installing = job?.appId == detail.app.id, onInstall = { onInstallRelease(release) })
                HorizontalDivider()
            }
        }
    }
}

@Composable
private fun ReleaseRow(release: Release, installing: Boolean, onInstall: () -> Unit) {
    Row(Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 10.dp), verticalAlignment = Alignment.CenterVertically) {
        Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                Text(release.versionName, style = MaterialTheme.typography.bodyLarge)
                Spacer(Modifier.padding(horizontal = 4.dp))
                CodeTag("code ${release.versionCode}")
                if (release.yanked) {
                    Spacer(Modifier.padding(horizontal = 4.dp))
                    Text("已撤回", style = MaterialTheme.typography.labelSmall, color = MaterialTheme.colorScheme.error)
                }
            }
            Text(
                "${formatSize(release.size)} · ${formatDate(release.publishedAt)}" +
                    if (release.yankReason.isNotBlank()) " · ${release.yankReason}" else "",
                style = MaterialTheme.typography.labelSmall,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
            )
            if (release.notes.isNotBlank()) {
                Text(release.notes, style = MaterialTheme.typography.bodySmall, maxLines = 3, color = MaterialTheme.colorScheme.onSurfaceVariant)
            }
        }
        TextButton(onClick = onInstall, enabled = !installing) { Text("安装") }
    }
}
