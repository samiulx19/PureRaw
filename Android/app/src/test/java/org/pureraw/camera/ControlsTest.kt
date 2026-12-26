package org.pureraw.camera

import org.junit.Assert.*
import org.junit.Test
import java.io.ByteArrayOutputStream

class ControlsTest {
    @Test fun rejectMalformedApp1AndTrailingBytes() {
        val scan = byteArrayOf(-1, -40, -1, -38, 0, 2, 12, -1, 0, -1, -39)
        verifyJpeg(scan.inputStream())
        val malformedApp1 = byteArrayOf(-1, -40, -1, -31, 0, 2) + scan.copyOfRange(2, scan.size)
        assertThrows(IllegalArgumentException::class.java) { verifyJpeg(malformedApp1.inputStream()) }
        assertThrows(IllegalArgumentException::class.java) { verifyJpeg((scan + 1.toByte()).inputStream()) }
    }

    @Test fun allowSanitizedExifAndRejectGpsTag() {
        fun buildMinimalExifApp1(tagId: Int): ByteArray {
            val out = ByteArrayOutputStream()
            // "Exif\0\0"
            out.write(byteArrayOf(0x45, 0x78, 0x69, 0x66, 0x00, 0x00))
            // Little-endian TIFF header: II, 42, IFD0 at offset 8
            out.write(byteArrayOf(0x49, 0x49, 0x2a, 0x00, 0x08, 0x00, 0x00, 0x00))
            // IFD0: 1 entry
            out.write(byteArrayOf(0x01, 0x00))
            // Tag (little-endian), type=SHORT(3), count=1, value=1
            out.write(byteArrayOf((tagId and 0xFF).toByte(), ((tagId shr 8) and 0xFF).toByte(), 3, 0, 1, 0, 0, 0, 1, 0, 0, 0))
            // Next IFD = 0
            out.write(byteArrayOf(0, 0, 0, 0))
            val payload = out.toByteArray()
            val len = payload.size + 2
            val jpeg = ByteArrayOutputStream()
            jpeg.write(byteArrayOf(-1, -40, -1, -31, ((len shr 8) and 0xFF).toByte(), (len and 0xFF).toByte()))
            jpeg.write(payload)
            jpeg.write(byteArrayOf(-1, -38, 0, 2, 12, -1, 0, -1, -39))
            return jpeg.toByteArray()
        }
        // Safe Orientation tag (0x0112) passes
        verifyJpeg(buildMinimalExifApp1(0x0112).inputStream())
        // Forbidden GPS IFD pointer (0x8825) rejected
        assertThrows(IllegalArgumentException::class.java) {
            verifyJpeg(buildMinimalExifApp1(0x8825).inputStream())
        }
        // Forbidden MakerNote (0x927C) rejected
        assertThrows(IllegalArgumentException::class.java) {
            verifyJpeg(buildMinimalExifApp1(0x927c).inputStream())
        }
    }

    @Test fun nativeJpeg() {
        requireNotNull(javaClass.getResourceAsStream("/synthetic.jpg")).buffered().use { verifyJpeg(it) }
    }

    @Test fun verifyJpegAcceptsEncoderGeneratedDriAndRestartMarkers() {
        val bytes = requireNotNull(javaClass.getResourceAsStream("/fast_jpeg_dri.jpg")).use { it.readBytes() }
        // Confirm fixture genuinely contains DRI (0xFF 0xDD 0x00 0x04) and cyclic RST0..RST7 markers
        var hasDri = false
        for (i in 0 until bytes.size - 5) {
            if (bytes[i] == 0xff.toByte() && bytes[i + 1] == 0xdd.toByte() &&
                bytes[i + 2] == 0x00.toByte() && bytes[i + 3] == 0x04.toByte()
            ) {
                hasDri = true
                break
            }
        }
        assertTrue("Fixture fast_jpeg_dri.jpg must contain a real 0xFFDD DRI segment", hasDri)
        verifyJpeg(bytes.inputStream())
    }

    @Test fun verifyJpegRejectsMalformedDriStrayRstOutOfOrderRstAndForbiddenMarkers() {
        // Valid minimal JPEG with DRI=16 and cyclic RST0 -> RST1 -> EOI passes
        val validDri = byteArrayOf(
            -1, -40,                             // SOI
            -1, -35, 0, 4, 0, 16,                // DRI (0xFFDD, len=4, Ri=16)
            -1, -38, 0, 2,                       // SOS
            12, -1, -48,                         // data + RST0 (0xFFD0)
            34, -1, -47,                         // data + RST1 (0xFFD1)
            56, -1, -39                          // data + EOI
        )
        verifyJpeg(validDri.inputStream())

        // 1. Invalid DRI segment length (Lr=3 instead of 4) rejected
        val badDriLen = byteArrayOf(-1, -40, -1, -35, 0, 3, 16, -1, -38, 0, 2, 12, -1, -39)
        assertThrows(IllegalArgumentException::class.java) { verifyJpeg(badDriLen.inputStream()) }

        // 2. Stray RST0 inside scan when no DRI (Ri=0) declared rejected
        val strayRst = byteArrayOf(-1, -40, -1, -38, 0, 2, 12, -1, -48, 34, -1, -39)
        assertThrows(IllegalArgumentException::class.java) { verifyJpeg(strayRst.inputStream()) }

        // 3. Out-of-order RST1 where RST0 expected rejected
        val badRstOrder = byteArrayOf(
            -1, -40,
            -1, -35, 0, 4, 0, 16,
            -1, -38, 0, 2,
            12, -1, -47,                         // RST1 before RST0!
            34, -1, -39
        )
        assertThrows(IllegalArgumentException::class.java) { verifyJpeg(badRstOrder.inputStream()) }

        // 4. Forbidden COM (0xFFFE) and IPTC/APP13 (0xFFED) markers still rejected
        val withCom = byteArrayOf(-1, -40, -1, -2, 0, 4, 65, 66, -1, -38, 0, 2, 12, -1, -39)
        assertThrows(IllegalArgumentException::class.java) { verifyJpeg(withCom.inputStream()) }
        val withIptc = byteArrayOf(-1, -40, -1, -19, 0, 4, 65, 66, -1, -38, 0, 2, 12, -1, -39)
        assertThrows(IllegalArgumentException::class.java) { verifyJpeg(withIptc.inputStream()) }
    }

    @Test fun orientationMatchesExif() {
        assertEquals(listOf(6, 1, 8, 3), listOf(0, 90, 180, 270).map { orientation(90, it) })
        assertEquals(8, orientation(270, 0))
    }

    @Test fun sensorOrientationSnapsLandscapeEvenWhenAutoRotateLocked() {
        // Upright portrait (0 deg) -> display 0 -> EXIF 6 (portrait)
        val p = snapDeviceOrientationToDisplayDeg(0, null, 0)
        assertEquals(0, p)
        assertEquals(6, orientation(90, p))
        // Standard landscape (right side up, 270 deg CW) -> display 90 CCW -> EXIF 1 (upright landscape)
        val l = snapDeviceOrientationToDisplayDeg(270, p, 0)
        assertEquals(90, l)
        assertEquals(1, orientation(90, l))
        // Hysteresis holds landscape at 220 deg (50 deg from 270 < 60 deg threshold)
        assertEquals(90, snapDeviceOrientationToDisplayDeg(220, l, 0))
        // Reverse landscape (left side up, 90 deg CW) -> display 270 CCW -> EXIF 3 (180 deg)
        val rl = snapDeviceOrientationToDisplayDeg(90, null, 0)
        assertEquals(270, rl)
        assertEquals(3, orientation(90, rl))
        // Flat device (-1 / ORIENTATION_UNKNOWN) retains previous orientation or falls back
        assertEquals(90, snapDeviceOrientationToDisplayDeg(-1, l, 0))
        assertEquals(0, snapDeviceOrientationToDisplayDeg(-1, null, 0))
    }

