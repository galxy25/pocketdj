# Playlist sync merge (collections document)

Status: code on `feat/playlist-sync-merge`. Not built with xcodebuild, not merged, not shipped.
Owner: sync. Release: every device needs this build before the merge is trusted (see Rollout).

## The bug

The collections document syncs as ONE whole file per account, and the newest file modification
time wins. Playing a playlist saves the file (`lastPlayedAt`), so a device that plays before it
pulls looks newest and overwrites another device's new playlist. Pushes never read the cloud copy
first, and `CKCloudDocDatabase.save` used `.allKeys`, a blind overwrite. Result: an import on the
phone disappears when the Apple TV plays something first.

## Design

### 1. Three-way merge (pure)

`apple/PocketDJ/Services/CloudSync/CollectionsSyncMerge.swift`. `merge(base, local, cloud)` works
on the document as generic JSON (`SyncJSON`), not `CollectionsDocument`, so fields an older or
newer build writes are kept inside the entity they belong to. Entities (pockets, playlists,
setlists, folders) are matched by `id`.

- Content is compared with bookkeeping removed: `updatedAt`, `lastPlayedAt`, `sourceSyncedAt`.
  Play stamps never count as an edit. `lastPlayedAt` and `sourceSyncedAt` merge as the maximum.
- Changed on one side only: that side wins.
- Present on one side only: kept, unless a tombstone says it was deleted and the entity is
  unchanged since the base (see 2).
- Changed on both sides: conflict (see 3).
- No base (first run after updating): union. Same id with identical content is not a conflict.
- `lastAddTarget` and `recentAddTargets`: the side that changed wins; if both changed, the side
  whose file is newer (ties by canonical bytes).
- Output order: by `createdAt` (or `generatedAt`), then `id`. The UI sorts collections by name
  (`foldersOrdered`, `CollectionSortOrder`), so stored order carries no meaning.
- Symmetric and idempotent: `merge(base, A, B)` equals `merge(base, B, A)` byte for byte, and a
  converged document is a fixed point. Both are asserted over generated cases.

### 2. Tombstones

`CollectionsDocument.tombstones`: `kind → id → deletedAt (ms)`, additive-optional. Every delete
path records one: `deletePocket`, `deletePlaylist` (and its cascaded setlists), `deleteFolder`,
`deleteSetlist`. The hidden Now Playing entities are never recorded. Tombstones are unioned across
both sides and pruned after 180 days.

A playlist or pocket delete also writes a delete record: `memberRecords["playlists"][id]` (or `"pockets"`) with
`present: false`, a counter `rev`, and `seenMembers`, the member keys the local copy held at the delete. The record is
written `unfinished: true`. The delete does not read the base file: the next merge on the deleting device has the base
loaded, and it finishes the record before anything is pushed. Finishing derives the removals the deleter did not sync
(base members that its recorded keys do not hold), writes each as a member removal record at the highest known rev + 1,
adds the base members to `seenMembers`, and clears `unfinished`. Only the device that deleted finishes its record, and only
its local copy's record: a record received from the cloud is never finished by another device. A revive on this device
before the merge (the id is in the local copy again) supersedes the delete (a present record at rev + 1) and derives no
removals. With no base, the record keeps its recorded keys and derives nothing. A surviving playlist or pocket (one with
a member the deleter never saw) has every known removal record applied to its members. A folder delete never removes a
playlist. Setlists of a surviving playlist survive the same delete. Pockets follow the same rule through the same code.

Why not read the base in the delete: `SyncJSON.parse` of a 1.77 MB base takes tens of milliseconds even with the fast reader
(about 320 ms with the Codable one), and the delete runs on the main thread. The merge pass already parses the base in its
detached computation, so the finish step adds no new parse.

A missing id WITHOUT a tombstone is never a deletion. Old builds drop unknown fields and write
whole documents, so an absent id may just be one they never knew about. Deleted on one side and
edited on the other since the base: the edit is kept and the tombstone dropped.

### 3. Conflicts never lose data

When both sides changed the same entity, one version stays in place (newer `updatedAt`, ties by
canonical bytes, so both devices pick the same one). The other is stored in
`CollectionsDocument.conflicts`: `{kind, id, at, payload}` (no device label), additive-optional. A conflict is
identified by (kind, id, content of the losing version), so repeated syncs never add it twice. A
conflict is dropped when the in-place version becomes identical to the losing one. The UI that lets
a person choose is the duplicates screen (part 2 of the program), not this change.

### 4. Base snapshot

