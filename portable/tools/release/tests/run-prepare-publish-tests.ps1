#Requires -Version 7.5
<#
.SYNOPSIS
  Offline tests of ../prepare.ps1 and ../publish.ps1: fixture repos, bare local "remotes", a fake gh, stub build
  scripts and a fake VM check.
.DESCRIPTION
  Builds, in a temp folder, a fixture workspace (base-pack/base.json, tools/release/release.json, TESTERS.md, tag
  v0.1.0), five fixture mod repos (Nucleus, Mod Manager, HUD Clock, Waypoints, Volume Memory) each with a CHANGELOG.md,
  a mod.json and a tag, with a bare local repo as origin (Volume Memory has none), a catalog repo with a signed empty
  index and its bare origin, throwaway minisign keys, a fake `gh` (a script keeping its state in a folder) and the
  stubs soft-release.ps1's tests use (release.ps1, base-pack.ps1 and the VM check; here they also write the
  .entry.json files). Nothing reaches GitHub, the real release key or the VM.
  prepare.ps1: nothing to release, the [Unreleased] refusal naming the repo, -WhatIf, bump minor and patch, nothing
  outward, the handoff and prepared.json, a rerun (no second bump), a failed VM check then -Resume, a tag already on
  the remote (the next version), the base pack's minor bump.
  publish.ps1: origin absent refused, a remote tag at another commit refused, -CreateRepos with a failing release
  (partial publish) and the rerun, an asset mismatch before the catalog, the stop for the signature, a bad
  signature refused, a good one verified, committed byte-exact, pushed, and the rerun skipping everything.
  Prints PASS/FAIL per step, exits 1 on any failure and deletes the temp folder.
.EXAMPLE
  pwsh -NoProfile -File tools/release/tests/run-prepare-publish-tests.ps1
.EXAMPLE
  pwsh -NoProfile -File tools/release/tests/run-prepare-publish-tests.ps1 -Show   # with each run's output
#>
param([switch] $Show, [string] $Minisign)
$ErrorActionPreference = 'Stop'
$releaseDir = Split-Path $PSScriptRoot
$prepare = Join-Path $releaseDir 'prepare.ps1'
$publish = Join-Path $releaseDir 'publish.ps1'
$indexTool = Join-Path $releaseDir 'index.ps1'
$pwshExe = (Get-Process -Id $PID).Path
if (-not $Minisign) {
    $cmd = Get-Command minisign -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $cmd) { throw 'minisign not found on PATH (winget install jedisct1.minisign); or pass -Minisign' }
    $Minisign = $cmd.Source
}
$tmp = Join-Path ([IO.Path]::GetTempPath()) "nn-prepub-$([guid]::NewGuid().ToString('N').Substring(0, 8))"
$null = New-Item -ItemType Directory $tmp
$script:failed = 0
$script:total = 0
$script:last = @()
$script:code = 0

function Step([string] $name, [scriptblock] $check) {
    $script:total++
    $problems = [Collections.Generic.List[string]]::new()
    try { & $check $problems } catch { $problems.Add("runner failure: $($_.Exception.Message) $($_.InvocationInfo.PositionMessage)") }
    if ($problems.Count) {
        $script:failed++
        Write-Host "FAIL $name" -ForegroundColor Red
        foreach ($p in $problems) { Write-Host "     $p" }
        foreach ($l in $script:last) { Write-Host "     | $l" -ForegroundColor DarkGray }
    } else {
        Write-Host "PASS $name" -ForegroundColor Green
    }
    $script:last = @()
}

function G([string] $dir) {
    $out = & git -C $dir @args 2>&1
    if ($LASTEXITCODE -ne 0) { throw "git $($args -join ' ') in $dir failed: $out" }
    @($out | ForEach-Object { "$_" })
}
function G1 { @(G @args)[0] }
function Write-Text([string] $path, [string] $text) {
    $null = New-Item -ItemType Directory -Force (Split-Path $path)
    [IO.File]::WriteAllText($path, $text, [Text.UTF8Encoding]::new($false))
}
function New-Repo([string] $dir) {
    $null = New-Item -ItemType Directory -Force $dir
    G $dir init -q -b main | Out-Null
    G $dir config user.name 'Fixture Person' | Out-Null
    G $dir config user.email 'fixture.person@example.org' | Out-Null
    G $dir config core.autocrlf false | Out-Null
}
function Commit-All([string] $dir, [string] $msg) { G $dir add -A | Out-Null; G $dir commit -q -m $msg | Out-Null }
function New-Bare([string] $name, [switch] $WithCommit) {
    $p = Join-Path $tmp "remotes/$name.git"
    $null = New-Item -ItemType Directory -Force (Split-Path $p)
    & git init -q --bare -b main $p
    if ($WithCommit) {
        $w = Join-Path $tmp "seed-$name"
        New-Repo $w
        Write-Text (Join-Path $w 'README.md') "old content`n"
        Commit-All $w 'old'
        G $w push -q $p main | Out-Null
        Remove-Item -LiteralPath $w -Recurse -Force
    }
    $p
}

$game = [ordered]@{ version = 'V9.9.9'; build = '111' }
$today = (Get-Date).ToString('yyyy-MM-dd')

