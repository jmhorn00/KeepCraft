<#
.SYNOPSIS
  Daily log housekeeping: logs\*.log.gz older than LOG_KEEP_DAYS -> logs\archive\YYYY-MM.zip,
  keep the newest CRASH_KEEP crash reports, rotate .keepcraft\*.log (keep 7).
#>
[CmdletBinding()]
param([string]$OpsEnv, [switch]$Json)
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'Keepcraft.psm1') -Force -DisableNameChecking
Set-KcScriptName 'logrotate'
$c = Import-KcConfig $OpsEnv
Add-Type -AssemblyName System.IO.Compression, System.IO.Compression.FileSystem

$logs = Join-Path $c.SERVER_DIR 'logs'
$archived = 0
if (Test-Path -LiteralPath $logs) {
    $archDir = Join-Path $logs 'archive'
    New-Item -ItemType Directory -Force -Path $archDir | Out-Null
    $cutoff = (Get-Date).AddDays(-[int]$c.LOG_KEEP_DAYS)
    $old = Get-ChildItem -LiteralPath $logs -Filter '*.log.gz' -File | Where-Object { $_.LastWriteTime -lt $cutoff }
    foreach ($g in ($old | Group-Object { $_.LastWriteTime.ToString('yyyy-MM') })) {
        $zipPath = Join-Path $archDir "$($g.Name).zip"
        $mode = if (Test-Path -LiteralPath $zipPath) { [IO.Compression.ZipArchiveMode]::Update } else { [IO.Compression.ZipArchiveMode]::Create }
        $zip = [IO.Compression.ZipFile]::Open($zipPath, $mode)
        try {
            foreach ($f in $g.Group) {
                [void][IO.Compression.ZipFileExtensions]::CreateEntryFromFile($zip, $f.FullName, $f.Name, [IO.Compression.CompressionLevel]::NoCompression)
            }
        } finally { $zip.Dispose() }
        foreach ($f in $g.Group) { Remove-Item -LiteralPath $f.FullName -Force; $archived++ }
    }
}

$pruned = 0
$crash = Join-Path $c.SERVER_DIR 'crash-reports'
if (Test-Path -LiteralPath $crash) {
    Get-ChildItem -LiteralPath $crash -File | Sort-Object LastWriteTime -Descending | Select-Object -Skip ([int]$c.CRASH_KEEP) |
        ForEach-Object { Remove-Item -LiteralPath $_.FullName -Force; $pruned++ }
}

$serverUp = [bool](Get-KcServerPid)
foreach ($f in Get-ChildItem -LiteralPath $c.STATE_DIR -Filter '*.log' -File) {
    if ($f.Length -eq 0) { continue }
    if ($serverUp -and ($f.FullName -eq $c.CONSOLE_LOG -or $f.FullName -eq $c.CONSOLE_ERR -or $f.Name -like 'supervisor*')) { continue }
    for ($i = 6; $i -ge 1; $i--) {
        $src = "$($f.FullName).$i"
        if (Test-Path -LiteralPath $src) { Move-Item -LiteralPath $src -Destination "$($f.FullName).$($i + 1)" -Force }
    }
    try { Move-Item -LiteralPath $f.FullName -Destination "$($f.FullName).1" -Force; New-Item -ItemType File -Path $f.FullName | Out-Null } catch { }
}

Write-KcInfo "archived $archived log(s), pruned $pruned crash report(s)"
if ($Json) { [ordered]@{ archived = $archived; crash_reports_pruned = $pruned } | ConvertTo-Json -Compress }
exit 0
