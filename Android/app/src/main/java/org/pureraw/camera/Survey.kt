package org.pureraw.camera

import android.graphics.ImageFormat
import android.graphics.SurfaceTexture
import android.hardware.camera2.CameraCharacteristics as C
import android.hardware.camera2.CameraManager
import android.hardware.camera2.CaptureRequest as Q
import android.hardware.camera2.CaptureResult as R
import android.hardware.camera2.TotalCaptureResult
import android.hardware.camera2.params.*
import android.os.Build
import android.util.Log
import android.util.Range
import android.util.Size
import org.json.JSONArray
import org.json.JSONObject
import java.util.Locale
import kotlin.math.abs
import kotlin.math.max
import kotlin.math.roundToInt

internal fun pack(v: Any?): Any = when (v) {
    null -> JSONObject.NULL
    is IntArray -> JSONArray(v.toList())
    is FloatArray -> JSONArray(v.map { pack(it) })
    is DoubleArray -> JSONArray(v.map { pack(it) })
    is LongArray -> JSONArray(v.toList())
    is Array<*> -> JSONArray(v.map { pack(it) })
    is android.util.Pair<*, *> -> JSONArray(listOf(pack(v.first), pack(v.second)))
    is Float -> if (v.isFinite()) v else "invalid"
    is Double -> if (v.isFinite()) v else "invalid"
    is Number -> if (v is android.util.Rational) v.toString() else v
    is ColorSpaceTransform -> JSONArray(List(9) { v.getElement(it % 3, it / 3).toString() })
    is BlackLevelPattern -> JSONArray(List(4) { v.getOffsetForIndex(it % 2, it / 2) })
    is RggbChannelVector -> JSONArray(List(4) { pack(v.getComponent(it)) })
    is LensShadingMap -> JSONObject().put("rows", v.rowCount).put("columns", v.columnCount)
        .put("order", "row, column, R Geven Godd B")
        .put("gains", pack(FloatArray(v.gainFactorCount).also { v.copyGainFactors(it, 0) }))
    else -> v.toString()
}

internal enum class RoutingStrategy(val wireName: String, val displayLabel: String) {
    /** Strategy A: Independently openable via CameraManager.openCamera(openId). */
    DIRECT_PHYSICAL("direct_physical", "Direct"),
    /** Strategy B: Logical parent openId + OutputConfiguration.setPhysicalCameraId(physical). */
    LOGICAL_PHYSICAL("logical_physical", "Logical-Physical"),
    /** Strategy C: Logical parent openId + CaptureRequest.CONTROL_ZOOM_RATIO targeting an optical lens. */
    LOGICAL_ZOOM("logical_zoom", "Logical-Zoom")
}

internal enum class SessionStreamMode(val wireName: String, val includesRaw: Boolean, val usesZoomRatio: Boolean) {
    DIRECT_PREVIEW_RAW("direct_preview_raw", includesRaw = true, usesZoomRatio = false),
    PHYSICAL_BOTH_PREVIEW_RAW("physical_both_preview_raw", includesRaw = true, usesZoomRatio = false),
    HYBRID_LOGICAL_PREVIEW_PHYSICAL_RAW("hybrid_logical_preview_physical_raw", includesRaw = true, usesZoomRatio = true),
    LOGICAL_ZOOM_PREVIEW_RAW("logical_zoom_preview_raw", includesRaw = true, usesZoomRatio = true),
    PHYSICAL_PREVIEW_ONLY("physical_preview_only", includesRaw = false, usesZoomRatio = false),
    LOGICAL_ZOOM_PREVIEW_ONLY("logical_zoom_preview_only", includesRaw = false, usesZoomRatio = true),
    DIRECT_PREVIEW_ONLY("direct_preview_only", includesRaw = false, usesZoomRatio = false);

    val pinsPreviewToPhysical: Boolean
        get() = this == PHYSICAL_BOTH_PREVIEW_RAW || this == PHYSICAL_PREVIEW_ONLY
    val pinsRawToPhysical: Boolean
        get() = this == PHYSICAL_BOTH_PREVIEW_RAW || this == HYBRID_LOGICAL_PREVIEW_PHYSICAL_RAW
    val requiresRuntimeOpticalVerification: Boolean
        get() = this == LOGICAL_ZOOM_PREVIEW_RAW
}

internal data class SessionPlanStep(
    val mode: SessionStreamMode,
    val rawSize: Size?,
    val maxImages: Int = 8
)

internal data class SessionConfigAttempt(
    val timestampUtc: String,
    val routeKey: String,
    val strategy: String,
    val streamMode: String,
    val rawSize: String?,
    val previewSize: String,
    val maxImages: Int,
    val zslRequested: Boolean,
    val succeeded: Boolean,
    val error: String? = null
) {
    fun toJson(): JSONObject = JSONObject()
        .put("timestampUtc", timestampUtc)
        .put("routeKey", routeKey)
        .put("strategy", strategy)
        .put("streamMode", streamMode)
        .put("rawSize", rawSize ?: JSONObject.NULL)
        .put("previewSize", previewSize)
        .put("maxImages", maxImages)
        .put("zslRequested", zslRequested)
        .put("succeeded", succeeded)
        .put("error", error ?: JSONObject.NULL)
}

internal data class RejectedLensRecord(
    val cameraId: String,
    val parentLogicalId: String?,
    val facing: Int?,
    val equivMm: Double?,
    val strategy: String?,
    val reason: String
) {
    fun toJson(): JSONObject = JSONObject()
        .put("cameraId", cameraId)
        .put("parentLogicalId", parentLogicalId ?: JSONObject.NULL)
        .put("facing", facing ?: JSONObject.NULL)
        .put("equivMm", pack(equivMm))
        .put("strategy", strategy ?: JSONObject.NULL)
        .put("reason", reason)
}

internal data class CameraStreamSnapshot(
    val outputFormats: IntArray = intArrayOf(),
    val rawSizes: List<Size> = emptyList(),
    val highResRawSizes: List<Size> = emptyList(),
    val previewSizes: List<Size> = emptyList(),
    val yuvSizes: List<Size> = emptyList()
)

internal interface CameraInspectionSource {
    fun cameraIdList(): List<String>
    fun getCharacteristics(cameraId: String): C
    fun physicalCameraIds(cameraId: String, c: C): Set<String> = c.physicalCameraIds
    fun requestKeyNames(cameraId: String, c: C): Set<String> =
        runCatching { c.availableCaptureRequestKeys.map { it.name }.toSet() }.getOrDefault(emptySet())
    fun resultKeyNames(cameraId: String, c: C): Set<String> =
        runCatching { c.availableCaptureResultKeys.map { it.name }.toSet() }.getOrDefault(emptySet())
    fun physicalRequestKeyNames(cameraId: String, c: C): Set<String> =
        runCatching { c.availablePhysicalCameraRequestKeys.orEmpty().map { it.name }.toSet() }.getOrDefault(emptySet())
    fun streamSnapshot(cameraId: String, c: C): CameraStreamSnapshot? {
        val map = c[C.SCALER_STREAM_CONFIGURATION_MAP] ?: return null
        return CameraStreamSnapshot(
            outputFormats = runCatching { map.outputFormats }.getOrDefault(intArrayOf()),
            rawSizes = runCatching { map.getOutputSizes(ImageFormat.RAW_SENSOR).orEmpty().toList() }.getOrDefault(emptyList()),
            highResRawSizes = runCatching { map.getHighResolutionOutputSizes(ImageFormat.RAW_SENSOR).orEmpty().toList() }.getOrDefault(emptyList()),
            previewSizes = runCatching { map.getOutputSizes(SurfaceTexture::class.java).orEmpty().toList() }.getOrDefault(emptyList()),
            yuvSizes = runCatching { map.getOutputSizes(ImageFormat.YUV_420_888).orEmpty().toList() }.getOrDefault(emptyList())
        )
    }
    fun formatSizes(c: C, format: Int): Pair<List<Size>, List<Size>> {
        val map = c[C.SCALER_STREAM_CONFIGURATION_MAP] ?: return emptyList<Size>() to emptyList()
        val reg = runCatching { map.getOutputSizes(format).orEmpty().toList() }.getOrDefault(emptyList())
        val hi = runCatching { map.getHighResolutionOutputSizes(format).orEmpty().toList() }.getOrDefault(emptyList())
        return reg to hi
    }
}

internal class CameraManagerSource(private val manager: CameraManager) : CameraInspectionSource {
    override fun cameraIdList(): List<String> = manager.cameraIdList.toList()
    override fun getCharacteristics(cameraId: String): C = manager.getCameraCharacteristics(cameraId)
}

internal fun hardwareLevelName(level: Int?): String = when (level) {
    C.INFO_SUPPORTED_HARDWARE_LEVEL_LEGACY -> "LEGACY"
    C.INFO_SUPPORTED_HARDWARE_LEVEL_LIMITED -> "LIMITED"
    C.INFO_SUPPORTED_HARDWARE_LEVEL_FULL -> "FULL"
    C.INFO_SUPPORTED_HARDWARE_LEVEL_3 -> "LEVEL_3"
    C.INFO_SUPPORTED_HARDWARE_LEVEL_EXTERNAL -> "EXTERNAL"
    else -> level?.toString() ?: "UNKNOWN"
}

internal fun cfaPatternName(cfa: Int?): String = when (cfa) {
    C.SENSOR_INFO_COLOR_FILTER_ARRANGEMENT_RGGB -> "RGGB"
    C.SENSOR_INFO_COLOR_FILTER_ARRANGEMENT_GRBG -> "GRBG"
    C.SENSOR_INFO_COLOR_FILTER_ARRANGEMENT_GBRG -> "GBRG"
    C.SENSOR_INFO_COLOR_FILTER_ARRANGEMENT_BGGR -> "BGGR"
    C.SENSOR_INFO_COLOR_FILTER_ARRANGEMENT_RGB -> "RGB"
    else -> cfa?.toString() ?: "UNKNOWN"
}

internal fun computeEquivalentFocalMm(c: C, focalMm: Float?): Double? {
    val f = focalMm?.toDouble()?.takeIf { it.isFinite() && it > 0.0 } ?: return null
    val size = c[C.SENSOR_INFO_PHYSICAL_SIZE] ?: return null
    if (!size.width.isFinite() || !size.height.isFinite() || size.width <= 0f || size.height <= 0f) return null
    val pixels = c[C.SENSOR_INFO_PIXEL_ARRAY_SIZE]
    val area = c[C.SENSOR_INFO_ACTIVE_ARRAY_SIZE]
    val effW: Double
    val effH: Double
    if (pixels != null && area != null &&
        pixels.width > 0 && pixels.height > 0 &&
        area.width() > 0 && area.height() > 0
    ) {
        effW = size.width.toDouble() * area.width().toDouble() / pixels.width.toDouble()
        effH = size.height.toDouble() * area.height().toDouble() / pixels.height.toDouble()
    } else {
        effW = size.width.toDouble()
        effH = size.height.toDouble()
    }
    return equivalent(f, effW, effH)
}

