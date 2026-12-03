<#
.SYNOPSIS
  Stop the server gracefully.
.DESCRIPTION
  Order: countdown (-Warn) -> save-all flush -> stop -> wait STOP_TIMEOUT ->
  close attempt (taskkill /T) -> 15s -> force kill (taskkill /T /F).
  Writes clean-stop unless -ForRestart, so the supervisor leaves it down.
  Exit: 0 stopped (or not running), 1 had to force kill.
.EXAMPLE
  .\Stop-Server.ps1 -Warn
#>
[CmdletBinding()]
param(
    [switch]$Warn,
    [int]$WarnSeconds = 0,
    [switch]$ForRestart,
    [int]$TimeoutSec = 0,
    [string]$Reason = 'Server stopping',
    [string]$OpsEnv,
    [switch]$Json
)
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'Keepcraft.psm1') -Force -DisableNameChecking
Set-KcScriptName 'stop'
$c = Import-KcConfig $OpsEnv
if (-not $TimeoutSec) { $TimeoutSec = [int]$c.STOP_TIMEOUT }

function Complete([string]$Result, [int]$Code) {
    if (-not $ForRestart) {
        # after a clean stop the supervisor exits too; wait so a following start does not race it
        for ($i = 0; $i -lt 20 -and (Test-KcLockHeld supervisor); $i++) { Start-Sleep -Milliseconds 500 }
    }
    if ($Json) { [ordered]@{ server = $c.SERVER_NAME; result = $Result } | ConvertTo-Json -Compress }
    exit $Code
}

$procId = Get-KcServerPid
if (-not $ForRestart) { New-Item -ItemType File -Force -Path $c.CLEAN_STOP | Out-Null }
if (-not $procId) { Write-KcInfo 'not running'; Complete 'stopped' 0 }

if ($Warn) {
    $max = if ($WarnSeconds) { $WarnSeconds } else { [int](($c.RESTART_WARN -split ',')[0]) }
    Invoke-KcCountdown -MaxSeconds $max -Message $Reason
}

Write-KcInfo "saving and stopping (pid $procId)"
try { [void](Invoke-KcConsole 'save-all flush') } catch { Write-KcWarn 'save-all failed (console unreachable)' }
try { [void](Invoke-KcConsole 'stop') } catch { Write-KcWarn 'stop command failed; will kill' }

if (Wait-KcExit $procId $TimeoutSec) { Write-KcInfo 'stopped'; Complete 'stopped' 0 }
Write-KcWarn "still running after ${TimeoutSec}s; asking it to close"
Stop-KcProcessTree -ProcessId $procId
if (Wait-KcExit $procId 15) { Complete 'terminated' 1 }
Write-KcWarn 'still running; force killing'
Stop-KcProcessTree -ProcessId $procId -Force
[void](Wait-KcExit $procId 5)
foreach ($f in $c.PID_FILE, $c.READY_FLAG) { Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue }
Complete 'killed' 1
