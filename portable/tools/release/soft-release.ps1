#Requires -Version 7.5
# Windows-only: drives the Hyper-V test VM and uses robocopy
<#
.SYNOPSIS
  One command for a soft release: checks the release manifest, rebuilds only what changed, scans and checks the
  outputs, runs the VM install check when the installer or the base pack changed, and prints one summary.
.DESCRIPTION
  soft-release.ps1 automates soft-release.md sections 3 (build) and 4 (VM install check) and the file checks of
  section 5. Run it from the main checkout or a worktree of it with PowerShell 7.5+, with no game or editor running.
  The workspace is -Workspace, else the checkout holding this script; base-pack/ and TESTERS.md are read there.
  Mod repos, dumps\ (the VM lock and logs, where tools/vm/vm-log.ps1 writes) and the default -OutDir
  (build\release) are always the main checkout's (the parent of `git rev-parse --git-common-dir`): mods/* are their
  own repos and dumps/ is ignored, so neither exists in a worktree.

  Input: the manifest tools/release/release.json (or -Manifest):
    { "base":    { "tag": "v0.1.0" },                                  workspace tag; base-pack/ is read at it
      "nucleus": { "repo": "mods/Nucleus", "tag": "v0.6.0",
                   "buildArgs": { "Ue4ssSrc": "{workspace}\\mods\\Nucleus\\ue4ss-src" } },
      "modManager": { "repo": "mods/mod-manager", "tag": "v0.4.0" },          required: the base pack carries it
      "mods":    [ { "repo": "mods/hud-clock", "tag": "v0.3.0" }, ... ],
      "vm":      { "copy": "v8.2-build26512322-clean" } }               optional; the clean VM game copy
  Repo paths are relative to the main checkout. "{workspace}" in a buildArgs string is replaced by
  the main checkout's path, so the manifest holds no user path. buildArgs is passed to release.ps1 -BuildArgs.
  "base" may also say "noInstallerExe": true (base-pack.ps1 -NoInstallerExe: no Install-NNMods.exe).

  1. Preflight. Every problem is one "refused: <reason>" line, all of them are printed, then exit 1:
     a Nuclear Nightmare or Unreal editor process running (as the map kit's C:\nn-maps\kit\host-check.ps1 checks; with -WhatIf
     only a "note:"); a tag missing locally; mod.json version at the tag not equal to the tag; a mod's (or
     Nucleus's) game {version, build} at its tag not equal to base.json's at the base tag; a dependsOn need not
     met by the version in this release (Test-VersionNeed from the mod's own deploy-lib.ps1 at its tag, the rule
     of core's nucleus.semver, with the dependency's compat.floor); a dependency that isn't in the release; a dirty
     working tree in a mod repo that has to be rebuilt (release.ps1 needs it clean); a mod.json id that the id
     normalizer (modid.ps1) refuses, or Nucleus's not being nuclearnightmare-community.nucleus, or the Mod
     Manager's not being nuclearnightmare-community.mod-manager; the Mod Manager (mods/mod-manager or its id) listed
     under "mods" (it comes with the base pack, story 17: list it as "modManager"). Ids are compared
     (duplicates, dependsOn) through the normalizer. Mod zips are named by the id's mod part (<mod>-<version>.zip),
     the base pack base-<version>.zip and base-installer-<version>/Install-NNMods.exe.
  2. Build only what changed, against the record of the last successful release (<OutDir>/release-record.json):
     an artifact is rebuilt when -Force, when the record has no entry for it, when its tag's commit differs from
     the recorded one, when an output is missing or its SHA-256 differs from the recorded one, or (base pack) when
     the Nucleus or Mod Manager zip it was built with differs. Nucleus, the Mod Manager and each mod: release.ps1
     -Repo -Tag -OutDir [-BuildArgs]; the base pack: base-pack.ps1 -Tag -NucleusZip -ModManagerZip -Repo -OutDir.
     The Mod Manager's zip is not handed out (the base pack carries it). Each runs in a child pwsh (-Command "& <script>
     ..."); its whole output goes to <OutDir>/logs/<artifact>.log and to the console. A non-zero exit stops the
     release with its last lines and the log path. The record is written after each successful build.
  3. Checks: the printed sha256 equals the file's, base-pack.ps1's two "contains:" lines equal the release's
     Nucleus, then its Mod Manager, and its "defender:" line says no threats; a personal-info scan of every file
     inside every zip, the
     exe and TESTERS.md, as raw bytes and as UTF-16LE, ignoring case, for the Windows user name, "C:\Users", the
     workspace's git user.email and user.name, the family name (last word of user.name) and "gmail": any hit
     fails, naming file and pattern. The pinned UE4SS files (zip entries whose SHA-256 base.json records) skip
     only "C:\Users": the upstream UE4SS.dll holds its CI's C:\Users\runneradmin\.cargo\ paths. tools/release/TESTERS.md is copied to <OutDir>/TESTERS.md and must name each
     handed-out file and "Nucleus <version>" and no other "<name>-<x.y.z>.zip" (a mismatch is a warning).
  4. VM install check (soft-release.md section 4) when the base zip's or the exe's SHA-256 differs from what the
     last passing VM check installed, or -VmCheck; -SkipVm skips it. Starting NNB needs -StartFreeMB (12 GB; NNB has 8 GB) available host memory. It takes dumps\vm.lock atomically (refuses
     if held) and releases it at the end, starts NNB (vm-start.ps1), reuses the VM copy C:\nn\<vm.copy> when clean
     (no dwmapi.dll, ue4ss\ or nn-mods-install.json; Content\Paks only the game pak) or creates it as vm-copy.ps1
     -NoUE4SS does (robocopy of the VM's Steam install at base.json's build, steam_appid.txt, firewall rule);
     refuses a copy that exists but isn't clean. It stages the handed-out files in the VM user's Downloads,
     checks their SHA-256 there, installs with Install-NNMods.exe -GameDir <copy> -Pack -Mod (the explicit copy,
     so the installer's transient "game is running" for the Steam folder right after Steam starts can't matter),
     installs a second time (nucleus and modmanager kept, mods.txt without duplicates, "ModManager : 1" second), launches to the
     main menu (vm-launch.ps1), polls vm-log.ps1 for "[Nucleus] READY version=<v> native=<v>", "[ModManager] READY"
     and each mod's
     "[<Name>] READY" (or "[<Name>] loaded <version>" from a mod without core), fails on any ERROR or FAIL line, stops the game (vm-stop.ps1), uninstalls, checks the copy
     is clean again, and finally shuts NNB down (vm-shutdown.ps1).
  5. Summary: each artifact, version, rebuilt or reused, SHA-256; the checks; the VM result; the files to hand
     out; the time per phase. Also written to <OutDir>/release-summary.txt.

  -WhatIf (alias of -Plan) runs the preflight and prints what would be rebuilt and checked; it builds, copies,
  scans and writes nothing. -Adopt records existing outputs as the last release without building: each output
  must exist and match its tag (zip entry times equal to the tag commit's time, which both build scripts write;
  mod.json at the tag equal to the zip's; the base zip's Nucleus and Mod Manager files equal to their zips', and
  the exe carrying the base zip byte for byte). It also records the VM check as passed for those files: use it only for
  outputs you built and VM-checked by hand (soft-release.md).

  Exit 0 when everything passed (TESTERS.md warnings included), 1 on a refusal or a failed step.
  -Tools (tests only): ReleaseScript, BasePackScript (paths), GameProcesses, VmCheck, Patterns, ExeResourceSha (script blocks).
.EXAMPLE
  ./tools/release/soft-release.ps1 -WhatIf
.EXAMPLE
  ./tools/release/soft-release.ps1
.EXAMPLE
  ./tools/release/soft-release.ps1 -Force -VmCheck
#>
param(
    [string] $Manifest,
    [Alias('WhatIf')] [switch] $Plan,
    [switch] $Force,
    [switch] $Adopt,
    [switch] $VmCheck,
    [switch] $SkipVm,
    [int] $StartFreeMB = 12288,
    [string] $Workspace,
    [string] $OutDir,
    [hashtable] $Tools = @{}
)
$ErrorActionPreference = 'Stop'
# The id normalizer (ConvertTo-ModId, Get-ModPart).
. (Join-Path $PSScriptRoot 'modid.ps1')
$CoreId = 'nuclearnightmare-community.nucleus'
$MmId = 'nuclearnightmare-community.mod-manager'

$SemverRx = '^(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)(-[0-9A-Za-z.-]+)?(\+[0-9A-Za-z.-]+)?\z'
$ExeName = 'Install-NNMods.exe'
$RecordSchema = 1

class ReleaseRefusal : Exception { ReleaseRefusal([string] $message) : base($message) {} }
function Refuse([string] $message) { throw [ReleaseRefusal]::new($message) }
function Say([string] $line = '') { Write-Host $line }
function FullPath([string] $p) { $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($p) }
function Sha256File([string] $path) { (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash.ToLowerInvariant() }
function NowUtc { [datetime]::UtcNow.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [Globalization.CultureInfo]::InvariantCulture) }
function Has($obj, [string] $name) { $obj -is [Management.Automation.PSCustomObject] -and $obj.PSObject.Properties.Name -ccontains $name }

# git in $dir; stdout lines, or $null on a non-zero exit.
function Get-Git([string] $dir, [string[]] $argv) {
    $out = @(& git -C $dir @argv 2>$null)
    if ($LASTEXITCODE -ne 0) { return $null }
    , $out
}

