package org.pureraw.camera

import android.graphics.ImageFormat
import android.graphics.Rect
import android.hardware.camera2.CameraCharacteristics as C
import android.hardware.camera2.CaptureRequest as Q
import android.hardware.camera2.params.BlackLevelPattern
import android.hardware.camera2.params.ColorSpaceTransform
import android.util.Range
import android.util.Rational
import android.util.Size
import android.util.SizeF
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows
import org.robolectric.annotation.Config
import org.robolectric.shadows.ShadowCameraCharacteristics
import java.util.zip.ZipFile

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35])
class UniversalMultiCamTest {
    @get:Rule val temp = TemporaryFolder()

    private class FakeCameraSpec(
        val id: String,
        val chars: C,
        val stream: CameraStreamSnapshot? = null,
        val physicalIds: Set<String> = emptySet(),
        val requestKeys: Set<String> = setOf(
            Q.SENSOR_EXPOSURE_TIME.name,
            Q.SENSOR_SENSITIVITY.name,
            Q.SENSOR_FRAME_DURATION.name,
            Q.COLOR_CORRECTION_MODE.name,
            Q.COLOR_CORRECTION_GAINS.name,
            Q.COLOR_CORRECTION_TRANSFORM.name
        ),
        val resultKeys: Set<String> = emptySet(),
        val physicalRequestKeys: Set<String> = emptySet()
    )

    private class FakeCameraSource(
        private val publicIds: List<String>,
        specs: List<FakeCameraSpec>
    ) : CameraInspectionSource {
        private val byId = specs.associateBy { it.id }

        override fun cameraIdList(): List<String> = publicIds
        override fun getCharacteristics(cameraId: String): C =
            byId[cameraId]?.chars ?: throw IllegalArgumentException("Unknown camera $cameraId")
        override fun physicalCameraIds(cameraId: String, c: C): Set<String> =
            byId[cameraId]?.physicalIds ?: emptySet()
        override fun streamSnapshot(cameraId: String, c: C): CameraStreamSnapshot? =
            byId[cameraId]?.stream
        override fun formatSizes(c: C, format: Int): Pair<List<Size>, List<Size>> =
            emptyList<Size>() to emptyList()
        override fun requestKeyNames(cameraId: String, c: C): Set<String> =
            byId[cameraId]?.requestKeys ?: emptySet()
        override fun resultKeyNames(cameraId: String, c: C): Set<String> =
            byId[cameraId]?.resultKeys ?: emptySet()
        override fun physicalRequestKeyNames(cameraId: String, c: C): Set<String> =
            byId[cameraId]?.physicalRequestKeys ?: emptySet()
    }

    private fun identityTransform(): ColorSpaceTransform = ColorSpaceTransform(
        arrayOf(
            Rational(1, 1), Rational(0, 1), Rational(0, 1),
            Rational(0, 1), Rational(1, 1), Rational(0, 1),
            Rational(0, 1), Rational(0, 1), Rational(1, 1)
        )
    )

    private fun makeChars(
        facing: Int? = C.LENS_FACING_BACK,
        orientation: Int? = 90,
        focals: FloatArray? = floatArrayOf(6.06f),
        physSize: SizeF? = SizeF(8.93f, 6.70f),
        pixelArray: Size? = Size(4096, 3072),
        activeArray: Rect? = Rect(0, 0, 4096, 3072),
        cfa: Int? = C.SENSOR_INFO_COLOR_FILTER_ARRANGEMENT_RGGB,
        blackLevel: Int = 64,
        whiteLevel: Int? = 1023,
        includeColorTransform: Boolean = true,
        includeForwardMatrix: Boolean = true,
        rawCap: Boolean = true,
        manualCap: Boolean = true,
        logicalCap: Boolean = false,
        isoMax: Int = 12800,
        zoomRange: Range<Float>? = null
    ): C {
        val c = ShadowCameraCharacteristics.newCameraCharacteristics()
        val s = Shadows.shadowOf(c)
        if (facing != null) s.set(C.LENS_FACING, facing)
        if (orientation != null) s.set(C.SENSOR_ORIENTATION, orientation)
        if (focals != null) s.set(C.LENS_INFO_AVAILABLE_FOCAL_LENGTHS, focals)
        if (physSize != null) s.set(C.SENSOR_INFO_PHYSICAL_SIZE, physSize)
        if (pixelArray != null) s.set(C.SENSOR_INFO_PIXEL_ARRAY_SIZE, pixelArray)
        if (activeArray != null) s.set(C.SENSOR_INFO_ACTIVE_ARRAY_SIZE, activeArray)
        if (cfa != null) s.set(C.SENSOR_INFO_COLOR_FILTER_ARRANGEMENT, cfa)
        if (blackLevel >= 0) {
            s.set(C.SENSOR_BLACK_LEVEL_PATTERN, BlackLevelPattern(intArrayOf(blackLevel, blackLevel, blackLevel, blackLevel)))
        }
        if (whiteLevel != null) s.set(C.SENSOR_INFO_WHITE_LEVEL, whiteLevel)
        if (includeColorTransform) {
            s.set(C.SENSOR_REFERENCE_ILLUMINANT1, C.SENSOR_REFERENCE_ILLUMINANT1_D65)
            s.set(C.SENSOR_COLOR_TRANSFORM1, identityTransform())
            s.set(C.SENSOR_CALIBRATION_TRANSFORM1, identityTransform())
        }
        if (includeForwardMatrix) {
            s.set(C.SENSOR_FORWARD_MATRIX1, identityTransform())
        }
        s.set(C.INFO_SUPPORTED_HARDWARE_LEVEL, C.INFO_SUPPORTED_HARDWARE_LEVEL_3)
        s.set(C.SENSOR_INFO_SENSITIVITY_RANGE, Range(50, isoMax))
        s.set(C.SENSOR_INFO_EXPOSURE_TIME_RANGE, Range(100_000L, 30_000_000_000L))
        s.set(C.CONTROL_AE_AVAILABLE_MODES, intArrayOf(Q.CONTROL_AE_MODE_OFF, Q.CONTROL_AE_MODE_ON))
        s.set(C.CONTROL_AWB_AVAILABLE_MODES, intArrayOf(Q.CONTROL_AWB_MODE_OFF, Q.CONTROL_AWB_MODE_AUTO, Q.CONTROL_AWB_MODE_DAYLIGHT))
        s.set(C.SYNC_MAX_LATENCY, C.SYNC_MAX_LATENCY_PER_FRAME_CONTROL)
        val caps = mutableListOf<Int>()
        if (rawCap) caps.add(C.REQUEST_AVAILABLE_CAPABILITIES_RAW)
        if (manualCap) caps.add(C.REQUEST_AVAILABLE_CAPABILITIES_MANUAL_SENSOR)
        if (logicalCap) caps.add(C.REQUEST_AVAILABLE_CAPABILITIES_LOGICAL_MULTI_CAMERA)
        s.set(C.REQUEST_AVAILABLE_CAPABILITIES, caps.toIntArray())
        if (zoomRange != null) {
            s.set(C.CONTROL_ZOOM_RATIO_RANGE, zoomRange)
        }
        return c
    }

