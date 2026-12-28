package org.pureraw.camera

import android.content.ContentValues
import android.content.Context
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.hardware.camera2.CameraCharacteristics
import android.hardware.camera2.CaptureResult
import android.hardware.camera2.DngCreator
import android.media.Image
import android.net.Uri
import android.os.SystemClock
import android.provider.MediaStore
import android.util.Size
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.io.FileOutputStream
import java.nio.ByteBuffer
import java.util.UUID
import java.util.concurrent.locks.ReentrantLock
import java.util.zip.ZipEntry
import java.util.zip.ZipOutputStream
import kotlin.math.roundToInt

internal object Native {
    init { System.loadLibrary("neutral") }
    val renderLock = ReentrantLock()
    external fun setVulkanCacheDir(cacheDir: String)
    external fun probeVulkan(): String
    external fun process(input: String, output: String, verify: Boolean, table: ByteArray? = null, settings: FloatArray? = null): String
    external fun processBurst(
        input: String,
        output: String,
        table: ByteArray? = null,
        settings: FloatArray? = null,
        altBuffers: Array<ByteBuffer>,
        altMeta: FloatArray
    ): String
    external fun processBurstV2(
        input: String,
        output: String,
        fusedDngOut: String,
        backendMode: Int,
        table: ByteArray? = null,
        settings: FloatArray? = null,
        altBuffers: Array<ByteBuffer>,
        altMeta: FloatArray
    ): String
    external fun sharpness(directBuf: ByteBuffer, width: Int, height: Int, rowStrideBytes: Int): Double
    external fun monitor(pixels: IntArray, width: Int, table: ByteArray?, settings: FloatArray)
    external fun cancel(value: Boolean)
}

internal data class BurstFrameData(
    val buffer: ByteBuffer,
    val width: Int,
    val height: Int,
    val rowStrideBytes: Int,
    val exposureNs: Long,
    val effectiveIso: Int,
    val black: FloatArray,
    val white: Float,
    val noiseS: Float,
    val timestampNs: Long,
    var relGain: Float = 1f,
    var isShortBracket: Boolean = false,
    val activePhysicalId: String? = null
)

internal data class ExifMeta(
    val captureTimeMs: Long,
    val iso: Int?,
    val exposureNs: Long?,
    val aperture: Float?,
    val focalLengthMm: Float?,
    val focalLength35mm: Int?
)

internal data class CaptureRecord(
    val id: String,
    val folder: File,
    val timestampMs: Long,
    val hasDng: Boolean,
    val hasFusedDng: Boolean = false,
    val hasJpeg: Boolean,
    val hasPreview: Boolean,
    val hasProvisional: Boolean = false,
    val isPending: Boolean = false,
    val failedError: String? = null,
    val imported: Boolean,
    val lensLabel: String,
    val iso: Int?,
    val exposureNs: Long?,
    val aperture: Float?,
    val focalMm: Float?,
    val kelvin: Int?,
    val formatLabel: String,
    val badgeText: String,
    val profileName: String?,
    val profilePrefix: String?,
    val engineLabel: String?,
    val backendUsed: String? = null,
    val width: Int,
    val height: Int,
    val renderMs: Long?,
    val burstRecoveryEv: Float = 0f
) {
    val primaryImageFile: File?
        get() = listOf("PureRAW.jpg", "provisional.jpg", "preview.jpg").map { File(folder, it) }.firstOrNull { it.isFile }
    val dngFile: File? get() = File(folder, "original.dng").takeIf { it.isFile }
    val fusedDngFile: File? get() = File(folder, "fused.dng").takeIf { it.isFile }
    val jpegFile: File? get() = File(folder, "PureRAW.jpg").takeIf { it.isFile }
    val provisionalFile: File? get() = File(folder, "provisional.jpg").takeIf { it.isFile }
    val previewFile: File? get() = File(folder, "preview.jpg").takeIf { it.isFile }
    val hasBoth: Boolean get() = hasDng && hasJpeg
    val hasDevelopSource: Boolean get() = hasFusedDng || hasDng
}

internal data class FinishOutcome(
    val statusMessage: String,
    val renderMs: Long?,
    val reviewBitmap: Bitmap?,
    val jpegRendered: Boolean,
    val fallbackReason: String? = null,
    val backendUsed: String? = null,
    val storageResult: String = "saved_local",
    val storagePublishMs: Long? = null
)

internal fun decodeSampledBitmap(file: File, maxDim: Int): Bitmap? {
    if (!file.isFile) return null
    val opts = BitmapFactory.Options().apply { inJustDecodeBounds = true }
    BitmapFactory.decodeFile(file.path, opts)
    if (opts.outWidth <= 0 || opts.outHeight <= 0) return null
    opts.inJustDecodeBounds = false
    opts.inSampleSize = 1
    while (maxOf(opts.outWidth, opts.outHeight) > maxDim * opts.inSampleSize && opts.inSampleSize > 0) {
        opts.inSampleSize *= 2
    }
    return BitmapFactory.decodeFile(file.path, opts)
}

internal class Storage(private val context: Context, val tables: Tables) {
    val base = File(context.filesDir, "captures")
    private val cache = context.cacheDir

    init {
        runCatching { Native.setVulkanCacheDir(cache.path) }
    }

    fun list(): List<File> = base.listFiles().orEmpty().filter {
        it.isDirectory && !it.name.startsWith(".") &&
            (File(it, "original.dng").isFile || File(it, "fused.dng").isFile || File(it, "PureRAW.jpg").isFile)
    }.sortedByDescending { it.name }

