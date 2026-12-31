#!/usr/bin/env python3
"""Release notes for the PocketDJ apps (iOS, macOS, tvOS, visionOS, Android).

Five steps; only WRITE uses a model (Claude Haiku):
  1. GATHER  (git only)                  -> digest.json   (first-parent commits, merges expanded to their brought-in commits)
  2. WRITE   (Haiku agent file, Haiku via the SDK when a key exists, or a plain template) -> notes.json
  3. APPLY   (validate, lint, re-ask or trim, set TestFlight What to Test, queue a pending ship record)
  4. FLUSH   (once per release: pending records -> docs/release-state.json + docs/CHANGELOG.md on a new local branch;
              never pushes, never merges)
  5. `ship` always exits 0. A notes failure is logged and never fails or delays an upload.

Stdlib only; `anthropic` is imported lazily and its absence is normal (the template writer is used).
Prompt: scripts/release_notes_prompt.md. Areas: scripts/release_areas.json. Docs: docs/RELEASE-NOTES.md.
"""
from __future__ import annotations

import argparse
import datetime as dt
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time
import unicodedata
import urllib.parse
import uuid
from pathlib import Path

SCRIPT_DIR = Path(__file__).resolve().parent
REPO_DEFAULT = SCRIPT_DIR.parent
AREAS_FILE = SCRIPT_DIR / "release_areas.json"
PROMPT_FILE = SCRIPT_DIR / "release_notes_prompt.md"
BUNDLE_ID = "com.levi.pocketdj"
MODEL = "claude-haiku-5-5"
ASC_CONFIG = Path.home() / ".config" / "pocketdj" / "asc.env"

LABEL = {"ios": "iOS", "macos": "macOS", "tvos": "tvOS", "visionos": "visionOS", "android": "Android"}
ASC_PLATFORM = {"ios": "IOS", "macos": "MAC_OS", "tvos": "TV_OS", "visionos": "VISION_OS"}
APPLE = ["ios", "macos", "tvos", "visionos"]
PUBLIC_CHANNELS = {"appstore", "play-production"}
APPLE_CHANNELS = ["testflight", "appstore"]
ANDROID_CHANNELS = ["play-internal", "play-production"]
LIMITS = {"testflight": 4000, "play": 500, "appstore": 4000}
# Public text (App Store, Play production) must not name internal tooling, testers, machines or people, or carry commit ids.
LINT_RE = re.compile(
    r"\b(testflight|tester|testers|fixture|internal|rip[- ]server|s3|tailscale|imac|macbook|mac mini|mac studio|voyager|levi"
    r"|debug|dump|dumps|tokens?|credsync|aws|coordinators?|hosts?|presign\w*|bearer|stall|api key|launch defaults)\b"
    r"|\bmust-\d|#\d+"
    r"|\b(?=[0-9a-f]*\d)(?=[0-9a-f]*[a-f])[0-9a-f]{7,40}\b"
    r"|\b40[13]\b"
    r"|@[A-Za-z_]\w*"
    r"|https?://|\bwww\.|\b[\w-]+\.(?:com|net|org|io|dev)\b"
    r"|\b[\w.-]+\.(?:swift|kt|kts|py|sh|json|ts|js|plist|ya?ml|xcconfig|pbxproj|entitlements|md)\b"
    r"|[\U0001F000-\U0001FAFF\u2600-\u27BF\u2B00-\u2BFF\uFE0F\u200D]",
    re.I)
MORE_FMT = "…and {n} more changes (full list in CHANGELOG)"
STORE_LINE = "Store build"
CHANGELOG_PRE = ("# Changelog\n\nWhat changed in each PocketDJ build we ship, newest first. Entries are written by "
                 "`scripts/release_notes.py` (see `docs/RELEASE-NOTES.md`). Day sections list the changes gathered from git.\n\n")

NOTES_SCHEMA = {
    "type": "object",
    "properties": {
        "headline": {"type": "array", "items": {"type": "string"}},
        "testflight": {"type": "string"},
        "play": {"type": "string"},
        "appstore": {"type": "string"},
        "changelog_md": {"type": "string"},
    },
    "required": ["headline", "testflight", "play", "appstore", "changelog_md"],
    "additionalProperties": False,
}


def log(*a):
    print(*a, file=sys.stderr)


class NotesError(Exception):
    pass


class StateError(NotesError):
    pass


# --------------------------------------------------------------------------- seams (tests replace these)

def run(cmd, cwd=None, input=None, check=True, env=None):
    """Run a subprocess and return stdout. Tests monkeypatch this (and `asc`) so nothing touches the network."""
    p = subprocess.run(cmd, cwd=str(cwd) if cwd else None, input=input, capture_output=True, text=True, env=env)
    if check and p.returncode != 0:
        raise NotesError(f"{' '.join(map(str, cmd[:3]))} failed ({p.returncode}): {p.stderr.strip()[:300]}")
    return p.stdout


def asc_env() -> dict:
    """The App Store Connect key settings from ~/.config/pocketdj/asc.env (the same file testflight.sh loads).
    Only ASC_* variables are read, and their values are never printed."""
    env = dict(os.environ)
    if env.get("ASC_KEY_ID") or not ASC_CONFIG.exists():
        return env
    for line in ASC_CONFIG.read_text().splitlines():
        m = re.match(r"^\s*(?:export\s+)?(ASC_[A-Z_]+)=(.*)$", line)
        if m:
            env[m.group(1)] = m.group(2).strip().strip('"').strip("'")
    return env


def asc(method, path, body=None):
    """App Store Connect API through the repo's asc-api.mjs helper. Returns parsed JSON. Never echoes the environment."""
    api = REPO_DEFAULT / "apple" / "scripts" / "asc-api.mjs"
    cmd = ["node", str(api), method, path]
    if body is not None:
        cmd.append(json.dumps(body))
    out = run(cmd, env=asc_env())
    return json.loads(out) if out.strip() else {}


def sleep(sec):
    time.sleep(sec)


def home() -> Path:
    """Where state, output and pending records live (not in the repo)."""
    return Path(os.environ.get("POCKETDJ_RELEASE_NOTES_HOME") or (Path.home() / ".pocketdj" / "release-notes"))


# --------------------------------------------------------------------------- time helpers

def pt_tz():
    try:
        from zoneinfo import ZoneInfo
        return ZoneInfo("America/Los_Angeles")
    except Exception:
        return dt.timezone(dt.timedelta(hours=-8))


def parse_iso(s: str) -> dt.datetime:
    d = dt.datetime.fromisoformat(s.replace("Z", "+00:00"))
    if d.tzinfo is None:
        d = d.replace(tzinfo=dt.timezone.utc)
    return d


def pt_iso_from_epoch(ts: int) -> str:
    return dt.datetime.fromtimestamp(ts, pt_tz()).isoformat(timespec="minutes")


def nfc_len(s: str) -> int:
    return len(unicodedata.normalize("NFC", s))


# --------------------------------------------------------------------------- text helpers

def split_sentences(text: str) -> list[str]:
    text = re.sub(r"\s+", " ", text.strip())
    if not text:
        return []
    return [s.strip() for s in re.split(r"(?<=[.!?])\s+(?=[A-Z0-9\"'(]|iOS|iPad|iPhone|macOS|tvOS|visionOS)", text) if s.strip()]


def clean_body(body: str) -> str:
    out = []
    for line in (body or "").splitlines():
        s = line.strip()
        if not s or s.startswith("🤖") or re.match(r"^https?://\S+$", s) or s.startswith("Co-Authored") or s.startswith("Claude-Session"):
            continue
        s = re.sub(r"^#+\s*", "", s)
        s = re.sub(r"^[-*]\s+", "", s)
        out.append(s)
    return " ".join(out)


RESULT_RE = re.compile(r"\b\d+\s*(?:x\d+|/\s*\d+|pass\w*|tests?|failures?|skipped|errors?)\b|\bx\d\b|\ball green\b|\b(?:tests?|builds?) (?:pass|passed|green)\b", re.I)


def body_lead(body: str, n=8, cap=1000) -> str:
    """Description sentences of a commit body; sentences that are only test-result evidence are left to `tested`."""
    sents = [x for x in split_sentences(clean_body(body)) if not RESULT_RE.search(x)][:n]
    lead = " ".join(sents)
    if len(lead) > cap:
        keep = []
        for s in sents:
            if len(" ".join(keep + [s])) > cap:
                break
            keep.append(s)
        lead = " ".join(keep) if keep else lead[:cap].rsplit(" ", 1)[0]
    return lead


TESTED_RE = re.compile(r"\b((?:[A-Za-z][\w+/]* ){1,3})(\d+)(/0\b| pass\b)")
COMPILE_RE = re.compile(r"((?:macOS|visionOS|tvOS)(?:\s*[+/,]\s*(?:macOS|visionOS|tvOS))*)[^.;]*?\b(?:compile|builds? pass)", re.I)


def parse_tested(body: str) -> list[str]:
    out = []
    for m in TESTED_RE.finditer(clean_body(body)):
        label = m.group(1).strip()
        suffix = m.group(3).strip()
        item = f"{label} {m.group(2)}/0" if suffix == "/0" else f"{label} {m.group(2)} pass"
        if item not in out:
            out.append(item)
    return out


