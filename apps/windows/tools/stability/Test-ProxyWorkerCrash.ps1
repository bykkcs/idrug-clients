param([Parameter(Mandatory=$true)][string]$Core, [string]$RemoteHost)
$ErrorActionPreference = 'Stop'
# Independent Windows sockets, no adapter, no changes to Windows proxy settings.
function Test-Stream($client, $server) {
    $client.GetStream().WriteByte(42)
    if ($server.GetStream().ReadByte() -ne 42) { throw 'Direct stream interrupted' }
}
function New-LoopbackListener {
    $listener = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
    $listener.Start()
    return $listener
}
function Test-RemoteStream($stream, $reader, $hostname) {
    $bytes = [Text.Encoding]::ASCII.GetBytes("HEAD / HTTP/1.1`r`nHost: $hostname`r`nConnection: keep-alive`r`n`r`n")
    $stream.Write($bytes,0,$bytes.Length)
    $status = $reader.ReadLine()
    if ($status -notmatch '^HTTP/1\.[01] [1-5][0-9]{2}') { throw 'Remote HTTP response missing' }
    do {
        $line = $reader.ReadLine()
        if ($null -eq $line) { throw 'Remote connection closed during headers' }
    } while ($line.Length -gt 0)
}
$echo = New-LoopbackListener
$direct = [Net.Sockets.TcpClient]::new('127.0.0.1', $echo.LocalEndpoint.Port)
$peer = $echo.AcceptTcpClient()
$peer.ReceiveTimeout = 3000
$reservation = New-LoopbackListener
$port = $reservation.LocalEndpoint.Port
$reservation.Stop()
$file = Join-Path ([IO.Path]::GetTempPath()) (([guid]::NewGuid().ToString()) + '.json')
try {
    @{inbounds=@(@{listen='127.0.0.1';port=$port;protocol='socks';settings=@{auth='noauth'}});outbounds=@(@{protocol='freedom'})} |
        ConvertTo-Json -Depth 6 | Set-Content -Encoding ASCII $file
    $worker = Start-Process -FilePath $Core -ArgumentList @('run','-format','json','-config',('"{0}"' -f $file)) -PassThru -WindowStyle Hidden
    $limit = [datetime]::UtcNow.AddSeconds(8)
    do {
        if ($worker.HasExited) { throw 'Xray exited before readiness' }
        try { $proxy = [Net.Sockets.TcpClient]::new('127.0.0.1',$port); break } catch { Start-Sleep -Milliseconds 50 }
    } while ([datetime]::UtcNow -lt $limit)
    if (!$proxy) { throw 'Proxy readiness timeout' }
    $proxy.ReceiveTimeout = 3000
    $stream = $proxy.GetStream()
    $stream.Write([byte[]](5,1,0),0,3)
    if ($stream.ReadByte() -ne 5 -or $stream.ReadByte() -ne 0) { throw 'SOCKS handshake failed' }
    Test-Stream $direct $peer
    if ($RemoteHost) {
        $remote = [Net.Sockets.TcpClient]::new($RemoteHost,443)
        $remote.ReceiveTimeout = 6000
        $remote.SendTimeout = 6000
        $source = $remote.Client.LocalEndPoint.Address.ToString()
        $iface = Get-NetIPAddress -IPAddress $source -ErrorAction Stop
        if (!((Get-NetAdapter -Physical).ifIndex -contains $iface.InterfaceIndex)) { throw 'Remote stream did not bind a physical adapter' }
        $tls = [Net.Security.SslStream]::new($remote.GetStream())
        $tls.AuthenticateAsClient($RemoteHost)
        $reader = [IO.StreamReader]::new($tls)
        Test-RemoteStream $tls $reader $RemoteHost
    }
    $worker.Kill()
    if (!$worker.WaitForExit(3000)) { throw 'Xray still running' }
    Test-Stream $direct $peer
    if ($RemoteHost) {
        Test-RemoteStream $tls $reader $RemoteHost
        $dnsServers = @(Get-DnsClientServerAddress -InterfaceIndex $iface.InterfaceIndex -AddressFamily IPv4 | ForEach-Object { $_.ServerAddresses })
        if (!$dnsServers.Count) { throw 'No configured physical IPv4 DNS resolver' }
        $addresses = @(Resolve-DnsName -Name $RemoteHost -Type A -DnsOnly -Server $dnsServers[0] -ErrorAction Stop | Where-Object IPAddress)
        if (!$addresses.Count) { throw 'Physical resolver returned no A record' }
        'PASS: physical interface DNS server returned an A record after Xray termination'
        'PASS: second HTTPS request used the same physical Windows TCP/TLS stream after Xray termination'
    }
    $unexpected = $null
    try { $unexpected = [Net.Sockets.TcpClient]::new('127.0.0.1',$port) } catch [Net.Sockets.SocketException] {}
    if ($unexpected) { $unexpected.Dispose(); throw 'SOCKS port still open' }
    'PASS: existing direct loopback TCP stream survived Xray termination; SOCKS listener closed'
} finally {
    if ($worker -and !$worker.HasExited) { $worker.Kill(); $worker.WaitForExit() }
    if ($remote) { $remote.Dispose() }
    if ($proxy) { $proxy.Dispose() }
    $direct.Dispose()
    $peer.Dispose()
    $echo.Stop()
    Remove-Item -LiteralPath $file
}
