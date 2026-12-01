#Requires -Version 7
<#
.SYNOPSIS
  Tests tools/portable-check.ps1: planted habits are reported with file:line, waivers, regexes and here-strings are not,
  a missing listed file is reported, and the real portable set is clean.
.EXAMPLE
  pwsh -NoProfile -File tools/tests/run-portable-check-tests.ps1
#>
$ErrorActionPreference = 'Stop'
$workspace = Split-Path -Parent $PSScriptRoot | Split-Path -Parent
$check = Join-Path $workspace 'tools/portable-check.ps1'
$pwsh = (Get-Process -Id $PID).Path
$tmp = Join-Path ([IO.Path]::GetTempPath()) "nn-portchk-$([guid]::NewGuid().ToString('N').Substring(0, 8))"
$null = New-Item -ItemType Directory $tmp
$bs = [string][char]92
$script:failed = 0
$script:total = 0

function Run-Check([string[]] $ArgList) {
    $out = @(& $pwsh -NoProfile -NonInteractive -File $check @ArgList 2>&1 | ForEach-Object { "$_" })
    @{ Code = $LASTEXITCODE; Out = $out }
}
# Writes $Lines to a temp script and lints it; returns the result.
function Lint([string[]] $Lines) {
    $f = Join-Path $tmp "case-$([guid]::NewGuid().ToString('N').Substring(0, 6)).ps1"
    [IO.File]::WriteAllText($f, (($Lines -join "`n") -replace '@@', $bs) + "`n")
    $r = Run-Check @('-File', $f)
    $r.File = $f
    $r
}
function Case([string] $name, [scriptblock] $body) {
    $script:total++
    $problems = [Collections.Generic.List[string]]::new()
    try { & $body $problems } catch { $problems.Add("runner failure: $($_.Exception.Message)") }
    if ($problems.Count) { $script:failed++; Write-Host "FAIL $name" -ForegroundColor Red; foreach ($p in $problems) { Write-Host "     $p" } }
    else { Write-Host "PASS $name" -ForegroundColor Green }
}
function Expect-Hit($p, $r, [string] $rule, [int] $line) {
    if ($r.Code -ne 1) { $p.Add("exit $($r.Code), want 1: $($r.Out -join ' | ')") }
    if (-not ($r.Out | Where-Object { $_ -like "*:${line}: ${rule}*" })) { $p.Add("no '<file>:${line}: ${rule}' line in: $($r.Out -join ' | ')") }
}
function Expect-Clean($p, $r) {
    if ($r.Code -ne 0 -or -not ($r.Out | Where-Object { $_ -like 'PASS *' })) { $p.Add("want one PASS line and exit 0, got $($r.Code): $($r.Out -join ' | ')") }
}