    fun loadRecord(folder: File): CaptureRecord {
        val hasDng = File(folder, "original.dng").isFile
        val hasFusedDng = File(folder, "fused.dng").isFile
        val hasJpeg = File(folder, "PureRAW.jpg").isFile
        val hasPreview = File(folder, "preview.jpg").isFile
        val hasProvisional = File(folder, "provisional.jpg").isFile
        val isPending = File(File(folder, ProcessingQueue.PENDING_DIR), ProcessingQueue.JOB_FILE).isFile
        val imported = File(folder, "imported").isFile
        val captureJson = runCatching {
            File(folder, "capture.json").takeIf { it.isFile }?.readText()?.let { JSONObject(it) }
        }.getOrNull()
        val renderJson = runCatching {
            File(folder, "render.json").takeIf { it.isFile }?.readText()?.let { JSONObject(it) }
        }.getOrNull()
        val failedError = if (!hasJpeg && !hasFusedDng && !isPending) {
            renderJson?.optString("error")?.takeIf { it.isNotBlank() }
        } else null
        val result = captureJson?.optJSONObject("result")
        val opts = renderJson?.optJSONObject("options") ?: captureJson?.optJSONObject("options")
        val sensorIso = result?.optInt("android.sensor.sensitivity", 0)?.takeIf { it > 0 }
        val postRawBoost = result?.optInt("android.control.postRawSensitivityBoost", 0)?.takeIf { it > 0 }
        val renderEffectiveIso = renderJson?.optDouble("effectiveISO", Double.NaN)
            ?.takeIf { it.isFinite() && it > 0.0 }?.roundToInt()
        val iso = resolveEffectiveIso(sensorIso, postRawBoost, renderEffectiveIso)
        val ns = result?.optLong("android.sensor.exposureTime", 0L)?.takeIf { it > 0L }
        val aperture = result?.optDouble("android.lens.aperture", Double.NaN)?.takeIf { it.isFinite() }?.toFloat()
        val focal = result?.optDouble("android.lens.focalLength", Double.NaN)?.takeIf { it.isFinite() }?.toFloat()
        val kelvin = result?.optInt("temperatureK", 0)?.takeIf { it > 0 }
            ?: captureJson?.optInt("kelvin", 0)?.takeIf { it > 0 }
        val lensName = captureJson?.optString("lensDisplay")?.takeIf { it.isNotBlank() }
            ?: focal?.let { "%.1fmm".format(it) }
            ?: if (imported) "Imported DNG" else "—"
        val profile = opts?.optString("profile")?.takeIf { it.isNotBlank() }
        val profilePrefix = profile?.substringAfterLast(' ')?.take(4)
        val badge = when {
            hasDng && hasFusedDng && hasJpeg -> "R+F+J"
            hasFusedDng && hasJpeg -> "F+J"
            hasFusedDng -> "FDNG"
            hasDng && hasJpeg -> "R+J"
            hasDng -> "RAW"
            else -> "JPG"
        }
        val fmtLabel = when {
            hasDng && hasFusedDng && hasJpeg -> "RAW+Fused+JPEG"
            hasFusedDng && hasJpeg -> "Fused DNG+JPEG"
            hasFusedDng -> "Fused Linear DNG"
            hasDng && hasJpeg -> "RAW+JPEG"
            hasDng -> "Sensor RAW"
            else -> "JPEG"
        }
        val ts = folder.name.substringBefore('-').toLongOrNull() ?: folder.lastModified()
        val computeObj = renderJson?.optJSONObject("compute")
        val backendUsed = computeObj?.optString("backendUsed")?.takeIf { it.isNotBlank() }
        val toneRecovery = renderJson?.optJSONObject("tone")?.optDouble("burstRecoveryEv", Double.NaN)
            ?.takeIf { it.isFinite() }
        val burstRecovery = captureJson?.optJSONObject("burstCapture")?.optDouble("recoveryEv", Double.NaN)
            ?.takeIf { it.isFinite() }
        val resolvedRecoveryEv = (toneRecovery ?: burstRecovery ?: 0.0).toFloat().coerceIn(-2f, 3f)
        return CaptureRecord(
            id = folder.name,
            folder = folder,
            timestampMs = ts,
            hasDng = hasDng,
            hasFusedDng = hasFusedDng,
            hasJpeg = hasJpeg,
            hasPreview = hasPreview,
            hasProvisional = hasProvisional,
            isPending = isPending,
            failedError = failedError,
            imported = imported,
            lensLabel = lensName,
            iso = iso,
            exposureNs = ns,
            aperture = aperture,
            focalMm = focal,
            kelvin = kelvin,
            formatLabel = fmtLabel,
            badgeText = badge,
            profileName = profile,
            profilePrefix = profilePrefix,
            engineLabel = renderJson?.optString("engine")?.takeIf { it.isNotBlank() },
            backendUsed = backendUsed,
            width = renderJson?.optInt("width", 0) ?: 0,
            height = renderJson?.optInt("height", 0) ?: 0,
            renderMs = renderJson?.optLong("totalMs", -1L)?.takeIf { it >= 0L },
            burstRecoveryEv = resolvedRecoveryEv
        )
    }

    fun loadLibrary(): List<CaptureRecord> = list().map { loadRecord(it) }

    fun deleteFolders(folders: List<File>) {
        val root = base.canonicalFile
        for (folder in folders) {
            require(folder.canonicalFile.parentFile == root && folder.name.firstOrNull()?.isDigit() == true) {
                "Refusing to delete outside captures root"
            }
            check(folder.deleteRecursively()) { "Failed to delete ${folder.name}" }
        }
    }

