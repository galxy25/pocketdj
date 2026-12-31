import Foundation
import Observation

// ============================================================================
// MARK: - Compare versions: the screen's logic, without the screen
// ============================================================================
//
// Spec: docs/design/playlist-duplicates.md §3 and §5. Plain values in, rows and outcomes out. The store is reached
// only through `DuplicateCompareStore`, so the tests can use a fake. Rows are built once per pair of versions and
// per filter; the views read them and never derive anything in their bodies.

/// A song in the live library, as the screen and the merge preview need it.
struct DuplicateLiveSong: Equatable, Sendable {
    var name: String
    var artist: String
    var appleMusicId: String?
    var explicit: Bool
}

/// What the Compare screen reaches in the store. `CollectionsStore` conforms in `CollectionsStore+DuplicateScreens.swift`.
@MainActor
protocol DuplicateCompareStore: AnyObject {
    func resolve(_ group: DuplicateGroup, _ action: DuplicateAction) async -> DuplicateOutcome
    @discardableResult func undoVersion(_ key: String) -> [String]?
    func removedMemberKeys(kind: CollectionImportKind, id: String) -> Set<String>
    func libraryVersion(kind: CollectionImportKind, id: String) -> CollectionVersion?
    func libraryCopyVersion(kind: CollectionImportKind, id: String) -> CollectionVersion?
    func liveSong(_ id: String) -> DuplicateLiveSong?
}

// MARK: Names

/// Titles, artists and song facts for every id on screen. Built on the main actor; plain data afterwards.
struct DuplicateNames: Equatable, Sendable {
    struct SongName: Equatable, Sendable {
        var title: String
        var artist: String
    }

    var songs: [String: SongName] = [:]
    var albums: [String: String] = [:]
    var pockets: [String: String] = [:]
    var facts: [String: SongFacts] = [:]

    /// Live library first, as the merge's judge does. A song only in the file uses the file's own data and counts as clean.
    static func build(contents: [VersionContent], live: (String) -> DuplicateLiveSong?) -> DuplicateNames {
        var names = DuplicateNames()
        for content in contents {
            for song in content.items.songs where names.facts[song.id] == nil {
                names.songs[song.id] = SongName(title: song.name, artist: song.artist)
                names.facts[song.id] = SongFacts(
                    identity: SongDuplicateJudge.Identity(name: song.name, artist: song.artist, album: nil,
                                                          appleMusicId: song.appleMusicId),
                    explicit: false)
            }
            for album in content.items.albums { names.albums[album.id] = album.name }
            for pocket in content.pockets + [content.pocket].compactMap({ $0 }) { names.pockets[pocket.id] = pocket.name }
        }
        for id in songIds(in: contents) {
            guard let s = live(id) else { continue }
            names.songs[id] = SongName(title: s.name, artist: s.artist)
            names.facts[id] = SongFacts(
                identity: SongDuplicateJudge.Identity(name: s.name, artist: s.artist, album: nil, appleMusicId: s.appleMusicId),
                explicit: s.explicit)
        }
        return names
    }

    /// Every song id in the contents, walking chapters and pockets.
    static func songIds(in contents: [VersionContent]) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        func add(_ id: String) { if seen.insert(id).inserted { out.append(id) } }
        for content in contents {
            for song in content.items.songs { add(song.id) }
            var stack = content.playlist?.sequences ?? []
            while let node = stack.popLast() {
                if node.kind == .song, let id = node.songId { add(id) }
                stack += node.children ?? []
            }
            for pocket in content.pockets + [content.pocket].compactMap({ $0 }) {
                for id in pocket.songIds { add(id) }
            }
        }
        return out
    }
}

// MARK: Rows

/// One line on the screen. `words` is the mark in plain words, for the row and for VoiceOver.
struct DuplicateCompareRow: Identifiable, Equatable, Sendable {
    let id: String
    let chapter: String
    /// True on the first visible row of a chapter. A pocket has no chapter, so its header is empty and not drawn.
    var startsChapter: Bool
    let title: String
    let detail: String
    let mark: VersionDiff.Row.Mark
    let words: String