    private fun stream(
        rawSizes: List<Size> = listOf(Size(4096, 3072)),
        highResRawSizes: List<Size> = emptyList(),
        previewSizes: List<Size> = listOf(Size(1920, 1440), Size(1440, 1080), Size(1280, 960)),
        yuvSizes: List<Size> = listOf(Size(1440, 1080))
    ): CameraStreamSnapshot {
        val fmts = mutableListOf(ImageFormat.YUV_420_888)
        if (rawSizes.isNotEmpty() || highResRawSizes.isNotEmpty()) fmts.add(ImageFormat.RAW_SENSOR)
        return CameraStreamSnapshot(
            outputFormats = fmts.toIntArray(),
            rawSizes = rawSizes,
            highResRawSizes = highResRawSizes,
            previewSizes = previewSizes,
            yuvSizes = yuvSizes
        )
    }

    // -------------------------------------------------------------------------
    // 1. OPPO Find X8 Pro (CPH2659) Topology — Preserve Existing 15/23/73mm Behavior
    // -------------------------------------------------------------------------

    @Test fun oppoFindX8ProTopologyPreserves15mm23mm73mmDirectPhysicalRoutes() {
        val c0 = makeChars(focals = floatArrayOf(6.06f), physSize = SizeF(8.93f, 6.70f), logicalCap = true, isoMax = 19200, zoomRange = Range(0.6f, 120f))
        val c1 = makeChars(facing = C.LENS_FACING_FRONT, focals = floatArrayOf(3.0f), physSize = SizeF(4.8f, 3.6f))
        val c2 = makeChars(focals = floatArrayOf(6.06f), physSize = SizeF(8.93f, 6.70f), isoMax = 6400)
        val c3 = makeChars(focals = floatArrayOf(2.31f), physSize = SizeF(5.24f, 3.93f), cfa = C.SENSOR_INFO_COLOR_FILTER_ARRANGEMENT_GRBG, isoMax = 19200)
        val c4 = makeChars(focals = floatArrayOf(13.85f), physSize = SizeF(6.55f, 4.91f), cfa = C.SENSOR_INFO_COLOR_FILTER_ARRANGEMENT_GRBG, isoMax = 19200)

        val src = FakeCameraSource(
            publicIds = listOf("0", "1", "2", "3", "4"),
            specs = listOf(
                FakeCameraSpec("0", c0, stream(), physicalIds = setOf("2", "3", "4")),
                FakeCameraSpec("1", c1, stream()),
                FakeCameraSpec("2", c2, stream()),
                FakeCameraSpec("3", c3, stream()),
                FakeCameraSpec("4", c4, stream())
            )
        )
        val survey = Survey().apply { discover(src) }
        val visible = opticalRoutes(survey.routes)

        assertEquals(listOf("3/", "0/", "4/"), visible.map { it.key })
        assertEquals(listOf("15mm", "23mm", "73mm"), visible.map { it.name() })
        assertTrue(visible.all { it.strategy == RoutingStrategy.DIRECT_PHYSICAL })
        assertTrue(visible.all { it.effectiveRaw == Size(4096, 3072) })
        assertTrue(visible.all { it.manual() })
        // Deduplicated alternatives (2/, 0/2, 0/3, 0/4, 0/z:3, 0/z:4) must be recorded cleanly in rejectedLenses
        assertTrue(survey.rejectedLenses.any { it.cameraId == "0/4" && it.reason.contains("deduplicated_in_favor_of_4/") })
        assertTrue(survey.rejectedLenses.any { it.cameraId == "1" && it.reason.startsWith("non_rear_facing") })
    }

    // -------------------------------------------------------------------------
    // 2. Xiaomi Logical Multi-Camera Topology (Public IDs ["0", "1"] Only)
    // -------------------------------------------------------------------------

