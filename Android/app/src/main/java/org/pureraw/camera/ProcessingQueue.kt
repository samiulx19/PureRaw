package org.pureraw.camera

import android.os.SystemClock
import android.util.Log
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.io.FileOutputStream
import java.io.RandomAccessFile
import java.nio.ByteBuffer
import java.nio.channels.FileChannel
import java.util.concurrent.Executors
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger

/**
 * Separated end-to-end latency & responsiveness telemetry for every capture (Pillar 7).
 */
internal data class CaptureTimings(
    val shutterPressMs: Long,
    val shutterResponseMs: Long = 0L,
    val burstAcquisitionMs: Long = 0L,
    val cameraReadyMs: Long = 0L,
    val captureToDngMs: Long = 0L,
    val provisionalReadyMs: Long? = null,
    val enqueuedAtMs: Long = 0L,
    val zslFramesUsed: Int = 0,
    val postShutterFrames: Int = 0,
    val thermalState: String = "Nominal",
    val captureId: String = ""
) {
    fun toJson(queueWaitMs: Long, nativeMs: Long?, totalPubMs: Long): JSONObject = JSONObject()
        .put("captureId", captureId.ifBlank { JSONObject.NULL })
        .put("shutterResponseMs", shutterResponseMs)
        .put("burstAcquisitionMs", burstAcquisitionMs)
        .put("cameraReadyMs", cameraReadyMs)
        .put("captureToDngMs", captureToDngMs)
        .put("provisionalReadyMs", provisionalReadyMs ?: JSONObject.NULL)
        .put("queueWaitMs", queueWaitMs)
        .put("nativeProcessMs", nativeMs ?: JSONObject.NULL)
        .put("totalPublicationMs", totalPubMs)
        .put("zslFramesUsed", zslFramesUsed)
        .put("postShutterFrames", postShutterFrames)
        .put("thermalStateAtCapture", thermalState)

    companion object {
        fun fromJson(o: JSONObject, fallbackNow: Long): CaptureTimings = CaptureTimings(
            shutterPressMs = fallbackNow,
            shutterResponseMs = o.optLong("shutterResponseMs", 0L),
            burstAcquisitionMs = o.optLong("burstAcquisitionMs", 0L),
            cameraReadyMs = o.optLong("cameraReadyMs", 0L),
            captureToDngMs = o.optLong("captureToDngMs", 0L),
            provisionalReadyMs = if (o.isNull("provisionalReadyMs")) null else o.optLong("provisionalReadyMs", 0L),
            enqueuedAtMs = fallbackNow,
            zslFramesUsed = o.optInt("zslFramesUsed", 0),
            postShutterFrames = o.optInt("postShutterFrames", 0),
            thermalState = o.optString("thermalStateAtCapture", "Nominal"),
            captureId = if (o.isNull("captureId")) "" else o.optString("captureId", "")
        )
    }
}

internal data class QueueSnapshot(
    val pendingCount: Int = 0,
    val activeFolderId: String? = null,
    val thermalBackpressureActive: Boolean = false
)

/**
 * Bounded, memory-aware, crash-recoverable asynchronous processing queue.
 *
 * Design:
 * - Alternate burst RAW frames are spilled directly to `<captureFolder>/.burst_pending/alt_*.raw`
 *   with a durable `pending_job.json` descriptor BEFORE entering the worker queue, so waiting jobs
 *   hold 0 MiB of native direct-ByteBuffer RAM and survive gallery navigation, lens switches,
 *   backgrounding, and even process death.
 * - Runs on a single lower-priority worker thread (`NORM_PRIORITY - 1`) so live Camera2 + 60fps
 *   OpenGL viewfinder responsiveness always takes priority over background rendering.
 * - Applies thermal backpressure via bounded queue depth + inter-job cooldown without ever silently
 *   downgrading frame count or rendering quality.
 * - Cleans up `.burst_pending/` and `provisional.jpg` atomically once `PureRAW.jpg` is published.
 */