    var isDifference: Bool { mark != .both }
}

enum DuplicateCompareRows {
    /// How the marks read. Comparing: "Only here" is the selected version's. Merged: "Added from …" is the other
    /// version's; a base item the merge left out reads "Left out: removed here".
    enum Wording: Equatable, Sendable {
        case comparing
        case merged(addedFrom: String)
    }

    static func rows(_ selected: VersionContent, _ compared: VersionContent, names: DuplicateNames,
                     wording: Wording) -> [DuplicateCompareRow] {
        let raw = VersionDiff.rows(selected, compared)
        var occurrences: [String: Int] = [:]
        var out: [DuplicateCompareRow] = []
        out.reserveCapacity(raw.count)
        var lastChapter: String?
        for row in raw {
            let slot = "\(row.chapter)|\(row.key)"
            let occurrence = occurrences[slot, default: 0]
            occurrences[slot] = occurrence + 1
            let described = describe(row.key, names: names)
            out.append(DuplicateCompareRow(
                id: "\(slot)|\(occurrence)", chapter: row.chapter, startsChapter: row.chapter != lastChapter,
                title: described.title, detail: described.detail, mark: row.mark,
                words: words(row.mark, wording)))
            lastChapter = row.chapter
        }
        return out
    }

    /// The rows the list shows: all of them, or only the differences, with chapter headers placed again.
    static func visible(_ rows: [DuplicateCompareRow], differencesOnly: Bool) -> [DuplicateCompareRow] {
        var out = differencesOnly ? rows.filter(\.isDifference) : rows
        var lastChapter: String?
        for i in out.indices {
            out[i].startsChapter = out[i].chapter != lastChapter
            lastChapter = out[i].chapter
        }
        return out
    }

    static func describe(_ key: String, names: DuplicateNames) -> (title: String, detail: String) {
        if key.hasPrefix("song:") {
            let id = String(key.dropFirst(5))
            if let song = names.songs[id] { return (song.title, song.artist) }
            return (id, "Song")
        }
        if key.hasPrefix("album:") {
            let id = String(key.dropFirst(6))
            return (names.albums[id] ?? id, "Album")
        }
        if key.hasPrefix("pocket:") {
            let id = String(key.dropFirst(7))
            return (names.pockets[id] ?? id, "Pocket")
        }
        if key.hasPrefix("text:") {
            return (String(key.dropFirst(5)), "Note")
        }
        return ("Unnamed item", "")
    }

    static func words(_ mark: VersionDiff.Row.Mark, _ wording: Wording) -> String {
        switch (mark, wording) {
        case (.both, _): return ""
        case (.onlyLeft, .comparing): return "Only here"
        case (.onlyRight, .comparing): return "Missing here"
        case (.onlyLeft, .merged(let from)): return "Added from " + from
        case (.onlyRight, .merged): return "Left out: removed here"
        }
    }

    static func songCount(_ content: VersionContent) -> Int {
        if let pocket = content.pocket { return pocket.songIds.count }
        var count = 0
        var stack = content.playlist?.sequences ?? []
        while let node = stack.popLast() {
            if node.kind == .song { count += 1 }
            stack += node.children ?? []
        }
        return count
    }

    static func chapterCount(_ content: VersionContent) -> Int {
        content.playlist?.sequences.count ?? 0
    }
}

// MARK: Merge preview

/// What "Merge unique" would save, computed off the main actor and shown on the Merged tab.
struct DuplicateMergePreview: Equatable, Sendable {
    var result: VersionMerge.Result
    var rows: [DuplicateCompareRow]
    /// One plain line per switch that stayed on, e.g. "Clean only stays on. It is on in Imported file."
    var settingLines: [String]
}

// MARK: - The model

@MainActor
@Observable
final class DuplicateCompareModel {
    enum Tab: Equatable, Sendable { case versions, merged }
    enum Filter: Equatable, Sendable { case all, differences }

    /// Gate from `CollectionsStore.versionActionsEnabled`. While false the screen is read-only and the views hide
    /// every action; the model refuses to act as well.
    let actionsEnabled: Bool
    private let store: DuplicateCompareStore

