package org.pureraw.camera.ui

import android.graphics.Bitmap
import android.graphics.Rect
import android.view.HapticFeedbackConstants
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Check
import androidx.compose.material.icons.filled.Settings
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.viewinterop.AndroidView
import kotlinx.coroutines.delay
import org.pureraw.camera.*
import kotlin.math.abs

@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun CameraScreen(
    state: PureRawUiState,
    tables: Tables,
    onViewfinderCreated: (GpuViewfinderView) -> Unit,
    onViewfinderReleased: (GpuViewfinderView) -> Unit,
    onSurfaceReady: (android.graphics.SurfaceTexture) -> Unit,
    onImageRectChanged: (Rect) -> Unit,
    onTelemetry: (PreviewTelemetry) -> Unit,
    onGpuError: () -> Unit,
    onCycleFormat: () -> Unit,
    onCycleTimer: () -> Unit,
    onOpenQuickTools: () -> Unit,
    onOpenSettings: () -> Unit,
    onOpenGallery: () -> Unit,
    onSelectLens: (Route) -> Unit,
    onSelectProfile: (Int) -> Unit,
    onFireShutter: () -> Unit,
    onCancelTimer: () -> Unit,
    onModeChange: (CameraMode) -> Unit,
    onMatchMeter: () -> Unit,
    onIsoChange: (Int, Boolean) -> Unit,
    onShutterChange: (Long, Boolean) -> Unit,
    onFocusChange: (Float?, Boolean) -> Unit,
    onAutofocus: () -> Unit,
    onEvChange: (Int, Boolean) -> Unit,
    onKelvinChange: (Int?, Boolean) -> Unit,
    onWbPresetChange: (Int) -> Unit,
    onTapFocus: (Float, Float) -> Unit,
    onLongPressLock: (Float, Float) -> Unit,
    onUnlockAeAf: () -> Unit,
    onVerticalEvDrag: (Double, Boolean) -> Unit,
    onRequestPermission: () -> Unit,
    onOpenAppSettings: () -> Unit,
    onRetryCamera: () -> Unit
) {
    val config = LocalConfiguration.current
    val isLandscape = config.screenWidthDp > config.screenHeightDp
    val view = LocalView.current
    val density = LocalDensity.current

    var showProfileSheet by remember { mutableStateOf(false) }
    var holdingJpeg by remember { mutableStateOf(false) }
    var shutterBlink by remember { mutableStateOf(false) }

    LaunchedEffect(state.shutterFlashId) {
        if (state.shutterFlashId > 0L) {
            shutterBlink = true
            delay(80L)
            shutterBlink = false
        }
    }

    fun hapticTick() {
        if (state.hapticsEnabled) view.performHapticFeedback(HapticFeedbackConstants.CLOCK_TICK)
    }

    val look = looks[state.profileIndex.coerceIn(0, looks.lastIndex)]
    val controlsEnabled = !state.capturing && state.timerRemaining == 0 && !state.intervalState.isRunning
    val canSelectLens = state.phase == CameraPhase.RUNNING && controlsEnabled
    val hasActiveProTools = state.peakingColor.isEnabled || state.zebraThreshold.isEnabled ||
        state.shadowWarning || state.histogramMode.isEnabled || state.electronicLevel ||
        state.compositionGuide != CompositionGuide.OFF ||
        state.exposureStrategy != ExposureStrategy.STANDARD ||
        state.computationalMode != ComputationalMode.AUTO_BURST ||
        state.previewPipeline == PreviewPipelineMode.GPU_PROFILE ||
        state.intervalState.isRunning

    val viewfinderContent: @Composable (Modifier) -> Unit = { vfModifier ->
        Box(
            modifier = vfModifier
                .background(Color.Black)
                .clip(RoundedCornerShape(0.dp))
                .pointerInput(state.phase, state.mode, state.controls.locked, state.imageRect, controlsEnabled) {
                    if (state.phase != CameraPhase.RUNNING || !controlsEnabled) return@pointerInput
                    awaitEachGesture {
                        val down = awaitFirstDown(requireUnconsumed = false)
                        val rect = state.imageRect
                        if (rect.width() <= 0 || rect.height() <= 0) return@awaitEachGesture
                        val startX = down.position.x
                        val startY = down.position.y
                        val inside = startX >= rect.left && startX <= rect.right &&
                            startY >= rect.top && startY <= rect.bottom
                        if (!inside) return@awaitEachGesture

                        var draggingEv = false
                        var longPressed = false
                        val touchSlop = viewConfiguration.touchSlop
                        val evPixelsPerStop = with(density) { 95.dp.toPx() }.toDouble()
                        val downTime = android.os.SystemClock.uptimeMillis()

                        while (true) {
                            val event = awaitPointerEvent()
                            val change = event.changes.firstOrNull { it.id == down.id } ?: break
                            val dx = change.position.x - startX
                            val dy = change.position.y - startY
                            val elapsed = android.os.SystemClock.uptimeMillis() - downTime

                            if (!draggingEv && !longPressed && abs(dy) > touchSlop && abs(dy) >= abs(dx) * 0.8f &&
                                state.mode == CameraMode.AUTO && !state.controls.locked &&
                                state.activeRoute?.evRange != null
                            ) {
                                draggingEv = true
                            }

                            if (!draggingEv && !longPressed && elapsed >= 450L &&
                                abs(dx) < touchSlop && abs(dy) < touchSlop
                            ) {
                                longPressed = true
                                if (state.hapticsEnabled) {
                                    view.performHapticFeedback(HapticFeedbackConstants.LONG_PRESS)
                                }
                                onLongPressLock(startX, startY)
                            }

                            if (!change.pressed) {
                                if (draggingEv) {
                                    onVerticalEvDrag((-dy / evPixelsPerStop), true)
                                } else if (!longPressed && abs(dx) < touchSlop && abs(dy) < touchSlop) {
                                    hapticTick()
                                    onTapFocus(startX, startY)
                                }
                                break
                            }

                            if (draggingEv) {
                                change.consume()
                                onVerticalEvDrag((-dy / evPixelsPerStop), false)
                            }
                        }
                    }
                }
        ) {
            AndroidView(
                factory = { ctx ->
                    GpuViewfinderView(
                        context = ctx,
                        tables = tables,
                        onSurfaceReady = onSurfaceReady,
                        onImageRectChanged = onImageRectChanged,
                        onTelemetry = onTelemetry,
                        onGpuError = onGpuError
                    ).also(onViewfinderCreated)
                },
                update = { gv ->
                    gv.updateConfig(state.gpuConfig)
                },
                onRelease = { gv ->
                    onViewfinderReleased(gv)
                },
                modifier = Modifier.fillMaxSize()
            )

            if (state.phase == CameraPhase.RUNNING) {
                ViewfinderFrameAndGuides(
                    imageRect = state.imageRect,
                    guide = state.compositionGuide
                )
            }

            if (shutterBlink) {
                Box(Modifier.fillMaxSize().background(Color.Black.copy(alpha = 0.65f)))
            }

            if (state.electronicLevel && state.phase == CameraPhase.RUNNING) {
                ElectronicLevelOverlay(reading = state.levelReading)
            }

            if (state.phase == CameraPhase.RUNNING) {
                FocusReticleOverlay(event = state.focusReticle)
            }

            if (state.phase == CameraPhase.RUNNING) {
                TopHudOverlay(
                    aeafLocked = state.controls.locked,
                    isManual = state.mode == CameraMode.MANUAL,
                    previewPipeline = state.previewPipeline,
                    captureFormat = state.captureFormat,
                    look = look,
                    exposureStrategy = state.exposureStrategy,
                    autoOffsetEv = state.autoOffsetEv,
                    autoExposure = state.reading?.autoExposure,
                    intervalState = state.intervalState,
                    histogramMode = state.histogramMode,
                    telemetry = state.telemetry,
                    computationalMode = state.computationalMode,
                    burstFrameCount = state.burstFrameCount,
                    superResBadge = if (state.computationalMode != ComputationalMode.SINGLE_FRAME) {
                        state.superResZoom.badgeForFocalMm(state.activeRoute?.equiv())
                    } else "",
                    onOpenQuickTools = {
                        hapticTick()
                        onOpenQuickTools()
                    },
                    onUnlockAeAf = {
                        hapticTick()
                        onUnlockAeAf()
                    }
                )
            }

            // Floating EV drag HUD at bottom center of viewfinder
            state.evDragHud?.let { ev ->
                Text(
                    text = "EV %+.1f".format(ev),
                    style = CameraStyle.MonoDigit.copy(
                        fontSize = 14.sp,
                        fontWeight = FontWeight.Bold,
                        color = CameraStyle.Accent
                    ),
                    modifier = Modifier
                        .align(Alignment.BottomCenter)
                        .padding(bottom = 12.dp)
                        .clip(CircleShape)
                        .background(Color.Black.copy(alpha = 0.72f))
                        .padding(horizontal = 12.dp, vertical = 5.dp)
                )
            }

            // HOLD · JPEG instant last-shot comparator
            if (state.phase == CameraPhase.RUNNING && !state.intervalState.isRunning &&
                state.timerRemaining == 0 && state.lastReviewBitmap != null && state.lastReviewIsJpeg
            ) {
                HoldJpegOverlay(
                    reviewBitmap = state.lastReviewBitmap,
                    holding = holdingJpeg,
                    onHoldingChanged = { holdingJpeg = it }
                )
            }

            if (state.timerRemaining > 0) {
                SelfTimerCountdownOverlay(
                    remainingSeconds = state.timerRemaining,
                    onCancel = {
                        hapticTick()
                        onCancelTimer()
                    }
                )
            }

            CameraStatusBlocker(
                phase = state.phase,
                message = state.statusMessage,
                onRequestPermission = onRequestPermission,
                onOpenSettings = onOpenAppSettings,
                onRetry = onRetryCamera
            )
        }
    }

    val formatButton: @Composable () -> Unit = {
        Box(
            modifier = Modifier
                .height(28.dp)
                .clip(CircleShape)
                .background(Color.White.copy(alpha = 0.09f))
                .clickable(enabled = controlsEnabled) {
                    hapticTick()
                    onCycleFormat()
                }
                .padding(horizontal = 8.dp),
            contentAlignment = Alignment.Center
        ) {
            Text(
                text = if (isLandscape) state.captureFormat.shortLabel else state.captureFormat.label,
                fontSize = 11.sp,
                fontWeight = FontWeight.Bold,
                color = CameraStyle.Accent
            )
        }
    }

    val timerButton: @Composable () -> Unit = {
        Row(
            modifier = Modifier
                .defaultMinSize(minWidth = 32.dp, minHeight = 32.dp)
                .clip(CircleShape)
                .clickable(enabled = controlsEnabled) {
                    hapticTick()
                    onCycleTimer()
                }
                .padding(horizontal = 4.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(2.dp)
        ) {
            Icon(
                imageVector = PureRawIcons.Timer,
                contentDescription = "Self timer",
                tint = if (state.selfTimer != SelfTimerOption.OFF) CameraStyle.Accent else Color.White.copy(alpha = 0.85f),
                modifier = Modifier.size(19.dp)
            )
            if (state.selfTimer != SelfTimerOption.OFF) {
                Text(
                    text = state.selfTimer.label,
                    fontSize = 11.sp,
                    fontWeight = FontWeight.Bold,
                    color = CameraStyle.Accent
                )
            }
        }
    }

    val developingPill: @Composable () -> Unit = {
        if (state.processingCount > 0) {
            Row(
                modifier = Modifier
                    .height(24.dp)
                    .clip(CircleShape)
                    .background(Color.White.copy(alpha = 0.07f))
                    .padding(horizontal = 8.dp),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(5.dp)
            ) {
                CircularProgressIndicator(
                    modifier = Modifier.size(12.dp),
                    strokeWidth = 1.6.dp,
                    color = CameraStyle.Accent
                )
                if (!isLandscape) {
                    Text(
                        text = if (state.processingCount > 1) "Developing (${state.processingCount})" else "Developing",
                        fontSize = 10.sp,
                        fontWeight = FontWeight.SemiBold,
                        color = CameraStyle.Accent
                    )
                }
            }
        }
    }

    val quickToolsButton: @Composable () -> Unit = {
        Box(
            modifier = Modifier
                .size(34.dp)
                .clip(CircleShape)
                .background(if (hasActiveProTools) Color.White.copy(alpha = 0.09f) else Color.Transparent)
                .clickable { onOpenQuickTools() },
            contentAlignment = Alignment.Center
        ) {
            Icon(
                imageVector = PureRawIcons.Sliders,
                contentDescription = "Pro Tools",
                tint = if (hasActiveProTools) CameraStyle.Accent else Color.White.copy(alpha = 0.88f),
                modifier = Modifier.size(20.dp)
            )
        }
    }

    val settingsButton: @Composable () -> Unit = {
        Box(
            modifier = Modifier
                .size(34.dp)
                .clip(CircleShape)
                .clickable { onOpenSettings() },
            contentAlignment = Alignment.Center
        ) {
            Icon(
                imageVector = Icons.Default.Settings,
                contentDescription = "Settings",
                tint = Color.White.copy(alpha = 0.90f),
                modifier = Modifier.size(20.dp)
            )
        }
    }

    val lensCircleButton: @Composable (Route) -> Unit = { lens ->
        val active = state.activeRoute?.key == lens.key
        val label = lens.name(lens.focal ?: if (active) state.reading?.mm else null)
        Box(
            modifier = Modifier
                .size(38.dp)
                .clip(CircleShape)
                .background(if (active) Color.White.copy(alpha = 0.14f) else CameraStyle.SubtleWhite05)
                .then(
                    if (active) Modifier.border(1.2.dp, CameraStyle.Accent, CircleShape) else Modifier
                )
                .alpha(if (lens.effectiveRaw == null) 0.55f else 1f)
                .clickable(enabled = canSelectLens) {
                    if (!active) {
                        hapticTick()
                        onSelectLens(lens)
                    }
                },
            contentAlignment = Alignment.Center
        ) {
            Text(
                text = label,
                fontSize = 10.sp,
                fontWeight = FontWeight.Bold,
                color = if (active) CameraStyle.Accent else Color.White.copy(alpha = 0.85f),
                maxLines = 1
            )
        }
    }

    val thumbnailButton: @Composable () -> Unit = {
        Box(
            modifier = Modifier
                .size(46.dp)
                .clip(RoundedCornerShape(8.dp))
                .background(Color.White.copy(alpha = 0.06f))
                .border(0.8.dp, Color.White.copy(alpha = 0.22f), RoundedCornerShape(8.dp))
                .clickable(enabled = controlsEnabled) { onOpenGallery() },
            contentAlignment = Alignment.Center
        ) {
            val bmp = state.thumbnail
            if (bmp != null) {
                val imgBmp = remember(bmp) { bmp.asImageBitmap() }
                Image(
                    bitmap = imgBmp,
                    contentDescription = "Open capture library",
                    contentScale = ContentScale.Crop,
                    modifier = Modifier.fillMaxSize()
                )
            } else {
                Icon(
                    imageVector = PureRawIcons.PhotoStack,
                    contentDescription = "Open capture library",
                    tint = Color.White.copy(alpha = 0.65f),
                    modifier = Modifier.size(20.dp)
                )
            }
        }
    }

    val profileButton: @Composable () -> Unit = {
        Column(
            modifier = Modifier
                .clip(RoundedCornerShape(8.dp))
                .background(Color.White.copy(alpha = 0.06f))
                .clickable(enabled = controlsEnabled) { showProfileSheet = true }
                .padding(horizontal = 9.dp, vertical = 6.dp),
            horizontalAlignment = if (isLandscape) Alignment.CenterHorizontally else Alignment.End,
            verticalArrangement = Arrangement.spacedBy(2.dp)
        ) {
            Text(
                text = "${look.badge} · PROFILE",
                fontSize = 8.sp,
                fontWeight = FontWeight.Bold,
                color = Color.White.copy(alpha = 0.45f),
                maxLines = 1
            )
            Row(
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(4.dp)
            ) {
                Box(
                    modifier = Modifier
                        .size(6.dp)
                        .clip(CircleShape)
                        .background(
                            if (state.captureFormat.rendersJpeg) CameraStyle.Accent
                            else Color.White.copy(alpha = 0.35f)
                        )
                )
                Text(
                    text = look.title,
                    fontSize = 11.sp,
                    fontWeight = FontWeight.SemiBold,
                    color = if (state.captureFormat.rendersJpeg) Color.White else Color.White.copy(alpha = 0.55f),
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis
                )
            }
        }
    }

    val shutterButton: @Composable () -> Unit = {
        val activeStop = state.timerRemaining > 0 || state.intervalState.isRunning
        val enabledShutter = state.canShoot || activeStop
        Box(
            modifier = Modifier
                .size(68.dp)
                .clip(CircleShape)
                .border(2.5.dp, Color.White.copy(alpha = if (enabledShutter) 0.95f else 0.35f), CircleShape)
                .clickable {
                    if (enabledShutter && state.hapticsEnabled) {
                        view.performHapticFeedback(HapticFeedbackConstants.KEYBOARD_TAP)
                    }
                    onFireShutter()
                },
            contentAlignment = Alignment.Center
        ) {
            when {
                activeStop -> {
                    Box(
                        modifier = Modifier
                            .size(24.dp)
                            .clip(RoundedCornerShape(6.dp))
                            .background(if (state.intervalState.isRunning) CameraStyle.SevereRed else CameraStyle.Accent)
                    )
                }
                state.capturing -> {
                    CircularProgressIndicator(
                        modifier = Modifier.size(24.dp),
                        strokeWidth = 2.2.dp,
                        color = Color.White
                    )
                }
                else -> {
                    Box(
                        modifier = Modifier
                            .size(56.dp)
                            .clip(CircleShape)
                            .background(if (state.canShoot) Color.White else Color.Gray.copy(alpha = 0.55f))
                    )
                }
            }
        }
    }

    // Root background fills edge-to-edge; inner chrome stays inside safeDrawing insets (cutout + system bars).
    Box(
        modifier = Modifier
            .fillMaxSize()
            .background(CameraStyle.Panel)
            .windowInsetsPadding(WindowInsets.safeDrawing)
    ) {
        if (isLandscape) {
            // Exact iOS 3-column Landscape ergonomics (zero scrolling!)
            Row(modifier = Modifier.fillMaxSize()) {
                // Left rail (62dp): Format, Timer, Pro Tools, Developing, Spacer, Settings
                Column(
                    modifier = Modifier
                        .width(62.dp)
                        .fillMaxHeight()
                        .padding(vertical = 12.dp),
                    horizontalAlignment = Alignment.CenterHorizontally,
                    verticalArrangement = Arrangement.spacedBy(12.dp)
                ) {
                    formatButton()
                    timerButton()
                    quickToolsButton()
                    developingPill()
                    Spacer(Modifier.weight(1f))
                    settingsButton()
                }

                // Center: Viewfinder + ControlStrip beneath
                Column(modifier = Modifier.weight(1f).fillMaxHeight()) {
                    viewfinderContent(Modifier.weight(1f).fillMaxWidth())
                    state.activeRoute?.let { r ->
                        if (state.phase == CameraPhase.RUNNING) {
                            ControlStrip(
                                route = r,
                                reading = state.reading,
                                controls = state.controls,
                                mode = state.mode,
                                meteredProduct = state.meteredProduct,
                                hapticsEnabled = state.hapticsEnabled,
                                enabled = controlsEnabled,
                                onModeChange = onModeChange,
                                onMatchMeter = onMatchMeter,
                                onIsoChange = onIsoChange,
                                onShutterChange = onShutterChange,
                                onFocusChange = onFocusChange,
                                onAutofocus = onAutofocus,
                                onEvChange = onEvChange,
                                onKelvinChange = onKelvinChange,
                                onWbPresetChange = onWbPresetChange,
                                modifier = Modifier.padding(horizontal = 12.dp, vertical = 4.dp)
                            )
                        }
                    }
                }

                // Right rail (92dp): Profile, vertical Lenses, Shutter, Thumbnail
                Column(
                    modifier = Modifier
                        .width(92.dp)
                        .fillMaxHeight()
                        .padding(vertical = 10.dp),
                    horizontalAlignment = Alignment.CenterHorizontally
                ) {
                    profileButton()
                    Spacer(Modifier.weight(1f))
                    Column(
                        verticalArrangement = Arrangement.spacedBy(8.dp),
                        horizontalAlignment = Alignment.CenterHorizontally
                    ) {
                        state.visibleLenses.forEach { lensCircleButton(it) }
                    }
                    Spacer(Modifier.weight(1f))
                    shutterButton()
                    Spacer(Modifier.weight(1f))
                    thumbnailButton()
                }
            }
        } else {
            // Exact iOS 3-band Portrait layout
            Column(modifier = Modifier.fillMaxSize()) {
                // Top toolbar (44dp)
                Row(
                    modifier = Modifier
                        .fillMaxWidth()
                        .height(44.dp)
                        .padding(horizontal = 14.dp),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(10.dp)
                ) {
                    formatButton()
                    timerButton()
                    developingPill()
                    Spacer(Modifier.weight(1f))
                    quickToolsButton()
                    settingsButton()
                }

                // Viewfinder stage
                viewfinderContent(Modifier.weight(1f).fillMaxWidth())

                // Bottom control deck
                Column(
                    modifier = Modifier
                        .fillMaxWidth()
                        .padding(horizontal = 16.dp, vertical = 4.dp),
                    horizontalAlignment = Alignment.CenterHorizontally,
                    verticalArrangement = Arrangement.spacedBy(6.dp)
                ) {
                    if (state.visibleLenses.isNotEmpty()) {
                        Row(
                            horizontalArrangement = Arrangement.spacedBy(10.dp),
                            verticalAlignment = Alignment.CenterVertically,
                            modifier = Modifier.padding(top = 4.dp)
                        ) {
                            state.visibleLenses.forEach { lensCircleButton(it) }
                        }
                    }

                    state.activeRoute?.let { r ->
                        if (state.phase == CameraPhase.RUNNING) {
                            ControlStrip(
                                route = r,
                                reading = state.reading,
                                controls = state.controls,
                                mode = state.mode,
                                meteredProduct = state.meteredProduct,
                                hapticsEnabled = state.hapticsEnabled,
                                enabled = controlsEnabled,
                                onModeChange = onModeChange,
                                onMatchMeter = onMatchMeter,
                                onIsoChange = onIsoChange,
                                onShutterChange = onShutterChange,
                                onFocusChange = onFocusChange,
                                onAutofocus = onAutofocus,
                                onEvChange = onEvChange,
                                onKelvinChange = onKelvinChange,
                                onWbPresetChange = onWbPresetChange
                            )
                        }
                    }

                    val note = state.transientBanner
                    if (note.isNotBlank()) {
                        Text(
                            text = note,
                            fontSize = 11.sp,
                            color = Color.White.copy(alpha = 0.75f),
                            textAlign = TextAlign.Center,
                            maxLines = 2,
                            overflow = TextOverflow.Ellipsis
                        )
                    }

                    Box(
                        modifier = Modifier
                            .fillMaxWidth()
                            .padding(vertical = 6.dp)
                    ) {
                        Box(Modifier.align(Alignment.CenterStart)) { thumbnailButton() }
                        Box(Modifier.align(Alignment.Center)) { shutterButton() }
                        Box(Modifier.align(Alignment.CenterEnd)) { profileButton() }
                    }
                }
            }
        }
    }

    if (showProfileSheet) {
        ProfilePickerSheet(
            selectedIndex = state.profileIndex,
            onSelect = { idx ->
                hapticTick()
                onSelectProfile(idx)
                showProfileSheet = false
            },
            onDismiss = { showProfileSheet = false }
        )
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun ProfilePickerSheet(
    selectedIndex: Int,
    onSelect: (Int) -> Unit,
    onDismiss: () -> Unit
) {
    ModalBottomSheet(
        onDismissRequest = onDismiss,
        containerColor = CameraStyle.SheetBg,
        contentColor = Color.White,
        dragHandle = { BottomSheetDefaults.DragHandle(color = Color.White.copy(alpha = 0.25f)) }
    ) {
        Column(
            modifier = Modifier
                .fillMaxWidth()
                .verticalScroll(rememberScrollState())
                .padding(bottom = 28.dp)
        ) {
            SheetTopBar(title = "Colour Profiles", onDone = onDismiss)
            val grouped = looks.withIndex().groupBy { it.value.sectionTitle }
            for ((section, entries) in grouped) {
                SectionHeader(section)
                SectionCard {
                    entries.forEachIndexed { pos, (idx, item) ->
                        val active = idx == selectedIndex
                        Row(
                            modifier = Modifier
                                .fillMaxWidth()
                                .clickable { onSelect(idx) }
                                .padding(horizontal = 16.dp, vertical = 13.dp),
                            verticalAlignment = Alignment.CenterVertically
                        ) {
                            Text(
                                text = item.displayName,
                                fontSize = 14.sp,
                                fontWeight = if (active) FontWeight.SemiBold else FontWeight.Normal,
                                color = if (active) CameraStyle.Accent else Color.White,
                                modifier = Modifier.weight(1f)
                            )
                            if (active) {
                                Icon(
                                    imageVector = Icons.Default.Check,
                                    contentDescription = "Selected",
                                    tint = CameraStyle.Accent,
                                    modifier = Modifier.size(18.dp)
                                )
                            } else {
                                Text(
                                    text = item.family,
                                    style = CameraStyle.MonoDigit.copy(fontSize = 11.sp, color = CameraStyle.TertiaryText)
                                )
                            }
                        }
                        if (pos < entries.lastIndex) SectionDivider()
                    }
                }
            }
        }
    }
}