    @Test fun xiaomiLogicalMultiCameraExposesAllPhysicalAuxLensesEvenWhenChildrenOmitPreviewAndFacing() {
        // Public cameraIdList ONLY contains logical rear "0" and front "1".
        // Auxiliary sensors "2" (23mm), "3" (14mm UW), "4" (75mm Tele) exist ONLY inside logical "0".physicalCameraIds.
        // Children "3" and "4" omit SurfaceTexture preview sizes and omit LENS_FACING/SENSOR_ORIENTATION (inheriting from parent "0").
        val c0 = makeChars(
            focals = floatArrayOf(6.9f), physSize = SizeF(10.5f, 7.87f),
            logicalCap = true, zoomRange = Range(0.6f, 60f)
        )
        val c1 = makeChars(facing = C.LENS_FACING_FRONT, focals = floatArrayOf(3.2f), physSize = SizeF(4.8f, 3.6f))
        val c2 = makeChars(
            focals = floatArrayOf(6.9f), physSize = SizeF(10.5f, 7.87f),
            cfa = C.SENSOR_INFO_COLOR_FILTER_ARRANGEMENT_RGGB
        )
        val c3 = makeChars(
            facing = null, orientation = null,
            focals = floatArrayOf(2.15f), physSize = SizeF(5.4f, 4.05f), // ~13.8mm -> 14mm UW
            cfa = C.SENSOR_INFO_COLOR_FILTER_ARRANGEMENT_BGGR, blackLevel = 128, whiteLevel = 4095
        )
        val c4 = makeChars(
            facing = null, orientation = null,
            focals = floatArrayOf(14.5f), physSize = SizeF(6.7f, 5.02f), // ~75mm Tele
            cfa = C.SENSOR_INFO_COLOR_FILTER_ARRANGEMENT_GBRG, blackLevel = 64, whiteLevel = 1023
        )

        val src = FakeCameraSource(
            publicIds = listOf("0", "1"),
            specs = listOf(
                FakeCameraSpec(
                    "0", c0, stream(rawSizes = listOf(Size(4000, 3000))),
                    physicalIds = setOf("2", "3", "4"),
                    physicalRequestKeys = setOf(Q.SENSOR_EXPOSURE_TIME.name, Q.SENSOR_SENSITIVITY.name, Q.SENSOR_FRAME_DURATION.name)
                ),
                FakeCameraSpec("1", c1, stream()),
                FakeCameraSpec("2", c2, stream(rawSizes = listOf(Size(4000, 3000)), previewSizes = emptyList())),
                FakeCameraSpec("3", c3, stream(rawSizes = listOf(Size(4000, 3000)), previewSizes = emptyList())),
                FakeCameraSpec("4", c4, stream(rawSizes = listOf(Size(4000, 3000)), previewSizes = emptyList()))
            )
        )
        val survey = Survey().apply { discover(src) }
        val visible = opticalRoutes(survey.routes)

        assertEquals("All 3 optical lenses MUST be discovered on logical-only Xiaomi topology", 3, visible.size)
        assertEquals(listOf("14mm", "23mm", "75mm"), visible.map { it.name() })
        assertEquals("0/3", visible[0].key)
        assertEquals(RoutingStrategy.LOGICAL_PHYSICAL, visible[0].strategy)
        assertEquals(Size(4000, 3000), visible[0].effectiveRaw)
        assertEquals(90, visible[0].sensorOrientation) // inherited cleanly from logical parent
        assertEquals("0/", visible[1].key)
        assertEquals(RoutingStrategy.DIRECT_PHYSICAL, visible[1].strategy)
        assertEquals("0/4", visible[2].key)
        assertEquals(RoutingStrategy.LOGICAL_PHYSICAL, visible[2].strategy)
        assertEquals(Size(4000, 3000), visible[2].effectiveRaw)
        // Kelvin manual WB must also work on Strategy B auxiliary sensors!
        assertTrue(visible[0].supportsKelvinViaGains)
        assertTrue(visible[2].supportsKelvinViaGains)
    }

    @Test fun xiaomiLogicalMultiCameraSelectsStrategyCWhenAuxChildOmitsRawButParentExposesRawAndZoom() {
        // Logical "0" exposes RAW_SENSOR + zoomRatioRange=[0.6, 30.0].
        // Child "3" (14mm UW) has valid Bayer calibration metadata, NO child RAW_SENSOR capability/sizes.
        // Strategy C (LOGICAL_ZOOM) should be chosen over preview-only Strategy B (0/3) with runtime verification!
        val c0 = makeChars(
            focals = floatArrayOf(6.9f), physSize = SizeF(10.5f, 7.87f),
            logicalCap = true, rawCap = true, zoomRange = Range(0.6f, 30f)
        )
        val c3 = makeChars(
            focals = floatArrayOf(2.15f), physSize = SizeF(5.4f, 4.05f),
            rawCap = false, cfa = C.SENSOR_INFO_COLOR_FILTER_ARRANGEMENT_GRBG
        )
        val src = FakeCameraSource(
            publicIds = listOf("0"),
            specs = listOf(
                FakeCameraSpec("0", c0, stream(rawSizes = listOf(Size(4000, 3000))), physicalIds = setOf("3")),
                FakeCameraSpec("3", c3, stream(rawSizes = emptyList(), previewSizes = emptyList()))
            )
        )
        val survey = Survey().apply { discover(src) }
        val visible = opticalRoutes(survey.routes)

        assertEquals(2, visible.size)
        val uw = visible.first { it.name() == "14mm" }
        assertEquals(RoutingStrategy.LOGICAL_ZOOM, uw.strategy)
        assertEquals("0/z:3", uw.key)
        assertEquals("3", uw.targetPhysicalId)
        assertEquals(Size(4000, 3000), uw.effectiveRaw)
        assertNotNull(uw.zoomRatio)
        assertEquals(0.6f, uw.zoomRatio!!, 0.05f)
        assertTrue(uw.supportsKelvinViaGains)
    }

    // -------------------------------------------------------------------------
    // 3. Samsung Logical Multi-Camera (Multi-Focal Array + 20 MP Aux RAW)
    // -------------------------------------------------------------------------