    private(set) var group: DuplicateGroup
    private(set) var names = DuplicateNames()

    /// Indexes into `group.versions`. `selected` is the version on screen; `compared` is the other one the marks use.
    private(set) var selected = 0
    private(set) var compared = 1
    private(set) var tab: Tab = .versions
    private(set) var filter: Filter = .all
    private(set) var putBackRemoved = false

    private(set) var rows: [DuplicateCompareRow] = []
    /// What the list shows for the current tab and filter. Built in `refresh`, so a view body only reads it.
    private(set) var visibleRows: [DuplicateCompareRow] = []
    private(set) var onlyHereCount = 0
    private(set) var missingHereCount = 0
    private(set) var summaryLine = ""
    /// Says what Keep this would change, or which switch the version on screen would turn off.
    private(set) var keepLine = ""
    private(set) var title = ""
    /// Changes whenever the rows are rebuilt, so the view can re-ask for the merge preview.
    private(set) var revision = 0

    /// Index of the version Merge unique starts from. Starts on the library copy.
    private(set) var mergeBaseIndex = 0
    private(set) var preview: DuplicateMergePreview?
    private(set) var isPreviewLoading = false

    /// The line under the buttons after an action: what happened, with Undo when it can be undone.
    private(set) var message: String?
    private(set) var undoKey: String?
    private(set) var keptBoth = false

    init(group: DuplicateGroup, store: DuplicateCompareStore, actionsEnabled: Bool) {
        self.group = group
        self.store = store
        self.actionsEnabled = actionsEnabled
        if group.versions.count < 2 {
            compared = 0
        }
        if let library = group.versions.firstIndex(where: { $0.origin == .library }) {
            mergeBaseIndex = library
        }
        refresh()
    }

    // MARK: Reading

    var canAct: Bool {
        actionsEnabled && !keptBoth && group.versions.count == 2 && group.versions.allSatisfy(\.readable)
    }

    /// The id the resolver takes for a version: "library" for the survivor, "file" for an imported file, and each
    /// other version's own id.
    func versionKey(_ version: CollectionVersion) -> String {
        version.id
    }

    /// Plain words for a version. Two library copies (same name) are told apart by what they hold, not by "This library" twice.
    func label(_ index: Int) -> String {
        guard group.versions.indices.contains(index) else { return "" }
        let version = group.versions[index]
        switch version.origin {
        case .library:
            if version.id == CollectionsStore.libraryVersionId { return "This library" }
            let songs = DuplicateCompareRows.songCount(version.content)
            return "Other copy, \(songs == 1 ? "1 song" : "\(songs) songs")"
        case .importedFile: return "Imported file"
        case .conflict: return "Stored version"
        case .removals: return "Before songs were removed"
        }
    }

    var isMergedTab: Bool { tab == .merged }

    /// Rows for the Merged tab: the merge result read against the base, in the result's order.
    var mergedRows: [DuplicateCompareRow] { preview?.rows ?? [] }

    /// Changes when the merge preview has to be (re)built. 0 off the Merged tab, so the view's task stops there.
    var previewRequest: Int {
        guard tab == .merged else { return 0 }
        return 1 + mergeBaseIndex + (putBackRemoved ? 2 : 0) + 4 * revision
    }

    /// The next (or previous) row that differs, after `id`, wrapping at the ends. Nil when nothing differs.
    func nextDifference(after id: String?, forward: Bool) -> String? {
        let diffs = visibleRows.filter(\.isDifference)
        guard !diffs.isEmpty else { return nil }
        let index = id.flatMap { current in diffs.firstIndex { $0.id == current } }
        guard let index else { return forward ? diffs[0].id : diffs[diffs.count - 1].id }
        let next = forward ? index + 1 : index - 1
        if diffs.indices.contains(next) { return diffs[next].id }
        return forward ? diffs[0].id : diffs[diffs.count - 1].id
    }

    // MARK: Moving

