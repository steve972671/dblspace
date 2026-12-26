$scriptDirForPrompt = Split-Path -Parent $MyInvocation.MyCommand.Path
. (Join-Path $scriptDirForPrompt 'Notflix_ErrorPrompt.ps1')
$Host.UI.RawUI.WindowTitle = 'Notflix Movies Non-Destructive Backup (Robocopy)'
# Public build: paths come from notflix_tools_config.json next to this script
# (copy notflix_tools_config.example.json to notflix_tools_config.json and edit it).
# backup.sourceMovies   movie library root that holds the letter folders (required)
# backup.destination    single backup folder; used for every section unless a split destination is set
# backup.destinationAS / destinationTZ / destinationNumbers / destinationComedy
#                       optional split destinations (a library backed up across several drives)
# backup.numbersFolder  optional folder of titles starting with a number (default 123456789); skipped if missing
# backup.sourceComedy / backup.destinationComedy
#                       optional comedy specials folder and its backup; comedy is skipped when sourceComedy is empty
$toolsCfgPath = Join-Path $scriptDirForPrompt 'notflix_tools_config.json'
$bk = $null
$libraryPathCfg = ''
$comedyPathCfg = ''
if (Test-Path -LiteralPath $toolsCfgPath) {
  try {
    $toolsCfg = Get-Content -LiteralPath $toolsCfgPath -Raw -Encoding UTF8 | ConvertFrom-Json
    if ($toolsCfg.libraryPath) { $libraryPathCfg = [string]$toolsCfg.libraryPath }
    if ($toolsCfg.comedyPath) { $comedyPathCfg = [string]$toolsCfg.comedyPath }
    if ($toolsCfg.backup) { $bk = $toolsCfg.backup }
  } catch {
    Write-Host ('WARNING: Could not parse ' + $toolsCfgPath + '.') -ForegroundColor Yellow
  }
}
function Get-BkValue([string]$name) {
  if ($bk -and $bk.PSObject.Properties[$name] -and $bk.$name) { return ([string]$bk.$name).TrimEnd('\') }
  return ''
}
$srcM = Get-BkValue 'sourceMovies'
if (-not $srcM) { $srcM = $libraryPathCfg.TrimEnd('\') }
$numbersFolder = Get-BkValue 'numbersFolder'
if (-not $numbersFolder -and -not ($bk -and $bk.PSObject.Properties['numbersFolder'])) { $numbersFolder = '123456789' }
$srcNum = if ($srcM -and $numbersFolder) { Join-Path $srcM $numbersFolder } else { '' }
$srcCom = Get-BkValue 'sourceComedy'
if (-not $srcCom) { $srcCom = $comedyPathCfg.TrimEnd('\') }
$dstOne = Get-BkValue 'destination'
$dstAS  = Get-BkValue 'destinationAS'
$dstTZ  = Get-BkValue 'destinationTZ'
$dstNum = Get-BkValue 'destinationNumbers'
$dstCom = Get-BkValue 'destinationComedy'
if (-not $dstAS -and $dstOne) { $dstAS = $dstOne }
if (-not $dstTZ -and $dstOne) { $dstTZ = $dstOne }
if (-not $dstNum -and $dstOne -and $numbersFolder) { $dstNum = Join-Path $dstOne $numbersFolder }
if (-not $dstCom -and $dstOne -and $srcCom) { $dstCom = Join-Path $dstOne (Split-Path -Leaf $srcCom) }
$useNumbers = [bool]($srcNum -and (Test-Path -LiteralPath $srcNum))
$useComedy  = [bool]$srcCom
$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$log    = Join-Path $scriptDir "Backup_Notflix_Movies.log"
$baseOpts = @('/E','/XO','/FFT','/MT:16','/R:2','/W:5','/COPY:DT','/DCOPY:T','/NDL','/NP','/NJH')
$manual = $true
$asLetters = @('a','b','c','d','e','f','g','h','i','j','k','l','m','n','o','p','q','r','s')
$tzLetters = @('t','u','v','w','x','y','z')

function Get-Pairs($mode, $ltr) {
  $p = [Collections.Generic.List[hashtable]]::new()
  if ($mode -in @('ALL','AS'))  { foreach ($c in $asLetters) { $p.Add(@{l=$c; s="$srcM\$c"; d="$dstAS\$c"}) } }
  if ($mode -in @('ALL','TZ'))  { foreach ($c in $tzLetters) { $p.Add(@{l=$c; s="$srcM\$c"; d="$dstTZ\$c"}) } }
  if ($mode -in @('ALL','NUM') -and $useNumbers) { $p.Add(@{l=$numbersFolder; s=$srcNum; d=$dstNum}) }
  if ($mode -in @('ALL','COM') -and $useComedy) { $p.Add(@{l='Comedy Specials'; s=$srcCom; d=$dstCom}) }
  if ($mode -eq 'LTR' -and $ltr) {
    $c = $ltr.ToLower().Substring(0,1)
    $d = if ($tzLetters -contains $c) { "$dstTZ\$c" } else { "$dstAS\$c" }
    $p.Add(@{l=$c; s="$srcM\$c"; d=$d})
  }
  return $p
}


function Test-BackupPathReady([string]$path, [string]$what) {
  if (Test-Path -LiteralPath $path) { return $true }
  if ($what -eq 'Destination') {
    $parent = Split-Path -Parent $path
    if ($parent -and (Test-Path -LiteralPath $parent)) { return $true }
  }
  return $false
}

function Confirm-BackupPath([string]$path, [string]$what) {
  while (-not (Test-BackupPathReady $path $what)) {
    $choice = Ask-NotflixError ($what + " not reachable: " + $path)
    if ($choice -eq 'R') { continue }
    if ($choice -eq 'S') { return 'skip' }
    return 'menu'
  }
  return 'ok'
}

function Invoke-BackupCopy([string[]]$roboArgs) {
  while ($true) {
    & robocopy @roboArgs
    $code = $LASTEXITCODE
    if ($code -lt 8) { return 'ok' }
    $choice = Ask-NotflixError ("Robocopy failed with exit code " + $code)
    if ($choice -eq 'R') { continue }
    if ($choice -eq 'S') { return 'skip' }
    return 'menu'
  }
}

function Test-BackupConfigured {
  if (-not $srcM) {
    Write-Host "`nNo movie library is configured for backup." -ForegroundColor Yellow
    Write-Host "Copy notflix_tools_config.example.json to notflix_tools_config.json and set libraryPath (or backup.sourceMovies)." -ForegroundColor Yellow
    return $false
  }
  if (-not ($dstAS -or $dstTZ -or $dstOne)) {
    Write-Host "`nNo backup destination is configured." -ForegroundColor Yellow
    Write-Host "Set backup.destination (or the split backup.destinationAS / destinationTZ) in notflix_tools_config.json." -ForegroundColor Yellow
    return $false
  }
  return $true
}

function Run-Backup($pairs, $dryRun) {
  if (-not (Test-BackupConfigured)) { return }
  if (@($pairs).Count -eq 0) { Write-Host "`nNothing to back up for that choice (section not configured or not found)." -ForegroundColor Yellow; return }
  "=== Run started $(Get-Date) Manual=$manual Dry=$dryRun ===" | Set-Content $log -Encoding UTF8
  $script:backupSkippedMissing = 0
  if (-not $manual -or $dryRun) {
    foreach ($x in $pairs) {
      $srcState = Confirm-BackupPath $x.s 'Source'
      if ($srcState -eq 'menu') { Write-Host 'Stopped. Returning to the menu.' -ForegroundColor Yellow; return }
      if ($srcState -eq 'skip') { $script:backupSkippedMissing++; Write-Host ("  Skipped missing source: " + $x.s) -ForegroundColor Yellow; continue }
      $dstState = Confirm-BackupPath $x.d 'Destination'
      if ($dstState -eq 'menu') { Write-Host 'Stopped. Returning to the menu.' -ForegroundColor Yellow; return }
      if ($dstState -eq 'skip') { $script:backupSkippedMissing++; Write-Host ("  Skipped missing destination: " + $x.d) -ForegroundColor Yellow; continue }
      Write-Host "`n[$($x.l)] $($x.s) -> $($x.d)" -ForegroundColor Cyan
      $args = @($x.s, $x.d) + $baseOpts + @('/TEE', "/LOG+:$log")
      if ($dryRun) { $args += '/L' }
      $copyState = Invoke-BackupCopy $args
      if ($copyState -eq 'menu') { Write-Host 'Stopped. Returning to the menu.' -ForegroundColor Yellow; return }
    }
    if ($script:backupSkippedMissing -gt 0) {
      Write-Host ("`nFinished, but " + $script:backupSkippedMissing + " source or destination path(s) were skipped because they were not reachable.") -ForegroundColor Yellow
    }
    return
  }

  Write-Host "`nScanning $($pairs.Count) section(s) for new/updated folders (dry-run)..." -ForegroundColor Yellow
  $sw = [Diagnostics.Stopwatch]::StartNew()
  $groups = [ordered]@{}
  $scanIdx = 0
  foreach ($x in $pairs) {
    $scanIdx++
    $srcState = Confirm-BackupPath $x.s 'Source'
    if ($srcState -eq 'menu') { Write-Host 'Stopped. Returning to the menu.' -ForegroundColor Yellow; return }
    if ($srcState -eq 'skip') { $script:backupSkippedMissing++; Write-Host (" skipped, not reachable") -ForegroundColor Yellow; continue }
    $dstState = Confirm-BackupPath $x.d 'Destination'
    if ($dstState -eq 'menu') { Write-Host 'Stopped. Returning to the menu.' -ForegroundColor Yellow; return }
    if ($dstState -eq 'skip') { $script:backupSkippedMissing++; Write-Host (" skipped, destination not reachable") -ForegroundColor Yellow; continue }
    $before = $groups.Count
    Write-Host ("  [{0}/{1}] Scanning {2}..." -f $scanIdx, $pairs.Count, $x.l) -NoNewline -ForegroundColor DarkGray
    $sRoot = $x.s.TrimEnd('\'); $dRoot = $x.d.TrimEnd('\')
    $lines = & robocopy $sRoot $dRoot /L /E /XO /FFT /MT:16 /R:1 /W:2 /NC /NS /NDL /NP /NJH /NJS /FP
    foreach ($ln in $lines) {
      $fp = $ln.Trim()
      if (-not $fp -or -not $fp.StartsWith($sRoot, [StringComparison]::OrdinalIgnoreCase)) { continue }
      $rel = $fp.Substring($sRoot.Length).TrimStart('\')
      $top = ($rel.Split('\'))[0]
      if (-not $top) { continue }
      $isRootFile = -not $rel.Contains('\')
      $key = "$($x.l)\$top"
      if (-not $groups.Contains($key)) {
        $groups[$key] = @{
          label = $key
          src   = if ($isRootFile) { $sRoot } else { "$sRoot\$top" }
          dst   = if ($isRootFile) { $dRoot } else { "$dRoot\$top" }
          file  = if ($isRootFile) { $top } else { $null }
          files = [Collections.Generic.List[string]]::new()
          bytes = [int64]0
        }
      }
      $groups[$key].files.Add($rel)
      try { $groups[$key].bytes += (Get-Item -LiteralPath $fp -EA SilentlyContinue).Length } catch {}
    }
    $foundHere = $groups.Count - $before
    if ($foundHere -gt 0) {
      Write-Host (" +{0} changed ({1:mm\:ss})" -f $foundHere, $sw.Elapsed) -ForegroundColor Green
    } else {
      Write-Host (" ok ({0:mm\:ss})" -f $sw.Elapsed) -ForegroundColor DarkGray
    }
  }
  $sw.Stop()

  if ($groups.Count -eq 0) {
    if ($script:backupSkippedMissing -gt 0) {
      Write-Host ("`nNothing copied, but " + $script:backupSkippedMissing + " path(s) were not reachable and were skipped. This is not an all-clear.") -ForegroundColor Yellow
    } else {
      Write-Host "`nAlready up to date - nothing to copy. (Scan time: $($sw.Elapsed.ToString('mm\:ss')))" -ForegroundColor Green
    }
    return
  }

  Write-Host "`nScan done in $($sw.Elapsed.ToString('mm\:ss')). Found $($groups.Count) folder(s) with new/updated files. Approve up front, then batch copy:" -ForegroundColor Green
  $approved = [Collections.Generic.List[hashtable]]::new()
  $idx = 0; $yesAll = $false; $skipped = 0
  foreach ($k in $groups.Keys) {
    $idx++; $g = $groups[$k]
    if ($yesAll) { $approved.Add($g); continue }
    $sz = if ($g.bytes -ge 1GB) { "{0:N2} GB" -f ($g.bytes/1GB) } else { "{0:N1} MB" -f ($g.bytes/1MB) }
    Write-Host "`n[$idx/$($groups.Count)] $($g.label)  ($($g.files.Count) file(s), $sz)" -ForegroundColor Cyan
    foreach ($f in ($g.files | Select-Object -First 6)) { Write-Host "  + $f" -ForegroundColor Gray }
    if ($g.files.Count -gt 6) { Write-Host "  ... and $($g.files.Count - 6) more" -ForegroundColor Gray }
    while ($true) {
      $ans = (Read-Host 'Approve? [Y]es / [N]o / [A]ll remaining / [Q]uit').Trim().ToUpper()
      if ($ans -eq 'Y') { $approved.Add($g); break }
      if ($ans -eq 'N') { $skipped++; break }
      if ($ans -eq 'A') { $yesAll = $true; $approved.Add($g); break }
      if ($ans -eq 'Q') { Write-Host "Canceled before copying." -ForegroundColor Yellow; return }
    }
  }

  if ($approved.Count -eq 0) { Write-Host "`nNothing approved - skipped all $skipped." -ForegroundColor Yellow; return }
  Write-Host "`nCopying $($approved.Count) approved folder(s) (skipped $skipped)..." -ForegroundColor Green
  $n = 0
  foreach ($g in $approved) {
    $n++
    Write-Host "`n[$n/$($approved.Count)] $($g.label)" -ForegroundColor Cyan
    $args = @($g.src, $g.dst)
    if ($g.file) { $args += $g.file }
    $args += ($baseOpts + @('/TEE', "/LOG+:$log"))
    $copyState = Invoke-BackupCopy $args
    if ($copyState -eq 'menu') { Write-Host 'Stopped. Returning to the menu.' -ForegroundColor Yellow; return }
  }
  Write-Host "`nBatch finished: Copied=$($approved.Count), Skipped=$skipped" -ForegroundColor Green
}

while ($true) {
  Clear-Host
  $mTag = if ($manual) { 'ON  (approve each folder up front)' } else { 'OFF (automatic copy)' }
  Write-Host '============================================================'
  Write-Host '  NOTFLIX MOVIES BACKUP (NON-DESTRUCTIVE - NEVER DELETES)'
  Write-Host "  Manual Approve Mode: $mTag" -ForegroundColor $(if ($manual) { 'Yellow' } else { 'Gray' })
  Write-Host '============================================================'
  Write-Host ('  [1] Run ALL (A-S, T-Z' + $(if ($useNumbers) { ', Numbers' } else { '' }) + $(if ($useComedy) { ', Comedy Specials' } else { '' }) + ')')
  Write-Host '  [2] Dry-run PREVIEW ALL (shows what would copy, changes nothing)'
  Write-Host '  [3] A-S only'
  Write-Host '  [4] T-Z only'
  if ($useNumbers) { Write-Host '  [5] Numbers only' }
  if ($useComedy) { Write-Host '  [6] Comedy Specials only' }
  Write-Host '  [7] Single letter only (e.g. a, f, w)'
  Write-Host '  [M] Toggle Manual / Automatic Mode'
  Write-Host '  [Q] Quit'
  Write-Host '============================================================'
  $ch = (Read-Host 'Choose an option').Trim().ToUpper()
  if ($ch -eq 'Q') { break }
  if ($ch -eq 'M') { $manual = -not $manual; continue }
  switch ($ch) {
    '1' { Run-Backup (Get-Pairs 'ALL' $null) $false }
    '2' { Run-Backup (Get-Pairs 'ALL' $null) $true }
    '3' { Run-Backup (Get-Pairs 'AS'  $null) $false }
    '4' { Run-Backup (Get-Pairs 'TZ'  $null) $false }
    '5' { Run-Backup (Get-Pairs 'NUM' $null) $false }
    '6' { Run-Backup (Get-Pairs 'COM' $null) $false }
    '7' { $l = Read-Host 'Enter letter (a-z)'; if ($l -match '^[a-zA-Z]') { Run-Backup (Get-Pairs 'LTR' $l) $false } }
    default { continue }
  }
  Write-Host "`nDone. Log: $log" -ForegroundColor Cyan
  Read-Host 'Press Enter to return to menu' | Out-Null
}