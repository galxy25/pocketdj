import AVFoundation

/// Each stem's share of a song's power in a window (np-dj-vibe §3.2).
struct StemPower: Codable, Equatable, Sendable {
    var share: [StemPart: Double]
    /// The window's level against the whole song's (dB; -6 = a quarter of the power). The shares
    /// are of the window, so without this a quiet outro counts as a full-level one. nil = 0.
    var levelDb: Double? = nil

    /// A part's power in this window, where the song's own level is 1.
    func weight(_ part: StemPart) -> Double {
        (share[part] ?? 0) * pow(10, min(6, max(-30, levelDb ?? 0)) / 10)
    }
}

extension StemPart: Codable, CodingKeyRepresentable {}

/// Blocking decodes: call off the main actor.
enum StemPowerMeter {

    /// RMS of every 100 ms (all channels), from `start` for `length` seconds (nil = to the end).
    /// nil when unreadable or empty.
    static func levels(url: URL, start: Double = 0, length: Double? = nil) -> [Float]? {
        guard let file = try? AVAudioFile(forReading: url) else { return nil }
        let format = file.processingFormat
        let sr = format.sampleRate
        let hop = Int((sr * 0.1).rounded()), channels = Int(format.channelCount)
        guard hop > 0, channels > 0,
              let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 65_536) else { return nil }
        let from = AVAudioFramePosition(max(0, start) * sr)
        let to = length.map { min(file.length, from + AVAudioFramePosition($0 * sr)) } ?? file.length
        guard from < to else { return nil }
        file.framePosition = from

        var out: [Float] = []
        var sum = 0.0, count = 0
        while file.framePosition < to {
            let want = AVAudioFrameCount(min(AVAudioFramePosition(buf.frameCapacity), to - file.framePosition))
            guard (try? file.read(into: buf, frameCount: want)) != nil, buf.frameLength > 0,
                  let data = buf.floatChannelData else { break }
            for f in 0..<Int(buf.frameLength) {
                for c in 0..<channels { let x = Double(data[c][f]); sum += x * x }
                count += 1
                if count == hop {
                    out.append(Float((sum / Double(hop * channels)).squareRoot()))
                    sum = 0; count = 0
                }
            }
        }
        return out.isEmpty ? nil : out
    }

    /// The mean power of `levels` (100 ms RMS) over `window`, in dB against the whole song's, the
    /// song's silent and very quiet blocks (10 dB under its mean) left out as loudness gating does.
    static func windowLevelDb(_ levels: [Float], window: Range<Double>) -> Double? {
        let power = levels.map { Double($0) * Double($0) }
        guard !power.isEmpty else { return nil }
        let mean = power.reduce(0, +) / Double(power.count)
        let gated = power.filter { $0 > mean / 10 }
        let from = max(0, Int(window.lowerBound * 10)), to = min(power.count, Int(window.upperBound * 10))
        guard !gated.isEmpty, from < to else { return nil }
        let song = gated.reduce(0, +) / Double(gated.count)
        let part = power[from..<to].reduce(0, +) / Double(to - from)
        guard song > 0 else { return nil }
        return 10 * log10(max(part, song / 1000) / song)
    }

    /// Shares over `window` (song seconds). nil unless all four stems read and something sounds.
    static func measure(stems: [String: URL], window: Range<Double>) -> StemPower? {
        var power: [StemPart: Double] = [:]
        for part in StemPart.allCases {
            guard let url = stems[part.stemName],
                  let l = levels(url: url, start: window.lowerBound, length: window.upperBound - window.lowerBound)
            else { return nil }
            power[part] = l.reduce(0) { $0 + Double($1) * Double($1) } / Double(l.count)
        }
        let total = power.values.reduce(0, +)
        guard total > 0 else { return nil }
        return StemPower(share: power.mapValues { $0 / total })
    }
}