    fun save(
        route: Route,
        result: CaptureResult,
        image: Image,
        orientation: Int,
        details: JSONObject,
        started: Long,
        report: String,
        onImageClosed: (() -> Unit)? = null,
        manualAsShotNeutral: DoubleArray? = null,
        onAsShotNeutralPatched: ((Boolean) -> Unit)? = null,
        sensorCharacteristics: CameraCharacteristics = route.c,
        expectedRawSize: Size? = route.effectiveRaw
    ): File {
        val id = "${System.currentTimeMillis()}-${UUID.randomUUID()}"
        val stage = File(base, ".$id")
        val folder = File(base, id)
        try {
            val dngFile = File(stage, "original.dng")
            try {
                image.use {
                    check(stage.mkdirs()) { "Cannot create capture directory" }
                    require(
                        (expectedRawSize == null || (it.width == expectedRawSize.width && it.height == expectedRawSize.height)) &&
                            it.timestamp == result[CaptureResult.SENSOR_TIMESTAMP]
                    ) { "RAW geometry/timestamp mismatch" }
                    DngCreator(sensorCharacteristics, result).use { creator ->
                        creator.setOrientation(orientation)
                        FileOutputStream(dngFile).use { stream ->
                            creator.writeImage(stream, it)
                            stream.fd.sync()
                        }
                    }
                }
            } finally {
                onImageClosed?.invoke()
            }
            if (manualAsShotNeutral != null) {
                val patched = runCatching { patchDngAsShotNeutral(dngFile, manualAsShotNeutral) }.getOrDefault(false)
                details.optJSONObject("whiteBalance")?.put("asShotNeutralPatched", patched)
                onAsShotNeutralPatched?.invoke(patched)
            }
            details.put("captureToDngMs", SystemClock.elapsedRealtime() - started)
            if (details.optJSONObject("options")?.optBoolean("logJson", true) != false) {
                File(stage, "capture.json").writeText(details.toString(2))
                File(stage, "capabilities.json").writeText(report)
            } else {
                // Keep minimal metadata needed for library indexing even when verbose JSON logging is off.
                File(stage, "capture.json").writeText(
                    JSONObject()
                        .put("lensDisplay", details.optString("lensDisplay"))
                        .put("options", details.optJSONObject("options"))
                        .put("result", details.optJSONObject("result"))
                        .toString(2)
                )
            }
            check(stage.renameTo(folder)) { "Cannot publish original" }
        } catch (e: Throwable) {
            runCatching { stage.deleteRecursively() }
            throw e
        }
        return folder
    }

    /**
     * Publishes a genuine DNG directly from a ZSL ring-buffer ByteBuffer using DngCreator.writeByteBuffer.
     */
    fun saveFromBuffer(
        route: Route,
        result: CaptureResult,
        buffer: ByteBuffer,
        width: Int,
        height: Int,
        orientation: Int,
        details: JSONObject,
        started: Long,
        report: String,
        manualAsShotNeutral: DoubleArray? = null,
        onAsShotNeutralPatched: ((Boolean) -> Unit)? = null,
        sensorCharacteristics: CameraCharacteristics = route.c,
        expectedRawSize: Size? = route.effectiveRaw
    ): File {
        val id = "${System.currentTimeMillis()}-${UUID.randomUUID()}"
        val stage = File(base, ".$id")
        val folder = File(base, id)
        try {
            check(stage.mkdirs()) { "Cannot create capture directory" }
            require(expectedRawSize == null || (width == expectedRawSize.width && height == expectedRawSize.height)) { "ZSL RAW geometry mismatch" }
            val dup = buffer.duplicate().order(java.nio.ByteOrder.nativeOrder())
            dup.rewind()
            require(dup.isDirect && dup.remaining() >= width * height * 2) { "Invalid ZSL RAW buffer" }
            val dngFile = File(stage, "original.dng")
            DngCreator(sensorCharacteristics, result).use { creator ->
                creator.setOrientation(orientation)
                FileOutputStream(dngFile).use { stream ->
                    creator.writeByteBuffer(stream, Size(width, height), dup, 0L)
                    stream.fd.sync()
                }
            }
            if (manualAsShotNeutral != null) {
                val patched = runCatching { patchDngAsShotNeutral(dngFile, manualAsShotNeutral) }.getOrDefault(false)
                details.optJSONObject("whiteBalance")?.put("asShotNeutralPatched", patched)
                onAsShotNeutralPatched?.invoke(patched)
            }
            details.put("captureToDngMs", SystemClock.elapsedRealtime() - started)
            if (details.optJSONObject("options")?.optBoolean("logJson", true) != false) {
                File(stage, "capture.json").writeText(details.toString(2))
                File(stage, "capabilities.json").writeText(report)
            } else {
                File(stage, "capture.json").writeText(
                    JSONObject()
                        .put("lensDisplay", details.optString("lensDisplay"))
                        .put("options", details.optJSONObject("options"))
                        .put("result", details.optJSONObject("result"))
                        .toString(2)
                )
            }
            check(stage.renameTo(folder)) { "Cannot publish original" }
        } catch (e: Throwable) {
            runCatching { stage.deleteRecursively() }
            throw e
        }
        return folder
    }

    /**
     * Generates a fast 1/5-scale provisional preview (~85 ms) from original.dng so progressive
     * review and viewfinder thumbnails update immediately while full burst fusion runs asynchronously.
     */
    fun generateProvisionalPreview(folder: File, options: Options, iso: Int): Bitmap? {
        if (options.format == 1) return null
        if (!Native.renderLock.tryLock()) return null
        return try {
            Native.cancel(false)
            develop(folder, options.copy(burstRecoveryEv = 0f), iso, "provisional", small = true)
            decodeSampledBitmap(File(folder, "provisional.jpg"), 1080)
        } catch (_: Throwable) {
            null
        } finally {
            Native.renderLock.unlock()
        }
    }

