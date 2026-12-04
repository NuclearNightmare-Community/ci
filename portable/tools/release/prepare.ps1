#Requires -Version 7.5
<#
.SYNOPSIS
  Prepares a release locally from what changed: bump, changelog, tag, build and VM check (soft-release.ps1),
  handoff note and a one-screen summary. Pushes, uploads and signs nothing.
.DESCRIPTION
  Reads the manifest tools/release/release.json (or -Manifest; repos are the ones it names, nothing is scanned).
  For Nucleus, the Mod Manager and each mod in it, and for the base pack:

    * Changed = commits on the repo's main since its manifest tag (the base pack: commits under base-pack/ since
      the base tag, or a bumped Nucleus or Mod Manager). Nothing changed anywhere: prints "nothing to release",
      exit 0.
    * Version (semver, 0.x rule): the repo's CHANGELOG.md [Unreleased] block with Added or Changed bullets raises the
      minor (x.y+1.0), anything else the patch. A repo with commits since its tag but no [Unreleased] entry refuses
      and is named. Nucleus or Mod Manager changed and nothing under base-pack/: base patch. Changes under
      base-pack/: its CHANGELOG.md rule if it has one, else the minor.
    * A version whose tag already exists on the remote (read with `git ls-remote`, the one thing it reads from a
      server; -Offline skips it) or locally is skipped: the next patch is chosen. A pushed tag is never moved.
    * Per repo, in a short worktree (<repo>/.worktrees/r): mod.json version set, [Unreleased] folded into
      "## [x.y.z] - date" (a fresh empty [Unreleased] stays), committed, fast-forward merged into main, then an
      annotated tag v<x.y.z> on main. The base pack and the manifest go the same way in a worktree of the workspace
      (base-pack/base.json bumped and tagged, then the manifest's new tags in a second commit), merged into the
      workspace checkout's branch.
    * Runs soft-release.ps1 (build, checks, the VM install check), then writes build/release/prepared.json (what
      publish.ps1 reads) and _bmad-output/release-handoff-<date>.md (files, SHA-256s, what changed, the test list from
      each entry's "For players:" text), and prints a summary.

  Every problem is one "refused: <reason>" line (all of them are printed first), exit 1, and nothing is changed.
  Rerunning is safe: a repo already tagged at its main is not bumped again (a tag newer than the manifest's on
  main's HEAD is adopted, so a run that stopped half way continues). -Resume skips the discovery and bump and
  only runs soft-release and writes the handoff (after a failed VM check, say).

  -WhatIf (alias of -Plan) prints the plan and changes nothing: no file, tag, commit, worktree or record.
  -Tools (tests only): passed on to soft-release.ps1 (ReleaseScript, BasePackScript, GameProcesses, VmCheck,
  Patterns, ExeResourceSha), plus SoftRelease (a script path) and RemoteUrl (a script block: GitHub repo -> URL).
.EXAMPLE
  ./tools/release/prepare.ps1 -WhatIf
.EXAMPLE
  ./tools/release/prepare.ps1
#>
param(
    [Alias('WhatIf')] [switch] $Plan,
    [string] $Workspace,
    [string] $Manifest,
    [string] $OutDir,
    [switch] $Resume,
    [switch] $Offline,
    [switch] $SkipVm,
    [switch] $VmCheck,
    [hashtable] $Tools = @{}
)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'release-lib.ps1')
$Foot = "`n---`nInstall: get the base pack and the installer from https://github.com/NuclearNightmare-Community/base/releases, then add this mod. Feedback: https://github.com/NuclearNightmare-Community/feedback"

function Get-Json([string] $path) { Get-Content -LiteralPath $path -Raw -Encoding utf8 | ConvertFrom-Json -DateKind String -Depth 64 -NoEnumerate }
function ConvertFrom-JsonText([string] $text, [string] $what) {
    try { $o = $text | ConvertFrom-Json -DateKind String -Depth 64 -NoEnumerate } catch { Refuse "$what is not valid JSON" }
    $o
}
function Get-RemoteUrlFor([string] $ghRepo) { if ($Tools.RemoteUrl) { & $Tools.RemoteUrl $ghRepo } else { "https://github.com/$ghRepo.git" } }

# A candidate version that is free (Select-FreeVersion in release-lib.ps1; -Offline skips the remote).
function Select-Free([string] $dir, [string] $remote, [string] $start) { Select-FreeVersion $dir $remote $start -Offline:$Offline }

# The highest tag in $tags (v<semver> names) newer than $oldVersion, or $null.
function Get-NewerTag([string[]] $tags, [string] $oldVersion) {
    $best = $null
    foreach ($t in $tags) {
        if ($t -cmatch '^v(.+)$' -and (ConvertTo-SemverParts $Matches[1]) -and (Compare-Semver $Matches[1] $oldVersion) -gt 0) {
            if (-not $best -or (Compare-Semver $Matches[1] $best.Substring(1)) -gt 0) { $best = $t }
        }
    }
    $best
}

function Get-DirtyLines([string] $repo, [string[]] $paths = @()) {
    $a = @('status', '--porcelain', '--untracked-files=normal')
    if ($paths.Count) { $a += '--'; $a += $paths }
    $d = Get-Git $repo $a
    if ($null -eq $d) { return @('git status failed') }
    @($d | Where-Object { $_ -notmatch '^\?\? \.worktrees/' })
}

# ---------------------------------------------------------------------------------------------------------------
# Discovery
# ---------------------------------------------------------------------------------------------------------------

function Get-RepoPlan($mem) {
    $p = [ordered]@{ Key = $mem.Key; Kind = $mem.Kind; Rel = $mem.Rel; Repo = (FullPath (Join-Path $main $mem.Rel)); OldTag = $mem.Tag; OldVersion = $null
                     Action = 'none'; NewVersion = $null; NewTag = $null; Bump = $null; Why = ''; Name = $null; Problems = [Collections.Generic.List[string]]::new() }
    $repo = $p.Repo
    if (-not (Test-Path -LiteralPath (Join-Path $repo '.git'))) { $p.Problems.Add("$($mem.Rel): not a git repo at $repo"); return [pscustomobject]$p }
    if (-not ($mem.Tag -cmatch '^v(.+)$') -or -not (ConvertTo-SemverParts $Matches[1])) { $p.Problems.Add("$($mem.Rel): manifest tag '$($mem.Tag)' is not v<semver>"); return [pscustomobject]$p }
    $p.OldVersion = $Matches[1]
    if (-not (Get-TagCommit $repo $mem.Tag)) { $p.Problems.Add("$($mem.Rel): tag $($mem.Tag) not found locally"); return [pscustomobject]$p }
    $br = Get-Git $repo @('branch', '--show-current')
    if (-not $br -or "$($br[0])".Trim() -cne 'main') { $p.Problems.Add("$($mem.Rel): the checkout is on branch '$(if ($br) { "$($br[0])".Trim() })', not main"); return [pscustomobject]$p }

    $mj0 = Get-AtRev $repo 'HEAD' 'mod.json'
    $mod0 = $null
    if ($null -ne $mj0) {
        try { $mod0 = ConvertFrom-JsonText $mj0 "$($mem.Rel) mod.json"; $p.Name = if ((Has $mod0 'displayName') -and $mod0.displayName) { $mod0.displayName } else { $mod0.name } } catch { $mod0 = $null }
    }
    # A tag newer than the manifest's on main's HEAD: prepared by an earlier run that stopped before the manifest.
    $at = Get-Git $repo @('tag', '--points-at', 'HEAD')
    $newer = Get-NewerTag @($at) $p.OldVersion
    if ($newer) { $p.Action = 'prepared'; $p.NewTag = $newer; $p.NewVersion = $newer.Substring(1); $p.Why = 'already tagged at main (an earlier run)'; return [pscustomobject]$p }

    # An untagged "Release x.y.z" commit at HEAD (the merge worked, the tag step failed): adopt it by tagging it.
    $subj = Get-Git $repo @('log', '-1', '--format=%s')
    if ($subj -and $mod0 -and ("$($subj[0])".Trim() -cmatch '^Release (\S+)$')) {
        $rv = $Matches[1]
        if ("$($mod0.version)" -ceq $rv -and (ConvertTo-SemverParts $rv) -and (Compare-Semver $rv $p.OldVersion) -gt 0 -and -not (Get-TagCommit $repo "v$rv")) {
            $p.Action = 'untagged'; $p.NewVersion = $rv; $p.NewTag = "v$rv"; $p.Why = 'a release commit without its tag (an earlier run)'
            return [pscustomobject]$p
        }
    }
    $rc = Get-Git $repo @('rev-list', '--count', "refs/tags/$($mem.Tag)..HEAD")
    if (-not $rc) { $p.Problems.Add("$($mem.Rel): cannot count the commits since $($mem.Tag) (git rev-list failed)"); return [pscustomobject]$p }
    $count = [int]"$($rc[0])".Trim()
    if ($count -eq 0) { return [pscustomobject]$p }
    # Commits that touch only files a release never ships (CI, tests, docs, dev scripts) don't make a release
    # (2026-11-30: CI pins and a test time limit would otherwise refuse every repo).
    $names = Get-Git $repo @('diff', '--name-only', "refs/tags/$($mem.Tag)..HEAD")
    $changed = @($names | ForEach-Object { "$_".Trim() } | Where-Object { $_ })
    $shipped = @($changed | Where-Object { -not (Test-NonShippingPath $_) })
    if ($shipped.Count -eq 0) { $p.Why = "$count commit(s) since $($mem.Tag), none touching shipped files"; return [pscustomobject]$p }
    $dirty = Get-DirtyLines $repo
    if ($dirty.Count) { $p.Problems.Add("$($mem.Rel): working tree is dirty ($($dirty.Count) entries, first: $("$($dirty[0])".Trim())); commit or stash it first"); return [pscustomobject]$p }
    $cl = Get-AtRev $repo 'HEAD' 'CHANGELOG.md'
    $info = if ($null -ne $cl) { Get-UnreleasedInfo $cl } else { @{ Found = $false; Entries = 0 } }
    if (-not $info.Found -or $info.Entries -eq 0) {
        $p.Problems.Add("$($mem.Rel): $count commit(s) since $($mem.Tag) but no [Unreleased] entry in CHANGELOG.md; write one (Added or Changed for new behaviour, Fixed for the rest)")
        return [pscustomobject]$p
    }
    $mj = Get-AtRev $repo 'HEAD' 'mod.json'
    if ($null -eq $mj) { $p.Problems.Add("$($mem.Rel): no mod.json at main"); return [pscustomobject]$p }
    $mod = ConvertFrom-JsonText $mj "$($mem.Rel) mod.json"
    $headV = "$($mod.version)"
    if (-not (ConvertTo-SemverParts $headV)) { $p.Problems.Add("$($mem.Rel): mod.json version '$headV' is not semver"); return [pscustomobject]$p }
    if ($null -eq (Set-JsonVersion $mj $headV $headV)) { $p.Problems.Add("$($mem.Rel): mod.json does not hold exactly one `"version`": `"$headV`" to replace"); return [pscustomobject]$p }
    $p.Name = if ((Has $mod 'displayName') -and $mod.displayName) { $mod.displayName } else { $mod.name }
    # The version rule is Get-NextVersion (release-lib.ps1), the one next-version.ps1 prints: from the manifest's tag,
    # never from mod.json (a story does not bump it).
    $origin = Get-Git $repo @('remote', 'get-url', 'origin')
    $next = Get-NextVersion $repo $p.OldVersion $cl $(if ($origin) { 'origin' } else { $null }) -Offline:$Offline
    $free = @{ Version = $next.Version; Notes = $next.Notes }
    $p.Bump = $next.Bump
    $p.NewVersion = $free.Version; $p.NewTag = "v$($free.Version)"; $p.Action = 'bump'
    $p.Why = "$count commit(s); $(if ($info.Feature) { "$($info.Feature) Added/Changed" } else { "$($info.Other) Fixed/other" }) entr$(if ($info.Entries -eq 1) { 'y' } else { 'ies' })$(if ($free.Notes) { '; ' + ($free.Notes -join '; ') })"
    if (Test-Path -LiteralPath (Join-Path $repo '.worktrees/r')) { $p.Problems.Add("$($mem.Rel): $($repo)/.worktrees/r already exists; remove that worktree first") }
    if ((Get-Git $repo @('branch', '--list', "release-$($p.NewVersion)")) -match '\S') { $p.Problems.Add("$($mem.Rel): branch release-$($p.NewVersion) already exists") }
    [pscustomobject]$p
}

function Get-BasePlan($release, $memberPlans, [string] $manifestRel) {
    $p = [ordered]@{ Key = 'base'; Kind = 'base'; Rel = '.'; Repo = $root; OldTag = $release.base.tag; OldVersion = $null; Action = 'none'; NewVersion = $null; NewTag = $null
                     Bump = $null; Why = ''; Name = 'base pack'; Problems = [Collections.Generic.List[string]]::new() }
    if (-not ($release.base.tag -cmatch '^v(.+)$') -or -not (ConvertTo-SemverParts $Matches[1])) { $p.Problems.Add("manifest base.tag '$($release.base.tag)' is not v<semver>"); return [pscustomobject]$p }
    $p.OldVersion = $Matches[1]
    if (-not (Get-TagCommit $root $release.base.tag)) { $p.Problems.Add("workspace: tag $($release.base.tag) not found (base pack)"); return [pscustomobject]$p }
    # An earlier run's base tag (a tag whose base.json says its own version) newer than the manifest's.
    $tags = Get-Git $root @('tag', '--list', 'v*', '--merged', 'HEAD')
    $newer = $null
    foreach ($t in @($tags)) {
        $cand = Get-NewerTag @($t) $p.OldVersion
        if (-not $cand) { continue }
        $bj = Get-AtRev $root $t 'base-pack/base.json'
        if ($bj -and ((ConvertFrom-JsonText $bj 'base.json').version -ceq $t.Substring(1)) -and (-not $newer -or (Compare-Semver $t.Substring(1) $newer.Substring(1)) -gt 0)) { $newer = $t }
    }
    if ($newer) { $p.Action = 'prepared'; $p.NewTag = $newer; $p.NewVersion = $newer.Substring(1); $p.Why = 'already tagged (an earlier run)'; return [pscustomobject]$p }

    $baseLog = Get-Git $root @('log', '--format=%H', "refs/tags/$($release.base.tag)..HEAD", '--', 'base-pack')
    $commits = if ($null -eq $baseLog) { 0 } else { @($baseLog).Count }
    $core = @($memberPlans | Where-Object { $_.Kind -in 'nucleus', 'modmanager' -and $_.Action -in 'bump', 'prepared' })
    if ($commits -eq 0 -and -not $core.Count) { return [pscustomobject]$p }
    $br = Get-Git $root @('branch', '--show-current')
    if (-not $br -or -not "$($br[0])".Trim()) { $p.Problems.Add('workspace: HEAD is detached; check out the branch the release commits go to'); return [pscustomobject]$p }
    $dirty = Get-DirtyLines $root @('base-pack/base.json', $manifestRel)
    if ($dirty.Count) { $p.Problems.Add("workspace: base-pack/base.json or the manifest has uncommitted changes ($("$($dirty[0])".Trim()))"); return [pscustomobject]$p }
    if ($commits -gt 0) {
        $cl = Get-AtRev $root 'HEAD' 'base-pack/CHANGELOG.md'
        $info = if ($null -ne $cl) { Get-UnreleasedInfo $cl } else { @{ Found = $false; Entries = 0 } }
        if ($info.Found -and $info.Entries -gt 0) { $p.Bump = if ($info.Feature -gt 0) { 'minor' } else { 'patch' } } else { $p.Bump = 'minor' }
        $p.Why = "$commits commit(s) under base-pack/"
    } else {
        $p.Bump = 'patch'
        $p.Why = "$(($core | ForEach-Object { $_.Name }) -join ' and ') changed"
    }
    $bj = Get-AtRev $root 'HEAD' 'base-pack/base.json'
    if ($null -eq $bj) { $p.Problems.Add('workspace: no base-pack/base.json'); return [pscustomobject]$p }
    $b = ConvertFrom-JsonText $bj 'base-pack/base.json'
    $headV = "$($b.version)"
    if (-not (ConvertTo-SemverParts $headV)) { $p.Problems.Add("workspace: base.json version '$headV' is not semver"); return [pscustomobject]$p }
    if ($null -eq (Set-JsonVersion $bj $headV $headV)) { $p.Problems.Add('workspace: base.json does not hold exactly one "version" to replace'); return [pscustomobject]$p }
    $current = if ((Compare-Semver $headV $p.OldVersion) -gt 0) { $headV } else { $p.OldVersion }
    $remote = if ((Has $b 'repo') -and $b.repo) { Get-RemoteUrlFor $b.repo } else { $null }
    $free = Select-Free $root $remote (Step-Semver $current $p.Bump)
    $p.NewVersion = $free.Version; $p.NewTag = "v$($free.Version)"; $p.Action = 'bump'
    if ($free.Notes) { $p.Why += '; ' + ($free.Notes -join '; ') }
    [pscustomobject]$p
}

# A dependent may not need a core version that this release does not give: for each repo in the release, every
# dependsOn minimum on core must be at most the core version being released, or, when core is not in the release, at
# most core's last released version (the manifest's tag). Returns the refusal reasons.
function Get-DependsOnProblems($plans) {
    $out = @()
    $core = @($plans | Where-Object { $_.Kind -eq 'nucleus' })[0]
    if (-not $core -or -not $core.OldVersion) { return $out }
    $coreIn = $core.Action -in 'bump', 'prepared', 'untagged'
    $coreVer = if ($coreIn) { $core.NewVersion } else { $core.OldVersion }
    $coreJson = Get-AtRev $core.Repo 'HEAD' 'mod.json'
    $coreMod = if ($null -ne $coreJson) { try { ConvertFrom-JsonText $coreJson 'core mod.json' } catch { $null } }
    $coreId = if ($coreMod -and (Has $coreMod 'id')) { "$($coreMod.id)".ToLowerInvariant() } else { 'nuclearnightmare-community.nucleus' }
    foreach ($d in @($plans | Where-Object { $_.Kind -ne 'nucleus' -and $_.Action -ne 'none' -and -not $_.Problems.Count })) {
        $mj = Get-AtRev $d.Repo 'HEAD' 'mod.json'
        if ($null -eq $mj) { continue }
        $mod = try { ConvertFrom-JsonText $mj "$($d.Rel) mod.json" } catch { $null }
        if (-not $mod -or -not (Has $mod 'dependsOn')) { continue }
        foreach ($dep in @($mod.dependsOn)) {
            if (-not (Has $dep 'id') -or "$($dep.id)".ToLowerInvariant() -ne $coreId) { continue }
            $min = Get-NeedMinimum "$($dep.version)"
            if (-not $min) { $out += "$($d.Rel): dependsOn $coreId version '$($dep.version)' is not >=X.Y.Z"; continue }
            if ((Compare-Semver $min $coreVer) -gt 0) {
                $where = if ($coreIn) { "this release has $coreVer" } else { "core is not in this release and its last released version is $coreVer" }
                $out += "$($d.Rel): dependsOn needs $coreId $($dep.version) (minimum $min), but $where"
            }
        }
    }
    $out
}
# ---------------------------------------------------------------------------------------------------------------
# Applying
# ---------------------------------------------------------------------------------------------------------------

function Remove-ReleaseWorktree([string] $repo, [string] $wt, [string] $branch) {
    $null = Invoke-Git $repo @('worktree', 'remove', '--force', $wt)
    if (Test-Path -LiteralPath $wt) { Remove-Item -LiteralPath $wt -Recurse -Force -ErrorAction SilentlyContinue }
    $null = Invoke-Git $repo @('worktree', 'prune')
    $null = Invoke-Git $repo @('branch', '-D', $branch)
}

# One repo: worktree, version and changelog edits, commit, fast-forward merge into main, annotated tag.
function Invoke-RepoRelease($plan, [string] $date) {
    $repo = $plan.Repo; $ver = $plan.NewVersion; $branch = "release-$ver"; $wt = Join-Path $repo '.worktrees/r'
    Invoke-GitOk $repo @('worktree', 'add', $wt, '-b', $branch, 'HEAD') | Out-Null
    try {
        $mjPath = Join-Path $wt 'mod.json'; $clPath = Join-Path $wt 'CHANGELOG.md'
        $mj = [IO.File]::ReadAllText($mjPath)
        $old = (ConvertFrom-JsonText $mj 'mod.json').version
        $new = Set-JsonVersion $mj $old $ver
        if ($null -eq $new) { Refuse "$($plan.Rel): mod.json version could not be replaced" }
        Write-TextFile $mjPath $new
        Write-TextFile $clPath (Merge-Unreleased ([IO.File]::ReadAllText($clPath)) $ver $date)
        Invoke-GitOk $wt @('add', 'mod.json', 'CHANGELOG.md') | Out-Null
        Invoke-GitOk $wt @('commit', '-q', '-m', "Release $ver") "commit in $($plan.Rel)" | Out-Null
        Invoke-GitOk $repo @('merge', '--ff-only', '-q', $branch) "merge into main of $($plan.Rel)" | Out-Null
        Invoke-GitOk $repo @('tag', '-a', $plan.NewTag, '-m', "$($plan.Name) $ver") "tag in $($plan.Rel)" | Out-Null
    } finally { Remove-ReleaseWorktree $repo $wt $branch }
}

# The workspace: base-pack/base.json bumped and tagged, then the manifest's new tags, in one worktree, merged ff.
function Get-ManifestRx([string] $kind, [string] $rel) {
    if ($kind -eq 'base') { '("base"\s*:\s*\{\s*"tag"\s*:\s*")[^"]*(")' } else { '("repo"\s*:\s*"' + [regex]::Escape($rel) + '"\s*,\s*"tag"\s*:\s*")[^"]*(")' }
}

function Invoke-WorkspaceRelease($basePlan, $changes, [string] $manifestPath) {
    $rel = [IO.Path]::GetRelativePath($root, $manifestPath).Replace('\', '/')
    $inRepo = -not $rel.StartsWith('..') -and -not [IO.Path]::IsPathRooted($rel)
    $manifestText = [IO.File]::ReadAllText($manifestPath)
    foreach ($c in $changes) {
        $rx = Get-ManifestRx $c.Kind $c.Rel

        if ([regex]::Matches($manifestText, $rx).Count -ne 1) { Refuse "the manifest does not hold exactly one tag entry for $($c.Rel) to update" }
        $manifestText = [regex]::Replace($manifestText, $rx, { param($m) $m.Groups[1].Value + $c.NewTag + $m.Groups[2].Value })
    }
    if (-not $inRepo) { Write-TextFile $manifestPath $manifestText; return }
    $branch = "release-$($basePlan.NewVersion ?? 'manifest')-$((Get-Date).ToString('yyyyMMddHHmmss'))"; $wt = Join-Path $root '.worktrees/r'
    if (Test-Path -LiteralPath $wt) { Refuse "$wt already exists; remove that worktree first" }
    Invoke-GitOk $root @('worktree', 'add', $wt, '-b', $branch, 'HEAD') | Out-Null
    try {
        if ($basePlan -and $basePlan.Action -eq 'bump') {
            $bjPath = Join-Path $wt 'base-pack/base.json'
            $bj = [IO.File]::ReadAllText($bjPath)
            $new = Set-JsonVersion $bj (ConvertFrom-JsonText $bj 'base.json').version $basePlan.NewVersion
            if ($null -eq $new) { Refuse 'base-pack/base.json version could not be replaced' }
            Write-TextFile $bjPath $new
            Invoke-GitOk $wt @('add', 'base-pack/base.json') | Out-Null
            Invoke-GitOk $wt @('commit', '-q', '-m', "Release base pack $($basePlan.NewVersion)") 'commit of base.json' | Out-Null
            Invoke-GitOk $wt @('tag', '-a', $basePlan.NewTag, '-m', "Base pack $($basePlan.NewVersion)") 'tag of the base pack' | Out-Null
        }
        Write-TextFile (Join-Path $wt $rel) $manifestText
        Invoke-GitOk $wt @('add', $rel) | Out-Null
        Invoke-GitOk $wt @('commit', '-q', '-m', "Release manifest: $(($changes | ForEach-Object { "$($_.Rel) $($_.NewTag)" }) -join ', ')") 'commit of the manifest' | Out-Null
        Invoke-GitOk $root @('merge', '--ff-only', '-q', $branch) 'merge of the release commits into the workspace checkout' | Out-Null
    } finally { Remove-ReleaseWorktree $root $wt $branch }
}

# ---------------------------------------------------------------------------------------------------------------
# prepared.json and the handoff
# ---------------------------------------------------------------------------------------------------------------

function Get-EntryAssetNames($entry) {
    $names = [Collections.Generic.List[string]]::new()
    foreach ($v in @($entry.versions)) {
        if ($v.url) { $names.Add([IO.Path]::GetFileName(([uri]$v.url).AbsolutePath)) }
        foreach ($s in @($v.screenshots)) { if ($s -and $s.url) { $names.Add([IO.Path]::GetFileName(([uri]$s.url).AbsolutePath)) } }
        if ((Has $v 'icon') -and $v.icon -and $v.icon.url) { $names.Add([IO.Path]::GetFileName(([uri]$v.icon.url).AbsolutePath)) }
    }
    @($names | Select-Object -Unique)
}

# Builds the prepared record from the manifest, soft-release's record and the entry files in $out.
function New-PreparedRecord($release, $record, [string] $out, $before, [string] $date) {
    $items = [Collections.Generic.List[object]]::new()
    $game = $null
    $order = [Collections.Generic.List[object]]::new()
    $order.Add(@{ Kind = 'base'; Rel = '.'; Tag = $release.base.tag })
    $order.Add(@{ Kind = 'nucleus'; Rel = $release.nucleus.repo; Tag = $release.nucleus.tag })
    $order.Add(@{ Kind = 'modmanager'; Rel = $release.modManager.repo; Tag = $release.modManager.tag })
    foreach ($m in $(if (Has $release 'mods') { @($release.mods) } else { @() })) { $order.Add(@{ Kind = 'mod'; Rel = $m.repo; Tag = $m.tag }) }
    foreach ($o in $order) {
        $art = $null
        foreach ($k in $record.artifacts.Keys) { if ($record.artifacts[$k].repo -ceq $o.Rel -and ($o.Kind -eq 'base') -eq ($record.artifacts[$k].kind -eq 'base')) { $art = $record.artifacts[$k]; $key = $k } }
        if (-not $art) { Refuse "soft-release's record has no artifact for $($o.Rel)" }
        $ver = $o.Tag.Substring(1)
        $repoDir = if ($o.Kind -eq 'base') { $root } else { FullPath (Join-Path $main $o.Rel) }
        $display = $null; $notesPlayers = @(); $section = $null
        if ($o.Kind -eq 'base') {
            $display = 'base pack'
            $bj = ConvertFrom-JsonText (Get-AtRev $root $o.Tag 'base-pack/base.json') 'base.json'
            $game = $bj.game
        } else {
            $mod = ConvertFrom-JsonText (Get-AtRev $repoDir $o.Tag 'mod.json') "$($o.Rel) mod.json"
            $display = if ((Has $mod 'displayName') -and $mod.displayName) { $mod.displayName } else { $mod.name }
            $cl = Get-AtRev $repoDir $o.Tag 'CHANGELOG.md'
            if ($cl) { $section = Get-ChangelogSection $cl $ver; $notesPlayers = @(Get-PlayerLines $section) }
        }
        # Entry files and the assets they name.
        $entryNames = [Collections.Generic.List[string]]::new()
        if ($o.Kind -eq 'base') { $entryNames.Add("base-$ver.entry.json"); if (Test-Path (Join-Path $out "base-installer-$ver.entry.json")) { $entryNames.Add("base-installer-$ver.entry.json") } }
        else { $zip = @($art.files.Keys)[0]; $entryNames.Add("$([IO.Path]::GetFileNameWithoutExtension($zip)).entry.json") }
        $ghRepo = $null; $assetNames = [Collections.Generic.List[string]]::new()
        foreach ($en in $entryNames) {
            $ep = Join-Path $out $en
            if (-not (Test-Path -LiteralPath $ep)) { Refuse "$en is missing in $out (release.ps1 / base-pack.ps1 write it)" }
            $entry = Get-Json $ep
            if (-not $ghRepo) { $ghRepo = $entry.repo }
            foreach ($n in Get-EntryAssetNames $entry) { if ($n -notin $assetNames) { $assetNames.Add($n) } }
        }
        # The Linux and Steam Deck installer (base-pack.ps1 writes both next to the base zip) rides on the base release.
        if ($o.Kind -eq 'base') {
            foreach ($n in 'nn-mods-install.sh', "nn-mods-install_${ver}_all.deb") {
                if ((Test-Path -LiteralPath (Join-Path $out $n) -PathType Leaf) -and $n -notin $assetNames) { $assetNames.Add($n) }
            }
        }
        $files = [Collections.Generic.List[object]]::new()
        foreach ($n in $assetNames) {
            $rel = @($art.files.Keys | Where-Object { [IO.Path]::GetFileName($_) -ceq $n })[0]
            if (-not $rel) { $rel = $n }
            $path = Join-Path $out $rel
            if (-not (Test-Path -LiteralPath $path)) { Refuse "the entry for $($o.Rel) names the asset $n, which is missing in $out" }
            $files.Add([ordered]@{ name = $n; rel = $rel.Replace('\', '/'); sha256 = (Get-FileSha256 $path) })
        }
        $changed = (-not $before.artifacts.ContainsKey($key)) -or $before.artifacts[$key].tag -cne $o.Tag
        $oldVersion = if ($before.artifacts.ContainsKey($key)) { $before.artifacts[$key].version } else { $null }
        $gameVer = if ($game) { $game.version } else { $null }
        $title = if ($o.Kind -eq 'base') { "Installer and base pack $ver" } else { "$display $ver" }
        $handOut = $o.Kind -in 'base', 'mod'
        $items.Add([ordered]@{
            key = $key; kind = $o.Kind; repoRel = $o.Rel; tag = $o.Tag; version = $ver; display = $display; ghRepo = $ghRepo
            title = $title; changed = $changed; oldVersion = $oldVersion; handOut = $handOut
            players = $notesPlayers; entries = @($entryNames); files = @($files)
        })
    }
    foreach ($it in $items) {
        $g = if ($game) { "For game $($game.version)." } else { '' }
        $it.notes = if ($it.kind -eq 'base') {
            $n = @($items | Where-Object { $_.kind -eq 'nucleus' })[0]; $mm = @($items | Where-Object { $_.kind -eq 'modmanager' })[0]
            "$g Install-NNMods.exe carries UE4SS, Nucleus (Mod Core) $($n.version) and Mod Manager $($mm.version). Linux and Steam Deck: nn-mods-install.sh (and a .deb)." # portable-ok: names the Windows installer in text
        } else { "$g$(if ($it.players.Count) { ' ' + ($it.players -join ' ') })$Foot" }
        $it.notes = $it.notes.Trim()
    }
    [ordered]@{ schema = 1; prepared = ([datetime]::UtcNow.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'")); date = $date; game = $game; catalog = 'catalog'; items = @($items) }
}

function Write-Handoff($prepared, [string] $path, [string] $out, [string[]] $summaryLines) {
    $sb = [Text.StringBuilder]::new()
    $null = $sb.AppendLine('<!-- written by tools/release/prepare.ps1 -->')
    $null = $sb.AppendLine("# Release handoff $($prepared.date)")
    $null = $sb.AppendLine()
    $g = $prepared.game
    $null = $sb.AppendLine("Prepared $($prepared.prepared) by prepare.ps1 for game $($g.version) (build $($g.build)). Nothing below is pushed, published or signed: ``publish.ps1`` does the outward steps, and stops once for your signature.")
    $null = $sb.AppendLine()
    $null = $sb.AppendLine("## What's ready")
    $null = $sb.AppendLine()
    $null = $sb.AppendLine("Files are in ``build/release/`` of the main checkout.")
    $null = $sb.AppendLine()
    $null = $sb.AppendLine('| Hand out to testers | SHA-256 |'); $null = $sb.AppendLine('|---|---|')
    foreach ($it in $prepared.items | Where-Object { $_.handOut }) { foreach ($f in $it.files | Where-Object { $_.rel -notmatch '-(screenshot-\d+|icon)\.' }) { $null = $sb.AppendLine("| ``$($f.name)`` | ``$($f.sha256)`` |") } }
    $null = $sb.AppendLine("| ``TESTERS.md`` | ``$(if (Test-Path (Join-Path $out 'TESTERS.md')) { Get-FileSha256 (Join-Path $out 'TESTERS.md') })`` |")
    $null = $sb.AppendLine()
    $null = $sb.AppendLine('Released on GitHub but not handed out (they ride inside the base pack):')
    $null = $sb.AppendLine()
    $null = $sb.AppendLine('| File | SHA-256 |'); $null = $sb.AppendLine('|---|---|')
    foreach ($it in $prepared.items | Where-Object { -not $_.handOut }) { foreach ($f in $it.files) { $null = $sb.AppendLine("| ``$($f.name)`` | ``$($f.sha256)`` |") } }
    $null = $sb.AppendLine()
    $null = $sb.AppendLine('## What changed')
    $null = $sb.AppendLine()
    $any = $false
    foreach ($it in $prepared.items | Where-Object { $_.changed }) {
        $any = $true
        $null = $sb.AppendLine("- **$($it.display) $($it.version)** (was $(if ($it.oldVersion) { $it.oldVersion } else { 'not released' }); tag ``$($it.tag)``, repo ``$($it.repoRel)``)")
    }
    if (-not $any) { $null = $sb.AppendLine('- nothing new since the last build') }
    $null = $sb.AppendLine()
    $null = $sb.AppendLine('## Your test pass')
    $null = $sb.AppendLine()
    $null = $sb.AppendLine('Install on the test copy with the release''s own installer (game closed), launch with `tools/launch.ps1 -Instance <copy>`, then check, from each entry''s "For players" text:')
    $null = $sb.AppendLine()
    foreach ($it in $prepared.items | Where-Object { $_.changed -and $_.kind -ne 'base' }) {
        if ($it.players.Count) { foreach ($t in $it.players) { $null = $sb.AppendLine("- [ ] $($it.display) $($it.version): $t") } }
        else { $null = $sb.AppendLine("- [ ] $($it.display) $($it.version): no `"For players`" text in its changelog; read the entry") }
    }
    $null = $sb.AppendLine('- [ ] The log (`UE4SS.log`) has every `READY` line and no `ERROR` or `FAIL`.')
    $null = $sb.AppendLine()
    $null = $sb.AppendLine('If a check fails, don''t publish.')
    $null = $sb.AppendLine()
    $null = $sb.AppendLine('## Publish')
    $null = $sb.AppendLine()
    $null = $sb.AppendLine('```powershell')
    $null = $sb.AppendLine('./tools/release/publish.ps1            # pushes, GitHub releases, re-download check, catalog worktree; stops for your signature')
    $null = $sb.AppendLine('# run the sign-index command it prints (your release key on the USB stick), then:')
    $null = $sb.AppendLine('./tools/release/publish.ps1            # verifies the signature, pushes the catalog, waits for its workflow, verifies both locations')
    $null = $sb.AppendLine('```')
    $null = $sb.AppendLine()
    $null = $sb.AppendLine('A repo without a GitHub repo yet needs `-CreateRepos`. Tell testers: game only, friends-only lobbies with other testers only, everyone on the same files.')
    $null = $sb.AppendLine()
    $null = $sb.AppendLine('## Build summary')
    $null = $sb.AppendLine()
    $null = $sb.AppendLine('```')
    foreach ($l in $summaryLines) { $null = $sb.AppendLine($l) }
    $null = $sb.AppendLine('```')
    Write-TextFile $path $sb.ToString()
}

# ---------------------------------------------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------------------------------------------
$exitCode = 1
try {
    $root = if ($Workspace) { FullPath $Workspace } else { Get-Checkout $PSScriptRoot }
    $main = Get-MainCheckout $root
    if (-not $Manifest) { $Manifest = Join-Path $root 'tools/release/release.json' }
    $Manifest = FullPath $Manifest
    $OutDir = if ($OutDir) { FullPath $OutDir } else { Join-Path $main 'build/release' }
    if ($Resume -and $Plan) { Refuse '-Resume and -WhatIf together' }
    if (-not (Test-Path -LiteralPath $Manifest -PathType Leaf)) { Refuse "manifest not found: $Manifest" }
    $release = Get-Json $Manifest
    foreach ($need in 'base', 'nucleus', 'modManager') { if (-not (Has $release $need)) { Refuse "manifest: $need missing" } }
    $date = (Get-Date).ToString('yyyy-MM-dd')
    Say "prepare: $(if ($Plan) { 'plan (-WhatIf): nothing is changed or built; remotes are only read (git ls-remote; -Offline skips it)' } elseif ($Resume) { 'resume (soft-release and the handoff only)' } else { 'release' })"
    Say "manifest: $Manifest"
    if ($main -ne $root) { Say "workspace: $root (a worktree: mod repos, dumps and build/release are the main checkout's, $main)" }

    $members = [Collections.Generic.List[object]]::new()
    $members.Add(@{ Key = 'nucleus'; Kind = 'nucleus'; Rel = $release.nucleus.repo; Tag = $release.nucleus.tag })
    $members.Add(@{ Key = 'modmanager'; Kind = 'modmanager'; Rel = $release.modManager.repo; Tag = $release.modManager.tag })
    foreach ($m in $(if (Has $release 'mods') { @($release.mods) } else { @() })) { $members.Add(@{ Key = (Split-Path $m.repo -Leaf); Kind = 'mod'; Rel = $m.repo; Tag = $m.tag }) }

    $changes = @()
    if (-not $Resume) {
        # --- discovery (nothing is changed until every repo has been looked at) ---------------------------------
        $manifestRel = [IO.Path]::GetRelativePath($root, $Manifest).Replace('\', '/')
        $plans = @($members | ForEach-Object { Get-RepoPlan $_ })
        $basePlan = Get-BasePlan $release $plans $manifestRel
        $all = @($plans) + @($basePlan)
        $problems = @($all | ForEach-Object { $_.Problems })
        $problems += @(Get-DependsOnProblems $plans)
        $todo = @($all | Where-Object { $_.Action -ne 'none' })
        $mtext = [IO.File]::ReadAllText($Manifest)
        foreach ($t in $todo) {
            if ([regex]::Matches($mtext, (Get-ManifestRx $t.Kind $t.Rel)).Count -ne 1) { $problems += "manifest: no single tag entry for $(if ($t.Kind -eq 'base') { 'base' } else { $t.Rel }) to update (expected `"repo`": `"<path>`", `"tag`": `"...`" on one line pair)" }
        }
        if ($todo.Count -and -not $manifestRel.StartsWith('..')) {
            $md = Get-DirtyLines $root @($manifestRel)
            if ($md.Count) { $problems += "workspace: the manifest $manifestRel has uncommitted changes; commit or revert them first" }
        }
        Say ''
        foreach ($p in $all) {
            $what = switch ($p.Action) { 'bump' { "$($p.OldTag) -> $($p.NewTag)  ($($p.Bump); $($p.Why))" } { $_ -in 'prepared', 'untagged' } { "$($p.OldTag) -> $($p.NewTag)  ($($p.Why))" } default { "$($p.OldTag)  unchanged" } }
            Say ("  {0,-24} {1}" -f $(if ($p.Kind -eq 'base') { 'base pack' } else { $p.Rel }), $what)
        }
        Say ''
        if ($problems.Count) {
            foreach ($pr in $problems) { "refused: $pr" }
            exit 1
        }
        if (-not $todo.Count) { Say 'nothing to release: no repo has commits since its tag'; exit 0 }
        if ($Plan) {
            Say 'plan: would bump, tag and merge the repos above, update the manifest, then run soft-release.ps1 (build, checks, the VM install check) and write the handoff and prepared.json'
            exit 0
        }

        # --- apply ---------------------------------------------------------------------------------------------
        foreach ($p in $plans | Where-Object { $_.Action -eq 'untagged' }) {
            Say "release: tagging the existing release commit of $($p.Rel) as $($p.NewTag)"
            Invoke-GitOk $p.Repo @('tag', '-a', $p.NewTag, '-m', "$($p.Name) $($p.NewVersion)") "tag in $($p.Rel)" | Out-Null
        }
        foreach ($p in $plans | Where-Object { $_.Action -eq 'bump' }) {
            Say "release: $($p.Rel) $($p.NewTag)"
            Invoke-RepoRelease $p $date
        }
        $changes = @($todo | ForEach-Object { [pscustomobject]@{ Kind = $_.Kind; Rel = $_.Rel; NewTag = $_.NewTag } })
        Say 'release: the manifest and the base pack'
        Invoke-WorkspaceRelease $basePlan $changes $Manifest
    }

    # --- build, checks, VM check ---------------------------------------------------------------------------------
    $release = Get-Json $Manifest
    $recordPath = Join-Path $OutDir 'release-record.json'
    # What the last release had, before this run builds anything: kept in prepare-baseline.json so that a -Resume
    # (after soft-release already saved its record) still knows what is new.
    $before = @{ artifacts = @{} }
    $baselinePath = Join-Path $OutDir 'prepare-baseline.json'
    if ($Resume -and (Test-Path -LiteralPath $baselinePath)) { $before = Get-Content -LiteralPath $baselinePath -Raw | ConvertFrom-Json -AsHashtable -Depth 64 }
    else {
        if (Test-Path -LiteralPath $recordPath) {
            $r = Get-Content -LiteralPath $recordPath -Raw | ConvertFrom-Json -AsHashtable -Depth 64
            if ($r.artifacts) { foreach ($k in $r.artifacts.Keys) { $before.artifacts[$k] = @{ tag = $r.artifacts[$k].tag; version = $r.artifacts[$k].version } } }
        }
        Write-TextFile $baselinePath ($before | ConvertTo-Json -Depth 8)
    }
    $soft = if ($Tools.SoftRelease) { $Tools.SoftRelease } else { Join-Path $PSScriptRoot 'soft-release.ps1' }
    $srArgs = @{ Manifest = $Manifest; Workspace = $root; OutDir = $OutDir; Tools = $Tools }
    if ($SkipVm) { $srArgs.SkipVm = $true }
    if ($VmCheck) { $srArgs.VmCheck = $true }
    Say 'soft-release: build, checks and the VM install check (this takes a while)'
    $srLines = @(& $soft @srArgs *>&1 | ForEach-Object { "$_" })
    $srCode = $LASTEXITCODE
    $null = New-Item -ItemType Directory -Force $OutDir
    Set-Content -LiteralPath (Join-Path $OutDir 'prepare-soft-release.log') -Value $srLines -Encoding utf8NoBOM
    if ($srCode -ne 0) {
        $srLines | Select-Object -Last 25
        "refused: soft-release.ps1 failed (exit $srCode); the tags and the manifest are already updated: fix the cause and run prepare.ps1 -Resume (log: $(Join-Path $OutDir 'prepare-soft-release.log'))"
        exit 1
    }

    # --- prepared.json and the handoff ---------------------------------------------------------------------------
    $record = Get-Content -LiteralPath $recordPath -Raw | ConvertFrom-Json -AsHashtable -Depth 64
    $prepared = New-PreparedRecord $release $record $OutDir $before $date
    Write-TextFile (Join-Path $OutDir 'prepared.json') ($prepared | ConvertTo-Json -Depth 32)
    $summaryPath = Join-Path $OutDir 'release-summary.txt'
    $summary = if (Test-Path -LiteralPath $summaryPath) { @(Get-Content -LiteralPath $summaryPath) } else { @() }
    $handoff = Join-Path $root "_bmad-output/release-handoff-$date.md"
    $n = 2
    while ((Test-Path -LiteralPath $handoff) -and -not ((Get-Content -LiteralPath $handoff -TotalCount 1) -ceq '<!-- written by tools/release/prepare.ps1 -->')) {
        $handoff = Join-Path $root "_bmad-output/release-handoff-$date-$n.md"; $n++
    }
    Write-Handoff $prepared $handoff $OutDir $summary

    Say ''
    Say "prepared $($prepared.date): game $($prepared.game.version) (build $($prepared.game.build))"
    foreach ($it in $prepared.items) {
        Say ("  {0,-22} {1,-8} {2}" -f $(if ($it.kind -eq 'base') { 'base pack' } else { $it.display }), $it.version, $(if ($it.changed) { "new (was $(if ($it.oldVersion) { $it.oldVersion } else { 'not released' }))" } else { 'unchanged' }))
    }
    $vm = @($summary | Where-Object { $_ -match '^\s*vm:' } | Select-Object -First 1)
    if ($vm) { Say "  $("$($vm[0])".Trim())" }
    Say "  result: $(@($summary | Where-Object { $_ -match '^result:' } | Select-Object -Last 1))"
    Say ''
    Say "hand out (from $OutDir):"
    foreach ($it in $prepared.items | Where-Object { $_.handOut }) { foreach ($f in $it.files | Where-Object { $_.rel -notmatch '-(screenshot-\d+|icon)\.' }) { Say ("  {0,-34} {1}" -f $f.name, $f.sha256) } }
    Say '  TESTERS.md'
    Say "handoff: $handoff (uncommitted)"
    Say "next: look at the handoff and its test list, then ./tools/release/publish.ps1"
    $exitCode = 0
} catch {
    $msg = $_.Exception.Message
    if ($msg.StartsWith('refused: ')) { $msg } else { "refused: unexpected failure: $msg ($($_.InvocationInfo.PositionMessage -replace '\s+', ' '))" }
    $exitCode = 1
}
exit $exitCode
