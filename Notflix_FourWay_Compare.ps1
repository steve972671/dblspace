# Notflix four-way compare
# Read-only against the movie library, Plex, Radarr, and tinyMediaManager.
# Pulls the configured Plex movie library, a TMM movie-list export, Radarr's movie list, and a
# file listing of the Movies share, then compares them on this PC.
# Writes a short report. Does not rename, delete, import, search, or change settings.

param(
  [switch]$Run,
  [switch]$LastReport
)
$scriptDirForPrompt = Split-Path -Parent $MyInvocation.MyCommand.Path
. (Join-Path $scriptDirForPrompt 'Notflix_ErrorPrompt.ps1')

$ErrorActionPreference = 'Continue'
$ProgressPreference = 'SilentlyContinue'

$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path

# Public build: paths come from notflix_tools_config.json next to this script
# (copy notflix_tools_config.example.json to notflix_tools_config.json and edit it).
#   libraryPath                 movie library folder (used when compare.moviesRoot is empty)
#   comedyPath                  optional comedy specials folder; comedy checks run only when set
#   compare.moviesRoot          folder whose listing is compared; paths are made relative to it.
#                               Default: the parent of libraryPath when comedyPath is set, else libraryPath.
#   compare.movieLibraryFolder  subfolder of moviesRoot that holds the movies (blank = moviesRoot itself)
#   compare.comedyFolder        subfolder of moviesRoot that holds comedy specials (blank = derived from comedyPath)
#   compare.useLetterFolders    true if movies sit in letter folders (a, b, ... plus numbersFolder) under the movie library
#   compare.numbersFolder       letter-style folder for titles starting with a number (default 123456789)
#   compare.plexUrl             Plex server URL (default http://127.0.0.1:32400)
#   compare.plexLibraryName     Plex movie library name (blank = the only movie library on the server)
#   compare.plexPreferencesPath optional extra Plex Preferences.xml to read the token from
#   compare.radarrConfigPath    Radarr config.xml (default %ProgramData%\Radarr\config.xml)
#   compare.tmmHome             tinyMediaManager program folder (default %LOCALAPPDATA%\Programs\tinyMediaManagerV5)
#   compare.tmmData             tinyMediaManager data folder (default %APPDATA%\tinyMediaManager)
#   compare.mappedDrive         optional mapped drive letter for the movies root, e.g. "M:"
$toolsCfgPath = Join-Path $scriptDir 'notflix_tools_config.json'
$toolsCfg = $null
$cmpCfg = $null
if (Test-Path -LiteralPath $toolsCfgPath) {
  try {
    $toolsCfg = Get-Content -LiteralPath $toolsCfgPath -Raw -Encoding UTF8 | ConvertFrom-Json
    if ($toolsCfg.compare) { $cmpCfg = $toolsCfg.compare }
  } catch {
    Write-Host ('  WARNING: Could not parse ' + $toolsCfgPath + '. Using defaults.') -ForegroundColor Yellow
  }
}
function Get-CfgValue($obj, [string]$name) {
  if ($obj -and $obj.PSObject.Properties[$name] -and $null -ne $obj.$name) { return [string]$obj.$name }
  return ''
}
function Get-CfgFlag($obj, [string]$name, [bool]$default) {
  if ($obj -and $obj.PSObject.Properties[$name] -and $null -ne $obj.$name) { return [bool]$obj.$name }
  return $default
}
$LibraryPathCfg = (Get-CfgValue $toolsCfg 'libraryPath').Trim().TrimEnd('\')
$ComedyPathCfg = (Get-CfgValue $toolsCfg 'comedyPath').Trim().TrimEnd('\')
$MoviesUnc = (Get-CfgValue $cmpCfg 'moviesRoot').Trim().TrimEnd('\')
if (-not $MoviesUnc -and $LibraryPathCfg) {
  if ($ComedyPathCfg) { $MoviesUnc = Split-Path -Parent $LibraryPathCfg } else { $MoviesUnc = $LibraryPathCfg }
}
$MovieLibraryFolder = (Get-CfgValue $cmpCfg 'movieLibraryFolder').Trim().Trim('\')
if (-not $MovieLibraryFolder -and $LibraryPathCfg -and $MoviesUnc -and $LibraryPathCfg -ne $MoviesUnc) {
  if ((Split-Path -Parent $LibraryPathCfg) -eq $MoviesUnc) { $MovieLibraryFolder = Split-Path -Leaf $LibraryPathCfg }
}
$ComedyFolder = (Get-CfgValue $cmpCfg 'comedyFolder').Trim().Trim('\')
if (-not $ComedyFolder -and $ComedyPathCfg -and $MoviesUnc) {
  if ((Split-Path -Parent $ComedyPathCfg) -eq $MoviesUnc) { $ComedyFolder = Split-Path -Leaf $ComedyPathCfg }
}
$UseLetterFolders = Get-CfgFlag $cmpCfg 'useLetterFolders' $false
$NumbersFolder = (Get-CfgValue $cmpCfg 'numbersFolder').Trim()
if (-not $NumbersFolder -and -not ($cmpCfg -and $cmpCfg.PSObject.Properties['numbersFolder'])) { $NumbersFolder = '123456789' }
$MovieRootUnc = if ($MovieLibraryFolder) { Join-Path $MoviesUnc $MovieLibraryFolder } else { $MoviesUnc }
$LibPrefix = $MovieLibraryFolder.ToLowerInvariant()
$ComPrefix = $ComedyFolder.ToLowerInvariant()
$LibLabel = if ($MovieLibraryFolder) { $MovieLibraryFolder } else { 'the movie library root' }
$ComLabel = if ($ComedyFolder) { $ComedyFolder } else { 'comedy specials' }
$PlexBase = (Get-CfgValue $cmpCfg 'plexUrl').Trim().TrimEnd('/')
if (-not $PlexBase) { $PlexBase = 'http://127.0.0.1:32400' }
$PlexLibraryName = (Get-CfgValue $cmpCfg 'plexLibraryName').Trim()
$PlexPreferencesPath = (Get-CfgValue $cmpCfg 'plexPreferencesPath').Trim()
# Windows always defines these; fall back to the standard locations if one is missing.
$ProgramDataDir = if ($env:ProgramData) { $env:ProgramData } else { 'C:\ProgramData' }
$LocalAppDataDir = if ($env:LOCALAPPDATA) { $env:LOCALAPPDATA } elseif ($env:USERPROFILE) { Join-Path $env:USERPROFILE 'AppData\Local' } else { '' }
$RoamingAppDataDir = if ($env:APPDATA) { $env:APPDATA } elseif ($env:USERPROFILE) { Join-Path $env:USERPROFILE 'AppData\Roaming' } else { '' }
$RadarrConfig = (Get-CfgValue $cmpCfg 'radarrConfigPath').Trim()
if (-not $RadarrConfig) { $RadarrConfig = $ProgramDataDir.TrimEnd('\') + '\Radarr\config.xml' }
$TmmHome = (Get-CfgValue $cmpCfg 'tmmHome').Trim()
if (-not $TmmHome) {
  $TmmHome = $LocalAppDataDir.TrimEnd('\') + '\Programs\tinyMediaManagerV5'
  $tmmCandidates = @()
  if ($LocalAppDataDir) { $tmmCandidates += @(($LocalAppDataDir.TrimEnd('\') + '\Programs\tinyMediaManagerV5'), ($LocalAppDataDir.TrimEnd('\') + '\Programs\tinyMediaManager')) }
  if ($env:ProgramFiles) { $tmmCandidates += (Join-Path $env:ProgramFiles 'tinyMediaManager') }
  foreach ($cand in $tmmCandidates) {
    if ($cand -and (Test-Path -LiteralPath (Join-Path $cand 'tinyMediaManagerCMD.exe'))) { $TmmHome = $cand; break }
  }
}
$TmmData = (Get-CfgValue $cmpCfg 'tmmData').Trim()
if (-not $TmmData -and $RoamingAppDataDir) { $TmmData = Join-Path $RoamingAppDataDir 'tinyMediaManager' }
$MappedDrive = (Get-CfgValue $cmpCfg 'mappedDrive').Trim().TrimEnd('\')
$OutRoot = Join-Path $scriptDir 'Notflix_FourWay_Compare_output'
$LatestReport = Join-Path $OutRoot 'latest_report.txt'
$ListCap = 25

$VideoExt = @('.mkv', '.mp4', '.avi', '.m4v', '.mov', '.wmv', '.mpg', '.mpeg', '.ts', '.m2ts', '.iso', '.vob', '.webm', '.divx')
$LetterNames = @(@(97..122 | ForEach-Object { [string][char]$_ }))
if ($NumbersFolder) { $LetterNames = @($NumbersFolder.ToLowerInvariant()) + $LetterNames }

$PolanskiTitles = @(
  'knife in the water', 'repulsion', 'cul-de-sac', 'cul de sac',
  'the fearless vampire killers', 'fearless vampire killers',
  'rosemarys baby', 'rosemary s baby', 'macbeth', 'chinatown', 'the tenant', 'tess',
  'pirates', 'frantic', 'bitter moon', 'death and the maiden',
  'the ninth gate', 'the pianist', 'oliver twist', 'the ghost writer',
  'carnage', 'venus in fur', 'based on a true story',
  'an officer and a spy', 'the palace'
)

function Format-Span($ts) {
  if ($null -eq $ts) { return '00:00' }
  if ($ts.TotalHours -ge 1) {
    return ('{0:00}:{1:00}:{2:00}' -f [int][math]::Floor($ts.TotalHours), $ts.Minutes, $ts.Seconds)
  }
  return ('{0:00}:{1:00}' -f [int][math]::Floor($ts.TotalMinutes), $ts.Seconds)
}

function Write-Banner([string]$title) {
  Write-Host '================================================================' -ForegroundColor Cyan
  Write-Host ('  ' + $title) -ForegroundColor Cyan
  Write-Host '================================================================' -ForegroundColor Cyan
}

function Write-Split([string]$label, $splitSw, $totalSw) {
  Write-Host ('  {0}  split {1}  total {2}' -f $label, (Format-Span $splitSw.Elapsed), (Format-Span $totalSw.Elapsed)) -ForegroundColor Cyan
}

function Redact([string]$m) {
  if ($null -eq $m) { return '' }
  $safe = $m -replace '(?i)(X-Plex-Token=)[^&\s]+', '$1[redacted]'
  $safe = $safe -replace '(?i)(apikey|api_key|token)=([^&\s]+)', '$1=[redacted]'
  return $safe
}

function Normalize-Rel([string]$path) {
  if ([string]::IsNullOrWhiteSpace($path)) { return '' }
  $p = $path.Trim().Trim('"')
  $p = $p -replace '/', '\'
  $p = $p.TrimEnd('\')
  if ($MappedDrive -and $p.Length -ge $MappedDrive.Length -and $p.Substring(0, $MappedDrive.Length) -ieq $MappedDrive) {
    $p = $p.Substring($MappedDrive.Length).TrimStart('\')
    # A mapped drive can point at the movies root or at its parent.
    $rootLeaf = if ($MoviesUnc) { Split-Path -Leaf $MoviesUnc } else { '' }
    if ($rootLeaf -and $p -ine $rootLeaf -and $p -notlike ($rootLeaf + '\*')) {
      if ($p -like ('*\' + $rootLeaf + '\*')) { $p = $p.Substring($p.IndexOf('\' + $rootLeaf + '\', [StringComparison]::OrdinalIgnoreCase) + $rootLeaf.Length + 2) }
      elseif ($p -like ('*\' + $rootLeaf)) { $p = '' }
    }
  }
  if ($MoviesUnc -and ($p -ieq $MoviesUnc -or $p.StartsWith($MoviesUnc + '\', [StringComparison]::OrdinalIgnoreCase))) {
    $p = $p.Substring($MoviesUnc.Length).TrimStart('\')
  } elseif ($MoviesUnc) {
    $rootLeaf = Split-Path -Leaf $MoviesUnc
    $marker = '\' + $rootLeaf + '\'
    $idx = if ($rootLeaf) { $p.IndexOf($marker, [StringComparison]::OrdinalIgnoreCase) } else { -1 }
    if ($idx -ge 0) { $p = $p.Substring($idx + $marker.Length) }
    elseif ($rootLeaf -and $p.EndsWith('\' + $rootLeaf, [StringComparison]::OrdinalIgnoreCase)) { $p = '' }
  }
  return $p.ToLowerInvariant()
}

function Get-ImdbFromText([string]$text) {
  if ([string]::IsNullOrWhiteSpace($text)) { return '' }
  if ($text -match '(?i)(tt\d{5,})') { return $Matches[1].ToLowerInvariant() }
  return ''
}

function Get-FolderTitleYear([string]$folderName) {
  $title = $folderName
  $year = ''
  if ($folderName -match '^(.*?)\s*\((\d{4})\)') {
    $title = $Matches[1].Trim()
    $year = $Matches[2]
  }
  return @{ title = $title; year = $year }
}

function Normalize-Title([string]$title) {
  if ([string]::IsNullOrWhiteSpace($title)) { return '' }
  $t = $title.ToLowerInvariant()
  $t = $t -replace '\{[^}]*\}', ' '
  $t = $t -replace '[^a-z0-9]+', ' '
  $t = $t.Trim()
  $t = $t -replace '^(the|a|an)\s+', ''
  return $t
}

function Test-Polanski([string]$title) {
  $n = Normalize-Title $title
  if (-not $n) { return $false }
  foreach ($p in $PolanskiTitles) {
    if ($n -eq (Normalize-Title $p)) { return $true }
  }
  return $false
}

function Test-MultiPart([string]$name) {
  if ([string]::IsNullOrWhiteSpace($name)) { return $false }
  return [bool]($name -match '(?i)(?:^|[\s._\-\[\(])(?:part|cd|disc|disk)[\s._\-]*[0-9]+(?:$|[\s._\-\]\)])')
}

function Add-Issue($bag, [string]$section, [string]$line) {
  if (-not $bag.ContainsKey($section)) {
    $bag[$section] = New-Object System.Collections.Generic.List[string]
  }
  $bag[$section].Add($line) | Out-Null
}

function Write-Section($writer, $bag, [string]$section, [string]$heading) {
  $items = @()
  if ($bag.ContainsKey($section)) { $items = @($bag[$section]) }
  $writer.Add(('{0}: {1}' -f $heading, $items.Count)) | Out-Null
  $n = [Math]::Min($ListCap, $items.Count)
  for ($i = 0; $i -lt $n; $i++) {
    $writer.Add(('  ' + $items[$i])) | Out-Null
  }
  if ($items.Count -gt $ListCap) {
    $writer.Add(('  ... {0} more' -f ($items.Count - $ListCap))) | Out-Null
  }
  $writer.Add('') | Out-Null
}

function Get-PlexToken {
  $token = $null
  $source = ''
  try {
    $reg = Get-ItemProperty -Path 'HKCU:\Software\Plex, Inc.\Plex Media Server' -ErrorAction SilentlyContinue
    if ($reg -and $reg.PlexOnlineToken) { $token = [string]$reg.PlexOnlineToken; $source = 'HKCU Plex Media Server' }
  } catch {}
  if (-not $token) {
    try {
      $reg2 = Get-ItemProperty -Path 'HKLM:\Software\Plex, Inc.\Plex Media Server' -ErrorAction SilentlyContinue
      if ($reg2 -and $reg2.PlexOnlineToken) { $token = [string]$reg2.PlexOnlineToken; $source = 'HKLM Plex Media Server' }
    } catch {}
  }
  if (-not $token) {
    $prefCandidates = @()
    if ($PlexPreferencesPath) { $prefCandidates += $PlexPreferencesPath }
    if ($LocalAppDataDir) { $prefCandidates += "$LocalAppDataDir\Plex Media Server\Preferences.xml" }
    foreach ($p in $prefCandidates) {
      if (Test-Path -LiteralPath $p) {
        try {
          [xml]$px = Get-Content -LiteralPath $p
          if ($px.Preferences.PlexOnlineToken) { $token = [string]$px.Preferences.PlexOnlineToken; $source = $p; break }
        } catch {}
      }
    }
  }
  return @{ token = $token; source = $source }
}

function Invoke-PlexGet([string]$url, [string]$token) {
  $headers = @{ 'Accept' = 'application/xml' }
  if ($token) { $headers['X-Plex-Token'] = $token }
  return Invoke-WebRequest -Uri $url -Headers $headers -UseBasicParsing -TimeoutSec 180
}

function Export-Plex([string]$csvPath) {
  $result = @{ ok = $false; rows = @(); note = ''; count = 0 }
  $tok = Get-PlexToken
  if ($tok.token) {
    Write-Host ('  Plex token found via ' + $tok.source + ' (not printed)') -ForegroundColor DarkGray
  } else {
    Write-Host '  No local Plex token found; trying without token' -ForegroundColor Yellow
  }
  try {
    $secResp = Invoke-PlexGet ($PlexBase + '/library/sections') $tok.token
  } catch {
    $result.note = 'Plex sections request failed: ' + (Redact $_.Exception.Message)
    Write-Host ('  ' + $result.note) -ForegroundColor Red
    return $result
  }
  [xml]$secXml = $secResp.Content
  $sections = @($secXml.MediaContainer.Directory)
  $target = $null
  if ($PlexLibraryName) {
    foreach ($s in $sections) {
      if ([string]$s.title -eq $PlexLibraryName) { $target = $s; break }
    }
    if (-not $target) {
      $result.note = 'No Plex library named ' + $PlexLibraryName
      Write-Host ('  ' + $result.note) -ForegroundColor Red
      return $result
    }
  } else {
    $movieSections = @($sections | Where-Object { [string]$_.type -eq 'movie' })
    if ($movieSections.Count -eq 1) { $target = $movieSections[0] }
  }
  if (-not $target) {
    $names = (@($sections | Where-Object { [string]$_.type -eq 'movie' } | ForEach-Object { [string]$_.title }) -join ', ')
    $result.note = 'Set compare.plexLibraryName in notflix_tools_config.json. Plex movie libraries found: ' + $names
    Write-Host ('  ' + $result.note) -ForegroundColor Red
    return $result
  }
  Write-Host ('  Plex library: ' + $target.title + '  key ' + $target.key) -ForegroundColor Gray
  $url = $PlexBase + '/library/sections/' + $target.key + '/all?includeGuids=1'
  try {
    $allResp = Invoke-PlexGet $url $tok.token
  } catch {
    $result.note = 'Plex library request failed: ' + (Redact $_.Exception.Message)
    Write-Host ('  ' + $result.note) -ForegroundColor Red
    return $result
  }
  [xml]$allXml = $allResp.Content
  $videos = @($allXml.MediaContainer.Video)
  $rows = New-Object System.Collections.Generic.List[object]
  foreach ($v in $videos) {
    $guids = @()
    if ($v.Guid) { foreach ($g in @($v.Guid)) { if ($g.id) { $guids += [string]$g.id } } }
    $imdb = ''
    $tmdb = ''
    foreach ($g in $guids) {
      if ($g -like 'imdb://*') { $imdb = $g.Substring(7) }
      elseif ($g -like 'tmdb://*') { $tmdb = $g.Substring(7) }
    }
    if (-not $imdb -and [string]$v.guid -like '*imdb://*') {
      $imdb = ([string]$v.guid -replace '^.*imdb://', '') -replace '\?.*$', ''
    }
    $medias = @($v.Media)
    if ($medias.Count -eq 0) {
      $rows.Add([pscustomobject]@{
        ratingKey = [string]$v.ratingKey
        plexTitle = [string]$v.title
        originalTitle = [string]$v.originalTitle
        year = [string]$v.year
        type = [string]$v.type
        guid = [string]$v.guid
        imdb = $imdb
        tmdb = $tmdb
        durationMin = ''
        file = ''
        fileCount = 0
        mediaCount = 0
        editionTitle = [string]$v.editionTitle
      }) | Out-Null
      continue
    }
    $fileCount = 0
    foreach ($med in $medias) { $fileCount += @($med.Part).Count }
    foreach ($med in $medias) {
      $parts = @($med.Part)
      if ($parts.Count -eq 0) { $parts = @($null) }
      foreach ($part in $parts) {
        $dur = ''
        if ($med.duration) { $dur = [string][math]::Round(([double]$med.duration) / 60000.0, 0) }
        elseif ($v.duration) { $dur = [string][math]::Round(([double]$v.duration) / 60000.0, 0) }
        $file = ''
        if ($part) { $file = [string]$part.file }
        $rows.Add([pscustomobject]@{
          ratingKey = [string]$v.ratingKey
          plexTitle = [string]$v.title
          originalTitle = [string]$v.originalTitle
          year = [string]$v.year
          type = [string]$v.type
          guid = [string]$v.guid
          imdb = $imdb
          tmdb = $tmdb
          durationMin = $dur
          file = $file
          fileCount = $fileCount
          mediaCount = $medias.Count
          editionTitle = [string]$v.editionTitle
        }) | Out-Null
      }
    }
  }
  $rows | Export-Csv -LiteralPath $csvPath -NoTypeInformation -Encoding UTF8
  $result.ok = $true
  $result.rows = @($rows)
  $result.count = $rows.Count
  $result.note = 'ok'
  Write-Host ('  Plex rows: ' + $rows.Count) -ForegroundColor Green
  return $result
}

function Export-Radarr([string]$csvPath) {
  $result = @{ ok = $false; rows = @(); note = ''; count = 0 }
  if (-not (Test-Path -LiteralPath $RadarrConfig)) {
    $result.note = 'Radarr config not found: ' + $RadarrConfig
    Write-Host ('  ' + $result.note) -ForegroundColor Red
    return $result
  }
  try {
    [xml]$cfg = Get-Content -LiteralPath $RadarrConfig
    $apiKey = [string]$cfg.Config.ApiKey
    $port = [string]$cfg.Config.Port
    if (-not $port) { $port = '7878' }
  } catch {
    $result.note = 'Could not read Radarr config: ' + (Redact $_.Exception.Message)
    Write-Host ('  ' + $result.note) -ForegroundColor Red
    return $result
  }
  $base = 'http://127.0.0.1:' + $port + '/api/v3'
  try {
    $movies = @(Invoke-RestMethod -Uri ($base + '/movie') -Headers @{ 'X-Api-Key' = $apiKey } -Method Get -TimeoutSec 180)
  } catch {
    $result.note = 'Radarr movie request failed: ' + (Redact $_.Exception.Message)
    Write-Host ('  ' + $result.note) -ForegroundColor Red
    return $result
  }
  $rows = New-Object System.Collections.Generic.List[object]
  foreach ($m in $movies) {
    $filePath = ''
    $size = ''
    if ($m.movieFile) {
      $filePath = [string]$m.movieFile.path
      if ($null -ne $m.movieFile.size) { $size = [string]$m.movieFile.size }
    }
    $rows.Add([pscustomobject]@{
      id = [string]$m.id
      title = [string]$m.title
      year = [string]$m.year
      imdbId = [string]$m.imdbId
      tmdbId = [string]$m.tmdbId
      path = [string]$m.path
      hasFile = [string]$m.hasFile
      monitored = [string]$m.monitored
      filePath = $filePath
      size = $size
    }) | Out-Null
  }
  $rows | Export-Csv -LiteralPath $csvPath -NoTypeInformation -Encoding UTF8
  $result.ok = $true
  $result.rows = @($rows)
  $result.count = $rows.Count
  $result.note = 'ok'
  Write-Host ('  Radarr movies: ' + $rows.Count) -ForegroundColor Green
  return $result
}

function Find-TmmTemplate {
  $roots = @(
    (Join-Path $TmmData 'templates'),
    (Join-Path $TmmHome 'templates'),
    (Join-Path $TmmData 'data\templates')
  )
  $found = @()
  foreach ($root in $roots) {
    if (-not (Test-Path -LiteralPath $root)) { continue }
    $found += @(Get-ChildItem -LiteralPath $root -Directory -Recurse -ErrorAction SilentlyContinue)
  }
  $pick = $null
  foreach ($d in $found) {
    if ($d.Name -eq 'Excel list with audio languages') { $pick = $d; break }
  }
  if (-not $pick) {
    foreach ($d in $found) {
      if ($d.Name -like '*audio language*') { $pick = $d; break }
    }
  }
  if (-not $pick) {
    foreach ($d in $found) {
      foreach ($f in @(Get-ChildItem -LiteralPath $d.FullName -File -ErrorAction SilentlyContinue)) {
        if ($f.Length -gt 200000) { continue }
        try {
          $txt = Get-Content -LiteralPath $f.FullName -Raw -ErrorAction Stop
          if ($txt -and $txt -match 'Excel list with audio languages') { $pick = $d; break }
        } catch {}
      }
      if ($pick) { break }
    }
  }
  if ($pick) { return @{ name = $pick.Name; path = $pick.FullName; fallback = $false } }
  foreach ($d in $found) {
    if ($d.Name -eq 'ExcelXml') { return @{ name = 'ExcelXml'; path = $d.FullName; fallback = $true } }
  }
  return @{ name = ''; path = ''; fallback = $false }
}

function Test-TmmRunning {
  $procs = @(Get-Process -ErrorAction SilentlyContinue | Where-Object { $_.ProcessName -like '*tinyMediaManager*' })
  return ($procs.Count -gt 0)
}

function Read-TmmExport([string]$path) {
  $rows = New-Object System.Collections.Generic.List[object]
  $ext = [IO.Path]::GetExtension($path).ToLowerInvariant()
  if ($ext -eq '.csv') {
    foreach ($r in @(Import-Csv -LiteralPath $path)) {
      $rows.Add([pscustomobject]@{
        title = [string]$r.Title
        year = [string]$r.Year
        imdb = [string]$r.'Imdb Id'
        path = [string]$r.Path
        fileName = [string]$r.'File name'
        audioLanguages = [string]$r.'Audio languages'
      }) | Out-Null
    }
    return @($rows)
  }
  $settings = New-Object System.Xml.XmlReaderSettings
  $settings.CheckCharacters = $false
  $settings.DtdProcessing = [System.Xml.DtdProcessing]::Ignore
  $reader = [System.Xml.XmlReader]::Create($path, $settings)
  $doc = New-Object System.Xml.XmlDocument
  $doc.Load($reader)
  $reader.Close()
  $ns = New-Object System.Xml.XmlNamespaceManager($doc.NameTable)
  $ns.AddNamespace('ss', 'urn:schemas-microsoft-com:office:spreadsheet')
  $xmlRows = @($doc.SelectNodes('//ss:Worksheet/ss:Table/ss:Row', $ns))
  if ($xmlRows.Count -eq 0) { $xmlRows = @($doc.SelectNodes('//ss:Row', $ns)) }
  $headers = @()
  $first = $true
  foreach ($row in $xmlRows) {
    $vals = New-Object System.Collections.Generic.List[string]
    $col = 1
    foreach ($cell in @($row.SelectNodes('ss:Cell', $ns))) {
      $idxAttr = $cell.GetAttribute('Index', 'urn:schemas-microsoft-com:office:spreadsheet')
      if ($idxAttr) {
        $want = [int]$idxAttr
        while ($col -lt $want) { $vals.Add('') | Out-Null; $col++ }
      }
      $data = $cell.SelectSingleNode('ss:Data', $ns)
      $text = ''
      if ($data) { $text = [string]$data.InnerText }
      $vals.Add($text) | Out-Null
      $col++
    }
    if ($first) {
      $headers = @($vals)
      $first = $false
      continue
    }
    $map = @{}
    for ($i = 0; $i -lt $headers.Count; $i++) {
      $h = [string]$headers[$i]
      if ($i -lt $vals.Count) { $map[$h] = [string]$vals[$i] } else { $map[$h] = '' }
    }
    $rows.Add([pscustomobject]@{
      title = [string]$map['Title']
      year = [string]$map['Year']
      imdb = [string]$map['Imdb Id']
      path = [string]$map['Path']
      fileName = [string]$map['File name']
      audioLanguages = [string]$map['Audio languages']
    }) | Out-Null
  }
  return @($rows)
}

function Export-Tmm([string]$exportDir, [string]$csvPath) {
  $result = @{ ok = $false; rows = @(); note = ''; count = 0; template = '' }
  if (Test-TmmRunning) {
    $result.note = 'tinyMediaManager is running. Export skipped so this script does not start a second copy against the same database. Close TMM and run again.'
    Write-Host ('  ' + $result.note) -ForegroundColor Yellow
    return $result
  }
  $cmd = Join-Path $TmmHome 'tinyMediaManagerCMD.exe'
  if (-not (Test-Path -LiteralPath $cmd)) {
    $result.note = 'tinyMediaManagerCMD.exe not found at ' + $cmd
    Write-Host ('  ' + $result.note) -ForegroundColor Red
    return $result
  }
  $tpl = Find-TmmTemplate
  if (-not $tpl.name) {
    $result.note = 'Could not find the TMM export template Excel list with audio languages, or ExcelXml.'
    Write-Host ('  ' + $result.note) -ForegroundColor Red
    return $result
  }
  $result.template = $tpl.name
  if ($tpl.fallback) {
    Write-Host '  Custom template Excel list with audio languages not found. Using ExcelXml.' -ForegroundColor Yellow
  } else {
    Write-Host ('  TMM template: ' + $tpl.name) -ForegroundColor Gray
  }
  New-Item -ItemType Directory -Path $exportDir -Force | Out-Null
  $argLine = 'movie -e "-eT=' + $tpl.name + '" "-eP=' + $exportDir + '"'
  Write-Host ('  Running tinyMediaManagerCMD.exe ' + $argLine) -ForegroundColor Gray
  try {
    $p = Start-Process -FilePath $cmd -ArgumentList $argLine -WorkingDirectory $TmmHome -Wait -PassThru -NoNewWindow
    Write-Host ('  TMM export exit code: ' + $p.ExitCode) -ForegroundColor DarkGray
  } catch {
    $result.note = 'TMM export failed to start: ' + $_.Exception.Message
    Write-Host ('  ' + $result.note) -ForegroundColor Red
    return $result
  }
  $after = @(Get-ChildItem -LiteralPath $exportDir -File -Recurse -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending)
  if ($after.Count -eq 0) {
    $result.note = 'TMM export finished but no export file appeared in ' + $exportDir
    Write-Host ('  ' + $result.note) -ForegroundColor Red
    return $result
  }
  $exportFile = $after[0]
  Write-Host ('  TMM export file: ' + $exportFile.Name) -ForegroundColor Gray
  try {
    $parsed = @(Read-TmmExport $exportFile.FullName)
  } catch {
    $result.note = 'Could not parse TMM export: ' + $_.Exception.Message
    Write-Host ('  ' + $result.note) -ForegroundColor Red
    return $result
  }
  $parsed | Export-Csv -LiteralPath $csvPath -NoTypeInformation -Encoding UTF8
  $result.ok = $true
  $result.rows = $parsed
  $result.count = $parsed.Count
  $result.note = 'ok'
  Write-Host ('  TMM rows: ' + $parsed.Count) -ForegroundColor Green
  return $result
}

function Get-DiskInventory([string]$listingPath) {
  $result = @{
    ok = $false
    note = ''
    folders = @{}
    fileSet = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    errors = New-Object System.Collections.Generic.List[string]
    rootChildren = New-Object System.Collections.Generic.List[string]
    videoCount = 0
    fileCount = 0
    folderCount = 0
  }
  if (-not (Test-Path -LiteralPath $MoviesUnc)) {
    $result.note = 'Movies share not reachable: ' + $MoviesUnc
    Write-Host ('  ' + $result.note) -ForegroundColor Red
    return $result
  }
  $listing = New-Object System.Collections.Generic.List[object]
  $stack = New-Object System.Collections.Generic.Stack[string]
  $stack.Push($MoviesUnc)
  $seen = 0
  while ($stack.Count -gt 0) {
    $dir = $stack.Pop()
    $relDir = Normalize-Rel $dir
    if ($relDir -match '(?i)(^|\\)\.deletedbytmm(\\|$)') { continue }
    try {
      foreach ($sub in [IO.Directory]::EnumerateDirectories($dir)) {
        $name = [IO.Path]::GetFileName($sub)
        if ($name -ieq '.deletedByTMM') { continue }
        $stack.Push($sub)
        $rel = Normalize-Rel $sub
        if (-not $result.folders.ContainsKey($rel)) {
          $result.folders[$rel] = @{
            rel = $rel
            name = $name
            videos = New-Object System.Collections.Generic.List[object]
            hasPoster = $false
          }
        }
      }
      foreach ($file in [IO.Directory]::EnumerateFiles($dir)) {
        $fi = New-Object IO.FileInfo($file)
        $ext = $fi.Extension.ToLowerInvariant()
        $relFile = Normalize-Rel $file
        $parentRel = Normalize-Rel $dir
        $isVideo = $VideoExt -contains $ext
        [void]$result.fileSet.Add($relFile)
        $result.fileCount++
        $listing.Add([pscustomobject]@{
          rel = $relFile
          parent = $parentRel
          name = $fi.Name
          ext = $ext
          size = $fi.Length
          video = $isVideo
        }) | Out-Null
        if (-not $result.folders.ContainsKey($parentRel)) {
          $result.folders[$parentRel] = @{
            rel = $parentRel
            name = [IO.Path]::GetFileName($dir)
            videos = New-Object System.Collections.Generic.List[object]
            hasPoster = $false
          }
        }
        if ($fi.Name -ieq 'poster.jpg') { $result.folders[$parentRel].hasPoster = $true }
        if ($isVideo) {
          $result.videoCount++
          $result.folders[$parentRel].videos.Add([pscustomobject]@{
            name = $fi.Name
            size = $fi.Length
            rel = $relFile
          }) | Out-Null
        }
      }
    } catch {
      $result.errors.Add((Redact ($dir + ' : ' + $_.Exception.Message))) | Out-Null
    }
    $seen++
    if (($seen % 500) -eq 0) {
      Write-Host ('  Listed ' + $seen + ' folders...') -ForegroundColor DarkGray
    }
  }
  try {
    foreach ($child in [IO.Directory]::EnumerateFileSystemEntries($MovieRootUnc)) {
      $result.rootChildren.Add([IO.Path]::GetFileName($child)) | Out-Null
    }
  } catch {
    $result.errors.Add('Could not list movie root: ' + $_.Exception.Message) | Out-Null
  }
  $result.folderCount = $result.folders.Count
  $listing | Export-Csv -LiteralPath $listingPath -NoTypeInformation -Encoding UTF8
  $result.ok = $true
  $result.note = 'ok'
  Write-Host ('  Disk files: ' + $result.fileCount + '  videos: ' + $result.videoCount + '  folders: ' + $result.folderCount) -ForegroundColor Green
  if ($result.errors.Count -gt 0) {
    Write-Host ('  Listing errors: ' + $result.errors.Count) -ForegroundColor Yellow
  }
  return $result
}

function Get-MovieFolders($disk) {
  $movies = New-Object System.Collections.Generic.List[object]
  foreach ($rel in @($disk.folders.Keys)) {
    $parts = @($rel -split '\\' | Where-Object { $_ })
    $kind = ''
    $letter = ''
    $inLib = $false
    $sub = @()
    if ($LibPrefix) {
      if ($parts.Count -ge 2 -and $parts[0] -eq $LibPrefix) { $inLib = $true; $sub = @($parts[1..($parts.Count - 1)]) }
    } else {
      $inLib = $parts.Count -ge 1 -and -not ($ComPrefix -and $parts[0] -eq $ComPrefix)
      $sub = $parts
    }
    if ($ComPrefix -and $parts.Count -eq 2 -and $parts[0] -eq $ComPrefix) {
      $kind = 'comedy'
    } elseif ($inLib -and $UseLetterFolders) {
      if ($sub.Count -eq 2 -and ($LetterNames -contains $sub[0])) {
        $kind = 'movie'
        $letter = $sub[0]
      } elseif ($sub.Count -eq 1 -and ($LetterNames -notcontains $sub[0])) {
        $kind = 'root-leftover'
      } else {
        continue
      }
    } elseif ($inLib -and $sub.Count -eq 1) {
      $kind = 'movie'
    } else {
      continue
    }
    $info = $disk.folders[$rel]
    $ty = Get-FolderTitleYear $info.name
    $movies.Add([pscustomobject]@{
      rel = $rel
      name = $info.name
      kind = $kind
      letter = $letter
      title = $ty.title
      year = $ty.year
      imdb = Get-ImdbFromText $info.name
      videoCount = $info.videos.Count
      videos = @($info.videos)
      hasPoster = [bool]$info.hasPoster
    }) | Out-Null
  }
  return @($movies)
}

function Get-ParentRel([string]$file) {
  if ([string]::IsNullOrWhiteSpace($file)) { return '' }
  $norm = $file -replace '/', '\'
  $dir = [IO.Path]::GetDirectoryName($norm)
  $rel = Normalize-Rel $dir
  if ($rel -match '^(.*\\[^\\]+)\\subs$') { $rel = $Matches[1] }
  return $rel
}

function Compare-Four($plex, $radarr, $tmm, $disk, [string]$reportPath, $totalSw, $splits) {
  $bag = @{}
  $movieFolders = @(Get-MovieFolders $disk)
  $diskByRel = @{}
  $diskMovieImdb = @{}
  foreach ($f in $movieFolders) {
    $diskByRel[$f.rel] = $f
    if ($f.imdb) {
      if (-not $diskMovieImdb.ContainsKey($f.imdb)) { $diskMovieImdb[$f.imdb] = New-Object System.Collections.Generic.List[object] }
      $diskMovieImdb[$f.imdb].Add($f) | Out-Null
    }
  }

  $plexByFolder = @{}
  $plexImdb = @{}
  if ($plex.ok) {
    $seenKey = @{}
    foreach ($r in $plex.rows) {
      $file = [string]$r.file
      $folderRel = Get-ParentRel $file
      $imdb = ([string]$r.imdb).ToLowerInvariant()
      if (-not $imdb) { $imdb = Get-ImdbFromText $folderRel }
      $item = [pscustomobject]@{
        title = [string]$r.plexTitle
        year = [string]$r.year
        imdb = $imdb
        folder = $folderRel
        file = $file
        comedy = [bool]($ComPrefix -and $folderRel -like ($ComPrefix + '\*'))
      }
      if ($folderRel -and -not $plexByFolder.ContainsKey($folderRel)) { $plexByFolder[$folderRel] = $item }
      if ($imdb -and -not $plexImdb.ContainsKey($imdb)) { $plexImdb[$imdb] = $item }
      $rk = [string]$r.ratingKey
      if (-not $seenKey.ContainsKey($rk)) {
        $seenKey[$rk] = $true
        $fc = 0
        [void][int]::TryParse([string]$r.fileCount, [ref]$fc)
        if ($fc -gt 1) {
          Add-Issue $bag 'plexMulti' ($r.plexTitle + ' (' + $r.year + ') fileCount=' + $r.fileCount + ' ' + $folderRel)
        }
      }
      if (-not $file) {
        Add-Issue $bag 'plexNoFile' ($r.plexTitle + ' (' + $r.year + ')')
      } elseif ($folderRel -and -not $diskByRel.ContainsKey($folderRel) -and -not $disk.folders.ContainsKey($folderRel)) {
        Add-Issue $bag 'plexNotOnDisk' ($r.plexTitle + ' (' + $r.year + ') ' + $folderRel)
      }
    }
  }

  $radarrByFolder = @{}
  $radarrImdb = @{}
  if ($radarr.ok) {
    foreach ($r in $radarr.rows) {
      $folderRel = Normalize-Rel ([string]$r.path)
      $imdb = ([string]$r.imdbId).ToLowerInvariant()
      $item = [pscustomobject]@{
        title = [string]$r.title
        year = [string]$r.year
        imdb = $imdb
        folder = $folderRel
        hasFile = [string]$r.hasFile
        filePath = [string]$r.filePath
      }
      if ($folderRel) { $radarrByFolder[$folderRel] = $item }
      if ($imdb) {
        if (-not $radarrImdb.ContainsKey($imdb)) { $radarrImdb[$imdb] = New-Object System.Collections.Generic.List[object] }
        $radarrImdb[$imdb].Add($item) | Out-Null
      }
    }
  }

  $tmmByFolder = @{}
  $tmmImdb = @{}
  if ($tmm.ok) {
    foreach ($r in $tmm.rows) {
      $folderRel = Normalize-Rel ([string]$r.path)
      $imdb = ([string]$r.imdb).ToLowerInvariant()
      if (-not $imdb) { $imdb = Get-ImdbFromText $folderRel }
      $item = [pscustomobject]@{
        title = [string]$r.title
        year = [string]$r.year
        imdb = $imdb
        folder = $folderRel
      }
      if ($folderRel) { $tmmByFolder[$folderRel] = $item }
      if ($imdb) { $tmmImdb[$imdb] = $item }
    }
  }

  $polanskiSkipped = 0
  foreach ($f in $movieFolders) {
    if ($f.kind -eq 'root-leftover') {
      Add-Issue $bag 'rootLeftover' ($f.name + '  videos=' + $f.videoCount)
    }
    if ($f.videoCount -eq 0 -and $f.kind -ne 'root-leftover') {
      Add-Issue $bag 'noVideo' ($f.kind + '  ' + $f.name)
    }
    if ($f.videoCount -ge 2) {
      $names = (@($f.videos) | ForEach-Object { $_.name }) -join ' | '
      Add-Issue $bag 'twoVideos' ($f.name + '  [' + $f.videoCount + '] ' + $names)
    }
    foreach ($v in @($f.videos)) {
      if (Test-MultiPart $v.name) { Add-Issue $bag 'multiPart' ($f.name + '  ' + $v.name) }
    }
    if ($f.videoCount -gt 0 -and -not $f.hasPoster) {
      Add-Issue $bag 'noPoster' ($f.kind + '  ' + $f.name)
    }
    if ($f.kind -eq 'movie') {
      if ($plex.ok -and -not $plexByFolder.ContainsKey($f.rel)) {
        if ($f.imdb -and $plexImdb.ContainsKey($f.imdb)) {
          Add-Issue $bag 'diskPlexPath' ($f.name + '  IMDb ' + $f.imdb + ' is in Plex under ' + $plexImdb[$f.imdb].folder)
        } else {
          Add-Issue $bag 'diskNotPlex' $f.name
        }
      }
      if ($radarr.ok -and -not $radarrByFolder.ContainsKey($f.rel)) {
        if (Test-Polanski $f.title) { $polanskiSkipped++ }
        elseif ($f.imdb -and $radarrImdb.ContainsKey($f.imdb)) {
          Add-Issue $bag 'diskRadarrPath' ($f.name + '  IMDb ' + $f.imdb + ' is in Radarr under ' + $radarrImdb[$f.imdb][0].folder)
        } else {
          Add-Issue $bag 'diskNotRadarr' $f.name
        }
      }
      if ($tmm.ok -and -not $tmmByFolder.ContainsKey($f.rel)) {
        if ($f.imdb -and $tmmImdb.ContainsKey($f.imdb)) {
          Add-Issue $bag 'diskTmmPath' ($f.name + '  IMDb ' + $f.imdb + ' is in TMM under ' + $tmmImdb[$f.imdb].folder)
        } else {
          Add-Issue $bag 'diskNotTmm' $f.name
        }
      }
      if ($radarr.ok -and $radarrByFolder.ContainsKey($f.rel)) {
        $rr = $radarrByFolder[$f.rel]
        if ($f.imdb -and $rr.imdb -and $f.imdb -ne $rr.imdb) {
          Add-Issue $bag 'imdbMismatch' ('folder ' + $f.imdb + ' vs Radarr ' + $rr.imdb + '  ' + $f.name)
        }
        $has = ($rr.hasFile -eq 'True' -or $rr.hasFile -eq 'true')
        if (-not $has -and $f.videoCount -gt 0) {
          Add-Issue $bag 'radarrMissingFile' ($rr.title + ' (' + $rr.year + ') Radarr hasFile=False but folder has ' + $f.videoCount + ' video(s)')
        }
        if ($has -and $f.videoCount -eq 0) {
          Add-Issue $bag 'radarrFileGone' ($rr.title + ' (' + $rr.year + ') Radarr hasFile=True but folder has no video')
        }
        if ($rr.filePath) {
          $fileRel = Normalize-Rel $rr.filePath
          if (-not $disk.fileSet.Contains($fileRel)) {
            Add-Issue $bag 'radarrPathMissing' ($rr.title + '  ' + $rr.filePath)
          }
        }
      }
      if ($plex.ok -and $plexByFolder.ContainsKey($f.rel)) {
        $pp = $plexByFolder[$f.rel]
        if ($f.imdb -and $pp.imdb -and $f.imdb -ne $pp.imdb) {
          Add-Issue $bag 'imdbMismatch' ('folder ' + $f.imdb + ' vs Plex ' + $pp.imdb + '  ' + $f.name)
        }
      }
      if ($tmm.ok -and $tmmByFolder.ContainsKey($f.rel)) {
        $tt = $tmmByFolder[$f.rel]
        if ($f.imdb -and $tt.imdb -and $f.imdb -ne $tt.imdb) {
          Add-Issue $bag 'imdbMismatch' ('folder ' + $f.imdb + ' vs TMM ' + $tt.imdb + '  ' + $f.name)
        }
      }
    } elseif ($f.kind -eq 'comedy') {
      if ($plex.ok -and -not $plexByFolder.ContainsKey($f.rel)) {
        Add-Issue $bag 'comedyNotPlex' $f.name
      }
    }
  }

  foreach ($name in @($disk.rootChildren)) {
    if (-not $UseLetterFolders) { break }
    if ($LetterNames -contains $name.ToLowerInvariant()) { continue }
    $already = $false
    if ($bag.ContainsKey('rootLeftover')) {
      foreach ($line in $bag['rootLeftover']) { if ($line -like ($name + '*')) { $already = $true; break } }
    }
    if (-not $already) { Add-Issue $bag 'rootLeftover' $name }
  }

  $comedyNames = @{}
  $comedyPrefixes = @{}
  foreach ($f in $movieFolders) {
    if ($f.kind -eq 'comedy') {
      $comedyNames[$f.name.ToLowerInvariant()] = $true
      if ($f.name -match '^(.+?) - ') { $comedyPrefixes[$Matches[1].ToLowerInvariant()] = $true }
    }
  }
  foreach ($f in $movieFolders) {
    if ($f.kind -ne 'movie' -and $f.kind -ne 'root-leftover') { continue }
    $hit = $false
    if ($comedyNames.ContainsKey($f.name.ToLowerInvariant())) { $hit = $true }
    elseif ($f.name -match '^(.+?) - ') {
      if ($comedyPrefixes.ContainsKey($Matches[1].ToLowerInvariant())) { $hit = $true }
    }
    if ($hit) { Add-Issue $bag 'comedyInMovies' $f.name }
  }

  foreach ($imdb in @($diskMovieImdb.Keys)) {
    $list = @($diskMovieImdb[$imdb])
    if ($list.Count -gt 1) {
      $names = ($list | ForEach-Object { $_.name }) -join ' | '
      Add-Issue $bag 'dupImdb' ($imdb + '  ' + $names)
    }
  }

  if ($radarr.ok) {
    foreach ($r in $radarr.rows) {
      $folderRel = Normalize-Rel ([string]$r.path)
      if (-not $folderRel) {
        Add-Issue $bag 'radarrNoPath' ([string]$r.title + ' (' + [string]$r.year + ')')
        continue
      }
      if ($diskByRel.ContainsKey($folderRel)) { continue }
      if ($disk.folders.ContainsKey($folderRel)) { continue }
      if (Test-Polanski ([string]$r.title)) { $polanskiSkipped++; continue }
      Add-Issue $bag 'radarrNotOnDisk' ([string]$r.title + ' (' + [string]$r.year + ')  ' + $folderRel)
    }
  }

  if ($tmm.ok) {
    foreach ($r in $tmm.rows) {
      $folderRel = Normalize-Rel ([string]$r.path)
      if (-not $folderRel) { continue }
      if ($diskByRel.ContainsKey($folderRel)) { continue }
      if ($disk.folders.ContainsKey($folderRel)) { continue }
      Add-Issue $bag 'tmmNotOnDisk' ([string]$r.title + ' (' + [string]$r.year + ')  ' + $folderRel)
    }
  }

  if ($plex.ok -and $radarr.ok) {
    foreach ($imdb in @($plexImdb.Keys)) {
      $p = $plexImdb[$imdb]
      if ($p.comedy) { continue }
      if (-not $radarrImdb.ContainsKey($imdb)) {
        if (Test-Polanski $p.title) { $polanskiSkipped++; continue }
        Add-Issue $bag 'plexNotRadarr' ($p.title + ' (' + $p.year + ') ' + $imdb)
      }
    }
    foreach ($imdb in @($radarrImdb.Keys)) {
      if (-not $plexImdb.ContainsKey($imdb)) {
        $r = $radarrImdb[$imdb][0]
        if (Test-Polanski $r.title) { $polanskiSkipped++; continue }
        Add-Issue $bag 'radarrNotPlex' ($r.title + ' (' + $r.year + ') ' + $imdb)
      }
    }
  }

  $lines = New-Object System.Collections.Generic.List[string]
  $lines.Add('NOTFLIX FOUR-WAY COMPARE') | Out-Null
  $lines.Add(('Written ' + (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'))) | Out-Null
  $lines.Add(('Total time ' + (Format-Span $totalSw.Elapsed))) | Out-Null
  $lines.Add('') | Out-Null
  $lines.Add('SOURCES') | Out-Null
  $lines.Add(('  Plex library      : ' + $(if ($plex.ok) { [string]$plex.count + ' rows' } else { 'FAILED - ' + $plex.note }))) | Out-Null
  $lines.Add(('  tinyMediaManager  : ' + $(if ($tmm.ok) { [string]$tmm.count + ' rows  template ' + $tmm.template } else { 'FAILED - ' + $tmm.note }))) | Out-Null
  $lines.Add(('  Radarr            : ' + $(if ($radarr.ok) { [string]$radarr.count + ' movies' } else { 'FAILED - ' + $radarr.note }))) | Out-Null
  $lines.Add(('  Disk listing      : ' + $(if ($disk.ok) { [string]$disk.fileCount + ' files, ' + [string]$disk.videoCount + ' videos' } else { 'FAILED - ' + $disk.note }))) | Out-Null
  $lines.Add(('  Movie folders     : ' + @($movieFolders | Where-Object { $_.kind -eq 'movie' }).Count)) | Out-Null
  $lines.Add(('  Comedy Specials   : ' + @($movieFolders | Where-Object { $_.kind -eq 'comedy' }).Count + '  (not expected in Radarr or TMM)')) | Out-Null
  $lines.Add(('  Polanski skipped  : ' + $polanskiSkipped + '  (deliberately removed, not flagged as missing)')) | Out-Null
  $lines.Add('') | Out-Null
  $lines.Add('SPLITS') | Out-Null
  foreach ($s in $splits) { $lines.Add(('  ' + $s)) | Out-Null }
  $lines.Add('') | Out-Null
  $lines.Add('DISCREPANCIES') | Out-Null
  Write-Section $lines $bag 'diskNotPlex' 'On disk, not in Plex'
  Write-Section $lines $bag 'diskPlexPath' 'On disk, Plex has the IMDb under another folder'
  Write-Section $lines $bag 'plexNotOnDisk' 'In Plex, folder not on disk'
  Write-Section $lines $bag 'plexNoFile' 'Plex item with no file path'
  Write-Section $lines $bag 'diskNotRadarr' 'On disk, not in Radarr'
  Write-Section $lines $bag 'diskRadarrPath' 'On disk, Radarr has the IMDb under another folder'
  Write-Section $lines $bag 'radarrNotOnDisk' 'In Radarr, folder not on disk'
  Write-Section $lines $bag 'radarrMissingFile' 'Radarr says missing, disk has video'
  Write-Section $lines $bag 'radarrFileGone' 'Radarr says has file, disk has no video'
  Write-Section $lines $bag 'radarrPathMissing' 'Radarr file path not on disk'
  Write-Section $lines $bag 'diskNotTmm' 'On disk, not in tinyMediaManager'
  Write-Section $lines $bag 'diskTmmPath' 'On disk, TMM has the IMDb under another folder'
  Write-Section $lines $bag 'tmmNotOnDisk' 'In tinyMediaManager, folder not on disk'
  Write-Section $lines $bag 'plexNotRadarr' 'In Plex, IMDb not in Radarr'
  Write-Section $lines $bag 'radarrNotPlex' 'In Radarr, IMDb not in Plex'
  Write-Section $lines $bag 'imdbMismatch' 'IMDb differs between folder name and an app'
  Write-Section $lines $bag 'dupImdb' 'Same IMDb in more than one disk folder'
  Write-Section $lines $bag 'twoVideos' 'Two or more video files in one folder'
  Write-Section $lines $bag 'multiPart' 'Multi-part file names'
  Write-Section $lines $bag 'noPoster' 'Movie folder missing poster.jpg'
  Write-Section $lines $bag 'noVideo' 'Movie folder with no video file'
  Write-Section $lines $bag 'comedyInMovies' ('Comedy specials under ' + $LibLabel)
  Write-Section $lines $bag 'comedyNotPlex' ($ComLabel + ' folder not in Plex')
  Write-Section $lines $bag 'rootLeftover' ('Leftover items at the root of ' + $LibLabel)
  Write-Section $lines $bag 'plexMulti' 'Plex items with more than one file'
  if ($disk.errors.Count -gt 0) {
    $lines.Add(('Listing errors: ' + $disk.errors.Count)) | Out-Null
    $n = [Math]::Min($ListCap, $disk.errors.Count)
    for ($i = 0; $i -lt $n; $i++) { $lines.Add(('  ' + $disk.errors[$i])) | Out-Null }
    $lines.Add('') | Out-Null
  }
  $lines.Add('Notes: Comedy specials (when comedyPath or compare.comedyFolder is set) are compared with Plex and disk only. Listing uses the configured movies root. Video files are counted from the filesystem, so a dir date of ? is not an issue.') | Out-Null
  $text = ($lines -join [Environment]::NewLine) + [Environment]::NewLine
  [IO.File]::WriteAllText($reportPath, $text, [Text.UTF8Encoding]::new($false))
  [IO.File]::WriteAllText($LatestReport, $text, [Text.UTF8Encoding]::new($false))
  return $lines
}

function Show-Report([string]$path) {
  if (-not (Test-Path -LiteralPath $path)) {
    Write-Host '  No report yet.' -ForegroundColor Yellow
    return
  }
  Write-Host ''
  Get-Content -LiteralPath $path | ForEach-Object {
    $c = 'Gray'
    if ($_ -match 'FAILED') { $c = 'Red' }
    elseif ($_ -match ':\s+[1-9]') { $c = 'Yellow' }
    elseif ($_ -match '^(NOTFLIX|SOURCES|SPLITS|DISCREPANCIES)') { $c = 'Cyan' }
    Write-Host $_ -ForegroundColor $c
  }
}

function Invoke-Compare {
  if (-not $MoviesUnc) {
    Write-Host ''
    Write-Host '  No movie library is configured.' -ForegroundColor Yellow
    Write-Host '  Copy notflix_tools_config.example.json to notflix_tools_config.json and set libraryPath.' -ForegroundColor Yellow
    return
  }
  $totalSw = [Diagnostics.Stopwatch]::StartNew()
  $stamp = Get-Date -Format 'yyyyMMdd_HHmmss'
  $runDir = Join-Path $OutRoot ('runs\' + $stamp)
  New-Item -ItemType Directory -Path $runDir -Force | Out-Null
  $splits = New-Object System.Collections.Generic.List[string]

  Write-Host ''
  Write-Banner 'NOTFLIX FOUR-WAY COMPARE'
  Write-Host '  Read-only. Pulls and comparison run on this PC.' -ForegroundColor Gray
  Write-Host ('  Output: ' + $runDir) -ForegroundColor Gray
  Write-Host ''

  Write-Host '[1/5] Plex movie library' -ForegroundColor White
  $sw = [Diagnostics.Stopwatch]::StartNew()
  while ($true) {
    $plex = Export-Plex (Join-Path $runDir 'plex_library.csv')
    if ($plex.ok) { break }
    $choice = Ask-NotflixError ('Plex export failed: ' + $plex.note)
    if ($choice -eq 'R') { continue }
    if ($choice -eq 'M') { Write-Host '  Stopped. Returning to the menu.' -ForegroundColor Yellow; return }
    break
  }
  $sw.Stop()
  $splits.Add(('Plex ' + (Format-Span $sw.Elapsed))) | Out-Null
  Write-Split 'Plex done' $sw $totalSw

  Write-Host '[2/5] tinyMediaManager export' -ForegroundColor White
  $sw = [Diagnostics.Stopwatch]::StartNew()
  while ($true) {
    $tmm = Export-Tmm (Join-Path $runDir 'tmm_raw') (Join-Path $runDir 'tmm_export.csv')
    if ($tmm.ok) { break }
    $choice = Ask-NotflixError ('TMM export failed: ' + $tmm.note)
    if ($choice -eq 'R') { continue }
    if ($choice -eq 'M') { Write-Host '  Stopped. Returning to the menu.' -ForegroundColor Yellow; return }
    break
  }
  $sw.Stop()
  $splits.Add(('TMM ' + (Format-Span $sw.Elapsed))) | Out-Null
  Write-Split 'TMM done' $sw $totalSw

  Write-Host '[3/5] Radarr export' -ForegroundColor White
  $sw = [Diagnostics.Stopwatch]::StartNew()
  while ($true) {
    $radarr = Export-Radarr (Join-Path $runDir 'radarr_export.csv')
    if ($radarr.ok) { break }
    $choice = Ask-NotflixError ('Radarr export failed: ' + $radarr.note)
    if ($choice -eq 'R') { continue }
    if ($choice -eq 'M') { Write-Host '  Stopped. Returning to the menu.' -ForegroundColor Yellow; return }
    break
  }
  $sw.Stop()
  $splits.Add(('Radarr ' + (Format-Span $sw.Elapsed))) | Out-Null
  Write-Split 'Radarr done' $sw $totalSw

  Write-Host '[4/5] Disk listing' -ForegroundColor White
  Write-Host ('  ' + $MoviesUnc) -ForegroundColor DarkGray
  $sw = [Diagnostics.Stopwatch]::StartNew()
  while ($true) {
    $disk = Get-DiskInventory (Join-Path $runDir 'disk_listing.csv')
    if ($disk.ok -and $disk.errors.Count -eq 0) { break }
    $why = if (-not $disk.ok) { $disk.note } else { ([string]$disk.errors.Count + ' folder(s) could not be listed') }
    $choice = Ask-NotflixError ('Disk listing problem: ' + $why)
    if ($choice -eq 'R') { continue }
    if ($choice -eq 'M') { Write-Host '  Stopped. Returning to the menu.' -ForegroundColor Yellow; return }
    break
  }
  $sw.Stop()
  $splits.Add(('Disk ' + (Format-Span $sw.Elapsed))) | Out-Null
  Write-Split 'Disk done' $sw $totalSw

  Write-Host '[5/5] Compare' -ForegroundColor White
  $sw = [Diagnostics.Stopwatch]::StartNew()
  $reportPath = Join-Path $runDir 'report.txt'
  $null = Compare-Four $plex $radarr $tmm $disk $reportPath $totalSw $splits
  $sw.Stop()
  $splits.Add(('Compare ' + (Format-Span $sw.Elapsed))) | Out-Null
  Write-Split 'Compare done' $sw $totalSw

  Write-Host ''
  Write-Host '================ COMPARE FINISHED ================' -ForegroundColor Cyan
  Write-Host ('  Plex    : ' + $(if ($plex.ok) { $plex.count } else { 'failed' })) -ForegroundColor $(if ($plex.ok) { 'Green' } else { 'Red' })
  Write-Host ('  TMM     : ' + $(if ($tmm.ok) { $tmm.count } else { 'failed' })) -ForegroundColor $(if ($tmm.ok) { 'Green' } else { 'Red' })
  Write-Host ('  Radarr  : ' + $(if ($radarr.ok) { $radarr.count } else { 'failed' })) -ForegroundColor $(if ($radarr.ok) { 'Green' } else { 'Red' })
  Write-Host ('  Disk    : ' + $(if ($disk.ok) { ([string]$disk.videoCount + ' videos') } else { 'failed' })) -ForegroundColor $(if ($disk.ok) { 'Green' } else { 'Red' })
  Write-Host ('  Time    : ' + (Format-Span $totalSw.Elapsed)) -ForegroundColor Cyan
  Write-Host ('  Report  : ' + $LatestReport) -ForegroundColor Gray
  Write-Host '==================================================' -ForegroundColor Cyan
  Show-Report $reportPath
}

function Show-Menu {
  $menuStatus = ''
  $clearMenu = $true
  while ($true) {
    if ($clearMenu) { try { Clear-Host } catch {} }
    $clearMenu = $true
    Write-Banner 'NOTFLIX FOUR-WAY COMPARE'
    if ($menuStatus) {
      Write-Host ('  ' + $menuStatus) -ForegroundColor Yellow
      Write-Host '----------------------------------------------------------------' -ForegroundColor DarkGray
    }
    Write-Host '  [1] Run four-way compare (Plex, TMM, Radarr, disk)' -ForegroundColor White
    Write-Host '  [2] View last report' -ForegroundColor White
    Write-Host '  [Q] Quit' -ForegroundColor Gray
    Write-Host '================================================================' -ForegroundColor Cyan
    $menuStatus = ''
    $choice = (Read-Host 'Choice').Trim().ToUpper()
    if ($choice -eq '1') {
      Invoke-Compare
      $clearMenu = $false
    } elseif ($choice -eq '2') {
      Show-Report $LatestReport
      $clearMenu = $false
    } elseif ($choice -eq 'Q') {
      break
    } else {
      $menuStatus = 'Unknown choice: ' + $choice
    }
  }
}

try { $Host.UI.RawUI.WindowTitle = 'Notflix Four-Way Compare' } catch {}

if ($LastReport) {
  Show-Report $LatestReport
  exit 0
}
if ($Run) {
  Invoke-Compare
  exit 0
}
Show-Menu
