# Helpers shared by prepare.ps1 and publish.ps1 (dot-sourced; functions only, no param block, no side effects).
# Nothing here signs, pushes or contacts a server by itself: Get-RemoteTagInfo reads tags with `git ls-remote`
# (read-only) and Invoke-Gh runs whatever `gh` (or the injected fake) the caller names.

# Unattended runs must never wait for a credential prompt; read native output as UTF-8.
$env:GIT_TERMINAL_PROMPT = '0'
$env:GH_PROMPT_DISABLED = '1'
try { [Console]::OutputEncoding = [Text.UTF8Encoding]::new($false) } catch { $null = $_ }
function Refuse([string] $message) { throw [InvalidOperationException]::new("refused: $message") }
function Say([string] $line = '') { Write-Host $line }
function FullPath([string] $p) { $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($p) }
function Get-FileSha256([string] $path) { (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash.ToLowerInvariant() }
function Has($obj, [string] $name) { $obj -is [Management.Automation.PSCustomObject] -and $obj.PSObject.Properties.Name -ccontains $name }

# git in $dir. Returns @{ Code; Out (stdout lines); All (stdout and stderr lines) }.
function Invoke-Git([string] $dir, [string[]] $argv) {
    $both = @(& git -C $dir @argv 2>&1)
    $code = $LASTEXITCODE
    $out = @($both | Where-Object { $_ -isnot [Management.Automation.ErrorRecord] } | ForEach-Object { "$_" })
    @{ Code = $code; Out = $out; All = @($both | ForEach-Object { "$_" }) }
}
# Like Invoke-Git but runs the command once and refuses on a non-zero exit (the message names the command).
function Invoke-GitOk([string] $dir, [string[]] $argv, [string] $what = '') {
    $all = @(& git -C $dir @argv 2>&1 | ForEach-Object { "$_" })
    if ($LASTEXITCODE -ne 0) {
        $label = if ($what) { $what } else { "git $($argv -join ' ')" }
        Refuse "$label failed in ${dir}: $(($all | Select-Object -First 3) -join ' | ')"
    }
    $all
}
# stdout lines of a git command, or $null on a non-zero exit.
function Get-Git([string] $dir, [string[]] $argv) {
    $out = @(& git -C $dir @argv 2>$null)
    if ($LASTEXITCODE -ne 0) { return $null }
    , $out
}
# The main checkout of the repo holding $dir (the parent of the shared git folder), also from a worktree.
function Get-MainCheckout([string] $dir) {
    $c = Get-Git $dir @('rev-parse', '--path-format=absolute', '--git-common-dir')
    if (-not $c) { Refuse "not a git repo: $dir" }
    Split-Path ([IO.Path]::GetFullPath("$($c[0])".Trim()))
}
function Get-Checkout([string] $dir) {
    $t = Get-Git $dir @('rev-parse', '--show-toplevel')
    if (-not $t) { Refuse "not a git repo: $dir" }
    [IO.Path]::GetFullPath("$($t[0])".Trim())
}
function Get-TagCommit([string] $repo, [string] $tag) {
    $c = Get-Git $repo @('rev-parse', '--verify', '--quiet', "refs/tags/$tag^{commit}")
    if ($c) { "$($c[0])".Trim() } else { $null }
}
# A file at a revision as text, or $null when the revision or the file is missing.
function Get-AtRev([string] $repo, [string] $rev, [string] $path) {
    $l = Get-Git $repo @('show', "${rev}:$path")
    if ($null -eq $l) { return $null }
    $l -join "`n"
}
function Write-TextFile([string] $path, [string] $text) {
    $null = New-Item -ItemType Directory -Force (Split-Path $path)
    [IO.File]::WriteAllText($path, $text, [Text.UTF8Encoding]::new($false))
}

# ---------------------------------------------------------------------------------------------------------------
# Semver (0.x rule: new features raise the minor, anything else the patch)
# ---------------------------------------------------------------------------------------------------------------

$script:SemverRx = '^(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)(-[0-9A-Za-z.-]+)?(\+[0-9A-Za-z.-]+)?\z'
function ConvertTo-SemverParts([string] $v) {
    if ($v -cnotmatch $script:SemverRx) { return $null }
    @{ Major = [int]$Matches[1]; Minor = [int]$Matches[2]; Patch = [int]$Matches[3]; Pre = "$($Matches[4])" }
}
# -1, 0 or 1; a prerelease sorts below the same x.y.z.
function Compare-Semver([string] $a, [string] $b) {
    $x = ConvertTo-SemverParts $a; $y = ConvertTo-SemverParts $b
    foreach ($k in 'Major', 'Minor', 'Patch') { if ($x[$k] -ne $y[$k]) { return [Math]::Sign($x[$k] - $y[$k]) } }
    if ($x.Pre -eq $y.Pre) { return 0 }
    if (-not $x.Pre) { return 1 }
    if (-not $y.Pre) { return -1 }
    [Math]::Sign([string]::CompareOrdinal($x.Pre, $y.Pre))
}
# kind: 'minor' (x.y+1.0) or 'patch' (x.y.z+1).
function Step-Semver([string] $v, [string] $kind) {
    $p = ConvertTo-SemverParts $v
    if (-not $p) { Refuse "'$v' is not a semver version" }
    if ($kind -eq 'minor') { "$($p.Major).$($p.Minor + 1).0" } else { "$($p.Major).$($p.Minor).$($p.Patch + 1)" }
}

# ---------------------------------------------------------------------------------------------------------------
# CHANGELOG.md: the [Unreleased] block
# ---------------------------------------------------------------------------------------------------------------

# Finds the "## [Unreleased]" block. Returns @{ Found; Start (line index of the heading); End (index of the next
# "## " heading or the line count); Feature (bullets under Added or Changed); Other (any other bullet or prose);
# Entries; Players (the "For players:" lines) }.
# $true for a repo path a mod release never ships (CI, tests, docs, dev scripts and repo plumbing), so commits that
# touch only such paths don't make a release (prepare.ps1). Paths are git's (forward slashes, relative to the repo).
function Test-NonShippingPath([string] $path) {
    $p = $path.Replace('\', '/')
    if ($p -match '^(\.github|test|tests|docs|\.worktrees)/') { return $true }
    if ($p -match '(^|/)(README|CHANGELOG|CONTRIBUTING|AGENTS|CLAUDE)\.md$') { return $true }
    if ($p -match '^(run|check|test|deploy)\.ps1$') { return $true }
    if ($p -match '(^|/)\.(gitignore|gitattributes|luacheckrc|editorconfig)$') { return $true }
    if ($p -match '\.tests?\.ps1$') { return $true }
    return $false
}

function Get-UnreleasedInfo([string] $text) {
    $lines = $text -split "`r?`n"
    $start = -1
    for ($i = 0; $i -lt $lines.Count; $i++) { if ($lines[$i] -match '^##\s+\[Unreleased\]\s*$') { $start = $i; break } }
    $r = @{ Found = ($start -ge 0); Start = $start; End = $lines.Count; Feature = 0; Other = 0; Entries = 0; Players = @() }
    if ($start -lt 0) { return $r }
    $end = $lines.Count
    for ($i = $start + 1; $i -lt $lines.Count; $i++) { if ($lines[$i] -match '^##\s') { $end = $i; break } }
    $r.End = $end
    $heading = ''
    $prose = 0
    $players = [Collections.Generic.List[string]]::new()
    for ($i = $start + 1; $i -lt $end; $i++) {
        $l = $lines[$i]
        if ($l -match '^###\s+(.+?)\s*$') { $heading = $Matches[1]; continue }
        if ($l -match '^\s*$') { continue }
        if ($l -match '^For players:\s*(.*)$') { $players.Add($Matches[1].Trim()); continue }
        if ($l -match '^Game:') { continue }
        if ($l -match '^\s*[-*]\s+\S') {
            if ($heading -in 'Added', 'Changed') { $r.Feature++ } else { $r.Other++ }
            continue
        }
        $prose++
    }
    if (($r.Feature + $r.Other) -eq 0 -and $prose -gt 0) { $r.Other = 1 }
    $r.Entries = $r.Feature + $r.Other
    $r.Players = @($players)
    $r
}
# The text with "## [Unreleased]" kept (now empty) and its old content under "## [<version>] - <date>".
function Merge-Unreleased([string] $text, [string] $version, [string] $date) {
    $nl = if ($text.Contains("`r`n")) { "`r`n" } else { "`n" }
    $info = Get-UnreleasedInfo $text
    if (-not $info.Found) { Refuse 'CHANGELOG.md has no [Unreleased] heading' }
    $lines = [Collections.Generic.List[string]]::new([string[]]($text -split "`r?`n"))
    $body = [Collections.Generic.List[string]]::new()
    for ($i = $info.Start + 1; $i -lt $info.End; $i++) { $body.Add($lines[$i]) }
    while ($body.Count -and $body[0] -match '^\s*$') { $body.RemoveAt(0) }
    $out = [Collections.Generic.List[string]]::new()
    for ($i = 0; $i -lt $info.Start; $i++) { $out.Add($lines[$i]) }
    $out.Add('## [Unreleased]'); $out.Add('')
    $out.Add("## [$version] - $date"); $out.Add('')
    foreach ($b in $body) { $out.Add($b) }
    for ($i = $info.End; $i -lt $lines.Count; $i++) { $out.Add($lines[$i]) }
    $out -join $nl
}
# The "## [<version>] ..." section of a changelog (heading line included), or $null.
function Get-ChangelogSection([string] $text, [string] $version) {
    $lines = $text -split "`r?`n"
    $rx = '^##\s+\[' + [regex]::Escape($version) + '\]'
    $s = -1
    for ($i = 0; $i -lt $lines.Count; $i++) { if ($lines[$i] -match $rx) { $s = $i; break } }
    if ($s -lt 0) { return $null }
    $e = $lines.Count
    for ($i = $s + 1; $i -lt $lines.Count; $i++) { if ($lines[$i] -match '^##\s') { $e = $i; break } }
    (($lines[$s..($e - 1)]) -join "`n").TrimEnd()
}
function Get-PlayerLines([string] $section) {
    if (-not $section) { return @() }
    @($section -split "`n" | ForEach-Object { if ($_ -match '^For players:\s*(.+)$') { $Matches[1].Trim() } })
}
# Replaces the one `"version": "<old>"` in a JSON text, keeping every other byte. Returns $null unless there is exactly one.
function Set-JsonVersion([string] $text, [string] $old, [string] $new) {
    $rx = '("version"\s*:\s*")' + [regex]::Escape($old) + '(")'
    if ([regex]::Matches($text, $rx).Count -ne 1) { return $null }
    [regex]::Replace($text, $rx, { param($m) $m.Groups[1].Value + $new + $m.Groups[2].Value })
}

# ---------------------------------------------------------------------------------------------------------------
# The next version (one rule for prepare.ps1, next-version.ps1 and the dev stamp)
# ---------------------------------------------------------------------------------------------------------------

# A candidate version that is free: no local tag and, when the remote can be read, no tag there either (-Offline
# skips the remote). Returns @{ Version; Notes }.
function Select-FreeVersion([string] $dir, [string] $remote, [string] $start, [switch] $Offline) {
    $cand = $start; $notes = @(); $check = (-not $Offline) -and [bool]$remote
    for ($n = 0; $n -lt 200; $n++) {
        $t = "v$cand"; $taken = $null
        if (Get-TagCommit $dir $t) { $taken = 'a local tag' }
        elseif ($check) {
            $ri = Get-RemoteTagInfo $dir $remote $t
            if (-not $ri.Ok) { $notes += "remote not read ($($ri.Message)); its tags were not checked"; $check = $false }
            elseif ($ri.Exists) { $taken = 'on the remote' }
        }
        if (-not $taken) { return @{ Version = $cand; Notes = $notes } }
        $notes += "$t is taken ($taken)"
        $cand = Step-Semver $cand 'patch'
    }
    Refuse "no free version after $start"
}

# The highest v<semver> tag merged into HEAD of $repo: @{ Tag; Version }, or $null when there is none.
function Get-LastReleaseTag([string] $repo) {
    $tags = Get-Git $repo @('tag', '--list', 'v*', '--merged', 'HEAD')
    $best = $null
    foreach ($t in @($tags)) {
        $t = "$t".Trim()
        if ($t -cmatch '^v(.+)$' -and (ConvertTo-SemverParts $Matches[1]) -and -not (ConvertTo-SemverParts $Matches[1]).Pre) {
            if (-not $best -or (Compare-Semver $Matches[1] $best.Version) -gt 0) { $best = @{ Tag = $t; Version = $Matches[1] } }
        }
    }
    $best
}

# THE rule for the version a repo's next release gets (tools/release/README.md "Versions"): the last release's version,
# stepped by the [Unreleased] block of its changelog (Added or Changed raise the minor, any other entry the patch),
# then moved past any tag that is taken locally or on the remote. mod.json is not an input: a story never bumps it.
# Returns @{ Pending; Version; Bump; Feature; Other; Notes }. Pending is $false when [Unreleased] holds no entry (nothing
# would be released); Version is then the last release's. -Remote is a remote name or URL ($null: local tags only).
function Get-NextVersion([string] $Repo, [string] $LastVersion, [string] $ChangelogText, [string] $Remote, [switch] $Offline) {
    if (-not (ConvertTo-SemverParts $LastVersion)) { Refuse "'$LastVersion' is not a semver version" }
    $info = if ($ChangelogText) { Get-UnreleasedInfo $ChangelogText } else { @{ Found = $false; Entries = 0; Feature = 0; Other = 0 } }
    if (-not $info.Found -or $info.Entries -eq 0) {
        return @{ Pending = $false; Version = $LastVersion; Bump = $null; Feature = 0; Other = 0; Notes = @() }
    }
    $bump = if ($info.Feature -gt 0) { 'minor' } else { 'patch' }
    $free = Select-FreeVersion $Repo $Remote (Step-Semver $LastVersion $bump) -Offline:$Offline
    @{ Pending = $true; Version = $free.Version; Bump = $bump; Feature = $info.Feature; Other = $info.Other; Notes = @($free.Notes) }
}

# The workspace a mod repo belongs to, found from the repo's git common dir (<ws>/mods/<name>/.git, also from a
# worktree of it): the folder two levels above the main checkout, when that checkout sits in a folder named mods and
# <ws>/tools/release/<tool> exists. $null otherwise (CI, a release clone): callers then do without it.
function Find-WorkspaceTool([string] $repo, [string] $tool) {
    $c = Get-Git $repo @('rev-parse', '--path-format=absolute', '--git-common-dir')
    if (-not $c) { return $null }
    $checkout = Split-Path ([IO.Path]::GetFullPath("$($c[0])".Trim()))
    $mods = Split-Path $checkout
    if (-not $mods -or (Split-Path $mods -Leaf) -cne 'mods') { return $null }
    $p = Join-Path (Split-Path $mods) "tools/release/$tool"
    if (Test-Path -LiteralPath $p -PathType Leaf) { $p } else { $null }
}

# The minimum a dependsOn version text names (">=X.Y.Z", "^X.Y.Z" or "X.Y.Z"), or $null.
function Get-NeedMinimum([string] $text) {
    if ($text -cmatch '^(?:>=|\^)?(\d+\.\d+\.\d+)$') { $Matches[1] } else { $null }
}

# ---------------------------------------------------------------------------------------------------------------
# Remote tags (read-only) and gh
# ---------------------------------------------------------------------------------------------------------------

# The tag on a remote (a name or a URL) as seen from $dir: @{ Ok; Exists; Commit; Message }. Read-only (ls-remote).
function Get-RemoteTagInfo([string] $dir, [string] $remote, [string] $tag) {
    $r = Invoke-Git $dir @('ls-remote', '--tags', $remote, "refs/tags/$tag", "refs/tags/$tag^{}")
    if ($r.Code -ne 0) { return @{ Ok = $false; Exists = $false; Commit = $null; Message = (($r.All | Select-Object -First 1) -join '') } }
    $commit = $null; $any = $false
    foreach ($l in $r.Out) {
        if ("$l" -match '^([0-9a-f]{40,64})\s+refs/tags/(.+)$') {
            $any = $true
            if ($Matches[2] -ceq "$tag^{}") { $commit = $Matches[1] } elseif (-not $commit) { $commit = $Matches[1] }
        }
    }
    @{ Ok = $true; Exists = $any; Commit = $commit; Message = '' }
}
# Runs gh, or the tool injected as $Tools.Gh (a script path or a script block that takes gh's arguments).
# Returns @{ Code; Out (lines) }.
function Invoke-Gh([hashtable] $Tools, [string[]] $GhArgs) {
    $exe = if ($Tools -and $Tools.Gh) { $Tools.Gh } else { 'gh' }
    $global:LASTEXITCODE = 0
    $out = @(& $exe @GhArgs 2>&1 | ForEach-Object { "$_" })
    @{ Code = $LASTEXITCODE; Out = $out }
}
