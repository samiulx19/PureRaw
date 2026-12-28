package org.pureraw.camera.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import org.pureraw.camera.*
import kotlin.math.roundToInt

@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun SettingsScreen(
    state: PureRawUiState,
    onSetFormat: (CaptureFormat) -> Unit,
    onSetDestination: (StorageDestination) -> Unit,
    onSetExposureStrategy: (ExposureStrategy) -> Unit,
    onSetComputationalMode: (ComputationalMode) -> Unit,
    onSetBurstFrameCount: (BurstFrameCount) -> Unit,
    onSetZslEnabled: (Boolean) -> Unit,
    onSetProcessingBackend: (ProcessingBackend) -> Unit,
    onSetSuperResZoom: (SuperResZoom) -> Unit,
    onSetSaveBurstFrames: (Boolean) -> Unit,
    onSetUseColorMatrix: (Boolean) -> Unit,
    onSetAutoIsoLimit: (AutoIsoLimit) -> Unit,
    onSetAutoMinShutter: (AutoMinShutter) -> Unit,
    onSetSelfTimer: (SelfTimerOption) -> Unit,
    onSetHardwareShutter: (Boolean) -> Unit,
    onSetPreviewPipeline: (PreviewPipelineMode) -> Unit,
    onSetCompositionGuide: (CompositionGuide) -> Unit,
    onSetHistogramMode: (HistogramMode) -> Unit,
    onSetPeakingColor: (PeakingColor) -> Unit,
    onSetZebraThreshold: (ZebraThreshold) -> Unit,
    onSetElectronicLevel: (Boolean) -> Unit,
    onSetHaptics: (Boolean) -> Unit,
    onSetHideStatusBar: (Boolean) -> Unit,
    onSelectProfile: (Int) -> Unit,
    onSetTexture: (Int) -> Unit,
    onSetProfileTrim: (Int, Int) -> Unit,
    onSetLegacyRecipe: (Int, Int, Float) -> Unit,
    onResetProfile: (Int) -> Unit,
    onImportDng: () -> Unit,
    onSetLogJson: (Boolean) -> Unit,
    onSelectRoute: (Route) -> Unit,
    onExportCapabilities: () -> Unit,
    onExportCompatibilityJson: () -> Unit,
    onViewIntervalReport: () -> Unit,
    onDismiss: () -> Unit
) {
    var showDiagnostics by remember { mutableStateOf(false) }
    var showProfileSheet by remember { mutableStateOf(false) }
    var showRecipeTuning by remember { mutableStateOf(false) }

    val look = looks[state.profileIndex.coerceIn(0, looks.lastIndex)]

    ModalBottomSheet(
        onDismissRequest = onDismiss,
        containerColor = CameraStyle.SheetBg,
        contentColor = Color.White,
        dragHandle = { BottomSheetDefaults.DragHandle(color = Color.White.copy(alpha = 0.25f)) }
    ) {
        if (showDiagnostics) {
            DeveloperDiagnosticsPane(
                state = state,
                onSetLogJson = onSetLogJson,
                onSetSaveBurstFrames = onSetSaveBurstFrames,
                onSetUseColorMatrix = onSetUseColorMatrix,
                onSetSuperResZoom = onSetSuperResZoom,
                onSelectRoute = { r ->
                    onSelectRoute(r)
                    onDismiss()
                },
                onExportCapabilities = {
                    onExportCapabilities()
                    onDismiss()
                },
                onExportCompatibilityJson = {
                    onExportCompatibilityJson()
                    onDismiss()
                },
                onViewIntervalReport = onViewIntervalReport,
                onBack = { showDiagnostics = false },
                onDone = onDismiss
            )
        } else {
            Column(
                modifier = Modifier
                    .fillMaxWidth()
                    .verticalScroll(rememberScrollState())
                    .padding(bottom = 32.dp)
            ) {
                SheetTopBar(title = "Settings", onDone = onDismiss)

                // 1. CAPTURE
                SectionHeader("Capture")
                SectionCard {
                    SettingValueRow("Capture format", state.captureFormat.label, showChevron = false)
                    ChipRow(
                        options = CaptureFormat.entries.map { it.shortLabel },
                        selectedIndex = state.captureFormat.ordinal,
                        onSelect = { onSetFormat(CaptureFormat.entries[it]) }
                    )
                    SectionDivider()
                    SettingValueRow("Storage", state.destination.label, showChevron = false)
                    SegmentedRow(
                        options = StorageDestination.entries.map { it.label },
                        selectedIndex = state.destination.ordinal,
                        onSelect = { onSetDestination(StorageDestination.entries[it]) }
                    )
                    SectionDivider()
                    SettingValueRow("Computational capture", state.computationalMode.label, showChevron = false)
                    SegmentedRow(
                        options = ComputationalMode.entries.map { it.shortLabel },
                        selectedIndex = state.computationalMode.ordinal,
                        onSelect = { onSetComputationalMode(ComputationalMode.entries[it]) }
                    )
                    if (state.computationalMode != ComputationalMode.SINGLE_FRAME) {
                        SectionDivider()
                        SettingValueRow("Burst frame count", state.burstFrameCount.label, showChevron = false)
                        ChipRow(
                            options = BurstFrameCount.entries.map { it.shortLabel },
                            selectedIndex = state.burstFrameCount.ordinal,
                            onSelect = { onSetBurstFrameCount(BurstFrameCount.entries[it]) }
                        )
                        SectionDivider()
                        SettingSwitchRow(
                            title = "Zero shutter lag (Beta)",
                            subtitle = "Experimental RAW ring buffer; off by default for proven burst stability",
                            checked = state.zslEnabled,
                            onCheckedChange = onSetZslEnabled
                        )
                        SectionDivider()
                        SettingValueRow("Compute backend", state.processingBackend.label, showChevron = false)
                        SegmentedRow(
                            options = ProcessingBackend.entries.map { it.shortLabel },
                            selectedIndex = state.processingBackend.ordinal,
                            onSelect = { onSetProcessingBackend(ProcessingBackend.entries[it]) }
                        )
                    }
                    SectionDivider()
                    SettingValueRow("Auto exposure strategy", state.exposureStrategy.label, showChevron = false)
                    SegmentedRow(
                        options = ExposureStrategy.entries.map { it.shortLabel },
                        selectedIndex = state.exposureStrategy.ordinal,
                        enabled = state.activeRoute?.evRange != null,
                        onSelect = { onSetExposureStrategy(ExposureStrategy.entries[it]) }
                    )
                    SectionDivider()
                    val autoLimitsSupported = state.activeRoute?.manual() != false
                    val autoShutterLabel = if (state.autoMinShutter == AutoMinShutter.AUTO) {
                        val floor = AutoExposureSolver.focalAwareSlowestShutterNs(state.activeRoute?.equiv())
                        "Auto (${ShutterSpeedScale.formatNanos(floor)})"
                    } else state.autoMinShutter.label
                    SettingValueRow(
                        title = "Auto ISO ceiling",
                        value = if (autoLimitsSupported) state.autoIsoLimit.label else "Auto-only lens",
                        enabled = autoLimitsSupported,
                        showChevron = false
                    )
                    ChipRow(
                        options = AutoIsoLimit.entries.map { it.shortLabel },
                        selectedIndex = state.autoIsoLimit.ordinal,
                        enabled = autoLimitsSupported,
                        onSelect = { onSetAutoIsoLimit(AutoIsoLimit.entries[it]) }
                    )
                    SectionDivider()
                    SettingValueRow(
                        title = "Min Auto shutter",
                        value = if (autoLimitsSupported) autoShutterLabel else "Auto-only lens",
                        enabled = autoLimitsSupported,
                        showChevron = false
                    )
                    ChipRow(
                        options = AutoMinShutter.entries.map { it.shortLabel },
                        selectedIndex = state.autoMinShutter.ordinal,
                        enabled = autoLimitsSupported,
                        onSelect = { onSetAutoMinShutter(AutoMinShutter.entries[it]) }
                    )
                    SectionDivider()
                    SettingValueRow("Self-timer", state.selfTimer.label, showChevron = false)
                    SegmentedRow(
                        options = SelfTimerOption.entries.map { it.label },
                        selectedIndex = state.selfTimer.ordinal,
                        onSelect = { onSetSelfTimer(SelfTimerOption.entries[it]) }
                    )
                    SectionDivider()
                    SettingSwitchRow(
                        title = "Volume / hardware shutter",
                        checked = state.hardwareShutterEnabled,
                        onCheckedChange = onSetHardwareShutter
                    )
                }
                SectionFooter("Auto ISO and shutter limits apply in Auto mode only; Manual mode retains the full sensor range. JPEG and RAW+JPEG always capture genuine Bayer DNG and render through PureRAW's native pipeline.")

                // 2. DISPLAY & PREVIEW
                SectionHeader("Display & Preview")
                SectionCard {
                    SettingValueRow("Preview pipeline", state.previewPipeline.shortLabel, showChevron = false)
                    SegmentedRow(
                        options = PreviewPipelineMode.entries.map { it.shortLabel },
                        selectedIndex = state.previewPipeline.ordinal,
                        onSelect = { onSetPreviewPipeline(PreviewPipelineMode.entries[it]) }
                    )
                    SectionDivider()
                    SettingValueRow("Composition guide", state.compositionGuide.label, showChevron = false)
                    SegmentedRow(
                        options = CompositionGuide.entries.map { it.label },
                        selectedIndex = state.compositionGuide.ordinal,
                        onSelect = { onSetCompositionGuide(CompositionGuide.entries[it]) }
                    )
                    SectionDivider()
                    SettingValueRow("Histogram", state.histogramMode.label, showChevron = false)
                    SegmentedRow(
                        options = HistogramMode.entries.map { it.label },
                        selectedIndex = state.histogramMode.ordinal,
                        onSelect = { onSetHistogramMode(HistogramMode.entries[it]) }
                    )
                    SectionDivider()
                    SettingValueRow("Focus peaking", state.peakingColor.label, showChevron = false)
                    SegmentedRow(
                        options = PeakingColor.entries.map { it.label },
                        selectedIndex = state.peakingColor.ordinal,
                        onSelect = { onSetPeakingColor(PeakingColor.entries[it]) }
                    )
                    SectionDivider()
                    SettingValueRow("Exposure zebras", state.zebraThreshold.label, showChevron = false)
                    SegmentedRow(
                        options = ZebraThreshold.entries.map { it.label },
                        selectedIndex = state.zebraThreshold.ordinal,
                        onSelect = { onSetZebraThreshold(ZebraThreshold.entries[it]) }
                    )
                    SectionDivider()
                    SettingSwitchRow(
                        title = "Electronic level",
                        checked = state.electronicLevel,
                        onCheckedChange = onSetElectronicLevel,
                        enabled = state.levelAvailable
                    )
                    SectionDivider()
                    SettingSwitchRow(
                        title = "Haptic feedback",
                        checked = state.hapticsEnabled,
                        onCheckedChange = onSetHaptics
                    )
                    SectionDivider()
                    SettingSwitchRow(
                        title = "Hide status bar in camera",
                        checked = state.hideStatusBar,
                        onCheckedChange = onSetHideStatusBar
                    )
                }
                SectionFooter("GPU preview estimates the selected look from live camera video. After capture, hold JPEG in the viewfinder to compare the finished rendering.")

                // 3. PROCESSING
                SectionHeader("Processing")
                SectionCard {
                    SettingValueRow(
                        title = "Colour profile",
                        value = look.displayName,
                        accentValue = true,
                        onClick = { showProfileSheet = true }
                    )
                    SectionDivider()
                    SettingValueRow("Texture & Noise", textures[state.textureIndex], showChevron = false)
                    SegmentedRow(
                        options = listOf("Organic", "Unfiltered", "Low-Light"),
                        selectedIndex = state.textureIndex,
                        onSelect = onSetTexture
                    )
                    SectionDivider()
                    DisclosureRow(
                        title = if (look.legacy) "Recipe customization (Engine 1.0)" else "Render brightness (JPEG only)",
                        expanded = showRecipeTuning,
                        onToggle = { showRecipeTuning = !showRecipeTuning }
                    ) {
                        SettingSliderRow(
                            title = "Render brightness",
                            valueText = "%+.2f EV".format(state.profileTrimSteps / 20f),
                            value = state.profileTrimSteps.toFloat(),
                            valueRange = -40f..40f,
                            onValueChange = { onSetProfileTrim(state.profileIndex, it.roundToInt()) }
                        )
                        if (look.legacy) {
                            recipeLabels.forEachIndexed { idx, label ->
                                if (!(look.isMonochrome && idx in 1..2)) {
                                    val lo = when {
                                        idx == 1 -> -1f
                                        idx < 4 -> -0.5f
                                        else -> 0f
                                    }
                                    val hi = if (idx < 4) 0.5f else 1f
                                    val cur = state.legacyRecipe.getOrElse(idx) { 0f }
                                    SettingSliderRow(
                                        title = label,
                                        valueText = "%+.2f".format(cur),
                                        value = cur,
                                        valueRange = lo..hi,
                                        onValueChange = { onSetLegacyRecipe(state.profileIndex, idx, it) }
                                    )
                                }
                            }
                        } else {
                            Text(
                                text = "Sensor EV (viewfinder slider) changes captured RAW photons in original.dng. Render brightness adjusts only JPEG tone without altering original.dng.",
                                fontSize = 11.sp,
                                color = CameraStyle.SecondaryText,
                                modifier = Modifier.padding(horizontal = 16.dp, vertical = 6.dp)
                            )
                        }
                        SectionDivider()
                        SettingActionRow("Reset to ${look.displayName} defaults") {
                            onResetProfile(state.profileIndex)
                        }
                    }
                    SectionDivider()
                    SettingActionRow(
                        title = "Import DNG & Render ${look.displayName}",
                        trailing = "≤ 48 MiB",
                        onClick = {
                            onDismiss()
                            onImportDng()
                        }
                    )
                }
                SectionFooter("${textures[state.textureIndex]}: ${textureDescriptions[state.textureIndex]}")

                // 4. DEVELOPER DIAGNOSTICS (cleanly separated from normal photographic UI)
                SectionHeader("Developer")
                SectionCard {
                    SettingValueRow(
                        title = "Developer Diagnostics",
                        value = "Routes & Telemetry",
                        onClick = { showDiagnostics = true }
                    )
                    SectionDivider()
                    SettingActionRow(
                        title = "Export Camera Compatibility Report",
                        trailing = "JSON",
                        onClick = {
                            onExportCompatibilityJson()
                            onDismiss()
                        }
                    )
                }
                SectionFooter("Camera Compatibility Report exports device model, Android version, camera IDs, RAW/ZSL support, and rejected lenses with zero photos taken (no images, GPS, or serial numbers).")

                // 5. ABOUT
                SectionHeader("About")
                SectionCard {
                    SettingValueRow("PureRAW", "v${BuildConfig.VERSION_NAME} (${BuildConfig.VERSION_CODE})", showChevron = false)
                    SectionDivider()
                    SettingValueRow("Native Engine", "PureRAW G7 (Exp.) / G6 (Vulkan)", showChevron = false)
                    SectionDivider()
                    SettingValueRow("Vulkan Compute", state.vulkanGpuSummary, showChevron = false)
                    SectionDivider()
                    SettingValueRow("Active profile", look.displayName, showChevron = false)
                    SectionDivider()
                    SettingValueRow("Local captures", state.libraryCount.toString(), showChevron = false)
                    SectionDivider()
                    SettingValueRow("Rear optical routes", state.visibleLenses.size.toString(), showChevron = false)
                }
            }
        }
    }

    if (showProfileSheet) {
        ProfilePickerSheet(
            selectedIndex = state.profileIndex,
            onSelect = { idx ->
                onSelectProfile(idx)
                showProfileSheet = false
            },
            onDismiss = { showProfileSheet = false }
        )
    }
}

