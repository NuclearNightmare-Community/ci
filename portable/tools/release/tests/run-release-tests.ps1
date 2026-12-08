#Requires -Version 7.5
<#
.SYNOPSIS
  Runs scripted scenarios of ../release.ps1 against generated fixture mod repos.
.DESCRIPTION
  Builds fixture git repos in a temp folder (a mod.json, a generated build.ps1 that writes build/package/,
  paks made with repak), tags them and runs release.ps1 on them in a child pwsh with -WorkDir, -OutDir and
  -Instance in the temp folder: the happy path (zip layout, sha256/size, the entry through index.ps1 add,
  bump, sign-index with a throwaway key and verify.ps1 -Package), two identical runs, -BuildArgs, and every
  refusal of the I/O matrix in the story (each leaves no zip or entry file). Prints PASS/FAIL per step,
  exits 1 if any step failed, and deletes the temp folder.
  Needs git, minisign and repak (tools/repak/repak.exe here or in the main checkout). The step that packages a
  real PE DLL runs mods/cpp-spike/abi-check.ps1, which needs VS 2026 Build Tools (dumpbin), as abi-check does.
.EXAMPLE
  pwsh -NoProfile -File tools/release/tests/run-release-tests.ps1
#>
param([string] $Minisign, [string] $Repak)
$ErrorActionPreference = 'Stop'
$release = Join-Path (Split-Path $PSScriptRoot) 'release.ps1'
$indexTool = Join-Path (Split-Path $PSScriptRoot) 'index.ps1'
$verify = Join-Path (Split-Path $PSScriptRoot) 'verify.ps1'
$pwsh = (Get-Process -Id $PID).Path
if (-not $Minisign) {
    $cmd = Get-Command minisign -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $cmd) { throw 'minisign not found on PATH (winget install jedisct1.minisign); or pass -Minisign' }
    $Minisign = $cmd.Source
}
if (-not $Repak) {
    $ws = Split-Path (Split-Path (Split-Path $PSScriptRoot))
    # The main checkout of a workspace worktree; empty when there is no git repo (the CI mirror) or no git.
    $main = try { "$(git -C $ws worktree list --porcelain 2>$null | Select-Object -First 1)" -replace '^worktree ', '' } catch { '' }
    $exeExt = if ($IsWindows) { '.exe' } else { '' }
    $Repak = foreach ($r in $ws, $main) { if (-not $r) { continue }; $c = Join-Path $r "tools/repak/repak$exeExt"; if (Test-Path -LiteralPath $c -PathType Leaf) { $c; break } }
    if (-not $Repak) { $Repak = (Get-Command repak -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1).Source }
    if (-not $Repak) { throw 'repak not found in tools/repak/ or on PATH (tools/README.md); or pass -Repak' }
}

$tmp = Join-Path ([IO.Path]::GetTempPath()) "nn-rel-$([guid]::NewGuid().ToString('N').Substring(0, 8))"
$null = New-Item -ItemType Directory $tmp
$script:failed = 0
$script:total = 0
$script:last = @()

