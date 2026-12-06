#Requires -Version 7.5
# Windows-only: builds the Windows installer exe (.NET SDK csc, Windows Defender scan)
<#
.SYNOPSIS
  Builds the base pack base-<version>.zip (UE4SS + BPModLoaderMod + Nucleus + the Mod Manager), the installer
  executable Install-NNMods.exe (which carries that zip) and their index entries.
.DESCRIPTION
  base-pack.ps1 -Tag v<version> -NucleusZip <nucleus-x.y.z.zip> -ModManagerZip <mod-manager-x.y.z.zip>:
    1. refuses unless -Repo (default: the workspace holding this script) is the root of a git repo and
       -Tag is v<semver> and a tag there; an earlier run's base-<version>.zip and .entry.json,
       base-installer-<version>/ and base-installer-<version>.entry.json in -OutDir are deleted at once, so a
       refusal leaves none of them behind;
    2. reads base-pack/ at the tag (git archive, not the working tree): base.json (id nuclearnightmare-community.base, name,
       version = the tag without "v", repo <owner>/<name>, license string or null, game {version, build},
       ue4ss {tag = the pinned build, zip_sha256, files {<zip path>: <sha256>}}), README.txt and the installer
       Install-NNMods.ps1, whose $PinnedDwmapi / $PinnedUe4ssDll constants must equal base.json's recorded
       dwmapi.dll / ue4ss/UE4SS.dll hashes and whose "# BEGIN modid" .. "# END modid" block must equal
       tools/release/modid.ps1's (the id normalizer, inlined because the exe runs the script alone), and (unless
       -NoInstallerExe) the launcher Install-NNMods.cs;
    3. checks the official UE4SS zip (-Ue4ssZip): its SHA-256 is zip_sha256, its file entries are exactly
       the recorded ones (dwmapi.dll or ue4ss/...), each with its recorded SHA-256; its ue4ss/Mods/mods.txt
       has "BPModLoaderMod : 1" and "Keybinds : 1" and no Nucleus line; ue4ss/Mods/BPModLoaderMod/ holds files;
    4. checks the Nucleus release zip from release.ps1 (-NucleusZip): only files under
       NuclearNightmare/Binaries/Win64/ue4ss/Mods/Nucleus/ plus NuclearNightmare/Content/Paks/LogicMods/Nucleus.pak;
       mod.json, dlls/main.dll and the pak present; no UE4SS.dll or dwmapi.dll; mod.json id nuclearnightmare-community.nucleus (through the id normalizer), name
       Nucleus, semver version, ue4ss = the pinned build, game = base.json game;
    5. checks the Mod Manager release zip from release.ps1 (-ModManagerZip): only files under
       NuclearNightmare/Binaries/Win64/ue4ss/Mods/ModManager/, mod.json and Scripts/main.lua among them; no
       pak, UE4SS.dll or dwmapi.dll; mod.json id nuclearnightmare-community.mod-manager (through the id
       normalizer), name ModManager, semver version, a valid scope, ue4ss = the pinned build, game = base.json
       game, and dependsOn exactly one entry, Nucleus, whose range (>=x.y.z or ^x.y.z, both "at least x.y.z"
       as core's rule reads them; any other form is refused as unsupported) the Nucleus zip's version meets;
    6. writes <OutDir>/base-<version>.zip (layout of packages.md: UE4SS under NuclearNightmare/Binaries/Win64/,
       bytes unchanged except mods.txt, which gets "Nucleus : 1" and "ModManager : 1" as its first lines;
       ue4ss/LICENSE also as LICENSES/UE4SS-LICENSE.txt; Nucleus and the Mod Manager at their own paths;
       Install-NNMods.ps1 at the root, bytes unchanged; README.txt from the template, CRLF, with the script's
       SHA-256 for {{SCRIPT_SHA256}}; sorted, every entry's time the tag commit's committer time) and
       <OutDir>/base-<version>.entry.json (the form index.ps1 add takes, kind "base"; contains lists Nucleus,
       then the Mod Manager). The README can't hold the exe's SHA-256 (the exe carries the README): that is on
       the release page and in the installer entry; a template still holding {{INSTALLER_EXE}} is refused;
    7. unless -NoInstallerExe, after the zip: compiles Install-NNMods.exe from Install-NNMods.cs with the .NET
       SDK's Roslyn (<sdk dir>\<dotnet --version>\Roslyn\bincore\csc.dll, resolved in -Repo so its global.json
       applies) against the in-box .NET Framework 4 (mscorlib, System, System.Drawing, System.Windows.Forms; a
       console exe; -deterministic: the same inputs give the same bytes), embedding the tagged
       Install-NNMods.ps1 bytes unchanged and the finished zip's bytes as resource base-<version>.zip; then
       scans it with Windows Defender (MpCmdRun.exe -Scan -ScanType 3 -File <exe> -DisableRemediation;
       -MpCmdRun <path> replaces %ProgramFiles%\Windows Defender\MpCmdRun.exe). Exit 0 with the file unchanged
       is "defender: no threats found"; exit 2 (a threat), another exit code, a missing scanner or a changed or
       removed file is refused. It writes <OutDir>/base-installer-<version>/Install-NNMods.exe and
       <OutDir>/base-installer-<version>.entry.json (kind "installer", id
       nuclearnightmare-community.base-installer, for_base = version). File names use the ids' mod parts (base,
       base-installer); the asset name Install-NNMods.exe never changes. Prints them, with two "contains:"
       lines: Nucleus, then the Mod Manager.
    8. always: the Linux and Steam Deck installer, <OutDir>/nn-mods-install.sh (tools/release/linux/, LF) and
       <OutDir>/nn-mods-install_<version>_all.deb (linux/build-deb.py on a Python 3 from PATH, --mtime the tag
       commit's time, so the same inputs give the same bytes). Printed as linux-installer:, linux-installer-sha256:,
       linux-deb: and linux-deb-sha256: after size:. Not catalog packages; prepare.ps1 hands them out with the zip.

  Dev path: -Dev <commit> (7-40 hex digits of a commit in -Repo) instead of -Tag builds from an untagged commit. base.json's
  version at that commit is taken as is and the dev version <base.json version>-dev.<sha7> goes in every file name, the
  README, the zip's installer, the .deb and both entries (the entries' versions also carry "devBuild": "<full commit>");
  the outputs go to <workspace>\build\dev (never build\release; an -OutDir in a build\release folder is refused).
  index.ps1 add and verify.ps1 refuse them, so they can never be published; the kit's make-zip.ps1 takes such a base
  pack only with -DevBasePack. -NucleusZip and -ModManagerZip can be dev builds of release.ps1 -Dev.

  Never pushes, uploads, tags or fetches anything, never launches the game.
  Exit 0 on success, 1 on any refusal with one line "refused: <reason>"; a refusal leaves no zip or entry
  file behind. Rules: _bmad-output/specs/spec-distribution-v0/packages.md, index-format.md and
  release-process.md.
.EXAMPLE
  ./tools/release/base-pack.ps1 -Tag v0.1.0 -NucleusZip build/release/nucleus-0.22.0.zip -ModManagerZip build/release/mod-manager-0.4.0.zip
.EXAMPLE
  ./tools/release/base-pack.ps1 -Tag v0.1.0 -NucleusZip build/release/nucleus-0.22.0.zip -ModManagerZip build/release/mod-manager-0.4.0.zip -NoInstallerExe
