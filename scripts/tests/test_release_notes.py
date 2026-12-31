"""Tests for scripts/release_notes.py. Git fixtures are throwaway repos in tmp dirs; ASC and the network are never touched.

Run: uv run -q --no-project --with pytest python -m pytest -q scripts/tests
"""
from __future__ import annotations

import importlib.util
import json
import os
import subprocess
import sys
from pathlib import Path

import pytest

SCRIPTS = Path(__file__).resolve().parents[1]
_spec = importlib.util.spec_from_file_location("release_notes", SCRIPTS / "release_notes.py")
rn = importlib.util.module_from_spec(_spec)
sys.modules["release_notes"] = rn
_spec.loader.exec_module(rn)


# --------------------------------------------------------------------------- git fixtures

def _git(repo: Path, *args) -> str:
    env = {**os.environ, "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@example.invalid",
           "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@example.invalid"}
    p = subprocess.run(["git", *args], cwd=repo, capture_output=True, text=True, env=env, check=True)
    return p.stdout.strip()


def _commit(repo: Path, files: dict[str, str], subject: str, body: str = "") -> str:
    for rel, text in files.items():
        f = repo / rel
        f.parent.mkdir(parents=True, exist_ok=True)
        f.write_text(text)
    _git(repo, "add", "-A")
    msg = subject + (("\n\n" + body) if body else "")
    _git(repo, "commit", "-q", "--allow-empty", "-m", msg)
    return _git(repo, "rev-parse", "HEAD")


class RepoPath(type(Path())):
    """A Path that can carry the base commit of the fixture repo."""


@pytest.fixture
def repo(tmp_path):
    r = RepoPath(tmp_path / "repo")
    r.mkdir()
    _git(r, "init", "-q", "-b", "main")
    (r / "docs").mkdir()
    (r / "docs" / "release-state.json").write_text('{"schema": 1, "platforms": {}}\n')
    base = _commit(r, {"apple/PocketDJ/Playback/Base.swift": "// base\n"}, "Base")
    r.base = base
    return r


@pytest.fixture
def home_dir(tmp_path, monkeypatch):
    h = tmp_path / "home"
    monkeypatch.setenv("POCKETDJ_RELEASE_NOTES_HOME", str(h))
    monkeypatch.delenv("RELEASE_NOTES", raising=False)
    return h


# --------------------------------------------------------------------------- collection: merge vs direct commits

def test_merge_is_one_change_and_direct_commit_is_its_own(repo):
    _git(repo, "checkout", "-q", "-b", "feat/seek")
    _commit(repo, {"apple/PocketDJ/Playback/Seek.swift": "// seek\n"}, "Seek: first cut")
    feat_tip = _commit(repo, {"apple/PocketDJ/Mix/MixView.swift": "// mix\n"}, "Mix: follow-up")
    _git(repo, "checkout", "-q", "main")
    _git(repo, "merge", "-q", "--no-ff", "feat/seek", "-m", "Merge feat/seek: hold-to-seek in Now Playing")
    merge_sha = _git(repo, "rev-parse", "HEAD")
    direct = _commit(repo, {"apple/PocketDJ/Views/NowPlayingPanel.swift": "// np\n"}, "Now Playing: keep the panel open")
    _commit(repo, {"docs/notes.md": "x\n"}, "docs: notes only")

    entries = rn.collect_entries(repo, repo.base, "main")
    refs = [e["ref"] for e in entries]
    assert refs == [merge_sha[:8], direct[:8], refs[2]]     # docs commit is still collected here; classify drops it
    merge = entries[0]
    assert merge["kind"] == "merge"
    assert merge["title"] == "hold-to-seek in Now Playing"
    assert len(merge["commits"]) == 2
    assert "apple/PocketDJ/Playback/Seek.swift" in merge["files"]
    assert "feat/seek" not in merge["title"]
    assert entries[1]["kind"] == "commit"
    assert entries[1]["title"] == "Now Playing: keep the panel open"
    # the branch's own commits are only inside the merge, never listed separately
    assert all(e["sha"] != feat_tip for e in entries)


