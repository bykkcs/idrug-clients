[CmdletBinding()]
param([switch]$SkipGui, [switch]$Json)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
if ([Environment]::OSVersion.Platform -ne 'Win32NT' -or ![Environment]::Is64BitOperatingSystem) {
    throw 'Для проверки требуется 64-разрядная Windows.'
}
Add-Type -AssemblyName System.IO.Compression.FileSystem
$manifest = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'Release.json') -Raw -Encoding UTF8 | ConvertFrom-Json
$version = [string]$manifest.version
if ($version -notmatch '^\d+\.\d+\.\d+$') { throw 'Некорректная версия релиза' }
$dirName = "iDRUG-$version-windows-x64"
$zipName = "$dirName-portable.zip"
$installer = "iDRUG-Setup-$version.exe"
$work = Join-Path ([IO.Path]::GetTempPath()) ('iDrug-QA-' + [guid]::NewGuid().ToString('N'))
$time = [Diagnostics.Stopwatch]::StartNew()
$checks = [Collections.Generic.List[string]]::new()

function Write-CheckResult([string]$Name) {
    $checks.Add($Name)
    if (!$Json) { Write-Host "[OK] $Name" -ForegroundColor Green }
}
function Assert-ReleaseHash([string]$File, [string]$Digest) {
    if ($Digest -notmatch '^[a-f0-9]{64}$' -or (Get-FileHash -LiteralPath $File -Algorithm SHA256).Hash -ne $Digest) {
        throw ("Контрольная сумма не совпала для " + [IO.Path]::GetFileName($File))
    }
}
function Invoke-OfflineCheck([string]$Arguments, [int]$Expected = 0, [switch]$Desktop) {
    $start = [Diagnostics.ProcessStartInfo]::new()
    $binary = if ($Desktop) { 'idrug-desktop.exe' } else { 'idrug-runtime.exe' }
    $start.FileName = Join-Path $work $binary
    $start.WorkingDirectory = $work
    $start.Arguments = $Arguments
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $true
    $start.WindowStyle = [Diagnostics.ProcessWindowStyle]::Hidden
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    foreach ($key in @('APPDATA','LOCALAPPDATA','TEMP','TMP')) { $start.EnvironmentVariables[$key] = $work }
    $proc = [Diagnostics.Process]::Start($start)
    try {
        $stdout = $proc.StandardOutput.ReadToEndAsync()
        $stderr = $proc.StandardError.ReadToEndAsync()
        if (!$proc.WaitForExit(30000)) {
            if (!$proc.HasExited) { $proc.Kill(); [void]$proc.WaitForExit(3000) }
            throw "Время проверки истекло для $binary $Arguments"
        }
        if ($proc.ExitCode -ne $Expected) {
            throw "Ошибка проверки $binary $Arguments, код $($proc.ExitCode)"
        }
        if (!$stdout.Wait(2000) -or !$stderr.Wait(2000)) { throw 'Потоки диагностики не закрылись' }
        return $stdout.Result.Trim()
    } finally { $proc.Dispose() }
}

