package org.pureraw.camera

import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.io.FileOutputStream
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.util.TimeZone
import java.util.concurrent.atomic.AtomicLong
import java.util.zip.ZipEntry
import java.util.zip.ZipOutputStream

/**
 * Explicit lifecycle states for every shutter operation from press to terminal publication or failure.
 */
internal enum class CaptureState {
    IDLE,
    REJECTED,
    PRECAPTURE,
    ACQUIRING,
    PAIRING,
    STAGING,
    QUEUED,
    PROCESSING,
    PUBLISHED,
    PUBLISHED_FALLBACK,
    FAILED,
    CANCELLED;

    val isTerminal: Boolean
        get() = this == REJECTED || this == PUBLISHED || this == PUBLISHED_FALLBACK ||
            this == FAILED || this == CANCELLED
}

/**
 * Immutable tag attached to every still/burst CaptureRequest so Camera2 callbacks
 * match by explicit captureId + session generation instead of object identity alone.
 */
internal data class CaptureRequestTag(
    val captureId: String,
    val generation: Int,
    val frameIndex: Int,
    val isShortBracket: Boolean
)

internal object CaptureIdGenerator {
    private val seq = AtomicLong(0L)
    fun next(nowMs: Long = System.currentTimeMillis()): String = "cap-$nowMs-${seq.incrementAndGet()}"
}

/**
 * Per-capture structured lifecycle tracker that records every stage transition, Camera2 count,
 * timestamp pairing outcome, ImageReader pressure, ZSL/queue state, native/Vulkan status,
 * storage publication outcome, and stage durations for persistent diagnostics.
 *
 * Excludes all private image data (no pixels, thumbnails, GPS, or photo content).
 */
