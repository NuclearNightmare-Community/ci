#Requires -Version 7
<#
.SYNOPSIS
  Downloads, verifies and installs the Linux CI tools pinned in tools-linux.json into .tools/linux/ (next to this script).
.DESCRIPTION
  The Linux counterpart of setup.ps1, for the ubuntu jobs: repak (the pak packer the release tests call). Each tool is
  downloaded over HTTPS from its url in tools-linux.json (github.com releases only) and its SHA-256 compared with the
  pinned value before anything is extracted; a mismatch prints "FAIL setup: ..." and exits 1 with nothing installed.
  The tool's folder is appended to the file named by $GITHUB_PATH when that is set (a GitHub Actions step), and
  printed. minisign and lua5.4 are not downloaded: the workflows install them from apt.
.PARAMETER FromFile
  Verify and install this already downloaded archive instead of downloading (offline use and the self-test); it must
  still match the pinned SHA-256. Only valid with a single tool in tools-linux.json.
.EXAMPLE
  ./setup-linux.ps1
#>
param([string] $FromFile)
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

$root = Join-Path $PSScriptRoot '.tools/linux'
$spec = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'tools-linux.json') -Raw | ConvertFrom-Json
$allowed = '^https://github\.com/[A-Za-z0-9-]+/[A-Za-z0-9._-]+/releases/download/'

function Get-Verified($t) {
    if ($t.url -cnotmatch $allowed) { throw "$($t.name): url $($t.url) is not from github.com releases" }
    if ($t.sha256 -cnotmatch '^[0-9a-f]{64}$') { throw "$($t.name): sha256 is not 64 lowercase hex digits" }
    if ($FromFile) { $file = $FromFile }
    else {
        $dl = Join-Path $root 'dl'
        New-Item -ItemType Directory -Force $dl | Out-Null
        $file = Join-Path $dl "$($t.name)-$($t.version).download"
        Invoke-WebRequest -Uri $t.url -OutFile $file -MaximumRedirection 5 -UseBasicParsing
    }
    $got = (Get-FileHash -LiteralPath $file -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($got -cne $t.sha256) {
        if (-not $FromFile) { Remove-Item -LiteralPath $file -Force }
        throw "$($t.name) $($t.version): SHA-256 $got does not match the pinned $($t.sha256); nothing installed"
    }
    $file
}

try {
    if ($FromFile -and @($spec.tools).Count -ne 1) { throw '-FromFile needs exactly one tool in tools-linux.json' }
    foreach ($t in $spec.tools) {
        $dest = Join-Path $root $t.name
        $pinText = "$($t.name) $($t.version) $($t.sha256)"
        $pinFile = Join-Path $dest '.pin'
        if ((Test-Path -LiteralPath $pinFile) -and (Get-Content -LiteralPath $pinFile -Raw).Trim() -ceq $pinText) {
            Write-Host "$($t.name) $($t.version): installed"
        } else {
            $file = Get-Verified $t
            if (Test-Path -LiteralPath $dest) { Remove-Item -LiteralPath $dest -Recurse -Force }
            $stage = Join-Path $root "stage-$($t.name)"
            if (Test-Path -LiteralPath $stage) { Remove-Item -LiteralPath $stage -Recurse -Force }
            New-Item -ItemType Directory -Force $stage | Out-Null
            & tar -xJf $file -C $stage
            if ($LASTEXITCODE -ne 0) { throw "$($t.name): could not extract $file" }
            $bin = Join-Path (Join-Path $stage $t.archiveDir) $t.name
            if (-not (Test-Path -LiteralPath $bin -PathType Leaf)) { throw "$($t.name): the archive holds no $($t.archiveDir)/$($t.name)" }
            New-Item -ItemType Directory -Force $dest | Out-Null
            Copy-Item -LiteralPath $bin -Destination $dest
            & chmod +x (Join-Path $dest $t.name)
            Remove-Item -LiteralPath $stage -Recurse -Force
            Set-Content -LiteralPath $pinFile -Value $pinText -Encoding ascii
            Write-Host "$($t.name) $($t.version): installed (SHA-256 verified)"
        }
        if ($env:GITHUB_PATH) { Add-Content -LiteralPath $env:GITHUB_PATH -Value $dest }
        Write-Host $dest
    }
} catch {
    Write-Host "FAIL setup: $($_.Exception.Message)"
    exit 1
}
exit 0
