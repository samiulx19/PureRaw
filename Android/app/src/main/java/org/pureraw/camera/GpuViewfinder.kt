package org.pureraw.camera

import android.content.Context
import android.graphics.Rect
import android.graphics.SurfaceTexture
import android.opengl.GLES11Ext
import android.opengl.GLES30
import android.opengl.GLSurfaceView
import android.opengl.Matrix
import android.os.SystemClock
import android.util.Log
import android.util.Size
import android.view.Surface
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.nio.FloatBuffer
import java.util.concurrent.atomic.AtomicBoolean
import javax.microedition.khronos.egl.EGLConfig
import javax.microedition.khronos.opengles.GL10
import kotlin.math.max
import kotlin.math.min
import kotlin.math.roundToInt

internal data class GpuPreviewConfig(
    val mode: PreviewPipelineMode = PreviewPipelineMode.GPU_PROFILE,
    val format: CaptureFormat = CaptureFormat.RAW_AND_JPEG,
    val lookIndex: Int = 0,
    val trimEv: Float = 0f,
    val exposurePreviewEv: Float = 0f,
    val legacyRecipe: FloatArray = FloatArray(8),
    val peakingColor: PeakingColor = PeakingColor.OFF,
    val peakingSensitivity: Float = 0.5f,
    val zebraThreshold: ZebraThreshold = ZebraThreshold.OFF,
    val shadowWarning: Boolean = false,
    val needsTelemetry: Boolean = false,
    val previewSize: Size = Size(1440, 1080),
    val sensorOrientation: Int = 90,
    val displayRotation: Int = Surface.ROTATION_0,
    val zoomScale: Float = 1f
) {
    override fun equals(other: Any?): Boolean {
        if (this === other) return true
        if (other !is GpuPreviewConfig) return false
        return mode == other.mode && format == other.format && lookIndex == other.lookIndex &&
            trimEv == other.trimEv && exposurePreviewEv == other.exposurePreviewEv &&
            legacyRecipe.contentEquals(other.legacyRecipe) &&
            peakingColor == other.peakingColor && peakingSensitivity == other.peakingSensitivity &&
            zebraThreshold == other.zebraThreshold && shadowWarning == other.shadowWarning &&
            needsTelemetry == other.needsTelemetry && previewSize == other.previewSize &&
            sensorOrientation == other.sensorOrientation && displayRotation == other.displayRotation &&
            zoomScale == other.zoomScale
    }
    override fun hashCode(): Int {
        var r = mode.hashCode()
        r = 31 * r + format.hashCode()
        r = 31 * r + lookIndex
        r = 31 * r + trimEv.hashCode()
        r = 31 * r + exposurePreviewEv.hashCode()
        r = 31 * r + legacyRecipe.contentHashCode()
        r = 31 * r + peakingColor.hashCode()
        r = 31 * r + zebraThreshold.hashCode()
        r = 31 * r + shadowWarning.hashCode()
        r = 31 * r + needsTelemetry.hashCode()
        r = 31 * r + previewSize.hashCode()
        r = 31 * r + displayRotation
        r = 31 * r + zoomScale.hashCode()
        return r
    }
}

/**
 * OpenGL ES 3.0 real-time viewfinder surface:
 * - Zero UI-thread TextureView.getBitmap() copies
 * - GPU 33x33x33 tetrahedral 3D LUT profile preview (exact match to native look.h)
 * - Full-resolution 60fps GPU focus peaking, amber highlight zebras & cyan shadow warning
 * - Tiny 64x48 offscreen FBO readback (~8 Hz) into a single pre-allocated ByteBuffer
 *   for 32-bin Luma/RGB histograms and exposure-strategy telemetry
 */
internal class GpuViewfinderView(
    context: Context,
    private val tables: Tables,
    private val onSurfaceReady: (SurfaceTexture) -> Unit,
    private val onImageRectChanged: (Rect) -> Unit,
    private val onTelemetry: (PreviewTelemetry) -> Unit,
    private val onGpuError: () -> Unit
) : GLSurfaceView(context) {

    private val rendererImpl: ViewfinderRenderer
    @Volatile private var released = false

    init {
        setEGLContextClientVersion(3)
        setEGLConfigChooser(8, 8, 8, 8, 0, 0)
        preserveEGLContextOnPause = true
        rendererImpl = ViewfinderRenderer(
            tables = tables,
            requestDraw = { requestRender() },
            onSurfaceReady = { st -> post { if (!released && rendererImpl.surfaceTexture === st) onSurfaceReady(st) } },
            onImageRectChanged = { rect -> post { onImageRectChanged(rect) } },
            onTelemetry = { t -> post { onTelemetry(t) } },
            onGpuError = { post { onGpuError() } }
        )
        setRenderer(rendererImpl)
        renderMode = RENDERMODE_WHEN_DIRTY
    }

    fun updateConfig(config: GpuPreviewConfig) {
        rendererImpl.config = config
        requestRender()
    }

    fun surfaceTextureOrNull(): SurfaceTexture? = rendererImpl.surfaceTexture

    /**
     * Detaches and returns the current SurfaceTexture so Camera can close its session and
     * release the Surface before the underlying SurfaceTexture is released (preventing
     * BufferQueue abandonment races on teardown).
     */
    fun detachSurfaceTexture(): SurfaceTexture? {
        released = true
        return rendererImpl.detachSurfaceTexture()
    }

    fun releaseGlResources() {
        queueEvent { rendererImpl.releaseGlObjects() }
    }

    fun releaseResources() {
        queueEvent { rendererImpl.release() }
    }
}

