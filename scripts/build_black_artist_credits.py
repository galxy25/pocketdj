#!/usr/bin/env python3
"""Build public/black-artist-credits.json: the exact raw artist credits the apps may treat as Black.

The "Black artists only" switch (docs/design/black-artists-only.md) matches song.artist EXACTLY against
this list, so it holds only positives: every distinct raw `artist` string, across the catalog indexes,
for which artist_descent.resolve() returns "black" (eligible-black, collab rule: any lead). Nothing
else is ever written: no not_black list, no unknown list.

    build_black_artist_credits.py [--check] [--apply] [--allow-shrink] [--master PATH] [--out PATH] [--public-dir DIR]

  --check        print the counts only; write nothing.
  --apply        write (the default; accepted so the nightly call reads explicitly).
  --allow-shrink write even when the new list is more than 30% smaller than the file on disk.
  --master       artist-descent master (default: artist_descent's master, env ARTIST_DESCENT_MASTER).
  --out          output file (default: <repo>/public/black-artist-credits.json).
  --public-dir   directory holding the catalog indexes (default: <repo>/public).

Idempotent: when the credits (and schema/source/rule) are unchanged the file is left alone, so
generatedAt does not move.

Never publishes a partial or empty result. Exit 2 (nothing written) when: the master is missing, unreadable
or not on the CTO norm; any of the three indexes is missing, unreadable (truncated) or has no songs; the
master has no eligible entries; the credit list comes out empty; or the new list is more than 30% smaller
than the existing file (unless --allow-shrink). The write is temp file + fsync + os.replace.
"""
import argparse
import importlib.util
import json
import os
import sys
import uuid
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
SHRINK_LIMIT = 0.70  # the new list must keep at least this share of the existing one


def load_indexes(public_dir):
    """{index file name: set of raw artist strings}. All three indexes are required, each with songs."""
    found = {}
    for name in INDEXES:
        p = Path(public_dir) / name
        if not p.is_file():
            raise ad.DescentError(f"missing index {p}; refusing to publish from a partial catalog")
        try:
            data = json.loads(p.read_text(encoding="utf-8"))
        except (OSError, ValueError) as e:
            raise ad.DescentError(f"unreadable index {p} (truncated?): {e}")
        songs = data.get("songs") if isinstance(data, dict) else None
        if not isinstance(songs, list) or not songs:
            raise ad.DescentError(f"index {p} has no non-empty songs array")
        creds = set()
        for s in songs:
            a = s.get("artist") if isinstance(s, dict) else None
            if isinstance(a, str) and a.strip():
                creds.add(a)
        found[name] = creds
    return found


def existing_doc(out):
    """The parsed file on disk, or None when it is absent or unreadable."""
    try:
        doc = json.loads(Path(out).read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return None
    return doc if isinstance(doc, dict) else None


def publish(out, credits, allow_shrink=False):
    """Write the document unless its content already matches. Returns "wrote" or "unchanged".
    Raises DescentError (nothing written) when the list would shrink by more than 30% without allow_shrink."""
    out = Path(out)
    cur = existing_doc(out)
    if cur is not None and cur.get("credits") == credits and cur.get("schema") == SCHEMA \
            and cur.get("source") == SOURCE and cur.get("rule") == RULE:
        return "unchanged"
    old_n = len(cur.get("credits") or []) if isinstance(cur, dict) and isinstance(cur.get("credits"), list) else 0
    if old_n and len(credits) < SHRINK_LIMIT * old_n and not allow_shrink:
        raise ad.DescentError(f"refusing to shrink the credit list from {old_n} to {len(credits)} "
                              f"(more than 30% smaller); pass --allow-shrink if this is intended")
    doc = {
        "schema": SCHEMA,
        "generatedAt": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "source": SOURCE,
        "rule": RULE,
        "credits": credits,
    }
    text = json.dumps(doc, ensure_ascii=False, indent=1) + "\n"
    out.parent.mkdir(parents=True, exist_ok=True)
    # Unique temp name in the SAME directory (os.replace must not cross filesystems), fsynced, then renamed.
    tmp = out.with_name(f".{out.name}.{os.getpid()}.{uuid.uuid4().hex}.tmp")
    try:
        with open(tmp, "w", encoding="utf-8") as fh:
            fh.write(text)
            fh.flush()
            os.fsync(fh.fileno())
        os.replace(tmp, out)
    except BaseException:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise
    try:
        dfd = os.open(str(out.parent), os.O_RDONLY)
        try:
            os.fsync(dfd)
        finally:
            os.close(dfd)
    except OSError:
        pass  # directory fsync is best-effort on some filesystems
    return "wrote"


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.split("\n", 1)[0])
    ap.add_argument("--check", action="store_true", help="print counts only; write nothing")
    ap.add_argument("--apply", action="store_true", help="write the file (the default)")
    ap.add_argument("--allow-shrink", action="store_true", help="write even if the list shrinks by more than 30%%")
    ap.add_argument("--master")
    ap.add_argument("--out", default=str(REPO / "public" / "black-artist-credits.json"))
    ap.add_argument("--public-dir", default=str(REPO / "public"))
    a = ap.parse_args(argv)
    try:
        master = Path(a.master).expanduser() if a.master else ad.master_path()
        if not master.is_file():
            raise ad.DescentError(f"master not found: {master}")
        master_data = ad.load_master(str(master))
        ad.require_cto_norm(master_data)
        artists = master_data["artists"]
        if not any(ad._eligible_black(e) for e in artists.values()):
            raise ad.DescentError("master has no eligible entries; refusing to publish an empty list")
        per_index = load_indexes(a.public_dir)
        distinct = set().union(*per_index.values())
        black = sorted(c for c in distinct if ad.resolve(c, artists) == "black")
        if not black:
            raise ad.DescentError("the credit list came out empty; refusing to publish it")
        black_set = set(black)
        by_index = {name: len(creds & black_set) for name, creds in per_index.items()}
        if a.check:
            result = {"credits": len(black), "distinct_credits_scanned": len(distinct), "by_index": by_index}
            print(json.dumps(result, ensure_ascii=False))
            return 0
        old = existing_doc(a.out)
        old_n = len(old.get("credits") or []) if old and isinstance(old.get("credits"), list) else None
        print(f"build_black_artist_credits: new={len(black)} existing={old_n if old_n is not None else 'none'} "
              f"scanned={len(distinct)}", file=sys.stderr)
        status = publish(a.out, black, allow_shrink=a.allow_shrink)
    except ad.DescentError as e:
        print(f"build_black_artist_credits: {e}", file=sys.stderr)
        return 2
    result = {"credits": len(black), "distinct_credits_scanned": len(distinct), "by_index": by_index}
    print(f"build_black_artist_credits: {status} {a.out} ({len(black)} credits)", file=sys.stderr)
    print(json.dumps(result, ensure_ascii=False))
    return 0


if __name__ == "__main__":
    sys.exit(main())
