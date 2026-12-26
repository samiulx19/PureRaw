package org.pureraw.camera

import android.graphics.Rect
import android.hardware.camera2.params.Face
import kotlin.math.*

/**
 * Normalizes up to 4 top-scoring Camera2 face bounding rectangles into [0, 1] active-array
 * coordinates [x0, y0, x1, y1] for subject-aware G7 exposure metering.
 */
internal fun normalizeFaceBoxes(
    boundsAndScores: List<Pair<Int, IntArray>>,
    activeLeft: Int,
    activeTop: Int,
    activeWidth: Int,
    activeHeight: Int
): FloatArray {
    if (boundsAndScores.isEmpty() || activeWidth <= 0 || activeHeight <= 0) return FloatArray(0)
    val aw = activeWidth.toFloat()
    val ah = activeHeight.toFloat()
    val valid = boundsAndScores.mapNotNull { (score, b) ->
        if (b.size < 4) return@mapNotNull null
        val x0 = ((b[0] - activeLeft) / aw).coerceIn(0f, 1f)
        val y0 = ((b[1] - activeTop) / ah).coerceIn(0f, 1f)
        val x1 = ((b[2] - activeLeft) / aw).coerceIn(0f, 1f)
        val y1 = ((b[3] - activeTop) / ah).coerceIn(0f, 1f)
        val w = x1 - x0
        val h = y1 - y0
        if (w < 0.02f || h < 0.02f) return@mapNotNull null
        Triple(score, w * h, floatArrayOf(x0, y0, x1, y1))
    }.sortedWith(compareByDescending<Triple<Int, Float, FloatArray>> { it.first }.thenByDescending { it.second })
        .take(4)
    if (valid.isEmpty()) return FloatArray(0)
    val out = FloatArray(valid.size * 4)
    for (i in valid.indices) {
        val box = valid[i].third
        out[i * 4 + 0] = box[0]
        out[i * 4 + 1] = box[1]
        out[i * 4 + 2] = box[2]
        out[i * 4 + 3] = box[3]
    }
    return out
}

internal fun extractNormalizedFaceBoxes(faces: Array<Face>?, activeArray: Rect?): FloatArray {
    if (faces.isNullOrEmpty() || activeArray == null) return FloatArray(0)
    val list = faces.mapNotNull { f ->
        val r = f.bounds ?: return@mapNotNull null
        f.score to intArrayOf(r.left, r.top, r.right, r.bottom)
    }
    return normalizeFaceBoxes(list, activeArray.left, activeArray.top, activeArray.width(), activeArray.height())
}

internal data class AdjustmentRange(val low: Double, val high: Double) {
    init {
        require(low.isFinite() && high.isFinite() && low < high) { "Invalid range [$low, $high]" }
    }
    fun clamp(value: Double): Double = value.coerceIn(low, high)
    fun value(at: Double, logarithmic: Boolean): Double {
        val t = at.coerceIn(0.0, 1.0)
        if (logarithmic && low > 0.0) {
            return clamp(exp(ln(low) + t * ln(high / low)))
        }
        return clamp(low + t * (high - low))
    }
    fun fraction(of: Double, logarithmic: Boolean): Double {
        val v = clamp(of)
        if (logarithmic && low > 0.0) {
            return (ln(v / low) / ln(high / low)).coerceIn(0.0, 1.0)
        }
        return ((v - low) / (high - low)).coerceIn(0.0, 1.0)
    }
}

internal object ShutterSpeedScale {
    val standardStops = doubleArrayOf(
        1.0 / 8000, 1.0 / 6400, 1.0 / 5000, 1.0 / 4000, 1.0 / 3200, 1.0 / 2500,
        1.0 / 2000, 1.0 / 1600, 1.0 / 1250, 1.0 / 1000, 1.0 / 800, 1.0 / 640,
        1.0 / 500, 1.0 / 400, 1.0 / 320, 1.0 / 250, 1.0 / 200, 1.0 / 160,
        1.0 / 125, 1.0 / 100, 1.0 / 80, 1.0 / 60, 1.0 / 50, 1.0 / 40,
        1.0 / 30, 1.0 / 25, 1.0 / 20, 1.0 / 15, 1.0 / 13, 1.0 / 10,
        1.0 / 8, 1.0 / 6, 1.0 / 5, 1.0 / 4, 1.0 / 3, 0.4, 0.5, 0.6, 0.8, 1.0,
        1.3, 1.6, 2.0, 2.5, 3.2, 4.0, 5.0, 6.0, 8.0, 10.0, 13.0, 15.0, 20.0, 25.0, 30.0
    )

    fun snapIfClose(seconds: Double, range: AdjustmentRange, toleranceRatio: Double = 0.06): Double {
        val clamped = range.clamp(seconds)
        var best = clamped
        var bestErr = Double.POSITIVE_INFINITY
        for (stop in standardStops) {
            if (stop < range.low || stop > range.high) continue
            val err = abs(ln(stop / clamped))
            if (err < bestErr) {
                bestErr = err
                best = stop
            }
        }
        return if (bestErr <= toleranceRatio) best else clamped
    }

    fun formatSeconds(seconds: Double?): String {
        if (seconds == null || !seconds.isFinite() || seconds <= 0.0) return "—"
        if (seconds < 0.35) {
            val denom = max(1L, (1.0 / seconds).roundToLong())
            return "1/$denom"
        }
        return if (seconds >= 0.95) "%.1f\"".format(seconds) else "%.2f\"".format(seconds)
    }

