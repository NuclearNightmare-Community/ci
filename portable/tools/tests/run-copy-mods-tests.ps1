#Requires -Version 7
<#
.SYNOPSIS
  Tests tools/copy-mods.ps1 on fixture copies in a temp dir (never a real copy). PASS/FAIL line per check; exit 1 on any FAIL.
.EXAMPLE
  pwsh -NoProfile -File tools/tests/run-copy-mods-tests.ps1
#>
$ErrorActionPreference = 'Stop'
$script = Join-Path (Split-Path $PSScriptRoot) 'copy-mods.ps1'
$pwsh = (Get-Process -Id $PID).Path
$tmp = Join-Path ([IO.Path]::GetTempPath()) "nn-copy-mods-tests-$PID"
$noProc = 'nn-no-such-process-xyz'

$script:passed = 0; $script:failed = 0
function Ok([bool] $cond, [string] $name, $detail) {
    if ($cond) { $script:passed++; Write-Host "PASS $name" }
    else { $script:failed++; Write-Host "FAIL $name$(if ($null -ne $detail) { " -- $detail" })" }
}
function Run([string] $Inst, [string[]] $More, [string] $Proc = $noProc) {
    $out = & $pwsh -NoProfile -NonInteractive -File $script -Instance $Inst -ProcessName $Proc @More 2>&1 | Out-String
    [pscustomobject]@{ Code = $LASTEXITCODE; Out = $out }
}
$counter = 0
$origText = "; comment line`r`nWaypoints : 1`r`nNucleus:1`r`nOldMod : 0`r`n`r`nKeybinds : 1`r`n"
function New-Copy {
    $script:counter++
    $inst = Join-Path $tmp "c$($script:counter)/game-instances/dev"
    $mods = Join-Path $inst 'NuclearNightmare/Binaries/Win64/ue4ss/Mods'
    foreach ($m in 'Waypoints', 'Nucleus', 'OldMod', 'Foo') { New-Item -ItemType Directory -Force (Join-Path $mods $m) | Out-Null }
    [IO.File]::WriteAllBytes((Join-Path $mods 'mods.txt'), [Text.Encoding]::Latin1.GetBytes($origText))
    [IO.File]::WriteAllText((Join-Path $mods 'Foo/enabled.txt'), '')
    $inst
}
function ModsOf([string] $Inst) { Join-Path $Inst 'NuclearNightmare/Binaries/Win64/ue4ss/Mods' }
function Snap([string] $Inst) {
    (Get-ChildItem -LiteralPath (ModsOf $Inst) -Recurse -Force | Sort-Object FullName | ForEach-Object {
        "$($_.FullName)|$(if (-not $_.PSIsContainer) { (Get-FileHash $_.FullName).Hash })"
    }) -join "`n"
}
function Txt([string] $Inst) { [Text.Encoding]::Latin1.GetString([IO.File]::ReadAllBytes((Join-Path (ModsOf $Inst) 'mods.txt'))) }