def parse_compile_only(body: str) -> list[str]:
    seen = []
    for m in COMPILE_RE.finditer(clean_body(body)):
        for p in re.findall(r"macOS|visionOS|tvOS", m.group(1), re.I):
            canon = {"macos": "macOS", "visionos": "visionOS", "tvos": "tvOS"}[p.lower()]
            if canon not in seen:
                seen.append(canon)
    return seen


_APPLE_WORDS = re.compile(r"\b(?:ios|iphone|ipad|macos|tvos|visionos|apple|carplay)\b", re.I)
_ANDROID_WORDS = re.compile(r"\bandroid\b", re.I)


def gap_phrase_re(areas: dict):
    return re.compile(r"(?<![\w-])(?:" + "|".join(re.escape(p) for p in areas["gap_phrases"]) + r")(?![\w-])", re.I)


def other_platform_only(sentence: str, platform: str | None) -> bool:
    if not platform:
        return False
    if platform == "android":
        return bool(_APPLE_WORDS.search(sentence)) and not _ANDROID_WORDS.search(sentence)
    return bool(_ANDROID_WORDS.search(sentence)) and not _APPLE_WORDS.search(sentence)


def parse_gaps(title: str, body: str, areas: dict, platform: str | None = None) -> list[str]:
    gaps = []
    if re.search(areas["gap_title_regex"], title, re.I):
        gaps.append(title.strip())
    rx = gap_phrase_re(areas)
    for s in split_sentences(clean_body(body)):
        if rx.search(s) and not RESULT_RE.search(s) and not other_platform_only(s, platform) and s not in gaps:
            gaps.append(s)
    return gaps


# --------------------------------------------------------------------------- areas + classification

def load_areas() -> dict:
    return json.loads(AREAS_FILE.read_text())


PROJECT_FILE_RE = re.compile(r"(project\.yml|\.pbxproj|\.xcconfig|Info\.plist|\.entitlements)$")


def file_kind(f: str) -> str:
    """apple_app / android_app: shipped code. apple_infra / android_infra: tests, build and signing. server: a server the app uses.
    tooling: this release-notes tool. nonapp: web (PWA), docs, data indexes and anything else."""
    if f.startswith("apple/"):
        if f.startswith(("apple/PocketDJ/", "apple/Shared/", "apple/PocketDJCLI/", "apple/PocketDJWidgets/")) and not PROJECT_FILE_RE.search(f):
            return "apple_app"
        if PROJECT_FILE_RE.search(f):
            return "apple_project"
        return "apple_infra"
    if f.startswith("android/"):
        return "android_app" if f.startswith("android/app/src/main/") else "android_infra"
    if f.startswith(("scripts/release_notes", "scripts/release_areas", "scripts/tests/")):
        return "tooling"
    if f.startswith(("scripts/", "lambda/", "infra/")):
        return "server"
    return "nonapp"


def match_area(title: str, files: list[str], areas: dict, allow_fix: bool = True) -> str | None:
    t = title.lower()
    if allow_fix and re.search(areas["fix_title_regex"], t):
        return "Fixes"
    for r in areas["areas"]:
        if any(re.search(r"\b" + re.escape(k.lower()), t) for k in r["titles"]):
            return r["area"]
    for r in areas["areas"]:
        if any(p in f for p in r["paths"] for f in files):
            return r["area"]
    return None


def is_tv_file(f: str) -> bool:
    name = Path(f).name
    return name.startswith("TV") or "-tvOS." in name or "/TV/" in f or "testflight-tvos" in f or "tvos" in name.lower()


def narrow_apple(title: str, files: list[str], tags: list[str]) -> list[str]:
    """Which Apple platforms a change reaches. Shared code (apple/PocketDJ, Shared, Widgets) reaches all four unless its
    files are clearly one platform's: CarPlay (iOS), TV files (tvOS), -macOS files or the CLI (macOS). Platform #if fences
    inside shared files are not read."""
    tl = title.lower()
    for p in APPLE:
        if re.match(rf"^{p}\b", tl) or (p == "tvos" and re.match(r"^apple tv\b", tl)):
            return [p]
    if not files:
        return list(APPLE)
    if all("/CarPlay/" in f for f in files):
        return ["ios"]
    if all(is_tv_file(f) for f in files):
        tags.append("Apple TV")
        return ["tvos"]
    if all("-macOS." in Path(f).name or f.startswith("apple/PocketDJCLI/") for f in files):
        return ["macos"]
    if any(is_tv_file(f) for f in files):
        tags.append("Apple TV")
    return list(APPLE)


def classify(entry: dict, areas: dict | None = None) -> dict:
    """entry: {title, files}. Returns kind (app|server|tests|nonapp), area, platforms, tags."""
    areas = areas or load_areas()
    title, files = entry.get("title", ""), entry.get("files", [])
    kinds: dict[str, list[str]] = {}
    for f in files:
        kinds.setdefault(file_kind(f), []).append(f)
    apple_app = kinds.get("apple_app", [])
    android = kinds.get("android_app", [])
    project = kinds.get("apple_project", [])
    tags: list[str] = []
    fix = bool(re.search(areas["fix_title_regex"], title.lower()))
    if apple_app or android:
        kind = "app"
    elif project and fix:
        kind = "app"     # a fix that only changes the project file (e.g. a CarPlay scene manifest) still changes the shipped app
    elif kinds.get("apple_infra") or project or kinds.get("android_infra"):
        kind = "tests"
    elif kinds.get("server"):
        kind = "server"
    else:
        kind = "nonapp"
    out = {"kind": kind, "tags": tags, "platforms": [], "area": None}
    if kind == "nonapp":
        return out
    if kind == "tests":
        out["area"] = "Tests/infra"
        return out
    if kind == "server":
        out["area"] = match_area(title, kinds["server"], areas) or ("Fixes" if fix else "Server-only")
        return out
    app_files = apple_app + project + android
    a = match_area(title, [f for f in app_files + kinds.get("server", [])], areas)
    if a is None:
        a = "Fixes" if re.search(areas["fix_loose_regex"], title.lower()) else "Other"
    out["area"] = a
    platforms: list[str] = []
    if re.match(r"^android\b", title.strip(), re.I) and android:
        platforms = ["android"]        # "Android: ..." is an Android change even when it also touched shared files
    else:
        if apple_app or project:
            platforms += narrow_apple(title, apple_app or project, tags)
        if android:
            platforms.append("android")
    out["platforms"] = platforms
    out["tags"] = tags
    return out


# --------------------------------------------------------------------------- git collection

def git(repo, *args, check=True) -> str:
    return run(["git", *args], cwd=repo, check=check)


def rev(repo, ref) -> str:
    return git(repo, "rev-parse", "--verify", f"{ref}^{{commit}}").strip()


def is_ancestor(repo, a, b) -> bool:
    try:
        run(["git", "merge-base", "--is-ancestor", a, b], cwd=repo)
        return True
    except NotesError:
        return False


SYNC_RE = re.compile(r"^merge (remote-tracking branch )?'?(origin/)?(main|master)\b", re.I)


def is_sync_merge(subject: str) -> bool:
    """A merge that only brings the main branch into a release or feature branch. Its own subject says nothing new, so it is
    expanded into the commits it brings in."""
    return bool(SYNC_RE.match(subject.strip()))


def merge_title(subject: str, brought: list[str]) -> str:
    """`Merge fix/x: summary` -> `summary`; `Merge x into main (#59: summary)` -> `summary`; `Merge branch 'x'` -> the first
    brought-in subject; else the subject."""
    s = subject.strip()
    m = re.search(r"\(#\d+:\s*(.+?)\)\s*$", s)
    if m:
        return m.group(1).strip()
    m = re.match(r"^Merge (?:branch |pull request |remote-tracking branch )?'?[^:]+?'?:\s*(.+)$", s)
    if m:
        return m.group(1).strip()
    if brought:
        return brought[0]
    return s


def _direct_entry(repo, sha: str) -> dict:
    subj, body = (git(repo, "show", "-s", "--format=%s%x1f%b", sha).split("\x1f") + [""])[:2]
    files = [f for f in git(repo, "show", "--name-only", "--format=", sha).splitlines() if f]
    return {"ref": sha[:8], "sha": sha, "title": subj.strip(), "body": body, "files": files, "commits": [], "kind": "commit"}


def collect_entries(repo, base: str | None, target: str) -> list[dict]:
    """Changes in base..target, oldest first, first-parent only.
    - A merge commit is one change: its subject and body, the files it brings in (diff against its first parent), and the
      commit subjects it brings in. Its id is the merge's short sha.
    - A sync merge (main brought into a branch) is expanded: each non-merge commit it brings in is its own change.
    - A direct (non-merge) first-parent commit is its own change.
    Commits already counted are skipped."""
    rng = f"{base}..{target}" if base else target
    out = git(repo, "log", "--first-parent", "--reverse", "--format=%H%x1f%P%x1f%s%x1f%b%x1e", rng)
    seen: set[str] = set()
    entries: list[dict] = []
    for rec in out.split("\x1e"):
        rec = rec.strip("\n")
        if not rec.strip():
            continue
        parts = (rec.split("\x1f") + ["", "", "", ""])[:4]
        sha, parents, subj, body = parts[0], parts[1].split(), parts[2], parts[3]
        if sha in seen:
            continue
        if len(parents) < 2:
            seen.add(sha)
            entries.append(_direct_entry(repo, sha))
            continue
        p1, p2 = parents[0], parents[1]
        brought_lines = [l for l in git(repo, "log", "--no-merges", "--reverse", "--format=%H%x1f%s", f"{p1}..{p2}").splitlines() if l]
        brought = [(l.split("\x1f") + [""])[:2] for l in brought_lines]
        if is_sync_merge(subj):
            for full, bsubj in brought:
                if full not in seen:
                    seen.add(full)
                    entries.append(_direct_entry(repo, full))
            seen.add(sha)
            continue
        for full, _ in brought:
            seen.add(full)
        seen.add(sha)
        files = [f for f in git(repo, "diff", "--name-only", p1, sha).splitlines() if f]
        entries.append({"ref": sha[:8], "sha": sha, "title": merge_title(subj, [b[1] for b in brought]), "body": body,
                        "files": files, "commits": [b[1] for b in brought][:12], "kind": "merge"})
    return entries


