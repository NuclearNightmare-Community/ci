#Requires -Version 7.5
<#
.SYNOPSIS
  Reference verifier for the signed mod catalog: decides whether a keys.json, an index.json, a
  revoked.json and optionally one downloaded package can be trusted, from local files or fetched.
.DESCRIPTION
  With -Keys, checks keys.json first (it can add the key the index is signed with):
    K1. its .minisig parses and its key id belongs to a trusted release or backup key, or the
        accepted next release key (a revoke key cannot sign keys.json);
    K2. minisign verifies it; it is JSON, its schema is known, its fields have the right types
        (serial, issued, next_release null or {fingerprint, key}, endpoints: 1-8 https base URLs);
    K3. its serial is not lower than the last accepted one (-StateFile, key keys_serial). A higher
        serial (or none saved) saves keys_serial, endpoints and next_release; an equal one changes
        nothing. The accepted next_release key is then trusted as a release key for keys.json and
        index.json (in this run, and in later runs through -StateFile), never for revoked.json.

  With -Index, checks, in this order, and stops at the first failure:
    1. the .minisig parses and its key id belongs to a trusted release or backup key;
    2. minisign verifies the signature with that key;
    3. the index is JSON, its schema is known (1 or 2), and its required fields have the right types (schema 2:
       every kind mod package has a description and 1-3 categories, modid.ps1 Test-ModDescription and
       Test-ModCategories; an unknown category id is invalid-index; any version's screenshots, when present, are
       0-6 objects {url, caption, sha256, size, width, height} within modid.ps1's bounds, Test-ModScreenshots;
       any version's icon, when present, is an object {url, sha256, size} within its bounds, Test-ModIcon);
    4. its serial is not lower than the last accepted one (-StateFile, key index_serial);
    5. every version url, every screenshot url and every icon url is a release asset of the package's repo,
       tagged v<version> (a screenshot's file ending .png, .jpg or .jpeg; an icon's ending .png);
    6. with -Package/-Id/-Version: that file's size and SHA-256 match the index entry.
  Ids compare through the id normalizer (mod-ids.md), so case and the github.com/ form don't matter; a package or
  revoked id that doesn't normalize, two package ids equal after normalizing, or an invalid displayName is
  invalid-index.
  Once the index passes steps 1-5, its serial is written to -StateFile (if given).

  With -Revoked, after the whole index flow (or on its own), the revoked list is checked the same way:
    7. its .minisig parses and its key id belongs to a trusted revoke key (a release or backup key
       cannot sign a revoked list);
    8. minisign verifies it; it is JSON, its schema is known, its fields have the right types;
    9. its serial is not lower than the last accepted one (-StateFile, key revoked_serial), which is
       then written;
   10. with -Package: a revoked entry matching -Id, -Version and the package's SHA-256 gives "revoked".
  At least one of -Index, -Revoked and -Keys is required; -Package/-Id/-Version need -Index.

  Fetch mode: -Fetch -OutDir <dir> fetches keys.json, index.json, revoked.json and their signatures
  over HTTPS from the saved endpoints (or the built-in primary), then the built-in release URL, always
  last, and runs the checks above on each base's files. -Url <base> -OutDir <dir> fetches only that
  base. Redirects are followed by hand, only to https hosts in $RedirectHosts or a candidate base's
  host. A base that can't be reached (network error, non-2xx, 403/429 backoff, oversized response) is
  skipped; a base whose files fail a check is rejected. The first base that passes is moved into
  -OutDir (the last verified copy). If every base is unreachable, the copy in -OutDir is verified
  instead; if any base was rejected, that rejection is the outcome. -Package/-Id/-Version check
  against the fetched index. -Transport <json> replaces HTTP with a fixture map (tests only).

  Trusted keys come only from $BuiltInKeys below, never from the index or anything it references.
  -TrustedKeys <json> replaces them for fixtures and the key rehearsal and is always reported.

  Output: the first line is "outcome: <code>", followed by details. Codes: ok, bad-signature,
  unknown-key, serial-rollback, schema-too-new, invalid-index, url-not-allowed, size-mismatch,
  hash-mismatch, dev-build, revoked, error (usage or environment problem). The revoked list and keys.json reuse
  the index's codes; the message names the file that failed. Exit code: 0 ok, 1 rejected, 2 error.
  Rules: _bmad-output/specs/spec-distribution-v0/index-format.md.
.EXAMPLE
  ./tools/release/verify.ps1 -Index index.json
.EXAMPLE
  ./tools/release/verify.ps1 -Revoked revoked.json
.EXAMPLE
  ./tools/release/verify.ps1 -Keys keys.json -Index index.json -Revoked revoked.json -StateFile state.json -Package waypoints-0.1.0.zip -Id nuclearnightmare-community.waypoints -Version 0.1.0
.EXAMPLE
  ./tools/release/verify.ps1 -Fetch -OutDir catalog -StateFile state.json
.EXAMPLE
  ./tools/release/verify.ps1 -Url https://nuclearnightmare-community.github.io/catalog/ -OutDir catalog
#>
param(
    [string] $Index,
    [string] $Signature,
    [string] $Revoked,
    [string] $RevokedSignature,
    [string] $Keys,
    [string] $KeysSignature,
    [switch] $Fetch,
    [string] $Url,
    [string] $OutDir,
    [string] $Transport,
    [string] $StateFile,
    [string] $Package,
    [string] $Id,
    [string] $Version,
    [string] $TrustedKeys,
    [string] $Minisign
)
$ErrorActionPreference = 'Stop'

# Trusted public keys, the only trust roots. role: release | backup | revoke; key: minisign public key
# (the base64 line of the .pub file). From the key ceremony (distribution-v0 story 8); the record and
# key ids are in tools/release/KEYS.md. One entry per key, each key id at most once.
$BuiltInKeys = @(
    @{ role = 'release'; name = 'release-2026'; key = 'RWTMW3t2NIgJibv9elTEM/p2j9B2DrKzVoduupfCeEsSP0bWFXT5M8B3' }
    @{ role = 'backup'; name = 'backup-2026'; key = 'RWQcDPnLk/l0BKY4ofTxhZvyEPjSOLs7llh1qJjaXY53fKaWT3yIuuxP' }
    @{ role = 'revoke'; name = 'revoke-2026'; key = 'RWTUp/4U9P3jFC1b+ZSruRd583xJKN107RdGsdGO1wIBrBMRqxkuR5uX' }
)
# Catalog endpoints built into the verifier and the manager. The fallback is always tried last.
$BuiltInPrimary = 'https://nuclearnightmare-community.github.io/catalog/'
$BuiltInFallback = 'https://github.com/NuclearNightmare-Community/catalog/releases/download/catalog/'
# Hosts a fetch may be redirected to, besides the hosts of the candidate bases.
$RedirectHosts = 'github.com', 'objects.githubusercontent.com', 'release-assets.githubusercontent.com'

# keys.json and revoked.json are schema 1. index.json schema 2 adds each kind mod package's description and
# categories (required there); a schema-1 index stays valid.
$SupportedSchema = 1
$SupportedIndexSchema = 2
$Kinds = 'base', 'installer', 'mod'
$Actions = 'disable', 'block'
$IsoUtc = '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d{1,7})?Z\z'
$UrlRx = '^https://github\.com/([A-Za-z0-9-]+/[A-Za-z0-9._-]+)/releases/download/([^/?#]+)/([A-Za-z0-9._+-]+)\z'
$RepoRx = '^[A-Za-z0-9-]+/(?!\.\.?\z)[A-Za-z0-9._-]+\z'
$SemverRx = '^(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)(-[0-9A-Za-z.-]+)?(\+[0-9A-Za-z.-]+)?\z'
$ShaRx = '^[0-9a-fA-F]{64}\z'
# https://<host>[:port]/<path>/ : lower-case scheme, DNS host, path segments ending in /, no user
# info, query or fragment.
$EndpointRx = '^https://(?<host>[A-Za-z0-9](?:[A-Za-z0-9-]*[A-Za-z0-9])?(?:\.[A-Za-z0-9](?:[A-Za-z0-9-]*[A-Za-z0-9])?)*)(?::(?<port>[0-9]{1,5}))?/(?<path>(?:[A-Za-z0-9._~%!$&()*+,;=:-]+/)*)\z'
$ForbiddenHosts = 'api.github.com', 'raw.githubusercontent.com'
$MaxEndpoints = 8
$MaxFileBytes = 4MB
$MaxSigBytes = 4096
$MaxRedirects = 5
$MaxRestarts = 2
$CatalogFiles = 'keys.json', 'keys.json.minisig', 'index.json', 'index.json.minisig', 'revoked.json', 'revoked.json.minisig'

# Ids and displayName (mod-ids.md): the block below is a byte-identical copy of tools/release/modid.ps1's, because
# this script runs as a standalone copy (tests/run-modid-tests.ps1 checks the copy).
# BEGIN modid
# Mod id normalizer (mod-ids.md, "Normalizer"). Canonical copy: tools/release/modid.ps1, cases:
# tools/release/tests/modid-cases.json, Lua twin: Nucleus lua/pkg/modid.lua. Never throws.
#   ConvertTo-ModId $x       -> @{ Id = '<owner>.<mod>'; Error = $null } or @{ Id = $null; Error = '<message>' }
#   Test-ModDisplayName $x   -> $null when $x is a valid displayName, else a message
# Only ASCII letters are lowercased and the length is counted in UTF-8 bytes, as Lua does.
function ConvertTo-ModId {
    param([AllowNull()] [AllowEmptyString()] [object] $Id)
    $forms = 'use <owner>.<mod> or github.com/<owner>.<mod>'
    if ($Id -isnot [string]) { return @{ Id = $null; Error = 'an id must be a string' } }
    $raw = [string] $Id
    if ($raw.Length -eq 0) { return @{ Id = $null; Error = 'an id must not be empty' } }
    if ($raw.Length -gt 200 -or [Text.Encoding]::UTF8.GetByteCount($raw) -gt 200) {
        return @{ Id = $null; Error = 'an id must be at most 200 bytes' }
    }
    $chars = $raw.ToCharArray()
    for ($i = 0; $i -lt $chars.Length; $i++) {
        $n = [int] $chars[$i]
        if ($n -ge 65 -and $n -le 90) { $chars[$i] = [char] ($n + 32) }
    }
    $s = -join $chars
    if ($s.StartsWith('github.com/', [StringComparison]::Ordinal)) { $s = $s.Substring(11) }
    if ($s.Contains('://') -or $s.StartsWith('www.', [StringComparison]::Ordinal)) {
        return @{ Id = $null; Error = "an id is not a URL; $forms" }
    }
    $slash = $s.IndexOf('/')
    if ($slash -ge 0 -and $s.Substring(0, $slash).Contains('.')) {
        return @{ Id = $null; Error = "ids on hosts other than GitHub are not supported yet; $forms" }
    }
    if (-not $s.Contains('.')) { return @{ Id = $null; Error = "an id needs a namespace; $forms" } }
    if ($s -cnotmatch '\A[a-z0-9-]+\.[a-z0-9-]+\z') {
        return @{ Id = $null; Error = "an id must be <owner>.<mod> with only a-z, 0-9 and - in each part; $forms" }
    }
    return @{ Id = $s; Error = $null }
}

function Test-ModDisplayName {
    param([AllowNull()] [AllowEmptyString()] [object] $Name)
    if ($Name -isnot [string]) { return 'displayName must be a string' }
    $s = [string] $Name
    if ($s.Length -lt 1 -or $s.Length -gt 64) { return 'displayName must be 1 to 64 characters' }
    if ($s -cmatch '[\x00-\x1F\x7F]') { return 'displayName must not contain control characters' }
    if ($s.StartsWith(' ') -or $s.EndsWith(' ')) { return 'displayName must not start or end with a space' }
    return $null
}

# Mod scopes (index-format.md, "scope"): who needs the mod installed. Case-sensitive, in the order messages use.
#   client: works without the host; an unmodded host is fine.
#   host: only the host needs it; unmodded clients still play. Nucleus keeps it dormant on clients.
#   host-plus: the host needs it; clients who have it get the full experience, unmodded clients still play.
#   both: the host and every client need it.
#   Test-ModScope $x -> $null when $x is one of $ModScopes, else "scope: '<x>' is not one of client, host, host-plus, both"
$ModScopes = @('client', 'host', 'host-plus', 'both')
function Test-ModScope {
    param([AllowNull()] [AllowEmptyString()] [object] $Scope)
    if ($Scope -is [string] -and $ModScopes -ccontains $Scope) { return $null }
    $shown = if ($null -eq $Scope) { '' } else { [string] $Scope }
    if ($shown.Length -gt 40) { $shown = $shown.Substring(0, 40) + '...' }
    return "scope: '$shown' is not one of $($ModScopes -join ', ')"
}

# Mod descriptions and categories (spec-mod-manager-v2 categories.md). Category ids are case-sensitive; the first
# listed is the mod's primary one. The verifier refuses an unknown id, so adding one needs an index schema bump.
#   Test-ModDescription $x   -> $null when $x is 1-280 UTF-16 code units (.Length) of plain text, else
#                               "description: <problem>"
#   Test-ModCategories $x    -> $null when $x is an array of 1-3 distinct ids from $ModCategories, else
#                               "categories: <problem>" or "categories[<i>]: <problem>"
$ModCategories = @('gameplay', 'content', 'visuals', 'audio', 'ui', 'qol', 'tools', 'library', 'performance',
    'multiplayer', 'localization', 'overhaul', 'bug-fixes', 'maps')
function Test-ModDescription {
    param([AllowNull()] [AllowEmptyString()] [object] $Description)
    if ($Description -isnot [string]) { return 'description: missing or not a string' }
    $s = [string] $Description
    if ($s.Length -lt 1 -or $s.Length -gt 280) { return "description: must be 1 to 280 characters (has $($s.Length))" }
    # Control, format (bidi overrides, zero-width) and line/paragraph separator characters, as index.ps1 -Reason.
    if ($s -cmatch '[\p{Cc}\p{Cf}\p{Zl}\p{Zp}]') { return 'description: must not contain control characters' }
    # Any Unicode white space at either end (NBSP, U+3000 included), so an all-blank description is refused too.
    if ($s -cne $s.Trim()) { return 'description: must not start or end with a space' }
    return $null
}
function Test-ModCategories {
    param([AllowNull()] [object] $Categories)
    if ($Categories -isnot [array]) { return 'categories: missing or not an array' }
    $n = $Categories.Count
    if ($n -lt 1 -or $n -gt 3) { return "categories: must list 1 to 3 categories (has $n)" }
    $seen = @()
    for ($i = 0; $i -lt $n; $i++) {
        $c = $Categories[$i]
        if ($c -isnot [string]) { return "categories[$i]: not a string" }
        if (-not ($ModCategories -ccontains $c)) {
            $shown = [string] $c
            if ($shown.Length -gt 40) { $shown = $shown.Substring(0, 40) + '...' }
            return "categories[$i]: '$shown' is not one of $($ModCategories -join ', ') (categories.md)"
        }
        if ($seen -ccontains $c) { return "categories[$i]: '$c' is listed more than once" }
        $seen += $c
    }
    return $null
}

# Screenshots (spec-mod-manager-v2 story 8; index-format.md "screenshots"): per version, at most $ModScreenshotMax
# PNG or JPEG images of 1 to $ModScreenshotMaxBytes bytes and $ModScreenshotMinWidth x $ModScreenshotMinHeight to
# $ModScreenshotMaxWidth x $ModScreenshotMaxHeight pixels, each with a caption. Changing a bound is a format change.
#   Test-ModCaption $x       -> $null when $x is 1-80 UTF-16 code units of plain text (description's rules), else
#                               "caption: <problem>"
#   Test-ModScreenshots $x   -> $null when $x is the index form, an array of 0-6 objects {url, caption, sha256,
#                               size, width, height} with distinct urls, else "screenshots: <problem>" or
#                               "screenshots[<i>].<field>: <problem>". The url rule (release asset of the
#                               package repo, tag v<version>, .png/.jpg/.jpeg) is checked by the caller.
$ModScreenshotMax = 6
$ModScreenshotMaxBytes = 2097152
$ModScreenshotMinWidth = 320
$ModScreenshotMaxWidth = 3840
$ModScreenshotMinHeight = 180
$ModScreenshotMaxHeight = 2160
$ModCaptionMax = 80
function Test-ModCaption {
    param([AllowNull()] [AllowEmptyString()] [object] $Caption)
    if ($Caption -isnot [string]) { return 'caption: missing or not a string' }
    $s = [string] $Caption
    if ($s.Length -lt 1 -or $s.Length -gt $ModCaptionMax) { return "caption: must be 1 to $ModCaptionMax characters (has $($s.Length))" }
    if ($s -cmatch '[\p{Cc}\p{Cf}\p{Zl}\p{Zp}]') { return 'caption: must not contain control characters' }
    if ($s -cne $s.Trim()) { return 'caption: must not start or end with a space' }
    return $null
}
function Test-ModScreenshots {
    param([AllowNull()] [object] $Screenshots)
    if ($Screenshots -isnot [array]) { return 'screenshots: not an array' }
    $n = $Screenshots.Count
    if ($n -gt $ModScreenshotMax) { return "screenshots: must list at most $ModScreenshotMax (has $n)" }
    $urls = @()
    for ($i = 0; $i -lt $n; $i++) {
        $s = $Screenshots[$i]
        $at = "screenshots[$i]"
        if ($s -isnot [Management.Automation.PSCustomObject]) { return "${at}: not an object" }
        $names = @($s.PSObject.Properties | ForEach-Object { $_.Name })
        foreach ($f in 'url', 'caption', 'sha256', 'size', 'width', 'height') {
            if (-not ($names -ccontains $f)) { return "$at.${f}: missing" }
        }
        if ($s.url -isnot [string] -or $s.url.Length -lt 1) { return "$at.url: not a non-empty string" }
        $ce = Test-ModCaption $s.caption
        if ($ce) { return "$at.$ce" }
        if ($s.sha256 -isnot [string] -or $s.sha256 -cnotmatch '\A[0-9a-fA-F]{64}\z') { return "$at.sha256: not 64 hex digits" }
        $bounds = @(@('size', 1, $ModScreenshotMaxBytes), @('width', $ModScreenshotMinWidth, $ModScreenshotMaxWidth),
            @('height', $ModScreenshotMinHeight, $ModScreenshotMaxHeight))
        foreach ($b in $bounds) {
            $v = $s.($b[0])
            if (-not ($v -is [int] -or $v -is [long]) -or $v -lt $b[1] -or $v -gt $b[2]) {
                return "$at.$($b[0]): not an integer from $($b[1]) to $($b[2])"
            }
        }
        $low = $s.url.ToLowerInvariant()
        if ($urls -ccontains $low) { return "$at.url: listed more than once" }
        $urls += $low
    }
    return $null
}

# Icon (spec-mod-manager-v2 story 10; index-format.md "icon"): per version, one square PNG of 1 to $ModIconMaxBytes
# bytes and $ModIconMinSize to $ModIconMaxSize pixels a side. Changing a bound is a format change.
#   Test-ModIcon $x          -> $null when $x is the index form, an object with url (non-empty string), sha256 (64
#                               hex) and size (integer 1 to $ModIconMaxBytes), extra fields ignored, else
#                               "icon: <problem>" or "icon.<field>: <problem>". The url rule (release asset of the
#                               package repo, tag v<version>, .png) is checked by the caller.
$ModIconMaxBytes = 262144
$ModIconMinSize = 64
$ModIconMaxSize = 512
function Test-ModIcon {
    param([AllowNull()] [object] $Icon)
    if ($Icon -isnot [Management.Automation.PSCustomObject]) { return 'icon: not an object' }
    $names = @($Icon.PSObject.Properties | ForEach-Object { $_.Name })
    foreach ($f in 'url', 'sha256', 'size') {
        if (-not ($names -ccontains $f)) { return "icon.${f}: missing" }
    }
    if ($Icon.url -isnot [string] -or $Icon.url.Length -lt 1) { return 'icon.url: not a non-empty string' }
    if ($Icon.sha256 -isnot [string] -or $Icon.sha256 -cnotmatch '\A[0-9a-fA-F]{64}\z') { return 'icon.sha256: not 64 hex digits' }
    $v = $Icon.size
    if (-not ($v -is [int] -or $v -is [long]) -or $v -lt 1 -or $v -gt $ModIconMaxBytes) {
        return "icon.size: not an integer from 1 to $ModIconMaxBytes"
    }
    return $null
}

# Map block (spec-map-mods-v1 story 1; mod-ids.md, "map"): a mod.json "map" {level, name, credits, region?} makes the mod a map.
#   Test-ModMap $mod  -> string[] of messages ("mod.json field map...", none when the block is good), checking the
#                        parsed mod.json's own fields: map is an object; level is /Game/Mods/<Name>/<path> with <Name>
#                        the mod's name (case-sensitive) and every segment [A-Za-z0-9_]+ (1 to 200 characters, so no
#                        .. and no other folder); name follows displayName's rules; region (optional, spec-game-update-v8-3-3
#                        story 77) follows them too; credits is a path inside the
#                        package folder Mods/<Name>/ (/ separators, segments [A-Za-z0-9._-]+ not ending in a dot, at
#                        most 200 characters, ending .md or .txt in any case); scope is both; categories has maps.
#                        The credits file itself is checked by the caller (Test-ModMapPackage). Text from a package
#                        is untrusted: nothing here turns it into a path or a travel URL.
$ModMapCreditsMaxBytes = 65536
function Test-ModMap {
    param([AllowNull()] [object] $Mod)
    $errs = New-Object Collections.Generic.List[string]
    $at = 'mod.json field map'
    $has = { param($o, [string] $n) ($o -is [Management.Automation.PSCustomObject]) -and (@($o.PSObject.Properties | ForEach-Object { $_.Name }) -ccontains $n) }
    if (-not (& $has $Mod 'map')) { $errs.Add("${at}: missing"); return $errs.ToArray() }
    $map = $Mod.map
    $nm = ''
    if ((& $has $Mod 'name') -and $Mod.name -is [string]) { $nm = [string] $Mod.name }
    if ($map -isnot [Management.Automation.PSCustomObject]) { $errs.Add("${at}: not an object {level, name, credits}"); return $errs.ToArray() }
    # level
    $lv = $null
    if (& $has $map 'level') { $lv = $map.level }
    if ($lv -isnot [string] -or $lv.Length -lt 1 -or $lv.Length -gt 200) {
        $errs.Add("${at}.level: missing or not a string of 1 to 200 characters")
    } else {
        $shown = $lv
        if ($shown.Length -gt 60) { $shown = $shown.Substring(0, 60) + '...' }
        $segs = $lv.Split('/')
        $ok = $segs.Count -ge 5 -and $segs[0] -ceq '' -and $segs[1] -ceq 'Game' -and $segs[2] -ceq 'Mods' -and $nm.Length -gt 0 -and $segs[3] -ceq $nm
        for ($i = 3; $ok -and $i -lt $segs.Count; $i++) { if ($segs[$i] -cnotmatch '\A[A-Za-z0-9_]+\z') { $ok = $false } }
        if (-not $ok) {
            $errs.Add("${at}.level: '$shown' is not /Game/Mods/<Name>/<path> (the mod's own name '$nm', then one or more segments of [A-Za-z0-9_] joined by /)")
        }
    }
    # name
    $mn = $null
    if (& $has $map 'name') { $mn = $map.name }
    $de = Test-ModDisplayName $mn
    if ($de) { $errs.Add("${at}.name: " + ($de -creplace '\AdisplayName', 'name')) }
    # region (optional): the touchdown line's place after the name; displayName's rules, no date (the game's)
    if (& $has $map 'region') {
        # stricter than displayName, like Nucleus's validName (the text is shown in game and written to the log)
        $de = Test-ModDisplayName $map.region
        if ($de) { $errs.Add("${at}.region: " + ($de -creplace '\AdisplayName', 'region')) }
        elseif ($map.region -cmatch '[\u0080-\u009F\u00A0\u200B-\u200F\u2028-\u202E\u2060-\u2064\uFEFF]') { $errs.Add("${at}.region: region must not contain invisible or C1 control characters") }
        elseif ($map.region -cmatch '[<>"\\|]') { $errs.Add("${at}.region: region must not contain any of < > `" \ |") }
    }
    # credits
    $cr = $null
    if (& $has $map 'credits') { $cr = $map.credits }
    if ($cr -isnot [string] -or $cr.Length -lt 1 -or $cr.Length -gt 200) {
        $errs.Add("${at}.credits: missing or not a string of 1 to 200 characters")
    } else {
        $shown = $cr
        if ($shown.Length -gt 60) { $shown = $shown.Substring(0, 60) + '...' }
        $badSeg = @($cr.Split('/') | Where-Object { $_ -cnotmatch '\A[A-Za-z0-9._-]+\z' -or $_.EndsWith('.') })
        if ($badSeg.Count) {
            $errs.Add("${at}.credits: '$shown' is not a path of [A-Za-z0-9._-] segments joined by / (no segment ending in a dot, such as . or ..)")
        } elseif ($cr -cnotmatch '(?i)\.(md|txt)\z') {
            $errs.Add("${at}.credits: '$shown' does not end in .md or .txt")
        }
    }
    # scope and categories
    $sc = $null
    if (& $has $Mod 'scope') { $sc = $Mod.scope }
    if ($sc -cne 'both') {
        $s2 = if ($sc -is [string]) { $sc } else { '' }
        if ($s2.Length -gt 40) { $s2 = $s2.Substring(0, 40) + '...' }
        $errs.Add("${at}: a map needs scope both (has '$s2')")
    }
    $cats = $null
    if (& $has $Mod 'categories') { $cats = $Mod.categories }
    if ($cats -isnot [array] -or -not ($cats -ccontains 'maps')) { $errs.Add("${at}: a map needs the maps category") }
    return $errs.ToArray()
}
# END modid

$script:Details = [Collections.Generic.List[string]]::new()
function Note([string] $line) { $script:Details.Add($line) }

function Finish([string] $code, [string] $message) {
    "outcome: $code"
    if ($message) { "message: $message" }
    $script:Details
    exit $(if ($code -eq 'ok') { 0 } elseif ($code -eq 'error') { 2 } else { 1 })
}

class Reject : Exception {
    [string] $Code
    Reject([string] $code, [string] $message) : base($message) { $this.Code = $code }
}
# A fetch that never got a usable answer (network error, non-2xx, backoff, size cap, redirect limit).
class Unreachable : Exception {
    Unreachable([string] $message) : base($message) {}
}
function Fail([string] $code, [string] $message) { throw [Reject]::new($code, $message) }
function Unreach([string] $message) { throw [Unreachable]::new($message) }

function FullPath([string] $p) { $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($p) }

function Has($obj, [string] $name) { $obj -is [Management.Automation.PSCustomObject] -and $obj.PSObject.Properties.Name -ccontains $name }
function IsInt($v) { $v -is [int] -or $v -is [long] }
function IsIso($v) {
    if ($v -isnot [string] -or $v -cnotmatch $IsoUtc) { return $false }
    $d = [datetime]::MinValue
    [datetime]::TryParse($v, [Globalization.CultureInfo]::InvariantCulture,
        [Globalization.DateTimeStyles]::AdjustToUniversal -bor [Globalization.DateTimeStyles]::AssumeUniversal, [ref] $d)
}
function ParseIso([string] $iso) {
    [datetime]::Parse($iso, [Globalization.CultureInfo]::InvariantCulture,
        [Globalization.DateTimeStyles]::AdjustToUniversal -bor [Globalization.DateTimeStyles]::AssumeUniversal)
}
function AgeOf([string] $iso) {
    $days = [math]::Floor(([datetime]::UtcNow - (ParseIso $iso)).TotalDays)
    if ($days -lt 0) { 'in the future' } elseif ($days -eq 1) { '1 day ago' } else { "$days days ago" }
}
function IsoNow([datetime] $t) { $t.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ', [Globalization.CultureInfo]::InvariantCulture) }

# A minisign public key is base64 of "Ed" + 8-byte key id + 32-byte Ed25519 key.
function KeyId($b64) {
    if ($b64 -isnot [string]) { return $null }
    try { $b = [Convert]::FromBase64String($b64.Trim()) } catch { return $null }
    if ($b.Length -ne 42 -or $b[0] -ne 0x45 -or $b[1] -ne 0x64) { return $null }
    [Convert]::ToHexString($b, 2, 8)
}

# $null if $u is an allowed catalog base URL, else why not.
function EndpointProblem($u) {
    if ($u -isnot [string]) { return 'not a string' }
    $m = [regex]::Match($u, $EndpointRx)
    if (-not $m.Success) { return "not https://<host>[:port]/<path>/ (ending in /, no user info, query or fragment): $u" }
    if ($m.Groups['port'].Success -and ([int]$m.Groups['port'].Value -lt 1 -or [int]$m.Groups['port'].Value -gt 65535)) { return "port out of range: $u" }
    if (@($m.Groups['path'].Value -split '/') -contains '.' -or @($m.Groups['path'].Value -split '/') -contains '..' -or $m.Groups['path'].Value -match '%2e') { return "path has a . or .. segment: $u" }
    $hn = $m.Groups['host'].Value.ToLowerInvariant()
    if ($hn -in $ForbiddenHosts) { return "host $hn is not allowed: $u" }
    $null
}
function HostOf([string] $u) { ([Uri] $u).Host.ToLowerInvariant() }
function SameList($a, $b) {
    $a = @($a); $b = @($b)
    if ($a.Count -ne $b.Count) { return $false }
    for ($i = 0; $i -lt $a.Count; $i++) { if (-not [string]::Equals($a[$i], $b[$i], [StringComparison]::OrdinalIgnoreCase)) { return $false } }
    $true
}

# $null if $nr is a valid next_release object, else "<field>: <problem>". $checkRevoke also refuses a
# key id that is a trusted revoke key.
function NextProblem($nr, [bool] $checkRevoke) {
    if ($nr -isnot [Management.Automation.PSCustomObject]) { return 'next_release: not null or an object {fingerprint, key}' }
    $kid = if (Has $nr 'key') { KeyId $nr.key }
    if (-not $kid) { return 'next_release.key: missing or not a minisign public key' }
    if (-not (Has $nr 'fingerprint') -or $nr.fingerprint -isnot [string] -or $nr.fingerprint -notmatch '^[0-9a-fA-F]{16}\z') {
        return 'next_release.fingerprint: missing or not 16 hex digits'
    }
    if ($nr.fingerprint -ne $kid) { return "next_release.fingerprint: $($nr.fingerprint) is not the key id of next_release.key ($kid)" }
    if ($checkRevoke) {
        $rk = @($script:Trusted | Where-Object { $_.Id -eq $kid -and $_.Role -eq 'revoke' })
        if ($rk) { return "next_release.key: is the trusted revoke key '$($rk[0].Name)'; a revoke key cannot be the next release key" }
    }
    $null
}

# Trusts $nr (a valid next_release, or $null) as the release key 'next-release', replacing the
# previous one. A key id that is already trusted is not added again.
function SetNextKey($nr) {
    $script:Trusted = @($script:Trusted | Where-Object { -not $_.Next })
    if ($null -eq $nr) { return }
    $kid = KeyId $nr.key
    if (-not $kid -or ($script:Trusted | Where-Object Id -eq $kid)) { return }
    $script:Trusted += [pscustomobject]@{ Role = 'release'; Name = 'next-release'; Key = $nr.key.Trim(); Id = $kid; Next = $true }
}

function ResolveMinisign {
    if ($script:MinisignExe) { return $script:MinisignExe }
    if (-not $Minisign) {
        $cmd = Get-Command minisign -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        if (-not $cmd) { Fail 'error' 'minisign not found on PATH; pass -Minisign' }
        $script:MinisignExe = $cmd.Source
    } elseif (-not (Test-Path -LiteralPath $Minisign -PathType Leaf)) { Fail 'error' "minisign not found: $Minisign" }
    else { $script:MinisignExe = FullPath $Minisign }
    $script:MinisignExe
}

# Signature file, key id and minisign verify for one signed file. $what is 'index', 'revoked list' or
# 'keys.json'; only keys whose role is in $roles may sign it. Returns the signer and prints its "signer:" line.
function CheckSignature([string] $file, [string] $sigFile, [string[]] $roles, [string] $what) {
    $pre = if ($what -eq 'index') { '' } else { "$what " }
    # Line 1 "untrusted comment: ...", line 2 base64 of 2-byte algorithm + 8-byte key id + 64-byte signature.
    if (-not (Test-Path -LiteralPath $sigFile -PathType Leaf)) { Fail 'bad-signature' "${pre}signature file not found: $sigFile" }
    # A real .minisig is a few hundred bytes; don't read an oversized one.
    if ((Get-Item -LiteralPath $sigFile).Length -gt $MaxSigBytes) { Fail 'bad-signature' "${pre}signature file is malformed" }
    $sigLines = @(Get-Content -LiteralPath $sigFile -TotalCount 4)
    if ($sigLines.Count -lt 4 -or $sigLines[0] -notlike 'untrusted comment:*' -or $sigLines[2] -notlike 'trusted comment:*') {
        Fail 'bad-signature' "${pre}signature file is malformed"
    }
    try { $sig = [Convert]::FromBase64String($sigLines[1].Trim()) } catch { $sig = $null }
    if (-not $sig -or $sig.Length -ne 74 -or $sig[0] -ne 0x45 -or ($sig[1] -ne 0x44 -and $sig[1] -ne 0x64)) {
        Fail 'bad-signature' "${pre}signature file is malformed"
    }
    $sigId = [Convert]::ToHexString($sig, 2, 8)
    $matched = @($script:Trusted | Where-Object Id -eq $sigId)
    $signers = @($matched | Where-Object Role -CIn $roles)
    if (-not $signers) {
        if ($what -eq 'index') {
            if ($matched) { Fail 'unknown-key' "signed by revoke key '$($matched[0].Name)'; the revoke key cannot sign an index" }
            Fail 'unknown-key' "signed by key id $sigId, which is not a trusted release or backup key"
        }
        if ($what -eq 'keys.json') {
            if ($matched) { Fail 'unknown-key' "keys.json signed by revoke key '$($matched[0].Name)'; a revoke key cannot sign keys.json" }
            Fail 'unknown-key' "keys.json signed by key id $sigId, which is not a trusted release or backup key or the accepted next release key"
        }
        if ($matched) { Fail 'unknown-key' "$what signed by $($matched[0].Role) key '$($matched[0].Name)'; a $($matched[0].Role) key cannot sign a revoked list" }
        Fail 'unknown-key' "$what signed by key id $sigId, which is not a trusted revoke key"
    }

    $exe = ResolveMinisign
    $signer = $null
    foreach ($s in $signers) {
        $null = & $exe -V -q -P $s.Key -m $file -x $sigFile 2>&1
        if ($LASTEXITCODE -eq 0) { $signer = $s; break }
    }
    if (-not $signer) {
        if ($what -eq 'keys.json') { Fail 'bad-signature' 'signature does not verify against keys.json' }
        Fail 'bad-signature' "signature does not verify against the $what"
    }
    $for = if ($what -eq 'index') { '' } elseif ($what -eq 'keys.json') { ' for keys.json' } else { " for the $what" }
    Note "signer: $($signer.Role) key '$($signer.Name)' ($sigId)$for"
    $signer
}

# --- state ---------------------------------------------------------------------------------------
# The state file, read once: { index_serial, revoked_serial, keys_serial, endpoints, next_release,
# backoff }, all optional. Without -StateFile the state lives in memory for this run only.
# $script:Defer (fetch mode) holds writes back until an endpoint's files pass; backoff is kept apart
# so that a discarded attempt doesn't discard it.
$script:Backoff = [ordered]@{}
function ReadState {
    if ($script:StateRead -or -not $StateFile) { return $script:State }
    $script:StateRead = $true
    if (-not (Test-Path -LiteralPath $StateFile -PathType Leaf)) { return $null }
    try { $s = Get-Content -LiteralPath $StateFile -Raw | ConvertFrom-Json -DateKind String -Depth 64 -NoEnumerate }
    catch { Fail 'error' "state file is not JSON: $StateFile" }
    if ($s -isnot [Management.Automation.PSCustomObject] -or
        ((Has $s 'index_serial') -and (-not (IsInt $s.index_serial) -or $s.index_serial -lt 0))) {
        Fail 'error' "state file has no valid index_serial: $StateFile"
    }
    if ((Has $s 'revoked_serial') -and (-not (IsInt $s.revoked_serial) -or $s.revoked_serial -lt 0)) {
        Fail 'error' "state file has no valid revoked_serial: $StateFile"
    }
    if ((Has $s 'keys_serial') -and (-not (IsInt $s.keys_serial) -or $s.keys_serial -lt 0)) {
        Fail 'error' "state file has no valid keys_serial: $StateFile"
    }
    if ((Has $s 'endpoints') -and ($s.endpoints -isnot [array] -or $s.endpoints.Count -lt 1 -or $s.endpoints.Count -gt $MaxEndpoints -or
            @($s.endpoints | Where-Object { EndpointProblem $_ }).Count)) {
        Fail 'error' "state file has no valid endpoints: $StateFile"
    }
    if ((Has $s 'next_release') -and $null -ne $s.next_release -and (NextProblem $s.next_release $false)) {
        Fail 'error' "state file has no valid next_release: $StateFile"
    }
    if (Has $s 'backoff') {
        if ($s.backoff -isnot [Management.Automation.PSCustomObject]) { Fail 'error' "state file has no valid backoff: $StateFile" }
        foreach ($p in $s.backoff.PSObject.Properties) {
            if (-not (IsIso $p.Value)) { Fail 'error' "state file has no valid backoff: $StateFile" }
            $script:Backoff[$p.Name.ToLowerInvariant()] = $p.Value
        }
    }
    $script:State = $s
    $s
}

function SetState([string] $key, $value) {
    $s = ReadState
    if (-not $s) { $s = [pscustomobject]@{}; $script:State = $s }
    $s | Add-Member -NotePropertyName $key -NotePropertyValue $value -Force
}

# Writes the in-memory state (with the current backoff, expired entries dropped) to -StateFile.
function FlushState {
    if (-not $StateFile) { return }
    $s = ReadState
    if (-not $s) { $s = [pscustomobject]@{}; $script:State = $s }
    $now = [datetime]::UtcNow
    $live = [ordered]@{}
    foreach ($h in $script:Backoff.Keys) { if ((ParseIso $script:Backoff[$h]) -gt $now) { $live[$h] = $script:Backoff[$h] } }
    if ($live.Count) { $s | Add-Member -NotePropertyName backoff -NotePropertyValue ([pscustomobject]$live) -Force }
    elseif (Has $s 'backoff') { $s.PSObject.Properties.Remove('backoff') }
    $dir = Split-Path $StateFile
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { $null = New-Item -ItemType Directory -Path $dir }
    Set-Content -LiteralPath $StateFile -Value ($s | ConvertTo-Json -Depth 64) -Encoding utf8NoBOM
}
function SaveState { if (-not $script:Defer) { FlushState } }

# Sets one serial in the state file, keeping every other field.
function WriteState([string] $key, $value) {
    SetState $key $value
    SaveState
    Note "state: $key = $value in $StateFile"
}

function CloneState {
    $s = ReadState
    if ($null -eq $s) { return $null }
    $s | ConvertTo-Json -Depth 64 | ConvertFrom-Json -DateKind String -Depth 64 -NoEnumerate
}

# --- file checks ---------------------------------------------------------------------------------
# keys.json: signature (release/backup/next key), fields, serial; saves and trusts what it announces.
# Returns { Doc, Replaced } (Replaced: higher serial than the saved one, or none saved).
function CheckKeysFile([string] $file, [string] $sigFile) {
    $null = CheckSignature $file $sigFile 'release', 'backup' 'keys.json'

    $bad = 'keys.json field'
    try { $kj = Get-Content -LiteralPath $file -Raw -Encoding utf8 | ConvertFrom-Json -DateKind String -Depth 64 -NoEnumerate }
    catch { Note 'age: keys.json unknown (not JSON)'; Fail 'invalid-index' 'keys.json is not valid JSON' }
    if ($kj -isnot [Management.Automation.PSCustomObject]) { Note 'age: keys.json unknown (not a JSON object)'; Fail 'invalid-index' 'keys.json is not a JSON object' }
    if ((Has $kj 'issued') -and (IsIso $kj.issued)) {
        Note "age: keys.json issued $($kj.issued) ($(AgeOf $kj.issued))"
    } else {
        Note 'age: keys.json unknown (issued is missing or invalid)'
    }

    if (-not (Has $kj 'schema') -or -not (IsInt $kj.schema) -or $kj.schema -lt 1) { Fail 'invalid-index' "$bad schema: missing or not a positive integer" }
    if ($kj.schema -gt $SupportedSchema) { Fail 'schema-too-new' "keys.json schema $($kj.schema) is newer than $SupportedSchema; update the manager" }
    if (-not (Has $kj 'serial') -or -not (IsInt $kj.serial) -or $kj.serial -lt 0) { Fail 'invalid-index' "$bad serial: missing or not a non-negative integer" }
    if (-not (Has $kj 'issued') -or -not (IsIso $kj.issued)) { Fail 'invalid-index' "$bad issued: missing or not an ISO-8601 UTC time (yyyy-MM-ddTHH:mm:ss[.fffffff]Z)" }
    if (-not (Has $kj 'next_release')) { Fail 'invalid-index' "$bad next_release: missing (null or {fingerprint, key})" }
    if ($null -ne $kj.next_release) {
        $problem = NextProblem $kj.next_release $true
        if ($problem) { Fail 'invalid-index' "$bad $problem" }
    }
    if (-not (Has $kj 'endpoints') -or $kj.endpoints -isnot [array]) { Fail 'invalid-index' "$bad endpoints: missing or not an array" }
    if ($kj.endpoints.Count -lt 1 -or $kj.endpoints.Count -gt $MaxEndpoints) { Fail 'invalid-index' "$bad endpoints: $($kj.endpoints.Count) entries; 1 to $MaxEndpoints allowed" }
    $i = 0
    foreach ($e in $kj.endpoints) {
        $problem = EndpointProblem $e
        if ($problem) { Fail 'invalid-index' "$bad endpoints[$i]: $problem" }
        $i++
    }

    $state = ReadState
    $replaced = $true
    if (Has $state 'keys_serial') {
        if ($kj.serial -lt $state.keys_serial) {
            Fail 'serial-rollback' "keys.json serial $($kj.serial) is lower than the last accepted serial $($state.keys_serial)"
        }
        if ($kj.serial -eq $state.keys_serial) { $replaced = $false }
    }
    $next = $null
    if ($null -ne $kj.next_release) { $next = [pscustomobject][ordered]@{ fingerprint = (KeyId $kj.next_release.key); key = $kj.next_release.key.Trim() } }
    Note "endpoints: $($kj.endpoints -join ', ')"
    Note "next-release: $(if ($next) { $next.fingerprint } else { 'none' })"
    if ($replaced) {
        SetState 'keys_serial' $kj.serial
        SetState 'endpoints' @($kj.endpoints)
        SetState 'next_release' $next
        SaveState
        SetNextKey $next
        if ($StateFile) { Note "state: keys_serial = $($kj.serial) in $StateFile (endpoints and next release saved)" }
    } elseif ($StateFile) {
        Note "state: keys_serial = $($kj.serial) unchanged in $StateFile (saved endpoints and next release kept)"
    }
    [pscustomobject]@{ Doc = $kj; Replaced = $replaced }
}

# index.json, steps 1-5; writes index_serial. Returns the parsed index.
function CheckIndexFile([string] $file, [string] $sigFile) {
    # --- 1-2. signature file, key id, minisign verify ----------------------------------------------
    $null = CheckSignature $file $sigFile 'release', 'backup' 'index'

    # --- 3. JSON, schema, fields -------------------------------------------------------------------
    try { $ix = Get-Content -LiteralPath $file -Raw -Encoding utf8 | ConvertFrom-Json -DateKind String -Depth 64 -NoEnumerate }
    catch { Note 'age: unknown (index is not JSON)'; Fail 'invalid-index' 'index is not valid JSON' }
    if ($ix -isnot [Management.Automation.PSCustomObject]) { Note 'age: unknown (index is not a JSON object)'; Fail 'invalid-index' 'index is not a JSON object' }

    if ((Has $ix 'issued') -and (IsIso $ix.issued)) {
        Note "age: index issued $($ix.issued) ($(AgeOf $ix.issued))"
    } else {
        Note 'age: unknown (issued is missing or invalid)'
    }

    if (-not (Has $ix 'schema') -or -not (IsInt $ix.schema) -or $ix.schema -lt 1) { Fail 'invalid-index' 'field schema: missing or not a positive integer' }
    if ($ix.schema -gt $SupportedIndexSchema) { Fail 'schema-too-new' "index schema $($ix.schema) is newer than $SupportedIndexSchema; update the manager" }

    if (-not (Has $ix 'serial') -or -not (IsInt $ix.serial) -or $ix.serial -lt 0) { Fail 'invalid-index' 'field serial: missing or not a non-negative integer' }
    if (-not (Has $ix 'issued') -or -not (IsIso $ix.issued)) { Fail 'invalid-index' 'field issued: missing or not an ISO-8601 UTC time (yyyy-MM-ddTHH:mm:ss[.fffffff]Z)' }
    if (-not (Has $ix 'packages') -or $ix.packages -isnot [array]) { Fail 'invalid-index' 'field packages: missing or not an array' }
    $ids = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $i = 0
    foreach ($p in $ix.packages) {
        $at = "packages[$i]"
        if ($p -isnot [Management.Automation.PSCustomObject]) { Fail 'invalid-index' "field ${at}: not an object" }
        foreach ($f in 'id', 'name', 'kind', 'publisher', 'repo') {
            if (-not (Has $p $f) -or $p.$f -isnot [string] -or -not $p.$f) { Fail 'invalid-index' "field $at.${f}: missing or not a non-empty string" }
        }
        $nid = ConvertTo-ModId $p.id
        if ($nid.Error) { Fail 'invalid-index' "field $at.id: $($nid.Error)" }
        $at = "packages[$($p.id)]"
        if (-not $ids.Add($nid.Id)) { Fail 'invalid-index' "field ${at}: duplicate package id (ids compare after normalizing: $($nid.Id))" }
        if (Has $p 'displayName') {
            $dn = Test-ModDisplayName $p.displayName
            if ($dn) { Fail 'invalid-index' "field $at.displayName: $dn" }
        }
        if ($p.kind -cnotin $Kinds) { Fail 'invalid-index' "field $at.kind: '$($p.kind)' is not one of $($Kinds -join ', ')" }
        # Schema 2: a kind mod package needs both; any package that has one must have it valid.
        $needs = $p.kind -ceq 'mod' -and $ix.schema -ge 2
        if (($needs -or (Has $p 'description')) -and ($de = Test-ModDescription $p.description)) { Fail 'invalid-index' "field $at.$de" }
        if (($needs -or (Has $p 'categories')) -and ($ca = Test-ModCategories $p.categories)) { Fail 'invalid-index' "field $at.$ca" }
        if ($p.repo -cnotmatch $RepoRx) { Fail 'invalid-index' "field $at.repo: not <owner>/<name> (name not . or ..)" }
        if (-not (Has $p 'versions') -or $p.versions -isnot [array]) { Fail 'invalid-index' "field $at.versions: missing or not an array" }
        $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
        $j = 0
        foreach ($v in $p.versions) {
            $vat = "$at.versions[$j]"
            if ($v -isnot [Management.Automation.PSCustomObject]) { Fail 'invalid-index' "field ${vat}: not an object" }
            if (-not (Has $v 'version') -or $v.version -isnot [string] -or $v.version -cnotmatch $SemverRx) {
                Fail 'invalid-index' "field $vat.version: missing or not semver"
            }
            $vat = "$at.versions[$($v.version)]"
            # A dev build (release.ps1 -Dev, base-pack.ps1 -Dev) is never in a catalog (keep in step with index.ps1).
            if ($v.version -cmatch '-dev\.[0-9a-f]{7}\z' -or (Has $v 'devBuild')) { Fail 'dev-build' "refused: $vat is a dev build" }
            if (-not $seen.Add($v.version)) { Fail 'invalid-index' "field ${vat}: duplicate version" }
            if (-not (Has $v 'url') -or $v.url -isnot [string]) { Fail 'invalid-index' "field $vat.url: missing or not a string" }
            if (-not (Has $v 'sha256') -or $v.sha256 -isnot [string] -or $v.sha256 -cnotmatch $ShaRx) { Fail 'invalid-index' "field $vat.sha256: missing or not 64 hex digits" }
            if (-not (Has $v 'size') -or -not (IsInt $v.size) -or $v.size -lt 0) { Fail 'invalid-index' "field $vat.size: missing or not a non-negative integer" }
            if ($p.kind -ceq 'mod' -and ($sc = Test-ModScope $v.scope)) { Fail 'invalid-index' "field $vat.$sc" }
            foreach ($f in 'published', 'installable_after') {
                if ((Has $v $f) -and -not (IsIso $v.$f)) { Fail 'invalid-index' "field $vat.${f}: not an ISO-8601 UTC time" }
            }
            # game.unverified (optional author opt-in, same rule as modid.ps1 Test-ModGameUnverified): only 'allow'.
            if ((Has $v 'game') -and (Has $v.game 'unverified') -and -not ($v.game.unverified -is [string] -and $v.game.unverified -ceq 'allow')) {
                $gv = $v.game.unverified
                $shown = if ($null -eq $gv) { 'null' } elseif ($gv -is [string] -or $gv -is [ValueType]) { "$gv" } else { $gv.GetType().Name }
                if ($shown.Length -gt 40) { $shown = $shown.Substring(0, 40) + '...' }
                Fail 'invalid-index' "field $vat.game.unverified: '$shown' is not 'allow' (leave it out for the default)"
            }
            # Screenshots (any kind, any schema): checked whenever present; their urls in step 5.
            if ((Has $v 'screenshots') -and ($ss = Test-ModScreenshots $v.screenshots)) { Fail 'invalid-index' "field $vat.$ss" }
            # Icon (any kind, any schema): checked whenever present; its url in step 5.
            if ((Has $v 'icon') -and ($ie = Test-ModIcon $v.icon)) { Fail 'invalid-index' "field $vat.$ie" }
            $j++
        }
        $i++
    }

    # --- 4. serial (rollback guard) ----------------------------------------------------------------
    if ($StateFile) {
        $state = ReadState
        if ((Has $state 'index_serial') -and $ix.serial -lt $state.index_serial) {
            Fail 'serial-rollback' "index serial $($ix.serial) is lower than the last accepted serial $($state.index_serial)"
        }
    }

    # --- 5. URLs -----------------------------------------------------------------------------------
    foreach ($p in $ix.packages) {
        foreach ($v in $p.versions) {
            $where = "package $($p.id) version $($v.version)"
            $m = [regex]::Match($v.url, $UrlRx)
            if (-not $m.Success) { Fail 'url-not-allowed' "${where}: url is not https://github.com/<repo>/releases/download/v<version>/<file>: $($v.url)" }
            if ($m.Groups[1].Value -cne $p.repo) { Fail 'url-not-allowed' "${where}: url repo $($m.Groups[1].Value) is not the package repo $($p.repo)" }
            if ($m.Groups[2].Value -cne "v$($v.version)") { Fail 'url-not-allowed' "${where}: url tag $($m.Groups[2].Value) is not v$($v.version)" }
            if ($m.Groups[3].Value -in '.', '..') { Fail 'url-not-allowed' "${where}: url has no file name" }
            $k = 0
            foreach ($shot in $(if (Has $v 'screenshots') { $v.screenshots } else { @() })) {
                $sat = "${where} screenshots[$k]"
                $m = [regex]::Match($shot.url, $UrlRx)
                if (-not $m.Success) { Fail 'url-not-allowed' "${sat}: url is not https://github.com/<repo>/releases/download/v<version>/<file>: $($shot.url)" }
                if ($m.Groups[1].Value -cne $p.repo) { Fail 'url-not-allowed' "${sat}: url repo $($m.Groups[1].Value) is not the package repo $($p.repo)" }
                if ($m.Groups[2].Value -cne "v$($v.version)") { Fail 'url-not-allowed' "${sat}: url tag $($m.Groups[2].Value) is not v$($v.version)" }
                if ($m.Groups[3].Value -notmatch '\.(png|jpe?g)\z') { Fail 'url-not-allowed' "${sat}: url file $($m.Groups[3].Value) is not a .png, .jpg or .jpeg" }
                $k++
            }
            if (Has $v 'icon') {
                $iat = "${where} icon"
                $m = [regex]::Match($v.icon.url, $UrlRx)
                if (-not $m.Success) { Fail 'url-not-allowed' "${iat}: url is not https://github.com/<repo>/releases/download/v<version>/<file>: $($v.icon.url)" }
                if ($m.Groups[1].Value -cne $p.repo) { Fail 'url-not-allowed' "${iat}: url repo $($m.Groups[1].Value) is not the package repo $($p.repo)" }
                if ($m.Groups[2].Value -cne "v$($v.version)") { Fail 'url-not-allowed' "${iat}: url tag $($m.Groups[2].Value) is not v$($v.version)" }
                if ($m.Groups[3].Value -notmatch '\.png\z') { Fail 'url-not-allowed' "${iat}: url file $($m.Groups[3].Value) is not a .png" }
            }
        }
    }

    # The index passed: remember its serial (rollback guard for the next run).
    if ($StateFile) { WriteState 'index_serial' $ix.serial }
    $ix
}

# --- 6. package against the index entry; returns its SHA-256.
function CheckPackageFile($ix) {
    $entry = $ix.packages | Where-Object { (ConvertTo-ModId $_.id).Id -ceq $Id } | ForEach-Object { $_.versions } | Where-Object version -ceq $Version | Select-Object -First 1
    if (-not $entry) { Fail 'error' "package $Id version $Version is not listed in the index" }
    $size = (Get-Item -LiteralPath $Package).Length
    if ($size -ne $entry.size) { Fail 'size-mismatch' "package $Id $Version is $size bytes; the index says $($entry.size)" }
    $h = (Get-FileHash -LiteralPath $Package -Algorithm SHA256).Hash
    if ($h -ne $entry.sha256) { Fail 'hash-mismatch' "package $Id $Version has SHA-256 $($h.ToLowerInvariant()); the index says $($entry.sha256.ToLowerInvariant())" }
    Note "package: $Id $Version matches size $size and SHA-256"
    # A dev build (tools/release/dev-stamp.ps1) carries "devBuild" in its mod.json and is never a release.
    $dev = $null
    try {
        Add-Type -AssemblyName System.IO.Compression.FileSystem -ErrorAction SilentlyContinue
        $zip = [IO.Compression.ZipFile]::OpenRead($Package)
        try {
            foreach ($e in $zip.Entries) {
                if ($e.FullName -cnotmatch '(^|/)Mods/[^/]+/mod\.json$') { continue }
                $rd = [IO.StreamReader]::new($e.Open(), [Text.Encoding]::UTF8)
                try { $txt = $rd.ReadToEnd() } finally { $rd.Dispose() }
                $mj = try { $txt | ConvertFrom-Json -Depth 64 -NoEnumerate } catch { $null }
                if ($mj -is [Management.Automation.PSCustomObject] -and $mj.PSObject.Properties.Name -ccontains 'devBuild') { $dev = $e.FullName }
            }
        } finally { $zip.Dispose() }
    } catch { $null = $_ }   # not a zip (the fixtures' packages are plain bytes): nothing to look inside
    if ($dev) { Fail 'dev-build' "refused: package is a dev build ($dev has devBuild)" }
    $h
}

# revoked.json, steps 7-9; writes revoked_serial. Returns the parsed list.
function CheckRevokedFile([string] $file, [string] $sigFile) {
    # --- 7. revoked list: signature (revoke key only) ----------------------------------------------
    $null = CheckSignature $file $sigFile 'revoke' 'revoked list'

    # --- 8. JSON, schema, fields -------------------------------------------------------------------
    $bad = 'revoked.json field'
    try { $rv = Get-Content -LiteralPath $file -Raw -Encoding utf8 | ConvertFrom-Json -DateKind String -Depth 64 -NoEnumerate }
    catch { Note 'age: revoked list unknown (not JSON)'; Fail 'invalid-index' 'revoked.json is not valid JSON' }
    if ($rv -isnot [Management.Automation.PSCustomObject]) { Note 'age: revoked list unknown (not a JSON object)'; Fail 'invalid-index' 'revoked.json is not a JSON object' }

    if ((Has $rv 'issued') -and (IsIso $rv.issued)) {
        Note "age: revoked list issued $($rv.issued) ($(AgeOf $rv.issued))"
    } else {
        Note 'age: revoked list unknown (issued is missing or invalid)'
    }

    if (-not (Has $rv 'schema') -or -not (IsInt $rv.schema) -or $rv.schema -lt 1) { Fail 'invalid-index' "$bad schema: missing or not a positive integer" }
    if ($rv.schema -gt $SupportedSchema) { Fail 'schema-too-new' "revoked.json schema $($rv.schema) is newer than $SupportedSchema; update the manager" }
    if (-not (Has $rv 'serial') -or -not (IsInt $rv.serial) -or $rv.serial -lt 0) { Fail 'invalid-index' "$bad serial: missing or not a non-negative integer" }
    if (-not (Has $rv 'issued') -or -not (IsIso $rv.issued)) { Fail 'invalid-index' "$bad issued: missing or not an ISO-8601 UTC time (yyyy-MM-ddTHH:mm:ss[.fffffff]Z)" }
    if (-not (Has $rv 'revoked') -or $rv.revoked -isnot [array]) { Fail 'invalid-index' "$bad revoked: missing or not an array" }
    $i = 0
    foreach ($r in $rv.revoked) {
        $at = "revoked[$i]"
        if ($r -isnot [Management.Automation.PSCustomObject]) { Fail 'invalid-index' "$bad ${at}: not an object" }
        foreach ($f in 'id', 'version', 'sha256', 'reason', 'action') {
            if (-not (Has $r $f) -or $r.$f -isnot [string]) { Fail 'invalid-index' "$bad $at.${f}: missing or not a string" }
        }
        $nid = ConvertTo-ModId $r.id
        if ($nid.Error) { Fail 'invalid-index' "$bad $at.id: $($nid.Error)" }
        if ($r.version -cnotmatch $SemverRx) { Fail 'invalid-index' "$bad $at.version: not semver" }
        if ($r.sha256 -cnotmatch $ShaRx) { Fail 'invalid-index' "$bad $at.sha256: not 64 hex digits" }
        if (-not $r.reason -or $r.reason -match '[\p{Cc}\p{Cf}\p{Zl}\p{Zp}]') { Fail 'invalid-index' "$bad $at.reason: empty or has control characters" }
        if ($r.action -cnotin $Actions) { Fail 'invalid-index' "$bad $at.action: '$($r.action)' is not one of $($Actions -join ', ')" }
        $i++
    }

    # --- 9. serial (rollback guard) ----------------------------------------------------------------
    if ($StateFile) {
        $state = ReadState
        if ((Has $state 'revoked_serial') -and $rv.serial -lt $state.revoked_serial) {
            Fail 'serial-rollback' "revoked list serial $($rv.serial) is lower than the last accepted serial $($state.revoked_serial)"
        }
        WriteState 'revoked_serial' $rv.serial
    }
    foreach ($r in $rv.revoked) { Note "revoked: $($r.id) $($r.version) $($r.action): $($r.reason)" }
    $rv
}

# --- 10. is the package revoked?
function CheckRevokedMatch($rv, $h) {
    $hit = $rv.revoked | Where-Object { (ConvertTo-ModId $_.id).Id -ceq $Id -and $_.version -ceq $Version -and $_.sha256 -eq $h } | Select-Object -First 1
    if ($hit) { Fail 'revoked' "package $Id $Version is revoked ($($hit.action)): $($hit.reason)" }
}

# --- fetching ------------------------------------------------------------------------------------
# Retry-After as seconds ($null if absent or unreadable): an integer, or an HTTP date.
function RetrySeconds($v) {
    if ($null -eq $v) { return $null }
    if (IsInt $v) { return [double]$v }
    $n = 0L
    if ([long]::TryParse("$v", [ref] $n)) { return [double]$n }
    $d = [DateTimeOffset]::MinValue
    if ([DateTimeOffset]::TryParse("$v", [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AssumeUniversal, [ref] $d)) {
        return ($d.UtcDateTime - [datetime]::UtcNow).TotalSeconds
    }
    $null
}

# Marks host $hn backed off for Retry-After seconds (else 3600), clamped to 60..86400. Returns the ISO time.
function SetBackoff([string] $hn, $seconds) {
    if ($null -eq $seconds) { $seconds = 3600 }
    $seconds = [math]::Min(86400, [math]::Max(60, $seconds))
    $until = IsoNow ([datetime]::UtcNow.AddSeconds($seconds))
    if (-not ($script:Backoff.Contains($hn) -and (ParseIso $script:Backoff[$hn]) -gt (ParseIso $until))) { $script:Backoff[$hn] = $until }
    $script:BackoffChanged = $true
    $script:Backoff[$hn]
}
function BackedOffUntil([string] $hn) {
    if ($script:Backoff.Contains($hn) -and (ParseIso $script:Backoff[$hn]) -gt [datetime]::UtcNow) { return $script:Backoff[$hn] }
    $null
}

# One GET without redirects: @{ Status; Location; RetryAfter; Bytes } (Bytes only for 2xx, at most $cap).
function TransportGet([string] $u, [long] $cap) {
    if (-not $script:TransportMap.ContainsKey($u)) { Unreach "network error: no route to $u (fixture)" }
    $e = $script:TransportMap[$u]
    if (Has $e 'error') { Unreach "network error: $($e.error) (fixture)" }
    $status = if ((Has $e 'status') -and (IsInt $e.status)) { [int]$e.status } else { 200 }
    $bytes = $null
    if ($status -ge 200 -and $status -le 299) {
        $bytes = [byte[]]@()
        if ((Has $e 'file') -and $e.file) {
            $f = Join-Path $script:TransportDir $e.file
            if ((Get-Item -LiteralPath $f).Length -gt $cap) { Unreach "response from $u is over $cap bytes" }
            $bytes = [IO.File]::ReadAllBytes($f)
        }
    }
    @{ Status = $status; Location = $(if (Has $e 'location') { $e.location }); RetryAfter = $(if (Has $e 'retryAfter') { RetrySeconds $e.retryAfter }); Bytes = $bytes }
}

function HttpGet([string] $u, [long] $cap) {
    if (-not $script:Http) {
        $handler = [Net.Http.HttpClientHandler]::new()
        $handler.AllowAutoRedirect = $false
        $script:Http = [Net.Http.HttpClient]::new($handler)
        $script:Http.Timeout = [TimeSpan]::FromSeconds(30)
        $null = $script:Http.DefaultRequestHeaders.UserAgent.TryParseAdd('nn-catalog-verify/1')
    }
    $cts = [Threading.CancellationTokenSource]::new([TimeSpan]::FromSeconds(30))
    $resp = $null
    try {
        try { $resp = $script:Http.GetAsync($u, [Net.Http.HttpCompletionOption]::ResponseHeadersRead, $cts.Token).GetAwaiter().GetResult() }
        catch { Unreach "network error: $($_.Exception.GetBaseException().Message)" }
        $status = [int]$resp.StatusCode
        $loc = if ($resp.Headers.Location) { $resp.Headers.Location.OriginalString }
        $retry = $null
        if ($resp.Headers.RetryAfter) {
            if ($null -ne $resp.Headers.RetryAfter.Delta) { $retry = $resp.Headers.RetryAfter.Delta.TotalSeconds }
            elseif ($null -ne $resp.Headers.RetryAfter.Date) { $retry = ($resp.Headers.RetryAfter.Date.UtcDateTime - [datetime]::UtcNow).TotalSeconds }
        }
        $bytes = $null
        if ($status -ge 200 -and $status -le 299) {
            $len = $resp.Content.Headers.ContentLength
            if ($null -ne $len -and $len -gt $cap) { Unreach "response from $u is over $cap bytes" }
            try {
                $stream = $resp.Content.ReadAsStreamAsync($cts.Token).GetAwaiter().GetResult()
                $ms = [IO.MemoryStream]::new()
                $buf = [byte[]]::new(81920)
                while (($n = $stream.ReadAsync($buf, 0, $buf.Length, $cts.Token).GetAwaiter().GetResult()) -gt 0) {
                    $ms.Write($buf, 0, $n)
                    if ($ms.Length -gt $cap) { break }
                }
            } catch { Unreach "network error: $($_.Exception.GetBaseException().Message)" }
            if ($ms.Length -gt $cap) { Unreach "response from $u is over $cap bytes" }
            $bytes = $ms.ToArray()
        }
        @{ Status = $status; Location = $loc; RetryAfter = $retry; Bytes = $bytes }
    } finally {
        if ($resp) { $resp.Dispose() }
        $cts.Dispose()
    }
}

# Downloads $u to $dest, following redirects by hand. Returns $false for an allowed 404, $true when
# saved. Throws [Unreachable] or [Reject] url-not-allowed.
function Download([string] $u, [string] $dest, [long] $cap, [bool] $allow404) {
    $cur = $u
    $hops = 0
    while ($true) {
        $hn = HostOf $cur
        $until = BackedOffUntil $hn
        if ($until) { Unreach "$hn is backed off until $until" }
        $r = if ($script:TransportMap) { TransportGet $cur $cap } else { HttpGet $cur $cap }
        $st = $r.Status
        if ($st -ge 200 -and $st -le 299) { [IO.File]::WriteAllBytes($dest, $r.Bytes); return $true }
        if ($st -in 301, 302, 303, 307, 308) {
            if ($hops -ge $MaxRedirects) { Unreach "more than $MaxRedirects redirects fetching $u" }
            if (-not $r.Location) { Unreach "HTTP $st without a Location from $cur" }
            $next = $null
            try { $next = [Uri]::new([Uri] $cur, [string] $r.Location) } catch { Fail 'url-not-allowed' "redirect from $cur to an invalid URL: $($r.Location)" }
            $nh = $next.Host.ToLowerInvariant()
            if ($next.Scheme -cne 'https' -or $nh -notin $script:AllowedHosts) {
                Fail 'url-not-allowed' "redirect from $cur to $($next.AbsoluteUri) is not allowed (https to $($RedirectHosts -join ', ') or a catalog endpoint only)"
            }
            $cur = $next.AbsoluteUri
            $hops++
            continue
        }
        if ($st -eq 404 -and $allow404) { return $false }
        if ($st -in 403, 429) {
            $until = SetBackoff $hn $r.RetryAfter
            Unreach "HTTP $st from $cur; $hn backed off until $until"
        }
        Unreach "HTTP $st from $cur"
    }
}

# Fetches and checks one base into $dir. Returns { Restart; Keys; Ix; Rv }.
function TryBase([string] $base, [string] $dir, $inUse, [bool] $canRestart) {
    $kf = Join-Path $dir 'keys.json'
    $res = [pscustomobject]@{ Restart = $false; Keys = $null; Ix = $null; Rv = $null }
    if (Download "${base}keys.json" $kf $MaxFileBytes $true) {
        $null = Download "${base}keys.json.minisig" "$kf.minisig" $MaxSigBytes $false
        $res.Keys = CheckKeysFile $kf "$kf.minisig"
        if ($canRestart -and $res.Keys.Replaced -and -not (SameList $res.Keys.Doc.endpoints $inUse)) { $res.Restart = $true; return $res }
    }
    $xf = Join-Path $dir 'index.json'
    $rf = Join-Path $dir 'revoked.json'
    $null = Download "${base}index.json" $xf $MaxFileBytes $false
    $null = Download "${base}index.json.minisig" "$xf.minisig" $MaxSigBytes $false
    $revOptional = -not (Has (ReadState) 'revoked_serial')
    $hasRev = Download "${base}revoked.json" $rf $MaxFileBytes $revOptional
    if ($hasRev) { $null = Download "${base}revoked.json.minisig" "$rf.minisig" $MaxSigBytes $false }
    $res.Ix = CheckIndexFile $xf "$xf.minisig"
    if ($hasRev) { $res.Rv = CheckRevokedFile $rf "$rf.minisig" }
    $res
}

# The last verified copy: files present in $dir replace the previous copy; files absent are removed.
function CommitCopy([string] $from) {
    foreach ($n in $CatalogFiles) {
        $src = Join-Path $from $n
        $dst = Join-Path $OutDir $n
        if (Test-Path -LiteralPath $src -PathType Leaf) { Move-Item -LiteralPath $src -Destination $dst -Force }
        elseif (Test-Path -LiteralPath $dst) { Remove-Item -LiteralPath $dst -Force }
    }
}

# Fetch mode. Returns { Ix; Rv; From }.
function RunFetch {
    $script:Defer = $true
    $null = ReadState
    $urlMode = [bool]$Url
    $restarts = 0
    $firstReject = $null
    while ($true) {
        $saved = if (Has (ReadState) 'endpoints') { @((ReadState).endpoints) }
        $inUse = if ($urlMode) { @($Url) } elseif ($saved) { $saved } else { @($BuiltInPrimary) }
        # Each base once; the fallback always last, even when the list names it earlier.
        $cands = [Collections.Generic.List[string]]::new()
        $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        if (-not $urlMode) { $null = $seen.Add($BuiltInFallback) }
        foreach ($b in $inUse) { if ($seen.Add($b)) { $cands.Add($b) } }
        if (-not $urlMode) { $cands.Add($BuiltInFallback) }
        $script:AllowedHosts = @($RedirectHosts) + @($cands | ForEach-Object { HostOf $_ })
        $restart = $false
        foreach ($base in $cands) {
            $until = BackedOffUntil (HostOf $base)
            if ($until) { Note "endpoint: $base skipped (backoff until $until)"; continue }
            $mark = $script:Details.Count
            $snapState = CloneState
            $snapTrust = @($script:Trusted)
            $dir = Join-Path $OutDir ".fetch-$([guid]::NewGuid().ToString('N').Substring(0, 8))"
            $null = New-Item -ItemType Directory -Path $dir
            try {
                $r = TryBase $base $dir $inUse ($restarts -lt $MaxRestarts -and -not $urlMode)
                if ($r.Restart) {
                    $script:Details.Insert($mark, "endpoint: $base ok (keys.json serial $($r.Keys.Doc.serial) moves the endpoints)")
                    # The copy keeps the keys.json whose serial the state now holds.
                    foreach ($n in 'keys.json', 'keys.json.minisig') { Move-Item -LiteralPath (Join-Path $dir $n) -Destination (Join-Path $OutDir $n) -Force }
                    FlushState
                    Note "endpoints: saved $($r.Keys.Doc.endpoints -join ', '); restarting the fetch order"
                    $restarts++
                    $restart = $true
                    break
                }
                $script:Details.Insert($mark, "endpoint: $base ok")
                CommitCopy $dir
                FlushState
                return [pscustomobject]@{ Keys = $r.Keys; Ix = $r.Ix; Rv = $r.Rv; From = $base }
            } catch [Reject] {
                $script:State = $snapState; $script:Trusted = $snapTrust
                $script:Details.RemoveRange($mark, $script:Details.Count - $mark)
                # A usage or environment problem is not the endpoint's fault: stop here.
                if ($_.Exception.Code -eq 'error') { if ($script:BackoffChanged) { FlushState }; throw }
                Note "endpoint: $base rejected ($($_.Exception.Code)): $($_.Exception.Message)"
                if (-not $firstReject) { $firstReject = @{ Code = $_.Exception.Code; Message = "endpoint ${base}: $($_.Exception.Message)" } }
            } catch [Unreachable] {
                $script:State = $snapState; $script:Trusted = $snapTrust
                $script:Details.RemoveRange($mark, $script:Details.Count - $mark)
                Note "endpoint: $base unreachable: $($_.Exception.Message)"
            } catch {
                $script:State = $snapState; $script:Trusted = $snapTrust
                $script:Details.RemoveRange($mark, $script:Details.Count - $mark)
                Note "endpoint: $base unreachable: $($_.Exception.Message)"
            } finally {
                Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue
            }
        }
        if (-not $restart) { break }
    }

    if ($script:BackoffChanged) { FlushState }
    if ($firstReject) { Fail $firstReject.Code $firstReject.Message }
    if ($urlMode) { Fail 'error' "endpoint $Url is unreachable (-Url has no fallback)" }
    $xf = Join-Path $OutDir 'index.json'
    if (-not (Test-Path -LiteralPath $xf -PathType Leaf)) { Fail 'error' "no endpoint reachable and no verified copy in $OutDir" }

    # Only unreachable or skipped bases: verify the last verified copy instead.
    Note "fetch: no endpoint reachable; using the verified copy in $OutDir"
    $script:Defer = $false
    $kf = Join-Path $OutDir 'keys.json'
    $rf = Join-Path $OutDir 'revoked.json'
    $hasRev = Test-Path -LiteralPath $rf -PathType Leaf
    if (-not $hasRev -and (Has (ReadState) 'revoked_serial')) { Fail 'error' "the verified copy in $OutDir has no revoked.json, but a revoked list was accepted before" }
    $kr = if (Test-Path -LiteralPath $kf -PathType Leaf) { CheckKeysFile $kf "$kf.minisig" }
    $ix = CheckIndexFile $xf "$xf.minisig"
    $rv = if ($hasRev) { CheckRevokedFile $rf "$rf.minisig" }
    [pscustomobject]@{ Keys = $kr; Ix = $ix; Rv = $rv; From = $null }
}

$result = $null
try {
    # --- usage and trust roots ---------------------------------------------------------------------
    $fetchMode = $Fetch -or [bool]$Url
    if ($fetchMode) {
        if ($Fetch -and $Url) { Fail 'error' '-Fetch and -Url do not go together' }
        if ($Index -or $Revoked -or $Keys -or $Signature -or $RevokedSignature -or $KeysSignature) {
            Fail 'error' '-Fetch and -Url do not combine with -Index, -Revoked or -Keys (or their signatures)'
        }
        if (-not $OutDir) { Fail 'error' '-Fetch and -Url need -OutDir' }
        if ($Url) {
            $problem = EndpointProblem $Url
            if ($problem) { Fail 'error' "-Url: $problem" }
        }
        $OutDir = FullPath $OutDir
        if (Test-Path -LiteralPath $OutDir -PathType Leaf) { Fail 'error' "-OutDir is a file: $OutDir" }
        if ($Transport) {
            if (-not (Test-Path -LiteralPath $Transport -PathType Leaf)) { Fail 'error' "transport file not found: $Transport" }
            $Transport = FullPath $Transport
            try { $tj = Get-Content -LiteralPath $Transport -Raw | ConvertFrom-Json -DateKind String -Depth 16 -NoEnumerate }
            catch { Fail 'error' "transport file is not JSON: $Transport" }
            if ($tj -isnot [Management.Automation.PSCustomObject]) { Fail 'error' "transport file is not a JSON object: $Transport" }
            $script:TransportMap = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::Ordinal)
            foreach ($p in $tj.PSObject.Properties) { $script:TransportMap[$p.Name] = $p.Value }
            $script:TransportDir = Split-Path $Transport
        }
    } else {
        if ($OutDir) { Fail 'error' '-OutDir needs -Fetch or -Url' }
        if ($Transport) { Fail 'error' '-Transport needs -Fetch or -Url' }
        if (-not $Index -and -not $Revoked -and -not $Keys) { Fail 'error' 'pass -Index, -Revoked or both (or -Keys, -Fetch, -Url)' }
    }
    if ($Keys) {
        if (-not (Test-Path -LiteralPath $Keys -PathType Leaf)) { Fail 'error' "keys.json not found: $Keys" }
        $Keys = FullPath $Keys
        if (-not $KeysSignature) { $KeysSignature = "$Keys.minisig" }
        $KeysSignature = FullPath $KeysSignature
    } elseif ($KeysSignature) { Fail 'error' '-KeysSignature needs -Keys' }
    if ($Index) {
        if (-not (Test-Path -LiteralPath $Index -PathType Leaf)) { Fail 'error' "index not found: $Index" }
        $Index = FullPath $Index
        if (-not $Signature) { $Signature = "$Index.minisig" }
        $Signature = FullPath $Signature
    } elseif ($Signature) { Fail 'error' '-Signature needs -Index' }
    if ($Revoked) {
        if (-not (Test-Path -LiteralPath $Revoked -PathType Leaf)) { Fail 'error' "revoked list not found: $Revoked" }
        $Revoked = FullPath $Revoked
        if (-not $RevokedSignature) { $RevokedSignature = "$Revoked.minisig" }
        $RevokedSignature = FullPath $RevokedSignature
    } elseif ($RevokedSignature) { Fail 'error' '-RevokedSignature needs -Revoked' }
    if ($Package -or $Id -or $Version) {
        if (-not ($Package -and $Id -and $Version)) { Fail 'error' '-Package, -Id and -Version go together' }
        $nid = ConvertTo-ModId $Id
        if ($nid.Error) { Fail 'error' "-Id: $($nid.Error)" }
        $Id = $nid.Id
        if (-not $Index -and -not $fetchMode) { Fail 'error' '-Package, -Id and -Version need -Index (or -Fetch, -Url)' }
        if (-not (Test-Path -LiteralPath $Package -PathType Leaf)) { Fail 'error' "package not found: $Package" }
        $Package = FullPath $Package
    }
    if ($StateFile) { $StateFile = FullPath $StateFile }

    if ($TrustedKeys) {
        if (-not (Test-Path -LiteralPath $TrustedKeys -PathType Leaf)) { Fail 'error' "trusted keys file not found: $TrustedKeys" }
        $TrustedKeys = FullPath $TrustedKeys
        try { $trustList = @(Get-Content -LiteralPath $TrustedKeys -Raw | ConvertFrom-Json) }
        catch { Fail 'error' "trusted keys file is not JSON: $TrustedKeys" }
        Note "trust: $TrustedKeys (override)"
    } else {
        $trustList = @($BuiltInKeys)
        Note "trust: built-in ($($trustList.Count) keys)"
    }
    $keyIds = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $script:Trusted = @(foreach ($k in $trustList) {
        if ($k -is [hashtable]) { $k = [pscustomobject]$k }
        $role = if (Has $k 'role') { $k.role }
        if ($role -cnotin 'release', 'backup', 'revoke') { Fail 'error' "trusted key has a bad role: $role" }
        $kid = if ((Has $k 'key') -and $k.key -is [string]) { KeyId $k.key }
        if (-not $kid) { Fail 'error' "trusted key '$($k.name)' is not a minisign public key" }
        if (-not $keyIds.Add($kid)) { Fail 'error' "trusted key id $kid is listed more than once" }
        [pscustomobject]@{ Role = $role; Name = "$($k.name)"; Key = $k.key.Trim(); Id = $kid }
    })
    # The next release key accepted from an earlier keys.json. A state file that can't be read is
    # reported where the checks first need it, as before.
    if ($StateFile) {
        try { $st = ReadState } catch [Reject] { $st = $null; $script:StateRead = $false; $script:State = $null; $script:Backoff = [ordered]@{} }
        if ((Has $st 'next_release') -and $null -ne $st.next_release) { SetNextKey $st.next_release }
    }
    if ($script:TransportMap) { Note "transport: $Transport (fixture)" }

    $ix = $null
    $rv = $null
    $hash = $null
    $from = $null
    if ($fetchMode) {
        if (-not (Test-Path -LiteralPath $OutDir)) { $null = New-Item -ItemType Directory -Path $OutDir }
        $f = RunFetch
        $kr = $f.Keys
        $ix = $f.Ix
        $rv = $f.Rv
        $from = if ($f.From) { " from $($f.From)" } else { " (verified copy in $OutDir)" }
        if ($Package) {
            $hash = CheckPackageFile $ix
            if ($rv) { CheckRevokedMatch $rv $hash }
        }
    } else {
        $kr = if ($Keys) { CheckKeysFile $Keys $KeysSignature }
        if ($Index) {
            $ix = CheckIndexFile $Index $Signature
            if ($Package) { $hash = CheckPackageFile $ix }
        }
        if ($Revoked) {
            $rv = CheckRevokedFile $Revoked $RevokedSignature
            if ($Package) { CheckRevokedMatch $rv $hash }
        }
    }

    $what = @()
    if ($kr) { $what += "keys.json serial $($kr.Doc.serial)" }
    if ($ix) { $what += "index serial $($ix.serial)" }
    if ($rv) { $what += "revoked list serial $($rv.serial)" }
    $result = @('ok', "$($what -join ' and ') verified$from")
} catch [Reject] {
    $result = @($_.Exception.Code, $_.Exception.Message)
} catch [Unreachable] {
    $result = @('error', "unexpected failure: $($_.Exception.Message)")
} catch {
    $result = @('error', "unexpected failure: $($_.Exception.Message)")
}
if ($script:Http) { $script:Http.Dispose() }
Finish $result[0] $result[1]
