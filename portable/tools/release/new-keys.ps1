#Requires -Version 7.5
<#
.SYNOPSIS
  Key ceremony: generates the catalog's release, backup and revoke minisign keypairs onto removable
  media and writes only their public keys to build/keys/public-keys.json.
.DESCRIPTION
  Run by the maintainer, in their own terminal, once. Before running it:
    - disconnect this PC from the network (unplug the cable, turn Wi-Fi off) and keep it off until
      the key media are unplugged again;
    - plug in the removable media: the release and backup keys must be on different volumes (for
      example "USB drive A" and "USB drive B"); the revoke key may share a volume with either;
    - create an empty folder for each key on that media.

  The script refuses (one line "refused: <reason>", exit 1, nothing written) when a folder is missing,
  is on a drive that isn't removable (internal disks, network shares), is inside a git working tree,
  when -ReleaseDir and -BackupDir are on the same volume, or when a .key/.pub it would write already
  exists. All checks run before minisign does.

  Then, for each role, minisign -G writes <role>.key and <role>.pub into that role's folder. minisign
  asks for each key's password twice on the console; every key is password-protected (no -W). Each
  secret key is checked to be encrypted (kdf "Sc"); the script never reads the password and never
  deletes a key file. Finally it writes build/keys/public-keys.json, [{role, name, key, id}] with id
  the key id as verify.ps1 prints it, and prints that file. Hand back only that file.

  Roles and names: release (release-2026), backup (backup-2026), revoke (revoke-2026).
  Record and procedures: tools/release/KEYS.md; rules: release-process.md "Keys (CAP-9)".
.EXAMPLE
  ./tools/release/new-keys.ps1 -ReleaseDir E:\nn-release -BackupDir F:\nn-backup -RevokeDir E:\nn-revoke
#>
param(
    [string] $ReleaseDir,
    [string] $BackupDir,
    [string] $RevokeDir,
    [string] $Minisign,
    # Tests only: the drive type every folder is treated as having (e.g. Removable), so fixtures can
    # live in a temp folder on the internal disk.
    [Parameter(DontShow)] [string] $DriveTypeOverride,
    # Tests only: comma-separated volume ids for release, backup and revoke, in that order, instead
    # of the path roots.
    [Parameter(DontShow)] [string] $VolumeOverride
)
$ErrorActionPreference = 'Stop'

$Roles = @(
    [ordered]@{ role = 'release'; name = 'release-2026' }
    [ordered]@{ role = 'backup'; name = 'backup-2026' }
    [ordered]@{ role = 'revoke'; name = 'revoke-2026' }
)
$OutFile = Join-Path (Split-Path (Split-Path $PSScriptRoot)) 'build' 'keys' 'public-keys.json'

class Refusal : Exception { Refusal([string] $message) : base($message) {} }
function Refuse([string] $message) { throw [Refusal]::new($message) }
function FullPath([string] $p) { $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($p) }

# Same as verify.ps1: bytes 2-9 of the decoded public key, hex in file order.
function KeyId([string] $b64) {
    try { $b = [Convert]::FromBase64String($b64.Trim()) } catch { return $null }
    if ($b.Length -ne 42 -or $b[0] -ne 0x45 -or $b[1] -ne 0x64) { return $null }
    [Convert]::ToHexString($b, 2, 8)
}

# The folder of the nearest enclosing git working tree (a .git folder or file), or $null.
function GitTreeOf([string] $dir) {
    $d = [IO.DirectoryInfo]::new($dir)
    while ($d) {
        if (Test-Path -LiteralPath (Join-Path $d.FullName '.git')) { return $d.FullName }
        $d = $d.Parent
    }
    $null
}

function DriveTypeOf([string] $dir) {
    if ($DriveTypeOverride) { return $DriveTypeOverride }
    $root = [IO.Path]::GetPathRoot($dir)
    try { "$([IO.DriveInfo]::new($root).DriveType)" } catch { 'Network' }
}

