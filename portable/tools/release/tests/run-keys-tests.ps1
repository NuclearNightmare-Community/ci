#Requires -Version 7.5
<#
.SYNOPSIS
  Tests the key ceremony (../new-keys.ps1) and the key rehearsal (../rehearse.ps1) with throwaway keys.
.DESCRIPTION
  Everything happens in a temp folder, deleted at the end (keys included):
    - a copy of tools/release (new-keys.ps1, rehearse.ps1, index.ps1, and verify.ps1 with throwaway
      unencrypted fixture keys in $BuiltInKeys), so nothing is written into the repo or its build/;
    - new-keys.ps1: every refusal (each missing parameter, missing dir, fixed drive, git working tree,
      release and backup on one volume, existing .key/.pub, -Minisign not found, minisign not on
      PATH, bad -VolumeOverride) with nothing written and minisign never
      started (a wrapper records each start); the happy path through a minisign wrapper that pipes a
      password (minisign reads the whole pipe, so one pipe can't serve three keys), checking the three
      encrypted keypairs and public-keys.json; and the refusal of an unencrypted key;
    - rehearse.ps1 with the fixture keys: six PASS and "rehearsal: passed"; then the release key passed
      as -BackupKey: FAIL for the backup case and "rehearsal: failed"; its temp folder is removed.
  Prints PASS/FAIL per step and exits 1 if any step failed.
.EXAMPLE
  pwsh -NoProfile -File tools/release/tests/run-keys-tests.ps1
#>
param([string] $Minisign)
$ErrorActionPreference = 'Stop'
$src = Split-Path $PSScriptRoot
$pwsh = (Get-Process -Id $PID).Path
if (-not $Minisign) {
    $cmd = Get-Command minisign -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $cmd) { throw 'minisign not found on PATH (winget install jedisct1.minisign); or pass -Minisign' }
    $Minisign = $cmd.Source
}

$tmp = Join-Path ([IO.Path]::GetTempPath()) "nn-keys-tests-$([guid]::NewGuid().ToString('N').Substring(0, 8))"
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
# Runs a script in a child pwsh; sets $script:last (output lines) and $script:code.
function Run([string] $script, [object[]] $argv) {
    $script:last = @(& $pwsh -NoProfile -NonInteractive -File $script @argv 2>&1 | ForEach-Object { "$_" })
    $script:code = $LASTEXITCODE
}
function Invoke-Minisign {
    $out = & $Minisign @args 2>&1
    if ($LASTEXITCODE -ne 0) { throw "minisign $($args -join ' ') failed: $out" }
}
function KeyId([string] $b64) { [Convert]::ToHexString([Convert]::FromBase64String($b64), 2, 8) }
# The files under $dir, as one comparable string.
function Files([string] $dir) { (@(Get-ChildItem -LiteralPath $dir -Recurse -File -Force | ForEach-Object FullName | Sort-Object)) -join '|' }

