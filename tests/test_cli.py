import runpy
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


if __name__ == "__main__":
    unittest.main()