    fun develop(
        folder: File,
        options: Options,
        iso: Int,
        variant: String,
        small: Boolean = false,
        exif: ExifMeta? = null,
        altFrames: List<BurstFrameData> = emptyList(),
        writeFusedDng: Boolean = false,
        emitJpeg: Boolean = true,
        sourceDng: File? = null
    ): JSONObject {
        require(variant.matches(Regex("[a-zA-Z0-9_.-]+")))
        val tmp = File(folder, ".render-$variant.jpg")
        val tmpFused = if (writeFusedDng && !small) File(folder, ".fused.dng") else null
        try {
            val tableStart = SystemClock.elapsedRealtime()
            val lutBytes = tables.get(options.look)
            val lutLoadMs = SystemClock.elapsedRealtime() - tableStart
            val nativeStart = SystemClock.elapsedRealtime()
            val srcFile = sourceDng ?: File(folder, "original.dng")
            val dngPath = srcFile.path
            val settingsArgs = options.args(iso, small)
            Native.renderLock.lock()
            val jsonOut = try {
                if (!small && (altFrames.isNotEmpty() || tmpFused != null || !emitJpeg)) {
                    val bufs = Array(altFrames.size) { altFrames[it].buffer }
                    val meta = FloatArray(altFrames.size * 11)
                    for (i in altFrames.indices) {
                        val f = altFrames[i]
                        val o = i * 11
                        meta[o] = f.width.toFloat()
                        meta[o + 1] = f.height.toFloat()
                        meta[o + 2] = f.rowStrideBytes.toFloat()
                        meta[o + 3] = f.relGain
                        meta[o + 4] = f.black.getOrElse(0) { 0f }
                        meta[o + 5] = f.black.getOrElse(1) { 0f }
                        meta[o + 6] = f.black.getOrElse(2) { 0f }
                        meta[o + 7] = f.black.getOrElse(3) { 0f }
                        meta[o + 8] = f.white
                        meta[o + 9] = f.noiseS
                        meta[o + 10] = if (f.isShortBracket) 1f else 0f
                    }
                    Native.processBurstV2(
                        dngPath,
                        if (emitJpeg) tmp.path else "",
                        tmpFused?.path ?: "",
                        options.backend,
                        lutBytes,
                        settingsArgs,
                        bufs,
                        meta
                    )
                } else {
                    Native.process(dngPath, tmp.path, false, lutBytes, settingsArgs)
                }
            } finally {
                Native.renderLock.unlock()
            }
            val info = JSONObject(jsonOut)
            val nativeWallMs = SystemClock.elapsedRealtime() - nativeStart
            info.put("options", options.json())
            val exifStart = SystemClock.elapsedRealtime()
            if (tmpFused != null && tmpFused.isFile) {
                val destFused = File(folder, "fused.dng")
                if (destFused.exists()) destFused.delete()
                check(tmpFused.renameTo(destFused)) { "Cannot publish computational Linear DNG" }
            }
            if (emitJpeg) {
                if (!small && exif != null) {
                    runCatching {
                        writeNonLocationExif(
                            jpeg = tmp,
                            profileLabel = options.look.displayName,
                            captureTimeMs = exif.captureTimeMs,
                            iso = exif.iso ?: iso.takeIf { it > 0 },
                            exposureNs = exif.exposureNs,
                            aperture = exif.aperture,
                            focalLengthMm = exif.focalLengthMm,
                            focalLength35mm = exif.focalLength35mm
                        )
                    }
                }
                val dest = File(folder, "$variant.jpg")
                if (dest.exists()) dest.delete()
                check(tmp.renameTo(dest)) { "Cannot publish JPEG" }
            }
            val exifAndPublishMs = SystemClock.elapsedRealtime() - exifStart
            info.put(
                "kotlinStageMs",
                JSONObject()
                    .put("lutLoadMs", lutLoadMs)
                    .put("nativeWallMs", nativeWallMs)
                    .put("exifAndPublishMs", exifAndPublishMs)
            )
            return info
        } finally {
            tmp.delete()
            tmpFused?.delete()
        }
    }