# --------------------------------------------------------------------------- state

def state_path(repo) -> Path:
    return Path(repo) / "docs" / "release-state.json"


def load_state(repo) -> dict:
    p = state_path(repo)
    if p.exists():
        return json.loads(p.read_text())
    return {"schema": 1, "platforms": {}}


def save_state(repo, st: dict):
    state_path(repo).parent.mkdir(parents=True, exist_ok=True)
    state_path(repo).write_text(json.dumps(st, indent=1, ensure_ascii=False) + "\n")


def channels_for(platform: str) -> list[str]:
    return ANDROID_CHANNELS if platform == "android" else APPLE_CHANNELS


def _same_track(recorded: str, channel: str) -> bool:
    """App Store (public) channels are their own track; every TestFlight-style channel shares one."""
    if channel in PUBLIC_CHANNELS:
        return recorded == channel
    return recorded not in PUBLIC_CHANNELS


def pick_base(state: dict, platform: str, channel: str, extra=(), repo=None, target=None) -> dict | None:
    """The newest base for a platform and channel. Candidates: the recorded state, plus `extra` records (pending or done,
    already shipped but not yet in state) whose commit is an ancestor of `target`. TestFlight builds diff from the newest
    TestFlight ship; App Store builds diff from the last App Store ship only; Android uses the Play channels."""
    pool = []
    for c, v in (state.get("platforms", {}).get(platform) or {}).items():
        if v and v.get("last_commit") and _same_track(c, channel):
            pool.append(v)
    for r in extra:
        if r.get("last_commit") and _same_track(r.get("channel", channel), channel):
            if repo is None or is_ancestor(repo, r["last_commit"], target):
                pool.append(r)
    if not pool:
        return None
    return max(pool, key=lambda v: parse_iso(v["date"]).timestamp() if v.get("date") else 0)


def pending_records() -> list[dict]:
    """Records waiting for flush (pending/) and already flushed to a branch (pending/done/)."""
    d = pending_dir()
    if not d.exists():
        return []
    paths = sorted(d.glob("*.json")) + (sorted((d / "done").glob("*.json")) if (d / "done").exists() else [])
    return [json.loads(p.read_text()) for p in paths]


def find_base(repo, platform: str, channel: str, target: str, build: str | None = None) -> dict | None:
    """The base for the next notes. Records of the SAME build are ignored, so re-running notes for a shipped build
    still diffs from the build before it (not from itself, which would report no changes)."""
    st = load_state(repo)
    if build:
        chans = (st.get("platforms", {}).get(platform) or {})
        for c in [c for c, v in chans.items() if v and str(v.get("build")) == str(build)]:
            del chans[c]
    extra = [{"last_commit": r["commit"], "build": r.get("build"), "date": r.get("date"), "channel": r.get("channel")}
             for r in pending_records()
             if r.get("platform") == platform and r.get("commit") and str(r.get("build")) != str(build)]
    return pick_base(st, platform, channel, extra, repo, target)


def record_ship(repo, state: dict, platform: str, channel: str, rec: dict):
    """Update state in memory. Refuses to move a base backwards (the new commit must descend from the recorded one)."""
    cur = (state.setdefault("platforms", {}).setdefault(platform, {})).get(channel)
    if cur and cur.get("last_commit") and cur["last_commit"] != rec["last_commit"]:
        if not is_ancestor(repo, cur["last_commit"], rec["last_commit"]):
            raise StateError(f"{platform}/{channel}: {rec['last_commit'][:8]} is not a descendant of recorded {cur['last_commit'][:8]}")
    state["platforms"][platform][channel] = rec


# --------------------------------------------------------------------------- app id (read-only lookup)

def app_id() -> str:
    """PocketDJ's App Store Connect app id, looked up by bundle id and cached in the home directory. An override:
    POCKETDJ_ASC_APP_ID."""
    if os.environ.get("POCKETDJ_ASC_APP_ID"):
        return os.environ["POCKETDJ_ASC_APP_ID"]
    cache = home() / "app-id.json"
    if cache.exists():
        try:
            c = json.loads(cache.read_text())
            if c.get("bundle_id") == BUNDLE_ID and c.get("app_id"):
                return c["app_id"]
        except (OSError, ValueError):
            pass
    r = asc("GET", "/v1/apps?filter%5BbundleId%5D=" + urllib.parse.quote(BUNDLE_ID))
    data = r.get("data") or []
    if not data:
        raise NotesError(f"no App Store Connect app with bundle id {BUNDLE_ID}")
    aid = data[0]["id"]
    cache.parent.mkdir(parents=True, exist_ok=True)
    cache.write_text(json.dumps({"bundle_id": BUNDLE_ID, "app_id": aid}, indent=1) + "\n")
    return aid


# --------------------------------------------------------------------------- GATHER

def read_version(repo, platform: str) -> str:
    try:
        if platform == "android":
            text = (Path(repo) / "android/app/build.gradle.kts").read_text()
            m = re.search(r'versionName\b[^\n]*?\?:\s*"([^"]+)"', text) or re.search(r'versionName\s*=\s*"([^"]+)"', text)
        else:
            m = re.search(r"MARKETING_VERSION:\s*\"?([\d.]+)", (Path(repo) / "apple/project.yml").read_text())
        return m.group(1) if m else ""
    except OSError:
        return ""


def platform_files(files: list[str], platform: str) -> list[str]:
    kinds = ("android_app",) if platform == "android" else ("apple_app", "apple_project")
    return [f for f in files if file_kind(f) in kinds]


def where_summary(files: list[str], k=4) -> list[str]:
    """Top directories touched, e.g. 'Playback/ (12 files)'."""
    cnt: dict[str, int] = {}
    for f in files:
        rest = re.sub(r"^(apple/PocketDJ/|apple/|android/app/src/main/java/com/levi/pocketdj/|android/app/src/main/)", "", f)
        d = "/".join(rest.split("/")[:-1][:2])
        d = (d + "/") if d else Path(f).name
        cnt[d] = cnt.get(d, 0) + 1
    top = sorted(cnt.items(), key=lambda kv: -kv[1])[:k]
    return [f"{d} ({n} file{'s' if n != 1 else ''})" for d, n in top]


def change_entry(e: dict, cl: dict, areas: dict, platform: str | None) -> dict:
    files = e.get("files", [])
    pf = platform_files(files, platform) if platform else []
    scope = pf or [f for f in files if file_kind(f) == "server"] or files
    compile_only = parse_compile_only(e.get("body", ""))
    if platform:
        compile_only = [LABEL[platform]] if LABEL[platform] in compile_only else []
    return {"ref": e["ref"], "title": e["title"], "area": cl["area"], "platforms": cl["platforms"], "tags": cl["tags"],
            "server": cl["kind"] == "server", "body_lead": body_lead(e.get("body", "")), "tested": parse_tested(e.get("body", "")),
            "compile_only": compile_only, "gaps": parse_gaps(e["title"], e.get("body", ""), areas, platform),
            "commits": e.get("commits", []), "where": where_summary(scope), "files_n": len(files), "files_platform_n": len(scope),
            # the area a tester should read about: matched by title words and paths, never by the "Fix" rule
            "tester_area": match_area(e["title"], files, areas, allow_fix=False)}


def gather(repo, platform: str, target_ref: str, since: str | None = None, channel: str = "testflight",
           build: str | None = None, version: str | None = None, env_since: str | None = None) -> dict:
    """Base order: an explicit `since` (a human choice), else the recorded base, else RELEASE_NOTES_SINCE (only when
    nothing is recorded for this platform and channel), else an error."""
    areas = load_areas()
    target = rev(repo, target_ref)
    if env_since is None:
        env_since = os.environ.get("RELEASE_NOTES_SINCE") or None
    base_rec = find_base(repo, platform, channel, target, build)
    if since:
        base = rev(repo, since)
    elif base_rec:
        base = base_rec["last_commit"]
    elif env_since:
        base = rev(repo, env_since)
    else:
        raise NotesError(f"no recorded base for {platform}/{channel}: pass --since <sha> for the first run")
    base_build = base_rec.get("build") if base_rec and base_rec["last_commit"] == base else None
    changes, server_cands = [], []
    omitted = {"tests_only": 0, "nonapp": 0, "other_platform": 0, "server_unrelated": 0}
    for e in collect_entries(repo, base, target):
        cl = classify(e, areas)
        if cl["kind"] == "nonapp":
            omitted["nonapp"] += 1
        elif cl["kind"] == "tests":
            omitted["tests_only"] += 1
        elif cl["kind"] == "server":
            server_cands.append((e, cl))
        elif platform in cl["platforms"]:
            changes.append(change_entry(e, cl, areas, platform))
        else:
            omitted["other_platform"] += 1
    app_areas = {c["area"] for c in changes}
    server_related = []
    for e, cl in server_cands:
        if cl["area"] in app_areas or re.search(r"\bapps?\b|\badmin\b", e["title"], re.I):
            server_related.append({**change_entry(e, cl, areas, platform), "platforms": [platform]})
        else:
            omitted["server_unrelated"] += 1
    return {"platform": platform, "build": build, "version": version or read_version(repo, platform), "channel": channel,
            "howto": {a: areas["howto"][a] for a in sorted(app_areas) if a in areas["howto"]},
            "range": {"base": base[:8], "target": target[:8], "base_build": base_build, "base_full": base, "target_full": target},
            "changes": changes, "server_related": server_related, "omitted": omitted, "limits": dict(LIMITS)}


