package org.pureraw.camera

import android.os.Build
import androidx.exifinterface.media.ExifInterface
import java.io.DataInputStream
import java.io.File
import java.io.InputStream
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import kotlin.math.roundToInt

/**
 * Writes strictly non-location camera & photographic EXIF metadata (plus sRGB ColorSpace)
 * to a rendered PureRAW JPEG. Never writes GPS, serial numbers, or user comments.
 */
internal fun writeNonLocationExif(
    jpeg: File,
    profileLabel: String,
    captureTimeMs: Long,
    iso: Int?,
    exposureNs: Long?,
    aperture: Float?,
    focalLengthMm: Float?,
    focalLength35mm: Int?
) {
    val exif = ExifInterface(jpeg.path)
    val stamp = SimpleDateFormat("yyyy:MM:dd HH:mm:ss", Locale.US).format(Date(captureTimeMs))
    exif.setAttribute(ExifInterface.TAG_MAKE, Build.MANUFACTURER)
    exif.setAttribute(ExifInterface.TAG_MODEL, Build.MODEL)
    exif.setAttribute(ExifInterface.TAG_SOFTWARE, "PureRAW ${BuildConfig.VERSION_NAME} ($profileLabel)")
    exif.setAttribute(ExifInterface.TAG_DATETIME, stamp)
    exif.setAttribute(ExifInterface.TAG_DATETIME_ORIGINAL, stamp)
    exif.setAttribute(ExifInterface.TAG_DATETIME_DIGITIZED, stamp)
    // Native renderer already bakes orientation into pixel layout.
    exif.setAttribute(ExifInterface.TAG_ORIENTATION, ExifInterface.ORIENTATION_NORMAL.toString())
    exif.setAttribute(ExifInterface.TAG_COLOR_SPACE, ExifInterface.COLOR_SPACE_S_RGB.toString())
    iso?.takeIf { it > 0 }?.let {
        exif.setAttribute(ExifInterface.TAG_PHOTOGRAPHIC_SENSITIVITY, it.toString())
    }
    exposureNs?.takeIf { it > 0L }?.let {
        exif.setAttribute(ExifInterface.TAG_EXPOSURE_TIME, (it / 1e9).toString())
    }
    aperture?.takeIf { it.isFinite() && it > 0f }?.let {
        exif.setAttribute(ExifInterface.TAG_F_NUMBER, "%.2f".format(Locale.US, it))
    }
    focalLengthMm?.takeIf { it.isFinite() && it > 0f }?.let {
        exif.setAttribute(ExifInterface.TAG_FOCAL_LENGTH, "${(it * 1000).roundToInt()}/1000")
    }
    focalLength35mm?.takeIf { it > 0 }?.let {
        exif.setAttribute(ExifInterface.TAG_FOCAL_LENGTH_IN_35MM_FILM, it.toString())
    }
    exif.saveAttributes()
}

// Validates baseline JPEG structure (ITU-T T.81): allows JFIF (APP0), sanitized non-location EXIF (APP1),
// standard baseline coding tables/frame/scan markers (DQT, SOF0, DHT, SOS), and standard restart intervals
// (DRI 0xFFDD + strictly cyclic RST0..RST7 0xFFD0..0xFFD7 inside entropy scan).
// Rejects malformed APP1/DRI, stray or out-of-order RST markers, GPS/MakerNote/UserComment/Serial EXIF tags,
// XMP, IPTC, COM, unknown APPn markers, and trailing payloads after EOI.
internal fun verifyJpeg(stream: InputStream) {
    val source = DataInputStream(stream)
    require(source.readUnsignedShort() == 0xffd8) { "Not a JPEG" }
    var scan = false
    var restartInterval = 0
    var expectedRst = 0
    while (true) {
        var byte = source.readUnsignedByte()
        if (scan && byte != 255) continue
        require(byte == 255) { "Expected JPEG marker prefix" }
        do { byte = source.readUnsignedByte() } while (byte == 255)
        if (scan) {
            if (byte == 0) continue
            if (byte in 0xd0..0xd7) {
                require(restartInterval > 0) {
                    "Unexpected JPEG restart marker 0x${byte.toString(16)} without DRI"
                }
                val rstNum = byte - 0xd0
                require(rstNum == (expectedRst and 7)) {
                    "Out-of-order JPEG restart marker RST$rstNum (expected RST${expectedRst and 7})"
                }
                expectedRst++
                continue
            }
            require(byte == 0xd9 && source.read() == -1) { "Unexpected JPEG payload" }
            return
        }
        val length = source.readUnsignedShort() - 2
        require(length >= 0) { "Invalid JPEG segment length for marker 0x${byte.toString(16)}" }
        when (byte) {
            0xe0 -> {
                val jfif = byteArrayOf(74, 70, 73, 70, 0, 1, 1, 0, 0, 1, 0, 1, 0, 0)
                val payload = ByteArray(length).also { source.readFully(it) }
                require(length == jfif.size && payload.contentEquals(jfif)) { "Unexpected JFIF header" }
            }
            0xe1 -> {
                val payload = ByteArray(length).also { source.readFully(it) }
                verifySanitizedExif(payload)
            }
            0xdd -> {
                // ITU-T T.81 Table B.5: DRI segment length Lr is always 4 (2-byte length + 2-byte Ri).
                require(length == 2) { "Invalid JPEG DRI segment length ${length + 2}" }
                restartInterval = source.readUnsignedShort()
            }
            0xdb, 0xc0, 0xc4, 0xda -> {
                skipFully(source, length)
                if (byte == 0xda) {
                    scan = true
                    expectedRst = 0
                }
            }
            else -> throw IllegalArgumentException("Unexpected JPEG metadata marker 0x${byte.toString(16)}")
        }
    }
}

