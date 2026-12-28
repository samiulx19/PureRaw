package org.pureraw.camera

import android.hardware.camera2.CameraCharacteristics as C
import android.hardware.camera2.CaptureResult as R
import android.hardware.camera2.TotalCaptureResult
import android.media.Image
import android.os.SystemClock
import java.nio.ByteBuffer
import java.nio.ByteOrder
import kotlin.math.abs
import kotlin.math.ln
import kotlin.math.roundToInt

/**
 * Immutable snapshot of one pre-shutter ZSL RAW frame detached from the ring buffer.
 */
internal data class ZslFrameSnapshot(
    val buffer: ByteBuffer,
    val width: Int,
    val height: Int,
    val rowStrideBytes: Int,
    val result: R,
    val logical: TotalCaptureResult,
    val sharpness: Double,
    val timestampNs: Long,
    val capturedElapsedMs: Long,
    val exposureNs: Long,
    val effectiveIso: Int,
    val black: FloatArray,
    val white: Float,
    val noiseS: Float,
    val hasDngMetadata: Boolean,
    val activePhysicalId: String? = null,
    val sensorCharacteristics: C? = null
) {
    fun toBurstFrameData(isShortBracket: Boolean = false): BurstFrameData = BurstFrameData(
        buffer = buffer,
        width = width,
        height = height,
        rowStrideBytes = rowStrideBytes,
        exposureNs = exposureNs,
        effectiveIso = effectiveIso,
        black = black,
        white = white,
        noiseS = noiseS,
        timestampNs = timestampNs,
        isShortBracket = isShortBracket,
        activePhysicalId = activePhysicalId
    )
}

internal data class ZslFrameCriteria(
    val expectedIso: Int? = null,
    val expectedNs: Long? = null,
    val maxIsoLimit: Int? = null,
    val maxExposureNs: Long? = null,
    val aeOverrideActive: Boolean = false,
    val exposureOffsetEv: Double = 0.0,
    val isManualMode: Boolean = false,
    val expectedActivePhysicalId: String? = null
)

internal data class ZslTakeResult(
    val frames: List<ZslFrameSnapshot>,
    val rejectedIncompatibleCount: Int = 0
)

/**
 * Pure exposure-compatibility & reference-selection policy for pre-shutter ZSL frames.
 * Prevents stale unconstrained-AE preview frames (e.g. ISO 5657-6573 under an ISO 3200 ceiling)
 * from entering an AE-overridden burst or causing base-vs-short-bracket misclassification.
 */
internal object ZslExposurePolicy {
    const val MAX_TOTAL_EV_DIFF = 0.18
    const val MAX_ISO_EV_DIFF = 0.25
    const val MAX_SHUTTER_EV_DIFF = 0.35
    const val CEILING_TOLERANCE = 1.05
    const val SHORT_REQUESTED_MIN_GAIN = 1.35f
    const val BASE_UNEXPECTED_SHORT_GAIN = 1.50f

    fun isFrameCompatible(
        frameIso: Int,
        frameNs: Long,
        criteria: ZslFrameCriteria,
        frameActivePhysicalId: String? = null
    ): Boolean {
        if (criteria.isManualMode) return false
        if (abs(criteria.exposureOffsetEv) >= 0.12) return false
        if (frameIso <= 0 || frameNs <= 0L) return false
        val expPhys = criteria.expectedActivePhysicalId
        if (expPhys != null && frameActivePhysicalId != null && expPhys != frameActivePhysicalId) {
            return false
        }

        // Strictly enforce configured Auto ISO ceiling and minimum shutter limit (with 5% sensor quantization margin)
        val maxIso = criteria.maxIsoLimit
        if (maxIso != null && maxIso > 0 && frameIso > (maxIso * CEILING_TOLERANCE).roundToInt()) {
            return false
        }
        val maxNs = criteria.maxExposureNs
        if (maxNs != null && maxNs > 0L && frameNs > (maxNs.toDouble() * CEILING_TOLERANCE).toLong()) {
            return false
        }

        val expIso = criteria.expectedIso
        val expNs = criteria.expectedNs
        if (expIso != null && expIso > 0) {
            val isoEvDiff = abs(ln(frameIso.toDouble() / expIso.toDouble()) / ln(2.0))
            if (isoEvDiff > MAX_ISO_EV_DIFF) return false
        }
        if (expNs != null && expNs > 0L) {
            val shEvDiff = abs(ln(frameNs.toDouble() / expNs.toDouble()) / ln(2.0))
            if (shEvDiff > MAX_SHUTTER_EV_DIFF) return false
        }
        if (expIso != null && expIso > 0 && expNs != null && expNs > 0L) {
            val targetProd = expIso.toDouble() * expNs.toDouble()
            val frameProd = frameIso.toDouble() * frameNs.toDouble()
            val totalEvDiff = abs(ln(frameProd / targetProd) / ln(2.0))
            if (totalEvDiff > MAX_TOTAL_EV_DIFF) return false
        }
        return true
    }

