#Requires -Version 7
<#
.SYNOPSIS
  Tests tools/ci/publish.ps1 on a fixture workspace: local bare remotes (nothing is pushed anywhere real) and a fake gh.
.DESCRIPTION
  The fixture workspace is a git repo holding copies of sync.ps1, pin.ps1, publish.ps1 and lanes-lib.ps1 plus a stub
  tools/release/modid.ps1, base-pack/base.json and the cases file; ci/ and two mod repos beside it, each with a bare
  "origin" in the temp folder. The fake gh answers `gh run list` from files in a folder.
.EXAMPLE
  pwsh -NoProfile -File tools/ci/tests/run-publish-tests.ps1
#>
$ErrorActionPreference = 'Stop'
$workspace = Split-Path (Split-Path (Split-Path $PSScriptRoot))
$pwsh = (Get-Process -Id $PID).Path
$tmp = Join-Path ([IO.Path]::GetTempPath()) "nn-publish-tests-$PID"
$sha0 = '0123456789abcdef0123456789abcdef01234567'

$script:passed = 0; $script:failed = 0
function Ok([bool] $cond, [string] $name, $detail) {
    if ($cond) { $script:passed++; Write-Host "PASS $name" }
    else { $script:failed++; Write-Host "FAIL $name$(if ($null -ne $detail) { " -- $detail" })" }
}
function G([string] $Dir, [string[]] $A) {
    $out = & git -C $Dir -c core.quotepath=false -c user.name=t -c user.email=t@example.com -c commit.gpgsign=false @A 2>&1 | ForEach-Object { "$_" }
    if ($LASTEXITCODE -ne 0) { throw "git $($A -join ' ') in ${Dir}: $out" }
    (@($out) -join "`n").Trim()
}
function Write-File([string] $Path, [string] $Text) {
    New-Item -ItemType Directory -Force (Split-Path $Path) | Out-Null
    [IO.File]::WriteAllText($Path, $Text.Replace("`r`n", "`n"), [Text.UTF8Encoding]::new($false))
}

# A repo with an initial commit on main and a bare origin beside it.
function New-Repo([string] $Dir, [hashtable] $Files) {
    New-Item -ItemType Directory -Force $Dir | Out-Null
    G $Dir @('init', '-q', '-b', 'main') | Out-Null
    foreach ($k in $Files.Keys) { Write-File (Join-Path $Dir $k) $Files[$k] }
    G $Dir @('add', '-A') | Out-Null
    G $Dir @('commit', '-q', '-m', 'init') | Out-Null
    $bare = "$Dir.git"
    G $tmp @('init', '-q', '--bare', '-b', 'main', $bare) | Out-Null
    G $Dir @('remote', 'add', 'origin', $bare) | Out-Null
    G $Dir @('push', '-q', 'origin', 'main') | Out-Null
    $bare
}

$callerYml = @"
jobs:
  ci:
    uses: NuclearNightmare-Community/ci/.github/workflows/mod.yml@$sha0 # v0.1.0
    with:
      ci-ref: $sha0
"@

function New-Fixture([string] $Name, [string] $Cases) {
    $root = Join-Path $tmp $Name
    $ws = Join-Path $root 'ws'
    New-Item -ItemType Directory -Force $root | Out-Null
    $files = @{
        'tools/ci/sync.ps1'                 = [IO.File]::ReadAllText((Join-Path $workspace 'tools/ci/sync.ps1'))
        'tools/ci/pin.ps1'                  = [IO.File]::ReadAllText((Join-Path $workspace 'tools/ci/pin.ps1'))
        'tools/ci/publish.ps1'              = [IO.File]::ReadAllText((Join-Path $workspace 'tools/ci/publish.ps1'))
        'tools/lanes/lanes-lib.ps1'         = [IO.File]::ReadAllText((Join-Path $workspace 'tools/lanes/lanes-lib.ps1'))
        'tools/release/modid.ps1'           = "function Get-Ue4ssBuiltinMods([string] `$BaseJson) { (Get-Content -Raw `$BaseJson | ConvertFrom-Json).builtins }`n"
        'tools/release/tests/modid-cases.json' = $Cases
        'tools/release/need.ps1'            = "# need
"
        'base-pack/base.json'               = '{ "builtins": ["BPModLoaderMod", "Keybinds"] }'
        'tools/portable.txt'                = "# the mirror needs a set`ntools/portable.txt`n"
        '.gitignore'                        = "/ci/`n/mods/`n.worktrees/`n"
    }
    New-Repo $ws $files | Out-Null
    $ci = Join-Path $ws 'ci'
    New-Repo $ci @{ 'README.md' = 'ci'; 'modid.ps1' = "old`n"; 'modid-cases.json' = "old`n"; 'ue4ss-builtins.json' = "old`n"; '.gitignore' = ".worktrees/`n" } | Out-Null
    $mods = @{}
    foreach ($m in 'alpha', 'beta') {
        $d = Join-Path $ws "mods/$m"
        New-Repo $d @{ '.github/workflows/ci.yml' = $callerYml; '.gitignore' = ".worktrees/`n" } | Out-Null
        $mods[$m] = $d
    }
    [pscustomobject]@{ Ws = $ws; Ci = $ci; Mods = $mods; Root = $root }
}

