#Requires -Version 7.5
<#
.SYNOPSIS
  Edits and signs the mod catalog's index.json and revoked.json.
.DESCRIPTION
  Commands:
    add -Entry <file>
        Adds one package version to the index. The entry is a package object as in index.json whose
        versions array holds exactly one version (what release.ps1 prints). A missing index is created
        (serial 0). Ids go through the id normalizer and are stored normalized; an id differing only in
        case (or in the github.com/ form) is the same package. The repo must own the id (mod-ids.md,
        "Ownership"): owner = namespace and name = mod part; a kind installer's mod part is
        <repo name>-installer and its repo must be that of a kind base package already in the index (add
        the base first). A new kind mod whose name equals another package's name in any case is refused.
        A displayName must be 1-64 characters without control characters or edge spaces. A kind mod
        version's scope must be one of client, host, host-plus, both (modid.ps1 $ModScopes). A kind mod
        entry needs a description (1-280 characters of plain text) and categories (1-3 distinct ids from
        modid.ps1 $ModCategories); another kind's are checked when present. A version's optional screenshots
        must be 0-6 objects {url, caption, sha256, size, width, height} within modid.ps1's bounds
        (Test-ModScreenshots), each url a release asset of the repo tagged v<version> ending .png, .jpg or
        .jpeg; they are stored on the version as given. A version's optional icon must be an object {url, sha256,
        size} within modid.ps1's bounds (Test-ModIcon), its url a release asset of the repo tagged v<version>
        ending .png; it is stored on the version as given. A new id is appended as a
        package; for a known id, kind, publisher and repo must equal the stored ones (the verifier compares
        url repos exactly), name/displayName/description/categories/license/nexus_url are taken from the
        entry (a displayName, description or categories the entry lacks is removed), and the version is
        inserted newest first by semver precedence. A version already listed is refused. The version's game
        {version, build} is added to game_builds if missing. The index is written as schema 2 (a schema-1
        index is upgraded; a newer one is refused), so every kind mod package in it must end up with a valid
        description and categories, or the add is refused naming the package. Does not change serial: run bump.
    bump
        Sets the index's serial to the previous one + 1 and issued to now.
    revoke <id> <version> -Reason <text> -Action disable|block [-Sha256 <hex>]
        Adds (or updates, same id+version+sha256) an entry in revoked.json, then serial + 1 and
        issued = now. The id is normalized (stored lowercase, compared through the normalizer).
        The SHA-256 comes from the index entry unless -Sha256 is given. A missing
        revoked.json is created (serial 0).
    sign-index -SecretKey <key>  /  sign-revoked -SecretKey <key>
        minisign -S with trusted comment "serial=<n>", then verify.ps1 on the file (-TrustedKeys and
        -Minisign passed through). The signature is written to <file>.minisig.new and replaces
        <file>.minisig only when the verifier says ok; otherwise the previous signature is kept.

  -Index defaults to index.json and -Revoked to revoked.json in the current folder. Files are written
  UTF-8 without BOM. Times are UTC yyyy-MM-ddTHH:mm:ssZ. Exit 0 on success, 1 on any refusal, with a
  one-line reason ("refused: ..."). Rules: _bmad-output/specs/spec-distribution-v0/index-format.md
  and release-process.md.
.EXAMPLE
  ./tools/release/index.ps1 add -Entry waypoints-0.2.0.entry.json
.EXAMPLE
  ./tools/release/index.ps1 bump; ./tools/release/index.ps1 sign-index -SecretKey E:\release.key
.EXAMPLE
  ./tools/release/index.ps1 revoke nuclearnightmare-community.waypoints 0.1.0 -Reason "crash on map load" -Action disable
  ./tools/release/index.ps1 sign-revoked -SecretKey revoke.key
#>
param(
    [Parameter(Position = 0)] [string] $Command,
    [Parameter(Position = 1)] [string] $Id,
    [Parameter(Position = 2)] [string] $Version,
    [string] $Index = 'index.json',
    [string] $Revoked = 'revoked.json',
    [string] $Entry,
    [string] $Reason,
    [string] $Action,
    [string] $Sha256,
    [string] $SecretKey,
    [string] $TrustedKeys,
    [string] $Minisign
)
$ErrorActionPreference = 'Stop'

