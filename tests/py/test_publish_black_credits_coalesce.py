"""publish_black_artist_credits.sh: one publish at a time (kernel flock), no lost decision, non-zero on failure.

Runs the REAL script with a fake `aws` and a fake builder (POCKETDJ_PYTHON), so no S3 or CloudFront is touched.
The fake builder reads the master BEFORE its slow step, so a master changed mid-publish is only seen by the
publish that starts after the change."""
import json
import os
import signal
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parents[2] / "scripts" / "publish_black_artist_credits.sh"


def seed_indexes(public_dir, state_file, songs=10):
    """Three indexes of `songs` songs each, plus a state file with the same counts, so the publish's size check
    compares against this fixture and never against the real repo's committed indexes."""
    names = ("current-index.json", "apple-music-index.json", "digital-index.json")
    public_dir.mkdir(parents=True, exist_ok=True)
    for name in names:
        (public_dir / name).write_text(json.dumps({"songs": [{"artist": f"A{i}"} for i in range(songs)]}),
                                       encoding="utf-8")
    state_file.write_text(json.dumps({"counts": {n: songs for n in names}}), encoding="utf-8")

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
    exit "${FAKE_BUILD_RC:-0}" ;;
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
      if [ -n "$FAKE_UPLOAD_FAIL" ]; then echo "AccessDenied" >&2; exit 1; fi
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
        self.lock = root / "publish.flock"
        self.public = root / "public"
        seed_indexes(self.public, root / "black-credits-publish-counts.json")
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
        })
        self.env.pop("FAKE_UPLOAD_FAIL", None)
        self.env.pop("FAKE_BUILD_RC", None)
        self.env.pop("FAKE_BUILD_SLEEP", None)

    def tearDown(self):
        self._tmp.cleanup()

    def start(self, extra_env=None, new_session=False):
        env = dict(self.env, **(extra_env or {}))
        return subprocess.Popen(["/bin/bash", str(SCRIPT), "--master", str(self.master),
                                 "--public-dir", str(self.public)],
                                env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                                start_new_session=new_session)

    def run_publish(self, extra_env=None):
        return subprocess.run(["/bin/bash", str(SCRIPT), "--master", str(self.master),
                               "--public-dir", str(self.public)],
                              env=dict(self.env, **(extra_env or {})), capture_output=True, text=True, timeout=60)

    def fake_log(self):
        p = Path(self.env["FAKE_LOG"])
        return p.read_text(encoding="utf-8").splitlines() if p.exists() else []

    def wait_for_log(self, line, timeout=20):
        deadline = time.time() + timeout
        while line not in self.fake_log() and time.time() < deadline:
            time.sleep(0.02)
        self.assertIn(line, self.fake_log(), f"never saw {line!r}")

    def credits(self):
        return json.loads(self.live.read_text(encoding="utf-8"))["credits"]

    def test_decision_landing_during_a_publish_is_published_not_lost(self):
        a = self.start({"FAKE_BUILD_SLEEP": "1.5"})
        self.wait_for_log("read v1")          # publish A holds the lock and has read v1

        self.master.write_text("v2", encoding="utf-8")
        b = self.start()                       # queued on the lock, must not publish over A
        self.master.write_text("v3", encoding="utf-8")
        c = self.start()
        with self.assertRaises(subprocess.TimeoutExpired):
            b.wait(timeout=0.5)                # still waiting while A runs
        self.assertEqual(a.wait(timeout=30), 0)
        self.assertEqual(b.wait(timeout=30), 0)
        self.assertEqual(c.wait(timeout=30), 0)

        self.assertEqual(self.credits(), ["v3"], "the last decision must be the one that ends up live")
        builds = [l for l in self.fake_log() if l.startswith("build ")]
        self.assertEqual(builds[-1], "build v3")
        self.assertIn("build v1", builds)

    def test_a_second_caller_waits_for_the_lock_then_publishes(self):
        a = self.start({"FAKE_BUILD_SLEEP": "1.0"})
        self.wait_for_log("read v1")
        r = self.run_publish()                 # blocks until A releases, then runs its own publish
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(a.wait(timeout=30), 0)
        reads = [l for l in self.fake_log() if l.startswith("read ")]
        self.assertEqual(reads, ["read v1", "read v1"])

    def test_unchanged_master_publishes_nothing_on_a_second_run(self):
        self.assertEqual(self.run_publish().returncode, 0)
        self.assertEqual(self.credits(), ["v1"])
        uploads_before = [l for l in self.fake_log() if l.startswith("upload ")]
        self.assertEqual(self.run_publish().returncode, 0)
        uploads_after = [l for l in self.fake_log() if l.startswith("upload ")]
        self.assertEqual(uploads_before, uploads_after, "an identical master must not re-upload")

    def test_killed_holder_does_not_wedge_later_publishes(self):
        # SIGKILL the holder's whole process group (it and its children). The kernel drops the flock with it,
        # so the next publish runs at once. A pid file or lock directory would have stayed behind.
        a = self.start({"FAKE_BUILD_SLEEP": "30"}, new_session=True)
        self.wait_for_log("read v1")
        os.killpg(os.getpgid(a.pid), signal.SIGKILL)
        a.wait(timeout=10)
        started = time.time()
        r = self.run_publish()
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertLess(time.time() - started, 20)
        self.assertEqual(self.credits(), ["v1"])

    def test_failed_upload_exits_non_zero(self):
        r = self.run_publish({"FAKE_UPLOAD_FAIL": "1"})
        self.assertEqual(r.returncode, 1, r.stderr)
        self.assertFalse(self.live.exists(), "nothing was published")

    def test_builder_refusal_exits_2_and_uploads_nothing(self):
        r = self.run_publish({"FAKE_BUILD_RC": "2"})
        self.assertEqual(r.returncode, 2, r.stderr)
        self.assertFalse(self.live.exists())
        self.assertFalse([l for l in self.fake_log() if l.startswith("upload ")])

    def test_dry_run_takes_no_lock_and_uploads_nothing(self):
        holder = self.start({"FAKE_BUILD_SLEEP": "30"}, new_session=True)
        try:
            self.wait_for_log("read v1")
            r = subprocess.run(["/bin/bash", str(SCRIPT), "--dry-run", "--master", str(self.master),
                                "--public-dir", str(self.public)],
                               env=self.env, capture_output=True, text=True, timeout=20)
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertIn("DRY-RUN", Path(self.env["BLACK_CREDITS_PUBLISH_LOG"]).read_text())
            self.assertFalse(self.live.exists())
        finally:
            os.killpg(os.getpgid(holder.pid), signal.SIGKILL)
            holder.wait(timeout=10)


if __name__ == "__main__":
    unittest.main()