internal fun pickPrimaryFocalLength(c: C, zoomRatioRange: Range<Float>? = null): Float? {
    val arr = c[C.LENS_INFO_AVAILABLE_FOCAL_LENGTHS]?.filter { it.isFinite() && it > 0f }.orEmpty()
    if (arr.isEmpty()) return null
    if (arr.size == 1) return arr[0]
    // Multi-focal logical camera: compute 35mm-equivalent focal length against this camera's physical
    // sensor size and select the entry closest to a standard 1.0x wide lens (~24-26mm equivalent).
    val withEquiv = arr.mapNotNull { f -> computeEquivalentFocalMm(c, f)?.let { eq -> f to eq } }
    if (withEquiv.isNotEmpty()) {
        return withEquiv.minByOrNull { abs(it.second - 25.0) }?.first ?: arr[0]
    }
    val minZoom = zoomRatioRange?.lower
    if (minZoom != null && minZoom.isFinite() && minZoom in 0.25f..0.92f) {
        val targetMin = arr.minOrNull()!! / minZoom
        return arr.minByOrNull { abs(it - targetMin) } ?: arr[0]
    }
    return arr[0]
}

internal fun hasUsableBayerCalibration(c: C): Pair<Boolean, String?> {
    val cfa = c[C.SENSOR_INFO_COLOR_FILTER_ARRANGEMENT]
    if (cfa == null || cfa !in 0..3) {
        return false to "non_bayer_or_missing_cfa(${cfaPatternName(cfa)})"
    }
    if (c[C.SENSOR_BLACK_LEVEL_PATTERN] == null) {
        return false to "missing_black_level_pattern"
    }
    if ((c[C.SENSOR_INFO_WHITE_LEVEL] ?: 0) <= 0) {
        return false to "missing_white_level"
    }
    if (c[C.SENSOR_COLOR_TRANSFORM1] == null || c[C.SENSOR_REFERENCE_ILLUMINANT1] == null) {
        return false to "missing_color_transform"
    }
    return true to null
}

internal const val PREFERRED_RAW_MAX_PIXELS = 16_500_000L
internal const val NATIVE_ENGINE_MAX_PIXELS = 25_000_000L

internal fun selectRawSize(
    rawCap: Boolean,
    rawSizes: List<Size>,
    highResRawSizes: List<Size> = emptyList(),
    allowWithoutRawCapFlag: Boolean = false
): Pair<Size?, String?> {
    if (!rawCap && !allowWithoutRawCapFlag) {
        return null to if (rawSizes.isNotEmpty()) "missing_raw_capability_flag" else "raw_unsupported"
    }
    val regularValid = rawSizes.filter { it.width >= 64 && it.height >= 64 }
    if (regularValid.isEmpty()) {
        return null to if (highResRawSizes.isNotEmpty()) "raw_high_resolution_only_unsupported" else "no_raw_sensor_sizes"
    }
    // Prefer largest binned/native RAW size within 16.5 MP (preserves OPPO Find X8 Pro 4096x3072 identically).
    val preferred = regularValid
        .filter { it.width.toLong() * it.height.toLong() <= PREFERRED_RAW_MAX_PIXELS }
        .maxByOrNull { it.width.toLong() * it.height.toLong() }
    if (preferred != null) return preferred to null

    // Fallback: if sensor ONLY offers >16.5 MP RAW (e.g. 20-24 MP), pick smallest within native 25 MP cap.
    val withinEngineCap = regularValid
        .filter { it.width.toLong() * it.height.toLong() <= NATIVE_ENGINE_MAX_PIXELS }
        .minByOrNull { it.width.toLong() * it.height.toLong() }
    if (withinEngineCap != null) return withinEngineCap to "raw_above_16_5mp_using_25mp_cap"

    return null to "raw_exceeds_25mp_native_budget"
}

internal fun selectPreviewSize(previewSizes: List<Size>, rawSize: Size?): Size? {
    val valid = previewSizes.filter { it.width > 0 && it.height > 0 }
    if (valid.isEmpty()) return null
    val aspect = rawSize?.let { it.width.toDouble() / it.height.toDouble() } ?: (4.0 / 3.0)
    return valid.filter { it.width <= 1920 && it.height <= 1080 }
        .minByOrNull {
            abs(it.width.toDouble() / it.height.toDouble() - aspect) * 10000.0 +
                abs(it.width - 1440)
        } ?: valid.minByOrNull { it.width.toLong() * it.height.toLong() }
}

internal data class Route(
    val openId: String,
    val physical: String?,
    val c: C,
    val parent: C,
    val raw: Size?,
    val preview: Size,
    val strategy: RoutingStrategy = if (physical != null) RoutingStrategy.LOGICAL_PHYSICAL else RoutingStrategy.DIRECT_PHYSICAL,
    val targetPhysicalId: String? = physical,
    val zoomRatio: Float? = null,
    val logicalRaw: Size? = null,
    val openIndependently: Boolean = (physical == null && strategy == RoutingStrategy.DIRECT_PHYSICAL),
    val rawSupportReason: String? = null,
    val focalOverrideMm: Float? = null,
    val requestKeyNames: Set<String>? = null,
    val physicalRequestKeyNames: Set<String>? = null,
    val parentRequestKeyNames: Set<String>? = null
) {
    val key: String
        get() = when (strategy) {
            RoutingStrategy.DIRECT_PHYSICAL -> "$openId/"
            RoutingStrategy.LOGICAL_PHYSICAL -> "$openId/${physical.orEmpty()}"
            RoutingStrategy.LOGICAL_ZOOM -> {
                val suffix = targetPhysicalId ?: String.format(Locale.US, "%.2fx", zoomRatio ?: 1f)
                "$openId/z:$suffix"
            }
        }

    val effectiveRaw: Size?
        get() = if (strategy == RoutingStrategy.LOGICAL_ZOOM) (logicalRaw ?: raw) else raw

    val focal: Float?
        get() {
            focalOverrideMm?.takeIf { it.isFinite() && it > 0f }?.let { return it }
            val zoomRange = if (Build.VERSION.SDK_INT >= 30) runCatching { parent[C.CONTROL_ZOOM_RATIO_RANGE] }.getOrNull() else null
            return pickPrimaryFocalLength(c, if (isLogical && physical == null) zoomRange else null)
        }

    val isLogical: Boolean
        get() = C.REQUEST_AVAILABLE_CAPABILITIES_LOGICAL_MULTI_CAMERA in
            (c[C.REQUEST_AVAILABLE_CAPABILITIES] ?: intArrayOf())

    val sensorOrientation: Int
        get() = c[C.SENSOR_ORIENTATION] ?: parent[C.SENSOR_ORIENTATION] ?: 90

    val aperture: Float?
        get() = c[C.LENS_INFO_AVAILABLE_APERTURES]?.firstOrNull { it.isFinite() && it > 0f }
            ?: parent[C.LENS_INFO_AVAILABLE_APERTURES]?.firstOrNull { it.isFinite() && it > 0f }

    fun equiv(mm: Float? = focal): Double? {
        if (strategy == RoutingStrategy.LOGICAL_ZOOM && targetPhysicalId == null && zoomRatio != null && zoomRatio > 0f) {
            val baseEq = computeEquivalentFocalMm(parent, pickPrimaryFocalLength(parent, zoomRatioRange))
            if (baseEq != null) return baseEq * zoomRatio.toDouble()
        }
        return computeEquivalentFocalMm(c, mm)
    }

    fun name(mm: Float? = focal): String = equiv(mm)?.let { "${it.roundToInt()}mm" }
        ?: zoomRatio?.let { String.format(Locale.US, "%.1fx", it) }
        ?: mm?.let { String.format(Locale.US, "%.1fmm", it) }
        ?: "Auto"

    val lensTitle: String
        get() {
            val eq = equiv() ?: return name()
            return when {
                eq < 20.0 -> "Ultra Wide"
                eq < 36.0 -> "Wide"
                else -> "Telephoto"
            }
        }

    val zoomRatioRange: Range<Float>?
        get() = if (Build.VERSION.SDK_INT >= 30) runCatching { parent[C.CONTROL_ZOOM_RATIO_RANGE] }.getOrNull() else null

    val evStep: Double
        get() = parent[C.CONTROL_AE_COMPENSATION_STEP]?.toDouble()?.takeIf { it.isFinite() && it > 0 } ?: 0.0

    val evRange: Range<Int>?
        get() = parent[C.CONTROL_AE_COMPENSATION_RANGE]?.takeIf { evStep > 0 && it.upper > it.lower }

    val evAdjustmentRange: AdjustmentRange?
        get() = evRange?.let { r ->
            val lo = r.lower * evStep
            val hi = r.upper * evStep
            if (lo < hi) AdjustmentRange(lo, hi) else null
        }

    val isoRange: Range<Int>? get() = c[C.SENSOR_INFO_SENSITIVITY_RANGE] ?: parent[C.SENSOR_INFO_SENSITIVITY_RANGE]
    val exposureRangeNs: Range<Long>? get() = c[C.SENSOR_INFO_EXPOSURE_TIME_RANGE] ?: parent[C.SENSOR_INFO_EXPOSURE_TIME_RANGE]
    val postRawBoostRange: Range<Int>? get() = c[C.CONTROL_POST_RAW_SENSITIVITY_BOOST_RANGE] ?: parent[C.CONTROL_POST_RAW_SENSITIVITY_BOOST_RANGE]

    private fun parentRequestKeys(): Set<String> =
        parentRequestKeyNames
            ?: if (strategy == RoutingStrategy.DIRECT_PHYSICAL && requestKeyNames != null) requestKeyNames
            else runCatching { parent.availableCaptureRequestKeys.map { it.name }.toSet() }.getOrDefault(emptySet())

    private fun ownRequestKeys(): Set<String> =
        requestKeyNames ?: runCatching { c.availableCaptureRequestKeys.map { it.name }.toSet() }.getOrDefault(emptySet())

    private fun parentPhysicalRequestKeys(): Set<String> =
        physicalRequestKeyNames ?: runCatching { parent.availablePhysicalCameraRequestKeys.orEmpty().map { it.name }.toSet() }.getOrDefault(emptySet())

    val supportsPostRawBoostControl: Boolean
        get() = strategy != RoutingStrategy.LOGICAL_PHYSICAL &&
            postRawBoostRange != null &&
            Q.CONTROL_POST_RAW_SENSITIVITY_BOOST.name in parentRequestKeys()

    val syncMaxLatency: Int get() = c[C.SYNC_MAX_LATENCY] ?: parent[C.SYNC_MAX_LATENCY] ?: C.SYNC_MAX_LATENCY_UNKNOWN
    val minFocusDistance: Float get() = c[C.LENS_INFO_MINIMUM_FOCUS_DISTANCE] ?: 0f

    val isoAdjustmentRange: AdjustmentRange?
        get() = isoRange?.takeIf { it.lower > 0 && it.upper > it.lower }?.let {
            AdjustmentRange(it.lower.toDouble(), it.upper.toDouble())
        }

    val shutterAdjustmentRange: AdjustmentRange?
        get() = exposureRangeNs?.takeIf { it.lower > 0L && it.upper > it.lower }?.let {
            AdjustmentRange(it.lower / 1e9, it.upper / 1e9)
        }

    private fun hasRequestKey(name: String): Boolean = when (strategy) {
        RoutingStrategy.DIRECT_PHYSICAL -> name in ownRequestKeys()
        RoutingStrategy.LOGICAL_PHYSICAL -> name in parentPhysicalRequestKeys()
        RoutingStrategy.LOGICAL_ZOOM -> name in parentRequestKeys()
    }

    val colorCalibration: SensorColorCalibration? by lazy {
        SensorColorCalibration.fromCharacteristics(key, c)
    }

    val supportsCctApi36: Boolean
        get() = Build.VERSION.SDK_INT >= 36 && strategy == RoutingStrategy.DIRECT_PHYSICAL &&
            c[C.CONTROL_AWB_AVAILABLE_MODES]?.contains(C.CONTROL_AWB_MODE_OFF) == true &&
            c[C.COLOR_CORRECTION_AVAILABLE_MODES]?.contains(C.COLOR_CORRECTION_MODE_CCT) == true &&
            Q.COLOR_CORRECTION_COLOR_TEMPERATURE.name in ownRequestKeys() &&
            c[C.COLOR_CORRECTION_COLOR_TEMPERATURE_RANGE] != null

    val supportsKelvinViaGains: Boolean
        get() {
            val ctrlChars = if (strategy == RoutingStrategy.DIRECT_PHYSICAL) c else parent
            if (ctrlChars[C.CONTROL_AWB_AVAILABLE_MODES]?.contains(C.CONTROL_AWB_MODE_OFF) != true) return false
            if (Build.VERSION.SDK_INT >= 36) {
                val modes = ctrlChars[C.COLOR_CORRECTION_AVAILABLE_MODES]
                if (modes != null && C.COLOR_CORRECTION_MODE_TRANSFORM_MATRIX !in modes) return false
            }
            val keys = if (strategy == RoutingStrategy.DIRECT_PHYSICAL) ownRequestKeys() else parentRequestKeys()
            val hasReqKeys = Q.COLOR_CORRECTION_MODE.name in keys &&
                Q.COLOR_CORRECTION_GAINS.name in keys &&
                Q.COLOR_CORRECTION_TRANSFORM.name in keys
            // Require the target physical sensor's OWN valid color calibration (never main sensor's!).
            return hasReqKeys && colorCalibration != null
        }

    val kelvinRange: Range<Int>?
        get() = if (supportsKelvinViaGains) {
            Range(ManualWhiteBalance.MIN_KELVIN, ManualWhiteBalance.MAX_KELVIN)
        } else null

    val kelvinAdjustmentRange: AdjustmentRange?
        get() = kelvinRange?.takeIf { it.upper > it.lower }?.let {
            AdjustmentRange(it.lower.toDouble(), it.upper.toDouble())
        }

    val whiteModes: List<Int>
        get() = parent[C.CONTROL_AWB_AVAILABLE_MODES].orEmptyModes()
            .filter { it in 1..8 && (physical == null || c[C.CONTROL_AWB_AVAILABLE_MODES]?.contains(it) != false) }

    private fun IntArray?.orEmptyModes() = this ?: intArrayOf()

    val supportsTapFocus: Boolean
        get() = ((parent[C.CONTROL_MAX_REGIONS_AF] ?: 0) > 0 || (parent[C.CONTROL_MAX_REGIONS_AE] ?: 0) > 0)

    val supportsAeLock: Boolean
        get() = parent[C.CONTROL_AE_LOCK_AVAILABLE] == true

    val supportsAutoFocus: Boolean
        get() = parent[C.CONTROL_AF_AVAILABLE_MODES]?.any {
            it == Q.CONTROL_AF_MODE_AUTO || it == Q.CONTROL_AF_MODE_CONTINUOUS_PICTURE
        } == true

    val supportsFaceDetection: Boolean
        get() {
            if (strategy == RoutingStrategy.LOGICAL_PHYSICAL) return false
            val ctrlChars = if (strategy == RoutingStrategy.DIRECT_PHYSICAL) c else parent
            val maxFaces = ctrlChars[C.STATISTICS_INFO_MAX_FACE_COUNT] ?: 0
            if (maxFaces <= 0) return false
            val modes = ctrlChars[C.STATISTICS_INFO_AVAILABLE_FACE_DETECT_MODES] ?: intArrayOf()
            val hasSimpleOrFull = C.STATISTICS_FACE_DETECT_MODE_SIMPLE in modes ||
                C.STATISTICS_FACE_DETECT_MODE_FULL in modes
            val keys = if (strategy == RoutingStrategy.DIRECT_PHYSICAL) ownRequestKeys() else parentRequestKeys()
            return hasSimpleOrFull && Q.STATISTICS_FACE_DETECT_MODE.name in keys
        }

    val label: String
        get() {
            val idPart = when (strategy) {
                RoutingStrategy.DIRECT_PHYSICAL -> openId
                RoutingStrategy.LOGICAL_PHYSICAL -> "$openId → ${physical.orEmpty()}"
                RoutingStrategy.LOGICAL_ZOOM -> {
                    val zText = zoomRatio?.let { String.format(Locale.US, "%.2fx", it) } ?: "zoom"
                    if (targetPhysicalId != null) "$openId [$zText → $targetPhysicalId]" else "$openId [$zText]"
                }
            }
            val focalText = focal?.let { String.format(Locale.US, "%.2f", it) }
                ?: c[C.LENS_INFO_AVAILABLE_FOCAL_LENGTHS]?.joinToString("/")
                ?: "?"
            return "$idPart   $focalText mm" + if (effectiveRaw == null) "   preview" else "   RAW"
        }

    fun manual(): Boolean {
        val caps = c[C.REQUEST_AVAILABLE_CAPABILITIES] ?: return false
        val parentCaps = parent[C.REQUEST_AVAILABLE_CAPABILITIES] ?: intArrayOf()
        val hasManualCap = when (strategy) {
            RoutingStrategy.LOGICAL_ZOOM ->
                (C.REQUEST_AVAILABLE_CAPABILITIES_MANUAL_SENSOR in caps) &&
                    (C.REQUEST_AVAILABLE_CAPABILITIES_MANUAL_SENSOR in parentCaps)
            else -> C.REQUEST_AVAILABLE_CAPABILITIES_MANUAL_SENSOR in caps
        }
        if (!hasManualCap) return false
        if (exposureRangeNs == null || isoRange == null) return false
        val aeModes = (if (strategy == RoutingStrategy.LOGICAL_ZOOM) parent else c)[C.CONTROL_AE_AVAILABLE_MODES]
        if (aeModes?.contains(Q.CONTROL_AE_MODE_OFF) != true) return false
        return listOf("android.sensor.exposureTime", "android.sensor.sensitivity", "android.sensor.frameDuration")
            .all { hasRequestKey(it) }
    }

    fun focus(): Boolean =
        minFocusDistance > 0f &&
            (if (strategy == RoutingStrategy.LOGICAL_ZOOM) parent else c)[C.CONTROL_AF_AVAILABLE_MODES]
                ?.contains(Q.CONTROL_AF_MODE_OFF) == true &&
            hasRequestKey("android.lens.focusDistance")
}

