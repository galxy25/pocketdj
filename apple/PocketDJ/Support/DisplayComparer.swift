import Foundation

// Display telemetry, pure core (docs/design/display-telemetry.md §1–§2, §10).
//
// Nothing in this file touches UIKit, SwiftUI, the player or the network. It takes plain
// values and returns findings, so every rule can be unit tested without a simulator.

/// A place in the app that shows the current song. `shown` is the only layer that comes from a
/// view; the others come from the model, the engine, the lock-screen card and the widget.
enum DisplaySurface: String, Sendable, CaseIterable {
    case deck, miniBar, expanded, details, tv
}

/// What the picture on screen is, as the cover view reports it after its own commit.
/// `blank` (nothing drawn, placeholder showing) and `failed` (the load errored) are separate
/// from a wrong picture, which is `drawn` with a different album id.
enum DisplayCoverResult: String, Sendable {
    case drawn, blank, failed, loading, unknown
}

/// The one place that picks the title text a surface shows. The deck header and the model layer
/// both call this, so a catalog name that differs from the queue title is not a mismatch.
enum DisplayTitle {
    static func pick(catalogName: String?, queueTitle: String) -> String {
        catalogName ?? queueTitle
    }
}

/// One layer's account of what is playing. `at` is when that layer last published or changed.
struct DisplayLayer: Equatable, Sendable {
    var songId: String?
    var title: String?
    /// The album whose picture is drawn (or published). Never the requested one.
    var coverAlbumId: String?
    var at: Date
    /// The other title the same song may show (the queue title when `title` is the catalog name).
    var altTitle: String? = nil
}

/// What a visible view COMMITTED. Filled by `.reportsShown` from the view's own state, never by
/// reading the model at compare time (otherwise the comparer could never catch the bug).
struct DisplayShown: Equatable, Sendable {
    var surface: DisplaySurface
    var songId: String?
    var title: String?
    var coverAlbumId: String?
    var coverResult: DisplayCoverResult = .unknown
    var at: Date
}

/// Which layer disagrees with the model.
enum DisplayLayerName: String, Sendable, CaseIterable {
    case audio, card, widget
}

/// What is compared. Titles and artwork are compared as well as the song id.
enum DisplayField: String, Sendable {
    case song, title, cover
}

/// Facts that switch off a comparison because the difference is expected.
struct DisplayExpectations: Equatable, Sendable {
    /// Mix owns the lock-screen card during a Mix session.
    var mixOwnsCard = false
    /// An Apple Music start is still resolving; the audio id may lag.
    var audioResolving = false
    /// The deck is paused or Reduce Motion is on; the title may legitimately lag.
    var deckHeld = false

    static let none = DisplayExpectations()
}

/// One thing the comparer found in a single pass.
struct DisplayFinding: Equatable, Sendable, Hashable {
    /// `mismatch`: a value differs. `missing`: a visible surface has no report, or its cover is
    /// blank. `failed`: its cover load errored. These are separate on purpose.
    enum Kind: String, Sendable, Hashable { case mismatch, missing, failed }
    var kind: Kind
    /// "deck", "miniBar", … for a surface; "audio", "card", "widget" for a layer.
    var place: String
    var field: DisplayField?
    /// The model's value and the layer's or view's value, for the log line.
    var expected: String?
    var actual: String?

    /// Stable key used to recognise the same problem across two looks.
    var key: String { "\(kind.rawValue)|\(place)|\(field?.rawValue ?? "-")|\(expected ?? "-")|\(actual ?? "-")" }
}

enum DisplayComparer {
    /// A difference must still be there this long after it was first seen.
    static let secondLookDelay: TimeInterval = 3

    /// The same song when the ids are equal or name the same catalog song. A `_clean` / `_explicit` row
    /// plays under the variant id, which `Item.matches` already treats as the same row.
    static func sameSong(_ a: String, _ b: String) -> Bool {
        a == b || SongVariant.baseId(a) == SongVariant.baseId(b)
    }

    /// A title is right when it is either name the app may show for the song (catalog or queue).
    static func titleMatches(_ shown: String, _ model: DisplayLayer) -> Bool {
        shown == model.title || shown == model.altTitle
    }