# --------------------------------------------------------------------------- WRITE (template)

def area_order(areas: dict) -> list[str]:
    return areas["order"]


def short_title(t: str) -> str:
    return re.sub(r"\s+", " ", t).strip()


def tested_line(e: dict) -> str:
    parts = []
    if e["tested"]:
        parts.append("Tested: " + ", ".join(e["tested"]))
    if e["compile_only"]:
        parts.append("this platform was compiled only (not UI-tested)")
    return " ".join(parts)


def gap_lines(d: dict) -> list[str]:
    out, seen, comp = [], set(), []
    for e in d["changes"] + d["server_related"]:
        for g in e["gaps"]:
            line = f"{g.rstrip('.')} ({e['ref']})"
            if line not in seen:
                seen.add(line)
                out.append(line)
        if e["compile_only"]:
            comp.append(e["ref"])
    if comp:
        out.append(f"This {LABEL[d['platform']]} build was compiled but not UI-tested (" + ", ".join(comp) + ")")
    return out


def group_by_area(entries, areas):
    order = area_order(areas)
    groups: dict[str, list] = {}
    for e in entries:
        groups.setdefault(e["area"], []).append(e)
    return sorted(groups.items(), key=lambda kv: order.index(kv[0]) if kv[0] in order else 99)


def bullet(e: dict, with_ref=True) -> str:
    s = short_title(e["title"])
    tags = f" ({', '.join(e['tags'])})" if e["tags"] else ""
    ref = f" ({e['ref']})" if with_ref else ""
    return f"- {s}{tags}{ref}"


def headline_of(d: dict) -> list[str]:
    cands = [e for e in d["changes"] if e["area"] not in ("Fixes", "Other")] or d["changes"]
    cands = sorted(cands, key=lambda e: -e["files_n"])[:3]
    return [re.sub(r"\s*\([^)]*\)", "", short_title(e["title"])).split(":")[0].strip() or short_title(e["title"]) for e in cands]


def _howto_for(h, platform: str) -> list[str]:
    """A how-to hint is a string (every platform) or a list of {"platforms": [...], "text": ...} steps."""
    if isinstance(h, str):
        return [h]
    return [x["text"] for x in h if not x.get("platforms") or platform in x["platforms"]]


def howto_lines(d: dict, areas: dict) -> list[str]:
    out: list[str] = []
    for name in _tester_areas(d):
        h = areas["howto"].get(name)
        if h:
            out += [f"- {t}" for t in _howto_for(h, d["platform"])]
    if out and d["platform"] == "tvos":
        out.append("- On Apple TV, use the Siri Remote: select, back, play/pause.")
    return out


def build_testflight(d: dict, areas: dict) -> str:
    L = ["What's new:"]
    heads = headline_of(d)
    L += [f"- {h}" for h in heads] if heads else ["- No app changes since the previous build."]
    nonfix = [e for e in d["changes"] if e["area"] != "Fixes"]
    for area, es in group_by_area(nonfix, areas):
        L += ["", f"{area}:"] + [bullet(e) for e in es]
    fixes = [e for e in d["changes"] if e["area"] == "Fixes"]
    if fixes:
        L += ["", "Fixes:"] + [bullet(e) for e in fixes]
    if d["server_related"]:
        L += ["", "Server changes the app uses:"] + [bullet(e) for e in d["server_related"]]
    gl = gap_lines(d)
    L += ["", "Known gaps / not finished:"] + ([f"- {g}" for g in gl] if gl else ["- None known."])
    hl = howto_lines(d, areas)
    if hl:
        L += ["", "How to test:"] + hl
    L += ["", STORE_LINE]
    return "\n".join(L)


def public_line(title: str) -> str:
    """A short customer-facing line from a commit title (the template fallback; the writer does better)."""
    t = re.sub(r"\s*\([^)]*\)", "", title).strip()
    if ":" in t:
        head, tail = t.split(":", 1)
        tail = re.split(r";|\s[-–—]\s", tail)[0].strip()
        if head.lower().strip().startswith("fix") or not tail:
            t = tail or head                      # "Fix: stop the skip on AirPlay" -> "stop the skip on AirPlay"
        else:
            t = f"{head.strip()}: {tail}"
    t = re.sub(r"\s*,?\s*\+.*$", "", t).strip()
    if len(t) > 140:
        t = t[:140].rsplit(" ", 1)[0]
    return t[:1].upper() + t[1:]


def scrub_lint(text: str) -> str:
    return "\n".join(l for l in text.splitlines() if not LINT_RE.search(l))


def build_appstore(d: dict, areas: dict) -> str:
    pub = [e for e in d["changes"] if e["area"] != "Tests/infra"]
    lines = [f"- {public_line(e['title']).rstrip('.')}." for e in pub]
    lines = [l for l in lines if not LINT_RE.search(l) and len(l) > 16]   # a bare "Fix." is not customer copy
    if not lines:
        return "Bug fixes and improvements."
    return "Bug fixes and improvements.\n\n" + "\n".join(lines)


BUG_SMALL = "Bug fixes and smaller changes"
_NOT_FOR_TESTERS = ("Fixes", "Other", "Server-only", "Tests/infra")


def _tester_areas(d: dict) -> list[str]:
    """Areas a tester reads about. Fixes and Other are not areas for testers; when no area is left but there are app
    changes, the build is described as bug fixes and smaller changes."""
    seen: list[str] = []
    for e in d["changes"]:
        a = e.get("tester_area")
        if a and a not in seen and a not in _NOT_FOR_TESTERS:
            seen.append(a)
    if not seen and d["changes"]:
        return [BUG_SMALL]
    return seen


def safe_testflight(d: dict, areas: dict) -> str:
    """Tester text from fixed strings only: the areas touched, their how-to hints, the build number. No commit titles, bodies,
    refs or gaps (those stay in the full template and CHANGELOG). Used whenever no model wrote the notes."""
    names = _tester_areas(d)
    if names == [BUG_SMALL]:
        L = ["What's new:", f"- {BUG_SMALL}"]
    elif names:
        L = ["What's new:", f"- Updated areas: {'; '.join(names)}"]
    else:
        L = ["What's new:", "- No app changes since the previous build."]
    hl = howto_lines(d, areas)
    if hl:
        L += ["", "How to test:"] + hl
    if d.get("build"):
        L += ["", f"Build {d['build']}"]
    L += ["", STORE_LINE]
    return "\n".join(L)


def safe_play(d: dict) -> str:
    """Play text from fixed strings only: the areas touched. Commit titles never reach Play from the template."""
    names = _tester_areas(d)
    if names == [BUG_SMALL]:
        return f"{BUG_SMALL}."
    return f"Updated areas: {'; '.join(names)}." if names else "Bug fixes and improvements."


def build_changelog_md(d: dict, areas: dict) -> str:
    heads = headline_of(d)
    L = ["**Headline** " + ("; ".join(heads) + "." if heads else "No app changes since the previous build.")]
    nonfix = [e for e in d["changes"] if e["area"] != "Fixes"]
    for area, es in group_by_area(nonfix, areas):
        L += ["", f"### {area}"]
        for e in es:
            t = tested_line(e)
            L.append(bullet(e) + (f". {t}." if t and not t.endswith(".") else (f" {t}" if t else "")))
    fixes = [e for e in d["changes"] if e["area"] == "Fixes"]
    if fixes:
        L += ["", "### Fixes"]
        for e in fixes:
            t = tested_line(e)
            L.append(bullet(e) + (f". {t}." if t else ""))
    if d["server_related"]:
        L += ["", "### Server changes the app uses"] + [bullet(e) for e in d["server_related"]]
    gl = gap_lines(d)
    L += ["", "### Known gaps / not finished"] + ([f"- {g}" for g in gl] if gl else ["- None known."])
    hl = howto_lines(d, areas)
    if hl:
        L += ["", "### How to test"] + hl
    om = d["omitted"]
    extra = []
    if om.get("tests_only"):
        extra.append(f"{om['tests_only']} test/build changes")
    if om.get("server_unrelated"):
        extra.append(f"{om['server_unrelated']} server-only changes")
    if om.get("nonapp"):
        extra.append(f"{om['nonapp']} web, docs and data changes")
    if om.get("other_platform"):
        extra.append(f"{om['other_platform']} changes for other platforms")
    if extra:
        L += ["", "Not listed above: " + ", ".join(extra) + "."]
    L += ["", STORE_LINE]
    return "\n".join(L)


