param([string]$Server = "www.cloudflare.com", [ValidateRange(2,600)][int]$Seconds = 40)
$ErrorActionPreference = "Stop"
$tcp = [Net.Sockets.TcpClient]::new()
$tcp.ReceiveTimeout = 5000
$tcp.SendTimeout = 5000
try {
    $connect = $tcp.ConnectAsync($Server,443)
    if (!$connect.Wait(5000)) { throw "TCP connection timeout" }
    $tls = [Net.Security.SslStream]::new($tcp.GetStream(), $false)
    $tls.AuthenticateAsClient($Server)
    $reader = [IO.StreamReader]::new($tls, [Text.Encoding]::ASCII)
    $clock = [Diagnostics.Stopwatch]::StartNew()
    $count = 0
    do {
        $request = [Text.Encoding]::ASCII.GetBytes("HEAD / HTTP/1.1`r`nHost: $Server`r`nConnection: keep-alive`r`n`r`n")
        $tls.Write($request,0,$request.Length)
        $status = $reader.ReadLine()
        if ($status -notmatch '^HTTP/1\.[01] [1-5][0-9]{2}') { throw "Lost HTTP connection: $status" }
        do {
            $header = $reader.ReadLine()
            if ($null -eq $header) { throw "Peer disconnected" }
            if ($header -match '^Connection:\s*close') { throw "Server requested closure; choose a keep-alive endpoint" }
        } while ($header.Length)
        $count++
        Write-Host ("{0:N1}s {1} {2}" -f $clock.Elapsed.TotalSeconds,$tcp.Client.LocalEndPoint,$status)
        Start-Sleep -Milliseconds 750
    } while ($clock.Elapsed.TotalSeconds -lt $Seconds)
    Write-Host "PASS: $count responses on one TLS connection"
} catch {
    Write-Host "FAIL: $_"
    exit 1
} finally {
    $tcp.Dispose()
}
