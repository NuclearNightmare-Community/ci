#Requires -Version 7
<#
.SYNOPSIS
  Writes the community site's synced test fixtures from the workspace (community site story 1).
.DESCRIPTION
  The site repo (NuclearNightmare-Community/NuclearNightmare-Community.github.io, cloned at <workspace>/site) is public
  and standalone, so its tests carry copies, written only by this script and never edited by hand:
    site/tests/fixtures/dist/<name>/index.json  every tools/release/tests/fixtures/<name>/index.json, with {{SHA256}}
                                                replaced by 64 'a's and {{SIZE}} by 123456 (valid JSON afterwards)
    site/tests/fixtures/vocab.json              the scope keys ($ModScopes in tools/release/modid.ps1) and the category
                                                ids and labels (the table in spec-mod-manager-v2/categories.md,
                                                cross-checked against $ModCategories)
    site/tests/fixtures/keys.json               the three trusted public keys (role, name, key) from $BuiltInKeys in
                                                tools/release/verify.ps1, read as text (never dot-sourced); exactly
                                                the roles release, backup and revoke, once each, in that order. The
                                                site's safety page must show each one (tests/sinks.test.mjs)
  -Check writes nothing: it compares every copy (line endings aside) and exits 1 naming each one that is stale,
  missing or no longer has a source. After a sync, commit in the site repo (in a worktree) and merge it.
.PARAMETER Site
  The site repo checkout (or a worktree of it). Default: <workspace>/site.
.EXAMPLE
  ./tools/site/sync-fixtures.ps1 -Site site/.worktrees/s1
  ./tools/site/sync-fixtures.ps1 -Check
#>
param([string] $Site, [switch] $Check)
$ErrorActionPreference = 'Stop'

$workspace = Split-Path (Split-Path $PSScriptRoot)
if (-not $Site) { $Site = Join-Path $workspace 'site' }
$Site = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Site)
if (-not (Test-Path -LiteralPath $Site -PathType Container)) { Write-Host "FAIL the site repo is not at $Site (pass -Site)"; exit 1 }

. (Join-Path $workspace 'tools/release/modid.ps1')

function Lf([string] $s) { $s.Replace("`r`n", "`n") }

# Category ids and labels from categories.md's table, in table order; it must hold exactly $ModCategories, in order.
$catPath = Join-Path $workspace '_bmad-output/specs/spec-mod-manager-v2/categories.md'
$cats = @()
foreach ($line in [IO.File]::ReadAllLines($catPath)) {
    if ($line -cmatch '^\|\s*`([a-z0-9-]+)`\s*\|\s*([^|]+?)\s*\|') { $cats += [ordered]@{ id = $Matches[1]; label = $Matches[2] } }
}
$ids = @($cats | ForEach-Object { $_.id })
if (($ids -join ',') -cne ($ModCategories -join ',')) {
    Write-Host "FAIL categories.md's table ($($ids -join ', ')) differs from `$ModCategories ($($ModCategories -join ', '))"
    exit 1
}

$vocab = [ordered]@{
    generatedBy = 'tools/site/sync-fixtures.ps1 from the workspace (modid.ps1 $ModScopes, categories.md); do not edit'
    scopes      = @($ModScopes)
    categories  = $cats
}
$vocabText = (Lf ($vocab | ConvertTo-Json -Depth 5)) + "`n"

