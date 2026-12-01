# Dot-sourced by the release tests: writes small PNG and JPEG files from bytes (no System.Drawing, which Linux and macOS lack).
# The tools read only the headers (tools/release/modid.ps1 Get-ModImageInfo), so the JPEG is a header with no image data.
function Get-TestCrc32([byte[]] $Bytes) {
    if (-not $script:TestCrcTable) {
        $script:TestCrcTable = [long[]]::new(256)
        for ($n = 0; $n -lt 256; $n++) {
            [long] $c = $n
            for ($k = 0; $k -lt 8; $k++) { $c = if ($c -band 1) { 0xEDB88320L -bxor ($c -shr 1) } else { $c -shr 1 } }
            $script:TestCrcTable[$n] = $c
        }
    }
    [long] $crc = 0xFFFFFFFFL
    foreach ($b in $Bytes) { $crc = $script:TestCrcTable[($crc -bxor $b) -band 0xFF] -bxor ($crc -shr 8) }
    $crc -bxor 0xFFFFFFFFL
}
function ConvertTo-TestBigEndian([long] $v) { [byte[]] @((($v -shr 24) -band 255), (($v -shr 16) -band 255), (($v -shr 8) -band 255), ($v -band 255)) }
function New-TestPngChunk([string] $Type, [byte[]] $Data) {
    $body = [byte[]] ([Text.Encoding]::ASCII.GetBytes($Type) + $Data)
    [byte[]] ((ConvertTo-TestBigEndian $Data.Length) + $body + (ConvertTo-TestBigEndian (Get-TestCrc32 $body)))
}
# A valid 1-bit grayscale PNG of $w x $h pixels (all black).
function Get-TestPngBytes([int] $w, [int] $h) {
    $ihdr = [byte[]] ((ConvertTo-TestBigEndian $w) + (ConvertTo-TestBigEndian $h) + @(1, 0, 0, 0, 0))
    $raw = [byte[]]::new(([int][Math]::Ceiling($w / 8) + 1) * $h)
    $ms = [IO.MemoryStream]::new()
    $z = [IO.Compression.ZLibStream]::new($ms, [IO.Compression.CompressionLevel]::Optimal, $true)
    try { $z.Write($raw, 0, $raw.Length) } finally { $z.Dispose() }
    [byte[]] (@(0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A) + (New-TestPngChunk 'IHDR' $ihdr) + (New-TestPngChunk 'IDAT' $ms.ToArray()) + (New-TestPngChunk 'IEND' ([byte[]]::new(0))))
}
# SOI, APP0, SOF0 (8-bit, 3 components) with $h x $w, EOI.
function Get-TestJpegBytes([int] $w, [int] $h) {
    [byte[]] (@(0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x04, 0x4A, 0x46, 0xFF, 0xC0, 0x00, 0x11, 0x08, ($h -shr 8), ($h -band 255), ($w -shr 8), ($w -band 255), 0x03) + @(0) * 9 + @(0xFF, 0xD9))
}
function New-TestImage([string] $path, [int] $w, [int] $h, [string] $format = 'png') {
    $null = New-Item -ItemType Directory -Force (Split-Path $path)
    [IO.File]::WriteAllBytes($path, $(if ($format -ceq 'png') { Get-TestPngBytes $w $h } else { Get-TestJpegBytes $w $h }))
}