# Same rules as verify.ps1 (keep them in step). Ids: modid.ps1 (mod-ids.md).
. (Join-Path $PSScriptRoot 'modid.ps1')
$Kinds = 'base', 'installer', 'mod'
$Actions = 'disable', 'block'
$UrlRx = '^https://github\.com/([A-Za-z0-9-]+/[A-Za-z0-9._-]+)/releases/download/([^/?#]+)/([A-Za-z0-9._+-]+)\z'
$RepoRx = '^[A-Za-z0-9-]+/(?!\.\.?\z)[A-Za-z0-9._-]+\z'
$SemverRx = '^(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)(-[0-9A-Za-z.-]+)?(\+[0-9A-Za-z.-]+)?\z'
$ShaRx = '^[0-9a-fA-F]{64}\z'
# The index schema this tool writes (verify.ps1 $SupportedIndexSchema). 2: kind mod packages carry description and
# categories.
$IndexSchema = 2

class Refusal : Exception { Refusal([string] $message) : base($message) {} }
function Refuse([string] $message) { throw [Refusal]::new($message) }

function FullPath([string] $p) { $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($p) }
function Has($obj, [string] $name) { $obj -is [Management.Automation.PSCustomObject] -and $obj.PSObject.Properties.Name -ccontains $name }
function IsInt($v) { $v -is [int] -or $v -is [long] }
function SameText([string] $a, [string] $b) { [string]::Equals($a, $b, [StringComparison]::OrdinalIgnoreCase) }
# The normalized id of a stored package, or $null.
function IdOf($pkg) { if (Has $pkg 'id') { (ConvertTo-ModId $pkg.id).Id } }
function Now { [datetime]::UtcNow.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [Globalization.CultureInfo]::InvariantCulture) }
# Sets a property in place (keeping the field order) or appends it.
function Set-Field($obj, [string] $name, $value) {
    $prop = $obj.PSObject.Properties | Where-Object Name -ceq $name | Select-Object -First 1
    if ($prop) { $prop.Value = $value } else { $obj | Add-Member -NotePropertyName $name -NotePropertyValue $value }
}

function Read-Json([string] $path, [string] $what) {
    try { $o = Get-Content -LiteralPath $path -Raw -Encoding utf8 | ConvertFrom-Json -DateKind String -Depth 64 -NoEnumerate }
    catch { Refuse "$what is not valid JSON: $path" }
    if ($o -isnot [Management.Automation.PSCustomObject]) { Refuse "$what is not a JSON object: $path" }
    $o
}
function Write-Json([string] $path, $obj) {
    Set-Content -LiteralPath $path -Value ($obj | ConvertTo-Json -Depth 64) -Encoding utf8NoBOM
}

# Semver 2.0 precedence: <0, 0, >0. Build metadata is ignored.
function Compare-Semver([string] $a, [string] $b) {
    $ma = [regex]::Match($a, $SemverRx); $mb = [regex]::Match($b, $SemverRx)
    for ($g = 1; $g -le 3; $g++) {
        $c = [Numerics.BigInteger]::Parse($ma.Groups[$g].Value).CompareTo([Numerics.BigInteger]::Parse($mb.Groups[$g].Value))
        if ($c) { return $c }
    }
    $pa = $ma.Groups[4].Value; $pb = $mb.Groups[4].Value
    if (-not $pa -and -not $pb) { return 0 }
    if (-not $pa) { return 1 }      # a release ranks above its pre-releases
    if (-not $pb) { return -1 }
    $xa = $pa.Substring(1).Split('.'); $xb = $pb.Substring(1).Split('.')
    for ($k = 0; $k -lt [math]::Min($xa.Count, $xb.Count); $k++) {
        $na = $xa[$k] -match '^\d+$'; $nb = $xb[$k] -match '^\d+$'
        if ($na -and $nb) { $c = [Numerics.BigInteger]::Parse($xa[$k]).CompareTo([Numerics.BigInteger]::Parse($xb[$k])) }
        elseif ($na) { $c = -1 }
        elseif ($nb) { $c = 1 }
        else { $c = [string]::CompareOrdinal($xa[$k], $xb[$k]) }
        if ($c) { return [math]::Sign($c) }
    }
    [math]::Sign($xa.Count - $xb.Count)
}

function Resolve-Minisign {
    if ($Minisign) {
        if (-not (Test-Path -LiteralPath $Minisign -PathType Leaf)) { Refuse "minisign not found: $Minisign" }
        return FullPath $Minisign
    }
    $cmd = Get-Command minisign -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $cmd) { Refuse 'minisign not found on PATH; pass -Minisign' }
    $cmd.Source
}