`<collections.json>.sync-base` holds the last bytes known to be in the cloud. It is written only
after a successful push or pull, is never registered for sync, and `clearLocalSyncState` deletes it.
The state file also remembers the cloud `modifiedAtMs` and change tag last seen or written.

### 5. Sync engine

`CloudSyncService.Entry.merge` (a `MergeSeam`) routes a document through `syncMergeEntry`:

- Quiet pass: one metadata probe, no other reads or writes, no push loop.
- Cloud changed since the base (or no base): fetch the cloud copy, merge the flushed local copy
  against the base, apply the merged result locally through the store, and push only if the merged
  content differs from the cloud.
- Cloud unchanged but local dirty: push the local content (merging with the base is a no-op).
- The push is conditional on the fetched change tag. A conflicting write refetches and merges, up to
  three attempts. After that the pass defers and the file stays dirty for the next pass.
- Background push: a merge document merges or skips, never overwrites. A failed probe skips merge
  documents; they stay dirty and go next time. Other documents keep today's behaviour.
- **Off the main actor.** The merge computation (parse, normalize, merge, typed-model check) runs in a detached task
  (`computeMerge`, a pure `nonisolated` function over value inputs). The fetch, the flush, the apply and the push stay on
  the main actor. Before a merged result is applied, the store version (`MergeSeam.version`, which is
  `CollectionsStore.saveVersion` for collections) is compared with the version read after the flush, and the file bytes
  are compared too. If either moved, the result is discarded and the pass reruns once on the edited copy; a second change
  defers to the next pass. An edit made during a merge is never overwritten.
- Onboarding gate: while closed, a merge document is neither merged nor pushed. A forced restore
  (`restoreForOnboarding`) still pulls, and the pulled bytes become the base.

### 6. Conditional save

`CloudDocDatabase.saveIfUnchanged` saves with `.ifServerRecordUnchanged` and returns
`.saved(changeTag)` or `.conflict`. The change tag is CloudKit's system-fields archive, base64
encoded, carried on `CloudDoc.changeTag`. The in-memory test databases model tags, so a stale create
or update is refused the same way CloudKit refuses it. The blind `save` remains for documents that
do not merge.

### 7. Store integration

`CollectionsStore` persists tombstones and conflicts through `save`, `flushDocumentNow`,
`reloadFromDisk` and init. `applyCloudDocument` adopts a merged document, keeps the in-memory Now
Playing entities, flushes behind the writer barrier, and notifies observers once. `prepareLocal`
flushes first, so an unsaved edit is in the file the merge reads. Copies are normalized through the
store codec (`canonicalCloudBytes`) before merging, so an older build's bytes do not look like edits
to every entity.

Erase (`clear()`): the local reset keeps its present meaning. It clears tombstones and conflicts and
deletes the local document and base. Other devices keep their copies, which is safe because a
missing id without a tombstone is not a deletion. The CloudKit document is cleared by the existing
orchestrator, unchanged.

### 8. Imported songs

The imported-songs document (`ImportedSongsStore`, `pocketdj-imported-songs.json`) is merged with
`ImportedSongsSyncMerge`, using the same engine seam as collections. A playlist that uses an
out-of-catalog song is only playable where that song's details exist, so the two documents must travel
together.

- Songs and albums are a union by id. Where both sides hold an id, the copy with the newer `addedAtMs`
  wins (a tie goes to the larger canonical bytes, so both devices agree).
- `userRemove` and the supersede `remove(songIds:)` record `tombstones.songs[id] = now`. An entry is alive
  only while its `addedAtMs` is later than its tombstone. A stale copy from an old build cannot bring a
  removed song back.
- A re-import is stamped past its tombstone (`ImportedSongsSyncMerge.stamp`), so it does come back.
- Tombstones are pruned after the same 180-day window as collections.
- `clear()` (account erase) also clears tombstones. The merge base file is removed by
  `clearLocalSyncState`, as for collections.
- A removal that arrives from a peer ejects the song from the live catalog (`onPeerRemoved`).

Known limit: the timestamps come from each device's clock. A device whose clock runs far behind can
lose a re-import to an older tombstone. `stamp` already floors a re-import past the tombstone it can see,
which covers the common case.

### 9. Rules added in the fix pass

- **Writer marker.** Every saved document carries a top-level `syncFormat` (2). Old builds drop it when
  they re-save. The marker still decides scalar fields; it no longer decides member removals.