function Step([string] $name, [scriptblock] $check) {
    $script:total++
    $problems = [Collections.Generic.List[string]]::new()
    try { & $check $problems } catch { $problems.Add("runner failure: $($_.Exception.Message)") }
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

# Runs release.ps1 in a child pwsh with these parameters (a hashtable survives the trip, so -BuildArgs works).
# Sets $script:last (stdout lines), $script:all (stdout + stderr) and $script:code.
function Release([hashtable] $p) {
    $errFile = Join-Path $tmp 'stderr.txt'
    $script:last = @(& $pwsh -NoProfile -NonInteractive -Command { param($s, $p) & $s @p; exit $LASTEXITCODE } -args $release, $p 2> $errFile | ForEach-Object { "$_" })
    $script:code = $LASTEXITCODE
    $script:all = $script:last + @(Get-Content -LiteralPath $errFile -ErrorAction SilentlyContinue)
}
function Run([string] $dir, [string] $script, [object[]] $argv) {
    Push-Location $dir
    try { $script:last = @(& $pwsh -NoProfile -NonInteractive -File $script @argv 2>&1 | ForEach-Object { "$_" }) }
    finally { Pop-Location }
    $script:code = $LASTEXITCODE
}
function Expect($problems, [int] $code, [string] $first) {
    if ($script:code -ne $code) { $problems.Add("exit code $($script:code), expected $code") }
    if ($first -and -not ($script:last | Where-Object { $_.StartsWith($first) })) { $problems.Add("no output line starts with '$first'") }
}
# A refusal: exit 1, exactly one stdout line "refused: ...<want>...", nothing in its out folder, work folder gone.
function Expect-Refused($problems, [string] $want, [string] $out, [string] $work) {
    Expect $problems 1 'refused: '
    if ($script:last.Count -ne 1) { $problems.Add("expected one stdout line, got $($script:last.Count)") }
    if ($want -and -not "$($script:last[0])".Contains($want)) { $problems.Add("reason lacks '$want'") }
    if ($out -and (Test-Path $out) -and @(Get-ChildItem -LiteralPath $out -Force).Count) { $problems.Add("out folder not empty: $((Get-ChildItem $out).Name -join ', ')") }
    if ($work -and (Test-Path $work)) { $problems.Add("work folder left behind: $work") }
}

function Fix-Git([string] $dir) {
    $null = & git -C $dir -c user.name=fixture -c user.email=fixture@example.invalid -c core.autocrlf=false @args 2>&1
    if ($LASTEXITCODE) { throw "git $($args -join ' ') failed in $dir" }
}
function Write-Bytes([string] $path, [byte[]] $bytes) {
    $null = New-Item -ItemType Directory -Force (Split-Path $path)
    [IO.File]::WriteAllBytes($path, $bytes)
}
function Utf8([string] $s) { [Text.Encoding]::UTF8.GetBytes($s) }
# A test image built from bytes (none is committed): $w x $h pixels, png or jpeg; -PadTo appends zero bytes up to that size.
. (Join-Path $PSScriptRoot 'test-image.ps1')
function New-Image([string] $path, [int] $w, [int] $h, [string] $format = 'png', [long] $PadTo = 0) {
    New-TestImage $path $w $h $format
    if ($PadTo) {
        $fs = [IO.File]::Open($path, [IO.FileMode]::Open)
        try { $fs.SetLength($PadTo) } finally { $fs.Dispose() }
    }
}

# A pak from {path = text} with repak; -Compress makes it Zlib; -Version and -MountPoint override V11 and ../../../.
function New-Pak([string] $dest, [hashtable] $content, [switch] $Compress, [string] $Version = 'V11', [string] $MountPoint) {
    $stage = Join-Path $tmp "pakstage-$([guid]::NewGuid().ToString('N').Substring(0, 6))"
    foreach ($k in $content.Keys) { Write-Bytes (Join-Path $stage $k) (Utf8 $content[$k]) }
    $null = New-Item -ItemType Directory -Force (Split-Path $dest)
    $pargs = @('pack', '--version', $Version, '-q')
    if ($MountPoint) { $pargs += '--mount-point', $MountPoint }
    if ($Compress) { $pargs += '--compression', 'Zlib' }
    $null = & $Repak @pargs $stage $dest 2>&1
    if ($LASTEXITCODE) { throw "repak pack failed for $dest" }
    Remove-Item $stage -Recurse -Force
}

$FixtureBuild = @'
param([string] $Marker, [switch] $Flag, [int] $N)
$ErrorActionPreference = 'Stop'
if ($PSBoundParameters.ContainsKey('Marker') -and -not $Marker) { Write-Host 'stray empty argument'; exit 3 }
$pkg = Join-Path $PSScriptRoot 'build/package'
Remove-Item $pkg -Recurse -Force -ErrorAction SilentlyContinue
$null = New-Item -ItemType Directory -Force $pkg
$src = Join-Path $PSScriptRoot 'src'
if (Test-Path $src) { Copy-Item (Join-Path $src '*') $pkg -Recurse }
if ($Marker) { [IO.File]::WriteAllText((Join-Path $pkg 'Mods/Fixture/Scripts/marker.txt'), $Marker) }
if ($Flag -or $PSBoundParameters.ContainsKey('N')) { [IO.File]::WriteAllText((Join-Path $pkg 'Mods/Fixture/Scripts/args.txt'), "Flag=$($Flag.IsPresent) N=$N") }
Write-Host "fixture build done"
'@

# A fixture mod repo with one commit tagged $tag.
#   -Mod     overrides mod.json fields ($null removes one); -PkgModJson replaces the packaged mod.json text
#   -Src     extra package files {package path = text}; -NoStandard skips the standard package
#   -Build   replaces build.ps1 ($null: no build.ps1); -Paks: the standard LogicMods and _P paks
function New-Fixture([string] $dir, [string] $tag = 'v0.1.0', [hashtable] $Mod = @{}, [hashtable] $Src = @{},
                     [string] $PkgModJson, [switch] $NoStandard, [switch] $NoBuild, [string] $Build = $FixtureBuild,
                     [scriptblock] $Extra) {
    $repo = Join-Path $tmp $dir
    $null = New-Item -ItemType Directory $repo
    Fix-Git $repo init -q -b main
    $m = [ordered]@{ id = 'nuclearnightmare-community.fixture'; name = 'Fixture'; description = 'A fixture mod.'; categories = @('qol')
        version = '0.1.0'; scope = 'client'
        game = [ordered]@{ version = 'V8.1.2'; build = '26193463' }; ue4ss = 'v3.0.1-1181-g83330635'; dependsOn = @(); license = 'MIT' }
    foreach ($k in $Mod.Keys) { if ($null -eq $Mod[$k]) { $m.Remove($k) } else { $m[$k] = $Mod[$k] } }
    $modText = ($m | ConvertTo-Json -Depth 8) + "`n"
    Write-Bytes (Join-Path $repo 'mod.json') (Utf8 $modText)
    Write-Bytes (Join-Path $repo '.gitattributes') (Utf8 "* -text`n")
    Write-Bytes (Join-Path $repo '.gitignore') (Utf8 "build/`n")
    Write-Bytes (Join-Path $repo 'README.txt') (Utf8 "fixture`n")
    if (-not $NoBuild) { Write-Bytes (Join-Path $repo 'build.ps1') (Utf8 $Build) }
    $srcDir = Join-Path $repo 'src'
    if (-not $NoStandard) {
        Write-Bytes (Join-Path $srcDir 'Mods/Fixture/mod.json') (Utf8 $(if ($PkgModJson) { $PkgModJson } else { $modText }))
        Write-Bytes (Join-Path $srcDir 'Mods/Fixture/Scripts/main.lua') (Utf8 "print('fixture')`n")
        New-Pak (Join-Path $srcDir 'LogicMods/Fixture.pak') @{ 'NuclearNightmare/Content/Mods/Fixture/ModActor.uasset' = 'actor' }
        New-Pak (Join-Path $srcDir 'Fixture_P.pak') @{ 'NuclearNightmare/Content/Fixture/marker.txt' = 'marker' }
    }
    foreach ($k in $Src.Keys) { Write-Bytes (Join-Path $srcDir $k) (Utf8 $Src[$k]) }
    if ($Extra) { & $Extra $repo $srcDir }
    Fix-Git $repo add -A
    Fix-Git $repo commit -q -m fixture
    Fix-Git $repo tag $tag
    $repo
}

# Folders for one run: out, work.
function Dirs([string] $name) { @{ Out = (Join-Path $tmp "out-$name"); Work = (Join-Path $tmp "w-$name") } }
function Std([string] $repo, [string] $tag, $d) { @{ Repo = $repo; Tag = $tag; OutDir = $d.Out; WorkDir = $d.Work; Instance = $instNo } }
function Zip-List([string] $zip) {
    $z = [IO.Compression.ZipFile]::OpenRead($zip)
    try { @($z.Entries | ForEach-Object { "$($_.FullName)|$($_.LastWriteTime.DateTime.ToString('s'))" }) } finally { $z.Dispose() }
}
function Zip-Text([string] $zip, [string] $entry) {
    $z = [IO.Compression.ZipFile]::OpenRead($zip)
    try { $r = [IO.StreamReader]::new($z.GetEntry($entry).Open()); try { $r.ReadToEnd() } finally { $r.Dispose() } } finally { $z.Dispose() }
}

try {
    # --- keys, trust list, game instances ---------------------------------------------------------------
    $pub = Join-Path $tmp 'release.pub'; $sec = Join-Path $tmp 'release.key'
    $null = & $Minisign -G -W -p $pub -s $sec 2>&1
    if ($LASTEXITCODE -ne 0) { throw 'minisign -G failed' }
    $trustFile = Join-Path $tmp 'trusted-keys.json'
    ConvertTo-Json @([ordered]@{ role = 'release'; name = 'fixture-release'; key = (Get-Content $pub)[1].Trim() }) | Set-Content $trustFile -Encoding utf8NoBOM
    # Fake game copies: a game pak without WindowsEngine.ini, one with it, and a folder without a game pak.
    $instNo = Join-Path $tmp 'inst-clean'
    New-Pak (Join-Path $instNo 'NuclearNightmare/Content/Paks/NuclearNightmare-Windows.pak') @{ 'NuclearNightmare/Config/DefaultEngine.ini' = '[x]' }
    $instYes = Join-Path $tmp 'inst-ini'
    New-Pak (Join-Path $instYes 'NuclearNightmare/Content/Paks/NuclearNightmare-Windows.pak') @{ 'NuclearNightmare/Config/Windows/WindowsEngine.ini' = '[x]' }
    $instNone = Join-Path $tmp 'inst-none'
    $null = New-Item -ItemType Directory $instNone

    # --- happy ------------------------------------------------------------------------------------------
    $happy = New-Fixture 'happy'
    $hd = Dirs 'happy'
    $expected = @(
        'NuclearNightmare/Binaries/Win64/ue4ss/Mods/Fixture/Scripts/main.lua'
        'NuclearNightmare/Binaries/Win64/ue4ss/Mods/Fixture/mod.json'
        'NuclearNightmare/Content/Paks/Fixture_P.pak'
        'NuclearNightmare/Content/Paks/LogicMods/Fixture.pak')
    $commit = (git -C $happy rev-parse HEAD).Trim()
    $ct = [long](git -C $happy log -1 --format=%ct).Trim()
    # Zip times hold the UTC clock time in 2-second steps.
    $ctText = [DateTimeOffset]::FromUnixTimeSeconds($ct - $ct % 2).UtcDateTime.ToString('s')
    $zip = Join-Path $hd.Out 'fixture-0.1.0.zip'
    $entryFile = Join-Path $hd.Out 'fixture-0.1.0.entry.json'

    Step 'happy: zip holds exactly the mapped paths; output lines; entry file' {
        param($p)
        Release (Std $happy 'v0.1.0' $hd)
        Expect $p 0 'release: '
        $want = @("release: nuclearnightmare-community.fixture 0.1.0 from $happy at v0.1.0 ($commit)", "zip: $zip", 'files: 4')
        for ($i = 0; $i -lt $want.Count; $i++) { if ($script:last[$i] -cne $want[$i]) { $p.Add("line $i '$($script:last[$i])', expected '$($want[$i])'") } }
        if ($script:last[3] -cnotmatch '^sha256: [0-9a-f]{64}$') { $p.Add("line 3 '$($script:last[3])'") }
        if ($script:last[4] -cnotmatch '^size: \d+$') { $p.Add("line 4 '$($script:last[4])'") }
        if ($script:last[5] -cne "entry: $entryFile") { $p.Add("line 5 '$($script:last[5])'") }
        if (-not (Test-Path $zip)) { $p.Add('no zip'); return }
        $list = Zip-List $zip
        $names = $list | ForEach-Object { $_.Split('|')[0] }
        if (($names -join ',') -cne ($expected -join ',')) { $p.Add("zip entries: $($names -join ', ')") }
        if ($list | Where-Object { $_.Split('|')[1] -ne $ctText }) { $p.Add("entry times are not the commit time $ctText (UTC)") }
        $bytes = [IO.File]::ReadAllBytes($zip)
        $sha = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($bytes)).ToLowerInvariant()
        if ($script:last[3] -cne "sha256: $sha") { $p.Add('printed sha256 differs from the file') }
        if ($script:last[4] -cne "size: $($bytes.Length)") { $p.Add('printed size differs from the file') }
        $raw = [IO.File]::ReadAllBytes($entryFile)
        if ($raw[0] -eq 0xEF) { $p.Add('entry written with a BOM') }
        $printed = ($script:last[6..($script:last.Count - 1)] -join "`n")
        $e = $printed | ConvertFrom-Json -DateKind String -Depth 64
        $f = Get-Content $entryFile -Raw | ConvertFrom-Json -DateKind String -Depth 64
        if (($e | ConvertTo-Json -Depth 64 -Compress) -cne ($f | ConvertTo-Json -Depth 64 -Compress)) { $p.Add('printed entry differs from the entry file') }
        $v = $f.versions[0]
        if ($f.repo -cne 'NuclearNightmare-Community/fixture' -or $f.publisher -cne 'NuclearNightmare-Community' -or $f.license -cne 'MIT' -or $null -ne $f.nexus_url -or $f.kind -cne 'mod' -or $f.name -cne 'Fixture') { $p.Add("package fields: $($f | ConvertTo-Json -Compress -Depth 2)") }
        if ($v.url -cne 'https://github.com/NuclearNightmare-Community/fixture/releases/download/v0.1.0/fixture-0.1.0.zip') { $p.Add("url $($v.url)") }
        if ($v.changelog_url -cne 'https://github.com/NuclearNightmare-Community/fixture/releases/tag/v0.1.0') { $p.Add("changelog_url $($v.changelog_url)") }
        if ($v.sha256 -cne $sha -or $v.size -ne $bytes.Length) { $p.Add('entry sha256/size differ from the file') }
        if ($v.published -cnotmatch '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z$' -or $v.installable_after -cne $v.published) { $p.Add("published/installable_after '$($v.published)'/'$($v.installable_after)'") }
        if ($v.scope -cne 'client' -or $v.game.build -cne '26193463' -or $v.ue4ss -cne 'v3.0.1-1181-g83330635' -or $null -ne $v.attestation) { $p.Add('copied fields wrong') }
        if ($printed -notmatch '"dependsOn":\s*\[\s*\]') { $p.Add('dependsOn is not an empty array') }
        if ($f.id -cne 'nuclearnightmare-community.fixture') { $p.Add("id $($f.id)") }
        if ($f.PSObject.Properties.Name -ccontains 'displayName') { $p.Add('displayName written although mod.json has none') }
        if ((@($f.PSObject.Properties.Name)[0..3] -join ',') -cne 'id,name,description,categories') { $p.Add("field order $(@($f.PSObject.Properties.Name) -join ',')") }
        if ($f.description -cne 'A fixture mod.') { $p.Add("description '$($f.description)'") }
        if ($printed -notmatch '"categories":\s*\[\s*"qol"\s*\]') { $p.Add('categories is not the array ["qol"]') }
        if (Test-Path $hd.Work) { $p.Add('work folder left behind') }
        if (Get-ChildItem $hd.Out -Filter '*.partial') { $p.Add('partial files left behind') }
    }
    Step 'happy: entry goes through index.ps1 add, bump, sign-index; verify.ps1 -Package is ok' {
        param($p)
        $cat = Join-Path $tmp 'catalog'
        $null = New-Item -ItemType Directory $cat
        Run $cat $indexTool @('add', '-Entry', $entryFile); Expect $p 0 'added: nuclearnightmare-community.fixture 0.1.0'
        Run $cat $indexTool @('bump'); Expect $p 0 'serial: 1'
        $ix = Get-Content (Join-Path $cat 'index.json') -Raw | ConvertFrom-Json -DateKind String -Depth 64
        if ($ix.schema -ne 2) { $p.Add("index schema $($ix.schema), expected 2") }
        if ($ix.packages[0].description -cne 'A fixture mod.' -or ($ix.packages[0].categories -join ',') -cne 'qol') { $p.Add('index package lacks description/categories') }
        Run $cat $indexTool @('sign-index', '-SecretKey', $sec, '-TrustedKeys', $trustFile, '-Minisign', $Minisign); Expect $p 0 'signed: '
        Run $cat $verify @('-Index', 'index.json', '-Package', $zip, '-Id', 'GitHub.com/NuclearNightmare-Community.Fixture', '-Version', '0.1.0', '-TrustedKeys', $trustFile, '-Minisign', $Minisign)
        Expect $p 0 'outcome: ok'
        if (-not ($script:last -clike 'package:*')) { $p.Add('no package: line') }
    }

    # --- twice ------------------------------------------------------------------------------------------
    Step 'twice: the same tag gives identical file lists and bytes (outputs overwritten)' {
        param($p)
        $first = [IO.File]::ReadAllBytes($zip)
        $firstList = Zip-List $zip
        Release (Std $happy 'v0.1.0' $hd)
        Expect $p 0 'release: '
        $second = [IO.File]::ReadAllBytes($zip)
        if (((Zip-List $zip) -join ',') -cne ($firstList -join ',')) { $p.Add('file lists differ') }
        if ([Convert]::ToHexString($first) -cne [Convert]::ToHexString($second)) { $p.Add('zip bytes differ') }
    }

    # --- build-args, repo from origin, -KeepWorkDir, -License, -NexusUrl ------------------------------------
    Step 'build-args: -BuildArgs @{ Marker = ''x'' } reaches the build' {
        param($p)
        $d = Dirs 'ba'
        $prm = Std $happy 'v0.1.0' $d
        $prm.BuildArgs = @{ Marker = 'x' }
        Release $prm
        Expect $p 0 'release: '
        $z = Join-Path $d.Out 'fixture-0.1.0.zip'
        if (-not (Test-Path $z)) { $p.Add('no zip'); return }
        $m = Zip-Text $z 'NuclearNightmare/Binaries/Win64/ue4ss/Mods/Fixture/Scripts/marker.txt'
        if ($m -cne 'x') { $p.Add("marker '$m', expected 'x'") }
        if (-not ($script:last -ceq 'files: 5')) { $p.Add('files: 5 not printed') }
    }
    Step 'build-args: @{ Flag = $true; N = 3 } arrives as a set switch and N = 3' {
        param($p)
        $d = Dirs 'bsw'
        $prm = Std $happy 'v0.1.0' $d
        $prm.BuildArgs = @{ Flag = $true; N = 3 }
        Release $prm
        Expect $p 0 'release: '
        $z = Join-Path $d.Out 'fixture-0.1.0.zip'
        if (-not (Test-Path $z)) { $p.Add('no zip'); return }
        $a = Zip-Text $z 'NuclearNightmare/Binaries/Win64/ue4ss/Mods/Fixture/Scripts/args.txt'
        if ($a -cne 'Flag=True N=3') { $p.Add("build saw '$a', expected 'Flag=True N=3'") }
        $names = (Zip-List $z) | ForEach-Object { $_.Split('|')[0] }
        if ($names -clike '*/marker.txt') { $p.Add('a stray value reached the build (marker.txt written)') }
    }
    Step 'build-args: a value that is not a string, number or $true is refused' {
        param($p)
        foreach ($bad in @(@{ Marker = @('a', 'b') }, @{ Flag = $false }, @{ 'bad-key' = 'x' })) {
            $d = Dirs "bab$($script:total)$([guid]::NewGuid().ToString('N').Substring(0, 4))"
            $prm = Std $happy 'v0.1.0' $d
            $prm.BuildArgs = $bad
            Release $prm
            Expect-Refused $p '-BuildArgs' $d.Out $d.Work
        }
    }
    Step 'repo: from a github.com origin; -KeepWorkDir keeps the clone; -License/-NexusUrl' {
        param($p)
        $r = New-Fixture 'origin' -Mod @{ id = 'someone.fixture-mod' }
        Fix-Git $r remote add origin 'https://github.com/someone/fixture-mod.git'
        $d = Dirs 'origin'
        $prm = Std $r 'v0.1.0' $d
        $prm.KeepWorkDir = $true
        $prm.License = 'Apache-2.0'
        $prm.NexusUrl = 'https://www.nexusmods.com/nuclearnightmare/mods/1'
        Release $prm
        Expect $p 0 'release: '
        $f = Get-Content (Join-Path $d.Out 'fixture-mod-0.1.0.entry.json') -Raw | ConvertFrom-Json
        if ($f.repo -cne 'someone/fixture-mod' -or $f.publisher -cne 'someone') { $p.Add("repo/publisher $($f.repo)/$($f.publisher)") }
        if ($f.versions[0].url -cnotlike 'https://github.com/someone/fixture-mod/releases/download/v0.1.0/*') { $p.Add("url $($f.versions[0].url)") }
        if ($f.license -cne 'Apache-2.0' -or $f.nexus_url -cne $prm.NexusUrl) { $p.Add('license/nexus_url not taken from the parameters') }
        if (-not (Test-Path (Join-Path $d.Work 'build/package'))) { $p.Add('work folder not kept') }
        $prm2 = Std $r 'v0.1.0' $d
        Release $prm2
        Expect-Refused $p '-WorkDir already exists' (Join-Path $tmp 'nothing') $null
        if (-not (Test-Path $d.Work)) { $p.Add('an existing -WorkDir was deleted') }
        $prm3 = Std $r 'v0.1.0' (Dirs 'origin-bad')
        $prm3.GitHubRepo = 'not a repo'
        Release $prm3
        Expect-Refused $p '-GitHubRepo' $null $null
    }

    # --- refusals ---------------------------------------------------------------------------------------
    Step 'version-mismatch: mod.json 0.1.0 tagged v0.2.0 is refused, naming both' {
        param($p)
        $r = New-Fixture 'vm' -tag 'v0.2.0'
        $d = Dirs 'vm'
        Release (Std $r 'v0.2.0' $d)
        Expect-Refused $p 'mod.json version 0.1.0 does not match tag v0.2.0' $d.Out $d.Work
    }
    Step 'dirty: a modified tracked file is refused' {
        param($p)
        $r = New-Fixture 'dirty1'
        Add-Content (Join-Path $r 'README.txt') 'edit'
        $d = Dirs 'dirty1'
        Release (Std $r 'v0.1.0' $d)
        Expect-Refused $p 'is dirty' $d.Out $d.Work
    }
    Step 'dirty: an untracked file is refused' {
        param($p)
        $r = New-Fixture 'dirty2'
        Set-Content (Join-Path $r 'new.txt') 'x'
        $d = Dirs 'dirty2'
        Release (Std $r 'v0.1.0' $d)
        Expect-Refused $p 'is dirty' $d.Out $d.Work
    }
    Step 'bad-tag: v1 and a missing tag are refused' {
        param($p)
        $d = Dirs 'badtag'
        Release (Std $happy 'v1' $d)
        Expect-Refused $p "-Tag 'v1' is not v<semver>" $d.Out $d.Work
        Release (Std $happy 'v9.9.9' $d)
        Expect-Refused $p '-Tag v9.9.9 is not a tag' $d.Out $d.Work
        Release (Std $happy '0.1.0' $d)
        Expect-Refused $p 'is not v<semver>' $d.Out $d.Work
    }
    Step 'not-a-repo: a plain folder and a subfolder of a repo are refused' {
        param($p)
        $d = Dirs 'norepo'
        $plain = Join-Path $tmp 'plain'
        $null = New-Item -ItemType Directory $plain
        Release (Std $plain 'v0.1.0' $d)
        Expect-Refused $p 'is not a git repo' $d.Out $d.Work
        Release (Std (Join-Path $happy 'src') 'v0.1.0' $d)
        Expect-Refused $p 'is not the root of its git repo' $d.Out $d.Work
    }
    Step 'no-build: no build.ps1 at the tag is refused' {
        param($p)
        $r = New-Fixture 'nobuild' -NoBuild
        $d = Dirs 'nobuild'
        Release (Std $r 'v0.1.0' $d)
        Expect-Refused $p 'no build.ps1 at v0.1.0' $d.Out $d.Work
    }
    Step 'build-fails: a build exiting 1 is refused' {
        param($p)
        $r = New-Fixture 'bfail' -Build "Write-Host 'boom'; exit 1"
        $d = Dirs 'bfail'
        Release (Std $r 'v0.1.0' $d)
        Expect-Refused $p 'build.ps1 failed with exit code 1' $d.Out $d.Work
        if (-not ($script:all -like '*boom*')) { $p.Add('build output not shown on stderr') }
    }
    Step 'build-dirties: a build that edits a tracked file is refused' {
        param($p)
        $r = New-Fixture 'bdirty' -Build ($FixtureBuild + "`nAdd-Content (Join-Path `$PSScriptRoot 'README.txt') 'changed'")
        $d = Dirs 'bdirty'
        Release (Std $r 'v0.1.0' $d)
        Expect-Refused $p 'build.ps1 changed the clone' $d.Out $d.Work
    }
    Step 'build-dirties: a build that leaves an untracked non-ignored file is refused' {
        param($p)
        $r = New-Fixture 'bdirty2' -Build ($FixtureBuild + "`nSet-Content (Join-Path `$PSScriptRoot 'stray.txt') 'x'")
        $d = Dirs 'bdirty2'
        Release (Std $r 'v0.1.0' $d)
        Expect-Refused $p 'build.ps1 changed the clone' $d.Out $d.Work
    }

    $badPackages = [ordered]@{
        'Mods/Other/...'      = @{ Src = @{ 'Mods/Other/x.lua' = 'x' }; want = 'package path Mods/Other/x.lua is not' }
        'UE4SS.dll'           = @{ Src = @{ 'Mods/Fixture/dlls/UE4SS.dll' = 'MZ' }; want = 'package path Mods/Fixture/dlls/UE4SS.dll: a mod zip never contains' }
        'dwmapi.dll'          = @{ Src = @{ 'Mods/Fixture/dwmapi.dll' = 'MZ' }; want = 'Mods/Fixture/dwmapi.dll' }
        'changed mod.json'    = @{ PkgModJson = '{ "id": "fixture" }'; want = 'package path Mods/Fixture/mod.json differs' }
        'dev build'           = @{ PkgModJson = '{ "id": "fixture", "version": "0.1.0", "devBuild": "abc123def456" }'; want = 'package is a dev build' }
        'no mod.json'         = @{ NoStandard = $true; Src = @{ 'Mods/Fixture/Scripts/main.lua' = 'x' }; want = 'package path Mods/Fixture/mod.json is missing' }
        'empty package'       = @{ NoStandard = $true; want = 'build/package/ holds no files' }
        'non-PE dll'          = @{ Src = @{ 'Mods/Fixture/dlls/main.dll' = 'not a dll' }; want = 'package path Mods/Fixture/dlls/main.dll is not a PE file' }
        'wrong-case pak name' = @{ Extra = { param($repo, $src) Move-Item (Join-Path $src 'Fixture_P.pak') (Join-Path $src 'x.tmp'); Move-Item (Join-Path $src 'x.tmp') (Join-Path $src 'fixture_P.pak') }; want = 'package path fixture_P.pak is not' }
        'loose root file'     = @{ Src = @{ 'readme.txt' = 'x' }; want = 'package path readme.txt is not' }
    }
    foreach ($name in $badPackages.Keys) {
        $b = $badPackages[$name]
        Step "bad-package: $name is refused, naming the path" {
            param($p)
            $key = "bp$($script:total)"
            $fa = @{}
            foreach ($k in 'Src', 'PkgModJson', 'NoStandard', 'Extra') { if ($b.ContainsKey($k)) { $fa[$k] = $b[$k] } }
            $r = New-Fixture $key @fa
            $d = Dirs $key
            Release (Std $r 'v0.1.0' $d)
            Expect-Refused $p $b.want $d.Out $d.Work
        }
    }

    Step 'bad-pak: a compressed pak is refused' {
        param($p)
        $r = New-Fixture 'pakz' -Extra { param($repo, $src) New-Pak (Join-Path $src 'Fixture_P.pak') @{ 'NuclearNightmare/Content/Fixture/a.txt' = 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa' } -Compress }
        $d = Dirs 'pakz'
        Release (Std $r 'v0.1.0' $d)
        Expect-Refused $p "package path Fixture_P.pak: pak needs 'compression: None'" $d.Out $d.Work
    }
    Step 'bad-pak: a pak with Config/DefaultEngine.ini is refused' {
        param($p)
        $r = New-Fixture 'pakdef' -Extra { param($repo, $src) New-Pak (Join-Path $src 'LogicMods/Fixture.pak') @{ 'NuclearNightmare/Config/DefaultEngine.ini' = '[x]' } }
        $d = Dirs 'pakdef'
        Release (Std $r 'v0.1.0' $d)
        Expect-Refused $p 'package path LogicMods/Fixture.pak: pak ships NuclearNightmare/Config/DefaultEngine.ini' $d.Out $d.Work
    }
    Step 'bad-pak: wrong pak version is refused' {
        param($p)
        $r = New-Fixture 'pakver' -Extra { param($repo, $src) New-Pak (Join-Path $src 'Fixture_P.pak') @{ 'NuclearNightmare/Content/Fixture/a.txt' = 'a' } -Version V8B }
        $d = Dirs 'pakver'
        Release (Std $r 'v0.1.0' $d)
        Expect-Refused $p "package path Fixture_P.pak: pak needs 'version: V11'" $d.Out $d.Work
    }
    Step 'bad-pak: wrong mount point is refused' {
        param($p)
        $r = New-Fixture 'pakmnt' -Extra { param($repo, $src) New-Pak (Join-Path $src 'LogicMods/Fixture.pak') @{ 'NuclearNightmare/Content/Mods/Fixture/ModActor.uasset' = 'a' } -MountPoint '../../../NuclearNightmare/' }
        $d = Dirs 'pakmnt'
        Release (Std $r 'v0.1.0' $d)
        Expect-Refused $p "package path LogicMods/Fixture.pak: pak needs 'mount point: ../../../'" $d.Out $d.Work
    }
    Step 'refusal: an earlier run''s zip, entry, screenshots and icon for the same version are removed' {
        param($p)
        $r = New-Fixture 'stale' -Extra { param($repo, $src) New-Pak (Join-Path $src 'Fixture_P.pak') @{ 'NuclearNightmare/Content/Fixture/a.txt' = 'a' } -Version V8B }
        $d = Dirs 'stale'
        $null = New-Item -ItemType Directory $d.Out
        Set-Content (Join-Path $d.Out 'fixture-0.1.0.zip') 'old'
        Set-Content (Join-Path $d.Out 'fixture-0.1.0.entry.json') '{}'
        Set-Content (Join-Path $d.Out 'fixture-0.1.0-screenshot-1.png') 'old'
        Set-Content (Join-Path $d.Out 'fixture-0.1.0-screenshot-6.jpg') 'old'
        Set-Content (Join-Path $d.Out 'fixture-0.1.0-icon.png') 'old'
        Release (Std $r 'v0.1.0' $d)
        Expect-Refused $p "pak needs 'version: V11'" $d.Out $d.Work
    }
    if (-not $IsWindows) { Write-Host 'SKIP real PE dll: abi-check needs Windows and a Windows DLL' -ForegroundColor Yellow }
    elseif ($env:NN_CI -eq '1' -and -not (Test-Path -LiteralPath (Join-Path (Split-Path (Split-Path (Split-Path $PSScriptRoot))) 'mods/cpp-spike/abi-check.ps1'))) {
        Write-Host 'SKIP (CI): real PE dll: mods/cpp-spike/abi-check.ps1 (Windows-only, an ignored mod repo) is not in the mirror' -ForegroundColor Yellow
    }
    else { Step 'real PE dll: a DLL without UE4SS imports passes abi-check' {
        param($p)
        $sys = Join-Path $env:SystemRoot 'System32/version.dll' # portable-ok: runs only under $IsWindows
        $r = New-Fixture 'pe' -Extra { param($repo, $src) $null = New-Item -ItemType Directory -Force (Join-Path $src 'Mods/Fixture/dlls'); Copy-Item $sys (Join-Path $src 'Mods/Fixture/dlls/main.dll') }
        $d = Dirs 'pe'
        Release (Std $r 'v0.1.0' $d)
        Expect $p 0 'release: '
        if (-not ($script:all -like '*missing: 0*')) { $p.Add('abi-check output (missing: 0) not seen on stderr') }
        $names = (Zip-List (Join-Path $d.Out 'fixture-0.1.0.zip')) | ForEach-Object { $_.Split('|')[0] }
        if ($names -cnotcontains 'NuclearNightmare/Binaries/Win64/ue4ss/Mods/Fixture/dlls/main.dll') { $p.Add('main.dll not in the zip') }
    } }
    Step 'bad-pak: a file named .pak that is not a pak is refused' {
        param($p)
        $r = New-Fixture 'paknot' -Src @{ 'Fixture_P.pak' = 'not a pak' }
        $d = Dirs 'paknot'
        Release (Std $r 'v0.1.0' $d)
        Expect-Refused $p 'package path Fixture_P.pak' $d.Out $d.Work
    }

    $iniRepo = New-Fixture 'ini' -Extra { param($repo, $src) New-Pak (Join-Path $src 'Fixture_P.pak') @{ 'NuclearNightmare/Config/Windows/WindowsEngine.ini' = '[SystemSettings]' } }
    Step 'ini-guard: game pak without WindowsEngine.ini is ok' {
        param($p)
        $d = Dirs 'ini-ok'
        Release (Std $iniRepo 'v0.1.0' $d)
        Expect $p 0 'release: '
    }
    Step 'ini-guard: game pak that ships WindowsEngine.ini is refused' {
        param($p)
        $d = Dirs 'ini-yes'
        $prm = Std $iniRepo 'v0.1.0' $d
        $prm.Instance = $instYes
        Release $prm
        Expect-Refused $p 'the game now ships NuclearNightmare/Config/Windows/WindowsEngine.ini' $d.Out $d.Work
    }
    Step 'ini-guard: no game pak (no instance) is refused' {
        param($p)
        foreach ($i in $instNone, (Join-Path $tmp 'inst-missing')) {
            $d = Dirs "ini-none$([guid]::NewGuid().ToString('N').Substring(0, 4))"
            $prm = Std $iniRepo 'v0.1.0' $d
            $prm.Instance = $i
            Release $prm
            Expect-Refused $p 'the game pak to check it against is missing' $d.Out $d.Work
        }
    }

    $badMods = [ordered]@{
        'wrong ue4ss'       = @{ Mod = @{ ue4ss = 'v3.0.1-9999-gdeadbeef' }; want = "mod.json field ue4ss: 'v3.0.1-9999-gdeadbeef' is not the pinned" }
        'bad scope'         = @{ Mod = @{ scope = 'everyone' }; want = "mod.json field scope: 'everyone'" }
        'retired scope all' = @{ Mod = @{ scope = 'all' }; want = "mod.json field scope: 'all' is not one of client, host, host-plus, both" }
        'missing scope'     = @{ Mod = @{ scope = $null }; want = "mod.json field scope: '' is not one of client, host, host-plus, both" }
        'empty scope'       = @{ Mod = @{ scope = '' }; want = "mod.json field scope: '' is not one of client, host, host-plus, both" }
        'wrong-case scope'  = @{ Mod = @{ scope = 'Host' }; want = "mod.json field scope: 'Host' is not one of client, host, host-plus, both" }
        'scope either'      = @{ Mod = @{ scope = 'either' }; want = "mod.json field scope: 'either' is not one of client, host, host-plus, both" }
        'bad id'            = @{ Mod = @{ id = '../evil' }; want = 'mod.json field id' }
        'bare id'           = @{ Mod = @{ id = 'fixture' }; want = "mod.json field id: 'fixture': an id needs a namespace" }
        'https id'          = @{ Mod = @{ id = 'https://github.com/NuclearNightmare-Community.fixture' }; want = 'an id is not a URL' }
        'bad displayName'   = @{ Mod = @{ displayName = 'Fix ture ' }; want = 'mod.json field displayName: displayName must not start or end with a space' }
        'long displayName'  = @{ Mod = @{ displayName = ('x' * 65) }; want = 'mod.json field displayName: displayName must be 1 to 64' }
        'built-in dep'      = @{ Mod = @{ dependsOn = @([ordered]@{ id = 'bpmodloadermod'; version = '>=1.0.0' }) }; want = "mod.json field dependsOn[0]: 'bpmodloadermod' is the UE4SS built-in mod BPModLoaderMod; UE4SS always ships it" }
        'built-in shared'   = @{ Mod = @{ dependsOn = @([ordered]@{ id = 'nuclearnightmare-community.nucleus'; version = '>=0.10.0' }, [ordered]@{ id = 'Shared'; version = '1.0.0' }) }; want = "mod.json field dependsOn[1]: 'Shared' is the UE4SS built-in mod shared" }
        'bare dep id'       = @{ Mod = @{ dependsOn = @([ordered]@{ id = 'nucleus'; version = '>=0.10.0' }) }; want = "mod.json field dependsOn[0].id: 'nucleus': an id needs a namespace" }
        'dep no version'    = @{ Mod = @{ dependsOn = @([ordered]@{ id = 'nuclearnightmare-community.nucleus' }) }; want = 'mod.json field dependsOn[0]: not an object with string id and version' }
        'dep string'        = @{ Mod = @{ dependsOn = @('nuclearnightmare-community.nucleus') }; want = 'mod.json field dependsOn[0]: not an object' }
        'bad name'          = @{ Mod = @{ name = 'Fix ture' }; want = 'mod.json field name' }
        'missing game'      = @{ Mod = @{ game = $null }; want = 'mod.json field game' }
        'empty game build'  = @{ Mod = @{ game = [ordered]@{ version = 'V8.1.2'; build = '' } }; want = 'mod.json field game' }
        'unverified deny'   = @{ Mod = @{ game = [ordered]@{ version = 'V8.1.2'; build = '1'; unverified = 'deny' } }; want = "mod.json field game.unverified: 'deny' is not 'allow' (leave it out for the default)" }
        'unverified Allow'  = @{ Mod = @{ game = [ordered]@{ version = 'V8.1.2'; build = '1'; unverified = 'Allow' } }; want = "mod.json field game.unverified: 'Allow' is not 'allow'" }
        'unverified empty'  = @{ Mod = @{ game = [ordered]@{ version = 'V8.1.2'; build = '1'; unverified = '' } }; want = "mod.json field game.unverified: '' is not 'allow'" }
        'unverified true'   = @{ Mod = @{ game = [ordered]@{ version = 'V8.1.2'; build = '1'; unverified = $true } }; want = "mod.json field game.unverified: 'True' is not 'allow'" }
        'unverified null'   = @{ Mod = @{ game = [ordered]@{ version = 'V8.1.2'; build = '1'; unverified = $null } }; want = "mod.json field game.unverified: 'null' is not 'allow'" }
        'dependsOn object'  = @{ Mod = @{ dependsOn = [ordered]@{ id = 'nucleus' } }; want = 'mod.json field dependsOn' }
        'missing dependsOn' = @{ Mod = @{ dependsOn = $null }; want = 'mod.json field dependsOn' }
        'missing description' = @{ Mod = @{ description = $null }; want = 'mod.json field description: missing or not a string' }
        'empty description' = @{ Mod = @{ description = '' }; want = 'mod.json field description: must be 1 to 280 characters (has 0)' }
        'long description'  = @{ Mod = @{ description = ('x' * 281) }; want = 'mod.json field description: must be 1 to 280 characters (has 281)' }
        'description newline' = @{ Mod = @{ description = "a`nb" }; want = 'mod.json field description: must not contain control characters' }
        'description edge space' = @{ Mod = @{ description = 'A fixture. ' }; want = 'mod.json field description: must not start or end with a space' }
        'description bidi override' = @{ Mod = @{ description = "A $([char]0x202E)fixture" }; want = 'mod.json field description: must not contain control characters' }
        'description C1 NEL' = @{ Mod = @{ description = "A $([char]0x85)fixture" }; want = 'mod.json field description: must not contain control characters' }
        'description leading NBSP' = @{ Mod = @{ description = "$([char]0xA0)A fixture." }; want = 'mod.json field description: must not start or end with a space' }
        'description number' = @{ Mod = @{ description = 5 }; want = 'mod.json field description: missing or not a string' }
        'missing categories' = @{ Mod = @{ categories = $null }; want = 'mod.json field categories: missing or not an array' }
        'categories string' = @{ Mod = @{ categories = 'qol' }; want = 'mod.json field categories: missing or not an array' }
        'no categories'     = @{ Mod = @{ categories = @() }; want = 'mod.json field categories: must list 1 to 3 categories (has 0)' }
        'four categories'   = @{ Mod = @{ categories = @('qol', 'ui', 'tools', 'maps') }; want = 'mod.json field categories: must list 1 to 3 categories (has 4)' }
        'duplicate category' = @{ Mod = @{ categories = @('ui', 'ui') }; want = "mod.json field categories[1]: 'ui' is listed more than once" }
        'category number'   = @{ Mod = @{ categories = @('ui', 7) }; want = 'mod.json field categories[1]: not a string' }
        'unknown category'  = @{ Mod = @{ categories = @('fun') }; want = "mod.json field categories[0]: 'fun' is not one of gameplay, content, visuals, audio, ui, qol, tools, library, performance, multiplayer, localization, overhaul, bug-fixes, maps (categories.md)" }
    }
    foreach ($name in $badMods.Keys) {
        $b = $badMods[$name]
        Step "bad-mod-json: $name is refused" {
            param($p)
            $key = "bm$($script:total)"
            $r = New-Fixture $key -Mod $b.Mod
            $d = Dirs $key
            Release (Std $r 'v0.1.0' $d)
            Expect-Refused $p $b.want $d.Out $d.Work
        }
    }
    Step 'game.unverified allow: the entry carries it; index add and verify.ps1 accept it' {
        param($p)
        $r = New-Fixture 'unv' -Mod @{ game = [ordered]@{ version = 'V8.1.2'; build = '1'; unverified = 'allow' } }
        $d = Dirs 'unv'
        Release (Std $r 'v0.1.0' $d)
        Expect $p 0 'release: '
        $ef = Join-Path $d.Out 'fixture-0.1.0.entry.json'
        if (-not (Test-Path $ef)) { $p.Add('no entry'); return }
        $g = (Get-Content $ef -Raw | ConvertFrom-Json).versions[0].game
        if ($g.unverified -cne 'allow') { $p.Add("entry game: $($g | ConvertTo-Json -Compress)") }
        $cat = Join-Path $tmp 'catalog-unv'
        $null = New-Item -ItemType Directory $cat
        Run $cat $indexTool @('add', '-Entry', $ef); Expect $p 0 'added: nuclearnightmare-community.fixture 0.1.0'
        Run $cat $indexTool @('sign-index', '-SecretKey', $sec, '-TrustedKeys', $trustFile, '-Minisign', $Minisign); Expect $p 0 'signed: '
        Run $cat $verify @('-Index', 'index.json', '-Package', (Join-Path $d.Out 'fixture-0.1.0.zip'), '-Id', 'nuclearnightmare-community.fixture', '-Version', '0.1.0', '-TrustedKeys', $trustFile, '-Minisign', $Minisign)
        Expect $p 0 'outcome: ok'
        # Bad values in an index signed anyway: verify.ps1 says invalid-index with the exact message (shown text cut at 40).
        $rows = [ordered]@{
            'deny' = @('"deny"', 'deny'); 'Allow' = @('"Allow"', 'Allow'); 'empty' = @('""', ''); 'true' = @('true', 'True')
            'one' = @('1', '1'); 'null' = @('null', 'null'); 'object' = @('{"a": 1}', 'PSCustomObject')
            'long' = @(('"' + ('x' * 50) + '"'), (('x' * 40) + '...'))
        }
        $n = 0
        foreach ($k in $rows.Keys) {
            $n++
            $cat2 = Join-Path $tmp "catalog-unv-bad$n"
            $null = New-Item -ItemType Directory $cat2
            Run $cat2 $indexTool @('add', '-Entry', $ef); Expect $p 0 'added: '
            $ixp = Join-Path $cat2 'index.json'
            $raw = Get-Content $ixp -Raw
            if ($raw -cnotmatch '"unverified":\s*"allow"') { $p.Add('index lacks unverified'); return }
            Set-Content -LiteralPath $ixp -Value ($raw -creplace '"unverified":\s*"allow"', "`"unverified`": $($rows[$k][0])") -Encoding utf8NoBOM -NoNewline
            # index.ps1 sign-index refuses an invalid index, so sign by hand.
            $null = & $Minisign -S -s $sec -m $ixp -x "$ixp.minisig" -t "serial=$((Get-Content $ixp -Raw | ConvertFrom-Json).serial)" 2>&1
            if ($LASTEXITCODE -ne 0) { $p.Add('minisign failed'); return }
            Run $cat2 $verify @('-Index', 'index.json', '-Package', (Join-Path $d.Out 'fixture-0.1.0.zip'), '-Id', 'nuclearnightmare-community.fixture', '-Version', '0.1.0', '-TrustedKeys', $trustFile, '-Minisign', $Minisign)
            $wantMsg = "message: field packages[nuclearnightmare-community.fixture].versions[0.1.0].game.unverified: '$($rows[$k][1])' is not 'allow' (leave it out for the default)"
            if (-not (($script:last | Where-Object { $_ -ceq 'outcome: invalid-index' }) -and ($script:last | Where-Object { $_ -ceq $wantMsg }))) { $p.Add("${k}: no exact invalid-index: $($script:last -join ' | ')") }
        }
    }
    # --- screenshots ------------------------------------------------------------------------------------
    $twoShots = @([ordered]@{ file = 'docs/shots/map.png'; caption = 'The map with markers' }, [ordered]@{ file = 'docs/Shot2.JPEG'; caption = 'A marker up close' })
    $shotRepo = New-Fixture 'shots' -Mod @{ screenshots = $twoShots } -Extra {
        param($repo, $src)
        New-Image (Join-Path $repo 'docs/shots/map.png') 640 360 'png'
        New-Image (Join-Path $repo 'docs/Shot2.JPEG') 1280 720 'jpeg'
    }
    $sd = Dirs 'shots'
    Step 'screenshots: two are written unchanged next to the zip, listed on the version and printed' {
        param($p)
        Release (Std $shotRepo 'v0.1.0' $sd)
        Expect $p 0 'release: '
        $want = @(
            @{ Src = 'docs/shots/map.png'; Asset = 'fixture-0.1.0-screenshot-1.png'; Caption = 'The map with markers'; W = 640; H = 360 }
            @{ Src = 'docs/Shot2.JPEG'; Asset = 'fixture-0.1.0-screenshot-2.jpg'; Caption = 'A marker up close'; W = 1280; H = 720 })
        $names = @(Get-ChildItem -LiteralPath $sd.Out -Name | Sort-Object)
        $expectNames = @('fixture-0.1.0-screenshot-1.png', 'fixture-0.1.0-screenshot-2.jpg', 'fixture-0.1.0.entry.json', 'fixture-0.1.0.zip') | Sort-Object
        if (($names -join ',') -cne ($expectNames -join ',')) { $p.Add("out files: $($names -join ', ')") }
        $lines = @($script:last | Where-Object { $_.StartsWith('screenshot: ') })
        $wantLines = @($want | ForEach-Object { "screenshot: $(Join-Path $sd.Out $_.Asset)" })
        if (($lines -join '|') -cne ($wantLines -join '|')) { $p.Add("screenshot lines: $($lines -join ' | ')") }
        $ef = Join-Path $sd.Out 'fixture-0.1.0.entry.json'
        if (-not (Test-Path $ef)) { $p.Add('no entry'); return }
        $v = (Get-Content $ef -Raw | ConvertFrom-Json -DateKind String -Depth 64).versions[0]
        if (@($v.screenshots).Count -ne 2) { $p.Add("entry screenshots: $($v.screenshots | ConvertTo-Json -Compress)"); return }
        for ($i = 0; $i -lt 2; $i++) {
            $w = $want[$i]; $s = $v.screenshots[$i]
            $srcBytes = [IO.File]::ReadAllBytes((Join-Path $shotRepo $w.Src))
            $outFile = Join-Path $sd.Out $w.Asset
            if (-not (Test-Path $outFile)) { $p.Add("no $($w.Asset)"); continue }
            $outBytes = [IO.File]::ReadAllBytes($outFile)
            if ([Convert]::ToHexString($srcBytes) -cne [Convert]::ToHexString($outBytes)) { $p.Add("$($w.Asset) bytes differ from $($w.Src)") }
            $sha = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($outBytes)).ToLowerInvariant()
            if ((@($s.PSObject.Properties.Name) -join ',') -cne 'url,caption,sha256,size,width,height') { $p.Add("screenshot[$i] fields $(@($s.PSObject.Properties.Name) -join ',')") }
            if ($s.url -cne "https://github.com/NuclearNightmare-Community/fixture/releases/download/v0.1.0/$($w.Asset)") { $p.Add("screenshot[$i] url $($s.url)") }
            if ($s.caption -cne $w.Caption -or $s.sha256 -cne $sha -or $s.size -ne $outBytes.Length -or $s.width -ne $w.W -or $s.height -ne $w.H) {
                $p.Add("screenshot[$i] $($s | ConvertTo-Json -Compress)")
            }
        }
        if (Get-ChildItem $sd.Out -Filter '*.partial') { $p.Add('partial files left behind') }
    }
    Step 'screenshots: the entry goes through index.ps1 add and sign-index; verify.ps1 is ok' {
        param($p)
        $cat = Join-Path $tmp 'catalog-shots'
        $null = New-Item -ItemType Directory $cat
        Run $cat $indexTool @('add', '-Entry', (Join-Path $sd.Out 'fixture-0.1.0.entry.json')); Expect $p 0 'added: nuclearnightmare-community.fixture 0.1.0'
        $ix = Get-Content (Join-Path $cat 'index.json') -Raw | ConvertFrom-Json -DateKind String -Depth 64
        if (@($ix.packages[0].versions[0].screenshots).Count -ne 2) { $p.Add('index version lacks the screenshots') }
        Run $cat $indexTool @('sign-index', '-SecretKey', $sec, '-TrustedKeys', $trustFile, '-Minisign', $Minisign); Expect $p 0 'signed: '
        Run $cat $verify @('-Index', 'index.json', '-Package', (Join-Path $sd.Out 'fixture-0.1.0.zip'), '-Id', 'nuclearnightmare-community.fixture', '-Version', '0.1.0', '-TrustedKeys', $trustFile, '-Minisign', $Minisign)
        Expect $p 0 'outcome: ok'
    }
    Step 'screenshots: an empty list gives no screenshots field and no screenshot output' {
        param($p)
        $r = New-Fixture 'shots0' -Mod @{ screenshots = @() }
        $d = Dirs 'shots0'
        Release (Std $r 'v0.1.0' $d)
        Expect $p 0 'release: '
        if ($script:last | Where-Object { $_.StartsWith('screenshot: ') }) { $p.Add('screenshot: line printed') }
        $ef = Join-Path $d.Out 'fixture-0.1.0.entry.json'
        if (-not (Test-Path $ef)) { $p.Add('no entry'); return }
        if ((Get-Content $ef -Raw | ConvertFrom-Json).versions[0].PSObject.Properties.Name -ccontains 'screenshots') { $p.Add('entry has screenshots') }
        if ((Get-Content $ef -Raw | ConvertFrom-Json).versions[0].PSObject.Properties.Name -ccontains 'icon') { $p.Add('entry has an icon') }
        if ($script:last | Where-Object { $_.StartsWith('icon: ') }) { $p.Add('icon: line printed') }
        $names = @(Get-ChildItem -LiteralPath $d.Out -Name | Sort-Object)
        if (($names -join ',') -cne 'fixture-0.1.0.entry.json,fixture-0.1.0.zip') { $p.Add("out files: $($names -join ', ')") }
    }
    $shot = { param($file, $cap = 'A shot') [ordered]@{ file = $file; caption = $cap } }
    # Img: images drawn into the repo before the commit, @(path, width, height[, format[, pad to bytes]]).
    $a = @('shots/a.png', 640, 360)
    $badShots = [ordered]@{
        'missing file'    = @{ Shots = @(& $shot 'shots/none.png'); want = "mod.json field screenshots[0].file: 'shots/none.png' is not in the repo" }
        'dot-dot path'    = @{ Shots = @(& $shot '../x.png'); want = "mod.json field screenshots[0].file: '../x.png' is not a repo-relative path" }
        'backslash path'  = @{ Shots = @(& $shot 'shots\a.png'); Img = @(, $a); want = "mod.json field screenshots[0].file: 'shots\a.png' is not a repo-relative path" } # portable-ok: a backslash path is the case under test
        'seven'           = @{ Shots = @(1..7 | ForEach-Object { & $shot "shots/$_.png" }); want = 'mod.json field screenshots: must list at most 6 (has 7)' }
        'duplicate file'  = @{ Shots = @((& $shot 'shots/a.png'), (& $shot 'Shots/A.PNG')); Img = @(, $a); want = "mod.json field screenshots[1].file: 'Shots/A.PNG' is listed more than once" }
        'caption 81'      = @{ Shots = @(& $shot 'shots/a.png' ('x' * 81)); Img = @(, $a); want = 'mod.json field screenshots[0].caption: must be 1 to 80 characters (has 81)' }
        'no caption'      = @{ Shots = @([ordered]@{ file = 'shots/a.png' }); Img = @(, $a); want = 'mod.json field screenshots[0].caption: missing or not a string' }
        'caption newline' = @{ Shots = @(& $shot 'shots/a.png' "a`nb"); Img = @(, $a); want = 'mod.json field screenshots[0].caption: must not contain control characters' }
        'not a list'      = @{ Shots = [ordered]@{ file = 'shots/a.png'; caption = 'x' }; Img = @(, $a); want = 'mod.json field screenshots: not an array' }
        'gif'             = @{ Shots = @(& $shot 'shots/a.gif'); Img = @(, @('shots/a.gif', 640, 360)); want = "mod.json field screenshots[0].file: 'shots/a.gif' does not end in .png, .jpg or .jpeg" }
        'png named jpg'   = @{ Shots = @(& $shot 'shots/a.jpg'); Img = @(, @('shots/a.jpg', 640, 360, 'png')); want = "mod.json field screenshots[0].file: 'shots/a.jpg' holds a PNG image but is named .jpg" }
        'jpeg named png'  = @{ Shots = @(& $shot 'shots/a.png'); Img = @(, @('shots/a.png', 640, 360, 'jpeg')); want = "mod.json field screenshots[0].file: 'shots/a.png' holds a JPEG image but is named .png" }
        'not an image'    = @{ Shots = @(& $shot 'shots/a.png'); Extra = { param($repo, $src) Write-Bytes (Join-Path $repo 'shots/a.png') (Utf8 'not an image') }; want = "mod.json field screenshots[0].file: 'shots/a.png' is neither a PNG nor a JPEG" }
        '100x100'         = @{ Shots = @(& $shot 'shots/a.png'); Img = @(, @('shots/a.png', 100, 100)); want = "mod.json field screenshots[0].file: 'shots/a.png' is 100x100 pixels; 320x180 to 3840x2160 allowed" }
        '4000x2000'       = @{ Shots = @(& $shot 'shots/a.png'); Img = @(, @('shots/a.png', 4000, 2000)); want = "mod.json field screenshots[0].file: 'shots/a.png' is 4000x2000 pixels" }
        '2 MiB + 1'       = @{ Shots = @(& $shot 'shots/a.png'); Img = @(, @('shots/a.png', 640, 360, 'png', 2097153)); want = "mod.json field screenshots[0].file: 'shots/a.png' must be 1 to 2097152 bytes (has 2097153)" }
        'empty file'      = @{ Shots = @(& $shot 'shots/a.png'); Extra = { param($repo, $src) Write-Bytes (Join-Path $repo 'shots/a.png') ([byte[]]::new(0)) }; want = "mod.json field screenshots[0].file: 'shots/a.png' must be 1 to 2097152 bytes (has 0)" }
        'folder'          = @{ Shots = @(& $shot 'shots.png'); Img = @(, @('shots.png/a.png', 640, 360)); want = "mod.json field screenshots[0].file: 'shots.png' is a folder, not a file" }
        # A link committed to git (mode 120000): without symlink rights the clone holds a text file with the target
        # path, with them a link; either way it is refused. The link check itself: run-modid-tests.ps1 (a junction).
        'link'            = @{ Shots = @(& $shot 'shots/link.png'); Img = @(, $a); Link = $true; want = "mod.json field screenshots[0].file: 'shots/link.png' "
            Extra = {
                param($repo, $src)
                Write-Bytes (Join-Path $repo 'shots/link.png') ([Text.Encoding]::ASCII.GetBytes('a.png'))
                $sha = "$(& git -C $repo hash-object -w -- shots/link.png)".Trim()
                Fix-Git $repo update-index --add --cacheinfo "120000,$sha,shots/link.png"
            } }
    }
    foreach ($name in $badShots.Keys) {
        $b = $badShots[$name]
        Step "bad-screenshot: $name is refused, leaving no zip, entry or screenshot" {
            param($p)
            $key = "bs$($script:total)"
            $img = $b.Img
            $ex = $b.Extra
            $fa = @{ Mod = @{ screenshots = $b.Shots } }
            $fa.Extra = { param($repo, $src) foreach ($i in $img) { New-Image (Join-Path $repo $i[0]) $i[1] $i[2] $(if ($i.Count -gt 3) { $i[3] } else { 'png' }) -PadTo $(if ($i.Count -gt 4) { $i[4] } else { 0 }) }; if ($ex) { & $ex $repo $src } }
            $r = New-Fixture $key @fa
            $d = Dirs $key
            Release (Std $r 'v0.1.0' $d)
            Expect-Refused $p $b.want $d.Out $d.Work
            if ($b.Link -and -not ("$($script:last[0])" -match 'is a link|is neither a PNG nor a JPEG')) { $p.Add('the link was not refused as a link or as not an image') }
        }
    }
    Step 'bad-screenshot: another version''s screenshot outputs are kept' {
        param($p)
        $d = Dirs 'bsother'
        $null = New-Item -ItemType Directory $d.Out
        $keep = Join-Path $d.Out 'fixture-0.1.0-rc.1-screenshot-1.png'
        Set-Content $keep 'other'
        $r = New-Fixture 'bsother' -Mod @{ screenshots = @(& $shot 'shots/none.png') }
        Release (Std $r 'v0.1.0' $d)
        Expect $p 1 'refused: mod.json field screenshots[0]'
        if (-not (Test-Path $keep)) { $p.Add('another version''s screenshot was deleted') }
    }

    # --- icon (spec-mod-manager-v2 story 10) ------------------------------------------------------------
    $iconRepo = New-Fixture 'icon' -Mod @{ icon = 'art/icon.png' } -Extra { param($repo, $src) New-Image (Join-Path $repo 'art/icon.png') 128 128 'png' }
    $id2 = Dirs 'icon'
    Step 'icon: written unchanged next to the zip, on the version as {url, sha256, size}, and printed' {
        param($p)
        Release (Std $iconRepo 'v0.1.0' $id2)
        Expect $p 0 'release: '
        $names = @(Get-ChildItem -LiteralPath $id2.Out -Name | Sort-Object)
        $expectNames = @('fixture-0.1.0-icon.png', 'fixture-0.1.0.entry.json', 'fixture-0.1.0.zip') | Sort-Object
        if (($names -join ',') -cne ($expectNames -join ',')) { $p.Add("out files: $($names -join ', ')") }
        $outFile = Join-Path $id2.Out 'fixture-0.1.0-icon.png'
        $lines = @($script:last | Where-Object { $_.StartsWith('icon: ') })
        if (($lines -join '|') -cne "icon: $outFile") { $p.Add("icon lines: $($lines -join ' | ')") }
        if (-not (Test-Path $outFile)) { $p.Add('no icon file'); return }
        $srcBytes = [IO.File]::ReadAllBytes((Join-Path $iconRepo 'art/icon.png'))
        $outBytes = [IO.File]::ReadAllBytes($outFile)
        if ([Convert]::ToHexString($srcBytes) -cne [Convert]::ToHexString($outBytes)) { $p.Add('icon bytes differ from art/icon.png') }
        $ef = Join-Path $id2.Out 'fixture-0.1.0.entry.json'
        $v = (Get-Content $ef -Raw | ConvertFrom-Json -DateKind String -Depth 64).versions[0]
        $sha = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($outBytes)).ToLowerInvariant()
        if ($null -eq $v.icon -or (@($v.icon.PSObject.Properties.Name) -join ',') -cne 'url,sha256,size') { $p.Add("entry icon: $($v.icon | ConvertTo-Json -Compress)"); return }
        if ($v.icon.url -cne 'https://github.com/NuclearNightmare-Community/fixture/releases/download/v0.1.0/fixture-0.1.0-icon.png' -or
            $v.icon.sha256 -cne $sha -or $v.icon.size -ne $outBytes.Length) { $p.Add("entry icon: $($v.icon | ConvertTo-Json -Compress)") }
        if (Get-ChildItem $id2.Out -Filter '*.partial') { $p.Add('partial files left behind') }
    }
    Step 'icon: the entry goes through index.ps1 add and sign-index; verify.ps1 is ok' {
        param($p)
        $cat = Join-Path $tmp 'catalog-icon'
        $null = New-Item -ItemType Directory $cat
        Run $cat $indexTool @('add', '-Entry', (Join-Path $id2.Out 'fixture-0.1.0.entry.json')); Expect $p 0 'added: nuclearnightmare-community.fixture 0.1.0'
        $ix = Get-Content (Join-Path $cat 'index.json') -Raw | ConvertFrom-Json -DateKind String -Depth 64
        if (-not $ix.packages[0].versions[0].icon.url) { $p.Add('index version lacks the icon') }
        Run $cat $indexTool @('sign-index', '-SecretKey', $sec, '-TrustedKeys', $trustFile, '-Minisign', $Minisign); Expect $p 0 'signed: '
        Run $cat $verify @('-Index', 'index.json', '-Package', (Join-Path $id2.Out 'fixture-0.1.0.zip'), '-Id', 'nuclearnightmare-community.fixture', '-Version', '0.1.0', '-TrustedKeys', $trustFile, '-Minisign', $Minisign)
        Expect $p 0 'outcome: ok'
    }
    # Each bad icon comes with a valid screenshot, so the refusal is seen to leave no screenshot either.
    # Img: @(path, width, height[, format[, pad to bytes]]).
    $badIcons = [ordered]@{
        'missing file'   = @{ Icon = 'art/none.png'; want = "mod.json field icon: 'art/none.png' is not in the repo" }
        'dot-dot path'   = @{ Icon = '../i.png'; want = "mod.json field icon: '../i.png' is not a repo-relative path" }
        'jpg name'       = @{ Icon = 'art/i.jpg'; Img = @(, @('art/i.jpg', 128, 128, 'jpeg')); want = "mod.json field icon: 'art/i.jpg' does not end in .png" }
        'jpeg named png' = @{ Icon = 'art/i.png'; Img = @(, @('art/i.png', 128, 128, 'jpeg')); want = "mod.json field icon: 'art/i.png' holds a JPEG image but must be a PNG" }
        '100x64'         = @{ Icon = 'art/i.png'; Img = @(, @('art/i.png', 100, 64)); want = "mod.json field icon: 'art/i.png' is 100x64 pixels; a square from 64x64 to 512x512 allowed" }
        '32x32'          = @{ Icon = 'art/i.png'; Img = @(, @('art/i.png', 32, 32)); want = "mod.json field icon: 'art/i.png' is 32x32 pixels" }
        '600x600'        = @{ Icon = 'art/i.png'; Img = @(, @('art/i.png', 600, 600)); want = "mod.json field icon: 'art/i.png' is 600x600 pixels" }
        '256 KiB + 1'    = @{ Icon = 'art/i.png'; Img = @(, @('art/i.png', 128, 128, 'png', 262145)); want = "mod.json field icon: 'art/i.png' must be 1 to 262144 bytes (has 262145)" }
        'a number'       = @{ Icon = 5; want = 'mod.json field icon: not a string of 1 to 200 characters' }
        # A committed link (mode 120000), as for screenshots: refused as a link, or as not an image without symlink rights.
        'link'           = @{ Icon = 'art/link.png'; Img = @(, @('art/i.png', 128, 128)); Link = $true; want = "mod.json field icon: 'art/link.png' "
            Extra = {
                param($repo, $src)
                Write-Bytes (Join-Path $repo 'art/link.png') ([Text.Encoding]::ASCII.GetBytes('i.png'))
                $sha = "$(& git -C $repo hash-object -w -- art/link.png)".Trim()
                Fix-Git $repo update-index --add --cacheinfo "120000,$sha,art/link.png"
            } }
    }
    foreach ($name in $badIcons.Keys) {
        $b = $badIcons[$name]
        Step "bad-icon: $name is refused, leaving no zip, entry, screenshot or icon" {
            param($p)
            $key = "bi$($script:total)"
            $img = @($b.Img) + @(, @('shots/a.png', 640, 360))
            $ex = $b.Extra
            $fa = @{ Mod = @{ icon = $b.Icon; screenshots = @(& $shot 'shots/a.png') } }
            $fa.Extra = { param($repo, $src) foreach ($i in $img) { if ($i) { New-Image (Join-Path $repo $i[0]) $i[1] $i[2] $(if ($i.Count -gt 3) { $i[3] } else { 'png' }) -PadTo $(if ($i.Count -gt 4) { $i[4] } else { 0 }) } }; if ($ex) { & $ex $repo $src } }
            $r = New-Fixture $key @fa
            $d = Dirs $key
            Release (Std $r 'v0.1.0' $d)
            Expect-Refused $p $b.want $d.Out $d.Work
            if ($b.Link -and -not ("$($script:last[0])" -match 'is a link|is neither a PNG nor a JPEG')) { $p.Add('the link was not refused as a link or as not an image') }
        }
    }

    foreach ($sc in 'client', 'host', 'host-plus', 'both') {
        Step "scope: $sc is accepted and copied into the entry" {
            param($p)
            $key = "sc$($script:total)"
            $r = New-Fixture $key -Mod @{ scope = $sc }
            $d = Dirs $key
            Release (Std $r 'v0.1.0' $d)
            Expect $p 0 'release: '
            $ef = Join-Path $d.Out 'fixture-0.1.0.entry.json'
            if (-not (Test-Path -LiteralPath $ef)) { $p.Add('no entry file'); return }
            $v = (Get-Content -LiteralPath $ef -Raw | ConvertFrom-Json -DateKind String -Depth 64).versions[0]
            if ($v.scope -cne $sc) { $p.Add("entry scope '$($v.scope)', expected '$sc'") }
        }
    }
    Step 'ids: a mixed-case id, displayName and dependsOn are normalized into the entry; files and URL use the mod part' {
        param($p)
        $deps = @([ordered]@{ id = 'GitHub.com/NuclearNightmare-Community.Nucleus'; version = '>=0.10.0' })
        $r = New-Fixture 'ids' -tag 'v0.3.0' -Mod @{ id = 'NuclearNightmare-Community.HUD-Clock'; version = '0.3.0'; displayName = 'HUD Clock'; dependsOn = $deps }
        $d = Dirs 'ids'
        Release (Std $r 'v0.3.0' $d)
        Expect $p 0 'release: nuclearnightmare-community.hud-clock 0.3.0'
        $names = @(Get-ChildItem -LiteralPath $d.Out -Name | Sort-Object)
        if (($names -join ',') -cne 'hud-clock-0.3.0.entry.json,hud-clock-0.3.0.zip') { $p.Add("out files: $($names -join ', ')") }
        $f = Get-Content (Join-Path $d.Out 'hud-clock-0.3.0.entry.json') -Raw | ConvertFrom-Json
        if ($f.id -cne 'nuclearnightmare-community.hud-clock' -or $f.repo -cne 'NuclearNightmare-Community/hud-clock' -or $f.name -cne 'Fixture') { $p.Add("id/repo/name $($f.id) $($f.repo) $($f.name)") }
        if ($f.displayName -cne 'HUD Clock') { $p.Add("displayName '$($f.displayName)'") }
        if ((@($f.PSObject.Properties.Name)[0..4] -join ',') -cne 'id,name,displayName,description,categories') { $p.Add("field order $(@($f.PSObject.Properties.Name) -join ',')") }
        if ($f.description -cne 'A fixture mod.' -or $f.categories -isnot [array] -or ($f.categories -join ',') -cne 'qol') { $p.Add("description/categories $($f.description) $($f.categories | ConvertTo-Json -Compress)") }
        $v = $f.versions[0]
        if ($v.url -cne 'https://github.com/NuclearNightmare-Community/hud-clock/releases/download/v0.3.0/hud-clock-0.3.0.zip') { $p.Add("url $($v.url)") }
        if (@($v.dependsOn).Count -ne 1 -or $v.dependsOn[0].id -cne 'nuclearnightmare-community.nucleus' -or $v.dependsOn[0].version -cne '>=0.10.0') { $p.Add("dependsOn $($v.dependsOn | ConvertTo-Json -Compress)") }
    }
    Step 'ownership: -GitHubRepo that does not own the id is refused, naming both' {
        param($p)
        foreach ($repo in 'Other/fixture', 'NuclearNightmare-Community/fixtures') {
            $d = Dirs "own$([guid]::NewGuid().ToString('N').Substring(0, 4))"
            $prm = Std $happy 'v0.1.0' $d
            $prm.GitHubRepo = $repo
            Release $prm
            Expect-Refused $p "repo '$repo' does not own id 'nuclearnightmare-community.fixture'" $d.Out $d.Work
        }
    }
    Step 'ownership: another namespace without -GitHubRepo or a GitHub origin is refused; with -GitHubRepo it is released' {
        param($p)
        $r = New-Fixture 'otherns' -Mod @{ id = 'someone.fixture' }
        $d = Dirs 'otherns'
        Release (Std $r 'v0.1.0' $d)
        Expect-Refused $p 'id someone.fixture is not in the nuclearnightmare-community namespace' $d.Out $d.Work
        $d2 = Dirs 'otherns2'
        $prm = Std $r 'v0.1.0' $d2
        $prm.GitHubRepo = 'Someone/Fixture'
        Release $prm
        Expect $p 0 'release: someone.fixture 0.1.0'
        if (-not (Test-Path (Join-Path $d2.Out 'fixture-0.1.0.entry.json'))) { $p.Add('no fixture-0.1.0.entry.json') }
    }
    # --- map packages (spec-map-mods-v1 story 1) ---------------------------------------------------------
    # A fixture map repo: scope both, category maps, map block, a package of mod.json + CREDITS.md + Fixture_P.pak holding
    # Content/Mods/Fixture/Maps/Test.umap. -Mod overrides mod.json fields; -PakFiles replaces the pak's files; -NoCredits
    # leaves the credits out of the package; -Src adds package files.
    function New-MapFixture([string] $dir, [hashtable] $Mod = @{}, [hashtable] $PakFiles, [switch] $NoCredits, [hashtable] $Src = @{}) {
        $m = @{ scope = 'both'; categories = @('maps'); map = [ordered]@{ level = '/Game/Mods/Fixture/Maps/Test'; name = 'Test Map'; credits = 'CREDITS.md' } }
        foreach ($k in $Mod.Keys) { $m[$k] = $Mod[$k] }
        $pf = if ($PakFiles) { $PakFiles } else { @{ 'NuclearNightmare/Content/Mods/Fixture/Maps/Test.umap' = 'umap' } }
        $nc = $NoCredits.IsPresent
        $extraSrc = $Src
        New-Fixture $dir -Mod $m -Extra {
            param($repo, $srcDir)
            Remove-Item (Join-Path $srcDir 'Mods/Fixture/Scripts') -Recurse -Force
            Remove-Item (Join-Path $srcDir 'LogicMods') -Recurse -Force
            if (-not $nc) { Write-Bytes (Join-Path $srcDir 'Mods/Fixture/CREDITS.md') (Utf8 "Test Map by nobody.`n") }
            New-Pak (Join-Path $srcDir 'Fixture_P.pak') $pf
            foreach ($k in $extraSrc.Keys) { Write-Bytes (Join-Path $srcDir $k) (Utf8 $extraSrc[$k]) }
        }
    }
    Step 'map: a good map package is released; the entry carries no map block' {
        param($p)
        $r = New-MapFixture 'mapok'
        $d = Dirs 'mapok'
        Release (Std $r 'v0.1.0' $d)
        Expect $p 0 'release: nuclearnightmare-community.fixture 0.1.0'
        $zipOk = Join-Path $d.Out 'fixture-0.1.0.zip'
        if (-not (Test-Path $zipOk)) { $p.Add('no zip'); return }
        $names = (Zip-List $zipOk | ForEach-Object { $_.Split('|')[0] }) -join ','
        $want = 'NuclearNightmare/Binaries/Win64/ue4ss/Mods/Fixture/CREDITS.md,NuclearNightmare/Binaries/Win64/ue4ss/Mods/Fixture/mod.json,NuclearNightmare/Content/Paks/Fixture_P.pak'
        if ($names -cne $want) { $p.Add("zip entries: $names") }
        $f = Get-Content (Join-Path $d.Out 'fixture-0.1.0.entry.json') -Raw
        if ($f -match '"map"|Test Map|CREDITS') { $p.Add('the entry mentions the map block') }
        if (($f | ConvertFrom-Json).versions[0].scope -cne 'both') { $p.Add('entry scope is not both') }
    }
    $mapRefusals = @(
        @{ n = 'level outside Game/Mods'; m = @{ map = [ordered]@{ level = '/Game/Other/X'; name = 'T'; credits = 'CREDITS.md' } }; want = 'mod.json field map.level:' }
        @{ n = 'level in another mod folder'; m = @{ map = [ordered]@{ level = '/Game/Mods/Other/X'; name = 'T'; credits = 'CREDITS.md' } }; want = 'mod.json field map.level:' }
        @{ n = 'level with ..'; m = @{ map = [ordered]@{ level = '/Game/Mods/Fixture/../Other/X'; name = 'T'; credits = 'CREDITS.md' } }; want = 'mod.json field map.level:' }
        @{ n = 'scope host'; m = @{ scope = 'host' }; want = 'mod.json field map: a map needs scope both' }
        @{ n = 'no maps category'; m = @{ categories = @('qol') }; want = 'mod.json field map: a map needs the maps category' }
        @{ n = 'credits with ..'; m = @{ map = [ordered]@{ level = '/Game/Mods/Fixture/X'; name = 'T'; credits = '../CREDITS.md' } }; want = 'mod.json field map.credits:' }
        @{ n = 'credits not .md or .txt'; m = @{ map = [ordered]@{ level = '/Game/Mods/Fixture/X'; name = 'T'; credits = 'CREDITS.html' } }; want = 'does not end in .md or .txt' }
        @{ n = 'no level'; m = @{ map = [ordered]@{ name = 'T'; credits = 'CREDITS.md' } }; want = 'mod.json field map.level: missing' }
        @{ n = 'region too long'; m = @{ map = [ordered]@{ level = '/Game/Mods/Fixture/X'; name = 'T'; credits = 'CREDITS.md'; region = ('x' * 65) } }; want = 'mod.json field map.region: region must be 1 to 64 characters' }
        @{ n = 'region with a pipe'; m = @{ map = [ordered]@{ level = '/Game/Mods/Fixture/X'; name = 'T'; credits = 'CREDITS.md'; region = 'a|b' } }; want = 'mod.json field map.region:' }
        @{ n = 'name not a string'; m = @{ map = [ordered]@{ level = '/Game/Mods/Fixture/X'; name = 5; credits = 'CREDITS.md' } }; want = 'mod.json field map.name:' }
    )
    foreach ($c in $mapRefusals) {
        Step "map refused: $($c.n)" {
            param($p)
            $id = 'maprf' + [guid]::NewGuid().ToString('N').Substring(0, 4)
            $r = New-MapFixture $id -Mod $c.m
            $d = Dirs $id
            Release (Std $r 'v0.1.0' $d)
            Expect-Refused $p $c.want $d.Out $d.Work
        }
    }
    Step 'map refused: the pak lacks the level''s .umap' {
        param($p)
        $r = New-MapFixture 'mapnoumap' -PakFiles @{ 'NuclearNightmare/Content/Mods/Fixture/Maps/Other.umap' = 'x' }
        $d = Dirs 'mapnoumap'
        Release (Std $r 'v0.1.0' $d)
        Expect-Refused $p "the pak lacks the level's map file NuclearNightmare/Content/Mods/Fixture/Maps/Test.umap" $d.Out $d.Work
    }
    Step 'map refused: the pak holds a file outside Content/Mods/<Name>/' {
        param($p)
        $r = New-MapFixture 'mapoutside' -PakFiles @{ 'NuclearNightmare/Content/Mods/Fixture/Maps/Test.umap' = 'x'; 'NuclearNightmare/Content/Other/a.uasset' = 'x' }
        $d = Dirs 'mapoutside'
        Release (Std $r 'v0.1.0' $d)
        Expect-Refused $p 'a map pak holds only files under Content/Mods/Fixture/, not NuclearNightmare/Content/Other/a.uasset' $d.Out $d.Work
    }
    Step 'map refused: a package with Lua' {
        param($p)
        $r = New-MapFixture 'maplua' -Src @{ 'Mods/Fixture/Scripts/main.lua' = "print('x')" }
        $d = Dirs 'maplua'
        Release (Std $r 'v0.1.0' $d)
        Expect-Refused $p 'package path Mods/Fixture/Scripts/main.lua: a map package holds no Lua' $d.Out $d.Work
    }
    Step 'map refused: a package with a LogicMods pak' {
        param($p)
        $r = New-MapFixture 'maplogic' -Src @{ 'LogicMods/Fixture.pak' = 'x' }
        $d = Dirs 'maplogic'
        Release (Std $r 'v0.1.0' $d)
        Expect-Refused $p 'package path LogicMods/Fixture.pak: a map package holds no LogicMods pak' $d.Out $d.Work
    }
    Step 'map refused: a package with an extra file' {
        param($p)
        $r = New-MapFixture 'mapextra' -Src @{ 'Mods/Fixture/notes.txt' = 'x' }
        $d = Dirs 'mapextra'
        Release (Std $r 'v0.1.0' $d)
        Expect-Refused $p 'package path Mods/Fixture/notes.txt: a map package holds only' $d.Out $d.Work
    }
    Step 'map refused: the credits file is not in the package' {
        param($p)
        $r = New-MapFixture 'mapnocred' -NoCredits
        $d = Dirs 'mapnocred'
        Release (Std $r 'v0.1.0' $d)
        Expect-Refused $p "mod.json field map.credits: 'CREDITS.md' is not in the repo; credits live in the package folder Mods/Fixture/" $d.Out $d.Work
    }

    Step 'bad-mod-json: mod.json that is not JSON is refused' {
        param($p)
        $r = New-Fixture 'bmjson' -Extra { param($repo, $src) Set-Content (Join-Path $repo 'mod.json') '{ not json' }
        $d = Dirs 'bmjson'
        Release (Std $r 'v0.1.0' $d)
        Expect-Refused $p 'mod.json is not valid JSON' $d.Out $d.Work
    }

    # --- dev path: -Dev <commit> builds an untagged commit into a dev folder; the outputs can't be published ----------
    $devRepo = New-Fixture 'devrepo'
    Write-Bytes (Join-Path $devRepo 'README.txt') (Utf8 "changed after the tag`n")
    Fix-Git $devRepo commit -q -a -m 'after the tag'
    $devCommit = (git -C $devRepo rev-parse HEAD).Trim()
    $dev7 = $devCommit.Substring(0, 7)
    $devVer = "0.1.0-dev.$dev7"
    $devd = Dirs 'dev'
    $devZip = Join-Path $devd.Out "fixture-$devVer.zip"
    $devEntry = Join-Path $devd.Out "fixture-$devVer.entry.json"

    Step 'dev: an untagged commit builds the zip and entry with the dev version, devBuild, and the same files as a release' {
        param($p)
        Release @{ Repo = $devRepo; Dev = $devCommit; OutDir = $devd.Out; WorkDir = $devd.Work; Instance = $instNo }
        Expect $p 0 'release: '
        if ($script:last[0] -cne "release: nuclearnightmare-community.fixture $devVer from $devRepo at commit $devCommit") { $p.Add("line 0 '$($script:last[0])'") }
        if (-not ($script:last -ccontains 'dev build: not publishable (index.ps1 and verify.ps1 refuse it)')) { $p.Add('no "dev build: not publishable" line') }
        if (-not (Test-Path $devZip) -or -not (Test-Path $devEntry)) { $p.Add("missing $devZip or $devEntry"); return }
        $names = Zip-List $devZip | ForEach-Object { $_.Split('|')[0] }
        if (($names -join ',') -cne ($expected -join ',')) { $p.Add("zip entries: $($names -join ', ')") }
        $f = Get-Content $devEntry -Raw | ConvertFrom-Json -DateKind String -Depth 64
        $v = $f.versions[0]
        if ($v.version -cne $devVer -or $v.devBuild -cne $devCommit) { $p.Add("version '$($v.version)' devBuild '$($v.devBuild)'") }
        if ($v.url -cne "https://github.com/NuclearNightmare-Community/fixture/releases/download/v$devVer/fixture-$devVer.zip") { $p.Add("url $($v.url)") }
        if ((Zip-Text $devZip 'NuclearNightmare/Binaries/Win64/ue4ss/Mods/Fixture/mod.json') -cne [IO.File]::ReadAllText((Join-Path $devRepo 'mod.json'))) { $p.Add('the zip mod.json differs from the commit mod.json') }
        if (Test-Path $devd.Work) { $p.Add('work folder left behind') }
    }
    Step 'dev: index.ps1 add refuses the dev entry (version and devBuild each) and creates no index' {
        param($p)
        $cat = Join-Path $tmp 'devcat'
        $null = New-Item -ItemType Directory $cat
        Run $cat $indexTool @('add', '-Entry', $devEntry)
        Expect $p 1 'refused: '
        if (-not "$($script:last[0])".Contains('is a dev build')) { $p.Add("reason: $($script:last[0])") }
        if (Test-Path (Join-Path $cat 'index.json')) { $p.Add('index.json was created') }
        # devBuild alone (a plain version) is refused too.
        $e = Get-Content $devEntry -Raw | ConvertFrom-Json -DateKind String -Depth 64
        $e.versions[0].version = '0.1.0'
        $e.versions[0].url = 'https://github.com/NuclearNightmare-Community/fixture/releases/download/v0.1.0/fixture-0.1.0.zip'
        $only = Join-Path $tmp 'devbuild-only.entry.json'
        $e | ConvertTo-Json -Depth 64 | Set-Content $only -Encoding utf8NoBOM
        Run $cat $indexTool @('add', '-Entry', $only)
        Expect $p 1 'refused: '
        if (-not "$($script:last[0])".Contains('is a dev build')) { $p.Add("devBuild-only reason: $($script:last[0])") }
    }
    Step 'dev: verify.ps1 rejects a signed index that lists a dev version (dev-build)' {
        param($p)
        $cat = Join-Path $tmp 'devverify'
        $null = New-Item -ItemType Directory $cat
        Run $cat $indexTool @('add', '-Entry', $entryFile); Expect $p 0 'added: '
        Run $cat $indexTool @('bump'); Expect $p 0 'serial: 1'
        $ixPath = Join-Path $cat 'index.json'
        $text = (Get-Content $ixPath -Raw).Replace('"version": "0.1.0"', "`"version`": `"$devVer`"")
        Set-Content $ixPath $text -Encoding utf8NoBOM
        $null = & $Minisign -S -s $sec -m $ixPath -x "$ixPath.minisig" 2>&1
        Run $cat $verify @('-Index', 'index.json', '-TrustedKeys', $trustFile, '-Minisign', $Minisign)
        Expect $p 1 'outcome: dev-build'
    }
    Step 'dev: refused: -Tag with -Dev; neither; a non-hex or unknown commit; an -OutDir in build/release; no outputs' {
        param($p)
        $d = Dirs 'devref'
        Release @{ Repo = $devRepo; Dev = $devCommit; Tag = 'v0.1.0'; OutDir = $d.Out; WorkDir = $d.Work; Instance = $instNo }
        Expect-Refused $p 'mutually exclusive' $d.Out $d.Work
        Release @{ Repo = $devRepo; OutDir = $d.Out; WorkDir = $d.Work; Instance = $instNo }
        Expect-Refused $p '-Tag v<version>' $d.Out $d.Work
        Release @{ Repo = $devRepo; Dev = 'main'; OutDir = $d.Out; WorkDir = $d.Work; Instance = $instNo }
        Expect-Refused $p 'is not 7-40 lowercase hex' $d.Out $d.Work
        Release @{ Repo = $devRepo; Dev = '0123456789abcdef'; OutDir = $d.Out; WorkDir = $d.Work; Instance = $instNo }
        Expect-Refused $p 'is not a commit' $d.Out $d.Work
        $rel = Join-Path (Split-Path (Split-Path (Split-Path $PSScriptRoot))) 'build/release/dev-refusal-test'
        Release @{ Repo = $devRepo; Dev = $devCommit; OutDir = $rel; WorkDir = $d.Work; Instance = $instNo }
        Expect-Refused $p 'never go to build/release' $null $d.Work
        if (Test-Path -LiteralPath $rel) { $p.Add("the refusal created $rel") }
    }
} finally {
    Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
}
Write-Host "$($script:total - $script:failed)/$($script:total) passed"
if ($script:failed -or -not $script:total) { exit 1 }
exit 0