    @Test fun manualRange() {
        val times = (0..1000).map { logarithmic(it, 1000, 30000000000) }
        assertEquals(1000L, times.first())
        assertEquals(30000000000L, times.last())
        assertTrue(times.zipWithNext().all { it.second >= it.first })
        assertEquals(64L, logarithmic(500, 64, 64))
    }

    @Test fun shutterSpeedScaleSnappingAndFormat() {
        val range = AdjustmentRange(1.0 / 8000, 30.0)
        // Value within 6% log tolerance of 1/125 snaps cleanly to 1/125
        val snapped = ShutterSpeedScale.snapIfClose(1.0 / 122.0, range)
        assertEquals(1.0 / 125.0, snapped, 1e-6)
        assertEquals("1/125", ShutterSpeedScale.formatSeconds(snapped))
        assertEquals("2.0\"", ShutterSpeedScale.formatSeconds(2.0))
        assertEquals("0.50\"", ShutterSpeedScale.formatSeconds(0.5))
    }

    @Test fun exposureMeterSeverity() {
        assertEquals(ExposureMeterSeverity.BALANCED, ExposureMeterReading.from(0.0).severity)
        assertEquals("0.0 EV", ExposureMeterReading.from(0.02).label)
        assertEquals(ExposureMeterSeverity.OVEREXPOSED, ExposureMeterReading.from(0.8).severity)
        assertEquals(ExposureMeterSeverity.UNDEREXPOSED_SEVERE, ExposureMeterReading.from(-2.0).severity)
        assertEquals(-1.0f, ExposureMeterReading.from(-5.0).clampedFraction, 1e-5f)
    }

    @Test fun captureQueueGateRespectsThermalLimit() {
        val gate = CaptureQueueGate(maxNormal = 2, maxThermalConstrained = 1)
        assertTrue(gate.tryAcquire(thermalConstrained = false))
        assertFalse(gate.tryAcquire(thermalConstrained = true))
        assertTrue(gate.tryAcquire(thermalConstrained = false))
        assertFalse(gate.tryAcquire(thermalConstrained = false))
        gate.release()
        assertEquals(1, gate.inFlight)
        gate.release()
        assertEquals(0, gate.inFlight)
    }

    @Test fun autoExposureSolverUnconstrainedInDaylightAndUnlimited() {
        val daylight = AutoExposureSolver.solve(
            meteredSensorIso = 100, meteredBoost = 100, meteredShutterNs = 2_000_000L,
            hwIsoMin = 50, hwIsoMax = 25600, hwShutterMinNs = 100_000L, hwShutterMaxNs = 30_000_000_000L,
            supportsManualSensor = true, equivFocalMm = 24.0,
            limits = AutoExposureLimits(AutoIsoLimit.ISO_3200, AutoMinShutter.AUTO)
        )
        assertFalse(daylight.overrideActive)
        assertEquals(0.0, daylight.shortfallEv, 1e-6)

        val unlimited = AutoExposureSolver.solve(
            meteredSensorIso = 12800, meteredBoost = 100, meteredShutterNs = 33_333_333L,
            hwIsoMin = 50, hwIsoMax = 25600, hwShutterMinNs = 100_000L, hwShutterMaxNs = 30_000_000_000L,
            supportsManualSensor = true, equivFocalMm = 24.0,
            limits = AutoExposureLimits(AutoIsoLimit.UNLIMITED, AutoMinShutter.AUTO)
        )
        assertFalse(unlimited.overrideActive)
    }

    @Test fun autoExposureSolverTradesShutterAndAccountsForPostRawBoost() {
        // Dim indoor: ISO 6400 @ 1/30s capped to ISO 3200 -> trades shutter to 1/15s with 0 EV shortfall.
        val traded = AutoExposureSolver.solve(
            meteredSensorIso = 6400, meteredBoost = 100, meteredShutterNs = 33_333_333L,
            hwIsoMin = 50, hwIsoMax = 25600, hwShutterMinNs = 100_000L, hwShutterMaxNs = 30_000_000_000L,
            supportsManualSensor = true, equivFocalMm = 24.0,
            limits = AutoExposureLimits(AutoIsoLimit.ISO_3200, AutoMinShutter.AUTO)
        )
        assertTrue(traded.overrideActive)
        assertEquals(3200, traded.targetIso)
        assertEquals(66_666_666L, traded.targetShutterNs)
        assertEquals(0.0, traded.shortfallEv, 0.05)

        // Hidden post-RAW sensitivity boost (200% on ISO 3200 = effective ISO 6400) must also be caught.
        val boosted = AutoExposureSolver.solve(
            meteredSensorIso = 3200, meteredBoost = 200, meteredShutterNs = 33_333_333L,
            hwIsoMin = 50, hwIsoMax = 25600, hwShutterMinNs = 100_000L, hwShutterMaxNs = 30_000_000_000L,
            supportsManualSensor = true, equivFocalMm = 24.0,
            limits = AutoExposureLimits(AutoIsoLimit.ISO_3200, AutoMinShutter.AUTO)
        )
        assertTrue(boosted.overrideActive)
        assertEquals(6400, boosted.meteredEffectiveIso)
        assertEquals(3200, boosted.targetIso)
        assertEquals(66_666_666L, boosted.targetShutterNs)
        assertEquals(0.0, boosted.shortfallEv, 0.05)
    }

    @Test fun autoExposureSolverReportsHonestShortfallAndSupportsFastOrSlowMinShutter() {
        // Very dark night: ISO 12800 @ 1/30s vs ISO 3200 + 1/15s floor -> exactly -1.0 EV shortfall.
        val dark = AutoExposureSolver.solve(
            meteredSensorIso = 12800, meteredBoost = 100, meteredShutterNs = 33_333_333L,
            hwIsoMin = 50, hwIsoMax = 25600, hwShutterMinNs = 100_000L, hwShutterMaxNs = 30_000_000_000L,
            supportsManualSensor = true, equivFocalMm = 24.0,
            limits = AutoExposureLimits(AutoIsoLimit.ISO_3200, AutoMinShutter.AUTO)
        )
        assertTrue(dark.overrideActive)
        assertEquals(3200, dark.targetIso)
        assertEquals(66_666_667L, dark.targetShutterNs)
        assertEquals(-1.0, dark.shortfallEv, 0.05)
        assertTrue(dark.atCeiling)
        assertTrue(dark.isUnderexposed)

        // Same dark scene with explicit 1/4s min shutter achieves full exposure at ISO 3200, ~1/7.5s.
        val slowAllowed = AutoExposureSolver.solve(
            meteredSensorIso = 12800, meteredBoost = 100, meteredShutterNs = 33_333_333L,
            hwIsoMin = 50, hwIsoMax = 25600, hwShutterMinNs = 100_000L, hwShutterMaxNs = 30_000_000_000L,
            supportsManualSensor = true, equivFocalMm = 24.0,
            limits = AutoExposureLimits(AutoIsoLimit.ISO_3200, AutoMinShutter.S_1_4)
        )
        assertTrue(slowAllowed.overrideActive)
        assertEquals(3200, slowAllowed.targetIso)
        assertEquals(133_333_332L, slowAllowed.targetShutterNs)
        assertEquals(0.0, slowAllowed.shortfallEv, 0.05)

        // Explicit 1/125s min shutter freezes motion by raising ISO within ceiling.
        val fastFreeze = AutoExposureSolver.solve(
            meteredSensorIso = 400, meteredBoost = 100, meteredShutterNs = 33_333_333L,
            hwIsoMin = 50, hwIsoMax = 25600, hwShutterMinNs = 100_000L, hwShutterMaxNs = 30_000_000_000L,
            supportsManualSensor = true, equivFocalMm = 24.0,
            limits = AutoExposureLimits(AutoIsoLimit.ISO_3200, AutoMinShutter.S_1_125)
        )
        assertTrue(fastFreeze.overrideActive)
        assertEquals(8_000_000L, fastFreeze.targetShutterNs)
        assertEquals(1667, fastFreeze.targetIso)
        assertEquals(0.0, fastFreeze.shortfallEv, 0.05)
    }

