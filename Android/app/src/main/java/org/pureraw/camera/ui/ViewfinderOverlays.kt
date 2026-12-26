package org.pureraw.camera.ui

import android.graphics.Bitmap
import android.graphics.Rect
import androidx.compose.animation.core.Animatable
import androidx.compose.animation.core.tween
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Lock
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Text
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.graphics.drawscope.rotate
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import org.pureraw.camera.*
import kotlin.math.abs

internal data class FocusReticleEvent(
    val xPx: Float,
    val yPx: Float,
    val isLock: Boolean,
    val id: Long = System.nanoTime()
)

@Composable
internal fun ViewfinderFrameAndGuides(
    imageRect: Rect,
    guide: CompositionGuide,
    modifier: Modifier = Modifier
) {
    if (imageRect.width() <= 0 || imageRect.height() <= 0) return
    Canvas(modifier = modifier.fillMaxSize()) {
        val left = imageRect.left.toFloat()
        val top = imageRect.top.toFloat()
        val w = imageRect.width().toFloat()
        val h = imageRect.height().toFloat()

        // Subtle 0.5dp white hairline around exact sensor imageRect (matches iOS CameraPreview/MetalPreviewSurface)
        drawRect(
            color = Color.White.copy(alpha = 0.16f),
            topLeft = Offset(left, top),
            size = Size(w, h),
            style = Stroke(width = 0.5.dp.toPx())
        )

        val guideColor = Color.White.copy(alpha = 0.32f)
        val stroke = 0.6.dp.toPx()
        when (guide) {
            CompositionGuide.THIRDS, CompositionGuide.GOLDEN -> {
                val frac = if (guide == CompositionGuide.THIRDS) 1f / 3f else 0.382f
                for (f in listOf(frac, 1f - frac)) {
                    drawLine(guideColor, Offset(left + w * f, top), Offset(left + w * f, top + h), stroke)
                    drawLine(guideColor, Offset(left, top + h * f), Offset(left + w, top + h * f), stroke)
                }
            }
            CompositionGuide.CROSSHAIR -> {
                val arm = 14.dp.toPx()
                val cx = left + w / 2f
                val cy = top + h / 2f
                drawLine(guideColor, Offset(cx - arm, cy), Offset(cx + arm, cy), stroke)
                drawLine(guideColor, Offset(cx, cy - arm), Offset(cx, cy + arm), stroke)
            }
            CompositionGuide.OFF -> Unit
        }
    }
}

/**
 * Animated focus / AE-AF Lock reticle matching iOS:
 * - Tap: 62dp gold rounded square, 1.18x->1.0x scale + 0.85s hold/fade
 * - Lock: double rounded square (58dp inner + 72dp outer), 1.18x->1.0x + 1.1s hold/fade
 */
@Composable
internal fun FocusReticleOverlay(
    event: FocusReticleEvent?,
    modifier: Modifier = Modifier
) {
    if (event == null) return
    val scale = remember(event.id) { Animatable(1.18f) }
    val alpha = remember(event.id) { Animatable(1f) }

    LaunchedEffect(event.id) {
        launch {
            scale.animateTo(1.0f, animationSpec = tween(durationMillis = 160))
        }
        delay(if (event.isLock) 850L else 600L)
        alpha.animateTo(0f, animationSpec = tween(durationMillis = 260))
    }

    if (alpha.value <= 0.01f) return
    Canvas(modifier = modifier.fillMaxSize()) {
        val a = alpha.value
        val s = scale.value
        val stroke = 1.5.dp.toPx()
        val corner = 4.dp.toPx()
        val innerSize = (if (event.isLock) 58.dp.toPx() else 62.dp.toPx()) * s
        drawRoundRect(
            color = CameraStyle.Accent.copy(alpha = a),
            topLeft = Offset(event.xPx - innerSize / 2f, event.yPx - innerSize / 2f),
            size = Size(innerSize, innerSize),
            cornerRadius = CornerRadius(corner, corner),
            style = Stroke(width = stroke)
        )
        if (event.isLock) {
            val outerSize = 72.dp.toPx() * s
            drawRoundRect(
                color = CameraStyle.Accent.copy(alpha = a * 0.85f),
                topLeft = Offset(event.xPx - outerSize / 2f, event.yPx - outerSize / 2f),
                size = Size(outerSize, outerSize),
                cornerRadius = CornerRadius(6.dp.toPx(), 6.dp.toPx()),
                style = Stroke(width = 1.2.dp.toPx())
            )
        }
    }
}

