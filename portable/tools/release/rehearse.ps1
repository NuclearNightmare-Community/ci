#Requires -Version 7.5
<#
.SYNOPSIS
  CAP-9 key rehearsal: signs throwaway catalog files with each real key through index.ps1 and checks
  that the committed verifier, with only its built-in keys, accepts and rejects them as it must.
.DESCRIPTION
  Run by the maintainer, in their own terminal, with the key media plugged in, once $BuiltInKeys in
  verify.ps1 holds the ceremony's public keys. minisign asks for a key's password each time that key
  signs (twice each: backup, release and revoke).

  Works only in a fresh temp folder: a minimal valid index.json and revoked.json, signed there with
  index.ps1 sign-index / sign-revoked (no -TrustedKeys, so verify.ps1 uses its built-in keys). Each
  accepted file is verified again with verify.ps1 and a state file in the same temp folder. The temp
  folder (files, signatures, state) is deleted at the end; nothing is written into the repo.

  Cases (expected outcome, and the role the verifier must name as the signer):
    index signed with backup         ok           (signer: backup key)
    index signed with release        ok           (signer: release key)
    revoked list signed with revoke  ok           (signer: revoke key)
    revoked list signed with release unknown-key  (signed by release key)
    revoked list signed with backup  unknown-key  (signed by backup key)
    index signed with revoke         unknown-key  (signed by revoke key)
  A wrong key file passed for a role therefore fails the case that names that role.

  Prints minisign's version, the verifier's commit, one "PASS <case>" or "FAIL <case>" line per case
  and finally "rehearsal: passed" (exit 0) or "rehearsal: failed" (exit 1). Record the output in
  tools/release/KEYS.md.
.EXAMPLE
  ./tools/release/rehearse.ps1 -ReleaseKey E:\nn-release\release.key -BackupKey F:\nn-backup\backup.key -RevokeKey E:\nn-revoke\revoke.key
#>
param(
    [string] $ReleaseKey,
    [string] $BackupKey,
    [string] $RevokeKey,
    [string] $Minisign
)
$ErrorActionPreference = 'Stop'
$indexTool = Join-Path $PSScriptRoot 'index.ps1'
$verify = Join-Path $PSScriptRoot 'verify.ps1'
$pwsh = (Get-Process -Id $PID).Path
function FullPath([string] $p) { $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($p) }

$keys = [ordered]@{ release = $ReleaseKey; backup = $BackupKey; revoke = $RevokeKey }
foreach ($r in @($keys.Keys)) {
    $param = "-$((Get-Culture).TextInfo.ToTitleCase($r))Key"
    if (-not $keys[$r]) { "refused: $param is required"; exit 1 }
    if (-not (Test-Path -LiteralPath $keys[$r] -PathType Leaf)) { "refused: $param not found: $($keys[$r])"; exit 1 }
    $keys[$r] = FullPath $keys[$r]
}
if ($Minisign) {
    if (-not (Test-Path -LiteralPath $Minisign -PathType Leaf)) { "refused: minisign not found: $Minisign"; exit 1 }
    $exe = FullPath $Minisign
} else {
    $cmd = Get-Command minisign -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $cmd) { 'refused: minisign not found on PATH (winget install jedisct1.minisign); or pass -Minisign'; exit 1 }
    $exe = $cmd.Source
}

$version = "$(& $exe -v 2>&1)".Trim()
$commit = "$(& git -C $PSScriptRoot rev-parse HEAD 2>$null)".Trim()
if (-not $commit) { $commit = 'unknown (not a git checkout)' }
elseif ("$(& git -C $PSScriptRoot status --porcelain -- verify.ps1 index.ps1 rehearse.ps1 2>$null)".Trim()) { $commit += ' (verify.ps1, index.ps1 or rehearse.ps1 modified)' }
"date: $([datetime]::UtcNow.ToString('yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture))"
"minisign: $version"
"verifier: $commit"