    @Test fun autoExposureSolverDegradesHonestlyOnAutoOnlyLens() {
        val autoOnly = AutoExposureSolver.solve(
            meteredSensorIso = 6400, meteredBoost = 100, meteredShutterNs = 33_333_333L,
            hwIsoMin = 50, hwIsoMax = 25600, hwShutterMinNs = 100_000L, hwShutterMaxNs = 30_000_000_000L,
            supportsManualSensor = false, equivFocalMm = 73.0,
            limits = AutoExposureLimits(AutoIsoLimit.ISO_3200, AutoMinShutter.AUTO)
        )
        assertFalse(autoOnly.overrideActive)
        assertTrue(autoOnly.unsupportedByLens)
        // Must NOT lie or clamp displayed ISO when the lens cannot enforce manual sensor capture.
        assertEquals(6400, autoOnly.targetIso)
        assertEquals(50_000_000L, AutoExposureSolver.focalAwareSlowestShutterNs(73.0))
        assertEquals(33_333_333L, AutoExposureSolver.focalAwareSlowestShutterNs(120.0))
    }

    @Test fun findX8ProLensAutoExposureDropPastIso3200AndEffectiveIsoRepeatability() {
        // Reproduce Find X8 Pro shot-1 (23mm, ISO 100..19200, 0.1ms..32s, metered ISO 4654 @ 14.629ms):
        val shot1 = AutoExposureSolver.solve(
            meteredSensorIso = 4654, meteredBoost = 100, meteredShutterNs = 14_629_000L,
            hwIsoMin = 100, hwIsoMax = 19200, hwShutterMinNs = 100_000L, hwShutterMaxNs = 32_000_000_000L,
            supportsManualSensor = true, equivFocalMm = 23.47,
            limits = AutoExposureLimits(AutoIsoLimit.ISO_3200, AutoMinShutter.AUTO)
        )
        assertTrue(shot1.overrideActive)
        assertEquals(3200, shot1.targetIso)
        assertEquals(21_276_000.0, shot1.targetShutterNs.toDouble(), 5_000.0)
        assertEquals(0.0, shot1.shortfallEv, 0.05)

        // 2 stops darker on 23mm (and 15mm): hits 1/15s (66.67ms) floor with honest -0.35 EV shortfall.
        val darker23 = AutoExposureSolver.solve(
            meteredSensorIso = 18616, meteredBoost = 100, meteredShutterNs = 14_629_000L,
            hwIsoMin = 100, hwIsoMax = 19200, hwShutterMinNs = 100_000L, hwShutterMaxNs = 32_000_000_000L,
            supportsManualSensor = true, equivFocalMm = 23.47,
            limits = AutoExposureLimits(AutoIsoLimit.ISO_3200, AutoMinShutter.AUTO)
        )
        assertTrue(darker23.atCeiling)
        assertEquals(3200, darker23.targetIso)
        assertEquals(66_666_667L, darker23.targetShutterNs)
        assertEquals(-0.35, darker23.shortfallEv, 0.06)

        // Same dark demand on 73mm OIS telephoto hits 1/20s (50ms) OIS floor -> ~-0.77 EV shortfall.
        val darker73 = AutoExposureSolver.solve(
            meteredSensorIso = 18616, meteredBoost = 100, meteredShutterNs = 14_629_000L,
            hwIsoMin = 100, hwIsoMax = 19200, hwShutterMinNs = 100_000L, hwShutterMaxNs = 32_000_000_000L,
            supportsManualSensor = true, equivFocalMm = 73.15,
            limits = AutoExposureLimits(AutoIsoLimit.ISO_3200, AutoMinShutter.AUTO)
        )
        assertTrue(darker73.atCeiling)
        assertEquals(3200, darker73.targetIso)
        assertEquals(50_000_000L, darker73.targetShutterNs)
        assertEquals(-0.77, darker73.shortfallEv, 0.06)

        // Adaptive burst on ISO 3200 portrait with AE shortfall and no clipping -> 8f SNR burst + bounded recoveryEv
        val portraitShortfall = BurstPlanner.plan(
            mode = ComputationalMode.AUTO_BURST, isManualMode = false, isRawOnly = false,
            supportsManualSensor = true, syncMaxLatency = 0,
            meteredSensorIso = 3200, meteredBoost = 100, meteredShutterNs = 50_000_000L,
            autoDecision = darker73, hwIsoMin = 100, hwIsoMax = 19200,
            hwShutterMinNs = 100_000L, hwShutterMaxNs = 32_000_000_000L,
            telemetry = PreviewTelemetry(
                p10Luma = 0.06, p50Luma = 0.22, p98Luma = 0.78,
                highlightFraction = 0.001, clippedChannelFraction = 0.001, motionScore = 0.008
            ),
            equivFocalMm = 73.15, thermalConstrained = false
        )
        assertFalse(portraitShortfall.isMixedHdr)
        assertTrue(portraitShortfall.baseFrames >= 6)
        assertTrue(portraitShortfall.recoveryEv > 0.4f && portraitShortfall.recoveryEv <= 0.85f)

        // Effective ISO repeatability between live capture and offline redevelop under non-unity boost.
        assertEquals(3200, resolveEffectiveIso(sensorIso = 3200, postRawBoost = 100, renderEffectiveIso = null))
        assertEquals(6400, resolveEffectiveIso(sensorIso = 3200, postRawBoost = 200, renderEffectiveIso = 3200))
        assertEquals(1600, resolveEffectiveIso(sensorIso = null, postRawBoost = null, renderEffectiveIso = 1600))
    }

