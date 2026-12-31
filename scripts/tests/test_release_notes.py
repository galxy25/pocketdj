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
    assert not rn.lint_hits(play_internal), "Play is linted on every channel now"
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
    assert tf.splitlines()[-1] == "Store build"
    assert "Heart" not in tf and "🖤" not in tf
    assert "Not yet verified" not in tf, "gaps never reach the tester text from the template"
    assert "Known gaps / not finished:" in notes["testflight_full"], "the full template keeps gaps for out/"
    assert "Not yet verified on a device" in notes["testflight_full"]
    assert "Tested: iOS unit 231 pass" in notes["changelog_md"]


def test_template_tvos_howto_mentions_remote(repo, home_dir):
    _commit(repo, {"apple/PocketDJ/Views/TVRemoteView.swift": "t\n"}, "Remote: Apple TV row layout")
    d = rn.gather(repo, "tvos", "HEAD", repo.base, "testflight")
    tf = rn.write_template(d)["testflight"]
    assert "Siri Remote" in tf
    assert tf.count("Siri Remote") == 1, "the Siri Remote hint is said once"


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


# --------------------------------------------------------------------------- review fixes

def _ns(**kw):
    base = {"repo": None, "platform": "ios", "build": None, "commit": "HEAD", "since": None, "wait_min": 0,
            "writer": "template", "version": None, "channel": "testflight", "levi_go": False, "reviewed": None,
            "base_ref": "main", "notes": None, "out": None, "set_testflight": False, "dry_run": False}
    base.update(kw)
    return type("A", (), base)()


def test_template_tester_text_leaks_no_titles_refs_or_gaps(repo, home_dir):
    _commit(repo, {"apple/PocketDJ/Mix/A.swift": "a\n"}, "Mix: secret DEBUG token dump",
            "Not yet verified on a device, see credsync host guard.")
    d = rn.gather(repo, "ios", "HEAD", repo.base, "testflight")
    notes = rn.write_template(d)
    for field in ("testflight", "play"):
        text = notes[field]
        for leak in ("DEBUG", "token", "dump", "credsync", "Not yet verified", d["changes"][0]["ref"], "secret"):
            assert leak not in text, (field, leak)
    assert "Updated areas: Mix" in notes["testflight"]
    assert "Build " in notes["testflight"] or d["build"] is None


def test_model_tester_text_with_internal_words_falls_back_to_fixed_text():
    fixed = "What's new:\n- Updated areas: Mix\n\nStore build"
    out, msgs = rn.fit_field("testflight", "What's new:\n- debug token dump (abc1234)", 4000, "testflight", None, fixed)
    assert out == fixed
    assert any("lint" in m for m in msgs)


@pytest.mark.parametrize("text", [
    "DEBUG token dump", "credsync host guard", "Rip-token 401 stall", "@AppStorage via launch defaults",
    "Works 🎉 now", "see https://example.com/x", "edit Mix/Deck.swift", "aws bucket",
])
def test_lint_catches_review_misses(text):
    assert rn.lint_hits(text), text


def test_tf_safe_strips_variation_selectors_and_joiners():
    assert rn.tf_safe("\u2665\ufe0f ok\u200d") == "favorite ok"


def test_base_uses_environment_only_when_nothing_is_recorded(repo, home_dir, monkeypatch):
    a = _commit(repo, {"apple/PocketDJ/Mix/A.swift": "a\n"}, "Mix: one")
    b = _commit(repo, {"apple/PocketDJ/Mix/B.swift": "b\n"}, "Mix: two")
    c = _commit(repo, {"apple/PocketDJ/Mix/C.swift": "c\n"}, "Mix: three")
    # nothing recorded: RELEASE_NOTES_SINCE is used
    d = rn.gather(repo, "ios", "HEAD", None, "testflight", env_since=a)
    assert d["range"]["base_full"] == a
    # a recorded base wins over the environment variable
    rn.save_state(repo, {"schema": 1, "platforms": {"ios": {"testflight": {
        "last_commit": b, "build": "1797000000", "date": "2026-12-30T10:00:00-08:00", "channel": "testflight"}}}})
    d = rn.gather(repo, "ios", "HEAD", None, "testflight", env_since=a)
    assert d["range"]["base_full"] == b
    # an explicit --since still overrides
    d = rn.gather(repo, "ios", "HEAD", a, "testflight", env_since=b)
    assert d["range"]["base_full"] == a
    assert c


