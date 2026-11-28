package dev.relhub.market.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.unit.dp
import dev.relhub.market.core.OfferState
import java.time.Instant
import java.util.Locale
import java.time.ZoneId
import java.time.format.DateTimeFormatter

/** "18.4 MiB", the same units the server's page uses. */
fun formatSize(bytes: Long): String = when {
    bytes >= 1L shl 30 -> String.format(Locale.US, "%.2f GiB", bytes / (1L shl 30).toDouble()).removeSuffix("0").removeSuffix(".0")
    bytes >= 1L shl 20 -> String.format(Locale.US, "%.1f MiB", bytes / (1L shl 20).toDouble()).removeSuffix(".0")
    bytes >= 1L shl 10 -> String.format(Locale.US, "%.1f KiB", bytes / (1L shl 10).toDouble()).removeSuffix(".0")
    else -> "$bytes B"
}

/** RFC 3339 from the API, shown in the device's zone. */
fun formatDate(rfc3339: String): String = runCatching {
    DateTimeFormatter.ofPattern("yyyy-MM-dd HH:mm").withZone(ZoneId.systemDefault())
        .format(Instant.parse(rfc3339))
}.getOrDefault(rfc3339)

fun stateLabel(state: OfferState): String = when (state) {
    OfferState.UNAVAILABLE -> "暂无可安装版本"
    OfferState.NOT_INSTALLED -> "未安装"
    OfferState.UP_TO_DATE -> "已是最新"
    OfferState.UPDATE -> "有更新"
    OfferState.MANDATORY -> "强制更新"
}

@Composable
fun StateChip(state: OfferState, modifier: Modifier = Modifier) {
    val colors = when (state) {
        OfferState.MANDATORY -> MaterialTheme.colorScheme.error to MaterialTheme.colorScheme.onError
        OfferState.UPDATE -> MaterialTheme.colorScheme.primary to MaterialTheme.colorScheme.onPrimary
        OfferState.UP_TO_DATE -> MaterialTheme.colorScheme.surfaceVariant to MaterialTheme.colorScheme.onSurfaceVariant
        else -> MaterialTheme.colorScheme.surfaceVariant to MaterialTheme.colorScheme.onSurfaceVariant
    }
    Box(
        modifier
            .clip(RoundedCornerShape(999.dp))
            .background(colors.first)
            .padding(horizontal = 8.dp, vertical = 2.dp),
    ) {
        Text(stateLabel(state), style = MaterialTheme.typography.labelSmall, color = colors.second)
    }
}

/** A small "ID 10601" tag. */
@Composable
fun CodeTag(text: String, modifier: Modifier = Modifier) {
    Box(
        modifier
            .clip(RoundedCornerShape(6.dp))
            .background(MaterialTheme.colorScheme.surfaceVariant)
            .padding(horizontal = 6.dp, vertical = 1.dp),
    ) {
        Text(text, style = MaterialTheme.typography.labelSmall, fontFamily = FontFamily.Monospace)
    }
}

@Composable
fun Monospace(text: String, color: Color = MaterialTheme.colorScheme.onSurfaceVariant) {
    Text(
        text,
        style = MaterialTheme.typography.bodySmall,
        fontFamily = FontFamily.Monospace,
        color = color,
        modifier = Modifier.fillMaxWidth(),
    )
}

@Composable
fun JobRow(job: JobState) {
    Column(Modifier.fillMaxWidth().padding(vertical = 6.dp)) {
        Row(verticalAlignment = Alignment.CenterVertically) {
            Text(
                when (job.phase) {
                    Phase.DOWNLOADING -> "正在下载 ${job.label}"
                    Phase.VERIFYING -> "正在校验 ${job.label}"
                    Phase.INSTALLING -> "等待系统安装确认"
                },
                style = MaterialTheme.typography.bodySmall,
                modifier = Modifier.weight(1f),
            )
            if (job.total > 0) {
                Text("${job.done * 100 / job.total}%", style = MaterialTheme.typography.labelSmall)
            }
        }
        Spacer(Modifier.height(4.dp))
        LinearProgressIndicator(
            progress = { job.fraction },
            modifier = Modifier.fillMaxWidth().height(4.dp).clip(RoundedCornerShape(2.dp)),
        )
    }
}

@Composable
fun NoteBlock(notes: String) {
    if (notes.isBlank()) return
    Text(
        notes,
        style = MaterialTheme.typography.bodySmall,
        color = MaterialTheme.colorScheme.onSurfaceVariant,
        modifier = Modifier.fillMaxWidth().padding(top = 4.dp),
    )
}

@Composable
fun KeyValueRow(label: String, value: String) {
    Row(
        Modifier.fillMaxWidth().padding(vertical = 1.dp),
        horizontalArrangement = Arrangement.spacedBy(8.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Text(label, style = MaterialTheme.typography.labelSmall, color = MaterialTheme.colorScheme.onSurfaceVariant, modifier = Modifier.width(78.dp))
        Text(value, style = MaterialTheme.typography.bodySmall, modifier = Modifier.weight(1f))
    }
}

@Composable
fun SectionTitle(text: String, trailing: @Composable (() -> Unit)? = null) {
    Row(Modifier.fillMaxWidth().padding(top = 12.dp, bottom = 4.dp), verticalAlignment = Alignment.CenterVertically) {
        Text(text, style = MaterialTheme.typography.titleSmall, modifier = Modifier.weight(1f))
        trailing?.invoke()
    }
}

@Composable
fun EmptyHint(text: String) {
    Text(
        text,
        style = MaterialTheme.typography.bodySmall,
        color = MaterialTheme.colorScheme.onSurfaceVariant,
        modifier = Modifier.fillMaxWidth().padding(vertical = 12.dp),
    )
}

@Composable
fun LetterAvatar(title: String, size: Int = 40) {
    val letter = title.trim().take(1).ifEmpty { "?" }.uppercase()
    Box(
        Modifier
            .size(size.dp)
            .clip(RoundedCornerShape(10.dp))
            .background(MaterialTheme.colorScheme.primary.copy(alpha = 0.15f)),
        contentAlignment = Alignment.Center,
    ) {
        Text(letter, style = MaterialTheme.typography.titleMedium, color = MaterialTheme.colorScheme.primary)
    }
}