    @Test fun burstPlannerAdaptsToSceneAndRespectsManualAndSingleFrame() {
        // 1. Clean bright daylight -> fast Indigo-style 3-frame equal burst (preserves corner SNR
        //    on high-GainMap ultrawide/tele lenses; Single Frame mode remains explicit 1f capture).
        val daylight = BurstPlanner.plan(
            mode = ComputationalMode.AUTO_BURST, isManualMode = false, isRawOnly = false,
            supportsManualSensor = true, syncMaxLatency = 0,
            meteredSensorIso = 100, meteredBoost = 100, meteredShutterNs = 2_000_000L,
            autoDecision = null, hwIsoMin = 100, hwIsoMax = 19200,
            hwShutterMinNs = 100_000L, hwShutterMaxNs = 32_000_000_000L,
            telemetry = PreviewTelemetry(p10Luma = 0.25, p50Luma = 0.52, highlightFraction = 0.005),
            equivFocalMm = 23.5, thermalConstrained = false
        )
        assertEquals(3, daylight.frameCount)
        assertTrue(daylight.isBurst)
        assertFalse(daylight.isMixedHdr)
        assertEquals(0.0, daylight.exposureOffsetEv, 1e-4)

        // 2. Localized clipped window (like Find X8 Pro v0.5.0 Shot 5: 1.5% clipped window, dark face)
        //    -> Mixed-Exposure HDR burst (6 base + 2 short -2.0 EV highlight-rescue brackets)
        val shot5Hdr = BurstPlanner.plan(
            mode = ComputationalMode.AUTO_BURST, isManualMode = false, isRawOnly = false,
            supportsManualSensor = true, syncMaxLatency = 0,
            meteredSensorIso = 1507, meteredBoost = 100, meteredShutterNs = 16_660_000L,
            autoDecision = null, hwIsoMin = 100, hwIsoMax = 19200,
            hwShutterMinNs = 100_000L, hwShutterMaxNs = 32_000_000_000L,
            telemetry = PreviewTelemetry(
                p10Luma = 0.08, p50Luma = 0.19, p98Luma = 0.94,
                highlightFraction = 0.012, clippedChannelFraction = 0.018, motionScore = 0.012
            ),
            equivFocalMm = 23.5, thermalConstrained = false
        )
        assertTrue(shot5Hdr.isMixedHdr)
        assertEquals(6, shot5Hdr.baseFrames)
        assertEquals(2, shot5Hdr.shortFrames)
        assertEquals(8, shot5Hdr.frameCount)
        assertEquals(0.0, shot5Hdr.exposureOffsetEv, 0.06)
        assertEquals(-2.0, shot5Hdr.shortExposureOffsetEv, 0.06)
        assertEquals(4_165_000L, shot5Hdr.shortShutterNs)

        // 2b. Severe full-frame backlight (like doorway shot-7: >10% blown window) -> -0.5 EV base + 2x -2.0 EV short
        val severeBacklit = BurstPlanner.plan(
            mode = ComputationalMode.AUTO_BURST, isManualMode = false, isRawOnly = false,
            supportsManualSensor = true, syncMaxLatency = 0,
            meteredSensorIso = 160, meteredBoost = 100, meteredShutterNs = 10_000_000L,
            autoDecision = null, hwIsoMin = 100, hwIsoMax = 19200,
            hwShutterMinNs = 100_000L, hwShutterMaxNs = 32_000_000_000L,
            telemetry = PreviewTelemetry(
                p10Luma = 0.04, p50Luma = 0.14, p98Luma = 1.0,
                highlightFraction = 0.14, clippedChannelFraction = 0.16, motionScore = 0.01
            ),
            equivFocalMm = 23.5, thermalConstrained = false
        )
        assertTrue(severeBacklit.isMixedHdr)
        assertEquals(4, severeBacklit.baseFrames)
        assertEquals(2, severeBacklit.shortFrames)
        assertEquals(-0.5, severeBacklit.exposureOffsetEv, 0.06)
        assertEquals(0.5f, severeBacklit.recoveryEv, 0.06f)
        assertEquals(-2.0, severeBacklit.shortExposureOffsetEv, 0.06)

        // 2c. High scene motion (e.g. boiling pot / fast subject) -> conservative 4f equal burst, no slow brackets
        val moving = BurstPlanner.plan(
            mode = ComputationalMode.AUTO_BURST, isManualMode = false, isRawOnly = false,
            supportsManualSensor = true, syncMaxLatency = 0,
            meteredSensorIso = 1091, meteredBoost = 100, meteredShutterNs = 10_000_000L,
            autoDecision = null, hwIsoMin = 100, hwIsoMax = 19200,
            hwShutterMinNs = 100_000L, hwShutterMaxNs = 32_000_000_000L,
            telemetry = PreviewTelemetry(
                p10Luma = 0.12, p50Luma = 0.30, p98Luma = 0.92,
                highlightFraction = 0.01, clippedChannelFraction = 0.015, motionScore = 0.08
            ),
            equivFocalMm = 23.5, thermalConstrained = false
        )
        assertFalse(moving.isMixedHdr)
        assertEquals(4, moving.frameCount)

        // 3. Dim indoor ISO 1716 @ 1/100s -> 8-frame equal-exposure SNR burst (thermal backpressure
        //    lives in ProcessingQueue rather than silently reducing photographic frame count)
        val dimIndoor = BurstPlanner.plan(
            mode = ComputationalMode.AUTO_BURST, isManualMode = false, isRawOnly = false,
            supportsManualSensor = true, syncMaxLatency = 0,
            meteredSensorIso = 1716, meteredBoost = 100, meteredShutterNs = 10_000_000L,
            autoDecision = null, hwIsoMin = 100, hwIsoMax = 19200,
            hwShutterMinNs = 100_000L, hwShutterMaxNs = 32_000_000_000L,
            telemetry = PreviewTelemetry(p10Luma = 0.12, p50Luma = 0.28, highlightFraction = 0.0),
            equivFocalMm = 23.5, thermalConstrained = false
        )
        assertEquals(8, dimIndoor.frameCount)
        assertEquals(0.0, dimIndoor.exposureOffsetEv, 1e-4)
        assertEquals(0f, dimIndoor.recoveryEv, 1e-4f)
        assertTrue(dimIndoor.useManualLock)

        val dimThermal = BurstPlanner.plan(
            mode = ComputationalMode.AUTO_BURST, isManualMode = false, isRawOnly = false,
            supportsManualSensor = true, syncMaxLatency = 0,
            meteredSensorIso = 1716, meteredBoost = 100, meteredShutterNs = 10_000_000L,
            autoDecision = null, hwIsoMin = 100, hwIsoMax = 19200,
            hwShutterMinNs = 100_000L, hwShutterMaxNs = 32_000_000_000L,
            telemetry = PreviewTelemetry(p10Luma = 0.12, p50Luma = 0.28, highlightFraction = 0.0),
            equivFocalMm = 23.5, thermalConstrained = true
        )
        assertEquals(8, dimThermal.frameCount)

        // 3b. Force HDR mode triggers mixed-exposure -2.0 EV short brackets even on normal-DR scenes
        val forcedHdr = BurstPlanner.plan(
            mode = ComputationalMode.FORCE_HDR, isManualMode = false, isRawOnly = false,
            supportsManualSensor = true, syncMaxLatency = 0,
            meteredSensorIso = 100, meteredBoost = 100, meteredShutterNs = 4_000_000L,
            autoDecision = null, hwIsoMin = 100, hwIsoMax = 19200,
            hwShutterMinNs = 100_000L, hwShutterMaxNs = 32_000_000_000L,
            telemetry = PreviewTelemetry(p10Luma = 0.25, p50Luma = 0.50, highlightFraction = 0.0),
            equivFocalMm = 23.5, thermalConstrained = false
        )
        assertTrue(forcedHdr.isMixedHdr)
        assertEquals(4, forcedHdr.baseFrames)
        assertEquals(2, forcedHdr.shortFrames)
        assertEquals(-2.0, forcedHdr.shortExposureOffsetEv, 0.06)

        // 3c. Explicit manual burst frame count (e.g. 12f) is honored cleanly
        val manual12 = BurstPlanner.plan(
            mode = ComputationalMode.AUTO_BURST, isManualMode = false, isRawOnly = false,
            supportsManualSensor = true, syncMaxLatency = 0,
            meteredSensorIso = 100, meteredBoost = 100, meteredShutterNs = 4_000_000L,
            autoDecision = null, hwIsoMin = 100, hwIsoMax = 19200,
            hwShutterMinNs = 100_000L, hwShutterMaxNs = 32_000_000_000L,
            telemetry = PreviewTelemetry(p10Luma = 0.25, p50Luma = 0.50, highlightFraction = 0.0),
            equivFocalMm = 23.5, thermalConstrained = false,
            manualFrameCount = BurstFrameCount.F12
        )
        assertEquals(12, manual12.baseFrames)
        assertEquals(12, manual12.frameCount)

        // 4. Manual mode and Single Frame toggle always yield 1 frame
        val manual = BurstPlanner.plan(
            mode = ComputationalMode.AUTO_BURST, isManualMode = true, isRawOnly = false,
            supportsManualSensor = true, syncMaxLatency = 0,
            meteredSensorIso = 3200, meteredBoost = 100, meteredShutterNs = 10_000_000L,
            autoDecision = null, hwIsoMin = 100, hwIsoMax = 19200,
            hwShutterMinNs = 100_000L, hwShutterMaxNs = 32_000_000_000L,
            telemetry = null, equivFocalMm = 23.5, thermalConstrained = false
        )
        assertEquals(1, manual.frameCount)

        val singleToggle = BurstPlanner.plan(
            mode = ComputationalMode.SINGLE_FRAME, isManualMode = false, isRawOnly = false,
            supportsManualSensor = true, syncMaxLatency = 0,
            meteredSensorIso = 3200, meteredBoost = 100, meteredShutterNs = 10_000_000L,
            autoDecision = null, hwIsoMin = 100, hwIsoMax = 19200,
            hwShutterMinNs = 100_000L, hwShutterMaxNs = 32_000_000_000L,
            telemetry = null, equivFocalMm = 23.5, thermalConstrained = false
        )
        assertEquals(1, singleToggle.frameCount)
    }