#>
param(
    [string] $Tag,
    [string] $Dev,
    [string] $NucleusZip,
    [string] $ModManagerZip,
    [string] $Repo,
    [string] $Ue4ssZip,
    [string] $OutDir,
    [string] $GitHubRepo,
    [string] $NexusUrl,
    [switch] $NoInstallerExe,
    [string] $MpCmdRun
)
$ErrorActionPreference = 'Stop'
# The id normalizer (ConvertTo-ModId) and helpers; its marked block is also inlined in Install-NNMods.ps1.
$ModIdScript = Join-Path $PSScriptRoot 'modid.ps1'
. $ModIdScript

# Same rules as verify.ps1, index.ps1 and release.ps1 (keep them in step).
$RepoRx = '^[A-Za-z0-9-]+/(?!\.\.?\z)[A-Za-z0-9._-]+\z'
$SemverRx = '^(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)(-[0-9A-Za-z.-]+)?(\+[0-9A-Za-z.-]+)?\z'
$ShaRx = '^[0-9a-fA-F]{64}\z'
$PinnedUe4ss = 'v3.0.1-1181-g83330635'
$Forbidden = 'UE4SS.dll', 'dwmapi.dll'
$BaseId = 'nuclearnightmare-community.base'
$CoreId = 'nuclearnightmare-community.nucleus'
$MmId = 'nuclearnightmare-community.mod-manager'
$Win64 = 'NuclearNightmare/Binaries/Win64'
$NucleusDir = "$Win64/ue4ss/Mods/Nucleus/"
$NucleusPak = 'NuclearNightmare/Content/Paks/LogicMods/Nucleus.pak'
$MmDir = "$Win64/ue4ss/Mods/ModManager/"
# No {{INSTALLER_EXE}}: the exe carries the zip, so the zip's README can't name the exe's SHA-256.
$Placeholders = 'VERSION', 'NUCLEUS_VERSION', 'MODMANAGER_VERSION', 'UE4SS', 'GAME', 'FILES', 'SCRIPT_SHA256'
$InstallerId = 'nuclearnightmare-community.base-installer'
$InstallerName = 'Nuclear Nightmare installer'
$ExeName = 'Install-NNMods.exe'   # part of the assembly identity, so of its bytes: never versioned

class Refusal : Exception { Refusal([string] $message) : base($message) {} }
function Refuse([string] $message) { throw [Refusal]::new($message) }

function FullPath([string] $p) { $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($p) }
function Has($obj, [string] $name) { $obj -is [Management.Automation.PSCustomObject] -and $obj.PSObject.Properties.Name -ccontains $name }
function Now { [datetime]::UtcNow.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [Globalization.CultureInfo]::InvariantCulture) }
function Say([string] $line) { [Console]::Error.WriteLine($line) }   # progress for people; stdout stays parseable
function Sha([byte[]] $bytes) { [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($bytes)).ToLowerInvariant() }
function IsStr($v) { $v -is [string] -and $v }

function Parse-Json([byte[]] $bytes, [string] $what) {
    try {
        $text = [Text.UTF8Encoding]::new($false, $true).GetString($bytes).TrimStart([char]0xFEFF)
        $o = $text | ConvertFrom-Json -DateKind String -Depth 64 -NoEnumerate
    } catch { Refuse "$what is not valid JSON" }
    if ($o -isnot [Management.Automation.PSCustomObject]) { Refuse "$what is not a JSON object" }
    $o
}
function Write-Json([string] $path, $obj) {
    Set-Content -LiteralPath $path -Value ($obj | ConvertTo-Json -Depth 64) -Encoding utf8NoBOM
}

# Runs git; returns its stdout lines. On a non-zero exit refuses with $why (or returns $null with -Soft).
function Invoke-Git([string] $dir, [string[]] $argv, [string] $why, [switch] $Soft) {
    $out = @(& git -C $dir @argv 2>$null)
    if ($LASTEXITCODE -ne 0) { if ($Soft) { return $null }; Refuse $why }
    , $out
}