def test_sync_merge_expands_into_the_commits_it_brings(repo):
    _git(repo, "checkout", "-q", "-b", "release/x")
    _commit(repo, {"apple/PocketDJ/Mix/Deck.swift": "// deck\n"}, "Mix: deck meter")
    _git(repo, "checkout", "-q", "main")
    brought = _commit(repo, {"apple/PocketDJ/Studio/Score.swift": "// score\n"}, "Studio: score view")
    _git(repo, "checkout", "-q", "release/x")
    _git(repo, "merge", "-q", "--no-ff", "main", "-m", "Merge main into release/x: pull in studio")
    entries = rn.collect_entries(repo, repo.base, "release/x")
    titles = [e["title"] for e in entries]
    assert "Studio: score view" in titles
    assert "Mix: deck meter" in titles
    assert not any(e["kind"] == "merge" for e in entries), "a sync merge is expanded, not listed as one change"
    assert any(e["sha"] == brought for e in entries)


def test_base_is_excluded_and_only_first_parent_walks(repo):
    first = _commit(repo, {"apple/PocketDJ/Mix/A.swift": "a\n"}, "Mix: first")
    entries = rn.collect_entries(repo, first, "HEAD")
    assert entries == []   # base..target is empty when target is the base


def test_gather_needs_a_base_on_first_run(repo, home_dir):
    _commit(repo, {"apple/PocketDJ/Mix/A.swift": "a\n"}, "Mix: a")
    with pytest.raises(rn.NotesError, match="pass --since"):
        rn.gather(repo, "ios", "HEAD", None, "testflight")


def test_gather_with_since_counts_platform_and_omits_the_rest(repo, home_dir):
    _commit(repo, {"apple/PocketDJ/Mix/A.swift": "a\n"}, "Mix: deck meter")
    _commit(repo, {"android/app/src/main/java/com/levi/pocketdj/mix/B.kt": "b\n"}, "Android: mix deck meter")
    _commit(repo, {"docs/x.md": "x\n"}, "docs: plan")
    _commit(repo, {"apple/Tests/Unit/T.swift": "t\n"}, "Tests: cover deck")
    d = rn.gather(repo, "ios", "HEAD", repo.base, "testflight")
    ios_titles = [c["title"] for c in d["changes"]]
    assert "Mix: deck meter" in ios_titles
    assert "Android: mix deck meter" not in ios_titles    # android-only is not an iOS change
    assert d["omitted"]["nonapp"] == 1
    assert d["omitted"]["tests_only"] == 1
    assert d["omitted"]["other_platform"] == 1


# --------------------------------------------------------------------------- classification

@pytest.mark.parametrize("title,files,platforms", [
    ("Mix: deck", ["apple/PocketDJ/Mix/MixView.swift"], ["ios", "macos", "tvos", "visionos"]),
    ("Now Playing: x", ["apple/PocketDJ/CarPlay/CarPlayScene.swift"], ["ios"]),
    ("Apple TV: row", ["apple/PocketDJ/Views/TVRemoteView.swift"], ["tvos"]),
    ("Mac: window", ["apple/PocketDJ/Services/Thing-macOS.swift"], ["macos"]),
    ("Android: deck", ["android/app/src/main/java/com/levi/pocketdj/mix/Deck.kt"], ["android"]),
    ("tvOS: fix the row", ["apple/PocketDJ/Mix/MixView.swift"], ["tvos"]),
    ("iOS: fix the row", ["apple/PocketDJ/Mix/MixView.swift"], ["ios"]),
])
def test_platform_classification(title, files, platforms):
    cl = rn.classify({"title": title, "files": files})
    assert cl["kind"] == "app"
    assert cl["platforms"] == platforms


def test_server_tests_and_nonapp_kinds():
    assert rn.classify({"title": "Rip: server", "files": ["scripts/rip-server.mjs"]})["kind"] == "server"
    assert rn.classify({"title": "Tests: x", "files": ["apple/Tests/Unit/X.swift"]})["kind"] == "tests"
    assert rn.classify({"title": "Web: x", "files": ["src/App.tsx"]})["kind"] == "nonapp"
    assert rn.classify({"title": "Notes: x", "files": ["scripts/release_notes.py"]})["kind"] == "nonapp"
    assert rn.classify({"title": "Fix: CarPlay manifest", "files": ["apple/project.yml"]})["kind"] == "app"


