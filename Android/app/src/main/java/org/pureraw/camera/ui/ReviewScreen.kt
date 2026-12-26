package org.pureraw.camera.ui

import android.graphics.Bitmap
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.slideInVertically
import androidx.compose.animation.slideOutVertically
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.gestures.calculateCentroid
import androidx.compose.foundation.gestures.calculatePan
import androidx.compose.foundation.gestures.calculateZoom
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.pager.HorizontalPager
import androidx.compose.foundation.pager.rememberPagerState
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.KeyboardArrowLeft
import androidx.compose.material.icons.filled.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.layout.onSizeChanged
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.IntSize
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import org.pureraw.camera.*
import java.io.File
import kotlin.math.roundToInt

private enum class ReviewMode(val label: String) {
    JPEG("JPEG"), RAW("RAW")
}

@OptIn(ExperimentalMaterial3Api::class, ExperimentalLayoutApi::class)
@Composable
internal fun ReviewScreen(
    records: List<CaptureRecord>,
    initialIndex: Int,
    currentProfileIndex: Int,
    currentTextureIndex: Int,
    offlineBusy: Boolean,
    onBack: () -> Unit,
    onShareJpeg: (File, File?) -> Unit,
    onShareDng: (File, Boolean) -> Unit,
    onShareFusedDng: (File) -> Unit,
    onExportDiagnosticZip: (File) -> Unit,
    onRenderRawPreview: (CaptureRecord, () -> Unit) -> Unit,
    onDevelopVariants: (CaptureRecord, List<Int>, Float, Int, Boolean, (File?) -> Unit) -> Unit,
    onDeleteRecord: (CaptureRecord) -> Unit
) {
    if (records.isEmpty()) {
        LaunchedEffect(Unit) { onBack() }
        return
    }
    val safeInitial = initialIndex.coerceIn(0, records.lastIndex)
    val pagerState = rememberPagerState(initialPage = safeInitial, pageCount = { records.size })
    val record = records[pagerState.currentPage.coerceIn(0, records.lastIndex)]

    var showMetadata by remember { mutableStateOf(true) }
    var zoomed by remember(pagerState.currentPage) { mutableStateOf(false) }
    var mode by remember(record.id, record.hasJpeg) { mutableStateOf(if (record.hasJpeg || record.hasProvisional) ReviewMode.JPEG else ReviewMode.RAW) }
    var selectedVariantFile by remember(record.id) { mutableStateOf<File?>(null) }
    var variantRefreshTick by remember(record.id) { mutableIntStateOf(0) }

    var showJsonSheet by remember { mutableStateOf(false) }
    var showDevelopSheet by remember { mutableStateOf(false) }
    var confirmDelete by remember { mutableStateOf(false) }

    val extraVariants = remember(record.id, variantRefreshTick) {
        record.folder.listFiles().orEmpty()
            .filter { it.extension == "jpg" && it.name != "PureRAW.jpg" && it.name != "preview.jpg" && it.name != "provisional.jpg" }
            .sortedByDescending { it.lastModified() }
    }

    val displayedFile: File? = remember(record.id, record.hasJpeg, record.hasProvisional, mode, selectedVariantFile, variantRefreshTick) {
        when {
            selectedVariantFile != null && selectedVariantFile!!.isFile -> selectedVariantFile
            mode == ReviewMode.JPEG && record.jpegFile != null -> record.jpegFile
            mode == ReviewMode.JPEG && record.provisionalFile != null -> record.provisionalFile
            mode == ReviewMode.RAW && record.previewFile != null -> record.previewFile
            else -> record.primaryImageFile
        }
    }

    val previewKindLabel = remember(record.id, record.hasJpeg, record.isPending, mode, selectedVariantFile) {
        when {
            selectedVariantFile != null -> selectedVariantFile!!.nameWithoutExtension.replace('_', ' ')
            record.isPending && !record.hasJpeg -> "Provisional preview · Developing…"
            record.failedError != null && !record.hasJpeg -> "Development failed · RAW preserved"
            mode == ReviewMode.RAW -> "Flat RAW · neutral sRGB"
            record.profileName != null -> "Rendered JPEG · ${record.profileName}"
            else -> "Rendered JPEG"
        }
    }

    // Trigger on-demand RAW contact preview generation when user taps RAW and preview.jpg doesn't exist yet.
    LaunchedEffect(record.id, mode) {
        if (mode == ReviewMode.RAW && record.hasDng && !File(record.folder, "preview.jpg").isFile && !offlineBusy) {
            onRenderRawPreview(record) { variantRefreshTick++ }
        }
    }

    Box(
        modifier = Modifier
            .fillMaxSize()
            .background(Color.Black)
            .windowInsetsPadding(WindowInsets.safeDrawing)
    ) {
        // Swipeable full-bleed photo pager (pauses paging while zoomed so panning never conflicts!)
        HorizontalPager(
            state = pagerState,
            userScrollEnabled = !zoomed,
            modifier = Modifier.fillMaxSize()
        ) { page ->
            val pageRec = records[page]
            val targetFile = if (page == pagerState.currentPage) displayedFile else pageRec.primaryImageFile
            ZoomablePhotoPage(
                file = targetFile,
                onZoomStateChanged = { isZ ->
                    if (page == pagerState.currentPage) zoomed = isZ
                },
                onSingleTap = { showMetadata = !showMetadata }
            )
        }

        // Top floating overlay bar matching iOS CaptureReviewView
        Column(
            modifier = Modifier
                .align(Alignment.TopCenter)
                .fillMaxWidth()
                .padding(horizontal = 14.dp, vertical = 10.dp),
            horizontalAlignment = Alignment.CenterHorizontally,
            verticalArrangement = Arrangement.spacedBy(6.dp)
        ) {
            Row(
                modifier = Modifier.fillMaxWidth(),
                verticalAlignment = Alignment.CenterVertically
            ) {
                Row(
                    modifier = Modifier
                        .clip(CircleShape)
                        .background(Color.Black.copy(alpha = 0.68f))
                        .clickable { onBack() }
                        .padding(horizontal = 10.dp, vertical = 7.dp),
                    verticalAlignment = Alignment.CenterVertically
                ) {
                    Icon(
                        imageVector = Icons.AutoMirrored.Filled.KeyboardArrowLeft,
                        contentDescription = "Back",
                        tint = Color.White,
                        modifier = Modifier.size(18.dp)
                    )
                    Text("Back", fontSize = 13.sp, fontWeight = FontWeight.SemiBold, color = Color.White)
                }

                Spacer(Modifier.weight(1f))

                if (record.hasBoth) {
                    Row(
                        modifier = Modifier
                            .clip(CircleShape)
                            .background(Color.Black.copy(alpha = 0.68f))
                            .padding(2.dp),
                        horizontalArrangement = Arrangement.spacedBy(2.dp)
                    ) {
                        for (m in ReviewMode.entries) {
                            val active = selectedVariantFile == null && mode == m
                            Box(
                                modifier = Modifier
                                    .clip(CircleShape)
                                    .background(if (active) CameraStyle.Accent else Color.Transparent)
                                    .clickable {
                                        selectedVariantFile = null
                                        mode = m
                                    }
                                    .padding(horizontal = 10.dp, vertical = 5.dp)
                            ) {
                                Text(
                                    text = m.label,
                                    fontSize = 11.sp,
                                    fontWeight = FontWeight.Bold,
                                    color = if (active) Color.Black else Color.White.copy(alpha = 0.80f)
                                )
                            }
                        }
                    }
                } else {
                    Text(
                        text = previewKindLabel,
                        fontSize = 11.sp,
                        fontWeight = FontWeight.SemiBold,
                        color = CameraStyle.Accent,
                        modifier = Modifier
                            .clip(CircleShape)
                            .background(Color.Black.copy(alpha = 0.68f))
                            .padding(horizontal = 10.dp, vertical = 5.dp)
                    )
                }

                Spacer(Modifier.weight(1f))

                Box(
                    modifier = Modifier
                        .size(34.dp)
                        .clip(CircleShape)
                        .background(Color.Black.copy(alpha = 0.68f))
                        .clickable { showMetadata = !showMetadata },
                    contentAlignment = Alignment.Center
                ) {
                    Icon(
                        imageVector = if (showMetadata) Icons.Default.Info else Icons.Default.Info,
                        contentDescription = "Toggle metadata",
                        tint = if (showMetadata) CameraStyle.Accent else Color.White,
                        modifier = Modifier.size(20.dp)
                    )
                }
            }

            if (record.isPending && !record.hasJpeg) {
                Row(
                    modifier = Modifier
                        .clip(CircleShape)
                        .background(Color.Black.copy(alpha = 0.72f))
                        .padding(horizontal = 12.dp, vertical = 4.dp),
                    horizontalArrangement = Arrangement.spacedBy(6.dp),
                    verticalAlignment = Alignment.CenterVertically
                ) {
                    CircularProgressIndicator(
                        modifier = Modifier.size(11.dp),
                        strokeWidth = 1.6.dp,
                        color = CameraStyle.Accent
                    )
                    Text(
                        text = "Developing computational RAW…",
                        fontSize = 11.sp,
                        fontWeight = FontWeight.SemiBold,
                        color = CameraStyle.Accent
                    )
                }
            } else if (record.hasBoth || selectedVariantFile != null) {
                Text(
                    text = previewKindLabel,
                    fontSize = 11.sp,
                    fontWeight = FontWeight.SemiBold,
                    color = CameraStyle.Accent,
                    modifier = Modifier
                        .clip(CircleShape)
                        .background(Color.Black.copy(alpha = 0.65f))
                        .padding(horizontal = 10.dp, vertical = 3.dp)
                )
            }

            if (extraVariants.isNotEmpty()) {
                Row(
                    modifier = Modifier.horizontalScroll(rememberScrollState()),
                    horizontalArrangement = Arrangement.spacedBy(6.dp)
                ) {
                    extraVariants.forEach { file ->
                        val active = selectedVariantFile == file
                        Text(
                            text = file.nameWithoutExtension.replace('_', ' '),
                            fontSize = 10.sp,
                            fontWeight = FontWeight.SemiBold,
                            color = if (active) Color.Black else Color.White.copy(alpha = 0.85f),
                            modifier = Modifier
                                .clip(CircleShape)
                                .background(if (active) CameraStyle.Accent else Color.Black.copy(alpha = 0.68f))
                                .clickable { selectedVariantFile = if (active) null else file }
                                .padding(horizontal = 9.dp, vertical = 4.dp)
                        )
                    }
                }
            }
        }

        // Animated bottom metadata & action drawer matching iOS CaptureReviewView
        AnimatedVisibility(
            visible = showMetadata,
            enter = slideInVertically(initialOffsetY = { it }) + fadeIn(),
            exit = slideOutVertically(targetOffsetY = { it }) + fadeOut(),
            modifier = Modifier.align(Alignment.BottomCenter)
        ) {
            Column(
                modifier = Modifier
                    .fillMaxWidth()
                    .background(CameraStyle.DrawerBg)
            ) {
                HorizontalDivider(thickness = 0.5.dp, color = CameraStyle.Hairline)
                Column(
                    modifier = Modifier
                        .fillMaxWidth()
                        .padding(14.dp),
                    verticalArrangement = Arrangement.spacedBy(10.dp)
                ) {
                    Row(
                        modifier = Modifier.fillMaxWidth(),
                        horizontalArrangement = Arrangement.spacedBy(14.dp)
                    ) {
                        MetaCell("LENS", record.lensLabel, Modifier.weight(1.4f))
                        MetaCell("ISO", record.iso?.toString() ?: "—", Modifier.weight(0.7f))
                        MetaCell("SHUTTER", ShutterSpeedScale.formatNanos(record.exposureNs), Modifier.weight(0.9f))
                        MetaCell("WB", record.kelvin?.let { "${it}K" } ?: "—", Modifier.weight(0.8f))
                    }

                    Row(
                        modifier = Modifier.fillMaxWidth(),
                        horizontalArrangement = Arrangement.spacedBy(14.dp)
                    ) {
                        MetaCell("FORMAT", record.formatLabel, Modifier.weight(1f))
                        MetaCell("ENGINE", record.engineLabel ?: "—", Modifier.weight(1.1f))
                        MetaCell("PROFILE", record.profileName ?: "—", Modifier.weight(1.2f))
                        MetaCell("RENDER", record.renderMs?.let { "$it ms" } ?: "—", Modifier.weight(0.8f))
                    }

                    FlowRow(
                        modifier = Modifier.fillMaxWidth(),
                        horizontalArrangement = Arrangement.spacedBy(6.dp),
                        verticalArrangement = Arrangement.spacedBy(8.dp)
                    ) {
                        if (record.hasDng && !record.imported) {
                            ActionCapsule("Orig DNG", Icons.Default.Share) { onShareDng(record.folder, false) }
                            ActionCapsule("Flat DNG", Icons.Default.Share) { onShareDng(record.folder, true) }
                        }
                        if (record.hasFusedDng) {
                            ActionCapsule("Fused DNG", Icons.Default.Share) { onShareFusedDng(record.folder) }
                        }
                        if (record.hasDevelopSource) {
                            ActionCapsule("Develop", PureRawIcons.DevelopSpark, enabled = !offlineBusy) {
                                showDevelopSheet = true
                            }
                        }
                        if (displayedFile != null) {
                            ActionCapsule("JPEG", Icons.Default.Share, highlighted = true) {
                                onShareJpeg(record.folder, displayedFile)
                            }
                        }
                        ActionCapsule("JSON", PureRawIcons.DocText) { showJsonSheet = true }
                        ActionCapsule("ZIP", PureRawIcons.ZipBox) { onExportDiagnosticZip(record.folder) }
                        Box(
                            modifier = Modifier
                                .size(32.dp)
                                .clip(CircleShape)
                                .background(CameraStyle.SubtleWhite08)
                                .clickable { confirmDelete = true },
                            contentAlignment = Alignment.Center
                        ) {
                            Icon(
                                imageVector = Icons.Default.Delete,
                                contentDescription = "Delete local capture",
                                tint = CameraStyle.SevereRed,
                                modifier = Modifier.size(18.dp)
                            )
                        }
                    }
                }
            }
        }
    }

    if (showJsonSheet) {
        val jsonText = remember(record.id, variantRefreshTick) {
            record.folder.listFiles().orEmpty()
                .filter { it.extension == "json" && it.name != "capabilities.json" }
                .sortedBy { it.name }
                .joinToString("\n\n") { "── ${it.name} ──\n${it.readText()}" }
                .ifBlank { "No JSON diagnostics available for this capture." }
        }
        ModalBottomSheet(
            onDismissRequest = { showJsonSheet = false },
            containerColor = CameraStyle.SheetBg,
            contentColor = Color.White
        ) {
            Column(modifier = Modifier.fillMaxWidth().padding(bottom = 24.dp)) {
                SheetTopBar(title = "Diagnostics JSON", onDone = { showJsonSheet = false })
                Text(
                    text = jsonText,
                    style = CameraStyle.MonoDigit.copy(fontSize = 11.sp, lineHeight = 16.sp, color = Color.White.copy(alpha = 0.85f)),
                    modifier = Modifier
                        .fillMaxWidth()
                        .heightIn(max = 520.dp)
                        .verticalScroll(rememberScrollState())
                        .padding(16.dp)
                )
            }
        }
    }

    if (showDevelopSheet) {
        OfflineDevelopSheet(
            initialProfileIndex = currentProfileIndex,
            initialTextureIndex = currentTextureIndex,
            hasFusedDng = record.hasFusedDng,
            hasSingleDng = record.hasDng,
            busy = offlineBusy,
            onDevelop = { indices, trimEv, textureIdx, useFused ->
                showDevelopSheet = false
                onDevelopVariants(record, indices, trimEv, textureIdx, useFused) { newest ->
                    variantRefreshTick++
                    if (newest != null) selectedVariantFile = newest
                }
            },
            onDismiss = { showDevelopSheet = false }
        )
    }

    if (confirmDelete) {
        AlertDialog(
            onDismissRequest = { confirmDelete = false },
            containerColor = CameraStyle.CardBg,
            titleContentColor = Color.White,
            textContentColor = CameraStyle.SecondaryText,
            title = { Text("Delete this local PureRAW capture?") },
            text = { Text("Removes local originals and renders from PureRAW. Copies already saved to Pictures/PureRAW are untouched.") },
            confirmButton = {
                TextButton(
                    onClick = {
                        confirmDelete = false
                        onDeleteRecord(record)
                    },
                    colors = ButtonDefaults.textButtonColors(contentColor = CameraStyle.SevereRed)
                ) { Text("Delete") }
            },
            dismissButton = {
                TextButton(onClick = { confirmDelete = false }) { Text("Cancel", color = Color.White) }
            }
        )
    }
}