internal class CaptureLifecycleRecord(
    val captureId: String,
    val sessionGeneration: Int,
    val openCameraId: String,
    val physicalCameraId: String?,
    val routeKey: String,
    val focalLengthMm: Float?,
    val equivFocalMm: Int?,
    val mode: String,
    val computationalMode: String,
    val captureFormat: String,
    val startedWallMs: Long = System.currentTimeMillis(),
    val startedElapsedMs: Long = 0L
) {
    @Volatile var state: CaptureState = CaptureState.IDLE
        private set
    @Volatile var activePhysicalId: String? = null
    @Volatile var requestedIso: Int? = null
    @Volatile var requestedShutterNs: Long? = null
    @Volatile var effectiveIso: Int? = null
    @Volatile var effectiveShutterNs: Long? = null

    @Volatile var requestedFrames: Int = 1
    @Volatile var requestedBaseFrames: Int = 1
    @Volatile var requestedShortFrames: Int = 0
    @Volatile var requestsSubmitted: Int = 0
    @Volatile var captureStartedCount: Int = 0
    @Volatile var resultsReceived: Int = 0
    @Volatile var imagesReceived: Int = 0
    @Volatile var matchedFrames: Int = 0
    @Volatile var failedFrames: Int = 0
    @Volatile var bufferLostCount: Int = 0
    @Volatile var timestampPairingFailures: Int = 0

    @Volatile var imageReaderOutstanding: Int = 0
    @Volatile var imageReaderPeakOutstanding: Int = 0
    @Volatile var imageReaderMaxImages: Int = 0

    @Volatile var zslEnabled: Boolean = false
    @Volatile var zslStreaming: Boolean = false
    @Volatile var zslPreFramesUsed: Int = 0
    @Volatile var zslRejectedCount: Int = 0
    @Volatile var queueDepthAtStart: Int = 0
    @Volatile var stagingCountAtStart: Int = 0

    @Volatile var nativeBackendRequested: String? = null
    @Volatile var nativeBackendUsed: String? = null
    @Volatile var nativeStatus: String? = null
    @Volatile var fallbackUsed: String? = null
    @Volatile var storageResult: String? = null
    @Volatile var folderId: String? = null

    @Volatile var failureReason: String? = null
    @Volatile var recoveryOutcome: String? = null

    // Stage-specific durations in milliseconds
    @Volatile var precaptureMs: Long? = null
    @Volatile var acquisitionMs: Long? = null
    @Volatile var stagingDngMs: Long? = null
    @Volatile var provisionalMs: Long? = null
    @Volatile var spillEnqueueMs: Long? = null
    @Volatile var queueWaitMs: Long? = null
    @Volatile var nativeProcessMs: Long? = null
    @Volatile var storagePublishMs: Long? = null
    @Volatile var totalMs: Long? = null

    private val timeline = mutableListOf<String>()

    @Synchronized
    fun transition(newState: CaptureState, detail: String = "", nowElapsedMs: Long = startedElapsedMs) {
        state = newState
        val dt = (nowElapsedMs - startedElapsedMs).coerceAtLeast(0L)
        if (timeline.size < 32) {
            timeline.add(if (detail.isNotBlank()) "+${dt}ms ${newState.name}: $detail" else "+${dt}ms ${newState.name}")
        }
    }

    @Synchronized
    fun noteReaderOutstanding(current: Int, maxImages: Int) {
        imageReaderOutstanding = current
        imageReaderMaxImages = maxImages
        if (current > imageReaderPeakOutstanding) imageReaderPeakOutstanding = current
    }

    @Synchronized
    fun toJson(phaseTag: String = "terminal"): JSONObject {
        val stages = JSONObject()
            .put("precaptureMs", precaptureMs ?: JSONObject.NULL)
            .put("acquisitionMs", acquisitionMs ?: JSONObject.NULL)
            .put("stagingDngMs", stagingDngMs ?: JSONObject.NULL)
            .put("provisionalMs", provisionalMs ?: JSONObject.NULL)
            .put("spillEnqueueMs", spillEnqueueMs ?: JSONObject.NULL)
            .put("queueWaitMs", queueWaitMs ?: JSONObject.NULL)
            .put("nativeProcessMs", nativeProcessMs ?: JSONObject.NULL)
            .put("storagePublishMs", storagePublishMs ?: JSONObject.NULL)
            .put("totalMs", totalMs ?: JSONObject.NULL)

        return JSONObject()
            .put("type", "capture")
            .put("recordPhase", phaseTag)
            .put("timestampUtc", utcIso8601(startedWallMs))
            .put("epochMs", startedWallMs)
            .put("captureId", captureId)
            .put("sessionGeneration", sessionGeneration)
            .put("openCameraId", openCameraId)
            .put("physicalCameraId", physicalCameraId ?: JSONObject.NULL)
            .put("activePhysicalId", activePhysicalId ?: JSONObject.NULL)
            .put("routeKey", routeKey)
            .put("focalLengthMm", focalLengthMm?.toDouble() ?: JSONObject.NULL)
            .put("equivFocalMm", equivFocalMm ?: JSONObject.NULL)
            .put("mode", mode)
            .put("computationalMode", computationalMode)
            .put("captureFormat", captureFormat)
            .put("requestedIso", requestedIso ?: JSONObject.NULL)
            .put("requestedShutterNs", requestedShutterNs ?: JSONObject.NULL)
            .put("effectiveIso", effectiveIso ?: JSONObject.NULL)
            .put("effectiveShutterNs", effectiveShutterNs ?: JSONObject.NULL)
            .put("requestedFrames", requestedFrames)
            .put("requestedBaseFrames", requestedBaseFrames)
            .put("requestedShortFrames", requestedShortFrames)
            .put("requestsSubmitted", requestsSubmitted)
            .put("captureStartedCount", captureStartedCount)
            .put("resultsReceived", resultsReceived)
            .put("imagesReceived", imagesReceived)
            .put("matchedFrames", matchedFrames)
            .put("failedFrames", failedFrames)
            .put("bufferLostCount", bufferLostCount)
            .put("timestampPairingFailures", timestampPairingFailures)
            .put("imageReaderOutstanding", imageReaderOutstanding)
            .put("imageReaderPeakOutstanding", imageReaderPeakOutstanding)
            .put("imageReaderMaxImages", imageReaderMaxImages)
            .put("zslEnabled", zslEnabled)
            .put("zslStreaming", zslStreaming)
            .put("zslPreFramesUsed", zslPreFramesUsed)
            .put("zslRejectedCount", zslRejectedCount)
            .put("queueDepthAtStart", queueDepthAtStart)
            .put("stagingCountAtStart", stagingCountAtStart)
            .put("state", state.name)
            .put("terminalOutcome", state.name)
            .put("nativeBackendRequested", nativeBackendRequested ?: JSONObject.NULL)
            .put("nativeBackendUsed", nativeBackendUsed ?: JSONObject.NULL)
            .put("nativeStatus", nativeStatus ?: JSONObject.NULL)
            .put("fallbackUsed", fallbackUsed ?: JSONObject.NULL)
            .put("storageResult", storageResult ?: JSONObject.NULL)
            .put("folderId", folderId ?: JSONObject.NULL)
            .put("failureReason", failureReason ?: JSONObject.NULL)
            .put("recoveryOutcome", recoveryOutcome ?: JSONObject.NULL)
            .put("stageMs", stages)
            .put("timeline", JSONArray(timeline))
    }

    companion object {
        internal fun utcIso8601(epochMs: Long): String {
            val fmt = SimpleDateFormat("yyyy-MM-dd'T'HH:mm:ss.SSS'Z'", Locale.US)
            fmt.timeZone = TimeZone.getTimeZone("UTC")
            return fmt.format(Date(epochMs))
        }
    }
}

