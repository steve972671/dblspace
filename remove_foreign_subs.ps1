# Removes subtitle files (.srt .sub .idx .ass .ssa .vtt .sup) that are NOT English or Spanish.
# Dry run by default. Add -Go to actually delete. Files with no language tag are kept.
# Scans libraryPath (and comedyPath, if set) from notflix_tools_config.json unless -Root is given.
param(
  [string]$Root = "",
  [switch]$Go
)
$scriptDirForPrompt = Split-Path -Parent $MyInvocation.MyCommand.Path
. (Join-Path $scriptDirForPrompt 'Notflix_ErrorPrompt.ps1')

# Public build: library paths come from notflix_tools_config.json next to this script
# (copy notflix_tools_config.example.json to notflix_tools_config.json and edit it).
function Read-NotflixToolsConfig([string]$dir) {
  $cfg = [ordered]@{ libraryPath = ''; comedyPath = ''; raw = $null; path = (Join-Path $dir 'notflix_tools_config.json') }
  if (Test-Path -LiteralPath $cfg.path) {
    try {
      $j = Get-Content -LiteralPath $cfg.path -Raw -Encoding UTF8 | ConvertFrom-Json
      $cfg.raw = $j
      if ($j.libraryPath) { $cfg.libraryPath = [string]$j.libraryPath }
      if ($j.comedyPath) { $cfg.comedyPath = [string]$j.comedyPath }
    } catch {
      Write-Host ('  WARNING: Could not parse ' + $cfg.path + '. Using defaults.') -ForegroundColor Yellow
    }
  }
  return $cfg
}

function Get-NotflixScanRoots($cfg, [string]$root) {
  $roots = New-Object System.Collections.Generic.List[string]
  if ($root) { $roots.Add($root); return ,$roots }
  if ($cfg.libraryPath) { $roots.Add($cfg.libraryPath) }
  if ($cfg.comedyPath) { $roots.Add($cfg.comedyPath) }
  if ($roots.Count -eq 0) {
    Write-Host '  No library folder is configured.' -ForegroundColor Yellow
    Write-Host ('  Copy notflix_tools_config.example.json to notflix_tools_config.json and set libraryPath,') -ForegroundColor Yellow
    Write-Host '  or pass -Root "path\to\library".' -ForegroundColor Yellow
    $typed = (Read-Host '  Library folder to scan (blank to stop)').Trim().Trim('"')
    if ($typed) { $roots.Add($typed) }
  }
  return ,$roots
}
$exts = '.srt','.sub','.idx','.ass','.ssa','.vtt','.sup'
$eng = @('en','eng','english','en-us','en-gb')
$spa = @('es','spa','spanish','espanol','español','castellano','latino','es-419','es-mx','es-es')
$mods = @('sdh','forced','cc')
$foreign = @('fr','fre','fra','french','de','ger','deu','german','it','ita','italian','pt','por','portuguese','pt-br','brazilian','ru','rus','russian','ja','jpn','japanese','zh','chi','zho','chinese','chs','cht','ko','kor','korean','ar','ara','arabic','nl','dut','nld','dutch','sv','swe','swedish','no','nor','norwegian','da','dan','danish','fi','fin','finnish','pl','pol','polish','tr','tur','turkish','el','gre','ell','greek','he','heb','hebrew','hu','hun','hungarian','cs','cze','ces','czech','ro','rum','ron','romanian','bg','bul','bulgarian','hr','hrv','croatian','sr','srp','serbian','sl','slv','slovenian','sk','slo','slk','slovak','uk','ukr','ukrainian','vi','vie','vietnamese','th','tha','thai','id','ind','indonesian','ms','may','msa','malay','hi-in','hin','hindi','fa','per','fas','persian','et','est','estonian','lv','lav','latvian','lt','lit','lithuanian','is','ice','isl','icelandic','ca','cat','catalan','eu','baq','eus','basque','gl','glg','galician','ta','tam','tamil','te','tel','telugu','bn','ben','bengali','fil','tagalog')
$vidCache = @{}
$deleted = 0; $kept = 0; $bytes = 0

$scanRoots = New-Object System.Collections.Generic.List[string]
if ($Root) { $scanRoots.Add($Root) }
else {
  $toolsCfg = Read-NotflixToolsConfig $scriptDirForPrompt
  foreach ($r in (Get-NotflixScanRoots $toolsCfg '')) { $scanRoots.Add($r) }
  if ($scanRoots.Count -eq 0) { Write-Host '  Stopped. Returning to the menu.' -ForegroundColor Yellow; exit 0 }
}

$subs = New-Object System.Collections.Generic.List[object]
foreach ($scanRoot in $scanRoots) {
  $ready = $false
  while (-not $ready) {
    if (Test-Path -LiteralPath $scanRoot) { $ready = $true; break }
    $choice = Ask-NotflixError ("Library not found: " + $scanRoot)
    if ($choice -eq 'R') { continue }
    if ($choice -eq 'M') { Write-Host '  Stopped. Returning to the menu.' -ForegroundColor Yellow; exit 0 }
    break
  }
  if (-not $ready) { Write-Host ("  Skipped: " + $scanRoot) -ForegroundColor Yellow; continue }
  Write-Host ("  Scanning " + $scanRoot) -ForegroundColor Gray
  try {
    foreach ($f in @(Get-ChildItem -LiteralPath $scanRoot -Recurse -File -ErrorAction Stop | Where-Object { $exts -contains $_.Extension.ToLower() })) { $subs.Add($f) }
  } catch {
    $choice = Ask-NotflixError ("Could not list subtitles under " + $scanRoot + ": " + $_.Exception.Message)
    if ($choice -eq 'M') { Write-Host '  Stopped. Returning to the menu.' -ForegroundColor Yellow; exit 0 }
    if ($choice -eq 'R') {
      try {
        foreach ($f in @(Get-ChildItem -LiteralPath $scanRoot -Recurse -File -ErrorAction Stop | Where-Object { $exts -contains $_.Extension.ToLower() })) { $subs.Add($f) }
      } catch {
        Write-Host ("  Skipped after retry: " + $scanRoot) -ForegroundColor Yellow
      }
    }
  }
}