private class ViewfinderRenderer(
    private val tables: Tables,
    private val requestDraw: () -> Unit,
    private val onSurfaceReady: (SurfaceTexture) -> Unit,
    private val onImageRectChanged: (Rect) -> Unit,
    private val onTelemetry: (PreviewTelemetry) -> Unit,
    private val onGpuError: () -> Unit
) : GLSurfaceView.Renderer {

    @Volatile var config: GpuPreviewConfig = GpuPreviewConfig()
    @Volatile var surfaceTexture: SurfaceTexture? = null
        private set

    private var surfaceW = 1
    private var surfaceH = 1
    private var lastReportedRect = Rect()

    private var oesTex = 0
    private var lutTex = 0
    private var loadedLutAsset: String? = null
    private var lutUploaded = false

    private var mainProgram = 0
    private var sampleProgram = 0
    private var fbo = 0
    private var fboTex = 0

    // Main shader uniform locations
    private var uTexMatrix = -1
    private var uRotation = -1
    private var uZoomScale = -1
    private var uCamera = -1
    private var uLut = -1
    private var uGradeMode = -1
    private var uTrimEv = -1
    private var uPreviewEv = -1
    private var uLegacy1 = -1
    private var uLegacy2 = -1
    private var uTexelSize = -1
    private var uPeakColor = -1
    private var uPeakThresh = -1
    private var uZebraCutoff = -1
    private var uShadowWarn = -1

    // Sample shader uniform locations
    private var sTexMatrix = -1
    private var sRotation = -1
    private var sZoomScale = -1
    private var sCamera = -1

    private val stMatrix = FloatArray(16).apply { Matrix.setIdentityM(this, 0) }
    private val frameAvailable = AtomicBoolean(false)

    // Single pre-allocated buffers for zero per-frame allocations
    private val quadBuf: FloatBuffer = ByteBuffer.allocateDirect(16 * 4)
        .order(ByteOrder.nativeOrder()).asFloatBuffer().apply {
            // x, y, u, v (triangle strip)
            put(floatArrayOf(
                -1f, -1f, 0f, 0f,
                 1f, -1f, 1f, 0f,
                -1f,  1f, 0f, 1f,
                 1f,  1f, 1f, 1f
            ))
            position(0)
        }

    private val sampleW = 64
    private val sampleH = 48
    private val readBuffer: ByteBuffer = ByteBuffer.allocateDirect(sampleW * sampleH * 4)
        .order(ByteOrder.nativeOrder())
    private val readBytes = ByteArray(sampleW * sampleH * 4)
    private val lumaBins = IntArray(32)
    private val redBins = IntArray(32)
    private val greenBins = IntArray(32)
    private val blueBins = IntArray(32)
    private val lumaHist256 = IntArray(256)
    private val prevLuma = ByteArray(sampleW * sampleH)
    private var hasPrevLuma = false

    private var lastSampleMs = 0L
    private var fpsFrames = 0
    private var fpsStartMs = 0L
    private var currentFps = 0f

    override fun onSurfaceCreated(gl: GL10?, eglConfig: EGLConfig?) {
        GLES30.glClearColor(0f, 0f, 0f, 1f)
        try {
            mainProgram = buildProgram(VERTEX_SHADER, MAIN_FRAGMENT_SHADER)
            sampleProgram = buildProgram(VERTEX_SHADER, SAMPLE_FRAGMENT_SHADER)

            uTexMatrix = GLES30.glGetUniformLocation(mainProgram, "uTexMatrix")
            uRotation = GLES30.glGetUniformLocation(mainProgram, "uRotation")
            uZoomScale = GLES30.glGetUniformLocation(mainProgram, "uZoomScale")
            uCamera = GLES30.glGetUniformLocation(mainProgram, "uCamera")
            uLut = GLES30.glGetUniformLocation(mainProgram, "uLut")
            uGradeMode = GLES30.glGetUniformLocation(mainProgram, "uGradeMode")
            uTrimEv = GLES30.glGetUniformLocation(mainProgram, "uTrimEv")
            uPreviewEv = GLES30.glGetUniformLocation(mainProgram, "uPreviewEv")
            uLegacy1 = GLES30.glGetUniformLocation(mainProgram, "uLegacy1")
            uLegacy2 = GLES30.glGetUniformLocation(mainProgram, "uLegacy2")
            uTexelSize = GLES30.glGetUniformLocation(mainProgram, "uTexelSize")
            uPeakColor = GLES30.glGetUniformLocation(mainProgram, "uPeakColor")
            uPeakThresh = GLES30.glGetUniformLocation(mainProgram, "uPeakThresh")
            uZebraCutoff = GLES30.glGetUniformLocation(mainProgram, "uZebraCutoff")
            uShadowWarn = GLES30.glGetUniformLocation(mainProgram, "uShadowWarn")

            sTexMatrix = GLES30.glGetUniformLocation(sampleProgram, "uTexMatrix")
            sRotation = GLES30.glGetUniformLocation(sampleProgram, "uRotation")
            sZoomScale = GLES30.glGetUniformLocation(sampleProgram, "uZoomScale")
            sCamera = GLES30.glGetUniformLocation(sampleProgram, "uCamera")

            val texIds = IntArray(3)
            GLES30.glGenTextures(3, texIds, 0)
            oesTex = texIds[0]
            lutTex = texIds[1]
            fboTex = texIds[2]

            GLES30.glBindTexture(GLES11Ext.GL_TEXTURE_EXTERNAL_OES, oesTex)
            GLES30.glTexParameteri(GLES11Ext.GL_TEXTURE_EXTERNAL_OES, GLES30.GL_TEXTURE_MIN_FILTER, GLES30.GL_LINEAR)
            GLES30.glTexParameteri(GLES11Ext.GL_TEXTURE_EXTERNAL_OES, GLES30.GL_TEXTURE_MAG_FILTER, GLES30.GL_LINEAR)
            GLES30.glTexParameteri(GLES11Ext.GL_TEXTURE_EXTERNAL_OES, GLES30.GL_TEXTURE_WRAP_S, GLES30.GL_CLAMP_TO_EDGE)
            GLES30.glTexParameteri(GLES11Ext.GL_TEXTURE_EXTERNAL_OES, GLES30.GL_TEXTURE_WRAP_T, GLES30.GL_CLAMP_TO_EDGE)

            // 33x33x33 3D LUT texture (exact float32 texelFetch tetrahedral lookup)
            GLES30.glBindTexture(GLES30.GL_TEXTURE_3D, lutTex)
            GLES30.glTexParameteri(GLES30.GL_TEXTURE_3D, GLES30.GL_TEXTURE_MIN_FILTER, GLES30.GL_NEAREST)
            GLES30.glTexParameteri(GLES30.GL_TEXTURE_3D, GLES30.GL_TEXTURE_MAG_FILTER, GLES30.GL_NEAREST)
            GLES30.glTexParameteri(GLES30.GL_TEXTURE_3D, GLES30.GL_TEXTURE_WRAP_S, GLES30.GL_CLAMP_TO_EDGE)
            GLES30.glTexParameteri(GLES30.GL_TEXTURE_3D, GLES30.GL_TEXTURE_WRAP_T, GLES30.GL_CLAMP_TO_EDGE)
            GLES30.glTexParameteri(GLES30.GL_TEXTURE_3D, GLES30.GL_TEXTURE_WRAP_R, GLES30.GL_CLAMP_TO_EDGE)

            // 64x48 offscreen FBO for zero-allocation histogram & exposure metering
            GLES30.glBindTexture(GLES30.GL_TEXTURE_2D, fboTex)
            GLES30.glTexImage2D(
                GLES30.GL_TEXTURE_2D, 0, GLES30.GL_RGBA8, sampleW, sampleH, 0,
                GLES30.GL_RGBA, GLES30.GL_UNSIGNED_BYTE, null
            )
            GLES30.glTexParameteri(GLES30.GL_TEXTURE_2D, GLES30.GL_TEXTURE_MIN_FILTER, GLES30.GL_LINEAR)
            GLES30.glTexParameteri(GLES30.GL_TEXTURE_2D, GLES30.GL_TEXTURE_MAG_FILTER, GLES30.GL_LINEAR)
            val fboIds = IntArray(1)
            GLES30.glGenFramebuffers(1, fboIds, 0)
            fbo = fboIds[0]
            GLES30.glBindFramebuffer(GLES30.GL_FRAMEBUFFER, fbo)
            GLES30.glFramebufferTexture2D(GLES30.GL_FRAMEBUFFER, GLES30.GL_COLOR_ATTACHMENT0, GLES30.GL_TEXTURE_2D, fboTex, 0)
            GLES30.glBindFramebuffer(GLES30.GL_FRAMEBUFFER, 0)

            loadedLutAsset = null
            lutUploaded = false
            frameAvailable.set(false)
            Matrix.setIdentityM(stMatrix, 0)

            surfaceTexture?.let { old ->
                old.setOnFrameAvailableListener(null)
                runCatching { old.release() }
            }
            val st = SurfaceTexture(oesTex).apply {
                setOnFrameAvailableListener {
                    frameAvailable.set(true)
                    requestDraw()
                }
            }
            surfaceTexture = st
            onSurfaceReady(st)
        } catch (_: Exception) {
            onGpuError()
        }
    }

    override fun onSurfaceChanged(gl: GL10?, width: Int, height: Int) {
        surfaceW = max(1, width)
        surfaceH = max(1, height)
        updateImageRect(config)
    }

    private fun updateImageRect(cfg: GpuPreviewConfig): Rect {
        val rotDeg = cfg.displayRotation * 90
        val relative = (cfg.sensorOrientation - rotDeg + 360) % 360
        val ratio = if (relative % 180 == 0) {
            cfg.previewSize.width.toDouble() / max(1, cfg.previewSize.height)
        } else {
            cfg.previewSize.height.toDouble() / max(1, cfg.previewSize.width)
        }
        val fitW = min(surfaceW, (surfaceH * ratio).roundToInt()).coerceAtLeast(1)
        val fitH = (fitW / ratio).roundToInt().coerceIn(1, surfaceH)
        val left = (surfaceW - fitW) / 2
        val top = (surfaceH - fitH) / 2
        val rect = Rect(left, top, left + fitW, top + fitH)
        if (rect != lastReportedRect) {
            lastReportedRect = Rect(rect)
            onImageRectChanged(rect)
        }
        return rect
    }

    private fun ensureLutLoaded(look: Look): Boolean {
        val asset = look.asset ?: return false
        if (loadedLutAsset == asset && lutUploaded) return true
        val bytes = runCatching { tables.get(look) }.getOrNull() ?: return false
        val buf = ByteBuffer.allocateDirect(bytes.size).order(ByteOrder.nativeOrder())
        buf.put(bytes)
        buf.position(0)
        GLES30.glBindTexture(GLES30.GL_TEXTURE_3D, lutTex)
        GLES30.glPixelStorei(GLES30.GL_UNPACK_ALIGNMENT, 4)
        GLES30.glTexImage3D(
            GLES30.GL_TEXTURE_3D, 0, GLES30.GL_RGB32F, 33, 33, 33, 0,
            GLES30.GL_RGB, GLES30.GL_FLOAT, buf
        )
        loadedLutAsset = asset
        lutUploaded = true
        return true
    }

    override fun onDrawFrame(gl: GL10?) {
        val st = surfaceTexture ?: return
        val cfg = config
        if (frameAvailable.getAndSet(false)) {
            runCatching {
                st.updateTexImage()
                st.getTransformMatrix(stMatrix)
            }.onFailure { err ->
                Log.w("PureRAW-GL", "updateTexImage failed: ${err.message}")
            }
            val now = SystemClock.elapsedRealtime()
            if (fpsStartMs == 0L) fpsStartMs = now
            fpsFrames++
            val elapsed = now - fpsStartMs
            if (elapsed >= 500L) {
                currentFps = 1000f * fpsFrames / elapsed
                fpsFrames = 0
                fpsStartMs = now
            }
        }

        val rect = updateImageRect(cfg)
        val look = looks[cfg.lookIndex.coerceIn(0, looks.lastIndex)]
        val useGpuGrade = cfg.mode == PreviewPipelineMode.GPU_PROFILE && cfg.format.rendersJpeg
        val gradeMode = when {
            !useGpuGrade -> 0
            look.isG7 -> 3
            look.isG6 -> if (look.isG6Classic) 4 else 3
            look.asset != null && ensureLutLoaded(look) -> 1
            look.legacy -> 2
            else -> 0
        }

        GLES30.glBindFramebuffer(GLES30.GL_FRAMEBUFFER, 0)
        GLES30.glViewport(0, 0, surfaceW, surfaceH)
        GLES30.glClear(GLES30.GL_COLOR_BUFFER_BIT)

        // Render camera + GPU LUT + 60fps peaking/zebras strictly inside letterboxed imageRect
        GLES30.glViewport(rect.left, surfaceH - rect.bottom, rect.width(), rect.height())
        GLES30.glUseProgram(mainProgram)

        GLES30.glActiveTexture(GLES30.GL_TEXTURE0)
        GLES30.glBindTexture(GLES11Ext.GL_TEXTURE_EXTERNAL_OES, oesTex)
        GLES30.glUniform1i(uCamera, 0)

        GLES30.glActiveTexture(GLES30.GL_TEXTURE1)
        GLES30.glBindTexture(GLES30.GL_TEXTURE_3D, lutTex)
        GLES30.glUniform1i(uLut, 1)

        GLES30.glUniformMatrix4fv(uTexMatrix, 1, false, stMatrix, 0)
        GLES30.glUniform1i(uRotation, cfg.displayRotation)
        GLES30.glUniform1f(uZoomScale, cfg.zoomScale.coerceIn(1f, 3f))
        GLES30.glUniform1i(uGradeMode, gradeMode)
        GLES30.glUniform1f(uTrimEv, cfg.trimEv)
        GLES30.glUniform1f(uPreviewEv, cfg.exposurePreviewEv)

        val rec = cfg.legacyRecipe
        GLES30.glUniform4f(
            uLegacy1,
            rec.getOrElse(0) { 0f },
            rec.getOrElse(1) { 0f },
            rec.getOrElse(2) { 0f },
            rec.getOrElse(3) { 0f }
        )
        GLES30.glUniform4f(
            uLegacy2,
            rec.getOrElse(4) { 0f },
            if (look.isMonochrome) 1f else 0f,
            0f,
            0f
        )

        // Step in normalized UV space scaled to ~1/360 short edge so peaking crispness matches optical edges cleanly
        val stepU = 1f / max(240, rect.width()).toFloat()
        val stepV = 1f / max(240, rect.height()).toFloat()
        GLES30.glUniform2f(uTexelSize, stepU * 1.5f, stepV * 1.5f)

        val (pr, pg, pb) = when (cfg.peakingColor) {
            PeakingColor.RED -> Triple(1.0f, 0.227f, 0.188f)
            PeakingColor.YELLOW -> Triple(1.0f, 0.839f, 0.039f)
            PeakingColor.WHITE -> Triple(1.0f, 1.0f, 1.0f)
            PeakingColor.OFF -> Triple(0f, 0f, 0f)
        }
        GLES30.glUniform3f(uPeakColor, pr, pg, pb)
        // Exact iOS PreviewAnalysisMath threshold: 0.48 - sens * 0.30
        val peakThresh = if (cfg.peakingColor.isEnabled) 0.48f - cfg.peakingSensitivity.coerceIn(0.1f, 1f) * 0.30f else 10f
        GLES30.glUniform1f(uPeakThresh, peakThresh)
        GLES30.glUniform1f(uZebraCutoff, if (cfg.zebraThreshold.isEnabled) cfg.zebraThreshold.cutoff else 10f)
        GLES30.glUniform1i(uShadowWarn, if (cfg.shadowWarning) 1 else 0)

        drawQuad(mainProgram)

        // Optional 64x48 offscreen FBO analysis (~8 Hz, zero per-frame allocations)
        val now = SystemClock.elapsedRealtime()
        if (cfg.needsTelemetry && now - lastSampleMs >= 125L) {
            lastSampleMs = now
            sampleTelemetry(cfg.displayRotation, cfg.zoomScale.coerceIn(1f, 3f))
        }
    }

    private fun sampleTelemetry(displayRotation: Int, zoomScale: Float) {
        val t0 = SystemClock.elapsedRealtimeNanos()
        GLES30.glBindFramebuffer(GLES30.GL_FRAMEBUFFER, fbo)
        GLES30.glViewport(0, 0, sampleW, sampleH)
        GLES30.glUseProgram(sampleProgram)
        GLES30.glActiveTexture(GLES30.GL_TEXTURE0)
        GLES30.glBindTexture(GLES11Ext.GL_TEXTURE_EXTERNAL_OES, oesTex)
        GLES30.glUniform1i(sCamera, 0)
        GLES30.glUniformMatrix4fv(sTexMatrix, 1, false, stMatrix, 0)
        GLES30.glUniform1i(sRotation, displayRotation)
        GLES30.glUniform1f(sZoomScale, zoomScale)
        drawQuad(sampleProgram)

        readBuffer.position(0)
        GLES30.glReadPixels(0, 0, sampleW, sampleH, GLES30.GL_RGBA, GLES30.GL_UNSIGNED_BYTE, readBuffer)
        GLES30.glBindFramebuffer(GLES30.GL_FRAMEBUFFER, 0)

        readBuffer.position(0)
        readBuffer.get(readBytes)

        lumaBins.fill(0)
        redBins.fill(0)
        greenBins.fill(0)
        blueBins.fill(0)
        lumaHist256.fill(0)

        val total = sampleW * sampleH
        var sumY = 0L
        var shadow = 0
        var highlight = 0
        var clippedChannel = 0
        var motionSum = 0L
        var idx = 0
        for (i in 0 until total) {
            val r = readBytes[idx].toInt() and 0xFF
            val g = readBytes[idx + 1].toInt() and 0xFF
            val b = readBytes[idx + 2].toInt() and 0xFF
            idx += 4
            val y = ((54 * r + 183 * g + 19 * b) shr 8).coerceIn(0, 255)
            lumaBins[y shr 3]++
            redBins[r shr 3]++
            greenBins[g shr 3]++
            blueBins[b shr 3]++
            lumaHist256[y]++
            sumY += y
            if (y <= 8) shadow++
            if (y >= 240) highlight++ // >= 0.94 luma (matches iOS PreviewAnalyzer)
            if (r >= 242 || g >= 242 || b >= 242) clippedChannel++
            if (hasPrevLuma) {
                val prev = prevLuma[i].toInt() and 0xFF
                motionSum += kotlin.math.abs(y - prev)
            }
            prevLuma[i] = y.toByte()
        }
        val motionScore = if (hasPrevLuma) motionSum.toDouble() / (total * 255.0) else 0.0
        hasPrevLuma = true

        fun percentile(frac: Double): Double {
            val target = (total * frac).toInt()
            var acc = 0
            for (v in 0..255) {
                acc += lumaHist256[v]
                if (acc >= target) return v / 255.0
            }
            return 1.0
        }

        val elapsedMs = (SystemClock.elapsedRealtimeNanos() - t0) / 1_000_000f
        onTelemetry(
            PreviewTelemetry(
                histogram = HistogramData(
                    luma = lumaBins.clone(),
                    red = redBins.clone(),
                    green = greenBins.clone(),
                    blue = blueBins.clone()
                ),
                meanLuma = sumY.toDouble() / (total * 255.0),
                p10Luma = percentile(0.10),
                p50Luma = percentile(0.50),
                p90Luma = percentile(0.90),
                p98Luma = percentile(0.98),
                shadowFraction = shadow.toDouble() / total,
                highlightFraction = highlight.toDouble() / total,
                clippedChannelFraction = clippedChannel.toDouble() / total,
                motionScore = motionScore,
                previewFps = currentFps,
                analysisMs = elapsedMs
            )
        )
    }

    private fun drawQuad(program: Int) {
        val aPos = GLES30.glGetAttribLocation(program, "aPos")
        val aTex = GLES30.glGetAttribLocation(program, "aTex")
        quadBuf.position(0)
        GLES30.glEnableVertexAttribArray(aPos)
        GLES30.glVertexAttribPointer(aPos, 2, GLES30.GL_FLOAT, false, 16, quadBuf)
        quadBuf.position(2)
        GLES30.glEnableVertexAttribArray(aTex)
        GLES30.glVertexAttribPointer(aTex, 2, GLES30.GL_FLOAT, false, 16, quadBuf)
        GLES30.glDrawArrays(GLES30.GL_TRIANGLE_STRIP, 0, 4)
        GLES30.glDisableVertexAttribArray(aPos)
        GLES30.glDisableVertexAttribArray(aTex)
    }

    fun detachSurfaceTexture(): SurfaceTexture? {
        val st = surfaceTexture
        surfaceTexture = null
        frameAvailable.set(false)
        st?.setOnFrameAvailableListener(null)
        return st
    }

    fun releaseGlObjects() {
        if (fbo != 0) GLES30.glDeleteFramebuffers(1, intArrayOf(fbo), 0)
        if (oesTex != 0) GLES30.glDeleteTextures(3, intArrayOf(oesTex, lutTex, fboTex), 0)
        if (mainProgram != 0) GLES30.glDeleteProgram(mainProgram)
        if (sampleProgram != 0) GLES30.glDeleteProgram(sampleProgram)
        fbo = 0; oesTex = 0; lutTex = 0; fboTex = 0; mainProgram = 0; sampleProgram = 0
    }

    fun release() {
        detachSurfaceTexture()?.let { runCatching { it.release() } }
        releaseGlObjects()
    }

    private fun buildProgram(vs: String, fs: String): Int {
        fun compile(type: Int, src: String): Int {
            val s = GLES30.glCreateShader(type)
            GLES30.glShaderSource(s, src)
            GLES30.glCompileShader(s)
            val ok = IntArray(1)
            GLES30.glGetShaderiv(s, GLES30.GL_COMPILE_STATUS, ok, 0)
            if (ok[0] == 0) {
                val log = GLES30.glGetShaderInfoLog(s)
                GLES30.glDeleteShader(s)
                throw IllegalStateException("Shader error: $log")
            }
            return s
        }
        val v = compile(GLES30.GL_VERTEX_SHADER, vs)
        val f = compile(GLES30.GL_FRAGMENT_SHADER, fs)
        val p = GLES30.glCreateProgram()
        GLES30.glAttachShader(p, v)
        GLES30.glAttachShader(p, f)
        GLES30.glLinkProgram(p)
        val ok = IntArray(1)
        GLES30.glGetProgramiv(p, GLES30.GL_LINK_STATUS, ok, 0)
        GLES30.glDeleteShader(v)
        GLES30.glDeleteShader(f)
        if (ok[0] == 0) {
            val log = GLES30.glGetProgramInfoLog(p)
            GLES30.glDeleteProgram(p)
            throw IllegalStateException("Link error: $log")
        }
        return p
    }

    companion object {
        private const val VERTEX_SHADER = """#version 300 es
in vec2 aPos;
in vec2 aTex;
uniform mat4 uTexMatrix;
uniform int uRotation;
uniform float uZoomScale;
out vec2 vUv;
out vec2 vScreenUv;
void main() {
    gl_Position = vec4(aPos, 0.0, 1.0);
    vScreenUv = aTex;
    vec2 r;
    if (uRotation == 1) {
        r = vec2(aTex.y, 1.0 - aTex.x);
    } else if (uRotation == 2) {
        r = vec2(1.0 - aTex.x, 1.0 - aTex.y);
    } else if (uRotation == 3) {
        r = vec2(1.0 - aTex.y, aTex.x);
    } else {
        r = aTex;
    }
    if (uZoomScale > 1.01) {
        r = (r - vec2(0.5)) / uZoomScale + vec2(0.5);
    }
    vUv = (uTexMatrix * vec4(r, 0.0, 1.0)).xy;
}
"""

        private const val SAMPLE_FRAGMENT_SHADER = """#version 300 es
#extension GL_OES_EGL_image_external_essl3 : require
precision mediump float;
uniform samplerExternalOES uCamera;
in vec2 vUv;
out vec4 fragColor;
void main() {
    fragColor = vec4(texture(uCamera, vUv).rgb, 1.0);
}
"""

        // Exact 33^3 tetrahedral lookup matching native look.h + iOS G4Metal/G5Metal, plus 60fps GPU peaking/zebras.
        private const val MAIN_FRAGMENT_SHADER = """#version 300 es
#extension GL_OES_EGL_image_external_essl3 : require
precision highp float;

uniform samplerExternalOES uCamera;
uniform highp sampler3D uLut;
uniform int uGradeMode; // 0 = ISP/Flat, 1 = 33^3 LUT, 2 = Legacy, 3 = G6 Natural, 4 = G6 Classic
uniform float uTrimEv;
uniform float uPreviewEv;
uniform vec4 uLegacy1;  // contrast, sat, warmth, shadows
uniform vec4 uLegacy2;  // highlights, monochromeFlag, 0, 0
uniform vec2 uTexelSize;
uniform vec3 uPeakColor;
uniform float uPeakThresh;
uniform float uZebraCutoff;
uniform int uShadowWarn;

in vec2 vUv;
in vec2 vScreenUv;
out vec4 fragColor;

float srgbToLinear(float v) {
    return (v <= 0.04045) ? (v / 12.92) : pow((v + 0.055) / 1.055, 2.4);
}

float linearToSrgb(float v) {
    float c = clamp(v, 0.0, 1.0);
    return (c <= 0.0031308) ? (12.92 * c) : (1.055 * pow(c, 1.0 / 2.4) - 0.055);
}

vec3 lutSample(vec3 rec2020) {
    float peak = max(4.0, max(rec2020.r, max(rec2020.g, rec2020.b)));
    vec3 c = max(rec2020, vec3(0.0)) * (4.0 / peak);
    vec3 uv = log2(vec3(1.0) + 64.0 * c) * (32.0 / log2(257.0));
    ivec3 cell = min(ivec3(uv), ivec3(31));
    vec3 f = uv - vec3(cell);

    // Table memory layout: R slowest (z), G middle (y), B fastest (x).
    ivec3 s0 = ivec3(0, 0, 1); // R step
    ivec3 s1 = ivec3(0, 1, 0); // G step
    ivec3 s2 = ivec3(1, 0, 0); // B step
    float f0 = f.r, f1 = f.g, f2 = f.b;
    if (f0 < f1) { float tf = f0; f0 = f1; f1 = tf; ivec3 ts = s0; s0 = s1; s1 = ts; }
    if (f1 < f2) { float tf = f1; f1 = f2; f2 = tf; ivec3 ts = s1; s1 = s2; s2 = ts; }
    if (f0 < f1) { float tf = f0; f0 = f1; f1 = tf; ivec3 ts = s0; s0 = s1; s1 = ts; }

    ivec3 base = ivec3(cell.b, cell.g, cell.r);
    vec3 p0 = texelFetch(uLut, base, 0).rgb;
    vec3 p1 = texelFetch(uLut, base + s0, 0).rgb;
    vec3 p2 = texelFetch(uLut, base + s0 + s1, 0).rgb;
    vec3 p3 = texelFetch(uLut, base + ivec3(1, 1, 1), 0).rgb;
    return (1.0 - f0) * p0 + (f0 - f1) * p1 + (f1 - f2) * p2 + f2 * p3;
}

float ispLuma(vec2 uv) {
    vec3 c = texture(uCamera, uv).rgb;
    return dot(c, vec3(0.2126, 0.7152, 0.0722));
}

float g6HueWeight(vec2 u, vec2 c, float cosThresh) {
    float d = dot(u, c);
    if (d <= cosThresh) return 0.0;
    float t = (d - cosThresh) / (1.0 - cosThresh);
    return t * t * (3.0 - 2.0 * t);
}

// Fast 60fps OpenGL ES display-calibrated approximation of PureRAW G6 (photo_render.h):
// Preserves live viewfinder responsiveness while matching G6's subtractive color density,
// foliage/sky/skin balance, AgX highlight path-to-white, and crisp filmic contrast without
// double-crushing already-tone-mapped ISP shadows.
vec3 applyG6Preview(vec3 linSrgb, bool isClassic) {
    mat3 to2020 = mat3(
        0.627403896, 0.069097289, 0.016391439,
        0.329283038, 0.919540395, 0.088013308,
        0.043313066, 0.011362316, 0.895595253
    );
    mat3 from2020 = mat3(
         1.6604910, -0.1245505, -0.0181508,
        -0.5876411,  1.1328999, -0.1005789,
        -0.0728499, -0.0083494,  1.1187297
    );
    vec3 rec = max(to2020 * linSrgb, vec3(0.0));
    float yLin = dot(rec, vec3(0.2627, 0.6780, 0.0593));
    if (yLin <= 1e-6) return vec3(0.0);

    // Rec.2020 -> Oklab (exact match to native look.h::rec2020ToOklab)
    vec3 lms = vec3(
        0.616755787 * rec.r + 0.360198399 * rec.g + 0.023045813 * rec.b,
        0.265133064 * rec.r + 0.635839364 * rec.g + 0.099027572 * rec.b,
        0.100102634 * rec.r + 0.203906519 * rec.g + 0.695990846 * rec.b
    );
    vec3 lmsC = pow(max(lms, vec3(0.0)), vec3(1.0 / 3.0));
    float L =  0.2104542553 * lmsC.x + 0.7936177850 * lmsC.y - 0.0040720468 * lmsC.z;
    float a =  1.9779984951 * lmsC.x - 2.4285922050 * lmsC.y + 0.4505937099 * lmsC.z;
    float b =  0.0259040371 * lmsC.x + 0.7827717662 * lmsC.y - 0.8086757660 * lmsC.z;

    float C = length(vec2(a, b));
    if (C > 1e-4) {
        vec2 u = vec2(a, b) / C;
        float wSkin = g6HueWeight(u, vec2(0.6372, 0.7707), 0.71)
                    * smoothstep(0.018, 0.052, C) * (1.0 - smoothstep(0.135, 0.225, C))
                    * smoothstep(0.025, 0.095, yLin) * (1.0 - smoothstep(0.65, 1.0, yLin));
        float wYG   = g6HueWeight(u, vec2(-0.6816, 0.7317), 0.88);
        float wFol  = g6HueWeight(u, vec2(-0.7888, 0.6146), 0.68);
        float wSky  = g6HueWeight(u, vec2(-0.3547, -0.9350), 0.58);
        float wWood = g6HueWeight(u, vec2(0.7109, 0.7033), 0.68);

        float rot = 0.055 * wYG * smoothstep(0.055, 0.13, C);
        vec2 ab = vec2(a - b * rot, a * rot + b);

        float midGate = smoothstep(0.02, 0.10, yLin) * (1.0 - smoothstep(0.75, 1.0, yLin));
        float cBoost = isClassic ? 1.09 : 1.05;
        float mul = (1.0 + (cBoost - 1.0) * midGate * (1.0 - 0.65 * wSkin))
                  * (1.0 - 0.06 * wYG * smoothstep(0.11, 0.22, C))
                  * (1.0 + 0.04 * wWood * midGate * (1.0 - wSkin))
                  * (1.0 + 0.04 * wSky * midGate);
        ab *= mul;
        if (isClassic) {
            float wGate = smoothstep(0.03, 0.14, yLin) * (1.0 - smoothstep(0.55, 0.95, yLin));
            ab += vec2(0.0033, 0.0082) * wGate;
        }
        float cNew = length(ab);
        float dens = isClassic ? 0.32 : 0.22;
        float hDens = 1.0 + 0.35 * wSky + 0.30 * wFol - 0.85 * wSkin;
        L *= clamp(1.0 - dens * hDens * midGate * min(cNew * cNew * 10.0, 0.18), 0.86, 1.0);
        a = ab.x; b = ab.y;
    }

    // Oklab -> Rec.2020 (exact inverse of Rec.2020->LMS matching look.h::oklabToRec2020; row sums = 1.0)
    vec3 lmsOut = vec3(
        0.999999998 * L + 0.396337792 * a + 0.215803758 * b,
        1.000000009 * L - 0.105561342 * a - 0.063854175 * b,
        1.000000055 * L - 0.089484182 * a - 1.291485538 * b
    );
    lmsOut = lmsOut * lmsOut * lmsOut;
    rec = max(vec3(
         2.139906736 * lmsOut.x - 1.246389509 * lmsOut.y + 0.106482773 * lmsOut.z,
        -0.884735862 * lmsOut.x + 2.163230982 * lmsOut.y - 0.278495119 * lmsOut.z,
        -0.048573758 * lmsOut.x - 0.454503143 * lmsOut.y + 1.503076901 * lmsOut.z
    ), vec3(0.0));

    // Gentle display-calibrated filmic micro-contrast + AgX highlight shoulder
    float slope = isClassic ? 1.11 : 1.05;
    float toe = isClassic ? 0.004 : 0.0015;
    vec3 t = (rec * rec) / (rec + vec3(toe));
    vec3 c = pow(max(t, vec3(0.0)), vec3(slope));
    c = c / (c + vec3(0.18)) * 1.18;
    // Soft highlight rolloff
    vec3 hi = max(c - vec3(0.88), vec3(0.0));
    c = min(c, vec3(0.88)) + 0.12 * (hi / (hi + vec3(0.12)));

    vec3 outLin = clamp(from2020 * c, 0.0, 1.0);
    if (isClassic) {
        vec2 p = (vScreenUv - 0.5) * 2.0;
        float r2 = clamp(dot(p, p) * 0.5, 0.0, 1.0);
        outLin *= exp2(-0.18 * smoothstep(0.45, 1.0, r2));
    }
    return vec3(linearToSrgb(outLin.r), linearToSrgb(outLin.g), linearToSrgb(outLin.b));
}

void main() {
    vec3 isp = texture(uCamera, vUv).rgb;
    float yIsp = dot(isp, vec3(0.2126, 0.7152, 0.0722));
    vec3 linBase = vec3(srgbToLinear(isp.r), srgbToLinear(isp.g), srgbToLinear(isp.b));
    if (uPreviewEv < -0.02) {
        linBase *= exp2(uPreviewEv);
    }
    vec3 outRgb = (uPreviewEv < -0.02)
        ? vec3(linearToSrgb(linBase.r), linearToSrgb(linBase.g), linearToSrgb(linBase.b))
        : isp;

    if (uGradeMode == 1) {
        float gain = exp2(uTrimEv);
        vec3 lin = linBase * gain;
        mat3 to2020 = mat3(
            0.627403896, 0.069097289, 0.016391439,
            0.329283038, 0.919540395, 0.088013308,
            0.043313066, 0.011362316, 0.895595253
        );
        vec3 gradedLin = lutSample(to2020 * lin);
        outRgb = vec3(linearToSrgb(gradedLin.r), linearToSrgb(gradedLin.g), linearToSrgb(gradedLin.b));
    } else if (uGradeMode == 2) {
        float gain = exp2(uTrimEv);
        vec3 lin = linBase * gain;
        float lum = dot(lin, vec3(0.2126, 0.7152, 0.0722));
        float sat = uLegacy2.y > 0.5 ? -1.0 : uLegacy1.y;
        vec3 col = mix(vec3(lum), lin, 1.0 + sat);
        if (sat > -0.99) {
            col.r *= 1.0 + uLegacy1.z * 0.25;
            col.b *= 1.0 - uLegacy1.z * 0.25;
        }
        col = clamp(col, 0.0, 1.0);
        outRgb = vec3(linearToSrgb(col.r), linearToSrgb(col.g), linearToSrgb(col.b));
    } else if (uGradeMode == 3 || uGradeMode == 4) {
        float gain = exp2(uTrimEv);
        outRgb = applyG6Preview(linBase * gain, uGradeMode == 4);
    }

    // 60fps GPU Focus Peaking (4-neighbor luminance gradient with 0.08 dark noise floor)
    if (uPeakThresh < 5.0 && yIsp >= 0.08) {
        float gx = abs(ispLuma(vUv + vec2(uTexelSize.x, 0.0)) - ispLuma(vUv - vec2(uTexelSize.x, 0.0)));
        float gy = abs(ispLuma(vUv + vec2(0.0, uTexelSize.y)) - ispLuma(vUv - vec2(0.0, uTexelSize.y)));
        if (gx + gy >= uPeakThresh) {
            outRgb = mix(outRgb, uPeakColor, 0.88);
        }
    }

    // 60fps GPU Exposure Zebras (translucent amber diagonal stripes) & Shadow Warning (cyan)
    float stripe = mod(floor(gl_FragCoord.x + gl_FragCoord.y), 12.0);
    if (uZebraCutoff < 5.0 && yIsp >= uZebraCutoff && stripe < 4.0) {
        outRgb = mix(outRgb, vec3(1.0, 0.824, 0.235), 0.84);
    } else if (uShadowWarn == 1 && yIsp <= 0.03 && stripe < 4.0) {
        outRgb = mix(outRgb, vec3(0.251, 0.651, 1.0), 0.76);
    }

    fragColor = vec4(outRgb, 1.0);
}
"""
    }
}
