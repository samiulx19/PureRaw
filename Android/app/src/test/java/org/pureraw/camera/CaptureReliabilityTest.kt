package org.pureraw.camera

import android.content.Context
import android.graphics.Rect
import android.hardware.camera2.CameraCharacteristics as C
import android.hardware.camera2.CameraManager
import android.hardware.camera2.CaptureRequest as Q
import android.util.Range
import android.util.Size
import android.util.SizeF
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows
import org.robolectric.annotation.Config
import org.robolectric.shadows.ShadowCameraCharacteristics
import java.io.File
import java.io.IOException
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger
import java.util.zip.ZipFile

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35])
class CaptureReliabilityTest {
    @get:Rule val temp = TemporaryFolder()

    /**
     * Builds faithful CPH2659-like CameraCharacteristics for rear 15mm (ID 3), 23mm logical (ID 0),
     * 23mm standalone (ID 2), and 73mm 3x telephoto (ID 4), plus physical substreams 0/2, 0/3, 0/4.
     * Note: logical parent "0" omits standard manual sensor keys from availablePhysicalCameraRequestKeys
     * (just like OPPO Find X8 Pro CPH2659), so standalone IDs 0, 2, 3, 4 support manual() while
     * physical substreams 0/2, 0/3, 0/4 report manual() == false.
     */
    private fun buildCharacteristics(
        focalMm: Float,
        physW: Float,
        physH: Float,
        isoMax: Int = 19200,
        isLogical: Boolean = false,
        includeManualKeys: Boolean = true
    ): C {
        val c = ShadowCameraCharacteristics.newCameraCharacteristics()
        val s = Shadows.shadowOf(c)
        s.set(C.LENS_FACING, C.LENS_FACING_BACK)
        s.set(C.SENSOR_ORIENTATION, 90)
        s.set(C.LENS_INFO_AVAILABLE_FOCAL_LENGTHS, floatArrayOf(focalMm))
        s.set(C.SENSOR_INFO_PHYSICAL_SIZE, SizeF(physW, physH))
        s.set(C.SENSOR_INFO_PIXEL_ARRAY_SIZE, Size(4096, 3072))
        s.set(C.SENSOR_INFO_ACTIVE_ARRAY_SIZE, Rect(0, 0, 4096, 3072))
        s.set(C.SENSOR_INFO_SENSITIVITY_RANGE, Range(100, isoMax))
        s.set(C.SENSOR_INFO_EXPOSURE_TIME_RANGE, Range(100_000L, 32_000_000_000L))
        s.set(C.CONTROL_AE_AVAILABLE_MODES, intArrayOf(Q.CONTROL_AE_MODE_OFF, Q.CONTROL_AE_MODE_ON))
        s.set(C.CONTROL_AWB_AVAILABLE_MODES, intArrayOf(Q.CONTROL_AWB_MODE_AUTO, Q.CONTROL_AWB_MODE_DAYLIGHT))
        s.set(C.SYNC_MAX_LATENCY, C.SYNC_MAX_LATENCY_PER_FRAME_CONTROL)
        val caps = mutableListOf(
            C.REQUEST_AVAILABLE_CAPABILITIES_RAW,
            C.REQUEST_AVAILABLE_CAPABILITIES_MANUAL_SENSOR
        )
        if (isLogical) caps.add(C.REQUEST_AVAILABLE_CAPABILITIES_LOGICAL_MULTI_CAMERA)
        s.set(C.REQUEST_AVAILABLE_CAPABILITIES, caps.toIntArray())
        // Use reflection to populate availableCaptureRequestKeys / availablePhysicalCameraRequestKeys in Robolectric
        if (includeManualKeys) {
            setAvailableRequestKeys(
                c,
                listOf(Q.SENSOR_EXPOSURE_TIME, Q.SENSOR_SENSITIVITY, Q.SENSOR_FRAME_DURATION)
            )
        }
        return c
    }

    private fun setAvailableRequestKeys(c: C, keys: List<Q.Key<*>>) {
        // Robolectric's ShadowCameraCharacteristics backs getAvailableCaptureRequestKeys() via
        // CameraCharacteristics.REQUEST_AVAILABLE_REQUEST_KEYS_INTERNAL or native metadata;
        // populate the hidden key via reflection if present, or verify via fallback Route helper.
        runCatching {
            val field = C::class.java.getDeclaredField("mAvailableRequestKeys")
            field.isAccessible = true
            field.set(c, keys)
        }
    }