# Signs $file and runs verify.ps1 on it; on anything but "ok" removes the new signature.
function Invoke-Sign([string] $file, [string] $verifyParam, [string] $what) {
    if (-not $SecretKey) { Refuse '-SecretKey is required' }
    if (-not (Test-Path -LiteralPath $SecretKey -PathType Leaf)) { Refuse "secret key not found: $SecretKey" }
    if (-not (Test-Path -LiteralPath $file -PathType Leaf)) { Refuse "$what not found: $file" }
    $file = FullPath $file
    $doc = Read-Json $file $what
    if (-not (Has $doc 'serial') -or -not (IsInt $doc.serial) -or $doc.serial -lt 0) { Refuse "$what has no non-negative integer serial: $file" }
    $exe = Resolve-Minisign
    # Sign to a temporary file; it replaces <file>.minisig only once the verifier accepts it.
    $sig = "$file.minisig"
    $new = "$sig.new"
    & $exe -S -s (FullPath $SecretKey) -m $file -x $new -t "serial=$($doc.serial)"
    if ($LASTEXITCODE -ne 0) {
        Remove-Item -LiteralPath $new -Force -ErrorAction SilentlyContinue
        Refuse "minisign failed to sign $file (exit $LASTEXITCODE); kept the previous signature"
    }
    $sigParam = if ($verifyParam -eq '-Index') { '-Signature' } else { '-RevokedSignature' }
    $vargs = @($verifyParam, $file, $sigParam, $new, '-Minisign', $exe)
    if ($TrustedKeys) { $vargs += '-TrustedKeys', (FullPath $TrustedKeys) }
    $pwsh = (Get-Process -Id $PID).Path
    $out = @(& $pwsh -NoProfile -NonInteractive -File (Join-Path $PSScriptRoot 'verify.ps1') @vargs 2>&1 | ForEach-Object { "$_" })
    $code = $LASTEXITCODE
    $out
    if ($code -ne 0 -or $out[0] -ne 'outcome: ok') {
        Remove-Item -LiteralPath $new -Force -ErrorAction SilentlyContinue
        Refuse "the verifier did not accept the signed $what ($($out[0])); kept the previous signature"
    }
    Move-Item -LiteralPath $new -Destination $sig -Force
    "signed: $file (serial $($doc.serial)) -> $sig"
}

function Get-Index([string] $path) {
    $ix = Read-Json $path 'index'
    if (-not (Has $ix 'packages') -or $ix.packages -isnot [array]) { Refuse "index has no packages array: $path" }
    $ix
}

function Get-Revoked([string] $path) {
    $rv = Read-Json $path 'revoked list'
    if (-not (Has $rv 'serial') -or -not (IsInt $rv.serial) -or $rv.serial -lt 0) { Refuse "revoked list has no non-negative integer serial: $path" }
    if (-not (Has $rv 'revoked') -or $rv.revoked -isnot [array]) { Refuse "revoked list has no revoked array: $path" }
    $rv
}