    @Test fun samsungLogicalMultiFocalArrayAnd20MpRawDoNotBreakDiscoveryOrCollapseAuxLenses() {
        // Logical "0" advertises multiple focal lengths [2.2, 6.7, 15.1] (old singleOrNull() returned null!).
        // Child "5" (13mm UW) only offers 20 MP RAW (5184x3888 = 20.15 MP > old 16.5 MP limit, <= 25 MP native cap).
        // Child "6" (70mm Tele) offers 12 MP RAW (4000x3000).
        val c0 = makeChars(
            focals = floatArrayOf(2.2f, 6.7f, 15.1f), physSize = SizeF(9.8f, 7.35f),
            logicalCap = true, zoomRange = Range(0.6f, 30f)
        )
        val c2 = makeChars(focals = floatArrayOf(6.7f), physSize = SizeF(9.8f, 7.35f)) // ~23.6mm -> 24mm
        val c5 = makeChars(focals = floatArrayOf(2.2f), physSize = SizeF(5.8f, 4.35f)) // ~13.1mm -> 13mm
        val c6 = makeChars(focals = floatArrayOf(15.1f), physSize = SizeF(7.4f, 5.55f)) // ~70.4mm -> 70mm

        val src = FakeCameraSource(
            publicIds = listOf("0", "1", "2"),
            specs = listOf(
                FakeCameraSpec("0", c0, stream(rawSizes = listOf(Size(4000, 3000))), physicalIds = setOf("2", "5", "6")),
                FakeCameraSpec("1", makeChars(facing = C.LENS_FACING_FRONT), stream()),
                FakeCameraSpec("2", c2, stream(rawSizes = listOf(Size(4000, 3000)))),
                FakeCameraSpec("5", c5, stream(rawSizes = listOf(Size(5184, 3888)))),
                FakeCameraSpec("6", c6, stream(rawSizes = listOf(Size(4000, 3000))))
            )
        )
        val survey = Survey().apply { discover(src) }
        val visible = opticalRoutes(survey.routes)

        assertEquals(listOf("13mm", "24mm", "71mm"), visible.map { it.name() })
        val main = visible.first { it.name() == "24mm" }
        assertNotNull("Multi-focal logical camera must still resolve primary 1x focal length", main.focal)
        val uw = visible.first { it.name() == "13mm" }
        assertEquals("20 MP aux RAW within 25 MP native cap must remain enabled", Size(5184, 3888), uw.effectiveRaw)
        assertEquals("raw_above_16_5mp_using_25mp_cap", uw.rawSupportReason)
    }

    // -------------------------------------------------------------------------
    // 4. Hidden Physical Cameras (Empty physicalCameraIds, <1x Zoom Only)
    // -------------------------------------------------------------------------

    @Test fun hiddenPhysicalCamerasDiscoverSub1xOpticalZoomWithoutFabricatingDigitalZoom() {
        // Logical "0" hides physicalCameraIds completely (empty set), advertises single focal 6.8mm,
        // and zoomRatioRange = [0.5, 10.0].
        // Sub-1.0x ultrawide (0.5x) is physically impossible by digital crop -> discoverable via Strategy C.
        // 2x / 5x / 10x are NOT in LENS_INFO_AVAILABLE_FOCAL_LENGTHS -> MUST NOT fabricate fake optical lenses!
        val c0 = makeChars(
            focals = floatArrayOf(6.8f), physSize = SizeF(9.8f, 7.35f),
            logicalCap = true, zoomRange = Range(0.5f, 10.0f)
        )
        val src = FakeCameraSource(
            publicIds = listOf("0"),
            specs = listOf(FakeCameraSpec("0", c0, stream(), physicalIds = emptySet()))
        )
        val survey = Survey().apply { discover(src) }
        val visible = opticalRoutes(survey.routes)

        assertEquals("Should expose 1x main + 0.5x optical UW only (never fake digital zoom)", 2, visible.size)
        val uw = visible[0]
        assertEquals(RoutingStrategy.LOGICAL_ZOOM, uw.strategy)
        assertEquals(0.5f, uw.zoomRatio!!, 1e-4f)
        assertNull(uw.targetPhysicalId)
        assertEquals("12mm", uw.name())

        // Runtime verification MUST block RAW if HAL stays on main sensor (digital crop only)!
        val cropDecision = SensorCalibrationResolver.resolveMetadata(
            route = uw,
            streamMode = SessionStreamMode.LOGICAL_ZOOM_PREVIEW_RAW,
            activePhys = "0",
            deliveredFocal = 6.8f,
            physicalResultKeys = emptySet(),
            characteristicsById = survey.characteristicsById
        )
        assertFalse("Digital crop must NEVER pass optical RAW verification", cropDecision.verifiedOpticalMatch)
        assertTrue(cropDecision.mismatchReason!!.contains("digital_crop_only"))

        // Even if activePhys shifts to an unknown/hidden ID "9" whose CameraCharacteristics are unavailable,
        // RAW MUST STILL be blocked so main sensor calibration is NEVER reused on an uncalibrated aux sensor!
        val unknownSensorDecision = SensorCalibrationResolver.resolveMetadata(
            route = uw,
            streamMode = SessionStreamMode.LOGICAL_ZOOM_PREVIEW_RAW,
            activePhys = "9",
            deliveredFocal = 2.0f,
            physicalResultKeys = emptySet(),
            characteristicsById = survey.characteristicsById
        )
        assertFalse("Missing physical sensor calibration must block RAW", unknownSensorDecision.verifiedOpticalMatch)
        assertTrue(unknownSensorDecision.mismatchReason!!.contains("missing_physical_sensor_calibration"))
    }

    // -------------------------------------------------------------------------
    // 5. Independently Accessible Auxiliary Cameras With Arbitrary Non-0..4 IDs
    // -------------------------------------------------------------------------