- **Member removal records (decision b).** A missing member (a song, album, pocket or node in a playlist's
  member lists) is never a removal by itself. It leaves only by a record in the top-level `memberRecords`:
  scope (for example `playlists/<id>/sequences/<node>/children`) → member identity → `{rev, present, at}`.
  A device writes a record only in its own merge, when the member is in its APPLIED SET and its own local copy
  no longer holds it (`mergeArrays`, `MemberLedger.derivedRemovals`). The applied set is `appliedMembers` in the
  local document: per list scope, the member keys this device last applied, tagged with its device id. It is
  written in the same atomic write as the document it describes, stripped from every outgoing copy (cloud,
  base, export), and changes only when a merge is applied, never on a local edit. It is built from the typed
  document as the file will hold it (`CollectionsStore.appliedSet(writtenFrom:)`), never from the raw pulled bytes, so a
  node this build cannot decode is never listed as applied. It carries the writer's build number, schema version and
  applied-set format (`appliedSetFormatVersion`, beside the schema version). On load it is trusted when the format and the
  schema are this build's and the build is the same or older (an older build's set lists only nodes that build could read);
  otherwise this build rebuilds it from the content, so no removal is derived from another set. The format changes when the
  member keys change (identity, memberScopes, how a member is read); a fixed-document test pins the keys, so a change to them
  fails until the format is raised. A missing set, another device's tag or a newer build means no removal is derived. The base copy is used for field
  comparisons only. Never derived from the cloud copy.
  Which removals need it: a member removed by a local edit (a song or a note taken out of a list) writes NO record at save
  time (`removeSong` does not touch `memberRecords`). Its removal record is written only by the merge, from the applied set.
  So such a removal depends on the set until the next merge. Deletes of a whole playlist, pocket or chapter write their
  record at save time (`deletePlaylist` and the chapter delete), so they do not depend on the set.
  A device adding a member again after a record writes a higher revision, so it stays. Records that tie on
  revision and presence are joined (`Record.joined`): latest time, union of seen members, unfinished only if
  both are, so two devices holding the same delete agree and stop uploading. A present record beats a removal at
  the same revision. Records are pruned after 180 days, and a pruned record keeps the member. An old build
  re-saves without the records and without the applied set; a new build derives nothing until its next merge.
  Identity is song/album/pocket id first, then `nodeId`, so an Apple Music nodeId regenerated on another
  device is still the same member. Two copies of one song are told apart by occurrence.
  Cost is per removal, not per member: at most 400 bytes per removal (`testRemovalsWriteAtMost400BytesEachAndCostTheSamePerRemoval`,
  200 removals = 80,000 bytes; 400 removals must cost the same per removal within 5%). An earlier estimate of 136 KB for 2,000
  removals is not measured and disagrees with this budget; do not quote it.
- **Typed round trip (item 6).** The store applies a merged document through the typed model, which drops
  what this build does not know. `CollectionsSyncMerge.typedRoundTripLoses` checks that every key and value
  survives that round trip. If one does not, the engine defers the pass: nothing is applied locally and
  nothing is pushed. The check costs about 0.18 s on the 160 × 200 document (optimized standalone harness, 1.77 MB).
  It runs inside the detached merge computation (see section 5), so the main actor does not wait for it.
  The same check runs on every PULL (`applyPull`: fresh install, restore and the first pass on a new device; see
  `pullReadable`). A lossy pulled copy is shown as far as this build reads it, but it is never written as the base,
  nothing is pushed for it, and the pull counts as deferred (restore says "Playlists not synced yet"). Until the
  device is updated, every merge pass on it defers for the same reason (computeMerge). `applyCloudDocument` and the
  seam's `applyMerged` return whether they applied; a merge pass that cannot apply its own result stops before the push.
- **Deferred pass is reported.** A deferred pass changes nothing on either side. `CloudSyncService` now lists it in
  the sync summary as "Playlists not synced yet. Update PocketDJ on all your devices." (or "...PocketDJ will try again soon.").
  The notice never says whether anything changed; it is only a claim about the copy it names. Before, a deferred pass was not counted, so the summary said "Everything in sync".
- **Stale copy.** A side that changed an entity but whose `updatedAt` is older than the base's cannot be
  the newer edit. Its scalar changes and removals are ignored and its additions kept. This does not
  depend on the marker and is symmetric in local and cloud.
