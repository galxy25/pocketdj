#!/usr/bin/env python3
"""PocketDJ is the source of truth for per-artist African-descent metadata (schema 2).

Master:   ~/.pocketdj/descent/pocketdj/data/artist-descent.json   {"schema", "updated_at", "norm_source", "artists"}
History:  data/artist-descent-history.jsonl (append-only archive of evicted snapshots)
Export:   ~/.africanintellect/content-audio/black-artists.json (read copy: history and proposals stripped)

    artist_descent.py upsert RESULTS.json [--by NAME] [--lock-timeout S] [--commit]
    artist_descent.py set NAME true|false|unknown "why" [--by NAME] [--lock-timeout S] [--commit]
    artist_descent.py import CTO_FILE [--overlay OVERLAY_FILE] [--lock-timeout S] [--commit]
    artist_descent.py export [--out PATH] [--lock-timeout S]
    artist_descent.py diff CTO_FILE [--overlay OVERLAY_FILE]
    artist_descent.py resolve ARTIST_CREDIT
    artist_descent.py keys < NAMES.json          (JSON array of names in, [{name,key,status,decided,prior_decision}] out)
    artist_descent.py task-texts                 (the CTO research instructions + backfill rules, read by AST)
    artist_descent.py commit

Exit codes: 0 ok; 2 bad input / validation / corrupt master / refused write; 3 diff mismatch;
4 export failed (after a master write, the counts JSON carries "export_error"); 5 push failed after the
commit (the JSON carries "push":"failed"); 75 master lock busy.
Git runs outside the master lock (except commit, export and the reconcile step), each call with a 20s timeout.

Consumers must never offer an exclude-Black filter; this tool provides no such option.
Env overrides: ARTIST_DESCENT_MASTER, ARTIST_DESCENT_EXPORT, ARTIST_DESCENT_NORM_PY,
ARTIST_DESCENT_ALLOW_FALLBACK_NORM=1, ARTIST_DESCENT_COMMIT_AUTHOR, DESCENT_CTO_MUSIC_DIR, DESCENT_BACKFILL_PY.
"""
import argparse
import ast
import copy
import fcntl
import importlib.util
import json
import os
import re
import subprocess
import sys
import tempfile
import time
import unicodedata
from contextlib import contextmanager
from datetime import datetime, timezone
from pathlib import Path

CTO_NORM_PY = Path.home() / ".africanintellect/runtime/africanintellect/non-profit/tools/video/music/black_artists.py"
DEFAULT_MASTER = Path.home() / ".pocketdj/descent/pocketdj/data/artist-descent.json"
DEFAULT_EXPORT = Path.home() / ".africanintellect/content-audio/black-artists.json"
CTO_MUSIC_DIR = Path.home() / ".africanintellect/runtime/africanintellect/non-profit/tools/video/music"
BACKFILL_PY = Path.home() / ".africanintellect/content-audio/bin/descent_backfill.py"
SCHEMA = 2
HISTORY_CAP = 20
PROPOSAL_CAP = 20
EXIT_OK, EXIT_BAD, EXIT_DIFF, EXIT_EXPORT, EXIT_LOCK = 0, 2, 3, 4, 75
EXIT_PUSH = 5
# "pending" = a collection artist seeded for research, not yet decided. It must be blackArtist "unknown",
# unverified, and it only ever CREATES an entry: a pending seed never replaces an existing one.
ALLOWED_BASIS = {"wikidata", "playlist", "model", "web", "manual", "pending"}
COUNT_KEYS = ("upserted", "unchanged", "skipped_manual", "skipped_stale", "proposed",
              "rejected_manual", "rejected_key", "skipped_seed")
# Fields that do not count as a content change for the "unchanged" check.
IGNORED_FOR_COMPARE = {"history", "updated_at", "replaced_at", "decided_at", "decided_by"}
IGNORED_FOR_DIFF = {"history", "proposals"}


class DescentError(Exception):
    """Bad input, validation failure, corrupt master, or a refused write. Exit 2."""


class LockBusy(Exception):
    """The master lock was not acquired before the deadline. Exit 75."""


class ExportFailed(Exception):
    def __init__(self, result, err):
        super().__init__(str(err))
        self.result = result


# ------------------------------------------------------------------ norm
_FEAT_SPEC = re.compile(r"\s*[\(\[]?\s*\b(?:feat\.?|ft\.?|featuring)\s.*$", re.I)


def norm_fallback(name):
    s = _FEAT_SPEC.sub("", name or "").strip()
    s = unicodedata.normalize("NFKD", s).encode("ascii", "ignore").decode().casefold()
    s = s.replace("&", " and ").replace("$", "s")
    s = re.sub(r"[^a-z0-9]+", " ", s)
    return re.sub(r"\s+", " ", s).strip()


_NORM_CACHE = {}


def _norm_info():
    """(norm function, "cto" | "fallback"). The CTO module is used when it loads."""
    env = os.environ.get("ARTIST_DESCENT_NORM_PY")
    path = Path(env).expanduser() if env else CTO_NORM_PY
    key = str(path)
    if key not in _NORM_CACHE:
        fn = None
        if path.is_file():
            try:
                spec = importlib.util.spec_from_file_location("_cto_black_artists", str(path))
                mod = importlib.util.module_from_spec(spec)
                spec.loader.exec_module(mod)
                fn = mod.norm
            except Exception:
                fn = None
        _NORM_CACHE[key] = (fn, "cto") if fn else (norm_fallback, "fallback")
    return _NORM_CACHE[key]


