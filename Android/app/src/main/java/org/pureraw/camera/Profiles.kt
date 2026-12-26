package org.pureraw.camera

import android.content.Context
import android.content.SharedPreferences
import org.json.JSONObject

internal val formats = listOf("RAW+JPEG", "RAW", "JPEG", "Fused DNG+JPEG", "Fused DNG", "RAW+Fused+JPEG")
internal val textures = listOf("Leica Organic", "Pure Unfiltered", "Low-Light Clean")
internal val textureDescriptions = listOf(
    "Pre-LUT 7×7 Oklab shadow chroma cleanup + restrained high-ISO shadow NR and subtle organic grain.",
    "0.0 noise reduction and unfiltered sensor texture for purist RAW inspection.",
    "Stronger chroma and mid-high ISO shadow luminance cleanup without artificial sharpening."
)
internal val strategies = listOf("Standard Auto", "Balanced RAW", "Highlight Priority")
internal val whiteNames = listOf(
    "Off", "Auto", "Incandescent", "Fluorescent", "Warm fluorescent",
    "Daylight", "Cloudy", "Twilight", "Shade"
)
internal val recipeLabels = listOf(
    "Contrast", "Saturation", "Warmth", "Shadows", "Highlights", "Sharpness", "Noise reduction", "Grain"
)

internal data class Look(
    val family: String,
    val title: String,
    val asset: String? = null,
    val detail: Float = .18f,
    val fine: Float = 0f,
    val edge: Float = 0f,
    val authenticWindow: Boolean = false,
    val filmicPolish: Boolean = false,
    val subtleGrain: Boolean = false,
    val isStreet: Boolean = false,
    val isG31Micro: Boolean = false,
    val isG6: Boolean = false,
    val isG6Classic: Boolean = false,
    val isG7: Boolean = false,
    val g7StyleId: Int = 0
) {
    val legacy get() = family == "Legacy"
    val isNativeLut get() = asset != null
    val isMonochrome get() = (legacy && title == "Monochrome") || (isG7 && g7StyleId == 3)
    val badge get() = when (family) {
        "G7" -> "G7"
        "G6" -> "G6"
        "G5", "G5A" -> "G5"
        "G4" -> "G4"
        "G3.1" -> "G3.1"
        "Legacy" -> "V1"
        else -> "RAW"
    }
    val displayName get() = when (family) {
        "G7" -> "G7 $title"
        "G6" -> "G6 $title"
        "G5" -> "G5 $title"
        "G5A" -> "G5A $title"
        "G4" -> "G4 $title"
        "Legacy" -> if (title == "Neutral") "Legacy Neutral" else title
        "Sensor" -> "Sensor Baseline"
        else -> title
    }
    val sectionTitle get() = when (family) {
        "G7" -> "PureRAW G7 (Adaptive Exp.)"
        "G6" -> "PureRAW G6 (Baseline)"
        "G5", "G5A" -> "Signature G5 (Legacy)"
        "G4" -> "Signature G4"
        "G3.1" -> "PureRAW G3.1"
        "Legacy" -> "Engine 1.0 (Legacy)"
        else -> "Technical"
    }
    val shortPrefix get() = title.take(4)

    fun flagsBitmask(): Int {
        var f = 0
        if (authenticWindow) f = f or 1
        if (filmicPolish) f = f or 2
        if (subtleGrain) f = f or 4
        if (isStreet) f = f or 8
        if (isG31Micro) f = f or 16
        if (isG6) f = f or 64
        if (isG6Classic) f = f or 128
        if (isG7) f = f or 256 or ((g7StyleId and 3) shl 9)
        return f
    }

    fun defaults(): FloatArray {
        if (!legacy) return FloatArray(8)
        return when (title) {
            "Authentic" -> floatArrayOf(.10f, -.08f, .06f, -.05f, .35f, .12f, .08f, .12f)
            "Monochrome" -> floatArrayOf(.18f, -1f, 0f, -.08f, .30f, .14f, .08f, .18f)
            else -> floatArrayOf(.02f, 0f, 0f, 0f, .18f, .05f, .05f, 0f)
        }
    }
}

