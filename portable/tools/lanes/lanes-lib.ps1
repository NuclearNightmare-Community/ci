<#
.SYNOPSIS
  Shared helpers of tools/lanes/queue.ps1 and status.ps1 (dot-source it): where a lane lives, the queue file's lines,
  the summary file, a story's status, and what a bmad-loop run's journal says.
#>

# The primary checkout of the repo that holds $From (a lane's worktree or the checkout itself).
function Get-LaneMainCheckout([string] $From = $PSScriptRoot) {
    $gc = & git -C $From rev-parse --path-format=absolute --git-common-dir 2>$null
    if ($LASTEXITCODE -ne 0 -or -not $gc) { throw "$From is not in a git repository." }
    Split-Path ($gc -replace '/', '\')
}

# Lane 'main' is the primary checkout; lane 'x' is the worktree whose folder is named x (C:\nw\d is lane d), never one under .worktrees.
function Get-LaneWorkspace([Parameter(Mandatory)] [string] $Lane, [string] $From = $PSScriptRoot) {
    if ($Lane -notmatch '^[A-Za-z0-9][A-Za-z0-9_-]{0,15}$') { throw "Lane '$Lane' must be a short plain name (a letter or digit, then up to 15 of A-Z a-z 0-9 _ -)." }
    $main = Get-LaneMainCheckout $From
    if ($Lane -eq 'main') { return $main }
    foreach ($l in (& git -C $main worktree list --porcelain 2>$null)) {
        if ($l -match '^worktree (.+)$') {
            $w = $Matches[1] -replace '/', '\'
            if ((Split-Path $w -Leaf) -ceq $Lane -and $w -notmatch '[\\/]\.worktrees[\\/]') { return $w }
        }
    }
    throw "No lane '$Lane': no worktree of $main has a folder named '$Lane' (outside .worktrees)."
}

function Get-LaneFiles([Parameter(Mandatory)] [string] $Workspace) {
    [pscustomobject]@{
        Queue = Join-Path $Workspace '.lane-queue.txt'      # the not-yet-started items, one per line
        Pid   = Join-Path $Workspace '.lane-queue.pid'      # the runner's process id while it runs
        Halt  = Join-Path $Workspace '.lane-queue.halt'     # exists: the runner stops after the item it is on
        Hist  = Join-Path $Workspace '.lane-queue.log'      # every item the runner took off the queue, with the time
    }
}

# Runs $Body holding a machine-wide mutex for this lane's queue file, so an edit never meets the runner taking an item.
function Use-LaneQueueLock([Parameter(Mandatory)] [string] $Workspace, [Parameter(Mandatory)] [scriptblock] $Body) {
    $sha = [Security.Cryptography.SHA256]::Create()
    $h = [BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($Workspace.ToLowerInvariant()))).Replace('-', '').Substring(0, 16)
    $m = [Threading.Mutex]::new($false, "Global\nn-lane-queue-$h") # portable-ok: a mutex namespace, not a path
    $held = $false
    try {
        try { $held = $m.WaitOne(15000) } catch [Threading.AbandonedMutexException] { $held = $true }
        if (-not $held) { throw "The queue file of $Workspace is busy (mutex not free within 15 s)." }
        & $Body
    } finally { if ($held) { $m.ReleaseMutex() }; $m.Dispose() }
}

# The queue file as @{ Lines (all, comments and blanks too); Items (indexes into Lines of the item lines, in order) }.
function Read-LaneQueue([Parameter(Mandatory)] [string] $File) {
    $lines = @(if (Test-Path -LiteralPath $File) { Get-Content -LiteralPath $File })
    $items = @(); for ($i = 0; $i -lt $lines.Count; $i++) { if ($lines[$i].Trim() -and -not $lines[$i].TrimStart().StartsWith('#')) { $items += $i } }
    [pscustomobject]@{ Lines = $lines; Items = $items }
}

