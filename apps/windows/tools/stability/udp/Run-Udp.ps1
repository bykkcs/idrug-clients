param([ValidateSet("loss-only","restart-core","silence")][string]$Scenario=$env:IDRUG_AUDIT_SCENARIO,[string]$LabBin=$env:IDRUG_AUDIT_BIN)
$ErrorActionPreference="Stop"
[Console]::OutputEncoding=[Text.UTF8Encoding]::new()
$install=$env:IDRUG_TEST_BUILD
if(!$install -or $env:IDRUG_TEST_XRAY_SHA -notmatch '^[a-f0-9]{64}$'){throw "Expected a staged build and a pinned Xray hash"}
$env:IDRUG_TEST_CORE_DIR=Join-Path $install "cores"
if((Get-FileHash (Join-Path $env:IDRUG_TEST_CORE_DIR 'xray.exe')).Hash -ne $env:IDRUG_TEST_XRAY_SHA){throw 'Core version differs'}
$root=Join-Path ([System.IO.Path]::GetTempPath()) ("iDrug-аудит-" + [guid]::NewGuid().ToString('N'))
[void](New-Item $root -ItemType Directory)
$env:TMP=$root
$env:TEMP=$root
$env:APPDATA=$root
$env:LOCALAPPDATA=$root
try {
 Copy-Item -LiteralPath (Join-Path $LabBin 'udp-lab.exe'),(Join-Path $LabBin 'origin.exe') -Destination $root
 Set-Location $root
 & "$root\udp-lab.exe" $Scenario
 if($LASTEXITCODE -ne 0){throw "lab failed"}
}finally{
 Set-Location ([System.IO.Path]::GetDirectoryName($root))
 Remove-Item -LiteralPath $root -Force -Recurse
}
