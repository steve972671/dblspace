# Changelog

## v3.0.0 - 2026-12-25

Adds the Windows Notflix Tools suite next to the existing dblspace optimizer. `dblspace.py`, `dblspace.ps1`, and `dblspace.bat` are unchanged from v2.1.0.

- `Notflix_Tools.bat` / `Notflix_Tools.ps1`: menu launcher for the suite.
- `Notflix_Audio_Optimizer.ps1` (v2.2): Windows audio optimizer with the v2.1.0 feature set, an optional extra folder (`comedyPath`) that is scanned alongside the library, and shared retry/skip/menu error prompts. Library paths and `skipTitles` come from `notflix_audio_optimizer_config.json`; the defaults are empty. The temp folder goes on whichever fixed drive has the most free space.
- `Backup_Notflix_Movies.ps1`: non-destructive robocopy backup for letter-folder libraries, with Manual Approve, dry-run preview, per-section runs, and optional split destinations. Sources and destinations come from `notflix_tools_config.json`.
- `Notflix_FourWay_Compare.ps1`: read-only comparison of Plex, tinyMediaManager, Radarr, and the folders on disk. Plex library name, server URL, and folder layout are configurable.
- `remove_foreign_subs.ps1`: dry-run listing of subtitle files that are not English or Spanish. English or Spanish files are kept even if the name has another language code, and words from the movie title are not treated as a language.
- `Notflix_Junk_Removal.ps1`: dry-run listing of screenshots, release-site text files, samples, and trailers, without flagging movies whose titles contain those words.
- `Notflix_ErrorPrompt.ps1`: shared retry / skip / back-to-menu prompt.
- Added `notflix_tools_config.example.json` and `notflix_audio_optimizer_config.example.json`. Runtime configs, plans, logs, and reports are ignored by git.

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
