package org.pureraw.camera.ui

import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.PathFillType
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.graphics.StrokeJoin
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.graphics.vector.path
import androidx.compose.ui.unit.dp

/**
 * Lightweight, crisp SF-Symbol-inspired 24dp vector icons avoiding the ~45 MB material-icons-extended artifact.
 */
internal object PureRawIcons {
    private val ink = SolidColor(Color.White)

    val Timer: ImageVector by lazy {
        ImageVector.Builder("Timer", 24.dp, 24.dp, 24f, 24f).apply {
            path(stroke = ink, strokeLineWidth = 1.8f, strokeLineCap = StrokeCap.Round, strokeLineJoin = StrokeJoin.Round) {
                moveTo(9f, 2.5f); lineTo(15f, 2.5f)
                moveTo(12f, 13f); lineTo(15.2f, 9.8f)
                moveTo(19f, 6.2f); lineTo(20.4f, 4.8f)
            }
            path(stroke = ink, strokeLineWidth = 1.8f) {
                // Circle centered at (12, 13), radius 7.5
                moveTo(19.5f, 13f)
                arcTo(7.5f, 7.5f, 0f, true, true, 4.5f, 13f)
                arcTo(7.5f, 7.5f, 0f, true, true, 19.5f, 13f)
                close()
            }
        }.build()
    }

    val Sliders: ImageVector by lazy {
        ImageVector.Builder("Sliders", 24.dp, 24.dp, 24f, 24f).apply {
            path(stroke = ink, strokeLineWidth = 1.8f, strokeLineCap = StrokeCap.Round) {
                // Row 1 (knob at x=8)
                moveTo(3f, 6.5f); lineTo(5.8f, 6.5f)
                moveTo(10.2f, 6.5f); lineTo(21f, 6.5f)
                // Row 2 (knob at x=16)
                moveTo(3f, 12f); lineTo(13.8f, 12f)
                moveTo(18.2f, 12f); lineTo(21f, 12f)
                // Row 3 (knob at x=9.5)
                moveTo(3f, 17.5f); lineTo(7.3f, 17.5f)
                moveTo(11.7f, 17.5f); lineTo(21f, 17.5f)
            }
            for ((cx, cy) in listOf(8f to 6.5f, 16f to 12f, 9.5f to 17.5f)) {
                path(stroke = ink, strokeLineWidth = 1.8f) {
                    moveTo(cx + 2.2f, cy)
                    arcTo(2.2f, 2.2f, 0f, true, true, cx - 2.2f, cy)
                    arcTo(2.2f, 2.2f, 0f, true, true, cx + 2.2f, cy)
                    close()
                }
            }
        }.build()
    }

    val PhotoStack: ImageVector by lazy {
        ImageVector.Builder("PhotoStack", 24.dp, 24.dp, 24f, 24f).apply {
            path(stroke = ink, strokeLineWidth = 1.7f, strokeLineCap = StrokeCap.Round, strokeLineJoin = StrokeJoin.Round) {
                moveTo(4f, 7f); lineTo(20f, 7f); lineTo(20f, 19.5f); lineTo(4f, 19.5f); close()
                moveTo(6.5f, 4.5f); lineTo(17.5f, 4.5f)
                moveTo(5f, 17f); lineTo(9.5f, 12.5f); lineTo(12.5f, 15.2f); lineTo(15.5f, 11.8f); lineTo(19f, 16f)
            }
            path(fill = ink) {
                moveTo(9.5f, 10.2f)
                arcTo(1.2f, 1.2f, 0f, true, true, 7.1f, 10.2f)
                arcTo(1.2f, 1.2f, 0f, true, true, 9.5f, 10.2f)
                close()
            }
        }.build()
    }

    val Minus: ImageVector by lazy {
        ImageVector.Builder("Minus", 24.dp, 24.dp, 24f, 24f).apply {
            path(stroke = ink, strokeLineWidth = 2.0f, strokeLineCap = StrokeCap.Round) {
                moveTo(5f, 12f); lineTo(19f, 12f)
            }
        }.build()
    }

    val CircleOutline: ImageVector by lazy {
        ImageVector.Builder("CircleOutline", 24.dp, 24.dp, 24f, 24f).apply {
            path(stroke = ink, strokeLineWidth = 1.8f) {
                moveTo(20f, 12f)
                arcTo(8f, 8f, 0f, true, true, 4f, 12f)
                arcTo(8f, 8f, 0f, true, true, 20f, 12f)
                close()
            }
        }.build()
    }

    val ZipBox: ImageVector by lazy {
        ImageVector.Builder("ZipBox", 24.dp, 24.dp, 24f, 24f).apply {
            path(stroke = ink, strokeLineWidth = 1.7f, strokeLineCap = StrokeCap.Round, strokeLineJoin = StrokeJoin.Round) {
                moveTo(3.5f, 5f); lineTo(20.5f, 5f); lineTo(20.5f, 9f); lineTo(3.5f, 9f); close()
                moveTo(5f, 9f); lineTo(5f, 19.5f); lineTo(19f, 19.5f); lineTo(19f, 9f)
                moveTo(9.5f, 13f); lineTo(14.5f, 13f)
            }
        }.build()
    }

    val DevelopSpark: ImageVector by lazy {
        ImageVector.Builder("DevelopSpark", 24.dp, 24.dp, 24f, 24f).apply {
            path(fill = ink, pathFillType = PathFillType.NonZero) {
                // 4-point crisp optical star
                moveTo(12f, 2.5f)
                lineTo(14.1f, 9.9f)
                lineTo(21.5f, 12f)
                lineTo(14.1f, 14.1f)
                lineTo(12f, 21.5f)
                lineTo(9.9f, 14.1f)
                lineTo(2.5f, 12f)
                lineTo(9.9f, 9.9f)
                close()
            }
        }.build()
    }

    val DocText: ImageVector by lazy {
        ImageVector.Builder("DocText", 24.dp, 24.dp, 24f, 24f).apply {
            path(stroke = ink, strokeLineWidth = 1.7f, strokeLineCap = StrokeCap.Round, strokeLineJoin = StrokeJoin.Round) {
                moveTo(6f, 3.5f); lineTo(14.5f, 3.5f); lineTo(18.5f, 7.5f); lineTo(18.5f, 20.5f); lineTo(6f, 20.5f); close()
                moveTo(9f, 11.5f); lineTo(15.5f, 11.5f)
                moveTo(9f, 15f); lineTo(15.5f, 15f)
                moveTo(9f, 18f); lineTo(13f, 18f)
            }
        }.build()
    }
}