def write_template(d: dict) -> dict:
    """Template notes. testflight and play are fixed strings (safe to publish to testers); testflight_full is the
    complete template for out/ only; appstore is a lint-checked customer draft; changelog_md is internal history."""
    areas = load_areas()
    return {"headline": headline_of(d)[:3] or ["No app changes since the previous build."],
            "testflight": safe_testflight(d, areas), "testflight_full": build_testflight(d, areas),
            "play": safe_play(d), "appstore": build_appstore(d, areas), "changelog_md": build_changelog_md(d, areas)}


# --------------------------------------------------------------------------- WRITE (API)

AUTH_RE = re.compile(r"\b40[13]\b|unauthori[sz]ed|forbidden|NOT_AUTHORIZED|authentication_error|permission_error|"
                     r"invalid[ _-]?(api[ _-]?key|x-api-key|grant|token)|invalid_grant|failed to authenticate|"
                     r"(token|key|credentials?|session) (has |have |is )?expired|reached its time limit", re.I)


def is_auth_error(e) -> bool:
    """True for a credential failure (401/403, invalid or expired key or token). These must fail loudly, never fall back silently."""
    if type(e).__name__ in ("AuthenticationError", "PermissionDeniedError"):
        return True
    return bool(AUTH_RE.search(str(e)))


def api_key() -> str | None:
    k = os.environ.get("ANTHROPIC_API_KEY")
    if k:
        return k
    f = Path.home() / ".pocketdj" / "anthropic-api-key"
    try:
        return f.read_text().strip() or None
    except OSError:
        return None


def _client():
    import anthropic  # lazy: absence is normal
    key = api_key()
    if not key:
        raise ImportError("no ANTHROPIC_API_KEY")
    return anthropic, anthropic.Anthropic(api_key=key, timeout=60.0, max_retries=1)


def parse_json_text(text: str) -> dict:
    text = re.sub(r"^```(?:json)?\s*|\s*```$", "", text.strip())
    return json.loads(text)


def validate_notes(n) -> dict:
    if not isinstance(n, dict):
        raise NotesError("notes is not an object")
    for k in NOTES_SCHEMA["required"]:
        if k not in n:
            raise NotesError(f"notes missing {k}")
    if not isinstance(n["headline"], list) or not all(isinstance(x, str) for x in n["headline"]):
        raise NotesError("headline must be a list of strings")
    for k in ("testflight", "play", "appstore", "changelog_md"):
        if not isinstance(n[k], str):
            raise NotesError(f"{k} must be a string")
    out = {k: n[k] for k in NOTES_SCHEMA["required"]}
    if isinstance(n.get("testflight_full"), str):
        out["testflight_full"] = n["testflight_full"]
    return out


def api_call(system: str, user: str, schema=None, max_tokens=8000) -> str:
    anthropic, client = _client()
    kwargs = dict(model=MODEL, max_tokens=max_tokens, system=system, messages=[{"role": "user", "content": user}])
    if schema:
        kwargs["output_config"] = {"effort": "low", "format": {"type": "json_schema", "schema": schema}}
    try:
        msg = client.messages.create(**kwargs)
    except TypeError:
        kwargs.pop("output_config", None)
        msg = client.messages.create(**kwargs)
    if msg.stop_reason in ("refusal", "max_tokens"):
        raise NotesError(f"model stopped: {msg.stop_reason}")
    return "".join(getattr(b, "text", "") for b in msg.content)


def write_api(d: dict) -> dict:
    prompt = PROMPT_FILE.read_text()
    try:
        return validate_notes(parse_json_text(api_call(prompt, json.dumps(d, ensure_ascii=False), NOTES_SCHEMA)))
    except ImportError:
        raise
    except Exception as e:
        if "output_config" in str(e) or "format" in str(e).lower():   # unsupported output_config: ask for plain JSON once
            return validate_notes(parse_json_text(api_call(prompt + "\n\nReturn ONLY the JSON object.", json.dumps(d, ensure_ascii=False))))
        raise


def make_rewriter():
    """Returns fn(field, text, limit, hits) -> new text via Haiku, or None when the API is unavailable."""
    try:
        _client()
    except Exception:
        return None

    def rewrite(field, text, limit, hits):
        sys_p = ("You shorten release notes. Return ONLY the rewritten text, no commentary. Keep whole sentences and bullets, "
                 "never cut mid-sentence. Keep any 'Known gaps' section and the final line unchanged.")
        user = f"Rewrite this {field} text to at most {limit} characters, whole sentences."
        if hits:
            user += f" Remove every mention of: {', '.join(sorted(hits))}."
        user += "\n\n" + text
        return api_call(sys_p, user).strip()
    return rewrite


def write_notes(d: dict, writer: str = "auto") -> tuple[dict, str]:
    """Returns (notes, source). source is 'file' (a Haiku agent wrote notes.json), 'api', or 'template'.
    Any API failure falls back to the template, except credential failures, which raise."""
    writer = os.environ.get("RELEASE_NOTES_WRITER") or writer
    if writer.startswith("file:"):
        return validate_notes(json.loads(Path(writer[5:]).read_text())), "file"
    if writer == "template":
        return write_template(d), "template"
    if writer in ("auto", "api"):
        if writer == "auto" and not api_key():
            return write_template(d), "template"
        try:
            return write_api(d), "api"
        except ImportError as e:
            log(f"writer: anthropic SDK or key unavailable ({e}); using template")
        except Exception as e:
            if is_auth_error(e):
                raise NotesError(f"writer: Anthropic API auth failed ({type(e).__name__}: {str(e)[:200]})") from e
            log(f"writer: API failed ({type(e).__name__}: {str(e)[:200]}); using template")
        return write_template(d), "template"
    raise NotesError(f"unknown writer {writer}")


# --------------------------------------------------------------------------- APPLY: limits, lint, trim

TF_SYMBOL_WORDS = {"▶": "play", "⏸": "pause", "⏭": "skip", "⏮": "back", "♥": "favorite", "👍": "thumbs-up", "🔀": "shuffle"}


def tf_safe(text: str) -> str:
    """TestFlight What to Test rejects emoji and symbol characters (App Store Connect returns 409 INVALID_TEXT). Playback
    symbols are written as words first, so "▶ / ⏭" reads "play / skip"; variation selectors and joiners are removed;
    anything else symbolic is removed."""
    for sym, word in TF_SYMBOL_WORDS.items():
        text = text.replace(sym, word)
    text = text.replace("\ufe0f", "").replace("\u200d", "")
    return "".join(c for c in text if ord(c) <= 0xFFFF and unicodedata.category(c) != "So")


def lint_hits(text: str) -> set[str]:
    return {m.group(0).lower() for m in LINT_RE.finditer(text)}


def needs_lint(field: str, channel: str | None = None) -> bool:
    """Every field a person outside the build team reads is linted: TestFlight, Play (any channel) and App Store."""
    return field in ("testflight", "play", "appstore")


def _is_bullet(l: str) -> bool:
    return l.lstrip().startswith(("- ", "• ", "* "))


def _is_header(l: str) -> bool:
    s = l.strip()
    return bool(s) and not _is_bullet(l) and (s.endswith(":") or s.startswith("#"))


def trim_text(text: str, limit: int, more_fmt: str = MORE_FMT) -> str:
    """Drop whole bullets (never Known gaps lines or the final line) until the text fits; ends on a bullet or sentence boundary."""
    text = text.strip()
    if nfc_len(text) <= limit:
        return text
    lines = text.splitlines()
    last_idx = max((i for i, l in enumerate(lines) if l.strip()), default=-1)
    sec = None
    sec_of = {}
    headers = []
    for i, l in enumerate(lines):
        if _is_header(l):
            sec = i
            headers.append(i)
        sec_of[i] = sec
    hdr_text = lambda i: lines[i].lower() if i is not None else ""

    def klass(i):
        h = hdr_text(sec_of[i])
        if "known gap" in h or "not finished" in h:
            return None
        if "test/build" in h or "tests/infra" in h or "test/infra" in h:
            return 0
        if "server" in h:
            return 1
        if "how to test" in h:
            return 3
        return 2

    candidates = [i for i, l in enumerate(lines) if _is_bullet(l) and i != last_idx and klass(i) is not None]
    dropped: set[int] = set()

    def render():
        out = []
        for i, l in enumerate(lines):
            if i in dropped:
                continue
            if i in headers:
                members = [j for j in range(i + 1, len(lines)) if sec_of[j] == i and _is_bullet(lines[j])]
                if members and all(j in dropped for j in members):
                    continue
            out.append(l)
        n = len(dropped)
        if n:
            more = "- " + more_fmt.format(n=n)
            ins = None
            for k, l in enumerate(out):
                if _is_header(l) and ("known gap" in l.lower() or "not finished" in l.lower()):
                    ins = k
                    break
            if ins is None:
                ins = max(len(out) - 1, 0)
            out = out[:ins] + [more, ""] + out[ins:]
        return re.sub(r"\n{3,}", "\n\n", "\n".join(out)).strip()

    # Drop one bullet at a time: lowest priority class first (test/build, then server, then the rest, then how-to); within a
    # class, the section with the most bullets left loses its last bullet, so every area keeps some bullets.
    while nfc_len(render()) > limit:
        avail = [i for i in candidates if i not in dropped]
        if not avail:
            break
        kmin = min(klass(i) for i in avail)
        pool = [i for i in avail if klass(i) == kmin]
        left: dict = {}
        for i in avail:
            left[sec_of[i]] = left.get(sec_of[i], 0) + 1
        dropped.add(max(pool, key=lambda i: (left[sec_of[i]], i)))
    if nfc_len(render()) <= limit:
        return render()
    body = render()
    last = body.splitlines()[-1] if body else ""
    head = "\n".join(body.splitlines()[:-1]).rstrip()
    room = limit - nfc_len(last) - 2
    if last and room > 0 and last.strip() == STORE_LINE:
        return (cut_sentences(head, room) + "\n\n" + last).strip()
    return cut_sentences(body, limit)