def norm(name):
    return _norm_info()[0](name)


def norm_source():
    return _norm_info()[1]


def _fallback_allowed():
    return os.environ.get("ARTIST_DESCENT_ALLOW_FALLBACK_NORM") == "1"


# ------------------------------------------------------------------ credit parsing
_FEAT_BRACKET = re.compile(r"\s*[\(\[]\s*(?:featuring|feat\.?|ft\.?)\b[^\)\]]*[\)\]]", re.I)
_LEAD_SEP_LOOKAHEAD = r"(?=\s+&\s+|,\s|\s+x\s|\s+with\s|\s+and\s|\s+/\s|;\s|\s+\+\s|\s+vs\.?\s|$)"
_FEAT_RUN = re.compile(r"(?:^|\s+)(?:featuring|feat\.?|ft\.?)\s*[^\s\(\[].*?" + _LEAD_SEP_LOOKAHEAD, re.I)
_SEP = re.compile(r"\s+&\s+|,\s*|\s+x\s+|\s+and\s+|\s+with\s+|\s+/\s+|;\s*|\s+\+\s+|\s+vs\.?\s+", re.I)
_LEADING_AND = re.compile(r"(?:and|&)\s+", re.I)


def primary(credit):
    """The credit without featured guests: a bracketed "(feat. ...)" group, or an unbracketed
    "feat./ft./featuring ..." run up to the next lead separator."""
    s = _FEAT_BRACKET.sub(" ", credit or "")
    s = _FEAT_RUN.sub(" ", s)
    return re.sub(r"\s+", " ", s).strip()


def _segments(lead):
    """Split a lead credit into (start, end) spans of `lead`. " x " and " with " only split when both
    sides are longer than one character. A leading "and" / "&" on a part is dropped."""
    matches = list(_SEP.finditer(lead))
    accepted = []
    last_end = 0
    for i, m in enumerate(matches):
        sep = m.group(0).strip().lower()
        if sep in ("x", "with"):
            left = lead[last_end:m.start()].strip()
            nxt = matches[i + 1].start() if i + 1 < len(matches) else len(lead)
            right = lead[m.end():nxt].strip()
            if len(left) <= 1 or len(right) <= 1:
                continue
        accepted.append(m)
        last_end = m.end()
    bounds = []
    pos = 0
    for m in accepted:
        bounds.append((pos, m.start()))
        pos = m.end()
    bounds.append((pos, len(lead)))
    out = []
    for a, b in bounds:
        raw = lead[a:b]
        s = raw.strip()
        off = a + (len(raw) - len(raw.lstrip()))
        m = _LEADING_AND.match(s)
        if m:
            off += m.end()
            s = s[m.end():]
        if s.strip():
            out.append((off, off + len(s.strip())))
    return out


# ------------------------------------------------------------------ paths
def master_path():
    env = os.environ.get("ARTIST_DESCENT_MASTER")
    return Path(env).expanduser() if env else DEFAULT_MASTER


def history_path():
    return master_path().parent / "artist-descent-history.jsonl"


def export_path():
    env = os.environ.get("ARTIST_DESCENT_EXPORT")
    return Path(env).expanduser() if env else DEFAULT_EXPORT


def now():
    return datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def _check_write_allowed():
    if not os.environ.get("ARTIST_DESCENT_MASTER") and master_path().resolve() != DEFAULT_MASTER.resolve():
        raise DescentError("refusing to write: master is not the canonical path and ARTIST_DESCENT_MASTER is unset")
    src = norm_source()
    if src == "fallback" and not _fallback_allowed():
        raise DescentError("refusing to write: CTO norm module not loadable (set "
                           "ARTIST_DESCENT_ALLOW_FALLBACK_NORM=1 to use the local fallback)")


# ------------------------------------------------------------------ file I/O
def _basis_of(e):
    return str((e or {}).get("basis") or "").strip().lower()


def _checked_at(e):
    ev = (e or {}).get("evidence")
    return (ev.get("checked_at") if isinstance(ev, dict) else None) or (e or {}).get("decided_at") or ""


def _variants(e):
    return sorted(set((e or {}).get("variants") or []))


def _strip_history(e):
    return {k: v for k, v in e.items() if k != "history"}


def _export_entry(e):
    return {k: v for k, v in e.items() if k not in ("history", "proposals")}


def _canon(obj):
    return json.dumps(obj, sort_keys=True, ensure_ascii=False)


def _dedupe(*lists):
    seen, out = set(), []
    for lst in lists:
        for item in lst:
            c = _canon(item)
            if c not in seen:
                seen.add(c)
                out.append(item)
    return out


def load_master(path=None):
    p = Path(path).expanduser() if path else master_path()
    if not p.exists():
        return {"schema": SCHEMA, "updated_at": None, "norm_source": None, "artists": {}}
    try:
        data = json.loads(p.read_text(encoding="utf-8"))
    except (OSError, ValueError) as e:
        raise DescentError(f"corrupt master {p}: {e}")
    if not isinstance(data, dict) or not isinstance(data.get("artists"), dict):
        raise DescentError(f"corrupt master {p}: no artists object")
    schema = data.get("schema", SCHEMA)
    if not isinstance(schema, int) or schema > SCHEMA:
        raise DescentError(f"master {p} has schema {schema!r}; this tool reads schema <= {SCHEMA}")
    data.setdefault("updated_at", None)
    data.setdefault("norm_source", None)
    return data