@Composable
private fun ZoomablePhotoPage(
    file: File?,
    onZoomStateChanged: (Boolean) -> Unit,
    onSingleTap: () -> Unit
) {
    var bitmap by remember(file?.path, file?.lastModified()) { mutableStateOf<Bitmap?>(null) }
    var scale by remember(file?.path) { mutableFloatStateOf(1f) }
    var offset by remember(file?.path) { mutableStateOf(Offset.Zero) }
    var boxSize by remember { mutableStateOf(IntSize.Zero) }

    LaunchedEffect(file?.path, file?.lastModified()) {
        bitmap = if (file != null) withContext(Dispatchers.IO) { decodeSampledBitmap(file, 2400) } else null
    }

    fun clampOffset(raw: Offset, s: Float): Offset {
        if (s <= 1.01f || boxSize.width <= 0 || boxSize.height <= 0) return Offset.Zero
        val maxX = boxSize.width * (s - 1f) / 2f
        val maxY = boxSize.height * (s - 1f) / 2f
        return Offset(raw.x.coerceIn(-maxX, maxX), raw.y.coerceIn(-maxY, maxY))
    }

    LaunchedEffect(scale) {
        onZoomStateChanged(scale > 1.02f)
    }

    Box(
        modifier = Modifier
            .fillMaxSize()
            .onSizeChanged { boxSize = it }
            .pointerInput(file?.path) {
                detectTapGestures(
                    onTap = { onSingleTap() },
                    onDoubleTap = { tap ->
                        if (scale > 1.05f) {
                            scale = 1f
                            offset = Offset.Zero
                        } else {
                            val target = 2.5f
                            val cx = boxSize.width / 2f
                            val cy = boxSize.height / 2f
                            scale = target
                            offset = clampOffset(Offset((cx - tap.x) * (target - 1f), (cy - tap.y) * (target - 1f)), target)
                        }
                    }
                )
            }
            .pointerInput(file?.path) {
                awaitEachGesture {
                    awaitFirstDown(requireUnconsumed = false)
                    do {
                        val event = awaitPointerEvent()
                        val zoomChange = event.calculateZoom()
                        val panChange = event.calculatePan()
                        val multiTouch = event.changes.count { it.pressed } >= 2
                        if (multiTouch || scale > 1.02f) {
                            val newScale = (scale * zoomChange).coerceIn(1f, 5f)
                            val centroid = event.calculateCentroid(useCurrent = true)
                            val cx = boxSize.width / 2f
                            val cy = boxSize.height / 2f
                            val zoomShift = if (zoomChange != 1f && centroid != Offset.Unspecified) {
                                Offset((cx - centroid.x) * (newScale / scale - 1f), (cy - centroid.y) * (newScale / scale - 1f))
                            } else Offset.Zero
                            scale = newScale
                            offset = if (newScale <= 1.02f) Offset.Zero else clampOffset(offset + panChange + zoomShift, newScale)
                            event.changes.forEach { it.consume() }
                        }
                    } while (event.changes.any { it.pressed })
                    if (scale <= 1.03f) {
                        scale = 1f
                        offset = Offset.Zero
                    }
                }
            },
        contentAlignment = Alignment.Center
    ) {
        val bmp = bitmap
        if (bmp != null) {
            val imgBmp = remember(bmp) { bmp.asImageBitmap() }
            Image(
                bitmap = imgBmp,
                contentDescription = "Captured photograph",
                contentScale = ContentScale.Fit,
                modifier = Modifier
                    .fillMaxSize()
                    .graphicsLayer {
                        scaleX = scale
                        scaleY = scale
                        translationX = offset.x
                        translationY = offset.y
                    }
            )
        } else {
            CircularProgressIndicator(color = CameraStyle.Accent, strokeWidth = 2.dp)
        }
    }
}

