#Requires -Version 7
<#
.SYNOPSIS
  Switches mods off in a dev copy (-Off) and puts them back (-Restore).
.DESCRIPTION
  -Off saves ue4ss\Mods\mods.txt as mods.txt.copy-mods-saved (only when no save exists, so a second -Off keeps
  the first original), sets the named mods' "<name> : 1" lines to ": 0" and renames Mods\<name>\enabled.txt to
  enabled.txt.copy-mods-off (recorded in copy-mods-state.json). Every other byte of mods.txt stays as it is.
  -Restore puts the saved file back byte for byte, renames the enabled.txt files back, then deletes the save and
  the state. Both refuse while the game runs (any process matching -ProcessName). Writes only inside the copy's
  ue4ss\Mods; never touches the Steam install and never starts or stops the game.
  One "PASS|FAIL|SKIP <step>: <detail>" line per step; exit 1 on any FAIL. Supports -WhatIf.
.EXAMPLE
  pwsh -NoProfile -File tools/copy-mods.ps1 -Instance game-instances/dev -Off Waypoints,Nucleus
  pwsh -NoProfile -File tools/copy-mods.ps1 -Instance game-instances/dev -Restore
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)] [string] $Instance,
    [string[]] $Off,
    [switch] $Restore,
    [string] $ProcessName = 'NuclearNightmare*'
)
$ErrorActionPreference = 'Stop'
$script:failed = 0
function Step([string] $Status, [string] $Name, [string] $Detail) {
    if ($Status -eq 'FAIL') { $script:failed++ }
    Write-Host "$Status $Name`: $Detail"
}
function Finish { if ($script:failed) { exit 1 } else { exit 0 } }

$latin1 = [Text.Encoding]::Latin1
# Under -WhatIf nothing is written, so a step reports SKIP "would ..." instead of PASS.
$ok = if ($WhatIfPreference) { 'SKIP' } else { 'PASS' }
$would = if ($WhatIfPreference) { 'would be ' } else { '' }
$offSuffix = '.copy-mods-off'

# --- arguments and instance
$names = @($Off | ForEach-Object { $_ -split "," } | ForEach-Object { $_.Trim() } | Where-Object { $_ } | Sort-Object { $_.ToLowerInvariant() } -Unique)
if ($Restore -and $names.Count) { Step FAIL args '-Off and -Restore are exclusive'; Finish }
if (-not $Restore -and -not $names.Count) { Step FAIL args 'give -Off <Name>[,...] or -Restore'; Finish }

