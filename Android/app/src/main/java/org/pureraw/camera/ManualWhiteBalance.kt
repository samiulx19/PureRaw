package org.pureraw.camera

import android.hardware.camera2.CameraCharacteristics as C
import android.hardware.camera2.params.ColorSpaceTransform
import android.hardware.camera2.params.RggbChannelVector
import android.util.Rational
import org.json.JSONArray
import org.json.JSONObject
import kotlin.math.*

/**
 * Per-physical-sensor color calibration extracted from Camera2 CameraCharacteristics
 * (mirroring DNG ColorMatrix1/2, CalibrationTransform1/2, ReferenceIlluminant1/2, AnalogBalance).
 *
 * All 3x3 matrices use column-vector row-major layout [r0c0, r0c1, r0c2, r1c0, r1c1, r1c2, r2c0, r2c1, r2c2],
 * matching color.h and Android ColorSpaceTransform(Rational[]).
 */
internal data class SensorColorCalibration(
    val routeKey: String,
    val refIlluminant1: Int,
    val refIlluminant2: Int?,
    val colorTransform1: DoubleArray,
    val colorTransform2: DoubleArray?,
    val calibrationTransform1: DoubleArray = IDENTITY.copyOf(),
    val calibrationTransform2: DoubleArray? = null,
    val analogBalance: DoubleArray = doubleArrayOf(1.0, 1.0, 1.0)
) {
    val isDual: Boolean
        get() = colorTransform2 != null && refIlluminant2 != null

    val isValid: Boolean
        get() {
            if (colorTransform1.size != 9 || calibrationTransform1.size != 9 || analogBalance.size != 3) return false
            if (analogBalance.any { !it.isFinite() || it <= 1e-6 }) return false
            if (colorTransform1.any { !it.isFinite() } || calibrationTransform1.any { !it.isFinite() }) return false
            val m1 = ManualWhiteBalance.matMul(
                ManualWhiteBalance.matMul(ManualWhiteBalance.diag(analogBalance), calibrationTransform1),
                colorTransform1
            )
            if (ManualWhiteBalance.matInv(m1) == null) return false
            if (colorTransform2 != null) {
                if (colorTransform2.size != 9 || colorTransform2.any { !it.isFinite() }) return false
                val cal2 = calibrationTransform2 ?: IDENTITY
                if (cal2.size != 9 || cal2.any { !it.isFinite() }) return false
                val m2 = ManualWhiteBalance.matMul(
                    ManualWhiteBalance.matMul(ManualWhiteBalance.diag(analogBalance), cal2),
                    colorTransform2
                )
                if (ManualWhiteBalance.matInv(m2) == null) return false
            }
            return true
        }

    override fun equals(other: Any?): Boolean {
        if (this === other) return true
        if (other !is SensorColorCalibration) return false
        return routeKey == other.routeKey &&
            refIlluminant1 == other.refIlluminant1 &&
            refIlluminant2 == other.refIlluminant2 &&
            colorTransform1.contentEquals(other.colorTransform1) &&
            (colorTransform2 == null && other.colorTransform2 == null ||
                (colorTransform2 != null && other.colorTransform2 != null && colorTransform2.contentEquals(other.colorTransform2))) &&
            calibrationTransform1.contentEquals(other.calibrationTransform1) &&
            (calibrationTransform2 == null && other.calibrationTransform2 == null ||
                (calibrationTransform2 != null && other.calibrationTransform2 != null && calibrationTransform2.contentEquals(other.calibrationTransform2))) &&
            analogBalance.contentEquals(other.analogBalance)
    }

    override fun hashCode(): Int {
        var r = routeKey.hashCode()
        r = 31 * r + refIlluminant1
        r = 31 * r + (refIlluminant2 ?: 0)
        r = 31 * r + colorTransform1.contentHashCode()
        return r
    }

    companion object {
        val IDENTITY = doubleArrayOf(
            1.0, 0.0, 0.0,
            0.0, 1.0, 0.0,
            0.0, 0.0, 1.0
        )

        fun extractMatrix(t: ColorSpaceTransform?): DoubleArray? {
            if (t == null) return null
            val out = DoubleArray(9)
            for (row in 0..2) {
                for (col in 0..2) {
                    val rat = t.getElement(col, row)
                    if (rat.denominator == 0) return null
                    val v = rat.toDouble()
                    if (!v.isFinite()) return null
                    out[row * 3 + col] = v
                }
            }
            return out
        }

        fun fromCharacteristics(routeKey: String, c: C): SensorColorCalibration? {
            val cm1 = extractMatrix(c[C.SENSOR_COLOR_TRANSFORM1]) ?: return null
            val ref1 = c[C.SENSOR_REFERENCE_ILLUMINANT1] ?: return null
            val cm2 = extractMatrix(c[C.SENSOR_COLOR_TRANSFORM2])
            val ref2 = c[C.SENSOR_REFERENCE_ILLUMINANT2]?.toInt()
            val cal1 = extractMatrix(c[C.SENSOR_CALIBRATION_TRANSFORM1]) ?: IDENTITY.copyOf()
            val cal2 = extractMatrix(c[C.SENSOR_CALIBRATION_TRANSFORM2]) ?: if (cm2 != null) IDENTITY.copyOf() else null
            val cal = SensorColorCalibration(
                routeKey = routeKey,
                refIlluminant1 = ref1,
                refIlluminant2 = if (cm2 != null) ref2 else null,
                colorTransform1 = cm1,
                colorTransform2 = if (ref2 != null) cm2 else null,
                calibrationTransform1 = cal1,
                calibrationTransform2 = if (cm2 != null && ref2 != null) cal2 else null
            )
            return if (cal.isValid) cal else null
        }
    }
}

