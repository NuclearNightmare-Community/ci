#Requires -Version 7
<#
.SYNOPSIS
  Runs every test runner of the portable mirror (portable/, written by the workspace's tools/ci/sync.ps1), each in its
  own pwsh with NN_CI=1, and prints one PASS or FAIL line per runner. Exit 1 when any fails or none is found.
.DESCRIPTION
  The runners are the files in portable/tools/portable.txt named run-*.ps1 or *.tests.ps1; the list comes from the
  mirror, so a runner added to the workspace's set is picked up after the next sync. A failing runner's output is
  printed after its FAIL line. Workspace-only cases inside a runner print "SKIP (CI): <reason>" and pass.
.PARAMETER Mirror
  The mirror folder. Default: ../portable (this repo's).
.PARAMETER List
  Print the runners (repo-relative paths) and run nothing.
.EXAMPLE
  ./tests/run-portable.ps1
#>
param([string] $Mirror = (Join-Path (Split-Path $PSScriptRoot) 'portable'), [switch] $List)
$ErrorActionPreference = 'Stop'

$listFile = Join-Path $Mirror 'tools/portable.txt'
if (-not (Test-Path -LiteralPath $listFile -PathType Leaf)) { Write-Host "FAIL no portable set at $listFile; run tools/ci/sync.ps1 in the workspace"; exit 1 }
$runners = @(foreach ($l in Get-Content -LiteralPath $listFile) {
        $t = $l.Trim()
        if ($t -and -not $t.StartsWith('#') -and (Split-Path $t -Leaf) -match '^run-.*\.ps1$|\.tests\.ps1$') { $t }
    })
if (-not $runners) { Write-Host "FAIL no test runners listed in $listFile"; exit 1 }
if ($List) { $runners; exit 0 }

$pwsh = (Get-Process -Id $PID).Path
$env:NN_CI = '1'
$failed = 0
Push-Location -LiteralPath $Mirror
try {
    foreach ($rel in $runners) {
        $started = Get-Date
        $out = @(& $pwsh -NoProfile -NonInteractive -File $rel 2>&1 | ForEach-Object { "$_" })
        $code = $LASTEXITCODE
        $secs = [int]((Get-Date) - $started).TotalSeconds
        if ($code -eq 0) {
            Write-Host "PASS $rel (${secs}s)"
            $out | Where-Object { $_ -match '^SKIP \(CI\)' } | ForEach-Object { Write-Host "     $_" }
        } else {
            $failed++
            Write-Host "FAIL $rel (exit $code, ${secs}s)"
            $out | ForEach-Object { Write-Host "     | $_" }
        }
    }
} finally { Pop-Location }
Write-Host "run-portable: $($runners.Count - $failed) of $($runners.Count) runners passed"
if ($failed) { exit 1 }
exit 0
