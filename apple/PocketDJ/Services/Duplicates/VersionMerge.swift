import Foundation

/// A song the two versions share as one recording: `kept` is the base's member, `other` the one that is not listed.
struct SameRecording: Equatable, Sendable {
    var kept: String
    var other: String
}

/// What the judge needs about a song: its identity (name, artist, album, Apple Music id) and whether it is explicit.
struct SongFacts: Equatable, Sendable {
    var identity: SongDuplicateJudge.Identity
    var explicit: Bool
}

/// Merge unique, exactly (spec §5). Pure: values in, values out, no store and no UI.
///
/// Member keys: `song:ID`, `album:ID`, `pocket:ID`, `text:TEXT`. A member is matched by occurrence (the n-th `song:X` of
/// the base matches the n-th of the other). A member of the other version that is not matched is either the same
/// recording as a base song (the base's id is kept), left out because the copy removed it, or inserted after its
/// nearest earlier shared neighbour. Every song of every version ends up as a member of the result, as a
/// `sameRecording.other`, or in `leftOutAsRemoved`.
enum VersionMerge {
    struct Options: Equatable, Sendable {
        /// Adds back every song that has a removal record here.
        var putBackRemoved = false
        /// A switch that is on in any version stays on. When false, the base's switches are kept as they are.
        var strictestSettings = true
    }

    struct Result: Equatable, Sendable {
        var content: VersionContent
        var added: Int
        var sameRecording: [SameRecording]
        /// Member keys (`song:ID`, `album:ID`, ...) that were left out because this copy removed them.
        var leftOutAsRemoved: [String]
        /// Switches that stayed on only because another version had them on: "cleanOnly", "blackOnly".
        var settingsKept: [String]
    }

    static func merge(base: VersionContent, others: [VersionContent], removedKeys: Set<String>,
                      facts: (String) -> SongFacts?, options: Options) -> Result {
        var known: [String: SongFacts] = [:]
        for content in [base] + others {
            for id in songIds(in: content) {
                if known[id] == nil, let f = facts(id) { known[id] = f }
            }
        }
        var context = Context(removedKeys: removedKeys, facts: known, options: options)
        var content = base
        for other in others {
            content = mergeOne(base: content, other: other, context: &context)
        }
        return Result(content: content, added: context.added, sameRecording: context.sameRecording,
                      leftOutAsRemoved: unique(context.leftOut), settingsKept: unique(context.settingsKept))
    }

    // MARK: - Keys and alignment (shared with VersionDiff)

    /// The member key of a playlist node, or nil for a chapter or anything that carries no member id.
    static func memberKey(_ node: PlaylistNode) -> String? {
        switch node.kind {
        case .song: return node.songId.map { "song:" + $0 }
        case .album: return node.albumId.map { "album:" + $0 }
        case .pocket: return node.pocketId.map { "pocket:" + $0 }
        case .text: return "text:" + (node.text ?? "")
        case .sequence: return nil
        }
    }

    /// `key#n` for the n-th occurrence of each key; nil stays nil (never matches).
    static func occurrenceKeys(_ keys: [String?]) -> [String?] {
        var seen: [String: Int] = [:]
        return keys.map { key -> String? in
            guard let key = key else { return nil }
            let n = seen[key, default: 0]
            seen[key] = n + 1
            return "\(key)#\(n)"
        }
    }

    /// Pairs chapters: by node id first, then by name, each base chapter used once.
    /// Returns the matched (base index, other index) pairs and the other indices with no partner.
    static func pairChapters(_ base: [PlaylistNode], _ other: [PlaylistNode]) -> (matched: [(Int, Int)], unmatched: [Int]) {
        var used = Set<Int>()
        var matched: [(Int, Int)] = []
        var unmatched: [Int] = []
        for (oi, theirs) in other.enumerated() {
            let byId = base.indices.first { !used.contains($0) && base[$0].nodeId == theirs.nodeId }
            let byName = base.indices.first { !used.contains($0) && (base[$0].name ?? "") == (theirs.name ?? "") }
            if let bi = byId ?? byName {
                used.insert(bi)
                matched.append((bi, oi))
            } else {
                unmatched.append(oi)
            }
        }
        return (matched, unmatched)
    }

