#Requires -Version 7
<#
.SYNOPSIS
  Tests tools/ci/pin.ps1 on temp copies of the ci repo's caller fixture, then checks that every present mod repo's
  .github/workflows/ci.yml pins the ci repo's main (uses: SHA == ci-ref == ci main). The fixture and the real-caller
  check are skipped with a note when ci/ or a mod repo is absent (as in a workspace worktree).
.EXAMPLE
  pwsh -NoProfile -File tools/ci/tests/run-pin-tests.ps1
#>
$ErrorActionPreference = 'Stop'
$workspace = Split-Path (Split-Path (Split-Path $PSScriptRoot))
$pin = Join-Path $workspace 'tools/ci/pin.ps1'
$ci = Join-Path $workspace 'ci'
$pwsh = (Get-Process -Id $PID).Path
$tmp = Join-Path ([IO.Path]::GetTempPath()) "nn-pin-tests-$PID"
$usesRx = 'mod\.yml@([0-9a-f]{40}) # (v\d+\.\d+\.\d+)'
$refRx = '(?m)^\s*ci-ref:\s*([0-9a-f]{40})\r?$'

$script:passed = 0; $script:failed = 0
function Ok([bool] $cond, [string] $name, $detail) {
    if ($cond) { $script:passed++; Write-Host "PASS $name" }
    else { $script:failed++; Write-Host "FAIL $name$(if ($null -ne $detail) { " -- $detail" })" }
}
function Pins([string] $file) {
    $t = [IO.File]::ReadAllText($file)
    $u = [regex]::Match($t, $usesRx)
    [pscustomobject]@{ Uses = $u.Groups[1].Value; Version = $u.Groups[2].Value; Ref = [regex]::Match($t, $refRx).Groups[1].Value; Text = $t }
}
# Runs pin.ps1 in a child pwsh; -Repos takes a list, so the call goes through -Command with each value quoted.
function Invoke-Pin([string] $Sha, [string[]] $Repos, [string] $Version) {
    $q = { param($v) "'" + $v.Replace("'", "''") + "'" }
    $cmd = "& $(& $q $pin) -Sha $(& $q $Sha) -Repos $(($Repos | ForEach-Object { & $q $_ }) -join ',')"
    if ($Version) { $cmd += " -Version $(& $q $Version)" }
    $out = & $pwsh -NoProfile -NonInteractive -Command "$cmd; exit `$LASTEXITCODE" 2>&1 | Out-String
    [pscustomobject]@{ Code = $LASTEXITCODE; Out = $out }
}

$fixture = Join-Path $ci 'tests/fixtures/caller/ci.yml'
$sha = '89abcdef0123456789abcdef0123456789abcdef'
$sha2 = 'fedcba9876543210fedcba9876543210fedcba98'
try {
    if (-not (Test-Path -LiteralPath $fixture)) {
        Write-Host "NOTE $fixture is absent (no ci/): pin.ps1's fixture cases are skipped" -ForegroundColor Yellow
    } else {
        $base = [IO.File]::ReadAllText($fixture).Replace("`r`n", "`n")
        $n = 0
        function New-Repo([string] $text) {
            $script:n++
            $wf = Join-Path $tmp "r$script:n/.github/workflows"
            New-Item -ItemType Directory -Force $wf | Out-Null
            [IO.File]::WriteAllText((Join-Path $wf 'ci.yml'), $text)
            Split-Path (Split-Path $wf)
        }

        # LF and CRLF callers: both SHAs rewritten, the version comment kept, nothing else changed.
        foreach ($eol in "`n", "`r`n") {
            $label = if ($eol -eq "`n") { 'LF' } else { 'CRLF' }
            $r = New-Repo $base.Replace("`n", $eol)
            $res = Invoke-Pin $sha @($r)
            $f = Join-Path $r '.github/workflows/ci.yml'
            $p = Pins $f
            Ok ($res.Code -eq 0 -and $p.Uses -ceq $sha -and $p.Ref -ceq $sha) "${label}: uses: and ci-ref both rewritten" $res.Out
            Ok ($p.Version -ceq 'v0.1.0') "${label}: without -Version the comment is kept" $p.Version
            $want = [regex]::Replace($base.Replace("`n", $eol), '[0-9a-f]{40}', $sha)
            Ok ($p.Text -ceq $want) "${label}: only the two SHAs changed (line endings kept)"
        }

        # -Version changes the comment.
        $r = New-Repo $base
        $res = Invoke-Pin $sha2 @($r) 'v0.2.0'
        $p = Pins (Join-Path $r '.github/workflows/ci.yml')
        Ok ($res.Code -eq 0 -and $p.Uses -ceq $sha2 -and $p.Ref -ceq $sha2 -and $p.Version -ceq 'v0.2.0') '-Version: the comment becomes v0.2.0' $res.Out

        # Zero or two uses: lines: exit 1, file left as it was; a good repo in the same call is still written.
        $none = $base -replace '(?m)^\s*uses:.*\n', ''
        $two = $base -replace '(?m)^(\s*uses:.*\n)', '$1$1'
        foreach ($c in @(@('zero uses: lines', $none), @('two uses: lines', $two))) {
            $bad = New-Repo $c[1]
            $good = New-Repo $base
            $res = Invoke-Pin $sha @($bad, $good)
            Ok ($res.Code -eq 1 -and [IO.File]::ReadAllText((Join-Path $bad '.github/workflows/ci.yml')) -ceq $c[1]) "$($c[0]): exit 1, left unwritten" $res.Out
            Ok ((Pins (Join-Path $good '.github/workflows/ci.yml')).Uses -ceq $sha) "$($c[0]): the other repo is still pinned"
        }

        # Bad input: a short SHA is refused before anything is written.
        $r = New-Repo $base
        $res = Invoke-Pin 'abc123' @($r)
        Ok ($res.Code -eq 1 -and [IO.File]::ReadAllText((Join-Path $r '.github/workflows/ci.yml')) -ceq $base) 'a short -Sha is refused' $res.Out
    }

    # The real callers: uses: SHA == ci-ref == ci main.
    $main = if (Test-Path -LiteralPath $ci) { "$(git -C $ci rev-parse --verify --quiet refs/heads/main 2>$null)".Trim() }
    if (-not $main) {
        Write-Host 'NOTE ci/ is absent: the mod repos'' pins are not checked' -ForegroundColor Yellow
    } else {
        foreach ($m in 'Nucleus', 'waypoints', 'hud-clock', 'custom-game-settings', 'imposter-panel-fix', 'whistle-mute', 'random-mode', 'mod-manager') {
            $f = Join-Path $workspace "mods/$m/.github/workflows/ci.yml"
            if (-not (Test-Path -LiteralPath (Join-Path $workspace "mods/$m"))) { Write-Host "NOTE mods/$m is absent: its pin is not checked" -ForegroundColor Yellow; continue }
            if (-not (Test-Path -LiteralPath $f)) { Ok $false "mods/${m}: has .github/workflows/ci.yml"; continue }
            $p = Pins $f
            Ok ($p.Uses -ceq $main -and $p.Ref -ceq $main) "mods/${m}: uses: and ci-ref name ci main $($main.Substring(0, 8))" "uses $($p.Uses), ci-ref $($p.Ref)"
        }
    }
} finally {
    Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
}
Write-Host ''
Write-Host "run-pin-tests: $script:passed passed, $script:failed failed"
if ($script:failed) { exit 1 }
