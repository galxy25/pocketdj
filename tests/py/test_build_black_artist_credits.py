"""Tests for scripts/build_black_artist_credits.py. Run: python3 -m unittest tests/py/test_build_black_artist_credits.py -v

Every test works in its own temp dir (master, indexes, output). ARTIST_DESCENT_NORM_PY points at a fake
norm module, so the keys do not depend on the machine's CTO runtime, and ARTIST_DESCENT_MASTER points at
the temp master, so the real ~/.pocketdj master and the repo's public/ files are never read or written.
"""
import importlib.util
import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]
SCRIPTS = REPO / "scripts"
BUILDER = SCRIPTS / "build_black_artist_credits.py"

_tmp_norm = tempfile.TemporaryDirectory()
FAKE_NORM = Path(_tmp_norm.name) / "fake-norm.py"
FAKE_NORM.write_text('def norm(s):\n    return " ".join((s or "").lower().split())\n', encoding="utf-8")
os.environ["ARTIST_DESCENT_NORM_PY"] = str(FAKE_NORM)
os.environ.pop("ARTIST_DESCENT_ALLOW_FALLBACK_NORM", None)
os.environ["ARTIST_DESCENT_NO_PUBLISH"] = "1"  # the writer's detached black-credits publish must never run in tests

_spec = importlib.util.spec_from_file_location("artist_descent", str(SCRIPTS / "artist_descent.py"))
ad = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(ad)


def key(name):
    return ad.norm(name)


def ent(artist, black, verified=True, basis="web"):
    return {"artist": artist, "variants": [artist], "blackArtist": black, "basis": basis,
            "verified": verified, "evidence": {"note": "fixture", "checked_at": "2026-01-01T00:00:00Z"},
            "decided_by": "test", "decided_at": "2026-01-01T00:00:00Z"}


def write_json(path, obj):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(obj, ensure_ascii=False), encoding="utf-8")


def base_artists():
    return {
        key("Jill Scott"): ent("Jill Scott", True),
        key("Kendrick Lamar"): ent("Kendrick Lamar", True, verified=False, basis="manual"),
        key("Taylor Swift"): ent("Taylor Swift", False),
        key("Unverified Soul"): ent("Unverified Soul", True, verified=False, basis="web"),
    }


