<#
.SYNOPSIS
  Compares two UE4SS dump sets (mods/sdk-dump output) and reports what changed between game builds.
.DESCRIPTION
  -Old and -New are dump label folders (dumps/<copy>/<label>/: UE4SS_ObjectDump.txt, CXXHeaderDump/,
  types/, *.usmap). Compare the same label across builds (menu with menu, match with match): a dump
  only holds what was loaded, so a menu dump lacks most match classes.

  (a) Watch list, in detail: every entry of diff-dumps.watch.json (next to this script): the class
      (kind, parent), each listed property (type, offset), each listed function (full parameter
      list, plus the C++ header signature when it changed), widget-tree names, struct members, enum
      values and map packages.
  (b) Summary of everything else: classes, structs and enums added, removed, changed (members,
      functions, parameters, parent or enum values) and layout-only (offsets/sizes moved), with the
      lists; plus CXXHeaderDump/ and types/ file counts and the usmap.

  Writes the console summary and a markdown report (default: next to the -New label folder, under
  dumps/, which git ignores). Exit code 1 if a watched item is missing or changed in -New, else 0.
  Offsets that moved (MOVED) and Blueprint functions whose locals changed but not their signature (BODY)
  are reported but don't fail: Lua reaches members by name.
.EXAMPLE
  ./tools/diff-dumps.ps1 -Old dumps/v8.0-build26022182/match -New dumps/v8.1.1-build26172444/match