- **Members.** Playlist children merge three-way against the base by `nodeId`. Apple Music source sync
  gives the same song a random `nodeId` on each device, so unmatched items pair by `songId`/`albumId` in
  occurrence order; a pair is one item (the winner's copy, no clash).
- **Apple Music link (`amPlaylistId`).** Absence never removes it. A change on one side wins against the
  base; two different changes are one conflict, the newer link kept.
- **Folders.** After a merge, any playlist or pocket whose `folderId` names no live folder goes to the
  top level. Folders have no parent link in the schema.
- **Now Playing.** `set_now_playing` and `pls_now_playing` never enter the merged document or conflicts.
  Nothing relies on the cloud copy: the store clears the reserved setlist on launch, Remote reads only
  the local setlist name, and durable snapshots are local.
- **Schema.** A copy whose `schemaVersion` is newer than this build's is not merged (`canonicalBytes`
  returns nil), so it is never pushed over.
- **Performance.** Content keys are computed once per merge and conflicts are deduplicated by a Set.
  160 playlists × 200 songs with 320 existing conflicts: 23.3 s CPU before, 0.57 s after, identical output.
  The whole pass (parse of the three copies, merge, typed round trip, output bytes) at 160 × 200 with the applied set takes
  about 0.5 s in an optimized standalone harness on the iMac: parse 170 ms, merge 123, round trip 184, bytes 22. It was 3.1 s
  with `SyncJSON` going through `JSONEncoder`/`JSONDecoder`. The first target was 0.3 s; about 0.5 s is accepted instead,
  because the pass runs off the main actor and only when a copy changed. While the app is open, ticks check every 20 s but merge
  a document at most every 2 minutes (`mergeTickGapMs`); launch, foreground (at most every 5 minutes), background and Sync Now
  merge at once. A change can therefore take about 2 minutes to leave an open app, and as long again to reach another open one.
  Not measured on an iPhone. Unit tests run unoptimized,
  so `testMergePassOf160PlaylistsBy200SongsStaysFast` guards against the old path coming back rather than checking 0.5 s.

## Known limits

- **Mixed builds: no member is lost to a missing copy.** An old build's overwrite drops its missing
  members, but a missing member is not a removal without a record, so the new build keeps it. The old
  build's own removals are ignored (the song comes back); that is the accepted release note. Removals made
  on a new build stay removed, except when the removed playlist is deleted and the other side edits it
  (the tombstone rule keeps the playlist and its members).
- **Pocket deletes are covered by the same rule.** `deletePocket` writes its delete record unfinished, like a playlist.
- **Accepted limits (playlist delete).** No undo-delete today: a playlist delete cannot be undone on this
  build. An old build's delete can still take a song it never saw until every device has updated. A deleted
  playlist can come back when an old build strips the delete record from the shared file.
- **Simulation.** The randomized simulation (`CollectionsSyncMergeTests.swift`) covers playlists AND pockets: creates,
  adds, removals, deletes (with the unfinished delete record), backup restores, and an old build in every other seed.
  It asserts member survival and the other direction for every seed in 1…3000 with old builds mixed in. Each seed
  starts with two pockets that hold songs, so pocket deletes have members to lose. The one exception is a removal recorded
  before a new-build delete where an old build's write has since stripped the delete record (the survivor cannot
  know the removal). The sim asserts that an old build wrote after the delete for every such hit, and any other hit
  fails. Both ranges (1…500 and 501…3000) pass with 0 exception hits. The eight seeds that needed the exception before
  the finish step (2, 96, 163, 189, 263, 320, 375, 395) pass with it off.
- **Occurrence identity is positional.** Two copies of one song are matched by their position among the
  copies of that song in each list. A reorder on one device and a removal on the other can therefore pick
  a different copy than the one removed. The test with three copies, one removed and one reordered, leaves
  exactly two; which two is not pinned.
- **Apple Music link is never unlinked by a user action.** Absence never removes `amPlaylistId`. Nothing
  in the app clears the link on purpose, except that a pocket or playlist inserted from a backup loses it
  (`CollectionsStore.swift:3113`) and the export stripping (`strippedForExport`, `PlaylistZip.swift:254`).
  If an unlink feature is ever added, it needs its own removal record, or a restored link would write songs
  to a playlist the listener detached.
- **Clock skew on the stale rule.** A device whose clock is behind the base's can have its real removal
  ignored until its clock catches up. This is the wording of decision 1 (stale = `updatedAt` older than the
  base) and is accepted for now.
- **Unknown fields.** A newer build's unknown field or node kind is kept by deferring the pass (see the
  typed round trip above), not by storing raw extras. Devices on this build wait until they update before they
  sync that document.
