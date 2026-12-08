<#
.SYNOPSIS
  Mod id helpers for the release tools (distribution story 13; _bmad-output/specs/spec-distribution-v0/mod-ids.md).
  Dot-source it: . (Join-Path $PSScriptRoot 'modid.ps1')

  The block between "# BEGIN modid" and "# END modid" is the id normalizer and the displayName, scope, description and
  categories checks ($ModScopes, $ModCategories), and the screenshot bounds with the caption and index-form checks
  ($ModScreenshot*, Test-ModCaption, Test-ModScreenshots), and the icon bounds with the index-form check ($ModIcon*,
  Test-ModIcon). verify.ps1 and base-pack/Install-NNMods.ps1 run as
  standalone copies, so they carry a byte-identical copy of the block;
  tests/run-modid-tests.ps1 and base-pack.ps1 fail when a copy drifts. Nucleus's lua/pkg/modid.lua implements the same
  rule; both run the cases in tests/modid-cases.json. Keep the block ASCII and runnable on Windows PowerShell 5.1.

  Outside the block (release tools only):
    Get-ModPart <normalized id>                  -> the mod part (after the last dot)
    Test-ModIdOwner -Id -Repo [-Installer]       -> $null when <owner>/<name> owns the id, else a message
    Get-Ue4ssBuiltinMods -BaseJson <base.json>   -> the folder names the pinned UE4SS zip ships under ue4ss/Mods/
    Test-ModJson -Mod <parsed mod.json> -Builtins <names> [-TagVersion <x.y.z>] [-Root <repo folder>]
                                                 -> @{ Errors = <messages>; DependsOn = <normalized entries>;
                                                       Screenshots = <checked files, with -Root>;
                                                       Icon = <checked icon file, with -Root, or $null> }
    Get-ModImageInfo -Path <file> [-MaxBytes <n>] -> @{ Error; Format = 'png'|'jpeg'; Width; Height; Size; Bytes }
    Test-ModScreenshotFiles / Test-ModIconFile   -> the mod.json screenshots / icon form, and the files with -Root
    Test-ModMap <mod> / Test-ModMapPackage       -> the mod.json map block (in the block below), and its credits file in the built package folder
    Test-ModRepoPathForm, Find-ModRepoFile       -> the repo-relative path rule and the link-free walk both use
    $SemverRx, $NameRx, $PinnedUe4ss             -> the mod.json rules' constants

  The mod.json rules exist once, here: release.ps1 refuses on the first error, and the public CI repo
  (NuclearNightmare-Community/ci, a byte copy of this file written by tools/ci/sync.ps1) lists them all.
#>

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

# Get-ModPart 'owner.mod' -> 'mod': everything after the last dot of a normalized id.
function Get-ModPart {
    param([Parameter(Mandatory)] [string] $Id)
    return $Id.Substring($Id.LastIndexOf('.') + 1)
}

# Test-ModIdOwner -Id <id> -Repo <owner>/<name> [-Installer] -> $null when the repo owns the id (mod-ids.md,
# "Ownership"): the namespace equals the repo owner and the mod part equals the repo name (both case-insensitive), or
# with -Installer, '<repo name>-installer'. Otherwise a message naming the id and the repo.
function Test-ModIdOwner {
    param([AllowNull()] [object] $Id, [AllowNull()] [object] $Repo, [switch] $Installer)
    $n = ConvertTo-ModId $Id
    if ($n.Error) { return "id: $($n.Error)" }
    if ($Repo -isnot [string] -or $Repo -cnotmatch '\A([A-Za-z0-9-]+)/([A-Za-z0-9._-]+)\z') {
        return "repo must be <owner>/<name> on GitHub, for id '$($n.Id)'"
    }
    # ASCII only (the pattern above), so ToLowerInvariant can't map a non-ASCII letter onto an ASCII one.
    $owner = $Matches[1].ToLowerInvariant()
    $name = $Matches[2].ToLowerInvariant()
    $dot = $n.Id.LastIndexOf('.')
    $ns = $n.Id.Substring(0, $dot)
    $part = $n.Id.Substring($dot + 1)
    $want = if ($Installer) { "$name-installer" } else { $name }
    if ($ns -cne $owner -or $part -cne $want) {
        $rule = if ($Installer) { "an installer's id must be <repo owner>.<repo name>-installer" } else { 'an id must be <repo owner>.<repo name>' }
        return "repo '$Repo' does not own id '$($n.Id)' ($rule, case-insensitive)"
    }
    return $null
}

