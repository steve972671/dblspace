# Changelog

## v2.1.0 - 2026-12-20

Python port (`dblspace.py`) of the v2.2 improvements from the Windows optimizer. `dblspace.ps1` is unchanged.

- Menu redraws in place when options are toggled; scan and run summaries stay visible above the menu.
- Scan shows one self-overwriting status line capped to the terminal width (`[12/340] Scanning: ... | Hits: 3 (~4.10 GB) | Elapsed: 00:42`).
- Plain Folder scan shows a live enumeration counter (`Preparing scan: enumerating video files... N found (MM:SS)`).
- New `[F] Force Refresh Radarr Audit` rebuilds the Radarr audit from the live Radarr API (cross-platform config.xml lookup, or `radarrConfigPath` / `radarrUrl` + `radarrApiKey`); scan source toggle moved from `[F]` to `[T]`.
- Multiple musical scores on silent films (1929 and earlier) are preserved; `score` removed from the commentary patterns and score/music-labeled tracks are protected from dub and extra-English removal.
- Removed the `[S]` subtitle filter; all embedded subtitles are always kept (`-map 0:s? -c:s copy`). Old subtitles-only plan entries are skipped.
- `[B] Commentary / Extra Eng` defaults to `ALL_EXTRA`.
- New `ALL_EXTRA` ranking: Atmos, then channels, then codec tier, then bitrate; `default` flag and track order are tiebreakers only.
- Minimum savings cutoff: `minSaveMB` (default 100) in config, or `--min-save-mb`.
- Hardened verification: embedded cover art (`attached_pic`) is not counted as video, the source file is re-checked with the same rules (old plans still verify), duration tolerance widened from 3 s to 6 s, and failures log detailed stats with whole seconds.
- Scan skips files already completed (done list, or logged `OK` / `SKIP_NO_SAVINGS`) before running `ffprobe`.
- Compact single-line ffmpeg progress (`-nostats -progress pipe:1`): `Encoding: 00:08:14 / 01:49:12 (7%) | 470 MB | 6.0x | Elapsed: 01:21`; upload progress is width-capped and shows elapsed time; whole seconds everywhere.
- Added `--version`.

## v2.0.2

- Skip mono FLAC conversion and abort swap when output is not smaller.

## v2.0.1

- Fix missing origLang default and preserve primary audio track.

## v2.0

- Cross-platform Python 3 port.
