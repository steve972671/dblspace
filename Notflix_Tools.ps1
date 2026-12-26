# Notflix tools launcher. Calls the copies in this folder.
param(
  [switch]$RunCompare
)
$scriptDirForPrompt = Split-Path -Parent $MyInvocation.MyCommand.Path
. (Join-Path $scriptDirForPrompt 'Notflix_ErrorPrompt.ps1')

$ErrorActionPreference = 'Continue'
$here = Split-Path -Parent $MyInvocation.MyCommand.Path

function Write-Banner([string]$title) {
  Write-Host '================================================================' -ForegroundColor Cyan
  Write-Host ('  ' + $title) -ForegroundColor Cyan
  Write-Host '================================================================' -ForegroundColor Cyan
}

function Invoke-LocalScript([string]$name, [string[]]$extra) {
  $path = Join-Path $here $name
  if (-not (Test-Path -LiteralPath $path)) {
    Write-Host ('  Not in this folder: ' + $name) -ForegroundColor Red
    Write-Host ('  Expected: ' + $path) -ForegroundColor Yellow
    return
  }
  while ($true) {
    Write-Host ('  Starting ' + $name) -ForegroundColor Cyan
    try {
      if ($extra -and $extra.Count -gt 0) {
        & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $path @extra
      } else {
        & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $path
      }
      if ($LASTEXITCODE -and $LASTEXITCODE -ne 0) {
        $choice = Ask-NotflixError ($name + ' stopped with exit code ' + $LASTEXITCODE)
        if ($choice -eq 'R') { continue }
      }
    } catch {
      $choice = Ask-NotflixError ($name + ' failed: ' + $_.Exception.Message)
      if ($choice -eq 'R') { continue }
    }
    break
  }
}

function Invoke-Backup {
  $ps1 = Join-Path $here 'Backup_Notflix_Movies.ps1'
  $bat = Join-Path $here 'Backup_Notflix_Movies.bat'
  if (Test-Path -LiteralPath $ps1) {
    Invoke-LocalScript 'Backup_Notflix_Movies.ps1' @()
    return
  }
  if (Test-Path -LiteralPath $bat) {
    Write-Host '  Starting Backup_Notflix_Movies.bat' -ForegroundColor Cyan
    & cmd.exe /c ('"' + $bat + '"')
    return
  }
  Write-Host '  Backup script is not in this folder.' -ForegroundColor Yellow
  Write-Host '  Put Backup_Notflix_Movies.ps1 next to this launcher.' -ForegroundColor Gray
}

function Pause-Return {
  Write-Host ''
  Read-Host 'Press Enter to return to the menu' | Out-Null
}

function Show-Menu {
  $menuStatus = ''
  $clearMenu = $true
  while ($true) {
    if ($clearMenu) { try { Clear-Host } catch {} }
    $clearMenu = $true
    Write-Banner 'NOTFLIX TOOLS'
    if ($menuStatus) {
      Write-Host ('  ' + $menuStatus) -ForegroundColor Yellow
      Write-Host '----------------------------------------------------------------' -ForegroundColor DarkGray
    }
    Write-Host '  [1] Audio optimizer' -ForegroundColor White
    Write-Host '  [2] Backup' -ForegroundColor White
    Write-Host '  [3] Comparison' -ForegroundColor White
    Write-Host '  [4] Foreign subtitles and junk removal' -ForegroundColor White
    Write-Host '  [Q] Quit' -ForegroundColor Gray
    Write-Host '================================================================' -ForegroundColor Cyan
    $menuStatus = ''
    $choice = (Read-Host 'Choice').Trim().ToUpper()
    if ($choice -eq '1') {
      Invoke-LocalScript 'Notflix_Audio_Optimizer.ps1' @()
      Pause-Return
      $clearMenu = $true
    } elseif ($choice -eq '2') {
      Invoke-Backup
      Pause-Return
      $clearMenu = $true
    } elseif ($choice -eq '3') {
      Invoke-LocalScript 'Notflix_FourWay_Compare.ps1' @()
      Pause-Return
      $clearMenu = $true
    } elseif ($choice -eq '4') {
      $subStatus = ''
      while ($true) {
        try { Clear-Host } catch {}
        Write-Banner 'FOREIGN SUBTITLES AND JUNK REMOVAL'
        if ($subStatus) { Write-Host ('  ' + $subStatus) -ForegroundColor Yellow }
        Write-Host '  [1] Foreign subtitles, dry run' -ForegroundColor White
        Write-Host '  [2] Junk removal, dry run' -ForegroundColor White
        Write-Host '  [Q] Back' -ForegroundColor Gray
        Write-Host '================================================================' -ForegroundColor Cyan
        $subStatus = ''
        $sub = (Read-Host 'Choice').Trim().ToUpper()
        if ($sub -eq '1') {
          Write-Host '  Dry run. Nothing is deleted unless the script is given -Go.' -ForegroundColor Gray
          Invoke-LocalScript 'remove_foreign_subs.ps1' @()
          Pause-Return
        } elseif ($sub -eq '2') {
          Write-Host '  Dry run. Screenshots, junk txt, samples, and trailers. Nothing is deleted unless the script is given -Go.' -ForegroundColor Gray
          Invoke-LocalScript 'Notflix_Junk_Removal.ps1' @()
          Pause-Return
        } elseif ($sub -eq 'Q') {
          break
        } else {
          $subStatus = 'Unknown choice: ' + $sub
        }
      }
      $clearMenu = $true
    } elseif ($choice -eq 'Q') {
      break
    } else {
      $menuStatus = 'Unknown choice: ' + $choice
    }
  }
}

try { $Host.UI.RawUI.WindowTitle = 'Notflix Tools' } catch {}

if ($RunCompare) {
  Invoke-LocalScript 'Notflix_FourWay_Compare.ps1' @('-Run')
  exit 0
}
Show-Menu
