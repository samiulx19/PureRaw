package org.pureraw.camera

import android.Manifest
import android.app.ActivityManager
import android.content.Intent
import android.content.pm.PackageManager
import android.content.res.Configuration
import android.graphics.Color as AndroidColor
import android.graphics.SurfaceTexture
import android.hardware.camera2.CameraCharacteristics as C
import android.hardware.camera2.CameraManager
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.os.PowerManager
import android.os.SystemClock
import android.provider.Settings
import android.view.HapticFeedbackConstants
import android.view.KeyEvent
import android.view.OrientationEventListener
import android.view.Surface
import android.view.WindowManager
import android.widget.Toast
import androidx.activity.ComponentActivity
import androidx.activity.SystemBarStyle
import androidx.activity.compose.BackHandler
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.core.content.FileProvider
import androidx.core.view.WindowCompat
import androidx.core.view.WindowInsetsCompat
import androidx.core.view.WindowInsetsControllerCompat
import org.json.JSONObject
import org.pureraw.camera.ui.*
import java.io.File
import java.util.concurrent.Executors
import kotlin.math.min
import kotlin.math.roundToInt
import kotlin.math.roundToLong

private enum class ActiveScreen { CAMERA, GALLERY, REVIEW }

internal class MainActivity : ComponentActivity() {
    val prefs by lazy { Prefs(getSharedPreferences("camera", MODE_PRIVATE)) }
    val tables by lazy { Tables(this) }
    val storage by lazy { Storage(this, tables) }
    val diagnosticsLog by lazy { CaptureDiagnosticsLog(File(filesDir, "diagnostics")) }
    private val loader = Executors.newSingleThreadExecutor { r -> Thread(r, "PureRAW-Loader") }
    private val ui = Handler(Looper.getMainLooper())

    private lateinit var processingQueue: ProcessingQueue
    private lateinit var camera: Camera
    private lateinit var levelMonitor: LevelMonitor
    private lateinit var gyroMonitor: GyroMotionMonitor
    private var orientationListener: OrientationEventListener? = null
    @Volatile private var sensorDisplayDeg: Int? = null
    private var viewfinder: GpuViewfinderView? = null
    private var pendingSurface: SurfaceTexture? = null

    private var uiState by mutableStateOf(PureRawUiState())
    private var activeScreen by mutableStateOf(ActiveScreen.CAMERA)
    private var reviewInitialIndex by mutableIntStateOf(0)
    private var showQuickTools by mutableStateOf(false)
    private var showSettings by mutableStateOf(false)
    private var intervalReportDialogText by mutableStateOf<String?>(null)
    private var pendingShareConfirm by mutableStateOf<ShareRequest?>(null)

    private data class ShareRequest(
        val title: String,
        val message: String,
        val confirmLabel: String,
        val action: () -> Unit
    )

    private var resumed = false
    private var discoveredOnce = false
    private var lastKnownOpticalCount = 0
    private var discoveryRetryCount = 0
    private val activePhysicalByOpen = mutableMapOf<String, String>()
    private var lastMeterMs = 0L
    private var evDragStartSteps: Int? = null
    private var lastEvDragSendMs = 0L

    // Timer & Intervalometer runtime state
    private var activeSeriesOptions: Options? = null
    private var activeIntervalCfg: IntervalometerConfig? = null
    private var seriesStartedAtMs = 0L
    private var seriesFrames = 0
    private var seriesPreviousShotMs = 0L
    private var seriesDueMs = 0L
    private var seriesRestoreLock = false

    private val clearBanner = Runnable { uiState = uiState.copy(transientBanner = "") }
    private val clearEvHud = Runnable {
        if (evDragStartSteps == null) uiState = uiState.copy(evDragHud = null)
    }

    private val requestCameraPerm = registerForActivityResult(ActivityResultContracts.RequestPermission()) { granted ->
        if (granted) startCameraIfReady()
        else updatePermissionPhase()
    }

    private val importDngLauncher = registerForActivityResult(ActivityResultContracts.OpenDocument()) { uri: Uri? ->
        if (uri != null) {
            val opts = prefs.options()
            runOfflineWork("Developing imported DNG…", { storage.importDng(uri, opts) }) { folder ->
                refreshLibraryAndThumbnail { list ->
                    val idx = list.indexOfFirst { it.folder == folder }.coerceAtLeast(0)
                    reviewInitialIndex = idx
                    activeScreen = ActiveScreen.REVIEW
                }
            }
        }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        enableEdgeToEdge(
            statusBarStyle = SystemBarStyle.dark(AndroidColor.TRANSPARENT),
            navigationBarStyle = SystemBarStyle.dark(AndroidColor.TRANSPARENT)
        )
        window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)

        levelMonitor = LevelMonitor(
            context = this,
            displayRotationProvider = { currentDisplayRotation() },
            onUpdate = { lr -> uiState = uiState.copy(levelReading = lr) },
            onSnapHaptic = { performHapticTick() }
        )

        gyroMonitor = GyroMotionMonitor(
            context = this,
            onAngularSpeed = { radPerSec ->
                if (::camera.isInitialized) camera.updateGyroMotion(radPerSec)
            }
        )

        orientationListener = object : OrientationEventListener(this) {
            override fun onOrientationChanged(orientation: Int) {
                sensorDisplayDeg = snapDeviceOrientationToDisplayDeg(
                    sensorDegrees = orientation,
                    previousDisplayDeg = sensorDisplayDeg,
                    fallbackDisplayDeg = currentDisplayRotation() * 90
                )
            }
        }

        processingQueue = ProcessingQueue(
            storage = storage,
            thermalLevel = { currentThermalStatus() },
            onQueueChanged = { snap ->
                if (::camera.isInitialized) camera.notifyQueueUpdated()
                runOnUiThread {
                    if (!isDestroyed) {
                        uiState = uiState.copy(
                            perf = uiState.perf.copy(
                                thermalStateLabel = thermalStateLabel(),
                                processingQueueDepth = snap.pendingCount
                            )
                        )
                    }
                }
            },
            onJobFinished = { folder, success, outcome, err ->
                val statusMsg = if (success) (outcome?.statusMessage ?: "Saved") else "Failed · ${err ?: "error"}"
                if (::camera.isInitialized) camera.recordCompletedRender(outcome?.renderMs, statusMsg)
                runOnUiThread {
                    if (!isDestroyed) {
                        if (!success) showTransient(statusMsg)
                        handleCaptureFinished(success, folder, outcome)
                    }
                }
            },
            diagnosticsLog = diagnosticsLog
        )

        val activityManager = getSystemService(ActivityManager::class.java)
        camera = Camera(
            manager = getSystemService(CameraManager::class.java),
            storage = storage,
            processingQueue = processingQueue,
            diagnosticsLog = diagnosticsLog,
            thermalLevel = { currentThermalStatus() },
            thermalStateLabel = { thermalStateLabel() },
            onStatus = { snap -> runOnUiThread { if (!isDestroyed) handleCameraStatus(snap) } },
            onDiscovered = { routes -> runOnUiThread { if (resumed && !isDestroyed) handleDiscovered(routes) } },
            onShared = { file -> runOnUiThread { if (resumed && !isDestroyed) shareFiles(listOf(file), "application/zip") } },
            onReadings = { r, v -> runOnUiThread { if (resumed && !isDestroyed && uiState.activeRoute?.key == r.key) handleReading(r, v) } },
            onProvisionalReady = { _, bmp ->
                runOnUiThread {
                    if (!isDestroyed) {
                        if (bmp != null) {
                            uiState = uiState.copy(thumbnail = bmp)
                        }
                        refreshLibraryAndThumbnail()
                    }
                }
            },
            onCaptured = { ok, folder, outcome -> runOnUiThread { if (!isDestroyed) handleCaptureFinished(ok, folder, outcome) } },
            onCaptureAccepted = {
                runOnUiThread {
                    if (!isDestroyed) {
                        uiState = uiState.copy(shutterFlashId = SystemClock.uptimeMillis())
                    }
                }
            },
            hasNativeMemoryHeadroom = { bytesPerFrame ->
                if (activityManager == null) true
                else runCatching {
                    val mi = ActivityManager.MemoryInfo()
                    activityManager.getMemoryInfo(mi)
                    val required = maxOf(bytesPerFrame * 4L, 384L * 1024L * 1024L)
                    !mi.lowMemory && mi.availMem >= required
                }.getOrDefault(true)
            }
        )