def test_areas_match_by_title_word_then_path():
    areas = rn.load_areas()
    assert rn.classify({"title": "Rips: skip a missing file", "files": ["apple/PocketDJ/Services/RipServerService.swift"]}, areas)["area"] == "Rips and burns"
    assert rn.classify({"title": "Scripts: rename the helper", "files": ["apple/PocketDJ/Mix/MixView.swift"]}, areas)["area"] == "Mix"
    assert rn.classify({"title": "Descriptive text", "files": ["apple/PocketDJ/Mix/MixView.swift"]}, areas)["area"] == "Mix"   # "script" is not "rip"
    assert rn.classify({"title": "Fix: a thing", "files": ["apple/PocketDJ/Mix/MixView.swift"]}, areas)["area"] == "Fixes"


def test_merge_title_forms():
    assert rn.merge_title("Merge fix/x: stop the skip", []) == "stop the skip"
    assert rn.merge_title("Merge ipad-ui-triage into main (#59: 2 real iPad bugs)", []) == "2 real iPad bugs"
    assert rn.merge_title("Merge branch 'feat/x'", ["First brought change"]) == "First brought change"


# --------------------------------------------------------------------------- lint and public text

@pytest.mark.parametrize("text", [
    "Works with TestFlight builds", "Tester notes", "Uses the rip-server", "Tailscale tunnel", "Built on the iMac",
    "Ships from the MacBook Air", "Levi asked for this", "See commit 0921c9d4f", "Tracked as #55", "MUST-5 allowlist",
])
def test_lint_catches_internal_words(text):
    assert rn.lint_hits(text), text


@pytest.mark.parametrize("text", ["Now Playing expanded view", "Smart Shuffle for playlists", "Fresh collections"])
def test_lint_passes_customer_copy(text):
    assert not rn.lint_hits(text)


def test_appstore_text_has_no_lint_hits(repo, home_dir):
    _commit(repo, {"apple/PocketDJ/Mix/A.swift": "a\n"}, "Fix: rip-server reconnect on Tailscale (#12)")
    _commit(repo, {"apple/PocketDJ/Mix/B.swift": "b\n"}, "Mix: deck meter for testers, fixture data 0921c9d4f")
    d = rn.gather(repo, "ios", "HEAD", repo.base, "appstore")
    text = rn.build_appstore(d, rn.load_areas())
    assert not rn.lint_hits(text), text


def test_fit_field_scrubs_lint_for_appstore_but_not_for_play_internal():
    text = "Now Playing is smoother.\n- Built for TestFlight testers\n- Fresh collections"
    scrubbed, msgs = rn.fit_field("appstore", text, 4000, "appstore")
    assert not rn.lint_hits(scrubbed)
    assert any("lint" in m for m in msgs)
    play_internal, _ = rn.fit_field("play", "Internal testers can try it.", 500, "play-internal")
    assert play_internal == "Internal testers can try it."
    play_prod, _ = rn.fit_field("play", "Internal testers can try it.", 500, "play-production")
    assert not rn.lint_hits(play_prod)


def test_public_line_drops_fix_prefix():
    assert rn.public_line("Fix: stop the skip on AirPlay (abc1234)") == "Stop the skip on AirPlay"
    assert rn.public_line("Mix: deck meter; more") == "Mix: deck meter"


# --------------------------------------------------------------------------- per-platform bases

def _state():
    return {"schema": 1, "platforms": {
        "ios": {"testflight": {"last_commit": "a" * 40, "build": "1797000000", "date": "2026-12-20T10:00:00-08:00", "channel": "testflight"},
                "appstore": {"last_commit": "e" * 40, "build": "1793000000", "date": "2026-11-03T10:00:00-08:00", "channel": "appstore"}},
        "android": {"play-internal": {"last_commit": "b" * 40, "build": "26123001", "date": "2026-12-21T10:00:00-08:00", "channel": "play-internal"}},
    }}


def test_bases_are_per_platform_and_channel():
    st = _state()
    assert rn.pick_base(st, "ios", "testflight")["last_commit"] == "a" * 40
    assert rn.pick_base(st, "ios", "appstore")["last_commit"] == "e" * 40
    assert rn.pick_base(st, "android", "play-internal")["last_commit"] == "b" * 40
    assert rn.pick_base(st, "android", "play-production") is None
    assert rn.pick_base(st, "macos", "testflight") is None
    assert rn.pick_base({"platforms": {"ios": {"testflight": {"last_commit": "a" * 40, "date": "2026-12-20T10:00:00-08:00"}}}}, "ios", "appstore") is None


