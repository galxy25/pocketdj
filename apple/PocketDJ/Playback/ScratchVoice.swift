import AVFoundation
import Foundation
import Synchronization
#if canImport(UIKit) && !os(macOS)
import UIKit
#endif

/// SCRATCH FX — the audio side shared by `NowPlayingDSP` (the Now Playing platter) and
/// `MixEngine` (one voice per deck). docs/design/scratch-fx.md.
///
/// One `AVAudioSourceNode` (canonical 44.1 kHz stereo) per voice, attached at graph BUILD and
/// never rewired (the Mix graph's rule). It renders silence until armed; armed, it runs
/// `ScratchKernel` over a PCM window decoded around the playhead at touch-down
/// (`fill(...)`, ±12 s, the file's own rate, mono duplicated). The source feeds `scratchMix`,
/// which sits AFTER the time-stretch, so a scratch rides the deck's FX / EQ / trim / faders /
/// crossfader / cue / limiter / recording tap but is never pitch-corrected.
///
/// Thread model (`MixDeckEnvelope` convention + `Atomic` for the handshake): the main thread
/// owns everything while `active` is false. `arm` publishes with a release store; the render
/// thread acquires it. `quiesce` (called before every refill) clears `active`, bumps `gen`, and
/// waits for a render callback that has seen the new `gen` — after which the render thread
/// provably touches neither the buffer nor the kernel until the next `arm`.
final class ScratchVoice: @unchecked Sendable {
    /// Decoded each side of the playhead.
    static let halfWindowSeconds = 12.0
    /// 24 s at 48 kHz, ×2 channels ≈ 9 MB — allocated lazily, ONCE.
    static let capacityFrames = 1_152_000
    static let canonicalRate = 44_100.0

    /// The decoded span (song-relative) that backs a scratch.
    struct Fill: Equatable {
        var srcRate: Double
        /// Song second of buffer frame 0.
        var bufferStart: Double
        var frames: Int
    }

    private var bufL: UnsafeMutablePointer<Float>?
    private var bufR: UnsafeMutablePointer<Float>?
    private var kernel = ScratchKernel()
    private let bufferLock = NSLock()           // fill vs free only — never taken on the render thread
    private let activeFlag = Atomic<Bool>(false)
    private let genCounter = Atomic<Int>(0)
    private let seenGen = Atomic<Int>(0)
    /// Main → render: the song second the head chases (plain Double — word-atomic, last write wins).
    var target: Double = 0
    /// Main → render.
    var mode: ScratchKernel.Mode = .scratch
    /// Main → render: the speed `.release` spins up to — the deck's effective tempo (1 unless synced), so the tail runs at the
    /// speed the normal voices take over at.
    var releaseRate: Double = 1
    /// Main → render: output gain (the 30 ms release cross ramps this 1 → 0 while the main voice
    /// ramps 0 → 1). Applied as a per-block linear ramp from the last value.
    var gain: Double = 1
    private var lastGain: Double = 1
    /// Render → main: the head (song seconds), updated every block while active.
    private(set) var head: Double = 0
    private(set) var peakAbsRate: Double = 0
    private(set) var currentRate: Double = 0
    private(set) var lastFill: Fill?
    private var memoryObserver: NSObjectProtocol?