    fun formatNanos(ns: Long?): String {
        if (ns == null || ns <= 0L) return "—"
        return formatSeconds(ns / 1e9)
    }
}

internal enum class ExposureMeterSeverity {
    BALANCED, UNDEREXPOSED, UNDEREXPOSED_SEVERE, OVEREXPOSED, OVEREXPOSED_SEVERE
}

internal data class ExposureMeterReading(
    val offsetEV: Double,
    val clampedFraction: Float,
    val severity: ExposureMeterSeverity,
    val label: String
) {
    companion object {
        fun from(offsetEV: Double): ExposureMeterReading {
            val ev = if (offsetEV.isFinite()) offsetEV else 0.0
            val clamped = (ev / 3.0).coerceIn(-1.0, 1.0).toFloat()
            val severity = when {
                ev <= -1.5 -> ExposureMeterSeverity.UNDEREXPOSED_SEVERE
                ev <= -0.6 -> ExposureMeterSeverity.UNDEREXPOSED
                ev >= 1.5 -> ExposureMeterSeverity.OVEREXPOSED_SEVERE
                ev >= 0.6 -> ExposureMeterSeverity.OVEREXPOSED
                else -> ExposureMeterSeverity.BALANCED
            }
            val label = if (abs(ev) < 0.05) "0.0 EV" else "%+.1f EV".format(ev)
            return ExposureMeterReading(ev, clamped, severity, label)
        }
    }
}

internal enum class CameraMode(val title: String) {
    AUTO("AUTO"), MANUAL("MANUAL")
}

internal enum class CompositionGuide(val label: String) {
    OFF("Off"), THIRDS("Thirds"), CROSSHAIR("Crosshair"), GOLDEN("Golden")
}

internal enum class PeakingColor(val label: String) {
    OFF("Off"), RED("Red"), YELLOW("Yellow"), WHITE("White");
    val isEnabled get() = this != OFF
}

internal enum class ZebraThreshold(val percent: Int, val label: String) {
    OFF(0, "Off"), P70(70, "70%"), P90(90, "90%"), P95(95, "95%"), P100(100, "100%");
    val isEnabled get() = this != OFF
    val cutoff get() = if (this == P100) 0.992f else percent / 100f
}

internal enum class HistogramMode(val label: String) {
    OFF("Off"), LUMA("Luma"), RGB("RGB");
    val isEnabled get() = this != OFF
}

internal enum class ExposureStrategy(val label: String, val shortLabel: String) {
    STANDARD("Standard Auto", "Std"),
    BALANCED_RAW("Balanced RAW", "RAW"),
    HIGHLIGHT_PRIORITY("Highlight Priority", "HL")
}

internal enum class ProcessingBackend(val label: String, val shortLabel: String) {
    AUTO("Auto (Vulkan GPU)", "Auto"),
    CPU("CPU (PureRAW-CPU-5)", "CPU"),
    GPU("Vulkan GPU", "GPU")
}

internal enum class ComputationalMode(val label: String, val shortLabel: String) {
    AUTO_BURST("Auto (Adaptive)", "Auto"),
    FORCE_HDR("Force HDR (+2 EV)", "HDR"),
    SINGLE_FRAME("Single Frame", "Single")
}

internal enum class SuperResZoom(val scale: Float, val label: String, val shortLabel: String) {
    OFF(1.0f, "Off (Native Optical)", "1×"),
    ZOOM_2X(2.0f, "2× Super-Res (Exp.)", "2× SR");
    val isActive: Boolean get() = scale > 1.05f
    fun badgeForFocalMm(equivMm: Double?): String {
        if (!isActive) return ""
        val mm = equivMm?.takeIf { it.isFinite() && it > 0.0 }
        val effMm = mm?.let { (it * scale).roundToInt() }
        val equivMult = mm?.let { (it * scale / 23.5).roundToInt().coerceAtLeast(2) }
        return when {
            effMm != null && equivMult != null && equivMult >= 5 -> "${equivMult}× SR · ${effMm}mm (COMP)"
            effMm != null -> "2× SR · ${effMm}mm (COMP)"
            else -> "2× SR (COMP)"
        }
    }
}

internal enum class BurstFrameCount(val frames: Int?, val label: String, val shortLabel: String) {
    AUTO(null, "Auto", "Auto"),
    F4(4, "4 Frames", "4f"),
    F6(6, "6 Frames", "6f"),
    F8(8, "8 Frames", "8f"),
    F12(12, "12 Frames", "12f")
}

internal data class BurstPlan(
    val frameCount: Int,
    val baseFrames: Int = frameCount,
    val shortFrames: Int = 0,
    val exposureOffsetEv: Double = 0.0,
    val shortExposureOffsetEv: Double = 0.0,
    val recoveryEv: Float = 0f,
    val targetIso: Int? = null,
    val targetShutterNs: Long? = null,
    val shortIso: Int? = null,
    val shortShutterNs: Long? = null,
    val useManualLock: Boolean = false,
    val reason: String = "Single frame"
) {
    val isBurst: Boolean get() = frameCount > 1
    val isMixedHdr: Boolean get() = shortFrames > 0 && shortIso != null && shortShutterNs != null
}