def test_pending_record_that_is_an_ancestor_is_the_base(repo, home_dir):
    a = _commit(repo, {"apple/PocketDJ/Mix/A.swift": "a\n"}, "Mix: one")
    _commit(repo, {"apple/PocketDJ/Mix/B.swift": "b\n"}, "Mix: two")
    rec = rn.make_record("ios", "1797000000", "1.0.6", "testflight", a, None, "", "template")
    rec["date"] = "2026-12-30T10:00:00-08:00"
    rn.queue_pending(rec)
    d = rn.gather(repo, "ios", "HEAD", None, "testflight")
    assert d["range"]["base_full"] == a, "a shipped-but-unflushed record is the base"


def test_find_build_waits_until_valid(home_dir, monkeypatch):
    monkeypatch.setattr(rn, "app_id", lambda: "123")
    monkeypatch.setattr(rn, "sleep", lambda s: None)
    states = iter(["PROCESSING", "VALID"])
    calls = []

    def fake_asc(method, path, body=None):
        calls.append((method, path))
        if method == "GET" and path.startswith("/v1/builds?"):
            return {"data": [{"id": "b1", "attributes": {"processingState": next(states)}}],
                    "included": [{"type": "betaBuildLocalizations", "id": "loc1", "attributes": {"locale": "en-US"}}]}
        if method == "PATCH":
            return {}
        if method == "GET" and "betaBuildLocalizations/loc1" in path:
            return {"data": {"attributes": {"whatsNew": "hi"}}}
        return {}

    monkeypatch.setattr(rn, "asc", fake_asc)
    assert rn.set_whats_new("ios", "1", "hi", wait_min=5) is True
    assert sum(1 for m, _ in calls if m == "PATCH") == 1


@pytest.mark.parametrize("state", ["FAILED", "INVALID"])
def test_find_build_stops_on_failed_and_never_sets_text(home_dir, monkeypatch, state):
    monkeypatch.setattr(rn, "app_id", lambda: "123")
    monkeypatch.setattr(rn, "sleep", lambda s: None)
    calls = []

    def fake_asc(method, path, body=None):
        calls.append((method, path))
        if method == "GET" and path.startswith("/v1/builds?"):
            return {"data": [{"id": "b1", "attributes": {"processingState": state}}]}
        raise AssertionError("no write may follow a failed build")

    monkeypatch.setattr(rn, "asc", fake_asc)
    assert rn.set_whats_new("ios", "1", "hi", wait_min=30) is False
    assert len(calls) == 1, "polling stops at a terminal state"


def test_pending_record_survives_a_what_to_test_failure(repo, home_dir, monkeypatch):
    _commit(repo, {"apple/PocketDJ/Mix/A.swift": "a\n"}, "Mix: deck meter")
    d = rn.gather(repo, "ios", "HEAD", repo.base, "testflight", build="1797000000", version="1.0.6")
    notes = rn.write_template(d)

    def boom(*a, **k):
        raise RuntimeError("asc down")

    monkeypatch.setattr(rn, "set_whats_new", boom)
    r = rn.do_apply("ios", "1797000000", notes, d, rn.out_dir("ios", "1797000000"), True, 0, False, source="template")
    assert r["status"]["set_testflight"] is False
    assert (rn.pending_dir() / "ios-1797000000-testflight.json").exists()


