& {
    $ErrorActionPreference = 'Stop'
    $report = [ordered]@{
        schema = 'idrug.windows.split-tcp.v2'
        captured_utc = [datetime]::UtcNow.ToString('o')
        elevated = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
        window_minutes = 60
        event_limit = 64
        event_status = 'ok'
        blocked = @()
        listener_status = 'ok'
        client_listener_ports = @()
        other_listener_count = 0
        unknown_owner_count = 0
    }
    if (!$report.elevated) {
        throw 'Open PowerShell with Run as administrator, then paste this command again. No report was created.'
    }
    $query = "*[System[(EventID=5152 or EventID=5157) and TimeCreated[timediff(@SystemTime)<=3600000]]] and *[EventData[Data[@Name='Protocol']='6' and Data[@Name='SourceAddress']='198.18.0.2' and Data[@Name='DestAddress']='198.18.0.1']]"
    try {
        $report.blocked = @(Get-WinEvent -LogName Security -FilterXPath $query -MaxEvents 64 -ErrorAction Stop | ForEach-Object {
            $fields = @{}
            foreach ($field in ([xml]$_.ToXml()).Event.EventData.Data) { $fields[$field.Name] = $field.InnerText }
            [ordered]@{ utc = $_.TimeCreated.ToUniversalTime().ToString('o'); event_id = $_.Id; local_port = $fields['DestPort']; filter_id = $fields['FilterRTID']; layer_id = $fields['LayerRTID'] }
        })
    } catch {
        $report.event_status = if ($_.FullyQualifiedErrorId -like 'NoMatchingEventsFound*') { 'no_matching_events' } else { 'query_unavailable' }
    }
    try {
        $listeners = @(Get-NetTCPConnection -State Listen -ErrorAction Stop | Where-Object LocalAddress -eq '198.18.0.1')
        foreach ($listener in $listeners) {
            $owner = Get-Process -Id $listener.OwningProcess -ErrorAction SilentlyContinue
            if (!$owner) { $report.unknown_owner_count++; continue }
            if ($owner.ProcessName -in @('idrug-desktop','idrug-runtime')) {
                $report.client_listener_ports += [int]$listener.LocalPort
            } else { $report.other_listener_count++ }
        }
    } catch { $report.listener_status = 'query_unavailable' }
    if ($report.event_status -eq 'query_unavailable') {
        Write-Warning 'Security log unavailable. This report cannot establish whether Windows blocked the connection.'
    }
    if (!$report.client_listener_ports.Count) {
        Write-Warning 'No iDrug split TCP listener found. Record whether split mode was active at capture time.'
    }
    $desktop = [Environment]::GetFolderPath('DesktopDirectory')
    if (!$desktop -or !(Test-Path -LiteralPath $desktop -PathType Container)) { throw 'Windows Desktop folder unavailable' }
    $name = 'iDrug-Split-TCP-' + (Get-Date -Format 'yyyyMMdd-HHmmss') + '-' + [guid]::NewGuid().ToString('N').Substring(0,8) + '.zip'
    $archive = Join-Path $desktop $name
    Add-Type -AssemblyName System.IO.Compression
    $stream = [IO.File]::Open($archive,[IO.FileMode]::CreateNew)
    try {
        $zip = [IO.Compression.ZipArchive]::new($stream,[IO.Compression.ZipArchiveMode]::Create,$true)
        try {
            $writer = [IO.StreamWriter]::new($zip.CreateEntry('split-tcp.json').Open(),[Text.UTF8Encoding]::new($false))
            try { $writer.Write(($report | ConvertTo-Json -Depth 5)) } finally { $writer.Dispose() }
        } finally { $zip.Dispose() }
    } finally { $stream.Dispose() }
    Write-Output $archive
}
