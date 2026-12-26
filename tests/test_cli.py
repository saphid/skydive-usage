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


class SavedRateTests(unittest.TestCase):
    def setUp(self):
        home = tempfile.TemporaryDirectory()
        self.addCleanup(home.cleanup)
        self.home = Path(home.name)
        self.config = self.home / ".local/state/skydive-usage/calibration.json"
        self.config.parent.mkdir(parents=True)

    def estimate(self):
        return subprocess.run(
            [sys.executable, str(ROOT / "skydive-calibrate"), "--estimate", "100000", "10000",
             "--saved-rate", "--cache-pct", "50"],
            env={"HOME": str(self.home), "PATH": os.defpath},
            text=True, capture_output=True, timeout=5,
        )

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