def read_artists(path):
    p = Path(path).expanduser()
    if not p.exists():
        raise DescentError(f"file not found: {p}")
    try:
        raw = json.loads(p.read_text(encoding="utf-8"))
    except (OSError, ValueError) as e:
        raise DescentError(f"cannot read {p}: {e}")
    if not isinstance(raw, dict) or not isinstance(raw.get("artists"), dict):
        raise DescentError(f"{p} has no artists object")
    return raw["artists"]


def atomic_write_json(path, obj):
    path = Path(path)
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp = tempfile.mkstemp(dir=str(path.parent), prefix="." + path.name + ".", suffix=".tmp")
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            json.dump(obj, f, indent=2, ensure_ascii=False)
            f.write("\n")
            f.flush()
            os.fsync(f.fileno())
        os.chmod(tmp, 0o644)
        os.replace(tmp, path)
    except BaseException:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise
    try:
        dfd = os.open(str(path.parent), os.O_RDONLY)
        try:
            os.fsync(dfd)
        finally:
            os.close(dfd)
    except OSError:
        pass


def _append_jsonl(path, rows):
    with open(path, "a", encoding="utf-8") as f:
        for r in rows:
            f.write(json.dumps(r, ensure_ascii=False) + "\n")
        f.flush()
        os.fsync(f.fileno())


