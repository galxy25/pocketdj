"""streaming-links-nightly.sh always runs the black-credits publish, and fails the run when it fails.

Run: python3 -m unittest tests/py/test_streaming_links_nightly_credits.py -v

A temp repo with a local bare origin holds copies of the scripts. The node stages are a no-op fake (so nothing is
resolved or folded), and a fake `aws` keeps the live object in a local file. Nothing touches S3 or CloudFront.
"""
import json
import os
import shutil
import subprocess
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

# node is used for the resolve/fold stages and for the change-detection hash; a no-op keeps both stages equal
FAKE_NODE = "#!/bin/sh\nexit 0\n"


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

        (self.work / "scripts" / "lib").mkdir(parents=True)
        for name in ("streaming-links-nightly.sh", "publish_black_artist_credits.sh",
                     "build_black_artist_credits.py", "artist_descent.py"):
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
               "FAKE_LIVE": str(self.live), "FAKE_LOG": str(self.root / "aws.log")}
        env.pop("FAKE_UPLOAD_FAIL", None)
        env.update(extra or {})
        return subprocess.run(["/bin/bash", str(self.work / "scripts" / "streaming-links-nightly.sh")],
                              env=env, capture_output=True, text=True, timeout=300)

    def log_text(self):
        return self.log.read_text(encoding="utf-8") if self.log.exists() else ""

    def test_publishes_credits_when_nothing_changed(self):
        r = self.run_nightly()
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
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
        # An unusable master: the stage 1b build refuses, the publish is still attempted, and the run fails.
        self.master.write_text("{}", encoding="utf-8")
        r = self.run_nightly()
        self.assertNotEqual(r.returncode, 0, r.stdout + r.stderr)
        text = self.log_text()
        self.assertIn("black-artist credits build failed", text)
        self.assertIn("publishing black-artist credits via the publish script", text)
        self.assertIn("shipped.", text)


if __name__ == "__main__":
    unittest.main()