    fun finish(
        folder: File,
        started: Long,
        options: Options,
        iso: Int,
        exif: ExifMeta?,
        captureToDngMs: Long? = null,
        sensorTelemetry: JSONObject? = null,
        altFrames: List<BurstFrameData> = emptyList(),
        captureTimings: CaptureTimings? = null,
        queueWaitMs: Long = 0L,
        recovered: Boolean = false
    ): FinishOutcome {
        val raw = File(folder, "original.dng")
        val fused = File(folder, "fused.dng")
        val jpeg = File(folder, "PureRAW.jpg")
        val render = File(folder, "render.json")
        val fmt = options.captureFormat
        val renderStartMs = SystemClock.elapsedRealtime() - started
        var fallbackReason: String? = null
        val info = executeDevelopWithBurstFallback(
            fmt = fmt,
            hasAltFrames = altFrames.isNotEmpty(),
            hasOriginalDng = raw.isFile,
            primary = {
                when (fmt) {
                    CaptureFormat.RAW -> {
                        // Small neutral contact image for RAW review only.
                        develop(folder, options.copy(profile = looks.lastIndex, trim = 0f), iso, "preview", small = true)
                    }
                    CaptureFormat.FUSED_DNG -> {
                        val fInfo = develop(
                            folder, options, iso, "PureRAW", small = false, exif = exif,
                            altFrames = altFrames, writeFusedDng = true, emitJpeg = false
                        )
                        // Generate compact gallery contact image so Fused-DNG-only captures display cleanly in Library
                        runCatching {
                            develop(folder, options.copy(burstRecoveryEv = 0f), iso, "preview", small = true)
                        }
                        fInfo
                    }
                    else -> {
                        develop(
                            folder, options, iso, "PureRAW", small = false, exif = exif,
                            altFrames = altFrames, writeFusedDng = fmt.writesFusedDng, emitJpeg = true
                        )
                    }
                }
            },
            singleFrameFallback = {
                val fallbackOpts = options.copy(
                    burstRecoveryEv = 0f,
                    backend = ProcessingBackend.CPU.ordinal,
                    superResScale = 1.0f
                )
                develop(
                    folder, fallbackOpts, iso, "PureRAW", small = false, exif = exif,
                    altFrames = emptyList(), writeFusedDng = false, emitJpeg = true
                )
            },
            onFallbackUsed = { reason -> fallbackReason = reason },
            onWriteErrorJson = { err -> runCatching { render.writeText(JSONObject().put("error", err).toString()) } }
        )
        val publishStartElapsed = SystemClock.elapsedRealtime()
        val shutterToSaveMs = SystemClock.elapsedRealtime() - started
        info.put("shutterToSaveMs", shutterToSaveMs)
        val kStage = info.optJSONObject("kotlinStageMs")
        val nativeTotal = info.optLong("totalMs", -1L).takeIf { it >= 0L }
        val pipelineMs = JSONObject()
            .put("captureToDngMs", captureToDngMs ?: JSONObject.NULL)
            .put("dngToRenderStartMs", captureToDngMs?.let { (renderStartMs - it).coerceAtLeast(0L) } ?: JSONObject.NULL)
            .put("queueWaitMs", queueWaitMs)
            .put("lutLoadMs", kStage?.optLong("lutLoadMs", 0L) ?: 0L)
            .put("nativeTotalMs", nativeTotal ?: JSONObject.NULL)
            .put("exifAndPublishMs", kStage?.optLong("exifAndPublishMs", 0L) ?: 0L)
            .put("shutterToSaveMs", shutterToSaveMs)
            .put("recoveredFromPending", recovered)
        info.put("pipelineMs", pipelineMs)
        if (captureTimings != null) {
            info.put("timings", captureTimings.toJson(queueWaitMs, nativeTotal, shutterToSaveMs))
        }
        if (sensorTelemetry != null && sensorTelemetry.length() > 0) {
            info.put("sensorTelemetry", sensorTelemetry)
        }
        render.writeText(info.toString(2))
        val reviewBitmap = when {
            jpeg.isFile -> decodeSampledBitmap(jpeg, 1080)
            File(folder, "preview.jpg").isFile -> decodeSampledBitmap(File(folder, "preview.jpg"), 1080)
            else -> null
        }
        val jpegRendered = jpeg.isFile
        // Drop temporary untouched original.dng ONLY when the user chose a format that excludes original RAW
        // AND the requested replacement output (JPEG and/or fused.dng) is verified on disk.
        val readyToDropRaw = !fmt.keepsRaw &&
            (!fmt.rendersJpeg || jpeg.isFile) &&
            (!fmt.writesFusedDng || fused.isFile)
        if (readyToDropRaw && raw.isFile) {
            check(raw.delete()) { "Output saved · original RAW retained" }
        }
        var storageResult = "saved_local"
        if (options.destination != 0) {
            val uris = mutableListOf<Uri>()
            val resolver = context.contentResolver
            try {
                for (file in listOf(raw, fused, jpeg).filter { it.exists() }) {
                    val displayName = when (file) {
                        fused -> "PureRAW_${folder.name}_fused.dng"
                        else -> "PureRAW_${folder.name}.${file.extension}"
                    }
                    val values = ContentValues().apply {
                        put(MediaStore.Images.Media.DISPLAY_NAME, displayName)
                        put(MediaStore.Images.Media.MIME_TYPE, if (file.extension == "dng") "image/x-adobe-dng" else "image/jpeg")
                        put(MediaStore.Images.Media.RELATIVE_PATH, "Pictures/PureRAW")
                        put(MediaStore.Images.Media.IS_PENDING, 1)
                    }
                    val uri = checkNotNull(resolver.insert(MediaStore.Images.Media.EXTERNAL_CONTENT_URI, values))
                    uris.add(uri)
                    checkNotNull(resolver.openOutputStream(uri)).use { out ->
                        file.inputStream().use { check(it.copyTo(out) == file.length()) }
                    }
                }
                for (uri in uris) check(
                    resolver.update(uri, ContentValues().apply { put(MediaStore.Images.Media.IS_PENDING, 0) }, null, null) > 0
                )
                storageResult = if (options.destination == 2) "saved_pictures" else "saved_local_and_pictures"
            } catch (e: Exception) {
                uris.forEach { runCatching { resolver.delete(it, null, null) } }
                throw java.io.IOException("Saved locally · Pictures unavailable", e)
            }
            if (options.destination == 2 && !folder.deleteRecursively()) {
                val pubMs = (SystemClock.elapsedRealtime() - publishStartElapsed).coerceAtLeast(0L)
                return FinishOutcome(
                    statusMessage = "Pictures saved · local copy retained",
                    renderMs = info.optLong("totalMs", -1L).takeIf { it >= 0 },
                    reviewBitmap = reviewBitmap,
                    jpegRendered = jpegRendered,
                    fallbackReason = fallbackReason,
                    backendUsed = info.optJSONObject("compute")?.optString("backendUsed")?.takeIf { it.isNotBlank() },
                    storageResult = "saved_pictures_local_retained",
                    storagePublishMs = pubMs
                )
            }
        }
        val storagePublishMs = (SystemClock.elapsedRealtime() - publishStartElapsed).coerceAtLeast(0L)
        val renderMs = info.optLong("totalMs", -1L).takeIf { it >= 0 }
        val usedBackend = info.optJSONObject("compute")?.optString("backendUsed")?.takeIf { it.isNotBlank() }
        if (info.has("previewError")) {
            return FinishOutcome(
                statusMessage = "RAW saved · preview unavailable",
                renderMs = renderMs,
                reviewBitmap = reviewBitmap,
                jpegRendered = false,
                fallbackReason = fallbackReason,
                backendUsed = usedBackend,
                storageResult = storageResult,
                storagePublishMs = storagePublishMs
            )
        }
        val burstObj = info.optJSONObject("burst")
        val srObj = info.optJSONObject("superRes")
        val srActive = srObj?.optBoolean("active", false) == true
        val srFallback = srObj?.optBoolean("requested", false) == true && !srActive
        val mergedN = burstObj?.optInt("mergedFrames", 1) ?: 1
        val shortN = burstObj?.optInt("shortBracketFrames", 0) ?: 0
        val burstTag = when {
            fallbackReason != null -> " · 1f fallback"
            srActive -> " · 2× SR (${mergedN}f)"
            srFallback -> " · SR fallback (${mergedN}f)"
            shortN > 0 -> " · ${mergedN}+${shortN}f HDR"
            mergedN > 1 -> " · ${mergedN}f burst"
            else -> ""
        }
        val backendTag = when (usedBackend) {
            "vulkan" -> " · VK"
            else -> if (mergedN > 1 || fallbackReason != null) " · CPU" else ""
        }
        val msg = "Saved ${fmt.shortLabel}$burstTag$backendTag · ${renderMs ?: 0} ms" +
            if (info.optBoolean("warpSkipped")) " · warp omitted" else ""
        return FinishOutcome(
            statusMessage = msg,
            renderMs = renderMs,
            reviewBitmap = reviewBitmap,
            jpegRendered = jpegRendered,
            fallbackReason = fallbackReason,
            backendUsed = usedBackend,
            storageResult = storageResult,
            storagePublishMs = storagePublishMs
        )
    }