/**
 * Builds the ordered progressive session-configuration fallback ladder for a route.
 * Never gives up on RAW after a single complex stream failure when a simpler supported
 * RAW stream combination (hybrid physical RAW, logical-zoom RAW, or smaller ImageReader pool) exists.
 */
internal fun buildSessionPlan(
    r: Route,
    preferredMaxImages: Int = 8,
    compactMaxImages: Int = 3
): List<SessionPlanStep> {
    val steps = mutableListOf<SessionPlanStep>()
    when (r.strategy) {
        RoutingStrategy.DIRECT_PHYSICAL -> {
            if (r.raw != null) {
                steps.add(SessionPlanStep(SessionStreamMode.DIRECT_PREVIEW_RAW, r.raw, preferredMaxImages))
                if (compactMaxImages < preferredMaxImages) {
                    steps.add(SessionPlanStep(SessionStreamMode.DIRECT_PREVIEW_RAW, r.raw, compactMaxImages))
                }
            }
            steps.add(SessionPlanStep(SessionStreamMode.DIRECT_PREVIEW_ONLY, null, 0))
        }
        RoutingStrategy.LOGICAL_PHYSICAL -> {
            if (r.raw != null) {
                steps.add(SessionPlanStep(SessionStreamMode.PHYSICAL_BOTH_PREVIEW_RAW, r.raw, preferredMaxImages))
                steps.add(SessionPlanStep(SessionStreamMode.HYBRID_LOGICAL_PREVIEW_PHYSICAL_RAW, r.raw, preferredMaxImages))
                if (compactMaxImages < preferredMaxImages) {
                    steps.add(SessionPlanStep(SessionStreamMode.HYBRID_LOGICAL_PREVIEW_PHYSICAL_RAW, r.raw, compactMaxImages))
                }
            }
            val zoomRaw = r.logicalRaw ?: r.raw
            if (r.zoomRatio != null && zoomRaw != null && Build.VERSION.SDK_INT >= 30) {
                steps.add(SessionPlanStep(SessionStreamMode.LOGICAL_ZOOM_PREVIEW_RAW, zoomRaw, compactMaxImages))
            }
            steps.add(SessionPlanStep(SessionStreamMode.PHYSICAL_PREVIEW_ONLY, null, 0))
            if (r.zoomRatio != null && Build.VERSION.SDK_INT >= 30) {
                steps.add(SessionPlanStep(SessionStreamMode.LOGICAL_ZOOM_PREVIEW_ONLY, null, 0))
            }
        }
        RoutingStrategy.LOGICAL_ZOOM -> {
            val zoomRaw = r.logicalRaw ?: r.raw
            if (zoomRaw != null) {
                steps.add(SessionPlanStep(SessionStreamMode.LOGICAL_ZOOM_PREVIEW_RAW, zoomRaw, preferredMaxImages))
                if (compactMaxImages < preferredMaxImages) {
                    steps.add(SessionPlanStep(SessionStreamMode.LOGICAL_ZOOM_PREVIEW_RAW, zoomRaw, compactMaxImages))
                }
            }
            steps.add(SessionPlanStep(SessionStreamMode.LOGICAL_ZOOM_PREVIEW_ONLY, null, 0))
        }
    }
    return steps
}

/**
 * Verified per-frame physical sensor resolution so DngCreator, black/white levels, CFA,
 * ColorMatrix/ForwardMatrix, GainMaps, NoiseProfile, Manual WB, and burst matching ALWAYS
 * use the actual active physical sensor's characteristics — never reusing main sensor calibration
 * for an auxiliary lens.
 */
internal data class ResolvedSensorFrame(
    val activePhysicalId: String?,
    val characteristics: C,
    val result: R,
    val verifiedOpticalMatch: Boolean,
    val mismatchReason: String? = null
)

internal data class SensorFrameDecision(
    val activePhysicalId: String?,
    val characteristics: C,
    val usePhysicalResultKey: String?,
    val verifiedOpticalMatch: Boolean,
    val mismatchReason: String? = null
)