/**
 * Scene-adaptive computational RAW burst & mixed-exposure HDR planner.
 *
 * Uses metered ISO/shutter, live preview luminance percentiles (p10/p50/p98), single-channel
 * highlight saturation risk, frame-to-frame motion score, focal length, thermal state, and
 * hardware sync capabilities. Preserves Manual mode and Single Frame toggle strictly.
 */
internal object BurstPlanner {
    private fun solveUnderexposedPair(
        baseIso: Int,
        baseNs: Long,
        offsetEv: Double,
        hwIsoMin: Int,
        hwIsoMax: Int,
        hwShutterMinNs: Long,
        hwShutterMaxNs: Long
    ): Triple<Int, Long, Double> {
        val scale = 2.0.pow(offsetEv)
        // Shorten shutter speed first (reduces motion blur AND protects highlights), then lower ISO.
        val wantedNs = (baseNs.toDouble() * scale).roundToLong()
        val clampedNs = wantedNs.coerceIn(hwShutterMinNs, hwShutterMaxNs)
        val remainingScale = if (baseNs > 0L) (scale * baseNs.toDouble() / clampedNs.toDouble()) else 1.0
        val clampedIso = (baseIso.toDouble() * remainingScale).roundToInt().coerceIn(hwIsoMin, hwIsoMax)
        val actualScale = (clampedIso.toDouble() * clampedNs.toDouble()) /
            max(1.0, baseIso.toDouble() * baseNs.toDouble())
        val actualEv = if (actualScale > 0.0) log2(actualScale) else 0.0
        return Triple(clampedIso, clampedNs, actualEv)
    }

