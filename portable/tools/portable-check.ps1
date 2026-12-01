<#
.SYNOPSIS
  Lint for the portable set (tools/portable.txt): finds Windows habits in scripts that must run on Windows, Linux and macOS.
.DESCRIPTION
  Reads tools/portable.txt (one repo-relative path per line, '#' comments), scans each file line by line and reports
  one "file:line: rule: text" line per hit. Rules: literal drive path, backslash path separator inside a quoted string,
  .exe tool name, Windows-only cmdlet or API. A line ending in "# portable-ok: <reason>" is waived (a reason is required).
  Regex lines (-match, -replace, -split, [regex], Select-String), comment lines and here-string text are not scanned.
  -File checks the given files instead of the list (used by the tests). -List prints the set.
  Exit 0 when clean, 1 on any hit or missing file.
#>
[CmdletBinding()]
param(
    [string]$Root = (Split-Path -Parent $PSScriptRoot),
    [string]$ListFile,
    [string[]]$File,
    [switch]$List
)
$ErrorActionPreference = 'Stop'
if ($File) { $File = @($File | ForEach-Object { $_ -split "," }) }
if (-not $ListFile) { $ListFile = Join-Path $Root 'tools/portable.txt' }

function Get-SetFiles {
    if (-not (Test-Path -LiteralPath $ListFile)) { Write-Output "FAIL list: $ListFile not found"; exit 1 }
    foreach ($l in Get-Content -LiteralPath $ListFile) {
        $t = $l.Trim()
        if ($t -and -not $t.StartsWith('#')) { $t }
    }
}

if ($List) { Get-SetFiles; return }

$winCmdlets = 'robocopy|Add-Type|Get-CimInstance|Get-WmiObject|Start-Service|Stop-Service|Get-Service|HKLM:|HKCU:|powershell\.exe|cmd(\.exe)?\s+/c|-ItemType\s+Junction|\$env:(SystemRoot|ProgramFiles|ProgramData|LOCALAPPDATA|APPDATA|USERPROFILE|windir)\b' # portable-ok: the rule list itself
$regexLine  = '-(i|c)?(not)?(match|replace|split)\b|\[regex\]|\[System\.Text\.RegularExpressions|Select-String|\.Matches\(|\.Match\('
# On a regex-operator line, blank only the regex operands (and -replace's replacement); the rest is still scanned.
function Hide-RegexOperands([string] $Line) {
    $q = "'[^']*'|`"[^`"]*`""
    $Line = [regex]::Replace($Line, "(?i)(-[ic]?(?:not)?(?:match|replace|split)\s+)($q)(\s*,\s*($q))?", '$1""')
    [regex]::Replace($Line, $q, { param($m) if ($m.Value -match '\\[dswbzDSWBZ.\[\](){}+*?|^$]|\(\?|^.\^') { '""' } else { $m.Value } })
}
$hits = New-Object System.Collections.Generic.List[string]
$targets = @()
if ($File) { foreach ($f in $File) { $targets += , @($f, $f) } }
else { foreach ($rel in Get-SetFiles) { $targets += , @($rel, (Join-Path $Root $rel)) } }

foreach ($t in $targets) {
    $label = $t[0]; $path = $t[1]
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { $hits.Add("${label}:0: listed file is missing"); continue }
    $n = 0; $here = $null; $block = $false
    foreach ($line in Get-Content -LiteralPath $path) {
        $n++
        if ($block) { if ($line -match '#>') { $block = $false }; continue }
        if ($line -match '^\s*<#' -and $line -notmatch '#>') { $block = $true; continue }
        if ($here) {
            if ($line -notmatch ('^' + $here)) { continue }
            $here = $null
            if ($line -match "@'\s*$") { $here = "'@" } elseif ($line -match '@"\s*$') { $here = '"@' }
            continue
        }
        if ($line -match "@'\s*$") { $here = "'@"; continue }
        if ($line -match '@"\s*$') { $here = '"@'; continue }
        $trim = $line.TrimStart()
        if ($trim.StartsWith('#')) { continue }
        if ($line -match '#\s*portable-ok\b(?<rest>.*)$') {
            if ($Matches['rest'] -match '^:\s*\S') { continue }
            $hits.Add("${label}:${n}: portable-ok waiver needs a reason: $trim"); continue
        }
        if ($line -match $regexLine) { $line = Hide-RegexOperands $line }
        $rule = $null
        if ($line -match '(?<![\w])[A-Za-z]:\\') { $rule = 'literal drive path' }
        elseif ($line -match '\b[\w.-]+\.exe\b') { $rule = '.exe tool name' }
        elseif ($line -match $winCmdlets) { $rule = 'Windows-only cmdlet or API' }
        else {
            foreach ($m in [regex]::Matches($line, "'([^']*)'|`"([^`"]*)`"")) {
                $s = $m.Value
                if ($s -match '\\[dszwDSZW](?![A-Za-z0-9_.])|\\[bB](?![A-Za-z0-9_.])|\\[(\[+*?^|{\]]|^.\^') { continue }
                if ($s -match '[\w.)}]\\([\w.]|\$[\w({])' -or $s -match "^['`"]\\\\") { $rule = 'backslash path separator'; break }
            }
        }
        if ($rule) { $hits.Add("${label}:${n}: ${rule}: $trim") }
    }
}
if (-not $targets.Count) { Write-Output 'FAIL portable-check: no files to check (the list names none)'; exit 1 }
if ($hits.Count) {
    $hits | ForEach-Object { Write-Output $_ }
    Write-Output "FAIL portable-check: $($hits.Count) hit(s)"
    exit 1
}
Write-Output "PASS portable-check: $($targets.Count) file(s) clean"
exit 0
