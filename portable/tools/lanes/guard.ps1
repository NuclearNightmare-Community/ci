#Requires -Version 7
<#
.SYNOPSIS
  Keeps unverified work out of a mod repo's main: a reference-transaction hook refuses a merge into main unless the
  merged tip carries a "verified" record (VM run passed, review ran).
.DESCRIPTION
  -Install [-Repo <dir>,...]   writes the hook into each repo (default: every mods/<name> repo of the main checkout).
                               An existing hook that is not ours is never replaced (FAIL).
  -Remove [-Repo ...]          removes our hook.
  -Record -Repo <dir> -Story <id> -Vm pass|fail -Review pass|fail [-Commit <rev>]
                               the line a story writes once its VM run and review are done: a git note on the commit
                               (default HEAD) in refs/notes/verified, "verified: vm=pass review=pass story=<id> at=<time>".
                               The note lives in the mod repo, so it is visible from every worktree and the story
                               worktree needs no access to this workspace.
  -Override <reason> -Repo <dir>  allows the next merge into main once and logs the reason (or set NN_GUARD_OVERRIDE).
  -Check                       internal: what the hook runs. Reads "old new ref" lines on stdin.
  The hook only judges updates of refs/heads/main made by a merge or pull (GIT_REFLOG_ACTION), so release commits
  made directly on main are not blocked. For a merge commit it judges the merged-in parent, otherwise the new tip.
  Blocked and overridden updates are logged in <git dir>/nn-guard.log. If the script is missing the hook warns and lets
  the merge through (reinstall from the main checkout). One "PASS|FAIL|SKIP <step>: <detail>" line per step.
.EXAMPLE
  pwsh -NoProfile -File tools/lanes/guard.ps1 -Install
  pwsh -NoProfile -File tools/lanes/guard.ps1 -Record -Repo mods/waypoints -Story 7 -Vm pass -Review pass
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [switch] $Install,
    [switch] $Remove,
    [switch] $Record,
    [switch] $Check,
    [string] $Override,
    [string[]] $Repo,
    [string] $Story,
    [ValidateSet('pass', 'fail')][string] $Vm,
    [ValidateSet('pass', 'fail')][string] $Review,
    [string] $Commit = 'HEAD'
)
$ErrorActionPreference = 'Stop'
$isWhatIf = [bool]$WhatIfPreference
$WhatIfPreference = $false
. (Join-Path $PSScriptRoot 'lanes-lib.ps1')

$script:failed = $false
function Step([string] $Status, [string] $Name, [string] $Detail) {
    if ($Status -eq 'FAIL') { $script:failed = $true }
    $line = "${Status} ${Name}: $Detail"
    if ($Check) { [Console]::Error.WriteLine($line) } else { Write-Host $line }
}
function Finish { if ($script:failed) { exit 1 } else { exit 0 } }
$marker = '# nn-guard'
$notesRef = 'verified'
$okLine = '^verified: vm=pass review=pass( |$)'

function Get-CommonDir([string] $Dir) {
    $r = Invoke-Git $Dir @('rev-parse', '--path-format=absolute', '--git-common-dir')
    if ($r.Code -ne 0) { return $null }
    $r.Lines[0]
}

# --- hook side -------------------------------------------------------------------------------------------------------
if ($Check) {
    $common = Get-CommonDir '.'
    if (-not $common) { exit 0 }
    $log = Join-Path $common 'nn-guard.log'
    $action = "$env:GIT_REFLOG_ACTION"
    $bad = @()
    foreach ($l in [Console]::In.ReadToEnd() -split "`r?`n") {
        if ($l -notmatch '^([0-9a-f]{40}) ([0-9a-f]{40}) (\S+)$') { continue }
        $old, $new, $ref = $Matches[1], $Matches[2], $Matches[3]
        if ($ref -ne 'refs/heads/main' -or $new -match '^0+$' -or $old -eq $new) { continue }
        if ($action -notmatch '^(merge|pull)') { continue }
        $parents = @((Invoke-Git '.' @('rev-list', '--parents', '-n', '1', $new)).Text -split ' ' | Select-Object -Skip 1)
        $targets = if ($parents.Count -ge 2) { $parents | Select-Object -Skip 1 } else { @($new) }
        foreach ($t in $targets) {
            $n = Invoke-Git '.' @('notes', "--ref=$notesRef", 'show', $t)
            if ($n.Code -ne 0 -or $n.Text -notmatch $okLine) { $bad += $t.Substring(0, 9) }
        }
        if ($bad) {
            $reason = $env:NN_GUARD_OVERRIDE
            $once = Join-Path $common 'nn-guard-override'
            if (-not $reason -and (Test-Path -LiteralPath $once)) { $reason = (Get-Content -LiteralPath $once -Raw).Trim(); Remove-Item -LiteralPath $once -Force }
            $stamp = (Get-Date).ToString('s')
            if ($reason) {
                Add-Content -LiteralPath $log "$stamp OVERRIDE $ref $($new.Substring(0, 9)) unverified $($bad -join ',') reason: $reason"
                Step PASS guard "override logged: $reason"
                $bad = @()
            } else {
                Add-Content -LiteralPath $log "$stamp BLOCKED $ref $($new.Substring(0, 9)) unverified $($bad -join ',')"
            }
        }
    }
    if ($bad) {
        Step FAIL guard "merge into main refused: $($bad -join ', ') has no 'verified: vm=pass review=pass' record. Run the VM test and review, then guard.ps1 -Record; or guard.ps1 -Override <reason>."
    }
    Finish
}