def test_flush_marks_only_applied_done_and_chains_a_second_flush(repo, home_dir):
    a = _commit(repo, {"apple/PocketDJ/Mix/A.swift": "a\n"}, "Mix: one")
    b = _commit(repo, {"apple/PocketDJ/Mix/B.swift": "b\n"}, "Mix: two")
    st = {"schema": 1, "platforms": {"ios": {"testflight": {"last_commit": b, "build": "1797000001", "date": "2026-12-30T10:00:00-08:00", "channel": "testflight"}}}}
    _commit(repo, {"docs/release-state.json": json.dumps(st)}, "state at b")
    c = _commit(repo, {"apple/PocketDJ/Mix/C.swift": "c\n"}, "Mix: three")
    x = rn.make_record("ios", "1797000002", "1.0.6", "testflight", a, None, "", "template")        # older: skipped
    y = rn.make_record("ios", "1797000003", "1.0.6", "testflight", c, None, "", "template")        # newer: applied
    for r, dt_ in ((x, "2026-12-30T10:00:00-08:00"), (y, "2026-12-30T11:00:00-08:00")):
        r["date"] = dt_
        rn.queue_pending(r)
    assert rn.cmd_flush(_ns(base_ref="main", repo=str(repo))) == 0
    pend = sorted(p.name for p in rn.pending_dir().glob("*.json"))
    done = sorted(p.name for p in (rn.pending_dir() / "done").glob("*.json"))
    assert pend == ["ios-1797000002-testflight.json"], "skipped record stays pending"
    assert done == ["ios-1797000003-testflight.json"]
    first = _git(repo, "branch", "--list", "release-notes-*", "--format=%(refname:short)").split()
    assert len(first) == 1
    first_sha = _git(repo, "rev-parse", first[0])

    # a second flush, before the first branch is merged, builds on that branch
    z = rn.make_record("ios", "1797000004", "1.0.6", "testflight", _commit(repo, {"apple/PocketDJ/Mix/D.swift": "d\n"}, "Mix: four"), None, "", "template")
    z["date"] = "2026-12-30T12:00:00-08:00"
    rn.queue_pending(z)
    assert rn.cmd_flush(_ns(base_ref="main", repo=str(repo))) == 0
    branches = _git(repo, "branch", "--list", "release-notes-*", "--format=%(refname:short)").split()
    second = [b_ for b_ in branches if b_ != first[0]]
    assert len(second) == 1
    assert _git(repo, "rev-parse", f"{second[0]}^") == first_sha, "second flush starts from the unmerged branch"
    st2 = json.loads(_git(repo, "show", f"{second[0]}:docs/release-state.json"))
    assert st2["platforms"]["ios"]["testflight"]["build"] == "1797000004"


def test_public_levi_go_needs_a_reviewed_file_and_refuses_internal_words(repo, home_dir, monkeypatch, tmp_path):
    calls = []
    monkeypatch.setattr(rn, "set_appstore_whats_new", lambda p, t: calls.append((p, t)) or True)
    with pytest.raises(rn.NotesError, match="--reviewed"):
        rn.cmd_public(_ns(levi_go=True, platform="ios", reviewed=None))
    bad = tmp_path / "bad.txt"
    bad.write_text("- Works on TestFlight (abc1234)\n")
    with pytest.raises(rn.NotesError, match="internal words"):
        rn.cmd_public(_ns(levi_go=True, platform="ios", reviewed=str(bad)))
    assert calls == [], "nothing is set when the reviewed file fails"
    good = tmp_path / "good.txt"
    good.write_text("Bug fixes and improvements.\n\n- Smoother deck transitions.")
    assert rn.cmd_public(_ns(levi_go=True, platform="ios", reviewed=str(good))) == 0
    assert calls and calls[0][1].startswith("Bug fixes")


def test_base_command_warns_when_nothing_is_recorded(repo, home_dir, monkeypatch, capsys):
    monkeypatch.delenv("RELEASE_NOTES_SINCE", raising=False)
    assert rn.cmd_base(_ns(repo=str(repo), platform="ios", channel="testflight")) == 0
    assert "WARNING" in capsys.readouterr().out
    monkeypatch.setenv("RELEASE_NOTES_SINCE", "a" * 40)
    assert rn.cmd_base(_ns(repo=str(repo), platform="ios", channel="testflight")) == 0
    out = capsys.readouterr().out
    assert "WARNING" not in out and "RELEASE_NOTES_SINCE" in out


def test_anthropic_client_has_a_short_timeout(monkeypatch):
    import types
    seen = {}

    class FakeClient:
        def __init__(self, **kw):
            seen.update(kw)

    fake = types.ModuleType("anthropic")
    fake.Anthropic = FakeClient
    monkeypatch.setitem(sys.modules, "anthropic", fake)
    monkeypatch.setenv("ANTHROPIC_API_KEY", "k-test")
    rn._client()
    assert 0 < seen["timeout"] <= 120


# --------------------------------------------------------------------------- review items a-g

def test_tester_area_ignores_the_fix_rule(repo, home_dir):
    _commit(repo, {"apple/PocketDJ/Playback/Engine.swift": "e\n"}, "Fix: playback stalls after a format change")
    d = rn.gather(repo, "ios", "HEAD", repo.base, "testflight")
    assert d["changes"][0]["area"] == "Fixes"
    assert d["changes"][0]["tester_area"] == "Now Playing and DJ"
    tf = rn.safe_testflight(d, rn.load_areas())
    assert "Updated areas: Now Playing and DJ" in tf and "Fixes" not in tf and "Other" not in tf


