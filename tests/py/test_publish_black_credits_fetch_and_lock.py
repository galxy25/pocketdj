"""publish_black_artist_credits.sh: the origin/main fetch path (no --public-dir) and the child-safe lock.

Run: python3 -m unittest tests/py/test_publish_black_credits_fetch_and_lock.py -v

Fetch path: a temp repo holds a copy of the scripts and a local bare "origin". The publish must build from
origin/main's indexes, never from a dirty working tree. Nothing reaches S3: a fake `aws` on PATH keeps the live
object in a local file. Lock: the kernel flock must not be held by a child process of the publish script.
"""
import fcntl
import json
import os
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]
SCRIPTS = REPO / "scripts"
FAKE_NORM = None  # set in setUpModule

FAKE_AWS = """#!/bin/sh
echo "aws $*" >> "$FAKE_LOG"
if [ "$1" = s3 ] && [ "$2" = cp ]; then
  case "$3" in
    s3://*)
      if [ -f "$FAKE_LIVE" ]; then cp "$FAKE_LIVE" "$4"; exit 0; fi
      echo "An error occurred (NoSuchKey)" >&2; exit 1 ;;
    *)
      if [ -n "$FAKE_UPLOAD_FAIL" ]; then echo "AccessDenied" >&2; exit 1; fi
      cp "$3" "$FAKE_LIVE"; exit 0 ;;
  esac
fi
exit 0
"""


def setUpModule():
    global FAKE_NORM
    d = tempfile.mkdtemp()
    FAKE_NORM = Path(d) / "fake-norm.py"
    FAKE_NORM.write_text('def norm(s):\n    return " ".join((s or "").lower().split())\n', encoding="utf-8")


def write_json(path, obj):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(obj, ensure_ascii=False), encoding="utf-8")


def ent(artist, black):
    return {"artist": artist, "variants": [artist], "blackArtist": black, "basis": "web", "verified": True,
            "evidence": {"note": "fixture", "checked_at": "2026-01-01T00:00:00Z"},
            "decided_by": "test", "decided_at": "2026-01-01T00:00:00Z"}


def master_doc():
    # norm keys are the fake norm's lowercase forms (see the builder tests for the same convention)
    return {"schema": 2, "updated_at": None, "norm_source": "cto", "artists": {
        "jill scott": ent("Jill Scott", True),
        "kendrick lamar": ent("Kendrick Lamar", True),
    }}


