# Windows-only: the players installer, written for Windows PowerShell 5.1 on Windows game installs
<#
.SYNOPSIS
  Installs the Nuclear Nightmare base pack (pinned UE4SS, Nucleus and the Mod Manager) and mod zips into the game,
  or uninstalls them.
.DESCRIPTION
  Run it from the extracted base pack (or pass -Pack), never from inside the game folder:

    powershell -ExecutionPolicy Bypass -File .\Install-NNMods.ps1 -GameDir "<folder that holds NuclearNightmare\>"

  Before writing anything it checks the pack (the pinned UE4SS files, Nucleus, the Mod Manager), every -Mod zip and the game's
  NuclearNightmare\Binaries\Win64\ (W):
    fresh     no W\dwmapi.dll, no W\ue4ss\, no UE4SS files directly in W: every pack file is installed;
    existing  W\ue4ss\UE4SS.dll is the pinned build: only missing UE4SS files are added (settings, stock mods
              and mods.txt are kept) and Nucleus and the Mod Manager are each replaced only when absent, older
              or of unknown version (a newer one is kept). When W\dwmapi.dll is
              missing (UE4SS switched off, e.g. renamed to dwmapi.dll.off) it asks "Turn UE4SS back on?
              [y/N]" (-Ue4ssOn answers instead; -Yes does not): no leaves dwmapi.dll absent and installs the rest;
    conflict  another dwmapi.dll or UE4SS.dll, a ue4ss\ folder without UE4SS.dll, or UE4SS files directly in
              W: each is named on a "conflict:" line, and the script offers to move them into
              <game>\ue4ss-backup-<date>\ and install as fresh. Nothing changes unless the offer is accepted
              (-Yes, or answering y).
  Then it installs the pack's NuclearNightmare\ files and the -Mod zips, puts "Nucleus : 1" first and
  "ModManager : 1" right after it in ue4ss\Mods\mods.txt (both always on) and each mod's "<Name> : 1" above the
  comment lines before "Keybinds : 1", and records what it did in <game>\nn-mods-install.json.

  The Mod Manager (Mods\ModManager\) comes with the base pack, like Nucleus: a -Mod zip holding Mods\ModManager\
  is refused ("ModManager comes with the base pack"). A Mod Manager an earlier run installed from a -Mod zip is
  taken over without an id-conflict question; its state and settings stay.

  Different mod, same folder: when the pinned UE4SS is already there and a Mods\<Name>\ it replaces (a -Mod's
  folder, or Nucleus when it updates it) holds a mod.json with another id (ids compared ignoring case and the
  github.com/ form; a mod.json it can't read, over 64 KiB or with an invalid id counts as another id, shown as
  "unknown id"), it names both on "id-conflict:" lines (display name or name, and id) and asks "Replace the other
  mod? [y/N]" (-Yes answers yes). No: "refused: ...; nothing was changed", exit 1. Yes: the folder's files that no
  earlier install recorded move into the backup like any replaced player file. The same id is an update.

  It never overwrites or deletes a file it didn't write: before it writes a file or empties a folder (an older
  or unknown Nucleus, a Mods\<Name>\ replaced by -Mod, a pak at the same path, the mods.txt it edits), each
  file there that no earlier install recorded is moved into <game>\ue4ss-backup-<date>\ at its path under
  NuclearNightmare\ (one "backup:" line each). -Uninstall removes the recorded files and puts every backed-up
  file back. After a fresh or replaced install it also moves whatever else is under W\ue4ss\ (mods, settings
  and logs added later) into <game>\ue4ss-leftovers-<date>\ and names it; after an existing-mode install
  (the pinned UE4SS was already there) files the player added under W\ue4ss\ stay in place. A mods.txt
  edited in place is put back as it was when it is unchanged since the install; otherwise only the added
  lines are removed and the backup folder stays, holding the original mods.txt (delete it once the current
  mods.txt is as wanted).

  Player data (the Mod Manager's choices and settings): emptying a mod folder (a -Mod's, or Nucleus's on update)
  leaves settings.json and settings.json.bak directly in it in place, and in Mods\ModManager\ also state.json and
  state.json.mm-bak: neither recorded nor backed up, one "kept: <path> (player data)" line each. In a folder whose
  different-id replacement was accepted they move into the backup instead. A -Mod zip that holds such a path is
  refused.

  Stays off: a -Mod folder (never Nucleus or ModManager) gets "<Name> : 0" where "<Name> : 1" would go, not
  counted as added, with "mod: <Name> stays off (turned off in the Mod Manager)", when Mods\ModManager\state.json
  (or state.json.mm-bak when it is missing; read only, at most 16,384 bytes, UTF-8 JSON
  {"version":1,"off":[...]}) lists it in off (case ignored) and mods.txt has at least one line for it and none of
  them on (a value starting with 1). A state file it can't use gives one "mod-manager: <path> not used (<why>);
  mods it turned off are turned on" line. It never turns a mod on or off by itself and never writes that state.

  Renamed mods: the installer knows a few mods that got a new name (id and folder) before their public release
  ($Renames). When the pinned UE4SS is already there and a -Mod has such a new id while Mods\<old Name>\mod.json
  holds that mod's old id, it migrates the old folder: settings.json and settings.json.bak in it are written into
  the new folder (recorded) unless the new folder keeps its own, the old folder is emptied like an accepted
  different-id folder (its player data included: files no earlier install recorded move into the backup) and
  removed, every mods.txt line of the old name is removed ("mods.txt: removed ..."), and one "migrated: <old
  folder> -> <new folder>" line is reported. For stays off the old name counts as the mod's name too: the Mod
  Manager's off list may name either, and every line of either name must be off. A Mods\<old Name>\ without
  mod.json, or with another id, is another mod's: it and its lines stay untouched. A -Mod list holding a mod under
  both its old and its new id is refused. -Uninstall puts the old folder's backed-up files (its settings among
  them) back; mods.txt comes back as after any install: byte for byte when it is unchanged since, otherwise only
  the added lines are removed (the old name's line then stays gone).

  .disabled forms: a -Mod pak or Mods\<Name>\enabled.txt that is absent while its .disabled form exists, and the
  enabled.txt of a mod that stays off, is written to <file>.disabled ("mod: <path> installed as <leaf>.disabled
  (it is turned off)") and recorded under its own path. Such a .disabled form counts as recorded when its file is.

  Uninstall also removes a recorded pak's or enabled.txt's .disabled form when the file itself is absent, and
  every line of an added name whose value is 1 or 0.

  Mods fully off (CAP-16; -ModsOff, -ModsOn): for a game without any mods (to rule mods out, or to play unmodded)
  without uninstalling. The Mod Manager's pause is the everyday switch; this one also stops UE4SS, Nucleus and the
  Mod Manager. -ModsOff renames each of these that is a file or link (never a folder) to <file>.off:
    W\dwmapi.dll, whoever's it is (when it is absent, UE4SS is already switched off: one line says so);
    every .pak that nn-mods-install.json records and that is there under its own name (a .pak.disabled form, a pak
    turned off in the Mod Manager, is left alone);
    every pak that W\ue4ss\NucleusData\installed.txt (the Mod Manager's in-game installs; read only, at most 4 MiB,
    first line "nucleus-installed<TAB>1", then "<owner><TAB><sha256><TAB><target>" lines) names as
    NuclearNightmare\Content\Paks\LogicMods\<Name>.pak or NuclearNightmare\Content\Paks\<Name>_P.pak and that is
    there (other lines are ignored; a missing file is none; an unreadable or malformed one refuses -ModsOff).
  Nothing else changes: ue4ss\, mods.txt, settings and the Mod Manager's state stay. It is refused when mods are
  already off, when W\dwmapi.dll is a folder or when a <file>.off is already there. It records the list in the
  state (schema 2, "mods_off") before the first rename, then reports one "set aside: <file> -> <leaf>.off" line
  each. -ModsOn renames exactly those back ("put back: ..."; "already back: <file>" when only the file is there;
  "missing: <file> (left as it is)" when neither is) and writes the state as before -ModsOff (schema 1). It is
  refused when mods are not off, or when a listed file and its .off are both there. While mods are off an install
  or update is refused; -Uninstall first turns them back on (the -ModsOn rules and lines), then uninstalls; they
  stay on even when the uninstall is then refused.

  Output: one report line per action on stdout. Exit 0 when done; 1 with a last line "refused: <reason>"
  (nothing was written unless the reason says otherwise); 2 with "declined: nothing was changed".
  It never starts the game, downloads anything or touches files outside the game folder and the pack.
  The game counts as running only when a NuclearNightmare-Win64-Shipping process runs from the game folder's exe
  (its path, case ignored), or such a process runs and the exe is in use. An exe in use with no game process is
  another program's (right after Windows or Steam starts: Steam updating or verifying, or antivirus): it says so
  in one line, waits up to 30 s (checking every 3 s) and goes on once the exe is free; otherwise it refuses with
  that reason, never "the game is running".

  Guided mode: started with no arguments at all, it installs the default pack (see -Pack) with no mods; it never
  lists or reads zips beside it. It asks:
    1. the game folder: the Nuclear Nightmare (Steam app 2909110) folder from Steam's libraryfolders.vdf and
       appmanifest_2909110.acf (Steam's folder from HKCU\Software\Valve\Steam SteamPath, else
       C:\Program Files (x86)\Steam), checked like -GameDir; when there is none, a pasted path (surrounding
       quotes removed, checked like -GameDir, 3 tries; none given is a refusal); when Steam's folder is in use
       by another program after the wait, it first asks "Try this folder again? (y/N)" (up to 3 times);
    2. when the game folder has nn-mods-install.json: with mods on, i (update), u (uninstall), f (turn mods fully
       off) or q (quit); with mods fully off, o (turn them back on), u (uninstall) or q (quit). The words update or
       install, uninstall, off and on are accepted too; any answer not offered quits (declined, exit 2). Otherwise
       "Install UE4SS, Nucleus and Mod Manager into <game folder>? (y/N)". No to a folder Steam named asks for
       another folder (none given: declined, exit 2), then asks again; no to a pasted folder is declined.
  Then it installs (or uninstalls) as with -GameDir; output, refusals and exit codes are the same, plus the
  guided lines, and an install or update ends with "Done. Start the game from Steam.", turning mods off with "Mods
  are fully off. Start the game from Steam to play without mods." and turning them on with "Mods are back on. Start
  the game from Steam.". It ends with "Press Enter
  to close" and waits for Enter, unless stdin is redirected. Any argument turns guided mode off, so scripts and
  tests never wait.
  UI mode (Install-NNMods.exe's window; guided mode with NN_INSTALLER_UI=1 in the environment): the questions and
  progress become protocol lines on stdout; every other line is a log line, and nothing waits for Enter:
    NN:STEP <n>|3|<text>       each step: finding the game, confirm, installing / updating / uninstalling /
                               turning mods off / turning mods back on
    NN:ASK <question>          a yes/no question (also the back-up, UE4SS-on and replace questions); answer y or n
    NN:CHOOSE <letters>|<question>  the offered answers, iufq (update, uninstall, turn mods fully off, quit) or
                               ouq (turn mods back on, uninstall, quit); answer one of the letters
    NN:FOLDER <question>       the game folder; answer a path, or an empty line for none
    NN:RESULT ok|declined|refused <text>   exactly once, last; exit codes stay 0, 2 and 1
  Each answer is one stdin line (UTF-8 in UI mode).
  Test hooks (environment variables, only for tools/release/tests/run-install-tests.ps1): NN_INSTALLER_TEST_STEAM
  replaces the Steam folder (the registry and the default path are then not read); NN_INSTALLER_TEST_WAIT=1 makes
  guided mode wait for Enter even when stdin is redirected; NN_INSTALLER_TEST_BUSY_WAIT=<0-30> shortens the wait
  for an exe in use (seconds); NN_INSTALLER_TEST_NO_RESULT=1 leaves out the NN:RESULT line (the window's
  "stopped unexpectedly" case).
.PARAMETER GameDir
  The folder that holds NuclearNightmare\ (Steam: right-click the game > Manage > Browse local files).
.PARAMETER Pack
  The extracted base pack folder or its base-<version>.zip. Default: the folder holding this script; run by
  Install-NNMods.exe, the base pack the exe carries (it writes it to its temp folder and names it in
  NN_INSTALLER_PACK; the exe's own folder is not used).
.PARAMETER Mod
  Mod zips (<mod>-<version>.zip from the catalog) to install with it; several as -Mod a.zip,b.zip.
  A zip whose mod.json scope is not one of client, host, host-plus, both is refused.
.PARAMETER Yes
  Accepts the back-up-and-replace offer and the different-id replace without asking.
.PARAMETER Ue4ssOn
  Answers "Turn UE4SS back on?" without asking, when the pinned UE4SS is installed but switched off (no
  Win64\dwmapi.dll): true, $true or 1 turns it on (writes the pack's dwmapi.dll), false, $false or 0 leaves it
  off. Case is ignored; any other value is always refused, even when UE4SS isn't switched off (a valid value
  is then ignored).
.PARAMETER Uninstall
  Removes what nn-mods-install.json records and puts the backup (and every file moved into it) back. When mods are
  fully off, it first turns them back on; they stay on even when the uninstall is then refused.
.PARAMETER ModsOff
  Turns mods fully off (see "Mods fully off" above): needs -GameDir and nn-mods-install.json. Can not be used with
  -ModsOn, -Uninstall, -Mod or -Ue4ssOn; -Pack and -Yes are ignored.
.PARAMETER ModsOn
  Turns mods back on after -ModsOff. Can not be used with -ModsOff, -Uninstall, -Mod or -Ue4ssOn; -Pack and -Yes are
  ignored.
.EXAMPLE
  powershell -ExecutionPolicy Bypass -File .\Install-NNMods.ps1 -GameDir "C:\Program Files (x86)\Steam\steamapps\common\Nuclear Nightmare"
.EXAMPLE
  powershell -ExecutionPolicy Bypass -File .\Install-NNMods.ps1 -GameDir "D:\Games\Nuclear Nightmare" -Mod .\hud-clock-1.0.0.zip
.EXAMPLE
  powershell -ExecutionPolicy Bypass -File .\Install-NNMods.ps1 -GameDir "D:\Games\Nuclear Nightmare" -Mod .\hud-clock-1.0.0.zip -Ue4ssOn true
.EXAMPLE
  powershell -ExecutionPolicy Bypass -File .\Install-NNMods.ps1 -GameDir "D:\Games\Nuclear Nightmare" -Uninstall
.EXAMPLE
  powershell -ExecutionPolicy Bypass -File .\Install-NNMods.ps1 -GameDir "D:\Games\Nuclear Nightmare" -ModsOff
#>
#Requires -Version 5.1
param(
    [string] $GameDir,
    [string] $Pack,
    [string[]] $Mod,
    [switch] $Yes,
    # A string, not [bool]: a [bool] parameter can't bind through -File in Windows PowerShell 5.1 or pwsh 7.
    [string] $Ue4ssOn,
    [switch] $Uninstall,
    [switch] $ModsOff,
    [switch] $ModsOn
)
$ErrorActionPreference = 'Stop'
$Ue4ssOnGiven = $PSBoundParameters.ContainsKey('Ue4ssOn')
# Guided mode: no arguments at all (Install-NNMods.exe double-clicked). Any argument keeps the command-line mode.
$Guided = $PSBoundParameters.Count -eq 0 -and $args.Count -eq 0
# UI mode: guided mode run by Install-NNMods.exe's window (or its -NoWindow), which reads the NN: protocol lines.
$UiMode = $Guided -and "$env:NN_INSTALLER_UI" -ceq '1'

# SHA-256 of the pinned UE4SS v3.0.1-1181-g83330635 files (base-pack/base.json; base-pack.ps1 checks they match).
$PinnedDwmapi = '93b9431a5a4f32c675d269c5da1c9b3ec6f88552ec20c282ab435f411e9271fb'
$PinnedUe4ssDll = 'ce5e3c46a920cc00b2817ac61e438c9162830290379d0b5b9c4dfc2b29459290'

$PinnedUe4ss = 'v3.0.1-1181-g83330635'
$StateName = 'nn-mods-install.json'
$Win64Rel = 'NuclearNightmare/Binaries/Win64'
$ModsRel = "$Win64Rel/ue4ss/Mods"
$ModsTxtRel = "$ModsRel/mods.txt"
$NucleusRel = "$ModsRel/Nucleus"
$LogicModsRel = 'NuclearNightmare/Content/Paks/LogicMods'
$NucleusPakRel = "$LogicModsRel/Nucleus.pak"
$ExeRel = "$Win64Rel/NuclearNightmare-Win64-Shipping.exe"
# Mods fully off (-ModsOff / -ModsOn): what may be set aside, and the Mod Manager's list of its in-game installs
# (Nucleus native/src/stage/plan.cpp parse_installed; read only here, at most $MaxInstalled bytes).
$DwmapiRel = "$Win64Rel/dwmapi.dll"
$PaksRel = 'NuclearNightmare/Content/Paks'
$InstalledRel = "$Win64Rel/ue4ss/NucleusData/installed.txt"
$MaxInstalled = 4194304
$SemverRx = '^(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)(-[0-9A-Za-z.-]+)?(\+[0-9A-Za-z.-]+)?\z'
$NameRx = '^[A-Za-z0-9_-]+\z'
$BackupRx = '^ue4ss-backup-\d{4}-\d{2}-\d{2}(-\d+)?\z'
$Sha256Rx = '^[0-9a-f]{64}\z'
$OldLayoutItems = 'UE4SS.dll', 'UE4SS-settings.ini', 'UE4SS.log', 'xinput1_3.dll', 'Mods'
$BackupItemNames = @('dwmapi.dll', 'ue4ss') + $OldLayoutItems
$Ci = [StringComparison]::OrdinalIgnoreCase
# Nucleus's id; ids are compared through ConvertTo-ModId (the block below).
$CoreId = 'nuclearnightmare-community.nucleus'
# The base pack's zip name: base-<x.y.z>[-<prerelease>].zip, case-sensitive (a regex, not a base-* glob, which a mod
# named base-x would match). Same pattern in the map kit's author/{make-zip.ps1,setup-exe/NNMapSetup.ps1} (C:\nn-maps\kit).
$PackZipRx = '^base-\d+\.\d+\.\d+(-[0-9A-Za-z.-]+)?\.zip$'
# A mod.json read for the different-id check is at most this many bytes.
$MaxModJson = 65536
# The Mod Manager's folder and its state file (read only here; mods/mod-manager Scripts/state.lua): at most
# $MaxMmState bytes, {"version":1,"off":[<folders the player turned off>],...}; .mm-bak is an interrupted write's copy.
$MmName = 'ModManager'
# The Mod Manager comes with the base pack, like Nucleus (its folder and id).
$MmRel = "$ModsRel/$MmName"
$MmId = 'nuclearnightmare-community.mod-manager'
$MmStateRel = "$ModsRel/$MmName/state.json"
$MaxMmState = 16384
$MmFolderRx = '^[A-Za-z0-9_-]{1,64}\z'
# Player data: leaf names directly in a Mods/<Name>/ folder that emptying the folder leaves in place (Nucleus's
# settings store writes settings.json and .bak; the Mod Manager also writes state.json and .mm-bak).
$KeptLeaves = @('settings.json', 'settings.json.bak')
$MmKeptLeaves = @('state.json', 'state.json.mm-bak')
# Renamed mods (distribution story 15): <new id> = the folder and id the same mod had before its rename. In existing
# mode a -Mod with a new id migrates Mods/<old Name>/ when its mod.json holds the old id (see "Renamed mods" above).
$Renames = @{
    'nuclearnightmare-community.hud-clock'            = @{ Name = 'Clock'; Id = 'nuclearnightmare-community.clock' }
    'nuclearnightmare-community.custom-game-settings' = @{ Name = 'Difficulty'; Id = 'nuclearnightmare-community.difficulty' }
    'nuclearnightmare-community.game-fixes'           = @{ Name = 'RandomMode'; Id = 'nuclearnightmare-community.random-mode' }
}

# BEGIN modid
# Mod id normalizer (mod-ids.md, "Normalizer"). Canonical copy: tools/release/modid.ps1, cases:
# tools/release/tests/modid-cases.json, Lua twin: Nucleus lua/pkg/modid.lua. Never throws.
#   ConvertTo-ModId $x       -> @{ Id = '<owner>.<mod>'; Error = $null } or @{ Id = $null; Error = '<message>' }
#   Test-ModDisplayName $x   -> $null when $x is a valid displayName, else a message
# Only ASCII letters are lowercased and the length is counted in UTF-8 bytes, as Lua does.
function ConvertTo-ModId {
    param([AllowNull()] [AllowEmptyString()] [object] $Id)
    $forms = 'use <owner>.<mod> or github.com/<owner>.<mod>'
    if ($Id -isnot [string]) { return @{ Id = $null; Error = 'an id must be a string' } }
    $raw = [string] $Id
    if ($raw.Length -eq 0) { return @{ Id = $null; Error = 'an id must not be empty' } }
    if ($raw.Length -gt 200 -or [Text.Encoding]::UTF8.GetByteCount($raw) -gt 200) {
        return @{ Id = $null; Error = 'an id must be at most 200 bytes' }
    }
    $chars = $raw.ToCharArray()
    for ($i = 0; $i -lt $chars.Length; $i++) {
        $n = [int] $chars[$i]
        if ($n -ge 65 -and $n -le 90) { $chars[$i] = [char] ($n + 32) }
    }
    $s = -join $chars
    if ($s.StartsWith('github.com/', [StringComparison]::Ordinal)) { $s = $s.Substring(11) }
    if ($s.Contains('://') -or $s.StartsWith('www.', [StringComparison]::Ordinal)) {
        return @{ Id = $null; Error = "an id is not a URL; $forms" }
    }
    $slash = $s.IndexOf('/')
    if ($slash -ge 0 -and $s.Substring(0, $slash).Contains('.')) {
        return @{ Id = $null; Error = "ids on hosts other than GitHub are not supported yet; $forms" }
    }
    if (-not $s.Contains('.')) { return @{ Id = $null; Error = "an id needs a namespace; $forms" } }
    if ($s -cnotmatch '\A[a-z0-9-]+\.[a-z0-9-]+\z') {
        return @{ Id = $null; Error = "an id must be <owner>.<mod> with only a-z, 0-9 and - in each part; $forms" }
    }
    return @{ Id = $s; Error = $null }
}

function Test-ModDisplayName {
    param([AllowNull()] [AllowEmptyString()] [object] $Name)
    if ($Name -isnot [string]) { return 'displayName must be a string' }
    $s = [string] $Name
    if ($s.Length -lt 1 -or $s.Length -gt 64) { return 'displayName must be 1 to 64 characters' }
    if ($s -cmatch '[\x00-\x1F\x7F]') { return 'displayName must not contain control characters' }
    if ($s.StartsWith(' ') -or $s.EndsWith(' ')) { return 'displayName must not start or end with a space' }
    return $null
}

# Mod scopes (index-format.md, "scope"): who needs the mod installed. Case-sensitive, in the order messages use.
#   client: works without the host; an unmodded host is fine.
#   host: only the host needs it; unmodded clients still play. Nucleus keeps it dormant on clients.
#   host-plus: the host needs it; clients who have it get the full experience, unmodded clients still play.
#   both: the host and every client need it.
#   Test-ModScope $x -> $null when $x is one of $ModScopes, else "scope: '<x>' is not one of client, host, host-plus, both"
$ModScopes = @('client', 'host', 'host-plus', 'both')
function Test-ModScope {
    param([AllowNull()] [AllowEmptyString()] [object] $Scope)
    if ($Scope -is [string] -and $ModScopes -ccontains $Scope) { return $null }
    $shown = if ($null -eq $Scope) { '' } else { [string] $Scope }
    if ($shown.Length -gt 40) { $shown = $shown.Substring(0, 40) + '...' }
    return "scope: '$shown' is not one of $($ModScopes -join ', ')"
}

# Mod descriptions and categories (spec-mod-manager-v2 categories.md). Category ids are case-sensitive; the first
# listed is the mod's primary one. The verifier refuses an unknown id, so adding one needs an index schema bump.
#   Test-ModDescription $x   -> $null when $x is 1-280 UTF-16 code units (.Length) of plain text, else
#                               "description: <problem>"
#   Test-ModCategories $x    -> $null when $x is an array of 1-3 distinct ids from $ModCategories, else
#                               "categories: <problem>" or "categories[<i>]: <problem>"
$ModCategories = @('gameplay', 'content', 'visuals', 'audio', 'ui', 'qol', 'tools', 'library', 'performance',
    'multiplayer', 'localization', 'overhaul', 'bug-fixes', 'maps')
function Test-ModDescription {
    param([AllowNull()] [AllowEmptyString()] [object] $Description)
    if ($Description -isnot [string]) { return 'description: missing or not a string' }
    $s = [string] $Description
    if ($s.Length -lt 1 -or $s.Length -gt 280) { return "description: must be 1 to 280 characters (has $($s.Length))" }
    # Control, format (bidi overrides, zero-width) and line/paragraph separator characters, as index.ps1 -Reason.
    if ($s -cmatch '[\p{Cc}\p{Cf}\p{Zl}\p{Zp}]') { return 'description: must not contain control characters' }
    # Any Unicode white space at either end (NBSP, U+3000 included), so an all-blank description is refused too.
    if ($s -cne $s.Trim()) { return 'description: must not start or end with a space' }
    return $null
}
function Test-ModCategories {
    param([AllowNull()] [object] $Categories)
    if ($Categories -isnot [array]) { return 'categories: missing or not an array' }
    $n = $Categories.Count
    if ($n -lt 1 -or $n -gt 3) { return "categories: must list 1 to 3 categories (has $n)" }
    $seen = @()
    for ($i = 0; $i -lt $n; $i++) {
        $c = $Categories[$i]
        if ($c -isnot [string]) { return "categories[$i]: not a string" }
        if (-not ($ModCategories -ccontains $c)) {
            $shown = [string] $c
            if ($shown.Length -gt 40) { $shown = $shown.Substring(0, 40) + '...' }
            return "categories[$i]: '$shown' is not one of $($ModCategories -join ', ') (categories.md)"
        }
        if ($seen -ccontains $c) { return "categories[$i]: '$c' is listed more than once" }
        $seen += $c
    }
    return $null
}

# Screenshots (spec-mod-manager-v2 story 8; index-format.md "screenshots"): per version, at most $ModScreenshotMax
# PNG or JPEG images of 1 to $ModScreenshotMaxBytes bytes and $ModScreenshotMinWidth x $ModScreenshotMinHeight to
# $ModScreenshotMaxWidth x $ModScreenshotMaxHeight pixels, each with a caption. Changing a bound is a format change.
#   Test-ModCaption $x       -> $null when $x is 1-80 UTF-16 code units of plain text (description's rules), else
#                               "caption: <problem>"
#   Test-ModScreenshots $x   -> $null when $x is the index form, an array of 0-6 objects {url, caption, sha256,
#                               size, width, height} with distinct urls, else "screenshots: <problem>" or
#                               "screenshots[<i>].<field>: <problem>". The url rule (release asset of the
#                               package repo, tag v<version>, .png/.jpg/.jpeg) is checked by the caller.
$ModScreenshotMax = 6
$ModScreenshotMaxBytes = 2097152
$ModScreenshotMinWidth = 320
$ModScreenshotMaxWidth = 3840
$ModScreenshotMinHeight = 180
$ModScreenshotMaxHeight = 2160
$ModCaptionMax = 80
function Test-ModCaption {
    param([AllowNull()] [AllowEmptyString()] [object] $Caption)
    if ($Caption -isnot [string]) { return 'caption: missing or not a string' }
    $s = [string] $Caption
    if ($s.Length -lt 1 -or $s.Length -gt $ModCaptionMax) { return "caption: must be 1 to $ModCaptionMax characters (has $($s.Length))" }
    if ($s -cmatch '[\p{Cc}\p{Cf}\p{Zl}\p{Zp}]') { return 'caption: must not contain control characters' }
    if ($s -cne $s.Trim()) { return 'caption: must not start or end with a space' }
    return $null
}
function Test-ModScreenshots {
    param([AllowNull()] [object] $Screenshots)
    if ($Screenshots -isnot [array]) { return 'screenshots: not an array' }
    $n = $Screenshots.Count
    if ($n -gt $ModScreenshotMax) { return "screenshots: must list at most $ModScreenshotMax (has $n)" }
    $urls = @()
    for ($i = 0; $i -lt $n; $i++) {
        $s = $Screenshots[$i]
        $at = "screenshots[$i]"
        if ($s -isnot [Management.Automation.PSCustomObject]) { return "${at}: not an object" }
        $names = @($s.PSObject.Properties | ForEach-Object { $_.Name })
        foreach ($f in 'url', 'caption', 'sha256', 'size', 'width', 'height') {
            if (-not ($names -ccontains $f)) { return "$at.${f}: missing" }
        }
        if ($s.url -isnot [string] -or $s.url.Length -lt 1) { return "$at.url: not a non-empty string" }
        $ce = Test-ModCaption $s.caption
        if ($ce) { return "$at.$ce" }
        if ($s.sha256 -isnot [string] -or $s.sha256 -cnotmatch '\A[0-9a-fA-F]{64}\z') { return "$at.sha256: not 64 hex digits" }
        $bounds = @(@('size', 1, $ModScreenshotMaxBytes), @('width', $ModScreenshotMinWidth, $ModScreenshotMaxWidth),
            @('height', $ModScreenshotMinHeight, $ModScreenshotMaxHeight))
        foreach ($b in $bounds) {
            $v = $s.($b[0])
            if (-not ($v -is [int] -or $v -is [long]) -or $v -lt $b[1] -or $v -gt $b[2]) {
                return "$at.$($b[0]): not an integer from $($b[1]) to $($b[2])"
            }
        }
        $low = $s.url.ToLowerInvariant()
        if ($urls -ccontains $low) { return "$at.url: listed more than once" }
        $urls += $low
    }
    return $null
}

# Icon (spec-mod-manager-v2 story 10; index-format.md "icon"): per version, one square PNG of 1 to $ModIconMaxBytes
# bytes and $ModIconMinSize to $ModIconMaxSize pixels a side. Changing a bound is a format change.
#   Test-ModIcon $x          -> $null when $x is the index form, an object with url (non-empty string), sha256 (64
#                               hex) and size (integer 1 to $ModIconMaxBytes), extra fields ignored, else
#                               "icon: <problem>" or "icon.<field>: <problem>". The url rule (release asset of the
#                               package repo, tag v<version>, .png) is checked by the caller.
$ModIconMaxBytes = 262144
$ModIconMinSize = 64
$ModIconMaxSize = 512
function Test-ModIcon {
    param([AllowNull()] [object] $Icon)
    if ($Icon -isnot [Management.Automation.PSCustomObject]) { return 'icon: not an object' }
    $names = @($Icon.PSObject.Properties | ForEach-Object { $_.Name })
    foreach ($f in 'url', 'sha256', 'size') {
        if (-not ($names -ccontains $f)) { return "icon.${f}: missing" }
    }
    if ($Icon.url -isnot [string] -or $Icon.url.Length -lt 1) { return 'icon.url: not a non-empty string' }
    if ($Icon.sha256 -isnot [string] -or $Icon.sha256 -cnotmatch '\A[0-9a-fA-F]{64}\z') { return 'icon.sha256: not 64 hex digits' }
    $v = $Icon.size
    if (-not ($v -is [int] -or $v -is [long]) -or $v -lt 1 -or $v -gt $ModIconMaxBytes) {
        return "icon.size: not an integer from 1 to $ModIconMaxBytes"
    }
    return $null
}

# Map block (spec-map-mods-v1 story 1; mod-ids.md, "map"): a mod.json "map" {level, name, credits, region?} makes the mod a map.
#   Test-ModMap $mod  -> string[] of messages ("mod.json field map...", none when the block is good), checking the
#                        parsed mod.json's own fields: map is an object; level is /Game/Mods/<Name>/<path> with <Name>
#                        the mod's name (case-sensitive) and every segment [A-Za-z0-9_]+ (1 to 200 characters, so no
#                        .. and no other folder); name follows displayName's rules; region (optional, spec-game-update-v8-3-3
#                        story 77) follows them too; credits is a path inside the
#                        package folder Mods/<Name>/ (/ separators, segments [A-Za-z0-9._-]+ not ending in a dot, at
#                        most 200 characters, ending .md or .txt in any case); scope is both; categories has maps.
#                        The credits file itself is checked by the caller (Test-ModMapPackage). Text from a package
#                        is untrusted: nothing here turns it into a path or a travel URL.
$ModMapCreditsMaxBytes = 65536
function Test-ModMap {
    param([AllowNull()] [object] $Mod)
    $errs = New-Object Collections.Generic.List[string]
    $at = 'mod.json field map'
    $has = { param($o, [string] $n) ($o -is [Management.Automation.PSCustomObject]) -and (@($o.PSObject.Properties | ForEach-Object { $_.Name }) -ccontains $n) }
    if (-not (& $has $Mod 'map')) { $errs.Add("${at}: missing"); return $errs.ToArray() }
    $map = $Mod.map
    $nm = ''
    if ((& $has $Mod 'name') -and $Mod.name -is [string]) { $nm = [string] $Mod.name }
    if ($map -isnot [Management.Automation.PSCustomObject]) { $errs.Add("${at}: not an object {level, name, credits}"); return $errs.ToArray() }
    # level
    $lv = $null
    if (& $has $map 'level') { $lv = $map.level }
    if ($lv -isnot [string] -or $lv.Length -lt 1 -or $lv.Length -gt 200) {
        $errs.Add("${at}.level: missing or not a string of 1 to 200 characters")
    } else {
        $shown = $lv
        if ($shown.Length -gt 60) { $shown = $shown.Substring(0, 60) + '...' }
        $segs = $lv.Split('/')
        $ok = $segs.Count -ge 5 -and $segs[0] -ceq '' -and $segs[1] -ceq 'Game' -and $segs[2] -ceq 'Mods' -and $nm.Length -gt 0 -and $segs[3] -ceq $nm
        for ($i = 3; $ok -and $i -lt $segs.Count; $i++) { if ($segs[$i] -cnotmatch '\A[A-Za-z0-9_]+\z') { $ok = $false } }
        if (-not $ok) {
            $errs.Add("${at}.level: '$shown' is not /Game/Mods/<Name>/<path> (the mod's own name '$nm', then one or more segments of [A-Za-z0-9_] joined by /)")
        }
    }
    # name
    $mn = $null
    if (& $has $map 'name') { $mn = $map.name }
    $de = Test-ModDisplayName $mn
    if ($de) { $errs.Add("${at}.name: " + ($de -creplace '\AdisplayName', 'name')) }
    # region (optional): the touchdown line's place after the name; displayName's rules, no date (the game's)
    if (& $has $map 'region') {
        # stricter than displayName, like Nucleus's validName (the text is shown in game and written to the log)
        $de = Test-ModDisplayName $map.region
        if ($de) { $errs.Add("${at}.region: " + ($de -creplace '\AdisplayName', 'region')) }
        elseif ($map.region -cmatch '[\u0080-\u009F\u00A0\u200B-\u200F\u2028-\u202E\u2060-\u2064\uFEFF]') { $errs.Add("${at}.region: region must not contain invisible or C1 control characters") }
        elseif ($map.region -cmatch '[<>"\\|]') { $errs.Add("${at}.region: region must not contain any of < > `" \ |") }
    }
    # credits
    $cr = $null
    if (& $has $map 'credits') { $cr = $map.credits }
    if ($cr -isnot [string] -or $cr.Length -lt 1 -or $cr.Length -gt 200) {
        $errs.Add("${at}.credits: missing or not a string of 1 to 200 characters")
    } else {
        $shown = $cr
        if ($shown.Length -gt 60) { $shown = $shown.Substring(0, 60) + '...' }
        $badSeg = @($cr.Split('/') | Where-Object { $_ -cnotmatch '\A[A-Za-z0-9._-]+\z' -or $_.EndsWith('.') })
        if ($badSeg.Count) {
            $errs.Add("${at}.credits: '$shown' is not a path of [A-Za-z0-9._-] segments joined by / (no segment ending in a dot, such as . or ..)")
        } elseif ($cr -cnotmatch '(?i)\.(md|txt)\z') {
            $errs.Add("${at}.credits: '$shown' does not end in .md or .txt")
        }
    }
    # scope and categories
    $sc = $null
    if (& $has $Mod 'scope') { $sc = $Mod.scope }
    if ($sc -cne 'both') {
        $s2 = if ($sc -is [string]) { $sc } else { '' }
        if ($s2.Length -gt 40) { $s2 = $s2.Substring(0, 40) + '...' }
        $errs.Add("${at}: a map needs scope both (has '$s2')")
    }
    $cats = $null
    if (& $has $Mod 'categories') { $cats = $Mod.categories }
    if ($cats -isnot [array] -or -not ($cats -ccontains 'maps')) { $errs.Add("${at}: a map needs the maps category") }
    return $errs.ToArray()
}
# END modid

$script:refusal = $null
$script:busy = $false
function Refuse([string] $message) { $script:refusal = $message; throw $message }
function Report([string] $line) { [Console]::Out.WriteLine($line) }
# "1 file", "2 files".
function Count-Of([int] $n, [string] $noun) { if ($n -eq 1) { "1 $noun" } else { "$n ${noun}s" } }
# A game-relative path ("NuclearNightmare/...") as printed in reports (backslashes).
function Win([string] $rel) { $rel -replace '/', '\' }
# -Ue4ssOn as $true / $false, $null when not given; any other value is refused.
function Ue4ssOn-Answer {
    if (-not $Ue4ssOnGiven) { return $null }
    $v = "$Ue4ssOn".Trim()
    if ($v -ieq 'true' -or $v -ieq '$true' -or $v -ceq '1') { return $true }
    if ($v -ieq 'false' -or $v -ieq '$false' -or $v -ceq '0') { return $false }
    Refuse "-Ue4ssOn '$Ue4ssOn' is not true or false (true, false, `$true, `$false, 1 or 0)"
}

function Hex([byte[]] $b) { ([BitConverter]::ToString($b) -replace '-', '').ToLowerInvariant() }
function Sha-Bytes([byte[]] $b) {
    $h = [Security.Cryptography.SHA256]::Create()
    try { Hex $h.ComputeHash($b) } finally { $h.Dispose() }
}
function Sha-File([string] $path) {
    $h = [Security.Cryptography.SHA256]::Create()
    $s = [IO.File]::OpenRead($path)
    try { Hex $h.ComputeHash($s) } finally { $s.Dispose(); $h.Dispose() }
}
function Same-Bytes([byte[]] $a, [byte[]] $b) {
    if ($a.Length -ne $b.Length) { return $false }
    for ($i = 0; $i -lt $a.Length; $i++) { if ($a[$i] -ne $b[$i]) { return $false } }
    $true
}
function Full-Path([string] $p) {
    $f = [IO.Path]::GetFullPath($ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($p))
    if ($f.Length -gt 3) { $f = $f.TrimEnd('\', '/') }
    $f
}
# A game-relative path ("NuclearNightmare/...") as a full path under the game folder.
function Game-Path([string] $rel) { Join-Path $script:game ($rel -replace '/', '\') }
function Is-Under([string] $child, [string] $parent) {
    $child.Equals($parent, $Ci) -or $child.StartsWith($parent.TrimEnd('\') + '\', $Ci)
}
# Zip-style relative path rule: no \, no leading /, no :, no empty, . or .. segment.
function Is-SafeRel([string] $n) {
    if (-not $n -or $n.Contains('\') -or $n.StartsWith('/') -or $n.Contains(':')) { return $false }
    foreach ($s in $n.Split('/')) { if ($s -eq '' -or $s -eq '.' -or $s -eq '..') { return $false } }
    $true
}
function Utf8-Text([byte[]] $bytes, [string] $what) {
    try { $t = (New-Object Text.UTF8Encoding($false, $true)).GetString($bytes) } catch { Refuse "$what is not UTF-8 text" }
    if ($t.Length -gt 0 -and $t[0] -eq [char]0xFEFF) { $t = $t.Substring(1) }
    $t
}
function File-Version([string] $path) {
    try {
        $vi = (Get-Item -LiteralPath $path -Force).VersionInfo
        foreach ($v in $vi.ProductVersion, $vi.FileVersion) { if ($v -and "$v".Trim()) { return "version $("$v".Trim())" } }
    } catch { }
    'version unknown'
}

# Reads a zip's file entries (names ending in / are folders) into an ordered map path -> bytes.
# Refuses unsafe or duplicate paths (case ignored, as on Windows).
function Read-Zip([string] $path, [string] $what) {
    $files = New-Object Collections.Specialized.OrderedDictionary ([StringComparer]::OrdinalIgnoreCase)
    try { $z = [IO.Compression.ZipFile]::OpenRead($path) } catch { Refuse "$what is not a readable zip: $path" }
    try {
        foreach ($e in $z.Entries) {
            $n = $e.FullName
            if ($n.EndsWith('/') -and $e.Length -eq 0) { continue }
            if (-not (Is-SafeRel $n)) { Refuse "$what has an unsafe path: $n" }
            if ($files.Contains($n)) { Refuse "$what lists $n more than once" }
            $s = $e.Open()
            try { $ms = New-Object IO.MemoryStream; $s.CopyTo($ms) } finally { $s.Dispose() }
            $files[$n] = $ms.ToArray()
        }
    } finally { $z.Dispose() }
    $files
}

# Semver precedence: -1, 0 or 1 (build metadata ignored).
function Compare-Semver([string] $a, [string] $b) {
    $ma = [regex]::Match($a, $SemverRx); $mb = [regex]::Match($b, $SemverRx)
    for ($i = 1; $i -le 3; $i++) {
        $x = $ma.Groups[$i].Value; $y = $mb.Groups[$i].Value
        if ($x.Length -ne $y.Length) { if ($x.Length -lt $y.Length) { return -1 } else { return 1 } }
        $c = [string]::CompareOrdinal($x, $y)
        if ($c -ne 0) { if ($c -lt 0) { return -1 } else { return 1 } }
    }
    $pa = $ma.Groups[4].Value; $pb = $mb.Groups[4].Value
    if (-not $pa -and -not $pb) { return 0 }
    if (-not $pa) { return 1 }
    if (-not $pb) { return -1 }
    $sa = $pa.Substring(1).Split('.'); $sb = $pb.Substring(1).Split('.')
    for ($i = 0; $i -lt [Math]::Min($sa.Count, $sb.Count); $i++) {
        $x = $sa[$i]; $y = $sb[$i]
        $nx = $x -match '^\d+\z'; $ny = $y -match '^\d+\z'
        if ($nx -and $ny) {
            if ($x.Length -ne $y.Length) { if ($x.Length -lt $y.Length) { return -1 } else { return 1 } }
            $c = [string]::CompareOrdinal($x, $y)
        } elseif ($nx) { return -1 } elseif ($ny) { return 1 } else { $c = [string]::CompareOrdinal($x, $y) }
        if ($c -ne 0) { if ($c -lt 0) { return -1 } else { return 1 } }
    }
    if ($sa.Count -eq $sb.Count) { return 0 }
    if ($sa.Count -lt $sb.Count) { return -1 }
    1
}

# --- mods.txt ------------------------------------------------------------------------------------------
# The mod name of a "Name : value" line, or $null for blank, comment and other lines.
function Line-Name([string] $line) {
    $t = $line.Trim()
    if (-not $t -or $t.StartsWith(';')) { return $null }
    $i = $t.IndexOf(':')
    if ($i -lt 1) { return $null }
    $t.Substring(0, $i).Trim()
}
function Split-ModsTxt([byte[]] $bytes) {
    $bom = $bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF
    $text = Utf8-Text $bytes 'ue4ss\Mods\mods.txt'
    $nl = if ($text.Contains("`r`n")) { "`r`n" } elseif ($text.Contains("`n")) { "`n" } else { "`r`n" }
    $lines = New-Object Collections.Generic.List[string]
    if ($text.Length) { foreach ($l in ($text -split "`r?`n")) { $lines.Add($l) } }
    $trailing = $text.EndsWith("`n")
    if ($trailing) { $lines.RemoveAt($lines.Count - 1) }
    @{ Bom = $bom; Nl = $nl; Lines = $lines; Trailing = $trailing }
}
function Join-ModsTxt($m) {
    $text = [string]::Join($m.Nl, $m.Lines.ToArray())
    if ($m.Trailing) { $text += $m.Nl }
    $b = (New-Object Text.UTF8Encoding($false)).GetBytes($text)
    if ($m.Bom) { $b = [byte[]](@(0xEF, 0xBB, 0xBF) + $b) }
    , $b
}
# $true when a mods.txt line is on: its value after the first ":", whitespace removed, starts with 1.
function Line-On([string] $line) {
    $i = $line.IndexOf(':')
    $i -ge 0 -and ($line.Substring($i + 1) -replace '\s', '').StartsWith('1')
}
# Puts "Nucleus : 1" first and "ModManager : 1" second (other lines of either removed) and each name's "<Name> : 1" directly above the
# comment lines that precede "Keybinds : 1" (at the end when there is none); a name in $off gets "<Name> : 0"
# there instead and is not counted as added. $drop maps a migrated mod's old name to its new one: every line of the
# old name is removed. Returns bytes, reports, added lines.
function Edit-ModsTxt([byte[]] $bytes, [string[]] $names, $off, [hashtable] $drop = @{}) {
    $m = Split-ModsTxt $bytes
    $L = $m.Lines
    $reports = New-Object Collections.Generic.List[string]
    $added = New-Object Collections.Generic.List[string]
    if (-not $m.Trailing -and $L.Count -eq 0) { $m.Trailing = $true }
    foreach ($oldName in @($drop.Keys)) {
        for ($i = $L.Count - 1; $i -ge 0; $i--) {
            if ((Line-Name $L[$i]) -ieq $oldName) { $reports.Add("mods.txt: removed ""$($L[$i].Trim())"" ($($drop[$oldName]) replaces it)"); $L.RemoveAt($i) }
        }
    }

    $idx = @(for ($i = 0; $i -lt $L.Count; $i++) { if ((Line-Name $L[$i]) -ieq 'Nucleus') { $i } })
    if (-not ($idx.Count -eq 1 -and $idx[0] -eq 0 -and $L[0].Trim() -ceq 'Nucleus : 1')) {
        if ($idx.Count -eq 0) {
            $added.Add('Nucleus : 1'); $reports.Add('mods.txt: added "Nucleus : 1" as the first line')
        } else {
            $old = @($idx | ForEach-Object { $L[$_].Trim() }) -join '", "'
            $reports.Add("mods.txt: ""Nucleus : 1"" is now the first line (was ""$old"")")
        }
        for ($j = $idx.Count - 1; $j -ge 0; $j--) { $L.RemoveAt($idx[$j]) }
        $L.Insert(0, 'Nucleus : 1')
    }
    # "ModManager : 1" right after it (other ModManager lines removed): the base pack's, always on.
    $idx = @(for ($i = 0; $i -lt $L.Count; $i++) { if ((Line-Name $L[$i]) -ieq $MmName) { $i } })
    if (-not ($idx.Count -eq 1 -and $idx[0] -eq 1 -and $L[1].Trim() -ceq "$MmName : 1")) {
        if ($idx.Count -eq 0) {
            $added.Add("$MmName : 1"); $reports.Add("mods.txt: added ""$MmName : 1"" right after ""Nucleus : 1""")
        } else {
            $old = @($idx | ForEach-Object { $L[$_].Trim() }) -join '", "'
            $reports.Add("mods.txt: ""$MmName : 1"" is now right after ""Nucleus : 1"" (was ""$old"")")
        }
        for ($j = $idx.Count - 1; $j -ge 0; $j--) { $L.RemoveAt($idx[$j]) }
        $L.Insert(1, "$MmName : 1")
    }
    foreach ($name in $names) {
        $isOff = $null -ne $off -and $off.Contains($name)
        $want = if ($isOff) { "$name : 0" } else { "$name : 1" }
        $idx = @(for ($i = 0; $i -lt $L.Count; $i++) { if ((Line-Name $L[$i]) -ieq $name) { $i } })
        $oldLines = @($idx | ForEach-Object { $L[$_].Trim() })
        for ($j = $idx.Count - 1; $j -ge 0; $j--) { $L.RemoveAt($idx[$j]) }
        $k = -1
        for ($i = 0; $i -lt $L.Count; $i++) { if ((Line-Name $L[$i]) -ieq 'Keybinds') { $k = $i; break } }
        if ($k -ge 0) {
            $at = $k
            while ($at -gt 0 -and $L[$at - 1].TrimStart().StartsWith(';')) { $at-- }
            $where = 'above the comment lines before "Keybinds : 1"'
        } else {
            $at = $L.Count
            $where = 'at the end (there is no "Keybinds : 1" line)'
        }
        $L.Insert($at, $want)
        if ($idx.Count -eq 0) {
            if (-not $isOff) { $added.Add($want) }
            $reports.Add("mods.txt: added ""$want"" $where")
        } elseif (-not ($idx.Count -eq 1 -and $oldLines[0] -ceq $want -and $idx[0] -eq $at)) {
            $reports.Add("mods.txt: ""$want"" is now $where (was ""$($oldLines -join '", "')"")")
        }
    }
    $new = Join-ModsTxt $m
    if (Same-Bytes $new $bytes) { $reports.Clear(); $reports.Add('mods.txt: unchanged') }
    @{ Bytes = $new; Reports = $reports; Added = $added }
}
# Removes, for each given "<Name> : 1", every line of that name whose value is 1 or 0 (uninstall of an
# existing-mode install; the 0 is a mod the player turned off). Removed lists each line as found, trimmed.
function Remove-ModsLines([byte[]] $bytes, [string[]] $lines) {
    $m = Split-ModsTxt $bytes
    $removed = New-Object Collections.Generic.List[string]
    foreach ($want in $lines) {
        $name = Line-Name $want
        for ($i = $m.Lines.Count - 1; $i -ge 0; $i--) {
            $t = $m.Lines[$i].Trim()
            if ((Line-Name $t) -ieq $name -and $t.Substring($t.IndexOf(':') + 1).Trim() -cin '1', '0') { $m.Lines.RemoveAt($i); $removed.Add($t) }
        }
    }
    @{ Bytes = (Join-ModsTxt $m); Removed = $removed }
}

# --- state ---------------------------------------------------------------------------------------------
function Str-Array($v, [string] $field) {
    if ($null -eq $v) { Refuse "$StateName field ${field}: missing" }
    if ($v -isnot [array]) { Refuse "$StateName field ${field}: not an array" }
    foreach ($x in $v) { if ($x -isnot [string]) { Refuse "$StateName field ${field}: not an array of strings" } }
    , [string[]]$v
}
function Read-State([string] $path) {
    try { $s = [IO.File]::ReadAllText($path, [Text.Encoding]::UTF8) | ConvertFrom-Json } catch { Refuse "$StateName is not valid JSON: $path" }
    if ($s -isnot [Management.Automation.PSCustomObject]) { Refuse "$StateName is not a JSON object: $path" }
    $names = @($s.PSObject.Properties | ForEach-Object { $_.Name })
    if (($s.schema -is [int] -or $s.schema -is [long]) -and $s.schema -gt 2) {
        Refuse "$StateName was written by a newer installer (schema $($s.schema)); use that installer or a newer one: $path"
    }
    foreach ($f in 'schema', 'base', 'mode', 'backup', 'backup_items', 'files', 'preserved', 'mods_txt_added', 'mods_txt_sha256') {
        if ($names -cnotcontains $f) { Refuse "$StateName field ${f}: missing" }
    }
    if ($s.schema -isnot [int] -and $s.schema -isnot [long] -or ($s.schema -ne 1 -and $s.schema -ne 2)) { Refuse "$StateName field schema: not 1 or 2" }
    # Schema 2 exactly while mods are fully off (-ModsOff): mods_off lists what was set aside as <file>.off.
    $modsOff = $null
    if ($s.schema -eq 1 -and $names -ccontains 'mods_off') { Refuse "$StateName field mods_off: set in schema 1" }
    if ($s.schema -eq 2) {
        if ($names -cnotcontains 'mods_off') { Refuse "$StateName field mods_off: missing (schema 2)" }
        $modsOff = Str-Array $s.mods_off 'mods_off'
        foreach ($f in $modsOff) {
            $ok = (Is-SafeRel $f) -and ($f -ceq $DwmapiRel -or ($f.StartsWith("$PaksRel/", [StringComparison]::Ordinal) -and $f.EndsWith('.pak', $Ci)))
            if (-not $ok) { Refuse "$StateName field mods_off: '$f' is not $DwmapiRel or a .pak under $PaksRel/" }
        }
        if (@($modsOff | ForEach-Object { $_.ToLowerInvariant() } | Select-Object -Unique).Count -ne $modsOff.Count) { Refuse "$StateName field mods_off: a path is listed twice" }
    }
    if ($s.base -isnot [string] -or $s.base -cnotmatch $SemverRx) { Refuse "$StateName field base: not a semver string" }
    if ($s.mode -cnotin 'fresh', 'replaced', 'existing') { Refuse "$StateName field mode: '$($s.mode)' is not fresh, replaced or existing" }
    if ($null -ne $s.backup -and ($s.backup -isnot [string] -or $s.backup -cnotmatch $BackupRx)) { Refuse "$StateName field backup: '$($s.backup)' is not ue4ss-backup-<yyyy-MM-dd>[-<n>]" }
    $items = Str-Array $s.backup_items 'backup_items'
    foreach ($i in $items) { if (-not ($BackupItemNames | Where-Object { $_ -ieq $i })) { Refuse "$StateName field backup_items: '$i' is not one of $($BackupItemNames -join ', ')" } }
    if (@($items | Select-Object -Unique).Count -ne $items.Count) { Refuse "$StateName field backup_items: an item is listed twice" }
    if ($null -eq $s.backup -and $items.Count) { Refuse "$StateName field backup_items: items without a backup folder" }
    if ($s.mode -ceq 'replaced' -and $null -eq $s.backup) { Refuse "$StateName field backup: null in mode replaced" }
    if ($s.mode -ceq 'existing' -and $items.Count) { Refuse "$StateName field backup_items: items in mode existing" }
    $files = Str-Array $s.files 'files'
    foreach ($f in $files) {
        if (-not (Is-SafeRel $f) -or -not $f.StartsWith('NuclearNightmare/', [StringComparison]::Ordinal)) { Refuse "$StateName field files: '$f' is not a path under NuclearNightmare/" }
    }
    $kept = Str-Array $s.preserved 'preserved'
    foreach ($f in $kept) {
        if (-not (Is-SafeRel $f) -or -not $f.StartsWith('NuclearNightmare/', [StringComparison]::Ordinal)) { Refuse "$StateName field preserved: '$f' is not a path under NuclearNightmare/" }
    }
    if (@($kept | ForEach-Object { $_.ToLowerInvariant() } | Select-Object -Unique).Count -ne $kept.Count) { Refuse "$StateName field preserved: a path is listed twice" }
    if ($null -eq $s.backup -and $kept.Count) { Refuse "$StateName field preserved: files without a backup folder" }
    if ($s.mode -ceq 'existing' -and $null -ne $s.backup -and -not $kept.Count) { Refuse "$StateName field backup: set in mode existing without preserved files" }
    $added = Str-Array $s.mods_txt_added 'mods_txt_added'
    foreach ($a in $added) { if ($a -cnotmatch '^[A-Za-z0-9_-]+ : 1\z') { Refuse "$StateName field mods_txt_added: '$a' is not ""<Name> : 1""" } }
    if ($null -ne $s.mods_txt_sha256 -and ($s.mods_txt_sha256 -isnot [string] -or $s.mods_txt_sha256 -cnotmatch $Sha256Rx)) { Refuse "$StateName field mods_txt_sha256: not 64 lowercase hex digits or null" }
    [pscustomobject]@{ base = $s.base; mode = $s.mode; backup = $s.backup; backup_items = $items; files = $files; preserved = $kept
        mods_txt_added = $added; mods_txt_sha256 = $s.mods_txt_sha256; mods_off = $modsOff }
}
# Schema 1, or schema 2 with mods_off when $st.mods_off is not $null (mods fully off; it may be empty).
function Write-State([string] $path, $st) {
    $o = [ordered]@{
        schema = 1; base = $st.base; mode = $st.mode; backup = $st.backup
        backup_items = [string[]]@($st.backup_items); files = [string[]]@($st.files); preserved = [string[]]@($st.preserved)
        mods_txt_added = [string[]]@($st.mods_txt_added); mods_txt_sha256 = $st.mods_txt_sha256
    }
    if ($null -ne $st.mods_off) { $o.schema = 2; $o.mods_off = [string[]]@($st.mods_off) }
    $json = ConvertTo-Json -InputObject $o -Depth 5
    [IO.File]::WriteAllText($path, $json + "`r`n", (New-Object Text.UTF8Encoding($false)))
}
function Union([string[]] $a, [string[]] $b) {
    $set = New-Object Collections.Generic.HashSet[string] ([StringComparer]::OrdinalIgnoreCase)
    $out = New-Object Collections.Generic.List[string]
    foreach ($x in @($a) + @($b)) { if ($null -ne $x -and $set.Add($x)) { $out.Add($x) } }
    $arr = $out.ToArray(); [Array]::Sort($arr, [StringComparer]::Ordinal)
    , [string[]]$arr
}

# --- file system ---------------------------------------------------------------------------------------
# Deletes a file or folder; never follows links (a link is removed, not its target).
function Remove-Tree([string] $path) {
    $item = Get-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
    if (-not $item) { return }
    $isLink = ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0
    if ($item.PSIsContainer) {
        if (-not $isLink) { foreach ($c in @(Get-ChildItem -LiteralPath $path -Force)) { Remove-Tree $c.FullName } }
        $item.Attributes = [IO.FileAttributes]::Directory
        [IO.Directory]::Delete($path, $false)
    } else {
        $item.Attributes = [IO.FileAttributes]::Normal
        [IO.File]::Delete($path)
    }
}
# Empties a folder like Remove-Tree, but leaves the files directly in it whose leaf name is in $keep (case ignored);
# the folder stays when one is left. A link or a file at $path is removed as by Remove-Tree.
function Clear-Folder([string] $path, [string[]] $keep) {
    $item = Get-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
    if (-not $item) { return }
    $keep = [string[]]@($keep | Where-Object { $_ })
    if (-not $keep.Count -or -not $item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) { Remove-Tree $path; return }
    $left = 0
    foreach ($c in @(Get-ChildItem -LiteralPath $path -Force)) {
        if (-not $c.PSIsContainer -and (@($keep) -icontains $c.Name)) { $left++; continue }
        Remove-Tree $c.FullName
    }
    if (-not $left) { Remove-Tree $path }
}
# The player-data leaf names kept when the mod folder $name is emptied.
function Kept-Leaves([string] $name) {
    if ($name -ieq $MmName) { return [string[]]@($KeptLeaves + $MmKeptLeaves) }
    [string[]]$KeptLeaves
}
# The game-relative path of a recorded file F's turned-off form.
function Disabled-Rel([string] $rel) { "$rel.disabled" }
# $true for a file that has a .disabled form: a .pak, or Mods/<Name>/enabled.txt.
function Has-DisabledForm([string] $rel) {
    if ($rel.EndsWith('.pak', $Ci)) { return $true }
    $rel.StartsWith("$ModsRel/", $Ci) -and $rel.Substring($ModsRel.Length + 1) -imatch '^[^/]+/enabled\.txt\z'
}
# The recorded file F as it is on disk: F when it is a file, F.disabled (only for a file that has that form) when F
# is absent and that is a file, else $null.
function Recorded-OnDisk([string] $rel) {
    $p = Game-Path $rel
    if (Test-Path -LiteralPath $p -PathType Leaf) { return $rel }
    if ((Has-DisabledForm $rel) -and -not (Test-Path -LiteralPath $p) -and (Test-Path -LiteralPath (Game-Path (Disabled-Rel $rel)) -PathType Leaf)) { return Disabled-Rel $rel }
    $null
}
# Full paths of the files under $path (or $path itself when it is a file), never following links: a link is
# listed as one item, like a file.
function Files-Under([string] $path, $out) {
    $item = Get-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
    if (-not $item) { return }
    if (-not $item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) { $out.Add($item.FullName); return }
    foreach ($c in @(Get-ChildItem -LiteralPath $path -Force)) { Files-Under $c.FullName $out }
}
# The game-relative path ("NuclearNightmare/...") of a full path under the game folder, or $null when it is not
# a safe path under NuclearNightmare/.
function Rel-Of([string] $full) {
    $root = $script:game.TrimEnd('\') + '\'
    if (-not $full.StartsWith($root, $Ci)) { return $null }
    $rel = $full.Substring($root.Length).Replace('\', '/')
    if (-not (Is-SafeRel $rel) -or -not $rel.StartsWith('NuclearNightmare/', $Ci)) { return $null }
    'NuclearNightmare/' + $rel.Substring('NuclearNightmare/'.Length)
}
# Moves a file or link to $dst, creating its folder.
function Move-To([string] $src, [string] $dst) {
    $null = [IO.Directory]::CreateDirectory((Split-Path -LiteralPath $dst))
    Move-Item -LiteralPath $src -Destination $dst
}
# The first free <game>\<prefix>-<yyyy-MM-dd>[-<n>] name.
function Free-Name([string] $prefix) {
    $date = (Get-Date).ToString('yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture)
    $name = "$prefix-$date"
    for ($n = 2; Test-Path -LiteralPath (Join-Path $script:game $name); $n++) { $name = "$prefix-$date-$n" }
    $name
}
function Path-Set([string[]] $paths) {
    $set = New-Object Collections.Generic.HashSet[string] ([StringComparer]::OrdinalIgnoreCase)
    foreach ($x in @($paths)) { if ($null -ne $x) { $null = $set.Add($x) } }
    , $set
}
# Removes empty folders from $dir up to (not including) $stop.
function Remove-EmptyUp([string] $dir, [string] $stop) {
    while ($dir -and -not $dir.Equals($stop, $Ci) -and (Is-Under $dir $stop) -and (Test-Path -LiteralPath $dir -PathType Container)) {
        if (@(Get-ChildItem -LiteralPath $dir -Force).Count) { break }
        [IO.Directory]::Delete($dir, $false)
        $dir = Split-Path -LiteralPath $dir
    }
}

# --- checks --------------------------------------------------------------------------------------------
function Check-Game {
    if (-not $GameDir) { Refuse '-GameDir is required: the folder that holds NuclearNightmare\' }
    $script:game = Full-Path $GameDir
    if (-not (Test-Path -LiteralPath $script:game -PathType Container)) { Refuse "-GameDir is not a folder: $($script:game)" }
    $exe = Game-Path $ExeRel
    if (-not (Test-Path -LiteralPath $exe -PathType Leaf)) {
        Refuse "-GameDir has no NuclearNightmare\Binaries\Win64\NuclearNightmare-Win64-Shipping.exe (give the folder that holds NuclearNightmare\): $($script:game)"
    }
    $script:busy = $false
    # "The game is running" comes from the process list only: a process whose exe is this one.
    Refuse-IfRunning $exe
    # A locked exe without such a process is another program's handle: right after Windows or Steam starts, Steam
    # (updating or verifying) or antivirus can hold it for a while. Wait for it rather than call it the game.
    if (-not (Exe-Locked $exe)) { return }
    $wait = Busy-WaitSeconds
    $step = [Math]::Min(3, $wait)
    Report "the game's exe is in use by another program, not the game (likely Steam updating or verifying it, or antivirus scanning it); waiting up to $wait s"
    $deadline = [DateTime]::UtcNow.AddSeconds($wait)
    while ($step -gt 0 -and [DateTime]::UtcNow -lt $deadline) {
        Start-Sleep -Seconds $step
        Refuse-IfRunning $exe
        if (-not (Exe-Locked $exe)) { Report "the game's exe is free again; going on"; return }
    }
    $script:busy = $true
    Refuse "the game's files in $($script:game) are in use by another program, not by the game (likely Steam updating or verifying the game, or antivirus scanning it); wait until Steam has finished, then try again"
}
# Every process named like the game's exe, with its full path ($null when Windows won't tell, e.g. an elevated one).
function Game-Processes {
    $list = @()
    foreach ($p in @(Get-Process -Name 'NuclearNightmare-Win64-Shipping' -ErrorAction SilentlyContinue)) {
        $path = $null
        try { $path = $p.Path } catch { }
        if (-not $path) { try { $path = (Get-CimInstance Win32_Process -Filter "ProcessId=$($p.Id)" -ErrorAction Stop).ExecutablePath } catch { } }
        $list += New-Object PSObject -Property @{ Id = $p.Id; Path = $path }
    }
    $list # each process on the pipeline: none when the game isn't running
}
# Refuses when the game runs from $exe (case-insensitive full-path compare). When the exe is also locked, a game
# process whose path can't be read or is spelled differently (8.3 names, links) counts too: that is a game running.
function Refuse-IfRunning([string] $exe) {
    $procs = @(Game-Processes)
    foreach ($p in $procs) {
        $same = $false
        if ($p.Path) { try { $same = ([IO.Path]::GetFullPath($p.Path)).Equals($exe, $Ci) } catch { } }
        if ($same) { Refuse "the game is running from $($script:game) (process $($p.Id)); close it first" }
    }
    if ($procs.Count -and (Exe-Locked $exe)) {
        Refuse "Nuclear Nightmare is running (process $($procs[0].Id)) and the game's exe in $($script:game) is in use; close the game first"
    }
}
# $true when the exe can't be opened for writing because another handle holds it (sharing or lock violation).
function Exe-Locked([string] $exe) {
    try { $f = [IO.File]::Open($exe, [IO.FileMode]::Open, [IO.FileAccess]::Write, [IO.FileShare]'ReadWrite, Delete'); $f.Dispose(); return $false }
    catch {
        $e = $_.Exception; while ($e.InnerException) { $e = $e.InnerException }
        $c = $e.HResult -band 0xFFFF
        return ($c -eq 32 -or $c -eq 33)
    }
}
# How long to wait for a locked exe: 30 s; NN_INSTALLER_TEST_BUSY_WAIT (0-30, for tests only) shortens it.
function Busy-WaitSeconds {
    $t = "$env:NN_INSTALLER_TEST_BUSY_WAIT"
    if ($t -match '^[0-9]{1,2}\z' -and [int]$t -le 30) { return [int]$t }
    30
}

# The default pack. Install-NNMods.exe runs a temp copy of this script (NN_INSTALLER_SCRIPT names it) and writes the
# base pack it carries next to it (NN_INSTALLER_PACK): then that zip, never the exe's folder. Else this script's folder.
function Default-Pack {
    if ($env:NN_INSTALLER_SCRIPT -and $env:NN_INSTALLER_SCRIPT -eq $PSCommandPath) {
        if (-not $env:NN_INSTALLER_PACK) { Refuse 'Install-NNMods.exe named no base pack (NN_INSTALLER_PACK); pass -Pack' }
        return Full-Path $env:NN_INSTALLER_PACK
    }
    Full-Path $PSScriptRoot
}

function Load-Pack {
    $p = if ($Pack) { Full-Path $Pack } else { Default-Pack }
    $files = New-Object Collections.Specialized.OrderedDictionary ([StringComparer]::OrdinalIgnoreCase)
    if (Test-Path -LiteralPath $p -PathType Container) {
        if ((Is-Under $p $script:game) -or (Is-Under $script:game $p)) { Refuse "the pack folder and the game folder are the same or one is inside the other: $p, $($script:game)" }
        $root = Join-Path $p 'NuclearNightmare'
        if (-not (Test-Path -LiteralPath $root -PathType Container)) { Refuse "the pack has no NuclearNightmare\ folder: $p" }
        foreach ($f in @(Get-ChildItem -LiteralPath $root -Recurse -File -Force)) {
            $files['NuclearNightmare/' + $f.FullName.Substring($root.Length + 1).Replace('\', '/')] = [IO.File]::ReadAllBytes($f.FullName)
        }
        $readmePath = Join-Path $p 'README.txt'
        $readme = if (Test-Path -LiteralPath $readmePath -PathType Leaf) { [IO.File]::ReadAllBytes($readmePath) } else { $null }
    } elseif (Test-Path -LiteralPath $p -PathType Leaf) {
        if ((Split-Path -Leaf $p) -cnotmatch $PackZipRx) { Refuse "-Pack is neither a folder nor a base-<version>.zip: $p" }
        $all = Read-Zip $p 'the pack zip'
        foreach ($k in @($all.Keys)) { if ($k.StartsWith('NuclearNightmare/', [StringComparison]::Ordinal)) { $files[$k] = $all[$k] } }
        $readme = $all['README.txt']
    } else { Refuse "-Pack not found: $p" }
    foreach ($k in @($files.Keys)) {
        if (-not ($k -ieq "$Win64Rel/dwmapi.dll" -or $k.StartsWith("$Win64Rel/ue4ss/", $Ci) -or $k -ieq $NucleusPakRel)) {
            Refuse "the pack holds $k; a base pack only holds $Win64Rel/dwmapi.dll, $Win64Rel/ue4ss/ and $NucleusPakRel"
        }
    }

    $dw = $files["$Win64Rel/dwmapi.dll"]
    if ($null -eq $dw) { Refuse "the pack has no $Win64Rel/dwmapi.dll" }
    if ((Sha-Bytes $dw) -cne $PinnedDwmapi) { Refuse "the pack's $Win64Rel/dwmapi.dll (SHA-256 $(Sha-Bytes $dw)) is not the pinned UE4SS $PinnedUe4ss proxy" }
    $ue = $files["$Win64Rel/ue4ss/UE4SS.dll"]
    if ($null -eq $ue) { Refuse "the pack has no $Win64Rel/ue4ss/UE4SS.dll" }
    if ((Sha-Bytes $ue) -cne $PinnedUe4ssDll) { Refuse "the pack's $Win64Rel/ue4ss/UE4SS.dll (SHA-256 $(Sha-Bytes $ue)) is not the pinned UE4SS $PinnedUe4ss" }
    foreach ($need in $ModsTxtRel, "$NucleusRel/mod.json", $NucleusPakRel, "$MmRel/mod.json", "$MmRel/Scripts/main.lua") { if (-not $files.Contains($need)) { Refuse "the pack has no $need" } }
    $nm = $null
    try { $nm = (Utf8-Text $files["$NucleusRel/mod.json"] 'the pack''s Nucleus mod.json') | ConvertFrom-Json } catch { }
    if ($nm -isnot [Management.Automation.PSCustomObject]) { Refuse "the pack's $NucleusRel/mod.json is not a JSON object" }
    if ((ConvertTo-ModId $nm.id).Id -cne $CoreId) { Refuse "the pack's Nucleus mod.json id is not $CoreId" }
    if ($nm.version -isnot [string] -or $nm.version -cnotmatch $SemverRx) { Refuse "the pack's Nucleus mod.json version '$($nm.version)' is not semver" }
    $mj = $null
    try { $mj = (Utf8-Text $files["$MmRel/mod.json"] 'the pack''s Mod Manager mod.json') | ConvertFrom-Json } catch { }
    if ($mj -isnot [Management.Automation.PSCustomObject]) { Refuse "the pack's $MmRel/mod.json is not a JSON object" }
    if ((ConvertTo-ModId $mj.id).Id -cne $MmId) { Refuse "the pack's Mod Manager mod.json id is not $MmId" }
    if ($mj.version -isnot [string] -or $mj.version -cnotmatch $SemverRx) { Refuse "the pack's Mod Manager mod.json version '$($mj.version)' is not semver" }
    $base = $null
    if ($null -ne $readme) {
        $first = ((Utf8-Text $readme 'the pack''s README.txt') -split "`r?`n")[0]
        if ($first -cmatch '^Nuclear Nightmare base pack (\S+)\s*\z') { $v = $Matches[1]; if ($v -cmatch $SemverRx) { $base = $v } }
    }
    if (-not $base) { Refuse "the pack's README.txt does not name its version (first line ""Nuclear Nightmare base pack <version>""): $p" }
    @{ Path = $p; Files = $files; Nucleus = $nm.version; Mm = $mj.version; Base = $base }
}

# A mod.json's identity for the different-id check: @{ Id = <normalized id or $null>; Label = <displayName, else
# name, else the folder name>; Why = <why Id is $null> }. Bytes over $MaxModJson, not UTF-8, not a JSON object or
# an id that doesn't normalize give Id $null (shown as "unknown id"). Never throws.
function ModJson-Identity($bytes, [string] $folder) {
    $r = @{ Id = $null; Label = $folder; Why = $null; Scope = $null; HasMap = $false; MapErrors = @(); MapCredits = $null; ModName = $null }
    if ($bytes -isnot [byte[]]) { $r.Why = 'unreadable'; return $r }
    if ($bytes.Length -gt $MaxModJson) { $r.Why = "over $MaxModJson bytes"; return $r }
    $o = $null
    try {
        $t = (New-Object Text.UTF8Encoding($false, $true)).GetString($bytes)
        if ($t.Length -gt 0 -and $t[0] -eq [char]0xFEFF) { $t = $t.Substring(1) }
        $o = $t | ConvertFrom-Json
    } catch { $r.Why = 'not JSON'; return $r }
    if ($o -isnot [Management.Automation.PSCustomObject]) { $r.Why = 'not a JSON object'; return $r }
    $props = @($o.PSObject.Properties.Name)
    if ($props -ccontains 'displayName' -and $null -eq (Test-ModDisplayName $o.displayName)) { $r.Label = $o.displayName }
    elseif ($props -ccontains 'name' -and $o.name -is [string] -and $o.name -cmatch $NameRx) { $r.Label = $o.name }
    if ($props -ccontains 'scope') { $r.Scope = $o.scope }
    if ($props -ccontains 'map') {
        $r.HasMap = $true
        if ($props -ccontains 'name') { $r.ModName = $o.name }
        $r.MapErrors = @(Test-ModMap $o)
        if (-not $r.MapErrors.Count) { $r.MapCredits = $o.map.credits }
    }
    $idv = if ($props -ccontains 'id') { $o.id } else { $null }
    $n = ConvertTo-ModId $idv
    $r.Id = $n.Id; $r.Why = $n.Error
    $r
}
# The identity of the game's Mods/<Name>/mod.json (at most $MaxModJson bytes are read), or $null when there is none.
function Game-ModIdentity([string] $name) {
    $p = Game-Path "$ModsRel/$name/mod.json"
    $it = Get-Item -LiteralPath $p -Force -ErrorAction SilentlyContinue
    if (-not $it) { return $null }
    if ($it.PSIsContainer) { return ModJson-Identity $null $name }
    if ($it.Length -gt $MaxModJson) { return ModJson-Identity (New-Object byte[] ($MaxModJson + 1)) $name }
    $b = $null
    try { $b = [IO.File]::ReadAllBytes($p) } catch { $b = $null }
    ModJson-Identity $b $name
}
# The version in the game's <rel>/mod.json (a base-owned folder: Nucleus or the Mod Manager): $null when the folder
# is absent, 'unknown' when it has no readable semver version.
function Installed-Version([string] $rel) {
    $j = Game-Path "$rel/mod.json"
    if (Test-Path -LiteralPath $j -PathType Leaf) {
        try { $o = [IO.File]::ReadAllText($j) | ConvertFrom-Json; if ($o.version -is [string] -and $o.version -cmatch $SemverRx) { return $o.version } } catch { }
        return 'unknown'
    }
    if (Test-Path -LiteralPath (Game-Path $rel)) { return 'unknown' }
    $null
}
function Identity-Text($ident) {
    $id = if ($ident.Id) { $ident.Id } else { 'unknown id' }
    "$($ident.Label) ($id)"
}

# The Mod Manager's state, read only: Mods/ModManager/state.json, or state.json.mm-bak when the first is missing.
# Returns @{ Off = <set of folder names, case ignored>; Rel = <the file read or $null>; Why = <why it isn't used or
# $null> }. Missing: an empty set, no Why. Unusable (over $MaxMmState bytes, not UTF-8, not JSON, not an object,
# version not 1, off not an array): an empty set and Why. Entries other than folder-name strings are ignored. Never throws.
function Read-MmState {
    $r = @{ Off = (Path-Set @()); Rel = $null; Why = $null }
    try {
        foreach ($rel in $MmStateRel, "$MmStateRel.mm-bak") {
            if (Test-Path -LiteralPath (Game-Path $rel) -PathType Leaf) { $r.Rel = $rel; break }
        }
        if (-not $r.Rel) { return $r }
        $fi = New-Object IO.FileInfo (Game-Path $r.Rel)
        if ($fi.Length -gt $MaxMmState) { $r.Why = "over $MaxMmState bytes"; return $r }
        $bytes = [IO.File]::ReadAllBytes($fi.FullName)
        if ($bytes.Length -gt $MaxMmState) { $r.Why = "over $MaxMmState bytes"; return $r }
        try { $t = (New-Object Text.UTF8Encoding($false, $true)).GetString($bytes) } catch { $r.Why = 'not UTF-8'; return $r }
        if ($t.Length -gt 0 -and $t[0] -eq [char]0xFEFF) { $t = $t.Substring(1) }
        $o = $null
        try { $o = $t | ConvertFrom-Json } catch { $r.Why = 'not JSON'; return $r }
        # The text check too: pwsh 7 turns a one-element top-level array into its element.
        if ($o -isnot [Management.Automation.PSCustomObject] -or -not $t.TrimStart().StartsWith('{')) { $r.Why = 'not a JSON object'; return $r }
        $props = @($o.PSObject.Properties.Name)
        $v = if ($props -ccontains 'version') { $o.version } else { $null }
        if (-not (($v -is [int] -or $v -is [long]) -and $v -eq 1)) { $r.Why = 'version is not 1'; return $r }
        $off = $null
        if ($props -ccontains 'off') { $off = $o.off } # not through an if expression, which would unroll the array
        if ($off -isnot [array]) { $r.Why = 'off is not an array'; return $r }
        foreach ($x in $off) { if ($x -is [string] -and $x -cmatch $MmFolderRx) { $null = $r.Off.Add($x) } }
    } catch {
        $r.Off = Path-Set @(); $r.Why = 'could not be read'
    }
    $r
}

# Each -Mod zip: only Mods/<Name>/ (one Name), LogicMods/<X>.pak and <X>_P.pak entries.
function Load-Mods {
    $paths = New-Object Collections.Generic.List[string]
    foreach ($m in @($Mod)) {
        if (-not $m) { continue }
        if (Test-Path -LiteralPath $m -PathType Leaf) { $paths.Add($m) } else { foreach ($x in $m.Split(',')) { if ($x.Trim()) { $paths.Add($x.Trim()) } } }
    }
    $mods = New-Object Collections.Generic.List[object]
    $names = New-Object Collections.Generic.HashSet[string] ([StringComparer]::OrdinalIgnoreCase)
    $owner = @{}
    foreach ($mp in $paths) {
        $full = Full-Path $mp
        if (-not (Test-Path -LiteralPath $full -PathType Leaf)) { Refuse "-Mod not found: $full" }
        $leafName = Split-Path -Leaf $full
        $what = "-Mod $leafName"
        $z = Read-Zip $full $what
        if (-not $z.Count) { Refuse "$what holds no files" }
        $name = $null; $hasJson = $false
        foreach ($k in @($z.Keys)) {
            $leaf = $k.Substring($k.LastIndexOf('/') + 1)
            if ($leaf -ieq 'UE4SS.dll' -or $leaf -ieq 'dwmapi.dll') { Refuse "$what holds $k; a mod zip never holds UE4SS" }
            if ($k.StartsWith("$ModsRel/", $Ci)) {
                $segs = $k.Substring($ModsRel.Length + 1).Split('/')
                if ($segs.Count -lt 2) { Refuse "$what holds $k directly in ue4ss/Mods/; only files in a Mods/<Name>/ folder" }
                $n = $segs[0]
                if ($n -cnotmatch $NameRx) { Refuse "$what has a mod folder name '$n' that is not letters, digits, _ or -" }
                if ($n -ieq 'Nucleus') { Refuse "$what holds $k; Nucleus comes only with the base pack" }
                if ($name -and $name -cne $n) { Refuse "$what has more than one mod folder: $name, $n" }
                $name = $n
                if ($segs.Count -eq 2 -and $segs[1] -ieq 'mod.json') { $hasJson = $true }
                if ($segs.Count -eq 2 -and (@(Kept-Leaves $n) -icontains $segs[1])) { Refuse "$what holds $k; a mod zip never holds the player's settings or state" }
            } elseif ($k -match '^NuclearNightmare/Content/Paks/LogicMods/[^/]+\.pak\z') {
                if ($leaf -ieq 'Nucleus.pak') { Refuse "$what holds $k; Nucleus comes only with the base pack" }
            } elseif ($k -match '^NuclearNightmare/Content/Paks/[^/]+_P\.pak\z') {
            } else {
                Refuse "$what holds $k, which is not under $ModsRel/<Name>/, $LogicModsRel/<Name>.pak or NuclearNightmare/Content/Paks/<Name>_P.pak"
            }
            if ($owner.ContainsKey($k.ToLowerInvariant())) { Refuse "$what and $($owner[$k.ToLowerInvariant()]) both hold $k" }
            $owner[$k.ToLowerInvariant()] = $leafName
        }
        # The Mod Manager comes with the base pack (after the entry checks, so a zip holding its state is refused as such).
        if ($name -ieq $MmName) { Refuse "$what holds $ModsRel/$name/; ModManager comes with the base pack" }
        if ($name -and -not $hasJson) { Refuse "$what has no $ModsRel/$name/mod.json" }
        if ($name -and -not $names.Add($name)) { Refuse "two -Mod zips hold the mod folder $name" }
        $ident = $null
        if ($name) {
            $ident = ModJson-Identity $z["$ModsRel/$name/mod.json"] $name
            if (-not $ident.Id) { Refuse "$what`: its $ModsRel/$name/mod.json has no valid id ($($ident.Why))" }
            $sc = Test-ModScope $ident.Scope
            if ($sc) { Refuse "$what`: its $ModsRel/$name/mod.json field $sc" }
            # A map package (mod.json "map" block): mod.json, its credits and <Name>_P.pak, no Lua, no LogicMods pak. The
            # block's text is untrusted; it is only checked here and never used as a path.
            if ($ident.HasMap) {
                if ($ident.MapErrors.Count) { Refuse "$what`: its $($ident.MapErrors[0])" }
                if ($ident.ModName -isnot [string] -or $ident.ModName -cne $name) { Refuse "$what is a map but its mod.json name '$($ident.ModName)' is not its folder name '$name'" }
                foreach ($k in @($z.Keys)) {
                    if ($k -like '*.lua' -or $k -like '*/LogicMods/*') { Refuse "$what is a map (mod.json has a map block) but holds $k; a map package has no Lua and no LogicMods pak" }
                    if ($k -cne "$ModsRel/$name/mod.json" -and $k -cne "$ModsRel/$name/$($ident.MapCredits)" -and $k -cne "NuclearNightmare/Content/Paks/${name}_P.pak") {
                        Refuse "$what is a map but holds $k; a map package holds only $ModsRel/$name/mod.json, its credits file and NuclearNightmare/Content/Paks/${name}_P.pak"
                    }
                }
                if (-not $z.Contains("$ModsRel/$name/$($ident.MapCredits)")) { Refuse "$what is a map but lacks its credits file $ModsRel/$name/$($ident.MapCredits)" }
                if (-not $z.Contains("NuclearNightmare/Content/Paks/${name}_P.pak")) { Refuse "$what is a map but lacks NuclearNightmare/Content/Paks/${name}_P.pak" }
                $creditsLen = $z["$ModsRel/$name/$($ident.MapCredits)"].Length
                if ($creditsLen -lt 1 -or $creditsLen -gt $ModMapCreditsMaxBytes) { Refuse "$what is a map but its credits file must be 1 to $ModMapCreditsMaxBytes bytes (has $creditsLen)" }
            }
        }
        $mods.Add(@{ Zip = $leafName; Name = $name; Files = $z; Ident = $ident })
    }
    # A renamed mod given under both its old and its new id: one would overwrite the other's migration.
    foreach ($m in $mods) {
        if (-not $m.Ident -or -not $Renames.ContainsKey($m.Ident.Id)) { continue }
        foreach ($o in $mods) {
            if ($o.Ident -and $o.Ident.Id -ceq $Renames[$m.Ident.Id].Id) {
                Refuse "-Mod $($o.Zip) ($($o.Ident.Id)) and -Mod $($m.Zip) ($($m.Ident.Id)) are the same mod under its old and new name; give only $($m.Zip)"
            }
        }
    }
    , $mods
}

# Classifies W = NuclearNightmare\Binaries\Win64\ as fresh, existing or conflict (returns conflict lines).
function Check-Ue4ss {
    $W = Game-Path $Win64Rel
    $c = New-Object Collections.Generic.List[string]
    $dw = Join-Path $W 'dwmapi.dll'; $ueDir = Join-Path $W 'ue4ss'; $ueDll = Join-Path $ueDir 'UE4SS.dll'
    $pinned = $false
    if (Test-Path -LiteralPath $dw -PathType Leaf) {
        $h = Sha-File $dw
        if ($h -cne $PinnedDwmapi) { $c.Add("conflict: $Win64Rel/dwmapi.dll sha256 $h $(File-Version $dw): a dwmapi.dll that is not the pinned UE4SS $PinnedUe4ss proxy (another UE4SS build or another mod loader)") }
    } elseif (Test-Path -LiteralPath $dw) { $c.Add("conflict: $Win64Rel/dwmapi.dll sha256 none version unknown: a folder where UE4SS's dwmapi.dll goes") }
    if (Test-Path -LiteralPath $ueDir -PathType Container) {
        if (Test-Path -LiteralPath $ueDll -PathType Leaf) {
            $h = Sha-File $ueDll
            if ($h -cne $PinnedUe4ssDll) { $c.Add("conflict: $Win64Rel/ue4ss/UE4SS.dll sha256 $h $(File-Version $ueDll): another UE4SS build, not the pinned $PinnedUe4ss") } else { $pinned = $true }
        } else { $c.Add("conflict: $Win64Rel/ue4ss/ sha256 none version unknown: a ue4ss folder without UE4SS.dll") }
    } elseif (Test-Path -LiteralPath $ueDir) {
        $c.Add("conflict: $Win64Rel/ue4ss sha256 $(Sha-File $ueDir) version unknown: a file where UE4SS's ue4ss folder goes")
    }
    foreach ($o in 'UE4SS.dll', 'UE4SS-settings.ini') {
        $op = Join-Path $W $o
        if (Test-Path -LiteralPath $op -PathType Leaf) { $c.Add("conflict: $Win64Rel/$o sha256 $(Sha-File $op) $(File-Version $op): UE4SS files directly in Win64 (an older UE4SS layout)") }
        elseif (Test-Path -LiteralPath $op) { $c.Add("conflict: $Win64Rel/$o sha256 none version unknown: UE4SS files directly in Win64 (an older UE4SS layout)") }
    }
    $mode = if ($c.Count) { 'replaced' } elseif ($pinned) { 'existing' } else { 'fresh' }
    # Switched off: the pinned UE4SS is there but nothing loads it (no dwmapi.dll, e.g. renamed to dwmapi.dll.off).
    $off = $mode -ceq 'existing' -and -not (Test-Path -LiteralPath $dw)
    @{ Mode = $mode; Conflicts = $c; SwitchedOff = $off }
}

# Asks a y/N question: one stdin line when stdin is redirected, else a prompt. -Yes answers it unless -NoYes.
# UI mode: an "NN:ASK <Ui>" line (the window's Yes/No dialog), answered by one stdin line.
function Ask-Accept([string] $question, [switch] $NoYes, [string] $Ui) {
    if ($Yes -and -not $NoYes) { Report 'answer: yes (-Yes)'; return $true }
    $answer = $null
    try {
        if ($UiMode) { $answer = Ui-Ask 'ASK' $Ui }
        elseif ([Console]::IsInputRedirected) { $answer = [Console]::In.ReadLine() }
        else { $answer = Read-Host $question }
    } catch { $answer = $null }
    $a = "$answer".Trim()
    if ($a -ieq 'y' -or $a -ieq 'yes') { Report "answer: $a"; return $true }
    $false
}

# --- install -------------------------------------------------------------------------------------------
function Install {
    $on = Ue4ssOn-Answer
    Check-Game
    $pk = Load-Pack
    $mods = Load-Mods
    $statePath = Join-Path $script:game $StateName
    $prior = $null
    if (Test-Path -LiteralPath $statePath) { $prior = Read-State $statePath }
    if ($prior -and $null -ne $prior.mods_off) { Refuse "mods are turned fully off in $($script:game); turn them back on (-ModsOn) or uninstall (-Uninstall)" }
    $chk = Check-Ue4ss
    $mode = $chk.Mode
    $W = Game-Path $Win64Rel
    Report "game: $($script:game)"
    Report "pack: base $($pk.Base) (Nucleus $($pk.Nucleus), Mod Manager $($pk.Mm)) from $($pk.Path)"

    $backup = $null; $items = @(); $oldModsTxt = $null
    if ($mode -ceq 'replaced') {
        if ($prior -and $prior.backup) { Refuse "an earlier install's backup $($prior.backup) is still recorded in $StateName; run -Uninstall first" }
        foreach ($l in $chk.Conflicts) { Report $l }
        $backup = Free-Name 'ue4ss-backup'
        $items = @(foreach ($n in $BackupItemNames) {
                $it = Get-Item -LiteralPath (Join-Path $W $n) -Force -ErrorAction SilentlyContinue
                if ($it) { $it.Name }
            })
        if ($items -contains 'ue4ss' -and (Test-Path -LiteralPath (Join-Path $W 'ue4ss\Mods\mods.txt') -PathType Leaf)) { $oldModsTxt = "$backup\ue4ss\Mods\mods.txt" }
        elseif ($items -contains 'Mods' -and (Test-Path -LiteralPath (Join-Path $W 'Mods\mods.txt') -PathType Leaf)) { $oldModsTxt = "$backup\Mods\mods.txt" }
        Report "why: the catalog's C++ mods (Nucleus first) are built against UE4SS $PinnedUe4ss and need exactly that build"
        Report "offer: move $(($items | ForEach-Object { "Win64\$_" }) -join ', ') into $(Join-Path $script:game $backup)\ (put back by -Uninstall), then install the pinned UE4SS"
        if (-not (Ask-Accept 'Back up and replace? [y/N]' -Ui "Another UE4SS or mod loader is in the game folder (see the log). Move it into $backup next to NuclearNightmare and install the pinned UE4SS? Uninstalling puts it back.")) { Decline }
    }
    $turnOn = $true
    if ($chk.SwitchedOff) {
        Report 'ue4ss: the pinned UE4SS is installed but switched off (no Win64\dwmapi.dll)'
        if ($null -ne $on) { $turnOn = $on; Report "answer: $(if ($on) { 'yes' } else { 'no' }) (-Ue4ssOn $Ue4ssOn)" }
        else { $turnOn = Ask-Accept 'Turn UE4SS back on? [y/N]' -NoYes -Ui 'UE4SS is installed but switched off (no dwmapi.dll). Turn it back on? With No, the game starts without mods.' }
    }

    # The installed Nucleus and Mod Manager (existing mode): $null (none), 'unknown' or its version.
    $have = $null; $haveMm = $null
    if ($mode -ceq 'existing') { $have = Installed-Version $NucleusRel; $haveMm = Installed-Version $MmRel }
    # Base-owned folders this run updates (absent, older or unknown): Nucleus and the Mod Manager.
    $updNuc = $null -ne $have -and ($have -ceq 'unknown' -or (Compare-Semver $have $pk.Nucleus) -lt 0)
    $updMm = $null -ne $haveMm -and ($haveMm -ceq 'unknown' -or (Compare-Semver $haveMm $pk.Mm) -lt 0)
    # A Mod Manager an earlier run installed from a -Mod zip (its mod.json recorded) is taken over: no id question.
    $mmTaken = $prior -and (@($prior.files) -icontains "$MmRel/mod.json")

    # Different id (mod-ids.md, "Collisions"): a Mods\<Name>\ this run replaces whose mod.json names another id
    # (compared through ConvertTo-ModId; unreadable, over 64 KiB or not normalizable counts as another id). Only in
    # existing mode: a fresh install has no ue4ss\ and a replaced one moves all of it into the backup.
    # Folders whose different-id replacement was accepted: their player data moves into the backup like every other file.
    $accepted = Path-Set @()
    if ($mode -ceq 'existing') {
        $clash = New-Object Collections.Generic.List[string]
        $clashNames = New-Object Collections.Generic.List[string]
        $checks = New-Object Collections.Generic.List[object]
        if ($updNuc) { $checks.Add(@{ Name = 'Nucleus'; What = 'the base pack'; Ident = @{ Id = $CoreId; Label = 'Nucleus' } }) }
        if ($updMm -and -not $mmTaken) { $checks.Add(@{ Name = $MmName; What = 'the base pack'; Ident = @{ Id = $MmId; Label = $MmName } }) }
        foreach ($m in $mods) { if ($m.Name) { $checks.Add(@{ Name = $m.Name; What = "-Mod $($m.Zip)"; Ident = $m.Ident }) } }
        foreach ($c in $checks) {
            $old = Game-ModIdentity $c.Name
            if ($null -eq $old -or ($old.Id -and $old.Id -ceq $c.Ident.Id)) { continue }
            $clash.Add("id-conflict: $(Win "$ModsRel/$($c.Name)")\ holds $(Identity-Text $old), not $(Identity-Text $c.Ident) from $($c.What)")
            $clashNames.Add($c.Name)
        }
        if ($clash.Count) {
            foreach ($l in $clash) { Report $l }
            $which = if ($clash.Count -eq 1) { 'that folder' } else { 'those folders' }
            Report "offer: replace $which; the files there that this installer didn't write move into the backup folder (put back by -Uninstall)"
            if (-not (Ask-Accept 'Replace the other mod? [y/N]' -Ui "A mod folder holds a different mod (see the id-conflict lines in the log). Replace it? Its files move into the backup folder; uninstalling puts them back.")) { Refuse 'a mod folder holds a different mod (see id-conflict); nothing was changed' }
            foreach ($n in $clashNames) { $null = $accepted.Add($n) }
        }
    }
    # Renamed mods ($Renames): a -Mod whose id is a new id, while Mods\<old Name>\mod.json holds the old id, migrates
    # that folder. Its player data moves into the backup like an accepted different-id folder's, after the kept
    # leaves are carried into the new folder (below). Another mod's folder under the old name stays untouched.
    $migrate = New-Object Collections.Generic.List[object]
    if ($mode -ceq 'existing') {
        foreach ($m in $mods) {
            if (-not $m.Name -or -not $Renames.ContainsKey($m.Ident.Id)) { continue }
            $was = $Renames[$m.Ident.Id]
            if ($was.Name -ieq $m.Name) { continue }
            $old = Game-ModIdentity $was.Name
            if ($null -eq $old -or $old.Id -cne $was.Id) { continue }
            $migrate.Add(@{ Old = $was.Name; New = $m.Name })
            $null = $accepted.Add($was.Name)
        }
    }

    # Plan every write in memory first.
    $writes = New-Object Collections.Specialized.OrderedDictionary ([StringComparer]::OrdinalIgnoreCase)
    $clear = New-Object Collections.Generic.List[string]
    $notes = New-Object Collections.Generic.List[string]
    $nucleusFiles = @($pk.Files.Keys | Where-Object { $_.StartsWith("$NucleusRel/", $Ci) -or $_ -ieq $NucleusPakRel })
    $mmFiles = @($pk.Files.Keys | Where-Object { $_.StartsWith("$MmRel/", $Ci) })
    if ($mode -cne 'existing') {
        foreach ($k in @($pk.Files.Keys)) { $writes[$k] = $pk.Files[$k] }
        $notes.Add("nucleus: installed $($pk.Nucleus)")
        $notes.Add("modmanager: installed $($pk.Mm)")
    } else {
        $missing = 0
        foreach ($k in @($pk.Files.Keys)) {
            if ($nucleusFiles -contains $k -or $mmFiles -contains $k -or -not $k.StartsWith("$Win64Rel/", $Ci)) { continue }
            if (-not $turnOn -and $k -ieq "$Win64Rel/dwmapi.dll") { continue }
            if (-not (Test-Path -LiteralPath (Game-Path $k))) { $writes[$k] = $pk.Files[$k]; $missing++ }
        }
        $notes.Add("ue4ss: kept the installed pinned UE4SS $PinnedUe4ss (settings, stock mods and mods.txt kept; $(Count-Of $missing 'missing file') added)")
        if ($chk.SwitchedOff) {
            if ($turnOn) { $notes.Add('ue4ss: turned back on (wrote the pack''s Win64\dwmapi.dll)') }
            else { $notes.Add('ue4ss: left off; the game starts without mods until Win64\dwmapi.dll is back') }
        }
        # The Nucleus rule, for Nucleus and the Mod Manager: install when absent, update when older or unknown (the
        # folder emptied first, its player data kept), keep when the same or newer.
        foreach ($b in @(@{ Label = 'nucleus'; Rel = $NucleusRel; Have = $have; Upd = $updNuc; Want = $pk.Nucleus; Files = $nucleusFiles },
                @{ Label = 'modmanager'; Rel = $MmRel; Have = $haveMm; Upd = $updMm; Want = $pk.Mm; Files = $mmFiles })) {
            if ($null -eq $b.Have) {
                foreach ($k in $b.Files) { $writes[$k] = $pk.Files[$k] }
                $notes.Add("$($b.Label): installed $($b.Want)")
            } elseif ($b.Upd) {
                $clear.Add($b.Rel)
                foreach ($k in $b.Files) { $writes[$k] = $pk.Files[$k] }
                $notes.Add("$($b.Label): updated $($b.Have) -> $($b.Want)")
            } else {
                $notes.Add("$($b.Label): kept $($b.Have) (the pack has $($b.Want))")
            }
        }
    }
    # mods.txt as it is before this run's edit (a -Mod zip never holds mods.txt).
    $modsPath = Game-Path $ModsTxtRel
    $modsBefore = if ($writes.Contains($ModsTxtRel)) { $writes[$ModsTxtRel] } elseif (Test-Path -LiteralPath $modsPath -PathType Leaf) { [IO.File]::ReadAllBytes($modsPath) } else { $pk.Files[$ModsTxtRel] }
    # Stays off: a -Mod folder (never Nucleus or the Mod Manager) the Mod Manager's state lists in off (case ignored)
    # whose mods.txt lines, at least one, are all off.
    $stayOff = Path-Set @()
    if (@($mods | Where-Object { $_.Name }).Count) {
        $mm = Read-MmState
        if ($mm.Why) { Report "mod-manager: $(Win $mm.Rel) not used ($($mm.Why)); mods it turned off are turned on" }
        elseif ($mm.Off.Count) {
            $mtx = Split-ModsTxt $modsBefore
            foreach ($m in $mods) {
                $n = $m.Name
                if (-not $n -or $n -ieq $MmName -or $n -ieq 'Nucleus') { continue }
                # A renamed mod's old name is an alias (the Mod Manager's state keeps the name it saw), while this
                # run migrates the old folder or no folder of that name is left; never for another mod's folder.
                $alias = New-Object Collections.Generic.HashSet[string] ([StringComparer]::OrdinalIgnoreCase)
                $null = $alias.Add($n)
                if ($Renames.ContainsKey($m.Ident.Id)) {
                    $oldName = $Renames[$m.Ident.Id].Name
                    if (@($migrate | Where-Object { $_.New -ieq $n }).Count -or -not (Test-Path -LiteralPath (Game-Path "$ModsRel/$oldName"))) { $null = $alias.Add($oldName) }
                }
                if (-not @($alias | Where-Object { $mm.Off.Contains($_) }).Count) { continue }
                $lines = @($mtx.Lines | Where-Object { $ln = Line-Name $_; $null -ne $ln -and $alias.Contains($ln) })
                if ($lines.Count -and -not @($lines | Where-Object { Line-On $_ }).Count) { $null = $stayOff.Add($n) }
            }
        }
    }
    # $dest: a -Mod file written to its .disabled form (a pak or Mods/<Name>/enabled.txt that is absent while its
    # .disabled form exists, or the enabled.txt of a mod that stays off); it is still recorded under its own path.
    $dest = New-Object Collections.Specialized.OrderedDictionary ([StringComparer]::OrdinalIgnoreCase)
    $names = New-Object Collections.Generic.List[string]
    foreach ($m in $mods) {
        if ($m.Name) { $clear.Add("$ModsRel/$($m.Name)"); $names.Add($m.Name) }
        foreach ($k in @($m.Files.Keys)) { $writes[$k] = $m.Files[$k] }
        $label = if ($m.Name) { $m.Name } else { 'paks only' }
        $notes.Add("mod: $($m.Zip) ($label, $(Count-Of $m.Files.Count 'file'))")
        $isOff = $m.Name -and $stayOff.Contains($m.Name)
        if ($isOff) { $notes.Add("mod: $($m.Name) stays off (turned off in the Mod Manager)") }
        foreach ($k in @($m.Files.Keys)) {
            $isEnabled = $m.Name -and $k -ieq "$ModsRel/$($m.Name)/enabled.txt"
            if (-not ($isEnabled -or $k.EndsWith('.pak', $Ci))) { continue }
            $dk = Disabled-Rel $k
            if (($isEnabled -and $isOff) -or (-not (Test-Path -LiteralPath (Game-Path $k)) -and (Test-Path -LiteralPath (Game-Path $dk)))) {
                $dest[$k] = $dk
                $notes.Add("mod: $(Win $k) installed as $($dk.Substring($dk.LastIndexOf('/') + 1)) (it is turned off)")
            }
        }
    }
    # Migrations: the old folder is emptied and removed, each kept leaf in it (a file, not a link) is written into the
    # new folder unless that folder keeps its own (recorded, so -Uninstall removes it), and the old name's mods.txt
    # lines go.
    $drop = @{}
    foreach ($g in $migrate) {
        $oldRel = "$ModsRel/$($g.Old)"; $newRel = "$ModsRel/$($g.New)"
        $clear.Add($oldRel)
        $drop[$g.Old] = $g.New
        $carried = New-Object Collections.Generic.List[string]
        foreach ($leaf in $KeptLeaves) {
            $src = Get-Item -LiteralPath (Game-Path "$oldRel/$leaf") -Force -ErrorAction SilentlyContinue
            if (-not $src -or $src.PSIsContainer -or ($src.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) { continue }
            if (-not $accepted.Contains($g.New) -and (Test-Path -LiteralPath (Game-Path "$newRel/$leaf"))) { continue }
            $writes["$newRel/$leaf"] = [IO.File]::ReadAllBytes($src.FullName)
            $carried.Add($leaf)
        }
        $what = if ($carried.Count) { "carried $($carried -join ', ') over" } else { 'nothing to carry over' }
        $notes.Add("migrated: $(Win $oldRel)\ -> $(Win $newRel)\ (the same mod under its new name; $what; the old folder is removed, its files this installer didn't write move into the backup)")
    }
    # Recorded files: what this run writes, except an existing mods.txt it only edits (that one is handled by
    # mods_txt_added / mods_txt_sha256 and, the first time, a backup copy).
    $recorded = [string[]]@($writes.Keys)
    $edit = Edit-ModsTxt $modsBefore $names.ToArray() $stayOff $drop
    $modsChanged = $writes.Contains($ModsTxtRel) -or -not (Same-Bytes $edit.Bytes $modsBefore)
    if ($modsChanged) { $writes[$ModsTxtRel] = $edit.Bytes }

    # Player files: every existing file at a write target or in a folder to be emptied that no earlier install
    # recorded is moved into the backup at its game-relative path first. Files inside the replaced-mode backup
    # items move with them; the mods.txt an earlier run already backed up is ours to edit again.
    $priorFiles = Path-Set $(if ($prior) { $prior.files } else { @() })
    $priorKept = Path-Set $(if ($prior) { $prior.preserved } else { @() })
    # Each write's key by the path it is written to.
    $keyAt = New-Object Collections.Specialized.OrderedDictionary ([StringComparer]::OrdinalIgnoreCase)
    $targets = New-Object Collections.Generic.List[string]
    foreach ($k in @($writes.Keys)) {
        $d = if ($dest.Contains($k)) { $dest[$k] } else { $k }
        $keyAt[$d] = $k
        $targets.Add($d)
    }
    # Player data directly in a folder to be emptied (settings.json, and the Mod Manager's state) stays in place:
    # neither recorded nor backed up. Not in a folder whose different-id replacement was accepted, nor in a link.
    $keepIn = @{}
    $kept = New-Object Collections.Generic.List[string]
    foreach ($d in $clear) {
        $name = $d.Substring($ModsRel.Length + 1)
        $dItem = Get-Item -LiteralPath (Game-Path $d) -Force -ErrorAction SilentlyContinue
        $isDir = $dItem -and $dItem.PSIsContainer -and ($dItem.Attributes -band [IO.FileAttributes]::ReparsePoint) -eq 0
        $leaves = if ($isDir -and -not $accepted.Contains($name)) { Kept-Leaves $name } else { [string[]]@() }
        $keepIn[$d] = $leaves
        $found = New-Object Collections.Generic.List[string]
        Files-Under (Game-Path $d) $found
        foreach ($f in $found) {
            $r = Rel-Of $f
            if (-not $r) { Refuse "can't back up $f before replacing its folder: not a safe path under NuclearNightmare\" }
            $sub = if ($r.StartsWith("$d/", $Ci)) { $r.Substring($d.Length + 1) } else { $null }
            if ($sub -and -not $sub.Contains('/') -and (@($leaves) -icontains $sub) -and -not (Test-Path -LiteralPath $f -PathType Container)) { $kept.Add($r); continue }
            $targets.Add($r)
        }
    }
    $preserve = New-Object Collections.Generic.List[string]
    $seen = Path-Set @()
    foreach ($r in $targets) {
        if (-not $seen.Add($r) -or $priorFiles.Contains($r)) { continue }
        # A pak's or enabled.txt's .disabled form counts as recorded when the file is.
        if ($r.EndsWith('.disabled', $Ci)) {
            $plain = $r.Substring(0, $r.Length - '.disabled'.Length)
            if ((Has-DisabledForm $plain) -and $priorFiles.Contains($plain)) { continue }
        }
        if ($r -ieq $ModsTxtRel -and $priorKept.Contains($r)) { continue }
        $inItem = $false
        foreach ($i in $items) { $ir = "$Win64Rel/$i"; if ($r -ieq $ir -or $r.StartsWith("$ir/", $Ci)) { $inItem = $true } }
        if ($inItem) { continue }
        $it = Get-Item -LiteralPath (Game-Path $r) -Force -ErrorAction SilentlyContinue
        if (-not $it) { continue }
        if ($it.PSIsContainer -and ($it.Attributes -band [IO.FileAttributes]::ReparsePoint) -eq 0) { Refuse "$(Win $r) is a folder where the installer writes a file; move it away first" }
        $preserve.Add($r)
    }
    $pa = $preserve.ToArray(); [Array]::Sort($pa, [StringComparer]::Ordinal)
    $bkName = if ($backup) { $backup } elseif ($prior -and $prior.backup) { $prior.backup } elseif ($pa.Count) { Free-Name 'ue4ss-backup' } else { $null }
    $bk = if ($bkName) { Join-Path $script:game $bkName } else { $null }
    foreach ($r in $pa) {
        if (Test-Path -LiteralPath (Join-Path $bk (Win $r))) { Refuse "$(Win $r) can't be backed up: $bkName\$(Win $r) already exists; move one of them away first" }
    }
    $preserveSet = Path-Set $pa

    # State before the first change, so -Uninstall can undo an interrupted install. backup_items and preserved
    # grow with each move, so the state never names an item the backup folder doesn't hold; a preserved write
    # target is recorded only once the player's file is in the backup.
    if ($backup) { $null = [IO.Directory]::CreateDirectory($bk) }
    $recordedNow = [string[]]@($recorded | Where-Object { $d = if ($dest.Contains($_)) { $dest[$_] } else { $_ }; -not $preserveSet.Contains($d) })
    $st = [pscustomobject]@{ base = $pk.Base; mode = $mode; backup = $backup; backup_items = [string[]]@()
        files = (Union @() $recordedNow); preserved = [string[]]@(); mods_txt_added = (Union @() $edit.Added.ToArray()); mods_txt_sha256 = $null }
    if ($prior) {
        if ($mode -ceq 'existing') { $st.mode = $prior.mode; $st.backup_items = $prior.backup_items }
        elseif ($mode -ceq 'fresh' -and $prior.mode -ceq 'replaced') { $st.mode = 'replaced'; $st.backup_items = $prior.backup_items }
        if ($prior.backup) { $st.backup = $prior.backup }
        $st.files = Union $prior.files $recordedNow
        $st.preserved = Union $prior.preserved @()
        $st.mods_txt_added = Union $prior.mods_txt_added $edit.Added.ToArray()
        $st.mods_txt_sha256 = $prior.mods_txt_sha256
    }
    # mods_txt_sha256: the planned mods.txt bytes, set before the first change so an interrupted install doesn't
    # look like a later edit. Once a backed-up original mods.txt was changed by someone else since our last write
    # (or the hash was already dropped for that), it stays null: the uninstall then only removes the added lines.
    $shaDead = $false
    if ($priorKept.Contains($ModsTxtRel)) {
        $cur = if (Test-Path -LiteralPath $modsPath -PathType Leaf) { Sha-File $modsPath } else { $null }
        $shaDead = $null -eq $prior.mods_txt_sha256 -or $cur -cne $prior.mods_txt_sha256
    }
    if ($shaDead) { $st.mods_txt_sha256 = $null }
    elseif ($writes.Contains($ModsTxtRel)) { $st.mods_txt_sha256 = Sha-Bytes ([byte[]]$writes[$ModsTxtRel]) }
    Write-State $statePath $st

    if ($backup) {
        foreach ($i in $items) {
            Move-Item -LiteralPath (Join-Path $W $i) -Destination (Join-Path $bk $i)
            $st.backup_items = [string[]](@($st.backup_items) + $i)
            Write-State $statePath $st
            Report "backup: moved Win64\$i to $backup\$i"
        }
    }
    foreach ($r in $pa) {
        $dst = Join-Path $bk (Win $r)
        # A failed move (e.g. the file is in use) leaves no empty folders in a backup the state doesn't name.
        try { Move-To (Game-Path $r) $dst } catch { Remove-EmptyUp (Split-Path -LiteralPath $dst) $script:game; throw }
        $st.backup = $bkName
        $st.preserved = Union $st.preserved @($r)
        if ($keyAt.Contains($r) -and $recorded -contains $keyAt[$r]) { $st.files = Union $st.files @($keyAt[$r]) }
        Write-State $statePath $st
        Report "backup: moved $(Win $r) to $bkName\$(Win $r)"
    }
    foreach ($d in $clear) { Clear-Folder (Game-Path $d) $keepIn[$d] }
    foreach ($r in $kept) { Report "kept: $(Win $r) (player data)" }
    foreach ($k in @($writes.Keys)) {
        $dst = Game-Path $(if ($dest.Contains($k)) { $dest[$k] } else { $k })
        $null = [IO.Directory]::CreateDirectory((Split-Path -LiteralPath $dst))
        [IO.File]::WriteAllBytes($dst, [byte[]]$writes[$k])
    }
    Write-State $statePath $st

    Report "mode: $mode$(if ($st.mode -cne $mode) { " (recorded as $($st.mode) by an earlier install)" })"
    Report "installed: $(Count-Of $recorded.Count 'file')"
    if ($pa.Count) { Report "backup: $(Count-Of $pa.Count 'file') not installed by this script moved into $bk\ (put back by -Uninstall)" }
    foreach ($l in $notes) { Report $l }
    if ($mode -cne 'existing') {
        Report "mods.txt: installed the pack's mods.txt$(if ($oldModsTxt) { " (the old one is in $oldModsTxt)" })"
        foreach ($l in $edit.Reports) { if ($l -cne 'mods.txt: unchanged') { Report $l } }
    } else {
        foreach ($l in $edit.Reports) { Report $l }
    }
    Report "state: $statePath"
    Report "done: base pack $($pk.Base) installed in $($script:game)"
}

# --- uninstall -----------------------------------------------------------------------------------------
function Uninstall {
    if (@($Mod | Where-Object { $_ }).Count) { Refuse '-Mod can not be used with -Uninstall' }
    if ($Ue4ssOnGiven) { $null = Ue4ssOn-Answer; Refuse '-Ue4ssOn can not be used with -Uninstall' }
    Check-Game
    $statePath = Join-Path $script:game $StateName
    if (-not (Test-Path -LiteralPath $statePath -PathType Leaf)) { Refuse "no $StateName in $($script:game): nothing installed by this script to remove" }
    $st = Read-State $statePath
    $W = Game-Path $Win64Rel
    $existing = $st.mode -ceq 'existing'
    Report "game: $($script:game)"
    Report "mode: $($st.mode)"
    # Mods fully off: turned back on first (the -ModsOn rules and lines), so the game ends as before the install.
    if ($null -ne $st.mods_off) { Turn-ModsOn $st $statePath }
    $bkName = $st.backup
    $bk = $null
    if ($bkName) {
        $bk = Join-Path $script:game $bkName
        if (-not (Test-Path -LiteralPath $bk -PathType Container)) { Refuse "the recorded backup folder is missing: $bk" }
    }
    # Only the pinned build is ours to delete: a foreign dwmapi.dll / UE4SS.dll (not yet moved by an
    # interrupted install, or already put back by an interrupted uninstall) stays, and so does a file named ue4ss.
    $keep = @()
    $dwp = Join-Path $W 'dwmapi.dll'; $uer = Join-Path $W 'ue4ss'; $uep = Join-Path $uer 'UE4SS.dll'
    if (-not $existing) {
        if ((Test-Path -LiteralPath $dwp -PathType Leaf) -and (Sha-File $dwp) -cne $PinnedDwmapi) { $keep += 'dwmapi.dll' }
        if (Test-Path -LiteralPath $uer -PathType Leaf) { $keep += 'ue4ss' }
        elseif ((Test-Path -LiteralPath $uep -PathType Leaf) -and (Sha-File $uep) -cne $PinnedUe4ssDll) { $keep += 'ue4ss' }
    }
    # The recorded files this run deletes.
    $gone = Path-Set @()
    foreach ($f in $st.files) {
        if ($f -ieq "$Win64Rel/dwmapi.dll" -and $keep -contains 'dwmapi.dll') { continue }
        if ($f.StartsWith("$Win64Rel/ue4ss/", $Ci) -and $keep -contains 'ue4ss') { continue }
        $null = $gone.Add($f)
        # A recorded file the player turned off: its .disabled form goes in its place (not fresh mode's dwmapi.dll,
        # which is handled on its own).
        if (-not $existing -and $f -ieq "$Win64Rel/dwmapi.dll") { continue }
        $on = Recorded-OnDisk $f
        if ($on -and $on -cne $f) { $null = $gone.Add($on) }
    }

    # Pre-checks: nothing changes unless every backup item and preserved file can go back.
    if (-not $existing -and $bk) {
        foreach ($i in $st.backup_items) {
            if (-not (Test-Path -LiteralPath (Join-Path $bk $i))) { Refuse "the backup folder $bkName lacks $i" }
            if ((($i -ine 'dwmapi.dll' -and $i -ine 'ue4ss') -or $keep -contains $i) -and (Test-Path -LiteralPath (Join-Path $W $i))) { Refuse "Win64\$i exists, so the backup's $i can't be put back; move it away first" }
        }
    }
    foreach ($r in $st.preserved) {
        if (-not (Test-Path -LiteralPath (Join-Path $bk (Win $r)))) { Refuse "the backup folder $bkName lacks $(Win $r)" }
        if (-not (Test-Path -LiteralPath (Game-Path $r))) { continue }
        if ($gone.Contains($r) -or ($existing -and $r -ieq $ModsTxtRel)) { continue }
        Refuse "$(Win $r) exists and was not installed by this script, so the backup's $(Win $r) can't be put back; move it away first"
    }

    $modsKept = $false
    $lo = $null; $loPath = $null
    if (-not $existing) {
        if (Test-Path -LiteralPath $dwp) {
            if ($keep -contains 'dwmapi.dll') { Report 'kept: Win64\dwmapi.dll (not the pinned UE4SS build)' }
            else { Remove-Tree $dwp; Report "removed: $(Win "$Win64Rel/dwmapi.dll")" }
        }
        if (Test-Path -LiteralPath $uer) {
            $ueItem = Get-Item -LiteralPath $uer -Force
            if ($keep -contains 'ue4ss') { Report "kept: Win64\ue4ss (not the pinned UE4SS build)" }
            elseif (($ueItem.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) { Remove-Tree $uer; Report "removed: $(Win "$Win64Rel/ue4ss") (a link; its target is untouched)" }
            else {
                $n = 0
                foreach ($f in $st.files) {
                    if (-not $f.StartsWith("$Win64Rel/ue4ss/", $Ci)) { continue }
                    $on = Recorded-OnDisk $f
                    if ($on) { Remove-Tree (Game-Path $on); $n++ }
                }
                Report "removed: $(Count-Of $n 'recorded file') in Win64\ue4ss\"
                # Everything else under ue4ss\ (mods, settings and logs added later) goes to the leftovers folder.
                $left = New-Object Collections.Generic.List[string]
                Files-Under $uer $left
                if ($left.Count) {
                    $lo = Free-Name 'ue4ss-leftovers'
                    $loPath = Join-Path $script:game $lo
                    $tops = New-Object Collections.Generic.List[string]
                    foreach ($f in $left) {
                        $sub = $f.Substring($uer.Length + 1)
                        Move-To $f (Join-Path $loPath $sub)
                        $segs = $sub.Split('\')
                        $top = if ($segs[0] -ieq 'Mods' -and $segs.Count -gt 2) { "Mods\$($segs[1])\" } elseif ($segs[0] -ieq 'Mods' -and $segs.Count -eq 2) { "Mods\$($segs[1])" } elseif ($segs.Count -gt 1) { "$($segs[0])\" } else { $segs[0] }
                        if (-not ($tops | Where-Object { $_ -ieq $top })) { $tops.Add($top) }
                    }
                    Report "leftovers: $(Count-Of $left.Count 'file') in Win64\ue4ss\ not installed by this script moved to $loPath\"
                    foreach ($t in $tops) { Report "leftovers: moved Win64\ue4ss\$t to $lo\$t" }
                }
                Remove-Tree $uer
                Report "removed: $(Win "$Win64Rel/ue4ss")"
            }
        }
        $removed = 0
        foreach ($f in $st.files) {
            if ($f.StartsWith("$Win64Rel/ue4ss/", $Ci) -or $f -ieq "$Win64Rel/dwmapi.dll") { continue }
            $on = Recorded-OnDisk $f
            if ($on) { Remove-Tree (Game-Path $on); $removed++ }
        }
        Report "removed: $(Count-Of $removed 'other recorded file')"
        if ($bk) {
            foreach ($i in @($st.backup_items)) {
                Move-Item -LiteralPath (Join-Path $bk $i) -Destination (Join-Path $W $i)
                $st.backup_items = [string[]]@($st.backup_items | Where-Object { $_ -cne $i })
                Write-State $statePath $st
                Report "restored: $bkName\$i to Win64\$i"
            }
        }
    } else {
        $removed = 0
        $stop = Game-Path "$Win64Rel/ue4ss"
        foreach ($f in $st.files) {
            $p = Game-Path $f
            $on = Recorded-OnDisk $f
            if ($on) { Remove-Tree (Game-Path $on); $removed++ }
            if ($f.StartsWith("$Win64Rel/ue4ss/", $Ci)) { Remove-EmptyUp (Split-Path -LiteralPath $p) $stop }
        }
        Report "removed: $(Count-Of $removed 'recorded file')"
        $mp = Game-Path $ModsTxtRel
        $hasOrig = @($st.preserved | Where-Object { $_ -ieq $ModsTxtRel }).Count -gt 0
        $restoreMods = $false
        if ($hasOrig) {
            $cur = if (Test-Path -LiteralPath $mp -PathType Leaf) { Sha-File $mp } else { $null }
            if ($null -eq $cur -or ($st.mods_txt_sha256 -and $cur -ceq $st.mods_txt_sha256)) { $restoreMods = $true }
            else { $modsKept = $true }
        }
        if (-not $restoreMods -and $st.mods_txt_added.Count -and (Test-Path -LiteralPath $mp -PathType Leaf)) {
            $before = [IO.File]::ReadAllBytes($mp)
            $r = Remove-ModsLines $before $st.mods_txt_added
            if (-not (Same-Bytes $r.Bytes $before)) { [IO.File]::WriteAllBytes($mp, $r.Bytes) }
            if ($r.Removed.Count) { foreach ($l in $r.Removed) { Report "mods.txt: removed ""$l""" } } else { Report 'mods.txt: unchanged' }
        }
    }
    # Every preserved file goes back to its path (the edited mods.txt or a recorded file there is ours).
    # fresh/replaced: ue4ss\ is gone (or is a restored backup item), so a preserved file from under it goes to the
    # leftovers folder, at its path relative to ue4ss\, instead of recreating a partial ue4ss\.
    $ueRel = "$Win64Rel/ue4ss/"
    foreach ($r in @($st.preserved)) {
        if ($modsKept -and $r -ieq $ModsTxtRel) { continue }
        $src = Join-Path $bk (Win $r); $dst = Game-Path $r
        if (-not $existing -and $keep -notcontains 'ue4ss' -and $r.StartsWith($ueRel, $Ci)) {
            if (-not $lo) { $lo = Free-Name 'ue4ss-leftovers'; $loPath = Join-Path $script:game $lo }
            $sub = Win $r.Substring($ueRel.Length)
            Move-To $src (Join-Path $loPath $sub)
            Remove-EmptyUp (Split-Path -LiteralPath $src) $bk
            $st.preserved = [string[]]@($st.preserved | Where-Object { $_ -ine $r })
            $st.files = [string[]]@($st.files | Where-Object { $_ -ine $r })
            Write-State $statePath $st
            Report "leftovers: moved $bkName\$(Win $r) to $lo\$sub (ue4ss\ is removed, so it can't go back to $(Win $r))"
            continue
        }
        if (Test-Path -LiteralPath $dst) { Remove-Tree $dst }
        Move-To $src $dst
        Remove-EmptyUp (Split-Path -LiteralPath $src) $bk
        $st.preserved = [string[]]@($st.preserved | Where-Object { $_ -ine $r })
        $st.files = [string[]]@($st.files | Where-Object { $_ -ine $r })
        if ($existing -and -not $st.preserved.Count) { $st.backup = $null }
        Write-State $statePath $st
        Report "restored: $bkName\$(Win $r) to $(Win $r)"
    }
    if ($modsKept) {
        Report "kept: $bkName\$(Win $ModsTxtRel) (your mods.txt from before the install: mods.txt was changed since, so only the added lines were removed)"
    }
    if ($bk) {
        if (@(Get-ChildItem -LiteralPath $bk -Force).Count) { Report "kept: $bkName\ (not empty)" }
        else { [IO.Directory]::Delete($bk, $false); Report "removed: $bkName\" }
    }
    Remove-EmptyUp (Game-Path $LogicModsRel) (Game-Path 'NuclearNightmare/Content/Paks')
    [IO.File]::Delete($statePath)
    Report "removed: $StateName"
    Report "done: uninstalled from $($script:game)"
}

# --- mods fully off (-ModsOff / -ModsOn) ---------------------------------------------------------------
# -ModsOff and -ModsOn refuse each other, -Uninstall, -Mod and -Ue4ssOn; -Pack and -Yes are ignored.
function Check-OffOnArgs {
    $sw = if ($ModsOff) { '-ModsOff' } else { '-ModsOn' }
    if ($ModsOff -and $ModsOn) { Refuse '-ModsOff can not be used with -ModsOn' }
    if ($Uninstall) { Refuse "$sw can not be used with -Uninstall" }
    if (@($Mod | Where-Object { $_ }).Count) { Refuse "-Mod can not be used with $sw" }
    if ($Ue4ssOnGiven) { $null = Ue4ssOn-Answer; Refuse "-Ue4ssOn can not be used with $sw" }
}
# The game-relative path's item: 'none', 'folder' (a plain folder) or 'file' (a file or a link).
function Item-Kind([string] $rel) {
    $it = Get-Item -LiteralPath (Game-Path $rel) -Force -ErrorAction SilentlyContinue
    if (-not $it) { return 'none' }
    if ($it.PSIsContainer -and ($it.Attributes -band [IO.FileAttributes]::ReparsePoint) -eq 0) { return 'folder' }
    'file'
}
# The pak targets that W\ue4ss\NucleusData\installed.txt (the Mod Manager's in-game installs, Nucleus plan.cpp
# parse_installed) lists, game-relative with /: only NuclearNightmare\Content\Paks\LogicMods\<Name>.pak and
# NuclearNightmare\Content\Paks\<Name>_P.pak; other targets are ignored. A missing file lists none. Read only;
# refuses when the file is a folder, can't be read, is over $MaxInstalled bytes or is malformed.
function Read-Installed {
    $what = Win $InstalledRel
    $p = Game-Path $InstalledRel
    $kind = Item-Kind $InstalledRel
    if ($kind -ceq 'none') { return , [string[]]@() }
    if ($kind -ceq 'folder') { Refuse "$what is a folder, not the Mod Manager's install list; nothing was changed" }
    $bytes = $null
    try {
        $fi = New-Object IO.FileInfo $p
        if ($fi.Length -le $MaxInstalled) { $bytes = [IO.File]::ReadAllBytes($p) }
    } catch { Refuse "$what can't be read ($($_.Exception.Message)); nothing was changed" }
    if ($null -eq $bytes -or $bytes.Length -gt $MaxInstalled) { Refuse "$what is over 4 MiB; nothing was changed" }
    $bad = "$what is not the Mod Manager's install list"
    # Latin-1 maps each byte to one character, so the check below sees every byte.
    $text = [Text.Encoding]::GetEncoding(28591).GetString($bytes)
    if ($text -cmatch '[^\t\r\n\x20-\x7E]') { Refuse "$bad (a byte outside printable ASCII); nothing was changed" }
    $lines = @($text.Split("`n"))
    if ($text.EndsWith("`n")) { $lines = @($lines | Select-Object -First ($lines.Count - 1)) }
    $lines = @($lines | ForEach-Object { if ($_.EndsWith("`r")) { $_.Substring(0, $_.Length - 1) } else { $_ } })
    if (-not $lines.Count -or $lines[0] -cne "nucleus-installed`t1") { Refuse "$bad (its first line is not ""nucleus-installed<TAB>1""); nothing was changed" }
    if ($lines.Count - 1 -gt 16384) { Refuse "$bad (more than 16384 entries); nothing was changed" }
    $out = New-Object Collections.Generic.List[string]
    for ($i = 1; $i -lt $lines.Count; $i++) {
        $f = $lines[$i].Split("`t")
        if ($f.Count -ne 3 -or $f[0] -cnotmatch '^[A-Za-z][A-Za-z0-9_-]{0,63}\z' -or $f[1] -cnotmatch '^[0-9a-f]{64}\z' -or $f[2].Contains("`r") -or -not $f[2]) {
            Refuse "$bad (line $($i + 1) is not <owner><TAB><sha256><TAB><target>); nothing was changed"
        }
        $t = $f[2]
        if ($t -imatch '^NuclearNightmare\\Content\\Paks\\LogicMods\\[A-Za-z0-9_-]+\.pak\z' -or $t -imatch '^NuclearNightmare\\Content\\Paks\\[A-Za-z0-9_-]+_P\.pak\z') {
            # The prefix in its canonical spelling (Nucleus accepts any case), so the state's mods_off rule holds.
            $out.Add("$PaksRel/" + $t.Substring('NuclearNightmare\Content\Paks\'.Length).Replace('\', '/'))
        }
    }
    , [string[]]$out.ToArray()
}
# Turns mods fully off in the checked game ($script:game). Writes the list (state schema 2) before the first rename.
function Mods-Off {
    Check-Game
    $statePath = Join-Path $script:game $StateName
    if (-not (Test-Path -LiteralPath $statePath -PathType Leaf)) { Refuse "no $StateName in $($script:game): nothing installed by this script to turn off" }
    $st = Read-State $statePath
    if ($null -ne $st.mods_off) { Refuse "mods are already turned fully off in $($script:game); turn them back on with -ModsOn" }
    Report "game: $($script:game)"
    $list = New-Object Collections.Generic.List[string]
    $dwKind = Item-Kind $DwmapiRel
    if ($dwKind -ceq 'folder') { Refuse "$(Win $DwmapiRel) is a folder, not UE4SS's dwmapi.dll; move it away first; nothing was changed" }
    if ($dwKind -ceq 'file') { $list.Add($DwmapiRel) }
    else { Report "ue4ss: Win64\dwmapi.dll is not there (UE4SS is already switched off); nothing to set aside for it" }
    # Recorded paks there under their own name (a .pak.disabled form, turned off in the Mod Manager, stays).
    foreach ($f in $st.files) {
        if ($f.StartsWith("$PaksRel/", [StringComparison]::Ordinal) -and $f.EndsWith('.pak', $Ci) -and (Item-Kind $f) -ceq 'file') { $list.Add($f) }
    }
    # The Mod Manager's in-game installs (its paks only).
    foreach ($f in (Read-Installed)) { if ((Item-Kind $f) -ceq 'file') { $list.Add($f) } }
    $off = Union @() $list.ToArray()
    foreach ($f in $off) {
        if (Test-Path -LiteralPath (Game-Path "$f.off")) { Refuse "$(Win "$f.off") is already there, so $(Win $f) can't be set aside; move it away first; nothing was changed" }
    }
    $st.mods_off = $off
    Write-State $statePath $st
    foreach ($f in $off) {
        Move-Item -LiteralPath (Game-Path $f) -Destination (Game-Path "$f.off")
        Report "set aside: $(Win $f) -> $($f.Substring($f.LastIndexOf('/') + 1)).off"
    }
    Report "mods: $(Count-Of $off.Count 'file') set aside as .off (ue4ss\, mods.txt, settings and the Mod Manager's state are unchanged)"
    Report "state: $statePath"
    Report "done: mods turned fully off in $($script:game)"
}
# Puts back what the off state $st lists and writes the state without mods_off (schema 1, as before -ModsOff).
# Refuses, with nothing changed, when a listed file and its .off are both there.
function Turn-ModsOn($st, [string] $statePath) {
    foreach ($f in $st.mods_off) {
        if ((Test-Path -LiteralPath (Game-Path $f)) -and (Test-Path -LiteralPath (Game-Path "$f.off"))) {
            Refuse "both $(Win $f) and $(Win "$f.off") are there, so mods can't be turned back on; move one of them away first; nothing was changed"
        }
    }
    foreach ($f in $st.mods_off) {
        $leaf = $f.Substring($f.LastIndexOf('/') + 1)
        if (Test-Path -LiteralPath (Game-Path "$f.off")) {
            Move-Item -LiteralPath (Game-Path "$f.off") -Destination (Game-Path $f)
            Report "put back: $(Win "$f.off") -> $leaf"
        } elseif (Test-Path -LiteralPath (Game-Path $f)) {
            Report "already back: $(Win $f)"
        } else {
            Report "missing: $(Win $f) (left as it is)"
        }
    }
    $st.mods_off = $null
    Write-State $statePath $st
}
function Mods-On {
    Check-Game
    $statePath = Join-Path $script:game $StateName
    if (-not (Test-Path -LiteralPath $statePath -PathType Leaf)) { Refuse "no $StateName in $($script:game): nothing installed by this script to turn back on" }
    $st = Read-State $statePath
    if ($null -eq $st.mods_off) { Refuse "mods are not turned fully off in $($script:game); nothing to turn back on" }
    Report "game: $($script:game)"
    Turn-ModsOn $st $statePath
    Report "state: $statePath"
    Report "done: mods turned back on in $($script:game)"
}

# --- guided mode (no arguments) ------------------------------------------------------------------------
$SteamAppId = '2909110'
$script:guidedEnd = $null    # 'installed', 'uninstalled', 'off' or 'on' once guided mode finished its work
$script:resultSent = $false

# UI mode (Install-NNMods.exe's window): protocol lines on stdout, answers on stdin.
function Ui-Step([int] $n, [string] $text) { if ($UiMode) { Report "NN:STEP $n|3|$text" } }
# One protocol question; the answer is the next stdin line ($null at the end of input).
function Ui-Ask([string] $kind, [string] $question) {
    Report "NN:$kind $($question -replace '[\r\n]+', ' ')"
    # A byte order mark can precede the first answer (.NET Framework's stdin writer for a UTF-8 console writes one).
    try { $l = [Console]::In.ReadLine() } catch { return $null }
    if ($null -ne $l) { $l = $l.TrimStart([char]0xFEFF) }
    $l
}
# "NN:RESULT <kind> <text>", exactly once (NN_INSTALLER_TEST_NO_RESULT=1 leaves it out, for the launcher's tests).
function Ui-Result([string] $kind, [string] $text) {
    if (-not $UiMode -or $script:resultSent) { return }
    $script:resultSent = $true
    if ("$env:NN_INSTALLER_TEST_NO_RESULT" -ceq '1') { return }
    Report "NN:RESULT $kind $($text -replace '[\r\n]+', ' ')"
}

# Guided mode only: "Press Enter to close" and wait, so a console window started by a double-click stays open.
# Never waits in UI mode or when stdin is redirected (NN_INSTALLER_TEST_WAIT=1, for tests only, waits anyway).
function Wait-Close {
    if (-not $Guided -or $UiMode) { return }
    $redirected = $true
    try { $redirected = [Console]::IsInputRedirected } catch { }
    if ($redirected -and $env:NN_INSTALLER_TEST_WAIT -cne '1') { return }
    Report 'Press Enter to close'
    try { $null = [Console]::In.ReadLine() } catch { }
}
function Leave([int] $c) {
    if ($c -eq 2) { Ui-Result 'declined' 'Nothing was changed.' }
    Wait-Close
    exit $c
}
function Decline { Report 'declined: nothing was changed'; Leave 2 }

# One line typed for a guided-mode question; $null at the end of input. Redirected stdin: the question is printed.
function Ask-Line([string] $question) {
    try {
        if ([Console]::IsInputRedirected) { Report $question; return [Console]::In.ReadLine() }
        return Read-Host $question
    } catch { return $null }
}
function Is-Yes($answer) { $a = "$answer".Trim(); $a -ieq 'y' -or $a -ieq 'yes' }
# The guided questions, as console prompts or (UI mode) protocol lines.
function Ask-YesNo([string] $question) {
    if ($UiMode) { return Is-Yes (Ui-Ask 'ASK' $question) }
    Is-Yes (Ask-Line "$question (y/N)")
}
function Ask-Folder([string] $console, [string] $ui) { if ($UiMode) { Ui-Ask 'FOLDER' $ui } else { Ask-Line $console } }
# $letters: the offered answers ("NN:CHOOSE <letters>|<question>" in UI mode).
function Ask-Choice([string] $letters, [string] $console, [string] $ui) { if ($UiMode) { Ui-Ask 'CHOOSE' "$letters|$ui" } else { Ask-Line $console } }

# A Steam text file (at most 1 MB), or $null.
function Read-SteamFile([string] $path) {
    try {
        $fi = New-Object IO.FileInfo $path
        if (-not $fi.Exists -or $fi.Length -gt 1MB) { return $null }
        [IO.File]::ReadAllText($path)
    } catch { $null }
}
# The values of every "<key>" "<value>" pair in Steam's VDF text (\\ and \" unescaped).
function Vdf-Values([string] $text, [string] $key) {
    foreach ($m in [regex]::Matches($text, '"' + [regex]::Escape($key) + '"\s+"((?:[^"\\]|\\.)*)"', 'IgnoreCase')) {
        $m.Groups[1].Value -replace '\\(.)', '$1'
    }
}
function Steam-Root {
    if ($env:NN_INSTALLER_TEST_STEAM) { return $env:NN_INSTALLER_TEST_STEAM }
    try {
        $v = (Get-ItemProperty -LiteralPath 'HKCU:\Software\Valve\Steam' -Name SteamPath -ErrorAction Stop).SteamPath
        if ($v -is [string] -and $v.Trim()) { return $v.Trim() }
    } catch { }
    'C:\Program Files (x86)\Steam'
}
# The game folders Steam's library files name for app 2909110 (existing folders only, Steam's own folder first).
function Find-SteamGame {
    $root = Steam-Root
    $libs = @($root)
    foreach ($vdf in (Join-Path $root 'steamapps\libraryfolders.vdf'), (Join-Path $root 'config\libraryfolders.vdf')) {
        $t = Read-SteamFile $vdf
        if ($t) { $libs += @(Vdf-Values $t 'path') }
    }
    $seen = Path-Set @()
    $found = New-Object Collections.Generic.List[string]
    foreach ($lib in $libs) {
        if (-not $lib -or $lib -notmatch '^[A-Za-z]:[\\/]') { continue }
        try { $full = Full-Path $lib } catch { continue }
        if (-not $seen.Add($full)) { continue }
        $acf = Read-SteamFile (Join-Path $full "steamapps\appmanifest_$SteamAppId.acf")
        if (-not $acf) { continue }
        $dir = @(Vdf-Values $acf 'installdir') | Select-Object -First 1
        if (-not $dir -or $dir -match '[\\/:*?"<>|]' -or -not $dir.Trim('. ')) { continue }
        $g = Join-Path $full "steamapps\common\$dir"
        if (Test-Path -LiteralPath $g -PathType Container) { $found.Add($g) }
    }
    , $found
}
# Checks a game folder exactly like -GameDir; reports why it is not usable.
function Try-Game([string] $dir) {
    $script:GameDir = $dir
    try { Check-Game; return $true }
    catch {
        if (-not $script:refusal) { throw }
        Report "not usable: $($script:refusal -replace '^-GameDir ', 'the path ')"
        $script:refusal = $null
        return $false
    }
}
# The game folder from Steam's library files ('steam'), else a pasted one ('picked').
function Choose-Game {
    $found = Find-SteamGame
    if ($found.Count) {
        $g = $found[0]
        Report "game folder found through Steam: $g"
        $ok = Try-Game $g
        # Busy (another program holds the exe): offer to try the same folder again, up to 3 times.
        for ($r = 1; -not $ok -and $script:busy -and $r -le 3; $r++) {
            if (-not (Ask-YesNo 'Try this folder again?')) { break }
            Report 'answer: try again'
            $ok = Try-Game $g
        }
        if ($ok) { return 'steam' }
    } else {
        Report "Steam doesn't list Nuclear Nightmare (app $SteamAppId) in its library files ($(Steam-Root))"
    }
    Pick-Folder
    'picked'
}
# A pasted game folder (surrounding quotes removed, checked like -GameDir, 3 tries). None given: refused, or with
# -Declinable (another folder than the one Steam named) declined.
function Pick-Folder([switch] $Declinable) {
    for ($i = 1; $i -le 3; $i++) {
        $a = Ask-Folder 'Paste the game folder, the one that holds NuclearNightmare\ (in Steam: right-click the game > Manage > Browse local files), then press Enter' `
            'Choose the game folder: the one that holds NuclearNightmare (in Steam: right-click the game > Manage > Browse local files).'
        $a = "$a".Trim()
        if ($a.Length -ge 2 -and (($a[0] -eq '"' -and $a[-1] -eq '"') -or ($a[0] -eq "'" -and $a[-1] -eq "'"))) { $a = $a.Substring(1, $a.Length - 2).Trim() }
        if (-not $a) { if ($Declinable) { Decline }; Refuse 'no game folder given' }
        if (Try-Game $a) { Report "game folder: $($script:game)"; return }
    }
    Refuse 'no usable game folder after 3 tries'
}
# Installs the default pack (no mods: zips beside the installer are never read), or updates or uninstalls it.
function Guided {
    Report 'Nuclear Nightmare mod installer (no arguments given: guided mode)'
    Ui-Step 1 'Finding the game'
    $how = Choose-Game
    while ($true) {
        Ui-Step 2 'Confirm'
        $statePath = Join-Path $script:game $StateName
        if (Test-Path -LiteralPath $statePath) {
            Report "This game folder already has mods from this installer ($StateName)."
            # Mods fully off (-ModsOff): only on, uninstall or quit are offered.
            $isOff = $null -ne (Read-State $statePath).mods_off
            if ($isOff) {
                Report 'Mods from this installer are turned fully off in this game folder.'
                $a = "$(Ask-Choice 'ouq' 'Type o to turn mods back on, u to uninstall, q to quit (o/u/q)' "Mods from this installer are turned fully off in $($script:game). Turn them back on, uninstall them, or cancel?")".Trim()
            } else {
                $a = "$(Ask-Choice 'iufq' 'Type i to update, u to uninstall, f to turn mods fully off, q to quit (i/u/f/q)' "Mods from this installer are in $($script:game). Update them, uninstall them, turn mods fully off (the game starts without any mods until you turn them back on), or cancel?")".Trim()
            }
            $script:GameDir = $script:game
            if ($a -ieq 'u' -or $a -ieq 'uninstall') {
                Report 'answer: uninstall'
                Ui-Step 3 'Uninstalling'
                Uninstall
                $script:guidedEnd = 'uninstalled'
                return
            }
            if (-not $isOff -and ($a -ieq 'f' -or $a -ieq 'off')) {
                Report 'answer: turn mods fully off'
                Ui-Step 3 'Turning mods off'
                Mods-Off
                $script:guidedEnd = 'off'
                return
            }
            if ($isOff -and ($a -ieq 'o' -or $a -ieq 'on')) {
                Report 'answer: turn mods back on'
                Ui-Step 3 'Turning mods back on'
                Mods-On
                $script:guidedEnd = 'on'
                return
            }
            if ($isOff -or -not ($a -ieq 'i' -or $a -ieq 'install' -or $a -ieq 'update')) { Decline }
            Report 'answer: update'
            Ui-Step 3 'Updating'
            break
        }
        if (Ask-YesNo "Install UE4SS, Nucleus and Mod Manager into $($script:game)?") {
            Report 'answer: yes'
            Ui-Step 3 'Installing'
            break
        }
        # No: another folder than the one Steam named (none given: declined); no to a pasted folder declines.
        if ($how -cne 'steam') { Decline }
        Report 'answer: no'
        $how = 'picked'
        Pick-Folder -Declinable
    }
    $script:GameDir = $script:game
    Install
    $script:guidedEnd = 'installed'
}

$code = 1
try {
    Add-Type -AssemblyName System.IO.Compression
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    if ($UiMode) {
        # UTF-8 both ways with the window (paths may hold any character); best effort.
        try { [Console]::OutputEncoding = New-Object Text.UTF8Encoding($false) } catch { }
        try { [Console]::InputEncoding = New-Object Text.UTF8Encoding($false) } catch { }
    }
    if ($Guided) { Guided }
    elseif ($ModsOff -or $ModsOn) { Check-OffOnArgs; if ($ModsOff) { Mods-Off } else { Mods-On } }
    elseif ($Uninstall) { Uninstall } else { Install }
    $code = 0
} catch {
    $why = if ($script:refusal) { $script:refusal } else { "unexpected failure: $($_.Exception.Message)" }
    Report "refused: $why"
    Ui-Result 'refused' $why
}
if ($code -eq 0 -and $script:guidedEnd -ceq 'installed') {
    if ($UiMode) { Ui-Result 'ok' 'Done. Start the game from Steam.' } else { Report 'Done. Start the game from Steam.' }
} elseif ($code -eq 0 -and $script:guidedEnd -ceq 'uninstalled') {
    Ui-Result 'ok' 'Uninstalled.'
} elseif ($code -eq 0 -and $script:guidedEnd -cin 'off', 'on') {
    $t = if ($script:guidedEnd -ceq 'off') { 'Mods are fully off. Start the game from Steam to play without mods.' } else { 'Mods are back on. Start the game from Steam.' }
    if ($UiMode) { Ui-Result 'ok' $t } else { Report $t }
}
Wait-Close
exit $code
