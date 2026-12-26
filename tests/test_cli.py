import json
import os
import runpy
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]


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
        sessions = self.home / ".codex/sessions"
        sessions.mkdir(parents=True)
        with (sessions / "session.jsonl").open("w") as f:
            print(json.dumps(dict(type="turn_context", payload=dict(model="gpt-6.3-astra"))), file=f)
            for pct in range(3):
                payload = dict(
                    type="token_count",
                    info=dict(total_token_usage=dict(input_tokens=500000 * pct)),
                    rate_limits=dict(plan_type="promax", primary=dict(used_percent=pct, resets_at=600)),
                )
                print(json.dumps(dict(timestamp=f"2026-12-10T00:00:0{pct}Z", type="event_msg", payload=payload)), file=f)

        ledger = self.config.with_name("token-calibration.jsonl")
        ledger.write_text('{"used_percent": 1, "reset_at": "invalid"}\n')
        result = self.calibrate("--local-only", "--estimate", "100000", "10000")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("0.1290%", result.stdout)
        self.assertEqual(json.loads(self.config.read_text())["credits_per_pct_promax"], 100)

    def test_extractor_sends_only_fields_needed_for_ledger_correlation(self):
        ledger = self.config.with_name("token-calibration.jsonl")
        fields = dict(ts="01", host="fixture", reset_at=600, used_percent=0, tokens_in=0, tokens_out=2)
        row = dict(fields, plan="pro", voice="idle", log_open=False, credits_balance=None, extra="unused")
        ledger.write_text(json.dumps(row) + '\n{"ts":"02"}\n')
        extractor = runpy.run_path(str(ROOT / "skydive-calibrate"))["REMOTE_EXTRACTOR"]
        raw = subprocess.check_output(
            [sys.executable, "-"], input=extractor, text=True, timeout=5,
            env={"HOME": str(self.home), "PATH": os.defpath},
        )
        payload = json.loads(raw)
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


if __name__ == "__main__":
    unittest.main()