    /**
     * Determines whether a pre-shutter ZSL frame may be promoted to burst reference over a post-shutter base frame.
     * Prevents noisier high-ISO ZSL frames from winning sharpness selection or violating the ISO ceiling.
     */
    fun canPromoteZslReference(
        zslIso: Int,
        zslNs: Long,
        zslSharpness: Double,
        zslHasDngMetadata: Boolean,
        postBaseIso: Int?,
        postBaseNs: Long?,
        postBaseSharpness: Double,
        postBaseIsShort: Boolean,
        maxIsoLimit: Int?
    ): Boolean {
        if (!zslHasDngMetadata || zslIso <= 0 || zslNs <= 0L) return false
        if (maxIsoLimit != null && maxIsoLimit > 0 && zslIso > (maxIsoLimit * CEILING_TOLERANCE).roundToInt()) {
            return false
        }
        if (postBaseIso == null || postBaseNs == null || postBaseIso <= 0 || postBaseNs <= 0L) {
            return true
        }
        if (postBaseIsShort) return true
        // Never promote a ZSL frame whose ISO is >10% higher than post-shutter base (noise inflates sharpness!)
        if (zslIso > (postBaseIso * 1.10).roundToInt()) return false
        val zslProd = zslIso.toDouble() * zslNs.toDouble()
        val postProd = postBaseIso.toDouble() * postBaseNs.toDouble()
        val evDiff = abs(ln(zslProd / postProd) / ln(2.0))
        if (evDiff > MAX_TOTAL_EV_DIFF) return false
        return zslSharpness > postBaseSharpness
    }

    /**
     * Classifies an alternate burst frame's final role and relative gain relative to the chosen reference.
     */
    fun classifyAltFrame(
        refIso: Int,
        refNs: Long,
        altIso: Int,
        altNs: Long,
        requestedShort: Boolean
    ): Pair<Float, Boolean> {
        val refProd = refIso.coerceAtLeast(1).toDouble() * refNs.coerceAtLeast(1L).toDouble()
        val altProd = altIso.coerceAtLeast(1).toDouble() * altNs.coerceAtLeast(1L).toDouble()
        val relGain = (refProd / altProd).toFloat().coerceIn(0.25f, 8.0f)
        val isShort = if (requestedShort) {
            relGain >= SHORT_REQUESTED_MIN_GAIN
        } else {
            relGain >= BASE_UNEXPECTED_SHORT_GAIN
        }
        return relGain to isShort
    }
}

internal enum class ZslWatchdogDecision {
    CONTINUE,
    HEALTHY,
    TRANSIENT_PAUSE,
    STALLED_DELIVERY
}

internal data class ZslWatchdogOutcome(
    val decision: ZslWatchdogDecision,
    val observedFps: Float = 0f,
    val expectedFps: Float = 30f,
    val minFps: Float = 13.5f,
    val matchedDelta: Int = 0,
    val liveFrames: Int = 0,
    val maxExposureNs: Long = 0L,
    val reason: String = ""
)

/**
 * Exposure-aware, cadence-aware ZSL streaming watchdog with explicit post-open / post-rebindSurface
 * grace periods. Prevents startup/background-return stalls and expected slow-shutter low-light
 * preview cadences from falsely flagging healthy RAW streaming as broken.
 */
