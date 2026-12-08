package com.levi.pocketdj.ui

import androidx.compose.foundation.gestures.detectDragGestures
import androidx.compose.foundation.gestures.detectHorizontalDragGestures
import androidx.compose.runtime.getValue
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.ui.Modifier
import androidx.compose.ui.composed
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.layout.onSizeChanged
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.runtime.remember
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import com.levi.pocketdj.mix.model.ScratchModel

/** How a drag becomes audio seconds. */
sealed interface ScratchMapping {
    /** Waveform: 120 dp horizontal = 1 s, right = forward. */
    data object Waveform : ScratchMapping
    /** Platter: the angle swept about the centre ([cx], [cy] fractions of the box), one revolution = [secondsPerRev]. */
    data class Platter(val cx: Float, val cy: Float, val secondsPerRev: () -> Double) : ScratchMapping
}

/**
 * SCRATCH FX gesture (the Android twin of iOS `ScratchGestureModifier`). Inert (no pointer handling at all, so a tap /
 * long-press / scroll behaves exactly as before) unless [enabled].
 *
 * [onBegin] returns false to decline (the rest of the drag is then ignored). [onDelta] gets the TOTAL audio displacement
 * since touch-down. [onEnd] fires once on lift OR cancel.
 */
fun Modifier.scratchGesture(
    enabled: Boolean,
    mapping: ScratchMapping,
    onBegin: () -> Boolean,
    onDelta: (Double) -> Unit,
    onEnd: () -> Unit,
): Modifier = if (!enabled) this else composed2(mapping, onBegin, onDelta, onEnd)

@androidx.compose.runtime.Composable
private fun rememberDensityDp(): Float = LocalDensity.current.density

private fun Modifier.composed2(
    mapping: ScratchMapping,
    onBegin: () -> Boolean,
    onDelta: (Double) -> Unit,
    onEnd: () -> Unit,
): Modifier = composed {
    val density = rememberDensityDp()
    val begin by rememberUpdatedState(onBegin)
    val delta by rememberUpdatedState(onDelta)
    val end by rememberUpdatedState(onEnd)
    val map by rememberUpdatedState(mapping)
    var size by remember { mutableStateOf(androidx.compose.ui.unit.IntSize.Zero) }
    this
        .onSizeChanged { size = it }
        .pointerInput(mapping is ScratchMapping.Waveform) {
            var accepted = false
            var last = Offset.Zero
            var start = Offset.Zero
            var acc = 0.0
            fun finish() { if (accepted) { accepted = false; end() } }
            fun onStart(p: Offset) { accepted = begin(); acc = 0.0; last = p; start = p }
            fun onMove(change: androidx.compose.ui.input.pointer.PointerInputChange) {
                if (!accepted) return
                val p = change.position
                when (val m = map) {
                    is ScratchMapping.Waveform -> acc = ScratchModel.waveformDelta(((p.x - start.x) / density).toDouble())
                    is ScratchMapping.Platter -> {
                        val c = Offset(size.width * m.cx, size.height * m.cy)
                        acc += ScratchModel.platterDelta(last.x.toDouble(), last.y.toDouble(), p.x.toDouble(), p.y.toDouble(), c.x.toDouble(), c.y.toDouble(), m.secondsPerRev())
                    }
                }
                last = p
                delta(acc)
                change.consume()
            }
            if (map is ScratchMapping.Waveform) {
                // Horizontal only: a vertical drag that starts on a deck waveform stays a scroll (it neither claims the touch nor
                // parks the deck).
                detectHorizontalDragGestures(
                    onDragStart = { onStart(it) },
                    onHorizontalDrag = { change, _ -> onMove(change) },
                    onDragEnd = { finish() },
                    onDragCancel = { finish() },
                )
            } else {
                detectDragGestures(
                    onDragStart = { onStart(it) },
                    onDrag = { change, _ -> onMove(change) },
                    onDragEnd = { finish() },
                    onDragCancel = { finish() },
                )
            }
        }
}
