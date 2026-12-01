#Requires -Version 7
<#
.SYNOPSIS
  Tests tools/spec/story.ps1 and story-lib.ps1 on fixture spec folders in a temp directory (LF and CRLF copies, a
  real memlog through _bmad/scripts/memlog.py), and re-renders this repo's stories.yaml entries to compare the
  library's wrapping with today's files.
.EXAMPLE
  pwsh -NoProfile -File tools/spec/tests/run-story-tests.ps1
#>
$ErrorActionPreference = 'Stop'
$workspace = Split-Path (Split-Path (Split-Path $PSScriptRoot))
$story = Join-Path $workspace 'tools/spec/story.ps1'
$pwsh = (Get-Process -Id $PID).Path
$tmp = Join-Path ([IO.Path]::GetTempPath()) "nn-story-tests-$PID"
. (Join-Path $workspace 'tools/spec/story-lib.ps1')

$script:passed = 0; $script:failed = 0
function Ok([bool] $cond, [string] $name, $detail) {
    if ($cond) { $script:passed++; Write-Host "PASS $name" }
    else { $script:failed++; Write-Host "FAIL $name$(if ($null -ne $detail) { " -- $detail" })" }
}
function Run([string[]] $ToolArgs) {
    $out = & $pwsh -NoProfile -NonInteractive -File $story @ToolArgs 2>&1 | Out-String
    [pscustomobject]@{ Code = $LASTEXITCODE; Out = $out }
}
$n = 0
function New-Spec([string] $Eol, [string] $Text) {
    $script:n++
    $d = Join-Path $tmp "s$script:n"
    New-Item -ItemType Directory -Force $d | Out-Null
    [IO.File]::WriteAllText((Join-Path $d 'stories.yaml'), $Text.Replace("`n", $Eol))
    $d
}
function Yaml([string] $d) { [IO.File]::ReadAllText((Join-Path $d 'stories.yaml')) }
function Memlog([string] $d) { $p = Join-Path $d '.memlog.md'; if (Test-Path $p) { [IO.File]::ReadAllText($p) } else { '' } }

$base = @'
- id: "1"
  title: Plain title
  description: >-
    First description, short.
  spec_checkpoint: false
  invoke_dev_with: >-
    Do it.
- id: "2"
  title: 'Single ''quoted'' title'
  description: >-
    Second description.
  spec_checkpoint: true
  done_checkpoint: false
  invoke_dev_with: >-
    Do it too.
- id: "3"
  title: "Third"
  description: >-
    Third description.
  invoke_dev_with: >-
    Third invoke.
'@.Replace("`r`n", "`n") + "`n"
$longText = (1..60 | ForEach-Object { "word$_" }) -join ' '