    fun plan(
        mode: ComputationalMode,
        isManualMode: Boolean,
        isRawOnly: Boolean,
        supportsManualSensor: Boolean,
        syncMaxLatency: Int,
        meteredSensorIso: Int?,
        meteredBoost: Int,
        meteredShutterNs: Long?,
        autoDecision: AutoExposureDecision?,
        hwIsoMin: Int,
        hwIsoMax: Int,
        hwShutterMinNs: Long,
        hwShutterMaxNs: Long,
        telemetry: PreviewTelemetry?,
        equivFocalMm: Double?,
        thermalConstrained: Boolean,
        manualFrameCount: BurstFrameCount = BurstFrameCount.AUTO,
        superResScale: Float = 1.0f,
        gyroRadPerSec: Double = 0.0
    ): BurstPlan {
        val wantSr = superResScale > 1.05f
        if (mode == ComputationalMode.SINGLE_FRAME) {
            return BurstPlan(frameCount = 1, reason = "Single-frame mode selected")
        }
        if (isManualMode && !wantSr && manualFrameCount.frames == null && mode != ComputationalMode.FORCE_HDR) {
            return BurstPlan(frameCount = 1, reason = "Manual exposure preserved")
        }
        if (isRawOnly) {
            return BurstPlan(frameCount = 1, reason = "RAW-only capture")
        }
        val baseIso = autoDecision?.takeIf { it.overrideActive }?.targetIso ?: meteredSensorIso
        val baseNs = autoDecision?.takeIf { it.overrideActive }?.targetShutterNs ?: meteredShutterNs
        if (baseIso == null || baseIso <= 0 || baseNs == null || baseNs <= 0L) {
            return BurstPlan(frameCount = 1, reason = "Metering unavailable")
        }

        val safeIsoMin = max(1, hwIsoMin)
        val safeIsoMax = max(safeIsoMin, hwIsoMax)
        val safeShMin = max(1L, hwShutterMinNs)
        val safeShMax = max(safeShMin, hwShutterMaxNs)
        val effIso = if (autoDecision?.overrideActive == true) {
            baseIso
        } else {
            (baseIso * (max(100, meteredBoost) / 100.0)).roundToInt()
        }

        val forcedHdr = (mode == ComputationalMode.FORCE_HDR)
        val userFrames = manualFrameCount.frames
        val aeShortfallEv = if (!isManualMode) (autoDecision?.shortfallEv ?: 0.0) else 0.0

        // Reliable highlight saturation risk detection: distinguishes mild/moderate clipping
        // (suited to Indigo-style conservative equal-exposure underexposure at low ISO) from
        // severe backlighting or high-ISO highlight clipping (where -2 EV short brackets add true HDR headroom).
        val clipFrac = telemetry?.clippedChannelFraction ?: 0.0
        val hlFrac = telemetry?.highlightFraction ?: 0.0
        val p10 = telemetry?.p10Luma ?: 0.20
        val p50 = telemetry?.p50Luma ?: 0.40
        val p98 = telemetry?.p98Luma ?: 0.80
        val highlightRisk = forcedHdr || (telemetry != null && (
            clipFrac >= 0.010 || hlFrac >= 0.008 || (p98 >= 0.96 && p50 < 0.35)
            ))
        val severeBacklight = telemetry != null && hlFrac >= 0.10 && p50 < 0.35
        val highMotion = !forcedHdr && (
            (telemetry != null && telemetry.motionScore >= 0.055) ||
                (gyroRadPerSec.isFinite() && gyroRadPerSec >= 0.45)
            )
        val cleanDaylight = !forcedHdr && !wantSr && userFrames == null && effIso <= 125 && !highlightRisk &&
            aeShortfallEv > -0.15 && (telemetry == null || p10 >= 0.16)

        val canLockZeroLatency = supportsManualSensor && syncMaxLatency == 0
        val focalMm = equivFocalMm?.takeIf { it.isFinite() && it > 0.0 } ?: 24.0
        val maxHoldMs = if (userFrames != null) 1_100L else if (wantSr) 720L else if (focalMm >= 60.0) 520L else 560L

        // Indigo-inspired conservative equal-exposure highlight protection for low/mid-ISO scenes
        // with moderate highlight clipping: avoids mixed-exposure alignment/ghosting overhead AND
        // shortens shutter speed (improving motion freeze even when preview motionScore is elevated!)
        // while preserving clean highlights via -0.5 to -0.75 EV equal-exposure fusion + exact recoveryEv.
        val moderateDaylightHighlight = !forcedHdr && !wantSr && !isManualMode && !severeBacklight &&
            highlightRisk && canLockZeroLatency &&
            effIso <= 360 && hlFrac < 0.08 && clipFrac < 0.06

        var desiredBase: Int
        var desiredShort = 0
        var baseOffsetEv = 0.0
        var shortDeltaEv = 0.0
        var reason: String

        when {
            cleanDaylight -> {
                // Indigo-style fast 3-frame daylight fusion: recovers +4.8 dB corner SNR on high-LSC
                // lenses (e.g. 15mm ultrawide 5.2x corner GainMap) at ~100ms total capture (~0-33ms with ZSL).
                // Users wanting strictly 1 frame can still choose Single Frame mode explicitly.
                desiredBase = 3
                reason = "Clean daylight burst (3f, ISO $effIso)"
            }
            moderateDaylightHighlight -> {
                desiredBase = userFrames ?: 4
                desiredShort = 0
                baseOffsetEv = if (clipFrac >= 0.030 || hlFrac >= 0.040) -0.75 else -0.50
                reason = "Highlight-protecting burst (${desiredBase}f equal, ${"%.2f".format(baseOffsetEv)} EV)"
            }
            highlightRisk && !isManualMode && canLockZeroLatency && !highMotion -> {
                desiredBase = userFrames ?: when {
                    wantSr -> 8
                    effIso >= 600 -> 6
                    else -> 4
                }
                desiredShort = 2
                baseOffsetEv = if (severeBacklight && !isManualMode) -0.5 else 0.0
                shortDeltaEv = -2.0 // -2.0 EV short highlight-rescue bracket (up to +2 stops HDR headroom)
                reason = when {
                    wantSr -> "Super-Res HDR burst (${desiredBase}+${desiredShort}f, -2.0 EV rescue)"
                    forcedHdr -> "Forced HDR burst (${desiredBase}+${desiredShort}f, -2.0 EV rescue)"
                    severeBacklight -> "Mixed HDR backlit burst (${desiredBase}+${desiredShort}f, -0.5/-2.0 EV)"
                    else -> "Mixed HDR burst (${desiredBase}+${desiredShort}f, -2.0 EV rescue)"
                }
            }
            userFrames != null -> {
                desiredBase = userFrames
                reason = if (isManualMode) {
                    "Manual burst (${desiredBase}f, fixed exposure)"
                } else if (wantSr) {
                    "Manual Super-Res burst (${desiredBase}f, ISO $effIso)"
                } else {
                    "Manual burst (${desiredBase}f, ISO $effIso)"
                }
            }
            isManualMode -> {
                // True Manual mode never alters the user's requested ISO or shutter speed.
                desiredBase = if (wantSr) 8 else 1
                desiredShort = 0
                reason = if (wantSr) "Manual Super-Res burst (${desiredBase}f, fixed exposure)" else "Manual exposure preserved"
            }
            wantSr -> {
                // Multi-frame RAW super-resolution needs >= 8 independent subpixel samples whenever motion allows
                desiredBase = if (highMotion) 6 else 8
                reason = "Super-Res RAW burst (${desiredBase}f, ISO $effIso)"
            }
            highlightRisk -> {
                desiredBase = if (highMotion) 4 else 6
                reason = if (highMotion) {
                    "Motion-safe HDR burst (${desiredBase}f equal)"
                } else {
                    "Backlit burst (${desiredBase}f equal)"
                }
            }
            effIso >= 900 || aeShortfallEv <= -0.25 -> {
                // High-ISO or AE-ceiling-limited scene without clipping risk: dedicate full burst
                // budget to equal-exposure SNR accumulation rather than wasted short brackets.
                desiredBase = if (highMotion) 4 else 8
                reason = if (highMotion) {
                    "Motion-bounded low-light burst (${desiredBase}f, ISO $effIso)"
                } else {
                    "Low-light SNR burst (${desiredBase}f, ISO $effIso)"
                }
            }
            effIso >= 350 -> {
                // Noise-aware marginal SNR allocation: 6f when shadows are dark, 4f when well-lit or moving.
                desiredBase = if (highMotion || p10 >= 0.14) 4 else 6
                reason = "Mid-ISO SNR burst (${desiredBase}f, ISO $effIso)"
            }
            effIso <= 220 && p10 >= 0.10 -> {
                // Economy 3-frame burst in bright/moderate light: +4.8 dB SNR without unnecessary 4th-frame latency.
                desiredBase = 3
                reason = "Light handheld SNR burst (${desiredBase}f, ISO $effIso)"
            }
            else -> {
                desiredBase = 4
                reason = "Handheld SNR burst (${desiredBase}f, ISO $effIso)"
            }
        }

        if (isManualMode && desiredBase <= 1) {
            return BurstPlan(frameCount = 1, reason = "Manual exposure preserved")
        }

        var lockIso: Int? = null
        var lockNs: Long? = null
        var sIso: Int? = null
        var sNs: Long? = null
        var actualBaseEv = 0.0
        var actualShortEv = 0.0
        var recoveryEv = 0f
        var useLock = false

        if (canLockZeroLatency) {
            var effBaseIso = baseIso
            var effBaseNs = baseNs
            // Motion-aware shutter selection: when elevated subject/camera motion is detected in Auto mode
            // and shutter is slower than 1/125s with ISO headroom below hardware/AE ceiling, shorten shutter
            // up to 2x and raise ISO proportionally to freeze motion without changing total exposure.
            if (highMotion && !isManualMode && baseOffsetEv == 0.0 && baseNs > 8_000_000L) {
                val maxMotionIso = if (autoDecision?.overrideActive == true) {
                    autoDecision.targetIso
                } else {
                    min(safeIsoMax, 3200)
                }
                val isoHeadroom = maxMotionIso.toDouble() / max(1, baseIso).toDouble()
                if (isoHeadroom >= 1.35) {
                    val speedup = min(2.0, min(isoHeadroom, baseNs.toDouble() / 8_000_000.0))
                    val fastNs = (baseNs.toDouble() / speedup).roundToLong().coerceIn(safeShMin, safeShMax)
                    val fastIso = (baseIso.toDouble() * (baseNs.toDouble() / fastNs.toDouble())).roundToInt()
                        .coerceIn(safeIsoMin, maxMotionIso)
                    effBaseIso = fastIso
                    effBaseNs = fastNs
                    reason = "$reason [motion-freeze ${ShutterSpeedScale.formatNanos(fastNs)}]"
                }
            }

            val (bIso, bNs, bEv) = solveUnderexposedPair(
                effBaseIso, effBaseNs, baseOffsetEv, safeIsoMin, safeIsoMax, safeShMin, safeShMax
            )
            lockIso = bIso
            lockNs = bNs
            actualBaseEv = if (abs(bEv) < 0.05) 0.0 else bEv
            recoveryEv = if (actualBaseEv < -0.08) (-actualBaseEv).toFloat().coerceIn(0f, 1.5f) else 0f
            useLock = true

            if (desiredShort > 0) {
                val (shIso, shNs, shEvRelBase) = solveUnderexposedPair(
                    bIso, bNs, shortDeltaEv, safeIsoMin, safeIsoMax, safeShMin, safeShMax
                )
                // Only emit short HDR frames if hardware can genuinely drop >= 0.6 EV below base
                if (shEvRelBase <= -0.60) {
                    sIso = shIso
                    sNs = shNs
                    actualShortEv = shEvRelBase
                } else {
                    desiredShort = 0
                    reason = "Handheld burst (${desiredBase}f, ISO $effIso [short floor reached])"
                }
            }
        }

        // Bound total handheld burst capture duration so users avoid motion smear.
        // Minimum frame period reflects measured 30 fps (33 ms) full-res RAW delivery on Dimensity 9400.
        val maxTotal = if (userFrames != null) 14 else 10
        val baseFrameMs = max(33L, ((lockNs ?: baseNs) / 1_000_000L) + 12L)
        val shortTotalMs = if (desiredShort > 0) desiredShort * max(33L, ((sNs ?: baseNs) / 1_000_000L) + 12L) else 0L
        val availForBaseMs = max(baseFrameMs * 2L, maxHoldMs - shortTotalMs)
        val maxBaseByTime = max(2, (availForBaseMs / baseFrameMs).toInt())
        val finalBase = if (userFrames != null) desiredBase.coerceIn(2, 12)
        else min(desiredBase, maxBaseByTime).coerceIn(2, 8)
        val finalShort = if (desiredShort > 0) min(desiredShort, max(0, maxTotal - finalBase)) else 0
        val finalTotal = finalBase + finalShort
        // When hardware AE hit the ISO/shutter ceiling (negative shortfallEv) and we are capturing
        // >= 4 base SNR frames in Auto mode, schedule a bounded exposure recovery leveraging burst SNR.
        if (!isManualMode && aeShortfallEv <= -0.15 && finalBase >= 4) {
            val shortfallRec = ((-aeShortfallEv) * 0.72).toFloat().coerceIn(0f, 0.85f)
            recoveryEv = (recoveryEv + shortfallRec).coerceIn(0f, 1.5f)
        }
        if (finalBase != desiredBase || finalShort != desiredShort) {
            reason = "$reason [capped ${finalBase}+${finalShort}f]"
        }
        // Keep thermalConstrained parameter referenced cleanly (thermal backpressure lives in ProcessingQueue)
        @Suppress("UNUSED_EXPRESSION") thermalConstrained

        return BurstPlan(
            frameCount = finalTotal,
            baseFrames = finalBase,
            shortFrames = finalShort,
            exposureOffsetEv = actualBaseEv,
            shortExposureOffsetEv = actualShortEv,
            recoveryEv = recoveryEv,
            targetIso = lockIso,
            targetShutterNs = lockNs,
            shortIso = if (finalShort > 0) sIso else null,
            shortShutterNs = if (finalShort > 0) sNs else null,
            useManualLock = useLock,
            reason = reason
        )
    }
}

