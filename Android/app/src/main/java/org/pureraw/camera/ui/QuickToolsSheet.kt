package org.pureraw.camera.ui

import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import org.pureraw.camera.*
import kotlin.math.roundToInt

@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun QuickToolsSheet(
    state: PureRawUiState,
    onSetPeakingColor: (PeakingColor) -> Unit,
    onSetPeakingSensitivity: (Int) -> Unit,
    onSetZebraThreshold: (ZebraThreshold) -> Unit,
    onSetShadowWarning: (Boolean) -> Unit,
    onSetHistogramMode: (HistogramMode) -> Unit,
    onSetCompositionGuide: (CompositionGuide) -> Unit,
    onSetElectronicLevel: (Boolean) -> Unit,
    onSetSelfTimer: (SelfTimerOption) -> Unit,
    onSetExposureStrategy: (ExposureStrategy) -> Unit,
    onSetComputationalMode: (ComputationalMode) -> Unit,
    onSetBurstFrameCount: (BurstFrameCount) -> Unit,
    onSetZslEnabled: (Boolean) -> Unit,
    onSetProcessingBackend: (ProcessingBackend) -> Unit,
    onSetAutoIsoLimit: (AutoIsoLimit) -> Unit,
    onSetAutoMinShutter: (AutoMinShutter) -> Unit,
    onSetPreviewPipeline: (PreviewPipelineMode) -> Unit,
    onStartIntervalometer: (IntervalometerConfig) -> Unit,
    onStopIntervalometer: () -> Unit,
    onShareIntervalReport: () -> Unit,
    onDismiss: () -> Unit
) {
    val frameLimitChoices = remember { listOf("5" to 5, "10" to 10, "20" to 20, "50" to 50, "∞" to null) }
    val delayChoices = remember { listOf(0, 3, 5, 10) }

    var intervalSeconds by remember { mutableIntStateOf(state.intervalConfig.intervalSeconds.coerceIn(2, 60)) }
    var frameLimitIndex by remember {
        mutableIntStateOf(
            frameLimitChoices.indexOfFirst { it.second == state.intervalConfig.frameLimit }.takeIf { it >= 0 } ?: 1
        )
    }
    var delayIndex by remember {
        mutableIntStateOf(
            delayChoices.indexOf(state.intervalConfig.initialDelaySeconds).takeIf { it >= 0 } ?: 0
        )
    }
    var lockAeAf by remember { mutableStateOf(state.intervalConfig.lockAEAF) }
    var astroExpanded by remember { mutableStateOf(false) }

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
            SheetTopBar(title = "Pro Tools", onDone = onDismiss)

            // 1. Focus Peaking
            SectionHeader("Focus Peaking")
            SectionCard {
                SegmentedRow(
                    options = PeakingColor.entries.map { it.label },
                    selectedIndex = state.peakingColor.ordinal,
                    onSelect = { onSetPeakingColor(PeakingColor.entries[it]) }
                )
                if (state.peakingColor.isEnabled) {
                    SectionDivider()
                    SettingSliderRow(
                        title = "Sensitivity",
                        valueText = "${state.peakingSensitivity * 10}%",
                        value = state.peakingSensitivity.toFloat(),
                        valueRange = 1f..10f,
                        steps = 8,
                        onValueChange = { onSetPeakingSensitivity(it.roundToInt()) }
                    )
                }
            }
            SectionFooter("Estimated focus aid based on preview luminance edges, not direct measurement of optical focus. Never baked into saved photos.")

            // 2. Exposure Zebras
            SectionHeader("Exposure Zebras")
            SectionCard {
                SegmentedRow(
                    options = ZebraThreshold.entries.map { it.label },
                    selectedIndex = state.zebraThreshold.ordinal,
                    onSelect = { onSetZebraThreshold(ZebraThreshold.entries[it]) }
                )
                SectionDivider()
                SettingSwitchRow(
                    title = "Shadow warning (≤ 3% preview luma)",
                    checked = state.shadowWarning,
                    onCheckedChange = onSetShadowWarning
                )
            }
            SectionFooter("Preview-based warnings reflect display-referred preview brightness, not exact Bayer RAW highlight headroom.")

            // 3. Guides & Telemetry
            SectionHeader("Guides & Telemetry")
            SectionCard {
                SettingValueRow(title = "Histogram", value = state.histogramMode.label, showChevron = false)
                SegmentedRow(
                    options = HistogramMode.entries.map { it.label },
                    selectedIndex = state.histogramMode.ordinal,
                    onSelect = { onSetHistogramMode(HistogramMode.entries[it]) }
                )
                SectionDivider()
                SettingValueRow(title = "Composition guide", value = state.compositionGuide.label, showChevron = false)
                SegmentedRow(
                    options = CompositionGuide.entries.map { it.label },
                    selectedIndex = state.compositionGuide.ordinal,
                    onSelect = { onSetCompositionGuide(CompositionGuide.entries[it]) }
                )
                SectionDivider()
                SettingSwitchRow(
                    title = "Electronic level",
                    checked = state.electronicLevel,
                    onCheckedChange = onSetElectronicLevel,
                    enabled = state.levelAvailable,
                    subtitle = if (state.levelAvailable) null else "Gravity sensor unavailable"
                )
                SectionDivider()
                SettingValueRow(title = "Self-timer", value = state.selfTimer.label, showChevron = false)
                SegmentedRow(
                    options = SelfTimerOption.entries.map { it.label },
                    selectedIndex = state.selfTimer.ordinal,
                    onSelect = { onSetSelfTimer(SelfTimerOption.entries[it]) }
                )
            }

            // 4. Exposure & Preview Reliability
            SectionHeader("Exposure & Preview Reliability")
            SectionCard {
                SettingValueRow(title = "Auto exposure strategy", value = state.exposureStrategy.label, showChevron = false)
                SegmentedRow(
                    options = ExposureStrategy.entries.map { it.shortLabel },
                    selectedIndex = state.exposureStrategy.ordinal,
                    enabled = state.activeRoute?.evRange != null,
                    onSelect = { onSetExposureStrategy(ExposureStrategy.entries[it]) }
                )
                SectionDivider()
                SettingValueRow(title = "Computational capture", value = state.computationalMode.label, showChevron = false)
                SegmentedRow(
                    options = ComputationalMode.entries.map { it.shortLabel },
                    selectedIndex = state.computationalMode.ordinal,
                    onSelect = { onSetComputationalMode(ComputationalMode.entries[it]) }
                )
                if (state.computationalMode != ComputationalMode.SINGLE_FRAME) {
                    SectionDivider()
                    SettingValueRow(title = "Burst frame count", value = state.burstFrameCount.label, showChevron = false)
                    ChipRow(
                        options = BurstFrameCount.entries.map { it.shortLabel },
                        selectedIndex = state.burstFrameCount.ordinal,
                        onSelect = { onSetBurstFrameCount(BurstFrameCount.entries[it]) }
                    )
                    SectionDivider()
                    SettingSwitchRow(
                        title = "Zero shutter lag (Beta)",
                        checked = state.zslEnabled,
                        onCheckedChange = onSetZslEnabled
                    )
                    SectionDivider()
                    SettingValueRow(
                        title = "Compute backend",
                        value = state.processingBackend.label,
                        showChevron = false
                    )
                    SegmentedRow(
                        options = ProcessingBackend.entries.map { it.shortLabel },
                        selectedIndex = state.processingBackend.ordinal,
                        onSelect = { onSetProcessingBackend(ProcessingBackend.entries[it]) }
                    )
                }
                SectionDivider()
                val autoLimitsSupported = state.activeRoute?.manual() != false
                val autoShutterLabel = if (state.autoMinShutter == AutoMinShutter.AUTO) {
                    val floor = AutoExposureSolver.focalAwareSlowestShutterNs(state.activeRoute?.equiv())
                    "Auto (${ShutterSpeedScale.formatNanos(floor)})"
                } else state.autoMinShutter.label
                SettingValueRow(
                    title = "Auto ISO ceiling",
                    value = if (autoLimitsSupported) state.autoIsoLimit.label else "Auto-only",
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
                    value = if (autoLimitsSupported) autoShutterLabel else "Auto-only",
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
                SettingValueRow(title = "Preview pipeline", value = state.previewPipeline.shortLabel, showChevron = false)
                SegmentedRow(
                    options = PreviewPipelineMode.entries.map { it.shortLabel },
                    selectedIndex = state.previewPipeline.ordinal,
                    onSelect = { onSetPreviewPipeline(PreviewPipelineMode.entries[it]) }
                )
            }
            SectionFooter("GPU preview applies the active 33³ LUT directly on OpenGL ES from the live ISP camera stream. RAW monitors neutral preview. Live ISP video cannot show clipped sensor headroom.")

            // 5. Intervalometer & Astrophotography
            SectionHeader("Intervalometer & Astrophotography")
            SectionCard {
                if (state.intervalState.isRunning) {
                    SettingValueRow(title = "Captured frames", value = state.intervalState.capturedFrames.toString(), showChevron = false)
                    SectionDivider()
                    SettingValueRow(title = "Effective interval", value = "%.1fs".format(state.intervalState.effectiveInterval), showChevron = false)
                    SectionDivider()
                    SettingActionRow(
                        title = "Stop intervalometer",
                        destructive = true,
                        onClick = {
                            onStopIntervalometer()
                            onDismiss()
                        }
                    )
                } else {
                    SettingStepperRow(
                        title = "Interval",
                        valueText = "${intervalSeconds}s",
                        onDecrement = { if (intervalSeconds > 2) intervalSeconds-- },
                        onIncrement = { if (intervalSeconds < 60) intervalSeconds++ },
                        canDecrement = intervalSeconds > 2,
                        canIncrement = intervalSeconds < 60
                    )
                    SectionDivider()
                    SettingValueRow(title = "Frames", value = frameLimitChoices[frameLimitIndex].first, showChevron = false)
                    SegmentedRow(
                        options = frameLimitChoices.map { it.first },
                        selectedIndex = frameLimitIndex,
                        onSelect = { frameLimitIndex = it }
                    )
                    SectionDivider()
                    SettingValueRow(title = "Initial delay", value = "${delayChoices[delayIndex]}s", showChevron = false)
                    SegmentedRow(
                        options = delayChoices.map { "${it}s" },
                        selectedIndex = delayIndex,
                        onSelect = { delayIndex = it }
                    )
                    SectionDivider()
                    SettingSwitchRow(
                        title = "Lock AE/AF before series",
                        checked = lockAeAf,
                        onCheckedChange = { lockAeAf = it },
                        enabled = state.activeRoute?.supportsAeLock == true
                    )
                    SectionDivider()
                    SettingActionRow(
                        title = "Start Intervalometer (${state.captureFormat.label})",
                        enabled = state.canShoot && state.activeRoute != null,
                        onClick = {
                            onStartIntervalometer(
                                IntervalometerConfig(
                                    intervalSeconds = intervalSeconds,
                                    frameLimit = frameLimitChoices[frameLimitIndex].second,
                                    initialDelaySeconds = delayChoices[delayIndex],
                                    lockAEAF = lockAeAf && state.activeRoute?.supportsAeLock == true
                                )
                            )
                            onDismiss()
                        }
                    )
                }

                if (state.hasIntervalReport) {
                    SectionDivider()
                    SettingActionRow(
                        title = "Share last interval session JSON",
                        onClick = onShareIntervalReport
                    )
                }

                SectionDivider()
                DisclosureRow(
                    title = "Astrophotography guidance",
                    expanded = astroExpanded,
                    onToggle = { astroExpanded = !astroExpanded }
                ) {
                    Text(
                        text = "Mount your phone securely on a tripod, switch to MANUAL mode, dial Focus to ∞ using Focus Peaking on a bright star, and use RAW format with a 3–5s initial delay to avoid tripod shake. PureRAW uses only the lens's advertised hardware exposure limits and preserves every original Bayer DNG.",
                        fontSize = 12.sp,
                        lineHeight = 17.sp,
                        color = CameraStyle.SecondaryText,
                        modifier = Modifier.padding(horizontal = 16.dp, vertical = 12.dp)
                    )
                }
            }
        }
    }
}