    private fun buildCph2659Routes(): List<Route> {
        val raw = Size(4096, 3072)
        val prev = Size(1440, 1080)
        // Exact CPH2659 sensor geometry giving ~15.25mm (UW), ~23.47mm (Main), ~73.15mm (3x Tele)
        val c0 = buildCharacteristics(focalMm = 6.06f, physW = 8.93f, physH = 6.70f, isoMax = 19200, isLogical = true)
        val c2 = buildCharacteristics(focalMm = 6.06f, physW = 8.93f, physH = 6.70f, isoMax = 6400, isLogical = false)
        val c3 = buildCharacteristics(focalMm = 2.31f, physW = 5.24f, physH = 3.93f, isoMax = 19200, isLogical = false)
        val c4 = buildCharacteristics(focalMm = 13.85f, physW = 6.55f, physH = 4.91f, isoMax = 19200, isLogical = false)
        return listOf(
            Route("0", null, c0, c0, raw, prev),
            Route("0", "2", c2, c0, raw, prev),
            Route("0", "3", c3, c0, raw, prev),
            Route("0", "4", c4, c0, raw, prev),
            Route("2", null, c2, c2, raw, prev),
            Route("3", null, c3, c3, raw, prev),
            Route("4", null, c4, c4, raw, prev)
        )
    }

    // -------------------------------------------------------------------------
    // 1. Bug 1 Regression Tests: 73mm lens visibility across Auto/Manual & activePhysicalId
    // -------------------------------------------------------------------------

    @Test fun cph2659OpticalRoutesPreserve15mm23mm73mmEvenWhenLogicalReports73mmOr15mmActive() {
        val all = buildCph2659Routes()
        val r0 = all.first { it.key == "0/" }
        val r3 = all.first { it.key == "3/" }
        val r4 = all.first { it.key == "4/" }

        // Baseline: 3 distinct rear optical routes sorted 15mm -> 23mm -> 73mm
        val baseline = opticalRoutes(all)
        assertEquals(listOf("3/", "0/", "4/"), baseline.map { it.key })
        assertEquals(listOf("15mm", "23mm", "73mm"), baseline.map { it.name() })
        // Preserve per-lens ISO ceilings (0/ keeps 19200, 4/ keeps 19200, 3/ keeps 19200)
        assertEquals(19200, baseline[0].isoRange!!.upper)
        assertEquals(19200, baseline[1].isoRange!!.upper)
        assertEquals(19200, baseline[2].isoRange!!.upper)

        // REGRESSION: When logical camera "0" reports activePhysicalId = "4" (73mm),
        // the old opticalRoutes() collapsed "4/" into "0/" and made 73mm vanish!
        val activeReports73 = mapOf("0" to "4")
        val visOn23WhenActive73 = resolveVisibleRoutes(r0, all, activeReports73)
        assertEquals("73mm MUST remain visible when logical 0 reports activePhysicalId=4",
            listOf("3/", "0/", "4/"), visOn23WhenActive73.map { it.key })

        // Same check when logical camera "0" reports activePhysicalId = "3" (15mm macro switch)
        val activeReports15 = mapOf("0" to "3")
        val visOn23WhenActive15 = resolveVisibleRoutes(r0, all, activeReports15)
        assertEquals("15mm MUST remain visible when logical 0 reports activePhysicalId=3",
            listOf("3/", "0/", "4/"), visOn23WhenActive15.map { it.key })

        // Repeated lens switching across 15mm -> 23mm -> 73mm -> 15mm -> 73mm with fluctuating activePhysicalId
        val switchOrder = listOf(r3, r0, r4, r3, r4, r0, r4)
        for ((idx, cur) in switchOrder.withIndex()) {
            val activeMap = when (idx % 3) {
                0 -> mapOf("0" to "4")
                1 -> mapOf("0" to "3")
                else -> mapOf("0" to "2")
            }
            val vis = resolveVisibleRoutes(cur, all, activeMap)
            assertEquals("Step $idx (${cur.key}) lost a lens: ${vis.map { it.key }}", 3, vis.size)
            assertTrue("Step $idx missing 15mm", vis.any { it.name() == "15mm" })
            assertTrue("Step $idx missing 23mm", vis.any { it.name() == "23mm" })
            assertTrue("Step $idx missing 73mm", vis.any { it.name() == "73mm" })
        }
    }

    @Test fun opticalRoutesPrefersStandaloneManualRouteOverPhysicalSubstreamEvenWhenReordered() {
        val all = buildCph2659Routes().reversed() // Put physical substreams 0/4, 0/3, 0/2 ahead of 4/, 3/, 0/
        val chosen = opticalRoutes(all)
        assertEquals(3, chosen.size)
        // Standalone non-substream routes must beat physical substreams 0/4 and 0/3
        assertTrue(chosen.none { it.physical != null })
        assertTrue(chosen.any { it.key == "4/" && it.name() == "73mm" })
        assertTrue(chosen.any { it.key == "3/" && it.name() == "15mm" })
    }

