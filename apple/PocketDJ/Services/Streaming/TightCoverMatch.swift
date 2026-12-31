import Foundation

/// Decides whether a catalog album is the SAME album as an on-device album, for cover art only.
/// Rule: a wrong cover is worse than a blank one, so the match is tight. Titles must be equal
/// after the cover-only cleanup (`key`), the artists must be equal after the same cleanup, and
/// the version markers (live, remix, instrumental, clean, remaster, and so on) must agree on
/// both sides.
///
/// `key` is NOT `ShazamCatalogMatch.norm`: that one drops every parenthetical and every
/// non-a-z0-9 character, so "Weezer (Blue Album)" and "Weezer (Green Album)" (or "Vol. 1" and
/// "Vol. 2", or two non-Latin titles) would collapse to the same string. `key` keeps letters and
/// numbers in every script, and removes only the explicit edition tails in `editionWords`.
enum TightCoverMatch {
    /// Words that name a version of a recording. Only words inside a "(…)", "[…]" or
    /// " - …" tail count as markers, so "Live and Let Die" is not a live version.
    static let versionWords: Set<String> = [
        "live", "remix", "instrumental", "clean", "explicit", "remaster", "remastered",
        "acoustic", "demo", "mono", "stereo", "edit", "radio", "version", "mix", "deluxe",
        "extended", "reprise", "karaoke", "unplugged", "session", "alternate", "alternative",
        "bonus", "single", "anniversary", "edition", "reissue", "rework", "dub", "acapella",
    ]

    /// Edition words that do not change which album a song is on. A bracketed or dash tail made
    /// only of these words (and numbers, such as a year) is dropped from the `key`. The version
    /// markers still have to agree, so "(Live)" or "(Remix)" can never be dropped this way.
    static let editionWords: Set<String> = [
        "deluxe", "edition", "remaster", "remastered", "expanded", "original", "bonus", "anniversary",
    ]

    /// Synonyms folded to one spelling so "Remastered" and "Remaster" agree.
    private static let synonyms: [String: String] = [
        "remastered": "remaster", "remixed": "remix", "reissued": "reissue", "live": "live",
    ]

    /// Cover-only comparison key: case and diacritics folded, explicit edition tails removed,
    /// then only letters and numbers (any script) kept. Brackets, volume numbers and non-Latin
    /// letters all survive. May be empty when the input has no letters or numbers.
    static func key(_ raw: String) -> String {
        let folded = raw.folding(options: [.diacriticInsensitive, .caseInsensitive],
                                 locale: Locale(identifier: "en_US"))
        let kept = stripEditionTails(folded).unicodeScalars.filter {
            CharacterSet.alphanumerics.contains($0)
        }
        return String(String.UnicodeScalarView(kept))
    }

    /// Removes "(…)", "[…]" and " - …" tails whose words are all edition words (numbers ignored).
    private static func stripEditionTails(_ folded: String) -> String {
        var text = folded
        // Trailing " - …" tail.
        if let dash = text.range(of: " - ", options: .backwards),
           isEditionTail(String(text[dash.upperBound...])) {
            text = String(text[..<dash.lowerBound])
        }
        // Bracketed groups, innermost-first is unnecessary: they never nest in catalog titles.
        guard let regex = try? NSRegularExpression(pattern: "\\([^()]*\\)|\\[[^\\[\\]]*\\]") else {
            return text
        }
        let ns = text as NSString
        var result = text
        for match in regex.matches(in: text, range: NSRange(location: 0, length: ns.length)).reversed() {
            let whole = ns.substring(with: match.range)
            let inner = String(whole.dropFirst().dropLast())
            if isEditionTail(inner), let r = Range(match.range, in: result) {
                result.removeSubrange(r)
            }
        }
        return result
    }

    /// True when every word of `tail` is an edition word (or a number), and at least one is.
    private static func isEditionTail(_ tail: String) -> Bool {
        let words = tail.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
        let letterWords = words.filter { !$0.allSatisfy(\.isNumber) }
        return !letterWords.isEmpty && letterWords.allSatisfy { editionWords.contains($0) }
    }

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

    /// Same recording: same cover key for the title, same cover key for the artist, same version
    /// markers. An empty key never matches, so two titles with no letters or digits never match.
    static func matches(title: String, artist: String,
                        candidateTitle: String, candidateArtist: String) -> Bool {
        let t = key(title)
        let a = key(artist)
        guard !t.isEmpty, !a.isEmpty else { return false }
        guard t == key(candidateTitle), a == key(candidateArtist) else { return false }
        return versionMarkers(title) == versionMarkers(candidateTitle)
    }
}

extension TightCoverMatch {
    /// True when our album and a catalog album are the same album, by the cover-only key (so a
    /// "(Deluxe Edition)" on either side still matches, but "(Live)" or "Greatest Hits" does not).
    /// A missing or empty catalog album title is never the same album.
    static func isSameAlbum(ourAlbumTitle: String, catalogAlbumTitle: String?) -> Bool {
        guard let catalogAlbumTitle else { return false }
        let ours = key(ourAlbumTitle)
        return !ours.isEmpty && ours == key(catalogAlbumTitle)
    }
}

/// How sure a played catalog track is the on-device song, and so may speak for its ALBUM's cover.
enum ArtworkCertainty: Equatable {
    /// The played track is the song's own catalog id, so its album is the one we index.
    case ownCatalogId
    /// Title and artist match strictly. The played track's album title must also match ours
    /// before its cover is saved (a single, a compilation or a soundtrack can share the title).
    case strictSongMatch(catalogAlbumTitle: String?)
    /// A loose first-search hit: it may be shown for that play, never saved.
    case loose

    /// May this play's cover be saved as the cover of our album `ourAlbumTitle`?
    func mayStoreAlbumCover(ourAlbumTitle: String) -> Bool {
        switch self {
        case .ownCatalogId:
            return true
        case .strictSongMatch(let catalogAlbumTitle):
            return TightCoverMatch.isSameAlbum(ourAlbumTitle: ourAlbumTitle,
                                               catalogAlbumTitle: catalogAlbumTitle)
        case .loose:
            return false
        }
    }
}
