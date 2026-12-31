import Foundation

/// Decides whether a catalog album is the SAME album as an on-device album, for cover art only.
/// Rule: a wrong cover is worse than a blank one, so the match is tight. Titles must be equal
/// after the usual cleanup (case, diacritics, punctuation, parenthetical and dash tails), the
/// artists must be equal after the same cleanup, and the version markers (live, remix,
/// instrumental, clean, remaster, and so on) must agree on both sides.
enum TightCoverMatch {
    /// Words that name a version of a recording. Only words inside a "(…)", "[…]" or
    /// " - …" tail count as markers, so "Live and Let Die" is not a live version.
    static let versionWords: Set<String> = [
        "live", "remix", "instrumental", "clean", "explicit", "remaster", "remastered",
        "acoustic", "demo", "mono", "stereo", "edit", "radio", "version", "mix", "deluxe",
        "extended", "reprise", "karaoke", "unplugged", "session", "alternate", "alternative",
        "bonus", "single", "anniversary", "edition", "reissue", "rework", "dub", "acapella",
    ]

    /// Synonyms folded to one spelling so "Remastered" and "Remaster" agree.
    private static let synonyms: [String: String] = [
        "remastered": "remaster", "remixed": "remix", "reissued": "reissue", "live": "live",
    ]

    /// The version markers named by the tails of `raw`, folded and sorted for comparison.
    static func versionMarkers(_ raw: String) -> Set<String> {
        let folded = raw.folding(options: [.diacriticInsensitive, .caseInsensitive],
                                 locale: Locale(identifier: "en_US"))
        var tails: [String] = []
        for open in ["(", "["] {
            let close = open == "(" ? ")" : "]"
            var rest = Substring(folded)
            while let start = rest.range(of: open) {
                let after = rest[start.upperBound...]
                if let end = after.range(of: close) {
                    tails.append(String(after[..<end.lowerBound]))
                    rest = after[end.upperBound...]
                } else {
                    tails.append(String(after)); break
                }
            }
        }
        if let dash = folded.range(of: " - ") {
            tails.append(String(folded[dash.upperBound...]))
        }
        var markers = Set<String>()
        for tail in tails {
            let words = tail.components(separatedBy: CharacterSet.alphanumerics.inverted)
            for w in words where versionWords.contains(w) {
                markers.insert(synonyms[w] ?? w)
            }
        }
        return markers
    }

    /// Same recording: same cleaned title, same cleaned artist, same version markers.
    static func matches(title: String, artist: String,
                        candidateTitle: String, candidateArtist: String) -> Bool {
        let t = ShazamCatalogMatch.norm(title)
        let a = ShazamCatalogMatch.norm(artist)
        guard !t.isEmpty, !a.isEmpty else { return false }
        guard t == ShazamCatalogMatch.norm(candidateTitle),
              a == ShazamCatalogMatch.norm(candidateArtist) else { return false }
        return versionMarkers(title) == versionMarkers(candidateTitle)
    }
}
