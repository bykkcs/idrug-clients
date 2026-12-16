# Run from the portable or installed build with its VPN disconnected.
param([string]$ClientDirectory = $PSScriptRoot, [ValidateRange(0,60)][int]$OutageSeconds = 0)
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
    $address = [Net.Dns]::GetHostAddresses('idrug.pw') | Where-Object AddressFamily -eq InterNetwork | Select-Object -First 1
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
    $client = Start-Process $runtime -ArgumentList @('--connect',('"{0}"' -f $profile),'--include','idrug-split-probe.exe','--duration',([string](45+$OutageSeconds))) -WindowStyle Hidden -PassThru -RedirectStandardOutput $log
    $limit = [datetime]::UtcNow.AddSeconds(35)
    do {
        if ($client.HasExited -or $upstream.HasExited) { throw 'Could not start the test client or origin' }
        if ((Get-Content $log -Raw) -match '"phase":"connected"') { break }
        Start-Sleep -Milliseconds 150
    } while ([datetime]::UtcNow -lt $limit)
    if ((Get-Content $log -Raw) -notmatch '"phase":"connected"') { throw 'Tunnel readiness timeout' }
    function SelectedMarker {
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
    'selected_marker=pass'
    }
    function Head($tls,$reader) {
        $req = [Text.Encoding]::ASCII.GetBytes("HEAD / HTTP/1.1`r`nHost: idrug.pw`r`nConnection: keep-alive`r`n`r`n")
        $tls.Write($req,0,$req.Length)
        $line=$reader.ReadLine()
        if ($line -notmatch '^HTTP/1\.[01] [1-5][0-9]{2}') { throw 'Direct socket did not return HTTP' }
        do { $line=$reader.ReadLine(); if ($null -eq $line) { throw 'Direct socket closed' } } while ($line.Length)
    }
    function DirectUdpDns($sock) {
        try {
            $id = Get-Random -Minimum 1 -Maximum 65536
            $packet = [byte[]]@(($id -shr 8),($id -band 255),1,0,0,1,0,0,0,0,0,0,5,105,100,114,117,103,2,112,119,0,0,1,0,1)
            [void]$sock.Send($packet,$packet.Length)
            $from = [Net.IPEndPoint]::new([Net.IPAddress]::Any,0)
            $reply = $sock.Receive([ref]$from)
            return ($reply.Length -gt 12 -and $reply[0] -eq $packet[0] -and $reply[1] -eq $packet[1] -and ($reply[2] -band 128) -and ($reply[3] -band 15) -eq 0 -and ($reply[6] -or $reply[7]))
        } catch { return $false }
    }
    SelectedMarker
    $direct=[Net.Sockets.TcpClient]::new()
    $udp = [Net.Sockets.UdpClient]::new()
    $udp.Client.ReceiveTimeout=1800
    $udp.Connect('1.1.1.1',53)
    try {
        "direct_udp_dns_before=$(DirectUdpDns $udp)"
        if (!$direct.ConnectAsync($address,443).Wait(5000)) { throw 'Direct connect timeout' }
        $direct.ReceiveTimeout=5000
        $direct.SendTimeout=5000
        $tls=[Net.Security.SslStream]::new($direct.GetStream())
        $tls.AuthenticateAsClient('idrug.pw')
        $reader=[IO.StreamReader]::new($tls)
        Head $tls $reader
        "direct_before=pass source=$($direct.Client.LocalEndPoint.Address)"
        $hold = [Diagnostics.Stopwatch]::StartNew()
        $upstream.Kill()
        if (!$upstream.WaitForExit(3000)) { throw 'Upstream did not stop' }
        Head $tls $reader
        'same_direct_socket_during_upstream_outage=pass'
        "direct_udp_dns_during_outage=$(DirectUdpDns $udp)"
        & $app --noproxy '*' --resolve "idrug.pw:443:$address" --max-time 4 --silent --output NUL https://idrug.pw/
        if ($LASTEXITCODE -eq 0) { throw 'Selected app reached reachable external HTTPS target while upstream was down' }
        "selected_https_during_outage=blocked curl_exit=$LASTEXITCODE"
        $samples = 0
        while ($hold.Elapsed.TotalSeconds -lt $OutageSeconds) {
            Start-Sleep -Milliseconds 1100
            Head $tls $reader
            $samples++
        }
        "upstream_down_ms=$($hold.ElapsedMilliseconds) extra_direct_requests=$samples"
        $upstream = Start-Process $core -ArgumentList @('run','-config',('"{0}"' -f $fixture)) -WindowStyle Hidden -PassThru
        Start-Sleep -Milliseconds 400
        SelectedMarker
        $worker=@(Get-CimInstance Win32_Process -Filter "ParentProcessId=$($client.Id) AND Name='VpnBroker.exe'" | Where-Object CommandLine -Match '--profile-worker')
        if ($worker.Count -ne 1) { throw 'Cannot identify unique owned profile worker' }
        $children=@(Get-CimInstance Win32_Process -Filter "ParentProcessId=$($worker[0].ProcessId) AND Name='xray.exe'" | Where-Object { ($_.ExecutablePath -replace '^\\\\\?\\','') -eq (Resolve-Path $core).Path })
        if ($children.Count -ne 1) { throw 'Cannot identify unique owned Xray' }
        $victim = Get-Process -Id $children[0].ProcessId
        $repair = [Diagnostics.Stopwatch]::StartNew()
        $victim.Kill()
        if (!$victim.WaitForExit(3000)) { throw 'Kill failed' }
        'owned_profile_xray_killed=true'
        Head $tls $reader
        'same_direct_socket_after_kill=pass'
        "direct_udp_dns_after_kill=$(DirectUdpDns $udp)"
        Start-Sleep -Milliseconds 900
        SelectedMarker
        Head $tls $reader
        "selected_and_direct_verified_after_ms=$($repair.ElapsedMilliseconds)"
        'same_direct_socket_after_recovery=pass'
    } finally { $direct.Dispose(); $udp.Dispose() }

} finally {
    # The runtime deadline performs normal broker Stop and route cleanup.
    if ($client -and !$client.WaitForExit(65000)) { Write-Warning 'Client cleanup timeout; inspect iDrug before starting another test' }
    if ($upstream -and !$upstream.HasExited) { $upstream.Kill(); $upstream.WaitForExit() }
    $origin.Stop()
    $reserve.Stop()
    if (!$client -or $client.HasExited) { Remove-Item -LiteralPath $dir.FullName -Recurse -Force }
}
