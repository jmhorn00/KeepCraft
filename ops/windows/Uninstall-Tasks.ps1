<#
.SYNOPSIS
  Remove the \Keepcraft\<Name>\ scheduled tasks (and optionally the service user).
  Stops the server first unless -KeepRunning. Never touches worlds or backups.
.EXAMPLE
  .\Uninstall-Tasks.ps1 -Name craft-01 -RemoveUser
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)][string]$Name,
    [switch]$RemoveUser,
    [string]$ServiceUser = 'keepcraft',
    [switch]$KeepRunning,
    [string]$OpsEnv
)
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'Keepcraft.psm1') -Force -DisableNameChecking
Set-KcScriptName 'uninstall-tasks'
$c = Import-KcConfig $OpsEnv
if (-not (Test-KcWindows)) { Exit-Kc 3 'Uninstall-Tasks.ps1 is for Windows' }
$TaskPath = "\Keepcraft\$Name\"

if (-not $KeepRunning -and (Get-KcServerPid) -and $PSCmdlet.ShouldProcess($Name, 'stop server')) {
    [void](Invoke-KcOpsScript 'Stop-Server.ps1' @('-Warn'))
}
foreach ($t in Get-ScheduledTask -TaskPath $TaskPath -ErrorAction SilentlyContinue) {
    if ($PSCmdlet.ShouldProcess("$TaskPath$($t.TaskName)", 'unregister')) {
        if (-not $KeepRunning) { Stop-ScheduledTask -InputObject $t -ErrorAction SilentlyContinue }
        Unregister-ScheduledTask -InputObject $t -Confirm:$false
    }
}
if ($PSCmdlet.ShouldProcess($TaskPath, 'remove task folder')) {
    try {
        $svc = New-Object -ComObject Schedule.Service
        $svc.Connect()
        $root = $svc.GetFolder('\Keepcraft')
        $root.DeleteFolder($Name, 0)
        if (-not @($root.GetFolders(0)).Count -and -not @($root.GetTasks(1)).Count) { $svc.GetFolder('\').DeleteFolder('Keepcraft', 0) }
    } catch { }
}
if ($RemoveUser -and (Get-LocalUser -Name $ServiceUser -ErrorAction SilentlyContinue)) {
    $others = @(Get-ScheduledTask -TaskPath '\Keepcraft\*' -ErrorAction SilentlyContinue)
    if ($others.Count) { Write-KcWarn "other Keepcraft instances still exist; not removing user $ServiceUser" }
    elseif ($PSCmdlet.ShouldProcess($ServiceUser, 'remove local user')) { Remove-LocalUser -Name $ServiceUser }
}
if ($PSCmdlet.ShouldProcess($c.MODE_FILE, 'remove')) { Remove-Item -LiteralPath $c.MODE_FILE -Force -ErrorAction SilentlyContinue }
"Uninstalled $Name. World and backups left in place: $($c.SERVER_DIR), $($c.BACKUP_DIR)"
