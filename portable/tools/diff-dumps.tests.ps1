<#
.SYNOPSIS
  Offline tests for tools/diff-dumps.ps1's package watch: synthetic dump label folders and a temp watch list in a temp
  folder, no game. Covers a watched path ending in _N (the cooked name map stores _N as an FName number, while the
  object dump prints the whole name): a rename X_1 -> X_2 must be MISSING (exit 1), unchanged dumps OK (exit 0), and a
  path in neither dump NOT LOADED (exit 0). Matching is by text, so a patch that renamed X_1 away while another asset
  took the name X_1 would still read OK (a known gap, not tested).
.EXAMPLE
  pwsh -NoProfile -File tools/diff-dumps.tests.ps1
#>
$ErrorActionPreference = 'Stop'
$diff = Join-Path $PSScriptRoot 'diff-dumps.ps1'

$script:pass = 0; $script:fail = 0
function Ok($cond, [string] $name, $detail) {
    if ($cond) { $script:pass++ } else { $script:fail++; Write-Host "FAIL $name$(if ($null -ne $detail) { " -- $detail" })" }
}

$tmp = Join-Path ([IO.Path]::GetTempPath()) "diff-dumps-tests-$PID"
if (Test-Path $tmp) { Remove-Item $tmp -Recurse -Force }

# A dump label folder (dumps/<copy>/<label>/) holding only package lines, in UE4SS's object dump format.
function New-Dump([string] $copy, [string[]] $packages) {
    $d = Join-Path $tmp "$copy/match"
    New-Item -ItemType Directory -Force (Join-Path $d 'CXXHeaderDump'), (Join-Path $d 'types') | Out-Null
    $i = 0x1000
    $lines = foreach ($p in $packages) { $i += 0x50; '[{0:X16}] Package {1} [n: {2:X}] [c: 00007FF3FD5F3F10] [or: 0000000000000000]' -f $i, $p, $i }
    [IO.File]::WriteAllLines((Join-Path $d 'UE4SS_ObjectDump.txt'), [string[]]@($lines))
    $d
}
# Runs diff-dumps in its own process; returns the exit code and the status of each watched package (from the report).
function Invoke-Diff([string] $old, [string] $new, [string] $watch, [string] $name) {
    $report = Join-Path $tmp "$name.md"
    $out = & pwsh -NoProfile -NonInteractive -File $diff -Old $old -New $new -WatchList $watch -Report $report 2>&1 | Out-String
    $code = $LASTEXITCODE
    $st = @{}
    if (Test-Path $report) {
        foreach ($l in Get-Content $report) { if ($l -match '^\| (/Game/\S+) \| \(map package\) \| \*\*([A-Z ]+)\*\* \|') { $st[$Matches[1]] = $Matches[2] } }
    }
    [pscustomobject]@{ Exit = $code; Status = $st; Out = $out }
}

try {
    $x1 = '/Game/DiffTest/Meshes/SM_Thing_1'
    $x2 = '/Game/DiffTest/Meshes/SM_Thing_2'
    $gone = '/Game/DiffTest/Meshes/SM_NeverLoaded'
    $other = '/Game/DiffTest/Meshes/SM_Other'
    $watch = Join-Path $tmp 'watch.json'
    $w = [ordered]@{ classes = @(); structs = @(); enums = @(); packages = @(
            [ordered]@{ path = $x1; used = 'test: a watched path ending in _N' },
            [ordered]@{ path = $gone; used = 'test: in neither dump' }) }
    New-Item -ItemType Directory -Force $tmp | Out-Null
    $w | ConvertTo-Json -Depth 4 | Set-Content $watch -Encoding utf8NoBOM

    $old = New-Dump 'v1.0-build1' @($x1, $other)
    $renamed = New-Dump 'v1.1-build2' @($x2, $other)
    $same = New-Dump 'v1.2-build3' @($x1, $other)

    # X_1 loaded in Old, only X_2 in New: the rename is caught.
    $r = Invoke-Diff $old $renamed $watch 'renamed'
    Ok ($r.Exit -eq 1) 'rename _1 -> _2: exit 1' "exit $($r.Exit)"
    Ok ($r.Status[$x1] -eq 'MISSING') 'rename _1 -> _2: MISSING' "status '$($r.Status[$x1])'; $($r.Out)"
    Ok ($r.Out -match "(?m)^\s+MISSING\s+$([regex]::Escape($x1))\.\(map package\)") 'rename _1 -> _2: MISSING on the console'

    # The same dumps without changes: OK.
    $r = Invoke-Diff $old $same $watch 'same'
    Ok ($r.Exit -eq 0) 'unchanged: exit 0' "exit $($r.Exit); $($r.Out)"
    Ok ($r.Status[$x1] -eq 'OK') 'unchanged: OK' "status '$($r.Status[$x1])'"

    # A path in neither dump: NOT LOADED, a note that never fails (in both runs above).
    Ok ($r.Status[$gone] -eq 'NOT LOADED') 'in neither dump: NOT LOADED' "status '$($r.Status[$gone])'"
    $w2 = [ordered]@{ classes = @(); structs = @(); enums = @(); packages = @([ordered]@{ path = $gone; used = 'test: in neither dump' }) }
    $watch2 = Join-Path $tmp 'watch-gone.json'
    $w2 | ConvertTo-Json -Depth 4 | Set-Content $watch2 -Encoding utf8NoBOM
    $r = Invoke-Diff $old $renamed $watch2 'gone'
    Ok ($r.Exit -eq 0) 'only a path in neither dump: exit 0' "exit $($r.Exit); $($r.Out)"
    Ok ($r.Status[$gone] -eq 'NOT LOADED') 'only a path in neither dump: NOT LOADED' "status '$($r.Status[$gone])'"
} finally {
    Remove-Item $tmp -Recurse -Force -ErrorAction SilentlyContinue
}
Write-Host "diff-dumps tests: $script:pass passed, $script:fail failed"
if ($script:fail) { exit 1 }
