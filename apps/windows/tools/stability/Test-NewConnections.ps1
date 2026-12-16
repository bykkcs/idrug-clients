param([string]$Server = "www.cloudflare.com", [int]$Samples = 10)
$ErrorActionPreference = "Stop"
for ($i = 0; $i -lt $Samples; $i++) {
    $ips = Resolve-DnsName -Name $Server -Type A -DnsOnly -ErrorAction Stop
    $ip = ($ips | Where-Object IPAddress | Select-Object -First 1).IPAddress
    if (!$ip) { throw "No A record for $Server" }
    $tcp = [Net.Sockets.TcpClient]::new()
    try {
        if (!$tcp.ConnectAsync([string]$ip,443).Wait(4000)) { throw "TCP connect timeout" }
        Write-Host ("{0:T} DNS resolved, TCP connected to {1}" -f (Get-Date),$ip)
    } finally { $tcp.Dispose() }
    Start-Sleep -Seconds 1
}