/**
 * Electronic horizon level matching iOS ControlStrip.ElectronicLevelView:
 * - Fixed 12x1dp side ticks separated by 48dp
 * - Rotating 44dp center line turning gold and thickening 1.2dp -> 2.0dp within ±1.2°
 */
@Composable
internal fun ElectronicLevelOverlay(
    reading: LevelReading?,
    modifier: Modifier = Modifier
) {
    if (reading == null) return
    Canvas(modifier = modifier.fillMaxSize()) {
        val cx = size.width / 2f
        val cy = size.height / 2f
        val gapHalf = 24.dp.toPx()
        val tickLen = 12.dp.toPx()
        val tickStroke = 1.dp.toPx()
        val tickColor = Color.White.copy(alpha = 0.45f)

        drawLine(tickColor, Offset(cx - gapHalf - tickLen, cy), Offset(cx - gapHalf, cy), tickStroke)
        drawLine(tickColor, Offset(cx + gapHalf, cy), Offset(cx + gapHalf + tickLen, cy), tickStroke)

        val barHalf = 22.dp.toPx()
        val barColor = if (reading.isLevel) CameraStyle.Accent else Color.White.copy(alpha = 0.85f)
        val barStroke = if (reading.isLevel) 2.0.dp.toPx() else 1.2.dp.toPx()
        rotate(degrees = reading.rollDegrees, pivot = Offset(cx, cy)) {
            drawLine(barColor, Offset(cx - barHalf, cy), Offset(cx + barHalf, cy), barStroke)
        }
    }
}

/**
 * 32-bin Luma/RGB live histogram + p50/HL telemetry strip matching iOS HistogramView.
 */
@Composable
internal fun HistogramOverlay(
    mode: HistogramMode,
    telemetry: PreviewTelemetry?,
    modifier: Modifier = Modifier
) {
    if (!mode.isEnabled || telemetry == null) return
    val data = telemetry.histogram
    Column(
        modifier = modifier,
        horizontalAlignment = Alignment.End,
        verticalArrangement = Arrangement.spacedBy(3.dp)
    ) {
        Box(
            modifier = Modifier
                .clip(RoundedCornerShape(5.dp))
                .background(Color.Black.copy(alpha = 0.62f))
                .border(0.5.dp, Color.White.copy(alpha = 0.14f), RoundedCornerShape(5.dp))
                .padding(5.dp)
        ) {
            Canvas(modifier = Modifier.size(width = 102.dp, height = 34.dp)) {
                fun drawChannel(bins: IntArray, peak: Int, color: Color) {
                    if (bins.isEmpty() || peak <= 0) return
                    val bw = size.width / bins.size
                    for (i in bins.indices) {
                        val bh = size.height * bins[i] / peak.toFloat()
                        if (bh > 0f) {
                            drawRect(
                                color = color,
                                topLeft = Offset(i * bw, size.height - bh),
                                size = Size(bw, bh)
                            )
                        }
                    }
                }
                if (mode == HistogramMode.LUMA) {
                    val peak = data.luma.maxOrNull() ?: 0
                    drawChannel(data.luma, peak, Color.White.copy(alpha = 0.84f))
                } else {
                    val peak = maxOf(
                        data.red.maxOrNull() ?: 0,
                        data.green.maxOrNull() ?: 0,
                        data.blue.maxOrNull() ?: 0
                    )
                    drawChannel(data.red, peak, Color(0xFFFF4D40).copy(alpha = 0.55f))
                    drawChannel(data.green, peak, Color(0xFF40E66B).copy(alpha = 0.55f))
                    drawChannel(data.blue, peak, Color(0xFF4794FF).copy(alpha = 0.55f))
                }
            }
        }
        Text(
            text = "p50 ${(telemetry.p50Luma * 100).toInt()}% · HL ${(telemetry.highlightFraction * 100).toInt()}%",
            style = CameraStyle.MonoDigit.copy(
                fontSize = 9.sp,
                fontWeight = FontWeight.Medium,
                color = Color.White.copy(alpha = 0.75f)
            ),
            modifier = Modifier
                .clip(RoundedCornerShape(4.dp))
                .background(Color.Black.copy(alpha = 0.55f))
                .padding(horizontal = 5.dp, vertical = 2.dp)
        )
    }
}

