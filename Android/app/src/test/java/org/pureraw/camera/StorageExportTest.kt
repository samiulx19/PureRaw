package org.pureraw.camera

import androidx.exifinterface.media.ExifInterface
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import java.io.ByteArrayOutputStream
import java.io.File
import java.util.zip.ZipFile

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35])
class StorageExportTest {
    @get:Rule val temp = TemporaryFolder()

    private val minimalJpeg = byteArrayOf(-1, -40, -1, -38, 0, 2, 12, -1, 0, -1, -39)

    @Test fun exportDiagnosticZipIncludesAllEightCapturesAndManifest() {
        val capturesRoot = temp.newFolder("captures")
        val outDir = temp.newFolder("exports")
        val cacheDir = temp.newFolder("cache")
        val folders = (1..8).map { i ->
            File(capturesRoot, "170000000000$i-shot-$i").apply {
                mkdirs()
                File(this, "original.dng").writeBytes(byteArrayOf(0x49, 0x49, 0x2a, 0x00, i.toByte()))
                File(this, "PureRAW.jpg").writeBytes(minimalJpeg)
                File(this, "capture.json").writeText("""{"shot":$i}""")
                File(this, "render.json").writeText("""{"totalMs":2000}""")
                File(this, "capabilities.json").writeText("""{"events":[]}""")
            }
        }
        val verifiedDngs = mutableListOf<String>()
        val zipFile = exportDiagnosticZip(
            folders = folders,
            diagnostics = """{"events":["test"]}""",
            outDir = outDir,
            tempDir = cacheDir,
            verifyDng = { verifiedDngs.add(it) }
        )

        assertTrue(zipFile.isFile)
        assertEquals(8, verifiedDngs.size)
        ZipFile(zipFile).use { z ->
            val names = z.entries().asSequence().map { it.name }.toSet()
            assertTrue("session.json" in names)
            assertTrue("export-manifest.json" in names)
            for (i in 1..8) {
                assertTrue("shot-$i/capture.dng" in names)
                assertTrue("shot-$i/PureRAW.jpg" in names)
                assertTrue("shot-$i/capture.json" in names)
                assertTrue("shot-$i/render.json" in names)
                assertTrue("shot-$i/capabilities.json" in names)
            }
            val manifest = JSONObject(z.getInputStream(z.getEntry("export-manifest.json")).bufferedReader().readText())
            assertEquals(8, manifest.getInt("requestedCount"))
            assertEquals(8, manifest.getInt("exportedCount"))
            val captures = manifest.getJSONArray("captures")
            assertEquals(8, captures.length())
            for (i in 0 until 8) {
                assertTrue(captures.getJSONObject(i).getBoolean("dngIncluded"))
            }
        }
    }

    @Test fun exportDiagnosticZipRejectsMissingFolderWithoutSilentDrop() {
        val outDir = temp.newFolder("exports-fail")
        val cacheDir = temp.newFolder("cache-fail")
        val missing = File(temp.root, "does-not-exist")
        assertThrows(IllegalArgumentException::class.java) {
            exportDiagnosticZip(
                folders = listOf(missing),
                diagnostics = "{}",
                outDir = outDir,
                tempDir = cacheDir,
                verifyDng = {}
            )
        }
        assertTrue(outDir.listFiles().orEmpty().isEmpty())
    }