    /// Puts another version on screen. The marks keep comparing with the other one.
    func select(_ index: Int) {
        guard group.versions.indices.contains(index), index != selected else { return }
        pendingRemoval = nil   // the question was about what was on screen
        selected = index
        if compared == index { compared = group.versions.indices.first { $0 != index } ?? index }
        refresh()
    }

    /// Previous or next version, for the arrows and the keyboard.
    func step(by delta: Int) {
        let count = group.versions.count
        guard count > 1 else { return }
        select(((selected + delta) % count + count) % count)
    }

    func showTab(_ tab: Tab) {
        pendingRemoval = nil   // the question was about what was on screen
        self.tab = tab
        if tab == .merged { preview = nil }
        refresh()
    }

    func setFilter(_ filter: Filter) {
        self.filter = filter
        refresh()
    }

    func setPutBackRemoved(_ on: Bool) {
        pendingRemoval = nil   // the question was about what was on screen
        putBackRemoved = on
        preview = nil
        refresh()
    }

    func setMergeBase(_ index: Int) {
        guard group.versions.indices.contains(index) else { return }
        pendingRemoval = nil   // the question was about what was on screen
        mergeBaseIndex = index
        preview = nil
        refresh()
    }

    /// Builds the merge preview off the main actor. Called when the Merged tab shows and when its inputs change.
    func loadPreview() async {
        guard tab == .merged, preview == nil, !isPreviewLoading, group.versions.count == 2 else { return }
        guard let survivor = group.survivorId else { return }
        let base = group.versions[mergeBaseIndex].content
        let otherIndex = mergeBaseIndex == 0 ? 1 : 0
        let other = group.versions[otherIndex].content
        let removed = store.removedMemberKeys(kind: group.kind, id: survivor)
        let facts = names.facts
        let nameTable = names
        // Same flag as the engine: a sync clash never forces the stricter switch; stored versions and imports do.
        let options = VersionMerge.Options(putBackRemoved: putBackRemoved, strictestSettings: !group.hasSyncClash)
        let otherLabel = label(otherIndex)
        isPreviewLoading = true
        let built = await Task.detached(priority: .userInitiated) { () -> DuplicateMergePreview in
            let result = VersionMerge.merge(base: base, others: [other], removedKeys: removed,
                                            facts: { facts[$0] }, options: options)
            // Merged rows are read against the base: "Added from …" is the other version's song.
            let rows = DuplicateCompareRows.rows(result.content, base, names: nameTable,
                                                 wording: .merged(addedFrom: otherLabel))
            var lines: [String] = []
            for key in result.settingsKept {
                let name = key == "blackOnly" ? "Black artists only" : "Clean only"
                lines.append("\(name) stays on. It is on in \(otherLabel).")
            }
            return DuplicateMergePreview(result: result, rows: rows, settingLines: lines)
        }.value
        isPreviewLoading = false
        preview = built
        refresh()
    }

    // MARK: Acting

    /// Merge unique, as shown on the Merged tab. Nothing is written when the versions moved on.
    func mergeUnique() async {
        await request(.merge(baseVersion: versionKey(group.versions[mergeBaseIndex]), putBackRemoved: putBackRemoved))
    }

    /// Keep the version on screen, as it is. Not offered on the Merged tab.
    func keepSelected() async {
        guard tab == .versions else { return }
        await request(.keep(version: versionKey(group.versions[selected])))
    }

    // MARK: Removing the copy

    /// The other live copy: the record that Keep this and Merge unique remove. Nil when there is none.
    var removedCopy: (name: String, songs: Int)? {
        guard let copy = group.versions.first(where: { $0.id.hasPrefix(CollectionsStore.copyVersionPrefix) }) else { return nil }
        return (copy.content.playlist?.name ?? copy.content.pocket?.name ?? "", DuplicateCompareRows.songCount(copy.content))
    }

    /// The line shown on the Merged tab, where the keep line is not: Merge unique removes the copy.
    var mergeRemovalLine: String {
        guard let copy = removedCopy else { return "" }
        return "Merge unique removes the copy \"\(copy.name)\" (\(Self.countPhrase(copy.songs))). Undo brings it back."
    }

