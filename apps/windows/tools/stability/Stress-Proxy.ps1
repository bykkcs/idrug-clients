param([ValidateRange(1,500)][int]$Cycles=20,[Parameter(Mandatory)][string]$Build)
$ErrorActionPreference='Stop'
for($i=1;$i -le $Cycles;$i++){
  $timer=[Diagnostics.Stopwatch]::StartNew()
  & (Join-Path $PSScriptRoot 'Test-ProfileWorker.ps1') -Build $Build
  "cycle=$i passed elapsed_ms=$($timer.ElapsedMilliseconds)"
}