    // MARK: - Private

    private struct Context {
        var removedKeys: Set<String>
        var facts: [String: SongFacts]
        var options: Options
        var added = 0
        var sameRecording: [SameRecording] = []
        var leftOut: [String] = []
        var settingsKept: [String] = []
    }

    private static func mergeOne(base: VersionContent, other: VersionContent, context: inout Context) -> VersionContent {
        var out = base
        if let bp = base.playlist, let op = other.playlist {
            out.playlist = mergePlaylist(bp, op, context: &context)
        } else if let bk = base.pocket, let ok = other.pocket {
            out.pocket = mergePocket(bk, ok, context: &context)
        } else {
            // Different kinds never merge. The caller only passes versions of one kind.
            return base
        }
        out.pockets = mergePockets(base.pockets, other.pockets, context: &context)
        out.items = mergeItems(base.items, other.items)
        return out
    }

    private static func mergePlaylist(_ base: Playlist, _ other: Playlist, context: inout Context) -> Playlist {
        var out = base
        out.description = mergeText(base.description, other.description)
        out.targetMs = base.targetMs ?? other.targetMs
        out.cleanOnly = switchMerge(base.cleanOnly, other.cleanOnly, "cleanOnly", context: &context)
        out.blackOnly = switchMerge(base.blackOnly, other.blackOnly, "blackOnly", context: &context)

        let pairs = pairChapters(base.sequences, other.sequences)
        var sequences = base.sequences
        for (bi, oi) in pairs.matched {
            var chapter = sequences[bi]
            let theirs = other.sequences[oi]
            chapter.children = mergeLeaves(base: chapter.children ?? [], other: theirs.children ?? [], context: &context)
            chapter.note = mergeText(chapter.note, theirs.note)
            chapter.targetMs = chapter.targetMs ?? theirs.targetMs
            sequences[bi] = chapter
        }
        // A chapter only the other version has goes at the end, whole. Removed songs still are not brought back.
        for oi in pairs.unmatched {
            var chapter = other.sequences[oi]
            chapter.children = wholeChapter(chapter.children ?? [], context: &context)
            sequences.append(chapter)
        }
        out.sequences = sequences
        return out
    }

    private static func mergeLeaves(base: [PlaylistNode], other: [PlaylistNode], context: inout Context) -> [PlaylistNode] {
        var merged = base
        let baseKeys = occurrenceKeys(base.map(memberKey))
        let otherKeys = occurrenceKeys(other.map(memberKey))

        var baseIndex: [String: Int] = [:]
        for (i, key) in baseKeys.enumerated() {
            if let key = key { baseIndex[key] = i }
        }
        var matchOf = [Int?](repeating: nil, count: other.count)
        var used = Set<Int>()
        for (oi, key) in otherKeys.enumerated() {
            if let key = key, let bi = baseIndex[key] {
                matchOf[oi] = bi
                used.insert(bi)
            }
        }

        var candidates: [(slot: Int, songId: String)] = []
        for (i, node) in base.enumerated() where node.kind == .song {
            if let songId = node.songId { candidates.append((slot: i, songId: songId)) }
        }
        let recordings = RecordingIndex(candidates: candidates, facts: context.facts)

        var anchor = -1
        var inserts: [Int: [PlaylistNode]] = [:]
        for (oi, theirs) in other.enumerated() {
            if let bi = matchOf[oi] {
                anchor = bi
                merged[bi].repeatCount = maxCount(merged[bi].repeatCount, theirs.repeatCount)
                merged[bi].note = mergeText(merged[bi].note, theirs.note)
                continue
            }
            if theirs.kind == .song, let songId = theirs.songId,
               let bi = recordings.match(songId, excluding: used) {
                used.insert(bi)
                anchor = bi
                context.sameRecording.append(SameRecording(kept: "song:" + (base[bi].songId ?? ""), other: "song:" + songId))
                continue
            }
            if let key = memberKey(theirs), context.removedKeys.contains(key), !context.options.putBackRemoved {
                context.leftOut.append(key)
                continue
            }
            inserts[anchor, default: []].append(theirs)
            context.added += 1
        }

        var out: [PlaylistNode] = inserts[-1] ?? []
        for i in merged.indices {
            out.append(merged[i])
            out += inserts[i] ?? []
        }
        return out
    }

