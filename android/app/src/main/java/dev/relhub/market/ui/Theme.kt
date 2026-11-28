package dev.relhub.market.ui

import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.darkColorScheme
import androidx.compose.material3.lightColorScheme
import androidx.compose.runtime.Composable
import androidx.compose.ui.graphics.Color

// The server's download page uses this green as its accent; the market keeps it.
private val Accent = Color(0xFF10A37F)
private val AccentDark = Color(0xFF19C37D)

private val Light = lightColorScheme(
    primary = Accent,
    onPrimary = Color.White,
    secondary = Color(0xFF6B6B76),
    background = Color(0xFFF7F7F8),
    surface = Color.White,
    surfaceVariant = Color(0xFFF0F0F3),
)

private val Dark = darkColorScheme(
    primary = AccentDark,
    onPrimary = Color(0xFF06281F),
    secondary = Color(0xFFA1A1AA),
    background = Color(0xFF171717),
    surface = Color(0xFF212121),
    surfaceVariant = Color(0xFF2A2A2A),
)

@Composable
fun RelhubMarketTheme(content: @Composable () -> Unit) {
    MaterialTheme(colorScheme = if (isSystemInDarkTheme()) Dark else Light, content = content)
}