# --- stubs (as in run-soft-release-tests.ps1, plus the .entry.json files publish.ps1 needs) ------------------------
$zipLib = @'
function Write-StubZip([string] $path, $files, [long] $ct) {
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $stamp = [DateTimeOffset]::FromUnixTimeSeconds($ct)
    $fs = [IO.File]::Open($path, [IO.FileMode]::Create)
    try {
        $za = [IO.Compression.ZipArchive]::new($fs, [IO.Compression.ZipArchiveMode]::Create, $true)
        try {
            foreach ($n in @($files.Keys) | Sort-Object) {
                $e = $za.CreateEntry($n); $e.LastWriteTime = $stamp
                $s = $e.Open(); try { $b = [byte[]]$files[$n]; $s.Write($b, 0, $b.Length) } finally { $s.Dispose() }
            }
        } finally { $za.Dispose() }
    } finally { $fs.Dispose() }
}
function Sha([string] $p) { (Get-FileHash -LiteralPath $p -Algorithm SHA256).Hash.ToLowerInvariant() }
function Write-Entry([string] $path, $e) { Set-Content -LiteralPath $path -Value ($e | ConvertTo-Json -Depth 16) -Encoding utf8NoBOM }
function New-Version([string] $ver, [string] $repo, [string] $file, [string] $zip, $game, $scope) {
    $v = [ordered]@{ version = $ver }
    if ($scope) { $v.scope = $scope }
    $v.game = $game; $v.ue4ss = 'v3.0.1-1181-g83330635'; $v.dependsOn = @()
    $v.url = "https://github.com/$repo/releases/download/v$ver/$file"
    $v.sha256 = Sha $zip; $v.size = (Get-Item -LiteralPath $zip).Length
    $v.published = '2026-10-27T10:00:00Z'; $v.installable_after = '2026-10-27T10:00:00Z'
    $v.changelog_url = "https://github.com/$repo/releases/tag/v$ver"; $v.attestation = $null
    $v
}
'@
$releaseStub = Join-Path $tmp 'stub-release.ps1'
Write-Text $releaseStub (@'
param([string] $Repo, [string] $Tag, [hashtable] $BuildArgs = @{}, [string] $OutDir)
$ErrorActionPreference = 'Stop'
'@ + "`n" + $zipLib + "`n" + @'
$mj = (& git -C $Repo show "refs/tags/${Tag}:mod.json") -join "`n"
$mod = $mj | ConvertFrom-Json
$part = $mod.id.Substring($mod.id.LastIndexOf('.') + 1).ToLowerInvariant()
$commit = (& git -C $Repo rev-parse "refs/tags/$Tag^{commit}").Trim()
$ct = [long](& git -C $Repo log -1 --format=%ct $commit).Trim()
Add-Content -LiteralPath $env:NNREL_TEST_CALLS -Value "release $part $Tag"
$d = "NuclearNightmare/Binaries/Win64/ue4ss/Mods/$($mod.name)"
$files = [ordered]@{ "$d/mod.json" = [Text.Encoding]::UTF8.GetBytes($mj); "$d/Scripts/main.lua" = [Text.Encoding]::UTF8.GetBytes("-- $($mod.id) $commit`n") }
if ($part -eq 'nucleus') { $files['NuclearNightmare/Content/Paks/LogicMods/Nucleus.pak'] = [byte[]](1..64) }
$null = New-Item -ItemType Directory -Force $OutDir
$zip = Join-Path $OutDir "$part-$($mod.version).zip"
Write-StubZip $zip $files $ct
$repoName = "NuclearNightmare-Community/$part"
$entry = [ordered]@{ id = $mod.id.ToLowerInvariant(); name = $mod.name }
if ($mod.displayName) { $entry.displayName = $mod.displayName }
$entry.description = "The $($mod.name) fixture."; $entry.categories = @('qol'); $entry.kind = 'mod'; $entry.publisher = 'NuclearNightmare-Community'
$entry.repo = $repoName; $entry.license = 'MIT'; $entry.nexus_url = $null
$entry.versions = @(New-Version $mod.version $repoName "$part-$($mod.version).zip" $zip $mod.game 'client')
Write-Entry (Join-Path $OutDir "$part-$($mod.version).entry.json") $entry
"release: $($mod.id) $($mod.version) from $Repo at $Tag ($commit)"
"zip: $zip"
"sha256: $(Sha $zip)"
exit 0
'@)
$baseStub = Join-Path $tmp 'stub-base.ps1'
Write-Text $baseStub (@'
param([string] $Tag, [string] $NucleusZip, [string] $ModManagerZip, [string] $Repo, [string] $OutDir, [switch] $NoInstallerExe)
$ErrorActionPreference = 'Stop'
'@ + "`n" + $zipLib + "`n" + @'
Add-Type -AssemblyName System.IO.Compression.FileSystem
$commit = (& git -C $Repo rev-parse "refs/tags/$Tag^{commit}").Trim()
$ct = [long](& git -C $Repo log -1 --format=%ct $commit).Trim()
$v = $Tag.Substring(1)
Add-Content -LiteralPath $env:NNREL_TEST_CALLS -Value "base $Tag"
$files = [ordered]@{}
foreach ($in in $NucleusZip, $ModManagerZip) {
    $z = [IO.Compression.ZipFile]::OpenRead($in)
    try { foreach ($e in $z.Entries) { $s = $e.Open(); $ms = [IO.MemoryStream]::new(); $s.CopyTo($ms); $s.Dispose(); $files[$e.FullName] = $ms.ToArray() } } finally { $z.Dispose() }
}
$nv = (([Text.Encoding]::UTF8.GetString($files['NuclearNightmare/Binaries/Win64/ue4ss/Mods/Nucleus/mod.json'])) | ConvertFrom-Json).version
$mv = (([Text.Encoding]::UTF8.GetString($files['NuclearNightmare/Binaries/Win64/ue4ss/Mods/ModManager/mod.json'])) | ConvertFrom-Json).version
$files['README.txt'] = [Text.Encoding]::UTF8.GetBytes("Base pack $v`r`n")
$files['Install-NNMods.ps1'] = [Text.Encoding]::UTF8.GetBytes("# installer $commit`n")
$zip = Join-Path $OutDir "base-$v.zip"
Write-StubZip $zip $files $ct
$exeDir = Join-Path $OutDir "base-installer-$v"
$null = New-Item -ItemType Directory -Force $exeDir
$exe = Join-Path $exeDir 'Install-NNMods.exe' # portable-ok: Install-NNMods.exe is fixture data (the installer asset name)
[IO.File]::WriteAllBytes($exe, [Text.Encoding]::ASCII.GetBytes("MZ fake installer $commit carries $(Sha $zip)"))
$game = (& git -C $Repo show "refs/tags/${Tag}:base-pack/base.json" | ConvertFrom-Json).game
$repoName = 'NuclearNightmare-Community/base'
$be = [ordered]@{ id = 'nuclearnightmare-community.base'; name = 'Nuclear Nightmare base pack'; kind = 'base'; publisher = 'NuclearNightmare-Community'; repo = $repoName; license = 'MIT'; nexus_url = $null }
$be.versions = @(New-Version $v $repoName "base-$v.zip" $zip $game $null)
Write-Entry (Join-Path $OutDir "base-$v.entry.json") $be
$ie = [ordered]@{ id = 'nuclearnightmare-community.base-installer'; name = 'Nuclear Nightmare installer'; kind = 'installer'; publisher = 'NuclearNightmare-Community'; repo = $repoName; license = 'MIT'; nexus_url = $null }
$ie.versions = @(New-Version $v $repoName 'Install-NNMods.exe' $exe $game $null) # portable-ok: Install-NNMods.exe is fixture data (the installer asset name)
Write-Entry (Join-Path $OutDir "base-installer-$v.entry.json") $ie
"base: nuclearnightmare-community.base $v from $Repo at $Tag ($commit)"
"contains: nuclearnightmare-community.nucleus $nv"
"contains: nuclearnightmare-community.mod-manager $mv"
"zip: $zip"
"sha256: $(Sha $zip)"
"installer: $exe"
"installer-sha256: $(Sha $exe)"
"defender: no threats found (stub)"
exit 0
'@)

# --- the fake gh: state in $env:NNREL_GH_STATE ---------------------------------------------------------------------
$ghScript = Join-Path $tmp 'fake-gh.ps1'
Write-Text $ghScript @'
$S = $env:NNREL_GH_STATE
$a = @($args)
Add-Content -LiteralPath (Join-Path $S 'calls.log') -Value (($a -join ' ') -replace '\s*\r?\n\s*', ' / ')
function Slug([string] $r) { $r -replace '/', '__' }
function Opt([string] $n) { $i = [array]::IndexOf($a, $n); if ($i -ge 0 -and ($i + 1) -lt $a.Count) { $a[$i + 1] } }
function Files([int] $from) {
    $f = @(); $i = $from
    while ($i -lt $a.Count) {
        $x = $a[$i]
        if ($x -in '-R', '--title', '--notes', '-D') { $i += 2; continue }
        if ($x.StartsWith('--')) { $i++; continue }
        $f += $x; $i++
    }
    $f
}
$sub = "$($a[0]) $($a[1])"
switch ($sub) {
    'repo view' { if (Test-Path (Join-Path $S "repos/$(Slug $a[2])")) { exit 0 } else { Write-Output ('not found'); exit 1 } }
    'repo create' {
        $null = New-Item -ItemType Directory -Force (Join-Path $S "repos/$(Slug $a[2])")
        & git init -q --bare -b main (Join-Path $S "remotes/$(Slug $a[2]).git")
        exit 0
    }
    'release view' {
        $d = Join-Path $S "releases/$(Slug (Opt '-R'))/$($a[2])"
        if (-not (Test-Path $d)) { Write-Output ('release not found'); exit 1 }
        $names = @(Get-ChildItem $d -File | ForEach-Object { @{ name = $_.Name } })
        ConvertTo-Json -Compress -Depth 4 @{ assets = $names }
        exit 0
    }
    'release create' {
        $repo = Opt '-R'
        if ($env:NNREL_GH_FAIL_CREATE -and $env:NNREL_GH_FAIL_CREATE -eq $repo) { Write-Output ('HTTP 500 (fake)'); exit 1 }
        $d = Join-Path $S "releases/$(Slug $repo)/$($a[2])"
        $null = New-Item -ItemType Directory -Force $d
        foreach ($f in (Files 3)) {
            Copy-Item -LiteralPath $f -Destination $d -Force
            if ($env:NNREL_GH_CORRUPT -and (Split-Path $f -Leaf) -eq $env:NNREL_GH_CORRUPT) { Add-Content -LiteralPath (Join-Path $d (Split-Path $f -Leaf)) -Value 'corrupted' -NoNewline }
        }
        exit 0
    }
    'release upload' {
        $d = Join-Path $S "releases/$(Slug (Opt '-R'))/$($a[2])"
        foreach ($f in (Files 3)) { Copy-Item -LiteralPath $f -Destination $d -Force }
        exit 0
    }
    'release download' {
        $d = Join-Path $S "releases/$(Slug (Opt '-R'))/$($a[2])"
        if (-not (Test-Path $d)) { exit 1 }
        Copy-Item -Path (Join-Path $d '*') -Destination (Opt '-D') -Force
        exit 0
    }
    'run list' { if (-not $env:NNREL_GH_NORUN) { '1' }; exit 0 }
    'run watch' { if ($env:NNREL_GH_RUNFAIL) { exit 1 }; exit 0 }
    default { Write-Output ("fake gh: unsupported: $($a -join ' ')"); exit 2 }
}
'@
$ghState = Join-Path $tmp 'gh'
$null = New-Item -ItemType Directory $ghState
$env:NNREL_GH_STATE = $ghState
$env:NNREL_TEST_CALLS = Join-Path $tmp 'stub-calls.txt'
$calls = $env:NNREL_TEST_CALLS
$ghLog = Join-Path $ghState 'calls.log'
function GhCalls([string] $like) { if (Test-Path $ghLog) { @(Get-Content $ghLog | Where-Object { $_ -like $like }) } else { @() } }
function Remote([string] $gh) { Join-Path $ghState "remotes/$($gh -replace '/', '__').git" }

# --- keys ------------------------------------------------------------------------------------------------------------
$keys = @{}
foreach ($role in 'release', 'backup', 'revoke', 'stranger') {
    $pub = Join-Path $tmp "$role.pub"; $sec = Join-Path $tmp "$role.key"
    $null = & $Minisign -G -W -p $pub -s $sec 2>&1
    if ($LASTEXITCODE -ne 0) { throw "minisign -G failed for $role" }
    $keys[$role] = @{ Pub = (Get-Content $pub)[1].Trim(); Sec = $sec }
}
$trustFile = Join-Path $tmp 'trusted-keys.json'
ConvertTo-Json @(foreach ($role in 'release', 'backup', 'revoke') { [ordered]@{ role = $role; name = "fixture-$role"; key = $keys[$role].Pub } }) | Set-Content -LiteralPath $trustFile -Encoding utf8NoBOM

# --- fixture workspace -----------------------------------------------------------------------------------------------
$ws = Join-Path $tmp 'ws'
New-Repo $ws
Write-Text (Join-Path $ws '.gitignore') "mods/`nbuild/`ndumps/`ncatalog/`n.worktrees/`n_bmad-output/`n"
Write-Text (Join-Path $ws 'base-pack/base.json') ([ordered]@{ id = 'nuclearnightmare-community.base'; name = 'Nuclear Nightmare base pack'; version = '0.1.0'; repo = 'NuclearNightmare-Community/base'; license = 'MIT'; game = $game } | ConvertTo-Json)
Write-Text (Join-Path $ws 'base-pack/README.txt') "base pack readme`n"
Write-Text (Join-Path $ws 'tools/release/TESTERS.md') "# Testing: Nucleus 0.6.0`n"
$manifestText = @'
{
  "base": { "tag": "v0.1.0" },
  "nucleus": {
    "repo": "mods/Nucleus",
    "tag": "v0.6.0",
    "buildArgs": { "Ue4ssSrc": "{workspace}\\mods\\Nucleus\\ue4ss-src" }
  },
  "modManager": { "repo": "mods/mod-manager", "tag": "v0.4.0" },
  "mods": [
    { "repo": "mods/hud-clock", "tag": "v0.1.0" },
    { "repo": "mods/waypoints", "tag": "v0.2.0" },
    { "repo": "mods/volume-memory", "tag": "v0.1.0" }
  ],
  "vm": { "copy": "fixture-clean" }
}
'@
Write-Text (Join-Path $ws 'tools/release/release.json') $manifestText
Commit-All $ws 'workspace'
G $ws tag -a v0.1.0 -m 'Base pack 0.1.0' | Out-Null
$manifestPath = Join-Path $ws 'tools/release/release.json'

function New-ModRepo([string] $rel, [hashtable] $mod, [string] $remote) {
    $dir = Join-Path $ws $rel
    New-Repo $dir
    Write-Text (Join-Path $dir '.gitignore') ".worktrees/`nbuild/`n"
    Write-Text (Join-Path $dir 'mod.json') ($mod | ConvertTo-Json -Depth 8)
    Write-Text (Join-Path $dir 'CHANGELOG.md') "# Changelog`n`n## [Unreleased]`n`n## [$($mod.version)] - 2026-11-01`n`nFor players: the first version.`n`n### Added`n`n- First version.`n"
    Write-Text (Join-Path $dir 'build.ps1') "# fixture`n"
    Commit-All $dir "mod $($mod.id) $($mod.version)"
    G $dir tag -a "v$($mod.version)" -m "$($mod.name) $($mod.version)" | Out-Null
    if ($remote) {
        $bare = New-Bare $remote
        G $dir remote add origin $bare | Out-Null
        G $dir push -q origin main "v$($mod.version)" | Out-Null
    }
    $dir
}
function Mod([string] $part, [string] $name, [string] $ver, [string] $display) {
    $m = [ordered]@{ id = "nuclearnightmare-community.$part"; name = $name }
    if ($display) { $m.displayName = $display }
    $m.version = $ver; $m.scope = 'client'; $m.game = $game; $m.dependsOn = @()
    $m
}
$nucRepo = New-ModRepo 'mods/Nucleus' (Mod 'nucleus' 'Nucleus' '0.6.0' 'Nucleus (Mod Core)') 'nucleus'
$mmRepo = New-ModRepo 'mods/mod-manager' (Mod 'mod-manager' 'ModManager' '0.4.0' 'Mod Manager') 'mod-manager'
$clockRepo = New-ModRepo 'mods/hud-clock' (Mod 'hud-clock' 'HudClock' '0.1.0' 'HUD Clock') 'hud-clock'
$wpRepo = New-ModRepo 'mods/waypoints' (Mod 'waypoints' 'Waypoints' '0.2.0' 'Map Waypoints+') 'waypoints'
$vmRepo = New-ModRepo 'mods/volume-memory' (Mod 'volume-memory' 'VolumeMemory' '0.1.0' 'Volume Memory') $null
$repos = @($ws, $nucRepo, $mmRepo, $clockRepo, $wpRepo, $vmRepo)

# The base repo on "GitHub" (with an old commit) and the catalog (a signed empty index at serial 1).
$null = New-Bare 'unused'
$baseRemote = Remote 'NuclearNightmare-Community/base'
$null = New-Item -ItemType Directory -Force (Split-Path $baseRemote)
& git init -q --bare -b main $baseRemote
$seed = Join-Path $tmp 'seed-base'
New-Repo $seed; Write-Text (Join-Path $seed 'README.md') "old base`n"; Commit-All $seed 'old'; G $seed push -q $baseRemote main | Out-Null
$null = New-Item -ItemType Directory -Force (Join-Path $ghState 'repos/NuclearNightmare-Community__base')
$cat = Join-Path $ws 'catalog'
New-Repo $cat
Write-Text (Join-Path $cat '.gitattributes') "* -text`n"
Write-Text (Join-Path $cat '.gitignore') ".worktrees/`n"
Write-Text (Join-Path $cat 'index.json') ('{"schema":2,"serial":1,"issued":"2026-11-01T00:00:00Z","game_builds":[],"packages":[]}' + "`n")
$o = & $pwshExe -NoProfile -File $indexTool sign-index -Index (Join-Path $cat 'index.json') -SecretKey $keys.release.Sec -TrustedKeys $trustFile -Minisign $Minisign 2>&1
if ($LASTEXITCODE -ne 0) { throw "signing the fixture catalog failed: $o" }
Commit-All $cat 'catalog serial 1'
$catRemote = New-Bare 'catalog'
G $cat remote add origin $catRemote | Out-Null
G $cat push -q origin main | Out-Null

# --- running the scripts ---------------------------------------------------------------------------------------------
$global:NNRelVmCalls = 0
$global:NNRelVmOk = $true
$global:NNRelVerified = @()
$tools = @{
    ReleaseScript = $releaseStub; BasePackScript = $baseStub
    GameProcesses = { @() }
    VmCheck = { param($ctx) $global:NNRelVmCalls++
                if ($global:NNRelVmOk) { @{ Ok = $true; Lines = @('stub: installed, READY lines, uninstalled'); Log = $null } }
                else { @{ Ok = $false; Lines = @('stub: FAILED: the log lacks [HudClock] READY'); Log = $null } } }
    Patterns = { 'fixture.person@example.org', 'Fixture Person', 'FixtureUser', 'C:\Users', 'gmail' } # portable-ok: a privacy-scan pattern, not a path
    ExeResourceSha = { param($exe, $name) $t = [Text.Encoding]::ASCII.GetString([IO.File]::ReadAllBytes($exe)); if ($t -match 'carries ([0-9a-f]{64})') { $Matches[1] } else { $null } }
    RemoteUrl = { param($gh) Join-Path $ghState "remotes/$($gh -replace '/', '__').git" }
}
$ptools = @{
    Gh = $ghScript
    RemoteUrl = $tools.RemoteUrl
    Verify = { param($u, $d) $global:NNRelVerified += $u; @{ Code = 0; Out = @('outcome: ok') } }
    Sleep = { param($s) }
}
function Prep([hashtable] $p = @{}) {
    $p.Workspace = $ws; $p.Tools = $tools
    Remove-Item -LiteralPath $calls -Force -ErrorAction SilentlyContinue
    $global:NNRelVmCalls = 0
    $script:last = @(& $prepare @p *>&1 | ForEach-Object { "$_" })
    $script:code = $LASTEXITCODE
    if ($Show) { $script:last | ForEach-Object { Write-Host "  > $_" -ForegroundColor DarkCyan } }
}
function Pub([hashtable] $p = @{}) {
    $p.Workspace = $ws; $p.Tools = $ptools; $p.TrustedKeys = $trustFile
    $script:last = @(& $publish @p *>&1 | ForEach-Object { "$_" })
    $script:code = $LASTEXITCODE
    if ($Show) { $script:last | ForEach-Object { Write-Host "  > $_" -ForegroundColor DarkCyan } }
}
function Expect($problems, [int] $code, [string[]] $has = @(), [string[]] $lacks = @()) {
    if ($script:code -ne $code) { $problems.Add("exit code $($script:code), expected $code") }
    foreach ($h in $has) { if (-not ($script:last | Where-Object { $_.Contains($h) })) { $problems.Add("no output line contains '$h'") } }
    foreach ($h in $lacks) { if ($script:last | Where-Object { $_.Contains($h) }) { $problems.Add("an output line contains '$h'") } }
}
function Snap {
    $parts = foreach ($r in $repos) { "$r|$((G $r rev-parse HEAD) -join '')|$((G $r tag -l) -join ',')|$(Test-Path (Join-Path $r '.worktrees/r'))|$((G $r branch --list) -join ',')" }
    ($parts -join "`n") + "`n" + [IO.File]::ReadAllText($manifestPath)
}
function Mod-Json([string] $repo) { Get-Content (Join-Path $repo 'mod.json') -Raw | ConvertFrom-Json }
function Add-Change([string] $repo, [string] $file, [string] $changelogBlock) {
    Write-Text (Join-Path $repo $file) "change $([guid]::NewGuid())`n"
    if ($changelogBlock) {
        $p = Join-Path $repo 'CHANGELOG.md'
        $t = [IO.File]::ReadAllText($p)
        $t = $t -replace '## \[Unreleased\]\r?\n', "## [Unreleased]`n`n$changelogBlock`n"
        Write-Text $p $t
    }
    Commit-All $repo "change $file"
}
function Remote-Tags([string] $repo) { @(G $repo ls-remote --tags origin | ForEach-Object { ($_ -split "`t")[1] -replace '^refs/tags/', '' -replace '\^\{\}$', '' } | Select-Object -Unique) }

try {
    # ================================================= prepare ====================================================
    Step 'prepare: nothing changed prints "nothing to release" and exits 0' {
        param($p)
        $s = Snap
        Prep
        Expect $p 0 @('nothing to release')
        if ((Snap) -ne $s) { $p.Add('something changed') }
    }

    Add-Change $clockRepo '.github/workflows/ci.yml' $null
    Add-Change $wpRepo 'test/unit/x_test.lua' $null
    Add-Change $nucRepo 'run.ps1' $null
    Add-Change $nucRepo 'README.md' $null
    Step 'prepare: commits that touch only CI, tests, docs or dev scripts make no release and need no [Unreleased] entry' {
        param($p)
        $s = Snap
        Prep
        Expect $p 0 @('nothing to release')
        if ((Snap) -ne $s) { $p.Add('something changed') }
    }

    Add-Change $clockRepo 'a.txt' "### Added`n`n- A bigger clock.`n`nFor players: the clock is bigger."
    Add-Change $wpRepo 'a.txt' "### Fixed`n`n- A glitch.`n`nFor players: fewer glitches."
    Add-Change $nucRepo 'a.txt' $null

    Step 'prepare: commits without an [Unreleased] entry refuse, name the repo, and change nothing' {
        param($p)
        $s = Snap
        Prep
        Expect $p 1 @('refused: ', 'mods/Nucleus', 'no [Unreleased] entry')
        if ((Snap) -ne $s) { $p.Add('something changed') }
        if (Test-Path $calls) { $p.Add('a build ran') }
    }
    Step 'prepare: -WhatIf shows the plan and the same refusal, changing nothing' {
        param($p)
        $s = Snap
        Prep @{ Plan = $true }
        Expect $p 1 @('mods/hud-clock', 'v0.1.0 -> v0.2.0', 'mods/waypoints', 'v0.2.0 -> v0.2.1', 'refused: ', 'mods/Nucleus')
        if ((Snap) -ne $s) { $p.Add('something changed') }
    }

    Add-Change $nucRepo 'b.txt' "### Fixed`n`n- A core bug.`n`nFor players: a core bug is fixed."

    Step 'prepare: -WhatIf with every entry present prints the plan (patch, minor, base patch) and changes nothing' {
        param($p)
        $s = Snap
        Prep @{ Plan = $true }
        Expect $p 0 @('mods/Nucleus', 'v0.6.0 -> v0.6.1', 'v0.1.0 -> v0.2.0', 'v0.2.0 -> v0.2.1', 'base pack', 'v0.1.0 -> v0.1.1') @('refused')
        if ((Snap) -ne $s) { $p.Add('something changed') }
    }

    Step 'prepare: bumps minor, patch and the base patch, folds the changelog, tags, merges via worktrees, builds, writes handoff and prepared.json' {
        param($p)
        Prep
        Expect $p 0 @('prepared ', 'hand out', 'handoff: ')
        $c = Mod-Json $clockRepo
        if ($c.version -ne '0.2.0') { $p.Add("hud-clock version $($c.version), expected 0.2.0 (minor: Added)") }
        if ((Mod-Json $wpRepo).version -ne '0.2.1') { $p.Add('waypoints is not 0.2.1 (patch: Fixed)') }
        if ((Mod-Json $nucRepo).version -ne '0.6.1') { $p.Add('nucleus is not 0.6.1') }
        if ((Mod-Json $mmRepo).version -ne '0.4.0') { $p.Add('the Mod Manager changed') }
        $cl = [IO.File]::ReadAllText((Join-Path $clockRepo 'CHANGELOG.md'))
        if ($cl -notmatch "(?s)## \[Unreleased\]\r?\n\r?\n## \[0\.2\.0\] - $today\r?\n\r?\n### Added\r?\n\r?\n- A bigger clock\.") { $p.Add("CHANGELOG.md not folded: $($cl.Substring(0, [Math]::Min(300, $cl.Length)))") }
        if ($cl -notmatch '## \[0\.1\.0\] - 2026-11-01') { $p.Add('the old section is gone') }
        foreach ($r in @(@($clockRepo, 'v0.2.0'), @($wpRepo, 'v0.2.1'), @($nucRepo, 'v0.6.1'))) {
            if ((G $r[0] cat-file -t "refs/tags/$($r[1])") -ne 'tag') { $p.Add("$($r[1]) is not an annotated tag") }
            if ((G $r[0] rev-parse "$($r[1])^{commit}") -ne (G $r[0] rev-parse HEAD)) { $p.Add("$($r[1]) is not at main's HEAD") }
            if ((G $r[0] log -1 --format=%s) -ne "Release $($r[1].Substring(1))") { $p.Add("last commit of $($r[0]) is '$(G $r[0] log -1 --format=%s)'") }
            if (((G $r[0] branch --list) -join ',') -notmatch '^\s*\*\s*main\s*$') { $p.Add("branches left in $($r[0]): $((G $r[0] branch --list) -join ',')") }
            if (Test-Path (Join-Path $r[0] '.worktrees/r')) { $p.Add("worktree left in $($r[0])") }
            if ((G $r[0] status --porcelain).Count) { $p.Add("$($r[0]) is dirty") }
        }
        if ((Get-Content (Join-Path $ws 'base-pack/base.json') -Raw | ConvertFrom-Json).version -ne '0.1.1') { $p.Add('base.json is not 0.1.1') }
        if ((G $ws cat-file -t refs/tags/v0.1.1) -ne 'tag') { $p.Add('v0.1.1 is not an annotated tag in the workspace') }
        $m = Get-Content $manifestPath -Raw | ConvertFrom-Json
        if ($m.base.tag -ne 'v0.1.1' -or $m.nucleus.tag -ne 'v0.6.1' -or $m.modManager.tag -ne 'v0.4.0' -or $m.mods[0].tag -ne 'v0.2.0' -or $m.mods[1].tag -ne 'v0.2.1' -or $m.mods[2].tag -ne 'v0.1.0') { $p.Add("manifest tags: $((Get-Content $manifestPath -Raw) -replace '\s+', ' ')") }
        if ((Get-Content $manifestPath -Raw) -notmatch [regex]::Escape('"buildArgs": { "Ue4ssSrc": "{workspace}\\mods\\Nucleus\\ue4ss-src" }')) { $p.Add('the manifest lost its formatting') }
        if (((G $ws branch --list) -join ',') -notmatch '^\s*\*\s*main\s*$') { $p.Add("workspace branches: $((G $ws branch --list) -join ',')") }
        if ((G $ws status --porcelain | Where-Object { $_ -notmatch '_bmad|\.worktrees' }).Count) { $p.Add("the workspace is dirty: $((G $ws status --porcelain) -join ' | ')") }
    }
    Step 'prepare: did nothing outward (no push, no gh call, no remote tag); soft-release built every artifact once' {
        param($p)
        foreach ($n in 'hud-clock', 'waypoints', 'nucleus') {
            $tags = Remote-Tags (Join-Path $ws "mods/$(if ($n -eq 'nucleus') { 'Nucleus' } else { $n })")
            if ($tags -contains 'v0.2.0' -and $n -eq 'hud-clock') { $p.Add('hud-clock v0.2.0 was pushed') }
            if ($tags -contains 'v0.2.1' -and $n -eq 'waypoints') { $p.Add('waypoints v0.2.1 was pushed') }
            if ($tags -contains 'v0.6.1') { $p.Add('nucleus v0.6.1 was pushed') }
        }
        if (Test-Path $ghLog) { $p.Add('gh was called') }
        if ((G $catRemote log --format=%s) -join ',' -ne 'catalog serial 1') { $p.Add('the catalog remote changed') }
        $built = if (Test-Path $calls) { @(Get-Content $calls) } else { @() }
        foreach ($w in 'release nucleus v0.6.1', 'release hud-clock v0.2.0', 'release waypoints v0.2.1', 'release mod-manager v0.4.0', 'release volume-memory v0.1.0', 'base v0.1.1') {
            if ($built -notcontains $w) { $p.Add("stub call missing: $w") }
        }
        if ($global:NNRelVmCalls -ne 1) { $p.Add("VM check ran $($global:NNRelVmCalls) times") }
    }
    Step 'prepare: writes the handoff (files, SHA-256s, what changed, the test list) and prepared.json' {
        param($p)
        $h = Join-Path $ws "_bmad-output/release-handoff-$today.md"
        if (-not (Test-Path $h)) { $p.Add("no $h"); return }
        $t = Get-Content $h -Raw
        $zip = Join-Path $ws 'build/release/hud-clock-0.2.0.zip'
        $sha = (Get-FileHash $zip -Algorithm SHA256).Hash.ToLowerInvariant()
        foreach ($w in 'hud-clock-0.2.0.zip', $sha, 'base-0.1.1.zip', 'Install-NNMods.exe', 'HUD Clock 0.2.0', 'the clock is bigger.', 'Map Waypoints+ 0.2.1: fewer glitches.', 'publish.ps1', 'nucleus-0.6.1.zip') { # portable-ok: Install-NNMods.exe is fixture data (the installer asset name)
            if (-not $t.Contains($w)) { $p.Add("the handoff lacks '$w'") }
        }
        $pr = Get-Content (Join-Path $ws 'build/release/prepared.json') -Raw | ConvertFrom-Json
        if (@($pr.items).Count -ne 6) { $p.Add("prepared.json has $(@($pr.items).Count) items, expected 6") }
        $ck = $pr.items | Where-Object { $_.repoRel -eq 'mods/hud-clock' }
        if ($ck.ghRepo -ne 'NuclearNightmare-Community/hud-clock' -or $ck.tag -ne 'v0.2.0' -or $ck.title -ne 'HUD Clock 0.2.0' -or $ck.files[0].sha256 -ne $sha) { $p.Add("hud-clock item: $($ck | ConvertTo-Json -Compress -Depth 5)") }
        if (-not $ck.notes.Contains('For game V9.9.9. the clock is bigger.') -or -not $ck.notes.Contains('Feedback: https://github.com/NuclearNightmare-Community/feedback')) { $p.Add("notes: $($ck.notes)") }
        if (-not $ck.changed) { $p.Add('hud-clock is not marked changed') }
        $mmItem = $pr.items | Where-Object { $_.kind -eq 'modmanager' }
        if ($mmItem.handOut) { $p.Add('the Mod Manager is handed out') }
        $bi = $pr.items | Where-Object { $_.kind -eq 'base' }
        if (@($bi.entries).Count -ne 2 -or @($bi.files).Count -ne 2) { $p.Add("base item: $($bi | ConvertTo-Json -Compress -Depth 5)") }
    }
    Step 'prepare: a rerun does not bump again' {
        param($p)
        $s = Snap
        Prep
        Expect $p 0 @('nothing to release')
        if ((Snap) -ne $s) { $p.Add('something changed') }
    }

    Add-Change $clockRepo 'c.txt' "### Fixed`n`n- A clock glitch.`n`nFor players: the clock no longer glitches."
    Step 'prepare: a failed VM check stops with the tags set, and -Resume finishes without a second bump' {
        param($p)
        $global:NNRelVmOk = $false
        try { Prep @{ VmCheck = $true } } finally { $global:NNRelVmOk = $true }
        Expect $p 1 @('refused: soft-release.ps1 failed', '-Resume')
        if ((Mod-Json $clockRepo).version -ne '0.2.1') { $p.Add('hud-clock is not 0.2.1 after the first run') }
        $tagsBefore = (G $clockRepo tag -l) -join ','
        Prep @{ Resume = $true; VmCheck = $true }
        Expect $p 0 @('prepared ')
        if ((G $clockRepo tag -l) -join ',' -ne $tagsBefore) { $p.Add('tags changed on -Resume') }
        if ((Mod-Json $clockRepo).version -ne '0.2.1') { $p.Add('hud-clock bumped again') }
        $pr = Get-Content (Join-Path $ws 'build/release/prepared.json') -Raw | ConvertFrom-Json
        $ck = $pr.items | Where-Object { $_.repoRel -eq 'mods/hud-clock' }
        if ($ck.version -ne '0.2.1' -or -not $ck.changed -or $ck.oldVersion -ne '0.2.0') { $p.Add("hud-clock item after -Resume: version $($ck.version) changed $($ck.changed) old $($ck.oldVersion)") }
        if ($global:NNRelVmCalls -ne 1) { $p.Add("VM check ran $($global:NNRelVmCalls) times on -Resume") }
    }

    Add-Change $clockRepo 'd.txt' "### Fixed`n`n- Another glitch.`n`nFor players: another clock glitch is gone."
    Step 'prepare: a version whose tag is already on the remote is skipped (the next one is used) and no tag is moved' {
        param($p)
        # v0.2.2 exists on the remote at an older commit (pushed from elsewhere), not locally.
        $old = (G1 $clockRepo rev-list --max-parents=0 HEAD)
        G $clockRepo tag v0.2.2 $old | Out-Null
        G $clockRepo push -q origin v0.2.2 | Out-Null
        G $clockRepo tag --delete v0.2.2 | Out-Null
        $before = (G1 $clockRepo ls-remote origin refs/tags/v0.2.2)
        Prep @{ Plan = $true }
        Expect $p 0 @('v0.2.1 -> v0.2.3', 'v0.2.2 is taken (on the remote)')
        Prep
        Expect $p 0 @('prepared ')
        if ((Mod-Json $clockRepo).version -ne '0.2.3') { $p.Add("hud-clock is $((Mod-Json $clockRepo).version), expected 0.2.3") }
        if ((G $clockRepo tag -l) -contains 'v0.2.2') { $p.Add('a local v0.2.2 was created') }
        if ((G1 $clockRepo ls-remote origin refs/tags/v0.2.2) -ne $before) { $p.Add('the remote v0.2.2 moved') }
    }

    Write-Text (Join-Path $ws 'base-pack/README.txt') "base pack readme, changed`n"
    Commit-All $ws 'base-pack change'
    Step 'prepare: a change under base-pack/ bumps the base pack by the minor' {
        param($p)
        Prep
        Expect $p 0 @('prepared ')
        if ((Get-Content (Join-Path $ws 'base-pack/base.json') -Raw | ConvertFrom-Json).version -ne '0.2.0') { $p.Add('base.json is not 0.2.0 (0.1.1 + minor)') }
        if ((Get-Content $manifestPath -Raw | ConvertFrom-Json).base.tag -ne 'v0.2.0') { $p.Add('the manifest base tag is not v0.2.0') }
        if ((G $ws rev-parse 'v0.2.0^{commit}') -eq (G $ws rev-parse HEAD)) { $p.Add('the base tag is on the manifest commit, not on the base.json commit') }
        if (-not (Test-Path (Join-Path $ws 'build/release/base-0.2.0.zip'))) { $p.Add('base-0.2.0.zip was not built') }
    }

    # ================================================= publish ====================================================
    # State now: nucleus 0.6.1, mod-manager 0.4.0, hud-clock 0.2.3, waypoints 0.2.1, volume-memory 0.1.0, base 0.2.0.
    function Catalog-Serial { (G $catRemote show main:index.json | ConvertFrom-Json).serial }
    Step 'publish: a repo without origin is refused without -CreateRepos, before anything is pushed' {
        param($p)
        Pub
        Expect $p 1 @('refused: ', 'mods/volume-memory', '-CreateRepos')
        if ((Remote-Tags $nucRepo) -contains 'v0.6.1') { $p.Add('nucleus was pushed') }
        if (Test-Path $ghLog) { $p.Add('gh was called') }
    }
    Step 'publish: a tag on the remote at another commit is refused (never moved)' {
        param($p)
        $old = (G1 $wpRepo rev-list --max-parents=0 HEAD)
        G $wpRepo push -q origin "${old}:refs/tags/v0.2.1" | Out-Null
        try {
            Pub @{ CreateRepos = $true }
            Expect $p 1 @('refused: ', 'mods/waypoints', 'never moved')
            if ((Remote-Tags $nucRepo) -contains 'v0.6.1') { $p.Add('nucleus was pushed although the pre-flight failed') }
            if (Test-Path $ghLog) { $p.Add('gh was called') }
        } finally { G $wpRepo push -q origin ':refs/tags/v0.2.1' | Out-Null }
    }
    Step 'publish -CreateRepos: pushes and creates, and a failing release create stops it part way' {
        param($p)
        $env:NNREL_GH_FAIL_CREATE = 'NuclearNightmare-Community/hud-clock'
        try { Pub @{ CreateRepos = $true } } finally { Remove-Item Env:NNREL_GH_FAIL_CREATE }
        Expect $p 1 @('refused: gh release create v0.2.3 for NuclearNightmare-Community/hud-clock failed')
        foreach ($r in @(@($nucRepo, 'v0.6.1'), @($mmRepo, 'v0.4.0'), @($clockRepo, 'v0.2.3'), @($wpRepo, 'v0.2.1'))) {
            if ((Remote-Tags $r[0]) -notcontains $r[1]) { $p.Add("$($r[1]) was not pushed from $($r[0])") }
            if ((G1 $r[0] ls-remote origin refs/heads/main).Split("`t")[0] -ne (G $r[0] rev-parse main)) { $p.Add("main of $($r[0]) was not pushed") }
        }
        if ((GhCalls 'repo create NuclearNightmare-Community/volume-memory*').Count -ne 1) { $p.Add('volume-memory was not created once') }
        $vmRemote = (G1 $vmRepo remote get-url origin)
        if ((G $vmRepo ls-remote $vmRemote refs/tags/v0.1.0).Count -ne 1) { $p.Add('volume-memory v0.1.0 was not pushed') }
        if ((G $baseRemote tag -l) -notcontains 'v0.2.0') { $p.Add('the base repo has no v0.2.0') }
        if (@(G $baseRemote ls-tree -r --name-only main) -notcontains 'README.txt' -or @(G $baseRemote ls-tree -r --name-only main) -contains 'README.md') { $p.Add("the base repo's files: $((G $baseRemote ls-tree -r --name-only main) -join ',')") }
        foreach ($w in 'v0.2.0 -R NuclearNightmare-Community/base', 'v0.6.1 -R NuclearNightmare-Community/nucleus', 'v0.4.0 -R NuclearNightmare-Community/mod-manager') {
            if ((GhCalls "release create $w*").Count -ne 1) { $p.Add("no release create for $w") }
        }
        if (Test-Path (Join-Path $cat '.worktrees/p')) { $p.Add('the catalog worktree was made before the releases finished') }
        if ((Catalog-Serial) -ne 1) { $p.Add('the catalog remote changed') }
    }
    Step 'publish: a rerun skips what is done, and an asset that differs after upload stops it before the catalog' {
        param($p)
        $createsBefore = (GhCalls 'release create *').Count
        $env:NNREL_GH_CORRUPT = 'waypoints-0.2.1.zip'
        try { Pub @{ CreateRepos = $true } } finally { Remove-Item Env:NNREL_GH_CORRUPT }
        Expect $p 1 @('refused: asset waypoints-0.2.1.zip of NuclearNightmare-Community/waypoints v0.2.1', 'skip: mods/nucleus main and v0.6.1 are already on origin'.Replace('mods/nucleus', 'mods/Nucleus'), 'skip: release v0.6.1 of NuclearNightmare-Community/nucleus exists', 'the catalog was not touched') @('created GitHub repo', 'base repo NuclearNightmare-Community/base: ')
        if ((GhCalls 'release create *').Count -ne $createsBefore + 3) { $p.Add("expected 3 more release creates (hud-clock, waypoints, volume-memory), got $((GhCalls 'release create *').Count - $createsBefore)") }
        if (Test-Path (Join-Path $cat '.worktrees/p')) { $p.Add('the catalog worktree exists') }
        if ((Catalog-Serial) -ne 1) { $p.Add('the catalog remote changed') }
    }
    Step 'publish: after the bad release is removed, a rerun fills the catalog worktree and stops waiting for the signature' {
        param($p)
        Remove-Item -Recurse -Force (Join-Path $ghState 'releases/NuclearNightmare-Community__waypoints')
        Pub @{ CreateRepos = $true }
        Expect $p 0 @('waiting for signature', 'index.ps1 sign-index -Index catalog/.worktrees/p/index.json -SecretKey') @('refused')
        $wt = Join-Path $cat '.worktrees/p'
        $ix = Get-Content (Join-Path $wt 'index.json') -Raw | ConvertFrom-Json
        if ($ix.serial -ne 2) { $p.Add("worktree serial $($ix.serial), expected 2") }
        $n = @($ix.packages | ForEach-Object { $_.versions | ForEach-Object { $_.version } }).Count
        if (@($ix.packages).Count -ne 7 -or $n -ne 7) { $p.Add("worktree index has $(@($ix.packages).Count) packages / $n versions, expected 7") }
        if (Test-Path (Join-Path $wt 'index.json.minisig')) { $p.Add('the stale signature is still there') }
        if ((Catalog-Serial) -ne 1) { $p.Add('the catalog remote changed') }
        if (@($ix.packages | Where-Object { $_.id -eq 'nuclearnightmare-community.base-installer' }).Count -ne 1) { $p.Add('the installer entry is missing') }
    }
    Step 'publish: a rerun while waiting changes nothing (no second bump, no new release)' {
        param($p)
        $creates = (GhCalls 'release create *').Count
        Pub @{ CreateRepos = $true }
        Expect $p 0 @('waiting for signature', 'skip: ')
        if (((Get-Content (Join-Path $cat '.worktrees/p/index.json') -Raw | ConvertFrom-Json).serial) -ne 2) { $p.Add('serial changed') }
        if ((GhCalls 'release create *').Count -ne $creates) { $p.Add('a release was created again') }
    }
    Step 'publish: a bad signature is refused and nothing is pushed' {
        param($p)
        $wtIndex = Join-Path $cat '.worktrees/p/index.json'
        $out = & $Minisign -S -s $keys.stranger.Sec -m $wtIndex -x "$wtIndex.minisig" 2>&1
        if ($LASTEXITCODE -ne 0) { throw "minisign -S failed: $out" }
        $localBefore = (G1 $cat rev-parse main)
        Pub
        Expect $p 1 @('refused: signature')
        if ((Catalog-Serial) -ne 1) { $p.Add('the catalog remote changed') }
        if ((G1 $cat rev-parse main) -ne $localBefore) { $p.Add('the local catalog main moved') }
        if ($global:NNRelVerified.Count) { $p.Add('a live location was verified') }
        Remove-Item -LiteralPath "$wtIndex.minisig" -Force
    }
    $signedIndexSha = $null; $signedSigSha = $null
    Step 'publish: a good signature is verified, committed byte-exact, pushed, the workflow awaited and both locations verified' {
        param($p)
        $wtIndex = Join-Path $cat '.worktrees/p/index.json'
        $o = & $pwshExe -NoProfile -File $indexTool sign-index -Index $wtIndex -SecretKey $keys.release.Sec -TrustedKeys $trustFile -Minisign $Minisign 2>&1
        if ($LASTEXITCODE -ne 0) { throw "signing failed: $o" }
        $script:signedIndexSha = (G1 $cat hash-object --no-filters $wtIndex)
        $script:signedSigSha = (G1 $cat hash-object --no-filters "$wtIndex.minisig")
        $global:NNRelVerified = @()
        Pub
        Expect $p 0 @('the signature verifies', 'catalog main pushed', 'workflow (run 1) succeeded', 'publish: done') @('refused')
        if ((Catalog-Serial) -ne 2) { $p.Add("remote catalog serial $(Catalog-Serial), expected 2") }
        if ((G1 $catRemote rev-parse main:index.json) -ne $script:signedIndexSha) { $p.Add('the pushed index.json is not the signed file, byte for byte') }
        if ((G1 $catRemote rev-parse main:index.json.minisig) -ne $script:signedSigSha) { $p.Add('the pushed index.json.minisig is not the signed file, byte for byte') }
        if (@(G $cat diff --name-only HEAD~1 HEAD | Sort-Object) -join ',' -ne 'index.json,index.json.minisig') { $p.Add("the catalog commit holds: $((G $cat diff --name-only HEAD~1 HEAD) -join ',')") }
        if (Test-Path (Join-Path $cat '.worktrees/p')) { $p.Add('the worktree was not removed') }
        if ((G $cat branch --list 'publish-*').Count) { $p.Add('the publish branch was not deleted') }
        if ((GhCalls 'run watch 1 -R NuclearNightmare-Community/catalog --exit-status').Count -ne 1) { $p.Add('the workflow was not watched') }
        if (($global:NNRelVerified -join ' ') -ne 'https://nuclearnightmare-community.github.io/catalog/ https://github.com/NuclearNightmare-Community/catalog/releases/download/catalog/') { $p.Add("verified: $($global:NNRelVerified -join ' ')") }
        $ix = G $catRemote show main:index.json | ConvertFrom-Json
        if (@($ix.packages).Count -ne 7) { $p.Add("published index has $(@($ix.packages).Count) packages") }
    }
    Step 'publish: a rerun when everything is done skips every step and exits 0' {
        param($p)
        $creates = (GhCalls 'release create *').Count
        $global:NNRelVerified = @()
        Pub
        Expect $p 0 @('skip: the catalog''s main (serial 2) already lists every entry', 'skip: the catalog is already pushed', 'publish: done') @('refused', 'ok: pushed', 'ok: created')
        if ((GhCalls 'release create *').Count -ne $creates) { $p.Add('a release was created again') }
        if ((Catalog-Serial) -ne 2) { $p.Add('the catalog serial changed') }
    }
    Step 'publish: the workflow failing is reported and does not claim success' {
        param($p)
        $env:NNREL_GH_RUNFAIL = '1'
        try { Pub } finally { Remove-Item Env:NNREL_GH_RUNFAIL }
        Expect $p 1 @('refused: the catalog workflow (run 1) failed') @('publish: done')
    }
    Step 'publish: a base release holding only one of its two assets gets only the missing one uploaded' {
        param($p)
        Remove-Item -LiteralPath (Join-Path $ghState 'releases/NuclearNightmare-Community__base/v0.2.0/Install-NNMods.exe') -Force # portable-ok: Install-NNMods.exe is fixture data (the installer asset name)
        Pub
        Expect $p 0 @('uploaded Install-NNMods.exe', 'publish: done') @('refused') # portable-ok: Install-NNMods.exe is fixture data (the installer asset name)
        $up = @(GhCalls 'release upload v0.2.0 -R NuclearNightmare-Community/base*')
        if ($up.Count -ne 1 -or $up[0] -like '*base-0.2.0.zip*' -or $up[0] -notlike '*Install-NNMods.exe*') { $p.Add("upload calls: $($up -join ' ; ')") } # portable-ok: Install-NNMods.exe is fixture data (the installer asset name)
    }
    Step 'publish: a zip edited after prepare is refused (changed since prepare.ps1) and nothing is pushed' {
        param($p)
        $z = Join-Path $ws 'build/release/waypoints-0.2.1.zip'
        $orig = [IO.File]::ReadAllBytes($z)
        $calls0 = if (Test-Path $ghLog) { (Get-Content $ghLog).Count } else { 0 }
        try {
            [IO.File]::WriteAllBytes($z, [byte[]]($orig + [byte[]](1)))
            Pub
            Expect $p 1 @('refused: ', 'waypoints-0.2.1.zip changed since prepare.ps1')
            if ((Get-Content $ghLog).Count -ne $calls0) { $p.Add('gh was called') }
            if ((Catalog-Serial) -ne 2) { $p.Add('the catalog changed') }
        } finally { [IO.File]::WriteAllBytes($z, $orig) }
    }
    Step 'publish: a catalog checkout that is dirty or not on main is refused' {
        param($p)
        Write-Text (Join-Path $cat 'stray.txt') "x`n"
        try { Pub; Expect $p 1 @('refused: catalog: working tree is dirty') } finally { Remove-Item (Join-Path $cat 'stray.txt') }
        G $cat checkout -q -b other | Out-Null
        try { Pub; Expect $p 1 @('refused: catalog: the checkout is not on main') } finally { G $cat checkout -q main | Out-Null; G $cat branch --delete --force other | Out-Null }
    }
    Step 'publish: main already lists every entry but its signature is bad -> refused, nothing pushed' {
        param($p)
        $good = [IO.File]::ReadAllBytes((Join-Path $cat 'index.json.minisig'))
        $out = & $Minisign -S -s $keys.stranger.Sec -m (Join-Path $cat 'index.json') -x (Join-Path $cat 'index.json.minisig') 2>&1
        if ($LASTEXITCODE -ne 0) { throw "minisign -S failed: $out" }
        Commit-All $cat 'bad signature'
        try {
            Pub
            Expect $p 1 @('refused: signature') @('catalog main pushed')
            if ((Catalog-Serial) -ne 2 -or (G1 $catRemote log -1 --format=%s) -eq 'bad signature') { $p.Add('the bad commit was pushed') }
        } finally { G $cat reset -q --hard HEAD~1 | Out-Null }
    }

    # ---- prepare again: adoption cases (after publish, so they do not disturb its expectations)
    Step 'prepare: an untagged "Release x.y.z" commit at main (the tag step failed) is tagged, not refused or bumped again' {
        param($p)
        Add-Change $mmRepo 'e.txt' "### Fixed`n`n- A manager bug.`n`nFor players: a manager bug is fixed."
        $mj = Join-Path $mmRepo 'mod.json'
        Write-Text $mj ([IO.File]::ReadAllText($mj).Replace('"version": "0.4.0"', '"version": "0.4.1"'))
        Commit-All $mmRepo 'Release 0.4.1'
        Prep @{ Plan = $true }
        Expect $p 0 @('v0.4.0 -> v0.4.1', 'release commit without its tag') @('refused')
        Prep
        Expect $p 0 @('prepared ') @('refused')
        if ((G $mmRepo cat-file -t refs/tags/v0.4.1) -ne 'tag') { $p.Add('v0.4.1 is not an annotated tag') }
        if ((G $mmRepo tag -l) -contains 'v0.4.2') { $p.Add('bumped again') }
        if ((G1 $mmRepo rev-parse 'v0.4.1^{commit}') -ne (G1 $mmRepo rev-parse HEAD)) { $p.Add('the tag is not at HEAD') }
        if ((Get-Content $manifestPath -Raw | ConvertFrom-Json).modManager.tag -ne 'v0.4.1') { $p.Add('the manifest does not name v0.4.1') }
    }
    Step 'prepare: a repo tagged newer than a stale manifest at HEAD is not bumped again and the manifest is updated' {
        param($p)
        Add-Change $wpRepo 'f.txt' "### Fixed`n`n- A waypoint bug.`n`nFor players: a waypoint bug is fixed."
        Prep
        Expect $p 0 @('prepared ')
        if ((Mod-Json $wpRepo).version -ne '0.2.2') { $p.Add('waypoints is not 0.2.2') }
        # make the manifest stale again
        Write-Text $manifestPath ([IO.File]::ReadAllText($manifestPath).Replace('"tag": "v0.2.2"', '"tag": "v0.2.1"'))
        Commit-All $ws 'stale manifest'
        $tags = (G $wpRepo tag -l) -join ','
        Prep
        Expect $p 0 @('already tagged') @('refused')
        if ((G $wpRepo tag -l) -join ',' -ne $tags) { $p.Add('tags changed') }
        if ((Mod-Json $wpRepo).version -ne '0.2.2') { $p.Add('waypoints bumped again') }
        if ((Get-Content $manifestPath -Raw | ConvertFrom-Json).mods[1].tag -ne 'v0.2.2') { $p.Add('the manifest was not updated to v0.2.2') }
    }
    Step 'prepare: a manifest without a single tag entry for a changed repo is refused before anything changes' {
        param($p)
        Add-Change $clockRepo 'g.txt' "### Fixed`n`n- X.`n`nFor players: x."
        $orig = [IO.File]::ReadAllText($manifestPath)
        Write-Text $manifestPath ($orig.Replace('"repo": "mods/hud-clock", "tag"', '"repo": "mods/hud-clock",  "version": 1, "tag"'))
        Commit-All $ws 'odd manifest'
        $s = Snap
        Prep
        Expect $p 1 @('refused: manifest: no single tag entry for mods/hud-clock')
        if ((Snap) -ne $s) { $p.Add('something changed') }
    }
}
finally {
    Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
}
Write-Host ''
Write-Host "$($script:total - $script:failed) of $($script:total) steps passed"
if ($script:failed) { exit 1 }
exit 0
