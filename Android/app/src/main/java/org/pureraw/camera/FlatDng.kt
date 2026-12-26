package org.pureraw.camera

import java.io.File
import java.io.RandomAccessFile

/** Operates exclusively on a new export copy. Mirrors the guarded iOS FlatRAW layout. */
internal fun flattenCopy(copy:File){
    RandomAccessFile(copy,"rw").use { file ->
        require(file.length() in 14..50331648)
        val marker=file.readUnsignedShort()
        require(marker==0x4949 || marker==0x4d4d)
        val little=marker==0x4949
        fun number(offset:Long,n:Int):Long{
            file.seek(offset)
            var value=0L
            for(i in 0 until n){
                val shift=8*if(little)i else n-1-i
                value=value or (file.readUnsignedByte().toLong() shl shift)
            }
            return value
        }
        fun write(value:Long){
            for(i in 0..3)file.write((value shr (8*if(little)i else 3-i)).toInt() and 255)
        }
        require(number(2,2)==42L)
        val start=number(4,4)
        require(start>=8)
        val end=start+2+12*number(start,2)
        require(end+4<=file.length() && number(end,4)==0L)
        var pointer=0L
        var cfa=false
        var dng=false
        for(pos in start+2 until end step 12){
            val type=number(pos+2,2).toInt()
            val count=number(pos+4,4)
            when(number(pos,2).toInt()){
                262 -> cfa=type==3 && count==1L && number(pos+8,2)==32803L
                330,513,514,50940 -> error("Unsupported Flat DNG layout")
                50706 -> dng=type==1 && count==4L
                50730 -> {
                    val offset=number(pos+8,4)
                    require(pointer==0L && type==10 && count==1L && offset>=end+4 &&
                        offset+8<=file.length() && number(offset+4,4)!=0L)
                    pointer=pos+8
                }
            }
        }
        require(cfa && dng && pointer>0){"This DNG has no compatible baseline tag"}
        file.seek(file.length())
        if(file.length()%2==1L)file.write(0)
        val offset=file.length()
        write(0);write(1)
        file.seek(pointer);write(offset)
    }
}

/**
 * Updates DNG tag 50728 (AsShotNeutral, 3 unsigned RATIONALs = 24 bytes) in place inside a
 * newly staged CFA DNG file when explicit Manual White Balance is active.
 *
 * Preserves all RAW mosaic samples, opcodes, calibration matrices, TIFF structure, file length,
 * and privacy invariants byte-for-byte. Returns false safely if tag 50728 is absent or incompatible.
 */
internal fun patchDngAsShotNeutral(dngFile: File, asShotNeutral: DoubleArray): Boolean {
    if (asShotNeutral.size < 3 || asShotNeutral.any { !it.isFinite() || it <= 1e-6 || it > 100.0 }) return false
    RandomAccessFile(dngFile, "rw").use { file ->
        val len = file.length()
        if (len !in 14..50331648) return false
        val marker = file.readUnsignedShort()
        if (marker != 0x4949 && marker != 0x4d4d) return false
        val little = (marker == 0x4949)
        fun readNum(offset: Long, n: Int): Long {
            file.seek(offset)
            var value = 0L
            for (i in 0 until n) {
                val shift = 8 * if (little) i else (n - 1 - i)
                value = value or (file.readUnsignedByte().toLong() shl shift)
            }
            return value
        }
        fun writeU32(value: Long) {
            for (i in 0..3) {
                file.write(((value shr (8 * if (little) i else (3 - i))) and 0xFFL).toInt())
            }
        }
        if (readNum(2, 2) != 42L) return false
        val start = readNum(4, 4)
        if (start < 8L || start + 2L > len) return false
        val countEntries = readNum(start, 2)
        val end = start + 2L + 12L * countEntries
        if (end + 4L > len || readNum(end, 4) != 0L) return false

        var cfa = false
        var dng = false
        var neutralOffset = -1L
        for (pos in start + 2L until end step 12L) {
            val tag = readNum(pos, 2).toInt()
            val type = readNum(pos + 2L, 2).toInt()
            val count = readNum(pos + 4L, 4)
            when (tag) {
                262 -> cfa = (type == 3 && count == 1L && readNum(pos + 8L, 2) == 32803L)
                50706 -> dng = (type == 1 && count == 4L)
                50728 -> {
                    val off = readNum(pos + 8L, 4)
                    if ((type == 5 || type == 10) && count == 3L && off >= end + 4L && off + 24L <= len) {
                        neutralOffset = off
                    }
                }
            }
        }
        if (!cfa || !dng || neutralOffset < 0L) return false

        val denom = 1_000_000L
        file.seek(neutralOffset)
        for (i in 0..2) {
            val num = kotlin.math.round(asShotNeutral[i] * denom).toLong().coerceAtLeast(1L)
            writeU32(num)
            writeU32(denom)
        }
        file.fd.sync()
        return true
    }
}
