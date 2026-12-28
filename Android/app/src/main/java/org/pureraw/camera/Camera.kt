package org.pureraw.camera

import android.annotation.SuppressLint
import android.graphics.Bitmap
import android.graphics.ImageFormat
import android.graphics.SurfaceTexture
import android.hardware.camera2.*
import android.hardware.camera2.CameraCharacteristics as C
import android.hardware.camera2.CaptureRequest as Q
import android.hardware.camera2.CaptureResult as R
import android.hardware.camera2.params.MeteringRectangle
import android.hardware.camera2.params.OutputConfiguration
import android.hardware.camera2.params.SessionConfiguration
import android.media.Image
import android.media.ImageReader
import android.os.Build
import android.os.Handler
import android.os.HandlerThread
import android.os.SystemClock
import android.util.Log
import android.view.Surface
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executor
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger
import kotlin.math.roundToInt

internal enum class CameraPhase {
    CHECKING, CONFIGURING, RUNNING, NEEDS_PERMISSION, DENIED, INTERRUPTED, FAILED, PAUSED
}

internal data class CameraStatusSnapshot(
    val phase: CameraPhase,
    val message: String,
    val canShoot: Boolean,
    val capturing: Boolean,
    val processingCount: Int,
    val lastCaptureLatencyMs: Long?,
    val lastRenderDurationMs: Long?,
    val failureCount: Int
)