// PureRAW G6 baselines (preserved unchanged) + Experimental G7 Adaptive Natural foundation + legacy profiles.
internal val looks = listOf(
    Look("G6", "Natural", detail = .20f, fine = .030f, isG6 = true),
    Look("G6", "Classic", detail = .26f, fine = .036f, isG6 = true, isG6Classic = true),
    Look("G7", "Natural (Exp.)", detail = .16f, fine = .024f, isG7 = true, g7StyleId = 0),
    Look("G5", "Street", "G5_Street.g5lut", detail = .25f, fine = .030f, authenticWindow = true, filmicPolish = true, isStreet = true),
    Look("G5A", "Authentic", "G5A_Authentic.g5lut", detail = .29f, fine = .042f, authenticWindow = true, filmicPolish = true),
    Look("G5A", "Natural", "G5A_Natural.g5lut", detail = .12f, fine = .022f),
    Look("G5A", "Cinema", "G5A_Cinema.g5lut", detail = .16f, fine = .014f, filmicPolish = true),
    Look("G4", "Authentic", "Authentic.g4lut", detail = .29f, fine = .042f, authenticWindow = true, filmicPolish = true),
    Look("G4", "Natural", "Natural.g4lut", detail = .12f, fine = .022f),
    Look("G4", "Cinema", "Cinema.g4lut", detail = .16f, fine = .014f, filmicPolish = true),
    Look("G3.1", "Documentary", "Documentary.g31", detail = .14f, subtleGrain = true, isG31Micro = true),
    Look("G3.1", "Classic", "Classic.g31", detail = .22f, edge = .16f, subtleGrain = true, isG31Micro = true),
    Look("G3.1", "Character", "Character.g31", detail = .18f, edge = .28f, subtleGrain = true, isG31Micro = true),
    Look("G3.1", "V2 Neutral", "Neutral.g31", detail = 0f),
    Look("Legacy", "Authentic"),
    Look("Legacy", "Neutral"),
    Look("Legacy", "Monochrome"),
    Look("Sensor", "Baseline", detail = 0f)
)

internal class Tables(private val context: Context) {
    private val cache = android.util.LruCache<String, ByteArray>(4)
    fun get(look: Look): ByteArray? = look.asset?.let { name ->
        cache.get(name) ?: context.assets.open("looks/$name").use { it.readBytes() }.also {
            require(it.size == 431244)
            cache.put(name, it)
        }
    }
}

internal data class Options(
    val format: Int,
    val profile: Int,
    val trim: Float,
    val texture: Int,
    val destination: Int,
    val recipe: FloatArray,
    val series: String? = null,
    val frame: Int = 0,
    val logJson: Boolean = true,
    val burstRecoveryEv: Float = 0f,
    val backend: Int = 0,
    val saveBurstFrames: Boolean = false,
    val useColorMatrix: Boolean = false,
    val superResScale: Float = 1.0f,
    val faceBoxes: FloatArray = FloatArray(0),
    val manualWb: Boolean = false,
    val manualNeutral: FloatArray = FloatArray(0)
) {
    val look get() = looks[profile.coerceIn(0, looks.lastIndex)]
    val captureFormat get() = CaptureFormat.entries[format.coerceIn(0, CaptureFormat.entries.lastIndex)]
    fun args(iso: Int, small: Boolean = false): FloatArray {
        val flags = look.flagsBitmask() or
            (if (useColorMatrix) 32 else 0) or
            (if (manualWb) 4096 else 0)
        val base = floatArrayOf(
            trim,
            when (texture) { 0 -> 1f; 1 -> 0f; else -> 2f },
            iso.toFloat(),
            look.edge,
            look.detail,
            if (look.legacy) 1f else 0f,
            *recipe,
            if (small) 5f else 1f,
            look.fine,
            flags.toFloat(),
            burstRecoveryEv,
            if (small) 1.0f else superResScale
        )
        val nFaces = if (small) 0 else (faceBoxes.size / 4).coerceIn(0, 4)
        val hasManualNeutral = manualNeutral.size == 3 &&
            manualNeutral.all { it.isFinite() && it > 1e-5f }
        if (nFaces == 0 && !hasManualNeutral) return base
        val out = FloatArray(if (hasManualNeutral) 39 else 36)
        base.copyInto(out, 0, 0, base.size)
        out[19] = nFaces.toFloat()
        for (i in 0 until nFaces * 4) {
            out[20 + i] = faceBoxes[i]
        }
        if (hasManualNeutral) {
            out[36] = manualNeutral[0]
            out[37] = manualNeutral[1]
            out[38] = manualNeutral[2]
        }
        return out
    }
    fun json() = JSONObject()
        .put("format", formats[format.coerceIn(0, formats.lastIndex)])
        .put("profile", look.displayName)
        .put("profileFamily", look.family)
        .put("trimEV", trim.toDouble())
        .put("texture", textures[texture.coerceIn(0, textures.lastIndex)])
        .put("backendRequested", ProcessingBackend.entries[backend.coerceIn(0, ProcessingBackend.entries.lastIndex)].shortLabel.lowercase())
        .put("colorCalibration", if (useColorMatrix) "ColorMatrix" else "Auto (DNG Consistency)")
        .put("superResScale", superResScale.toDouble())
        .put("detectedFaceCount", (faceBoxes.size / 4).coerceIn(0, 4))
        .put("manualWb", manualWb)
        .put("recipe", if (look.legacy) JSONObject(recipeLabels.zip(recipe.toList()).toMap()) else JSONObject.NULL)
        .put("series", series)
        .put("frame", frame)
}