@Composable
private fun MetaCell(title: String, value: String, modifier: Modifier = Modifier) {
    Column(modifier = modifier, verticalArrangement = Arrangement.spacedBy(2.dp)) {
        Text(
            text = title,
            fontSize = 9.sp,
            fontWeight = FontWeight.Bold,
            color = CameraStyle.TertiaryText
        )
        Text(
            text = value,
            style = CameraStyle.MonoDigit.copy(
                fontSize = 11.sp,
                fontWeight = FontWeight.SemiBold,
                color = Color.White
            ),
            maxLines = 1,
            overflow = TextOverflow.Ellipsis
        )
    }
}

@Composable
private fun ActionCapsule(
    label: String,
    icon: androidx.compose.ui.graphics.vector.ImageVector,
    highlighted: Boolean = false,
    enabled: Boolean = true,
    onClick: () -> Unit
) {
    Row(
        modifier = Modifier
            .clip(CircleShape)
            .background(if (highlighted) CameraStyle.Accent else Color.White.copy(alpha = 0.12f))
            .clickable(enabled = enabled) { onClick() }
            .padding(horizontal = 9.dp, vertical = 6.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(4.dp)
    ) {
        Icon(
            imageVector = icon,
            contentDescription = null,
            tint = if (highlighted) Color.Black else Color.White,
            modifier = Modifier.size(14.dp)
        )
        Text(
            text = label,
            fontSize = 12.sp,
            fontWeight = FontWeight.SemiBold,
            maxLines = 1,
            softWrap = false,
            color = if (highlighted) Color.Black else Color.White
        )
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun OfflineDevelopSheet(
    initialProfileIndex: Int,
    initialTextureIndex: Int,
    hasFusedDng: Boolean,
    hasSingleDng: Boolean,
    busy: Boolean,
    onDevelop: (List<Int>, Float, Int, Boolean) -> Unit,
    onDismiss: () -> Unit
) {
    var trimSteps by remember { mutableIntStateOf(0) }
    var textureIdx by remember { mutableIntStateOf(initialTextureIndex) }
    var useFused by remember(hasFusedDng, hasSingleDng) { mutableStateOf(hasFusedDng) }

    ModalBottomSheet(
        onDismissRequest = onDismiss,
        containerColor = CameraStyle.SheetBg,
        contentColor = Color.White
    ) {
        Column(
            modifier = Modifier
                .fillMaxWidth()
                .verticalScroll(rememberScrollState())
                .padding(bottom = 28.dp)
        ) {
            SheetTopBar(title = "Offline Develop Lab", onDone = onDismiss)

            SectionHeader("Development Parameters")
            SectionCard {
                if (hasFusedDng && hasSingleDng) {
                    SettingValueRow(
                        title = "Source DNG",
                        value = if (useFused) "Fused Linear DNG" else "Single-Frame RAW",
                        accentValue = useFused,
                        showChevron = false
                    )
                    SegmentedRow(
                        options = listOf("Fused DNG", "Single RAW"),
                        selectedIndex = if (useFused) 0 else 1,
                        onSelect = { useFused = (it == 0) }
                    )
                    SectionDivider()
                } else if (hasFusedDng) {
                    SettingValueRow(
                        title = "Source DNG",
                        value = "Fused Linear DNG",
                        accentValue = true,
                        showChevron = false
                    )
                    SectionDivider()
                }
                SettingValueRow(title = "Texture & Noise", value = textures[textureIdx], showChevron = false)
                SegmentedRow(
                    options = listOf("Organic", "Unfiltered", "Low-Light"),
                    selectedIndex = textureIdx,
                    onSelect = { textureIdx = it }
                )
                SectionDivider()
                SettingSliderRow(
                    title = "Exposure trim",
                    valueText = "%+.2f EV".format(trimSteps / 20f),
                    value = trimSteps.toFloat(),
                    valueRange = -40f..40f,
                    onValueChange = { trimSteps = it.roundToInt() }
                )
            }
            SectionFooter(
                if (useFused) "Re-renders from the computationally fused LinearRaw DNG (preserving multi-frame SNR, HDR headroom & exposure normalization) without modifying the capture."
                else "Re-renders from the single-frame reference Bayer DNG without modifying the source capture."
            )

            SectionHeader("Batch Compare")
            SectionCard {
                SettingActionRow("G6 Natural · G6 Classic · G5A Natural", enabled = !busy) {
                    val picks = listOf("G6 Natural", "G6 Classic", "G5A Natural")
                        .mapNotNull { name -> looks.indexOfFirst { it.displayName == name }.takeIf { it >= 0 } }
                    onDevelop(picks, trimSteps / 20f, textureIdx, useFused)
                }
                SectionDivider()
                SettingActionRow("G6 Natural · G5 Street · G5A Authentic", enabled = !busy) {
                    val picks = listOf("G6 Natural", "G5 Street", "G5A Authentic")
                        .mapNotNull { name -> looks.indexOfFirst { it.displayName == name }.takeIf { it >= 0 } }
                    onDevelop(picks, trimSteps / 20f, textureIdx, useFused)
                }
                SectionDivider()
                SettingActionRow("All 3 G4 Profiles", enabled = !busy) {
                    val picks = looks.indices.filter { looks[it].family == "G4" }
                    onDevelop(picks, trimSteps / 20f, textureIdx, useFused)
                }
            }

            SectionHeader("Single Profile")
            SectionCard {
                looks.forEachIndexed { idx, look ->
                    SettingValueRow(
                        title = look.displayName,
                        value = if (idx == initialProfileIndex) "Active" else look.family,
                        accentValue = idx == initialProfileIndex,
                        enabled = !busy,
                        onClick = { onDevelop(listOf(idx), trimSteps / 20f, textureIdx, useFused) }
                    )
                    if (idx < looks.lastIndex) SectionDivider()
                }
            }
        }
    }
}