internal enum class AutoIsoLimit(val maxIso: Int?, val label: String, val shortLabel: String) {
    ISO_400(400, "ISO 400", "400"),
    ISO_800(800, "ISO 800", "800"),
    ISO_1600(1600, "ISO 1600", "1600"),
    ISO_3200(3200, "ISO 3200", "3200"),
    ISO_6400(6400, "ISO 6400", "6400"),
    ISO_12800(12800, "ISO 12800", "12.8k"),
    UNLIMITED(null, "Unlimited", "Max")
}

internal enum class AutoMinShutter(val maxExposureNs: Long?, val label: String, val shortLabel: String) {
    AUTO(null, "Auto (Focal)", "Auto"),
    S_1_250(4_000_000L, "1/250s", "1/250"),
    S_1_125(8_000_000L, "1/125s", "1/125"),
    S_1_60(16_666_667L, "1/60s", "1/60"),
    S_1_30(33_333_333L, "1/30s", "1/30"),
    S_1_15(66_666_667L, "1/15s", "1/15"),
    S_1_8(125_000_000L, "1/8s", "1/8"),
    S_1_4(250_000_000L, "1/4s", "1/4")
}

internal data class AutoExposureLimits(
    val isoLimit: AutoIsoLimit = AutoIsoLimit.ISO_3200,
    val minShutter: AutoMinShutter = AutoMinShutter.AUTO
) {
    val hasAnyConstraint: Boolean get() = isoLimit.maxIso != null || minShutter.maxExposureNs != null
}

