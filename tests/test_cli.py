import io
import json
import os
import runpy
import subprocess
import sys
import tempfile
import threading
import time
import unittest
import zlib
from contextlib import ExitStack, redirect_stdout
from pathlib import Path
from unittest.mock import Mock, patch


ROOT = Path(__file__).resolve().parents[1]


def write_session(home, windows=((0, 600), (1, 600), (2, 600))):
    sessions = home / ".codex/sessions"
    sessions.mkdir(parents=True)
    with (sessions / "session.jsonl").open("w") as f:
        print(json.dumps(dict(type="turn_context", payload=dict(model="gpt-6.3-astra"))), file=f)
        for i, (pct, reset) in enumerate(windows):
            payload = dict(
                type="token_count",
                info=dict(total_token_usage=dict(input_tokens=500000 * i)),
                rate_limits=dict(plan_type="promax", primary=dict(used_percent=pct, resets_at=reset)),
            )
            print(json.dumps(dict(timestamp=f"2026-12-10T00:00:{i:02}Z", type="event_msg", payload=payload)), file=f)


class CliTests(unittest.TestCase):
    def test_remaining_quota_and_reset(self):
        usage = runpy.run_path(str(ROOT / "skydive-usage"))
        payload = {
            "rate_limit": {
                "primary_window": {
                    "used_percent": 20,
                    "limit_window_seconds": 604800,
                    "reset_after_seconds": 151200,
                },
                "secondary_window": {"used_percent": 100},
            }
        }

        weekly, secondary = usage["summarize"](payload, Path("fixture"))["windows"]
        self.assertEqual(weekly["left_percent"], 80)
        self.assertEqual(weekly["reset_in"], "1d 18h")
        self.assertEqual(weekly["elapsed_percent"], 75)
        self.assertEqual(secondary["left_percent"], 0)

    def test_calibration_excludes_tokens_before_reset(self):
        calibrate = runpy.run_path(str(ROOT / "skydive-calibrate"))
        rows = [
            dict(ts="01", reset_at=600, used_percent=0, tokens_in=10, tokens_out=5),
            dict(ts="02", reset_at=1200, used_percent=0, tokens_in=100, tokens_out=30),
            dict(ts="03", reset_at=1200, used_percent=2, tokens_in=160, tokens_out=40),
        ]

        result = calibrate["analyze_skydive_ledger"](rows)
        self.assertEqual(result["median_in_per_pct"], 30)
        self.assertEqual(result["median_out_per_pct"], 5)

    def test_ledger_counts_watch_samples_before_a_widget_crossing(self):
        calibrate = runpy.run_path(str(ROOT / "skydive-calibrate"))
        start = "2026-12-15T18:00:00+11:00"
        end = "2026-12-15T07:03:00Z"
        rows = [
            dict(ts="2026-12-15T07:01:00Z", host="widget", used_percent=0, reset_at=600, tokens_in=100, tokens_out=30),
            dict(ts=end, host="widget", used_percent=1, reset_at=600, tokens_in=130, tokens_out=34),
            dict(ts=start, host="watch", used_percent=0, reset_at=600, tokens_in=200, tokens_out=40),
            dict(ts="2026-12-15T18:02:00+11:00", host="watch", used_percent=0, reset_at=600, tokens_in=270, tokens_out=43),
        ]

        crossing, = calibrate["analyze_skydive_ledger"](rows)["crossings"]
        self.assertEqual((crossing["delta_in"], crossing["delta_out"]), (100, 7))
        self.assertEqual(crossing["hosts"], ["watch", "widget"])
        self.assertEqual((crossing["start"], crossing["end"]), (start, end))

    def test_collect_peers_concurrently_and_merge_in_host_order(self):
        calibrate = runpy.run_path(str(ROOT / "skydive-calibrate"))
        fast_started = threading.Event()

        def collect(command, **kwargs):
            peer = command[command.index("python3 -") - 1] if command[0] == "ssh" else "local"
            if command[0] == "ssh":
                self.assertIn("--compress", command[command.index("python3 -") + 1:])
                self.assertIsInstance(kwargs["input"], bytes)
                self.assertFalse(kwargs.get("text", False))
            else:
                self.assertNotIn("--compress", command)
            if peer == "slow" and not fast_started.wait(timeout=3):
                raise TimeoutError
            if peer == "offline":
                raise subprocess.TimeoutExpired(command, 15)
            if peer == "broken":
                return zlib.compress(b"invalid JSON")
            if peer == "partial":
                return zlib.compress(b'{"host":"partial","files":1,"events":[]}')
            if peer == "fast":
                fast_started.set()
            data = json.dumps(dict(host=peer, files=1, events=[["01", peer]], ledger=[dict(host=peer)]))
            if peer == "local":
                return data
            if peer == "plain":
                return data.encode()
            reply = zlib.compress(data.encode())
            return reply[:-2] if peer == "truncated" else reply

        peers = ["slow", "offline", "fast", "broken", "partial", "truncated", "plain"]
        with patch("subprocess.check_output", side_effect=collect):
            fleet = calibrate["collect_fleet_data"](peers, local_only=False)
        expected = ["local", "slow", "fast"]
        self.assertEqual(fleet["hosts_ok"], expected)
        self.assertEqual(fleet["hosts_failed"], ["offline", "broken", "partial", "truncated", "plain"])
        self.assertEqual([event[1] for event in fleet["events"]], expected)
        self.assertEqual([row["host"] for row in fleet["ledger"]], expected)