    @Test fun independentAuxiliaryCamerasWithArbitraryIdsWorkWithoutHardcodedIdAssumptions() {
        val cMain = makeChars(focals = floatArrayOf(6.0f), physSize = SizeF(8.64f, 6.48f))   // 24mm
        val cUw = makeChars(focals = floatArrayOf(2.2f), physSize = SizeF(5.28f, 3.96f))     // 14mm
        val cTele = makeChars(focals = floatArrayOf(18.0f), physSize = SizeF(6.48f, 4.86f))  // 96mm
        val cFront = makeChars(facing = C.LENS_FACING_FRONT, focals = floatArrayOf(3.0f), physSize = SizeF(4.8f, 3.6f))

        val src = FakeCameraSource(
            publicIds = listOf("10", "11", "20", "99"),
            specs = listOf(
                FakeCameraSpec("10", cMain, stream()),
                FakeCameraSpec("11", cFront, stream()),
                FakeCameraSpec("20", cUw, stream()),
                FakeCameraSpec("99", cTele, stream())
            )
        )
        val survey = Survey().apply { discover(src) }
        val visible = opticalRoutes(survey.routes)

        assertEquals(listOf("20/", "10/", "99/"), visible.map { it.key })
        assertEquals(listOf("Ultra Wide", "Wide", "Telephoto"), visible.map { it.lensTitle })
        assertTrue(visible.all { it.strategy == RoutingStrategy.DIRECT_PHYSICAL && it.openIndependently })
    }

    // -------------------------------------------------------------------------
    // 6. Non-RAW Auxiliary Cameras Reported Honestly
    // -------------------------------------------------------------------------

    @Test fun nonRawAuxiliaryCameraIsExposedHonestlyAsPreviewOnlyWithClearReason() {
        val cMain = makeChars(focals = floatArrayOf(6.0f), physSize = SizeF(8.64f, 6.48f), rawCap = true)
        val cTeleNoRaw = makeChars(focals = floatArrayOf(14.0f), physSize = SizeF(6.5f, 4.87f), rawCap = false)

        val src = FakeCameraSource(
            publicIds = listOf("0", "4"),
            specs = listOf(
                FakeCameraSpec("0", cMain, stream(rawSizes = listOf(Size(4000, 3000)))),
                FakeCameraSpec("4", cTeleNoRaw, stream(rawSizes = emptyList()))
            )
        )
        val survey = Survey().apply { discover(src) }
        val visible = opticalRoutes(survey.routes)

        assertEquals(2, visible.size)
        val tele = visible.first { it.key == "4/" }
        assertNull("Non-RAW aux camera must NOT claim RAW support", tele.effectiveRaw)
        assertEquals("raw_unsupported", tele.rawSupportReason)
        val plan = buildSessionPlan(tele)
        assertEquals(listOf(SessionStreamMode.DIRECT_PREVIEW_ONLY), plan.map { it.mode })
    }

    // -------------------------------------------------------------------------
    // 7. Unsupported ZSL & Complex Stream Combinations — Progressive Fallback Plan
    // -------------------------------------------------------------------------

    @Test fun buildSessionPlanCreatesProgressiveFallbacksForDirectPhysicalAndZoomStrategies() {
        val c0 = makeChars(focals = floatArrayOf(6.9f), physSize = SizeF(10.5f, 7.87f), logicalCap = true, zoomRange = Range(0.6f, 30f))
        val c3 = makeChars(focals = floatArrayOf(2.15f), physSize = SizeF(5.4f, 4.05f))
        val raw = Size(4000, 3000)
        val prev = Size(1440, 1080)

        // Strategy A: full pool (8) -> compact pool (3, non-ZSL) -> preview-only
        val directRoute = Route("3", null, c3, c3, raw, prev, strategy = RoutingStrategy.DIRECT_PHYSICAL)
        val planA = buildSessionPlan(directRoute, preferredMaxImages = 8, compactMaxImages = 3)
        assertEquals(
            listOf(
                SessionStreamMode.DIRECT_PREVIEW_RAW to 8,
                SessionStreamMode.DIRECT_PREVIEW_RAW to 3,
                SessionStreamMode.DIRECT_PREVIEW_ONLY to 0
            ),
            planA.map { it.mode to it.maxImages }
        )

        // Strategy B: physical-both (8) -> hybrid logical preview + physical RAW (8) -> hybrid compact (3) ->
        //             logical-zoom RAW fallback (3) -> physical preview-only -> logical-zoom preview-only
        val physRoute = Route(
            openId = "0", physical = "3", c = c3, parent = c0, raw = raw, preview = prev,
            strategy = RoutingStrategy.LOGICAL_PHYSICAL, targetPhysicalId = "3", zoomRatio = 0.6f, logicalRaw = raw
        )
        val planB = buildSessionPlan(physRoute, preferredMaxImages = 8, compactMaxImages = 3)
        assertEquals(
            listOf(
                SessionStreamMode.PHYSICAL_BOTH_PREVIEW_RAW to 8,
                SessionStreamMode.HYBRID_LOGICAL_PREVIEW_PHYSICAL_RAW to 8,
                SessionStreamMode.HYBRID_LOGICAL_PREVIEW_PHYSICAL_RAW to 3,
                SessionStreamMode.LOGICAL_ZOOM_PREVIEW_RAW to 3,
                SessionStreamMode.PHYSICAL_PREVIEW_ONLY to 0,
                SessionStreamMode.LOGICAL_ZOOM_PREVIEW_ONLY to 0
            ),
            planB.map { it.mode to it.maxImages }
        )

        // Strategy C: logical-zoom RAW (8) -> compact (3) -> logical-zoom preview-only
        val zoomRoute = Route(
            openId = "0", physical = null, c = c3, parent = c0, raw = raw, preview = prev,
            strategy = RoutingStrategy.LOGICAL_ZOOM, targetPhysicalId = "3", zoomRatio = 0.6f, logicalRaw = raw
        )
        val planC = buildSessionPlan(zoomRoute, preferredMaxImages = 8, compactMaxImages = 3)
        assertEquals(
            listOf(
                SessionStreamMode.LOGICAL_ZOOM_PREVIEW_RAW to 8,
                SessionStreamMode.LOGICAL_ZOOM_PREVIEW_RAW to 3,
                SessionStreamMode.LOGICAL_ZOOM_PREVIEW_ONLY to 0
            ),
            planC.map { it.mode to it.maxImages }
        )
    }