    /// Compare every visible surface and every other layer to the model.
    /// - Parameters:
    ///   - model: the queue item as the deck shows it (`DisplayTitle.pick` for the title), nil when nothing is queued.
    ///   - audio, card, widget: the other layers' last accounts (nil when that layer has not published).
    ///   - shown: reports from visible surfaces only. The caller passes each visible surface.
    ///   - visible: surfaces that are on screen now. A visible surface with no report is `missing`.
    static func compare(model: DisplayLayer?,
                        audio: DisplayLayer?,
                        card: DisplayLayer?,
                        widget: DisplayLayer?,
                        shown: [DisplayShown],
                        visible: Set<DisplaySurface>,
                        expect: DisplayExpectations = .none) -> [DisplayFinding] {
        var out: [DisplayFinding] = []

        // The details sheet belongs to the song it was opened for, so it is not compared against
        // the model. Only its own cover is checked: blank or failed.
        if visible.contains(.details), let report = shown.last(where: { $0.surface == .details }) {
            out += detailsCoverFinding(report)
        }

        // Nothing queued means nothing should be on screen. Nothing to compare against.
        guard let model, let modelSong = model.songId else { return out }

        for surface in DisplaySurface.allCases where visible.contains(surface) && surface != .details {
            guard let report = shown.last(where: { $0.surface == surface }) else {
                out.append(DisplayFinding(kind: .missing, place: surface.rawValue, field: nil,
                                          expected: modelSong, actual: nil))
                continue
            }
            if expect.deckHeld && surface == .deck && !sameSong(report.songId ?? "", modelSong) {
                continue
            }
            out += compareShown(report, to: model, surface: surface)
        }

        // Other layers. Each has its own expected difference.
        if !expect.audioResolving, let audio, let f = layerFinding(audio, model, .audio) { out.append(f) }
        if !expect.mixOwnsCard, let card, let f = layerFinding(card, model, .card) { out.append(f) }
        if let widget, let f = layerFinding(widget, model, .widget) { out.append(f) }
        return out
    }

    private static func detailsCoverFinding(_ report: DisplayShown) -> [DisplayFinding] {
        switch report.coverResult {
        case .blank:
            return [DisplayFinding(kind: .missing, place: DisplaySurface.details.rawValue, field: .cover,
                                   expected: "picture", actual: "blank")]
        case .failed:
            return [DisplayFinding(kind: .failed, place: DisplaySurface.details.rawValue, field: .cover,
                                   expected: "picture", actual: "failed")]
        case .drawn, .loading, .unknown:
            return []
        }
    }

    /// A lock-screen card or widget may publish only a title, so the title is the fallback when
    /// there is no song id. Artwork is compared as well when the layer reports an album.
    private static func layerFinding(_ layer: DisplayLayer, _ model: DisplayLayer,
                                     _ name: DisplayLayerName) -> DisplayFinding? {
        // Ids first. A title is compared only when the layer names no song (a lock-screen card that
        // publishes only a title); then either name the song may carry is right.
        if let id = layer.songId {
            if let mid = model.songId, !sameSong(id, mid) {
                return DisplayFinding(kind: .mismatch, place: name.rawValue, field: .song,
                                      expected: mid, actual: id)
            }
        } else if let s = layer.title, !titleMatches(s, model) {
            return DisplayFinding(kind: .mismatch, place: name.rawValue, field: .title,
                                  expected: model.title ?? "-", actual: s)
        }
        if let c = model.coverAlbumId, let s = layer.coverAlbumId, c != s {
            return DisplayFinding(kind: .mismatch, place: name.rawValue, field: .cover,
                                  expected: c, actual: s)
        }
        return nil
    }

    private static func compareShown(_ report: DisplayShown, to model: DisplayLayer,
                                     surface: DisplaySurface) -> [DisplayFinding] {
        let modelSong = model.songId ?? ""
        // A different song is the headline finding. Title and cover are only checked when the
        // song id agrees, so one stale value does not produce three findings.
        if !sameSong(report.songId ?? "", modelSong) {
            return [DisplayFinding(kind: .mismatch, place: surface.rawValue, field: .song,
                                   expected: modelSong, actual: report.songId ?? "none")]
        }
        var out: [DisplayFinding] = []
        if let s = report.title, !titleMatches(s, model) {
            out.append(DisplayFinding(kind: .mismatch, place: surface.rawValue, field: .title,
                                      expected: model.title ?? "-", actual: s))
        }
        if let want = model.coverAlbumId {
            switch report.coverResult {
            case .drawn:
                if let got = report.coverAlbumId, got != want {
                    out.append(DisplayFinding(kind: .mismatch, place: surface.rawValue, field: .cover,
                                              expected: want, actual: got))
                }
            case .blank:
                out.append(DisplayFinding(kind: .missing, place: surface.rawValue, field: .cover,
                                          expected: want, actual: "blank"))
            case .failed:
                out.append(DisplayFinding(kind: .failed, place: surface.rawValue, field: .cover,
                                          expected: want, actual: "failed"))
            case .loading, .unknown:
                break
            }
        }
        return out
    }
}

