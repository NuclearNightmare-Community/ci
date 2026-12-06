#Requires -Version 7.5
<#
.SYNOPSIS
  Runs scripted scenarios of ../index.ps1 (add, bump, revoke, sign-index, sign-revoked) end to end.
.DESCRIPTION
  Generates throwaway release, backup and revoke minisign keys in a temp folder with a trusted-keys
  file, builds a deterministic package, and drives index.ps1 in a child pwsh there: adding versions
  (order, game_builds), refused adds (file unchanged), bump, revoke, signing with the right and the
  wrong key, and verify.ps1 on the result. Prints PASS/FAIL per step, exits 1 if any step failed, and
  deletes the temp folder (keys included).
.EXAMPLE
  pwsh -NoProfile -File tools/release/tests/run-index-tests.ps1
#>
param([string] $Minisign)
$ErrorActionPreference = 'Stop'
$tool = Join-Path (Split-Path $PSScriptRoot) 'index.ps1'
$verify = Join-Path (Split-Path $PSScriptRoot) 'verify.ps1'
$pwsh = (Get-Process -Id $PID).Path
if (-not $Minisign) {
    $cmd = Get-Command minisign -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $cmd) { throw 'minisign not found on PATH (winget install jedisct1.minisign); or pass -Minisign' }
    $Minisign = $cmd.Source
}

$tmp = Join-Path ([IO.Path]::GetTempPath()) "nn-index-tests-$([guid]::NewGuid().ToString('N').Substring(0, 8))"
$null = New-Item -ItemType Directory $tmp
$script:failed = 0
$script:total = 0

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

# Runs a script in a child pwsh in $tmp; sets $script:last (output lines) and $script:code.
function Run([string] $script, [object[]] $argv) {
    Push-Location $tmp
    try { $script:last = @(& $pwsh -NoProfile -NonInteractive -File $script @argv 2>&1 | ForEach-Object { "$_" }) }
    finally { Pop-Location }
    $script:code = $LASTEXITCODE
}
function Tool { Run $tool $args }
function Verify { Run $verify (@($args) + @('-TrustedKeys', $trustFile, '-Minisign', $Minisign)) }

function Expect($problems, [int] $code, [string] $first) {
    if ($script:code -ne $code) { $problems.Add("exit code $($script:code), expected $code") }
    if ($first -and -not ($script:last | Where-Object { $_.StartsWith($first) })) { $problems.Add("no output line starts with '$first'") }
}
function Read-Index { Get-Content (Join-Path $tmp 'index.json') -Raw | ConvertFrom-Json -DateKind String -Depth 64 -NoEnumerate }
function Read-Revoked { Get-Content (Join-Path $tmp 'revoked.json') -Raw | ConvertFrom-Json -DateKind String -Depth 64 -NoEnumerate }

# An entry as release.ps1 prints it, for id cawaltrip.<mod> from cawaltrip/<mod> (-Id replaces the id); -Set overrides
# package fields ($null removes one), -SetVersion version fields.
function New-Entry([string] $file, [string] $mod = 'markers', [string] $version = '0.1.0', [string] $gameVersion = 'V8.1.2',
                   [string] $build = '26193463', [hashtable] $Set = @{}, [hashtable] $SetVersion = @{}, [string] $Id) {
    $id = if ($Id) { $Id } else { "cawaltrip.$mod" }
    $repo = if ($Set.repo) { $Set.repo } else { "cawaltrip/$mod" }
    $v = [ordered]@{
        version = $version; scope = 'client'; game = [ordered]@{ version = $gameVersion; build = $build }
        ue4ss = 'v3.0.1-1181-g83330635'; dependsOn = @()
        url = "https://github.com/$repo/releases/download/v$version/$mod-$version.zip"
        sha256 = $sha; size = $pkgBytes.Length; published = '2026-10-27T10:00:00Z'; installable_after = '2026-10-27T10:00:00Z'
        changelog_url = "https://github.com/$repo/releases/tag/v$version"; attestation = $null
    }
    foreach ($k in $SetVersion.Keys) { $v[$k] = $SetVersion[$k] }
    $e = [ordered]@{ id = $id; name = (Get-Culture).TextInfo.ToTitleCase($mod); description = "The $mod fixture."; categories = @('qol', 'ui')
        kind = 'mod'; publisher = 'cawaltrip'; repo = $repo; license = 'MIT'; nexus_url = $null; versions = @($v) }
    foreach ($k in $Set.Keys) { if ($null -eq $Set[$k]) { $e.Remove($k) } else { $e[$k] = $Set[$k] } }
    $path = Join-Path $tmp $file
    Set-Content -LiteralPath $path -Value ($e | ConvertTo-Json -Depth 16) -Encoding utf8NoBOM
    $path
}

