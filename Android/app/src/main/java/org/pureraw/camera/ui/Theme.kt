package org.pureraw.camera.ui

import androidx.compose.animation.AnimatedVisibility
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.KeyboardArrowRight
import androidx.compose.material.icons.filled.Add
import androidx.compose.material.icons.filled.KeyboardArrowDown
import androidx.compose.material.icons.filled.KeyboardArrowUp
import androidx.compose.material3.*
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp

internal object CameraStyle {
    // Exact iOS V0.9.2 palette
    val Accent = Color(0xFFE0B870)         // Color(red: 0.88, green: 0.72, blue: 0.44)
    val Panel = Color(0xFF0D0E0F)          // Color(red: 0.05, green: 0.055, blue: 0.06)
    val SheetBg = Color(0xFF111214)
    val CardBg = Color(0xFF1B1C20)
    val TileBg = Color(0xFF1C1D21)
    val DrawerBg = Color(0xEB0F1012)       // Color(red: 0.06, green: 0.065, blue: 0.07) @ 0.92
    val SevereRed = Color(0xFFFF5C4D)      // Color(red: 1.0, green: 0.36, blue: 0.30)
    val SubtleWhite05 = Color.White.copy(alpha = 0.05f)
    val SubtleWhite08 = Color.White.copy(alpha = 0.08f)
    val SubtleWhite12 = Color.White.copy(alpha = 0.12f)
    val Hairline = Color.White.copy(alpha = 0.12f)
    val SecondaryText = Color.White.copy(alpha = 0.60f)
    val TertiaryText = Color.White.copy(alpha = 0.45f)

    val MonoDigit = TextStyle(
        fontFamily = FontFamily.Monospace,
        fontFeatureSettings = "tnum"
    )
}

private val PureRawDarkColors = darkColorScheme(
    primary = CameraStyle.Accent,
    onPrimary = Color.Black,
    secondary = CameraStyle.Accent,
    onSecondary = Color.Black,
    background = CameraStyle.Panel,
    onBackground = Color.White,
    surface = CameraStyle.SheetBg,
    onSurface = Color.White,
    surfaceVariant = CameraStyle.CardBg,
    onSurfaceVariant = Color(0xFFB5B8C0),
    error = CameraStyle.SevereRed,
    onError = Color.Black,
    outline = Color.White.copy(alpha = 0.16f)
)

@Composable
internal fun PureRawTheme(content: @Composable () -> Unit) {
    MaterialTheme(
        colorScheme = PureRawDarkColors,
        content = content
    )
}

@Composable
internal fun SectionHeader(title: String, modifier: Modifier = Modifier) {
    Text(
        text = title.uppercase(),
        style = TextStyle(
            fontSize = 11.sp,
            fontWeight = FontWeight.SemiBold,
            letterSpacing = 0.8.sp,
            color = CameraStyle.SecondaryText
        ),
        modifier = modifier.padding(start = 16.dp, end = 16.dp, top = 20.dp, bottom = 6.dp)
    )
}

@Composable
internal fun SectionFooter(text: String, modifier: Modifier = Modifier) {
    Text(
        text = text,
        style = TextStyle(
            fontSize = 12.sp,
            lineHeight = 16.sp,
            color = CameraStyle.SecondaryText
        ),
        modifier = modifier.padding(start = 16.dp, end = 16.dp, top = 6.dp, bottom = 4.dp)
    )
}

@Composable
internal fun SectionCard(
    modifier: Modifier = Modifier,
    content: @Composable ColumnScope.() -> Unit
) {
    Column(
        modifier = modifier
            .fillMaxWidth()
            .padding(horizontal = 12.dp)
            .clip(RoundedCornerShape(12.dp))
            .background(CameraStyle.CardBg)
            .border(0.5.dp, Color.White.copy(alpha = 0.07f), RoundedCornerShape(12.dp)),
        content = content
    )
}

@Composable
internal fun SectionDivider() {
    HorizontalDivider(
        modifier = Modifier.padding(start = 16.dp),
        thickness = 0.5.dp,
        color = Color.White.copy(alpha = 0.08f)
    )
}

