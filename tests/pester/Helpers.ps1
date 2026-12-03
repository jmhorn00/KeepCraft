# Shared setup for the Pester suites: throwaway server dir + fake java (tests/fixtures).
$script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '../..')).Path
$script:Ops = Join-Path $RepoRoot 'ops/windows'
Import-Module (Join-Path $Ops 'Keepcraft.psm1') -Force -DisableNameChecking
$script:HostExe = (Get-Process -Id $PID).Path

function Get-FreePort {
    $l = New-Object Net.Sockets.TcpListener([Net.IPAddress]::Loopback, 0)
    $l.Start(); $p = $l.LocalEndpoint.Port; $l.Stop(); $p
}

function New-KcTestServer {
    param([hashtable]$Extra = @{})
    $root = Join-Path ([IO.Path]::GetTempPath()) ("kc-" + [Guid]::NewGuid().ToString('N').Substring(0, 8))
    $server = Join-Path $root 'server'; $backups = Join-Path $root 'backups'; $ops = Join-Path $root 'ops'
    New-Item -ItemType Directory -Force -Path $server, $backups, $ops | Out-Null
    $game = Get-FreePort; $rcon = Get-FreePort
    Set-Content -LiteralPath (Join-Path $server 'server.properties') -Value @("server-port=$game", 'enable-rcon=true', "rcon.port=$rcon", 'rcon.password=testpw')
    Set-Content -LiteralPath (Join-Path $server 'eula.txt') -Value 'eula=true'
    Set-Content -LiteralPath (Join-Path $server 'server.jar') -Value ''
    $java = if (Test-KcWindows) { Join-Path $RepoRoot 'tests/fixtures/fake-java.cmd' } else { Join-Path $RepoRoot 'tests/fixtures/fake-java' }
    $cfg = [ordered]@{
        SERVER_NAME = 'test-01'; SERVER_DIR = $server; SERVER_JAR = 'server.jar'; JAVA = $java
        MIN_RAM = '64M'; MAX_RAM = '128M'; JVM_FLAGS = 'none'; MC_VERSION = '1.21.4'; RCON_PORT = "$rcon"
        STOP_TIMEOUT = '10'; DONE_TIMEOUT = '30'; CRASH_MAX = '2'; CRASH_WINDOW = '600'
        RESTART_AT = '04:00'; RESTART_WARN = '2,1'; RESTART_POLICY = 'empty-or-max'; RESTART_MAX_DELAY = '1h'
        RESTART_POLL = '1'; HEALTH_RCON_TIMEOUT = '1'; HEALTH_FAILS = '2'; HEALTH_INTERVAL = '1'
        BACKUP_DIR = $backups; NOTIFY_TARGETS = ''; NOTIFY_LEVEL = 'info'; BACKOFF_OVERRIDE = '0'
    }
    foreach ($k in $Extra.Keys) { $cfg[$k] = $Extra[$k] }
    $envFile = Join-Path $ops 'ops.env'
    Set-Content -LiteralPath $envFile -Value ($cfg.Keys | ForEach-Object { "$_=$($cfg[$_])" })
    [pscustomobject]@{ Root = $root; Server = $server; Backups = $backups; OpsEnv = $envFile; RconPort = $rcon; GamePort = $game
        State = (Join-Path $server '.keepcraft') }
}

function Invoke-Ops {
    param([string]$Script, [string[]]$Arguments = @(), [Parameter(Mandatory)]$T, [int]$TimeoutSec = 180)
    $a = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', (Join-Path $Ops $Script)) + $Arguments + @('-OpsEnv', $T.OpsEnv)
    $r = Invoke-KcNative -FilePath $HostExe -ArgumentList $a -TimeoutSec $TimeoutSec
    [pscustomobject]@{ Code = $r.ExitCode; Out = $r.Output; Err = $r.Error; All = "$($r.Output)`n$($r.Error)" }
}

function Set-Fake { param($T, [string]$Json) Set-Content -LiteralPath (Join-Path $T.Server 'fake.json') -Value $Json }
function Get-ServerPidFile { param($T) $f = Join-Path $T.State 'server.pid'; if (Test-Path $f) { (Get-Content $f -Raw).Trim() } }
function Get-Commands { param($T) $f = Join-Path $T.Server 'fake-commands.log'; if (Test-Path $f) { @(Get-Content $f) } else { @() } }

function Wait-Until {
    param([scriptblock]$Condition, [int]$TimeoutSec = 20)
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    while ((Get-Date) -lt $deadline) { if (& $Condition) { return $true }; Start-Sleep -Milliseconds 250 }
    $false
}

function Remove-KcTestServer {
    param($T)
    if (-not $T) { return }
    New-Item -ItemType File -Force -Path (Join-Path $T.State 'clean-stop') -ErrorAction SilentlyContinue | Out-Null
    $p = Get-ServerPidFile $T
    if ($p) {
        if (Test-KcWindows) { & taskkill.exe /PID $p /T /F 2>&1 | Out-Null } else { Stop-Process -Id $p -Force -ErrorAction SilentlyContinue }
    }
    # supervisors started for this server
    if (Test-KcWindows) {
        Get-CimInstance Win32_Process | Where-Object { $_.CommandLine -and $_.CommandLine.Contains($T.OpsEnv) } |
            ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
    } else {
        & pkill -f ([regex]::Escape($T.OpsEnv)) 2>$null
    }
    Start-Sleep -Milliseconds 500
    Remove-Item -LiteralPath $T.Root -Recurse -Force -ErrorAction SilentlyContinue
}
