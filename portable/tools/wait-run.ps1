#Requires -Version 7
<#
.SYNOPSIS
  Waits for a run to finish and returns the moment it does: when a log file gets a matching line, or when a process
  (or a background task's own process) ends. Use it instead of fixed sleeps while a long run (run.ps1 -Target vm,
  soft-release, a cook) goes on in the background.
.DESCRIPTION
  Polls every -PollSeconds (default 5) for at most -MaxMinutes (default 9, under the shell tool's 10-minute limit;
  call it again to keep waiting). Prints one line and sets the exit code:
    0  matched: the first log line that matches -Pattern (default: a run's END line)
    1  timed out: still running; call again
    2  the process ended (-ProcessId or -ProcessName) without the pattern; the log's last line is printed
    3  bad arguments (no -Log and no process to watch, or -Log missing and no process given)
  The log may not exist yet (a run that hasn't started writing): it is waited for too.
.EXAMPLE
  pwsh -NoProfile -File tools/wait-run.ps1 -Log dumps/v8.3-build26967657/mod-manager/screen.vm.log
.EXAMPLE
  pwsh -NoProfile -File tools/wait-run.ps1 -Log $taskOutput -Pattern 'result: ok|result: FAIL' -MaxMinutes 9
#>
param(
    [string] $Log,
    [string] $Pattern = 'END result=|\] END\b|^END\b',
    [int] $ProcessId = 0,
    [string] $ProcessName,
    [double] $MaxMinutes = 9,
    [int] $PollSeconds = 5,
    [int] $SinceLine = 0
)
if (-not $Log -and -not $ProcessId -and -not $ProcessName) { Write-Output 'wait-run: give -Log, -ProcessId or -ProcessName'; exit 3 }
if ($MaxMinutes -le 0 -or $MaxMinutes -gt 9.5 -or $PollSeconds -lt 1 -or $PollSeconds -gt 60) { Write-Output 'wait-run: -MaxMinutes 0..9.5, -PollSeconds 1..60'; exit 3 }
$deadline = (Get-Date).AddMinutes($MaxMinutes)
function Alive {
    if ($ProcessId) { return [bool](Get-Process -Id $ProcessId -ErrorAction SilentlyContinue) }
    if ($ProcessName) { return [bool](Get-Process -Name $ProcessName -ErrorAction SilentlyContinue) }
    return $true
}
function LastLine { if ($Log -and (Test-Path -LiteralPath $Log)) { (Get-Content -LiteralPath $Log -Tail 1) -join '' } else { '(no log)' } }
while ($true) {
    if ($Log -and (Test-Path -LiteralPath $Log)) {
        $hit = Select-String -LiteralPath $Log -Pattern $Pattern -ErrorAction SilentlyContinue | Where-Object LineNumber -gt $SinceLine | Select-Object -First 1
        if ($hit) { Write-Output "wait-run: matched at line $($hit.LineNumber): $($hit.Line.Trim())"; exit 0 }
    }
    if (($ProcessId -or $ProcessName) -and -not (Alive)) { Write-Output "wait-run: the process ended without a match; last line: $(LastLine)"; exit 2 }
    if ((Get-Date) -ge $deadline) { Write-Output "wait-run: still running after $MaxMinutes min; last line: $(LastLine)"; exit 1 }
    Start-Sleep -Seconds $PollSeconds
}
