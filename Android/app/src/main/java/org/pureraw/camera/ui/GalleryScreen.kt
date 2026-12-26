package org.pureraw.camera.ui

import android.graphics.Bitmap
import android.util.LruCache
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.grid.GridCells
import androidx.compose.foundation.lazy.grid.LazyVerticalGrid
import androidx.compose.foundation.lazy.grid.itemsIndexed
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import org.pureraw.camera.CaptureRecord
import org.pureraw.camera.decodeSampledBitmap
import java.io.File

internal object ThumbnailCache {
    private val cache = LruCache<String, Bitmap>(72)
    fun get(key: String): Bitmap? = cache.get(key)
    fun put(key: String, bmp: Bitmap) { cache.put(key, bmp) }
    fun clear() { cache.evictAll() }
}

@Composable
internal fun GalleryScreen(
    records: List<CaptureRecord>,
    onClose: () -> Unit,
    onOpenRecord: (Int) -> Unit,
    onShareJpegs: (List<File>) -> Unit,
    onExportDiagnosticZip: (List<File>) -> Unit,
    onDeleteFolders: (List<File>) -> Unit
) {
    val config = LocalConfiguration.current
    val columns = if (config.screenWidthDp > config.screenHeightDp) 5 else 3

    var selecting by remember { mutableStateOf(false) }
    var selectedIds by remember { mutableStateOf(setOf<String>()) }
    var confirmDelete by remember { mutableStateOf(false) }

    val selectedRecords = remember(records, selectedIds) {
        records.filter { it.id in selectedIds }
    }

    Column(
        modifier = Modifier
            .fillMaxSize()
            .background(Color.Black)
            .windowInsetsPadding(WindowInsets.safeDrawing)
    ) {
        // Navigation bar matching iOS GalleryView
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .height(50.dp)
                .padding(horizontal = 12.dp),
            verticalAlignment = Alignment.CenterVertically
        ) {
            Text(
                text = "Camera",
                fontSize = 15.sp,
                fontWeight = FontWeight.Medium,
                color = CameraStyle.Accent,
                modifier = Modifier
                    .clip(CircleShape)
                    .clickable { onClose() }
                    .padding(horizontal = 8.dp, vertical = 6.dp)
            )
            Text(
                text = "Library (${records.size})",
                fontSize = 16.sp,
                fontWeight = FontWeight.SemiBold,
                color = Color.White,
                textAlign = TextAlign.Center,
                modifier = Modifier.weight(1f)
            )
            if (records.isNotEmpty()) {
                Text(
                    text = if (selecting) "Done" else "Select",
                    fontSize = 15.sp,
                    fontWeight = FontWeight.Medium,
                    color = CameraStyle.Accent,
                    modifier = Modifier
                        .clip(CircleShape)
                        .clickable {
                            selecting = !selecting
                            if (!selecting) selectedIds = emptySet()
                        }
                        .padding(horizontal = 8.dp, vertical = 6.dp)
                )
            } else {
                Spacer(Modifier.width(56.dp))
            }
        }
        HorizontalDivider(thickness = 0.5.dp, color = CameraStyle.Hairline)

        if (records.isEmpty()) {
            Box(
                modifier = Modifier.weight(1f).fillMaxWidth(),
                contentAlignment = Alignment.Center
            ) {
                Column(
                    horizontalAlignment = Alignment.CenterHorizontally,
                    verticalArrangement = Arrangement.spacedBy(10.dp),
                    modifier = Modifier.padding(horizontal = 32.dp)
                ) {
                    Icon(
                        imageVector = PureRawIcons.PhotoStack,
                        contentDescription = null,
                        tint = Color.White.copy(alpha = 0.35f),
                        modifier = Modifier.size(44.dp)
                    )
                    Text(
                        text = "No PureRAW captures yet",
                        fontSize = 16.sp,
                        fontWeight = FontWeight.SemiBold,
                        color = Color.White
                    )
                    Text(
                        text = "Captured DNG and JPEG photographs appear here automatically.",
                        fontSize = 13.sp,
                        color = CameraStyle.SecondaryText,
                        textAlign = TextAlign.Center
                    )
                }
            }
        } else {
            LazyVerticalGrid(
                columns = GridCells.Fixed(columns),
                modifier = Modifier.weight(1f).fillMaxWidth(),
                contentPadding = PaddingValues(3.dp),
                horizontalArrangement = Arrangement.spacedBy(3.dp),
                verticalArrangement = Arrangement.spacedBy(3.dp)
            ) {
                itemsIndexed(records, key = { _, r -> r.id }) { index, rec ->
                    val isSelected = rec.id in selectedIds
                    GalleryTile(
                        record = rec,
                        isSelecting = selecting,
                        isSelected = isSelected,
                        onClick = {
                            if (selecting) {
                                selectedIds = if (isSelected) selectedIds - rec.id else selectedIds + rec.id
                            } else {
                                onOpenRecord(index)
                            }
                        }
                    )
                }
            }
        }

        if (selecting) {
            HorizontalDivider(thickness = 0.5.dp, color = CameraStyle.Hairline)
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .background(CameraStyle.Panel)
                    .padding(horizontal = 16.dp, vertical = 10.dp),
                horizontalArrangement = Arrangement.SpaceBetween,
                verticalAlignment = Alignment.CenterVertically
            ) {
                Row(horizontalArrangement = Arrangement.spacedBy(16.dp)) {
                    TextButton(
                        onClick = { onShareJpegs(selectedRecords.map { it.folder }) },
                        enabled = selectedRecords.isNotEmpty()
                    ) {
                        Icon(Icons.Default.Share, contentDescription = null, modifier = Modifier.size(16.dp))
                        Spacer(Modifier.width(5.dp))
                        Text("Export (${selectedRecords.size})")
                    }
                    TextButton(
                        onClick = { onExportDiagnosticZip(selectedRecords.map { it.folder }) },
                        enabled = selectedRecords.isNotEmpty()
                    ) {
                        Icon(PureRawIcons.ZipBox, contentDescription = null, modifier = Modifier.size(16.dp))
                        Spacer(Modifier.width(5.dp))
                        Text("ZIP (${selectedRecords.size})")
                    }
                }
                TextButton(
                    onClick = { confirmDelete = true },
                    enabled = selectedRecords.isNotEmpty(),
                    colors = ButtonDefaults.textButtonColors(contentColor = CameraStyle.SevereRed)
                ) {
                    Icon(Icons.Default.Delete, contentDescription = null, modifier = Modifier.size(16.dp))
                    Spacer(Modifier.width(4.dp))
                    Text("Delete (${selectedRecords.size})")
                }
            }
        }
    }

    if (confirmDelete) {
        AlertDialog(
            onDismissRequest = { confirmDelete = false },
            containerColor = CameraStyle.CardBg,
            titleContentColor = Color.White,
            textContentColor = CameraStyle.SecondaryText,
            title = { Text("Delete ${selectedRecords.size} local PureRAW capture(s)?") },
            text = { Text("Removes local originals and renders from PureRAW. Copies already saved to Pictures/PureRAW are preserved.") },
            confirmButton = {
                TextButton(
                    onClick = {
                        confirmDelete = false
                        val targets = selectedRecords.map { it.folder }
                        selectedIds = emptySet()
                        selecting = false
                        onDeleteFolders(targets)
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
private fun GalleryTile(
    record: CaptureRecord,
    isSelecting: Boolean,
    isSelected: Boolean,
    onClick: () -> Unit
) {
    val file = record.primaryImageFile
    val cacheKey = "${record.id}:${file?.name}:${file?.lastModified()}"
    var bitmap by remember(cacheKey) { mutableStateOf(ThumbnailCache.get(cacheKey)) }

    LaunchedEffect(cacheKey) {
        if (bitmap == null && file != null) {
            val loaded = withContext(Dispatchers.IO) { decodeSampledBitmap(file, 320) }
            if (loaded != null) {
                ThumbnailCache.put(cacheKey, loaded)
                bitmap = loaded
            }
        }
    }

    Box(
        modifier = Modifier
            .aspectRatio(1f)
            .clip(RoundedCornerShape(4.dp))
            .background(Color(0xFF1C1C1E))
            .then(
                if (isSelected) Modifier.border(2.dp, CameraStyle.Accent, RoundedCornerShape(4.dp))
                else Modifier
            )
            .clickable { onClick() }
    ) {
        val bmp = bitmap
        if (bmp != null) {
            val imgBmp = remember(bmp) { bmp.asImageBitmap() }
            Image(
                bitmap = imgBmp,
                contentDescription = record.lensLabel,
                contentScale = ContentScale.Crop,
                modifier = Modifier.fillMaxSize()
            )
        } else {
            Icon(
                imageVector = PureRawIcons.PhotoStack,
                contentDescription = null,
                tint = Color.White.copy(alpha = 0.35f),
                modifier = Modifier.align(Alignment.Center).size(24.dp)
            )
        }

        // Bottom-left badges: gold format pill + dark 4-char profile prefix pill (exact iOS GalleryTile)
        Row(
            modifier = Modifier
                .align(Alignment.BottomStart)
                .padding(4.dp),
            horizontalArrangement = Arrangement.spacedBy(4.dp),
            verticalAlignment = Alignment.CenterVertically
        ) {
            Text(
                text = record.badgeText,
                fontSize = 9.sp,
                fontWeight = FontWeight.Bold,
                color = Color.Black,
                modifier = Modifier
                    .clip(RoundedCornerShape(3.dp))
                    .background(CameraStyle.Accent)
                    .padding(horizontal = 5.dp, vertical = 1.dp)
            )
            record.profilePrefix?.let { prefix ->
                Text(
                    text = prefix,
                    fontSize = 9.sp,
                    fontWeight = FontWeight.SemiBold,
                    color = Color.White,
                    modifier = Modifier
                        .clip(RoundedCornerShape(3.dp))
                        .background(Color.Black.copy(alpha = 0.65f))
                        .padding(horizontal = 4.dp, vertical = 1.dp)
                )
            }
        }

        if (record.isPending) {
            Row(
                modifier = Modifier
                    .align(Alignment.TopStart)
                    .padding(4.dp)
                    .clip(RoundedCornerShape(4.dp))
                    .background(Color.Black.copy(alpha = 0.72f))
                    .padding(horizontal = 5.dp, vertical = 2.dp),
                horizontalArrangement = Arrangement.spacedBy(4.dp),
                verticalAlignment = Alignment.CenterVertically
            ) {
                CircularProgressIndicator(
                    modifier = Modifier.size(9.dp),
                    strokeWidth = 1.5.dp,
                    color = CameraStyle.Accent
                )
                Text(
                    text = "Developing",
                    fontSize = 8.sp,
                    fontWeight = FontWeight.SemiBold,
                    color = CameraStyle.Accent
                )
            }
        } else if (record.failedError != null) {
            Text(
                text = "RAW · Retry",
                fontSize = 8.sp,
                fontWeight = FontWeight.Bold,
                color = Color.White,
                modifier = Modifier
                    .align(Alignment.TopStart)
                    .padding(4.dp)
                    .clip(RoundedCornerShape(4.dp))
                    .background(CameraStyle.SevereRed.copy(alpha = 0.85f))
                    .padding(horizontal = 5.dp, vertical = 2.dp)
            )
        }

        if (isSelecting) {
            Icon(
                imageVector = if (isSelected) Icons.Default.CheckCircle else PureRawIcons.CircleOutline,
                contentDescription = null,
                tint = if (isSelected) CameraStyle.Accent else Color.White.copy(alpha = 0.8f),
                modifier = Modifier
                    .align(Alignment.TopEnd)
                    .padding(6.dp)
                    .size(20.dp)
            )
        }
    }
}