internal data class AutoExposureDecision(
    val overrideActive: Boolean,
    val targetIso: Int,
    val targetShutterNs: Long,
    val meteredEffectiveIso: Int,
    val shortfallEv: Double,
    val isoClamped: Boolean,
    val shutterClamped: Boolean,
    val unsupportedByLens: Boolean
) {
    val isUnderexposed: Boolean get() = shortfallEv <= -0.15
    val isSeverelyUnderexposed: Boolean get() = shortfallEv <= -1.5
    val atCeiling: Boolean get() = isoClamped && shutterClamped
}

/**
 * Capability-aware Auto-ISO and Minimum-Shutter solver for Camera2.
 *
 * Camera2 does not expose direct AE ISO-ceiling or minimum-shutter keys. When a lens supports
 * MANUAL_SENSOR, PureRAW lets hardware AE meter the true scene (preserving matrix/spot metering,
 * AE lock, user EV and Balanced RAW / Highlight Priority offsets), accounts for both
 * SENSOR_SENSITIVITY and CONTROL_POST_RAW_SENSITIVITY_BOOST, and solves an exact exposure-equivalent
 * (ISO, shutter) pair within the user's constraints for capture—reporting any honest EV shortfall
 * when both limits are reached instead of faking readouts or boosting brightness in rendering.
 */
internal object AutoExposureSolver {
    fun focalAwareSlowestShutterNs(equivFocalMm: Double?): Long {
        val mm = equivFocalMm?.takeIf { it.isFinite() && it > 0.0 } ?: 24.0
        return when {
            mm <= 28.0 -> 66_666_667L  // 1/15s handheld OIS floor for UW / Wide
            mm <= 85.0 -> 50_000_000L  // 1/20s handheld OIS floor for normal / 2x / 3x telephoto (e.g. 73mm OIS)
            else -> 33_333_333L        // 1/30s for super-telephoto (>85mm)
        }
    }

    fun solve(
        meteredSensorIso: Int,
        meteredBoost: Int,
        meteredShutterNs: Long,
        hwIsoMin: Int,
        hwIsoMax: Int,
        hwShutterMinNs: Long,
        hwShutterMaxNs: Long,
        supportsManualSensor: Boolean,
        equivFocalMm: Double?,
        limits: AutoExposureLimits
    ): AutoExposureDecision {
        val safeIsoMin = max(1, hwIsoMin)
        val safeIsoMax = max(safeIsoMin, hwIsoMax)
        val safeShMin = max(1L, hwShutterMinNs)
        val safeShMax = max(safeShMin, hwShutterMaxNs)
        val safeSensorIso = max(1, meteredSensorIso)
        val safeShutterNs = max(1L, meteredShutterNs)
        val boostFactor = max(100, meteredBoost) / 100.0
        val meteredEffIso = max(1, (safeSensorIso * boostFactor).roundToInt())
        val targetProduct = safeSensorIso.toDouble() * boostFactor * safeShutterNs.toDouble()

        val capIso = limits.isoLimit.maxIso?.coerceIn(safeIsoMin, safeIsoMax) ?: safeIsoMax
        val explicitMaxShutterNs = limits.minShutter.maxExposureNs?.coerceIn(safeShMin, safeShMax)
        val autoFloorShutterNs = focalAwareSlowestShutterNs(equivFocalMm).coerceIn(safeShMin, safeShMax)
        val maxShutterNs = explicitMaxShutterNs
            ?: max(safeShutterNs.coerceIn(safeShMin, safeShMax), autoFloorShutterNs)

        val isoViolated = limits.isoLimit.maxIso != null && meteredEffIso > capIso
        val shutterViolated = explicitMaxShutterNs != null && safeShutterNs > explicitMaxShutterNs

        if (!isoViolated && !shutterViolated) {
            return AutoExposureDecision(
                overrideActive = false,
                targetIso = safeSensorIso,
                targetShutterNs = safeShutterNs,
                meteredEffectiveIso = meteredEffIso,
                shortfallEv = 0.0,
                isoClamped = false,
                shutterClamped = false,
                unsupportedByLens = false
            )
        }

        if (!supportsManualSensor) {
            return AutoExposureDecision(
                overrideActive = false,
                targetIso = safeSensorIso,
                targetShutterNs = safeShutterNs,
                meteredEffectiveIso = meteredEffIso,
                shortfallEv = 0.0,
                isoClamped = isoViolated,
                shutterClamped = shutterViolated,
                unsupportedByLens = true
            )
        }

        val solvedIso: Int
        val solvedShutterNs: Long
        if (shutterViolated && !isoViolated) {
            // Respect explicit minimum shutter speed first; raise ISO up to capIso to hold exposure.
            solvedShutterNs = maxShutterNs
            solvedIso = (targetProduct / solvedShutterNs.toDouble()).roundToInt().coerceIn(safeIsoMin, capIso)
        } else {
            // Cap ISO at ceiling first; slow shutter down to maxShutterNs to preserve full exposure.
            solvedIso = capIso
            solvedShutterNs = (targetProduct / solvedIso.toDouble()).roundToLong().coerceIn(safeShMin, maxShutterNs)
        }

        val achievedProduct = solvedIso.toDouble() * solvedShutterNs.toDouble()
        val rawEv = if (targetProduct > 0.0 && achievedProduct > 0.0) log2(achievedProduct / targetProduct) else 0.0
        val shortfallEv = if (abs(rawEv) < 0.05) 0.0 else rawEv

        val isIsoClamped = limits.isoLimit.maxIso != null && solvedIso >= capIso &&
            (isoViolated || shortfallEv <= -0.05 || (shutterViolated && targetProduct / solvedShutterNs.toDouble() >= capIso))
        val isShutterClamped = solvedShutterNs >= maxShutterNs &&
            (shutterViolated || shortfallEv <= -0.05 || (isoViolated && targetProduct / solvedIso.toDouble() >= maxShutterNs))

        return AutoExposureDecision(
            overrideActive = true,
            targetIso = solvedIso,
            targetShutterNs = solvedShutterNs,
            meteredEffectiveIso = meteredEffIso,
            shortfallEv = shortfallEv,
            isoClamped = isIsoClamped,
            shutterClamped = isShutterClamped,
            unsupportedByLens = false
        )
    }
}

