package com.levi.pocketdj.mix.engine

import com.levi.pocketdj.audio.core.ScratchKernel
import com.levi.pocketdj.audio.core.ScratchVoice
import com.levi.pocketdj.mix.model.ScratchModel

/** What a scratch needs from the deck / Now Playing engine it drives (everything on the MAIN thread unless noted). */
interface ScratchHost {
    val scratchVoice: ScratchVoice
    /** Why this deck can't be scratched right now (null = it can). Declines are logged by the controller. */
    fun scratchDecline(): String?
    /** The audible playhead (song seconds). */
    fun scratchPlayhead(): Double
    fun scratchSongLength(): Double
    /** Play intent: true = the deck was playing when the finger went down. */
    fun scratchWasPlaying(): Boolean
    /** Is the output sink pulling blocks (a quiesce waits for a render pass only then). */
    fun scratchRendering(): Boolean
    /** Make sure the sink runs so the scratch can sound (a paused, idle engine is parked). */
    fun scratchEnsureRendering()
    /** BLOCKING, OFF the main thread: decode the +-12 s window around [centerSec] into the (quiesced) voice. Null = nothing usable. */
    fun scratchFill(centerSec: Double): ScratchVoice.Fill?
    /** Silence + park the normal voices (main + stems), keeping the transport's play intent. */
    fun scratchPark()
    /** Reposition the normal voices at [sec], PAUSED (a hard cancel / a paused release). Light: no gesture side effects. */
    fun scratchReposition(sec: Double)
    /** A PAUSED deck's release parks at [sec] with the ordinary seek side effects (recorded .seek, loop re-anchor). Default: light reposition. */
    fun scratchSettle(sec: Double) = scratchReposition(sec)
    /**
     * The release: reposition the normal voices at [sec] with the ordinary seek side effects and START them on the input clock
     * [leadSeconds] from now, at voice gain 0 (the controller crosses them in).
     */
    fun scratchLand(sec: Double, leadSeconds: Double)
    /** Normal-voice gain (0..1) for the release cross. */
    fun scratchSetGain(g: Float)
    /** Are the normal voices producing audio yet (the cross waits for it)? */
    fun scratchVoicesReady(): Boolean
    /** The deck's effective tempo: the release spins back to it and the landing is predicted at it (1.0 unless tempo-synced). */
    fun scratchRate(): Double = 1.0
    /** Stretcher delay (seconds) between a voice's frame counter and the speaker. */
    fun scratchLagSeconds(): Double
    /** The platter / waveform may follow the head; also the UI's "scratching" flag. */
    fun scratchChanged(active: Boolean)
    fun scratchLog(line: String)
}

/**
 * The SCRATCH gesture's state machine, shared by the Mix decks and the Now Playing DSP (the iOS twins are
 * `MixEngine.beginScratch` / `NowPlayingDSP.beginScratch`). docs/design/scratch-fx.md.
 *
 *   touch-down  ->  decode a +-12 s window off-thread (the deck keeps sounding)  ->  park the voices, arm the scratch voice
 *   drag        ->  target = anchor + finger displacement; the render thread chases it
 *   lift        ->  120 ms spin-up to 1x -> land the normal voices where the scratch will be -> 30 ms cross -> retire the scratch
 *                   (a deck that was paused fades out and stays parked at the head)
 */
