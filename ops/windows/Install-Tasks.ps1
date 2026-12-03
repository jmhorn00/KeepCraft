<#
.SYNOPSIS
  Install a server instance as Windows scheduled tasks (run as Administrator).
.DESCRIPTION
  Idempotent. Creates the local service user (random password, never expires) if missing, grants it
  Modify on SERVER_DIR and BACKUP_DIR and "Log on as a batch job", enables RCON with a random
  password if empty, and registers under \Keepcraft\<Name>\ (running whether or not anyone is
  logged on):
    Server     at startup   Start-Server.ps1 (supervisor), no time limit, restart 3x at 1 min
    Backup     every BACKUP_EVERY   Backup-Server.ps1 -Trigger scheduled
    Restart    daily at RESTART_AT minus the longest warning
    LogRotate  daily 05:30
  Then starts the Server task. Several servers = run again with another -Name.
.EXAMPLE
  powershell -ExecutionPolicy Bypass -File ops\windows\Install-Tasks.ps1 -Name craft-01
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)][ValidatePattern('^[A-Za-z0-9_.-]+$')][string]$Name,
    [string]$ServiceUser = 'keepcraft',
    [string]$OpsEnv,
    [switch]$NoStart
)
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'Keepcraft.psm1') -Force -DisableNameChecking
Set-KcScriptName 'install-tasks'
$c = Import-KcConfig $OpsEnv
if (-not (Test-KcWindows)) { Exit-Kc 3 'Install-Tasks.ps1 is for Windows; use ops/linux/install-systemd.sh on Linux' }
$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin -and -not $WhatIfPreference) { Exit-Kc 3 'run from an elevated (Administrator) PowerShell' }
if ($c.SERVER_NAME -ne $Name) { Write-KcWarn "SERVER_NAME in ops.env is $($c.SERVER_NAME) but -Name is $Name" }

$TaskPath = "\Keepcraft\$Name\"
$OpsDir = $PSScriptRoot
$Ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'