    private static func wholeChapter(_ leaves: [PlaylistNode], context: inout Context) -> [PlaylistNode] {
        var kept: [PlaylistNode] = []
        for leaf in leaves {
            if let key = memberKey(leaf), context.removedKeys.contains(key), !context.options.putBackRemoved {
                context.leftOut.append(key)
                continue
            }
            kept.append(leaf)
            context.added += 1
        }
        return kept
    }

    private static func mergePocket(_ base: Pocket, _ other: Pocket, context: inout Context) -> Pocket {
        var out = base
        out.description = mergeText(base.description, other.description)
        out.cleanOnly = switchMerge(base.cleanOnly, other.cleanOnly, "cleanOnly", context: &context)
        out.blackOnly = switchMerge(base.blackOnly, other.blackOnly, "blackOnly", context: &context)
        out.songIds = unionIds(base.songIds, other.songIds, prefix: "song:", recording: true, context: &context)
        out.albumIds = unionIds(base.albumIds, other.albumIds, prefix: "album:", recording: false, context: &context)
        out.childPocketIds = unionIds(base.childPocketIds, other.childPocketIds, prefix: "pocket:", recording: false, context: &context)
        out.notes = mergeNotes(base.notes, other.notes)
        for (songId, count) in other.songRepeats where out.songIds.contains(songId) {
            out.songRepeats[songId] = max(out.songRepeats[songId] ?? 1, count)
        }
        return out
    }

    /// Set semantics: a member is in the result once. Same recording and removal rules as the playlist.
    private static func unionIds(_ base: [String], _ other: [String], prefix: String, recording: Bool,
                                 context: inout Context) -> [String] {
        var out = base
        var present = Set(base)
        var used = Set<Int>()
        let index: RecordingIndex? = recording
            ? RecordingIndex(candidates: base.enumerated().map { (slot: $0.offset, songId: $0.element) }, facts: context.facts)
            : nil
        for id in other where !present.contains(id) {
            present.insert(id)
            if let index = index, let slot = index.match(id, excluding: used) {
                used.insert(slot)
                context.sameRecording.append(SameRecording(kept: prefix + base[slot], other: prefix + id))
                continue
            }
            if context.removedKeys.contains(prefix + id), !context.options.putBackRemoved {
                context.leftOut.append(prefix + id)
                continue
            }
            out.append(id)
            context.added += 1
        }
        return out
    }

    /// Pockets with the same id merge; a pocket only the other version has is added whole (spec §5, rule 1).
    private static func mergePockets(_ base: [Pocket], _ other: [Pocket], context: inout Context) -> [Pocket] {
        var out = base
        for theirs in other {
            if let i = out.firstIndex(where: { $0.id == theirs.id }) {
                out[i] = mergePocket(out[i], theirs, context: &context)
            } else {
                out.append(theirs)
                context.added += 1
            }
        }
        return out
    }

    private static func mergeItems(_ base: PortableItems.Payload, _ other: PortableItems.Payload) -> PortableItems.Payload {
        var out = base
        var songIds = Set(base.songs.map(\.id))
        for song in other.songs where !songIds.contains(song.id) {
            out.songs.append(song)
            songIds.insert(song.id)
        }
        var albumIds = Set(base.albums.map(\.id))
        for album in other.albums where !albumIds.contains(album.id) {
            out.albums.append(album)
            albumIds.insert(album.id)
        }
        return out
    }

