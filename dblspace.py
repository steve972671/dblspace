#!/usr/bin/env python3
"""
dblspace v2.1.0 - One-pass FFmpeg audio optimizer for Plex / Jellyfin / Emby libraries.

Cross-platform (Linux / macOS / Unraid / TrueNAS / Windows), Python 3.8+ standard
library only. v2.1.0 ports the v2.2 improvements of the Windows optimizer and shares the same
config.json, dblspace_plan.json, dblspace_done.txt and dblspace.log files.

Reclaims storage without re-encoding video by combining audio track stripping
(foreign dubs, commentaries, redundant tracks) and lossless-to-EAC3 conversion into a single streaming FFmpeg pass per file.
"""

import argparse
import glob
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time
import threading
import urllib.error
import urllib.request
import uuid
import xml.etree.ElementTree as ET
from datetime import datetime

VERSION = "2.1.0"
MB = 1024 * 1024
GB = 1024 * MB

SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
PLAN_PATH = os.path.join(SCRIPT_DIR, "dblspace_plan.json")
DONE_PATH = os.path.join(SCRIPT_DIR, "dblspace_done.txt")
LOG_PATH = os.path.join(SCRIPT_DIR, "dblspace.log")

# ISO 639-1 / 639-2 language codes used when Radarr original-language metadata is available
LANG_MAP = {
    "english": ["eng", "en"], "japanese": ["jpn", "ja"], "french": ["fre", "fra", "fr"],
    "chinese": ["chi", "zho", "cmn", "yue", "zh"], "cantonese": ["yue", "chi", "zho", "zh"],
    "mandarin": ["cmn", "chi", "zho", "zh"], "spanish": ["spa", "es"], "german": ["ger", "deu", "de"],
    "italian": ["ita", "it"], "korean": ["kor", "ko"], "russian": ["rus", "ru"],
    "swedish": ["swe", "sv"], "danish": ["dan", "da"], "norwegian": ["nor", "nob", "nno", "no"],
    "polish": ["pol", "pl"], "czech": ["cze", "ces", "cs"], "portuguese": ["por", "pt"],
    "dutch": ["dut", "nld", "nl"], "turkish": ["tur", "tr"], "persian": ["per", "fas", "fa"],
    "arabic": ["ara", "ar"], "greek": ["gre", "ell", "el"], "hungarian": ["hun", "hu"],
    "finnish": ["fin", "fi"], "romanian": ["rum", "ron", "ro"], "thai": ["tha", "th"],
    "vietnamese": ["vie", "vi"], "hebrew": ["heb", "he"], "ukrainian": ["ukr", "uk"],
    "serbian": ["srp", "sr"], "croatian": ["hrv", "hr"], "catalan": ["cat", "ca"],
    "indonesian": ["ind", "id"], "icelandic": ["ice", "isl", "is"], "bulgarian": ["bul", "bg"],
    "slovak": ["slo", "slk", "sk"],
}

# Patterns commonly used in track titles for commentary / descriptive audio
# 'score' removed from commentary list: alternate musical scores (esp. silent films) are content, not commentary
COMM_REGEX = re.compile(
    r"commentary|director|cast|crew|critic|historian|isolated|descriptive|"
    r"description|visually impaired|blind|trivia|bonus|interview|making", re.I)
SCORE_REGEX = re.compile(
    r"\b(score|music|musical|organ|piano|orchestra|quintet|quartet|ensemble|accompaniment|"
    r"soundtrack|symphony|alloy orchestra|mont alto)\b", re.I)
SILENT_ERA_END = 1929
FOLDER_RE = re.compile(r"^(.+?)\s*\((\d{4})\)")
VIDEO_EXTS = (".mkv", ".mp4", ".m4v", ".mov")

DEFAULT_CFG = {
    "libraryPath": "",
    "radarrAuditPath": "",
    "skipTitles": [],
    "keepAudioLangs": ["eng", "en"],
    "keepSubtitleLangs": ["eng", "en", "spa", "es", "und"],
    "preserveAtmos": True,
    "preserveTimestamp": False,
    "inPlaceTemp": False,
    "defaultScanSource": "FOLDER",
    "minOutputBytes": 10 * MB,   # outputs smaller than this fail verification (real files only)
    "minSaveMB": 100,            # skip plan entries whose estimated savings are below this (0 = no cutoff)
    "radarrConfigPath": "",      # optional path to Radarr's config.xml (used by [F] Force Refresh)
    "radarrUrl": "",             # optional Radarr URL (e.g. http://localhost:7878) for [F]
    "radarrApiKey": "",          # optional Radarr API key for [F] (never printed or logged)
}


class State:
    def __init__(self):
        self.cfg = dict(DEFAULT_CFG)
        self.scan_source = "FOLDER"
        self.foreign = True
        self.commentary = "ALL_EXTRA"    # COMMENTARY | ALL_EXTRA | OFF
        self.lossless = True
        self.manual = True
        self.ffmpeg = None
        self.ffprobe = None


S = State()


def load_config(path):
    if not os.path.isfile(path):
        return
    try:
        with open(path, encoding="utf-8-sig") as f:
            loaded = json.load(f)
        for k in ("libraryPath", "radarrAuditPath", "defaultScanSource", "radarrConfigPath",
                  "radarrUrl", "radarrApiKey"):
            if loaded.get(k):
                S.cfg[k] = str(loaded[k])
        for k in ("skipTitles", "keepAudioLangs", "keepSubtitleLangs"):
            if loaded.get(k) is not None:
                S.cfg[k] = list(loaded[k])
        for k in ("preserveAtmos", "preserveTimestamp", "inPlaceTemp"):
            if loaded.get(k) is not None:
                S.cfg[k] = bool(loaded[k])
        if loaded.get("minOutputBytes") is not None:
            S.cfg["minOutputBytes"] = int(loaded["minOutputBytes"])
        if loaded.get("minSaveMB") is not None:
            S.cfg["minSaveMB"] = max(0, int(loaded["minSaveMB"]))
    except Exception:
        print("WARNING: Could not parse %s, falling back to defaults." % path)


def find_tool(name):
    p = shutil.which(name)
    if p:
        return p
    if os.name == "nt":  # standard WinGet package directories
        base = os.path.join(os.environ.get("LOCALAPPDATA", ""), "Microsoft", "WinGet", "Packages")
        for root, _dirs, files in os.walk(base):
            if name + ".exe" in files:
                return os.path.join(root, name + ".exe")
    return None


def log_line(msg):
    try:
        with open(LOG_PATH, "a", encoding="utf-8") as f:
            f.write("%s %s\n" % (datetime.now().strftime("%Y-%m-%d %H:%M:%S"), msg))
    except OSError:
        pass


def should_skip_title(title):
    t = (title or "").lower()
    return any(s and s.lower() in t for s in S.cfg["skipTitles"])


def fmt_span(sec):
    sec = int(max(0, sec))
    h, rem = divmod(sec, 3600)
    m, s = divmod(rem, 60)
    return "%02d:%02d:%02d" % (h, m, s) if h else "%02d:%02d" % (m, s)


# ---- single-line, width-capped status readout (overwrites itself, never wraps) ----
_status_active = False


def term_width():
    try:
        w = shutil.get_terminal_size((120, 24)).columns
    except Exception:
        w = 120
    return (w - 1) if w > 20 else 119