$cases = @(
    @{ name = 'index signed with backup'; cmd = 'sign-index'; key = 'backup'; expect = 'ok' }
    @{ name = 'index signed with release'; cmd = 'sign-index'; key = 'release'; expect = 'ok' }
    @{ name = 'revoked list signed with revoke'; cmd = 'sign-revoked'; key = 'revoke'; expect = 'ok' }
    @{ name = 'revoked list signed with release'; cmd = 'sign-revoked'; key = 'release'; expect = 'unknown-key' }
    @{ name = 'revoked list signed with backup'; cmd = 'sign-revoked'; key = 'backup'; expect = 'unknown-key' }
    @{ name = 'index signed with revoke'; cmd = 'sign-index'; key = 'revoke'; expect = 'unknown-key' }
)

$tmp = Join-Path ([IO.Path]::GetTempPath()) "nn-rehearse-$([guid]::NewGuid().ToString('N').Substring(0, 8))"
$null = New-Item -ItemType Directory $tmp
$failed = 0
try {
    $now = [datetime]::UtcNow.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [Globalization.CultureInfo]::InvariantCulture)
    $index = Join-Path $tmp 'index.json'
    $revoked = Join-Path $tmp 'revoked.json'
    $state = Join-Path $tmp 'state.json'
    Set-Content -LiteralPath $index -Encoding utf8NoBOM -Value (
        [ordered]@{ schema = 2; serial = 1; issued = $now; game_builds = @(); packages = @() } | ConvertTo-Json)
    Set-Content -LiteralPath $revoked -Encoding utf8NoBOM -Value (
        [ordered]@{ schema = 1; serial = 1; issued = $now; revoked = @() } | ConvertTo-Json)

    foreach ($c in $cases) {
        $problems = [Collections.Generic.List[string]]::new()
        # No -TrustedKeys: the built-in keys only. minisign's password prompt goes to the console
        # (stderr and the console are not captured).
        Write-Host "case: $($c.name)" -ForegroundColor Cyan
        Push-Location $tmp
        try {
            $out = @(& $pwsh -NoProfile -File $indexTool $c.cmd -Index $index -Revoked $revoked -SecretKey $keys[$c.key] -Minisign $exe |
                ForEach-Object { "$_" })
        } finally { Pop-Location }
        $code = $LASTEXITCODE
        $outcome = ($out | Where-Object { $_ -like 'outcome: *' } | Select-Object -First 1)
        $outcome = if ($outcome) { $outcome.Substring(9) } else { 'none' }
        if ($outcome -ne $c.expect) { $problems.Add("outcome $outcome, expected $($c.expect)") }
        if (-not ($out -like 'trust: built-in (*')) { $problems.Add('the verifier did not use its built-in keys') }
        if ($c.expect -eq 'ok') {
            if ($code -ne 0) { $problems.Add("index.ps1 exit code $code, expected 0") }
            $signer = if ($c.cmd -eq 'sign-index') { "^signer: $($c.key) key '.*'\s\([0-9A-F]{16}\)$" }
                      else { "^signer: $($c.key) key '.*'\s\([0-9A-F]{16}\) for the revoked list$" }
            if (-not ($out -cmatch $signer)) { $problems.Add("the verifier did not name the $($c.key) key as the signer") }
            # Verify the accepted file again, with this rehearsal's own state file.
            $vargs = if ($c.cmd -eq 'sign-index') { '-Index', $index } else { '-Revoked', $revoked }
            $vout = @(& $pwsh -NoProfile -NonInteractive -File $verify @vargs -StateFile $state -Minisign $exe 2>&1 | ForEach-Object { "$_" })
            if ($LASTEXITCODE -ne 0 -or $vout[0] -ne 'outcome: ok') { $problems.Add("verify.ps1 with a state file: $($vout[0])") }
        } else {
            if ($code -eq 0) { $problems.Add('index.ps1 accepted the signature') }
            if (-not ($out -cmatch "^message: .*signed by $($c.key) key '")) { $problems.Add("the verifier did not name the $($c.key) key as the signer") }
        }
        if ($problems.Count) {
            $failed++
            "FAIL $($c.name) ($outcome): $($problems -join '; ')"
            foreach ($l in $out) { "     | $l" }
        } else {
            "PASS $($c.name) ($outcome)"
        }
    }
} finally {
    Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
}
if ($failed) { 'rehearsal: failed'; exit 1 }
'rehearsal: passed'
exit 0