# --- tool side -------------------------------------------------------------------------------------------------------
if (-not (Get-Command git -ErrorAction SilentlyContinue)) { Step FAIL input 'git is not on PATH'; Finish }
if (@($Install, $Remove, $Record, [bool]$Override).Where({ $_ }).Count -ne 1) {
    Step FAIL input 'give exactly one of -Install, -Remove, -Record, -Override'; Finish
}

# Mod repos: -Repo, or every mods/<name> that is its own repository, in the main checkout of this workspace.
function Get-Repos {
    if ($Repo) { return @($Repo) }
    $common = Get-CommonDir $PSScriptRoot
    $root = Split-Path $common
    @(Get-ChildItem -LiteralPath (Join-Path $root 'mods') -Directory -ErrorAction SilentlyContinue |
        Where-Object { Test-Path -LiteralPath (Join-Path $_.FullName '.git') } | ForEach-Object FullName)
}
function Resolve-Top([string] $Dir) {
    $t = Invoke-Git $Dir @('rev-parse', '--show-toplevel')
    if ($t.Code -ne 0) { return $null }
    (Resolve-Path -LiteralPath $t.Lines[0]).Path
}

if ($Record) {
    if (-not $Repo -or $Repo.Count -ne 1) { Step FAIL input '-Record needs exactly one -Repo'; Finish }
    if (-not $Story -or -not $Vm -or -not $Review) { Step FAIL input '-Record needs -Story, -Vm and -Review'; Finish }
    if ($Story -notmatch '^[\w.\-/ ]{1,80}$') { Step FAIL input 'the story id has unusual characters'; Finish }
    $top = Resolve-Top $Repo[0]
    if (-not $top) { Step FAIL repo "not a git repository: $($Repo[0])"; Finish }
    $sha = Invoke-Git $top @('rev-parse', '--verify', "$Commit^{commit}")
    if ($sha.Code -ne 0) { Step FAIL commit "no such commit: $Commit"; Finish }
    $line = "verified: vm=$Vm review=$Review story=$Story at=$((Get-Date).ToString('s'))"
    if ($isWhatIf) { Step SKIP record "would note $($sha.Text.Substring(0, 9)): $line"; Finish }
    $r = Invoke-Git $top @('notes', "--ref=$notesRef", 'add', '-f', '-m', $line, $sha.Text)
    if ($r.Code -ne 0) { Step FAIL record $r.Text; Finish }
    Step PASS record "$(Split-Path -Leaf $top) $($sha.Text.Substring(0, 9)): $line"
    Finish
}

$repos = @(Get-Repos)
if (-not $repos) { Step FAIL repos 'no mod repos found (pass -Repo)'; Finish }

if ($Override) {
    if ($repos.Count -ne 1) { Step FAIL input '-Override needs exactly one -Repo'; Finish }
    $top = Resolve-Top $repos[0]
    if (-not $top) { Step FAIL repo "not a git repository: $($repos[0])"; Finish }
    $common = Get-CommonDir $top
    if ($isWhatIf) { Step SKIP override "would allow the next merge into main of $(Split-Path -Leaf $top): $Override"; Finish }
    [IO.File]::WriteAllText((Join-Path $common 'nn-guard-override'), ($Override -replace '\s+', ' '))
    Step PASS override "next merge into main of $(Split-Path -Leaf $top) is allowed once; logged when used"
    Finish
}

$guard = (Join-Path $PSScriptRoot 'guard.ps1') -replace '\\', '/'
$hookBody = ((@(
    '#!/bin/sh'
    "$marker (tools/lanes/guard.ps1): refuses a merge into main without a verified record"
    '[ "$1" = "prepared" ] || exit 0'
    "GUARD='$guard'"
    'if [ ! -f "$GUARD" ]; then echo "nn-guard: $GUARD is missing; this merge was not checked (reinstall the guard)" >&2; exit 0; fi'
    'exec pwsh -NoProfile -File "$GUARD" -Check'
) -join "`n") + "`n")

foreach ($r in $repos) {
    $top = Resolve-Top $r
    $name = if ($top) { Split-Path -Leaf $top } else { "$r" }
    if (-not $top) { Step FAIL $name 'not a git repository'; continue }
    $hp = (Invoke-Git $top @('rev-parse', '--path-format=absolute', '--git-path', 'hooks')).Lines[0]
    $file = Join-Path $hp 'reference-transaction'
    $existing = if (Test-Path -LiteralPath $file) { Get-Content -LiteralPath $file -Raw } else { $null }
    if ($existing -and $existing -notmatch [regex]::Escape($marker)) {
        Step FAIL $name "a reference-transaction hook that is not ours exists: $file"; continue
    }
    if ($Remove) {
        if (-not $existing) { Step SKIP $name 'no guard installed'; continue }
        if ($isWhatIf) { Step SKIP $name 'would remove the guard'; continue }
        Remove-Item -LiteralPath $file -Force
        Step PASS $name 'guard removed'
    } else {
        if ($isWhatIf) { Step SKIP $name "would install $file"; continue }
        New-Item -ItemType Directory -Force $hp | Out-Null
        [IO.File]::WriteAllText($file, $hookBody, [Text.UTF8Encoding]::new($false))
        Step PASS $name "guard installed: $file"
    }
}
Finish