internal class Camera(
    private val manager: CameraManager,
    private val storage: Storage,
    private val processingQueue: ProcessingQueue,
    private val diagnosticsLog: CaptureDiagnosticsLog,
    private val thermalLevel: () -> Int,
    private val thermalStateLabel: () -> String,
    private val onStatus: (CameraStatusSnapshot) -> Unit,
    private val onDiscovered: (List<Route>) -> Unit,
    private val onShared: (File) -> Unit,
    private val onReadings: (Route, Reading) -> Unit,
    private val onProvisionalReady: (File, Bitmap?) -> Unit,
    private val onCaptured: (Boolean, File?, FinishOutcome?) -> Unit,
    private val onCaptureAccepted: (String) -> Unit = {},
    private val hasNativeMemoryHeadroom: (Long) -> Boolean = { true }
) {
    private val thread = HandlerThread("Camera2").apply { start() }
    private val queue = Handler(thread.looper)
    private val executor = Executor { queue.post(it) }
    // Separate serial executors:
    // - dngIo performs ONLY fast original.dng write + immediate Image.close() + reader retirement
    //   so ImageReader slots are freed within ~50ms even during rapid-fire shooting.
    // - spillIo performs provisional preview generation + alt-frame disk spill + ProcessingQueue handoff.
    // - exportPool handles ZIP/diagnostic exports.
    private val dngIo = Executors.newSingleThreadExecutor { r -> Thread(r, "PureRAW-DngIO") }
    private val spillIo = Executors.newSingleThreadExecutor { r -> Thread(r, "PureRAW-SpillIO") }
    private val exportPool = Executors.newSingleThreadExecutor { r -> Thread(r, "PureRAW-Export") }
    private val stagingCount = AtomicInteger(0)
    private val readerOutstanding = AtomicInteger(0)
    private val readerPeakOutstanding = AtomicInteger(0)

    private fun thermalConstrained(): Boolean = thermalLevel() >= 2

    private var survey = Survey()
    private var device: CameraDevice? = null
    private var session: CameraCaptureSession? = null
    private var reader: ImageReader? = null
    private var surface: Surface? = null
    private var activeTexture: SurfaceTexture? = null
    private var route: Route? = null
    private var generation = 0
    private var controls = Controls()
    private var autoLimits = AutoExposureLimits()
    private var computationalMode = ComputationalMode.AUTO_BURST
    private var burstFrameCount = BurstFrameCount.AUTO
    private var zslEnabledPref = false
    private val zslRing = ZslRingBuffer(
        capacity = 3,
        onImageClose = { closeTrackedImage(it) },
        hasNativeMemoryHeadroom = hasNativeMemoryHeadroom
    )
    private val zslPolicy = ZslRoutePausePolicy()
    private val zslWatchdog = ZslWatchdog()
    private val wbFallbackCache = ManualWbFallbackCache()
    private var lastActivePhysicalId: String? = null
    private var activeStreamMode: SessionStreamMode = SessionStreamMode.DIRECT_PREVIEW_ONLY
    private var activeRawSize: android.util.Size? = null
    private var activeReaderMaxImages: Int = READER_MAX_IMAGES
    private var logicalZoomOpticalVerified: Boolean = false
    private var logicalZoomVerifyWarned: Boolean = false
    private var logicalZoomPreviewStartMs: Long = 0L
    private val camera2Errors = mutableListOf<String>()
    private var zslStreamingNow = false
    @Volatile private var latestTelemetry: PreviewTelemetry? = null
    @Volatile private var latestGyroRadPerSec: Double = 0.0
    private var lastMeteredIso: Int? = null
    private var lastMeteredBoost: Int = 100
    private var lastMeteredShutterNs: Long? = null
    private var latestAutoDecision: AutoExposureDecision? = null
    private var phase = CameraPhase.CHECKING
    private var ready = false
    private var shot: Shot? = null
    private var active = false
    @Volatile private var paused = true
    @Volatile private var lastCaptureLatencyMs: Long? = null
    @Volatile private var lastRenderDurationMs: Long? = null
    @Volatile private var failureCount = 0
    private var lastRead = 0L
    private var liveFrames = 0
    private var focusSequence = 0
    private var lastAeState: Int? = null
    private var pendingPrecapture: PendingPrecapture? = null
    private var consecutivePreviewFailures = 0
    private var recoveryAttemptsThisGeneration = 0
    private var pendingOpen: PendingOpen? = null

    private data class PendingOpen(
        val route: Route,
        val texture: SurfaceTexture,
        val controls: Controls
    )

    private data class SwitchTrace(
        val mode: String,
        val startMs: Long,
        val teardownMs: Long,
        val openMs: Long,
        val configMs: Long = 0L,
        val repeatStartMs: Long = 0L
    )

    companion object {
        private const val TAG = "PureRAW-Camera"
        private const val READER_MAX_IMAGES = 8
    }

    private fun logInfo(msg: String) {
        survey.log(msg)
        runCatching { Log.i(TAG, msg) }
    }

    private fun recordCamera2Error(msg: String) {
        if (camera2Errors.size >= 64) camera2Errors.removeAt(0)
        camera2Errors.add("${CaptureLifecycleRecord.utcIso8601(System.currentTimeMillis())} $msg")
    }

    private fun trackImageAcquired(): Int {
        val cur = readerOutstanding.incrementAndGet()
        var prevPeak = readerPeakOutstanding.get()
        while (cur > prevPeak && !readerPeakOutstanding.compareAndSet(prevPeak, cur)) {
            prevPeak = readerPeakOutstanding.get()
        }
        shot?.lifecycle?.noteReaderOutstanding(cur, READER_MAX_IMAGES)
        return cur
    }

    private fun closeTrackedImage(img: Image) {
        runCatching { img.close() }
        val rem = readerOutstanding.decrementAndGet().coerceAtLeast(0)
        if (readerOutstanding.get() < 0) readerOutstanding.set(0)
        shot?.lifecycle?.noteReaderOutstanding(rem, READER_MAX_IMAGES)
    }

    private class PendingPrecapture(
        val captureId: String,
        val token: Int,
        val rotation: Int,
        val options: Options,
        val startedMs: Long,
        val lifecycle: CaptureLifecycleRecord,
        var gateHeld: Boolean = true
    )

    private class Shot(
        val captureId: String,
        val sessionGeneration: Int,
        val lifecycle: CaptureLifecycleRecord,
        val start: Long,
        val shutterResponseMs: Long = 0L,
        val orientation: Int,
        val controls: Controls,
        val wbSnapshot: CaptureWhiteBalanceSnapshot,
        val options: Options,
        val autoLimits: AutoExposureLimits,
        val autoDecision: AutoExposureDecision?,
        val burstPlan: BurstPlan = BurstPlan(frameCount = 1),
        val telemetryAtTrigger: PreviewTelemetry? = null,
        val zslPreFrames: List<ZslFrameSnapshot> = emptyList(),
        val zslRejectedCount: Int = 0,
        val postExpectedCount: Int = burstPlan.frameCount,
        // Unified timestamp-indexed state for BOTH single-frame and multi-frame captures
        val expectedRawSize: android.util.Size? = null,
        val streamMode: SessionStreamMode = SessionStreamMode.DIRECT_PREVIEW_RAW,
        var gateHeld: Boolean = true
    ) {
        // Unified timestamp-indexed state for BOTH single-frame and multi-frame captures
        val expectedTimestamps = LinkedHashSet<Long>()
        val pendingImages = LinkedHashMap<Long, Image>()
        val pendingResults = LinkedHashMap<Long, Triple<TotalCaptureResult, ResolvedSensorFrame, Boolean>>()

        // Single-frame matched result holder + timestamp-indexed matcher
        var singleMatcher: SingleFrameRawMatcher<Image>? = null
        var result: R? = null
        var logical: TotalCaptureResult? = null
        var sensorCharacteristics: C? = null
        var activePhysicalId: String? = null

        // Multi-frame burst state (bounded: at most 1 open bestImage + small pending map)
        var bestImage: Image? = null
        var bestResult: R? = null
        var bestLogical: TotalCaptureResult? = null
        var bestSensorCharacteristics: C? = null
        var bestActivePhysicalId: String? = null
        var bestIsShort: Boolean = false
        var bestSharpness: Double = -1.0
        var bestIndex: Int = 0
        val altFrames = mutableListOf<BurstFrameData>()
        val frameTimestamps = mutableListOf<Long>()
        val frameExposuresNs = mutableListOf<Long>()
        val frameIsos = mutableListOf<Int>()
        var completedFrames: Int = 0
        var failedFrames: Int = 0
        var finalized: Boolean = false
        var recordPersisted: Boolean = false
    }

    private fun totalPendingCount(): Int = stagingCount.get() + processingQueue.pendingCount

    fun notifyQueueUpdated() {
        queue.post {
            if (active) publish("", phase)
        }
    }

    fun recordCompletedRender(durationMs: Long?, msg: String) {
        if (durationMs != null) lastRenderDurationMs = durationMs
        queue.post {
            if (active) publish(msg, phase)
        }
    }

    private fun publish(text: String, newPhase: CameraPhase = phase) {
        phase = newPhase
        if (text.isNotEmpty()) survey.log(text)
        val capturingNow = shot != null || pendingPrecapture != null
        val pendingTotal = totalPendingCount()
        val opticalRawReady = reader != null &&
            (!activeStreamMode.requiresRuntimeOpticalVerification || logicalZoomOpticalVerified)
        val canShoot = active && ready && opticalRawReady && session != null && device != null &&
            !capturingNow && pendingTotal < processingQueue.maxDepth()
        onStatus(
            CameraStatusSnapshot(
                phase = phase,
                message = text,
                canShoot = canShoot,
                capturing = capturingNow,
                processingCount = pendingTotal,
                lastCaptureLatencyMs = lastCaptureLatencyMs,
                lastRenderDurationMs = lastRenderDurationMs,
                failureCount = failureCount
            )
        )
    }

    private fun protect(block: () -> Unit) {
        try {
            block()
        } catch (t: Throwable) {
            runCatching { Log.e(TAG, "Camera error: ${t.message}", t) }
            if (t is OutOfMemoryError && zslStreamingNow) {
                route?.let { zslPolicy.disablePermanently(it.key) }
                zslStreamingNow = false
                zslWatchdog.disarm()
                zslRing.clear()
            }
            failureCount++
            val errDetail = t.message ?: t.javaClass.simpleName
            recordCamera2Error("protect(${route?.key ?: "none"}): $errDetail")
            diagnosticsLog.recordEvent(
                category = "camera_error",
                message = errDetail,
                fields = JSONObject()
                    .put("generation", generation)
                    .put("routeKey", route?.key ?: JSONObject.NULL)
                    .put("readerOutstanding", readerOutstanding.get())
            )
            discard(reason = "camera_exception: $errDetail", terminalState = CaptureState.FAILED)
            publish("Camera · $errDetail", if (ready) CameraPhase.RUNNING else CameraPhase.FAILED)
        }
    }

    fun discover() {
        paused = false
        queue.post {
            active = true
            protect {
                publish("Opening camera…", CameraPhase.CONFIGURING)
                survey = Survey()
                survey.discover(manager)
                val visible = opticalRoutes(survey.routes)
                diagnosticsLog.recordEvent(
                    category = "discovery",
                    message = "Discovered ${survey.routes.size} routes (${visible.size} optical)",
                    fields = JSONObject()
                        .put("publicIds", survey.report.optJSONArray("publicIds") ?: JSONArray())
                        .put("allRouteKeys", JSONArray(survey.routes.map { "${it.key}:${it.name()}:manual=${it.manual()}" }))
                        .put("opticalRouteKeys", JSONArray(visible.map { "${it.key}:${it.name()}:manual=${it.manual()}" }))
                )
                onDiscovered(survey.routes.toList())
                if (survey.routes.isEmpty()) publish("No usable rear camera advertised", CameraPhase.FAILED)
            }
        }
    }

    private fun flushPendingOpenIfIdle() {
        val next = pendingOpen ?: return
        if (!active || shot != null || pendingPrecapture != null) return
        pendingOpen = null
        if (!next.texture.isReleased) {
            openInternal(next.route, next.texture, next.controls)
        } else {
            diagnosticsLog.recordEvent("route", "Dropped queued open because SurfaceTexture was released")
            publish("", phase)
        }
    }

    private fun discard(
        reason: String = "discarded",
        terminalState: CaptureState = CaptureState.CANCELLED,
        recoveryOutcome: String? = null
    ) {
        val now = SystemClock.elapsedRealtime()
        val pre = pendingPrecapture
        pendingPrecapture = null
        if (pre != null) {
            if (pre.gateHeld) {
                pre.gateHeld = false
                stagingCount.decrementAndGet().coerceAtLeast(0)
            }
            pre.lifecycle.failureReason = reason
            pre.lifecycle.recoveryOutcome = recoveryOutcome
            pre.lifecycle.totalMs = (now - pre.startedMs).coerceAtLeast(0L)
            pre.lifecycle.transition(terminalState, reason, now)
            diagnosticsLog.recordCapture(pre.lifecycle, "terminal")
            onCaptured(false, null, null)
        }
        val activeShot = shot
        shot = null
        if (activeShot != null) {
            activeShot.finalized = true
            if (activeShot.gateHeld) {
                activeShot.gateHeld = false
                stagingCount.decrementAndGet().coerceAtLeast(0)
            }
            activeShot.bestImage?.let { closeTrackedImage(it) }
            activeShot.bestImage = null
            activeShot.singleMatcher?.closeAllPending()
            activeShot.singleMatcher = null
            activeShot.pendingImages.values.forEach { closeTrackedImage(it) }
            activeShot.pendingImages.clear()
            activeShot.pendingResults.clear()
            activeShot.expectedTimestamps.clear()
            activeShot.altFrames.clear()
            if (!activeShot.recordPersisted) {
                activeShot.recordPersisted = true
                activeShot.lifecycle.failureReason = reason
                activeShot.lifecycle.recoveryOutcome = recoveryOutcome
                activeShot.lifecycle.failedFrames = activeShot.failedFrames
                activeShot.lifecycle.matchedFrames = activeShot.completedFrames
                activeShot.lifecycle.totalMs = (now - activeShot.start).coerceAtLeast(0L)
                activeShot.lifecycle.noteReaderOutstanding(readerOutstanding.get(), READER_MAX_IMAGES)
                activeShot.lifecycle.transition(terminalState, reason, now)
                diagnosticsLog.recordCapture(activeShot.lifecycle, "terminal")
            }
            onCaptured(false, null, null)
        }
        flushPendingOpenIfIdle()
    }

    private fun recoverSession(reason: String) {
        val r = route ?: return
        val st = activeTexture
        if (!active || st == null || st.isReleased) {
            diagnosticsLog.recordEvent("recovery", "Skipped session recovery ($reason): inactive or no surface")
            return
        }
        if (recoveryAttemptsThisGeneration >= 2) {
            diagnosticsLog.recordEvent("recovery", "Session recovery cap reached for gen=$generation ($reason)")
            return
        }
        recoveryAttemptsThisGeneration++
        logInfo("Recovering camera session on ${r.label} (reason=$reason, attempt=$recoveryAttemptsThisGeneration)")
        diagnosticsLog.recordEvent(
            category = "recovery",
            message = "Reopening ${r.key} after $reason",
            fields = JSONObject()
                .put("routeKey", r.key)
                .put("generation", generation)
                .put("attempt", recoveryAttemptsThisGeneration)
                .put("readerOutstanding", readerOutstanding.get())
        )
        // Force a clean reopen of the device + fresh ImageReader + fresh CaptureSession
        runCatching { flushActiveSession(closeSession = false) }
        runCatching { device?.close() }
        device = null
        retireReaderAsync()
        openInternal(r, st, controls)
    }

    private fun retireReaderAsync() {
        val old = reader ?: return
        reader = null
        // Stop callbacks immediately and close on the serial dngIo queue so in-flight
        // DngCreator.writeImage() calls finish safely and lens switches never block on I/O.
        runCatching { old.setOnImageAvailableListener(null, null) }
        runCatching {
            dngIo.execute { runCatching { old.close() } }
        }.onFailure {
            runCatching { old.close() }
        }
    }

    private fun flushActiveSession(closeSession: Boolean) {
        val old = session ?: return
        session = null
        runCatching { old.stopRepeating() }
        runCatching { old.abortCaptures() }
        if (closeSession) runCatching { old.close() }
    }

    private fun close() {
        generation++
        ready = false
        consecutivePreviewFailures = 0
        recoveryAttemptsThisGeneration = 0
        pendingOpen = null
        zslStreamingNow = false
        zslWatchdog.disarm()
        zslRing.clear()
        latestAutoDecision = null
        discard(reason = "camera_closed", terminalState = CaptureState.CANCELLED)
        // Flush repeating/in-flight frames immediately, then close CameraDevice directly
        // (closing CameraDevice implicitly closes its session without a slow drain wait).
        flushActiveSession(closeSession = device == null)
        runCatching { device?.close() }
        device = null
        retireReaderAsync()
        runCatching { surface?.release() }
        surface = null
        activeTexture = null
    }

    /**
     * Detaches a SurfaceTexture that is about to be destroyed (e.g. navigating to Photo Review
     * or rotating). Immediately stops repeating and closes the capture session before releasing
     * the Surface and SurfaceTexture, while keeping CameraDevice open for fast return.
     */
    fun detachSurface(texture: SurfaceTexture?) {
        val posted = queue.post {
            if (texture == null || activeTexture === texture) {
                generation++
                ready = false
                consecutivePreviewFailures = 0
                zslStreamingNow = false
                zslWatchdog.disarm()
                zslRing.clear()
                latestAutoDecision = null
                discard(reason = "surface_detached", terminalState = CaptureState.CANCELLED)
                flushActiveSession(closeSession = true)
                retireReaderAsync()
                runCatching { surface?.release() }
                surface = null
                activeTexture = null
                logInfo("Detached preview surface (device kept open=${device != null})")
                if (active) publish("Resuming preview…", CameraPhase.CONFIGURING)
            }
            if (texture != null) runCatching { texture.release() }
        }
        if (!posted && texture != null) {
            runCatching { texture.release() }
        }
    }

    /**
     * Rebinds a freshly created SurfaceTexture to the active route. Reuses the already-open
     * CameraDevice when available (recreating only the CaptureSession + setRepeatingRequest),
     * or falls back to opening the device if it was closed/disconnected.
     */
    @SuppressLint("MissingPermission")
    fun attachSurface(texture: SurfaceTexture) {
        queue.post {
            if (!active || shot != null || pendingPrecapture != null || texture.isReleased) return@post
            val r = route ?: return@post
            if (activeTexture === texture && session != null && surface?.isValid == true) {
                if (!ready) protect { repeatPreview(null) }
                return@post
            }
            val dev = device
            if (dev != null) {
                val startMs = SystemClock.elapsedRealtime()
                generation++
                val token = generation
                ready = false
                consecutivePreviewFailures = 0
                discard(reason = "surface_rebind", terminalState = CaptureState.CANCELLED)
                flushActiveSession(closeSession = false)
                retireReaderAsync()
                runCatching { surface?.release() }
                surface = null
                activeTexture = texture
                val teardownMs = SystemClock.elapsedRealtime() - startMs
                logInfo("Rebinding new surface on open device ${r.label}")
                publish("Resuming preview…", CameraPhase.CONFIGURING)
                protect {
                    texture.setDefaultBufferSize(r.preview.width, r.preview.height)
                    surface = Surface(texture)
                    configure(
                        r = r,
                        camera = dev,
                        token = token,
                        trace = SwitchTrace(mode = "rebindSurface", startMs = startMs, teardownMs = teardownMs, openMs = 0L)
                    )
                }
            } else {
                openInternal(r, texture, controls)
            }
        }
    }

    fun pause(texture: SurfaceTexture? = null) {
        paused = true
        // Do NOT cancel durable ProcessingQueue jobs on pause: accepted captures continue finishing cleanly.
        queue.post {
            active = false
            route = null
            close()
            texture?.release()
            publish("Camera paused", CameraPhase.PAUSED)
        }
    }

    fun destroy() {
        queue.post {
            close()
            dngIo.shutdown()
            spillIo.shutdown()
            exportPool.shutdown()
            thread.quitSafely()
        }
    }

    @SuppressLint("MissingPermission")
    fun open(r: Route, texture: SurfaceTexture, initial: Controls) {
        queue.post {
            if (!active) {
                diagnosticsLog.recordEvent("route", "Ignored open(${r.key}) while camera inactive")
                return@post
            }
            if (shot != null || pendingPrecapture != null) {
                // Queue the lens open instead of silently dropping it and stranding canShoot=false!
                pendingOpen = PendingOpen(r, texture, initial)
                diagnosticsLog.recordEvent("route", "Queued open(${r.key}) behind in-flight capture")
                return@post
            }
            openInternal(r, texture, initial)
        }
    }

    @SuppressLint("MissingPermission")
    private fun openInternal(r: Route, texture: SurfaceTexture, initial: Controls) {
        if (texture.isReleased) {
            diagnosticsLog.recordEvent("route", "Skipped open(${r.key}): SurfaceTexture already released")
            publish("Resuming preview…", CameraPhase.CONFIGURING)
            return
        }
        val startMs = SystemClock.elapsedRealtime()
        val prevDevice = device
        val prevRoute = route
        val sameDevice = prevDevice != null && prevRoute?.openId == r.openId
        val isSwitch = prevDevice != null

        generation++
        val token = generation
        ready = false
        consecutivePreviewFailures = 0
        latestAutoDecision = null
        discard(reason = "route_switch", terminalState = CaptureState.CANCELLED)
        route = r
        zslPolicy.onLensSelected(r.key)
        controls = initial
        lastAeState = null
        diagnosticsLog.recordEvent(
            category = "route",
            message = "Opening ${r.key} (${r.name()}, strategy=${r.strategy.wireName}, manual=${r.manual()}, raw=${r.effectiveRaw})",
            fields = JSONObject()
                .put("generation", token)
                .put("openId", r.openId)
                .put("physicalId", r.physical ?: JSONObject.NULL)
                .put("equivMm", r.equiv()?.roundToInt() ?: JSONObject.NULL)
                .put("manualSupported", r.manual())
                .put("requestedManual", initial.iso != null)
                .put("sameDevice", sameDevice)
        )

        if (sameDevice && prevDevice != null) {
            // Fast path: logical multi-camera physical substream switch on the same open CameraDevice.
            publish("Switching lens…", CameraPhase.CONFIGURING)
            flushActiveSession(closeSession = false)
            retireReaderAsync()
            if (activeTexture !== texture || surface?.isValid != true || prevRoute?.preview != r.preview) {
                runCatching { surface?.release() }
                surface = null
                activeTexture = texture
                texture.setDefaultBufferSize(r.preview.width, r.preview.height)
                surface = Surface(texture)
            }
            val teardownMs = SystemClock.elapsedRealtime() - startMs
            logInfo("Switching physical route on open ID ${r.openId} -> ${r.label} (teardown=${teardownMs}ms)")
            protect {
                configure(
                    r = r,
                    camera = prevDevice,
                    token = token,
                    trace = SwitchTrace(mode = "sameDevice", startMs = startMs, teardownMs = teardownMs, openMs = 0L)
                )
            }
            return
        }

        // Separate public camera ID (or cold open): flush repeating/queued frames immediately,
        // close device without blocking on session drain or pending DNG I/O, then open target ID.
        publish(if (isSwitch) "Switching lens…" else "Opening camera…", CameraPhase.CONFIGURING)
        flushActiveSession(closeSession = prevDevice == null)
        runCatching { prevDevice?.close() }
        device = null
        retireReaderAsync()
        val reuseSurface = activeTexture === texture && surface?.isValid == true && prevRoute?.preview == r.preview
        if (!reuseSurface) {
            runCatching { surface?.release() }
            surface = null
            activeTexture = texture
            texture.setDefaultBufferSize(r.preview.width, r.preview.height)
            surface = Surface(texture)
        }
        val teardownMs = SystemClock.elapsedRealtime() - startMs
        val openStartMs = SystemClock.elapsedRealtime()
        val mode = if (isSwitch) "reopenDevice" else "coldOpen"
        logInfo("Opening ${r.label} [$mode] (teardown=${teardownMs}ms, reuseSurface=$reuseSurface)")
        protect {
            manager.openCamera(r.openId, object : CameraDevice.StateCallback() {
                override fun onOpened(camera: CameraDevice) {
                    if (token != generation) {
                        runCatching { camera.close() }
                        return
                    }
                    val openMs = SystemClock.elapsedRealtime() - openStartMs
                    device = camera
                    logInfo("Opened public ID ${r.openId} in ${openMs}ms")
                    protect {
                        configure(
                            r = r,
                            camera = camera,
                            token = token,
                            trace = SwitchTrace(mode = mode, startMs = startMs, teardownMs = teardownMs, openMs = openMs)
                        )
                    }
                }

                override fun onDisconnected(camera: CameraDevice) = lost(camera, "Disconnected", CameraPhase.INTERRUPTED)
                override fun onError(camera: CameraDevice, error: Int) = lost(camera, "Open error $error", CameraPhase.FAILED)

                private fun lost(camera: CameraDevice, why: String, p: CameraPhase) {
                    val isCurrent = (device === camera)
                    runCatching { camera.close() }
                    if (isCurrent) {
                        device = null
                        ready = false
                        flushActiveSession(closeSession = false)
                        retireReaderAsync()
                        // If surface is detached (e.g., user is in Gallery/Review), clear the dead
                        // device quietly so attachSurface() reopens cleanly on return instead of
                        // attempting createCaptureSession on a closed CameraDevice.
                        if (activeTexture == null) {
                            logInfo("Detached device closed ($why); will reopen on preview return")
                            return
                        }
                    } else if (token != generation) {
                        return
                    }
                    close()
                    publish("Lens unavailable · $why", p)
                }
            }, queue)
        }
    }

    private fun configure(r: Route, camera: CameraDevice, token: Int, trace: SwitchTrace) {
        val plan = buildSessionPlan(r, preferredMaxImages = READER_MAX_IMAGES, compactMaxImages = 3)
        configurePlanStep(r, camera, token, plan, stepIndex = 0, trace = trace)
    }

    private fun configurePlanStep(
        r: Route,
        camera: CameraDevice,
        token: Int,
        plan: List<SessionPlanStep>,
        stepIndex: Int,
        trace: SwitchTrace
    ) {
        retireReaderAsync()
        val step = plan.getOrNull(stepIndex) ?: run {
            publish("Preview unavailable · all stream combinations rejected", CameraPhase.FAILED)
            return
        }
        val configStartMs = SystemClock.elapsedRealtime()
        fun failed(reason: String) {
            if (token != generation) return
            val attempt = SessionConfigAttempt(
                timestampUtc = CaptureLifecycleRecord.utcIso8601(System.currentTimeMillis()),
                routeKey = r.key,
                strategy = r.strategy.wireName,
                streamMode = step.mode.wireName,
                rawSize = step.rawSize?.toString(),
                previewSize = r.preview.toString(),
                maxImages = step.maxImages,
                zslRequested = false,
                succeeded = false,
                error = reason
            )
            survey.recordSessionAttempt(attempt)
            recordCamera2Error("configure(${r.key}/${step.mode.wireName}): $reason")
            diagnosticsLog.recordEvent("session_config", "Rejected ${r.key} ${step.mode.wireName}: $reason", attempt.toJson())

            if (trace.mode == "rebindSurface" && stepIndex == 0) {
                // Kept-open CameraDevice may have been evicted silently while in Gallery/Review;
                // close it and reopen cleanly once instead of stranding preview on a black screen.
                logInfo("Surface rebind failed on ${r.label} ($reason); reopening device")
                val st = activeTexture
                runCatching { camera.close() }
                if (device === camera) device = null
                if (st != null && !st.isReleased) {
                    openInternal(r, st, controls)
                    return
                }
            }
            if (stepIndex + 1 < plan.size) {
                logInfo("${r.label} [${step.mode.wireName}] rejected ($reason); trying ${plan[stepIndex + 1].mode.wireName}")
                protect { configurePlanStep(r, camera, token, plan, stepIndex + 1, trace) }
            } else {
                publish("Preview unavailable · $reason", CameraPhase.FAILED)
            }
        }
        try {
            val wantRaw = step.mode.includesRaw && step.rawSize != null
            if (wantRaw) {
                val size = requireNotNull(step.rawSize)
                val maxImgs = step.maxImages.coerceAtLeast(2)
                reader = ImageReader.newInstance(size.width, size.height, ImageFormat.RAW_SENSOR, maxImgs).apply {
                    setOnImageAvailableListener({ source ->
                        if (token != generation || source !== reader) {
                            runCatching { source.acquireNextImage()?.close() }
                            return@setOnImageAvailableListener
                        }
                        protect {
                            val img = try {
                                source.acquireNextImage()
                            } catch (ise: IllegalStateException) {
                                val outCount = readerOutstanding.get()
                                logInfo("ImageReader maxImages exhausted on ${r.label} (outstanding=$outCount): ${ise.message}")
                                diagnosticsLog.recordEvent(
                                    category = "reader_pressure",
                                    message = "ImageReader maxImages exhausted: ${ise.message}",
                                    fields = JSONObject()
                                        .put("generation", generation)
                                        .put("routeKey", r.key)
                                        .put("readerOutstanding", outCount)
                                        .put("readerMaxImages", maxImgs)
                                        .put("zslStreaming", zslStreamingNow)
                                )
                                if (zslStreamingNow) {
                                    zslPolicy.recordTransientPause(r.key, SystemClock.elapsedRealtime(), lastMeteredShutterNs)
                                    zslStreamingNow = false
                                    zslWatchdog.disarm()
                                    zslRing.clear()
                                }
                                if (shot == null) {
                                    recoverSession("reader_max_images_exhausted")
                                }
                                return@protect
                            } ?: return@protect

                            trackImageAcquired()
                            val pending = shot
                            if (img.format != ImageFormat.RAW_SENSOR) {
                                closeTrackedImage(img)
                            } else if (pending == null || pending.finalized) {
                                if (zslStreamingNow) {
                                    zslRing.onRepeatingImage(img, r, activeRawSize)
                                } else {
                                    closeTrackedImage(img)
                                }
                            } else if (pending.burstPlan.isBurst) {
                                onBurstImage(pending, r, img)
                            } else {
                                onSingleFrameImage(pending, r, img)
                            }
                        }
                    }, queue)
                }
            }
            val outputs = mutableListOf<OutputConfiguration>()
            surface?.let { s ->
                outputs.add(OutputConfiguration(s).apply {
                    if (step.mode.pinsPreviewToPhysical && r.physical != null) {
                        setPhysicalCameraId(r.physical)
                    }
                })
            }
            reader?.surface?.let { rs ->
                outputs.add(OutputConfiguration(rs).apply {
                    if (step.mode.pinsRawToPhysical && r.physical != null) {
                        setPhysicalCameraId(r.physical)
                    }
                })
            }
            val callback = object : CameraCaptureSession.StateCallback() {
                override fun onConfigured(s: CameraCaptureSession) {
                    if (token != generation) {
                        runCatching { s.close() }
                        return
                    }
                    val now = SystemClock.elapsedRealtime()
                    val configMs = now - configStartMs
                    session = s
                    activeStreamMode = step.mode
                    activeRawSize = if (wantRaw) step.rawSize else null
                    activeReaderMaxImages = if (wantRaw) step.maxImages else 0
                    logicalZoomOpticalVerified = wantRaw && !step.mode.requiresRuntimeOpticalVerification
                    logicalZoomVerifyWarned = false
                    logicalZoomPreviewStartMs = now
                    val attempt = SessionConfigAttempt(
                        timestampUtc = CaptureLifecycleRecord.utcIso8601(System.currentTimeMillis()),
                        routeKey = r.key,
                        strategy = r.strategy.wireName,
                        streamMode = step.mode.wireName,
                        rawSize = activeRawSize?.toString(),
                        previewSize = r.preview.toString(),
                        maxImages = activeReaderMaxImages,
                        zslRequested = false,
                        succeeded = true
                    )
                    survey.recordSessionAttempt(attempt)
                    survey.recordRouteRuntimeStatus(r.key, step.mode, logicalZoomOpticalVerified)
                    logInfo("Configured ${r.label} [${step.mode.wireName}] (RAW=$wantRaw, maxImg=$activeReaderMaxImages) in ${configMs}ms")
                    protect {
                        repeatPreview(trace.copy(configMs = configMs, repeatStartMs = now))
                    }
                }

                override fun onConfigureFailed(s: CameraCaptureSession) {
                    runCatching { s.close() }
                    failed("combination rejected")
                }
            }
            camera.createCaptureSession(
                SessionConfiguration(SessionConfiguration.SESSION_REGULAR, outputs, executor, callback)
            )
        } catch (e: Exception) {
            failed(e.message ?: "unsupported")
        }
    }

    private fun <T> setRouteKey(b: Q.Builder, r: Route, key: Q.Key<T>, value: T) {
        val usePhysKey = r.physical != null && (activeStreamMode.pinsPreviewToPhysical || activeStreamMode.pinsRawToPhysical)
        if (!usePhysKey) {
            b.set(key, value)
        } else {
            runCatching { b.setPhysicalCameraKey(key, value, r.physical!!) }
                .onFailure { b.set(key, value) }
        }
    }

    private fun resolveManualWbForRoute(
        r: Route,
        kelvin: Int,
        logFallback: Boolean = true
    ): ManualWbSolution? {
        val solved = ManualWhiteBalance.solveKelvin(r.colorCalibration, kelvin)
        if (solved != null) return solved
        val cached = wbFallbackCache.getForRoute(r.key)
        if (cached != null) {
            val fb = ManualWhiteBalance.solveFromExactGains(
                cal = r.colorCalibration,
                gainsRgb = cached.gainsRgb,
                explicitCcm = cached.ccm,
                routeKeyOverride = r.key,
                fallbackUsed = true,
                fallbackReason = "calibration_unavailable_using_same_route_hal_wb"
            )
            if (fb != null) {
                if (logFallback) {
                    diagnosticsLog.recordEvent(
                        category = "manual_wb_fallback",
                        message = "Route ${r.key} calibration unavailable for ${kelvin}K; using same-route HAL WB fallback",
                        fields = JSONObject()
                            .put("routeKey", r.key)
                            .put("requestedKelvin", kelvin)
                            .put("fallbackReason", fb.fallbackReason)
                    )
                }
                return fb
            }
        }
        if (logFallback) {
            diagnosticsLog.recordEvent(
                category = "manual_wb_fallback",
                message = "Route ${r.key} calibration unavailable for ${kelvin}K and no same-route HAL WB cached; falling back to AWB",
                fields = JSONObject()
                    .put("routeKey", r.key)
                    .put("requestedKelvin", kelvin)
                    .put("fallbackReason", "calibration_unavailable_fallback_to_awb")
            )
        }
        return null
    }

    private fun buildCaptureWbSnapshot(
        r: Route,
        ctl: Controls,
        activePhys: String?
    ): CaptureWhiteBalanceSnapshot {
        if (ctl.kelvin != null) {
            val sol = resolveManualWbForRoute(r, ctl.kelvin, logFallback = true)
            if (sol != null) {
                return CaptureWhiteBalanceSnapshot(
                    wbMode = Q.CONTROL_AWB_MODE_OFF,
                    presetName = if (sol.fallbackUsed) "Fallback (${sol.solvedCctK.roundToInt()}K)" else "Manual ${ctl.kelvin}K",
                    isManualKelvin = true,
                    requestedKelvin = ctl.kelvin,
                    routeKey = r.key,
                    activePhysicalId = activePhys,
                    solution = sol,
                    bypassG7AutoIlluminant = true,
                    fallbackUsed = sol.fallbackUsed,
                    fallbackReason = sol.fallbackReason
                )
            }
            return CaptureWhiteBalanceSnapshot(
                wbMode = Q.CONTROL_AWB_MODE_AUTO,
                presetName = "Auto (Manual WB fallback)",
                isManualKelvin = false,
                requestedKelvin = ctl.kelvin,
                routeKey = r.key,
                activePhysicalId = activePhys,
                solution = null,
                bypassG7AutoIlluminant = false,
                fallbackUsed = true,
                fallbackReason = "calibration_unavailable_fallback_to_awb"
            )
        }
        val mode = ctl.wb.takeIf { it in r.whiteModes } ?: Q.CONTROL_AWB_MODE_AUTO
        return CaptureWhiteBalanceSnapshot(
            wbMode = mode,
            presetName = whiteNames.getOrElse(mode) { "Mode $mode" },
            isManualKelvin = false,
            requestedKelvin = null,
            routeKey = r.key,
            activePhysicalId = activePhys,
            solution = null,
            bypassG7AutoIlluminant = (mode != Q.CONTROL_AWB_MODE_AUTO),
            fallbackUsed = false,
            fallbackReason = null
        )
    }

    private fun request(
        still: Boolean,
        afTrigger: Int = Q.CONTROL_AF_TRIGGER_IDLE,
        aePrecapture: Int = Q.CONTROL_AE_PRECAPTURE_TRIGGER_IDLE,
        autoOverride: AutoExposureDecision? = null,
        burstLockIso: Int? = null,
        burstLockNs: Long? = null,
        burstLockAeAwb: Boolean = false,
        includeZslRaw: Boolean = false,
        tag: CaptureRequestTag? = null,
        wbOverride: CaptureWhiteBalanceSnapshot? = null
    ): Q {
        val r = requireNotNull(route)
        val c = r.parent
        val dev = requireNotNull(device)
        val template = if (still) CameraDevice.TEMPLATE_STILL_CAPTURE else CameraDevice.TEMPLATE_PREVIEW
        val pinRequestToPhysical = r.physical != null && (
            if (still) activeStreamMode.pinsRawToPhysical else activeStreamMode.pinsPreviewToPhysical
        )
        val b = if (pinRequestToPhysical && r.physical != null) {
            runCatching {
                dev.createCaptureRequest(template, setOf(r.physical))
            }.getOrElse {
                dev.createCaptureRequest(template)
            }
        } else {
            dev.createCaptureRequest(template)
        }
        if (tag != null) b.setTag(tag)
        b.addTarget(if (still) requireNotNull(reader).surface else requireNotNull(surface))
        if (!still && includeZslRaw) {
            reader?.surface?.let { b.addTarget(it) }
        }
        b.set(Q.CONTROL_MODE, Q.CONTROL_MODE_AUTO)
        if (activeStreamMode.usesZoomRatio && Build.VERSION.SDK_INT >= 30 && r.zoomRatio != null) {
            val zRange = r.zoomRatioRange
            val targetZoom = if (zRange != null) r.zoomRatio.coerceIn(zRange.lower, zRange.upper) else r.zoomRatio
            if (targetZoom.isFinite() && targetZoom > 0f) {
                runCatching { b.set(Q.CONTROL_ZOOM_RATIO, targetZoom) }
            }
        }

        val control = controls
        val manualSolution: ManualWbSolution? = if (wbOverride != null) {
            wbOverride.takeIf { it.isManualKelvin }?.solution
        } else if (control.kelvin != null && r.supportsKelvinViaGains) {
            resolveManualWbForRoute(r, control.kelvin, logFallback = false)
        } else null

        val effectiveWbMode: Int = when {
            manualSolution != null -> Q.CONTROL_AWB_MODE_OFF
            wbOverride != null -> wbOverride.wbMode.takeIf { it in r.whiteModes } ?: Q.CONTROL_AWB_MODE_AUTO
            control.wb in r.whiteModes -> control.wb
            else -> Q.CONTROL_AWB_MODE_AUTO
        }

        // Use the sensor-calibrated TRANSFORM_MATRIX path whenever explicit Manual Kelvin is active
        // (API 36 MODE_CCT is intentionally left unused until devices advertising MODE_CCT are tested).
        if (manualSolution != null && r.supportsKelvinViaGains) {
            b.set(Q.CONTROL_AWB_MODE, Q.CONTROL_AWB_MODE_OFF)
            if (c[C.CONTROL_AWB_LOCK_AVAILABLE] == true) b.set(Q.CONTROL_AWB_LOCK, false)
            b.set(Q.COLOR_CORRECTION_MODE, Q.COLOR_CORRECTION_MODE_TRANSFORM_MATRIX)
            b.set(Q.COLOR_CORRECTION_GAINS, manualSolution.toRggbChannelVector())
            b.set(Q.COLOR_CORRECTION_TRANSFORM, manualSolution.toColorSpaceTransform())
        } else {
            if (effectiveWbMode in r.whiteModes) {
                b.set(Q.CONTROL_AWB_MODE, effectiveWbMode)
            }
            val ccModes = if (Build.VERSION.SDK_INT >= 36) r.c[C.COLOR_CORRECTION_AVAILABLE_MODES] else null
            val targetCc = if (still) Q.COLOR_CORRECTION_MODE_HIGH_QUALITY else Q.COLOR_CORRECTION_MODE_FAST
            if (ccModes == null || targetCc in ccModes) {
                b.set(Q.COLOR_CORRECTION_MODE, targetCc)
            } else if (Q.COLOR_CORRECTION_MODE_FAST in ccModes) {
                b.set(Q.COLOR_CORRECTION_MODE, Q.COLOR_CORRECTION_MODE_FAST)
            }
            if (c[C.CONTROL_AWB_LOCK_AVAILABLE] == true) {
                b.set(Q.CONTROL_AWB_LOCK, effectiveWbMode == Q.CONTROL_AWB_MODE_AUTO && (control.locked || burstLockAeAwb))
            }
        }

        val af = c[C.CONTROL_AF_AVAILABLE_MODES] ?: intArrayOf()
        val manualActive = control.iso != null && control.ns != null && r.manual()
        val burstLockActive = !manualActive && burstLockIso != null && burstLockNs != null && r.manual()
        val autoOverrideActive = !manualActive && !burstLockActive && autoOverride != null && autoOverride.overrideActive && r.manual()

        if (!manualActive && !burstLockActive && !autoOverrideActive) {
            r.evRange?.let { b.set(Q.CONTROL_AE_EXPOSURE_COMPENSATION, it.clamp(control.ev)) }
            if (c[C.CONTROL_AE_LOCK_AVAILABLE] == true) b.set(Q.CONTROL_AE_LOCK, control.locked || burstLockAeAwb)
            if (aePrecapture != Q.CONTROL_AE_PRECAPTURE_TRIGGER_IDLE) {
                b.set(Q.CONTROL_AE_PRECAPTURE_TRIGGER, aePrecapture)
            }
        }

        val area = c[C.SENSOR_INFO_ACTIVE_ARRAY_SIZE]
        if (area != null && control.point != null && r.supportsTapFocus) {
            val (x, y) = control.point
            val size = minOf(area.width(), area.height()) / 9
            val box = arrayOf(
                MeteringRectangle(
                    area.left + (area.width() * x - size / 2).toInt().coerceIn(0, area.width() - size),
                    area.top + (area.height() * y - size / 2).toInt().coerceIn(0, area.height() - size),
                    size, size, 900
                )
            )
            if ((c[C.CONTROL_MAX_REGIONS_AF] ?: 0) > 0) b.set(Q.CONTROL_AF_REGIONS, box)
            if ((c[C.CONTROL_MAX_REGIONS_AE] ?: 0) > 0) b.set(Q.CONTROL_AE_REGIONS, box)
        }

        if (manualActive) {
            val iso = requireNotNull(control.iso)
            val ns = requireNotNull(control.ns)
            setRouteKey(b, r, Q.CONTROL_AE_MODE, Q.CONTROL_AE_MODE_OFF)
            setRouteKey(b, r, Q.SENSOR_SENSITIVITY, iso)
            setRouteKey(b, r, Q.SENSOR_EXPOSURE_TIME, ns)
            val maxDur = r.c[C.SENSOR_INFO_MAX_FRAME_DURATION] ?: ns
            setRouteKey(b, r, Q.SENSOR_FRAME_DURATION, ns.coerceAtLeast(33333333L).coerceAtMost(maxDur))
            if (r.supportsPostRawBoostControl && r.postRawBoostRange?.contains(100) == true) {
                b.set(Q.CONTROL_POST_RAW_SENSITIVITY_BOOST, 100)
            }
        } else if (burstLockActive && burstLockIso != null && burstLockNs != null) {
            setRouteKey(b, r, Q.CONTROL_AE_MODE, Q.CONTROL_AE_MODE_OFF)
            setRouteKey(b, r, Q.SENSOR_SENSITIVITY, burstLockIso)
            setRouteKey(b, r, Q.SENSOR_EXPOSURE_TIME, burstLockNs)
            val maxDur = r.c[C.SENSOR_INFO_MAX_FRAME_DURATION] ?: burstLockNs
            setRouteKey(b, r, Q.SENSOR_FRAME_DURATION, burstLockNs.coerceAtLeast(33333333L).coerceAtMost(maxDur))
            if (r.supportsPostRawBoostControl && r.postRawBoostRange?.contains(100) == true) {
                b.set(Q.CONTROL_POST_RAW_SENSITIVITY_BOOST, 100)
            }
        } else if (autoOverrideActive && autoOverride != null) {
            val iso = autoOverride.targetIso
            val ns = autoOverride.targetShutterNs
            setRouteKey(b, r, Q.CONTROL_AE_MODE, Q.CONTROL_AE_MODE_OFF)
            setRouteKey(b, r, Q.SENSOR_SENSITIVITY, iso)
            setRouteKey(b, r, Q.SENSOR_EXPOSURE_TIME, ns)
            val maxDur = r.c[C.SENSOR_INFO_MAX_FRAME_DURATION] ?: ns
            setRouteKey(b, r, Q.SENSOR_FRAME_DURATION, ns.coerceAtLeast(33333333L).coerceAtMost(maxDur))
            if (r.supportsPostRawBoostControl && r.postRawBoostRange?.contains(100) == true) {
                b.set(Q.CONTROL_POST_RAW_SENSITIVITY_BOOST, 100)
            }
        } else if (c[C.CONTROL_AE_AVAILABLE_MODES]?.contains(Q.CONTROL_AE_MODE_ON) == true) {
            b.set(Q.CONTROL_AE_MODE, Q.CONTROL_AE_MODE_ON)
        }

        if (control.focus != null && r.focus()) {
            setRouteKey(b, r, Q.CONTROL_AF_MODE, Q.CONTROL_AF_MODE_OFF)
            setRouteKey(b, r, Q.LENS_FOCUS_DISTANCE, control.focus)
        } else if ((control.point != null || control.locked) && Q.CONTROL_AF_MODE_AUTO in af) {
            b.set(Q.CONTROL_AF_MODE, Q.CONTROL_AF_MODE_AUTO)
            if (!still) b.set(Q.CONTROL_AF_TRIGGER, afTrigger)
        } else if (Q.CONTROL_AF_MODE_CONTINUOUS_PICTURE in af) {
            b.set(Q.CONTROL_AF_MODE, Q.CONTROL_AF_MODE_CONTINUOUS_PICTURE)
        }

        val shadingChars = if (activeStreamMode.usesZoomRatio) r.parent else r.c
        if ((still || includeZslRaw) && shadingChars[C.STATISTICS_INFO_AVAILABLE_LENS_SHADING_MAP_MODES]?.contains(
                Q.STATISTICS_LENS_SHADING_MAP_MODE_ON
            ) == true &&
            Q.STATISTICS_LENS_SHADING_MAP_MODE in shadingChars.availableCaptureRequestKeys
        ) {
            b.set(Q.STATISTICS_LENS_SHADING_MAP_MODE, Q.STATISTICS_LENS_SHADING_MAP_MODE_ON)
        }
        if (r.supportsFaceDetection) {
            runCatching { b.set(Q.STATISTICS_FACE_DETECT_MODE, Q.STATISTICS_FACE_DETECT_MODE_SIMPLE) }
        }
        return b.build()
    }

    private fun shouldStreamZsl(r: Route, nowMs: Long = SystemClock.elapsedRealtime()): Boolean =
        zslEnabledPref &&
            reader != null &&
            activeRawSize != null &&
            activeReaderMaxImages >= 6 &&
            (activeStreamMode == SessionStreamMode.DIRECT_PREVIEW_RAW ||
                activeStreamMode == SessionStreamMode.PHYSICAL_BOTH_PREVIEW_RAW) &&
            r.syncMaxLatency == C.SYNC_MAX_LATENCY_PER_FRAME_CONTROL &&
            zslPolicy.canStream(r.key, nowMs) &&
            computationalMode != ComputationalMode.SINGLE_FRAME &&
            controls.iso == null &&
            !thermalConstrained()

    private fun repeatPreview(trace: SwitchTrace? = null) {
        val current = session ?: return
        val activeRoute = route ?: return
        val nowStartMs = SystemClock.elapsedRealtime()
        var seen = ready
        var wantZsl = shouldStreamZsl(activeRoute, nowStartMs)
        val req = if (wantZsl) {
            try {
                request(false, includeZslRaw = true)
            } catch (e: Exception) {
                logInfo("ZSL repeating request rejected on ${activeRoute.label}: ${e.message}; falling back to fast burst")
                zslPolicy.disablePermanently(activeRoute.key)
                wantZsl = false
                request(false, includeZslRaw = false)
            }
        } else {
            request(false, includeZslRaw = false)
        }
        zslStreamingNow = wantZsl
        if (wantZsl) {
            zslRing.flushPendingOnly()
            zslWatchdog.arm(
                nowMs = nowStartMs,
                matchedNow = zslRing.matchedCount,
                isStartupOrRebind = (trace != null)
            )
        } else {
            zslWatchdog.disarm()
            zslRing.clear()
        }

        consecutivePreviewFailures = 0
        val cb = object : CameraCaptureSession.CaptureCallback() {
            override fun onCaptureCompleted(s: CameraCaptureSession, q: Q, result: TotalCaptureResult) {
                if (s !== session) return
                val r = route ?: return
                val now = SystemClock.elapsedRealtime()
                consecutivePreviewFailures = 0
                liveFrames++
                val resolved = SensorCalibrationResolver.resolve(
                    route = r,
                    streamMode = activeStreamMode,
                    logicalResult = result,
                    physicalResults = physicalResults(result),
                    characteristicsById = survey.characteristicsById
                )
                val v = resolved.result
                resolved.activePhysicalId?.let { survey.recordObservedActivePhysical(r.key, it) }

                // Strategy C (LOGICAL_ZOOM): verify actual active physical camera & sensor calibration
                // before enabling RAW shutter — never misrepresent digital crop as an optical lens.
                if (activeStreamMode.requiresRuntimeOpticalVerification) {
                    if (resolved.verifiedOpticalMatch && !logicalZoomOpticalVerified) {
                        logicalZoomOpticalVerified = true
                        survey.recordRouteRuntimeStatus(r.key, activeStreamMode, true)
                        logInfo("Verified optical physical sensor ${resolved.activePhysicalId ?: "?"} via ${activeStreamMode.wireName} on ${r.label}")
                        if (ready && shot == null) {
                            val sz = activeRawSize
                            publish("${sz?.width ?: 0} × ${sz?.height ?: 0} RAW · optical verified", CameraPhase.RUNNING)
                        }
                    } else if (!resolved.verifiedOpticalMatch && !logicalZoomOpticalVerified &&
                        !logicalZoomVerifyWarned && (now - logicalZoomPreviewStartMs) >= 1_500L
                    ) {
                        logicalZoomVerifyWarned = true
                        survey.recordRouteRuntimeStatus(r.key, activeStreamMode, false)
                        logInfo("Logical zoom optical RAW unverified on ${r.label}: ${resolved.mismatchReason}")
                        if (ready && shot == null) {
                            publish("Preview only · optical RAW unavailable on this lens", CameraPhase.RUNNING)
                        }
                    }
                }

                val exposureNsPreview = v[R.SENSOR_EXPOSURE_TIME]
                val frameDurationNsPreview = v[R.SENSOR_FRAME_DURATION]
                val sensorIsoPreview = v[R.SENSOR_SENSITIVITY]
                val boostPreview = v[R.CONTROL_POST_RAW_SENSITIVITY_BOOST] ?: 100
                val effIsoPreview = sensorIsoPreview?.let { (it * (maxOf(100, boostPreview) / 100.0)).roundToInt() }

                if (zslStreamingNow && shot == null) {
                    if (zslRing.oomEncountered || zslRing.headroomPaused) {
                        val permanentOom = zslRing.oomEncountered
                        if (permanentOom) {
                            logInfo("ZSL native OOM on ${r.label}; disabling ZSL on this route and falling back to fast burst")
                            zslPolicy.disablePermanently(r.key)
                        } else {
                            val cdMs = zslPolicy.recordTransientPause(r.key, now, exposureNsPreview)
                            logInfo("ZSL paused transiently for ${cdMs / 1000}s due to low system RAM on ${r.label}; falling back to fast burst")
                        }
                        zslStreamingNow = false
                        zslWatchdog.disarm()
                        zslRing.clear()
                        protect { repeatPreview() }
                        return
                    }
                    if (resolved.verifiedOpticalMatch) {
                        zslRing.onRepeatingResult(result, v, r, resolved.activePhysicalId, resolved.characteristics)
                    }
                    val wd = zslWatchdog.onFrame(now, zslRing.matchedCount, exposureNsPreview, frameDurationNsPreview)
                    when (wd.decision) {
                        ZslWatchdogDecision.HEALTHY -> {
                            zslPolicy.recordHealthy(r.key)
                            logInfo(
                                "ZSL ring buffer active on ${r.label} " +
                                    "(matched=${zslRing.matchedCount}, fps=${"%.1f".format(wd.observedFps)}/${"%.1f".format(wd.expectedFps)})"
                            )
                        }
                        ZslWatchdogDecision.TRANSIENT_PAUSE -> {
                            val cdMs = zslPolicy.recordTransientPause(r.key, now, wd.maxExposureNs.takeIf { it > 0L } ?: exposureNsPreview)
                            logInfo("ZSL transient pause (${cdMs / 1000}s) on ${r.label}: ${wd.reason}")
                            zslStreamingNow = false
                            zslRing.clear()
                            protect { repeatPreview() }
                            return
                        }
                        ZslWatchdogDecision.STALLED_DELIVERY -> {
                            val permanent = zslPolicy.recordStalledDelivery(r.key, now)
                            val tag = if (permanent) "permanently disabled" else "transiently paused"
                            logInfo("ZSL stalled RAW delivery ($tag) on ${r.label}: ${wd.reason}")
                            zslStreamingNow = false
                            zslRing.clear()
                            protect { repeatPreview() }
                            return
                        }
                        ZslWatchdogDecision.CONTINUE -> Unit
                    }
                } else if (!zslStreamingNow && zslEnabledPref && shot == null && pendingPrecapture == null &&
                    controls.iso == null && computationalMode != ComputationalMode.SINGLE_FRAME &&
                    !thermalConstrained() && activeRawSize != null && activeReaderMaxImages >= 6 &&
                    (activeStreamMode == SessionStreamMode.DIRECT_PREVIEW_RAW ||
                        activeStreamMode == SessionStreamMode.PHYSICAL_BOTH_PREVIEW_RAW) &&
                    r.syncMaxLatency == C.SYNC_MAX_LATENCY_PER_FRAME_CONTROL &&
                    zslPolicy.consumeReadyToResume(r.key, now, exposureNsPreview, effIsoPreview)
                ) {
                    logInfo("ZSL transient pause cleared on ${r.label}; resuming pre-shutter buffering")
                    protect { repeatPreview() }
                    return
                }
                val aeState = v[R.CONTROL_AE_STATE]
                lastAeState = aeState
                val sensorIso = v[R.SENSOR_SENSITIVITY]
                val exposureNs = v[R.SENSOR_EXPOSURE_TIME]
                val postRawBoost = v[R.CONTROL_POST_RAW_SENSITIVITY_BOOST]
                val focalMm = v[R.LENS_FOCAL_LENGTH]
                if (sensorIso != null && sensorIso > 0) lastMeteredIso = sensorIso
                if (postRawBoost != null && postRawBoost > 0) lastMeteredBoost = postRawBoost
                if (exposureNs != null && exposureNs > 0L) lastMeteredShutterNs = exposureNs

                // Always keep latestAutoDecision fresh on every preview frame in AUTO mode so
                // shutter press immediately captures with settled exposure & exact limits.
                if (controls.iso == null && sensorIso != null && sensorIso > 0 && exposureNs != null && exposureNs > 0L) {
                    val isoRange = r.isoRange
                    val expRange = r.exposureRangeNs
                    latestAutoDecision = AutoExposureSolver.solve(
                        meteredSensorIso = sensorIso,
                        meteredBoost = postRawBoost ?: 100,
                        meteredShutterNs = exposureNs,
                        hwIsoMin = isoRange?.lower ?: 100,
                        hwIsoMax = isoRange?.upper ?: maxOf(sensorIso, 3200),
                        hwShutterMinNs = expRange?.lower ?: 100_000L,
                        hwShutterMaxNs = expRange?.upper ?: maxOf(exposureNs, 250_000_000L),
                        supportsManualSensor = r.manual(),
                        equivFocalMm = r.equiv(focalMm ?: r.focal),
                        limits = autoLimits
                    )
                } else if (controls.iso != null) {
                    latestAutoDecision = null
                }

                // Complete bounded AE precapture sequence once converged/locked/flash-required.
                val pre = pendingPrecapture
                if (pre != null && pre.token == generation) {
                    val settled = aeState == R.CONTROL_AE_STATE_CONVERGED ||
                        aeState == R.CONTROL_AE_STATE_LOCKED ||
                        aeState == R.CONTROL_AE_STATE_FLASH_REQUIRED ||
                        (now - pre.startedMs) >= 450L
                    if (settled) {
                        pendingPrecapture = null
                        pre.gateHeld = false
                        pre.lifecycle.precaptureMs = (now - pre.startedMs).coerceAtLeast(0L)
                        fireStillNow(pre.captureId, pre.lifecycle, pre.rotation, pre.options, pre.startedMs)
                    }
                }

                if (now - lastRead >= 200 || !seen) {
                    val activeId = resolved.activePhysicalId
                    lastActivePhysicalId = activeId
                    val resAwbMode = v[R.CONTROL_AWB_MODE]
                    val resAwbState = v[R.CONTROL_AWB_STATE]
                    if (resAwbMode != null && resAwbMode != Q.CONTROL_AWB_MODE_OFF &&
                        resAwbState != R.CONTROL_AWB_STATE_SEARCHING
                    ) {
                        wbFallbackCache.recordCoherentHalState(
                            routeKey = r.key,
                            gains = v[R.COLOR_CORRECTION_GAINS],
                            ccm = v[R.COLOR_CORRECTION_TRANSFORM],
                            neutral = v[R.SENSOR_NEUTRAL_COLOR_POINT]
                        )
                    }
                    val activeCal = if (resolved.characteristics === r.c) {
                        r.colorCalibration
                    } else {
                        SensorColorCalibration.fromCharacteristics(r.key, resolved.characteristics) ?: r.colorCalibration
                    }
                    val manualSolvedOk = controls.kelvin != null &&
                        ManualWhiteBalance.solveKelvin(activeCal, controls.kelvin!!) != null
                    val kelvinRead = if (manualSolvedOk) {
                        controls.kelvin
                    } else {
                        ManualWhiteBalance.estimateCctKelvin(
                            cal = activeCal,
                            neutralColorPoint = v[R.SENSOR_NEUTRAL_COLOR_POINT],
                            gains = v[R.COLOR_CORRECTION_GAINS]
                        )
                    }
                    onReadings(
                        r,
                        Reading(
                            iso = sensorIso,
                            ns = exposureNs,
                            focus = v[R.LENS_FOCUS_DISTANCE],
                            aperture = v[R.LENS_APERTURE],
                            mm = focalMm,
                            wb = v[R.CONTROL_AWB_MODE],
                            ae = aeState,
                            af = v[R.CONTROL_AF_STATE],
                            active = activeId,
                            fps = 1000f * liveFrames / maxOf(1L, now - lastRead),
                            compensation = v[R.CONTROL_AE_EXPOSURE_COMPENSATION],
                            kelvin = kelvinRead,
                            postRawBoost = postRawBoost,
                            autoExposure = latestAutoDecision
                        )
                    )
                    liveFrames = 0
                    lastRead = now
                }
                if ((seen && ready) || shot != null) return
                seen = true
                ready = true
                recoveryAttemptsThisGeneration = 0
                if (trace != null) {
                    val firstFrameMs = now - trace.repeatStartMs
                    val totalMs = now - trace.startMs
                    logInfo(
                        "First frame #${result.frameNumber} on ${r.label} [${trace.mode}]: " +
                            "total=${totalMs}ms (teardown=${trace.teardownMs}ms, open=${trace.openMs}ms, " +
                            "config=${trace.configMs}ms, firstFrame=${firstFrameMs}ms)"
                    )
                } else {
                    logInfo("Preview frame ${result.frameNumber} on ${route?.label}")
                }
                val size = when {
                    reader == null -> "Preview only · RAW unavailable"
                    activeStreamMode.requiresRuntimeOpticalVerification && !logicalZoomOpticalVerified ->
                        "Verifying optical lens…"
                    else -> "${reader!!.width} × ${reader!!.height} RAW"
                }
                publish("$size · ISP preview", CameraPhase.RUNNING)
            }

            override fun onCaptureFailed(s: CameraCaptureSession, q: Q, f: CaptureFailure) {
                if (s !== session) return
                consecutivePreviewFailures++
                // MediaTek/ColorOS HALs routinely emit 1-2 transient REASON_FLUSHED/ERROR frames
                // right after session creation or lens switch; never poison startup readiness on a
                // single transient drop while subsequent preview frames succeed.
                if (!ready) {
                    diagnosticsLog.recordEvent(
                        category = "preview_failure",
                        message = "Startup preview frame failed (reason=${f.reason}, count=$consecutivePreviewFailures)",
                        fields = JSONObject()
                            .put("generation", generation)
                            .put("routeKey", route?.key ?: JSONObject.NULL)
                            .put("reason", f.reason)
                            .put("consecutive", consecutivePreviewFailures)
                    )
                    if (consecutivePreviewFailures >= 5) {
                        publish("Preview request failed · ${f.reason}", CameraPhase.FAILED)
                    }
                }
            }
        }
        try {
            current.setRepeatingRequest(req, cb, queue)
        } catch (e: Exception) {
            if (wantZsl) {
                logInfo("ZSL setRepeatingRequest failed on ${activeRoute.label}: ${e.message}; falling back to preview-only")
                zslPolicy.disablePermanently(activeRoute.key)
                zslStreamingNow = false
                zslWatchdog.disarm()
                zslRing.clear()
                current.setRepeatingRequest(request(false, includeZslRaw = false), cb, queue)
            } else {
                throw e
            }
        }
    }

    fun applyAutoLimits(limits: AutoExposureLimits) {
        queue.post {
            autoLimits = limits
        }
    }

    fun applyComputationalSettings(mode: ComputationalMode, frames: BurstFrameCount, zsl: Boolean) {
        queue.post {
            val zslChanged = (zslEnabledPref != zsl) ||
                ((computationalMode == ComputationalMode.SINGLE_FRAME) != (mode == ComputationalMode.SINGLE_FRAME))
            computationalMode = mode
            burstFrameCount = frames
            zslEnabledPref = zsl
            if (zslChanged && ready && shot == null && pendingPrecapture == null && session != null) {
                protect { repeatPreview() }
            }
        }
    }

    fun updateTelemetry(telemetry: PreviewTelemetry) {
        latestTelemetry = telemetry
    }

    fun updateGyroMotion(radPerSec: Double) {
        latestGyroRadPerSec = if (radPerSec.isFinite() && radPerSec >= 0.0) radPerSec else 0.0
    }

    fun apply(value: Controls) {
        queue.post {
            if (shot == null && pendingPrecapture == null && session != null) protect {
                val refocus = (value.point != controls.point || value.locked != controls.locked)
                val wbChanged = (value.kelvin != controls.kelvin || value.wb != controls.wb)
                controls = value
                if (value.iso != null) latestAutoDecision = null
                if (wbChanged && zslStreamingNow) {
                    zslRing.clear()
                }
                if (refocus) {
                    val token = ++focusSequence
                    if (value.focus == null) {
                        session?.capture(request(false, afTrigger = Q.CONTROL_AF_TRIGGER_CANCEL), null, queue)
                        if (value.point != null || value.locked) {
                            session?.capture(request(false, afTrigger = Q.CONTROL_AF_TRIGGER_START), null, queue)
                        }
                    }
                    val current = generation
                    if (!value.locked && value.point != null) {
                        queue.postDelayed({
                            if (current == generation && token == focusSequence && shot == null && pendingPrecapture == null) {
                                controls = controls.copy(point = null)
                                protect { repeatPreview() }
                            }
                        }, 3000)
                    }
                }
                repeatPreview()
            }
        }
    }

    fun triggerAutofocus() {
        queue.post {
            if (shot == null && pendingPrecapture == null && session != null) protect {
                controls = controls.copy(focus = null, locked = false, point = null)
                session?.capture(request(false, afTrigger = Q.CONTROL_AF_TRIGGER_CANCEL), null, queue)
                session?.capture(request(false, afTrigger = Q.CONTROL_AF_TRIGGER_START), null, queue)
                repeatPreview()
            }
        }
    }

    @Suppress("DEPRECATION")
    private fun physicalResults(result: TotalCaptureResult): Map<String, R> =
        if (Build.VERSION.SDK_INT >= 31) result.physicalCameraTotalResults else result.physicalCameraResults

    private fun tagMatches(q: Q, pending: Shot, token: Int): Boolean {
        val tag = q.tag as? CaptureRequestTag ?: return false
        return tag.captureId == pending.captureId && tag.generation == token
    }

    fun capture(rotation: Int, options: Options) {
        queue.post {
            val now = SystemClock.elapsedRealtime()
            val captureId = CaptureIdGenerator.next()
            val r = route
            val lifecycle = CaptureLifecycleRecord(
                captureId = captureId,
                sessionGeneration = generation,
                openCameraId = r?.openId ?: "none",
                physicalCameraId = r?.physical,
                routeKey = r?.key ?: "none",
                focalLengthMm = r?.focal,
                equivFocalMm = r?.equiv()?.roundToInt(),
                mode = if (controls.iso != null) "MANUAL" else "AUTO",
                computationalMode = computationalMode.name,
                captureFormat = options.captureFormat.shortLabel,
                startedElapsedMs = now
            ).apply {
                requestedIso = controls.iso
                requestedShutterNs = controls.ns
                zslEnabled = zslEnabledPref
                zslStreaming = zslStreamingNow
                queueDepthAtStart = processingQueue.pendingCount
                stagingCountAtStart = stagingCount.get()
                nativeBackendRequested = ProcessingBackend.entries[options.backend.coerceIn(0, ProcessingBackend.entries.lastIndex)]
                    .shortLabel.lowercase()
                noteReaderOutstanding(readerOutstanding.get(), READER_MAX_IMAGES)
            }

            val rejectPair: Pair<String, String>? = when {
                !active -> "not_active" to "Camera inactive"
                r == null -> "no_route" to "No lens selected"
                !ready -> "not_ready" to "Camera still configuring · try again"
                shot != null -> "capture_in_flight" to "Capture already in progress"
                pendingPrecapture != null -> "precapture_active" to "Metering in progress"
                reader == null -> "no_raw_reader" to "RAW unavailable on this lens"
                activeStreamMode.requiresRuntimeOpticalVerification && !logicalZoomOpticalVerified ->
                    "optical_lens_unverified" to "Optical RAW unavailable on this lens"
                session == null -> "no_session" to "Camera session unavailable · recovering"
                device == null -> "no_device" to "Camera device closed · recovering"
                totalPendingCount() >= processingQueue.maxDepth() -> {
                    val code = if (thermalConstrained()) "queue_full_thermal" else "queue_full"
                    val banner = if (thermalConstrained()) "Thermal queue limit · wait a moment"
                    else "Processing queue full · wait a moment"
                    code to banner
                }
                else -> null
            }

            if (rejectPair != null) {
                val (code, banner) = rejectPair
                lifecycle.failureReason = code
                lifecycle.totalMs = 0L
                lifecycle.transition(CaptureState.REJECTED, code, now)
                diagnosticsLog.recordCapture(lifecycle, "terminal")
                logInfo("Shutter rejected ($captureId): $code")
                publish(banner, phase)
                onCaptured(false, null, null)
                if ((code == "no_session" || code == "no_device") && active && r != null) {
                    recoverSession(code)
                }
                return@post
            }

            stagingCount.incrementAndGet()
            onCaptureAccepted(captureId)
            val needsPrecapture = controls.iso == null && !controls.locked &&
                lastAeState == R.CONTROL_AE_STATE_SEARCHING
            if (needsPrecapture) {
                val pre = PendingPrecapture(captureId, generation, rotation, options, now, lifecycle)
                pendingPrecapture = pre
                lifecycle.transition(CaptureState.PRECAPTURE, "ae_searching", now)
                publish("Metering…", CameraPhase.RUNNING)
                protect {
                    val activeSession = requireNotNull(session) { "Session closed before precapture" }
                    activeSession.capture(
                        request(false, aePrecapture = Q.CONTROL_AE_PRECAPTURE_TRIGGER_START),
                        null,
                        queue
                    )
                    queue.postDelayed({
                        if (pendingPrecapture === pre && generation == pre.token) {
                            pendingPrecapture = null
                            pre.gateHeld = false
                            val tNow = SystemClock.elapsedRealtime()
                            pre.lifecycle.precaptureMs = (tNow - pre.startedMs).coerceAtLeast(0L)
                            fireStillNow(pre.captureId, pre.lifecycle, pre.rotation, pre.options, pre.startedMs)
                        }
                    }, 460L)
                }
            } else {
                fireStillNow(captureId, lifecycle, rotation, options, now)
            }
        }
    }

    private fun fireStillNow(
        captureId: String,
        lifecycle: CaptureLifecycleRecord,
        rotation: Int,
        options: Options,
        startMs: Long
    ) {
        var permitTransferred = false
        try {
            val r = requireNotNull(route) { "Route unavailable" }
            val activeSession = requireNotNull(session) { "CaptureSession unavailable" }
            requireNotNull(device) { "CameraDevice unavailable" }
            requireNotNull(reader) { "RAW ImageReader unavailable" }
            val token = generation
            val isAuto = controls.iso == null
            val autoDecision = if (isAuto) latestAutoDecision else null
            val autoOverride = autoDecision?.takeIf { it.overrideActive && r.manual() }
            val isoRange = r.isoRange
            val expRange = r.exposureRangeNs
            val telemetrySnap = latestTelemetry
            val gyroSnap = latestGyroRadPerSec
            val burstPlan = BurstPlanner.plan(
                mode = computationalMode,
                isManualMode = !isAuto,
                isRawOnly = options.format == 1,
                supportsManualSensor = r.manual(),
                syncMaxLatency = r.syncMaxLatency ?: -1,
                meteredSensorIso = lastMeteredIso,
                meteredBoost = lastMeteredBoost,
                meteredShutterNs = lastMeteredShutterNs,
                autoDecision = autoDecision,
                hwIsoMin = isoRange?.lower ?: 100,
                hwIsoMax = isoRange?.upper ?: 19200,
                hwShutterMinNs = expRange?.lower ?: 100_000L,
                hwShutterMaxNs = expRange?.upper ?: 30_000_000_000L,
                telemetry = telemetrySnap,
                equivFocalMm = r.equiv(),
                thermalConstrained = thermalConstrained(),
                manualFrameCount = burstFrameCount,
                superResScale = options.superResScale,
                gyroRadPerSec = gyroSnap
            )
            val now = SystemClock.elapsedRealtime()
            val shutterResponseMs = (now - startMs).coerceAtLeast(0L)

            // Zero-copy detach of fresh pre-shutter ZSL frames ONLY when exposure-compatible with
            // the burst plan, ISO ceiling, and shutter limit.
            val zslCriteria = ZslFrameCriteria(
                expectedIso = burstPlan.targetIso ?: autoOverride?.targetIso ?: lastMeteredIso,
                expectedNs = burstPlan.targetShutterNs ?: autoOverride?.targetShutterNs ?: lastMeteredShutterNs,
                maxIsoLimit = if (isAuto) autoLimits.isoLimit.maxIso else null,
                maxExposureNs = if (isAuto) autoLimits.minShutter.maxExposureNs else null,
                aeOverrideActive = autoOverride != null,
                exposureOffsetEv = burstPlan.exposureOffsetEv,
                isManualMode = !isAuto,
                expectedActivePhysicalId = r.targetPhysicalId ?: lastActivePhysicalId
            )
            val canUseZsl = zslStreamingNow && !zslRing.oomEncountered && !zslRing.headroomPaused &&
                burstPlan.isBurst && isAuto && kotlin.math.abs(burstPlan.exposureOffsetEv) < 0.12
            val zslTake = if (canUseZsl) {
                zslRing.takeFresh(
                    maxFrames = burstPlan.baseFrames,
                    nowElapsedMs = now,
                    criteria = zslCriteria
                )
            } else ZslTakeResult(emptyList(), 0)
            val preFrames = zslTake.frames
            if (zslTake.rejectedIncompatibleCount > 0) {
                logInfo(
                    "Rejected ${zslTake.rejectedIncompatibleCount} exposure-incompatible ZSL frame(s) " +
                        "(expectedISO=${zslCriteria.expectedIso}, maxISO=${zslCriteria.maxIsoLimit}, " +
                        "override=${zslCriteria.aeOverrideActive}); using post-shutter burst"
                )
            }
            val hasValidZslRef = preFrames.any { it.hasDngMetadata }
            var remBase = (burstPlan.baseFrames - preFrames.size).coerceAtLeast(0)
            // Always capture >= 1 TEMPLATE_STILL_CAPTURE frame if ZSL preview results lack DNG metadata
            if (preFrames.isNotEmpty() && !hasValidZslRef && remBase == 0) {
                remBase = 1
            }
            val remShort = burstPlan.shortFrames
            val postExpected = remBase + remShort

            lifecycle.requestedFrames = burstPlan.frameCount
            lifecycle.requestedBaseFrames = burstPlan.baseFrames
            lifecycle.requestedShortFrames = burstPlan.shortFrames
            lifecycle.requestedIso = controls.iso ?: burstPlan.targetIso ?: autoOverride?.targetIso ?: lastMeteredIso
            lifecycle.requestedShutterNs = controls.ns ?: burstPlan.targetShutterNs ?: autoOverride?.targetShutterNs ?: lastMeteredShutterNs
            lifecycle.zslPreFramesUsed = preFrames.size
            lifecycle.zslRejectedCount = zslTake.rejectedIncompatibleCount
            lifecycle.transition(CaptureState.ACQUIRING, burstPlan.reason, now)

            val pending = Shot(
                captureId = captureId,
                sessionGeneration = token,
                lifecycle = lifecycle,
                start = startMs,
                shutterResponseMs = shutterResponseMs,
                orientation = orientation(r.sensorOrientation, rotation),
                controls = controls,
                wbSnapshot = buildCaptureWbSnapshot(r, controls, lastActivePhysicalId),
                options = options,
                autoLimits = autoLimits,
                autoDecision = autoDecision,
                burstPlan = burstPlan,
                telemetryAtTrigger = telemetrySnap,
                zslPreFrames = preFrames,
                zslRejectedCount = zslTake.rejectedIncompatibleCount,
                postExpectedCount = postExpected,
                expectedRawSize = activeRawSize ?: r.effectiveRaw,
                streamMode = activeStreamMode,
                gateHeld = true
            )
            shot = pending
            permitTransferred = true

            if (burstPlan.isBurst) {
                // Pure ZSL fast path: all required frames already captured pre-shutter!
                if (postExpected == 0 && preFrames.isNotEmpty()) {
                    logInfo("ZSL instant capture ($captureId) on ${r.label}: ${preFrames.size}f from ring buffer in ${SystemClock.elapsedRealtime() - startMs}ms")
                    finalizeBurst(pending, r)
                    return
                }

                val capBanner = when {
                    burstPlan.isMixedHdr && preFrames.isNotEmpty() ->
                        "ZSL ${preFrames.size}f + ${remBase}+${remShort}× HDR…"
                    burstPlan.isMixedHdr ->
                        "Capturing ${burstPlan.baseFrames}+${burstPlan.shortFrames}× HDR RAW…"
                    preFrames.isNotEmpty() ->
                        "ZSL ${preFrames.size}f + ${remBase}× RAW…"
                    else ->
                        "Capturing ${burstPlan.frameCount}× RAW…"
                }
                publish(capBanner, CameraPhase.RUNNING)
                val baseReqs = List(remBase) { idx ->
                    request(
                        still = true,
                        autoOverride = autoOverride,
                        burstLockIso = if (burstPlan.useManualLock) burstPlan.targetIso else null,
                        burstLockNs = if (burstPlan.useManualLock) burstPlan.targetShutterNs else null,
                        burstLockAeAwb = true,
                        tag = CaptureRequestTag(captureId, token, idx, isShortBracket = false),
                        wbOverride = pending.wbSnapshot
                    )
                }
                val shortReqs = if (burstPlan.isMixedHdr && remShort > 0) {
                    List(remShort) { idx ->
                        request(
                            still = true,
                            autoOverride = autoOverride,
                            burstLockIso = burstPlan.shortIso,
                            burstLockNs = burstPlan.shortShutterNs,
                            burstLockAeAwb = true,
                            tag = CaptureRequestTag(captureId, token, remBase + idx, isShortBracket = true),
                            wbOverride = pending.wbSnapshot
                        )
                    }
                } else emptyList()
                val reqs = baseReqs + shortReqs
                lifecycle.requestsSubmitted = reqs.size

                val burstCb = object : CameraCaptureSession.CaptureCallback() {
                    override fun onCaptureStarted(
                        s: CameraCaptureSession,
                        q: Q,
                        timestamp: Long,
                        frameNumber: Long
                    ) {
                        if (s !== session || token != generation || shot !== pending || pending.finalized) return
                        if (!tagMatches(q, pending, token)) return
                        pending.expectedTimestamps.add(timestamp)
                        pending.lifecycle.captureStartedCount++
                    }

                    override fun onCaptureCompleted(s: CameraCaptureSession, q: Q, result: TotalCaptureResult) {
                        if (s !== session || token != generation || shot !== pending || pending.finalized) return
                        val tag = q.tag as? CaptureRequestTag ?: return
                        if (tag.captureId != pending.captureId || tag.generation != token) return
                        pending.lifecycle.resultsReceived++
                        protect {
                            val resolved = SensorCalibrationResolver.resolve(
                                route = r,
                                streamMode = pending.streamMode,
                                logicalResult = result,
                                physicalResults = physicalResults(result),
                                characteristicsById = survey.characteristicsById
                            )
                            resolved.activePhysicalId?.let { survey.recordObservedActivePhysical(r.key, it) }
                            if (!resolved.verifiedOpticalMatch) {
                                val reason = resolved.mismatchReason ?: "physical_sensor_mismatch"
                                logInfo("Rejected burst frame ($captureId) due to sensor mismatch: $reason")
                                recordCamera2Error("burst(${r.key}): $reason")
                                pending.failedFrames++
                                if (pending.completedFrames + pending.failedFrames >= pending.postExpectedCount) {
                                    if (pending.bestImage != null || pending.zslPreFrames.isNotEmpty()) {
                                        finalizeBurst(pending, r)
                                    } else {
                                        failureCount++
                                        discard(reason = reason, terminalState = CaptureState.FAILED)
                                        publish("Capture failed · optical sensor mismatch", CameraPhase.RUNNING)
                                    }
                                }
                                return@protect
                            }
                            onBurstResult(pending, r, result, resolved, tag.isShortBracket)
                        }
                    }

                    override fun onCaptureBufferLost(
                        s: CameraCaptureSession,
                        q: Q,
                        target: Surface,
                        frameNumber: Long
                    ) {
                        if (s !== session || token != generation || shot !== pending || pending.finalized) return
                        if (!tagMatches(q, pending, token)) return
                        if (target != reader?.surface) return
                        pending.lifecycle.bufferLostCount++
                        pending.failedFrames++
                        logInfo("Burst RAW buffer lost ($captureId, frame=$frameNumber); ${pending.completedFrames} ok, ${pending.failedFrames} failed")
                        if (pending.completedFrames + pending.failedFrames >= pending.postExpectedCount) {
                            if (pending.bestImage != null || pending.zslPreFrames.isNotEmpty()) {
                                pending.lifecycle.fallbackUsed = "partial_burst_after_buffer_lost"
                                protect { finalizeBurst(pending, r) }
                            } else {
                                failureCount++
                                discard(reason = "burst_raw_buffer_lost", terminalState = CaptureState.FAILED, recoveryOutcome = "session_recovery")
                                publish("Capture failed · RAW buffer dropped", CameraPhase.RUNNING)
                                recoverSession("burst_raw_buffer_lost")
                            }
                        }
                    }

                    override fun onCaptureFailed(s: CameraCaptureSession, q: Q, f: CaptureFailure) {
                        if (s !== session || token != generation || shot !== pending || pending.finalized) return
                        if (!tagMatches(q, pending, token)) return
                        pending.failedFrames++
                        logInfo("Burst frame failed ($captureId, reason=${f.reason}); ${pending.completedFrames} ok, ${pending.failedFrames} failed")
                        if (pending.completedFrames + pending.failedFrames >= pending.postExpectedCount) {
                            if (pending.bestImage != null || pending.zslPreFrames.isNotEmpty()) {
                                pending.lifecycle.fallbackUsed = "partial_burst_after_frame_failure"
                                protect { finalizeBurst(pending, r) }
                            } else {
                                failureCount++
                                discard(reason = "burst_capture_failed_${f.reason}", terminalState = CaptureState.FAILED)
                                publish("Capture failed · ${f.reason}", CameraPhase.RUNNING)
                            }
                        }
                    }

                    override fun onCaptureSequenceAborted(s: CameraCaptureSession, sequenceId: Int) {
                        if (s !== session || token != generation || shot !== pending || pending.finalized) return
                        if (pending.bestImage != null || pending.zslPreFrames.isNotEmpty()) {
                            pending.lifecycle.fallbackUsed = "partial_burst_after_abort"
                            protect { finalizeBurst(pending, r) }
                        } else {
                            failureCount++
                            discard(reason = "burst_sequence_aborted", terminalState = CaptureState.FAILED)
                            publish("Capture aborted", CameraPhase.RUNNING)
                        }
                    }
                }
                activeSession.captureBurst(reqs, burstCb, queue)
                logInfo(
                    "Submitted ($captureId) ${remBase}+${remShort}f post-shutter (ZSL=${preFrames.size}f) on ${r.label}: ${burstPlan.reason} " +
                        "(lock=${burstPlan.useManualLock}, baseISO=${burstPlan.targetIso}, " +
                        "baseShutter=${ShutterSpeedScale.formatNanos(burstPlan.targetShutterNs)}, " +
                        "shortISO=${burstPlan.shortIso}, shortShutter=${ShutterSpeedScale.formatNanos(burstPlan.shortShutterNs)}, " +
                        "recovery=+${"%.2f".format(burstPlan.recoveryEv)} EV)"
                )
                val frameNs = burstPlan.targetShutterNs ?: autoOverride?.targetShutterNs ?: lastMeteredShutterNs ?: 33_333_333L
                val timeoutMs = maxOf(8_000L, 4_000L + postExpected * maxOf(120L, frameNs / 1_000_000L * 2L))
                queue.postDelayed({
                    if (token == generation && shot === pending && !pending.finalized) {
                        if (pending.bestImage != null || pending.zslPreFrames.isNotEmpty()) {
                            logInfo("Burst timeout ($captureId) with ${pending.completedFrames}/${pending.postExpectedCount} post frames; finalizing partial burst")
                            pending.lifecycle.fallbackUsed = if (pending.completedFrames + pending.zslPreFrames.size <= 1) {
                                "single_frame_fallback_timeout"
                            } else {
                                "partial_burst_timeout"
                            }
                            protect { finalizeBurst(pending, r) }
                        } else {
                            failureCount++
                            discard(
                                reason = "burst_timeout_0_of_${pending.postExpectedCount}_frames",
                                terminalState = CaptureState.FAILED,
                                recoveryOutcome = "session_recovery"
                            )
                            publish("Timed out waiting for burst RAW frames", CameraPhase.RUNNING)
                            recoverSession("burst_timeout")
                        }
                    }
                }, timeoutMs)
                return
            }

            publish("Capturing RAW…", CameraPhase.RUNNING)
            pending.singleMatcher = SingleFrameRawMatcher(
                maxPendingImages = 3,
                onClose = { closeTrackedImage(it) },
                onRouteStrayZsl = { zslRing.onRepeatingImage(it, r) }
            )
            val stillTag = CaptureRequestTag(captureId, token, 0, isShortBracket = false)
            val stillReq = request(still = true, autoOverride = autoOverride, tag = stillTag, wbOverride = pending.wbSnapshot)
            lifecycle.requestsSubmitted = 1
            val callback = object : CameraCaptureSession.CaptureCallback() {
                override fun onCaptureStarted(
                    s: CameraCaptureSession,
                    q: Q,
                    timestamp: Long,
                    frameNumber: Long
                ) {
                    if (s !== session || token != generation || shot !== pending || pending.finalized) return
                    if (!tagMatches(q, pending, token)) return
                    pending.expectedTimestamps.add(timestamp)
                    pending.singleMatcher?.onCaptureStarted(timestamp)
                    pending.lifecycle.captureStartedCount++
                }

                override fun onCaptureCompleted(s: CameraCaptureSession, q: Q, result: TotalCaptureResult) {
                    if (s !== session || token != generation || shot !== pending || pending.finalized) return
                    if (!tagMatches(q, pending, token)) return
                    pending.lifecycle.resultsReceived++
                    protect {
                        val resolved = SensorCalibrationResolver.resolve(
                            route = r,
                            streamMode = pending.streamMode,
                            logicalResult = result,
                            physicalResults = physicalResults(result),
                            characteristicsById = survey.characteristicsById
                        )
                        resolved.activePhysicalId?.let { survey.recordObservedActivePhysical(r.key, it) }
                        if (!resolved.verifiedOpticalMatch) {
                            val reason = resolved.mismatchReason ?: "physical_sensor_mismatch"
                            recordCamera2Error("single(${r.key}): $reason")
                            failureCount++
                            discard(reason = reason, terminalState = CaptureState.FAILED)
                            publish("Capture failed · optical sensor mismatch", CameraPhase.RUNNING)
                            return@protect
                        }
                        pending.logical = result
                        pending.result = resolved.result
                        pending.sensorCharacteristics = resolved.characteristics
                        pending.activePhysicalId = resolved.activePhysicalId
                        match(pending, r)
                    }
                }

                override fun onCaptureBufferLost(
                    s: CameraCaptureSession,
                    q: Q,
                    target: Surface,
                    frameNumber: Long
                ) {
                    if (s !== session || token != generation || shot !== pending || pending.finalized) return
                    if (!tagMatches(q, pending, token)) return
                    if (target != reader?.surface) return
                    pending.lifecycle.bufferLostCount++
                    pending.failedFrames++
                    failureCount++
                    val shouldRecover = readerOutstanding.get() > 0
                    discard(
                        reason = "single_frame_raw_buffer_lost",
                        terminalState = CaptureState.FAILED,
                        recoveryOutcome = if (shouldRecover) "session_recovery" else "returned_idle"
                    )
                    publish("Capture failed · RAW buffer dropped", CameraPhase.RUNNING)
                    if (shouldRecover) recoverSession("single_frame_buffer_lost")
                }

                override fun onCaptureFailed(s: CameraCaptureSession, q: Q, f: CaptureFailure) {
                    if (s !== session || token != generation || shot !== pending || pending.finalized) return
                    if (!tagMatches(q, pending, token)) return
                    pending.failedFrames++
                    failureCount++
                    discard(reason = "single_frame_failed_${f.reason}", terminalState = CaptureState.FAILED)
                    publish("Capture failed · ${f.reason}", CameraPhase.RUNNING)
                }

                override fun onCaptureSequenceAborted(s: CameraCaptureSession, sequenceId: Int) {
                    if (s !== session || token != generation || shot !== pending || pending.finalized) return
                    failureCount++
                    discard(reason = "single_frame_aborted", terminalState = CaptureState.FAILED)
                    publish("Capture aborted", CameraPhase.RUNNING)
                }
            }
            if (autoOverride != null && r.syncMaxLatency != C.SYNC_MAX_LATENCY_PER_FRAME_CONTROL) {
                val warmupReq = request(still = false, autoOverride = autoOverride, wbOverride = pending.wbSnapshot)
                activeSession.captureBurst(listOf(warmupReq, stillReq), callback, queue)
            } else {
                activeSession.capture(stillReq, callback, queue)
            }
            val expectedNs = maxOf(controls.ns ?: 0L, autoOverride?.targetShutterNs ?: 0L)
            val singleTimeoutMs = maxOf(6_000L, 3_000L + (expectedNs / 1_000_000L) * 2L)
            queue.postDelayed({
                if (token == generation && shot === pending && !pending.finalized) {
                    failureCount++
                    val zeroActivity = pending.lifecycle.imagesReceived == 0 && pending.lifecycle.resultsReceived == 0
                    discard(
                        reason = "single_frame_timeout(started=${pending.lifecycle.captureStartedCount},res=${pending.lifecycle.resultsReceived},img=${pending.lifecycle.imagesReceived},pairFail=${pending.lifecycle.timestampPairingFailures})",
                        terminalState = CaptureState.FAILED,
                        recoveryOutcome = if (zeroActivity) "session_recovery" else "returned_idle"
                    )
                    publish("Timed out waiting for RAW frame", CameraPhase.RUNNING)
                    if (zeroActivity) recoverSession("single_frame_timeout")
                }
            }, singleTimeoutMs)
        } catch (t: Throwable) {
            runCatching { Log.e(TAG, "fireStillNow failed ($captureId): ${t.message}", t) }
            if (t is OutOfMemoryError && zslStreamingNow) {
                route?.let { zslPolicy.disablePermanently(it.key) }
                zslStreamingNow = false
                zslWatchdog.disarm()
                zslRing.clear()
            }
            val errMsg = t.message ?: t.javaClass.simpleName
            if (!permitTransferred) {
                stagingCount.decrementAndGet().coerceAtLeast(0)
                lifecycle.failureReason = "submit_failed: $errMsg"
                lifecycle.totalMs = (SystemClock.elapsedRealtime() - startMs).coerceAtLeast(0L)
                lifecycle.transition(CaptureState.FAILED, errMsg, SystemClock.elapsedRealtime())
                diagnosticsLog.recordCapture(lifecycle, "terminal")
                onCaptured(false, null, null)
            }
            failureCount++
            discard(reason = "submit_failed: $errMsg", terminalState = CaptureState.FAILED)
            publish("Camera · $errMsg", if (ready) CameraPhase.RUNNING else CameraPhase.FAILED)
        }
    }

    private fun extractRawBuffer(
        img: Image,
        sensorChars: C,
        result: R,
        isShortBracket: Boolean = false,
        activePhysicalId: String? = null
    ): BurstFrameData {
        val w = img.width
        val h = img.height
        val plane = img.planes[0]
        val rowStride = plane.rowStride
        val packedRowBytes = w * 2
        val frameBytes = packedRowBytes * h
        val dst = ByteBuffer.allocateDirect(frameBytes).order(ByteOrder.nativeOrder())
        val src = plane.buffer.duplicate()
        if (rowStride == packedRowBytes && src.capacity() >= frameBytes) {
            src.position(0)
            src.limit(frameBytes)
            dst.put(src)
        } else {
            for (y in 0 until h) {
                val off = y * rowStride
                src.limit(off + packedRowBytes)
                src.position(off)
                dst.put(src)
            }
        }
        dst.flip()

        val dynBlack = result[R.SENSOR_DYNAMIC_BLACK_LEVEL]
        val black = FloatArray(4)
        if (dynBlack != null && dynBlack.size >= 4) {
            for (i in 0..3) black[i] = dynBlack[i]
        } else {
            val staticBl = sensorChars[C.SENSOR_BLACK_LEVEL_PATTERN]
            for (i in 0..3) black[i] = staticBl?.getOffsetForIndex(i % 2, i / 2)?.toFloat() ?: 64f
        }
        val white = (result[R.SENSOR_DYNAMIC_WHITE_LEVEL] ?: sensorChars[C.SENSOR_INFO_WHITE_LEVEL] ?: 1023).toFloat()
        val expNs = result[R.SENSOR_EXPOSURE_TIME] ?: 1L
        val sensorIso = result[R.SENSOR_SENSITIVITY] ?: 100
        val boost = (result[R.CONTROL_POST_RAW_SENSITIVITY_BOOST] ?: 100).coerceAtLeast(100)
        val effIso = (sensorIso * (boost / 100.0)).roundToInt().coerceAtLeast(1)
        val noiseArr = result[R.SENSOR_NOISE_PROFILE]
        val noiseS = if (noiseArr != null && noiseArr.isNotEmpty() && noiseArr[0].first.isFinite()) {
            noiseArr[0].first.toFloat()
        } else 0f

        return BurstFrameData(
            buffer = dst,
            width = w,
            height = h,
            rowStrideBytes = packedRowBytes,
            exposureNs = expNs,
            effectiveIso = effIso,
            black = black,
            white = white,
            noiseS = noiseS,
            timestampNs = img.timestamp,
            isShortBracket = isShortBracket,
            activePhysicalId = activePhysicalId
        )
    }

    private fun onSingleFrameImage(p: Shot, r: Route, img: Image) {
        val ts = img.timestamp
        p.lifecycle.imagesReceived++
        val matcher = p.singleMatcher ?: run {
            closeTrackedImage(img)
            return
        }
        val prevFails = matcher.pairingFailures
        val matched = matcher.onImage(ts, img, zslStreamingNow)
        if (matcher.pairingFailures > prevFails) {
            p.lifecycle.timestampPairingFailures += (matcher.pairingFailures - prevFails)
            survey.log("Rejected mismatched single-frame RAW timestamp ($ts)")
        }
        if (matched != null && !p.finalized) {
            val result = p.result ?: run {
                closeTrackedImage(matched)
                return
            }
            val logical = requireNotNull(p.logical)
            p.finalized = true
            p.completedFrames = 1
            p.lifecycle.matchedFrames = 1
            p.singleMatcher = null
            dispatchMatchedCapture(
                p = p,
                r = r,
                image = matched,
                zslBuffer = null,
                zslWidth = matched.width,
                zslHeight = matched.height,
                result = result,
                logical = logical,
                sensorChars = p.sensorCharacteristics ?: r.c,
                resolvedActivePhysicalId = p.activePhysicalId,
                renderOptions = p.options,
                altFrames = emptyList(),
                burstCaptureMeta = null
            )
        }
    }

    private fun onBurstImage(p: Shot, r: Route, img: Image) {
        val ts = img.timestamp
        p.lifecycle.imagesReceived++
        val matched = p.pendingResults.remove(ts)
        if (matched != null) {
            ingestMatchedBurstFrame(p, r, img, matched.first, matched.second, matched.third)
        } else {
            // If all expected timestamps are known and this is clearly a stray repeating frame, don't fill pendingImages.
            if (p.expectedTimestamps.size >= p.postExpectedCount && ts !in p.expectedTimestamps) {
                if (zslStreamingNow) zslRing.onRepeatingImage(img, r, activeRawSize) else closeTrackedImage(img)
                return
            }
            // Keep pending unmatched map bounded to prevent ImageReader exhaustion, preferring to evict non-expected frames.
            if (p.pendingImages.size >= 3) {
                val victim = p.pendingImages.keys.firstOrNull { it !in p.expectedTimestamps }
                    ?: p.pendingImages.keys.first()
                val evictedExpected = victim in p.expectedTimestamps
                p.pendingImages.remove(victim)?.let { closeTrackedImage(it) }
                if (evictedExpected) {
                    p.lifecycle.timestampPairingFailures++
                    p.failedFrames++
                    if (p.completedFrames + p.failedFrames >= p.postExpectedCount) {
                        if (p.bestImage != null || p.zslPreFrames.isNotEmpty()) {
                            finalizeBurst(p, r)
                        }
                    }
                }
            }
            p.pendingImages[ts] = img
        }
    }

    private fun onBurstResult(p: Shot, r: Route, logical: TotalCaptureResult, resolved: ResolvedSensorFrame, isShortBracket: Boolean) {
        val ts = resolved.result[R.SENSOR_TIMESTAMP] ?: run {
            p.lifecycle.timestampPairingFailures++
            p.failedFrames++
            if (p.completedFrames + p.failedFrames >= p.postExpectedCount) {
                if (p.bestImage != null || p.zslPreFrames.isNotEmpty()) finalizeBurst(p, r)
            }
            return
        }
        val img = p.pendingImages.remove(ts)
        if (img != null) {
            ingestMatchedBurstFrame(p, r, img, logical, resolved, isShortBracket)
        } else {
            p.pendingResults[ts] = Triple(logical, resolved, isShortBracket)
        }
    }

    private fun ingestMatchedBurstFrame(
        p: Shot,
        r: Route,
        img: Image,
        logical: TotalCaptureResult,
        resolved: ResolvedSensorFrame,
        isShortBracket: Boolean
    ) {
        val res = resolved.result
        val sensorChars = resolved.characteristics
        val framePhysId = resolved.activePhysicalId
        val expectedSize = p.expectedRawSize ?: r.effectiveRaw
        if (expectedSize != null && (img.width != expectedSize.width || img.height != expectedSize.height)) {
            closeTrackedImage(img)
            p.failedFrames++
            if (p.completedFrames + p.failedFrames >= p.postExpectedCount) {
                if (p.bestImage != null || p.zslPreFrames.isNotEmpty()) {
                    finalizeBurst(p, r)
                } else {
                    failureCount++
                    discard(reason = "burst_geometry_mismatch", terminalState = CaptureState.FAILED)
                    publish("Capture failed · RAW geometry mismatch", CameraPhase.RUNNING)
                }
            }
            return
        }
        // Prevent cross-lens burst fusion: reject any frame whose physical sensor ID differs from reference!
        if (p.bestImage != null && p.bestActivePhysicalId != null && framePhysId != null &&
            framePhysId != p.bestActivePhysicalId
        ) {
            logInfo("Rejected cross-lens burst frame on ${r.label}: expected physical=${p.bestActivePhysicalId}, got=$framePhysId")
            closeTrackedImage(img)
            p.failedFrames++
            if (p.completedFrames + p.failedFrames >= p.postExpectedCount) {
                finalizeBurst(p, r)
            }
            return
        }
        val plane = img.planes[0]
        val sharp = if (isShortBracket) -1.0 else runCatching {
            Native.sharpness(plane.buffer, img.width, img.height, plane.rowStride)
        }.getOrDefault(0.0)
        val frameIdx = p.completedFrames
        p.completedFrames++
        p.lifecycle.matchedFrames = p.completedFrames
        p.frameTimestamps.add(img.timestamp)
        p.frameExposuresNs.add(res[R.SENSOR_EXPOSURE_TIME] ?: 0L)
        val fSensorIso = (res[R.SENSOR_SENSITIVITY] ?: 0).coerceAtLeast(0)
        val fBoost = (res[R.CONTROL_POST_RAW_SENSITIVITY_BOOST] ?: 100).coerceAtLeast(100)
        p.frameIsos.add(if (fSensorIso > 0) (fSensorIso * (fBoost / 100.0)).roundToInt() else 0)

        val currentBest = p.bestImage
        val promote = when {
            currentBest == null -> true
            !isShortBracket && p.bestIsShort -> true // Always prefer base-exposure frame as original.dng
            !isShortBracket && !p.bestIsShort && sharp > p.bestSharpness -> true
            else -> false
        }

        if (currentBest == null) {
            p.bestImage = img
            p.bestResult = res
            p.bestLogical = logical
            p.bestSensorCharacteristics = sensorChars
            p.bestActivePhysicalId = framePhysId
            p.bestIsShort = isShortBracket
            p.bestSharpness = sharp
            p.bestIndex = frameIdx
        } else if (promote) {
            // Demote previous bestImage to compact direct ByteBuffer and close its Image immediately!
            val prevRes = requireNotNull(p.bestResult)
            val prevChars = p.bestSensorCharacteristics ?: sensorChars
            val altData = extractRawBuffer(currentBest, prevChars, prevRes, isShortBracket = p.bestIsShort, activePhysicalId = p.bestActivePhysicalId)
            closeTrackedImage(currentBest)
            p.altFrames.add(altData)
            p.bestImage = img
            p.bestResult = res
            p.bestLogical = logical
            p.bestSensorCharacteristics = sensorChars
            p.bestActivePhysicalId = framePhysId
            p.bestIsShort = isShortBracket
            p.bestSharpness = sharp
            p.bestIndex = frameIdx
        } else {
            // Copy alt frame bytes out and close Image immediately so ImageReader stays free!
            val altData = extractRawBuffer(img, sensorChars, res, isShortBracket = isShortBracket, activePhysicalId = framePhysId)
            closeTrackedImage(img)
            p.altFrames.add(altData)
        }

        if (p.completedFrames + p.failedFrames >= p.postExpectedCount) {
            finalizeBurst(p, r)
        }
    }

    private fun finalizeBurst(p: Shot, r: Route) {
        if (p.finalized) return
        p.finalized = true
        p.pendingImages.values.forEach { closeTrackedImage(it) }
        p.pendingImages.clear()
        p.pendingResults.clear()

        val postBestImg = p.bestImage
        val postBestRes = p.bestResult
        val postBestLog = p.bestLogical
        p.bestImage = null

        // Pick sharpest base reference across BOTH pre-shutter ZSL frames and post-shutter burst frames,
        // strictly enforcing ISO ceiling & preventing noisier higher-ISO ZSL frames from winning sharpness.
        val maxIsoLimit = if (p.controls.iso == null) p.autoLimits.isoLimit.maxIso else null
        val postBestIso = postBestRes?.let { res ->
            val si = (res[R.SENSOR_SENSITIVITY] ?: 100).coerceAtLeast(1)
            val b = (res[R.CONTROL_POST_RAW_SENSITIVITY_BOOST] ?: 100).coerceAtLeast(100)
            (si * (b / 100.0)).roundToInt().coerceAtLeast(1)
        }
        val postBestNs = postBestRes?.get(R.SENSOR_EXPOSURE_TIME)?.coerceAtLeast(1L)
        val bestZsl = p.zslPreFrames
            .filter {
                it.hasDngMetadata && (maxIsoLimit == null || it.effectiveIso <= (maxIsoLimit * ZslExposurePolicy.CEILING_TOLERANCE).roundToInt())
            }
            .maxByOrNull { it.sharpness }
        val useZslAsRef = if (bestZsl == null) {
            false
        } else if (postBestImg == null || postBestRes == null || postBestLog == null) {
            true
        } else {
            ZslExposurePolicy.canPromoteZslReference(
                zslIso = bestZsl.effectiveIso,
                zslNs = bestZsl.exposureNs,
                zslSharpness = bestZsl.sharpness,
                zslHasDngMetadata = bestZsl.hasDngMetadata,
                postBaseIso = postBestIso,
                postBaseNs = postBestNs,
                postBaseSharpness = p.bestSharpness,
                postBaseIsShort = p.bestIsShort,
                maxIsoLimit = maxIsoLimit
            )
        }

        val allAlts = mutableListOf<BurstFrameData>()
        allAlts.addAll(p.altFrames)
        p.altFrames.clear()

        val refResult: R
        val refLogical: TotalCaptureResult
        val refSensorChars: C
        val refActivePhysicalId: String?
        val refImage: Image?
        val refZslBuffer: ByteBuffer?
        val refWidth: Int
        val refHeight: Int
        val refSharpness: Double
        val refIndex: Int
        var droppedZslAtFinalize = 0

        if (useZslAsRef && bestZsl != null) {
            // Demote postBestImg (if any) into allAlts and close its Image immediately!
            if (postBestImg != null && postBestRes != null) {
                val postChars = p.bestSensorCharacteristics ?: r.c
                allAlts.add(extractRawBuffer(postBestImg, postChars, postBestRes, isShortBracket = p.bestIsShort, activePhysicalId = p.bestActivePhysicalId))
                closeTrackedImage(postBestImg)
            }
            for (zf in p.zslPreFrames) {
                if (zf !== bestZsl) allAlts.add(zf.toBurstFrameData(isShortBracket = false))
            }
            refResult = bestZsl.result
            refLogical = bestZsl.logical
            refSensorChars = bestZsl.sensorCharacteristics ?: r.c
            refActivePhysicalId = bestZsl.activePhysicalId
            refImage = null
            refZslBuffer = bestZsl.buffer
            refWidth = bestZsl.width
            refHeight = bestZsl.height
            refSharpness = bestZsl.sharpness
            refIndex = -1 // pre-shutter ZSL reference
        } else if (postBestImg != null && postBestRes != null && postBestLog != null) {
            val postRefCriteria = ZslFrameCriteria(
                expectedIso = postBestIso,
                expectedNs = postBestNs,
                maxIsoLimit = maxIsoLimit,
                maxExposureNs = if (p.controls.iso == null) p.autoLimits.minShutter.maxExposureNs else null,
                aeOverrideActive = p.autoDecision?.overrideActive == true,
                exposureOffsetEv = 0.0,
                isManualMode = p.controls.iso != null,
                expectedActivePhysicalId = p.bestActivePhysicalId
            )
            for (zf in p.zslPreFrames) {
                if (ZslExposurePolicy.isFrameCompatible(zf.effectiveIso, zf.exposureNs, postRefCriteria, zf.activePhysicalId)) {
                    allAlts.add(zf.toBurstFrameData(isShortBracket = false))
                } else {
                    droppedZslAtFinalize++
                }
            }
            refResult = postBestRes
            refLogical = postBestLog
            refSensorChars = p.bestSensorCharacteristics ?: r.c
            refActivePhysicalId = p.bestActivePhysicalId
            refImage = postBestImg
            refZslBuffer = null
            refWidth = postBestImg.width
            refHeight = postBestImg.height
            refSharpness = p.bestSharpness
            refIndex = p.bestIndex
        } else {
            failureCount++
            p.gateHeld = true
            discard(reason = "burst_no_reference_raw", terminalState = CaptureState.FAILED)
            publish("Capture failed · no reference RAW", CameraPhase.RUNNING)
            return
        }

        // Guard against any cross-lens or geometry-mismatched alt frame entering native fusion!
        allAlts.removeAll { alt ->
            val dimMismatch = alt.width != refWidth || alt.height != refHeight
            val physMismatch = refActivePhysicalId != null && alt.activePhysicalId != null && alt.activePhysicalId != refActivePhysicalId
            dimMismatch || physMismatch
        }

        // Compute exact relative gain & verified base-vs-short role for every alternate frame using actual per-frame metadata
        val refExp = (refResult[R.SENSOR_EXPOSURE_TIME] ?: 1L).coerceAtLeast(1L)
        val refSensorIso = (refResult[R.SENSOR_SENSITIVITY] ?: 100).coerceAtLeast(1)
        val refBoost = (refResult[R.CONTROL_POST_RAW_SENSITIVITY_BOOST] ?: 100).coerceAtLeast(100)
        val refEffIso = (refSensorIso * (refBoost / 100.0)).roundToInt().coerceAtLeast(1)
        var shortDelivered = 0
        for (alt in allAlts) {
            val (relGain, verifiedShort) = ZslExposurePolicy.classifyAltFrame(
                refIso = refEffIso,
                refNs = refExp,
                altIso = alt.effectiveIso,
                altNs = alt.exposureNs,
                requestedShort = alt.isShortBracket
            )
            alt.relGain = relGain
            alt.isShortBracket = verifiedShort
            if (verifiedShort) shortDelivered++
        }

        val usedZslCount = (p.zslPreFrames.size - droppedZslAtFinalize).coerceAtLeast(0)
        val allTimestamps = p.zslPreFrames.map { it.timestampNs } + p.frameTimestamps
        val allExposures = p.zslPreFrames.map { it.exposureNs } + p.frameExposuresNs
        val allIsos = p.zslPreFrames.map { it.effectiveIso } + p.frameIsos
        val burstEndMs = SystemClock.elapsedRealtime() - p.start
        val burstMeta = JSONObject()
            .put("plannedFrames", p.burstPlan.frameCount)
            .put("plannedBaseFrames", p.burstPlan.baseFrames)
            .put("plannedShortFrames", p.burstPlan.shortFrames)
            .put("zslFramesUsed", usedZslCount)
            .put("zslFramesRejected", p.zslRejectedCount + droppedZslAtFinalize)
            .put("postShutterFrames", p.completedFrames)
            .put("capturedFrames", usedZslCount + p.completedFrames)
            .put("shortDeliveredFrames", shortDelivered)
            .put("failedFrames", p.failedFrames)
            .put("altFramesQueued", allAlts.size)
            .put("refIndex", refIndex)
            .put("refFromZsl", useZslAsRef)
            .put("refEffectiveIso", refEffIso)
            .put("refExposureNs", refExp)
            .put("refSharpness", refSharpness)
            .put("planReason", p.burstPlan.reason)
            .put("exposureOffsetEv", p.burstPlan.exposureOffsetEv)
            .put("shortExposureOffsetEv", p.burstPlan.shortExposureOffsetEv)
            .put("recoveryEv", p.burstPlan.recoveryEv.toDouble())
            .put("captureToBurstEndMs", burstEndMs)
            .put("frameTimestampsNs", JSONArray(allTimestamps))
            .put("frameExposuresNs", JSONArray(allExposures))
            .put("frameEffectiveIsos", JSONArray(allIsos))
            .put("gyroRadPerSec", latestGyroRadPerSec)
        p.telemetryAtTrigger?.let { t ->
            burstMeta.put(
                "telemetryAtTrigger",
                JSONObject()
                    .put("p10", t.p10Luma)
                    .put("p50", t.p50Luma)
                    .put("p90", t.p90Luma)
                    .put("p98", t.p98Luma)
                    .put("highlightFrac", t.highlightFraction)
                    .put("clippedChannelFrac", t.clippedChannelFraction)
                    .put("motionScore", t.motionScore)
            )
        }

        val finalOptions = p.options.copy(burstRecoveryEv = p.burstPlan.recoveryEv)
        dispatchMatchedCapture(
            p = p,
            r = r,
            image = refImage,
            zslBuffer = refZslBuffer,
            zslWidth = refWidth,
            zslHeight = refHeight,
            result = refResult,
            logical = refLogical,
            sensorChars = refSensorChars,
            resolvedActivePhysicalId = refActivePhysicalId,
            renderOptions = finalOptions,
            altFrames = allAlts,
            burstCaptureMeta = burstMeta
        )
    }

    private fun match(p: Shot, r: Route) {
        if (p.finalized) return
        val result = p.result ?: return
        val ts = result[R.SENSOR_TIMESTAMP] ?: run {
            p.lifecycle.timestampPairingFailures++
            failureCount++
            discard(reason = "missing_sensor_timestamp", terminalState = CaptureState.FAILED)
            publish("Capture failed · missing sensor timestamp", CameraPhase.RUNNING)
            return
        }
        val matcher = p.singleMatcher ?: return
        val image = matcher.onResult(ts) ?: return
        p.finalized = true
        p.completedFrames = 1
        p.lifecycle.matchedFrames = 1
        p.singleMatcher = null
        val logical = requireNotNull(p.logical)
        dispatchMatchedCapture(
            p = p,
            r = r,
            image = image,
            zslBuffer = null,
            zslWidth = image.width,
            zslHeight = image.height,
            result = result,
            logical = logical,
            sensorChars = p.sensorCharacteristics ?: r.c,
            resolvedActivePhysicalId = p.activePhysicalId,
            renderOptions = p.options,
            altFrames = emptyList(),
            burstCaptureMeta = null
        )
    }

    private fun dispatchMatchedCapture(
        p: Shot,
        r: Route,
        image: Image?,
        zslBuffer: ByteBuffer?,
        zslWidth: Int,
        zslHeight: Int,
        result: R,
        logical: TotalCaptureResult,
        sensorChars: C,
        resolvedActivePhysicalId: String?,
        renderOptions: Options,
        altFrames: List<BurstFrameData>,
        burstCaptureMeta: JSONObject?
    ) {
        val ts = requireNotNull(result[R.SENSOR_TIMESTAMP]) { "Missing sensor timestamp" }
        val focalMm = result[R.LENS_FOCAL_LENGTH] ?: r.focal
        val equivMm = computeEquivalentFocalMm(sensorChars, focalMm)?.roundToInt() ?: r.equiv(focalMm)?.roundToInt()
        val detectedFaces = runCatching {
            val faces = result[R.STATISTICS_FACES] ?: logical[R.STATISTICS_FACES]
            extractNormalizedFaceBoxes(faces, sensorChars[C.SENSOR_INFO_ACTIVE_ARRAY_SIZE])
        }.getOrElse { FloatArray(0) }
        val baseEffectiveOptions = if (detectedFaces.isNotEmpty()) {
            renderOptions.copy(faceBoxes = detectedFaces, manualWb = p.wbSnapshot.bypassG7AutoIlluminant)
        } else {
            renderOptions.copy(manualWb = p.wbSnapshot.bypassG7AutoIlluminant)
        }
        val manualAsShotNeutral = p.wbSnapshot.takeIf { it.isManualKelvin }?.solution?.asShotNeutral
        val captureCal = if (sensorChars === r.c) r.colorCalibration
        else SensorColorCalibration.fromCharacteristics(r.key, sensorChars) ?: r.colorCalibration
        val kelvinEst = p.wbSnapshot.requestedKelvin
            ?: ManualWhiteBalance.estimateCctKelvin(
                cal = captureCal,
                neutralColorPoint = result[R.SENSOR_NEUTRAL_COLOR_POINT],
                gains = result[R.COLOR_CORRECTION_GAINS]
            )
        val activePhysStr = resolvedActivePhysicalId ?: logical[R.LOGICAL_MULTI_CAMERA_ACTIVE_PHYSICAL_ID]
        val wbJson = p.wbSnapshot.toJson()
            .put("resultAwbMode", pack(result[R.CONTROL_AWB_MODE]))
            .put("resultColorCorrectionMode", pack(result[R.COLOR_CORRECTION_MODE]))
            .put("resultNeutralColorPoint", pack(result[R.SENSOR_NEUTRAL_COLOR_POINT]))
            .put("resultGains", pack(result[R.COLOR_CORRECTION_GAINS]))
            .put("resultTransform", pack(result[R.COLOR_CORRECTION_TRANSFORM]))
        val info = JSONObject()
            .put("captureId", p.captureId)
            .put("sessionGeneration", p.sessionGeneration)
            .put("route", r.label)
            .put("routingStrategy", r.strategy.wireName)
            .put("streamMode", p.streamMode.wireName)
            .put("lensDisplay", "${r.lensTitle} (${r.name(focalMm)})")
            .put("requested", p.controls.toString())
            .put("orientation", p.orientation)
            .put("kelvin", kelvinEst ?: JSONObject.NULL)
            .put("whiteBalance", wbJson)
            .put("result", metadata(result))
            .put("activePhysicalId", pack(activePhysStr))
            .put("physicalResultIds", JSONArray(physicalResults(logical).keys.toList()))
            .put("imageTimestampNs", ts)
            .put("version", BuildConfig.VERSION_NAME)
            .put("detectedFaces", JSONArray(detectedFaces.map { it.toDouble() }))
            .put("options", baseEffectiveOptions.json())
        if (burstCaptureMeta != null) info.put("burstCapture", burstCaptureMeta)
        if (r.physical != null) info.put("logicalResult", metadata(logical))
        if (p.controls.iso != null && (result[R.SENSOR_SENSITIVITY] != p.controls.iso ||
                result[R.SENSOR_EXPOSURE_TIME] != p.controls.ns)
        ) {
            info.put("manualWarning", "Delivered ISO or exposure differs from request")
        }
        p.autoDecision?.let { dec ->
            val aeObj = JSONObject()
                .put("maxIsoLimit", p.autoLimits.isoLimit.maxIso ?: JSONObject.NULL)
                .put("minShutterLimit", p.autoLimits.minShutter.label)
                .put("overrideActive", dec.overrideActive)
                .put("meteredEffectiveIso", dec.meteredEffectiveIso)
                .put("targetIso", dec.targetIso)
                .put("targetShutterNs", dec.targetShutterNs)
                .put("shortfallEv", dec.shortfallEv)
                .put("isoClamped", dec.isoClamped)
                .put("shutterClamped", dec.shutterClamped)
                .put("unsupportedByLens", dec.unsupportedByLens)
                .put("syncMaxLatency", r.syncMaxLatency)
            info.put("autoExposure", aeObj)
        }
        val frameTag = if (altFrames.isNotEmpty()) " (${altFrames.size + 1}f burst)" else ""
        survey.log("Matched RAW$frameTag (${p.captureId}) on ${r.label}, frame ${result.frameNumber}")
        val sensorIsoDelivered = result[R.SENSOR_SENSITIVITY] ?: 0
        val boostDelivered = (result[R.CONTROL_POST_RAW_SENSITIVITY_BOOST] ?: 100).coerceAtLeast(100)
        val effectiveIsoDelivered = if (sensorIsoDelivered > 0) {
            (sensorIsoDelivered * (boostDelivered / 100.0)).roundToInt()
        } else 0
        val exif = ExifMeta(
            captureTimeMs = System.currentTimeMillis(),
            iso = effectiveIsoDelivered.takeIf { it > 0 },
            exposureNs = result[R.SENSOR_EXPOSURE_TIME],
            aperture = result[R.LENS_APERTURE] ?: r.aperture,
            focalLengthMm = focalMm,
            focalLength35mm = equivMm
        )
        val sensorTelemetry = extractSensorTelemetry(result)
        val reportSnapshot = if (renderOptions.logJson) survey.report.toString(2) else ""
        val iso = effectiveIsoDelivered

        // Release shutter IMMEDIATELY so user can keep taking photographs while DNG staging & burst fusion run async!
        val nowReady = SystemClock.elapsedRealtime()
        val burstAcqMs = (nowReady - p.start - p.shutterResponseMs).coerceAtLeast(0L)
        val cameraReadyMs = (nowReady - p.start).coerceAtLeast(0L)
        val thermalStr = thermalStateLabel()

        p.lifecycle.activePhysicalId = activePhysStr
        p.lifecycle.effectiveIso = effectiveIsoDelivered.takeIf { it > 0 }
        p.lifecycle.effectiveShutterNs = result[R.SENSOR_EXPOSURE_TIME]
        p.lifecycle.failedFrames = p.failedFrames
        p.lifecycle.matchedFrames = if (p.burstPlan.isBurst) (p.completedFrames + p.zslPreFrames.size) else 1
        p.lifecycle.acquisitionMs = burstAcqMs
        p.lifecycle.noteReaderOutstanding(readerOutstanding.get(), READER_MAX_IMAGES)
        p.lifecycle.transition(CaptureState.STAGING, "dng_write", nowReady)

        p.gateHeld = false
        p.recordPersisted = true
        shot = null
        lastCaptureLatencyMs = cameraReadyMs
        publish("", CameraPhase.RUNNING)
        flushPendingOpenIfIdle()

        // Stage 1 (fast dngIo): write original.dng and close ImageReader's Image immediately (~40-60ms)
        // so ImageReader maxImages is NEVER held open behind provisional preview or 200MB alt-frame spills.
        try {
            dngIo.execute {
                var imageClosedBySave = false
                try {
                    val dngStart = SystemClock.elapsedRealtime()
                    var dngNeutralPatched = false
                    val folder = if (image != null) {
                        storage.save(
                            r, result, image, p.orientation, info, p.start, reportSnapshot,
                            onImageClosed = {
                                imageClosedBySave = true
                                val rem = readerOutstanding.decrementAndGet().coerceAtLeast(0)
                                if (readerOutstanding.get() < 0) readerOutstanding.set(0)
                                p.lifecycle.noteReaderOutstanding(rem, READER_MAX_IMAGES)
                            },
                            manualAsShotNeutral = manualAsShotNeutral,
                            onAsShotNeutralPatched = { dngNeutralPatched = it },
                            sensorCharacteristics = sensorChars,
                            expectedRawSize = p.expectedRawSize
                        )
                    } else {
                        storage.saveFromBuffer(
                            r, result, requireNotNull(zslBuffer), zslWidth, zslHeight,
                            p.orientation, info, p.start, reportSnapshot,
                            manualAsShotNeutral = manualAsShotNeutral,
                            onAsShotNeutralPatched = { dngNeutralPatched = it },
                            sensorCharacteristics = sensorChars,
                            expectedRawSize = p.expectedRawSize
                        )
                    }
                    val effectiveOptions = if (manualAsShotNeutral != null && !dngNeutralPatched) {
                        baseEffectiveOptions.copy(
                            manualNeutral = floatArrayOf(
                                manualAsShotNeutral[0].toFloat(),
                                manualAsShotNeutral[1].toFloat(),
                                manualAsShotNeutral[2].toFloat()
                            )
                        )
                    } else {
                        baseEffectiveOptions
                    }
                    val afterDng = SystemClock.elapsedRealtime()
                    val captureToDngMs = afterDng - p.start
                    p.lifecycle.stagingDngMs = (afterDng - dngStart).coerceAtLeast(0L)
                    p.lifecycle.folderId = folder.name

                    // Stage 2 (spillIo): generate fast provisional preview + spill alt frames + enqueue worker
                    try {
                        spillIo.execute {
                            try {
                                val provStart = SystemClock.elapsedRealtime()
                                val provisionalBmp = storage.generateProvisionalPreview(folder, effectiveOptions, iso)
                                val provEnd = SystemClock.elapsedRealtime()
                                val provisionalMs = if (provisionalBmp != null) (provEnd - p.start) else null
                                p.lifecycle.provisionalMs = (provEnd - provStart).coerceAtLeast(0L)
                                val timings = CaptureTimings(
                                    shutterPressMs = p.start,
                                    shutterResponseMs = p.shutterResponseMs,
                                    burstAcquisitionMs = burstAcqMs,
                                    cameraReadyMs = cameraReadyMs,
                                    captureToDngMs = captureToDngMs,
                                    provisionalReadyMs = provisionalMs,
                                    zslFramesUsed = p.zslPreFrames.size,
                                    postShutterFrames = if (p.burstPlan.isBurst) p.completedFrames else 1,
                                    thermalState = thermalStr,
                                    captureId = p.captureId
                                )
                                val spillStart = SystemClock.elapsedRealtime()
                                processingQueue.stageAndEnqueue(
                                    folder = folder,
                                    options = effectiveOptions,
                                    iso = iso,
                                    exif = exif,
                                    timings = timings,
                                    sensorTelemetry = sensorTelemetry,
                                    altFrames = altFrames
                                )
                                val spillEnd = SystemClock.elapsedRealtime()
                                p.lifecycle.spillEnqueueMs = (spillEnd - spillStart).coerceAtLeast(0L)
                                p.lifecycle.transition(CaptureState.QUEUED, "enqueued_${folder.name}", spillEnd)
                                diagnosticsLog.recordCapture(p.lifecycle, "staged")
                                onProvisionalReady(folder, provisionalBmp)
                            } catch (t: Throwable) {
                                val err = t.message ?: t.javaClass.simpleName
                                runCatching { Log.e(TAG, "spillIo staging failed (${p.captureId}): $err", t) }
                                p.lifecycle.failureReason = "spill_enqueue_failed: $err"
                                p.lifecycle.storageResult = if (File(folder, "original.dng").isFile) "raw_saved_enqueue_failed" else "not_saved"
                                p.lifecycle.totalMs = (SystemClock.elapsedRealtime() - p.start).coerceAtLeast(0L)
                                p.lifecycle.transition(CaptureState.FAILED, err, SystemClock.elapsedRealtime())
                                diagnosticsLog.recordCapture(p.lifecycle, "terminal")
                                failureCount++
                                queue.post {
                                    publish("Failed · $err", CameraPhase.RUNNING)
                                    onCaptured(false, folder, null)
                                }
                            } finally {
                                stagingCount.decrementAndGet().coerceAtLeast(0)
                                queue.post { if (active) publish("", phase) }
                            }
                        }
                    } catch (rex: Throwable) {
                        val err = rex.message ?: rex.javaClass.simpleName
                        p.lifecycle.failureReason = "spill_executor_rejected: $err"
                        p.lifecycle.storageResult = "raw_saved_queue_rejected"
                        p.lifecycle.totalMs = (SystemClock.elapsedRealtime() - p.start).coerceAtLeast(0L)
                        p.lifecycle.transition(CaptureState.FAILED, err, SystemClock.elapsedRealtime())
                        diagnosticsLog.recordCapture(p.lifecycle, "terminal")
                        stagingCount.decrementAndGet().coerceAtLeast(0)
                        failureCount++
                        queue.post {
                            publish("Failed · $err", CameraPhase.RUNNING)
                            onCaptured(false, folder, null)
                        }
                    }
                } catch (t: Throwable) {
                    if (image != null && !imageClosedBySave) {
                        closeTrackedImage(image)
                    }
                    val err = t.message ?: t.javaClass.simpleName
                    runCatching { Log.e(TAG, "dngIo staging failed (${p.captureId}): $err", t) }
                    p.lifecycle.failureReason = "dng_write_failed: $err"
                    p.lifecycle.storageResult = "not_saved"
                    p.lifecycle.totalMs = (SystemClock.elapsedRealtime() - p.start).coerceAtLeast(0L)
                    p.lifecycle.transition(CaptureState.FAILED, err, SystemClock.elapsedRealtime())
                    diagnosticsLog.recordCapture(p.lifecycle, "terminal")
                    failureCount++
                    stagingCount.decrementAndGet().coerceAtLeast(0)
                    queue.post {
                        publish("Failed · $err", CameraPhase.RUNNING)
                        onCaptured(false, null, null)
                    }
                }
            }
        } catch (rex: Throwable) {
            if (image != null) closeTrackedImage(image)
            val err = rex.message ?: rex.javaClass.simpleName
            p.lifecycle.failureReason = "dng_executor_rejected: $err"
            p.lifecycle.storageResult = "not_saved"
            p.lifecycle.totalMs = (SystemClock.elapsedRealtime() - p.start).coerceAtLeast(0L)
            p.lifecycle.transition(CaptureState.FAILED, err, SystemClock.elapsedRealtime())
            diagnosticsLog.recordCapture(p.lifecycle, "terminal")
            stagingCount.decrementAndGet().coerceAtLeast(0)
            failureCount++
            publish("Failed · $err", CameraPhase.RUNNING)
            onCaptured(false, null, null)
        }
    }

    fun export(folders: List<File>) {
        queue.post {
            val snapshot = survey.report.toString(2)
            val nowMs = SystemClock.elapsedRealtime()
            val compatReport = runCatching {
                survey.buildCompatibilityReportJson(
                    displayedRoutes = opticalRoutes(survey.routes),
                    activeRouteKey = route?.key,
                    zslStatusByRoute = zslPolicy.statusSnapshot(nowMs),
                    camera2Errors = camera2Errors.toList(),
                    diagnosticsSummary = runCatching { diagnosticsLog.buildSummaryJson() }.getOrNull()
                ).toString(2)
            }.getOrNull()
            exportPool.execute {
                try {
                    val zip = storage.export(folders, snapshot, diagnosticsLog, compatReport)
                    queue.post {
                        onShared(zip)
                        publish("Export ready", phase)
                    }
                } catch (e: Exception) {
                    failureCount++
                    queue.post { publish("Export failed · ${e.message}", phase) }
                }
            }
        }
    }

    fun surveySnapshotBlocking(timeoutMs: Long = 2000L): String {
        var result = "{}"
        val latch = CountDownLatch(1)
        val posted = queue.post {
            result = runCatching { survey.report.toString(2) }.getOrDefault("{}")
            latch.countDown()
        }
        if (posted) {
            runCatching { latch.await(timeoutMs, TimeUnit.MILLISECONDS) }
        }
        return result
    }

    /**
     * Generates the standalone Camera Compatibility Report JSON safely on the Camera2 handler thread.
     * Works even when zero photographs have been taken and contains no images, GPS, or serial numbers.
     */
    fun compatibilityReportBlocking(
        displayedRoutes: List<Route>,
        activeRouteKey: String?,
        timeoutMs: Long = 2500L
    ): String {
        var result = "{}"
        val latch = CountDownLatch(1)
        val posted = queue.post {
            result = runCatching {
                val nowMs = SystemClock.elapsedRealtime()
                val zslStatus = zslPolicy.statusSnapshot(nowMs)
                val diagSummary = runCatching { diagnosticsLog.buildSummaryJson() }.getOrNull()
                survey.buildCompatibilityReportJson(
                    displayedRoutes = displayedRoutes,
                    activeRouteKey = activeRouteKey,
                    zslStatusByRoute = zslStatus,
                    camera2Errors = camera2Errors.toList(),
                    diagnosticsSummary = diagSummary
                ).toString(2)
            }.getOrDefault("{}")
            latch.countDown()
        }
        if (posted) {
            runCatching { latch.await(timeoutMs, TimeUnit.MILLISECONDS) }
        }
        return result
    }

    fun surveySnapshot(): String = survey.report.toString(2)
}
