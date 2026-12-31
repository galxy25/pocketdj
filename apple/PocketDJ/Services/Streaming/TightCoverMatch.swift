import Foundation

/// Decides whether a catalog album is the SAME album as an on-device album, for cover art only.
/// Rule: a wrong cover is worse than a blank one, so the match is tight.
///
/// Two cover-only keys, both keeping letters and numbers in every script (never the old
/// ShazamCatalogMatch.norm, which dropped every parenthetical, so "(Blue Album)" and
/// "(Green Album)" collapsed to one string):
///  • `key` (SONG titles and artists): drops only explicit edition tails (`editionWords`).
///  • `albumKey` (ALBUM titles): also drops "- EP", "(Deluxe Version)", "(Super Deluxe)" and
///    trailing "Deluxe Edition" words, so naming near-misses of one album still agree.
///    Singles, DJ mixes, karaoke, instrumentals, live and commentary albums keep their words.
enum TightCoverMatch {
    /// Words that name a version of a recording. Only words inside a "(…)", "[…]" or
    /// " - …" tail count as markers, so "Live and Let Die" is not a live version.
    static let versionWords: Set<String> = [
        "live", "remix", "instrumental", "clean", "explicit", "remaster", "remastered",
        "acoustic", "demo", "mono", "stereo", "edit", "radio", "version", "mix", "deluxe",
        "extended", "reprise", "karaoke", "unplugged", "session", "alternate", "alternative",
        "bonus", "single", "anniversary", "edition", "reissue", "rework", "dub", "acapella",
    ]

    /// Song edition words. A bracketed or dash tail made only of these (and numbers) is dropped
    /// from the song `key`. The version markers still have to agree, so "(Live)" or "(Remix)"
    /// can never be dropped this way.
    static let editionWords: Set<String> = [
        "deluxe", "edition", "remaster", "remastered", "expanded", "original", "bonus", "anniversary",
    ]

    /// Album edition words: a bracketed or dash tail made only of these is dropped from the
    /// `albumKey`. "ep" is here so "X - EP" matches "X"; "single" is deliberately NOT here.
    static let albumEditionWords: Set<String> = [
        "deluxe", "super", "version", "edition", "expanded", "remaster", "remastered", "bonus",
        "anniversary", "ep",
    ]

    /// Plain trailing words dropped from an album title ("B'Day Deluxe Edition" → "B'Day").
    static let albumTrailingEditionWords: Set<String> = ["deluxe", "super", "version", "edition", "expanded"]

    /// Synonyms folded to one spelling so "Remastered" and "Remaster" agree.
    private static let synonyms: [String: String] = [
        "remastered": "remaster", "remixed": "remix", "reissued": "reissue", "live": "live",
    ]

    /// Cover-only SONG key: case and diacritics folded, explicit song edition tails removed, then
    /// only letters and numbers (any script) kept. Brackets, volume numbers and non-Latin letters
    /// survive. May be empty when the input has no letters or numbers.
    static func key(_ raw: String) -> String {
        let folded = fold(raw)
        return alnum(stripTails(folded, words: editionWords))
    }

    /// Cover-only ALBUM key: the song key's rules plus the album naming variants (see the header).
    /// Falls back to the plain key when the cleanup would leave nothing.
    static func albumKey(_ raw: String) -> String {
        let folded = fold(raw)
        var text = stripTails(folded, words: albumEditionWords)
        var words = text.split(separator: " ").map(String.init)
        // Only a title that ends in a plain word (not ")" or "]") loses its trailing edition words.
        if let last = words.last, last.last?.isLetter == true {
            while words.count > 1, let w = words.last, albumTrailingEditionWords.contains(w) {
                words.removeLast()
            }
        }
        text = words.joined(separator: " ")
        let cleaned = alnum(text)
        return cleaned.isEmpty ? key(raw) : cleaned
    }

