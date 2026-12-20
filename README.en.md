# PotPlayer Auto Skip (potplayer-auto-skip)

Per-series automatic intro/outro skipping for PotPlayer, with optional cold-open and post-credits preservation. Zero dependencies — uses only the Windows built-in PowerShell, no plugins. Runs as a tray daemon; calibrate with global hotkeys, no manual typing.

[中文说明](README.md)

## Why

PotPlayer's built-in "skip playback" only supports one global fixed duration, must be re-entered for every show, and always cuts from 0:00 — destroying the cold open. This project talks to PotPlayer's official SDK window messages and remembers settings **per series (per folder)**:

- **A show needs exactly two times**: the intro time (`op_end`) and the outro time (`ed_start`), captured live with global hotkeys — no manual typing
- Advanced options: keep the cold open (skip only the OP), keep previews/end cards, per-episode overrides
- Manual seeking and resume-from-middle never trigger a skip; a resume position past the intro is never rewound

## Requirements

- Windows 10 / 11
- Windows PowerShell 5.1 (built in)
- PotPlayer (32/64-bit)

## Install

Run from an **elevated** PowerShell (Program Files needs it):

```powershell
git clone https://github.com/anaconda110/potplayer-auto-skip.git
cd potplayer-auto-skip\src
powershell -ExecutionPolicy Bypass -File .\install.ps1
```

Two locations:

| Path | Contents |
|---|---|
| `C:\Program Files\PotSkip` | daemon script, `learn-fp.ps1`, hidden launcher |
| `%LOCALAPPDATA%\PotSkip` | `skip.ini` (your calibration), `log.txt`, `fp\` (fingerprints) |

The daemon runs unelevated, so the config must live in a writable directory — Program Files is read-only for normal processes and hotkey captures would fail there.

Options: `-Dir <path>` (code), `-DataDir <path>` (config), `-NoAutostart`, `-NoStart`.
Uninstall with `uninstall.ps1`: it keeps code and data by default; `-DeleteFiles` removes the code, `-DeleteData` removes the config (backed up to `%TEMP%` first).

## Usage

A show needs exactly two times: the intro time and the outro time.

Play episode 1 of a new show (episodes before `apply_from` are never auto-skipped) and tap the global hotkeys:

| Moment | Key | Writes |
|---|---|---|
| OP just ended | `Ctrl+Alt+O` | `op_end` (intro time) — **O** = OP ends here |
| ED just started | `Ctrl+Alt+E` | `ed_start` (outro time) — **E** = ED starts here |

A tray balloon confirms each capture; values are written to `skip.ini` under the show's section automatically. From episode 2 on: every open lands right on the feature presentation, and the outro is skipped to the next episode. `Ctrl+Alt+S` pauses/resumes; the tray icon menu can quit the daemon; config edits apply instantly.

## Configuration

The file is `%LOCALAPPDATA%\PotSkip\skip.ini`. A show needs only two lines:

```ini
[My Show]
op_end = 2:15      ; intro time: every open jumps here (feature start)
ed_start = 22:10   ; outro time: from here, skip to the end
```

Times accept seconds or `h:mm:ss`. Edits apply instantly.

Every hotkey capture leaves the previous version as `skip.ini.bak` next to it — your calibration lives in that one file, so a bad edit or an accidental delete is recoverable.

### Advanced options (all optional)

- **Keep the cold open** (skip only the OP): add `op_start` — the cold open plays normally, and once playback crosses it the daemon jumps to `op_end`
- **Keep the preview / end card**: add `ed_end` (hotkey `Ctrl+Alt+Shift+E`); after `ed_start` the daemon lands there instead of the file end
- **The OP moves from episode to episode** (some episodes have a cold open, some do not): do not use fixed times, let the daemon find the OP by sound
  ```powershell
  cd "$env:ProgramFiles\PotSkip"      # code dir, learn-fp.ps1 lives here
  powershell -File .\learn-fp.ps1 -File "D:\Anime\Show\S01E01.mkv" -OpStart 0 -OpEnd 1:42
  ```
  (In the source checkout the script lives at `tools\learn-fp.ps1`; it finds `%LOCALAPPDATA%\PotSkip\skip.ini` on its own.)
  It cuts the `[op_start, op_end]` slice into a chromaprint fingerprint, stores it next to `skip.ini` as `fp\<show>.op.fp` and writes `op_fp` into the show's section. On every episode the daemon locates the OP inside the first `op_search` seconds (default 480), then jumps to its real end; a miss falls back to `op_start`/`op_end`. Requires `ffmpeg.exe` on `PATH`.
- **The ED moves from episode to episode**: use `ed_from_end` (hotkey `Ctrl+Alt+Shift+T`) — the daemon skips once the remaining time drops to N seconds, so extra previews, end cards and varying runtimes do not matter
  ```ini
  ed_from_end = 2:30
  ```
- **Per-episode overrides**: `[My Show\12]` matches files whose episode number is `12` (a real episode number, not a substring: `103` does not match `03`)
- **`apply_from`**: first episode to auto-skip (default `2`); **`paths.root`**: used to name sections captured by hotkeys
- **Custom hotkeys**: on conflicts, set them in the `[hotkeys]` section (restart the daemon afterwards):
  ```ini
  [hotkeys]
  op_end = Ctrl+Alt+O
  ed_start = Ctrl+Alt+E
  ed_end = Ctrl+Alt+Shift+E
  ed_tail = Ctrl+Alt+Shift+T
  toggle = Ctrl+Alt+S
  ```
  Ctrl/Alt/Shift/Win combined with letter/digit/F1-F24. Failed registrations (key taken by another app) are logged and reported in a tray balloon at startup.

See [config/skip.example.ini](config/skip.example.ini) for the fully annotated template.

## How it works

The daemon polls PotPlayer's official SDK window messages at 400 ms: `POT_GET_TOTAL_TIME` (0x5002), `POT_GET_CURRENT_TIME` (0x5004), `POT_SET_CURRENT_TIME` (0x5005) and `POT_GET_PLAYFILE_NAME` (0x6020, full path via WM_COPYDATA — used to match the show folder). Skips trigger only when playback *naturally crosses* a boundary between two adjacent samples, and only after one more sample confirms playback is still advancing — so manual seeks, a drag that lands inside the OP/ED, and resumes never misfire. Seeks land on the keyframe preceding the target (standard DirectShow behavior); a seek the player rejects (timeout, hiccup) is retried on the following ticks.

## Tests

```powershell
powershell -ExecutionPolicy Bypass -File tests\run-tests.ps1
```

## License

[MIT](LICENSE)