@Composable
internal fun TopHudOverlay(
    aeafLocked: Boolean,
    isManual: Boolean,
    previewPipeline: PreviewPipelineMode,
    captureFormat: CaptureFormat,
    look: Look,
    exposureStrategy: ExposureStrategy,
    autoOffsetEv: Double,
    autoExposure: AutoExposureDecision?,
    intervalState: IntervalometerState,
    histogramMode: HistogramMode,
    telemetry: PreviewTelemetry?,
    computationalMode: ComputationalMode = ComputationalMode.AUTO_BURST,
    burstFrameCount: BurstFrameCount = BurstFrameCount.AUTO,
    superResBadge: String = "",
    onOpenQuickTools: () -> Unit = {},
    onUnlockAeAf: () -> Unit,
    modifier: Modifier = Modifier
) {
    Row(
        modifier = modifier
            .fillMaxWidth()
            .padding(10.dp),
        horizontalArrangement = Arrangement.SpaceBetween,
        verticalAlignment = Alignment.Top
    ) {
        Column(
            verticalArrangement = Arrangement.spacedBy(5.dp),
            horizontalAlignment = Alignment.Start
        ) {
            if (aeafLocked) {
                Row(
                    modifier = Modifier
                        .clip(CircleShape)
                        .background(CameraStyle.Accent)
                        .clickable { onUnlockAeAf() }
                        .padding(horizontal = 9.dp, vertical = 4.dp),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(4.dp)
                ) {
                    androidx.compose.material3.Icon(
                        imageVector = Icons.Default.Lock,
                        contentDescription = "Unlock AE/AF",
                        tint = Color.Black,
                        modifier = Modifier.size(11.dp)
                    )
                    Text(
                        text = if (isManual) "AF LOCK" else "AE/AF LOCK",
                        fontSize = 10.sp,
                        fontWeight = FontWeight.Bold,
                        color = Color.Black
                    )
                }
            }

            if (previewPipeline == PreviewPipelineMode.GPU_PROFILE) {
                val badgeText = when {
                    !captureFormat.rendersJpeg -> "GPU · FLAT"
                    look.isG6 -> "G6 · EST."
                    look.isNativeLut -> "GPU · EST."
                    look.legacy -> "V1 · EST."
                    else -> "GPU · FLAT"
                }
                Text(
                    text = badgeText,
                    style = CameraStyle.MonoDigit.copy(
                        fontSize = 9.sp,
                        fontWeight = FontWeight.Bold,
                        color = CameraStyle.Accent
                    ),
                    modifier = Modifier
                        .clip(CircleShape)
                        .background(Color.Black.copy(alpha = 0.68f))
                        .padding(horizontal = 8.dp, vertical = 4.dp)
                )
            }

            if (computationalMode == ComputationalMode.FORCE_HDR) {
                val hdrLabel = if (burstFrameCount != BurstFrameCount.AUTO) {
                    "FORCE HDR · ${burstFrameCount.shortLabel}"
                } else {
                    "FORCE HDR"
                }
                Text(
                    text = hdrLabel,
                    style = CameraStyle.MonoDigit.copy(
                        fontSize = 10.sp,
                        fontWeight = FontWeight.Bold,
                        color = CameraStyle.Accent
                    ),
                    modifier = Modifier
                        .clip(CircleShape)
                        .background(Color.Black.copy(alpha = 0.72f))
                        .border(1.dp, CameraStyle.Accent.copy(alpha = 0.72f), CircleShape)
                        .clickable { onOpenQuickTools() }
                        .padding(horizontal = 9.dp, vertical = 4.dp)
                )
            }

            if (superResBadge.isNotBlank()) {
                Text(
                    text = superResBadge,
                    style = CameraStyle.MonoDigit.copy(
                        fontSize = 9.sp,
                        fontWeight = FontWeight.Bold,
                        color = Color.Black
                    ),
                    modifier = Modifier
                        .clip(CircleShape)
                        .background(CameraStyle.Accent)
                        .padding(horizontal = 8.dp, vertical = 4.dp)
                )
            }

            if (!isManual && (exposureStrategy == ExposureStrategy.HIGHLIGHT_PRIORITY || abs(autoOffsetEv) >= 0.05)) {
                Text(
                    text = "%s %+.2f EV".format(exposureStrategy.shortLabel, autoOffsetEv),
                    style = CameraStyle.MonoDigit.copy(
                        fontSize = 10.sp,
                        fontWeight = FontWeight.Bold,
                        color = CameraStyle.Accent
                    ),
                    modifier = Modifier
                        .clip(CircleShape)
                        .background(Color.Black.copy(alpha = 0.62f))
                        .padding(horizontal = 8.dp, vertical = 4.dp)
                )
            }

            if (!isManual && autoExposure != null && (autoExposure.overrideActive || autoExposure.unsupportedByLens)) {
                val (badgeText, badgeColor) = when {
                    autoExposure.unsupportedByLens -> "AE LIMIT N/A" to CameraStyle.SecondaryText
                    autoExposure.isSeverelyUnderexposed ->
                        "ISO ${autoExposure.targetIso} · %+.1f EV".format(autoExposure.shortfallEv) to CameraStyle.SevereRed
                    autoExposure.isUnderexposed ->
                        "ISO ${autoExposure.targetIso} · %+.1f EV".format(autoExposure.shortfallEv) to CameraStyle.Accent
                    autoExposure.isoClamped ->
                        "ISO ≤${autoExposure.targetIso}" to CameraStyle.Accent
                    else ->
                        "MIN ${ShutterSpeedScale.formatNanos(autoExposure.targetShutterNs)}" to CameraStyle.Accent
                }
                Text(
                    text = badgeText,
                    style = CameraStyle.MonoDigit.copy(
                        fontSize = 10.sp,
                        fontWeight = FontWeight.Bold,
                        color = badgeColor
                    ),
                    modifier = Modifier
                        .clip(CircleShape)
                        .background(Color.Black.copy(alpha = 0.68f))
                        .padding(horizontal = 8.dp, vertical = 4.dp)
                )
            }

            if (intervalState.isRunning) {
                Row(
                    modifier = Modifier
                        .clip(CircleShape)
                        .background(Color.Black.copy(alpha = 0.70f))
                        .padding(horizontal = 9.dp, vertical = 4.dp),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(6.dp)
                ) {
                    Box(Modifier.size(7.dp).clip(CircleShape).background(Color.Red))
                    val targetStr = intervalState.targetFrames?.let { "/$it" } ?: ""
                    val label = if (intervalState.initialDelayRemaining > 0) {
                        "INT start ${intervalState.initialDelayRemaining}s"
                    } else {
                        "INT ${intervalState.capturedFrames}$targetStr · %.1fs".format(intervalState.effectiveInterval)
                    }
                    Text(
                        text = label,
                        style = CameraStyle.MonoDigit.copy(
                            fontSize = 10.sp,
                            fontWeight = FontWeight.Bold,
                            color = Color.White
                        )
                    )
                }
            }
        }

        HistogramOverlay(mode = histogramMode, telemetry = telemetry)
    }
}