@Composable
internal fun SegmentedRow(
    options: List<String>,
    selectedIndex: Int,
    onSelect: (Int) -> Unit,
    modifier: Modifier = Modifier,
    enabled: Boolean = true
) {
    Row(
        modifier = modifier
            .fillMaxWidth()
            .padding(horizontal = 12.dp, vertical = 8.dp)
            .clip(RoundedCornerShape(9.dp))
            .background(Color.Black.copy(alpha = 0.35f))
            .padding(2.dp),
        horizontalArrangement = Arrangement.spacedBy(2.dp)
    ) {
        options.forEachIndexed { i, label ->
            val selected = i == selectedIndex
            Box(
                modifier = Modifier
                    .weight(1f)
                    .height(30.dp)
                    .clip(RoundedCornerShape(7.dp))
                    .background(if (selected) CameraStyle.Accent else Color.Transparent)
                    .clickable(enabled = enabled) { if (!selected) onSelect(i) },
                contentAlignment = Alignment.Center
            ) {
                Text(
                    text = label,
                    fontSize = 12.sp,
                    fontWeight = if (selected) FontWeight.Bold else FontWeight.Medium,
                    color = when {
                        !enabled -> Color.White.copy(alpha = 0.35f)
                        selected -> Color.Black
                        else -> Color.White.copy(alpha = 0.85f)
                    },
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis
                )
            }
        }
    }
}

@Composable
internal fun ChipRow(
    options: List<String>,
    selectedIndex: Int,
    onSelect: (Int) -> Unit,
    modifier: Modifier = Modifier,
    enabled: Boolean = true
) {
    Row(
        modifier = modifier
            .fillMaxWidth()
            .horizontalScroll(rememberScrollState())
            .padding(horizontal = 12.dp, vertical = 8.dp),
        horizontalArrangement = Arrangement.spacedBy(6.dp)
    ) {
        options.forEachIndexed { i, label ->
            val selected = i == selectedIndex
            Box(
                modifier = Modifier
                    .height(28.dp)
                    .clip(RoundedCornerShape(7.dp))
                    .background(
                        when {
                            selected && enabled -> CameraStyle.Accent
                            selected -> CameraStyle.Accent.copy(alpha = 0.4f)
                            else -> Color.Black.copy(alpha = 0.35f)
                        }
                    )
                    .clickable(enabled = enabled) { if (!selected) onSelect(i) }
                    .padding(horizontal = 10.dp),
                contentAlignment = Alignment.Center
            ) {
                Text(
                    text = label,
                    style = CameraStyle.MonoDigit.copy(
                        fontSize = 11.sp,
                        fontWeight = if (selected) FontWeight.Bold else FontWeight.Medium,
                        color = when {
                            !enabled -> Color.White.copy(alpha = 0.35f)
                            selected -> Color.Black
                            else -> Color.White.copy(alpha = 0.85f)
                        }
                    ),
                    maxLines = 1
                )
            }
        }
    }
}

@Composable
internal fun SettingSwitchRow(
    title: String,
    checked: Boolean,
    onCheckedChange: (Boolean) -> Unit,
    enabled: Boolean = true,
    subtitle: String? = null
) {
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .clickable(enabled = enabled) { onCheckedChange(!checked) }
            .padding(horizontal = 16.dp, vertical = 10.dp),
        verticalAlignment = Alignment.CenterVertically
    ) {
        Column(modifier = Modifier.weight(1f)) {
            Text(
                text = title,
                fontSize = 14.sp,
                color = if (enabled) Color.White else CameraStyle.TertiaryText
            )
            if (subtitle != null) {
                Text(
                    text = subtitle,
                    fontSize = 11.sp,
                    color = CameraStyle.SecondaryText,
                    modifier = Modifier.padding(top = 2.dp)
                )
            }
        }
        Switch(
            checked = checked,
            onCheckedChange = if (enabled) onCheckedChange else null,
            enabled = enabled,
            colors = SwitchDefaults.colors(
                checkedThumbColor = Color.Black,
                checkedTrackColor = CameraStyle.Accent,
                uncheckedThumbColor = Color.White,
                uncheckedTrackColor = Color.White.copy(alpha = 0.16f),
                uncheckedBorderColor = Color.Transparent
            )
        )
    }
}

