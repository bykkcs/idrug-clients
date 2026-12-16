param([ValidateRange(1,500)][int]$Cycles=20)
$ErrorActionPreference='Stop'
$build=(Resolve-Path (Join-Path $PSScriptRoot '..\iDRUG-0.3.8-Byp-windows-x64')).Path
$log=Join-Path $PSScriptRoot ('stress-'+[guid]::NewGuid()+'.txt')
Start-Transcript -Path $log
try {
    & (Join-Path $build 'idrug-runtime.exe') --split-self-test
    if($LASTEXITCODE){throw 'Split self-test failed'}
    & (Join-Path $PSScriptRoot 'zeltun.test.exe') --exact relay::tests_stress::test_phase4_stress_relay_500_streams --nocapture
    if($LASTEXITCODE){throw 'Relay stress failed'}
    & (Join-Path $PSScriptRoot 'Stress-Proxy.ps1') -Cycles $Cycles -Build $build
    & (Join-Path $PSScriptRoot 'Test-ZeltunSelection.ps1') -ClientDirectory $build
    & (Join-Path $PSScriptRoot 'Test-ZeltunWorkerFailure.ps1') -ClientDirectory $build -OutageSeconds 20
    & (Join-Path $PSScriptRoot 'udp\Test-Game.ps1') -ClientDirectory $build
    & (Join-Path $PSScriptRoot 'udp\Test-Game.ps1') -ClientDirectory $build -UpstreamOnly
} finally { Stop-Transcript }