/**
 * Bounded, persistent, crash-safe JSONL diagnostic logger stored in app-private storage.
 *
 * - Survives failed captures, crashes, and app restarts.
 * - Excludes all private image data (no pixels, thumbnails, or GPS).
 * - Strictly bounded via single-generation rotation (`maxBytes` per file, <= 2 * maxBytes total).
 * - Exportable into diagnostic ZIP even when zero photographs were saved.
 */
internal class CaptureDiagnosticsLog(
    private val logDir: File,
    private val maxBytes: Long = 512L * 1024L
) {
    private val lock = Any()
    val currentFile: File get() = File(logDir, "capture_diagnostics.jsonl")
    val previousFile: File get() = File(logDir, "capture_diagnostics.prev.jsonl")

    fun recordCapture(record: CaptureLifecycleRecord, phaseTag: String = "terminal") {
        appendLine(record.toJson(phaseTag))
    }

    fun recordCaptureUpdate(
        captureId: String,
        state: CaptureState,
        folderId: String? = null,
        nativeBackendRequested: String? = null,
        nativeBackendUsed: String? = null,
        nativeStatus: String? = null,
        fallbackUsed: String? = null,
        storageResult: String? = null,
        failureReason: String? = null,
        recoveryOutcome: String? = null,
        queueWaitMs: Long? = null,
        nativeProcessMs: Long? = null,
        storagePublishMs: Long? = null,
        totalMs: Long? = null
    ) {
        val now = System.currentTimeMillis()
        val obj = JSONObject()
            .put("type", "capture_completion")
            .put("timestampUtc", CaptureLifecycleRecord.utcIso8601(now))
            .put("epochMs", now)
            .put("captureId", captureId)
            .put("state", state.name)
            .put("terminalOutcome", state.name)
            .put("folderId", folderId ?: JSONObject.NULL)
            .put("nativeBackendRequested", nativeBackendRequested ?: JSONObject.NULL)
            .put("nativeBackendUsed", nativeBackendUsed ?: JSONObject.NULL)
            .put("nativeStatus", nativeStatus ?: JSONObject.NULL)
            .put("fallbackUsed", fallbackUsed ?: JSONObject.NULL)
            .put("storageResult", storageResult ?: JSONObject.NULL)
            .put("failureReason", failureReason ?: JSONObject.NULL)
            .put("recoveryOutcome", recoveryOutcome ?: JSONObject.NULL)
            .put(
                "stageMs",
                JSONObject()
                    .put("queueWaitMs", queueWaitMs ?: JSONObject.NULL)
                    .put("nativeProcessMs", nativeProcessMs ?: JSONObject.NULL)
                    .put("storagePublishMs", storagePublishMs ?: JSONObject.NULL)
                    .put("totalMs", totalMs ?: JSONObject.NULL)
            )
        appendLine(obj)
    }

    fun recordEvent(category: String, message: String, fields: JSONObject? = null) {
        val now = System.currentTimeMillis()
        val obj = JSONObject()
            .put("type", "event")
            .put("category", category)
            .put("timestampUtc", CaptureLifecycleRecord.utcIso8601(now))
            .put("epochMs", now)
            .put("message", message)
        if (fields != null && fields.length() > 0) {
            obj.put("data", fields)
        }
        appendLine(obj)
    }

    private fun appendLine(obj: JSONObject) {
        val line = (obj.toString() + "\n").toByteArray(Charsets.UTF_8)
        synchronized(lock) {
            runCatching {
                if (!logDir.exists()) logDir.mkdirs()
                val cur = currentFile
                if (cur.isFile && cur.length() + line.size > maxBytes) {
                    val prev = previousFile
                    if (prev.exists()) prev.delete()
                    cur.renameTo(prev)
                }
                FileOutputStream(cur, true).use { fos ->
                    fos.write(line)
                    fos.flush()
                }
            }
        }
    }

    fun readEntries(): List<JSONObject> = synchronized(lock) {
        val out = mutableListOf<JSONObject>()
        for (f in listOf(previousFile, currentFile)) {
            if (!f.isFile) continue
            runCatching {
                f.forEachLine(Charsets.UTF_8) { raw ->
                    val trimmed = raw.trim()
                    if (trimmed.isNotEmpty()) {
                        runCatching { out.add(JSONObject(trimmed)) }
                    }
                }
            }
        }
        out
    }

    fun entryCount(): Int = synchronized(lock) {
        var count = 0
        for (f in listOf(previousFile, currentFile)) {
            if (!f.isFile) continue
            runCatching {
                f.forEachLine(Charsets.UTF_8) { if (it.isNotBlank()) count++ }
            }
        }
        count
    }

    fun buildSummaryJson(): JSONObject {
        val entries = readEntries()
        val captureOutcomes = LinkedHashMap<String, JSONObject>()
        val recentFailures = mutableListOf<JSONObject>()
        val recentDiscovery = mutableListOf<JSONObject>()
        val recentRouteEvents = mutableListOf<JSONObject>()
        var rejectedCount = 0
        var publishedCount = 0
        var fallbackCount = 0
        var failedCount = 0
        var cancelledCount = 0
        var recoveryEvents = 0

        for (e in entries) {
            when (e.optString("type")) {
                "capture", "capture_completion" -> {
                    val cid = e.optString("captureId")
                    if (cid.isNotBlank()) {
                        val merged = captureOutcomes[cid]?.let { prev ->
                            JSONObject(prev.toString()).apply {
                                val keys = e.keys()
                                while (keys.hasNext()) {
                                    val k = keys.next()
                                    val v = e.get(k)
                                    if (v !== JSONObject.NULL) put(k, v)
                                }
                            }
                        } ?: e
                        captureOutcomes[cid] = merged
                    }
                }
                "event" -> {
                    when (e.optString("category")) {
                        "discovery" -> recentDiscovery.add(e)
                        "route", "lens" -> recentRouteEvents.add(e)
                        "recovery" -> recoveryEvents++
                    }
                }
            }
        }

        for (cap in captureOutcomes.values) {
            when (cap.optString("terminalOutcome")) {
                CaptureState.PUBLISHED.name -> publishedCount++
                CaptureState.PUBLISHED_FALLBACK.name -> fallbackCount++
                CaptureState.REJECTED.name -> {
                    rejectedCount++
                    recentFailures.add(cap)
                }
                CaptureState.FAILED.name -> {
                    failedCount++
                    recentFailures.add(cap)
                }
                CaptureState.CANCELLED.name -> {
                    cancelledCount++
                    recentFailures.add(cap)
                }
            }
        }

        return JSONObject()
            .put("generatedUtc", CaptureLifecycleRecord.utcIso8601(System.currentTimeMillis()))
            .put("totalLogEntries", entries.size)
            .put("uniqueCapturesTracked", captureOutcomes.size)
            .put("publishedCount", publishedCount)
            .put("fallbackPublishedCount", fallbackCount)
            .put("failedCount", failedCount)
            .put("rejectedCount", rejectedCount)
            .put("cancelledCount", cancelledCount)
            .put("sessionRecoveryEvents", recoveryEvents)
            .put("recentFailures", JSONArray(recentFailures.takeLast(25)))
            .put("recentDiscoveryEvents", JSONArray(recentDiscovery.takeLast(15)))
            .put("recentRouteEvents", JSONArray(recentRouteEvents.takeLast(25)))
    }

    fun writeToZip(z: ZipOutputStream) {
        synchronized(lock) {
            val prev = previousFile
            if (prev.isFile) {
                z.putNextEntry(ZipEntry("capture_diagnostics.prev.jsonl"))
                prev.inputStream().use { it.copyTo(z) }
                z.closeEntry()
            }
            val cur = currentFile
            z.putNextEntry(ZipEntry("capture_diagnostics.jsonl"))
            if (cur.isFile) {
                cur.inputStream().use { it.copyTo(z) }
            }
            z.closeEntry()
        }
        val summary = buildSummaryJson().toString(2).toByteArray(Charsets.UTF_8)
        z.putNextEntry(ZipEntry("diagnostics_summary.json"))
        z.write(summary)
        z.closeEntry()
    }
}

