"""publish_black_artist_credits.sh: publishes never overlap and a decision that lands during a publish is not lost.

Runs the REAL script with a fake `aws` and a fake builder (POCKETDJ_PYTHON), so no S3 or CloudFront is touched.
The fake builder reads the master BEFORE its slow step, so a master changed mid-publish is only seen by the
publish that starts after the change."""
import os
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parents[2] / "scripts" / "publish_black_artist_credits.sh"

FAKE_PY = """#!/bin/sh
case "$*" in
  *build_black_artist_credits.py*)
    master=""; out=""
    while [ $# -gt 0 ]; do
      case "$1" in --master) master="$2"; shift ;; --out) out="$2"; shift ;; esac
      shift
    done
    v="$(cat "$master")"          # read the master first, like the real builder's input snapshot
    echo "read $v" >> "$FAKE_LOG"
    sleep "${FAKE_BUILD_SLEEP:-0}"
    printf '{"schema":1,"credits":["%s"]}' "$v" > "$out"
    echo "build $v" >> "$FAKE_LOG"
    exit 0 ;;
  *) exec "$REAL_PY" "$@" ;;
esac
"""

FAKE_AWS = """#!/bin/sh
echo "aws $*" >> "$FAKE_LOG"
if [ "$1" = s3 ] && [ "$2" = cp ]; then
  case "$3" in
    s3://*)   # download the live object
      if [ -f "$FAKE_LIVE" ]; then cp "$FAKE_LIVE" "$4"; exit 0; fi
      echo "An error occurred (NoSuchKey)" >&2; exit 1 ;;
    *)        # upload
      cp "$3" "$FAKE_LIVE"; echo "upload $(cat "$FAKE_LIVE")" >> "$FAKE_LOG"; exit 0 ;;
  esac
fi
exit 0
"""


class PublishCoalesceTest(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        root = Path(self._tmp.name)
        self.bin = root / "bin"
        self.bin.mkdir()
        self.master = root / "artist-descent.json"
        self.live = root / "live.json"
        self.log = root / "publish.log"
        self.lock = root / "publish.lock"
        self.req = root / "publish.requested"
        self.public = root / "public"
        self.public.mkdir()
        for name, body in (("python-fake", FAKE_PY), ("aws", FAKE_AWS)):
            p = self.bin / name
            p.write_text(body, encoding="utf-8")
            p.chmod(0o755)
        self.master.write_text("v1", encoding="utf-8")
        self.env = dict(os.environ)
        self.env.update({
            "PATH": f"{self.bin}{os.pathsep}{os.environ.get('PATH', '')}",
            "POCKETDJ_PYTHON": str(self.bin / "python-fake"),
            "REAL_PY": sys.executable,
            "FAKE_LIVE": str(self.live),
            "FAKE_LOG": str(root / "fake.log"),
            "BLACK_CREDITS_PUBLISH_LOG": str(self.log),
            "BLACK_CREDITS_PUBLISH_LOCK": str(self.lock),
            "BLACK_CREDITS_PUBLISH_REQ": str(self.req),
        })

    def tearDown(self):
        self._tmp.cleanup()

    def run_publish(self, extra_env=None):
        env = dict(self.env, **(extra_env or {}))
        return subprocess.Popen(["/bin/bash", str(SCRIPT), "--master", str(self.master),
                                 "--public-dir", str(self.public)],
                                env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

    def fake_log(self):
        p = Path(self.env["FAKE_LOG"])
        return p.read_text(encoding="utf-8").splitlines() if p.exists() else []

    def credits(self):
        import json
        return json.loads(self.live.read_text(encoding="utf-8"))["credits"]

    def test_decision_landing_during_a_publish_is_published_not_lost(self):
        # Publish A starts and is slow after it has read the master (v1).
        a = self.run_publish({"FAKE_BUILD_SLEEP": "1.5"})
        deadline = time.time() + 20
        while "read v1" not in self.fake_log() and time.time() < deadline:
            time.sleep(0.02)
        self.assertIn("read v1", self.fake_log(), "publish A never read the master")

        # Two decisions land while A is running. Each call must return at once (queued), never wait.
        self.master.write_text("v2", encoding="utf-8")
        b = self.run_publish()
        self.assertEqual(b.wait(timeout=10), 0)
        self.master.write_text("v3", encoding="utf-8")
        c = self.run_publish()
        self.assertEqual(c.wait(timeout=10), 0)

        self.assertEqual(a.wait(timeout=30), 0)
        self.assertEqual(self.credits(), ["v3"], "the last decision must be the one that ends up live")
        self.assertFalse(self.lock.exists(), "the lock is released when the work is done")
        self.assertFalse(self.req.exists(), "no request is left pending")
        builds = [l for l in self.fake_log() if l.startswith("build ")]
        self.assertEqual(builds[-1], "build v3")
        self.assertIn("build v1", builds)

    def test_unchanged_master_publishes_nothing_on_a_second_run(self):
        self.assertEqual(self.run_publish().wait(timeout=30), 0)
        self.assertEqual(self.credits(), ["v1"])
        uploads_before = [l for l in self.fake_log() if l.startswith("upload ")]
        self.assertEqual(self.run_publish().wait(timeout=30), 0)
        uploads_after = [l for l in self.fake_log() if l.startswith("upload ")]
        self.assertEqual(uploads_before, uploads_after, "an identical master must not re-upload")

    def test_dead_holder_lock_is_taken_over(self):
        self.lock.mkdir()
        (self.lock / "pid").write_text("999999", encoding="utf-8")   # no such process
        self.assertEqual(self.run_publish().wait(timeout=30), 0)
        self.assertEqual(self.credits(), ["v1"])
        self.assertFalse(self.lock.exists())


if __name__ == "__main__":
    unittest.main()
