param([switch]$Watch, [switch]$BenchmarkNetsh, [switch]$Summary)
$ErrorActionPreference = 'Stop'
$directory = Join-Path $env:APPDATA 'idrug-connections-rust'
$journal = Join-Path $directory 'runtime.ndjson'
$timing = Join-Path $directory 'zedsecure-timing.log'
$hevTiming = Join-Path $directory 'zedsecure-hev-timing.log'
$last = $null

if ($BenchmarkNetsh) {
    $commands = [IO.Path]::GetTempFileName()
    try {
        1..8 | ForEach-Object { 'interface ipv4 show interfaces' } |
            Set-Content -LiteralPath $commands -Encoding Ascii
        1..3 | ForEach-Object {
            $separate = Measure-Command {
                1..8 | ForEach-Object { netsh interface ipv4 show interfaces | Out-Null }
            }
            $batch = Measure-Command { netsh -f $commands | Out-Null }
            'Read-only netsh benchmark: separate={0:N0} ms, batch={1:N0} ms' -f
                $separate.TotalMilliseconds, $batch.TotalMilliseconds
        }
    } finally {
        Remove-Item -LiteralPath $commands
    }
}

do {
    $events = @(Get-Content -LiteralPath $journal -Tail 400 | ForEach-Object {
        try { ConvertFrom-Json -InputObject $_ } catch {}
    })
    if ($Summary) {
        $pending = @{}
        $samples = foreach ($event in $events) {
            if ($event.event -ne 'phase') { continue }
            $phase = $event.fields.phase
            $key = '{0}/{1}' -f $event.pid, $event.fields.generation
            if ($phase -in @('preparing', 'stopping')) {
                $pending[$key] = $event
            } elseif ($phase -in @('connected', 'failed', 'idle') -and $pending.ContainsKey($key)) {
                $start = $pending[$key]
                $pending.Remove($key)
                [pscustomobject]@{
                    PID = $event.pid
                    Attempt = $event.fields.generation
                    Operation = if ($start.fields.phase -eq 'stopping') { 'disconnect' } else { 'connect' }
                    Result = $phase
                    ElapsedMs = [long]$event.utc_ms - [long]$start.utc_ms
                }
            }
        }
        $latestPid = ($events | Where-Object { $_.event -eq 'session_started' } | Select-Object -Last 1).pid
        $samples | Where-Object { $_.PID -eq $latestPid } | Format-Table -AutoSize | Out-Host
    }
    $finished = $events | Where-Object {
        $_.event -eq 'phase' -and $_.fields.phase -in @('connected', 'failed')
    } | Select-Object -Last 1
    if ($finished -and $finished.utc_ms -ne $last) {
        $last = $finished.utc_ms
        $started = $events | Where-Object {
            $_.pid -eq $finished.pid -and $_.event -eq 'phase' -and
            $_.fields.generation -eq $finished.fields.generation -and
            $_.fields.phase -eq 'preparing' -and $_.utc_ms -le $last
        } | Select-Object -Last 1
        if ($started) {
            $begin = [long]$started.utc_ms
            "Attempt {0} ({1}): {2} ms" -f $finished.fields.generation, $finished.fields.phase, ($last - $begin)
            if (Test-Path -LiteralPath $timing) {
                Get-Content -LiteralPath $timing -Tail 40 | Where-Object {
                    $_ -match '^(\d+) stopMs=\d+ importMs=\d+ startMs=\d+ state=\w+( mode=\w+)?$' -and
                    [long]$Matches[1] -ge $begin -and [long]$Matches[1] -le $last
                } | Select-Object -Last 1
            }
            if (Test-Path -LiteralPath $hevTiming) {
                Get-Content -LiteralPath $hevTiming -Tail 24
            }
            $milestones = @(Get-Process -Name ZedSecure,xray,hev-socks5-tunnel,zeptun -ErrorAction SilentlyContinue | ForEach-Object {
                try {
                    $time = ([DateTimeOffset]$_.StartTime).ToUnixTimeMilliseconds()
                    if ($time -ge $begin -and $time -le $last) {
                        [pscustomobject]@{ Process = $_.ProcessName; PID = $_.Id; OffsetMs = $time - $begin }
                    }
                } catch {}
            })
            if ($milestones.Count) {
                'Live process candidates, matched by time only:'
                $milestones | Sort-Object OffsetMs | Format-Table -AutoSize | Out-Host
            }
            Get-NetAdapter -Name ZedSecure -ErrorAction SilentlyContinue |
                Select-Object Name, Status | Format-Table -AutoSize | Out-Host
        }
    }
    if ($Watch) { Start-Sleep -Milliseconds 300 }
} while ($Watch)