def cut_sentences(text: str, limit: int) -> str:
    """Last resort: keep whole sentences or lines from the start while within the limit."""
    if nfc_len(text) <= limit:
        return text
    parts = re.split(r"(?<=[.!?])\s+|\n", text)
    out = ""
    for p in parts:
        cand = (out + ("\n" if "\n" in text and out else " ") + p) if out else p
        if nfc_len(cand) > limit:
            break
        out = cand
    if out:
        return out.strip()
    cut = text[:limit - 1]
    for sep in (";", ",", " "):
        if sep in cut:
            cut = cut[: cut.rfind(sep)]
            break
    return cut.rstrip(" ,;:") + "."


def trim_play(text: str, limit: int = 500) -> str:
    text = " ".join(text.split())
    if nfc_len(text) <= limit:
        return text
    out = ""
    for s in split_sentences(text):
        cand = (out + " " + s).strip()
        if nfc_len(cand) > limit:
            break
        out = cand
    return out if out else cut_sentences(text, limit)


def fit_field(field: str, text: str, limit: int, channel: str, rewriter=None, fallback: str | None = None, tries: int = 2):
    """Validate length and lint; re-ask the rewriter up to `tries` times; then trim deterministically. Returns (text, log lines)."""
    msgs = []
    lint = needs_lint(field, channel)

    def problems(t):
        return nfc_len(t) > limit, (lint_hits(t) if lint else set())

    for attempt in range(tries):
        over, hits = problems(text)
        if not over and not hits:
            return text, msgs
        if rewriter is None:
            break
        try:
            text = rewriter(field, text, limit, hits)
            msgs.append(f"{field}: re-asked ({attempt + 1})")
        except Exception as e:
            msgs.append(f"{field}: re-ask failed ({type(e).__name__})")
            break
    over, hits = problems(text)
    if hits and fallback is not None and not lint_hits(fallback):
        msgs.append(f"{field}: lint failed after re-ask; using template version")
        text = fallback
    elif hits:
        text = scrub_lint(text) if field != "play" else " ".join(s for s in split_sentences(text) if not LINT_RE.search(s))
        msgs.append(f"{field}: lint lines removed")
    if nfc_len(text) > limit:
        text = trim_play(text, limit) if field == "play" else trim_text(text, limit, "and {n} more improvements" if lint else MORE_FMT)
        msgs.append(f"{field}: trimmed to {nfc_len(text)}")
    return text, msgs


def apply_limits(notes: dict, digest: dict | None, channel: str, rewriter=None):
    template = write_template(digest) if digest else {}
    out, msgs = dict(notes), []
    for field in ("testflight", "play", "appstore"):
        out[field], m = fit_field(field, notes[field], LIMITS[field], channel, rewriter, template.get(field))
        msgs += m
    return out, msgs


# --------------------------------------------------------------------------- ASC

def find_build(platform: str, build: str, wait_min: float = 0, poll=60) -> dict | None:
    """Polls App Store Connect until the build is VALID, FAILED or INVALID, or the wait runs out. Returns the last state
    seen (callers must check it is VALID); None when the build is not listed at all."""
    aid = app_id()
    q = ("/v1/builds?filter%5Bapp%5D=" + aid + "&filter%5Bversion%5D=" + urllib.parse.quote(build)
         + "&filter%5BpreReleaseVersion.platform%5D=" + ASC_PLATFORM[platform]
         + "&include=betaBuildLocalizations,preReleaseVersion&limit=1")
    deadline = time.time() + wait_min * 60
    found = None
    while True:
        try:
            r = asc("GET", q)
        except Exception as e:
            if is_auth_error(e):
                raise NotesError(f"asc: build lookup auth failed ({str(e)[:200]})") from e
            log(f"asc: build lookup failed ({type(e).__name__})")
            r = {}
        if r.get("data"):
            b = r["data"][0]
            inc = r.get("included", [])
            loc = next((i for i in inc if i.get("type") == "betaBuildLocalizations" and i.get("attributes", {}).get("locale") == "en-US"), None)
            pre = next((i for i in inc if i.get("type") == "preReleaseVersions"), None)
            found = {"id": b["id"], "loc_id": loc["id"] if loc else None, "version": pre["attributes"]["version"] if pre else None,
                     "state": b.get("attributes", {}).get("processingState")}
            if found["state"] in ("VALID", "FAILED", "INVALID"):
                return found
        if time.time() >= deadline:
            return found
        sleep(poll)


def set_whats_new(platform: str, build: str, text: str, wait_min: float = 0) -> bool:
    b = find_build(platform, build, wait_min)
    if not b:
        log(f"asc: build {platform} {build} not found within wait; What to Test not set")
        return False
    if b["state"] != "VALID":
        log(f"asc: build {platform} {build} is {b['state']} (not VALID); What to Test not set")
        return False
    if b["loc_id"]:
        asc("PATCH", f"/v1/betaBuildLocalizations/{b['loc_id']}",
            {"data": {"type": "betaBuildLocalizations", "id": b["loc_id"], "attributes": {"whatsNew": text}}})
        loc_id = b["loc_id"]
    else:
        r = asc("POST", "/v1/betaBuildLocalizations",
                {"data": {"type": "betaBuildLocalizations", "attributes": {"locale": "en-US", "whatsNew": text},
                          "relationships": {"build": {"data": {"type": "builds", "id": b["id"]}}}}})
        loc_id = r.get("data", {}).get("id")
    if loc_id:
        got = asc("GET", f"/v1/betaBuildLocalizations/{loc_id}")
        if got.get("data", {}).get("attributes", {}).get("whatsNew") != text:
            log("asc: verify mismatch for What to Test")
            return False
    return True


def set_appstore_from_file(platform: str, path: Path) -> bool:
    """Sets the App Store What's New from a file Levi has reviewed. Refuses empty, over-long or internal-word text."""
    text = path.read_text(encoding="utf-8").strip()
    if not text:
        raise NotesError(f"reviewed file is empty: {path}")
    if nfc_len(text) > LIMITS["appstore"]:
        raise NotesError(f"reviewed file is {nfc_len(text)} characters; the limit is {LIMITS['appstore']}")
    hits = lint_hits(text)
    if hits:
        raise NotesError(f"reviewed file still has internal words or identifiers: {sorted(hits)}")
    return set_appstore_whats_new(platform, text)


def set_appstore_whats_new(platform: str, text: str) -> bool:
    """Writes the App Store What's New of the PREPARE_FOR_SUBMISSION version. Called only with --levi-go."""
    vs = asc("GET", f"/v1/apps/{app_id()}/appStoreVersions?filter%5Bplatform%5D={ASC_PLATFORM[platform]}&filter%5BappStoreState%5D=PREPARE_FOR_SUBMISSION")
    if not vs.get("data"):
        log("asc: no PREPARE_FOR_SUBMISSION version")
        return False
    vid = vs["data"][0]["id"]
    locs = asc("GET", f"/v1/appStoreVersions/{vid}/appStoreVersionLocalizations")
    loc = next((l for l in locs.get("data", []) if l["attributes"].get("locale") == "en-US"), None)
    if not loc:
        return False
    asc("PATCH", f"/v1/appStoreVersionLocalizations/{loc['id']}",
        {"data": {"type": "appStoreVersionLocalizations", "id": loc["id"], "attributes": {"whatsNew": text}}})
    return True


# --------------------------------------------------------------------------- pending queue, flush, changelog

def out_dir(platform: str, build: str) -> Path:
    return home() / "out" / f"{platform}-{build}"


def pending_dir() -> Path:
    return home() / "pending"


def logs_dir() -> Path:
    return home() / "logs"


def queue_pending(rec: dict) -> Path:
    d = pending_dir()
    d.mkdir(parents=True, exist_ok=True)
    p = d / f"{rec['platform']}-{rec['build']}-{rec['channel']}.json"
    p.write_text(json.dumps(rec, indent=1, ensure_ascii=False))
    return p


def entry_header(rec: dict) -> str:
    chan = {"testflight": "TestFlight", "appstore": "App Store", "play-internal": "Play internal",
            "play-production": "Play production"}.get(rec["channel"], rec["channel"])
    base = (rec.get("base") or "")[:8]
    rng = f"{base}..{rec['commit'][:8]}" if base else rec["commit"][:8]
    return f"## {rec['date'][:10]} · {LABEL[rec['platform']]} {rec.get('version') or '?'} ({rec['build']}) · {chan} · {rng}"


def split_changelog(text: str) -> tuple[str, list[str]]:
    parts = re.split(r"(?m)^(?=## )", text)
    return parts[0], [p.rstrip() + "\n" for p in parts[1:]]


