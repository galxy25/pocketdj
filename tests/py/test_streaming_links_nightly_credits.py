"""streaming-links-nightly.sh always runs the black-credits publish, and fails the run when it fails.

Run: python3 -m unittest tests/py/test_streaming_links_nightly_credits.py -v

A temp repo with a local bare origin holds copies of the scripts. The node stages are a no-op fake (so nothing is
resolved or folded), and a fake `aws` keeps the live object in a local file. Nothing touches S3 or CloudFront.
"""
import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]
SCRIPTS = REPO / "scripts"

FAKE_AWS = """#!/bin/sh
echo "aws $*" >> "$FAKE_LOG"
case "$1" in
  sts) echo 000000000000; exit 0 ;;
  cloudfront) exit 0 ;;
  s3)
    if [ "$2" = cp ]; then
      case "$3" in
        s3://*)
          if [ -f "$FAKE_LIVE" ]; then cp "$FAKE_LIVE" "$4"; exit 0; fi
          echo "An error occurred (NoSuchKey)" >&2; exit 1 ;;
        *)
          if [ -n "$FAKE_UPLOAD_FAIL" ]; then echo "AccessDenied" >&2; exit 1; fi
          cp "$3" "$FAKE_LIVE"; exit 0 ;;
      esac
    fi ;;
esac
exit 0
"""

# node is used for the resolve/fold stages and for the change-detection hash. Default: a no-op, so both hashes match.
# With FAKE_CHANGE_FILES set, the fold stage appends a byte to each listed file (a real change), so its hash then
# differs from HEAD's copy. FAKE_STAGE3_FAIL makes the fold stage exit 1 (an unexpected stage failure).
FAKE_NODE = """#!/bin/sh
case "$1" in
  -e)
    # change-detection hash: the file's bytes (the real script hashes normalized JSON; bytes are enough here)
    cksum < "$3"
    exit 0 ;;
esac
case "$1" in
  *fold-streaming-links.mjs*)
    if [ -n "$FAKE_STAGE3_FAIL" ]; then echo "fold broke" >&2; exit 1; fi
    # FAKE_CHANGE_FILES: colon-separated paths to change (a trailing space keeps each file valid JSON)
    for f in $(echo "$FAKE_CHANGE_FILES" | tr ':' ' '); do printf ' ' >> "$f"; done ;;
esac
exit 0
"""

# python3 for the nightly's own stages. It fails ONLY the stage 1b credits build; everything else runs the real
# python (REAL_PY). The publish script is pinned to the real python via POCKETDJ_PYTHON, so it is not affected.
FAKE_PY3_BUILD_FAILS = """#!/bin/sh
case "$*" in
  *build_black_artist_credits.py*) echo "build broke" >&2; exit 1 ;;
  *) exec "$REAL_PY" "$@" ;;
esac
"""