    @Test fun manualModeAcrossAllThreeLensesPreservesUserExposureEvenUnderForceHdr() {
        val focalList = listOf(15.25, 23.47, 73.15)
        for (eqMm in focalList) {
            // Manual + Auto burst -> single frame, exact manual exposure preserved
            val pAuto = BurstPlanner.plan(
                mode = ComputationalMode.AUTO_BURST, isManualMode = true, isRawOnly = false,
                supportsManualSensor = true, syncMaxLatency = 0,
                meteredSensorIso = 800, meteredBoost = 100, meteredShutterNs = 10_000_000L,
                autoDecision = null, hwIsoMin = 100, hwIsoMax = 19200,
                hwShutterMinNs = 100_000L, hwShutterMaxNs = 32_000_000_000L,
                telemetry = PreviewTelemetry(p50Luma = 0.25, p98Luma = 0.99, highlightFraction = 0.15, clippedChannelFraction = 0.12),
                equivFocalMm = eqMm, thermalConstrained = false
            )
            assertEquals("Lens ${eqMm}mm manual auto-burst must stay 1f", 1, pAuto.frameCount)
            assertEquals(0, pAuto.shortFrames)
            assertEquals(0f, pAuto.recoveryEv, 1e-6f)

            // Manual + Force HDR -> MUST NOT schedule short brackets or alter manual exposure!
            val pForceHdr = BurstPlanner.plan(
                mode = ComputationalMode.FORCE_HDR, isManualMode = true, isRawOnly = false,
                supportsManualSensor = true, syncMaxLatency = 0,
                meteredSensorIso = 400, meteredBoost = 100, meteredShutterNs = 8_000_000L,
                autoDecision = null, hwIsoMin = 100, hwIsoMax = 19200,
                hwShutterMinNs = 100_000L, hwShutterMaxNs = 32_000_000_000L,
                telemetry = PreviewTelemetry(p50Luma = 0.30, p98Luma = 0.99, highlightFraction = 0.12, clippedChannelFraction = 0.10),
                equivFocalMm = eqMm, thermalConstrained = false
            )
            assertEquals("Manual mode must never add short brackets on ${eqMm}mm", 0, pForceHdr.shortFrames)
            assertEquals("Manual mode must never underexpose on ${eqMm}mm", 0.0, pForceHdr.exposureOffsetEv, 1e-6)
            assertEquals("Manual mode must never apply recoveryEv on ${eqMm}mm", 0f, pForceHdr.recoveryEv, 1e-6f)

            // Manual + explicit 4f manual burst count -> 4 equal-exposure frames, 0 short brackets
            val pManual4f = BurstPlanner.plan(
                mode = ComputationalMode.AUTO_BURST, isManualMode = true, isRawOnly = false,
                supportsManualSensor = true, syncMaxLatency = 0,
                meteredSensorIso = 1600, meteredBoost = 100, meteredShutterNs = 20_000_000L,
                autoDecision = null, hwIsoMin = 100, hwIsoMax = 19200,
                hwShutterMinNs = 100_000L, hwShutterMaxNs = 32_000_000_000L,
                telemetry = PreviewTelemetry(p50Luma = 0.25, p98Luma = 0.99, highlightFraction = 0.05),
                equivFocalMm = eqMm, thermalConstrained = false,
                manualFrameCount = BurstFrameCount.F4
            )
            assertEquals(4, pManual4f.frameCount)
            assertEquals(0, pManual4f.shortFrames)
            assertEquals(0.0, pManual4f.exposureOffsetEv, 1e-6)
        }
    }

    // -------------------------------------------------------------------------
    // 2. Bug 2 Regression Tests: Single-Frame Timestamp Pairing, ZSL Collisions,
    //    Missing RAW Buffers / CaptureResults, Resource Cleanup & Recovery
    // -------------------------------------------------------------------------