internal class ZslWatchdog(
    private val startupGraceMs: Long = 1_200L,
    private val steadyGraceMs: Long = 350L,
    private val evalWindowMs: Long = 1_000L
) {
    private var armed: Boolean = false
    private var inGrace: Boolean = false
    private var armMs: Long = 0L
    private var activeGraceMs: Long = startupGraceMs
    private var evalStartMs: Long = 0L
    private var evalStartMatched: Int = 0
    private var evalLiveFrames: Int = 0
    private var maxPeriodMs: Double = 33.33
    private var maxExposureNs: Long = 0L

    fun arm(nowMs: Long, matchedNow: Int, isStartupOrRebind: Boolean) {
        armed = true
        inGrace = true
        armMs = nowMs
        activeGraceMs = if (isStartupOrRebind) startupGraceMs else steadyGraceMs
        evalStartMs = nowMs
        evalStartMatched = matchedNow
        evalLiveFrames = 0
        maxPeriodMs = 33.33
        maxExposureNs = 0L
    }

    fun disarm() {
        armed = false
        inGrace = false
    }

    fun isArmed(): Boolean = armed

    fun onFrame(
        nowMs: Long,
        matchedNow: Int,
        exposureNs: Long?,
        frameDurationNs: Long?
    ): ZslWatchdogOutcome {
        if (!armed) return ZslWatchdogOutcome(ZslWatchdogDecision.CONTINUE)
        if (inGrace) {
            if ((nowMs - armMs) < activeGraceMs) {
                return ZslWatchdogOutcome(ZslWatchdogDecision.CONTINUE)
            }
            inGrace = false
            evalStartMs = nowMs
            evalStartMatched = matchedNow
            evalLiveFrames = 0
            maxPeriodMs = 33.33
            maxExposureNs = 0L
            return ZslWatchdogOutcome(ZslWatchdogDecision.CONTINUE)
        }

        evalLiveFrames++
        val expNs = (exposureNs ?: 0L).coerceAtLeast(0L)
        if (expNs > maxExposureNs) maxExposureNs = expNs
        val expMs = expNs / 1_000_000.0
        val durMs = (frameDurationNs ?: 0L).coerceAtLeast(0L) / 1_000_000.0
        val samplePeriodMs = maxOf(33.33, expMs, durMs).coerceIn(33.33, 500.0)
        // Smoothly adapt expected period toward observed slow-shutter cadence without single-spike runaway
        maxPeriodMs = maxOf(maxPeriodMs * 0.85 + samplePeriodMs * 0.15, minOf(samplePeriodMs, 250.0))

        val elapsedMs = nowMs - evalStartMs
        if (elapsedMs < evalWindowMs) {
            return ZslWatchdogOutcome(ZslWatchdogDecision.CONTINUE)
        }

        armed = false
        val elapsedSec = maxOf(0.25, elapsedMs / 1_000.0)
        val observedFps = (evalLiveFrames / elapsedSec).toFloat()
        val expectedFps = (1_000.0 / maxPeriodMs).coerceIn(2.0, 30.0).toFloat()
        val minFps = maxOf(2.0f, minOf(13.5f, expectedFps * 0.48f))
        val matchedDelta = (matchedNow - evalStartMatched).coerceAtLeast(0)
        val minMatched = if (expectedFps >= 18.0f) 3 else 2

        return when {
            matchedDelta == 0 && evalLiveFrames >= 8 -> ZslWatchdogOutcome(
                decision = ZslWatchdogDecision.STALLED_DELIVERY,
                observedFps = observedFps,
                expectedFps = expectedFps,
                minFps = minFps,
                matchedDelta = matchedDelta,
                liveFrames = evalLiveFrames,
                maxExposureNs = maxExposureNs,
                reason = "0 matched RAW frames across $evalLiveFrames live preview frames"
            )
            matchedDelta < minMatched || observedFps < minFps -> ZslWatchdogOutcome(
                decision = ZslWatchdogDecision.TRANSIENT_PAUSE,
                observedFps = observedFps,
                expectedFps = expectedFps,
                minFps = minFps,
                matchedDelta = matchedDelta,
                liveFrames = evalLiveFrames,
                maxExposureNs = maxExposureNs,
                reason = "cadence ${"%.1f".format(observedFps)} fps < ${"%.1f".format(minFps)} fps (expected ${"%.1f".format(expectedFps)}, matched=$matchedDelta)"
            )
            else -> ZslWatchdogOutcome(
                decision = ZslWatchdogDecision.HEALTHY,
                observedFps = observedFps,
                expectedFps = expectedFps,
                minFps = minFps,
                matchedDelta = matchedDelta,
                liveFrames = evalLiveFrames,
                maxExposureNs = maxExposureNs,
                reason = "healthy"
            )
        }
    }
}