internal object SensorCalibrationResolver {
    fun resolveMetadata(
        route: Route,
        streamMode: SessionStreamMode,
        activePhys: String?,
        deliveredFocal: Float?,
        physicalResultKeys: Set<String>,
        characteristicsById: Map<String, C>
    ): SensorFrameDecision {
        val cleanActive = activePhys?.takeIf { it.isNotBlank() }

        when (streamMode) {
            SessionStreamMode.DIRECT_PREVIEW_RAW,
            SessionStreamMode.DIRECT_PREVIEW_ONLY -> {
                // Direct standalone camera (physical or logical main at 1x).
                // If logical main dynamically switched to a *different* focal physical sensor, resolve
                // that physical sensor's characteristics instead of blindly reusing logical main metadata.
                if (route.isLogical && cleanActive != null && cleanActive != route.openId) {
                    val physChars = characteristicsById[cleanActive]
                    if (physChars != null) {
                        val eqRoute = route.equiv()
                        val eqPhys = computeEquivalentFocalMm(physChars, pickPrimaryFocalLength(physChars))
                        val differentFocal = eqRoute != null && eqPhys != null &&
                            abs(eqRoute - eqPhys) > max(1.5, max(eqRoute, eqPhys) * 0.08)
                        if (differentFocal) {
                            return SensorFrameDecision(
                                activePhysicalId = cleanActive,
                                characteristics = physChars,
                                usePhysicalResultKey = if (cleanActive in physicalResultKeys) cleanActive else null,
                                verifiedOpticalMatch = true,
                                mismatchReason = null
                            )
                        }
                    }
                }
                return SensorFrameDecision(
                    activePhysicalId = cleanActive ?: route.openId,
                    characteristics = route.c,
                    usePhysicalResultKey = null,
                    verifiedOpticalMatch = true,
                    mismatchReason = null
                )
            }

            SessionStreamMode.PHYSICAL_BOTH_PREVIEW_RAW,
            SessionStreamMode.HYBRID_LOGICAL_PREVIEW_PHYSICAL_RAW,
            SessionStreamMode.PHYSICAL_PREVIEW_ONLY -> {
                val targetPhys = route.physical
                if (targetPhys != null && targetPhys in physicalResultKeys) {
                    return SensorFrameDecision(
                        activePhysicalId = targetPhys,
                        characteristics = characteristicsById[targetPhys] ?: route.c,
                        usePhysicalResultKey = targetPhys,
                        verifiedOpticalMatch = true,
                        mismatchReason = null
                    )
                }
                // Some OEM HALs deliver single-physical-stream metadata on the top-level TotalCaptureResult
                // without duplicating it in physicalCameraTotalResults. Accept ONLY if activePhysicalId
                // matches targetPhys (or is absent while RAW is explicitly pinned to targetPhys).
                if (targetPhys != null && cleanActive != null && cleanActive != targetPhys) {
                    return SensorFrameDecision(
                        activePhysicalId = cleanActive,
                        characteristics = characteristicsById[cleanActive] ?: route.c,
                        usePhysicalResultKey = null,
                        verifiedOpticalMatch = false,
                        mismatchReason = "physical_stream_mismatch(expected=$targetPhys,actual=$cleanActive)"
                    )
                }
                return SensorFrameDecision(
                    activePhysicalId = targetPhys ?: cleanActive,
                    characteristics = targetPhys?.let { characteristicsById[it] } ?: route.c,
                    usePhysicalResultKey = null,
                    verifiedOpticalMatch = true,
                    mismatchReason = null
                )
            }

            SessionStreamMode.LOGICAL_ZOOM_PREVIEW_RAW,
            SessionStreamMode.LOGICAL_ZOOM_PREVIEW_ONLY -> {
                val targetPhys = route.targetPhysicalId
                if (targetPhys != null) {
                    val targetChars = characteristicsById[targetPhys] ?: route.c
                    if (cleanActive != null) {
                        if (cleanActive == targetPhys) {
                            val (hasCal, calReason) = hasUsableBayerCalibration(targetChars)
                            return SensorFrameDecision(
                                activePhysicalId = cleanActive,
                                characteristics = targetChars,
                                usePhysicalResultKey = if (targetPhys in physicalResultKeys) targetPhys else null,
                                verifiedOpticalMatch = hasCal || !streamMode.includesRaw,
                                mismatchReason = if (hasCal || !streamMode.includesRaw) null else "target_sensor_$calReason"
                            )
                        }
                        // HAL kept a different physical sensor active (e.g. main sensor digital crop!).
                        return SensorFrameDecision(
                            activePhysicalId = cleanActive,
                            characteristics = characteristicsById[cleanActive] ?: route.parent,
                            usePhysicalResultKey = if (cleanActive in physicalResultKeys) cleanActive else null,
                            verifiedOpticalMatch = false,
                            mismatchReason = "logical_zoom_active_physical_mismatch(expected=$targetPhys,actual=$cleanActive)"
                        )
                    }
                    // activePhysicalId unavailable in result: verify delivered LENS_FOCAL_LENGTH matches target lens!
                    val expectedFocal = route.focal
                    if (deliveredFocal != null && expectedFocal != null && expectedFocal > 0f &&
                        abs(deliveredFocal - expectedFocal) / expectedFocal <= 0.08f
                    ) {
                        val (hasCal, calReason) = hasUsableBayerCalibration(targetChars)
                        return SensorFrameDecision(
                            activePhysicalId = targetPhys,
                            characteristics = targetChars,
                            usePhysicalResultKey = null,
                            verifiedOpticalMatch = hasCal || !streamMode.includesRaw,
                            mismatchReason = if (hasCal || !streamMode.includesRaw) null else "target_sensor_$calReason"
                        )
                    }
                    return SensorFrameDecision(
                        activePhysicalId = null,
                        characteristics = route.parent,
                        usePhysicalResultKey = null,
                        verifiedOpticalMatch = false,
                        mismatchReason = "logical_zoom_unverified_optical_switch(deliveredFocal=$deliveredFocal,expected=$expectedFocal)"
                    )
                }

                // Hidden-physical logical zoom route (e.g. <1.0x ultrawide when physicalCameraIds is empty):
                // Preview can confirm optical switching via focal shift or activePhysicalId,
                // BUT RAW capture strictly requires verified characteristics for the active physical sensor —
                // never reuse the logical parent's main-sensor calibration for an uncalibrated auxiliary camera!
                val parentMainFocal = pickPrimaryFocalLength(route.parent, route.zoomRatioRange)
                val knownActiveChars = cleanActive?.let { characteristicsById[it] }
                val focalShifted = deliveredFocal != null && parentMainFocal != null && parentMainFocal > 0f &&
                    abs(deliveredFocal - parentMainFocal) / parentMainFocal >= 0.12f
                val activeDiffersFromMain = cleanActive != null && cleanActive != route.openId
                val opticalEngaged = focalShifted || activeDiffersFromMain
                if (streamMode.includesRaw) {
                    if (!opticalEngaged) {
                        return SensorFrameDecision(
                            activePhysicalId = cleanActive,
                            characteristics = knownActiveChars ?: route.parent,
                            usePhysicalResultKey = cleanActive?.takeIf { it in physicalResultKeys },
                            verifiedOpticalMatch = false,
                            mismatchReason = "logical_zoom_digital_crop_only(focal=$deliveredFocal)"
                        )
                    }
                    if (knownActiveChars == null || cleanActive == null || cleanActive == route.openId) {
                        return SensorFrameDecision(
                            activePhysicalId = cleanActive,
                            characteristics = route.parent,
                            usePhysicalResultKey = null,
                            verifiedOpticalMatch = false,
                            mismatchReason = "logical_zoom_missing_physical_sensor_calibration(active=$cleanActive)"
                        )
                    }
                    val (hasCal, calReason) = hasUsableBayerCalibration(knownActiveChars)
                    return SensorFrameDecision(
                        activePhysicalId = cleanActive,
                        characteristics = knownActiveChars,
                        usePhysicalResultKey = if (cleanActive in physicalResultKeys) cleanActive else null,
                        verifiedOpticalMatch = hasCal,
                        mismatchReason = if (hasCal) null else "logical_zoom_$calReason"
                    )
                }
                return SensorFrameDecision(
                    activePhysicalId = cleanActive,
                    characteristics = knownActiveChars ?: route.c,
                    usePhysicalResultKey = cleanActive?.takeIf { it in physicalResultKeys },
                    verifiedOpticalMatch = opticalEngaged,
                    mismatchReason = if (opticalEngaged) null else "logical_zoom_digital_crop_only(focal=$deliveredFocal)"
                )
            }
        }
    }

    fun resolve(
        route: Route,
        streamMode: SessionStreamMode,
        logicalResult: R,
        physicalResults: Map<String, R>,
        characteristicsById: Map<String, C>
    ): ResolvedSensorFrame {
        val activePhys = runCatching { logicalResult[R.LOGICAL_MULTI_CAMERA_ACTIVE_PHYSICAL_ID] }.getOrNull()
        val deliveredFocal = runCatching { logicalResult[R.LENS_FOCAL_LENGTH] }.getOrNull()
        val d = resolveMetadata(
            route = route,
            streamMode = streamMode,
            activePhys = activePhys,
            deliveredFocal = deliveredFocal,
            physicalResultKeys = physicalResults.keys,
            characteristicsById = characteristicsById
        )
        return ResolvedSensorFrame(
            activePhysicalId = d.activePhysicalId,
            characteristics = d.characteristics,
            result = d.usePhysicalResultKey?.let { physicalResults[it] } ?: logicalResult,
            verifiedOpticalMatch = d.verifiedOpticalMatch,
            mismatchReason = d.mismatchReason
        )
    }
}

internal class Survey {
    val routes = mutableListOf<Route>()
    val characteristicsById = LinkedHashMap<String, C>()
    val rejectedLenses = mutableListOf<RejectedLensRecord>()
    val sessionAttempts = mutableListOf<SessionConfigAttempt>()
    val observedActivePhysicalByRoute = LinkedHashMap<String, String>()
    val routeActiveStreamMode = LinkedHashMap<String, String>()
    val routeOpticalRawVerified = LinkedHashMap<String, Boolean>()
    val logicalHierarchy = JSONArray()
    val rawConfigurations = JSONArray()

    private val cameras = JSONArray()
    private val events = JSONArray()
    val report = JSONObject()
        .put("model", Build.MODEL)
        .put("brand", Build.MANUFACTURER)
        .put("api", Build.VERSION.SDK_INT)
        .put("os", Build.VERSION.RELEASE)
        .put("version", BuildConfig.VERSION_NAME)
        .put("versionCode", BuildConfig.VERSION_CODE)
        .put("engine", "PureRAW-CPU-5")
        .put("cameras", cameras)
        .put("events", events)
        .put("scope", "Public Camera2 IDs and logical-camera physicalCameraIds only; no privileged or private APIs.")

    fun characteristicsFor(cameraId: String?): C? = cameraId?.let { characteristicsById[it] }

    fun log(message: String) {
        if (events.length() >= 128) events.remove(0)
        events.put(message)
    }

    fun recordSessionAttempt(attempt: SessionConfigAttempt) {
        if (sessionAttempts.size >= 128) sessionAttempts.removeAt(0)
        sessionAttempts.add(attempt)
    }

    fun recordObservedActivePhysical(routeKey: String, activePhysicalId: String) {
        observedActivePhysicalByRoute[routeKey] = activePhysicalId
    }

    fun recordRouteRuntimeStatus(routeKey: String, streamMode: SessionStreamMode, opticalRawVerified: Boolean) {
        routeActiveStreamMode[routeKey] = streamMode.wireName
        routeOpticalRawVerified[routeKey] = opticalRawVerified
    }

    fun discover(manager: CameraManager) = discover(CameraManagerSource(manager))

