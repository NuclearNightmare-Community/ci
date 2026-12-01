#Requires -Version 7
<#
.SYNOPSIS
  Adds, changes and validates the stories in a spec folder's stories.yaml, in the files' house format, and records
  the edit in the folder's .memlog.md (through _bmad/scripts/memlog.py).
.DESCRIPTION
  stories.yaml is edited as text: entries that are not touched stay byte-identical and the file keeps its line
  endings (CRLF or LF). Fields are written in the order id, title, description, spec_checkpoint, done_checkpoint,
  invoke_dev_with; the title is a double-quoted scalar, description and invoke_dev_with are '>-' folded scalars
  wrapped greedily at 116 columns. After an edit the file is validated again; a failed validation restores the
  original bytes. With -WhatIf nothing is written (neither stories.yaml nor the memlog). Prints one
  "PASS|FAIL|SKIP <step>: <detail>" line per step; exit 1 when any step failed.
  The only git use is -Commit: it stages stories.yaml and .memlog.md of the given folder and commits them in the
  current work tree. It never pushes.
.EXAMPLE
  pwsh -NoProfile -File tools/spec/story.ps1 -Spec _bmad-output/specs/spec-x -Add -Id 8 -Title "T" -Description "D" -InvokeDevWith "W" -Commit
  pwsh -NoProfile -File tools/spec/story.ps1 -Spec _bmad-output/specs/spec-x -Set invoke_dev_with -Id 3 -Value "New text"
  pwsh -NoProfile -File tools/spec/story.ps1 -Spec _bmad-output/specs/spec-x -Validate
#>
[CmdletBinding(SupportsShouldProcess, DefaultParameterSetName = 'Validate')]
param(
    [Parameter(Mandatory)][string] $Spec,
    [Parameter(ParameterSetName = 'Add', Mandatory)][switch] $Add,
    [Parameter(ParameterSetName = 'Set', Mandatory)][string] $Set,
    [Parameter(ParameterSetName = 'Validate')][switch] $Validate,
    [Parameter(ParameterSetName = 'Add')][Parameter(ParameterSetName = 'Set')][string] $Id,
    [Parameter(ParameterSetName = 'Add')][string] $Title,
    [Parameter(ParameterSetName = 'Add')][string] $Description,
    [Parameter(ParameterSetName = 'Add')][string] $InvokeDevWith,
    [Parameter(ParameterSetName = 'Add')][string] $SpecCheckpoint,
    [Parameter(ParameterSetName = 'Add')][string] $DoneCheckpoint,
    [Parameter(ParameterSetName = 'Set')][string] $Value,
    [Parameter(ParameterSetName = 'Add')][Parameter(ParameterSetName = 'Set')][string] $Decision,
    [switch] $Commit,
    [string] $Message
)
$ErrorActionPreference = 'Stop'
# Property-style Where-Object/ForEach-Object calls in the library would each report under an inherited -WhatIf, so the
# switch is read once and the common parameter is cleared; writes ask $isWhatIf instead of ShouldProcess.
$isWhatIf = [bool]$WhatIfPreference
$WhatIfPreference = $false
. (Join-Path $PSScriptRoot 'story-lib.ps1')

$script:failed = $false
function Step([string] $Status, [string] $Name, [string] $Detail) {
    if ($Status -eq 'FAIL') { $script:failed = $true }
    Write-Host "${Status} ${Name}: $Detail"
}
function Finish { if ($script:failed) { exit 1 } else { exit 0 } }

$mode = $PSCmdlet.ParameterSetName
$specDir = if (Test-Path -LiteralPath $Spec -PathType Container) { (Resolve-Path -LiteralPath $Spec).Path } else { $null }
if (-not $specDir) { Step FAIL spec "folder not found: $Spec"; Finish }
$yamlPath = Join-Path $specDir 'stories.yaml'
$memlogPath = Join-Path $specDir '.memlog.md'
if (-not (Test-Path -LiteralPath $yamlPath)) { Step FAIL spec "no stories.yaml in $specDir"; Finish }
Step PASS spec $specDir