    private static func mergeNotes(_ base: [PocketNote], _ other: [PocketNote]) -> [PocketNote] {
        var out = base
        var texts = Set(base.map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) })
        var ids = Set(base.map(\.id))
        for note in other {
            let text = note.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if text.isEmpty || texts.contains(text) { continue }
            var copy = note
            if ids.contains(copy.id) { copy.id = CollectionsFactory.newPocketNoteId() }
            ids.insert(copy.id)
            texts.insert(text)
            out.append(copy)
        }
        return out
    }

    /// On in either version stays on (when strictest). Records the switch when only the other version had it.
    private static func switchMerge(_ base: Bool?, _ other: Bool?, _ name: String, context: inout Context) -> Bool? {
        guard context.options.strictestSettings else { return base }
        if other == true && base != true {
            context.settingsKept.append(name)
            return true
        }
        return base
    }

    /// Equal: one. One empty: the other. Different: both, base first, on separate lines.
    static func mergeText(_ base: String?, _ other: String?) -> String? {
        let left = base ?? "", right = other ?? ""
        if right.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return base }
        if left.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return other }
        if left == right { return base }
        return left + "\n" + right
    }

    private static func maxCount(_ a: Int?, _ b: Int?) -> Int? {
        guard let b = b else { return a }
        guard let a = a else { return b }
        return max(a, b)
    }

    private static func songIds(in content: VersionContent) -> Set<String> {
        var out = Set(content.items.songs.map(\.id))
        func collect(_ nodes: [PlaylistNode]) {
            for node in nodes {
                if let songId = node.songId { out.insert(songId) }
                if let children = node.children { collect(children) }
            }
        }
        if let playlist = content.playlist { collect(playlist.sequences) }
        for pocket in [content.pocket].compactMap({ $0 }) + content.pockets {
            out.formUnion(pocket.songIds)
        }
        return out
    }

    private static func unique(_ values: [String]) -> [String] {
        var seen = Set<String>()
        return values.filter { seen.insert($0).inserted }
    }
}

/// Finds the base song that is the same recording as a given song. Buckets by name and artist prefix and by
/// Apple Music id, so a 5,000-row merge does not judge every pair. A song the judge calls the same recording
/// must share a bucket: the bucket is the first three letters of the name and of the artist.
private struct RecordingIndex {
    private let facts: [String: SongFacts]
    private var buckets: [String: [(slot: Int, songId: String)]] = [:]
    private var appleIds: [String: [(slot: Int, songId: String)]] = [:]

    init(candidates: [(slot: Int, songId: String)], facts: [String: SongFacts]) {
        self.facts = facts
        for candidate in candidates {
            guard let f = facts[candidate.songId] else { continue }
            buckets[Self.bucket(f.identity), default: []].append(candidate)
            if let apple = f.identity.appleMusicId { appleIds[apple, default: []].append(candidate) }
        }
    }

    /// The lowest slot not in `used` whose song is the same recording, or nil.
    func match(_ songId: String, excluding used: Set<Int>) -> Int? {
        guard let mine = facts[songId] else { return nil }
        var pool = buckets[Self.bucket(mine.identity)] ?? []
        if let apple = mine.identity.appleMusicId { pool += appleIds[apple] ?? [] }
        var best: Int?
        for candidate in pool where !used.contains(candidate.slot) {
            if let current = best, current <= candidate.slot { continue }
            guard let theirs = facts[candidate.songId], theirs.explicit == mine.explicit,
                  SongDuplicateJudge.isDuplicate(mine.identity, theirs.identity) else { continue }
            best = candidate.slot
        }
        return best
    }

    static func bucket(_ identity: SongDuplicateJudge.Identity) -> String {
        String(normalized(identity.name).prefix(3)) + "|" + String(normalized(identity.artist).prefix(3))
    }

    private static func normalized(_ text: String) -> String {
        String(text.lowercased().filter { $0.isLetter || $0.isNumber })
    }
}
