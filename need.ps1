#Requires -Version 7
<#
.SYNOPSIS
  Generates (or checks) a mod's Scripts/need.lua from its mod.json dependsOn: one source for the core version it needs.
.DESCRIPTION
  A mod that depends on core states the minimum once, in mod.json "dependsOn". Its Lua reads the same text from the
  generated Scripts/need.lua instead of a hand-written NEED literal that drifts:

      return { core = "nuclearnightmare-community.nucleus", need = ">=0.58.0" }

  The file is committed and nobody edits it. Mods' build.ps1 and deploy.ps1 run this when the workspace's copy is
  found (Find-WorkspaceTool in release-lib.ps1); ci/check.ps1 (a synced copy of this script sits next to it) runs it
  with -Check and fails when the file is out of sync or missing, as the backstop for a repo deployed without the build
  step. A mod with no dependsOn entry on core has no need.lua (a stale one is out of sync).

  Canonical file: tools/release/need.ps1. ci/need.ps1 is a generated copy (tools/ci/sync.ps1): never edit it.

  Run it as a program (never dot-source it: its parameters would overwrite the caller's). Exit 0 ok, 1 out of sync or a problem.
.PARAMETER Repo
  The mod repo (or worktree).
.PARAMETER Check
  Write nothing; exit 1 naming Scripts/need.lua when it differs from what mod.json gives.
.PARAMETER CoreId
  Core's mod id.
.EXAMPLE
  ./tools/release/need.ps1 -Repo mods/waypoints
  ./tools/release/need.ps1 -Repo mods/waypoints -Check
#>
param([string] $Repo = '.', [switch] $Check, [string] $CoreId = 'nuclearnightmare-community.nucleus')
$ErrorActionPreference = 'Stop'

$NeedRelPath = 'Scripts/need.lua'

# The text of need.lua for a parsed mod.json, or $null when the mod has no dependsOn entry on core. Throws on a
# need that is not ">=X.Y.Z", "^X.Y.Z" or "X.Y.Z" (a bug in our own mod.json).
function Get-NeedLuaText($Mod, [string] $CoreId = 'nuclearnightmare-community.nucleus') {
    $dep = $null
    if ($Mod -is [Management.Automation.PSCustomObject] -and $Mod.PSObject.Properties.Name -ccontains 'dependsOn') {
        $dep = @($Mod.dependsOn | Where-Object { $_ -is [Management.Automation.PSCustomObject] -and $_.id -is [string] -and $_.id.ToLowerInvariant() -eq $CoreId })[0]
    }
    if (-not $dep) { return $null }
    $v = "$($dep.version)"
    if ($v -cnotmatch '^(>=|\^)?\d+\.\d+\.\d+$') { throw "dependsOn $CoreId version '$v' is not >=X.Y.Z" }
    $q = $v.Replace('\', '\\').Replace('"', '\"')
    "-- Generated from mod.json dependsOn by tools/release/need.ps1 (the build and deploy step runs it). Do not edit.`n" +
    "return { core = `"$CoreId`", need = `"$q`" }`n"
}

# @{ Ok; Message; Want; Path } for a repo: Ok when Scripts/need.lua matches mod.json (line endings aside).
function Get-NeedStatus([string] $Repo, [string] $CoreId = 'nuclearnightmare-community.nucleus') {
    $path = Join-Path $Repo $NeedRelPath
    $mj = Join-Path $Repo 'mod.json'
    if (-not (Test-Path -LiteralPath $mj -PathType Leaf)) { return @{ Ok = $false; Message = 'no mod.json'; Want = $null; Path = $path } }
    $mod = [IO.File]::ReadAllText($mj) | ConvertFrom-Json -Depth 64 -NoEnumerate
    $want = Get-NeedLuaText $mod $CoreId
    $have = if (Test-Path -LiteralPath $path -PathType Leaf) { [IO.File]::ReadAllText($path).Replace("`r`n", "`n") } else { $null }
    if ($null -eq $want) {
        if ($null -eq $have) { return @{ Ok = $true; Message = 'no dependsOn on core, no need.lua'; Want = $null; Path = $path } }
        return @{ Ok = $false; Message = "$NeedRelPath exists but mod.json has no dependsOn on core; delete it"; Want = $null; Path = $path }
    }
    if ($null -eq $have) { return @{ Ok = $false; Message = "$NeedRelPath is missing; run tools/release/need.ps1 -Repo <repo>"; Want = $want; Path = $path } }
    if ($have -cne $want) { return @{ Ok = $false; Message = "$NeedRelPath is out of sync with mod.json dependsOn; run tools/release/need.ps1 -Repo <repo> and commit it"; Want = $want; Path = $path } }
    @{ Ok = $true; Message = "$NeedRelPath matches mod.json dependsOn"; Want = $want; Path = $path }
}

try {
    $dir = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Repo)
    $st = Get-NeedStatus $dir $CoreId
    if ($Check) {
        if ($st.Ok) { "ok: $($st.Message)"; exit 0 }
        "FAIL $($st.Message) ($($st.Path))"; exit 1
    }
    if ($null -eq $st.Want) {
        if ($st.Ok) { "need: $($st.Message)"; exit 0 }
        "FAIL $($st.Message) ($($st.Path))"; exit 1
    }
    if (-not $st.Ok) {
        $null = New-Item -ItemType Directory -Force (Split-Path $st.Path)
        [IO.File]::WriteAllText($st.Path, $st.Want, [Text.UTF8Encoding]::new($false))
        "need: wrote $($st.Path)"
    } else { "need: $($st.Path) is up to date" }
    exit 0
} catch {
    "FAIL need.ps1: $($_.Exception.Message)"; exit 1
}