    fun discover(source: CameraInspectionSource) {
        val ids = runCatching { source.cameraIdList() }.getOrElse { err ->
            log("cameraIdList failed: ${err.message}")
            emptyList()
        }
        val publicIdSet = ids.toSet()
        report.put("publicIds", JSONArray(ids))

        // Phase 1: Load characteristics for every public camera ID first so we know openability & facing.
        val publicChars = LinkedHashMap<String, C>()
        for (id in ids) {
            var c: C? = null
            var lastErr: Throwable? = null
            for (attempt in 0..1) {
                val res = runCatching { source.getCharacteristics(id) }
                if (res.isSuccess) {
                    c = res.getOrNull()
                    if (attempt > 0) log("Camera $id recovered on discovery retry")
                    break
                }
                lastErr = res.exceptionOrNull()
                if (attempt == 0) runCatching { Thread.sleep(60L) }
            }
            if (c != null) {
                publicChars[id] = c
                characteristicsById[id] = c
            } else {
                val reason = "characteristics_unavailable: ${lastErr?.message ?: "unknown"}"
                log("Camera $id unavailable: $reason")
                rejectedLenses.add(RejectedLensRecord(id, null, null, null, RoutingStrategy.DIRECT_PHYSICAL.wireName, reason))
            }
        }

        // Phase 2: Inspect each public camera and every logical camera's physicalCameraIds.
        for ((id, c) in publicChars) {
            val parentStream = source.streamSnapshot(id, c)
            val parentReqKeys = source.requestKeyNames(id, c)
            val parentResKeys = source.resultKeyNames(id, c)
            val parentPhysReqKeys = source.physicalRequestKeyNames(id, c)
            val physIds = runCatching { source.physicalCameraIds(id, c).sorted() }.getOrDefault(emptyList())

            val parentZoomRange = if (Build.VERSION.SDK_INT >= 30) runCatching { c[C.CONTROL_ZOOM_RATIO_RANGE] }.getOrNull() else null
            val parentRawCap = C.REQUEST_AVAILABLE_CAPABILITIES_RAW in (c[C.REQUEST_AVAILABLE_CAPABILITIES] ?: intArrayOf())
            val (parentSelectedRaw, _) = if (parentStream != null) {
                selectRawSize(parentRawCap, parentStream.rawSizes, parentStream.highResRawSizes)
            } else (null to "missing_stream_map")
            val parentPreviewSizes = parentStream?.previewSizes.orEmpty()

            runCatching {
                inspectCandidate(
                    source = source,
                    openId = id,
                    physicalId = null,
                    c = c,
                    parent = c,
                    stream = parentStream,
                    fallbackPreviewSizes = emptyList(),
                    reqKeys = parentReqKeys,
                    resKeys = parentResKeys,
                    physReqKeys = parentPhysReqKeys,
                    openIndependently = true,
                    parentZoomRange = parentZoomRange,
                    parentRawSizes = parentStream?.rawSizes.orEmpty(),
                    parentRawCap = parentRawCap,
                    parentSelectedRaw = parentSelectedRaw
                )
            }.onFailure { log("Camera $id inspect failed: ${it.message}") }

            val isLogical = physIds.isNotEmpty() ||
                (C.REQUEST_AVAILABLE_CAPABILITIES_LOGICAL_MULTI_CAMERA in (c[C.REQUEST_AVAILABLE_CAPABILITIES] ?: intArrayOf()))

            if (isLogical) {
                val hierarchyMembers = JSONArray()
                val childCharsMap = LinkedHashMap<String, C>()
                for (child in physIds) {
                    var childChars = characteristicsById[child]
                    var childErr: Throwable? = null
                    if (childChars == null) {
                        for (attempt in 0..1) {
                            val res = runCatching { source.getCharacteristics(child) }
                            if (res.isSuccess) {
                                childChars = res.getOrNull()
                                break
                            }
                            childErr = res.exceptionOrNull()
                            if (attempt == 0) runCatching { Thread.sleep(40L) }
                        }
                    }
                    if (childChars != null) {
                        characteristicsById[child] = childChars
                        childCharsMap[child] = childChars
                        val childStream = source.streamSnapshot(child, childChars)
                        val childRawCap = C.REQUEST_AVAILABLE_CAPABILITIES_RAW in (childChars[C.REQUEST_AVAILABLE_CAPABILITIES] ?: intArrayOf())
                        val (childRaw, childRawReason) = if (childStream != null) {
                            selectRawSize(childRawCap, childStream.rawSizes, childStream.highResRawSizes)
                        } else (null to "missing_stream_map")
                        hierarchyMembers.put(
                            JSONObject()
                                .put("physicalId", child)
                                .put("openableIndependently", child in publicIdSet)
                                .put("facing", pack(childChars[C.LENS_FACING] ?: c[C.LENS_FACING]))
                                .put("focalMm", pack(pickPrimaryFocalLength(childChars)))
                                .put("equivMm", pack(computeEquivalentFocalMm(childChars, pickPrimaryFocalLength(childChars))))
                                .put("rawCap", childRawCap)
                                .put("selectedRaw", pack(childRaw))
                                .put("rawReason", childRawReason ?: JSONObject.NULL)
                        )
                    } else {
                        val reason = "physical_characteristics_unavailable: ${childErr?.message ?: "unknown"}"
                        log("Physical $id/$child unavailable: $reason")
                        rejectedLenses.add(RejectedLensRecord(child, id, c[C.LENS_FACING], null, RoutingStrategy.LOGICAL_PHYSICAL.wireName, reason))
                        hierarchyMembers.put(
                            JSONObject()
                                .put("physicalId", child)
                                .put("openableIndependently", child in publicIdSet)
                                .put("error", reason)
                        )
                    }
                }
                logicalHierarchy.put(
                    JSONObject()
                        .put("logicalId", id)
                        .put("facing", pack(c[C.LENS_FACING]))
                        .put("zoomRatioRange", pack(parentZoomRange))
                        .put("focalLengths", pack(c[C.LENS_INFO_AVAILABLE_FOCAL_LENGTHS]))
                        .put("physicalRequestKeysCount", parentPhysReqKeys.size)
                        .put("physicalMembers", hierarchyMembers)
                )

                // Determine the logical camera's 1.0x reference 35mm equivalent focal length.
                val logicalMainEquivMm = resolveLogicalMainEquivalentMm(c, childCharsMap, parentZoomRange)

                // Inspect every physical child -> emits Strategy B (LOGICAL_PHYSICAL) AND, where zoom range
                // covers its optical magnification, Strategy C (LOGICAL_ZOOM) fallback candidate.
                for ((child, childChars) in childCharsMap) {
                    val childStream = source.streamSnapshot(child, childChars)
                    val childReqKeys = source.requestKeyNames(child, childChars)
                    val childResKeys = source.resultKeyNames(child, childChars)
                    val childEquivMm = computeEquivalentFocalMm(childChars, pickPrimaryFocalLength(childChars))
                    val opticalZoomRatio = computeOpticalZoomRatio(childEquivMm, logicalMainEquivMm, parentZoomRange)

                    runCatching {
                        inspectCandidate(
                            source = source,
                            openId = id,
                            physicalId = child,
                            c = childChars,
                            parent = c,
                            stream = childStream,
                            fallbackPreviewSizes = parentPreviewSizes,
                            reqKeys = childReqKeys,
                            resKeys = childResKeys,
                            physReqKeys = parentPhysReqKeys,
                            parentReqKeys = parentReqKeys,
                            openIndependently = child in publicIdSet,
                            parentZoomRange = parentZoomRange,
                            parentRawSizes = parentStream?.rawSizes.orEmpty(),
                            parentRawCap = parentRawCap,
                            parentSelectedRaw = parentSelectedRaw,
                            opticalZoomRatio = opticalZoomRatio
                        )
                    }.onFailure { log("Physical $id/$child inspect failed: ${it.message}") }
                }

                // Case 2 for Strategy C: logical rear camera hides physicalCameraIds completely (empty set),
                // YET advertises <1.0x optical zoom (physically impossible via digital crop) or multiple
                // distinct focal lengths in LENS_INFO_AVAILABLE_FOCAL_LENGTHS within CONTROL_ZOOM_RATIO_RANGE.
                if (childCharsMap.isEmpty() && c[C.LENS_FACING] == C.LENS_FACING_BACK && parentZoomRange != null) {
                    addHiddenPhysicalLogicalZoomCandidates(
                        openId = id,
                        parent = c,
                        parentPreviewSizes = parentPreviewSizes,
                        parentRawCap = parentRawCap,
                        parentSelectedRaw = parentSelectedRaw,
                        parentZoomRange = parentZoomRange,
                        parentReqKeys = parentReqKeys
                    )
                }
            }
        }

        routes.sortBy { routePriority(it) }
        val visible = opticalRoutes(routes)
        val visibleKeys = visible.map { it.key }.toSet()
        // Record deduplicated candidates cleanly so the compatibility report explains every non-displayed route.
        for (r in routes) {
            if (r.key !in visibleKeys) {
                val winner = visible.firstOrNull { sameOpticalLens(r, it) }
                rejectedLenses.add(
                    RejectedLensRecord(
                        cameraId = r.key,
                        parentLogicalId = if (r.physical != null || r.strategy == RoutingStrategy.LOGICAL_ZOOM) r.openId else null,
                        facing = r.c[C.LENS_FACING] ?: r.parent[C.LENS_FACING],
                        equivMm = r.equiv(),
                        strategy = r.strategy.wireName,
                        reason = if (winner != null) {
                            "deduplicated_in_favor_of_${winner.key}(${winner.strategy.wireName})"
                        } else {
                            "not_selected_for_lens_bar"
                        }
                    )
                )
            }
        }

        val sharedLogical = visible.map { it.openId }.distinct().size < visible.size
        report.put("logicalHierarchy", logicalHierarchy)
        report.put("rawConfigurations", rawConfigurations)
        report.put("opticalRouteSummary", JSONArray(visible.map { routeToSummaryJson(it) }))
        report.put("allDiscoveredRoutes", JSONArray(routes.map { routeToSummaryJson(it) }))
        report.put("rejectedLenses", JSONArray(rejectedLenses.map { it.toJson() }))
        report.put("opticalRoutesShareLogicalOpenId", sharedLogical)

        val summary = visible.joinToString("; ") { r ->
            val z = r.zoomRatio?.let { String.format(Locale.US, "%.2fx", it) } ?: "-"
            "${r.key}[${r.strategy.wireName}](${r.name()}, raw=${r.effectiveRaw}, manual=${r.manual()}, zoom=$z)"
        }
        val msg = "Optical routes (sharedLogical=$sharedLogical): $summary"
        log(msg)
        runCatching { Log.i("PureRAW-Camera", msg) }
    }

