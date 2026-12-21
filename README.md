# dblspace

A lightweight, single-pass FFmpeg audio optimizer for Plex, Jellyfin, and Emby movie libraries, available as a cross-platform Python 3 script (`dblspace.py`, v2.1.0: Linux, macOS, Unraid, TrueNAS, Windows) and a Windows PowerShell script (`dblspace.ps1`).

Named in tribute to MS-DOS 6.0's `DBLSPACE.EXE`, **dblspace** reclaims tens to hundreds of gigabytes from large movie libraries **without ever re-encoding video**.

## Why dblspace instead of Tdarr?

Tdarr is great if you want an always-on Docker server transcoding video across worker nodes. If you just want a zero-setup tool that inspects your movie folder, tells you how many gigabytes you'll save up front, and cleans up bloated audio tracks in one safe pass, `dblspace` handles it with nothing more than Python or PowerShell plus FFmpeg.

## What it does (in one pass per file)

Every qualifying movie is read **once**, optimized in a single `ffmpeg` command, verified with `ffprobe`, and swapped back safely:

- **Strip foreign dubs** (`[A]`): Drops unwanted dubbed audio tracks while keeping your preferred languages (and preserving the primary/original language on foreign films).
- **Strip commentaries / redundant tracks** (`[B]`): Toggle between `COMMENTARY` (labeled commentary & audio description tracks only), `ALL_EXTRA` (default; keeps the single best English track), or `OFF`. In `ALL_EXTRA` the best English track is chosen by Atmos first, then channel count, then codec quality (lossless > E-AC-3 / DTS-HD HRA > DTS > AC-3 > AAC/Opus), then bitrate; the `default` flag and track order only break ties, so a better remaster is never lost to a weaker default track.
- **Convert lossless audio to EAC3** (`[C]`): Converts TrueHD, DTS-HD MA/HRA, FLAC, and PCM to channel-appropriate Dolby Digital Plus (`5.1/7.1 -> 640k`, `2.0 -> 256k`, `1.0 -> 192k`) while leaving video, chapters, and metadata untouched. Preserves TrueHD Atmos by default.
- **Silent-film scores preserved:** On silent-era films (1929 and earlier) only explicit commentary tracks are dropped, so multiple alternate musical scores are kept. Tracks labeled as a score / music / orchestra / piano accompaniment are never dropped as dubs or redundant English tracks.
- **Embedded subtitles are always kept** untouched.

## Safety & UX

