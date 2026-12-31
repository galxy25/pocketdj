# Duplicate playlists: compare, merge or choose

The owner's words: *"we need to handle cases where there are duplicate by giving the user the option to merge (unique)
or choose which version to accept being able to toggle back and forth and inspect all items easily to make that
decisions"*

Related: `playlist-sync-merge.md` (conflicts, member records, restores), `pocketdj-cli.md` ("collections import").

Status: design only. Nothing here is built. Code facts were read from this branch at `d594a25b`; nothing was compiled
or run. Anything marked **unverified** was not checked in the code. Paths are under `apple/PocketDJ/` unless they
start with `apple/` or `docs/`.

## 1. The recommendation

One screen, **Compare versions**, for every kind of duplicate. You flip between versions in place; the list does not
jump, because a song missing from the version on screen leaves a labelled gap. One more tab, **Merged**, shows exactly
what Merge unique would produce. Three buttons finish it. Closing it changes nothing.

```
 ✕            Compare versions              ⋯
 Family BBQ
 [ This iPhone ][ Imported file ][ Merged ]          ← flip: tap, swipe, or ← →
 184 songs · 6 chapters · changed Dec 12
 9 only here · 4 missing here · 3 moved · 1 note differs
 [ All songs | Differences (17) ]                    ← both keep the scroll position

 CHAPTER 1  Arrivals
   Golden Lady                     Stevie Wonder
 + Before I Let Go                 Maze              Only here
 ┄ Lovely Day                      Bill Withers      Missing here
 ↕ Outstanding                     The Gap Band      Moved: 4th here, 11th in the other
 ✎ Joy and Pain                    Maze              Note differs ▸
 ──────────────────────────────────────────────
 [ Keep both ]   [ Keep this ]   [ Merge unique ]
```

Why this:

- **It answers "which one?" by looking, not by reading a report.** Flipping with every row held in place shows a
  difference the way flipping between two photos does.
- **Merged is a tab, not a promise.** The preview is the value that gets saved.
- **It adds no new store.** The replaced version goes into the `conflicts` list that already syncs, with a "resolved"
  mark (§7). Getting it back opens this same screen.

Rejected, one line each:

- *Pick song by song (a merge editor):* 200 decisions in place of one. Merge, then edit the playlist as usual.
- *Merge automatically when two copies look alike:* a guess on someone's playlist. Identical copies are still one tap.
- *A separate trash or history file:* a second thing to sync, expire and explain.
- *A sheet that opens when sync finds a clash:* interrupts, and makes sync feel broken.

## 2. What counts as a duplicate

| Situation | Data that exists today | Missing | Shown as |
|---|---|---|---|
| **A. Import, same source, changed.** The file's source id matches a copy here, contents differ | `importSourceId` / `importFingerprint` on the copy; the planner returns `.conflict(.changedSinceImport)` (`CollectionImportPlanner.swift:276`) | Only the *first* same-source copy is compared. Song lists stop at 20 (`:274`), so the notice cannot show everything. The parsed file has it all, but only in memory | Compare, from the import notice |
| **B. Import, matches an unstamped collection** by id or by name | `.conflict(.differentContent)` (same function, step 2) | As A | As A |
| **C. Sync, both sides changed the same field** | A `conflicts` entry `{kind, id, at, payload}`; `payload` is the losing copy in full (`CollectionsSyncMerge.swift:1593`). The copy in place already holds the songs of both sides; only a clash of single values, or a stale copy, makes an entry (`resolveBoth`, `:829`) | No screen reads `syncConflicts` (`CollectionsStore.swift:72`). No way to mark one settled: deleting it here is undone by the union with the cloud's copy | "To review" |
| **D. Sync removed something from a recently restored playlist** | Entries with `reason: "removal"` (one per lost member) or `"delete"` (whole copy), kept 180 days (`:1411`, `:1433`, `:1475`) | As C. A removal entry is one song, not a version | "To review": a version is built from the current copy plus the lost songs, each put back after the member its entry names in `after` |
| **E. Same playlist imported on two devices** | Both copies sync in, with different ids and the same `importSourceId` | Nothing looks for it. Two ids never merge | "To review" |
| **F. The original and its own returned export** | One copy's `importSourceId` equals the other's `id` | As E | "To review" |
| **G. Identical twins** | Equal `CollectionFingerprint` (which includes the name) | Computed only during an import | "To review", summary "These two are identical" |
| **H. Same name, nothing else in common** | The names | It is weak evidence: two "Party" playlists may be meant | Listed under **Same name**, never counted (§11, decision 1) |

