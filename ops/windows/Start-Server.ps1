<#
.SYNOPSIS
  Keepcraft supervisor: start the server and keep it running.

.DESCRIPTION
  Without -Detach this IS the supervisor (Task Scheduler runs it at startup):
    - holds the "supervisor" lock so only one runs per instance
    - launches java with a stdin pipe, writes the PID, logs to .keepcraft\console.log
    - every HEALTH_INTERVAL seconds: RCON health check (hung server -> thread dump, notify,
      force restart) and Restart-Server.ps1 -Tick (pending / idle-early restarts)
    - on exit: clean-stop -> stop; restart-requested -> relaunch now;
      otherwise a crash -> notify, back off 10/30/60s, relaunch or give up at the crash limit

  With -Detach: start the supervisor in the background (the Server scheduled task when
  installed) and wait for "Done (".

  Exit: 0 ok, 1 failed to become ready, 3 config error, 4 already running, 5 crash limit.
#>
[CmdletBinding()]
param(
    [switch]$Detach,
    [string]$OpsEnv,
    [switch]$Json
)
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'Keepcraft.psm1') -Force -DisableNameChecking
Set-KcScriptName 'start'
$c = Import-KcConfig $OpsEnv

$AikarFlags = @(
    '-XX:+UseG1GC', '-XX:+ParallelRefProcEnabled', '-XX:MaxGCPauseMillis=200', '-XX:+UnlockExperimentalVMOptions',
    '-XX:+DisableExplicitGC', '-XX:+AlwaysPreTouch', '-XX:G1NewSizePercent=30', '-XX:G1MaxNewSizePercent=40',
    '-XX:G1HeapRegionSize=8M', '-XX:G1ReservePercent=20', '-XX:G1HeapWastePercent=5', '-XX:G1MixedGCCountTarget=4',
    '-XX:InitiatingHeapOccupancyPercent=15', '-XX:G1MixedGCLiveThresholdPercent=90', '-XX:G1RSetUpdatingPauseTimePercent=5',
    '-XX:SurvivorRatio=32', '-XX:+PerfDisableSharedMem', '-XX:MaxTenuringThreshold=1',
    '-Dusing.aikars.flags=https://mcflags.emc.gs', '-Daikars.new.flags=true'
)

function Get-JavaArgs {
    $a = @("-Xms$($c.MIN_RAM)", "-Xmx$($c.MAX_RAM)")
    switch ($c.JVM_FLAGS) {
        'aikar' { $a += $AikarFlags }
        'none' { }
        '' { }
        default { $a += @($c.JVM_FLAGS -split '\s+' | Where-Object { $_ }) }
    }
    $a + @('-jar', $c.SERVER_JAR, 'nogui')
}

function Invoke-Preflight {
    if (-not (Test-Path -LiteralPath $c.SERVER_DIR)) { Exit-Kc 3 "SERVER_DIR does not exist: $($c.SERVER_DIR)" }
    if (-not (Test-Path -LiteralPath (Join-Path $c.SERVER_DIR $c.SERVER_JAR))) { Exit-Kc 3 "server jar not found: $(Join-Path $c.SERVER_DIR $c.SERVER_JAR)" }
    try { $have = Get-KcJavaMajor $c.JAVA } catch { Exit-Kc 3 "java not usable ($($c.JAVA)): $($_.Exception.Message)" }
    $mc = Get-KcMcVersion
    if ($mc) {
        $need = Get-KcJavaRequired $mc
        if ($have -lt $need) { Exit-Kc 3 "Minecraft $mc needs Java $need+, but $($c.JAVA) is Java $have. Install Java $need and set JAVA= in ops.env." }
    }
    $eula = Join-Path $c.SERVER_DIR 'eula.txt'
    if (-not ((Test-Path -LiteralPath $eula) -and (Select-String -LiteralPath $eula -Pattern '^\s*eula\s*=\s*true' -Quiet))) {
        Exit-Kc 3 "EULA not accepted. Read https://aka.ms/MinecraftEULA and set eula=true in $eula"
    }
    $props = Get-KcProps $c.PROPS
    $port = if ($props.ContainsKey('server-port')) { [int]$props['server-port'] } else { 25565 }
    if (-not (Test-KcPortFree $port)) { Exit-Kc 1 "port $port is already in use" }
}

function Get-NewestCrashReport([datetime]$Since) {
    $dir = Join-Path $c.SERVER_DIR 'crash-reports'
    if (-not (Test-Path -LiteralPath $dir)) { return $null }
    $f = Get-ChildItem -LiteralPath $dir -Filter '*.txt' -File | Sort-Object LastWriteTime -Descending | Select-Object -First 1
    if ($f -and $f.LastWriteTime -ge $Since) { $f.FullName } else { $null }
}