#>
param(
    [Parameter(Mandatory)] [string] $Old,
    [Parameter(Mandatory)] [string] $New,
    [string] $WatchList = (Join-Path $PSScriptRoot 'diff-dumps.watch.json'),
    [string] $Report,
    [int] $ConsoleListMax = 15
)
$ErrorActionPreference = 'Stop'
$Old = (Resolve-Path $Old).Path.TrimEnd('\', '/')
$New = (Resolve-Path $New).Path.TrimEnd('\', '/')
foreach ($d in $Old, $New) {
    if (-not (Test-Path (Join-Path $d 'UE4SS_ObjectDump.txt'))) { throw "$d has no UE4SS_ObjectDump.txt; pass a dump label folder (dumps/<copy>/<label>)." }
}
$watch = Get-Content $WatchList -Raw | ConvertFrom-Json
$label = { param($p) "$(Split-Path (Split-Path $p) -Leaf)/$(Split-Path $p -Leaf)" }
if (-not $Report) {
    $oldTag = (& $label $Old) -replace '/', '-'
    $Report = Join-Path (Split-Path $New) "diff-$oldTag-to-$(Split-Path $New -Leaf).md"
}

$watchWT  = @{}; foreach ($c in $watch.classes) { if ($c.widgetTree) { $watchWT[$c.path] = $true } }
$watchPkg = @{}; foreach ($p in $watch.packages) { $watchPkg[$p.path] = $true }
$fnKinds  = @{ Function = 1; DelegateFunction = 1; SparseDelegateFunction = 1 }
$typeKind = { param($k) if ($k -match '^(Class|\w*GeneratedClass)$') { 'class' } elseif ($k -match '^(ScriptStruct|UserDefinedStruct)$') { 'struct' } elseif ($k -match '^(Enum|UserDefinedEnum)$') { 'enum' } }
$attrRx   = [regex]::new('\[([a-z]+): ([^\]]*)\]')

# --- object dump --------------------------------------------------------------------------------------
# Lines look like "[<16 hex address>] <Kind> <path> [n: ..] [key: value]...". Types (classes, structs,
# enums) get a record keyed by path; their properties, functions and function parameters hang off it.
# Addresses only resolve references inside one dump; everything compared is by path and name.
function New-TypeRec { @{ Kind = $null; Super = $null; Members = [ordered]@{}; Funcs = [ordered]@{}; Values = [Collections.Generic.List[string]]::new(); Tree = [Collections.Generic.List[string]]::new() } }

function Read-ObjectDump([string] $file) {
    $addr  = @{}   # address -> path, for types and functions
    $props = @{}   # address -> "Kind|attributes", every property (inner ones too)
    $types = @{}   # path -> record
    $pkgs  = @{}
    $enum  = $null
    $get = { param($p) $t = $types[$p]; if (-not $t) { $t = New-TypeRec; $types[$p] = $t }; $t }
    foreach ($line in [IO.File]::ReadLines($file)) {
        if ($line.Length -lt 24 -or $line[0] -ne '[') { continue }
        $ni = $line.IndexOf(' [n: ', 19); if ($ni -lt 0) { continue }
        $a  = $line.Substring(1, 16)
        if ($a -eq '0000000000000000') {
            # Enum values follow their enum: "[0000000000000000] <Enum>::<Name> [n: ..] [v: <n>]"
            if ($enum) { $i = $line.LastIndexOf('[v: '); if ($i -gt 0) { $enum.Values.Add(($line.Substring(19, $ni - 19) -replace '^.*?::', '') + '=' + $line.Substring($i + 4).TrimEnd(']')) } }
            continue
        }
        # Properties carry "[o: <offset>]" before "[n: ..]"; the path ends at whichever comes first.
        $oi = $line.IndexOf(' [o: ', 19); if ($oi -ge 0 -and $oi -lt $ni) { $ni = $oi }
        $sp = $line.IndexOf(' ', 19); if ($sp -lt 0 -or $sp -ge $ni) { continue }
        $kind = $line.Substring(19, $sp - 19)
        $path = $line.Substring($sp + 1, $ni - $sp - 1)
        $enum = $null
        if ($kind.EndsWith('Property')) {
            $props[$a] = $kind + '|' + $line.Substring($ni)
            if ($path[0] -ne '/') { continue }
            $c = $path.IndexOf(':'); if ($c -lt 0) { continue }
            $t = & $get $path.Substring(0, $c)
            $rem = $path.Substring($c + 1)
            $c2 = $rem.IndexOf(':')
            if ($c2 -lt 0) { $t.Members[$rem] = $a }
            else {
                $fn = $rem.Substring(0, $c2)
                $f = $t.Funcs[$fn]; if (-not $f) { $f = [Collections.Generic.List[object]]::new(); $t.Funcs[$fn] = $f }
                $f.Add(@($rem.Substring($c2 + 1), $a))
            }
        } elseif ($fnKinds.ContainsKey($kind)) {
            $addr[$a] = $path
            $c = $path.IndexOf(':'); if ($c -lt 0) { continue }
            $t = & $get $path.Substring(0, $c)
            $fn = $path.Substring($c + 1)
            if (-not $t.Funcs.Contains($fn)) { $t.Funcs[$fn] = [Collections.Generic.List[object]]::new() }
        } elseif ((& $typeKind $kind) -and $path[0] -eq '/' -and $path.IndexOf(':') -lt 0 -and $path -notmatch '\.Default__') {
            $addr[$a] = $path
            $t = & $get $path
            $t.Kind = $kind
            $m = [regex]::Match($line, '\[sps: ([0-9A-F]{16})\]'); if ($m.Success) { $t.Super = $m.Groups[1].Value }
            if ($kind -match 'Enum$') { $enum = $t }
        } elseif ($kind -eq 'Package') {
            if ($watchPkg.ContainsKey($path)) { $pkgs[$path] = $true }
        } else {
            $w = $path.IndexOf(':WidgetTree.')
            if ($w -gt 0 -and -not $kind.EndsWith('Slot')) {
                $owner = $path.Substring(0, $w)
                if ($watchWT.ContainsKey($owner)) { (& $get $owner).Tree.Add("$($path.Substring($w + 12)) ($kind)") }
            }
        }
    }
    # Records created only by members of non-type owners (e.g. package-level delegates) have no Kind; drop them.
    foreach ($k in @($types.Keys)) { if (-not $types[$k].Kind) { $types.Remove($k) } }
    @{ Addr = $addr; Props = $props; Types = $types; Pkgs = $pkgs; Cache = @{} }
}

function Get-Leaf($d, [string] $a) { $p = $d.Addr[$a]; if (-not $p) { return '?' }; $p.Substring([Math]::Max($p.LastIndexOf('.'), $p.LastIndexOf('/')) + 1) }

# "Type" and "offset" of a property, with referenced classes/structs/enums by name.
function Get-PropType($d, [string] $a) {
    $hit = $d.Cache[$a]; if ($hit) { return $hit }
    $s = $d.Props[$a]
    if (-not $s) { return @('?', '') }
    $bar = $s.IndexOf('|')
    $kind = $s.Substring(0, $bar) -replace 'Property$', ''
    $at = @{}; foreach ($m in $attrRx.Matches($s.Substring($bar + 1))) { $at[$m.Groups[1].Value] = $m.Groups[2].Value }
    $inner = if ($at.mc) { Get-Leaf $d $at.mc }
             elseif ($at.pc) { Get-Leaf $d $at.pc }
             elseif ($at.ss) { Get-Leaf $d $at.ss }
             elseif ($at.em) { Get-Leaf $d $at.em }
             elseif ($at.ic) { Get-Leaf $d $at.ic }
             elseif ($at.df) { Get-Leaf $d $at.df }
             elseif ($at.ai) { (Get-PropType $d $at.ai)[0] }
             elseif ($at.kp) { "$((Get-PropType $d $at.kp)[0]), $((Get-PropType $d $at.vp)[0])" }
    $type = if ($inner) { "$kind<$inner>" } else { $kind }
    $off = if ($at.ContainsKey('o')) { '0x' + $at.o + $(if ($at.bm) { "/bit 0x$($at.bm)" }) } else { '' }
    $r = @($type, $off); $d.Cache[$a] = $r; $r
}

function Get-Params($d, $list) { ($list | ForEach-Object { "$($_[0]): $((Get-PropType $d $_[1])[0])" }) -join ', ' }

function Get-Super($d, $t) { if ($t.Super) { $p = $d.Addr[$t.Super]; if ($p) { $p } else { '?' } } else { '' } }

# Shape (what Lua and Blueprints see) and layout (offsets) of a type, as comparable strings.
function Get-Shape($d, $t) {
    $mem = [ordered]@{}; $off = [ordered]@{}; $fns = [ordered]@{}
    foreach ($k in $t.Members.Keys) { $pt = Get-PropType $d $t.Members[$k]; $mem[$k] = $pt[0]; $off[$k] = $pt[1] }
    foreach ($k in $t.Funcs.Keys) { $fns[$k] = Get-Params $d $t.Funcs[$k] }
    @{ Super = (Get-Super $d $t); Members = $mem; Offsets = $off; Funcs = $fns; Values = ($t.Values -join ', ') }
}

function Compare-Dict($a, $b) {
    $r = @{ Added = @(); Removed = @(); Changed = @() }
    foreach ($k in $b.Keys) { if (-not $a.Contains($k)) { $r.Added += $k } elseif ($a[$k] -ne $b[$k]) { $r.Changed += $k } }
    foreach ($k in $a.Keys) { if (-not $b.Contains($k)) { $r.Removed += $k } }
    $r
}

# --- C++ headers (for readable signatures of watched functions) --------------------------------------
function Read-Headers([string] $dir, [string[]] $names) {
    $want = @{}; foreach ($n in $names) { $want[$n] = $true }
    $blocks = @{}
    if (-not (Test-Path $dir)) { return $blocks }
    foreach ($f in Get-ChildItem $dir -Filter '*.hpp' -File) {
        $text = [IO.File]::ReadAllText($f.FullName)
        foreach ($m in [regex]::Matches($text, '(?m)^(?:class|struct) (\S+)')) {
            $n = $m.Groups[1].Value
            if (-not $want.ContainsKey($n)) { continue }
            $end = $text.IndexOf("`n};", $m.Index); if ($end -lt 0) { $end = $text.Length }
            $blocks[$n] = $text.Substring($m.Index, $end - $m.Index) -split "\r?\n"
        }
    }
    $blocks
}
function Find-HeaderLine($blocks, [string] $path, [string] $member, [switch] $Function) {
    $leaf = $path.Substring($path.LastIndexOf('.') + 1)
    foreach ($n in "U$leaf", "A$leaf", "F$leaf", $leaf) {
        $b = $blocks[$n]; if (-not $b) { continue }
        foreach ($l in $b) {
            if ($Function) { $i = $l.IndexOf(" $member("); if ($i -gt 0 -and $i -lt $l.IndexOf('(') + 1 -and $l.TrimEnd().EndsWith(');')) { return $l.Trim() } }
            elseif ($l -match ('\s' + [regex]::Escape($member) + ';\s+//')) { return ($l -replace '\s+//.*$', '').Trim() }
        }
    }
    $null
}

# --- load ------------------------------------------------------------------------------------------------
$sw = [Diagnostics.Stopwatch]::StartNew()
Write-Host "Reading $(& $label $Old) ..."
$O = Read-ObjectDump (Join-Path $Old 'UE4SS_ObjectDump.txt')
# Always parse both, also when -Old and -New are the same folder: a self-diff then tests the comparison.
Write-Host "Reading $(& $label $New) ..."
$N = Read-ObjectDump (Join-Path $New 'UE4SS_ObjectDump.txt')
$hdrNames = foreach ($c in @($watch.classes) + @($watch.structs)) { $leaf = $c.path.Substring($c.path.LastIndexOf('.') + 1); "U$leaf", "A$leaf", "F$leaf", $leaf }
$HdrOld = Read-Headers (Join-Path $Old 'CXXHeaderDump') $hdrNames
$HdrNew = Read-Headers (Join-Path $New 'CXXHeaderDump') $hdrNames

# --- (a) watch list ------------------------------------------------------------------------------------
$rows = [Collections.Generic.List[object]]::new()
function Add-Row($group, $item, $status, $old, $new) { $rows.Add([pscustomobject]@{ Group = $group; Item = $item; Status = $status; Old = $old; New = $new }) }
function Status($inOld, $inNew, $same, [switch] $Moved) {
    if (-not $inOld -and -not $inNew) { 'ABSENT' } elseif (-not $inNew) { 'MISSING' } elseif (-not $inOld) { 'NEW' }
    elseif (-not $same) { 'CHANGED' } elseif ($Moved) { 'MOVED' } else { 'OK' }
}

foreach ($c in $watch.classes + $watch.structs) {
    $p = $c.path; $g = $p.Substring($p.LastIndexOf('.') + 1)
    $to = $O.Types[$p]; $tn = $N.Types[$p]
    $ds = { param($d, $t) if ($t) { "$($t.Kind) : $(Get-Super $d $t)" } }
    $so = & $ds $O $to; $sn = & $ds $N $tn
    Add-Row $g '(class)' (Status $to $tn ($so -eq $sn)) $so $sn
    if (-not ($to -or $tn)) { continue }
    $members = @($c.properties)
    if ($c.allMembers) { $members = @(@($to.Members.Keys) + @($tn.Members.Keys) | Select-Object -Unique) }
    foreach ($m in $members | Where-Object { $_ }) {
        $po = if ($to -and $to.Members.Contains($m)) { Get-PropType $O $to.Members[$m] }
        $pn = if ($tn -and $tn.Members.Contains($m)) { Get-PropType $N $tn.Members[$m] }
        $st = Status $po $pn ($po -and $pn -and $po[0] -eq $pn[0]) -Moved:($po -and $pn -and $po[1] -ne $pn[1])
        Add-Row $g $m $st $(if ($po) { "$($po[0]) @ $($po[1])" }) $(if ($pn) { "$($pn[0]) @ $($pn[1])" })
    }
    foreach ($f in @($c.functions) | Where-Object { $_ }) {
        $fo = if ($to -and $to.Funcs.Contains($f)) { Get-Params $O $to.Funcs[$f] }
        $fn = if ($tn -and $tn.Funcs.Contains($f)) { Get-Params $N $tn.Funcs[$f] }
        $hasO = $to -and $to.Funcs.Contains($f); $hasN = $tn -and $tn.Funcs.Contains($f)
        $vo = if ($hasO) { "$f($fo)" }; $vn = if ($hasN) { "$f($fn)" }
        # Native functions: the object dump lists exactly the parameters (and ReturnValue). Blueprint
        # functions also list their locals (CallFunc_*, Temp_*, ...), so their signature comes from the
        # C++ header, and a difference only in the locals is BODY: the Blueprint was edited, the
        # signature wasn't.
        $ho = Find-HeaderLine $HdrOld $p $f -Function; $hn = Find-HeaderLine $HdrNew $p $f -Function
        $st = if ($p.StartsWith('/Script/') -or -not ($ho -and $hn)) { Status $hasO $hasN ($fo -eq $fn) }
              elseif ($ho -ne $hn) { 'CHANGED' } elseif ($fo -ne $fn) { 'BODY' } else { 'OK' }
        if (-not $p.StartsWith('/Script/')) { if ($ho) { $vo = $ho }; if ($hn) { $vn = $hn } }
        Add-Row $g "$f()" $st $vo $vn
    }
    if ($c.widgetTree) {
        $wo = if ($to) { @($to.Tree | Sort-Object -Unique) } else { @() }
        $wn = if ($tn) { @($tn.Tree | Sort-Object -Unique) } else { @() }
        $add = @($wn | Where-Object { $_ -notin $wo }); $rem = @($wo | Where-Object { $_ -notin $wn })
        $st = Status ($wo.Count -gt 0) ($wn.Count -gt 0) (-not ($add -or $rem))
        $det = @(); if ($add) { $det += "+ $($add -join ', ')" }; if ($rem) { $det += "- $($rem -join ', ')" }
        Add-Row $g '(widget tree)' $st "$($wo.Count) widgets" ("$($wn.Count) widgets" + $(if ($det) { '; ' + ($det -join '; ') }))
    }
}
foreach ($e in $watch.enums) {
    $p = $e.path; $g = $p.Substring($p.LastIndexOf('.') + 1)
    $to = $O.Types[$p]; $tn = $N.Types[$p]
    $vo = if ($to) { $to.Values -join ', ' }; $vn = if ($tn) { $tn.Values -join ', ' }
    Add-Row $g '(enum values)' (Status $to $tn ($vo -eq $vn)) $vo $vn
}
foreach ($k in $watch.packages) {
    $io = $O.Pkgs.ContainsKey($k.path); $in = $N.Pkgs.ContainsKey($k.path)
    $st = if (-not $io -and -not $in) { 'NOT LOADED' } else { Status $io $in $true }
    Add-Row $k.path '(map package)' $st $(if ($io) { 'loaded' } else { 'not loaded' }) $(if ($in) { 'loaded' } else { 'not loaded' })
}
$bad   = @($rows | Where-Object { $_.Status -in 'MISSING', 'CHANGED' })
$notes = @($rows | Where-Object { $_.Status -in 'MOVED', 'BODY', 'NEW', 'ABSENT', 'NOT LOADED' })

# --- (b) everything else ---------------------------------------------------------------------------------
$sum = @{}; foreach ($k in 'class', 'struct', 'enum') { $sum[$k] = @{ Added = @(); Removed = @(); Changed = @(); Layout = @(); Same = 0 } }
$allPaths = @($O.Types.Keys) + @($N.Types.Keys) | Select-Object -Unique | Sort-Object
foreach ($p in $allPaths) {
    $to = $O.Types[$p]; $tn = $N.Types[$p]
    $cat = & $typeKind $(if ($tn) { $tn.Kind } else { $to.Kind })
    if (-not $cat) { continue }
    $s = $sum[$cat]
    if (-not $to) { $s.Added += $p; continue }
    if (-not $tn) { $s.Removed += $p; continue }

    $a = Get-Shape $O $to; $b = Get-Shape $N $tn
    $dm = Compare-Dict $a.Members $b.Members; $df = Compare-Dict $a.Funcs $b.Funcs
    $parts = @()
    if ($a.Super -ne $b.Super) { $parts += "parent $($a.Super) -> $($b.Super)" }
    if ($dm.Added)   { $parts += "+props $($dm.Added -join ', ')" }
    if ($dm.Removed) { $parts += "-props $($dm.Removed -join ', ')" }
    if ($dm.Changed) { $parts += "~props $($dm.Changed -join ', ')" }
    if ($df.Added)   { $parts += "+funcs $($df.Added -join ', ')" }
    if ($df.Removed) { $parts += "-funcs $($df.Removed -join ', ')" }
    if ($df.Changed) { $parts += "~funcs $($df.Changed -join ', ')" }
    if ($a.Values -ne $b.Values) { $parts += "values [$($a.Values)] -> [$($b.Values)]" }
    if ($parts) { $s.Changed += "$p : $($parts -join '; ')" }
    elseif ((Compare-Dict $a.Offsets $b.Offsets).Changed) { $s.Layout += $p }
    else { $s.Same++ }
}

# Files: header/type files by name and content; the usmap by name, size and hash.
function Compare-Files([string] $sub) {
    $a = Join-Path $Old $sub; $b = Join-Path $New $sub
    $fa = @{}; if (Test-Path $a) { Get-ChildItem $a -File | ForEach-Object { $fa[$_.Name] = $_.FullName } }
    $fb = @{}; if (Test-Path $b) { Get-ChildItem $b -File | ForEach-Object { $fb[$_.Name] = $_.FullName } }
    $r = [ordered]@{ Dir = $sub; Old = $fa.Count; New = $fb.Count; Added = @($fb.Keys | Where-Object { -not $fa.ContainsKey($_) } | Sort-Object); Removed = @($fa.Keys | Where-Object { -not $fb.ContainsKey($_) } | Sort-Object); Changed = 0 }
    foreach ($k in $fa.Keys) { if ($fb.ContainsKey($k) -and (Get-FileHash $fa[$k]).Hash -ne (Get-FileHash $fb[$k]).Hash) { $r.Changed++ } }
    [pscustomobject]$r
}
$files = @(Compare-Files 'CXXHeaderDump'; Compare-Files 'types')
function Get-Usmap([string] $d) {
    $u = Get-ChildItem $d -Filter '*.usmap' -File | Select-Object -First 1
    if (-not $u) { return $null }
    $eng = if ($u.Name -match '-(\d+\.\d+\.\d+)-(\d+)\+') { "UE $($Matches[1]), CL $($Matches[2])" } else { '?' }
    [pscustomobject]@{ Name = $u.Name; Size = $u.Length; Hash = (Get-FileHash $u.FullName).Hash; Engine = $eng }
}
$uo = Get-Usmap $Old; $un = Get-Usmap $New

# --- output ----------------------------------------------------------------------------------------------
$md = [Text.StringBuilder]::new()
function L([string] $s = '') { [void]$md.AppendLine($s) }
function Esc([string] $s) { if ($null -eq $s -or $s -eq '') { return '—' }; $s.Replace('|', '\|') }
$items = $rows.Count
L "# Dump diff: $(& $label $Old) -> $(& $label $New)"
L
L "- Old: ``$Old``$(if ($uo) { " ($($uo.Engine))" })"
L "- New: ``$New``$(if ($un) { " ($($un.Engine))" })"
L "- Watch list: ``$WatchList`` ($(@($watch.classes).Count + @($watch.structs).Count + @($watch.enums).Count + @($watch.packages).Count) entries, $items items)"
L "- Made by ``tools/diff-dumps.ps1`` on $(Get-Date -Format 'yyyy-MM-dd HH:mm')"
L
L "## Watch list"
L
L "$($bad.Count) missing or changed, $(@($rows | Where-Object Status -EQ 'MOVED').Count) moved (offset only), $(@($rows | Where-Object Status -EQ 'BODY').Count) body-only, $(@($rows | Where-Object Status -EQ 'OK').Count) OK of $items items."
L "MISSING/CHANGED break our code until fixed. MOVED: same name and type at a new offset (fine for Lua, matters for C++). BODY: same Blueprint function signature, different locals (the function was edited; read its decompiled body if we rely on what it does). ABSENT: in neither dump (a wrong watch-list path, or not loaded in this state). NOT LOADED: the map wasn't loaded when either dump was taken."
L
L "| Owner | Item | Status | Old | New |"
L "|---|---|---|---|---|"
foreach ($r in $rows) { L "| $(Esc $r.Group) | $(Esc $r.Item) | **$($r.Status)** | $(Esc $r.Old) | $(Esc $r.New) |" }
L
L "## Everything else"
L
L "| Kind | Added | Removed | Changed | Layout only | Unchanged |"
L "|---|---|---|---|---|---|"
foreach ($k in 'class', 'struct', 'enum') { $s = $sum[$k]; L "| $k | $($s.Added.Count) | $($s.Removed.Count) | $($s.Changed.Count) | $($s.Layout.Count) | $($s.Same) |" }
L
L "Changed = members, functions, parent or enum values differ (~funcs: a function's parameters or, for Blueprints, its locals changed). Layout only = same members, different offsets."
foreach ($k in 'class', 'struct', 'enum') {
    $s = $sum[$k]
    foreach ($pair in @(@('Added', $s.Added), @('Removed', $s.Removed), @('Changed', $s.Changed), @('Layout only', $s.Layout))) {
        if (-not $pair[1].Count) { continue }
        L; L "### $($pair[0]) ($k, $($pair[1].Count))"; L
        foreach ($x in $pair[1]) { $i = $x.IndexOf(' : '); if ($i -gt 0) { L "- ``$($x.Substring(0, $i))``: $($x.Substring($i + 3))" } else { L "- ``$x``" } }
    }
}
L
L "## Files"
L
L "| Folder | Old | New | Added | Removed | Content changed |"
L "|---|---|---|---|---|---|"
foreach ($f in $files) { L "| $($f.Dir) | $($f.Old) | $($f.New) | $($f.Added.Count) | $($f.Removed.Count) | $($f.Changed) |" }
foreach ($f in $files) {
    if ($f.Added) { L; L "Added in $($f.Dir): $($f.Added -join ', ')" }
    if ($f.Removed) { L; L "Removed from $($f.Dir): $($f.Removed -join ', ')" }
}
L
L "usmap: old ``$($uo.Name)`` ($($uo.Size) bytes), new ``$($un.Name)`` ($($un.Size) bytes), $(if ($uo.Hash -eq $un.Hash) { 'identical' } else { 'different' })."
New-Item -ItemType Directory -Force (Split-Path $Report) | Out-Null
Set-Content -LiteralPath $Report -Value $md.ToString() -Encoding utf8

Write-Host ""
Write-Host "Dump diff: $(& $label $Old) -> $(& $label $New)  [$([math]::Round($sw.Elapsed.TotalSeconds, 1)) s]"
if ($uo -and $un) { Write-Host "Engine (usmap): $($uo.Engine) -> $($un.Engine)" }
Write-Host ""
Write-Host "WATCH LIST: $($bad.Count) missing/changed, $(@($rows | Where-Object Status -EQ 'MOVED').Count) moved, $(@($rows | Where-Object Status -EQ 'BODY').Count) body-only, $(@($rows | Where-Object Status -EQ 'OK').Count) OK of $items items" -ForegroundColor $(if ($bad) { 'Red' } else { 'Green' })
foreach ($r in @($bad) + @($notes)) { Write-Host ("  {0,-10} {1}.{2}`n             old: {3}`n             new: {4}" -f $r.Status, $r.Group, $r.Item, $r.Old, $r.New) }
Write-Host ""
Write-Host ("{0,-7} {1,7} {2,8} {3,8} {4,12} {5,10}" -f 'Kind', 'Added', 'Removed', 'Changed', 'Layout only', 'Unchanged')
foreach ($k in 'class', 'struct', 'enum') { $s = $sum[$k]; Write-Host ("{0,-7} {1,7} {2,8} {3,8} {4,12} {5,10}" -f $k, $s.Added.Count, $s.Removed.Count, $s.Changed.Count, $s.Layout.Count, $s.Same) }
foreach ($k in 'class', 'struct', 'enum') {
    $s = $sum[$k]
    foreach ($pair in @(@('added', $s.Added), @('removed', $s.Removed), @('changed', $s.Changed))) {
        if (-not $pair[1].Count) { continue }
        Write-Host "$k $($pair[0]) ($($pair[1].Count)):"
        $pair[1] | Select-Object -First $ConsoleListMax | ForEach-Object { Write-Host "  $(if ($_.Length -gt 160) { $_.Substring(0, 157) + '...' } else { $_ })" }
        if ($pair[1].Count -gt $ConsoleListMax) { Write-Host "  ... $($pair[1].Count - $ConsoleListMax) more in the report" }
    }
}
foreach ($f in $files) { Write-Host ("{0}: {1} -> {2} files, +{3} -{4}, {5} changed" -f $f.Dir, $f.Old, $f.New, $f.Added.Count, $f.Removed.Count, $f.Changed) }
if ($uo -and $un) { Write-Host "usmap: $(if ($uo.Hash -eq $un.Hash) { 'identical' } else { "different ($($uo.Size) -> $($un.Size) bytes)" })" }
Write-Host "Report: $Report"
exit $(if ($bad) { 1 } else { 0 })