class NightlyCreditsTest(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        root = Path(self._tmp.name)
        self.root = root
        self.work = root / "work"
        self.origin = root / "origin.git"
        self.bin = root / "bin"
        self.bin.mkdir()
        self.live = root / "live.json"
        self.master = root / "master.json"
        self.fake_norm = root / "fake-norm.py"
        self.fake_norm.write_text('def norm(s):\n    return " ".join((s or "").lower().split())\n', encoding="utf-8")
        self.master.write_text(json.dumps({"schema": 2, "updated_at": None, "norm_source": "cto", "artists": {
            "jill scott": {"artist": "Jill Scott", "variants": ["Jill Scott"], "blackArtist": True, "basis": "web",
                           "verified": True, "evidence": {"note": "fixture", "checked_at": "2026-01-01T00:00:00Z"},
                           "decided_by": "test", "decided_at": "2026-01-01T00:00:00Z"}}}), encoding="utf-8")
        (self.bin / "aws").write_text(FAKE_AWS, encoding="utf-8")
        (self.bin / "aws").chmod(0o755)
        (self.bin / "node").write_text(FAKE_NODE, encoding="utf-8")
        (self.bin / "node").chmod(0o755)
        # only the build-failure test puts this on PATH (its own directory), so every other run builds normally
        self.bin_build_fails = root / "bin-build-fails"
        self.bin_build_fails.mkdir()
        (self.bin_build_fails / "python3").write_text(FAKE_PY3_BUILD_FAILS, encoding="utf-8")
        (self.bin_build_fails / "python3").chmod(0o755)

        (self.work / "scripts" / "lib").mkdir(parents=True)
        for name in ("streaming-links-nightly.sh", "publish_black_artist_credits.sh",
                     "build_black_artist_credits.py", "artist_descent.py", "black_credits_index_gate.py"):
            shutil.copy(SCRIPTS / name, self.work / "scripts" / name)
        shutil.copy(SCRIPTS / "lib" / "aws-env.sh", self.work / "scripts" / "lib" / "aws-env.sh")
        public = self.work / "public"
        public.mkdir()
        for name, doc in (("current-index.json", {"songs": [{"artist": "Jill Scott"}]}),
                          ("apple-music-index.json", {"songs": [{"artist": "Unverified Soul"}]}),
                          ("digital-index.json", {"songs": [{"artist": "Taylor Swift"}]})):
            (public / name).write_text(json.dumps(doc), encoding="utf-8")
        git = ["git", "-c", "user.name=t", "-c", "user.email=t@example.invalid"]
        subprocess.run(["git", "init", "-q", "-b", "main", str(self.work)], check=True)
        subprocess.run(["git", "init", "-q", "--bare", "-b", "main", str(self.origin)], check=True)
        subprocess.run([*git, "-C", str(self.work), "add", "-A"], check=True)
        subprocess.run([*git, "-C", str(self.work), "commit", "-q", "-m", "fixtures"], check=True)
        subprocess.run(["git", "-C", str(self.work), "remote", "add", "origin", str(self.origin)], check=True)
        subprocess.run(["git", "-C", str(self.work), "push", "-q", "origin", "main"], check=True)
        # Commit the credits list the real builder produces from the master, as production does, so a nightly
        # with no index change sees no change at all.
        subprocess.run([sys.executable, str(self.work / "scripts" / "build_black_artist_credits.py"),
                        "--apply", "--master", str(self.master)], cwd=str(self.work), check=True,
                       env={**os.environ, "ARTIST_DESCENT_NORM_PY": str(self.fake_norm)},
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        subprocess.run([*git, "-C", str(self.work), "add", "-A"], check=True)
        subprocess.run([*git, "-C", str(self.work), "commit", "-q", "-m", "credits"], check=True)
        subprocess.run(["git", "-C", str(self.work), "push", "-q", "origin", "main"], check=True)
        for k, v in (("user.name", "t"), ("user.email", "t@example.invalid")):
            subprocess.run(["git", "-C", str(self.work), "config", k, v], check=True)
        self.log = root / "nightly.log"

    def tearDown(self):
        self._tmp.cleanup()

    def run_nightly(self, extra=None):
        home = self.root / "home"
        home.mkdir(exist_ok=True)
        env = {**os.environ,
               "HOME": str(home),
               "PATH": f"{self.bin}{os.pathsep}{os.environ.get('PATH', '')}",
               "POCKETDJ_NIGHTLY_CLONE_DIR": "",            # run in place: the repo is the temp work tree
               "POCKETDJ_NIGHTLY_REPO": str(self.work),
               "POCKETDJ_NODE_CMD": str(self.bin / "node"),
               "POCKETDJ_NIGHTLY_LOG": str(self.log),
               "ARTIST_DESCENT_MASTER": str(self.master),
               "ARTIST_DESCENT_NORM_PY": str(self.fake_norm),
               "ARTIST_DESCENT_NO_PUBLISH": "1",
               "BLACK_CREDITS_PUBLISH_LOG": str(self.root / "publish.log"),
               "BLACK_CREDITS_PUBLISH_LOCK": str(self.root / "publish.flock"),
               "FAKE_LIVE": str(self.live), "FAKE_LOG": str(self.root / "aws.log"),
               "POCKETDJ_PYTHON": sys.executable, "REAL_PY": sys.executable}
        env.pop("FAKE_UPLOAD_FAIL", None)
        env.update(extra or {})
        return subprocess.run(["/bin/bash", str(self.work / "scripts" / "streaming-links-nightly.sh")],
                              env=env, capture_output=True, text=True, timeout=300)

    def publish_log_text(self):
        p = self.root / "publish.log"
        return "\n--- publish log ---\n" + p.read_text(encoding="utf-8") if p.exists() else ""

    def log_text(self):
        return self.log.read_text(encoding="utf-8") if self.log.exists() else ""

    def test_publishes_credits_when_nothing_changed(self):
        r = self.run_nightly()
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr + self.publish_log_text())
        self.assertIn("no link changes", self.log_text())
        self.assertIn("publishing black-artist credits via the publish script", self.log_text())
        self.assertEqual(json.loads(self.live.read_text(encoding="utf-8"))["credits"], ["Jill Scott"])

    def test_failed_publish_finishes_the_run_then_exits_non_zero(self):
        r = self.run_nightly({"FAKE_UPLOAD_FAIL": "1"})
        self.assertNotEqual(r.returncode, 0, r.stdout + r.stderr)
        text = self.log_text()
        self.assertIn("black-artist credits publish failed", text)
        self.assertIn("shipped.", text, "the rest of the nightly must still finish")
        self.assertFalse(self.live.exists())

    def test_failed_build_still_publishes_and_exits_non_zero(self):
        # Only the stage 1b build fails (fake python3). The master is fine, so the publish succeeds on its own:
        # the run must still fail, and the failure must come from the build alone.
        r = self.run_nightly({"PATH": f"{self.bin_build_fails}{os.pathsep}{self.bin}{os.pathsep}"
                                      f"{os.environ.get('PATH', '')}"})
        self.assertNotEqual(r.returncode, 0, r.stdout + r.stderr)
        text = self.log_text()
        self.assertIn("black-artist credits build failed", text)
        self.assertIn("publishing black-artist credits via the publish script", text)
        self.assertNotIn("black-artist credits publish failed", text, "the publish itself must have succeeded")
        self.assertIn("shipped.", text)
        self.assertEqual(json.loads(self.live.read_text(encoding="utf-8"))["credits"], ["Jill Scott"])

    def test_a_changed_index_is_committed_and_uploaded_but_not_the_credits_file(self):
        # The fold stage changes current-index.json, so the change-detection path ships it. The credits list is
        # committed-only in this path: ship_black_credits publishes it under the lock, never via this upload loop.
        cur = self.work / "public" / "current-index.json"
        cred = self.work / "public" / "black-artist-credits.json"
        r = self.run_nightly({"FAKE_CHANGE_FILES": f"{cur}:{cred}"})
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr + self.publish_log_text())
        text = self.log_text()
        changed = [l for l in text.splitlines() if "links changed in:" in l]
        self.assertEqual(len(changed), 1, text)
        self.assertIn("public/current-index.json", changed[0])
        self.assertIn("publishing current-index.json", text)
        aws_log = (self.root / "aws.log").read_text(encoding="utf-8")
        self.assertIn("public/current-index.json s3://", aws_log)
        self.assertNotIn("public/black-artist-credits.json s3://", aws_log,
                         "the credits file is committed by the nightly but published only under the lock")

    def test_an_unexpected_stage_failure_still_runs_the_credits_publish_and_exits_non_zero(self):
        r = self.run_nightly({"FAKE_STAGE3_FAIL": "1"})
        self.assertNotEqual(r.returncode, 0, r.stdout + r.stderr)
        text = self.log_text()
        self.assertIn("publishing black-artist credits via the publish script", text)
        self.assertNotIn("shipped.", text, "the run stopped at the failed stage")
        self.assertEqual(json.loads(self.live.read_text(encoding="utf-8"))["credits"], ["Jill Scott"])

