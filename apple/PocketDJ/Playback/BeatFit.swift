import Foundation

/// A song's beats around one place, as a straight line fitted to the measured ones
/// (`BeatGridSidecar.beatsMs`). The catalog's tempo is a median gap between 23 ms frames (off by
/// 1 % at the median), and counting from the first downbeat is beats out by the song's end: a blend
/// counts from the beats where it plays. Pure.
struct BeatFit: Codable, Equatable, Sendable {
    var beatSeconds: Double
    /// A beat near the middle of the fitted stretch, a bar line when `onBar`.
    var originSeconds: Double
    var onBar: Bool
    /// RMS of the kept beats off the line.
    var residualSeconds: Double
    /// The stretch of the song over which the measured beats stay on this line: a blend may not
    /// reach outside it.
    var holdsFrom = 0.0
    var holdsTo = 1e9

    var bpm: Double { 60 / beatSeconds }

    /// The same line as `AutoTransition` takes it (moving the origin by whole beats changes nothing).
    var ref: AutoTransition.BeatRef {
        var phase = originSeconds.truncatingRemainder(dividingBy: beatSeconds)
        if phase < 0 { phase += beatSeconds }
        return AutoTransition.BeatRef(bpm: bpm, firstDownbeatMs: Int((phase * 1000).rounded()))
    }

    /// The first bar line (beat, without one) at or after `seconds`.
    func line(atOrAfter seconds: Double) -> Double {
        let unit = onBar ? beatSeconds * 4 : beatSeconds
        let at = originSeconds + ((seconds - 0.05 - originSeconds) / unit).rounded(.up) * unit
        return at < 0 ? max(0, at + (at < -0.05 ? unit : 0)) : at
    }

    static let windowBeats = 48
    static let minBeats = 24
    static let maxResidualSeconds = 0.030
    private static let outlierSeconds = 0.045
    /// Slower than this is a half-time beat list (every other beat).
    static let slowestBPM = 70.0