    @Test fun developSourceDefaultsToFusedDngAndRetainsSingleFrameOption() {
        val dir = java.nio.file.Files.createTempDirectory("pureraw-devsrc").toFile()
        try {
            val orig = java.io.File(dir, "original.dng").apply { writeBytes(byteArrayOf(1)) }
            val fused = java.io.File(dir, "fused.dng").apply { writeBytes(byteArrayOf(2)) }

            // Default (preferFused = true) uses fused.dng and preserves saved burstRecoveryEv
            val defSel = resolveDevelopSource(dir, preferFused = true, savedBurstRecoveryEv = 0.46f)
            assertTrue(defSel.isFusedLinearDng)
            assertEquals(fused.path, defSel.sourceFile.path)
            assertEquals(0.46f, defSel.effectiveBurstRecoveryEv, 1e-5f)

            // Explicit single-frame reference choice uses original.dng with 0f burst recovery
            val singleSel = resolveDevelopSource(dir, preferFused = false, savedBurstRecoveryEv = 0.46f)
            assertFalse(singleSel.isFusedLinearDng)
            assertEquals(orig.path, singleSel.sourceFile.path)
            assertEquals(0f, singleSel.effectiveBurstRecoveryEv, 1e-5f)

            // Fused-only capture (no original.dng) still resolves cleanly to fused.dng
            orig.delete()
            val fusedOnly = resolveDevelopSource(dir, preferFused = false, savedBurstRecoveryEv = 0.46f)
            assertTrue(fusedOnly.isFusedLinearDng)
            assertEquals(fused.path, fusedOnly.sourceFile.path)
            assertEquals(0.46f, fusedOnly.effectiveBurstRecoveryEv, 1e-5f)

            // Single-frame capture (no fused.dng) falls back cleanly to original.dng
            fused.delete()
            orig.writeBytes(byteArrayOf(1))
            val origOnly = resolveDevelopSource(dir, preferFused = true, savedBurstRecoveryEv = 0.46f)
            assertFalse(origOnly.isFusedLinearDng)
            assertEquals(orig.path, origOnly.sourceFile.path)
            assertEquals(0f, origOnly.effectiveBurstRecoveryEv, 1e-5f)
        } finally {
            dir.deleteRecursively()
        }
    }

    @Test fun superResZoomLabelsAndBurstAllocation() {
        assertEquals("", SuperResZoom.OFF.badgeForFocalMm(23.5))
        assertEquals("2× SR · 47mm (COMP)", SuperResZoom.ZOOM_2X.badgeForFocalMm(23.5))
        assertEquals("6× SR · 146mm (COMP)", SuperResZoom.ZOOM_2X.badgeForFocalMm(73.15))
        assertEquals("2× SR · 30mm (COMP)", SuperResZoom.ZOOM_2X.badgeForFocalMm(15.0))

        // In bright daylight (ISO 100), enabling 2x SR still requests >= 8 base frames for subpixel diversity
        val srDaylight = BurstPlanner.plan(
            mode = ComputationalMode.AUTO_BURST, isManualMode = false, isRawOnly = false,
            supportsManualSensor = true, syncMaxLatency = 0,
            meteredSensorIso = 100, meteredBoost = 100, meteredShutterNs = 2_000_000L,
            autoDecision = null, hwIsoMin = 100, hwIsoMax = 19200,
            hwShutterMinNs = 100_000L, hwShutterMaxNs = 32_000_000_000L,
            telemetry = PreviewTelemetry(p10Luma = 0.25, p50Luma = 0.50, highlightFraction = 0.0),
            equivFocalMm = 23.5, thermalConstrained = false, superResScale = 2.0f
        )
        assertTrue(srDaylight.isBurst)
        assertEquals(8, srDaylight.baseFrames)

        // Single-frame mode overrides SR burst cleanly to 1 frame (SR declines honestly downstream)
        val srSingle = BurstPlanner.plan(
            mode = ComputationalMode.SINGLE_FRAME, isManualMode = false, isRawOnly = false,
            supportsManualSensor = true, syncMaxLatency = 0,
            meteredSensorIso = 100, meteredBoost = 100, meteredShutterNs = 2_000_000L,
            autoDecision = null, hwIsoMin = 100, hwIsoMax = 19200,
            hwShutterMinNs = 100_000L, hwShutterMaxNs = 32_000_000_000L,
            telemetry = null, equivFocalMm = 73.15, thermalConstrained = false, superResScale = 2.0f
        )
        assertEquals(1, srSingle.frameCount)
    }

