<#
.SYNOPSIS
  dblspace v1.0 - One-pass FFmpeg audio optimizer for Plex / Jellyfin / Emby libraries.

.DESCRIPTION
  Reclaims significant storage from movie libraries without re-encoding video by
  combining audio track stripping (foreign dubs, commentaries, redundant tracks),
  optional subtitle filtering, and lossless-to-EAC3 conversion into a single
  streaming FFmpeg pass per file.

  Designed for Windows PowerShell 5.1+ with zero external dependencies beyond
  ffmpeg and ffprobe. Supports both local drives and UNC SMB shares.
#>

$Host.UI.RawUI.WindowTitle = 'dblspace v1.0 - One-Pass Media Audio Optimizer'

$scriptDir  = Split-Path -Parent $MyInvocation.MyCommand.Path
$configPath = Join-Path $scriptDir 'config.json'
$planPath   = Join-Path $scriptDir 'dblspace_plan.json'
$donePath   = Join-Path $scriptDir 'dblspace_done.txt'
$logPath    = Join-Path $scriptDir 'dblspace.log'

# Default settings (overridden by local config.json if present)
$cfg = [pscustomobject]@{
  libraryPath       = ''
  radarrAuditPath   = ''
  skipTitles        = @()
  keepAudioLangs    = @('eng','en')
  keepSubtitleLangs = @('eng','en','spa','es','und')
  preserveAtmos     = $true
  preserveTimestamp = $false
  inPlaceTemp       = $false
  defaultScanSource = 'FOLDER'
}

if ([IO.File]::Exists($configPath)) {
  try {
    $loaded = Get-Content $configPath -Raw | ConvertFrom-Json
    if ($loaded.libraryPath)                 { $cfg.libraryPath = [string]$loaded.libraryPath }
    if ($loaded.radarrAuditPath)             { $cfg.radarrAuditPath = [string]$loaded.radarrAuditPath }
    if ($null -ne $loaded.skipTitles)        { $cfg.skipTitles = @($loaded.skipTitles) }
    if ($null -ne $loaded.keepAudioLangs)    { $cfg.keepAudioLangs = @($loaded.keepAudioLangs) }
    if ($null -ne $loaded.keepSubtitleLangs) { $cfg.keepSubtitleLangs = @($loaded.keepSubtitleLangs) }
    if ($null -ne $loaded.preserveAtmos)     { $cfg.preserveAtmos = [bool]$loaded.preserveAtmos }
    if ($null -ne $loaded.preserveTimestamp) { $cfg.preserveTimestamp = [bool]$loaded.preserveTimestamp }
    if ($null -ne $loaded.inPlaceTemp)       { $cfg.inPlaceTemp = [bool]$loaded.inPlaceTemp }
    if ($loaded.defaultScanSource)           { $cfg.defaultScanSource = [string]$loaded.defaultScanSource }
  } catch {
    Write-Host "WARNING: Could not parse $configPath, falling back to defaults." -ForegroundColor Yellow
  }
}

$scanSource     = if ($cfg.defaultScanSource -eq 'RADARR' -and $cfg.radarrAuditPath -and [IO.File]::Exists($cfg.radarrAuditPath)) { 'RADARR' } else { 'FOLDER' }
$optForeignDubs = $true
$optCommentary  = 'COMMENTARY'   # COMMENTARY | ALL_EXTRA | OFF
$optLossless    = $true
$optSubs        = $false         # OFF by default; when ON keeps keepSubtitleLangs
$manual         = $true

# Locate ffmpeg/ffprobe on PATH or in standard WinGet package directories
function Find-Tool($name) {
  $c = Get-Command $name -EA SilentlyContinue
  if ($c) { return $c.Source }
  return (Get-ChildItem "$env:LOCALAPPDATA\Microsoft\WinGet\Packages" -Filter $name -Recurse -EA SilentlyContinue | Select-Object -First 1 -ExpandProperty FullName)
}

$ffmpeg  = Find-Tool 'ffmpeg.exe'
$ffprobe = Find-Tool 'ffprobe.exe'
if (-not $ffmpeg -or -not $ffprobe) {
  Write-Host "ERROR: Could not find ffmpeg.exe or ffprobe.exe on PATH or in WinGet packages." -ForegroundColor Red
  Write-Host "Install with: winget install Gyan.FFmpeg" -ForegroundColor Yellow
  Read-Host 'Press Enter to exit' | Out-Null
  exit 1
}

# ISO 639-1 / 639-2 language code mapping used when Radarr original-language metadata is available
$langMap = @{
  'english'    = @('eng','en')
  'japanese'   = @('jpn','ja')
  'french'     = @('fre','fra','fr')
  'chinese'    = @('chi','zho','cmn','yue','zh')
  'cantonese'  = @('yue','chi','zho','zh')
  'mandarin'   = @('cmn','chi','zho','zh')
  'spanish'    = @('spa','es')
  'german'     = @('ger','deu','de')
  'italian'    = @('ita','it')
  'korean'     = @('kor','ko')
  'russian'    = @('rus','ru')
  'swedish'    = @('swe','sv')
  'danish'     = @('dan','da')
  'norwegian'  = @('nor','nob','nno','no')
  'polish'     = @('pol','pl')
  'czech'      = @('cze','ces','cs')
  'portuguese' = @('por','pt')
  'dutch'      = @('dut','nld','nl')
  'turkish'    = @('tur','tr')
  'persian'    = @('per','fas','fa')
  'arabic'     = @('ara','ar')
  'greek'      = @('gre','ell','el')
  'hungarian'  = @('hun','hu')
  'finnish'    = @('fin','fi')
  'romanian'   = @('rum','ron','ro')
  'thai'       = @('tha','th')
  'vietnamese' = @('vie','vi')
  'hebrew'     = @('heb','he')
  'ukrainian'  = @('ukr','uk')
  'serbian'    = @('srp','sr')
  'croatian'   = @('hrv','hr')
  'catalan'    = @('cat','ca')
  'indonesian' = @('ind','id')
  'icelandic'  = @('ice','isl','is')
  'bulgarian'  = @('bul','bg')
  'slovak'     = @('slo','slk','sk')
}

# Patterns commonly used in MKV track titles for commentary / descriptive audio
$commRegex = 'commentary|director|cast|crew|critic|historian|isolated|score|descriptive|description|visually impaired|blind|trivia|bonus|interview|making'