        syncPrefsToState()
        if (prefs.computationalMode == ComputationalMode.FORCE_HDR) {
            showTransient("Force HDR active · tap badge for Adaptive")
        }
        updatePermissionPhase()
        refreshLibraryAndThumbnail()
        processingQueue.recoverPendingJobs()
        loader.execute {
            val summary = runCatching {
                val obj = JSONObject(Native.probeVulkan())
                if (obj.optBoolean("available", false)) {
                    "${obj.optString("device", "Vulkan GPU")} (Vulkan)"
                } else {
                    "Unavailable (${obj.optString("reason", "CPU fallback")})"
                }
            }.getOrElse { "Unavailable (CPU fallback)" }
            runOnUiThread {
                if (!isDestroyed) uiState = uiState.copy(vulkanGpuSummary = summary)
            }
        }

        setContent {
            PureRawTheme {
                BackHandler(enabled = activeScreen != ActiveScreen.CAMERA) {
                    activeScreen = when (activeScreen) {
                        ActiveScreen.REVIEW -> ActiveScreen.GALLERY
                        ActiveScreen.GALLERY -> ActiveScreen.CAMERA
                        ActiveScreen.CAMERA -> ActiveScreen.CAMERA
                    }
                }

                LaunchedEffect(activeScreen) {
                    updateLevelMonitor()
                }

                Box(modifier = Modifier.fillMaxSize().background(CameraStyle.Panel)) {
                    when (activeScreen) {
                        ActiveScreen.CAMERA -> {
                            CameraScreen(
                                state = uiState,
                                tables = tables,
                                onViewfinderCreated = { vf ->
                                    viewfinder = vf
                                    if (resumed) vf.onResume()
                                },
                                onViewfinderReleased = { vf ->
                                    vf.onPause()
                                    val deadSt = vf.detachSurfaceTexture()
                                    if (pendingSurface === deadSt) pendingSurface = null
                                    if (viewfinder === vf) viewfinder = null
                                    camera.detachSurface(deadSt)
                                    vf.releaseGlResources()
                                },
                                onSurfaceReady = { st ->
                                    pendingSurface = st
                                    startCameraIfReady()
                                },
                                onImageRectChanged = { rect ->
                                    uiState = uiState.copy(imageRect = rect)
                                },
                                onTelemetry = { telemetry ->
                                    handleTelemetry(telemetry)
                                },
                                onGpuError = {
                                    prefs.previewPipeline = PreviewPipelineMode.STANDARD_ISP
                                    syncPrefsToState()
                                    showTransient("Switched to standard ISP preview")
                                },
                                onCycleFormat = {
                                    prefs.captureFormat = prefs.captureFormat.next()
                                    syncPrefsToState()
                                },
                                onCycleTimer = {
                                    prefs.selfTimer = prefs.selfTimer.next()
                                    syncPrefsToState()
                                },
                                onOpenQuickTools = { showQuickTools = true },
                                onOpenSettings = {
                                    uiState = uiState.copy(diagnosticLogCount = diagnosticsLog.entryCount())
                                    showSettings = true
                                },
                                onOpenGallery = {
                                    refreshLibraryAndThumbnail()
                                    activeScreen = ActiveScreen.GALLERY
                                },
                                onSelectLens = { selectRoute(it) },
                                onSelectProfile = { idx ->
                                    prefs.profileIndex = idx
                                    syncPrefsToState()
                                },
                                onFireShutter = { fireShutter() },
                                onCancelTimer = { cancelSequence("Cancelled") },
                                onModeChange = { switchMode(it) },
                                onMatchMeter = { matchManualToMeter() },
                                onIsoChange = { iso, done -> updateIso(iso, done) },
                                onShutterChange = { ns, done -> updateShutter(ns, done) },
                                onFocusChange = { dist, done -> updateFocus(dist, done) },
                                onAutofocus = { triggerAutofocus() },
                                onEvChange = { steps, done -> updateEv(steps, done) },
                                onKelvinChange = { k, done -> updateKelvin(k, done) },
                                onWbPresetChange = { wb -> updateWbPreset(wb) },
                                onTapFocus = { x, y -> handleFocusGesture(x, y, lock = false) },
                                onLongPressLock = { x, y -> handleFocusGesture(x, y, lock = true) },
                                onUnlockAeAf = { unlockAeAf() },
                                onVerticalEvDrag = { deltaEv, ended -> handleVerticalEvDrag(deltaEv, ended) },
                                onRequestPermission = { requestCameraPermission() },
                                onOpenAppSettings = { openAppSettings() },
                                onRetryCamera = { retryCamera() }
                            )
                        }

                        ActiveScreen.GALLERY -> {
                            GalleryScreen(
                                records = uiState.library,
                                onClose = { activeScreen = ActiveScreen.CAMERA },
                                onOpenRecord = { idx ->
                                    reviewInitialIndex = idx
                                    activeScreen = ActiveScreen.REVIEW
                                },
                                onShareJpegs = { folders -> confirmAndSharePhotos(folders, raw = false) },
                                onExportDiagnosticZip = { folders -> confirmAndExportZip(folders) },
                                onDeleteFolders = { folders -> deleteLocalFolders(folders) }
                            )
                        }

                        ActiveScreen.REVIEW -> {
                            ReviewScreen(
                                records = uiState.library,
                                initialIndex = reviewInitialIndex,
                                currentProfileIndex = uiState.profileIndex,
                                currentTextureIndex = uiState.textureIndex,
                                offlineBusy = uiState.offlineWorkTitle != null,
                                onBack = { activeScreen = ActiveScreen.GALLERY },
                                onShareJpeg = { folder, variant -> confirmAndSharePhotos(listOf(folder), raw = false, variant = variant) },
                                onShareDng = { folder, flat -> confirmAndSharePhotos(listOf(folder), raw = true, flat = flat) },
                                onShareFusedDng = { folder -> confirmAndSharePhotos(listOf(folder), raw = true, fusedDng = true) },
                                onExportDiagnosticZip = { folder -> confirmAndExportZip(listOf(folder)) },
                                onRenderRawPreview = { rec, done ->
                                    runOfflineWork("Rendering RAW preview…", {
                                        storage.develop(
                                            rec.folder,
                                            prefs.options(looks.lastIndex).copy(trim = 0f),
                                            rec.iso ?: 0,
                                            "preview",
                                            small = true
                                        )
                                    }) {
                                        refreshLibraryAndThumbnail()
                                        done()
                                    }
                                },
                                onDevelopVariants = { rec, indices, trimEv, texIdx, useFused, done ->
                                    val src = resolveDevelopSource(rec.folder, preferFused = useFused, savedBurstRecoveryEv = rec.burstRecoveryEv)
                                    val srcTag = if (src.isFusedLinearDng) "Fused DNG" else "Single RAW"
                                    runOfflineWork("Developing ${indices.size} look(s) ($srcTag)…", {
                                        val exif = ExifMeta(
                                            captureTimeMs = rec.timestampMs,
                                            iso = rec.iso,
                                            exposureNs = rec.exposureNs,
                                            aperture = rec.aperture,
                                            focalLengthMm = rec.focalMm,
                                            focalLength35mm = null
                                        )
                                        val capJson = runCatching {
                                            val capFile = File(rec.folder, "capture.json")
                                            if (capFile.isFile) JSONObject(capFile.readText()) else null
                                        }.getOrNull()
                                        val savedFaces = runCatching {
                                            val arr = capJson?.optJSONArray("detectedFaces")
                                            if (arr != null && arr.length() >= 4) {
                                                FloatArray(minOf(16, (arr.length() / 4) * 4)) { k -> arr.optDouble(k, 0.0).toFloat() }
                                            } else FloatArray(0)
                                        }.getOrElse { FloatArray(0) }
                                        val savedManualWb = capJson?.optJSONObject("whiteBalance")
                                            ?.optBoolean("bypassG7AutoIlluminant", false)
                                            ?: capJson?.optJSONObject("options")?.optBoolean("manualWb", false)
                                            ?: false
                                        indices.map { i ->
                                            val opt = prefs.options(i).copy(
                                                trim = trimEv,
                                                texture = texIdx,
                                                burstRecoveryEv = src.effectiveBurstRecoveryEv,
                                                superResScale = 1.0f,
                                                faceBoxes = savedFaces,
                                                manualWb = savedManualWb
                                            )
                                            val modeSuffix = if (!src.isFusedLinearDng && rec.hasFusedDng) "_1f" else ""
                                            val tag = "${opt.look.family}_${opt.look.title.replace(' ', '_')}${modeSuffix}_${System.currentTimeMillis().toString().takeLast(5)}"
                                            val info = storage.develop(
                                                rec.folder, opt, rec.iso ?: 0, tag,
                                                small = false, exif = exif, sourceDng = src.sourceFile
                                            )
                                            info.put("developSource", src.sourceFile.name)
                                            info.put("developFromFused", src.isFusedLinearDng)
                                            File(rec.folder, "$tag.json").writeText(info.toString(2))
                                            File(rec.folder, "$tag.jpg")
                                        }.lastOrNull()
                                    }) { newest ->
                                        refreshLibraryAndThumbnail()
                                        done(newest)
                                    }
                                },
                                onDeleteRecord = { rec ->
                                    deleteLocalFolders(listOf(rec.folder)) {
                                        if (uiState.library.isEmpty()) activeScreen = ActiveScreen.GALLERY
                                    }
                                }
                            )
                        }
                    }

                    if (showQuickTools) {
                        QuickToolsSheet(
                            state = uiState,
                            onSetPeakingColor = { prefs.peakingColor = it; syncPrefsToState() },
                            onSetPeakingSensitivity = { prefs.peakingSensitivity = it; syncPrefsToState() },
                            onSetZebraThreshold = { prefs.zebraThreshold = it; syncPrefsToState() },
                            onSetShadowWarning = { prefs.shadowWarning = it; syncPrefsToState() },
                            onSetHistogramMode = { prefs.histogramMode = it; syncPrefsToState() },
                            onSetCompositionGuide = { prefs.compositionGuide = it; syncPrefsToState() },
                            onSetElectronicLevel = {
                                prefs.electronicLevel = it
                                syncPrefsToState()
                                updateLevelMonitor()
                            },
                            onSetSelfTimer = { prefs.selfTimer = it; syncPrefsToState() },
                            onSetExposureStrategy = {
                                prefs.exposureStrategy = it
                                resetAutoOffset()
                                syncPrefsToState()
                            },
                            onSetComputationalMode = {
                                prefs.computationalMode = it
                                syncPrefsToState()
                            },
                            onSetBurstFrameCount = {
                                prefs.burstFrameCount = it
                                syncPrefsToState()
                            },
                            onSetZslEnabled = {
                                prefs.zslEnabled = it
                                syncPrefsToState()
                            },
                            onSetProcessingBackend = {
                                prefs.processingBackend = it
                                syncPrefsToState()
                            },
                            onSetAutoIsoLimit = {
                                prefs.autoIsoLimit = it
                                syncPrefsToState()
                            },
                            onSetAutoMinShutter = {
                                prefs.autoMinShutter = it
                                syncPrefsToState()
                            },
                            onSetPreviewPipeline = { prefs.previewPipeline = it; syncPrefsToState() },
                            onStartIntervalometer = { cfg -> startIntervalometer(cfg) },
                            onStopIntervalometer = { cancelSequence("Cancelled") },
                            onShareIntervalReport = {
                                val f = File(filesDir, "interval.json")
                                if (f.isFile) shareFiles(listOf(f), "application/json")
                            },
                            onDismiss = { showQuickTools = false }
                        )
                    }

                    if (showSettings) {
                        SettingsScreen(
                            state = uiState,
                            onSetFormat = { prefs.captureFormat = it; syncPrefsToState() },
                            onSetDestination = { prefs.destination = it; syncPrefsToState() },
                            onSetExposureStrategy = {
                                prefs.exposureStrategy = it
                                resetAutoOffset()
                                syncPrefsToState()
                            },
                            onSetComputationalMode = {
                                prefs.computationalMode = it
                                syncPrefsToState()
                            },
                            onSetBurstFrameCount = {
                                prefs.burstFrameCount = it
                                syncPrefsToState()
                            },
                            onSetZslEnabled = {
                                prefs.zslEnabled = it
                                syncPrefsToState()
                            },
                            onSetProcessingBackend = {
                                prefs.processingBackend = it
                                syncPrefsToState()
                            },
                            onSetSuperResZoom = {
                                prefs.superResZoom = it
                                syncPrefsToState()
                            },
                            onSetSaveBurstFrames = {
                                prefs.saveBurstFrames = it
                                syncPrefsToState()
                            },
                            onSetUseColorMatrix = {
                                prefs.useColorMatrix = it
                                syncPrefsToState()
                            },
                            onSetAutoIsoLimit = {
                                prefs.autoIsoLimit = it
                                syncPrefsToState()
                            },
                            onSetAutoMinShutter = {
                                prefs.autoMinShutter = it
                                syncPrefsToState()
                            },
                            onSetSelfTimer = { prefs.selfTimer = it; syncPrefsToState() },
                            onSetHardwareShutter = { prefs.hardwareShutterEnabled = it; syncPrefsToState() },
                            onSetPreviewPipeline = { prefs.previewPipeline = it; syncPrefsToState() },
                            onSetCompositionGuide = { prefs.compositionGuide = it; syncPrefsToState() },
                            onSetHistogramMode = { prefs.histogramMode = it; syncPrefsToState() },
                            onSetPeakingColor = { prefs.peakingColor = it; syncPrefsToState() },
                            onSetZebraThreshold = { prefs.zebraThreshold = it; syncPrefsToState() },
                            onSetElectronicLevel = {
                                prefs.electronicLevel = it
                                syncPrefsToState()
                                updateLevelMonitor()
                            },
                            onSetHaptics = {
                                prefs.hapticsEnabled = it
                                levelMonitor.hapticsEnabled = it
                                syncPrefsToState()
                            },
                            onSetHideStatusBar = {
                                prefs.hideStatusBar = it
                                applyStatusBarPreference()
                                syncPrefsToState()
                            },
                            onSelectProfile = { idx -> prefs.profileIndex = idx; syncPrefsToState() },
                            onSetTexture = { idx -> prefs.textureIndex = idx; syncPrefsToState() },
                            onSetProfileTrim = { pIdx, steps ->
                                prefs.setTrimSteps(pIdx, steps)
                                syncPrefsToState()
                            },
                            onSetLegacyRecipe = { pIdx, paramIdx, value ->
                                prefs.prefs.edit().putFloat("recipe.$pIdx.$paramIdx", value).apply()
                                syncPrefsToState()
                            },
                            onResetProfile = { pIdx ->
                                prefs.resetProfile(pIdx)
                                syncPrefsToState()
                            },
                            onImportDng = { importDngLauncher.launch(arrayOf("*/*")) },
                            onSetLogJson = { prefs.logCaptureJson = it; syncPrefsToState() },
                            onSelectRoute = { selectRoute(it) },
                            onExportCapabilities = { confirmAndExportZip(emptyList()) },
                            onExportCompatibilityJson = { confirmAndExportCompatibilityJson() },
                            onViewIntervalReport = {
                                val f = File(filesDir, "interval.json")
                                if (f.isFile) intervalReportDialogText = f.readText()
                            },
                            onDismiss = { showSettings = false }
                        )
                    }

                    // Offline work progress modal (import/re-develop/export verification)
                    uiState.offlineWorkTitle?.let { title ->
                        AlertDialog(
                            onDismissRequest = {},
                            containerColor = CameraStyle.CardBg,
                            titleContentColor = Color.White,
                            title = { Text(title, fontSize = 15.sp) },
                            text = {
                                Box(Modifier.fillMaxWidth().padding(vertical = 8.dp), contentAlignment = Alignment.Center) {
                                    CircularProgressIndicator(color = CameraStyle.Accent)
                                }
                            },
                            confirmButton = {},
                            dismissButton = {
                                TextButton(onClick = { Native.cancel(true) }) {
                                    Text("Cancel", color = CameraStyle.Accent)
                                }
                            }
                        )
                    }

                    // Privacy-conscious share confirmation
                    pendingShareConfirm?.let { req ->
                        AlertDialog(
                            onDismissRequest = { pendingShareConfirm = null },
                            containerColor = CameraStyle.CardBg,
                            titleContentColor = Color.White,
                            textContentColor = CameraStyle.SecondaryText,
                            title = { Text(req.title) },
                            text = { Text(req.message) },
                            confirmButton = {
                                TextButton(onClick = {
                                    pendingShareConfirm = null
                                    req.action()
                                }) { Text(req.confirmLabel, color = CameraStyle.Accent) }
                            },
                            dismissButton = {
                                TextButton(onClick = { pendingShareConfirm = null }) {
                                    Text("Cancel", color = Color.White)
                                }
                            }
                        )
                    }

                    intervalReportDialogText?.let { reportText ->
                        AlertDialog(
                            onDismissRequest = { intervalReportDialogText = null },
                            containerColor = CameraStyle.CardBg,
                            titleContentColor = Color.White,
                            title = { Text("Last Interval Report") },
                            text = {
                                Text(
                                    text = reportText,
                                    style = CameraStyle.MonoDigit.copy(fontSize = 11.sp, color = Color.White.copy(alpha = 0.85f)),
                                    modifier = Modifier
                                        .heightIn(max = 380.dp)
                                        .verticalScroll(rememberScrollState())
                                )
                            },
                            confirmButton = {
                                TextButton(onClick = { intervalReportDialogText = null }) {
                                    Text("Done", color = CameraStyle.Accent)
                                }
                            }
                        )
                    }
                }
            }
        }
    }

    private fun currentDisplayRotation(): Int {
        window?.decorView?.display?.rotation?.let { return it }
        return runCatching {
            @Suppress("DEPRECATION")
            if (Build.VERSION.SDK_INT >= 30) display?.rotation else windowManager.defaultDisplay?.rotation
        }.getOrNull() ?: Surface.ROTATION_0
    }

    private fun syncPrefsToState() {
        val pIdx = prefs.profileIndex
        val opts = prefs.options(pIdx)
        val thermalLabel = thermalStateLabel()
        uiState = uiState.copy(
            displayRotation = currentDisplayRotation(),
            captureFormat = prefs.captureFormat,
            destination = prefs.destination,
            selfTimer = prefs.selfTimer,
            compositionGuide = prefs.compositionGuide,
            histogramMode = prefs.histogramMode,
            peakingColor = prefs.peakingColor,
            peakingSensitivity = prefs.peakingSensitivity,
            zebraThreshold = prefs.zebraThreshold,
            shadowWarning = prefs.shadowWarning,
            electronicLevel = prefs.electronicLevel,
            levelAvailable = levelMonitor.isAvailable,
            exposureStrategy = prefs.exposureStrategy,
            computationalMode = prefs.computationalMode,
            burstFrameCount = prefs.burstFrameCount,
            zslEnabled = prefs.zslEnabled,
            processingBackend = prefs.processingBackend,
            superResZoom = prefs.superResZoom,
            saveBurstFrames = prefs.saveBurstFrames,
            useColorMatrix = prefs.useColorMatrix,
            autoIsoLimit = prefs.autoIsoLimit,
            autoMinShutter = prefs.autoMinShutter,
            previewPipeline = prefs.previewPipeline,
            hapticsEnabled = prefs.hapticsEnabled,
            hardwareShutterEnabled = prefs.hardwareShutterEnabled,
            hideStatusBar = prefs.hideStatusBar,
            logCaptureJson = prefs.logCaptureJson,
            profileIndex = pIdx,
            textureIndex = prefs.textureIndex,
            profileTrimSteps = prefs.trimSteps(pIdx),
            legacyRecipe = opts.recipe,
            hasIntervalReport = File(filesDir, "interval.json").isFile,
            perf = uiState.perf.copy(
                thermalStateLabel = thermalLabel,
                availableStorageBytes = filesDir.usableSpace
            )
        )
        camera.applyAutoLimits(prefs.autoExposureLimits())
        camera.applyComputationalSettings(prefs.computationalMode, prefs.burstFrameCount, prefs.zslEnabled)
    }

    private fun applyStatusBarPreference() {
        val controller = WindowCompat.getInsetsController(window, window.decorView)
        controller.systemBarsBehavior = WindowInsetsControllerCompat.BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE
        if (prefs.hideStatusBar) controller.hide(WindowInsetsCompat.Type.statusBars())
        else controller.show(WindowInsetsCompat.Type.statusBars())
    }

    private fun currentThermalStatus(): Int =
        getSystemService(PowerManager::class.java).currentThermalStatus

    private fun isThermalConstrained(): Boolean =
        currentThermalStatus() >= PowerManager.THERMAL_STATUS_MODERATE

    private fun thermalStateLabel(): String = when (getSystemService(PowerManager::class.java).currentThermalStatus) {
        PowerManager.THERMAL_STATUS_NONE -> "Nominal"
        PowerManager.THERMAL_STATUS_LIGHT -> "Light"
        PowerManager.THERMAL_STATUS_MODERATE -> "Moderate"
        PowerManager.THERMAL_STATUS_SEVERE -> "Severe"
        PowerManager.THERMAL_STATUS_CRITICAL -> "Critical"
        PowerManager.THERMAL_STATUS_EMERGENCY, PowerManager.THERMAL_STATUS_SHUTDOWN -> "Emergency"
        else -> "Nominal"
    }

    private fun performHapticTick() {
        if (prefs.hapticsEnabled) {
            window.decorView.performHapticFeedback(HapticFeedbackConstants.CLOCK_TICK)
        }
    }

    private fun showTransient(msg: String) {
        ui.removeCallbacks(clearBanner)
        uiState = uiState.copy(transientBanner = msg)
        if (msg.isNotBlank()) ui.postDelayed(clearBanner, 2800L)
    }

    private fun hasCameraPermission() =
        checkSelfPermission(Manifest.permission.CAMERA) == PackageManager.PERMISSION_GRANTED

    private fun updatePermissionPhase() {
        if (hasCameraPermission()) return
        val denied = prefs["asked"] == 1 && !shouldShowRequestPermissionRationale(Manifest.permission.CAMERA)
        uiState = uiState.copy(
            phase = if (denied) CameraPhase.DENIED else CameraPhase.NEEDS_PERMISSION,
            canShoot = false
        )
    }

    private fun requestCameraPermission() {
        prefs["asked"] = 1
        requestCameraPerm.launch(Manifest.permission.CAMERA)
    }

    private fun openAppSettings() {
        startActivity(Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, Uri.parse("package:$packageName")))
    }

    private fun retryCamera() {
        discoveredOnce = false
        startCameraIfReady()
    }

    private fun startCameraIfReady() {
        if (!hasCameraPermission()) {
            updatePermissionPhase()
            return
        }
        val st = pendingSurface ?: viewfinder?.surfaceTextureOrNull()
        if (!resumed || st == null || st.isReleased) return
        if (!discoveredOnce) {
            discoveredOnce = true
            camera.discover()
        } else {
            val active = uiState.activeRoute
            if (active != null) {
                camera.attachSurface(st)
            } else if (uiState.allRoutes.isNotEmpty()) {
                handleDiscovered(uiState.allRoutes)
            } else {
                camera.discover()
            }
        }
    }

    private fun handleCameraStatus(snap: CameraStatusSnapshot) {
        val banner = when {
            snap.message.contains("unavailable") && snap.message.contains("Preview only") -> "Bayer DNG unavailable on this lens."
            snap.message.endsWith("ISP preview") -> ""
            snap.phase == CameraPhase.CONFIGURING || snap.message.startsWith("Opening") -> ""
            else -> snap.message
        }
        if (banner.isNotBlank()) showTransient(banner)
        if (!snap.canShoot && !snap.capturing && uiState.intervalState.isRunning && snap.phase != CameraPhase.RUNNING) {
            cancelSequence("Interrupted")
        }
        uiState = uiState.copy(
            phase = snap.phase,
            statusMessage = snap.message,
            canShoot = snap.canShoot,
            capturing = snap.capturing,
            processingCount = snap.processingCount,
            perf = uiState.perf.copy(
                lastCaptureLatencyMs = snap.lastCaptureLatencyMs,
                lastRenderDurationMs = snap.lastRenderDurationMs,
                processingQueueDepth = snap.processingCount,
                thermalStateLabel = thermalStateLabel(),
                availableStorageBytes = filesDir.usableSpace,
                failureCount = snap.failureCount
            )
        )
    }

    private fun handleDiscovered(all: List<Route>) {
        activePhysicalByOpen.clear()
        val optical = opticalRoutes(all)
        if (optical.size >= lastKnownOpticalCount) {
            lastKnownOpticalCount = optical.size
            discoveryRetryCount = 0
        } else if (discoveryRetryCount == 0 && resumed) {
            discoveryRetryCount = 1
            diagnosticsLog.recordEvent(
                category = "discovery",
                message = "Optical lens count dropped from $lastKnownOpticalCount to ${optical.size}; scheduling retry",
                fields = JSONObject()
                    .put("previousCount", lastKnownOpticalCount)
                    .put("currentCount", optical.size)
                    .put("currentKeys", org.json.JSONArray(optical.map { "${it.key}:${it.name()}" }))
            )
            ui.postDelayed({
                if (resumed && !isDestroyed && uiState.visibleLenses.size < lastKnownOpticalCount) {
                    camera.discover()
                }
            }, 250L)
        }
        val savedKey = prefs.prefs.getString("lens", null)
        val candidate = all.find { it.key == savedKey }
            ?: optical.firstOrNull { it.effectiveRaw != null && it.manual() }
            ?: all.firstOrNull { it.effectiveRaw != null && it.strategy == RoutingStrategy.DIRECT_PHYSICAL }
            ?: all.firstOrNull { it.effectiveRaw != null }
            ?: all.firstOrNull()
        uiState = uiState.copy(allRoutes = all)
        if (candidate != null) selectRoute(candidate)
    }

    private fun rebuildVisibleLenses(current: Route, all: List<Route>): List<Route> =
        resolveVisibleRoutes(current, all, activePhysicalByOpen)

    private fun selectRoute(r: Route) {
        activePhysicalByOpen.remove(r.openId)
        val sp = prefs.prefs
        val key = r.key
        var ctl = Controls(
            wb = sp.getInt("$key.wb", 1).takeIf { it in r.whiteModes } ?: 1,
            kelvin = sp.getInt("$key.k", 0).takeIf { r.kelvinRange?.contains(it) == true }
        )
        val wantManual = r.manual() && prefs["$key.manual"] == 1
        if (wantManual) {
            ctl = ctl.copy(
                iso = r.isoRange!!.clamp(sp.getInt("$key.iso", 100)),
                ns = r.exposureRangeNs!!.clamp(sp.getLong("$key.ns", 10_000_000L))
            )
        }
        sp.edit().putString("lens", key).apply()
        val vis = rebuildVisibleLenses(r, uiState.allRoutes)
        diagnosticsLog.recordEvent(
            category = "lens",
            message = "Selected ${r.key} (${r.name()}), mode=${if (wantManual) "MANUAL" else "AUTO"}, visible=${vis.map { it.name() }}",
            fields = JSONObject()
                .put("selectedKey", r.key)
                .put("manualMode", wantManual)
                .put("manualSupported", r.manual())
                .put("visibleKeys", org.json.JSONArray(vis.map { "${it.key}:${it.name()}:manual=${it.manual()}" }))
        )
        uiState = uiState.copy(
            activeRoute = r,
            visibleLenses = vis,
            reading = null,
            meteredProduct = null,
            autoOffsetEv = 0.0,
            controls = ctl,
            mode = if (wantManual) CameraMode.MANUAL else CameraMode.AUTO,
            canShoot = false
        )
        val st = pendingSurface ?: viewfinder?.surfaceTextureOrNull()
        if (st != null) camera.open(r, st, ctl)
    }

    private fun handleReading(r: Route, v: Reading) {
        var metered = uiState.meteredProduct
        val effIso = v.effectiveIso ?: v.iso
        if (uiState.mode == CameraMode.AUTO && effIso != null && v.ns != null && effIso > 0 && v.ns > 0L) {
            metered = effIso * v.ns.toDouble()
        }
        var vis = uiState.visibleLenses
        if (r.strategy == RoutingStrategy.DIRECT_PHYSICAL && v.active != null && activePhysicalByOpen[r.openId] != v.active) {
            val prevActive = activePhysicalByOpen[r.openId]
            activePhysicalByOpen[r.openId] = v.active
            vis = rebuildVisibleLenses(r, uiState.allRoutes)
            diagnosticsLog.recordEvent(
                category = "lens",
                message = "Active physical ID on ${r.openId} changed: $prevActive -> ${v.active}; visible=${vis.map { it.name() }}",
                fields = JSONObject()
                    .put("openId", r.openId)
                    .put("previousActivePhysicalId", prevActive ?: JSONObject.NULL)
                    .put("activePhysicalId", v.active)
                    .put("mode", uiState.mode.name)
                    .put("visibleKeys", org.json.JSONArray(vis.map { "${it.key}:${it.name()}" }))
            )
        }
        uiState = uiState.copy(
            reading = v,
            meteredProduct = metered,
            visibleLenses = vis,
            perf = uiState.perf.copy(previewFps = if (uiState.perf.previewFps > 0f) uiState.perf.previewFps else v.fps)
        )
    }

    private fun handleTelemetry(t: PreviewTelemetry) {
        camera.updateTelemetry(t)
        val r = uiState.activeRoute
        val now = SystemClock.elapsedRealtime()
        var nextOffset = uiState.autoOffsetEv
        if (r != null && r.evRange != null && uiState.mode == CameraMode.AUTO &&
            !uiState.controls.locked && uiState.exposureStrategy != ExposureStrategy.STANDARD &&
            now - lastMeterMs >= 700L
        ) {
            lastMeterMs = now
            var computed = meter(uiState.exposureStrategy.ordinal, uiState.autoOffsetEv, t.p50Luma, t.highlightFraction)
            // Respect Auto ISO + Min Shutter ceiling: don't let Balanced RAW push positive EV
            // once the sensor has no ISO or shutter headroom left.
            if (computed > 0.0 && uiState.reading?.autoExposure?.atCeiling == true) {
                computed = minOf(computed, uiState.autoOffsetEv).coerceAtLeast(0.0)
            }
            if (computed != uiState.autoOffsetEv) {
                val range = r.evRange!!
                val oldStep = range.clamp(uiState.controls.ev + (uiState.autoOffsetEv / r.evStep).roundToInt())
                val newStep = range.clamp(uiState.controls.ev + (computed / r.evStep).roundToInt())
                nextOffset = computed
                if (oldStep != newStep) sendControls(uiState.controls, computed)
            }
        }
        uiState = uiState.copy(
            telemetry = t,
            autoOffsetEv = nextOffset,
            perf = uiState.perf.copy(
                previewFps = if (t.previewFps > 0f) t.previewFps else uiState.perf.previewFps,
                analysisMs = t.analysisMs
            )
        )
    }

    private fun sendControls(ctl: Controls = uiState.controls, autoOffset: Double = uiState.autoOffsetEv) {
        val r = uiState.activeRoute ?: return
        val stepOffset = if (r.evStep > 0) (autoOffset / r.evStep).roundToInt() else 0
        val effectiveEv = r.evRange?.clamp(ctl.ev + stepOffset) ?: 0
        camera.apply(ctl.copy(ev = effectiveEv))
    }

    private fun persistRouteControls(ctl: Controls) {
        val key = uiState.activeRoute?.key ?: return
        val edit = prefs.prefs.edit()
            .putInt("$key.manual", if (ctl.iso == null) 0 else 1)
            .putInt("$key.wb", ctl.wb)
            .putInt("$key.k", ctl.kelvin ?: 0)
        ctl.iso?.let { edit.putInt("$key.iso", it) }
        ctl.ns?.let { edit.putLong("$key.ns", it) }
        edit.apply()
    }

    private fun resetAutoOffset() {
        uiState = uiState.copy(autoOffsetEv = 0.0)
        sendControls(uiState.controls, 0.0)
    }

    private fun switchMode(target: CameraMode) {
        val r = uiState.activeRoute ?: return
        if (target == CameraMode.MANUAL && !r.manual()) {
            diagnosticsLog.recordEvent(
                category = "mode",
                message = "Manual mode rejected on ${r.key} (${r.name()}): manual()=false",
                fields = JSONObject()
                    .put("routeKey", r.key)
                    .put("visibleKeys", org.json.JSONArray(uiState.visibleLenses.map { "${it.key}:${it.name()}:manual=${it.manual()}" }))
            )
            showTransient("Manual exposure unavailable on this lens")
            return
        }
        val nextControls = if (target == CameraMode.MANUAL) {
            val dec = uiState.reading?.autoExposure?.takeIf { it.overrideActive }
            val seedIso = dec?.targetIso ?: uiState.reading?.effectiveIso ?: uiState.reading?.iso ?: 100
            val seedNs = dec?.targetShutterNs ?: uiState.reading?.ns ?: 10_000_000L
            val iso = r.isoRange!!.clamp(seedIso)
            val ns = r.exposureRangeNs!!.clamp(seedNs)
            Controls(iso = iso, ns = ns, wb = uiState.controls.wb, kelvin = uiState.controls.kelvin)
        } else {
            Controls(wb = uiState.controls.wb, kelvin = uiState.controls.kelvin)
        }
        diagnosticsLog.recordEvent(
            category = "mode",
            message = "Switched to ${target.name} on ${r.key} (${r.name()})",
            fields = JSONObject()
                .put("routeKey", r.key)
                .put("mode", target.name)
                .put("iso", nextControls.iso ?: JSONObject.NULL)
                .put("shutterNs", nextControls.ns ?: JSONObject.NULL)
                .put("visibleKeys", org.json.JSONArray(uiState.visibleLenses.map { "${it.key}:${it.name()}:manual=${it.manual()}" }))
        )
        uiState = uiState.copy(
            mode = target,
            controls = nextControls,
            autoOffsetEv = 0.0
        )
        persistRouteControls(nextControls)
        sendControls(nextControls, 0.0)
    }

    private fun matchManualToMeter() {
        val r = uiState.activeRoute ?: return
        val base = uiState.meteredProduct ?: return
        val curIso = uiState.controls.iso ?: return
        val time = r.exposureRangeNs!!.clamp((base / curIso).roundToLong())
        val iso = r.isoRange!!.clamp((base / time).roundToInt())
        val next = uiState.controls.copy(iso = iso, ns = time)
        uiState = uiState.copy(controls = next)
        persistRouteControls(next)
        sendControls(next)
    }

    private fun updateIso(iso: Int, done: Boolean) {
        val r = uiState.activeRoute ?: return
        val clamped = r.isoRange?.clamp(iso) ?: return
        val next = uiState.controls.copy(iso = clamped)
        uiState = uiState.copy(controls = next)
        sendControls(next)
        if (done) persistRouteControls(next)
    }

    private fun updateShutter(ns: Long, done: Boolean) {
        val r = uiState.activeRoute ?: return
        val clamped = r.exposureRangeNs?.clamp(ns) ?: return
        val next = uiState.controls.copy(ns = clamped)
        uiState = uiState.copy(controls = next)
        sendControls(next)
        if (done) persistRouteControls(next)
    }

    private fun updateFocus(diopters: Float?, done: Boolean) {
        val next = uiState.controls.copy(focus = diopters, locked = false, point = null)
        uiState = uiState.copy(controls = next)
        sendControls(next)
        if (done) persistRouteControls(next)
    }

    private fun triggerAutofocus() {
        val next = uiState.controls.copy(focus = null, locked = false, point = null)
        uiState = uiState.copy(controls = next)
        camera.triggerAutofocus()
    }

    private fun updateEv(steps: Int, done: Boolean) {
        val r = uiState.activeRoute ?: return
        val clamped = r.evRange?.clamp(steps) ?: 0
        val next = uiState.controls.copy(ev = clamped)
        uiState = uiState.copy(controls = next)
        sendControls(next)
        if (done) persistRouteControls(next)
    }

    private fun updateKelvin(kelvin: Int?, done: Boolean) {
        val r = uiState.activeRoute ?: return
        val clamped = kelvin?.let { r.kelvinRange?.clamp(it) }
        val next = uiState.controls.copy(kelvin = clamped, wb = if (clamped != null) 1 else uiState.controls.wb)
        uiState = uiState.copy(controls = next)
        sendControls(next)
        if (done) persistRouteControls(next)
    }

    private fun updateWbPreset(wb: Int) {
        val next = uiState.controls.copy(wb = wb, kelvin = null)
        uiState = uiState.copy(controls = next)
        persistRouteControls(next)
        sendControls(next)
    }

    private fun handleFocusGesture(viewX: Float, viewY: Float, lock: Boolean) {
        val r = uiState.activeRoute ?: return
        val rect = uiState.imageRect
        if (rect.width() <= 0 || rect.height() <= 0) return
        val nx = ((viewX - rect.left) / rect.width().toFloat()).coerceIn(0f, 1f)
        val ny = ((viewY - rect.top) / rect.height().toFloat()).coerceIn(0f, 1f)
        val rotDeg = currentDisplayRotation() * 90
        val (a, b) = when ((r.sensorOrientation - rotDeg + 360) % 360) {
            90 -> ny to (1f - nx)
            180 -> (1f - nx) to (1f - ny)
            270 -> (1f - ny) to nx
            else -> nx to ny
        }
        val area = r.parent[C.SENSOR_INFO_ACTIVE_ARRAY_SIZE]
        val sensorPoint = if (area != null) {
            val previewRatio = r.preview.width.toFloat() / r.preview.height
            val sensorAspect = area.width().toFloat() / area.height()
            (0.5f + (a - 0.5f) * min(1f, previewRatio / sensorAspect)) to
                (0.5f + (b - 0.5f) * min(1f, sensorAspect / previewRatio))
        } else a to b

        val shouldLock = lock && (r.supportsAeLock || r.supportsAutoFocus)
        val next = uiState.controls.copy(
            focus = null,
            locked = shouldLock,
            point = if (r.supportsTapFocus) sensorPoint else null
        )
        uiState = uiState.copy(
            controls = next,
            focusReticle = FocusReticleEvent(viewX, viewY, isLock = shouldLock)
        )
        if (!r.supportsTapFocus && !shouldLock) showTransient("Point metering unavailable on this lens")
        sendControls(next)
    }

    private fun unlockAeAf() {
        val next = uiState.controls.copy(locked = false, point = null)
        uiState = uiState.copy(controls = next)
        sendControls(next)
    }

    private fun handleVerticalEvDrag(deltaEv: Double, ended: Boolean) {
        val r = uiState.activeRoute ?: return
        val range = r.evRange ?: return
        if (r.evStep <= 0.0) return
        val start = evDragStartSteps ?: uiState.controls.ev.also { evDragStartSteps = it }
        val targetSteps = range.clamp(start + (deltaEv / r.evStep).roundToInt())
        val targetEv = targetSteps * r.evStep
        uiState = uiState.copy(evDragHud = targetEv)
        val now = SystemClock.uptimeMillis()
        if (ended || (targetSteps != uiState.controls.ev && now - lastEvDragSendMs >= 90L)) {
            lastEvDragSendMs = now
            val next = uiState.controls.copy(ev = targetSteps)
            uiState = uiState.copy(controls = next)
            sendControls(next)
        }
        if (ended) {
            evDragStartSteps = null
            ui.removeCallbacks(clearEvHud)
            ui.postDelayed(clearEvHud, 800L)
        }
    }

    // MARK: - Shutter, Self-Timer & Intervalometer

    private fun fireShutter() {
        if (uiState.timerRemaining > 0 || uiState.intervalState.isRunning) {
            cancelSequence("Cancelled")
            return
        }
        if (!uiState.canShoot) {
            val r = uiState.activeRoute
            val (code, banner) = when {
                uiState.capturing -> "ui_capture_in_flight" to "Capture in progress…"
                uiState.phase != CameraPhase.RUNNING -> "ui_phase_${uiState.phase.name.lowercase()}" to "Camera still configuring · try again"
                r == null -> "ui_no_route" to "No lens ready"
                r.effectiveRaw == null -> "ui_no_raw_stream" to "RAW unavailable on this lens"
                uiState.processingCount >= processingQueue.maxDepth() -> "ui_queue_full" to "Processing queue full · wait a moment"
                else -> "ui_not_ready" to "Camera not ready · try again"
            }
            val now = SystemClock.elapsedRealtime()
            val rec = CaptureLifecycleRecord(
                captureId = CaptureIdGenerator.next(),
                sessionGeneration = -1,
                openCameraId = r?.openId ?: "none",
                physicalCameraId = r?.physical,
                routeKey = r?.key ?: "none",
                focalLengthMm = r?.focal,
                equivFocalMm = r?.equiv()?.roundToInt(),
                mode = uiState.mode.name,
                computationalMode = uiState.computationalMode.name,
                captureFormat = uiState.captureFormat.shortLabel,
                startedElapsedMs = now
            ).apply {
                requestedIso = uiState.controls.iso
                requestedShutterNs = uiState.controls.ns
                zslEnabled = uiState.zslEnabled
                queueDepthAtStart = uiState.processingCount
                failureReason = code
                totalMs = 0L
                transition(CaptureState.REJECTED, code, now)
            }
            diagnosticsLog.recordCapture(rec, "terminal")
            showTransient(banner)
            return
        }
        val delaySec = prefs.selfTimer.seconds
        val opts = prefs.options()
        if (delaySec > 0) {
            activeSeriesOptions = opts
            activeIntervalCfg = null
            seriesDueMs = SystemClock.elapsedRealtime() + delaySec * 1000L
            seriesTick.run()
        } else {
            triggerSingleCapture(opts, frame = 1)
        }
    }

    private fun startIntervalometer(cfg: IntervalometerConfig) {
        if (!uiState.canShoot) {
            showTransient("RAW capture unavailable on this lens")
            return
        }
        activeIntervalCfg = cfg
        seriesFrames = 0
        seriesStartedAtMs = System.currentTimeMillis()
        seriesRestoreLock = cfg.lockAEAF && !uiState.controls.locked && uiState.activeRoute?.supportsAeLock == true
        if (seriesRestoreLock) {
            val locked = uiState.controls.copy(locked = true)
            uiState = uiState.copy(controls = locked)
            sendControls(locked)
        }
        activeSeriesOptions = prefs.options().copy(series = seriesStartedAtMs.toString())
        val initialMs = maxOf(cfg.initialDelaySeconds * 1000L, if (seriesRestoreLock) 700L else 0L)
        seriesDueMs = SystemClock.elapsedRealtime() + initialMs
        uiState = uiState.copy(
            intervalConfig = cfg,
            intervalState = IntervalometerState(
                isRunning = true,
                initialDelayRemaining = cfg.initialDelaySeconds,
                capturedFrames = 0,
                targetFrames = cfg.frameLimit,
                requestedInterval = cfg.intervalSeconds.toDouble(),
                effectiveInterval = cfg.intervalSeconds.toDouble()
            )
        )
        seriesTick.run()
    }

    private val seriesTick = object : Runnable {
        override fun run() {
            val opts = activeSeriesOptions ?: return
            val cfg = activeIntervalCfg
            val left = seriesDueMs - SystemClock.elapsedRealtime()
            if (left > 0L) {
                val sec = ((left + 999L) / 1000L).toInt()
                if (cfg == null) {
                    uiState = uiState.copy(timerRemaining = sec)
                } else {
                    uiState = uiState.copy(
                        intervalState = uiState.intervalState.copy(
                            initialDelayRemaining = if (seriesFrames == 0) sec else 0
                        )
                    )
                }
                ui.postDelayed(this, min(500L, left))
                return
            }

            if (cfg == null) {
                uiState = uiState.copy(timerRemaining = 0)
                activeSeriesOptions = null
                triggerSingleCapture(opts, frame = 1)
                return
            }

            // Safety guards for intervalometer
            if (!resumed || !uiState.canShoot || filesDir.usableSpace < 200L * 1024 * 1024 ||
                getSystemService(PowerManager::class.java).currentThermalStatus >= PowerManager.THERMAL_STATUS_CRITICAL
            ) {
                cancelSequence("Stopped · check camera, heat & storage")
                return
            }

            uiState = uiState.copy(intervalState = uiState.intervalState.copy(initialDelayRemaining = 0))
            seriesPreviousShotMs = SystemClock.elapsedRealtime()
            triggerSingleCapture(opts, frame = seriesFrames + 1)
        }
    }

    private fun captureRotationDegrees(): Int =
        sensorDisplayDeg ?: (currentDisplayRotation() * 90)

    private fun triggerSingleCapture(opts: Options, frame: Int) {
        // Shutter flash fires in onCaptureAccepted only after Camera accepts the capture,
        // ensuring rejected shutter attempts never mimic an accepted capture.
        camera.capture(captureRotationDegrees(), opts.copy(frame = frame))
    }

    private fun handleCaptureFinished(ok: Boolean, folder: File?, outcome: FinishOutcome?) {
        if (outcome?.reviewBitmap != null) {
            uiState = uiState.copy(
                thumbnail = outcome.reviewBitmap,
                lastReviewBitmap = outcome.reviewBitmap,
                lastReviewIsJpeg = outcome.jpegRendered
            )
        }
        if (folder != null) refreshLibraryAndThumbnail()

        val cfg = activeIntervalCfg
        if (cfg != null && activeSeriesOptions != null) {
            if (ok) {
                seriesFrames++
                val cycleSec = (SystemClock.elapsedRealtime() - seriesPreviousShotMs) / 1000.0
                val eff = maxOf(cfg.intervalSeconds.toDouble(), cycleSec)
                uiState = uiState.copy(
                    intervalState = uiState.intervalState.copy(
                        capturedFrames = seriesFrames,
                        effectiveInterval = eff
                    )
                )
                if (cfg.frameLimit != null && seriesFrames >= cfg.frameLimit) {
                    cancelSequence("Completed")
                } else {
                    seriesDueMs = seriesPreviousShotMs + cfg.intervalSeconds * 1000L
                    ui.post(seriesTick)
                }
            } else {
                cancelSequence("Capture error")
            }
        }
    }

    private fun cancelSequence(reason: String) {
        val opts = activeSeriesOptions
        val cfg = activeIntervalCfg
        activeSeriesOptions = null
        activeIntervalCfg = null
        ui.removeCallbacks(seriesTick)
        if (seriesRestoreLock) {
            seriesRestoreLock = false
            val unlocked = uiState.controls.copy(locked = false)
            uiState = uiState.copy(controls = unlocked)
            sendControls(unlocked)
        }
        if (cfg != null && opts != null) {
            val report = opts.json()
                .put("completed", seriesFrames)
                .put("stop", reason)
                .put("requestedIntervalSeconds", cfg.intervalSeconds)
                .put("effectiveIntervalSeconds", uiState.intervalState.effectiveInterval)
                .put("durationMs", System.currentTimeMillis() - seriesStartedAtMs)
            loader.execute {
                runCatching { File(filesDir, "interval.json").writeText(report.toString(2)) }
                runOnUiThread { uiState = uiState.copy(hasIntervalReport = true) }
            }
        }
        uiState = uiState.copy(timerRemaining = 0, intervalState = IntervalometerState())
        if (reason.isNotBlank()) showTransient(reason)
    }

    // MARK: - Library, Offline Work & Sharing

    private fun refreshLibraryAndThumbnail(onLoaded: ((List<CaptureRecord>) -> Unit)? = null) {
        loader.execute {
            val list = storage.loadLibrary()
            val latestFile = list.firstOrNull()?.primaryImageFile
            val thumb = latestFile?.let { decodeSampledBitmap(it, 1080) }
            runOnUiThread {
                if (!isDestroyed) {
                    uiState = uiState.copy(
                        library = list,
                        libraryCount = list.size,
                        thumbnail = thumb ?: uiState.thumbnail,
                        lastReviewBitmap = if (thumb != null && latestFile?.name == "PureRAW.jpg") thumb else uiState.lastReviewBitmap,
                        lastReviewIsJpeg = if (thumb != null) latestFile?.name == "PureRAW.jpg" else uiState.lastReviewIsJpeg
                    )
                    onLoaded?.invoke(list)
                }
            }
        }
    }

    private fun <T> runOfflineWork(title: String, block: () -> T, onSuccess: (T) -> Unit) {
        if (uiState.offlineWorkTitle != null) return
        uiState = uiState.copy(offlineWorkTitle = title)
        Native.cancel(false)
        loader.execute {
            val res = runCatching { block() }
            runOnUiThread {
                uiState = uiState.copy(offlineWorkTitle = null)
                if (!isDestroyed) {
                    res.onSuccess(onSuccess).onFailure {
                        Toast.makeText(this, it.message ?: "Operation failed", Toast.LENGTH_LONG).show()
                    }
                }
            }
        }
    }

    private fun confirmAndSharePhotos(
        folders: List<File>,
        raw: Boolean,
        variant: File? = null,
        flat: Boolean = false,
        fusedDng: Boolean = false
    ) {
        val kind = when {
            fusedDng -> "Fused Linear DNG"
            raw && flat -> "Flat DNG"
            raw -> "Original DNG"
            else -> "JPEG"
        }
        pendingShareConfirm = ShareRequest(
            title = "Share ${folders.size} $kind file(s)?",
            message = "Photographs can reveal people or locations. Non-location camera metadata is retained; GPS is never written.",
            confirmLabel = "Share"
        ) {
            runOfflineWork("Preparing verified export…", {
                storage.prepareExportBatch(folders, raw = raw, variant = variant, flat = flat, fusedDng = fusedDng)
            }) { batch ->
                if (batch.failures.isNotEmpty()) {
                    val summary = formatExportFailureSummary(batch.failures)
                    diagnosticsLog.recordEvent(
                        category = "export_verification_error",
                        message = "Skipped ${batch.failures.size} file(s) during $kind export: $summary"
                    )
                    if (batch.exported.isEmpty()) {
                        Toast.makeText(this, "Export failed · $summary", Toast.LENGTH_LONG).show()
                        return@runOfflineWork
                    }
                    Toast.makeText(
                        this,
                        "Exporting ${batch.exported.size}; skipped ${batch.failures.size}: $summary",
                        Toast.LENGTH_LONG
                    ).show()
                }
                if (batch.exported.isEmpty()) {
                    Toast.makeText(this, "No matching files to share", Toast.LENGTH_SHORT).show()
                } else {
                    shareFiles(batch.exported, if (raw || fusedDng) "image/x-adobe-dng" else "image/jpeg")
                }
            }
        }
    }

    private fun confirmAndExportZip(folders: List<File>) {
        val count = folders.size
        pendingShareConfirm = ShareRequest(
            title = if (count == 0) "Export diagnostic report?" else "Share diagnostics ZIP ($count)?",
            message = if (count == 0) {
                "Includes device model, OS, camera capabilities, persistent capture/session logs, and failure timeline (works even with zero saved photos). Excludes all private image data."
            } else {
                "Includes $count selected capture(s), camera capabilities, and persistent capture/session diagnostic logs. Imported DNGs stay private."
            },
            confirmLabel = "Create ZIP"
        ) {
            val progressTitle = if (count == 0) "Creating diagnostic report ZIP…" else "Creating diagnostics ZIP ($count)…"
            val displayedSnapshot = uiState.visibleLenses
            val activeKeySnapshot = uiState.activeRoute?.key
            runOfflineWork(progressTitle, {
                val snapshot = camera.surveySnapshotBlocking()
                val compatJson = camera.compatibilityReportBlocking(displayedSnapshot, activeKeySnapshot)
                storage.exportWithReport(folders, snapshot, diagnosticsLog, compatJson)
            }) { result ->
                if (result.failures.isNotEmpty()) {
                    val summary = formatExportFailureSummary(result.failures)
                    diagnosticsLog.recordEvent(
                        category = "zip_verification_error",
                        message = "Skipped ${result.failures.size} unverified file(s) in ZIP: $summary"
                    )
                    Toast.makeText(
                        this,
                        "ZIP ready · skipped ${result.failures.size}: $summary",
                        Toast.LENGTH_LONG
                    ).show()
                }
                shareFiles(listOf(result.zip), "application/zip")
            }
        }
    }

    private fun confirmAndExportCompatibilityJson() {
        pendingShareConfirm = ShareRequest(
            title = "Export Camera Compatibility Report?",
            message = "Exports a small standalone JSON containing device model, Android version, public/logical/physical camera IDs, RAW & ZSL capabilities, discovered/rejected lenses, and Camera2 session results. Works with zero photos and excludes all images, GPS, and serial numbers.",
            confirmLabel = "Export JSON"
        ) {
            val displayedSnapshot = uiState.visibleLenses
            val activeKeySnapshot = uiState.activeRoute?.key
            runOfflineWork("Generating Camera Compatibility Report…", {
                val reportJson = camera.compatibilityReportBlocking(displayedSnapshot, activeKeySnapshot)
                storage.exportCompatibilityReportJson(reportJson, Build.MODEL)
            }) { file ->
                shareFiles(listOf(file), "application/json")
            }
        }
    }

    private fun deleteLocalFolders(folders: List<File>, after: (() -> Unit)? = null) {
        if (folders.isEmpty()) return
        runOfflineWork("Deleting local capture(s)…", {
            storage.deleteFolders(folders)
            ThumbnailCache.clear()
        }) {
            refreshLibraryAndThumbnail {
                after?.invoke()
            }
        }
    }

    private fun shareFiles(files: List<File>, mime: String) {
        val uris = ArrayList(files.map { FileProvider.getUriForFile(this, "$packageName.files", it) })
        val intent = Intent(if (uris.size > 1) Intent.ACTION_SEND_MULTIPLE else Intent.ACTION_SEND).apply {
            type = mime
            if (uris.size > 1) putParcelableArrayListExtra(Intent.EXTRA_STREAM, uris)
            else putExtra(Intent.EXTRA_STREAM, uris.first())
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
        }
        startActivity(Intent.createChooser(intent, "Share PureRAW"))
    }

    private fun updateLevelMonitor() {
        levelMonitor.hapticsEnabled = prefs.hapticsEnabled
        levelMonitor.setActive(resumed && prefs.electronicLevel && activeScreen == ActiveScreen.CAMERA)
        gyroMonitor.setActive(resumed && activeScreen == ActiveScreen.CAMERA)
    }

    // MARK: - Activity Lifecycle & Hardware Keys

    override fun onConfigurationChanged(newConfig: Configuration) {
        super.onConfigurationChanged(newConfig)
        uiState = uiState.copy(displayRotation = currentDisplayRotation())
    }

    override fun onKeyDown(keyCode: Int, event: KeyEvent): Boolean {
        if (activeScreen == ActiveScreen.CAMERA && !showQuickTools && !showSettings &&
            prefs.hardwareShutterEnabled &&
            keyCode in listOf(
                KeyEvent.KEYCODE_VOLUME_UP, KeyEvent.KEYCODE_VOLUME_DOWN,
                KeyEvent.KEYCODE_CAMERA, KeyEvent.KEYCODE_HEADSETHOOK
            )
        ) {
            if (event.repeatCount == 0) fireShutter()
            return true
        }
        return super.onKeyDown(keyCode, event)
    }

    override fun onResume() {
        super.onResume()
        resumed = true
        applyStatusBarPreference()
        syncPrefsToState()
        orientationListener?.let { if (it.canDetectOrientation()) it.enable() }
        viewfinder?.onResume()
        updateLevelMonitor()
        startCameraIfReady()
    }

    override fun onPause() {
        cancelSequence("App backgrounded")
        // Only cancel user-initiated offline Develop/Import tasks; NEVER cancel an active background
        // ProcessingQueue capture render when the user backgrounds the app!
        if (uiState.offlineWorkTitle != null && !processingQueue.hasActiveJob) Native.cancel(true)
        resumed = false
        discoveredOnce = false
        discoveryRetryCount = 0
        activePhysicalByOpen.clear()
        orientationListener?.disable()
        levelMonitor.setActive(false)
        gyroMonitor.setActive(false)
        viewfinder?.onPause()
        camera.pause()
        super.onPause()
    }

    override fun onDestroy() {
        ui.removeCallbacksAndMessages(null)
        orientationListener?.disable()
        levelMonitor.setActive(false)
        gyroMonitor.setActive(false)
        viewfinder?.releaseResources()
        camera.destroy()
        processingQueue.shutdown()
        loader.shutdownNow()
        super.onDestroy()
    }
}