# Get-Ue4ssBuiltinMods -BaseJson base-pack/base.json -> the folder names under ue4ss/Mods/ among base.json's
# ue4ss.files keys (recorded from the pinned UE4SS zip; includes 'shared'). Released mods may not depend on them.
function Get-Ue4ssBuiltinMods {
    param([Parameter(Mandatory)] [string] $BaseJson)
    $base = Get-Content -LiteralPath $BaseJson -Raw | ConvertFrom-Json
    $names = [Collections.Generic.List[string]]::new()
    foreach ($k in $base.ue4ss.files.PSObject.Properties.Name) {
        if ($k -cmatch '\Aue4ss/Mods/([^/]+)/' -and -not $names.Contains($Matches[1])) { $names.Add($Matches[1]) }
    }
    return , $names.ToArray()
}

# mod.json rules (AGENTS.md "Conventions"; release.ps1 and the CI repo's check.ps1 both use them).
$SemverRx = '^(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)(-[0-9A-Za-z.-]+)?(\+[0-9A-Za-z.-]+)?\z'
$NameRx = '^[A-Za-z0-9][A-Za-z0-9_-]*\z'
$PinnedUe4ss = 'v3.0.1-1181-g83330635'

# Get-ModImageInfo -Path <file> [-MaxBytes <n>] -> @{ Error = $null; Format = 'png'|'jpeg'; Width; Height; Size;
# Bytes = byte[] }, or @{ Error = '<problem>' }. The size is checked (1 to -MaxBytes, default $ModScreenshotMaxBytes)
# before any byte is read. PNG: the signature then an IHDR chunk; JPEG: SOI, then segments up to a baseline (C0) or
# progressive (C2) SOF marker with 8-bit precision. Never throws; the caller checks links and the extension.
function Get-ModImageInfo {
    param([Parameter(Mandatory)] [string] $Path, [long] $MaxBytes = $ModScreenshotMaxBytes)
    try {
        $item = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
        if ($item.PSIsContainer) { return @{ Error = 'is a folder, not a file' } }
        $size = [long] $item.Length
        if ($size -lt 1 -or $size -gt $MaxBytes) { return @{ Error = "must be 1 to $MaxBytes bytes (has $size)" } }
        $b = [IO.File]::ReadAllBytes($item.FullName)
    } catch { return @{ Error = "cannot be read ($($_.Exception.Message))" } }
    if ([long] $b.Length -ne $size) { return @{ Error = 'changed while being read' } }
    $u16 = { param([int] $at) ([int] $b[$at] * 256) + [int] $b[$at + 1] }
    $png = [byte[]] (0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A)
    $isPng = $b.Length -ge 8
    for ($i = 0; $isPng -and $i -lt 8; $i++) { if ($b[$i] -ne $png[$i]) { $isPng = $false } }
    if ($isPng) {
        # Chunk length 13, type IHDR, then width and height as big-endian 32-bit numbers.
        if ($b.Length -lt 24 -or (& $u16 8) -ne 0 -or (& $u16 10) -ne 13 -or $b[12] -ne 0x49 -or $b[13] -ne 0x48 -or
            $b[14] -ne 0x44 -or $b[15] -ne 0x52) { return @{ Error = 'is not a valid PNG (no IHDR chunk after the signature)' } }
        $w = [long] (& $u16 16) * 65536 + (& $u16 18)
        $h = [long] (& $u16 20) * 65536 + (& $u16 22)
        return @{ Error = $null; Format = 'png'; Width = $w; Height = $h; Size = $size; Bytes = $b }
    }
    if ($b.Length -ge 4 -and $b[0] -eq 0xFF -and $b[1] -eq 0xD8) {
        $i = 2
        while ($i + 1 -lt $b.Length) {
            if ($b[$i] -ne 0xFF) { return @{ Error = 'is not a valid JPEG (a segment does not start with a marker)' } }
            $m = $b[$i + 1]
            if ($m -eq 0xFF) { $i++; continue }                                          # fill byte
            if ($m -eq 0x01 -or ($m -ge 0xD0 -and $m -le 0xD7)) { $i += 2; continue }   # markers without a length
            if ($m -eq 0xD9 -or $m -eq 0xDA) { break }                                   # image or scan before any SOF
            if ($i + 3 -ge $b.Length) { break }
            $len = & $u16 ($i + 2)
            if ($len -lt 2) { return @{ Error = 'is not a valid JPEG (a segment length is below 2)' } }
            if ($m -ge 0xC0 -and $m -le 0xCF -and $m -ne 0xC4 -and $m -ne 0xC8 -and $m -ne 0xCC) {
                if ($m -ne 0xC0 -and $m -ne 0xC2) { return @{ Error = 'is a JPEG kind other than baseline or progressive (extended, lossless or arithmetic-coded)' } }
                if ($len -lt 8 -or $i + 8 -ge $b.Length) { return @{ Error = 'is not a valid JPEG (its SOF segment is cut short)' } }
                if ($b[$i + 4] -ne 8) { return @{ Error = "is a $($b[$i + 4])-bit JPEG; only 8-bit baseline or progressive JPEGs are allowed" } }
                $h = [long] (& $u16 ($i + 5))
                $w = [long] (& $u16 ($i + 7))
                return @{ Error = $null; Format = 'jpeg'; Width = $w; Height = $h; Size = $size; Bytes = $b }
            }
            $i += 2 + $len
        }
        return @{ Error = 'is not a valid JPEG (no SOF marker before the image data)' }
    }
    return @{ Error = 'is neither a PNG nor a JPEG' }
}