internal class Prefs(val prefs: SharedPreferences) {
    operator fun get(key: String) = prefs.getInt(key, 0)
    operator fun set(key: String, value: Int) { prefs.edit().putInt(key, value).apply() }

    fun getInt(key: String, default: Int) = prefs.getInt(key, default)
    fun getBoolean(key: String, default: Boolean) = prefs.getBoolean(key, default)
    fun setBoolean(key: String, value: Boolean) { prefs.edit().putBoolean(key, value).apply() }

    var previewPipeline: PreviewPipelineMode
        get() = PreviewPipelineMode.entries[prefs.getInt("preview", 1).coerceIn(0, 1)]
        set(value) { prefs.edit().putInt("preview", value.ordinal).apply() }

    var captureFormat: CaptureFormat
        get() = CaptureFormat.entries[prefs.getInt("format", 0).coerceIn(0, CaptureFormat.entries.lastIndex)]
        set(value) { prefs.edit().putInt("format", value.ordinal).apply() }

    var destination: StorageDestination
        get() = StorageDestination.entries[prefs.getInt("destination", 0).coerceIn(0, StorageDestination.entries.lastIndex)]
        set(value) { prefs.edit().putInt("destination", value.ordinal).apply() }

    var selfTimer: SelfTimerOption
        get() = SelfTimerOption.entries[prefs.getInt("timer", 0).coerceIn(0, SelfTimerOption.entries.lastIndex)]
        set(value) { prefs.edit().putInt("timer", value.ordinal).apply() }

    var compositionGuide: CompositionGuide
        get() = CompositionGuide.entries[prefs.getInt("guide", 0).coerceIn(0, CompositionGuide.entries.lastIndex)]
        set(value) { prefs.edit().putInt("guide", value.ordinal).apply() }

    var histogramMode: HistogramMode
        get() = HistogramMode.entries[prefs.getInt("hist", 0).coerceIn(0, HistogramMode.entries.lastIndex)]
        set(value) { prefs.edit().putInt("hist", value.ordinal).apply() }

    var peakingColor: PeakingColor
        get() = PeakingColor.entries[prefs.getInt("peak", 0).coerceIn(0, PeakingColor.entries.lastIndex)]
        set(value) { prefs.edit().putInt("peak", value.ordinal).apply() }

    var peakingSensitivity: Int
        get() = prefs.getInt("sensitivity", 5).coerceIn(1, 10)
        set(value) { prefs.edit().putInt("sensitivity", value.coerceIn(1, 10)).apply() }

    var zebraThreshold: ZebraThreshold
        get() = ZebraThreshold.entries[prefs.getInt("zebra", 0).coerceIn(0, ZebraThreshold.entries.lastIndex)]
        set(value) { prefs.edit().putInt("zebra", value.ordinal).apply() }

    var shadowWarning: Boolean
        get() = prefs.getInt("shadow", 0) == 1
        set(value) { prefs.edit().putInt("shadow", if (value) 1 else 0).apply() }

    var electronicLevel: Boolean
        get() = prefs.getInt("level", 0) == 1
        set(value) { prefs.edit().putInt("level", if (value) 1 else 0).apply() }

    var exposureStrategy: ExposureStrategy
        get() = ExposureStrategy.entries[prefs.getInt("strategy", 0).coerceIn(0, ExposureStrategy.entries.lastIndex)]
        set(value) { prefs.edit().putInt("strategy", value.ordinal).apply() }

    var computationalMode: ComputationalMode
        get() = ComputationalMode.entries[prefs.getInt("compMode", ComputationalMode.AUTO_BURST.ordinal).coerceIn(0, ComputationalMode.entries.lastIndex)]
        set(value) { prefs.edit().putInt("compMode", value.ordinal).apply() }

    var burstFrameCount: BurstFrameCount
        get() = BurstFrameCount.entries[prefs.getInt("burstFrames", BurstFrameCount.AUTO.ordinal).coerceIn(0, BurstFrameCount.entries.lastIndex)]
        set(value) { prefs.edit().putInt("burstFrames", value.ordinal).apply() }

    var zslEnabled: Boolean
        get() = prefs.getInt("zslBetaEnabled", 0) == 1
        set(value) { prefs.edit().putInt("zslBetaEnabled", if (value) 1 else 0).apply() }

