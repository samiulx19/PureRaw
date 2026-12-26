package org.pureraw.camera

import android.graphics.ImageFormat
import android.graphics.SurfaceTexture
import android.hardware.camera2.CameraCharacteristics as C
import android.hardware.camera2.CameraManager
import android.hardware.camera2.CaptureRequest as Q
import android.hardware.camera2.CaptureResult as R
import android.hardware.camera2.params.*
import android.os.Build
import android.util.Log
import android.util.Range
import android.util.Size
import org.json.JSONArray
import org.json.JSONObject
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

internal data class Route(
    val openId: String,
    val physical: String?,
    val c: C,
    val parent: C,
    val raw: Size?,
    val preview: Size
) {
    val key get() = "$openId/${physical.orEmpty()}"
    val focal get() = c[C.LENS_INFO_AVAILABLE_FOCAL_LENGTHS]?.singleOrNull()
    val isLogical: Boolean
        get() = C.REQUEST_AVAILABLE_CAPABILITIES_LOGICAL_MULTI_CAMERA in
            (c[C.REQUEST_AVAILABLE_CAPABILITIES] ?: intArrayOf())
    val sensorOrientation get() = c[C.SENSOR_ORIENTATION] ?: 90
    val aperture get() = c[C.LENS_INFO_AVAILABLE_APERTURES]?.firstOrNull()

    fun equiv(mm: Float? = focal): Double? {
        val size = c[C.SENSOR_INFO_PHYSICAL_SIZE] ?: return null
        val pixels = c[C.SENSOR_INFO_PIXEL_ARRAY_SIZE] ?: return null
        val area = c[C.SENSOR_INFO_ACTIVE_ARRAY_SIZE] ?: return null
        return equivalent(
            mm?.toDouble() ?: return null,
            size.width.toDouble() * area.width() / pixels.width,
            size.height.toDouble() * area.height() / pixels.height
        )
    }

    fun name(mm: Float? = focal): String = equiv(mm)?.let { "${it.roundToInt()}mm" }
        ?: mm?.let { "%.1fmm".format(it) } ?: "Auto"

    val lensTitle: String
        get() {
            val eq = equiv() ?: return name()
            return when {
                eq < 20.0 -> "Ultra Wide"
                eq < 36.0 -> "Wide"
                else -> "Telephoto"
            }
        }

    val evStep get() = parent[C.CONTROL_AE_COMPENSATION_STEP]?.toDouble()?.takeIf { it.isFinite() && it > 0 } ?: 0.0
    val evRange: Range<Int>? get() = parent[C.CONTROL_AE_COMPENSATION_RANGE]?.takeIf { evStep > 0 && it.upper > it.lower }
    val evAdjustmentRange: AdjustmentRange?
        get() = evRange?.let { r ->
            val lo = r.lower * evStep
            val hi = r.upper * evStep
            if (lo < hi) AdjustmentRange(lo, hi) else null
        }

    val isoRange: Range<Int>? get() = c[C.SENSOR_INFO_SENSITIVITY_RANGE]
    val exposureRangeNs: Range<Long>? get() = c[C.SENSOR_INFO_EXPOSURE_TIME_RANGE]
    val postRawBoostRange: Range<Int>? get() = c[C.CONTROL_POST_RAW_SENSITIVITY_BOOST_RANGE]
    val supportsPostRawBoostControl: Boolean
        get() = physical == null &&
            postRawBoostRange != null &&
            c.availableCaptureRequestKeys.any { it.name == Q.CONTROL_POST_RAW_SENSITIVITY_BOOST.name }
    val syncMaxLatency: Int get() = c[C.SYNC_MAX_LATENCY] ?: C.SYNC_MAX_LATENCY_UNKNOWN
    val minFocusDistance: Float get() = c[C.LENS_INFO_MINIMUM_FOCUS_DISTANCE] ?: 0f

    val isoAdjustmentRange: AdjustmentRange?
        get() = isoRange?.takeIf { it.lower > 0 && it.upper > it.lower }?.let {
            AdjustmentRange(it.lower.toDouble(), it.upper.toDouble())
        }

    val shutterAdjustmentRange: AdjustmentRange?
        get() = exposureRangeNs?.takeIf { it.lower > 0L && it.upper > it.lower }?.let {
            AdjustmentRange(it.lower / 1e9, it.upper / 1e9)
        }

    private fun hasRequestKey(name: String): Boolean {
        return if (physical == null) {
            c.availableCaptureRequestKeys.any { it.name == name }
        } else {
            // Physical substreams can only receive per-physical keys explicitly advertised on parent/child.
            val physKeys = parent.availablePhysicalCameraRequestKeys.orEmpty()
            physKeys.any { it.name == name }
        }
    }

    val colorCalibration: SensorColorCalibration? by lazy {
        SensorColorCalibration.fromCharacteristics(key, c)
    }

    val supportsCctApi36: Boolean
        get() = Build.VERSION.SDK_INT >= 36 && physical == null &&
            c[C.CONTROL_AWB_AVAILABLE_MODES]?.contains(C.CONTROL_AWB_MODE_OFF) == true &&
            c[C.COLOR_CORRECTION_AVAILABLE_MODES]?.contains(C.COLOR_CORRECTION_MODE_CCT) == true &&
            c.availableCaptureRequestKeys.any { it.name == Q.COLOR_CORRECTION_COLOR_TEMPERATURE.name } &&
            c[C.COLOR_CORRECTION_COLOR_TEMPERATURE_RANGE] != null

    val supportsKelvinViaGains: Boolean
        get() {
            if (physical != null) return false
            if (c[C.CONTROL_AWB_AVAILABLE_MODES]?.contains(C.CONTROL_AWB_MODE_OFF) != true) return false
            if (Build.VERSION.SDK_INT >= 36) {
                val modes = c[C.COLOR_CORRECTION_AVAILABLE_MODES]
                if (modes != null && C.COLOR_CORRECTION_MODE_TRANSFORM_MATRIX !in modes) return false
            }
            val keys = c.availableCaptureRequestKeys
            val hasReqKeys = keys.any { it.name == Q.COLOR_CORRECTION_MODE.name } &&
                keys.any { it.name == Q.COLOR_CORRECTION_GAINS.name } &&
                keys.any { it.name == Q.COLOR_CORRECTION_TRANSFORM.name }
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
            .filter { it in 1..8 && (physical == null || c[C.CONTROL_AWB_AVAILABLE_MODES]?.contains(it) == true) }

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
            if (physical != null) return false
            val maxFaces = c[C.STATISTICS_INFO_MAX_FACE_COUNT] ?: 0
            if (maxFaces <= 0) return false
            val modes = c[C.STATISTICS_INFO_AVAILABLE_FACE_DETECT_MODES] ?: intArrayOf()
            val hasSimpleOrFull = C.STATISTICS_FACE_DETECT_MODE_SIMPLE in modes ||
                C.STATISTICS_FACE_DETECT_MODE_FULL in modes
            return hasSimpleOrFull &&
                c.availableCaptureRequestKeys.any { it.name == Q.STATISTICS_FACE_DETECT_MODE.name }
        }

    val label = listOfNotNull(openId, physical).joinToString(" → ") +
        "   " + (c[C.LENS_INFO_AVAILABLE_FOCAL_LENGTHS]?.joinToString("/") ?: "?") +
        " mm" + if (raw == null) "   preview" else "   RAW"

    fun manual(): Boolean {
        val caps = c[C.REQUEST_AVAILABLE_CAPABILITIES] ?: return false
        if (C.REQUEST_AVAILABLE_CAPABILITIES_MANUAL_SENSOR !in caps) return false
        if (exposureRangeNs == null || isoRange == null) return false
        if (c[C.CONTROL_AE_AVAILABLE_MODES]?.contains(Q.CONTROL_AE_MODE_OFF) != true) return false
        return listOf("android.sensor.exposureTime", "android.sensor.sensitivity", "android.sensor.frameDuration")
            .all { hasRequestKey(it) }
    }

    fun focus(): Boolean =
        minFocusDistance > 0f &&
            c[C.CONTROL_AF_AVAILABLE_MODES]?.contains(Q.CONTROL_AF_MODE_OFF) == true &&
            hasRequestKey("android.lens.focusDistance")
}

