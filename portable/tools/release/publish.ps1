#Requires -Version 7.5
<#
.SYNOPSIS
  Publishes a prepared release (prepare.ps1): pushes, GitHub releases, a re-download check, the catalog worktree;
  stops once for the user's signature, and on the rerun verifies it and finishes. Never signs.
.DESCRIPTION
  Reads build/release/prepared.json (written by prepare.ps1; -OutDir overrides the folder). Every step is skipped
  when it is already done, so a rerun continues where the last run stopped:

    0. Pre-flight, all problems first and nothing touched: every tag exists locally; the files still have their
       prepared SHA-256; a tag already on the remote must be at the same commit (a pushed tag is never moved: bump
       instead, with prepare.ps1); a repo with no `origin` is refused unless -CreateRepos; the catalog checkout
       (<main checkout>/catalog) is on main and clean.
    1. Each mod repo: `git push origin main <tag>` (with -CreateRepos, a repo without origin is first created on
       GitHub with `gh repo create` and given its remote; that is the only way a GitHub repo is created).
    2. The base repo (NuclearNightmare-Community/base): a clone of it gets base-pack/ at the base tag, one commit
       and the tag, then is pushed.
    3. GitHub releases: `gh release create <tag> --verify-tag` with the assets (a release that exists only gets the
       assets it lacks).
    4. Re-downloads every release's assets and compares their SHA-256 with the prepared ones; a mismatch refuses
       naming the asset, before the catalog is touched.
    5. The catalog, in a worktree catalog/.worktrees/p (branch publish-<serial>): `index.ps1 add` for every entry
       not yet listed, `bump`, the stale index.json.minisig removed; then it prints the exact `index.ps1 sign-index`
       command and exits 0 as "waiting for signature". After you ran it, run publish.ps1 again: it checks
       index.json.minisig with verify.ps1 against the release key (a bad signature is `refused: signature`, exit 1,
       nothing pushed), commits index.json and index.json.minisig byte-exact, merges into the catalog's main,
       pushes, removes the worktree, waits for the catalog workflow (`gh run watch --exit-status`) and runs
       verify.ps1 -Url on both live locations.

  Never signs and never touches the release key; -TrustedKeys (tests only) replaces the built-in keys in the
  verify.ps1 runs. Exit 0 when it finished or is waiting for the signature, 1 on a refusal ("refused: <reason>").
  -Tools (tests only): Gh (a script path or script block replacing `gh`), RemoteUrl (script block: GitHub repo ->
  clone URL), Verify (script block: url, out folder -> @{ Code; Out }), Sleep (script block: seconds).
.EXAMPLE
  ./tools/release/publish.ps1
.EXAMPLE
  ./tools/release/publish.ps1 -CreateRepos
#>
param(
    [switch] $CreateRepos,
    [string] $Workspace,
    [string] $OutDir,
    [string] $TrustedKeys,
    [hashtable] $Tools = @{}
)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'release-lib.ps1')
$CatalogRepo = 'NuclearNightmare-Community/catalog'
$CatalogUrls = @('https://nuclearnightmare-community.github.io/catalog/', 'https://github.com/NuclearNightmare-Community/catalog/releases/download/catalog/')
$pwshExe = (Get-Process -Id $PID).Path

function Get-Json([string] $path) { Get-Content -LiteralPath $path -Raw -Encoding utf8 | ConvertFrom-Json -DateKind String -Depth 64 -NoEnumerate }
function Get-RemoteUrlFor([string] $ghRepo) { if ($Tools.RemoteUrl) { & $Tools.RemoteUrl $ghRepo } else { "https://github.com/$ghRepo.git" } }
function Wait-Seconds([int] $s) { if ($Tools.Sleep) { & $Tools.Sleep $s } else { Start-Sleep $s } }
function Get-RefCommit([string] $repo, [string] $remote, [string] $ref) {
    $r = Invoke-Git $repo @('ls-remote', $remote, $ref)
    if ($r.Code -ne 0) { return $null }
    $l = @($r.Out | Where-Object { "$_" -match '^[0-9a-f]{40,64}\s' })[0]
    if ($l) { ("$l" -split '\s+')[0] } else { '' }
}
function Test-GhOk($r) { $r.Code -eq 0 }
function Get-FirstLines($r, [int] $n = 3) { (($r.Out | Where-Object { "$_".Trim() } | Select-Object -First $n) -join ' | ') }

