"""Tests for scripts/artist_descent.py. Run: python3 -m unittest tests/py/test_artist_descent.py -v

Every test points ARTIST_DESCENT_MASTER / ARTIST_DESCENT_EXPORT / ARTIST_DESCENT_NORM_PY at a temp dir,
so the real ~/.pocketdj and ~/.africanintellect files are never touched.
"""
import contextlib
import fcntl
import importlib.util
import io
import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parents[2] / "scripts" / "artist_descent.py"
_spec = importlib.util.spec_from_file_location("artist_descent", str(SCRIPT))
ad = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(ad)

ENV_KEYS = ("ARTIST_DESCENT_MASTER", "ARTIST_DESCENT_EXPORT", "ARTIST_DESCENT_NORM_PY",
            "ARTIST_DESCENT_ALLOW_FALLBACK_NORM", "ARTIST_DESCENT_COMMIT_AUTHOR", "ARTIST_DESCENT_NO_PUBLISH")


def ent(artist, black=True, basis="web", verified=True, checked="2026-01-01T00:00:00Z", **extra):
    e = {
        "artist": artist,
        "variants": [artist],
        "blackArtist": black,
        "basis": basis,
        "verified": verified,
        "evidence": {"note": "fixture", "checked_at": checked},
        "decided_by": "test",
        "decided_at": checked,
    }
    e.update(extra)
    return e