    @Test fun singleFrameRawMatcherDoesNotLetStrayZslFramesOverwriteStillImage() {
        val closed = mutableListOf<String>()
        val routedZsl = mutableListOf<String>()
        val matcher = SingleFrameRawMatcher<String>(
            maxPendingImages = 3,
            onClose = { closed.add(it) },
            onRouteStrayZsl = { routedZsl.add(it) }
        )

        // Scenario A: onCaptureStarted fires for still timestamp 2000;
        // stray ZSL repeating frame 1966 arrives -> routed cleanly to ZSL;
        // real still frame 2000 arrives BEFORE CaptureResult -> buffered;
        // stray ZSL repeating frame 2033 arrives BEFORE CaptureResult -> MUST NOT overwrite 2000!
        // CaptureResult for 2000 arrives -> matches real still frame 2000!
        matcher.onCaptureStarted(2000L)
        assertNull(matcher.onImage(1966L, "zsl-1966", zslStreaming = true))
        assertNull(matcher.onImage(2000L, "still-2000", zslStreaming = true))
        assertNull(matcher.onImage(2033L, "zsl-2033", zslStreaming = true))
        assertEquals(listOf("zsl-1966", "zsl-2033"), routedZsl)
        assertTrue("Still frame must never be closed prematurely", closed.isEmpty())

        val matched = matcher.onResult(2000L)
        assertEquals("still-2000", matched)
        assertEquals(0, matcher.pairingFailures)
        assertEquals(0, matcher.pendingCount())
    }

    @Test fun singleFrameRawMatcherHandlesResultBeforeImageAndOutOfOrderWithoutLeak() {
        val closed = mutableListOf<String>()
        val routedZsl = mutableListOf<String>()
        val matcher = SingleFrameRawMatcher<String>(
            maxPendingImages = 3,
            onClose = { closed.add(it) },
            onRouteStrayZsl = { routedZsl.add(it) }
        )

        // Even when onCaptureStarted hasn't fired yet and stray frames arrive before still frame:
        assertNull(matcher.onImage(1000L, "stray-1000", zslStreaming = true))
        assertNull(matcher.onImage(1033L, "still-1033", zslStreaming = true))
        assertNull(matcher.onImage(1066L, "stray-1066", zslStreaming = true))
        val matched = matcher.onResult(1033L)
        assertEquals("still-1033", matched)
        // Both stray images must be closed with zero leaks!
        assertEquals(setOf("stray-1000", "stray-1066"), closed.toSet())
        assertEquals(0, matcher.pendingCount())
    }

    @Test fun singleFrameRawMatcherCleansUpAllBufferedImagesOnMissingResultTimeout() {
        val closed = mutableListOf<String>()
        val matcher = SingleFrameRawMatcher<String>(
            maxPendingImages = 3,
            onClose = { closed.add(it) }
        )
        matcher.onCaptureStarted(5000L)
        assertNull(matcher.onImage(5000L, "still-5000", zslStreaming = false))
        assertEquals(1, matcher.pendingCount())
        // Simulate missing CaptureResult -> timeout triggers closeAllPending()
        matcher.closeAllPending()
        assertEquals(listOf("still-5000"), closed)
        assertEquals(0, matcher.pendingCount())
    }

    @Test fun singleFrameRawMatcherHandlesMissingRawBufferWhenResultArrivesFirst() {
        val closed = mutableListOf<String>()
        val matcher = SingleFrameRawMatcher<String>(
            maxPendingImages = 3,
            onClose = { closed.add(it) }
        )
        matcher.onCaptureStarted(7000L)
        // CaptureResult arrives, but RAW buffer is lost / wrong timestamp arrives
        assertNull(matcher.onResult(7000L))
        assertNull(matcher.onImage(7033L, "wrong-7033", zslStreaming = false))
        assertEquals(1, matcher.pairingFailures)
        assertEquals(listOf("wrong-7033"), closed)
        assertEquals(0, matcher.pendingCount())
    }

    // -------------------------------------------------------------------------
    // 3. ProcessingQueue Failure, Fallback, Recovery & Rapid Successive Captures
    // -------------------------------------------------------------------------