# Get-ModShownPath <path> -> the path for a message, cut to 60 characters plus '...'.
function Get-ModShownPath {
    param([AllowEmptyString()] [string] $File)
    if ($File.Length -gt 60) { return $File.Substring(0, 60) + '...' }
    return $File
}

# Test-ModRepoPathForm <path> -> $true when the path is repo-relative: / separators, each segment [A-Za-z0-9._-]+ and
# not ending in a dot (so never . or ..; Windows drops a trailing dot, which would let two spellings name one file).
# The caller checks the length (1 to 200 characters) and the extension.
function Test-ModRepoPathForm {
    param([AllowEmptyString()] [string] $File)
    $badSeg = @($File.Split('/') | Where-Object { $_ -cnotmatch '\A[A-Za-z0-9._-]+\z' -or $_.EndsWith('.') })
    return $badSeg.Count -eq 0
}

# Find-ModRepoFile -Root <repo folder> -File <path passing Test-ModRepoPathForm> -> @{ Path = <full path>; Problem =
# $null } for a regular file under the root with no link (reparse point) anywhere on its path, else @{ Problem =
# '<problem>' }. Walks the path one segment at a time, so a link anywhere on it is seen.
function Find-ModRepoFile {
    param([Parameter(Mandatory)] [string] $Root, [Parameter(Mandatory)] [string] $File)
    $segs = $File.Split('/')
    $cur = $Root
    $it = $null
    for ($k = 0; $k -lt $segs.Count; $k++) {
        $cur = Join-Path $cur $segs[$k]
        $it = Get-Item -LiteralPath $cur -Force -ErrorAction SilentlyContinue
        if (-not $it) { return @{ Problem = 'is not in the repo' } }
        if ($it.Attributes -band [IO.FileAttributes]::ReparsePoint) { return @{ Problem = "is a link (at $(($segs[0..$k]) -join '/'))" } }
        if ($k -lt $segs.Count - 1 -and -not $it.PSIsContainer) { return @{ Problem = "is not in the repo ($(($segs[0..$k]) -join '/') is a file)" } }
    }
    if ($it.PSIsContainer) { return @{ Problem = 'is a folder, not a file' } }
    return @{ Path = $cur; Problem = $null }
}