# Reads a zip's file entries (names ending in / are folders, not files) into an ordered map path -> bytes.
# Refuses unsafe or duplicate paths.
function Read-Zip([string] $path, [string] $what) {
    $files = [ordered]@{}
    $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    try { $z = [IO.Compression.ZipFile]::OpenRead($path) } catch { Refuse "$what is not a readable zip: $path" }
    try {
        foreach ($e in $z.Entries) {
            $n = $e.FullName
            if ($n.EndsWith('/')) { continue }
            $segs = $n.Split('/')
            if ($n.Contains('\') -or $n.StartsWith('/') -or $n.Contains(':') -or ($segs | Where-Object { $_ -in '', '.', '..' })) {
                Refuse "$what has an unsafe path: $n"
            }
            if (-not $seen.Add($n)) { Refuse "$what lists $n more than once" }
            $s = $e.Open()
            try { $ms = [IO.MemoryStream]::new(); $s.CopyTo($ms) } finally { $s.Dispose() }
            $files[$n] = $ms.ToArray()
        }
    } finally { $z.Dispose() }
    $files
}

# "Name : 1" lines of a mods.txt; returns @{ Name = value } (last one wins), names compared ignoring case.
function Get-ModLines([string] $text) {
    $m = [Collections.Generic.Dictionary[string, string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($line in $text -split "`r?`n") {
        $t = $line.Trim()
        if (-not $t -or $t.StartsWith(';')) { continue }
        $i = $t.IndexOf(':')
        if ($i -lt 0) { continue }
        $m[$t.Substring(0, $i).Trim()] = $t.Substring($i + 1).Trim()
    }
    $m
}

# Semver precedence: -1, 0 or 1 (build metadata ignored).
function Compare-Semver([string] $a, [string] $b) {
    $ma = [regex]::Match($a, $SemverRx); $mb = [regex]::Match($b, $SemverRx)
    for ($i = 1; $i -le 3; $i++) {
        $c = [Numerics.BigInteger]::Parse($ma.Groups[$i].Value).CompareTo([Numerics.BigInteger]::Parse($mb.Groups[$i].Value))
        if ($c -ne 0) { return [Math]::Sign($c) }
    }
    $pa = $ma.Groups[4].Value; $pb = $mb.Groups[4].Value
    if (-not $pa -and -not $pb) { return 0 }
    if (-not $pa) { return 1 }
    if (-not $pb) { return -1 }
    $sa = $pa.Substring(1).Split('.'); $sb = $pb.Substring(1).Split('.')
    for ($i = 0; $i -lt [Math]::Min($sa.Count, $sb.Count); $i++) {
        $x = $sa[$i]; $y = $sb[$i]
        $nx = $x -match '^\d+\z'; $ny = $y -match '^\d+\z'
        if ($nx -and $ny) { $c = [Numerics.BigInteger]::Parse($x).CompareTo([Numerics.BigInteger]::Parse($y)) }
        elseif ($nx) { return -1 } elseif ($ny) { return 1 } else { $c = [string]::CompareOrdinal($x, $y) }
        if ($c -ne 0) { return [Math]::Sign($c) }
    }
    [Math]::Sign($sa.Count - $sb.Count)
}

# Compiles Install-NNMods.exe in $dir (a new, empty folder) from the tagged launcher source, with the tagged
# script embedded unchanged as resource "Install-NNMods.ps1" and the finished base zip ($zip) as resource
# $zipName. Returns @{ Path; Bytes; Built }.
function Build-Exe([string] $dir, [byte[]] $cs, [byte[]] $ps1, [string] $version, [string] $zip, [string] $zipName) {
    $dotnet = Get-Command dotnet -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $dotnet) { Refuse 'dotnet (the .NET SDK) is not on PATH; it compiles Install-NNMods.exe (install the .NET SDK, or pass -NoInstallerExe)' }
    # In -Repo, so a global.json there picks the SDK.
    Push-Location -LiteralPath $Repo
    try {
        $verOut = @(& $dotnet.Source --version 2>&1 | ForEach-Object { "$_".Trim() } | Where-Object { $_ })
        $verCode = $LASTEXITCODE
        $sdks = @(& $dotnet.Source --list-sdks 2>$null | ForEach-Object { "$_".Trim() })
    } finally { Pop-Location }
    if ($verCode -ne 0 -or $verOut.Count -ne 1 -or $verOut[0] -cnotmatch '^\d+\.\d+\.\d+\S*\z') {
        Refuse "dotnet --version in $Repo failed (exit $verCode): $($verOut -join ' | ')"
    }
    $sdk = $verOut[0]
    $sdkDir = $null
    foreach ($l in $sdks) { if ($l -cmatch '^(\S+) \[(.+)\]\z' -and $Matches[1] -ceq $sdk) { $sdkDir = $Matches[2] } }
    if (-not $sdkDir) { Refuse "dotnet --list-sdks does not list the SDK $sdk that dotnet --version names in $Repo" }
    $csc = Join-Path $sdkDir "$sdk\Roslyn\bincore\csc.dll"
    if (-not (Test-Path -LiteralPath $csc -PathType Leaf)) { Refuse "the .NET SDK $sdk has no Roslyn compiler: $csc not found" }
    $fw = Join-Path $env:WINDIR 'Microsoft.NET\Framework64\v4.0.30319'
    $refs = 'mscorlib.dll', 'System.dll', 'System.Drawing.dll', 'System.Windows.Forms.dll'
    foreach ($r in $refs) {
        if (-not (Test-Path -LiteralPath (Join-Path $fw $r) -PathType Leaf)) { Refuse ".NET Framework 4 reference not found: $(Join-Path $fw $r)" }
    }
    $cscOut = @(& $dotnet.Source $csc -version 2>&1 | ForEach-Object { "$_".Trim() } | Where-Object { $_ })
    if ($LASTEXITCODE -ne 0 -or -not $cscOut.Count) { Refuse "the compiler $csc did not report its version (exit $LASTEXITCODE): $($cscOut -join ' | ')" }
    $cscVer = $cscOut[0].Split(' ')[0]

    $m = [regex]::Match($version, $SemverRx)
    $parts = @(1..3 | ForEach-Object { [long]$m.Groups[$_].Value })
    if ($parts | Where-Object { $_ -gt 65535 }) { Refuse "version $version has a part above 65535, which a Windows file version can't hold" }
    $info = @(
        '// Generated by tools/release/base-pack.ps1.'
        '[assembly: System.Reflection.AssemblyTitle("Nuclear Nightmare mod installer")]'
        '[assembly: System.Reflection.AssemblyProduct("Nuclear Nightmare mod installer")]'
        "[assembly: System.Reflection.AssemblyFileVersion(""$($parts -join '.').0"")]"
        "[assembly: System.Reflection.AssemblyInformationalVersion(""$version"")]"
    ) -join "`r`n"
    $srcCs = Join-Path $dir 'Install-NNMods.cs'
    $infoCs = Join-Path $dir 'AssemblyInfo.cs'
    $script = Join-Path $dir 'Install-NNMods.ps1'
    $exe = Join-Path $dir $ExeName
    [IO.File]::WriteAllBytes($srcCs, $cs)
    [IO.File]::WriteAllText($infoCs, "$info`r`n", [Text.UTF8Encoding]::new($false))
    [IO.File]::WriteAllBytes($script, $ps1)
    # A console exe (not winexe): typed use keeps its console output and shells wait for it; the window hides a
    # console only it owns.
    $argv = @('-nologo', '-noconfig', '-nostdlib', '-deterministic', '-debug-', '-optimize+', '-target:exe', '-platform:anycpu') +
        @($refs | ForEach-Object { "-r:$(Join-Path $fw $_)" }) +
        @("-resource:$script,Install-NNMods.ps1", "-resource:$zip,$zipName", "-pathmap:$dir=/src", "-out:$exe", $srcCs, $infoCs)
    $out = @(& $dotnet.Source $csc @argv 2>&1 | ForEach-Object { "$_".Trim() } | Where-Object { $_ })
    $code = $LASTEXITCODE
    if ($code -ne 0 -or -not (Test-Path -LiteralPath $exe -PathType Leaf)) {
        $errs = @($out | Where-Object { $_ -match '\berror\b' })
        if (-not $errs.Count) { $errs = $out }
        $errs = @($errs | ForEach-Object { $_.Replace("$dir\", '').Replace('/src/', '') })
        Refuse "base-pack/Install-NNMods.cs does not compile (csc $cscVer, exit $code): $($errs -join ' | ')"
    }
    @{ Path = $exe; Bytes = [IO.File]::ReadAllBytes($exe); Built = "csc $cscVer (.NET SDK $sdk)" }
}

# The command (and leading arguments) of a Python 3 that runs: python3, python or the py launcher, else refuses.
function Find-Python {
    foreach ($c in @(@('python3'), @('python'), @('py', '-3'))) {
        $cmd = Get-Command $c[0] -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        if (-not $cmd) { continue }
        $a = @($c[1..($c.Count)] | Where-Object { $_ }) + @('-c', 'import sys; print(sys.version_info[0])')
        $out = & $cmd.Source @a 2>$null
        if ($LASTEXITCODE -eq 0 -and "$out".Trim() -eq '3') { return @($cmd.Source) + @($c[1..($c.Count)] | Where-Object { $_ }) }
    }
    Refuse 'python 3 is not on PATH; it builds the Linux .deb (nn-mods-install_<version>_all.deb)'
}

# Scans the built exe with Windows Defender; returns the "defender:" line's text or refuses.
function Scan-Exe([string] $exe, [string] $sha) {
    $scanner = if ($MpCmdRun) { FullPath $MpCmdRun } else { Join-Path $env:ProgramFiles 'Windows Defender\MpCmdRun.exe' }
    if (-not (Test-Path -LiteralPath $scanner -PathType Leaf)) { Refuse "Windows Defender's scanner not found: $scanner (pass -MpCmdRun <path>, or release the script only with -NoInstallerExe)" }
    Say "scan: $scanner -Scan -ScanType 3 -File $exe -DisableRemediation"
    $lines = @(& $scanner -Scan -ScanType 3 -File $exe -DisableRemediation 2>&1 | ForEach-Object { "$_".Trim() } | Where-Object { $_ })
    $code = $LASTEXITCODE
    $text = $lines -join ' | '
    if ($code -eq 2) { Refuse "Windows Defender flagged $ExeName`: $text; release the script only with -NoInstallerExe" }
    if ($code -ne 0) { Refuse "Windows Defender's scan of $ExeName failed (MpCmdRun exit $code): $text" }
    if (-not (Test-Path -LiteralPath $exe -PathType Leaf)) { Refuse "$ExeName is gone after the Windows Defender scan (exit 0): $text" }
    $after = Sha ([IO.File]::ReadAllBytes($exe))
    if ($after -cne $sha) { Refuse "$ExeName changed during the Windows Defender scan (SHA-256 $sha, now $after)" }
    $sig = $null
    if (-not $MpCmdRun) { try { $sig = (Get-MpComputerStatus -ErrorAction Stop).AntivirusSignatureVersion } catch { } }
    if ($sig) { "no threats found (signatures $sig)" } else { 'no threats found' }
}

$workspace = Split-Path (Split-Path $PSScriptRoot)
$partials = [Collections.Generic.List[string]]::new()
$moved = [Collections.Generic.List[string]]::new()
$temps = [Collections.Generic.List[string]]::new()
$outDirs = [Collections.Generic.List[string]]::new()
$exitCode = 1
try {
    Add-Type -AssemblyName System.IO.Compression.FileSystem

    # --- inputs ----------------------------------------------------------------------------------------
    if ($Tag -and $Dev) { Refuse '-Tag and -Dev are mutually exclusive' }
    if (-not $Tag -and -not $Dev) { Refuse '-Tag v<version> (or -Dev <commit>) is required' }
    if ($Dev -and $Dev -cnotmatch '^[0-9a-f]{7,40}\z') { Refuse "-Dev '$Dev' is not 7-40 lowercase hex digits of a commit" }
    if (-not $NucleusZip) { Refuse '-NucleusZip <nucleus-x.y.z.zip from release.ps1> is required' }
    if (-not $ModManagerZip) { Refuse '-ModManagerZip <mod-manager-x.y.z.zip from release.ps1> is required' }
    $Repo = if ($Repo) { FullPath $Repo } else { $workspace }
    if (-not (Test-Path -LiteralPath $Repo -PathType Container)) { Refuse "-Repo is not a folder: $Repo" }
    $prefix = Invoke-Git $Repo @('rev-parse', '--show-prefix') "-Repo is not a git repo: $Repo"
    if ("$prefix".Trim()) { Refuse "-Repo is not the root of its git repo (it is $("$prefix".Trim()) inside one): $Repo" }
    if (-not $Dev -and ($Tag -cnotmatch '^v(.+)\z' -or $Matches[1] -cnotmatch $SemverRx)) { Refuse "-Tag '$Tag' is not v<semver>" }
    $version = if ($Dev) { $null } else { $Tag.Substring(1) }   # a dev build's version is known once base.json is read
    $OutDir = if ($OutDir) { FullPath $OutDir } elseif ($Dev) { Join-Path $workspace 'build\dev' } else { Join-Path $workspace 'build\release' }
    if ($Dev) {
        $roots = @($workspace)
        if (Test-Path -LiteralPath (Join-Path $workspace '.git')) {
            $mainRoot = (Invoke-Git $workspace @('worktree', 'list', '--porcelain') "git worktree list failed in $workspace")[0] -replace '^worktree ', ''
            $roots += [IO.Path]::GetFullPath($mainRoot)
        }
        foreach ($r in $roots) {
            $rel = [IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetFullPath((Join-Path $r 'build\release')))
            $o = [IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetFullPath($OutDir))
            if ($o -ieq $rel -or $o.StartsWith($rel + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase)) {
                Refuse "-Dev outputs never go to build\release ($OutDir); use build\dev or another folder"
            }
        }
        $commit = Invoke-Git $Repo @('rev-parse', '--verify', '--quiet', "$Dev^{commit}") '' -Soft
        if (-not $commit) { Refuse "-Dev $Dev is not a commit in $Repo" }
        $commit = "$($commit[0])".Trim()
        $devSuffix = "-dev.$($commit.Substring(0, 7))"
        $Tag = "dev-$($commit.Substring(0, 7))"   # names messages only; replaced by v<dev version> once base.json is read
    }
    if ($Dev) {
        # base.json's version at the commit (read again below, from the same archive, for the full checks).
        $bj = & git -C $Repo -c core.autocrlf=false show "${commit}:base-pack/base.json" 2>$null
        if ($LASTEXITCODE -ne 0) { Refuse "no base-pack/base.json at commit $commit in $Repo" }
        $bv = try { ("$($bj -join "`n")" | ConvertFrom-Json).version } catch { $null }
        if ($bv -isnot [string] -or $bv -cnotmatch $SemverRx) { Refuse "base.json at commit $commit has no semver version" }
        $baseVersion = $bv
        $version = "$bv$devSuffix"
        $Tag = "v$version"
    }
    # Outputs of an earlier run go now, so a refusal leaves no zip or entry behind.
    # File names use the ids' mod parts (mod-ids.md, "File names").
    $basePart = Get-ModPart $BaseId
    $instPart = Get-ModPart $InstallerId
    $zipFile = Join-Path $OutDir "$basePart-$version.zip"
    $entryFile = Join-Path $OutDir "$basePart-$version.entry.json"
    $exeDir = Join-Path $OutDir "$instPart-$version"
    $exeFile = Join-Path $exeDir $ExeName
    $instEntryFile = Join-Path $OutDir "$instPart-$version.entry.json"
    $shFile = Join-Path $OutDir 'nn-mods-install.sh'
    $debFile = Join-Path $OutDir "nn-mods-install_${version}_all.deb"
    Remove-Item -LiteralPath $zipFile, $entryFile, $instEntryFile, $shFile, $debFile -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $exeDir -Recurse -Force -ErrorAction SilentlyContinue
    foreach ($o in $zipFile, $entryFile, $exeDir, $instEntryFile, $shFile, $debFile) {
        if (Test-Path -LiteralPath $o) { Refuse "could not delete the earlier output $o" }
    }

    if (-not $Dev) {
        $commit = Invoke-Git $Repo @('rev-parse', '--verify', '--quiet', "refs/tags/$Tag^{commit}") '' -Soft
        if (-not $commit) { Refuse "-Tag $Tag is not a tag in $Repo" }
        $commit = "$($commit[0])".Trim()
    }
    $commitTime = [long]"$((Invoke-Git $Repo @('log', '-1', '--format=%ct', $commit) "git log failed in $Repo")[0])".Trim()
    if ($GitHubRepo -and $GitHubRepo -cnotmatch $RepoRx) { Refuse "-GitHubRepo '$GitHubRepo' is not <owner>/<name>" }
    $Ue4ssZip = if ($Ue4ssZip) { FullPath $Ue4ssZip } else { Join-Path $workspace "tools\_downloads\ue4ss-1181-g83330635\UE4SS_$PinnedUe4ss.zip" }
    if (-not (Test-Path -LiteralPath $Ue4ssZip -PathType Leaf)) { Refuse "UE4SS zip not found: $Ue4ssZip" }
    $NucleusZip = FullPath $NucleusZip
    if (-not (Test-Path -LiteralPath $NucleusZip -PathType Leaf)) { Refuse "-NucleusZip not found: $NucleusZip" }
    $ModManagerZip = FullPath $ModManagerZip
    if (-not (Test-Path -LiteralPath $ModManagerZip -PathType Leaf)) { Refuse "-ModManagerZip not found: $ModManagerZip" }

    # --- base-pack/ at the tag --------------------------------------------------------------------------
    $src = Join-Path ([IO.Path]::GetTempPath()) "base-pack-src-$([guid]::NewGuid().ToString('N')).zip"
    $temps.Add($src)
    Say "read: base-pack/ at $Tag ($commit)"
    $null = & git -C $Repo -c core.autocrlf=false archive --format=zip --output $src $commit -- base-pack 2>&1
    if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $src -PathType Leaf)) { Refuse "no base-pack/ folder at $Tag in $Repo" }
    $baseFiles = Read-Zip $src 'the base-pack/ archive'
    if (-not $baseFiles.Contains('base-pack/base.json')) { Refuse "no base-pack/base.json at $Tag in $Repo" }
    if (-not $baseFiles.Contains('base-pack/README.txt')) { Refuse "no base-pack/README.txt at $Tag in $Repo" }
    if (-not $baseFiles.Contains('base-pack/Install-NNMods.ps1')) { Refuse "no base-pack/Install-NNMods.ps1 at $Tag in $Repo" }
    if (-not $NoInstallerExe -and -not $baseFiles.Contains('base-pack/Install-NNMods.cs')) {
        Refuse "no base-pack/Install-NNMods.cs at $Tag in $Repo (it builds Install-NNMods.exe; or pass -NoInstallerExe)"
    }
    $base = Parse-Json $baseFiles['base-pack/base.json'] 'base-pack/base.json'

    foreach ($f in 'id', 'name', 'version', 'repo') {
        if (-not (Has $base $f) -or -not (IsStr $base.$f)) { Refuse "base.json field ${f}: missing or not a non-empty string" }
    }
    if ((ConvertTo-ModId $base.id).Id -cne $BaseId) { Refuse "base.json field id: '$($base.id)' is not $BaseId" }
    if ($Dev) { if ($base.version -cne $baseVersion) { Refuse "base.json version $($base.version) is not the $baseVersion read at the start" } }
    elseif ($base.version -cne $version) { Refuse "base.json version $($base.version) does not match tag $Tag (version $version)" }
    if ($base.repo -cnotmatch $RepoRx) { Refuse "base.json field repo: '$($base.repo)' is not <owner>/<name>" }
    if (-not (Has $base 'license')) { Refuse 'base.json field license: missing (a string or null)' }
    if ($null -ne $base.license -and -not (IsStr $base.license)) { Refuse 'base.json field license: not a non-empty string or null' }
    if (-not (Has $base 'game') -or -not (Has $base.game 'version') -or -not (Has $base.game 'build') -or
        -not (IsStr $base.game.version) -or -not (IsStr $base.game.build)) {
        Refuse 'base.json field game: missing or not {version, build} non-empty strings'
    }
    if (-not (Has $base 'ue4ss') -or $base.ue4ss -isnot [Management.Automation.PSCustomObject]) { Refuse 'base.json field ue4ss: missing or not an object' }
    $u = $base.ue4ss
    if (-not (Has $u 'tag') -or $u.tag -cne $PinnedUe4ss) { Refuse "base.json field ue4ss.tag: '$(if (Has $u 'tag') { $u.tag })' is not the pinned $PinnedUe4ss" }
    if (-not (Has $u 'zip_sha256') -or $u.zip_sha256 -isnot [string] -or $u.zip_sha256 -cnotmatch $ShaRx) { Refuse 'base.json field ue4ss.zip_sha256: missing or not 64 hex digits' }
    if (-not (Has $u 'files') -or $u.files -isnot [Management.Automation.PSCustomObject]) { Refuse 'base.json field ue4ss.files: missing or not an object' }
    $recorded = [Collections.Generic.Dictionary[string, string]]::new([StringComparer]::Ordinal)
    foreach ($p in $u.files.PSObject.Properties) {
        if ($p.Value -isnot [string] -or $p.Value -cnotmatch $ShaRx) { Refuse "base.json field ue4ss.files[$($p.Name)]: not 64 hex digits" }
        if ($p.Name -cne 'dwmapi.dll' -and -not $p.Name.StartsWith('ue4ss/', [StringComparison]::Ordinal)) {
            Refuse "base.json field ue4ss.files: $($p.Name) is not dwmapi.dll or under ue4ss/"
        }
        $recorded[$p.Name] = $p.Value.ToLowerInvariant()
    }
    if (-not $recorded.Count) { Refuse 'base.json field ue4ss.files: empty' }

    # The installer's pinned-hash constants must be base.json's (it refuses packs whose UE4SS differs).
    try { $installer = [Text.UTF8Encoding]::new($false, $true).GetString($baseFiles['base-pack/Install-NNMods.ps1']) }
    catch { Refuse 'base-pack/Install-NNMods.ps1 is not UTF-8 text' }
    # Windows PowerShell 5.1 reads a .ps1 without BOM as ANSI: only ASCII survives there unchanged.
    $ib = $baseFiles['base-pack/Install-NNMods.ps1']
    for ($i = 0; $i -lt $ib.Length; $i++) {
        if ($ib[$i] -ge 0x80) {
            $line = 1; for ($j = 0; $j -lt $i; $j++) { if ($ib[$j] -eq 10) { $line++ } }
            Refuse "base-pack/Install-NNMods.ps1 line $line has a non-ASCII byte (Windows PowerShell 5.1 would misread it)"
        }
    }
    foreach ($c in @(@('PinnedDwmapi', 'dwmapi.dll'), @('PinnedUe4ssDll', 'ue4ss/UE4SS.dll'))) {
        $found = [regex]::Matches($installer, '(?m)^\$' + $c[0] + '[ \t]*=[ \t]*''([^''\r\n]*)''')
        if ($found.Count -ne 1) { Refuse "base-pack/Install-NNMods.ps1 has $($found.Count) `$$($c[0]) = '<sha256>' lines, not one" }
        if (-not $recorded.ContainsKey($c[1])) { Refuse "base.json field ue4ss.files: no $($c[1])" }
        if ($found[0].Groups[1].Value -cne $recorded[$c[1]]) {
            Refuse "base-pack/Install-NNMods.ps1 `$$($c[0]) '$($found[0].Groups[1].Value)' is not base.json's $($c[1]) SHA-256 $($recorded[$c[1]])"
        }
    }
    # The installer runs alone (the exe extracts only the script), so it carries the id normalizer inlined: its
    # marked block must equal tools/release/modid.ps1's (line endings aside, which git's autocrlf picks).
    $blockOf = {
        param([string] $text)
        $t = $text -replace "`r`n", "`n"
        $b = [regex]::Matches($t, '(?m)^# BEGIN modid$'); $e = [regex]::Matches($t, '(?m)^# END modid$')
        if ($b.Count -ne 1 -or $e.Count -ne 1 -or $e[0].Index -lt $b[0].Index) { return $null }
        $t.Substring($b[0].Index, $e[0].Index + $e[0].Length - $b[0].Index)
    }
    $canonBlock = & $blockOf ([IO.File]::ReadAllText($ModIdScript))
    if ($null -eq $canonBlock) { Refuse "tools/release/modid.ps1 has no single '# BEGIN modid' .. '# END modid' block" }
    $instBlock = & $blockOf $installer
    if ($null -eq $instBlock) { Refuse "base-pack/Install-NNMods.ps1 has no single '# BEGIN modid' .. '# END modid' block (the inlined id normalizer)" }
    if ($instBlock -cne $canonBlock) { Refuse "base-pack/Install-NNMods.ps1's '# BEGIN modid' block differs from tools/release/modid.ps1's; copy the block again" }
    $repoName = if ($GitHubRepo) { $GitHubRepo } else { $base.repo }
    $publisher = $repoName.Split('/')[0]

    # --- UE4SS zip --------------------------------------------------------------------------------------
    Say "check: UE4SS zip $Ue4ssZip"
    $zipSha = Sha ([IO.File]::ReadAllBytes($Ue4ssZip))
    if ($zipSha -cne $u.zip_sha256.ToLowerInvariant()) { Refuse "UE4SS zip SHA-256 $zipSha is not the recorded $($u.zip_sha256.ToLowerInvariant()): $Ue4ssZip" }
    $ue = Read-Zip $Ue4ssZip 'the UE4SS zip'
    foreach ($n in $ue.Keys) {
        if ($n -cne 'dwmapi.dll' -and -not $n.StartsWith('ue4ss/', [StringComparison]::Ordinal)) { Refuse "UE4SS zip file $n is not dwmapi.dll or under ue4ss/" }
        if (-not $recorded.ContainsKey($n)) { Refuse "UE4SS zip file $n is not recorded in base.json" }
    }
    foreach ($n in $recorded.Keys) { if (-not $ue.Contains($n)) { Refuse "base.json records $n, which the UE4SS zip lacks" } }
    foreach ($n in $ue.Keys) {
        $h = Sha $ue[$n]
        if ($h -cne $recorded[$n]) { Refuse "UE4SS zip file $n has SHA-256 $h, not the recorded $($recorded[$n])" }
    }
    foreach ($need in 'dwmapi.dll', 'ue4ss/UE4SS.dll', 'ue4ss/LICENSE', 'ue4ss/Mods/mods.txt') {
        if (-not $ue.Contains($need)) { Refuse "UE4SS zip has no $need" }
    }
    if (-not ($ue.Keys | Where-Object { $_.StartsWith('ue4ss/Mods/BPModLoaderMod/', [StringComparison]::Ordinal) })) { Refuse 'UE4SS zip has no files in ue4ss/Mods/BPModLoaderMod/' }
    $modsBytes = $ue['ue4ss/Mods/mods.txt']
    try { $modsText = [Text.UTF8Encoding]::new($false, $true).GetString($modsBytes) } catch { Refuse 'UE4SS zip ue4ss/Mods/mods.txt is not UTF-8 text' }
    $modLines = Get-ModLines $modsText.TrimStart([char]0xFEFF)
    if ($modLines['BPModLoaderMod'] -cne '1') { Refuse 'UE4SS zip ue4ss/Mods/mods.txt has no "BPModLoaderMod : 1" line' }
    if ($modLines['Keybinds'] -cne '1') { Refuse 'UE4SS zip ue4ss/Mods/mods.txt has no "Keybinds : 1" line' }
    if ($modLines.ContainsKey('Nucleus')) { Refuse 'UE4SS zip ue4ss/Mods/mods.txt already has a Nucleus line' }

    # --- Nucleus zip ------------------------------------------------------------------------------------
    Say "check: Nucleus zip $NucleusZip"
    $nu = Read-Zip $NucleusZip 'the Nucleus zip'
    foreach ($n in $nu.Keys) {
        $leaf = $n.Substring($n.LastIndexOf('/') + 1)
        if ($Forbidden | Where-Object { $_ -ieq $leaf }) { Refuse "Nucleus zip file $n`: the base pack takes $leaf from the UE4SS zip only" }
        if (-not $n.StartsWith($NucleusDir, [StringComparison]::Ordinal) -and $n -cne $NucleusPak) {
            Refuse "Nucleus zip file $n is not under $NucleusDir or $NucleusPak"
        }
    }
    foreach ($need in "${NucleusDir}mod.json", "${NucleusDir}dlls/main.dll", $NucleusPak) {
        if (-not $nu.Contains($need)) { Refuse "Nucleus zip has no $need" }
    }
    $nm = Parse-Json $nu["${NucleusDir}mod.json"] 'Nucleus zip mod.json'
    foreach ($f in 'id', 'name', 'version', 'ue4ss') {
        if (-not (Has $nm $f) -or -not (IsStr $nm.$f)) { Refuse "Nucleus mod.json field ${f}: missing or not a non-empty string" }
    }
    if ((ConvertTo-ModId $nm.id).Id -cne $CoreId) { Refuse "Nucleus mod.json field id: '$($nm.id)' is not $CoreId" }
    if ($nm.name -cne 'Nucleus') { Refuse "Nucleus mod.json field name: '$($nm.name)' is not Nucleus" }
    if ($nm.version -cnotmatch $SemverRx) { Refuse "Nucleus mod.json field version: '$($nm.version)' is not semver" }
    if ($sc = Test-ModScope $nm.scope) { Refuse "Nucleus mod.json field $sc" }
    if ($nm.ue4ss -cne $PinnedUe4ss) { Refuse "Nucleus mod.json field ue4ss: '$($nm.ue4ss)' is not the pinned $PinnedUe4ss" }
    if (-not (Has $nm 'game') -or -not (Has $nm.game 'version') -or -not (Has $nm.game 'build') -or
        $nm.game.version -cne $base.game.version -or $nm.game.build -cne $base.game.build) {
        $got = if (Has $nm 'game') { $nm.game | ConvertTo-Json -Compress } else { 'none' }
        Refuse "Nucleus mod.json field game: $got is not base.json's $($base.game.version) build $($base.game.build)"
    }
    $nucleusVersion = $nm.version

    # --- Mod Manager zip (base-owned, like Nucleus) -------------------------------------------------------
    Say "check: Mod Manager zip $ModManagerZip"
    $mmz = Read-Zip $ModManagerZip 'the Mod Manager zip'
    foreach ($n in $mmz.Keys) {
        $leaf = $n.Substring($n.LastIndexOf('/') + 1)
        if ($Forbidden | Where-Object { $_ -ieq $leaf }) { Refuse "Mod Manager zip file $n`: the base pack takes $leaf from the UE4SS zip only" }
        if ($leaf.EndsWith('.pak', [StringComparison]::OrdinalIgnoreCase)) { Refuse "Mod Manager zip file $n`: the Mod Manager ships no pak" }
        if (-not $n.StartsWith($MmDir, [StringComparison]::Ordinal)) { Refuse "Mod Manager zip file $n is not under $MmDir" }
    }
    foreach ($need in "${MmDir}mod.json", "${MmDir}Scripts/main.lua") {
        if (-not $mmz.Contains($need)) { Refuse "Mod Manager zip has no $need" }
    }
    $mm = Parse-Json $mmz["${MmDir}mod.json"] 'Mod Manager zip mod.json'
    foreach ($f in 'id', 'name', 'version', 'ue4ss') {
        if (-not (Has $mm $f) -or -not (IsStr $mm.$f)) { Refuse "Mod Manager mod.json field ${f}: missing or not a non-empty string" }
    }
    if ((ConvertTo-ModId $mm.id).Id -cne $MmId) { Refuse "Mod Manager mod.json field id: '$($mm.id)' is not $MmId" }
    if ($mm.name -cne 'ModManager') { Refuse "Mod Manager mod.json field name: '$($mm.name)' is not ModManager" }
    if ($mm.version -cnotmatch $SemverRx) { Refuse "Mod Manager mod.json field version: '$($mm.version)' is not semver" }
    if ($sc = Test-ModScope $mm.scope) { Refuse "Mod Manager mod.json field $sc" }
    if ($mm.ue4ss -cne $PinnedUe4ss) { Refuse "Mod Manager mod.json field ue4ss: '$($mm.ue4ss)' is not the pinned $PinnedUe4ss" }
    if (-not (Has $mm 'game') -or -not (Has $mm.game 'version') -or -not (Has $mm.game 'build') -or
        $mm.game.version -cne $base.game.version -or $mm.game.build -cne $base.game.build) {
        $got = if (Has $mm 'game') { $mm.game | ConvertTo-Json -Compress } else { 'none' }
        Refuse "Mod Manager mod.json field game: $got is not base.json's $($base.game.version) build $($base.game.build)"
    }
    # dependsOn: exactly Nucleus, with a range the Nucleus zip meets (>=x.y.z or ^x.y.z: "at least x.y.z", core's rule).
    $deps = $null
    if (Has $mm 'dependsOn') { $deps = $mm.dependsOn }   # not through an if expression, which would unroll a one-entry array
    if ($deps -isnot [array] -or $deps.Count -ne 1) { Refuse "Mod Manager mod.json field dependsOn: not exactly one entry (Nucleus)" }
    $dep = $deps[0]
    if (-not (Has $dep 'id') -or (ConvertTo-ModId $dep.id).Id -cne $CoreId) { Refuse "Mod Manager mod.json field dependsOn: its one entry is not $CoreId" }
    $range = if (Has $dep 'version') { $dep.version } else { $null }
    if ($range -isnot [string] -or $range -cnotmatch '^(>=|\^)(.+)\z' -or $Matches[2] -cnotmatch $SemverRx) {
        Refuse "Mod Manager mod.json field dependsOn: Nucleus range '$range' is not supported (>=x.y.z or ^x.y.z)"
    }
    $need = $range.Substring($(if ($range.StartsWith('^')) { 1 } else { 2 }))
    if ((Compare-Semver $nucleusVersion $need) -lt 0) { Refuse "Mod Manager $($mm.version) needs Nucleus $range; the Nucleus zip is $nucleusVersion" }
    $mmVersion = $mm.version

    # --- README template --------------------------------------------------------------------------------
    try { $tpl = [Text.UTF8Encoding]::new($false, $true).GetString($baseFiles['base-pack/README.txt']).TrimStart([char]0xFEFF) }
    catch { Refuse 'base-pack/README.txt is not UTF-8 text' }
    foreach ($m in [regex]::Matches($tpl, '\{\{(.*?)\}\}')) {
        if ($m.Groups[1].Value -cnotin $Placeholders) { Refuse "base-pack/README.txt has an unknown placeholder $($m.Value)" }
    }
    $rest = [regex]::Replace($tpl, '\{\{(?:' + ($Placeholders -join '|') + ')\}\}', '')
    if ($rest.Contains('{{') -or $rest.Contains('}}')) { Refuse 'base-pack/README.txt has an unmatched {{ or }}' }

    # --- the zip's files --------------------------------------------------------------------------------
    $files = [Collections.Generic.Dictionary[string, byte[]]]::new([StringComparer]::OrdinalIgnoreCase)
    function Add-File([string] $path, [byte[]] $bytes) {
        if ($files.ContainsKey($path)) { Refuse "two files would go to $path in the base pack" }
        $files[$path] = $bytes
    }
    foreach ($n in $ue.Keys) {
        $zp = if ($n -ceq 'dwmapi.dll') { "$Win64/dwmapi.dll" } else { "$Win64/$n" }
        $b = $ue[$n]
        if ($n -ceq 'ue4ss/Mods/mods.txt') {
            # "Nucleus : 1" then "ModManager : 1" first; the other lines, their order and their line-ending style stay.
            $nl = if ($modsText.Contains("`r`n")) { "`r`n" } elseif ($modsText.Contains("`n")) { "`n" } else { "`r`n" }
            $bom = $modsBytes.Length -ge 3 -and $modsBytes[0] -eq 0xEF -and $modsBytes[1] -eq 0xBB -and $modsBytes[2] -eq 0xBF
            $lineBytes = [Text.Encoding]::UTF8.GetBytes("Nucleus : 1${nl}ModManager : 1$nl")
            $b = if ($bom) { [byte[]](@($modsBytes[0..2]) + $lineBytes + @($modsBytes | Select-Object -Skip 3)) } else { [byte[]](@($lineBytes) + $modsBytes) }
        }
        Add-File $zp $b
    }
    Add-File 'LICENSES/UE4SS-LICENSE.txt' $ue['ue4ss/LICENSE']
    foreach ($n in $nu.Keys) { Add-File $n $nu[$n] }
    foreach ($n in $mmz.Keys) { Add-File $n $mmz[$n] }
    Add-File 'Install-NNMods.ps1' $baseFiles['base-pack/Install-NNMods.ps1']

    $names = [string[]]@($files.Keys)
    [Array]::Sort($names, [StringComparer]::Ordinal)
    $list = ($names | ForEach-Object { "$(Sha $files[$_])  $_" }) -join "`r`n"
    $values = @{
        VERSION = $version; NUCLEUS_VERSION = $nucleusVersion; MODMANAGER_VERSION = $mmVersion; UE4SS = $PinnedUe4ss
        GAME = "$($base.game.version) (build $($base.game.build))"; FILES = $list
        SCRIPT_SHA256 = (Sha $baseFiles['base-pack/Install-NNMods.ps1'])
    }
    $text = [regex]::Replace($tpl, "`r?`n", "`r`n")
    $text = [regex]::Replace($text, '\{\{(' + ($Placeholders -join '|') + ')\}\}', { param($m) $values[$m.Groups[1].Value] })
    Add-File 'README.txt' ([Text.UTF8Encoding]::new($false).GetBytes($text))
    $names = [string[]]@($files.Keys)
    [Array]::Sort($names, [StringComparer]::Ordinal)

    # --- zip and entry ----------------------------------------------------------------------------------
    $null = New-Item -ItemType Directory -Force $OutDir
    $zipTmp = "$zipFile.partial"
    $entryTmp = "$entryFile.partial"
    $partials.Add($zipTmp); $partials.Add($entryTmp)
    Remove-Item -LiteralPath $zipTmp, $entryTmp -Force -ErrorAction SilentlyContinue

    # Zip (DOS) times have no time zone and 2-second steps: this writes the commit's UTC clock time.
    $stamp = [DateTimeOffset]::FromUnixTimeSeconds($commitTime)
    $fs = [IO.File]::Open($zipTmp, [IO.FileMode]::CreateNew)
    try {
        $za = [IO.Compression.ZipArchive]::new($fs, [IO.Compression.ZipArchiveMode]::Create, $true)
        try {
            foreach ($n in $names) {
                $e = $za.CreateEntry($n, [IO.Compression.CompressionLevel]::Optimal)
                $e.LastWriteTime = $stamp
                $dst = $e.Open()
                try { $dst.Write($files[$n], 0, $files[$n].Length) } finally { $dst.Dispose() }
            }
        } finally { $za.Dispose() }
    } finally { $fs.Dispose() }

    $bytes = [IO.File]::ReadAllBytes($zipTmp)
    $sha = Sha $bytes

    # --- installer executable (after the zip: it carries the zip) ----------------------------------------
    $exe = $null
    if (-not $NoInstallerExe) {
        $buildDir = Join-Path ([IO.Path]::GetTempPath()) "base-installer-build-$([guid]::NewGuid().ToString('N'))"
        $temps.Add($buildDir)
        $null = New-Item -ItemType Directory $buildDir
        $zipRes = Join-Path $buildDir "$basePart-$version.zip"
        [IO.File]::WriteAllBytes($zipRes, $bytes)
        Say "build: $ExeName from base-pack/Install-NNMods.cs at $Tag, carrying $basePart-$version.zip"
        $exe = Build-Exe $buildDir $baseFiles['base-pack/Install-NNMods.cs'] $baseFiles['base-pack/Install-NNMods.ps1'] $version $zipRes "$basePart-$version.zip"
        $exe.Sha = Sha $exe.Bytes
        $exe.Defender = Scan-Exe $exe.Path $exe.Sha
    }

    # --- Linux and Steam Deck installer: the script and the .deb built from it (tools/release/linux) ----------------
    $shSrc = Join-Path $PSScriptRoot 'linux\nn-mods-install.sh'
    $debTool = Join-Path $PSScriptRoot 'linux\build-deb.py'
    foreach ($f in $shSrc, $debTool) { if (-not (Test-Path -LiteralPath $f -PathType Leaf)) { Refuse "the Linux installer part is missing: $f" } }
    $py = @(Find-Python)
    $shText = [Text.UTF8Encoding]::new($false, $true).GetString([IO.File]::ReadAllBytes($shSrc)).Replace("`r`n", "`n")
    $shBytes = [Text.UTF8Encoding]::new($false).GetBytes($shText)
    $linuxDir = Join-Path ([IO.Path]::GetTempPath()) "base-linux-build-$([guid]::NewGuid().ToString('N'))"
    $temps.Add($linuxDir)
    $null = New-Item -ItemType Directory $linuxDir
    Say "build: nn-mods-install.sh and nn-mods-install_${version}_all.deb (python: $($py -join ' '))"
    # build-deb.py reads the script next to itself: a copy of both in the temp folder, so the LF-only bytes are the ones packed.
    [IO.File]::WriteAllBytes((Join-Path $linuxDir 'nn-mods-install.sh'), $shBytes)
    Copy-Item -LiteralPath $debTool -Destination (Join-Path $linuxDir 'build-deb.py')
    $debOut = Join-Path $linuxDir 'out'
    $pyArgs = @($py[1..($py.Count)] | Where-Object { $_ }) + @((Join-Path $linuxDir 'build-deb.py'), '--version', $version, '--out', $debOut, '--mtime', "$commitTime")
    $pyLog = & $py[0] @pyArgs 2>&1
    if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath (Join-Path $debOut "nn-mods-install_${version}_all.deb"))) { Refuse "build-deb.py failed: $($pyLog -join ' | ')" }
    $debBytes = [IO.File]::ReadAllBytes((Join-Path $debOut "nn-mods-install_${version}_all.deb"))
    $shSha = Sha $shBytes
    $debSha = Sha $debBytes

    $now = Now
    $entry = [ordered]@{
        id = $BaseId; name = $base.name; kind = 'base'; publisher = $publisher; repo = $repoName; license = $base.license
        nexus_url = $(if ($NexusUrl) { $NexusUrl } else { $null })
        versions = @([ordered]@{
                version = $version
                game = [ordered]@{ version = $base.game.version; build = $base.game.build }
                ue4ss = $PinnedUe4ss; dependsOn = @()
                contains = @([ordered]@{ id = $CoreId; version = $nucleusVersion }, [ordered]@{ id = $MmId; version = $mmVersion })
                url = "https://github.com/$repoName/releases/download/$Tag/$basePart-$version.zip"
                sha256 = $sha; size = $bytes.Length; published = $now; installable_after = $now
                changelog_url = "https://github.com/$repoName/releases/tag/$Tag"; attestation = $null
            })
    }
    if ($Dev) { $entry.versions[0].devBuild = $commit }
    Write-Json $entryTmp $entry
    if ($exe) {
        $instEntry = [ordered]@{
            id = $InstallerId; name = $InstallerName; kind = 'installer'; publisher = $publisher; repo = $repoName; license = $base.license
            nexus_url = $null
            versions = @([ordered]@{
                    version = $version; for_base = $version
                    game = [ordered]@{ version = $base.game.version; build = $base.game.build }
                    ue4ss = $PinnedUe4ss; dependsOn = @()
                    url = "https://github.com/$repoName/releases/download/$Tag/$ExeName"
                    sha256 = $exe.Sha; size = $exe.Bytes.Length; published = $now; installable_after = $now
                    changelog_url = "https://github.com/$repoName/releases/tag/$Tag"; attestation = $null
                })
        }
        if ($Dev) { $instEntry.versions[0].devBuild = $commit }
        $instEntryTmp = "$instEntryFile.partial"
        $partials.Add($instEntryTmp)
        Remove-Item -LiteralPath $instEntryTmp -Force -ErrorAction SilentlyContinue
        Write-Json $instEntryTmp $instEntry
        $outDirs.Add($exeDir)
        $null = New-Item -ItemType Directory $exeDir
        [IO.File]::WriteAllBytes($exeFile, $exe.Bytes)
        $moved.Add($instEntryFile)
        Move-Item -LiteralPath $instEntryTmp -Destination $instEntryFile -Force
    }
    $moved.Add($shFile)
    [IO.File]::WriteAllBytes($shFile, $shBytes)
    $moved.Add($debFile)
    [IO.File]::WriteAllBytes($debFile, $debBytes)
    $moved.Add($zipFile)
    Move-Item -LiteralPath $zipTmp -Destination $zipFile -Force
    $moved.Add($entryFile)
    Move-Item -LiteralPath $entryTmp -Destination $entryFile -Force
    $exitCode = 0   # outputs complete: a caller that stops reading early must not delete them

    "base: $BaseId $version from $Repo at $(if ($Dev) { "commit $commit" } else { "$Tag ($commit)" })"
    if ($Dev) { 'dev build: not publishable (index.ps1 and verify.ps1 refuse it)' }
    "contains: $CoreId $nucleusVersion"
    "contains: $MmId $mmVersion"
    "zip: $zipFile"
    "files: $($names.Count)"
    "sha256: $sha"
    "size: $($bytes.Length)"
    "linux-installer: $shFile"
    "linux-installer-sha256: $shSha"
    "linux-deb: $debFile"
    "linux-deb-sha256: $debSha"
    if ($exe) {
        "installer: $exeFile"
        "installer-sha256: $($exe.Sha)"
        "installer-size: $($exe.Bytes.Length)"
        "installer-built: $($exe.Built)"
        "defender: $($exe.Defender)"
        "installer-entry: $instEntryFile"
    } else {
        'installer: not built (-NoInstallerExe)'
    }
    "entry: $entryFile"
    Get-Content -LiteralPath $entryFile
} catch [Refusal] {
    "refused: $($_.Exception.Message)"
} catch {
    "refused: unexpected failure: $($_.Exception.Message)"
} finally {
    foreach ($p in @($partials) + @($temps)) { Remove-Item -LiteralPath $p -Recurse -Force -ErrorAction SilentlyContinue }
    if ($exitCode -ne 0) { foreach ($p in @($moved) + @($outDirs)) { Remove-Item -LiteralPath $p -Recurse -Force -ErrorAction SilentlyContinue } }
}
exit $exitCode