    @Test fun captureTimingsRoundTripAndZipExcludesProvisionalFiles() {
        val timings = CaptureTimings(
            shutterPressMs = 1000L,
            shutterResponseMs = 9L,
            burstAcquisitionMs = 132L,
            cameraReadyMs = 141L,
            captureToDngMs = 285L,
            provisionalReadyMs = 370L,
            enqueuedAtMs = 380L,
            zslFramesUsed = 4,
            postShutterFrames = 4,
            thermalState = "Nominal"
        )
        val json = timings.toJson(queueWaitMs = 45L, nativeMs = 5800L, totalPubMs = 6225L)
        assertEquals(9L, json.getLong("shutterResponseMs"))
        assertEquals(132L, json.getLong("burstAcquisitionMs"))
        assertEquals(141L, json.getLong("cameraReadyMs"))
        assertEquals(370L, json.getLong("provisionalReadyMs"))
        assertEquals(45L, json.getLong("queueWaitMs"))
        assertEquals(5800L, json.getLong("nativeProcessMs"))
        assertEquals(6225L, json.getLong("totalPublicationMs"))
        assertEquals(4, json.getInt("zslFramesUsed"))
        assertEquals(4, json.getInt("postShutterFrames"))

        val recovered = CaptureTimings.fromJson(json, fallbackNow = 9999L)
        assertEquals(9L, recovered.shutterResponseMs)
        assertEquals(141L, recovered.cameraReadyMs)
        assertEquals(370L, recovered.provisionalReadyMs)
        assertEquals(4, recovered.zslFramesUsed)

        val folder = temp.newFolder("captures-prov", "1700000000999-test")
        File(folder, "original.dng").writeBytes(byteArrayOf(0x49, 0x49, 0x2a, 0x00, 1))
        File(folder, "PureRAW.jpg").writeBytes(minimalJpeg)
        File(folder, "provisional.jpg").writeBytes(minimalJpeg)
        val pendingDir = File(folder, ProcessingQueue.PENDING_DIR).apply { mkdirs() }
        File(pendingDir, "alt_0.raw").writeBytes(ByteArray(32))
        val outDir = temp.newFolder("exports-prov")
        val cacheDir = temp.newFolder("cache-prov")
        val zipFile = exportDiagnosticZip(
            folders = listOf(folder),
            diagnostics = "{}",
            outDir = outDir,
            tempDir = cacheDir,
            verifyDng = {}
        )
        ZipFile(zipFile).use { z ->
            val names = z.entries().asSequence().map { it.name }.toSet()
            assertTrue("PureRAW.jpg" in names)
            assertFalse("provisional.jpg" in names)
            assertFalse(names.any { it.contains(ProcessingQueue.PENDING_DIR) })
        }
    }

    @Test fun exportDiagnosticZipIncludesFusedDngAndDiagnosticBurstFrames() {
        assertFalse(CaptureFormat.RAW.writesFusedDng)
        assertTrue(CaptureFormat.RAW.isUntouchedRawOnly)
        assertTrue(CaptureFormat.FUSED_DNG.writesFusedDng)
        assertFalse(CaptureFormat.FUSED_DNG.rendersJpeg)
        assertFalse(CaptureFormat.FUSED_DNG.keepsRaw)
        assertTrue(CaptureFormat.FUSED_DNG_AND_JPEG.writesFusedDng)
        assertTrue(CaptureFormat.FUSED_DNG_AND_JPEG.rendersJpeg)
        assertFalse(CaptureFormat.FUSED_DNG_AND_JPEG.keepsRaw)
        assertTrue(CaptureFormat.ALL.writesFusedDng && CaptureFormat.ALL.keepsRaw && CaptureFormat.ALL.rendersJpeg)

        val folder = temp.newFolder("captures-fused", "1700000001234-fused")
        File(folder, "original.dng").writeBytes(byteArrayOf(0x49, 0x49, 0x2a, 0x00, 1))
        File(folder, "fused.dng").writeBytes(byteArrayOf(0x49, 0x49, 0x2a, 0x00, 2))
        File(folder, "PureRAW.jpg").writeBytes(minimalJpeg)
        val bfDir = File(folder, "burst_frames").apply { mkdirs() }
        File(bfDir, "alt_0.raw").writeBytes(ByteArray(64))
        File(bfDir, "manifest.json").writeText("""{"frames":2}""")

        val verified = mutableListOf<String>()
        val zipFile = exportDiagnosticZip(
            folders = listOf(folder),
            diagnostics = "{}",
            outDir = temp.newFolder("exports-fused"),
            tempDir = temp.newFolder("cache-fused"),
            verifyDng = { verified.add(it) }
        )
        assertEquals(2, verified.size) // Both original.dng and fused.dng verified!
        ZipFile(zipFile).use { z ->
            val names = z.entries().asSequence().map { it.name }.toSet()
            assertTrue("capture.dng" in names)
            assertTrue("fused.dng" in names)
            assertTrue("burst_frames/alt_0.raw" in names)
            assertTrue("burst_frames/manifest.json" in names)
            val manifest = JSONObject(z.getInputStream(z.getEntry("export-manifest.json")).bufferedReader().readText())
            val cap0 = manifest.getJSONArray("captures").getJSONObject(0)
            assertTrue(cap0.getBoolean("dngIncluded"))
            assertTrue(cap0.getBoolean("fusedDngIncluded"))
            assertEquals(2, cap0.getJSONArray("burstFramesExported").length())
        }
    }

    private fun loadResourceBytes(path: String): ByteArray =
        requireNotNull(javaClass.getResourceAsStream(path)) { "Missing test resource $path" }.use { it.readBytes() }