/**
 * Pure timestamp-indexed RAW frame matcher used by single-frame capture so stray ZSL/repeating
 * RAW frames NEVER overwrite or destroy the genuine still frame before CaptureResult arrives.
 */
internal class SingleFrameRawMatcher<T>(
    private val maxPendingImages: Int = 3,
    private val onClose: (T) -> Unit,
    private val onRouteStrayZsl: (T) -> Unit = onClose
) {
    private val expectedTimestamps = LinkedHashSet<Long>()
    private val pendingImages = LinkedHashMap<Long, T>()
    private var resultTimestamp: Long? = null
    var matchedTimestamp: Long? = null
        private set
    var pairingFailures: Int = 0
        private set

    fun onCaptureStarted(timestampNs: Long) {
        expectedTimestamps.add(timestampNs)
    }

    /**
     * Ingests an arriving RAW image. Returns the matched image handle if its timestamp matches
     * an already-delivered CaptureResult; otherwise buffers or routes stray ZSL frames safely.
     */
    fun onImage(timestampNs: Long, image: T, zslStreaming: Boolean): T? {
        if (matchedTimestamp != null) {
            onClose(image)
            return null
        }
        val expectedResultTs = resultTimestamp
        if (expectedResultTs != null) {
            if (timestampNs == expectedResultTs) {
                matchedTimestamp = timestampNs
                closeAllPending()
                return image
            }
            if (zslStreaming && timestampNs !in expectedTimestamps) {
                onRouteStrayZsl(image)
            } else {
                pairingFailures++
                onClose(image)
            }
            return null
        }
        if (expectedTimestamps.isNotEmpty() && timestampNs !in expectedTimestamps) {
            if (zslStreaming) onRouteStrayZsl(image) else onClose(image)
            return null
        }
        if (pendingImages.size >= maxPendingImages) {
            val victim = pendingImages.keys.firstOrNull { it !in expectedTimestamps }
                ?: pendingImages.keys.first()
            if (victim in expectedTimestamps) pairingFailures++
            pendingImages.remove(victim)?.let(onClose)
        }
        pendingImages[timestampNs] = image
        return null
    }

    /**
     * Ingests the CaptureResult's SENSOR_TIMESTAMP. Returns the matched buffered image if already
     * received, closing any remaining stale buffered images; otherwise waits for the image.
     */
    fun onResult(timestampNs: Long): T? {
        if (matchedTimestamp != null) return null
        resultTimestamp = timestampNs
        val hit = pendingImages.remove(timestampNs)
        if (hit != null) {
            matchedTimestamp = timestampNs
            closeAllPending()
            return hit
        }
        val stale = pendingImages.keys.filter { it < timestampNs }
        for (k in stale) {
            pendingImages.remove(k)?.let(onClose)
        }
        return null
    }

    fun pendingCount(): Int = pendingImages.size

    fun closeAllPending() {
        val copy = pendingImages.values.toList()
        pendingImages.clear()
        for (img in copy) onClose(img)
    }
}