    @Test fun zslExposureCompatibilityRejectsAeOverrideViolationsAndPreservesFrameRoles() {
        // Reproduce V0.10.0-exp Find X8 Pro Shot 3: ISO ceiling 3200, planned 3200 @ 50ms,
        // stale ZSL preview frames captured at ISO 5657 @ 33.3ms (total exposure product within 0.24 EV!)
        val shot3Criteria = ZslFrameCriteria(
            expectedIso = 3200,
            expectedNs = 50_000_000L,
            maxIsoLimit = 3200,
            maxExposureNs = null,
            aeOverrideActive = true,
            exposureOffsetEv = 0.0,
            isManualMode = false
        )
        assertFalse(
            "Shot 3 stale ZSL ISO 5657 must be rejected under ISO 3200 ceiling",
            ZslExposurePolicy.isFrameCompatible(5657, 33_317_906L, shot3Criteria)
        )

        // Reproduce Shot 4: ISO ceiling 3200, stale ZSL ISO 6573 @ 30ms
        assertFalse(
            "Shot 4 stale ZSL ISO 6573 must be rejected under ISO 3200 ceiling",
            ZslExposurePolicy.isFrameCompatible(6573, 29_971_010L, shot3Criteria)
        )

        // Reproduce Shot 5: ISO ceiling 3200, planned 3200 @ 38.71ms, stale ZSL ISO 6194 @ 20.0ms
        // Notice ISO*shutter product is IDENTICAL (0.00 EV diff), yet ISO violates ceiling & differs by 0.95 EV!
        val shot5Criteria = ZslFrameCriteria(
            expectedIso = 3200,
            expectedNs = 38_709_840L,
            maxIsoLimit = 3200,
            maxExposureNs = null,
            aeOverrideActive = true,
            exposureOffsetEv = 0.0,
            isManualMode = false
        )
        assertFalse(
            "Shot 5 stale ZSL ISO 6194 must be rejected even when ISO*shutter product matches",
            ZslExposurePolicy.isFrameCompatible(6194, 19_998_626L, shot5Criteria)
        )

        // Even with Unlimited ISO ceiling, mixing ISO 6200 ZSL with planned ISO 3200 post-shutter fails ISO match
        val unlimitedCriteria = shot5Criteria.copy(maxIsoLimit = null)
        assertFalse(
            "Mixed-ISO ZSL frames (>0.25 EV ISO delta) must be rejected",
            ZslExposurePolicy.isFrameCompatible(6194, 19_998_626L, unlimitedCriteria)
        )

        // Compatible ZSL frames (e.g. Shot 6: ISO 1961 @ 12.0ms within ISO 3200 ceiling, no override) are ACCEPTED
        val shot6Criteria = ZslFrameCriteria(
            expectedIso = 1961,
            expectedNs = 12_032_686L,
            maxIsoLimit = 3200,
            maxExposureNs = null,
            aeOverrideActive = false,
            exposureOffsetEv = 0.0,
            isManualMode = false
        )
        assertTrue(ZslExposurePolicy.isFrameCompatible(1961, 12_032_686L, shot6Criteria))
        assertTrue(ZslExposurePolicy.isFrameCompatible(2040, 11_800_000L, shot6Criteria))
        // Reject when exposure offset is active (e.g. -0.5 EV backlit base) or Manual mode
        assertFalse(ZslExposurePolicy.isFrameCompatible(1961, 12_032_686L, shot6Criteria.copy(exposureOffsetEv = -0.5)))
        assertFalse(ZslExposurePolicy.isFrameCompatible(1961, 12_032_686L, shot6Criteria.copy(isManualMode = true)))

        // Reference promotion: higher-ISO noisy ZSL frame with inflated sharpness must NEVER beat post-shutter base!
        assertFalse(
            ZslExposurePolicy.canPromoteZslReference(
                zslIso = 5657, zslNs = 33_317_906L, zslSharpness = 950.0, zslHasDngMetadata = true,
                postBaseIso = 3200, postBaseNs = 50_000_000L, postBaseSharpness = 370.0,
                postBaseIsShort = false, maxIsoLimit = 3200
            )
        )
        // Matched-ISO sharper ZSL frame CAN be promoted as reference
        assertTrue(
            ZslExposurePolicy.canPromoteZslReference(
                zslIso = 1961, zslNs = 12_032_686L, zslSharpness = 450.0, zslHasDngMetadata = true,
                postBaseIso = 1961, postBaseNs = 12_032_686L, postBaseSharpness = 380.0,
                postBaseIsShort = false, maxIsoLimit = 3200
            )
        )

        // Frame role classification: slight base exposure wobble (relGain = 1.23) stays BASE (NOT short HDR!),
        // while genuine -2.0 EV short bracket (relGain = 4.0) is classified as SHORT!
        val (baseWobbleGain, baseWobbleIsShort) = ZslExposurePolicy.classifyAltFrame(
            refIso = 3200, refNs = 50_000_000L,
            altIso = 3200, altNs = 40_650_000L,
            requestedShort = false
        )
        assertEquals(1.23f, baseWobbleGain, 0.02f)
        assertFalse("Small base exposure wobble must NOT be misclassified as short HDR bracket", baseWobbleIsShort)

        val (shortGain, shortIsShort) = ZslExposurePolicy.classifyAltFrame(
            refIso = 3200, refNs = 50_000_000L,
            altIso = 3200, altNs = 12_500_000L,
            requestedShort = true
        )
        assertEquals(4.0f, shortGain, 0.02f)
        assertTrue("-2.0 EV short HDR bracket must be classified as short", shortIsShort)

        // Short bracket whose hardware failed to shorten exposure (relGain ~ 1.0) is NOT falsely treated as HDR rescue
        val (unhonoredGain, unhonoredIsShort) = ZslExposurePolicy.classifyAltFrame(
            refIso = 3200, refNs = 50_000_000L,
            altIso = 3200, altNs = 50_000_000L,
            requestedShort = true
        )
        assertEquals(1.0f, unhonoredGain, 0.01f)
        assertFalse(unhonoredIsShort)
    }

    @Test fun v012IndigoExposurePlannerBalancesHighlightsSnrAndMotion() {
        // 1. Moderate daylight highlight clipping at low ISO -> conservative equal-exposure underexposed burst
        //    (Indigo-style highlight protection without mixed-exposure ghosting risk)
        val modDaylightHl = BurstPlanner.plan(
            mode = ComputationalMode.AUTO_BURST, isManualMode = false, isRawOnly = false,
            supportsManualSensor = true, syncMaxLatency = 0,
            meteredSensorIso = 120, meteredBoost = 100, meteredShutterNs = 4_000_000L,
            autoDecision = null, hwIsoMin = 100, hwIsoMax = 19200,
            hwShutterMinNs = 100_000L, hwShutterMaxNs = 32_000_000_000L,
            telemetry = PreviewTelemetry(
                p10Luma = 0.15, p50Luma = 0.42, p98Luma = 0.98,
                highlightFraction = 0.025, clippedChannelFraction = 0.022, motionScore = 0.01
            ),
            equivFocalMm = 23.5, thermalConstrained = false
        )
        assertFalse("Moderate daylight clipping should prefer equal-exposure highlight protection", modDaylightHl.isMixedHdr)
        assertEquals(4, modDaylightHl.frameCount)
        assertEquals(-0.5, modDaylightHl.exposureOffsetEv, 0.06)
        assertEquals(0.5f, modDaylightHl.recoveryEv, 0.06f)
        // Verify ZSL exposure compatibility rejects stale un-offset preview frames when -0.5 EV offset is active
        assertFalse(
            ZslExposurePolicy.isFrameCompatible(
                120, 4_000_000L,
                ZslFrameCriteria(
                    expectedIso = modDaylightHl.targetIso,
                    expectedNs = modDaylightHl.targetShutterNs,
                    exposureOffsetEv = modDaylightHl.exposureOffsetEv
                )
            )
        )

        // 2. Light daylight scene (ISO 180, no clipping, decent shadows) -> economy 3-frame burst
        val lightDaylight = BurstPlanner.plan(
            mode = ComputationalMode.AUTO_BURST, isManualMode = false, isRawOnly = false,
            supportsManualSensor = true, syncMaxLatency = 0,
            meteredSensorIso = 180, meteredBoost = 100, meteredShutterNs = 5_000_000L,
            autoDecision = null, hwIsoMin = 100, hwIsoMax = 19200,
            hwShutterMinNs = 100_000L, hwShutterMaxNs = 32_000_000_000L,
            telemetry = PreviewTelemetry(p10Luma = 0.14, p50Luma = 0.44, highlightFraction = 0.002),
            equivFocalMm = 23.5, thermalConstrained = false
        )
        assertEquals(3, lightDaylight.frameCount)
        assertEquals(0.0, lightDaylight.exposureOffsetEv, 1e-4)

        // 3. Moving subject at slow shutter (1/40s = 25ms, ISO 800) -> motion-freeze shortens shutter & raises ISO
        val motionFreeze = BurstPlanner.plan(
            mode = ComputationalMode.AUTO_BURST, isManualMode = false, isRawOnly = false,
            supportsManualSensor = true, syncMaxLatency = 0,
            meteredSensorIso = 800, meteredBoost = 100, meteredShutterNs = 25_000_000L,
            autoDecision = null, hwIsoMin = 100, hwIsoMax = 19200,
            hwShutterMinNs = 100_000L, hwShutterMaxNs = 32_000_000_000L,
            telemetry = PreviewTelemetry(p10Luma = 0.12, p50Luma = 0.30, motionScore = 0.09),
            equivFocalMm = 23.5, thermalConstrained = false
        )
        assertEquals(4, motionFreeze.frameCount)
        assertNotNull(motionFreeze.targetShutterNs)
        assertTrue("Motion freeze should shorten 25ms shutter", motionFreeze.targetShutterNs!! <= 13_000_000L)
        assertTrue("Motion freeze should preserve exposure by raising ISO", motionFreeze.targetIso!! >= 1500)
        assertEquals(0.0, motionFreeze.exposureOffsetEv, 0.06)
    }