/**
 * Calibrated sensor-space white balance solution for Camera2 TRANSFORM_MATRIX + DNG AsShotNeutral.
 */
internal data class ManualWbSolution(
    val routeKey: String,
    val requestedKelvin: Int?,
    val solvedCctK: Double,
    val refIlluminant1: Int,
    val refIlluminant2: Int?,
    val interpWeight: Double,
    val whiteXyz: DoubleArray,
    val colorMatrix: DoubleArray,
    val calibrationTransform: DoubleArray,
    val combinedMatrix: DoubleArray,
    val cameraNeutralGreenNorm: DoubleArray,
    val asShotNeutral: DoubleArray,
    val gainsRgb: DoubleArray,
    val gainRescaleFactor: Double,
    val ccm: DoubleArray,
    val neutralPatchRgb: DoubleArray,
    val fallbackUsed: Boolean = false,
    val fallbackReason: String? = null
) {
    /**
     * Camera2 COLOR_CORRECTION_GAINS uses canonical (R, G_even, G_odd, B) channel order
     * regardless of the physical sensor's Bayer CFA phase (RGGB vs GRBG vs BGGR vs GBRG).
     */
    fun toRggbChannelVector(): RggbChannelVector = RggbChannelVector(
        gainsRgb[0].toFloat(),
        gainsRgb[1].toFloat(),
        gainsRgb[1].toFloat(),
        gainsRgb[2].toFloat()
    )

    /**
     * Camera2 ColorSpaceTransform(Rational[]) accepts 9 elements in row-major order.
     */
    fun toColorSpaceTransform(): ColorSpaceTransform {
        val denom = 10000
        val rats = Array(9) { i ->
            val clamped = ccm[i].coerceIn(-16.0, 16.0)
            Rational((clamped * denom).roundToInt(), denom)
        }
        return ColorSpaceTransform(rats)
    }

    fun toJson(): JSONObject = JSONObject()
        .put("routeKey", routeKey)
        .put("requestedKelvin", requestedKelvin ?: JSONObject.NULL)
        .put("solvedCctK", solvedCctK.roundToInt())
        .put("refIlluminant1", refIlluminant1)
        .put("refIlluminant2", refIlluminant2 ?: JSONObject.NULL)
        .put("interpWeight", interpWeight)
        .put("whiteXyz", JSONArray(whiteXyz.toList()))
        .put("cameraNeutralGreenNorm", JSONArray(cameraNeutralGreenNorm.toList()))
        .put("asShotNeutral", JSONArray(asShotNeutral.toList()))
        .put("gainsRggb", JSONArray(listOf(gainsRgb[0], gainsRgb[1], gainsRgb[1], gainsRgb[2])))
        .put("gainRescaleFactor", gainRescaleFactor)
        .put("ccm", JSONArray(ccm.toList()))
        .put("neutralPatchRgb", JSONArray(neutralPatchRgb.toList()))
        .put("fallbackUsed", fallbackUsed)
        .put("fallbackReason", fallbackReason ?: JSONObject.NULL)
}