class CalibrationTests(unittest.TestCase):
    def setUp(self):
        home = tempfile.TemporaryDirectory()
        self.addCleanup(home.cleanup)
        self.home = Path(home.name)
        self.config = self.home / ".local/state/skydive-usage/calibration.json"
        self.config.parent.mkdir(parents=True)

    def calibrate(self, *args):
        return subprocess.run(
            [sys.executable, str(ROOT / "skydive-calibrate"), *args],
            env={"HOME": str(self.home), "PATH": os.defpath},
            text=True, capture_output=True, timeout=5,
        )

    def estimate(self):
        return self.calibrate("--estimate", "100000", "10000", "--saved-rate", "--cache-pct", "50")

    def test_fresh_estimate_uses_sessions_even_with_unusable_ledger(self):
        write_session(self.home)
        ledger = self.config.with_name("token-calibration.jsonl")
        ledger.write_text('{"used_percent": 1, "reset_at": "invalid"}\n')
        result = self.calibrate("--local-only", "--estimate", "100000", "10000")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("0.1290%", result.stdout)
        self.assertEqual(json.loads(self.config.read_text())["credits_per_pct_promax"], 100)

    def extract(self):
        extractor = runpy.run_path(str(ROOT / "skydive-calibrate"))["REMOTE_EXTRACTOR"]
        raw = subprocess.check_output(
            [sys.executable, "-"], input=extractor, text=True, timeout=5,
            env={"HOME": str(self.home), "PATH": os.defpath},
        )
        return json.loads(raw)

    def test_calibration_filters_events_but_preserves_session_files(self):
        before = {}
        cutoff = "2026-12-08T00:00:00Z"
        samples = {"old": "2025-12-07T00:00:00Z", "just_before": "2026-12-07T23:59:59Z", "at": cutoff}
        payload = dict(
            type="token_count",
            info=dict(total_token_usage=dict(input_tokens=1)),
            rate_limits=dict(primary=dict(used_percent=0, resets_at=600)),
        )
        for root in (".codex", ".codex-t3"):
            for folder in ("sessions", "archived_sessions"):
                directory = self.home / root / folder
                directory.mkdir(parents=True)
                for name, ts in samples.items():
                    path = directory / f"{name}.jsonl"
                    path.write_text(json.dumps(dict(timestamp=ts, type="event_msg", payload=payload)) + "\n")
                    if name == "old":
                        os.utime(path, (0, 0))
                    before[path] = (path.read_bytes(), path.stat().st_mtime_ns)

        result = self.extract()
        self.assertEqual(result["files"], 12)
        self.assertEqual([event[0] for event in result["events"]], [cutoff] * 4)
        for path, original in before.items():
            self.assertEqual((path.read_bytes(), path.stat().st_mtime_ns), original, path)

    def test_incomplete_windows_advance_token_totals_without_being_sent(self):
        windows = [(0, 600), (None, 600), (1, 600), (2, None), (2, 600)]
        write_session(self.home, windows)
        self.assertEqual(len(self.extract()["events"]), 3)
        result = self.calibrate("--local-only", "--json")
        self.assertEqual(result.returncode, 0, result.stderr)
        rates = json.loads(result.stdout)["calibration"]["plan_rates"]
        self.assertEqual(rates["promax"]["median_cr_per_pct"], 100)

    def test_extractor_sends_only_fields_needed_for_ledger_correlation(self):
        ledger = self.config.with_name("token-calibration.jsonl")
        fields = dict(ts="01", host="fixture", reset_at=600, used_percent=0, tokens_in=0, tokens_out=2)
        row = dict(fields, plan="pro", voice="idle", log_open=False, credits_balance=None, extra="unused")
        ledger.write_text(json.dumps(row) + '\n{"ts":"02"}\n')
        payload = self.extract()
        self.assertEqual(payload["ledger"], [fields, {"ts": "02", "host": payload["host"]}])

    def test_json_report_still_correlates_observations(self):
        ledger = self.config.with_name("token-calibration.jsonl")
        ledger.write_text(
            '{"ts":"01","reset_at":600,"used_percent":1,"tokens_in":10,"tokens_out":2}\n'
            '{"ts":"02","reset_at":600,"used_percent":2,"tokens_in":80,"tokens_out":5}\n'
        )
        result = self.calibrate("--local-only", "--json")
        self.assertEqual(result.returncode, 0, result.stderr)
        report = json.loads(result.stdout)["skydive_ledger"]
        self.assertEqual(report["rows"], 2)
        self.assertEqual(report["median_in_per_pct"], 70)

    def test_watch_reuses_one_meter_until_failure_or_app_exit(self):
        script = str(ROOT / "skydive-calibrate")
        pids = [101, 202, 303, 404, None, 505]
        readings = iter(pids)
        children = []
        popen = subprocess.Popen
        helper = """
import sys
for line in sys.stdin:
    pid = int(line)
    if pid == 303:
        print("broken", flush=True)
    else:
        print('{"input": %d, "output": 7}' % pid, flush=True)
"""

        def launch(command, **kwargs):
            if command[0] == "/usr/bin/pgrep":
                pid = next(readings)
                code = f"print({pid})" if pid else "raise SystemExit(1)"
                return popen([sys.executable, "-I", "-c", code], **kwargs)
            if command[0] == "/usr/bin/swift":
                child = popen([sys.executable, "-I", "-c", helper], **kwargs)
                children.append(child)
                return child
            return popen(command, **kwargs)

        with ExitStack() as stack:
            stack.enter_context(patch.dict(os.environ, {"HOME": str(self.home), "PATH": ""}, clear=True))
            stack.enter_context(patch.object(sys, "argv", [script, "--watch", "--local-only"]))
            stack.enter_context(patch("subprocess.Popen", side_effect=launch))
            stack.enter_context(redirect_stdout(io.StringIO()))
            main = runpy.run_path(script)["main"]
            sleep = Mock(side_effect=[None] * (len(pids) - 1) + [KeyboardInterrupt])
            main.__globals__.update(time=Mock(wraps=time, sleep=sleep), fetch_account_usage=lambda: None)
            self.assertEqual(main(), 0)

        lines = self.config.with_name("token-calibration.jsonl").read_text().splitlines()
        self.assertEqual([json.loads(line)["tokens_in"] for line in lines], [101, 202, None, 404, None, 505])
        self.assertEqual(len(children), 3)
        self.assertTrue(all(child.returncode is not None for child in children))

    def test_saved_rate_uses_requested_cache_percentage_without_refreshing(self):
        saved = json.dumps({"credits_per_pct_promax": 200, "cache_hit_ratio": 0.9})
        self.config.write_text(saved)
        result = self.estimate()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("saved", result.stdout)
        self.assertIn("20.500 cr", result.stdout)
        self.assertIn("0.1025%", result.stdout)
        self.assertEqual(self.config.read_text(), saved)

    def test_unavailable_rate_fails_without_recalibrating(self):
        for value in (None, "{", "{}", "[]", '{"credits_per_pct_promax": true}',
                      '{"credits_per_pct_promax": 0}', '{"credits_per_pct_promax": NaN}'):
            with self.subTest(value=value):
                if value is not None:
                    self.config.write_text(value)
                result = self.estimate()
                self.assertEqual(result.returncode, 2, result.stderr)
                self.assertIn("calibration.json", result.stderr)
                self.assertEqual(self.config.read_text() if self.config.exists() else None, value)