def test_tester_text_says_bug_fixes_when_no_area_is_left(repo, home_dir):
    _commit(repo, {"apple/PocketDJ/Unmapped/Thing.swift": "u\n"}, "Fix: something odd")
    d = rn.gather(repo, "ios", "HEAD", repo.base, "testflight")
    tf = rn.safe_testflight(d, rn.load_areas())
    assert "Bug fixes and smaller changes" in tf
    assert "Updated areas" not in tf and "Other" not in tf and "Fixes" not in tf
    assert rn.safe_play(d) == "Bug fixes and smaller changes."


def test_updated_areas_join_with_semicolons(repo, home_dir):
    _commit(repo, {"apple/PocketDJ/CarPlay/A.swift": "a\n"}, "CarPlay: library row")
    _commit(repo, {"apple/PocketDJ/Mix/B.swift": "b\n"}, "Mix: deck meter")
    d = rn.gather(repo, "ios", "HEAD", repo.base, "testflight")
    tf = rn.safe_testflight(d, rn.load_areas())
    line = next(l for l in tf.splitlines() if l.startswith("- Updated areas"))
    assert "; " in line and "CarPlay, widgets and Siri" in line and "Mix" in line


def test_howto_hints_are_filtered_by_platform(repo, home_dir):
    _commit(repo, {"apple/PocketDJ/CarPlay/A.swift": "a\n"}, "CarPlay: library row")
    areas = rn.load_areas()
    ios = rn.howto_lines(rn.gather(repo, "ios", "HEAD", repo.base, "testflight"), areas)
    assert any("CarPlay" in l for l in ios) and any("Widgets" in l for l in ios)
    mac = rn.howto_lines(rn.gather(repo, "macos", "HEAD", repo.base, "testflight"), areas)
    assert not any("CarPlay" in l or "Widgets" in l for l in mac)
    tv = rn.howto_lines(rn.gather(repo, "tvos", "HEAD", repo.base, "testflight"), areas)
    assert not any("CarPlay" in l or "Widgets" in l for l in tv)
    assert not any("Siri" in l and "Shortcuts" in l for l in tv)


def test_android_version_name_comes_from_the_quoted_default(tmp_path):
    g = tmp_path / "android" / "app"
    g.mkdir(parents=True)
    (g / "build.gradle.kts").write_text('        versionName = (project.findProperty("versionName") ?: "1.0.0").toString()\n')
    assert rn.read_version(tmp_path, "android") == "1.0.0"
    (g / "build.gradle.kts").write_text('        versionName = "2.4"\n')
    assert rn.read_version(tmp_path, "android") == "2.4"


def test_missing_base_warning_names_the_record_command(repo, home_dir, monkeypatch, capsys):
    monkeypatch.delenv("RELEASE_NOTES_SINCE", raising=False)
    rn.cmd_base(_ns(repo=str(repo), platform="ios", channel="testflight"))
    out = capsys.readouterr().out
    assert "record --platform ios --build <last shipped build> --commit <sha> --channel testflight" in out
    assert "gather" not in out


def test_same_build_records_are_not_their_own_base(repo, home_dir):
    a = _commit(repo, {"apple/PocketDJ/Mix/A.swift": "a\n"}, "Mix: one")
    b = _commit(repo, {"apple/PocketDJ/Mix/B.swift": "b\n"}, "Mix: two")
    rn.save_state(repo, {"schema": 1, "platforms": {"ios": {"testflight": {
        "last_commit": b, "build": "1797000002", "date": "2026-12-30T10:00:00-08:00", "channel": "testflight"}}}})
    # re-running notes for build 1797000002 diffs from its predecessor, not from itself
    assert rn.find_base(repo, "ios", "testflight", b, build="1797000002") is None
    assert rn.find_base(repo, "ios", "testflight", b, build="1797000003")["last_commit"] == b
    rec = rn.make_record("ios", "1797000002", "1.0.6", "testflight", b, a, "", "template")
    rec["date"] = "2026-12-30T10:00:00-08:00"
    rn.queue_pending(rec)
    assert rn.find_base(repo, "ios", "testflight", b, build="1797000002") is None
    d = rn.gather(repo, "ios", "HEAD", None, "testflight", build="1797000002", env_since=a)
    assert d["range"]["base_full"] == a