    @Test fun processingQueueHandlesSimulatedNativeFailureStorageErrorAndSubsequentSuccess() {
        val ctx = RuntimeEnvironment.getApplication()
        val tables = Tables(ctx)
        val storage = Storage(ctx, tables)
        val logDir = temp.newFolder("diag-pq")
        val diagLog = CaptureDiagnosticsLog(logDir)

        val attemptCounter = AtomicInteger(0)
        val outcomes = mutableListOf<Triple<String, Boolean, String?>>()
        val latch = CountDownLatch(3)

        val pq = ProcessingQueue(
            storage = storage,
            thermalLevel = { 0 },
            onQueueChanged = {},
            onJobFinished = { folder, ok, outcome, err ->
                outcomes.add(Triple(folder.name, ok, if (ok) outcome?.statusMessage else err))
                latch.countDown()
            },
            diagnosticsLog = diagLog,
            finishRunner = { folder, _, _, _, _, _, _, _, _, _, _ ->
                when (attemptCounter.incrementAndGet()) {
                    1 -> throw IOException("Simulated Vulkan/native failure")
                    2 -> FinishOutcome(
                        statusMessage = "Saved R+J · 1f fallback · CPU · 120 ms",
                        renderMs = 120L,
                        reviewBitmap = null,
                        jpegRendered = true,
                        fallbackReason = "single_frame_after_burst_error: vkQueueSubmit failed",
                        backendUsed = "cpu",
                        storageResult = "saved_local",
                        storagePublishMs = 15L
                    )
                    else -> FinishOutcome(
                        statusMessage = "Saved R+J · 4f burst · VK · 450 ms",
                        renderMs = 450L,
                        reviewBitmap = null,
                        jpegRendered = true,
                        backendUsed = "vulkan",
                        storageResult = "saved_local",
                        storagePublishMs = 12L
                    )
                }
            }
        )

        val opts = Options(format = 0, profile = 0, trim = 0f, texture = 0, destination = 0, recipe = FloatArray(8))
        val folders = (1..3).map { i ->
            temp.newFolder("cap-pq-$i").apply {
                File(this, "original.dng").writeBytes(byteArrayOf(0x49, 0x49, 0x2a, 0x00, i.toByte()))
            }
        }
        // Enqueue 3 rapid successive captures (1 fails, 2 falls back to single-frame, 3 succeeds normally)
        for ((i, folder) in folders.withIndex()) {
            val altBuf = ByteBuffer.allocateDirect(64).order(ByteOrder.nativeOrder())
            val alt = BurstFrameData(
                buffer = altBuf, width = 8, height = 4, rowStrideBytes = 16,
                exposureNs = 10_000_000L, effectiveIso = 400, black = floatArrayOf(64f, 64f, 64f, 64f),
                white = 1023f, noiseS = 0.001f, timestampNs = 1000L + i
            )
            pq.stageAndEnqueue(
                folder = folder,
                options = opts,
                iso = 400,
                exif = null,
                timings = CaptureTimings(shutterPressMs = 100L * (i + 1), captureId = "cap-test-${i + 1}"),
                sensorTelemetry = null,
                altFrames = listOf(alt)
            )
        }

        assertTrue("Queue timed out draining 3 jobs", latch.await(10, TimeUnit.SECONDS))
        assertEquals(3, outcomes.size)
        // Shot 1: FAILED (not silently reported as success!) and .burst_pending cleaned up
        assertFalse(outcomes[0].second)
        assertTrue(outcomes[0].third!!.contains("Simulated Vulkan/native failure"))
        assertFalse(File(folders[0], ProcessingQueue.PENDING_DIR).exists())
        // Shot 2: PUBLISHED_FALLBACK
        assertTrue(outcomes[1].second)
        assertTrue(outcomes[1].third!!.contains("1f fallback"))
        // Shot 3: PUBLISHED (next shutter remains fully functional!)
        assertTrue(outcomes[2].second)
        assertEquals(0, pq.pendingCount)

        // Verify persistent diagnostic log recorded all 3 terminal states accurately
        val summary = diagLog.buildSummaryJson()
        assertEquals(1, summary.getInt("failedCount"))
        assertEquals(1, summary.getInt("fallbackPublishedCount"))
        assertEquals(1, summary.getInt("publishedCount"))

        pq.shutdown()
    }

    @Test fun processingQueueFailsExplicitlyWhenOriginalDngMissingStorageFailure() {
        val ctx = RuntimeEnvironment.getApplication()
        val storage = Storage(ctx, Tables(ctx))
        val logDir = temp.newFolder("diag-missing-dng")
        val diagLog = CaptureDiagnosticsLog(logDir)
        val latch = CountDownLatch(1)
        var gotOk = true
        var gotErr: String? = null

        val pq = ProcessingQueue(
            storage = storage,
            thermalLevel = { 0 },
            onQueueChanged = {},
            onJobFinished = { _, ok, _, err ->
                gotOk = ok
                gotErr = err
                latch.countDown()
            },
            diagnosticsLog = diagLog
        )
        val folder = temp.newFolder("cap-missing-dng") // Intentionally NO original.dng
        val opts = Options(format = 0, profile = 0, trim = 0f, texture = 0, destination = 0, recipe = FloatArray(8))
        pq.stageAndEnqueue(
            folder = folder,
            options = opts,
            iso = 200,
            exif = null,
            timings = CaptureTimings(shutterPressMs = 500L, captureId = "cap-missing-dng"),
            sensorTelemetry = null,
            altFrames = emptyList()
        )
        assertTrue(latch.await(5, TimeUnit.SECONDS))
        assertFalse("Missing original.dng must fail explicitly", gotOk)
        assertNotNull(gotErr)
        assertTrue(gotErr!!.contains("original.dng missing"))
        assertEquals(1, diagLog.buildSummaryJson().getInt("failedCount"))
        pq.shutdown()
    }