    private fun extractFromDqtToEoi(jpeg: ByteArray): ByteArray {
        var i = 2
        while (i + 3 < jpeg.size) {
            if (jpeg[i] == 0xff.toByte() && jpeg[i + 1] == 0xdb.toByte()) {
                return jpeg.copyOfRange(i, jpeg.size)
            }
            if (jpeg[i] != 0xff.toByte()) break
            while (i < jpeg.size && jpeg[i] == 0xff.toByte()) i++
            if (i + 2 >= jpeg.size) break
            i++ // marker
            val len = ((jpeg[i].toInt() and 0xff) shl 8) or (jpeg[i + 1].toInt() and 0xff)
            i += len
        }
        throw AssertionError("DQT marker (0xFFDB) not found")
    }

    private fun buildForbiddenGpsJpeg(): ByteArray {
        val out = ByteArrayOutputStream()
        out.write(byteArrayOf(0x45, 0x78, 0x69, 0x66, 0x00, 0x00))
        out.write(byteArrayOf(0x49, 0x49, 0x2a, 0x00, 0x08, 0x00, 0x00, 0x00))
        out.write(byteArrayOf(0x01, 0x00))
        // Forbidden GPSInfoIFDPointer tag 0x8825
        out.write(byteArrayOf(0x25, 0x88.toByte(), 3, 0, 1, 0, 0, 0, 1, 0, 0, 0))
        out.write(byteArrayOf(0, 0, 0, 0))
        val payload = out.toByteArray()
        val len = payload.size + 2
        val jpeg = ByteArrayOutputStream()
        jpeg.write(byteArrayOf(-1, -40, -1, -31, ((len shr 8) and 0xff).toByte(), (len and 0xff).toByte()))
        jpeg.write(payload)
        jpeg.write(byteArrayOf(-1, -38, 0, 2, 12, -1, 0, -1, -39))
        return jpeg.toByteArray()
    }

    @Test fun exifInsertionOnFastJpegDriIsLosslessSanitizedAndVerified() {
        val origBytes = loadResourceBytes("/fast_jpeg_dri.jpg")
        val jpg = temp.newFile("dri_exif.jpg").apply { writeBytes(origBytes) }
        val payloadBefore = extractFromDqtToEoi(origBytes)

        writeNonLocationExif(
            jpeg = jpg,
            profileLabel = "G7 Natural (Exp.)",
            captureTimeMs = 1_766_730_000_000L,
            iso = 1600,
            exposureNs = 10_000_000L,
            aperture = 1.6f,
            focalLengthMm = 5.59f,
            focalLength35mm = 23
        )

        val afterBytes = jpg.readBytes()
        // 1. Must pass strict verifyJpeg (APP1 EXIF + APP0 JFIF + DRI 0xFFDD + 31 cyclic RST0..RST7 + EOI)
        jpg.inputStream().buffered().use { verifyJpeg(it) }
        // 2. Prove ZERO JPEG recompression: DQT..SOF0..DHT..DRI..SOS..entropy..RST..EOI is byte-exact!
        assertArrayEquals(
            "EXIF insertion must not recompress or alter coding tables, DRI, or entropy bytes",
            payloadBefore,
            extractFromDqtToEoi(afterBytes)
        )
        // 3. Verify sanitized EXIF tags present and private tags strictly absent
        val exif = ExifInterface(jpg.path)
        assertEquals(ExifInterface.ORIENTATION_NORMAL.toString(), exif.getAttribute(ExifInterface.TAG_ORIENTATION))
        assertEquals(ExifInterface.COLOR_SPACE_S_RGB.toString(), exif.getAttribute(ExifInterface.TAG_COLOR_SPACE))
        assertEquals("1600", exif.getAttribute(ExifInterface.TAG_PHOTOGRAPHIC_SENSITIVITY))
        assertEquals(1.6, exif.getAttributeDouble(ExifInterface.TAG_F_NUMBER, 0.0), 1e-4)
        assertEquals("23", exif.getAttribute(ExifInterface.TAG_FOCAL_LENGTH_IN_35MM_FILM))
        assertNull(exif.getAttribute(ExifInterface.TAG_GPS_LATITUDE))
        assertNull(exif.getAttribute(ExifInterface.TAG_GPS_LONGITUDE))
        assertNull(exif.getAttribute(ExifInterface.TAG_MAKER_NOTE))
        assertNull(exif.getAttribute(ExifInterface.TAG_USER_COMMENT))
        assertNull(exif.getAttribute(ExifInterface.TAG_BODY_SERIAL_NUMBER))
    }

