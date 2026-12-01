#Requires -Version 7
# Library for tools/spec/story.ps1: a line-based reader and writer for a spec's stories.yaml. It never re-serialises
# the file: entries are located by line ranges, so every entry that is not edited stays byte-identical.

$script:StoryFieldOrder = @('id', 'title', 'description', 'spec_checkpoint', 'done_checkpoint', 'invoke_dev_with')
$script:StoryRequired = @('id', 'title', 'description', 'invoke_dev_with')
$script:StoryBlockFields = @('description', 'invoke_dev_with')
$script:StoryWidth = 116

# Splits file text into lines and remembers the EOL and whether it ended with a newline.
function ConvertTo-StoryDoc([string] $Text) {
    $eol = if ($Text.Contains("`r`n")) { "`r`n" } else { "`n" }
    $endsNl = $Text.EndsWith("`n")
    $body = if ($endsNl) { $Text.Substring(0, $Text.Length - $eol.Length) } else { $Text }
    $lines = [System.Collections.Generic.List[string]]::new()
    if ($Text.Length -gt 0) { $lines.AddRange([string[]]($body -split "`r?`n")) }
    [pscustomobject]@{ Lines = $lines; Eol = $eol; EndsWithNewline = $endsNl }
}

function ConvertFrom-StoryDoc($Doc) {
    $s = $Doc.Lines -join $Doc.Eol
    if ($Doc.EndsWithNewline) { $s += $Doc.Eol }
    $s
}

function ConvertFrom-StoryScalar([string] $Raw) {
    $v = $Raw.Trim()
    if ($v.Length -ge 2 -and $v.StartsWith('"') -and $v.EndsWith('"')) {
        $inner = $v.Substring(1, $v.Length - 2)
        return [regex]::Replace($inner, '\\(u[0-9a-fA-F]{4}|.)', {
                param($m)
                $c = $m.Groups[1].Value
                if ($c.Length -eq 5) { return [string][char][Convert]::ToInt32($c.Substring(1), 16) }
                switch ($c) { 'n' { "`n" } 't' { "`t" } 'r' { "`r" } '0' { "`0" } default { $c } }
            })
    }
    if ($v.Length -ge 2 -and $v.StartsWith("'") -and $v.EndsWith("'")) { return $v.Substring(1, $v.Length - 2).Replace("''", "'") }
    $v
}