# The fake gh: `gh run list --repo <slug> --commit <sha> --json ...`. For slug owner/<repo> it reads <dir>\<repo>.txt:
# one line per call, "<status> <conclusion>"; the last line repeats. Calls are logged in <dir>\calls.log.
$ghDir = Join-Path $tmp 'gh'
$bin = Join-Path $tmp 'bin'
New-Item -ItemType Directory -Force $ghDir, $bin | Out-Null
Write-File (Join-Path $bin 'gh-fake.ps1') @'
$d = $env:NN_FAKE_GH_DIR
Add-Content -LiteralPath (Join-Path $d 'calls.log') ($args -join ' ')
if ($args[0] -ne 'run' -or $args[1] -ne 'list') { [Console]::Error.WriteLine('fake gh: unsupported'); exit 1 }
$slug = $args[[array]::IndexOf($args, '--repo') + 1]
$sha = $args[[array]::IndexOf($args, '--commit') + 1]
$repo = $slug.Split('/')[-1].Replace('.git', '')
$f = Join-Path $d "$repo.txt"
if (-not (Test-Path -LiteralPath $f)) { '[]'; exit 0 }
if ((Get-Content -LiteralPath $f -Raw).Trim() -eq 'error') { [Console]::Error.WriteLine('HTTP 502'); exit 1 }
$lines = @(Get-Content -LiteralPath $f)
$n = Join-Path $d "$repo.n"
$i = if (Test-Path $n) { [int](Get-Content $n) } else { 0 }
Set-Content $n ($i + 1)
$line = $lines[[Math]::Min($i, $lines.Count - 1)]
if ($line -eq 'none') { '[]'; exit 0 }
$st, $co = $line -split ' '
ConvertTo-Json -InputObject @(@{ databaseId = 1; status = $st; conclusion = $(if ($co) { $co } else { $null }); url = "https://example.invalid/$repo/runs/1?sha=$sha" }) -Compress
'@
if ($IsWindows) { Set-Content (Join-Path $bin 'gh.cmd') "@echo off`r`n`"$pwsh`" -NoProfile -NonInteractive -File `"$bin/gh-fake.ps1`" %*`r`n" }
else {
    $shim = Join-Path $bin 'gh'
    [IO.File]::WriteAllText($shim, "#!/bin/sh`nexec `"$pwsh`" -NoProfile -NonInteractive -File `"$bin/gh-fake.ps1`" `"`$@`"`n")
    & chmod +x $shim
}
$env:NN_FAKE_GH_DIR = $ghDir
$oldPath = $env:PATH
$env:PATH = "$bin$([IO.Path]::PathSeparator)$oldPath"

# -Repos takes a list, so the call goes through -Command with each value quoted.
function Q([string] $v) { "'" + $v.Replace("'", "''") + "'" }
function Invoke-Script([string] $Script, [string[]] $Repos, [string[]] $Rest) {
    $cmd = "& $(Q $Script) -Workspace $(Q $script:wsNow) -Repos $(($Repos | ForEach-Object { Q $_ }) -join ',') $($Rest -join ' ')"
    $out = & $pwsh -NoProfile -NonInteractive -Command "$cmd; exit `$LASTEXITCODE" 2>&1 | Out-String
    [pscustomobject]@{ Code = $LASTEXITCODE; Out = $out }
}
function Run-Publish($fx, [string[]] $Extra) {
    $script:wsNow = $fx.Ws
    Invoke-Script (Join-Path $fx.Ws 'tools/ci/publish.ps1') @($fx.Mods.alpha, $fx.Mods.beta) (@('-PollSeconds', '1') + $(if ($Extra -notcontains '-StartMinutes') { @('-StartMinutes', '1') }) + $Extra)
}
function Origin-Main([string] $Dir) { G $Dir @('rev-parse', '--verify', 'origin/main') }
function Bare-Main([string] $Dir) { G "$Dir.git" @('rev-parse', 'refs/heads/main') }

try {
    New-Item -ItemType Directory -Force $tmp | Out-Null

    # The test never pushes anywhere real: every fixture remote is a local bare repo.
    $fx = New-Fixture 'a' '{"cases":"main"}'
    foreach ($d in @($fx.Ws, $fx.Ci) + $fx.Mods.Values) {
        $u = G $d @('remote', 'get-url', 'origin')
        Ok ($u -notmatch '^(https?|git|ssh)://|@' -and (Test-Path -LiteralPath $u)) "fixture remote of $(Split-Path -Leaf $d) is a local bare repo" $u
    }

    # The checkout sits on a feature branch whose canonical file differs: sync must use main's.
    G $fx.Ws @('checkout', '-q', '-b', 'feature') | Out-Null
    Write-File (Join-Path $fx.Ws 'tools/release/tests/modid-cases.json') '{"cases":"FEATURE"}'
    G $fx.Ws @('add', '-A') | Out-Null; G $fx.Ws @('commit', '-q', '-m', 'feature') | Out-Null

    # -WhatIf: changes nothing, says what it would do.
    $before = @{ ci = G $fx.Ci @('rev-parse', 'HEAD'); alpha = G $fx.Mods.alpha @('rev-parse', 'HEAD') }
    $r = Run-Publish $fx @('-WhatIf')
    Ok ($r.Code -eq 0 -and $r.Out -match 'WHATIF sync' -and $r.Out -match 'WHATIF alpha' -and $r.Out -match 'WHATIF beta') '-WhatIf: one line for the sync and one per repo' $r.Out
    Ok ((G $fx.Ci @('rev-parse', 'HEAD')) -eq $before.ci -and (G $fx.Mods.alpha @('rev-parse', 'HEAD')) -eq $before.alpha -and
        -not (Test-Path (Join-Path $fx.Ws '.worktrees')) -and (Bare-Main $fx.Ci) -eq $before.ci) '-WhatIf: no commit, no worktree, no push'

    # Full run: both CI runs appear in progress, then succeed (alpha) / fail (beta).
    Set-Content (Join-Path $ghDir 'alpha.txt') @('none', 'in_progress', 'completed success')
    Set-Content (Join-Path $ghDir 'beta.txt') @('in_progress', 'completed failure')
    $r = Run-Publish $fx @()
    Ok ($r.Code -eq 1) 'a failed CI run makes the exit code 1' "exit $($r.Code)`n$($r.Out)"
    Ok ($r.Out -match 'PASS sync' -and $r.Out -match 'PASS ci: pushed ci main') 'ci: synced and pushed' $r.Out
    Ok ($r.Out -match 'PASS alpha: pinned to \w+, pushed \w+; CI success') 'alpha: pinned, pushed, CI success reported' $r.Out
    Ok ($r.Out -match 'FAIL beta: pinned to \w+, pushed \w+; CI failure') 'beta: CI failure reported with the pin text' $r.Out
    $ciMain = G $fx.Ci @('rev-parse', 'HEAD')
    Ok ((Bare-Main $fx.Ci) -eq $ciMain) 'ci main is pushed to its remote'
    $cases = [IO.File]::ReadAllText((Join-Path $fx.Ci 'modid-cases.json'))
    Ok ($cases.Trim() -ceq '{"cases":"main"}') "the ci copy comes from the workspace's main, not the checked-out feature branch" $cases
    Ok ((G $fx.Ci @('show', 'HEAD:ue4ss-builtins.json')) -match 'BPModLoaderMod') 'the generated builtins file was written and committed'
    foreach ($m in 'alpha', 'beta') {
        $d = $fx.Mods[$m]
        $yml = G $d @('show', 'main:.github/workflows/ci.yml')
        Ok ($yml -match "mod\.yml@$ciMain # v0\.1\.0" -and $yml -match "ci-ref: $ciMain") "${m}: main pins ci main (uses and ci-ref)" $yml
        Ok ((Bare-Main $d) -eq (G $d @('rev-parse', 'main'))) "${m}: main is pushed to its remote"
        Ok ((G $d @('status', '--porcelain')) -eq '' -and -not (Test-Path (Join-Path $d '.worktrees/p'))) "${m}: clean checkout, worktree removed"
        Ok (-not (G $d @('branch', '--list', 'ci-pin-*'))) "${m}: the temporary branch is deleted"
    }
    Ok (-not (Test-Path (Join-Path $fx.Ws '.worktrees/pm')) -and -not (G $fx.Ci @('branch', '--list', 'ci-sync-*'))) 'the main worktree and the ci sync branch are gone'
    Ok ((Get-Content (Join-Path $ghDir 'calls.log') | Where-Object { $_ -match 'run list --repo [^ ]+/alpha' }).Count -ge 3) 'alpha was polled until the run completed'
    Ok ((G $fx.Ws @('rev-parse', '--abbrev-ref', 'HEAD')) -eq 'feature') "the checkout's own branch is untouched"

    # A second run: ci and the pins are current, nothing to commit or push, no CI to wait for.
    Remove-Item (Join-Path $ghDir 'calls.log')
    $r = Run-Publish $fx @()
    Ok ($r.Code -eq 0 -and $r.Out -match 'SKIP sync' -and $r.Out -match 'SKIP alpha: already pinned' -and $r.Out -match 'SKIP beta: already pinned') 'rerun: all steps skip' $r.Out
    Ok (-not (Test-Path (Join-Path $ghDir 'calls.log'))) 'rerun: gh is not called for repos that were not pushed'

    # ci changes again (main of the workspace gets a new case file): repos are re-pinned, a guard hook does not block it.
    $fx2 = New-Fixture 'b' '{"cases":"one"}'
    & $pwsh -NoProfile -File (Join-Path $workspace 'tools/lanes/guard.ps1') -Install -Repo $fx2.Mods.alpha 2>&1 | Out-Null
    Ok (Test-Path (Join-Path $fx2.Mods.alpha '.git/hooks/reference-transaction')) 'fixture: the guard hook is installed in alpha'
    Set-Content (Join-Path $ghDir 'alpha.txt') 'completed success'
    Set-Content (Join-Path $ghDir 'beta.txt') 'completed success'
    $r = Run-Publish $fx2 @()
    Ok ($r.Code -eq 0 -and $r.Out -match 'PASS alpha: pinned' -and $r.Out -match 'PASS beta: pinned') 'second fixture: both repos pinned, CI success, exit 0' $r.Out
    Ok ((G $fx2.Mods.alpha @('show', 'main:.github/workflows/ci.yml')) -match (G $fx2.Ci @('rev-parse', 'HEAD'))) "alpha (with the guard hook): the pin merged into main"

    # A ci push that fails stops everything before any mod repo is touched.
    $fx3 = New-Fixture 'c' '{"cases":"x"}'
    $alphaBefore = G $fx3.Mods.alpha @('rev-parse', 'HEAD')
    G $fx3.Ci @('remote', 'set-url', '--push', 'origin', (Join-Path $fx3.Root 'missing.git')) | Out-Null
    $r = Run-Publish $fx3 @('-NoWatch')
    Ok ($r.Code -eq 1 -and $r.Out -match 'FAIL ci: push failed' -and (G $fx3.Mods.alpha @('rev-parse', 'HEAD')) -eq $alphaBefore) 'a failed ci push stops before any mod repo is touched' $r.Out
    Ok (-not (Test-Path (Join-Path $fx3.Ci '.worktrees/s')) -and -not (Test-Path (Join-Path $fx3.Ws '.worktrees/pm'))) 'a failed run still removes its worktrees'

    # One repo's push fails (its remote is gone): the other repo is still published; -NoWatch skips gh.
    $fx4 = New-Fixture 'd' '{"cases":"y"}'
    G $fx4.Mods.alpha @('remote', 'set-url', '--push', 'origin', (Join-Path $fx4.Root 'gone.git')) | Out-Null
    Remove-Item (Join-Path $ghDir 'calls.log') -ErrorAction SilentlyContinue
    $r = Run-Publish $fx4 @('-NoWatch')
    Ok ($r.Code -eq 1 -and $r.Out -match 'FAIL alpha: push failed' -and $r.Out -match 'PASS beta: pinned to \w+, pushed \w+; CI not watched') 'one repo failing to push does not stop the other' $r.Out
    Ok (-not (Test-Path (Join-Path $ghDir 'calls.log'))) '-NoWatch does not call gh'

    Ok (-not (G $fx3.Ci @('branch', '--list', 'ci-sync-*'))) 'a failed run leaves no ci-sync branch behind'

    # A mod repo checked out on a feature branch (the ref-update path) is pinned without moving its checkout.
    Ok ($r.Out -match 'FAIL alpha' -and (G $fx4.Mods.alpha @('branch', '--list', 'ci-pin-*')) -eq '') 'a failed push leaves no ci-pin branch behind'
    $fx7 = New-Fixture 'g' '{"cases":"v"}'
    G $fx7.Mods.beta @('checkout', '-q', '-b', 'feature') | Out-Null
    $r = Run-Publish $fx7 @('-NoWatch')
    Ok ($r.Code -eq 0 -and (G $fx7.Mods.beta @('rev-parse', '--abbrev-ref', 'HEAD')) -eq 'feature' -and (G $fx7.Mods.beta @('show', 'main:.github/workflows/ci.yml')) -match (G $fx7.Ci @('rev-parse', 'HEAD'))) 'a repo checked out on another branch: main is pinned, the checkout stays' $r.Out

    # Local main that differs from the remote's is refused (unreleased commits must not ride along).
    $fx8 = New-Fixture 'h' '{"cases":"u"}'
    Write-File (Join-Path $fx8.Mods.alpha 'extra.txt') 'unreleased'
    G $fx8.Mods.alpha @('add', '-A') | Out-Null; G $fx8.Mods.alpha @('commit', '-q', '-m', 'unreleased') | Out-Null
    $r = Run-Publish $fx8 @('-NoWatch')
    Ok ($r.Code -eq 1 -and $r.Out -match 'FAIL alpha: main differs from origin/main \(1 ahead, 0 behind\)' -and (Bare-Main $fx8.Ci) -eq (G $fx8.Ci @('rev-parse', 'HEAD'))) 'local main ahead of the remote is refused before anything is pushed' $r.Out

    # gh errors and runs that never appear are reported per repo, not hung.
    $fx5 = New-Fixture 'e' '{"cases":"z"}'
    Set-Content (Join-Path $ghDir 'alpha.txt') 'error'
    Set-Content (Join-Path $ghDir 'beta.txt') 'none'
    $r = Run-Publish $fx5 @('-StartMinutes', '0')
    Ok ($r.Code -eq 1 -and $r.Out -match 'FAIL alpha: .*gh run list failed' -and $r.Out -match 'FAIL beta: .*no CI run appeared') 'a gh error and a missing run are each reported' $r.Out

    # Preconditions: a dirty mod checkout and a missing repo are refused before anything is pushed.
    $fx6 = New-Fixture 'f' '{"cases":"w"}'
    Write-File (Join-Path $fx6.Mods.beta 'dirty.txt') 'x'
    $r = Run-Publish $fx6 @('-NoWatch')
    Ok ($r.Code -eq 1 -and $r.Out -match 'FAIL beta: the checkout has uncommitted' -and (Bare-Main $fx6.Ci) -eq (G $fx6.Ci @('rev-parse', 'HEAD'))) 'a dirty mod checkout is refused before anything is pushed' $r.Out
    Remove-Item (Join-Path $fx6.Mods.beta 'dirty.txt')
    $script:wsNow = $fx6.Ws
    $r = Invoke-Script (Join-Path $fx6.Ws 'tools/ci/publish.ps1') @((Join-Path $fx6.Root 'nope')) @('-NoWatch')
    Ok ($r.Code -eq 1 -and $r.Out -match 'FAIL nope: not found') 'a missing repo is refused' $r.Out

    # The default repo list matches pin.ps1's.
    $list = { param($f) ([regex]::Match([IO.File]::ReadAllText($f), "'Nucleus'(?:, '[^']+')*").Value) }
    Ok ((& $list (Join-Path $workspace 'tools/ci/publish.ps1')) -ceq (& $list (Join-Path $workspace 'tools/ci/pin.ps1'))) "publish.ps1's default repos equal pin.ps1's"
} finally {
    $env:PATH = $oldPath
    Remove-Item Env:\NN_FAKE_GH_DIR -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
}
Write-Host ''
Write-Host "run-publish-tests: $script:passed passed, $script:failed failed"
if ($script:failed) { exit 1 }