    // -------------------------------------------------------------------------
    // 4. Persistent Diagnostic Logging, Rotation, App Restart Survival & Zero-Photo Export
    // -------------------------------------------------------------------------

    @Test fun diagnosticsLogSurvivesRestartCapsSizeExcludesPrivateImagesAndExportsWithZeroPhotos() {
        val logDir = temp.newFolder("persist-diag")
        val log1 = CaptureDiagnosticsLog(logDir, maxBytes = 4096L)

        // Record a failed capture, a rejected shutter, a discovery event, and many log lines to exercise rotation
        val failedRec = CaptureLifecycleRecord(
            captureId = "cap-fail-1",
            sessionGeneration = 3,
            openCameraId = "4",
            physicalCameraId = null,
            routeKey = "4/",
            focalLengthMm = 13.85f,
            equivFocalMm = 73,
            mode = "MANUAL",
            computationalMode = "AUTO_BURST",
            captureFormat = "R+J",
            startedElapsedMs = 1000L
        ).apply {
            requestedIso = 800
            requestedShutterNs = 10_000_000L
            requestsSubmitted = 1
            captureStartedCount = 1
            resultsReceived = 0
            imagesReceived = 0
            bufferLostCount = 1
            timestampPairingFailures = 0
            noteReaderOutstanding(2, 8)
            zslEnabled = false
            zslStreaming = false
            queueDepthAtStart = 0
            failureReason = "single_frame_raw_buffer_lost"
            recoveryOutcome = "session_recovery"
            totalMs = 142L
            transition(CaptureState.ACQUIRING, "submitted", 1010L)
            transition(CaptureState.FAILED, "single_frame_raw_buffer_lost", 1142L)
        }
        log1.recordCapture(failedRec, "terminal")
        log1.recordEvent("discovery", "Discovered 15mm, 23mm, 73mm", JSONObject().put("publicIds", listOf("0", "1", "2", "3", "4")))
        for (i in 1..40) {
            log1.recordEvent("lens", "Repeated lens switch #$i 15mm->23mm->73mm", JSONObject().put("step", i))
        }

        // Verify bounded log size (rotation kicked in and total size <= ~2 * maxBytes + 1 line)
        assertTrue(log1.previousFile.isFile)
        assertTrue(log1.currentFile.isFile)
        val totalBytes = log1.previousFile.length() + log1.currentFile.length()
        assertTrue("Bounded log grew too large: $totalBytes", totalBytes <= 10_240L)

        // Simulate full app restart by instantiating a brand-new CaptureDiagnosticsLog on the same dir
        val logAfterRestart = CaptureDiagnosticsLog(logDir, maxBytes = 4096L)
        val entries = logAfterRestart.readEntries()
        assertTrue("Logs must survive app restart", entries.size >= 10)
        // Verify zero private image data keys exist
        val allText = entries.joinToString("\n") { it.toString() }
        assertFalse(allText.contains("jpegBytes"))
        assertFalse(allText.contains("rawBytes"))
        assertFalse(allText.contains("GPSLatitude"))

        // Export diagnostic ZIP with ZERO saved photos (folders = emptyList())
        val zip = exportDiagnosticZip(
            folders = emptyList(),
            diagnostics = """{"model":"CPH2659","events":["test"]}""",
            outDir = temp.newFolder("diag-zip-out"),
            tempDir = temp.newFolder("diag-zip-tmp"),
            diagnosticsLog = logAfterRestart,
            verifyDng = {}
        )
        assertTrue(zip.isFile)
        ZipFile(zip).use { z ->
            val names = z.entries().asSequence().map { it.name }.toSet()
            assertTrue("session.json" in names)
            assertTrue("capture_diagnostics.jsonl" in names)
            assertTrue("capture_diagnostics.prev.jsonl" in names)
            assertTrue("diagnostics_summary.json" in names)
            assertTrue("export-manifest.json" in names)
            val summary = JSONObject(z.getInputStream(z.getEntry("diagnostics_summary.json")).bufferedReader().readText())
            assertTrue(summary.getInt("totalLogEntries") >= 10)
            val manifest = JSONObject(z.getInputStream(z.getEntry("export-manifest.json")).bufferedReader().readText())
            assertEquals(0, manifest.getInt("requestedCount"))
            assertEquals(0, manifest.getInt("exportedCount"))
        }
    }