# Parses the document into entries. Each entry: Start (line index), End (exclusive, after the last non-blank line),
# Fields (Key, Start, End (exclusive), Value) and Id. Header lines before the first entry must be blank or comments.
function Read-StoryEntries($Doc) {
    $lines = $Doc.Lines
    $errors = [System.Collections.Generic.List[string]]::new()
    $entries = [System.Collections.Generic.List[object]]::new()
    $starts = @(for ($i = 0; $i -lt $lines.Count; $i++) { if ($lines[$i] -match '^- id:') { $i } })
    $first = if ($starts.Count) { $starts[0] } else { $lines.Count }
    for ($i = 0; $i -lt $first; $i++) {
        if ($lines[$i] -notmatch '^\s*(#.*)?$' -and $lines[$i] -ne '---') { $errors.Add("line $($i + 1): not part of an entry: $($lines[$i])") }
    }
    for ($k = 0; $k -lt $starts.Count; $k++) {
        $s = $starts[$k]
        $limit = if ($k + 1 -lt $starts.Count) { $starts[$k + 1] } else { $lines.Count }
        $e = $limit
        while ($e -gt $s + 1 -and $lines[$e - 1] -match '^\s*$') { $e-- }
        $fields = [System.Collections.Generic.List[object]]::new()
        $cur = $null
        for ($i = $s; $i -lt $e; $i++) {
            $ln = $lines[$i]
            $m = if ($i -eq $s) { [regex]::Match($ln, '^- (id):(.*)$') } else { [regex]::Match($ln, '^  ([A-Za-z_][A-Za-z0-9_]*):(.*)$') }
            if ($m.Success) {
                if ($cur) { $cur.End = $i; $fields.Add($cur) }
                if (@($fields | ForEach-Object Key) -contains $m.Groups[1].Value) { $errors.Add("line $($i + 1): duplicate key $($m.Groups[1].Value)") }
                $cur = [pscustomobject]@{ Key = $m.Groups[1].Value; Start = $i; End = $i + 1; Head = $m.Groups[2].Value.Trim(); Cont = [System.Collections.Generic.List[string]]::new(); Value = $null }
            } elseif ($ln -match '^\s*$' -or ($cur -and $ln -match '^    \S')) {
                if ($cur) { $cur.Cont.Add($ln.Trim()) }
            } else {
                $errors.Add("line $($i + 1): cannot parse: $ln")
            }
        }
        if ($cur) { $cur.End = $e; $fields.Add($cur) }
        foreach ($f in $fields) {
            if ($f.Head -match '^[>|][-+]?$') {
                $f.Value = ($f.Cont -join ' ').Trim()
            } elseif ($f.Cont.Count) {
                $f.Value = ConvertFrom-StoryScalar (($f.Head, ($f.Cont -join ' ')) -join ' ')
            } else {
                $f.Value = ConvertFrom-StoryScalar $f.Head
            }
        }
        $idField = $fields | Where-Object Key -eq 'id' | Select-Object -First 1
        $entries.Add([pscustomobject]@{ Start = $s; End = $e; Fields = $fields; Id = $idField.Value })
    }
    [pscustomobject]@{ Entries = $entries; Errors = $errors }
}

# Returns the problems (an empty list when the file is valid) and the entry count.
function Test-StoryDoc($Doc) {
    $r = Read-StoryEntries $Doc
    $problems = [System.Collections.Generic.List[string]]::new()
    $problems.AddRange([string[]]@($r.Errors))
    $seen = @{}
    foreach ($e in $r.Entries) {
        $label = "entry at line $($e.Start + 1)"
        if ([string]::IsNullOrWhiteSpace($e.Id)) { $problems.Add("$label has an empty id") }
        elseif ($seen.ContainsKey($e.Id)) { $problems.Add("duplicate id $($e.Id)") }
        else { $seen[$e.Id] = $true }
        foreach ($req in $script:StoryRequired) {
            if (-not ($e.Fields | Where-Object Key -eq $req)) { $problems.Add("$label (id $($e.Id)) lacks $req") }
        }
        foreach ($cp in 'spec_checkpoint', 'done_checkpoint') {
            $f = $e.Fields | Where-Object Key -eq $cp
            if ($f -and $f.Value -notmatch '^(?i:true|false)$') { $problems.Add("id $($e.Id): $cp is '$($f.Value)', not true or false") }
        }
    }
    [pscustomobject]@{ Problems = $problems; Count = $r.Entries.Count }
}

# Greedy wrap of a folded scalar's text: each line is the 4-space indent plus words, at most $Width columns; a word
# longer than a line stands alone.
function Format-StoryBlockLines([string] $Text, [int] $Width = $script:StoryWidth) {
    $out = [System.Collections.Generic.List[string]]::new()
    $line = ''
    foreach ($w in @($Text -split '\s+' | Where-Object { $_ })) {
        if ($line -eq '') { $line = "    $w" }
        elseif (($line.Length + 1 + $w.Length) -le $Width) { $line += " $w" }
        else { $out.Add($line); $line = "    $w" }
    }
    if ($line -ne '') { $out.Add($line) }
    $out.ToArray()
}

function ConvertTo-StoryQuoted([string] $s) {
    $sb = [System.Text.StringBuilder]::new('"')
    foreach ($c in $s.ToCharArray()) {
        switch ($c) {
            '"' { [void]$sb.Append('\"') }
            '\' { [void]$sb.Append('\\') } # portable-ok: YAML escape, not a path
            default { if ([int]$c -lt 32) { [void]$sb.Append(('\u{0:x4}' -f [int]$c)) } else { [void]$sb.Append($c) } }
        }
    }
    $sb.Append('"').ToString()
}