    /// nil: too few beats, or they don't lie on one line (a drifting or mistracked stretch).
    static func fit(beatsMs: [Int], downbeatsMs: [Int], near seconds: Double) -> BeatFit? {
        let all = beatsMs.sorted().map { Double($0) / 1000 }
        let mid = all.firstIndex { $0 >= seconds } ?? all.count
        var low = max(0, mid - windowBeats / 2)
        let high = min(all.count, low + windowBeats)
        low = max(0, high - windowBeats)
        let beats = Array(all[low..<high])
        guard beats.count >= minBeats else { return nil }

        // The period: the mean of the ordinary gaps (a dropped or doubled beat makes an odd one).
        let gaps = zip(beats.dropFirst(), beats).map { $0 - $1 }
        let median = gaps.sorted()[gaps.count / 2]
        guard median > 0.2, median < 2 else { return nil }
        func ordinary(_ g: Double) -> Bool { abs(g - median) <= 0.25 * median }
        let good = gaps.filter(ordinary)
        guard !good.isEmpty, let anchor = gaps.firstIndex(where: ordinary) else { return nil }
        let rough = good.reduce(0, +) / Double(good.count)

        // Number the beats outwards from an ordinary one, each against the last accepted.
        var points: [(k: Double, t: Double)] = [(0, beats[anchor])]
        func take(_ indices: [Int]) {
            var last = (k: 0.0, t: beats[anchor])
            for i in indices {
                let n = ((beats[i] - last.t) / rough).rounded()
                guard n != 0, abs(beats[i] - last.t - n * rough) <= 0.15 * rough else { continue }
                last = (last.k + n, beats[i])
                points.append(last)
            }
        }
        take(Array((anchor + 1)..<beats.count))
        take(Array((0..<anchor).reversed()))

        var kept = points
        var period = rough, at = beats[anchor]
        for _ in 0..<3 {
            guard kept.count >= minBeats else { return nil }
            let n = Double(kept.count)
            let mk = kept.reduce(0) { $0 + $1.k } / n, mt = kept.reduce(0) { $0 + $1.t } / n
            let spread = kept.reduce(0) { $0 + ($1.k - mk) * ($1.k - mk) }
            guard spread > 0 else { return nil }
            period = kept.reduce(0) { $0 + ($1.k - mk) * ($1.t - mt) } / spread
            at = mt - period * mk
            kept = points.filter { abs($0.t - at - period * $0.k) <= outlierSeconds }
        }
        guard period > 0, kept.count >= minBeats, Double(kept.count) >= 0.75 * Double(beats.count) else { return nil }
        let residual = (kept.reduce(0.0) { sum, p in
            let r = p.t - at - period * p.k
            return sum + r * r
        } / Double(kept.count)).squareRoot()
        guard residual <= maxResidualSeconds else { return nil }

        // The bar: where most of the stretch's downbeats fall, counted in fours.
        var votes = [0, 0, 0, 0]
        for ms in downbeatsMs {
            let d = Double(ms) / 1000
            guard d >= beats[0] - 0.1, d <= beats[beats.count - 1] + 0.1 else { continue }
            let k = ((d - at) / period).rounded()
            guard abs(d - at - k * period) <= 0.15 * period else { continue }
            votes[((Int(k) % 4) + 4) % 4] += 1
        }
        let total = votes.reduce(0, +)
        let best = votes.indices.max { votes[$0] < votes[$1] } ?? 0
        let onBar = votes[best] >= 3 && Double(votes[best]) >= 0.6 * Double(total)
            && evenBars(downbeatsMs, through: beats[beats.count - 1])
        var k = Int((kept.reduce(0) { $0 + $1.k } / Double(kept.count)).rounded())
        if onBar { k += ((best - k % 4) + 4) % 4 }
        let origin = at + period * Double(k)
        let holds = reach(all, window: low..<high, at: at, period: period)
        // A half-time list: the song's beat is half the detected one. The origin stays a bar line,
        // and a bar stays four (real) beats: every detected bar was two.
        if 60 / period < slowestBPM { period /= 2 }
        return BeatFit(beatSeconds: period, originSeconds: origin, onBar: onBar, residualSeconds: residual,
                       holdsFrom: holds.from, holdsTo: holds.to)
    }

    /// The sidecar's downbeats are every 4th DETECTED beat: after a dropped or doubled one they are
    /// off the bar, and show as a spacing unlike the others.
    private static func evenBars(_ downbeatsMs: [Int], through end: Double) -> Bool {
        let d = downbeatsMs.sorted().map { Double($0) / 1000 }.filter { $0 <= end + 0.1 }
        let gaps = zip(d.dropFirst(), d).map { $0 - $1 }
        guard !gaps.isEmpty else { return true }
        let usual = gaps.sorted()[gaps.count / 2]
        return gaps.allSatisfy { abs($0 - usual) <= usual / 8 }
    }

    /// Outwards from the fitted window for as long as the beats around each one stay on the line
    /// (the median of eight, so a stray or doubled beat doesn't end it).
    private static func reach(_ all: [Double], window: Range<Int>, at: Double,
                              period: Double) -> (from: Double, to: Double) {
        func off(_ t: Double) -> Double { abs(t - at - ((t - at) / period).rounded() * period) }
        func holds(_ i: Int) -> Bool {
            let near = all[max(0, i - 4)..<min(all.count, i + 4)].map(off).sorted()
            return near[near.count / 2] <= outlierSeconds
        }
        var first = window.lowerBound, last = window.upperBound - 1
        while first > 0, all[first] - all[first - 1] <= 4 * period, holds(first - 1) { first -= 1 }
        while last < all.count - 1, all[last + 1] - all[last] <= 4 * period, holds(last + 1) { last += 1 }
        return (all[first], all[last])
    }
}
