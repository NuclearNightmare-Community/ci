#Requires -Version 7
<#
.SYNOPSIS
  Tests the portable mirror of tools/ci/sync.ps1 (portable-tools story 2): sync into a temp folder standing in for the
  ci repo, then -Check, drift, line endings, stale files and the paths it refuses.
.EXAMPLE
  pwsh -NoProfile -File tools/ci/tests/run-sync-tests.ps1
#>
$ErrorActionPreference = 'Stop'
$workspace = Split-Path (Split-Path (Split-Path $PSScriptRoot))
$sync = Join-Path $workspace 'tools/ci/sync.ps1'
$pwsh = (Get-Process -Id $PID).Path
$tmp = Join-Path ([IO.Path]::GetTempPath()) "nn-sync-tests-$PID"

$script:passed = 0; $script:failed = 0
function Ok([bool] $cond, [string] $name, $detail) {
    if ($cond) { $script:passed++; Write-Host "PASS $name" }
    else { $script:failed++; Write-Host "FAIL $name$(if ($null -ne $detail) { " -- $detail" })" }
}
function Sync([string] $Ci, [string[]] $More = @()) {
    $out = & $pwsh -NoProfile -NonInteractive -File $sync -Ci $Ci @More 2>&1 | Out-String
    [pscustomobject]@{ Code = $LASTEXITCODE; Out = $out }
}

