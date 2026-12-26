$scriptDirForPrompt = Split-Path -Parent $MyInvocation.MyCommand.Path
. (Join-Path $scriptDirForPrompt 'Notflix_ErrorPrompt.ps1')
$Host.UI.RawUI.WindowTitle = 'Notflix One-Pass Audio Optimizer v2.2'

$scriptDir  = Split-Path -Parent $MyInvocation.MyCommand.Path
$configPath = Join-Path $scriptDir 'notflix_audio_optimizer_config.json'
$planPath   = Join-Path $scriptDir 'notflix_audio_optimizer_plan.json'
$donePath   = Join-Path $scriptDir 'notflix_audio_optimizer_done.txt'
$ignorePath = Join-Path $scriptDir 'notflix_audio_optimizer_ignore.txt'
$logPath    = Join-Path $scriptDir 'Notflix_Audio_Optimizer.log'

# Default config (overridden by local config.json if present)
$cfg = [pscustomobject]@{
  libraryPath       = ''
  comedyPath        = ''
  radarrAuditPath   = 'radarr_audio_audit.json'
  skipTitles        = @()
  keepAudioLangs    = @('eng','en')
  preserveAtmos     = $true
  defaultScanSource = 'FOLDER'
  preserveTimestamp = $false
  minSaveMB         = 300
}

if ([IO.File]::Exists($configPath)) {
  try {
    $loaded = Get-Content $configPath -Raw | ConvertFrom-Json
    if ($loaded.libraryPath)       { $cfg.libraryPath = [string]$loaded.libraryPath }
    if ($loaded.comedyPath)        { $cfg.comedyPath = [string]$loaded.comedyPath }
    if ($loaded.radarrAuditPath)   { $cfg.radarrAuditPath = [string]$loaded.radarrAuditPath }
    if ($null -ne $loaded.skipTitles)        { $cfg.skipTitles = @($loaded.skipTitles) }
    if ($null -ne $loaded.keepAudioLangs)    { $cfg.keepAudioLangs = @($loaded.keepAudioLangs) }
    if ($null -ne $loaded.preserveAtmos)     { $cfg.preserveAtmos = [bool]$loaded.preserveAtmos }
    if ($loaded.defaultScanSource) { $cfg.defaultScanSource = [string]$loaded.defaultScanSource }
    if ($null -ne $loaded.preserveTimestamp) { $cfg.preserveTimestamp = [bool]$loaded.preserveTimestamp }
    if ($null -ne $loaded.minSaveMB)         { $cfg.minSaveMB = [int]$loaded.minSaveMB }
  } catch {
    Write-Host "WARNING: Could not parse $configPath, using defaults." -ForegroundColor Yellow
  }
}

if ($cfg.radarrAuditPath -and -not [IO.Path]::IsPathRooted($cfg.radarrAuditPath)) {
  $cfg.radarrAuditPath = Join-Path $scriptDir $cfg.radarrAuditPath
}

$scanSource     = if ($cfg.defaultScanSource -eq 'RADARR' -and [IO.File]::Exists($cfg.radarrAuditPath)) { 'RADARR' } else { 'FOLDER' }
$optForeignDubs = $true
$optCommentary  = 'ALL_EXTRA'    # COMMENTARY | ALL_EXTRA | OFF
$optLossless    = $true
$manual         = $true

function Find-Tool($name) {
  $c = Get-Command $name -EA SilentlyContinue
  if ($c) { return $c.Source }
  return (Get-ChildItem "$env:LOCALAPPDATA\Microsoft\WinGet\Packages" -Filter $name -Recurse -EA SilentlyContinue | Select-Object -First 1 -ExpandProperty FullName)
}

$ffmpeg  = Find-Tool 'ffmpeg.exe'
$ffprobe = Find-Tool 'ffprobe.exe'
if (-not $ffmpeg -or -not $ffprobe) {
  Write-Host "ERROR: Could not find ffmpeg.exe or ffprobe.exe." -ForegroundColor Red
  Read-Host 'Press Enter to exit' | Out-Null
  exit 1
}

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

# 'score' removed from commentary list: alternate musical scores (esp. silent films) are content, not commentary
$commRegex  = 'commentary|director|cast|crew|critic|historian|isolated|descriptive|description|visually impaired|blind|trivia|bonus|interview|making'
$scoreRegex = '\b(score|music|musical|organ|piano|orchestra|quintet|quartet|ensemble|accompaniment|soundtrack|symphony|alloy orchestra|mont alto)\b'

function Log-Line($msg) {
  "$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') $msg" | Add-Content $logPath -Encoding UTF8
}

function Should-SkipTitle($title) {
  foreach ($s in @($cfg.skipTitles)) {
    if ($s -and $title -match [regex]::Escape($s)) { return $true }
  }
  return $false
}

function Get-IgnoredSet {
  $set = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
  if ([IO.File]::Exists($ignorePath)) {
    foreach ($line in (Get-Content $ignorePath -EA SilentlyContinue)) {
      $v = $line.Trim()
      if ($v) { [void]$set.Add($v) }
    }
  }
  return ,$set
}

function Add-Ignored([string]$path, [string]$titleKey) {
  $ignored = Get-IgnoredSet
  if (-not $ignored.Contains($path)) { $path | Add-Content $ignorePath -Encoding UTF8 }
  Log-Line "IGNORE | $titleKey | $path"
}

function Read-OptimizeKey {
  try {
    if (-not [Console]::KeyAvailable) { return '' }
    $k = [Console]::ReadKey($true)
    return ([string]$k.KeyChar).ToUpper()
  } catch { return '' }
}

function Quote-ProcessArg([string]$a) {
  if ($null -eq $a) { return '""' }
  if ($a -notmatch '[\s"]') { return $a }
  return '"' + ($a -replace '(\\*)"', '$1$1\"' -replace '(\\+)$', '$1$1') + '"'
}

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
      if ($line -match '^\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2} (?:OK|SKIP_NO_SAVINGS) \| [^|]+ \| ([^|]+) \|') {
        [void]$doneTitles.Add($Matches[1].Trim())
      }
    }
  }
  return @{ paths=$donePaths; titles=$doneTitles }
}

function Format-Span($ts) {
  if ($ts.TotalHours -ge 1) {
    return ("{0:00}:{1:00}:{2:00}" -f [int][math]::Floor($ts.TotalHours), $ts.Minutes, $ts.Seconds)
  }
  return ("{0:00}:{1:00}" -f $ts.Minutes, $ts.Seconds)
}

Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
public static class Win32Disk {
  [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
  public static extern bool GetDiskFreeSpaceEx(string lpDirectoryName, out ulong lpFreeBytesAvailable, out ulong lpTotalNumberOfBytes, out ulong lpTotalNumberOfFreeBytes);
}
"@ -EA SilentlyContinue

function Get-ConsoleWidth {
  try {
    $w = [Console]::WindowWidth
    if ($w -gt 20) { return $w - 1 }
  } catch {}
  return 119
}

function Write-StatusLine($text, $color) {
  $w = Get-ConsoleWidth
  if ($text.Length -gt $w) { $text = $text.Substring(0, $w) }
  if (-not $color) { $color = 'Gray' }
  Write-Host ("`r" + $text.PadRight($w)) -NoNewline -ForegroundColor $color
  $script:statusLineActive = $true
}

function Clear-StatusLine {
  if ($script:statusLineActive) {
    $w = Get-ConsoleWidth
    Write-Host ("`r" + (' ' * $w) + "`r") -NoNewline
    $script:statusLineActive = $false
  }
}
$script:statusLineActive = $false

function Test-RealVideoStream($st) {
  # True for actual video streams; false for embedded cover art (attached_pic)
  if ($st.codec_type -ne 'video') { return $false }
  if ($st.disposition -and $st.disposition.attached_pic -eq 1) { return $false }
  return $true
}

function Get-FreeSpaceBytes($folderPath) {
  try {
    [uint64]$avail = 0; [uint64]$total = 0; [uint64]$free = 0
    if ([Win32Disk]::GetDiskFreeSpaceEx($folderPath, [ref]$avail, [ref]$total, [ref]$free)) {
      return [int64]$avail
    }
  } catch {}
  return [int64]-1
}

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
        Write-StatusLine ("  Uploading: {0,5:N1}% ({1:N2} / {2:N2} GB) | {3:N1} MB/s | Elapsed: {4}" -f $pct, ($copied/1GB), ($total/1GB), $mbps, (Format-Span $sw.Elapsed)) 'Gray'
      }
    }
    Clear-StatusLine
  } finally {
    $outStream.Dispose()
    $inStream.Dispose()
  }
}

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