Two things are deliberately *not* evidence:

- **The same Apple Music link.** The push folds same-named collections into one Apple Music playlist and stamps that
  id on all of them (`PlaylistAppleMusicSync.swift:203`), so a shared link says little more than a shared name.
- **A collections `.json` or a full backup.** Those merge by id (`CollectionsStore.swift:3016`). This design leaves
  that alone.

**One planner gap to close.** The fingerprint leaves out Clean only and Black artists only, so a file that differs
from your copy only by a *stricter* switch is reported as "already imported" and the switch is dropped silently.
`plan` must return a conflict when the file has either switch on and the matching copy does not. The fingerprint
itself does not change (stored ones would stop matching).

**Pockets: in.** They use the same planner, store and merge code, and playlists contain them. **Setlists: out.** A
setlist is a frozen take; several per playlist are normal. Setlist and folder clash entries stay stored as they are
today, uncounted and unshown.

## 3. The screen

### 3.1 Versions

- Labels say where a version came from: **This library**, **Imported file**, **Other device's copy** (entries do not
  record a device name, so none is claimed), **Before 12 songs were removed**, **Deleted copy**, **Replaced Dec 30**.
  Two library copies are told apart by date added: **Added Dec 3**, **Added Dec 28**.
- **Two versions:** a segmented control. **Three or more:** the control shows the current one with ‹ › and a menu of
  all of them. Marks always compare with one other version, named in the summary ("compared with Added Dec 3") and
  changeable there. The menu also has **Leave this one out**, so one odd copy does not block the rest.
- A version holding something this build cannot read (`typedRoundTripLoses`, `CollectionsSyncMerge.swift:752`) is
  listed with "Update PocketDJ to compare this one". All actions wait: writing it back could drop content.

### 3.2 Rows

Every song, album, pocket and text cue of either version has a row. Rows come from aligning the two member lists, so
both versions have the same rows and flipping moves nothing.

| Mark | Words on the row | Meaning |
|---|---|---|
| none | | same in both |
| `plus` | Only here | the other version lacks it |
| `circle.dashed`, dimmed text | Missing here | the gap: the other version has it |
| `arrow.up.arrow.down` | Moved: 4th here, 11th in the other | same chapter or not, a different place |
| `pencil` | Note differs / Plays 3× here, 1× there | opens to show both texts in full |
| `equal` | Same recording, kept once | Merged tab only (§5) |
| `clock.arrow.circlepath` | Removed earlier | deleted here on purpose before (§5) |