try {
    Case 'clean script: one PASS line, exit 0' { param($p) Expect-Clean $p (Lint @('$r = Join-Path $root ''a/b.ps1''', 'Write-Host "ok"')) }
    Case 'literal drive path is reported with file:line' { param($p) Expect-Hit $p (Lint @('$a = 1', '$d = ''C:@@x''')) 'literal drive path' 2 }
    Case 'backslash separator in a quoted path is reported' { param($p) Expect-Hit $p (Lint @('$a = 1', '$a = Join-Path $r ''a@@b.ps1''')) 'backslash path separator' 2 }
    Case 'backslash separator before a variable is reported' { param($p) Expect-Hit $p (Lint @('$a = Join-Path $r "mods@@$m"')) 'backslash path separator' 1 }
    Case '.exe tool name is reported' { param($p) Expect-Hit $p (Lint @('& foo.exe -x')) '.exe tool name' 1 } # portable-ok: test data for the lint
    foreach ($habit in 'robocopy a b', 'Add-Type -AssemblyName System.Drawing', 'Get-CimInstance Win32_Process', 'Get-WmiObject Win32_OperatingSystem', # portable-ok: test data for the lint
        'Start-Service x', 'Get-ItemProperty HKLM:/Software/x', 'New-Item -ItemType Junction -Path a -Target b', '$x = $env:SystemRoot', '$x = $env:LOCALAPPDATA', 'cmd /c dir') { # portable-ok: test data for the lint
        Case "Windows-only API is reported: $habit" { param($p) Expect-Hit $p (Lint @($habit)) 'Windows-only cmdlet or API' 1 }
    }
    Case 'a dot-folder path is reported' { param($p) Expect-Hit $p (Lint @('$f = Join-Path $r ''x@@.github@@workflows@@ci.yml''')) 'backslash path separator' 1 }
    Case 'a backslash path on the same line as a regex operator is reported, the regex operand is not' {
        param($p)
        Expect-Hit $p (Lint @('$ok = (Get-Content "$m@@Foo@@a.txt" -Raw) -match ''^a@@d+$''')) 'backslash path separator' 1
        Expect-Clean $p (Lint @('$ok = (Get-Content "$m/Foo/a.txt" -Raw) -match ''^a@@d+@@.x$'' -and $y -replace ''a@@.b'', ''c@@d'''))
    }
    Case 'a list that names no files fails' {
        param($p)
        $list = Join-Path $tmp 'empty.txt'
        [IO.File]::WriteAllText($list, "# nothing`n")
        $r = Run-Check @('-Root', $tmp, '-ListFile', $list)
        if ($r.Code -ne 1 -or -not ($r.Out | Where-Object { $_ -like 'FAIL*' })) { $p.Add("got $($r.Code): $($r.Out -join ' | ')") }
    }
    Case 'a waiver with a reason is not reported' { param($p) Expect-Clean $p (Lint @('$d = ''C:@@x''   # portable-ok: test data, never opened')) }
    Case 'a waiver without a reason is reported' {
        param($p)
        $wv = '# portable' + '-ok'
        Expect-Hit $p (Lint @("`$d = 'C:@@x'   $wv")) 'portable-ok waiver needs a reason' 1
        Expect-Hit $p (Lint @("`$d = 'C:@@x'   ${wv}:  ")) 'portable-ok waiver needs a reason' 1
    }
    Case 'regexes and non-path text are not reported' {
        param($p)
        Expect-Clean $p (Lint @(
                '$x -match ''^\d+@@.\d+$''', '$y = $s -replace ''a@@b'', ''c''', '$z = $s -split ''@@s+''',
                '$rx = [regex]::new(''^(@@w+)@@.ps1$'')', '$u = ''^https://x@@.com/@@d+@@z''',
                '# a comment about C:@@x and foo.exe', 'Write-Host ''plain text''')) # portable-ok: test data for the lint
    }
    Case 'here-string text and block comments are not reported' {
        param($p)
        Expect-Clean $p (Lint @('$t = @''', 'C:@@x foo.exe robocopy a@@b', '''@', '<#', '.SYNOPSIS', '  C:@@x foo.exe', '#>', 'Write-Host ok')) # portable-ok: test data for the lint
    }
    Case 'a hit after a here-string is still reported' {
        param($p)
        Expect-Hit $p (Lint @('$t = @''', 'text', '''@', '& foo.exe')) '.exe tool name' 4 # portable-ok: test data for the lint
    }
    Case 'a listed file that does not exist is reported' {
        param($p)
        $list = Join-Path $tmp 'list.txt'
        [IO.File]::WriteAllText($list, "# comment`nno/such/file.ps1`n")
        $r = Run-Check @('-Root', $tmp, '-ListFile', $list)
        Expect-Hit $p $r 'listed file is missing' 0
    }
    Case '-List prints the set without comments' {
        param($p)
        $list = Join-Path $tmp 'list2.txt'
        [IO.File]::WriteAllText($list, "# comment`na/b.ps1`n`nc/d.ps1`n")
        $r = Run-Check @('-ListFile', $list, '-List')
        if ($r.Code -ne 0 -or ($r.Out -join ',') -ne 'a/b.ps1,c/d.ps1') { $p.Add("got $($r.Code): $($r.Out -join ',')") }
    }
    Case 'a copy of a portable script with a planted path habit exits 1 naming file:line' {
        param($p)
        $copy = Join-Path $tmp 'copy-of-wait-run.ps1'
        $src = [IO.File]::ReadAllText((Join-Path $workspace 'tools/wait-run.ps1'))
        [IO.File]::WriteAllText($copy, $src + "`n`$planted = Join-Path `$r 'a" + $bs + "b.ps1'`n")
        $r = Run-Check @('-File', $copy)
        if ($r.Code -ne 1 -or -not ($r.Out | Where-Object { $_ -like '*copy-of-wait-run.ps1:*: backslash path separator*' })) { $p.Add("got $($r.Code): $($r.Out -join ' | ')") }
    }
    Case 'the real portable set is clean and every listed file exists' {
        param($p)
        $r = Run-Check @('-Root', $workspace)
        Expect-Clean $p $r
        foreach ($rel in (Run-Check @('-Root', $workspace, '-List')).Out) { if (-not (Test-Path -LiteralPath (Join-Path $workspace $rel) -PathType Leaf)) { $p.Add("listed but missing: $rel") } }
    }
    Case 'every file outside the set that a header names is labelled Windows-only' {
        param($p)
        if ($env:NN_CI -eq '1' -and -not (Test-Path -LiteralPath (Join-Path $workspace 'AGENTS.md'))) { Write-Host 'SKIP (CI): scans the whole workspace''s tools/ folder, of which the mirror holds only the set'; return }
        $set = @((Run-Check @('-Root', $workspace, '-List')).Out)
        $root = Join-Path $workspace 'tools'
        foreach ($f in Get-ChildItem -LiteralPath $root -Recurse -File -Filter *.ps1) {
            $rel = $f.FullName.Substring($workspace.Length + 1) -replace '[\\/]', '/'
            if ($set -contains $rel -or $rel -like 'tools/_downloads/*' -or $rel -like 'tools/map-export/*') { continue }
            $head = @(Get-Content -LiteralPath $f.FullName -TotalCount 3) -join "`n"
            if ($head -notmatch '(?m)^# Windows-only: \S') { $p.Add("$rel is neither in portable.txt nor labelled '# Windows-only: <why>' in its first lines") }
        }
    }
}
finally { Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue }

Write-Host ''
if ($script:failed) { Write-Host "FAIL: $script:failed of $script:total cases" -ForegroundColor Red; exit 1 }
Write-Host "PASS: all $script:total cases" -ForegroundColor Green
exit 0
