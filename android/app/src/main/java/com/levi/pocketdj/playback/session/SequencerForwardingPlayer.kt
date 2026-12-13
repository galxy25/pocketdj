package com.levi.pocketdj.playback.session

import androidx.media3.common.C
import androidx.media3.common.MediaItem
import androidx.media3.common.MediaMetadata
import androidx.media3.common.Player
import com.levi.pocketdj.playback.durable.HeldQueue
import com.levi.pocketdj.playback.sequencer.RepeatMode
import com.levi.pocketdj.playback.sequencer.SetlistSequencer
import com.levi.pocketdj.playback.sequencer.UserTransport

/** What the forwarding player needs from the sequencer (fakeable). */
interface SequencerControl {
    val isRunning: Boolean
    val isHeldForResume: Boolean
    val isStartPending: Boolean
    /** The cascade breaker halted the run (iOS `pausedByCascade`): ▶ must retry the row. */
    val isPausedByCascade: Boolean
    val currentNeverSounded: Boolean
    /** A run exists in the sequencer (raw; [isRunning] additionally requires it to own the player). */
    val hasRun: Boolean
    var repeatMode: RepeatMode
    var shuffleEnabled: Boolean
    /** The three-state live shuffle (off / shuffle / smart); the boolean above is "any". */
    val shuffleMode: com.levi.pocketdj.playback.shuffle.ShuffleMode
        get() = com.levi.pocketdj.playback.shuffle.ShuffleMode.of(shuffleEnabled)
    /** The media-button / Auto shuffle tap: off -> shuffle -> smart -> off. */
    fun cycleShuffleMode() { shuffleEnabled = !shuffleEnabled }
    fun skipNext()
    /** A REMOTE controller's next (lock screen, headset, Auto): DJ Mode mixes it over the 5 s sweep (P2-DJ-9). */
    fun skipNextRemote() = skipNext()
    fun skipPrevious()
    fun resumeFromHold()
    fun startCurrent(): Boolean
    /** A user pause/seek/plain-resume that ExoPlayer handles itself: report it to sequencer hooks. */
    fun noteUserTransport(kind: UserTransport) {}
}

class SetlistSequencerControl(private val seq: SetlistSequencer) : SequencerControl {
    override val isRunning get() = seq.isRunning
    override val isHeldForResume get() = seq.isHeldForResume
    override val isStartPending get() = seq.isStartPending
    override val isPausedByCascade get() = seq.isPausedByCascade
    override val currentNeverSounded get() = seq.currentNeverSounded
    override val hasRun get() = seq.isRunning
    override var repeatMode: RepeatMode
        // The EFFECTIVE mode (a pocket run forces repeat off); the setter is inert while forced off.
        get() = seq.effectiveRepeatMode
        set(v) = seq.setRepeatMode(v)
    override var shuffleEnabled: Boolean
        get() = seq.state.value.shuffleEnabled
        set(v) = seq.setShuffle(v)
    override val shuffleMode get() = seq.state.value.shuffleMode
    override fun cycleShuffleMode() = seq.cycleShuffleMode()
    override fun skipNext() = seq.skipNext()
    override fun skipNextRemote() = seq.skipNext(fast = true)
    override fun skipPrevious() = seq.skipPrevious()
    override fun resumeFromHold() = seq.resumeFromHold()
    override fun startCurrent() = seq.startCurrent()
    override fun noteUserTransport(kind: UserTransport) = seq.reportUserTransport(kind)
}

/**
 * MediaSession player that drives the sequencer like MPRemoteCommandCenter drives SetlistPlayer:
 * while a set runs, system next/prev/repeat/shuffle/idle-play go to the sequencer, never to
 * ExoPlayer's (single-item) playlist. When no set runs the base player answers (an album queue
 * keeps its own next/previous).
 */