    // -------------------------------------------------------------------------
    // 8. Missing / Incomplete Sensor Metadata Handled Safely
    // -------------------------------------------------------------------------

    @Test fun missingOrIncompleteMetadataIsHandledSafelyWithoutCrashOrFalseRawClaims() {
        // Missing PIXEL_ARRAY_SIZE & ACTIVE_ARRAY_SIZE -> 35mm-equiv still computed from PHYSICAL_SIZE
        val cNoArrays = makeChars(
            focals = floatArrayOf(6.0f), physSize = SizeF(8.64f, 6.48f),
            pixelArray = null, activeArray = null
        )
        // Missing COLOR_TRANSFORM1 -> RAW disabled honestly
        val cNoColorTransform = makeChars(
            focals = floatArrayOf(2.2f), physSize = SizeF(5.28f, 3.96f),
            includeColorTransform = false
        )
        // Non-Bayer RGB CFA (4) -> RAW disabled honestly
        val cNonBayer = makeChars(
            focals = floatArrayOf(13.8f), physSize = SizeF(6.55f, 4.91f),
            cfa = C.SENSOR_INFO_COLOR_FILTER_ARRANGEMENT_RGB
        )
        // Missing SENSOR_ORIENTATION on standalone camera -> rejected cleanly with exact reason
        val cNoOri = makeChars(orientation = null, focals = floatArrayOf(20.0f), physSize = SizeF(5.0f, 3.75f))

        val src = FakeCameraSource(
            publicIds = listOf("0", "2", "3", "4"),
            specs = listOf(
                FakeCameraSpec("0", cNoArrays, stream()),
                FakeCameraSpec("2", cNoColorTransform, stream()),
                FakeCameraSpec("3", cNonBayer, stream()),
                FakeCameraSpec("4", cNoOri, stream())
            )
        )
        val survey = Survey().apply { discover(src) }
        val visible = opticalRoutes(survey.routes)

        assertEquals(3, visible.size)
        val main = visible.first { it.key == "0/" }
        assertNotNull("Equiv focal must fall back to PHYSICAL_SIZE when pixel/active arrays missing", main.equiv())
        assertEquals(24.0, main.equiv()!!, 0.5)
        assertNotNull(main.effectiveRaw)

        val uw = visible.first { it.key == "2/" }
        assertNull("Missing ColorTransform must disable RAW", uw.effectiveRaw)
        assertEquals("missing_color_transform", uw.rawSupportReason)

        val tele = visible.first { it.key == "3/" }
        assertNull("Non-Bayer CFA must disable RAW", tele.effectiveRaw)
        assertTrue(tele.rawSupportReason!!.startsWith("non_bayer_or_missing_cfa"))

        assertTrue(survey.rejectedLenses.any { it.cameraId == "4" && it.reason == "missing_sensor_orientation" })
    }

    // -------------------------------------------------------------------------
    // 9. Duplicate Camera Routes Deduplicated Only When Truly Equivalent
    // -------------------------------------------------------------------------

    @Test fun duplicateRoutesCollapseToHighestPriorityStrategyWithoutDroppingDistinctLenses() {
        val c0 = makeChars(focals = floatArrayOf(6.0f), physSize = SizeF(8.64f, 6.48f), logicalCap = true, zoomRange = Range(0.6f, 20f))
        val c3 = makeChars(focals = floatArrayOf(2.2f), physSize = SizeF(5.28f, 3.96f))
        val raw = Size(4000, 3000)
        val prev = Size(1440, 1080)

        val direct3 = Route("3", null, c3, c3, raw, prev, strategy = RoutingStrategy.DIRECT_PHYSICAL)
        val phys03 = Route("0", "3", c3, c0, raw, prev, strategy = RoutingStrategy.LOGICAL_PHYSICAL, targetPhysicalId = "3", zoomRatio = 0.6f, logicalRaw = raw)
        val zoom03 = Route("0", null, c3, c0, raw, prev, strategy = RoutingStrategy.LOGICAL_ZOOM, targetPhysicalId = "3", zoomRatio = 0.6f, logicalRaw = raw)
        val main0 = Route("0", null, c0, c0, raw, prev, strategy = RoutingStrategy.DIRECT_PHYSICAL)

        val chosen = opticalRoutes(listOf(zoom03, phys03, direct3, main0))
        assertEquals(listOf("3/", "0/"), chosen.map { it.key })
        assertEquals(RoutingStrategy.DIRECT_PHYSICAL, chosen[0].strategy)
    }

    // -------------------------------------------------------------------------
    // 10. Single-Camera Android Device
    // -------------------------------------------------------------------------

    @Test fun singleRearCameraDeviceExposesExactlyOneCleanRoute() {
        val cBack = makeChars(focals = floatArrayOf(4.7f), physSize = SizeF(6.4f, 4.8f), logicalCap = false)
        val cFront = makeChars(facing = C.LENS_FACING_FRONT, focals = floatArrayOf(3.0f), physSize = SizeF(4.8f, 3.6f))
        val src = FakeCameraSource(
            publicIds = listOf("0", "1"),
            specs = listOf(
                FakeCameraSpec("0", cBack, stream()),
                FakeCameraSpec("1", cFront, stream())
            )
        )
        val survey = Survey().apply { discover(src) }
        val visible = opticalRoutes(survey.routes)

        assertEquals(1, visible.size)
        assertEquals("0/", visible[0].key)
        assertEquals(RoutingStrategy.DIRECT_PHYSICAL, visible[0].strategy)
        assertNotNull(visible[0].effectiveRaw)
    }