function Write-LaneQueue([Parameter(Mandatory)] [string] $File, [string[]] $Lines) {
    $tmp = "$File.tmp"
    [IO.File]::WriteAllLines($tmp, [string[]]@($Lines))
    Move-Item -LiteralPath $tmp -Destination $File -Force
}

# One item line -> @{ Verb; Text (everything after the verb); Words }, or throws for a line the runner can't run.
function ConvertFrom-LaneItem([Parameter(Mandatory)] [string] $Line) {
    $t = ($Line -replace '\s+#\s.*$', '').Trim()
    $w = @($t -split '\s+')
    $verb = $w[0]; $args1 = @($w | Select-Object -Skip 1); $text = ($args1 -join ' ')
    $fail = { param($m) throw "Queue line '$Line': $m" }
    switch ($verb) {
        'run' {
            if ($args1.Count -notin 2, 4 -or $args1[0] -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]*$' -or $args1[1] -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]*$') { & $fail 'run <spec folder name> <story id> [as <name>]' }
            $name = if ($args1.Count -eq 4) { if ($args1[2] -ne 'as' -or $args1[3] -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]{0,40}$') { & $fail 'run <spec> <id> as <name>' }; $args1[3] }
                    else { (($args1[0] -replace '^spec-', '') -replace '-v\d+$', '') + '-' + $args1[1] }
            return [pscustomobject]@{ Verb = $verb; Spec = $args1[0]; Id = $args1[1]; Name = $name; Text = $text }
        }
        'require' {
            if ($args1.Count -ne 2 -or ($args1 -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]*$').Count) { & $fail 'require <spec folder name> <story id>' }
            return [pscustomobject]@{ Verb = $verb; Spec = $args1[0]; Id = $args1[1]; Text = $text }
        }
        'resolve' {
            if ($args1.Count -lt 1 -or $args1[0] -notmatch '^\d{8}-\d{6}-[0-9a-f]{4}$' -or ($args1.Count -eq 2 -and $args1[1] -ne '--resume') -or $args1.Count -gt 2) { & $fail 'resolve <run id> [--resume]' }
            return [pscustomobject]@{ Verb = $verb; Run = $args1[0]; Resume = ($args1.Count -eq 2); Text = $text }
        }
        'resume' {
            if ($args1.Count -ne 1 -or $args1[0] -notmatch '^\d{8}-\d{6}-[0-9a-f]{4}$') { & $fail 'resume <run id>' }
            return [pscustomobject]@{ Verb = $verb; Run = $args1[0]; Text = $text }
        }
        { $_ -in 'wait-for', 'mark' } {
            if (-not $text -or $text.Length -gt 120 -or $text -match '[^\x20-\x7e]') { & $fail "$verb <marker text>" }
            return [pscustomobject]@{ Verb = $verb; Text = $text }
        }
        'wait-process' {
            if ($args1.Count -ne 1 -or $args1[0] -notmatch '^\d{1,9}$') { & $fail 'wait-process <pid>' }
            return [pscustomobject]@{ Verb = $verb; ProcessId = [int]$args1[0]; Text = $text }
        }
        'merge' {
            if ($args1.Count -ne 1 -or $args1[0] -ne 'main') { & $fail 'merge main' }
            return [pscustomobject]@{ Verb = $verb; Text = $text }
        }
        default { & $fail "unknown verb '$verb' (run, require, resolve, resume, wait-for, wait-process, mark, merge)" }
    }
}

# $true when story <Id> of <Spec> is done in the workspace (its story file's frontmatter).
function Test-LaneStoryDone([string] $Workspace, [string] $Spec, [string] $Id) {
    $f = Get-ChildItem (Join-Path $Workspace "_bmad-output/specs/$Spec/stories") -Filter "$Id-*.md" -ErrorAction SilentlyContinue | Select-Object -First 1
    [bool]($f -and ((Get-Content $f.FullName -TotalCount 8) -match "status: '?done"))
}

# The story a bmad-loop run is about, from the run's state.json: @{ Spec (folder name under _bmad-output/specs); Id }, or
# $null when the run, its spec folder or its story can't be read (a resolve item then merges nothing).
function Get-LaneRunStory([string] $Workspace, [string] $Run) {
    try {
        $f = Join-Path $Workspace ".bmad-loop/runs/$Run/state.json"
        if ($Run -notmatch '^[\w.-]+$' -or -not (Test-Path -LiteralPath $f)) { return $null }
        $s = Get-Content -LiteralPath $f -Raw | ConvertFrom-Json
        $id = if ($s.story_filter) { "$($s.story_filter)" } elseif ($s.paused_story_key) { "$($s.paused_story_key)" } else { '' }
        $spec = if ($s.spec_folder) { Split-Path -Leaf ("$($s.spec_folder)".TrimEnd('\', '/')) } else { '' }
        if (-not $id -or -not $spec) { return $null }
        [pscustomobject]@{ Spec = $spec; Id = $id }
    } catch { $null }
}

# Story <Id>'s deferral in a run's journal (the last 'story-deferred' event) with the preserved attempt's ref and the story
# files the loop stashed in the run's deferred/<id>/ folder; $null when the run has none for that story.
function Get-LaneDeferral([string] $Workspace, [string] $Run, [string] $Id) {
    $dir = Join-Path $Workspace ".bmad-loop/runs/$Run"
    $j = Join-Path $dir 'journal.jsonl'
    if ($Run -notmatch '^[\w.-]+$' -or -not (Test-Path -LiteralPath $j)) { return $null }
    $def = $null; $stashed = [Collections.Generic.List[string]]::new()
    foreach ($line in [IO.File]::ReadLines($j)) {
        try { $e = $line | ConvertFrom-Json } catch { continue }
        if ("$($e.story_key)" -ne $Id) { continue }
        if ($e.kind -eq 'story-deferred') { $def = $e }
        elseif ($e.kind -eq 'deferred-artifacts-stashed' -and $e.stashed_to) { $stashed.Add("$($e.stashed_to)") }
    }
    if (-not $def) { return $null }
    [pscustomobject]@{ Reason = "$($def.reason)"; Ref = "$($def.preserve_ref)"; Stashed = @($stashed); RunDir = $dir }
}

# A story run that ends deferred with "no changes in worktree since baseline commit" or a baseline mismatch has done its
# work in the preserved attempt, but the loop rolled the lane back (stories gu-5, 11 and 17 needed a hand landing). When
# the attempt's stashed story file holds a finished Auto Run Result (a Status line), puts that file in the story folder
# and brings the other files the attempt changed in this workspace (git diff of its preserved commit against BaseRev)
# into the working tree, staged, so the state commit carries them. Only when the lane is still at BaseRev and the file
# is clean there. Returns one "PASS|SKIP|FAIL restore-deferred: ..." line, or $null when the run was not deferred that way.
function Restore-LaneDeferredStory([string] $Workspace, [string] $Run, [string] $Spec, [string] $Id, [string] $BaseRev) {
    try {
        if ($Id -notmatch '^[\w.-]+$' -or $Spec -notmatch '^[\w.-]+$') { return $null }
        $d = Get-LaneDeferral $Workspace $Run $Id
        if (-not $d -or $d.Reason -notmatch 'no changes in worktree since baseline commit|baseline.*(mismatch|does not match)') { return $null }
        $storyDir = Join-Path $Workspace "_bmad-output/specs/$Spec/stories"
        if (Test-LaneStoryDone $Workspace $Spec $Id) { return "SKIP restore-deferred: story $Id is already done in the lane" }
        # The stashed story file: inside the run's deferred folder, named <id>-*.md, with a Status line under Auto Run Result.
        $root = [IO.Path]::GetFullPath((Join-Path $d.RunDir "deferred/$Id")).TrimEnd('\') + '\'
        $src = $null
        foreach ($s in $d.Stashed) {
            $p = [IO.Path]::GetFullPath($s)
            if (-not $p.StartsWith($root, [StringComparison]::OrdinalIgnoreCase) -or (Split-Path $p -Leaf) -notlike "$Id-*.md" -or -not (Test-Path -LiteralPath $p -PathType Leaf)) { continue }
            if ((Get-Item -LiteralPath $p).Length -gt 1MB) { continue }
            if ([IO.File]::ReadAllText($p) -match '(?ms)^## Auto Run Result\s*\r?\n.*?^Status:\s*\S') { $src = $p }
        }
        if (-not $src) { return "SKIP restore-deferred: story $Id deferred ($($d.Reason)), but its preserved attempt holds no finished story file" }
        if ($BaseRev -and (& git -C $Workspace rev-parse HEAD) -ne $BaseRev) { return "SKIP restore-deferred: story ${Id}: the lane moved since the run started, nothing landed" }
        # The other files of the attempt (this workspace only), from its preserved commit; never state, queue or run files.
        $files = @()
        $ref = $d.Ref -replace '^refs/', ''
        if ($ref -match '^attempt-preserve(-dirty)?/[\w./-]+$' -and (& git -C $Workspace rev-parse --verify --quiet "refs/$ref^{commit}")) {
            $mb = (& git -C $Workspace merge-base HEAD "refs/$ref")
            if ($mb) {
                $files = @(& git -C $Workspace -c core.quotepath=false diff --name-only --no-renames $mb "refs/$ref" | Where-Object {
                    $_ -and $_ -notmatch '(^|/)\.\.(/|$)' -and $_ -notmatch '^(\.git|\.bmad-loop|\.worktrees|dumps)(/|$)' -and $_ -notmatch '(^|/)\.lane-queue' -and $_ -notlike "_bmad-output/specs/$Spec/stories/$Id-*" })
            }
        }
        $landed = @()
        foreach ($p in $files) {
            if (& git -C $Workspace status --porcelain -- $p) { continue }          # the lane's own change to it: leave it
            & git -C $Workspace cat-file -e "refs/${ref}:$p" 2>$null
            if ($LASTEXITCODE -eq 0) { & git -C $Workspace checkout "refs/$ref" -- $p 2>$null } else { & git -C $Workspace rm -q -f -- $p 2>$null }
            if ($LASTEXITCODE -eq 0) { $landed += $p }
        }
        $existing = Get-ChildItem -LiteralPath $storyDir -Filter "$Id-*.md" -ErrorAction SilentlyContinue | Select-Object -First 1
        $dest = if ($existing) { $existing.FullName } else { Join-Path $storyDir (Split-Path $src -Leaf) }
        $null = New-Item -ItemType Directory -Force $storyDir
        Copy-Item -LiteralPath $src -Destination $dest -Force
        "PASS restore-deferred: story $Id deferred ($($d.Reason)); landed $(Split-Path $dest -Leaf) and $($landed.Count) other file(s) from $ref"
    } catch { "FAIL restore-deferred: $($_.Exception.Message)" }
}

function Get-LaneSummaryFile([string] $StateDir) { Join-Path $StateDir 'summary.txt' }

# The default state folder is the one today's queue scripts use, so their Monitor filter keeps reading the same file.
function Get-LaneDefaultStateDir { Join-Path $env:TEMP 'nn-s8/q-1114' }

# ---------------------------------------------------------------------------------------------------- bmad-loop runs

function ConvertFrom-LaneEpoch([double] $Ts) { [DateTimeOffset]::FromUnixTimeMilliseconds([long]($Ts * 1000)).LocalDateTime }

# The newest run of a workspace: @{ Id; Dir; State (parsed state.json); Live (the engine process is alive) }, or $null.
function Get-LaneLatestRun([Parameter(Mandatory)] [string] $Workspace) {
    $runs = Join-Path $Workspace '.bmad-loop/runs'
    if (-not (Test-Path $runs)) { return $null }
    $dir = Get-ChildItem $runs -Directory | Where-Object { Test-Path (Join-Path $_.FullName 'state.json') } | Sort-Object Name | Select-Object -Last 1
    if (-not $dir) { return $null }
    $state = try { Get-Content (Join-Path $dir.FullName 'state.json') -Raw | ConvertFrom-Json } catch { return $null }
    $live = $false
    $pf = Join-Path $dir.FullName 'engine.pid'
    if (Test-Path $pf) {   # "<pid> <start epoch>": after a reboot the pid may belong to another process, whose start time then differs
        $t = "$(Get-Content $pf -Raw)".Trim()
        if ($t -match '^(\d+)\b') {
            $proc = Get-Process -Id ([int]$Matches[1]) -ErrorAction SilentlyContinue
            $live = [bool]$proc
            if ($proc -and $t -match '^\d+\s+(\d+(\.\d+)?)') {
                try { $live = [Math]::Abs(([DateTimeOffset]$proc.StartTime).ToUnixTimeSeconds() - [double]::Parse($Matches[1], [Globalization.CultureInfo]::InvariantCulture)) -le 10 } catch { }
            }
        }
    }
    [pscustomobject]@{ Id = $dir.Name; Dir = $dir.FullName; State = $state; Live = $live }
}

# What a run's journal says about its current story: @{ Story; Stage; Session; Attempt; Since; Tokens (weighted, ended sessions); Ended (run-complete) }.
function Get-LaneRunProgress([Parameter(Mandatory)] [string] $RunDir) {
    $j = Join-Path $RunDir 'journal.jsonl'
    $r = [ordered]@{ Story = $null; Stage = $null; Session = $null; Attempt = $null; Since = $null; Tokens = 0; Ended = $false }
    if (-not (Test-Path $j)) { return [pscustomobject]$r }
    foreach ($line in (Get-Content $j)) {
        $e = try { $line | ConvertFrom-Json } catch { continue }
        switch ($e.kind) {
            'story-start' { $r.Story = "$($e.story_key)"; $r.Since = ConvertFrom-LaneEpoch $e.ts; $r.Tokens = 0; $r.Stage = $null; $r.Session = $null; $r.Attempt = $null }
            'story-done' { $r.Stage = 'done' }
            'session-start' {
                $r.Session = "$($e.task_id)"; $r.Stage = "$($e.role)"
                if ($e.task_id -match '-(\d+)$') { $r.Attempt = [int]$Matches[1] }
            }
            'session-end' { if ($e.tokens_weighted) { $r.Tokens += [long]$e.tokens_weighted } }
            'run-complete' { $r.Ended = $true }
        }
    }
    [pscustomobject]$r
}

# The title of story <Id> in <SpecFolder>\stories.yaml (a plain scan, no YAML parser).
function Get-LaneStoryTitle([string] $SpecFolder, [string] $Id) {
    $f = Join-Path $SpecFolder 'stories.yaml'
    if (-not (Test-Path $f)) { return $null }
    $inEntry = $false
    foreach ($l in (Get-Content $f)) {
        if ($l -match '^- id:\s*"?([^"\s]+)"?\s*$') { $inEntry = ($Matches[1] -eq $Id); continue }
        if ($inEntry -and $l -match '^\s+title:\s*"?(.*?)"?\s*$') { return $Matches[1] }
    }
    $null
}

# ---- Helpers for merge.ps1, guard.ps1 and tools/ci/publish.ps1 (workflow tooling stories 4-6) ----

# Helpers for tools/lanes/merge.ps1 (dot-sourced). Nothing here writes outside the repo or the merge worktree.

$script:AppendOnlyLeaves = @('deferred-work.md', 'mod-repo-merges.md', '.memlog.md', 'token-report.csv')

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