Icon and words carry the meaning; colour only repeats it. In **Merged**, rows say where they came from ("From
Imported file") instead.

- **Chapters** are headers in the list and carry marks too ("Only here", "Renamed: Warm up in the other"). They match
  by node id, then by name and order. Albums and pockets open in place to show their songs.
- **Name, description and chapter targets** sit above the first chapter, only when they differ, each with both values.
- **Settings** that differ are shown there in words: "Black artists only is on here, off in the other".
- **Long lists:** a lazy list; the diff runs off the main thread once per pair and is reused when flipping.
  **Differences** hides equal rows but keeps chapter headers with a count ("41 songs the same"). Next and previous
  difference are always available.
- **Opening it** lands on All songs, on the library copy.

### 3.3 Actions

| Button | Import | Two library copies | Sync clash or removal |
|---|---|---|---|
| **Merge unique** | writes the merged result into your copy | into the surviving copy; the other is folded away | into the copy in place |
| **Keep this** | on the file: your copy takes its contents. On yours: nothing in it changes | the version on screen is kept | the version on screen is kept |
| **Keep both** (3+: Keep all) | adds the file as its own playlist | both stay, and are not asked about again | the other version becomes its own playlist, "NAME (other version)" |

- On the Merged tab, Keep this is disabled. Identical versions show no marks and no Differences filter; the buttons stay.
- No confirmation dialog: every result is reversible. A message appears after: "Merged. 9 songs added." with **Undo**.
- **If sync changes a version while the screen is open,** the action is refused, the rows refresh in place, and a line
  says "This playlist changed while you were comparing. Have another look." The action is never applied to contents
  that were not on screen.
- Artist status is never shown per song. If Black artists only or Clean only will be on, one line gives the count that
  will not play.

### 3.4 Each platform

| | Layout and input |
|---|---|
| **iPhone** | Full-height sheet with its own navigation bar. Swiping the list sideways flips versions, as does the control. Buttons stay in a bottom bar and stack at large text sizes |
| **iPad** | Regular width: two columns side by side, scrolling together, with **Merged** replacing either. Compact width: the iPhone layout. Full keyboard support as on Mac |
| **Mac** | A resizable sheet, two columns above about 760 pt. **Playlists to Review…** in the menu bar, "Compare versions…" on right-click |
| **Vision Pro** | A window-sized sheet, two columns, buttons in a bottom ornament, 60 pt targets, system hover only |
| **Apple TV** | No screen. A playlist with versions to review shows one plain line in its detail: "Two versions. Choose on iPhone, iPad or Mac." Reading 200 rows with a remote is not inspection |
| **CarPlay** | Nothing. Both copies play as they are |

**Keyboard:** ← → flip; ↑ ↓ move; ⌥↑ ⌥↓ previous and next difference; Space opens a row; ⌘Return Merge unique; Esc
closes. Keep this and Keep both are reached by Tab. (Browse already binds a Return key, `BrowseView.swift:585`; check for
clashes when building.)

**VoiceOver:** a row reads title, artist, then the mark in words ("Lovely Day, Bill Withers, missing here, 7th in
Imported file"). A rotor, **Differences**, jumps between marked rows. Flipping announces the version's name and
summary and keeps focus on the same row. Side by side, a row is one element that reads both sides. Reduce Motion
replaces the slide with a cut.

## 4. How a person finds it

1. **On import.** The conflict alert gains **Compare** as its first button, before Keep both and Cancel
   (`Views/CollectionImportNotice.swift:173`). The bytes are already held in the notice.
2. **One row in Playlists.** At the top of the User tab, above Recently added (`Views/PlaylistsView.swift:310`):
   "3 to review ›". It is absent at zero. It opens **Duplicates**, a list with three sections: **To review**, **Same
   name**, **Replaced versions** (§6).
3. **On the playlist itself.** Its caption gains "· 2 versions"; its row menu gains "Compare versions…".
4. **Duplicates…** in the existing sort and maintenance menu (next to "Remove duplicates in all collections…"), so
   Replaced versions can be reached when nothing needs review.

No notification, no app badge, no alert from sync, no repeat reminder. **Sync never waits:** the merge finishes and
uploads whatever the answer, and finding duplicates is a read of the finished document, off the main thread, after a
change. Fingerprints are compared only inside groups with the same normalized name.

## 5. Merge unique, exactly

**Which copy is the base.** The library copy (between two library copies, the survivor of §7.3). The base gives the
order, the name, the chapter names and the chapter targets. The Merged tab names it, "Starting from This library", and
that line is a menu to start from another version instead. The button always saves exactly what the Merged tab shows,
whichever tab it is pressed from.

1. **Same member.** Same song id, album id or pocket id, by occurrence, is one member. This is the sync merge's own
   identity (`CollectionsSyncMerge.swift:1062`). Text cues match by their text. A pocket in an imported file matches a
   library pocket by *content* (the planner's `pocket:HASH` key). Pockets that differ are both added and never merged
   silently.
2. **Same recording, different id.** If `SongDuplicateJudge.isDuplicate` (`Services/Streaming/SongDuplicateJudge.swift:152`)
   says two songs are one recording, the base's is kept and the row says so. Live, remix and remaster titles stay
   separate there already. An id the catalog does not know is never matched this way. The on-device model is not used:
   the preview must give the same answer twice.
3. **Clean and explicit are two songs.** The judge compares names, so it would call them one. If one is marked
   explicit and the other is not, both stay (§11, decision 3).
4. **Intended repeats stay.** A song listed three times in one version and once in the other is listed three times. The
   larger count wins, never the sum. The larger `repeatCount` wins too. Twins already inside one version are left
   alone; "Remove duplicates" exists for that.
5. **Order.** The base's order. Each extra member goes after the nearest earlier neighbour the two share, in the
   matching chapter. Chapters only the other version has go at the end, whole. This is the sync merge's rule
   (`mergeArrays`, `:988`), so a merged playlist does not reshuffle at the next sync.
6. **Removed earlier.** A song the other version has, but which has a removal record here, is left out and listed. One
   switch, **Put these back**, adds them all. Exceptions: in situation D putting them back is the whole point, so it
   starts on; and Keep this on a version always means that version as shown.
7. **Notes.** Equal: one. One empty: the other. Different: both, base first, on separate lines. The description
   follows the same rule. Nothing written by hand is dropped.
8. **Clean only and Black artists only.** Between duplicates (A, B, E, F, G, H), on in any version means on in the
   result, for Merge unique *and* Keep this, with a line saying so: "Black artists only stays on. It is on in
   Imported file." Folded-in pockets follow the same rule. For a sync clash (C, D) the switches in place already come
   from a three-way merge that knows who changed what; they stand, and the line shows any difference. Forcing them on
   there would undo someone turning one off. Keep both: each keeps its own.
9. **Apple Music link and source link.** The survivor keeps its own. If it has no Apple Music link it takes the
   other's. The other Apple Music playlist is never deleted or edited by this screen. With "Import new Apple Music
   playlists" on (off by default), a folded copy's playlist could come back as new if its name differs, so
   `linkedRemoteIds` (`PlaylistAppleMusicSync.swift:375`) must also count links held in stored versions.
10. **Folder, dates played, other fields.** The survivor's.

## 6. Recovery

- The version not kept is stored **whole**, in `conflicts`, for **180 days** from the decision, on every device. That
  is the window removals and tombstones already use (`CollectionsSyncMerge.swift:189`, `:199`).
- It appears under **Duplicates ▸ Replaced versions**: name, date, song count, "Kept until June 28".
- Opening it opens Compare versions against the current playlist, with the same three buttons. **Keep both** brings it
  back as its own playlist; **Keep this** switches back. Switching back stores what it replaces, so it can be undone.
- A folded-away copy comes back under its **original id** through the existing restore path (`reviveInSyncLedger`,
  `CollectionsStore.swift:519`), and the pair is marked as kept apart, so it is not flagged again at once.
- Import, Keep this on your own copy: the file's version is stored too. Closing the screen stores nothing.
- If the current playlist has since been deleted, the row offers **Bring back** alone.
- Cost: about 11 KB for a 200-song playlist (the 160 × 200 figure in `playlist-sync-merge.md`). Equal content is
  stored once. The document-wide cap proposed there covers these entries; this design adds no second cap.

## 7. Data and sync rules

### 7.1 Entries (additive, in the existing list)

```
clash, settled      {kind, id, at, payload,                      resolvedAt, resolution}
replaced version    {kind, id: SURVIVOR, reason: "version", at, payload, from?: FOLDED_ID,
                     pockets?, items?,                           resolvedAt, resolution}
kept apart          {kind, id: A, reason: "distinct", key: "A|B", resolvedAt}      (A < B; one per pair)
```

`resolution` is `merged`, `replaced`, `kept` or `separate`. `items` holds catalog data only for songs the catalog
lacks. A `distinct` entry does not expire while both ids are live, and is dropped once either is gone.

### 7.2 Three changes to `CollectionsSyncMerge`

1. **Join, not first-wins.** Entries with one key are now taken local-first (`:424`), then by smallest bytes (`:1441`).
   New rule, used in both places: settled beats open; then the later `resolvedAt`; then smallest bytes. It must not
   depend on which side is local, or two devices upload at each other forever.
2. **Keeping and expiring.** Settled and `version` entries skip the "same content as in place" drop (`:624`);
   otherwise a stale device could reopen a settled clash. They expire 180 days after `resolvedAt`, and `isExpired`
   treats them so in `comparable` too, so expiry alone never uploads. A removal or delete entry whose `at` equals a
   settlement's `resolvedAt` for the same playlist is born settled: it was this screen's doing.
3. **Follow a fold.** Another device may add pocket B to a playlist, or make a setlist of playlist B, after B was
   folded into A. Beside the existing dangling-folder cleanup (`:643`), references to a gone id that a live `version`
   entry names in `from` are pointed at its `id`.
   - The fold counts only while the folded id's delete is the fold's own. An id that came back and was deleted later was
     deleted by a person, and nothing moves to the survivor.
   - A slot the rewrite fills that has an old removal record gets `present: true` at rev + 1; otherwise the next pass
     would apply the old removal and drop the folded content. A removal of the survivor made after the fold can therefore
     come back once, through a stale device's reference.
   - Repeats: the larger count of the survivor and any one folded id, never the sum. A reference dropped as a repeat takes
     its own note and repeat count with it.
   - Accepted: a settled clash is not reopened by a later losing copy with exactly the same content.

A build that has today's merge without rule 1 can pick the open entry over the settled one and ask again. **Ship step
1 (§10) in the first release that carries the new sync merge, if that is still possible** (release status unverified).

### 7.3 Every write goes through the store and records what it removed

- **The survivor is the same on every device, whichever version was chosen:** the oldest `createdAt`, then the
  smallest id. The chosen or merged contents are written *into* it and the other id is deleted. This is the main
  hazard: if one device kept A and deleted B while the other kept B and deleted A, both deletes would win and both
  copies would go. An import always writes into the existing library copy.
- **Removals are written, not inferred.** The merge infers a removal only from this device's applied set, which can be
  missing. `replaceContents` compares the member slots before and after (`memberScopes`, `:1318`) and writes
  `present: false` at rev + 1 for each one gone, and `present: true` at rev + 1 for each one coming back over a
  removal record. `recordChapterRemoval` (`CollectionsStore.swift:596`) is the model, including `seenMembers` for a
  chapter.
- **Ids are aligned first.** Chapters and nodes that match take the survivor's node ids; added ones keep the incoming
  ids. Without this, a replace looks like "delete everything, add everything" and would fight the other device's edits.
- **Folding, in order, in one save:** write the survivor; store the version; re-point B's setlists, "Add to" targets,
  and (for a pocket) playlist nodes and `childPocketIds`, with removal records for the old keys; then delete B.
  Setlists must move first, because `deletePlaylist` deletes them with it (`:505`).
- Saved references outside the document (Mix sessions, shortcuts, widgets) are **unverified**; at worst they behave as
  after an ordinary delete.

### 7.4 Two devices, two answers

Copies A (survivor) and B. In every row both versions are in the list or in Replaced versions.

| Device 1 | Device 2 | After both sync |
|---|---|---|
| Keep A | Keep B | One playlist, A's id, B's contents: the only real change wins |
| Merge unique | Keep B | One playlist with B's contents; the A-only songs were removed on record. The merge is one tap away |
| Keep both | Merge or Keep | One playlist: the delete of B stands, the pair mark is dropped |
| Merge | Merge | One playlist. Same songs, same ids |
| Merge (A, B) | Merge (B, C), A not yet seen | If C held songs B lacked, B's delete meets members it never saw, so B stays and is listed for review. If not, B goes and A has everything. No song lost |
| Merge | Not opened, but adds a song to B while offline | B returns with its new song (the unseen-member rule, `:499`) and the pair is listed again |
| Merge | Not opened, but adds a song to A | The song is in the result |

If both answers also set one text field to different values, the ordinary clash rule adds one open entry, and the
person is asked once more. These outcomes are reasoned from the code, not run; §9 tests each row.

## 8. API

Pure code in `Services/Duplicates/`: no store, no SwiftUI, plain values in and out.

```swift
struct VersionContent: Equatable, Sendable {
    var playlist: Playlist?                 // exactly one of playlist / pocket
    var pocket: Pocket?
    var pockets: [Pocket] = []              // pockets that came with it (a file, a stored version)
    var items = PortableItems.Payload()     // PortableItems.swift:49
}

struct CollectionVersion: Identifiable, Equatable, Sendable {
    enum Origin: Equatable, Sendable {
        case library, importedFile
        case conflict(key: String)          // clash, delete, or stored version
        case removals(keys: [String])       // situation D, built from its entries
    }
    let id: String
    var origin: Origin
    var collectionId: String?               // nil for a file
    var content: VersionContent
    var changedAt: Double?
    var readable: Bool                      // false: needs a newer build
    var contentKey: String                  // guards against a change while the screen is open
}

enum DuplicateReason: String, Sendable { case importConflict, syncClash, removed, deleted, sameSource, identical, sameName }

struct DuplicateGroup: Identifiable, Equatable, Sendable {
    let id: String
    var kind: CollectionImportKind
    var reason: DuplicateReason
    var survivorId: String?                 // nil only for a deleted copy
    var versions: [CollectionVersion]
    var needsReview: Bool { reason != .sameName }
}

enum DuplicateFinder {
    static func groups(playlists: [Playlist], pockets: [Pocket], conflicts: [SyncJSON], nowMs: Double) -> [DuplicateGroup]
    static func replaced(conflicts: [SyncJSON], nowMs: Double) -> [CollectionVersion]
    static func survivor(_ ids: [(id: String, createdAt: Double)]) -> String?
}

struct SongFacts: Equatable, Sendable { var identity: SongDuplicateJudge.Identity; var explicit: Bool }

enum VersionDiff {
    struct Row: Identifiable, Equatable, Sendable { /* key, chapter, left slot?, right slot?, marks */ }
    static func rows(_ a: VersionContent, _ b: VersionContent) -> [Row]
}

enum VersionMerge {
    struct Options: Equatable, Sendable { var putBackRemoved = false; var strictestSettings = true }
    struct Result: Equatable, Sendable {
        var content: VersionContent
        var added: Int
        var sameRecording: [(kept: String, other: String)]     // a small struct in code, for Equatable
        var leftOutAsRemoved: [String]
        var settingsKept: [String]          // "blackOnly", "cleanOnly"
    }
    static func merge(base: VersionContent, others: [VersionContent], removedKeys: Set<String>,
                      facts: (String) -> SongFacts?, options: Options) -> Result
}
```

The store, in `State/CollectionsStore+Duplicates.swift`. The screen and the CLI both call `resolve`; neither edits a
collection itself.

```swift
enum DuplicateAction: Equatable, Sendable { case merge(baseVersion: String, putBackRemoved: Bool), keep(version: String), keepAll }
enum DuplicateOutcome: Equatable {
    case done(CollectionRef, added: Int, removed: Int, settingsKept: [String], undo: String?)   // undo: stored version key
    case changed                                        // a version moved on; nothing written
    case notReadable                                    // needs a newer build; nothing written
}

extension CollectionsStore {
    func duplicateGroups() async -> [DuplicateGroup]    // off main; cached until the document changes
    func replacedVersions() -> [CollectionVersion]
    func importGroup(data: Data) throws -> DuplicateGroup?          // nil: the file does not conflict
    func resolve(_ group: DuplicateGroup, _ action: DuplicateAction) -> DuplicateOutcome        // one save()
}
// private(set) or file-private storage means these live in CollectionsStore.swift itself:
//   replaceContents(kind:id:with:at:)   writes the member records, then the content
//   settle(keys:resolution:at:)         marks entries
//   fold(kind:id:into:at:)              re-points, then deletes
```

**The planner** compares with *every* same-source copy and reports the closest: fewest differing members, then the
survivor rule. It now takes the first.

### CLI

```
pocketdj collections import [FILE|-] [--merge | --replace | --keep-both] [--content BASE64]
```

| | On a conflict | Exit |
|---|---|---|
| no flag | writes nothing, prints the differences, names the three flags | 8, as today |
| `--merge` | Merge unique into your copy; your copy is the base; removed songs stay out | 0 |
| `--replace` | your copy takes the file's contents; the old version is kept 180 days | 0 |
| `--keep-both` | as today, plus the "kept apart" mark | 0 |

- Two flags together: usage error, exit 2. No conflict: the flags change nothing; a new file is imported and a known
  one is `already_imported`. Songs missing from the library: exit 1, as today.
- New `outcome` values `merged` and `replaced`, with `collection`, `name`, `added`, `removed`, `sameRecording`,
  `leftOut:{count,songs}`, `settingsKept`, `unresolved`. Everything existing keeps its name.
- Text: `merged into "Family BBQ" (playlist:ID): 9 songs added; Black artists only stays on` and
  `the version it replaced is in PocketDJ under Duplicates until 2027-06-29`.
- On the wire, `"resolve": "merge" | "replace" | "keepBoth"`; `keepBoth: true` is still accepted. The MCP tool gets the
  options from the same spec. `--replace` with a collections `.json` is refused (exit 2); that file merges by id.
- No command to list or settle duplicates: that is for the screen.
- Built in step 3: when the copy changed while the file was read, or a newer build wrote it, the outcome is `changed` or
  `not_readable`; nothing is written and the command exits 1. `leftOut.songs` titles come from the catalog, else the id.

## 9. Tests

`DuplicateFinderTests` (pure)
- same source id; original and its returned export; identical twins; three copies form one group
- same name only is listed, not counted; a `distinct` pair is not listed; a pair of three can be set apart
- same Apple Music link alone is not a duplicate; setlist and folder entries never appear
- removal entries rebuild a version with each song after its `after` neighbour; survivor ignores input order

`VersionDiffTests` (pure)
- both versions give the same rows; every member of either is in exactly one row, or two when moved
- moved, note, repeat, chapter rename and chapter-only marks; 5,000 rows inside a time limit set when built

`VersionMergeTests` (pure)
- **no song lost:** over random pairs, every song id of every version is in the result, `sameRecording` or
  `leftOutAsRemoved`
- 3 copies + 1 copy = 3; larger repeat count; clean and explicit both stay; live and studio both stay; unknown ids stay
- each switch on in either version is on in the result, both ways round; both notes are kept
- merging a version with itself, or merging twice, changes nothing; base order is unchanged

`CollectionsDuplicatesStoreTests`
- opening and closing writes nothing (same file bytes, no `updatedAt` change)
- after each action every song of every version is in a live playlist or a stored one; undo restores the exact contents
- replace writes removal records with **no applied set**; an unchanged song gets no record; matched chapters keep ids
- folding re-points setlists, pocket nodes, child pockets and "Add to" targets before the delete; one save
- a version changed under the screen returns `.changed` and writes nothing; so does an unreadable one
- import Keep this on yours stores the file's version; songs outside the catalog come back with it

`CollectionsSyncMergeTests` (additions)
- the entry join is commutative, associative and idempotent; settled beats open from either side
- a stale device does not reopen a settled clash; expiry at 180 days uploads nothing
- **every row of §7.4**, run in both sync orders: devices reach the same bytes, a further pass uploads nothing, and no
  song is lost. The randomized simulation gains the three actions
- opposite choices never delete both copies
- a pocket reference or setlist added offline to a folded id follows it to the survivor

`CollectionImportRulesTests`, `CollectionImportNoticeTests`, `CLICollectionsImportTests` (additions)
- a file differing only by a stricter switch is a conflict; the closest same-source copy is chosen
- the notice offers Compare; two flags are a usage error; each flag's outcome, text, JSON and exit code; no flag is
  still 8 and writes nothing; the MCP schema lists the flags

UI, one per platform family: flip with buttons and keys, scroll position held, marks readable by VoiceOver label.

## 10. Build order

1. **Sync rules** (§7.2) with tests. Invisible. First, so later marks are safe on every device.
2. **Planner fixes:** the stricter switch, the closest copy. Useful alone.
3. **Pure diff and merge, `replaceContents`, `resolve` for imports, and the CLI flags.** Import duplicates are now
   solvable from the command line.
4. **Compare versions** on iPhone, iPad, Mac and Vision Pro, opened from the import notice.
5. **Duplicates list** with Replaced versions, the Playlists row, and sync clashes and removals.
6. **Folding** library copies (E, F, G, H), pockets included, and the Apple TV line.

Steps 3 to 5 each update `pocketdj-cli.md` or `playlist-sync-merge.md` where they change it.

## 11. Decisions for the owner

1. **Two playlists that share only a name: ask, or stay quiet?** Recommendation: quiet. They are listed under Same
   name but not counted. Counting them would keep "to review" lit for playlists that are meant to be separate.
2. **Keep this on a version without Black artists only or Clean only, when the other has it: does the switch stay
   on?** Recommendation: yes, with a line saying so. It can be turned off in the playlist afterwards; a filter that
   vanished unnoticed is the worse mistake.
3. **Merge unique when one version has the clean cut and the other the explicit cut: keep both?** Recommendation:
   yes. They are different recordings to the listener, and removing one is a single swipe.