    private fun resolveLogicalMainEquivalentMm(
        logicalChars: C,
        childCharsMap: Map<String, C>,
        zoomRange: Range<Float>?
    ): Double? {
        val logicalPrimaryFocal = pickPrimaryFocalLength(logicalChars, zoomRange)
        val logicalEq = computeEquivalentFocalMm(logicalChars, logicalPrimaryFocal)
        if (childCharsMap.isEmpty()) return logicalEq
        val childEquivs = childCharsMap.values.mapNotNull { ch ->
            computeEquivalentFocalMm(ch, pickPrimaryFocalLength(ch))
        }
        if (childEquivs.isEmpty()) return logicalEq
        if (logicalEq != null) {
            val closest = childEquivs.minByOrNull { abs(it - logicalEq) }
            if (closest != null && abs(closest - logicalEq) / max(1.0, closest) <= 0.12) {
                return closest
            }
            // Keep valid logical 1.0x equivalent rather than substituting an unrelated UW/tele child.
            if (logicalEq in 16.0..40.0) return logicalEq
        }
        // Fallback when logical metadata lacked a 1.0x equivalent: estimate from minChildEquiv / minZoom.
        val minZoom = zoomRange?.lower
        if (minZoom != null && minZoom.isFinite() && minZoom in 0.25f..0.92f) {
            val estMain = childEquivs.minOrNull()!! / minZoom.toDouble()
            val match = childEquivs.minByOrNull { abs(it - estMain) }
            if (match != null && abs(match - estMain) / max(1.0, estMain) <= 0.15) return match
            return estMain
        }
        return logicalEq ?: childEquivs.minByOrNull { abs(it - 24.0) }
    }

    private fun computeOpticalZoomRatio(
        childEquivMm: Double?,
        mainEquivMm: Double?,
        zoomRange: Range<Float>?
    ): Float? {
        if (childEquivMm == null || mainEquivMm == null || mainEquivMm <= 0.0 || zoomRange == null) return null
        val ratio = (childEquivMm / mainEquivMm).toFloat()
        if (!ratio.isFinite() || ratio <= 0f) return null
        val lo = zoomRange.lower
        val hi = zoomRange.upper
        if (!lo.isFinite() || !hi.isFinite() || hi <= lo) return null
        // Allow small 4% sensor-geometry tolerance at range boundaries, clamped inside legal range.
        if (ratio < lo * 0.96f || ratio > hi * 1.04f) return null
        return ratio.coerceIn(lo, hi)
    }

    private fun addHiddenPhysicalLogicalZoomCandidates(
        openId: String,
        parent: C,
        parentPreviewSizes: List<Size>,
        parentRawCap: Boolean,
        parentSelectedRaw: Size?,
        parentZoomRange: Range<Float>,
        parentReqKeys: Set<String>
    ) {
        val preview = selectPreviewSize(parentPreviewSizes, parentSelectedRaw) ?: return
        val mainFocal = pickPrimaryFocalLength(parent, parentZoomRange)
        val mainEquiv = computeEquivalentFocalMm(parent, mainFocal)
        val lo = parentZoomRange.lower
        val hi = parentZoomRange.upper

        val opticalTargets = mutableListOf<Pair<Float, Float?>>() // (zoomRatio, focalOverrideMm)
        // 1. Sub-1x optical ultrawide proved by CONTROL_ZOOM_RATIO_RANGE.lower < 0.92f
        if (lo.isFinite() && lo in 0.25f..0.92f) {
            val uwFocal = mainFocal?.let { it * lo }
            opticalTargets.add(lo to uwFocal)
        }
        // 2. Additional focal lengths explicitly advertised in LENS_INFO_AVAILABLE_FOCAL_LENGTHS
        val advertisedFocals = parent[C.LENS_INFO_AVAILABLE_FOCAL_LENGTHS]
            ?.filter { it.isFinite() && it > 0f }.orEmpty()
        if (advertisedFocals.size > 1 && mainFocal != null && mainFocal > 0f) {
            for (f in advertisedFocals) {
                val ratio = f / mainFocal
                if (abs(ratio - 1.0f) <= 0.08f) continue
                if (ratio < lo * 0.96f || ratio > hi * 1.04f) continue
                val clamped = ratio.coerceIn(lo, hi)
                if (opticalTargets.none { abs(it.first - clamped) <= 0.06f }) {
                    opticalTargets.add(clamped to f)
                }
            }
        }

        val (calOk, calReason) = hasUsableBayerCalibration(parent)
        val logicalZoomRaw = if (parentRawCap && calOk) parentSelectedRaw else null
        val rawReason = when {
            logicalZoomRaw != null -> "logical_zoom_requires_runtime_optical_verification"
            !parentRawCap -> "parent_raw_unsupported"
            !calOk -> calReason
            else -> "parent_no_raw_size"
        }

        for ((zoom, focalOv) in opticalTargets) {
            val estEquiv = mainEquiv?.let { it * zoom.toDouble() }
            if (estEquiv != null && mainEquiv != null && abs(estEquiv - mainEquiv) <= 1.5) continue
            routes.add(
                Route(
                    openId = openId,
                    physical = null,
                    c = parent,
                    parent = parent,
                    raw = logicalZoomRaw,
                    preview = preview,
                    strategy = RoutingStrategy.LOGICAL_ZOOM,
                    targetPhysicalId = null,
                    zoomRatio = zoom,
                    logicalRaw = logicalZoomRaw,
                    openIndependently = false,
                    rawSupportReason = rawReason,
                    focalOverrideMm = focalOv,
                    requestKeyNames = parentReqKeys,
                    parentRequestKeyNames = parentReqKeys
                )
            )
        }
    }