try {
    # --- a copy of tools/release with fixture keys built into verify.ps1 --------------------------
    $tools = Join-Path $tmp 'repo' 'tools' 'release'
    $null = New-Item -ItemType Directory $tools
    foreach ($f in 'new-keys.ps1', 'rehearse.ps1', 'index.ps1', 'modid.ps1') { Copy-Item -LiteralPath (Join-Path $src $f) $tools }
    $keyDir = Join-Path $tmp 'fixture-keys'
    $null = New-Item -ItemType Directory $keyDir
    $keys = @{}
    foreach ($role in 'release', 'backup', 'revoke') {
        $pub = Join-Path $keyDir "$role.pub"
        $sec = Join-Path $keyDir "$role.key"
        Invoke-Minisign -G -W -p $pub -s $sec
        $keys[$role] = @{ Pub = (Get-Content $pub)[1].Trim(); Sec = $sec }
    }
    $entries = foreach ($role in 'release', 'backup', 'revoke') { "    @{ role = '$role'; name = 'fixture-$role'; key = '$($keys[$role].Pub)' }" }
    $vsrc = Get-Content -LiteralPath (Join-Path $src 'verify.ps1') -Raw
    $blockRx = '(?ms)^\$BuiltInKeys = @\(.*?^\)\r?$'
    if ($vsrc -notmatch $blockRx) { throw 'verify.ps1 has no $BuiltInKeys = @( ... ) block' }
    $filled = "`$BuiltInKeys = @(`n$($entries -join "`n")`n)"
    [IO.File]::WriteAllText((Join-Path $tools 'verify.ps1'), [regex]::Replace($vsrc, $blockRx, [Text.RegularExpressions.MatchEvaluator] { $filled }))
    $newKeys = Join-Path $tools 'new-keys.ps1'
    $rehearse = Join-Path $tools 'rehearse.ps1'
    $publicKeys = Join-Path $tmp 'repo' 'build' 'keys' 'public-keys.json'

    # minisign wrappers: one records each start and fails (no minisign may run on a refusal), one
    # pipes a password for -G, one generates unencrypted keys.
    $marker = Join-Path $tmp 'minisign-started.txt'
    $msRecord = Join-Path $tmp 'ms-record.cmd'
    Set-Content -LiteralPath $msRecord -Value "@echo started>>`"$marker`"`r`n@exit /b 9" -Encoding ascii
    $msPassword = Join-Path $tmp 'ms-password.cmd'
    Set-Content -LiteralPath $msPassword -Value "@(echo fixture-password& echo fixture-password)| `"$Minisign`" %*" -Encoding ascii
    $msNoPassword = Join-Path $tmp 'ms-nopassword.cmd'
    Set-Content -LiteralPath $msNoPassword -Value "@`"$Minisign`" %* -W" -Encoding ascii

    # Fresh empty dirs a, b, c under $tmp\<name>.
    function New-Dirs([string] $name) {
        $base = Join-Path $tmp $name
        foreach ($d in 'a', 'b', 'c') { $null = New-Item -ItemType Directory (Join-Path $base $d) }
        @{ Base = $base; A = (Join-Path $base 'a'); B = (Join-Path $base 'b'); C = (Join-Path $base 'c') }
    }
    # A refusal: one "refused: " line containing $text, exit 1, no file added under $base, no
    # public-keys.json, and minisign never started.
    function Expect-Refusal($problems, [string] $text, [string] $base, [string] $before) {
        if ($script:code -ne 1) { $problems.Add("exit code $($script:code), expected 1") }
        if ($script:last.Count -ne 1 -or $script:last[0] -notlike 'refused: *') { $problems.Add('output is not one "refused: " line') }
        if ($text -and -not ($script:last[0].Contains($text))) { $problems.Add("refusal lacks '$text'") }
        if ($base) {
            if ((Files $base) -ne $before) { $problems.Add('files were written') }
        }
        if (Test-Path -LiteralPath $publicKeys) { $problems.Add('public-keys.json was written') }
        if (Test-Path -LiteralPath $marker) { $problems.Add('minisign was started') }
    }
    $removable = '-DriveTypeOverride', 'Removable'

    # --- new-keys.ps1 refusals ---------------------------------------------------------------------
    Step 'new-keys refuses a missing -ReleaseDir' {
        param($p)
        $d = New-Dirs 'missing-param'
        Run $newKeys (@('-BackupDir', $d.B, '-RevokeDir', $d.C, '-Minisign', $msRecord) + $removable)
        Expect-Refusal $p '-ReleaseDir is required' $d.Base ''
    }
    Step 'new-keys refuses a missing -BackupDir' {
        param($p)
        $d = New-Dirs 'missing-backup'
        Run $newKeys (@('-ReleaseDir', $d.A, '-RevokeDir', $d.C, '-Minisign', $msRecord) + $removable)
        Expect-Refusal $p '-BackupDir is required' $d.Base ''
    }
    Step 'new-keys refuses a missing -RevokeDir' {
        param($p)
        $d = New-Dirs 'missing-revoke'
        Run $newKeys (@('-ReleaseDir', $d.A, '-BackupDir', $d.B, '-Minisign', $msRecord) + $removable)
        Expect-Refusal $p '-RevokeDir is required' $d.Base ''
    }
    Step 'new-keys refuses a -Minisign path that does not exist' {
        param($p)
        $d = New-Dirs 'minisign-missing'
        Run $newKeys (@('-ReleaseDir', $d.A, '-BackupDir', $d.B, '-RevokeDir', $d.C, '-Minisign', (Join-Path $tmp 'no-minisign'), '-VolumeOverride', 'A,B,A') + $removable)
        Expect-Refusal $p 'minisign not found:' $d.Base ''
    }
    Step 'new-keys refuses when minisign is not on PATH' {
        param($p)
        $d = New-Dirs 'minisign-not-on-path'
        $oldPath = $env:PATH
        $env:PATH = $d.Base   # a folder with no minisign in it
        try { Run $newKeys (@('-ReleaseDir', $d.A, '-BackupDir', $d.B, '-RevokeDir', $d.C, '-VolumeOverride', 'A,B,A') + $removable) }
        finally { $env:PATH = $oldPath }
        Expect-Refusal $p 'minisign not found on PATH' $d.Base ''
    }
    Step 'new-keys refuses a -VolumeOverride without three ids' {
        param($p)
        $d = New-Dirs 'volume-override-count'
        Run $newKeys (@('-ReleaseDir', $d.A, '-BackupDir', $d.B, '-RevokeDir', $d.C, '-Minisign', $msRecord, '-VolumeOverride', 'A,B') + $removable)
        Expect-Refusal $p '-VolumeOverride needs three' $d.Base ''
    }
    Step 'new-keys refuses a dir that does not exist' {
        param($p)
        $d = New-Dirs 'missing-dir'
        Run $newKeys (@('-ReleaseDir', $d.A, '-BackupDir', (Join-Path $d.Base 'nope'), '-RevokeDir', $d.C, '-Minisign', $msRecord) + $removable)
        Expect-Refusal $p 'backup dir not found' $d.Base ''
    }
    Step 'new-keys refuses a dir on a fixed drive' {
        param($p)
        $d = New-Dirs 'fixed'
        $type = "$([IO.DriveInfo]::new([IO.Path]::GetPathRoot($tmp)).DriveType)"
        if ($type -ne 'Fixed') { $p.Add("temp folder is on a $type drive; this step needs a fixed drive") }
        Run $newKeys @('-ReleaseDir', $d.A, '-BackupDir', $d.B, '-RevokeDir', $d.C, '-Minisign', $msRecord, '-VolumeOverride', 'A,B,C')
        Expect-Refusal $p 'is on a Fixed drive' $d.Base ''
    }
    Step 'new-keys refuses a dir inside a git working tree' {
        param($p)
        $d = New-Dirs 'git'
        $null = & git -C $d.Base init -q 2>&1
        if ($LASTEXITCODE -ne 0) { $p.Add('git init failed') }
        $before = Files $d.Base
        Run $newKeys (@('-ReleaseDir', $d.A, '-BackupDir', $d.B, '-RevokeDir', $d.C, '-Minisign', $msRecord, '-VolumeOverride', 'A,B,C') + $removable)
        Expect-Refusal $p 'inside the git working tree' $d.Base $before
    }
    Step 'new-keys refuses a dir inside a git worktree (.git file)' {
        param($p)
        $d = New-Dirs 'gitfile'
        Set-Content -LiteralPath (Join-Path $d.Base '.git') -Value 'gitdir: elsewhere'
        $before = Files $d.Base
        Run $newKeys (@('-ReleaseDir', $d.A, '-BackupDir', $d.B, '-RevokeDir', $d.C, '-Minisign', $msRecord, '-VolumeOverride', 'A,B,C') + $removable)
        Expect-Refusal $p 'inside the git working tree' $d.Base $before
    }
    Step 'new-keys refuses release and backup on the same volume' {
        param($p)
        $d = New-Dirs 'same-volume'
        Run $newKeys (@('-ReleaseDir', $d.A, '-BackupDir', $d.B, '-RevokeDir', $d.C, '-Minisign', $msRecord) + $removable)
        Expect-Refusal $p 'are on the same volume' $d.Base ''
    }
    Step 'new-keys refuses release and backup on the same volume (override ids)' {
        param($p)
        $d = New-Dirs 'same-volume-2'
        Run $newKeys (@('-ReleaseDir', $d.A, '-BackupDir', $d.B, '-RevokeDir', $d.C, '-Minisign', $msRecord, '-VolumeOverride', 'A,A,B') + $removable)
        Expect-Refusal $p 'are on the same volume' $d.Base ''
    }
    foreach ($existing in 'a/release.pub', 'b/backup.key', 'c/revoke.key') {
        Step "new-keys refuses an existing $existing" {
            param($p)
            $d = New-Dirs "exists-$($existing -replace '\W', '-')"
            Set-Content -LiteralPath (Join-Path $d.Base $existing) -Value 'not a key'
            $before = Files $d.Base
            Run $newKeys (@('-ReleaseDir', $d.A, '-BackupDir', $d.B, '-RevokeDir', $d.C, '-Minisign', $msRecord, '-VolumeOverride', 'A,B,A') + $removable)
            Expect-Refusal $p 'already exists' $d.Base $before
            if ((Get-Content -LiteralPath (Join-Path $d.Base $existing) -Raw).Trim() -ne 'not a key') { $p.Add("$existing was changed") }
        }
    }

    # --- new-keys.ps1 happy path and unencrypted key -----------------------------------------------
    Step 'new-keys writes three encrypted keypairs and public-keys.json' {
        param($p)
        $d = New-Dirs 'ceremony'
        Run $newKeys (@('-ReleaseDir', $d.A, '-BackupDir', $d.B, '-RevokeDir', $d.C, '-Minisign', $msPassword, '-VolumeOverride', 'A,B,A') + $removable)
        if ($script:code -ne 0) { $p.Add("exit code $($script:code), expected 0") }
        $want = @(@{ role = 'release'; name = 'release-2026'; dir = $d.A }, @{ role = 'backup'; name = 'backup-2026'; dir = $d.B },
                  @{ role = 'revoke'; name = 'revoke-2026'; dir = $d.C })
        if (-not (Test-Path -LiteralPath $publicKeys)) { $p.Add('public-keys.json not written'); return }
        $pk = @(Get-Content -LiteralPath $publicKeys -Raw | ConvertFrom-Json)
        if ($pk.Count -ne 3) { $p.Add("public-keys.json has $($pk.Count) entries, expected 3") }
        $ids = @{}
        for ($i = 0; $i -lt 3; $i++) {
            $w = $want[$i]; $e = $pk[$i]
            $sec = Join-Path $w.dir "$($w.role).key"
            $pub = Join-Path $w.dir "$($w.role).pub"
            if (-not (Test-Path $sec) -or -not (Test-Path $pub)) { $p.Add("$($w.role) keypair missing"); continue }
            $kdf = [Text.Encoding]::ASCII.GetString([Convert]::FromBase64String((Get-Content $sec)[1].Trim()), 2, 2)
            if ($kdf -cne 'Sc') { $p.Add("$($w.role).key is not encrypted") }
            $pubKey = (Get-Content $pub)[1].Trim()
            if ($e.role -cne $w.role -or $e.name -cne $w.name) { $p.Add("entry $i is $($e.role)/$($e.name), expected $($w.role)/$($w.name)") }
            if ($e.key -cne $pubKey) { $p.Add("entry $i key differs from $($w.role).pub") }
            if ($e.id -cne (KeyId $pubKey)) { $p.Add("entry $i id $($e.id) is not the key id $(KeyId $pubKey)") }
            if (@($e.PSObject.Properties.Name) -join ',' -cne 'role,name,key,id') { $p.Add("entry $i fields: $(@($e.PSObject.Properties.Name) -join ',')") }
            $ids[$e.id] = 1
        }
        if ($ids.Count -ne 3) { $p.Add('key ids are not distinct') }
        if (-not ($script:last | Where-Object { $_.Contains('"role": "revoke"') })) { $p.Add('public-keys.json not printed') }
        if (Get-ChildItem -LiteralPath $d.Base -Recurse -File | Where-Object { $_.Name -notmatch '^(release|backup|revoke)\.(key|pub)$' }) { $p.Add('unexpected files in the key dirs') }
        # The written key signs with the test password (piped by cmd, as at generation).
        $msg = Join-Path $tmp 'ceremony-msg.txt'
        Set-Content $msg 'x'
        $msSign = Join-Path $tmp 'ms-sign.cmd'
        Set-Content -LiteralPath $msSign -Value "@(echo fixture-password)| `"$Minisign`" %*" -Encoding ascii
        $null = & $msSign -S -s (Join-Path $d.A 'release.key') -m $msg 2>&1
        if ($LASTEXITCODE -ne 0) { $p.Add('the generated release key cannot sign with its password') }
        Remove-Item -LiteralPath $publicKeys
    }
    Step 'new-keys rejects a key that is not password-protected' {
        param($p)
        $d = New-Dirs 'unencrypted'
        Run $newKeys (@('-ReleaseDir', $d.A, '-BackupDir', $d.B, '-RevokeDir', $d.C, '-Minisign', $msNoPassword, '-VolumeOverride', 'A,B,A') + $removable)
        if ($script:code -ne 1) { $p.Add("exit code $($script:code), expected 1") }
        if (-not ($script:last -like 'failed: *release.key is not password-protected*')) { $p.Add('no "not password-protected" failure') }
        if (Test-Path -LiteralPath $publicKeys) { $p.Add('public-keys.json was written') }
        if (-not (Test-Path (Join-Path $d.A 'release.key'))) { $p.Add('the generated key file was deleted') }
        if (Test-Path (Join-Path $d.B 'backup.key')) { $p.Add('went on after the unencrypted key') }
    }

    # --- rehearse.ps1 --------------------------------------------------------------------------------
    $rehearseDirs = { (@(Get-ChildItem -LiteralPath ([IO.Path]::GetTempPath()) -Directory -Filter 'nn-rehearse-*' | ForEach-Object FullName | Sort-Object)) -join '|' }
    Step 'rehearse passes with the built-in keys' {
        param($p)
        $before = & $rehearseDirs
        $toolsBefore = Files (Join-Path $tmp 'repo')
        Run $rehearse @('-ReleaseKey', $keys.release.Sec, '-BackupKey', $keys.backup.Sec, '-RevokeKey', $keys.revoke.Sec, '-Minisign', $Minisign)
        if ($script:code -ne 0) { $p.Add("exit code $($script:code), expected 0") }
        $pass = @($script:last | Where-Object { $_ -like 'PASS *' })
        if ($pass.Count -ne 6) { $p.Add("$($pass.Count) PASS lines, expected 6") }
        foreach ($c in 'index signed with backup (ok)', 'index signed with release (ok)', 'revoked list signed with revoke (ok)',
                       'revoked list signed with release (unknown-key)', 'revoked list signed with backup (unknown-key)',
                       'index signed with revoke (unknown-key)') {
            if (-not ($script:last -contains "PASS $c")) { $p.Add("no 'PASS $c'") }
        }
        if ($script:last[-1] -ne 'rehearsal: passed') { $p.Add("last line '$($script:last[-1])'") }
        foreach ($h in 'date: ', 'minisign: ', 'verifier: ') { if (-not ($script:last -like "$h*")) { $p.Add("no '$h' line") } }
        if ((& $rehearseDirs) -ne $before) { $p.Add('a rehearsal temp folder was left behind') }
        if ((Files (Join-Path $tmp 'repo')) -ne $toolsBefore) { $p.Add('files were written next to the scripts') }
    }
    Step 'rehearse fails when a wrong key is passed' {
        param($p)
        Run $rehearse @('-ReleaseKey', $keys.release.Sec, '-BackupKey', $keys.release.Sec, '-RevokeKey', $keys.revoke.Sec, '-Minisign', $Minisign)
        if ($script:code -ne 1) { $p.Add("exit code $($script:code), expected 1") }
        if (-not ($script:last -like 'FAIL index signed with backup*')) { $p.Add("no 'FAIL index signed with backup'") }
        if (-not ($script:last -like 'FAIL revoked list signed with backup*')) { $p.Add("no 'FAIL revoked list signed with backup'") }
        if (-not ($script:last -contains 'PASS index signed with release (ok)')) { $p.Add('the release case did not pass') }
        if ($script:last[-1] -ne 'rehearsal: failed') { $p.Add("last line '$($script:last[-1])'") }
    }
    Step 'rehearse fails when the verifier has no built-in keys' {
        param($p)
        $empty = Join-Path $tmp 'empty-tools'
        $null = New-Item -ItemType Directory $empty
        foreach ($f in 'rehearse.ps1', 'index.ps1', 'modid.ps1') { Copy-Item -LiteralPath (Join-Path $tools $f) $empty }
        [IO.File]::WriteAllText((Join-Path $empty 'verify.ps1'), [regex]::Replace($vsrc, $blockRx, [Text.RegularExpressions.MatchEvaluator] { "`$BuiltInKeys = @(`n)" }))
        Run (Join-Path $empty 'rehearse.ps1') @('-ReleaseKey', $keys.release.Sec, '-BackupKey', $keys.backup.Sec, '-RevokeKey', $keys.revoke.Sec, '-Minisign', $Minisign)
        if ($script:code -ne 1) { $p.Add("exit code $($script:code), expected 1") }
        if (-not ($script:last -like 'FAIL index signed with backup (unknown-key)*')) { $p.Add("no 'FAIL index signed with backup (unknown-key)'") }
        if ($script:last[-1] -ne 'rehearsal: failed') { $p.Add("last line '$($script:last[-1])'") }
    }
    Step 'rehearse refuses a missing key file' {
        param($p)
        Run $rehearse @('-ReleaseKey', (Join-Path $tmp 'nope.key'), '-BackupKey', $keys.backup.Sec, '-RevokeKey', $keys.revoke.Sec)
        if ($script:code -ne 1 -or $script:last[0] -notlike 'refused: -ReleaseKey not found*') { $p.Add('no refusal for the missing key') }
    }
} finally {
    Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
}
Write-Host "$($script:total - $script:failed)/$($script:total) passed"
if ($script:failed -or -not $script:total) { exit 1 }
exit 0