try {
    switch -CaseSensitive ($Command) {
        'add' {
            if (-not $Entry) { Refuse 'add needs -Entry <file>' }
            if (-not (Test-Path -LiteralPath $Entry -PathType Leaf)) { Refuse "entry file not found: $Entry" }
            $e = Read-Json (FullPath $Entry) 'entry'

            # --- check the entry before touching the index ---
            foreach ($f in 'id', 'name', 'kind', 'publisher', 'repo') {
                if (-not (Has $e $f) -or $e.$f -isnot [string] -or -not $e.$f) { Refuse "entry field ${f}: missing or not a non-empty string" }
            }
            $nid = ConvertTo-ModId $e.id
            if ($nid.Error) { Refuse "entry field id: '$($e.id)': $($nid.Error)" }
            Set-Field $e 'id' $nid.Id
            if ($e.kind -cnotin $Kinds) { Refuse "entry field kind: '$($e.kind)' is not one of $($Kinds -join ', ')" }
            if ($e.repo -cnotmatch $RepoRx) { Refuse "entry field repo: '$($e.repo)' is not <owner>/<name>" }
            if ((Has $e 'displayName') -and ($dn = Test-ModDisplayName $e.displayName)) { Refuse "entry field displayName: $dn" }
            # Required on kind mod (index schema 2), checked when present on the other kinds.
            if (($e.kind -ceq 'mod' -or (Has $e 'description')) -and ($de = Test-ModDescription $e.description)) { Refuse "entry field $de" }
            if (($e.kind -ceq 'mod' -or (Has $e 'categories')) -and ($ca = Test-ModCategories $e.categories)) { Refuse "entry field $ca" }
            $own = Test-ModIdOwner -Id $e.id -Repo $e.repo -Installer:($e.kind -ceq 'installer')
            if ($own) { Refuse $own }
            if (-not (Has $e 'versions') -or $e.versions -isnot [array] -or $e.versions.Count -ne 1) { Refuse 'entry field versions: must be an array with exactly one version' }
            $v = $e.versions[0]
            if ($v -isnot [Management.Automation.PSCustomObject]) { Refuse 'entry field versions[0]: not an object' }
            if (-not (Has $v 'version') -or $v.version -isnot [string] -or $v.version -cnotmatch $SemverRx) { Refuse 'entry field version: missing or not semver' }
            # A dev build (release.ps1 -Dev, base-pack.ps1 -Dev) is never published (keep in step with verify.ps1).
            if ($v.version -cmatch '-dev\.[0-9a-f]{7}\z' -or (Has $v 'devBuild')) { Refuse "entry field version: $($v.version) is a dev build (release.ps1 -Dev, base-pack.ps1 -Dev), which is never added to the index" }
            if (-not (Has $v 'url') -or $v.url -isnot [string]) { Refuse 'entry field url: missing or not a string' }
            $m = [regex]::Match($v.url, $UrlRx)
            if (-not $m.Success -or $m.Groups[3].Value -in '.', '..') { Refuse "entry field url: not https://github.com/<repo>/releases/download/v<version>/<file>: $($v.url)" }
            if ($m.Groups[1].Value -cne $e.repo) { Refuse "entry field url: repo $($m.Groups[1].Value) is not the package repo $($e.repo)" }
            if ($m.Groups[2].Value -cne "v$($v.version)") { Refuse "entry field url: tag $($m.Groups[2].Value) is not v$($v.version)" }
            if (-not (Has $v 'sha256') -or $v.sha256 -isnot [string] -or $v.sha256 -cnotmatch $ShaRx) { Refuse 'entry field sha256: missing or not 64 hex digits' }
            if (-not (Has $v 'size') -or -not (IsInt $v.size) -or $v.size -lt 0) { Refuse 'entry field size: missing or not a non-negative integer' }
            if ($e.kind -ceq 'mod' -and ($sc = Test-ModScope $v.scope)) { Refuse "entry field $sc" }
            # Screenshots (any kind): the index form (modid.ps1 Test-ModScreenshots) and the url rule, as verify.ps1.
            if (Has $v 'screenshots') {
                if ($ss = Test-ModScreenshots $v.screenshots) { Refuse "entry field $ss" }
                for ($k = 0; $k -lt $v.screenshots.Count; $k++) {
                    $su = $v.screenshots[$k].url
                    $at = "entry field screenshots[$k].url"
                    $m = [regex]::Match($su, $UrlRx)
                    if (-not $m.Success) { Refuse "${at}: not https://github.com/<repo>/releases/download/v<version>/<file>: $su" }
                    if ($m.Groups[1].Value -cne $e.repo) { Refuse "${at}: repo $($m.Groups[1].Value) is not the package repo $($e.repo)" }
                    if ($m.Groups[2].Value -cne "v$($v.version)") { Refuse "${at}: tag $($m.Groups[2].Value) is not v$($v.version)" }
                    if ($m.Groups[3].Value -notmatch '\.(png|jpe?g)\z') { Refuse "${at}: file $($m.Groups[3].Value) is not a .png, .jpg or .jpeg" }
                }
            }
            # Icon (any kind): the index form (modid.ps1 Test-ModIcon) and the url rule, as verify.ps1.
            if (Has $v 'icon') {
                if ($ie = Test-ModIcon $v.icon) { Refuse "entry field $ie" }
                $iu = $v.icon.url
                $at = 'entry field icon.url'
                $m = [regex]::Match($iu, $UrlRx)
                if (-not $m.Success) { Refuse "${at}: not https://github.com/<repo>/releases/download/v<version>/<file>: $iu" }
                if ($m.Groups[1].Value -cne $e.repo) { Refuse "${at}: repo $($m.Groups[1].Value) is not the package repo $($e.repo)" }
                if ($m.Groups[2].Value -cne "v$($v.version)") { Refuse "${at}: tag $($m.Groups[2].Value) is not v$($v.version)" }
                if ($m.Groups[3].Value -notmatch '\.png\z') { Refuse "${at}: file $($m.Groups[3].Value) is not a .png" }
            }
            if (-not (Has $v 'game') -or -not (Has $v.game 'version') -or -not (Has $v.game 'build') -or
                $v.game.version -isnot [string] -or $v.game.build -isnot [string]) { Refuse 'entry field game: missing or not {version, build} strings' }
            if ((Has $v.game 'unverified') -and ($gu = Test-ModGameUnverified $v.game.unverified)) { Refuse "entry field $gu" }

            # --- merge into the index ---
            $created = -not (Test-Path -LiteralPath $Index -PathType Leaf)
            if ($created) {
                $ix = [pscustomobject][ordered]@{ schema = $IndexSchema; serial = 0; issued = (Now); game_builds = @(); packages = @() }
            } else {
                $ix = Get-Index $Index
                if (-not (Has $ix 'schema') -or -not (IsInt $ix.schema) -or $ix.schema -lt 1) { Refuse "index has no positive integer schema: $Index" }
                if ($ix.schema -gt $IndexSchema) { Refuse "index schema $($ix.schema) is newer than $IndexSchema; update index.ps1" }
            }

            $p = @($ix.packages | Where-Object { (IdOf $_) -ceq $e.id })
            if ($p.Count -gt 1) { Refuse "index lists package $($e.id) more than once" }
            # The installer is released from the base pack's repo, so that base package must be listed first.
            if ($e.kind -ceq 'installer' -and -not ($ix.packages | Where-Object { (Has $_ 'kind') -and $_.kind -ceq 'base' -and (Has $_ 'repo') -and (SameText $_.repo $e.repo) })) {
                Refuse "installer $($e.id): no kind base package with repo $($e.repo) is in the index; add the base pack first"
            }
            # A kind mod's name is its folder (mods.txt line): no other package may use it in any case.
            if ($e.kind -ceq 'mod') {
                $clash = $ix.packages | Where-Object { (IdOf $_) -cne $e.id -and (Has $_ 'name') -and $_.name -is [string] -and (SameText $_.name $e.name) } | Select-Object -First 1
                if ($clash) { Refuse "package $($e.id) name '$($e.name)' collides with package $($clash.id) name '$($clash.name)' (names are folder names, compared in any case)" }
            }
            if ($p) {
                $p = $p[0]
                foreach ($f in 'kind', 'publisher', 'repo') {
                    if ($p.$f -cne $e.$f) { Refuse "package $($e.id): $f '$($e.$f)' differs from the stored '$($p.$f)' (changing it is a maintainer decision)" }
                }
                if (-not (Has $p 'versions') -or $p.versions -isnot [array]) { Refuse "package $($e.id) has no versions array in the index" }
                foreach ($old in $p.versions) {
                    if ($old.version -ceq $v.version -or ($old.version -cmatch $SemverRx -and (Compare-Semver $old.version $v.version) -eq 0)) {
                        Refuse "package $($e.id) version $($v.version) is already listed"
                    }
                }
                foreach ($f in 'name', 'displayName', 'description', 'categories', 'license', 'nexus_url') { if (Has $e $f) { Set-Field $p $f $e.$f } }
                foreach ($f in 'displayName', 'description', 'categories') {
                    if (-not (Has $e $f) -and (Has $p $f)) { $p.PSObject.Properties.Remove($f) }
                }
                Set-Field $p 'id' $e.id
                $list = [Collections.Generic.List[object]]::new()
                $placed = $false
                foreach ($old in $p.versions) {
                    if (-not $placed -and $old.version -cmatch $SemverRx -and (Compare-Semver $v.version $old.version) -gt 0) { $list.Add($v); $placed = $true }
                    $list.Add($old)
                }
                if (-not $placed) { $list.Add($v) }
                Set-Field $p 'versions' $list.ToArray()
            } else {
                Set-Field $ix 'packages' (@($ix.packages) + $e)
            }

            $builds = [Collections.Generic.List[object]]::new()
            if ((Has $ix 'game_builds') -and $ix.game_builds -is [array]) { $builds.AddRange([object[]]$ix.game_builds) }
            if (-not ($builds | Where-Object { $_.version -ceq $v.game.version -and $_.build -ceq $v.game.build })) {
                $builds.Add([pscustomobject][ordered]@{ version = $v.game.version; build = $v.game.build })
            }
            Set-Field $ix 'game_builds' $builds.ToArray()

            # Schema 2 (also upgrading a schema-1 index): every kind mod package needs description and categories.
            foreach ($q in $ix.packages) {
                if (-not (Has $q 'kind') -or $q.kind -cne 'mod') { continue }
                $why = Test-ModDescription $q.description
                if (-not $why) { $why = Test-ModCategories $q.categories }
                if ($why) { Refuse "package $($q.id) in ${Index}: $why; index schema $IndexSchema needs description and categories on every kind mod package (add a version of it released from a mod.json that has them)" }
            }
            Set-Field $ix 'schema' $IndexSchema

            Write-Json $Index $ix
            "added: $($e.id) $($v.version) to $Index$(if ($created) { ' (created)' }); run bump before signing"
        }
        'bump' {
            if (-not (Test-Path -LiteralPath $Index -PathType Leaf)) { Refuse "index not found: $Index" }
            $ix = Get-Index $Index
            if (-not (Has $ix 'serial') -or -not (IsInt $ix.serial) -or $ix.serial -lt 0) { Refuse "index has no non-negative integer serial: $Index" }
            Set-Field $ix 'serial' ($ix.serial + 1)
            Set-Field $ix 'issued' (Now)
            Write-Json $Index $ix
            "serial: $($ix.serial)"
            "issued: $($ix.issued)"
        }
        'revoke' {
            $nid = ConvertTo-ModId $Id
            if ($nid.Error) { Refuse "revoke needs <id> <version>; id '$Id': $($nid.Error)" }
            $Id = $nid.Id
            if (-not $Version -or $Version -cnotmatch $SemverRx) { Refuse "revoke needs <id> <version>; version '$Version' is not semver" }
            if (-not $Reason -or $Reason -match '[\p{Cc}\p{Cf}\p{Zl}\p{Zp}]') { Refuse '-Reason must be non-empty text without control characters' }
            if ($Action -cnotin $Actions) { Refuse "-Action must be one of $($Actions -join ', ')" }
            if ($Sha256) {
                if ($Sha256 -cnotmatch $ShaRx) { Refuse '-Sha256 is not 64 hex digits' }
                $sha = $Sha256.ToLowerInvariant()
            } else {
                if (-not (Test-Path -LiteralPath $Index -PathType Leaf)) { Refuse "index not found: $Index; pass -Sha256" }
                $ix = Get-Index $Index
                $hit = $ix.packages | Where-Object { (IdOf $_) -ceq $Id } | ForEach-Object { $_.versions } |
                    Where-Object { (Has $_ 'version') -and $_.version -ceq $Version } | Select-Object -First 1
                if (-not $hit -or $hit.sha256 -isnot [string] -or $hit.sha256 -cnotmatch $ShaRx) { Refuse "package $Id $Version is not in $Index; pass -Sha256" }
                $sha = $hit.sha256.ToLowerInvariant()
            }

            $rv = if (Test-Path -LiteralPath $Revoked -PathType Leaf) { Get-Revoked $Revoked }
                  else { [pscustomobject][ordered]@{ schema = 1; serial = 0; issued = (Now); revoked = @() } }
            $old = $rv.revoked | Where-Object { (IdOf $_) -ceq $Id -and $_.version -ceq $Version -and $_.sha256 -eq $sha } | Select-Object -First 1
            if ($old) {
                Set-Field $old 'reason' $Reason
                Set-Field $old 'action' $Action
                $did = 'updated'
            } else {
                $new = [pscustomobject][ordered]@{ id = $Id; version = $Version; sha256 = $sha; reason = $Reason; action = $Action }
                Set-Field $rv 'revoked' (@($rv.revoked) + $new)
                $did = 'revoked'
            }
            Set-Field $rv 'serial' ($rv.serial + 1)
            Set-Field $rv 'issued' (Now)
            Write-Json $Revoked $rv
            "${did}: $Id $Version ($sha) $Action`: $Reason"
            "serial: $($rv.serial)"
            "issued: $($rv.issued)"
        }
        'sign-index' { Invoke-Sign $Index '-Index' 'index' }
        'sign-revoked' { Invoke-Sign $Revoked '-Revoked' 'revoked list' }
        default { Refuse "unknown command '$Command'; use add, bump, revoke, sign-index or sign-revoked" }
    }
    exit 0
} catch [Refusal] {
    "refused: $($_.Exception.Message)"
    exit 1
} catch {
    "refused: unexpected failure: $($_.Exception.Message)"
    exit 1
}
