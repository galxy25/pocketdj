import Foundation

/// One volume change the listener made (system volume or the Gain slider): up > 0, down < 0.
struct VolumeMove: Equatable, Sendable {
    var atMs: Double
    var delta: Double
}

/// What the room is telling DJ Mode (docs/design/np-dj-vibe.md §1.2). It steers what comes next and
/// the exits, never the song playing now. Pure; nothing here is stored or sent anywhere.
struct RoomRead: Equatable, Sendable {
    /// -1...1: wants calmer / wants more (the volume).
    var energyBias = 0.0
    /// How early this listener usually leaves a song; nil = not known yet.
    var exitHabitSeconds: Double?
    // When things happened, so the arc answers each of them once.
    var nowMs = 0.0
    var skipsAtMs: [Double] = []
    var raisesAtMs: [Double] = []
    var lowersAtMs: [Double] = []
}

enum RoomReader {
    /// Steps this close together are one turn of the volume.
    static let gestureMs = 5_000.0
    /// A smaller net change is not a turn.
    static let minTurn = 0.02
    static let minHabitExits = 8
    static let habitBucketSeconds = 5.0

    static func gestures(_ moves: [VolumeMove]) -> [VolumeMove] {
        var out: [VolumeMove] = []
        var last = -Double.infinity
        for m in moves.sorted(by: { $0.atMs < $1.atMs }) {
            if m.atMs - last <= gestureMs, !out.isEmpty {
                out[out.count - 1].delta += m.delta
            } else {
                out.append(m)
            }
            last = m.atMs
        }
        return out.filter { abs($0.delta) >= minTurn }
    }

    /// `events` and `volume` are the listening session's; `habits` is the performance log.
    static func read(events: [SmartShuffleSession.Event], volume: [VolumeMove],
                     habits: [PerformancePlay], nowMs: Double) -> RoomRead {
        let halfLifeMs = SmartShuffleSignals.Config().halfLifeMs
        func decay(_ at: Double) -> Double { pow(0.5, max(0, nowMs - at) / halfLifeMs) }
        let turns = gestures(volume)
        // Real skips only (a 👎 is not one), each song once.
        var skips: [String: Double] = [:]
        for e in events where e.skipped == true { skips[e.songId] = max(e.atMs, skips[e.songId] ?? e.atMs) }
        let raises = turns.filter { $0.delta > 0 }.map(\.atMs)
        let lowers = turns.filter { $0.delta < 0 }.map(\.atMs)
        let ups = raises.reduce(0.0) { $0 + decay($1) }
        // One turn down is just a loud song: it takes two.
        let downs = lowers.count >= 2 ? lowers.reduce(0.0) { $0 + decay($1) } : 0
        return RoomRead(energyBias: min(1, max(-1, 0.5 * (ups - downs))),
                        exitHabitSeconds: exitHabit(habits), nowMs: nowMs,
                        skipsAtMs: skips.values.sorted(), raisesAtMs: raises, lowersAtMs: lowers)
    }

    /// The MOST-HELD of the listener's own exits in 5 s steps (never an average), the newest play
    /// breaking a tie. Only a ⏭ near the end is an exit habit: one with more of the song left than
    /// DJ Mode may ever cut is a song they didn't want. A play DJ Mode had planned to leave early
    /// never counts (its own exits would pull the habit towards the cap), nor does a DJ Mode play
    /// from before that was recorded. Measured from where the sound ends, when known.
    static func exitHabit(_ plays: [PerformancePlay]) -> Double? {
        var buckets: [Int: (count: Int, newest: Int64)] = [:]
        var total = 0
        for p in plays {
            guard p.djExitPlanned != true, p.djMode != true || p.djExitPlanned != nil,
                  let t = p.transition, t.kind == .skip || t.kind == .djSkip,
                  let left = p.audibleEndMs.map({ Double($0 - t.atMs) / 1000 }) ?? t.secondsLeft,
                  left > 0, left <= RidePlanner.maxEarlySeconds else { continue }
            let b = Int(left / habitBucketSeconds)
            let had = buckets[b] ?? (0, .min)
            buckets[b] = (had.count + 1, max(had.newest, p.startedAt))
            total += 1
        }
        guard total >= minHabitExits else { return nil }
        return buckets.max { ($0.value.count, $0.value.newest) < ($1.value.count, $1.value.newest) }
            .map { Double($0.key) * habitBucketSeconds }
    }
}