# Check the inputs before touching anything.
$fields = @{}
if ($mode -eq 'Add') {
    $given = [ordered]@{ Id = $Id; Title = $Title; Description = $Description; InvokeDevWith = $InvokeDevWith }
    $missing = @($given.Keys | Where-Object { [string]::IsNullOrWhiteSpace($given[$_]) })
    if ($missing) { Step FAIL input "missing: $($missing -join ', ')"; Finish }
    foreach ($cp in @(@('SpecCheckpoint', $SpecCheckpoint), @('DoneCheckpoint', $DoneCheckpoint))) {
        if ($cp[1] -and $cp[1] -notmatch '^(?i:true|false)$') { Step FAIL input "$($cp[0]) takes true or false, not '$($cp[1])'"; Finish }
    }
    $fields = @{ id = $Id.Trim(); title = $Title; description = $Description; invoke_dev_with = $InvokeDevWith }
    if ($SpecCheckpoint) { $fields.spec_checkpoint = $SpecCheckpoint.ToLowerInvariant() }
    if ($DoneCheckpoint) { $fields.done_checkpoint = $DoneCheckpoint.ToLowerInvariant() }
} elseif ($mode -eq 'Set') {
    if ([string]::IsNullOrWhiteSpace($Id)) { Step FAIL input 'missing: Id'; Finish }
    if (-not $PSBoundParameters.ContainsKey('Value')) { Step FAIL input 'missing: Value'; Finish }
}
if ($Commit -and -not (Get-Command git -ErrorAction SilentlyContinue)) { Step FAIL input '-Commit needs git on PATH'; Finish }

# Read the file as bytes so the BOM and every other byte outside the edit survive.
$origBytes = [IO.File]::ReadAllBytes($yamlPath)
$bom = $origBytes.Length -ge 3 -and $origBytes[0] -eq 0xEF -and $origBytes[1] -eq 0xBB -and $origBytes[2] -eq 0xBF
$utf8 = [Text.UTF8Encoding]::new($false)
$origText = $utf8.GetString($origBytes, $(if ($bom) { 3 } else { 0 }), $origBytes.Length - $(if ($bom) { 3 } else { 0 }))
$doc = ConvertTo-StoryDoc $origText
$check = Test-StoryDoc $doc
if ($check.Problems.Count) {
    Step FAIL parse "$($check.Problems.Count) problem(s): $($check.Problems -join '; ')"
    Finish
}
Step PASS parse "$($check.Count) entries"

$memTexts = @()   # (type, text) pairs for the memlog
$summary = ''
$changed = $false
if ($mode -eq 'Add') {
    try { Add-StoryEntry $doc $fields } catch { Step FAIL add $_.Exception.Message; Finish }
    $changed = $true
    $summary = "story $($fields.id) added: $Title"
    Step PASS add "entry $($fields.id) in house format"
    $memTexts += , @($(if ($Decision) { 'decision' } else { 'event' }), $(if ($Decision) { "Story $($fields.id) ($Title): $Decision" } else { "stories.yaml: story $($fields.id) added ($Title)." }))
} elseif ($mode -eq 'Set') {
    try { $changed = Set-StoryField $doc $Id.Trim() $Set $Value } catch { Step FAIL set $_.Exception.Message; Finish }
    if ($changed) {
        Step PASS set "story $($Id.Trim()) $Set replaced"
        $summary = "story $($Id.Trim()) $Set changed"
        $memTexts += , @($(if ($Decision) { 'decision' } else { 'event' }), $(if ($Decision) { "Story $($Id.Trim()) ${Set}: $Decision" } else { "stories.yaml: story $($Id.Trim()) $Set changed." }))
    } else {
        Step SKIP set "story $($Id.Trim()) $Set already has this value"
        if ($Decision) { $memTexts += , @('decision', "Story $($Id.Trim()) ${Set} (unchanged): $Decision") }
    }
}

# Validate the result in memory before writing.
$newText = ConvertFrom-StoryDoc $doc
if ($changed) {
    $after = Test-StoryDoc (ConvertTo-StoryDoc $newText)
    if ($after.Problems.Count) { Step FAIL validate "edit rejected, nothing written: $($after.Problems -join '; ')"; Finish }
    Step PASS validate "$($after.Count) entries, ids unique, required fields present"
} elseif ($mode -eq 'Validate') {
    Step PASS validate "$($check.Count) entries, ids unique, required fields present"
}
$count = if ($changed) { $after.Count } else { $check.Count }
$checkText = "stories.yaml check: $count entries, ids unique, required fields present."