try {
    # The expected files, read independently of sync.ps1: the set's lines, the '# mirror:' lines, folders expanded.
    $want = foreach ($l in Get-Content -LiteralPath (Join-Path $workspace 'tools/portable.txt')) {
        $t = $l.Trim()
        $rel = if ($t -match '^#\s*mirror:\s*(\S+)\s*$') { $Matches[1] } elseif ($t -and -not $t.StartsWith('#')) { $t }
        if (-not $rel) { continue }
        $full = Join-Path $workspace $rel
        if (Test-Path -LiteralPath $full -PathType Container) {
            Get-ChildItem -LiteralPath $full -Recurse -File -Force | ForEach-Object { [IO.Path]::GetRelativePath($workspace, $_.FullName) -replace '\\', '/' }
        } else { $rel }
    }
    $want = @($want | Sort-Object -Unique -CaseSensitive)

    $ci = Join-Path $tmp 'ci'
    New-Item -ItemType Directory -Force $ci | Out-Null
    $mirror = Join-Path $ci 'portable'

    $r = Sync $ci
    Ok ($r.Code -eq 0 -and $r.Out -match 'portable') 'sync: exit 0' $r.Out
    $have = @(Get-ChildItem -LiteralPath $mirror -Recurse -File -Force | ForEach-Object { [IO.Path]::GetRelativePath($mirror, $_.FullName) -replace '\\', '/' } | Sort-Object -CaseSensitive)
    Ok (($have -join "`n") -ceq ($want -join "`n")) 'sync: the mirror holds exactly the set, the mirror files and the named folders, at the same paths' "$($have.Count) files, expected $($want.Count)"
    foreach ($rel in 'tools/portable.txt', 'tools/release/index.ps1', 'base-pack/base.json') {
        Ok ($have -ccontains $rel) "sync: $rel is mirrored"
    }
    Ok (@($have | Where-Object { $_ -clike 'tools/release/tests/fixtures/*' }).Count -gt 0) 'sync: a mirror folder is copied recursively'
    Ok (-not ($have | Where-Object { $_ -match '^(_bmad|_bmad-output|mods|game-instances|dumps|catalog|site|ci)/' })) 'sync: nothing from the private or game folders'

    $r = Sync $ci @('-Check')
    Ok ($r.Code -eq 0) '-Check on a fresh sync: exit 0' $r.Out

    # Line endings do not count: a CRLF copy of a text file passes.
    $f = Join-Path $mirror 'tools/release/index.ps1'
    $orig = [IO.File]::ReadAllBytes($f)
    $text = [Text.Encoding]::UTF8.GetString($orig)
    [IO.File]::WriteAllText($f, $text.Replace("`r`n", "`n").Replace("`n", "`r`n"), [Text.UTF8Encoding]::new($false))
    $r = Sync $ci @('-Check')
    Ok ($r.Code -eq 0) '-Check: a CRLF copy passes' $r.Out

    # A changed file is named by its path.
    [IO.File]::WriteAllText($f, $text + "# drift`n", [Text.UTF8Encoding]::new($false))
    $r = Sync $ci @('-Check')
    Ok ($r.Code -eq 1 -and $r.Out -match 'FAIL .*ci/portable/tools/release/index\.ps1' -and $r.Out -match 'tools/ci/sync\.ps1') '-Check: a changed file is named' $r.Out
    [IO.File]::WriteAllBytes($f, $orig)

    # A missing file is named.
    Remove-Item -LiteralPath $f
    $r = Sync $ci @('-Check')
    Ok ($r.Code -eq 1 -and $r.Out -match 'ci/portable/tools/release/index\.ps1') '-Check: a missing file is named' $r.Out
    $r = Sync $ci
    Ok ($r.Code -eq 0 -and (Test-Path -LiteralPath $f)) 'sync: restores a missing file' $r.Out

    # An extra file (and a folder only it used) is named by -Check and removed by a sync.
    $extraDir = Join-Path $mirror 'tools/stale-dir'
    New-Item -ItemType Directory -Force $extraDir | Out-Null
    [IO.File]::WriteAllText((Join-Path $extraDir 'old.ps1'), "old`n")
    [IO.File]::WriteAllText((Join-Path $mirror 'stale.txt'), "old`n")
    $r = Sync $ci @('-Check')
    Ok ($r.Code -eq 1 -and $r.Out -match 'ci/portable/stale\.txt \(extra\)' -and $r.Out -match 'ci/portable/tools/stale-dir/old\.ps1 \(extra\)') '-Check: each extra file is named' $r.Out
    $r = Sync $ci
    Ok ($r.Code -eq 0 -and -not (Test-Path -LiteralPath (Join-Path $mirror 'stale.txt')) -and -not (Test-Path -LiteralPath $extraDir)) 'sync: stale files and their empty folders are removed' $r.Out
    $r = Sync $ci @('-Check')
    Ok ($r.Code -eq 0) '-Check after the cleanup: exit 0' $r.Out

    # -Check writes nothing.
    $before = @(Get-ChildItem -LiteralPath $ci -Recurse -File -Force).Count
    [IO.File]::WriteAllText((Join-Path $mirror 'stale.txt'), "old`n")
    $null = Sync $ci @('-Check')
    Ok ((Test-Path -LiteralPath (Join-Path $mirror 'stale.txt')) -and @(Get-ChildItem -LiteralPath $ci -Recurse -File -Force).Count -eq $before + 1) '-Check removes nothing' $null
    # Refused mirror lines: a fixture workspace with its own portable.txt; sync exits non-zero and writes nothing.
    $fx = Join-Path $tmp 'fx'
    foreach ($d in 'tools/ci', 'tools/release/tests', 'base-pack') { New-Item -ItemType Directory -Force (Join-Path $fx $d) | Out-Null }
    Copy-Item -LiteralPath $sync -Destination (Join-Path $fx 'tools/ci/sync.ps1')
    Set-Content -LiteralPath (Join-Path $fx 'tools/release/modid.ps1') -Value 'function Get-Ue4ssBuiltinMods([string] $BaseJson) { @("Keybinds") }'
    Set-Content -LiteralPath (Join-Path $fx 'tools/release/tests/modid-cases.json') -Value '[]'
    Set-Content -LiteralPath (Join-Path $fx 'tools/release/need.ps1') -Value '# need'
    Set-Content -LiteralPath (Join-Path $fx 'base-pack/base.json') -Value '{}'
    $fxSync = Join-Path $fx 'tools/ci/sync.ps1'
    foreach ($bad in '# mirror: ../x', '# mirror: /etc/passwd', '# mirror: C:/x/y', '# mirror: a\b', '# mirror: no-such-file.txt', '# mirror: a b') {
        Set-Content -LiteralPath (Join-Path $fx 'tools/portable.txt') -Value @('tools/portable.txt', $bad)
        $fci = Join-Path $tmp 'fci'
        if (Test-Path -LiteralPath $fci) { Remove-Item -LiteralPath $fci -Recurse -Force }
        New-Item -ItemType Directory -Force $fci | Out-Null
        $out = & $pwsh -NoProfile -NonInteractive -File $fxSync -Ci $fci 2>&1 | Out-String
        Ok ($LASTEXITCODE -ne 0 -and -not (Test-Path -LiteralPath (Join-Path $fci 'portable')) -and -not (Test-Path -LiteralPath (Join-Path $fci 'modid.ps1'))) "refused: '$bad' exits non-zero and writes nothing" $out
    }} finally {
    Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host "$script:passed passed, $script:failed failed"
if ($script:failed -gt 0) { exit 1 }
exit 0