    /// In a same-name group, Keep this and Merge unique wait for a confirmation that names the copy. Keep both is the default.
    var confirmsRemoval: Bool { group.reason == .sameName && removedCopy != nil }

    /// The action waiting for the person to confirm, if any.
    private(set) var pendingRemoval: DuplicateAction?

    private func request(_ action: DuplicateAction) async {
        guard canAct else { return }
        if confirmsRemoval {
            pendingRemoval = action
            return
        }
        await apply(action)
    }

    func confirmRemoval() async {
        guard let action = pendingRemoval else { return }
        pendingRemoval = nil
        await apply(action)
    }

    func cancelRemoval() {
        pendingRemoval = nil
    }

    /// The question asked before a removal, naming the copy that goes.
    var confirmationLine: String {
        guard let copy = removedCopy else { return "" }
        return "Remove the copy \"\(copy.name)\" (\(Self.countPhrase(copy.songs)))? Undo brings it back."
    }

    static func countPhrase(_ songs: Int) -> String {
        songs == 1 ? "1 song" : "\(songs) songs"
    }

    func keepBoth() async {
        guard canAct else { return }
        await apply(.keepAll)
    }

    func undo() {
        guard let key = undoKey else { return }
        if store.undoVersion(key) != nil {
            message = "Undone."
            undoKey = nil
            refreshLibrary()
        } else {
            message = "Couldn't undo this. Nothing was changed."
        }
    }

    private func apply(_ action: DuplicateAction) async {
        let copy = removedCopy
        let outcome = await store.resolve(group, action)
        switch outcome {
        case .done(_, let added, let removed, let leftOut, _, let settingsKept, let undo):
            undoKey = undo
            keptBoth = action == .keepAll
            let base = doneMessage(action, added: added, removed: removed, leftOut: leftOut.count,
                                   settingsKept: settingsKept)
            if let copy, action != .keepAll {
                // The copy is gone after this; say so, with the name and songs it had.
                let lead: String
                if case .keep = action { lead = "Kept this version. " } else { lead = base + " " }
                message = lead + "Removed the copy \"\(copy.name)\" (\(Self.countPhrase(copy.songs))). Undo brings it back."
            } else {
                message = base
            }
            refreshLibrary()
        case .changed:
            refreshLibrary()
            message = "This playlist changed while you were comparing. Have another look."
        case .notReadable:
            message = "Update PocketDJ to compare this one. Nothing was changed."
        case .disabled:
            message = nil
        }
        refresh()
    }

    private func doneMessage(_ action: DuplicateAction, added: Int, removed: Int, leftOut: Int,
                             settingsKept: [String]) -> String {
        switch action {
        case .merge:
            var text = "Merged. \(added == 1 ? "1 song" : "\(added) songs") added."
            if leftOut > 0 { text += " \(leftOut == 1 ? "1 song" : "\(leftOut) songs") left out, removed here." }
            if !settingsKept.isEmpty { text += " Switches that were on in either version stayed on." }
            return text
        case .keep(let version):
            return version == CollectionsStore.fileVersionId
                ? "Kept the imported file. Your copy's version is stored for 180 days."
                : "Kept this library copy. The file's version is stored for 180 days."
        case .keepAll:
            return "Kept both. The file is its own playlist now."
        }
    }

    // MARK: Rebuilding

    /// Replaces the library copy with what the store holds now, so the next action checks against current contents.
    /// Re-reads the live copies on screen (the survivor as "library", another live copy as "copy:ID") so a change
    /// made here shows at once. Stored versions are not live and are left as they are.
    private func refreshLibrary() {
        guard let survivor = group.survivorId else { return }
        if let index = group.versions.firstIndex(where: { $0.id == CollectionsStore.libraryVersionId }),
           let fresh = store.libraryVersion(kind: group.kind, id: survivor) {
            group.versions[index] = fresh
        }
        if let index = group.versions.firstIndex(where: { $0.id.hasPrefix(CollectionsStore.copyVersionPrefix) }) {
            let copyId = String(group.versions[index].id.dropFirst(CollectionsStore.copyVersionPrefix.count))
            if let fresh = store.libraryCopyVersion(kind: group.kind, id: copyId) {
                group.versions[index] = fresh
            }
        }
        preview = nil
    }

