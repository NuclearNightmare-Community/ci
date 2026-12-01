#Requires -Version 7.5
<#
.SYNOPSIS
  Runs the reference verifier (../verify.ps1) against every fixture under fixtures/ and checks its outcome.
.DESCRIPTION
  Generates four throwaway minisign keys (release, backup, revoke, stranger) in a temp folder, writes a
  trusted-keys file with the first three, builds a deterministic package, and for each fixture folder:
  fills {{SHA256}}/{{SHA256_UPPER}}/{{SIZE}} in index.json and revoked.json (each optional), signs them with the case's
  keys, applies the case's mutations, runs verify.ps1 in a child pwsh (-Index for index.json, -Revoked
  for revoked.json) and compares the outcome line, exit code, expected text and state file.
  The temp folder (keys included) is deleted at the end. Fixtures hold only JSON: no keys, no signatures.

  case.json fields:
    expect       outcome code verify.ps1 must print (exit 0 for ok, 2 for error, else 1)
    signWith     release | backup | revoke | stranger (signs index.json)
    revokedSignWith  the key that signs revoked.json (default revoke)
    revokedTamper    true: change one byte of revoked.json after signing
    args         none: run with neither -Index nor -Revoked, whatever files the fixture has
    rejected     index | revoked: the file whose signature the case rejects (default: index if the
                 fixture has index.json); output about that file must stop at its signature
    trust        fixture (default: -TrustedKeys with release, backup, revoke) | builtin (no -TrustedKeys)
                 | duplicate (-TrustedKeys listing the release key also as revoke)
                 | embedded (a temp copy of verify.ps1 with the fixture keys in $BuiltInKeys, no -TrustedKeys)
    minisign     param (default: pass -Minisign) | path (no -Minisign; minisign's folder is put on PATH)
    signature    default (<index>.minisig) | explicit (signature moved to index.sig, passed as -Signature)
                 | orphan (pass -Signature <work>/index.json.minisig, for a fixture without index.json)
    revokedSignature  default (<revoked>.minisig) | explicit (moved to revoked.sig, passed as
                 -RevokedSignature) | orphan (pass -RevokedSignature, for a fixture without revoked.json)
    tamper       true: change one byte of the index after signing
    sigMutate    malformed: replace the signature line with garbage; delete: remove the .minisig.
                 Applies to index.json's signature, or to revoked.json's when the fixture has no index.json
    stateSerial  index_serial written to a state file before the run, or "missing" (state path that doesn't exist)
    stateRevokedSerial  revoked_serial written to the same state file before the run
    expectState  index_serial the state file must hold after the run
    expectRevokedState  revoked_serial the state file must hold after the run
    package      { id, version, mutate: none | byte | grow }: pass -Package/-Id/-Version
    expectText   strings that must appear in the output
    expectMatch  regexes (case-sensitive) that some output line must match

  -Verifier <exe> runs that program with the same arguments instead of verify.ps1: Nucleus's native test build
  <Core>CatalogTest.exe (Mod Manager v2 story 2), which must decide every fixture as verify.ps1 does. Cases with
  trust: embedded (they patch verify.ps1's source) are shown as SKIP and don't count as failures.
.EXAMPLE
  pwsh -NoProfile -File tools/release/tests/run-tests.ps1
.EXAMPLE
  pwsh -NoProfile -File tools/release/tests/run-tests.ps1 -Verifier mods/Nucleus/build/native-out/test/NucleusCatalogTest.exe
#>
param(
    [string] $Filter = '*',
    [string] $Minisign,
    [string] $Verifier
)
$ErrorActionPreference = 'Stop'
$verify = Join-Path (Split-Path $PSScriptRoot) 'verify.ps1'
# The whole $BuiltInKeys = @( ... ) block, up to the first line that is ")".
$builtInBlockRx = '(?ms)^\$BuiltInKeys = @\(.*?^\)\r?$'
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

function Invoke-Minisign {
    $out = & $Minisign @args 2>&1
    if ($LASTEXITCODE -ne 0) { throw "minisign $($args -join ' ') failed: $out" }
}

$tmp = Join-Path ([IO.Path]::GetTempPath()) "nn-verify-tests-$([guid]::NewGuid().ToString('N').Substring(0, 8))"
$null = New-Item -ItemType Directory $tmp
$failed = 0
$total = 0
$skipped = 0
try {
    # --- keys and trust list ---------------------------------------------------------------------
    $keys = @{}
    foreach ($role in 'release', 'backup', 'revoke', 'stranger') {
        $pub = Join-Path $tmp "$role.pub"
        $sec = Join-Path $tmp "$role.key"
        Invoke-Minisign -G -W -p $pub -s $sec
        $keys[$role] = @{ Pub = (Get-Content $pub)[1].Trim(); Sec = $sec }
    }
    $trustFile = Join-Path $tmp 'trusted-keys.json'
    $trust = foreach ($role in 'release', 'backup', 'revoke') { [ordered]@{ role = $role; name = "fixture-$role"; key = $keys[$role].Pub } }
    ConvertTo-Json @($trust) | Set-Content -LiteralPath $trustFile -Encoding utf8NoBOM
    $dupTrustFile = Join-Path $tmp 'trusted-keys-duplicate.json'
    $dup = @($trust) + [ordered]@{ role = 'revoke'; name = 'fixture-release-as-revoke'; key = $keys['release'].Pub }
    ConvertTo-Json @($dup) | Set-Content -LiteralPath $dupTrustFile -Encoding utf8NoBOM

    # --- deterministic package -------------------------------------------------------------------
    $pkgBytes = [byte[]]::new(4096)
    for ($i = 0; $i -lt $pkgBytes.Length; $i++) { $pkgBytes[$i] = $i % 251 }
    $sha = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($pkgBytes)).ToLowerInvariant()

    # --- the built-in keys: one per role (release, backup, revoke, in that order), distinct ids,
    # each equal to its row (public key and key id) in the Keys table of KEYS.md ------------------
    $total++
    $problems = [Collections.Generic.List[string]]::new()
    $block = [regex]::Match((Get-Content -LiteralPath $verify -Raw), $builtInBlockRx).Value
    $lines = @($block -split '\r?\n' | Select-Object -Skip 1 | Where-Object { $_.Trim() -and $_.Trim() -ne ')' })
    $roles = @(); $ids = @(); $byRole = @{}
    foreach ($l in $lines) {
        $m = [regex]::Match($l, "^\s*@\{ role = '(?<role>[a-z]+)'; name = '(?<name>[A-Za-z0-9._-]+)'; key = '(?<key>[A-Za-z0-9+/=]+)' \}\s*$")
        if (-not $m.Success) { $problems.Add("not a key entry: $l"); continue }
        $b = try { [Convert]::FromBase64String($m.Groups['key'].Value) } catch { $null }
        if (-not $b -or $b.Length -ne 42 -or $b[0] -ne 0x45 -or $b[1] -ne 0x64) { $problems.Add("$($m.Groups['role'].Value): not a minisign public key"); continue }
        $roles += $m.Groups['role'].Value
        $ids += [Convert]::ToHexString($b, 2, 8)
        $byRole[$m.Groups['role'].Value] = @{ Key = $m.Groups['key'].Value; Id = $ids[-1] }
    }
    $keysMd = Join-Path (Split-Path $PSScriptRoot) 'KEYS.md'
    $mdRoles = @()
    if (-not (Test-Path -LiteralPath $keysMd)) { $problems.Add('KEYS.md not found') }
    else {
        foreach ($l in (Get-Content -LiteralPath $keysMd)) {
            $m = [regex]::Match($l, '^\| `(?<role>release|backup|revoke)` \| `[^`]*` \| `(?<key>[^`]*)` \| `(?<id>[^`]*)` \|')
            if (-not $m.Success) { continue }
            $r = $m.Groups['role'].Value
            $mdRoles += $r
            if (-not $byRole.ContainsKey($r)) { continue }
            if ($m.Groups['key'].Value -cne $byRole[$r].Key) { $problems.Add("KEYS.md $r public key differs from the built-in $r key") }
            if ($m.Groups['id'].Value -cne $byRole[$r].Id) { $problems.Add("KEYS.md $r key id $($m.Groups['id'].Value) is not the built-in $r key id $($byRole[$r].Id)") }
        }
        if (($mdRoles -join ',') -cne 'release,backup,revoke') { $problems.Add("KEYS.md Keys table roles are '$($mdRoles -join ',')', expected 'release,backup,revoke'") }
    }
    if (($roles -join ',') -cne 'release,backup,revoke') { $problems.Add("built-in roles are '$($roles -join ',')', expected 'release,backup,revoke'") }
    if (@($ids | Sort-Object -Unique).Count -ne $ids.Count) { $problems.Add('built-in key ids are not distinct') }
    if ($problems.Count) {
        $failed++
        Write-Host 'FAIL built-in keys' -ForegroundColor Red
        foreach ($p in $problems) { Write-Host "     $p" }
    } else {
        Write-Host "PASS built-in keys ($($ids -join ', '))" -ForegroundColor Green
    }

    # --- cases -----------------------------------------------------------------------------------
    foreach ($dir in Get-ChildItem (Join-Path $PSScriptRoot 'fixtures') -Directory -Filter $Filter | Sort-Object Name) {
        $total++
        $name = $dir.Name
        $case = Get-Content (Join-Path $dir 'case.json') -Raw | ConvertFrom-Json
        if ($Verifier -and $case.trust -eq 'embedded') {
            $total--
            $skipped++
            Write-Host "SKIP $name (trust: embedded patches verify.ps1's source)" -ForegroundColor Yellow
            continue
        }
        $work = Join-Path $tmp "case-$name"
        $null = New-Item -ItemType Directory $work
        $problems = [Collections.Generic.List[string]]::new()
        try {
            $hasIndex = Test-Path (Join-Path $dir 'index.json')
            $hasRevoked = Test-Path (Join-Path $dir 'revoked.json')
            $index = Join-Path $work 'index.json'
            $revoked = Join-Path $work 'revoked.json'
            foreach ($f in @(if ($hasIndex) { 'index.json' }) + @(if ($hasRevoked) { 'revoked.json' })) {
                $text = (Get-Content (Join-Path $dir $f) -Raw).Replace('{{SHA256}}', $sha).Replace('{{SHA256_UPPER}}', $sha.ToUpperInvariant()).Replace('{{SIZE}}', "$($pkgBytes.Length)")
                [IO.File]::WriteAllText((Join-Path $work $f), $text)
            }
            if ($hasIndex) { Invoke-Minisign -S -s $keys[$case.signWith].Sec -m $index -t "fixture=$name" }
            if ($hasRevoked) {
                $rkey = if ($case.revokedSignWith) { $case.revokedSignWith } else { 'revoke' }
                Invoke-Minisign -S -s $keys[$rkey].Sec -m $revoked -t "fixture=$name"
            }

            foreach ($t in @(if ($case.tamper) { $index }) + @(if ($case.revokedTamper) { $revoked })) {
                $b = [IO.File]::ReadAllBytes($t)
                $at = [Text.Encoding]::UTF8.GetString($b).IndexOf('"schema"')
                $b[$at + 1] = [byte][char]'S'
                [IO.File]::WriteAllBytes($t, $b)
            }
            $mutSig = if ($hasIndex) { "$index.minisig" } else { "$revoked.minisig" }
            if ($case.sigMutate -eq 'malformed') {
                $lines = Get-Content $mutSig
                $lines[1] = 'RWQ this is not a signature!!'
                Set-Content $mutSig $lines
            }
            if ($case.sigMutate -eq 'delete') { Remove-Item -LiteralPath $mutSig }

            $vargs = @()
            if ($case.args -ne 'none') {
                if ($hasIndex) { $vargs += '-Index', $index }
                if ($hasRevoked) { $vargs += '-Revoked', $revoked }
            }
            if ($case.minisign -ne 'path') { $vargs += '-Minisign', $Minisign }
            if ($case.signature -eq 'explicit') {
                $sigFile = Join-Path $work 'index.sig'
                Move-Item -LiteralPath "$index.minisig" $sigFile
                $vargs += '-Signature', $sigFile
            }
            if ($case.revokedSignature -eq 'explicit') {
                $sigFile = Join-Path $work 'revoked.sig'
                Move-Item -LiteralPath "$revoked.minisig" $sigFile
                $vargs += '-RevokedSignature', $sigFile
            }
            if ($case.signature -eq 'orphan') { $vargs += '-Signature', (Join-Path $work 'index.json.minisig') }
            if ($case.revokedSignature -eq 'orphan') { $vargs += '-RevokedSignature', (Join-Path $work 'revoked.json.minisig') }
            $override = $case.trust -notin 'builtin', 'embedded'
            $tf = if ($case.trust -eq 'duplicate') { $dupTrustFile } else { $trustFile }
            if ($override) { $vargs += '-TrustedKeys', $tf }
            $script = $verify
            if ($case.trust -eq 'embedded') {
                # Hashtable entries in the $BuiltInKeys constant, replacing the whole block (up to the
                # first line that is ")"), whatever keys it holds.
                $entries = foreach ($role in 'release', 'backup', 'revoke') { "    @{ role = '$role'; name = 'fixture-$role'; key = '$($keys[$role].Pub)' }" }
                $filled = "`$BuiltInKeys = @(`n$($entries -join "`n")`n)"
                $src = Get-Content -LiteralPath $verify -Raw
                if ($src -notmatch $builtInBlockRx) { throw 'verify.ps1 has no $BuiltInKeys = @( ... ) block' }
                $script = Join-Path $work 'verify.ps1'
                [IO.File]::WriteAllText($script, [regex]::Replace($src, $builtInBlockRx, [Text.RegularExpressions.MatchEvaluator] { $filled }))
            }
            $state = Join-Path $work 'state' 'state.json'
            if ($null -ne $case.stateSerial -or $null -ne $case.stateRevokedSerial) {
                if ("$($case.stateSerial)" -ne 'missing') {
                    $st = [ordered]@{}
                    if ($null -ne $case.stateSerial) { $st.index_serial = $case.stateSerial }
                    if ($null -ne $case.stateRevokedSerial) { $st.revoked_serial = $case.stateRevokedSerial }
                    $null = New-Item -ItemType Directory (Split-Path $state)
                    Set-Content $state ($st | ConvertTo-Json)
                }
                $vargs += '-StateFile', $state
            }
            if ($case.package) {
                $pkg = Join-Path $work 'package.zip'
                $bytes = [byte[]]$pkgBytes.Clone()
                switch ($case.package.mutate) {
                    'byte' { $bytes[2000] = $bytes[2000] -bxor 0xFF }
                    'grow' { $bytes += [byte]0 }
                }
                [IO.File]::WriteAllBytes($pkg, $bytes)
                $vargs += '-Package', $pkg, '-Id', $case.package.id, '-Version', $case.package.version
            }

            $oldPath = $env:PATH
            if ($case.minisign -eq 'path') { $env:PATH = "$(Split-Path $Minisign)$([IO.Path]::PathSeparator)$env:PATH" }
            try {
                $out = if ($Verifier) { @(& $Verifier @vargs 2>&1 | ForEach-Object { "$_" }) }
                       else { @(& $pwsh -NoProfile -NonInteractive -File $script @vargs 2>&1 | ForEach-Object { "$_" }) }
            }
            finally { $env:PATH = $oldPath }
            $code = $LASTEXITCODE
            $wantCode = switch ($case.expect) { 'ok' { 0 } 'error' { 2 } default { 1 } }
            if ($out[0] -ne "outcome: $($case.expect)") { $problems.Add("first line '$($out[0])', expected 'outcome: $($case.expect)'") }
            if ($code -ne $wantCode) { $problems.Add("exit code $code, expected $wantCode") }
            if ($case.expect -ne 'error' -and -not ($out -like 'trust: *')) { $problems.Add('no trust line') }
            if ($override -and -not ($out -contains "trust: $tf (override)")) { $problems.Add('no override trust line') }
            if ($case.expect -notin 'bad-signature', 'unknown-key', 'error' -and -not ($out -like 'age: *')) { $problems.Add('no age line') }
            # A rejected signature must stop before anything is read from that file. Lines about the
            # other file (an index that passed before its revoked list was rejected) are fine.
            if ($case.expect -in 'bad-signature', 'unknown-key') {
                $rejected = if ($case.rejected) { $case.rejected } elseif ($hasIndex) { 'index' } else { 'revoked' }
                $past = if ($rejected -eq 'index') { '^(age: (?!revoked list )|signer: (?!.* for the revoked list$)|state: index_serial|package: )' }
                        else { '^(age: revoked list |signer: .* for the revoked list$|state: revoked_serial|revoked: )' }
                if ($out -cmatch $past) { $problems.Add("output past the rejected $rejected signature") }
            }
            foreach ($t in $case.expectText) {
                if (-not ($out | Where-Object { $_.Contains($t) })) { $problems.Add("output lacks '$t'") }
            }
            foreach ($rx in $case.expectMatch) {
                if (-not ($out -cmatch $rx)) { $problems.Add("no output line matches /$rx/") }
            }
            if ($null -ne $case.expectState) {
                $got = if (Test-Path $state) { (Get-Content $state -Raw | ConvertFrom-Json).index_serial }
                if ($got -ne $case.expectState) { $problems.Add("state file holds index_serial '$got', expected $($case.expectState)") }
            }
            if ($null -ne $case.expectRevokedState) {
                $got = if (Test-Path $state) { (Get-Content $state -Raw | ConvertFrom-Json).revoked_serial }
                if ($got -ne $case.expectRevokedState) { $problems.Add("state file holds revoked_serial '$got', expected $($case.expectRevokedState)") }
            }
        } catch {
            $problems.Add("runner failure: $($_.Exception.Message)")
        }
        if ($problems.Count) {
            $failed++
            Write-Host "FAIL $name" -ForegroundColor Red
            foreach ($p in $problems) { Write-Host "     $p" }
            foreach ($l in $out) { Write-Host "     | $l" -ForegroundColor DarkGray }
        } else {
            Write-Host "PASS $name ($($out[0]))" -ForegroundColor Green
        }
        $out = @()
    }
} finally {
    Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
}
Write-Host "$($total - $failed)/$total passed$(if ($skipped) { ", $skipped skipped" })"
if ($failed -or -not $total) { exit 1 }
exit 0