/// One look's result. Each confirmed mismatch is an incident once, when it is confirmed. While it lasts it
/// is only `stillShowing` (a log line, never an incident). When it clears, or the song changes, it is `resolved`
/// with how long it lasted.
struct DisplayLookReport: Equatable, Sendable {
    var incidents: [DisplayFinding] = []
    var stillShowing: [DisplayStillLine] = []
    var resolved: [DisplayResolvedLine] = []
}

struct DisplayStillLine: Equatable, Sendable {
    let key: String
    let forS: Int
}

struct DisplayResolvedLine: Equatable, Sendable {
    let key: String
    let lastedS: Int
}

/// Keeps a finding only when a second look, `DisplayComparer.secondLookDelay` seconds later,
/// still sees the same problem. A late update clears the pending entry, so it never counts.
struct DisplayLookTracker: Sendable {
    private struct Episode: Sendable {
        let since: Date
    }
    /// First sighting of a difference that is not confirmed yet.
    private var firstSeen: [String: Date] = [:]
    /// Confirmed mismatches. A key here is one incident, however many looks it survives.
    private var episodes: [String: Episode] = [:]

    /// Runs one look and reports what changed. The watch logs from this.
    mutating func look(_ findings: [DisplayFinding], at now: Date) -> DisplayLookReport {
        var report = DisplayLookReport()
        let currentKeys = Set(findings.map(\.key))

        // A confirmed problem that is gone has resolved; its duration is from its first sighting.
        for key in episodes.keys.sorted() where !currentKeys.contains(key) {
            if let ep = episodes[key] {
                report.resolved.append(DisplayResolvedLine(key: key, lastedS: Int(now.timeIntervalSince(ep.since))))
            }
        }
        episodes = episodes.filter { currentKeys.contains($0.key) }
        // A difference that went away before its second look never counts; it can confirm again later.
        firstSeen = firstSeen.filter { currentKeys.contains($0.key) }

        for finding in findings {
            if let ep = episodes[finding.key] {
                report.stillShowing.append(DisplayStillLine(key: finding.key,
                                                            forS: Int(now.timeIntervalSince(ep.since))))
            } else if let start = firstSeen[finding.key] {
                if now.timeIntervalSince(start) >= DisplayComparer.secondLookDelay {
                    firstSeen[finding.key] = nil
                    episodes[finding.key] = Episode(since: start)
                    report.incidents.append(finding)
                }
            } else {
                firstSeen[finding.key] = now
            }
        }
        return report
    }

    /// The incidents of one look: each confirmed mismatch is returned once, when it is confirmed.
    mutating func observe(_ findings: [DisplayFinding], at now: Date) -> [DisplayFinding] {
        look(findings, at: now).incidents
    }

    /// True while a difference waits for its second look. Confirmed problems do not count: they are
    /// reported on each look but do not schedule a faster one.
    var hasPending: Bool { !firstSeen.isEmpty }

    /// The song changed: every open episode resolves (with its duration), and pending looks are forgotten.
    @discardableResult
    mutating func reset(at now: Date = Date()) -> [DisplayResolvedLine] {
        let resolved = episodes.keys.sorted().compactMap { key -> DisplayResolvedLine? in
            guard let ep = episodes[key] else { return nil }
            return DisplayResolvedLine(key: key, lastedS: Int(now.timeIntervalSince(ep.since)))
        }
        firstSeen = [:]
        episodes = [:]
        return resolved
    }
}

/// Which engine is sounding, for the watch. The audio closure and the playing check both use this, so they cannot
/// disagree. Burned and stream-rip files play through the engine (the coordinator's `activeBackend` is nil or stale);
/// Apple Music and YouTube rows play through their providers.
enum DisplayAudioOwner: Equatable, Sendable {
    case appleMusic, youtube, engine
}

enum DisplayPlayback {
    static func owner(onAppleMusic: Bool, onYouTube: Bool,
                      appleMusicPlaying: Bool, youtubePlaying: Bool, enginePlaying: Bool) -> DisplayAudioOwner {
        // A YouTube backend left over after a burned row (the local-row start does not clear it): the engine is what sounds.
        if onYouTube && !youtubePlaying && enginePlaying { return .engine }
        if onAppleMusic { return .appleMusic }
        if onYouTube { return .youtube }
        return .engine
    }

    static func isPlaying(onAppleMusic: Bool, onYouTube: Bool,
                          appleMusicPlaying: Bool, youtubePlaying: Bool, enginePlaying: Bool) -> Bool {
        switch owner(onAppleMusic: onAppleMusic, onYouTube: onYouTube, appleMusicPlaying: appleMusicPlaying,
                     youtubePlaying: youtubePlaying, enginePlaying: enginePlaying) {
        case .appleMusic: return appleMusicPlaying
        case .youtube: return youtubePlaying
        case .engine: return enginePlaying
        }
    }
}