@Composable
internal fun HoldJpegOverlay(
    reviewBitmap: Bitmap?,
    holding: Boolean,
    onHoldingChanged: (Boolean) -> Unit,
    modifier: Modifier = Modifier
) {
    if (reviewBitmap == null) return
    val imageBitmap = remember(reviewBitmap) { reviewBitmap.asImageBitmap() }
    Box(modifier = modifier.fillMaxSize()) {
        if (holding) {
            Box(
                modifier = Modifier
                    .fillMaxSize()
                    .background(Color.Black),
                contentAlignment = Alignment.Center
            ) {
                Image(
                    bitmap = imageBitmap,
                    contentDescription = "Last developed JPEG",
                    contentScale = ContentScale.Fit,
                    modifier = Modifier.fillMaxSize()
                )
            }
        }
        // Generous 96x44dp hit target matching iOS CameraView HOLD · JPEG
        Box(
            modifier = Modifier
                .align(Alignment.BottomEnd)
                .padding(end = 6.dp, bottom = 2.dp)
                .defaultMinSize(minWidth = 96.dp, minHeight = 44.dp)
                .pointerInput(Unit) {
                    awaitEachGesture {
                        val down = awaitFirstDown(requireUnconsumed = false)
                        down.consume()
                        onHoldingChanged(true)
                        try {
                            while (true) {
                                val event = awaitPointerEvent()
                                val change = event.changes.firstOrNull { it.id == down.id }
                                if (change == null || !change.pressed) break
                                change.consume()
                            }
                        } finally {
                            onHoldingChanged(false)
                        }
                    }
                },
            contentAlignment = Alignment.CenterEnd
        ) {
            Text(
                text = if (holding) "LAST JPEG" else "HOLD · JPEG",
                style = CameraStyle.MonoDigit.copy(
                    fontSize = 10.sp,
                    fontWeight = FontWeight.Bold,
                    color = if (holding) Color.White else CameraStyle.Accent
                ),
                modifier = Modifier
                    .clip(CircleShape)
                    .background(Color.Black.copy(alpha = 0.68f))
                    .padding(horizontal = 10.dp, vertical = 6.dp)
            )
        }
    }
}

