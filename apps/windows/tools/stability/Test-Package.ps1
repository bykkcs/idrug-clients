$ErrorActionPreference = "Stop"
$root = $PSScriptRoot
$hashes = Get-Content -Raw (Join-Path $root 'sha256.json') | ConvertFrom-Json
foreach ($file in $hashes.PSObject.Properties) {
    $actual = (Get-FileHash -Algorithm SHA256 -LiteralPath (Join-Path $root $file.Name)).Hash
    if ($actual -ne $file.Value) { throw "Checksum mismatch: $($file.Name)" }
}
Write-Host "PASS: all packaged binaries and core data match the build"