try {
    # Off: line switched, rest identical, save written
    $c = New-Copy; $r = Run $c @('-Off', 'waypoints')
    Ok ($r.Code -eq 0 -and $r.Out -match 'PASS waypoints mods.txt') 'off: exit 0 and PASS' $r.Out
    Ok ((Txt $c) -eq $origText.Replace('Waypoints : 1', 'Waypoints : 0')) 'off: only that line changed (CRLF, comments kept)' (Txt $c)
    Ok ([IO.File]::ReadAllText((Join-Path (ModsOf $c) 'mods.txt.copy-mods-saved')) -eq $origText) 'off: save holds the original'

    # Off twice: save kept, more names switched; compact "name:1" line
    $r = Run $c @('-Off', 'Nucleus')
    Ok ($r.Code -eq 0 -and (Txt $c).Contains("Nucleus:0`r`n")) 'off twice: second name switched' $r.Out
    Ok ([IO.File]::ReadAllText((Join-Path (ModsOf $c) 'mods.txt.copy-mods-saved')) -eq $origText) 'off twice: first original kept'

    # Already 0 -> SKIP
    $r = Run $c @('-Off', 'OldMod')
    Ok ($r.Code -eq 0 -and $r.Out -match 'SKIP OldMod') 'already off: SKIP' $r.Out

    # enabled.txt
    $r = Run $c @('-Off', 'Foo')
    $mods = ModsOf $c
    Ok ($r.Code -eq 0 -and -not (Test-Path "$mods/Foo/enabled.txt") -and (Test-Path "$mods/Foo/enabled.txt.copy-mods-off") -and (Test-Path "$mods/copy-mods-state.json")) 'enabled.txt renamed and recorded' $r.Out

    # Restore: byte-identical, no helper left
    $r = Run $c @('-Restore')
    Ok ($r.Code -eq 0 -and (Txt $c) -eq $origText) 'restore: mods.txt byte-identical' $r.Out
    Ok ((Test-Path "$mods/Foo/enabled.txt") -and -not (Test-Path "$mods/Foo/enabled.txt.copy-mods-off")) 'restore: enabled.txt back'
    Ok (-not (Test-Path "$mods/mods.txt.copy-mods-saved") -and -not (Test-Path "$mods/copy-mods-state.json")) 'restore: no helper file remains'

    # Restore, no save
    $before = Snap $c; $r = Run $c @('-Restore')
    Ok ($r.Code -eq 1 -and $r.Out -match 'FAIL' -and (Snap $c) -eq $before) 'restore without save: FAIL, unchanged' $r.Out

    # Game running
    $c2 = New-Copy; $me = (Get-Process -Id $PID).ProcessName; $before = Snap $c2
    $r = Run $c2 @('-Off', 'Waypoints') $me
    Ok ($r.Code -eq 1 -and $r.Out -match 'FAIL running' -and (Snap $c2) -eq $before) 'running: -Off FAIL, unchanged' $r.Out
    Run $c2 @('-Off', 'Waypoints') | Out-Null; $before = Snap $c2
    $r = Run $c2 @('-Restore') $me
    Ok ($r.Code -eq 1 -and (Snap $c2) -eq $before) 'running: -Restore FAIL, unchanged' $r.Out

    # Unknown name: nothing changed for any name
    $c3 = New-Copy; $before = Snap $c3
    $r = Run $c3 @('-Off', 'Waypoints,Nope')
    Ok ($r.Code -eq 1 -and $r.Out -match 'FAIL Nope' -and (Snap $c3) -eq $before) 'unknown name: FAIL names it, nothing changed' $r.Out

    # Bad arguments
    $before = Snap $c3
    $r = Run $c3 @()
    Ok ($r.Code -eq 1 -and (Snap $c3) -eq $before) 'neither switch: FAIL' $r.Out
    $r = Run $c3 @('-Off', 'Waypoints', '-Restore')
    Ok ($r.Code -eq 1 -and (Snap $c3) -eq $before) 'both switches: FAIL' $r.Out
    $r = Run (Join-Path $tmp 'nonexistent') @('-Restore')
    Ok ($r.Code -eq 1) 'bad instance: FAIL' $r.Out
    $notInst = Join-Path $tmp 'plain'; New-Item -ItemType Directory -Force $notInst | Out-Null
    $r = Run $notInst @('-Restore')
    Ok ($r.Code -eq 1) 'folder outside game-instances: FAIL' $r.Out

    # WhatIf
    $before = Snap $c3
    $r = Run $c3 @('-Off', 'Waypoints,Foo', '-WhatIf')
    Ok ($r.Code -eq 0 -and (Snap $c3) -eq $before) 'WhatIf: nothing written' $r.Out
    Run $c3 @('-Off', 'Waypoints') | Out-Null; $before = Snap $c3
    $r = Run $c3 @('-Restore', '-WhatIf')
    Ok ($r.Code -eq 0 -and (Snap $c3) -eq $before) 'WhatIf restore: nothing written' $r.Out

    # WhatIf reports SKIP "would", never PASS for a write
    Ok ($r.Out -notmatch 'PASS (Waypoints|enabled)') 'WhatIf: no PASS line for a write'

    # Two enabled.txt mods in two -Off calls, one -Restore; repeated names handled once
    $c5 = New-Copy; $m5 = ModsOf $c5
    New-Item -ItemType Directory -Force "$m5/Bar" | Out-Null; [IO.File]::WriteAllText("$m5/Bar/enabled.txt", '')
    $r1 = Run $c5 @('-Off', 'Foo,foo,FOO'); $r2 = Run $c5 @('-Off', 'Bar')
    Ok ($r1.Code -eq 0 -and ([regex]::Matches($r1.Out, 'enabled.txt Foo')).Count -eq 1) 'repeated name: handled once' $r1.Out
    $r = Run $c5 @('-Restore')
    Ok ($r.Code -eq 0 -and (Test-Path "$m5/Foo/enabled.txt") -and (Test-Path "$m5/Bar/enabled.txt") -and -not (Test-Path "$m5/copy-mods-state.json")) 'two -Off calls: one -Restore brings both back' $r.Out

    # A state file from an older version holds a backslash entry: -Restore still finds it
    $c5b = New-Copy; $m5b = ModsOf $c5b; Run $c5b @('-Off', 'Foo') | Out-Null
    $oldState = [pscustomobject]@{ renamed = @('Foo' + [char]92 + 'enabled.txt') } | ConvertTo-Json -Depth 3
    [IO.File]::WriteAllText("$m5b/copy-mods-state.json", $oldState)
    $r = Run $c5b @('-Restore')
    Ok ($r.Code -eq 0 -and (Test-Path "$m5b/Foo/enabled.txt") -and -not (Test-Path "$m5b/copy-mods-state.json")) 'restore reads a state file with backslash entries' $r.Out

    # enabled.txt reappeared before -Restore: FAIL, file untouched, entry kept
    $c6 = New-Copy; $m6 = ModsOf $c6; Run $c6 @('-Off', 'Foo') | Out-Null
    [IO.File]::WriteAllText("$m6/Foo/enabled.txt", 'new')
    $r = Run $c6 @('-Restore')
    Ok ($r.Code -eq 1 -and [IO.File]::ReadAllText("$m6/Foo/enabled.txt") -eq 'new' -and ((Get-Content "$m6/copy-mods-state.json" -Raw) -match 'Foo')) 'enabled.txt reappeared: FAIL, untouched, entry kept' $r.Out

    # Restore, enabled.txt.copy-mods-off gone: SKIP
    $c7 = New-Copy; $m7 = ModsOf $c7; Run $c7 @('-Off', 'Foo') | Out-Null
    Remove-Item "$m7/Foo/enabled.txt.copy-mods-off"
    $r = Run $c7 @('-Restore')
    Ok ($r.Code -eq 0 -and $r.Out -match 'SKIP enabled.txt') 'renamed file gone: SKIP' $r.Out

    # No mods.txt: -Off renames only; -Restore does not create a mods.txt
    $c8 = New-Copy; $m8 = ModsOf $c8; Remove-Item "$m8/mods.txt"
    $r = Run $c8 @('-Off', 'Foo'); $r2 = Run $c8 @('-Restore')
    Ok ($r.Code -eq 0 -and $r2.Code -eq 0 -and -not (Test-Path "$m8/mods.txt") -and (Test-Path "$m8/Foo/enabled.txt")) 'no mods.txt: none created on restore' ($r.Out + $r2.Out)

    # LF endings, duplicate lines, no trailing newline
    $c9 = New-Copy; $m9 = ModsOf $c9
    $lf = "Waypoints : 0`nWaypoints : 1`nKeybinds : 1"
    [IO.File]::WriteAllBytes("$m9/mods.txt", [Text.Encoding]::Latin1.GetBytes($lf))
    $r = Run $c9 @('-Off', 'Waypoints')
    Ok ($r.Code -eq 0 -and (Txt $c9) -eq "Waypoints : 0`nWaypoints : 0`nKeybinds : 1") 'LF, duplicate lines, no trailing newline' ($r.Out + (Txt $c9))
    Run $c9 @('-Restore') | Out-Null
    Ok ((Txt $c9) -eq $lf) 'LF file restored byte-identical'

    # Tampered state cannot reach outside Mods
    $c4 = New-Copy; Run $c4 @('-Off', 'Waypoints') | Out-Null
    [IO.File]::WriteAllText((Join-Path (ModsOf $c4) 'copy-mods-state.json'), '{"renamed":["..\\..\\x\\enabled.txt"]}')
    $before = Snap $c4; $r = Run $c4 @('-Restore')
    Ok ($r.Code -eq 1 -and (Snap $c4) -eq $before) 'tampered state: FAIL, unchanged' $r.Out
}
finally {
    if (Test-Path $tmp) { Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue }
}
Write-Host "$script:passed passed, $script:failed failed"
if ($script:failed) { exit 1 }