- Tombstones are pruned after 180 days. A device offline for longer can see a deleted playlist
  return, and the next merge keeps it. That is the accepted trade-off.
- `lastAddTarget` tie-break uses file modification times, which are not identical across devices.
  Two devices changing it at the same instant may settle on different values for one pass; the
  base snapshot stops the flip-flop on the next pass.
- Conflicts accumulate until a person resolves them or the content converges.

## Rollout

**Hard release requirements (the sync merge does not ship without these):**

1. **Apple Music failed-read fix.** On the shipped app (44893991), `AppleMusicLibraryIndexer.libraryPlaylists`
   turns a failed per-playlist `playlist.with([.tracks])` into an empty playlist, and `reconcilePocket` /
   `reconcilePlaylist` then remove every song that came from it. The merge would spread that removal to every
   device. The fix ships on its own branch, `fix/am-mirror-failed-read` off `origin/release/tf-black-only`, built
   by cli-import. This change does not touch `AppleMusicLibraryIndexer`, the library store, or
   `reconcilePocket` / `reconcilePlaylist`.
2. **Removal confirmation is server-only.** The 3-distinct-day strike confirmation lives on the iMac indexer, and
   it gates only the server-built index (`~/.pocketdj/am-sync/pending-removals.json`; see
   `docs/architecture/02-ingest-and-enrichment.md`). The client has no confirmation step of its own. Any client
   source (including the on-device MusicKit library mirror) that removes a member without that check is a release
   blocker, not a design choice.

**Restore, import and create paths.** `restoreForOnboarding` replaces the local collections with the cloud copy
(`applyPull` → `applyCloudDocument`), which stamps this device's applied set from the copy, and then writes that same copy as the base, so the next merge derives nothing.
`restoreFullBackup` and `importCollection` (`mergeBackupCollections`, `upsertPocket` / `upsertPlaylist`) only add
members; `dropDanglingRefs` drops a child-pocket ref only when its child is already gone. These paths REUSE the id
of an incoming item when one exists (`upsertPlaylist` and `upsertPocket` match by id), so an import is not always
a fresh copy. `importPlaylistZip` (`insertImported`) and `createPlaylist` mint fresh ids. `materializePortableItems`
adds to the imported-songs store.

A restore or import of an id the ledger knows (`reviveInSyncLedger`, from `importCollection` and
`mergeBackupCollections`) writes:

- the item's own present record at its highest known revision + 1 (a delete record above it is superseded);
- a present record, at the member's highest revision + 1, for each restored member, chapter, chapter member and note that
  ALREADY HAS a removal record. Members with no removal record need nothing.

Nothing is re-stamped. An id the ledger has never seen (a fresh id from `insertImported`) writes nothing. Two devices
restoring the same backup both keep the songs: each writes a present record above the other's untouched removal
(`testTwoConcurrentRestoresOnDifferentDevicesKeepBothSongs`). Cost is bounded by the past removals.

Known gap, now routed to `conflicts`: a removal made on another device that has not been pulled yet can beat a restore.
Inside an item restored within the last 180 days (`CollectionsSyncMerge.recentRestoreAt`, the one use of the clock), any
removal that takes away a member this device still holds goes to `conflicts`. Each lost member is ONE entry
(`CollectionsSyncMerge.removalEntries`): `{kind, id, reason: "removal", rev, at, scope, key, after}`, plus `item` for a
note or a chapter (a chapter without its children). A song entry carries no copy of the song; its key is the song id.
An entry holds only what the records and the document give: no device name, no local time. Its key is collection, scope,
member and revision, so the same removal pulled on two devices is the same entry. Two entries with one key keep the one
whose bytes sort first, so every device keeps the same one.
A delete that beats a restore inside the window keeps the whole deleted copy (`deleteEntry`, one entry per id and rev).
A chapter delete that beats a restore keeps the chapter's own entry and one entry per member it held. A removed
chapter's unseen members move to the previous chapter, and their entries come from `reseatUnseenChapterMembers`.
Removal and delete entries are pruned at 180 days by this device's clock against the record's stamp
(`settleConflicts`, `isExpired`). A member the merged result holds again drops its entry. The upload decision compares
the document with everything merge prunes by age counted as absent (`CollectionsSyncMerge.comparable`): expired entries,
member records older than 180 days and tombstones older than 180 days (one `keepsStamp` rule), so pruning alone never pushes. Tests in `CollectionsMergeStoreTests`: `testRemovalConflictIsOnlyTheLostMember`,
`testSameRemovalPulledOnTwoDevicesIsOneEntry`, `testRemovalConflictIsPrunedAfter180Days`,
`testReAddedMemberDropsItsConflict`, `testRemovedNoteIsAConflict`,
`testTwoDevicesPullingDifferentHalvesMergeToIdenticalBytes`, `testChapterDeleteAgainstARestoreKeepsRecoveryEntries`,
`testEntryAtTheEdgeTriggersNoUploadOnEitherDevice`, `testFiveRemovalsCostTheSameInA20SongAndA200SongPlaylist`,
`testTieJoinIsCommutativeAssociativeAndIdempotent`, `testRemovalsWriteAtMost400BytesEachAndCostTheSamePerRemoval`.
Not type-checked and not run yet.
A 160 × 200 restore after 200 past removals writes 360 records (160 kind, 200 present) and at most 160 bytes per record, so at most 57,600 bytes (`testRestoreOfALargeLibraryWritesAtMost160BytesPerRecord`, which also asserts the record count). Without this the next merge applied the old delete record again and
deleted the restored item (`CollectionsMergeStoreTests.testRestoredPlaylistSurvivesTheNextSyncAfterItsDelete`,
`testRestoredPlaylistFromBackupSurvivesTheNextSync`). Those tests drive the real store; they are NOT RUN yet.

