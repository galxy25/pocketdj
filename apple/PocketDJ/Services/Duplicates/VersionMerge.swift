import Foundation

/// A song the two versions share as one recording: `kept` is the base's member, `other` the one that is not listed.
struct SameRecording: Equatable, Sendable {
    var kept: String
    var other: String
}

/// What the matcher needs about a song: its identity (name, artist, album, Apple Music id) and its explicit flag.
/// `explicit` nil means unknown: an unknown flag matches another unknown flag, and never an explicit or a clean one.
struct SongFacts: Equatable, Sendable {
    var identity: SongDuplicateJudge.Identity
    var explicit: Bool?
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
        var prepared: [String: Prepared] = [:]
        for content in [base] + others {
            for id in songIds(in: content) where prepared[id] == nil {
                if let f = facts(id) { prepared[id] = Prepared(f) }
            }
        }
        var context = Context(removedKeys: removedKeys, prepared: prepared, options: options)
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

    /// Pairs chapters: by node id, then by name, then by content overlap (a renamed chapter that shares a member with an
    /// unpaired base chapter). Each base chapter is used once. Returns the matched (base index, other index) pairs and the
    /// other indices with no partner.
    static func pairChapters(_ base: [PlaylistNode], _ other: [PlaylistNode]) -> (matched: [(Int, Int)], unmatched: [Int]) {
        var used = Set<Int>()
        var pairs: [(Int, Int)] = []
        var pending: [Int] = []
        for (oi, theirs) in other.enumerated() {
            let byId = base.indices.first { !used.contains($0) && base[$0].nodeId == theirs.nodeId }
            let byName = base.indices.first { !used.contains($0) && (base[$0].name ?? "") == (theirs.name ?? "") }
            if let bi = byId ?? byName {
                used.insert(bi)
                pairs.append((bi, oi))
            } else {
                pending.append(oi)
            }
        }
        var unmatched: [Int] = []
        for oi in pending {
            let mine = chapterMemberKeys(other[oi])
            var best: Int?
            var bestShared = 0
            for bi in base.indices where !used.contains(bi) {
                let shared = chapterMemberKeys(base[bi]).intersection(mine).count
                if shared > bestShared {
                    best = bi
                    bestShared = shared
                }
            }
            if let bi = best {
                used.insert(bi)
                pairs.append((bi, oi))
            } else {
                unmatched.append(oi)
            }
        }
        return (pairs.sorted { $0.1 < $1.1 }, unmatched)
    }

    /// The member keys of a chapter's leaves.
    private static func chapterMemberKeys(_ chapter: PlaylistNode) -> Set<String> {
        Set((chapter.children ?? []).compactMap(memberKey))
    }

    /// The content with ids taken from the library where it is the same thing: a matched chapter takes the library's node id,
    /// and a matched leaf takes the id of the library leaf with the same member key. Nothing else changes. This keeps the
    /// survivor's ids, so a later sync reads the write as the same chapters and songs (spec §7.3).
    static func adoptIds(_ content: Playlist, from library: Playlist) -> Playlist {
        var out = content
        for (bi, fi) in pairChapters(library.sequences, content.sequences).matched {
            var chapter = out.sequences[fi]
            chapter.nodeId = library.sequences[bi].nodeId
            chapter.children = adoptLeafIds(library.sequences[bi].children ?? [], chapter.children ?? [])
            out.sequences[fi] = chapter
        }
        return out
    }

    private static func adoptLeafIds(_ library: [PlaylistNode], _ leaves: [PlaylistNode]) -> [PlaylistNode] {
        let libraryKeys = occurrenceKeys(library.map(memberKey))
        let leafKeys = occurrenceKeys(leaves.map(memberKey))
        var nodeIdByKey: [String: String] = [:]
        for (i, key) in libraryKeys.enumerated() {
            if let key = key { nodeIdByKey[key] = library[i].nodeId }
        }
        return leaves.enumerated().map { i, leaf in
            var out = leaf
            if let key = leafKeys[i], let id = nodeIdByKey[key] { out.nodeId = id }
            return out
        }
    }