# The lines of one field in house format.
function Format-StoryField([string] $Key, [string] $Value) {
    $lines = [System.Collections.Generic.List[string]]::new()
    $prefix = if ($Key -eq 'id') { '- ' } else { '  ' }
    if ($Key -eq 'id' -or $Key -eq 'title') {
        $lines.Add("${prefix}${Key}: $(ConvertTo-StoryQuoted (@($Value -split '\s+' | Where-Object { $_ }) -join ' '))")
    } elseif ($Key -in $script:StoryBlockFields) {
        $lines.Add("${prefix}${Key}: >-")
        $lines.AddRange([string[]]@(Format-StoryBlockLines $Value))
    } else {
        $lines.Add("${prefix}${Key}: $Value")
    }
    $lines.ToArray()
}

# Appends an entry after the last one, editing $Doc in place. Throws on a duplicate id.
function Add-StoryEntry($Doc, [hashtable] $Fields) {
    $r = Read-StoryEntries $Doc
    if ($r.Entries | Where-Object { $_.Id -eq $Fields.id }) { throw "id $($Fields.id) already exists" }
    $at = if ($r.Entries.Count) { $r.Entries[$r.Entries.Count - 1].End } else { $Doc.Lines.Count }
    $new = [System.Collections.Generic.List[string]]::new()
    foreach ($k in $script:StoryFieldOrder) {
        if ($Fields.ContainsKey($k) -and "$($Fields[$k])" -ne '') { $new.AddRange([string[]]@(Format-StoryField $k "$($Fields[$k])")) }
    }
    $Doc.Lines.InsertRange($at, $new)
}

# Replaces (or inserts, in field order) one field of one entry. Returns $true when the text changed.
function Set-StoryField($Doc, [string] $Id, [string] $Key, [string] $Value) {
    if ($Key -eq 'id') { throw 'the id cannot be set' }
    if ($Key -notin $script:StoryFieldOrder) { throw "unknown field $Key (fields: $($script:StoryFieldOrder -join ', '))" }
    if ($Key -like '*_checkpoint') {
        if ($Value -notmatch '^(?i:true|false)$') { throw "$Key takes true or false, not '$Value'" }
        $Value = $Value.ToLowerInvariant()
    } elseif ([string]::IsNullOrWhiteSpace($Value)) { throw "$Key cannot be empty" }
    $r = Read-StoryEntries $Doc
    $entry = $r.Entries | Where-Object { $_.Id -eq $Id } | Select-Object -First 1
    if (-not $entry) { throw "no entry with id $Id" }
    $old = $entry.Fields | Where-Object Key -eq $Key | Select-Object -First 1
    $new = [string[]]@(Format-StoryField $Key $Value)
    if ($old) {
        if ($Key -eq 'title' -and $old.Value -ceq (@($Value -split '\s+' | Where-Object { $_ }) -join ' ')) { return $false }
        $before = [string[]]$Doc.Lines.GetRange($old.Start, $old.End - $old.Start).ToArray()
        if (($before -join "`n") -ceq ($new -join "`n")) { return $false }
        $Doc.Lines.RemoveRange($old.Start, $old.End - $old.Start)
        $Doc.Lines.InsertRange($old.Start, $new)
    } else {
        $rank = $script:StoryFieldOrder.IndexOf($Key)
        $prev = $entry.Fields | Where-Object { $script:StoryFieldOrder.IndexOf($_.Key) -ge 0 -and $script:StoryFieldOrder.IndexOf($_.Key) -lt $rank } | Select-Object -Last 1
        $at = if ($prev) { $prev.End } else { $entry.Start + 1 }
        $Doc.Lines.InsertRange($at, $new)
    }
    $true
}