/**
 * Immutable white-balance state snapshotted at capture trigger time so dragging the Kelvin
 * slider or switching lenses while a burst is in flight / queued never alters that capture.
 */
internal data class CaptureWhiteBalanceSnapshot(
    val wbMode: Int,
    val presetName: String,
    val isManualKelvin: Boolean,
    val requestedKelvin: Int?,
    val routeKey: String,
    val activePhysicalId: String?,
    val solution: ManualWbSolution?,
    val bypassG7AutoIlluminant: Boolean,
    val fallbackUsed: Boolean = false,
    val fallbackReason: String? = null
) {
    fun toJson(): JSONObject = JSONObject()
        .put("wbMode", wbMode)
        .put("presetName", presetName)
        .put("isManualKelvin", isManualKelvin)
        .put("requestedKelvin", requestedKelvin ?: JSONObject.NULL)
        .put("routeKey", routeKey)
        .put("activePhysicalId", activePhysicalId ?: JSONObject.NULL)
        .put("bypassG7AutoIlluminant", bypassG7AutoIlluminant)
        .put("fallbackUsed", fallbackUsed)
        .put("fallbackReason", fallbackReason ?: JSONObject.NULL)
        .put("solution", solution?.toJson() ?: JSONObject.NULL)
}

/**
 * Per-route cache of the last coherent HAL AWB/preset state (gains + CCM + neutral).
 * Strictly keyed by physical routeKey — never reuses gains or CCM across different lenses.
 */
internal class ManualWbFallbackCache {
    data class Entry(
        val routeKey: String,
        val gainsRgb: DoubleArray,
        val ccm: DoubleArray,
        val neutral: DoubleArray,
        val estimatedCctK: Double
    )

    private val byRoute = LinkedHashMap<String, Entry>()

    @Synchronized
    fun recordCoherentHalState(
        routeKey: String,
        gains: RggbChannelVector?,
        ccm: ColorSpaceTransform?,
        neutral: Array<Rational>?
    ) {
        if (gains == null || ccm == null) return
        val gR = gains.red.toDouble()
        val gG = 0.5 * (gains.greenEven.toDouble() + gains.greenOdd.toDouble())
        val gB = gains.blue.toDouble()
        if (!gR.isFinite() || !gG.isFinite() || !gB.isFinite() || gR <= 0.1 || gG <= 0.1 || gB <= 0.1) return
        val mat = SensorColorCalibration.extractMatrix(ccm) ?: return
        if (ManualWhiteBalance.matInv(mat) == null) return
        val ncp = if (neutral != null && neutral.size >= 3) {
            val n0 = if (neutral[0].denominator != 0) neutral[0].toDouble() else Double.NaN
            val n1 = if (neutral[1].denominator != 0) neutral[1].toDouble() else Double.NaN
            val n2 = if (neutral[2].denominator != 0) neutral[2].toDouble() else Double.NaN
            if (n0.isFinite() && n1.isFinite() && n2.isFinite() && n0 > 1e-5 && n1 > 1e-5 && n2 > 1e-5) {
                doubleArrayOf(n0, n1, n2)
            } else {
                doubleArrayOf(1.0 / gR, 1.0 / gG, 1.0 / gB)
            }
        } else {
            doubleArrayOf(1.0 / gR, 1.0 / gG, 1.0 / gB)
        }
        val maxN = maxOf(ncp[0], ncp[1], ncp[2])
        val normNcp = doubleArrayOf(ncp[0] / maxN, ncp[1] / maxN, ncp[2] / maxN)
        byRoute[routeKey] = Entry(
            routeKey = routeKey,
            gainsRgb = doubleArrayOf(gR, gG, gB),
            ccm = mat,
            neutral = normNcp,
            estimatedCctK = 5500.0
        )
    }

    @Synchronized
    fun getForRoute(routeKey: String): Entry? = byRoute[routeKey]

    @Synchronized
    fun clearRoute(routeKey: String) {
        byRoute.remove(routeKey)
    }

    @Synchronized
    fun clearAll() {
        byRoute.clear()
    }
}

