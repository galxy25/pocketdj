#!/usr/bin/env python3
"""Build public/black-artist-credits.json: the exact raw artist credits the apps may treat as Black.

The "Black artists only" switch (docs/design/black-artists-only.md) matches song.artist EXACTLY against
this list, so it holds only positives: every distinct raw `artist` string, across the catalog indexes,
for which artist_descent.resolve() returns "black" (eligible-black, collab rule: any lead). Nothing
else is ever written: no not_black list, no unknown list.

    build_black_artist_credits.py [--check] [--apply] [--master PATH] [--out PATH] [--public-dir DIR]

  --check        print the counts only; write nothing.
  --apply        write (the default; accepted so the nightly call reads explicitly).
  --master       artist-descent master (default: artist_descent's master, env ARTIST_DESCENT_MASTER).
  --out          output file (default: <repo>/public/black-artist-credits.json).
  --public-dir   directory holding the catalog indexes (default: <repo>/public).

Idempotent: when the credits (and schema/source/rule) are unchanged the file is left alone, so
generatedAt does not move. Exit 2 when the master or an index is unreadable, or the master is missing
(an empty list must never replace a good one).
"""
import argparse
import importlib.util
import json
import os
import sys
from datetime import datetime, timezone
from pathlib import Path

HERE = Path(__file__).resolve().parent
REPO = HERE.parent

_spec = importlib.util.spec_from_file_location("artist_descent", str(HERE / "artist_descent.py"))
ad = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(ad)

INDEXES = ("current-index.json", "apple-music-index.json", "digital-index.json")
SCHEMA = 1
SOURCE = "data/artist-descent.json"
RULE = "eligible-black: blackArtist true AND (verified OR manual); collab: any lead"


def scan_indexes(public_dir):
    """{index file name: set of raw artist strings}, for the indexes that exist."""
    found = {}
    for name in INDEXES:
        p = Path(public_dir) / name
        if not p.is_file():
            continue
        try:
            data = json.loads(p.read_text(encoding="utf-8"))
        except (OSError, ValueError) as e:
            raise ad.DescentError(f"cannot read index {p}: {e}")
        songs = data.get("songs") if isinstance(data, dict) else None
        if not isinstance(songs, list):
            raise ad.DescentError(f"index {p} has no songs array")
        creds = set()
        for s in songs:
            a = s.get("artist") if isinstance(s, dict) else None
            if isinstance(a, str) and a.strip():
                creds.add(a)
        found[name] = creds
    return found


def write_if_changed(out, credits):
    """Write the document unless its credits/schema/source/rule already match. Returns True when written."""
    out = Path(out)
    if out.is_file():
        try:
            cur = json.loads(out.read_text(encoding="utf-8"))
            if (cur.get("credits") == credits and cur.get("schema") == SCHEMA
                    and cur.get("source") == SOURCE and cur.get("rule") == RULE):
                return False
        except (OSError, ValueError, AttributeError):
            pass  # unreadable or foreign file: replace it
    doc = {
        "schema": SCHEMA,
        "generatedAt": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "source": SOURCE,
        "rule": RULE,
        "credits": credits,
    }
    out.parent.mkdir(parents=True, exist_ok=True)
    tmp = out.with_suffix(out.suffix + ".tmp")
    tmp.write_text(json.dumps(doc, ensure_ascii=False, indent=1) + "\n", encoding="utf-8")
    os.replace(tmp, out)
    return True


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.split("\n", 1)[0])
    ap.add_argument("--check", action="store_true", help="print counts only; write nothing")
    ap.add_argument("--apply", action="store_true", help="write the file (the default)")
    ap.add_argument("--master")
    ap.add_argument("--out", default=str(REPO / "public" / "black-artist-credits.json"))
    ap.add_argument("--public-dir", default=str(REPO / "public"))
    a = ap.parse_args(argv)
    try:
        master = Path(a.master).expanduser() if a.master else ad.master_path()
        if not master.is_file():
            raise ad.DescentError(f"master not found: {master}")
        artists = ad.load_master(str(master))["artists"]
        per_index = scan_indexes(a.public_dir)
        if not per_index:
            raise ad.DescentError(f"no catalog index found in {a.public_dir}")
        distinct = set().union(*per_index.values())
        black = sorted(c for c in distinct if ad.resolve(c, artists) == "black")
        black_set = set(black)
        by_index = {name: len(creds & black_set) for name, creds in per_index.items()}
    except ad.DescentError as e:
        print(f"build_black_artist_credits: {e}", file=sys.stderr)
        return 2
    result = {"credits": len(black), "distinct_credits_scanned": len(distinct), "by_index": by_index}
    if a.check:
        print(json.dumps(result, ensure_ascii=False))
        return 0
    wrote = write_if_changed(a.out, black)
    print(f"build_black_artist_credits: {'wrote' if wrote else 'unchanged'} {a.out} ({len(black)} credits)",
          file=sys.stderr)
    print(json.dumps(result, ensure_ascii=False))
    return 0


if __name__ == "__main__":
    sys.exit(main())
