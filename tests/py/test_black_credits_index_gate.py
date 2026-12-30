"""black_credits_index_gate.py and its use by publish_black_artist_credits.sh: a truncated index is refused, a small
normal shrink is published.

Run: python3 tests/py/test_black_credits_index_gate.py -v
The end-to-end tests run the REAL publish script with --public-dir, a fake builder (POCKETDJ_PYTHON) and a fake
`aws` on PATH, so no S3 or CloudFront is touched."""
import importlib.util
import io
import json
import os
import subprocess
import sys
import tempfile
import unittest
from contextlib import redirect_stderr
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]
SCRIPT = REPO / "scripts" / "publish_black_artist_credits.sh"
GATE_PATH = REPO / "scripts" / "black_credits_index_gate.py"
NAMES = ("current-index.json", "apple-music-index.json", "digital-index.json")

_spec = importlib.util.spec_from_file_location("black_credits_index_gate", GATE_PATH)
gate = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(gate)


def write_indexes(d, songs_by_name):
    d.mkdir(parents=True, exist_ok=True)
    for name in NAMES:
        n = songs_by_name[name]
        (d / name).write_text(json.dumps({"songs": [{"artist": f"A{i}"} for i in range(n)]}), encoding="utf-8")


def write_state(path, counts):
    path.write_text(json.dumps({"counts": counts}), encoding="utf-8")


FAKE_PY = """#!/bin/sh
case "$*" in
  *build_black_artist_credits.py*)
    out=""
    while [ $# -gt 0 ]; do
      case "$1" in --out) out="$2"; shift ;; esac
      shift
    done
    printf '{"schema":1,"credits":["Jill Scott"]}' > "$out"
    echo "build" >> "$FAKE_LOG"
    exit 0 ;;
  *) exec "$REAL_PY" "$@" ;;
esac
"""

FAKE_AWS = """#!/bin/sh
echo "aws $*" >> "$FAKE_LOG"
if [ "$1" = s3 ] && [ "$2" = cp ]; then
  case "$3" in
    s3://*)
      if [ -f "$FAKE_LIVE" ]; then cp "$FAKE_LIVE" "$4"; exit 0; fi
      echo "An error occurred (NoSuchKey)" >&2; exit 1 ;;
    *)
      cp "$3" "$FAKE_LIVE"; exit 0 ;;
  esac
fi
exit 0
"""