# Test-ModScreenshotFiles <mod.json screenshots> [-Root <repo folder>] -> @{ Errors; Files }: the mod.json form
# (an array of 0-$ModScreenshotMax objects {file, caption}; file a repo-relative path with / separators, segments
# [A-Za-z0-9._-]+ and not . or .., at most 200 characters, ending .png, .jpg or .jpeg in any case, no file listed
# twice in any case; caption Test-ModCaption) and, with -Root, each file: a regular file under the root with no link
# on its path, Get-ModImageInfo's checks, content matching the extension, width and height within the bounds.
# Files: @{ File; Caption; Ext = 'png'|'jpg'; Format; Width; Height; Size; Bytes } per file that passed (with -Root).
function Test-ModScreenshotFiles {
    param([AllowNull()] [object] $Screenshots, [string] $Root)
    $errors = [Collections.Generic.List[string]]::new()
    $files = [Collections.Generic.List[object]]::new()
    $out = { @{ Errors = $errors.ToArray(); Files = $files.ToArray() } }
    if ($Screenshots -isnot [array]) { $errors.Add('mod.json field screenshots: not an array'); return & $out }
    if ($Screenshots.Count -gt $ModScreenshotMax) {
        $errors.Add("mod.json field screenshots: must list at most $ModScreenshotMax (has $($Screenshots.Count))"); return & $out
    }
    $seen = @()
    for ($i = 0; $i -lt $Screenshots.Count; $i++) {
        $s = $Screenshots[$i]
        $at = "mod.json field screenshots[$i]"
        if ($s -isnot [Management.Automation.PSCustomObject]) { $errors.Add("${at}: not an object {file, caption}"); continue }
        $names = @($s.PSObject.Properties | ForEach-Object { $_.Name })
        $f = if ($names -ccontains 'file') { $s.file } else { $null }
        if ($f -isnot [string] -or $f.Length -lt 1 -or $f.Length -gt 200) { $errors.Add("$at.file: missing or not a string of 1 to 200 characters"); continue }
        $shown = Get-ModShownPath $f
        if (-not (Test-ModRepoPathForm $f)) {
            $errors.Add("$at.file: '$shown' is not a repo-relative path of [A-Za-z0-9._-] segments joined by / (no segment ending in a dot, such as . or ..)"); continue
        }
        if ($f -notmatch '\.(png|jpe?g)\z') { $errors.Add("$at.file: '$shown' does not end in .png, .jpg or .jpeg"); continue }
        $named = $Matches[1]
        $ext = if ($named.ToLowerInvariant() -ceq 'png') { 'png' } else { 'jpg' }
        if ($seen -contains $f.ToLowerInvariant()) { $errors.Add("$at.file: '$shown' is listed more than once"); continue }
        $seen += $f.ToLowerInvariant()
        $cap = if ($names -ccontains 'caption') { $s.caption } else { $null }
        $ce = Test-ModCaption $cap
        if ($ce) { $errors.Add("$at.$ce"); continue }
        if (-not $Root) { continue }
        $found = Find-ModRepoFile -Root $Root -File $f
        if ($found.Problem) { $errors.Add("$at.file: '$shown' $($found.Problem)"); continue }
        $img = Get-ModImageInfo -Path $found.Path
        if ($img.Error) { $errors.Add("$at.file: '$shown' $($img.Error)"); continue }
        $want = if ($ext -ceq 'png') { 'png' } else { 'jpeg' }
        if ($img.Format -cne $want) { $errors.Add("$at.file: '$shown' holds a $($img.Format.ToUpperInvariant()) image but is named .$named"); continue }
        if ($img.Width -lt $ModScreenshotMinWidth -or $img.Width -gt $ModScreenshotMaxWidth -or
            $img.Height -lt $ModScreenshotMinHeight -or $img.Height -gt $ModScreenshotMaxHeight) {
            $errors.Add("$at.file: '$shown' is $($img.Width)x$($img.Height) pixels; $($ModScreenshotMinWidth)x$ModScreenshotMinHeight to $($ModScreenshotMaxWidth)x$ModScreenshotMaxHeight allowed")
            continue
        }
        $files.Add(@{ File = $f; Caption = $cap; Ext = $ext; Format = $img.Format; Width = $img.Width; Height = $img.Height
                Size = $img.Size; Bytes = $img.Bytes })
    }
    return & $out
}

