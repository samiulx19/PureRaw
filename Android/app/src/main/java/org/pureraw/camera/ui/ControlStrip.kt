package org.pureraw.camera.ui

import android.os.SystemClock
import android.view.HapticFeedbackConstants
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Text
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.draw.clip
import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import org.pureraw.camera.*
import kotlin.math.*

internal enum class ActiveDial(val label: String) {
    ISO("ISO"), SHUTTER("TIME"), FOCUS("FOCUS"), WB("WB"), EV("EV")
}

/**
 * Tactile horizontal ruler wheel faithfully matching iOS ControlStrip.AdjustmentWheel:
 * - 36dp height, 240dp full travel, 30 (EV) / 40 (others) ticks with radial alpha falloff
 * - Center 2.2x22dp gold needle
 * - Vertical fine-adjustment damping (down to 0.35x speed as finger pulls vertically)
 * - Tick-crossing haptic detents
 */
@Composable
internal fun AdjustmentWheel(
    value: Double,
    tickCount: Int,
    hapticsEnabled: Boolean,
    onDragChanged: (Double) -> Unit,
    onDragEnded: (Double) -> Unit,
    modifier: Modifier = Modifier
) {
    val view = LocalView.current
    val density = LocalDensity.current
    val pixelsPerFullTravel = with(density) { 240.dp.toPx() }
    val latestValue by rememberUpdatedState(value)
    val latestOnChanged by rememberUpdatedState(onDragChanged)
    val latestOnEnded by rememberUpdatedState(onDragEnded)
    val latestHaptics by rememberUpdatedState(hapticsEnabled)

    Box(
        modifier = modifier
            .height(36.dp)
            .clip(RoundedCornerShape(8.dp))
            .background(CameraStyle.SubtleWhite05)
            .pointerInput(tickCount, pixelsPerFullTravel) {
                awaitEachGesture {
                    val down = awaitFirstDown(requireUnconsumed = false)
                    val startFraction = latestValue.coerceIn(0.0, 1.0)
                    val startX = down.position.x
                    val startY = down.position.y
                    var lastTick = (startFraction * tickCount).roundToInt()
                    var current = startFraction
                    while (true) {
                        val event = awaitPointerEvent()
                        val change = event.changes.firstOrNull { it.id == down.id } ?: break
                        val dx = change.position.x - startX
                        val dy = change.position.y - startY
                        // Fine precision damping when dragging slightly vertically (down to 0.35x speed).
                        val fineScale = max(0.35, 1.0 - min(0.65, abs(dy) / with(density) { 140.dp.toPx() }.toDouble()))
                        current = (startFraction + (-dx / pixelsPerFullTravel) * fineScale).coerceIn(0.0, 1.0)
                        if (!change.pressed) {
                            latestOnEnded(current)
                            break
                        }
                        change.consume()
                        val tick = (current * tickCount).roundToInt()
                        if (latestHaptics && tick != lastTick) {
                            lastTick = tick
                            view.performHapticFeedback(HapticFeedbackConstants.CLOCK_TICK)
                        }
                        latestOnChanged(current)
                    }
                }
            },
        contentAlignment = Alignment.Center
    ) {
        Canvas(modifier = Modifier.fillMaxSize()) {
            val w = size.width
            val h = size.height
            val centerX = w / 2f
            val spacing = pixelsPerFullTravel / max(1, tickCount)
            val activeOffset = value.toFloat() * pixelsPerFullTravel
            val padPx = 4.dp.toPx()
            val majorH = 16.dp.toPx()
            val minorH = 9.dp.toPx()
            val tickW = 1.2.dp.toPx()

            for (i in 0..tickCount) {
                val x = centerX + i * spacing - activeOffset
                if (x < padPx || x > w - padPx) continue
                val isMajor = i % 5 == 0
                val th = if (isMajor) majorH else minorH
                val dist = abs(x - centerX) / max(1f, w / 2f)
                val alpha = max(0.12f, 1.0f - dist * 0.85f)
                drawRect(
                    color = Color.White.copy(alpha = if (isMajor) alpha * 0.85f else alpha * 0.45f),
                    topLeft = Offset(x - tickW / 2f, (h - th) / 2f),
                    size = Size(tickW, th)
                )
            }

            // Center gold needle
            val needleW = 2.2.dp.toPx()
            val needleH = 22.dp.toPx()
            drawRoundRect(
                color = CameraStyle.Accent,
                topLeft = Offset(centerX - needleW / 2f, (h - needleH) / 2f),
                size = Size(needleW, needleH),
                cornerRadius = CornerRadius(needleW / 2f, needleW / 2f)
            )
        }
    }
}

