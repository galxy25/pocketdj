// Pair an album's audioTracks 1:1 with its trackList, so the apps know where each song ends.
// The apps ignore detected song ends when the two counts differ (AlbumFileTimeline.swift, derive),
// and the song then plays on to the next known start. Usage: node scripts/pair-vinyl-segments.mjs [--apply] <albumId>…
import { readFileSync, writeFileSync } from 'node:fs';
const FILE = 'public/current-index.json', GRACE = 15_000;
const args = process.argv.slice(2), apply = args.includes('--apply'), ids = args.filter((a) => a !== '--apply');
const raw = readFileSync(FILE, 'utf8'), idx = JSON.parse(raw), songs = new Map(idx.songs.map((s) => [s.id, s]));
for (const id of ids) {
  const a = idx.albums.find((x) => x.id === id);
  if (!a) throw new Error(`no album ${id}`);
  const all = a.audioTracks, before = all.length;
  a.audioTracks = a.trackList.map((sid) => {
    const p = songs.get(sid).pointer ?? {};
    if (p.startMs == null) return {};   // not found on the record: no start, no end
    const seg = all.find((s) => s.startMs === p.startMs);
    if (!seg || seg.endMs !== p.endMs) throw new Error(`${id} ${sid}: no segment matches its pointer`);
    // The apps add a 15 s fade grace; stop it at the next sound on the record, listed or not.
    const next = Math.min(...all.map((s) => s.startMs).filter((ms) => ms >= seg.endMs));
    return { ...seg, endMs: Math.min(seg.endMs, next - GRACE) };
  });
  console.log(`${a.name}: ${before} segments -> ${a.audioTracks.length} (${a.trackList.length} tracks)`);
}
if (apply) writeFileSync(FILE, JSON.stringify(idx) + (raw.endsWith('\n') ? '\n' : ''));
