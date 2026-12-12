"""Tests for scripts/build_black_artist_credits.py. Run: python3 -m unittest tests/py/test_build_black_artist_credits.py -v

Every test works in its own temp dir (master, indexes, output) and points ARTIST_DESCENT_MASTER there,
so the real ~/.pocketdj master and the repo's public/ files are never read or written.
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

_spec = importlib.util.spec_from_file_location("artist_descent", str(SCRIPTS / "artist_descent.py"))
ad = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(ad)


def ent(black, verified=True, basis="web"):
    return {"artist": "fixture", "variants": ["fixture"], "blackArtist": black, "basis": basis,
            "verified": verified, "evidence": {"note": "fixture", "checked_at": "2026-01-01T00:00:00Z"},
            "decided_by": "test", "decided_at": "2026-01-01T00:00:00Z"}


def write_json(path, obj):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(obj, ensure_ascii=False), encoding="utf-8")


class BuilderTest(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.root = Path(self._tmp.name)
        self.public = self.root / "public"
        self.out = self.public / "black-artist-credits.json"
        self.master = self.root / "data" / "artist-descent.json"
        # Master: Jill Scott black + verified; Kendrick Lamar black + manual (no verify flag);
        # Taylor Swift decided not black + verified; Unverified Soul black but unverified (not eligible).
        artists = {
            ad.norm("Jill Scott"): {**ent(True), "artist": "Jill Scott"},
            ad.norm("Kendrick Lamar"): {**ent(True, verified=False, basis="manual"), "artist": "Kendrick Lamar"},
            ad.norm("Taylor Swift"): {**ent(False), "artist": "Taylor Swift"},
            ad.norm("Unverified Soul"): {**ent(True, verified=False, basis="web"), "artist": "Unverified Soul"},
        }
        write_json(self.master, {"schema": 2, "updated_at": None, "norm_source": "cto", "artists": artists})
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
        for name, doc in self.indexes.items():
            write_json(self.public / name, doc)

    def tearDown(self):
        self._tmp.cleanup()

    def run_builder(self, *extra):
        env = {**os.environ, "ARTIST_DESCENT_MASTER": str(self.master)}
        cmd = [sys.executable, str(BUILDER), "--out", str(self.out), "--public-dir", str(self.public), *extra]
        return subprocess.run(cmd, capture_output=True, text=True, env=env, timeout=120)

    def credits(self):
        return json.loads(self.out.read_text(encoding="utf-8"))["credits"]

    def test_collab_credit_with_only_a_black_lead_is_included(self):
        # "A & Jill Scott": A is unknown, Jill Scott is eligible-black, so the credit is black.
        r = self.run_builder()
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn("A & Jill Scott", self.credits())

    def test_unknown_credit_is_excluded(self):
        self.run_builder()
        self.assertNotIn("Nobody Known", self.credits())
        self.assertNotIn("A & B", self.credits())
        self.assertNotIn("Unverified Soul", self.credits())  # black but unverified: candidate only

    def test_not_black_credit_is_excluded(self):
        self.run_builder()
        self.assertNotIn("Taylor Swift", self.credits())

    def test_manual_black_and_collab_strings_are_deduped_and_sorted(self):
        r = self.run_builder()
        self.assertEqual(r.returncode, 0, r.stderr)
        creds = self.credits()
        self.assertEqual(creds, sorted(set(creds)))
        self.assertEqual(creds, ["A & Jill Scott", "Jill Scott", "Kendrick Lamar"])
        counts = json.loads(r.stdout)
        self.assertEqual(counts["credits"], 3)
        self.assertEqual(counts["distinct_credits_scanned"], 7)  # distinct raw strings across all three indexes
        self.assertEqual(counts["by_index"]["digital-index.json"], 1)

    def test_unchanged_run_does_not_rewrite(self):
        self.assertEqual(self.run_builder().returncode, 0)
        first = json.loads(self.out.read_text(encoding="utf-8"))
        # Age the file so a rewrite would be visible in its mtime as well as in generatedAt.
        old = 1_600_000_000
        os.utime(self.out, (old, old))
        r = self.run_builder()
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(int(os.stat(self.out).st_mtime), old)
        self.assertEqual(json.loads(self.out.read_text(encoding="utf-8"))["generatedAt"], first["generatedAt"])

    def test_changed_credits_do_rewrite(self):
        self.assertEqual(self.run_builder().returncode, 0)
        # Kendrick Lamar leaves every index, so the credit set shrinks and the file must be rewritten.
        for name in ("current-index.json", "digital-index.json"):
            songs = [s for s in json.loads((self.public / name).read_text())["songs"]
                     if s["artist"] != "Kendrick Lamar"]
            write_json(self.public / name, {"songs": songs})
        old = 1_600_000_000
        os.utime(self.out, (old, old))
        self.assertEqual(self.run_builder().returncode, 0)
        self.assertGreater(int(os.stat(self.out).st_mtime), old)
        self.assertNotIn("Kendrick Lamar", self.credits())

    def test_output_holds_only_black_positives(self):
        self.assertEqual(self.run_builder().returncode, 0)
        doc = json.loads(self.out.read_text(encoding="utf-8"))
        self.assertEqual(set(doc), {"schema", "generatedAt", "source", "rule", "credits"})
        self.assertEqual(doc["schema"], 1)
        self.assertEqual(doc["source"], "data/artist-descent.json")
        raw = self.out.read_text(encoding="utf-8")
        for forbidden in ("not_black", "not_black_credits", "unknown", "Taylor Swift", "Nobody Known"):
            self.assertNotIn(forbidden, raw)
        for c in doc["credits"]:
            self.assertEqual(ad.resolve(c, json.loads(self.master.read_text())["artists"]), "black", c)

    def test_check_mode_prints_counts_and_writes_nothing(self):
        r = self.run_builder("--check")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertFalse(self.out.exists())
        self.assertEqual(set(json.loads(r.stdout)), {"credits", "distinct_credits_scanned", "by_index"})

    def test_missing_master_fails_without_writing(self):
        env = {**os.environ, "ARTIST_DESCENT_MASTER": str(self.root / "nope.json")}
        r = subprocess.run([sys.executable, str(BUILDER), "--out", str(self.out), "--public-dir", str(self.public)],
                           capture_output=True, text=True, env=env, timeout=120)
        self.assertEqual(r.returncode, 2)
        self.assertFalse(self.out.exists())


if __name__ == "__main__":
    unittest.main()