@Composable
private fun DeveloperDiagnosticsPane(
    state: PureRawUiState,
    onSetLogJson: (Boolean) -> Unit,
    onSetSaveBurstFrames: (Boolean) -> Unit,
    onSetUseColorMatrix: (Boolean) -> Unit,
    onSetSuperResZoom: (SuperResZoom) -> Unit,
    onSelectRoute: (Route) -> Unit,
    onExportCapabilities: () -> Unit,
    onExportCompatibilityJson: () -> Unit,
    onViewIntervalReport: () -> Unit,
    onBack: () -> Unit,
    onDone: () -> Unit
) {
    var perfExpanded by remember { mutableStateOf(true) }
    var capsExpanded by remember { mutableStateOf(false) }
    var routesExpanded by remember { mutableStateOf(false) }

    Column(
        modifier = Modifier
            .fillMaxWidth()
            .verticalScroll(rememberScrollState())
            .padding(bottom = 32.dp)
    ) {
        SheetTopBar(
            title = "Developer Diagnostics",
            leadingLabel = "Settings",
            onLeading = onBack,
            onDone = onDone
        )

        SectionHeader("Capture Logging")
        SectionCard {
            SettingSwitchRow(
                title = "Log capture JSON diagnostics",
                checked = state.logCaptureJson,
                onCheckedChange = onSetLogJson
            )
            SectionDivider()
            SettingSwitchRow(
                title = "Save constituent burst frames",
                subtitle = "Bounded diagnostic copy (≤ 8 raw frames) included in ZIP export",
                checked = state.saveBurstFrames,
                onCheckedChange = onSetSaveBurstFrames
            )
            SectionDivider()
            SettingValueRow(
                title = "Color calibration matrix",
                value = if (state.useColorMatrix) "ColorMatrix (Per-Lens)" else "ForwardMatrix (Default)",
                showChevron = false
            )
            SegmentedRow(
                options = listOf("ForwardMatrix", "ColorMatrix"),
                selectedIndex = if (state.useColorMatrix) 1 else 0,
                onSelect = { onSetUseColorMatrix(it == 1) }
            )
            SectionDivider()
            SettingValueRow("Vulkan Compute", state.vulkanGpuSummary, showChevron = false)
            SectionDivider()
            SettingValueRow("RAW decoder", "Native C++ Bayer DNG", showChevron = false)
            SectionDivider()
            SettingValueRow("Working space", "Linear Rec.2020 (33³ LUT)", showChevron = false)
        }

        SectionHeader("Experimental")
        SectionCard {
            SettingValueRow(
                title = "Super-Res Zoom (Exp.)",
                value = if (state.computationalMode == ComputationalMode.SINGLE_FRAME) "Needs Burst" else state.superResZoom.label,
                accentValue = state.superResZoom.isActive && state.computationalMode != ComputationalMode.SINGLE_FRAME,
                enabled = state.computationalMode != ComputationalMode.SINGLE_FRAME,
                showChevron = false
            )
            SegmentedRow(
                options = SuperResZoom.entries.map { it.shortLabel },
                selectedIndex = state.superResZoom.ordinal,
                enabled = state.computationalMode != ComputationalMode.SINGLE_FRAME,
                onSelect = { onSetSuperResZoom(SuperResZoom.entries[it]) }
            )
        }
        SectionFooter("Experimental 2× crop multi-frame RAW super-resolution. Disabled by default; primary PureRAW photography targets native sensor resolution.")

        SectionHeader("Telemetry & Capabilities")
        SectionCard {
            DisclosureRow(
                title = "Performance diagnostics (measured)",
                expanded = perfExpanded,
                onToggle = { perfExpanded = !perfExpanded }
            ) {
                val p = state.perf
                SettingValueRow("Preview pipeline", state.previewPipeline.label, showChevron = false)
                SectionDivider()
                SettingValueRow("Preview FPS", if (p.previewFps > 0f) "%.1f fps".format(p.previewFps) else "—", showChevron = false)
                SectionDivider()
                SettingValueRow("FBO analysis", if (p.analysisMs > 0f) "%.2f ms".format(p.analysisMs) else "—", showChevron = false)
                SectionDivider()
                SettingValueRow("Capture latency", p.lastCaptureLatencyMs?.let { "$it ms" } ?: "—", showChevron = false)
                SectionDivider()
                SettingValueRow("Last JPEG render", p.lastRenderDurationMs?.let { "$it ms" } ?: "—", showChevron = false)
                SectionDivider()
                SettingValueRow("Processing queue", p.processingQueueDepth.toString(), showChevron = false)
                SectionDivider()
                SettingValueRow("Thermal state", p.thermalStateLabel, showChevron = false)
                SectionDivider()
                SettingValueRow("Available storage", p.availableStorageBytes?.let { formatBytes(it) } ?: "—", showChevron = false)
                SectionDivider()
                SettingValueRow("Failure count", p.failureCount.toString(), showChevron = false)
                state.telemetry?.let { t ->
                    SectionDivider()
                    SettingValueRow(
                        "Preview p50 / mean",
                        "%.0f%% / %.0f%%".format(t.p50Luma * 100, t.meanLuma * 100),
                        showChevron = false
                    )
                    SectionDivider()
                    SettingValueRow(
                        "Preview shadow / HL",
                        "%.1f%% / %.1f%%".format(t.shadowFraction * 100, t.highlightFraction * 100),
                        showChevron = false
                    )
                }
            }

            state.activeRoute?.let { r ->
                SectionDivider()
                DisclosureRow(
                    title = "Lens capabilities · ${r.lensTitle} (${r.name()})",
                    expanded = capsExpanded,
                    onToggle = { capsExpanded = !capsExpanded }
                ) {
                    SettingValueRow("Route ID", listOfNotNull(r.openId, r.targetPhysicalId ?: r.physical).joinToString(" → "), showChevron = false)
                    SectionDivider()
                    SettingValueRow(
                        "Routing strategy",
                        r.zoomRatio?.let { "${r.strategy.displayLabel} (%.2fx)".format(it) } ?: r.strategy.displayLabel,
                        showChevron = false
                    )
                    SectionDivider()
                    SettingValueRow(
                        "RAW stream",
                        r.effectiveRaw?.let { "${it.width} × ${it.height}" }
                            ?: "Unavailable (${r.rawSupportReason ?: "unsupported"})",
                        showChevron = false
                    )
                    SectionDivider()
                    SettingValueRow("Preview stream", "${r.preview.width} × ${r.preview.height}", showChevron = false)
                    SectionDivider()
                    SettingValueRow("ISO range", r.isoRange?.let { "${it.lower} – ${it.upper}" } ?: "—", showChevron = false)
                    SectionDivider()
                    SettingValueRow(
                        "Exposure range",
                        r.exposureRangeNs?.let { "${ShutterSpeedScale.formatNanos(it.lower)} – ${ShutterSpeedScale.formatNanos(it.upper)}" } ?: "—",
                        showChevron = false
                    )
                    SectionDivider()
                    SettingValueRow("Manual sensor", if (r.manual()) "Supported" else "Auto only", showChevron = false)
                    SectionDivider()
                    SettingValueRow(
                        "Post-RAW boost",
                        r.postRawBoostRange?.let { "${it.lower}% – ${it.upper}% (${if (r.supportsPostRawBoostControl) "ctrl" else "ro"})" } ?: "—",
                        showChevron = false
                    )
                    SectionDivider()
                    val syncLabel = when (r.syncMaxLatency) {
                        android.hardware.camera2.CameraCharacteristics.SYNC_MAX_LATENCY_PER_FRAME_CONTROL -> "Per-frame (0)"
                        android.hardware.camera2.CameraCharacteristics.SYNC_MAX_LATENCY_UNKNOWN -> "Unknown (-1)"
                        else -> "${r.syncMaxLatency} frames"
                    }
                    SettingValueRow("Sync latency", syncLabel, showChevron = false)
                    SectionDivider()
                    SettingValueRow("Manual focus", if (r.focus()) "Supported" else "Unavailable", showChevron = false)
                    SectionDivider()
                    val wbModeText = when {
                        r.supportsKelvinViaGains -> "Sensor-Calibrated Kelvin (CCM)"
                        r.supportsCctApi36 -> "API 36 Kelvin CCT (diag)"
                        else -> "AWB presets (${r.whiteModes.size})"
                    }
                    SettingValueRow("White balance", wbModeText, showChevron = false)
                }
            }

            if (state.allRoutes.isNotEmpty()) {
                SectionDivider()
                DisclosureRow(
                    title = "Lens routes (${state.allRoutes.size} public Camera2 routes)",
                    expanded = routesExpanded,
                    onToggle = { routesExpanded = !routesExpanded }
                ) {
                    state.allRoutes.forEachIndexed { i, candidate ->
                        val active = state.activeRoute?.key == candidate.key
                        val rawTag = if (candidate.effectiveRaw != null) "RAW" else "Preview"
                        SettingValueRow(
                            title = "${candidate.name()} · $rawTag · ${candidate.strategy.displayLabel}",
                            value = candidate.key,
                            accentValue = active,
                            onClick = { onSelectRoute(candidate) }
                        )
                        if (i < state.allRoutes.lastIndex) SectionDivider()
                    }
                }
            }
        }
        SectionFooter("Visit each physical lens before exporting capabilities so every route's open/configure telemetry is recorded.")

        SectionHeader("Exports & Reports")
        SectionCard {
            SettingActionRow(
                title = "Export Camera Compatibility Report",
                trailing = "JSON",
                onClick = onExportCompatibilityJson
            )
            SectionDivider()
            SettingActionRow(
                title = "Export diagnostic logs & capabilities",
                trailing = if (state.diagnosticLogCount > 0) "ZIP · ${state.diagnosticLogCount}" else "ZIP",
                onClick = onExportCapabilities
            )
            if (state.hasIntervalReport) {
                SectionDivider()
                SettingActionRow("View last interval report", onClick = onViewIntervalReport)
            }
        }
        SectionFooter("Standalone JSON reports camera hierarchy, routes, RAW/ZSL support, and rejected lenses with zero photos. ZIP adds persistent capture/session logs (excludes private image data).")
    }
}

private fun formatBytes(bytes: Long): String {
    val gb = bytes / (1024.0 * 1024.0 * 1024.0)
    return if (gb >= 1.0) "%.1f GB".format(gb) else "%.0f MB".format(bytes / (1024.0 * 1024.0))
}
