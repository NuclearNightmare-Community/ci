#Requires -Version 7
<#
.SYNOPSIS
  Publishes the CI rules to every mod repo: sync, push ci, pin, push, wait for each repo's CI run (workflow tooling 6).
.DESCRIPTION
  Replaces the hand sequence sync.ps1 -> commit and merge in ci/ -> push -> pin.ps1 -> commit and merge per repo -> push
  -> look at the runs. It PUSHES, so the user runs it; run it with -WhatIf first.
  1. In a temporary worktree of the workspace's main (never the checkout you stand in) runs that main's
     tools/ci/sync.ps1 into a worktree of the ci repo; commits what changed, fast-forwards ci's main, pushes it.
  2. In a worktree of each mod repo's main runs that main's tools/ci/pin.ps1 at ci's main commit; commits what changed,
     fast-forwards the repo's main (reflog action "ci-publish", so guard.ps1's merge check does not judge the chore)
     and pushes it. A repo already pinned is left alone.
  3. Waits (gh run list) for the CI run of each pushed commit and reports it.
  Prints one "PASS|FAIL|SKIP|WHATIF <step>: <detail>" line per step and one per repo; exit 1 if any failed. A failed
  ci push stops everything before any mod repo is touched; one failed repo does not stop the others.
  -WhatIf changes nothing: it checks the preconditions and says what it would do and which repos are already pinned.
.PARAMETER Workspace
  The main checkout (holds ci/ and mods/). Default: the checkout this script is in.
.PARAMETER Repos
  Mod repo folders, or names under <Workspace>/mods. Default: the eight released mod repos (as pin.ps1).
.PARAMETER Remote
  The remote to push to. Default: origin.
.PARAMETER NoWatch
  Push but do not wait for CI (gh is then not needed).
.PARAMETER StartMinutes
  How long to wait for a run to appear for a pushed commit. Default 3.
.PARAMETER TimeoutMinutes
  How long to wait for the runs to finish. Default 20.
.PARAMETER PollSeconds
  Seconds between gh calls. Default 15.
.EXAMPLE
  pwsh -NoProfile -File tools/ci/publish.ps1 -WhatIf
  pwsh -NoProfile -File tools/ci/publish.ps1
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [string] $Workspace,
    [string[]] $Repos,
    [string] $Remote = 'origin',
    [switch] $NoWatch,
    [int] $StartMinutes = 3,
    [int] $TimeoutMinutes = 20,
    [int] $PollSeconds = 15
)
$ErrorActionPreference = 'Stop'
. (Join-Path (Split-Path $PSScriptRoot) 'lanes/lanes-lib.ps1')

$whatIf = [bool] $WhatIfPreference
$script:failed = 0
function Step([string] $Status, [string] $Name, [string] $Detail) {
    if ($Status -eq 'FAIL') { $script:failed++ }
    Write-Host "$Status ${Name}: $Detail"
}
function Finish { if ($script:failed) { exit 1 } else { exit 0 } }