@Composable
internal fun SelfTimerCountdownOverlay(
    remainingSeconds: Int,
    onCancel: () -> Unit,
    modifier: Modifier = Modifier
) {
    if (remainingSeconds <= 0) return
    Box(
        modifier = modifier.fillMaxSize(),
        contentAlignment = Alignment.Center
    ) {
        Column(
            horizontalAlignment = Alignment.CenterHorizontally,
            verticalArrangement = Arrangement.spacedBy(14.dp)
        ) {
            Text(
                text = remainingSeconds.toString(),
                style = CameraStyle.MonoDigit.copy(
                    fontSize = 76.sp,
                    fontWeight = FontWeight.Light,
                    color = Color.White
                )
            )
            Box(
                modifier = Modifier
                    .clip(CircleShape)
                    .background(Color.Black.copy(alpha = 0.65f))
                    .clickable { onCancel() }
                    .padding(horizontal = 16.dp, vertical = 8.dp)
            ) {
                Text(
                    text = "Cancel",
                    fontSize = 12.sp,
                    fontWeight = FontWeight.SemiBold,
                    color = Color.White
                )
            }
        }
    }
}

@Composable
internal fun CameraStatusBlocker(
    phase: CameraPhase,
    message: String,
    onRequestPermission: () -> Unit,
    onOpenSettings: () -> Unit,
    onRetry: () -> Unit,
    modifier: Modifier = Modifier
) {
    if (phase == CameraPhase.RUNNING) return
    Box(
        modifier = modifier
            .fillMaxSize()
            .background(Color.Black)
            .padding(24.dp),
        contentAlignment = Alignment.Center
    ) {
        Column(
            horizontalAlignment = Alignment.CenterHorizontally,
            verticalArrangement = Arrangement.spacedBy(14.dp)
        ) {
            when (phase) {
                CameraPhase.CHECKING, CameraPhase.CONFIGURING -> {
                    CircularProgressIndicator(color = CameraStyle.Accent, strokeWidth = 2.5.dp)
                    Text(
                        text = message.ifBlank { "Opening camera…" },
                        color = Color.White.copy(alpha = 0.85f),
                        fontSize = 14.sp
                    )
                }
                CameraPhase.NEEDS_PERMISSION -> {
                    Text(
                        "Allow camera access to frame and capture a RAW photo.",
                        color = Color.White,
                        fontSize = 14.sp,
                        textAlign = TextAlign.Center
                    )
                    Button(
                        onClick = onRequestPermission,
                        colors = ButtonDefaults.buttonColors(containerColor = CameraStyle.Accent, contentColor = Color.Black)
                    ) {
                        Text("Allow Camera", fontWeight = FontWeight.SemiBold)
                    }
                }
                CameraPhase.DENIED -> {
                    Text(
                        "Camera access is off. Enable Camera for PureRAW in Settings.",
                        color = Color.White,
                        fontSize = 14.sp,
                        textAlign = TextAlign.Center
                    )
                    OutlinedButton(onClick = onOpenSettings) {
                        Text("Open Settings", color = CameraStyle.Accent)
                    }
                }
                CameraPhase.INTERRUPTED -> {
                    Text(
                        "Camera interrupted. Close other camera apps and return to PureRAW.",
                        color = Color.White,
                        fontSize = 14.sp,
                        textAlign = TextAlign.Center
                    )
                    OutlinedButton(onClick = onRetry) {
                        Text("Retry camera", color = CameraStyle.Accent)
                    }
                }
                CameraPhase.FAILED -> {
                    Text(
                        message.ifBlank { "Camera unavailable." },
                        color = Color.White,
                        fontSize = 14.sp,
                        textAlign = TextAlign.Center
                    )
                    OutlinedButton(onClick = onRetry) {
                        Text("Retry camera", color = CameraStyle.Accent)
                    }
                }
                CameraPhase.PAUSED -> {
                    Text("Camera paused", color = Color.White.copy(alpha = 0.7f), fontSize = 14.sp)
                }
                CameraPhase.RUNNING -> Unit
            }
        }
    }
}