/**
 * Graphical -3..+3 EV manual exposure meter bar matching iOS ControlStrip.manualExposureMeterBar.
 */
@Composable
internal fun ManualExposureMeterBar(
    meter: ExposureMeterReading?,
    hapticsEnabled: Boolean,
    onMatchMeter: () -> Unit,
    modifier: Modifier = Modifier
) {
    val view = LocalView.current
    val reading = meter ?: ExposureMeterReading.from(0.0)
    val accentColor = when (reading.severity) {
        ExposureMeterSeverity.BALANCED -> Color.White.copy(alpha = 0.85f)
        ExposureMeterSeverity.UNDEREXPOSED, ExposureMeterSeverity.OVEREXPOSED -> CameraStyle.Accent
        ExposureMeterSeverity.UNDEREXPOSED_SEVERE, ExposureMeterSeverity.OVEREXPOSED_SEVERE -> CameraStyle.SevereRed
    }
    val hasRef = meter != null
    val matchHighlight = hasRef && abs(reading.offsetEV) >= 0.35
    val matchEnabled = hasRef && abs(reading.offsetEV) >= 0.08

    Row(
        modifier = modifier
            .fillMaxWidth()
            .clip(RoundedCornerShape(7.dp))
            .background(Color.White.copy(alpha = 0.04f))
            .padding(horizontal = 8.dp, vertical = 4.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(8.dp)
    ) {
        Text(
            text = "MM",
            style = CameraStyle.MonoDigit.copy(
                fontSize = 9.sp,
                fontWeight = FontWeight.Bold,
                color = Color.White.copy(alpha = 0.50f)
            )
        )

        Canvas(
            modifier = Modifier
                .weight(1f)
                .height(14.dp)
        ) {
            val w = size.width
            val mid = w / 2f
            val cy = size.height / 2f
            val span = (w / 2f - 4.dp.toPx()).coerceAtLeast(1f)
            val needleX = mid + (if (hasRef) reading.clampedFraction else 0f) * span

            // Track baseline
            drawLine(
                color = Color.White.copy(alpha = 0.16f),
                start = Offset(4.dp.toPx(), cy),
                end = Offset(w - 4.dp.toPx(), cy),
                strokeWidth = 1.5.dp.toPx()
            )

            // Major EV ticks (-3..+3)
            for (stop in -3..3) {
                val tx = mid + (stop / 3f) * span
                val tickH = if (stop == 0) 10.dp.toPx() else 6.dp.toPx()
                val tickW = if (stop == 0) 1.5.dp.toPx() else 1.dp.toPx()
                drawLine(
                    color = if (stop == 0) Color.White.copy(alpha = 0.85f) else Color.White.copy(alpha = 0.35f),
                    start = Offset(tx, cy - tickH / 2f),
                    end = Offset(tx, cy + tickH / 2f),
                    strokeWidth = tickW
                )
            }

            if (hasRef) {
                val barStart = min(mid, needleX)
                val barW = max(2.dp.toPx(), abs(needleX - mid))
                drawRect(
                    color = accentColor.copy(alpha = 0.75f),
                    topLeft = Offset(barStart, cy - 1.5.dp.toPx()),
                    size = Size(barW, 3.dp.toPx())
                )
                drawCircle(
                    color = accentColor,
                    radius = 3.5.dp.toPx(),
                    center = Offset(needleX, cy)
                )
            }
        }

        Text(
            text = if (hasRef) reading.label else "— EV",
            style = CameraStyle.MonoDigit.copy(
                fontSize = 10.sp,
                fontWeight = FontWeight.Bold,
                color = if (hasRef) accentColor else CameraStyle.TertiaryText
            ),
            modifier = Modifier.widthIn(min = 48.dp)
        )

        Box(
            modifier = Modifier
                .clip(CircleShape)
                .background(if (matchHighlight) CameraStyle.Accent else CameraStyle.SubtleWhite08)
                .clickable(enabled = matchEnabled) {
                    if (hapticsEnabled) view.performHapticFeedback(HapticFeedbackConstants.CLOCK_TICK)
                    onMatchMeter()
                }
                .padding(horizontal = 7.dp, vertical = 3.dp),
            contentAlignment = Alignment.Center
        ) {
            Text(
                text = "0 EV",
                style = CameraStyle.MonoDigit.copy(
                    fontSize = 9.sp,
                    fontWeight = FontWeight.Bold,
                    color = if (matchHighlight) Color.Black else Color.White.copy(alpha = if (matchEnabled) 0.75f else 0.35f)
                )
            )
        }
    }
}

@Composable
internal fun ControlStrip(
    route: Route,
    reading: Reading?,
    controls: Controls,
    mode: CameraMode,
    meteredProduct: Double?,
    hapticsEnabled: Boolean,
    enabled: Boolean,
    onModeChange: (CameraMode) -> Unit,
    onMatchMeter: () -> Unit,
    onIsoChange: (Int, Boolean) -> Unit,
    onShutterChange: (Long, Boolean) -> Unit,
    onFocusChange: (Float?, Boolean) -> Unit,
    onAutofocus: () -> Unit,
    onEvChange: (Int, Boolean) -> Unit,
    onKelvinChange: (Int?, Boolean) -> Unit,
    onWbPresetChange: (Int) -> Unit,
    modifier: Modifier = Modifier
) {
    val view = LocalView.current
    var selected by remember(route.key, mode) { mutableStateOf<ActiveDial?>(null) }
    var draggingFraction by remember(route.key, mode) { mutableStateOf<Double?>(null) }
    var heldDial by remember(route.key, mode) { mutableStateOf<ActiveDial?>(null) }
    var heldFraction by remember(route.key, mode) { mutableStateOf<Double?>(null) }
    var heldUntilMs by remember(route.key, mode) { mutableLongStateOf(0L) }
    var lastLiveSendMs by remember { mutableLongStateOf(0L) }

    fun haptic() {
        if (hapticsEnabled) view.performHapticFeedback(HapticFeedbackConstants.CLOCK_TICK)
    }

    fun clearPending() {
        draggingFraction = null
        heldDial = null
        heldFraction = null
        heldUntilMs = 0L
    }

    val isoRange = route.isoAdjustmentRange
    val shutterRange = route.shutterAdjustmentRange
    val evRange = route.evAdjustmentRange
    val kelvinRange = route.kelvinAdjustmentRange
    val maxFocus = route.minFocusDistance
    val focusRange = remember(maxFocus) { if (route.focus() && maxFocus > 0f) AdjustmentRange(0.0, 1.0) else null }

    fun dialSupported(dial: ActiveDial): Boolean = when (dial) {
        ActiveDial.ISO, ActiveDial.SHUTTER -> route.manual() && isoRange != null && shutterRange != null
        ActiveDial.FOCUS -> route.focus() || route.supportsAutoFocus
        ActiveDial.WB -> kelvinRange != null || route.whiteModes.size >= 2
        ActiveDial.EV -> mode == CameraMode.AUTO && evRange != null
    }

    fun rangeFor(dial: ActiveDial): AdjustmentRange? = when (dial) {
        ActiveDial.ISO -> isoRange
        ActiveDial.SHUTTER -> shutterRange
        ActiveDial.FOCUS -> focusRange
        ActiveDial.WB -> kelvinRange
        ActiveDial.EV -> evRange
    }

    fun mappedValue(dial: ActiveDial, fraction: Double, range: AdjustmentRange): Double {
        val logScale = dial == ActiveDial.ISO || dial == ActiveDial.SHUTTER
        val raw = range.value(fraction, logarithmic = logScale)
        return if (dial == ActiveDial.SHUTTER) ShutterSpeedScale.snapIfClose(raw, range) else raw
    }

    fun currentRawValue(dial: ActiveDial): Double? = when (dial) {
        ActiveDial.ISO -> when {
            controls.iso != null -> controls.iso.toDouble()
            mode == CameraMode.AUTO && reading?.autoExposure?.overrideActive == true ->
                reading.autoExposure.targetIso.toDouble()
            else -> (reading?.effectiveIso ?: reading?.iso)?.toDouble()
        }
        ActiveDial.SHUTTER -> when {
            controls.ns != null -> controls.ns / 1e9
            mode == CameraMode.AUTO && reading?.autoExposure?.overrideActive == true ->
                reading.autoExposure.targetShutterNs / 1e9
            else -> reading?.ns?.let { it / 1e9 }
        }
        ActiveDial.FOCUS -> {
            val d = controls.focus ?: reading?.focus
            if (d != null && maxFocus > 0f) (d / maxFocus).toDouble().coerceIn(0.0, 1.0) else null
        }
        ActiveDial.WB -> (controls.kelvin ?: reading?.kelvin)?.toDouble()
        ActiveDial.EV -> if (route.evStep > 0) controls.ev * route.evStep else 0.0
    }

    fun formatValue(dial: ActiveDial, value: Double?): String {
        if (dial == ActiveDial.WB && controls.kelvin == null && selected != ActiveDial.WB) {
            val k = reading?.kelvin?.takeIf { controls.wb == 1 }
            if (k != null) return "${k}K"
            return whiteNames.getOrNull(controls.wb) ?: "Auto"
        }
        if (value == null || !value.isFinite()) {
            return if (dial == ActiveDial.FOCUS && controls.focus == null) "AF" else "—"
        }
        return when (dial) {
            ActiveDial.ISO -> "%.0f".format(value)
            ActiveDial.SHUTTER -> ShutterSpeedScale.formatSeconds(value)
            ActiveDial.FOCUS -> if (controls.focus == null && draggingFraction == null) "AF"
                else if (value <= 0.005) "∞" else "%.2f".format(value)
            ActiveDial.WB -> "${value.roundToInt()}K"
            ActiveDial.EV -> if (abs(value) < 0.05) "0.0" else "%+.1f".format(value)
        }
    }

    fun displayedText(dial: ActiveDial): String {
        val range = rangeFor(dial)
        if (selected == dial && range != null) {
            val df = draggingFraction
            if (df != null) return formatValue(dial, mappedValue(dial, df, range))
            val hf = heldFraction
            if (heldDial == dial && hf != null && SystemClock.uptimeMillis() < heldUntilMs) {
                return formatValue(dial, mappedValue(dial, hf, range))
            }
        }
        return formatValue(dial, currentRawValue(dial))
    }

    fun commit(dial: ActiveDial, v: Double, done: Boolean) {
        when (dial) {
            ActiveDial.ISO -> onIsoChange(v.roundToInt(), done)
            ActiveDial.SHUTTER -> onShutterChange((v * 1e9).roundToLong(), done)
            ActiveDial.FOCUS -> onFocusChange((v * maxFocus).toFloat(), done)
            ActiveDial.WB -> onKelvinChange(v.roundToInt(), done)
            ActiveDial.EV -> {
                val steps = if (route.evStep > 0) (v / route.evStep).roundToInt() else 0
                onEvChange(route.evRange?.clamp(steps) ?: 0, done)
            }
        }
    }

    val activeDial = selected?.takeIf { d ->
        if (mode == CameraMode.AUTO) d == ActiveDial.EV && evRange != null
        else d != ActiveDial.EV && dialSupported(d)
    }

    val manualMeter: ExposureMeterReading? = remember(mode, meteredProduct, controls.iso, controls.ns, reading?.iso, reading?.ns) {
        if (mode != CameraMode.MANUAL || meteredProduct == null || meteredProduct <= 0.0) null
        else {
            val iso = controls.iso ?: reading?.iso
            val ns = controls.ns ?: reading?.ns
            if (iso != null && ns != null && iso > 0 && ns > 0L) {
                ExposureMeterReading.from(log2((iso * ns.toDouble()) / meteredProduct))
            } else null
        }
    }

    Column(
        modifier = modifier
            .fillMaxWidth()
            .alpha(if (enabled) 1f else 0.45f),
        verticalArrangement = Arrangement.spacedBy(6.dp)
    ) {
        // Active tactile adjustment wheel bar
        if (activeDial != null && enabled) {
            val range = rangeFor(activeDial)
            Column(verticalArrangement = Arrangement.spacedBy(5.dp)) {
                Row(
                    modifier = Modifier.fillMaxWidth(),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(8.dp)
                ) {
                    // Contextual quick reset capsule (AF / 0.0 / AWB)
                    when (activeDial) {
                        ActiveDial.FOCUS -> if (route.supportsAutoFocus) {
                            val isAuto = controls.focus == null
                            Box(
                                modifier = Modifier
                                    .height(32.dp)
                                    .clip(CircleShape)
                                    .background(if (isAuto) CameraStyle.Accent else CameraStyle.SubtleWhite12)
                                    .clickable {
                                        clearPending()
                                        haptic()
                                        onAutofocus()
                                    }
                                    .padding(horizontal = 11.dp),
                                contentAlignment = Alignment.Center
                            ) {
                                Text(
                                    "AF",
                                    fontSize = 11.sp,
                                    fontWeight = FontWeight.Bold,
                                    color = if (isAuto) Color.Black else Color.White
                                )
                            }
                        }
                        ActiveDial.EV -> {
                            Box(
                                modifier = Modifier
                                    .height(32.dp)
                                    .clip(CircleShape)
                                    .background(Color.White.copy(alpha = 0.10f))
                                    .clickable {
                                        if (evRange != null) {
                                            heldDial = ActiveDial.EV
                                            heldFraction = evRange.fraction(0.0, logarithmic = false)
                                            heldUntilMs = SystemClock.uptimeMillis() + 650L
                                        }
                                        draggingFraction = null
                                        haptic()
                                        onEvChange(0, true)
                                    }
                                    .padding(horizontal = 11.dp),
                                contentAlignment = Alignment.Center
                            ) {
                                Text(
                                    "0.0",
                                    style = CameraStyle.MonoDigit.copy(
                                        fontSize = 11.sp,
                                        fontWeight = FontWeight.Bold,
                                        color = Color.White.copy(alpha = 0.85f)
                                    )
                                )
                            }
                        }
                        ActiveDial.WB -> {
                            val isAuto = controls.kelvin == null && controls.wb == 1
                            Box(
                                modifier = Modifier
                                    .height(32.dp)
                                    .clip(CircleShape)
                                    .background(if (isAuto) CameraStyle.Accent else CameraStyle.SubtleWhite12)
                                    .clickable {
                                        clearPending()
                                        haptic()
                                        onWbPresetChange(1)
                                    }
                                    .padding(horizontal = 10.dp),
                                contentAlignment = Alignment.Center
                            ) {
                                Text(
                                    "AWB",
                                    fontSize = 11.sp,
                                    fontWeight = FontWeight.Bold,
                                    color = if (isAuto) Color.Black else Color.White
                                )
                            }
                        }
                        else -> Unit
                    }

                    if (range != null) {
                        val logScale = activeDial == ActiveDial.ISO || activeDial == ActiveDial.SHUTTER
                        val fallbackVal = when (activeDial) {
                            ActiveDial.WB -> 5200.0
                            ActiveDial.FOCUS -> 0.5
                            else -> (range.low + range.high) / 2.0
                        }
                        val actual = currentRawValue(activeDial) ?: fallbackVal
                        val currentFraction = draggingFraction
                            ?: (if (heldDial == activeDial && SystemClock.uptimeMillis() < heldUntilMs) heldFraction else null)
                            ?: range.fraction(actual, logarithmic = logScale)

                        AdjustmentWheel(
                            value = currentFraction,
                            tickCount = if (activeDial == ActiveDial.EV) 30 else 40,
                            hapticsEnabled = hapticsEnabled,
                            onDragChanged = { next ->
                                draggingFraction = next
                                val now = SystemClock.uptimeMillis()
                                if (now - lastLiveSendMs >= 90L) {
                                    lastLiveSendMs = now
                                    commit(activeDial, mappedValue(activeDial, next, range), done = false)
                                }
                            },
                            onDragEnded = { finalFrac ->
                                val finalVal = mappedValue(activeDial, finalFrac, range)
                                commit(activeDial, finalVal, done = true)
                                heldDial = activeDial
                                heldFraction = range.fraction(finalVal, logarithmic = logScale)
                                heldUntilMs = SystemClock.uptimeMillis() + 650L
                                draggingFraction = null
                            },
                            modifier = Modifier.weight(1f)
                        )
                    }
                }

                // Inline AWB preset chips under WB bar (never opens a blocking dialog!)
                if (activeDial == ActiveDial.WB && route.whiteModes.size >= 2) {
                    Row(
                        modifier = Modifier
                            .fillMaxWidth()
                            .horizontalScroll(rememberScrollState()),
                        horizontalArrangement = Arrangement.spacedBy(5.dp)
                    ) {
                        for (wbMode in route.whiteModes) {
                            val activePreset = controls.kelvin == null && controls.wb == wbMode
                            Box(
                                modifier = Modifier
                                    .clip(CircleShape)
                                    .background(if (activePreset) CameraStyle.Accent else CameraStyle.SubtleWhite08)
                                    .clickable {
                                        clearPending()
                                        haptic()
                                        onWbPresetChange(wbMode)
                                    }
                                    .padding(horizontal = 10.dp, vertical = 4.dp)
                            ) {
                                Text(
                                    text = whiteNames.getOrElse(wbMode) { "Auto" },
                                    fontSize = 10.sp,
                                    fontWeight = FontWeight.SemiBold,
                                    color = if (activePreset) Color.Black else Color.White.copy(alpha = 0.8f)
                                )
                            }
                        }
                    }
                }
            }
        }

        if (mode == CameraMode.MANUAL) {
            ManualExposureMeterBar(
                meter = manualMeter,
                hapticsEnabled = hapticsEnabled,
                onMatchMeter = {
                    if (enabled) {
                        clearPending()
                        onMatchMeter()
                    }
                }
            )
            Row(
                modifier = Modifier.fillMaxWidth(),
                horizontalArrangement = Arrangement.spacedBy(4.dp)
            ) {
                for (dial in listOf(ActiveDial.ISO, ActiveDial.SHUTTER, ActiveDial.FOCUS, ActiveDial.WB)) {
                    val isSelected = selected == dial
                    val supported = dialSupported(dial)
                    val title = if (dial == ActiveDial.FOCUS && controls.focus == null) "AF" else dial.label
                    DialCell(
                        title = title,
                        value = displayedText(dial),
                        selected = isSelected,
                        supported = supported,
                        onClick = {
                            if (enabled && supported) {
                                draggingFraction = null
                                selected = if (isSelected) null else dial
                                haptic()
                            }
                        },
                        modifier = Modifier.weight(1f)
                    )
                }
            }
        } else {
            // Auto mode readouts + interactive EV button
            val autoDec = reading?.autoExposure?.takeIf { it.overrideActive }
            val isoTint = when {
                autoDec == null || !autoDec.isoClamped -> null
                autoDec.isSeverelyUnderexposed -> CameraStyle.SevereRed
                else -> CameraStyle.Accent
            }
            val shutterTint = when {
                autoDec == null || !autoDec.shutterClamped -> null
                autoDec.isSeverelyUnderexposed -> CameraStyle.SevereRed
                else -> CameraStyle.Accent
            }
            Row(
                modifier = Modifier.fillMaxWidth(),
                horizontalArrangement = Arrangement.spacedBy(6.dp),
                verticalAlignment = Alignment.CenterVertically
            ) {
                AutoReadoutCell("ISO", formatValue(ActiveDial.ISO, currentRawValue(ActiveDial.ISO)), Modifier.weight(1f), valueTint = isoTint)
                AutoReadoutCell("TIME", formatValue(ActiveDial.SHUTTER, currentRawValue(ActiveDial.SHUTTER)), Modifier.weight(1f), valueTint = shutterTint)
                AutoReadoutCell("WB", formatValue(ActiveDial.WB, currentRawValue(ActiveDial.WB)), Modifier.weight(1f))
                if (evRange != null) {
                    val isSelected = selected == ActiveDial.EV
                    DialCell(
                        title = "EV",
                        value = displayedText(ActiveDial.EV),
                        selected = isSelected,
                        supported = true,
                        onClick = {
                            if (enabled) {
                                draggingFraction = null
                                selected = if (isSelected) null else ActiveDial.EV
                                haptic()
                            }
                        },
                        modifier = Modifier.width(74.dp)
                    )
                }
            }
        }

        // AUTO / MANUAL capsule mode switcher
        Row(
            modifier = Modifier.fillMaxWidth(),
            horizontalArrangement = Arrangement.spacedBy(6.dp, Alignment.CenterHorizontally),
            verticalAlignment = Alignment.CenterVertically
        ) {
            for (candidate in CameraMode.entries) {
                val active = mode == candidate
                val allowed = candidate == CameraMode.AUTO || route.manual()
                Box(
                    modifier = Modifier
                        .height(26.dp)
                        .clip(CircleShape)
                        .background(if (active) CameraStyle.Accent else CameraStyle.SubtleWhite08)
                        .alpha(if (allowed) 1f else 0.38f)
                        .clickable(enabled = enabled) {
                            if (!active) {
                                clearPending()
                                selected = null
                                haptic()
                                onModeChange(candidate)
                            }
                        }
                        .padding(horizontal = 14.dp),
                    contentAlignment = Alignment.Center
                ) {
                    Text(
                        text = candidate.title,
                        fontSize = 11.sp,
                        fontWeight = FontWeight.Bold,
                        letterSpacing = 0.6.sp,
                        color = if (active) Color.Black else Color.White.copy(alpha = 0.75f)
                    )
                }
            }
        }
    }
}

@Composable
private fun AutoReadoutCell(
    label: String,
    value: String,
    modifier: Modifier = Modifier,
    valueTint: Color? = null
) {
    Column(
        modifier = modifier.heightIn(min = 38.dp),
        horizontalAlignment = Alignment.CenterHorizontally,
        verticalArrangement = Arrangement.Center
    ) {
        Text(
            text = label,
            fontSize = 10.sp,
            fontWeight = FontWeight.SemiBold,
            color = valueTint?.copy(alpha = 0.85f) ?: Color.White.copy(alpha = 0.45f)
        )
        Spacer(Modifier.height(2.dp))
        Text(
            text = value,
            style = CameraStyle.MonoDigit.copy(
                fontSize = 12.sp,
                fontWeight = if (valueTint != null) FontWeight.Bold else FontWeight.Medium,
                color = valueTint ?: Color.White.copy(alpha = 0.82f)
            ),
            maxLines = 1,
            overflow = TextOverflow.Ellipsis
        )
    }
}

@Composable
private fun DialCell(
    title: String,
    value: String,
    selected: Boolean,
    supported: Boolean,
    onClick: () -> Unit,
    modifier: Modifier = Modifier
) {
    Column(
        modifier = modifier
            .height(40.dp)
            .clip(RoundedCornerShape(8.dp))
            .background(if (selected) Color.White.copy(alpha = 0.10f) else Color.White.copy(alpha = 0.03f))
            .alpha(if (supported) 1f else 0.32f)
            .clickable(enabled = supported) { onClick() },
        horizontalAlignment = Alignment.CenterHorizontally,
        verticalArrangement = Arrangement.Center
    ) {
        Text(
            text = title,
            fontSize = 10.sp,
            fontWeight = FontWeight.SemiBold,
            color = if (selected) CameraStyle.Accent else Color.White.copy(alpha = 0.55f)
        )
        Spacer(Modifier.height(2.dp))
        Text(
            text = value,
            style = CameraStyle.MonoDigit.copy(
                fontSize = 12.sp,
                fontWeight = FontWeight.SemiBold,
                color = if (selected) CameraStyle.Accent else Color.White
            ),
            maxLines = 1,
            overflow = TextOverflow.Ellipsis
        )
    }
}
