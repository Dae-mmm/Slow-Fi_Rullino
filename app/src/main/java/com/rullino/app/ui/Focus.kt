package com.rullino.app.ui

import android.graphics.Bitmap
import android.graphics.Matrix
import android.os.SystemClock
import androidx.camera.core.ImageAnalysis
import androidx.camera.core.ImageProxy
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.asImageBitmap
import kotlin.math.abs
import kotlin.math.max

/**
 * Stato della messa a fuoco, condiviso tra ghiera, mirino e fotocamera.
 * - [manual]: fuoco manuale in diottrie (1/metri), null = AF della fotocamera.
 * - [turning]: si sta girando la ghiera → mirino ingrandito e bordi a fuoco colorati.
 * - [minDiopters]: il punto più vicino raggiungibile; 0 = il telefono non permette il fuoco manuale.
 */
class FocusControl {
    var manual by mutableStateOf<Float?>(null)
    var turning by mutableStateOf(false)
    var minDiopters by mutableFloatStateOf(0f)
    var peaking by mutableStateOf<ImageBitmap?>(null)
    var tapMark by mutableStateOf<Offset?>(null)
}

/**
 * Focus peaking, come sulle Sony: sull'anteprima rimpicciolita cerca i bordi più netti (dove il
 * contrasto tra pixel vicini è alto, cioè a fuoco) e li colora. Gira solo mentre si gira la ghiera,
 * su un thread suo, una decina di volte al secondo: il resto del tempo chiude l'immagine e basta.
 */
class PeakingAnalyzer(private val focus: FocusControl, private val post: (Runnable) -> Unit) : ImageAnalysis.Analyzer {
    private var last = 0L
    private var bytes = ByteArray(0)

    override fun analyze(image: ImageProxy) {
        try {
            if (!focus.turning) {
                if (focus.peaking != null) post { focus.peaking = null }
                return
            }
            val now = SystemClock.elapsedRealtime()
            if (now - last < 90) return
            last = now
            val plane = image.planes[0]
            val rs = plane.rowStride
            val w = image.width
            val h = image.height
            val buf = plane.buffer
            buf.rewind()
            if (bytes.size < buf.remaining()) bytes = ByteArray(buf.remaining())
            val n = buf.remaining()
            buf.get(bytes, 0, n)
            val step = 2
            val ow = w / step
            val oh = h / step
            val grad = IntArray(ow * oh)
            var sum = 0L
            for (y in 1 until oh - 1) {
                val row = y * step * rs
                for (x in 1 until ow - 1) {
                    val i = row + x * step
                    if (i + step * rs >= n) continue
                    val gx = (bytes[i + step].toInt() and 0xff) - (bytes[i - step].toInt() and 0xff)
                    val gy = (bytes[i + step * rs].toInt() and 0xff) - (bytes[i - step * rs].toInt() and 0xff)
                    val g = abs(gx) + abs(gy)
                    grad[y * ow + x] = g
                    sum += g
                }
            }
            // Soglia che segue la scena: solo i bordi molto più netti della media.
            val thr = max(48, (sum / (ow * oh).coerceAtLeast(1) * 5).toInt())
            val px = IntArray(ow * oh)
            for (i in px.indices) if (grad[i] > thr) px[i] = PEAK_COLOR
            var bmp = Bitmap.createBitmap(px, ow, oh, Bitmap.Config.ARGB_8888)
            val rot = image.imageInfo.rotationDegrees
            if (rot != 0) bmp = Bitmap.createBitmap(bmp, 0, 0, ow, oh, Matrix().apply { postRotate(rot.toFloat()) }, false)
            val img = bmp.asImageBitmap()
            post { if (focus.turning) focus.peaking = img }
        } catch (_: Throwable) {
        } finally {
            image.close()
        }
    }

    companion object { const val PEAK_COLOR = 0xFFFF5A2E.toInt() }
}