class FetchPathTest(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        root = Path(self._tmp.name)
        self.work = root / "work"
        self.origin = root / "origin.git"
        self.bin = root / "bin"
        self.bin.mkdir()
        self.live = root / "live.json"
        self.log = root / "fake.log"
        self.master = root / "master.json"
        write_json(self.master, master_doc())
        (self.bin / "aws").write_text(FAKE_AWS, encoding="utf-8")
        (self.bin / "aws").chmod(0o755)
        # a copy of the real scripts in a repo of their own, so REPO (derived from the script path) is this repo
        (self.work / "scripts" / "lib").mkdir(parents=True)
        for name in ("publish_black_artist_credits.sh", "build_black_artist_credits.py", "artist_descent.py"):
            shutil.copy(SCRIPTS / name, self.work / "scripts" / name)
        shutil.copy(SCRIPTS / "lib" / "aws-env.sh", self.work / "scripts" / "lib" / "aws-env.sh")
        public = self.work / "public"
        write_json(public / "current-index.json", {"songs": [{"artist": "Jill Scott"}]})
        write_json(public / "apple-music-index.json", {"songs": [{"artist": "Unverified Soul"}]})
        write_json(public / "digital-index.json", {"songs": [{"artist": "Taylor Swift"}]})
        git = ["git", "-c", "user.name=t", "-c", "user.email=t@example.invalid"]
        self.git = git
        subprocess.run(["git", "init", "-q", "-b", "main", str(self.work)], check=True)
        subprocess.run(["git", "init", "-q", "--bare", "-b", "main", str(self.origin)], check=True)
        subprocess.run([*git, "-C", str(self.work), "add", "-A"], check=True)
        subprocess.run([*git, "-C", str(self.work), "commit", "-q", "-m", "fixtures"], check=True)
        subprocess.run(["git", "-C", str(self.work), "remote", "add", "origin", str(self.origin)], check=True)
        subprocess.run(["git", "-C", str(self.work), "push", "-q", "origin", "main"], check=True)
        # Dirty the working tree: a black artist that is NOT on origin/main. A working-tree build would publish it.
        write_json(public / "current-index.json", {"songs": [{"artist": "Jill Scott"},
                                                            {"artist": "Kendrick Lamar"}]})
        self.env = {**os.environ,
                    "PATH": f"{self.bin}{os.pathsep}{os.environ.get('PATH', '')}",
                    "FAKE_LIVE": str(self.live), "FAKE_LOG": str(self.log),
                    "ARTIST_DESCENT_NORM_PY": str(FAKE_NORM),
                    "BLACK_CREDITS_PUBLISH_LOG": str(root / "publish.log"),
                    "BLACK_CREDITS_PUBLISH_LOCK": str(root / "publish.flock")}
        self.env.pop("FAKE_UPLOAD_FAIL", None)

    def tearDown(self):
        self._tmp.cleanup()

    def test_publish_builds_from_origin_main_not_the_working_tree(self):
        # No --public-dir: the script must fetch origin, read the indexes with git show, and build from them.
        r = subprocess.run(["/bin/bash", str(self.work / "scripts" / "publish_black_artist_credits.sh"),
                            "--master", str(self.master)],
                           env=self.env, capture_output=True, text=True, timeout=120)
        self.assertEqual(r.returncode, 0, r.stderr)
        credits = json.loads(self.live.read_text(encoding="utf-8"))["credits"]
        self.assertEqual(credits, ["Jill Scott"], "the dirty working-tree credit must not be published")

    def test_fetch_failure_publishes_nothing(self):
        shutil.rmtree(self.origin)  # origin unreachable: the fetch fails, so nothing is built or uploaded
        r = subprocess.run(["/bin/bash", str(self.work / "scripts" / "publish_black_artist_credits.sh"),
                            "--master", str(self.master)],
                           env=self.env, capture_output=True, text=True, timeout=120)
        self.assertEqual(r.returncode, 1, r.stderr)
        self.assertFalse(self.live.exists())


class LockTest(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        root = Path(self._tmp.name)
        self.bin = root / "bin"
        self.bin.mkdir()
        self.master = root / "master.txt"
        self.master.write_text("v1", encoding="utf-8")
        self.live = root / "live.json"
        self.lock = root / "publish.flock"
        self.public = root / "public"
        self.public.mkdir()
        # a fake builder that holds for FAKE_BUILD_SLEEP seconds, through a child `sleep` (a child process)
        fake_py = """#!/bin/sh
case "$*" in
  *build_black_artist_credits.py*)
    out=""; while [ $# -gt 0 ]; do case "$1" in --out) out="$2"; shift ;; esac; shift; done
    sleep "${FAKE_BUILD_SLEEP:-0}"
    printf '{"schema":1,"credits":["v1"]}' > "$out"; exit 0 ;;
  *) exec "$REAL_PY" "$@" ;;
esac
"""
        (self.bin / "python-fake").write_text(fake_py, encoding="utf-8")
        (self.bin / "python-fake").chmod(0o755)
        (self.bin / "aws").write_text(FAKE_AWS, encoding="utf-8")
        (self.bin / "aws").chmod(0o755)
        self.env = {**os.environ,
                    "PATH": f"{self.bin}{os.pathsep}{os.environ.get('PATH', '')}",
                    "POCKETDJ_PYTHON": str(self.bin / "python-fake"), "REAL_PY": sys.executable,
                    "FAKE_LIVE": str(self.live), "FAKE_LOG": str(root / "fake.log"),
                    "BLACK_CREDITS_PUBLISH_LOG": str(root / "publish.log"),
                    "BLACK_CREDITS_PUBLISH_LOCK": str(self.lock)}
        self.env.pop("BLACK_CREDITS_LOCK_WAIT", None)

    def tearDown(self):
        self._tmp.cleanup()

    def start(self, extra=None, new_session=False):
        return subprocess.Popen(["/bin/bash", str(SCRIPTS / "publish_black_artist_credits.sh"),
                                 "--master", str(self.master), "--public-dir", str(self.public)],
                                env={**self.env, **(extra or {})}, stdout=subprocess.DEVNULL,
                                stderr=subprocess.DEVNULL, start_new_session=new_session)

    def wait_for_build(self, timeout=20):
        log = Path(self.env["FAKE_LOG"])
        deadline = time.time() + timeout
        # the fake aws is only called after the build; the holder is "building" while the sleep runs
        while time.time() < deadline:
            ps = subprocess.run(["pgrep", "-f", "build_black_artist_credits.py"], capture_output=True, text=True)
            if ps.stdout.strip() or log.exists():
                return
            time.sleep(0.05)
        self.fail("the holder never started building")

    def lock_is_free(self):
        fd = os.open(self.lock, os.O_CREAT | os.O_RDWR, 0o644)
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            fcntl.flock(fd, fcntl.LOCK_UN)
            return True
        except BlockingIOError:
            return False
        finally:
            os.close(fd)

    def test_child_processes_do_not_hold_the_lock(self):
        # Kill ONLY the launcher while its builder child (which sleeps) is still running. If the child had
        # inherited the lock descriptor, the lock would stay held; it must be free at once.
        a = self.start({"FAKE_BUILD_SLEEP": "30"}, new_session=True)
        try:
            self.wait_for_build()
            self.assertFalse(self.lock_is_free(), "the holder must have the lock while it builds")
            # a.pid is the outer script; its child is the Python launcher that holds the flock
            kids = subprocess.run(["pgrep", "-P", str(a.pid)], capture_output=True, text=True).stdout.split()
            self.assertEqual(len(kids), 1, f"expected one launcher under the script, got {kids}")
            os.kill(int(kids[0]), signal.SIGKILL)
            # the kernel releases the flock as the launcher exits, which is a moment after kill() returns
            deadline = time.time() + 5
            while not self.lock_is_free() and time.time() < deadline:
                time.sleep(0.05)
            self.assertTrue(self.lock_is_free(), "a child process kept the lock after its launcher died")
        finally:
            try:
                os.killpg(a.pid, signal.SIGKILL)   # the group: outer script, locked script, builder, sleep
            except OSError:
                pass
            a.wait(timeout=10)

    def test_lock_wait_is_bounded(self):
        holder = self.start({"FAKE_BUILD_SLEEP": "30"}, new_session=True)
        try:
            self.wait_for_build()
            r = subprocess.run(["/bin/bash", str(SCRIPTS / "publish_black_artist_credits.sh"),
                                "--master", str(self.master), "--public-dir", str(self.public)],
                               env={**self.env, "BLACK_CREDITS_LOCK_WAIT": "1"},
                               capture_output=True, text=True, timeout=60)
            self.assertEqual(r.returncode, 1, r.stderr)
            self.assertIn("gave up waiting", r.stderr)
        finally:
            os.killpg(holder.pid, signal.SIGKILL)
            holder.wait(timeout=10)


if __name__ == "__main__":
    unittest.main()