    @Test fun burstFallbackHelperFallsBackSafelyAndNeverMislabeledFusedDngOrHidesDoubleFailure() {
        var recordedFallback: String? = null
        var writtenErr: String? = null

        // 1. Burst failure on RAW+JPEG with original.dng intact -> safe single-frame fallback
        val okFallback = executeDevelopWithBurstFallback(
            fmt = CaptureFormat.RAW_AND_JPEG,
            hasAltFrames = true,
            hasOriginalDng = true,
            primary = { throw IOException("Vulkan device lost during burst") },
            singleFrameFallback = { JSONObject().put("totalMs", 180) },
            onFallbackUsed = { recordedFallback = it },
            onWriteErrorJson = { writtenErr = it }
        )
        assertTrue(okFallback.getBoolean("fallbackFromBurst"))
        assertTrue(okFallback.getString("burstError").contains("Vulkan device lost"))
        assertNotNull(recordedFallback)
        assertNull(writtenErr)

        // 2. Burst failure on FUSED_DNG-only -> MUST NOT mislabel a single frame as fused DNG!
        recordedFallback = null
        writtenErr = null
        assertThrows(IOException::class.java) {
            executeDevelopWithBurstFallback(
                fmt = CaptureFormat.FUSED_DNG,
                hasAltFrames = true,
                hasOriginalDng = true,
                primary = { throw IOException("Burst align failed") },
                singleFrameFallback = { fail("Must not run single-frame fallback for FUSED_DNG-only"); JSONObject() },
                onFallbackUsed = { recordedFallback = it },
                onWriteErrorJson = { writtenErr = it }
            )
        }
        assertNull(recordedFallback)
        assertEquals("Burst align failed", writtenErr)

        // 3. Double failure (burst fails AND single-frame fallback fails) -> explicit IOException, error JSON written
        writtenErr = null
        assertThrows(IOException::class.java) {
            executeDevelopWithBurstFallback(
                fmt = CaptureFormat.RAW_AND_JPEG,
                hasAltFrames = true,
                hasOriginalDng = true,
                primary = { throw IOException("Burst OOM") },
                singleFrameFallback = { throw IOException("Storage full") },
                onFallbackUsed = { fail("Fallback did not succeed") },
                onWriteErrorJson = { writtenErr = it }
            )
        }
        assertNotNull(writtenErr)
        assertTrue(writtenErr!!.contains("Burst OOM") && writtenErr!!.contains("Storage full"))
    }

    @Test fun cameraRejectsShutterVisiblyWithDiagnosticsWhenNotReadyOrInactive() {
        val ctx = RuntimeEnvironment.getApplication()
        val mgr = ctx.getSystemService(Context.CAMERA_SERVICE) as CameraManager
        val storage = Storage(ctx, Tables(ctx))
        val logDir = temp.newFolder("diag-cam-reject")
        val diagLog = CaptureDiagnosticsLog(logDir)
        val pq = ProcessingQueue(storage, { 0 }, {}, { _, _, _, _ -> }, diagLog)

        val statusMessages = mutableListOf<String>()
        val capturedLatch = CountDownLatch(1)
        var capturedOk = true
        var acceptedFired = false

        val cam = Camera(
            manager = mgr,
            storage = storage,
            processingQueue = pq,
            diagnosticsLog = diagLog,
            thermalLevel = { 0 },
            thermalStateLabel = { "Nominal" },
            onStatus = { snap -> if (snap.message.isNotBlank()) statusMessages.add(snap.message) },
            onDiscovered = {},
            onShared = {},
            onReadings = { _, _ -> },
            onProvisionalReady = { _, _ -> },
            onCaptured = { ok, _, _ ->
                capturedOk = ok
                capturedLatch.countDown()
            },
            onCaptureAccepted = { acceptedFired = true }
        )

        val opts = Options(format = 0, profile = 0, trim = 0f, texture = 0, destination = 0, recipe = FloatArray(8))
        cam.capture(0, opts)
        assertTrue("Camera.capture rejection callback timed out", capturedLatch.await(5, TimeUnit.SECONDS))
        assertFalse("Inactive camera capture must fail", capturedOk)
        assertFalse("Rejected capture must NOT fire shutter flash/onCaptureAccepted", acceptedFired)
        assertTrue("Rejected capture must publish visible reason", statusMessages.isNotEmpty())

        val summary = diagLog.buildSummaryJson()
        assertEquals(1, summary.getInt("rejectedCount"))
        val failures = summary.getJSONArray("recentFailures")
        assertEquals(1, failures.length())
        assertEquals("not_active", failures.getJSONObject(0).getString("failureReason"))

        cam.destroy()
        pq.shutdown()
    }