internal class Survey {
    val routes = mutableListOf<Route>()
    private val cameras = JSONArray()
    private val events = JSONArray()
    val report = JSONObject().put("model", Build.MODEL).put("brand", Build.MANUFACTURER)
        .put("api", Build.VERSION.SDK_INT).put("os", Build.VERSION.RELEASE)
        .put("version", BuildConfig.VERSION_NAME).put("engine", "PureRAW-CPU-5")
        .put("cameras", cameras).put("events", events)
        .put("scope", "Advertised public IDs only. Opening and stream configuration tested on selection.")

    fun log(message: String) {
        if (events.length() >= 96) events.remove(0)
        events.put(message)
    }

    fun discover(manager: CameraManager) {
        val ids = manager.cameraIdList
        report.put("publicIds", pack(ids))
        for (id in ids) {
            var c: C? = null
            var lastErr: Throwable? = null
            for (attempt in 0..1) {
                val res = runCatching { manager.getCameraCharacteristics(id) }
                if (res.isSuccess) {
                    c = res.getOrNull()
                    if (attempt > 0) log("Camera $id recovered on discovery retry")
                    break
                }
                lastErr = res.exceptionOrNull()
                if (attempt == 0) runCatching { Thread.sleep(60L) }
            }
            if (c == null) {
                log("Camera $id unavailable: ${lastErr?.message}")
                continue
            }
            runCatching { inspect(id, null, c, c) }
                .onFailure { log("Camera $id inspect failed: ${it.message}") }
            for (child in c.physicalCameraIds.sorted()) {
                var childChars: C? = null
                var childErr: Throwable? = null
                for (attempt in 0..1) {
                    val res = runCatching { manager.getCameraCharacteristics(child) }
                    if (res.isSuccess) {
                        childChars = res.getOrNull()
                        break
                    }
                    childErr = res.exceptionOrNull()
                    if (attempt == 0) runCatching { Thread.sleep(40L) }
                }
                if (childChars != null) {
                    runCatching { inspect(id, child, childChars, c) }
                        .onFailure { log("Physical $id/$child inspect failed: ${it.message}") }
                } else {
                    log("Physical $id/$child unavailable: ${childErr?.message}")
                }
            }
        }
        routes.sortBy { routePriority(it) }
        val visible = opticalRoutes(routes)
        val sharedLogical = visible.map { it.openId }.distinct().size < visible.size
        report.put("opticalRouteSummary", JSONArray(visible.map { r ->
            val zoom = if (Build.VERSION.SDK_INT >= 30) r.parent[C.CONTROL_ZOOM_RATIO_RANGE]?.toString() else null
            JSONObject()
                .put("key", r.key)
                .put("openId", r.openId)
                .put("physicalId", pack(r.physical))
                .put("equivMm", pack(r.equiv()))
                .put("raw", pack(r.raw))
                .put("manual", r.manual())
                .put("zoomRatioRange", pack(zoom))
        }))
        report.put("opticalRoutesShareLogicalOpenId", sharedLogical)
        val summary = visible.joinToString("; ") { r ->
            val zoom = if (Build.VERSION.SDK_INT >= 30) r.parent[C.CONTROL_ZOOM_RATIO_RANGE]?.toString() ?: "-" else "-"
            "${r.key}(${r.name()}, raw=${r.raw}, manual=${r.manual()}, zoom=$zoom)"
        }
        val msg = "Optical routes (sharedLogical=$sharedLogical): $summary"
        log(msg)
        runCatching { Log.i("PureRAW-Camera", msg) }
    }