Every device needs this build. An older build can still overwrite the cloud document (the case
this change tolerates, but it cannot prevent). The release note must say so.

Release note (pending the imported-songs revision work, decisions I1–I5): songs removed before this
update may come back on the first sync after it. Removal is now ordered by a per-song revision, and
tombstones from older builds carry no revision, so they cannot remove a song by themselves.

Release note (playlists): a playlist deleted on a device with this build stays deleted on every device that
has this build, and songs removed from it before the delete stay removed. Devices on an older build can still
overwrite the shared file: a delete made there may take a song that device had never seen, and a deleted
playlist can come back until every device has updated. There is no undo for a playlist delete today.

## Tests

- `Tests/Unit/CollectionsSyncMergeTests.swift`: the randomized simulation (seeds 1…500 in the unit file,
  501…3000 run in a copy), plus the pure merge cases. Run through a local assertion shim with `swiftc` (no
  xcodebuild): 86 harness tests and both seed ranges, 0 failures, 0 exemption hits. Includes
  `CollectionsTombstoneSeenTests.swift`: the delete rule, the removal publication, and a file rewritten by a
  shipped build (no tombstones, memberRecords or conflicts keys) that loses no playlist.
  NOT RUN: xcodebuild and the app's own test targets. The off-main edit-during-merge tests
  (`CloudSyncMergeEngineTests.testEditDuringMergeIsNeverOverwritten`, `testEditDuringEveryMergeDefersAndLosesNothing`)
  are in `CloudSyncMergeEngineTests.swift` and are NOT RUN here (they need the app test target).
- `Tests/Unit/ImportedSongsSyncMergeTests.swift`: 11 pure cases for the imported-songs union and
  tombstones (removal vs stale copy, old-build re-save, re-import, pruning, symmetry).
- `Tests/Unit/CollectionsOldBuildResaveTests.swift`: 7 pure cases. An old build's re-save that drops
  import identity or tombstones is not an edit and erases nothing. Checked by disabling the backfill:
  8 assertions fail.
- `Tests/Unit/CloudSyncMergeEngineTests.swift`: 14 engine cases with 2–3 simulated devices on one
  in-memory cloud. The imported-songs case: an import with an out-of-catalog song on A, a play on B,
  a removal on B and a re-import on A, all reaching both devices. Checked by swapping in
  last-writer-wins: it fails. Also: import while another device plays (both orders), offline device, play-only third
  device, delete while playing, delete while editing, both edit, both add, old-build overwrite,
  first run without base, save race with retry, settling, onboarding gate and forced restore,
  clearing the base. Run through the same shim: all pass.
- `Tests/Unit/CollectionsMergeStoreTests.swift`: store tombstones, persistence, `applyCloudDocument`,
  canonical bytes. NOT RUN (needs xcodebuild).
- `Tests/Unit/CloudSyncServiceTests.swift` and `SettingsCredentialsSyncTests.swift`: the in-memory
  databases gained change tags. NOT RUN (needs xcodebuild).

Not verified by a compiler against the app: `CollectionsStore.swift` and `PocketDJApp.swift`. Both
are parse-checked only; the store depends on most of the app.

## Status (not type-checked, not run)

