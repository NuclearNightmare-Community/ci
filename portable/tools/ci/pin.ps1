#Requires -Version 7
<#
.SYNOPSIS
  Pins the mod repos' CI callers to one ci commit (distribution story 16).
.DESCRIPTION
  Each mod repo's .github/workflows/ci.yml calls NuclearNightmare-Community/ci/.github/workflows/mod.yml@<sha> and passes
  the same SHA as ci-ref (a called workflow can't learn its own commit). This rewrites both, in every repo given, to
  -Sha (default: the ci repo's main, <workspace>/ci). With -Version, the "# vX.Y.Z" comment after uses: changes too.
  It only edits the files; commit them in each repo (in a worktree, merged to main) and push after ci itself is pushed.
  A repo without the caller, or a caller without both pins, is an error (exit 1); the other repos are still written.
.PARAMETER Repos
  Mod repo folders (or worktrees). Default: the eight released mod repos under <workspace>/mods.
.EXAMPLE
  ./tools/ci/pin.ps1
  ./tools/ci/pin.ps1 -Sha 0123456789abcdef0123456789abcdef01234567 -Repos mods/waypoints/.worktrees/c
#>
param([string] $Sha, [string[]] $Repos, [string] $Version)
$ErrorActionPreference = 'Stop'

$workspace = Split-Path (Split-Path $PSScriptRoot)
if (-not $Sha) {
    $Sha = "$(git -C (Join-Path $workspace 'ci') rev-parse --verify --quiet 'refs/heads/main' 2>$null)".Trim()
    if (-not $Sha) { Write-Host "FAIL no -Sha and no main branch in $(Join-Path $workspace 'ci')"; exit 1 }
}
if ($Sha -cnotmatch '^[0-9a-f]{40}$') { Write-Host "FAIL -Sha '$Sha' is not a full 40-hex commit SHA"; exit 1 }
if ($Version -and $Version -cnotmatch '^v\d+\.\d+\.\d+$') { Write-Host "FAIL -Version '$Version' is not vX.Y.Z"; exit 1 }
if (-not $Repos) {
    $Repos = 'Nucleus', 'waypoints', 'hud-clock', 'custom-game-settings', 'imposter-panel-fix', 'whistle-mute', 'random-mode', 'mod-manager' |
        ForEach-Object { Join-Path $workspace "mods/$_" }
}

$usesRx = '(?m)^(\s*uses:\s*NuclearNightmare-Community/ci/\.github/workflows/mod\.yml@)[0-9a-f]{40}( # )(v\d+\.\d+\.\d+)[ \t]*(?=\r?$)'
$refRx = '(?m)^(\s*ci-ref:\s*)[0-9a-f]{40}[ \t]*(?=\r?$)'
$bad = 0
foreach ($r in $Repos) {
    $f = Join-Path $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($r) '.github/workflows/ci.yml'
    if (-not (Test-Path -LiteralPath $f -PathType Leaf)) { Write-Host "FAIL no caller: $f"; $bad++; continue }
    $text = [IO.File]::ReadAllText($f)
    if ([regex]::Matches($text, $usesRx).Count -ne 1 -or [regex]::Matches($text, $refRx).Count -ne 1) {
        Write-Host "FAIL $f needs exactly one 'uses: ...mod.yml@<sha> # vX.Y.Z' line and one 'ci-ref: <sha>' line"; $bad++; continue
    }
    $new = [regex]::Replace($text, $usesRx, { param($m) $m.Groups[1].Value + $Sha + $m.Groups[2].Value + $(if ($Version) { $Version } else { $m.Groups[3].Value }) })
    $new = [regex]::Replace($new, $refRx, { param($m) $m.Groups[1].Value + $Sha })
    if ($new -ceq $text) { Write-Host "unchanged: $f"; continue }
    [IO.File]::WriteAllText($f, $new, [Text.UTF8Encoding]::new($false))
    Write-Host "pinned: $f -> $Sha"
}
exit ([int] ($bad -gt 0))
