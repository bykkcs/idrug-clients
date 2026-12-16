# Called by test-installer-files.py with the hash of a test-only NSIS binary.
[Console]::OutputEncoding = [Text.UTF8Encoding]::new()
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
if ($env:IDRUG_TEST_HASH -notmatch '^[a-f0-9]{64}$') { throw 'No test harness supplied' }
$base = Join-Path ([IO.Path]::GetTempPath()) ('iDrug-install-test-' + [guid]::NewGuid().ToString('N'))
$files = Get-Content -LiteralPath $env:IDRUG_TEST_MANIFEST -Raw -Encoding UTF8 | ConvertFrom-Json
$checks = [Collections.Generic.List[string]]::new()
$bin = Join-Path $base 'scratch-check.exe'
$dest = Join-Path $base 'Проверка iDRUG Connections Runtime Test'

function RequireStep([bool]$ok,[string]$name){
 if(!$ok){throw "failed $name"}
 [Console]::Error.WriteLine($name)
 $checks.Add($name)
}
function RunTest([int]$expected,[string]$name,[IDisposable]$release=$null){
 if((Get-FileHash -LiteralPath $bin).Hash -ne $env:IDRUG_TEST_HASH){throw 'Unexpected file'}
 $proc=Start-Process -FilePath $bin -ArgumentList '/S' -WorkingDirectory $base -WindowStyle Hidden -PassThru
 try{
  if($null -ne $release){
    try {RequireStep (!$proc.WaitForExit(2200)) 'installer waits for temporary lock'} finally {$release.Dispose()}
  }
  if (!$proc.WaitForExit(60000)) {
     if (!$proc.HasExited -and $proc.MainModule.FileName -eq $bin) { $proc.Kill(); $proc.WaitForExit() }
     throw 'Test timed out'
  }
  RequireStep ($proc.ExitCode -eq $expected) "$name exit=$($proc.ExitCode)"
 }finally{$proc.Dispose()}
}
function Digest([string]$path){
  return (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash
}
function ValidateFiles([string]$folder,[string]$label){
 $n=0
 foreach($file in $files.psobject.Properties){
   if((Digest (Join-Path $folder $file.Name)) -ne $file.Value){throw "Differs $($file.Name)"}
   $n++
 }
 RequireStep ($n -gt 0) "$label verified $n"
}
function GetSnapshot(){
 $map=[ordered]@{}
 foreach($file in Get-ChildItem -LiteralPath $dest -Recurse -File | Sort-Object FullName){
   $map[$file.FullName.Substring($dest.Length)] = Digest $file.FullName
 }
 return $map|ConvertTo-Json -Compress
}
function TestLegacyExit(){
 # Do not supply any network binaries. 0.3.16 reads networkPolicy before
 # creating its actor. A split policy disables even passive adapter preparation.
 [void][IO.Directory]::CreateDirectory((Join-Path $dest 'cores'))
 [IO.File]::WriteAllText((Join-Path $dest 'native-install.marker'),'0.3.16')
 $image=Join-Path $dest 'idrug-desktop.exe'
 $other=Join-Path $base 'other'
 $otherImage=Join-Path $other 'idrug-desktop.exe'
 [void][IO.Directory]::CreateDirectory((Join-Path $other 'cores'))
 $oldHash='76da12e5dfe1e1339b940df8bbfb89997b9e91b97c079f8b4f50509841927194'
 foreach($scratch in @($base,$other)){
   $state=Join-Path $scratch 'idrug-connections-rust'
   [void][IO.Directory]::CreateDirectory($state)
   [IO.File]::WriteAllText((Join-Path $state 'state.json'),'{"networkPolicy":{"split_mode":"exclude"},"autoUpdate":false,"autoConnect":false,"startupMode":"none"}')
 }
 foreach($item in @($image,$otherImage)){
   Copy-Item -LiteralPath $env:IDRUG_TEST_LEGACY_UI -Destination $item
   if((Digest $item) -ne $oldHash){throw 'Bad GUI hash'}
 }
 $env:ICED_BACKEND='tiny-skia'
 $control=$null
 $old=Start-Process -FilePath $image -WorkingDirectory $base -WindowStyle Hidden -ArgumentList @('--safe-mode','--capture','qa.png') -PassThru
 try{
   try{
     $env:APPDATA=$other
     $env:LOCALAPPDATA=$other
     $control=Start-Process -FilePath $otherImage -WorkingDirectory $other -WindowStyle Hidden -ArgumentList @('--safe-mode','--capture','qa.png') -PassThru
   }finally{$env:APPDATA=$base;$env:LOCALAPPDATA=$base}
   RequireStep (!$old.WaitForExit(5500) -and $old.MainModule.FileName -ceq $image -and [IO.File]::Exists((Join-Path $base 'qa.png'))) 'legacy GUI blocked at exit'
   RequireStep (!$control.HasExited -and $control.MainModule.FileName -ceq $otherImage -and [IO.File]::Exists((Join-Path $other 'qa.png'))) 'second legacy copy blocked independently'
   $locked=$false
   try{$probe=[IO.File]::Open($image,'Open','Write','None');$probe.Dispose()}catch{$locked=$true}
   RequireStep $locked 'legacy Win32 image lock reproduced'
   RunTest 0 'upgrade while 0.3.16 tray is stuck'
   RequireStep ($old.WaitForExit(1000) -and $old.ExitCode -eq 0) 'legacy GUI exited normally'
   RequireStep (!$control.HasExited -and (Digest $otherImage) -eq $oldHash) 'different installation left alone'
   ValidateFiles $dest 'legacy upgrade'
   RequireStep ((Digest (Join-Path $dest 'rollback\previous-1\idrug-desktop.exe')) -eq $oldHash) 'legacy binary in backup'
 }finally{
   if($control){
     if(!$control.HasExited -and $control.MainModule.FileName -ceq $otherImage){$control.Kill();$control.WaitForExit()}
     $control.Dispose()
   }
   if(!$old.HasExited -and $old.MainModule.FileName -ceq $image){$old.Kill();$old.WaitForExit()}
   $old.Dispose()
 }
 [IO.Directory]::Move($dest,(Join-Path $base 'legacy-done'))
}

[void](New-Item -ItemType Directory -Path $base)
try {
    $env:IDRUG_TEST_TEMP = $base
    foreach ($key in @('APPDATA','LOCALAPPDATA','TEMP','TMP')) {
        [Environment]::SetEnvironmentVariable($key,$base,'Process')
    }
    Copy-Item -LiteralPath $env:IDRUG_TEST_FIXTURE -Destination $bin
    [IO.File]::WriteAllText((Join-Path $base 'rc-scratch-only.marker'),'QA')
    if($env:IDRUG_TEST_LEGACY_UI){TestLegacyExit}
    RunTest 0 'fresh'
    ValidateFiles $dest 'fresh'
    $gui=Join-Path $dest 'idrug-desktop.exe'
    $protected=Join-Path $dest 'unrelated.txt'
    $legacy=Join-Path $dest 'cores\sing-box.exe'
    $sample=Join-Path $dest 'cores\geoip.dat'
    $keep=Join-Path $dest 'cores\xray.exe'
    [IO.File]::WriteAllText($protected,'untouched')
    [IO.File]::WriteAllText($legacy,'old helper fixture')
    [IO.File]::WriteAllText($gui,'old ui fixture')
    [IO.File]::WriteAllText($sample,'old db fixture')
    [IO.File]::SetLastWriteTimeUtc($keep,[DateTime]::Parse('2025-01-01T10:00:00Z').ToUniversalTime())
    $time=[IO.File]::GetLastWriteTimeUtc($keep).Ticks
    $before=GetSnapshot
    $handle=[IO.File]::Open($gui,[IO.FileMode]::Open,[IO.FileAccess]::Read,[IO.FileShare]::Read)
    try{RunTest 3 'file already in use'}finally{$handle.Dispose()}
    RequireStep ($before -ceq (GetSnapshot)) 'no writes on busy'
    [IO.File]::SetAttributes($gui,[IO.FileAttributes]::ReadOnly)
    try{
      RunTest 3 'read-only file'
      RequireStep (($before -ceq (GetSnapshot)) -and [IO.File]::GetAttributes($gui).HasFlag([IO.FileAttributes]::ReadOnly)) 'read-only preserved'
    }finally{[IO.File]::SetAttributes($gui,[IO.FileAttributes]::Normal)}
    $fault=Join-Path $base 'fault.inject'
    [IO.File]::WriteAllText($fault,'simulate final validation failure')
    RunTest 4 'rollback'
    RequireStep ($before -ceq (GetSnapshot)) 'all previous contents restored'
    [IO.File]::Delete($fault)
    $handle=[IO.File]::Open($gui,[IO.FileMode]::Open,[IO.FileAccess]::Read,[IO.FileShare]::Read)
    try{RunTest 0 'replace after temporary lock' $handle}finally{$handle.Dispose()}
    ValidateFiles $dest 'upgraded'
    RequireStep ($time -eq [IO.File]::GetLastWriteTimeUtc($keep).Ticks) 'reused matching core'
    RequireStep ([IO.File]::ReadAllText($protected) -ceq 'untouched' -and !(Test-Path -LiteralPath $legacy)) 'preserved unrelated file, retired obsolete helper'
    $backup=Join-Path $dest 'rollback\previous-1'
    RequireStep (([IO.File]::ReadAllText((Join-Path $backup 'idrug-desktop.exe')) -ceq 'old ui fixture') -and ([IO.File]::ReadAllText((Join-Path $backup 'cores\geoip.dat')) -ceq 'old db fixture') -and ([IO.File]::ReadAllText((Join-Path $backup 'cores\sing-box.exe')) -ceq 'old helper fixture')) 'previous payload backed up'
    [IO.Directory]::Move($dest,(Join-Path $base 'done'))
    [void][IO.Directory]::CreateDirectory($dest)
    [IO.File]::WriteAllText($protected,'untouched')
    $before=GetSnapshot
    RunTest 2 'unrelated destination'
    RequireStep ($before -ceq (GetSnapshot)) 'no writes to unrelated destination'
    $checks|ConvertTo-Json -Compress
} finally {
    $dir = Get-Item -LiteralPath $base
    if ($dir.Name -match '^iDrug-install-test-[a-f0-9]{32}$' -and
        !($dir.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        [IO.Directory]::Delete($base,$true)
    }
}