class BuilderTest(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.root = Path(self._tmp.name)
        self.public = self.root / "public"
        self.out = self.public / "black-artist-credits.json"
        self.master = self.root / "data" / "artist-descent.json"
        self.write_master(base_artists())
        self.indexes = {
            "current-index.json": {"songs": [
                {"artist": "Jill Scott"}, {"artist": "Taylor Swift"}, {"artist": "Nobody Known"},
                {"artist": "A & B"}, {"artist": "Kendrick Lamar"},
            ]},
            "apple-music-index.json": {"songs": [
                {"artist": "Jill Scott"}, {"artist": "Unverified Soul"},
                {"artist": "A & Jill Scott"}, {"artist": "A & Jill Scott"},
            ]},
            "digital-index.json": {"songs": [{"artist": "Kendrick Lamar"}, {"artist": "Taylor Swift"}]},
        }
        self.write_indexes(self.indexes)

    def tearDown(self):
        self._tmp.cleanup()

    def write_master(self, artists, norm_source="cto"):
        write_json(self.master, {"schema": 2, "updated_at": None, "norm_source": norm_source, "artists": artists})

    def write_indexes(self, indexes):
        for name, doc in indexes.items():
            write_json(self.public / name, doc)

    def run_builder(self, *extra, env=None):
        """env: {name: value}; a None value removes the variable."""
        full = {**os.environ, "ARTIST_DESCENT_MASTER": str(self.master)}
        for k, v in (env or {}).items():
            if v is None:
                full.pop(k, None)
            else:
                full[k] = v
        cmd = [sys.executable, str(BUILDER), "--out", str(self.out), "--public-dir", str(self.public), *extra]
        return subprocess.run(cmd, capture_output=True, text=True, env=full, timeout=120)

    def credits(self):
        return json.loads(self.out.read_text(encoding="utf-8"))["credits"]

    # ---- content rules ------------------------------------------------------------------------

    def test_collab_credit_with_only_a_black_lead_is_included(self):
        r = self.run_builder()
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn("A & Jill Scott", self.credits())

    def test_unknown_credit_is_excluded(self):
        self.assertEqual(self.run_builder().returncode, 0)
        self.assertNotIn("Nobody Known", self.credits())
        self.assertNotIn("A & B", self.credits())
        self.assertNotIn("Unverified Soul", self.credits())  # black but unverified: candidate only

    def test_not_black_credit_is_excluded(self):
        self.assertEqual(self.run_builder().returncode, 0)
        self.assertNotIn("Taylor Swift", self.credits())

    def test_credits_are_deduped_and_sorted_with_counts(self):
        r = self.run_builder()
        self.assertEqual(r.returncode, 0, r.stderr)
        creds = self.credits()
        self.assertEqual(creds, sorted(set(creds)))
        self.assertEqual(creds, ["A & Jill Scott", "Jill Scott", "Kendrick Lamar"])
        counts = json.loads(r.stdout)
        self.assertEqual(counts["credits"], 3)
        self.assertEqual(counts["distinct_credits_scanned"], 7)
        self.assertEqual(counts["by_index"]["digital-index.json"], 1)

    def test_output_holds_only_black_positives(self):
        self.assertEqual(self.run_builder().returncode, 0)
        doc = json.loads(self.out.read_text(encoding="utf-8"))
        self.assertEqual(set(doc), {"schema", "generatedAt", "source", "rule", "credits"})
        self.assertEqual(doc["schema"], 1)
        self.assertEqual(doc["source"], "data/artist-descent.json")
        raw = self.out.read_text(encoding="utf-8")
        for forbidden in ("not_black", "unknown", "Taylor Swift", "Nobody Known"):
            self.assertNotIn(forbidden, raw)
        artists = ad.load_master(str(self.master))["artists"]
        for c in doc["credits"]:
            self.assertEqual(ad.resolve(c, artists), "black", c)

    # ---- idempotence and removal guard ---------------------------------------------------------

    def test_unchanged_run_does_not_rewrite(self):
        self.assertEqual(self.run_builder().returncode, 0)
        first = json.loads(self.out.read_text(encoding="utf-8"))
        old = 1_600_000_000
        os.utime(self.out, (old, old))
        r = self.run_builder()
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(int(os.stat(self.out).st_mtime), old)
        self.assertEqual(json.loads(self.out.read_text(encoding="utf-8"))["generatedAt"], first["generatedAt"])

    def drop_kendrick_from_indexes(self):
        for name in ("current-index.json", "digital-index.json"):
            songs = [s for s in json.loads((self.public / name).read_text())["songs"]
                     if s["artist"] != "Kendrick Lamar"]
            write_json(self.public / name, {"songs": songs})

    def reverse_kendrick_decision(self, when="2099-01-01T00:00:00Z"):
        """A real decision reversal after the published file was generated: the entry is re-checked later."""
        artists = base_artists()
        e = artists[key("Kendrick Lamar")]
        e["blackArtist"] = False
        e["decided_at"] = when
        e["evidence"] = {"note": "reversed", "method": "manual", "checked_at": when}
        self.write_master(artists)

    def test_decision_explained_removal_is_written(self):
        self.assertEqual(self.run_builder().returncode, 0)
        self.drop_kendrick_from_indexes()
        self.reverse_kendrick_decision()
        old = 1_600_000_000
        os.utime(self.out, (old, old))
        r = self.run_builder()
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertGreater(int(os.stat(self.out).st_mtime), old)
        self.assertNotIn("Kendrick Lamar", self.credits())

    def test_removed_song_with_no_remaining_credit_still_publishes(self):
        # Kendrick Lamar's only song was removed from the catalog: no longer in the fresh indexes, so explained.
        self.assertEqual(self.run_builder().returncode, 0)
        self.drop_kendrick_from_indexes()
        r = self.run_builder()
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertNotIn("Kendrick Lamar", self.credits())

    def test_retagged_song_still_publishes(self):
        # A song was retagged from "Jill Scott" to another artist: the credit is gone from the indexes.
        self.assertEqual(self.run_builder().returncode, 0)
        write_json(self.public / "apple-music-index.json", {"songs": [
            {"artist": "Unverified Soul"}, {"artist": "A & Jill Scott"}]})
        write_json(self.public / "current-index.json", {"songs": [
            {"artist": "Taylor Swift"}, {"artist": "Kendrick Lamar"}, {"artist": "A & B"}]})
        r = self.run_builder()
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertNotIn("Jill Scott", self.credits())

    def test_small_unexplained_removal_is_tolerated_and_logged(self):
        # A removal the rules cannot explain (credit still present, master still black) is tolerated up to the cap.
        live = ["Jill Scott", "Kendrick Lamar"]
        out = self.root / "tolerated.json"
        r = self.run_publish_with_unexplained(["Kendrick Lamar"], out, live)
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(r.stdout.strip(), "wrote")
        self.assertIn("unexplained removal (tolerated): 'Kendrick Lamar'", r.stderr)

    def run_publish_with_unexplained(self, names, out, live):
        """Run the module's publish() in a child process with a live file, a builder list that drops `names`
        (which are still present in the indexes and still black in the master)."""
        code = f"""
import importlib.util, json, sys
spec = importlib.util.spec_from_file_location("b", {str(BUILDER)!r})
b = importlib.util.module_from_spec(spec); spec.loader.exec_module(b)
artists = b.ad.load_master({str(self.master)!r})["artists"]
live = {live!r}
json.dump({{"schema": 1, "generatedAt": "2026-01-01T00:00:00Z", "source": b.SOURCE, "rule": b.RULE,
           "credits": live}}, open({str(out)!r}, "w"))
new = [c for c in live if c not in {names!r}]
present = set(live)
print(b.publish({str(out)!r}, new, artists=artists, present=present))
"""
        return subprocess.run([sys.executable, "-c", code], capture_output=True, text=True, timeout=120,
                              env={**os.environ, "ARTIST_DESCENT_NORM_PY": str(FAKE_NORM)})

    def test_removals_above_the_cap_are_refused(self):
        # 26 black credits that are still present and still black, dropped by a (buggy) list: 26 > max(25, 1%).
        names = [f"Artist {i:02d}" for i in range(26)]
        artists = base_artists()
        for n in names:
            artists[key(n)] = ent(n, True)
        self.write_master(artists)
        out = self.root / "cap.json"
        r = self.run_publish_with_unexplained(names, out, names)
        self.assertNotEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn("above the cap of 25", r.stderr)
        # the helper writes the live file before publish() runs; a refusal must leave it exactly as it was
        self.assertEqual(json.loads(out.read_text(encoding="utf-8"))["credits"], names)

    def test_removals_at_the_cap_are_tolerated(self):
        names = [f"Artist {i:02d}" for i in range(25)]
        artists = base_artists()
        for n in names:
            artists[key(n)] = ent(n, True)
        self.write_master(artists)
        r = self.run_publish_with_unexplained(names, self.root / "cap25.json", names)
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(r.stdout.strip(), "wrote")

    def test_allow_removals_writes_an_unexplained_drop(self):
        self.assertEqual(self.run_builder().returncode, 0)
        self.drop_kendrick_from_indexes()
        r = self.run_builder("--allow-removals")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertNotIn("Kendrick Lamar", self.credits())

    def test_old_black_to_not_black_reversal_still_publishes(self):
        # The evidence date is older than the published file, but the master now says not black: explained.
        self.assertEqual(self.run_builder().returncode, 0)
        self.reverse_kendrick_decision(when="2000-01-01T00:00:00Z")
        r = self.run_builder()
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertNotIn("Kendrick Lamar", self.credits())

    # ---- no partial or empty publish ----------------------------------------------------------

    def test_missing_index_refuses_and_writes_nothing(self):
        (self.public / "digital-index.json").unlink()
        r = self.run_builder()
        self.assertEqual(r.returncode, 2, r.stderr)
        self.assertIn("missing index", r.stderr)
        self.assertFalse(self.out.exists())

    def test_truncated_index_refuses_and_writes_nothing(self):
        (self.public / "current-index.json").write_text('{"songs": [{"artist": "Jill Sc', encoding="utf-8")
        r = self.run_builder()
        self.assertEqual(r.returncode, 2, r.stderr)
        self.assertIn("unreadable index", r.stderr)
        self.assertFalse(self.out.exists())

    def test_empty_songs_index_refuses_and_writes_nothing(self):
        write_json(self.public / "apple-music-index.json", {"songs": []})
        r = self.run_builder()
        self.assertEqual(r.returncode, 2, r.stderr)
        self.assertIn("no non-empty songs", r.stderr)
        self.assertFalse(self.out.exists())

    def test_master_with_no_eligible_entries_refuses(self):
        self.write_master({key("Taylor Swift"): ent("Taylor Swift", False),
                           key("Unverified Soul"): ent("Unverified Soul", True, verified=False, basis="web")})
        r = self.run_builder()
        self.assertEqual(r.returncode, 2, r.stderr)
        self.assertIn("no eligible entries", r.stderr)
        self.assertFalse(self.out.exists())

    def test_empty_credit_list_refuses(self):
        # An eligible entry exists, but no catalog artist resolves to it.
        self.write_master({key("Ghost Artist"): ent("Ghost Artist", True)})
        r = self.run_builder()
        self.assertEqual(r.returncode, 2, r.stderr)
        self.assertIn("came out empty", r.stderr)
        self.assertFalse(self.out.exists())

    def test_atomic_write_leaves_no_temp_files(self):
        self.assertEqual(self.run_builder().returncode, 0)
        leftovers = [p.name for p in self.public.iterdir() if p.name.endswith(".tmp")]
        self.assertEqual(leftovers, [])

    # ---- norm guard ---------------------------------------------------------------------------

    def test_fallback_norm_is_refused_without_override(self):
        r = self.run_builder(env={"ARTIST_DESCENT_NORM_PY": str(self.root / "no-such-norm.py")})
        self.assertEqual(r.returncode, 2, r.stderr)
        self.assertIn("fallback", r.stderr)
        self.assertFalse(self.out.exists())

    def test_fallback_norm_passes_with_override(self):
        r = self.run_builder(env={"ARTIST_DESCENT_NORM_PY": str(self.root / "no-such-norm.py"),
                                  "ARTIST_DESCENT_ALLOW_FALLBACK_NORM": "1"})
        self.assertEqual(r.returncode, 0, r.stderr)

    def test_master_norm_source_mismatch_is_refused(self):
        self.write_master(base_artists(), norm_source="fallback")
        r = self.run_builder()
        self.assertEqual(r.returncode, 2, r.stderr)
        self.assertIn("does not match", r.stderr)
        self.assertFalse(self.out.exists())

    # ---- check and missing master -------------------------------------------------------------

    def test_check_mode_prints_counts_and_writes_nothing(self):
        r = self.run_builder("--check")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertFalse(self.out.exists())
        self.assertEqual(set(json.loads(r.stdout)), {"credits", "distinct_credits_scanned", "by_index"})

    def test_missing_master_fails_without_writing(self):
        r = self.run_builder(env={"ARTIST_DESCENT_MASTER": str(self.root / "nope.json")})
        self.assertEqual(r.returncode, 2)
        self.assertFalse(self.out.exists())


if __name__ == "__main__":
    unittest.main()