def test_flush_warns_when_stacking_and_fresh_starts_from_base(repo, home_dir, capsys):
    a = _commit(repo, {"apple/PocketDJ/Mix/A.swift": "a\n"}, "Mix: one")
    st = {"schema": 1, "platforms": {}}
    _commit(repo, {"docs/release-state.json": json.dumps(st)}, "state")
    r1 = rn.make_record("ios", "1797000010", "1.0.6", "testflight", a, None, "", "template")
    r1["date"] = "2026-12-30T10:00:00-08:00"
    rn.queue_pending(r1)
    assert rn.cmd_flush(_ns(base_ref="main", repo=str(repo))) == 0
    first = _git(repo, "branch", "--list", "release-notes-*", "--format=%(refname:short)").split()[0]
    b = _commit(repo, {"apple/PocketDJ/Mix/B.swift": "b\n"}, "Mix: two")
    r2 = rn.make_record("ios", "1797000011", "1.0.6", "testflight", b, a, "", "template")
    r2["date"] = "2026-12-30T11:00:00-08:00"
    rn.queue_pending(r2)
    capsys.readouterr()
    assert rn.cmd_flush(_ns(base_ref="main", repo=str(repo))) == 0
    out = capsys.readouterr().out
    assert "WARNING" in out and first in out and "git branch -D" in out
    # fresh: starts from main, not from the unmerged branch
    r3 = rn.make_record("ios", "1797000012", "1.0.6", "testflight", _commit(repo, {"apple/PocketDJ/Mix/C.swift": "c\n"}, "Mix: three"), b, "", "template")
    r3["date"] = "2026-12-30T12:00:00-08:00"
    rn.queue_pending(r3)
    before = set(_git(repo, "branch", "--list", "release-notes-*", "--format=%(refname:short)").split())
    assert rn.cmd_flush(_ns(base_ref="main", repo=str(repo), fresh=True)) == 0
    # by difference, not by name: two flushes in one second differ only by a random suffix
    (newest,) = set(_git(repo, "branch", "--list", "release-notes-*", "--format=%(refname:short)").split()) - before
    parent = _git(repo, "rev-parse", f"{newest}^")
    assert parent == _git(repo, "rev-parse", "main")


def test_ship_play_publishes_with_a_relative_out_dir_and_prints_the_record_command(tmp_path):
    import shutil
    root = tmp_path / "root"
    (root / "android" / "scripts").mkdir(parents=True)
    (root / "scripts").mkdir()
    bindir = tmp_path / "bin"
    bindir.mkdir()
    scripts = root / "android" / "scripts"
    shutil.copy(SCRIPTS.parent / "android" / "scripts" / "ship-play.sh", scripts / "ship-play.sh")
    (scripts / "release-aab.sh").write_text('#!/usr/bin/env bash\nmkdir -p "$1"; : > "$1/PocketDJ-1.0.0-7.aab"\n')
    (scripts / "publish-apk.sh").write_text('#!/usr/bin/env bash\necho "PUBLISH $*"\n')
    (root / "scripts" / "release_notes.py").write_text(
        'import sys\nif "play" in sys.argv:\n    print("Play text for the test")\n')
    (bindir / "curl").write_text("#!/usr/bin/env bash\necho '{}'\n")
    for f in [scripts / "ship-play.sh", scripts / "release-aab.sh", scripts / "publish-apk.sh", bindir / "curl"]:
        f.chmod(0o755)
    env = {**os.environ, "PATH": f"{bindir}:{os.environ['PATH']}", "TMPDIR": str(tmp_path), "VERSION_CODE": "7"}
    env.pop("RELEASE_NOTES", None)
    p = subprocess.run(["bash", str(scripts / "ship-play.sh"), "out-rel"], cwd=scripts, env=env,
                       capture_output=True, text=True)
    assert p.returncode == 0, p.stderr
    out_abs = (scripts / "out-rel").resolve()
    publish = [l for l in p.stdout.splitlines() if l.startswith("PUBLISH ")]
    assert len(publish) == 1 and "--notes" not in publish[0], "generated text is never sent to publish"
    assert os.path.realpath(publish[0].split(" ", 1)[1]) == str(out_abs), "publish gets an absolute OUT_DIR"
    assert (out_abs / "play-notes.txt").read_text().strip() == "Play text for the test"
    assert "--build 7 --version 1.0.0" in p.stdout