def entry_sort_key(block: str):
    head = block.splitlines()[0]
    m = re.match(r"## (\d{4}-\d{2}-\d{2})\b", head)
    day = m.group(1) if m else "0000"
    bm = re.search(r"\((\d+)(?:\.\d+)?\)", head)
    return (day, 1 if bm else 0, int(bm.group(1)) if bm else 0)


def changelog_upsert(text: str, blocks_new: list[str]) -> str:
    pre, blocks = split_changelog(text) if text.strip() else (CHANGELOG_PRE, [])
    if not pre.strip():
        pre = CHANGELOG_PRE
    for nb in blocks_new:
        head = nb.splitlines()[0]
        bm = re.match(r"## (\d{4}-\d{2}-\d{2}) · (\S+) (\S+) \(([^)]+)\)", head)
        if bm:
            key = f"{bm.group(2)} {bm.group(3)} ({bm.group(4)})"
            if any(key in b.splitlines()[0] for b in blocks):
                continue   # idempotent
        blocks.append(nb if nb.endswith("\n") else nb + "\n")
    blocks.sort(key=entry_sort_key, reverse=True)
    return pre.rstrip() + "\n\n" + "\n".join(blocks)


def pending_to_block(rec: dict) -> str | None:
    if not rec.get("changelog_md"):
        return None
    return entry_header(rec) + "\n" + rec["changelog_md"].strip() + "\n"


def rec_key(r: dict) -> str:
    """Same name the pending file uses."""
    return f"{r['platform']}-{r['build']}-{r['channel']}"


def flush_into(repo: Path, recs: list[dict]) -> dict:
    """Merge pending records into the repo's state file and CHANGELOG. Returns {"applied": [...], "skipped": [...]}."""
    st = load_state(repo)
    skipped, applied = [], []
    for r in sorted(recs, key=lambda r: r["date"]):
        entry = {"last_commit": r["commit"], "build": r["build"], "version": r.get("version"), "date": r["date"], "channel": r["channel"]}
        try:
            record_ship(repo, st, r["platform"], r["channel"], entry)
            applied.append(r)
        except StateError as e:
            skipped.append(f"{rec_key(r)}: {e}")
    save_state(repo, st)
    cl = Path(repo) / "docs" / "CHANGELOG.md"
    blocks = [b for b in (pending_to_block(r) for r in sorted(applied, key=lambda r: r["date"])) if b]
    cl.write_text(changelog_upsert(cl.read_text() if cl.exists() else "", blocks))
    return {"applied": applied, "skipped": skipped}


def read_pending() -> list[tuple[Path, dict]]:
    d = pending_dir()
    return [(p, json.loads(p.read_text())) for p in sorted(d.glob("*.json"))] if d.exists() else []


def mark_done(paths):
    done = pending_dir() / "done"
    done.mkdir(parents=True, exist_ok=True)
    for p in paths:
        p.replace(done / p.name)


def unmerged_flush_branch(repo, base_ref: str) -> str | None:
    """The newest local release-notes-* branch that is not yet merged into base_ref, so a second flush builds on the first."""
    names = git(repo, "for-each-ref", "--sort=-committerdate", "--format=%(refname:short)", "refs/heads/release-notes-*").split()
    for b in names:
        if not is_ancestor(repo, b, base_ref):
            return b
    return None


def cmd_flush(a):
    """Writes state + CHANGELOG on a NEW LOCAL BRANCH in a temporary worktree. The branch starts from the newest unmerged
    release-notes branch if there is one, else from --base-ref. Never pushes, never merges. Only records that were applied
    are marked done; skipped ones stay pending and are listed."""
    items = read_pending()
    if not items:
        print("flush: nothing pending")
        return 0
    recs = [r for _, r in items]
    repo = Path(a.repo or REPO_DEFAULT)
    day = dt.datetime.now(pt_tz()).strftime("%Y-%m-%d-%H%M%S")
    branch = f"release-notes-{day}-{uuid.uuid4().hex[:6]}"   # unique even when two flushes share a second
    stacked = None if getattr(a, "fresh", False) else unmerged_flush_branch(repo, a.base_ref)
    start = stacked or a.base_ref
    if stacked:
        print(f"flush: WARNING: stacking on unmerged branch {stacked}. If it was squash-merged or abandoned, delete it "
              f"(git branch -D {stacked}) and run flush again, or run flush --fresh to start from {a.base_ref}. "
              f"Use --fresh only once that branch's records are in {a.base_ref}.")
    wt = Path(tempfile.mkdtemp(prefix="pdj-relnotes-")) / "wt"
    git(repo, "worktree", "add", "--detach", str(wt), start)
    try:
        s = flush_into(wt, recs)
        applied_keys = {rec_key(r) for r in s["applied"]}
        git(wt, "checkout", "-q", "-b", branch)
        git(wt, "add", "docs/release-state.json", "docs/CHANGELOG.md")
        if not git(wt, "status", "--porcelain").strip():
            print("flush: no changes")
        else:
            git(wt, "commit", "-q", "-m", "Release notes: record shipped builds and changelog")
            print(f"flush: committed branch {branch} in {repo} from {start} (not pushed, not merged)")
        print(f"flush: applied {len(applied_keys)} record(s)")
        for msg in s["skipped"]:
            print(f"flush: SKIPPED (stays pending) {msg}")
        mark_done([p for p, r in items if rec_key(r) in applied_keys])
    finally:
        git(repo, "worktree", "remove", "--force", str(wt), check=False)
    return 0


# --------------------------------------------------------------------------- commands

def make_record(platform, build, version, channel, commit, base, changelog_md="", source="") -> dict:
    """source: which writer produced the notes ('api' = Haiku via API, 'template', 'file' = written by a Haiku agent)."""
    ts = None
    try:
        ts = int(str(build).split(".")[0])
        if ts < 1_000_000_000:
            ts = None
    except ValueError:
        ts = None
    date = pt_iso_from_epoch(ts) if ts else dt.datetime.now(pt_tz()).isoformat(timespec="minutes")
    return {"platform": platform, "build": str(build), "version": version, "channel": channel, "commit": commit, "base": base,
            "date": date, "changelog_md": changelog_md, "notes_source": source}


def write_outputs(d: Path, digest, notes):
    d.mkdir(parents=True, exist_ok=True)
    if digest is not None:
        (d / "digest.json").write_text(json.dumps(digest, indent=1, ensure_ascii=False))
    (d / "notes.json").write_text(json.dumps(notes, indent=1, ensure_ascii=False))
    (d / "testflight.txt").write_text(notes["testflight"])
    (d / "play.txt").write_text(notes["play"])
    (d / "appstore.txt").write_text(notes["appstore"])
    if notes.get("testflight_full"):
        (d / "testflight-full.txt").write_text(notes["testflight_full"])


def do_apply(platform, build, notes, digest, outd, set_testflight, wait_min, dry_run, queue=True, rewriter="auto", source="") -> dict:
    channel = (digest or {}).get("channel", "testflight")
    rw = make_rewriter() if rewriter == "auto" else rewriter
    fixed, msgs = apply_limits(notes, digest, channel, rw)
    fixed["testflight"] = tf_safe(fixed["testflight"])
    write_outputs(outd, digest, fixed)
    for m in msgs:
        log("apply:", m)
    status = {"set_testflight": None, "version": (digest or {}).get("version"), "notes_source": source}
    (outd / "source.txt").write_text(source)
    if queue and digest and not dry_run:
        rng = digest["range"]
        rec = make_record(platform, build, status["version"], channel, rng["target_full"], rng["base_full"], fixed["changelog_md"], source)
        queue_pending(rec)
    if set_testflight and not dry_run and platform != "android":
        try:
            status["set_testflight"] = set_whats_new(platform, build, fixed["testflight"], wait_min)
        except Exception as e:
            log(f"asc: What to Test failed ({type(e).__name__}: {str(e)[:200]}); the pending record is kept")
            status["set_testflight"] = False
    return {"notes": fixed, "status": status}


def cmd_gather(a):
    repo = Path(a.repo or REPO_DEFAULT)
    d = gather(repo, a.platform, a.commit, a.since, a.channel, a.build, a.version)
    outp = Path(a.out) if a.out else out_dir(a.platform, a.build or d["range"]["target"])
    outp.mkdir(parents=True, exist_ok=True)
    (outp / "digest.json").write_text(json.dumps(d, indent=1, ensure_ascii=False))
    print(outp / "digest.json")
    return 0


def cmd_write(a):
    d = json.loads(Path(a.digest).read_text())
    notes, src = write_notes(d, a.writer)
    outp = Path(a.out) if a.out else Path(a.digest).parent
    write_outputs(outp, None, notes)
    (outp / "source.txt").write_text(src)
    log(f"write: source={src}")
    print(outp / "notes.json")
    return 0


