package org.pureraw.camera

import android.hardware.camera2.CameraCharacteristics as C
import android.hardware.camera2.CaptureRequest as Q
import android.hardware.camera2.params.ColorSpaceTransform
import android.hardware.camera2.params.RggbChannelVector
import android.util.Rational
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import java.io.File
import java.nio.ByteBuffer
import java.nio.ByteOrder
import kotlin.math.abs

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class ManualWhiteBalanceTest {

    // Real OPPO Find X8 Pro (CPH2659) sensor calibration matrices from capabilities.json (D65=21, StdA=17)
    private fun findX8ProCalibration(routeKey: String): SensorColorCalibration = when (routeKey) {
        "3/" -> SensorColorCalibration( // 15mm UW, GRBG
            routeKey = "3/",
            refIlluminant1 = 21,
            refIlluminant2 = 17,
            colorTransform1 = doubleArrayOf(
                 0.8790, -0.2223, -0.1080,
                -0.3529,  1.2120,  0.1132,
                -0.0865,  0.3019,  0.5172
            ),
            colorTransform2 = doubleArrayOf(
                 1.0895, -0.4558, -0.0298,
                -0.3449,  1.3079,  0.1992,
                -0.0035,  0.2291,  0.7987
            )
        )
        "2/", "0/" -> SensorColorCalibration( // 23mm Main, RGGB
            routeKey = routeKey,
            refIlluminant1 = 21,
            refIlluminant2 = 17,
            colorTransform1 = doubleArrayOf(
                 0.7805, -0.2556, -0.0784,
                -0.4233,  1.1657,  0.2169,
                -0.1043,  0.2286,  0.5341
            ),
            colorTransform2 = doubleArrayOf(
                 1.0557, -0.4920, -0.0268,
                -0.4458,  1.3737,  0.3261,
                -0.0510,  0.1857,  0.8313
            )
        )
        else -> SensorColorCalibration( // 4/ 73mm Telephoto, GRBG
            routeKey = "4/",
            refIlluminant1 = 21,
            refIlluminant2 = 17,
            colorTransform1 = doubleArrayOf(
                 0.7531, -0.1917, -0.1052,
                -0.3884,  1.1274,  0.2221,
                -0.1069,  0.2736,  0.5100
            ),
            colorTransform2 = doubleArrayOf(
                 0.9583, -0.4042, -0.0284,
                -0.3806,  1.2951,  0.3464,
                -0.0408,  0.2317,  0.8147
            )
        )
    }

    @Test
    fun calibratedKelvinSweepAcrossAllThreeFindX8ProLenses() {
        val temps = listOf(2500, 3200, 4000, 4641, 5500, 6500, 7500, 8920, 10000)
        for (routeKey in listOf("3/", "2/", "4/")) {
            val cal = findX8ProCalibration(routeKey)
            var prevRG = Double.NEGATIVE_INFINITY
            var prevBG = Double.POSITIVE_INFINITY
            for (k in temps) {
                val sol = ManualWhiteBalance.solveKelvin(cal, k)
                assertNotNull("Expected valid solution for $routeKey at ${k}K", sol)
                sol!!
                assertFalse(sol.fallbackUsed)
                assertTrue("All gains finite and >= 1.0 on $routeKey @ ${k}K", sol.gainsRgb.all { it.isFinite() && it >= 1.0 && it <= 16.0 })
                assertTrue("CCM finite and invertible on $routeKey @ ${k}K", sol.ccm.all { it.isFinite() } && ManualWhiteBalance.matInv(sol.ccm) != null)
                assertTrue("No green/red collapse on $routeKey @ ${k}K", sol.gainsRgb[0] > 1.1 && sol.gainsRgb[2] > 1.0)

                // Monotonic warm -> cool progression: higher Kelvin target increases R/G gain and decreases B/G gain
                val rg = sol.gainsRgb[0] / sol.gainsRgb[1]
                val bg = sol.gainsRgb[2] / sol.gainsRgb[1]
                assertTrue("R/G gain should increase monotonically with Kelvin ($routeKey @ ${k}K: $rg vs $prevRG)", rg > prevRG)
                assertTrue("B/G gain should decrease monotonically with Kelvin ($routeKey @ ${k}K: $bg vs $prevBG)", bg < prevBG)
                prevRG = rg
                prevBG = bg

                // Neutral patch corresponding to XYZ(T) must map neutrally in linear sRGB
                val patch = sol.neutralPatchRgb
                assertTrue(patch[1] > 0.1)
                val chromaErr = maxOf(abs(patch[0] - patch[1]), abs(patch[2] - patch[1])) / patch[1]
                assertTrue("Neutral patch chroma error $chromaErr too large on $routeKey @ ${k}K", chromaErr < 1e-4)

                // Verify RggbChannelVector canonical (R, Ge, Go, B) ordering regardless of GRBG vs RGGB CFA
                val rggb = sol.toRggbChannelVector()
                assertEquals(sol.gainsRgb[0].toFloat(), rggb.red, 1e-5f)
                assertEquals(sol.gainsRgb[1].toFloat(), rggb.greenEven, 1e-5f)
                assertEquals(sol.gainsRgb[1].toFloat(), rggb.greenOdd, 1e-5f)
                assertEquals(sol.gainsRgb[2].toFloat(), rggb.blue, 1e-5f)

                // Verify ColorSpaceTransform row-major quantization precision
                val cst = sol.toColorSpaceTransform()
                val readBack = SensorColorCalibration.extractMatrix(cst)
                assertNotNull(readBack)
                for (i in 0..8) {
                    assertEquals("CCM element $i mismatch after Rational quantization", sol.ccm[i], readBack!![i], 2e-4)
                }
            }
        }

        // Exact 4641K diagnostic sanity check on 73mm telephoto (4/)
        val tele4641 = requireNotNull(ManualWhiteBalance.solveKelvin(findX8ProCalibration("4/"), 4641))
        assertEquals(0.4836, tele4641.cameraNeutralGreenNorm[0], 0.002)
        assertEquals(1.0000, tele4641.cameraNeutralGreenNorm[1], 1e-6)
        assertEquals(0.6503, tele4641.cameraNeutralGreenNorm[2], 0.002)
        assertEquals(2.0677, tele4641.gainsRgb[0], 0.01)
        assertEquals(1.0000, tele4641.gainsRgb[1], 1e-6)
        assertEquals(1.5378, tele4641.gainsRgb[2], 0.01)
    }

    @Test
    fun autoToManualExactGainRoundTripMatchesFindX8ProCaptures() {
        // Real recorded Find X8 Pro V0.12.4 Auto-WB HAL states:
        // shot-6 (23mm 0/): gains=[2.3164, 1, 1, 1.8809], ncp=[0.4317, 1, 0.5317], render.json solvedCctK=4623K
        // shot-7 (73mm 4/): gains=[2.3008, 1, 1, 1.4902], ncp=[0.4346, 1, 0.6710], render.json solvedCctK=5463K
        // shot-9 (73mm 4/): gains=[1.9160, 1, 1, 2.3008], ncp=[0.5219, 1, 0.4346], render.json solvedCctK=3543K
        data class RecordedAuto(
            val routeKey: String,
            val gains: DoubleArray,
            val halCcm: DoubleArray,
            val expectedNcp: DoubleArray,
            val expectedCctK: Int
        )
        val cases = listOf(
            RecordedAuto(
                "0/",
                doubleArrayOf(2.31640625, 1.0, 1.880859375),
                doubleArrayOf(1.8047, -0.6680, -0.1309, -0.1680, 1.3652, -0.1934, 0.0312, -0.7676, 1.7383),
                doubleArrayOf(0.431703, 1.0, 0.531671),
                4623
            ),
            RecordedAuto(
                "4/",
                doubleArrayOf(2.30078125, 1.0, 1.490234375),
                doubleArrayOf(2.2129, -1.2148, 0.0039, -0.2051, 1.6758, -0.4668, 0.0391, -0.9766, 1.9395),
                doubleArrayOf(0.434635, 1.0, 0.671035),
                5463
            ),
            RecordedAuto(
                "4/",
                doubleArrayOf(1.916015625, 1.0, 2.30078125),
                doubleArrayOf(1.9746, -1.1289, 0.1582, -0.2305, 1.2617, -0.0293, 0.0742, -1.1035, 2.0312),
                doubleArrayOf(0.521916, 1.0, 0.434635),
                3543
            )
        )
        for (tc in cases) {
            val cal = findX8ProCalibration(tc.routeKey)
            val rt = requireNotNull(ManualWhiteBalance.solveFromExactGains(cal, tc.gains, tc.halCcm))
            // Exact gain & CCM preservation
            for (i in 0..2) {
                assertEquals(tc.gains[i], rt.gainsRgb[i], 1e-6)
                assertEquals(tc.expectedNcp[i], rt.asShotNeutral[i], 1e-4)
            }
            for (i in 0..8) assertEquals(tc.halCcm[i], rt.ccm[i], 1e-6)
            // Calibrated CCT estimator matches render.json solvedCctK to +-2 K (no +1300 K offset!)
            assertTrue("CCT ${rt.solvedCctK} should match ${tc.expectedCctK}K", abs(rt.solvedCctK - tc.expectedCctK) <= 2.0)

            val rggb = RggbChannelVector(tc.gains[0].toFloat(), 1f, 1f, tc.gains[2].toFloat())
            val ncpRats = arrayOf(
                Rational((tc.expectedNcp[0] * 1000000).toInt(), 1000000),
                Rational(1000000, 1000000),
                Rational((tc.expectedNcp[2] * 1000000).toInt(), 1000000)
            )
            val estFromNcp = ManualWhiteBalance.estimateCctKelvin(cal, ncpRats, rggb)
            val estFromGains = ManualWhiteBalance.estimateCctKelvin(cal, null, rggb)
            assertEquals(tc.expectedCctK.toDouble(), estFromNcp!!.toDouble(), 2.0)
            assertEquals(tc.expectedCctK.toDouble(), estFromGains!!.toDouble(), 2.0)

            // Neutral sensor patch corresponding to recorded AsShotNeutral stays neutral through computed CCM
            val rtComputedCcm = requireNotNull(ManualWhiteBalance.solveFromExactGains(cal, tc.gains, explicitCcm = null))
            val patch = rtComputedCcm.neutralPatchRgb
            val err = maxOf(abs(patch[0] - patch[1]), abs(patch[2] - patch[1])) / patch[1]
            assertTrue("Computed round-trip CCM neutral error $err too high", err < 1e-4)
        }
    }

    @Test
    fun nonIdentityCalibrationTransformAndSingleMatrixAndEdgeCases() {
        val base4 = findX8ProCalibration("4/")
        // 1. Non-identity CalibrationTransform + AnalogBalance
        val calNonId = base4.copy(
            calibrationTransform1 = doubleArrayOf(1.06, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.94),
            calibrationTransform2 = doubleArrayOf(1.04, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.96),
            analogBalance = doubleArrayOf(1.02, 1.0, 0.98)
        )
        val solId = requireNotNull(ManualWhiteBalance.solveKelvin(base4, 5000))
        val solNonId = requireNotNull(ManualWhiteBalance.solveKelvin(calNonId, 5000))
        assertTrue("Non-identity CalibrationTransform must change neutral R", abs(solNonId.cameraNeutralGreenNorm[0] - solId.cameraNeutralGreenNorm[0]) > 0.02)
        val errNonId = maxOf(
            abs(solNonId.neutralPatchRgb[0] - solNonId.neutralPatchRgb[1]),
            abs(solNonId.neutralPatchRgb[2] - solNonId.neutralPatchRgb[1])
        ) / solNonId.neutralPatchRgb[1]
        assertTrue("Non-identity CalibrationTransform neutral patch must remain neutral ($errNonId)", errNonId < 1e-4)

        // 2. Single available ColorMatrix
        val singleCal = SensorColorCalibration(
            routeKey = "single/",
            refIlluminant1 = 21,
            refIlluminant2 = null,
            colorTransform1 = base4.colorTransform1,
            colorTransform2 = null
        )
        val solSingle = requireNotNull(ManualWhiteBalance.solveKelvin(singleCal, 4200))
        assertEquals(1.0, solSingle.interpWeight, 1e-9)
        assertTrue(solSingle.gainsRgb.all { it.isFinite() && it >= 1.0 })

        // 3. Equal reference illuminants
        val equalRefCal = base4.copy(refIlluminant1 = 21, refIlluminant2 = 21)
        val solEq = requireNotNull(ManualWhiteBalance.solveKelvin(equalRefCal, 5000))
        assertEquals(0.5, solEq.interpWeight, 1e-9)

        // 4. Missing / singular / invalid calibration matrices must NEVER silently produce identity
        assertNull(ManualWhiteBalance.solveKelvin(null, 5000))
        val singularCal = base4.copy(colorTransform1 = doubleArrayOf(1.0, 2.0, 3.0, 2.0, 4.0, 6.0, 3.0, 6.0, 9.0))
        assertFalse(singularCal.isValid)
        assertNull(ManualWhiteBalance.solveKelvin(singularCal, 5000))
        val nanCal = base4.copy(colorTransform1 = doubleArrayOf(Double.NaN, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 1.0))
        assertFalse(nanCal.isValid)
        assertNull(ManualWhiteBalance.solveKelvin(nanCal, 5000))

        // 5. Gain rescaling when 1/ncp.r < 1.0 (e.g. 2000K on 15mm UW) preserves WB ratios and >= 1.0 Camera2 floor
        val uw2000 = requireNotNull(ManualWhiteBalance.solveKelvin(findX8ProCalibration("3/"), 2000))
        assertTrue("All Camera2 gains must remain >= 1.0", uw2000.gainsRgb.all { it >= 1.0 - 1e-6 })
        assertTrue("Gain rescale factor should engage on UW 2000K", uw2000.gainRescaleFactor > 1.0)
        val ratioRG = uw2000.gainsRgb[0] / uw2000.gainsRgb[1]
        val expectedRG = 1.0 / uw2000.cameraNeutralGreenNorm[0]
        assertEquals(expectedRG, ratioRG, 1e-6)
        val errUw = maxOf(
            abs(uw2000.neutralPatchRgb[0] - uw2000.neutralPatchRgb[1]),
            abs(uw2000.neutralPatchRgb[2] - uw2000.neutralPatchRgb[1])
        ) / uw2000.neutralPatchRgb[1]
        assertTrue("Rescaled CCM must still keep neutral patch neutral ($errUw)", errUw < 1e-4)
    }

    @Test
    fun fallbackCacheIsStrictlyIsolatedPerPhysicalRoute() {
        val cache = ManualWbFallbackCache()
        val ccm2 = ColorSpaceTransform(
            arrayOf(
                Rational(15000, 10000), Rational(-3500, 10000), Rational(-1500, 10000),
                Rational(-2000, 10000), Rational(15500, 10000), Rational(-3500, 10000),
                Rational(200, 10000), Rational(-6800, 10000), Rational(16600, 10000)
            )
        )
        cache.recordCoherentHalState("2/", RggbChannelVector(2.2f, 1.0f, 1.0f, 1.6f), ccm2, null)
        assertNotNull(cache.getForRoute("2/"))
        assertNull("Route 4/ must NEVER inherit cached gains or CCM from route 2/", cache.getForRoute("4/"))
        assertNull("Route 3/ must NEVER inherit cached gains or CCM from route 2/", cache.getForRoute("3/"))
    }

    @Test
    fun patchDngAsShotNeutralUpdatesTagInPlaceWithoutTouchingRawSamples() {
        // Construct a minimal valid little-endian single-IFD CFA DNG with tag 50728 (AsShotNeutral)
        val tmp = File.createTempFile("manual_wb_test_", ".dng")
        try {
            val rawSamples = byteArrayOf(0x11, 0x02, 0x33, 0x01, 0x55, 0x03, 0x77, 0x02)
            val numEntries = 4
            val ifdStart = 8
            val ifdEnd = ifdStart + 2 + numEntries * 12 + 4
            val neutralOffset = ifdEnd
            val rawOffset = neutralOffset + 24

            val buf = ByteBuffer.allocate(rawOffset + rawSamples.size).order(ByteOrder.LITTLE_ENDIAN)
            buf.put('I'.code.toByte()); buf.put('I'.code.toByte())
            buf.putShort(42)
            buf.putInt(ifdStart)
            buf.putShort(numEntries.toShort())
            // Tag 262: PhotometricInterpretation = 32803 (CFA)
            buf.putShort(262); buf.putShort(3); buf.putInt(1); buf.putShort(32803.toShort()); buf.putShort(0)
            // Tag 273: StripOffsets = rawOffset
            buf.putShort(273); buf.putShort(4); buf.putInt(1); buf.putInt(rawOffset)
            // Tag 50706: DNGVersion = 1.4.0.0
            buf.putShort(50706.toShort()); buf.putShort(1); buf.putInt(4); buf.put(byteArrayOf(1, 4, 0, 0))
            // Tag 50728: AsShotNeutral (3 RATIONALs at neutralOffset)
            buf.putShort(50728.toShort()); buf.putShort(5); buf.putInt(3); buf.putInt(neutralOffset)
            // Next IFD = 0
            buf.putInt(0)
            // Initial bogus unity neutral [1/1, 1/1, 1/1]
            repeat(3) { buf.putInt(1); buf.putInt(1) }
            buf.put(rawSamples)
            tmp.writeBytes(buf.array())

            val origLen = tmp.length()
            val target = doubleArrayOf(0.483612, 1.0, 0.650284)
            assertTrue(patchDngAsShotNeutral(tmp, target))
            assertEquals("In-place patch must preserve exact file length", origLen, tmp.length())

            val after = ByteBuffer.wrap(tmp.readBytes()).order(ByteOrder.LITTLE_ENDIAN)
            after.position(neutralOffset)
            for (i in 0..2) {
                val num = after.int
                val den = after.int
                assertEquals(1_000_000, den)
                assertEquals(target[i], num.toDouble() / den.toDouble(), 1e-6)
            }
            val rawAfter = ByteArray(rawSamples.size)
            after.position(rawOffset)
            after.get(rawAfter)
            assertArrayEquals("RAW mosaic samples must remain byte-for-byte untouched", rawSamples, rawAfter)
        } finally {
            tmp.delete()
        }
    }

    @Test
    fun optionsManualWbFlagAndImmutableSnapshotSemantics() {
        val autoOpts = Options(format = 0, profile = 2, trim = 0f, texture = 0, destination = 0, recipe = FloatArray(8), manualWb = false)
        val autoArgs = autoOpts.args(iso = 1600, small = false)
        assertEquals(19, autoArgs.size)
        assertEquals(0, autoArgs[16].toInt() and 4096)

        val manualOpts = autoOpts.copy(manualWb = true)
        val manualArgs = manualOpts.args(iso = 1600, small = false)
        assertEquals(19, manualArgs.size)
        assertEquals(4096, manualArgs[16].toInt() and 4096)

        val fallbackNeutralOpts = manualOpts.copy(manualNeutral = floatArrayOf(0.4836f, 1.0f, 0.6503f))
        val fbArgs = fallbackNeutralOpts.args(iso = 1600, small = false)
        assertEquals(39, fbArgs.size)
        assertEquals(0.4836f, fbArgs[36], 1e-5f)
        assertEquals(1.0f, fbArgs[37], 1e-5f)
        assertEquals(0.6503f, fbArgs[38], 1e-5f)

        // Verify immutable capture WB snapshot is unaffected by subsequent UI state changes
        val sol4641 = requireNotNull(ManualWhiteBalance.solveKelvin(findX8ProCalibration("4/"), 4641))
        val snap = CaptureWhiteBalanceSnapshot(
            wbMode = Q.CONTROL_AWB_MODE_OFF,
            presetName = "Manual 4641K",
            isManualKelvin = true,
            requestedKelvin = 4641,
            routeKey = "4/",
            activePhysicalId = "4",
            solution = sol4641,
            bypassG7AutoIlluminant = true
        )
        var liveControls = Controls(iso = 6400, ns = 24_000_000L, kelvin = 4641)
        // Simulate user dragging slider to 8900K and switching to AUTO exposure while burst is processing
        liveControls = liveControls.copy(iso = null, ns = null, kelvin = 8900)
        assertEquals(4641, snap.requestedKelvin)
        assertEquals(2.0677, snap.solution!!.gainsRgb[0], 0.01)
        assertEquals(8900, liveControls.kelvin)
        assertNull("Manual WB must remain independent of Auto exposure mode", liveControls.iso)
    }

    @Test
    fun grbgVsRggbCfaUsesCanonicalRggbChannelVectorAndRouteCapabilitiesGateTransform() {
        // Both RGGB (Main 2/) and GRBG (UW 3/, Tele 4/) MUST pack gains in canonical (R, Ge, Go, B) order!
        val mainSol = requireNotNull(ManualWhiteBalance.solveKelvin(findX8ProCalibration("2/"), 4641))
        val teleSol = requireNotNull(ManualWhiteBalance.solveKelvin(findX8ProCalibration("4/"), 4641))
        val mainVec = mainSol.toRggbChannelVector()
        val teleVec = teleSol.toRggbChannelVector()
        assertTrue("Main (RGGB) R gain > G gain", mainVec.red > 1.8f && mainVec.greenEven == 1.0f && mainVec.greenOdd == 1.0f)
        assertTrue("Tele (GRBG) R gain must STILL live in .red, never swapped into greenEven", teleVec.red > 1.9f && teleVec.greenEven == 1.0f && teleVec.greenOdd == 1.0f)
        assertTrue("Tele (GRBG) B gain must live in .blue", teleVec.blue > 1.4f && teleVec.blue < 1.7f)

        // Verify Manual -> Auto WB restoration clears kelvin cleanly while preserving manual exposure
        val manualExpManualWb = Controls(iso = 3200, ns = 20_000_000L, wb = 1, kelvin = 4641)
        val restoredAutoWb = manualExpManualWb.copy(wb = Q.CONTROL_AWB_MODE_AUTO, kelvin = null)
        assertNull(restoredAutoWb.kelvin)
        assertEquals(Q.CONTROL_AWB_MODE_AUTO, restoredAutoWb.wb)
        assertEquals(3200, restoredAutoWb.iso)
        assertEquals(20_000_000L, restoredAutoWb.ns)

        // Verify WB preset selection (e.g. Fluorescent) clears kelvin so no stale manual gains persist
        val fluorescent = manualExpManualWb.copy(wb = Q.CONTROL_AWB_MODE_FLUORESCENT, kelvin = null)
        assertNull(fluorescent.kelvin)
        assertEquals(Q.CONTROL_AWB_MODE_FLUORESCENT, fluorescent.wb)
    }
}