# The main checkout of the repo holding $dir, also when $dir is in a worktree of it: the parent of the shared git
# folder (`git rev-parse --git-common-dir`). mods/<repo> (their own repos, ignored), dumps/ and build/ live only there.
function Get-MainCheckout([string] $dir) {
    $c = Get-Git $dir @('rev-parse', '--path-format=absolute', '--git-common-dir')
    if (-not $c) { Refuse "not a git repo: $dir" }
    Split-Path ([IO.Path]::GetFullPath("$($c[0])".Trim()))
}

# The checkout (main or worktree) holding $dir: its top folder.
function Get-Checkout([string] $dir) {
    $t = Get-Git $dir @('rev-parse', '--show-toplevel')
    if (-not $t) { Refuse "not a git repo: $dir" }
    [IO.Path]::GetFullPath("$($t[0])".Trim())
}

# A file at a tag as text, or $null when the tag or the file is missing.
function Get-AtTag([string] $repo, [string] $tag, [string] $path) {
    $l = Get-Git $repo @('show', "refs/tags/${tag}:$path")
    if ($null -eq $l) { return $null }
    $l -join "`n"
}

function ConvertFrom-JsonText([string] $text, [string] $what) {
    try { $o = $text | ConvertFrom-Json -DateKind String -Depth 64 -NoEnumerate } catch { Refuse "$what is not valid JSON" }
    if ($o -isnot [Management.Automation.PSCustomObject]) { Refuse "$what is not a JSON object" }
    $o
}

# ---------------------------------------------------------------------------------------------------------------
# Manifest and preflight
# ---------------------------------------------------------------------------------------------------------------

