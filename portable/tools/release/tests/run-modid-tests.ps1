#Requires -Version 7.5
<#
.SYNOPSIS
  Checks the PowerShell mod id normalizer (../modid.ps1) against the shared cases, and its copies.
.DESCRIPTION
  - Runs every case in modid-cases.json through ConvertTo-ModId in a child pwsh and, when present, a child
    Windows PowerShell 5.1 (powershell.exe): the normalized id or the exact refusal message must match.
  - Checks Test-ModDisplayName, Get-ModPart, Test-ModIdOwner and Get-Ue4ssBuiltinMods in this process.
  - Checks that the "# BEGIN modid" .. "# END modid" blocks in verify.ps1 and base-pack/Install-NNMods.ps1 equal
    modid.ps1's, and that the block is ASCII.
  - Checks that mods/Nucleus/test/unit/fixtures/modid-cases.json equals the canonical cases file (skipped with a
    note when mods/Nucleus is absent, as in a workspace worktree).
  - Checks Test-ModJson (the mod.json rules release.ps1 and the ci repo share) lists every failure in release order.
  - Runs tools/site/sync-fixtures.ps1 -Check on site/ (skipped when absent or under NN_CI=1) and its drift check on
    temp copies.
  - Runs tools/ci/sync.ps1 -Check: the ci repo's generated copies (ci/modid.ps1, ci/modid-cases.json,
    ci/ue4ss-builtins.json) equal the canonical files (skipped with a note when ci/ is absent, as for Nucleus).
  Copies are compared byte for byte after CRLF -> LF, since git's autocrlf picks the line endings per checkout.
  Writes only under a temp folder, which it deletes. Prints PASS/FAIL per step and exits 1 if any step failed.
.EXAMPLE
  pwsh -NoProfile -File tools/release/tests/run-modid-tests.ps1
#>
$ErrorActionPreference = 'Stop'
$release = Split-Path $PSScriptRoot
$root = Split-Path (Split-Path $release)
$modid = Join-Path $release 'modid.ps1'
$cases = Join-Path $PSScriptRoot 'modid-cases.json'
$script:failed = 0
$script:total = 0

function Step([string] $name, [scriptblock] $check) {
    $script:total++
    $problems = [Collections.Generic.List[string]]::new()
    try { & $check $problems } catch { $problems.Add("runner failure: $($_.Exception.Message)") }
    if ($problems.Count) {
        $script:failed++
        Write-Host "FAIL $name" -ForegroundColor Red
        foreach ($p in $problems) { Write-Host "     $p" }
    } else {
        Write-Host "PASS $name" -ForegroundColor Green
    }
}

function Text-Lf([string] $path) { ([IO.File]::ReadAllText($path, [Text.UTF8Encoding]::new($false))) -replace "`r`n", "`n" }

# The marked block of a file (markers included), or $null with a reason in $why.
function Get-Block([string] $path) {
    $t = Text-Lf $path
    $b = [regex]::Matches($t, '(?m)^# BEGIN modid$')
    $e = [regex]::Matches($t, '(?m)^# END modid$')
    if ($b.Count -ne 1 -or $e.Count -ne 1 -or $e[0].Index -lt $b[0].Index) {
        return @{ Text = $null; Why = "expected one '# BEGIN modid' then one '# END modid', found $($b.Count) and $($e.Count)" }
    }
    return @{ Text = $t.Substring($b[0].Index, $e[0].Index + $e[0].Length - $b[0].Index); Why = $null }
}