try {
    # --- keys, trust list, package ----------------------------------------------------------------
    $keys = @{}
    foreach ($role in 'release', 'backup', 'revoke') {
        $pub = Join-Path $tmp "$role.pub"
        $sec = Join-Path $tmp "$role.key"
        $null = & $Minisign -G -W -p $pub -s $sec 2>&1
        if ($LASTEXITCODE -ne 0) { throw "minisign -G failed for $role" }
        $keys[$role] = @{ Pub = (Get-Content $pub)[1].Trim(); Sec = $sec }
    }
    $trustFile = Join-Path $tmp 'trusted-keys.json'
    $trust = foreach ($role in 'release', 'backup', 'revoke') { [ordered]@{ role = $role; name = "fixture-$role"; key = $keys[$role].Pub } }
    ConvertTo-Json @($trust) | Set-Content -LiteralPath $trustFile -Encoding utf8NoBOM
    $pkgBytes = [byte[]]::new(4096)
    for ($i = 0; $i -lt $pkgBytes.Length; $i++) { $pkgBytes[$i] = $i % 251 }
    $sha = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($pkgBytes)).ToLowerInvariant()
    $pkg = Join-Path $tmp 'markers-0.1.0.zip'
    [IO.File]::WriteAllBytes($pkg, $pkgBytes)
    $indexFile = Join-Path $tmp 'index.json'

    # --- add-new / add-version --------------------------------------------------------------------
    Step 'add-new: creates the index' {
        param($p)
        Tool add -Entry (New-Entry 'e-0.1.0.json')
        Expect $p 0 'added: cawaltrip.markers 0.1.0'
        $ix = Read-Index
        if ($ix.schema -ne 2 -or $ix.serial -ne 0) { $p.Add("schema/serial $($ix.schema)/$($ix.serial), expected 2/0") }
        $pk = $ix.packages[0]
        if ($pk.description -cne 'The markers fixture.' -or $pk.categories -isnot [array] -or ($pk.categories -join ',') -cne 'qol,ui') { $p.Add("description/categories '$($pk.description)' $($pk.categories | ConvertTo-Json -Compress)") }
        if ($ix.issued -cnotmatch '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z$') { $p.Add("issued '$($ix.issued)' is not yyyy-MM-ddTHH:mm:ssZ") }
        if ($ix.packages.Count -ne 1 -or $ix.packages[0].versions.Count -ne 1) { $p.Add('expected one package with one version') }
        if ($ix.game_builds.Count -ne 1 -or $ix.game_builds[0].build -ne '26193463') { $p.Add('expected game_builds [V8.1.2 26193463]') }
        $raw = [IO.File]::ReadAllBytes($indexFile)
        if ($raw.Length -ge 3 -and $raw[0] -eq 0xEF -and $raw[1] -eq 0xBB) { $p.Add('index written with a BOM') }
    }
    Step 'add-version: newer, then in-between version; game_builds deduped' {
        param($p)
        Tool add -Entry (New-Entry 'e-0.2.0.json' -version '0.2.0' -gameVersion 'V8.1.3' -build '26300000')
        Expect $p 0 'added: cawaltrip.markers 0.2.0'
        Tool add -Entry (New-Entry 'e-0.1.1.json' -version '0.1.1' -Set @{ name = 'Markers Renamed'; license = 'Apache-2.0' })
        Expect $p 0 'added: cawaltrip.markers 0.1.1'
        $ix = Read-Index
        $order = ($ix.packages[0].versions | ForEach-Object version) -join ', '
        if ($order -ne '0.2.0, 0.1.1, 0.1.0') { $p.Add("versions '$order', expected '0.2.0, 0.1.1, 0.1.0'") }
        $builds = ($ix.game_builds | ForEach-Object { "$($_.version)/$($_.build)" }) -join ', '
        if ($builds -ne 'V8.1.2/26193463, V8.1.3/26300000') { $p.Add("game_builds '$builds'") }
        if ($ix.packages[0].name -ne 'Markers Renamed' -or $ix.packages[0].license -ne 'Apache-2.0') { $p.Add('name/license not taken from the entry') }
        Tool add -Entry (New-Entry 'e-0.1.2.json' -version '0.1.2' -Set @{ name = 'Markers Renamed'; license = 'Apache-2.0'; description = 'Markers, renamed.'; categories = @('maps') })
        Expect $p 0 'added: cawaltrip.markers 0.1.2'
        $pk = (Read-Index).packages[0]
        if ($pk.description -cne 'Markers, renamed.' -or $pk.categories -isnot [array] -or ($pk.categories -join ',') -cne 'maps') { $p.Add("description/categories not taken from the entry: '$($pk.description)' $($pk.categories | ConvertTo-Json -Compress)") }
    }
    Step 'add-version: pre-release sorts below its release; new id appended' {
        param($p)
        Tool add -Entry (New-Entry 'e-0.2.0-rc.1.json' -version '0.2.0-rc.1')
        Expect $p 0 'added: cawaltrip.markers 0.2.0-rc.1'
        Tool add -Entry (New-Entry 'e-nucleus.json' -mod 'nucleus' -version '0.3.0')
        Expect $p 0 'added: cawaltrip.nucleus 0.3.0'
        $ix = Read-Index
        $order = ($ix.packages[0].versions | ForEach-Object version) -join ', '
        if ($order -ne '0.2.0, 0.2.0-rc.1, 0.1.2, 0.1.1, 0.1.0') { $p.Add("versions '$order'") }
        if (($ix.packages | ForEach-Object id) -join ',' -ne 'cawaltrip.markers,cawaltrip.nucleus') { $p.Add('nucleus not appended after markers') }
        if ($ix.packages[1].versions -isnot [array]) { $p.Add('new package versions is not an array') }
    }

    # --- screenshots (a separate index, so the steps below see the same one) -------------------------
    # A screenshot as release.ps1 writes it, for cawaltrip/markers version $version; -Set overrides fields ($null removes).
    function Shot([int] $n, [string] $version = '0.3.0', [hashtable] $Set = @{}) {
        $s = [ordered]@{ url = "https://github.com/cawaltrip/markers/releases/download/v$version/markers-$version-screenshot-$n.png"
            caption = "Screenshot $n"; sha256 = $sha; size = 4096; width = 1280; height = 720 }
        foreach ($k in $Set.Keys) { if ($null -eq $Set[$k]) { $s.Remove($k) } else { $s[$k] = $Set[$k] } }
        $s
    }
    Step 'add-unverified: game.unverified "allow" is stored on the version; without it game is exactly {version, build}' {
        param($p)
        $g = [ordered]@{ version = 'V8.1.2'; build = '26193463'; unverified = 'allow' }
        Tool add -Entry (New-Entry 'e-unv.json' -version '0.3.0' -SetVersion @{ game = $g }) -Index 'unv-index.json'
        Expect $p 0 'added: cawaltrip.markers 0.3.0'
        Tool add -Entry (New-Entry 'e-unv2.json' -mod 'plain' -version '0.3.0') -Index 'unv-index.json'
        Expect $p 0 'added: cawaltrip.plain 0.3.0'
        $ix = Get-Content (Join-Path $tmp 'unv-index.json') -Raw | ConvertFrom-Json -DateKind String -Depth 64
        if ($ix.packages[0].versions[0].game.unverified -cne 'allow') { $p.Add("unverified not stored: $($ix.packages[0].versions[0].game | ConvertTo-Json -Compress)") }
        $gp = ($ix.packages[1].versions[0].game | ConvertTo-Json -Compress)
        if ($gp -cne '{"version":"V8.1.2","build":"26193463"}') { $p.Add("default game changed: $gp") }
    }

    Step 'add-screenshots: valid screenshots are stored on the version; signed, verify.ps1 is ok' {
        param($p)
        $shots = @((Shot 1), (Shot 2 -Set @{ url = 'https://github.com/cawaltrip/markers/releases/download/v0.3.0/markers-0.3.0-screenshot-2.jpg'; caption = 'The map'; width = 3840; height = 2160; size = 2097152 }))
        Tool add -Entry (New-Entry 'e-shots.json' -version '0.3.0' -SetVersion @{ screenshots = $shots }) -Index 'shots-index.json'
        Expect $p 0 'added: cawaltrip.markers 0.3.0'
        $v = (Get-Content (Join-Path $tmp 'shots-index.json') -Raw | ConvertFrom-Json -DateKind String -Depth 64).packages[0].versions[0]
        if (@($v.screenshots).Count -ne 2 -or $v.screenshots[1].caption -cne 'The map' -or $v.screenshots[0].sha256 -cne $sha -or $v.screenshots[1].width -ne 3840) { $p.Add("stored screenshots $($v.screenshots | ConvertTo-Json -Compress)") }
        Tool sign-index -Index 'shots-index.json' -SecretKey $keys.release.Sec -TrustedKeys $trustFile -Minisign $Minisign
        Expect $p 0 'signed: '
        Verify -Index 'shots-index.json'
        Expect $p 0 'outcome: ok'
    }

    # --- icon (spec-mod-manager-v2 story 10; its own index) ------------------------------------------
    # The icon as release.ps1 writes it, for cawaltrip/markers version $version; -Set overrides fields ($null removes).
    function Icon([string] $version = '0.3.0', [hashtable] $Set = @{}) {
        $i = [ordered]@{ url = "https://github.com/cawaltrip/markers/releases/download/v$version/markers-$version-icon.png"; sha256 = $sha; size = 4096 }
        foreach ($k in $Set.Keys) { if ($null -eq $Set[$k]) { $i.Remove($k) } else { $i[$k] = $Set[$k] } }
        $i
    }
    Step 'add-icon: a valid icon is stored on the version; signed, verify.ps1 is ok' {
        param($p)
        Tool add -Entry (New-Entry 'e-icon.json' -version '0.3.0' -SetVersion @{ icon = (Icon -Set @{ size = 262144 }) }) -Index 'icon-index.json'
        Expect $p 0 'added: cawaltrip.markers 0.3.0'
        $v = (Get-Content (Join-Path $tmp 'icon-index.json') -Raw | ConvertFrom-Json -DateKind String -Depth 64).packages[0].versions[0]
        if ($v.icon.url -cne 'https://github.com/cawaltrip/markers/releases/download/v0.3.0/markers-0.3.0-icon.png' -or $v.icon.sha256 -cne $sha -or $v.icon.size -ne 262144) { $p.Add("stored icon $($v.icon | ConvertTo-Json -Compress)") }
        Tool sign-index -Index 'icon-index.json' -SecretKey $keys.release.Sec -TrustedKeys $trustFile -Minisign $Minisign
        Expect $p 0 'signed: '
        Verify -Index 'icon-index.json'
        Expect $p 0 'outcome: ok'
    }
    Step 'add-icon: an upper-case -icon.PNG url is accepted (any case) and stored as given' {
        param($p)
        $u = 'https://github.com/cawaltrip/markers/releases/download/v0.3.0/markers-0.3.0-icon.PNG'
        Tool add -Entry (New-Entry 'e-icon-upper.json' -version '0.3.0' -SetVersion @{ icon = (Icon -Set @{ url = $u }) }) -Index 'icon-upper-index.json'
        Expect $p 0 'added: cawaltrip.markers 0.3.0'
        $v = (Get-Content (Join-Path $tmp 'icon-upper-index.json') -Raw | ConvertFrom-Json -DateKind String -Depth 64).packages[0].versions[0]
        if ($v.icon.url -cne $u) { $p.Add("stored icon $($v.icon | ConvertTo-Json -Compress)") }
    }

    # --- add-refused (file unchanged) ---------------------------------------------------------------
    $refusals = [ordered]@{
        'screenshot other repo'      = @{ file = 'r-ss-repo.json'; version = '0.3.0'; SetVersion = @{ screenshots = @(Shot 1 -Set @{ url = 'https://github.com/someone/markers/releases/download/v0.3.0/markers-0.3.0-screenshot-1.png' }) }; want = 'entry field screenshots[0].url: repo someone/markers is not the package repo cawaltrip/markers' }
        'screenshot wrong tag'       = @{ file = 'r-ss-tag.json'; version = '0.3.0'; SetVersion = @{ screenshots = @(Shot 1 -version '0.2.0') }; want = 'entry field screenshots[0].url: tag v0.2.0 is not v0.3.0' }
        'screenshot gif url'         = @{ file = 'r-ss-gif.json'; version = '0.3.0'; SetVersion = @{ screenshots = @((Shot 1), (Shot 2 -Set @{ url = 'https://github.com/cawaltrip/markers/releases/download/v0.3.0/markers-0.3.0-screenshot-2.gif' })) }; want = 'entry field screenshots[1].url: file markers-0.3.0-screenshot-2.gif is not a .png, .jpg or .jpeg' }
        'screenshot url not github'  = @{ file = 'r-ss-http.json'; version = '0.3.0'; SetVersion = @{ screenshots = @(Shot 1 -Set @{ url = 'https://example.com/a.png' }) }; want = 'entry field screenshots[0].url: not https://github.com/' }
        'screenshot caption long'    = @{ file = 'r-ss-cap.json'; version = '0.3.0'; SetVersion = @{ screenshots = @(Shot 1 -Set @{ caption = ('x' * 81) }) }; want = 'entry field screenshots[0].caption: must be 1 to 80 characters (has 81)' }
        'screenshot size 0'          = @{ file = 'r-ss-size.json'; version = '0.3.0'; SetVersion = @{ screenshots = @(Shot 1 -Set @{ size = 0 }) }; want = 'entry field screenshots[0].size: not an integer from 1 to 2097152' }
        'screenshot width 100'       = @{ file = 'r-ss-w.json'; version = '0.3.0'; SetVersion = @{ screenshots = @(Shot 1 -Set @{ width = 100 }) }; want = 'entry field screenshots[0].width: not an integer from 320 to 3840' }
        'screenshot no sha256'       = @{ file = 'r-ss-sha.json'; version = '0.3.0'; SetVersion = @{ screenshots = @(Shot 1 -Set @{ sha256 = $null }) }; want = 'entry field screenshots[0].sha256: missing' }
        'screenshots seven'          = @{ file = 'r-ss-7.json'; version = '0.3.0'; SetVersion = @{ screenshots = @(1..7 | ForEach-Object { Shot $_ }) }; want = 'entry field screenshots: must list at most 6 (has 7)' }
        'screenshots duplicate url'  = @{ file = 'r-ss-dup.json'; version = '0.3.0'; SetVersion = @{ screenshots = @((Shot 1), (Shot 1)) }; want = 'entry field screenshots[1].url: listed more than once' }
        'screenshot of a base checked' = @{ file = 'r-ss-base.json'; mod = 'other'; Set = @{ kind = 'base' }; SetVersion = @{ screenshots = @(Shot 1 -Set @{ caption = ('x' * 81) }) }; want = 'entry field screenshots[0].caption: must be 1 to 80 characters (has 81)' }
        'screenshots not a list'     = @{ file = 'r-ss-obj.json'; version = '0.3.0'; SetVersion = @{ screenshots = (Shot 1) }; want = 'entry field screenshots: not an array' }
        'icon other repo'            = @{ file = 'r-ic-repo.json'; version = '0.3.0'; SetVersion = @{ icon = (Icon -Set @{ url = 'https://github.com/someone/markers/releases/download/v0.3.0/markers-0.3.0-icon.png' }) }; want = 'entry field icon.url: repo someone/markers is not the package repo cawaltrip/markers' }
        'icon wrong tag'             = @{ file = 'r-ic-tag.json'; version = '0.3.0'; SetVersion = @{ icon = (Icon '0.2.0') }; want = 'entry field icon.url: tag v0.2.0 is not v0.3.0' }
        'icon jpg url'               = @{ file = 'r-ic-jpg.json'; version = '0.3.0'; SetVersion = @{ icon = (Icon -Set @{ url = 'https://github.com/cawaltrip/markers/releases/download/v0.3.0/markers-0.3.0-icon.jpg' }) }; want = 'entry field icon.url: file markers-0.3.0-icon.jpg is not a .png' }
        'icon url not github'        = @{ file = 'r-ic-http.json'; version = '0.3.0'; SetVersion = @{ icon = (Icon -Set @{ url = 'https://example.com/i.png' }) }; want = 'entry field icon.url: not https://github.com/' }
        'icon size 0'                = @{ file = 'r-ic-size.json'; version = '0.3.0'; SetVersion = @{ icon = (Icon -Set @{ size = 0 }) }; want = 'entry field icon.size: not an integer from 1 to 262144' }
        'icon size 256 KiB + 1'      = @{ file = 'r-ic-big.json'; version = '0.3.0'; SetVersion = @{ icon = (Icon -Set @{ size = 262145 }) }; want = 'entry field icon.size: not an integer from 1 to 262144' }
        'icon no sha256'             = @{ file = 'r-ic-sha.json'; version = '0.3.0'; SetVersion = @{ icon = (Icon -Set @{ sha256 = $null }) }; want = 'entry field icon.sha256: missing' }
        'icon a string'              = @{ file = 'r-ic-str.json'; version = '0.3.0'; SetVersion = @{ icon = 'icon.png' }; want = 'entry field icon: not an object' }
        'icon of a base checked'     = @{ file = 'r-ic-base.json'; mod = 'other'; Set = @{ kind = 'base' }; SetVersion = @{ icon = (Icon -Set @{ size = 0 }) }; want = 'entry field icon.size: not an integer from 1 to 262144' }
        'duplicate version'          = @{ file = 'r-dup.json'; want = 'version 0.1.0 is already listed' }
        'same precedence (+build)'   = @{ file = 'r-build.json'; version = '0.1.0+b2'; want = 'version 0.1.0+b2 is already listed' }
        'repo does not own the id'   = @{ file = 'r-repo.json'; Set = @{ repo = 'someone/markers' }; version = '0.3.0'; want = "repo 'someone/markers' does not own id 'cawaltrip.markers'" }
        'kind differs'               = @{ file = 'r-kind.json'; Set = @{ kind = 'base' }; version = '0.3.0'; want = "kind 'base' differs" }
        'publisher differs'          = @{ file = 'r-pub.json'; Set = @{ publisher = 'someone' }; version = '0.3.0'; want = "publisher 'someone' differs" }
        'url of another repo'        = @{ file = 'r-url.json'; version = '0.3.0'; SetVersion = @{ url = 'https://github.com/someone/markers/releases/download/v0.3.0/markers-0.3.0.zip' }; want = 'url: repo someone/markers is not' }
        'url tag not v<version>'     = @{ file = 'r-tag.json'; version = '0.3.0'; SetVersion = @{ url = 'https://github.com/cawaltrip/markers/releases/download/v0.2.0/markers-0.3.0.zip' }; want = 'url: tag v0.2.0 is not v0.3.0' }
        'url not https github'       = @{ file = 'r-http.json'; version = '0.3.0'; SetVersion = @{ url = 'http://example.com/markers-0.3.0.zip' }; want = 'entry field url: not https' }
        'bad sha256'                 = @{ file = 'r-sha.json'; version = '0.3.0'; SetVersion = @{ sha256 = 'abc' }; want = 'entry field sha256' }
        'negative size'              = @{ file = 'r-size.json'; version = '0.3.0'; SetVersion = @{ size = -1 }; want = 'entry field size' }
        'non-semver version'         = @{ file = 'r-semver.json'; version = '0.3'; want = 'entry field version' }
        'bad id'                     = @{ file = 'r-id.json'; Id = '../evil'; version = '0.3.0'; want = 'entry field id' }
        'bare id'                    = @{ file = 'r-bare.json'; Id = 'markers'; version = '0.3.0'; want = "entry field id: 'markers': an id needs a namespace" }
        'url id'                     = @{ file = 'r-urlid.json'; Id = 'https://github.com/cawaltrip.markers'; version = '0.3.0'; want = 'an id is not a URL' }
        'bad kind'                   = @{ file = 'r-badkind.json'; mod = 'other'; Set = @{ kind = 'plugin' }; want = 'entry field kind' }
        'scope all (retired)'        = @{ file = 'r-scope-all.json'; version = '0.3.0'; SetVersion = @{ scope = 'all' }; want = "entry field scope: 'all' is not one of client, host, host-plus, both" }
        'scope missing'              = @{ file = 'r-scope-none.json'; version = '0.3.0'; SetVersion = @{ scope = '' }; want = "entry field scope: '' is not one of client, host, host-plus, both" }
        'scope wrong case'           = @{ file = 'r-scope-case.json'; version = '0.3.0'; SetVersion = @{ scope = 'Host' }; want = "entry field scope: 'Host' is not one of client, host, host-plus, both" }
        'unverified deny'            = @{ file = 'r-unv-deny.json'; version = '0.3.0'; SetVersion = @{ game = [ordered]@{ version = 'V8.1.2'; build = '26193463'; unverified = 'deny' } }; want = "entry field game.unverified: 'deny' is not 'allow' (leave it out for the default)" }
        'unverified wrong case'      = @{ file = 'r-unv-case.json'; version = '0.3.0'; SetVersion = @{ game = [ordered]@{ version = 'V8.1.2'; build = '26193463'; unverified = 'Allow' } }; want = "entry field game.unverified: 'Allow' is not 'allow'" }
        'unverified empty'           = @{ file = 'r-unv-empty.json'; version = '0.3.0'; SetVersion = @{ game = [ordered]@{ version = 'V8.1.2'; build = '26193463'; unverified = '' } }; want = "entry field game.unverified: '' is not 'allow'" }
        'unverified true'            = @{ file = 'r-unv-true.json'; version = '0.3.0'; SetVersion = @{ game = [ordered]@{ version = 'V8.1.2'; build = '26193463'; unverified = $true } }; want = "entry field game.unverified: 'True' is not 'allow'" }
        'unverified number'          = @{ file = 'r-unv-num.json'; version = '0.3.0'; SetVersion = @{ game = [ordered]@{ version = 'V8.1.2'; build = '26193463'; unverified = 1 } }; want = "entry field game.unverified: '1' is not 'allow'" }
        'unverified null'            = @{ file = 'r-unv-null.json'; version = '0.3.0'; SetVersion = @{ game = [ordered]@{ version = 'V8.1.2'; build = '26193463'; unverified = $null } }; want = "entry field game.unverified: 'null' is not 'allow'" }
        'unverified object'          = @{ file = 'r-unv-obj.json'; version = '0.3.0'; SetVersion = @{ game = [ordered]@{ version = 'V8.1.2'; build = '26193463'; unverified = [ordered]@{ a = 1 } } }; want = "entry field game.unverified: 'PSCustomObject' is not 'allow'" }
        'bad displayName'            = @{ file = 'r-dn.json'; version = '0.3.0'; Set = @{ displayName = "Mark`ters" }; want = 'entry field displayName: displayName must not contain control characters' }
        'description missing'        = @{ file = 'r-desc-none.json'; version = '0.3.0'; Set = @{ description = $null }; want = 'entry field description: missing or not a string' }
        'description too long'       = @{ file = 'r-desc-long.json'; version = '0.3.0'; Set = @{ description = ('x' * 281) }; want = 'entry field description: must be 1 to 280 characters (has 281)' }
        'description control char'   = @{ file = 'r-desc-cc.json'; version = '0.3.0'; Set = @{ description = "a`tb" }; want = 'entry field description: must not contain control characters' }
        'description edge space'     = @{ file = 'r-desc-sp.json'; version = '0.3.0'; Set = @{ description = ' a' }; want = 'entry field description: must not start or end with a space' }
        'categories missing'         = @{ file = 'r-cat-none.json'; version = '0.3.0'; Set = @{ categories = $null }; want = 'entry field categories: missing or not an array' }
        'categories empty'           = @{ file = 'r-cat-empty.json'; version = '0.3.0'; Set = @{ categories = @() }; want = 'entry field categories: must list 1 to 3 categories (has 0)' }
        'categories four'            = @{ file = 'r-cat-four.json'; version = '0.3.0'; Set = @{ categories = @('qol', 'ui', 'tools', 'maps') }; want = 'entry field categories: must list 1 to 3 categories (has 4)' }
        'category duplicate'         = @{ file = 'r-cat-dup.json'; version = '0.3.0'; Set = @{ categories = @('ui', 'ui') }; want = "entry field categories[1]: 'ui' is listed more than once" }
        'category unknown'           = @{ file = 'r-cat-fun.json'; version = '0.3.0'; Set = @{ categories = @('fun') }; want = "entry field categories[0]: 'fun' is not one of gameplay, content," }
        'category of a base checked' = @{ file = 'r-cat-base.json'; mod = 'other'; Set = @{ kind = 'base'; categories = @('Fun') }; want = "entry field categories[0]: 'Fun' is not one of" }
        'ownership: other owner'     = @{ file = 'r-own1.json'; Id = 'nuclearnightmare-community.hud-clock'; mod = 'hud-clock'; Set = @{ repo = 'Other/hud-clock' }; want = "repo 'Other/hud-clock' does not own id 'nuclearnightmare-community.hud-clock'" }
        'ownership: other repo name' = @{ file = 'r-own2.json'; Id = 'nuclearnightmare-community.hud-clock'; mod = 'hud-clock'; Set = @{ repo = 'NuclearNightmare-Community/hud-clocks' }; want = "repo 'NuclearNightmare-Community/hud-clocks' does not own id 'nuclearnightmare-community.hud-clock'" }
        'installer before base'      = @{ file = 'r-inst.json'; Id = 'nuclearnightmare-community.base-installer'; mod = 'base'; Set = @{ kind = 'installer'; repo = 'NuclearNightmare-Community/base' }; want = 'no kind base package with repo NuclearNightmare-Community/base is in the index; add the base pack first' }
    }
    foreach ($name in $refusals.Keys) {
        $r = $refusals[$name]
        Step "add-refused: $name" {
            param($p)
            $nargs = @{ file = $r.file }
            foreach ($k in 'Id', 'mod', 'version', 'Set', 'SetVersion') { if ($r.ContainsKey($k) -and $null -ne $r[$k]) { $nargs[$k] = $r[$k] } }
            $entry = New-Entry @nargs
            $before = (Get-FileHash $indexFile).Hash
            Tool add -Entry $entry
            Expect $p 1 "refused: "
            if (-not "$($script:last[0])".Contains($r.want)) { $p.Add("reason lacks '$($r.want)'") }
            if ($script:last.Count -ne 1) { $p.Add("expected one output line, got $($script:last.Count)") }
            if ((Get-FileHash $indexFile).Hash -ne $before) { $p.Add('index.json changed') }
        }
    }
    Step 'add-refused: entry with two versions' {
        param($p)
        $entry = New-Entry 'r-two.json' -version '0.4.0'
        $e = Get-Content $entry -Raw | ConvertFrom-Json
        $e.versions = @($e.versions[0], $e.versions[0])
        Set-Content $entry ($e | ConvertTo-Json -Depth 16)
        $before = (Get-FileHash $indexFile).Hash
        Tool add -Entry $entry
        Expect $p 1 'refused: entry field versions'
        if ((Get-FileHash $indexFile).Hash -ne $before) { $p.Add('index.json changed') }
    }
    # --- ids: normalizing, ownership, collisions (distribution story 13) -----------------------------
    Step 'ids: an id in another case or the github.com/ form is the same package (new versions), stored lowercase' {
        param($p)
        Tool add -Entry (New-Entry 'e-0.3.0.json' -version '0.3.0' -Id 'CawalTrip.Markers')
        Expect $p 0 'added: cawaltrip.markers 0.3.0'
        Tool add -Entry (New-Entry 'e-0.3.1.json' -version '0.3.1' -Id 'GitHub.com/cawaltrip.MARKERS')
        Expect $p 0 'added: cawaltrip.markers 0.3.1'
        $ix = Read-Index
        if ($ix.packages.Count -ne 2) { $p.Add("$($ix.packages.Count) packages, expected 2") }
        if ($ix.packages[0].id -cne 'cawaltrip.markers') { $p.Add("stored id '$($ix.packages[0].id)'") }
        if (($ix.packages[0].versions | ForEach-Object version) -join ',' -cne '0.3.1,0.3.0,0.2.0,0.2.0-rc.1,0.1.2,0.1.1,0.1.0') { $p.Add('versions not merged') }
    }
    Step 'ids: displayName is copied from the entry; a version without one removes it' {
        param($p)
        Tool add -Entry (New-Entry 'e-hud-clock-0.1.0.json' -Id 'nuclearnightmare-community.hud-clock' -mod 'hud-clock' -Set @{ repo = 'NuclearNightmare-Community/hud-clock'; publisher = 'NuclearNightmare-Community'; displayName = 'HUD Clock'; name = 'HudClock' })
        Expect $p 0 'added: nuclearnightmare-community.hud-clock 0.1.0'
        $c = (Read-Index).packages | Where-Object id -ceq 'nuclearnightmare-community.hud-clock'
        if ($c.name -cne 'HudClock' -or $c.displayName -cne 'HUD Clock') { $p.Add("name/displayName '$($c.name)'/'$($c.displayName)'") }
        Tool add -Entry (New-Entry 'e-hud-clock-0.2.0.json' -Id 'nuclearnightmare-community.hud-clock' -mod 'hud-clock' -version '0.2.0' -Set @{ repo = 'NuclearNightmare-Community/hud-clock'; publisher = 'NuclearNightmare-Community'; name = 'HudClock' })
        Expect $p 0 'added: nuclearnightmare-community.hud-clock 0.2.0'
        $c = (Read-Index).packages | Where-Object id -ceq 'nuclearnightmare-community.hud-clock'
        if ($c.PSObject.Properties.Name -ccontains 'displayName') { $p.Add('displayName kept although the entry has none') }
    }
    Step 'ids: a kind mod whose name collides in any case is refused, naming both packages' {
        param($p)
        $before = (Get-FileHash $indexFile).Hash
        Tool add -Entry (New-Entry 'r-coll.json' -Id 'someone.hud-clock' -mod 'hud-clock' -Set @{ repo = 'someone/hud-clock'; publisher = 'someone'; name = 'hudclock' })
        Expect $p 1 "refused: package someone.hud-clock name 'hudclock' collides with package nuclearnightmare-community.hud-clock name 'HudClock'"
        if ((Get-FileHash $indexFile).Hash -ne $before) { $p.Add('index.json changed') }
    }
    Step 'ids: the installer is added once its base pack is listed; its mod part must be <repo name>-installer' {
        param($p)
        $nn = @{ repo = 'NuclearNightmare-Community/base'; publisher = 'NuclearNightmare-Community' }
        Tool add -Entry (New-Entry 'e-base.json' -Id 'nuclearnightmare-community.base' -mod 'base' -Set ($nn + @{ kind = 'base'; name = 'Nuclear Nightmare base pack' }))
        Expect $p 0 'added: nuclearnightmare-community.base 0.1.0'
        Tool add -Entry (New-Entry 'r-inst2.json' -Id 'nuclearnightmare-community.installer' -mod 'base' -Set ($nn + @{ kind = 'installer'; name = 'Install-NNMods' }))
        Expect $p 1 "refused: repo 'NuclearNightmare-Community/base' does not own id 'nuclearnightmare-community.installer'"
        Tool add -Entry (New-Entry 'r-inst3.json' -Id 'nuclearnightmare-community.base' -mod 'base' -version '0.2.0' -Set ($nn + @{ kind = 'installer'; name = 'Install-NNMods' }))
        Expect $p 1 'refused: '
        Tool add -Entry (New-Entry 'e-inst.json' -Id 'nuclearnightmare-community.base-installer' -mod 'base' -Set ($nn + @{ kind = 'installer'; name = 'Install-NNMods' }))
        Expect $p 0 'added: nuclearnightmare-community.base-installer 0.1.0'
        $ix = Read-Index
        if (-not ($ix.packages | Where-Object { $_.id -ceq 'nuclearnightmare-community.base-installer' -and $_.kind -ceq 'installer' })) { $p.Add('installer not listed') }
    }
    Step 'catalog fields: a base without description and categories is accepted; a later base version without them removes them' {
        param($p)
        $nn = @{ repo = 'NuclearNightmare-Community/base'; publisher = 'NuclearNightmare-Community'; kind = 'base'; name = 'Nuclear Nightmare base pack' }
        Tool add -Entry (New-Entry 'e-base-0.2.0.json' -Id 'nuclearnightmare-community.base' -mod 'base' -version '0.2.0' -Set ($nn + @{ description = $null; categories = $null }))
        Expect $p 0 'added: nuclearnightmare-community.base 0.2.0'
        $b = (Read-Index).packages | Where-Object id -ceq 'nuclearnightmare-community.base'
        foreach ($f in 'description', 'categories') { if ($b.PSObject.Properties.Name -ccontains $f) { $p.Add("$f kept although the entry has none") } }
    }
    # Index schema 2 (spec-mod-manager-v2 story 1): written on every add; a schema-1 index is upgraded only when every
    # kind mod package ends with both fields; a newer schema is refused. Each on its own -Index file.
    Step 'schema: a schema-1 index whose mod packages have the fields is upgraded to 2' {
        param($p)
        $f = Join-Path $tmp 'up-ok.json'
        $ix = Read-Index; $ix.schema = 1
        Set-Content -LiteralPath $f -Value ($ix | ConvertTo-Json -Depth 64) -Encoding utf8NoBOM
        Tool add -Entry (New-Entry 'e-up-ok.json' -version '0.9.0') -Index $f
        Expect $p 0 'added: cawaltrip.markers 0.9.0'
        $got = Get-Content $f -Raw | ConvertFrom-Json -DateKind String -Depth 64
        if ($got.schema -ne 2) { $p.Add("schema $($got.schema), expected 2") }
    }
    Step 'schema: a schema-1 index holding a mod package without the fields is refused naming it; file unchanged' {
        param($p)
        $f = Join-Path $tmp 'up-old.json'
        $ix = Read-Index; $ix.schema = 1
        $old = $ix.packages | Where-Object id -ceq 'nuclearnightmare-community.hud-clock'
        $old.PSObject.Properties.Remove('categories')
        Set-Content -LiteralPath $f -Value ($ix | ConvertTo-Json -Depth 64) -Encoding utf8NoBOM
        $before = (Get-FileHash $f).Hash
        Tool add -Entry (New-Entry 'e-up-old.json' -version '0.9.0') -Index $f
        Expect $p 1 'refused: package nuclearnightmare-community.hud-clock in '
        if (-not "$($script:last[0])".Contains('categories: missing or not an array')) { $p.Add('reason does not name the field') }
        if ((Get-FileHash $f).Hash -ne $before) { $p.Add('index changed') }
    }
    Step 'schema: an index of schema 3 is refused; file unchanged' {
        param($p)
        $f = Join-Path $tmp 'up-new.json'
        $ix = Read-Index; $ix.schema = 3
        Set-Content -LiteralPath $f -Value ($ix | ConvertTo-Json -Depth 64) -Encoding utf8NoBOM
        $before = (Get-FileHash $f).Hash
        Tool add -Entry (New-Entry 'e-up-new.json' -version '0.9.0') -Index $f
        Expect $p 1 'refused: index schema 3 is newer than 2'
        if ((Get-FileHash $f).Hash -ne $before) { $p.Add('index changed') }
    }
    Step 'schema: an index without an integer schema (missing, or the string "1") is refused; file unchanged' {
        param($p)
        foreach ($case in 'missing', 'string') {
            $f = Join-Path $tmp "up-noschema-$case.json"
            $ix = Read-Index
            if ($case -eq 'missing') { $ix.PSObject.Properties.Remove('schema') } else { $ix.schema = '1' }
            Set-Content -LiteralPath $f -Value ($ix | ConvertTo-Json -Depth 64) -Encoding utf8NoBOM
            $before = (Get-FileHash $f).Hash
            Tool add -Entry (New-Entry "e-up-noschema-$case.json" -version '0.9.0') -Index $f
            Expect $p 1 'refused: index has no positive integer schema'
            if ((Get-FileHash $f).Hash -ne $before) { $p.Add("$case`: index changed") }
        }
    }
    Step 'scope: each of client, host, host-plus, both is accepted and stored' {
        param($p)
        $hc = @{ repo = 'NuclearNightmare-Community/hud-clock'; publisher = 'NuclearNightmare-Community'; name = 'HudClock' }
        $n = 0
        foreach ($sc in 'client', 'host', 'host-plus', 'both') {
            $ver = "0.3.$n"; $n++
            Tool add -Entry (New-Entry "e-hud-clock-$ver.json" -Id 'nuclearnightmare-community.hud-clock' -mod 'hud-clock' -version $ver -Set $hc -SetVersion @{ scope = $sc })
            Expect $p 0 "added: nuclearnightmare-community.hud-clock $ver"
            $c = (Read-Index).packages | Where-Object id -ceq 'nuclearnightmare-community.hud-clock'
            $got = ($c.versions | Where-Object version -ceq $ver).scope
            if ($got -cne $sc) { $p.Add("$ver scope '$got', expected '$sc'") }
        }
    }
    Step 'unknown command is refused' {
        param($p)
        Tool remove markers 0.1.0
        Expect $p 1 'refused: unknown command'
    }

    # --- bump -------------------------------------------------------------------------------------
    Step 'bump: serial + 1, issued now' {
        param($p)
        $before = (Read-Index).serial
        Tool bump
        Expect $p 0 "serial: $($before + 1)"
        $ix = Read-Index
        if ($ix.serial -ne $before + 1) { $p.Add("serial $($ix.serial), expected $($before + 1)") }
        if (-not ($script:last -ceq "issued: $($ix.issued)")) { $p.Add('issued not printed') }
        $age = [datetime]::UtcNow - [datetime]::Parse($ix.issued, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AdjustToUniversal)
        if ([math]::Abs($age.TotalMinutes) -gt 5) { $p.Add("issued $($ix.issued) is not now") }
    }

    # --- revoke-flow --------------------------------------------------------------------------------
    Step 'revoke-flow: sign-index with the release key verifies ok' {
        param($p)
        Tool sign-index -SecretKey $keys.release.Sec -TrustedKeys $trustFile -Minisign $Minisign
        Expect $p 0 'signed: '
        if (-not ($script:last -ceq 'outcome: ok')) { $p.Add('verifier output not shown') }
        $tc = (Get-Content "$indexFile.minisig")[2]
        if ($tc -cne "trusted comment: serial=$((Read-Index).serial)") { $p.Add("trusted comment '$tc'") }
    }
    Step 'revoke-flow: revoke needs a valid reason, action and known entry' {
        param($p)
        foreach ($bad in @(
                @('revoke', 'cawaltrip.markers', '0.1.0', '-Reason', '', '-Action', 'disable'),
                @('revoke', 'cawaltrip.markers', '0.1.0', '-Reason', "bad`tthing", '-Action', 'disable'),
                @('revoke', 'cawaltrip.markers', '0.1.0', '-Reason', "spoof`u{202E}txt", '-Action', 'disable'),
                @('revoke', 'cawaltrip.markers', '0.1.0', '-Reason', 'x', '-Action', 'Disable'),
                @('revoke', 'cawaltrip.markers', '9.9.9', '-Reason', 'x', '-Action', 'block'),
                @('revoke', 'cawaltrip.markers', '0.1.0', '-Reason', 'x', '-Action', 'block', '-Sha256', 'xyz'),
                @('revoke', 'markers', '0.1.0', '-Reason', 'x', '-Action', 'block'))) {
            Tool @bad
            if ($script:last.Count -ne 1) { $p.Add("$($bad -join ' '): expected one line, got: $($script:last -join ' | ')") }
            Expect $p 1 "refused: "
            if (($bad -join '').Contains([char]0x202E) -and $script:last[0] -cnotlike 'refused: -Reason must be*control characters') {
                $p.Add("reason with U+202E not refused as a control character: $($script:last[0])")
            }
        }
        if (Test-Path (Join-Path $tmp 'revoked.json')) { $p.Add('revoked.json written by a refused revoke') }
    }
    Step 'revoke-flow: revoke creates revoked.json with the index sha256' {
        param($p)
        Tool revoke CawalTrip.Markers 0.1.0 -Reason 'crash on map load' -Action disable
        Expect $p 0 'revoked: cawaltrip.markers 0.1.0'
        $rv = Read-Revoked
        if ($rv.revoked[0].id -cne 'cawaltrip.markers') { $p.Add("stored id '$($rv.revoked[0].id)', expected the normalized cawaltrip.markers") }
        if ($rv.schema -ne 1 -or $rv.serial -ne 1 -or $rv.revoked.Count -ne 1) { $p.Add("schema/serial/count $($rv.schema)/$($rv.serial)/$($rv.revoked.Count), expected 1/1/1") }
        if ($rv.revoked[0].sha256 -ne $sha -or $rv.revoked[0].action -ne 'disable') { $p.Add('entry sha256/action wrong') }
    }
    Step 'revoke-flow: same id+version+sha256 updates; other sha256 appends' {
        param($p)
        Tool revoke github.com/cawaltrip.markers 0.1.0 -Reason 'corrupts saves' -Action block
        Expect $p 0 'updated: cawaltrip.markers 0.1.0'
        Tool revoke cawaltrip.markers 9.9.9 -Reason 'never listed' -Action block -Sha256 ('C' * 64)
        Expect $p 0 'revoked: cawaltrip.markers 9.9.9'
        $rv = Read-Revoked
        if ($rv.serial -ne 3 -or $rv.revoked.Count -ne 2) { $p.Add("serial/count $($rv.serial)/$($rv.revoked.Count), expected 3/2") }
        if ($rv.revoked[0].reason -ne 'corrupts saves' -or $rv.revoked[0].action -ne 'block') { $p.Add('first entry not updated') }
        if ($rv.revoked[1].sha256 -cne ('c' * 64)) { $p.Add('-Sha256 not stored lower-case') }
    }
    Step 'revoke-flow: sign-revoked with the revoke key verifies ok' {
        param($p)
        Tool sign-revoked -SecretKey $keys.revoke.Sec -TrustedKeys $trustFile -Minisign $Minisign
        Expect $p 0 'signed: '
        if (-not ($script:last -ceq 'outcome: ok')) { $p.Add('verifier output not shown') }
        if (Test-Path (Join-Path $tmp 'revoked.json.minisig.new')) { $p.Add('.minisig.new left behind') }
    }
    # A rejected sign keeps the previous good signature, byte for byte, and leaves no temporary file.
    foreach ($w in @(
            @{ name = 'sign-revoked with the release key'; cmd = 'sign-revoked'; key = 'release'; file = 'revoked.json' },
            @{ name = 'sign-index with the revoke key'; cmd = 'sign-index'; key = 'revoke'; file = 'index.json' })) {
        Step "sign-wrong-key: $($w.name) is rejected; previous signature kept" {
            param($p)
            $sigPath = Join-Path $tmp "$($w.file).minisig"
            $before = [IO.File]::ReadAllBytes($sigPath)
            Tool $w.cmd -SecretKey $keys[$w.key].Sec -TrustedKeys $trustFile -Minisign $Minisign
            Expect $p 1 'refused: the verifier did not accept'
            if (-not ($script:last -ceq 'outcome: unknown-key')) { $p.Add('verifier output unknown-key not shown') }
            if (-not (Test-Path $sigPath)) { $p.Add('previous .minisig removed') }
            elseif ([Convert]::ToHexString([IO.File]::ReadAllBytes($sigPath)) -ne [Convert]::ToHexString($before)) { $p.Add('previous .minisig changed') }
            if (Test-Path "$sigPath.new") { $p.Add('.minisig.new left behind') }
        }
    }
    Step 'revoke-flow: verify -Index -Revoked -Package gives revoked' {
        param($p)
        Verify -Index index.json -Revoked revoked.json -Package $pkg -Id CawalTrip.Markers -Version 0.1.0
        Expect $p 1 'outcome: revoked'
        if (-not ($script:last -ceq 'message: package cawaltrip.markers 0.1.0 is revoked (block): corrupts saves')) { $p.Add('message lacks action and reason') }
    }
    Step 'revoke-flow: an unrevoked version with the same bytes is ok' {
        param($p)
        Verify -Index index.json -Revoked revoked.json -Package $pkg -Id cawaltrip.markers -Version 0.1.1
        Expect $p 0 'outcome: ok'
    }

    # --- dev builds (release.ps1 -Dev, base-pack.ps1 -Dev) are never added or verified ------------------------
    Step 'dev: add refuses a version with a -dev.<sha7> suffix and a version with devBuild; the index is unchanged' {
        param($p)
        $before = (Get-Content $indexFile -Raw)
        Tool add -Entry (New-Entry 'e-dev.json' -Version '0.1.2-dev.abc1234')
        Expect $p 1 'refused: entry field version: 0.1.2-dev.abc1234 is a dev build'
        Tool add -Entry (New-Entry 'e-devbuild.json' -Version '0.1.3' -SetVersion @{ devBuild = 'abc1234abc1234abc1234abc1234abc1234abc1' })
        Expect $p 1 'refused: entry field version: 0.1.3 is a dev build'
        if ((Get-Content $indexFile -Raw) -cne $before) { $p.Add('index.json changed') }
        # Not a dev suffix: -dev.<6 hex> and -devel.abc1234 are ordinary prereleases.
        Tool add -Entry (New-Entry 'e-pre.json' -Version '0.1.4-dev.abc123'); Expect $p 0 'added: cawaltrip.markers 0.1.4-dev.abc123'
    }
    Step 'dev: verify.ps1 rejects an index listing a dev version or devBuild (dev-build)' {
        param($p)
        $ix = Read-Index
        $ix.packages[0].versions[0] | Add-Member -NotePropertyName devBuild -NotePropertyValue 'abc1234' -Force
        Set-Content -LiteralPath $indexFile -Value ($ix | ConvertTo-Json -Depth 64) -Encoding utf8NoBOM
        $null = & $Minisign -S -s $keys.release.Sec -m $indexFile -x "$indexFile.minisig" 2>&1
        Verify -Index index.json
        Expect $p 1 'outcome: dev-build'
    }
} finally {
    Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
}
Write-Host "$($script:total - $script:failed)/$($script:total) passed"
if ($script:failed -or -not $script:total) { exit 1 }
exit 0
