import Foundation

/// One side of a duplicate group: the library copy, the imported file, a stored version, or the removals a
/// sync left behind. `contentKey` is taken when the version is built and checked again before anything is written.
struct CollectionVersion: Identifiable, Equatable, Sendable {
    enum Origin: Equatable, Sendable {
        case library
        case importedFile
        /// A clash, a delete, or a stored version. `key` is the conflict key from `CollectionsSyncMerge.conflictKey`.
        case conflict(key: String)
        /// Situation D: the copy as it stands, built from the removal entries.
        case removals(keys: [String])
    }

    let id: String
    var origin: Origin
    /// The live collection this version belongs to. nil for a file.
    var collectionId: String?
    var content: VersionContent
    var changedAt: Double?
    /// false: the version was written by a newer build and cannot be shown or used here.
    var readable: Bool
    let contentKey: String
    /// For a `.conflict` origin: true when the entry is a stored version (reason "version"), false for a sync clash.
    var isStored: Bool

    init(id: String, origin: Origin, collectionId: String?, content: VersionContent,
         changedAt: Double? = nil, readable: Bool = true, isStored: Bool = false) {
        self.id = id
        self.origin = origin
        self.collectionId = collectionId
        self.content = content
        self.changedAt = changedAt
        self.readable = readable
        self.contentKey = content.contentKey
        self.isStored = isStored
    }

    /// A sync clash: a conflict entry that is not a stored version. Its switches are not forced on the library copy.
    var isClash: Bool {
        if case .conflict = origin { return !isStored }
        return false
    }
}

enum DuplicateReason: String, Equatable, Sendable {
    case importConflict, syncClash, removed, deleted, sameSource, identical, sameName
}

/// Copies that the screen puts side by side. For an import the survivor is the library copy and `versions`
/// starts with it, then the file. `importedFile` carries the parsed file so `resolve` does not parse twice.
struct DuplicateGroup: Identifiable, Equatable {
    let id: String
    var kind: CollectionImportKind
    var reason: DuplicateReason
    var survivorId: String?
    var versions: [CollectionVersion]
    var importedFile: ParsedCollectionImport?

    var needsReview: Bool { reason != .sameName }
    /// True when one of the versions is a sync clash (see `CollectionVersion.isClash`).
    var hasSyncClash: Bool { versions.contains { $0.isClash } }
}