private fun skipFully(source: DataInputStream, count: Int) {
    var remaining = count
    while (remaining > 0) {
        val skipped = source.skipBytes(remaining)
        if (skipped > 0) {
            remaining -= skipped
        } else {
            source.readUnsignedByte()
            remaining -= 1
        }
    }
}

private fun verifySanitizedExif(payload: ByteArray) {
    // Must start with "Exif\0\0" and a valid TIFF header; reject empty/XMP/unknown APP1.
    require(payload.size >= 14) { "Invalid EXIF payload" }
    val header = byteArrayOf(0x45, 0x78, 0x69, 0x66, 0x00, 0x00)
    for (i in header.indices) require(payload[i] == header[i]) { "Non-EXIF APP1 payload" }
    val tiff = 6
    val little = when {
        payload[tiff] == 0x49.toByte() && payload[tiff + 1] == 0x49.toByte() -> true
        payload[tiff] == 0x4d.toByte() && payload[tiff + 1] == 0x4d.toByte() -> false
        else -> throw IllegalArgumentException("Invalid EXIF TIFF byte order")
    }
    fun u16(off: Int): Int {
        require(off >= tiff && off + 2 <= payload.size) { "Truncated EXIF" }
        val a = payload[off].toInt() and 255
        val b = payload[off + 1].toInt() and 255
        return if (little) a or (b shl 8) else (a shl 8) or b
    }
    fun u32(off: Int): Int {
        require(off >= tiff && off + 4 <= payload.size) { "Truncated EXIF" }
        val a = payload[off].toInt() and 255
        val b = payload[off + 1].toInt() and 255
        val c = payload[off + 2].toInt() and 255
        val d = payload[off + 3].toInt() and 255
        return if (little) a or (b shl 8) or (c shl 16) or (d shl 24)
        else (a shl 24) or (b shl 16) or (c shl 8) or d
    }
    require(u16(tiff + 2) == 42) { "Invalid EXIF magic" }
    val forbidden = setOf(
        0x8825, // GPSInfoIFDPointer
        0x927c, // MakerNote
        0x9286, // UserComment
        0xa430, // CameraOwnerName
        0xa431, // BodySerialNumber
        0xa435, // LensSerialNumber
        0x013b, // Artist
        0x02bc, // XMP
        0x83bb  // IPTC
    )
    fun checkIfd(relOff: Int, depth: Int) {
        require(depth <= 2) { "Nested EXIF IFD too deep" }
        val pos = tiff + relOff
        val count = u16(pos)
        require(count in 0..128) { "Suspicious EXIF IFD count" }
        for (i in 0 until count) {
            val entry = pos + 2 + i * 12
            val tag = u16(entry)
            require(tag !in forbidden) { "Forbidden private EXIF tag 0x${tag.toString(16)}" }
            if (tag == 0x8769) { // ExifIFD
                checkIfd(u32(entry + 8), depth + 1)
            }
        }
        val nextIfd = u32(pos + 2 + count * 12)
        require(nextIfd == 0) { "Unexpected EXIF thumbnail IFD" }
    }
    checkIfd(u32(tiff + 4), 0)
}
