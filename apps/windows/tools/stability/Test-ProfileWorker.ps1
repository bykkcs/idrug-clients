param([Parameter(Mandatory)][string]$Build)
$ErrorActionPreference='Stop'
$dir=New-Item -ItemType Directory (Join-Path $env:TEMP ('idrug-qa-'+[guid]::NewGuid()))
function Listen { $l=[Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback,0);$l.Start();return $l }
function Exact($s,$n){$b=New-Object byte[] $n;$i=0;while($i -lt $n){$k=$s.Read($b,$i,$n-$i);if(!$k){throw 'unexpected EOF'};$i+=$k};return ,$b}
$l=Listen
$res=Listen
$port=$res.LocalEndpoint.Port
$res.Stop()
try {
  $cfg=Join-Path $dir.FullName 'local.json'
  @{inbounds=@(@{listen='127.0.0.1';port=$port;protocol='socks'});outbounds=@(@{protocol='blackhole';tag='deny'},@{protocol='freedom';tag='local'});routing=@{rules=@(@{type='field';ip=@('127.0.0.1');port=[string]$l.LocalEndpoint.Port;outboundTag='local'})}} | ConvertTo-Json -Depth 9 | Set-Content -Encoding ASCII $cfg
  $broker=Start-Process (Join-Path $Build 'cores\VpnBroker.exe') -ArgumentList @('--profile-worker',('"{0}"' -f $cfg)) -PassThru -WindowStyle Hidden
  $until=[datetime]::UtcNow.AddSeconds(10)
  do {if($broker.HasExited){throw "broker exited $($broker.ExitCode)"};try{$c=[Net.Sockets.TcpClient]::new('127.0.0.1',$port);break}catch{Start-Sleep -Milliseconds 50}}while([datetime]::UtcNow -lt $until)
  if(!$c){throw 'readiness timeout'}
  $s=$c.GetStream();$s.ReadTimeout=2500
  $s.Write([byte[]](5,1,0),0,3);$b=Exact $s 2;if($b[0] -ne 5 -or $b[1] -ne 0){throw 'auth'}
  $p=$l.LocalEndpoint.Port;$s.Write([byte[]](5,1,0,1,127,0,0,1,($p -shr 8),($p -band 255)),0,10)
  $b=Exact $s 10;if($b[1] -ne 0){throw 'connect denied'}
  $peer=$l.AcceptTcpClient();$peer.ReceiveTimeout=2500
  $s.WriteByte(77);if($peer.GetStream().ReadByte() -ne 77){throw 'missing proxy data'}
  $core=@(Get-CimInstance Win32_Process -Filter "ParentProcessId=$($broker.Id) AND Name='xray.exe'")
  if($core.Count -ne 1){throw 'child ownership ambiguous'}
  $owned=Get-Process -Id $core[0].ProcessId
  $broker.Kill();$broker.WaitForExit()
  if(!$owned.WaitForExit(3000)){throw 'worker survived broker crash'}
  'PASS actual broker launched pinned Xray, SOCKS carried marker, owned Xray exited on broker crash'
}finally{if($broker -and !$broker.HasExited){$broker.Kill();$broker.WaitForExit()};if($peer){$peer.Close()};if($c){$c.Close()};$l.Stop();Remove-Item -LiteralPath $dir.FullName -Recurse -Force}