- **Read-only dry-run scan (`[1]`)** measures real stream sizes with `ffprobe` and saves a sorted plan (largest savings first) before touching any file. Files already completed (listed in `dblspace_done.txt`, or logged as `OK` / `SKIP_NO_SAVINGS`) are skipped before `ffprobe`, and files whose estimated savings are below the minimum cutoff (`minSaveMB`, default 100 MB) are left out of the plan. Plain Folder mode shows a live enumeration counter, and scanning shows a single self-overwriting status line that fits the terminal width.
- **Radarr audit refresh (`[F]`)** rebuilds the Radarr audit JSON from the live Radarr API (reads Radarr's `config.xml` from the usual locations, or uses `radarrConfigPath` / `radarrUrl` + `radarrApiKey` from `config.json`; the API key is never printed or logged). `[T]` switches the scan source between Radarr audit and Plain Folder.
- **Manual Approve Mode (`[M]`)** is ON by default (`[Y]es / [N]o / [A]ll / [Q]uit`) so you can inspect kept/dropped/converted tracks before switching to Auto.
- **Verified atomic swap:** Writes to a local temp folder first (avoiding HDD head thrashing over SMB), verifies video count (embedded cover art is ignored), audio count, and duration (6 s tolerance) with `ffprobe`, uploads with live `%`, `MB/s` and elapsed progress, byte-verifies the staged file, and only deletes the original after the swap succeeds.
- **Free-space guard:** Checks free space (local drives, mounted shares, and UNC SMB shares) to skip files if temp or destination free space is under `file size + 2 GB`.
- **Clean console:** The menu redraws in place when you toggle options (scan and run summaries stay visible above it), `ffmpeg` runs with a compact single-line progress readout (`Encoding: 00:08:14 / 01:49:12 (7%) | 470 MB | 6.0x | Elapsed: 01:21`), and all timers use whole seconds.
- **Auto-resume & ETA:** Tracks completed files so restarts pick up where they left off, and calculates a byte-weighted total time remaining (ETA) from your rolling throughput.

## Requirements

- **Cross-platform (`dblspace.py`)**: Python 3.8+ (standard library only, no pip packages) on Linux, macOS, Unraid, TrueNAS, or Windows
- **Windows PowerShell (`dblspace.bat` / `dblspace.ps1`)**: Windows 10 / 11 (PowerShell 5.1+)
- `ffmpeg` and `ffprobe` on PATH (`sudo apt install ffmpeg`, `brew install ffmpeg`, or `winget install Gyan.FFmpeg`)

## Quick Start

1. Copy `config.example.json` to `config.json` and set your `libraryPath` (e.g. `/mnt/user/media/Movies`, `/Volumes/media/Movies`, `D:\Movies`, or a UNC share like `\\10.0.0.10\media\Movies`).
2. Start it:
   - Linux / macOS / Unraid / TrueNAS / Windows: `python3 dblspace.py`
   - Windows: double-click `dblspace.bat`
3. Press `[1]` to run a read-only scan and see your estimated space savings.
4. Press `[2]` to optimize (approve a few files with `Y`, then press `A` for Auto whenever you're ready).

### Command-line flags (`dblspace.py`)

| Flag | Description |
| --- | --- |
| `--scan` | Run the read-only scan, save the plan, and exit. |
| `--run` | Run the optimizer on the saved plan and exit (Manual Approve by default). |
| `--auto` | Disable Manual Approve mode (no per-file prompts). |
| `--min-save-mb MB` | Skip files whose estimated savings are below `MB` (default: `minSaveMB` in config, 100). |
| `--version` | Print the version and exit. |
| `--config PATH` | Use a `config.json` at `PATH` instead of the one next to the script. |

Both versions share the same `config.json` (the Windows `dblspace.ps1` is still the v1.0.x line and does not include the v2.1.0 features), `dblspace_plan.json`, `dblspace_done.txt`, and `dblspace.log`.

## Configuration (`config.json`)

| Key | Default | Description |
| --- | --- | --- |
| `libraryPath` | `""` | Root folder to scan in Plain Folder mode (local or UNC path). |
| `radarrAuditPath` | `""` | Optional custom Radarr audit JSON export for automatic original-language detection (expects `engWithForeignDubs`, `foreignOver2Tracks`, `engMultiEngOnly`, `losslessFiles` arrays of objects with `path`). |
| `skipTitles` | `[]` | Array of title substrings to never touch (e.g. `["Dr. Strangelove"]`). |
| `keepAudioLangs` | `["eng","en"]` | Audio language codes to retain. |
| `preserveAtmos` | `true` | Skip converting TrueHD Atmos tracks to preserve object height metadata. |
| `preserveTimestamp` | `false` | Restore original `LastWriteTime` after swapping. |
| `inPlaceTemp` | `false` | Write temp file in the movie's own folder instead of local SSD temp. |
| `defaultScanSource` | `"FOLDER"` | `"FOLDER"` (default) or `"RADARR"`. |
| `minOutputBytes` | `10485760` | Minimum output size for verification (10 MB). Outputs from originals already under this size skip the check. |
| `minSaveMB` | `100` | Minimum estimated savings (MB) for a file to be added to the scan plan. `0` disables the cutoff. |
| `radarrConfigPath` | `""` | Optional path to Radarr's `config.xml`, used by `[F]` Force Refresh Radarr Audit. |
| `radarrUrl` | `""` | Optional Radarr URL (e.g. `http://localhost:7878`) for `[F]`, used together with `radarrApiKey`. |
| `radarrApiKey` | `""` | Optional Radarr API key for `[F]` (never printed or logged). |

## License

MIT