$writing = $false
try {
    $dirs = [ordered]@{ release = $ReleaseDir; backup = $BackupDir; revoke = $RevokeDir }
    foreach ($r in @($dirs.Keys)) {
        if (-not $dirs[$r]) { Refuse "-$((Get-Culture).TextInfo.ToTitleCase($r))Dir is required" }
    }
    $vols = @(if ($VolumeOverride) { $VolumeOverride -split ',' })
    if ($VolumeOverride) {
        if ($vols.Count -ne 3) { Refuse '-VolumeOverride needs three comma-separated volume ids' }
    }

    # --- checks: nothing is written before all of them pass ---------------------------------------
    $i = 0
    $volumes = @{}
    foreach ($r in @($dirs.Keys)) {
        $d = $dirs[$r]
        if (-not (Test-Path -LiteralPath $d -PathType Container)) { Refuse "$r dir not found: $d" }
        $d = (Get-Item -LiteralPath $d -Force).FullName.TrimEnd('\', '/')
        if ($d -notmatch '[\\/]') { $d += [IO.Path]::DirectorySeparatorChar }   # a drive root, e.g. E:
        $dirs[$r] = $d
        $tree = GitTreeOf $d
        if ($tree) { Refuse "$r dir $d is inside the git working tree $tree; keys never go into a repo" }
        $type = DriveTypeOf $d
        if ($type -ne 'Removable') { Refuse "$r dir $d is on a $type drive ($([IO.Path]::GetPathRoot($d))), not removable media; keys never go on an internal disk" }
        $volumes[$r] = if ($VolumeOverride) { $vols[$i].Trim() } else { [IO.Path]::GetPathRoot($d).ToUpperInvariant() }
        $i++
    }
    if ($volumes['release'] -eq $volumes['backup']) {
        Refuse "release dir $($dirs['release']) and backup dir $($dirs['backup']) are on the same volume ($($volumes['release'])); the backup key must be on separate media"
    }
    foreach ($r in @($dirs.Keys)) {
        foreach ($ext in 'key', 'pub') {
            $f = Join-Path $dirs[$r] "$r.$ext"
            if (Test-Path -LiteralPath $f) { Refuse "$f already exists; this script never overwrites or deletes a key file" }
        }
    }
    if ($Minisign) {
        if (-not (Test-Path -LiteralPath $Minisign -PathType Leaf)) { Refuse "minisign not found: $Minisign" }
        $exe = FullPath $Minisign
    } else {
        $cmd = Get-Command minisign -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        if (-not $cmd) { Refuse 'minisign not found on PATH (winget install jedisct1.minisign); or pass -Minisign' }
        $exe = $cmd.Source
    }
    if ([Net.NetworkInformation.NetworkInterface]::GetIsNetworkAvailable()) {
        Write-Host 'warning: a network connection looks up; release-process.md asks for networking off during the ceremony' -ForegroundColor Yellow
    }

    # --- generate ------------------------------------------------------------------------------------
    $writing = $true
    $out = [Collections.Generic.List[object]]::new()
    foreach ($k in $Roles) {
        $r = $k.role
        $sec = Join-Path $dirs[$r] "$r.key"
        $pub = Join-Path $dirs[$r] "$r.pub"
        Write-Host "generating the $r key ($($k.name)) in $($dirs[$r]); minisign asks for its password twice" -ForegroundColor Cyan
        & $exe -G -p $pub -s $sec | Out-Host
        if ($LASTEXITCODE -ne 0) {
            "failed: minisign could not generate the $r key (exit $LASTEXITCODE); keys already written stay where they are, move them aside before running again"
            exit 1
        }
        # Line 2 of the secret key file: base64 of signature algorithm "Ed", kdf algorithm, ...
        # An encrypted key has kdf "Sc" (scrypt); an unencrypted one has two zero bytes.
        $secLines = @(Get-Content -LiteralPath $sec -TotalCount 2)
        $kdf = try { [Text.Encoding]::ASCII.GetString([Convert]::FromBase64String($secLines[1].Trim()), 2, 2) } catch { '' }
        if ($kdf -cne 'Sc') {
            "failed: $sec is not password-protected (kdf is not Sc); do not use it, wipe the media and start again"
            exit 1
        }
        $pubLines = @(Get-Content -LiteralPath $pub -TotalCount 2)
        $key = if ($pubLines.Count -ge 2) { $pubLines[1].Trim() }
        $id = if ($key) { KeyId $key }
        if (-not $id) { "failed: $pub is not a minisign public key"; exit 1 }
        $out.Add([ordered]@{ role = $r; name = $k.name; key = $key; id = $id })
    }

    $null = New-Item -ItemType Directory -Force (Split-Path $OutFile)
    $json = ConvertTo-Json $out.ToArray() -Depth 4
    Set-Content -LiteralPath $OutFile -Value $json -Encoding utf8NoBOM
    $json
    "created: $([datetime]::UtcNow.ToString('yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture))"
    "public keys: $OutFile"
    'done: unplug the key media, then hand back only public-keys.json'
    exit 0
} catch [Refusal] {
    "refused: $($_.Exception.Message)"
    exit 1
} catch {
    if ($writing) { "failed: unexpected failure: $($_.Exception.Message); keys already written stay where they are" }
    else { "refused: unexpected failure: $($_.Exception.Message)" }
    exit 1
}