class ScratchController(
    private val host: ScratchHost,
    /** Run [work] off the main thread, then deliver its result on main. */
    private val offload: (work: () -> ScratchVoice.Fill?, commit: (ScratchVoice.Fill?) -> Unit) -> Unit,
    /** One-shot timer on the main thread. */
    private val after: (ms: Long, block: () -> Unit) -> AutoCloseable,
    private val clockSeconds: () -> Double = { System.nanoTime() / 1e9 },
) {
    private val model = ScratchModel()
    private var gen = 0
    private var wasPlaying = false
    private var live = false
    private var timer: AutoCloseable? = null
    private var origin = 0.0
    private var finalDisplacement = 0.0
    private var window: ClosedFloatingPointRange<Double>? = null

    /** A gesture is in progress (touch-down until the voices are back). */
    var isScratching = false; private set
    /** The scratch voice owns the audio: the playhead is its head. */
    val isLive: Boolean get() = live
    /** The head (song seconds) while live, else null. */
    val head: Double? get() = if (live) host.scratchVoice.head else null
    var lastDecline: String? = null; private set

    /** Audio seconds the platter should show rotated by: the FINGER while down, the final head position after. */
    val displacement: Double get() = if (live && model.phase != ScratchModel.Phase.RELEASING) model.target - origin else finalDisplacement

    fun phaseAt(now: Double = clockSeconds()): ScratchModel.Phase = model.phaseAt(now)

    fun begin(): Boolean {
        lastDecline = null
        if (isScratching) return takeOverRelease()
        host.scratchDecline()?.let { lastDecline = it; host.scratchLog("declined $it"); return false }
        host.scratchEnsureRendering()
        isScratching = true
        wasPlaying = host.scratchWasPlaying()
        val g = ++gen
        val p = host.scratchPlayhead()
        model.begin(p, 0.0..host.scratchSongLength(), clockSeconds())
        host.scratchChanged(true)
        offload({
            host.scratchVoice.quiesce(host.scratchRendering())
            host.scratchFill(p)
        }) { fill ->
            if (g != gen || !isScratching) return@offload
            if (fill == null) { host.scratchLog("declined decode-failed"); lastDecline = "decode-failed"; abort(); return@offload }
            arm(fill)
        }
        return true
    }

    /**
     * "Lift and re-touch to scratch more": a touch that lands while the previous release is still running (spin-up, the land
     * wait, the cross) takes the record back. The window is still decoded and the scratch voice still armed, so the grab is
     * instant: cancel the release, re-park whatever the release already started, and chase the finger from the current head.
     * Near a window edge the old release is ended hard instead and a fresh window is decoded.
     */
    private fun takeOverRelease(): Boolean {
        if (!live || model.phase != ScratchModel.Phase.RELEASING) return false
        val voice = host.scratchVoice
        val h = voice.head
        val len = host.scratchSongLength()
        val w = window
        val nearEdge = w == null || (w.start > 0.01 && h - w.start < EDGE_SECONDS) || (w.endInclusive < len - 0.01 && w.endInclusive - h < EDGE_SECONDS)
        if (nearEdge) {
            cancel()                                         // settle at the head, then arm a fresh window below
            if (isScratching) return false
            return begin()
        }
        gen++
        timer?.close(); timer = null
        host.scratchSetGain(0f)
        host.scratchPark()                                   // the release may already have landed + started the normal voices
        voice.release = false
        voice.gain = 1.0
        voice.target = h
        origin = h
        finalDisplacement = 0.0
        model.begin(h, w, clockSeconds())
        model.armed()
        host.scratchChanged(true)
        host.scratchLog("re-grabbed @${"%.2f".format(java.util.Locale.US, h)}s")
        return true
    }

    private fun abort() {
        isScratching = false
        live = false
        model.finish()
        host.scratchChanged(false)
    }

    private fun arm(fill: ScratchVoice.Fill) {
        val voice = host.scratchVoice
        val now = host.scratchPlayhead()                   // the deck kept sounding while we decoded
        val window = voice.arm(fill, now, host.scratchSongLength()) ?: run { abort(); return }
        host.scratchPark()                                  // silence the normal voices under the scratch
        origin = now
        finalDisplacement = 0.0
        live = true
        this.window = window
        model.rebase(now, window)
        model.armed()
        voice.target = model.target
        host.scratchLog("armed @${"%.2f".format(java.util.Locale.US, now)}s playing=$wasPlaying")
    }

    /** [deltaSeconds] = total audio displacement since touch-down (right / clockwise > 0). */
    fun move(deltaSeconds: Double) {
        if (!isScratching) return
        val t = model.drag(deltaSeconds, clockSeconds())
        if (live) host.scratchVoice.target = t
    }

    fun end() {
        if (!isScratching) return
        model.end()
        if (!live) {                                        // lifted before the window was ready: nothing changed
            gen++
            isScratching = false
            model.finish()
            host.scratchChanged(false)
            return
        }
        finalDisplacement = model.target - origin           // where the finger left the disc
        val g = gen
        val voice = host.scratchVoice
        if (!wasPlaying) {
            // Paused before: fade out in place and park at the head.
            voice.target = voice.head
            voice.gain = 0.0
            timer = after(PAUSED_FADE_MS) {
                if (g != gen || !isScratching) return@after
                val h = voice.head
                retire()
                host.scratchSettle(h)
            }
            return
        }
        voice.releaseRate = host.scratchRate()
        voice.release = true
        timer = after((ScratchKernel.RELEASE_SECONDS * 1000).toLong()) {
            if (g != gen || !isScratching) return@after
            // The normal voices start LEAD from now on the input clock; the scratch (still at 1x, post-stretcher) keeps going
            // meanwhile, so aim them where it will be when their first sample is HEARD (lead + the stretcher's delay).
            val lead = LAND_LEAD
            val h = ScratchModel.landingSeconds(voice.head, lead + host.scratchLagSeconds(), host.scratchRate(), host.scratchSongLength())
            host.scratchSetGain(0f)
            host.scratchLand(h, lead)
            waitThenCross(g, 0)
        }
    }

    private fun waitThenCross(g: Int, waitedMs: Long) {
        timer = after(10) {
            if (g != gen || !isScratching) return@after
            val ready = host.scratchVoicesReady()
            if (!ready && waitedMs < MAX_READY_WAIT_MS) { waitThenCross(g, waitedMs + 10); return@after }
            if (!ready) { host.scratchLog("voices not ready after ${waitedMs}ms - crossing anyway"); cross(g, 1); return@after }
            // PLAYING flips when the voice is first read on the deck's INPUT clock, upstream of the always-on stretcher, which
            // only emits that first sample a lag later: hold the scratch until the normal voice is actually HEARD.
            val lagMs = (host.scratchLagSeconds() * 1000).toLong().coerceIn(0L, MAX_READY_WAIT_MS)
            if (lagMs <= 0) cross(g, 1) else timer = after(lagMs) { cross(g, 1) }
        }
    }

    private fun cross(g: Int, step: Int) {
        if (g != gen || !isScratching) return
        val x = step.toFloat() / CROSS_STEPS
        host.scratchVoice.gain = (1 - x).toDouble()
        host.scratchSetGain(x)
        if (step >= CROSS_STEPS) { retire(); return }
        timer = after(CROSS_STEP_MS) { cross(g, step + 1) }
    }

    /** The scratch voice is done: the normal voices (or the parked position) own the deck again. */
    private fun retire() {
        host.scratchVoice.disarm()
        host.scratchSetGain(1f)
        live = false
        isScratching = false
        timer = null
        model.finish()
        host.scratchChanged(false)
    }

    /**
     * HARD stop (pause / seek / eject / engine stop / stems toggle): the scratch voice goes quiet at once and the normal voices
     * are repositioned at the head. [resumePlayback] (a stems toggle) restarts them if the deck was playing; every other
     * caller re-schedules or parks itself. No-op when idle.
     */
    fun cancel(resumePlayback: Boolean = false) {
        if (!isScratching) return
        gen++
        timer?.close(); timer = null
        val was = live
        val h = host.scratchVoice.head
        host.scratchVoice.disarm()
        isScratching = false
        live = false
        model.finish()
        if (was) {
            finalDisplacement = h - origin
            host.scratchSetGain(1f)
            host.scratchReposition(h)
            if (resumePlayback && wasPlaying) host.scratchLand(h, LAND_LEAD)
        }
        host.scratchChanged(false)
    }

    companion object {
        const val LAND_LEAD = 0.15
        const val CROSS_STEPS = 6
        const val CROSS_STEP_MS = 5L
        const val PAUSED_FADE_MS = 60L
        const val MAX_READY_WAIT_MS = 400L
        /** A re-touch keeps the decoded window unless the head is closer than this to a window edge that isn't a song edge. */
        const val EDGE_SECONDS = 2.0
    }
}