try {
    # The real memlog.py belongs to BMAD, which is not in the CI mirror. Under NN_CI=1 without it, run a temp copy of
    # the tool beside a minimal stand-in that writes the same .memlog.md lines ("- (type) text"), so the cases still run.
    if ($env:NN_CI -eq '1' -and -not (Test-Path -LiteralPath (Join-Path $workspace '_bmad/scripts/memlog.py'))) {
        $stubWs = Join-Path $tmp 'stub-ws'
        New-Item -ItemType Directory -Force (Join-Path $stubWs 'tools/spec'), (Join-Path $stubWs '_bmad/scripts') | Out-Null
        Copy-Item (Join-Path $workspace 'tools/spec/story.ps1'), (Join-Path $workspace 'tools/spec/story-lib.ps1') (Join-Path $stubWs 'tools/spec')
        $stubPy = @'
import argparse, os
ap = argparse.ArgumentParser()
ap.add_argument("cmd")
ap.add_argument("--workspace")
ap.add_argument("--field", action="append", default=[])
ap.add_argument("--type")
ap.add_argument("--text")
a = ap.parse_args()
path = os.path.join(a.workspace, ".memlog.md")
if a.cmd == "init":
    open(path, "w", encoding="utf-8", newline="\n").write("---\n" + "".join(f + "\n" for f in a.field) + "---\n\n")
else:
    open(path, "a", encoding="utf-8", newline="\n").write("- (" + (a.type or "note") + ") " + a.text + "\n")
'@
        [IO.File]::WriteAllText((Join-Path $stubWs '_bmad/scripts/memlog.py'), $stubPy.Replace("`r`n", "`n"))
        $story = Join-Path $stubWs 'tools/spec/story.ps1'
        Write-Host 'NOTE (CI): _bmad/scripts/memlog.py (BMAD, private) is not in the mirror; the cases use a minimal stand-in memlog.py'
    }
    foreach ($eol in "`n", "`r`n") {
        $label = if ($eol -eq "`n") { 'LF' } else { 'CRLF' }

        # Add: house format, wrap at 116, memlog, other bytes unchanged, EOL kept.
        $d = New-Spec $eol $base
        $before = Yaml $d
        $r = Run @('-Spec', $d, '-Add', '-Id', '4', '-Title', 'Fourth "quoted" \ title', '-Description', $longText, '-InvokeDevWith', 'Short.', '-SpecCheckpoint', 'false')
        $after = Yaml $d
        Ok ($r.Code -eq 0 -and $r.Out -match 'PASS add') "$label add: exit 0 and PASS lines" $r.Out
        Ok ($after.StartsWith($before)) "$label add: every earlier byte unchanged"
        $added = $after.Substring($before.Length)
        $lines = $added -split "`r?`n" | Where-Object { $_ }
        Ok (($lines | Measure-Object Length -Maximum).Maximum -le 116) "$label add: no line over 116 columns"
        Ok ($lines[0] -eq '- id: "4"' -and $lines[1] -eq '  title: "Fourth \"quoted\" \\ title"' -and $lines[2] -eq '  description: >-') "$label add: id, title and description heads"
        Ok (($lines | Where-Object { $_ -match '^  [a-z_]+:' } | ForEach-Object { ($_ -split ':')[0].Trim() }) -join ',' -eq 'title,description,spec_checkpoint,invoke_dev_with') "$label add: field order"
        Ok ($lines -contains '  spec_checkpoint: false') "$label add: plain checkpoint"
        Ok ((($after -replace "`r`n", '') -notmatch "`n") -eq ($eol -eq "`r`n") -and ($eol -eq "`r`n" -or $after -notmatch "`r")) "$label add: EOL kept"
        $words = (($lines | Where-Object { $_ -match '^    ' }) -join ' ') -split '\s+' | Where-Object { $_ }
        Ok (($words -join ' ') -eq "$longText Short.") "$label add: text round-trips through the wrap"
        $ml = Memlog $d
        Ok ($ml -match '\(event\) stories\.yaml: story 4 added' -and $ml -match '\(event\) stories\.yaml check: 4 entries, ids unique, required fields present\.') "$label add: memlog event and check lines" $ml
        $e = (Read-StoryEntries (ConvertTo-StoryDoc $after)).Entries | Where-Object Id -eq '4'
        Ok (($e.Fields | Where-Object Key -eq 'title').Value -eq 'Fourth "quoted" \ title') "$label add: quotes and backslash round-trip"

        # Add with a decision.
        $r = Run @('-Spec', $d, '-Add', '-Id', '5', '-Title', 'Fifth', '-Description', 'D', '-InvokeDevWith', 'W', '-Decision', 'No plan stop, user 2026-11-30')
        Ok ($r.Code -eq 0 -and (Memlog $d) -match '\(decision\) Story 5 \(Fifth\): No plan stop, user 2026-11-30') "$label add: -Decision goes into a (decision) line" $r.Out

        # Duplicate id and missing field: nothing written.
        $snap = Yaml $d; $snapMl = Memlog $d
        $r = Run @('-Spec', $d, '-Add', '-Id', '4', '-Title', 'T', '-Description', 'D', '-InvokeDevWith', 'W')
        Ok ($r.Code -eq 1 -and $r.Out -match 'FAIL add: id 4 already exists' -and (Yaml $d) -ceq $snap -and (Memlog $d) -ceq $snapMl) "$label add duplicate: FAIL, nothing written" $r.Out
        $r = Run @('-Spec', $d, '-Add', '-Id', '9', '-Title', 'T', '-InvokeDevWith', 'W')
        Ok ($r.Code -eq 1 -and $r.Out -match 'FAIL input: missing: Description' -and (Yaml $d) -ceq $snap) "$label add missing field: FAIL naming it" $r.Out

        # Set: only that field of that entry changes.
        $d = New-Spec $eol $base
        $before = Yaml $d
        $r = Run @('-Spec', $d, '-Set', 'invoke_dev_with', '-Id', '2', '-Value', $longText)
        $after = Yaml $d
        $expect = $before.Replace("    Do it too.$eol", ((Format-StoryBlockLines $longText) -join $eol) + $eol)
        Ok ($r.Code -eq 0 -and $after -ceq $expect) "$label set: only that field replaced and rewrapped" $r.Out
        $snap = Yaml $d
        foreach ($case in @(
                @('id', '-Id', '2', '-Value', 'x'), @('nope', '-Id', '2', '-Value', 'x'),
                @('title', '-Id', '99', '-Value', 'x'), @('done_checkpoint', '-Id', '2', '-Value', 'maybe'))) {
            $r = Run (@('-Spec', $d, '-Set') + $case)
            Ok ($r.Code -eq 1 -and $r.Out -match 'FAIL set' -and (Yaml $d) -ceq $snap) "$label set $($case[0]) $($case[4]): FAIL, file unchanged" $r.Out
        }

        # Checkpoints: replace in place and insert in order.
        $r = Run @('-Spec', $d, '-Set', 'done_checkpoint', '-Id', '2', '-Value', 'true')
        Ok ($r.Code -eq 0 -and (Yaml $d) -ceq $snap.Replace("  done_checkpoint: false", "  done_checkpoint: true")) "$label set checkpoint: replaced in place" $r.Out
        $r = Run @('-Spec', $d, '-Set', 'done_checkpoint', '-Id', '3', '-Value', 'false')
        $e3 = (Read-StoryEntries (ConvertTo-StoryDoc (Yaml $d))).Entries | Where-Object Id -eq '3'
        Ok ($r.Code -eq 0 -and (($e3.Fields | ForEach-Object Key) -join ',') -eq 'id,title,description,done_checkpoint,invoke_dev_with') "$label set checkpoint: inserted in field order" $r.Out
        $r = Run @('-Spec', $d, '-Set', 'spec_checkpoint', '-Id', '3', '-Value', 'true')
        $e3 = (Read-StoryEntries (ConvertTo-StoryDoc (Yaml $d))).Entries | Where-Object Id -eq '3'
        Ok ($r.Code -eq 0 -and (($e3.Fields | ForEach-Object Key) -join ',') -eq 'id,title,description,spec_checkpoint,done_checkpoint,invoke_dev_with') "$label set checkpoint: spec before done" $r.Out

        # Setting a title or a block field to its own value changes nothing.
        $snap = Yaml $d
        $r = Run @('-Spec', $d, '-Set', 'title', '-Id', '1', '-Value', 'Plain title')
        Ok ($r.Code -eq 0 -and (Yaml $d) -ceq $snap -and $r.Out -match 'SKIP set') "$label set title to its own value: unchanged" $r.Out
        $r = Run @('-Spec', $d, '-Set', 'description', '-Id', '1', '-Value', 'First description, short.')
        Ok ($r.Code -eq 0 -and (Yaml $d) -ceq $snap) "$label set description to its own value: byte for byte" $r.Out

        # Validate.
        $d = New-Spec $eol $base
        $r = Run @('-Spec', $d, '-Validate')
        Ok ($r.Code -eq 0 -and $r.Out -match 'PASS validate: 3 entries' -and (Memlog $d) -match 'stories\.yaml check: 3 entries') "$label validate: count and check event" $r.Out
        $dup = New-Spec $eol ($base + $base.Substring(0, $base.IndexOf('- id: "2"')))
        $r = Run @('-Spec', $dup, '-Validate')
        Ok ($r.Code -eq 1 -and $r.Out -match 'duplicate id 1') "$label validate: duplicate id FAILs" $r.Out
        $nof = New-Spec $eol ($base.Replace("  invoke_dev_with: >-`n    Third invoke.`n", ''))
        $r = Run @('-Spec', $nof, '-Validate')
        Ok ($r.Code -eq 1 -and $r.Out -match 'lacks invoke_dev_with') "$label validate: missing field FAILs" $r.Out
        $bad = New-Spec $eol ($base + "garbage line`n")
        $r = Run @('-Spec', $bad, '-Validate')
        Ok ($r.Code -eq 1 -and $r.Out -match 'cannot parse') "$label validate: unparsable line FAILs" $r.Out
        $badcp = New-Spec $eol ($base.Replace('spec_checkpoint: true', 'spec_checkpoint: yes'))
        $r = Run @('-Spec', $badcp, '-Validate')
        Ok ($r.Code -eq 1 -and $r.Out -match 'not true or false') "$label validate: bad checkpoint FAILs" $r.Out

        # WhatIf: nothing written, not even the memlog.
        $d = New-Spec $eol $base
        $snap = Yaml $d
        $r = Run @('-Spec', $d, '-Add', '-Id', '4', '-Title', 'T', '-Description', 'D', '-InvokeDevWith', 'W', '-WhatIf')
        Ok ($r.Code -eq 0 -and (Yaml $d) -ceq $snap -and -not (Test-Path (Join-Path $d '.memlog.md')) -and $r.Out -match 'SKIP write') "$label WhatIf add: nothing written" $r.Out
        $r = Run @('-Spec', $d, '-Validate', '-WhatIf')
        Ok ($r.Code -eq 0 -and $r.Out -match 'PASS validate' -and -not (Test-Path (Join-Path $d '.memlog.md'))) "$label WhatIf validate: PASS lines, no memlog" $r.Out
    }

    # BOM kept.
    $d = Join-Path $tmp 'bom'; New-Item -ItemType Directory -Force $d | Out-Null
    [IO.File]::WriteAllBytes((Join-Path $d 'stories.yaml'), [byte[]](@(0xEF, 0xBB, 0xBF) + [Text.UTF8Encoding]::new($false).GetBytes($base.Replace('Third description.', 'Third caf' + [char]0xE9 + '.'))))
    $r = Run @('-Spec', $d, '-Set', 'invoke_dev_with', '-Id', '1', '-Value', 'Cafe')
    $bytes = [IO.File]::ReadAllBytes((Join-Path $d 'stories.yaml'))
    Ok ($r.Code -eq 0 -and $bytes[0] -eq 0xEF -and $bytes[2] -eq 0xBF -and [Text.Encoding]::UTF8.GetString($bytes) -match 'Third caf.\.') 'BOM and non-ASCII text kept' $r.Out

    # Commit: a git work tree with an unrelated dirty file that must not be staged.
    $repo = Join-Path $tmp 'repo'; New-Item -ItemType Directory -Force $repo | Out-Null
    $d = Join-Path $repo 'spec'; New-Item -ItemType Directory -Force $d | Out-Null
    [IO.File]::WriteAllText((Join-Path $d 'stories.yaml'), $base)
    [IO.File]::WriteAllText((Join-Path $repo 'other.txt'), 'x')
    & git -C $repo init -q -b work 2>&1 | Out-Null
    & git -C $repo -c user.name=t -c user.email=t@t add -A 2>&1 | Out-Null
    & git -C $repo -c user.name=t -c user.email=t@t commit -q -m init 2>&1 | Out-Null
    [IO.File]::WriteAllText((Join-Path $repo 'other.txt'), 'changed')
    $env:GIT_AUTHOR_NAME = 't'; $env:GIT_AUTHOR_EMAIL = 't@t'; $env:GIT_COMMITTER_NAME = 't'; $env:GIT_COMMITTER_EMAIL = 't@t'
    $r = Run @('-Spec', $d, '-Add', '-Id', '4', '-Title', 'T', '-Description', 'D', '-InvokeDevWith', 'W', '-Commit', '-Message', 'my message')
    $files = (& git -C $repo show --name-only --format=%s HEAD | Where-Object { $_ }) -join '|'
    Ok ($r.Code -eq 0 -and $files -eq 'my message|spec/.memlog.md|spec/stories.yaml') '-Commit: the two files, the given message' "$($r.Out) $files"
    Ok ((& git -C $repo status --porcelain) -match 'other\.txt') '-Commit: other changes left alone'
    $r = Run @('-Spec', $d, '-Validate', '-Commit')
    Ok ($r.Code -eq 0 -and (& git -C $repo log --format=%s -1) -match 'stories.yaml checked') '-Commit with a validate: memlog check line committed' $r.Out
    $r = Run @('-Spec', $d, '-Set', 'title', '-Id', '1', '-Value', 'Plain title', '-Commit')
    Ok ($r.Code -eq 1 -and $r.Out -match 'FAIL commit: nothing changed') '-Commit with no change: FAIL' $r.Out
    & git -C $repo checkout -q -b main 2>&1 | Out-Null
    $r = Run @('-Spec', $d, '-Set', 'title', '-Id', '1', '-Value', 'On main', '-Commit')
    Ok ($r.Code -eq 1 -and $r.Out -match 'FAIL commit: on main') '-Commit on main: FAIL' $r.Out
    & git -C $repo checkout -q work 2>&1 | Out-Null
    & git -C $repo checkout -q -- . 2>&1 | Out-Null

    # Decision text starting with a dash goes through; a no-op -Set still records its decision.
    $dash = New-Spec "`n" $base
    $r = Run @('-Spec', $dash, '-Set', 'title', '-Id', '1', '-Value', 'Plain title', '-Decision:-1 day: keep it')
    Ok ($r.Code -eq 0 -and (Memlog $dash) -match '\(decision\) Story 1 title \(unchanged\): -1 day: keep it') 'dash-leading decision, no-op set still logged' "$($r.Out) $(Memlog $dash)"

    # memlog failure: stories.yaml and the memlog are restored (a workspace copy whose memlog.py exits 1).
    $ws = Join-Path $tmp 'ws'
    New-Item -ItemType Directory -Force (Join-Path $ws 'tools/spec'), (Join-Path $ws '_bmad/scripts') | Out-Null
    Copy-Item (Join-Path $workspace 'tools/spec/story.ps1'), (Join-Path $workspace 'tools/spec/story-lib.ps1') (Join-Path $ws 'tools/spec')
    [IO.File]::WriteAllText((Join-Path $ws '_bmad/scripts/memlog.py'), "import sys`nsys.exit(1)`n")
    $bad = New-Spec "`n" $base
    $before = [IO.File]::ReadAllBytes((Join-Path $bad 'stories.yaml'))
    $out = & $pwsh -NoProfile -NonInteractive -File (Join-Path $ws 'tools/spec/story.ps1') -Spec $bad -Add -Id 9 -Title T -Description D -InvokeDevWith W 2>&1 | Out-String
    $after = [IO.File]::ReadAllBytes((Join-Path $bad 'stories.yaml'))
    Ok ($LASTEXITCODE -eq 1 -and $out -match 'FAIL memlog' -and $out -match 'restored' -and ($before -join ',') -eq ($after -join ',') -and -not (Test-Path (Join-Path $bad '.memlog.md'))) 'memlog failure: stories.yaml and memlog restored' $out

    $plain = New-Spec "`n" $base
    $r = Run @('-Spec', $plain, '-Set', 'title', '-Id', '1', '-Value', 'New', '-Commit')
    Ok ($r.Code -eq 1 -and $r.Out -match 'FAIL commit: not inside a git work tree') '-Commit outside a work tree: FAIL' $r.Out

    # Re-wrap check on this repo's own files: every >- field re-rendered by the library.
    $specs = Join-Path $workspace '_bmad-output/specs'
    $total = 0; $same = 0; $own = 0; $ownSame = 0; $diff = @()
    $skipRewrap = $env:NN_CI -eq '1' -and -not (Test-Path -LiteralPath $specs)
    if ($skipRewrap) { Write-Host 'SKIP (CI): the re-wrap check reads this workspace''s own stories.yaml files, which are not in the mirror' }
    foreach ($f in $(if (-not $skipRewrap) { Get-ChildItem $specs -Recurse -Filter stories.yaml })) {
        $isOwn = $f.Directory.Name -eq 'spec-workflow-tooling-v1'
        $text = [IO.File]::ReadAllText($f.FullName)
        $doc = ConvertTo-StoryDoc $text
        foreach ($e in (Read-StoryEntries $doc).Entries) {
            foreach ($fl in $e.Fields | Where-Object { $_.Key -in $script:StoryBlockFields -and $_.Head -eq '>-' }) {
                $total++
                $cur = $doc.Lines.GetRange($fl.Start, $fl.End - $fl.Start) -join "`n"
                $new = (Format-StoryField $fl.Key $fl.Value) -join "`n"
                $ok = $cur -ceq $new
                if ($ok) { $same++ } else { $diff += "$($f.Directory.Name) id $($e.Id) $($fl.Key)" }
                if ($isOwn) { $own++; if ($ok) { $ownSame++ } }
            }
        }
    }
    if (-not $skipRewrap) { Ok ($own -gt 0 -and $own -eq $ownSame) "re-wrap: spec-workflow-tooling-v1's $own >- fields render byte for byte" ($diff -match 'workflow-tooling' -join '; ') }
    Write-Host "NOTE re-wrap across all specs: $same of $total >- fields re-render identically ($($total - $same) differ, e.g. wrapped by hand or at 120 columns)"
} finally {
    Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
    Remove-Item Env:GIT_AUTHOR_NAME, Env:GIT_AUTHOR_EMAIL, Env:GIT_COMMITTER_NAME, Env:GIT_COMMITTER_EMAIL -ErrorAction SilentlyContinue
}

Write-Host "$script:passed passed, $script:failed failed"
if ($script:failed -gt 0) { exit 1 }
