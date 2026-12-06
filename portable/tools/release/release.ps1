#Requires -Version 7.5
<#
.SYNOPSIS
  Turns a tagged mod commit into a player download: <mod>-<version>.zip plus its index entry.
.DESCRIPTION
  release.ps1 -Repo <mod repo> -Tag v<version>:
    1. refuses unless -Repo is the root of a git repo with a clean working tree (git status --porcelain
       empty, untracked non-ignored files included) and -Tag is v<semver> and a tag there;
    2. clones the tag (git clone --no-hardlinks --branch <tag>) into the work folder and checks that its
       HEAD is the tag's commit; refuses without build.ps1 or a valid mod.json there (id through the id
       normalizer, name, optional displayName, description (1-280 characters of plain text), categories (1-3
       distinct ids from modid.ps1 $ModCategories), version = the tag without "v", scope client|host|host-plus|both,
       game {version, build}, ue4ss = the pinned build, optional screenshots (0-6 {file, caption}: each file a
       PNG or JPEG in the tagged repo, no link on its path, 1 byte to 2 MiB, 320x180 to 3840x2160 pixels, content
       matching the extension; caption 1-80 characters of plain text), optional icon (a .png path in the tagged
       repo, no link on its path, 1 byte to 256 KiB, a square PNG of 64x64 to 512x512 pixels), dependsOn an array of {id, version} where
       no id names a UE4SS built-in mod and every id normalizes); the GitHub repo must own the id (mod-ids.md);
    3. runs build.ps1 in a child pwsh (-NoProfile -NonInteractive -File) with the clone as current folder;
       -BuildArgs @{ Key = 'value'; Flag = $true } becomes -Key value -Flag. A non-zero exit, or a build
       that leaves the clone's git status non-empty, is refused. Build output goes to stderr;
    4. checks build/package/: only Mods/<Name>/..., LogicMods/<Name>.pak and <Name>_P.pak; Mods/<Name>/mod.json
       byte-identical to the tagged mod.json; no UE4SS.dll or dwmapi.dll; at least one file; every
       Mods/<Name>/dlls/*.dll a PE file passing mods/cpp-spike/abi-check.ps1; every pak V11, uncompressed,
       mount point ../../../, no Config/Default*.ini, and a pak holding WindowsEngine.ini gets the
       mods/smoke-test/deploy.ps1 guard against the game pak in -Instance;
    5. writes <OutDir>/<mod>-<version>.zip (<mod> = the id's mod part; paths mapped per packages.md, sorted,
       every entry's time = the tag commit's committer time, so the same package gives the same bytes) and
       <OutDir>/<mod>-<version>.entry.json (the form index.ps1 add takes, with the normalized id and
       dependsOn ids, displayName when mod.json has one, then description and categories), and prints both.
       Each screenshot is written unchanged as <OutDir>/<mod>-<version>-screenshot-<n>.png|jpg (n = its place
       in the list, .jpeg written .jpg), a release asset to upload with the zip (release-process.md step 3);
       the entry's version lists them as screenshots [{url, caption, sha256, size, width, height}], and a
       "screenshot: <path>" line is printed for each. Without screenshots the entry has no such field.
       The icon is written unchanged as <OutDir>/<mod>-<version>-icon.png, the entry's version carries it as
       icon {url, sha256, size}, and an "icon: <path>" line is printed; without one the entry has no icon field.

  Dev path: -Dev <commit> (7-40 hex digits, a commit reachable from a ref of -Repo) instead of -Tag builds an untagged
  commit. The clone is checked out at that commit, mod.json's version there is taken as is (no tag to match), and the
  outputs go to <workspace>/build/dev (never build/release; an -OutDir inside a build/release folder is refused) with
  the version <mod.json version>-dev.<sha7> in the zip's and the entry's names and in the entry's version. The entry's
  version carries "devBuild": "<full commit>"; index.ps1 add and verify.ps1 refuse it, so a dev build can never be
  published. The zip's own files are the same as a release of that commit. Everything else above applies.

  The GitHub repo is -GitHubRepo, else the origin remote's, else NuclearNightmare-Community/<mod> for an id in
  the nuclearnightmare-community namespace; any other namespace needs -GitHubRepo or a GitHub origin.

  The default work folder is <main checkout>/build/rel/<repo folder>-<tag> (short, because the Nucleus
  cook fails past ~260 characters); a stale one is deleted first, an existing -WorkDir is refused. The work
  folder is deleted at the end unless -KeepWorkDir. Never pushes, uploads, tags or fetches anything itself.

  Exit 0 on success, 1 on any refusal with one line "refused: <reason>"; a refusal leaves no zip, entry,
  screenshot or icon file behind. Rules: _bmad-output/specs/spec-distribution-v0/packages.md, index-format.md and
  release-process.md.
.EXAMPLE
  ./tools/release/release.ps1 -Repo mods/waypoints -Tag v0.1.0
.EXAMPLE
  ./tools/release/release.ps1 -Repo mods/Nucleus -Tag v0.3.0 `
      -BuildArgs @{ Ue4ssSrc = '/path/to/nuclear-nightmare/mods/Nucleus/ue4ss-src' }
#>
param(
    [string] $Repo,
    [string] $Tag,
    [string] $Dev,
    [hashtable] $BuildArgs = @{},
    [string] $OutDir,
    [string] $WorkDir,
    [switch] $KeepWorkDir,
    [string] $Instance,
    [string] $GitHubRepo,
    [string] $License,
    [string] $NexusUrl
)
$ErrorActionPreference = 'Stop'

# Same rules as verify.ps1 and index.ps1 (keep them in step). Ids: modid.ps1 (mod-ids.md).
. (Join-Path $PSScriptRoot 'modid.ps1')
$RepoRx = '^[A-Za-z0-9-]+/(?!\.\.?\z)[A-Za-z0-9._-]+\z'
$OurNamespace = 'nuclearnightmare-community'
# $SemverRx and the mod.json rules ($NameRx, $PinnedUe4ss, Test-ModJson): modid.ps1.
$Forbidden = 'UE4SS.dll', 'dwmapi.dll'

class Refusal : Exception { Refusal([string] $message) : base($message) {} }
function Refuse([string] $message) { throw [Refusal]::new($message) }

function FullPath([string] $p) { $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($p) }
function Has($obj, [string] $name) { $obj -is [Management.Automation.PSCustomObject] -and $obj.PSObject.Properties.Name -ccontains $name }
function Now { [datetime]::UtcNow.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [Globalization.CultureInfo]::InvariantCulture) }
function Say([string] $line) { [Console]::Error.WriteLine($line) }   # progress for people; stdout stays parseable

function Read-Json([string] $path, [string] $what) {
    try { $o = Get-Content -LiteralPath $path -Raw -Encoding utf8 | ConvertFrom-Json -DateKind String -Depth 64 -NoEnumerate }
    catch { Refuse "$what is not valid JSON: $path" }
    if ($o -isnot [Management.Automation.PSCustomObject]) { Refuse "$what is not a JSON object: $path" }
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

# Runs a script in a child pwsh; its output goes to stderr. Returns the exit code.
function Invoke-Child([string] $dir, [string] $script, [string[]] $argv) {
    $pwsh = (Get-Process -Id $PID).Path
    Push-Location -LiteralPath $dir
    try { & $pwsh -NoProfile -NonInteractive -File $script @argv 2>&1 | ForEach-Object { Say "  | $_" } }
    finally { Pop-Location }
    $LASTEXITCODE
}

function Remove-Tree([string] $path) {
    if (-not (Test-Path -LiteralPath $path)) { return }
    try { Remove-Item -LiteralPath $path -Recurse -Force }
    catch {
        # Git object files are read-only, and long Unreal paths need the \\?\ form.
        if (-not $IsWindows) { Say "warning: could not delete $path ($($_.Exception.Message))"; return }
        try { Remove-Item -LiteralPath "\\?\$path" -Recurse -Force } catch { Say "warning: could not delete $path ($($_.Exception.Message))" } # portable-ok: the long-path form, reached only on Windows
    }
}

$script:ExeExt = if ($IsWindows) { '.exe' } else { '' }
function Resolve-Repak {
    foreach ($r in $workspace, $mainRoot) {
        foreach ($leaf in 'repak', ('repak' + $script:ExeExt)) {
            $p = Join-Path $r "tools/repak/$leaf"
            if (Test-Path -LiteralPath $p -PathType Leaf) { return $p }
        }
    }
    $onPath = Get-Command repak -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($onPath) { return $onPath.Source }
    Refuse 'repak not found in tools/repak/ of this workspace or its main checkout, or on PATH (tools/README.md)'
}

# GitHub owner/name from a remote URL, or $null.
function Get-GitHubRepo([string] $url) {
    $m = [regex]::Match($url, '^(?:https://(?:[^@/]+@)?github\.com/|git@github\.com:|ssh://git@github\.com/)([^/]+/[^/]+?)(?:\.git)?/?\z', 'IgnoreCase')
    if ($m.Success) { $m.Groups[1].Value } else { $null }
}

$workspace = Split-Path (Split-Path $PSScriptRoot)
$createdWork = $null
$partials = [Collections.Generic.List[string]]::new()
$moved = [Collections.Generic.List[string]]::new()
$exitCode = 1
try {
    # --- inputs ----------------------------------------------------------------------------------------
    if (-not $Repo) { Refuse '-Repo <mod repo> is required' }
    if ($Tag -and $Dev) { Refuse '-Tag and -Dev are mutually exclusive' }
    if (-not $Tag -and -not $Dev) { Refuse '-Tag v<version> (or -Dev <commit>) is required' }
    if ($Dev -and $Dev -cnotmatch '^[0-9a-f]{7,40}\z') { Refuse "-Dev '$Dev' is not 7-40 lowercase hex digits of a commit" }
    $Repo = FullPath $Repo
    if (-not (Test-Path -LiteralPath $Repo -PathType Container)) { Refuse "-Repo is not a folder: $Repo" }
    $prefix = Invoke-Git $Repo @('rev-parse', '--show-prefix') "-Repo is not a git repo: $Repo"
    if ("$prefix".Trim()) { Refuse "-Repo is not the root of its git repo (it is $("$prefix".Trim()) inside one): $Repo" }
    if ($Dev) {
        $commit = Invoke-Git $Repo @('rev-parse', '--verify', '--quiet', "$Dev^{commit}") '' -Soft
        if (-not $commit) { Refuse "-Dev $Dev is not a commit in $Repo" }
        $commit = "$($commit[0])".Trim()
        $devSuffix = "-dev.$($commit.Substring(0, 7))"
        $Tag = "dev-$($commit.Substring(0, 7))"   # names the work folder and messages only; a dev build has no tag
        $tagVersion = $null
    } else {
        if ($Tag -cnotmatch '^v(.+)\z' -or $Matches[1] -cnotmatch $SemverRx) { Refuse "-Tag '$Tag' is not v<semver>" }
        $tagVersion = $Tag.Substring(1)
        $commit = Invoke-Git $Repo @('rev-parse', '--verify', '--quiet', "refs/tags/$Tag^{commit}") "-Tag $Tag is not a tag in $Repo" -Soft
        if (-not $commit) { Refuse "-Tag $Tag is not a tag in $Repo" }
        $commit = "$($commit[0])".Trim()
    }
    $dirty = Invoke-Git $Repo @('status', '--porcelain', '--untracked-files=normal') "git status failed in $Repo"
    if ($dirty.Count) { Refuse "the working tree of $Repo is dirty ($($dirty.Count) entries, first: $("$($dirty[0])".Trim()))" }
    foreach ($k in $BuildArgs.Keys) {
        if ("$k" -cnotmatch '^[A-Za-z][A-Za-z0-9_]*\z') { Refuse "-BuildArgs key '$k' is not a parameter name" }
        $v = $BuildArgs[$k]
        $ok = $v -is [string] -or $v -is [int] -or $v -is [long] -or $v -is [double] -or $v -is [decimal] -or ($v -is [bool] -and $v)
        if (-not $ok) {
            Refuse "-BuildArgs $k`: only strings, numbers and `$true are allowed (got $(if ($null -eq $v) { 'null' } else { $v.GetType().Name }) $v)"
        }
    }
    if ($GitHubRepo -and $GitHubRepo -cnotmatch $RepoRx) { Refuse "-GitHubRepo '$GitHubRepo' is not <owner>/<name>" }

    # The main checkout of the workspace (build/rel lives there). Only a workspace with no .git at all (the CI mirror
    # outside a repo) is its own main; in a real repo a failing git is a refusal.
    if (Test-Path -LiteralPath (Join-Path $workspace '.git')) {
        $mainRoot = (Invoke-Git $workspace @('worktree', 'list', '--porcelain') "git worktree list failed in $workspace")[0] -replace '^worktree ', ''
    } else { $mainRoot = $workspace }
    $mainRoot = [IO.Path]::GetFullPath($mainRoot)
    if ($WorkDir) {
        $work = FullPath $WorkDir
        if (Test-Path -LiteralPath $work) { Refuse "-WorkDir already exists: $work" }
    } else {
        $work = Join-Path $mainRoot "build/rel/$(Split-Path $Repo -Leaf)-$Tag"
        Remove-Tree $work
        if (Test-Path -LiteralPath $work) { Refuse "could not delete the stale work folder $work" }
    }
    $OutDir = if ($OutDir) { FullPath $OutDir } elseif ($Dev) { Join-Path $workspace 'build/dev' } else { Join-Path $workspace 'build/release' }
    if ($Dev) {
        foreach ($r in $workspace, $mainRoot) {
            $rel = [IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetFullPath((Join-Path $r 'build/release')))
            $o = [IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetFullPath($OutDir))
            if ($o -ieq $rel -or $o.StartsWith($rel + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase)) {
                Refuse "-Dev outputs never go to build/release ($OutDir); use build/dev or another folder"
            }
        }
    }

    # --- clone and mod.json -----------------------------------------------------------------------------
    Say "clone: $Repo $Tag -> $work"
    $createdWork = $work
    if ($Dev) {
        $null = & git -c advice.detachedHead=false clone --quiet --no-hardlinks --no-checkout -- $Repo $work 2>&1
        if ($LASTEXITCODE -ne 0) { Refuse "git clone of $Repo failed (exit $LASTEXITCODE)" }
        $null = & git -C $work -c advice.detachedHead=false checkout --quiet --detach $commit 2>&1
        if ($LASTEXITCODE -ne 0) { Refuse "commit $commit is not reachable from a branch or tag of $Repo (exit $LASTEXITCODE)" }
    } else {
        $null = & git -c advice.detachedHead=false clone --quiet --no-hardlinks --branch $Tag -- $Repo $work 2>&1
        if ($LASTEXITCODE -ne 0) { Refuse "git clone of $Tag from $Repo failed (exit $LASTEXITCODE)" }
    }
    $head = "$((Invoke-Git $work @('rev-parse', 'HEAD') "git rev-parse failed in $work")[0])".Trim()
    if ($head -cne $commit) { Refuse "the clone's HEAD $head is not the tag's commit $commit" }
    $commitTime = [long]"$((Invoke-Git $Repo @('log', '-1', '--format=%ct', $commit) "git log failed in $Repo")[0])".Trim()

    if (-not (Test-Path -LiteralPath (Join-Path $work 'build.ps1') -PathType Leaf)) { Refuse "no build.ps1 at $Tag in $Repo" }
    $modJsonPath = Join-Path $work 'mod.json'
    if (-not (Test-Path -LiteralPath $modJsonPath -PathType Leaf)) { Refuse "no mod.json at $Tag in $Repo" }
    $mod = Read-Json $modJsonPath 'mod.json'
    # mod.json rules: Test-ModJson in modid.ps1 (shared with the CI repo's check.ps1); refuse on the first.
    $builtins = Get-Ue4ssBuiltinMods -BaseJson (Join-Path $workspace 'base-pack/base.json')
    $modCheck = Test-ModJson -Mod $mod -Builtins $builtins -TagVersion $(if ($Dev) { "$($mod.version)" } else { $tagVersion }) -Root $work
    if ($modCheck.Errors.Count) { Refuse $modCheck.Errors[0] }
    $nid = ConvertTo-ModId $mod.id
    $deps = [Collections.Generic.List[object]]::new()
    foreach ($d in $modCheck.DependsOn) { $deps.Add($d) }
    $name = $mod.name
    $id = $nid.Id
    $modPart = Get-ModPart $id
    $version = $mod.version
    if ($Dev) { $version += $devSuffix; $Tag = "v$version" }   # the entry's urls name the dev version; index.ps1 refuses them
    # Outputs of an earlier run go now, so a refusal leaves no zip, entry, screenshot or icon behind. Screenshot names
    # are listed exactly (not a wildcard, which could match another version's files).
    $zipFile = Join-Path $OutDir "$modPart-$version.zip"
    $entryFile = Join-Path $OutDir "$modPart-$version.entry.json"
    $earlier = @($zipFile, $entryFile) + @(foreach ($n in 1..$ModScreenshotMax) {
            foreach ($x in 'png', 'jpg') { Join-Path $OutDir "$modPart-$version-screenshot-$n.$x" } }) +
        @(Join-Path $OutDir "$modPart-$version-icon.png")
    foreach ($f in $earlier) {
        Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue
        if (Test-Path -LiteralPath $f) { Refuse "could not delete the earlier output $f" }
    }

    # Entry fields that can refuse, before building.
    if (-not $GitHubRepo) {
        $origin = Invoke-Git $Repo @('remote', 'get-url', 'origin') '' -Soft
        $fromOrigin = if ($origin) { Get-GitHubRepo "$($origin[0])".Trim() }
        $GitHubRepo = if ($fromOrigin) { $fromOrigin }
                      elseif ($id.StartsWith("$OurNamespace.", [StringComparison]::Ordinal)) { "NuclearNightmare-Community/$modPart" }
                      else { Refuse "id $id is not in the $OurNamespace namespace and $Repo has no GitHub origin remote; pass -GitHubRepo <owner>/<name>" }
        if ($GitHubRepo -cnotmatch $RepoRx) { Refuse "repo '$GitHubRepo' (from the origin remote) is not <owner>/<name>; pass -GitHubRepo" }
    }
    $own = Test-ModIdOwner -Id $id -Repo $GitHubRepo
    if ($own) { Refuse $own }
    $publisher = $GitHubRepo.Split('/')[0]
    $lic = if ($License) { $License }
           elseif (Has $mod 'license') {
               if ($null -ne $mod.license -and ($mod.license -isnot [string] -or -not $mod.license)) { Refuse 'mod.json field license: not a non-empty string' }
               $mod.license
           } else { $null }

    # --- build ------------------------------------------------------------------------------------------
    $argv = @(foreach ($k in $BuildArgs.Keys | Sort-Object) {
        $v = $BuildArgs[$k]
        "-$k"
        if ($v -isnot [bool]) { [string]::Format([Globalization.CultureInfo]::InvariantCulture, '{0}', $v) }
    })
    Say "build: $work/build.ps1 $($argv -join ' ')"
    $code = Invoke-Child $work (Join-Path $work 'build.ps1') $argv
    if ($code -ne 0) { Refuse "build.ps1 failed with exit code $code" }
    $after = Invoke-Git $work @('status', '--porcelain', '--untracked-files=normal') "git status failed in $work"
    if ($after.Count) { Refuse "build.ps1 changed the clone ($($after.Count) entries, first: $("$($after[0])".Trim())); a build must only write ignored files" }

    # --- package checks ---------------------------------------------------------------------------------
    $pkg = Join-Path $work 'build/package'
    if (-not (Test-Path -LiteralPath $pkg -PathType Container)) { Refuse 'build.ps1 produced no build/package/ folder' }
    $files = [Collections.Generic.List[object]]::new()
    foreach ($item in Get-ChildItem -LiteralPath $pkg -Recurse -Force) {
        $rel = $item.FullName.Substring($pkg.Length + 1).Replace('\', '/')
        if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) { Refuse "package path $rel is a link" }
        if ($item.PSIsContainer) { continue }
        if ($item.Name -in $Forbidden) { Refuse "package path ${rel}: a mod zip never contains $($item.Name)" }
        $zipPath = if ($rel.StartsWith("Mods/$name/", [StringComparison]::Ordinal)) { "NuclearNightmare/Binaries/Win64/ue4ss/$rel" }
                   elseif ($rel -ceq "LogicMods/$name.pak") { "NuclearNightmare/Content/Paks/$rel" }
                   elseif ($rel -ceq "${name}_P.pak") { "NuclearNightmare/Content/Paks/$rel" }
                   else { Refuse "package path $rel is not Mods/$name/..., LogicMods/$name.pak or ${name}_P.pak" }
        $files.Add([pscustomobject]@{ Rel = $rel; Zip = $zipPath; Full = $item.FullName })
    }
    if (-not $files.Count) { Refuse 'build/package/ holds no files' }
    $pkgModJson = $files | Where-Object Rel -ceq "Mods/$name/mod.json"
    if (-not $pkgModJson) { Refuse "package path Mods/$name/mod.json is missing" }
    $pkgMod = try { [IO.File]::ReadAllText($pkgModJson.Full) | ConvertFrom-Json -Depth 64 -NoEnumerate } catch { $null }
    if ($pkgMod -is [Management.Automation.PSCustomObject] -and $pkgMod.PSObject.Properties.Name -ccontains 'devBuild') { Refuse 'package is a dev build' }
    if ([Convert]::ToHexString([IO.File]::ReadAllBytes($pkgModJson.Full)) -cne [Convert]::ToHexString([IO.File]::ReadAllBytes($modJsonPath))) {
        Refuse "package path Mods/$name/mod.json differs from the tagged mod.json"
    }

    foreach ($f in $files | Where-Object { $_.Rel -clike "Mods/$name/dlls/*" -and $_.Rel.LastIndexOf('/') -eq "Mods/$name/dlls".Length -and $_.Rel -like '*.dll' }) {
        $head2 = [byte[]]::new(2)
        $s = [IO.File]::OpenRead($f.Full)
        try { $n = $s.Read($head2, 0, 2) } finally { $s.Dispose() }
        if ($n -lt 2 -or $head2[0] -ne 0x4D -or $head2[1] -ne 0x5A) { Refuse "package path $($f.Rel) is not a PE file (no MZ header)" }
        $abi = Join-Path $workspace 'mods/cpp-spike/abi-check.ps1'
        if (-not $IsWindows) { Say "abi-check: skipped for $($f.Rel) (Windows-only check)" }
        else {
            Say "abi-check: $($f.Rel)"
            $code = Invoke-Child $work $abi @('-Dll', $f.Full)
            if ($code -ne 0) { Refuse "package path $($f.Rel) fails mods/cpp-spike/abi-check.ps1 (exit $code)" }
        }
    }

    # A map package (mod.json "map" block; spec-map-mods-v1): mod.json, its credits file and <Name>_P.pak, nothing else.
    $isMap = Has $mod 'map'
    if ($isMap) {
        $creditsRel = "Mods/$name/$($mod.map.credits)"
        foreach ($f in $files) {
            if ($f.Rel -clike 'LogicMods/*') { Refuse "package path $($f.Rel): a map package holds no LogicMods pak" }
            if ($f.Rel -like '*.lua' -or $f.Rel -clike "Mods/$name/Scripts/*" -or $f.Rel -clike "Mods/$name/dlls/*") {
                Refuse "package path $($f.Rel): a map package holds no Lua or DLL code (Nucleus owns the travel)"
            }
            if ($f.Rel -cne "Mods/$name/mod.json" -and $f.Rel -cne $creditsRel -and $f.Rel -cne "${name}_P.pak") {
                Refuse "package path $($f.Rel): a map package holds only Mods/$name/mod.json, its credits file and ${name}_P.pak"
            }
        }
        if (-not ($files | Where-Object Rel -ceq "${name}_P.pak")) { Refuse "package path ${name}_P.pak is missing (a map package needs its pak)" }
        $creditsErr = @(Test-ModMapPackage -Mod $mod -PackageDir (Join-Path $pkg "Mods/$name"))
        if ($creditsErr.Count) { Refuse $creditsErr[0] }
    }

    $paks = @($files | Where-Object { $_.Rel -like '*.pak' })
    if ($paks) { $repak = Resolve-Repak }
    foreach ($f in $paks) {
        $info = @(& $repak info $f.Full 2>&1 | ForEach-Object { "$_" })
        if ($LASTEXITCODE -ne 0) { Refuse "package path $($f.Rel): repak info failed (exit $LASTEXITCODE)" }
        foreach ($want in 'version: V11', 'compression: None', 'mount point: ../../../') {
            if (-not ($info -ceq $want)) {
                $key = $want.Split(':')[0]
                $got = ($info | Where-Object { $_.StartsWith("${key}:") } | Select-Object -First 1)
                Refuse "package path $($f.Rel): pak needs '$want', has '$got'"
            }
        }
        $list = @(& $repak list $f.Full 2>&1 | ForEach-Object { "$_" })
        if ($LASTEXITCODE -ne 0) { Refuse "package path $($f.Rel): repak list failed (exit $LASTEXITCODE)" }
        if ($isMap -and $f.Rel -ceq "${name}_P.pak") {
            $mapPrefix = "NuclearNightmare/Content/Mods/$name/"
            $outside = $list | Where-Object { $_ -and -not $_.StartsWith($mapPrefix, [StringComparison]::Ordinal) } | Select-Object -First 1
            $odd = $list | Where-Object { $_ -and ($_.Contains([string][char]92) -or @($_.Split('/') | Where-Object { $_ -eq '' -or $_ -eq '.' -or $_ -eq '..' }).Count) } | Select-Object -First 1
            if ($odd) { Refuse "package path $($f.Rel): a map pak holds the entry $odd, which has an empty, . or .. segment or a backslash" }
            if ($outside) { Refuse "package path $($f.Rel): a map pak holds only files under Content/Mods/$name/, not $outside" }
            $umap = $mapPrefix + $mod.map.level.Substring("/Game/Mods/$name/".Length) + '.umap'
            if ($list -cnotcontains $umap) { Refuse "package path $($f.Rel): the pak lacks the level's map file $umap (map.level $($mod.map.level))" }
        }
        $bad = $list | Where-Object { $_ -match '(^|/)Config/Default[^/]*\.ini\z' } | Select-Object -First 1
        if ($bad) { Refuse "package path $($f.Rel): pak ships $bad (a Default*.ini replaces the game's whole file)" }
        if ($list -contains 'NuclearNightmare/Config/Windows/WindowsEngine.ini') {
            # The guard from mods/smoke-test/deploy.ps1: our layer must not replace a file the game ships.
            $inst = if ($Instance) { FullPath $Instance } else { Join-Path $mainRoot "game-instances/$($mod.game.version.ToLowerInvariant())-build$($mod.game.build)" }
            $gamePak = Join-Path $inst 'NuclearNightmare/Content/Paks/NuclearNightmare-Windows.pak'
            if (-not (Test-Path -LiteralPath $gamePak -PathType Leaf)) { Refuse "package path $($f.Rel) ships WindowsEngine.ini but the game pak to check it against is missing: $gamePak (pass -Instance)" }
            $gameList = @(& $repak list $gamePak 2>&1 | ForEach-Object { "$_" })
            if ($LASTEXITCODE -ne 0) { Refuse "repak list failed on $gamePak (exit $LASTEXITCODE)" }
            if ($gameList -contains 'NuclearNightmare/Config/Windows/WindowsEngine.ini') {
                Refuse "package path $($f.Rel) ships WindowsEngine.ini, but the game now ships NuclearNightmare/Config/Windows/WindowsEngine.ini ($gamePak); a mod layer there would replace it"
            }
        }
    }

    # --- zip and entry ----------------------------------------------------------------------------------
    $null = New-Item -ItemType Directory -Force $OutDir
    $zipTmp = "$zipFile.partial"
    $entryTmp = "$entryFile.partial"
    $partials.Add($zipTmp); $partials.Add($entryTmp)
    Remove-Item -LiteralPath $zipTmp, $entryTmp -Force -ErrorAction SilentlyContinue

    # Zip (DOS) times have no time zone and 2-second steps: this writes the commit's UTC clock time.
    $stamp = [DateTimeOffset]::FromUnixTimeSeconds($commitTime)
    $files.Sort([Comparison[object]] { param($a, $b) [string]::CompareOrdinal($a.Zip, $b.Zip) })
    $sorted = $files.ToArray()
    $fs = [IO.File]::Open($zipTmp, [IO.FileMode]::CreateNew)
    try {
        $za = [IO.Compression.ZipArchive]::new($fs, [IO.Compression.ZipArchiveMode]::Create, $true)
        try {
            foreach ($f in $sorted) {
                $e = $za.CreateEntry($f.Zip, [IO.Compression.CompressionLevel]::Optimal)
                $e.LastWriteTime = $stamp
                $src = [IO.File]::OpenRead($f.Full)
                try { $dst = $e.Open(); try { $src.CopyTo($dst) } finally { $dst.Dispose() } } finally { $src.Dispose() }
            }
        } finally { $za.Dispose() }
    } finally { $fs.Dispose() }

    $bytes = [IO.File]::ReadAllBytes($zipTmp)
    $sha = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($bytes)).ToLowerInvariant()
    $now = Now
    $entry = [ordered]@{
        id = $id; name = $name; kind = 'mod'; publisher = $publisher; repo = $GitHubRepo; license = $lic
        nexus_url = $(if ($NexusUrl) { $NexusUrl } else { $null })
        versions = @([ordered]@{
                version = $version; scope = $mod.scope
                game = [ordered]@{ version = $mod.game.version; build = $mod.game.build }
                ue4ss = $mod.ue4ss; dependsOn = $deps.ToArray()
                url = "https://github.com/$GitHubRepo/releases/download/$Tag/$modPart-$version.zip"
                sha256 = $sha; size = $bytes.Length; published = $now; installable_after = $now
                changelog_url = "https://github.com/$GitHubRepo/releases/tag/$Tag"; attestation = $null
            })
    }
    if ($Dev) { $entry.versions[0].devBuild = $commit }
    # Optional author opt-in (Test-ModJson already refused anything but 'allow'); absent stays {version, build} only.
    if ($mod.game.PSObject.Properties.Name -ccontains 'unverified') { $entry.versions[0].game['unverified'] = $mod.game.unverified }
    # Screenshots: release assets next to the zip, bytes unchanged; listed on the version only when there are any.
    $shotFiles = [Collections.Generic.List[string]]::new()
    $shots = [Collections.Generic.List[object]]::new()
    $n = 0
    foreach ($s in $modCheck.Screenshots) {
        $n++
        $asset = "$modPart-$version-screenshot-$n.$($s.Ext)"
        $shotFile = Join-Path $OutDir $asset
        $shotTmp = "$shotFile.partial"
        $partials.Add($shotTmp)
        Remove-Item -LiteralPath $shotTmp -Force -ErrorAction SilentlyContinue
        [IO.File]::WriteAllBytes($shotTmp, [byte[]] $s.Bytes)
        $shots.Add([ordered]@{
                url = "https://github.com/$GitHubRepo/releases/download/$Tag/$asset"; caption = $s.Caption
                sha256 = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([byte[]] $s.Bytes)).ToLowerInvariant()
                size = $s.Bytes.Length; width = $s.Width; height = $s.Height
            })
        $shotFiles.Add($shotFile)
    }
    if ($shots.Count) { $entry.versions[0].screenshots = [object[]] $shots.ToArray() }
    # Icon: a release asset next to the zip, bytes unchanged; on the version only when mod.json names one.
    $iconFile = $null
    if ($modCheck.Icon) {
        $iconBytes = [byte[]] $modCheck.Icon.Bytes
        $asset = "$modPart-$version-icon.png"
        $iconFile = Join-Path $OutDir $asset
        $partials.Add("$iconFile.partial")
        Remove-Item -LiteralPath "$iconFile.partial" -Force -ErrorAction SilentlyContinue
        [IO.File]::WriteAllBytes("$iconFile.partial", $iconBytes)
        $entry.versions[0].icon = [ordered]@{
            url = "https://github.com/$GitHubRepo/releases/download/$Tag/$asset"
            sha256 = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($iconBytes)).ToLowerInvariant()
            size = $iconBytes.Length
        }
    }
    # After name (and displayName): description, then categories (an array even with one id).
    $at = 2
    if (Has $mod 'displayName') { $entry.Insert($at, 'displayName', $mod.displayName); $at++ }
    $entry.Insert($at, 'description', $mod.description)
    $entry.Insert($at + 1, 'categories', [object[]] @($mod.categories))
    Write-Json $entryTmp $entry
    $moved.Add($zipFile)
    Move-Item -LiteralPath $zipTmp -Destination $zipFile -Force
    $moved.Add($entryFile)
    Move-Item -LiteralPath $entryTmp -Destination $entryFile -Force
    foreach ($f in $shotFiles) {
        $moved.Add($f)
        Move-Item -LiteralPath "$f.partial" -Destination $f -Force
    }
    if ($iconFile) {
        $moved.Add($iconFile)
        Move-Item -LiteralPath "$iconFile.partial" -Destination $iconFile -Force
    }

    "release: $id $version from $Repo at $(if ($Dev) { "commit $commit" } else { "$Tag ($commit)" })"
    if ($Dev) { 'dev build: not publishable (index.ps1 and verify.ps1 refuse it)' }
    "zip: $zipFile"
    "files: $($sorted.Count)"
    "sha256: $sha"
    "size: $($bytes.Length)"
    foreach ($f in $shotFiles) { "screenshot: $f" }
    if ($iconFile) { "icon: $iconFile" }
    "entry: $entryFile"
    Get-Content -LiteralPath $entryFile
    $exitCode = 0
} catch [Refusal] {
    "refused: $($_.Exception.Message)"
} catch {
    "refused: unexpected failure: $($_.Exception.Message)"
} finally {
    foreach ($p in $partials) { Remove-Item -LiteralPath $p -Force -ErrorAction SilentlyContinue }
    if ($exitCode -ne 0) { foreach ($p in $moved) { Remove-Item -LiteralPath $p -Force -ErrorAction SilentlyContinue } }
    if ($createdWork -and -not $KeepWorkDir) { Remove-Tree $createdWork }
    elseif ($createdWork) { Say "work folder kept: $createdWork" }
}
exit $exitCode