class GateUnitTest(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.root = Path(self._tmp.name)
        self.state = self.root / "counts.json"

    def tearDown(self):
        self._tmp.cleanup()

    def check(self, src, **kw):
        err = io.StringIO()
        with redirect_stderr(err):
            rc = gate.check(str(src), str(self.state), **kw)
        return rc, err.getvalue()

    def test_a_truncated_index_is_refused_and_named_with_both_counts(self):
        write_state(self.state, {n: 100 for n in NAMES})
        src = self.root / "fetched"
        write_indexes(src, {"current-index.json": 3, "apple-music-index.json": 100, "digital-index.json": 100})
        rc, err = self.check(src)
        self.assertEqual(rc, 2)
        self.assertIn("current-index.json", err)
        self.assertIn("3 songs now", err)
        self.assertIn("100 at the last publish", err)

    def test_a_small_normal_shrink_is_published(self):
        write_state(self.state, {n: 100 for n in NAMES})
        src = self.root / "fetched"
        write_indexes(src, {"current-index.json": 95, "apple-music-index.json": 91, "digital-index.json": 90})
        rc, err = self.check(src)
        self.assertEqual(rc, 0, err)

    def test_exactly_ninety_percent_passes_and_just_under_fails(self):
        write_state(self.state, {n: 100 for n in NAMES})
        src = self.root / "fetched"
        write_indexes(src, {"current-index.json": 90, "apple-music-index.json": 100, "digital-index.json": 100})
        self.assertEqual(self.check(src)[0], 0)
        write_indexes(src, {"current-index.json": 89, "apple-music-index.json": 100, "digital-index.json": 100})
        self.assertEqual(self.check(src)[0], 2)

    def test_an_unparseable_index_is_refused(self):
        write_state(self.state, {n: 10 for n in NAMES})
        src = self.root / "fetched"
        write_indexes(src, {n: 10 for n in NAMES})
        (src / "digital-index.json").write_text("{not json", encoding="utf-8")
        rc, err = self.check(src)
        self.assertEqual(rc, 2)
        self.assertIn("digital-index.json", err)

    def test_with_no_state_the_committed_copy_is_the_reference(self):
        committed = self.root / "committed"
        write_indexes(committed, {n: 100 for n in NAMES})
        src = self.root / "fetched"
        write_indexes(src, {"current-index.json": 5, "apple-music-index.json": 100, "digital-index.json": 100})
        rc, err = self.check(src, reference=str(committed))
        self.assertEqual(rc, 2)
        self.assertIn("committed copy", err)

    def test_a_damaged_or_incomplete_state_falls_back_to_the_committed_copy(self):
        committed = self.root / "committed"
        write_indexes(committed, {n: 100 for n in NAMES})
        src = self.root / "fetched"
        write_indexes(src, {"current-index.json": 5, "apple-music-index.json": 100, "digital-index.json": 100})
        for bad in ("{broken", '{"counts": {}}', '{"counts": {"digital-index.json": 100}}', "[]"):
            self.state.write_text(bad, encoding="utf-8")
            rc, err = self.check(src, reference=str(committed))
            self.assertEqual(rc, 2, bad)
            self.assertIn("committed copy", err)

    def test_allow_shrink_overrides_a_refusal(self):
        write_state(self.state, {n: 100 for n in NAMES})
        src = self.root / "fetched"
        write_indexes(src, {"current-index.json": 3, "apple-music-index.json": 100, "digital-index.json": 100})
        rc, err = self.check(src, allow_shrink=True)
        self.assertEqual(rc, 0)
        self.assertIn("--allow-index-shrink given", err)

    def test_record_writes_the_counts_that_the_next_check_compares_against(self):
        src = self.root / "fetched"
        write_indexes(src, {"current-index.json": 40, "apple-music-index.json": 41, "digital-index.json": 42})
        self.assertEqual(gate.record(str(src), str(self.state)), 0)
        doc = json.loads(self.state.read_text(encoding="utf-8"))
        self.assertEqual(doc["counts"], {"current-index.json": 40, "apple-music-index.json": 41,
                                         "digital-index.json": 42})


class PublishGateEndToEndTest(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        root = Path(self._tmp.name)
        self.bin = root / "bin"
        self.bin.mkdir()
        self.master = root / "artist-descent.json"
        self.master.write_text("v1", encoding="utf-8")
        self.live = root / "live.json"
        self.public = root / "public"
        self.state = root / "black-credits-publish-counts.json"
        write_state(self.state, {n: 100 for n in NAMES})
        for name, body in (("python-fake", FAKE_PY), ("aws", FAKE_AWS)):
            p = self.bin / name
            p.write_text(body, encoding="utf-8")
            p.chmod(0o755)
        self.log = root / "fake.log"
        self.env = dict(os.environ)
        self.env.update({
            "PATH": f"{self.bin}{os.pathsep}{os.environ.get('PATH', '')}",
            "POCKETDJ_PYTHON": str(self.bin / "python-fake"),
            "REAL_PY": sys.executable,
            "FAKE_LIVE": str(self.live),
            "FAKE_LOG": str(self.log),
            "BLACK_CREDITS_PUBLISH_LOG": str(root / "publish.log"),
            "BLACK_CREDITS_PUBLISH_LOCK": str(root / "publish.flock"),
        })
        self.env.pop("ALLOW_INDEX_SHRINK", None)

    def tearDown(self):
        self._tmp.cleanup()

    def publish(self, extra_env=None):
        return subprocess.run(["/bin/bash", str(SCRIPT), "--master", str(self.master),
                               "--public-dir", str(self.public)],
                              env=dict(self.env, **(extra_env or {})), capture_output=True, text=True, timeout=120)

    def uploads(self):
        if not self.log.exists():
            return []
        # an upload is `aws s3 cp <local file> s3://...`; a download starts with the s3:// source
        out = []
        for line in self.log.read_text(encoding="utf-8").splitlines():
            parts = line.split()
            if len(parts) > 3 and parts[1:3] == ["s3", "cp"] and not parts[3].startswith("s3://"):
                out.append(line)
        return out

    def test_a_truncated_index_publishes_nothing_and_exits_2(self):
        write_indexes(self.public, {"current-index.json": 4, "apple-music-index.json": 100,
                                    "digital-index.json": 100})
        r = self.publish()
        self.assertEqual(r.returncode, 2, r.stderr)
        self.assertFalse(self.live.exists(), "a refused publish must not write the live object")
        self.assertEqual(self.uploads(), [])
        log = Path(self.env["BLACK_CREDITS_PUBLISH_LOG"]).read_text(encoding="utf-8")
        self.assertIn("current-index.json", log)
        self.assertIn("4 songs now", log)
        self.assertIn("100 at the last publish", log)

    def test_a_small_normal_shrink_is_published(self):
        write_indexes(self.public, {"current-index.json": 95, "apple-music-index.json": 100,
                                    "digital-index.json": 100})
        r = self.publish()
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertTrue(self.live.exists())
        self.assertEqual(json.loads(self.live.read_text(encoding="utf-8"))["credits"], ["Jill Scott"])
        self.assertEqual(len(self.uploads()), 1)

    def test_a_damaged_state_file_does_not_switch_the_check_off(self):
        # The reference is then this repo's own committed indexes, which hold thousands of songs.
        self.state.write_text("{broken", encoding="utf-8")
        write_indexes(self.public, {n: 4 for n in NAMES})
        r = self.publish()
        self.assertEqual(r.returncode, 2, r.stderr)
        self.assertEqual(self.uploads(), [])
        self.assertIn("committed copy", Path(self.env["BLACK_CREDITS_PUBLISH_LOG"]).read_text(encoding="utf-8"))

    def test_a_dry_run_never_moves_the_size_check_reference(self):
        write_indexes(self.public, {n: 95 for n in NAMES})
        self.assertEqual(self.publish().returncode, 0)          # live now matches what the fake builder makes
        write_state(self.state, {n: 100 for n in NAMES})
        before = self.state.read_bytes()
        r = subprocess.run(["/bin/bash", str(SCRIPT), "--dry-run", "--master", str(self.master),
                            "--public-dir", str(self.public)], env=self.env, capture_output=True, text=True,
                           timeout=120)
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn("unchanged", r.stderr)
        self.assertEqual(self.state.read_bytes(), before)

    def test_allow_index_shrink_flag_publishes_a_refused_truncation(self):
        write_indexes(self.public, {"current-index.json": 4, "apple-music-index.json": 100,
                                    "digital-index.json": 100})
        r = subprocess.run(["/bin/bash", str(SCRIPT), "--master", str(self.master), "--public-dir", str(self.public),
                            "--allow-index-shrink"], env=self.env, capture_output=True, text=True, timeout=120)
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(len(self.uploads()), 1)


if __name__ == "__main__":
    unittest.main()