    @Test fun individualAndBatchJpegExportSupportDriExifLegacyAndIsolateFailures() {
        val driBase = loadResourceBytes("/fast_jpeg_dri.jpg")
        val legacyBase = loadResourceBytes("/synthetic.jpg")
        val capturesRoot = temp.newFolder("captures-batch")
        val outDir = temp.newFolder("exports-batch")

        // Create 7 captures matching Find X8 Pro batch export scenario (5 DRI+EXIF + 2 legacy non-DRI+EXIF)
        val folders = (1..7).map { i ->
            File(capturesRoot, "176673000000$i-shot-$i").apply {
                mkdirs()
                val jpg = File(this, "PureRAW.jpg")
                jpg.writeBytes(if (i <= 5) driBase else legacyBase)
                writeNonLocationExif(
                    jpeg = jpg,
                    profileLabel = "G7 Natural (Exp.)",
                    captureTimeMs = 1_766_730_000_000L + i * 1000L,
                    iso = 400 * i,
                    exposureNs = 8_000_000L,
                    aperture = 1.6f,
                    focalLengthMm = 5.59f,
                    focalLength35mm = 23
                )
                File(this, "original.dng").writeBytes(byteArrayOf(0x49, 0x49, 0x2a, 0x00, i.toByte()))
            }
        }

        // 1. Individual JPEG export (DRI + EXIF) — zero recompression
        val singleRes = prepareExportBatchFiles(
            folders = listOf(folders[0]),
            outDir = File(outDir, "single"),
            raw = false,
            verifyDng = {}
        )
        assertEquals(1, singleRes.exported.size)
        assertTrue(singleRes.failures.isEmpty())
        assertArrayEquals(File(folders[0], "PureRAW.jpg").readBytes(), singleRes.exported[0].readBytes())

        // 2. Batch JPEG export of all 7 photos (5 DRI+EXIF + 2 legacy non-DRI+EXIF) — all succeed byte-exact
        val batchRes = prepareExportBatchFiles(
            folders = folders,
            outDir = File(outDir, "batch7"),
            raw = false,
            verifyDng = {}
        )
        assertEquals(7, batchRes.exported.size)
        assertTrue(batchRes.failures.isEmpty())
        for (i in 0 until 7) {
            assertArrayEquals(File(folders[i], "PureRAW.jpg").readBytes(), batchRes.exported[i].readBytes())
        }

        // 3. Corrupt / forbidden-GPS JPEG on shot #4 must NOT abort the other 6 valid photos and MUST identify shot #4
        val badFolder = folders[3]
        val badJpeg = File(badFolder, "PureRAW.jpg")
        val badBytes = buildForbiddenGpsJpeg()
        badJpeg.writeBytes(badBytes)
        val partialDir = File(outDir, "partial7")
        val partialRes = prepareExportBatchFiles(
            folders = folders,
            outDir = partialDir,
            raw = false,
            verifyDng = {}
        )
        assertEquals(6, partialRes.exported.size)
        assertEquals(1, partialRes.failures.size)
        assertEquals(badFolder.name, partialRes.failures[0].folderId)
        assertEquals("PureRAW.jpg", partialRes.failures[0].fileName)
        assertEquals(4, partialRes.failures[0].index)
        assertTrue(partialRes.failures[0].reason.contains("Forbidden private EXIF tag"))
        // Temp copy of bad JPEG was deleted; original file on disk was preserved untouched!
        assertEquals(6, partialDir.listFiles().orEmpty().size)
        assertArrayEquals(badBytes, badJpeg.readBytes())
    }