/**
 * Per-route ZSL pause/disable tracker. Distinguishes recoverable transient pauses (slow-shutter
 * cadence dips, post-rebind hiccups, transient RAM pressure) from permanent HAL incompatibilities
 * (repeating RAW request rejection, native OOM, or repeated 0-frame stalled RAW delivery).
 * Enforces bounded backoff cooldowns to prevent repeated session-reconfiguration loops.
 */
internal class ZslRoutePausePolicy(
    private val baseCooldownMs: Long = 15_000L,
    private val maxCooldownMs: Long = 45_000L,
    private val daylightResumeMinWaitMs: Long = 3_000L
) {
    private val permanentlyDisabled = mutableSetOf<String>()
    private val healthyRoutes = mutableSetOf<String>()
    private val pausedUntilMs = mutableMapOf<String, Long>()
    private val pausedAtMs = mutableMapOf<String, Long>()
    private val pausedInLowLight = mutableMapOf<String, Boolean>()
    private val transientStreak = mutableMapOf<String, Int>()
    private val stalledDeliveryCount = mutableMapOf<String, Int>()

    fun statusSnapshot(nowMs: Long): Map<String, String> {
        val out = LinkedHashMap<String, String>()
        for (k in healthyRoutes) out[k] = "healthy"
        for ((k, until) in pausedUntilMs) {
            if (nowMs < until) out[k] = "transiently_paused"
        }
        for (k in permanentlyDisabled) out[k] = "permanently_disabled"
        return out
    }

    fun isPermanentlyDisabled(routeKey: String): Boolean = routeKey in permanentlyDisabled

    fun isPaused(routeKey: String, nowMs: Long): Boolean {
        val until = pausedUntilMs[routeKey] ?: return false
        return nowMs < until
    }

    fun canStream(routeKey: String, nowMs: Long): Boolean =
        routeKey !in permanentlyDisabled && !isPaused(routeKey, nowMs)

    fun disablePermanently(routeKey: String) {
        permanentlyDisabled.add(routeKey)
        pausedUntilMs.remove(routeKey)
        pausedAtMs.remove(routeKey)
        pausedInLowLight.remove(routeKey)
    }

    /** Records a recoverable transient pause with exponential cooldown backoff (15s -> 30s -> 45s). */
    fun recordTransientPause(routeKey: String, nowMs: Long, exposureNs: Long? = null): Long {
        val streak = (transientStreak[routeKey] ?: 0) + 1
        transientStreak[routeKey] = streak
        val mult = 1L shl minOf(streak - 1, 2)
        val cooldown = (baseCooldownMs * mult).coerceAtMost(maxCooldownMs)
        pausedAtMs[routeKey] = nowMs
        pausedUntilMs[routeKey] = nowMs + cooldown
        pausedInLowLight[routeKey] = (exposureNs ?: 0L) >= 20_000_000L
        return cooldown
    }

    /**
     * Records a stalled-delivery window (0 matched RAW frames while preview ran normally).
     * First occurrence triggers a transient pause; a second consecutive stall disables the route.
     */
    fun recordStalledDelivery(routeKey: String, nowMs: Long): Boolean {
        val count = (stalledDeliveryCount[routeKey] ?: 0) + 1
        stalledDeliveryCount[routeKey] = count
        return if (count >= 2) {
            disablePermanently(routeKey)
            true
        } else {
            recordTransientPause(routeKey, nowMs, exposureNs = null)
            false
        }
    }

    fun recordHealthy(routeKey: String) {
        healthyRoutes.add(routeKey)
        transientStreak.remove(routeKey)
        stalledDeliveryCount.remove(routeKey)
        pausedUntilMs.remove(routeKey)
        pausedAtMs.remove(routeKey)
        pausedInLowLight.remove(routeKey)
    }

    /** Switching lenses clears transient pauses so a freshly selected route can try ZSL cleanly. */
    fun onLensSelected(routeKey: String) {
        pausedUntilMs.remove(routeKey)
        pausedAtMs.remove(routeKey)
        pausedInLowLight.remove(routeKey)
        transientStreak.remove(routeKey)
    }

    /**
     * Checks whether a transiently paused route is ready to resume ZSL cleanly — either because
     * its cooldown elapsed OR because a low-light pause transitioned to bright daylight.
     */
    fun consumeReadyToResume(routeKey: String, nowMs: Long, exposureNs: Long?, effectiveIso: Int?): Boolean {
        if (routeKey in permanentlyDisabled) return false
        val until = pausedUntilMs[routeKey] ?: return false
        val pausedAt = pausedAtMs[routeKey] ?: 0L
        val lowLightDaylightRecovery = pausedInLowLight[routeKey] == true &&
            (nowMs - pausedAt) >= daylightResumeMinWaitMs &&
            exposureNs != null && exposureNs in 1L..12_000_000L &&
            effectiveIso != null && effectiveIso in 1..800
        if (nowMs >= until || lowLightDaylightRecovery) {
            pausedUntilMs.remove(routeKey)
            pausedAtMs.remove(routeKey)
            pausedInLowLight.remove(routeKey)
            return true
        }
        return false
    }
}