# Test-ModIconFile <mod.json icon> [-Root <repo folder>] -> @{ Error; Icon }: the mod.json form (a repo-relative path
# with Test-ModRepoPathForm's rules, 1 to 200 characters, ending .png in any case) and, with -Root, the file: a regular
# file under the root with no link on its path (Find-ModRepoFile), 1 to $ModIconMaxBytes bytes (checked before
# reading), a PNG (signature + IHDR), square, $ModIconMinSize to $ModIconMaxSize pixels a side.
# Error: "mod.json field icon: <problem>" or $null; Icon: @{ File; Width; Height; Size; Bytes } when the file passed
# (with -Root), else $null.
function Test-ModIconFile {
    param([AllowNull()] [object] $Icon, [string] $Root)
    $at = 'mod.json field icon'
    if ($Icon -isnot [string] -or $Icon.Length -lt 1 -or $Icon.Length -gt 200) {
        return @{ Error = "${at}: not a string of 1 to 200 characters"; Icon = $null }
    }
    $shown = Get-ModShownPath $Icon
    if (-not (Test-ModRepoPathForm $Icon)) {
        return @{ Error = "${at}: '$shown' is not a repo-relative path of [A-Za-z0-9._-] segments joined by / (no segment ending in a dot, such as . or ..)"; Icon = $null }
    }
    if ($Icon -notmatch '\.png\z') { return @{ Error = "${at}: '$shown' does not end in .png"; Icon = $null } }
    if (-not $Root) { return @{ Error = $null; Icon = $null } }
    $found = Find-ModRepoFile -Root $Root -File $Icon
    if ($found.Problem) { return @{ Error = "${at}: '$shown' $($found.Problem)"; Icon = $null } }
    $img = Get-ModImageInfo -Path $found.Path -MaxBytes $ModIconMaxBytes
    if ($img.Error) { return @{ Error = "${at}: '$shown' $($img.Error)"; Icon = $null } }
    if ($img.Format -cne 'png') { return @{ Error = "${at}: '$shown' holds a $($img.Format.ToUpperInvariant()) image but must be a PNG"; Icon = $null } }
    if ($img.Width -ne $img.Height -or $img.Width -lt $ModIconMinSize -or $img.Width -gt $ModIconMaxSize) {
        return @{ Error = "${at}: '$shown' is $($img.Width)x$($img.Height) pixels; a square from $($ModIconMinSize)x$ModIconMinSize to $($ModIconMaxSize)x$ModIconMaxSize allowed"; Icon = $null }
    }
    return @{ Error = $null; Icon = @{ File = $Icon; Width = $img.Width; Height = $img.Height; Size = $img.Size; Bytes = $img.Bytes } }
}

# Test-ModMapPackage -Mod <parsed mod.json with a map block> -PackageDir <the built Mods/<Name>/ folder> -> string[]
# of messages, none when the credits file is good: map.credits names a regular file inside the folder with no link on
# its path (Find-ModRepoFile), 1 to $ModMapCreditsMaxBytes bytes. Run it after Test-ModMap passed (the path form is
# assumed); the folder is the package's, since credits live in the package, not the repo (so Mod Manager shows them offline).
function Test-ModMapPackage {
    param([AllowNull()] [object] $Mod, [Parameter(Mandatory)] [string] $PackageDir)
    $cr = $Mod.map.credits
    $shown = Get-ModShownPath $cr
    $at = "mod.json field map.credits: '$shown'"
    $found = Find-ModRepoFile -Root $PackageDir -File $cr
    if ($found.Problem) { return @("$at $($found.Problem); credits live in the package folder Mods/$($Mod.name)/") }
    $len = (Get-Item -LiteralPath $found.Path -Force).Length
    if ($len -lt 1 -or $len -gt $ModMapCreditsMaxBytes) { return @("$at must be 1 to $ModMapCreditsMaxBytes bytes (has $len)") }
    return @()
}