@Composable
internal fun SettingValueRow(
    title: String,
    value: String,
    onClick: (() -> Unit)? = null,
    enabled: Boolean = true,
    accentValue: Boolean = false,
    showChevron: Boolean = onClick != null
) {
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .then(if (onClick != null && enabled) Modifier.clickable { onClick() } else Modifier)
            .padding(horizontal = 16.dp, vertical = 13.dp),
        verticalAlignment = Alignment.CenterVertically
    ) {
        Text(
            text = title,
            fontSize = 14.sp,
            color = if (enabled) Color.White else CameraStyle.TertiaryText,
            modifier = Modifier.weight(1f),
            maxLines = 1,
            overflow = TextOverflow.Ellipsis
        )
        Spacer(Modifier.width(8.dp))
        Text(
            text = value,
            style = CameraStyle.MonoDigit.copy(
                fontSize = 13.sp,
                fontWeight = if (accentValue) FontWeight.SemiBold else FontWeight.Normal,
                color = when {
                    !enabled -> CameraStyle.TertiaryText
                    accentValue -> CameraStyle.Accent
                    else -> CameraStyle.SecondaryText
                }
            ),
            maxLines = 1,
            overflow = TextOverflow.Ellipsis
        )
        if (showChevron) {
            Icon(
                imageVector = Icons.AutoMirrored.Filled.KeyboardArrowRight,
                contentDescription = null,
                tint = CameraStyle.TertiaryText,
                modifier = Modifier
                    .padding(start = 4.dp)
                    .size(18.dp)
            )
        }
    }
}

@Composable
internal fun SettingActionRow(
    title: String,
    enabled: Boolean = true,
    destructive: Boolean = false,
    trailing: String? = null,
    onClick: () -> Unit
) {
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .clickable(enabled = enabled) { onClick() }
            .padding(horizontal = 16.dp, vertical = 13.dp),
        verticalAlignment = Alignment.CenterVertically
    ) {
        Text(
            text = title,
            fontSize = 14.sp,
            fontWeight = FontWeight.Medium,
            color = when {
                !enabled -> CameraStyle.TertiaryText
                destructive -> CameraStyle.SevereRed
                else -> CameraStyle.Accent
            },
            modifier = Modifier.weight(1f)
        )
        if (trailing != null) {
            Text(
                text = trailing,
                style = CameraStyle.MonoDigit.copy(fontSize = 12.sp, color = CameraStyle.SecondaryText)
            )
        }
    }
}

@Composable
internal fun SettingSliderRow(
    title: String,
    valueText: String,
    value: Float,
    valueRange: ClosedFloatingPointRange<Float>,
    onValueChange: (Float) -> Unit,
    steps: Int = 0
) {
    Column(
        modifier = Modifier
            .fillMaxWidth()
            .padding(horizontal = 16.dp, vertical = 8.dp)
    ) {
        Row(
            modifier = Modifier.fillMaxWidth(),
            horizontalArrangement = Arrangement.SpaceBetween,
            verticalAlignment = Alignment.CenterVertically
        ) {
            Text(text = title, fontSize = 13.sp, color = Color.White.copy(alpha = 0.9f))
            Text(
                text = valueText,
                style = CameraStyle.MonoDigit.copy(fontSize = 12.sp, fontWeight = FontWeight.SemiBold, color = CameraStyle.Accent)
            )
        }
        Slider(
            value = value.coerceIn(valueRange.start, valueRange.endInclusive),
            onValueChange = onValueChange,
            valueRange = valueRange,
            steps = steps,
            colors = SliderDefaults.colors(
                thumbColor = CameraStyle.Accent,
                activeTrackColor = CameraStyle.Accent,
                inactiveTrackColor = Color.White.copy(alpha = 0.16f)
            )
        )
    }
}