def cmd_apply(a):
    outd = Path(a.out) if a.out else out_dir(a.platform, a.build)
    if a.levi_go and not a.dry_run and not a.reviewed:
        raise NotesError("--levi-go needs --reviewed <file>: review appstore.txt, then pass that file")
    digest = json.loads((outd / "digest.json").read_text()) if (outd / "digest.json").exists() else None
    notes_path = Path(a.notes) if a.notes else outd / "notes.json"
    notes = validate_notes(json.loads(notes_path.read_text()))
    sp = notes_path.parent / "source.txt"
    src = sp.read_text().strip() if sp.exists() else "file"
    r = do_apply(a.platform, a.build, notes, digest, outd, a.set_testflight, a.wait_min, a.dry_run, source=src)
    if a.levi_go:
        if a.dry_run:
            print("app store What's New not set (dry run)")
        else:
            print("app store What's New set:", set_appstore_from_file(a.platform, Path(a.reviewed)))
    print(json.dumps(r["status"]))
    return 0


def cmd_ship(a):
    """gather, write, apply, queue, for a TestFlight build. The upload scripts run it detached AFTER the upload.
    Always exits 0: a notes failure is logged to the log file and never affects the upload."""
    if os.environ.get("RELEASE_NOTES", "1") == "0":
        print("release notes disabled (RELEASE_NOTES=0)")
        return 0
    try:
        repo = Path(a.repo or REPO_DEFAULT)
        d = gather(repo, a.platform, a.commit, a.since, "testflight", a.build, a.version)
        notes, src = write_notes(d, a.writer)
        outd = out_dir(a.platform, a.build)
        r = do_apply(a.platform, a.build, notes, d, outd, True, a.wait_min, False, source=src)
        print(f"ship: {a.platform} {a.build} notes via {src}; What to Test set={r['status']['set_testflight']}; out {outd}")
        if r["status"]["set_testflight"] is False:
            log(f"ship: What to Test was NOT set for {a.platform} {a.build}")
    except Exception as e:
        log(f"ship: notes FAILED ({type(e).__name__}: {e}); the upload is unaffected")
    return 0


def cmd_play(a):
    """Prints the Play release-notes text (en-US, 500 characters) for an Android bundle. Never uploads anything.
    The text is for a person to paste into Play Console; ship-play.sh never sends it to the website."""
    repo = Path(a.repo or REPO_DEFAULT)
    channel = a.channel
    d = gather(repo, "android", a.commit, a.since, channel, a.build, a.version)
    notes, src = write_notes(d, a.writer)
    build = a.build or d["range"]["target"]
    outd = out_dir("android", build)
    r = do_apply("android", build, notes, d, outd, False, 0, False, queue=False, source=src)
    print(r["notes"]["play"])
    log(f"play: {nfc_len(r['notes']['play'])}/500 chars via {src}; output in {outd}")
    return 0


def cmd_public(a):
    """App Store draft (printed and written under out/ only). With --levi-go it sets What's New from a reviewed file
    (--reviewed); it never generates and sets in one step."""
    if a.levi_go:
        if not a.reviewed:
            raise NotesError("--levi-go needs --reviewed <file>: review the draft (appstore.txt under out/), then pass that file")
        print("app store What's New set:", set_appstore_from_file(a.platform, Path(a.reviewed)))
        return 0
    repo = Path(a.repo or REPO_DEFAULT)
    d = gather(repo, a.platform, a.commit, a.since, "appstore", a.build, a.version)
    notes, src = write_notes(d, a.writer)
    build = a.build or d["range"]["target"]
    outd = out_dir(a.platform, build)
    r = do_apply(a.platform, build, notes, d, outd, False, 0, False, queue=False, source=src)
    print(r["notes"]["appstore"])
    print(f"draft (not set anywhere): {outd / 'appstore.txt'}")
    return 0


def cmd_record(a):
    """Records a shipped build as the base for the next notes. Run it only after the upload is confirmed."""
    repo = Path(a.repo or REPO_DEFAULT)
    commit = rev(repo, a.commit)
    st = load_state(repo)
    cur = (st.get("platforms", {}).get(a.platform) or {}).get(a.channel)
    if cur and cur.get("last_commit") and cur["last_commit"] != commit and not is_ancestor(repo, cur["last_commit"], commit):
        raise StateError(f"refusing to move {a.platform}/{a.channel} backwards: {commit[:8]} is not a descendant of {cur['last_commit'][:8]}")
    outd = out_dir(a.platform, a.build)
    changelog = json.loads((outd / "notes.json").read_text()).get("changelog_md", "") if (outd / "notes.json").exists() else ""
    base = None
    if (outd / "digest.json").exists():
        base = json.loads((outd / "digest.json").read_text())["range"].get("base_full")
    sp = outd / "source.txt"
    rec = make_record(a.platform, a.build, a.version, a.channel, commit, base, changelog, sp.read_text().strip() if sp.exists() else "")
    print(queue_pending(rec))
    return 0


def cmd_base(a):
    """Prints the base the next notes diff from, or a WARNING when none is recorded. Always exits 0."""
    repo = Path(a.repo or REPO_DEFAULT)
    label = f"{a.platform}/{a.channel}"
    try:
        b = find_base(repo, a.platform, a.channel, rev(repo, "HEAD"))
    except NotesError as e:
        print(f"WARNING: release notes base check failed for {label}: {e}")
        return 0
    env = os.environ.get("RELEASE_NOTES_SINCE") or None
    if b:
        print(f"release notes: base for {label} is {b['last_commit'][:8]} (build {b.get('build') or '?'})")
    elif env:
        print(f"release notes: no recorded base for {label}; the first run uses RELEASE_NOTES_SINCE={env[:12]}")
    else:
        print(f"WARNING: release notes: no recorded base for {label}. No notes are written until one is recorded. Record the "
              f"last shipped build: python3 scripts/release_notes.py record --platform {a.platform} --build <last shipped build> "
              f"--commit <sha> --channel {a.channel}  (or set RELEASE_NOTES_SINCE to a commit for the first run).")
    return 0


def cmd_app_id(a):
    print(app_id())
    return 0


# --------------------------------------------------------------------------- CLI

def build_parser():
    p = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    p.add_argument("--repo")
    sub = p.add_subparsers(dest="cmd", required=True)
    P = ["ios", "macos", "tvos", "visionos", "android"]
    CH = ["testflight", "appstore", "play-internal", "play-production"]

    s = sub.add_parser("gather"); s.add_argument("--platform", required=True, choices=P); s.add_argument("--commit", required=True)
    s.add_argument("--since", help="base commit; required on the first run for a platform/channel with no recorded ship")
    s.add_argument("--channel", default="testflight", choices=CH); s.add_argument("--build"); s.add_argument("--version"); s.add_argument("--out"); s.set_defaults(fn=cmd_gather)

    s = sub.add_parser("write"); s.add_argument("--digest", required=True); s.add_argument("--writer", default="auto"); s.add_argument("--out"); s.set_defaults(fn=cmd_write)

    s = sub.add_parser("apply"); s.add_argument("--platform", required=True, choices=P); s.add_argument("--build", required=True)
    s.add_argument("--notes"); s.add_argument("--out"); s.add_argument("--set-testflight", action="store_true")
    s.add_argument("--wait-min", type=float, default=30); s.add_argument("--dry-run", action="store_true")
    s.add_argument("--levi-go", action="store_true"); s.add_argument("--reviewed", help="reviewed App Store text file (with --levi-go)"); s.set_defaults(fn=cmd_apply)

    s = sub.add_parser("ship"); s.add_argument("--platform", required=True, choices=P[:4]); s.add_argument("--build", required=True)
    s.add_argument("--commit", required=True); s.add_argument("--since"); s.add_argument("--wait-min", type=float, default=30)
    s.add_argument("--writer", default="auto"); s.add_argument("--version"); s.set_defaults(fn=cmd_ship)

    s = sub.add_parser("play"); s.add_argument("--commit", required=True); s.add_argument("--since")
    s.add_argument("--channel", default="play-internal", choices=ANDROID_CHANNELS)
    s.add_argument("--build"); s.add_argument("--version"); s.add_argument("--writer", default="auto"); s.set_defaults(fn=cmd_play)

    s = sub.add_parser("public"); s.add_argument("--platform", required=True, choices=P[:4]); s.add_argument("--commit", required=True)
    s.add_argument("--since"); s.add_argument("--build"); s.add_argument("--version"); s.add_argument("--writer", default="auto")
    s.add_argument("--levi-go", action="store_true"); s.add_argument("--reviewed", help="reviewed App Store text file (with --levi-go)")
    s.set_defaults(fn=cmd_public)

    s = sub.add_parser("record"); s.add_argument("--platform", required=True, choices=P); s.add_argument("--build", required=True)
    s.add_argument("--commit", required=True); s.add_argument("--channel", required=True, choices=CH); s.add_argument("--version"); s.set_defaults(fn=cmd_record)

    s = sub.add_parser("base", help="print the base the next notes diff from (warns when none is recorded)")
    s.add_argument("--platform", required=True, choices=P); s.add_argument("--channel", default="testflight", choices=CH); s.set_defaults(fn=cmd_base)

    s = sub.add_parser("flush"); s.add_argument("--base-ref", default="origin/main")
    s.add_argument("--fresh", action="store_true", help="start from --base-ref even if an unmerged release-notes branch exists")
    s.set_defaults(fn=cmd_flush)

    s = sub.add_parser("app-id", help="print the App Store Connect app id for com.levi.pocketdj (read-only lookup)"); s.set_defaults(fn=cmd_app_id)
    return p


def main(argv=None) -> int:
    a = build_parser().parse_args(argv)
    try:
        return a.fn(a)
    except NotesError as e:
        print(f"error: {e}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