class CleanupTrapTest(unittest.TestCase):
    """The EXIT trap reports failure for an exit that never reached the script's normal end (NIGHTLY_DONE unset),
    and keeps the status of a deliberate end. Runs the real cleanup() extracted from the script."""

    def cleanup_text(self):
        text = (SCRIPTS / "streaming-links-nightly.sh").read_text(encoding="utf-8")
        start = text.index("cleanup() {")
        return text[start:text.index("\n}\n", start) + 3]

    def run_exit(self, done_flag, exit_status):
        script = ("set -euo pipefail\nNIGHTLY_RC=0\nLOCK_DIR=/nonexistent\nlog() { echo \"$*\"; }\n"
                  "ship_black_credits() { :; }\n" + f"NIGHTLY_DONE={done_flag}\n" + self.cleanup_text() +
                  "trap cleanup EXIT\n" + f"exit {exit_status}\n")
        return subprocess.run(["/bin/bash", "-c", script], capture_output=True, text=True, timeout=30)

    def test_an_exit_that_never_reached_the_end_is_a_failure(self):
        r = self.run_exit(done_flag=0, exit_status=0)
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
        self.assertIn("ended before its normal end", r.stdout)

    def test_a_deliberate_end_keeps_status_zero(self):
        r = self.run_exit(done_flag=1, exit_status=0)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)

    def test_a_failure_status_is_never_turned_into_zero(self):
        r = self.run_exit(done_flag=0, exit_status=3)
        self.assertEqual(r.returncode, 3, r.stdout + r.stderr)


if __name__ == "__main__":
    unittest.main()