    @Test fun v0122FaceBoxNormalizationAndGyroMotionBurstBounds() {
        // 1. Face boxes sorted by score (then area), clamped to active array, tiny boxes dropped, capped at 4
        val rawFaces = listOf(
            40 to intArrayOf(100, 100, 500, 500),       // score 40
            95 to intArrayOf(-50, 200, 2040, 1800),     // score 95 (highest, clamped left to 0)
            90 to intArrayOf(1000, 500, 2000, 1500),    // score 90
            80 to intArrayOf(2000, 2000, 2010, 2010),   // tiny (<2% width/height) -> filtered out
            70 to intArrayOf(2100, 400, 3000, 1200),    // score 70
            60 to intArrayOf(3100, 400, 4000, 1200)     // score 60 (4th kept; score 40 dropped by cap=4)
        )
        val norm = normalizeFaceBoxes(rawFaces, 0, 0, 4080, 3056)
        assertEquals(16, norm.size)
        // Highest score box first: [-50->0, 200, 2040, 1800] / (4080, 3056)
        assertEquals(0.0f, norm[0], 1e-4f)
        assertEquals(200f / 3056f, norm[1], 1e-4f)
        assertEquals(0.5f, norm[2], 1e-4f)
        assertEquals(1800f / 3056f, norm[3], 1e-4f)
        // Verify Options.args packs 36 floats when faceBoxes present and 19 floats when empty
        val optNoFace = Options(0, 2, 0f, 0, 0, FloatArray(8))
        assertEquals(19, optNoFace.args(100).size)
        val optWithFaces = optNoFace.copy(faceBoxes = norm)
        val args36 = optWithFaces.args(100)
        assertEquals(36, args36.size)
        assertEquals(4f, args36[19], 1e-4f)
        assertEquals(0.5f, args36[22], 1e-4f)
        assertEquals(19, optWithFaces.args(100, small = true).size)

        // 2. Handheld gyro shake (>= 0.45 rad/s) triggers motion-freeze shutter + bounded 4f burst
        //    even when preview frame-diff motionScore is low.
        val gyroShake = BurstPlanner.plan(
            mode = ComputationalMode.AUTO_BURST, isManualMode = false, isRawOnly = false,
            supportsManualSensor = true, syncMaxLatency = 0,
            meteredSensorIso = 800, meteredBoost = 100, meteredShutterNs = 25_000_000L,
            autoDecision = null, hwIsoMin = 100, hwIsoMax = 19200,
            hwShutterMinNs = 100_000L, hwShutterMaxNs = 32_000_000_000L,
            telemetry = PreviewTelemetry(p10Luma = 0.12, p50Luma = 0.30, motionScore = 0.01),
            equivFocalMm = 73.15, thermalConstrained = false,
            gyroRadPerSec = 0.65
        )
        assertEquals(4, gyroShake.frameCount)
        assertTrue("Gyro shake should trigger motion-freeze shutter", gyroShake.targetShutterNs!! <= 13_000_000L)
        assertTrue("Gyro shake should raise ISO to hold exposure", gyroShake.targetIso!! >= 1500)
    }

    @Test fun v0124AdaptiveDaylightMotionSafeHighlightAndZslHeadroomReset() {
        // 1. Daylight foliage with breeze motion (shot-1 / shot-5 profile: ISO 144, clipFrac=0.032, mot=0.08)
        //    must still use equal-exposure conservative highlight protection (-0.75 EV, 4f, NO -2 EV short brackets),
        //    which shortens shutter speed (better motion freeze!) with zero mixed-exposure ghosting.
        val breezyHighlight = BurstPlanner.plan(
            mode = ComputationalMode.AUTO_BURST, isManualMode = false, isRawOnly = false,
            supportsManualSensor = true, syncMaxLatency = 0,
            meteredSensorIso = 144, meteredBoost = 100, meteredShutterNs = 2_000_000L,
            autoDecision = null, hwIsoMin = 100, hwIsoMax = 19200,
            hwShutterMinNs = 100_000L, hwShutterMaxNs = 32_000_000_000L,
            telemetry = PreviewTelemetry(
                p10Luma = 0.06, p50Luma = 0.24, p98Luma = 0.96,
                highlightFraction = 0.025, clippedChannelFraction = 0.032, motionScore = 0.08
            ),
            equivFocalMm = 23.5, thermalConstrained = false,
            gyroRadPerSec = 0.05
        )
        assertEquals(4, breezyHighlight.frameCount)
        assertFalse("Moderate daylight highlight should not waste -2 EV short brackets", breezyHighlight.isMixedHdr)
        assertEquals(-0.75, breezyHighlight.exposureOffsetEv, 0.05)
        assertTrue("Equal-exposure underexposure should shorten shutter speed", breezyHighlight.targetShutterNs!! < 2_000_000L)
        assertEquals(0.75f, breezyHighlight.recoveryEv, 0.05f)

        // 2. ZslRingBuffer.clear() must reset headroomPaused & oomEncountered cleanly so switching
        //    lenses never inherits stale memory-pause flags from a prior route.
        var allowMem = false
        val ring = ZslRingBuffer(capacity = 3, hasNativeMemoryHeadroom = { allowMem })
        assertFalse(ring.headroomPaused)
        assertFalse(ring.oomEncountered)
        // Invoke private allocateFrameBuffer via reflection to verify transient pause vs clear() reset
        val allocMethod = ZslRingBuffer::class.java.getDeclaredMethod("allocateFrameBuffer", Int::class.javaPrimitiveType)
        allocMethod.isAccessible = true
        val pausedBuf = allocMethod.invoke(ring, 1024)
        assertNull(pausedBuf)
        assertTrue("Low native headroom should set headroomPaused, not permanent OOM", ring.headroomPaused)
        assertFalse("Transient headroom check must not flag permanent native OOM", ring.oomEncountered)
        ring.clear()
        assertFalse("clear() must reset headroomPaused for next lens", ring.headroomPaused)
        assertFalse("clear() must reset oomEncountered for next lens", ring.oomEncountered)
        allowMem = true
        val okBuf = allocMethod.invoke(ring, 1024)
        assertNotNull("Buffer allocation should succeed once native headroom is available", okBuf)
        assertFalse(ring.headroomPaused)
        assertFalse(ring.oomEncountered)
    }