internal enum class PreviewPipelineMode(val label: String, val shortLabel: String) {
    STANDARD_ISP("Standard Camera ISP", "ISP"),
    GPU_PROFILE("PureRAW GPU (Default)", "GPU")
}

internal enum class SelfTimerOption(val seconds: Int, val label: String) {
    OFF(0, "Off"), THREE(3, "3s"), FIVE(5, "5s"), TEN(10, "10s");
    fun next(): SelfTimerOption = entries[(ordinal + 1) % entries.size]
}

internal enum class CaptureFormat(val label: String, val shortLabel: String) {
    RAW_AND_JPEG("RAW+JPEG", "R+J"),
    RAW("RAW", "RAW"),
    JPEG("JPEG", "JPG"),
    FUSED_DNG_AND_JPEG("Fused DNG+JPEG", "F+J"),
    FUSED_DNG("Fused DNG", "FDNG"),
    ALL("RAW+Fused+JPEG", "ALL");
    val rendersJpeg get() = this != RAW && this != FUSED_DNG
    val keepsRaw get() = this == RAW_AND_JPEG || this == RAW || this == ALL
    val writesFusedDng get() = this == FUSED_DNG_AND_JPEG || this == FUSED_DNG || this == ALL
    val isUntouchedRawOnly get() = this == RAW
    fun next(): CaptureFormat = entries[(ordinal + 1) % entries.size]
}

internal enum class StorageDestination(val label: String) {
    PRIVATE("PureRAW"),
    BOTH("Both"),
    PICTURES("Pictures");
    val includesPrivate get() = this != PICTURES
    val includesPictures get() = this != PRIVATE
}

internal data class IntervalometerConfig(
    val intervalSeconds: Int = 5,
    val frameLimit: Int? = 10,
    val initialDelaySeconds: Int = 0,
    val lockAEAF: Boolean = true
)

internal data class IntervalometerState(
    val isRunning: Boolean = false,
    val initialDelayRemaining: Int = 0,
    val capturedFrames: Int = 0,
    val targetFrames: Int? = null,
    val requestedInterval: Double = 5.0,
    val effectiveInterval: Double = 5.0
)

internal data class HistogramData(
    val luma: IntArray = IntArray(32),
    val red: IntArray = IntArray(32),
    val green: IntArray = IntArray(32),
    val blue: IntArray = IntArray(32)
) {
    override fun equals(other: Any?): Boolean =
        other is HistogramData && luma.contentEquals(other.luma) &&
            red.contentEquals(other.red) && green.contentEquals(other.green) && blue.contentEquals(other.blue)
    override fun hashCode(): Int = luma.contentHashCode()
}

internal data class PreviewTelemetry(
    val histogram: HistogramData = HistogramData(),
    val meanLuma: Double = 0.0,
    val p10Luma: Double = 0.0,
    val p50Luma: Double = 0.0,
    val p90Luma: Double = 0.0,
    val p98Luma: Double = 0.0,
    val shadowFraction: Double = 0.0,
    val highlightFraction: Double = 0.0,
    val clippedChannelFraction: Double = 0.0,
    val motionScore: Double = 0.0,
    val previewFps: Float = 0f,
    val analysisMs: Float = 0f
)