[void](New-Item $work -ItemType Directory)
try {
    foreach ($name in @($installer,$zipName)) {
        $item = @($manifest.artifacts | Where-Object { $_.path -ceq $name })
        if ($item.Count -ne 1) { throw "Нет записи о файле $name" }
        Assert-ReleaseHash (Join-Path $PSScriptRoot $name) $item[0].sha256
    }
    $hashes = @{}
    foreach ($file in $manifest.files.psobject.Properties) { $hashes.Add($file.Name, $file.Value) }
    $zip = [IO.Compression.ZipFile]::OpenRead((Join-Path $PSScriptRoot $zipName))
    try {
        $budget = 200MB
        foreach ($entry in $zip.Entries) {
            if (!$entry.FullName.StartsWith("$dirName/",[StringComparison]::Ordinal)) { throw 'Неожиданный корень ZIP' }
            $name = $entry.FullName.Substring($dirName.Length+1)
            $budget -= $entry.Length
            if ($name -cnotmatch '^((licenses|cores)/)?[A-Za-z0-9_-][A-Za-z0-9_.-]*$' -or
                $budget -lt 0 -or !$hashes.ContainsKey($name)) { throw 'Неожиданное содержимое ZIP' }
            $path = Join-Path $work $name
            [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($path))
            [IO.Compression.ZipFileExtensions]::ExtractToFile($entry,$path,$false)
            Assert-ReleaseHash $path $hashes[$name]
            $hashes.Remove($name)
        }
        if ($hashes.Count -ne 0) { throw 'Неполный ZIP' }
    } finally { $zip.Dispose() }
    Write-CheckResult 'SHA-256 установщика, архива и всех файлов'
    if ((Invoke-OfflineCheck '--version') -ne "idrug-runtime $version") { throw 'Версия не совпала' }
    [void](Invoke-OfflineCheck '--installer-core-mask' 95)
    Write-CheckResult "Версия $version и целостность ядер"
    $store = Invoke-OfflineCheck '--self-test' | ConvertFrom-Json
    if (!$store.dpapi_roundtrip -or !$store.encrypted_store_roundtrip -or !$store.atomic_replace -or
        !$store.backup_recovery -or $store.tun_started -or $store.system_service_changed) { throw 'Ошибка хранилища' }
    Write-CheckResult 'DPAPI, запись настроек и восстановление резервной копии'
    $profiles = @(
        'vless://11111111-1111-4111-8111-111111111111@vpn.example.test:443?security=tls&type=xhttp&sni=edge.example.test',
        'hy2://dev%40synthetic@vpn.example.test:443/?sni=edge.example.test&insecure=0'
    )
    [IO.File]::WriteAllLines((Join-Path $work 'qa-profiles.txt'), $profiles, [Text.UTF8Encoding]::new($false))
    $validation = Invoke-OfflineCheck '--validate qa-profiles.txt' | ConvertFrom-Json
    if (!$validation.native_config_valid -or $validation.tun_started -or $validation.profiles_validated -ne 2) { throw 'Ошибка профилей' }
    Write-CheckResult 'Проверка конфигураций VLESS и Hysteria 2 в Xray'
    $net = Invoke-OfflineCheck '--split-self-test' | ConvertFrom-Json
    if (!$net.zeltun_tcp -or !$net.zeltun_udp_roundtrip -or !$net.socks_auth -or $net.windows_routes_changed) {
        throw 'Не прошла локальная проверка TCP/UDP'
    }
    Write-CheckResult 'Локальные TCP, UDP и авторизация SOCKS'
    if (!$SkipGui) {
        [void](Invoke-OfflineCheck '--visual-fixture --fixture-tray --fixture-modal close --capture qa-close.png' -Desktop)
        if ((Get-Item -LiteralPath (Join-Path $work 'qa-close.png')).Length -lt 4096) { throw 'Нет снимка окна' }
        $exitReport = Get-Content -LiteralPath (Join-Path $work 'qa-close.exit.json') -Raw | ConvertFrom-Json
        if (!$exitReport.tray_created -or !$exitReport.tray_stopped) { throw 'Нет подтверждения удаления значка трея' }
        Write-CheckResult 'Отрисовка диалога выхода, трей и завершение изолированного окна'
    }
} finally {
    if ([IO.Path]::GetFileName($work) -match '^iDrug-QA-[a-f0-9]{32}$') {
        # Newly released Windows file handles may still be closing.
        for ($retry = 0; ; $retry++) {
            try { [IO.Directory]::Delete($work, $true); break }
            catch {
                if ($retry -ge 15) { throw }
                Start-Sleep -Milliseconds 100
            }
        }
    }
}
if ($Json) {
    [pscustomobject]@{version=$version;checks=@($checks);duration_ms=$time.ElapsedMilliseconds;gui=!$SkipGui.IsPresent;tun_started=$false} | ConvertTo-Json -Compress
} else {
    Write-Host ('Проверки пройдены за {0:N1} с. Реальный VPN и маршруты Windows не проверялись.' -f $time.Elapsed.TotalSeconds)
}