    private func refresh() {
        guard group.versions.indices.contains(selected) else { return }
        let contents = group.versions.map(\.content)
        names = DuplicateNames.build(contents: contents) { self.store.liveSong($0) }
        if group.versions.count >= 2, compared != selected, group.versions.indices.contains(compared) {
            rows = DuplicateCompareRows.rows(group.versions[selected].content, group.versions[compared].content,
                                             names: names, wording: .comparing)
        } else {
            rows = []
        }
        onlyHereCount = rows.lazy.filter { $0.mark == .onlyLeft }.count
        missingHereCount = rows.lazy.filter { $0.mark == .onlyRight }.count
        visibleRows = tab == .merged ? mergedRows : DuplicateCompareRows.visible(rows, differencesOnly: filter == .differences)
        summaryLine = makeSummary()
        keepLine = makeKeepLine()
        title = contents.lazy.compactMap { $0.playlist?.name ?? $0.pocket?.name }.first ?? ""
        revision += 1
    }

    private func makeSummary() -> String {
        guard group.versions.indices.contains(selected) else { return "" }
        let content = group.versions[selected].content
        let songs = DuplicateCompareRows.songCount(content)
        var parts = ["\(songs == 1 ? "1 song" : "\(songs) songs")"]
        if content.playlist != nil {
            let chapters = DuplicateCompareRows.chapterCount(content)
            parts.append(chapters == 1 ? "1 chapter" : "\(chapters) chapters")
        }
        if let changed = group.versions[selected].changedAt, changed > 0 {
            let date = Date(timeIntervalSince1970: changed / 1000)
            parts.append("changed " + date.formatted(.dateTime.month(.abbreviated).day()))
        }
        return parts.joined(separator: " · ")
    }

    /// Plain words for what Keep this does. Keep on the library copy changes nothing in it; keep on the file replaces it.
    private func makeKeepLine() -> String {
        guard group.versions.count == 2 else { return "" }
        var lines: [String] = []
        let selectedId = group.versions[selected].id
        if let copy = removedCopy {
            // Keep this and Merge unique remove the other live copy, whichever side is selected. Say so, with its name.
            let noun = group.kind == .pocket ? "pocket" : "playlist"
            let gone = "the copy \"\(copy.name)\" (\(Self.countPhrase(copy.songs)))"
            if selectedId == CollectionsStore.libraryVersionId {
                lines.append("Keep this removes \(gone). Undo brings it back.")
            } else {
                lines.append("Keep this makes your main \(noun) take this copy's songs and removes \(gone). Undo brings it back.")
            }
        } else if selectedId == CollectionsStore.libraryVersionId {
            lines.append("Nothing in your copy changes. The file's version is stored for 180 days.")
        } else {
            lines.append("Your copy takes the file's contents: \(onlyHereCount) added, \(missingHereCount) removed. "
                + "Your copy's version is stored for 180 days.")
        }
        // A switch on in the other version stays on, whichever version is kept (spec §5.8). Say so.
        let other = group.versions[compared].content
        let here = group.versions[selected].content
        // A sync clash never forces a switch on, so nothing stays on there.
        for (name, switchKey) in [("Black artists only", "blackOnly"), ("Clean only", "cleanOnly")] where !group.hasSyncClash {
            if Self.switchOn(other, switchKey) && !Self.switchOn(here, switchKey) {
                lines.append("\(name) stays on. It is on in \(label(compared)).")
            }
        }
        return lines.joined(separator: " ")
    }

    static func switchOn(_ content: VersionContent, _ key: String) -> Bool {
        if let playlist = content.playlist {
            return key == "blackOnly" ? playlist.blackOnly == true : playlist.cleanOnly == true
        }
        if let pocket = content.pocket {
            return key == "blackOnly" ? pocket.blackOnly == true : pocket.cleanOnly == true
        }
        return false
    }
}