/**
 * Bounded, zero-copy-handoff Zero Shutter Lag (ZSL) RAW ring buffer.
 *
 * Uses up to `capacity` (default 3 = 72 MiB at 12.47 MP) reusable direct ByteBuffers in native
 * byte order. On shutter press, `takeFresh(...)` detaches slot buffer ownership directly (ZERO
 * duplicate 72-96 MiB copy spike on Android ART heap!) and lets the ring re-allocate slots lazily
 * once memory headroom is confirmed.
 *
 * All mutations run exclusively on the Camera2 handler thread (`queue`).
 */
internal class ZslRingBuffer(
    private val capacity: Int = 3,
    private val onImageClose: (Image) -> Unit = { it.close() },
    private val hasNativeMemoryHeadroom: (Long) -> Boolean = { true }
) {
    private class Slot(var buffer: ByteBuffer?) {
        var valid: Boolean = false
        var width: Int = 0
        var height: Int = 0
        var rowStrideBytes: Int = 0
        var result: R? = null
        var logical: TotalCaptureResult? = null
        var sharpness: Double = 0.0
        var timestampNs: Long = 0L
        var capturedElapsedMs: Long = 0L
        var exposureNs: Long = 1L
        var effectiveIso: Int = 100
        var black: FloatArray = FloatArray(4)
        var white: Float = 1023f
        var noiseS: Float = 0f
        var hasDngMetadata: Boolean = false
        var activePhysicalId: String? = null
        var sensorCharacteristics: C? = null
    }

    private var allocWidth: Int = 0
    private var allocHeight: Int = 0
    private var slots: Array<Slot> = emptyArray()
    private var writeCursor: Int = 0
    private val pendingImages = LinkedHashMap<Long, Image>()
    private val pendingResults = LinkedHashMap<Long, Triple<TotalCaptureResult, R, Pair<String?, C>>>()
    var matchedCount: Int = 0
        private set
    var headroomPaused: Boolean = false
        private set
    var oomEncountered: Boolean = false
        private set

    private fun allocateFrameBuffer(bytesPerFrame: Int): ByteBuffer? {
        // Check actual system/native memory headroom rather than the ART Java heap cap:
        // ByteBuffer.allocateDirect() lives in native memory (e.g. 16 GiB RAM), whereas
        // Runtime.maxMemory() only reflects the small ART Java heap (256-512 MiB).
        if (!hasNativeMemoryHeadroom(bytesPerFrame.toLong())) {
            headroomPaused = true
            return null
        }
        return try {
            ByteBuffer.allocateDirect(bytesPerFrame).order(ByteOrder.nativeOrder())
        } catch (_: Throwable) {
            oomEncountered = true
            null
        }
    }

    private fun ensureSlotsStructure(width: Int, height: Int) {
        if (allocWidth == width && allocHeight == height && slots.size == capacity) return
        clear()
        slots = Array(capacity) { Slot(null) }
        allocWidth = width
        allocHeight = height
        writeCursor = 0
        matchedCount = 0
        headroomPaused = false
        oomEncountered = false
    }

    fun clear() {
        pendingImages.values.forEach { runCatching { onImageClose(it) } }
        pendingImages.clear()
        pendingResults.clear()
        for (s in slots) {
            s.valid = false
            s.buffer = null
            s.result = null
            s.logical = null
            s.activePhysicalId = null
            s.sensorCharacteristics = null
        }
        slots = emptyArray()
        allocWidth = 0
        allocHeight = 0
        writeCursor = 0
        matchedCount = 0
        headroomPaused = false
        oomEncountered = false
    }

    fun flushPendingOnly() {
        pendingImages.values.forEach { runCatching { onImageClose(it) } }
        pendingImages.clear()
        pendingResults.clear()
    }

    fun onRepeatingImage(img: Image, route: Route, expectedRawSize: android.util.Size? = route.effectiveRaw) {
        if (expectedRawSize == null || img.width != expectedRawSize.width || img.height != expectedRawSize.height ||
            oomEncountered || headroomPaused
        ) {
            onImageClose(img)
            return
        }
        val ts = img.timestamp
        val resTriple = pendingResults.remove(ts)
        if (resTriple != null) {
            ingestMatched(img, resTriple.third.second, resTriple.third.first, resTriple.first, resTriple.second)
        } else {
            while (pendingImages.size >= 2) {
                val oldest = pendingImages.keys.first()
                pendingImages.remove(oldest)?.let { onImageClose(it) }
            }
            pendingImages[ts] = img
        }
    }

    fun onRepeatingResult(
        logical: TotalCaptureResult,
        res: R,
        route: Route,
        activePhysicalId: String? = null,
        sensorCharacteristics: C = route.c
    ) {
        if (oomEncountered || headroomPaused) return
        val ts = res[R.SENSOR_TIMESTAMP] ?: return
        val img = pendingImages.remove(ts)
        if (img != null) {
            ingestMatched(img, sensorCharacteristics, activePhysicalId, logical, res)
        } else {
            while (pendingResults.size >= 6) {
                pendingResults.remove(pendingResults.keys.first())
            }
            pendingResults[ts] = Triple(logical, res, activePhysicalId to sensorCharacteristics)
        }
    }

    private fun ingestMatched(
        img: Image,
        sensorCharacteristics: C,
        activePhysicalId: String?,
        logical: TotalCaptureResult,
        res: R
    ) {
        try {
            val w = img.width
            val h = img.height
            ensureSlotsStructure(w, h)
            val plane = img.planes[0]
            val rowStride = plane.rowStride
            val packedRowBytes = w * 2
            val frameBytes = packedRowBytes * h

            val slot = slots[writeCursor]
            writeCursor = (writeCursor + 1) % capacity

            val dst = slot.buffer?.takeIf { it.capacity() == frameBytes }
                ?: allocateFrameBuffer(frameBytes)
                ?: return
            slot.buffer = dst
            dst.clear()
            val src = plane.buffer.duplicate()
            if (rowStride == packedRowBytes && src.capacity() >= frameBytes) {
                src.position(0)
                src.limit(frameBytes)
                dst.put(src)
            } else {
                for (y in 0 until h) {
                    val off = y * rowStride
                    if (off + packedRowBytes > src.capacity()) return
                    src.limit(off + packedRowBytes)
                    src.position(off)
                    dst.put(src)
                }
            }
            dst.flip()

            slot.width = w
            slot.height = h
            slot.rowStrideBytes = packedRowBytes
            slot.result = res
            slot.logical = logical
            slot.sharpness = runCatching {
                Native.sharpness(dst, w, h, packedRowBytes)
            }.getOrDefault(0.0)
            slot.timestampNs = img.timestamp
            slot.capturedElapsedMs = SystemClock.elapsedRealtime()
            slot.exposureNs = (res[R.SENSOR_EXPOSURE_TIME] ?: 1L).coerceAtLeast(1L)
            val sensorIso = (res[R.SENSOR_SENSITIVITY] ?: 100).coerceAtLeast(1)
            val boost = (res[R.CONTROL_POST_RAW_SENSITIVITY_BOOST] ?: 100).coerceAtLeast(100)
            slot.effectiveIso = (sensorIso * (boost / 100.0)).roundToInt().coerceAtLeast(1)

            val dynBlack = res[R.SENSOR_DYNAMIC_BLACK_LEVEL]
            if (dynBlack != null && dynBlack.size >= 4) {
                for (i in 0..3) slot.black[i] = dynBlack[i]
            } else {
                val staticBl = sensorCharacteristics[C.SENSOR_BLACK_LEVEL_PATTERN]
                for (i in 0..3) slot.black[i] = staticBl?.getOffsetForIndex(i % 2, i / 2)?.toFloat() ?: 64f
            }
            slot.white = (res[R.SENSOR_DYNAMIC_WHITE_LEVEL] ?: sensorCharacteristics[C.SENSOR_INFO_WHITE_LEVEL] ?: 1023).toFloat()
            val noiseArr = res[R.SENSOR_NOISE_PROFILE]
            slot.noiseS = if (noiseArr != null && noiseArr.isNotEmpty() && noiseArr[0].first.isFinite()) {
                noiseArr[0].first.toFloat()
            } else 0f
            // DngCreator.writeByteBuffer requires valid neutral color point and color correction metadata
            slot.hasDngMetadata = (res[R.SENSOR_NEUTRAL_COLOR_POINT] != null) &&
                (res[R.COLOR_CORRECTION_GAINS] != null)
            slot.activePhysicalId = activePhysicalId
            slot.sensorCharacteristics = sensorCharacteristics
            slot.valid = true
            matchedCount++
        } catch (_: Throwable) {
            oomEncountered = true
        } finally {
            onImageClose(img)
        }
    }

    /**
     * Zero-copy ownership transfer: detaches up to `maxFrames` fresh, exposure-compatible pre-shutter
     * buffers from the ring without allocating duplicate 24 MiB direct ByteBuffers on shutter press.
     * Strictly enforces ISO ceiling, shutter limit, and per-parameter exposure match against the burst plan.
     */
    fun takeFresh(
        maxFrames: Int,
        nowElapsedMs: Long,
        maxAgeMs: Long = 450L,
        criteria: ZslFrameCriteria = ZslFrameCriteria()
    ): ZslTakeResult {
        if (maxFrames <= 0 || slots.isEmpty()) return ZslTakeResult(emptyList(), 0)
        val candidates = slots.filter {
            it.valid && it.buffer != null && it.result != null && it.logical != null &&
                (nowElapsedMs - it.capturedElapsedMs) in 0L..maxAgeMs
        }.sortedByDescending { it.timestampNs }
        if (candidates.isEmpty()) return ZslTakeResult(emptyList(), 0)

        val resolvedCriteria = if (criteria.expectedIso != null && criteria.expectedNs != null) {
            criteria
        } else {
            criteria.copy(
                expectedIso = criteria.expectedIso ?: candidates.first().effectiveIso,
                expectedNs = criteria.expectedNs ?: candidates.first().exposureNs
            )
        }

        val taken = mutableListOf<ZslFrameSnapshot>()
        var rejected = 0
        for (s in candidates) {
            if (taken.size >= maxFrames) break
            if (!ZslExposurePolicy.isFrameCompatible(s.effectiveIso, s.exposureNs, resolvedCriteria, s.activePhysicalId)) {
                rejected++
                continue
            }
            val buf = s.buffer ?: continue
            val res = s.result ?: continue
            val log = s.logical ?: continue
            val physId = s.activePhysicalId
            val sChars = s.sensorCharacteristics
            // Detach buffer ownership cleanly so the ring cannot overwrite it while capture uses it
            s.buffer = null
            s.valid = false
            s.result = null
            s.logical = null
            s.activePhysicalId = null
            s.sensorCharacteristics = null
            buf.rewind()
            taken.add(
                ZslFrameSnapshot(
                    buffer = buf,
                    width = s.width,
                    height = s.height,
                    rowStrideBytes = s.rowStrideBytes,
                    result = res,
                    logical = log,
                    sharpness = s.sharpness,
                    timestampNs = s.timestampNs,
                    capturedElapsedMs = s.capturedElapsedMs,
                    exposureNs = s.exposureNs,
                    effectiveIso = s.effectiveIso,
                    black = s.black.clone(),
                    white = s.white,
                    noiseS = s.noiseS,
                    hasDngMetadata = s.hasDngMetadata,
                    activePhysicalId = physId,
                    sensorCharacteristics = sChars
                )
            )
        }
        return ZslTakeResult(taken, rejected)
    }
}
