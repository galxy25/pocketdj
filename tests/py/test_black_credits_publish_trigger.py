"""artist_descent.py fires the black-credits publish after a real commit + push, on every writer path.

The publish itself is replaced by a recorder (subprocess.Popen is patched), so nothing is started or uploaded.
Run: python3 -m unittest tests/py/test_black_credits_publish_trigger.py -v"""
import importlib.util
import io
import os
import sys
import tempfile
import unittest
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path
from unittest import mock

SCRIPTS = Path(__file__).resolve().parents[2] / "scripts"
_saved_env = os.environ.get("ARTIST_DESCENT_NO_PUBLISH")
os.environ["ARTIST_DESCENT_NO_PUBLISH"] = "1"  # module import only; each test lifts it
_spec = importlib.util.spec_from_file_location("artist_descent", str(SCRIPTS / "artist_descent.py"))
ad = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(ad)


class PublishTriggerTest(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.results = Path(self._tmp.name) / "results.json"
        self.results.write_text("{}", encoding="utf-8")
        self.cto = Path(self._tmp.name) / "cto.json"
        self.cto.write_text("{}", encoding="utf-8")
        self.env = mock.patch.dict(os.environ, {"ARTIST_DESCENT_NO_PUBLISH": ""})
        self.env.start()
        self.popen = mock.patch.object(ad.subprocess, "Popen").start()
        mock.patch.object(ad, "BLACK_CREDITS_PUBLISH", SCRIPTS / "publish_black_artist_credits.sh").start()
        mock.patch.object(ad, "_load_results", lambda p: {}).start()

    def tearDown(self):
        mock.patch.stopall()
        self.env.stop()
        self._tmp.cleanup()

    def run_main(self, argv):
        out, err = io.StringIO(), io.StringIO()
        with redirect_stdout(out), redirect_stderr(err):
            return ad.main(argv)

    def test_detached_publish_starts_after_a_pushed_commit(self):
        ad._publish_black_credits_detached({"commit": "abc123", "push": "ok"})
        self.assertEqual(self.popen.call_count, 1)
        argv = self.popen.call_args[0][0]
        self.assertEqual(argv[0], "/bin/bash")
        self.assertTrue(argv[1].endswith("publish_black_artist_credits.sh"))
        self.assertIn("--master", argv)

    def test_no_publish_without_a_real_pushed_commit(self):
        for res in ({"commit": "nothing", "push": "skipped"}, {"commit": "failed", "push": "skipped"},
                    {"commit": "abc", "push": "failed"}, {"push": "ok"}):
            ad._publish_black_credits_detached(res)
        self.assertEqual(self.popen.call_count, 0)

    def test_opt_out_env_suppresses_the_trigger(self):
        with mock.patch.dict(os.environ, {"ARTIST_DESCENT_NO_PUBLISH": "1"}):
            ad._publish_black_credits_detached({"commit": "abc", "push": "ok"})
        self.assertEqual(self.popen.call_count, 0)

    def test_import_commit_triggers_the_publish(self):
        with mock.patch.object(ad, "import_cto", return_value={"commit": "abc", "push": "ok"}):
            self.assertEqual(self.run_main(["import", str(self.cto), "--commit"]), ad.EXIT_OK)
        self.assertEqual(self.popen.call_count, 1)

    def test_set_commit_triggers_the_publish(self):
        # the `set` command (a manual decision) must fire the publish after its commit + push
        with mock.patch.object(ad, "set_decision", return_value={"commit": "abc", "push": "ok"}) as sd:
            self.assertEqual(self.run_main(["set", "Jill Scott", "true", "checked", "--commit"]), ad.EXIT_OK)
        self.assertEqual(sd.call_count, 1)
        self.assertEqual(self.popen.call_count, 1)

    def test_set_without_commit_does_not_trigger(self):
        with mock.patch.object(ad, "set_decision", return_value={"commit": None, "push": None}):
            self.run_main(["set", "Jill Scott", "true", "checked"])
        self.assertEqual(self.popen.call_count, 0)

    def test_set_with_a_refused_push_does_not_trigger(self):
        with mock.patch.object(ad, "set_decision", return_value={"commit": "abc", "push": "failed"}):
            self.run_main(["set", "Jill Scott", "true", "checked", "--commit"])
        self.assertEqual(self.popen.call_count, 0)

    def test_import_without_commit_does_not_trigger(self):
        with mock.patch.object(ad, "import_cto", return_value={"commit": None, "push": None}):
            self.run_main(["import", str(self.cto)])
        self.assertEqual(self.popen.call_count, 0)

    def test_export_failure_after_a_pushed_commit_still_triggers_the_publish(self):
        failed = ad.ExportFailed({"commit": "abc", "push": "ok"}, "export boom")
        with mock.patch.object(ad, "_transact", side_effect=failed):
            rc = self.run_main(["upsert", str(self.results), "--commit"])
        self.assertEqual(rc, ad.EXIT_EXPORT)
        self.assertEqual(self.popen.call_count, 1)

    def test_export_failure_without_a_commit_does_not_trigger(self):
        failed = ad.ExportFailed({"commit": None}, "export boom")
        with mock.patch.object(ad, "_transact", side_effect=failed):
            self.run_main(["upsert", str(self.results)])
        self.assertEqual(self.popen.call_count, 0)


if __name__ == "__main__":
    unittest.main()