    // -------------------------------------------------------------------------
    // 11. Sensor-Specific Calibration Safety & Cross-Lens Isolation
    // -------------------------------------------------------------------------

    @Test fun sensorCalibrationResolverAlwaysReturnsActiveAuxiliarySensorNeverMainSensorCalibration() {
        val cMain = makeChars(
            focals = floatArrayOf(6.9f), physSize = SizeF(10.5f, 7.87f),
            cfa = C.SENSOR_INFO_COLOR_FILTER_ARRANGEMENT_RGGB, blackLevel = 64, whiteLevel = 1023,
            logicalCap = true, zoomRange = Range(0.6f, 30f)
        )
        val cAuxUw = makeChars(
            focals = floatArrayOf(2.15f), physSize = SizeF(5.4f, 4.05f),
            cfa = C.SENSOR_INFO_COLOR_FILTER_ARRANGEMENT_BGGR, blackLevel = 256, whiteLevel = 4095
        )
        val charsById = mapOf("0" to cMain, "3" to cAuxUw)
        val raw = Size(4000, 3000)
        val prev = Size(1440, 1080)

        // Strategy B (LOGICAL_PHYSICAL 0/3): must return cAuxUw (BGGR, 256, 4095), never cMain (RGGB, 64, 1023)
        val routeB = Route("0", "3", cAuxUw, cMain, raw, prev, strategy = RoutingStrategy.LOGICAL_PHYSICAL, targetPhysicalId = "3", zoomRatio = 0.6f, logicalRaw = raw)
        val resB = SensorCalibrationResolver.resolveMetadata(
            route = routeB,
            streamMode = SessionStreamMode.HYBRID_LOGICAL_PREVIEW_PHYSICAL_RAW,
            activePhys = "3",
            deliveredFocal = 2.15f,
            physicalResultKeys = setOf("3"),
            characteristicsById = charsById
        )
        assertTrue(resB.verifiedOpticalMatch)
        assertEquals("3", resB.activePhysicalId)
        assertEquals("3", resB.usePhysicalResultKey)
        assertEquals(C.SENSOR_INFO_COLOR_FILTER_ARRANGEMENT_BGGR, resB.characteristics[C.SENSOR_INFO_COLOR_FILTER_ARRANGEMENT])
        assertEquals(4095, resB.characteristics[C.SENSOR_INFO_WHITE_LEVEL])

        // Strategy C (LOGICAL_ZOOM 0/z:3): when activePhys == "3", verified + returns cAuxUw
        val routeC = Route("0", null, cAuxUw, cMain, raw, prev, strategy = RoutingStrategy.LOGICAL_ZOOM, targetPhysicalId = "3", zoomRatio = 0.6f, logicalRaw = raw)
        val resCOk = SensorCalibrationResolver.resolveMetadata(
            route = routeC,
            streamMode = SessionStreamMode.LOGICAL_ZOOM_PREVIEW_RAW,
            activePhys = "3",
            deliveredFocal = 2.15f,
            physicalResultKeys = setOf("3"),
            characteristicsById = charsById
        )
        assertTrue(resCOk.verifiedOpticalMatch)
        assertSame(cAuxUw, resCOk.characteristics)

        // Strategy C (LOGICAL_ZOOM 0/z:3): when HAL keeps main sensor "0" active (digital crop), MUST fail verification!
        val resCMismatch = SensorCalibrationResolver.resolveMetadata(
            route = routeC,
            streamMode = SessionStreamMode.LOGICAL_ZOOM_PREVIEW_RAW,
            activePhys = "0",
            deliveredFocal = 6.9f,
            physicalResultKeys = emptySet(),
            characteristicsById = charsById
        )
        assertFalse(resCMismatch.verifiedOpticalMatch)
        assertTrue(resCMismatch.mismatchReason!!.contains("logical_zoom_active_physical_mismatch"))

        // Cross-lens ZSL frame MUST be rejected by ZslExposurePolicy even when ISO & shutter match!
        assertFalse(
            "Cross-lens ZSL frame (activePhysicalId=0 vs expected=3) must be rejected",
            ZslExposurePolicy.isFrameCompatible(
                frameIso = 400, frameNs = 10_000_000L,
                criteria = ZslFrameCriteria(
                    expectedIso = 400, expectedNs = 10_000_000L,
                    isManualMode = false, expectedActivePhysicalId = "3"
                ),
                frameActivePhysicalId = "0"
            )
        )
        assertTrue(
            ZslExposurePolicy.isFrameCompatible(
                frameIso = 400, frameNs = 10_000_000L,
                criteria = ZslFrameCriteria(
                    expectedIso = 400, expectedNs = 10_000_000L,
                    isManualMode = false, expectedActivePhysicalId = "3"
                ),
                frameActivePhysicalId = "3"
            )
        )
    }

    // -------------------------------------------------------------------------
    // 12. Auto/Manual Lens Switching & Standalone Zero-Photo Compatibility Report
    // -------------------------------------------------------------------------