@Composable
internal fun SettingStepperRow(
    title: String,
    valueText: String,
    onDecrement: () -> Unit,
    onIncrement: () -> Unit,
    canDecrement: Boolean,
    canIncrement: Boolean
) {
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .padding(horizontal = 16.dp, vertical = 10.dp),
        verticalAlignment = Alignment.CenterVertically
    ) {
        Text(text = title, fontSize = 14.sp, color = Color.White, modifier = Modifier.weight(1f))
        Text(
            text = valueText,
            style = CameraStyle.MonoDigit.copy(fontSize = 13.sp, fontWeight = FontWeight.SemiBold, color = CameraStyle.Accent),
            modifier = Modifier.padding(end = 12.dp)
        )
        Row(
            modifier = Modifier
                .clip(RoundedCornerShape(8.dp))
                .background(Color.White.copy(alpha = 0.08f)),
            verticalAlignment = Alignment.CenterVertically
        ) {
            IconButton(onClick = onDecrement, enabled = canDecrement, modifier = Modifier.size(34.dp)) {
                Icon(
                    PureRawIcons.Minus,
                    contentDescription = "Decrease",
                    tint = if (canDecrement) Color.White else CameraStyle.TertiaryText,
                    modifier = Modifier.size(16.dp)
                )
            }
            Box(Modifier.width(0.5.dp).height(18.dp).background(Color.White.copy(alpha = 0.15f)))
            IconButton(onClick = onIncrement, enabled = canIncrement, modifier = Modifier.size(34.dp)) {
                Icon(
                    Icons.Default.Add,
                    contentDescription = "Increase",
                    tint = if (canIncrement) Color.White else CameraStyle.TertiaryText,
                    modifier = Modifier.size(16.dp)
                )
            }
        }
    }
}

@Composable
internal fun DisclosureRow(
    title: String,
    expanded: Boolean,
    onToggle: () -> Unit,
    content: @Composable ColumnScope.() -> Unit
) {
    Column(modifier = Modifier.fillMaxWidth()) {
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .clickable { onToggle() }
                .padding(horizontal = 16.dp, vertical = 13.dp),
            verticalAlignment = Alignment.CenterVertically
        ) {
            Text(text = title, fontSize = 14.sp, color = Color.White, modifier = Modifier.weight(1f))
            Icon(
                imageVector = if (expanded) Icons.Default.KeyboardArrowUp else Icons.Default.KeyboardArrowDown,
                contentDescription = null,
                tint = CameraStyle.Accent,
                modifier = Modifier.size(20.dp)
            )
        }
        AnimatedVisibility(visible = expanded) {
            Column(modifier = Modifier.fillMaxWidth()) {
                SectionDivider()
                content()
            }
        }
    }
}

@Composable
internal fun SheetTopBar(
    title: String,
    onDone: () -> Unit,
    leadingLabel: String? = null,
    onLeading: (() -> Unit)? = null
) {
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .height(52.dp)
            .padding(horizontal = 12.dp),
        verticalAlignment = Alignment.CenterVertically
    ) {
        if (leadingLabel != null && onLeading != null) {
            Text(
                text = leadingLabel,
                fontSize = 15.sp,
                fontWeight = FontWeight.Medium,
                color = CameraStyle.Accent,
                modifier = Modifier
                    .clip(CircleShape)
                    .clickable { onLeading() }
                    .padding(horizontal = 8.dp, vertical = 6.dp)
            )
        } else {
            Spacer(Modifier.width(56.dp))
        }
        Text(
            text = title,
            fontSize = 16.sp,
            fontWeight = FontWeight.SemiBold,
            color = Color.White,
            modifier = Modifier.weight(1f),
            maxLines = 1,
            overflow = TextOverflow.Ellipsis,
            textAlign = androidx.compose.ui.text.style.TextAlign.Center
        )
        Text(
            text = "Done",
            fontSize = 15.sp,
            fontWeight = FontWeight.SemiBold,
            color = CameraStyle.Accent,
            modifier = Modifier
                .clip(CircleShape)
                .clickable { onDone() }
                .padding(horizontal = 8.dp, vertical = 6.dp)
        )
    }
    HorizontalDivider(thickness = 0.5.dp, color = CameraStyle.Hairline)
}