    /// Maps a content's embedded pockets onto the library pockets they are the same as, and rewrites every reference to them
    /// (chapter nodes, child pocket lists). Same content key (the planner's `CollectionFingerprint.pocket`) is the same
    /// pocket. A pocket with no content match is also the same as a library pocket of the same name and kind whose songs
    /// already include all of its songs (a merge already took them in), so re-running a merge finds it again. Pockets
    /// with no match keep their ids.
    static func alignPockets(_ content: VersionContent, libraryPockets: [Pocket]) -> VersionContent {
        guard !content.pockets.isEmpty else { return content }
        var libraryByKey: [String: String] = [:]
        for lp in libraryPockets {
            let key = contentKey(lp, among: libraryPockets)
            if libraryByKey[key] == nil { libraryByKey[key] = lp.id }
        }
        var map: [String: String] = [:]
        for fp in content.pockets {
            if let target = libraryByKey[contentKey(fp, among: content.pockets)] { map[fp.id] = target }
        }
        for fp in content.pockets where map[fp.id] == nil && !fp.songIds.isEmpty {
            if let lp = libraryPockets.first(where: { covers($0, fp) }) {
                map[fp.id] = lp.id
            }
        }
        guard !map.isEmpty else { return content }
        var out = content
        out.pockets = content.pockets.map { remapped($0, map) }
        if var playlist = content.playlist {
            playlist.sequences = remapNodes(playlist.sequences, map)
            out.playlist = playlist
        }
        if let pocket = content.pocket { out.pocket = remapped(pocket, map) }
        return out
    }

    /// A library pocket covers a file pocket when it has the file pocket's name and kind, and every song, album, child,
    /// note and repeat count the file's has (a repeat count at least as large).
    private static func covers(_ library: Pocket, _ file: Pocket) -> Bool {
        library.name == file.name && library.kind == file.kind
            && Set(file.songIds).isSubset(of: Set(library.songIds))
            && Set(file.albumIds).isSubset(of: Set(library.albumIds))
            && Set(file.childPocketIds).isSubset(of: Set(library.childPocketIds))
            && file.notes.allSatisfy { library.notes.contains($0) }
            && file.songRepeats.allSatisfy { (library.songRepeats[$0.key] ?? 1) >= $0.value }
    }

    /// The content key the planner uses for a pocket: its content and the child pockets it references.
    private static func contentKey(_ pocket: Pocket, among pockets: [Pocket]) -> String {
        // Every descendant, not only the direct children: a grandchild that differs is a different pocket.
        var children: [Pocket] = []
        var seen: Set<String> = [pocket.id]
        var queue = pocket.childPocketIds
        while let id = queue.popLast() {
            guard seen.insert(id).inserted, let child = pockets.first(where: { $0.id == id }) else { continue }
            children.append(child)
            queue += child.childPocketIds
        }
        return CollectionFingerprint.pocket(pocket, children: children)
    }

    private static func remapped(_ pocket: Pocket, _ map: [String: String]) -> Pocket {
        var out = pocket
        if let target = map[pocket.id] { out.id = target }
        out.childPocketIds = pocket.childPocketIds.map { map[$0] ?? $0 }
        return out
    }

    private static func remapNodes(_ nodes: [PlaylistNode], _ map: [String: String]) -> [PlaylistNode] {
        nodes.map { node in
            var out = node
            if let pocketId = node.pocketId, let target = map[pocketId] { out.pocketId = target }
            if let children = node.children { out.children = remapNodes(children, map) }
            return out
        }
    }