class SequencerForwardingPlayer(
    player: Player,
    private val control: SequencerControl,
    private val latch: RemotePlayLatch = RemotePlayLatch(),
    private val engine: String = "exo",
    private val log: (cmd: String, engine: String, verdict: String) -> Unit = TransportLog::rc,
    private val board: SessionSwitchboard? = null,
    /** SessionRestorer.restore for the armed resumption set (idempotent; a live run stays untouched). */
    private val restoreForResumption: (HeldQueue) -> Unit = {},
    private val clockMs: () -> Long = System::currentTimeMillis,
    /** P2-ALB-5: the loaded album run's clock; null = the engine's own clock is already song-relative. */
    private val runClock: com.levi.pocketdj.playback.album.RunClockSource = com.levi.pocketdj.playback.album.RunClockSource { com.levi.pocketdj.playback.RunTransportBus.runClock?.current() },
) : SetGatedPlayer(player) {

    @Volatile private var armedResumption: HeldQueue? = null
    @Volatile private var armedAtMs = 0L

    /**
     * `onPlaybackResumption` answered with [held]: the very next matching setMediaItems (from Media3's own
     * resumption path, within [ARM_TTL_MS]) restores + resumes it. One-shot and short-lived: any other set,
     * an in-app controller set, or the TTL clears it, so a stale arm (e.g. System UI's boot-time recent
     * query, which never sets items) can never swallow a later real load.
     */
    fun armResumption(held: HeldQueue) {
        callerInternal = false // Media3's resumption set reaches us with no command-request hint of its own
        armedAtMs = clockMs()
        armedResumption = held
    }

    /** A resumption is armed and still inside its window (the service must not tear the start down). */
    fun resumptionPending(): Boolean = armedResumption != null && clockMs() - armedAtMs <= ARM_TTL_MS

    private fun consumeResumption(items: List<MediaItem>): Boolean {
        val held = armedResumption ?: return false
        // One-shot: whatever this set is, the arm ends here (consumed, foreign, internal or expired).
        armedResumption = null
        if (callerInternal || clockMs() - armedAtMs > ARM_TTL_MS || !held.matches(items)) return false
        // Same guards as play(): the mic-capture gate and the switchboard arbiter. A refusal still swallows
        // the set (it must never reach the base player) but restores/starts nothing.
        if (!micGate("playback.remote")) { emit(TransportLog.Cmd.PLAY, TransportLog.Verdict.REFUSED_MIC); return true }
        if (!permitted(TransportLog.Cmd.PLAY)) return true
        // Restore the held deck (never clears a live run), then resume at the held offset. The session
        // timeline stays empty: the sequencer, not the Media3 playlist, owns the queue.
        restoreForResumption(held)
        latch.clear()
        pausedByListener = false
        if (control.isHeldForResume) control.resumeFromHold() else if (control.hasRun && !control.isRunning) control.startCurrent()
        emit(TransportLog.Cmd.PLAY, "resumption")
        return true
    }

    override fun setMediaItems(mediaItems: MutableList<MediaItem>, startIndex: Int, startPositionMs: Long) {
        if (!consumeResumption(mediaItems)) super.setMediaItems(mediaItems, startIndex, startPositionMs)
    }

    override fun setMediaItems(mediaItems: MutableList<MediaItem>, resetPosition: Boolean) {
        if (!consumeResumption(mediaItems)) super.setMediaItems(mediaItems, resetPosition)
    }

    override fun setMediaItems(mediaItems: MutableList<MediaItem>) {
        if (!consumeResumption(mediaItems)) super.setMediaItems(mediaItems)
    }

    @Volatile private var instant: MediaMetadata? = null
    @Volatile private var pausedByListener = false
    @Volatile private var quiet = false
    @Volatile private var rekicking = false

    /** Set by the session callback: the current command comes from our own app, not a remote. */
    @Volatile var callerInternal = false

    private var pushedRepeat: Int = Player.REPEAT_MODE_OFF
    private var pushedShuffle: Boolean = false

    init {
        player.addListener(object : Player.Listener {
            override fun onMediaItemTransition(mediaItem: MediaItem?, reason: Int) { instant = null }
        })
        pushedRepeat = repeatMode
        pushedShuffle = shuffleModeEnabled
    }

    /** Show [md] as the now-playing metadata until the real item lands (null clears). */
    fun showInstantMetadata(md: MediaMetadata?) {
        instant = md
        val shown = mediaMetadata
        notifyListeners { it.onMediaMetadataChanged(shown) }
    }

    /** Clear the overlay only if [md] is still the one showing (a failed load must not wipe a newer row's). */
    fun clearInstantMetadata(md: MediaMetadata) { if (instant === md) showInstantMetadata(null) }

    override fun getMediaMetadata(): MediaMetadata = instant ?: super.getMediaMetadata()

    /** Re-evaluate the command gate and repeat/shuffle mirror from the sequencer (call on its state changes). */
    fun syncGate() {
        updateSetRunning(control.isRunning)
        syncModes()
    }

    /** Tell session listeners when the effective repeat/shuffle changed (platform session + AVRCP update only on events). */
    fun syncModes() {
        val r = repeatMode
        if (r != pushedRepeat) { pushedRepeat = r; notifyListeners { it.onRepeatModeChanged(r) } }
        val sh = shuffleModeEnabled
        if (sh != pushedShuffle) { pushedShuffle = sh; notifyListeners { it.onShuffleModeEnabledChanged(sh) } }
    }

    /** Run internal (non-remote) player calls without a `[transport] rc` line. */
    fun <T> silently(block: () -> T): T {
        quiet = true
        try { return block() } finally { quiet = false }
    }

    private fun emit(cmd: String, verdict: String) {
        if (!quiet && !callerInternal) log(cmd, engine, verdict)
    }

    /** Mic-capture start gate (AudioFocusPolicy.gateStartRaw by default; injectable for JVM tests). */
    var micGate: (String) -> Boolean = { com.levi.pocketdj.studio.engine.AudioFocusPolicy.gateStartRaw(it) }

    /** Arbiter gate: another engine owning the session, or a restored-never-sounded owner, refuses the command. */
    private fun permitted(cmd: String): Boolean {
        val b = board ?: return true
        if (quiet || b.current == null) return true
        val t = b.remoteTarget()
        if (t == null) { emit(cmd, TransportLog.Verdict.REFUSED_IDLE); return false }
        if (t.engine != engine) { emit(cmd, TransportLog.Verdict.NOT_OWNER); return false }
        return true
    }

    /** Running set -> sequencer; otherwise ExoPlayer answers (only a skippable multi-item queue). */
    private fun route(cmd: String, viaSequencer: () -> Unit, viaBase: () -> Unit) {
        if (!permitted(cmd)) return
        when {
            control.isRunning -> { viaSequencer(); emit(cmd, TransportLog.Verdict.HANDLED) }
            mediaItemCount > 1 -> { viaBase(); emit(cmd, TransportLog.Verdict.HANDLED) }
            else -> emit(cmd, TransportLog.Verdict.NOT_RUNNING)
        }
    }

    /** Our own app's calls skip over the Skip fade; a remote controller's ⏭ is the 5 s sweep (iOS `skipNext(fast: true)`). */
    private fun nextViaSequencer() { if (callerInternal) control.skipNext() else control.skipNextRemote() }

    override fun seekToNext() = route(TransportLog.Cmd.NEXT, { nextViaSequencer() }, { super.seekToNext() })
    override fun seekToNextMediaItem() = route(TransportLog.Cmd.NEXT, { nextViaSequencer() }, { super.seekToNextMediaItem() })
    override fun seekToPrevious() = route(TransportLog.Cmd.PREV, { control.skipPrevious() }, { super.seekToPrevious() })
    override fun seekToPreviousMediaItem() = route(TransportLog.Cmd.PREV, { control.skipPrevious() }, { super.seekToPreviousMediaItem() })

    override fun hasNextMediaItem(): Boolean = control.isRunning || super.hasNextMediaItem()
    override fun hasPreviousMediaItem(): Boolean = control.isRunning || super.hasPreviousMediaItem()

    override fun setRepeatMode(repeatMode: Int) {
        if (control.isRunning) {
            val asked = fromExo(repeatMode)
            control.repeatMode = asked
            // Refused (repeat forced off): re-assert the effective mode to the platform session / AVRCP.
            if (control.repeatMode != asked) pushedRepeat = -1
            emit(TransportLog.Cmd.REPEAT, TransportLog.Verdict.HANDLED)
            syncModes()
        } else {
            super.setRepeatMode(repeatMode)
            pushedRepeat = this.repeatMode // the base player fires its own event
            emit(TransportLog.Cmd.REPEAT, TransportLog.Verdict.HANDLED)
        }
    }

    override fun getRepeatMode(): Int = if (control.isRunning) toExo(control.repeatMode) else super.getRepeatMode()

    override fun setShuffleModeEnabled(shuffleModeEnabled: Boolean) {
        if (control.isRunning) {
            control.shuffleEnabled = shuffleModeEnabled
            emit(TransportLog.Cmd.SHUFFLE, TransportLog.Verdict.HANDLED)
            syncModes()
        } else {
            super.setShuffleModeEnabled(shuffleModeEnabled)
            pushedShuffle = this.shuffleModeEnabled
            emit(TransportLog.Cmd.SHUFFLE, TransportLog.Verdict.HANDLED)
        }
    }

    override fun getShuffleModeEnabled(): Boolean = if (control.isRunning) control.shuffleEnabled else super.getShuffleModeEnabled()

    /** The idle player has nothing loaded (ExoPlayer holds ONE row at a time, so idle == no row). */
    private fun isIdle(): Boolean = playbackState == Player.STATE_IDLE || mediaItemCount == 0

    /** Stuck buffer, still wanted, not paused by the listener: a play/toggle key must kick, not pause. */
    fun shouldRekick(): Boolean =
        playbackState == Player.STATE_BUFFERING && playWhenReady && !pausedByListener

    /** A real re-kick: re-request the load from the current position (prepare/play are no-ops here). */
    fun rekick() {
        rekicking = true
        try { seekTo(super.getCurrentPosition()) } finally { rekicking = false }
        emit(TransportLog.Cmd.PLAY, TransportLog.Verdict.REKICK_BUFFERING)
    }

    /** Media-button hook (headset toggle arrives as pause() while buffering): true = consumed by a re-kick. */
    fun onMediaButtonPlayToggle(): Boolean {
        if (!shouldRekick()) return false
        rekick()
        return true
    }

    override fun play() {
        // Backseat controller: notification / headset / Auto ▶ goes to the session, never sounds here (P2-REM-3).
        if (com.levi.pocketdj.remote.RemoteControllerGate.shared.forward(com.levi.pocketdj.remote.RemoteRedirect.Play)) return
        // Notification / lock-screen / headset play must honour the mic-capture gate exactly like PlaybackController.play.
        if (!micGate("playback.remote")) { emit(TransportLog.Cmd.PLAY, TransportLog.Verdict.REFUSED_MIC); return }
        if (!permitted(TransportLog.Cmd.PLAY)) return
        // iOS onIdlePlay: a cascade halt keeps its item loaded (paused); ▶ retries the row, never resumes in place.
        if (control.isRunning && control.isPausedByCascade) {
            latch.clear()
            pausedByListener = false
            control.startCurrent()
            emit(TransportLog.Cmd.PLAY, TransportLog.Verdict.idlePlay(IdlePlayVerdict.START_CURRENT))
            return
        }
        // A HELD run (a restore, a blind hold, a remote hold) resumes through the session, whatever the engine's state: a
        // plain super.play() would sound the engine's paused item behind the sequencer's back.
        if (control.isHeldForResume) {
            latch.clear()
            pausedByListener = false
            control.resumeFromHold()
            emit(TransportLog.Cmd.PLAY, TransportLog.Verdict.idlePlay(IdlePlayVerdict.RESUME_HELD))
            return
        }
        if (isIdle()) {
            val runActive = control.isRunning || (control.hasRun && mediaItemCount == 0)
            if (!runActive) {
                if (mediaItemCount > 0) {
                    pausedByListener = false
                    prepare(); super.play()
                    emit(TransportLog.Cmd.PLAY, TransportLog.Verdict.REPLAY_IDLE)
                    return
                }
                latch.arm()
                emit(TransportLog.Cmd.PLAY, TransportLog.Verdict.REFUSED_IDLE)
                return
            }
            val verdict = IdlePlayLadder.decide(true, control.isHeldForResume, control.isStartPending)
            pausedByListener = false
            when (verdict) {
                IdlePlayVerdict.RESUME_HELD -> { latch.clear(); control.resumeFromHold() }
                IdlePlayVerdict.START_CURRENT -> { latch.clear(); control.startCurrent() }
                IdlePlayVerdict.START_IN_FLIGHT -> Unit
                IdlePlayVerdict.LATCHED -> latch.arm()
            }
            emit(TransportLog.Cmd.PLAY, TransportLog.Verdict.idlePlay(verdict))
            return
        }
        if (shouldRekick()) { rekick(); return }
        latch.clear()
        pausedByListener = false
        super.play()
        if (control.isRunning) control.noteUserTransport(UserTransport.PLAY)
        emit(TransportLog.Cmd.PLAY, TransportLog.Verdict.HANDLED)
    }

    private fun noteSeek() { if (!rekicking && control.isRunning) control.noteUserTransport(UserTransport.SEEK) }

    // ---- P2-ALB-5: song-relative clocks. One engine item plays a whole vinyl side, so the engine's position/duration are
    // file-relative; the lock screen, Auto, widget, skip tracker and snapshot all read THIS player (directly or through the
    // session controller) and want the current song's clock. Remote seeks are mapped back to the item.

    private fun fromItem(itemMs: Long, c: com.levi.pocketdj.playback.album.RunClock): Long =
        if (itemMs == C.TIME_UNSET) itemMs else com.levi.pocketdj.playback.album.AlbumSeek.relativePosition(itemMs, c.clipStartMs, c.span)

    private fun toItem(relMs: Long, c: com.levi.pocketdj.playback.album.RunClock): Long =
        com.levi.pocketdj.playback.album.AlbumSeek.toItemPosition(relMs, c.clipStartMs, c.span)

    override fun getCurrentPosition(): Long {
        val raw = super.getCurrentPosition()
        return runClock.current()?.let { fromItem(raw, it) } ?: raw
    }

    override fun getContentPosition(): Long {
        val raw = super.getContentPosition()
        return runClock.current()?.let { fromItem(raw, it) } ?: raw
    }

    override fun getBufferedPosition(): Long {
        val raw = super.getBufferedPosition()
        return runClock.current()?.let { fromItem(raw, it) } ?: raw
    }

    override fun getContentBufferedPosition(): Long {
        val raw = super.getContentBufferedPosition()
        return runClock.current()?.let { fromItem(raw, it) } ?: raw
    }

    private fun relDuration(raw: Long): Long {
        val c = runClock.current() ?: return raw
        return com.levi.pocketdj.playback.album.AlbumSeek.relativeDuration(raw.takeIf { it != C.TIME_UNSET }, c.clipStartMs, c.span) ?: C.TIME_UNSET
    }

    override fun getDuration(): Long = relDuration(super.getDuration())
    override fun getContentDuration(): Long = relDuration(super.getContentDuration())

    /** The song under the playhead changed in place (glide / jump / scrub): tell the session its clock jumped. */
    fun notifyClockChanged() {
        val item = currentMediaItem
        val pos = currentPosition
        val info = Player.PositionInfo(null, currentMediaItemIndex, item, null, currentPeriodIndex, pos, pos, -1, -1)
        notifyListeners { it.onPositionDiscontinuity(info, info, Player.DISCONTINUITY_REASON_INTERNAL) }
    }

    override fun seekTo(positionMs: Long) {
        if (com.levi.pocketdj.remote.RemoteControllerGate.shared.forward(com.levi.pocketdj.remote.RemoteRedirect.Seek(positionMs))) return
        noteSeek()
        val c = if (rekicking) null else runClock.current()
        super.seekTo(if (c != null) toItem(positionMs, c) else positionMs)
    }

    override fun seekTo(mediaItemIndex: Int, positionMs: Long) {
        if (com.levi.pocketdj.remote.RemoteControllerGate.shared.forward(com.levi.pocketdj.remote.RemoteRedirect.Seek(positionMs))) return
        noteSeek()
        val c = if (rekicking) null else runClock.current()
        super.seekTo(mediaItemIndex, if (c != null && mediaItemIndex == currentMediaItemIndex) toItem(positionMs, c) else positionMs)
    }

    override fun pause() {
        if (com.levi.pocketdj.remote.RemoteControllerGate.shared.forward(com.levi.pocketdj.remote.RemoteRedirect.Pause)) return
        if (control.isRunning) control.noteUserTransport(UserTransport.PAUSE)
        pausedByListener = true
        super.pause()
        emit(TransportLog.Cmd.PAUSE, TransportLog.Verdict.HANDLED)
    }

    /** A restore finished: a remote ▶ latched within the window resumes the held deck. */
    fun onHeldRestored() {
        if (latch.consume() && control.isHeldForResume) {
            control.resumeFromHold()
            emit(TransportLog.Cmd.PLAY, "latch-consumed")
        }
    }

    companion object {
        /** How long an `onPlaybackResumption` arm waits for Media3's matching setMediaItems. */
        const val ARM_TTL_MS = 2_000L

        fun toExo(m: RepeatMode): Int = when (m) {
            RepeatMode.OFF -> Player.REPEAT_MODE_OFF
            RepeatMode.ALL -> Player.REPEAT_MODE_ALL
            RepeatMode.ONE -> Player.REPEAT_MODE_ONE
        }

        fun fromExo(m: Int): RepeatMode = when (m) {
            Player.REPEAT_MODE_ALL -> RepeatMode.ALL
            Player.REPEAT_MODE_ONE -> RepeatMode.ONE
            else -> RepeatMode.OFF
        }
    }
}