# The trusted public keys from verify.ps1's $BuiltInKeys block, parsed as text: the lines between "$BuiltInKeys = @("
# and the closing ")", each one "@{ role = '<r>'; name = '<n>'; key = '<k>' }".
$verifyPath = Join-Path $workspace 'tools/release/verify.ps1'
$keys = @()
$inKeys = $false
foreach ($line in [IO.File]::ReadAllLines($verifyPath)) {
    if (-not $inKeys) { if ($line -cmatch '^\$BuiltInKeys\s*=\s*@\(\s*$') { $inKeys = $true }; continue }
    if ($line -cmatch '^\s*\)\s*$') { break }
    if ($line -cmatch "^\s*@\{\s*role\s*=\s*'([a-z]+)';\s*name\s*=\s*'([A-Za-z0-9._-]+)';\s*key\s*=\s*'([A-Za-z0-9+/]+=*)'\s*\}\s*$") {
        $keys += [ordered]@{ role = $Matches[1]; name = $Matches[2]; key = $Matches[3] }
    } elseif ($line.Trim()) {
        Write-Host "FAIL verify.ps1's `$BuiltInKeys has a line this script can't read: $($line.Trim())"
        exit 1
    }
}
$roles = @($keys | ForEach-Object { $_.role }) -join ','
if ($roles -cne 'release,backup,revoke') {
    Write-Host "FAIL verify.ps1's `$BuiltInKeys roles ($roles) are not exactly release, backup, revoke"
    exit 1
}
$keysDoc = [ordered]@{
    generatedBy = 'tools/site/sync-fixtures.ps1 from the workspace (tools/release/verify.ps1 $BuiltInKeys); do not edit'
    keys        = $keys
}
$keysText = (Lf ($keysDoc | ConvertTo-Json -Depth 5)) + "`n"

# Every source fixture that has an index.json; a folder without one (for example no-input) has nothing to copy.
$srcRoot = Join-Path $workspace 'tools/release/tests/fixtures'
$copies = @()
foreach ($dir in Get-ChildItem -LiteralPath $srcRoot -Directory | Sort-Object Name) {
    $src = Join-Path $dir.FullName 'index.json'
    if (-not (Test-Path -LiteralPath $src -PathType Leaf)) { continue }
    $text = Lf ([IO.File]::ReadAllText($src))
    $text = $text.Replace('{{SHA256}}', ('a' * 64)).Replace('{{SIZE}}', '123456')
    $copies += @{ Rel = "tests/fixtures/dist/$($dir.Name)/index.json"; Text = $text }
}
$copies += @{ Rel = 'tests/fixtures/vocab.json'; Text = $vocabText }
$copies += @{ Rel = 'tests/fixtures/keys.json'; Text = $keysText }

$problems = @()
foreach ($c in $copies) {
    $dest = Join-Path $Site $c.Rel
    if ($Check) {
        $have = if (Test-Path -LiteralPath $dest -PathType Leaf) { Lf ([IO.File]::ReadAllText($dest)) } else { $null }
        if ($null -eq $have) { $problems += "$($c.Rel) (missing)" }
        elseif ($have -cne $c.Text) { $problems += "$($c.Rel) (stale)" }
    } else {
        $null = New-Item -ItemType Directory -Force -Path (Split-Path $dest)
        [IO.File]::WriteAllText($dest, $c.Text, [Text.UTF8Encoding]::new($false))
    }
}

# Copies whose source fixture is gone: removed by a sync, reported by -Check.
$distRoot = Join-Path $Site 'tests/fixtures/dist'
if (Test-Path -LiteralPath $distRoot -PathType Container) {
    $wanted = @($copies | ForEach-Object { $_.Rel })
    foreach ($dir in Get-ChildItem -LiteralPath $distRoot -Directory) {
        $rel = "tests/fixtures/dist/$($dir.Name)/index.json"
        if ($wanted -ccontains $rel) { continue }
        if ($Check) { $problems += "tests/fixtures/dist/$($dir.Name) (no source)" }
        else { Remove-Item -LiteralPath $dir.FullName -Recurse -Force; Write-Host "removed $($dir.FullName)" }
    }
}

if ($problems) {
    Write-Host "FAIL site fixture copies out of date: $($problems -join ', '); run tools/site/sync-fixtures.ps1 and commit in site/"
    exit 1
}
if ($Check) { Write-Host "ok: the $($copies.Count) site fixture copies in $Site match" }
else { Write-Host "wrote $($copies.Count) site fixture copies to $Site" }
exit 0