# Win32 GetDiskFreeSpaceEx works reliably on both local drives and UNC SMB shares
# (whereas .NET IO.DriveInfo only accepts local drive letters).
Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
public static class Win32Disk {
  [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
  public static extern bool GetDiskFreeSpaceEx(string lpDirectoryName, out ulong lpFreeBytesAvailable, out ulong lpTotalNumberOfBytes, out ulong lpTotalNumberOfFreeBytes);
}
"@ -EA SilentlyContinue

function Get-FreeSpaceBytes($folderPath) {
  try {
    [uint64]$avail = 0; [uint64]$total = 0; [uint64]$free = 0
    if ([Win32Disk]::GetDiskFreeSpaceEx($folderPath, [ref]$avail, [ref]$total, [ref]$free)) {
      return [int64]$avail
    }
  } catch {}
  return [int64]-1
}

function Log-Line($msg) {
  "$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') $msg" | Add-Content $logPath -Encoding UTF8
}

function Should-SkipTitle($title) {
  foreach ($s in @($cfg.skipTitles)) {
    if ($s -and $title -match [regex]::Escape($s)) { return $true }
  }
  return $false
}

function Format-Span($ts) {
  if ($ts.TotalHours -ge 1) {
    return ("{0:00}:{1:00}:{2:00}" -f [int][math]::Floor($ts.TotalHours), $ts.Minutes, $ts.Seconds)
  }
  return ("{0:00}:{1:00}" -f $ts.Minutes, $ts.Seconds)
}

# Buffered 4 MB stream copy provides live percentage and MB/s feedback over SMB
# while matching native Copy-Item throughput.
function Copy-WithProgress($src, $dst) {
  $total = ([IO.FileInfo]::new($src)).Length
  $bufSize = 4 * 1024 * 1024
  $buf = New-Object byte[] $bufSize
  $inStream  = [IO.File]::OpenRead($src)
  $outStream = [IO.File]::Create($dst)
  $sw = [Diagnostics.Stopwatch]::StartNew()
  $lastPrint = 0
  [int64]$copied = 0
  try {
    while (($read = $inStream.Read($buf, 0, $buf.Length)) -gt 0) {
      $outStream.Write($buf, 0, $read)
      $copied += $read
      $ms = $sw.ElapsedMilliseconds
      if ($ms - $lastPrint -ge 400 -or $copied -eq $total) {
        $lastPrint = $ms
        $pct = if ($total -gt 0) { [math]::Round(($copied * 100.0) / $total, 1) } else { 100 }
        $mbps = if ($sw.Elapsed.TotalSeconds -gt 0.05) { [math]::Round(($copied / 1MB) / $sw.Elapsed.TotalSeconds, 1) } else { 0 }
        Write-Host ("`r  Uploading: {0,5:N1}%  ({1:N2} / {2:N2} GB)  |  {3:N1} MB/s     " -f $pct, ($copied/1GB), ($total/1GB), $mbps) -NoNewline -ForegroundColor Gray
      }
    }
    Write-Host ""
  } finally {
    $outStream.Dispose()
    $inStream.Dispose()
  }
}

# Load previously completed files from both the done-list and log so restarts auto-resume
function Get-CompletedSets {
  $donePaths  = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
  $doneTitles = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
  if ([IO.File]::Exists($donePath)) {
    foreach ($line in (Get-Content $donePath -EA SilentlyContinue)) {
      $t = $line.Trim()
      if ($t) { [void]$donePaths.Add($t) }
    }
  }
  if ([IO.File]::Exists($logPath)) {
    foreach ($line in (Get-Content $logPath -EA SilentlyContinue)) {
      if ($line -match '^\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2} OK \| [^|]+ \| ([^|]+) \|') {
        [void]$doneTitles.Add($Matches[1].Trim())
      }
    }
  }
  return @{ paths=$donePaths; titles=$doneTitles }
}

# Estimate audio stream size from MKV NUMBER_OF_BYTES tag, stream bit_rate, or codec fallback
function Get-TrackBytes($st, $durSec) {
  if ($st.tags) {
    foreach ($p in $st.tags.PSObject.Properties) {
      if ($p.Name -match '^NUMBER_OF_BYTES' -and $p.Value -match '^\d+$') {
        return @{ bytes=[int64]$p.Value; exact=$true }
      }
    }
  }
  if ($st.bit_rate -and $st.bit_rate -match '^\d+$' -and $durSec -gt 0) {
    return @{ bytes=[int64]([double]$st.bit_rate * $durSec / 8.0); exact=$true }
  }
  $kbps = switch -Regex ($st.codec_name) {
    'truehd|mlp' { 3200 }
    'flac'       { if ($st.channels -ge 6) { 2600 } else { 1100 } }
    'pcm'        { if ($st.channels -ge 6) { 4600 } elseif ($st.channels -eq 2) { 1536 } else { 1152 } }
    'dts'        { if ($st.profile -match 'MA|HRA') { 2800 } else { 1500 } }
    'eac3'       { 640 }
    'ac3'        { if ($st.channels -ge 6) { 448 } else { 192 } }
    'aac|opus|mp3|vorbis' { if ($st.channels -ge 6) { 320 } else { 128 } }
    default      { 384 }
  }
  $d = if ($durSec -gt 0) { $durSec } else { 6000 }
  return @{ bytes=[int64]($kbps * 1000.0 * $d / 8.0); exact=$false }
}

# Pick the local temp folder on whichever ready fixed drive has the most free space
function Get-LocalTempDir {
  $best = "$env:TEMP\dblspaceTemp"
  $bestFree = [int64]0
  $sysRoot = [IO.Path]::GetPathRoot($env:SystemRoot)
  foreach ($di in [IO.DriveInfo]::GetDrives()) {
    try {
      if ($di.IsReady -and $di.DriveType -eq 'Fixed' -and $di.AvailableFreeSpace -gt $bestFree) {
        $bestFree = $di.AvailableFreeSpace
        $best = if ($di.Name -eq $sysRoot) { "$env:TEMP\dblspaceTemp" } else { "$($di.Name)dblspaceTemp" }
      }
    } catch {}
  }
  if (-not (Test-Path $best)) { New-Item -ItemType Directory -Path $best -Force | Out-Null }
  return $best
}

function Is-LosslessTrack($st) {
  $cn = [string]$st.codec_name
  $pr = if ($st.profile) { [string]$st.profile } else { '' }
  $ch = if ($st.channels) { [int]$st.channels } else { 2 }
  if ($cn -eq 'flac' -and $ch -le 1) { return $false }  # mono FLAC is already tiny (~160-260 kbps)
  if ($cn -match '^(truehd|mlp|flac|pcm_)') { return $true }
  if ($cn -eq 'dts' -and $pr -match 'MA|HRA') { return $true }
  return $false
}

# Channel-aware EAC3 target bitrates (transparent quality for soundbars and AVRs)
function Get-TargetSpec($channels) {
  if ($channels -ge 6) { return @{ ch=6; kbps=640; label='EAC3 5.1 640k' } }
  if ($channels -ge 3) { return @{ ch=$channels; kbps=448; label="EAC3 ${channels}ch 448k" } }
  if ($channels -eq 2) { return @{ ch=2; kbps=256; label='EAC3 2.0 256k' } }
  return @{ ch=1; kbps=192; label='EAC3 1.0 192k' }
}

function Run-Scan {
  if (-not $optForeignDubs -and $optCommentary -eq 'OFF' -and -not $optLossless -and -not $optSubs) {
    Write-Host "`nAll rules are OFF. Enable at least one rule first." -ForegroundColor Yellow
    return $null
  }

  $candidates = @()

  if ($scanSource -eq 'RADARR') {
    if (-not $cfg.radarrAuditPath -or -not [IO.File]::Exists($cfg.radarrAuditPath)) {
      Write-Host "Radarr audit JSON not found: $($cfg.radarrAuditPath)" -ForegroundColor Red
      return $null
    }
    $audit = Get-Content $cfg.radarrAuditPath -Raw | ConvertFrom-Json
    $byPath = @{}
    function Add-Cand($x) {
      if (-not $x.path) { return }
      $k = $x.path.ToLower()
      if (-not $byPath.ContainsKey($k)) {
        $byPath[$k] = [pscustomobject]@{
          path      = $x.path
          title     = $x.title
          year      = $x.year
          origLang  = if ($x.origLang) { [string]$x.origLang } else { 'Unknown' }
          rt        = if ($x.rt) { [double]$x.rt } else { 100 }
          codecHint = if ($x.codec) { [string]$x.codec } else { '' }
        }
      } else {
        if ($x.codec -and -not $byPath[$k].codecHint) { $byPath[$k].codecHint = [string]$x.codec }
        if ($x.origLang -and ($byPath[$k].origLang -eq 'Unknown' -or ($byPath[$k].origLang -eq 'English' -and $x.origLang -ne 'English'))) { $byPath[$k].origLang = [string]$x.origLang }
      }
    }
    if ($optForeignDubs) {
      foreach ($x in $audit.engWithForeignDubs) { Add-Cand $x }
      foreach ($x in $audit.foreignOver2Tracks) { Add-Cand $x }
    }
    if ($optCommentary -ne 'OFF') {
      foreach ($x in $audit.engMultiEngOnly) { Add-Cand $x }
    }
    if ($optLossless) {
      foreach ($x in $audit.losslessFiles) { Add-Cand $x }
    }
    $candidates = @($byPath.Values | Sort-Object title, year)
  } else {
    $root = $cfg.libraryPath
    if (-not $root) {
      $root = (Read-Host 'Enter media library folder path (local or \\server\share)').Trim('"')
      $cfg.libraryPath = $root
    }
    if (-not (Test-Path -LiteralPath $root)) {
      Write-Host "Library path not found: $root" -ForegroundColor Red
      return $null
    }
    Write-Host "`nEnumerating video files under $root ..." -ForegroundColor Yellow
    $exts = @('.mkv','.mp4','.m4v','.mov')
    $files = Get-ChildItem -LiteralPath $root -Recurse -File -EA SilentlyContinue | Where-Object { $exts -contains $_.Extension.ToLower() }
    $list = [Collections.Generic.List[object]]::new()
    foreach ($f in $files) {
      $t = $f.BaseName
      $y = 0
      if ($f.Directory.Name -match '^(.+?)\s*\((\d{4})\)') { $t = $Matches[1].Trim(); $y = [int]$Matches[2] }
      $list.Add([pscustomobject]@{
        path      = $f.FullName
        title     = $t
        year      = $y
        origLang  = 'Unknown'
        rt        = 100
        codecHint = ''
      })
    }
    $candidates = @($list | Sort-Object title, year)
  }

  Log-Line "=== dblspace Scan started | Source=$scanSource | Foreign=$optForeignDubs | Comm=$optCommentary | Lossless=$optLossless | Subs=$optSubs ==="
  Write-Host "`nScanning $($candidates.Count) unique movies with ffprobe (read-only)..." -ForegroundColor Yellow
  $sw = [Diagnostics.Stopwatch]::StartNew()
  $plan = [Collections.Generic.List[object]]::new()
  $idx = 0; $missing = 0; $probeErr = 0; $skippedFav = 0; $alreadyClean = 0; $comboCount = 0

  foreach ($m in $candidates) {
    $idx++
    $path = $m.path
    Write-Host ("  [{0,3}/{1}] {2} ({3})... " -f $idx, $candidates.Count, $m.title, $m.year) -NoNewline -ForegroundColor Gray

    if (Should-SkipTitle $m.title) {
      Write-Host "SKIP (protected title)" -ForegroundColor Magenta
      Log-Line "SKIP_PROTECTED | $($m.title) ($($m.year))"
      $skippedFav++; continue
    }
    # Use [IO.File]::Exists instead of Test-Path so SMB files with invalid Win32 FileTimes don't throw
    if (-not ([IO.File]::Exists($path))) {
      Write-Host "MISSING" -ForegroundColor DarkYellow
      $missing++; continue
    }

    $raw = & $ffprobe -v quiet -print_format json -show_streams -show_format -- $path 2>$null
    if (-not $raw) {
      Write-Host "PROBE ERROR" -ForegroundColor Red
      $probeErr++; continue
    }
    $info = $raw | ConvertFrom-Json
    $dur = if ($info.format -and $info.format.duration) { [double]$info.format.duration } else { [double]($m.rt * 60) }
    $vCount = @($info.streams | Where-Object { $_.codec_type -eq 'video' }).Count
    $aStreams = @($info.streams | Where-Object { $_.codec_type -eq 'audio' })
    $sStreams = @($info.streams | Where-Object { $_.codec_type -eq 'subtitle' })
    if ($aStreams.Count -eq 0) {
      Write-Host "NO AUDIO (skip)" -ForegroundColor DarkYellow
      continue
    }

    $origLower = $m.origLang.ToLower()
    $origCodes = if ($langMap.ContainsKey($origLower)) { $langMap[$origLower] } else { @() }

    $tracks = [Collections.Generic.List[object]]::new()
    $aIdx = 0
    foreach ($st in $aStreams) {
      $lang = if ($st.tags -and $st.tags.language) { $st.tags.language.ToLower() } else { 'und' }
      $tt   = if ($st.tags -and $st.tags.title) { [string]$st.tags.title } else { '' }
      $cn   = [string]$st.codec_name
      $pr   = if ($st.profile) { [string]$st.profile } else { '' }
      $ch   = if ($st.channels) { [int]$st.channels } else { 2 }
      $isComm = ($tt -match $commRegex) -or ($st.disposition -and ($st.disposition.comment -eq 1 -or $st.disposition.visual_impaired -eq 1))
      $isDef  = ($st.disposition -and $st.disposition.default -eq 1)
      $isLL   = Is-LosslessTrack $st
      $isAtmos = $cfg.preserveAtmos -and (($pr -match 'Atmos') -or ($tt -match 'Atmos') -or (($m.codecHint -match 'Atmos') -and ($cn -eq 'truehd')))
      $tb = Get-TrackBytes $st $dur

      $score = ($ch * 5)
      if ($isDef) { $score += 50 }
      if ($aIdx -eq 0) { $score += 10 }
      if ($isComm) { $score -= 1000 }

      $label = "$lang/$cn/${ch}ch"
      if ($pr) { $label += " ($pr)" }
      if ($tt) { $label += " [$tt]" }

      $tracks.Add([pscustomobject]@{
        aIdx       = $aIdx; lang = $lang; title = $tt; codec = $cn; profile = $pr; channels = $ch
        isComm     = $isComm; isDef = $isDef; isLL = $isLL; isAtmos = $isAtmos
        score      = $score; bytes = [int64]$tb.bytes; label = $label
        keep       = $true; dropReason = ''; convert = $false
        targetCh   = 0; targetKbps = 0; targetLabel = ''; savedBytes = [int64]0
      })
      $aIdx++
    }

    # --- RULE A: Strip foreign dubs ---
    # Only count NON-commentary tracks when deciding whether a preferred/allowed language exists,
    # so a foreign film whose only English track is a commentary never loses its original audio.
    if ($optForeignDubs -and $tracks.Count -gt 1) {
      $keepAudio = @($cfg.keepAudioLangs)
      $primaryTrack = $tracks | Where-Object { -not $_.isComm } | Select-Object -First 1
      $primaryLang = if ($primaryTrack) { $primaryTrack.lang } else { $tracks[0].lang }
      if ($origLower -eq 'english') {
        $hasNonCommEng = (@($tracks | Where-Object { ($_.lang -in $keepAudio) -and (-not $_.isComm) }).Count -gt 0)
        if ($hasNonCommEng) {
          # Always preserve primary (Track 0 non-commentary) language so mislabeled foreign films keep native audio
          $allowed = @($keepAudio) + @($primaryLang)
          foreach ($t in $tracks) {
            if ($t.lang -notin $allowed) { $t.keep = $false; $t.dropReason = 'foreign dub' }
          }
        }
      } elseif ($origCodes.Count -gt 0) {
        $allowed = @($origCodes) + $keepAudio + @($primaryLang)
        if (@($tracks | Where-Object { ($_.lang -in $allowed) -and (-not $_.isComm) }).Count -ge 1) {
          foreach ($t in $tracks) {
            if ($t.lang -notin $allowed) { $t.keep = $false; $t.dropReason = 'extra dub' }
          }
        }
      } elseif ($origLower -eq 'unknown') {
        # Plain folder mode or missing origLang: preserve first non-commentary track's language + keepAudioLangs + untagged
        $allowed = @($primaryLang) + $keepAudio + @('und')
        foreach ($t in $tracks) {
          if ($t.lang -notin $allowed) { $t.keep = $false; $t.dropReason = 'extra dub' }
        }
      }
    }

    # Safety: never drop every audio track, and never leave only commentary if a non-commentary track exists
    if (@($tracks | Where-Object { $_.keep }).Count -eq 0) {
      $tracks[0].keep = $true; $tracks[0].dropReason = ''
    }
    $hasAnyNonComm = (@($tracks | Where-Object { -not $_.isComm }).Count -gt 0)
    if ($hasAnyNonComm -and @($tracks | Where-Object { $_.keep -and (-not $_.isComm) }).Count -eq 0) {
      $bestMain = $tracks | Where-Object { -not $_.isComm } | Sort-Object -Property @{Expression='score';Descending=$true}, @{Expression='aIdx';Ascending=$true} | Select-Object -First 1
      if ($bestMain) { $bestMain.keep = $true; $bestMain.dropReason = '' }
    }

    # --- RULE B: Strip commentary / redundant English tracks ---
    $keptNow = @($tracks | Where-Object { $_.keep })
    if ($optCommentary -eq 'COMMENTARY' -and $keptNow.Count -gt 1) {
      $nonComm = @($keptNow | Where-Object { -not $_.isComm })
      if ($nonComm.Count -ge 1) {
        foreach ($t in $keptNow) {
          if ($t.isComm) { $t.keep = $false; $t.dropReason = 'commentary' }
        }
      }
    } elseif ($optCommentary -eq 'ALL_EXTRA' -and $keptNow.Count -gt 1) {
      $engKept = @($keptNow | Where-Object { $_.lang -in @('eng','en','und') })
      if ($engKept.Count -gt 1) {
        $bestEng = $engKept | Sort-Object -Property @{Expression='score';Descending=$true}, @{Expression='aIdx';Ascending=$true} | Select-Object -First 1
        foreach ($t in $engKept) {
          if ($t.aIdx -ne $bestEng.aIdx) {
            $t.keep = $false
            $t.dropReason = if ($t.isComm) { 'commentary' } else { 'extra eng' }
          }
        }
      }
      $keptAfter = @($tracks | Where-Object { $_.keep })
      if (@($keptAfter | Where-Object { -not $_.isComm }).Count -ge 1) {
        foreach ($t in $keptAfter) {
          if ($t.isComm) { $t.keep = $false; $t.dropReason = 'commentary' }
        }
      }
    }

    if (@($tracks | Where-Object { $_.keep }).Count -eq 0) {
      $tracks[0].keep = $true; $tracks[0].dropReason = ''
    }

    # --- RULE C: Convert lossless codecs on KEPT tracks to EAC3 ---
    $keptList = @($tracks | Where-Object { $_.keep })
    $dropList = @($tracks | Where-Object { -not $_.keep })
    $convCount = 0
    $estSaveBytes = [int64]0

    foreach ($d in $dropList) { $estSaveBytes += $d.bytes }

    if ($optLossless) {
      foreach ($k in $keptList) {
        if ($k.isLL -and -not $k.isAtmos) {
          $spec = Get-TargetSpec $k.channels
          $newBytes = [int64]($spec.kbps * 1000.0 * $dur / 8.0)
          $diff = $k.bytes - $newBytes
          if ($diff -gt 0) {
            $k.convert = $true; $k.targetCh = $spec.ch; $k.targetKbps = $spec.kbps
            $k.targetLabel = $spec.label; $k.savedBytes = $diff
            $estSaveBytes += $diff; $convCount++
          }
        }
      }
    }

    # --- OPTIONAL RULE S: Filter subtitle languages ---
    $keptSubIdx = $null
    $droppedSubs = 0
    if ($optSubs -and $sStreams.Count -gt 0) {
      $keepSubLangs = @($cfg.keepSubtitleLangs)
      $kSubs = [Collections.Generic.List[int]]::new()
      $sIdx = 0
      foreach ($ss in $sStreams) {
        $sl = if ($ss.tags -and $ss.tags.language) { $ss.tags.language.ToLower() } else { 'und' }
        if ($sl -in $keepSubLangs) { $kSubs.Add($sIdx) } else { $droppedSubs++ }
        $sIdx++
      }
      if ($droppedSubs -gt 0) { $keptSubIdx = @($kSubs) }
    }

    if ($dropList.Count -eq 0 -and $convCount -eq 0 -and $droppedSubs -eq 0) {
      Write-Host "clean (skip)" -ForegroundColor DarkGray
      $alreadyClean++; continue
    }

    $modeTag = if ($dropList.Count -gt 0 -and $convCount -gt 0) { $comboCount++; 'STRIP+CONVERT' }
               elseif ($dropList.Count -gt 0) { 'STRIP' }
               elseif ($convCount -gt 0) { 'CONVERT' }
               else { 'SUBS' }

    $fileSize = ([IO.FileInfo]::new($path)).Length
    $saveMB = [math]::Round($estSaveBytes / 1MB, 0)
    $color = if ($modeTag -eq 'STRIP+CONVERT') { 'Magenta' } elseif ($modeTag -eq 'CONVERT') { 'Cyan' } else { 'Green' }
    Write-Host ("{0} | drop {1}, conv {2}, subs-{3} (~{4} MB)" -f $modeTag, $dropList.Count, $convCount, $droppedSubs, $saveMB) -ForegroundColor $color

    $keptPlan = @($keptList | ForEach-Object {
      [pscustomobject]@{
        aIdx = $_.aIdx; action = if ($_.convert) { 'convert' } else { 'copy' }
        ch = $_.targetCh; kbps = $_.targetKbps; targetLabel = $_.targetLabel; label = $_.label
      }
    })
    $dropPlan = @($dropList | ForEach-Object {
      [pscustomobject]@{ aIdx = $_.aIdx; reason = $_.dropReason; label = $_.label }
    })

    $plan.Add([pscustomobject]@{
      title = $m.title; year = $m.year; path = $path; origSize = $fileSize; dur = $dur
      vCount = $vCount; mode = $modeTag; kept = $keptPlan; dropped = $dropPlan
      keptSubs = $keptSubIdx; droppedSubs = $droppedSubs; estSaveBytes = $estSaveBytes
    })
    Log-Line "PLAN | $modeTag | $($m.title) ($($m.year)) | drop=$($dropList.Count) conv=$convCount subsDrop=$droppedSubs | estSaveMB=$saveMB"
  }

  $sw.Stop()
  $sorted = @($plan | Sort-Object estSaveBytes -Descending)
  $sorted | ConvertTo-Json -Depth 6 | Set-Content $planPath -Encoding UTF8

  $totSaveGB = [math]::Round((($sorted | Measure-Object estSaveBytes -Sum).Sum) / 1GB, 2)
  Write-Host "`n================ DBLSPACE SCAN SUMMARY ================" -ForegroundColor Cyan
  Write-Host ("  Unique movies scanned : {0}  (elapsed {1})" -f $candidates.Count, (Format-Span $sw.Elapsed))
  Write-Host ("  Files to optimize     : {0}  ({1} get BOTH strip + convert in 1 pass!)" -f $sorted.Count, $comboCount) -ForegroundColor Green
  Write-Host ("  Already clean/skipped : {0}  (Protected: {1}, Missing: {2}, ProbeErr: {3})" -f $alreadyClean, $skippedFav, $missing, $probeErr) -ForegroundColor Gray
  Write-Host ("  Estimated space saved : ~{0} GB" -f $totSaveGB) -ForegroundColor Yellow
  Write-Host ("  Plan saved to         : {0}" -f $planPath) -ForegroundColor Gray
  Write-Host "=======================================================" -ForegroundColor Cyan
  return $sorted
}

function Run-Optimize {
  if (-not [IO.File]::Exists($planPath)) {
    Write-Host "`nNo scan plan found. Run [1] Dry-Run SCAN first." -ForegroundColor Yellow
    return
  }
  # PowerShell 5.1 ConvertFrom-Json unwraps single-item arrays; normalize explicitly without if-expression unrolling
  $rawPlan = Get-Content $planPath -Raw | ConvertFrom-Json
  if ($null -eq $rawPlan) { $plan = @() }
  elseif ($rawPlan -is [System.Array]) { $plan = $rawPlan }
  else { $plan = @($rawPlan) }

  if ($plan.Count -eq 0) {
    Write-Host "`nPlan is empty. Nothing to optimize." -ForegroundColor Yellow
    return
  }

  $completed = Get-CompletedSets
  $tempDir = Get-LocalTempDir

  # Clean any stale temp files left by an earlier interrupted run
  $stale = @(Get-ChildItem -LiteralPath $tempDir -Filter 'opt_*' -File -EA SilentlyContinue)
  if ($stale.Count -gt 0) {
    $staleGB = [math]::Round((($stale | Measure-Object Length -Sum).Sum) / 1GB, 2)
    $stale | Remove-Item -Force -EA SilentlyContinue
    Write-Host ("Cleaned {0} stale temp file(s) ({1} GB) from {2}" -f $stale.Count, $staleGB, $tempDir) -ForegroundColor DarkYellow
  }

  # Pre-compute total remaining bytes across unfinished files for byte-weighted ETA
  [int64]$remainingBytes = 0
  foreach ($item in $plan) {
    $tk = "$($item.title) ($($item.year))"
    if (-not ($completed.paths.Contains($item.path) -or $completed.titles.Contains($tk))) {
      $remainingBytes += [int64]$item.origSize
    }
  }

  $sessionSw = [Diagnostics.Stopwatch]::StartNew()
  [int64]$processedBytes = 0
  [double]$processedSec  = 0.0

  Write-Host "`nTemp mode         : $(if($cfg.inPlaceTemp){'IN-PLACE (same folder)'}else{"LOCAL ($tempDir)"})" -ForegroundColor Gray
  Write-Host ("Files in plan     : {0}  (already done: {1}, remaining volume: {2:N1} GB)" -f $plan.Count, $completed.titles.Count, ($remainingBytes/1GB)) -ForegroundColor Cyan
  Write-Host "Manual Approve    : $(if($manual){'ON'}else{'OFF (AUTO)'})" -ForegroundColor $(if($manual){'Yellow'}else{'Green'})
  Log-Line "=== dblspace Optimize started | files=$($plan.Count) | manual=$manual | temp=$tempDir ==="

  $done = 0; $resumedSkip = 0; $skipped = 0; $failed = 0; $totalSavedBytes = [int64]0
  $idx = 0

  foreach ($p in $plan) {
    $idx++
    $path = $p.path
    $titleKey = "$($p.title) ($($p.year))"

    if ($completed.paths.Contains($path) -or $completed.titles.Contains($titleKey)) {
      $resumedSkip++
      Write-Host ("[{0}/{1}] AUTO-RESUME SKIP (already done): {2}" -f $idx, $plan.Count, $titleKey) -ForegroundColor DarkGray
      continue
    }

    if (-not ([IO.File]::Exists($path))) {
      Write-Host "`n[$idx/$($plan.Count)] MISSING: $path" -ForegroundColor DarkYellow
      $remainingBytes -= [int64]$p.origSize
      $skipped++; continue
    }

    # Explicit array normalization prevents PowerShell 5.1 single-object .Count = $null
    $keptItems = @()
    if ($null -ne $p.kept) { $keptItems = @($p.kept) }
    $dropItems = @()
    if ($null -ne $p.dropped) { $dropItems = @($p.dropped) }
    $expectedA = @($keptItems).Count

    $origGB = [math]::Round([double]$p.origSize / 1GB, 2)
    $estMB  = [math]::Round([double]$p.estSaveBytes / 1MB, 0)
    Write-Host "`n------------------------------------------------------------------" -ForegroundColor DarkGray
    Write-Host ("[{0}/{1}] {2}  [{3}]  ({4} GB, est -{5} MB)" -f $idx, $plan.Count, $titleKey, $p.mode, $origGB, $estMB) -ForegroundColor White
    foreach ($k in $keptItems) {
      if ($k.action -eq 'convert') {
        Write-Host ("   CONVERT -> {0,-14} : {1}" -f $k.targetLabel, $k.label) -ForegroundColor Cyan
      } else {
        Write-Host ("   KEEP    [COPY]         : {0}" -f $k.label) -ForegroundColor Green
      }
    }
    foreach ($d in $dropItems) {
      Write-Host ("   DROP    [{0,-11}]  : {1}" -f $d.reason, $d.label) -ForegroundColor Red
    }
    if ($p.droppedSubs -and [int]$p.droppedSubs -gt 0) {
      Write-Host ("   SUBS    [FILTER]       : dropping {0} non-kept subtitle tracks" -f $p.droppedSubs) -ForegroundColor DarkYellow
    }

    if ($manual) {
      $ans = (Read-Host 'Optimize this file? [Y]es / [N]o / [A]ll (Auto) / [Q]uit').Trim().ToUpper()
      if ($ans -eq 'Q') {
        Write-Host 'Stopped by user.' -ForegroundColor Yellow
        break
      } elseif ($ans -eq 'A') {
        $script:manual = $false
        Write-Host 'Switched to AUTO mode for remaining files.' -ForegroundColor Green
      } elseif ($ans -ne 'Y') {
        Write-Host 'Skipped.' -ForegroundColor DarkGray
        $remainingBytes -= [int64]$p.origSize
        $skipped++
        continue
      }
    }

    $ext  = [IO.Path]::GetExtension($path)
    $dir  = [IO.Path]::GetDirectoryName($path)
    $base = [IO.Path]::GetFileNameWithoutExtension($path)
    $isMp4 = ($ext -match '^\.(mp4|m4v|mov)$')

    $stageOut = Join-Path $dir ($base + '.opt_tmp' + $ext)
    $bakPath  = Join-Path $dir ($base + '.opt_bak' + $ext)
    $localOut = if ($cfg.inPlaceTemp) { $stageOut } else { Join-Path $tempDir ("opt_" + [guid]::NewGuid().ToString('N').Substring(0,8) + $ext) }

    $origMtime = $null
    if ($cfg.preserveTimestamp) {
      try { $origMtime = ([IO.FileInfo]::new($path)).LastWriteTimeUtc } catch {}
    }

    $workDir  = if ($cfg.inPlaceTemp) { $dir } else { $tempDir }
    $tempFree = Get-FreeSpaceBytes $workDir
    $needTemp = [int64]$p.origSize + 2GB
    if ($tempFree -ge 0 -and $tempFree -lt $needTemp) {
      Write-Host ("  SKIP (low workspace space: {0:N1} GB free, need {1:N1} GB)" -f ($tempFree/1GB), ($needTemp/1GB)) -ForegroundColor Red
      Log-Line "SKIP_LOW_TEMP | $titleKey | freeGB=$([math]::Round($tempFree/1GB,1))"
      $remainingBytes -= [int64]$p.origSize
      $skipped++; continue
    }

    # Build single-pass ffmpeg command (video + kept subs copied untouched)
    $ffArgs = [Collections.Generic.List[string]]::new()
    $ffArgs.Add('-hide_banner')
    $ffArgs.Add('-loglevel'); $ffArgs.Add('error')
    $ffArgs.Add('-stats')
    $ffArgs.Add('-y')
    $ffArgs.Add('-i'); $ffArgs.Add($path)
    $ffArgs.Add('-map'); $ffArgs.Add('0:v')
    foreach ($k in $keptItems) { $ffArgs.Add('-map'); $ffArgs.Add("0:a:$($k.aIdx)") }
    if ($null -ne $p.keptSubs) {
      foreach ($si in @($p.keptSubs)) { $ffArgs.Add('-map'); $ffArgs.Add("0:s:$si") }
    } else {
      $ffArgs.Add('-map'); $ffArgs.Add('0:s?')
    }
    if (-not $isMp4) { $ffArgs.Add('-map'); $ffArgs.Add('0:t?') }
    $ffArgs.Add('-map_metadata'); $ffArgs.Add('0')
    $ffArgs.Add('-map_chapters'); $ffArgs.Add('0')
    $ffArgs.Add('-c:v'); $ffArgs.Add('copy')
    $ffArgs.Add('-c:s'); $ffArgs.Add('copy')
    if (-not $isMp4) { $ffArgs.Add('-c:t'); $ffArgs.Add('copy') }

    $outA = 0
    foreach ($k in $keptItems) {
      if ($k.action -eq 'convert') {
        $ffArgs.Add("-c:a:$outA"); $ffArgs.Add('eac3')
        $ffArgs.Add("-ac:a:$outA"); $ffArgs.Add([string]$k.ch)
        $ffArgs.Add("-b:a:$outA"); $ffArgs.Add("$($k.kbps)k")
      } else {
        $ffArgs.Add("-c:a:$outA"); $ffArgs.Add('copy')
      }
      $outA++
    }
    if ($isMp4) { $ffArgs.Add('-movflags'); $ffArgs.Add('+faststart') }
    $ffArgs.Add($localOut)

    $totalSw = [Diagnostics.Stopwatch]::StartNew()
    $procSw  = [Diagnostics.Stopwatch]::StartNew()
    Write-Host "  Running single-pass ffmpeg..." -ForegroundColor Cyan
    & $ffmpeg @ffArgs
    $rc = $LASTEXITCODE
    if ($rc -ne 0 -or -not ([IO.File]::Exists($localOut))) {
      Write-Host "  FAILED (ffmpeg exit $rc). Original untouched." -ForegroundColor Red
      Log-Line "FAIL_FFMPEG | $titleKey | rc=$rc"
      if ([IO.File]::Exists($localOut)) { Remove-Item -LiteralPath $localOut -Force -EA SilentlyContinue }
      $remainingBytes -= [int64]$p.origSize
      $failed++; continue
    }

    # Verify video count, audio count, duration, and non-trivial file size via ffprobe
    Write-Host "  Verifying output with ffprobe..." -ForegroundColor Gray
    $vRaw = & $ffprobe -v quiet -print_format json -show_streams -show_format -- $localOut 2>$null
    $vOk = $false
    $newSize = ([IO.FileInfo]::new($localOut)).Length
    if ($vRaw) {
      $vInfo = $vRaw | ConvertFrom-Json
      $newV = @($vInfo.streams | Where-Object { $_.codec_type -eq 'video' }).Count
      $newA = @($vInfo.streams | Where-Object { $_.codec_type -eq 'audio' }).Count
      $newDur = if ($vInfo.format -and $vInfo.format.duration) { [double]$vInfo.format.duration } else { 0 }
      $durDiff = [math]::Abs($newDur - [double]$p.dur)
      if ($newV -eq $p.vCount -and $newA -eq $expectedA -and $durDiff -lt 3.0 -and $newSize -gt 10MB) {
        $vOk = $true
      } else {
        Write-Host ("  VERIFY FAILED: v={0}/{1} a={2}/{3} durDiff={4:N1}s size={5}" -f $newV,$p.vCount,$newA,$expectedA,$durDiff,$newSize) -ForegroundColor Red
      }
    }
    $procSw.Stop()
    if (-not $vOk) {
      Log-Line "FAIL_VERIFY | $titleKey"
      Remove-Item -LiteralPath $localOut -Force -EA SilentlyContinue
      $remainingBytes -= [int64]$p.origSize
      $failed++; continue
    }
    if ($newSize -ge [int64]$p.origSize) {
      $growMB = [math]::Round(($newSize - [int64]$p.origSize) / 1MB, 1)
      Write-Host ("  SKIP (not smaller: +{0} MB) - keeping original untouched" -f $growMB) -ForegroundColor Yellow
      Log-Line "SKIP_NO_SAVINGS | $($p.mode) | $titleKey | diff=+${growMB}MB"
      Remove-Item -LiteralPath $localOut -Force -EA SilentlyContinue
      $path | Add-Content $donePath -Encoding UTF8
      [void]$completed.paths.Add($path)
      [void]$completed.titles.Add($titleKey)
      $remainingBytes = [math]::Max([int64]0, $remainingBytes - [int64]$p.origSize)
      $skipped++; continue
    }

    # Staged atomic swap: upload -> byte-verify -> rename original to .bak -> rename new into place -> remove .bak
    try {
      $xferSw = [Diagnostics.Stopwatch]::StartNew()
      if (-not $cfg.inPlaceTemp) {
        $destFree = Get-FreeSpaceBytes $dir
        $needDest = $newSize + 2GB
        if ($destFree -ge 0 -and $destFree -lt $needDest) {
          throw ("Low destination space: {0:N1} GB free, need {1:N1} GB" -f ($destFree/1GB), ($needDest/1GB))
        }
        Copy-WithProgress $localOut $stageOut
        $stageSize = ([IO.FileInfo]::new($stageOut)).Length
        if ($stageSize -ne $newSize) {
          throw "Byte mismatch after upload ($stageSize != $newSize)"
        }
      }
      Rename-Item -LiteralPath $path -NewName ([IO.Path]::GetFileName($bakPath)) -Force -ErrorAction Stop
      try {
        Rename-Item -LiteralPath $stageOut -NewName ([IO.Path]::GetFileName($path)) -Force -ErrorAction Stop
      } catch {
        # Roll back original filename if final rename fails
        Rename-Item -LiteralPath $bakPath -NewName ([IO.Path]::GetFileName($path)) -Force -ErrorAction Stop
        throw $_
      }
      if ($cfg.preserveTimestamp -and $null -ne $origMtime) {
        try { [IO.File]::SetLastWriteTimeUtc($path, $origMtime) } catch {}
      }
      Remove-Item -LiteralPath $bakPath -Force -EA SilentlyContinue
      if (-not $cfg.inPlaceTemp) { Remove-Item -LiteralPath $localOut -Force -EA SilentlyContinue }
      $xferSw.Stop()
      $totalSw.Stop()

      $saved = [int64]$p.origSize - $newSize
      $totalSavedBytes += $saved
      $done++
      $processedBytes += [int64]$p.origSize
      $processedSec   += $totalSw.Elapsed.TotalSeconds
      $remainingBytes  = [math]::Max([int64]0, $remainingBytes - [int64]$p.origSize)

      $mbps = if (-not $cfg.inPlaceTemp -and $xferSw.Elapsed.TotalSeconds -gt 0.1) { [math]::Round(($newSize / 1MB) / $xferSw.Elapsed.TotalSeconds, 1) } else { 0 }
      $etaStr = 'n/a'
      if ($processedBytes -gt 0 -and $processedSec -gt 1) {
        $etaSec = ($remainingBytes / ($processedBytes / $processedSec))
        $etaStr = Format-Span ([TimeSpan]::FromSeconds($etaSec))
      }

      $path | Add-Content $donePath -Encoding UTF8
      [void]$completed.paths.Add($path)
      [void]$completed.titles.Add($titleKey)

      Write-Host ("  DONE | Proc: {0} | Xfer: {1} ({2} MB/s) | Total: {3} | Session: {4} | ETA: ~{5}" -f (Format-Span $procSw.Elapsed), (Format-Span $xferSw.Elapsed), $mbps, (Format-Span $totalSw.Elapsed), (Format-Span $sessionSw.Elapsed), $etaStr) -ForegroundColor Green
      Write-Host ("  Saved: {0:N1} MB  (Session total: {1:N2} GB)" -f ($saved / 1MB), ($totalSavedBytes / 1GB)) -ForegroundColor Yellow
      Log-Line ("OK | {0} | {1} | savedMB={2} | proc={3} | xfer={4} ({5}MB/s) | total={6} | eta={7}" -f $p.mode, $titleKey, [math]::Round($saved/1MB,1), (Format-Span $procSw.Elapsed), (Format-Span $xferSw.Elapsed), $mbps, (Format-Span $totalSw.Elapsed), $etaStr)
    } catch {
      Write-Host "  SWAP FAILED: $($_.Exception.Message). Original preserved." -ForegroundColor Red
      Log-Line "FAIL_SWAP | $titleKey | $($_.Exception.Message)"
      if ([IO.File]::Exists($stageOut)) { Remove-Item -LiteralPath $stageOut -Force -EA SilentlyContinue }
      if (-not $cfg.inPlaceTemp -and [IO.File]::Exists($localOut)) { Remove-Item -LiteralPath $localOut -Force -EA SilentlyContinue }
      $remainingBytes -= [int64]$p.origSize
      $failed++
    }
  }

  $sessionSw.Stop()
  Write-Host "`n================ DBLSPACE FINISHED =================" -ForegroundColor Cyan
  Write-Host ("  Optimized     : {0}  (Auto-resumed skipped: {1})" -f $done, $resumedSkip) -ForegroundColor Green
  Write-Host ("  Manual Skip   : {0}" -f $skipped) -ForegroundColor Gray
  Write-Host ("  Failed        : {0}" -f $failed) -ForegroundColor $(if($failed -gt 0){'Red'}else{'Gray'})
  Write-Host ("  Session Saved : {0:N2} GB" -f ($totalSavedBytes / 1GB)) -ForegroundColor Yellow
  Write-Host ("  Session Time  : {0}" -f (Format-Span $sessionSw.Elapsed)) -ForegroundColor Cyan
  Write-Host ("  Log           : {0}" -f $logPath) -ForegroundColor Gray
  Write-Host "====================================================" -ForegroundColor Cyan
}

while ($true) {
  $srcLabel = if ($scanSource -eq 'RADARR') { "RADARR AUDIT ($($cfg.radarrAuditPath))" }
              elseif ($cfg.libraryPath) { "PLAIN FOLDER ($($cfg.libraryPath))" }
              else { 'PLAIN FOLDER (prompt on scan)' }

  Write-Host "`n================================================================" -ForegroundColor Cyan
  Write-Host "  DBLSPACE v1.0 - One-Pass Media Audio Optimizer" -ForegroundColor Cyan
  Write-Host "================================================================" -ForegroundColor Cyan
  Write-Host ("  [F] Scan Source              : {0}" -f $srcLabel) -ForegroundColor Cyan
  Write-Host ("  [A] Strip Foreign Dubs       : {0}" -f $(if($optForeignDubs){'ON'}else{'OFF'})) -ForegroundColor $(if($optForeignDubs){'Green'}else{'DarkGray'})
  Write-Host ("  [B] Commentary / Extra Eng   : {0}" -f $optCommentary) -ForegroundColor $(if($optCommentary -ne 'OFF'){'Green'}else{'DarkGray'})
  Write-Host ("  [C] Lossless -> EAC3         : {0}  (preserves Atmos: {1})" -f $(if($optLossless){'ON'}else{'OFF'}), $(if($cfg.preserveAtmos){'YES'}else{'NO'})) -ForegroundColor $(if($optLossless){'Green'}else{'DarkGray'})
  Write-Host ("  [S] Filter Extra Subtitles   : {0}" -f $(if($optSubs){'ON'}else{'OFF'})) -ForegroundColor $(if($optSubs){'Green'}else{'DarkGray'})
  Write-Host ("  [M] Manual Approve Mode      : {0}" -f $(if($manual){'ON (Y/N/A/Q)'}else{'OFF (AUTO)'})) -ForegroundColor $(if($manual){'Yellow'}else{'Green'})
  Write-Host "----------------------------------------------------------------" -ForegroundColor DarkGray
  Write-Host "  [1] Dry-Run SCAN (read-only ffprobe, builds combined plan)" -ForegroundColor White
  Write-Host "  [2] Run ONE-PASS Optimizer (auto-resumes, skips done files)" -ForegroundColor White
  Write-Host "  [Q] Quit" -ForegroundColor Gray
  Write-Host "================================================================" -ForegroundColor Cyan
  $choice = (Read-Host 'Choice').Trim().ToUpper()
  if ($choice -eq 'F') {
    if ($scanSource -eq 'FOLDER' -and $cfg.radarrAuditPath -and [IO.File]::Exists($cfg.radarrAuditPath)) { $scanSource = 'RADARR' }
    else { $scanSource = 'FOLDER' }
  } elseif ($choice -eq 'A') {
    $optForeignDubs = -not $optForeignDubs
  } elseif ($choice -eq 'B') {
    if ($optCommentary -eq 'COMMENTARY') { $optCommentary = 'ALL_EXTRA' }
    elseif ($optCommentary -eq 'ALL_EXTRA') { $optCommentary = 'OFF' }
    else { $optCommentary = 'COMMENTARY' }
  } elseif ($choice -eq 'C') {
    $optLossless = -not $optLossless
  } elseif ($choice -eq 'S') {
    $optSubs = -not $optSubs
  } elseif ($choice -eq 'M') {
    $manual = -not $manual
  } elseif ($choice -eq '1') {
    Run-Scan | Out-Null
  } elseif ($choice -eq '2') {
    Run-Optimize
  } elseif ($choice -eq 'Q') {
    break
  }
}