def test_record_ship_refuses_a_non_descendant(repo):
    a = _commit(repo, {"apple/PocketDJ/Mix/A.swift": "a\n"}, "A")
    st = {"platforms": {"ios": {"testflight": {"last_commit": a}}}}
    # a commit that is not a descendant of `a`
    _git(repo, "checkout", "-q", "--orphan", "other")
    other = _commit(repo, {"x.txt": "x\n"}, "unrelated")
    with pytest.raises(rn.StateError):
        rn.record_ship(repo, st, "ios", "testflight", {"last_commit": other, "build": "1", "date": "2026-12-30T10:00:00-08:00"})


def test_app_id_is_looked_up_once_and_cached(home_dir, monkeypatch):
    calls = []

    def fake_asc(method, path, body=None):
        calls.append((method, path))
        return {"data": [{"id": "1234567890", "attributes": {"bundleId": rn.BUNDLE_ID}}]}

    monkeypatch.setattr(rn, "asc", fake_asc)
    assert rn.app_id() == "1234567890"
    assert rn.app_id() == "1234567890"
    assert len(calls) == 1 and calls[0][0] == "GET"


# --------------------------------------------------------------------------- trimming

def test_trim_text_keeps_known_gaps_and_final_line():
    lines = ["What's new:", "- Headline one", "", "Mix:"]
    lines += [f"- Mix change {i:02d} with a long sentence about the deck (ref{i:04d})" for i in range(40)]
    lines += ["", "Known gaps / not finished:", "- Cause not yet isolated (abc12345)", "", "Store build"]
    text = "\n".join(lines)
    out = rn.trim_text(text, 900)
    assert rn.nfc_len(out) <= 900
    assert "Known gaps / not finished:" in out
    assert "- Cause not yet isolated (abc12345)" in out
    assert out.splitlines()[-1] == "Store build"
    assert "more changes (full list in CHANGELOG)" in out
    assert out.count("- Mix change") < 40


def test_trim_text_ends_on_a_sentence_boundary_when_no_bullets_fit():
    text = "Known gaps / not finished:\n- " + "word " * 400 + "end.\n\nStore build"
    out = rn.trim_text(text, 300)
    assert rn.nfc_len(out) <= 300
    assert out.endswith("Store build")


def test_trim_play_keeps_whole_sentences():
    text = " ".join(f"Sentence number {i} is here and it is short." for i in range(60))
    out = rn.trim_play(text, 500)
    assert rn.nfc_len(out) <= 500
    assert out.endswith(".")
    assert out.startswith("Sentence number 0")


def test_tf_safe_strips_emoji_and_symbols():
    assert rn.tf_safe("Smart Shuffle 🎵 now") == "Smart Shuffle  now"
    assert rn.tf_safe("plain text — ok") == "plain text — ok"


# --------------------------------------------------------------------------- template text

def test_template_testflight_text_shape(repo, home_dir):
    _commit(repo, {"apple/PocketDJ/Mix/A.swift": "a\n"}, "Mix: deck meter", "Shows the deck level.\n\nTested: iOS unit 231 pass")
    _commit(repo, {"apple/PocketDJ/Mix/B.swift": "b\n"}, "Fix: deck meter clips", "Not yet verified on a device.")
    d = rn.gather(repo, "ios", "HEAD", repo.base, "testflight")
    notes = rn.write_template(d)
    tf = notes["testflight"]
    assert tf.startswith("What's new:")
    assert "Known gaps / not finished:" in tf
    assert "Not yet verified on a device" in tf
    assert tf.splitlines()[-1] == "Store build"
    assert "Heart" not in tf and "🖤" not in tf
    assert "Tested: iOS unit 231 pass" in notes["changelog_md"]


def test_template_tvos_howto_mentions_remote(repo, home_dir):
    _commit(repo, {"apple/PocketDJ/Views/TVRemoteView.swift": "t\n"}, "Apple TV: row layout")
    d = rn.gather(repo, "tvos", "HEAD", repo.base, "testflight")
    assert "Siri Remote" in rn.write_template(d)["testflight"]