    private fun inspectCandidate(
        source: CameraInspectionSource,
        openId: String,
        physicalId: String?,
        c: C,
        parent: C,
        stream: CameraStreamSnapshot?,
        fallbackPreviewSizes: List<Size>,
        reqKeys: Set<String>,
        resKeys: Set<String>,
        physReqKeys: Set<String>,
        parentReqKeys: Set<String> = reqKeys,
        openIndependently: Boolean,
        parentZoomRange: Range<Float>?,
        parentRawSizes: List<Size>,
        parentRawCap: Boolean,
        parentSelectedRaw: Size?,
        opticalZoomRatio: Float? = null
    ) {
        val o = JSONObject()
            .put("openId", openId)
            .put("physicalId", pack(physicalId))
            .put("openableIndependently", openIndependently)
            .put("physicalIds", JSONArray(runCatching { source.physicalCameraIds(physicalId ?: openId, c).toList() }.getOrDefault(emptyList<String>())))
        cameras.put(o)

        val keys = listOf(
            C.LENS_FACING, C.REQUEST_AVAILABLE_CAPABILITIES, C.INFO_SUPPORTED_HARDWARE_LEVEL,
            C.SENSOR_INFO_COLOR_FILTER_ARRANGEMENT, C.SENSOR_BLACK_LEVEL_PATTERN, C.SENSOR_INFO_WHITE_LEVEL,
            C.SENSOR_REFERENCE_ILLUMINANT1, C.SENSOR_REFERENCE_ILLUMINANT2, C.SENSOR_COLOR_TRANSFORM1,
            C.SENSOR_COLOR_TRANSFORM2, C.SENSOR_FORWARD_MATRIX1, C.SENSOR_FORWARD_MATRIX2,
            C.SENSOR_CALIBRATION_TRANSFORM1, C.SENSOR_CALIBRATION_TRANSFORM2, C.SHADING_AVAILABLE_MODES,
            C.STATISTICS_INFO_AVAILABLE_LENS_SHADING_MAP_MODES, C.STATISTICS_INFO_AVAILABLE_FACE_DETECT_MODES,
            C.STATISTICS_INFO_MAX_FACE_COUNT, C.LENS_INFO_AVAILABLE_FOCAL_LENGTHS,
            C.SENSOR_INFO_ACTIVE_ARRAY_SIZE, C.SENSOR_INFO_PIXEL_ARRAY_SIZE, C.SENSOR_INFO_PHYSICAL_SIZE,
            C.SENSOR_INFO_PRE_CORRECTION_ACTIVE_ARRAY_SIZE, C.SENSOR_ORIENTATION,
            C.SENSOR_INFO_EXPOSURE_TIME_RANGE, C.SENSOR_INFO_SENSITIVITY_RANGE, C.SENSOR_INFO_MAX_FRAME_DURATION,
            C.LENS_INFO_MINIMUM_FOCUS_DISTANCE, C.LENS_INFO_FOCUS_DISTANCE_CALIBRATION,
            C.LENS_INFO_AVAILABLE_APERTURES, C.CONTROL_AF_AVAILABLE_MODES, C.CONTROL_AWB_AVAILABLE_MODES,
            C.CONTROL_AE_AVAILABLE_MODES, C.CONTROL_AVAILABLE_MODES, C.CONTROL_AVAILABLE_SCENE_MODES,
            C.CONTROL_AE_COMPENSATION_RANGE, C.CONTROL_AWB_LOCK_AVAILABLE, C.CONTROL_AE_LOCK_AVAILABLE,
            C.CONTROL_POST_RAW_SENSITIVITY_BOOST_RANGE, C.SCALER_AVAILABLE_MAX_DIGITAL_ZOOM,
            C.SYNC_MAX_LATENCY
        )
        for (key in keys) o.put(key.name, runCatching { pack(c[key]) }.getOrElse { "read error" })
        o.put("hardwareLevelName", hardwareLevelName(c[C.INFO_SUPPORTED_HARDWARE_LEVEL]))
        o.put("cfaName", cfaPatternName(c[C.SENSOR_INFO_COLOR_FILTER_ARRANGEMENT]))
        o.put("colorMatrixAvailable", c[C.SENSOR_COLOR_TRANSFORM1] != null)
        o.put("forwardMatrixAvailable", c[C.SENSOR_FORWARD_MATRIX1] != null)
        if (Build.VERSION.SDK_INT >= 30) {
            o.put("zoomRatioRange", runCatching { pack(c[C.CONTROL_ZOOM_RATIO_RANGE]) }.getOrElse { "read error" })
        }
        o.put(
            "logicalSyncType",
            runCatching { pack(c[C.LOGICAL_MULTI_CAMERA_SENSOR_SYNC_TYPE]) }.getOrElse { "read error" }
        )
        if (Build.VERSION.SDK_INT >= 36) {
            o.put("temperatureRangeK", runCatching { pack(c[C.COLOR_CORRECTION_COLOR_TEMPERATURE_RANGE]) }.getOrElse { JSONObject.NULL })
            o.put("colourModes", runCatching { pack(c[C.COLOR_CORRECTION_AVAILABLE_MODES]) }.getOrElse { JSONObject.NULL })
        }

        val caps = c[C.REQUEST_AVAILABLE_CAPABILITIES] ?: intArrayOf()
        val rawCap = C.REQUEST_AVAILABLE_CAPABILITIES_RAW in caps
        val manualCap = C.REQUEST_AVAILABLE_CAPABILITIES_MANUAL_SENSOR in caps
        val logicalCap = C.REQUEST_AVAILABLE_CAPABILITIES_LOGICAL_MULTI_CAMERA in caps
        o.put("RAW", rawCap)
            .put("MANUAL_SENSOR", manualCap)
            .put("logical", logicalCap)
            .put("requestKeys", JSONArray(reqKeys.sorted()))
            .put("resultKeys", JSONArray(resKeys.sorted()))
            .put("physicalRequestKeys", JSONArray(physReqKeys.sorted()))

        val rawSizes = stream?.rawSizes.orEmpty()
        val highResRawSizes = stream?.highResRawSizes.orEmpty()
        val yuvSizes = stream?.yuvSizes.orEmpty()
        val ownPreviewSizes = stream?.previewSizes.orEmpty()

        val streams = JSONObject()
        o.put("streams", if (stream != null) streams else JSONObject.NULL)
        if (stream != null) {
            val fmts = mapOf(
                ImageFormat.RAW_SENSOR to "RAW_SENSOR",
                ImageFormat.RAW10 to "RAW10",
                ImageFormat.RAW12 to "RAW12",
                ImageFormat.RAW_PRIVATE to "RAW_PRIVATE",
                ImageFormat.YUV_420_888 to "YUV_420_888"
            )
            for (fmt in (fmts.keys + stream.outputFormats.toList())) {
                val info = JSONObject().put("advertised", fmt in stream.outputFormats)
                streams.put(fmts[fmt] ?: fmt.toString(), info)
                when (fmt) {
                    ImageFormat.RAW_SENSOR -> {
                        info.put("regular", pack(rawSizes.toTypedArray()))
                        info.put("highResolution", pack(highResRawSizes.toTypedArray()))
                    }
                    ImageFormat.YUV_420_888 -> {
                        info.put("regular", pack(yuvSizes.toTypedArray()))
                    }
                    else -> {
                        val (reg, hi) = source.formatSizes(c, fmt)
                        info.put("regular", pack(reg.toTypedArray()))
                        info.put("highResolution", pack(hi.toTypedArray()))
                    }
                }
            }
        }
        o.put("texture", pack(ownPreviewSizes.toTypedArray()))
        o.put("yuvSizes", pack(yuvSizes.toTypedArray()))

        val warnings = JSONArray()
        val (bayerCalOk, bayerCalReason) = hasUsableBayerCalibration(c)
        if (rawCap) {
            for (key in listOf(
                C.SENSOR_INFO_COLOR_FILTER_ARRANGEMENT, C.SENSOR_BLACK_LEVEL_PATTERN,
                C.SENSOR_INFO_WHITE_LEVEL, C.SENSOR_REFERENCE_ILLUMINANT1, C.SENSOR_COLOR_TRANSFORM1,
                C.SENSOR_FORWARD_MATRIX1, C.SENSOR_CALIBRATION_TRANSFORM1
            )) {
                if (o.isNull(key.name)) warnings.put("RAW metadata missing: ${key.name}")
            }
            if ((c[C.SENSOR_INFO_COLOR_FILTER_ARRANGEMENT] ?: -1) !in 0..3) {
                warnings.put("Neutral renderer requires a recognized RGB Bayer layout")
            }
            if (rawSizes.isNotEmpty() && rawSizes.none { it.width.toLong() * it.height.toLong() <= PREFERRED_RAW_MAX_PIXELS }) {
                warnings.put("RAW exceeds the 16.5 MP preferred budget")
            }
        }
        o.put("warnings", warnings)
        if (rawCap != rawSizes.isNotEmpty()) o.put("rawWarning", "RAW capability and regular sizes disagree")

        // Record RAW output configurations for the standalone compatibility report.
        if (rawCap || rawSizes.isNotEmpty() || highResRawSizes.isNotEmpty()) {
            rawConfigurations.put(
                JSONObject()
                    .put("openId", openId)
                    .put("physicalId", pack(physicalId))
                    .put("rawCapability", rawCap)
                    .put("bayerCalibrationValid", bayerCalOk)
                    .put("bayerCalibrationIssue", bayerCalReason ?: JSONObject.NULL)
                    .put("cfa", cfaPatternName(c[C.SENSOR_INFO_COLOR_FILTER_ARRANGEMENT]))
                    .put("regularRawSizes", pack(rawSizes.toTypedArray()))
                    .put("highResRawSizes", pack(highResRawSizes.toTypedArray()))
            )
        }

        val facing = c[C.LENS_FACING] ?: if (physicalId != null) parent[C.LENS_FACING] else null
        val equivMm = computeEquivalentFocalMm(c, pickPrimaryFocalLength(c, if (physicalId == null) parentZoomRange else null))
        val candidateStrategy = if (physicalId != null) RoutingStrategy.LOGICAL_PHYSICAL else RoutingStrategy.DIRECT_PHYSICAL
        if (facing != C.LENS_FACING_BACK) {
            rejectedLenses.add(RejectedLensRecord(physicalId ?: openId, if (physicalId != null) openId else null, facing, equivMm, candidateStrategy.wireName, "non_rear_facing($facing)"))
            return
        }
        val sensorOri = c[C.SENSOR_ORIENTATION] ?: if (physicalId != null) parent[C.SENSOR_ORIENTATION] else null
        if (sensorOri == null) {
            rejectedLenses.add(RejectedLensRecord(physicalId ?: openId, if (physicalId != null) openId else null, facing, equivMm, candidateStrategy.wireName, "missing_sensor_orientation"))
            return
        }

        // Physical sub-cameras on some OEMs advertise RAW_SENSOR sizes even if they omit the RAW capability
        // bit on the child while the logical parent advertises RAW; check actual Bayer calibration too!
        val allowChildRawWithoutFlag = (physicalId != null && parentRawCap && rawSizes.isNotEmpty() && bayerCalOk)
        val (selectedRawCandidate, rawSelectReason) = selectRawSize(
            rawCap = rawCap,
            rawSizes = rawSizes,
            highResRawSizes = highResRawSizes,
            allowWithoutRawCapFlag = allowChildRawWithoutFlag
        )
        // Enforce valid Bayer calibration before advertising RAW capture.
        val raw = if (selectedRawCandidate != null && bayerCalOk) selectedRawCandidate else null
        val rawSupportReason = when {
            selectedRawCandidate != null && !bayerCalOk -> bayerCalReason
            else -> rawSelectReason
        }

        // Resolve preview sizes: prefer camera's own SurfaceTexture sizes; for physical sub-cameras whose
        // child StreamConfigurationMap omits SurfaceTexture sizes, inherit parent's preview sizes!
        val previewPool = if (ownPreviewSizes.isNotEmpty()) ownPreviewSizes else fallbackPreviewSizes
        val preview = selectPreviewSize(previewPool, raw ?: parentSelectedRaw)
        if (preview == null) {
            rejectedLenses.add(RejectedLensRecord(physicalId ?: openId, if (physicalId != null) openId else null, facing, equivMm, candidateStrategy.wireName, "no_preview_surface_sizes"))
            return
        }
        if (ownPreviewSizes.isEmpty() && fallbackPreviewSizes.isNotEmpty()) {
            o.put("previewInheritedFromParent", true)
        }

        // Matching parent logical RAW size (used if Strategy B falls back to Strategy C logical zoom).
        val matchingLogicalRaw: Size? = if (physicalId != null && parentRawCap && bayerCalOk) {
            if (raw != null && raw in parentRawSizes) raw
            else parentSelectedRaw
        } else null

        val primaryRoute = Route(
            openId = openId,
            physical = physicalId,
            c = c,
            parent = parent,
            raw = raw,
            preview = preview,
            strategy = candidateStrategy,
            targetPhysicalId = physicalId,
            zoomRatio = if (physicalId != null) opticalZoomRatio else null,
            logicalRaw = matchingLogicalRaw,
            openIndependently = openIndependently && physicalId == null,
            rawSupportReason = rawSupportReason,
            requestKeyNames = reqKeys,
            physicalRequestKeyNames = physReqKeys,
            parentRequestKeyNames = parentReqKeys
        )
        o.put("diagonalEquivalentMm", pack(primaryRoute.equiv()))
        o.put("candidate", primaryRoute.label)
            .put("selectedRaw", pack(raw))
            .put("rawSupportReason", rawSupportReason ?: JSONObject.NULL)
            .put("preview", preview.toString())
        routes.add(primaryRoute)

        // Emit explicit Strategy C (LOGICAL_ZOOM) route candidate for physical sub-cameras reachable via
        // parent CONTROL_ZOOM_RATIO when parent supports RAW or preview zoom switching.
        // Deduplication automatically keeps Strategy A > Strategy B > Strategy C unless Strategy C provides
        // verified RAW where Strategy B lacks child RAW (e.g. parent exposes RAW_SENSOR, child omits it).
        if (physicalId != null && opticalZoomRatio != null) {
            val zoomRaw = if (parentRawCap && bayerCalOk) matchingLogicalRaw else null
            val zoomRawReason = when {
                zoomRaw != null -> "logical_zoom_requires_runtime_optical_verification"
                !bayerCalOk -> bayerCalReason
                else -> "parent_raw_unsupported"
            }
            val parentPreview = selectPreviewSize(fallbackPreviewSizes.ifEmpty { ownPreviewSizes }, zoomRaw ?: raw) ?: preview
            routes.add(
                Route(
                    openId = openId,
                    physical = null,
                    c = c,
                    parent = parent,
                    raw = zoomRaw,
                    preview = parentPreview,
                    strategy = RoutingStrategy.LOGICAL_ZOOM,
                    targetPhysicalId = physicalId,
                    zoomRatio = opticalZoomRatio,
                    logicalRaw = zoomRaw,
                    openIndependently = false,
                    rawSupportReason = zoomRawReason,
                    requestKeyNames = reqKeys,
                    physicalRequestKeyNames = physReqKeys,
                    parentRequestKeyNames = parentReqKeys
                )
            )
        }
    }

    fun routeToSummaryJson(r: Route): JSONObject = JSONObject()
        .put("key", r.key)
        .put("label", r.name())
        .put("lensTitle", r.lensTitle)
        .put("strategy", r.strategy.wireName)
        .put("openId", r.openId)
        .put("physicalId", pack(r.physical))
        .put("targetPhysicalId", pack(r.targetPhysicalId))
        .put("openableIndependently", r.openIndependently)
        .put("zoomRatio", pack(r.zoomRatio))
        .put("focalMm", pack(r.focal))
        .put("equivMm", pack(r.equiv()))
        .put("raw", pack(r.effectiveRaw))
        .put("physicalRaw", pack(r.raw))
        .put("logicalRaw", pack(r.logicalRaw))
        .put("rawSupported", r.effectiveRaw != null)
        .put("rawSupportReason", r.rawSupportReason ?: JSONObject.NULL)
        .put("preview", r.preview.toString())
        .put("manual", r.manual())
        .put("manualFocus", r.focus())
        .put("kelvinWb", r.supportsKelvinViaGains)
        .put("cfa", cfaPatternName(r.c[C.SENSOR_INFO_COLOR_FILTER_ARRANGEMENT]))
        .put("hardwareLevel", hardwareLevelName(r.c[C.INFO_SUPPORTED_HARDWARE_LEVEL]))
        .put("syncMaxLatency", r.syncMaxLatency)
        .put("zoomRatioRange", pack(r.zoomRatioRange))
        .put("observedActivePhysicalId", observedActivePhysicalByRoute[r.key] ?: JSONObject.NULL)
        .put("activeStreamMode", routeActiveStreamMode[r.key] ?: JSONObject.NULL)
        .put("opticalRawVerified", routeOpticalRawVerified[r.key]?.let { it } ?: JSONObject.NULL)