WATCH_EXTRACTOR = """
import socket, sys
host = sys.argv.pop(1)
sys.argv[0] = "-"
socket.gethostname = lambda: host

def observe(event, args):
    if event == "open" and str(args[0]).endswith("/token-calibration.jsonl"):
        print("opened ledger", file=sys.stderr)

sys.addaudithook(observe)
exec(sys.stdin.read())
"""


class PeerCalibrationTests(unittest.TestCase):
    """Replay calibration tasks with one configured peer and no live services."""

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.home = Path(tmp.name) / "local"
        self.peer = Path(tmp.name) / "peer"
        peers = self.home / ".config/skydive-usage/peers"
        peers.parent.mkdir(parents=True)
        peers.write_text("peer.invalid\n")
        write_session(self.peer)  # Only the peer can supply the non-default rate.
        self.ledger = Path(".local/state/skydive-usage/token-calibration.jsonl")
        for home in (self.home, self.peer):
            path = home / self.ledger
            path.parent.mkdir(parents=True)
            path.write_text('{"ts":"01","reset_at":600,"used_percent":1,"tokens_in":10,"tokens_out":2}\n')
        self.config = (self.home / self.ledger).with_name("calibration.json")
        self.tools = Mock(side_effect=self.extract)
        self.ledger_reads = set()
        self.transfers = {}

    def extract(self, command, *, input, **kwargs):
        # Run the actual stdin program and forwarded arguments in separate homes.
        if command[0] == "ssh":
            home = self.peer
            start = command.index("peer.invalid")
            self.assertEqual(command[start + 1], "python3 -")
            args = command[start + 2:]
        else:
            self.assertEqual(command[:2], [sys.executable, "-"])
            home = self.home
            args = command[2:]
        text = kwargs.get("text", False)
        result = subprocess.run(
            [sys.executable, "-I", "-c", WATCH_EXTRACTOR, home.name, *args], cwd=home,
            env={"HOME": str(home), "PATH": ""}, timeout=5, check=True,
            input=input, text=text, capture_output=True,
        )
        # Historical CLIs send plain JSON even for peers.
        data = zlib.decompress(result.stdout) if "--compress" in args else result.stdout
        stderr = result.stderr if text else result.stderr.decode()
        if "opened ledger" in stderr.splitlines():
            self.ledger_reads.add(home.name)
        self.transfers.setdefault(home.name, []).extend(json.loads(data)["ledger"])
        return result.stdout

    def calibrate(self, *args):
        output = io.StringIO()
        script = str(ROOT / "skydive-calibrate")
        with ExitStack() as stack:
            stack.enter_context(patch.dict(os.environ, {"HOME": str(self.home), "PATH": ""}, clear=True))
            stack.enter_context(patch.object(sys, "argv", [script, *args]))
            stack.enter_context(redirect_stdout(output))
            stack.enter_context(patch("socket.gethostname", return_value="local"))
            stack.enter_context(patch("subprocess.check_output", self.tools))
            main = runpy.run_path(script)["main"]
            meter = Mock()
            meter.read.return_value = {"input": 80, "output": 5}
            # Interrupt only watch's sleep. Subprocess waits may also call time.sleep.
            main.__globals__.update(
                time=Mock(wraps=time, sleep=Mock(side_effect=KeyboardInterrupt)),
                fetch_account_usage=lambda: {"used_percent": 2, "reset_at": 600},
                SkydiveMeter=lambda: meter,
                read_skydive_tokens=meter.read,  # Replay older CLIs without a persistent meter.
            )
            self.assertEqual(main(), 0)
        return output.getvalue()

    def test_saved_estimate_never_collects(self):
        saved = '{"credits_per_pct_promax": 200}'
        self.config.write_text(saved)
        output = self.calibrate("--estimate", "100000", "10000", "--saved-rate")
        self.assertEqual(self.tools.call_count, 0)
        self.assertIn("0.0645%", output)
        self.assertEqual(self.config.read_text(), saved)

    def test_fresh_estimate_uses_peer_sessions_without_ledger(self):
        output = self.calibrate("--estimate", "100000", "10000")
        self.assertEqual(self.ledger_reads, set())
        self.assertEqual(self.transfers, {"local": [], "peer": []})
        self.assertIn("0.1290%", output)
        self.assertEqual(json.loads(self.config.read_text())["credits_per_pct_promax"], 100)

    def test_watch_skips_history_and_appends_one_sample(self):
        path = self.home / self.ledger
        original = path.read_text()
        self.calibrate("--watch", "--duration", "5")
        self.assertEqual(self.ledger_reads, set())
        self.assertEqual(self.transfers, {"local": [], "peer": []})
        self.assertEqual(json.loads(self.config.read_text())["credits_per_pct_promax"], 100)
        updated = path.read_text()
        self.assertTrue(updated.startswith(original))
        sample = json.loads(updated[len(original):])
        self.assertEqual((sample["tokens_in"], sample["tokens_out"], sample["used_percent"]), (80, 5, 2))

    def append_observation(self, home, **fields):
        with (home / self.ledger).open("a") as f:
            print(json.dumps(fields), file=f)

    def test_report_correlates_only_required_peer_fields(self):
        fields = dict(ts="02", reset_at=600, used_percent=2, tokens_in=80, tokens_out=5)
        self.append_observation(self.peer, **fields, voice="idle", extra="unused")
        report = json.loads(self.calibrate("--json"))["skydive_ledger"]
        self.assertEqual(self.ledger_reads, {"local", "peer"})
        self.assertEqual(self.transfers["peer"][-1], dict(fields, host="peer"))
        self.assertEqual(report["rows"], 3)
        self.assertEqual(report["crossings"][0]["hosts"], ["peer"])
        self.assertEqual(report["median_in_per_pct"], 70)
        self.assertEqual(report["median_out_per_pct"], 3)

    def test_report_counts_only_changes_after_peer_rejoins_window(self):
        self.append_observation(self.home, ts="02", reset_at=1200, used_percent=0, tokens_in=100, tokens_out=30)
        self.append_observation(self.peer, ts="03", reset_at=1200, used_percent=0, tokens_in=200, tokens_out=40)
        self.append_observation(self.home, ts="04", reset_at=1202, used_percent=0, tokens_in=130, tokens_out=34)
        self.append_observation(self.peer, ts="05", reset_at=1198, used_percent=1, tokens_in=270, tokens_out=43)

        report = json.loads(self.calibrate("--json"))["skydive_ledger"]
        self.assertEqual(report["rows"], 6)
        self.assertEqual(len(report["crossings"]), 1)
        self.assertEqual(report["crossings"][0]["hosts"], ["local", "peer"])
        self.assertEqual(report["median_in_per_pct"], 100)
        self.assertEqual(report["median_out_per_pct"], 7)

    def test_report_skips_crossing_without_post_reset_pair(self):
        self.append_observation(self.home, ts="02", reset_at=1200, used_percent=0)
        self.append_observation(self.peer, ts="03", reset_at=1200, used_percent=1, tokens_in=200, tokens_out=40)

        report = json.loads(self.calibrate("--json"))["skydive_ledger"]
        self.assertEqual(report["rows"], 4)
        self.assertEqual(report["crossings"], [])
        self.assertIsNone(report["median_in_per_pct"])
        self.assertIsNone(report["median_out_per_pct"])


if __name__ == "__main__":
    unittest.main()