# Classify an exit: 0 deliberate stop, 10 restart requested, 1 crash, 5 crash limit.
function Get-ExitClass([int]$Rc, [datetime]$LaunchedAt) {
    if (Test-Path -LiteralPath $c.RESTART_REQUESTED) {
        Remove-Item -LiteralPath $c.RESTART_REQUESTED -Force
        Write-KcInfo 'server exited for restart'
        return 10
    }
    if (Test-Path -LiteralPath $c.CLEAN_STOP) { Write-KcInfo 'server stopped cleanly'; return 0 }
    if ($Rc -eq 0) {
        New-Item -ItemType File -Force -Path $c.CLEAN_STOP | Out-Null
        Write-KcInfo 'server stopped from the console (exit 0); leaving it down'
        return 0
    }
    $report = Get-NewestCrashReport $LaunchedAt
    $summary = if ($report) { Get-KcCrashSummary $report } else { '' }
    $msg = "exit code $Rc"
    if ($summary) { $msg += ": $summary" }
    if ($report) { $msg += " ($report)" }
    if (-not (Add-KcCrash)) {
        New-Item -ItemType File -Force -Path $c.CRASH_LIMIT_FLAG | Out-Null
        Send-KcNotify crash_limit "more than $($c.CRASH_MAX) crashes in $($c.CRASH_WINDOW)s; staying down. Last: $msg"
        return 5
    }
    Send-KcNotify crash "server crashed, restarting: $msg"
    1
}

function Invoke-HealthCheck([Diagnostics.Process]$Proc, [ref]$Fails) {
    if (-not (Test-Path -LiteralPath $c.READY_FLAG)) { return }
    if ((Test-KcLockHeld backup) -or (Test-KcLockHeld restart)) { return }
    if (-not (Test-KcRconEnabled)) { return }
    try {
        [void](Send-Rcon -Command 'list' -TimeoutSec ([int]$c.HEALTH_RCON_TIMEOUT))
        $Fails.Value = 0
        Start-Tick
        return
    } catch {
        $Fails.Value++
        Write-KcWarn "RCON health probe failed ($($Fails.Value)/$($c.HEALTH_FAILS))"
    }
    if ($Fails.Value -lt [int]$c.HEALTH_FAILS) { return }
    $Fails.Value = 0
    $dump = ''
    $jcmd = Get-Command jcmd -ErrorAction SilentlyContinue
    if ($jcmd) {
        $dump = Join-Path $c.STATE_DIR ("hang-{0}.txt" -f (Get-Date -Format 'yyyyMMdd-HHmmss'))
        $r = Invoke-KcNative -FilePath $jcmd.Source -ArgumentList @("$($Proc.Id)", 'Thread.print') -TimeoutSec 30
        [IO.File]::WriteAllText($dump, $r.Output + $r.Error)
    }
    $note = "no RCON answer for $($c.HEALTH_FAILS) checks; force restarting"
    if ($dump) { $note += " (thread dump: $dump)" }
    Send-KcNotify hung_server $note
    New-Item -ItemType File -Force -Path $c.RESTART_REQUESTED | Out-Null
    Stop-KcProcessTree -ProcessId $Proc.Id -Force
}

function Start-Tick {
    # pending / idle-early restarts run out of process so they can stop us
    if (Test-KcLockHeld restart) { return }
    $script = Join-Path $PSScriptRoot 'Restart-Server.ps1'
    $a = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $script, '-Tick', '-OpsEnv', $c.OPS_ENV)
    if (Test-KcWindows) { Start-Process -FilePath (Get-KcHostExe) -ArgumentList $a -WindowStyle Hidden | Out-Null }
    else { Start-Process -FilePath (Get-KcHostExe) -ArgumentList $a | Out-Null }
}

function Invoke-ConsoleQueue([Diagnostics.Process]$Proc) {
    if (-not (Test-Path -LiteralPath $c.CONSOLE_QUEUE)) { return }
    $work = "$($c.CONSOLE_QUEUE).work"
    try { Move-Item -LiteralPath $c.CONSOLE_QUEUE -Destination $work -Force } catch { return }
    foreach ($line in [IO.File]::ReadAllLines($work)) {
        if ($line) { $Proc.StandardInput.WriteLine($line) }
    }
    $Proc.StandardInput.Flush()
    Remove-Item -LiteralPath $work -Force
}