    private fun inspect(id: String, physical: String?, c: C, parent: C) {
        val o = JSONObject().put("openId", id).put("physicalId", pack(physical))
            .put("physicalIds", JSONArray(c.physicalCameraIds.toList()))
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
        if (Build.VERSION.SDK_INT >= 30) {
            o.put("zoomRatioRange", runCatching { pack(c[C.CONTROL_ZOOM_RATIO_RANGE]) }.getOrElse { "read error" })
        }
        o.put(
            "logicalSyncType",
            runCatching { pack(c[C.LOGICAL_MULTI_CAMERA_SENSOR_SYNC_TYPE]) }.getOrElse { "read error" }
        )
        if (Build.VERSION.SDK_INT >= 36) {
            o.put("temperatureRangeK", pack(c[C.COLOR_CORRECTION_COLOR_TEMPERATURE_RANGE]))
            o.put("colourModes", pack(c[C.COLOR_CORRECTION_AVAILABLE_MODES]))
        }
        val caps = c[C.REQUEST_AVAILABLE_CAPABILITIES] ?: intArrayOf()
        val rawCap = C.REQUEST_AVAILABLE_CAPABILITIES_RAW in caps
        o.put("RAW", rawCap).put("MANUAL_SENSOR", C.REQUEST_AVAILABLE_CAPABILITIES_MANUAL_SENSOR in caps)
            .put("logical", C.REQUEST_AVAILABLE_CAPABILITIES_LOGICAL_MULTI_CAMERA in caps)
            .put("requestKeys", JSONArray(c.availableCaptureRequestKeys.map { it.name }))
            .put("resultKeys", JSONArray(c.availableCaptureResultKeys.map { it.name }))
            .put("physicalRequestKeys", JSONArray(c.availablePhysicalCameraRequestKeys.orEmpty().map { it.name }))
        val map = c[C.SCALER_STREAM_CONFIGURATION_MAP] ?: run { o.put("streams", JSONObject.NULL); return }
        val streams = JSONObject()
        o.put("streams", streams)
        val fmts = mapOf(
            ImageFormat.RAW_SENSOR to "RAW_SENSOR", ImageFormat.RAW10 to "RAW10",
            ImageFormat.RAW12 to "RAW12", ImageFormat.RAW_PRIVATE to "RAW_PRIVATE"
        )
        for (fmt in (fmts.keys + map.outputFormats.toList())) {
            val info = JSONObject().put("advertised", fmt in map.outputFormats)
            streams.put(fmts[fmt] ?: fmt.toString(), info)
            runCatching {
                info.put("regular", pack(map.getOutputSizes(fmt)))
                info.put("highResolution", pack(map.getHighResolutionOutputSizes(fmt)))
            }.onFailure { info.put("error", it.javaClass.simpleName) }
        }
        val rawSizes = map.getOutputSizes(ImageFormat.RAW_SENSOR).orEmpty()
        val warnings = JSONArray()
        if (rawCap) {
            for (key in listOf(
                C.SENSOR_INFO_COLOR_FILTER_ARRANGEMENT, C.SENSOR_BLACK_LEVEL_PATTERN,
                C.SENSOR_INFO_WHITE_LEVEL, C.SENSOR_REFERENCE_ILLUMINANT1, C.SENSOR_COLOR_TRANSFORM1,
                C.SENSOR_FORWARD_MATRIX1, C.SENSOR_CALIBRATION_TRANSFORM1
            )) {
                if (o.isNull(key.name)) warnings.put("RAW metadata missing: ${key.name}")
            }
            if ((c[C.SENSOR_INFO_COLOR_FILTER_ARRANGEMENT] ?: -1) !in 0..3)
                warnings.put("Neutral renderer requires a recognized RGB Bayer layout")
            if (rawSizes.isNotEmpty() && rawSizes.none { it.width.toLong() * it.height <= 16500000L })
                warnings.put("RAW exceeds the 16.5 MP budget")
        }
        o.put("warnings", warnings)
        if (rawCap != rawSizes.isNotEmpty()) o.put("rawWarning", "RAW capability and regular sizes disagree")
        val previewSizes = map.getOutputSizes(SurfaceTexture::class.java).orEmpty()
        o.put("texture", pack(previewSizes))
        if (c[C.LENS_FACING] != C.LENS_FACING_BACK || c[C.SENSOR_ORIENTATION] == null) return
        val raw = rawSizes.filter { rawCap && it.width.toLong() * it.height <= 16_500_000 }
            .maxByOrNull { it.width * it.height }
        val aspect = raw?.let { it.width.toDouble() / it.height } ?: (4.0 / 3.0)
        // Prefer 1080p-class preview matching sensor aspect ratio (e.g. 1440x1080 for 4:3, matching iOS PreviewSize.fit).
        val preview = previewSizes.filter { it.width <= 1920 && it.height <= 1080 }
            .minByOrNull {
                kotlin.math.abs(it.width.toDouble() / it.height - aspect) * 10000 +
                    kotlin.math.abs(it.width - 1440)
            } ?: previewSizes.minByOrNull { it.width * it.height } ?: return
        val route = Route(id, physical, c, parent, raw, preview)
        o.put("diagonalEquivalentMm", pack(route.equiv()))
        o.put("candidate", route.label).put("selectedRaw", pack(raw)).put("preview", preview.toString())
        routes.add(route)
    }
}

