<#
.SYNOPSIS
  Server status: up/down, PID, uptime, players, TPS/MSPT (spark), last backup, last restore test,
  disk free, crash count and pending restart. -Json follows the status v1 schema.
  Exit: 0 up, 1 down, 2 up but RCON unreachable.
#>
[CmdletBinding()]
param([string]$OpsEnv, [switch]$Json)
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'Keepcraft.psm1') -Force -DisableNameChecking
Set-KcScriptName 'status'
[void](Import-KcConfig $OpsEnv)
$s = Get-KcStatus
$rc = 1
if ($s.pid) { $rc = 0 }
if ($s.Contains('rcon_unreachable')) { $s.Remove('rcon_unreachable'); $rc = 2 }
if ($Json) {
    $s | ConvertTo-Json -Depth 6 -Compress
} else {
    function Age($a) {
        if ($null -eq $a) { return 'never' }
        foreach ($u in @(@('d', 86400), @('h', 3600), @('m', 60))) { if ($a -ge $u[1]) { return "$([int][Math]::Floor($a / $u[1]))$($u[0]) ago" } }
        "${a}s ago"
    }
    $p = $s.players
    $max = if ($null -ne $p.max) { $p.max } else { '?' }
    $rows = [ordered]@{
        'server' = $s.server; 'state' = $s.state; 'pid' = $(if ($s.pid) { $s.pid } else { '-' })
        'uptime' = $(if ($null -ne $s.uptime_s) { (Age $s.uptime_s) -replace ' ago', '' } else { '-' })
        'players' = ("$($p.online)/$max " + ($p.names -join ', ')).TrimEnd()
        'tps / mspt' = "$(if ($null -ne $s.tps) { $s.tps } else { '-' }) / $(if ($null -ne $s.mspt) { $s.mspt } else { '-' })"
        'minecraft' = $(if ($s.mc) { $s.mc } else { '-' })
        'last backup' = (Age $s.last_backup.age_s) + $(if ($s.last_backup.ok -eq $false) { ' (FAILED)' } else { '' })
        'restore test' = (Age $s.last_restore_test.age_s) + $(if ($s.last_restore_test.ok -eq $false) { ' (FAILED)' } else { '' })
        'crashes' = "$($s.crashes_in_window) in window"
        'disk free' = ('{0:N1}G' -f ([double]$s.disk_free_bytes / 1GB))
        'restart' = $(if ($s.restart_pending) { $s.restart_pending.deadline } else { 'none pending' })
    }
    foreach ($k in $rows.Keys) { '{0,-13} {1}' -f $k, $rows[$k] }
}
exit $rc