foreach ($sub in $subs) {
  $base = [IO.Path]::GetFileNameWithoutExtension($sub.Name).ToLower()
  $dirs = @($sub.DirectoryName, (Split-Path $sub.DirectoryName -Parent))
  $vids = foreach ($d in $dirs) { if (-not $vidCache.ContainsKey($d)) { $vidCache[$d] = @(Get-ChildItem -LiteralPath $d -File -ErrorAction SilentlyContinue | Where-Object { '.mkv','.mp4','.avi','.m4v','.ts','.wmv','.mov' -contains $_.Extension.ToLower() }) }; $vidCache[$d] }
  $tail = $null
  foreach ($v in $vids) { $vb = [IO.Path]::GetFileNameWithoutExtension($v.Name).ToLower(); if ($base.StartsWith($vb)) { $tail = $base.Substring($vb.Length); break } }
  if ($tail -eq $null) {
    # Do not judge the last two words of the subtitle name. Those can be the movie title,
    # so The Italian Job.srt beside The Italian Job (1969).mkv would look Italian.
    $titleDir = $sub.DirectoryName
    if ((Split-Path $titleDir -Leaf) -ieq 'Subs') { $titleDir = Split-Path $titleDir -Parent }
    $titleName = Split-Path $titleDir -Leaf
    $titleName = $titleName -replace '\{[^}]*\}', ' '
    $titleName = $titleName -replace '\((?:19|20)\d{2}\)', ' '
    $titleTokens = @($titleName.ToLower() -split '[\.\s_\-\[\]\(\)'']+' | Where-Object { $_ })
    $t = @($base -split '[\.\s_\[\]\(\)]+' | Where-Object { $_ })
    # If the subtitle starts with the movie title, only the words after the title are language tags.
    # A later repeat of a title word can be the language, as in The French Connection.french.srt.
    $startsWithTitle = $titleTokens.Count -gt 0 -and $t.Count -ge $titleTokens.Count
    if ($startsWithTitle) {
      for ($i=0; $i -lt $titleTokens.Count; $i++) {
        if ($t[$i] -ne $titleTokens[$i]) { $startsWithTitle = $false; break }
      }
    }
    if ($startsWithTitle) {
      $rest = @($t | Select-Object -Skip $titleTokens.Count)
    } else {
      $left = @{}
      foreach ($tok in $titleTokens) {
        if ($left.ContainsKey($tok)) { $left[$tok]++ } else { $left[$tok] = 1 }
      }
      $rest = New-Object System.Collections.Generic.List[string]
      foreach ($tok in $t) {
        if ($left.ContainsKey($tok) -and $left[$tok] -gt 0) { $left[$tok]-- }
        else { $rest.Add($tok) }
      }
    }
    $tail = (@($rest) -join '.')
  }
  $tokens = $tail -split '[\.\s_\-\[\]\(\)]+' | Where-Object { $_ }
  $pairs = @(); for ($i=0; $i -lt $tokens.Count-1; $i++) { $pairs += ($tokens[$i] + '-' + $tokens[$i+1]) }
  $all = @($tokens + $pairs)
  $hasEng = [bool]($all | Where-Object { $eng -contains $_ })
  $hasSpa = [bool]($all | Where-Object { $spa -contains $_ })
  $hasForeign = [bool]($all | Where-Object { $foreign -contains $_ })
  $hasHi = [bool]($all | Where-Object { $_ -eq 'hi' })
  # hi next to English or Spanish is hearing-impaired. hi by itself is Hindi.
  if ($hasHi -and -not $hasEng -and -not $hasSpa) { $hasForeign = $true }
  $isKeep = $false
  if ($hasEng -or $hasSpa) { $isKeep = $true }
  elseif ($hasForeign) { $isKeep = $false }
  else { $isKeep = $true }   # no language tag, or only sdh/forced/cc: keep
  if ($isKeep) { $kept++ } else {
    $deleted++; $bytes += $sub.Length
    if ($Go) {
      $removed = $false
      while (-not $removed) {
        try {
          Remove-Item -LiteralPath $sub.FullName -Force -ErrorAction Stop
          Write-Host "DELETED  $($sub.FullName)"
          $removed = $true
        } catch {
          $choice = Ask-NotflixError ("Could not delete " + $sub.FullName + ": " + $_.Exception.Message)
          if ($choice -eq 'R') { continue }
          Write-Host ("  Left in place: " + $sub.FullName) -ForegroundColor Yellow
          $removed = $true
          if ($choice -eq 'M') { Write-Host '  Stopped. Returning to the menu.' -ForegroundColor Yellow; exit 0 }
        }
      }
    }
    else { Write-Host "WOULD DELETE  $($sub.FullName)" }
  }
}
$mode = if ($Go) { "Deleted" } else { "Would delete" }
Write-Host ""
Write-Host "$mode $deleted subtitle files ($([math]::Round($bytes/1MB,1)) MB). Kept $kept."
if (-not $Go) { Write-Host "Dry run only. Re-run with -Go to delete." }