# Reads the manifest. Returns @{ Base; Members (Nucleus first, the Mod Manager, then the mods); VmCopy } with what the tags hold, and
# the problems found (each one "refused:" line). Problems that make further checks meaningless refuse at once.
# $root: the workspace checkout (main or a worktree; base-pack/ is read at the base tag there). $main: its main
# checkout, which mod repo paths and "{workspace}" resolve against (default $root).
function Read-Release([string] $manifestPath, [string] $root, [string] $main = $root) {
    if (-not (Test-Path -LiteralPath $manifestPath -PathType Leaf)) { Refuse "manifest not found: $manifestPath" }
    $m = ConvertFrom-JsonText (Get-Content -LiteralPath $manifestPath -Raw -Encoding utf8) "manifest $manifestPath"
    $problems = [Collections.Generic.List[string]]::new()
    if (-not (Has $m 'base') -or -not (Has $m.base 'tag') -or $m.base.tag -isnot [string]) { Refuse 'manifest: base.tag missing (e.g. { "base": { "tag": "v0.1.0" } })' }
    if (-not (Has $m 'nucleus') -or -not (Has $m.nucleus 'repo') -or -not (Has $m.nucleus 'tag')) { Refuse 'manifest: nucleus { repo, tag } missing' }
    if (-not (Has $m 'modManager') -or -not (Has $m.modManager 'repo') -or -not (Has $m.modManager 'tag')) { Refuse 'manifest: modManager { repo, tag } missing (the base pack carries the Mod Manager)' }
    $mods = if (Has $m 'mods') { @($m.mods) } else { @() }
    foreach ($e in $mods) { if (-not (Has $e 'repo') -or -not (Has $e 'tag')) { Refuse 'manifest: every mods entry needs repo and tag' } }
    foreach ($e in $mods) {
        if ("$($e.repo)".Replace('\', '/').TrimEnd('/') -ieq 'mods/mod-manager') { $problems.Add("manifest: $($e.repo) is listed under mods; the Mod Manager comes with the base pack: list it as modManager") }
    }

    # --- base pack (the workspace repo)
    $base = [ordered]@{ Key = 'base'; Kind = 'base'; Repo = $root; RepoRel = '.'; Tag = $m.base.tag; Commit = $null
                        NoInstallerExe = [bool]((Has $m.base 'noInstallerExe') -and $m.base.noInstallerExe -eq $true) }
    $base.Commit = Get-TagCommit $root $base.Tag
    if (-not $base.Commit) { $problems.Add("workspace: tag $($base.Tag) not found (base pack; tag the merged commit locally)") }
    else {
        $bj = Get-AtTag $root $base.Tag 'base-pack/base.json'
        if ($null -eq $bj) { $problems.Add("workspace: no base-pack/base.json at $($base.Tag)") }
        else {
            $b = ConvertFrom-JsonText $bj "base-pack/base.json at $($base.Tag)"
            $base.Version = $b.version
            $base.Game = $b.game
            # The pinned UE4SS files' SHA-256 (upstream bytes; base-pack.ps1 checks the zip against them).
            $base.Ue4ssHashes = @(if ((Has $b 'ue4ss') -and (Has $b.ue4ss 'files')) { $b.ue4ss.files.PSObject.Properties | ForEach-Object { "$($_.Value)".ToLowerInvariant() } })
            if ("v$($b.version)" -cne $base.Tag) { $problems.Add("workspace: base.json version $($b.version) at $($base.Tag) does not match the tag") }
        }
    }
    if ($base.Version) {
        $base.Files = [ordered]@{ "base-$($base.Version).zip" = 'zip' }
        if (-not $base.NoInstallerExe) { $base.Files["base-installer-$($base.Version)/$ExeName"] = 'exe' }
    }

    # --- Nucleus and the mods
    $members = [Collections.Generic.List[object]]::new()
    $entries = @(@{ E = $m.nucleus; Kind = 'nucleus' }, @{ E = $m.modManager; Kind = 'modmanager' }) + @($mods | ForEach-Object { @{ E = $_; Kind = 'mod' } })
    foreach ($x in $entries) {
        $e = $x.E
        $repo = FullPath (Join-Path $main $e.repo)
        $mem = [ordered]@{ Kind = $x.Kind; Repo = $repo; RepoRel = $e.repo; Tag = $e.tag; BuildArgs = @{} }
        if (Has $e 'buildArgs') {
            foreach ($p in $e.buildArgs.PSObject.Properties) {
                $mem.BuildArgs[$p.Name] = if ($p.Value -is [string]) { $p.Value.Replace('{workspace}', $main) } else { $p.Value }
            }
        }
        $members.Add($mem)
        if (-not (Test-Path -LiteralPath (Join-Path $repo '.git'))) { $problems.Add("$($e.repo): not a git repo at $repo"); continue }
        if ($e.tag -cnotmatch '^v(.+)\z' -or $Matches[1] -cnotmatch $SemverRx) { $problems.Add("$($e.repo): tag '$($e.tag)' is not v<semver>"); continue }
        $mem.Commit = Get-TagCommit $repo $e.tag
        if (-not $mem.Commit) { $problems.Add("$($e.repo): tag $($e.tag) not found locally"); continue }
        $mj = Get-AtTag $repo $e.tag 'mod.json'
        if ($null -eq $mj) { $problems.Add("$($e.repo): no mod.json at $($e.tag)"); continue }
        $mod = ConvertFrom-JsonText $mj "$($e.repo) mod.json at $($e.tag)"
        $nid = ConvertTo-ModId $(if (Has $mod 'id') { $mod.id } else { $null })
        if ($nid.Error) { $problems.Add("$($e.repo): mod.json id at $($e.tag): $($nid.Error)"); continue }
        $mem.Id = $nid.Id; $mem.Name = $mod.name; $mem.Version = $mod.version; $mem.Game = $mod.game
        $mem.DependsOn = if (Has $mod 'dependsOn') { @($mod.dependsOn) } else { @() }
        $mem.Floor = if ((Has $mod 'compat') -and (Has $mod.compat 'floor')) { $mod.compat.floor } else { $null }
        $mem.Key = $nid.Id
        $mem.Files = [ordered]@{ "$(Get-ModPart $nid.Id)-$($mod.version).zip" = 'zip' }
        if ("v$($mod.version)" -cne $e.tag) { $problems.Add("$($e.repo): mod.json version $($mod.version) at $($e.tag) does not match the tag") }
        if ($x.Kind -eq 'nucleus' -and $nid.Id -cne $CoreId) { $problems.Add("$($e.repo): mod.json id at $($e.tag) is '$($mod.id)', not $CoreId") }
        if ($x.Kind -eq 'modmanager' -and $nid.Id -cne $MmId) { $problems.Add("$($e.repo): mod.json id at $($e.tag) is '$($mod.id)', not $MmId") }
        if ($x.Kind -eq 'mod' -and $nid.Id -ceq $MmId) { $problems.Add("$($e.repo): the Mod Manager ($MmId) is listed under mods; it comes with the base pack: list it as modManager") }
        if ($base.Game -and -not ((Has $mod 'game') -and $mod.game.version -ceq $base.Game.version -and $mod.game.build -ceq $base.Game.build)) {
            $got = if (Has $mod 'game') { "$($mod.game.version) build $($mod.game.build)" } else { 'none' }
            $problems.Add("$($e.repo): game at $($e.tag) is $got, base.json at $($base.Tag) says $($base.Game.version) build $($base.Game.build)")
        }
    }
    $ids = @($members | Where-Object { $_.Id } | ForEach-Object { $_.Id })
    foreach ($d in $ids | Group-Object | Where-Object Count -gt 1) { $problems.Add("manifest: id $($d.Name) appears $($d.Count) times") }

    # --- dependsOn, with the rule each mod ships (deploy-lib.ps1 Test-VersionNeed at its tag)
    foreach ($mem in $members | Where-Object { $_.Id -and $_.DependsOn.Count }) {
        foreach ($dep in $mem.DependsOn) {
            $depId = (ConvertTo-ModId $dep.id).Id
            $target = if ($depId) { $members | Where-Object { $_.Id -ceq $depId } | Select-Object -First 1 } else { $null }
            if (-not $target) { $problems.Add("$($mem.RepoRel): depends on $($dep.id) $($dep.version), which is not in this release"); continue }
            if (-not $target.Version) { continue }   # its own problem is already listed
            $r = Test-Need $mem $members $target.Version $dep.version $target.Floor
            if ($r -cne 'ok') { $problems.Add("$($mem.RepoRel): dependsOn $($dep.id) $($dep.version) is not met by $($target.Id) $($target.Version) in this release ($r)") }
        }
    }
    @{ Base = [pscustomobject]$base; Members = @($members | ForEach-Object { [pscustomobject]$_ }); Problems = $problems.ToArray()
       VmCopy = if ((Has $m 'vm') -and (Has $m.vm 'copy')) { $m.vm.copy } else { $null } }
}

function Get-TagCommit([string] $repo, [string] $tag) {
    $c = Get-Git $repo @('rev-parse', '--verify', '--quiet', "refs/tags/$tag^{commit}")
    if ($c) { "$($c[0])".Trim() } else { $null }
}

# Runs Test-VersionNeed from the mod's own deploy-lib.ps1 at its tag (or, without one, the first release member's
# that has it), in a separate scope. Returns 'ok', a reason from Test-VersionNeed, or 'cannot check: ...'.
function Test-Need($mem, $members, [string] $have, [string] $need, $floor) {
    $libText = $null
    foreach ($c in @($mem) + @($members | Where-Object { $_ -ne $mem -and $_.Commit })) {
        $t = Get-AtTag $c.Repo $c.Tag 'deploy-lib.ps1'
        if ($t -and $t -match 'function Test-VersionNeed') { $libText = $t; break }
    }
    if (-not $libText) { return 'cannot check: no deploy-lib.ps1 with Test-VersionNeed in any release repo at its tag' }
    $tmp = Join-Path ([IO.Path]::GetTempPath()) "nn-deploy-lib-$([guid]::NewGuid().ToString('N')).ps1"
    try {
        [IO.File]::WriteAllText($tmp, $libText, [Text.UTF8Encoding]::new($false))
        try { & { param($lib, $v, $n, $f) . $lib; Test-VersionNeed -Version $v -Need $n -Floor $f } $tmp $have $need $floor }
        catch { "bad need: $($_.Exception.Message)" }
    } finally { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
}

# Names of running game or editor processes (the map kit's C:\nn-maps\kit\host-check.ps1's check).
function Get-BusyProcesses {
    if ($Tools.GameProcesses) { return @(& $Tools.GameProcesses) }
    @(Get-Process -ErrorAction SilentlyContinue | Where-Object { $_.ProcessName -like 'NuclearNightmare*' -or $_.ProcessName -like 'UnrealEditor*' } |
        ForEach-Object ProcessName | Sort-Object -Unique)
}

# ---------------------------------------------------------------------------------------------------------------
# Record and change detection
# ---------------------------------------------------------------------------------------------------------------

function Read-Record([string] $path) {
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return @{ schema = $RecordSchema; artifacts = @{}; vm = $null } }
    try { $r = Get-Content -LiteralPath $path -Raw -Encoding utf8 | ConvertFrom-Json -AsHashtable -Depth 64 }
    catch { Refuse "the release record is not valid JSON: $path (delete it to rebuild everything)" }
    if ($r -isnot [hashtable] -or $r.schema -ne $RecordSchema) { Refuse "the release record has an unknown schema: $path (delete it to rebuild everything)" }
    if (-not $r.artifacts) { $r.artifacts = @{} }
    $r
}

function Save-Record($record, [string] $path) {
    $null = New-Item -ItemType Directory -Force (Split-Path $path)
    $tmp = "$path.partial"
    Set-Content -LiteralPath $tmp -Value ($record | ConvertTo-Json -Depth 64) -Encoding utf8NoBOM
    Move-Item -LiteralPath $tmp -Destination $path -Force
}

# Decides build or reuse for one artifact. $inputs: extra inputs that must equal the recorded ones (base pack: the
# Nucleus and Mod Manager zips' SHA-256). Returns @{ Action = 'build'|'reuse'; Reason }.
function Get-Decision($art, $record, [string] $outDir, [hashtable] $inputs, [bool] $force) {
    if ($force) { return @{ Action = 'build'; Reason = '-Force' } }
    $rec = $record.artifacts[$art.Key]
    if (-not $rec) { return @{ Action = 'build'; Reason = 'not in the record' } }
    if ($rec.tag -cne $art.Tag -or $rec.commit -cne $art.Commit) {
        return @{ Action = 'build'; Reason = "tag commit $($art.Tag) $(Short $art.Commit) differs from the recorded $($rec.tag) $(Short $rec.commit)" }
    }
    foreach ($f in $art.Files.Keys) {
        $p = Join-Path $outDir $f
        if (-not (Test-Path -LiteralPath $p -PathType Leaf)) { return @{ Action = 'build'; Reason = "$f is missing" } }
        if (-not $rec.files -or -not $rec.files[$f]) { return @{ Action = 'build'; Reason = "$f is not in the record" } }
        if ((Sha256File $p) -cne $rec.files[$f]) { return @{ Action = 'build'; Reason = "$f differs from the recorded SHA-256" } }
    }
    foreach ($k in $inputs.Keys) {
        $was = if ($rec.inputs) { $rec.inputs[$k] } else { $null }
        if ("$was" -cne "$($inputs[$k])") { return @{ Action = 'build'; Reason = "input $k changed" } }
    }
    @{ Action = 'reuse'; Reason = 'matches the record' }
}

function Short([string] $c) { if ($c -and $c.Length -gt 7) { $c.Substring(0, 7) } else { "$c" } }

# ---------------------------------------------------------------------------------------------------------------
# Building
# ---------------------------------------------------------------------------------------------------------------

# A PowerShell literal for a string, number or $true (release.ps1 -BuildArgs accepts only those).
function ConvertTo-PsLiteral($v) {
    if ($v -is [bool]) { return $(if ($v) { '$true' } else { '$false' }) }
    if ($v -is [string]) { return "'" + $v.Replace("'", "''") + "'" }
    [string]::Format([Globalization.CultureInfo]::InvariantCulture, '{0}', $v)
}

# Runs a release script in a child pwsh: -Command "& '<script>' -Name value ...; exit $LASTEXITCODE" (a hashtable
# argument survives as a literal, and nothing is split on commas as -File would). Streams every line (stdout and
# stderr) to the console and to $log. Returns @{ Code; Out (stdout lines); Tail (last lines) }.
function Invoke-ReleaseScript([string] $script, [System.Collections.Specialized.OrderedDictionary] $argMap, [string] $log) {
    $parts = foreach ($k in $argMap.Keys) {
        $v = $argMap[$k]
        if ($v -is [switch] -or ($v -is [bool] -and $v)) { "-$k"; continue }
        if ($v -is [hashtable]) {
            $pairs = foreach ($hk in $v.Keys | Sort-Object) { "'$($hk.Replace("'", "''"))' = $(ConvertTo-PsLiteral $v[$hk])" }
            "-$k @{ $($pairs -join '; ') }"; continue
        }
        "-$k $(ConvertTo-PsLiteral $v)"
    }
    $cmd = "& $(ConvertTo-PsLiteral $script) $($parts -join ' '); exit `$LASTEXITCODE"
    $pwsh = if ($Tools.Pwsh) { $Tools.Pwsh } else { (Get-Process -Id $PID).Path }
    $null = New-Item -ItemType Directory -Force (Split-Path $log)
    $w = [IO.StreamWriter]::new($log, $false, [Text.UTF8Encoding]::new($false))
    $out = [Collections.Generic.List[string]]::new()
    $tail = [Collections.Generic.Queue[string]]::new()
    try {
        $w.WriteLine("command: $cmd")
        & $pwsh -NoProfile -NonInteractive -Command $cmd 2>&1 | ForEach-Object {
            $line = "$_"
            if ($_ -is [string]) { $out.Add($line) }
            $w.WriteLine($line)
            Say "  | $line"
            $tail.Enqueue($line); if ($tail.Count -gt 15) { $null = $tail.Dequeue() }
        }
        $code = $LASTEXITCODE
        $w.WriteLine("exit: $code")
    } finally { $w.Dispose() }
    @{ Code = $code; Out = $out.ToArray(); Tail = $tail.ToArray() }
}

function Get-OutValue([string[]] $lines, [string] $key) {
    $l = $lines | Where-Object { $_.StartsWith("${key}: ", [StringComparison]::Ordinal) } | Select-Object -Last 1
    if ($l) { $l.Substring($key.Length + 2).Trim() } else { $null }
}

# ---------------------------------------------------------------------------------------------------------------
# Adopting existing outputs
# ---------------------------------------------------------------------------------------------------------------

function Read-ZipEntries([string] $path) {
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $files = [ordered]@{}
    $z = [IO.Compression.ZipFile]::OpenRead($path)
    try {
        foreach ($e in $z.Entries) {
            if ($e.FullName.EndsWith('/')) { continue }
            $s = $e.Open(); try { $ms = [IO.MemoryStream]::new(); $s.CopyTo($ms) } finally { $s.Dispose() }
            $files[$e.FullName] = @{ Bytes = $ms.ToArray(); Time = $e.LastWriteTime.DateTime }
        }
    } finally { $z.Dispose() }
    $files
}

# Both build scripts set every zip entry's time to the tag commit's committer time (UTC clock time, DOS 2 s steps).
function Test-ZipTimes($entries, [string] $repo, [string] $commit) {
    $ct = [long]"$((Get-Git $repo @('log', '-1', '--format=%ct', $commit))[0])".Trim()
    $want = [DateTimeOffset]::FromUnixTimeSeconds($ct).DateTime
    foreach ($n in $entries.Keys) {
        $d = ($want - $entries[$n].Time).TotalSeconds
        if ($d -lt 0 -or $d -ge 2.001) { return "entry $n has time $($entries[$n].Time.ToString('s')), the tag commit $($want.ToString('s'))" }
    }
    $null
}

function Test-Adoptable($art, [string] $outDir, $release) {
    foreach ($f in $art.Files.Keys) { if (-not (Test-Path -LiteralPath (Join-Path $outDir $f) -PathType Leaf)) { return "$f is missing" } }
    $zipName = @($art.Files.Keys | Where-Object { $art.Files[$_] -eq 'zip' })[0]
    $entries = Read-ZipEntries (Join-Path $outDir $zipName)
    $why = Test-ZipTimes $entries $art.Repo $art.Commit
    if ($why) { return "$zipName was not built from $($art.Tag): $why" }
    if ($art.Kind -ne 'base') {
        $mj = @($entries.Keys | Where-Object { $_ -like "*/Mods/$($art.Name)/mod.json" })
        if ($mj.Count -ne 1) { return "$zipName has no Mods/$($art.Name)/mod.json" }
        $inZip = ConvertFrom-JsonText ([Text.Encoding]::UTF8.GetString($entries[$mj[0]].Bytes).TrimStart([char]0xFEFF)) "$zipName mod.json"
        $atTag = ConvertFrom-JsonText (Get-AtTag $art.Repo $art.Tag 'mod.json') "mod.json at $($art.Tag)"
        if (($inZip | ConvertTo-Json -Depth 32 -Compress) -cne ($atTag | ConvertTo-Json -Depth 32 -Compress)) { return "$zipName mod.json differs from mod.json at $($art.Tag)" }
        return $null
    }
    foreach ($kind in 'nucleus', 'modmanager') {
        $mem = $release.Members | Where-Object Kind -eq $kind
        $label = if ($kind -eq 'nucleus') { 'Nucleus' } else { 'Mod Manager' }
        $memEntries = Read-ZipEntries (Join-Path $outDir @($mem.Files.Keys)[0])
        foreach ($n in $memEntries.Keys) {
            if (-not $entries.Contains($n)) { return "$zipName lacks the $label zip's $n" }
            if ([Convert]::ToHexString($entries[$n].Bytes) -cne [Convert]::ToHexString($memEntries[$n].Bytes)) { return "$zipName $n differs from the $label zip's" }
        }
    }
    if (-not $entries.Contains('README.txt')) { return "$zipName has no README.txt" }
    # The exe carries the base zip (story 17): its resource must be the zip's bytes.
    $zipSha = Sha256File (Join-Path $outDir $zipName)
    foreach ($f in $art.Files.Keys | Where-Object { $art.Files[$_] -eq 'exe' }) {
        $got = Get-ExeResourceSha (Join-Path $outDir $f) $zipName
        if ($got -cne $zipSha) { return "$f does not carry $zipName byte for byte (embedded: $(if ($got) { $got } else { 'none' }))" }
    }
    $null
}

# The SHA-256 of an exe's embedded resource (Install-NNMods.exe carries base-<version>.zip), or $null.
function Get-ExeResourceSha([string] $exe, [string] $name) {
    if ($Tools.ExeResourceSha) { return (& $Tools.ExeResourceSha $exe $name) }
    try {
        $asm = [Reflection.Assembly]::Load([IO.File]::ReadAllBytes($exe))
        $s = $asm.GetManifestResourceStream($name)
        if (-not $s) { return $null }
        try { $ms = [IO.MemoryStream]::new(); $s.CopyTo($ms) } finally { $s.Dispose() }
        [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($ms.ToArray())).ToLowerInvariant()
    } catch { $null }
}

# ---------------------------------------------------------------------------------------------------------------
# Checks
# ---------------------------------------------------------------------------------------------------------------

# The personal strings no handed-out file may contain.
function Get-PersonalPatterns([string] $root) {
    if ($Tools.Patterns) { return @(& $Tools.Patterns) }
    $p = [Collections.Generic.List[string]]::new()
    $p.Add($env:USERNAME); $p.Add('C:\Users'); $p.Add('gmail')
    $email = Get-Git $root @('config', 'user.email'); if ($email) { $p.Add("$($email[0])".Trim()) }
    $name = Get-Git $root @('config', 'user.name')
    if ($name) {
        $n = "$($name[0])".Trim(); $p.Add($n)
        $family = ($n -split '\s+')[-1]; if ($family.Length -ge 4) { $p.Add($family) }
    }
    @($p | Where-Object { $_ -and $_.Length -ge 3 } | Select-Object -Unique)
}

# Searches bytes for each pattern as single-byte text (ASCII/UTF-8) and as UTF-16LE, ignoring ASCII case.
# Returns the hits as "<pattern> (<encoding>)".
function Find-InBytes([byte[]] $bytes, [string[]] $patterns) {
    $latin = [Text.Encoding]::Latin1
    $hay = $latin.GetString($bytes)
    foreach ($pat in $patterns) {
        if ($hay.IndexOf($pat, [StringComparison]::OrdinalIgnoreCase) -ge 0) { "$pat (bytes)" }
        $u16 = $latin.GetString([Text.Encoding]::Unicode.GetBytes($pat))
        if ($hay.IndexOf($u16, [StringComparison]::OrdinalIgnoreCase) -ge 0) { "$pat (UTF-16)" }
    }
}

# Scans every file inside each zip (and the entry names), and every other file whole. Returns "<file>: <hit>" lines.
# A zip entry whose SHA-256 is in $pinned (the pinned UE4SS files recorded in base.json: upstream bytes, which hold
# the upstream CI's C:\Users\runneradmin\ build paths) is not searched for the patterns in $pinnedSkip; every
# other pattern still applies to it.
function Find-PersonalInfo([string[]] $paths, [string[]] $patterns, [string[]] $pinned = @(), [string[]] $pinnedSkip = @('C:\Users')) {
    $pinnedSet = [Collections.Generic.HashSet[string]]::new([string[]]@($pinned), [StringComparer]::OrdinalIgnoreCase)
    $reduced = @($patterns | Where-Object { $_ -notin $pinnedSkip })
    foreach ($path in $paths) {
        $leaf = Split-Path $path -Leaf
        if ($path -like '*.zip') {
            foreach ($e in (Read-ZipEntries $path).GetEnumerator()) {
                $isPinned = $pinnedSet.Count -and $pinnedSet.Contains([Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([byte[]]$e.Value.Bytes)))
                foreach ($h in Find-InBytes $e.Value.Bytes $(if ($isPinned) { $reduced } else { $patterns })) { "$leaf!$($e.Key): $h" }
                foreach ($h in Find-InBytes ([Text.Encoding]::UTF8.GetBytes($e.Key)) $patterns) { "$leaf!$($e.Key) (entry name): $h" }
            }
        } else {
            foreach ($h in Find-InBytes ([IO.File]::ReadAllBytes($path)) $patterns) { "${leaf}: $h" }
        }
    }
}

# TESTERS.md must name each handed-out file, "Nucleus <version>", and no other <name>-<x.y.z>.zip. Returns warnings.
function Test-TestersSheet([string] $text, [string[]] $fileNames, [string] $nucleusVersion) {
    foreach ($f in $fileNames) { if (-not $text.Contains($f)) { "TESTERS.md does not mention $f" } }
    if (-not $text.Contains("Nucleus $nucleusVersion")) { "TESTERS.md does not mention Nucleus $nucleusVersion" }
    foreach ($m in [regex]::Matches($text, '[A-Za-z0-9][A-Za-z0-9._-]*-\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?\.zip') | ForEach-Object Value | Select-Object -Unique) {
        if ($m -cnotin $fileNames) { "TESTERS.md mentions $m, which is not in this release" }
    }
    $nm = [regex]::Matches($text, 'Nucleus v?(\d+\.\d+\.\d+)') | ForEach-Object { $_.Groups[1].Value } | Select-Object -Unique
    foreach ($v in $nm) { if ($v -cne $nucleusVersion) { "TESTERS.md mentions Nucleus $v, the release has $nucleusVersion" } }
}

# ---------------------------------------------------------------------------------------------------------------
# VM install check (soft-release.md section 4)
# ---------------------------------------------------------------------------------------------------------------

# $ctx: Root (the main checkout: dumps\ is there, where vm-log.ps1 writes), Copy, Files (ordered name -> host path), Hashes (name -> sha), BaseZip, ExeName (or $null), ModZips,
# BaseVersion, NucleusVersion, ModManagerVersion, ModNames, ModVersions, ModNeedsCore (dependsOn names Nucleus: READY required), GameBuild, Label. Returns @{ Ok; Lines; Log }.
function Invoke-VmInstallCheck($ctx) {
    $lines = [Collections.Generic.List[string]]::new()
    function Note([string] $l) { $lines.Add($l); Say "  vm: $l" }
    $vmDir = Join-Path $PSScriptRoot '..\vm'
    . (Join-Path $vmDir 'vm-common.ps1')
    $lock = Join-Path $ctx.Root 'dumps\vm.lock'
    $null = New-Item -ItemType Directory -Force (Split-Path $lock)
    try { $fs = [IO.File]::Open($lock, 'CreateNew', 'Write', 'None') }
    catch {
        $who = if (Test-Path $lock) { (Get-Content $lock -Raw -ErrorAction SilentlyContinue).Trim() } else { '?' }
        return @{ Ok = $false; Lines = @("the VM lock $lock is held ($who); wait until that job ends (older than 3 hours: report it, don't delete it)"); Log = $null }
    }
    $w = [IO.StreamWriter]::new($fs); $w.WriteLine("soft-release.ps1 pid $PID on $env:COMPUTERNAME since $((Get-Date).ToString('s'))"); $w.Dispose()
    $launched = $false; $session = $null; $log = $null; $ok = $false; $installedBy = $null
    $p = Get-NNBCopyPaths $ctx.Copy
    $cleanCheck = {
        param($root)
        $win64 = Join-Path $root 'NuclearNightmare\Binaries\Win64'
        $paks = Join-Path $root 'NuclearNightmare\Content\Paks'
        $prob = @()
        if (-not (Test-Path (Join-Path $win64 'NuclearNightmare-Win64-Shipping.exe'))) { $prob += 'no Shipping exe' }
        foreach ($n in 'dwmapi.dll', 'dwmapi.dll.off', 'ue4ss') { if (Test-Path (Join-Path $win64 $n)) { $prob += "Win64\$n exists" } }
        if (Test-Path (Join-Path $root 'nn-mods-install.json')) { $prob += 'nn-mods-install.json exists' }
        $other = @(Get-ChildItem $paks -Recurse -File -ErrorAction SilentlyContinue | Where-Object { $_.Name -ne 'NuclearNightmare-Windows.pak' -or $_.DirectoryName -ne $paks })
        if ($other) { $prob += "Content\Paks holds $($other.Count) other file(s), first $($other[0].FullName.Substring($paks.Length + 1))" }
        [pscustomobject]@{ Exists = (Test-Path $root); Problems = $prob }
    }
    try {
        if ((Get-VM -Name $NNB.VMName).State -ne 'Running') {
            $free = Get-HostAvailableMB
            if ($free -lt $StartFreeMB) { throw "starting $($NNB.VMName) needs $StartFreeMB MB available host memory (has $free MB)" }
        }
        & (Join-Path $vmDir 'vm-start.ps1')
        $session = New-NNBSession

        # The clean copy: reuse it, or make it as vm-copy.ps1 -NoUE4SS does.
        $st = Invoke-NNB -Session $session -ScriptBlock $cleanCheck -ArgumentList $p.Root
        if ($st.Exists -and $st.Problems.Count) { throw "the VM copy $($p.Root) is not clean ($($st.Problems -join '; ')); clean or delete it by hand" }
        if ($st.Exists) { Note "copy $($p.Root): clean, reused" }
        else {
            Invoke-NNB -Session $session -ArgumentList $NNB.GameDir, $p.Root, $NNB.SteamDir, $NNB.AppId, $ctx.GameBuild -ScriptBlock {
                param($src, $dst, $steam, $appid, $build)
                $ErrorActionPreference = 'Stop'
                $acf = Join-Path $steam "steamapps\appmanifest_$appid.acf"
                $t = Get-Content $acf -Raw
                $b = [regex]::Match($t, '"buildid"\s+"(\d+)"').Groups[1].Value
                $s = [regex]::Match($t, '"StateFlags"\s+"(\d+)"').Groups[1].Value
                if ($s -ne '4') { throw "the VM's Steam is updating the game (StateFlags $s)" }
                if ($b -ne $build) { throw "the VM's Steam has build $b, the release is for $build" }
                New-Item -ItemType Directory -Force (Split-Path $dst) | Out-Null
                & robocopy.exe $src $dst /E /NFL /NDL /NJH /NP | Out-Null
                if ($LASTEXITCODE -ge 8) { throw "robocopy failed with exit code $LASTEXITCODE" }
                $after = [regex]::Match((Get-Content $acf -Raw), '"buildid"\s+"(\d+)"').Groups[1].Value
                if ($after -ne $build) { throw "Steam changed the build during the copy ($build -> $after); delete $dst and retry" }
                Set-Content (Join-Path $dst 'NuclearNightmare\Binaries\Win64\steam_appid.txt') $appid -NoNewline
            }
            $null = Set-NNBGameFirewall -Session $session
            $st = Invoke-NNB -Session $session -ScriptBlock $cleanCheck -ArgumentList $p.Root
            if ($st.Problems.Count) { throw "the new VM copy $($p.Root) is not clean ($($st.Problems -join '; '))" }
            Note "copy $($p.Root): created from the VM's Steam install (build $($ctx.GameBuild))"
        }

        # Stage the tester files, then check them in the VM.
        $stage = "C:\Users\$(Get-NNBUser)\Downloads\nn-release-$($ctx.Label)"
        Invoke-NNB -Session $session -ArgumentList $stage -ScriptBlock { param($d) if (Test-Path $d) { Remove-Item $d -Recurse -Force }; New-Item -ItemType Directory $d | Out-Null }
        foreach ($n in $ctx.Files.Keys) { Copy-Item -LiteralPath $ctx.Files[$n] -Destination (Join-Path $stage (Split-Path $n -Leaf)) -ToSession $session }
        $got = Invoke-NNB -Session $session -ArgumentList $stage -ScriptBlock { param($d) Get-ChildItem $d -File | ForEach-Object { [pscustomobject]@{ Name = $_.Name; Sha = (Get-FileHash $_.FullName -Algorithm SHA256).Hash.ToLower() } } }
        foreach ($n in $ctx.Files.Keys) {
            $leaf = Split-Path $n -Leaf
            $g = $got | Where-Object Name -eq $leaf
            if (-not $g -or $g.Sha -ne $ctx.Hashes[$n]) { throw "staged $leaf in the VM has SHA-256 $($g.Sha), the build $($ctx.Hashes[$n])" }
        }
        Note "staged $($ctx.Files.Count) files in $stage; SHA-256 match"

        $installer = if ($ctx.ExeName) { Join-Path $stage $ctx.ExeName } else { $null }
        $runInstaller = {
            param($stage, $installer, $argv)
            Set-Location $stage
            if ($installer) { $o = & $installer @argv 2>&1 } else { $o = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $stage 'Install-NNMods.ps1') @argv 2>&1 }
            [pscustomobject]@{ Code = $LASTEXITCODE; Lines = @($o | ForEach-Object { "$_" }) }
        }
        if (-not $installer) {
            # No exe released: the script from the extracted pack.
            Invoke-NNB -Session $session -ArgumentList $stage, $ctx.BaseZip -ScriptBlock { param($d, $z) Expand-Archive (Join-Path $d $z) -DestinationPath $d -Force }
        }
        $installArgs = @('-GameDir', $p.Root, '-Pack', (Join-Path $stage $ctx.BaseZip))
        if ($ctx.ModZips.Count) { $installArgs += '-Mod', (($ctx.ModZips | ForEach-Object { Join-Path $stage $_ }) -join ',') }
        $readMods = { param($f) if (Test-Path $f) { @(Get-Content $f) } else { @() } }
        $modsTxt = Join-Path $p.ModsDir 'mods.txt'

        foreach ($pass in 1, 2) {
            $installedBy = @{ Stage = $stage; Installer = $installer }   # from here on, a failure uninstalls
            $r = Invoke-NNB -Session $session -ScriptBlock $runInstaller -ArgumentList $stage, $installer, $installArgs
            $last = @($r.Lines | Where-Object { $_.Trim() })[-1]
            if ($r.Code -ne 0 -or $last -notlike "done: base pack $($ctx.BaseVersion) installed in *") { throw "install $pass exited $($r.Code): $last" }
            if ($pass -eq 2 -and -not ($r.Lines | Where-Object { $_ -like "nucleus: kept $($ctx.NucleusVersion)*" })) { throw "the second install did not report 'nucleus: kept $($ctx.NucleusVersion)'" }
            if ($pass -eq 2 -and -not ($r.Lines | Where-Object { $_ -like "modmanager: kept $($ctx.ModManagerVersion)*" })) { throw "the second install did not report 'modmanager: kept $($ctx.ModManagerVersion)'" }
            $mt = @(Invoke-NNB -Session $session -ScriptBlock $readMods -ArgumentList $modsTxt)
            if ($mt[0] -cne 'Nucleus : 1') { throw "mods.txt's first line is '$($mt[0])', not 'Nucleus : 1' (install $pass)" }
            if ($mt[1] -cne 'ModManager : 1') { throw "mods.txt's second line is '$($mt[1])', not 'ModManager : 1' (install $pass)" }
            $kb = [array]::FindIndex([string[]]$mt, [Predicate[string]] { param($l) $l -match '^\s*Keybinds\s*:' })
            foreach ($n in @('Nucleus', 'ModManager') + @($ctx.ModNames)) {
                $at = @(for ($i = 0; $i -lt $mt.Count; $i++) { if ($mt[$i] -match ('^\s*' + [regex]::Escape($n) + '\s*:')) { $i } })
                if ($at.Count -ne 1) { throw "mods.txt has $($at.Count) lines for $n after install $pass" }
                if ($n -ne 'Nucleus' -and $n -ne 'ModManager' -and ($kb -lt 0 -or $at[0] -gt $kb)) { throw "mods.txt line for $n is not above Keybinds (install $pass)" }
            }
            Note "install ${pass}: exit 0, '$last'$(if ($pass -eq 2) { ", nucleus kept $($ctx.NucleusVersion), modmanager kept $($ctx.ModManagerVersion)" }), mods.txt ok"
        }

        # Main menu, then the log.
        & (Join-Path $vmDir 'vm-launch.ps1') -Copy $ctx.Copy
        $launched = $true
        # Each want: the label reported when missing, and the pattern. A mod whose dependsOn names Nucleus must log
        # READY (a "loaded" line can come before it connects, so it proves nothing); a mod without core may log
        # "loaded <version>" instead (WhistleMute; its check.ps1 looks for that line).
        $want = @(@{ Label = "[Nucleus] READY version=$($ctx.NucleusVersion) native=$($ctx.NucleusVersion)"; Rx = [regex]::Escape("[Nucleus] READY version=$($ctx.NucleusVersion) native=$($ctx.NucleusVersion)") },
            @{ Label = '[ModManager] READY'; Rx = '\[ModManager\] READY' })
        for ($i = 0; $i -lt $ctx.ModNames.Count; $i++) {
            $n = $ctx.ModNames[$i]; $v = @($ctx.ModVersions)[$i]
            if (@($ctx.ModNeedsCore)[$i]) { $want += @{ Label = "[$n] READY"; Rx = "\[$([regex]::Escape($n))\] READY" } }
            else { $want += @{ Label = "[$n] READY or loaded $v"; Rx = "\[$([regex]::Escape($n))\] (READY|loaded $([regex]::Escape([string]$v)) )" } }
        }
        $logFile = Join-Path $ctx.Root "dumps\$($ctx.Copy)\vm\UE4SS.log"
        $deadline = (Get-Date).AddSeconds(240)
        $missing = @($want | ForEach-Object Label)
        while ($true) {
            Start-Sleep 10
            try { $null = & (Join-Path $vmDir 'vm-log.ps1') -Copy $ctx.Copy 6>$null } catch { }
            $text = if (Test-Path $logFile) { Get-Content $logFile -Raw } else { '' }
            $missing = @($want | Where-Object { $text -notmatch $_.Rx } | ForEach-Object Label)
            if (-not $missing) { break }
            if ((Get-Date) -gt $deadline) { break }
        }
        Start-Sleep 20   # let the menu settle, so late errors show
        $null = & (Join-Path $vmDir 'vm-log.ps1') -Copy $ctx.Copy -Label "release-$($ctx.Label)-menu" 6>$null
        $log = Join-Path $ctx.Root "dumps\$($ctx.Copy)\vm\release-$($ctx.Label)-menu.UE4SS.log"
        $text = Get-Content $log -Raw
        $missing = @($want | Where-Object { $text -notmatch $_.Rx } | ForEach-Object Label)
        if ($missing) { throw "the log lacks $($missing -join ', ') ($log)" }
        $bad = @($text -split "`r?`n" | Where-Object { $_ -cmatch 'ERROR|FAIL' })
        if ($bad) { throw "the log has $($bad.Count) ERROR/FAIL line(s), first: $($bad[0].Trim()) ($log)" }
        foreach ($l in $text -split "`r?`n" | Where-Object { $_ -match '\] (READY|loaded \d)' }) { Note "log: $($l.Trim())" }
        & (Join-Path $vmDir 'vm-stop.ps1')
        $launched = $false
        # vm-stop returns before the process is gone; the uninstaller refuses while it runs.
        $exitBy = (Get-Date).AddSeconds(60)
        while ((Get-NNBGameProcess $session) -and (Get-Date) -lt $exitBy) { Start-Sleep 2 }

        $r = Invoke-NNB -Session $session -ScriptBlock $runInstaller -ArgumentList $stage, $installer, @('-GameDir', $p.Root, '-Uninstall')
        $last = @($r.Lines | Where-Object { $_.Trim() })[-1]
        if ($r.Code -ne 0 -or $last -notlike 'done: uninstalled from *') { throw "uninstall exited $($r.Code): $last" }
        $st = Invoke-NNB -Session $session -ScriptBlock $cleanCheck -ArgumentList $p.Root
        if ($st.Problems.Count) { throw "the VM copy is not clean after -Uninstall: $($st.Problems -join '; ')" }
        $installedBy = $null
        Note "uninstall: '$last'; copy clean again"
        $ok = $true
    } catch {
        Note "FAILED: $($_.Exception.Message)"
    } finally {
        if ($launched) { try { & (Join-Path $vmDir 'vm-stop.ps1') } catch { Note "vm-stop failed: $($_.Exception.Message)" } }
        if ($installedBy -and $session) {
            # A failure after installing: uninstall (only what the installer recorded), so the next check finds a clean copy.
            try {
                $r = Invoke-NNB -Session $session -ScriptBlock $runInstaller -ArgumentList $installedBy.Stage, $installedBy.Installer, @('-GameDir', $p.Root, '-Uninstall')
                Note "cleanup uninstall: exit $($r.Code), '$(@($r.Lines | Where-Object { $_.Trim() })[-1])'"
            } catch { Note "cleanup uninstall failed: $($_.Exception.Message)" }
        }
        if ($session) { Remove-PSSession $session -ErrorAction SilentlyContinue }
        Remove-Item -LiteralPath $lock -Force -ErrorAction SilentlyContinue
        try { & (Join-Path $vmDir 'vm-shutdown.ps1') } catch { Note "vm-shutdown failed: $($_.Exception.Message)" }
    }
    @{ Ok = $ok; Lines = $lines.ToArray(); Log = $log }
}

# Loaded by the tests with ". soft-release.ps1": functions only.
if ($MyInvocation.InvocationName -eq '.') { return }

# ===============================================================================================================
# Main
# ===============================================================================================================
$clock = [Diagnostics.Stopwatch]::StartNew()
$phases = [ordered]@{}
$phaseClock = [Diagnostics.Stopwatch]::StartNew()
function End-Phase([string] $name) { $phases[$name] = $phaseClock.Elapsed; $phaseClock.Restart() }
$summary = [Collections.Generic.List[string]]::new()
$exitCode = 1
try {
    # The workspace: -Workspace, else the checkout holding this script (the main checkout or a worktree of it).
    # Mod repos, dumps\ (VM lock and logs) and the default -OutDir are always the main checkout's.
    $root = if ($Workspace) { FullPath $Workspace } else { Get-Checkout $PSScriptRoot }
    $main = Get-MainCheckout $root
    if (-not $Manifest) { $Manifest = Join-Path $PSScriptRoot 'release.json' }
    $Manifest = FullPath $Manifest
    $OutDir = if ($OutDir) { FullPath $OutDir } else { Join-Path $main 'build\release' }
    $recordPath = Join-Path $OutDir 'release-record.json'
    $releaseScript = if ($Tools.ReleaseScript) { $Tools.ReleaseScript } else { Join-Path $PSScriptRoot 'release.ps1' }
    $basePackScript = if ($Tools.BasePackScript) { $Tools.BasePackScript } else { Join-Path $PSScriptRoot 'base-pack.ps1' }
    if ($VmCheck -and $SkipVm) { Refuse '-VmCheck and -SkipVm together' }
    if ($Adopt -and ($Plan -or $Force)) { Refuse '-Adopt cannot be combined with -WhatIf or -Force' }
    Say "soft-release: $(if ($Plan) { 'plan (-WhatIf): nothing is built, copied or written' } elseif ($Adopt) { 'adopt existing outputs into the record' } else { 'release' })"
    Say "manifest: $Manifest"
    if ($main -ne $root) { Say "workspace: $root (a worktree: mod repos, dumps and build\release are the main checkout's, $main)" }
    Say "out: $OutDir"

    # --- 1. preflight --------------------------------------------------------------------------------------------
    $problems = [Collections.Generic.List[string]]::new()
    $busy = Get-BusyProcesses
    if ($busy) {
        if ($Plan) { Say "note: $($busy -join ', ') running; a real run would refuse" }
        else { $problems.Add("$($busy -join ', ') running; close the game and the editor first (they are never closed for you)") }
    }
    $release = Read-Release $Manifest $root $main
    foreach ($p in $release.Problems) { $problems.Add($p) }
    $base = $release.Base
    $members = $release.Members
    $record = Read-Record $recordPath

    # Decisions (also needed for the clean-tree check: only repos that are rebuilt must be clean).
    $decisions = [ordered]@{}
    if (-not $problems.Count) {
        foreach ($mem in $members) { $decisions[$mem.Key] = Get-Decision $mem $record $OutDir @{} ([bool]$Force) }
        $nuc = $members | Where-Object Kind -eq 'nucleus'
        $mmm = $members | Where-Object Kind -eq 'modmanager'
        $nucZip = Join-Path $OutDir @($nuc.Files.Keys)[0]
        $mmZip = Join-Path $OutDir @($mmm.Files.Keys)[0]
        # The base pack carries the Nucleus and Mod Manager zips: a rebuild of either may change it, so decide on the
        # recorded ones.
        $nucSha = if ($decisions[$nuc.Key].Action -eq 'reuse') { Sha256File $nucZip } else { $null }
        $mmSha = if ($decisions[$mmm.Key].Action -eq 'reuse') { Sha256File $mmZip } else { $null }
        $bd = Get-Decision $base $record $OutDir @{ nucleusZip = $nucSha; modManagerZip = $mmSha } ([bool]$Force)
        if ($bd.Action -eq 'build' -and $bd.Reason -eq 'input nucleusZip changed' -and $null -eq $nucSha) { $bd.Reason = 'Nucleus is rebuilt' }
        if ($bd.Action -eq 'build' -and $bd.Reason -eq 'input modManagerZip changed' -and $null -eq $mmSha) { $bd.Reason = 'the Mod Manager is rebuilt' }
        $decisions[$base.Key] = $bd
        if (-not $Adopt) {
            foreach ($mem in $members | Where-Object { $decisions[$_.Key].Action -eq 'build' }) {
                $dirty = Get-Git $mem.Repo @('status', '--porcelain', '--untracked-files=normal')
                if ($null -eq $dirty) { $problems.Add("$($mem.RepoRel): git status failed") }
                elseif ($dirty.Count) { $problems.Add("$($mem.RepoRel): working tree is dirty ($($dirty.Count) entries, first: $("$($dirty[0])".Trim())); release.ps1 needs it clean") }
            }
        }
    }
    if ($problems.Count) {
        foreach ($p in $problems) { "refused: $p" }
        exit 1
    }
    $nucleus = $members | Where-Object Kind -eq 'nucleus'
    $modManager = $members | Where-Object Kind -eq 'modmanager'
    $mods = @($members | Where-Object Kind -eq 'mod')
    Say ("preflight: ok (no game or editor running; tags {0}; game {1} build {2}; dependsOn met)" -f
        ((@($base) + @($members) | ForEach-Object { "$(if ($_.Kind -eq 'base') { 'base' } else { $_.Id }) $($_.Tag) $(Short $_.Commit)" }) -join ', '),
        $base.Game.version, $base.Game.build)
    End-Phase 'preflight'

    # --- adopt ---------------------------------------------------------------------------------------------------
    if ($Adopt) {
        $fails = @()
        $newRecord = @{ schema = $RecordSchema; released = (NowUtc); adopted = $true; artifacts = @{}; vm = $null }
        foreach ($art in @($members) + @($base)) {
            $why = Test-Adoptable $art $OutDir $release
            if ($why) { $fails += "refused: $($art.Key): $why"; continue }
            $files = @{}; foreach ($f in $art.Files.Keys) { $files[$f] = Sha256File (Join-Path $OutDir $f) }
            $inputs = if ($art.Kind -eq 'base') { @{ nucleusZip = (Sha256File (Join-Path $OutDir @($nucleus.Files.Keys)[0])); modManagerZip = (Sha256File (Join-Path $OutDir @($modManager.Files.Keys)[0])) } } else { @{} }
            $newRecord.artifacts[$art.Key] = @{ kind = $art.Kind; repo = $art.RepoRel; tag = $art.Tag; commit = $art.Commit; version = $(if ($art.Version) { $art.Version } else { $base.Version }); files = $files; inputs = $inputs; built = 'adopted' }
            Say "adopt: $($art.Key) $($art.Tag) $(Short $art.Commit): $(($files.Keys | ForEach-Object { "$_ $($files[$_])" }) -join ', ')"
        }
        if ($fails) { $fails; exit 1 }
        $vmFiles = @{}; foreach ($f in $base.Files.Keys) { $vmFiles[$f] = $newRecord.artifacts[$base.Key].files[$f] }
        $newRecord.vm = @{ result = 'pass'; date = (NowUtc); adopted = $true; files = $vmFiles }
        Save-Record $newRecord $recordPath
        Say "adopt: wrote $recordPath (VM check recorded as passed for the base zip and exe: adopted, not run)"
        exit 0
    }

    # --- plan ----------------------------------------------------------------------------------------------------
    $vmReason = $null
    $handBase = @($base.Files.Keys)
    function Get-VmNeed([hashtable] $current) {
        if ($VmCheck) { return '-VmCheck' }
        if (-not $record.vm -or $record.vm.result -ne 'pass') { return 'no passing VM check in the record' }
        foreach ($f in $handBase) {
            $was = if ($record.vm.files) { $record.vm.files[$f] } else { $null }
            if ($null -eq $current[$f]) { return "$f is rebuilt (runs only if its bytes change)" }
            if ($was -cne $current[$f]) { return "$f differs from the last VM-checked one" }
        }
        $null
    }
    if ($Plan) {
        Say ''
        Say 'plan:'
        foreach ($art in @($members) + @($base)) {
            $d = $decisions[$art.Key]
            $v = if ($art.Kind -eq 'base') { $base.Version } else { $art.Version }
            Say ("  {0,-10} {1,-8} {2,-14} {3} {4,-7}  {5}: {6}" -f $art.Key, $v, $art.RepoRel, $art.Tag, (Short $art.Commit), $(if ($d.Action -eq 'build') { 'REBUILD' } else { 'reuse' }), $d.Reason)
        }
        $cur = @{}; foreach ($f in $handBase) { $pth = Join-Path $OutDir $f; $cur[$f] = if ($decisions[$base.Key].Action -eq 'reuse' -and (Test-Path -LiteralPath $pth)) { Sha256File $pth } else { $null } }
        $vmReason = Get-VmNeed $cur
        Say "  checks     package lines, personal-info scan, TESTERS.md copy and check: would run"
        if ($vmReason -and $SkipVm) { Say "  vm         skipped (-SkipVm), though needed: $vmReason" }
        elseif ($vmReason) { Say "  vm         would run in $(if ($release.VmCopy) { $release.VmCopy } else { '(manifest vm.copy missing)' }): $vmReason" }
        else { Say "  vm         not needed: the base zip and exe match the last VM check ($($record.vm.date)$(if ($record.vm.adopted) { ', adopted' }))" }
        $rebuild = @($decisions.Keys | Where-Object { $decisions[$_].Action -eq 'build' })
        Say ''
        Say $(if ($rebuild) { "plan: would rebuild $($rebuild -join ', ')" } else { 'plan: everything is already built and matches the record' })
        exit 0
    }

    # --- 2. build ------------------------------------------------------------------------------------------------
    $results = [ordered]@{}
    $logDir = Join-Path $OutDir 'logs'
    function Save-Artifact($art, [hashtable] $inputs, [string] $built) {
        $files = @{}; foreach ($f in $art.Files.Keys) { $files[$f] = Sha256File (Join-Path $OutDir $f) }
        $record.artifacts[$art.Key] = @{ kind = $art.Kind; repo = $art.RepoRel; tag = $art.Tag; commit = $art.Commit
                                         version = $(if ($art.Kind -eq 'base') { $base.Version } else { $art.Version }); files = $files; inputs = $inputs; built = $built }
        $record.released = NowUtc
        Save-Record $record $recordPath
        $files
    }
    function Stop-Failed([string] $what, $r, [string] $log) {
        "refused: $what failed with exit code $($r.Code); last lines:"
        foreach ($l in $r.Tail) { "  $l" }
        "log: $log"
        exit 1
    }
    foreach ($mem in $members) {
        $d = $decisions[$mem.Key]
        if ($d.Action -eq 'build') {
            Say "build: $($mem.Key) $($mem.Version) from $($mem.RepoRel) $($mem.Tag) ($($d.Reason))"
            $argMap = [ordered]@{ Repo = $mem.Repo; Tag = $mem.Tag; OutDir = $OutDir }
            if ($mem.BuildArgs.Count) { $argMap.BuildArgs = $mem.BuildArgs }
            $log = Join-Path $logDir "$($mem.Key).log"
            $r = Invoke-ReleaseScript $releaseScript $argMap $log
            if ($r.Code -ne 0) { Stop-Failed "release.ps1 for $($mem.Key)" $r $log }
            $zip = @($mem.Files.Keys)[0]
            $printed = Get-OutValue $r.Out 'sha256'
            if (-not (Test-Path -LiteralPath (Join-Path $OutDir $zip))) { "refused: release.ps1 for $($mem.Key) exited 0 but $zip is missing (log: $log)"; exit 1 }
            $actual = Sha256File (Join-Path $OutDir $zip)
            if ($printed -cne $actual) { "refused: release.ps1 printed sha256 $printed for $zip, the file has $actual (log: $log)"; exit 1 }
            $files = Save-Artifact $mem @{} (NowUtc)
            $results[$mem.Key] = @{ Action = 'rebuilt'; Files = $files; Notes = @("release: $(Get-OutValue $r.Out 'release')"); Log = $log }
        } else {
            $files = @{}; foreach ($f in $mem.Files.Keys) { $files[$f] = $record.artifacts[$mem.Key].files[$f] }
            $results[$mem.Key] = @{ Action = 'reused'; Files = $files; Notes = @(); Log = $null }
        }
    }
    $nucZipName = @($nucleus.Files.Keys)[0]
    $nucSha = $results[$nucleus.Key].Files[$nucZipName]
    $mmZipName = @($modManager.Files.Keys)[0]
    $mmSha = $results[$modManager.Key].Files[$mmZipName]
    $baseInputs = @{ nucleusZip = $nucSha; modManagerZip = $mmSha }
    $bd = Get-Decision $base $record $OutDir $baseInputs ([bool]$Force)
    if ($bd.Action -eq 'build') {
        Say "build: base pack $($base.Version) from $($base.Tag) with $nucZipName and $mmZipName ($($bd.Reason))"
        $argMap = [ordered]@{ Tag = $base.Tag; NucleusZip = (Join-Path $OutDir $nucZipName); ModManagerZip = (Join-Path $OutDir $mmZipName); Repo = $root; OutDir = $OutDir }
        if ($base.NoInstallerExe) { $argMap.NoInstallerExe = $true }
        $log = Join-Path $logDir 'base.log'
        $r = Invoke-ReleaseScript $basePackScript $argMap $log
        if ($r.Code -ne 0) { Stop-Failed 'base-pack.ps1' $r $log }
        # Two contains: lines, Nucleus then the Mod Manager.
        $contains = @($r.Out | Where-Object { $_.StartsWith('contains: ', [StringComparison]::Ordinal) } | ForEach-Object { $_.Substring(10).Trim() })
        $wantContains = @("$CoreId $($nucleus.Version)", "$MmId $($modManager.Version)")
        if (($contains -join ' | ') -cne ($wantContains -join ' | ')) { "refused: base-pack.ps1 says 'contains: $($contains -join "', 'contains: ")', the release has $($wantContains -join ', ') (log: $log)"; exit 1 }
        $notes = @($contains | ForEach-Object { "contains: $_" })
        foreach ($f in $base.Files.Keys) {
            $pth = Join-Path $OutDir $f
            if (-not (Test-Path -LiteralPath $pth)) { "refused: base-pack.ps1 exited 0 but $f is missing (log: $log)"; exit 1 }
            $key = if ($base.Files[$f] -eq 'exe') { 'installer-sha256' } else { 'sha256' }
            if ((Get-OutValue $r.Out $key) -cne (Sha256File $pth)) { "refused: base-pack.ps1 printed $key $(Get-OutValue $r.Out $key) for $f, the file has $(Sha256File $pth) (log: $log)"; exit 1 }
        }
        if (-not $base.NoInstallerExe) {
            $def = Get-OutValue $r.Out 'defender'
            if ($def -notlike 'no threats found*') { "refused: base-pack.ps1's defender line is '$def' (log: $log)"; exit 1 }
            $notes += "defender: $def"
        }
        $files = Save-Artifact $base @{ nucleusZip = $nucSha; modManagerZip = $mmSha } (NowUtc)
        $results[$base.Key] = @{ Action = 'rebuilt'; Files = $files; Notes = $notes; Log = $log }
    } else {
        $files = @{}; foreach ($f in $base.Files.Keys) { $files[$f] = $record.artifacts[$base.Key].files[$f] }
        $results[$base.Key] = @{ Action = 'reused'; Files = $files; Notes = @(); Log = $null }
    }
    End-Phase 'build'

    # --- 3. checks -----------------------------------------------------------------------------------------------
    $failures = [Collections.Generic.List[string]]::new()
    $warnings = [Collections.Generic.List[string]]::new()
    $checks = [Collections.Generic.List[string]]::new()
    foreach ($k in $results.Keys) {
        foreach ($f in $results[$k].Files.Keys) {
            $now = Sha256File (Join-Path $OutDir $f)
            if ($now -cne $results[$k].Files[$f]) { $failures.Add("$f changed after its build (SHA-256 $now, recorded $($results[$k].Files[$f]))") }
        }
    }
    $testersSrc = Join-Path $root 'tools\release\TESTERS.md'
    $testers = Join-Path $OutDir 'TESTERS.md'
    if (-not (Test-Path -LiteralPath $testersSrc)) { $failures.Add("TESTERS.md not found: $testersSrc") }
    else { Copy-Item -LiteralPath $testersSrc -Destination $testers -Force }
    $handOut = [ordered]@{}
    foreach ($f in $base.Files.Keys) { $handOut[$f] = $results[$base.Key].Files[$f] }
    foreach ($m in $mods) { foreach ($f in $m.Files.Keys) { $handOut[$f] = $results[$m.Key].Files[$f] } }
    $scanPaths = @($results.Keys | ForEach-Object { $k = $_; $results[$k].Files.Keys | ForEach-Object { Join-Path $OutDir $_ } })
    if (Test-Path -LiteralPath $testers) { $scanPaths += $testers }
    $patterns = Get-PersonalPatterns $root
    $hits = @(Find-PersonalInfo $scanPaths $patterns $base.Ue4ssHashes)
    foreach ($h in $hits) { $failures.Add("personal info: $h") }
    $checks.Add("personal-info scan: $(if ($hits) { "$($hits.Count) hit(s)" } else { 'no hits' }) in $($scanPaths.Count) files and every file inside the zips ($($patterns.Count) patterns, bytes and UTF-16; the pinned UE4SS files, by base.json hash, not for C:\Users)")
    if (Test-Path -LiteralPath $testers) {
        $names = @($handOut.Keys | ForEach-Object { Split-Path $_ -Leaf })
        $tw = @(Test-TestersSheet (Get-Content -LiteralPath $testers -Raw) $names $nucleus.Version)
        foreach ($w in $tw) { $warnings.Add($w) }
        $checks.Add("TESTERS.md: copied to $testers; $(if ($tw) { "$($tw.Count) warning(s)" } else { "names every file and Nucleus $($nucleus.Version)" })")
    }
    End-Phase 'checks'

    # --- 4. VM install check -------------------------------------------------------------------------------------
    $vmResult = $null
    $cur = @{}; foreach ($f in $handBase) { $cur[$f] = $results[$base.Key].Files[$f] }
    $vmReason = Get-VmNeed $cur
    if ($failures.Count) { $vmLine = 'not run (checks failed)' }
    elseif (-not $vmReason) { $vmLine = "not needed: the base zip and exe match the last VM check ($($record.vm.date)$(if ($record.vm.adopted) { ', adopted' }))" }
    elseif ($SkipVm) { $vmLine = "skipped (-SkipVm), though needed: $vmReason"; $warnings.Add("VM check skipped: $vmReason") }
    elseif (-not $release.VmCopy) { $failures.Add('VM check needed but the manifest has no vm.copy'); $vmLine = 'not run (no vm.copy)' }
    else {
        Say "vm: install check in $($release.VmCopy) ($vmReason)"
        $files = [ordered]@{}
        foreach ($f in $handOut.Keys) { $files[$f] = Join-Path $OutDir $f }
        $ctx = @{
            Root = $main; Copy = $release.VmCopy; Files = $files; Hashes = $handOut; BaseZip = "base-$($base.Version).zip"
            ExeName = $(if ($base.NoInstallerExe) { $null } else { $ExeName }); ModZips = @($mods | ForEach-Object { @($_.Files.Keys)[0] })
            BaseVersion = $base.Version; NucleusVersion = $nucleus.Version; ModManagerVersion = $modManager.Version; ModNames = @($mods | ForEach-Object Name); ModVersions = @($mods | ForEach-Object Version)
            ModNeedsCore = @($mods | ForEach-Object { [bool]@($_.DependsOn | Where-Object { "$($_.id)".ToLowerInvariant() -ceq 'nuclearnightmare-community.nucleus' }).Count })
            GameBuild = $base.Game.build; Label = "$($base.Version)-$((Get-Date).ToString('yyyyMMdd-HHmmss'))"
        }
        $vmResult = if ($Tools.VmCheck) { & $Tools.VmCheck $ctx } else { Invoke-VmInstallCheck $ctx }
        if ($vmResult.Ok) {
            $vmFiles = @{}; foreach ($f in $handBase) { $vmFiles[$f] = $cur[$f] }
            $record.vm = @{ result = 'pass'; date = (NowUtc); copy = $release.VmCopy; files = $vmFiles; log = $vmResult.Log }
            Save-Record $record $recordPath
            $vmLine = "passed in $($release.VmCopy) ($vmReason)$(if ($vmResult.Log) { "; log $($vmResult.Log)" })"
        } else {
            $failures.Add("VM check failed: $(@($vmResult.Lines)[-1])")
            $vmLine = "FAILED ($vmReason)"
        }
    }
    End-Phase 'vm'

    # --- 5. summary ----------------------------------------------------------------------------------------------
    $summary.Add("soft release $(NowUtc): base $($base.Version) (Nucleus $($nucleus.Version), ModManager $($modManager.Version)), $(($mods | ForEach-Object { "$($_.Name) $($_.Version)" }) -join ', ')")
    $summary.Add("game $($base.Game.version) (build $($base.Game.build))")
    $summary.Add('')
    $summary.Add('artifacts:')
    foreach ($art in @($members) + @($base)) {
        $r = $results[$art.Key]
        foreach ($f in $art.Files.Keys) { $summary.Add(("  {0,-40} {1,-8} {2}" -f $f, $r.Action, $r.Files[$f])) }
        foreach ($n in $r.Notes) { $summary.Add("    $n") }
        if ($r.Log) { $summary.Add("    log: $($r.Log)") }
    }
    $summary.Add('')
    $summary.Add('checks:')
    $summary.Add('  release.ps1 / base-pack.ps1 package checks: ' + $(if ($results.Values | Where-Object { $_.Action -eq 'rebuilt' }) { 'passed for the rebuilt artifacts (exit 0, printed SHA-256 = file)' } else { 'nothing rebuilt; outputs equal the record' }))
    foreach ($c in $checks) { $summary.Add("  $c") }
    $summary.Add("  vm: $vmLine")
    if ($vmResult) { foreach ($l in $vmResult.Lines) { $summary.Add("    $l") } }
    foreach ($w in $warnings) { $summary.Add("  WARN: $w") }
    foreach ($f in $failures) { $summary.Add("  FAIL: $f") }
    $summary.Add('')
    $summary.Add("hand out (from $OutDir):")
    foreach ($f in $handOut.Keys) { $summary.Add(("  {0,-40} SHA-256 {1}" -f (Split-Path $f -Leaf), $handOut[$f])) }
    $summary.Add("  TESTERS.md")
    $summary.Add("  remind testers: $($base.Game.version) only, friends-only lobbies with other testers only, everyone on the same files")
    $summary.Add('')
    $total = $clock.Elapsed
    $summary.Add('time: ' + (($phases.Keys | ForEach-Object { '{0} {1:mm\:ss}' -f $_, $phases[$_] }) -join ', ') + (' (total {0:mm\:ss})' -f $total))
    $summary.Add($(if ($failures.Count) { "result: FAILED ($($failures.Count))" } else { "result: ok$(if ($warnings.Count) { " with $($warnings.Count) warning(s)" })" }))
    Say ''
    $summary
    Set-Content -LiteralPath (Join-Path $OutDir 'release-summary.txt') -Value $summary -Encoding utf8NoBOM
    $exitCode = if ($failures.Count) { 1 } else { 0 }
} catch [ReleaseRefusal] {
    "refused: $($_.Exception.Message)"
    $exitCode = 1
} catch {
    "refused: unexpected failure: $($_.Exception.Message) ($($_.InvocationInfo.PositionMessage -replace '\s+', ' '))"
    $exitCode = 1
}
exit $exitCode