    @Test fun singleAndMultiCaptureDiagnosticZipSupportDriExifAndIsolateSingleBadPhoto() {
        val driBase = loadResourceBytes("/fast_jpeg_dri.jpg")
        val legacyBase = loadResourceBytes("/synthetic.jpg")
        val capturesRoot = temp.newFolder("captures-zip-dri")
        val outDir = temp.newFolder("exports-zip-dri")
        val cacheDir = temp.newFolder("cache-zip-dri")

        val folders = (1..7).map { i ->
            File(capturesRoot, "176673100000$i-shot-$i").apply {
                mkdirs()
                val jpg = File(this, "PureRAW.jpg")
                jpg.writeBytes(if (i <= 5) driBase else legacyBase)
                writeNonLocationExif(
                    jpeg = jpg,
                    profileLabel = "G7 Natural (Exp.)",
                    captureTimeMs = 1_766_731_000_000L + i * 1000L,
                    iso = 800,
                    exposureNs = 10_000_000L,
                    aperture = 1.6f,
                    focalLengthMm = 5.59f,
                    focalLength35mm = 23
                )
                File(this, "original.dng").writeBytes(byteArrayOf(0x49, 0x49, 0x2a, 0x00, i.toByte()))
                File(this, "fused.dng").writeBytes(byteArrayOf(0x49, 0x49, 0x2a, 0x00, (10 + i).toByte()))
                File(this, "capture.json").writeText("""{"shot":$i}""")
                File(this, "render.json").writeText("""{"engine":"PureRAW-G7-VK"}""")
            }
        }

        // 1. Single-capture diagnostic ZIP with real DRI+EXIF JPEG
        val singleFailures = mutableListOf<ExportItemFailure>()
        val singleZip = exportDiagnosticZip(
            folders = listOf(folders[0]),
            diagnostics = """{"single":true}""",
            outDir = outDir,
            tempDir = cacheDir,
            verifyDng = {},
            failuresOut = singleFailures
        )
        assertTrue(singleFailures.isEmpty())
        ZipFile(singleZip).use { z ->
            val zipJpgBytes = z.getInputStream(z.getEntry("PureRAW.jpg")).use { it.readBytes() }
            assertArrayEquals(File(folders[0], "PureRAW.jpg").readBytes(), zipJpgBytes)
            assertNotNull(z.getEntry("capture.dng"))
            assertNotNull(z.getEntry("fused.dng"))
        }

        // 2. Multi-capture diagnostic ZIP (7 healthy photos: 5 DRI+EXIF + 2 legacy EXIF)
        val multiFailures = mutableListOf<ExportItemFailure>()
        val multiZip = exportDiagnosticZip(
            folders = folders,
            diagnostics = """{"batch":7}""",
            outDir = outDir,
            tempDir = cacheDir,
            verifyDng = {},
            failuresOut = multiFailures
        )
        assertTrue(multiFailures.isEmpty())
        ZipFile(multiZip).use { z ->
            val manifest = JSONObject(z.getInputStream(z.getEntry("export-manifest.json")).bufferedReader().readText())
            assertEquals(7, manifest.getInt("requestedCount"))
            assertEquals(7, manifest.getInt("exportedCount"))
            assertEquals(0, manifest.getInt("verificationErrorCount"))
            for (i in 1..7) {
                assertNotNull("Missing shot-$i/PureRAW.jpg", z.getEntry("shot-$i/PureRAW.jpg"))
                assertNotNull("Missing shot-$i/capture.dng", z.getEntry("shot-$i/capture.dng"))
                assertNotNull("Missing shot-$i/fused.dng", z.getEntry("shot-$i/fused.dng"))
            }
        }

        // 3. Multi-capture ZIP where shot-4 has forbidden GPS EXIF: isolates & identifies shot-4,
        //    excludes unsafe JPEG from ZIP, exports remaining 6 JPEGs + all 7 diagnostic JSON/DNGs!
        File(folders[3], "PureRAW.jpg").writeBytes(buildForbiddenGpsJpeg())
        val partialFailures = mutableListOf<ExportItemFailure>()
        val partialZip = exportDiagnosticZip(
            folders = folders,
            diagnostics = """{"batch":"partial"}""",
            outDir = outDir,
            tempDir = cacheDir,
            verifyDng = {},
            failuresOut = partialFailures
        )
        assertEquals(1, partialFailures.size)
        assertEquals(folders[3].name, partialFailures[0].folderId)
        assertEquals("PureRAW.jpg", partialFailures[0].fileName)
        assertEquals(4, partialFailures[0].index)
        ZipFile(partialZip).use { z ->
            assertNull("Unverified JPEG must NOT be written into ZIP", z.getEntry("shot-4/PureRAW.jpg"))
            assertNotNull("Diagnostics JSON for failing capture must still be included", z.getEntry("shot-4/capture.json"))
            assertNotNull("Valid DNG for failing capture must still be included", z.getEntry("shot-4/capture.dng"))
            for (i in listOf(1, 2, 3, 5, 6, 7)) {
                assertNotNull("Valid shot-$i/PureRAW.jpg must be preserved", z.getEntry("shot-$i/PureRAW.jpg"))
            }
            val manifest = JSONObject(z.getInputStream(z.getEntry("export-manifest.json")).bufferedReader().readText())
            assertEquals(1, manifest.getInt("verificationErrorCount"))
            val err0 = manifest.getJSONArray("verificationErrors").getJSONObject(0)
            assertEquals(4, err0.getInt("index"))
            assertEquals(folders[3].name, err0.getString("folderId"))
            assertEquals("PureRAW.jpg", err0.getString("file"))
            assertTrue(err0.getString("error").contains("Forbidden private EXIF tag"))
        }
    }
}