# Test-ModGameUnverified $x -> $null when $x is the string 'allow' (case-sensitive), else
#   "game.unverified: '<x>' is not 'allow' (leave it out for the default)". Call it only when the field is present
# (a present null is refused). Outside the '# BEGIN modid' block on purpose: the block is copied byte for byte into
# verify.ps1 and base-pack/Install-NNMods.ps1; verify.ps1 applies the same rule inline (keep them in step).
function Test-ModGameUnverified {
    param([AllowNull()] $Value)
    if ($Value -is [string] -and $Value -ceq 'allow') { return $null }
    $shown = if ($null -eq $Value) { 'null' } elseif ($Value -is [string] -or $Value -is [ValueType]) { "$Value" } else { $Value.GetType().Name }
    if ($shown.Length -gt 40) { $shown = $shown.Substring(0, 40) + '...' }
    return "game.unverified: '$shown' is not 'allow' (leave it out for the default)"
}

# Test-ModJson -Mod <parsed mod.json> -Builtins <UE4SS built-in mod names> [-TagVersion <version>] [-Root <folder>]
#   -> @{ Errors = string[]; DependsOn = object[]; Screenshots = object[]; Icon = hashtable or $null }
# Every rule release.ps1 applies to a mod.json (release-process.md, mod-ids.md), in the order errors are added:
# id, name, version and ue4ss present as non-empty strings; id through the normalizer; name; version semver (and
# = -TagVersion when given); scope; game {version, build}; ue4ss = the pinned build; optional displayName;
# description and categories (spec-mod-manager-v2 categories.md); optional screenshots (Test-ModScreenshotFiles; the
# files themselves only with -Root, the folder mod.json's paths are relative to); optional icon (Test-ModIconFile,
# the file likewise only with -Root); dependsOn an array of {id, version}
# where no id names a UE4SS built-in mod (matched by folder name in any case, before the normalizer, so the message
# is specific) and every id normalizes. release.ps1 refuses on the first; a field that already failed isn't checked
# again. DependsOn holds each entry with its id normalized (other fields kept), for the entries that passed;
# Screenshots the checked files (Test-ModScreenshotFiles' Files, with -Root); Icon the checked icon file
# (Test-ModIconFile's Icon, with -Root), else $null.
function Test-ModJson {
    param([AllowNull()] [object] $Mod, [AllowNull()] [AllowEmptyCollection()] [string[]] $Builtins = @(), [string] $TagVersion,
        [string] $Root)
    $errors = [Collections.Generic.List[string]]::new()
    $deps = [Collections.Generic.List[object]]::new()
    $shots = @()
    $icon = $null
    $isObj = { param($o) $o -is [Management.Automation.PSCustomObject] }
    $has = { param($o, [string] $n) (& $isObj $o) -and $o.PSObject.Properties.Name -ccontains $n }
    if (-not (& $isObj $Mod)) {
        $errors.Add('mod.json is not a JSON object')
        return @{ Errors = $errors.ToArray(); DependsOn = $deps.ToArray(); Screenshots = $shots; Icon = $icon }
    }
    $bad = @{}
    foreach ($f in 'id', 'name', 'version', 'ue4ss') {
        if (-not (& $has $Mod $f) -or $Mod.$f -isnot [string] -or -not $Mod.$f) {
            $errors.Add("mod.json field ${f}: missing or not a non-empty string"); $bad[$f] = $true
        }
    }
    if (-not $bad['id']) {
        $nid = ConvertTo-ModId $Mod.id
        if ($nid.Error) { $errors.Add("mod.json field id: '$($Mod.id)': $($nid.Error)") }
    }
    if (-not $bad['name'] -and $Mod.name -cnotmatch $NameRx) { $errors.Add("mod.json field name: '$($Mod.name)' is not [A-Za-z0-9][A-Za-z0-9_-]*") }
    if (-not $bad['version']) {
        if ($Mod.version -cnotmatch $SemverRx) { $errors.Add("mod.json field version: '$($Mod.version)' is not semver") }
        elseif ($TagVersion -and $Mod.version -cne $TagVersion) {
            $errors.Add("mod.json version $($Mod.version) does not match tag v$TagVersion (version $TagVersion)")
        }
    }
    $sc = Test-ModScope $Mod.scope
    if ($sc) { $errors.Add("mod.json field $sc") }
    $g = $Mod.game
    if (-not (& $has $Mod 'game') -or -not (& $isObj $g) -or -not (& $has $g 'version') -or -not (& $has $g 'build') -or
        $g.version -isnot [string] -or $g.build -isnot [string] -or -not $g.version -or -not $g.build) {
        $errors.Add('mod.json field game: missing or not {version, build} non-empty strings')
    } elseif (& $has $g 'unverified') {
        $gu = Test-ModGameUnverified $g.unverified
        if ($gu) { $errors.Add("mod.json field $gu") }
    }
    if (-not $bad['ue4ss'] -and $Mod.ue4ss -cne $PinnedUe4ss) { $errors.Add("mod.json field ue4ss: '$($Mod.ue4ss)' is not the pinned $PinnedUe4ss") }
    if (& $has $Mod 'displayName') {
        $dn = Test-ModDisplayName $Mod.displayName
        if ($dn) { $errors.Add("mod.json field displayName: $dn") }
    }
    $de = Test-ModDescription $Mod.description
    if ($de) { $errors.Add("mod.json field $de") }
    $ca = Test-ModCategories $Mod.categories
    if ($ca) { $errors.Add("mod.json field $ca") }
    if (& $has $Mod 'screenshots') {
        $sf = Test-ModScreenshotFiles $Mod.screenshots -Root $Root
        foreach ($e in $sf.Errors) { $errors.Add($e) }
        $shots = $sf.Files
    }
    if (& $has $Mod 'icon') {
        $if = Test-ModIconFile $Mod.icon -Root $Root
        if ($if.Error) { $errors.Add($if.Error) }
        $icon = $if.Icon
    }
    if (& $has $Mod 'map') {
        foreach ($e in @(Test-ModMap $Mod)) { $errors.Add($e) }
    }
    if (-not (& $has $Mod 'dependsOn') -or $Mod.dependsOn -isnot [array]) {
        $errors.Add('mod.json field dependsOn: missing or not an array')
    } else {
        $k = 0
        foreach ($d in $Mod.dependsOn) {
            $at = "mod.json field dependsOn[$k]"
            $k++
            if (-not (& $isObj $d) -or -not (& $has $d 'id') -or $d.id -isnot [string] -or
                -not (& $has $d 'version') -or $d.version -isnot [string]) { $errors.Add("${at}: not an object with string id and version"); continue }
            $hit = $Builtins | Where-Object { $_ -eq $d.id } | Select-Object -First 1
            if ($hit) { $errors.Add("${at}: '$($d.id)' is the UE4SS built-in mod $hit; UE4SS always ships it, so a released mod doesn't list it"); continue }
            $dn2 = ConvertTo-ModId $d.id
            if ($dn2.Error) { $errors.Add("${at}.id: '$($d.id)': $($dn2.Error)"); continue }
            $copy = [ordered]@{}
            foreach ($pr in $d.PSObject.Properties) { $copy[$pr.Name] = if ($pr.Name -ceq 'id') { $dn2.Id } else { $pr.Value } }
            $deps.Add([pscustomobject]$copy)
        }
    }
    return @{ Errors = $errors.ToArray(); DependsOn = $deps.ToArray(); Screenshots = $shots; Icon = $icon }
}