    fun prepareExportFiles(
        folders: List<File>,
        raw: Boolean,
        variant: File? = null,
        flat: Boolean = false,
        fusedDng: Boolean = false
    ): List<File> {
        val batch = prepareExportBatch(folders, raw = raw, variant = variant, flat = flat, fusedDng = fusedDng)
        if (batch.failures.isNotEmpty() && batch.exported.isEmpty()) {
            throw java.io.IOException(formatExportFailureSummary(batch.failures))
        }
        return batch.exported
    }

    fun prepareExportBatch(
        folders: List<File>,
        raw: Boolean,
        variant: File? = null,
        flat: Boolean = false,
        fusedDng: Boolean = false
    ): BatchExportResult {
        val dir = File(cache, "exports").apply { mkdirs() }
        dir.listFiles()?.filter { it.lastModified() < System.currentTimeMillis() - 86400000 }?.forEach { it.delete() }
        return prepareExportBatchFiles(
            folders = folders,
            outDir = dir,
            raw = raw,
            variant = variant,
            flat = flat,
            fusedDng = fusedDng,
            flattenDng = { flattenCopy(it) },
            verifyDng = { path -> Native.process(path, "", true) }
        )
    }

    fun importDng(uri: Uri, options: Options): File {
        val id = "${System.currentTimeMillis()}-${UUID.randomUUID()}"
        val stage = File(base, ".$id")
        check(stage.mkdirs())
        try {
            checkNotNull(context.contentResolver.openInputStream(uri)).use { input ->
                File(stage, "original.dng").outputStream().use { out ->
                    val bytes = ByteArray(65536)
                    var n = 0
                    while (true) {
                        val count = input.read(bytes)
                        if (count < 0) break
                        n += count
                        require(n <= 48 * 1024 * 1024) { "DNG exceeds 48 MiB" }
                        out.write(bytes, 0, count)
                    }
                }
            }
            File(stage, "imported").createNewFile()
            val info = develop(stage, options, 0, "PureRAW", small = false)
            File(stage, "render.json").writeText(info.toString(2))
            val dest = File(base, id)
            check(stage.renameTo(dest))
            return dest
        } finally {
            if (stage.exists()) stage.deleteRecursively()
        }
    }

    fun exportCompatibilityReportJson(reportJson: String, model: String = android.os.Build.MODEL): File {
        val dir = File(cache, "exports").apply { mkdirs() }
        dir.listFiles()?.filter { it.lastModified() < System.currentTimeMillis() - 86400000 }?.forEach { it.delete() }
        val safeModel = model.replace(Regex("[^a-zA-Z0-9._-]+"), "_").trim('_').ifBlank { "device" }
        val file = File(dir, "PureRAW-camera-compatibility-$safeModel.json")
        file.writeText(reportJson, Charsets.UTF_8)
        return file
    }

    fun export(
        folders: List<File>,
        diagnostics: String,
        diagnosticsLog: CaptureDiagnosticsLog? = null,
        compatibilityReportJson: String? = null
    ): File = exportWithReport(folders, diagnostics, diagnosticsLog, compatibilityReportJson).zip

    fun exportWithReport(
        folders: List<File>,
        diagnostics: String,
        diagnosticsLog: CaptureDiagnosticsLog? = null,
        compatibilityReportJson: String? = null
    ): DiagnosticZipResult {
        val dir = File(cache, "exports").apply { mkdirs() }
        dir.listFiles()?.filter { it.lastModified() < System.currentTimeMillis() - 86400000 }?.forEach { it.delete() }
        val interval = File(context.filesDir, "interval.json").takeIf { it.isFile }
        val failures = mutableListOf<ExportItemFailure>()
        val zip = exportDiagnosticZip(
            folders = folders,
            diagnostics = diagnostics,
            outDir = dir,
            tempDir = cache,
            intervalFile = interval,
            diagnosticsLog = diagnosticsLog,
            compatibilityReportJson = compatibilityReportJson,
            verifyDng = { path -> Native.process(path, "", true) },
            failuresOut = failures
        )
        return DiagnosticZipResult(zip = zip, failures = failures)
    }
}