$inst = $null
if (Test-Path -LiteralPath $Instance -PathType Container) { $inst = (Resolve-Path -LiteralPath $Instance).ProviderPath.TrimEnd('\', '/') }
if (-not $inst -or (Split-Path -Leaf (Split-Path -Parent $inst)) -ne 'game-instances') {
    Step FAIL instance "not a game-instances/<copy> folder: $Instance"; Finish
}
$modsDir = Join-Path $inst 'NuclearNightmare/Binaries/Win64/ue4ss/Mods'
if (-not (Test-Path -LiteralPath $modsDir -PathType Container)) { Step FAIL instance "no ue4ss/Mods in $inst"; Finish }
$modsTxt = Join-Path $modsDir 'mods.txt'
$savePath = "$modsTxt.copy-mods-saved"
$statePath = Join-Path $modsDir 'copy-mods-state.json'

# --- game must not run
$running = @(Get-Process -Name $ProcessName -ErrorAction SilentlyContinue)
if ($running.Count) { Step FAIL running "process matching '$ProcessName' is running (pid $($running[0].Id)); nothing changed"; Finish }
Step PASS running "no process matching '$ProcessName'"

function Read-State {
    if (-not (Test-Path -LiteralPath $statePath -PathType Leaf)) { return @() }
    try { $s = Get-Content -LiteralPath $statePath -Raw | ConvertFrom-Json } catch { throw "unreadable $statePath" }
    # Entries written by older versions use a backslash; compare them as forward-slash paths.
    @($s.renamed | Where-Object { $_ } | ForEach-Object { ([string]$_).Replace([string][char]92, '/') })
}
# A state entry is trusted only as "<folder>\enabled.txt" (one level, no traversal).
function Test-StateEntry([string] $Rel) { $Rel -match '^[^\\/:*?"<>|]+[\\/]enabled\.txt$' -and $Rel -notmatch '(^|[\\/])\.\.?[\\/]' }
function Write-State([string[]] $Renamed) {
    if ($Renamed.Count) {
        $json = [pscustomobject]@{ renamed = @($Renamed) } | ConvertTo-Json -Depth 3
        [IO.File]::WriteAllText($statePath, $json, [Text.UTF8Encoding]::new($false))
    } elseif (Test-Path -LiteralPath $statePath) { Remove-Item -LiteralPath $statePath -Force }
}

try {
    if ($Restore) {
        $hasSave = Test-Path -LiteralPath $savePath -PathType Leaf
        $hasState = Test-Path -LiteralPath $statePath -PathType Leaf
        if (-not $hasSave -and -not $hasState) { Step FAIL restore 'no saved state; nothing changed'; Finish }
        $entries = @(Read-State)
        $bad = @($entries | Where-Object { -not (Test-StateEntry $_) })
        if ($bad.Count) { Step FAIL restore "state names a path it must not: $($bad[0]); nothing changed"; Finish }

        if ($hasSave) {
            if ($PSCmdlet.ShouldProcess($modsTxt, 'restore saved mods.txt')) {
                [IO.File]::WriteAllBytes($modsTxt, [IO.File]::ReadAllBytes($savePath))
                Remove-Item -LiteralPath $savePath -Force
            }
            Step $ok mods.txt "${would}restored from the saved file"
        }
        $left = @()
        foreach ($rel in $entries) {
            $on = Join-Path $modsDir $rel
            $offFile = "$on$offSuffix"
            if (-not (Test-Path -LiteralPath $offFile -PathType Leaf)) { Step SKIP "enabled.txt $rel" 'renamed file is gone'; continue }
            if (Test-Path -LiteralPath $on) { Step FAIL "enabled.txt $rel" 'enabled.txt exists again; left as it is'; $left += $rel; continue }
            if ($PSCmdlet.ShouldProcess($on, 'rename back')) { Rename-Item -LiteralPath $offFile -NewName (Split-Path -Leaf $on) }
            Step $ok "enabled.txt $rel" "${would}renamed back"
        }
        if ($PSCmdlet.ShouldProcess($statePath, 'update state')) { Write-State $left }
        Step PASS state $(if ($left.Count) { "$($left.Count) entries kept" } else { 'save and state removed' })
        Finish
    }

    # --- -Off: resolve every name first, change nothing on any miss
    $text = if (Test-Path -LiteralPath $modsTxt -PathType Leaf) { $latin1.GetString([IO.File]::ReadAllBytes($modsTxt)) } else { $null }
    $lineRx = [regex]::new('(?m)^(?<pre>[ \t]*(?<n>[^;:\s][^:\r\n]*?)[ \t]*:[ \t]*)(?<v>\d)(?<post>[ \t]*)(?=\r?$)')
    $lines = @{}   # lower name -> value of its (last) line
    if ($null -ne $text) { foreach ($m in $lineRx.Matches($text)) { $k = $m.Groups['n'].Value.ToLowerInvariant(); if ($lines[$k] -ne '1') { $lines[$k] = $m.Groups['v'].Value } } }
    $folders = @{}
    foreach ($d in Get-ChildItem -LiteralPath $modsDir -Directory) { $folders[$d.Name.ToLowerInvariant()] = $d.Name }

    $unknown = @($names | Where-Object { -not $lines.ContainsKey($_.ToLowerInvariant()) -and -not $folders.ContainsKey($_.ToLowerInvariant()) })
    if ($unknown.Count) {
        foreach ($u in $unknown) { Step FAIL $u 'no mods.txt line and no Mods folder; nothing changed' }
        Finish
    }

    $turnOff = @{}; $toRename = @()
    foreach ($n in $names) {
        $k = $n.ToLowerInvariant()
        $did = $false
        if ($lines.ContainsKey($k) -and $lines[$k] -eq '1') { $turnOff[$k] = $true; $did = $true }
        if ($folders.ContainsKey($k)) {
            $rel = "$($folders[$k])/enabled.txt"
            if (Test-Path -LiteralPath (Join-Path $modsDir $rel) -PathType Leaf) { $toRename += $rel; $did = $true }
        }
        if (-not $did) { Step SKIP $n 'already off' }
    }

    if ($turnOff.Count -or $toRename.Count) {
        if ($PSCmdlet.ShouldProcess($savePath, 'save mods.txt') -and -not (Test-Path -LiteralPath $savePath)) {
            if ($null -ne $text) { [IO.File]::WriteAllBytes($savePath, [IO.File]::ReadAllBytes($modsTxt)) }   # none to save when mods.txt is absent
        }
        if ($turnOff.Count) {
            $new = $lineRx.Replace($text, {
                param($m)
                if ($m.Groups['v'].Value -eq '1' -and $turnOff.ContainsKey($m.Groups['n'].Value.ToLowerInvariant())) {
                    $m.Groups['pre'].Value + '0' + $m.Groups['post'].Value
                } else { $m.Value }
            })
            if ($PSCmdlet.ShouldProcess($modsTxt, 'switch lines off')) { [IO.File]::WriteAllBytes($modsTxt, $latin1.GetBytes($new)) }
            foreach ($n in $names) { if ($turnOff.ContainsKey($n.ToLowerInvariant())) { Step $ok "$n mods.txt" "line ${would}set to : 0" } }
        }
        $state = @(Read-State)
        foreach ($rel in $toRename) {
            $on = Join-Path $modsDir $rel
            if ($PSCmdlet.ShouldProcess($on, 'rename to enabled.txt.copy-mods-off')) {
                Rename-Item -LiteralPath $on -NewName "enabled.txt$offSuffix"
                $state = @($state + $rel | Select-Object -Unique)
                Write-State $state   # after each rename, so a later failure can still be restored
            }
            Step $ok "enabled.txt $rel" "${would}renamed"
        }
    }
} catch {
    Step FAIL error $_.Exception.Message
}
Finish
