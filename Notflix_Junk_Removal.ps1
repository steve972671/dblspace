# Notflix junk removal. Dry run unless -Go is passed.
# Flags screenshots, release junk .txt files, sample videos, and trailer videos.
# Does not delete movie features whose titles contain words like Trailer or Screen.
param(
  [string]$Root = '',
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

$ErrorActionPreference = 'Continue'
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$outDir = Join-Path $here 'Notflix_Junk_Removal_output'
New-Item -ItemType Directory -Force -Path $outDir | Out-Null
$report = Join-Path $outDir 'latest_report.txt'

$videoExt = @('.mkv','.mp4','.avi','.m4v','.mpg','.mpeg','.ts','.wmv','.mov')
$imageExt = @('.jpg','.jpeg','.png','.webp','.bmp')
$extraDirs = @('featurettes','extras','trailers','trailer','sample','samples','behind the scenes','deleted scenes')
$shotDirs = @('extrathumbs','screenshots','screens','screenshot')

function Get-MovieFolder([string]$dir) {
  $p = $dir
  while ($p) {
    $leaf = Split-Path -Leaf $p
    if ($leaf -match '\((?:19|20)\d{2}\)') { return $p }
    $parent = Split-Path -Parent $p
    if (-not $parent -or $parent -eq $p) { break }
    $p = $parent
  }
  return $dir
}

function Normalize-Name([string]$s) {
  $s = $s.ToLowerInvariant()
  $s = $s -replace '[._\-]+', ' '
  $s = $s -replace '\s+', ' '
  return $s.Trim()
}

function Test-TitleProtected([string]$fileName, [string]$movieFolder) {
  $folder = Normalize-Name (Split-Path -Leaf $movieFolder)
  $folder = $folder -replace '\s*\{[^}]*\}', ''
  $folder = $folder -replace '\s*\((?:19|20)\d{2}\).*', ''
  $folder = $folder.Trim()
  if (-not $folder) { return $false }
  if ($folder -notmatch '\b(trailer|sample|screen)\b') { return $false }
  $stem = Normalize-Name ([IO.Path]::GetFileNameWithoutExtension($fileName))
  # The feature file carries the movie title. A separate Trailer.mkv does not.
  # A file that is only named Trailer or Sample is junk, even in a protected title.
  if ($stem -eq 'trailer' -or $stem -eq 'trailers' -or $stem -eq 'sample' -or $stem -eq 'samples') { return $false }
  # Keep the feature when the filename carries the movie title, with or without the year.
  # "The Long, Long Trailer" ends in trailer, but it is the movie.
  if ($stem.Contains($folder)) { return $true }
  $stemNoYear = ($stem -replace '\s+(19|20)\d{2}.*$','').Trim()
  if ($stemNoYear -and $folder.Contains($stemNoYear)) { return $true }
  return $false
}

$hits = New-Object System.Collections.Generic.List[object]
$review = New-Object System.Collections.Generic.List[object]

$scanRoots = New-Object System.Collections.Generic.List[string]
if ($Root) {
  $scanRoots.Add($Root)
} else {
  $toolsCfg = Read-NotflixToolsConfig $here
  foreach ($r in (Get-NotflixScanRoots $toolsCfg '')) { $scanRoots.Add($r) }
  if ($scanRoots.Count -eq 0) { Write-Host '  Stopped. Returning to the menu.' -ForegroundColor Yellow; exit 0 }
}

function Wait-Root([string]$path) {
  while (-not (Test-Path -LiteralPath $path)) {
    $choice = Ask-NotflixError ("Library not found: " + $path)
    if ($choice -eq 'R') { continue }
    if ($choice -eq 'S') { return $false }
    return $null
  }
  return $true
}

$sw = [Diagnostics.Stopwatch]::StartNew()
Write-Host '================================================================' -ForegroundColor Cyan
Write-Host '  NOTFLIX JUNK REMOVAL' -ForegroundColor Cyan
Write-Host '================================================================' -ForegroundColor Cyan
Write-Host ("  Roots: " + ($scanRoots -join "  |  ")) -ForegroundColor Gray
Write-Host '  Scanning...' -ForegroundColor Gray

$files = New-Object System.Collections.Generic.List[object]
$skippedRoots = New-Object System.Collections.Generic.List[string]
foreach ($scanRoot in $scanRoots) {
  $ready = Wait-Root $scanRoot
  if ($null -eq $ready) {
    Write-Host '  Stopped. Returning to the menu.' -ForegroundColor Yellow
    exit 0
  }
  if (-not $ready) {
    $skippedRoots.Add($scanRoot)
    continue
  }
  Write-Host ('  Scanning ' + $scanRoot) -ForegroundColor Gray
  try {
    foreach ($one in @(Get-ChildItem -LiteralPath $scanRoot -Recurse -File -ErrorAction Stop)) { $files.Add($one) }
  } catch {
    $choice = Ask-NotflixError ('Could not finish listing ' + $scanRoot + ': ' + $_.Exception.Message)
    if ($choice -eq 'R') {
      try {
        foreach ($one in @(Get-ChildItem -LiteralPath $scanRoot -Recurse -File -ErrorAction Stop)) { $files.Add($one) }
      } catch {
        $skippedRoots.Add($scanRoot)
      }
    } elseif ($choice -eq 'M') {
      Write-Host '  Stopped. Returning to the menu.' -ForegroundColor Yellow
      exit 0
    } else {
      $skippedRoots.Add($scanRoot)
    }
  }
}
foreach ($f in $files) {
  $ext = $f.Extension.ToLowerInvariant()
  $name = $f.Name
  $stem = [IO.Path]::GetFileNameWithoutExtension($name)
  $norm = Normalize-Name $stem
  $parentLeaf = Split-Path -Leaf $f.DirectoryName
  $parentNorm = $parentLeaf.ToLowerInvariant()
  $movieFolder = Get-MovieFolder $f.DirectoryName
  $kind = $null
  $why = $null

  if ($ext -eq '.txt') {
    if ($name -match '(?i)(yify|yts|rarbg|torrent downloaded|demonoid|eztv|tgx|www\.)') {
      $kind = 'junk txt'
      $why = 'release-site text file'
    } else {
      $review.Add([pscustomobject]@{ Kind='txt review'; Path=$f.FullName; Why='txt file, not a known release note'; Bytes=$f.Length })
    }
  }
  elseif ($imageExt -contains $ext) {
    if ($shotDirs -contains $parentNorm) {
      $kind = 'screenshot'
      $why = 'image in ' + $parentLeaf
    }
    elseif ($name -match '(?i)screenshot') {
      $kind = 'screenshot'
      $why = 'filename says screenshot'
    }
    elseif ($stem -match '(?i)^thumb\d+$') {
      $kind = 'screenshot'
      $why = 'numbered thumb'
    }
    elseif ($stem -match '^\d{1,2}$') {
      if ($f.Length -lt 80KB) {
        $review.Add([pscustomobject]@{ Kind='screenshot review'; Path=$f.FullName; Why='numbered image under 80 KB'; Bytes=$f.Length })
      } else {
        $kind = 'screenshot'
        $why = 'numbered image'
      }
    }
    elseif ($stem -match '\(\s*(?:19|20)\d{2}\s*\)\s+\d{1,2}$' -and $stem -notmatch '(?i)(poster|fanart|banner|logo|disc|keyart|landscape|clearart|thumb)') {
      $kind = 'screenshot'
      $why = 'title plus screenshot number'
    }
  }
  elseif ($videoExt -contains $ext) {
    $inExtra = $extraDirs -contains $parentNorm
    $isSample = ($norm -eq 'sample') -or ($norm -match '(^| )sample$') -or ($parentNorm -in @('sample','samples'))
    $isTrailer = $false
    if ($norm -eq 'trailer' -or $norm -eq 'trailers') { $isTrailer = $true }
    elseif ($norm -match '(^| )trailers?$') { $isTrailer = $true }
    elseif ($inExtra -and $norm -match '\btrailers?\b') { $isTrailer = $true }

    if ($isSample -or $isTrailer) {
      if (Test-TitleProtected $name $movieFolder) {
        $review.Add([pscustomobject]@{ Kind='kept title'; Path=$f.FullName; Why='movie title contains trailer, sample, or screen'; Bytes=$f.Length })
      } elseif ($isSample -and $f.Length -ge 300MB) {
        $review.Add([pscustomobject]@{ Kind='sample review'; Path=$f.FullName; Why='named sample but 300 MB or larger'; Bytes=$f.Length })
      } elseif ($isTrailer -and $f.Length -ge 400MB -and -not $inExtra) {
        $review.Add([pscustomobject]@{ Kind='trailer review'; Path=$f.FullName; Why='named trailer but 400 MB or larger outside extras'; Bytes=$f.Length })
      } elseif ($isSample) {
        $kind = 'sample'
        $why = 'sample video'
      } else {
        $kind = 'trailer'
        $why = 'trailer video'
      }
    }
  }

  if ($kind) {
    $hits.Add([pscustomobject]@{ Kind=$kind; Path=$f.FullName; Why=$why; Bytes=$f.Length })
  }
}

$sw.Stop()
$lines = New-Object System.Collections.Generic.List[string]
$mode = if ($Go) { 'DELETE' } else { 'DRY RUN' }
$lines.Add("Notflix junk removal  $mode")
$lines.Add("Roots: " + ($scanRoots -join " | "))
if ($skippedRoots.Count -gt 0) { $lines.Add("Skipped, not scanned: " + ($skippedRoots -join " | ")) }
$lines.Add(("Scan time: {0:mm\:ss}" -f $sw.Elapsed))
$lines.Add('')

$groups = $hits | Group-Object Kind
foreach ($g in @('screenshot','junk txt','sample','trailer')) {
  $items = @($hits | Where-Object { $_.Kind -eq $g })
  $bytes = ($items | Measure-Object Bytes -Sum).Sum
  if (-not $bytes) { $bytes = 0 }
  $lines.Add(("{0}: {1} file(s), {2:N1} MB" -f $g, $items.Count, ($bytes/1MB)))
}
$lines.Add(("review, not deleted: {0}" -f $review.Count))
$lines.Add('')

foreach ($h in ($hits | Sort-Object Kind, Path)) {
  $tag = if ($Go) { 'DELETE' } else { 'WOULD DELETE' }
  $lines.Add(("{0}  [{1}]  {2}" -f $tag, $h.Kind, $h.Path))
}
if ($review.Count -gt 0) {
  $lines.Add('')
  $lines.Add('REVIEW ONLY')
  foreach ($h in ($review | Sort-Object Kind, Path)) {
    $lines.Add(("KEEP  [{0}]  {1}  ({2})" -f $h.Kind, $h.Path, $h.Why))
  }
}

$deleted = 0
$failed = 0
if ($Go) {
  :junkDelete foreach ($h in $hits) {
    $removed = $false
    while (-not $removed) {
      try {
        Remove-Item -LiteralPath $h.Path -Force -ErrorAction Stop
        $deleted++
        $removed = $true
      } catch {
        $choice = Ask-NotflixError ('Could not delete ' + $h.Path + ': ' + $_.Exception.Message)
        if ($choice -eq 'R') { continue }
        $failed++
        $lines.Add(('FAILED  ' + $h.Path))
        $removed = $true
        if ($choice -eq 'M') {
          $lines.Add('Stopped before the rest of the delete list.')
          break junkDelete
        }
      }
    }

  }
  $lines.Add('')
  $lines.Add("Deleted $deleted. Failed $failed.")
} else {
  $lines.Add('')
  $lines.Add('Dry run only. Nothing deleted. Re-run with -Go to delete the WOULD DELETE files.')
}

$lines | Set-Content -LiteralPath $report -Encoding UTF8
$lines | ForEach-Object { Write-Host $_ }
Write-Host ''
Write-Host ("Report: " + $report) -ForegroundColor Cyan