internal fun executeDevelopWithBurstFallback(
    fmt: CaptureFormat,
    hasAltFrames: Boolean,
    hasOriginalDng: Boolean,
    primary: () -> JSONObject,
    singleFrameFallback: () -> JSONObject,
    onFallbackUsed: (String) -> Unit,
    onWriteErrorJson: (String) -> Unit
): JSONObject {
    return try {
        primary()
    } catch (t: Throwable) {
        val primaryErr = t.message ?: t.javaClass.simpleName
        // Safe single-frame RAW fallback when computational burst rendering fails and original.dng is intact.
        // Never modifies original.dng or alters the user's captured exposure/lens, and never mislabels
        // a single-frame render as a computationally fused DNG.
        if (hasAltFrames && fmt.rendersJpeg && hasOriginalDng) {
            try {
                val fbInfo = singleFrameFallback()
                val reason = "single_frame_after_burst_error: $primaryErr"
                onFallbackUsed(reason)
                fbInfo.put("fallbackFromBurst", true)
                fbInfo.put("burstError", primaryErr)
                fbInfo
            } catch (fbErr: Throwable) {
                val combined = "$primaryErr; fallback failed: ${fbErr.message ?: fbErr.javaClass.simpleName}"
                onWriteErrorJson(combined)
                throw java.io.IOException("RAW saved · $combined", fbErr)
            }
        } else {
            onWriteErrorJson(primaryErr)
            if (fmt == CaptureFormat.RAW) JSONObject().put("previewError", primaryErr)
            else throw java.io.IOException("RAW saved · $primaryErr", t)
        }
    }
}

internal fun resolveEffectiveIso(sensorIso: Int?, postRawBoost: Int?, renderEffectiveIso: Int?): Int? {
    if (sensorIso != null && sensorIso > 0) {
        val boost = (postRawBoost ?: 100).coerceAtLeast(100)
        return (sensorIso * (boost / 100.0)).roundToInt()
    }
    return renderEffectiveIso?.takeIf { it > 0 }
}

internal data class DevelopSourceSelection(
    val sourceFile: File,
    val isFusedLinearDng: Boolean,
    val effectiveBurstRecoveryEv: Float
)

/**
 * Resolves the source DNG for Review -> Develop.
 * Defaults to the computationally fused LinearRaw DNG (`fused.dng`) when available so developed
 * profile variants preserve multi-frame SNR, HDR highlight rescue, calibration and exposure
 * recovery, while retaining explicit single-frame Bayer DNG (`original.dng`) development on request.
 */
internal fun resolveDevelopSource(
    folder: File,
    preferFused: Boolean,
    savedBurstRecoveryEv: Float
): DevelopSourceSelection {
    val fused = File(folder, "fused.dng")
    val orig = File(folder, "original.dng")
    return if (preferFused && fused.isFile) {
        DevelopSourceSelection(fused, isFusedLinearDng = true, effectiveBurstRecoveryEv = savedBurstRecoveryEv)
    } else if (orig.isFile) {
        DevelopSourceSelection(orig, isFusedLinearDng = false, effectiveBurstRecoveryEv = 0f)
    } else if (fused.isFile) {
        DevelopSourceSelection(fused, isFusedLinearDng = true, effectiveBurstRecoveryEv = savedBurstRecoveryEv)
    } else {
        DevelopSourceSelection(orig, isFusedLinearDng = false, effectiveBurstRecoveryEv = 0f)
    }
}

internal data class ExportItemFailure(
    val folderId: String,
    val fileName: String,
    val reason: String,
    val index: Int? = null
) {
    fun describe(): String = if (index != null) {
        "shot-$index ($folderId/$fileName): $reason"
    } else {
        "$folderId/$fileName: $reason"
    }
}

internal data class BatchExportResult(
    val exported: List<File>,
    val failures: List<ExportItemFailure>
)

internal data class DiagnosticZipResult(
    val zip: File,
    val failures: List<ExportItemFailure>
)

internal fun formatExportFailureSummary(failures: List<ExportItemFailure>): String {
    if (failures.isEmpty()) return ""
    val head = failures.take(3).joinToString("; ") { it.describe() }
    return if (failures.size > 3) "$head (+${failures.size - 3} more)" else head
}

internal fun prepareExportBatchFiles(
    folders: List<File>,
    outDir: File,
    raw: Boolean,
    variant: File? = null,
    flat: Boolean = false,
    fusedDng: Boolean = false,
    flattenDng: (File) -> Unit = {},
    verifyDng: (String) -> Unit
): BatchExportResult {
    outDir.mkdirs()
    val exported = mutableListOf<File>()
    val failures = mutableListOf<ExportItemFailure>()
    val sources = folders.mapIndexedNotNull { idx, folder ->
        val src = if (fusedDng) {
            File(folder, "fused.dng").takeIf { it.isFile }
        } else if (raw && File(folder, "imported").exists()) {
            null
        } else {
            (variant ?: File(folder, if (raw) "original.dng" else "PureRAW.jpg")).takeIf { it.isFile }
        }
        src?.let { Triple(idx + 1, folder, it) }
    }
    for ((i, item) in sources.withIndex()) {
        val (shotNum, folder, src) = item
        val suffix = when {
            fusedDng -> "-fused"
            flat -> "-flat"
            else -> ""
        }
        val copy = File(outDir, "PureRAW-${System.nanoTime()}-$i$suffix.${src.extension}")
        try {
            src.copyTo(copy, overwrite = true)
            if (flat && !fusedDng) flattenDng(copy)
            if (raw || fusedDng) verifyDng(copy.path)
            else copy.inputStream().buffered().use { verifyJpeg(it) }
            exported.add(copy)
        } catch (e: Exception) {
            runCatching { copy.delete() }
            failures.add(
                ExportItemFailure(
                    folderId = folder.name,
                    fileName = src.name,
                    reason = e.message ?: e.javaClass.simpleName,
                    index = if (folders.size > 1) shotNum else null
                )
            )
        }
    }
    return BatchExportResult(exported = exported, failures = failures)
}

