# Run from the portable or installed build with its VPN disconnected.
param([string]$ClientDirectory = $PSScriptRoot)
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
$origin = Listener
$reserve = Listener
try {
    $port = $reserve.LocalEndpoint.Port
    $reserve.Stop()
    $profile = Join-Path $dir.FullName 'profile.txt'
    $fixture = Join-Path $dir.FullName 'fixture.json'
    $log = Join-Path $dir.FullName 'client.log'
    $body = Join-Path $dir.FullName 'body'
    $app = Join-Path $dir.FullName 'idrug-split-probe.exe'
    Copy-Item "$env:SystemRoot\System32\curl.exe" $app
    "socks5://127.0.0.1:$port" | Set-Content -Encoding ASCII $profile
    @{inbounds=@(@{protocol='socks';listen='127.0.0.1';port=$port;settings=@{auth='noauth'}});outbounds=@(@{protocol='freedom';settings=@{redirect="127.0.0.1:$($origin.LocalEndpoint.Port)"}});log=@{loglevel='none'}} |
        ConvertTo-Json -Depth 8 | Set-Content -Encoding ASCII $fixture
    $upstream = Start-Process $core -ArgumentList @('run','-config',('"{0}"' -f $fixture)) -WindowStyle Hidden -PassThru
    $client = Start-Process $runtime -ArgumentList @('--connect',('"{0}"' -f $profile),'--include','idrug-split-probe.exe','--duration','40') -WindowStyle Hidden -PassThru -RedirectStandardOutput $log
    $limit = [datetime]::UtcNow.AddSeconds(35)
    do {
        if ($client.HasExited -or $upstream.HasExited) { throw 'Could not start the test client or origin' }
        if ((Get-Content $log -Raw) -match '"phase":"connected"') { break }
        Start-Sleep -Milliseconds 150
    } while ([datetime]::UtcNow -lt $limit)
    if ((Get-Content $log -Raw) -notmatch '"phase":"connected"') { throw 'Tunnel readiness timeout' }
    $probe = Start-Process $app -ArgumentList @('--noproxy','*','--max-time','6','-s','-o',('"{0}"' -f $body),'http://192.0.2.1/idrug-selected') -PassThru -WindowStyle Hidden
    $accept = $origin.AcceptTcpClientAsync()
    $end = [datetime]::UtcNow.AddSeconds(8)
    $marker = [guid]::NewGuid().ToString()
    while ([datetime]::UtcNow -lt $end) {
        if (!$accept.Wait(500)) { continue }
        $peer = $accept.Result
        try {
            $peer.ReceiveTimeout = 1500
            $stream = $peer.GetStream()
            $buf = New-Object byte[] 2048
            $n = $stream.Read($buf,0,$buf.Length)
            if ([Text.Encoding]::ASCII.GetString($buf,0,$n).StartsWith('GET /idrug-selected ')) {
                $reply = [Text.Encoding]::ASCII.GetBytes("HTTP/1.1 200 OK`r`nContent-Length: $($marker.Length)`r`nConnection: close`r`n`r`n$marker")
                $stream.Write($reply,0,$reply.Length)
                break
            }
        } catch [IO.IOException] {} finally { $peer.Dispose() }
        $accept = $origin.AcceptTcpClientAsync()
    }
    if (!$probe.WaitForExit(7000) -or $probe.ExitCode -ne 0 -or (Get-Content $body -Raw) -ne $marker) { throw 'Selected EXE did not reach the controlled origin through Xray' }
    'PASS: selected EXE reached controlled origin via iDrug and Xray'
} finally {
    # The runtime deadline performs normal broker Stop and route cleanup.
    if ($client -and !$client.WaitForExit(65000)) { Write-Warning 'Client cleanup timeout; inspect iDrug before starting another test' }
    if ($upstream -and !$upstream.HasExited) { $upstream.Kill(); $upstream.WaitForExit() }
    $origin.Stop()
    $reserve.Stop()
    if (!$client -or $client.HasExited) { Remove-Item -LiteralPath $dir.FullName -Recurse -Force }
}