    @Test fun standaloneCompatibilityReportWorksWithZeroPhotosContainsAllFieldsAndExcludesPii() {
        val c0 = makeChars(focals = floatArrayOf(6.9f), physSize = SizeF(10.5f, 7.87f), logicalCap = true, zoomRange = Range(0.6f, 30f))
        val c3 = makeChars(focals = floatArrayOf(2.15f), physSize = SizeF(5.4f, 4.05f), rawCap = false)
        val c4 = makeChars(focals = floatArrayOf(14.5f), physSize = SizeF(6.7f, 5.02f))

        val src = FakeCameraSource(
            publicIds = listOf("0"),
            specs = listOf(
                FakeCameraSpec("0", c0, stream(rawSizes = listOf(Size(4000, 3000))), physicalIds = setOf("3", "4")),
                FakeCameraSpec("3", c3, stream(rawSizes = emptyList(), previewSizes = emptyList())),
                FakeCameraSpec("4", c4, stream(rawSizes = listOf(Size(4000, 3000)), previewSizes = emptyList()))
            )
        )
        val survey = Survey().apply {
            discover(src)
            recordSessionAttempt(
                SessionConfigAttempt(
                    timestampUtc = "2026-12-28T06:00:00Z",
                    routeKey = "0/4",
                    strategy = RoutingStrategy.LOGICAL_PHYSICAL.wireName,
                    streamMode = SessionStreamMode.PHYSICAL_BOTH_PREVIEW_RAW.wireName,
                    rawSize = "4000x3000",
                    previewSize = "1440x1080",
                    maxImages = 8,
                    zslRequested = true,
                    succeeded = false,
                    error = "onConfigureFailed"
                )
            )
            recordSessionAttempt(
                SessionConfigAttempt(
                    timestampUtc = "2026-12-28T06:00:01Z",
                    routeKey = "0/4",
                    strategy = RoutingStrategy.LOGICAL_PHYSICAL.wireName,
                    streamMode = SessionStreamMode.HYBRID_LOGICAL_PREVIEW_PHYSICAL_RAW.wireName,
                    rawSize = "4000x3000",
                    previewSize = "1440x1080",
                    maxImages = 8,
                    zslRequested = false,
                    succeeded = true
                )
            )
            recordObservedActivePhysical("0/4", "4")
            recordRouteRuntimeStatus("0/4", SessionStreamMode.HYBRID_LOGICAL_PREVIEW_PHYSICAL_RAW, true)
        }
        val visible = opticalRoutes(survey.routes)
        // Verify switching across every visible route keeps all 3 lenses visible in both Auto & Manual modes
        for (cur in visible) {
            val resolved = resolveVisibleRoutes(cur, survey.routes, mapOf("0" to "4"))
            assertEquals("Switching to ${cur.key} must not hide any optical lens", 3, resolved.size)
        }

        val zslPolicy = ZslRoutePausePolicy()
        zslPolicy.recordTransientPause("0/4", nowMs = 10_000L, exposureNs = 30_000_000L)

        val reportObj = survey.buildCompatibilityReportJson(
            displayedRoutes = visible,
            activeRouteKey = "0/4",
            zslStatusByRoute = zslPolicy.statusSnapshot(12_000L),
            camera2Errors = listOf("0/4: onConfigureFailed on physical_both_preview_raw")
        )
        val text = reportObj.toString(2)

        assertEquals("PureRAW-Camera-Compatibility-Report", reportObj.getString("reportType"))
        val device = reportObj.getJSONObject("device")
        assertEquals(BuildConfig.VERSION_NAME, device.getString("appVersion"))
        assertEquals(BuildConfig.VERSION_CODE, device.getInt("appVersionCode"))
        assertTrue(device.has("manufacturer"))
        assertTrue(device.has("model"))
        assertTrue(device.has("androidRelease"))
        assertTrue(device.has("androidSdkInt"))
        assertEquals(1, reportObj.getJSONArray("publicCameraIds").length())
        assertEquals(1, reportObj.getJSONArray("logicalPhysicalHierarchy").length())
        assertTrue(reportObj.getJSONArray("availableRawConfigurations").length() >= 2)
        assertTrue(reportObj.getJSONArray("discoveredRoutes").length() >= 3)
        assertEquals(3, reportObj.getJSONArray("displayedLensOptions").length())
        assertTrue(reportObj.getJSONArray("rejectedLenses").length() >= 1)
        assertEquals(2, reportObj.getJSONArray("sessionConfigurationAttempts").length())
        assertEquals("4", reportObj.getJSONObject("activePhysicalCameraByRoute").getString("0/4"))
        assertEquals("transiently_paused", reportObj.getJSONObject("zslCompatibilityByRoute").getString("0/4"))
        assertEquals(1, reportObj.getJSONArray("camera2Errors").length())

        // Privacy assertions: zero GPS, serial, IMEI, or image payload fields
        assertFalse(text.contains("GPSLatitude"))
        assertFalse(text.contains("IMEI"))
        assertFalse(text.contains("serialNumber"))
        assertFalse(text.contains("jpegBytes"))

        // Standalone JSON file export & zero-photo diagnostic ZIP inclusion
        val ctx = RuntimeEnvironment.getApplication()
        val storage = Storage(ctx, Tables(ctx))
        val jsonFile = storage.exportCompatibilityReportJson(text, "Xiaomi 15")
        assertTrue(jsonFile.isFile)
        assertTrue(jsonFile.name.startsWith("PureRAW-camera-compatibility-Xiaomi_15"))
        assertTrue(jsonFile.name.endsWith(".json"))
        val parsed = JSONObject(jsonFile.readText())
        assertEquals("PureRAW-Camera-Compatibility-Report", parsed.getString("reportType"))

        val zip = exportDiagnosticZip(
            folders = emptyList(),
            diagnostics = survey.report.toString(2),
            outDir = temp.newFolder("compat-zip-out"),
            tempDir = temp.newFolder("compat-zip-tmp"),
            compatibilityReportJson = text,
            verifyDng = {}
        )
        ZipFile(zip).use { z ->
            val names = z.entries().asSequence().map { it.name }.toSet()
            assertTrue("camera_compatibility.json" in names)
            assertTrue("session.json" in names)
            val embedded = JSONObject(z.getInputStream(z.getEntry("camera_compatibility.json")).bufferedReader().readText())
            assertEquals(3, embedded.getJSONArray("displayedLensOptions").length())
        }
    }
}