    /**
     * Builds the standalone, privacy-safe Camera Compatibility Report JSON (works without taking
     * any photograph; excludes photos, GPS/location, device serials, Android IDs, and personal paths).
     */
    fun buildCompatibilityReportJson(
        displayedRoutes: List<Route> = opticalRoutes(routes),
        activeRouteKey: String? = null,
        zslStatusByRoute: Map<String, String> = emptyMap(),
        camera2Errors: List<String> = emptyList(),
        diagnosticsSummary: JSONObject? = null
    ): JSONObject {
        val displayedArr = JSONArray(displayedRoutes.map { r ->
            routeToSummaryJson(r)
                .put("selected", r.key == activeRouteKey)
                .put("zslStatus", zslStatusByRoute[r.key] ?: "not_tested")
        })
        val zslObj = JSONObject()
        for ((k, v) in zslStatusByRoute) zslObj.put(k, v)
        val activePhysObj = JSONObject()
        for ((k, v) in observedActivePhysicalByRoute) activePhysObj.put(k, v)

        return JSONObject()
            .put("reportType", "PureRAW-Camera-Compatibility-Report")
            .put("generatedUtc", CaptureLifecycleRecord.utcIso8601(System.currentTimeMillis()))
            .put("privacyNotice", "Contains Camera2 hardware capabilities and session telemetry only. Excludes photos, GPS/location, serial numbers, and personal identifiers.")
            .put(
                "device",
                JSONObject()
                    .put("manufacturer", Build.MANUFACTURER)
                    .put("model", Build.MODEL)
                    .put("androidRelease", Build.VERSION.RELEASE)
                    .put("androidSdkInt", Build.VERSION.SDK_INT)
                    .put("appVersion", BuildConfig.VERSION_NAME)
                    .put("appVersionCode", BuildConfig.VERSION_CODE)
            )
            .put("publicCameraIds", report.optJSONArray("publicIds") ?: JSONArray())
            .put("logicalPhysicalHierarchy", logicalHierarchy)
            .put("availableRawConfigurations", rawConfigurations)
            .put("discoveredRoutes", JSONArray(routes.map { routeToSummaryJson(it) }))
            .put("displayedLensOptions", displayedArr)
            .put("rejectedLenses", JSONArray(rejectedLenses.map { it.toJson() }))
            .put("sessionConfigurationAttempts", JSONArray(sessionAttempts.map { it.toJson() }))
            .put("zslCompatibilityByRoute", zslObj)
            .put("activePhysicalCameraByRoute", activePhysObj)
            .put("camera2Errors", JSONArray(camera2Errors))
            .put("events", events)
            .put("cameras", cameras)
            .apply {
                if (diagnosticsSummary != null) put("diagnosticsSummary", diagnosticsSummary)
            }
    }
}

internal fun routePriority(r: Route): Int =
    (if (r.effectiveRaw == null) 32 else 0) +
        (if (!r.manual()) 8 else 0) +
        when (r.strategy) {
            RoutingStrategy.DIRECT_PHYSICAL -> 0
            RoutingStrategy.LOGICAL_PHYSICAL -> 2
            RoutingStrategy.LOGICAL_ZOOM -> 4
        }

internal fun focalsCompatible(a: Route, b: Route): Boolean {
    val eqA = a.equiv()
    val eqB = b.equiv()
    if (eqA != null && eqB != null) {
        val diff = abs(eqA - eqB)
        val maxEq = max(eqA, eqB).coerceAtLeast(1.0)
        return diff <= 1.5 || (diff / maxEq) <= 0.06
    }
    val fA = a.focal
    val fB = b.focal
    if (fA != null && fB != null) {
        return abs(fA - fB) <= 0.15f
    }
    // Never treat an unknown-focal route as compatible with a known-focal route (prevents dropping aux lenses!).
    return eqA == null && eqB == null && fA == null && fB == null
}

internal fun sameOpticalLens(a: Route, b: Route, active: Map<String, String> = emptyMap()): Boolean {
    if (a.key == b.key) return true

    // Explicit target physical sensor match (e.g. Direct "3/", Logical-Physical "0/3", Logical-Zoom "0/z:3")
    val physA = a.targetPhysicalId
    val physB = b.targetPhysicalId
    if (physA != null && physB != null && physA == physB) return true
    if (physA != null && physB == null && a.strategy != RoutingStrategy.DIRECT_PHYSICAL &&
        b.strategy == RoutingStrategy.DIRECT_PHYSICAL && !b.isLogical && physA == b.openId
    ) return true
    if (physB != null && physA == null && b.strategy != RoutingStrategy.DIRECT_PHYSICAL &&
        a.strategy == RoutingStrategy.DIRECT_PHYSICAL && !a.isLogical && physB == a.openId
    ) return true

    // Same optical lens geometry (focal length + 35mm-equiv + pixel array) — e.g. logical "0/" 23mm vs "0/2" or "2/" 23mm
    val fA = a.focal
    val fB = b.focal
    val eqA = a.equiv()
    val eqB = b.equiv()
    if (fA != null && fB != null && abs(fA - fB) <= 0.05f &&
        eqA != null && eqB != null && abs(eqA - eqB) <= 0.5 &&
        a.c[C.SENSOR_INFO_PIXEL_ARRAY_SIZE] == b.c[C.SENSOR_INFO_PIXEL_ARRAY_SIZE]
    ) {
        return true
    }

    // Same 35mm-equivalent optical lens (within tight 3% / 0.8mm tolerance) on same logical parent
    // (e.g., Strategy C logical zoom vs Strategy B physical member for the same lens)
    if (a.openId == b.openId && eqA != null && eqB != null) {
        val diff = abs(eqA - eqB)
        if (diff <= 0.8 || diff / max(1.0, max(eqA, eqB)) <= 0.03) return true
    }

    // Runtime LOGICAL_MULTI_CAMERA_ACTIVE_PHYSICAL_ID match ONLY when focal lengths are proven compatible!
    // Prevents a 23mm logical camera that transiently reports activePhysicalId="4" (73mm) or "3" (15mm)
    // from deduplicating and removing the distinct 73mm or 15mm physical lens from the lens selector.
    if (focalsCompatible(a, b)) {
        val idA = a.targetPhysicalId
            ?: if (a.strategy == RoutingStrategy.DIRECT_PHYSICAL) (active[a.openId] ?: a.openId) else a.openId
        val idB = b.targetPhysicalId
            ?: if (b.strategy == RoutingStrategy.DIRECT_PHYSICAL) (active[b.openId] ?: b.openId) else b.openId
        if (idA == idB) return true
    }
    return false
}

internal fun opticalRoutes(candidates: List<Route>, active: Map<String, String> = emptyMap()): List<Route> {
    val chosen = mutableListOf<Route>()
    for (r in candidates.sortedBy { routePriority(it) }) {
        if (chosen.none { existing -> sameOpticalLens(r, existing, active) }) {
            chosen.add(r)
        }
    }
    return chosen.sortedBy { it.equiv() ?: 26.0 }
}

internal fun resolveVisibleRoutes(
    current: Route,
    all: List<Route>,
    active: Map<String, String> = emptyMap()
): List<Route> {
    val base = opticalRoutes(all, active).toMutableList()
    if (base.none { it.key == current.key }) {
        val alias = base.indexOfFirst { sameOpticalLens(it, current, active) }
        if (alias >= 0) base[alias] = current else base.add(current)
    }
    return base.sortedBy { it.equiv() ?: 26.0 }
}

internal fun extractSensorTelemetry(r: R): JSONObject {
    val out = JSONObject()
    runCatching { r[R.SENSOR_NOISE_PROFILE] }?.getOrNull()?.let { out.put(R.SENSOR_NOISE_PROFILE.name, pack(it)) }
    runCatching { r[R.SENSOR_GREEN_SPLIT] }?.getOrNull()?.let { out.put(R.SENSOR_GREEN_SPLIT.name, pack(it)) }
    val vendorKeys = setOf(
        "com.mediatek.3afeature.aeLuxIndex",
        "com.mediatek.3afeature.aeSensorGain",
        "com.mediatek.3afeature.aeIspGain",
        "com.mediatek.3afeature.awbCct",
        "com.mediatek.3afeature.awbColorTemperature"
    )
    runCatching {
        for (key in r.keys) {
            if (key.name in vendorKeys) {
                val value = runCatching { pack(r.get(key)) }.getOrNull()
                if (value != null && value !== JSONObject.NULL) {
                    out.put(key.name, value)
                }
            }
        }
    }
    return out
}

internal fun metadata(r: R): JSONObject {
    val result = JSONObject().put("frame", r.frameNumber)
    if (Build.VERSION.SDK_INT >= 36) result.put("temperatureK", pack(r[R.COLOR_CORRECTION_COLOR_TEMPERATURE]))
    val missing = JSONArray()
    for (k in listOf(
        R.SENSOR_TIMESTAMP, R.SENSOR_EXPOSURE_TIME, R.SENSOR_SENSITIVITY, R.SENSOR_FRAME_DURATION,
        R.CONTROL_POST_RAW_SENSITIVITY_BOOST, R.SENSOR_DYNAMIC_BLACK_LEVEL, R.SENSOR_DYNAMIC_WHITE_LEVEL,
        R.SENSOR_NOISE_PROFILE, R.SENSOR_GREEN_SPLIT,
        R.COLOR_CORRECTION_GAINS, R.COLOR_CORRECTION_TRANSFORM, R.STATISTICS_LENS_SHADING_CORRECTION_MAP,
        R.SCALER_CROP_REGION, R.CONTROL_AE_EXPOSURE_COMPENSATION, R.CONTROL_AE_LOCK, R.CONTROL_AWB_LOCK,
        R.LENS_APERTURE, R.LENS_FOCAL_LENGTH, R.LENS_FOCUS_DISTANCE, R.CONTROL_AE_MODE, R.CONTROL_AE_STATE,
        R.CONTROL_AWB_MODE, R.CONTROL_AWB_STATE, R.CONTROL_AF_MODE, R.CONTROL_AF_STATE, R.SENSOR_NEUTRAL_COLOR_POINT,
        R.LOGICAL_MULTI_CAMERA_ACTIVE_PHYSICAL_ID, R.SHADING_MODE, R.STATISTICS_LENS_SHADING_MAP_MODE
    )) {
        val value = runCatching { pack(r[k]) }.getOrElse { "read error" }
        if (value === JSONObject.NULL || value == "read error") missing.put(k.name)
        result.put(k.name, value)
    }
    val vendorTelemetry = extractSensorTelemetry(r)
    val itKeys = vendorTelemetry.keys()
    while (itKeys.hasNext()) {
        val k = itKeys.next()
        if (!result.has(k)) result.put(k, vendorTelemetry.get(k))
    }
    val white = r[R.SENSOR_DYNAMIC_WHITE_LEVEL]
    if (white != null && r[R.SENSOR_DYNAMIC_BLACK_LEVEL]?.any { it >= white || !it.isFinite() } == true)
        result.put("invalid", "dynamic levels overlap")
    val warnings = JSONArray()
    if ((r[R.SENSOR_EXPOSURE_TIME] ?: 1L) <= 0 || (r[R.SENSOR_SENSITIVITY] ?: 1) <= 0)
        warnings.put("Invalid exposure time or sensitivity")
    if (r[R.SENSOR_NEUTRAL_COLOR_POINT]?.any { !it.isFinite || it.toDouble() <= 0 } == true)
        warnings.put("Invalid as-shot neutral")
    if (r[R.STATISTICS_LENS_SHADING_MAP_MODE] == R.STATISTICS_LENS_SHADING_MAP_MODE_ON &&
        r[R.STATISTICS_LENS_SHADING_CORRECTION_MAP] == null
    ) warnings.put("Requested map missing")
    if (r[R.CONTROL_AE_STATE] == R.CONTROL_AE_STATE_SEARCHING ||
        r[R.CONTROL_AWB_STATE] == R.CONTROL_AWB_STATE_SEARCHING
    ) warnings.put("Auto controls still searching")
    return result.put("missingOrUnreadable", missing).put("warnings", warnings)
}
