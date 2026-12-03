<#
.SYNOPSIS
  List or restore backups.
.DESCRIPTION
  -List shows date, trigger, MC version and size.
  -Backup <file|latest>: stop -> move current world(s) to <world>.pre-restore-<ts> -> extract ->
  start -> wait for "Done (". Refuses a backup from a newer MC version unless -Force.
  Exit: 0 ok, 1 failed, 3 bad input, 4 cancelled/busy.
.EXAMPLE
  .\Restore-Server.ps1 -List
  .\Restore-Server.ps1 -Backup latest -Yes
#>
[CmdletBinding()]
param(
    [switch]$List,
    [string]$Backup,
    [switch]$Force,
    [switch]$Yes,
    [string]$OpsEnv,
    [switch]$Json
)
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'Keepcraft.psm1') -Force -DisableNameChecking
Set-KcScriptName 'restore'
$c = Import-KcConfig $OpsEnv
$all = Get-KcBackups $c.BACKUP_DIR

if ($List) {
    if ($Json) { ConvertTo-Json -Depth 5 -InputObject @($all | ForEach-Object { if ($_.Manifest) { $_.Manifest } else { [ordered]@{ file = $_.File } } }) }
    else {
        foreach ($b in $all) {
            $m = $b.Manifest
            $trig = if ($m -and $m.trigger) { $m.trigger } else { '?' }
            $ver = if ($m -and $m.mc) { $m.mc } else { '?' }
            '{0,-44} {1:yyyy-MM-dd HH:mm}  {2,-11} mc {3,-8} {4,8:N1}M' -f $b.File, $b.Time, $trig, $ver, ($b.Size / 1MB)
        }
    }
    exit 0
}
if (-not $Backup) { Exit-Kc 3 'usage: Restore-Server.ps1 -Backup <file|latest> [-Force] [-Yes]   (see -List)' }

if ($Backup -eq 'latest') {
    if (-not $all.Count) { Exit-Kc 1 "no backups in $($c.BACKUP_DIR)" }
    $archive = $all[0].Path
} elseif (Test-Path -LiteralPath $Backup) { $archive = (Resolve-Path -LiteralPath $Backup).Path }
elseif (Test-Path -LiteralPath (Join-Path $c.BACKUP_DIR $Backup)) { $archive = Join-Path $c.BACKUP_DIR $Backup }
else { Exit-Kc 3 "backup not found: $Backup" }

$m = Read-KcJson "$archive.json"
$serverMc = Get-KcMcVersion
if ($m -and $m.mc -and $serverMc -and (Compare-KcMcVersion $m.mc $serverMc) -gt 0 -and -not $Force) {
    Exit-Kc 3 "backup is from Minecraft $($m.mc) but the server runs $serverMc; use -Force to restore anyway"
}
if (-not $Yes) {
    $ans = Read-Host "Restore $(Split-Path $archive -Leaf) over the live world on $($c.SERVER_NAME)? [y/N]"
    if ($ans -notmatch '^[yY]') { exit 4 }
}
if (-not (Enter-KcLock restore)) { Exit-Kc 4 'another restore is running' }
if (Test-KcLockHeld backup) { Exit-Kc 4 'a backup is running; try again shortly' }

$tar = Get-KcTar
$z = if ($archive -like '*.zst') { @('--zstd') } else { @('-z') }
$listing = Invoke-KcNative -FilePath $tar -ArgumentList ($z + @('-tf', $archive)) -TimeoutSec 3600
if ($listing.ExitCode -ne 0) { Exit-Kc 1 "archive is unreadable: $archive" }
$tops = @($listing.Output -split "`r?`n" | Where-Object { $_ } | ForEach-Object { ($_ -replace '^\./', '') -split '/' | Select-Object -First 1 } | Where-Object { $_ -and $_ -ne '.' } | Sort-Object -Unique)

$wasRunning = [bool](Get-KcServerPid)
if ($wasRunning) { [void](Invoke-KcOpsScript 'Stop-Server.ps1' @('-Warn', '-WarnSeconds', '60', '-Reason', 'Restoring a backup')) }

$ts = Get-Date -Format 'yyyyMMdd-HHmmss'
foreach ($w in $tops) {
    $p = Join-Path $c.SERVER_DIR $w
    if (Test-Path -LiteralPath $p) {
        Move-Item -LiteralPath $p -Destination "$p.pre-restore-$ts"
        Write-KcInfo "moved $w -> $w.pre-restore-$ts"
    }
}
$x = Invoke-KcNative -FilePath $tar -ArgumentList ($z + @('-xf', $archive, '-C', $c.SERVER_DIR)) -TimeoutSec 7200
if ($x.ExitCode -ne 0) {
    Write-KcErr "extract failed: $($x.Error.Trim()); putting the previous world back"
    foreach ($w in $tops) {
        $p = Join-Path $c.SERVER_DIR $w
        if (Test-Path -LiteralPath "$p.pre-restore-$ts") {
            if (Test-Path -LiteralPath $p) { Remove-Item -LiteralPath $p -Recurse -Force }
            Move-Item -LiteralPath "$p.pre-restore-$ts" -Destination $p
        }
    }
    exit 1
}
Write-KcInfo "restored $(Split-Path $archive -Leaf)"
if ($wasRunning) {
    if (Start-KcServer) { Write-KcInfo 'server is back up' } else { Exit-Kc 1 'server did not come back up after restore' }
}
if ($Json) { [ordered]@{ result = 'restored'; file = (Split-Path $archive -Leaf); previous = "pre-restore-$ts" } | ConvertTo-Json -Compress }
exit 0
