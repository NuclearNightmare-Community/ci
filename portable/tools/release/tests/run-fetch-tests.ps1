#Requires -Version 7.5
<#
.SYNOPSIS
  Runs scripted scenarios of ../verify.ps1 for keys.json (-Keys, rotation) and fetch mode (-Fetch, -Url).
.DESCRIPTION
  Generates throwaway release, backup, revoke, stranger and next minisign keys in a temp folder with a
  trusted-keys file (release, backup, revoke), builds signed catalogs (keys.json, index.json,
  revoked.json) per scenario, and runs verify.ps1 in a child pwsh: keys.json checks in file mode, key
  rotation, and fetch mode through a stub transport map (-Transport), so no scenario touches the
  network. Checks outcome, exit code, output lines, the state file and the -OutDir contents. Prints
  PASS/FAIL per step, exits 1 if any step failed, and deletes the temp folder (keys included).

  -Verifier <exe> runs that program instead of verify.ps1: Nucleus's native test build <Core>CatalogTest.exe (Mod
  Manager v2 story 2). Its requests go over real HTTPS to https-fixture-server.ps1 (started here, on 127.0.0.1,
  serving each step's transport map), through -Proxy, with -PinCert naming the server's certificate; -Transport is
  still passed, so usage errors and the "transport:" line are checked as for verify.ps1.
.EXAMPLE
  pwsh -NoProfile -File tools/release/tests/run-fetch-tests.ps1
.EXAMPLE
  pwsh -NoProfile -File tools/release/tests/run-fetch-tests.ps1 -Verifier mods/Nucleus/build/native-out/test/NucleusCatalogTest.exe
#>
param([string] $Minisign, [string] $Verifier)
$ErrorActionPreference = 'Stop'
$verify = Join-Path (Split-Path $PSScriptRoot) 'verify.ps1'
$pwsh = (Get-Process -Id $PID).Path
if ($Verifier) {
    if (-not (Test-Path -LiteralPath $Verifier -PathType Leaf)) { throw "-Verifier not found: $Verifier" }
    $Verifier = (Resolve-Path -LiteralPath $Verifier).Path
}
if (-not $Minisign) {
    $cmd = Get-Command minisign -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $cmd) { throw 'minisign not found on PATH (winget install jedisct1.minisign); or pass -Minisign' }
    $Minisign = $cmd.Source
}

# Must match verify.ps1.
$UP = 'https://nuclearnightmare-community.github.io/catalog/'
$UF = 'https://github.com/NuclearNightmare-Community/catalog/releases/download/catalog/'
$UA = 'https://a.example/catalog/'
$UB = 'https://b.example/'
$UC = 'https://c.example:8443/nn/'
$Names = 'keys.json', 'keys.json.minisig', 'index.json', 'index.json.minisig', 'revoked.json', 'revoked.json.minisig'

$tmp = Join-Path ([IO.Path]::GetTempPath()) "nn-fetch-tests-$([guid]::NewGuid().ToString('N').Substring(0, 8))"
$null = New-Item -ItemType Directory $tmp
$script:failed = 0
$script:total = 0
$script:last = @()