    var processingBackend: ProcessingBackend
        get() = ProcessingBackend.entries[prefs.getInt("computeBackend", ProcessingBackend.AUTO.ordinal).coerceIn(0, ProcessingBackend.entries.lastIndex)]
        set(value) { prefs.edit().putInt("computeBackend", value.ordinal).apply() }

    var saveBurstFrames: Boolean
        get() = prefs.getInt("saveBurstFrames", 0) == 1
        set(value) { prefs.edit().putInt("saveBurstFrames", if (value) 1 else 0).apply() }

    var useColorMatrix: Boolean
        get() = prefs.getInt("useColorMatrix", 0) == 1
        set(value) { prefs.edit().putInt("useColorMatrix", if (value) 1 else 0).apply() }

    var superResZoom: SuperResZoom
        get() = SuperResZoom.entries[prefs.getInt("superResZoom", SuperResZoom.OFF.ordinal).coerceIn(0, SuperResZoom.entries.lastIndex)]
        set(value) { prefs.edit().putInt("superResZoom", value.ordinal).apply() }

    var autoIsoLimit: AutoIsoLimit
        get() = AutoIsoLimit.entries[
            prefs.getInt("autoIsoLimit", AutoIsoLimit.ISO_3200.ordinal).coerceIn(0, AutoIsoLimit.entries.lastIndex)
        ]
        set(value) { prefs.edit().putInt("autoIsoLimit", value.ordinal).apply() }

    var autoMinShutter: AutoMinShutter
        get() = AutoMinShutter.entries[
            prefs.getInt("autoMinShutter", AutoMinShutter.AUTO.ordinal).coerceIn(0, AutoMinShutter.entries.lastIndex)
        ]
        set(value) { prefs.edit().putInt("autoMinShutter", value.ordinal).apply() }

    fun autoExposureLimits() = AutoExposureLimits(autoIsoLimit, autoMinShutter)

    var hapticsEnabled: Boolean
        get() = prefs.getInt("noHaptics", 0) == 0
        set(value) { prefs.edit().putInt("noHaptics", if (value) 0 else 1).apply() }

    var hardwareShutterEnabled: Boolean
        get() = prefs.getInt("noKeys", 0) == 0
        set(value) { prefs.edit().putInt("noKeys", if (value) 0 else 1).apply() }

    var hideStatusBar: Boolean
        get() = prefs.getInt("hide", 0) == 1
        set(value) { prefs.edit().putInt("hide", if (value) 1 else 0).apply() }

    var logCaptureJson: Boolean
        get() = prefs.getInt("noLogJson", 0) == 0
        set(value) { prefs.edit().putInt("noLogJson", if (value) 0 else 1).apply() }

    var profileIndex: Int
        get() {
            if (prefs.getInt("profileSchemaV", 0) < 2) {
                prefs.edit().putInt("profileSchemaV", 2).putInt("profile", 0).apply()
                return 0
            }
            return prefs.getInt("profile", 0).coerceIn(0, looks.lastIndex)
        }
        set(value) {
            prefs.edit().putInt("profileSchemaV", 2).putInt("profile", value.coerceIn(0, looks.lastIndex)).apply()
        }

    var textureIndex: Int
        get() = prefs.getInt("texture", 0).coerceIn(0, textures.lastIndex)
        set(value) { prefs.edit().putInt("texture", value.coerceIn(0, textures.lastIndex)).apply() }

    fun trimSteps(profile: Int = profileIndex): Int = prefs.getInt("trim.$profile", 0).coerceIn(-40, 40)
    fun setTrimSteps(profile: Int, steps: Int) {
        prefs.edit().putInt("trim.$profile", steps.coerceIn(-40, 40)).apply()
    }

    fun options(profile: Int = profileIndex): Options {
        val safeProfile = profile.coerceIn(0, looks.lastIndex)
        val look = looks[safeProfile]
        val recipe = look.defaults()
        if (look.legacy) {
            for (i in recipe.indices) {
                recipe[i] = prefs.getFloat("recipe.$safeProfile.$i", recipe[i])
            }
        }
        return Options(
            format = captureFormat.ordinal,
            profile = safeProfile,
            trim = trimSteps(safeProfile) / 20f,
            texture = textureIndex,
            destination = destination.ordinal,
            recipe = recipe,
            logJson = logCaptureJson,
            backend = processingBackend.ordinal,
            saveBurstFrames = saveBurstFrames,
            useColorMatrix = useColorMatrix,
            superResScale = superResZoom.scale
        )
    }

    fun resetProfile(profile: Int = profileIndex) {
        val edit = prefs.edit().remove("trim.$profile")
        for (i in recipeLabels.indices) edit.remove("recipe.$profile.$i")
        edit.apply()
    }
}
