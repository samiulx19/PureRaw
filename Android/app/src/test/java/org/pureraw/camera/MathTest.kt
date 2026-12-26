package org.pureraw.camera

import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File

class MathTest {
    @get:Rule val temp = TemporaryFolder(File("build/tmp/flat-export").apply { mkdirs() })

    @Test fun flatExportUsesACopy() {
        val original = requireNotNull(javaClass.getResourceAsStream("/bayer.bin")).use { it.readBytes() }
        val file = temp.newFile("original.dng").apply { writeBytes(original) }
        val copy = file.copyTo(File(temp.root, "flat.dng"))
        flattenCopy(copy)
        val flat = copy.readBytes()
        assertTrue(flat.size - original.size in 8..9)
        assertTrue(original.indices.count { original[it] != flat[it] } in 1..4)
        assertTrue(file.readBytes().contentEquals(original))
    }

    @Test fun profilesAndLegacySettings() {
        assertEquals(18, looks.size)
        val settings = looks.mapIndexed { i, look ->
            Options(0, i, 0f, 0, 0, look.defaults()).args(200)
        }
        assertTrue(settings.all { it.size == 19 })
        val srArgs = Options(0, 0, 0f, 0, 0, looks[0].defaults(), superResScale = 2.0f).args(200)
        assertEquals(2.0f, srArgs[18], 1e-6f)
        val srSmall = Options(0, 0, 0f, 0, 0, looks[0].defaults(), superResScale = 2.0f).args(200, small = true)
        assertEquals(1.0f, srSmall[18], 1e-6f)
        // PureRAW G6 baselines remain unchanged (64 = Natural, 192 = Classic)
        assertEquals("G6 Natural", looks[0].displayName)
        assertEquals(64f, settings[0][16], 0f)
        assertEquals("G6 Classic", looks[1].displayName)
        assertEquals(192f, settings[1][16], 0f)
        // PureRAW G7 Adaptive (Exp.) carries dedicated G7 engine flag (256 = G7 Natural)
        assertEquals("G7 Natural (Exp.)", looks[2].displayName)
        assertEquals(256f, settings[2][16], 0f)
        // Optional per-lens ColorMatrix diagnostic flag adds bit 32 cleanly
        val cmArgs = Options(0, 0, 0f, 0, 0, looks[0].defaults(), useColorMatrix = true).args(200)
        assertEquals(96f, cmArgs[16], 0f)
        val cmG7Args = Options(0, 2, 0f, 0, 0, looks[2].defaults(), useColorMatrix = true).args(200)
        assertEquals(288f, cmG7Args[16], 0f)
        // Frozen G5A/G4 Authentic must not accidentally inherit Legacy Authentic grain (p[13])
        val g5aAuthIdx = looks.indexOfFirst { it.displayName == "G5A Authentic" }
        val g4AuthIdx = looks.indexOfFirst { it.displayName == "G4 Authentic" }
        val g5StreetIdx = looks.indexOfFirst { it.displayName == "G5 Street" }
        val legAuthIdx = looks.indexOfFirst { it.displayName == "Authentic" }
        val legMonoIdx = looks.indexOfFirst { it.displayName == "Monochrome" }
        assertEquals(0f, settings[g5aAuthIdx][13], 0f)
        assertEquals(0f, settings[g4AuthIdx][13], 0f)
        // G5 Street carries Street trim + authentic window + filmic polish flags and 0.25/0.030 microcontrast
        assertEquals(0.25f, settings[g5StreetIdx][4], 1e-6f)
        assertEquals(0.030f, settings[g5StreetIdx][15], 1e-6f)
        assertEquals(11f, settings[g5StreetIdx][16], 0f)
        // Legacy Authentic retains its recipe grain; Legacy Monochrome has saturation = -1
        assertEquals(0.12f, settings[legAuthIdx][13], 0f)
        assertEquals(-1f, settings[legMonoIdx][7], 0f)
        assertEquals(0f, settings.last()[5], 0f)
    }

    @Test fun opticsAndShutter() {
        assertEquals(26.0, equivalent(6.5, 9.0, 6.0)!!, .001)
        assertNull(equivalent(0.0, 9.0, 6.0))
        assertEquals("1/125", shutterText(8000000))
    }

    @Test fun guardAndRecover() {
        assertEquals(0.0, meter(2, 0.0, .17, .25), .001)
        assertTrue(meter(2, 0.0, .52, .15) < 0)
        assertTrue(meter(1, 0.0, .08, .02) > 0)
        assertEquals(0.0, meter(2, -.1, .33, 0.0), .001)
        assertEquals(0.0, meter(0, -.5, .33, .5), .001)
    }

    @Test fun previewWarnings() {
        val rgb = IntArray(100) { if (it % 10 > 4) -1 else 0xff000000.toInt() }
        val mask = IntArray(100)
        val a = analyze(rgb, 10, 10, 95, true, 0, 5, mask)
        assertEquals(.5, a.highlights, .00001)
        assertTrue(mask.all { it != 0 })
        assertTrue(a.bins.all { it.sum() == 100 })
        mask.fill(0)
        analyze(rgb, 10, 10, 0, false, 123, 5, mask)
        assertEquals(16, mask.count { it == 123 })
    }
}
