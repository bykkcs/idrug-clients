# Run from the portable or installed build with its VPN disconnected.
param([Parameter(Mandatory)][string]$ClientDirectory, [switch]$UpstreamOnly)
$ErrorActionPreference = 'Stop'
$runtime = Join-Path $ClientDirectory 'idrug-runtime.exe'
$core = Join-Path $ClientDirectory 'cores\xray.exe'
if (!(Test-Path $runtime) -or !(Test-Path $core)) { throw 'Set -ClientDirectory to the extracted iDrug build' }
if (Get-NetRoute -AddressFamily IPv4 -DestinationPrefix '0.0.0.0/1','128.0.0.0/1' -ErrorAction SilentlyContinue) { throw 'Disconnect the active VPN before testing' }
$dir = New-Item -ItemType Directory -Path (Join-Path $env:TEMP ('idrug-split-' + [guid]::NewGuid()))
function Listener {
    $s = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback,0)
    $s.Start()
    return $s
}
$reserve = Listener
try {
    $port = $reserve.LocalEndpoint.Port
    $reserve.Stop()
    $profile = Join-Path $dir.FullName 'profile.txt'
    $log = Join-Path $dir.FullName 'client.log'

    "socks5://127.0.0.1:$port" | Set-Content -Encoding ASCII $profile
    function Origin { Start-Process (Join-Path $PSScriptRoot 'origin.exe') -ArgumentList "$port" -WindowStyle Hidden -PassThru }
    $upstream = Origin
    $client = Start-Process $runtime -ArgumentList @('--connect',('"{0}"' -f $profile),'--include','selected-game.exe','--duration','45') -WindowStyle Hidden -PassThru -RedirectStandardOutput $log
    $limit = [datetime]::UtcNow.AddSeconds(35)
    do {
        if ($client.HasExited -or $upstream.HasExited) { throw 'Could not start the test client or origin' }
        if ((Get-Content $log -Raw) -match '"phase":"connected"') { break }
        Start-Sleep -Milliseconds 150
    } while ([datetime]::UtcNow -lt $limit)
    if ((Get-Content $log -Raw) -notmatch '"phase":"connected"') { throw 'Tunnel readiness timeout' }

    function stamp($event) { "$([DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()) $event" }
    $probes = @()
    foreach ($role in @('direct','selected')){
        $pr=Start-Process (Join-Path $PSScriptRoot "$role-game.exe") -ArgumentList $role -RedirectStandardOutput (Join-Path $PSScriptRoot "$role.txt") -PassThru -WindowStyle Hidden
        $probes += $pr
    }
    Start-Sleep -Seconds 5
    if (!(Select-String 'ok:' (Join-Path $PSScriptRoot 'selected.txt') -Quiet)){throw 'No baseline selected replies'}
    $upstream.Kill();$upstream.WaitForExit();stamp 'upstream_down'
    Start-Sleep -Seconds 4
    $upstream = Origin
    stamp 'upstream_restart'
    Start-Sleep -Seconds 6
    if (!$UpstreamOnly) {
        $worker=@(Get-CimInstance Win32_Process -Filter "ParentProcessId=$($client.Id) AND Name='VpnBroker.exe'" | Where-Object CommandLine -Match '--profile-worker')
        if ($worker.Count -ne 1) { throw 'Cannot identify unique owned profile worker' }
        $children=@(Get-CimInstance Win32_Process -Filter "ParentProcessId=$($worker[0].ProcessId) AND Name='xray.exe'" | Where-Object { ($_.ExecutablePath -replace '^\\\\\?\\','') -eq (Resolve-Path $core).Path })
        if ($children.Count -ne 1) { throw 'Cannot identify unique owned Xray' }
        $victim = Get-Process -Id $children[0].ProcessId
        $victim.Kill()
        if (!$victim.WaitForExit(3000)) { throw 'Kill failed' }

        stamp 'profile_killed'
    }
    Start-Sleep -Seconds 13
    foreach ($process in $probes) {
        if (!$process.WaitForExit(10000)) { throw 'Probe failed to finish' }
    }
    $direct = @(Get-Content (Join-Path $PSScriptRoot 'direct.txt') | Select-Object -Skip 1)
    $selected = @(Get-Content (Join-Path $PSScriptRoot 'selected.txt') | Select-Object -Skip 1)
    if ($direct.Count -ne 55 -or $selected.Count -ne 55) { throw 'Incomplete UDP samples' }
    if (@($direct | Where-Object { $_ -notmatch ' ok$' }).Count) { throw 'Direct UDP loss detected' }
    $tail = $selected | Select-Object -Last 8
    if (@($tail | Where-Object { $_ -notmatch ' ok:' }).Count) { throw 'Selected UDP did not recover for eight consecutive samples' }
    'PASS uninterrupted Direct UDP and stable selected UDP recovery'
} finally {
    if($client){$null=$client.WaitForExit(65000)}
    if($upstream -and !$upstream.HasExited){$upstream.Kill();$upstream.WaitForExit()}

    $reserve.Stop()
    if(!$client -or $client.HasExited){Remove-Item -LiteralPath $dir.FullName -Recurse -Force}
}