internal fun exportDiagnosticZip(
    folders: List<File>,
    diagnostics: String,
    outDir: File,
    tempDir: File,
    intervalFile: File? = null,
    diagnosticsLog: CaptureDiagnosticsLog? = null,
    compatibilityReportJson: String? = null,
    verifyDng: (String) -> Unit,
    failuresOut: MutableList<ExportItemFailure>? = null
): File {
    val zip = File(outDir, "PureRAW-${UUID.randomUUID()}.zip")
    try {
        ZipOutputStream(zip.outputStream().buffered()).use { z ->
            var prefix = ""
            fun entry(name: String, file: File) {
                z.putNextEntry(ZipEntry(prefix + name))
                file.inputStream().use { it.copyTo(z) }
                z.closeEntry()
            }
            z.putNextEntry(ZipEntry("session.json"))
            z.write(diagnostics.toByteArray())
            z.closeEntry()
            if (!compatibilityReportJson.isNullOrBlank()) {
                z.putNextEntry(ZipEntry("camera_compatibility.json"))
                z.write(compatibilityReportJson.toByteArray(Charsets.UTF_8))
                z.closeEntry()
            }
            diagnosticsLog?.writeToZip(z)
            if (intervalFile != null && intervalFile.isFile) entry("last-interval.json", intervalFile)
            val capturesManifest = JSONArray()
            val verificationErrors = JSONArray()
            for ((index, folder) in folders.withIndex()) {
                require(folder.isDirectory) { "Capture folder missing: ${folder.name}" }
                prefix = if (folders.size > 1) "shot-${index + 1}/" else ""
                val skippedFiles = JSONArray()
                fun recordFailure(fileName: String, err: Throwable) {
                    val reason = err.message ?: err.javaClass.simpleName
                    val failure = ExportItemFailure(
                        folderId = folder.name,
                        fileName = fileName,
                        reason = reason,
                        index = if (folders.size > 1) index + 1 else null
                    )
                    failuresOut?.add(failure)
                    val obj = JSONObject()
                        .put("index", index + 1)
                        .put("prefix", prefix)
                        .put("folderId", folder.name)
                        .put("file", fileName)
                        .put("error", reason)
                    skippedFiles.put(obj)
                    verificationErrors.put(obj)
                }

                val jsonNames = JSONArray()
                for (name in folder.list().orEmpty().filter { it.endsWith(".json") }.sorted()) {
                    File(folder, name).takeIf { it.isFile }?.let {
                        entry(name, it)
                        jsonNames.put(name)
                    }
                }
                val dngFile = File(folder, "original.dng")
                val isImported = File(folder, "imported").isFile
                var dngIncluded = false
                var dngSkippedReason: String? = null
                if (dngFile.isFile && !isImported) {
                    val copy = File.createTempFile("sanitized", ".dng", tempDir)
                    try {
                        dngFile.copyTo(copy, overwrite = true)
                        verifyDng(copy.path)
                        entry("capture.dng", copy)
                        dngIncluded = true
                    } catch (e: Exception) {
                        dngSkippedReason = "verification_failed: ${e.message ?: e.javaClass.simpleName}"
                        recordFailure(dngFile.name, e)
                    } finally {
                        copy.delete()
                    }
                } else {
                    dngSkippedReason = if (isImported) "imported" else "missing"
                }
                val fusedFile = File(folder, "fused.dng")
                var fusedIncluded = false
                if (fusedFile.isFile) {
                    val copy = File.createTempFile("sanitized-fused", ".dng", tempDir)
                    try {
                        fusedFile.copyTo(copy, overwrite = true)
                        verifyDng(copy.path)
                        entry("fused.dng", copy)
                        fusedIncluded = true
                    } catch (e: Exception) {
                        recordFailure(fusedFile.name, e)
                    } finally {
                        copy.delete()
                    }
                }
                val burstDir = File(folder, "burst_frames")
                val burstFrameNames = JSONArray()
                if (burstDir.isDirectory) {
                    for (bf in burstDir.listFiles().orEmpty().sortedBy { it.name }) {
                        if (bf.isFile && (bf.extension == "raw" || bf.extension == "json")) {
                            entry("burst_frames/${bf.name}", bf)
                            burstFrameNames.put(bf.name)
                        }
                    }
                }
                val jpegNames = JSONArray()
                for (jpg in folder.listFiles().orEmpty()
                    .filter { it.extension == "jpg" && it.name != "preview.jpg" && it.name != "provisional.jpg" }
                    .sortedBy { it.name }
                ) {
                    try {
                        jpg.inputStream().buffered().use { verifyJpeg(it) }
                        entry(jpg.name, jpg)
                        jpegNames.put(jpg.name)
                    } catch (e: Exception) {
                        recordFailure(jpg.name, e)
                    }
                }
                capturesManifest.put(
                    JSONObject()
                        .put("index", index + 1)
                        .put("prefix", prefix)
                        .put("folderId", folder.name)
                        .put("dngIncluded", dngIncluded)
                        .put("fusedDngIncluded", fusedIncluded)
                        .put("burstFramesExported", burstFrameNames)
                        .put("dngSkippedReason", dngSkippedReason ?: JSONObject.NULL)
                        .put("jpegs", jpegNames)
                        .put("jsons", jsonNames)
                        .put("skippedFiles", skippedFiles)
                )
            }
            val manifest = JSONObject()
                .put("requestedCount", folders.size)
                .put("exportedCount", capturesManifest.length())
                .put("verificationErrorCount", verificationErrors.length())
                .put("verificationErrors", verificationErrors)
                .put("captures", capturesManifest)
            z.putNextEntry(ZipEntry("export-manifest.json"))
            z.write(manifest.toString(2).toByteArray())
            z.closeEntry()
        }
        return zip
    } catch (e: Exception) {
        zip.delete()
        throw e
    }
}