function Get-LocalTempDir {
  $best = "$env:TEMP\NotflixAudioOptTemp"
  $bestFree = [int64]0
  # Use whichever ready fixed drive has the most free space (no specific drive letter assumed).
  $sysRoot = [IO.Path]::GetPathRoot($env:SystemRoot)
  foreach ($di in [IO.DriveInfo]::GetDrives()) {
    try {
      if ($di.IsReady -and $di.DriveType -eq 'Fixed' -and $di.AvailableFreeSpace -gt $bestFree) {
        $bestFree = $di.AvailableFreeSpace
        $best = if ($di.Name -eq $sysRoot) { "$env:TEMP\NotflixAudioOptTemp" } else { "$($di.Name)NotflixAudioOptTemp" }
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

function Get-TargetSpec($channels) {
  if ($channels -ge 6) { return @{ ch=6; kbps=640; label='EAC3 5.1 640k' } }
  if ($channels -ge 3) { return @{ ch=$channels; kbps=448; label="EAC3 ${channels}ch 448k" } }
  if ($channels -eq 2) { return @{ ch=2; kbps=256; label='EAC3 2.0 256k' } }
  return @{ ch=1; kbps=192; label='EAC3 1.0 192k' }
}

function Build-RadarrAuditJson($movies) {
  # Classifies Radarr /api/v3/movie records into the audit buckets the scanner reads.
  $eng  = [Collections.Generic.List[object]]::new()
  $forn = [Collections.Generic.List[object]]::new()
  $multi = [Collections.Generic.List[object]]::new()
  $ll   = [Collections.Generic.List[object]]::new()
  $withFile = 0
  $engCodes = @('eng','en','english')
  $losslessRx = 'truehd|dts-hd ma|dts-hd master|dts-hd hra|dtshd|flac|pcm|lpcm'

  foreach ($m in @($movies)) {
    if (-not $m.hasFile -or -not $m.movieFile) { continue }
    $withFile++
    $mf = $m.movieFile
    $mi = $mf.mediaInfo
    $origLang = 'Unknown'
    if ($m.originalLanguage -and $m.originalLanguage.name) { $origLang = [string]$m.originalLanguage.name }

    $rt = 100.0
    if ($mi -and $mi.runTime) {
      $parts = @(([string]$mi.runTime).Split(':'))
      try {
        if ($parts.Count -eq 3) { $rt = [double]$parts[0] * 60 + [double]$parts[1] + [double]$parts[2] / 60 }
        elseif ($parts.Count -eq 2) { $rt = [double]$parts[0] + [double]$parts[1] / 60 }
        elseif ($parts.Count -eq 1 -and $parts[0] -match '^[\d\.]+$') { $rt = [double]$parts[0] }
      } catch {}
    }
    if ($rt -le 0) { $rt = 100.0 }

    $langs = @()
    if ($mi -and $mi.audioLanguages) {
      $langs = @(([string]$mi.audioLanguages).ToLower() -split '[/,;]' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    }
    $streamCount = 0
    if ($mi -and $mi.audioStreamCount) { try { $streamCount = [int]$mi.audioStreamCount } catch {} }
    if ($streamCount -le 0) { $streamCount = $langs.Count }

    $codec = ''
    if ($mi -and $mi.audioCodec) { $codec = [string]$mi.audioCodec }

    $item = [pscustomobject]@{
      title    = [string]$m.title
      year     = $m.year
      path     = [string]$mf.path
      origLang = $origLang
      rt       = [math]::Round($rt, 2)
      codec    = $codec
      streams  = $streamCount
      langs    = ($langs -join ',')
    }

    $isEngOrig = ($origLang -eq 'English')
    $foreignLangs = @($langs | Where-Object { $_ -notin $engCodes -and $_ -notin @('und','unknown','') })
    $engLangs = @($langs | Where-Object { $_ -in $engCodes })

    if ($isEngOrig -and $foreignLangs.Count -gt 0) { $eng.Add($item) }
    if (-not $isEngOrig -and $origLang -ne 'Unknown' -and $streamCount -ge 3) { $forn.Add($item) }
    if ($isEngOrig -and $foreignLangs.Count -eq 0 -and ($engLangs.Count -ge 2 -or ($streamCount -ge 2 -and $langs.Count -eq 0))) { $multi.Add($item) }
    if ($codec -match $losslessRx) { $ll.Add($item) }
  }

  $obj = [ordered]@{
    generatedAt        = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')
    totalMoviesWithFile = $withFile
    engWithForeignDubs = @($eng)
    foreignOver2Tracks = @($forn)
    engMultiEngOnly    = @($multi)
    losslessFiles      = @($ll)
  }
  $summary = "Refreshed Radarr audit: $withFile movies with files | lossless $($ll.Count) | English w/ foreign dubs $($eng.Count) | foreign w/ 3+ tracks $($forn.Count) | multi-English $($multi.Count)"
  return @{ text = ($obj | ConvertTo-Json -Depth 6); summary = $summary }
}

function Refresh-RadarrAudit {
  # Rebuilds $cfg.radarrAuditPath from the live Radarr API. Never prints or logs the API key.
  $outPath = $cfg.radarrAuditPath
  $cfgXml  = 'C:\ProgramData\Radarr\config.xml'
  Write-Host "`nRefreshing Radarr audit -> $outPath ..." -ForegroundColor Yellow
  Log-Line "=== Radarr audit refresh started ==="

  $apiKey = $null
  $port = 7878
  $urlBase = ''
  $denied = $false
  try {
    if (-not [IO.File]::Exists($cfgXml)) { throw "Radarr config not found: $cfgXml" }
    [xml]$xc = Get-Content -LiteralPath $cfgXml -Raw -EA Stop
    $apiKey = [string]$xc.Config.ApiKey
    if ($xc.Config.Port) { $port = [int]$xc.Config.Port }
    if ($xc.Config.UrlBase) { $urlBase = ([string]$xc.Config.UrlBase).Trim('/') }
  } catch [System.UnauthorizedAccessException] {
    $denied = $true
  } catch {
    if ($_.Exception.InnerException -is [System.UnauthorizedAccessException] -or $_.Exception.Message -match 'denied') { $denied = $true }
    else {
      Write-Host "  ERROR: $($_.Exception.Message)" -ForegroundColor Red
      Log-Line "RADARR_REFRESH_FAIL | $($_.Exception.Message)"
      return $false
    }
  }

  if ($denied) {
    # Not elevated: an elevated helper reads Radarr config, queries the API, and saves the raw
    # movie list (no API key) to a temp file; this script then classifies it and writes the audit.
    Write-Host "  Radarr config needs administrator access. Approve the Windows prompt to continue..." -ForegroundColor Yellow
    $stamp   = [guid]::NewGuid().ToString('N').Substring(0,8)
    $tmpPs1  = Join-Path $env:TEMP "notflix_radarr_refresh_$stamp.ps1"
    $tmpJson = Join-Path $env:TEMP "notflix_radarr_refresh_$stamp.movies.json"
    $status  = Join-Path $env:TEMP "notflix_radarr_refresh_$stamp.status.txt"
    $helper = @'
param([string]$JsonPath, [string]$StatusPath)
$ErrorActionPreference = 'Stop'
try {
  [xml]$xc = Get-Content -LiteralPath 'C:\ProgramData\Radarr\config.xml' -Raw
  $apiKey = [string]$xc.Config.ApiKey
  $port = 7878
  if ($xc.Config.Port) { $port = [int]$xc.Config.Port }
  $urlBase = ''
  if ($xc.Config.UrlBase) { $urlBase = ([string]$xc.Config.UrlBase).Trim('/') }
  $base = "http://127.0.0.1:$port"
  if ($urlBase) { $base += "/$urlBase" }
  $resp = Invoke-WebRequest -Uri "$base/api/v3/movie" -Headers @{ 'X-Api-Key' = $apiKey } -UseBasicParsing -TimeoutSec 300
  [IO.File]::WriteAllText($JsonPath, [string]$resp.Content, (New-Object Text.UTF8Encoding($false)))
  'OK' | Set-Content -LiteralPath $StatusPath -Encoding UTF8
} catch {
  "FAIL|$($_.Exception.Message)" | Set-Content -LiteralPath $StatusPath -Encoding UTF8
}
'@
    Set-Content -LiteralPath $tmpPs1 -Value $helper -Encoding UTF8
    try {
      Start-Process powershell -Verb RunAs -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$tmpPs1`" -JsonPath `"$tmpJson`" -StatusPath `"$status`"" -Wait
    } catch {
      Write-Host "  Elevation cancelled or failed: $($_.Exception.Message)" -ForegroundColor Red
      Log-Line "RADARR_REFRESH_FAIL | elevation: $($_.Exception.Message)"
    }
    $ok = $false
    $st = ''
    if ([IO.File]::Exists($status)) { $st = (Get-Content -LiteralPath $status -Raw).Trim() }
    if ($st -eq 'OK' -and [IO.File]::Exists($tmpJson)) {
      try {
        $movies = @(Get-Content -LiteralPath $tmpJson -Raw | ConvertFrom-Json | ForEach-Object { $_ })
        $json = Build-RadarrAuditJson $movies
        [IO.File]::WriteAllText($outPath, $json.text, (New-Object Text.UTF8Encoding($false)))
        Write-Host "  $($json.summary)" -ForegroundColor Green
        Log-Line "RADARR_REFRESH_OK | $($json.summary)"
        $ok = $true
      } catch {
        Write-Host "  ERROR: Could not build audit: $($_.Exception.Message)" -ForegroundColor Red
        Log-Line "RADARR_REFRESH_FAIL | build: $($_.Exception.Message)"
      }
    } elseif ($st) {
      Write-Host "  Refresh failed: $st" -ForegroundColor Red
      Log-Line "RADARR_REFRESH_FAIL | $st"
    } else {
      Write-Host "  Refresh did not run (UAC prompt declined or no status returned)." -ForegroundColor Red
      Log-Line "RADARR_REFRESH_FAIL | no status"
    }
    Remove-Item -LiteralPath $tmpPs1 -Force -EA SilentlyContinue
    Remove-Item -LiteralPath $tmpJson -Force -EA SilentlyContinue
    Remove-Item -LiteralPath $status -Force -EA SilentlyContinue
    return $ok
  }

  if (-not $apiKey) {
    Write-Host "  ERROR: No API key found in Radarr config." -ForegroundColor Red
    Log-Line "RADARR_REFRESH_FAIL | no api key"
    return $false
  }
  try {
    $base = "http://127.0.0.1:$port"
    if ($urlBase) { $base += "/$urlBase" }
    $movies = @(Invoke-RestMethod -Uri "$base/api/v3/movie" -Headers @{ 'X-Api-Key' = $apiKey } -TimeoutSec 300 | ForEach-Object { $_ })
  } catch {
    Write-Host "  ERROR: Could not query Radarr API: $($_.Exception.Message)" -ForegroundColor Red
    Log-Line "RADARR_REFRESH_FAIL | api: $($_.Exception.Message)"
    return $false
  } finally {
    $apiKey = $null
  }
  try {
    $json = Build-RadarrAuditJson $movies
    [IO.File]::WriteAllText($outPath, $json.text, (New-Object Text.UTF8Encoding($false)))
  } catch {
    Write-Host "  ERROR: Could not write audit: $($_.Exception.Message)" -ForegroundColor Red
    Log-Line "RADARR_REFRESH_FAIL | write: $($_.Exception.Message)"
    return $false
  }
  Write-Host "  $($json.summary)" -ForegroundColor Green
  Log-Line "RADARR_REFRESH_OK | $($json.summary)"
  return $true
}

function Get-VideoFilesWithProgress($root) {
  # Recursive enumeration with a live counter so large libraries visibly make progress
  $exts = @('.mkv','.mp4','.m4v','.mov')
  $found = [Collections.Generic.List[object]]::new()
  $dirs = [Collections.Generic.Stack[string]]::new()
  $dirs.Push($root)
  $sw = [Diagnostics.Stopwatch]::StartNew()
  $lastMs = -1000
  $seen = 0
  $dirErr = 0
  while ($dirs.Count -gt 0) {
    $d = $dirs.Pop()
    try {
      foreach ($sub in [IO.Directory]::EnumerateDirectories($d)) { $dirs.Push($sub) }
    } catch { $dirErr++ }
    $filesHere = @()
    try { $filesHere = @([IO.Directory]::EnumerateFiles($d)) } catch { $dirErr++ }
    foreach ($fp in $filesHere) {
      $seen++
      $ext = [IO.Path]::GetExtension($fp).ToLower()
      if ($exts -contains $ext) {
        try { $found.Add([IO.FileInfo]::new($fp)) } catch {}
      }
      if (($seen % 100) -eq 0 -or ($sw.ElapsedMilliseconds - $lastMs) -ge 300) {
        $lastMs = $sw.ElapsedMilliseconds
        Write-StatusLine ("Preparing scan: enumerating video files... {0:N0} found ({1})" -f $found.Count, (Format-Span $sw.Elapsed)) 'Yellow'
      }
    }
    if (($sw.ElapsedMilliseconds - $lastMs) -ge 300) {
      $lastMs = $sw.ElapsedMilliseconds
      Write-StatusLine ("Preparing scan: enumerating video files... {0:N0} found ({1})" -f $found.Count, (Format-Span $sw.Elapsed)) 'Yellow'
    }
  }
  Clear-StatusLine
  Write-Host ("Enumerated {0:N0} video files under {1} in {2}" -f $found.Count, $root, (Format-Span $sw.Elapsed)) -ForegroundColor Yellow
  if ($dirErr -gt 0) { Write-Host "  ($dirErr folder(s) could not be read and were skipped)" -ForegroundColor DarkYellow }
  return ,$found
}

function Run-Scan {
  if (-not $optForeignDubs -and $optCommentary -eq 'OFF' -and -not $optLossless) {
    Write-Host "`nAll rules are OFF. Turn at least one rule ON first." -ForegroundColor Yellow
    return $null
  }

  Log-Line "=== One-Pass Optimizer v2 Scan started | Source=$scanSource | Foreign=$optForeignDubs | Comm=$optCommentary | Lossless=$optLossless ==="
  $candidates = @()

  if ($scanSource -eq 'RADARR') {
    if (-not [IO.File]::Exists($cfg.radarrAuditPath)) {
      Write-Host "Missing Radarr audit file: $($cfg.radarrAuditPath)" -ForegroundColor Red
      return $null
    }
    $audit = Get-Content $cfg.radarrAuditPath -Raw | ConvertFrom-Json
    $byPath = @{}
    function Add-Cand($x, $flag) {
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
      foreach ($x in $audit.engWithForeignDubs) { Add-Cand $x 'eng_dubs' }
      foreach ($x in $audit.foreignOver2Tracks) { Add-Cand $x 'for_extra' }
    }
    if ($optCommentary -ne 'OFF') {
      foreach ($x in $audit.engMultiEngOnly) { Add-Cand $x 'multi_eng' }
    }
    if ($optLossless) {
      foreach ($x in $audit.losslessFiles) { Add-Cand $x 'lossless' }
    }
    $candidates = @($byPath.Values | Sort-Object title, year)
    # Radarr does not list Comedy Specials, so add those files from the folder.
    $comedyRoot = $cfg.comedyPath
    if ($comedyRoot) {
      $comedyReady = $true
      while (-not [IO.Directory]::Exists($comedyRoot)) {
        $choice = Ask-NotflixError ("Comedy Specials not found: " + $comedyRoot)
        if ($choice -eq 'R') { continue }
        if ($choice -eq 'M') { return $null }
        $comedyReady = $false
        break
      }
      if ($comedyReady) {
        Write-Host "`nPreparing scan: enumerating Comedy Specials under $comedyRoot ..." -ForegroundColor Yellow
        $seenPaths = @{}
        foreach ($c in $candidates) { $seenPaths[$c.path.ToLower()] = $true }
        foreach ($f in (Get-VideoFilesWithProgress $comedyRoot)) {
          if ($seenPaths.ContainsKey($f.FullName.ToLower())) { continue }
          $t = $f.BaseName
          $y = 0
          if ($f.Directory.Name -match '^(.+?)\s*\((\d{4})\)') { $t = $Matches[1].Trim(); $y = [int]$Matches[2] }
          $candidates += [pscustomobject]@{
            path = $f.FullName; title = $t; year = $y; origLang = 'Unknown'; rt = 100; codecHint = ''
          }
        }
        $candidates = @($candidates | Sort-Object title, year)
      }
    }
  } else {
    $roots = @($cfg.libraryPath)
    if ($cfg.comedyPath) { $roots += $cfg.comedyPath }
    $list = [Collections.Generic.List[object]]::new()
    foreach ($root in $roots) {
      $rootReady = $true
      while (-not [IO.Directory]::Exists($root)) {
        $choice = Ask-NotflixError ("Library path not found: " + $root)
        if ($choice -eq 'R') { continue }
        if ($choice -eq 'M') { return $null }
        $rootReady = $false
        break
      }
      if (-not $rootReady) {
        Write-Host ("  Skipped: " + $root) -ForegroundColor Yellow
        continue
      }
      Write-Host "`nPreparing scan: enumerating video files under $root ..." -ForegroundColor Yellow
      $files = Get-VideoFilesWithProgress $root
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
    }
    $candidates = @($list | Sort-Object title, year)
  }

  Write-Host "`nScanning $($candidates.Count) unique movies with ffprobe (read-only)..." -ForegroundColor Yellow
  $sw = [Diagnostics.Stopwatch]::StartNew()
  $plan = [Collections.Generic.List[object]]::new()
  $idx = 0; $missing = 0; $probeErr = 0; $skippedFav = 0; $alreadyClean = 0; $comboCount = 0; $scanHitBytes = [int64]0

  $completedScan = Get-CompletedSets
  $ignoredScan = Get-IgnoredSet
  foreach ($m in $candidates) {
    $idx++
    $path = $m.path
    $hitsGB = [math]::Round($scanHitBytes / 1GB, 2)
    Write-StatusLine ("[{0}/{1}] Scanning: {2} ({3}) | Hits: {4} (~{5} GB) | Elapsed: {6}" -f $idx, $candidates.Count, $m.title, $m.year, $plan.Count, $hitsGB, (Format-Span $sw.Elapsed)) 'Gray'

    if (Should-SkipTitle $m.title) {
      Log-Line "SKIP_FAV | $($m.title) ($($m.year))"
      $skippedFav++; continue
    }
    if ($ignoredScan.Contains($path) -or $ignoredScan.Contains("$($m.title) ($($m.year))")) {
      Log-Line "IGNORE | $($m.title) ($($m.year))"
      continue
    }
    $scanTitleKey = "$($m.title) ($($m.year))"
    if ($completedScan.paths.Contains($path) -or $completedScan.titles.Contains($scanTitleKey)) {
      $alreadyClean++; continue
    }
    if (-not ([IO.File]::Exists($path))) {
      Log-Line "MISSING | $($m.title) ($($m.year)) | $path"
      $missing++; continue
    }

    $raw = $null
    while ($true) {
      $raw = & $ffprobe -v quiet -print_format json -show_streams -show_format -- $path 2>$null
      if ($raw) { break }
      $choice = Ask-NotflixError ("ffprobe could not read " + $m.title + " (" + $m.year + ")")
      if ($choice -eq 'R') { continue }
      Log-Line "PROBE_ERROR | $($m.title) ($($m.year)) | $path"
      $probeErr++
      if ($choice -eq 'M') { return $null }
      $raw = $null
      break
    }
    if (-not $raw) { continue }
    $info = $raw | ConvertFrom-Json
    $dur = if ($info.format -and $info.format.duration) { [double]$info.format.duration } else { [double]($m.rt * 60) }
    $vCount = @($info.streams | Where-Object { Test-RealVideoStream $_ }).Count
    $aStreams = @($info.streams | Where-Object { $_.codec_type -eq 'audio' })
    if ($aStreams.Count -eq 0) {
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
      $isScore = ((-not $isComm) -and ($tt -match $scoreRegex))
      $isLL   = Is-LosslessTrack $st
      $isAtmos = $cfg.preserveAtmos -and (($pr -match 'Atmos') -or ($tt -match 'Atmos') -or (($m.codecHint -match 'Atmos') -and ($cn -eq 'truehd')))
      $tb = Get-TrackBytes $st $dur

      $codecTier = switch -Regex ($cn) {
        '^(truehd|mlp|flac|pcm_)' { 80 }
        '^dts$' { if ($pr -match 'MA') { 80 } elseif ($pr -match 'HRA') { 60 } else { 55 } }
        '^eac3$' { 60 }
        '^ac3$'  { 40 }
        '^(aac|opus)$' { 25 }
        default { 10 }
      }
      $estKbps = if ($dur -gt 0) { ([double]$tb.bytes * 8.0) / ($dur * 1000.0) } else { 0 }
      $brBonus = [math]::Min(30, [int][math]::Floor($estKbps / 50.0))
      $score = ($ch * 100) + $codecTier + $brBonus
      if ($isAtmos) { $score += 500 }
      if ($isDef) { $score += 5 }
      if ($aIdx -eq 0) { $score += 2 }
      if ($isComm) { $score -= 10000 }

      $label = "$lang/$cn/${ch}ch"
      if ($pr) { $label += " ($pr)" }
      if ($tt) { $label += " [$tt]" }

      $tracks.Add([pscustomobject]@{
        aIdx       = $aIdx
        lang       = $lang
        title      = $tt
        codec      = $cn
        profile    = $pr
        channels   = $ch
        isComm     = $isComm
        isScore    = $isScore
        isDef      = $isDef
        isLL       = $isLL
        isAtmos    = $isAtmos
        score      = $score
        bytes      = [int64]$tb.bytes
        label      = $label
        keep       = $true
        dropReason = ''
        convert    = $false
        targetCh   = 0
        targetKbps = 0
        targetLabel = ''
        savedBytes = [int64]0
      })
      $aIdx++
    }

    # --- RULE A: Strip foreign dubs ---
    # Only count NON-commentary tracks when deciding whether a preferred/allowed language exists,
    # so a foreign film whose only English track is a commentary never loses its original audio.
    $yr = 0
    try { $yr = [int]$m.year } catch { $yr = 0 }
    $isSilentEra = ($yr -gt 0 -and $yr -le 1929)

    if ($optForeignDubs -and $tracks.Count -gt 1 -and -not $isSilentEra) {
      $keepAudio = @($cfg.keepAudioLangs)
      $primaryTrack = $tracks | Where-Object { -not $_.isComm } | Select-Object -First 1
      $primaryLang = if ($primaryTrack) { $primaryTrack.lang } else { $tracks[0].lang }
      if ($origLower -eq 'english') {
        $hasNonCommEng = (@($tracks | Where-Object { ($_.lang -in $keepAudio) -and (-not $_.isComm) }).Count -gt 0)
        if ($hasNonCommEng) {
          # Always preserve primary (Track 0 non-commentary) language so mislabeled foreign films keep native audio
          $allowed = @($keepAudio) + @($primaryLang)
          foreach ($t in $tracks) {
            if ($t.lang -notin $allowed -and -not $t.isScore) { $t.keep = $false; $t.dropReason = 'foreign dub' }
          }
        }
      } elseif ($origCodes.Count -gt 0) {
        $allowed = @($origCodes) + $keepAudio + @($primaryLang)
        if (@($tracks | Where-Object { ($_.lang -in $allowed) -and (-not $_.isComm) }).Count -ge 1) {
          foreach ($t in $tracks) {
            if ($t.lang -notin $allowed -and -not $t.isScore) { $t.keep = $false; $t.dropReason = 'extra dub' }
          }
        }
      } elseif ($origLower -eq 'unknown') {
        # Plain folder mode or missing origLang: preserve first non-commentary track's language + keepAudioLangs + untagged
        $allowed = @($primaryLang) + $keepAudio + @('und')
        foreach ($t in $tracks) {
          if ($t.lang -notin $allowed -and -not $t.isScore) { $t.keep = $false; $t.dropReason = 'extra dub' }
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

    # --- RULE B: Strip commentary / extra English ---
    $keptNow = @($tracks | Where-Object { $_.keep })
    if ($isSilentEra) {
      # Silent-era films often carry several alternate musical scores: only drop explicit commentary tracks
      if ($optCommentary -ne 'OFF' -and $keptNow.Count -gt 1) {
        $nonComm = @($keptNow | Where-Object { -not $_.isComm })
        if ($nonComm.Count -ge 1) {
          foreach ($t in $keptNow) {
            if ($t.isComm) { $t.keep = $false; $t.dropReason = 'commentary' }
          }
        }
      }
    } elseif ($optCommentary -eq 'COMMENTARY' -and $keptNow.Count -gt 1) {
      $nonComm = @($keptNow | Where-Object { -not $_.isComm })
      if ($nonComm.Count -ge 1) {
        foreach ($t in $keptNow) {
          if ($t.isComm) { $t.keep = $false; $t.dropReason = 'commentary' }
        }
      }
    } elseif ($optCommentary -eq 'ALL_EXTRA' -and $keptNow.Count -gt 1) {
      $engKept = @($keptNow | Where-Object { ($_.lang -in @('eng','en','und')) -and (-not $_.isScore) })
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
      $nonComm = @($keptAfter | Where-Object { -not $_.isComm })
      if ($nonComm.Count -ge 1) {
        foreach ($t in $keptAfter) {
          if ($t.isComm) { $t.keep = $false; $t.dropReason = 'commentary' }
        }
      }
    }

    if (@($tracks | Where-Object { $_.keep }).Count -eq 0) {
      $tracks[0].keep = $true; $tracks[0].dropReason = ''
    }

    # --- RULE C: Convert lossless on KEPT tracks ---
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
            $k.convert = $true
            $k.targetCh = $spec.ch
            $k.targetKbps = $spec.kbps
            $k.targetLabel = $spec.label
            $k.savedBytes = $diff
            $estSaveBytes += $diff
            $convCount++
          }
        }
      }
    }

    if ($dropList.Count -eq 0 -and $convCount -eq 0) {
      $alreadyClean++; continue
    }

    $modeTag = if ($dropList.Count -gt 0 -and $convCount -gt 0) {
      $comboCount++
      'STRIP+CONVERT'
    } elseif ($dropList.Count -gt 0) {
      'STRIP'
    } else {
      'CONVERT'
    }

    $fileSize = ([IO.FileInfo]::new($path)).Length
    $saveMB = [math]::Round($estSaveBytes / 1MB, 0)
    if ($cfg.minSaveMB -gt 0 -and $estSaveBytes -lt ([int64]$cfg.minSaveMB * 1MB)) {
      $alreadyClean++; continue
    }
    $scanHitBytes += $estSaveBytes

    $keptPlan = @($keptList | ForEach-Object {
      [pscustomobject]@{
        aIdx        = $_.aIdx
        action      = if ($_.convert) { 'convert' } else { 'copy' }
        ch          = $_.targetCh
        kbps        = $_.targetKbps
        targetLabel = $_.targetLabel
        label       = $_.label
      }
    })
    $dropPlan = @($dropList | ForEach-Object {
      [pscustomobject]@{
        aIdx   = $_.aIdx
        reason = $_.dropReason
        label  = $_.label
      }
    })

    $plan.Add([pscustomobject]@{
      title        = $m.title
      year         = $m.year
      path         = $path
      origSize     = $fileSize
      dur          = $dur
      vCount       = $vCount
      mode         = $modeTag
      kept         = $keptPlan
      dropped      = $dropPlan
      estSaveBytes = $estSaveBytes
    })
    Log-Line "PLAN | $modeTag | $($m.title) ($($m.year)) | drop=$($dropList.Count) conv=$convCount | estSaveMB=$saveMB"
  }

  $sw.Stop()
  Clear-StatusLine
  $sorted = @($plan | Sort-Object estSaveBytes -Descending)
  $sorted | ConvertTo-Json -Depth 6 | Set-Content $planPath -Encoding UTF8

  $totSaveGB = [math]::Round((($sorted | Measure-Object estSaveBytes -Sum).Sum) / 1GB, 2)
  Write-Host "`n================ ONE-PASS SCAN SUMMARY ================" -ForegroundColor Cyan
  Write-Host ("  Unique movies scanned : {0}  (elapsed {1})" -f $candidates.Count, (Format-Span $sw.Elapsed))
  Write-Host ("  Files to optimize     : {0}  ({1} get BOTH strip + convert in 1 pass!)" -f $sorted.Count, $comboCount) -ForegroundColor Green
  Write-Host ("  Already clean/skipped : {0}  (Fav skipped: {1}, Missing: {2}, ProbeErr: {3})" -f $alreadyClean, $skippedFav, $missing, $probeErr) -ForegroundColor Gray
  Write-Host ("  Estimated space saved : ~{0} GB  (min cutoff: {1} MB)" -f $totSaveGB, $cfg.minSaveMB) -ForegroundColor Yellow
  Write-Host ("  Plan saved to         : {0}" -f $planPath) -ForegroundColor Gray
  Write-Host "=======================================================" -ForegroundColor Cyan
  return $sorted
}

function Run-Optimize {
  if (-not [IO.File]::Exists($planPath)) {
    Write-Host "`nNo scan plan found. Run [1] Dry-Run SCAN first." -ForegroundColor Yellow
    return
  }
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
  $stale = @(Get-ChildItem -LiteralPath $tempDir -Filter 'opt_*' -File -EA SilentlyContinue)
  if ($stale.Count -gt 0) {
    $staleGB = [math]::Round((($stale | Measure-Object Length -Sum).Sum) / 1GB, 2)
    $stale | Remove-Item -Force -EA SilentlyContinue
    Write-Host ("Cleaned {0} stale temp file(s) ({1} GB) from {2}" -f $stale.Count, $staleGB, $tempDir) -ForegroundColor DarkYellow
  }
  $sessionSw = [Diagnostics.Stopwatch]::StartNew()

  Write-Host "`nLocal temp folder : $tempDir" -ForegroundColor Gray
  Write-Host "Files in plan     : $($plan.Count)  (already completed in prior runs: $($completed.titles.Count))" -ForegroundColor Cyan
  Write-Host "Manual Approve    : $(if($manual){'ON'}else{'OFF (AUTO)'})" -ForegroundColor $(if($manual){'Yellow'}else{'Green'})
  Log-Line "=== One-Pass Optimize v2 started | files=$($plan.Count) | manual=$manual | temp=$tempDir ==="

  $done = 0; $resumedSkip = 0; $skipped = 0; $failed = 0; $totalSavedBytes = [int64]0
  $ignoredRun = Get-IgnoredSet
  $idx = 0

  foreach ($p in $plan) {
    $idx++
    $path = $p.path
    $titleKey = "$($p.title) ($($p.year))"

    if ($ignoredRun.Contains($path) -or $ignoredRun.Contains($titleKey)) {
      Write-Host ("[{0}/{1}] IGNORED: {2}" -f $idx, $plan.Count, $titleKey) -ForegroundColor DarkGray
      continue
    }

    if ($completed.paths.Contains($path) -or $completed.titles.Contains($titleKey)) {
      $resumedSkip++
      Write-Host ("[{0}/{1}] AUTO-RESUME SKIP (already done): {2}" -f $idx, $plan.Count, $titleKey) -ForegroundColor DarkGray
      continue
    }

    if (-not ([IO.File]::Exists($path))) {
      Write-Host "`n[$idx/$($plan.Count)] MISSING: $path" -ForegroundColor DarkYellow
      $skipped++; continue
    }

    $keptItems = @()
    if ($null -ne $p.kept) { $keptItems = @($p.kept) }
    $planDrops = 0
    if ($null -ne $p.dropped) { $planDrops = @($p.dropped).Count }
    $planConvs = @($keptItems | Where-Object { $_.action -eq 'convert' }).Count
    if ($p.mode -eq 'SUBS' -or ($planDrops -eq 0 -and $planConvs -eq 0)) {
      # Old plan entry that would only strip subtitles: never re-copy a whole movie just for that
      Write-Host ("[{0}/{1}] SKIP (subtitles-only entry from an older plan; re-run [1] to rebuild): {2}" -f $idx, $plan.Count, $titleKey) -ForegroundColor DarkGray
      Log-Line "SKIP_SUBS_ONLY | $titleKey"
      $skipped++; continue
    }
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

    if ($manual) {
      $ans = (Read-Host 'Optimize this file? [Y]es / [N]o / [I]gnore from now on / [A]ll (Auto) / [Q]uit').Trim().ToUpper()
      if ($ans -eq 'Q') {
        Write-Host 'Stopped by user.' -ForegroundColor Yellow
        break
      } elseif ($ans -eq 'I') {
        Add-Ignored $path $titleKey
        [void]$ignoredRun.Add($path)
        Write-Host 'Ignored from now on.' -ForegroundColor Yellow
        $skipped++
        continue
      } elseif ($ans -eq 'A') {
        $script:manual = $false
        Write-Host 'Switched to AUTO mode for remaining files.' -ForegroundColor Green
      } elseif ($ans -ne 'Y') {
        Write-Host 'Skipped.' -ForegroundColor DarkGray
        $skipped++
        continue
      }
    }

    $ext  = [IO.Path]::GetExtension($path)
    $dir  = [IO.Path]::GetDirectoryName($path)
    $base = [IO.Path]::GetFileNameWithoutExtension($path)
    $isMp4 = ($ext -match '^\.(mp4|m4v|mov)$')

    $localOut = Join-Path $tempDir ("opt_" + [guid]::NewGuid().ToString('N').Substring(0,8) + $ext)
    $stageOut = Join-Path $dir ($base + '.opt_tmp' + $ext)
    $bakPath  = Join-Path $dir ($base + '.opt_bak' + $ext)

    $ffArgs = [Collections.Generic.List[string]]::new()
    $ffArgs.Add('-hide_banner')
    $ffArgs.Add('-loglevel'); $ffArgs.Add('error')
    $ffArgs.Add('-nostats')
    $ffArgs.Add('-progress'); $ffArgs.Add('pipe:1')
    $ffArgs.Add('-y')
    $ffArgs.Add('-i'); $ffArgs.Add($path)
    $ffArgs.Add('-map'); $ffArgs.Add('0:v')
    foreach ($k in $keptItems) {
      $ffArgs.Add('-map'); $ffArgs.Add("0:a:$($k.aIdx)")
    }
    $ffArgs.Add('-map'); $ffArgs.Add('0:s?')
    if (-not $isMp4) {
      $ffArgs.Add('-map'); $ffArgs.Add('0:t?')
    }
    $ffArgs.Add('-map_metadata'); $ffArgs.Add('0')
    $ffArgs.Add('-map_chapters'); $ffArgs.Add('0')
    $ffArgs.Add('-c:v'); $ffArgs.Add('copy')
    $ffArgs.Add('-c:s'); $ffArgs.Add('copy')
    if (-not $isMp4) {
      $ffArgs.Add('-c:t'); $ffArgs.Add('copy')
    }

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
    if ($isMp4) {
      $ffArgs.Add('-movflags'); $ffArgs.Add('+faststart')
    }
    $ffArgs.Add($localOut)

    $origMtime = $null
    if ($cfg.preserveTimestamp) {
      try { $origMtime = ([IO.FileInfo]::new($path)).LastWriteTimeUtc } catch {}
    }

    $tempFree = Get-FreeSpaceBytes $tempDir
    $needTemp = [int64]$p.origSize + 2GB
    if ($tempFree -ge 0 -and $tempFree -lt $needTemp) {
      Write-Host ("  SKIP (low local temp space: {0:N1} GB free, need {1:N1} GB)" -f ($tempFree/1GB), ($needTemp/1GB)) -ForegroundColor Red
      Log-Line "SKIP_LOW_TEMP | $titleKey | freeGB=$([math]::Round($tempFree/1GB,1))"
      $skipped++; continue
    }

    $totalSw = [Diagnostics.Stopwatch]::StartNew()
    $procSw  = [Diagnostics.Stopwatch]::StartNew()
    Write-Host "  Running single-pass ffmpeg..." -ForegroundColor Cyan
    $totDurSec = [double]$p.dur
    $totTimeStr = if ($totDurSec -gt 0) { Format-Span ([TimeSpan]::FromSeconds([math]::Floor($totDurSec))) } else { '??:??' }
    $ffCurTime = '00:00'; $ffCurSec = 0.0; $ffCurBytes = [int64]0; $ffCurSpeed = '...'
    Write-Host "  While it runs: [S] skip this file, [I] ignore it from now on, [Q] stop and return to the menu" -ForegroundColor DarkGray
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $ffmpeg
    $psi.Arguments = (($ffArgs | ForEach-Object { Quote-ProcessArg $_ }) -join ' ')
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    $ffProc = New-Object System.Diagnostics.Process
    $ffProc.StartInfo = $psi
    [void]$ffProc.Start()
    $null = $ffProc.StandardError.ReadToEndAsync()
    $interrupt = ''
    $readTask = $ffProc.StandardOutput.ReadLineAsync()
    while ($true) {
      $key = Read-OptimizeKey
      if ($key -in @('S','I','Q')) {
        $interrupt = $key
        try { if (-not $ffProc.HasExited) { $ffProc.Kill() } } catch {}
        break
      }
      if (-not $readTask.Wait(200)) { continue }
      $ln = $readTask.Result
      if ($null -eq $ln) { break }
      $readTask = $ffProc.StandardOutput.ReadLineAsync()
      if ($ln -match '^out_time=(\d+):(\d{2}):(\d{2})') {
        $ffH = [int]$Matches[1]; $ffM = [int]$Matches[2]; $ffS = [int]$Matches[3]
        $ffCurSec = ($ffH * 3600) + ($ffM * 60) + $ffS
        $ffCurTime = Format-Span ([TimeSpan]::FromSeconds($ffCurSec))
      } elseif ($ln -match '^total_size=(\d+)') {
        $ffCurBytes = [int64]$Matches[1]
      } elseif ($ln -match '^speed=\s*([^\s]+)') {
        $sp = $Matches[1]
        if ($sp -match '^([\d.]+)x$') { $ffCurSpeed = ("{0:N1}x" -f [double]$Matches[1]) } elseif ($sp -ne 'N/A') { $ffCurSpeed = $sp }
      } elseif ($ln -eq 'progress=continue' -or $ln -eq 'progress=end') {
        $pct = if ($totDurSec -gt 0) { [math]::Min(100, [int][math]::Floor(($ffCurSec * 100.0) / $totDurSec)) } else { 0 }
        $szStr = if ($ffCurBytes -ge 1GB) { "{0:N2} GB" -f ($ffCurBytes / 1GB) } else { "{0:N0} MB" -f ($ffCurBytes / 1MB) }
        Write-StatusLine ("  Encoding: {0} / {1} ({2}%) | {3} | {4} | Elapsed: {5} | [S] skip [I] ignore [Q] menu" -f $ffCurTime, $totTimeStr, $pct, $szStr, $ffCurSpeed, (Format-Span $procSw.Elapsed)) 'Gray'
      }
    }
    $ffProc.WaitForExit()
    $rc = $ffProc.ExitCode
    if ($interrupt) {
      Clear-StatusLine
      if ([IO.File]::Exists($localOut)) { Remove-Item -LiteralPath $localOut -Force -EA SilentlyContinue }
      if ($interrupt -eq 'I') {
        Add-Ignored $path $titleKey
        [void]$ignoredRun.Add($path)
        Write-Host "  Ignored from now on. Original untouched." -ForegroundColor Yellow
        Log-Line "IGNORE_DURING | $titleKey"
      } elseif ($interrupt -eq 'Q') {
        Write-Host "  Stopped. Original untouched. Returning to the menu." -ForegroundColor Yellow
        Log-Line "STOP_DURING | $titleKey"
        return
      } else {
        Write-Host "  Skipped this file. Original untouched." -ForegroundColor Yellow
        Log-Line "SKIP_DURING | $titleKey"
      }
      $skipped++
      if ($interrupt -eq 'Q') { return }
      continue
    }
    Clear-StatusLine
    if ($rc -ne 0 -or -not ([IO.File]::Exists($localOut))) {
      Write-Host "  FAILED (ffmpeg exit $rc). Original untouched." -ForegroundColor Red
      Log-Line "FAIL_FFMPEG | $titleKey | rc=$rc"
      if ([IO.File]::Exists($localOut)) { Remove-Item -LiteralPath $localOut -Force -EA SilentlyContinue }
      $failed++
      $choice = Ask-NotflixError ("ffmpeg failed on " + $titleKey + ". Original untouched.")
      if ($choice -eq 'M') { return }
      continue
    }

    Write-Host "  Verifying output with ffprobe..." -ForegroundColor Gray
    $vRaw = & $ffprobe -v quiet -print_format json -show_streams -show_format -- $localOut 2>$null
    $vOk = $false
    $newSize = ([IO.FileInfo]::new($localOut)).Length
    $verifyDetail = ''
    if ($vRaw) {
      $vInfo = $vRaw | ConvertFrom-Json
      $newV = @($vInfo.streams | Where-Object { Test-RealVideoStream $_ }).Count
      $newVAll = @($vInfo.streams | Where-Object { $_.codec_type -eq 'video' }).Count
      $newA = @($vInfo.streams | Where-Object { $_.codec_type -eq 'audio' }).Count
      $newDur = if ($vInfo.format -and $vInfo.format.duration) { [double]$vInfo.format.duration } else { 0 }
      $durDiff = [math]::Abs($newDur - [double]$p.dur)

      # Compare against the ORIGINAL as it is on disk right now (same counting rules), so plans
      # built by older script versions (which counted cover art in vCount) still verify correctly.
      $expV = [int]$p.vCount
      $expVAll = -1
      $srcDur = 0.0
      $oRaw = & $ffprobe -v quiet -print_format json -show_streams -show_format -- $path 2>$null
      if ($oRaw) {
        try {
          $oInfo = $oRaw | ConvertFrom-Json
          $expV = @($oInfo.streams | Where-Object { Test-RealVideoStream $_ }).Count
          $expVAll = @($oInfo.streams | Where-Object { $_.codec_type -eq 'video' }).Count
          if ($oInfo.format -and $oInfo.format.duration) { $srcDur = [double]$oInfo.format.duration }
        } catch {}
      }
      if ($srcDur -gt 0) {
        $d2 = [math]::Abs($newDur - $srcDur)
        if ($d2 -lt $durDiff) { $durDiff = $d2 }
      }

      # Accept if real (non-cover-art) video counts match, or total video counts match
      $vMatch = ($newV -eq $expV) -or ($expVAll -ge 0 -and $newVAll -eq $expVAll) -or ($newVAll -eq [int]$p.vCount)
      if ($vMatch -and $newA -eq $expectedA -and $durDiff -lt 6.0 -and $newSize -gt 10MB) {
        $vOk = $true
      } else {
        $verifyDetail = ("v={0}/{1} (allVideo out={2} src={3} plan={4}) a={5}/{6} durDiff={7:N0}s size={8}" -f $newV,$expV,$newVAll,$expVAll,$p.vCount,$newA,$expectedA,$durDiff,$newSize)
        Write-Host "  VERIFY FAILED: $verifyDetail" -ForegroundColor Red
      }
    } else {
      $verifyDetail = "ffprobe could not read the output file (size=$newSize)"
      Write-Host "  VERIFY FAILED: $verifyDetail" -ForegroundColor Red
    }
    $procSw.Stop()
    if (-not $vOk) {
      if (-not $verifyDetail) { $verifyDetail = 'unknown' }
      Log-Line "FAIL_VERIFY | $titleKey | VERIFY FAILED: $verifyDetail"
      Remove-Item -LiteralPath $localOut -Force -EA SilentlyContinue
      $failed++
      $choice = Ask-NotflixError ("Verify failed on " + $titleKey + ". Original untouched.")
      if ($choice -eq 'M') { return }
      continue
    }
    if ($newSize -ge [int64]$p.origSize) {
      $growMB = [math]::Round(($newSize - [int64]$p.origSize) / 1MB, 1)
      Write-Host ("  SKIP (not smaller: +{0} MB) - keeping original untouched" -f $growMB) -ForegroundColor Yellow
      Log-Line "SKIP_NO_SAVINGS | $($p.mode) | $titleKey | diff=+${growMB}MB"
      Remove-Item -LiteralPath $localOut -Force -EA SilentlyContinue
      $path | Add-Content $donePath -Encoding UTF8
      [void]$completed.paths.Add($path)
      [void]$completed.titles.Add($titleKey)
      $skipped++; continue
    }

    # Stage copy back to library share and swap safely
    try {
      $xferSw = [Diagnostics.Stopwatch]::StartNew()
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
      Rename-Item -LiteralPath $path -NewName ([IO.Path]::GetFileName($bakPath)) -Force -ErrorAction Stop
      if (-not [IO.File]::Exists($bakPath)) { throw "Could not move the original aside before the swap." }
      try {
        Rename-Item -LiteralPath $stageOut -NewName ([IO.Path]::GetFileName($path)) -Force -ErrorAction Stop
        if (-not [IO.File]::Exists($path)) { throw "The optimized file was not renamed into place." }
      } catch {
        if (-not [IO.File]::Exists($path) -and [IO.File]::Exists($bakPath)) {
          Rename-Item -LiteralPath $bakPath -NewName ([IO.Path]::GetFileName($path)) -Force -ErrorAction Stop
        }
        throw $_
      }
      if ($cfg.preserveTimestamp -and $null -ne $origMtime) {
        try { [IO.File]::SetLastWriteTimeUtc($path, $origMtime) } catch {}
      }
      Remove-Item -LiteralPath $bakPath -Force -EA SilentlyContinue
      Remove-Item -LiteralPath $localOut -Force -EA SilentlyContinue
      $xferSw.Stop()
      $totalSw.Stop()

      $saved = [int64]$p.origSize - $newSize
      $totalSavedBytes += $saved
      $done++
      $mbps = if ($xferSw.Elapsed.TotalSeconds -gt 0.1) { [math]::Round(($newSize / 1MB) / $xferSw.Elapsed.TotalSeconds, 1) } else { 0 }

      $path | Add-Content $donePath -Encoding UTF8
      [void]$completed.paths.Add($path)
      [void]$completed.titles.Add($titleKey)

      Write-Host ("  DONE | Proc: {0} | Xfer: {1} ({2} MB/s) | Total: {3} | Session: {4}" -f (Format-Span $procSw.Elapsed), (Format-Span $xferSw.Elapsed), $mbps, (Format-Span $totalSw.Elapsed), (Format-Span $sessionSw.Elapsed)) -ForegroundColor Green
      Write-Host ("  Saved: {0:N1} MB  (Session total: {1:N2} GB)" -f ($saved / 1MB), ($totalSavedBytes / 1GB)) -ForegroundColor Yellow
      Log-Line ("OK | {0} | {1} | savedMB={2} | proc={3} | xfer={4} ({5}MB/s) | total={6}" -f $p.mode, $titleKey, [math]::Round($saved/1MB,1), (Format-Span $procSw.Elapsed), (Format-Span $xferSw.Elapsed), $mbps, (Format-Span $totalSw.Elapsed))
    } catch {
      if (-not [IO.File]::Exists($path) -and [IO.File]::Exists($bakPath)) {
        try { Rename-Item -LiteralPath $bakPath -NewName ([IO.Path]::GetFileName($path)) -Force -ErrorAction Stop } catch {}
      }
      $kept = if ([IO.File]::Exists($path)) { 'Original is in place.' } elseif ([IO.File]::Exists($bakPath)) { 'Original is saved as ' + $bakPath } else { 'Original was not found. Check the folder before continuing.' }
      Write-Host ("  SWAP FAILED: " + $_.Exception.Message + ". " + $kept) -ForegroundColor Red
      Log-Line "FAIL_SWAP | $titleKey | $($_.Exception.Message) | $kept"
      if ([IO.File]::Exists($stageOut)) { Remove-Item -LiteralPath $stageOut -Force -EA SilentlyContinue }
      if ([IO.File]::Exists($localOut)) { Remove-Item -LiteralPath $localOut -Force -EA SilentlyContinue }
      $failed++
      $choice = Ask-NotflixError ("Swap failed on " + $titleKey + ". " + $kept)
      if ($choice -eq 'M') { return }
    }
  }

  $sessionSw.Stop()
  Write-Host "`n================ OPTIMIZER FINISHED ================" -ForegroundColor Cyan
  Write-Host ("  Optimized     : {0}  (Auto-resumed skipped: {1})" -f $done, $resumedSkip) -ForegroundColor Green
  Write-Host ("  Manual Skip   : {0}" -f $skipped) -ForegroundColor Gray
  Write-Host ("  Failed        : {0}" -f $failed) -ForegroundColor $(if($failed -gt 0){'Red'}else{'Gray'})
  Write-Host ("  Session Saved : {0:N2} GB" -f ($totalSavedBytes / 1GB)) -ForegroundColor Yellow
  Write-Host ("  Session Time  : {0}" -f (Format-Span $sessionSw.Elapsed)) -ForegroundColor Cyan
  Write-Host ("  Log           : {0}" -f $logPath) -ForegroundColor Gray
  Write-Host "====================================================" -ForegroundColor Cyan
}

$menuStatus = ''
$clearMenu = $true
while ($true) {
  if ($clearMenu) {
    try { Clear-Host } catch {}
  }
  $clearMenu = $true
  Write-Host "================================================================" -ForegroundColor Cyan
  Write-Host "  NOTFLIX ONE-PASS AUDIO OPTIMIZER v2.2" -ForegroundColor Cyan
  Write-Host "================================================================" -ForegroundColor Cyan
  if ($menuStatus) {
    Write-Host "  $menuStatus" -ForegroundColor Yellow
    Write-Host "----------------------------------------------------------------" -ForegroundColor DarkGray
  }
  $srcText = if ($scanSource -eq 'RADARR') {
    $when = ''
    try {
      if ([IO.File]::Exists($cfg.radarrAuditPath)) { $when = ' (audit from ' + ([IO.FileInfo]::new($cfg.radarrAuditPath)).LastWriteTime.ToString('MMM d h:mm tt') + ')' }
    } catch {}
    "RADARR AUDIT$when"
  } else { "PLAIN FOLDER ($($cfg.libraryPath))" }
  Write-Host ("  [T] Scan Source              : {0}" -f $srcText) -ForegroundColor Cyan
  Write-Host ("  [A] Strip Foreign Dubs       : {0}" -f $(if($optForeignDubs){'ON'}else{'OFF'})) -ForegroundColor $(if($optForeignDubs){'Green'}else{'DarkGray'})
  Write-Host ("  [B] Commentary / Extra Eng   : {0}" -f $optCommentary) -ForegroundColor $(if($optCommentary -ne 'OFF'){'Green'}else{'DarkGray'})
  Write-Host ("  [C] Lossless -> EAC3 (3.1.1) : {0}  (skips Atmos & protected)" -f $(if($optLossless){'ON'}else{'OFF'})) -ForegroundColor $(if($optLossless){'Green'}else{'DarkGray'})
  Write-Host ("  [M] Manual Approve Mode      : {0}" -f $(if($manual){'ON (Y/N/A/Q)'}else{'OFF (AUTO)'})) -ForegroundColor $(if($manual){'Yellow'}else{'Green'})
  Write-Host "----------------------------------------------------------------" -ForegroundColor DarkGray
  Write-Host "  [F] Force Refresh Radarr Audit (re-read Radarr's current library)" -ForegroundColor Cyan
  Write-Host "  [1] Dry-Run SCAN (read-only ffprobe, builds combined plan)" -ForegroundColor White
  Write-Host "  [2] Run ONE-PASS Optimizer (auto-resumes, skips done files)" -ForegroundColor White
  Write-Host "  [Q] Quit" -ForegroundColor Gray
  Write-Host "================================================================" -ForegroundColor Cyan
  $menuStatus = ''
  $choice = (Read-Host 'Choice').Trim().ToUpper()
  if ($choice -eq 'T') {
    $scanSource = if ($scanSource -eq 'RADARR') { 'FOLDER' } elseif ([IO.File]::Exists($cfg.radarrAuditPath)) { 'RADARR' } else { 'FOLDER' }
    $menuStatus = "Scan source: " + $(if ($scanSource -eq 'RADARR') { 'RADARR AUDIT' } else { 'PLAIN FOLDER' })
    if ($scanSource -eq 'FOLDER' -and -not [IO.File]::Exists($cfg.radarrAuditPath)) { $menuStatus += " (no Radarr audit file found; press [F] to build one)" }
  } elseif ($choice -eq 'F') {
    $ok = Refresh-RadarrAudit
    if ($ok) {
      $menuStatus = "Radarr audit refreshed. Press [1] to re-scan with it."
      if ($scanSource -ne 'RADARR') { $menuStatus += " (Scan source is PLAIN FOLDER; press [T] to use the Radarr audit.)" }
    } else {
      $menuStatus = "Radarr audit refresh failed (see messages above / log). Existing audit left as-is."
    }
    $clearMenu = $false
  } elseif ($choice -eq 'A') {
    $optForeignDubs = -not $optForeignDubs
    $menuStatus = "Strip Foreign Dubs: " + $(if ($optForeignDubs) { 'ON' } else { 'OFF' })
  } elseif ($choice -eq 'B') {
    if ($optCommentary -eq 'COMMENTARY') { $optCommentary = 'ALL_EXTRA' }
    elseif ($optCommentary -eq 'ALL_EXTRA') { $optCommentary = 'OFF' }
    else { $optCommentary = 'COMMENTARY' }
    $menuStatus = "Commentary / Extra Eng: $optCommentary"
  } elseif ($choice -eq 'C') {
    $optLossless = -not $optLossless
    $menuStatus = "Lossless -> EAC3: " + $(if ($optLossless) { 'ON' } else { 'OFF' })
  } elseif ($choice -eq 'M') {
    $manual = -not $manual
    $menuStatus = "Manual Approve Mode: " + $(if ($manual) { 'ON' } else { 'OFF (AUTO)' })
  } elseif ($choice -eq '1') {
    Run-Scan | Out-Null
    $clearMenu = $false   # keep the scan summary visible above the menu
  } elseif ($choice -eq '2') {
    Run-Optimize
    $clearMenu = $false   # keep the run summary visible above the menu
  } elseif ($choice -eq 'Q') {
    break
  } else {
    $menuStatus = "Unknown choice: $choice"
  }
}