internal class ProcessingQueue(
    private val storage: Storage,
    private val thermalLevel: () -> Int, // PowerManager.THERMAL_STATUS_*
    private val onQueueChanged: (QueueSnapshot) -> Unit,
    private val onJobFinished: (folder: File, success: Boolean, outcome: FinishOutcome?, error: String?) -> Unit,
    private val diagnosticsLog: CaptureDiagnosticsLog? = null,
    private val finishRunner: ((
        folder: File,
        started: Long,
        options: Options,
        iso: Int,
        exif: ExifMeta?,
        captureToDngMs: Long?,
        sensorTelemetry: JSONObject?,
        altFrames: List<BurstFrameData>,
        captureTimings: CaptureTimings?,
        queueWaitMs: Long,
        recovered: Boolean
    ) -> FinishOutcome)? = null
) {
    companion object {
        private const val TAG = "PureRAW-Queue"
        const val PENDING_DIR = ".burst_pending"
        const val JOB_FILE = "pending_job.json"
        private const val MAX_PENDING_NORMAL = 4
        private const val MAX_PENDING_THERMAL = 2
    }

    private data class QueuedJob(
        val folder: File,
        val options: Options,
        val iso: Int,
        val exif: ExifMeta?,
        val timings: CaptureTimings,
        val sensorTelemetry: JSONObject?,
        val enqueuedElapsedMs: Long,
        val recovered: Boolean = false
    )

    private val queue = LinkedBlockingQueue<QueuedJob>()
    private val pendingCounter = AtomicInteger(0)
    private val shutdownFlag = AtomicBoolean(false)
    @Volatile private var activeFolderId: String? = null
    private val worker = Executors.newSingleThreadExecutor { r ->
        Thread(r, "PureRAW-Worker").apply { priority = Thread.NORM_PRIORITY - 1 }
    }

    val pendingCount: Int get() = pendingCounter.get()
    val hasActiveJob: Boolean get() = activeFolderId != null

    fun maxDepth(): Int = if (thermalLevel() >= 2) MAX_PENDING_THERMAL else MAX_PENDING_NORMAL

    fun canAccept(): Boolean = !shutdownFlag.get() && pendingCounter.get() < maxDepth()

    private fun emitSnapshot() {
        onQueueChanged(
            QueueSnapshot(
                pendingCount = pendingCounter.get(),
                activeFolderId = activeFolderId,
                thermalBackpressureActive = thermalLevel() >= 2
            )
        )
    }

    /**
     * Durably spills alternate burst buffers to `<folder>/.burst_pending/` and writes `pending_job.json`.
     * Call on `dngIo` right after `original.dng` is published so direct `ByteBuffer`s are freed immediately.
     */
    fun stageAndEnqueue(
        folder: File,
        options: Options,
        iso: Int,
        exif: ExifMeta?,
        timings: CaptureTimings,
        sensorTelemetry: JSONObject?,
        altFrames: List<BurstFrameData>
    ) {
        val pendingDir = File(folder, PENDING_DIR)
        check(pendingDir.mkdirs() || pendingDir.isDirectory) { "Cannot create $PENDING_DIR" }

        val altArr = JSONArray()
        for ((idx, frame) in altFrames.withIndex()) {
            val rawName = "alt_$idx.raw"
            val rawFile = File(pendingDir, rawName)
            FileOutputStream(rawFile).use { fos ->
                val ch = fos.channel
                val dup = frame.buffer.duplicate()
                dup.rewind()
                while (dup.hasRemaining()) ch.write(dup)
            }
            altArr.put(
                JSONObject()
                    .put("file", rawName)
                    .put("width", frame.width)
                    .put("height", frame.height)
                    .put("rowStrideBytes", frame.rowStrideBytes)
                    .put("relGain", frame.relGain.toDouble())
                    .put("black", JSONArray(frame.black.map { it.toDouble() }))
                    .put("white", frame.white.toDouble())
                    .put("noiseS", frame.noiseS.toDouble())
                    .put("exposureNs", frame.exposureNs)
                    .put("effectiveIso", frame.effectiveIso)
                    .put("timestampNs", frame.timestampNs)
                    .put("isShortBracket", frame.isShortBracket)
            )
        }

        val jobJson = JSONObject()
            .put("version", 1)
            .put("iso", iso)
            .put("options", serializeOptions(options))
            .put("exif", exif?.let { serializeExif(it) } ?: JSONObject.NULL)
            .put("timings", timings.toJson(0L, null, 0L))
            .put("sensorTelemetry", sensorTelemetry ?: JSONObject.NULL)
            .put("alts", altArr)
        val tmpJob = File(pendingDir, ".job.tmp")
        val finalJob = File(pendingDir, JOB_FILE)
        tmpJob.writeText(jobJson.toString())
        check(tmpJob.renameTo(finalJob)) { "Cannot publish pending job descriptor" }

        val now = SystemClock.elapsedRealtime()
        val job = QueuedJob(
            folder = folder,
            options = options,
            iso = iso,
            exif = exif,
            timings = timings.copy(enqueuedAtMs = now),
            sensorTelemetry = sensorTelemetry,
            enqueuedElapsedMs = now,
            recovered = false
        )
        enqueueInternal(job)
    }

    /**
     * Scans `captures/` at startup for any unfinished `.burst_pending/pending_job.json` folders
     * left by an interrupted session and automatically resumes them so captures are never lost.
     */
    fun recoverPendingJobs() {
        worker.execute {
            val folders = storage.list()
            var recoveredCount = 0
            for (folder in folders) {
                val jobFile = File(File(folder, PENDING_DIR), JOB_FILE)
                if (!jobFile.isFile) continue
                if (File(folder, "PureRAW.jpg").isFile) {
                    // Already finished before crash; clean leftover temp dir
                    File(folder, PENDING_DIR).deleteRecursively()
                    File(folder, "provisional.jpg").delete()
                    continue
                }
                runCatching {
                    val obj = JSONObject(jobFile.readText())
                    val now = SystemClock.elapsedRealtime()
                    val job = QueuedJob(
                        folder = folder,
                        options = deserializeOptions(obj.getJSONObject("options")),
                        iso = obj.optInt("iso", 0),
                        exif = obj.optJSONObject("exif")?.let { deserializeExif(it) },
                        timings = obj.optJSONObject("timings")?.let { CaptureTimings.fromJson(it, now) }
                            ?: CaptureTimings(shutterPressMs = now),
                        sensorTelemetry = obj.optJSONObject("sensorTelemetry"),
                        enqueuedElapsedMs = now,
                        recovered = true
                    )
                    recoveredCount++
                    enqueueInternal(job)
                }.onFailure { e ->
                    runCatching { Log.w(TAG, "Skipping corrupt pending job in ${folder.name}: ${e.message}") }
                    File(folder, PENDING_DIR).deleteRecursively()
                }
            }
            if (recoveredCount > 0) {
                runCatching { Log.i(TAG, "Recovered $recoveredCount interrupted capture job(s)") }
            }
        }
    }

    private fun enqueueInternal(job: QueuedJob) {
        if (shutdownFlag.get()) return
        pendingCounter.incrementAndGet()
        queue.offer(job)
        emitSnapshot()
        worker.execute { drainNext() }
    }

    private fun drainNext() {
        val job = queue.poll() ?: return
        activeFolderId = job.folder.name
        emitSnapshot()

        val pendingDir = File(job.folder, PENDING_DIR)
        val jobFile = File(pendingDir, JOB_FILE)
        val queueWaitMs = (SystemClock.elapsedRealtime() - job.enqueuedElapsedMs).coerceAtLeast(0L)

        var success = false
        var outcome: FinishOutcome? = null
        var errorMsg: String? = null
        val mappedFiles = mutableListOf<RandomAccessFile>()

        try {
            if (shutdownFlag.get()) {
                errorMsg = "Queue shut down before processing"
                return
            }
            if (!File(job.folder, "original.dng").isFile) {
                errorMsg = "original.dng missing before processing"
                return
            }
            // Thermal-aware backpressure: brief cooldown under moderate/severe thermal load
            // without reducing burst count or rendering quality.
            val tLevel = thermalLevel()
            if (tLevel >= 3) {
                runCatching { Thread.sleep(2_500L) }
            } else if (tLevel >= 2 && queueWaitMs < 1_000L) {
                runCatching { Thread.sleep(1_000L) }
            }

            // Load spilled alternate burst frames via zero-copy read-only mmap (falls back to direct ByteBuffer)
            val altFrames = mutableListOf<BurstFrameData>()
            if (jobFile.isFile) {
                val obj = JSONObject(jobFile.readText())
                val altArr = obj.optJSONArray("alts")
                if (altArr != null) {
                    for (i in 0 until altArr.length()) {
                        val a = altArr.getJSONObject(i)
                        val rawFile = File(pendingDir, a.getString("file"))
                        if (!rawFile.isFile) continue
                        val useMmap = !System.getProperty("os.name").orEmpty().startsWith("Windows", ignoreCase = true)
                        val buf: ByteBuffer = if (useMmap) {
                            try {
                                val raf = RandomAccessFile(rawFile, "r")
                                mappedFiles.add(raf)
                                raf.channel.map(FileChannel.MapMode.READ_ONLY, 0L, rawFile.length())
                            } catch (_: Exception) {
                                val bytes = rawFile.readBytes()
                                ByteBuffer.allocateDirect(bytes.size).apply { put(bytes); flip() }
                            }
                        } else {
                            val bytes = rawFile.readBytes()
                            ByteBuffer.allocateDirect(bytes.size).apply { put(bytes); flip() }
                        }
                        val blArr = a.optJSONArray("black")
                        val black = FloatArray(4) { idx -> blArr?.optDouble(idx, 64.0)?.toFloat() ?: 64f }
                        altFrames.add(
                            BurstFrameData(
                                buffer = buf,
                                width = a.getInt("width"),
                                height = a.getInt("height"),
                                rowStrideBytes = a.getInt("rowStrideBytes"),
                                exposureNs = a.optLong("exposureNs", 1L),
                                effectiveIso = a.optInt("effectiveIso", 100),
                                black = black,
                                white = a.optDouble("white", 1023.0).toFloat(),
                                noiseS = a.optDouble("noiseS", 0.0).toFloat(),
                                timestampNs = a.optLong("timestampNs", 0L),
                                relGain = a.optDouble("relGain", 1.0).toFloat(),
                                isShortBracket = if (a.has("isShortBracket")) {
                                    a.optBoolean("isShortBracket", false)
                                } else {
                                    a.optDouble("relGain", 1.0) > 1.45
                                }
                            )
                        )
                    }
                }
            }

            val runner = finishRunner
            val finished = if (runner != null) {
                runner(
                    job.folder,
                    job.timings.shutterPressMs,
                    job.options,
                    job.iso,
                    job.exif,
                    job.timings.captureToDngMs,
                    job.sensorTelemetry,
                    altFrames,
                    job.timings,
                    queueWaitMs,
                    job.recovered
                )
            } else {
                Native.cancel(false)
                storage.finish(
                    folder = job.folder,
                    started = job.timings.shutterPressMs,
                    options = job.options,
                    iso = job.iso,
                    exif = job.exif,
                    captureToDngMs = job.timings.captureToDngMs,
                    sensorTelemetry = job.sensorTelemetry,
                    altFrames = altFrames,
                    captureTimings = job.timings,
                    queueWaitMs = queueWaitMs,
                    recovered = job.recovered
                )
            }
            outcome = finished
            success = true
        } catch (t: Throwable) {
            errorMsg = t.message ?: t.javaClass.simpleName
            runCatching { Log.e(TAG, "Job failed for ${job.folder.name}: $errorMsg", t) }
        } finally {
            for (raf in mappedFiles) runCatching { raf.close() }
            mappedFiles.clear()
            val cid = job.timings.captureId.ifBlank { job.folder.name }
            val totalMs = (SystemClock.elapsedRealtime() - job.timings.shutterPressMs).coerceAtLeast(0L)
            val backendReq = ProcessingBackend.entries[job.options.backend.coerceIn(0, ProcessingBackend.entries.lastIndex)]
                .shortLabel.lowercase()
            if (success && outcome != null) {
                val termState = if (outcome.fallbackReason != null) CaptureState.PUBLISHED_FALLBACK else CaptureState.PUBLISHED
                diagnosticsLog?.recordCaptureUpdate(
                    captureId = cid,
                    state = termState,
                    folderId = job.folder.name,
                    nativeBackendRequested = backendReq,
                    nativeBackendUsed = outcome.backendUsed,
                    nativeStatus = if (outcome.fallbackReason != null) "fallback_single_frame" else "ok",
                    fallbackUsed = outcome.fallbackReason,
                    storageResult = outcome.storageResult,
                    recoveryOutcome = if (job.recovered) "recovered_from_pending" else null,
                    queueWaitMs = queueWaitMs,
                    nativeProcessMs = outcome.renderMs,
                    storagePublishMs = outcome.storagePublishMs,
                    totalMs = totalMs
                )
            } else if (!shutdownFlag.get()) {
                diagnosticsLog?.recordCaptureUpdate(
                    captureId = cid,
                    state = CaptureState.FAILED,
                    folderId = job.folder.name,
                    nativeBackendRequested = backendReq,
                    nativeStatus = "failed",
                    storageResult = if (File(job.folder, "original.dng").isFile) "raw_preserved_only" else "not_saved",
                    failureReason = errorMsg ?: "Unknown processing error",
                    recoveryOutcome = if (job.recovered) "recovered_job_failed" else null,
                    queueWaitMs = queueWaitMs,
                    totalMs = totalMs
                )
            }
            // Clean temporary burst buffers after finish or terminal failure; on shutdown leave
            // .burst_pending intact so next launch recovers unfinished jobs cleanly!
            if (success && job.options.saveBurstFrames && pendingDir.isDirectory) {
                runCatching {
                    val diagDir = File(job.folder, "burst_frames").apply { mkdirs() }
                    val raws = pendingDir.listFiles().orEmpty()
                        .filter { it.isFile && it.extension == "raw" }
                        .sortedBy { it.name }
                        .take(8)
                    for (rf in raws) {
                        rf.renameTo(File(diagDir, rf.name))
                    }
                    if (jobFile.isFile) {
                        jobFile.copyTo(File(diagDir, "manifest.json"), overwrite = true)
                    }
                }
            }
            if (success || (errorMsg != null && !shutdownFlag.get())) {
                runCatching { jobFile.delete() }
                runCatching { pendingDir.deleteRecursively() }
                if (success) {
                    runCatching { File(job.folder, "provisional.jpg").delete() }
                }
            }
            activeFolderId = null
            pendingCounter.decrementAndGet().coerceAtLeast(0)
            emitSnapshot()
            if (!shutdownFlag.get()) {
                onJobFinished(job.folder, success, outcome, errorMsg)
            }
        }
    }

    fun shutdown() {
        shutdownFlag.set(true)
        if (activeFolderId != null) {
            runCatching { Native.cancel(true) }
        }
        worker.shutdown()
    }

    private fun serializeOptions(o: Options): JSONObject = JSONObject()
        .put("format", o.format)
        .put("profile", o.profile)
        .put("trim", o.trim.toDouble())
        .put("texture", o.texture)
        .put("destination", o.destination)
        .put("recipe", JSONArray(o.recipe.map { it.toDouble() }))
        .put("series", o.series ?: JSONObject.NULL)
        .put("frame", o.frame)
        .put("logJson", o.logJson)
        .put("burstRecoveryEv", o.burstRecoveryEv.toDouble())
        .put("backend", o.backend)
        .put("saveBurstFrames", o.saveBurstFrames)
        .put("useColorMatrix", o.useColorMatrix)
        .put("superResScale", o.superResScale.toDouble())
        .put("faceBoxes", JSONArray(o.faceBoxes.map { it.toDouble() }))
        .put("manualWb", o.manualWb)
        .put("manualNeutral", JSONArray(o.manualNeutral.map { it.toDouble() }))

    private fun deserializeOptions(o: JSONObject): Options {
        val rArr = o.optJSONArray("recipe")
        val recipe = FloatArray(8) { i -> rArr?.optDouble(i, 0.0)?.toFloat() ?: 0f }
        val fArr = o.optJSONArray("faceBoxes")
        val faceBoxes = if (fArr != null && fArr.length() >= 4) {
            FloatArray(minOf(16, (fArr.length() / 4) * 4)) { i -> fArr.optDouble(i, 0.0).toFloat() }
        } else FloatArray(0)
        val mnArr = o.optJSONArray("manualNeutral")
        val manualNeutral = if (mnArr != null && mnArr.length() == 3) {
            FloatArray(3) { i -> mnArr.optDouble(i, 0.0).toFloat() }
        } else FloatArray(0)
        return Options(
            format = o.optInt("format", 0),
            profile = o.optInt("profile", 0),
            trim = o.optDouble("trim", 0.0).toFloat(),
            texture = o.optInt("texture", 0),
            destination = o.optInt("destination", 0),
            recipe = recipe,
            series = o.optString("series").takeIf { it.isNotEmpty() && !o.isNull("series") },
            frame = o.optInt("frame", 0),
            logJson = o.optBoolean("logJson", true),
            burstRecoveryEv = o.optDouble("burstRecoveryEv", 0.0).toFloat(),
            backend = o.optInt("backend", 0),
            saveBurstFrames = o.optBoolean("saveBurstFrames", false),
            useColorMatrix = o.optBoolean("useColorMatrix", false),
            superResScale = o.optDouble("superResScale", 1.0).toFloat(),
            faceBoxes = faceBoxes,
            manualWb = o.optBoolean("manualWb", false),
            manualNeutral = manualNeutral
        )
    }

    private fun serializeExif(e: ExifMeta): JSONObject = JSONObject()
        .put("captureTimeMs", e.captureTimeMs)
        .put("iso", e.iso ?: JSONObject.NULL)
        .put("exposureNs", e.exposureNs ?: JSONObject.NULL)
        .put("aperture", e.aperture?.toDouble() ?: JSONObject.NULL)
        .put("focalLengthMm", e.focalLengthMm?.toDouble() ?: JSONObject.NULL)
        .put("focalLength35mm", e.focalLength35mm ?: JSONObject.NULL)

    private fun deserializeExif(o: JSONObject): ExifMeta = ExifMeta(
        captureTimeMs = o.optLong("captureTimeMs", System.currentTimeMillis()),
        iso = if (o.isNull("iso")) null else o.optInt("iso"),
        exposureNs = if (o.isNull("exposureNs")) null else o.optLong("exposureNs"),
        aperture = if (o.isNull("aperture")) null else o.optDouble("aperture").toFloat(),
        focalLengthMm = if (o.isNull("focalLengthMm")) null else o.optDouble("focalLengthMm").toFloat(),
        focalLength35mm = if (o.isNull("focalLength35mm")) null else o.optInt("focalLength35mm")
    )
}