Branch `feat/playlist-sync-merge`, head `3630c55c` when this section was written. No compiler has run on any commit: the
lead has not cleared it yet. Everything below is written and reviewed by reading only.

Done in code, with tests written first where the rule is new:

- Applied set: built from the typed document as the file holds it; trusted on load only when format, schema and build agree
  (same or older build). Format number `appliedSetFormatVersion`; a fixed-document test pins the member keys.
- Member conflict entries, expiry rule, byte survivor for equal keys, joined ties (order-independent).
- Chapter delete against a restore keeps the recovery entries.
- Old-build simulation: `oldBuildRead` reads bytes the way the shipped build (44893991) does. Old devices push when dirty,
  pull otherwise. New devices add a sticker node and a colour field, which the shipped build drops.
- Setlists carry an optional `updatedAt`, stamped by the store's setlist edits, so a stale rename cannot revert a newer one. This holds only between new builds: a shipped build's setlist copy has no stamp, so it is never judged stale and can still revert a newer synced rename or note (as before the stamp). A shipped build's track removals are not followed either, since a missing member is not a removal without an applied set.
  The realize path's `setlists[i] = set` is the Now Playing setlist, which the merge strips from both sides, so it needs no stamp.
  NOT stamped: `remapSongIds` (a catalog-id remap after an `amrec_` song is indexed) rewrites song ids without a stamp. It is a
  system migration, not an edit, and both devices make the same change; a stale-clock conflict on it is possible but unmeasured.
  A stale side is judged only when it and the base both carry updatedAt, so a shipped build's copy (which drops the field) is
  never judged stale; its edits merge as they did before the stamp.
- Erase stops sync first. `AccountDeletionService` calls `CloudSyncService.pauseForErase()` before its cloud delete: no pass
  or push starts while erasing, and a running pass is waited for (bounded at 10 s); a `defer` resumes on every exit. The
  erase counter (`eraseCount`) stays as the second check: a pass checks it after the merge, before the upload, and after the
  upload returns, before the base is written (`testEraseDuringUploadWritesNoBase`). Tests: `testErasePausesPassesAndWaitsForARunningOne`
  (a save in flight), `testErasePausesAPassAtItsMetadataFetch` (the first await). Limits, stated plainly: an upload already
  in flight cannot be recalled, so that copy stays in the cloud; if a pass outlives the 10 s wait, a save can still land
  between the cloud delete and the local clear, and the counter stops it applying anything on this device. Not covered yet:
  an erase that never gets to run its defer (a crash) leaves the next launch to run a normal pass.