/**
 * Clean-room sensor-calibrated Manual White Balance solver matching color.h conventions:
 * - Kang et al. (2002) Planckian locus chromaticity x(T), y(T) -> XYZ(Y = 1), Duv = 0.
 * - Mired-linear (1e6 / T) interpolation of ColorTransform1/2 & CalibrationTransform1/2,
 *   clamped to [0, 1] without dangerous extrapolation.
 * - Column-vector neutral: M(T) = AnalogBalance * Cal(T) * CM(T), neutralRaw = M(T) * XYZ(T).
 * - Compatible Camera2 gains (R, G_even, G_odd, B) + linear sRGB D65 CCM via Bradford CAT
 *   matching color.h::wbMatrix to machine precision.
 * - Calibrated iterative McCamy CCT estimator matching color.h::solvedCctK to +-1 K.
 */
internal object ManualWhiteBalance {
    const val MIN_KELVIN = 2000
    const val MAX_KELVIN = 10000
    private const val MIN_GAIN = 1.0
    private const val MAX_GAIN = 16.0

    val D65 = doubleArrayOf(0.95047, 1.0, 1.08883)
    val XYZ_TO_SRGB = doubleArrayOf(
         3.2404542, -1.5371385, -0.4985314,
        -0.9692660,  1.8760108,  0.0415560,
         0.0556434, -0.2040259,  1.0572252
    )
    private val BRADFORD = doubleArrayOf(
         0.8951,  0.2664, -0.1614,
        -0.7502,  1.7135,  0.0367,
         0.0389, -0.0685,  1.0296
    )
    private val BRADFORD_INV = requireNotNull(matInv(BRADFORD))

    /** Exact DNG ReferenceIlluminant temperature table matching native color.h::temp(int). */
    fun illuminantTempK(code: Int): Double = when (code) {
        17, 3 -> 2856.0       // Standard A / Tungsten
        24 -> 3200.0          // ISO Studio Tungsten
        15 -> 3450.0          // White Fluorescent
        14 -> 4200.0          // Cool White Fluorescent
        18 -> 4874.0          // Standard B
        23 -> 5003.0          // D50
        13 -> 5100.0          // Day White Fluorescent
        1, 4, 9 -> 5500.0     // Daylight / Flash / Fine weather
        20 -> 5503.0          // D55
        2, 12 -> 6200.0       // Fluorescent / Daylight Fluorescent
        21, 10 -> 6504.0      // D65 / Cloudy
        19 -> 6774.0          // Standard C
        22, 11 -> 7504.0      // D75 / Shade
        else -> 5500.0
    }

    /**
     * Kang et al. (2002) Planckian locus chromaticity approximation (Duv = 0) -> CIE XYZ (Y = 1).
     * Valid across 1667K..25000K.
     */
    fun planckianXyz(kelvin: Double): DoubleArray {
        val t = kelvin.coerceIn(1800.0, 25000.0)
        val invT = 1.0 / t
        val invT2 = invT * invT
        val invT3 = invT2 * invT
        val x = if (t <= 4000.0) {
            -0.2661239e9 * invT3 - 0.2343589e6 * invT2 + 0.8776956e3 * invT + 0.179910
        } else {
            -3.0258469e9 * invT3 + 2.1070379e6 * invT2 + 0.2226347e3 * invT + 0.240390
        }
        val x2 = x * x
        val x3 = x2 * x
        val y = when {
            t <= 2222.0 -> -1.1063814 * x3 - 1.34811020 * x2 + 2.18555832 * x - 0.20219683
            t <= 4000.0 -> -0.9549476 * x3 - 1.37418593 * x2 + 2.09137015 * x - 0.16748867
            else -> 3.0817580 * x3 - 5.87338670 * x2 + 3.75112997 * x - 0.37001483
        }
        return doubleArrayOf(x / y, 1.0, (1.0 - x - y) / y)
    }

    /**
     * Mired-linear interpolation weight for ColorTransform1 (weight w) vs ColorTransform2 (1 - w).
     * Clamped strictly to [0, 1] so matrices are never blindly extrapolated.
     */
    fun miredWeight(kelvin: Double, ref1: Int, ref2: Int?): Double {
        if (ref2 == null) return 1.0
        val t1 = illuminantTempK(ref1)
        val t2 = illuminantTempK(ref2)
        if (abs(t1 - t2) < 1.0) return 0.5
        val invT = 1.0 / kelvin.coerceIn(1000.0, 30000.0)
        val inv1 = 1.0 / t1
        val inv2 = 1.0 / t2
        return ((invT - inv2) / (inv1 - inv2)).coerceIn(0.0, 1.0)
    }

