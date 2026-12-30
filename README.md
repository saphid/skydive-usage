# Skydive Usage

A tiny, native macOS widget (and CLI) that shows how much **Skydive / Codex** weekly usage you have left — tucked neatly into the bottom-left corner right beside your Dock, matched to your Dock's height.

![Skydive Usage nestled next to the macOS Dock](assets/dock-preview.png)

## Why?

`Skydive.app` polls your ChatGPT usage quota internally, but only surfaces a banner once you hit a warning or run out. **Skydive Usage** keeps a compact, always-visible meter down next to your Dock so you can see your remaining percentage and reset countdown at a glance without cluttering your screen or stealing focus.

## Features

- **Matches your Dock** — Dynamically matches the Dock's height and continuous glass corner radius, nestled cleanly into the bottom-left gap without overlapping Dock icons (auto-squishes into a square badge if the Dock gets wide).
- **Click & drag anywhere** — Drag the widget anywhere across your displays (position is remembered across restarts), or right-click → **Snap to Bottom-Left** to tuck it back beside the Dock.
- **Auto-hides in full screen** — Automatically disappears over native macOS Full-Screen Spaces and full-screen videos/apps, and reappears when you exit full screen (toggleable via **Hide in Full Screen** in the right-click or menu bar menu).
- **Click to expand upward** — Reveals your plan tier, exact local reset date/time, weekly cycle elapsed %, credits balance, model availability, and (when Skydive's Connection Log is open) live per-frame token totals + extrapolated fractional `%`.
- **Background token↔% calibration ledger** — Silently logs sanitized `(tokens_in, tokens_out, used_percent)` observations to `~/.local/state/skydive-usage/token-calibration.jsonl`; run `skydive-calibrate` to correlate across one or multiple Macs (`~/.config/skydive-usage/peers`).
- **Multi-monitor aware** — Right-click (or use the menu bar icon) to pin the bottom-left widget to any connected display.
- **Zero dependencies** — Pure Swift + SwiftUI + AppKit compiled locally with Apple's built-in `swiftc`, plus a zero-dependency Python 3 CLI (`skydive-usage`).
- **Read-only auth** — Reuses your existing local ChatGPT OAuth session (`~/.codex/auth.json`, `~/.codex-t3/auth.json`, or `$CODEX_HOME/auth.json`); never stores or transmits credentials anywhere else.

## Quick Install

```bash
curl -fsSL https://raw.githubusercontent.com/saphid/skydive-usage/main/install.sh | bash
```

Want it to launch automatically every time you log in?

```bash
curl -fsSL https://raw.githubusercontent.com/saphid/skydive-usage/main/install.sh | bash -s -- --login
```

This compiles `SkydiveUsage.app` natively on your Mac (~2 seconds, no Gatekeeper quarantine warning), installs it to `/Applications/SkydiveUsage.app`, installs the CLI to `~/.local/bin/skydive-usage`, and launches the widget immediately.

### Build from Source

```bash
git clone https://github.com/saphid/skydive-usage.git
cd skydive-usage
./build-app.sh
open SkydiveUsage.app
```

## CLI Usage

```bash
skydive-usage          # Full human-readable summary
skydive-usage --short  # One-liner: "95% left (resets in 6d 22h)"
skydive-usage --json   # Normalized JSON (no PII/tokens)
skydive-usage --raw    # Raw redacted API response
```

### Repeat token estimates

```bash
skydive-calibrate --estimate 100000 10000              # Refresh calibration and estimate
skydive-calibrate --estimate 200000 15000 --saved-rate # Reuse the saved Pro Max rate
```

`--saved-rate` reads the last Pro Max rate from `~/.local/state/skydive-usage/calibration.json`. It skips session logs, the ledger, and SSH, and leaves the file unchanged. The saved rate can be stale or the default if calibration had too few samples. Run without `--saved-rate` to refresh it or recover from a missing or invalid file.

Both commands use `--cache-pct` for the assumed share of cached input tokens (default 90%). Choose peers with `--hosts` or `--local-only` when refreshing.

Calibration queries up to four SSH peers at once after the local scan. It merges replies in the configured order and lists failed peers in the report.

Fresh estimates and `--watch` calculate rates from session logs without loading past ledger observations from any Mac. Watch still appends new observations. Run `skydive-calibrate` or `skydive-calibrate --json` to analyze the full ledger.

### Session history and retention

`skydive-calibrate` reads JSONL files in `sessions/` and `archived_sessions/` under both `~/.codex/` and `~/.codex-t3/` on each participating Mac. It includes token events dated **2026-12-08 or later** in calibration. Earlier events can be absent from a report even when the files are still on disk.

Skydive Usage has no session expiry or size limit. Calibration leaves the source files untouched, and build, install and uninstall scripts leave those directories alone. The widget and `--watch` record usage observations in `token-calibration.jsonl`. Neither that ledger nor the refreshed rates in `calibration.json` can restore conversations.

If you need six months of history, keep both active and archived sessions for at least six months in the tools that manage them. This project cannot enforce that period. To check Skydive's behavior offline, run `python3 -I tests/test_cli.py CalibrationTests.test_calibration_filters_events_but_preserves_session_files -v`. It checks file contents and modification times in a temporary home.

### Replay calibration tasks offline

Run `python3 -I tests/test_cli.py PeerCalibrationTests -v` to score a proposed change to `skydive-calibrate`. Give one point per passing task. These cases preserve the peer checks from [#3](https://github.com/saphid/skydive-usage/pull/3), [#4](https://github.com/saphid/skydive-usage/pull/4) and [#5](https://github.com/saphid/skydive-usage/pull/5).

| Task | What must hold |
| --- | --- |
| Reuse a saved rate | Estimate with 200 credits per point, leave the file unchanged and invoke no collectors. |
| Refresh an estimate | Recover 100 credits per point from the peer's session without opening either ledger. |
| Start watch | Refresh the same rate without reading history and append one sample to the local ledger. |
| Report a crossing | Transfer only correlation fields and attribute 70 input and 3 output tokens to the peer. |
| Rejoin after a quota reset | Count only changes within the new window. The two Macs contribute 100 input and 7 output tokens in total. |
| Skip an unmeasurable crossing | Report no crossing or medians when neither Mac has two token readings since the reset. |

The tests create temporary homes, configure one synthetic peer and run the CLI's Python extractor locally in place of SSH. Account and meter readings are synthetic. This scores code behavior, including extractor file opens and returned rows. It doesn't measure model behavior, network transport or live sampling.

To replay a historical baseline in a full clone, copy the current test file into a temporary directory and supply just the older CLI. The revision below passes only the saved-rate task. Use `54670a3` for three passes or `0dfe63d` for four. The latter fails both reset tasks.

```bash
(
  replay=$(mktemp -d) || exit 1
  trap 'rm -rf "$replay"' EXIT
  mkdir "$replay/tests" &&
  cp tests/test_cli.py "$replay/tests/" &&
  git show 25682e2:skydive-calibrate > "$replay/skydive-calibrate" &&
  python3 -I "$replay/tests/test_cli.py" PeerCalibrationTests -v
)
```

## How It Works

Skydive shares your unified ChatGPT/Codex usage quota via the same endpoint and headers `Skydive.app` uses:

```text
GET https://chatgpt.com/backend-api/wham/usage
Authorization: Bearer <oauth access_token>
ChatGPT-Account-ID: <account_id>
originator: Codex Desktop
OAI-App-Brand: chatgpt
x-openai-codex-pricing-chooser: 1
```

The app polls every 60 seconds (and on click/refresh) and renders `100 - rate_limit.primary_window.used_percent`, `reset_after_seconds`, `secondary_window` (if present), `credits`, and `model_usage`.

## Requirements

- macOS 14+ (Apple Silicon or Intel)
- Xcode Command Line Tools (`xcode-select --install`) for building
- Signed-in Codex / Skydive ChatGPT session (`~/.codex/auth.json` or `$CODEX_HOME/auth.json`)

## Uninstall

```bash
curl -fsSL https://raw.githubusercontent.com/saphid/skydive-usage/main/uninstall.sh | bash
```

## License

MIT

## Session history

The menu bar shows this Mac’s session state alongside the shared account percentage. Expand the widget for a scrollable list of observed start and end times. The meter never launches Skydive, starts voice, opens the Connection Log or sends session commands. Its quota refresh is independent of the session observer.

Once per second, the observer checks for a running Skydive app. If present, it reads the enabled state of Session → Stop Skydive using macOS Accessibility. A paused microphone can still mean an open session. When the menu is unreadable, the state is Unknown. Allow Skydive Usage in System Settings → Privacy & Security → Accessibility to enable that reading. The meter never requests that permission automatically.

Times are observations, not server billing records. Short sessions between samples can be missed. A monitoring gap, restart or lost session signal may leave an unknown end. History stays in `~/.local/state/skydive-usage/sessions.json`. On first use, a local `legacy-transitions.log` in that folder can supply older Sydney-time voice state transitions. Connection attempts without observed Listening or Working are marked separately.

Run the offline tests with `swiftc SessionHistory.swift tests/SessionHistoryTests.swift -o /tmp/session-tests && /tmp/session-tests`.
