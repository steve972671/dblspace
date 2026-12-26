# dblspace

A lightweight, single-pass FFmpeg audio optimizer for Plex, Jellyfin, and Emby movie libraries, available as a cross-platform Python 3 script (`dblspace.py`: Linux, macOS, Unraid, TrueNAS, Windows) and a Windows PowerShell script (`dblspace.ps1`). Since v3.0.0 the repository also includes a Windows tool suite: a newer Windows audio optimizer plus a menu launcher, a non-destructive backup, a four-way library comparison, foreign subtitle cleanup, and junk removal. See [Notflix Tools suite (Windows)](#notflix-tools-suite-windows).

Inspired by DoubleSpace, and named in tribute to MS-DOS 6.0's `DBLSPACE.EXE`, **dblspace** reclaims tens to hundreds of gigabytes from large movie libraries **without ever re-encoding video**.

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

1. Copy `config.example.json` to `config.json` and set your `libraryPath` (e.g. `/mnt/user/media/Movies`, `/Volumes/media/Movies`, `D:\Movies`, or a UNC share like `\\server\media\Movies`).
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
| `skipTitles` | `[]` | Array of title substrings to never touch (e.g. `["Some Movie Title"]`). |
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

## Notflix Tools suite (Windows)

A set of Windows PowerShell tools that sit next to dblspace. Double-click `Notflix_Tools.bat` to open the menu:

- `[1]` Audio optimizer (`Notflix_Audio_Optimizer.ps1`, v2.2): the Windows optimizer with the v2.1.0 improvements (live progress, Radarr audit refresh, silent-film scores preserved, `minSaveMB`), plus an optional extra folder scan.
- `[2]` Backup (`Backup_Notflix_Movies.ps1`): non-destructive robocopy backup of a movie library that is organized in letter folders (`a` ... `z`). It never deletes anything at the destination. Manual Approve mode (default) scans for new or updated folders, lets you approve them up front, then copies the approved batch. A dry-run preview shows what would copy.
- `[3]` Comparison (`Notflix_FourWay_Compare.ps1`): read-only comparison of your Plex movie library, a tinyMediaManager export, Radarr's movie list, and the folders on disk. It reports missing or mismatched items, folders with two or more video files, multi-part file names, missing `poster.jpg`, and leftovers. It does not rename, delete, import, or change settings.
- `[4]` Foreign subtitles and junk removal, both dry runs by default:
  - `remove_foreign_subs.ps1` lists subtitle files (`.srt .sub .idx .ass .ssa .vtt .sup`) that are not English or Spanish. English or Spanish files are kept even when the name also has another language code. Words that belong to the movie title are not treated as a language, so `The Italian Job.srt` is kept, while a repeated title word used as the language tag, as in `The French Connection.french.srt`, is marked for deletion. Files with no language tag are kept.
  - `Notflix_Junk_Removal.ps1` flags screenshots, release-site `.txt` files, sample videos, and trailer videos. A movie is not treated as junk just because its title contains words like Trailer or Screen.
  - Add `-Go` to either script to actually delete the files it marked. Without `-Go` nothing is deleted.
- `[Q]` Quit

Each tool can also be started on its own with its `.bat` file or `.ps1` script. `Notflix_ErrorPrompt.ps1` is shared: when something goes wrong, the tool asks whether to retry, skip, or go back to the menu.

### Suite setup

1. Copy `notflix_tools_config.example.json` to `notflix_tools_config.json` and set your folders.
2. Copy `notflix_audio_optimizer_config.example.json` to `notflix_audio_optimizer_config.json` and set `libraryPath` for the suite's audio optimizer.
3. Double-click `Notflix_Tools.bat`.

Paths can be local folders or UNC shares. Nothing is hard-coded to a particular machine.

| Key | Default | Description |
| --- | --- | --- |
| `libraryPath` | `""` | Movie library folder. Used by backup, comparison, subtitle cleanup, and junk removal. |
| `comedyPath` | `""` | Optional extra folder (for example comedy specials). When set, subtitle cleanup and junk removal scan it too, backup can include it, and comparison checks it against Plex. Leave empty to skip. |
| `backup.sourceMovies` | `libraryPath` | Movie library root that holds the letter folders. |
| `backup.destination` | `""` | Backup folder. Each letter folder is copied to a folder of the same name inside it. |
| `backup.destinationAS`, `backup.destinationTZ`, `backup.destinationNumbers`, `backup.destinationComedy` | `""` | Optional separate destinations for A-S, T-Z, the numbers folder, and comedy specials, if the backup is split across drives. |
| `backup.numbersFolder` | `"123456789"` | Folder for titles that start with a number. Skipped when it does not exist; set to `""` to disable. |
| `backup.sourceComedy`, `backup.destinationComedy` | `""` | Optional comedy specials source and its backup folder. |
| `compare.moviesRoot` | parent of `libraryPath` when `comedyPath` is set, otherwise `libraryPath` | Folder listed for the disk comparison. App paths are made relative to it. |
| `compare.movieLibraryFolder` | derived | Subfolder of `moviesRoot` that holds the movies. Blank means `moviesRoot` itself. |
| `compare.comedyFolder` | derived from `comedyPath` | Subfolder of `moviesRoot` that holds comedy specials. |
| `compare.useLetterFolders` | `false` | `true` if movies are stored in letter folders under the movie library. |
| `compare.plexUrl` | `"http://127.0.0.1:32400"` | Plex server URL. |
| `compare.plexLibraryName` | `""` | Plex movie library name. Blank uses the server's only movie library. |
| `compare.plexPreferencesPath` | `""` | Optional extra Plex `Preferences.xml` to read the Plex token from, for example on a network share. |
| `compare.radarrConfigPath` | `%ProgramData%\Radarr\config.xml` | Radarr `config.xml`, read at runtime for the API key. |
| `compare.tmmHome`, `compare.tmmData` | `%LOCALAPPDATA%\Programs\tinyMediaManagerV5`, `%APPDATA%\tinyMediaManager` | tinyMediaManager program and data folders. |
| `compare.mappedDrive` | `""` | Optional mapped drive letter that points at the movies root, for example `"M:"`. |

The comparison reads the Plex token at runtime from the local Plex registry keys or the local `Preferences.xml`, and the Radarr API key at runtime from Radarr's `config.xml`. Neither is printed or logged. The suite's audio optimizer picks its temp folder on whichever fixed drive has the most free space.

Runtime files the suite writes (configs, plans, logs, reports, the Radarr audit) are listed in `.gitignore`.

## License

MIT