    /**
     * Solves sensor-calibrated Camera2 gains, compatible linear-sRGB D65 CCM, and DNG AsShotNeutral
     * for an explicit manual Kelvin target using the active physical camera's calibration metadata.
     */
    fun solveKelvin(cal: SensorColorCalibration?, kelvin: Int): ManualWbSolution? {
        if (cal == null || !cal.isValid) return null
        val clampedK = kelvin.coerceIn(MIN_KELVIN, MAX_KELVIN)
        val whiteXyz = planckianXyz(clampedK.toDouble())
        val w = miredWeight(clampedK.toDouble(), cal.refIlluminant1, cal.refIlluminant2)

        val cm = lerpMat(cal.colorTransform1, cal.colorTransform2, w)
        val calMat = lerpMat(cal.calibrationTransform1, cal.calibrationTransform2, w)
        val combined = matMul(matMul(diag(cal.analogBalance), calMat), cm)
        val invCombined = matInv(combined) ?: return null

        val neutralRaw = matVec(combined, whiteXyz)
        if (neutralRaw.any { !it.isFinite() || it <= 1e-5 }) return null

        val ncpGreen = doubleArrayOf(
            neutralRaw[0] / neutralRaw[1],
            1.0,
            neutralRaw[2] / neutralRaw[1]
        )
        val maxN = maxOf(neutralRaw[0], neutralRaw[1], neutralRaw[2])
        val asShotNeutral = doubleArrayOf(
            neutralRaw[0] / maxN,
            neutralRaw[1] / maxN,
            neutralRaw[2] / maxN
        )

        val rawGains = doubleArrayOf(1.0 / ncpGreen[0], 1.0, 1.0 / ncpGreen[2])
        val minRawGain = minOf(rawGains[0], rawGains[1], rawGains[2])
        val rescale = if (minRawGain < MIN_GAIN) (MIN_GAIN / minRawGain) else 1.0
        val actualGains = doubleArrayOf(
            rawGains[0] * rescale,
            rawGains[1] * rescale,
            rawGains[2] * rescale
        )
        if (actualGains.any { !it.isFinite() || it < MIN_GAIN - 1e-6 || it > MAX_GAIN }) return null

        val ccm = buildCompatibleCcm(invCombined, whiteXyz, ncpGreen, actualGains) ?: return null

        // Self-verify: a sensor patch exposed to whiteXyz (neutralRaw) must map neutrally after WB + CCM.
        val wbNeutral = doubleArrayOf(
            actualGains[0] * neutralRaw[0],
            actualGains[1] * neutralRaw[1],
            actualGains[2] * neutralRaw[2]
        )
        val patchRgb = matVec(ccm, wbNeutral)
        if (patchRgb.any { !it.isFinite() } || patchRgb[1] <= 1e-5) return null
        val maxChromaErr = maxOf(
            abs(patchRgb[0] - patchRgb[1]),
            abs(patchRgb[2] - patchRgb[1])
        ) / patchRgb[1]
        if (maxChromaErr > 1e-3) return null

        return ManualWbSolution(
            routeKey = cal.routeKey,
            requestedKelvin = clampedK,
            solvedCctK = clampedK.toDouble(),
            refIlluminant1 = cal.refIlluminant1,
            refIlluminant2 = cal.refIlluminant2,
            interpWeight = w,
            whiteXyz = whiteXyz,
            colorMatrix = cm,
            calibrationTransform = calMat,
            combinedMatrix = combined,
            cameraNeutralGreenNorm = ncpGreen,
            asShotNeutral = asShotNeutral,
            gainsRgb = actualGains,
            gainRescaleFactor = rescale,
            ccm = ccm,
            neutralPatchRgb = patchRgb,
            fallbackUsed = false,
            fallbackReason = null
        )
    }

