<#
.SYNOPSIS
  Restart the server, honoring RESTART_POLICY.
.DESCRIPTION
  (default)  scheduled restart (Restart task); applies the policy:
             always | empty-only | empty-or-max
  -Now       restart now regardless of players (still counts down)
  -Tick      called by the supervisor every minute: finishes a pending restart once empty or
             past its deadline, and does idle-early restarts (RESTART_IDLE_EARLY=true)
  Every restart: countdown -> pre-restart backup -> restart-requested -> stop ->
  supervisor relaunches -> wait for "Done (".
  Exit: 0 restarted, 1 failed, 4 skipped.
#>
[CmdletBinding()]
param(
    [switch]$Now,
    [switch]$Tick,
    [ValidateSet('', 'always', 'empty-only', 'empty-or-max')][string]$Policy = '',
    [string]$Reason = 'Scheduled restart',
    [string]$OpsEnv,
    [switch]$Json
)
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'Keepcraft.psm1') -Force -DisableNameChecking
Set-KcScriptName 'restart'
$c = Import-KcConfig $OpsEnv
if (-not $Policy) { $Policy = $c.RESTART_POLICY }
if ($Policy -notin 'always', 'empty-only', 'empty-or-max') { Exit-Kc 3 "bad RESTART_POLICY: $Policy" }
$IdleDone = Join-Path $c.STATE_DIR 'idle-restart-done'
$EmptySince = Join-Path $c.STATE_DIR 'empty-since'
function Now-Epoch { [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() }

function Invoke-Restart {
    if (-not (Enter-KcLock restart)) { Exit-Kc 4 'another restart is in progress' }
    if ((Get-KcPlayerCount) -gt 0) {
        Invoke-KcCountdown -MaxSeconds ([int](($c.RESTART_WARN -split ',')[0])) -Message $Reason
    }
    if ((Invoke-KcOpsScript 'Backup-Server.ps1' @('-Trigger', 'pre-restart')) -ne 0) { Write-KcWarn 'pre-restart backup failed; restarting anyway' }

    $old = Get-KcServerPid
    Send-KcSay 'Restarting now.'
    New-Item -ItemType File -Force -Path $c.RESTART_REQUESTED | Out-Null
    [void](Invoke-KcOpsScript 'Stop-Server.ps1' @('-ForRestart'))
    if (-not (Test-KcLockHeld supervisor)) {
        Remove-Item -LiteralPath $c.RESTART_REQUESTED -Force -ErrorAction SilentlyContinue
        [void](Start-KcServer)
    }
    $new = $null
    for ($i = 0; $i -lt 120; $i++) {
        $new = Get-KcServerPid
        if ($new -and $new -ne $old) { break }
        Start-Sleep -Milliseconds 500
    }
    foreach ($f in $c.RESTART_PENDING, $EmptySince) { Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue }
    if ($new -and $new -ne $old -and (Wait-KcReady ([int]$c.DONE_TIMEOUT) $new)) {
        if ($Json) { '{"result":"restarted"}' }
        Exit-Kc 0 "restart complete (pid $new)"
    }
    Send-KcNotify crash "restart failed: server did not report 'Done (' within $($c.DONE_TIMEOUT)s"
    exit 1
}

function Invoke-Tick {
    if (-not (Get-KcServerPid)) { exit 0 }
    if (Test-KcLockHeld restart) { exit 0 }
    $n = Get-KcPlayerCount
    if ($n -lt 0) { exit 0 }
    $now = Now-Epoch
    $pend = Read-KcJson $c.RESTART_PENDING
    if ($pend) {
        if (Test-KcLockHeld restart-wait) { exit 0 }  # the scheduled restart is still waiting
        $script:Reason = "$($pend.reason)"
        if ($n -eq 0 -or $now -ge [long]$pend.deadline_epoch) { Invoke-Restart }
        exit 0
    }
    if ($c.RESTART_IDLE_EARLY -ne 'true' -or -not $c.RESTART_AT) { exit 0 }
    if ($n -gt 0) { Remove-Item -LiteralPath $EmptySince -Force -ErrorAction SilentlyContinue; exit 0 }
    if (-not (Test-Path -LiteralPath $EmptySince)) { [IO.File]::WriteAllText($EmptySince, "$now") }
    $since = [long]([IO.File]::ReadAllText($EmptySince).Trim())
    $at = [DateTime]::ParseExact($c.RESTART_AT, 'HH:mm', [Globalization.CultureInfo]::InvariantCulture)
    $next = (Get-Date).Date.Add($at.TimeOfDay)
    if ($next -le (Get-Date)) { $next = $next.AddDays(1) }
    $until = ($next - (Get-Date)).TotalSeconds
    if ($until -le 6 * 3600 -and ($now - $since) -ge [int]$c.IDLE_MINUTES * 60) {
        if ((Test-Path -LiteralPath $IdleDone) -and ($now - [long]([IO.File]::ReadAllText($IdleDone).Trim())) -lt 6 * 3600) { exit 0 }
        [IO.File]::WriteAllText($IdleDone, "$now")
        $script:Reason = 'Early restart (server idle)'
        Invoke-Restart
    }
    exit 0
}

function Invoke-Scheduled {
    if (-not (Get-KcServerPid)) { Exit-Kc 4 'server is not running; nothing to restart' }
    if ((Test-Path -LiteralPath $IdleDone) -and ((Now-Epoch) - [long]([IO.File]::ReadAllText($IdleDone).Trim())) -lt 6 * 3600) {
        Remove-Item -LiteralPath $IdleDone -Force
        Exit-Kc 4 'already restarted early while idle; skipping scheduled restart'
    }
    $n = Get-KcPlayerCount
    switch ($Policy) {
        'always' { Invoke-Restart }
        'empty-only' {
            if ($n -gt 0) { Send-KcNotify restart_skipped "$n player(s) online; RESTART_POLICY=empty-only"; exit 4 }
            Invoke-Restart
        }
        'empty-or-max' {
            if ($n -le 0) { Invoke-Restart }
            [void](Enter-KcLock restart-wait)
            $deadline = (Now-Epoch) + (ConvertTo-KcSeconds $c.RESTART_MAX_DELAY)
            $local = [DateTimeOffset]::FromUnixTimeSeconds($deadline).LocalDateTime
            Write-KcJson $c.RESTART_PENDING ([ordered]@{
                    deadline = [DateTimeOffset]::FromUnixTimeSeconds($deadline).UtcDateTime.ToString('yyyy-MM-ddTHH:mm:ssZ')
                    reason = $Reason; deadline_epoch = $deadline })
            Send-KcSay ("Restarting when empty, or at {0:HH:mm}." -f $local)
            Write-KcInfo ("$n player(s) online; waiting until empty or {0:HH:mm}" -f $local)
            while ((Now-Epoch) -lt $deadline) {
                Start-Sleep -Seconds ([int]$c.RESTART_POLL)
                if (-not (Get-KcServerPid)) { Remove-Item -LiteralPath $c.RESTART_PENDING -Force; exit 4 }
                if ((Get-KcPlayerCount) -eq 0) { break }
            }
            Exit-KcLock restart-wait
            Invoke-Restart
        }
    }
}

if ($Tick) { Invoke-Tick }
if ($Now) { if ($Reason -eq 'Scheduled restart') { $Reason = 'Restart' }; Invoke-Restart }
Invoke-Scheduled