internal fun routePriority(r: Route): Int =
    (if (r.raw == null) 8 else 0) +
        (if (!r.manual()) 4 else 0) +
        (if (r.physical != null) 2 else 0)

internal fun focalsCompatible(a: Route, b: Route): Boolean {
    val eqA = a.equiv()
    val eqB = b.equiv()
    if (eqA != null && eqB != null) {
        val diff = kotlin.math.abs(eqA - eqB)
        val maxEq = kotlin.math.max(eqA, eqB).coerceAtLeast(1.0)
        return diff <= 1.5 || (diff / maxEq) <= 0.06
    }
    val fA = a.focal
    val fB = b.focal
    if (fA != null && fB != null) {
        return kotlin.math.abs(fA - fB) <= 0.15f
    }
    return true
}

internal fun sameOpticalLens(a: Route, b: Route, active: Map<String, String> = emptyMap()): Boolean {
    if (a.key == b.key) return true
    // Static physical sensor identity match (never collapses distinct focal lengths):
    if (a.physical != null && b.physical != null && a.physical == b.physical) return true
    if (a.physical != null && b.physical == null && !b.isLogical && a.physical == b.openId) return true
    if (b.physical != null && a.physical == null && !a.isLogical && b.physical == a.openId) return true

    // Same optical lens geometry & pixel array (e.g. logical 0/ 23mm vs standalone 2/ 23mm):
    val fA = a.focal
    val fB = b.focal
    val eqA = a.equiv()
    val eqB = b.equiv()
    if (fA != null && fB != null && kotlin.math.abs(fA - fB) <= 0.05f &&
        eqA != null && eqB != null && kotlin.math.abs(eqA - eqB) <= 0.5 &&
        a.c[C.SENSOR_INFO_PIXEL_ARRAY_SIZE] == b.c[C.SENSOR_INFO_PIXEL_ARRAY_SIZE]
    ) {
        return true
    }

    // Runtime LOGICAL_MULTI_CAMERA_ACTIVE_PHYSICAL_ID match ONLY when focal lengths are compatible!
    // Prevents a 23mm logical camera that transiently reports activePhysicalId="4" (73mm) or "3" (15mm)
    // from deduplicating and removing the distinct 73mm or 15mm physical lens from the lens selector.
    if (focalsCompatible(a, b)) {
        val idA = a.physical ?: active[a.openId] ?: a.openId
        val idB = b.physical ?: active[b.openId] ?: b.openId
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