    @Test fun v0125ZslWatchdogRebindGraceExposureAwarenessAndTransientRecovery() {
        val wd = ZslWatchdog(startupGraceMs = 1_200L, steadyGraceMs = 350L, evalWindowMs = 1_000L)
        val policy = ZslRoutePausePolicy(baseCooldownMs = 15_000L, maxCooldownMs = 45_000L, daylightResumeMinWaitMs = 3_000L)

        // 1. Post-rebindSurface startup stall (exact V0.12.4 shot-8 failure: 500ms stall then steady 20 fps at 27.3ms exp)
        //    must be absorbed by the 1200ms grace period and resolve HEALTHY once steady frames flow.
        wd.arm(nowMs = 10_000L, matchedNow = 0, isStartupOrRebind = true)
        var matched = 0
        // Stalled frames during first 1100ms of rebind grace (only 4 slow frames)
        for (t in listOf(10_400L, 10_700L, 10_950L, 11_150L)) {
            matched++
            assertEquals(
                ZslWatchdogDecision.CONTINUE,
                wd.onFrame(t, matched, exposureNs = 27_300_000L, frameDurationNs = 33_350_000L).decision
            )
        }
        // Grace ends at 11_200ms -> reset measurement window, then steady 20 fps (50ms spacing) for 1s
        assertEquals(ZslWatchdogDecision.CONTINUE, wd.onFrame(11_250L, ++matched, 27_300_000L, 33_350_000L).decision)
        var outcome = ZslWatchdogOutcome(ZslWatchdogDecision.CONTINUE)
        var tNow = 11_300L
        while (tNow <= 12_300L && outcome.decision == ZslWatchdogDecision.CONTINUE) {
            matched++
            outcome = wd.onFrame(tNow, matched, exposureNs = 27_300_000L, frameDurationNs = 33_350_000L)
            tNow += 50L
        }
        assertEquals(ZslWatchdogDecision.HEALTHY, outcome.decision)
        assertTrue("Expected >=18 fps observed after grace", outcome.observedFps >= 18f)

        // 2. Low-light slow shutter (1/15s = 66.7ms -> 15 fps expected, running cleanly at 11 fps) must stay HEALTHY
        wd.arm(nowMs = 20_000L, matchedNow = 100, isStartupOrRebind = false)
        assertEquals(ZslWatchdogDecision.CONTINUE, wd.onFrame(20_400L, 101, 66_667_000L, 67_000_000L).decision)
        var lowLightOut = ZslWatchdogOutcome(ZslWatchdogDecision.CONTINUE)
        var tLow = 20_490L
        var mLow = 101
        while (tLow <= 21_550L && lowLightOut.decision == ZslWatchdogDecision.CONTINUE) {
            mLow++
            lowLightOut = wd.onFrame(tLow, mLow, exposureNs = 66_667_000L, frameDurationNs = 67_000_000L)
            tLow += 90L // ~11.1 fps (would have failed old hardcoded 14 fps threshold!)
        }
        assertEquals(
            "Slow-shutter 11 fps preview at 1/15s must not trigger ZSL fallback",
            ZslWatchdogDecision.HEALTHY,
            lowLightOut.decision
        )

        // 3. Transient cadence drop in low light pauses route 4/ temporarily (NOT permanent blacklist),
        //    prevents reconfiguration loops during cooldown, and recovers automatically on daylight OR lens switch!
        val cd1 = policy.recordTransientPause("4/", nowMs = 30_000L, exposureNs = 27_300_000L)
        assertEquals(15_000L, cd1)
        assertFalse("Transient watchdog pause must never permanently blacklist route", policy.isPermanentlyDisabled("4/"))
        assertFalse("Cooldown blocks immediate re-arm loop", policy.canStream("4/", 35_000L))
        // Still dim indoor at +4s -> stays paused (no thrashing)
        assertFalse(policy.consumeReadyToResume("4/", 34_000L, exposureNs = 27_300_000L, effectiveIso = 3900))
        // User steps outdoors into daylight (1/1145s, ISO 147 like shot-4) -> resumes cleanly!
        assertTrue(
            "Low-light-to-daylight transition should clear transient ZSL pause",
            policy.consumeReadyToResume("4/", 34_000L, exposureNs = 873_506L, effectiveIso = 147)
        )
        assertTrue(policy.canStream("4/", 34_000L))

        // 4. Switching lenses (4/ -> 0/ -> 4/) clears transient pause immediately without clearing permanent disables
        policy.recordTransientPause("4/", nowMs = 40_000L, exposureNs = 30_000_000L)
        assertFalse(policy.canStream("4/", 41_000L))
        policy.onLensSelected("4/")
        assertTrue("Lens switch should allow transiently paused route to stream again", policy.canStream("4/", 41_000L))

        // 5. Genuine stalled RAW delivery (0 matched frames across 10+ live frames) pauses once, then disables permanently on 2nd stall
        wd.arm(nowMs = 50_000L, matchedNow = 50, isStartupOrRebind = false)
        assertEquals(ZslWatchdogDecision.CONTINUE, wd.onFrame(50_400L, 50, 8_000_000L, 33_333_333L).decision)
        var stallOut = ZslWatchdogOutcome(ZslWatchdogDecision.CONTINUE)
        var tSt = 50_500L
        while (tSt <= 51_600L && stallOut.decision == ZslWatchdogDecision.CONTINUE) {
            stallOut = wd.onFrame(tSt, matchedNow = 50, exposureNs = 8_000_000L, frameDurationNs = 33_333_333L)
            tSt += 100L
        }
        assertEquals(ZslWatchdogDecision.STALLED_DELIVERY, stallOut.decision)
        assertFalse("First stalled delivery pauses transiently", policy.recordStalledDelivery("9/", 51_600L))
        assertTrue("Second consecutive stalled delivery disables permanently", policy.recordStalledDelivery("9/", 70_000L))
        assertTrue(policy.isPermanentlyDisabled("9/"))
        policy.onLensSelected("9/")
        assertFalse("Lens switch must not re-enable permanently disabled route", policy.canStream("9/", 71_000L))

        // 6. Exposure-incompatible ZSL rejection (ISO 6400 clamp on shot-9) stays strictly preserved
        assertFalse(
            ZslExposurePolicy.isFrameCompatible(
                frameIso = 11635,
                frameNs = 50_000_000L,
                criteria = ZslFrameCriteria(
                    expectedIso = 6400,
                    expectedNs = 50_000_000L,
                    maxIsoLimit = 6400,
                    maxExposureNs = 50_000_000L,
                    aeOverrideActive = true
                )
            )
        )
    }
}
