import Foundation

// Display telemetry: the state timeline (docs/design/display-telemetry.md §4).
//
// A bounded in-memory history of what changed and when. It is written to the log only with an
// incident or a problem report. Plain values only, no UI and no network.

struct DisplayTimelineEntry: Equatable, Sendable {
    let at: Date
    let text: String
}

/// Ring buffer of the last `capacity` entries. Oldest entries fall off first.
struct DisplayTimeline: Sendable {
    static let capacity = 300
    /// Longest entry kept, so a long title cannot grow the buffer.
    static let maxTextLength = 160

    private(set) var entries: [DisplayTimelineEntry] = []

    mutating func append(_ text: String, at now: Date) {
        entries.append(DisplayTimelineEntry(at: now, text: DisplayRedact.clean(text, limit: Self.maxTextLength)))
        if entries.count > Self.capacity {
            entries.removeFirst(entries.count - Self.capacity)
        }
    }

    /// The last `count` entries as "HH:mm:ss.SSS text" lines, oldest first.
    func lines(last count: Int = DisplayTimeline.capacity) -> [String] {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        f.locale = Locale(identifier: "en_US_POSIX")
        return entries.suffix(count).map { "\(f.string(from: $0.at)) \($0.text)" }
    }
}

/// Removes anything the logs must never carry: web addresses, tokens and very long values.
/// Song ids and titles already appear in the logs, so they pass through.
enum DisplayRedact {
    static func clean(_ raw: String, limit: Int) -> String {
        var s = raw.replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "\r", with: " ")
        // Anything that looks like a web or file address is cut at the scheme.
        for scheme in ["https://", "http://", "file://"] {
            while let r = s.range(of: scheme, options: .caseInsensitive) {
                let tail = s[r.lowerBound...]
                let end = tail.firstIndex(where: { $0 == " " || $0 == "," || $0 == ")" }) ?? tail.endIndex
                s.replaceSubrange(r.lowerBound..<end, with: "<url>")
            }
        }
        if s.count > limit { s = String(s.prefix(limit)) + "…" }
        return s
    }
}
