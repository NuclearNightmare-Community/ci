#Requires -Version 7
<#
.SYNOPSIS
  Writes the CI repo's generated copies from the workspace's canonical files (distribution story 16).
.DESCRIPTION
  The public CI repo (NuclearNightmare-Community/ci, cloned at <workspace>/ci) can't read this private workspace, so it
  carries generated copies, written only by this script:
    ci/modid.ps1            byte copy of tools/release/modid.ps1 (id normalizer, mod.json rules: Test-ModJson)
    ci/modid-cases.json     byte copy of tools/release/tests/modid-cases.json (the shared id cases)
    ci/need.ps1             byte copy of tools/release/need.ps1 (generates and checks a mod's Scripts/need.lua from
                            mod.json dependsOn; check.ps1's "need" step runs it with -Check)
    ci/ue4ss-builtins.json  the UE4SS built-in mod names from base-pack/base.json (Get-Ue4ssBuiltinMods), sorted
    ci/portable/            a mirror of the portable set (tools/portable.txt: its file lines, plus the support files its
                            tests read, named in '# mirror: <path>' comment lines; a folder is copied recursively), at
                            the same relative paths, for the Linux job (portable-tools story 2). Files no longer
                            listed are removed.
  -Check writes nothing: it compares the copies (line endings aside, which git's autocrlf picks) and exits 1 naming each
  one that drifted (a mirror file that differs, is missing or is extra is named by its path); tools/release/tests/run-modid-tests.ps1 runs it. After a sync, commit in the ci repo, merge it, and
  re-pin the mod repos with tools/ci/pin.ps1.
.PARAMETER Ci
  The CI repo checkout (or a worktree of it). Default: <workspace>/ci.
.EXAMPLE
  ./tools/ci/sync.ps1 -Ci ci/.worktrees/c
  ./tools/ci/sync.ps1 -Check
#>
param([string] $Ci, [switch] $Check)
$ErrorActionPreference = 'Stop'

$workspace = Split-Path (Split-Path $PSScriptRoot)
if (-not $Ci) { $Ci = Join-Path $workspace 'ci' }
$Ci = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Ci)
if (-not (Test-Path -LiteralPath $Ci -PathType Container)) { Write-Host "FAIL the ci repo is not at $Ci (pass -Ci)"; exit 1 }

. (Join-Path $workspace 'tools/release/modid.ps1')

# The names as JSON: an object with a note and the sorted names, LF line endings, no BOM, so the bytes are stable.
function Get-BuiltinsJson {
    [string[]] $names = Get-Ue4ssBuiltinMods -BaseJson (Join-Path $workspace 'base-pack/base.json')
    [Array]::Sort($names, [StringComparer]::Ordinal)
    $lines = @('{', '  "generatedBy": "tools/ci/sync.ps1 from the workspace''s base-pack/base.json; do not edit",', '  "names": [')
    for ($i = 0; $i -lt $names.Count; $i++) {
        $lines += '    ' + ($names[$i] | ConvertTo-Json) + $(if ($i -lt $names.Count - 1) { ',' } else { '' })
    }
    $lines += @('  ]', '}', '')
    return ($lines -join "`n")
}

$copies = @(
    @{ Name = 'modid.ps1'; From = Join-Path $workspace 'tools/release/modid.ps1' },
    @{ Name = 'modid-cases.json'; From = Join-Path $workspace 'tools/release/tests/modid-cases.json' },
    @{ Name = 'need.ps1'; From = Join-Path $workspace 'tools/release/need.ps1' },
    @{ Name = 'ue4ss-builtins.json'; Text = Get-BuiltinsJson }
)

function Lf([string] $s) { $s.Replace("`r`n", "`n") }

# --- the portable mirror ------------------------------------------------------------------------------------------
# Repo-relative paths (forward slashes) of every file the mirror holds: the set's file lines, then '# mirror:' lines.
function Get-MirrorFiles {
    $list = Join-Path $workspace 'tools/portable.txt'
    $paths = foreach ($l in Get-Content -LiteralPath $list) {
        $t = $l.Trim()
        if ($t -match '^#\s*mirror:\s*(\S+)\s*$') { $Matches[1] }
        elseif ($t -match '^#\s*mirror:') { throw "tools/portable.txt: malformed '# mirror:' line (one path, no spaces): $t" }
        elseif ($t -and -not $t.StartsWith('#')) { $t }
    }
    $files = foreach ($rel in ($paths | Sort-Object -Unique -CaseSensitive)) {
        if ($rel -match '^(/|[A-Za-z]:)|(^|/)\.\.(/|$)|\\') { throw "tools/portable.txt: '$rel' is not a repo-relative path with forward slashes" }
        $full = Join-Path $workspace $rel
        if (Test-Path -LiteralPath $full -PathType Container) {
            foreach ($f in Get-ChildItem -LiteralPath $full -Recurse -File -Force) {
                [IO.Path]::GetRelativePath($workspace, $f.FullName) -replace '\\', '/'
            }
        } elseif (Test-Path -LiteralPath $full -PathType Leaf) { $rel }
        else { throw "tools/portable.txt: '$rel' does not exist in the workspace" }
    }
    @($files | Sort-Object -Unique -CaseSensitive)
}

# Equal bytes, or equal text apart from CRLF (git's autocrlf picks the line endings; binary files must match exactly).
function Test-SameFile([string] $a, [string] $b) {
    $x = [IO.File]::ReadAllBytes($a); $y = [IO.File]::ReadAllBytes($b)
    if ([Linq.Enumerable]::SequenceEqual($x, $y)) { return $true }
    if ([Array]::IndexOf($x, [byte]0) -ge 0 -or [Array]::IndexOf($y, [byte]0) -ge 0) { return $false }
    (Lf ([Text.Encoding]::UTF8.GetString($x))) -ceq (Lf ([Text.Encoding]::UTF8.GetString($y)))
}

# Writes (or with -Check only compares) ci/portable/; returns the paths that drifted.
function Sync-Mirror {
    $root = Join-Path $Ci 'portable'
    $want = $script:MirrorFiles
    $have = if (Test-Path -LiteralPath $root -PathType Container) {
        @(Get-ChildItem -LiteralPath $root -Recurse -File -Force | ForEach-Object { [IO.Path]::GetRelativePath($root, $_.FullName) -replace '\\', '/' })
    } else { @() }
    $bad = @()
    foreach ($rel in $want) {
        $src = Join-Path $workspace $rel; $dest = Join-Path $root $rel
        $same = (Test-Path -LiteralPath $dest -PathType Leaf) -and (Test-SameFile $src $dest)
        if ($same) { continue }
        if ($Check) { $bad += "ci/portable/$rel"; continue }
        New-Item -ItemType Directory -Force (Split-Path $dest) | Out-Null
        Copy-Item -LiteralPath $src -Destination $dest -Force
    }
    foreach ($rel in ($have | Where-Object { $_ -cnotin $want })) {
        if ($Check) { $bad += "ci/portable/$rel (extra)" } else { Remove-Item -LiteralPath (Join-Path $root $rel) -Force }
    }
    if (-not $Check) {
        if (Test-Path -LiteralPath $root -PathType Container) {
            # Folders the removals left empty, deepest first.
            foreach ($d in (Get-ChildItem -LiteralPath $root -Recurse -Directory -Force | Sort-Object { $_.FullName.Length } -Descending)) {
                if (-not (Get-ChildItem -LiteralPath $d.FullName -Force)) { Remove-Item -LiteralPath $d.FullName -Force }
            }
        }
        Write-Host "wrote $root ($($want.Count) files)"
    }
    $bad
}

# Read (and so validated) before anything is written, so a bad portable.txt leaves the ci folder untouched.
$script:MirrorFiles = Get-MirrorFiles
$drift = @()
foreach ($c in $copies) {
    $dest = Join-Path $Ci $c.Name
    if ($Check) {
        $want = if ($c.From) { Lf ([IO.File]::ReadAllText($c.From)) } else { $c.Text }
        $have = if (Test-Path -LiteralPath $dest -PathType Leaf) { Lf ([IO.File]::ReadAllText($dest)) } else { $null }
        if ($have -cne $want) { $drift += "ci/$($c.Name)" }
    } elseif ($c.From) {
        Copy-Item -LiteralPath $c.From -Destination $dest -Force
        Write-Host "wrote $dest"
    } else {
        [IO.File]::WriteAllText($dest, $c.Text, [Text.UTF8Encoding]::new($false))
        Write-Host "wrote $dest"
    }
}
$drift += Sync-Mirror
if ($drift) {
    Write-Host "FAIL $($drift -join ', ') $(if ($drift.Count -eq 1) { 'differs' } else { 'differ' }) from the workspace's canonical files; run tools/ci/sync.ps1, commit in ci/, then tools/ci/pin.ps1"
    exit 1
}
if ($Check) { Write-Host "ok: the ci copies in $Ci match" }
exit 0