class Base(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp(prefix="artist-descent-test-"))
        self.master = self.tmp / "data" / "artist-descent.json"
        self.history = self.tmp / "data" / "artist-descent-history.jsonl"
        self.export = self.tmp / "out" / "black-artists.json"
        self._saved = {k: os.environ.get(k) for k in ENV_KEYS}
        os.environ["ARTIST_DESCENT_MASTER"] = str(self.master)
        os.environ["ARTIST_DESCENT_EXPORT"] = str(self.export)
        # the local fallback norm, so tests do not depend on the CTO checkout
        os.environ["ARTIST_DESCENT_NORM_PY"] = str(self.tmp / "no-such-norm.py")
        os.environ["ARTIST_DESCENT_ALLOW_FALLBACK_NORM"] = "1"
        os.environ.pop("ARTIST_DESCENT_COMMIT_AUTHOR", None)
        # never start the real black-credits S3 publish from a test (it is detached and would publish to prod)
        os.environ["ARTIST_DESCENT_NO_PUBLISH"] = "1"

    def tearDown(self):
        for k, v in self._saved.items():
            if v is None:
                os.environ.pop(k, None)
            else:
                os.environ[k] = v
        shutil.rmtree(self.tmp, ignore_errors=True)

    def write_json(self, path, obj):
        p = Path(path)
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_text(json.dumps(obj, ensure_ascii=False), encoding="utf-8")
        return p

    def write_master(self, obj):
        return self.write_json(self.master, obj)

    def artists(self):
        return ad.load_master()["artists"]

    def run_main(self, *argv):
        out, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            rc = ad.main(list(argv))
        return rc, out.getvalue(), err.getvalue()

    @contextlib.contextmanager
    def lock_held(self):
        self.master.parent.mkdir(parents=True, exist_ok=True)
        fh = open(str(self.master) + ".lock", "a+")
        fcntl.flock(fh.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
        try:
            yield
        finally:
            fcntl.flock(fh.fileno(), fcntl.LOCK_UN)
            fh.close()


class NormAndSourceTests(Base):
    def test_norm_examples(self):
        self.assertEqual(ad.norm_fallback("JAŸ-Z"), "jay z")
        self.assertEqual(ad.norm_fallback("Curren$y & Harry Fraud"), "currensy and harry fraud")
        self.assertEqual(ad.norm_fallback("A feat. B"), "a")
        self.assertEqual(ad.norm("JAŸ-Z"), "jay z")
        self.assertEqual(ad.norm_source(), "fallback")

    def test_fallback_refused_for_writes_but_reads_work(self):
        os.environ.pop("ARTIST_DESCENT_ALLOW_FALLBACK_NORM")
        with self.assertRaises(ad.DescentError):
            ad.upsert({"x": ent("X")})
        self.assertFalse(self.master.exists())
        rc, out, _ = self.run_main("upsert", str(self.write_json(self.tmp / "r.json", {"x": ent("X")})))
        self.assertEqual(rc, 2)
        rc, out, _ = self.run_main("resolve", "Stevie Wonder")
        self.assertEqual((rc, out.strip()), (0, "unknown"))

    def test_cto_source_recorded_and_mismatch_refused(self):
        fake = self.tmp / "fake_norm.py"
        fake.write_text("def norm(name):\n    return name.strip().lower()\n", encoding="utf-8")
        os.environ["ARTIST_DESCENT_NORM_PY"] = str(fake)
        ad.upsert({"stevie wonder": ent("Stevie Wonder")})
        self.assertEqual(ad.load_master()["norm_source"], "cto")
        # now run as if the CTO module vanished: fallback keys must not be mixed into a cto master
        os.environ["ARTIST_DESCENT_NORM_PY"] = str(self.tmp / "gone.py")
        with self.assertRaises(ad.DescentError):
            ad.upsert({"x": ent("X")})


class UpsertRuleTests(Base):
    def seed(self, artist):
        return {"artist": artist, "variants": [artist], "blackArtist": "unknown", "basis": "pending",
                "verified": False, "evidence": "", "decided_by": "cao-seed"}

    def test_pending_seed_creates_new_entry(self):
        counts = ad.upsert({"new one": self.seed("New One")})
        self.assertEqual(counts["upserted"], 1)
        self.assertEqual(self.artists()["new one"]["basis"], "pending")

    def test_pending_seed_never_replaces_existing(self):
        ad.upsert({"x": ent("X", verified=False)})           # unverified model/web true
        counts = ad.upsert({"x": self.seed("X")})
        self.assertEqual(counts["skipped_seed"], 1)
        self.assertIs(self.artists()["x"]["blackArtist"], True)
        ad.upsert({"y": self.seed("Y")})
        counts = ad.upsert({"y": self.seed("Y")})            # re-seed: still skipped, no churn
        self.assertEqual(counts["skipped_seed"], 1)

    def test_pending_seed_must_be_unknown_and_unverified(self):
        bad = dict(self.seed("Z"), blackArtist=True)
        with self.assertRaises(ad.DescentError):
            ad.upsert({"z": bad})
        bad = dict(self.seed("Z"), verified=True, evidence={"note": "x"})
        with self.assertRaises(ad.DescentError):
            ad.upsert({"z": bad})

    def test_research_result_replaces_pending_seed(self):
        ad.upsert({"w": self.seed("W")})
        counts = ad.upsert({"w": ent("W")})                  # verified web result
        self.assertEqual(counts["upserted"], 1)
        e = self.artists()["w"]
        self.assertEqual((e["basis"], e["verified"], e["blackArtist"]), ("web", True, True))
        self.assertEqual(e["history"][0]["basis"], "pending")

    def test_forged_manual_rejected(self):
        counts = ad.upsert({"x": ent("X", basis="manual")})
        self.assertEqual(counts["rejected_manual"], 1)
        self.assertEqual(self.artists(), {})
        counts = ad.upsert({"y": ent("Y", basis=" MANUAL ")})
        self.assertEqual(counts["rejected_manual"], 1)
        self.assertNotIn("y", self.artists())

    def test_manual_over_manual_from_set(self):
        ad.set_decision("Some Artist", "true", "first look", do_export=False)
        ad.set_decision("Some Artist", "false", "second look", do_export=False)
        e = self.artists()["some artist"]
        self.assertIs(e["blackArtist"], False)
        self.assertEqual(e["basis"], "manual")
        self.assertEqual(e["history"][0]["basis"], "manual")
        self.assertEqual(e["history"][0]["blackArtist"], True)

    def test_manual_protected_from_web_and_proposal_kept(self):
        ad.set_decision("Some Artist", "true", "checked", do_export=False)
        counts = ad.upsert({"some artist": ent("Some Artist", black=False, basis="web")})
        self.assertEqual(counts["skipped_manual"], 1)
        e = self.artists()["some artist"]
        self.assertIs(e["blackArtist"], True)
        self.assertEqual(len(e["proposals"]), 1)
        self.assertEqual(e["proposals"][0]["blackArtist"], False)

    def test_key_case_collision_rejected(self):
        self.assertEqual(ad.upsert({"JAY-Z": ent("Jay-Z")})["rejected_key"], 1)
        self.assertEqual(self.artists(), {})
        self.assertEqual(ad.upsert({"jay z": ent("Jay-Z")})["upserted"], 1)

    def test_variant_colliding_with_manual_key_rejected(self):
        ad.set_decision("Kanye West", "true", "checked", do_export=False)
        counts = ad.upsert({"ye": ent("Ye", variants=["Kanye West"])})
        self.assertEqual(counts["rejected_key"], 1)
        self.assertNotIn("ye", self.artists())

    def test_stale_checked_at_skipped(self):
        ad.upsert({"x": ent("X", checked="2026-02-01T00:00:00Z")})
        counts = ad.upsert({"x": ent("X", black=False, checked="2026-01-01T00:00:00Z")})
        self.assertEqual(counts["skipped_stale"], 1)
        self.assertIs(self.artists()["x"]["blackArtist"], True)
        counts = ad.upsert({"x": ent("X", black=False, checked="2026-02-01T00:00:00Z")})
        self.assertEqual(counts["upserted"], 1)

    def test_unknown_or_unverified_does_not_downgrade_verified(self):
        ad.upsert({"x": ent("X", black=True, verified=True)})
        counts = ad.upsert({"x": ent("X", black="unknown", verified=False, checked="2026-03-01T00:00:00Z",
                                      evidence="weak")})
        self.assertEqual(counts["proposed"], 1)
        e = self.artists()["x"]
        self.assertIs(e["blackArtist"], True)
        self.assertEqual(len(e["proposals"]), 1)
        counts = ad.upsert({"x": ent("X", black="unknown", verified=True, checked="2026-04-01T00:00:00Z")})
        self.assertEqual(counts["proposed"], 1)
        self.assertIs(self.artists()["x"]["blackArtist"], True)

    def test_carry_over_and_history_dedupe(self):
        ad.upsert({"x": ent("X", verified=False, claims_identity=True, prior_evidence="old",
                            needs_browser=["https://e.x"], evidence="string")})
        snap = {"artist": "X", "basis": "web", "blackArtist": False, "evidence": "ancient"}
        new = {"artist": "X", "variants": ["X"], "blackArtist": True, "basis": "web", "verified": True,
               "evidence": {"url": "https://e.x", "quote": "q", "checked_at": "2026-02-01T00:00:00Z"},
               "history": [snap, snap]}
        counts = ad.upsert({"x": new})
        self.assertEqual(counts["upserted"], 1)
        e = self.artists()["x"]
        self.assertIs(e["claims_identity"], True)  # not mentioned by the new entry: kept
        self.assertEqual(e["prior_evidence"], "old")
        self.assertNotIn("needs_browser", e)  # verified true: dropped
        self.assertEqual(sum(1 for h in e["history"] if h.get("evidence") == "ancient"), 1)

    def test_repeated_proposal_causes_no_write(self):
        ad.upsert({"x": ent("X", black=True, verified=True)})
        ad.upsert({"x": ent("X", black="unknown", verified=False, checked="2026-03-01T00:00:00Z",
                            evidence="weak")})
        before = self.master.read_bytes()
        counts = ad.upsert({"x": ent("X", black="unknown", verified=False, checked="2026-04-01T00:00:00Z",
                                      evidence="weak", decided_by="other", decided_at="2026-04-01T00:00:00Z")})
        self.assertEqual(counts["proposed"], 1)
        self.assertEqual(self.master.read_bytes(), before)
        self.assertEqual(len(self.artists()["x"]["proposals"]), 1)

    def test_proposals_do_not_nest(self):
        ad.upsert({"x": ent("X", black=True, verified=True, proposals=[{"artist": "stale"}])})
        ad.upsert({"x": ent("X", black="unknown", verified=False, checked="2026-03-01T00:00:00Z",
                            evidence="weak", history=[{"artist": "X"}])})
        props = self.artists()["x"]["proposals"]
        self.assertEqual(len(props), 2)
        for p in props:
            self.assertNotIn("proposals", p)
            self.assertNotIn("history", p)

    def test_decided_by_not_part_of_comparison(self):
        ad.upsert({"x": ent("X", decided_by="a")})
        self.assertEqual(ad.upsert({"x": ent("X", decided_by="b")})["unchanged"], 1)

    def test_variants_union_sorted(self):
        ad.upsert({"stevie wonder": ent("Stevie Wonder", variants=["Stevie Wonder"])})
        ad.upsert({"stevie wonder": ent("Stevie Wonder", variants=["STEVIE WONDER", "Stevie  Wonder"],
                                        checked="2026-01-02T00:00:00Z")})
        self.assertEqual(self.artists()["stevie wonder"]["variants"],
                         sorted(["Stevie Wonder", "STEVIE WONDER", "Stevie  Wonder"]))

    def test_validation_rejects_bad_entries(self):
        for bad in (ent("X", black="maybe"), ent("X", verified="yes"), ent("X", verified=True, evidence={}),
                    ent("X", basis="bogus"), ent("", basis="web")):
            with self.assertRaises(ad.DescentError):
                ad.upsert({"x": bad})
        self.assertFalse(self.master.exists())
        rc, _, err = self.run_main("upsert", str(self.write_json(self.tmp / "b.json",
                                                                 {"artists": {"x": ent("X", black="maybe")}})))
        self.assertEqual(rc, 2)

    def test_history_eviction_keeps_manual_and_archives(self):
        snaps = [{"artist": "X", "basis": "web", "blackArtist": True, "evidence": {"checked_at": f"2025-{i:02d}"}}
                 for i in range(1, 21)]
        manual = {"artist": "X", "basis": "manual", "blackArtist": False, "evidence": {"checked_at": "2024-01"}}
        self.write_master({"schema": 2, "artists": {"x": ent("X", checked="2026-01-01T00:00:00Z",
                                                             history=[manual] + snaps)}})
        ad.upsert({"x": ent("X", black=False, checked="2026-06-01T00:00:00Z")})
        e = self.artists()["x"]
        self.assertEqual(len(e["history"]), ad.HISTORY_CAP)
        self.assertTrue(any(h["basis"] == "manual" for h in e["history"]))
        rows = [json.loads(line) for line in self.history.read_text().splitlines()]
        self.assertEqual(len(rows), 2)  # two oldest web snapshots archived, manual never evicted
        self.assertEqual({r["key"] for r in rows}, {"x"})
        self.assertTrue(all(r["snapshot"]["basis"] == "web" for r in rows))

    def test_atomic_write_leaves_no_temp_files(self):
        ad.upsert({"x": ent("X")})
        ad.upsert({"x": ent("X", black=False, checked="2026-05-01T00:00:00Z")})
        names = set(os.listdir(self.master.parent))
        self.assertEqual(names, {"artist-descent.json", "artist-descent.json.lock"})
        self.assertEqual(json.loads(self.master.read_text())["schema"], 2)


class LockAndConcurrencyTests(Base):
    def test_lock_timeout_75_for_every_writer(self):
        cto = self.write_json(self.tmp / "cto.json", {"artists": {"x": ent("X")}})
        results = self.write_json(self.tmp / "r.json", {"artists": {"x": ent("X")}})
        with self.lock_held():
            with self.assertRaises(ad.LockBusy):
                ad.upsert({"x": ent("X")}, lock_timeout=1)
            self.assertEqual(self.run_main("upsert", str(results), "--lock-timeout", "1")[0], 75)
            self.assertEqual(self.run_main("set", "X", "true", "why", "--lock-timeout", "1")[0], 75)
            self.assertEqual(self.run_main("import", str(cto), "--lock-timeout", "1")[0], 75)
            rc, _, err = self.run_main("export", "--lock-timeout", "1")
            self.assertEqual(rc, 75)
            self.assertIn("lock busy", err)
        self.assertFalse(self.master.exists())

    def test_concurrent_upserts_from_two_processes(self):
        procs = []
        for name in ("a", "b"):
            entries = {f"{name}{i}": ent(f"{name.upper()}{i}") for i in range(40)}
            f = self.write_json(self.tmp / f"r-{name}.json", {"artists": entries})
            procs.append(subprocess.Popen([sys.executable, str(SCRIPT), "upsert", str(f)],
                                          env=os.environ.copy(), stdout=subprocess.PIPE,
                                          stderr=subprocess.PIPE, text=True))
        for p in procs:
            out, err = p.communicate(timeout=120)
            self.assertEqual(p.returncode, 0, err)
        master = self.artists()
        self.assertEqual(len(master), 80)
        exported = json.loads(self.export.read_text())["artists"]
        self.assertEqual(set(exported), set(master))
        for k in master:
            self.assertEqual(exported[k], {kk: vv for kk, vv in master[k].items()
                                           if kk not in ("history", "proposals")})


class ExportTests(Base):
    def test_export_strips_history(self):
        ad.upsert({"x": ent("X", evidence={"checked_at": "2026-01-01T00:00:00Z", "n": 1})})
        ad.upsert({"x": ent("X", evidence={"checked_at": "2026-02-01T00:00:00Z", "n": 2})})
        self.assertTrue(self.artists()["x"]["history"])
        ad.export(lock_timeout=5)
        out = json.loads(self.export.read_text())
        self.assertEqual(out["schema"], 2)
        self.assertEqual(out["source"], "pocketdj data/artist-descent.json")
        self.assertNotIn("history", out["artists"]["x"])
        self.assertEqual(out["artists"]["x"]["evidence"]["n"], 2)

    def test_export_through_symlink_destination_allowed(self):
        ad.upsert({"x": ent("X")})
        target = self.tmp / "elsewhere.json"
        target.write_text("{}")
        link = self.tmp / "link.json"
        os.symlink(target, link)
        rc, out, _ = self.run_main("export", "--out", str(link))
        self.assertEqual(rc, 0)
        self.assertIn("x", json.loads(Path(link).read_text())["artists"])

    def test_export_refuses_destination_resolving_to_master(self):
        ad.upsert({"x": ent("X")})
        before = self.master.read_text()
        link = self.tmp / "to-master.json"
        os.symlink(self.master, link)
        with self.assertRaises(ad.DescentError):
            ad.export(str(link))
        rc, _, _ = self.run_main("export", "--out", str(link))
        self.assertEqual(rc, 4)
        self.assertEqual(self.master.read_text(), before)

    def test_export_failure_after_write_exit_4(self):
        os.environ["ARTIST_DESCENT_EXPORT"] = str(self.tmp)  # a directory: the export cannot be written
        rc, out, err = self.run_main("upsert", str(self.write_json(self.tmp / "r.json",
                                                                   {"artists": {"x": ent("X")}})))
        self.assertEqual(rc, 4)
        result = json.loads(out)
        self.assertIn("export_error", result)
        self.assertEqual(result["upserted"], 1)
        self.assertIn("x", self.artists())  # the master write happened before the export failed

    def test_export_strips_proposals(self):
        ad.upsert({"x": ent("X")})
        ad.upsert({"x": ent("X", black="unknown", verified=False, checked="2026-03-01T00:00:00Z",
                            evidence="weak")})
        self.assertEqual(len(self.artists()["x"]["proposals"]), 1)
        ad.export()
        self.assertNotIn("proposals", json.loads(self.export.read_text())["artists"]["x"])

    def test_export_cli_ok(self):
        ad.upsert({"x": ent("X")})
        rc, out, _ = self.run_main("export")
        self.assertEqual(rc, 0)
        self.assertEqual(json.loads(out)["export"], str(self.export))


class ImportDiffTests(Base):
    def setUp(self):
        super().setUp()
        self.cto = self.write_json(self.tmp / "cto.json", {"schema": 1, "artists": {
            "a": ent("A", basis="model", variants=["Zed", "Alpha"], evidence="cto-a", verified=False,
                     decided_at="2026-01-02T00:00:00Z"),
            "b": ent("B", black=False, basis="manual", evidence={"note": "cto-b"}, checked="2026-01-01T00:00:00Z"),
            "c": ent("C", black="unknown", basis="model", evidence="cto-c", verified=False,
                     decided_at="2026-01-05T00:00:00Z"),
            "e": ent("E", basis="model", evidence="cto-e", verified=False, decided_at="2026-03-01T00:00:00Z"),
        }})
        self.overlay = self.write_json(self.tmp / "overlay.json", {"artists": {
            "a": ent("A", black=True, basis="web", verified=True, variants=["Alpha", "a-alt"],
                     checked="2026-02-01T00:00:00Z"),
            "c": ent("C", black=True, basis="web", verified=True, evidence="ov-c", checked="2025-12-31T00:00:00Z"),
            "b": ent("B", black=True, basis="web", verified=True, evidence={"note": "ov-b"}),
            "e": ent("E", black=True, basis="web", verified=True, evidence="ov-e", checked="2026-03-01T00:00:00Z"),
            "d": ent("D", black=True, basis="web", verified=True),
        }})

    def test_import_overlay_semantics(self):
        counts = ad.import_cto(self.cto, self.overlay)
        self.assertEqual(counts["upserted"], 5)
        arts = self.artists()
        self.assertEqual(arts["a"]["basis"], "web")  # newer checked_at replaces
        self.assertEqual(arts["a"]["variants"], ["Alpha", "Zed", "a-alt"])
        self.assertEqual(arts["b"]["basis"], "manual")  # manual from the CTO file is accepted into an empty key
        self.assertEqual(arts["c"]["basis"], "model")  # older checked_at does not replace
        self.assertEqual(arts["e"]["basis"], "web")  # equal checked_at replaces
        self.assertIn("d", arts)
        again = ad.import_cto(self.cto, self.overlay)
        self.assertEqual((again["upserted"], again["unchanged"]), (0, 4))
        self.assertEqual(again["skipped_manual"], 1)  # the existing manual "b" wins over the overlay's web entry

    def test_import_manual_rules(self):
        ad.set_decision("Zed Man", "false", "checked", do_export=False)
        cto = self.write_json(self.tmp / "m.json", {"artists": {
            "zed man": ent("Zed Man", black=True, basis="manual"),
            "web guy": ent("Web Guy", black=True, basis="manual"),
        }})
        counts = ad.import_cto(cto)
        self.assertEqual(counts["skipped_manual"], 1)
        self.assertIs(self.artists()["zed man"]["blackArtist"], False)
        self.assertEqual(self.artists()["web guy"]["basis"], "manual")

    def test_diff_zero_after_import_and_export(self):
        ad.import_cto(self.cto, self.overlay)
        rc, out, _ = self.run_main("diff", str(self.cto), "--overlay", str(self.overlay))
        self.assertEqual(rc, 0)
        res = json.loads(out)
        for side in ("master", "export"):
            self.assertEqual({k: res[side][k] for k in ("missing", "extra", "different")},
                             {"missing": 0, "extra": 0, "different": 0})
            self.assertEqual(res[side]["examples"], {"missing": [], "extra": [], "different": []})

    def test_diff_mismatch_exit_3_with_labeled_examples(self):
        ad.import_cto(self.cto, self.overlay)
        ad.export()
        self.write_json(self.cto, {"artists": {"a": ent("A", black=False, basis="model", verified=False)}})
        rc, out, _ = self.run_main("diff", str(self.cto))
        self.assertEqual(rc, 3)
        res = json.loads(out)
        self.assertEqual(res["master"]["different"], 1)
        self.assertEqual(res["master"]["examples"]["different"], ["a"])
        self.assertEqual(res["master"]["extra"], 4)

    def test_diff_empty_and_missing_exit_2(self):
        self.assertEqual(self.run_main("diff", str(self.cto))[0], 2)  # no master yet: zero artists
        ad.import_cto(self.cto, self.overlay)
        self.assertEqual(self.run_main("import", str(self.cto), "--overlay", str(self.overlay))[0], 0)
        self.assertEqual(self.run_main("diff", str(self.cto), "--overlay", str(self.overlay))[0], 0)
        self.assertEqual(self.run_main("diff", str(self.tmp / "missing.json"))[0], 2)
        empty = self.write_json(self.tmp / "empty.json", {"artists": {}})
        self.assertEqual(self.run_main("diff", str(empty))[0], 2)
        nokey = self.write_json(self.tmp / "nokey.json", {"schema": 1})
        self.assertEqual(self.run_main("diff", str(nokey))[0], 2)
        self.export.unlink()  # export missing
        self.assertEqual(self.run_main("diff", str(self.cto), "--overlay", str(self.overlay))[0], 2)

    def test_import_cli_exit_0_writes_export(self):
        rc, out, _ = self.run_main("import", str(self.cto), "--overlay", str(self.overlay))
        self.assertEqual(rc, 0)
        self.assertEqual(json.loads(out)["upserted"], 5)
        self.assertTrue(self.export.exists())


class ResolveTests(Base):
    def arts(self, *specs):
        out = {}
        for name, black, verified, basis in specs:
            out[ad.norm(name)] = ent(name, black=black, verified=verified, basis=basis)
        return out

    def test_single_artist_cases(self):
        a = self.arts(("Stevie Wonder", True, True, "wikidata"), ("Gamma", False, True, "web"),
                      ("Pending", False, False, "model"))
        self.assertEqual(ad.resolve("Stevie Wonder", a), "black")
        self.assertEqual(ad.resolve("Gamma", a), "not_black")
        self.assertEqual(ad.resolve("Nobody Known", a), "unknown")
        self.assertEqual(ad.resolve("Pending", a), "unknown")
        self.assertEqual(ad.resolve("", a), "unknown")

    def test_collab_only_b_black(self):
        a = self.arts(("Alpha", False, True, "web"), ("Beta", True, True, "web"))
        self.assertEqual(ad.resolve("Alpha & Beta", a), "black")
        self.assertEqual(ad.resolve("Alpha, Beta", a), "black")

    def test_whole_credit_ineligible_but_one_part_black(self):
        a = self.arts(("Alpha & Beta", False, True, "web"), ("Beta", True, True, "web"))
        self.assertEqual(ad.resolve("Alpha & Beta", a), "black")

    def test_feat_bracketed_guest_ignored(self):
        a = self.arts(("A", False, True, "web"), ("B", True, True, "web"), ("C", False, True, "web"))
        self.assertEqual(ad.resolve("A (feat. B) & C", a), "not_black")
        self.assertEqual(ad.resolve("A (feat. B) & B", a), "black")
        self.assertEqual(ad.resolve("A [feat. B]", a), "not_black")

    def test_feat_unbracketed_forms(self):
        a = self.arts(("Gamma", False, True, "web"), ("Stevie Wonder", True, True, "web"))
        self.assertEqual(ad.resolve("Gamma feat.Stevie Wonder", a), "not_black")
        self.assertEqual(ad.resolve("Gamma ft. Stevie Wonder", a), "not_black")
        self.assertEqual(ad.resolve("Gamma featuring Stevie Wonder", a), "not_black")
        self.assertEqual(ad.resolve("Stevie Wonder feat. Gamma", a), "black")

    def test_oxford_comma(self):
        a = self.arts(("Alpha", False, True, "web"), ("Beta", False, True, "web"), ("Gamma", False, True, "web"))
        self.assertEqual(ad.resolve("Alpha, Beta, and Gamma", a), "unknown")  # comma, no whole entry
        a = self.arts(("Alpha", False, True, "web"), ("Beta", True, True, "web"), ("Gamma", False, True, "web"))
        self.assertEqual(ad.resolve("Alpha, Beta, and Gamma", a), "black")

    def test_comma_without_whole_entry_never_not_black(self):
        a = self.arts(("Alpha", False, True, "web"), ("Beta", False, True, "web"))
        self.assertEqual(ad.resolve("Alpha, Beta", a), "unknown")
        self.assertEqual(ad.resolve("Alpha & Beta", a), "not_black")
        b = self.arts(("Alpha", False, True, "web"), ("Beta", True, True, "web"))
        self.assertEqual(ad.resolve("Alpha, Beta", b), "black")

    def test_earth_wind_fire_whole_key(self):
        a = self.arts(("Earth, Wind & Fire", True, True, "web"))
        self.assertEqual(ad.resolve("Earth, Wind & Fire", a), "black")

    def test_kool_and_the_gang_without_whole_entry(self):
        a = self.arts(("Kool and the Gang", True, True, "web"))
        self.assertEqual(ad.resolve("Kool & the Gang", a), "black")
        self.assertEqual(ad.resolve("Kool & the Gang feat. Someone", a), "black")

    def test_x_and_with_separators(self):
        a = self.arts(("Talib Kweli", True, True, "web"), ("Mos Def", False, True, "web"),
                      ("Ice Cube", True, True, "web"), ("I", True, True, "web"))
        self.assertEqual(ad.resolve("Mos Def x Talib Kweli", a), "black")
        self.assertEqual(ad.resolve("Dre with Ice Cube", a), "black")
        self.assertEqual(ad.resolve("Ice x I", a), "unknown")  # one-character side: not split
        self.assertEqual(ad.resolve("Mos Def with I", a), "unknown")  # one-character side: no split

    def test_unmatched_fragment_is_unknown_never_not_black(self):
        a = self.arts(("Alpha", False, True, "web"))
        self.assertEqual(ad.resolve("Alpha & Nobody", a), "unknown")
        self.assertEqual(ad.resolve("Alpha", a), "not_black")

    def test_other_separators(self):
        a = self.arts(("Alpha", False, True, "web"), ("Gamma", False, True, "web"))
        for credit in ("Alpha / Gamma", "Alpha; Gamma", "Alpha vs. Gamma", "Alpha + Gamma", "and Gamma"):
            with self.subTest(credit=credit):
                self.assertEqual(ad.resolve(credit, a), "not_black")


class CommitTests(Base):
    def setUp(self):
        super().setUp()
        self.work = self.tmp / "work"
        self.remote = self.tmp / "remote.git"
        self.master = self.work / "data" / "artist-descent.json"
        self.history = self.work / "data" / "artist-descent-history.jsonl"
        os.environ["ARTIST_DESCENT_MASTER"] = str(self.master)
        os.environ["ARTIST_DESCENT_EXPORT"] = str(self.tmp / "out" / "black-artists.json")
        self.git(None, "init", "-q", "--bare", str(self.remote))
        self.work.mkdir()
        self.git(self.work, "init", "-q")
        self.git(self.work, "config", "user.email", "test@example.com")
        self.git(self.work, "config", "user.name", "Test")
        self.git(self.work, "config", "commit.gpgsign", "false")
        (self.work / "README.md").write_text("x\n")
        self.git(self.work, "add", "README.md")
        self.git(self.work, "commit", "-q", "-m", "init")
        self.git(self.work, "remote", "add", "origin", str(self.remote))
        self.git(self.work, "push", "-q", "-u", "origin", "HEAD")

    def git(self, cwd, *args):
        r = subprocess.run(["git", *args], cwd=str(cwd) if cwd else None, capture_output=True, text=True)
        if r.returncode != 0 and args[0] not in ("pull", "push", "commit"):
            raise AssertionError(r.stderr)
        return r

    def results(self, name="x"):
        return self.write_json(self.tmp / "r.json", {"artists": {name: ent(name.title())}})

    def test_commit_and_push_to_bare_remote(self):
        rc, out, _ = self.run_main("upsert", str(self.results()), "--commit")
        self.assertEqual(rc, 0)
        res = json.loads(out)
        self.assertEqual(res["push"], "ok")
        self.assertTrue(res["commit"])
        log = subprocess.run(["git", "--git-dir", str(self.remote), "log", "--format=%s"],
                             capture_output=True, text=True).stdout
        self.assertIn("Artist descent: upserted=1", log)

    def test_push_failure_warns_exit_5(self):
        self.git(self.work, "remote", "set-url", "origin", str(self.tmp / "nope.git"))
        rc, out, err = self.run_main("upsert", str(self.results()), "--commit")
        self.assertEqual(rc, 5)
        self.assertEqual(json.loads(out)["push"], "failed")
        self.assertIn("push failed", err)
        self.assertTrue(self.master.exists())
        self.assertNotEqual(self.git(self.work, "log", "--format=%s").stdout.strip(), "init")  # committed locally

    def test_author_env_used(self):
        os.environ["ARTIST_DESCENT_COMMIT_AUTHOR"] = "Desc Bot <bot@example.com>"
        rc, out, _ = self.run_main("set", "Some Artist", "true", "why", "--commit")
        self.assertEqual(rc, 0)
        author = self.git(self.work, "log", "-1", "--format=%an").stdout.strip()
        self.assertEqual(author, "Desc Bot")

    def test_commit_subcommand_commits_an_uncommitted_master(self):
        # import/upsert without --commit leaves the master dirty; `commit` (CLI) must pick it up.
        rc, _, _ = self.run_main("upsert", str(self.results()))
        self.assertEqual(rc, 0)
        rc, out, _ = self.run_main("commit")
        self.assertEqual(rc, 0)
        log = subprocess.run(["git", "--git-dir", str(self.remote), "log", "--format=%s"],
                             capture_output=True, text=True).stdout
        self.assertIn("Artist descent", log)

    def test_commit_skipped_outside_a_repo(self):
        plain = self.tmp / "plain"
        os.environ["ARTIST_DESCENT_MASTER"] = str(plain / "data" / "artist-descent.json")
        rc, out, _ = self.run_main("upsert", str(self.results()), "--commit")
        self.assertEqual(rc, 0)
        self.assertEqual(json.loads(out)["commit"], "skipped")


    def test_export_failure_still_commits_master(self):
        os.environ["ARTIST_DESCENT_EXPORT"] = str(self.tmp)  # a directory: the export fails
        rc, out, _ = self.run_main("upsert", str(self.results()), "--commit")
        self.assertEqual(rc, 4)
        res = json.loads(out)
        self.assertIn("export_error", res)
        self.assertNotIn(res["commit"], ("failed", "skipped", "nothing"))
        self.assertIn("Artist descent: upserted=1", self.git(self.work, "log", "--format=%s").stdout)

    def test_rebase_conflict_reconciles_both_sides(self):
        clone = self.tmp / "clone"
        subprocess.run(["git", "clone", "-q", str(self.remote), str(clone)], check=True)
        for k, v in (("user.email", "test@example.com"), ("user.name", "Test"), ("commit.gpgsign", "false")):
            self.git(clone, "config", k, v)
        rc, _, _ = self.run_main("upsert", str(self.results("x")), "--commit")  # A pushes X
        self.assertEqual(rc, 0)
        os.environ["ARTIST_DESCENT_MASTER"] = str(clone / "data" / "artist-descent.json")
        os.environ["ARTIST_DESCENT_EXPORT"] = str(self.tmp / "out2" / "black-artists.json")
        rc, out, err = self.run_main("upsert", str(self.results("y")), "--commit")  # B commits Y unpulled
        self.assertEqual(rc, 0, err)
        self.assertEqual(json.loads(out)["push"], "ok")
        remote_master = json.loads(subprocess.run(
            ["git", "--git-dir", str(self.remote), "show", "HEAD:data/artist-descent.json"],
            capture_output=True, text=True, check=True).stdout)
        self.assertEqual(set(remote_master["artists"]), {"x", "y"})
        exported = json.loads((self.tmp / "out2" / "black-artists.json").read_text())["artists"]
        self.assertEqual(set(exported), {"x", "y"})  # re-exported after the pull changed the master

    def test_git_timeout_counts_as_push_failure(self):
        from unittest import mock
        with mock.patch.object(ad.subprocess, "run",
                               side_effect=ad.subprocess.TimeoutExpired(cmd="git", timeout=20)):
            rc, out, err = ad._git(["push", "-q"], self.work)
        self.assertEqual(rc, 124)
        self.assertIn("timed out", err)

    def test_git_env_is_non_interactive(self):
        env = ad._git_env()
        self.assertEqual(env["GIT_TERMINAL_PROMPT"], "0")
        self.assertIn("BatchMode=yes", env["GIT_SSH_COMMAND"])
        self.assertIn("ConnectTimeout=10", env["GIT_SSH_COMMAND"])

    def test_lock_is_free_after_commit_run(self):
        import fcntl as _f
        rc, _, _ = self.run_main("upsert", str(self.results()), "--commit")
        self.assertEqual(rc, 0)
        fh = open(str(self.master) + ".lock", "a+")
        try:
            _f.flock(fh.fileno(), _f.LOCK_EX | _f.LOCK_NB)  # would raise if git ran while holding the lock
            _f.flock(fh.fileno(), _f.LOCK_UN)
        finally:
            fh.close()


class ExitCodeTests(Base):
    def test_set_import_export_resolve_exit_zero(self):
        self.assertEqual(self.run_main("set", "Some Artist", "unknown", "why")[0], 0)
        cto = self.write_json(self.tmp / "c.json", {"artists": {"x": ent("X")}})
        self.assertEqual(self.run_main("import", str(cto))[0], 0)
        self.assertEqual(self.run_main("export")[0], 0)
        rc, out, _ = self.run_main("resolve", "X")
        self.assertEqual((rc, out.strip()), (0, "black"))

    def test_corrupt_master_exit_2(self):
        self.master.parent.mkdir(parents=True)
        self.master.write_text("{not json")
        rc, _, err = self.run_main("resolve", "X")
        self.assertEqual(rc, 2)
        self.assertIn("corrupt master", err)
        rc, _, err = self.run_main("upsert", str(self.results_file()))
        self.assertEqual(rc, 2)
        self.assertNotIn("Traceback", err)

    def test_schema_3_master_exit_2(self):
        self.write_master({"schema": 3, "artists": {}})
        rc, _, err = self.run_main("set", "Some Artist", "true", "why")
        self.assertEqual(rc, 2)
        self.assertIn("schema", err)

    def results_file(self):
        return self.write_json(self.tmp / "r.json", {"artists": {"x": ent("X")}})


if __name__ == "__main__":
    unittest.main()