internal data class PerformanceSnapshot(
    val previewFps: Float = 0f,
    val analysisMs: Float = 0f,
    val lastCaptureLatencyMs: Long? = null,
    val lastRenderDurationMs: Long? = null,
    val processingQueueDepth: Int = 0,
    val thermalStateLabel: String = "Nominal",
    val availableStorageBytes: Long? = null,
    val failureCount: Int = 0
)

internal class CaptureQueueGate(
    private val maxNormal: Int = 2,
    private val maxThermalConstrained: Int = 1
) {
    @Volatile var inFlight: Int = 0
        private set
    fun limit(thermalConstrained: Boolean): Int = if (thermalConstrained) maxThermalConstrained else maxNormal
    @Synchronized fun tryAcquire(thermalConstrained: Boolean): Boolean {
        if (inFlight >= limit(thermalConstrained)) return false
        inFlight++
        return true
    }
    @Synchronized fun release() {
        inFlight = max(0, inFlight - 1)
    }
}

// Sensor-calibrated Manual White Balance lives in ManualWhiteBalance.kt (replacing the
// uncalibrated display-sRGB KelvinGains approximation).

// Preserved deterministic math functions (also verified by existing unit tests).
internal fun logarithmic(step: Int, min: Long, max: Long): Long {
    require(min > 0 && max >= min && step in 0..1000)
    return (min * exp(step / 1000.0 * ln(max.toDouble() / min))).roundToLong().coerceIn(min, max)
}

internal fun orientation(sensor: Int, rotation: Int) = when ((sensor - rotation + 360) % 360) {
    0 -> 1
    90 -> 6
    180 -> 3
    270 -> 8
    else -> error("Unknown sensor orientation")
}

/**
 * Converts physical accelerometer orientation from Android's OrientationEventListener
 * (0..359 CW from upright portrait, or -1 when flat) into a display-equivalent rotation
 * in degrees CCW (0, 90, 180, 270 matching Surface.ROTATION_* * 90) with hysteresis.
 *
 * Ensures landscape photographs capture upright even when system Auto-Rotate is OFF or
 * the camera activity is locked to portrait.
 */
internal fun snapDeviceOrientationToDisplayDeg(
    sensorDegrees: Int,
    previousDisplayDeg: Int?,
    fallbackDisplayDeg: Int,
    hysteresisDeg: Int = 15
): Int {
    val fallback = ((fallbackDisplayDeg % 360) + 360) % 360
    if (sensorDegrees < 0) return previousDisplayDeg ?: fallback
    val norm = ((sensorDegrees % 360) + 360) % 360
    if (previousDisplayDeg != null) {
        val prevDeviceDeg = (360 - previousDisplayDeg) % 360
        val diff = abs(norm - prevDeviceDeg)
        val circ = min(diff, 360 - diff)
        if (circ < 45 + hysteresisDeg) return previousDisplayDeg
    }
    val snappedDevice = (((norm + 45) / 90) * 90) % 360
    return (360 - snappedDevice) % 360
}

internal data class Controls(
    val iso: Int? = null,
    val ns: Long? = null,
    val focus: Float? = null,
    val ev: Int = 0,
    val wb: Int = 1,
    val locked: Boolean = false,
    val point: Pair<Float, Float>? = null,
    val kelvin: Int? = null
)

internal data class Reading(
    val iso: Int?,
    val ns: Long?,
    val focus: Float?,
    val aperture: Float?,
    val mm: Float?,
    val wb: Int?,
    val ae: Int?,
    val af: Int?,
    val active: String?,
    val fps: Float,
    val compensation: Int?,
    val kelvin: Int?,
    val postRawBoost: Int? = null,
    val autoExposure: AutoExposureDecision? = null
) {
    val effectiveIso: Int?
        get() {
            val base = iso ?: return null
            if (base <= 0) return null
            val boost = (postRawBoost ?: 100).coerceAtLeast(100)
            return (base * (boost / 100.0)).roundToInt()
        }
}

internal fun equivalent(focal: Double, width: Double, height: Double): Double? {
    if (listOf(focal, width, height).any { !it.isFinite() || it <= 0 }) return null
    return focal * hypot(36.0, 24.0) / hypot(width, height)
}

internal fun shutterText(ns: Long?): String {
    if (ns == null || ns <= 0) return "—"
    return if (ns < 350000000L) "1/" + (1e9 / ns).roundToLong() else "%.2fs".format(ns / 1e9)
}

internal fun meter(strategy: Int, prior: Double, median: Double, bright: Double): Double {
    if (strategy == 0) return 0.0
    val floor = if (strategy == 1) .28 else .22
    val head = ((median - floor) / .22).coerceIn(0.0, 1.0)
    val want = when {
        strategy == 1 && median < .16 && bright < .08 -> maxOf(prior, minOf(.7, (.18 - median) * 4.5))
        bright > .035 && head > 0 -> minOf(
            prior,
            maxOf(
                if (strategy == 1) -1.0 else -1.5,
                -maxOf(.20, (bright - .015) * 6) * head,
                prior - ((bright - .015) * 3).coerceIn(.18, .55) * head
            )
        )
        prior < 0 && (median < floor * .85 || bright < .008) -> minOf(0.0, prior + .4)
        prior > 0 && median > .30 -> maxOf(0.0, prior - .35)
        else -> prior
    }
    val d = want - prior
    if (abs(d) < .12 && want != 0.0) return prior
    return round((prior + sign(d) * minOf(abs(d), maxOf(.10, abs(d) * .35))) * 10) / 10
}
