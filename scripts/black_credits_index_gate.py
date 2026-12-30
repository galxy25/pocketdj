#!/usr/bin/env python3
"""Sanity gate for the catalog indexes that feed build_black_artist_credits.py.

A truncated or emptied index would make the builder drop artists from the list. Before a publish builds from
the fetched indexes, this gate checks each one:
  - it must parse as JSON and hold a `songs` array;
  - its song count must be at least 90% of the same index's count at the last successful publish (the state
    file, written by `record`). With no state, or a damaged or incomplete one, the reference is the committed
    copy (--reference DIR).

    black_credits_index_gate.py check  --src DIR --state FILE [--reference DIR] [--allow-shrink]
    black_credits_index_gate.py record --src DIR --state FILE

check: exit 0 when every index passes (or there is no reference to compare with), exit 2 when one fails, with
the index name and both counts on stderr. --allow-shrink is a deliberate override for a human who has checked
the shrink; the publish script passes it only when its own --allow-index-shrink flag was given.
record: writes the current counts (atomically) as the new reference. Called only after a successful publish.
"""
import argparse
import json
import os
import sys
import uuid
from pathlib import Path

INDEXES = ("current-index.json", "apple-music-index.json", "digital-index.json")
MIN_PERCENT = 90


def song_count(path):
    """The number of songs, or raise ValueError when the file is missing, unparseable or has no songs array."""
    try:
        data = json.loads(Path(path).read_text(encoding="utf-8"))
    except (OSError, ValueError) as e:
        raise ValueError(f"unreadable ({e})")
    songs = data.get("songs") if isinstance(data, dict) else None
    if not isinstance(songs, list):
        raise ValueError("no songs array")
    return len(songs)


def load_state(state):
    """The recorded counts, or None unless the file holds a whole-number count for every index."""
    try:
        doc = json.loads(Path(state).read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return None
    counts = doc.get("counts") if isinstance(doc, dict) else None
    if not isinstance(counts, dict) or not all(type(counts.get(n)) is int for n in INDEXES):
        return None
    return counts


def check(src, state, reference=None, allow_shrink=False):
    counts = {}
    for name in INDEXES:
        try:
            counts[name] = song_count(Path(src) / name)
        except ValueError as e:
            print(f"black_credits_index_gate: index {name} failed the check: {e}; nothing published", file=sys.stderr)
            return 2
    ref = load_state(state)
    source = "last publish"
    if ref is None and reference:
        ref = {}
        for name in INDEXES:
            try:
                ref[name] = song_count(Path(reference) / name)
            except ValueError:
                pass  # no committed copy of this index: nothing to compare it with
        source = "committed copy"
    if ref is None:
        print("black_credits_index_gate: no reference counts yet; nothing to compare", file=sys.stderr)
        return 0
    failed = []
    for name in INDEXES:
        old = ref.get(name)
        if isinstance(old, int) and old > 0 and counts[name] * 100 < old * MIN_PERCENT:
            failed.append(f"{name}: {counts[name]} songs now, {old} at the {source} (minimum {old * MIN_PERCENT // 100})")
    if failed:
        for line in failed:
            print(f"black_credits_index_gate: index shrank too far: {line}", file=sys.stderr)
        if allow_shrink:
            print("black_credits_index_gate: --allow-index-shrink given: publishing anyway", file=sys.stderr)
            return 0
        print("black_credits_index_gate: nothing published (pass --allow-index-shrink only after checking the shrink)",
              file=sys.stderr)
        return 2
    return 0


def record(src, state):
    counts = {name: song_count(Path(src) / name) for name in INDEXES}
    out = Path(state)
    out.parent.mkdir(parents=True, exist_ok=True)
    tmp = out.with_name(f".{out.name}.{os.getpid()}.{uuid.uuid4().hex}.tmp")
    tmp.write_text(json.dumps({"counts": counts}, sort_keys=True) + "\n", encoding="utf-8")
    os.replace(tmp, out)
    return 0


def main(argv=None):
    ap = argparse.ArgumentParser()
    sub = ap.add_subparsers(dest="cmd", required=True)
    c = sub.add_parser("check")
    c.add_argument("--src", required=True)
    c.add_argument("--state", required=True)
    c.add_argument("--reference")
    c.add_argument("--allow-shrink", action="store_true")
    r = sub.add_parser("record")
    r.add_argument("--src", required=True)
    r.add_argument("--state", required=True)
    a = ap.parse_args(argv)
    if a.cmd == "check":
        return check(a.src, a.state, a.reference, a.allow_shrink)
    return record(a.src, a.state)


if __name__ == "__main__":
    sys.exit(main())