@contextmanager
def master_lock(timeout):
    """Exclusive flock on <master>.lock. Yields the deadline (lock wait + load + write share it)."""
    master = master_path()
    master.parent.mkdir(parents=True, exist_ok=True)
    lock_file = master.with_name(master.name + ".lock")
    deadline = time.monotonic() + max(0.0, float(timeout))
    fh = open(lock_file, "a+")
    try:
        while True:
            try:
                fcntl.flock(fh.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
                break
            except BlockingIOError:
                if time.monotonic() >= deadline:
                    raise LockBusy(f"{lock_file} still held after {timeout}s")
                time.sleep(0.05)
        yield deadline
    finally:
        fh.close()


# ------------------------------------------------------------------ validation / entries
def _nonempty(v):
    if isinstance(v, str):
        return bool(v.strip())
    if isinstance(v, (dict, list)):
        return len(v) > 0
    return bool(v)


def _normalize_incoming(raw):
    e = copy.deepcopy(raw)
    hist = e.pop("history", None) or []
    if not isinstance(hist, list) or not all(isinstance(h, dict) for h in hist):
        raise DescentError("history must be a list of objects")
    artist = e.get("artist")
    if not isinstance(artist, str) or not artist.strip():
        raise DescentError("entry needs a non-empty artist")
    variants = e.get("variants", [])
    if not isinstance(variants, list) or not all(isinstance(v, str) for v in variants):
        raise DescentError(f"{artist!r}: variants must be a list of strings")
    e["variants"] = sorted(set(variants))
    bl = e.get("blackArtist")
    if not (bl is True or bl is False or bl == "unknown"):
        raise DescentError(f"{artist!r}: blackArtist must be true, false or \"unknown\"")
    basis = e.get("basis")
    if not isinstance(basis, str) or basis.strip().lower() not in ALLOWED_BASIS:
        raise DescentError(f"{artist!r}: basis must be one of {sorted(ALLOWED_BASIS)}")
    e["basis"] = basis.strip().lower()
    verified = e.get("verified", False)
    if not isinstance(verified, bool):
        raise DescentError(f"{artist!r}: verified must be a bool")
    e["verified"] = verified
    if verified and not _nonempty(e.get("evidence")):
        raise DescentError(f"{artist!r}: verified entries need non-empty evidence")
    if e["basis"] == "pending" and (bl != "unknown" or verified):
        raise DescentError(f"{artist!r}: a pending seed must be blackArtist \"unknown\" and unverified")
    return e, hist


def _trim_history(hist, key, evicted):
    while len(hist) > HISTORY_CAP:
        idx = next((i for i, h in enumerate(hist) if _basis_of(h) != "manual"), None)
        if idx is None:
            break  # only manual snapshots left: never evicted
        evicted.append({"key": key, "evicted_at": now(), "snapshot": hist.pop(idx)})
    return hist


_PROPOSAL_IGNORE = {"proposed_at", "history", "proposals", "decided_by", "decided_at", "replaced_at"}


def _proposal_key(p):
    q = {k: v for k, v in p.items() if k not in _PROPOSAL_IGNORE}
    if isinstance(q.get("evidence"), dict):
        q["evidence"] = {k: v for k, v in q["evidence"].items() if k != "checked_at"}
    return _canon(q)


def _add_proposal(entry, inc):
    """Append the incoming entry to entry["proposals"] (capped). Returns True only when the list grew."""
    p = {k: v for k, v in inc.items() if k not in ("history", "proposals")}
    key = _proposal_key(p)
    if any(_proposal_key(x) == key for x in (entry.get("proposals") or [])):
        return False
    p["proposed_at"] = now()
    entry["proposals"] = (list(entry.get("proposals") or []) + [p])[-PROPOSAL_CAP:]
    return True


def _comparable(e):
    out = {k: v for k, v in e.items() if k not in IGNORED_FOR_COMPARE}
    if isinstance(out.get("evidence"), dict):
        out["evidence"] = {k: v for k, v in out["evidence"].items() if k != "checked_at"}
    out["variants"] = _variants(e)
    return out


def _canon_for_diff(e):
    out = {k: v for k, v in e.items() if k not in IGNORED_FOR_DIFF}
    out["variants"] = _variants(e)
    return out


def _merge(arts, entries, by, allow_manual, import_manual):
    """Apply incoming entries to `arts` in place. Returns (counts, changed, evicted_rows)."""
    counts = dict.fromkeys(COUNT_KEYS, 0)
    evicted = []
    changed = False
    for key, raw in entries.items():
        if not isinstance(raw, dict):
            raise DescentError(f"entry {key!r} is not an object")
        inc, inc_hist = _normalize_incoming(raw)
        expected = norm(inc["artist"])
        if key != expected:
            counts["rejected_key"] += 1
            continue
        if any(norm(v) not in ("", expected) and _basis_of(arts.get(norm(v))) == "manual"
               for v in inc["variants"]):
            counts["rejected_key"] += 1
            continue
        old = arts.get(key)
        old_basis = _basis_of(old)
        if inc["basis"] == "pending" and old is not None:
            counts["skipped_seed"] += 1  # seeds only create; never touch a decided (or already seeded) entry
            continue
        if inc["basis"] == "manual" and not allow_manual:
            if import_manual and old_basis != "manual":
                pass  # import may add a manual entry where none exists or the existing one is not manual
            elif import_manual:
                counts["skipped_manual"] += 1
                if _add_proposal(old, inc):
                    changed = True
                continue
            else:
                counts["rejected_manual"] += 1
                if old is not None and _add_proposal(old, inc):
                    changed = True
                continue
        if old is not None:
            if old_basis == "manual" and inc["basis"] != "manual":
                counts["skipped_manual"] += 1
                if _add_proposal(old, inc):
                    changed = True
                continue
            if _checked_at(inc) < _checked_at(old):
                counts["skipped_stale"] += 1
                continue
            if inc["basis"] != "manual" and old.get("verified") is True and (
                    inc["verified"] is not True or inc["blackArtist"] == "unknown"):
                counts["proposed"] += 1
                if _add_proposal(old, inc):
                    changed = True
                continue
        merged = _strip_history(old) if old is not None else {}
        merged.update(inc)
        merged["variants"] = sorted(set(_variants(old)) | set(inc["variants"]))
        props = _dedupe((old or {}).get("proposals") or [], inc.get("proposals") or [])[-PROPOSAL_CAP:]
        if props or "proposals" in (old or {}) or "proposals" in inc:
            merged["proposals"] = props
        if merged.get("verified") is True:
            merged.pop("needs_browser", None)
        if by:
            merged["decided_by"] = by
        if old is not None and _comparable(old) == _comparable(merged):
            counts["unchanged"] += 1
            continue
        hist = _dedupe([_strip_history(h) for h in (old or {}).get("history") or []],
                       [_strip_history(h) for h in inc_hist])
        if old is not None:
            snap = _strip_history(old)
            snap["replaced_at"] = now()
            hist.append(snap)
        merged["history"] = _trim_history(hist, key, evicted)
        arts[key] = merged
        counts["upserted"] += 1
        changed = True
    return counts, changed, evicted


def _transact(entries, by=None, allow_manual=False, import_manual=False, lock_timeout=30,
              do_export=True, commit=False):
    """Read, merge, write, commit, export under the lock; then (outside it) pull, push. The commit happens
    before the export, so an export failure still leaves the master committed."""
    _check_write_allowed()
    result = {}
    export_err = None
    with master_lock(lock_timeout) as deadline:
        data = load_master()
        arts = data["artists"]
        if arts and data.get("norm_source") and data["norm_source"] != norm_source():
            raise DescentError(f"master was built with norm_source={data['norm_source']!r}; "
                               f"current is {norm_source()!r}. Refusing to mix key spaces.")
        counts, changed, evicted = _merge(arts, entries, by, allow_manual, import_manual)
        result.update(counts)
        if changed:
            if time.monotonic() > deadline:
                raise LockBusy("lock deadline passed before the write; nothing written")
            _write_master(data, arts, evicted)
        if commit:
            summary = " ".join(f"{k}={v}" for k, v in counts.items() if v) or "no changes"
            result["commit"] = _commit_local(summary)
        if do_export:
            export_err = _export_into(result)
    if commit:
        if result["commit"] in ("skipped", "failed"):
            result["push"] = "skipped"
        else:
            result["push"], push_err = _push_cycle(lock_timeout)
            export_err = export_err or push_err
    if export_err is not None:
        raise ExportFailed(result, export_err)
    return result



def upsert(entries, by=None, lock_timeout=30, allow_manual=False, import_manual=False):
    """Merge {key: entry} into the master. Returns the counts. Does not export."""
    return _transact(entries, by=by, allow_manual=allow_manual, import_manual=import_manual,
                     lock_timeout=lock_timeout, do_export=False)


def _set_entry(name, value, why, by):
    if not isinstance(why, str) or not why.strip():
        raise DescentError("set needs a non-empty why")
    key = norm(name)
    if not key:
        raise DescentError(f"cannot derive a key from {name!r}")
    val = {"true": True, "false": False, "unknown": "unknown"}[value.lower()]
    ts = now()
    return key, {
        "artist": name,
        "variants": [name],
        "blackArtist": val,
        "basis": "manual",
        "verified": True,
        "evidence": {"note": why, "method": "manual", "checked_at": ts},
        "decided_by": by,
        "decided_at": ts,
    }


def set_decision(name, value, why, by="levi", lock_timeout=30, commit=False, do_export=True):
    key, entry = _set_entry(name, value, why, by)
    return _transact({key: entry}, allow_manual=True, lock_timeout=lock_timeout,
                     do_export=do_export, commit=commit)


# ------------------------------------------------------------------ CTO overlay / import
def checked_at(e):
    return _checked_at(e)


def apply_overlay(base, overlay):
    """CTO semantics: an overlay entry replaces a non-manual entry when its checked_at is at least the old
    one's; variants are a sorted union. A manual entry is never replaced."""
    out = {k: dict(v) for k, v in base.items()}
    for k, e in overlay.items():
        old = out.get(k)
        if old is not None and _basis_of(old) == "manual":
            continue
        if old is None or _checked_at(e) >= _checked_at(old):
            out[k] = dict(e, variants=sorted(set(_variants(old)) | set(_variants(e))))
    return out


def effective(cto_path, overlay_path=None):
    base = read_artists(cto_path)
    return apply_overlay(base, read_artists(overlay_path)) if overlay_path else base


def import_cto(cto_path, overlay_path=None, lock_timeout=30, commit=False):
    return _transact(effective(cto_path, overlay_path), import_manual=True,
                     lock_timeout=lock_timeout, do_export=True, commit=commit)


# ------------------------------------------------------------------ export
def _export_locked(out=None):
    """Write the read copy. Caller holds the master lock."""
    master = master_path()
    dest = Path(out).expanduser() if out else export_path()
    if os.path.realpath(dest) == os.path.realpath(master):
        raise DescentError(f"refusing to export to {dest}: it resolves to the master")
    data = load_master()
    payload = {
        "schema": SCHEMA,
        "updated_at": data.get("updated_at") or now(),
        "source": "pocketdj data/artist-descent.json",
        "artists": {k: _export_entry(e) for k, e in data["artists"].items()},
    }
    atomic_write_json(dest, payload)
    return str(dest)


def export(out=None, lock_timeout=30):
    with master_lock(lock_timeout):
        return _export_locked(out)


# ------------------------------------------------------------------ git / write / push
GIT_TIMEOUT = 20


def _git_env():
    env = dict(os.environ)
    env["GIT_TERMINAL_PROMPT"] = "0"
    env["GIT_SSH_COMMAND"] = "ssh -o BatchMode=yes -o ConnectTimeout=10"
    return env


def _git(args, cwd):
    """(returncode, stdout, stderr). A timeout is returned as 124, so it counts as a failure."""
    try:
        r = subprocess.run(["git", *args], cwd=str(cwd), capture_output=True, text=True,
                           timeout=GIT_TIMEOUT, env=_git_env())
        return r.returncode, r.stdout, r.stderr
    except subprocess.TimeoutExpired:
        return 124, "", f"git {args[0]} timed out after {GIT_TIMEOUT}s"
    except OSError as e:
        return 127, "", str(e)


def _in_repo(d):
    return _git(["rev-parse", "--is-inside-work-tree"], d)[0] == 0


def _write_master(data, arts, evicted):
    """Atomic master write (caller holds the lock). Evicted snapshots go to the append-only history file."""
    data["schema"] = SCHEMA
    data["updated_at"] = now()
    data["norm_source"] = norm_source()
    data["artists"] = arts
    if evicted:
        _append_jsonl(history_path(), evicted)
    atomic_write_json(master_path(), data)


def _commit_local(summary):
    """Stage and commit the master and history file, checking the staged diff itself. Caller holds the lock.
    Returns the short sha, or "nothing" / "skipped" (not a repo) / "failed"."""
    d = master_path().parent
    if not _in_repo(d):
        return "skipped"
    files = [n for n in (master_path().name, history_path().name) if (d / n).exists()]
    if not files:
        return "nothing"
    if _git(["add", "--", *files], d)[0] != 0:
        return "failed"
    if _git(["diff", "--cached", "--quiet", "--", *files], d)[0] == 0:
        return "nothing"
    args = ["commit", "-q", "-m", f"Artist descent: {summary}"]
    author = os.environ.get("ARTIST_DESCENT_COMMIT_AUTHOR")
    if author:
        args += ["--author", author]
    rc, _, err = _git([*args, "--", *files], d)
    if rc != 0:
        print(f"artist_descent: warning: commit failed: {err.strip()}", file=sys.stderr)
        return "failed"
    return _git(["rev-parse", "--short", "HEAD"], d)[1].strip()


def _try_export():
    """Export inside the lock; returns the error or None."""
    try:
        _export_locked()
        return None
    except (DescentError, OSError) as err:
        return err


def _export_into(result):
    err = _try_export()
    if err is None:
        result["export"] = str(export_path())
    else:
        result["export_error"] = str(err)
    return err


def _reconcile_locked():
    """Rebase/push failed. Caller holds the lock and has fetched. Take origin's master, re-apply our committed
    master over it with the normal merge rules (manual entries win, history kept), commit, export.
    Returns the export error or None."""
    d = master_path().parent
    name = master_path().name
    branch = _git(["rev-parse", "--abbrev-ref", "HEAD"], d)[1].strip()
    rc, remote_text, _ = _git(["show", f"origin/{branch}:./{name}"], d)
    remote = json.loads(remote_text) if rc == 0 and remote_text.strip() else {"artists": {}}
    rc, local_text, _ = _git(["show", f"HEAD:./{name}"], d)
    if rc != 0:
        raise DescentError("no committed local master to reconcile")
    local = json.loads(local_text)
    if _git(["reset", "--hard", f"origin/{branch}"], d)[0] != 0:
        raise DescentError(f"could not reset to origin/{branch}")
    if not isinstance(remote.get("artists"), dict):
        raise DescentError("remote master has no artists object")
    counts, changed, evicted = _merge(remote["artists"], local.get("artists") or {},
                                      by=None, allow_manual=False, import_manual=True)
    if changed:
        _write_master(remote, remote["artists"], evicted)
    _commit_local("reconcile with origin " + " ".join(f"{k}={v}" for k, v in counts.items() if v))
    return _try_export()


def _push_cycle(lock_timeout=30):
    """Outside the lock: pull --rebase --autostash, re-export if the pull changed the master, push. On a conflict
    or a refused push, one reconcile cycle (abort, fetch, re-apply under the lock, commit, push). Returns
    (push status, export error or None)."""
    d = master_path().parent
    name = master_path().name
    export_err = None
    head_before = _git(["rev-parse", "HEAD"], d)[1].strip()
    if _git(["pull", "--rebase", "--autostash", "-q"], d)[0] == 0:
        if _git(["diff", "--quiet", head_before, "HEAD", "--", name], d)[0] != 0:
            with master_lock(lock_timeout):
                export_err = _try_export()
        if _git(["push", "-q"], d)[0] == 0:
            return "ok", export_err
    _git(["rebase", "--abort"], d)
    if _git(["fetch", "-q"], d)[0] != 0:
        return "failed", export_err
    try:
        with master_lock(lock_timeout):
            reconcile_err = _reconcile_locked()
    except (DescentError, ValueError, OSError) as err:
        print(f"artist_descent: warning: reconcile failed: {err}", file=sys.stderr)
        return "failed", export_err
    export_err = export_err or reconcile_err
    if _git(["push", "-q"], d)[0] == 0:
        return "ok", export_err
    return "failed", export_err


def commit_cmd(lock_timeout=30):
    """Commit the master and history file, then pull and push."""
    with master_lock(lock_timeout):
        c = _commit_local("manual commit")
    if c in ("skipped", "failed"):
        return {"commit": c, "push": "skipped"}
    status, err = _push_cycle(lock_timeout)
    res = {"commit": c, "push": status}
    if err is not None:
        res["export_error"] = str(err)
    return res


# ------------------------------------------------------------------ diff
def _compare(eff, other):
    missing = [k for k in eff if k not in other]
    extra = [k for k in other if k not in eff]
    different = [k for k in eff if k in other and _canon_for_diff(eff[k]) != _canon_for_diff(other[k])]
    return {
        "missing": len(missing),
        "extra": len(extra),
        "different": len(different),
        "examples": {"missing": missing[:5], "extra": extra[:5], "different": different[:5]},
    }


def diff(cto_path, overlay_path=None, master=None, export_file=None):
    eff = effective(cto_path, overlay_path)
    if not eff:
        raise DescentError("CTO side has zero artists")
    m = read_artists(master or master_path())
    if not m:
        raise DescentError("master has zero artists")
    e = read_artists(export_file or export_path())
    if not e:
        raise DescentError("export has zero artists")
    return {"master": _compare(eff, m), "export": _compare(eff, e)}


# ------------------------------------------------------------------ resolve
def _decided_false_verified(e):
    return bool(e) and e.get("blackArtist") is False and (e.get("verified") is True or _basis_of(e) == "manual")


def _eligible_black(e):
    return bool(e) and e.get("blackArtist") is True and (e.get("verified") is True or _basis_of(e) == "manual")


def resolve(credit, artists=None):
    """'black' | 'not_black' | 'unknown'. Any eligible-black lead makes a credit black. not_black needs every
    part decided false and verified (or manual) and no unmatched fragment. Never offers an exclude filter."""
    if artists is None:
        artists = load_master()["artists"]
    lead = primary(credit)
    if not lead:
        return "unknown"
    segs = _segments(lead)

    def look(a, b):
        return artists.get(norm(lead[a:b]))

    nodes = []
    covered = [False] * len(segs)
    for k, (a, b) in enumerate(segs):
        e = look(a, b)
        if e is not None:
            nodes.append(e)
            covered[k] = True
    i = 0
    while i < len(segs):
        found = None
        for j in range(len(segs) - 1, i, -1):  # contiguous multi-part spans, longest first
            e = look(segs[i][0], segs[j][1])
            if e is not None:
                found = (j, e)
                break
        if found:
            j, e = found
            nodes.append(e)
            for k in range(i, j + 1):
                covered[k] = True
            i = j + 1
        else:
            i += 1
    whole = artists.get(norm(lead))
    if whole is not None:
        nodes.append(whole)
        covered = [True] * len(segs)
    if any(_eligible_black(e) for e in nodes):
        return "black"
    if nodes and all(covered) and all(_decided_false_verified(e) for e in nodes):
        if whole is None and "," in credit:
            return "unknown"  # a comma list judged only by its parts is never not_black
        return "not_black"
    return "unknown"


# ------------------------------------------------------------------ norm guard
def require_cto_norm(master_data):
    """Refuse to answer from the fallback normalizer. The CTO norm is the one every key in the master was
    made with; a fallback key can silently miss (or collide with) an entry. The override is
    ARTIST_DESCENT_ALLOW_FALLBACK_NORM=1 (tests). The master's stored norm_source must match the norm in use."""
    src = norm_source()
    allow = _fallback_allowed()
    if src != "cto" and not allow:
        raise DescentError("CTO norm unavailable (fallback normalizer in use); refusing "
                           "(set ARTIST_DESCENT_ALLOW_FALLBACK_NORM=1 to override)")
    stored = master_data.get("norm_source")
    if stored and stored != src and not allow:
        raise DescentError(f"master norm_source {stored!r} does not match the norm in use ({src!r}); refusing")


# ------------------------------------------------------------------ keys (app research requests)
def keys_for(names, artists=None):
    """[{name, key, status, decided, prior_decision}] for raw artist names. status is resolve()'s
    black | not_black | unknown. decided is true when the master entry for the key is manual or verified."""
    if artists is None:
        artists = load_master()["artists"]
    out = []
    for n in names:
        key = norm(n)
        e = artists.get(key) if key else None
        out.append({
            "name": n,
            "key": key,
            "status": resolve(n, artists),
            "decided": bool(e) and (e.get("verified") is True or _basis_of(e) == "manual"),
            "prior_decision": e.get("blackArtist") if e else None,
        })
    return out


def _read_names_stdin():
    try:
        raw = json.load(sys.stdin)
    except ValueError as e:
        raise DescentError(f"keys expects a JSON array of names on stdin: {e}")
    if not isinstance(raw, list) or not all(isinstance(x, str) for x in raw):
        raise DescentError("keys expects a JSON array of strings on stdin")
    return raw


# ------------------------------------------------------------------ task texts (CTO research prompt)
def task_texts():
    """The CTO's TASK_INSTRUCTIONS (artist_research.py) and the NATIONALITY_RULE / WIKI_HINT strings
    (descent_backfill.py), read by AST so no module side effects run. Paths: DESCENT_CTO_MUSIC_DIR,
    DESCENT_BACKFILL_PY."""
    music = Path(os.environ.get("DESCENT_CTO_MUSIC_DIR") or CTO_MUSIC_DIR).expanduser()
    gen = Path(os.environ.get("DESCENT_BACKFILL_PY") or BACKFILL_PY).expanduser()

    def const(path, name):
        try:
            tree = ast.parse(path.read_text(encoding="utf-8"), filename=str(path))
        except (OSError, SyntaxError) as e:
            raise DescentError(f"cannot read {path}: {e}")
        assigns = {}
        for node in tree.body:
            if isinstance(node, ast.Assign) and len(node.targets) == 1 and isinstance(node.targets[0], ast.Name):
                assigns[node.targets[0].id] = node.value

        def ev(node, depth=0):
            # Plain strings, "a" + "b" concatenation, and references to other module-level string constants.
            if depth > 20:
                raise DescentError(f"{path}: constant nesting too deep")
            if isinstance(node, ast.Constant) and isinstance(node.value, str):
                return node.value
            if isinstance(node, ast.BinOp) and isinstance(node.op, ast.Add):
                return ev(node.left, depth + 1) + ev(node.right, depth + 1)
            if isinstance(node, ast.Name) and node.id in assigns:
                return ev(assigns[node.id], depth + 1)
            raise DescentError(f"{name} in {path} is not a string built from literals and constants")

        if name not in assigns:
            raise DescentError(f"{name} not found in {path}")
        return ev(assigns[name])

    return {
        "instructions": const(music / "artist_research.py", "TASK_INSTRUCTIONS"),
        "nationality_rule": const(gen, "NATIONALITY_RULE"),
        "wiki_hint": const(gen, "WIKI_HINT"),
    }


# ------------------------------------------------------------------ CLI
def _load_results(path):
    p = Path(path).expanduser()
    try:
        raw = json.loads(p.read_text(encoding="utf-8"))
    except (OSError, ValueError) as e:
        raise DescentError(f"cannot read results {p}: {e}")
    if isinstance(raw, dict) and isinstance(raw.get("artists"), dict):
        return raw["artists"]
    if isinstance(raw, dict):
        return raw
    raise DescentError("results must be an object")


def _emit(obj):
    print(json.dumps(obj, ensure_ascii=False))


def main(argv=None):
    ap = argparse.ArgumentParser(prog="artist_descent.py")
    sub = ap.add_subparsers(dest="cmd", required=True)

    p = sub.add_parser("upsert", help="merge a results file into the master, then export")
    p.add_argument("results")
    p.add_argument("--by")
    p.add_argument("--lock-timeout", type=float, default=30)
    p.add_argument("--commit", action="store_true")

    p = sub.add_parser("set", help="a manual decision")
    p.add_argument("name")
    p.add_argument("value", choices=["true", "false", "unknown"])
    p.add_argument("why")
    p.add_argument("--by", default="levi")
    p.add_argument("--lock-timeout", type=float, default=30)
    p.add_argument("--commit", action="store_true")

    p = sub.add_parser("import", help="one-time migration from the CTO file (+ overlay); exports at the end")
    p.add_argument("cto_file")
    p.add_argument("--overlay")
    p.add_argument("--lock-timeout", type=float, default=30)
    p.add_argument("--commit", action="store_true")

    p = sub.add_parser("export", help="write the read copy (no history)")
    p.add_argument("--out")
    p.add_argument("--lock-timeout", type=float, default=30)

    p = sub.add_parser("diff", help="compare effective CTO data with the master and the export")
    p.add_argument("cto_file")
    p.add_argument("--overlay")

    p = sub.add_parser("resolve", help="black / not_black / unknown for a track credit")
    p.add_argument("artist_credit")

    sub.add_parser("keys", help="JSON names on stdin -> [{name, key, status, decided, prior_decision}]")
    sub.add_parser("task-texts", help="the CTO research instructions and backfill rules as JSON")

    pc = sub.add_parser("commit", help="commit and push the master and history file")
    pc.add_argument("--lock-timeout", type=float, default=30)

    a = ap.parse_args(argv)
    try:
        if a.cmd == "upsert":
            return _finish(_transact(_load_results(a.results), by=a.by,
                                     lock_timeout=a.lock_timeout, commit=a.commit), publish=a.commit)
        if a.cmd == "set":
            return _finish(set_decision(a.name, a.value, a.why, by=a.by,
                                        lock_timeout=a.lock_timeout, commit=a.commit), publish=a.commit)
        if a.cmd == "import":
            return _finish(import_cto(a.cto_file, a.overlay, lock_timeout=a.lock_timeout, commit=a.commit),
                           publish=a.commit)
        if a.cmd == "export":
            _emit({"export": export(a.out, lock_timeout=a.lock_timeout)})
            return EXIT_OK
        if a.cmd == "diff":
            res = diff(a.cto_file, a.overlay)
            _emit(res)
            zero = all(res[side][k] == 0 for side in ("master", "export")
                       for k in ("missing", "extra", "different"))
            return EXIT_OK if zero else EXIT_DIFF
        if a.cmd == "resolve":
            print(resolve(a.artist_credit))
            return EXIT_OK
        if a.cmd == "keys":
            names = _read_names_stdin()
            data = load_master()
            require_cto_norm(data)
            _emit(keys_for(names, data["artists"]))
            return EXIT_OK
        if a.cmd == "task-texts":
            _emit(task_texts())
            return EXIT_OK
        if a.cmd == "commit":
            return _finish(commit_cmd(a.lock_timeout), publish=True)
    except ExportFailed as f:
        _emit(f.result)
        # The master was written, committed and (maybe) pushed; only the read copy failed. A pushed commit still
        # changes the black-credits list, so it must publish exactly as a clean run would.
        if a.cmd in ("upsert", "set", "import"):
            _publish_black_credits_detached(f.result)
        print(f"artist_descent: export failed after the master write: {f}", file=sys.stderr)
        return EXIT_PUSH if f.result.get("push") == "failed" else EXIT_EXPORT
    except DescentError as e:
        if a.cmd == "export":
            print(f"artist_descent: export failed: {e}", file=sys.stderr)
            return EXIT_EXPORT
        print(f"artist_descent: {e}", file=sys.stderr)
        return EXIT_BAD
    except OSError as e:
        if a.cmd == "export":
            print(f"artist_descent: export failed: {e}", file=sys.stderr)
            return EXIT_EXPORT
        print(f"artist_descent: {e}", file=sys.stderr)
        return EXIT_BAD
    except LockBusy as e:
        print(f"artist_descent: master lock busy, nothing written ({e})", file=sys.stderr)
        return EXIT_LOCK
    return EXIT_OK


def _finish(res, publish=False):
    _emit(res)
    if publish:
        _publish_black_credits_detached(res)
    if res.get("push") == "failed":
        print("artist_descent: push failed after the reconcile cycle; the commit is local", file=sys.stderr)
        return EXIT_PUSH
    return EXIT_OK


BLACK_CREDITS_PUBLISH = Path(__file__).resolve().parent / "publish_black_artist_credits.sh"


def _publish_black_credits_detached(res):
    """After a SUCCESSFUL commit + push of the master, start the black-credits publish in the background.
    Soft-fail by design: any problem here is swallowed, the writer's output and exit code never change, and
    the publish script logs to ~/.pocketdj/black-credits-publish.log itself. Opt out with ARTIST_DESCENT_NO_PUBLISH=1 (tests do).
    Only a real new commit that was pushed triggers it: "nothing", "skipped", "failed" or a refused push do not."""
    try:
        if os.environ.get("ARTIST_DESCENT_NO_PUBLISH") == "1":
            return
        if res.get("push") != "ok" or res.get("commit") in (None, "nothing", "skipped", "failed"):
            return
        if not BLACK_CREDITS_PUBLISH.is_file():
            return
        subprocess.Popen(
            ["/bin/bash", str(BLACK_CREDITS_PUBLISH), "--master", str(master_path())],
            stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
            start_new_session=True, close_fds=True,
        )
    except Exception:  # noqa: BLE001 - a publish problem must never fail the writer
        pass


if __name__ == "__main__":
    sys.exit(main())