function Invoke-Once {
    foreach ($f in $c.READY_FLAG, $c.CLEAN_STOP, $c.CONSOLE_QUEUE) { Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue }
    $psi = New-Object Diagnostics.ProcessStartInfo
    $psi.FileName = $c.JAVA
    $psi.Arguments = ConvertTo-KcArgString (Get-JavaArgs)
    $psi.WorkingDirectory = $c.SERVER_DIR
    $psi.UseShellExecute = $false
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    Write-KcInfo "launching: $($psi.FileName) $($psi.Arguments)"
    $launched = Get-Date
    $out = New-Object IO.FileStream($c.CONSOLE_LOG, [IO.FileMode]::Create, [IO.FileAccess]::Write, [IO.FileShare]'ReadWrite, Delete', 1)
    $err = New-Object IO.FileStream($c.CONSOLE_ERR, [IO.FileMode]::Create, [IO.FileAccess]::Write, [IO.FileShare]'ReadWrite, Delete', 1)
    $proc = [Diagnostics.Process]::Start($psi)
    $proc.StandardInput.AutoFlush = $true
    $t1 = $proc.StandardOutput.BaseStream.CopyToAsync($out)
    $t2 = $proc.StandardError.BaseStream.CopyToAsync($err)
    [IO.File]::WriteAllText($c.PID_FILE, "$($proc.Id)")

    $fails = 0
    $interval = [int]$c.HEALTH_INTERVAL
    $nextHealth = (Get-Date).AddSeconds($interval)
    $readyDeadline = $launched.AddSeconds([int]$c.DONE_TIMEOUT)
    $warnedNotReady = $false
    while (-not $proc.WaitForExit(500)) {
        Invoke-ConsoleQueue $proc
        if (-not (Test-Path -LiteralPath $c.READY_FLAG)) {
            if (Test-KcReadyLine) {
                New-Item -ItemType File -Force -Path $c.READY_FLAG | Out-Null
                Write-KcInfo "ready (pid $($proc.Id))"
            } elseif (-not $warnedNotReady -and (Get-Date) -gt $readyDeadline) {
                Write-KcWarn "no 'Done (' within $($c.DONE_TIMEOUT)s"
                $warnedNotReady = $true
            }
        }
        if ((Get-Date) -ge $nextHealth) {
            Invoke-HealthCheck $proc ([ref]$fails)
            $nextHealth = (Get-Date).AddSeconds($interval)
        }
    }
    $proc.WaitForExit()
    try { [void]$t1.Wait(3000); [void]$t2.Wait(3000) } catch { }
    $out.Dispose(); $err.Dispose()
    $rc = $proc.ExitCode
    foreach ($f in $c.PID_FILE, $c.READY_FLAG) { Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue }
    [pscustomobject]@{ ExitCode = $rc; Launched = $launched }
}

function Invoke-Supervisor {
    if (-not (Enter-KcLock supervisor)) { Exit-Kc 4 'another supervisor is running' }
    Invoke-Preflight
    Remove-Item -LiteralPath $c.CRASH_LIMIT_FLAG -Force -ErrorAction SilentlyContinue
    $backoff = @(10, 30, 60)
    $streak = 0
    while ($true) {
        $r = Invoke-Once
        $class = Get-ExitClass $r.ExitCode $r.Launched
        switch ($class) {
            0 { exit 0 }
            10 { $streak = 0 }
            5 { exit 5 }
            default {
                $wait = $backoff[[Math]::Min($streak, 2)]
                if ($c.BACKOFF_OVERRIDE -ne '') { $wait = [int]$c.BACKOFF_OVERRIDE }
                $streak++
                Write-KcInfo "restarting in ${wait}s"
                Start-Sleep -Seconds $wait
                if (Test-Path -LiteralPath $c.CLEAN_STOP) { exit 0 }
            }
        }
    }
}

function Invoke-Detach {
    if (Get-KcServerPid) { Exit-Kc 0 "already running (pid $(Get-KcServerPid))" }
    if (Test-KcLockHeld supervisor) {
        if (Wait-KcReady ([int]$c.DONE_TIMEOUT)) { Exit-Kc 0 'server is up' }
        Exit-Kc 1 "supervisor is running but the server is not ready; see $($c.CONSOLE_LOG)"
    }
    Invoke-Preflight
    foreach ($f in $c.READY_FLAG, $c.CLEAN_STOP) { Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue }
    [IO.File]::WriteAllText($c.CONSOLE_LOG, '')
    $task = $null
    if ((Test-KcWindows) -and (Get-KcMode) -eq 'tasks') {
        $task = Get-ScheduledTask -TaskPath "\Keepcraft\$($c.SERVER_NAME)\" -TaskName 'Server' -ErrorAction SilentlyContinue
    }
    if ($task) {
        Start-ScheduledTask -InputObject $task
        Write-KcInfo "started scheduled task \Keepcraft\$($c.SERVER_NAME)\Server"
    } else {
        $a = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $PSCommandPath, '-OpsEnv', $c.OPS_ENV)
        $sp = @{
            FilePath               = (Get-KcHostExe)
            ArgumentList           = $a
            RedirectStandardOutput = (Join-Path $c.STATE_DIR 'supervisor.out.log')
            RedirectStandardError  = (Join-Path $c.STATE_DIR 'supervisor.log')
        }
        if (Test-KcWindows) { $sp.WindowStyle = 'Hidden' }
        Start-Process @sp | Out-Null
        Write-KcInfo 'started supervisor in the background'
    }
    # the supervisor may not have written the ready flag yet; wait for a fresh one
    if (Wait-KcReady ([int]$c.DONE_TIMEOUT)) {
        if ($Json) { Get-KcStatus | ConvertTo-Json -Depth 6 -Compress }
        Exit-Kc 0 'server is up'
    }
    Exit-Kc 1 "server did not report 'Done (' within $($c.DONE_TIMEOUT)s; see $($c.CONSOLE_LOG)"
}

if ($Detach) { Invoke-Detach } else { Invoke-Supervisor }