    /**
     * Exact-gain round-trip / same-route coherent fallback builder:
     * Preserves exact recorded HAL gains (and optional recorded HAL CCM) while computing the
     * matching camera-space AsShotNeutral and solved CCT without altering the effective white point.
     */
    fun solveFromExactGains(
        cal: SensorColorCalibration?,
        gainsRgb: DoubleArray,
        explicitCcm: DoubleArray? = null,
        routeKeyOverride: String? = null,
        fallbackUsed: Boolean = false,
        fallbackReason: String? = null
    ): ManualWbSolution? {
        if (gainsRgb.size < 3 || gainsRgb.any { !it.isFinite() || it <= 1e-4 || it > MAX_GAIN }) return null
        val gR = gainsRgb[0]
        val gG = gainsRgb[1]
        val gB = gainsRgb[2]
        val invG = doubleArrayOf(1.0 / gR, 1.0 / gG, 1.0 / gB)
        val ncpGreen = doubleArrayOf(gG / gR, 1.0, gG / gB)
        val maxInv = maxOf(invG[0], invG[1], invG[2])
        val asShotNeutral = doubleArrayOf(invG[0] / maxInv, invG[1] / maxInv, invG[2] / maxInv)
        val routeKey = routeKeyOverride ?: cal?.routeKey ?: "unknown"

        if (cal == null || !cal.isValid) {
            if (explicitCcm == null || explicitCcm.size != 9 || explicitCcm.any { !it.isFinite() } ||
                matInv(explicitCcm) == null
            ) {
                return null
            }
            val wbUnit = doubleArrayOf(1.0, 1.0, 1.0)
            val patch = matVec(explicitCcm, wbUnit)
            return ManualWbSolution(
                routeKey = routeKey,
                requestedKelvin = null,
                solvedCctK = 5500.0,
                refIlluminant1 = 0,
                refIlluminant2 = null,
                interpWeight = 1.0,
                whiteXyz = D65.copyOf(),
                colorMatrix = SensorColorCalibration.IDENTITY.copyOf(),
                calibrationTransform = SensorColorCalibration.IDENTITY.copyOf(),
                combinedMatrix = SensorColorCalibration.IDENTITY.copyOf(),
                cameraNeutralGreenNorm = ncpGreen,
                asShotNeutral = asShotNeutral,
                gainsRgb = doubleArrayOf(gR, gG, gB),
                gainRescaleFactor = gG,
                ccm = explicitCcm.copyOf(),
                neutralPatchRgb = patch,
                fallbackUsed = fallbackUsed,
                fallbackReason = fallbackReason
            )
        }

        val solved = solveNeutralIteratively(cal, ncpGreen) ?: return null
        val ccm = if (explicitCcm != null && explicitCcm.size == 9 &&
            explicitCcm.all { it.isFinite() } && matInv(explicitCcm) != null
        ) {
            explicitCcm.copyOf()
        } else {
            buildCompatibleCcm(solved.invCombined, solved.whiteXyz, ncpGreen, doubleArrayOf(gR, gG, gB))
                ?: return null
        }
        val wbNeutral = doubleArrayOf(gR * ncpGreen[0], gG * ncpGreen[1], gB * ncpGreen[2])
        val patch = matVec(ccm, wbNeutral)

        return ManualWbSolution(
            routeKey = routeKey,
            requestedKelvin = null,
            solvedCctK = solved.cctK,
            refIlluminant1 = cal.refIlluminant1,
            refIlluminant2 = cal.refIlluminant2,
            interpWeight = solved.weight,
            whiteXyz = solved.whiteXyz,
            colorMatrix = solved.cm,
            calibrationTransform = solved.calMat,
            combinedMatrix = solved.combined,
            cameraNeutralGreenNorm = ncpGreen,
            asShotNeutral = asShotNeutral,
            gainsRgb = doubleArrayOf(gR, gG, gB),
            gainRescaleFactor = gG,
            ccm = ccm,
            neutralPatchRgb = patch,
            fallbackUsed = fallbackUsed,
            fallbackReason = fallbackReason
        )
    }