if (-not $Workspace) { $Workspace = Split-Path (Split-Path $PSScriptRoot) }
$ws = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Workspace)
$ciRepo = Join-Path $ws 'ci'
if (-not $Repos) {
    $Repos = 'Nucleus', 'waypoints', 'hud-clock', 'custom-game-settings', 'imposter-panel-fix', 'whistle-mute', 'random-mode', 'mod-manager'
}
$env:GIT_TERMINAL_PROMPT = '0'
foreach ($r in $Repos) {
    $isPath = $r.Contains('/') -or $r.Contains(':') -or $r.Contains([string][char]92)
    if (-not $isPath -and ($r -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]*$' -or $r.EndsWith('.'))) { Write-Host "FAIL input: '$r' is not a mod repo name or a folder path"; exit 1 }
}
$repoDirs = foreach ($r in $Repos) {
    if ($r -match '[\\/:]') { $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($r) } else { Join-Path $ws "mods\$r" }
}

function Get-Sha([string] $Dir, [string] $Rev) {
    $r = Invoke-Git $Dir @('rev-parse', '--verify', '--quiet', $Rev)
    if ($r.Code -eq 0) { $r.Lines[0] } else { $null }
}

# Fast-forwards main to a branch: a merge when main is checked out here, else a ref update (git refuses a non-fast-forward).
function Merge-Main([string] $Dir, [string] $Branch) {
    $cur = (Invoke-Git $Dir @('rev-parse', '--abbrev-ref', 'HEAD')).Text
    if ($cur -eq 'main') {
        $env:GIT_REFLOG_ACTION = 'ci-publish'
        try { return Invoke-Git $Dir @('merge', '--ff-only', $Branch) } finally { Remove-Item Env:\GIT_REFLOG_ACTION -ErrorAction SilentlyContinue }
    }
    Invoke-Git $Dir @('fetch', '.', "${Branch}:main")
}

# Checks one repo's preconditions; returns $null when fine, else the reason.
function Test-Repo([string] $Dir, [string] $WtName) {
    if (-not (Test-Path -LiteralPath $Dir -PathType Container)) { return "not found: $Dir" }
    if ((Invoke-Git $Dir @('rev-parse', '--show-toplevel')).Code -ne 0) { return "not a git repository: $Dir" }
    if (-not (Get-Sha $Dir 'refs/heads/main')) { return 'no main branch' }
    if ((Invoke-Git $Dir @('remote', 'get-url', $Remote)).Code -ne 0) { return "no remote '$Remote'" }
    $st = Invoke-Git $Dir @('status', '--porcelain')
    if ($st.Text) { return 'the checkout has uncommitted changes (commit or move them first)' }
    if (Test-Path -LiteralPath (Join-Path $Dir ".worktrees/$WtName")) { return "leftover worktree .worktrees/$WtName (remove it: git worktree remove --force)" }
    # Only a main that equals the remote's is pushed: unreleased local commits must not ride along with a chore.
    $f = Invoke-Git $Dir @('fetch', '--quiet', $Remote, 'main')
    if ($f.Code -ne 0) { return "cannot fetch $Remote/main: $($f.Text)" }
    $mine = Get-Sha $Dir 'refs/heads/main'; $theirs = Get-Sha $Dir 'FETCH_HEAD'
    if ($mine -ne $theirs) {
        $n = (Invoke-Git $Dir @('rev-list', '--left-right', '--count', 'main...FETCH_HEAD')).Text -split '\s+'
        return "main differs from $Remote/main ($($n[0]) ahead, $($n[1]) behind): push or reset it first, so only the pin goes out"
    }
    $null
}

function Get-Slug([string] $Dir) {
    $url = (Invoke-Git $Dir @('remote', 'get-url', $Remote)).Text
    if ($url -match 'github\.com[:/]([^/\s]+)/([^/\s]+?)(?:\.git)?/?$') { return "$($Matches[1])/$($Matches[2])" }
    "NuclearNightmare-Community/$(Split-Path -Leaf $Dir)"
}

# --- preconditions ---------------------------------------------------------------------------------------------------
if (-not (Get-Command git -ErrorAction SilentlyContinue)) { Step FAIL input 'git is not on PATH'; Finish }
if (-not $NoWatch -and -not $whatIf -and -not (Get-Command gh -ErrorAction SilentlyContinue)) {
    Step FAIL input 'gh is not on PATH (install it, or pass -NoWatch)'; Finish
}
if ((Invoke-Git $ws @('rev-parse', '--git-dir')).Code -ne 0 -or -not (Get-Sha $ws 'refs/heads/main')) {
    Step FAIL workspace "no git repository with a main branch at $ws (pass -Workspace)"; Finish
}
$why = Test-Repo $ciRepo 's'
if ($why) { Step FAIL ci $why; Finish }
$bad = 0
if (@($repoDirs | ForEach-Object { (Split-Path -Leaf $_).ToLowerInvariant() } | Select-Object -Unique).Count -ne @($repoDirs).Count) {
    Step FAIL input 'two repos have the same folder name (or one is listed twice)'; Finish
}
foreach ($d in $repoDirs) {
    $why = Test-Repo $d 'p'
    if ($why) { Step FAIL (Split-Path -Leaf $d) $why; $bad++ }
}
if (Test-Path -LiteralPath (Join-Path $ws '.worktrees/pm')) {
    Step FAIL workspace 'leftover worktree .worktrees/pm (remove it: git worktree remove --force)'; $bad++
}
if ($bad) { Finish }
Step PASS preconditions "ci and $($repoDirs.Count) mod repos are clean, have main and remote '$Remote'"

# --- -WhatIf ---------------------------------------------------------------------------------------------------------
if ($whatIf) {
    $main = Get-Sha $ws 'refs/heads/main'
    Step WHATIF sync "would run tools/ci/sync.ps1 from $($main.Substring(0, 9)) (workspace main) into a ci worktree, commit if the copies differ, push ci main"
    $ciMain = Get-Sha $ciRepo 'refs/heads/main'
    foreach ($d in $repoDirs) {
        $name = Split-Path -Leaf $d
        $yml = (Invoke-Git $d @('show', 'main:.github/workflows/ci.yml')).Text
        $pinned = [regex]::Match($yml, 'mod\.yml@([0-9a-f]{40})').Groups[1].Value
        if ($pinned -eq $ciMain) {
            Step WHATIF $name "pinned to the current ci main $($ciMain.Substring(0, 9)); would stay unless sync changes ci"
        } else {
            Step WHATIF $name "would pin to the new ci main (now $(if ($pinned) { $pinned.Substring(0, 9) } else { 'no pin' })), commit, merge into main, push$(if (-not $NoWatch) { ', wait for CI' })"
        }
    }
    Finish
}

# --- 1. ci: sync from the workspace's main, push -----------------------------------------------------------------------
$stamp = (Get-Date).ToString('yyyyMMddHHmmss')
$pm = Join-Path $ws '.worktrees/pm'
$cs = Join-Path $ciRepo '.worktrees/s'
$syncBranch = "ci-sync-$stamp"
$wtCleanup = [System.Collections.Generic.List[object]]::new()
function Add-Worktree([string] $Repo, [string] $Path, [string[]] $Add) {
    $r = Invoke-Git $Repo (@('worktree', 'add') + $Add)
    if ($r.Code -eq 0) { $wtCleanup.Add(@{ Repo = $Repo; Path = $Path }) }
    $r
}
function Remove-Worktrees([string] $Keep) {
    $mine = @($wtCleanup | Where-Object { -not $Keep -or $_.Path -ne $Keep })
    foreach ($w in $mine) {
        Invoke-Git $w.Repo @('worktree', 'remove', '--force', $w.Path) | Out-Null
        if (Test-Path -LiteralPath $w.Path) { Remove-Item -LiteralPath $w.Path -Recurse -Force -ErrorAction SilentlyContinue }
        Invoke-Git $w.Repo @('worktree', 'prune') | Out-Null
    }
    foreach ($w in $mine) { $wtCleanup.Remove($w) | Out-Null }
}
$pushed = @()
$results = [ordered]@{}
try {
    $mainSha = Get-Sha $ws 'refs/heads/main'
    $r = Add-Worktree $ws $pm @('--detach', $pm, 'main')
    if ($r.Code -ne 0) { Step FAIL sync "cannot make a worktree of main: $($r.Text)"; Finish }
    $r = Add-Worktree $ciRepo $cs @('-b', $syncBranch, $cs, 'main')
    if ($r.Code -ne 0) { Step FAIL sync "cannot make a ci worktree: $($r.Text)"; Finish }

    $pwsh = (Get-Process -Id $PID).Path
    $out = & $pwsh -NoProfile -NonInteractive -File (Join-Path $pm 'tools/ci/sync.ps1') -Ci $cs 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0) { Step FAIL sync "sync.ps1 from main failed: $($out.Trim())"; Finish }

    Invoke-Git $cs @('add', '-A') | Out-Null
    if ((Invoke-Git $cs @('diff', '--cached', '--quiet')).Code -ne 0) {
        $r = Invoke-Git $cs @('commit', '-q', '-m', "Sync the generated copies from the workspace's main ($($mainSha.Substring(0, 9)))")
        if ($r.Code -ne 0) { Step FAIL sync "commit failed: $($r.Text)"; Finish }
        $r = Merge-Main $ciRepo $syncBranch
        if ($r.Code -ne 0) { Step FAIL sync "cannot fast-forward ci main: $($r.Text)"; Finish }
        Step PASS sync "ci copies updated from workspace main $($mainSha.Substring(0, 9)); committed on ci main"
    } else {
        Step SKIP sync 'ci copies already match workspace main'
    }
    $ciSha = Get-Sha $ciRepo 'refs/heads/main'
    $r = Invoke-Git $ciRepo @('push', $Remote, 'main')
    if ($r.Code -ne 0) { Step FAIL ci "push failed, nothing else was touched: $($r.Text)"; Finish }
    Step PASS ci "pushed ci main $($ciSha.Substring(0, 9))"
    Remove-Worktrees -Keep $pm

    # --- 2. every mod repo: pin, commit, merge, push ------------------------------------------------------------------
    foreach ($d in $repoDirs) {
        $name = Split-Path -Leaf $d
        $wt = Join-Path $d '.worktrees/p'
        $branch = "ci-pin-$stamp"
        try {
            $r = Add-Worktree $d $wt @('-b', $branch, $wt, 'main')
            if ($r.Code -ne 0) { $results[$name] = "FAIL cannot make a worktree: $($r.Text)"; continue }
            $out = & $pwsh -NoProfile -NonInteractive -File (Join-Path $pm 'tools/ci/pin.ps1') -Sha $ciSha -Repos $wt 2>&1 | Out-String
            if ($LASTEXITCODE -ne 0) { $results[$name] = "FAIL pin.ps1: $($out.Trim())"; continue }
            Invoke-Git $wt @('add', '-A') | Out-Null
            if ((Invoke-Git $wt @('diff', '--cached', '--quiet')).Code -eq 0) { $results[$name] = "SKIP already pinned to $($ciSha.Substring(0, 9))"; continue }
            $r = Invoke-Git $wt @('commit', '-q', '-m', "Pin CI to the ci repo's main ($($ciSha.Substring(0, 9)))")
            if ($r.Code -ne 0) { $results[$name] = "FAIL commit: $($r.Text)"; continue }
            $r = Merge-Main $d $branch
            if ($r.Code -ne 0) { $results[$name] = "FAIL cannot fast-forward main (nothing pushed): $($r.Text)"; continue }
            $r = Invoke-Git $d @('push', $Remote, 'main')
            if ($r.Code -ne 0) { $results[$name] = "FAIL push failed (main is updated locally): $($r.Text)"; continue }
            $tip = Get-Sha $d 'refs/heads/main'
            $pushed += [pscustomobject]@{ Name = $name; Dir = $d; Tip = $tip }
            $results[$name] = "PASS pinned to $($ciSha.Substring(0, 9)), pushed $($tip.Substring(0, 9))"
        } finally {
            Remove-Worktrees -Keep $pm
            Invoke-Git $d @('branch', '-D', $branch) | Out-Null
        }
    }

    # --- 3. wait for the CI runs --------------------------------------------------------------------------------------
    if (-not $NoWatch) {
        $clock = [Diagnostics.Stopwatch]::StartNew()
        $pending = [System.Collections.Generic.List[object]]::new($pushed)
        $seen = @{}
        while ($pending.Count) {
            foreach ($p in @($pending)) {
                $slug = Get-Slug $p.Dir
                $errFile = [IO.Path]::GetTempFileName()
                try {
                    $json = (& gh run list --repo $slug --commit $p.Tip --json 'databaseId,status,conclusion,url' --limit 10 2>$errFile) | Out-String
                    $code = $LASTEXITCODE
                    $err = [IO.File]::ReadAllText($errFile).Trim()
                    if ($code -ne 0) { throw "gh run list failed: $err" }
                    $runs = @($json | ConvertFrom-Json)
                } catch {
                    $results[$p.Name] = "FAIL $($results[$p.Name] -replace '^PASS ', ''); $($_.Exception.Message)"; $pending.Remove($p) | Out-Null; continue
                } finally { Remove-Item -LiteralPath $errFile -Force -ErrorAction SilentlyContinue }
                if ($runs.Count) { $seen[$p.Name] = $true }
                $done = $runs.Count -gt 0 -and -not ($runs | Where-Object { $_.status -ne 'completed' })
                if ($done) {
                    $bad = @($runs | Where-Object { $_.conclusion -notin 'success', 'skipped', 'neutral' })
                    $url = $runs[0].url
                    $results[$p.Name] = if ($bad) { "FAIL $($results[$p.Name] -replace '^PASS ', ''); CI $($bad[0].conclusion): $url" } else { "$($results[$p.Name]); CI success: $url" }
                    $pending.Remove($p) | Out-Null
                } elseif (-not $seen[$p.Name] -and $clock.Elapsed.TotalMinutes -ge $StartMinutes) {
                    $results[$p.Name] = "FAIL $($results[$p.Name] -replace '^PASS ', ''); no CI run appeared in $StartMinutes min"; $pending.Remove($p) | Out-Null
                } elseif ($clock.Elapsed.TotalMinutes -ge $TimeoutMinutes) {
                    $results[$p.Name] = "FAIL $($results[$p.Name] -replace '^PASS ', ''); CI still running after $TimeoutMinutes min"; $pending.Remove($p) | Out-Null
                }
            }
            if ($pending.Count) { Start-Sleep -Seconds $PollSeconds }
        }
    } else {
        foreach ($p in $pushed) { $results[$p.Name] += '; CI not watched' }
    }
} finally {
    Remove-Worktrees
    if (Test-Path -LiteralPath $ciRepo) { Invoke-Git $ciRepo @('branch', '-D', $syncBranch) | Out-Null }
}

foreach ($k in $results.Keys) {
    $v = $results[$k]
    $status, $rest = $v -split ' ', 2
    Step $status $k $rest
}
Finish