function Step([string] $name, [scriptblock] $check) {
    $script:total++
    $problems = [Collections.Generic.List[string]]::new()
    try { & $check $problems } catch { $problems.Add("runner failure: $($_.Exception.Message) at $($_.InvocationInfo.ScriptLineNumber)") }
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

# Runs verify.ps1 in a child pwsh (or -Verifier, its requests through the fixture server serving the -Transport map);
# sets $script:last (output lines) and $script:code.
function Verify {
    $argv = @($args) + @('-TrustedKeys', $trustFile, '-Minisign', $Minisign)
    if ($Verifier) {
        $at = [array]::IndexOf([object[]]$argv, '-Transport')
        if ($at -ge 0) {
            Set-Content -LiteralPath $script:control -Value $argv[$at + 1] -Encoding utf8NoBOM
            $argv += '-Proxy', "127.0.0.1:$($script:serverPort)", '-PinCert', $script:serverCert
        }
        $script:last = @(& $Verifier @argv 2>&1 | ForEach-Object { "$_" })
    } else {
        $script:last = @(& $pwsh -NoProfile -NonInteractive -File $verify @argv 2>&1 | ForEach-Object { "$_" })
    }
    $script:code = $LASTEXITCODE
}
function Expect($problems, [string] $outcome) {
    $want = switch ($outcome) { 'ok' { 0 } 'error' { 2 } default { 1 } }
    if ($script:last[0] -cne "outcome: $outcome") { $problems.Add("first line '$($script:last[0])', expected 'outcome: $outcome'") }
    if ($script:code -ne $want) { $problems.Add("exit code $($script:code), expected $want") }
}
function Line($problems, [string] $text) {
    if (-not ($script:last | Where-Object { $_.Contains($text) })) { $problems.Add("output lacks '$text'") }
}
function NoStart($problems, [string] $prefix) {
    if ($script:last | Where-Object { $_.StartsWith($prefix) }) { $problems.Add("output has a line starting '$prefix'") }
}
function NoLine($problems, [string] $text) {
    if ($script:last | Where-Object { $_.Contains($text) }) { $problems.Add("output has '$text'") }
}
# The output lines starting with "endpoint: ", reduced to "<base> <ok|unreachable|rejected|skipped>".
function Endpoints { @($script:last | Where-Object { $_.StartsWith('endpoint: ') } | ForEach-Object { $w = $_.Substring(10).Split(' '); "$($w[0]) $($w[1].TrimEnd(':'))" }) }
function Order($problems, [string[]] $want) {
    $got = (Endpoints) -join ' | '
    if ($got -cne ($want -join ' | ')) { $problems.Add("endpoint lines '$got', expected '$($want -join ' | ')'") }
}
function Read-State([string] $path) { if (Test-Path $path) { Get-Content $path -Raw | ConvertFrom-Json -DateKind String -Depth 16 -NoEnumerate } }
function Write-State([string] $path, [hashtable] $s) {
    $null = New-Item -ItemType Directory -Force (Split-Path $path)
    Set-Content -LiteralPath $path -Value ($s | ConvertTo-Json -Depth 16) -Encoding utf8NoBOM
}
function Write-Json([string] $path, $obj) {
    $null = New-Item -ItemType Directory -Force (Split-Path $path)
    Set-Content -LiteralPath $path -Value ($obj | ConvertTo-Json -Depth 16) -Encoding utf8NoBOM
}

function Sign([string] $file, [string] $role, $serial) {
    $out = & $Minisign -S -s $keys[$role].Sec -m $file -t "serial=$serial" 2>&1
    if ($LASTEXITCODE -ne 0) { throw "minisign -S failed: $out" }
}
function Tamper([string] $file) {
    $b = [IO.File]::ReadAllBytes($file)
    $at = [Text.Encoding]::UTF8.GetString($b).IndexOf('"schema"')
    $b[$at + 1] = [byte][char]'S'
    [IO.File]::WriteAllBytes($file, $b)
}
function KeyIdOf([string] $pub) { [Convert]::ToHexString([Convert]::FromBase64String($pub), 2, 8) }
function NextOf([string] $role) { if ($role) { [ordered]@{ fingerprint = (KeyIdOf $keys[$role].Pub); key = $keys[$role].Pub } } }

# keys.json at $path, signed by $signer. $Set overrides fields; $Drop removes them.
function New-Keys([string] $path, [int] $serial = 1, [object[]] $endpoints = @($UP), [string] $next = $null,
                  [string] $signer = 'release', [switch] $tamper, [hashtable] $Set = @{}, [string[]] $Drop = @()) {
    $k = [ordered]@{ schema = 1; serial = $serial; issued = '2026-10-27T10:00:00Z'; next_release = (NextOf $next); endpoints = @($endpoints) }
    foreach ($n in $Set.Keys) { $k[$n] = $Set[$n] }
    foreach ($n in $Drop) { $k.Remove($n) }
    Write-Json $path $k
    Sign $path $signer $serial
    if ($tamper) { Tamper $path }
    $path
}
function New-Index([string] $path, [int] $serial = 3, [string] $signer = 'release', [switch] $tamper) {
    $ix = [ordered]@{
        schema = 1; serial = $serial; issued = '2026-10-27T10:00:00Z'
        game_builds = @([ordered]@{ version = 'V8.1.2'; build = '26193463' })
        packages = @([ordered]@{ id = 'nuclearnightmare-community.markers'; name = 'Markers'; kind = 'mod'; publisher = 'NuclearNightmare-Community'; repo = 'NuclearNightmare-Community/markers'
            versions = @([ordered]@{ version = '0.1.0'; scope = 'client'; url = 'https://github.com/NuclearNightmare-Community/markers/releases/download/v0.1.0/markers-0.1.0.zip'
                sha256 = $sha; size = $pkgBytes.Length; published = '2026-10-27T10:00:00Z' }) })
    }
    Write-Json $path $ix
    Sign $path $signer $serial
    if ($tamper) { Tamper $path }
    $path
}
function New-Revoked([string] $path, [int] $serial = 1, [string] $signer = 'revoke', [object[]] $entries = @()) {
    Write-Json $path ([ordered]@{ schema = 1; serial = $serial; issued = '2026-10-27T10:00:00Z'; revoked = @($entries) })
    Sign $path $signer $serial
    $path
}

# A served catalog in <case>/<label>/. -K/-X/-R are hashtables of New-Keys/New-Index/New-Revoked
# arguments, or $null for "not published". (Not named $Keys: that would hide $keys from Sign.)
function Site([string] $case, [string] $label, $K = @{}, $X = @{}, $R = @{}) {
    $dir = Join-Path $tmp $case $label
    $null = New-Item -ItemType Directory -Force $dir
    if ($null -ne $K) { $null = New-Keys (Join-Path $dir 'keys.json') @K }
    if ($null -ne $X) { $null = New-Index (Join-Path $dir 'index.json') @X }
    if ($null -ne $R) { $null = New-Revoked (Join-Path $dir 'revoked.json') @R }
    $dir
}
# Adds 200 entries for every file the site has and 404 for the rest, under $base.
function Serve([hashtable] $map, [string] $case, [string] $base, [string] $label) {
    foreach ($n in $Names) {
        $f = Join-Path $tmp $case $label $n
        $map["$base$n"] = if (Test-Path $f) { @{ status = 200; file = "$label/$n" } } else { @{ status = 404 } }
    }
}
function Save-Map([string] $case, [hashtable] $map) {
    $path = Join-Path $tmp $case 'transport.json'
    Write-Json $path $map
    $path
}
function CaseDir([string] $case) { $d = Join-Path $tmp $case; $null = New-Item -ItemType Directory -Force $d; $d }

$script:server = $null
try {
    if ($Verifier) {
        # The HTTPS fixture server, for the whole run; it reads the map path from $control on every request.
        $script:control = Join-Path $tmp 'fixture-map.txt'
        Set-Content -LiteralPath $script:control -Value '' -Encoding utf8NoBOM
        $serverLog = Join-Path $tmp 'fixture-server.log'
        $script:server = Start-Process $pwsh -PassThru -WindowStyle Hidden -RedirectStandardOutput $serverLog -RedirectStandardError (Join-Path $tmp 'fixture-server.err') -ArgumentList @(
            '-NoProfile', '-NonInteractive', '-File', (Join-Path $PSScriptRoot 'https-fixture-server.ps1'), '-ControlFile', $script:control, '-ParentPid', $PID)
        $deadline = [datetime]::UtcNow.AddSeconds(60)
        while (-not ($script:serverPort -and $script:serverCert)) {
            if ([datetime]::UtcNow -gt $deadline -or $script:server.HasExited) { throw "the HTTPS fixture server did not start: $(Get-Content $serverLog, (Join-Path $tmp 'fixture-server.err') -Raw -ErrorAction SilentlyContinue)" }
            Start-Sleep -Milliseconds 200
            foreach ($l in @(Get-Content -LiteralPath $serverLog -ErrorAction SilentlyContinue)) {
                if ($l -match '^port: (\d+)$') { $script:serverPort = $Matches[1] }
                if ($l -match '^cert: ([0-9a-f]{64})$') { $script:serverCert = $Matches[1] }
            }
        }
        Write-Host "fixture server: 127.0.0.1:$($script:serverPort), certificate $($script:serverCert)"
    }
    # --- keys, trust list, package ----------------------------------------------------------------
    $keys = @{}
    foreach ($role in 'release', 'backup', 'revoke', 'stranger', 'next') {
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
    $nextId = KeyIdOf $keys.next.Pub

    # =========================== keys.json in file mode =============================================
    Step 'keys-ok: release-signed keys.json; serial, endpoints, next release saved' {
        param($p)
        $d = CaseDir 'keys-ok'
        $k = New-Keys (Join-Path $d 'keys.json') -serial 2 -endpoints @($UA, $UB)
        $s = Join-Path $d 'state' 'state.json'
        Verify -Keys $k -StateFile $s
        Expect $p 'ok'
        Line $p "signer: release key 'fixture-release' ($(KeyIdOf $keys.release.Pub)) for keys.json"
        Line $p 'age: keys.json issued 2026-10-27T10:00:00Z'
        Line $p "endpoints: $UA, $UB"
        Line $p 'next-release: none'
        Line $p 'state: keys_serial = 2'
        Line $p 'keys.json serial 2 verified'
        $st = Read-State $s
        if ($st.keys_serial -ne 2) { $p.Add("state keys_serial '$($st.keys_serial)'") }
        if (($st.endpoints -join ',') -ne "$UA,$UB") { $p.Add("state endpoints '$($st.endpoints -join ',')'") }
        if ($null -ne $st.next_release) { $p.Add('state next_release not null') }
    }
    Step 'keys-backup: backup-signed keys.json is ok' {
        param($p)
        $d = CaseDir 'keys-backup'
        Verify -Keys (New-Keys (Join-Path $d 'keys.json') -signer backup)
        Expect $p 'ok'
        Line $p "signer: backup key 'fixture-backup'"
    }
    foreach ($bad in @(
            @{ name = 'keys-revoke'; signer = 'revoke'; want = 'unknown-key'; text = "signed by revoke key 'fixture-revoke'; a revoke key cannot sign keys.json" },
            @{ name = 'keys-stranger'; signer = 'stranger'; want = 'unknown-key'; text = 'which is not a trusted release or backup key' },
            @{ name = 'keys-tamper'; signer = 'release'; tamper = $true; want = 'bad-signature'; text = 'signature does not verify against keys.json' })) {
        Step "$($bad.name): $($bad.want); state unchanged" {
            param($p)
            $d = CaseDir $bad.name
            $s = Join-Path $d 'state.json'
            Write-State $s @{ keys_serial = 0; endpoints = @($UA) }
            $before = Get-Content $s -Raw
            Verify -Keys (New-Keys (Join-Path $d 'keys.json') -serial 3 -endpoints @($UB) -signer $bad.signer -tamper:([bool]$bad.tamper)) -StateFile $s
            Expect $p $bad.want
            Line $p $bad.text
            NoStart $p 'age: keys.json'
            NoStart $p 'endpoints: '
            if ((Get-Content $s -Raw) -cne $before) { $p.Add('state file changed') }
        }
    }
    Step 'keys-rollback: serial 4 after 5 is serial-rollback; state unchanged' {
        param($p)
        $d = CaseDir 'keys-rollback'
        $s = Join-Path $d 'state.json'
        Write-State $s @{ keys_serial = 5; endpoints = @($UA) }
        $before = Get-Content $s -Raw
        Verify -Keys (New-Keys (Join-Path $d 'keys.json') -serial 4 -endpoints @($UB)) -StateFile $s
        Expect $p 'serial-rollback'
        Line $p 'keys.json serial 4 is lower than the last accepted serial 5'
        if ((Get-Content $s -Raw) -cne $before) { $p.Add('state file changed') }
    }
    Step 'keys-equal: same serial is ok; saved endpoints kept' {
        param($p)
        $d = CaseDir 'keys-equal'
        $s = Join-Path $d 'state.json'
        Write-State $s @{ keys_serial = 5; endpoints = @($UA) }
        Verify -Keys (New-Keys (Join-Path $d 'keys.json') -serial 5 -endpoints @($UB)) -StateFile $s
        Expect $p 'ok'
        Line $p 'state: keys_serial = 5 unchanged'
        $st = Read-State $s
        if (($st.endpoints -join ',') -ne $UA) { $p.Add("state endpoints '$($st.endpoints -join ',')', expected $UA") }
    }
    Step 'keys-schema: schema 2 is schema-too-new' {
        param($p)
        $d = CaseDir 'keys-schema'
        Verify -Keys (New-Keys (Join-Path $d 'keys.json') -Set @{ schema = 2 })
        Expect $p 'schema-too-new'
        Line $p 'keys.json schema 2 is newer than 1'
    }
    $invalid = [ordered]@{
        'http endpoint'         = @{ endpoints = @('http://a.example/'); text = 'keys.json field endpoints[0]: not https://' }
        'raw host'              = @{ endpoints = @($UA, 'https://raw.githubusercontent.com/cawaltrip/x/'); text = 'keys.json field endpoints[1]: host raw.githubusercontent.com is not allowed' }
        'api host'              = @{ endpoints = @('https://API.github.com/repos/'); text = 'keys.json field endpoints[0]: host api.github.com is not allowed' }
        'empty list'            = @{ endpoints = @(); text = 'keys.json field endpoints: 0 entries' }
        'nine endpoints'        = @{ endpoints = @(1..9 | ForEach-Object { "https://e$_.example/" }); text = 'keys.json field endpoints: 9 entries' }
        'no trailing slash'     = @{ endpoints = @('https://a.example/catalog'); text = 'keys.json field endpoints[0]' }
        'query'                 = @{ endpoints = @('https://a.example/c?x=/'); text = 'keys.json field endpoints[0]' }
        'fragment'              = @{ endpoints = @('https://a.example/c#/'); text = 'keys.json field endpoints[0]' }
        'userinfo'              = @{ endpoints = @('https://user@a.example/'); text = 'keys.json field endpoints[0]' }
        'dot-dot segment'       = @{ endpoints = @('https://a.example/a/../'); text = 'keys.json field endpoints[0]: path has a . or .. segment' }
        'encoded dot segment'   = @{ endpoints = @('https://a.example/a/%2E%2e/'); text = 'keys.json field endpoints[0]: path has a . or .. segment' }
        'endpoint not a string' = @{ endpoints = @(5); text = 'keys.json field endpoints[0]: not a string' }
        'fingerprint not key'   = @{ Set = @{ next_release = [ordered]@{ fingerprint = (KeyIdOf $keys.release.Pub); key = $keys.next.Pub } }; text = 'keys.json field next_release.fingerprint:' }
        'fingerprint not hex'   = @{ Set = @{ next_release = [ordered]@{ fingerprint = 'xyz'; key = $keys.next.Pub } }; text = 'keys.json field next_release.fingerprint: missing or not 16 hex digits' }
        'next key garbage'      = @{ Set = @{ next_release = [ordered]@{ fingerprint = $nextId; key = 'RWQnope' } }; text = 'keys.json field next_release.key: missing or not a minisign public key' }
        'next = revoke key'     = @{ next = 'revoke'; text = "keys.json field next_release.key: is the trusted revoke key 'fixture-revoke'" }
        'next_release missing'  = @{ Drop = @('next_release'); text = 'keys.json field next_release: missing' }
        'serial negative'       = @{ Set = @{ serial = -1 }; text = 'keys.json field serial' }
        'issued not ISO'        = @{ Set = @{ issued = '2026-10-27' }; text = 'keys.json field issued' }
    }
    foreach ($name in $invalid.Keys) {
        $c = $invalid[$name]
        Step "keys-invalid: $name" {
            param($p)
            $d = CaseDir "keys-invalid-$($name -replace '\W', '-')"
            $s = Join-Path $d 'state.json'
            $nargs = @{}
            foreach ($k in 'endpoints', 'next', 'Set', 'Drop') { if ($c.ContainsKey($k)) { $nargs[$k] = $c[$k] } }
            if ($nargs.ContainsKey('endpoints')) { $nargs.endpoints = [object[]]$nargs.endpoints }
            Verify -Keys (New-Keys (Join-Path $d 'keys.json') @nargs) -StateFile $s
            Expect $p 'invalid-index'
            Line $p $c.text
            if (Test-Path $s) { $p.Add('state file written') }
        }
    }
    Step 'keys-signature: an explicit -KeysSignature path is ok' {
        param($p)
        $d = CaseDir 'keys-sig'
        $k = New-Keys (Join-Path $d 'keys.json')
        $sig = Join-Path $d 'other.sig'
        Move-Item "$k.minisig" $sig
        Verify -Keys $k -KeysSignature $sig
        Expect $p 'ok'
    }
    Step 'keys usage: -KeysSignature without -Keys is an error' {
        param($p)
        $d = CaseDir 'keys-usage'
        Verify -Index (New-Index (Join-Path $d 'index.json')) -KeysSignature (Join-Path $d 'x.minisig')
        Expect $p 'error'
        Line $p '-KeysSignature needs -Keys'
    }

    # =========================== rotation ===========================================================
    $rot = CaseDir 'rotation'
    $rotIndex = New-Index (Join-Path $rot 'index.json') -serial 10 -signer next
    $rotState = Join-Path $rot 'state.json'
    Step 'rotation: index signed by the next key alone is unknown-key' {
        param($p)
        Verify -Index $rotIndex
        Expect $p 'unknown-key'
    }
    Step 'rotation: with -Keys announcing it, the same index is ok' {
        param($p)
        $k = New-Keys (Join-Path $rot 'keys-1.json') -serial 1 -next next
        Verify -Keys $k -Index $rotIndex
        Expect $p 'ok'
        Line $p "next-release: $nextId"
        Line $p "signer: release key 'next-release' ($nextId)"
    }
    Step 'rotation: accepted with -StateFile, a later run trusts it from state only' {
        param($p)
        $k = New-Keys (Join-Path $rot 'keys-1s.json') -serial 1 -next next
        Verify -Keys $k -StateFile $rotState
        Expect $p 'ok'
        $st = Read-State $rotState
        if ($st.next_release.fingerprint -ne $nextId -or $st.next_release.key -ne $keys.next.Pub) { $p.Add('state next_release not saved') }
        Verify -Index $rotIndex -StateFile $rotState
        Expect $p 'ok'
        Line $p "signer: release key 'next-release'"
    }
    Step 'rotation: the accepted next key may sign keys.json' {
        param($p)
        Verify -Keys (New-Keys (Join-Path $rot 'keys-2.json') -serial 2 -next next -signer next) -StateFile $rotState
        Expect $p 'ok'
        Line $p "signer: release key 'next-release' ($nextId) for keys.json"
    }
    Step 'rotation: the next key never signs revoked.json' {
        param($p)
        Verify -Revoked (New-Revoked (Join-Path $rot 'revoked.json') -signer next) -StateFile $rotState
        Expect $p 'unknown-key'
        Line $p 'a release key cannot sign a revoked list'
    }
    Step 'rotation: keys.json with next_release null clears it; next run unknown-key' {
        param($p)
        Verify -Keys (New-Keys (Join-Path $rot 'keys-3.json') -serial 3) -StateFile $rotState
        Expect $p 'ok'
        Line $p 'next-release: none'
        $st = Read-State $rotState
        if ($null -ne $st.next_release) { $p.Add('state next_release not cleared') }
        Verify -Index $rotIndex -StateFile $rotState
        Expect $p 'unknown-key'
    }
    Step 'rotation: within one run, a cleared next key no longer signs the index' {
        param($p)
        $s = Join-Path $rot 'state-clear.json'
        Write-State $s @{ keys_serial = 1; endpoints = @($UP); next_release = (NextOf 'next') }
        Verify -Keys (New-Keys (Join-Path $rot 'keys-clear.json') -serial 2) -Index $rotIndex -StateFile $s
        Expect $p 'unknown-key'
    }

    # =========================== fetch mode ========================================================
    Step 'fetch-primary: no state, primary serves; files in -OutDir, package checked' {
        param($p)
        $case = 'fetch-primary'
        $null = Site $case 'p' -K @{ serial = 1; endpoints = @($UP) } -X @{ serial = 3 } -R @{ serial = 1 }
        $map = @{}; Serve $map $case $UP 'p'
        $t = Save-Map $case $map
        $out = Join-Path $tmp $case 'out'
        $s = Join-Path $tmp $case 'state.json'
        Verify -Fetch -OutDir $out -Transport $t -StateFile $s -Package $pkg -Id nuclearnightmare-community.markers -Version 0.1.0
        Expect $p 'ok'
        Line $p "transport: $t (fixture)"
        Order $p @("$UP ok")
        Line $p 'package: nuclearnightmare-community.markers 0.1.0 matches'
        Line $p "verified from $UP"
        foreach ($n in $Names) { if (-not (Test-Path (Join-Path $out $n))) { $p.Add("$n not in -OutDir") } }
        if (Get-ChildItem $out -Directory -Force) { $p.Add('temp folder left in -OutDir') }
        $st = Read-State $s
        if ($st.index_serial -ne 3 -or $st.revoked_serial -ne 1 -or $st.keys_serial -ne 1) { $p.Add("state serials $($st.index_serial)/$($st.revoked_serial)/$($st.keys_serial)") }
        if (($st.endpoints -join ',') -ne $UP) { $p.Add('state endpoints not saved') }
    }
    Step 'fetch-primary: keys.json 404 means none published' {
        param($p)
        $case = 'fetch-nokeys'
        $null = Site $case 'p' -K $null
        $map = @{}; Serve $map $case $UP 'p'
        $out = Join-Path $tmp $case 'out'
        $null = New-Item -ItemType Directory $out
        Set-Content (Join-Path $out 'keys.json') 'stale'
        Verify -Fetch -OutDir $out -Transport (Save-Map $case $map)
        Expect $p 'ok'
        Order $p @("$UP ok")
        if (Test-Path (Join-Path $out 'keys.json')) { $p.Add('stale keys.json kept in -OutDir') }
    }
    Step 'fetch-fallback-redirect: primary unreachable; fallback 302 to objects.githubusercontent.com' {
        param($p)
        $case = 'fetch-fallback'
        $null = Site $case 'f'
        $map = @{}
        foreach ($n in $Names) {
            $map["$UF$n"] = @{ status = 302; location = "https://objects.githubusercontent.com/x/$n" }
            $map["https://objects.githubusercontent.com/x/$n"] = @{ status = 200; file = "f/$n" }
        }
        $out = Join-Path $tmp $case 'out'
        Verify -Fetch -OutDir $out -Transport (Save-Map $case $map)
        Expect $p 'ok'
        Order $p @("$UP unreachable", "$UF ok")
        Line $p "verified from $UF"
        if (-not (Test-Path (Join-Path $out 'index.json'))) { $p.Add('index.json not in -OutDir') }
    }
    Step 'cap-10: saved [A] unreachable; fallback keys.json moves to [B]; index from B' {
        param($p)
        $case = 'cap-10'
        $null = Site $case 'f' -K @{ serial = 2; endpoints = @($UB) } -X @{ serial = 3 }
        $null = Site $case 'b' -K @{ serial = 2; endpoints = @($UB) } -X @{ serial = 7 }
        $map = @{}; Serve $map $case $UF 'f'; Serve $map $case $UB 'b'
        $s = Join-Path $tmp $case 'state.json'
        Write-State $s @{ keys_serial = 1; endpoints = @($UA) }
        Verify -Fetch -OutDir (Join-Path $tmp $case 'out') -Transport (Save-Map $case $map) -StateFile $s
        Expect $p 'ok'
        Order $p @("$UA unreachable", "$UF ok", "$UB ok")
        Line $p "endpoints: saved $UB; restarting the fetch order"
        Line $p 'index serial 7 and revoked list serial 1 verified'
        $st = Read-State $s
        if (($st.endpoints -join ',') -ne $UB -or $st.keys_serial -ne 2 -or $st.index_serial -ne 7) { $p.Add("state endpoints/keys/index $($st.endpoints -join ',')/$($st.keys_serial)/$($st.index_serial)") }
    }
    foreach ($bl in @(@{ name = 'tampered'; o = @{ serial = 2; endpoints = @($UB); tamper = $true }; want = 'bad-signature' },
                      @{ name = 'revoke-signed'; o = @{ serial = 2; endpoints = @($UB); signer = 'revoke' }; want = 'unknown-key' })) {
        Step "bad-list: fallback keys.json $($bl.name) is $($bl.want); endpoints stay [A]" {
            param($p)
            $case = "bad-list-$($bl.name)"
            $null = Site $case 'f' -K $bl.o
            $null = Site $case 'b' -K @{ serial = 2; endpoints = @($UB) }
            $map = @{}; Serve $map $case $UF 'f'; Serve $map $case $UB 'b'
            $s = Join-Path $tmp $case 'state.json'
            Write-State $s @{ keys_serial = 1; endpoints = @($UA) }
            Verify -Fetch -OutDir (Join-Path $tmp $case 'out') -Transport (Save-Map $case $map) -StateFile $s
            Expect $p $bl.want
            Order $p @("$UA unreachable", "$UF rejected")
            Line $p "message: endpoint ${UF}:"
            $st = Read-State $s
            if (($st.endpoints -join ',') -ne $UA -or $st.keys_serial -ne 1) { $p.Add("state endpoints/keys_serial changed: $($st.endpoints -join ',')/$($st.keys_serial)") }
        }
    }
    Step 'fallback-last: a list naming the fallback first still tries it after every listed base' {
        param($p)
        $case = 'fallback-last'
        $null = Site $case 'f' -K @{ serial = 1; endpoints = @($UF, $UA, $UB) }
        $map = @{}; Serve $map $case $UF 'f'
        $s = Join-Path $tmp $case 'state.json'
        Write-State $s @{ keys_serial = 1; endpoints = @($UF, $UA, $UB, $UA) }
        Verify -Fetch -OutDir (Join-Path $tmp $case 'out') -Transport (Save-Map $case $map) -StateFile $s
        Expect $p 'ok'
        Order $p @("$UA unreachable", "$UB unreachable", "$UF ok")
    }
    Step 'bad-redirect: redirect to another host is rejected url-not-allowed; next base used' {
        param($p)
        $case = 'bad-redirect-host'
        $null = Site $case 'p' -K $null
        $null = Site $case 'f'
        $map = @{}; Serve $map $case $UP 'p'; Serve $map $case $UF 'f'
        $map["${UP}index.json"] = @{ status = 302; location = 'https://evil.example/index.json' }
        Verify -Fetch -OutDir (Join-Path $tmp $case 'out') -Transport (Save-Map $case $map)
        Expect $p 'ok'
        Order $p @("$UP rejected", "$UF ok")
        Line $p "endpoint: $UP rejected (url-not-allowed): redirect from ${UP}index.json to https://evil.example/index.json is not allowed"
    }
    Step 'bad-redirect: redirect to http:// on an allowed host is rejected; it is the outcome' {
        param($p)
        $case = 'bad-redirect-http'
        $null = Site $case 'p'
        $map = @{}; Serve $map $case $UP 'p'
        $map["${UP}keys.json"] = @{ status = 301; location = 'http://github.com/x/keys.json' }
        $out = Join-Path $tmp $case 'out'
        Verify -Fetch -OutDir $out -Transport (Save-Map $case $map)
        Expect $p 'url-not-allowed'
        Order $p @("$UP rejected", "$UF unreachable")
        Line $p "message: endpoint ${UP}:"
    }
    Step 'redirects: 5 hops are followed (relative Location too), 6 are unreachable' {
        param($p)
        $case = 'redirect-limit'
        $null = Site $case 'f'
        $map = @{}; Serve $map $case $UF 'f'
        $map["${UF}index.json"] = @{ status = 307; location = 'https://objects.githubusercontent.com/h1' }
        for ($i = 1; $i -le 3; $i++) { $map["https://objects.githubusercontent.com/h$i"] = @{ status = 308; location = "/h$($i + 1)" } }
        $map['https://objects.githubusercontent.com/h4'] = @{ status = 303; location = 'https://release-assets.githubusercontent.com/h5' }
        $map['https://release-assets.githubusercontent.com/h5'] = @{ status = 200; file = 'f/index.json' }
        Verify -Fetch -OutDir (Join-Path $tmp $case 'out') -Transport (Save-Map $case $map)
        Expect $p 'ok'
        $map['https://release-assets.githubusercontent.com/h5'] = @{ status = 302; location = 'https://github.com/h6' }
        $map['https://github.com/h6'] = @{ status = 200; file = 'f/index.json' }
        Verify -Fetch -OutDir (Join-Path $tmp $case 'out2') -Transport (Save-Map $case $map)
        Expect $p 'error'
        Line $p "endpoint: $UF unreachable: more than 5 redirects"
    }
    Step 'size caps: a .minisig over 4096 bytes or a file over 4 MiB is unreachable' {
        param($p)
        $case = 'size-cap'
        $null = Site $case 'p'
        $null = Site $case 'f'
        $big = Join-Path $tmp $case 'big.bin'
        [IO.File]::WriteAllBytes($big, [byte[]]::new(4MB + 1))
        $sig = Join-Path $tmp $case 'sig.bin'
        [IO.File]::WriteAllBytes($sig, [byte[]]::new(4097))
        $map = @{}; Serve $map $case $UP 'p'; Serve $map $case $UF 'f'
        $map["${UP}index.json.minisig"] = @{ status = 200; file = 'sig.bin' }
        $map["${UF}revoked.json"] = @{ status = 200; file = 'big.bin' }
        Verify -Fetch -OutDir (Join-Path $tmp $case 'out') -Transport (Save-Map $case $map)
        Expect $p 'error'
        Line $p "endpoint: $UP unreachable: response from ${UP}index.json.minisig is over 4096 bytes"
        Line $p "endpoint: $UF unreachable: response from ${UF}revoked.json is over 4194304 bytes"
    }
    Step 'backoff: primary 429 Retry-After 120 is saved; the next run skips it' {
        param($p)
        $case = 'backoff'
        $null = Site $case 'p'
        $null = Site $case 'f'
        $map = @{}; Serve $map $case $UP 'p'; Serve $map $case $UF 'f'
        $map["${UP}keys.json"] = @{ status = 429; retryAfter = 120 }
        $s = Join-Path $tmp $case 'state.json'
        $out = Join-Path $tmp $case 'out'
        Verify -Fetch -OutDir $out -Transport (Save-Map $case $map) -StateFile $s
        Expect $p 'ok'
        Order $p @("$UP unreachable", "$UF ok")
        Line $p 'HTTP 429'
        $st = Read-State $s
        $until = $st.backoff.'nuclearnightmare-community.github.io'
        if (-not $until) { $p.Add('no backoff saved for nuclearnightmare-community.github.io') }
        else {
            $secs = ([datetime]::Parse($until, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AdjustToUniversal) - [datetime]::UtcNow).TotalSeconds
            if ($secs -lt 90 -or $secs -gt 125) { $p.Add("backoff ends in $secs s, expected about 120") }
        }
        Serve $map $case $UP 'p'
        Verify -Fetch -OutDir $out -Transport (Save-Map $case $map) -StateFile $s
        Expect $p 'ok'
        Order $p @("$UP skipped", "$UF ok")
        Line $p "endpoint: $UP skipped (backoff until $until)"
    }
    foreach ($bo in @(@{ name = '403 Retry-After 5 clamps to 60'; e = @{ status = 403; retryAfter = 5 }; lo = 50; hi = 65 },
                      @{ name = '429 without Retry-After is 3600'; e = @{ status = 429 }; lo = 3590; hi = 3605 },
                      @{ name = '429 Retry-After 999999 clamps to 86400'; e = @{ status = 429; retryAfter = '999999' }; lo = 86390; hi = 86405 })) {
        Step "backoff: $($bo.name); written even when the run fails" {
            param($p)
            $case = "backoff-$($bo.lo)"
            $map = @{ "${UP}keys.json" = $bo.e }
            $s = Join-Path $tmp $case 'state.json'
            $null = CaseDir $case
            Verify -Fetch -OutDir (Join-Path $tmp $case 'out') -Transport (Save-Map $case $map) -StateFile $s
            Expect $p 'error'
            $until = (Read-State $s).backoff.'nuclearnightmare-community.github.io'
            if (-not $until) { $p.Add('no backoff saved') }
            else {
                $secs = ([datetime]::Parse($until, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AdjustToUniversal) - [datetime]::UtcNow).TotalSeconds
                if ($secs -lt $bo.lo -or $secs -gt $bo.hi) { $p.Add("backoff ends in $secs s, expected $($bo.lo)..$($bo.hi)") }
            }
        }
    }

    # offline-cache builds on a successful fetch into its -OutDir.
    $oc = 'offline'
    $null = Site $oc 'p' -K @{ serial = 1; endpoints = @($UP) } -X @{ serial = 4 } -R @{ serial = 2 }
    $ocMap = @{}; Serve $ocMap $oc $UP 'p'
    $ocOut = Join-Path $tmp $oc 'out'
    $ocState = Join-Path $tmp $oc 'state.json'
    Step 'offline-cache: every base unreachable; the verified copy in -OutDir is used' {
        param($p)
        Verify -Fetch -OutDir $ocOut -Transport (Save-Map $oc $ocMap) -StateFile $ocState
        Expect $p 'ok'
        $empty = Join-Path $tmp $oc 'empty.json'
        Set-Content $empty '{}'
        Verify -Fetch -OutDir $ocOut -Transport $empty -StateFile $ocState -Package $pkg -Id nuclearnightmare-community.markers -Version 0.1.0
        Expect $p 'ok'
        Order $p @("$UP unreachable", "$UF unreachable")
        Line $p "fetch: no endpoint reachable; using the verified copy in $ocOut"
        Line $p 'age: index issued 2026-10-27T10:00:00Z'
        Line $p 'age: revoked list issued'
        Line $p 'age: keys.json issued'
        Line $p 'package: nuclearnightmare-community.markers 0.1.0 matches'
        Line $p "verified (verified copy in $ocOut)"
    }
    Step 'offline-empty: every base unreachable and no copy is an error' {
        param($p)
        $empty = Join-Path $tmp $oc 'empty.json'
        Verify -Fetch -OutDir (Join-Path $tmp $oc 'none') -Transport $empty
        Expect $p 'error'
        Line $p 'no endpoint reachable and no verified copy'
    }
    Step 'rejection-wins: tampered primary index, fallback unreachable, copy present' {
        param($p)
        $null = Site $oc 'bad' -K @{ serial = 2; endpoints = @($UP) } -X @{ serial = 5; tamper = $true }
        $map = @{}; Serve $map $oc $UP 'bad'
        $before = (Get-FileHash (Join-Path $ocOut 'index.json')).Hash
        Verify -Fetch -OutDir $ocOut -Transport (Save-Map $oc $map) -StateFile $ocState
        Expect $p 'bad-signature'
        Order $p @("$UP rejected", "$UF unreachable")
        NoLine $p 'using the verified copy'
        if ((Get-FileHash (Join-Path $ocOut 'index.json')).Hash -ne $before) { $p.Add('copy in -OutDir changed') }
        $st = Read-State $ocState
        if ($st.keys_serial -ne 1 -or $st.index_serial -ne 4) { $p.Add("rejected attempt changed state: keys $($st.keys_serial), index $($st.index_serial)") }
    }
    Step 'revoked-404: allowed with no revoked_serial in state' {
        param($p)
        $case = 'revoked-404'
        $null = Site $case 'p' -R $null
        $map = @{}; Serve $map $case $UP 'p'
        $out = Join-Path $tmp $case 'out'
        Verify -Fetch -OutDir $out -Transport (Save-Map $case $map) -StateFile (Join-Path $tmp $case 'state.json')
        Expect $p 'ok'
        Order $p @("$UP ok")
        if (Test-Path (Join-Path $out 'revoked.json')) { $p.Add('revoked.json in -OutDir') }
    }
    Step 'revoked-404: with revoked_serial in state the endpoint is unreachable' {
        param($p)
        $case = 'revoked-404'
        $map = @{}; Serve $map $case $UP 'p'
        $s = Join-Path $tmp $case 'state2.json'
        Write-State $s @{ revoked_serial = 1 }
        Verify -Fetch -OutDir (Join-Path $tmp $case 'out2') -Transport (Save-Map $case $map) -StateFile $s
        Expect $p 'error'
        Line $p "endpoint: $UP unreachable: HTTP 404 from ${UP}revoked.json"
    }
    Step 'url-mode: -Url unreachable is an error; the fallback is not tried' {
        param($p)
        $case = 'url-mode'
        $null = CaseDir $case
        Verify -Url $UC -OutDir (Join-Path $tmp $case 'out') -Transport (Save-Map $case @{})
        Expect $p 'error'
        Order $p @("$UC unreachable")
        NoLine $p $UF
    }
    Step 'url-mode: -Url unreachable is an error even with a verified copy in -OutDir' {
        param($p)
        $case = 'url-mode-copy'
        $null = Site $case 'c'
        $map = @{}; Serve $map $case $UC 'c'
        $out = Join-Path $tmp $case 'out'
        Verify -Url $UC -OutDir $out -Transport (Save-Map $case $map)
        Expect $p 'ok'
        Verify -Url $UC -OutDir $out -Transport (Save-Map $case @{})
        Expect $p 'error'
        Line $p '-Url has no fallback'
        NoLine $p 'using the verified copy'
    }
    Step 'url-mode: a rejected -Url base gives its rejection code' {
        param($p)
        $case = 'url-mode-rejected'
        $null = Site $case 'c' -X @{ serial = 3; tamper = $true }
        $map = @{}; Serve $map $case $UC 'c'
        Verify -Url $UC -OutDir (Join-Path $tmp $case 'out') -Transport (Save-Map $case $map)
        Expect $p 'bad-signature'
        Order $p @("$UC rejected")
        Line $p "endpoint ${UC}:"
    }
    Step 'url-mode: -Url ok with no restart even when keys.json moves the endpoints' {
        param($p)
        $case = 'url-mode-ok'
        $null = Site $case 'c' -K @{ serial = 1; endpoints = @($UA) }
        $map = @{}; Serve $map $case $UC 'c'
        $s = Join-Path $tmp $case 'state.json'
        Verify -Url $UC -OutDir (Join-Path $tmp $case 'out') -Transport (Save-Map $case $map) -StateFile $s
        Expect $p 'ok'
        Order $p @("$UC ok")
        NoLine $p 'restarting'
        if (((Read-State $s).endpoints -join ',') -ne $UA) { $p.Add('endpoints not saved') }
    }
    Step 'restart limit: at most 2 restarts; the third moving keys.json is used as is' {
        param($p)
        $case = 'restarts'
        $null = Site $case 'p' -K @{ serial = 1; endpoints = @($UA) }
        $null = Site $case 'a' -K @{ serial = 2; endpoints = @($UB) }
        $null = Site $case 'b' -K @{ serial = 3; endpoints = @($UC) } -X @{ serial = 9 }
        $null = Site $case 'c' -X @{ serial = 11 }
        $map = @{}; Serve $map $case $UP 'p'; Serve $map $case $UA 'a'; Serve $map $case $UB 'b'; Serve $map $case $UC 'c'
        $s = Join-Path $tmp $case 'state.json'
        Verify -Fetch -OutDir (Join-Path $tmp $case 'out') -Transport (Save-Map $case $map) -StateFile $s
        Expect $p 'ok'
        Order $p @("$UP ok", "$UA ok", "$UB ok")
        if (@($script:last | Where-Object { $_.StartsWith('endpoints: saved') }).Count -ne 2) { $p.Add('expected 2 restarts') }
        Line $p 'index serial 9 and revoked list serial 1 verified'
        $st = Read-State $s
        if (($st.endpoints -join ',') -ne $UC -or $st.keys_serial -ne 3) { $p.Add("state endpoints/keys_serial $($st.endpoints -join ',')/$($st.keys_serial)") }
    }
    Step 'fetch rotation: keys.json announcing the next key makes its index ok' {
        param($p)
        $case = 'fetch-rotation'
        $null = Site $case 'p' -K @{ serial = 1; endpoints = @($UP); next = 'next' } -X @{ serial = 2; signer = 'next' }
        $map = @{}; Serve $map $case $UP 'p'
        Verify -Fetch -OutDir (Join-Path $tmp $case 'out') -Transport (Save-Map $case $map)
        Expect $p 'ok'
        Line $p "signer: release key 'next-release'"
    }
    Step 'restart then offline: the copy holds the restart keys.json and is used' {
        param($p)
        $case = 'restart-copy'
        $null = Site $case 'p' -K @{ serial = 1; endpoints = @($UP) }
        $map = @{}; Serve $map $case $UP 'p'
        $out = Join-Path $tmp $case 'out'
        $s = Join-Path $tmp $case 'state.json'
        Verify -Fetch -OutDir $out -Transport (Save-Map $case $map) -StateFile $s
        Expect $p 'ok'
        $null = Site $case 'f' -K @{ serial = 2; endpoints = @($UB) } -X $null -R $null
        $map = @{}; Serve $map $case $UF 'f'
        Verify -Fetch -OutDir $out -Transport (Save-Map $case $map) -StateFile $s
        Expect $p 'ok'
        Order $p @("$UP unreachable", "$UF ok", "$UB unreachable", "$UF unreachable")
        Line $p "fetch: no endpoint reachable; using the verified copy in $out"
        Line $p 'keys.json serial 2 and index serial 3'
    }
    Step 'copy without revoked.json while state holds revoked_serial is an error' {
        param($p)
        $case = 'copy-no-revoked'
        $null = Site $case 'p' -R $null
        $map = @{}; Serve $map $case $UP 'p'
        $out = Join-Path $tmp $case 'out'
        $s = Join-Path $tmp $case 'state.json'
        Verify -Fetch -OutDir $out -Transport (Save-Map $case $map) -StateFile $s
        Expect $p 'ok'
        $st = Get-Content $s -Raw | ConvertFrom-Json -AsHashtable
        $st.revoked_serial = 1
        Write-State $s $st
        Verify -Fetch -OutDir $out -Transport (Save-Map $case @{}) -StateFile $s
        Expect $p 'error'
        Line $p "the verified copy in $out has no revoked.json"
    }
    foreach ($dv in @(@{ name = 'tampered index'; pIdx = @{ serial = 3; tamper = $true }; big = $false; want = 'ok' },
                      @{ name = 'oversized index signature'; pIdx = @{ serial = 3 }; big = $true; want = 'ok' },
                      @{ name = 'fallback index signed by next'; pIdx = @{ serial = 3; tamper = $true }; big = $false; want = 'bad-signature'; fNext = $true })) {
        Step "discard: a failed attempt's keys.json state and next key are dropped ($($dv.name))" {
            param($p)
            $case = "discard-$($dv.name -replace '\W', '-')"
            $null = Site $case 'p' -K @{ serial = 5; endpoints = @($UP); next = 'next' } -X $dv.pIdx
            if ($dv.fNext) { $null = Site $case 'f' -K $null -X @{ serial = 4; signer = 'next' } }
            else { $null = Site $case 'f' -K @{ serial = 1; endpoints = @($UP) } -X @{ serial = 4 } }
            $map = @{}; Serve $map $case $UP 'p'; Serve $map $case $UF 'f'
            if ($dv.big) {
                $big = Join-Path $tmp $case 'sig.bin'
                [IO.File]::WriteAllBytes($big, [byte[]]::new(4097))
                $map["${UP}index.json.minisig"] = @{ status = 200; file = 'sig.bin' }
            }
            $s = Join-Path $tmp $case 'state.json'
            Verify -Fetch -OutDir (Join-Path $tmp $case 'out') -Transport (Save-Map $case $map) -StateFile $s
            Expect $p $dv.want
            if ($dv.fNext) {
                Line $p "endpoint: $UF rejected (unknown-key)"
                $st = Read-State $s
                if ($null -ne $st.keys_serial -or $null -ne $st.next_release) { $p.Add('state kept keys_serial or next_release from the failed attempt') }
            }
            else {
                Order $p @("$UP $(if ($dv.big) { 'unreachable' } else { 'rejected' })", "$UF ok")
                $st = Read-State $s
                if ($st.keys_serial -ne 1) { $p.Add("state keys_serial '$($st.keys_serial)', expected 1") }
                if ($null -ne $st.next_release) { $p.Add('state next_release kept from the failed attempt') }
            }
        }
    }
    Step 'redirect to a host allowed only as a candidate base is followed' {
        param($p)
        $case = 'redirect-candidate'
        $null = Site $case 'a' -K $null
        $map = @{}; Serve $map $case $UA 'a'
        $map["${UA}index.json"] = @{ status = 302; location = 'https://b.example/mirror/index.json' }
        $map['https://b.example/mirror/index.json'] = @{ status = 200; file = 'a/index.json' }
        $s = Join-Path $tmp $case 'state.json'
        Write-State $s @{ endpoints = @($UA, $UB) }
        Verify -Fetch -OutDir (Join-Path $tmp $case 'out') -Transport (Save-Map $case $map) -StateFile $s
        Expect $p 'ok'
        Order $p @("$UA ok")
    }
    Step 'fetch revoked match: the fetched revoked.json lists the package; outcome revoked' {
        param($p)
        $case = 'fetch-revoked'
        $entry = [ordered]@{ id = 'nuclearnightmare-community.markers'; version = '0.1.0'; sha256 = $sha; reason = 'crash on map load'; action = 'disable' }
        $null = Site $case 'p' -R @{ serial = 1; entries = @($entry) }
        $map = @{}; Serve $map $case $UP 'p'
        Verify -Fetch -OutDir (Join-Path $tmp $case 'out') -Transport (Save-Map $case $map) -Package $pkg -Id nuclearnightmare-community.markers -Version 0.1.0
        Expect $p 'revoked'
        Line $p 'package nuclearnightmare-community.markers 0.1.0 is revoked (disable): crash on map load'
    }
    Step 'index.json 404 at a base makes it unreachable' {
        param($p)
        $case = 'index-404'
        $null = Site $case 'p' -K $null -X $null
        $map = @{}; Serve $map $case $UP 'p'
        Verify -Fetch -OutDir (Join-Path $tmp $case 'out') -Transport (Save-Map $case $map)
        Expect $p 'error'
        Line $p "endpoint: $UP unreachable: HTTP 404 from ${UP}index.json"
    }
    Step 'HTTP 500 and a signature 404 after its file make a base unreachable' {
        param($p)
        $case = 'status-unreachable'
        $null = Site $case 'p'
        $null = Site $case 'f'
        $map = @{}; Serve $map $case $UP 'p'; Serve $map $case $UF 'f'
        $map["${UP}index.json"] = @{ status = 500 }
        $map["${UF}keys.json.minisig"] = @{ status = 404 }
        Verify -Fetch -OutDir (Join-Path $tmp $case 'out') -Transport (Save-Map $case $map)
        Expect $p 'error'
        Order $p @("$UP unreachable", "$UF unreachable")
        Line $p "HTTP 500 from ${UP}index.json"
        Line $p "HTTP 404 from ${UF}keys.json.minisig"
    }
    Step 'an unexpected failure at a base counts as unreachable; the next base is tried' {
        param($p)
        $case = 'catch-all'
        $null = Site $case 'p' -K @{ serial = 5; endpoints = @($UP); next = 'next' }
        $null = Site $case 'f' -K $null
        $map = @{}; Serve $map $case $UP 'p'; Serve $map $case $UF 'f'
        $map["${UP}index.json"] = @{ status = 200; file = 'p/missing.bin' }
        $s = Join-Path $tmp $case 'state.json'
        Verify -Fetch -OutDir (Join-Path $tmp $case 'out') -Transport (Save-Map $case $map) -StateFile $s
        Expect $p 'ok'
        Order $p @("$UP unreachable", "$UF ok")
        $st = Read-State $s
        if ($null -ne $st.keys_serial -or $null -ne $st.next_release) { $p.Add('state kept keys_serial or next_release from the failed attempt') }
    }
    $badStates = [ordered]@{
        'endpoints http'          = @{ endpoints = @('http://x/') }
        'endpoints empty'         = @{ endpoints = @() }
        'next_release mismatched' = @{ next_release = [ordered]@{ fingerprint = (KeyIdOf $keys.release.Pub); key = $keys.next.Pub } }
        'keys_serial negative'    = @{ keys_serial = -1 }
        'backoff not ISO'         = @{ backoff = @{ h = 'nope' } }
    }
    foreach ($name in $badStates.Keys) {
        $bs = $badStates[$name]
        Step "state-invalid: $name is an error" {
            param($p)
            $case = "state-invalid-$($name -replace '\W', '-')"
            $null = Site $case 'p'
            $map = @{}; Serve $map $case $UP 'p'
            $s = Join-Path $tmp $case 'state.json'
            Write-State $s $bs
            Verify -Fetch -OutDir (Join-Path $tmp $case 'out') -Transport (Save-Map $case $map) -StateFile $s
            Expect $p 'error'
            Line $p 'state file has no valid'
        }
    }
    # Real files and paths under $tmp, so each step fails only on its own rule and never writes elsewhere.
    $ud = CaseDir 'usage'
    $uo = Join-Path $ud 'o'
    $ux = New-Index (Join-Path $ud 'index.json')
    $uk = New-Keys (Join-Path $ud 'keys.json')
    $ur = New-Revoked (Join-Path $ud 'revoked.json')
    $ut = Save-Map 'usage' @{}
    $usage = [ordered]@{
        '-Fetch with -Index'        = @(@('-Fetch', '-Index', $ux, '-OutDir', $uo, '-Transport', $ut), '-Fetch and -Url do not combine with -Index')
        '-Fetch with -Keys'         = @(@('-Fetch', '-Keys', $uk, '-OutDir', $uo, '-Transport', $ut), '-Fetch and -Url do not combine with -Index')
        '-Fetch with -Revoked'      = @(@('-Fetch', '-Revoked', $ur, '-OutDir', $uo, '-Transport', $ut), '-Fetch and -Url do not combine with -Index')
        '-Fetch without -OutDir'    = @(@('-Fetch', '-Transport', $ut), '-Fetch and -Url need -OutDir')
        '-Fetch with -Url'          = @(@('-Fetch', '-Url', $UC, '-OutDir', $uo, '-Transport', $ut), '-Fetch and -Url do not go together')
        '-Url not https'            = @(@('-Url', 'http://a.example/', '-OutDir', $uo, '-Transport', $ut), '-Url: ')
        '-OutDir without -Fetch'    = @(@('-Index', $ux, '-OutDir', $uo), '-OutDir needs -Fetch or -Url')
        '-Transport without -Fetch' = @(@('-Index', $ux, '-Transport', $ut), '-Transport needs -Fetch or -Url')
        '-Transport missing file'   = @(@('-Fetch', '-OutDir', $uo, '-Transport', (Join-Path $ud 'missing.json')), 'transport file not found')
    }
    foreach ($name in $usage.Keys) {
        $argv, $msg = $usage[$name]
        Step "fetch-usage: $name is an error" {
            param($p)
            Verify @argv
            Expect $p 'error'
            Line $p $msg
        }
    }
} finally {
    if ($script:server -and -not $script:server.HasExited) { Stop-Process -Id $script:server.Id -Force -ErrorAction SilentlyContinue; $script:server.WaitForExit(5000) | Out-Null }
    Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
}
Write-Host "$($script:total - $script:failed)/$($script:total) passed"
if ($script:failed -or -not $script:total) { exit 1 }
exit 0
