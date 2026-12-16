#Requires -Version 5.1
# Only a motion-lab build can produce the trace. No account, tray or tunnel.
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Desktop,
    [ValidateSet('auto', 'dx12', 'software')][string]$Backend = 'auto',
    [ValidateRange(1, 25)][int]$Runs = 1,
    [ValidateRange(1, 10)][int]$Rounds = 1,
    [ValidateRange(6, 2000)][int]$Locations = 6,
    [string]$Resources,
    [string]$Report
)
$ErrorActionPreference = 'Stop'
$source = (Resolve-Path -LiteralPath $Desktop).ProviderPath
if ($Report -and (Test-Path -LiteralPath $Report)) { throw "Report already exists: $Report" }
if ($Resources -and (Test-Path -LiteralPath $Resources)) { throw "Resource report already exists: $Resources" }
$measurements = [Collections.Generic.List[object]]::new()
$expected = 'idle select expand collapse settings switch-off switch-on gaming retarget locations modal-in modal-out toast-in toast-out starting ready offline settled'
$steps = $expected.Split(' ').Count
$expected = (@($expected) * $Rounds) -join ' '

function Get-MotionPercentile([double[]]$Samples, [double]$Fraction) {
    if (!$Samples.Count) { return $null }
    $i = [int][Math]::Ceiling($Samples.Count * $Fraction) - 1
    return [Math]::Round($Samples[$i], 2)
}

function Invoke-MotionFixture([int]$Number) {
    $root = Join-Path ([IO.Path]::GetTempPath()) ('idrug-motion-' + [guid]::NewGuid().ToString('N'))
    [void](New-Item $root -ItemType Directory)
    $proc = $null
    try {
        $exe = Join-Path $root 'idrug-desktop.exe'
        Copy-Item -LiteralPath $source -Destination $exe
        if ((Get-FileHash $exe).Hash -ne (Get-FileHash $source).Hash) { throw 'Copy mismatch' }
        $start = [Diagnostics.ProcessStartInfo]::new()
        $start.FileName = $exe
        $start.WorkingDirectory = $root
        $start.UseShellExecute = $false
        $start.RedirectStandardError = $true
        $start.Arguments = '--safe-mode --visual-fixture --animate-fixture --fixture-state idle --motion-lab --capture trace.png'
        $start.Arguments += " --motion-rounds $Rounds --motion-locations $Locations"
        foreach ($key in 'TEMP','TMP','APPDATA','LOCALAPPDATA') { $start.EnvironmentVariables[$key] = $root }
        foreach ($key in 'ICED_BACKEND','WGPU_BACKEND','ICED_PRESENT_MODE') {
            $start.EnvironmentVariables.Remove($key)
        }
        if ($Backend -eq 'software') { $start.EnvironmentVariables['ICED_BACKEND'] = 'tiny-skia' }
        if ($Backend -eq 'dx12') { $start.EnvironmentVariables['WGPU_BACKEND'] = 'dx12' }

        $proc = [Diagnostics.Process]::Start($start)
        $watch = [Diagnostics.Stopwatch]::StartNew()
        $errors = $proc.StandardError.ReadToEndAsync()
        $limit = 60000 + ($Rounds - 1) * 20000
        $wait = if ($Resources) { 250 } else { $limit }
        while (!$proc.WaitForExit($wait)) {
            if ($watch.ElapsedMilliseconds -ge $limit) { throw 'Motion fixture timed out' }
            if ($Resources) {
                try {
                    $proc.Refresh()
                    $measurements.Add([pscustomobject]@{
                        Run = $Number
                        ElapsedMs = $watch.ElapsedMilliseconds
                        CpuMs = $proc.TotalProcessorTime.TotalMilliseconds
                        PrivateBytes = $proc.PrivateMemorySize64
                        WorkingSetBytes = $proc.WorkingSet64
                        Handles = $proc.HandleCount
                        Threads = $proc.Threads.Count
                    })
                } catch {
                    if (!$proc.HasExited) { throw }
                }
            }
        }
        if ($proc.ExitCode -ne 0) { throw "Motion test failed ($($proc.ExitCode)) $($errors.Result)" }
        $path = Join-Path $root 'trace.motion.json'
        if (!(Test-Path -LiteralPath $path -PathType Leaf)) { throw 'Use an executable built with --features motion-lab' }
        $trace = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json
        $info = Get-Content -LiteralPath (Join-Path $root 'trace.renderer.json') -Raw | ConvertFrom-Json
        if (($trace.name -join ' ') -ne $expected) { throw 'Motion scenario did not finish' }
        if ($Backend -eq 'dx12' -and $info.backend -ne 'Dx12') { throw 'Requested Dx12 renderer unavailable' }
        if ($Backend -eq 'software' -and $info.backend -ne 'tiny-skia') { throw 'Requested tiny-skia renderer unavailable' }
        $index = 0
        foreach ($step in $trace) {
            $times = @($step.frames_us)
            if ($step.name -ne 'retarget' -and !$times.Count) { throw "No frame for $($step.name)" }
            if ($step.name -in 'idle','settled') {
                $tail = @($times | Where-Object { $_ -gt $step.duration_us / 2 })
                if ($tail.Count -gt 3) { throw "Unexpected idle redraws: $($step.name)" }
            } elseif ($step.name -ne 'retarget' -and $times.Count -lt 2) {
                throw "Transition skipped: $($step.name)"
            }
            $gaps = @(for ($i = 1; $i -lt $times.Count; $i++) {
                if ($times[$i] -lt $times[$i - 1]) { throw 'Frame clock went backwards' }
                ($times[$i] - $times[$i - 1]) / 1000.0
            })
            $gaps = @($gaps | Sort-Object)
            [pscustomobject]@{
                Run = $Number
                Round = 1 + [Math]::Floor($index / $steps)
                Locations = $Locations
                Renderer = $info.backend
                Action = $step.name
                Frames = $times.Count
                MedianMs = Get-MotionPercentile $gaps 0.50
                P95Ms = Get-MotionPercentile $gaps 0.95
                MaxMs = Get-MotionPercentile $gaps 1
                FirstMs = $(if ($times.Count) { [Math]::Round($times[0] / 1000, 2) })
                LastMs = $(if ($times.Count) { [Math]::Round($times[-1] / 1000, 2) })
            }
            $index++
        }
    } finally {
        if ($proc) {
            if (!$proc.HasExited -and $proc.MainModule.FileName -eq $exe) {
                $proc.Kill()
                $proc.WaitForExit()
            }
            $proc.Dispose()
        }
        Remove-Item -LiteralPath $root -Recurse -Force
    }
}
$rows = @(for ($i = 1; $i -le $Runs; $i++) { Invoke-MotionFixture $i })
if ($Report) { $rows | ConvertTo-Json | Out-File -LiteralPath $Report -NoClobber -Encoding utf8 }
if ($Resources) { $measurements | ConvertTo-Json | Out-File -LiteralPath $Resources -NoClobber -Encoding utf8 }
$rows