- Deferred wording by reason, one sentence per reason, naming playlists, imported songs or both. `unsupported` ("Update
  PocketDJ on all your devices.") is only for a cloud copy this build cannot read; `busy` ("PocketDJ will try again soon.")
  covers a corrupt local file, a failed local write, an edit or an erase. The phrase "Nothing was changed" is gone: no
  sentence claims anything about the state of the store. A failed write is reported as false by `applyCloudDocument` and
  `ImportedSongsStore.applyMergedDocument`. `applyPull` returns a `PullOutcome` (applied, unreadable, writeFailed): an
  unreadable copy is never written.
- Known limit, not fixed: a downgraded build that cannot read a newer schema defers forever with "will try again soon".
- Setlist stamp: an edit stamps `max(now, previous stamp + 1)`, so a slow clock still stamps after the earlier edit
  (`testALaterEditOnASlowClockStampsAfterTheEarlierOne`).

Known limits, stated plainly:

- Slow clock, narrow case: an old build strips the `updatedAt` stamp from a setlist, then a device whose clock runs slow edits
  that setlist. Its edit carries no stamp the merge can order, so a newer synced edit can win or lose by clock rather than by
  when it was made. Only edits between new builds are ordered by stamp.
- A partial restore shows only the items this build reads whole. Until the update, a device holding that partial copy
  defers its pushes; the restore names what is missing and does not show it as removed.

- A shipped build's setlist copy has no stamp, so it is never judged stale: it can still revert a newer synced rename or note,
  as it does today. Only edits between new builds are protected by `updatedAt`.
- An erase after the 10 s pause wait: a pass still running keeps its one save in flight, and the cloud keeps that copy. Every
  later check in the pass (before each upload, each retry, each base write) also sees the pause, so nothing more is uploaded or
  recorded (`testAPassHeldPastTheWaitUploadsNoMoreAfterTheErase`).
- A sticker written by a new build is dropped from the shared copy by the next old-build edit, and restored by the next new
  build sync. No new device loses it. The shared copy keeps changing while an old device is editing; uploads stop once the
  edits stop. The simulation must assert both before this is accepted.
- A removal made just before an update, and not pushed, is followed only while the set's build is the same or older. A
  downgrade or a format change derives nothing, so the member may return once from the cloud.
- Not measured: CPU per pass on an iPhone, the per-record and per-removal byte budgets, launch decode time. Needs a compiler run.

Open item, proposal only (not built): a cap on the conflicts list. Today nothing caps it. Entries expire only by age (180 days,
`CollectionsSyncMerge.isExpired`), and the stale-content filter drops an entry whose payload is current again.
- What a dropped entry costs the user: a removal entry is their way back to a song they removed (recovery from Conflicts). Dropping
  it does not undo the removal; the song stays removed, and only the recovery path goes.
- Shape: at most 500 entries per playlist, dropping the oldest by `at`, then by key, so every device drops the same ones. 500 per
  playlist alone is not a bound: 160 playlists at 500 entries and about 360 bytes each is about 29 MB. So a document-wide cap is
  needed too (the number is open; the drop order is the same: oldest first, then by key).
- Old builds: they have no cap and union both sides' conflict lists, so an old device that still holds an entry brings it back
  on its next push. The cap holds only once the old builds are gone, or a format bump makes the old builds stop writing. Open:
  which of those we accept, and what the user sees when an entry is dropped (nothing, or a count in Settings).

Still open, in order: the simulation strength items (mutation checks that must go red, expected state tracked per playlist
and member, missing playlists, restore reusing ids, pockets/setlists/chapters/failed pushes/kills/old-build interlude), the
breakage script with seed counts, and CPU.
After the first compile, also: an erase generation counter in CloudSyncService, bumped by `pauseForErase` and checked after
every fetch and before every local write, imported songs included. And: an account deletion interrupted by a crash does not
resume on relaunch, and sync turns back on, the same as shipped.
First after the build: the relaunch test for the partial restore (restore, relaunch, edit, pass; cloud bytes unchanged).
Then: the cost of `readablePartBytes`, which round-trips the whole document once per item on the main thread.

Review fixes since `3630c55c` (test faults, not behaviour): store passes run as `DeviceIdentity.current`, the device the store
stamps into the applied set; fixtures carry `createdAt`/`updatedAt` and chapter `kind`; the fixed-key test also covers
`sourceSongIds`, a duplicate song (`#1`), a mix suggestion keyed by its songId, and a pocket note with no id (the value
fallback, `j:` keys), and runs the typed decode first;
the trust test has a paired same-build positive; the sim checks that stickers added on a new build survive.

Decisions to keep:

- The applied set is trusted only when format, schema and build agree (same or older build). Any other set derives nothing.
- A change to how members are keyed raises `appliedSetFormatVersion`. The fixed-key test is the tripwire.
- Old builds are modelled by reading bytes the shipped way (`oldBuildRead`), not by a second codec.

Expected to fail on the first compile run (not yet seen): `testAppliedKeysOfAFixedDocumentAreWrittenOut` if a key form differs
from the list in the test; `testAppliedSetTrustOnReopen` if the same-build positive does not follow the removal;
`testRemovalOfAnAppliedSongIsFollowed`; `testRenamingASetlistStampsItsUpdatedAt`; `testAStaleSetlistRenameDoesNotRevertANewerOne`;
`testEraseDuringMergeCancelsThePassAndWritesNothing`; `testEraseDuringUploadWritesNoBase`;
`testShippedSetlistEditsSurviveAStampedCopy`; `testALaterEditOnASlowClockStampsAfterTheEarlierOne`;
`testAFailedLocalWriteIsReportedAsFailure`; `testAFailedImportedSongsWriteIsReportedAsFailure`; `testErasePausesPassesAndWaitsForARunningOne`;
`testErasePausesAPassAtItsMetadataFetch`; `testDeferralWordingIsByReason`. The sim may fail on sticker survival if a
new-build sticker is lost; that would be a real finding, not a test fault.

Deliberately not done yet (listed so they are not mistaken for finished): the simulation uses the app's own codec, `computeMerge`
and load rule (the sim's own read path is `oldBuildRead` only for old builds); the old device yielding to a newer cloud copy as
the shipped build does is not asserted; sticker and colour survival at the end of the run is only partly checked (stickers
yes, colour no). Also not yet: the strength items above, the breakage script, CPU, and the byte measurements.

