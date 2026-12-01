# Helpers for tools/lanes/merge.ps1 (dot-sourced). Nothing here writes outside the repo or the merge worktree.

$script:AppendOnlyLeaves = @('deferred-work.md', 'mod-repo-merges.md', '.memlog.md')

# Runs git in a directory. Returns Code and Lines (stdout and stderr, one string per line).
function Invoke-Git([string] $Dir, [string[]] $GitArgs) {
    $out = & git -C $Dir -c core.quotepath=false @GitArgs 2>&1 | ForEach-Object { "$_" }
    [pscustomobject]@{ Code = $LASTEXITCODE; Lines = @($out); Text = (@($out) -join "`n").Trim() }
}

function Get-Worktrees([string] $Repo) {
    $r = Invoke-Git $Repo @('worktree', 'list', '--porcelain')
    $list = @(); $cur = $null
    foreach ($l in $r.Lines) {
        if ($l -match '^worktree (.+)$') { $cur = [pscustomobject]@{ Path = $Matches[1]; Branch = $null }; $list += $cur }
        elseif ($l -match '^branch refs/heads/(.+)$' -and $cur) { $cur.Branch = $Matches[1] }
    }
    $list
}

function Test-SamePath([string] $A, [string] $B) {
    $n = { param($p) ([IO.Path]::GetFullPath($p)).TrimEnd('\', '/').Replace('/', '\') }
    (& $n $A) -ieq (& $n $B)
}

# A lane is a branch name, a worktree folder's leaf name or a path of a worktree. Returns the branch name or $null.
function Resolve-Lane([string] $Repo, [string] $Lane) {
    if ([string]::IsNullOrWhiteSpace($Lane)) { return $null }
    if ((Invoke-Git $Repo @('show-ref', '--verify', '--quiet', "refs/heads/$Lane")).Code -eq 0) { return $Lane }
    $wts = Get-Worktrees $Repo
    $isPath = $Lane -match '[\\/]' -and (Test-Path -LiteralPath $Lane)
    foreach ($w in $wts) {
        if (-not $w.Branch) { continue }
        if ($isPath -and (Test-SamePath $w.Path $Lane)) { return $w.Branch }
    }
    if (-not ($Lane -match '[\\/]')) {
        foreach ($w in $wts) {
            if ($w.Branch -and (Split-Path -Leaf $w.Path) -ieq $Lane) { return $w.Branch }
        }
    }
    $null
}

function Test-AppendOnly([string] $Path) { $script:AppendOnlyLeaves -contains (($Path -split '/')[-1]) }

# Parses "git merge-tree --write-tree" output (without --name-only): the tree id and, per conflicted path, its stages.
function Read-MergeTree([string[]] $Lines) {
    $tree = $Lines[0]
    $stages = @{}
    foreach ($l in $Lines | Select-Object -Skip 1) {
        if ($l -eq '') { break }
        if ($l -match '^\d+ [0-9a-f]+ ([123])\t(.+)$') {
            if (-not $stages.ContainsKey($Matches[2])) { $stages[$Matches[2]] = @() }
            $stages[$Matches[2]] += [int]$Matches[1]
        }
    }
    [pscustomobject]@{ Tree = $tree; Stages = $stages }
}

# Both sides changed the file (stages 2 and 3 exist) and it is an append-only record: a union is allowed.
function Test-Unionable([string] $Path, [int[]] $Stages) {
    (Test-AppendOnly $Path) -and ($Stages -contains 2) -and ($Stages -contains 3)
}

# Resolves one conflicted file in the merge worktree as a union and stages it. Returns $true on success.
function Resolve-Union([string] $Worktree, [string] $Path) {
    $r = Invoke-Git $Worktree @('checkout-index', '--stage=all', '--temp', '--', $Path)
    if ($r.Code -ne 0 -or $r.Lines.Count -lt 1) { return $false }
    if ($r.Lines[-1] -notmatch '^(\S+) (\S+) (\S+)	') { return $false }
    $parts = @($Matches[1], $Matches[2], $Matches[3])
    $tmp = $parts | ForEach-Object { if ($_ -eq '.') { $null } else { Join-Path $Worktree $_ } }
    $made = @()
    try {
        $baseFile = $tmp[0]
        if (-not $baseFile) { $baseFile = Join-Path $Worktree ".nn-empty-$PID"; [IO.File]::WriteAllBytes($baseFile, [byte[]]@()); $made += $baseFile }
        $m = Invoke-Git $Worktree @('merge-file', '--union', $tmp[1], $baseFile, $tmp[2])
        if ($m.Code -ne 0) { return $false }
        [IO.File]::Copy($tmp[1], (Join-Path $Worktree $Path), $true)
        return ((Invoke-Git $Worktree @('add', '--', $Path)).Code -eq 0)
    } finally {
        foreach ($f in @($tmp) + $made) { if ($f -and (Test-Path -LiteralPath $f)) { Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue } }
    }
}

# Rule table: name, match (regex over repo-relative changed paths), command (script, relative to the merge worktree
# unless rooted), args ({repo} and {worktree} are replaced), optional requires (path relative to the repo; SKIP if absent).
function Get-DefaultRules {
    @(
        @{ name = 'site-fixtures'; match = '^(tools/release/tests/fixtures/|tools/release/(modid|verify)\.ps1$|_bmad-output/specs/spec-mod-manager-v2/categories\.md$|tools/site/)'
           command = 'tools/site/sync-fixtures.ps1'; args = @('-Check', '-Site', '{repo}/site'); requires = 'site' }
        @{ name = 'modid-tests'; match = '^tools/release/(modid\.ps1|verify\.ps1|base-pack|tests/(modid-cases\.json|run-modid-tests\.ps1))'
           command = 'tools/release/tests/run-modid-tests.ps1'; args = @() }
        @{ name = 'release-tests'; match = '^tools/release/'; command = 'tools/release/tests/run-tests.ps1'; args = @() }
        @{ name = 'spec-tests'; match = '^tools/spec/'; command = 'tools/spec/tests/run-story-tests.ps1'; args = @() }
        @{ name = 'testpass-tests'; match = '^tools/testpass/'; command = 'tools/testpass/tests/run-collect-tests.ps1'; args = @() }
        @{ name = 'ci-tests'; match = '^tools/ci/'; command = 'tools/ci/tests/run-pin-tests.ps1'; args = @() }
        @{ name = 'ci-publish-tests'; match = '^tools/(ci|lanes)/'; command = 'tools/ci/tests/run-publish-tests.ps1'; args = @() }
        @{ name = 'lanes-tests'; match = '^tools/lanes/'; command = 'tools/lanes/tests/run-merge-tests.ps1'; args = @() }
        @{ name = 'lanes-guard-tests'; match = '^tools/lanes/'; command = 'tools/lanes/tests/run-guard-tests.ps1'; args = @() }
    ) | ForEach-Object { [pscustomobject]$_ }
}

function Read-Rules([string] $Json) {
    $data = @(Get-Content -LiteralPath $Json -Raw | ConvertFrom-Json) | Where-Object { $null -ne $_ }
    if (-not $data.Count) { throw 'the rules file lists no rules' }
    $data | ForEach-Object {
        if (-not $_.name -or -not $_.match -or -not $_.command) { throw "rule needs name, match and command: $($_ | ConvertTo-Json -Compress)" }
        try { [void][regex]::new([string]$_.match) } catch { throw "rule $($_.name): match is not a valid regex" }
        [pscustomobject]@{ name = [string]$_.name; match = [string]$_.match; command = [string]$_.command
                           args = @($_.args | Where-Object { $null -ne $_ } | ForEach-Object { [string]$_ })
                           requires = if ($_.requires) { [string]$_.requires } else { $null } }
    }
}

function Test-RuleApplies($Rule, [string[]] $Changed) { [bool]($Changed | Where-Object { $_ -match $Rule.match } | Select-Object -First 1) }

# Moves main to the merge commit. Returns @{ Ok; Detail }. Leaves the merge branch alone either way.
function Update-Main([string] $Repo, [string] $OldMain, [string] $NewCommit) {
    $wt = Get-Worktrees $Repo | Where-Object { $_.Branch -eq 'main' } | Select-Object -First 1
    if (-not $wt) {
        $r = Invoke-Git $Repo @('update-ref', '-m', 'lane merge', 'refs/heads/main', $NewCommit, $OldMain)
        if ($r.Code -ne 0) { return @{ Ok = $false; Detail = "main moved during the checks (or could not be updated): rerun. $($r.Text)" } }
        return @{ Ok = $true; Detail = "main -> $($NewCommit.Substring(0, 9)) by update-ref" }
    }
    $cur = (Invoke-Git $Repo @('rev-parse', 'refs/heads/main')).Text
    if ($cur -ne $OldMain) { return @{ Ok = $false; Detail = 'main moved during the checks: rerun' } }
    $st = Invoke-Git $wt.Path @('status', '--porcelain', '--untracked-files=no')
    if ($st.Text) { return @{ Ok = $false; Detail = "main is checked out in $($wt.Path) with uncommitted changes; the merge branch is kept" } }
    $r = Invoke-Git $wt.Path @('merge', '--ff-only', $NewCommit)
    if ($r.Code -ne 0) { return @{ Ok = $false; Detail = "fast-forward in $($wt.Path) failed: $($r.Text)" } }
    @{ Ok = $true; Detail = "main -> $($NewCommit.Substring(0, 9)) by fast-forward in $($wt.Path)" }
}
