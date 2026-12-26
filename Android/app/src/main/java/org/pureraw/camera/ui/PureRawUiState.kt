package org.pureraw.camera.ui

import android.graphics.Bitmap
import android.graphics.Rect
import android.util.Size
import android.view.Surface
import org.pureraw.camera.*

internal data class PureRawUiState(
    val phase: CameraPhase = CameraPhase.CHECKING,
    val statusMessage: String = "",
    val transientBanner: String = "",
    val canShoot: Boolean = false,
    val capturing: Boolean = false,
    val processingCount: Int = 0,
    val activeRoute: Route? = null,
    val allRoutes: List<Route> = emptyList(),
    val visibleLenses: List<Route> = emptyList(),
    val reading: Reading? = null,
    val controls: Controls = Controls(),
    val mode: CameraMode = CameraMode.AUTO,
    val meteredProduct: Double? = null,
    val autoOffsetEv: Double = 0.0,
    val evDragHud: Double? = null,
    val focusReticle: FocusReticleEvent? = null,
    val shutterFlashId: Long = 0L,
    val imageRect: Rect = Rect(),
    val displayRotation: Int = Surface.ROTATION_0,

    // User preferences
    val captureFormat: CaptureFormat = CaptureFormat.RAW_AND_JPEG,
    val destination: StorageDestination = StorageDestination.PRIVATE,
    val selfTimer: SelfTimerOption = SelfTimerOption.OFF,
    val compositionGuide: CompositionGuide = CompositionGuide.OFF,
    val histogramMode: HistogramMode = HistogramMode.OFF,
    val peakingColor: PeakingColor = PeakingColor.OFF,
    val peakingSensitivity: Int = 5,
    val zebraThreshold: ZebraThreshold = ZebraThreshold.OFF,
    val shadowWarning: Boolean = false,
    val electronicLevel: Boolean = false,
    val levelAvailable: Boolean = false,
    val exposureStrategy: ExposureStrategy = ExposureStrategy.STANDARD,
    val computationalMode: ComputationalMode = ComputationalMode.AUTO_BURST,
    val burstFrameCount: BurstFrameCount = BurstFrameCount.AUTO,
    val zslEnabled: Boolean = false,
    val processingBackend: ProcessingBackend = ProcessingBackend.AUTO,
    val superResZoom: SuperResZoom = SuperResZoom.OFF,
    val saveBurstFrames: Boolean = false,
    val useColorMatrix: Boolean = false,
    val vulkanGpuSummary: String = "Probing…",
    val autoIsoLimit: AutoIsoLimit = AutoIsoLimit.ISO_3200,
    val autoMinShutter: AutoMinShutter = AutoMinShutter.AUTO,
    val previewPipeline: PreviewPipelineMode = PreviewPipelineMode.GPU_PROFILE,
    val hapticsEnabled: Boolean = true,
    val hardwareShutterEnabled: Boolean = true,
    val hideStatusBar: Boolean = false,
    val logCaptureJson: Boolean = true,
    val profileIndex: Int = 0,
    val textureIndex: Int = 0,
    val profileTrimSteps: Int = 0,
    val legacyRecipe: FloatArray = FloatArray(8),

    // Live sensors, telemetry & media
    val levelReading: LevelReading? = null,
    val telemetry: PreviewTelemetry? = null,
    val perf: PerformanceSnapshot = PerformanceSnapshot(),
    val thumbnail: Bitmap? = null,
    val lastReviewBitmap: Bitmap? = null,
    val lastReviewIsJpeg: Boolean = false,
    val library: List<CaptureRecord> = emptyList(),
    val libraryCount: Int = 0,
    val timerRemaining: Int = 0,
    val intervalConfig: IntervalometerConfig = IntervalometerConfig(),
    val intervalState: IntervalometerState = IntervalometerState(),
    val hasIntervalReport: Boolean = false,
    val diagnosticLogCount: Int = 0,
    val offlineWorkTitle: String? = null
) {
    val gpuConfig: GpuPreviewConfig
        get() = GpuPreviewConfig(
            mode = previewPipeline,
            format = captureFormat,
            lookIndex = profileIndex,
            trimEv = profileTrimSteps / 20f,
            exposurePreviewEv = if (mode == CameraMode.AUTO && reading?.autoExposure?.overrideActive == true) {
                reading.autoExposure.shortfallEv.coerceIn(-4.0, 0.0).toFloat()
            } else 0f,
            legacyRecipe = legacyRecipe,
            peakingColor = peakingColor,
            peakingSensitivity = peakingSensitivity / 10f,
            zebraThreshold = zebraThreshold,
            shadowWarning = shadowWarning,
            needsTelemetry = histogramMode.isEnabled ||
                (mode == CameraMode.AUTO && (exposureStrategy != ExposureStrategy.STANDARD || computationalMode != ComputationalMode.SINGLE_FRAME)),
            previewSize = activeRoute?.preview ?: Size(1440, 1080),
            sensorOrientation = activeRoute?.sensorOrientation ?: 90,
            displayRotation = displayRotation,
            zoomScale = if (computationalMode != ComputationalMode.SINGLE_FRAME) superResZoom.scale else 1f
        )
}