# --------------------------------------------------------------------------- changelog, flush, ship

def test_changelog_upsert_is_idempotent():
    block = "## 2026-12-30 · iOS 1.0.6 (1797000000) · TestFlight · aaaa..bbbb\n**Headline** x.\n"
    once = rn.changelog_upsert("# Changelog\n", [block])
    twice = rn.changelog_upsert(once, [block])
    assert once == twice
    assert twice.count("## 2026-12-30") == 1


def test_flush_commits_a_local_branch_and_never_pushes(repo, home_dir, monkeypatch):
    pushes = []
    real_run = rn.run

    def spy_run(cmd, cwd=None, input=None, check=True, env=None):
        if "push" in cmd or "merge" in cmd or (cmd[:2] == ["gh", "pr"]):
            pushes.append(cmd)
        return real_run(cmd, cwd=cwd, input=input, check=check, env=env)

    monkeypatch.setattr(rn, "run", spy_run)
    rec = rn.make_record("ios", "1797000000", "1.0.6", "testflight", "c" * 40, "d" * 40, "**Headline** x.\n", "template")
    rec["date"] = "2026-12-30T10:00:00-08:00"
    rn.queue_pending(rec)
    ns = type("A", (), {"repo": str(repo), "base_ref": "main"})()
    assert rn.cmd_flush(ns) == 0
    branches = _git(repo, "branch", "--list", "release-notes-*")
    assert branches, "a release-notes branch was created"
    branch = branches.strip().lstrip("* ").strip()
    files = _git(repo, "show", "--name-only", "--format=", branch)
    assert "docs/release-state.json" in files and "docs/CHANGELOG.md" in files
    assert pushes == []
    assert (rn.pending_dir() / "done").exists()


def test_ship_always_exits_zero_even_when_notes_fail(repo, home_dir, monkeypatch):
    def boom(*a, **k):
        raise rn.NotesError("gather exploded")

    monkeypatch.setattr(rn, "gather", boom)
    ns = type("A", (), {"repo": str(repo), "platform": "ios", "build": "1797000000", "commit": "HEAD", "since": None,
                        "wait_min": 0, "writer": "template", "version": None})()
    assert rn.cmd_ship(ns) == 0


def test_ship_disabled_by_env(repo, home_dir, monkeypatch):
    monkeypatch.setenv("RELEASE_NOTES", "0")
    ns = type("A", (), {"repo": str(repo), "platform": "ios", "build": "1", "commit": "HEAD", "since": None,
                        "wait_min": 0, "writer": "template", "version": None})()
    assert rn.cmd_ship(ns) == 0


def test_writer_falls_back_to_template_without_a_key(repo, home_dir, monkeypatch):
    monkeypatch.delenv("ANTHROPIC_API_KEY", raising=False)
    monkeypatch.setattr(rn, "api_key", lambda: None)
    _commit(repo, {"apple/PocketDJ/Mix/A.swift": "a\n"}, "Mix: deck meter")
    d = rn.gather(repo, "ios", "HEAD", repo.base, "testflight")
    notes, src = rn.write_notes(d, "auto")
    assert src == "template"
    assert rn.validate_notes(notes)


def test_trim_is_balanced_across_sections():
    lines = ["Mix:"] + [f"- Mix change {i:02d} with a long sentence about the deck (ref{i:04d})" for i in range(30)]
    lines += ["", "Studio:"] + [f"- Studio change {i:02d} with a long sentence about the score (sref{i:04d})" for i in range(6)]
    lines += ["", "Known gaps / not finished:", "- None known.", "", "Store build"]
    out = rn.trim_text("\n".join(lines), 1200)
    assert rn.nfc_len(out) <= 1200
    assert "- Studio change 00" in out, "the smaller section keeps its first bullet"
    assert "- Mix change 00" in out and out.count("- Mix change") < 30


def test_android_titled_change_is_android_only():
    cl = rn.classify({"title": "Android parity 2: design and roadmap",
                      "files": ["apple/PocketDJ/Playback/Shared.swift", "android/app/src/main/java/com/levi/pocketdj/playback/P.kt"]})
    assert cl["platforms"] == ["android"]


def test_tf_safe_writes_playback_symbols_as_words():
    assert rn.tf_safe("remote ▶, Mix ⏭") == "remote play, Mix skip"
