# Shared prompt so a problem asks what to do instead of forcing Ctrl+C.
function Ask-NotflixError {
  param(
    [string]$Message,
    [switch]$NoSkip
  )
  Write-Host ''
  Write-Host ('  PROBLEM: ' + $Message) -ForegroundColor Red
  Write-Host '  [R] Retry' -ForegroundColor White
  if (-not $NoSkip) { Write-Host '  [S] Skip this and continue' -ForegroundColor White }
  Write-Host '  [M] Stop and go back to the menu' -ForegroundColor White
  while ($true) {
    $a = (Read-Host '  Choice').Trim().ToUpper()
    if ($a -eq 'R') { return 'R' }
    if ($a -eq 'S' -and -not $NoSkip) { return 'S' }
    if ($a -eq 'M' -or $a -eq 'Q') { return 'M' }
    if ($NoSkip) { Write-Host '  Type R or M.' -ForegroundColor Yellow }
    else { Write-Host '  Type R, S, or M.' -ForegroundColor Yellow }
  }
}