    /// A file's content on the library's object: the library's own fields (Apple Music playlist id, folder, sync direction,
    /// source links, recs, last played, created at) stay, and only the content fields come from the file. A pocket is the
    /// same: its library object, with the file's content.
    static func onLibraryShell(_ content: VersionContent, library: VersionContent) -> VersionContent {
        var out = content
        if let lp = library.playlist, let cp = content.playlist {
            var p = lp
            p.name = cp.name
            p.description = cp.description
            p.targetMs = cp.targetMs
            p.sequences = cp.sequences
            p.cleanOnly = cp.cleanOnly
            p.blackOnly = cp.blackOnly
            out.playlist = p
        }
        if let lk = library.pocket, let ck = content.pocket {
            out.pocket = pocketShell(ck, lk)
        }
        let libraryPockets = Dictionary(library.pockets.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        out.pockets = content.pockets.map { child in libraryPockets[child.id].map { pocketShell(child, $0) } ?? child }
        return out
    }

    private static func pocketShell(_ content: Pocket, _ library: Pocket) -> Pocket {
        var out = library
        out.name = content.name
        out.kind = content.kind
        out.description = content.description
        out.songIds = content.songIds
        out.albumIds = content.albumIds
        out.childPocketIds = content.childPocketIds
        out.notes = content.notes
        out.songRepeats = content.songRepeats
        out.cleanOnly = content.cleanOnly
        out.blackOnly = content.blackOnly
        return out
    }

    /// Switches on in the library stay on in the content (library OR content). Returns the names that were turned on.
    static func carryLibrarySwitches(_ content: VersionContent, library: VersionContent) -> (VersionContent, [String]) {
        var out = content
        var kept: [String] = []
        if var p = out.playlist, let lp = library.playlist {
            if lp.cleanOnly == true, p.cleanOnly != true { p.cleanOnly = true; kept.append("cleanOnly") }
            if lp.blackOnly == true, p.blackOnly != true { p.blackOnly = true; kept.append("blackOnly") }
            out.playlist = p
        }
        if var k = out.pocket, let lk = library.pocket {
            if lk.cleanOnly == true, k.cleanOnly != true { k.cleanOnly = true; kept.append("cleanOnly") }
            if lk.blackOnly == true, k.blackOnly != true { k.blackOnly = true; kept.append("blackOnly") }
            out.pocket = k
        }
        return (out, unique(kept))
    }

    // MARK: - Private

    /// A song's comparable parts, computed once per song. The regex work happens here, not for each pair.
    fileprivate struct Prepared {
        let key: String
        let album: String?
        let apple: String?
        let explicit: Bool?
        let releaseKey: String?
        let artists: Set<String>
        let feat: Set<String>?
        let bucket: String

        init(_ facts: SongFacts) {
            let id = facts.identity
            key = SongDuplicateJudge.key(name: id.name, artist: id.artist)
            let album = id.album.map(SongDuplicateJudge.loose)
            self.album = (album?.isEmpty ?? true) ? nil : album
            apple = (id.appleMusicId?.isEmpty ?? true) ? nil : id.appleMusicId
            explicit = facts.explicit
            releaseKey = SongDuplicateJudge.releaseKey(id)
            artists = SongDuplicateJudge.artistTokens(name: id.name, artist: id.artist)
            feat = SongDuplicateJudge.featTokens(name: id.name)
            bucket = Prepared.squash(id.name) + "|" + Prepared.squash(id.artist)
        }

        /// Lower-cased letters and digits of the judge's normalized text, first three of each part: the bucket.
        private static func squash(_ text: String) -> String {
            String(String(SongDuplicateJudge.normalized(text).lowercased().filter { $0.isLetter || $0.isNumber }).prefix(3))
        }
    }

    /// Same recording (spec §5). Tier 1: the same title and artist AND the same album or the same Apple Music id. Tier 2:
    /// the judge's same-release rule. An unknown explicit flag matches only an unknown one.
    fileprivate static func sameRecording(_ a: Prepared, _ b: Prepared) -> Bool {
        guard a.explicit == b.explicit else { return false }
        let sameAlbum = a.album != nil && a.album == b.album
        let sameApple = a.apple != nil && a.apple == b.apple
        if a.key == b.key && (sameAlbum || sameApple) { return true }
        guard let ka = a.releaseKey, ka == b.releaseKey else { return false }
        if let ia = a.apple, let ib = b.apple, ia != ib { return false }
        if a.artists.isDisjoint(with: b.artists) { return false }
        if let fa = a.feat, let fb = b.feat, !fa.isEmpty, !fb.isEmpty, fa.isDisjoint(with: fb) { return false }
        return true
    }

    private struct Context {
        var removedKeys: Set<String>
        var prepared: [String: Prepared]
        var options: Options
        var added = 0
        var sameRecording: [SameRecording] = []
        var leftOut: [String] = []
        var settingsKept: [String] = []
        /// Occurrences of each member the base playlist holds, whole playlist (any chapter), not yet matched. An other-side
        /// occurrence that finds one left here is the same member, so it is not added again (spec §5.4: the larger count).
        var budget: [String: Int] = [:]
        /// The note and the larger repeat count of the other side's copies that were not added again (the member is held
        /// elsewhere in the base). They are kept on the base's first occurrence of the member (`applyCarried`).
        var carried: [String: (note: String?, repeatCount: Int?)] = [:]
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
        context.budget = [:]
        context.carried = [:]
        for chapter in base.sequences {
            for leaf in chapter.children ?? [] {
                if let key = memberKey(leaf) { context.budget[key, default: 0] += 1 }
            }
        }

        let pairs = pairChapters(base.sequences, other.sequences)
        // Same-chapter matches are spent first, in every matched chapter, before any other-side occurrence is checked against
        // the budget: a member the base holds in one chapter does not swallow the other side's copy in a chapter that matches.
        for (bi, oi) in pairs.matched {
            spendSameChapterMatches(base: base.sequences[bi].children ?? [], other: other.sequences[oi].children ?? [], context: &context)
        }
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
        applyCarried(&sequences, carried: context.carried)
        out.sequences = sequences
        return out
    }

    /// Takes one budget occurrence for each other-side leaf that matches a base leaf of the same chapter (the same member).
    private static func spendSameChapterMatches(base: [PlaylistNode], other: [PlaylistNode], context: inout Context) {
        let baseKeys = Set(occurrenceKeys(base.map(memberKey)).compactMap { $0 })
        // Matched by occurrence, spent by member: the budget counts copies of a member, not occurrence names.
        let theirs = other.map(memberKey)
        for (i, occurrence) in occurrenceKeys(theirs).enumerated() {
            if let occurrence, baseKeys.contains(occurrence), let key = theirs[i] { context.budget[key, default: 0] -= 1 }
        }
    }

    /// Keeps the note and the larger repeat count of a skipped other-side copy: they go to the base's first occurrence of
    /// the member, so a moved chapter does not drop them.
    private static func carry(_ node: PlaylistNode, key: String, context: inout Context) {
        let prior = context.carried[key]
        context.carried[key] = (mergeText(prior?.note, node.note), maxCount(prior?.repeatCount, node.repeatCount))
    }

    private static func applyCarried(_ sequences: inout [PlaylistNode], carried: [String: (note: String?, repeatCount: Int?)]) {
        var pending = carried
        for ci in sequences.indices {
            guard var children = sequences[ci].children else { continue }
            for li in children.indices {
                guard let key = memberKey(children[li]), let c = pending[key] else { continue }
                children[li].note = mergeText(children[li].note, c.note)
                children[li].repeatCount = maxCount(children[li].repeatCount, c.repeatCount)
                pending[key] = nil
            }
            sequences[ci].children = children
        }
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
        let recordings = RecordingIndex(candidates: candidates, prepared: context.prepared)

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
                // The same recording: the base's node stays and takes the other's note and the larger repeat count.
                used.insert(bi)
                anchor = bi
                merged[bi].repeatCount = maxCount(merged[bi].repeatCount, theirs.repeatCount)
                merged[bi].note = mergeText(merged[bi].note, theirs.note)
                context.sameRecording.append(SameRecording(kept: "song:" + (base[bi].songId ?? ""), other: "song:" + songId))
                continue
            }
            if let key = memberKey(theirs), context.removedKeys.contains(key), !context.options.putBackRemoved {
                context.leftOut.append(key)
                continue
            }
            if let key = memberKey(theirs), (context.budget[key] ?? 0) > 0 {
                // The base already holds this member in another chapter: the same member, not a second one.
                context.budget[key, default: 0] -= 1
                carry(theirs, key: key, context: &context)
                continue
            }
            inserts[anchor, default: []].append(theirs)
            if theirs.kind == .song { context.added += 1 }   // `added` counts songs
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
            if let key = memberKey(leaf), (context.budget[key] ?? 0) > 0 {
                context.budget[key, default: 0] -= 1
                carry(leaf, key: key, context: &context)
                continue
            }
            kept.append(leaf)
            if leaf.kind == .song { context.added += 1 }
        }
        return kept
    }

    private static func mergePocket(_ base: Pocket, _ other: Pocket, context: inout Context) -> Pocket {
        var out = base
        out.description = mergeText(base.description, other.description)
        out.cleanOnly = switchMerge(base.cleanOnly, other.cleanOnly, "cleanOnly", context: &context)
        out.blackOnly = switchMerge(base.blackOnly, other.blackOnly, "blackOnly", context: &context)
        let songs = unionIds(base.songIds, other.songIds, prefix: "song:", recording: true, context: &context)
        out.songIds = songs.ids
        out.albumIds = unionIds(base.albumIds, other.albumIds, prefix: "album:", recording: false, context: &context).ids
        out.childPocketIds = unionIds(base.childPocketIds, other.childPocketIds, prefix: "pocket:", recording: false,
                                      context: &context).ids
        out.notes = mergeNotes(base.notes, other.notes)
        // A repeat count follows its song: a same-recording song's count goes to the base's song.
        for (songId, count) in other.songRepeats {
            let target = songs.aliases[songId] ?? songId
            guard out.songIds.contains(target) else { continue }
            out.songRepeats[target] = max(out.songRepeats[target] ?? 1, count)
        }
        return out
    }

    /// Set semantics: a member is in the result once. Same recording and removal rules as the playlist. `aliases` maps
    /// each other-side id that was taken as a base song's same recording to that base song's id.
    private static func unionIds(_ base: [String], _ other: [String], prefix: String, recording: Bool,
                                 context: inout Context) -> (ids: [String], aliases: [String: String]) {
        var out = base
        var present = Set(base)
        var used = Set<Int>()
        var aliases: [String: String] = [:]
        let index: RecordingIndex? = recording
            ? RecordingIndex(candidates: base.enumerated().map { (slot: $0.offset, songId: $0.element) }, prepared: context.prepared)
            : nil
        for id in other where !present.contains(id) {
            present.insert(id)
            if let index = index, let slot = index.match(id, excluding: used) {
                used.insert(slot)
                aliases[id] = base[slot]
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
        return (out, aliases)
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

    /// Equal: one. One empty: the other. Different: base first, then each line of the other that the base does not already
    /// have, on its own line. Running it again with the same other adds nothing.
    static func mergeText(_ base: String?, _ other: String?) -> String? {
        let left = base ?? "", right = other ?? ""
        if right.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return base }
        if left.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return other }
        var lines = left.components(separatedBy: "\n")
        var seen = Set(lines.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) })
        for line in right.components(separatedBy: "\n") {
            let key = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if key.isEmpty || seen.contains(key) { continue }
            seen.insert(key)
            lines.append(line)
        }
        return lines.joined(separator: "\n")
    }

    private static func maxCount(_ a: Int?, _ b: Int?) -> Int? {
        guard let b = b else { return a }
        guard let a = a else { return b }
        return max(a, b)
    }

    /// Every song id a version names: its items, its chapters' songs, and its pockets' songs.
    static func songIds(in content: VersionContent) -> Set<String> {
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

/// Finds the base song that is the same recording as a given song. Buckets by the squashed name and artist prefixes and by
/// Apple Music id, so a 5,000-row merge does not judge every pair. A bucket miss can only keep a song that a merge would
/// have dropped as a twin, never lose one: the song is then added.
fileprivate struct RecordingIndex {
    private let prepared: [String: VersionMerge.Prepared]
    private var buckets: [String: [(slot: Int, songId: String)]] = [:]
    private var appleIds: [String: [(slot: Int, songId: String)]] = [:]

    init(candidates: [(slot: Int, songId: String)], prepared: [String: VersionMerge.Prepared]) {
        self.prepared = prepared
        for candidate in candidates {
            guard let p = prepared[candidate.songId] else { continue }
            buckets[p.bucket, default: []].append(candidate)
            if let apple = p.apple { appleIds[apple, default: []].append(candidate) }
        }
    }

    /// The lowest slot not in `used` whose song is the same recording, or nil.
    func match(_ songId: String, excluding used: Set<Int>) -> Int? {
        guard let mine = prepared[songId] else { return nil }
        let byApple = mine.apple.flatMap { appleIds[$0] } ?? []
        var best: Int?
        for pool in [buckets[mine.bucket] ?? [], byApple] {
            for candidate in pool where !used.contains(candidate.slot) {
                if let current = best, current <= candidate.slot { continue }
                guard let theirs = prepared[candidate.songId], VersionMerge.sameRecording(mine, theirs) else { continue }
                best = candidate.slot
            }
        }
        return best
    }
}
