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

/// One layer's account of what is playing. `at` is when that layer last published or changed.
struct DisplayLayer: Equatable, Sendable {
    var songId: String?
    var title: String?
    /// The album whose picture is drawn (or published). Never the requested one.
    var coverAlbumId: String?
    var at: Date
}

/// What a visible view COMMITTED. Filled by `.reportsShown` from the view's own state, never by
/// reading the model at compare time (otherwise the comparer could never catch the bug).
struct DisplayShown: Equatable, Sendable {
    var surface: DisplaySurface
    var songId: String?
    var title: String?
    var coverAlbumId: String?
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
    enum Kind: String, Sendable, Hashable { case mismatch, missing }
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

    /// Compare every visible surface and every other layer to the model.
    /// - Parameters:
    ///   - model: `SetlistPlayer.queue[index]` as read by the caller (nil when nothing is queued).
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
        // Nothing queued means nothing should be on screen. Nothing to compare against.
        guard let model, let modelSong = model.songId else { return [] }
        var out: [DisplayFinding] = []

        // Visible surfaces. The details sheet belongs to the song it was opened for, so it is
        // never compared against the model.
        for surface in DisplaySurface.allCases where visible.contains(surface) && surface != .details {
            guard let report = shown.last(where: { $0.surface == surface }) else {
                out.append(DisplayFinding(kind: .missing, place: surface.rawValue, field: nil,
                                          expected: modelSong, actual: nil))
                continue
            }
            if expect.deckHeld && surface == .deck && report.songId != modelSong {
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

    /// A lock-screen card or widget may publish only a title, so the title is the fallback when
    /// there is no song id. Artwork is compared as well when the layer reports an album.
    private static func layerFinding(_ layer: DisplayLayer, _ model: DisplayLayer,
                                     _ name: DisplayLayerName) -> DisplayFinding? {
        if let id = layer.songId, let mid = model.songId, id != mid {
            return DisplayFinding(kind: .mismatch, place: name.rawValue, field: .song,
                                  expected: mid, actual: id)
        }
        if let t = model.title, let s = layer.title, t != s {
            return DisplayFinding(kind: .mismatch, place: name.rawValue, field: .title,
                                  expected: t, actual: s)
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
        if report.songId != modelSong {
            return [DisplayFinding(kind: .mismatch, place: surface.rawValue, field: .song,
                                   expected: modelSong, actual: report.songId ?? "none")]
        }
        var out: [DisplayFinding] = []
        if let t = model.title, let s = report.title, t != s {
            out.append(DisplayFinding(kind: .mismatch, place: surface.rawValue, field: .title,
                                      expected: t, actual: s))
        }
        if let c = model.coverAlbumId, let s = report.coverAlbumId, c != s {
            out.append(DisplayFinding(kind: .mismatch, place: surface.rawValue, field: .cover,
                                      expected: c, actual: s))
        }
        return out
    }
}

/// Keeps a finding only when a second look, `DisplayComparer.secondLookDelay` seconds later,
/// still sees the same problem. A late update clears the pending entry, so it never counts.
struct DisplayLookTracker: Sendable {
    private var firstSeen: [String: Date] = [:]
    /// Keys already confirmed. They are not reported again until the problem goes away.
    private var confirmed: Set<String> = []

    mutating func observe(_ findings: [DisplayFinding], at now: Date) -> [DisplayFinding] {
        let currentKeys = Set(findings.map(\.key))
        // A problem that is gone is forgotten, so it can confirm again later if it returns.
        firstSeen = firstSeen.filter { currentKeys.contains($0.key) }
        confirmed = confirmed.intersection(currentKeys)

        var out: [DisplayFinding] = []
        for finding in findings where !confirmed.contains(finding.key) {
            if let start = firstSeen[finding.key] {
                if now.timeIntervalSince(start) >= DisplayComparer.secondLookDelay {
                    confirmed.insert(finding.key)
                    out.append(finding)
                }
            } else {
                firstSeen[finding.key] = now
            }
        }
        return out
    }

    /// Forget everything, for example when the song changes or the app comes back.
    mutating func reset() {
        firstSeen = [:]
        confirmed = []
    }
}
