# Rip manifest safety net + `/status`

**Incident (2026-11-28 → 12-02).** `loadManifest()` swallowed any `aws` error and started with `{}`. After a boot
with a failed read, the server re-registered the 1,258 digital rows, saved, and replaced a 6,411-entry
`rips/manifest.json` with ~1,300. ~4,650 good rips stayed in S3 but no client could see them, so apps re-ripped
(real time, one lane) songs that already existed. It was found by accident on 2026-12-02 (a DJ-mode investigation).

## What the server does now
| Piece | Behaviour |
|---|---|
| Fail-closed load | 3 tries; on failure the server stays *unloaded*: `POST /rip` + `/rip-collection` → 503, saves blocked, retries every 60 s until S3 answers. Only a truly missing object may start empty, and only if no high-water mark exists. |
| Shrink guard | `~/.pocketdj/manifest-highwater.json`; a save below 50 % of it is refused (`RIP_MANIFEST_SHRINK_OK=1` overrides for a deliberate purge). |
| Daily backup | `rips/manifest-backups/manifest-YYYYMMDD.json`, newest 14 kept (bucket versioning is off). |
| Orphan sweep | At boot+90 s and every 6 h: lists `rips/`, adopts length-valid orphans (same rule as `/rip-repair`, 256 kbps CBR duration from bytes) with their stems/beat-grid/lyrics/timbre/waveform, reports short/long ones. `RIP_ORPHAN_ADOPT=0` = report only; `RIP_ORPHAN_SWEEP=0` = off. |
| `GET /status` | Verdict `ok|warn|action` + per-check detail + `repairs` (user-tier auth). |
| `POST /repair {action}` | `reload-manifest`, `reconcile-manifest` — safe, idempotent, no deletes (user-tier auth). |

The app's **Settings ▸ Import server ▸ Test connection** now shows the verdict and a button per repair.

Code: `scripts/lib/{manifest-reconcile,manifest-guard,server-status}.mjs`; tests `tests/unit/manifest-guard.test.mjs`,
`scripts/test/rip-manifest-guard-e2e.mjs`.
