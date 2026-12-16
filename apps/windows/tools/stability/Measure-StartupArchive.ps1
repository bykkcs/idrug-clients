# Read a desktop diagnostics ZIP offline. Only timings and counts are printed.
param([Parameter(Mandatory=$true, Position=0)][string]$Archive)
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.IO.Compression.FileSystem
$zip = [IO.Compression.ZipFile]::OpenRead((Resolve-Path -LiteralPath $Archive).ProviderPath)
$rows = [Collections.Generic.List[object]]::new()
$active = @{}
try {
    foreach ($file in @('runtime.previous.ndjson','runtime.ndjson')) {
        $entry = $zip.GetEntry($file)
        if ($null -eq $entry) { continue }
        $reader = [IO.StreamReader]::new($entry.Open())
        try {
            while ($null -ne ($line = $reader.ReadLine())) {
                $e = $line | ConvertFrom-Json
                $key = [string]$e.pid
                if ($e.event -eq 'session_started') { $active.Remove($key); continue }
                if ($e.event -eq 'connect_requested') {
                    $item = [pscustomobject]@{ClickMs=[long]$e.session_ms; LocalMs=$null; HttpsMs=$null; Retries=0; Outcome='incomplete'}
                    $active[$key] = $item
                    $rows.Add($item)
                    continue
                }
                $item = $active[$key]
                if ($null -eq $item) { continue }
                $elapsed = [long]$e.session_ms - $item.ClickMs
                if ($elapsed -lt 0) { $active.Remove($key); continue }
                if ($e.event -eq 'phase') {
                    if ($e.fields.phase -eq 'recovering' -and $null -eq $item.LocalMs) {
                        $item.Retries = [Math]::Max([int]$item.Retries,[int]$e.fields.attempt)
                    }
                    if ($e.fields.phase -eq 'connected' -and $null -eq $item.LocalMs) {
                        $item.LocalMs = $elapsed
                        $item.Outcome = 'connected'
                    }
                    if ($e.fields.phase -in @('failed','idle')) {
                        if ($null -eq $item.LocalMs) { $item.Outcome = [string]$e.fields.phase }
                        $active.Remove($key)
                    }
                }
                if ($e.event -eq 'check_finished' -and $e.fields.stage -eq 'tun_https_v4' -and
                    $e.fields.ok -eq $true -and $null -ne $item.LocalMs -and $null -eq $item.HttpsMs) {
                    $item.HttpsMs = $elapsed
                }
            }
        } finally { $reader.Dispose() }
    }
} finally { $zip.Dispose() }
$rows | Select-Object LocalMs,HttpsMs,Retries,Outcome | Format-Table
function Show-Percentiles([string]$field) {
    $values = @($rows | Where-Object { $null -ne $_.$field } | ForEach-Object { $_.$field } | Sort-Object)
    if (!$values.Count) { return }
    $summary = [ordered]@{Metric=$field; Measured=$values.Count; Clicks=$rows.Count; Min=$values[0]; Max=$values[-1]}
    foreach ($q in @(50,95,99)) { $summary["p$q"] = $values[[int][Math]::Ceiling($values.Count*$q/100.0)-1] }
    [pscustomobject]$summary
}
Show-Percentiles LocalMs
Show-Percentiles HttpsMs