function Invoke-ChildScript([string] $script, [string[]] $argv) {
    $out = @(& $pwshExe -NoProfile -NonInteractive -File $script @argv 2>&1 | ForEach-Object { "$_" })
    @{ Code = $LASTEXITCODE; Out = $out }
}

# ---------------------------------------------------------------------------------------------------------------
# Catalog helpers
# ---------------------------------------------------------------------------------------------------------------
function Test-IndexHas($idx, [string] $id, [string] $version) {
    foreach ($p in @($idx.packages)) {
        if ("$($p.id)".ToLowerInvariant() -ceq $id) { foreach ($v in @($p.versions)) { if ($v.version -ceq $version) { return $true } } }
    }
    $false
}

$exitCode = 1
try {
    $root = if ($Workspace) { FullPath $Workspace } else { Get-Checkout $PSScriptRoot }
    $main = Get-MainCheckout $root
    $OutDir = if ($OutDir) { FullPath $OutDir } else { Join-Path $main 'build/release' }
    $prepPath = Join-Path $OutDir 'prepared.json'
    if (-not (Test-Path -LiteralPath $prepPath -PathType Leaf)) { Refuse "no prepared release at ${prepPath}: run prepare.ps1 first" }
    $prep = Get-Json $prepPath
    if ($prep.schema -ne 1) { Refuse "prepared.json has an unknown schema ($($prep.schema))" }
    Say "publish: prepared $($prep.prepared) (game $($prep.game.version)); $(@($prep.items).Count) repos"
    $items = @($prep.items | ForEach-Object {
        $it = $_
        $it | Add-Member -NotePropertyName Repo -NotePropertyValue $(if ($it.kind -eq 'base') { $root } else { FullPath (Join-Path $main $it.repoRel) }) -Force
        $it | Add-Member -NotePropertyName NeedsCreate -NotePropertyValue $false -Force
        $it
    })
    $cat = Join-Path $main $prep.catalog

    # --- 0. pre-flight ---------------------------------------------------------------------------------------------
    $problems = [Collections.Generic.List[string]]::new()
    foreach ($it in $items) {
        $label = if ($it.kind -eq 'base') { 'base pack' } else { $it.repoRel }
        if (-not (Test-Path -LiteralPath (Join-Path $it.Repo '.git'))) { $problems.Add("${label}: not a git repo at $($it.Repo)"); continue }
        $localTag = Get-TagCommit $it.Repo $it.tag
        if (-not $localTag) { $problems.Add("${label}: tag $($it.tag) not found locally; run prepare.ps1"); continue }
        $it | Add-Member -NotePropertyName LocalTag -NotePropertyValue $localTag -Force
        foreach ($f in $it.files) {
            $p = Join-Path $OutDir $f.rel
            if (-not (Test-Path -LiteralPath $p -PathType Leaf)) { $problems.Add("${label}: $($f.name) is missing in $OutDir"); continue }
            if ((Get-FileSha256 $p) -cne $f.sha256) { $problems.Add("${label}: $($f.name) changed since prepare.ps1 (SHA-256 differs); run prepare.ps1 again") }
        }
        foreach ($en in $it.entries) { if (-not (Test-Path -LiteralPath (Join-Path $OutDir $en))) { $problems.Add("${label}: $en is missing in $OutDir") } }
        if (-not $it.ghRepo) { $problems.Add("${label}: no GitHub repo in its entry"); continue }
        if ($it.kind -eq 'base') {
            $ti = Get-RemoteTagInfo $root (Get-RemoteUrlFor $it.ghRepo) $it.tag
            if (-not $ti.Ok) {
                if (-not $CreateRepos) { $problems.Add("base pack: cannot read $($it.ghRepo) ($($ti.Message)); if it does not exist yet, rerun with -CreateRepos") }
                else { $v = Invoke-Gh $Tools @('repo', 'view', $it.ghRepo); if (Test-GhOk $v) { $problems.Add("base pack: $($it.ghRepo) exists but cannot be read ($($ti.Message))") } else { $it.NeedsCreate = $true } }
            }
            continue
        }
        $origin = Get-Git $it.Repo @('remote', 'get-url', 'origin')
        if (-not $origin) {
            if (-not $CreateRepos) { $problems.Add("${label}: no remote 'origin' (the GitHub repo $($it.ghRepo) does not exist yet); rerun with -CreateRepos to create it") }
            else { $it.NeedsCreate = $true }
            continue
        }
        $ti = Get-RemoteTagInfo $it.Repo 'origin' $it.tag
        if (-not $ti.Ok) { $problems.Add("${label}: cannot read origin ($($ti.Message))"); continue }
        if ($ti.Exists -and $ti.Commit -cne $localTag) {
            $problems.Add("${label}: tag $($it.tag) is on the remote at $($ti.Commit), not at $localTag; a pushed tag is never moved: change something and run prepare.ps1 for a new version")
        }
    }
    if (-not (Test-Path -LiteralPath (Join-Path $cat '.git'))) { $problems.Add("catalog: not a git repo at $cat") }
    else {
        $br = Get-Git $cat @('branch', '--show-current')
        if (-not $br -or "$($br[0])".Trim() -cne 'main') { $problems.Add("catalog: the checkout is not on main") }
        $d = Get-Git $cat @('status', '--porcelain')
        $d = @($d | Where-Object { $_ -notmatch '^\?\? \.worktrees/' })
        if ($d.Count) { $problems.Add("catalog: working tree is dirty ($("$($d[0])".Trim()))") }
        if (-not (Get-Git $cat @('remote', 'get-url', 'origin'))) { $problems.Add("catalog: no remote 'origin'") }
    }
    if ($problems.Count) { foreach ($p in $problems) { "refused: $p" }; exit 1 }
    Say 'pre-flight: ok'

    # --- 1. push the mod repos ----------------------------------------------------------------------------------------
    foreach ($it in $items | Where-Object { $_.kind -ne 'base' }) {
        $repo = $it.Repo; $tag = $it.tag
        $firstPush = $false
        if ($it.NeedsCreate) {
            $v = Invoke-Gh $Tools @('repo', 'view', $it.ghRepo)
            if (Test-GhOk $v) { Say "skip: GitHub repo $($it.ghRepo) exists" }
            else {
                $desc = (Get-Json (Join-Path $OutDir $it.entries[0])).description
                $c = Invoke-Gh $Tools @('repo', 'create', $it.ghRepo, '--public', '--description', "$desc")
                if (-not (Test-GhOk $c)) { Refuse "gh repo create $($it.ghRepo) failed: $(Get-FirstLines $c)" }
                Say "ok: created GitHub repo $($it.ghRepo)"
            }
            Invoke-GitOk $repo @('remote', 'add', 'origin', (Get-RemoteUrlFor $it.ghRepo)) "adding origin to $($it.repoRel)" | Out-Null
            $firstPush = $true
        }
        $localMain = (Get-Git $repo @('rev-parse', 'refs/heads/main'))[0]
        $remoteMain = Get-RefCommit $repo 'origin' 'refs/heads/main'
        $ti = Get-RemoteTagInfo $repo 'origin' $tag
        if ($remoteMain -ceq $localMain -and $ti.Ok -and $ti.Exists) { Say "skip: $($it.repoRel) main and $tag are already on origin"; continue }
        $pushArgs = @('push', '-q') + $(if ($firstPush) { @('-u') } else { @() }) + @('origin', 'main', "refs/tags/$tag")
        $r = Invoke-Git $repo $pushArgs
        if ($r.Code -ne 0) { Refuse "push of $($it.repoRel) failed: $(($r.All | Select-Object -First 3) -join ' | ')" }
        Say "ok: pushed $($it.repoRel) main and $tag"
    }

    # --- 2. the base repo ---------------------------------------------------------------------------------------------
    foreach ($it in $items | Where-Object { $_.kind -eq 'base' }) {
        $url = Get-RemoteUrlFor $it.ghRepo
        if ($it.NeedsCreate) {
            $c = Invoke-Gh $Tools @('repo', 'create', $it.ghRepo, '--public', '--description', 'Nuclear Nightmare base pack and installer')
            if (-not (Test-GhOk $c)) { Refuse "gh repo create $($it.ghRepo) failed: $(Get-FirstLines $c)" }
            Say "ok: created GitHub repo $($it.ghRepo)"
        }
        $ti = Get-RemoteTagInfo $root $url $it.tag
        if ($ti.Ok -and $ti.Exists) { Say "skip: base repo $($it.ghRepo) already has $($it.tag)"; continue }
        $tmpRoot = [IO.Path]::GetTempPath()
        $b = Join-Path $tmpRoot "nn-base-$($it.version)-$([guid]::NewGuid().ToString('N').Substring(0, 8))"
        $zip = "$b.zip"
        try {
            Invoke-GitOk $tmpRoot @('clone', '-q', $url, $b) "clone of $($it.ghRepo)" | Out-Null
            Get-ChildItem -LiteralPath $b -Force | Where-Object Name -ne '.git' | Remove-Item -Recurse -Force
            Invoke-GitOk $root @('archive', '--format=zip', '-o', $zip, "$($it.tag):base-pack") "archive of base-pack at $($it.tag)" | Out-Null
            [IO.Compression.ZipFile]::ExtractToDirectory($zip, $b, $true)
            Invoke-GitOk $b @('add', '-A') | Out-Null
            $names = Get-Git $b @('diff', '--cached', '--name-only')
            if (-not $names -or -not @($names).Count) { Refuse "base repo: base-pack at $($it.tag) changes nothing in $($it.ghRepo); the tag can't be added (bump the base pack with prepare.ps1)" }
            $un = Get-Git $root @('config', 'user.name'); $ue = Get-Git $root @('config', 'user.email')
            $ident = @('-c', "user.name=$(if ($un) { $un[0] } else { 'release' })", '-c', "user.email=$(if ($ue) { $ue[0] } else { 'release@localhost' })")
            Invoke-GitOk $b ($ident + @('commit', '-q', '-m', "Base pack $($it.version)")) 'commit in the base repo' | Out-Null
            Invoke-GitOk $b ($ident + @('tag', '-a', $it.tag, '-m', "Base pack $($it.version)")) 'tag in the base repo' | Out-Null
            Invoke-GitOk $b @('push', '-q', 'origin', 'HEAD:refs/heads/main', "refs/tags/$($it.tag)") 'push of the base repo' | Out-Null
            Say "ok: base repo $($it.ghRepo): $(@($names).Count) file(s) changed, $($it.tag) pushed"
        } finally {
            Remove-Item -LiteralPath $b -Recurse -Force -ErrorAction SilentlyContinue
            Remove-Item -LiteralPath $zip -Force -ErrorAction SilentlyContinue
        }
    }

    # --- 3. GitHub releases ------------------------------------------------------------------------------------------
    foreach ($it in $items) {
        $paths = @($it.files | ForEach-Object { Join-Path $OutDir $_.rel })
        $v = Invoke-Gh $Tools @('release', 'view', $it.tag, '-R', $it.ghRepo, '--json', 'assets')
        if (Test-GhOk $v) {
            $have = @((($v.Out -join "`n") | ConvertFrom-Json).assets | ForEach-Object { $_.name })
            $missing = @($it.files | Where-Object { $_.name -cnotin $have })
            if (-not $missing.Count) { Say "skip: release $($it.tag) of $($it.ghRepo) exists with its assets"; continue }
            $up = Invoke-Gh $Tools (@('release', 'upload', $it.tag, '-R', $it.ghRepo, '--clobber') + @($missing | ForEach-Object { Join-Path $OutDir $_.rel }))
            if (-not (Test-GhOk $up)) { Refuse "gh release upload for $($it.ghRepo) $($it.tag) failed: $(Get-FirstLines $up)" }
            Say "ok: uploaded $(($missing | ForEach-Object { $_.name }) -join ', ') to the release $($it.tag) of $($it.ghRepo)"
            continue
        }
        $c = Invoke-Gh $Tools (@('release', 'create', $it.tag, '-R', $it.ghRepo, '--verify-tag', '--title', $it.title, '--notes', $it.notes) + $paths)
        if (-not (Test-GhOk $c)) { Refuse "gh release create $($it.tag) for $($it.ghRepo) failed: $(Get-FirstLines $c)" }
        Say "ok: created release $($it.tag) of $($it.ghRepo) ($(($it.files | ForEach-Object { $_.name }) -join ', '))"
    }

    # --- 4. re-download and compare ----------------------------------------------------------------------------------
    $check = Join-Path ([IO.Path]::GetTempPath()) "nn-rel-check-$([guid]::NewGuid().ToString('N').Substring(0, 8))"
    $bad = [Collections.Generic.List[string]]::new()
    try {
        foreach ($it in $items) {
            $d = Join-Path $check (($it.ghRepo -replace '/', '__') + '-' + $it.tag)
            $null = New-Item -ItemType Directory -Force $d
            $dl = Invoke-Gh $Tools @('release', 'download', $it.tag, '-R', $it.ghRepo, '-D', $d, '--clobber')
            if (-not (Test-GhOk $dl)) { $bad.Add("release $($it.tag) of $($it.ghRepo) can't be downloaded: $(Get-FirstLines $dl)"); continue }
            foreach ($f in $it.files) {
                $p = Join-Path $d $f.name
                if (-not (Test-Path -LiteralPath $p)) { $bad.Add("asset $($f.name) of $($it.ghRepo) $($it.tag) is not on the release"); continue }
                $got = Get-FileSha256 $p
                if ($got -cne $f.sha256) { $bad.Add("asset $($f.name) of $($it.ghRepo) $($it.tag): the download has SHA-256 $got, the prepared file $($f.sha256); delete the asset on GitHub (gh release delete-asset) and rerun") }
            }
        }
    } finally { Remove-Item -LiteralPath $check -Recurse -Force -ErrorAction SilentlyContinue }
    if ($bad.Count) { foreach ($b2 in $bad) { "refused: $b2" }; Say 'the catalog was not touched'; exit 1 }
    Say "ok: every asset of $($items.Count) releases re-downloaded and equal to the prepared SHA-256"

    # --- 5. the catalog -----------------------------------------------------------------------------------------------
    $entries = foreach ($it in $items) {
        foreach ($en in $it.entries) {
            $e = Get-Json (Join-Path $OutDir $en)
            [pscustomobject]@{ File = (Join-Path $OutDir $en); Id = "$($e.id)".ToLowerInvariant(); Version = "$($e.versions[0].version)" }
        }
    }
    $mainIdxText = Get-AtRev $cat 'refs/heads/main' 'index.json'
    if ($null -eq $mainIdxText) { Refuse 'catalog: no index.json on main' }
    $mainIdx = $mainIdxText | ConvertFrom-Json -DateKind String -Depth 64 -NoEnumerate
    $need = @($entries | Where-Object { -not (Test-IndexHas $mainIdx $_.Id $_.Version) })
    $wt = Join-Path $cat '.worktrees/p'
    $indexTool = Join-Path $PSScriptRoot 'index.ps1'
    $verifyTool = Join-Path $PSScriptRoot 'verify.ps1'
    $tk = if ($TrustedKeys) { @('-TrustedKeys', $TrustedKeys) } else { @() }
    if (-not $need.Count) { Say "skip: the catalog's main (serial $($mainIdx.serial)) already lists every entry" }
    else {
        $n = [int]$mainIdx.serial + 1
        $branch = "publish-$n"
        if (-not (Test-Path -LiteralPath $wt)) {
            $hasBranch = [bool]((Get-Git $cat @('branch', '--list', $branch)) -match '\S')
            $wa = if ($hasBranch) { @('worktree', 'add', $wt, $branch) } else { @('worktree', 'add', $wt, '-b', $branch, 'main') }
            Invoke-GitOk $cat $wa 'catalog worktree' | Out-Null
            Say "ok: catalog worktree $wt ($branch)"
        }
        $idxPath = Join-Path $wt 'index.json'
        $sig = Join-Path $wt 'index.json.minisig'
        $wtIdx = Get-Json $idxPath
        if ([int]$wtIdx.serial -le [int]$mainIdx.serial) {
            foreach ($e in $need) {
                if (Test-IndexHas $wtIdx $e.Id $e.Version) { continue }
                $r = Invoke-ChildScript $indexTool @('add', '-Entry', $e.File, '-Index', $idxPath)
                if ($r.Code -ne 0) { Refuse "index.ps1 add for $($e.Id) $($e.Version) failed: $(($r.Out | Select-Object -Last 2) -join ' | ')" }
                $wtIdx = Get-Json $idxPath
            }
            $r = Invoke-ChildScript $indexTool @('bump', '-Index', $idxPath)
            if ($r.Code -ne 0) { Refuse "index.ps1 bump failed: $(($r.Out | Select-Object -Last 2) -join ' | ')" }
            if (Test-Path -LiteralPath $sig) { Remove-Item -LiteralPath $sig -Force }
            Say "ok: catalog worktree has $($need.Count) new entr$(if ($need.Count -eq 1) { 'y' } else { 'ies' }) and serial $n; the old signature is removed"
        } else {
            $wtIdx = Get-Json $idxPath
            $lacking = @($need | Where-Object { -not (Test-IndexHas $wtIdx $_.Id $_.Version) })
            if ($lacking.Count) { Refuse "the catalog worktree $wt is already bumped but lacks $(($lacking | ForEach-Object { "$($_.Id) $($_.Version)" }) -join ', '); remove it (git -C catalog worktree remove --force .worktrees/p; git -C catalog branch -D $branch) and rerun" }
        }
        if (-not (Test-Path -LiteralPath $sig)) {
            Say ''
            Say 'waiting for signature. Run this from the workspace root (your release key on the USB stick; set the real path first):'
            Say ''
            Say "  ./tools/release/index.ps1 sign-index -Index catalog/.worktrees/p/index.json -SecretKey '/path/to/release.key'"
            Say ''
            Say 'then run publish.ps1 again.'
            exit 0
        }
        $v = Invoke-ChildScript $verifyTool (@('-Index', $idxPath) + $tk)
        if ($v.Code -ne 0 -or "$($v.Out[0])" -cne 'outcome: ok') {
            "refused: signature: index.json.minisig does not verify against the release key ($(($v.Out | Select-Object -First 2) -join ' | ')); nothing was pushed. Sign again with the sign-index command, then rerun"
            exit 1
        }
        $wtIdx = Get-Json $idxPath
        Say "ok: the signature verifies ($($v.Out | Where-Object { $_ -like 'signer:*' } | Select-Object -First 1))"
        $st = Get-Git $wt @('status', '--porcelain')
        $other = @($st | Where-Object { "$_".Substring(3) -notin 'index.json', 'index.json.minisig' })
        if ($other.Count) { Refuse "the catalog worktree holds other changes ($("$($other[0])".Trim())); only index.json and index.json.minisig may change" }
        Invoke-GitOk $wt @('add', 'index.json', 'index.json.minisig') | Out-Null
        Invoke-GitOk $wt @('commit', '-q', '-m', "Publish catalog serial $($wtIdx.serial)") 'catalog commit' | Out-Null
        foreach ($f in 'index.json', 'index.json.minisig') {
            $inGit = (Get-Git $wt @('rev-parse', "HEAD:$f"))[0]
            $onDisk = (Get-Git $wt @('hash-object', '--no-filters', $f))[0]
            if ($inGit -cne $onDisk) { Refuse "the committed $f differs from the signed file (a line-ending filter?); nothing was pushed" }
        }
        Invoke-GitOk $cat @('merge', '--ff-only', '-q', $branch) 'merge of the catalog branch' | Out-Null
        Say "ok: catalog serial $($wtIdx.serial) committed byte-exact and merged into main"
    }
    # The signature on the catalog's main is always checked before anything is pushed.
    $v = Invoke-ChildScript $verifyTool (@('-Index', (Join-Path $cat 'index.json')) + $tk)
    if ($v.Code -ne 0 -or "$($v.Out[0])" -cne 'outcome: ok') {
        "refused: signature: the catalog's index.json.minisig does not verify against the release key ($(($v.Out | Select-Object -First 2) -join ' | ')); nothing was pushed"
        exit 1
    }
    # push
    $localMain = (Get-Git $cat @('rev-parse', 'refs/heads/main'))[0]
    $remoteMain = Get-RefCommit $cat 'origin' 'refs/heads/main'
    if ($remoteMain -ceq $localMain) { Say 'skip: the catalog is already pushed' }
    else {
        $r = Invoke-Git $cat @('push', '-q', 'origin', 'main')
        if ($r.Code -ne 0) { Refuse "push of the catalog failed: $(($r.All | Select-Object -First 3) -join ' | ')" }
        Say 'ok: catalog main pushed'
    }
    # remove the worktree and its branch once merged
    if (Test-Path -LiteralPath $wt) {
        $wh = Get-Git $wt @('rev-parse', 'HEAD')
        $merged = $wh -and ((Invoke-Git $cat @('merge-base', '--is-ancestor', $wh[0], 'refs/heads/main')).Code -eq 0)
        if ($merged) {
            $wb = Get-Git $wt @('branch', '--show-current')
            $null = Invoke-Git $cat @('worktree', 'remove', '--force', $wt)
            if (Test-Path -LiteralPath $wt) { Remove-Item -LiteralPath $wt -Recurse -Force -ErrorAction SilentlyContinue }
            $null = Invoke-Git $cat @('worktree', 'prune')
            if ($wb -and "$($wb[0])".Trim()) { $null = Invoke-Git $cat @('branch', '-d', "$($wb[0])".Trim()) }
            Say 'ok: catalog worktree removed'
        }
    }
    # the workflow
    $runId = $null
    for ($i = 0; $i -lt 8 -and -not $runId; $i++) {
        if ($i -gt 0) { Wait-Seconds 15 }
        $rl = Invoke-Gh $Tools @('run', 'list', '-R', $CatalogRepo, '--commit', $localMain, '--json', 'databaseId', '--jq', '.[0].databaseId')
        $first = @($rl.Out | Where-Object { "$_" -match '^\d+$' })[0]
        if ((Test-GhOk $rl) -and $first) { $runId = $first }
    }
    if (-not $runId) { Refuse "no workflow run of $CatalogRepo found for commit $localMain; look at its Actions page" }
    $w = Invoke-Gh $Tools @('run', 'watch', $runId, '-R', $CatalogRepo, '--exit-status')
    if (-not (Test-GhOk $w)) { Refuse "the catalog workflow (run $runId) failed: $(Get-FirstLines $w); rerun its failed jobs (gh run rerun $runId --failed -R $CatalogRepo) and publish.ps1 again" }
    Say "ok: the catalog workflow (run $runId) succeeded"
    # both live locations
    $vtmp = Join-Path ([IO.Path]::GetTempPath()) "nn-cat-verify-$([guid]::NewGuid().ToString('N').Substring(0, 8))"
    try {
        $k = 0
        foreach ($u in $CatalogUrls) {
            $k++
            $od = Join-Path $vtmp "loc$k"
            $r = if ($Tools.Verify) { & $Tools.Verify $u $od } else { Invoke-ChildScript $verifyTool (@('-Url', $u, '-OutDir', $od) + $tk) }
            if ($r.Code -ne 0 -or "$($r.Out[0])" -cne 'outcome: ok') { Refuse "verify.ps1 -Url $u did not say ok: $(($r.Out | Select-Object -First 2) -join ' | ')" }
            Say "ok: verify.ps1 -Url $u -> outcome: ok"
        }
    } finally { Remove-Item -LiteralPath $vtmp -Recurse -Force -ErrorAction SilentlyContinue }
    Say ''
    Say "publish: done. Nothing was announced."
    $exitCode = 0
} catch {
    $msg = $_.Exception.Message
    if ($msg.StartsWith('refused: ')) { $msg } else { "refused: unexpected failure: $msg ($($_.InvocationInfo.PositionMessage -replace '\s+', ' '))" }
    $exitCode = 1
}
exit $exitCode
