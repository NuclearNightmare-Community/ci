#Requires -Version 7.5
<#
.SYNOPSIS
  Local HTTPS fixture server for the native catalog verifier's tests: a CONNECT proxy on 127.0.0.1 that terminates TLS
  itself and answers from a transport map, so a client fetching https://<any host>/... through it never reaches the
  network.
.DESCRIPTION
  Serves the same transport maps as verify.ps1 -Transport (run-fetch-tests.ps1): a JSON object
  { "<url>": { status, file, location, retryAfter, error, holdFile } }, files relative to the map's folder. holdFile
  (Mod Manager v2 story 12): a plain file name in the map's folder; while that file exists (at most 600 s) a 2xx
  answer's headers go out at once and its body trickles one byte every 4 s, the rest once the file is gone, so a test
  can keep one download running (a client's per-read timeout is not hit) and end it by deleting the file. One
  connection at a time: a held answer holds the others too.
    - The client sends CONNECT <host>:<port>; the server answers 200, then completes a TLS handshake with a
      self-signed certificate made at start (RSA 2048, CN=nn-catalog-fixture; its private key is imported without
      persisting and dies with this process). The client must pin it: <Core>CatalogTest.exe -PinCert <sha256>.
    - Each request (GET <path>, Host: <host>[:port]) is looked up as https://<Host><path>. An entry with "error", an
      unmapped url, or a "file" that doesn't exist drops the connection without an answer (a network error). Otherwise
      the answer is "status" (default 200) with Location / Retry-After when given, and the file as the body of a 2xx.
      Every answer closes the connection.
  The map in use is the path written in -ControlFile, read again on every request, so one server serves a whole test
  run while the runner switches maps. On start it prints "port: <n>" and "cert: <sha256 hex of the DER certificate>",
  then serves until it is stopped (or -ParentPid exits).
.EXAMPLE
  pwsh -NoProfile -File tools/release/tests/https-fixture-server.ps1 -ControlFile $env:TEMP/map-path.txt
#>
param(
    [Parameter(Mandatory)] [string] $ControlFile,
    [int] $ParentPid = 0
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 3

# --- certificate ---------------------------------------------------------------------------------
$rsa = [Security.Cryptography.RSA]::Create(2048)
$req = [Security.Cryptography.X509Certificates.CertificateRequest]::new('CN=nn-catalog-fixture', $rsa,
    [Security.Cryptography.HashAlgorithmName]::SHA256, [Security.Cryptography.RSASignaturePadding]::Pkcs1)
$eku = [Security.Cryptography.OidCollection]::new()
$null = $eku.Add([Security.Cryptography.Oid]::new('1.3.6.1.5.5.7.3.1'))
$req.CertificateExtensions.Add([Security.Cryptography.X509Certificates.X509EnhancedKeyUsageExtension]::new($eku, $false))
$now = [DateTimeOffset]::UtcNow
$tmpCert = $req.CreateSelfSigned($now.AddDays(-1), $now.AddDays(7))
# Schannel needs a key it can open: re-import through PFX (not persisted; removed when the process ends).
$cert = [Security.Cryptography.X509Certificates.X509Certificate2]::new($tmpCert.Export([Security.Cryptography.X509Certificates.X509ContentType]::Pfx))
$certSha = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($cert.RawData)).ToLowerInvariant()

$listener = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
$listener.Start()
$port = ([Net.IPEndPoint]$listener.LocalEndpoint).Port
[Console]::Out.WriteLine("port: $port")
[Console]::Out.WriteLine("cert: $certSha")
[Console]::Out.Flush()

# Reads one CRLF-terminated header block (at most 16 KiB) from $stream; $null when the peer closed first.
function Read-Head($stream) {
    $buf = [Collections.Generic.List[byte]]::new()
    $one = [byte[]]::new(1)
    while ($buf.Count -lt 16384) {
        $n = $stream.Read($one, 0, 1)
        if ($n -le 0) { return $null }
        $buf.Add($one[0])
        $c = $buf.Count
        if ($c -ge 4 -and $buf[$c - 4] -eq 13 -and $buf[$c - 3] -eq 10 -and $buf[$c - 2] -eq 13 -and $buf[$c - 1] -eq 10) {
            return [Text.Encoding]::ASCII.GetString($buf.ToArray())
        }
    }
    $null
}

function Get-Entry([string] $url) {
    $mapPath = (Get-Content -LiteralPath $ControlFile -Raw -ErrorAction SilentlyContinue)
    if (-not $mapPath) { return $null }
    $mapPath = $mapPath.Trim()
    if (-not (Test-Path -LiteralPath $mapPath -PathType Leaf)) { return $null }
    $map = Get-Content -LiteralPath $mapPath -Raw | ConvertFrom-Json -AsHashtable -Depth 16
    if (-not $map.ContainsKey($url)) { return $null }
    @{ Entry = $map[$url]; Dir = (Split-Path $mapPath) }
}

# Answers one connection. A drop (no answer) resets the connection, so the client sees a network error at once.
function Serve-One($client) {
    $client.ReceiveTimeout = 30000
    $client.SendTimeout = 30000
    $net = $client.GetStream()
    $head = Read-Head $net
    if (-not $head -or $head -notmatch '^CONNECT ([^ ]+) HTTP/1\.[01]\r\n') { return $false }
    $ok = [Text.Encoding]::ASCII.GetBytes("HTTP/1.1 200 Connection Established`r`n`r`n")
    $net.Write($ok, 0, $ok.Length)
    $ssl = [Net.Security.SslStream]::new($net, $false)
    $answered = $false
    try {
        $ssl.AuthenticateAsServer($cert, $false, [Security.Authentication.SslProtocols]'Tls12, Tls13', $false)
        $req = Read-Head $ssl
        if (-not $req -or $req -notmatch '^GET ([^ ]+) HTTP/1\.[01]\r\n') { return $false }
        $path = $Matches[1]
        if ($req -notmatch '(?im)^Host:[ \t]*([^\r\n]+?)[ \t]*\r?$') { return $false }
        $url = "https://$($Matches[1])$path"
        $found = Get-Entry $url
        if (-not $found) { [Console]::Out.WriteLine("drop (unmapped): $url"); return $false }
        $e = $found.Entry
        if ($e.ContainsKey('error')) { [Console]::Out.WriteLine("drop (error): $url"); return $false }
        $status = if ($e.ContainsKey('status') -and $null -ne $e.status) { [int]$e.status } else { 200 }
        $body = [byte[]]@()
        if ($status -ge 200 -and $status -le 299 -and $e.ContainsKey('file') -and $e.file) {
            $f = Join-Path $found.Dir $e.file
            if (-not (Test-Path -LiteralPath $f -PathType Leaf)) { [Console]::Out.WriteLine("drop (no file): $url"); return $false }
            $body = [IO.File]::ReadAllBytes($f)
        }
        $hold = $null
        if ($e.ContainsKey('holdFile') -and $e.holdFile -is [string] -and $e.holdFile -match '^[A-Za-z0-9._-]{1,64}$' -and $e.holdFile -notmatch '^\.+$') {
            $hold = Join-Path $found.Dir $e.holdFile
        }
        $lines = [Collections.Generic.List[string]]::new()
        $lines.Add("HTTP/1.1 $status Fixture")
        $lines.Add("Content-Length: $($body.Length)")
        $lines.Add('Connection: close')
        if ($e.ContainsKey('location') -and $e.location) { $lines.Add("Location: $($e.location)") }
        if ($e.ContainsKey('retryAfter') -and $null -ne $e.retryAfter) { $lines.Add("Retry-After: $($e.retryAfter)") }
        $bytes = [Text.Encoding]::ASCII.GetBytes(($lines -join "`r`n") + "`r`n`r`n")
        $ssl.Write($bytes, 0, $bytes.Length)
        $sent = 0
        if ($hold -and $body.Length -gt 1 -and (Test-Path -LiteralPath $hold -PathType Leaf)) {
            [Console]::Out.WriteLine("hold (while $($e.holdFile) exists): $url")
            [Console]::Out.Flush()
            $until = [datetime]::UtcNow.AddSeconds(600)
            $next = [datetime]::UtcNow
            while ((Test-Path -LiteralPath $hold -PathType Leaf) -and [datetime]::UtcNow -lt $until -and $sent -lt $body.Length - 1) {
                if ([datetime]::UtcNow -ge $next) { $ssl.Write($body, $sent, 1); $ssl.Flush(); $sent++; $next = [datetime]::UtcNow.AddSeconds(4) }
                Start-Sleep -Milliseconds 200
            }
            [Console]::Out.WriteLine("released after $sent byte(s): $url")
        }
        if ($body.Length -gt $sent) { $ssl.Write($body, $sent, $body.Length - $sent) }
        $ssl.Flush()
        $answered = $true
        [Console]::Out.WriteLine("$status $url ($($body.Length) bytes)")
        return $true
    } finally {
        if (-not $answered) { try { $client.Client.LingerState = [Net.Sockets.LingerOption]::new($true, 0) } catch { } }
        $ssl.Dispose()
    }
}

try {
    while ($true) {
        if ($ParentPid -and -not (Get-Process -Id $ParentPid -ErrorAction SilentlyContinue)) { break }
        if (-not $listener.Pending()) { Start-Sleep -Milliseconds 20; continue }
        $client = $listener.AcceptTcpClient()
        try { $null = Serve-One $client }
        catch { [Console]::Out.WriteLine("connection error: $($_.Exception.GetBaseException().Message)") }
        finally { $client.Dispose() }
        [Console]::Out.Flush()
    }
} finally {
    $listener.Stop()
    $cert.Dispose()
}