    /// The version markers named by the tails of `raw`, folded and sorted for comparison.
    static func versionMarkers(_ raw: String) -> Set<String> {
        let folded = fold(raw)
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

    /// Same SONG recording: same song key for the title, same song key for the artist, same version
    /// markers. An empty key never matches.
    static func matches(title: String, artist: String,
                        candidateTitle: String, candidateArtist: String) -> Bool {
        let t = key(title)
        let a = key(artist)
        guard !t.isEmpty, !a.isEmpty else { return false }
        guard t == key(candidateTitle), a == key(candidateArtist) else { return false }
        return versionMarkers(title) == versionMarkers(candidateTitle)
    }

    /// Same ALBUM: same album key for the title and the same song key for the artist. An empty
    /// key never matches.
    static func matchesAlbum(title: String, artist: String,
                             candidateTitle: String, candidateArtist: String) -> Bool {
        let t = albumKey(title)
        let a = key(artist)
        guard !t.isEmpty, !a.isEmpty else { return false }
        return t == albumKey(candidateTitle) && a == key(candidateArtist)
    }

    /// True when our album and a catalog album title are the same album. A missing or empty
    /// catalog album title is never the same album.
    static func isSameAlbum(ourAlbumTitle: String, catalogAlbumTitle: String?) -> Bool {
        guard let catalogAlbumTitle else { return false }
        let ours = albumKey(ourAlbumTitle)
        return !ours.isEmpty && ours == albumKey(catalogAlbumTitle)
    }

    // MARK: helpers

    private static func fold(_ raw: String) -> String {
        raw.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "en_US"))
    }

    private static func alnum(_ text: String) -> String {
        let kept = text.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }
        return String(String.UnicodeScalarView(kept))
    }

    /// Removes a trailing " - …" tail and every "(…)" / "[…]" group whose words are all in `words`
    /// (numbers ignored).
    private static func stripTails(_ folded: String, words: Set<String>) -> String {
        var text = folded
        if let dash = text.range(of: " - ", options: .backwards),
           isTail(String(text[dash.upperBound...]), words: words) {
            text = String(text[..<dash.lowerBound])
        }
        guard let regex = try? NSRegularExpression(pattern: "\\([^()]*\\)|\\[[^\\[\\]]*\\]") else {
            return text
        }
        let ns = text as NSString
        var result = text
        for match in regex.matches(in: text, range: NSRange(location: 0, length: ns.length)).reversed() {
            let whole = ns.substring(with: match.range)
            let inner = String(whole.dropFirst().dropLast())
            if isTail(inner, words: words), let r = Range(match.range, in: result) {
                result.removeSubrange(r)
            }
        }
        return result
    }

    /// True when every word of `tail` is in `words` (or a number), and at least one is a word.
    private static func isTail(_ tail: String, words: Set<String>) -> Bool {
        let all = tail.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
        let letterWords = all.filter { !$0.allSatisfy(\.isNumber) }
        return !letterWords.isEmpty && letterWords.allSatisfy { words.contains($0) }
    }
}

/// How sure a played catalog track is the on-device song, and so may speak for its ALBUM's cover.
enum ArtworkCertainty: Equatable {
    /// The played track carries the song's own catalog id. That proves the SONG, not the album,
    /// so the album title must still match (`catalogAlbumTitle`).
    case ownCatalogId(catalogAlbumTitle: String?)
    /// Title and artist match strictly; the catalog album title must also match ours.
    case strictSongMatch(catalogAlbumTitle: String?)
    /// The played song is an `am:` song: its album record came from that same catalog id, so the
    /// album is exempt from the title check.
    case amSong
    /// A loose first-search hit: it may be shown for that play, never saved.
    case loose

    /// May this play's cover be saved as the cover of our album `ourAlbumTitle`?
    func mayStoreAlbumCover(ourAlbumTitle: String) -> Bool {
        switch self {
        case .ownCatalogId(let catalogAlbumTitle), .strictSongMatch(let catalogAlbumTitle):
            return TightCoverMatch.isSameAlbum(ourAlbumTitle: ourAlbumTitle,
                                               catalogAlbumTitle: catalogAlbumTitle)
        case .amSong:
            return true
        case .loose:
            return false
        }
    }
}