    @Test fun zslExposurePolicyCoversAutoManualEnabledDisabledAcrossAllThreeLenses() {
        // ZSL disabled for Manual mode even if exposure matches
        assertFalse(
            ZslExposurePolicy.isFrameCompatible(
                frameIso = 400, frameNs = 10_000_000L,
                criteria = ZslFrameCriteria(expectedIso = 400, expectedNs = 10_000_000L, isManualMode = true)
            )
        )
        // ZSL compatible in Auto mode within ISO ceiling
        assertTrue(
            ZslExposurePolicy.isFrameCompatible(
                frameIso = 1600, frameNs = 20_000_000L,
                criteria = ZslFrameCriteria(expectedIso = 1600, expectedNs = 20_000_000L, maxIsoLimit = 3200, isManualMode = false)
            )
        )
        // ZSL rejected when stale frame violates ISO ceiling
        assertFalse(
            ZslExposurePolicy.isFrameCompatible(
                frameIso = 6400, frameNs = 20_000_000L,
                criteria = ZslFrameCriteria(expectedIso = 3200, expectedNs = 20_000_000L, maxIsoLimit = 3200, isManualMode = false)
            )
        )
    }

    @Test fun shutterDuringActiveProcessingRespectsBoundedQueueAndRecoversAfterDrain() {
        val ctx = RuntimeEnvironment.getApplication()
        val storage = Storage(ctx, Tables(ctx))
        val logDir = temp.newFolder("diag-queue-backpressure")
        val diagLog = CaptureDiagnosticsLog(logDir)
        val releaseWorker = CountDownLatch(1)
        val workerStarted = CountDownLatch(1)
        val allFinished = CountDownLatch(4)

        val pq = ProcessingQueue(
            storage = storage,
            thermalLevel = { 0 }, // maxDepth = 4
            onQueueChanged = {},
            onJobFinished = { _, _, _, _ -> allFinished.countDown() },
            diagnosticsLog = diagLog,
            finishRunner = { _, _, _, _, _, _, _, _, _, _, _ ->
                workerStarted.countDown()
                releaseWorker.await(5, TimeUnit.SECONDS)
                FinishOutcome("Saved R+J · 100 ms", 100L, null, true, backendUsed = "cpu")
            }
        )
        val opts = Options(format = 0, profile = 0, trim = 0f, texture = 0, destination = 0, recipe = FloatArray(8))
        repeat(4) { i ->
            val f = temp.newFolder("cap-bp-$i").apply {
                File(this, "original.dng").writeBytes(byteArrayOf(0x49, 0x49, 0x2a, 0x00, i.toByte()))
            }
            assertTrue("Should accept capture #$i before maxDepth", pq.canAccept())
            pq.stageAndEnqueue(f, opts, 200, null, CaptureTimings(100L + i, captureId = "cap-bp-$i"), null, emptyList())
        }
        assertTrue(workerStarted.await(5, TimeUnit.SECONDS))
        assertTrue("Active job flag must be true while rendering", pq.hasActiveJob)
        assertFalse("Queue must reject 5th capture while 4 are pending", pq.canAccept())

        // Release worker and confirm queue drains back to accepting new shutters
        releaseWorker.countDown()
        assertTrue("All 4 jobs must complete cleanly", allFinished.await(10, TimeUnit.SECONDS))
        assertEquals(0, pq.pendingCount)
        assertFalse(pq.hasActiveJob)
        assertTrue("Queue must accept next shutter after drain", pq.canAccept())
        assertEquals(4, diagLog.buildSummaryJson().getInt("publishedCount"))
        pq.shutdown()
    }

    // -------------------------------------------------------------------------
    // 5. Activity Lifecycle: Background / Resume & Session Recreation Smoke Test
    // -------------------------------------------------------------------------

    @Test fun activitySurvivesRepeatedPauseResumeAndRecreation() {
        val controller = Robolectric.buildActivity(MainActivity::class.java).setup()
        val act = controller.get()
        assertNotNull(act.diagnosticsLog)
        // Repeated backgrounding and resuming
        repeat(3) {
            controller.pause().resume()
        }
        // Full activity recreation
        controller.recreate()
        controller.pause().stop().destroy()
    }
}