    /**
     * Sensor-calibrated CCT estimator using exact color.h iterative McCamy + mired interpolation.
     * Matches native render.json `solvedCctK` to +-1 K, eliminating the +1200..+1500 K error of
     * the previous uncalibrated R/B power-law heuristic.
     */
    fun estimateCctKelvin(
        cal: SensorColorCalibration?,
        neutralColorPoint: Array<Rational>?,
        gains: RggbChannelVector?
    ): Int? {
        if (cal == null || !cal.isValid) return null
        val ncp: DoubleArray = run {
            if (neutralColorPoint != null && neutralColorPoint.size >= 3) {
                val n0 = if (neutralColorPoint[0].denominator != 0) neutralColorPoint[0].toDouble() else Double.NaN
                val n1 = if (neutralColorPoint[1].denominator != 0) neutralColorPoint[1].toDouble() else Double.NaN
                val n2 = if (neutralColorPoint[2].denominator != 0) neutralColorPoint[2].toDouble() else Double.NaN
                if (n0.isFinite() && n1.isFinite() && n2.isFinite() && n0 > 1e-5 && n1 > 1e-5 && n2 > 1e-5) {
                    return@run doubleArrayOf(n0 / n1, 1.0, n2 / n1)
                }
            }
            if (gains != null) {
                val gR = gains.red.toDouble()
                val gG = 0.5 * (gains.greenEven.toDouble() + gains.greenOdd.toDouble())
                val gB = gains.blue.toDouble()
                if (gR.isFinite() && gG.isFinite() && gB.isFinite() && gR > 1e-4 && gG > 1e-4 && gB > 1e-4) {
                    return@run doubleArrayOf(gG / gR, 1.0, gG / gB)
                }
            }
            return null
        }
        val solved = solveNeutralIteratively(cal, ncp) ?: return null
        if (!solved.cctK.isFinite() || solved.cctK <= 0.0) return null
        return solved.cctK.roundToInt().coerceIn(MIN_KELVIN, MAX_KELVIN)
    }

    /**
     * Builds the preview linear-sRGB D65 CCM compatible with `actualGains`:
     *   CCM = XYZ_to_sRGB * Bradford(whiteXyz -> D65) * (scaleY * inv(M)) * diag(1 / actualGains)
     * where `scaleY = 1 / (inv(M) * ncpGreen).y`.
     *
     * When `actualGains = [1/ncp.r, 1.0, 1/ncp.b]` (gainRescaleFactor == 1.0), this equals
     * `color.h::wbMatrix` identically with row sums == [1.0, 1.0, 1.0]. When gains are uniformly
     * rescaled by `k > 1` so all gains >= 1.0, `diag(1/actualGains)` incorporates `1/k` so
     * `CCM * diag(actualGains) * raw` remains strictly exposure-invariant and neutral-preserving.
     */
    private fun buildCompatibleCcm(
        invCombined: DoubleArray,
        whiteXyz: DoubleArray,
        ncpGreen: DoubleArray,
        actualGains: DoubleArray
    ): DoubleArray? {
        val whiteRef = matVec(invCombined, ncpGreen)
        if (!whiteRef[1].isFinite() || whiteRef[1] <= 1e-6) return null
        val scaleY = 1.0 / whiteRef[1]
        val cat = bradfordCat(whiteXyz, D65) ?: return null
        val invG = doubleArrayOf(1.0 / actualGains[0], 1.0 / actualGains[1], 1.0 / actualGains[2])
        val scaledInvM = DoubleArray(9) { invCombined[it] * scaleY }
        val xyzToD65Rgb = matMul(XYZ_TO_SRGB, cat)
        val camToD65Rgb = matMul(xyzToD65Rgb, scaledInvM)
        val ccm = matMul(camToD65Rgb, diag(invG))
        if (ccm.any { !it.isFinite() }) return null
        if (matInv(ccm) == null) return null
        return ccm
    }

    private data class IterativeNeutralResult(
        val weight: Double,
        val cctK: Double,
        val whiteXyz: DoubleArray,
        val cm: DoubleArray,
        val calMat: DoubleArray,
        val combined: DoubleArray,
        val invCombined: DoubleArray
    )