function Invoke-Memlog([string[]] $MemArgs) {
    $script = Join-Path $PSScriptRoot '../../_bmad/scripts/memlog.py'
    if (-not (Test-Path -LiteralPath $script)) { throw "memlog.py not found at $script" }
    if (Get-Command uv -ErrorAction SilentlyContinue) { $out = & uv run $script @MemArgs 2>&1 }
    else {
        # On Windows python3 is often the Store alias, so try python first there.
        $py = @($(if ($IsWindows) { 'python', 'python3' } else { 'python3', 'python' }) | Where-Object { Get-Command $_ -ErrorAction SilentlyContinue })[0]
        if (-not $py) { throw 'no python or python3 on PATH' }
        $out = & $py -I $script @MemArgs 2>&1
    }
    if ($LASTEXITCODE -ne 0) { throw "memlog.py failed: $($out | Out-String)".Trim() }
}

$wrote = $false
if ($changed) {
    if (-not $isWhatIf) {
        $body = $utf8.GetBytes($newText)
        $outBytes = if ($bom) { [byte[]](@(0xEF, 0xBB, 0xBF) + $body) } else { $body }
        $tmpPath = "$yamlPath.tmp"
        [IO.File]::WriteAllBytes($tmpPath, $outBytes)
        [IO.File]::Move($tmpPath, $yamlPath, $true)
        $wrote = $true
        $disk = Test-StoryDoc (ConvertTo-StoryDoc ([IO.File]::ReadAllText($yamlPath)))
        if ($disk.Problems.Count) {
            [IO.File]::WriteAllBytes($yamlPath, $origBytes)
            Step FAIL write "validation of the written file failed, original restored: $($disk.Problems -join '; ')"
            Finish
        }
        Step PASS write $yamlPath
    } else {
        Step SKIP write '-WhatIf: stories.yaml not written'
    }
}

if ($mode -eq 'Validate' -or $changed -or $memTexts.Count) {
    if (-not $isWhatIf) {
        $memBefore = if (Test-Path -LiteralPath $memlogPath) { [IO.File]::ReadAllBytes($memlogPath) } else { $null }
        try {
            if (-not (Test-Path -LiteralPath $memlogPath)) {
                Invoke-Memlog @('init', '--workspace', $specDir, '--field', "topic=$(Split-Path $specDir -Leaf)")
            }
            foreach ($t in $memTexts) { Invoke-Memlog @('append', '--workspace', $specDir, '--type', $t[0], "--text=$($t[1])") }
            Invoke-Memlog @('append', '--workspace', $specDir, '--type', 'event', "--text=$checkText")
            Step PASS memlog "$($memTexts.Count + 1) line(s) appended"
        } catch {
            if ($wrote) { [IO.File]::WriteAllBytes($yamlPath, $origBytes) }
            if ($null -ne $memBefore) { [IO.File]::WriteAllBytes($memlogPath, $memBefore) } elseif (Test-Path -LiteralPath $memlogPath) { Remove-Item -LiteralPath $memlogPath }
            Step FAIL memlog "$($_.Exception.Message)$(if ($wrote) { ' (stories.yaml restored)' })"
            Finish
        }
    } else {
        Step SKIP memlog '-WhatIf: memlog not written'
    }
}

if ($Commit) {
    if ($isWhatIf) {
        Step SKIP commit '-WhatIf: nothing committed'
    } else {
        Push-Location $specDir
        try {
            $inside = (& git rev-parse --is-inside-work-tree 2>$null)
            if ($LASTEXITCODE -ne 0 -or $inside -ne 'true') { Step FAIL commit 'not inside a git work tree' }
            elseif ((& git branch --show-current) -in @('main', 'master')) { Step FAIL commit 'on main: commit from a worktree branch (AGENTS.md policy)' }
            else {
                $paths = @('stories.yaml', '.memlog.md') | Where-Object { Test-Path -LiteralPath $_ }
                $addOut = & git add -- @paths 2>&1
                if ($LASTEXITCODE -ne 0) { Step FAIL commit "git add failed: $(($addOut | Out-String).Trim())"; Finish }
                & git diff --cached --quiet -- @paths
                if ($LASTEXITCODE -eq 0) { Step FAIL commit 'nothing changed in stories.yaml or .memlog.md' }
                else {
                    $msg = if ($Message) { $Message } else { "Spec $(Split-Path $specDir -Leaf): $(if ($summary) { $summary } else { 'stories.yaml checked' })" }
                    $out = & git commit -m $msg -- @paths 2>&1
                    if ($LASTEXITCODE -ne 0) { Step FAIL commit ($out | Out-String).Trim() }
                    else { Step PASS commit "$(& git rev-parse --short HEAD): $msg" }
                }
            }
        } finally { Pop-Location }
    }
}
Finish