# Random password, built straight into a SecureString; the plain copy is only for Register-ScheduledTask.
function New-Password {
    $chars = [char[]]'ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789!#%+'
    $bytes = New-Object byte[] 32
    [Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($bytes)
    $picked = [char[]]('Kc1!'.ToCharArray() + ($bytes | ForEach-Object { $chars[$_ % $chars.Length] }))
    $secure = New-Object Security.SecureString
    foreach ($ch in $picked) { $secure.AppendChar($ch) }
    $secure.MakeReadOnly()
    [pscustomobject]@{ Plain = (-join $picked); Secure = $secure }
}

# 1. service user. The password is only ever held in memory: Task Scheduler stores it.
$NewPw = New-Password
$SvcPw = $NewPw.Plain
$existing = Get-LocalUser -Name $ServiceUser -ErrorAction SilentlyContinue
if ($PSCmdlet.ShouldProcess($ServiceUser, 'create or reset local service user')) {
    $secure = $NewPw.Secure
    if ($existing) { Set-LocalUser -Name $ServiceUser -Password $secure -PasswordNeverExpires $true }
    else { New-LocalUser -Name $ServiceUser -Password $secure -PasswordNeverExpires -UserMayNotChangePassword -Description 'Keepcraft service account' | Out-Null }
}

# 2. "Log on as a batch job" (SeBatchLogonRight) via secedit
if ($PSCmdlet.ShouldProcess($ServiceUser, 'grant Log on as a batch job')) {
    $sid = (New-Object Security.Principal.NTAccount($ServiceUser)).Translate([Security.Principal.SecurityIdentifier]).Value
    $work = Join-Path $env:TEMP "keepcraft-secedit-$PID"
    New-Item -ItemType Directory -Force -Path $work | Out-Null
    try {
        $inf = Join-Path $work 'export.inf'
        & secedit.exe /export /cfg $inf /areas USER_RIGHTS /quiet | Out-Null
        $line = Select-String -LiteralPath $inf -Pattern '^SeBatchLogonRight\s*=' | Select-Object -First 1
        $current = if ($line) { ($line.Line -split '=', 2)[1].Trim() } else { '' }
        if ($current -notmatch [regex]::Escape("*$sid")) {
            $new = if ($current) { "$current,*$sid" } else { "*$sid" }
            $apply = Join-Path $work 'apply.inf'
            @('[Unicode]', 'Unicode=yes', '[Version]', 'signature="$CHICAGO$"', 'Revision=1', '[Privilege Rights]', "SeBatchLogonRight = $new") |
                Set-Content -LiteralPath $apply -Encoding Unicode
            & secedit.exe /configure /db (Join-Path $work 'kc.sdb') /cfg $apply /areas USER_RIGHTS /quiet | Out-Null
        }
    } finally { Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue }
}

# 3. folders + ACLs
foreach ($d in $c.SERVER_DIR, $c.BACKUP_DIR, $c.STATE_DIR) {
    if ($PSCmdlet.ShouldProcess($d, "grant $ServiceUser Modify")) {
        New-Item -ItemType Directory -Force -Path $d | Out-Null
        & icacls.exe $d /grant "${ServiceUser}:(OI)(CI)M" /T /Q | Out-Null
    }
}
if ($PSCmdlet.ShouldProcess($OpsDir, "grant $ServiceUser Read")) { & icacls.exe $OpsDir /grant "${ServiceUser}:(OI)(CI)RX" /T /Q | Out-Null }

# 4. RCON + mode
if ($PSCmdlet.ShouldProcess($c.PROPS, 'enable RCON with a random password if empty')) { [void](Enable-KcRcon) }
if ($PSCmdlet.ShouldProcess($c.MODE_FILE, 'write mode=tasks')) { [IO.File]::WriteAllText($c.MODE_FILE, 'tasks') }

# 5. tasks
function Get-Action([string]$Script, [string]$Extra = '') {
    $arg = "-NoProfile -ExecutionPolicy Bypass -File `"$(Join-Path $OpsDir $Script)`" -OpsEnv `"$($c.OPS_ENV)`" $Extra".Trim()
    New-ScheduledTaskAction -Execute $Ps -Argument $arg -WorkingDirectory $c.SERVER_DIR
}
function Register-KcTask([string]$TaskName, $Action, $Trigger, $Settings) {
    if ($PSCmdlet.ShouldProcess("$TaskPath$TaskName", 'register scheduled task')) {
        Register-ScheduledTask -TaskPath $TaskPath -TaskName $TaskName -Action $Action -Trigger $Trigger -Settings $Settings `
            -User "$env:COMPUTERNAME\$ServiceUser" -Password $SvcPw -RunLevel Limited -Force | Out-Null
        Write-KcInfo "registered $TaskPath$TaskName"
    }
}

Register-KcTask 'Server' (Get-Action 'Start-Server.ps1') (New-ScheduledTaskTrigger -AtStartup) `
(New-ScheduledTaskSettingsSet -ExecutionTimeLimit ([TimeSpan]::Zero) -MultipleInstances IgnoreNew -RestartCount 3 `
        -RestartInterval (New-TimeSpan -Minutes 1) -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries)

$every = ConvertTo-KcSeconds $c.BACKUP_EVERY
$bt = New-ScheduledTaskTrigger -Once -At (Get-Date).Date -RepetitionInterval (New-TimeSpan -Seconds $every)
Register-KcTask 'Backup' (Get-Action 'Backup-Server.ps1' '-Trigger scheduled') $bt `
(New-ScheduledTaskSettingsSet -MultipleInstances IgnoreNew -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit (New-TimeSpan -Hours 4))

if ($c.RESTART_AT) {
    $firstWarn = [int](($c.RESTART_WARN -split ',')[0])
    $at = [DateTime]::ParseExact($c.RESTART_AT, 'HH:mm', [Globalization.CultureInfo]::InvariantCulture).AddSeconds(-$firstWarn)
    Register-KcTask 'Restart' (Get-Action 'Restart-Server.ps1') (New-ScheduledTaskTrigger -Daily -At $at) `
    (New-ScheduledTaskSettingsSet -MultipleInstances IgnoreNew -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit (New-TimeSpan -Hours 8))
} elseif (Get-ScheduledTask -TaskPath $TaskPath -TaskName 'Restart' -ErrorAction SilentlyContinue) {
    if ($PSCmdlet.ShouldProcess("${TaskPath}Restart", 'remove (RESTART_AT is blank)')) { Unregister-ScheduledTask -TaskPath $TaskPath -TaskName 'Restart' -Confirm:$false }
}

Register-KcTask 'LogRotate' (Get-Action 'Invoke-LogRotate.ps1') (New-ScheduledTaskTrigger -Daily -At '05:30') `
(New-ScheduledTaskSettingsSet -MultipleInstances IgnoreNew -StartWhenAvailable -AllowStartIfOnBatteries)

# other instances run as the same user: give their tasks the new password too
foreach ($t in @(Get-ScheduledTask -TaskPath '\Keepcraft\*' -ErrorAction SilentlyContinue)) {
    if ($t.TaskPath -eq $TaskPath) { continue }
    if ($t.Principal.UserId -match "(^|\\)$([regex]::Escape($ServiceUser))$" -and $PSCmdlet.ShouldProcess("$($t.TaskPath)$($t.TaskName)", 'update stored password')) {
        Set-ScheduledTask -TaskPath $t.TaskPath -TaskName $t.TaskName -User "$env:COMPUTERNAME\$ServiceUser" -Password $SvcPw | Out-Null
    }
}

$SvcPw = $null; $NewPw = $null
if (-not $NoStart -and $PSCmdlet.ShouldProcess("${TaskPath}Server", 'start')) {
    Start-ScheduledTask -TaskPath $TaskPath -TaskName 'Server'
    if (Wait-KcReady ([int]$c.DONE_TIMEOUT)) { Write-KcInfo 'server is up' } else { Write-KcWarn "server not ready yet; see $($c.CONSOLE_LOG)" }
}

@"

Installed $Name (user $ServiceUser).
  tasks:    Get-ScheduledTask -TaskPath '$TaskPath'
  status:   $(Join-Path $OpsDir 'Get-ServerStatus.ps1')
  console:  $($c.CONSOLE_LOG)
  backups:  $($c.BACKUP_DIR) (every $($c.BACKUP_EVERY))
  restart:  $(if ($c.RESTART_AT) { "$($c.RESTART_AT) (warnings start earlier)" } else { 'off' })
"@