    private fun solveNeutralIteratively(
        cal: SensorColorCalibration,
        neutral: DoubleArray
    ): IterativeNeutralResult? {
        var w = 1.0
        var lastCct = 5500.0
        var cm = cal.colorTransform1
        var calMat = cal.calibrationTransform1
        var combined = matMul(matMul(diag(cal.analogBalance), calMat), cm)
        var invCombined = matInv(combined) ?: return null
        var white = doubleArrayOf(D65[0], D65[1], D65[2])

        for (k in 0..12) {
            cm = lerpMat(cal.colorTransform1, cal.colorTransform2, w)
            calMat = lerpMat(cal.calibrationTransform1, cal.calibrationTransform2, w)
            combined = matMul(matMul(diag(cal.analogBalance), calMat), cm)
            invCombined = matInv(combined) ?: return null
            val rawW = matVec(invCombined, neutral)
            if (!rawW[1].isFinite() || rawW[1] <= 1e-6) return null
            white = doubleArrayOf(rawW[0] / rawW[1], 1.0, rawW[2] / rawW[1])
            val sum = white[0] + 1.0 + white[2]
            if (!sum.isFinite() || sum <= 1e-6) return null
            val x = white[0] / sum
            val y = 1.0 / sum
            val denom = 0.1858 - y
            if (abs(denom) > 1e-6) {
                val n = (x - 0.3320) / denom
                val t = ((449.0 * n + 3525.0) * n + 6823.3) * n + 5520.33
                if (t.isFinite() && t > 500.0) lastCct = t
            }
            if (!cal.isDual || k == 12) break
            val t1 = illuminantTempK(cal.refIlluminant1)
            val t2 = illuminantTempK(cal.refIlluminant2!!)
            if (abs(t1 - t2) < 1.0) {
                w = 0.5
                break
            }
            w = ((1.0 / lastCct - 1.0 / t2) / (1.0 / t1 - 1.0 / t2)).coerceIn(0.0, 1.0)
        }
        return IterativeNeutralResult(w, lastCct, white, cm, calMat, combined, invCombined)
    }

    internal fun bradfordCat(srcXyz: DoubleArray, dstXyz: DoubleArray = D65): DoubleArray? {
        val srcCone = matVec(BRADFORD, srcXyz)
        val dstCone = matVec(BRADFORD, dstXyz)
        val scale = DoubleArray(3)
        for (i in 0..2) {
            if (!srcCone[i].isFinite() || !dstCone[i].isFinite() || srcCone[i] <= 1e-9 || dstCone[i] <= 1e-9) {
                return null
            }
            scale[i] = dstCone[i] / srcCone[i]
        }
        return matMul(matMul(BRADFORD_INV, diag(scale)), BRADFORD)
    }

    internal fun lerpMat(a: DoubleArray, b: DoubleArray?, w: Double): DoubleArray {
        if (b == null) return a.copyOf()
        val u = w.coerceIn(0.0, 1.0)
        val v = 1.0 - u
        return DoubleArray(9) { i -> a[i] * u + b[i] * v }
    }

    internal fun diag(v: DoubleArray): DoubleArray = doubleArrayOf(
        v[0], 0.0, 0.0,
        0.0, v[1], 0.0,
        0.0, 0.0, v[2]
    )

    internal fun matMul(a: DoubleArray, b: DoubleArray): DoubleArray {
        val r = DoubleArray(9)
        for (row in 0..2) {
            for (col in 0..2) {
                r[row * 3 + col] =
                    a[row * 3] * b[col] +
                    a[row * 3 + 1] * b[3 + col] +
                    a[row * 3 + 2] * b[6 + col]
            }
        }
        return r
    }

    internal fun matVec(m: DoubleArray, v: DoubleArray): DoubleArray = doubleArrayOf(
        m[0] * v[0] + m[1] * v[1] + m[2] * v[2],
        m[3] * v[0] + m[4] * v[1] + m[5] * v[2],
        m[6] * v[0] + m[7] * v[1] + m[8] * v[2]
    )

    internal fun matInv(a: DoubleArray): DoubleArray? {
        if (a.size != 9) return null
        val m = DoubleArray(9)
        for (i in 0..8) {
            val x = (i / 3 + 1) % 3
            val y = (i % 3 + 1) % 3
            val u = (x + 1) % 3
            val v = (y + 1) % 3
            m[i] = a[y * 3 + x] * a[v * 3 + u] - a[y * 3 + u] * a[v * 3 + x]
        }
        val det = a[0] * m[0] + a[1] * m[3] + a[2] * m[6]
        if (!det.isFinite() || abs(det) <= 1e-10) return null
        for (i in 0..8) m[i] /= det
        return m
    }
}
