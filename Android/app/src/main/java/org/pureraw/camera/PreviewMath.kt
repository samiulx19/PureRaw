package org.pureraw.camera

import kotlin.math.max

// Deterministic reference analysis math preserved for host unit test coverage.
internal data class Analysis(val bins: Array<IntArray>, val median: Double, val highlights: Double)

internal fun analyze(
    rgb: IntArray,
    w: Int,
    h: Int,
    zebra: Int,
    shadow: Boolean,
    peak: Int,
    sensitivity: Int,
    overlay: IntArray
): Analysis {
    val bins = Array(4) { IntArray(64) }
    val luma = IntArray(rgb.size)
    var highlight = 0
    for (i in rgb.indices) {
        val v = rgb[i]
        val r = v shr 16 and 255
        val g = v shr 8 and 255
        val b = v and 255
        val y = (54 * r + 183 * g + 19 * b) shr 8
        bins[0][y / 4]++
        bins[1][r / 4]++
        bins[2][g / 4]++
        bins[3][b / 4]++
        luma[i] = y
        if (y >= 249) highlight++
        val stripe = (i % w + i / w) % 10 < 5
        if (zebra > 0 && y * 100 >= 255 * zebra) overlay[i] = if (stripe) 0xc0ffffff.toInt() else 0xb0000000.toInt()
        if (shadow && y <= 7) overlay[i] = 0xaa306aff.toInt()
    }
    if (peak != 0) {
        for (y in 1 until h - 1) for (x in 1 until w - 1) {
            val i = y * w + x
            if (overlay[i] != 0) continue
            val dx = luma[i + 1] - luma[i - 1]
            val dy = luma[i + w] - luma[i - w]
            val threshold = 112 - sensitivity * 8 + max(0, 32 - luma[i])
            if (dx * dx + dy * dy > threshold * threshold) overlay[i] = peak
        }
    }
    var sum = 0
    val mid = bins[0].indices.first { sum += bins[0][it]; sum * 2 >= rgb.size }
    return Analysis(bins, (mid + .5) / 64, highlight.toDouble() / rgb.size)
}
