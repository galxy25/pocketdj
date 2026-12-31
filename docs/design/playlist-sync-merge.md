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

A missing id WITHOUT a tombstone is never a deletion. Old builds drop unknown fields and write
whole documents, so an absent id may just be one they never knew about. Deleted on one side and
edited on the other since the base: the edit is kept and the tombstone dropped.

### 3. Conflicts never lose data

When both sides changed the same entity, one version stays in place (newer `updatedAt`, ties by
canonical bytes, so both devices pick the same one). The other is stored in
`CollectionsDocument.conflicts`: `{kind, id, device, at, payload}`, additive-optional. A conflict is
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
  they re-save. A copy without it is not trusted for absences (its missing members are not removals).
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

## Known limits

- **Mixed builds can lose a member (open).** An old build's unmarked overwrite can drop a member a new
  build never saw. The new build stamps the marker on the copy at push, so a later merge on another device
  reads the absence as a trusted removal. Members have no per-member provenance, so the model cannot tell
  "removed" from "never had it" here. The randomized simulation asserts member survival only for
  all-new-build seeds; settling is asserted for all seeds. Fixing this needs per-member tombstones or
  revisions (a design decision, not a patch).
- **Clock skew on the stale rule.** A device whose clock is behind the base's can have its real removal
  ignored until its clock catches up. This is the wording of decision 1 (stale = `updatedAt` older than the
  base) and is accepted for now.
- **Local apply drops unknown fields.** The merged document is merged raw, but the local apply goes through
  the typed model, which drops fields this build does not know.
- The store model drops fields it does not know when it re-encodes. A mixed-version device can
  therefore strip newer fields from an entity once it saves. Every device must update.
- Tombstones are pruned after 180 days. A device offline for longer can see a deleted playlist
  return, and the next merge keeps it. That is the accepted trade-off.
- `lastAddTarget` tie-break uses file modification times, which are not identical across devices.
  Two devices changing it at the same instant may settle on different values for one pass; the
  base snapshot stops the flip-flop on the next pass.
- Conflicts accumulate until a person resolves them or the content converges.

## Rollout

Every device needs this build. An older build can still overwrite the cloud document (the case
this change tolerates, but it cannot prevent). The release note must say so.

Release note (pending the imported-songs revision work, decisions I1–I5): songs removed before this
update may come back on the first sync after it. Removal is now ordered by a per-song revision, and
tombstones from older builds carry no revision, so they cannot remove a song by themselves.

## Tests

- `Tests/Unit/CollectionsSyncMergeTests.swift`: 17 pure merge cases, including symmetry over 400
  generated pairs and the fixed-point check. Run through a local assertion shim with `swiftc`
  (no xcodebuild): all pass.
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