    init() {
        #if canImport(UIKit) && !os(macOS)
        memoryObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main) { [weak self] _ in
            self?.freeIfIdle()
        }
        #endif
    }

    deinit {
        if let o = memoryObserver { NotificationCenter.default.removeObserver(o) }
        bufL?.deallocate(); bufR?.deallocate()
    }

    var isActive: Bool { activeFlag.load(ordering: .acquiring) }
    var hasBuffer: Bool { bufL != nil }

    /// The source node for the graph. Create ONCE per engine build; the voice outlives the node.
    func makeNode() -> AVAudioSourceNode {
        let format = AVAudioFormat(standardFormatWithSampleRate: Self.canonicalRate, channels: 2)!
        return AVAudioSourceNode(format: format) { [self] isSilence, _, frameCount, abl in
            self.render(isSilence: isSilence, frames: Int(frameCount), abl: abl)
            return noErr
        }
    }

    // MARK: Render thread

    private func render(isSilence: UnsafeMutablePointer<ObjCBool>, frames: Int,
                        abl: UnsafeMutablePointer<AudioBufferList>) {
        seenGen.store(genCounter.load(ordering: .acquiring), ordering: .releasing)
        let list = UnsafeMutableAudioBufferListPointer(abl)
        guard activeFlag.load(ordering: .acquiring), list.count >= 1,
              let l = list[0].mData?.assumingMemoryBound(to: Float.self) else {
            isSilence.pointee = true
            for b in list { if let d = b.mData { memset(d, 0, Int(b.mDataByteSize)) } }
            return
        }
        let r = list.count >= 2 ? (list[1].mData?.assumingMemoryBound(to: Float.self) ?? l) : l
        let n = min(frames, Int(list[0].mDataByteSize) / MemoryLayout<Float>.size)
        let h = kernel.render(left: l, right: r, frames: n, outRate: Self.canonicalRate, target: target, mode: mode, releaseRate: releaseRate)
        head = h
        let g1 = gain
        if g1 != 1 || lastGain != 1 {
            let g0 = lastGain
            let inv = 1 / Float(max(1, n))
            for i in 0..<n {
                let g = Float(g0) + Float(g1 - g0) * Float(i + 1) * inv
                l[i] *= g
                if r != l { r[i] *= g }
            }
        }
        lastGain = g1
        currentRate = kernel.rate
        peakAbsRate = kernel.peakAbsRate
        isSilence.pointee = false
    }

    // MARK: Main thread

    /// Stop rendering and wait until the render thread has provably let go of the buffer.
    /// `engineRunning == false` (no callbacks are coming) skips the wait.
    func quiesce(engineRunning: Bool) async {
        activeFlag.store(false, ordering: .releasing)
        let g = genCounter.add(1, ordering: .acquiringAndReleasing).newValue
        guard engineRunning else { return }
        for _ in 0..<60 {                        // ≤ ~300 ms: a stalled engine must not wedge a touch
            if seenGen.load(ordering: .acquiring) >= g { return }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
    }

    /// Decode `[center − 12 s, center + 12 s]` (clamped to the song's slice and to the growing-file
    /// `frontier`) from `url` into the buffer. Runs off the main thread. The voice must be
    /// quiesced. Returns nil when there is nothing to read (the gesture then declines).
    func fill(url: URL, centerFrame: AVAudioFramePosition, sliceStart: AVAudioFramePosition,
              sliceEnd: AVAudioFramePosition, frontier: AVAudioFramePosition?) async -> Fill? {
        await Task.detached(priority: .userInitiated) { [self] () -> Fill? in
            bufferLock.lock(); defer { bufferLock.unlock() }
            guard let file = try? AVAudioFile(forReading: url) else { return nil }   // fresh handle: a growing file re-opens
            let fmt = file.processingFormat
            let sr = fmt.sampleRate
            guard sr > 0 else { return nil }
            let half = min(Self.halfWindowSeconds, Double(Self.capacityFrames) / 2 / sr)
            let halfFrames = AVAudioFramePosition(half * sr)
            let hardEnd = min(sliceEnd, frontier ?? sliceEnd, file.length)
            let lo = max(sliceStart, centerFrame - halfFrames)
            let hi = min(hardEnd, centerFrame + halfFrames)
            let total = Int(hi - lo)
            guard total > 64, total <= Self.capacityFrames else { return nil }
            ensureBuffers()
            guard let bl = bufL, let br = bufR,
                  let chunk = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: 16_384) else { return nil }
            file.framePosition = lo
            var written = 0
            while written < total {
                let want = AVAudioFrameCount(min(Int(chunk.frameCapacity), total - written))
                do { try file.read(into: chunk, frameCount: want) } catch { break }
                let got = Int(chunk.frameLength)
                guard got > 0, let ch = chunk.floatChannelData else { break }
                let c0 = ch[0]
                let c1 = fmt.channelCount > 1 ? ch[1] : ch[0]
                for i in 0..<got { bl[written + i] = c0[i]; br[written + i] = c1[i] }
                written += got
            }
            guard written > 64 else { return nil }
            return Fill(srcRate: sr, bufferStart: Double(lo - sliceStart) / sr, frames: written)
        }.value
    }

    private func ensureBuffers() {
        if bufL == nil {
            bufL = .allocate(capacity: Self.capacityFrames)
            bufR = .allocate(capacity: Self.capacityFrames)
            bufL?.initialize(repeating: 0, count: Self.capacityFrames)
            bufR?.initialize(repeating: 0, count: Self.capacityFrames)
        }
    }

    /// Hand the decoded window to the render thread with the head at `headSeconds`, at rest.
    /// `window` bounds the head (the model clamps the target to it). Returns the head's valid range.
    @discardableResult
    func arm(_ fill: Fill, headSeconds: Double, songLength: Double) -> ClosedRange<Double>? {
        guard let bl = bufL, let br = bufR else { return nil }
        bufferLock.lock(); defer { bufferLock.unlock() }
        kernel.place(left: UnsafePointer(bl), right: UnsafePointer(br), srcFrames: fill.frames, srcRate: fill.srcRate,
                     bufferStart: fill.bufferStart, validLo: 0, validHi: fill.frames, headSeconds: headSeconds)
        lastFill = fill
        head = kernel.headSeconds
        target = head
        mode = .scratch
        releaseRate = 1
        gain = 1; lastGain = 1
        currentRate = 0
        peakAbsRate = 0
        activeFlag.store(true, ordering: .releasing)
        let v = kernel.validSeconds
        return max(0, v.lowerBound)...min(songLength, v.upperBound)
    }

    /// Hard stop (the caller has no more use for the scratch audio). Does NOT wait for the render
    /// thread — a refill always `quiesce`s first.
    func disarm() {
        activeFlag.store(false, ordering: .releasing)
        _ = genCounter.add(1, ordering: .acquiringAndReleasing)
    }

    /// Memory warning: give the ~9 MB back while idle.
    func freeIfIdle() {
        guard !isActive, bufferLock.try() else { return }
        defer { bufferLock.unlock() }
        guard !isActive else { return }
        // `disarm()` does not wait for the render thread: a callback that loaded `active == true` just before it may still be
        // inside `kernel.render` reading these buffers. Only free once the render thread has acknowledged the latest generation
        // (it then provably touches neither the buffers nor the kernel until the next arm); otherwise skip this warning.
        guard seenGen.load(ordering: .acquiring) >= genCounter.load(ordering: .acquiring) else { return }
        bufL?.deallocate(); bufR?.deallocate()
        bufL = nil; bufR = nil
        kernel = ScratchKernel()    // its pointers dangle otherwise
    }

    /// TEST SEAM: pull one block through the SAME render path the source node uses.
    func renderForTesting(frames: Int) -> (left: [Float], right: [Float], silent: Bool) {
        var l = [Float](repeating: 1, count: frames), r = l
        var silent = ObjCBool(false)
        l.withUnsafeMutableBytes { lp in
            r.withUnsafeMutableBytes { rp in
                let abl = UnsafeMutablePointer<AudioBufferList>.allocate(capacity: 2)
                defer { abl.deallocate() }
                let list = UnsafeMutableAudioBufferListPointer(abl)
                _ = list   // (single-buffer header: build the 2-buffer list by hand below)
                let raw = UnsafeMutableRawPointer(abl)
                raw.storeBytes(of: UInt32(2), as: UInt32.self)
                let stride = MemoryLayout<AudioBuffer>.stride
                let base = raw.advanced(by: MemoryLayout<AudioBufferList>.offset(of: \AudioBufferList.mBuffers)!)
                for (i, p) in [lp.baseAddress!, rp.baseAddress!].enumerated() {
                    base.advanced(by: i * stride).storeBytes(
                        of: AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(frames * 4), mData: p), as: AudioBuffer.self)
                }
                render(isSilence: &silent, frames: frames, abl: abl)
            }
        }
        return (l, r, silent.boolValue)
    }
}