def write_status(text):
    global _status_active
    w = term_width()
    if len(text) > w:
        text = text[:w]
    sys.stdout.write("\r" + text.ljust(w))
    sys.stdout.flush()
    _status_active = True


def clear_status():
    global _status_active
    if _status_active:
        w = term_width()
        sys.stdout.write("\r" + (" " * w) + "\r")
        sys.stdout.flush()
        _status_active = False


def clear_screen():
    if not sys.stdout.isatty():
        return
    if os.name == "nt":
        os.system("cls")
    else:
        sys.stdout.write("\033[2J\033[H")
        sys.stdout.flush()


def is_real_video(st):
    """True for actual video streams; False for embedded cover art (attached_pic)."""
    if st.get("codec_type") != "video":
        return False
    return (st.get("disposition") or {}).get("attached_pic") != 1


def free_space(path):
    """Free bytes available on the volume holding path (works on local disks and network mounts)."""
    try:
        return shutil.disk_usage(path).free
    except OSError:
        return -1


def ask(prompt):
    try:
        return input(prompt + " ").strip()
    except EOFError:
        return "Q"


def probe(path):
    try:
        r = subprocess.run([S.ffprobe, "-v", "quiet", "-print_format", "json",
                            "-show_streams", "-show_format", "--", path],
                           stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
        if r.returncode != 0 or not r.stdout.strip():
            return None
        return json.loads(r.stdout.decode("utf-8", "replace"))
    except Exception:
        return None


def tag(st, name):
    tags = st.get("tags") or {}
    for k, v in tags.items():
        if k.lower() == name:
            return str(v)
    return ""


def to_int(v, default=0):
    try:
        return int(v)
    except (TypeError, ValueError):
        return default


def to_float(v, default=0.0):
    try:
        return float(v)
    except (TypeError, ValueError):
        return default


# Estimate audio stream size from MKV NUMBER_OF_BYTES tag, stream bit_rate, or codec fallback
def track_bytes(st, dur):
    for k, v in (st.get("tags") or {}).items():
        if k.upper().startswith("NUMBER_OF_BYTES") and str(v).isdigit():
            return int(v)
    br = str(st.get("bit_rate", ""))
    if br.isdigit() and dur > 0:
        return int(float(br) * dur / 8.0)
    cn = st.get("codec_name", "")
    pr = st.get("profile", "") or ""
    ch = to_int(st.get("channels"), 2)
    if re.search(r"truehd|mlp", cn):
        kbps = 3200
    elif cn == "flac":
        kbps = 2600 if ch >= 6 else 1100
    elif cn.startswith("pcm"):
        kbps = 4600 if ch >= 6 else (1536 if ch == 2 else 1152)
    elif cn == "dts":
        kbps = 2800 if re.search(r"MA|HRA", pr) else 1500
    elif cn == "eac3":
        kbps = 640
    elif cn == "ac3":
        kbps = 448 if ch >= 6 else 192
    elif re.search(r"aac|opus|mp3|vorbis", cn):
        kbps = 320 if ch >= 6 else 128
    else:
        kbps = 384
    return int(kbps * 1000.0 * (dur if dur > 0 else 6000) / 8.0)


def is_lossless(st):
    cn = st.get("codec_name", "")
    pr = st.get("profile", "") or ""
    ch = to_int(st.get("channels"), 2)
    if cn == "flac" and ch <= 1:
        return False  # mono FLAC is already tiny (~160-260 kbps)
    return bool(re.match(r"^(truehd|mlp|flac|pcm_)", cn)) or (cn == "dts" and bool(re.search(r"MA|HRA", pr)))


# Channel-aware EAC3 target bitrates (transparent quality for soundbars and AVRs)
def target_spec(ch):
    if ch >= 6:
        return 6, 640, "EAC3 5.1 640k"
    if ch >= 3:
        return ch, 448, "EAC3 %dch 448k" % ch
    if ch == 2:
        return 2, 256, "EAC3 2.0 256k"
    return 1, 192, "EAC3 1.0 192k"


def codec_tier(cn, pr):
    """Quality tier used to rank competing English tracks (higher = better)."""
    if re.match(r"^(truehd|mlp|flac|pcm_)", cn):
        return 80
    if cn == "dts":
        if re.search("MA", pr):
            return 80
        if re.search("HRA", pr):
            return 60
        return 55
    if cn == "eac3":
        return 60
    if cn == "ac3":
        return 40
    if cn in ("aac", "opus"):
        return 25
    return 10


def rank_score(ch, cn, pr, est_kbps, is_atmos, is_def, a_idx, is_comm):
    """ALL_EXTRA ranking: Atmos > channels > codec tier > bitrate; default flag / track order
    are tiebreakers only; commentary is pushed to the bottom."""
    br_bonus = min(30, int(max(0.0, est_kbps) // 50))
    score = ch * 100 + codec_tier(cn, pr) + br_bonus
    if is_atmos:
        score += 500
    if is_def:
        score += 5
    if a_idx == 0:
        score += 2
    if is_comm:
        score -= 10000
    return score


def local_temp_dir():
    d = os.path.join(tempfile.gettempdir(), "dblspaceTemp")
    os.makedirs(d, exist_ok=True)
    return d


def path_key(p):
    return os.path.normcase(os.path.normpath(p))


def load_plan():
    with open(PLAN_PATH, encoding="utf-8-sig") as f:
        data = json.load(f)
    if data is None:
        return []
    if isinstance(data, dict):   # PowerShell writes a bare object for a single-item plan
        return [data]
    return list(data)


# ---------------------------------------------------------------- SCAN

def enumerate_video_files(root):
    """Recursive enumeration with a live counter so large libraries visibly make progress."""
    found = []
    t0 = time.time()
    last = -1.0
    seen = 0
    errs = [0]

    def on_err(_e):
        errs[0] += 1

    def show(force=False):
        nonlocal last
        now = time.time()
        if force or now - last >= 0.3:
            last = now
            write_status("Preparing scan: enumerating video files... %s found (%s)" % (
                "{:,}".format(len(found)), fmt_span(now - t0)))

    show(True)
    for dirpath, _dirs, files in os.walk(root, onerror=on_err):
        for fn in files:
            seen += 1
            if fn.lower().endswith(VIDEO_EXTS) and ".opt_tmp" not in fn and ".opt_bak" not in fn:
                found.append((dirpath, fn))
            if seen % 100 == 0:
                show()
        show()
    clear_status()
    print("Enumerated %s video files under %s in %s" % ("{:,}".format(len(found)), root, fmt_span(time.time() - t0)))
    if errs[0]:
        print("  (%d folder(s) could not be read and were skipped)" % errs[0])
    return found


def gather_candidates():
    cands = []
    if S.scan_source == "RADARR":
        ap = S.cfg["radarrAuditPath"]
        if not ap or not os.path.isfile(ap):
            print("Radarr audit JSON not found: %s" % ap)
            return None
        with open(ap, encoding="utf-8-sig") as f:
            audit = json.load(f)
        by_path = {}

        def add(x):
            if not x.get("path"):
                return
            k = x["path"].lower()
            if k not in by_path:
                by_path[k] = {
                    "path": x["path"], "title": x.get("title") or "", "year": to_int(x.get("year")),
                    "origLang": str(x["origLang"]) if x.get("origLang") else "Unknown",
                    "rt": to_float(x.get("rt"), 100), "codecHint": str(x["codec"]) if x.get("codec") else "",
                }
            else:
                c = by_path[k]
                if x.get("codec") and not c["codecHint"]:
                    c["codecHint"] = str(x["codec"])
                if x.get("origLang") and (c["origLang"] == "Unknown" or (c["origLang"] == "English" and x["origLang"] != "English")):
                    c["origLang"] = str(x["origLang"])

        if S.foreign:
            for key in ("engWithForeignDubs", "foreignOver2Tracks"):
                for x in audit.get(key) or []:
                    add(x)
        if S.commentary != "OFF":
            for x in audit.get("engMultiEngOnly") or []:
                add(x)
        if S.lossless:
            for x in audit.get("losslessFiles") or []:
                add(x)
        cands = list(by_path.values())
    else:
        root = S.cfg["libraryPath"]
        if not root:
            root = ask("Enter media library folder path (local or //server/share):").strip('"')
            S.cfg["libraryPath"] = root
        if not os.path.isdir(root):
            print("Library path not found: %s" % root)
            return None
        print("\nPreparing scan: enumerating video files under %s ..." % root)
        for dirpath, fn in enumerate_video_files(root):
            t = os.path.splitext(fn)[0]
            y = 0
            m = FOLDER_RE.match(os.path.basename(dirpath))
            if m:
                t, y = m.group(1).strip(), int(m.group(2))
            cands.append({"path": os.path.join(dirpath, fn), "title": t, "year": y,
                          "origLang": "Unknown", "rt": 100, "codecHint": ""})
    cands.sort(key=lambda c: (str(c["title"]).lower(), c["year"]))
    return cands


def analyze(info, m):
    """Apply Rules A/B/C to one probed file. Returns a plan entry dict, None if clean,
    or 'NOAUDIO'."""
    streams = info.get("streams") or []
    fmt = info.get("format") or {}
    dur = to_float(fmt.get("duration"), m["rt"] * 60)
    v_count = sum(1 for s in streams if is_real_video(s))
    a_streams = [s for s in streams if s.get("codec_type") == "audio"]
    if not a_streams:
        return "NOAUDIO"

    orig_lower = str(m["origLang"]).lower()
    orig_codes = LANG_MAP.get(orig_lower, [])
    keep_audio = list(S.cfg["keepAudioLangs"])
    yr = to_int(m.get("year"))
    is_silent_era = 0 < yr <= SILENT_ERA_END

    tracks = []
    for a_idx, st in enumerate(a_streams):
        lang = tag(st, "language").lower() or "und"
        tt = tag(st, "title")
        cn = st.get("codec_name", "")
        pr = st.get("profile", "") or ""
        ch = to_int(st.get("channels"), 2)
        disp = st.get("disposition") or {}
        is_comm = bool(COMM_REGEX.search(tt)) or disp.get("comment") == 1 or disp.get("visual_impaired") == 1
        is_score = (not is_comm) and bool(SCORE_REGEX.search(tt))
        is_def = disp.get("default") == 1
        is_atmos = S.cfg["preserveAtmos"] and (
            "Atmos" in pr or bool(re.search("Atmos", tt, re.I)) or
            (bool(re.search("Atmos", m["codecHint"], re.I)) and cn == "truehd"))
        tb = track_bytes(st, dur)
        est_kbps = (tb * 8.0) / (dur * 1000.0) if dur > 0 else 0
        score = rank_score(ch, cn, pr, est_kbps, is_atmos, is_def, a_idx, is_comm)
        label = "%s/%s/%dch" % (lang, cn, ch)
        if pr:
            label += " (%s)" % pr
        if tt:
            label += " [%s]" % tt
        tracks.append({"aIdx": a_idx, "lang": lang, "channels": ch, "isComm": is_comm,
                       "isScore": is_score,
                       "isLL": is_lossless(st), "isAtmos": is_atmos, "score": score,
                       "bytes": tb, "label": label, "keep": True,
                       "dropReason": "", "convert": False, "targetCh": 0, "targetKbps": 0,
                       "targetLabel": ""})

    def kept():
        return [t for t in tracks if t["keep"]]

    def best(cands):
        return sorted(cands, key=lambda t: (-t["score"], t["aIdx"]))[0] if cands else None

    # --- RULE A: Strip foreign dubs ---
    # Only count NON-commentary tracks when deciding whether a preferred/allowed language exists,
    # so a foreign film whose only English track is a commentary never loses its original audio.
    # Silent-era films are skipped here entirely (their alternate scores must survive).
    if S.foreign and len(tracks) > 1 and not is_silent_era:
        primary = next((t for t in tracks if not t["isComm"]), tracks[0])
        primary_lang = primary["lang"]
        if orig_lower == "english":
            if any(t["lang"] in keep_audio and not t["isComm"] for t in tracks):
                # Always preserve primary (Track 0 non-commentary) language so mislabeled foreign films keep native audio
                allowed = keep_audio + [primary_lang]
                for t in tracks:
                    if t["lang"] not in allowed and not t["isScore"]:
                        t["keep"], t["dropReason"] = False, "foreign dub"
        elif orig_codes:
            allowed = orig_codes + keep_audio + [primary_lang]
            if any(t["lang"] in allowed and not t["isComm"] for t in tracks):
                for t in tracks:
                    if t["lang"] not in allowed and not t["isScore"]:
                        t["keep"], t["dropReason"] = False, "extra dub"
        elif orig_lower == "unknown":
            # Plain folder mode or missing origLang: preserve first non-commentary track's language + keepAudioLangs + untagged
            allowed = [primary_lang] + keep_audio + ["und"]
            for t in tracks:
                if t["lang"] not in allowed and not t["isScore"]:
                    t["keep"], t["dropReason"] = False, "extra dub"

    # Safety: never drop every audio track, and never leave only commentary if a non-commentary track exists
    if not kept():
        tracks[0]["keep"], tracks[0]["dropReason"] = True, ""
    if any(not t["isComm"] for t in tracks) and not any(t["keep"] and not t["isComm"] for t in tracks):
        bm = best([t for t in tracks if not t["isComm"]])
        if bm:
            bm["keep"], bm["dropReason"] = True, ""

    # --- RULE B: Strip commentary / redundant English tracks ---
    kept_now = kept()

    def drop_comms(lst):
        if any(not t["isComm"] for t in lst):
            for t in lst:
                if t["isComm"]:
                    t["keep"], t["dropReason"] = False, "commentary"

    if is_silent_era:
        # Silent-era films often carry several alternate musical scores: only drop explicit commentary tracks
        if S.commentary != "OFF" and len(kept_now) > 1:
            drop_comms(kept_now)
    elif S.commentary == "COMMENTARY" and len(kept_now) > 1:
        drop_comms(kept_now)
    elif S.commentary == "ALL_EXTRA" and len(kept_now) > 1:
        eng = [t for t in kept_now if t["lang"] in ("eng", "en", "und") and not t["isScore"]]
        if len(eng) > 1:
            be = best(eng)
            for t in eng:
                if t["aIdx"] != be["aIdx"]:
                    t["keep"] = False
                    t["dropReason"] = "commentary" if t["isComm"] else "extra eng"
        drop_comms(kept())

    if not kept():
        tracks[0]["keep"], tracks[0]["dropReason"] = True, ""

    # --- RULE C: Convert lossless codecs on KEPT tracks to EAC3 ---
    kept_list, drop_list = kept(), [t for t in tracks if not t["keep"]]
    conv_count = 0
    est_save = sum(d["bytes"] for d in drop_list)
    if S.lossless:
        for k in kept_list:
            if k["isLL"] and not k["isAtmos"]:
                ch, kbps, lbl = target_spec(k["channels"])
                diff = k["bytes"] - int(kbps * 1000.0 * dur / 8.0)
                if diff > 0:
                    k.update(convert=True, targetCh=ch, targetKbps=kbps, targetLabel=lbl)
                    est_save += diff
                    conv_count += 1

    # All embedded subtitles are always kept untouched (no subtitle filtering).
    if not drop_list and conv_count == 0:
        return None

    if drop_list and conv_count:
        mode = "STRIP+CONVERT"
    elif drop_list:
        mode = "STRIP"
    else:
        mode = "CONVERT"

    return {
        "title": m["title"], "year": m["year"], "path": m["path"],
        "origSize": os.path.getsize(m["path"]), "dur": dur, "vCount": v_count, "mode": mode,
        "kept": [{"aIdx": k["aIdx"], "action": "convert" if k["convert"] else "copy",
                  "ch": k["targetCh"], "kbps": k["targetKbps"], "targetLabel": k["targetLabel"],
                  "label": k["label"]} for k in kept_list],
        "dropped": [{"aIdx": d["aIdx"], "reason": d["dropReason"], "label": d["label"]} for d in drop_list],
        "estSaveBytes": est_save,
        "_conv": conv_count,
    }


def run_scan():
    if not S.foreign and S.commentary == "OFF" and not S.lossless:
        print("\nAll rules are OFF. Enable at least one rule first.")
        return None
    cands = gather_candidates()
    if cands is None:
        return None
    log_line("=== dblspace Scan started | Source=%s | Foreign=%s | Comm=%s | Lossless=%s | minSaveMB=%s ===" % (
        S.scan_source, S.foreign, S.commentary, S.lossless, S.cfg["minSaveMB"]))
    print("\nScanning %d unique movies with ffprobe (read-only)..." % len(cands))
    t0 = time.time()
    plan = []
    missing = probe_err = skipped_fav = already_clean = combo = done_skipped = below_min = 0
    min_save = int(S.cfg["minSaveMB"])
    completed_paths, completed_titles = get_completed()
    hit_bytes = 0
    for i, m in enumerate(cands, 1):
        write_status("[%d/%d] Scanning: %s (%s) | Hits: %d (~%.2f GB) | Elapsed: %s" % (
            i, len(cands), m["title"], m["year"], len(plan), hit_bytes / GB, fmt_span(time.time() - t0)))
        if should_skip_title(m["title"]):
            log_line("SKIP_PROTECTED | %s (%s)" % (m["title"], m["year"]))
            skipped_fav += 1
            continue
        # Skip files already completed (done list or OK / SKIP_NO_SAVINGS in the log) before ffprobe
        if path_key(m["path"]) in completed_paths or ("%s (%s)" % (m["title"], m["year"])).lower() in completed_titles:
            done_skipped += 1
            continue
        if not os.path.isfile(m["path"]):
            log_line("MISSING | %s (%s) | %s" % (m["title"], m["year"], m["path"]))
            missing += 1
            continue
        info = probe(m["path"])
        if info is None:
            log_line("PROBE_ERROR | %s (%s) | %s" % (m["title"], m["year"], m["path"]))
            probe_err += 1
            continue
        entry = analyze(info, m)
        if entry == "NOAUDIO" or entry is None:
            already_clean += 1
            continue
        if min_save > 0 and entry["estSaveBytes"] < min_save * MB:
            below_min += 1
            continue
        conv = entry.pop("_conv")
        if entry["mode"] == "STRIP+CONVERT":
            combo += 1
        hit_bytes += entry["estSaveBytes"]
        plan.append(entry)
        log_line("PLAN | %s | %s (%s) | drop=%d conv=%d | estSaveMB=%.0f" % (
            entry["mode"], m["title"], m["year"], len(entry["dropped"]), conv,
            entry["estSaveBytes"] / MB))

    clear_status()
    plan.sort(key=lambda e: -e["estSaveBytes"])
    with open(PLAN_PATH, "w", encoding="utf-8") as f:
        json.dump(plan, f, indent=2, ensure_ascii=False)
    tot = sum(e["estSaveBytes"] for e in plan) / GB
    print("\n================ DBLSPACE SCAN SUMMARY ================")
    print("  Unique movies scanned : %d  (elapsed %s)" % (len(cands), fmt_span(time.time() - t0)))
    print("  Files to optimize     : %d  (%d get BOTH strip + convert in 1 pass!)" % (len(plan), combo))
    print("  Already clean/skipped : %d  (Protected: %d, Missing: %d, ProbeErr: %d)" % (
        already_clean, skipped_fav, missing, probe_err))
    print("  Already completed     : %d  (in done list or logged OK / SKIP_NO_SAVINGS)" % done_skipped)
    print("  Below min savings     : %d  (under %d MB)" % (below_min, min_save))
    print("  Estimated space saved : ~%.2f GB  (min cutoff: %d MB)" % (tot, min_save))
    print("  Plan saved to         : %s" % PLAN_PATH)
    print("=======================================================")
    return plan


# ---------------------------------------------------------------- OPTIMIZE

def get_completed():
    paths, titles = set(), set()
    if os.path.isfile(DONE_PATH):
        with open(DONE_PATH, encoding="utf-8-sig", errors="replace") as f:
            for line in f:
                if line.strip():
                    paths.add(path_key(line.strip()))
    if os.path.isfile(LOG_PATH):
        with open(LOG_PATH, encoding="utf-8-sig", errors="replace") as f:
            for line in f:
                mm = re.match(r"^\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2} (?:OK|SKIP_NO_SAVINGS) \| [^|]+ \| ([^|]+) \|", line)
                if mm:
                    titles.add(mm.group(1).strip().lower())
    return paths, titles


def copy_with_progress(src, dst):
    """Buffered 4 MB stream copy with live percentage, MB/s and whole-second elapsed feedback."""
    total = os.path.getsize(src)
    copied = 0
    t0 = last = time.time()
    buf = 4 * MB
    with open(src, "rb") as fi, open(dst, "wb") as fo:
        while True:
            chunk = fi.read(buf)
            if not chunk:
                break
            fo.write(chunk)
            copied += len(chunk)
            now = time.time()
            if now - last >= 0.4 or copied == total:
                last = now
                pct = copied * 100.0 / total if total else 100
                mbps = (copied / MB) / (now - t0) if now - t0 > 0.05 else 0
                write_status("  Uploading: %5.1f%% (%.2f / %.2f GB) | %.1f MB/s | Elapsed: %s" % (
                    pct, copied / GB, total / GB, mbps, fmt_span(now - t0)))
        fo.flush()
        os.fsync(fo.fileno())
    try:
        shutil.copystat(src, dst)
    except OSError:
        pass
    clear_status()


def remove_quiet(p):
    try:
        if p and os.path.exists(p):
            os.remove(p)
    except OSError:
        pass


def run_ffmpeg_with_progress(args, total_dur):
    """Run ffmpeg with -progress output parsed into one compact, width-capped status line.
    Returns (exit_code, stderr_text)."""
    proc = subprocess.Popen(args, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    err_buf = []

    def drain():
        try:
            err_buf.append(proc.stderr.read())
        except Exception:
            pass

    th = threading.Thread(target=drain, daemon=True)
    th.start()
    tot_str = fmt_span(total_dur) if total_dur and total_dur > 0 else "??:??"
    cur_sec, cur_bytes, cur_speed = 0.0, 0, "..."
    t0 = time.time()
    try:
        for raw in proc.stdout:
            ln = raw.decode("utf-8", "replace").strip()
            mm = re.match(r"^out_time=(\d+):(\d{2}):(\d{2})", ln)
            if mm:
                cur_sec = int(mm.group(1)) * 3600 + int(mm.group(2)) * 60 + int(mm.group(3))
                continue
            if ln.startswith("out_time_us=") or ln.startswith("out_time_ms="):
                v = ln.split("=", 1)[1]
                if cur_sec == 0 and v.lstrip("-").isdigit() and int(v) > 0:
                    cur_sec = int(v) / 1e6
                continue
            mm = re.match(r"^total_size=(\d+)", ln)
            if mm:
                cur_bytes = int(mm.group(1))
                continue
            mm = re.match(r"^speed=\s*(\S+)", ln)
            if mm:
                sp = mm.group(1)
                sm = re.match(r"^([\d.]+)x$", sp)
                if sm:
                    cur_speed = "%.1fx" % float(sm.group(1))
                elif sp != "N/A":
                    cur_speed = sp
                continue
            if ln in ("progress=continue", "progress=end"):
                pct = min(100, int(cur_sec * 100.0 / total_dur)) if total_dur and total_dur > 0 else 0
                sz = "%.2f GB" % (cur_bytes / GB) if cur_bytes >= GB else "%d MB" % int(cur_bytes / MB)
                write_status("  Encoding: %s / %s (%d%%) | %s | %s | Elapsed: %s" % (
                    fmt_span(cur_sec), tot_str, pct, sz, cur_speed, fmt_span(time.time() - t0)))
        rc = proc.wait()
    except BaseException:
        try:
            proc.kill()
            proc.wait()
        except Exception:
            pass
        clear_status()
        raise
    finally:
        th.join(timeout=5)
        try:
            proc.stdout.close()
            proc.stderr.close()
        except Exception:
            pass
    clear_status()
    err = b"".join(e for e in err_buf if e).decode("utf-8", "replace")
    return rc, err


def verify_output(local_out, path, p, expected_a, orig_size):
    """Verify the optimized file. Returns (ok, detail). Cover-art (attached_pic) streams are not
    counted as video, and the ORIGINAL on disk is re-probed with the same rules so plans built by
    older versions (which counted cover art in vCount) still verify. Duration tolerance is 6 s."""
    new_size = os.path.getsize(local_out)
    v_info = probe(local_out)
    if v_info is None:
        return False, "ffprobe could not read the output file (size=%d)" % new_size
    vs = v_info.get("streams") or []
    new_v = sum(1 for s in vs if is_real_video(s))
    new_v_all = sum(1 for s in vs if s.get("codec_type") == "video")
    new_a = sum(1 for s in vs if s.get("codec_type") == "audio")
    new_dur = to_float((v_info.get("format") or {}).get("duration"))
    dur_diff = abs(new_dur - to_float(p.get("dur")))

    exp_v = to_int(p.get("vCount"))
    exp_v_all = -1
    o_info = probe(path)
    if o_info is not None:
        os_ = o_info.get("streams") or []
        exp_v = sum(1 for s in os_ if is_real_video(s))
        exp_v_all = sum(1 for s in os_ if s.get("codec_type") == "video")
        src_dur = to_float((o_info.get("format") or {}).get("duration"))
        if src_dur > 0:
            dur_diff = min(dur_diff, abs(new_dur - src_dur))

    min_bytes = int(S.cfg["minOutputBytes"])
    # Small originals (e.g. short clips) legitimately produce small outputs
    size_ok = new_size > min_bytes or (orig_size <= min_bytes and new_size > 0)
    v_match = (new_v == exp_v) or (exp_v_all >= 0 and new_v_all == exp_v_all) or (new_v_all == to_int(p.get("vCount")))
    detail = "v=%d/%d (allVideo out=%d src=%d plan=%s) a=%d/%d durDiff=%ds size=%d" % (
        new_v, exp_v, new_v_all, exp_v_all, p.get("vCount"), new_a, expected_a, int(round(dur_diff)), new_size)
    ok = v_match and new_a == expected_a and dur_diff < 6.0 and size_ok
    return ok, detail


def run_optimize():
    if not os.path.isfile(PLAN_PATH):
        print("\nNo scan plan found. Run [1] Dry-Run SCAN first.")
        return
    try:
        plan = load_plan()
    except Exception as e:
        print("\nCould not read plan: %s" % e)
        return
    if not plan:
        print("\nPlan is empty. Nothing to optimize.")
        return

    done_paths, done_titles = get_completed()
    temp_dir = local_temp_dir()

    # Clean any stale temp files left by an earlier interrupted run
    stale = [os.path.join(temp_dir, f) for f in os.listdir(temp_dir)
             if f.startswith("opt_") and os.path.isfile(os.path.join(temp_dir, f))]
    if S.cfg["inPlaceTemp"]:
        for p in plan:
            d = os.path.dirname(p["path"])
            if os.path.isdir(d):
                stale += [os.path.join(d, f) for f in os.listdir(d) if ".opt_tmp" in f]
        stale = list(dict.fromkeys(stale))
    if stale:
        gb = sum(os.path.getsize(f) for f in stale if os.path.exists(f)) / GB
        for f in stale:
            remove_quiet(f)
        print("Cleaned %d stale temp file(s) (%.2f GB)" % (len(stale), gb))

    def is_done(p):
        return path_key(p["path"]) in done_paths or ("%s (%s)" % (p["title"], p["year"])).lower() in done_titles

    # Total remaining bytes across unfinished files for the byte-weighted ETA
    remaining = sum(int(p["origSize"]) for p in plan if not is_done(p))

    session_t0 = time.time()
    processed_bytes = 0
    processed_sec = 0.0
    print("\nTemp mode         : %s" % ("IN-PLACE (same folder)" if S.cfg["inPlaceTemp"] else "LOCAL (%s)" % temp_dir))
    print("Files in plan     : %d  (already done: %d, remaining volume: %.1f GB)" % (
        len(plan), len(done_titles), remaining / GB))
    print("Manual Approve    : %s" % ("ON" if S.manual else "OFF (AUTO)"))
    log_line("=== dblspace Optimize started | files=%d | manual=%s | temp=%s ===" % (len(plan), S.manual, temp_dir))

    done = resumed = skipped = failed = 0
    total_saved = 0

    for idx, p in enumerate(plan, 1):
        path = p["path"]
        title_key = "%s (%s)" % (p["title"], p["year"])
        orig_size = int(p["origSize"])
        if is_done(p):
            resumed += 1
            print("[%d/%d] AUTO-RESUME SKIP (already done): %s" % (idx, len(plan), title_key))
            continue
        if not os.path.isfile(path):
            print("\n[%d/%d] MISSING: %s" % (idx, len(plan), path))
            remaining -= orig_size
            skipped += 1
            continue

        kept_items = p.get("kept") or []
        if isinstance(kept_items, dict):
            kept_items = [kept_items]
        drop_items = p.get("dropped") or []
        if isinstance(drop_items, dict):
            drop_items = [drop_items]
        expected_a = len(kept_items)
        plan_convs = sum(1 for k in kept_items if k.get("action") == "convert")
        if p.get("mode") == "SUBS" or (not drop_items and plan_convs == 0):
            # Old plan entry that would only strip subtitles: never re-copy a whole movie just for that
            print("[%d/%d] SKIP (subtitles-only entry from an older plan; re-run [1] to rebuild): %s" % (
                idx, len(plan), title_key))
            log_line("SKIP_SUBS_ONLY | %s" % title_key)
            remaining = max(0, remaining - orig_size)
            skipped += 1
            continue

        print("\n------------------------------------------------------------------")
        print("[%d/%d] %s  [%s]  (%.2f GB, est -%.0f MB)" % (
            idx, len(plan), title_key, p.get("mode"), orig_size / GB, int(p.get("estSaveBytes", 0)) / MB))
        for k in kept_items:
            if k.get("action") == "convert":
                print("   CONVERT -> %-14s : %s" % (k.get("targetLabel", ""), k.get("label", "")))
            else:
                print("   KEEP    [COPY]         : %s" % k.get("label", ""))
        for d in drop_items:
            print("   DROP    [%-11s]  : %s" % (d.get("reason", ""), d.get("label", "")))

        if S.manual:
            ans = ask("Optimize this file? [Y]es / [N]o / [A]ll (Auto) / [Q]uit:").upper()
            if ans == "Q":
                print("Stopped by user.")
                break
            if ans == "A":
                S.manual = False
                print("Switched to AUTO mode for remaining files.")
            elif ans != "Y":
                print("Skipped.")
                remaining -= orig_size
                skipped += 1
                continue

        base, ext = os.path.splitext(path)
        ext_l = ext.lower()
        is_mp4 = ext_l in (".mp4", ".m4v", ".mov")
        d = os.path.dirname(path)
        stage_out = base + ".opt_tmp" + ext
        bak_path = base + ".opt_bak" + ext
        local_out = stage_out if S.cfg["inPlaceTemp"] else os.path.join(temp_dir, "opt_" + uuid.uuid4().hex[:8] + ext)

        orig_stat = None
        if S.cfg["preserveTimestamp"]:
            try:
                orig_stat = os.stat(path)
            except OSError:
                pass

        work_dir = d if S.cfg["inPlaceTemp"] else temp_dir
        temp_free = free_space(work_dir)
        need = orig_size + 2 * GB
        if 0 <= temp_free < need:
            print("  SKIP (low workspace space: %.1f GB free, need %.1f GB)" % (temp_free / GB, need / GB))
            log_line("SKIP_LOW_TEMP | %s | freeGB=%.1f" % (title_key, temp_free / GB))
            remaining -= orig_size
            skipped += 1
            continue

        # Build single-pass ffmpeg command (video + ALL embedded subtitles copied untouched)
        args = [S.ffmpeg, "-hide_banner", "-loglevel", "error", "-nostats", "-progress", "pipe:1",
                "-y", "-i", path, "-map", "0:v"]
        for k in kept_items:
            args += ["-map", "0:a:%s" % k["aIdx"]]
        args += ["-map", "0:s?"]
        if not is_mp4:
            args += ["-map", "0:t?"]
        args += ["-map_metadata", "0", "-map_chapters", "0", "-c:v", "copy", "-c:s", "copy"]
        if not is_mp4:
            args += ["-c:t", "copy"]
        for out_a, k in enumerate(kept_items):
            if k.get("action") == "convert":
                args += ["-c:a:%d" % out_a, "eac3", "-ac:a:%d" % out_a, str(k["ch"]),
                         "-b:a:%d" % out_a, "%dk" % int(k["kbps"])]
            else:
                args += ["-c:a:%d" % out_a, "copy"]
        if is_mp4:
            args += ["-movflags", "+faststart"]
        args.append(local_out)

        total_t0 = proc_t0 = time.time()
        print("  Running single-pass ffmpeg...")
        rc, ff_err = run_ffmpeg_with_progress(args, to_float(p.get("dur")))
        if rc != 0 or not os.path.isfile(local_out):
            if ff_err.strip():
                print("  " + ff_err.strip().replace("\n", "\n  "))
            print("  FAILED (ffmpeg exit %d). Original untouched." % rc)
            log_line("FAIL_FFMPEG | %s | rc=%d" % (title_key, rc))
            remove_quiet(local_out)
            remaining -= orig_size
            failed += 1
            continue

        # Verify video count (excluding cover art), audio count, duration, and non-trivial file size
        print("  Verifying output with ffprobe...")
        v_ok, v_detail = verify_output(local_out, path, p, expected_a, orig_size)
        new_size = os.path.getsize(local_out)
        if not v_ok:
            print("  VERIFY FAILED: %s" % v_detail)
        proc_sec = time.time() - proc_t0
        if not v_ok:
            log_line("FAIL_VERIFY | %s | VERIFY FAILED: %s" % (title_key, v_detail))
            remove_quiet(local_out)
            remaining -= orig_size
            failed += 1
            continue
        if new_size >= orig_size:
            grow_mb = (new_size - orig_size) / MB
            print("  SKIP (not smaller: +%.1f MB) - keeping original untouched" % grow_mb)
            log_line("SKIP_NO_SAVINGS | %s | %s | diff=+%.1fMB" % (p["mode"], title_key, grow_mb))
            remove_quiet(local_out)
            with open(DONE_PATH, "a", encoding="utf-8") as df:
                df.write(path + "\n")
            done_paths.add(path_key(path))
            done_titles.add(title_key.lower())
            remaining = max(0, remaining - orig_size)
            skipped += 1
            continue

        # Staged atomic swap: upload -> byte-verify -> rename original to .bak -> move new into place -> remove .bak
        xfer_t0 = time.time()
        try:
            if not S.cfg["inPlaceTemp"]:
                dest_free = free_space(d)
                if 0 <= dest_free < new_size + 2 * GB:
                    raise IOError("Low destination space: %.1f GB free, need %.1f GB" % (
                        dest_free / GB, (new_size + 2 * GB) / GB))
                copy_with_progress(local_out, stage_out)
                stage_size = os.path.getsize(stage_out)
                if stage_size != new_size:
                    raise IOError("Byte mismatch after upload (%d != %d)" % (stage_size, new_size))
            os.replace(path, bak_path)
            try:
                os.replace(stage_out, path)
            except BaseException:
                os.replace(bak_path, path)   # roll back original filename if final move fails
                raise
            if orig_stat is not None:
                try:
                    os.utime(path, ns=(orig_stat.st_atime_ns, orig_stat.st_mtime_ns))
                except OSError:
                    pass
            remove_quiet(bak_path)
            if not S.cfg["inPlaceTemp"]:
                remove_quiet(local_out)
            xfer_sec = time.time() - xfer_t0
            total_sec = time.time() - total_t0

            saved = orig_size - new_size
            total_saved += saved
            done += 1
            processed_bytes += orig_size
            processed_sec += total_sec
            remaining = max(0, remaining - orig_size)
            mbps = (new_size / MB) / xfer_sec if (not S.cfg["inPlaceTemp"] and xfer_sec > 0.1) else 0
            eta = "n/a"
            if processed_bytes > 0 and processed_sec > 1:
                eta = fmt_span(remaining / (processed_bytes / processed_sec))

            with open(DONE_PATH, "a", encoding="utf-8") as f:
                f.write(path + "\n")
            done_paths.add(path_key(path))
            done_titles.add(title_key.lower())

            print("  DONE | Proc: %s | Xfer: %s (%.1f MB/s) | Total: %s | Session: %s | ETA: ~%s" % (
                fmt_span(proc_sec), fmt_span(xfer_sec), mbps, fmt_span(total_sec),
                fmt_span(time.time() - session_t0), eta))
            print("  Saved: %.1f MB  (Session total: %.2f GB)" % (saved / MB, total_saved / GB))
            log_line("OK | %s | %s | savedMB=%.1f | proc=%s | xfer=%s (%.1fMB/s) | total=%s | eta=%s" % (
                p.get("mode"), title_key, saved / MB, fmt_span(proc_sec), fmt_span(xfer_sec), mbps,
                fmt_span(total_sec), eta))
        except (OSError, KeyboardInterrupt) as e:
            print("  SWAP FAILED: %s. Original preserved." % e)
            log_line("FAIL_SWAP | %s | %s" % (title_key, e))
            remove_quiet(stage_out)
            if not S.cfg["inPlaceTemp"]:
                remove_quiet(local_out)
            remaining -= orig_size
            failed += 1
            if isinstance(e, KeyboardInterrupt):
                raise

    print("\n================ DBLSPACE FINISHED =================")
    print("  Optimized     : %d  (Auto-resumed skipped: %d)" % (done, resumed))
    print("  Manual Skip   : %d" % skipped)
    print("  Failed        : %d" % failed)
    print("  Session Saved : %.2f GB" % (total_saved / GB))
    print("  Session Time  : %s" % fmt_span(time.time() - session_t0))
    print("  Log           : %s" % LOG_PATH)
    print("====================================================")


# ---------------------------------------------------------------- RADARR AUDIT REFRESH

def radarr_config_candidates():
    c = []
    if S.cfg.get("radarrConfigPath"):
        c.append(S.cfg["radarrConfigPath"])
    if os.name == "nt":
        c.append(os.path.join(os.environ.get("ProgramData", r"C:\ProgramData"), "Radarr", "config.xml"))
    else:
        home = os.path.expanduser("~")
        c += [os.path.join(home, ".config", "Radarr", "config.xml"),
              "/var/lib/radarr/.config/Radarr/config.xml",
              "/var/lib/radarr/config.xml",
              "/config/config.xml",
              os.path.join(home, "Library", "Application Support", "Radarr", "config.xml")]
        c += sorted(glob.glob("/home/*/.config/Radarr/config.xml"))
    out = []
    for x in c:
        if x not in out:
            out.append(x)
    return out


def read_radarr_settings():
    """Return (url, api_key, error). Config values radarrUrl / radarrApiKey win; otherwise read
    Radarr's config.xml from common locations. The API key is never printed or logged."""
    url = S.cfg.get("radarrUrl") or ""
    key = S.cfg.get("radarrApiKey") or ""
    if url and key:
        return url.rstrip("/"), key, None
    denied = []
    tried = []
    for cp in radarr_config_candidates():
        if not os.path.isfile(cp):
            continue
        tried.append(cp)
        try:
            root = ET.parse(cp).getroot()
        except PermissionError:
            denied.append(cp)
            continue
        except (OSError, ET.ParseError) as e:
            if isinstance(e, OSError) and getattr(e, "errno", None) == 13:
                denied.append(cp)
            continue
        key = key or (root.findtext("ApiKey") or "").strip()
        if not url:
            port = (root.findtext("Port") or "7878").strip() or "7878"
            base = (root.findtext("UrlBase") or "").strip().strip("/")
            ssl_on = (root.findtext("EnableSsl") or "").strip().lower() == "true"
            ssl_port = (root.findtext("SslPort") or "9898").strip() or "9898"
            url = ("https://127.0.0.1:%s" % ssl_port) if ssl_on else ("http://127.0.0.1:%s" % port)
            if base:
                url += "/" + base
        break
    if not key:
        if denied:
            return None, None, "permission denied reading %s (run as administrator/root, or set radarrUrl + radarrApiKey in config.json)" % denied[0]
        return None, None, "no Radarr API key found (looked for %s; or set radarrUrl + radarrApiKey in config.json)" % (
            ", ".join(tried) if tried else "Radarr config.xml in the usual locations")
    return (url or "http://127.0.0.1:7878").rstrip("/"), key, None


def build_radarr_audit(movies):
    """Classify Radarr /api/v3/movie records into the audit buckets the scanner reads."""
    eng, forn, multi, ll = [], [], [], []
    with_file = 0
    eng_codes = ("eng", "en", "english")
    lossless_rx = re.compile(r"truehd|dts-hd ma|dts-hd master|dts-hd hra|dtshd|flac|pcm|lpcm", re.I)
    for m in movies:
        if not isinstance(m, dict) or not m.get("hasFile") or not m.get("movieFile"):
            continue
        with_file += 1
        mf = m["movieFile"]
        mi = mf.get("mediaInfo") or {}
        ol = m.get("originalLanguage") or {}
        orig = str(ol.get("name")) if isinstance(ol, dict) and ol.get("name") else "Unknown"
        rt = 100.0
        if mi.get("runTime"):
            parts = str(mi["runTime"]).split(":")
            try:
                if len(parts) == 3:
                    rt = float(parts[0]) * 60 + float(parts[1]) + float(parts[2]) / 60
                elif len(parts) == 2:
                    rt = float(parts[0]) + float(parts[1]) / 60
                elif len(parts) == 1:
                    rt = float(parts[0])
            except ValueError:
                pass
        if rt <= 0:
            rt = 100.0
        langs = []
        if mi.get("audioLanguages"):
            langs = [x.strip() for x in re.split(r"[/,;]", str(mi["audioLanguages"]).lower()) if x.strip()]
        sc = to_int(mi.get("audioStreamCount"))
        if sc <= 0:
            sc = len(langs)
        codec = str(mi.get("audioCodec") or "")
        item = {"title": str(m.get("title") or ""), "year": m.get("year"), "path": str(mf.get("path") or ""),
                "origLang": orig, "rt": round(rt, 2), "codec": codec, "streams": sc, "langs": ",".join(langs)}
        is_eng = orig == "English"
        foreign = [x for x in langs if x not in eng_codes and x not in ("und", "unknown", "")]
        engl = [x for x in langs if x in eng_codes]
        if is_eng and foreign:
            eng.append(item)
        if not is_eng and orig != "Unknown" and sc >= 3:
            forn.append(item)
        if is_eng and not foreign and (len(engl) >= 2 or (sc >= 2 and not langs)):
            multi.append(item)
        if lossless_rx.search(codec):
            ll.append(item)
    obj = {"generatedAt": datetime.now().strftime("%Y-%m-%d %H:%M:%S"), "totalMoviesWithFile": with_file,
           "engWithForeignDubs": eng, "foreignOver2Tracks": forn, "engMultiEngOnly": multi, "losslessFiles": ll}
    summary = ("Refreshed Radarr audit: %d movies with files | lossless %d | English w/ foreign dubs %d | "
               "foreign w/ 3+ tracks %d | multi-English %d" % (with_file, len(ll), len(eng), len(forn), len(multi)))
    return obj, summary


def refresh_radarr_audit():
    """Rebuild the Radarr audit JSON from the live Radarr API."""
    out_path = S.cfg["radarrAuditPath"] or os.path.join(SCRIPT_DIR, "dblspace_radarr_audit.json")
    print("\nRefreshing Radarr audit -> %s ..." % out_path)
    log_line("=== Radarr audit refresh started ===")
    url, key, err = read_radarr_settings()
    if err:
        print("  ERROR: %s" % err)
        log_line("RADARR_REFRESH_FAIL | %s" % err)
        return False
    try:
        req = urllib.request.Request(url + "/api/v3/movie", headers={"X-Api-Key": key})
        if url.lower().startswith("https"):
            import ssl
            ctx = ssl._create_unverified_context()
            resp = urllib.request.urlopen(req, timeout=300, context=ctx)
        else:
            resp = urllib.request.urlopen(req, timeout=300)
        with resp:
            movies = json.loads(resp.read().decode("utf-8", "replace"))
        if isinstance(movies, dict):
            movies = [movies]
    except Exception as e:
        msg = str(e).replace(key, "***") if key else str(e)
        print("  ERROR: Could not query Radarr API: %s" % msg)
        log_line("RADARR_REFRESH_FAIL | api: %s" % msg)
        return False
    finally:
        key = None
    try:
        obj, summary = build_radarr_audit(movies)
        tmp = out_path + ".tmp"
        with open(tmp, "w", encoding="utf-8") as f:
            json.dump(obj, f, indent=2, ensure_ascii=False)
        os.replace(tmp, out_path)
    except Exception as e:
        print("  ERROR: Could not write audit: %s" % e)
        log_line("RADARR_REFRESH_FAIL | write: %s" % e)
        return False
    S.cfg["radarrAuditPath"] = out_path
    print("  %s" % summary)
    log_line("RADARR_REFRESH_OK | %s" % summary)
    return True


# ---------------------------------------------------------------- MENU

def menu():
    clear_menu = True
    menu_status = ""
    while True:
        if clear_menu:
            clear_screen()
        clear_menu = True
        ap = S.cfg["radarrAuditPath"]
        if S.scan_source == "RADARR":
            src = "RADARR AUDIT (%s)" % ap
            try:
                if ap and os.path.isfile(ap):
                    src += " (audit from %s)" % datetime.fromtimestamp(os.path.getmtime(ap)).strftime("%b %d %H:%M")
            except OSError:
                pass
        elif S.cfg["libraryPath"]:
            src = "PLAIN FOLDER (%s)" % S.cfg["libraryPath"]
        else:
            src = "PLAIN FOLDER (prompt on scan)"
        print("\n================================================================")
        print("  DBLSPACE v%s - One-Pass Media Audio Optimizer (cross-platform)" % VERSION)
        print("================================================================")
        if menu_status:
            print("  %s" % menu_status)
            print("----------------------------------------------------------------")
        menu_status = ""
        print("  [T] Scan Source              : %s" % src)
        print("  [A] Strip Foreign Dubs       : %s" % ("ON" if S.foreign else "OFF"))
        print("  [B] Commentary / Extra Eng   : %s" % S.commentary)
        print("  [C] Lossless -> EAC3         : %s  (preserves Atmos: %s)" % (
            "ON" if S.lossless else "OFF", "YES" if S.cfg["preserveAtmos"] else "NO"))
        print("  [M] Manual Approve Mode      : %s" % ("ON (Y/N/A/Q)" if S.manual else "OFF (AUTO)"))
        print("  Min savings cutoff           : %d MB" % int(S.cfg["minSaveMB"]))
        print("----------------------------------------------------------------")
        print("  [F] Force Refresh Radarr Audit (re-read Radarr's current library)")
        print("  [1] Dry-Run SCAN (read-only ffprobe, builds combined plan)")
        print("  [2] Run ONE-PASS Optimizer (auto-resumes, skips done files)")
        print("  [Q] Quit")
        print("================================================================")
        try:
            choice = input("Choice: ").strip().upper()
        except EOFError:
            break
        if choice == "T":
            have_audit = bool(ap) and os.path.isfile(ap)
            S.scan_source = "RADARR" if (S.scan_source == "FOLDER" and have_audit) else "FOLDER"
            menu_status = "Scan source: " + ("RADARR AUDIT" if S.scan_source == "RADARR" else "PLAIN FOLDER")
            if S.scan_source == "FOLDER" and not have_audit:
                menu_status += " (no Radarr audit file found; press [F] to build one)"
        elif choice == "F":
            ok = refresh_radarr_audit()
            if ok:
                menu_status = "Radarr audit refreshed. Press [1] to re-scan with it."
                if S.scan_source != "RADARR":
                    menu_status += " (Scan source is PLAIN FOLDER; press [T] to use the Radarr audit.)"
            else:
                menu_status = "Radarr audit refresh failed (see messages above / log). Existing audit left as-is."
            clear_menu = False
        elif choice == "A":
            S.foreign = not S.foreign
            menu_status = "Strip Foreign Dubs: " + ("ON" if S.foreign else "OFF")
        elif choice == "B":
            S.commentary = {"COMMENTARY": "ALL_EXTRA", "ALL_EXTRA": "OFF"}.get(S.commentary, "COMMENTARY")
            menu_status = "Commentary / Extra Eng: " + S.commentary
        elif choice == "C":
            S.lossless = not S.lossless
            menu_status = "Lossless -> EAC3: " + ("ON" if S.lossless else "OFF")
        elif choice == "M":
            S.manual = not S.manual
            menu_status = "Manual Approve Mode: " + ("ON" if S.manual else "OFF (AUTO)")
        elif choice == "1":
            run_scan()
            clear_menu = False   # keep the scan summary visible above the menu
        elif choice == "2":
            run_optimize()
            clear_menu = False   # keep the run summary visible above the menu
        elif choice == "Q":
            break
        else:
            menu_status = "Unknown choice: %s" % choice


def main():
    ap = argparse.ArgumentParser(description="dblspace v%s - one-pass media audio optimizer" % VERSION)
    ap.add_argument("--config", help="path to config.json (default: next to this script)")
    ap.add_argument("--scan", action="store_true", help="run read-only scan and exit")
    ap.add_argument("--run", action="store_true", help="run optimizer on the saved plan and exit")
    ap.add_argument("--auto", action="store_true", help="disable Manual Approve mode (no per-file prompts)")
    ap.add_argument("--min-save-mb", type=int, metavar="MB",
                    help="skip files whose estimated savings are below MB (default: minSaveMB in config, 100)")
    ap.add_argument("--version", action="version", version="dblspace " + VERSION)
    a = ap.parse_args()

    load_config(a.config or os.path.join(SCRIPT_DIR, "config.json"))
    if a.min_save_mb is not None:
        S.cfg["minSaveMB"] = max(0, a.min_save_mb)
    ap_path = S.cfg["radarrAuditPath"]
    if S.cfg["defaultScanSource"] == "RADARR" and ap_path and os.path.isfile(ap_path):
        S.scan_source = "RADARR"
    if a.auto:
        S.manual = False

    S.ffmpeg, S.ffprobe = find_tool("ffmpeg"), find_tool("ffprobe")
    if not S.ffmpeg or not S.ffprobe:
        print("ERROR: Could not find ffmpeg or ffprobe on PATH.")
        print("Install:  Debian/Ubuntu: sudo apt install ffmpeg | macOS: brew install ffmpeg | "
              "Windows: winget install Gyan.FFmpeg")
        if not (a.scan or a.run) and sys.stdin.isatty():
            ask("Press Enter to exit")
        return 1

    try:
        if a.scan or a.run:
            if a.scan:
                run_scan()
            if a.run:
                run_optimize()
        else:
            menu()
    except KeyboardInterrupt:
        clear_status()
        print("\nStopped by user.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