$tmp = Join-Path ([IO.Path]::GetTempPath()) "nn-modid-tests-$([guid]::NewGuid().ToString('N').Substring(0, 8))"
$null = New-Item -ItemType Directory $tmp
try {
    $doc = Get-Content -LiteralPath $cases -Raw | ConvertFrom-Json -Depth 16 -NoEnumerate
    $list = @($doc.cases)

    # Child runner: dot-sources modid.ps1, runs every case, writes name/id/error as JSON. Runs in 5.1 and 7.
    $runner = Join-Path $tmp 'runner.ps1'
    Set-Content -LiteralPath $runner -Encoding ascii -Value @'
param([string] $Modid, [string] $Cases, [string] $Out)
$ErrorActionPreference = 'Stop'
. $Modid
$doc = [IO.File]::ReadAllText($Cases, (New-Object Text.UTF8Encoding $false)) | ConvertFrom-Json
$rows = New-Object Collections.ArrayList
foreach ($c in $doc.cases) {
    $r = ConvertTo-ModId $c.input
    $null = $rows.Add([pscustomobject] @{ name = $c.name; id = $r.Id; error = $r.Error; keys = (@($r.Keys) | Sort-Object) -join ',' })
}
[IO.File]::WriteAllText($Out, (ConvertTo-Json -InputObject $rows.ToArray() -Depth 4), (New-Object Text.UTF8Encoding $false))
'@

    $shells = [ordered] @{ pwsh = (Get-Process -Id $PID).Path }
    $ps51 = if ($IsWindows) { Join-Path $env:SystemRoot 'System32/WindowsPowerShell/v1.0/powershell.exe' } # portable-ok: Windows PowerShell 5.1 is Windows-only, guarded by $IsWindows
    if ($ps51 -and (Test-Path -LiteralPath $ps51)) { $shells['powershell 5.1'] = $ps51 }
    else { Write-Host 'NOTE Windows PowerShell 5.1 not available: the cases run under pwsh only' -ForegroundColor Yellow }

    foreach ($shell in $shells.Keys) {
        Step "cases under $shell ($($list.Count) cases)" {
            param($problems)
            $out = Join-Path $tmp "out-$($shell -replace '\W', '').json"
            $log = @(& $shells[$shell] -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $runner -Modid $modid -Cases $cases -Out $out 2>&1 | ForEach-Object { "$_" })
            if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $out)) { $problems.Add("runner exit $LASTEXITCODE`: $($log -join ' | ')"); return }
            $rows = @(Get-Content -LiteralPath $out -Raw | ConvertFrom-Json)
            if ($rows.Count -ne $list.Count) { $problems.Add("got $($rows.Count) results for $($list.Count) cases"); return }
            for ($i = 0; $i -lt $list.Count; $i++) {
                $c = $list[$i]; $r = $rows[$i]
                if ($r.keys -cne 'Error,Id') { $problems.Add("$($c.name): result keys '$($r.keys)', expected Error,Id") }
                $wantId = if ($c.PSObject.Properties.Name -ccontains 'id') { $c.id } else { $null }
                $wantErr = if ($c.PSObject.Properties.Name -ccontains 'error') { $c.error } else { $null }
                if ($r.id -cne $wantId -or $r.error -cne $wantErr) {
                    $problems.Add("$($c.name): got id '$($r.id)' error '$($r.error)', expected id '$wantId' error '$wantErr'")
                }
            }
        }
    }

    Step 'the cases cover every refusal class, the 200/201 boundary and a non-string' {
        param($problems)
        $errors = @($list | Where-Object { $_.PSObject.Properties.Name -ccontains 'error' } | ForEach-Object { $_.error } | Sort-Object -Unique)
        foreach ($want in 'must be a string', 'must not be empty', 'at most 200', 'not a URL', 'other than GitHub', 'needs a namespace', 'only a-z') {
            if (-not ($errors | Where-Object { $_.Contains($want) })) { $problems.Add("no case refused with '$want'") }
        }
        $lens = @($list | Where-Object { $_.input -is [string] } | ForEach-Object { $_.input.Length })
        if ($lens -notcontains 200 -or $lens -notcontains 201) { $problems.Add('no 200- and 201-character inputs') }
        if (-not ($list | Where-Object { $_.input -isnot [string] })) { $problems.Add('no non-string input') }
        if (-not ($list | Where-Object { $_.input -ceq 'GitHub.com/NuclearNightmare-Community.Waypoints' -and $_.id -ceq 'nuclearnightmare-community.waypoints' })) {
            $problems.Add('no GitHub.com/NuclearNightmare-Community.Waypoints case')
        }
    }

    . $modid

    Step 'Test-ModDisplayName' {
        param($problems)
        foreach ($good in 'Waypoints', 'A', ('x' * 64), 'Random Mode', "Caf$([char]0xE9)") {
            $m = Test-ModDisplayName $good
            if ($null -ne $m) { $problems.Add("'$good' refused: $m") }
        }
        foreach ($bad in @($null, 5, '', ('x' * 65), ' Lead', 'Trail ', "Tab`there", "New`nline", "Del$([char]0x7F)", "Nul$([char]0)")) {
            if ($null -eq (Test-ModDisplayName $bad)) { $problems.Add("'$bad' accepted") }
        }
    }

    # Distribution story 14. verify.ps1 and the installer carry this block byte for byte (checked below), so these
    # cases cover their scope checks too.
    Step 'Test-ModScope' {
        param($problems)
        if (($ModScopes -join ',') -cne 'client,host,host-plus,both') { $problems.Add("`$ModScopes is '$($ModScopes -join ',')'") }
        foreach ($good in 'client', 'host', 'host-plus', 'both') {
            $m = Test-ModScope $good
            if ($null -ne $m) { $problems.Add("'$good' refused: $m") }
        }
        foreach ($bad in @('all', 'either', 'Host', 'BOTH', 'host-plus ', '', $null, 5)) {
            $m = Test-ModScope $bad
            $shown = if ($null -eq $bad) { '' } else { [string] $bad }
            if ($m -cne "scope: '$shown' is not one of client, host, host-plus, both") { $problems.Add("'$bad': got '$m'") }
        }
        $m = Test-ModScope ('x' * 41)
        if ($m -cne "scope: '$('x' * 40)...' is not one of client, host, host-plus, both") { $problems.Add("a 41-character scope: got '$m'") }
    }

    Step 'Get-ModPart' {
        param($problems)
        if ((Get-ModPart 'nuclearnightmare-community.base-installer') -cne 'base-installer') { $problems.Add('base-installer') }
        if ((Get-ModPart 'a.b') -cne 'b') { $problems.Add('a.b') }
    }

    Step 'Test-ModIdOwner' {
        param($problems)
        $okRows = @(
            @('nuclearnightmare-community.hud-clock', 'NuclearNightmare-Community/hud-clock', $false),
            @('GitHub.com/NuclearNightmare-Community.HUD-Clock', 'nuclearnightmare-community/HUD-CLOCK', $false),
            @('nuclearnightmare-community.base-installer', 'NuclearNightmare-Community/base', $true)
        )
        foreach ($r in $okRows) {
            $m = Test-ModIdOwner -Id $r[0] -Repo $r[1] -Installer:$r[2]
            if ($null -ne $m) { $problems.Add("$($r[0]) from $($r[1]) refused: $m") }
        }
        $badRows = @(
            @('nuclearnightmare-community.hud-clock', 'Other/hud-clock', $false),
            @('nuclearnightmare-community.hud-clock', 'NuclearNightmare-Community/hud-clocks', $false),
            @('nuclearnightmare-community.base-installer', 'NuclearNightmare-Community/base', $false),
            @('nuclearnightmare-community.base', 'NuclearNightmare-Community/base', $true),
            @('nuclearnightmare-community.my-mod', 'NuclearNightmare-Community/my.mod', $false),
            @('nuclearnightmare-community.hud-clock', 'hud-clock', $false),
            @('hud-clock', 'NuclearNightmare-Community/hud-clock', $false),
            @('nuclearnightmare-community.k', "NuclearNightmare-Community/$([char]0x212A)", $false)
        )
        foreach ($r in $badRows) {
            $m = Test-ModIdOwner -Id $r[0] -Repo $r[1] -Installer:$r[2]
            if ($null -eq $m) { $problems.Add("$($r[0]) from $($r[1]) (installer $($r[2])) accepted") }
        }
        $m = Test-ModIdOwner -Id 'nuclearnightmare-community.hud-clock' -Repo 'Other/hud-clock'
        if (-not ($m.Contains('nuclearnightmare-community.hud-clock') -and $m.Contains('Other/hud-clock'))) { $problems.Add("message doesn't name the id and repo: $m") }
    }

    Step 'Get-Ue4ssBuiltinMods reads base-pack/base.json' {
        param($problems)
        $names = Get-Ue4ssBuiltinMods -BaseJson (Join-Path $root 'base-pack/base.json')
        foreach ($want in 'BPModLoaderMod', 'BPML_GenericFunctions', 'Keybinds', 'ConsoleCommandsMod', 'shared') {
            if ($names -cnotcontains $want) { $problems.Add("missing $want (got $($names -join ', '))") }
        }
        if ($names -ccontains 'mods.txt' -or $names -ccontains 'mods.json') { $problems.Add('a file was taken for a folder') }
    }

    Step 'Test-ModJson lists every failure, in release.ps1''s order' {
        param($problems)
        $builtins = Get-Ue4ssBuiltinMods -BaseJson (Join-Path $root 'base-pack/base.json')
        $good = '{"id":"GitHub.com/NuclearNightmare-Community.Fixture","name":"Fixture","version":"0.3.0","description":"A fixture mod.","categories":["qol"],"scope":"client","game":{"version":"V8.2.3","build":"1"},"ue4ss":"' + $PinnedUe4ss + '","dependsOn":[{"id":"NuclearNightmare-Community.Nucleus","version":">=0.1.0","x":1}]}'
        $r = Test-ModJson -Mod ($good | ConvertFrom-Json) -Builtins $builtins -TagVersion '0.3.0'
        if ($r.Errors.Count) { $problems.Add("a good mod.json has errors: $($r.Errors -join '; ')") }
        if (($r.DependsOn | ConvertTo-Json -Compress) -cne '{"id":"nuclearnightmare-community.nucleus","version":">=0.1.0","x":1}') { $problems.Add("dependsOn not normalized: $($r.DependsOn | ConvertTo-Json -Compress)") }
        $m = $good | ConvertFrom-Json
        $m.id = 'www.github.com/x.y'; $m.scope = 'All'; $m.ue4ss = 'v1'; $m.PSObject.Properties.Remove('version')
        $m.PSObject.Properties.Remove('description'); $m.categories = @('fun')
        $m.dependsOn = @([pscustomobject]@{ id = 'keybinds'; version = '1' }, 'x')
        $want = @(
            'mod.json field version: missing or not a non-empty string',
            "mod.json field id: 'www.github.com/x.y': an id is not a URL; use <owner>.<mod> or github.com/<owner>.<mod>",
            "mod.json field scope: 'All' is not one of client, host, host-plus, both",
            "mod.json field ue4ss: 'v1' is not the pinned $PinnedUe4ss",
            'mod.json field description: missing or not a string',
            "mod.json field categories[0]: 'fun' is not one of $($ModCategories -join ', ') (categories.md)",
            "mod.json field dependsOn[0]: 'keybinds' is the UE4SS built-in mod Keybinds; UE4SS always ships it, so a released mod doesn't list it",
            'mod.json field dependsOn[1]: not an object with string id and version'
        )
        $got = (Test-ModJson -Mod $m -Builtins $builtins).Errors
        if (($got -join "`n") -cne ($want -join "`n")) { $problems.Add("got:`n       $($got -join "`n       ")") }
        if ((Test-ModJson -Mod $null).Errors[0] -cne 'mod.json is not a JSON object') { $problems.Add('a non-object is not refused') }
    }

    Step 'Test-ModJson: game.unverified is absent or exactly "allow"' {
        param($problems)
        $builtins = Get-Ue4ssBuiltinMods -BaseJson (Join-Path $root 'base-pack/base.json')
        $tpl = '{"id":"NuclearNightmare-Community.Fixture","name":"Fixture","version":"0.3.0","description":"A fixture mod.","categories":["qol"],"scope":"client","game":{"version":"V8.3.3","build":"27145386"@U@},"ue4ss":"' + $PinnedUe4ss + '","dependsOn":[]}'
        $ok = $tpl.Replace('@U@', ',"unverified":"allow"'), $tpl.Replace('@U@', '')
        foreach ($j in $ok) {
            $r = Test-ModJson -Mod ($j | ConvertFrom-Json) -Builtins $builtins
            if ($r.Errors.Count) { $problems.Add("good mod.json refused: $($r.Errors -join '; ')") }
        }
        $cases = [ordered]@{ '"deny"' = 'deny'; '"Allow"' = 'Allow'; '""' = ''; 'true' = 'True'; '1' = '1'; 'null' = 'null'; '{"a":1}' = 'PSCustomObject'; ('"' + ('x' * 50) + '"') = (('x' * 40) + '...') }
        foreach ($k in $cases.Keys) {
            $r = Test-ModJson -Mod ($tpl.Replace('@U@', ",`"unverified`":$k") | ConvertFrom-Json) -Builtins $builtins
            $want = "mod.json field game.unverified: '$($cases[$k])' is not 'allow' (leave it out for the default)"
            if ($r.Errors.Count -ne 1 -or $r.Errors[0] -cne $want) { $problems.Add("unverified $k -> $($r.Errors -join '; ')") }
        }
    }

    # spec-mod-manager-v2 categories.md: description 1-280 plain characters; categories 1-3 distinct known ids.
    Step 'Test-ModDescription and Test-ModCategories' {
        param($problems)
        if ($ModCategories.Count -ne 14) { $problems.Add("`$ModCategories has $($ModCategories.Count) ids, not 14") }
        foreach ($ok in 'x', ('a' * 280), "Caf$([char]0xE9) for everyone.") {
            if ($r = Test-ModDescription $ok) { $problems.Add("description '$ok' refused: $r") }
        }
        $bad = [ordered]@{
            'missing' = @($null, 'description: missing or not a string')
            'number' = @(5, 'description: missing or not a string')
            'empty' = @('', 'description: must be 1 to 280 characters (has 0)')
            '281' = @(('a' * 281), 'description: must be 1 to 280 characters (has 281)')
            'tab' = @("a`tb", 'description: must not contain control characters')
            'newline' = @("a`nb", 'description: must not contain control characters')
            'DEL' = @("a$([char]0x7F)", 'description: must not contain control characters')
            'leading space' = @(' a', 'description: must not start or end with a space')
            'trailing space' = @('a ', 'description: must not start or end with a space')
        }
        foreach ($k in $bad.Keys) {
            $r = Test-ModDescription $bad[$k][0]
            if ($r -cne $bad[$k][1]) { $problems.Add("description ${k}: got '$r'") }
        }
        foreach ($ok in @(@('qol'), @('maps', 'tools'), @('gameplay', 'bug-fixes', 'library'))) {
            if ($r = Test-ModCategories $ok) { $problems.Add("categories $($ok -join ',') refused: $r") }
        }
        foreach ($id in $ModCategories) { if ($r = Test-ModCategories @($id)) { $problems.Add("category $id refused: $r") } }
        $list = $ModCategories -join ', '
        $bad = [ordered]@{
            'missing' = @($null, 'categories: missing or not an array')
            'a string' = @('qol', 'categories: missing or not an array')
            'none' = @(@(), 'categories: must list 1 to 3 categories (has 0)')
            'four' = @(@('qol', 'ui', 'tools', 'maps'), 'categories: must list 1 to 3 categories (has 4)')
            'duplicate' = @(@('qol', 'ui', 'qol'), "categories[2]: 'qol' is listed more than once")
            'non-string' = @(@('qol', 3), 'categories[1]: not a string')
            'null entry' = @(@($null), 'categories[0]: not a string')
            'unknown' = @(@('fun'), "categories[0]: 'fun' is not one of $list (categories.md)")
            'wrong case' = @(@('QoL'), "categories[0]: 'QoL' is not one of $list (categories.md)")
            'label' = @(@('Quality of Life'), "categories[0]: 'Quality of Life' is not one of $list (categories.md)")
        }
        foreach ($k in $bad.Keys) {
            $r = Test-ModCategories $bad[$k][0]
            if ($r -cne $bad[$k][1]) { $problems.Add("categories ${k}: got '$r'") }
        }
        # Parsed from JSON, as release.ps1, index.ps1 and the verifier see them.
        $j = '{"a":["ui"],"b":[],"c":"ui"}' | ConvertFrom-Json
        if (Test-ModCategories $j.a) { $problems.Add('a one-element JSON array is refused') }
        if ((Test-ModCategories $j.b) -cne 'categories: must list 1 to 3 categories (has 0)') { $problems.Add('an empty JSON array is not refused as empty') }
        if ((Test-ModCategories $j.c) -cne 'categories: missing or not an array') { $problems.Add('a JSON string is not refused') }
    }

    # spec-mod-manager-v2 story 8: screenshots. The bounds, caption and index form are in the block (so these cover
    # verify.ps1 and the installer); the mod.json form and the file checks are outside it.
    Step 'Test-ModCaption and Test-ModScreenshots (index form)' {
        param($problems)
        $bounds = "$ModScreenshotMax $ModScreenshotMaxBytes $ModScreenshotMinWidth $ModScreenshotMaxWidth $ModScreenshotMinHeight $ModScreenshotMaxHeight $ModCaptionMax"
        if ($bounds -cne '6 2097152 320 3840 180 2160 80') { $problems.Add("bounds $bounds") }
        foreach ($ok in 'x', ('a' * 80), "Caf$([char]0xE9) at night") { if ($r = Test-ModCaption $ok) { $problems.Add("caption '$ok' refused: $r") } }
        $bad = [ordered]@{
            'missing' = @($null, 'caption: missing or not a string'); 'number' = @(5, 'caption: missing or not a string')
            'empty' = @('', 'caption: must be 1 to 80 characters (has 0)'); '81' = @(('a' * 81), 'caption: must be 1 to 80 characters (has 81)')
            'newline' = @("a`nb", 'caption: must not contain control characters'); 'bidi' = @("a$([char]0x202E)b", 'caption: must not contain control characters')
            'line separator' = @("a$([char]0x2028)b", 'caption: must not contain control characters')
            'edge space' = @('a ', 'caption: must not start or end with a space'); 'edge NBSP' = @("$([char]0xA0)a", 'caption: must not start or end with a space')
        }
        foreach ($k in $bad.Keys) { if (($r = Test-ModCaption $bad[$k][0]) -cne $bad[$k][1]) { $problems.Add("caption ${k}: got '$r'") } }
        $one = '{"url":"https://github.com/o/m/releases/download/v1.0.0/m-1.0.0-screenshot-1.png","caption":"A shot","sha256":"' + ('ab' * 32) + '","size":1,"width":320,"height":180}'
        $j = "{""ok"":[$one],""none"":[],""max"":[$one]}" | ConvertFrom-Json
        if ($r = Test-ModScreenshots $j.ok) { $problems.Add("one screenshot refused: $r") }
        if ($r = Test-ModScreenshots $j.none) { $problems.Add("an empty list refused: $r") }
        $mk = { param([hashtable] $set) $o = $one | ConvertFrom-Json; foreach ($k in $set.Keys) { if ($null -eq $set[$k]) { $o.PSObject.Properties.Remove($k) } else { $o.$k = $set[$k] } }; $o }
        $six = @(1..6 | ForEach-Object { & $mk @{ url = "u$_" } })
        if ($r = Test-ModScreenshots $six) { $problems.Add("six refused: $r") }
        if ($r = Test-ModScreenshots @(& $mk @{ size = 2097152; width = 3840; height = 2160; sha256 = ('AB' * 32) })) { $problems.Add("upper bounds refused: $r") }
        $cases = [ordered]@{
            'not a list' = @((& $mk @{}), 'screenshots: not an array')
            'null' = @($null, 'screenshots: not an array')
            'seven' = @(@(1..7 | ForEach-Object { & $mk @{ url = "u$_" } }), 'screenshots: must list at most 6 (has 7)')
            'a string entry' = @(@('x'), 'screenshots[0]: not an object')
            'no url' = @(@(& $mk @{ url = $null }), 'screenshots[0].url: missing')
            'empty url' = @(@(& $mk @{ url = '' }), 'screenshots[0].url: not a non-empty string')
            'no sha256' = @(@(& $mk @{ sha256 = $null }), 'screenshots[0].sha256: missing')
            'short sha256' = @(@(& $mk @{ sha256 = 'abc' }), 'screenshots[0].sha256: not 64 hex digits')
            'no height' = @(@(& $mk @{ height = $null }), 'screenshots[0].height: missing')
            'caption 81' = @(@(& $mk @{ caption = ('x' * 81) }), 'screenshots[0].caption: must be 1 to 80 characters (has 81)')
            'size 0' = @(@(& $mk @{ size = 0 }), 'screenshots[0].size: not an integer from 1 to 2097152')
            'size 2 MiB + 1' = @(@(& $mk @{ size = 2097153 }), 'screenshots[0].size: not an integer from 1 to 2097152')
            'size string' = @(@(& $mk @{ size = '5' }), 'screenshots[0].size: not an integer from 1 to 2097152')
            'size 1.5' = @(@(& $mk @{ size = 1.5 }), 'screenshots[0].size: not an integer from 1 to 2097152')
            'width 100' = @(@(& $mk @{ width = 100 }), 'screenshots[0].width: not an integer from 320 to 3840')
            'width 3841' = @(@(& $mk @{ width = 3841 }), 'screenshots[0].width: not an integer from 320 to 3840')
            'height 179' = @(@(& $mk @{ height = 179 }), 'screenshots[0].height: not an integer from 180 to 2160')
            'height 2161' = @(@(& $mk @{ height = 2161 }), 'screenshots[0].height: not an integer from 180 to 2160')
            'duplicate url' = @(@((& $mk @{}), (& $mk @{ url = 'HTTPS://github.com/o/m/releases/download/v1.0.0/m-1.0.0-screenshot-1.png' })), 'screenshots[1].url: listed more than once')
        }
        foreach ($k in $cases.Keys) { if (($r = Test-ModScreenshots $cases[$k][0]) -cne $cases[$k][1]) { $problems.Add("${k}: got '$r'") } }
    }

    # Test images are built from bytes; none is committed.
    . (Join-Path $PSScriptRoot 'test-image.ps1')
    function New-Image([string] $path, [int] $w, [int] $h, [string] $format = 'png') { New-TestImage $path $w $h $format }
    # A JPEG header from bytes: SOI, APP0, DHT, a fill byte, then SOF<n> with $h x $w, then EOI.
    function Jpeg-Bytes([int] $sof, [int] $w, [int] $h) {
        [byte[]] (@(0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x04, 0x4A, 0x46, 0xFF, 0xC4, 0x00, 0x03, 0x00, 0xFF, 0xFF, $sof, 0x00, 0x11, 0x08,
                ($h -shr 8), ($h -band 255), ($w -shr 8), ($w -band 255), 0x03) + @(0) * 9 + @(0xFF, 0xD9))
    }
    $shotRoot = Join-Path $tmp 'shotrepo'
    Step 'Get-ModImageInfo: drawn PNG and JPEG, JPEG kinds from bytes, broken files' {
        param($problems)
        New-Image (Join-Path $shotRoot 'a.png') 640 360 'png'
        New-Image (Join-Path $shotRoot 'b.jpg') 1280 720 'jpeg'
        $r = Get-ModImageInfo -Path (Join-Path $shotRoot 'a.png')
        if ($r.Error -or $r.Format -cne 'png' -or $r.Width -ne 640 -or $r.Height -ne 360 -or $r.Bytes.Length -ne $r.Size) { $problems.Add("a.png: $($r.Error) $($r.Format) $($r.Width)x$($r.Height)") }
        $r = Get-ModImageInfo -Path (Join-Path $shotRoot 'b.jpg')
        if ($r.Error -or $r.Format -cne 'jpeg' -or $r.Width -ne 1280 -or $r.Height -ne 720) { $problems.Add("b.jpg: $($r.Error) $($r.Format) $($r.Width)x$($r.Height)") }
        $rows = @(
            @('progressive', (Jpeg-Bytes 0xC2 1920 1080), $null, 'jpeg', 1920, 1080),
            @('extended', (Jpeg-Bytes 0xC1 800 600), 'is a JPEG kind other than baseline or progressive (extended, lossless or arithmetic-coded)'),
            @('12-bit', [byte[]] ((Jpeg-Bytes 0xC0 800 600) | ForEach-Object -Begin { $k = 0 } -Process { if ($k++ -eq 18) { 12 } else { $_ } }), 'is a 12-bit JPEG; only 8-bit baseline or progressive JPEGs are allowed'),
            @('lossless', (Jpeg-Bytes 0xC3 800 600), 'is a JPEG kind other than baseline or progressive (extended, lossless or arithmetic-coded)'),
            @('no SOF', [byte[]] (0xFF, 0xD8, 0xFF, 0xDA, 0x00, 0x02, 0xFF, 0xD9), 'is not a valid JPEG (no SOF marker before the image data)'),
            @('JPEG cut short', [byte[]] (0xFF, 0xD8, 0xFF, 0xC0, 0x00, 0x11, 0x08, 0x01), 'is not a valid JPEG (its SOF segment is cut short)'),
            @('PNG without IHDR', ([byte[]] (0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A) + [byte[]]::new(20)), 'is not a valid PNG (no IHDR chunk after the signature)'),
            @('text', [Text.Encoding]::ASCII.GetBytes('hello'), 'is neither a PNG nor a JPEG'),
            @('empty', [byte[]]::new(0), 'must be 1 to 2097152 bytes (has 0)')
        )
        foreach ($row in $rows) {
            $f = Join-Path $shotRoot "x-$($row[0] -replace '\W', '')"
            [IO.File]::WriteAllBytes($f, [byte[]] $row[1])
            $r = Get-ModImageInfo -Path $f
            if ($r.Error -cne $row[2]) { $problems.Add("$($row[0]): error '$($r.Error)'") }
            elseif ($null -eq $row[2] -and ($r.Format -cne $row[3] -or $r.Width -ne $row[4] -or $r.Height -ne $row[5])) { $problems.Add("$($row[0]): $($r.Format) $($r.Width)x$($r.Height)") }
        }
        $big = Join-Path $shotRoot 'big.png'
        Copy-Item (Join-Path $shotRoot 'a.png') $big
        $fs = [IO.File]::Open($big, [IO.FileMode]::Open); try { $fs.SetLength(2097153) } finally { $fs.Dispose() }
        if (($r = Get-ModImageInfo -Path $big).Error -cne 'must be 1 to 2097152 bytes (has 2097153)') { $problems.Add("2 MiB + 1: '$($r.Error)'") }
        $fs = [IO.File]::Open($big, [IO.FileMode]::Open); try { $fs.SetLength(2097152) } finally { $fs.Dispose() }
        if (($r = Get-ModImageInfo -Path $big).Error) { $problems.Add("2 MiB exactly refused: $($r.Error)") }
        if (-not (Get-ModImageInfo -Path (Join-Path $shotRoot 'none.png')).Error) { $problems.Add('a missing file has no error') }
    }

    # The repo for the mod.json checks: shots/ok.png, shots/ok2.JPEG, a junction (a link without admin rights).
    $shotMod = {
        param($shots)
        $m = '{"id":"o.m","name":"M","version":"1.0.0","description":"d","categories":["qol"],"scope":"client","game":{"version":"V8.2.3","build":"1"},"ue4ss":"' + $PinnedUe4ss + '","dependsOn":[]}' | ConvertFrom-Json
        $m | Add-Member -NotePropertyName screenshots -NotePropertyValue $shots
        $m
    }
    $s = { param($file, $cap = 'A shot') [pscustomobject]@{ file = $file; caption = $cap } }
    Step 'Test-ModJson screenshots: the mod.json form, and the files with -Root' {
        param($problems)
        New-Image (Join-Path $shotRoot 'shots/ok.png') 640 360 'png'
        New-Image (Join-Path $shotRoot 'shots/ok2.JPEG') 1280 720 'jpeg'
        New-Image (Join-Path $shotRoot 'shots/small.png') 100 100 'png'
        New-Image (Join-Path $shotRoot 'shots/wide.png') 4000 2000 'png'
        New-Image (Join-Path $shotRoot 'shots/png.jpg') 640 360 'png'
        New-Image (Join-Path $shotRoot 'real/in.png') 640 360 'png'
        $linkType = if ($IsWindows) { 'Junction' } else { 'SymbolicLink' }
        $null = New-Item -ItemType $linkType -Path (Join-Path $shotRoot 'linked') -Target (Join-Path $shotRoot 'real')
        $good = & $shotMod @((& $s 'shots/ok.png' 'The map'), (& $s 'shots/ok2.JPEG' 'Up close'))
        $r = Test-ModJson -Mod $good -Root $shotRoot
        if ($r.Errors.Count) { $problems.Add("good screenshots refused: $($r.Errors -join '; ')") }
        $f = @($r.Screenshots)
        if ($f.Count -ne 2 -or $f[0].Ext -cne 'png' -or $f[1].Ext -cne 'jpg' -or $f[1].Width -ne 1280 -or $f[0].Caption -cne 'The map' -or
            $f[0].Bytes.Length -ne (Get-Item (Join-Path $shotRoot 'shots/ok.png')).Length) { $problems.Add('Screenshots result wrong') }
        $r = Test-ModJson -Mod $good
        if ($r.Errors.Count -or @($r.Screenshots).Count) { $problems.Add("without -Root: errors '$($r.Errors -join '; ')' or files read") }
        foreach ($none in @($null, 'absent')) {
            $m = & $shotMod @()
            if ($none -ceq 'absent') { $m.PSObject.Properties.Remove('screenshots') }
            $r = Test-ModJson -Mod $m -Root $shotRoot
            if ($r.Errors.Count -or @($r.Screenshots).Count) { $problems.Add("no screenshots ($none): $($r.Errors -join '; ')") }
        }
        $m = & $shotMod @(
            (& $s 'shots/none.png'), (& $s '../x.png'), (& $s 'shots\ok.png'), # portable-ok: a backslash path is the case under test
            (& $s 'shots/./ok.png'), (& $s '/shots/ok.png'),
            (& $s 'shots/a.gif'), (& $s 'Shots/OK.png'), (& $s 'shots/ok.png'), (& $s 'shots/ok2.JPEG' ''), 'x',
            (& $s 'shots/small.png'), (& $s 'shots/wide.png'), (& $s 'shots/png.jpg'), (& $s 'linked/in.png'), (& $s 'shots'),
            [pscustomobject]@{ caption = 'c' }, (& $s ('a' * 197 + '.png')))
        $want = @(
            "mod.json field screenshots[0].file: 'shots/none.png' is not in the repo",
            "mod.json field screenshots[1].file: '../x.png' is not a repo-relative path of [A-Za-z0-9._-] segments joined by / (no segment ending in a dot, such as . or ..)",
            "mod.json field screenshots[2].file: 'shots\ok.png' is not a repo-relative path of [A-Za-z0-9._-] segments joined by / (no segment ending in a dot, such as . or ..)", # portable-ok: a backslash path is the case under test
            "mod.json field screenshots[3].file: 'shots/./ok.png' is not a repo-relative path of [A-Za-z0-9._-] segments joined by / (no segment ending in a dot, such as . or ..)",
            "mod.json field screenshots[4].file: '/shots/ok.png' is not a repo-relative path of [A-Za-z0-9._-] segments joined by / (no segment ending in a dot, such as . or ..)",
            "mod.json field screenshots[5].file: 'shots/a.gif' does not end in .png, .jpg or .jpeg",
            "mod.json field screenshots[7].file: 'shots/ok.png' is listed more than once",
            'mod.json field screenshots[8].caption: must be 1 to 80 characters (has 0)',
            'mod.json field screenshots[9]: not an object {file, caption}',
            "mod.json field screenshots[10].file: 'shots/small.png' is 100x100 pixels; 320x180 to 3840x2160 allowed",
            "mod.json field screenshots[11].file: 'shots/wide.png' is 4000x2000 pixels; 320x180 to 3840x2160 allowed",
            "mod.json field screenshots[12].file: 'shots/png.jpg' holds a PNG image but is named .jpg",
            "mod.json field screenshots[13].file: 'linked/in.png' is a link (at linked)",
            "mod.json field screenshots[14].file: 'shots' does not end in .png, .jpg or .jpeg",
            'mod.json field screenshots[15].file: missing or not a string of 1 to 200 characters',
            'mod.json field screenshots[16].file: missing or not a string of 1 to 200 characters'
        )
        # Seventeen entries: the count error comes alone, before any entry is checked.
        $r = Test-ModJson -Mod $m -Root $shotRoot
        if (($r.Errors -join "`n") -cne 'mod.json field screenshots: must list at most 6 (has 17)') { $problems.Add("17 entries: $($r.Errors -join '; ')") }
        $got = [Collections.Generic.List[string]]::new()
        for ($i = 0; $i -lt $m.screenshots.Count; $i += 6) {
            $part = & $shotMod @($m.screenshots[$i..([math]::Min($i + 5, $m.screenshots.Count - 1))])
            foreach ($e in (Test-ModJson -Mod $part -Root $shotRoot).Errors) {
                $null = $e -match '^mod\.json field screenshots\[(\d+)\](.*)$'
                $got.Add($(if ($Matches) { "mod.json field screenshots[$([int]$Matches[1] + $i)]$($Matches[2])" } else { $e }))
                $Matches = $null
            }
        }
        if (($got -join "`n") -cne ($want -join "`n")) { $problems.Add("got:`n       $($got -join "`n       ")") }
        # The file name is a 201-character string in the last entry: the 200-character limit.
        $r = Test-ModJson -Mod (& $shotMod @(& $s ('a' * 196 + '.png'))) -Root $shotRoot
        if (($r.Errors -join '') -cnotmatch "^mod\.json field screenshots\[0\]\.file: 'a{60}\.\.\.' is not in the repo$") { $problems.Add("200 characters: $($r.Errors -join '; ')") }
        if ((Test-ModJson -Mod (& $shotMod 'x')).Errors -cne 'mod.json field screenshots: not an array') { $problems.Add('a string screenshots is not refused') }
        # A segment ending in a dot names the same folder on Windows, so it would slip past the duplicate check.
        $r = Test-ModJson -Mod (& $shotMod @((& $s 'shots/ok.png'), (& $s 'shots./ok.png'))) -Root $shotRoot
        if (($r.Errors -join '') -cne "mod.json field screenshots[1].file: 'shots./ok.png' is not a repo-relative path of [A-Za-z0-9._-] segments joined by / (no segment ending in a dot, such as . or ..)") { $problems.Add("trailing-dot segment: $($r.Errors -join '; ')") }
    }

    # spec-mod-manager-v2 story 10: the icon. Bounds and index form in the block; mod.json form and file outside.
    Step 'Test-ModIcon (index form)' {
        param($problems)
        $bounds = "$ModIconMaxBytes $ModIconMinSize $ModIconMaxSize"
        if ($bounds -cne '262144 64 512') { $problems.Add("bounds $bounds") }
        $one = '{"url":"https://github.com/o/m/releases/download/v1.0.0/m-1.0.0-icon.png","sha256":"' + ('ab' * 32) + '","size":1}'
        $mk = { param([hashtable] $set) $o = $one | ConvertFrom-Json; foreach ($k in $set.Keys) { if ($null -eq $set[$k]) { $o.PSObject.Properties.Remove($k) } else { $o | Add-Member -Force -NotePropertyName $k -NotePropertyValue $set[$k] } }; $o }
        if ($r = Test-ModIcon (& $mk @{})) { $problems.Add("an icon refused: $r") }
        if ($r = Test-ModIcon (& $mk @{ size = 262144; sha256 = ('AB' * 32) })) { $problems.Add("upper bound refused: $r") }
        if ($r = Test-ModIcon (& $mk @{ width = 'x'; extra = @(1) })) { $problems.Add("extra fields refused: $r") }
        $cases = [ordered]@{
            'a string' = @('icon.png', 'icon: not an object')
            'null' = @($null, 'icon: not an object')
            'an array' = @(, @((& $mk @{})), 'icon: not an object')
            'no url' = @((& $mk @{ url = $null }), 'icon.url: missing')
            'empty url' = @((& $mk @{ url = '' }), 'icon.url: not a non-empty string')
            'number url' = @((& $mk @{ url = 5 }), 'icon.url: not a non-empty string')
            'no sha256' = @((& $mk @{ sha256 = $null }), 'icon.sha256: missing')
            'short sha256' = @((& $mk @{ sha256 = 'abc' }), 'icon.sha256: not 64 hex digits')
            'no size' = @((& $mk @{ size = $null }), 'icon.size: missing')
            'size 0' = @((& $mk @{ size = 0 }), 'icon.size: not an integer from 1 to 262144')
            'size 256 KiB + 1' = @((& $mk @{ size = 262145 }), 'icon.size: not an integer from 1 to 262144')
            'size string' = @((& $mk @{ size = '5' }), 'icon.size: not an integer from 1 to 262144')
            'size 1.5' = @((& $mk @{ size = 1.5 }), 'icon.size: not an integer from 1 to 262144')
        }
        foreach ($k in $cases.Keys) { if (($r = Test-ModIcon $cases[$k][0]) -cne $cases[$k][1]) { $problems.Add("${k}: got '$r'") } }
        if (($r = Test-ModIcon @((& $mk @{}))) -cne 'icon: not an object') { $problems.Add("an array: got '$r'") }
    }

    $iconMod = {
        param($icon)
        $m = & $shotMod @()
        $m.PSObject.Properties.Remove('screenshots')
        $m | Add-Member -NotePropertyName icon -NotePropertyValue $icon
        $m
    }
    Step 'Test-ModJson icon: the mod.json form, and the file with -Root' {
        param($problems)
        New-Image (Join-Path $shotRoot 'art/icon.png') 128 128 'png'
        New-Image (Join-Path $shotRoot 'art/min.png') 64 64 'png'
        New-Image (Join-Path $shotRoot 'art/max.png') 512 512 'png'
        New-Image (Join-Path $shotRoot 'art/small.png') 32 32 'png'
        New-Image (Join-Path $shotRoot 'art/big.png') 600 600 'png'
        New-Image (Join-Path $shotRoot 'art/rect.png') 100 64 'png'
        New-Image (Join-Path $shotRoot 'real/icon.png') 128 128 'png'
        $null = New-Item -ItemType Directory -Force (Join-Path $shotRoot 'art/dir.png')
        [IO.File]::WriteAllBytes((Join-Path $shotRoot 'art/jpeg.png'), (Jpeg-Bytes 0xC0 128 128))
        $heavy = Join-Path $shotRoot 'art/heavy.png'
        Copy-Item (Join-Path $shotRoot 'art/icon.png') $heavy
        $fs = [IO.File]::Open($heavy, [IO.FileMode]::Open); try { $fs.SetLength(262145) } finally { $fs.Dispose() }
        foreach ($ok in 'art/icon.png', 'art/min.png', 'art/max.png', 'art/ICON.PNG') {
            $r = Test-ModJson -Mod (& $iconMod $ok) -Root $shotRoot
            if ($r.Errors.Count -or -not $r.Icon) { $problems.Add("$ok refused: $($r.Errors -join '; ')") }
        }
        $r = Test-ModJson -Mod (& $iconMod 'art/icon.png') -Root $shotRoot
        if ($r.Icon.File -cne 'art/icon.png' -or $r.Icon.Width -ne 128 -or $r.Icon.Height -ne 128 -or
            $r.Icon.Bytes.Length -ne (Get-Item (Join-Path $shotRoot 'art/icon.png')).Length -or $r.Icon.Size -ne $r.Icon.Bytes.Length) { $problems.Add('Icon result wrong') }
        $r = Test-ModJson -Mod (& $iconMod 'art/none.png')
        if ($r.Errors.Count -or $r.Icon) { $problems.Add("without -Root: errors '$($r.Errors -join '; ')' or the file read") }
        $m = & $iconMod 'x'
        $m.PSObject.Properties.Remove('icon')
        $r = Test-ModJson -Mod $m -Root $shotRoot
        if ($r.Errors.Count -or $null -ne $r.Icon) { $problems.Add("no icon: $($r.Errors -join '; ')") }
        $path = 'is not a repo-relative path of [A-Za-z0-9._-] segments joined by / (no segment ending in a dot, such as . or ..)'
        $rows = [ordered]@{
            'art/none.png' = "'art/none.png' is not in the repo"
            '../i.png' = "'../i.png' $path"
            'art./icon.png' = "'art./icon.png' $path"
            'art\icon.png' = "'art\icon.png' $path" # portable-ok: a backslash path is the case under test
            'art/icon.jpg' = "'art/icon.jpg' does not end in .png"
            'art' = "'art' does not end in .png"
            'art/jpeg.png' = "'art/jpeg.png' holds a JPEG image but must be a PNG"
            'art/rect.png' = "'art/rect.png' is 100x64 pixels; a square from 64x64 to 512x512 allowed"
            'art/small.png' = "'art/small.png' is 32x32 pixels; a square from 64x64 to 512x512 allowed"
            'art/big.png' = "'art/big.png' is 600x600 pixels; a square from 64x64 to 512x512 allowed"
            'art/heavy.png' = "'art/heavy.png' must be 1 to 262144 bytes (has 262145)"
            'linked/icon.png' = "'linked/icon.png' is a link (at linked)"
            'art/dir.png' = "'art/dir.png' is a folder, not a file"
            'art/icon.png/x.png' = "'art/icon.png/x.png' is not in the repo (art/icon.png is a file)"
        }
        foreach ($k in $rows.Keys) {
            $r = Test-ModJson -Mod (& $iconMod $k) -Root $shotRoot
            if (($r.Errors -join "`n") -cne "mod.json field icon: $($rows[$k])" -or $r.Icon) { $problems.Add("${k}: $($r.Errors -join '; ')") }
        }
        foreach ($bad in @(5, '', ('a' * 197 + '.png'), $null, , @('art/icon.png'))) {
            $r = Test-ModJson -Mod (& $iconMod $bad) -Root $shotRoot
            if (($r.Errors -join "`n") -cne 'mod.json field icon: not a string of 1 to 200 characters') { $problems.Add("icon $(ConvertTo-Json -Compress -InputObject $bad): $($r.Errors -join '; ')") }
        }
        $r = Test-ModJson -Mod (& $iconMod ('a' * 196 + '.png')) -Root $shotRoot
        if (($r.Errors -join '') -cnotmatch "^mod\.json field icon: 'a{60}\.\.\.' is not in the repo$") { $problems.Add("200 characters: $($r.Errors -join '; ')") }
    }

    # spec-map-mods-v1 story 1: the mod.json map block (Test-ModMap, in the shared block; Test-ModMapPackage, the credits file).
    Step 'Test-ModMap: the map block, scope and category, and Test-ModJson''s use of it' {
        param($problems)
        $builtins = Get-Ue4ssBuiltinMods -BaseJson (Join-Path $root 'base-pack/base.json')
        $mk = {
            param([hashtable] $over)
            $m = '{"id":"o.m","name":"Bunker","version":"1.0.0","description":"d","categories":["maps"],"scope":"both","game":{"version":"V8.3","build":"1"},"ue4ss":"' + $PinnedUe4ss + '","dependsOn":[],"map":{"level":"/Game/Mods/Bunker/Maps/Main","name":"The Bunker","credits":"CREDITS.md"}}' | ConvertFrom-Json
            foreach ($k in $over.Keys) {
                if ($k -like 'map.*') { $m.map | Add-Member -NotePropertyName $k.Substring(4) -NotePropertyValue $over[$k] -Force }
                elseif ($k -ceq 'DROP-map') { $m.PSObject.Properties.Remove('map') }
                else { $m | Add-Member -NotePropertyName $k -NotePropertyValue $over[$k] -Force }
            }
            $m
        }
        $r = Test-ModJson -Mod (& $mk @{}) -Builtins $builtins
        if ($r.Errors.Count) { $problems.Add("a good map is refused: $($r.Errors -join '; ')") }
        if (@(Test-ModMap (& $mk @{})).Count) { $problems.Add('Test-ModMap refuses a good map') }
        foreach ($ok in '/Game/Mods/Bunker/A', '/Game/Mods/Bunker/Maps/Sub_1/Main_2', ('/Game/Mods/Bunker/' + ('a' * 182))) {
            $e = @(Test-ModMap (& $mk @{ 'map.level' = $ok }))
            if ($e.Count) { $problems.Add("level $ok refused: $($e -join '; ')") }
        }
        $lv = 'mod.json field map.level: '
        $bad = [ordered]@{
            'other root' = '/Game/Other/X'
            'another mod folder' = '/Game/Mods/Other/X'
            'wrong case name' = '/Game/Mods/bunker/X'
            'dotdot' = '/Game/Mods/Bunker/../X'
            'dot' = '/Game/Mods/Bunker/./X'
            'no path' = '/Game/Mods/Bunker'
            'trailing slash' = '/Game/Mods/Bunker/'
            'double slash' = '/Game/Mods/Bunker//X'
            'dot in segment' = '/Game/Mods/Bunker/X.Y'
            'hyphen' = '/Game/Mods/Bunker/X-Y'
            'backslash' = '\Game\Mods\Bunker\X' # portable-ok: a backslash path is the case under test
            'no leading slash' = 'Game/Mods/Bunker/X'
            'url' = '/Game/Mods/Bunker/X?listen'
            'too long' = ('/Game/Mods/Bunker/' + ('a' * 183))
        }
        foreach ($k in $bad.Keys) {
            $e = @(Test-ModMap (& $mk @{ 'map.level' = $bad[$k] }))
            if ($e.Count -ne 1 -or -not $e[0].StartsWith($lv)) { $problems.Add("level ${k}: got '$($e -join '; ')'") }
        }
        foreach ($nonString in $null, 5, '', @('x')) {
            $e = @(Test-ModMap (& $mk @{ 'map.level' = $nonString }))
            if ($e.Count -ne 1 -or $e[0] -cne "${lv}missing or not a string of 1 to 200 characters") { $problems.Add("level non-string: got '$($e -join '; ')'") }
        }
        $e = @(Test-ModMap (& $mk @{ name = 'Other' }))
        if ($e.Count -ne 1 -or -not $e[0].StartsWith($lv)) { $problems.Add("mod name Other, level for Bunker: got '$($e -join '; ')'") }
        $e = @(Test-ModMap (& $mk @{ 'map.name' = '' }))
        if ($e.Count -ne 1 -or $e[0] -cne 'mod.json field map.name: name must be 1 to 64 characters') { $problems.Add("empty name: got '$($e -join '; ')'") }
        foreach ($badName in ' Lead', "Tab`there", ('x' * 65), 5, $null) {
            $e = @(Test-ModMap (& $mk @{ 'map.name' = $badName }))
            if ($e.Count -ne 1 -or -not $e[0].StartsWith('mod.json field map.name: name ')) { $problems.Add("name '$badName': got '$($e -join '; ')'") }
        }
        # map.region (story 77): optional, displayName's rules, reported as 'region'
        foreach ($okRg in 'Antarctica', 'East Siberian Sea', ('x' * 64)) {
            $e = @(Test-ModMap (& $mk @{ 'map.region' = $okRg }))
            if ($e.Count) { $problems.Add("region '$okRg' is refused: $($e -join '; ')") }
        }
        $e = @(Test-ModMap (& $mk @{ 'map.region' = '' }))
        if ($e.Count -ne 1 -or $e[0] -cne 'mod.json field map.region: region must be 1 to 64 characters') { $problems.Add("empty region: got '$($e -join '; ')'") }
        foreach ($badRg in ' Lead', 'Trail ', "Tab`there", 'a<b', 'a|b', 'a"b', 'a\b', ('x' * 65), 5, $null, "z$([char]0x200B)w") {
            $e = @(Test-ModMap (& $mk @{ 'map.region' = $badRg }))
            if ($e.Count -ne 1 -or -not $e[0].StartsWith('mod.json field map.region: region ')) { $problems.Add("region '$badRg': got '$($e -join '; ')'") }
        }
        $inv = 'mod.json field map.region: region must not contain invisible or C1 control characters'
        foreach ($c in 0x85, 0xA0, 0x200B, 0x200F, 0x2028, 0x202E, 0x2060, 0x2064, 0xFEFF) {
            $e = @(Test-ModMap (& $mk @{ 'map.region' = "a$([char]$c)b" }))
            if ($e.Count -ne 1 -or $e[0] -cne $inv) { $problems.Add(('region U+{0:X4}: got ' -f $c) + "'$($e -join '; ')'") }
        }
        foreach ($c in '<', '>', '"', '\', '|') {
            $e = @(Test-ModMap (& $mk @{ 'map.region' = "a${c}b" }))
            if ($e.Count -ne 1 -or $e[0] -cne 'mod.json field map.region: region must not contain any of < > " \ |') { $problems.Add("region with '$c': got '$($e -join '; ')'") }
        }
        foreach ($okCr in 'CREDITS.md', 'docs/credits.TXT', 'a/b_c-d.1.md') {
            $e = @(Test-ModMap (& $mk @{ 'map.credits' = $okCr }))
            if ($e.Count) { $problems.Add("credits $okCr refused: $($e -join '; ')") }
        }
        $cr = 'mod.json field map.credits: '
        $badCr = [ordered]@{
            'dotdot' = @('../CREDITS.md', 'is not a path of')
            'absolute' = @('/CREDITS.md', 'is not a path of')
            'backslash' = @('a\CREDITS.md', 'is not a path of') # portable-ok: a backslash path is the case under test
            'drive' = @('C:/x.md', 'is not a path of')
            'trailing dot segment' = @('a./x.md', 'is not a path of')
            'extension' = @('CREDITS.html', 'does not end in .md or .txt')
            'no extension' = @('CREDITS', 'does not end in .md or .txt')
            'too long' = @(('a' * 198 + '.md'), 'missing or not a string of 1 to 200')
            'empty' = @('', 'missing or not a string of 1 to 200')
            'number' = @(5, 'missing or not a string of 1 to 200')
            'null' = @($null, 'missing or not a string of 1 to 200')
        }
        foreach ($k in $badCr.Keys) {
            $e = @(Test-ModMap (& $mk @{ 'map.credits' = $badCr[$k][0] }))
            if ($e.Count -ne 1 -or -not $e[0].StartsWith($cr) -or $e[0].IndexOf($badCr[$k][1]) -lt 0) { $problems.Add("credits ${k}: got '$($e -join '; ')'") }
        }
        $e = @(Test-ModMap (& $mk @{ scope = 'host' }))
        if ($e.Count -ne 1 -or $e[0] -cne "mod.json field map: a map needs scope both (has 'host')") { $problems.Add("scope host: got '$($e -join '; ')'") }
        $e = @(Test-ModMap (& $mk @{ categories = @('qol') }))
        if ($e.Count -ne 1 -or $e[0] -cne 'mod.json field map: a map needs the maps category') { $problems.Add("no maps: got '$($e -join '; ')'") }
        foreach ($notObj in 'x', 5) {
            $e = @(Test-ModMap (& $mk @{ map = $notObj }))
            if ($e.Count -ne 1 -or $e[0] -cne 'mod.json field map: not an object {level, name, credits}') { $problems.Add("map $notObj`: got '$($e -join '; ')'") }
        }
        $r = Test-ModJson -Mod (& $mk @{ map = 'x' }) -Builtins $builtins
        if (($r.Errors -join '|') -cne 'mod.json field map: not an object {level, name, credits}') { $problems.Add("Test-ModJson, map a string: $($r.Errors -join '; ')") }
        $r = Test-ModJson -Mod (& $mk @{ 'map.level' = '/Game/Mods/Other/X' }) -Builtins $builtins
        if ($r.Errors.Count -ne 1 -or -not $r.Errors[0].StartsWith($lv)) { $problems.Add("Test-ModJson, level outside: $($r.Errors -join '; ')") }
        # A mod without the block is unaffected.
        $r = Test-ModJson -Mod (& $mk @{ 'DROP-map' = 1; scope = 'client'; categories = @('qol') }) -Builtins $builtins
        if ($r.Errors.Count) { $problems.Add("a non-map mod: $($r.Errors -join '; ')") }
        # The credits file in a package folder.
        $pk = Join-Path $tmp 'mappkg'
        New-Item -ItemType Directory -Force (Join-Path $pk 'docs') | Out-Null
        [IO.File]::WriteAllText((Join-Path $pk 'CREDITS.md'), 'credits')
        [IO.File]::WriteAllText((Join-Path $pk 'docs/c.txt'), '')
        [IO.File]::WriteAllText((Join-Path $pk 'docs/big.txt'), ('x' * ($ModMapCreditsMaxBytes + 1)))
        New-Item -ItemType Directory -Force (Join-Path $pk 'dir.md') | Out-Null
        $pm = { param($c) & $mk @{ 'map.credits' = $c } }
        if (@(Test-ModMapPackage -Mod (& $pm 'CREDITS.md') -PackageDir $pk).Count) { $problems.Add('good credits refused') }
        foreach ($t in @(@('none.md', 'is not in the repo'), @('docs/c.txt', 'must be 1 to 65536 bytes (has 0)'), @('docs/big.txt', 'must be 1 to 65536 bytes'),
                @('dir.md', 'is a folder, not a file'), @('CREDITS.md/x.md', 'is not in the repo'))) {
            $e = @(Test-ModMapPackage -Mod (& $pm $t[0]) -PackageDir $pk)
            if ($e.Count -ne 1 -or $e[0].IndexOf($t[1]) -lt 0 -or -not $e[0].StartsWith("mod.json field map.credits: '$($t[0])'")) { $problems.Add("credits file $($t[0]): got '$($e -join '; ')'") }
        }
    }

    # The installer runs the block under Windows PowerShell 5.1, and CI's check.ps1 dot-sources modid.ps1 there too.
    if ($shells.Contains('powershell 5.1')) {
        Step 'screenshot and icon checks under powershell 5.1 give the pwsh results' {
            param($problems)
            $r51 = Join-Path $tmp 'shots51.ps1'
            Set-Content -LiteralPath $r51 -Encoding ascii -Value @'
param([string] $Modid, [string] $Root, [string] $Out)
$ErrorActionPreference = 'Stop'
. $Modid
$m = '{"id":"o.m","name":"M","version":"1.0.0","description":"d","categories":["qol"],"scope":"client","game":{"version":"V8.2.3","build":"1"},"ue4ss":"v3.0.1-1181-g83330635","dependsOn":[],"screenshots":[{"file":"shots/ok.png","caption":"The map"},{"file":"shots/ok2.JPEG","caption":"Up close"},{"file":"shots/small.png","caption":"x"},{"file":"shots/png.jpg","caption":"x"},{"file":"linked/in.png","caption":"x"},{"file":"x-progressive.jpg","caption":"x"}]}' | ConvertFrom-Json
$r = Test-ModJson -Mod $m -Root $Root
$one = '{"s":[{"url":"u","caption":"c","sha256":"' + ('ab' * 32) + '","size":1,"width":320,"height":181}],"t":[{"url":"u","caption":"c","sha256":"' + ('ab' * 32) + '","size":0,"width":320,"height":180}]}' | ConvertFrom-Json
$icons = @(foreach ($f in 'art/icon.png', 'art/jpeg.png', 'art/rect.png', 'art/heavy.png', 'linked/icon.png') {
        $ic = Test-ModIconFile $f -Root $Root
        if ($ic.Error) { $ic.Error } else { "$($ic.Icon.File) $($ic.Icon.Width)x$($ic.Icon.Height) $($ic.Icon.Bytes.Length)" } })
$ix = '{"a":{"url":"u","sha256":"' + ('ab' * 32) + '","size":262144},"b":{"url":"u","sha256":"' + ('ab' * 32) + '","size":262145}}' | ConvertFrom-Json
$o = [pscustomobject] @{ errors = @($r.Errors); files = @($r.Screenshots | ForEach-Object { "$($_.File) $($_.Ext) $($_.Width)x$($_.Height) $($_.Bytes.Length)" })
    s = Test-ModScreenshots $one.s; t = Test-ModScreenshots $one.t; icons = $icons; ia = Test-ModIcon $ix.a; ib = Test-ModIcon $ix.b }
[IO.File]::WriteAllText($Out, (ConvertTo-Json -InputObject $o -Depth 4), (New-Object Text.UTF8Encoding $false))
'@
            Copy-Item -LiteralPath (Join-Path $shotRoot 'x-progressive') (Join-Path $shotRoot 'x-progressive.jpg')
            $res = @{}
            foreach ($sh in 'pwsh', 'powershell 5.1') {
                $out = Join-Path $tmp "shots-$($sh -replace '\W', '').json"
                $log = @(& $shells[$sh] -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $r51 -Modid $modid -Root $shotRoot -Out $out 2>&1 | ForEach-Object { "$_" })
                if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $out)) { $problems.Add("$sh exit $LASTEXITCODE`: $($log -join ' | ')"); return }
                $res[$sh] = (Get-Content -LiteralPath $out -Raw | ConvertFrom-Json | ConvertTo-Json -Compress -Depth 4)
            }
            if ($res['pwsh'] -cne $res['powershell 5.1']) { $problems.Add("pwsh: $($res['pwsh'])"); $problems.Add("5.1:  $($res['powershell 5.1'])") }
            $o = $res['pwsh'] | ConvertFrom-Json
            if (@($o.files).Count -ne 3 -or @($o.errors).Count -ne 3 -or $o.s -or $o.t -cne 'screenshots[0].size: not an integer from 1 to 2097152') { $problems.Add("results: $($res['pwsh'])") }
            if (@($o.icons).Count -ne 5 -or $o.icons[0] -notmatch '^art/icon\.png 128x128 \d+$' -or @($o.icons | Where-Object { $_ -like 'mod.json field icon: *' }).Count -ne 4 -or
                $o.ia -or $o.ib -cne 'icon.size: not an integer from 1 to 262144') { $problems.Add("icon results: $($res['pwsh'])") }
        }
    }

    $ciDir = Join-Path $root 'ci'
    if (Test-Path -LiteralPath $ciDir) {
        Step 'ci repo copies identical (tools/ci/sync.ps1 -Check)' {
            param($problems)
            $out = & (Get-Process -Id $PID).Path -NoProfile -NonInteractive -File (Join-Path $root 'tools/ci/sync.ps1') -Ci $ciDir -Check 2>&1 | Out-String
            if ($LASTEXITCODE -ne 0) { $problems.Add($out.Trim()) }
        }
    } else {
        Write-Host 'NOTE ci/ is absent: the ci repo copies are not checked' -ForegroundColor Yellow
    }

    # The drift check itself, on copies sync.ps1 writes to a temp folder (needs no ci/): a fresh sync and a CRLF copy
    # pass; one changed byte in each copy fails, naming that copy.
    Step 'sync.ps1 -Check catches drift in each copy' {
        param($problems)
        $syncCi = Join-Path $tmp 'sync-ci'
        New-Item -ItemType Directory -Force $syncCi | Out-Null
        $sync = Join-Path $root 'tools/ci/sync.ps1'
        $pwsh = (Get-Process -Id $PID).Path
        $run = { & $pwsh -NoProfile -NonInteractive -File $sync -Ci $syncCi @args 2>&1 | Out-String }
        $out = & $run
        if ($LASTEXITCODE -ne 0) { $problems.Add("sync failed: $($out.Trim())"); return }
        $out = & $run -Check
        if ($LASTEXITCODE -ne 0) { $problems.Add("fresh copies: $($out.Trim())") }
        foreach ($name in 'modid.ps1', 'modid-cases.json', 'need.ps1', 'ue4ss-builtins.json') {
            $f = Join-Path $syncCi $name
            $orig = [IO.File]::ReadAllText($f)
            [IO.File]::WriteAllText($f, $orig.Replace("`r`n", "`n").Replace("`n", "`r`n"))
            $out = & $run -Check
            if ($LASTEXITCODE -ne 0) { $problems.Add("$name with CRLF: $($out.Trim())") }
            [IO.File]::WriteAllText($f, $orig.Replace('"', "'"))
            $out = & $run -Check
            if ($LASTEXITCODE -ne 1 -or $out -cnotmatch "FAIL ci/$([regex]::Escape($name)) differs" -or $out -cnotmatch 'tools/ci/sync\.ps1') {
                $problems.Add("$name changed: exit $LASTEXITCODE, $($out.Trim())")
            }
            [IO.File]::WriteAllText($f, $orig)
        }
    }

    $siteDir = Join-Path $root 'site'
    if ((Test-Path -LiteralPath $siteDir) -and $env:NN_CI -ne '1') {
        Step 'site repo copies identical (tools/site/sync-fixtures.ps1 -Check)' {
            param($problems)
            $out = & (Get-Process -Id $PID).Path -NoProfile -NonInteractive -File (Join-Path $root 'tools/site/sync-fixtures.ps1') -Site $siteDir -Check 2>&1 | Out-String
            if ($LASTEXITCODE -ne 0) { $problems.Add($out.Trim()) }
        }
    } else {
        Write-Host 'NOTE site/ is absent (or NN_CI=1): the site repo copies are not checked' -ForegroundColor Yellow
    }

    # The site fixture drift check, on copies sync-fixtures.ps1 writes to a temp folder (needs no site/): a fresh sync
    # and a CRLF copy pass; one changed byte in a dist copy, vocab.json or keys.json fails naming it; an extra dist folder is
    # reported; no template placeholder survives the sync.
    $categories = Join-Path $root '_bmad-output/specs/spec-mod-manager-v2/categories.md'
    if ($env:NN_CI -eq '1' -and -not (Test-Path -LiteralPath $categories)) {
        Write-Host 'SKIP (CI): sync-fixtures.ps1 reads the private spec categories.md, which is not in the portable mirror'
    } else {
    Step 'sync-fixtures.ps1 -Check catches drift in the site copies' {
        param($problems)
        $syncSite = Join-Path $tmp 'sync-site'
        New-Item -ItemType Directory -Force $syncSite | Out-Null
        $sync = Join-Path $root 'tools/site/sync-fixtures.ps1'
        $pwsh = (Get-Process -Id $PID).Path
        $run = { & $pwsh -NoProfile -NonInteractive -File $sync -Site $syncSite @args 2>&1 | Out-String }
        $out = & $run
        if ($LASTEXITCODE -ne 0) { $problems.Add("sync failed: $($out.Trim())"); return }
        $out = & $run -Check
        if ($LASTEXITCODE -ne 0) { $problems.Add("fresh copies: $($out.Trim())") }
        $left = @(Get-ChildItem -LiteralPath (Join-Path $syncSite 'tests') -Recurse -File |
                Where-Object { [IO.File]::ReadAllText($_.FullName) -cmatch '\{\{(SHA256|SIZE)\}\}' })
        if ($left) { $problems.Add("placeholders left in: $($left.Name -join ', ')") }
        foreach ($rel in 'tests/fixtures/dist/ok-schema2/index.json', 'tests/fixtures/vocab.json', 'tests/fixtures/keys.json') {
            $f = Join-Path $syncSite $rel
            $orig = [IO.File]::ReadAllText($f)
            [IO.File]::WriteAllText($f, $orig.Replace("`r`n", "`n").Replace("`n", "`r`n"))
            $out = & $run -Check
            if ($LASTEXITCODE -ne 0) { $problems.Add("$rel with CRLF: $($out.Trim())") }
            [IO.File]::WriteAllText($f, $orig.Replace('"', "'"))
            $out = & $run -Check
            if ($LASTEXITCODE -ne 1 -or $out -cnotmatch "$([regex]::Escape($rel)) \(stale\)" -or $out -cnotmatch 'tools/site/sync-fixtures\.ps1') {
                $problems.Add("$rel changed: exit $LASTEXITCODE, $($out.Trim())")
            }
            [IO.File]::WriteAllText($f, $orig)
        }
        $extra = Join-Path $syncSite 'tests/fixtures/dist/no-such-fixture'
        New-Item -ItemType Directory -Force $extra | Out-Null
        $out = & $run -Check
        if ($LASTEXITCODE -ne 1 -or $out -cnotmatch 'tests/fixtures/dist/no-such-fixture \(no source\)') {
            $problems.Add("extra dist folder: exit $LASTEXITCODE, $($out.Trim())")
        }
        Remove-Item -LiteralPath $extra -Recurse -Force
        $out = & $run -Check
        if ($LASTEXITCODE -ne 0) { $problems.Add("after restoring: $($out.Trim())") }
    }
    }

    $canon = Get-Block $modid
    Step 'modid.ps1: one ASCII block' {
        param($problems)
        if ($canon.Why) { $problems.Add($canon.Why); return }
        if ($canon.Text -match '[^\x09\x0A\x0D\x20-\x7E]') { $problems.Add('the block has a non-ASCII or control character') }
        if ($canon.Text -match '(?m)^param\s*\(') { $problems.Add('a script-level param() in the block') }
        if ($canon.Text -match '(?m)^\s*#Requires') { $problems.Add('#Requires in the block') }
    }
    foreach ($copy in @((Join-Path $release 'verify.ps1'), (Join-Path $root 'base-pack/Install-NNMods.ps1'))) {
        Step "block copy identical: $([IO.Path]::GetRelativePath($root, $copy))" {
            param($problems)
            $b = Get-Block $copy
            if ($b.Why) { $problems.Add($b.Why); return }
            if ($b.Text -cne $canon.Text) { $problems.Add('differs from tools/release/modid.ps1 (copy the block again)') }
        }
    }

    $nucleusCases = Join-Path $root 'mods/Nucleus/test/unit/fixtures/modid-cases.json'
    if (Test-Path -LiteralPath (Join-Path $root 'mods/Nucleus')) {
        Step 'Nucleus copy of the cases identical' {
            param($problems)
            if (-not (Test-Path -LiteralPath $nucleusCases)) { $problems.Add("missing $nucleusCases"); return }
            if ((Text-Lf $nucleusCases) -cne (Text-Lf $cases)) { $problems.Add('mods/Nucleus/test/unit/fixtures/modid-cases.json differs from tools/release/tests/modid-cases.json') }
        }
    } else {
        Write-Host 'NOTE mods/Nucleus is absent: the Nucleus copy of the cases is not checked' -ForegroundColor Yellow
    }
} finally {
    Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host ''
Write-Host "$($script:total - $script:failed)/$($script:total) passed"
exit ([int] ($script:failed -gt 0))
