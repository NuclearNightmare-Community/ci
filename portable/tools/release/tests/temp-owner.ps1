# Temp folders for test runs that a killed run can't leak (2026-11-23). A run's `finally` never runs when its
# process is killed (a tool timeout, a restart), and the installer tests leave 1-4 GB each time. New-OwnedTemp
# records the owning process in the folder, and first removes every folder with the same prefix whose owner is gone.

function Test-OwnerAlive([string] $dir) {
    $f = Join-Path $dir 'owner.txt'
    if (-not (Test-Path -LiteralPath $f)) {
        # From before owner files, or the run died between creating the folder and writing the file.
        return ((Get-Item -LiteralPath $dir).LastWriteTime -gt (Get-Date).AddDays(-1))
    }
    $id, $ticks = (Get-Content -LiteralPath $f -TotalCount 1) -split ' '
    $p = Get-Process -Id ([int] $id) -ErrorAction SilentlyContinue
    return ($p -and $p.StartTime.ToUniversalTime().Ticks -eq [long] $ticks)
}

function New-OwnedTemp([Parameter(Mandatory)][ValidatePattern('^nn-[a-z]+$')] [string] $Prefix) {
    $root = [IO.Path]::GetTempPath()
    foreach ($d in Get-ChildItem -LiteralPath $root -Directory -Filter "$Prefix-*" -ErrorAction SilentlyContinue) {
        if ($d.Name -notmatch "^$Prefix-[0-9a-f]{8}$" -or (Test-OwnerAlive $d.FullName)) { continue }
        Remove-Item -LiteralPath $d.FullName -Recurse -Force -ErrorAction SilentlyContinue
        if (Test-Path -LiteralPath $d.FullName) { Write-Warning "left from a killed run, could not remove: $($d.FullName)" }
        else { Write-Host "removed $($d.Name), left by a killed run" }
    }
    $dir = Join-Path $root "$Prefix-$([guid]::NewGuid().ToString('N').Substring(0, 8))"
    $null = New-Item -ItemType Directory $dir
    "$PID $((Get-Process -Id $PID).StartTime.ToUniversalTime().Ticks)" | Set-Content -LiteralPath (Join-Path $dir 'owner.txt')
    $dir
}
