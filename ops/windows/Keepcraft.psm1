# Keepcraft ops module for Windows (PowerShell 5.1 and 7). Also runs under pwsh on Linux for tests.
# Config: ops\ops.env, then ops\ops.secrets.env (overrides). Same KEY=value files as bash.
Set-StrictMode -Version 2.0

# ---------------------------------------------------------------- exit codes
$script:E_OK = 0; $script:E_FAILED = 1; $script:E_UNREACHABLE = 2
$script:E_CONFIG = 3; $script:E_SKIPPED = 4; $script:E_GAVE_UP = 5

$script:IsWin = ($PSVersionTable.PSEdition -eq 'Desktop') -or ((Get-Variable IsWindows -ErrorAction SilentlyContinue) -and $IsWindows)
$script:KC = $null
$script:Locks = @{}
$script:Utf8 = New-Object System.Text.UTF8Encoding $false
$script:ScriptName = 'kc'

function Get-KcExitCodes {
    [ordered]@{ OK = 0; FAILED = 1; UNREACHABLE = 2; CONFIG = 3; SKIPPED = 4; GAVE_UP = 5 }
}

function Test-KcWindows { $script:IsWin }

# ---------------------------------------------------------------- env files
function Read-KcEnvText {
    param([string]$Text, [string]$Source = '<string>')
    $out = [ordered]@{}
    $n = 0
    foreach ($raw in ($Text -split "`r?`n")) {
        $n++
        $line = $raw.Trim()
        if ($line -eq '' -or $line.StartsWith('#')) { continue }
        if ($line.StartsWith('export ')) { $line = $line.Substring(7).TrimStart() }
        $eq = $line.IndexOf('=')
        if ($eq -lt 0) { throw "${Source}:${n}: expected KEY=value, got '$raw'" }
        $key = $line.Substring(0, $eq).Trim()
        if ($key -notmatch '^[A-Za-z_][A-Za-z0-9_]*$') { throw "${Source}:${n}: invalid key '$key'" }
        $value = $line.Substring($eq + 1).Trim()
        if ($value.Length -gt 0 -and ($value[0] -eq '"' -or $value[0] -eq "'")) {
            $q = $value[0]
            $end = $value.IndexOf($q, 1)
            if ($end -lt 0) { throw "${Source}:${n}: unterminated quote" }
            $value = $value.Substring(1, $end - 1)
        } else {
            $hash = $value.IndexOf(' #')
            if ($hash -ge 0) { $value = $value.Substring(0, $hash).TrimEnd() }
        }
        $out[$key] = $value
    }
    $out
}

function Read-KcEnvFile {
    param([Parameter(Mandatory)][string]$Path)
    Read-KcEnvText -Text ([IO.File]::ReadAllText($Path)) -Source $Path
}

$script:Defaults = [ordered]@{
    SERVER_JAR = 'server.jar'; JAVA = 'java'; MIN_RAM = '2G'; MAX_RAM = '4G'; JVM_FLAGS = 'aikar'
    MC_VERSION = ''; RCON_HOST = '127.0.0.1'; RCON_PORT = '25575'; WORLD_DIRS = 'world'
    STOP_TIMEOUT = '90'; DONE_TIMEOUT = '180'; CRASH_MAX = '5'; CRASH_WINDOW = '600'
    RESTART_AT = '04:00'; RESTART_WARN = '600,300,60,30,10'; RESTART_POLICY = 'empty-or-max'
    RESTART_MAX_DELAY = '3h'; RESTART_IDLE_EARLY = 'false'; IDLE_MINUTES = '30'; RESTART_POLL = '300'
    HEALTH_RCON_TIMEOUT = '10'; HEALTH_FAILS = '3'; HEALTH_INTERVAL = '60'
    BACKUP_ENGINE = 'tar'; BACKUP_EVERY = '6h'; KEEP_HOURLY = '24'; KEEP_DAILY = '7'; KEEP_WEEKLY = '4'
    OFFSITE_RCLONE = ''; LOG_KEEP_DAYS = '14'; CRASH_KEEP = '20'
    NOTIFY_TARGETS = ''; NOTIFY_LEVEL = 'warn'; SAVE_TIMEOUT = '60'; BACKOFF_OVERRIDE = ''
}

# Load ops.env (+ secrets) into the module config and return it.
function Import-KcConfig {
    param([string]$OpsEnv)
    if (-not $OpsEnv) { $OpsEnv = $env:OPS_ENV }
    if (-not $OpsEnv) { $OpsEnv = Join-Path (Split-Path $PSScriptRoot -Parent) 'ops.env' }
    if (-not (Test-Path -LiteralPath $OpsEnv)) {
        Write-Host "keepcraft: config not found: $OpsEnv (copy ops\ops.env.example to ops\ops.env)"
        exit 3
    }
    $OpsEnv = (Resolve-Path -LiteralPath $OpsEnv).Path
    $cfg = [ordered]@{}
    foreach ($k in $script:Defaults.Keys) { $cfg[$k] = $script:Defaults[$k] }
    $main = Read-KcEnvFile $OpsEnv
    foreach ($k in $main.Keys) { $cfg[$k] = $main[$k] }
    $secrets = Join-Path (Split-Path $OpsEnv -Parent) 'ops.secrets.env'
    if (Test-Path -LiteralPath $secrets) {
        $s = Read-KcEnvFile $secrets
        foreach ($k in $s.Keys) { $cfg[$k] = $s[$k] }
    }
    # empty values fall back to defaults (except where blank means "off")
    foreach ($k in $script:Defaults.Keys) {
        if ($cfg[$k] -eq '' -and $k -notin @('RESTART_AT', 'OFFSITE_RCLONE', 'MC_VERSION', 'NOTIFY_TARGETS', 'BACKOFF_OVERRIDE')) {
            $cfg[$k] = $script:Defaults[$k]
        }
    }
    foreach ($req in 'SERVER_NAME', 'SERVER_DIR') {
        if (-not $cfg.Contains($req) -or -not $cfg[$req]) { Write-Host "keepcraft: $req is required in ops.env"; exit 3 }
    }
    if (-not $cfg.Contains('BACKUP_DIR') -or -not $cfg.BACKUP_DIR) {
        $cfg.BACKUP_DIR = Join-Path (Join-Path (Split-Path $cfg.SERVER_DIR -Parent) 'backups') $cfg.SERVER_NAME
    }
    $state = Join-Path $cfg.SERVER_DIR '.keepcraft'
    $cfg.OPS_ENV = $OpsEnv
    $cfg.OPS_DIR = $PSScriptRoot
    $cfg.STATE_DIR = $state
    $cfg.PID_FILE = Join-Path $state 'server.pid'
    $cfg.CLEAN_STOP = Join-Path $state 'clean-stop'
    $cfg.RESTART_REQUESTED = Join-Path $state 'restart-requested'
    $cfg.RESTART_PENDING = Join-Path $state 'restart-pending'
    $cfg.CRASH_LOG = Join-Path $state 'crashes.log'
    $cfg.CRASH_LIMIT_FLAG = Join-Path $state 'crash-limit'
    $cfg.READY_FLAG = Join-Path $state 'ready'
    $cfg.LAST_BACKUP = Join-Path $state 'last-backup.json'
    $cfg.CONSOLE_LOG = Join-Path $state 'console.log'
    $cfg.CONSOLE_ERR = Join-Path $state 'console.err.log'
    $cfg.CONSOLE_QUEUE = Join-Path $state 'console.queue'
    $cfg.OPS_LOG = Join-Path $state 'ops.log'
    $cfg.MODE_FILE = Join-Path $state 'mode'
    $cfg.PROPS = Join-Path $cfg.SERVER_DIR 'server.properties'
    if (-not (Test-Path -LiteralPath $state)) { New-Item -ItemType Directory -Force -Path $state | Out-Null }
    $env:OPS_ENV = $OpsEnv
    $script:KC = $cfg
    $cfg
}

function Get-KcConfig {
    if (-not $script:KC) { throw 'Import-KcConfig has not been called' }
    $script:KC
}

function Set-KcScriptName { param([string]$Name) $script:ScriptName = $Name }

# ---------------------------------------------------------------- logging
function Write-KcLog {
    param([ValidateSet('INFO', 'WARN', 'ERROR')][string]$Level, [string]$Message)
    $line = '{0} [{1}] {2}: {3}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $script:ScriptName, $Level, $Message
    [Console]::Error.WriteLine($line)
    if ($script:KC -and (Test-Path -LiteralPath $script:KC.STATE_DIR)) {
        try { [IO.File]::AppendAllText($script:KC.OPS_LOG, $line + [Environment]::NewLine, $script:Utf8) } catch { }
    }
}
function Write-KcInfo { param([string]$Message) Write-KcLog INFO $Message }
function Write-KcWarn { param([string]$Message) Write-KcLog WARN $Message }
function Write-KcErr { param([string]$Message) Write-KcLog ERROR $Message }
function Exit-Kc {
    param([int]$Code, [string]$Message)
    if ($Message) { if ($Code -eq 0) { Write-KcInfo $Message } else { Write-KcErr $Message } }
    exit $Code
}

# ---------------------------------------------------------------- small utils
function ConvertTo-KcSeconds {
    param([string]$Duration)
    $d = "$Duration".Trim()
    if ($d -eq '') { return 0 }
    if ($d -notmatch '^(\d+)\s*([smhdw]?)$') { throw "bad duration '$Duration'" }
    $mult = @{ '' = 1; s = 1; m = 60; h = 3600; d = 86400; w = 604800 }[$Matches[2]]
    [int]$Matches[1] * $mult
}

function Get-KcNowIso { (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ') }

function ConvertFrom-KcIso {
    param([string]$Iso)
    [DateTime]::ParseExact($Iso, 'yyyy-MM-ddTHH:mm:ssZ', [Globalization.CultureInfo]::InvariantCulture,
        [Globalization.DateTimeStyles]::AdjustToUniversal -bor [Globalization.DateTimeStyles]::AssumeUniversal)
}

function Write-KcJson {
    param([string]$Path, $Object)
    $tmp = "$Path.tmp"
    [IO.File]::WriteAllText($tmp, ($Object | ConvertTo-Json -Depth 6) + "`n", $script:Utf8)
    Move-Item -LiteralPath $tmp -Destination $Path -Force
}

function Read-KcJson {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    try { Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json } catch { $null }
}

function Read-KcSharedText {
    # read a file another process is writing to
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return '' }
    $fs = $null
    try {
        $fs = New-Object IO.FileStream($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]'ReadWrite, Delete')
        $sr = New-Object IO.StreamReader($fs)
        $sr.ReadToEnd()
    } catch { '' } finally { if ($fs) { $fs.Dispose() } }
}

function Invoke-KcNative {
    # Run a program and capture stdout+stderr. Output goes through temp files, not pipes: on Windows
    # a grandchild (e.g. a detached supervisor) inherits pipe handles and would keep them open, so a
    # pipe read would never see EOF. Also avoids PowerShell 5.1 NativeCommandError surprises.
    param([string]$FilePath, [string[]]$ArgumentList = @(), [string]$WorkingDirectory, [int]$TimeoutSec = 600)
    $outFile = [IO.Path]::GetTempFileName()
    $errFile = [IO.Path]::GetTempFileName()
    try {
        $sp = @{
            FilePath               = $FilePath
            RedirectStandardOutput = $outFile
            RedirectStandardError  = $errFile
            PassThru               = $true
            NoNewWindow            = $true
        }
        $argString = ConvertTo-KcArgString $ArgumentList
        if ($argString) { $sp.ArgumentList = $argString }
        if ($WorkingDirectory) { $sp.WorkingDirectory = $WorkingDirectory }
        $p = Start-Process @sp
        [void]$p.Handle  # cache the handle so ExitCode survives exit
        if (-not $p.WaitForExit($TimeoutSec * 1000)) {
            try { $p.Kill() } catch { }
            return [pscustomobject]@{ ExitCode = 124; Output = (Read-KcSharedText $outFile); Error = 'timeout' }
        }
        [pscustomobject]@{ ExitCode = $p.ExitCode; Output = (Read-KcSharedText $outFile); Error = (Read-KcSharedText $errFile) }
    } finally {
        Remove-Item -LiteralPath $outFile, $errFile -Force -ErrorAction SilentlyContinue
    }
}

function ConvertTo-KcArgString {
    param([string[]]$Arguments)
    $parts = foreach ($a in $Arguments) {
        if ($null -eq $a) { continue }
        if ($a -eq '' -or $a -match '[\s"]') { '"' + ($a -replace '(\\*)"', '$1$1\"' -replace '(\\+)$', '$1$1') + '"' } else { $a }
    }
    ($parts -join ' ')
}

# ---------------------------------------------------------------- server.properties
function Get-KcProps {
    param([string]$Path)
    if (-not $Path) { $Path = (Get-KcConfig).PROPS }
    $out = @{}
    if (Test-Path -LiteralPath $Path) {
        foreach ($line in [IO.File]::ReadAllLines($Path)) {
            if ($line -and -not $line.StartsWith('#') -and $line.Contains('=')) {
                $i = $line.IndexOf('=')
                $out[$line.Substring(0, $i).Trim()] = $line.Substring($i + 1).Trim()
            }
        }
    }
    $out
}

function Set-KcProps {
    param([string]$Path, [hashtable]$Values)
    $lines = New-Object Collections.Generic.List[string]
    if (Test-Path -LiteralPath $Path) { $lines.AddRange([string[]][IO.File]::ReadAllLines($Path)) }
    $seen = @{}
    for ($i = 0; $i -lt $lines.Count; $i++) {
        $l = $lines[$i]
        if ($l.Contains('=') -and -not $l.StartsWith('#')) {
            $k = $l.Substring(0, $l.IndexOf('=')).Trim()
            if ($Values.ContainsKey($k)) { $lines[$i] = "$k=$($Values[$k])"; $seen[$k] = $true }
        }
    }
    foreach ($k in $Values.Keys) { if (-not $seen.ContainsKey($k)) { $lines.Add("$k=$($Values[$k])") } }
    [IO.File]::WriteAllText("$Path.tmp", (($lines -join "`n") + "`n"), $script:Utf8)
    Move-Item -LiteralPath "$Path.tmp" -Destination $Path -Force
}

function Enable-KcRcon {
    $c = Get-KcConfig
    $p = Get-KcProps $c.PROPS
    $pw = if ($p.ContainsKey('rcon.password')) { $p['rcon.password'] } else { '' }
    $on = $p.ContainsKey('enable-rcon') -and $p['enable-rcon'] -eq 'true'
    if ($on -and $pw) { return $false }
    if (-not $pw) {
        $chars = [char[]]'ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789'
        $bytes = New-Object byte[] 24
        [Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($bytes)
        $pw = -join ($bytes | ForEach-Object { $chars[$_ % $chars.Length] })
    }
    Set-KcProps $c.PROPS @{ 'enable-rcon' = 'true'; 'rcon.port' = $c.RCON_PORT; 'rcon.password' = $pw; 'broadcast-rcon-to-ops' = 'false' }
    Write-KcInfo "enabled RCON on port $($c.RCON_PORT) with a generated password (in server.properties)"
    $true
}

# ---------------------------------------------------------------- RCON
function Send-Rcon {
    <#
    .SYNOPSIS Send one RCON command. Throws on failure; $_.Exception.Data['KcCode'] is 2 (unreachable) or 3 (auth).
    #>
    param(
        [Parameter(Mandatory)][string]$Command,
        [string]$HostName,
        [int]$Port,
        [string]$Password,
        [int]$TimeoutSec = 10
    )
    $c = $script:KC
    if (-not $HostName) { $HostName = if ($c) { $c.RCON_HOST } else { '127.0.0.1' } }
    if (-not $Port -and $c) {
        $p = Get-KcProps $c.PROPS
        $Port = if ($p.ContainsKey('rcon.port')) { [int]$p['rcon.port'] } else { [int]$c.RCON_PORT }
    }
    if (-not $Password -and $c) { $Password = Get-KcRconPassword }
    if (-not $Password) { $ex = New-Object Exception 'rcon: no password'; $ex.Data['KcCode'] = 3; throw $ex }

    $client = New-Object Net.Sockets.TcpClient
    try {
        $ar = $client.BeginConnect($HostName, $Port, $null, $null)
        if (-not $ar.AsyncWaitHandle.WaitOne($TimeoutSec * 1000)) { throw "connect timeout" }
        $client.EndConnect($ar)
        $client.ReceiveTimeout = $TimeoutSec * 1000
        $client.SendTimeout = $TimeoutSec * 1000
        $s = $client.GetStream()

        $send = {
            param([int]$id, [int]$type, [string]$body)
            $payload = [Text.Encoding]::UTF8.GetBytes($body)
            $buf = New-Object byte[] (14 + $payload.Length)
            [BitConverter]::GetBytes([int](10 + $payload.Length)).CopyTo($buf, 0)
            [BitConverter]::GetBytes($id).CopyTo($buf, 4)
            [BitConverter]::GetBytes($type).CopyTo($buf, 8)
            $payload.CopyTo($buf, 12)
            $s.Write($buf, 0, $buf.Length)
        }
        $readExact = {
            param([int]$n)
            $buf = New-Object byte[] $n
            $got = 0
            while ($got -lt $n) {
                $r = $s.Read($buf, $got, $n - $got)
                if ($r -le 0) { throw 'connection closed' }
                $got += $r
            }
            , $buf
        }
        $read = {
            $len = [BitConverter]::ToInt32((& $readExact 4), 0)
            $data = & $readExact $len
            [pscustomobject]@{
                Id   = [BitConverter]::ToInt32($data, 0)
                Type = [BitConverter]::ToInt32($data, 4)
                Body = [Text.Encoding]::UTF8.GetString($data, 8, [Math]::Max(0, $len - 10))
            }
        }

        & $send 1 3 $Password
        do { $pkt = & $read } while ($pkt.Type -ne 2)
        if ($pkt.Id -eq -1) { $ex = New-Object Exception 'rcon: authentication failed'; $ex.Data['KcCode'] = 3; throw $ex }

        & $send 2 2 $Command
        & $send 3 2 ''
        $sb = New-Object Text.StringBuilder
        while ($true) {
            $pkt = & $read
            if ($pkt.Id -eq 3) { break }
            if ($pkt.Id -eq 2) { [void]$sb.Append($pkt.Body) }
        }
        $sb.ToString()
    } catch {
        $inner = $_.Exception
        while ($inner.InnerException -and -not $inner.Data.Contains('KcCode')) { $inner = $inner.InnerException }
        if ($inner.Data.Contains('KcCode')) { throw $inner }
        $ex = New-Object Exception ("rcon: {0}:{1}: {2}" -f $HostName, $Port, $_.Exception.Message)
        $ex.Data['KcCode'] = 2
        throw $ex
    } finally {
        $client.Close()
    }
}

function Get-KcRconPassword {
    $c = Get-KcConfig
    if ($c.Contains('RCON_PASSWORD') -and $c.RCON_PASSWORD) { return $c.RCON_PASSWORD }
    $p = Get-KcProps $c.PROPS
    if ($p.ContainsKey('rcon.password')) { $p['rcon.password'] } else { '' }
}

function Test-KcRconEnabled {
    $p = Get-KcProps (Get-KcConfig).PROPS
    ($p.ContainsKey('enable-rcon') -and $p['enable-rcon'] -eq 'true') -and [bool](Get-KcRconPassword)
}

# RCON first; otherwise queue the line for the supervisor to write to the server's stdin.
function Invoke-KcConsole {
    param([string]$Command, [int]$TimeoutSec = 10)
    $c = Get-KcConfig
    if (Test-KcRconEnabled) {
        try { return (Send-Rcon -Command $Command -TimeoutSec $TimeoutSec) } catch { }
    }
    if ((Get-KcServerPid) -and (Test-KcLockHeld supervisor)) {
        [IO.File]::AppendAllText($c.CONSOLE_QUEUE, $Command + "`n", $script:Utf8)
        return ''
    }
    throw 'console unreachable'
}

function Send-KcSay {
    param([string]$Message)
    try { [void](Invoke-KcConsole "say $Message") } catch { }
}

function ConvertFrom-KcPlayerList {
    param([string]$Text)
    if ($Text -match 'There are (\d+) (?:of a max of|out of maximum) (\d+) players online:?\s*(.*)') {
        $names = @($Matches[3] -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
        return [pscustomobject]@{ Online = [int]$Matches[1]; Max = [int]$Matches[2]; Names = $names }
    }
    if ($Text -match '(\d+)\s*/\s*(\d+)') {
        return [pscustomobject]@{ Online = [int]$Matches[1]; Max = [int]$Matches[2]; Names = @() }
    }
    [pscustomobject]@{ Online = 0; Max = $null; Names = @() }
}

function Get-KcPlayers {
    param([int]$TimeoutSec = 10)
    ConvertFrom-KcPlayerList (Send-Rcon -Command 'list' -TimeoutSec $TimeoutSec)
}

# -1 when unreachable
function Get-KcPlayerCount {
    param([int]$TimeoutSec = 10)
    try { (Get-KcPlayers -TimeoutSec $TimeoutSec).Online } catch { -1 }
}

function ConvertFrom-KcSpark {
    param([string]$Text)
    $t = $Text -replace '§.', ''
    $tps = $null; $mspt = $null
    if ($t -match 'TPS from last[^:]*:\s*\*?([\d.]+)') { $tps = [double]::Parse($Matches[1], [Globalization.CultureInfo]::InvariantCulture) }
    if ($t -match 'Tick durations[^:]*:\s*([\d.]+)/([\d.]+)') { $mspt = [double]::Parse($Matches[2], [Globalization.CultureInfo]::InvariantCulture) }
    [pscustomobject]@{ Tps = $tps; Mspt = $mspt }
}

# ---------------------------------------------------------------- process
function Get-KcServerPid {
    $c = Get-KcConfig
    if (-not (Test-Path -LiteralPath $c.PID_FILE)) { return $null }
    $raw = ([IO.File]::ReadAllText($c.PID_FILE)).Trim()
    if ($raw -notmatch '^\d+$') { return $null }
    $proc = Get-Process -Id ([int]$raw) -ErrorAction SilentlyContinue
    if ($proc -and -not $proc.HasExited) { [int]$raw } else { $null }
}

function Get-KcUptime {
    param([int]$ProcessId)
    $p = Get-Process -Id $ProcessId -ErrorAction SilentlyContinue
    if (-not $p) { return $null }
    try { [int]((Get-Date) - $p.StartTime).TotalSeconds } catch { $null }
}

function Wait-KcExit {
    param([int]$ProcessId, [int]$TimeoutSec)
    $p = Get-Process -Id $ProcessId -ErrorAction SilentlyContinue
    if (-not $p) { return $true }
    $p.WaitForExit($TimeoutSec * 1000)
}

function Stop-KcProcessTree {
    param([int]$ProcessId, [switch]$Force)
    if ($script:IsWin) {
        $a = @('/PID', "$ProcessId", '/T')
        if ($Force) { $a += '/F' }
        [void](Invoke-KcNative -FilePath 'taskkill.exe' -ArgumentList $a -TimeoutSec 30)
    } else {
        $sig = if ($Force) { '-KILL' } else { '-TERM' }
        [void](Invoke-KcNative -FilePath 'kill' -ArgumentList @($sig, "$ProcessId") -TimeoutSec 10)
    }
}

function Test-KcReadyLine {
    $c = Get-KcConfig
    (Read-KcSharedText $c.CONSOLE_LOG).Contains('Done (')
}

function Wait-KcReady {
    param([int]$TimeoutSec, [int]$ProcessId = 0)
    $c = Get-KcConfig
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    while ((Get-Date) -lt $deadline) {
        if (Test-Path -LiteralPath $c.READY_FLAG) { return $true }
        if ($ProcessId -and -not (Get-Process -Id $ProcessId -ErrorAction SilentlyContinue)) { return $false }
        Start-Sleep -Milliseconds 500
    }
    $false
}

# ---------------------------------------------------------------- locks
# File locks: an exclusive handle held for the life of the process. Released automatically if it dies.
function Enter-KcLock {
    param([string]$Name, [int]$WaitSec = 0)
    $c = Get-KcConfig
    $path = Join-Path $c.STATE_DIR "$Name.lock"
    $deadline = (Get-Date).AddSeconds($WaitSec)
    do {
        try {
            $fs = [IO.File]::Open($path, [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
            $bytes = [Text.Encoding]::ASCII.GetBytes("$PID")
            $fs.SetLength(0); $fs.Write($bytes, 0, $bytes.Length); $fs.Flush()
            $script:Locks[$Name] = $fs
            return $true
        } catch [IO.IOException] {
            Start-Sleep -Milliseconds 200
        }
    } while ((Get-Date) -lt $deadline)
    $false
}

function Exit-KcLock {
    param([string]$Name)
    if ($script:Locks.ContainsKey($Name)) { $script:Locks[$Name].Dispose(); $script:Locks.Remove($Name) }
}

function Test-KcLockHeld {
    param([string]$Name)
    if ($script:Locks.ContainsKey($Name)) { return $true }
    $path = Join-Path (Get-KcConfig).STATE_DIR "$Name.lock"
    if (-not (Test-Path -LiteralPath $path)) { return $false }
    try {
        $fs = [IO.File]::Open($path, [IO.FileMode]::Open, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
        $fs.Dispose()
        $false
    } catch [IO.IOException] { $true } catch { $false }
}

# ---------------------------------------------------------------- notify
$script:EventLevels = @{
    crash = 'warn'; crash_limit = 'error'; hung_server = 'error'; backup_failed = 'error'; backup_stale = 'error'
    disk_low = 'warn'; restore_test_failed = 'error'; restart_skipped = 'info'; deploy_ok = 'info'; deploy_rolled_back = 'error'
}
$script:LevelNum = @{ info = 10; warn = 20; error = 30 }

function Get-KcEventLevel {
    param([string]$EventName)
    if ($script:EventLevels.ContainsKey($EventName)) { $script:EventLevels[$EventName] } else { 'error' }
}

function Invoke-KcHttpPost {
    param([string]$Uri, [string]$Body, [hashtable]$Headers = @{}, [string]$ContentType = 'application/json')
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    $bytes = $script:Utf8.GetBytes($Body)
    Invoke-RestMethod -Method Post -Uri $Uri -Body $bytes -ContentType "$ContentType; charset=utf-8" -Headers $Headers -TimeoutSec 15 -UseBasicParsing | Out-Null
}

function Send-KcNotifyTarget {
    param([string]$Target, [string]$EventName, [string]$Level, [string]$Message)
    $c = Get-KcConfig
    $title = "[$($c.SERVER_NAME)] $EventName ($Level)"
    $get = { param($k) if ($c.Contains($k)) { $c[$k] } else { '' } }
    switch ($Target) {
        'discord' {
            $u = & $get 'DISCORD_WEBHOOK_URL'; if (-not $u) { throw 'DISCORD_WEBHOOK_URL not set' }
            $content = "**$title**`n$Message"; if ($content.Length -gt 1900) { $content = $content.Substring(0, 1900) }
            Invoke-KcHttpPost $u (@{ username = 'Keepcraft'; content = $content } | ConvertTo-Json -Compress)
        }
        'slack' {
            $u = & $get 'SLACK_WEBHOOK_URL'; if (-not $u) { throw 'SLACK_WEBHOOK_URL not set' }
            Invoke-KcHttpPost $u (@{ text = "*$title*`n$Message" } | ConvertTo-Json -Compress)
        }
        'ntfy' {
            $u = & $get 'NTFY_URL'; if (-not $u) { throw 'NTFY_URL not set' }
            $h = @{ Title = $title; Priority = @{ error = '5'; warn = '4'; info = '3' }[$Level] }
            $tok = & $get 'NTFY_TOKEN'; if ($tok) { $h.Authorization = "Bearer $tok" }
            Invoke-KcHttpPost $u $Message $h 'text/plain'
        }
        'webhook' {
            $u = & $get 'WEBHOOK_URL'; if (-not $u) { throw 'WEBHOOK_URL not set' }
            Invoke-KcHttpPost $u ([ordered]@{ server = $c.SERVER_NAME; event = $EventName; level = $Level; message = $Message; at = (Get-KcNowIso) } | ConvertTo-Json -Compress)
        }
        'email' {
            $to = & $get 'EMAIL_TO'; if (-not $to) { throw 'EMAIL_TO not set' }
            $smtpHost = & $get 'SMTP_HOST'; if (-not $smtpHost) { $smtpHost = 'localhost' }
            $port = & $get 'SMTP_PORT'; if (-not $port) { $port = '25' }
            $from = & $get 'SMTP_FROM'; if (-not $from) { $from = 'keepcraft@localhost' }
            $smtp = New-Object Net.Mail.SmtpClient($smtpHost, [int]$port)
            $user = & $get 'SMTP_USER'
            if ($user) { $smtp.EnableSsl = $true; $smtp.Credentials = New-Object Net.NetworkCredential($user, (& $get 'SMTP_PASSWORD')) }
            $smtp.Send($from, $to, $title, $Message)
        }
        default { throw "unknown notify target '$Target'" }
    }
}

function Send-KcNotify {
    param([string]$EventName, [string]$Message)
    $c = Get-KcConfig
    $level = Get-KcEventLevel $EventName
    Write-KcLog $level.ToUpper() "notify ${EventName}: $Message"
    $threshold = $script:LevelNum[$c.NOTIFY_LEVEL]; if (-not $threshold) { $threshold = 20 }
    if ($script:LevelNum[$level] -lt $threshold) { return }
    foreach ($t in ($c.NOTIFY_TARGETS -split ',')) {
        $t = $t.Trim()
        if (-not $t) { continue }
        try { Send-KcNotifyTarget -Target $t -EventName $EventName -Level $level -Message $Message }
        catch { Write-KcWarn "notify target $t failed: $($_.Exception.Message)" }
    }
}

# ---------------------------------------------------------------- crashes, countdown, misc
function Add-KcCrash {
    # Record a crash. Returns $true while under CRASH_MAX in CRASH_WINDOW.
    $c = Get-KcConfig
    $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    [IO.File]::AppendAllText($c.CRASH_LOG, "$now`n", $script:Utf8)
    (Get-KcCrashCount) -le [int]$c.CRASH_MAX
}

function Get-KcCrashCount {
    $c = Get-KcConfig
    if (-not (Test-Path -LiteralPath $c.CRASH_LOG)) { return 0 }
    $cutoff = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() - [int]$c.CRASH_WINDOW
    @([IO.File]::ReadAllLines($c.CRASH_LOG) | Where-Object { $_ -match '^\d+$' -and [long]$_ -ge $cutoff }).Count
}

function Invoke-KcCountdown {
    param([int]$MaxSeconds, [string]$Message)
    $c = Get-KcConfig
    $marks = @($c.RESTART_WARN -split ',' | Where-Object { $_ -match '^\d+$' } | ForEach-Object { [int]$_ } | Where-Object { $_ -le $MaxSeconds })
    $prev = $null
    foreach ($m in $marks) {
        if ($null -ne $prev) { Start-Sleep -Seconds ($prev - $m) }
        if ($m -ge 60) { Send-KcSay "$Message in $([int]($m / 60)) min" } else { Send-KcSay "$Message in $m s" }
        $prev = $m
    }
    if ($null -ne $prev) { Start-Sleep -Seconds $prev }
}

function Get-KcMode {
    $c = Get-KcConfig
    if (Test-Path -LiteralPath $c.MODE_FILE) { ([IO.File]::ReadAllText($c.MODE_FILE)).Trim() } else { 'manual' }
}

function Get-KcDiskFree {
    param([string]$Path)
    try {
        $root = [IO.Path]::GetPathRoot((Resolve-Path -LiteralPath $Path).Path)
        if (-not $script:IsWin) {
            $r = Invoke-KcNative -FilePath 'df' -ArgumentList @('-PB1', $Path) -TimeoutSec 10
            return [long](($r.Output -split "`n")[1] -split '\s+')[3]
        }
        (New-Object IO.DriveInfo($root)).AvailableFreeSpace
    } catch { $null }
}

function Get-KcMcVersion {
    $c = Get-KcConfig
    if ($c.MC_VERSION) { return $c.MC_VERSION }
    foreach ($lock in (Join-Path $c.SERVER_DIR 'keepcraft.lock'), (Join-Path (Split-Path (Split-Path $c.OPS_DIR -Parent) -Parent) 'keepcraft.lock')) {
        if (Test-Path -LiteralPath $lock) {
            $m = Select-String -LiteralPath $lock -Pattern '^minecraft\s*=\s*"([^"]+)"' | Select-Object -First 1
            if ($m) { return $m.Matches[0].Groups[1].Value }
        }
    }
    ''
}

function Get-KcLockMeta {
    param([string]$LockFile)
    $out = [ordered]@{ mc = $null; loader = $null; lock_hash = $null }
    if (-not (Test-Path -LiteralPath $LockFile)) { return $out }
    $out.lock_hash = 'sha256:' + (Get-FileHash -LiteralPath $LockFile -Algorithm SHA256).Hash.ToLower()
    $text = [IO.File]::ReadAllText($LockFile)
    if ($text -match '(?m)^minecraft\s*=\s*"([^"]+)"') { $out.mc = $Matches[1] }
    if ($text -match '(?ms)^\[loader\].*?^name\s*=\s*"([^"]+)".*?^version\s*=\s*"([^"]+)"') { $out.loader = "$($Matches[1]) $($Matches[2])" }
    $out
}

# Minecraft versions: 1.21.4 and year-based 26.1[.y] compare as int tuples.
function ConvertTo-KcMcVersion {
    param([string]$Version)
    if ($Version -notmatch '^(\d+)\.(\d+)(?:\.(\d+))?$') { throw "unsupported Minecraft version '$Version'" }
    $patch = if ($Matches[3]) { [int]$Matches[3] } else { 0 }
    New-Object Version ([int]$Matches[1]), ([int]$Matches[2]), $patch
}

function Compare-KcMcVersion {
    param([string]$A, [string]$B)
    (ConvertTo-KcMcVersion $A).CompareTo((ConvertTo-KcMcVersion $B))
}

function Get-KcJavaRequired {
    param([string]$McVersion)
    $v = ConvertTo-KcMcVersion $McVersion
    if ($v -ge [Version]'26.0.0') { return 25 }
    if ($v -ge [Version]'1.20.5') { return 21 }
    if ($v -ge [Version]'1.18.0') { return 17 }
    if ($v -ge [Version]'1.17.0') { return 16 }
    8
}

function Get-KcJavaMajor {
    param([string]$Java)
    $r = Invoke-KcNative -FilePath $Java -ArgumentList @('-version') -TimeoutSec 60
    $text = "$($r.Error)$($r.Output)"
    if ($text -notmatch 'version "(\d+)(?:\.(\d+))?') { throw "cannot parse java version from: $text" }
    $major = [int]$Matches[1]
    if ($major -eq 1 -and $Matches[2]) { $major = [int]$Matches[2] }
    $major
}

function Test-KcPortFree {
    param([int]$Port)
    $l = New-Object Net.Sockets.TcpListener([Net.IPAddress]::Any, $Port)
    try { $l.Start(); $true } catch { $false } finally { try { $l.Stop() } catch { } }
}

function Get-KcCrashSummary {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return '' }
    $text = [IO.File]::ReadAllText($Path)
    $parts = @()
    if ($text -match '(?m)^Description:\s*(.+)$') { $parts += $Matches[1].Trim() }
    if ($text -match '(?m)^([\w.$]+(?:Exception|Error)[^\r\n]*)$') { $parts += $Matches[1].Trim() }
    $s = $parts -join ' | '
    if ($s.Length -gt 500) { $s.Substring(0, 500) } else { $s }
}

# ---------------------------------------------------------------- backups
$script:BackupRe = '^(?<server>.+)_(?<date>\d{4}-\d{2}-\d{2})_(?<time>\d{4})(?<sec>\d{2})?\.(?<ext>tar\.zst|tar\.gz)$'

function Get-KcBackups {
    param([string]$Directory)
    if (-not (Test-Path -LiteralPath $Directory)) { return @() }
    $items = foreach ($f in Get-ChildItem -LiteralPath $Directory -File) {
        if ($f.Name -notmatch $script:BackupRe) { continue }
        $sec = if ($Matches['sec']) { $Matches['sec'] } else { '00' }
        $t = [DateTime]::ParseExact("$($Matches['date'])$($Matches['time'])$sec", 'yyyy-MM-ddHHmmss', [Globalization.CultureInfo]::InvariantCulture)
        [pscustomobject]@{ Path = $f.FullName; File = $f.Name; Time = $t; Size = $f.Length; Manifest = (Read-KcJson "$($f.FullName).json") }
    }
    @($items | Sort-Object Time -Descending)
}

function Get-KcGfsKeep {
    # Paths to keep. Backups must be sorted newest first.
    param([object[]]$Backups, [int]$Hourly, [int]$Daily, [int]$Weekly, [DateTime]$Now = (Get-Date))
    $keep = @{}; $sh = @{}; $sd = @{}; $sw = @{}
    $cal = [Globalization.CultureInfo]::InvariantCulture.Calendar
    foreach ($b in $Backups) {
        $t = $b.Time; $age = $Now - $t
        if ($b.Manifest -and ($b.Manifest.PSObject.Properties.Name -contains 'trigger') -and $b.Manifest.trigger -eq 'pre-deploy') { $keep[$b.Path] = $true }
        $hk = $t.ToString('yyyy-MM-dd HH'); $dk = $t.ToString('yyyy-MM-dd')
        $wk = '{0}-W{1}' -f $t.Year, $cal.GetWeekOfYear($t, [Globalization.CalendarWeekRule]::FirstFourDayWeek, [DayOfWeek]::Monday)
        if ($age.TotalHours -le $Hourly -and -not $sh.ContainsKey($hk)) { $keep[$b.Path] = $true }
        if ($age.TotalDays -le $Daily -and -not $sd.ContainsKey($dk)) { $keep[$b.Path] = $true }
        if ($age.TotalDays -le 7 * $Weekly -and -not $sw.ContainsKey($wk)) { $keep[$b.Path] = $true }
        $sh[$hk] = 1; $sd[$dk] = 1; $sw[$wk] = 1
    }
    if ($Backups.Count) { $keep[$Backups[0].Path] = $true }
    $keep
}

function Invoke-KcPrune {
    param([string]$Directory, [int]$Hourly, [int]$Daily, [int]$Weekly, [switch]$DryRun)
    $all = @(Get-KcBackups $Directory)
    $keep = Get-KcGfsKeep -Backups $all -Hourly $Hourly -Daily $Daily -Weekly $Weekly
    foreach ($b in $all) {
        if ($keep.ContainsKey($b.Path)) { continue }
        if (-not $DryRun) {
            Remove-Item -LiteralPath $b.Path -Force -ErrorAction SilentlyContinue
            Remove-Item -LiteralPath "$($b.Path).json" -Force -ErrorAction SilentlyContinue
        }
        $b.File
    }
}

function Get-KcTar {
    if ($script:IsWin) {
        $sys = Join-Path $env:SystemRoot 'System32\tar.exe'
        if (Test-Path -LiteralPath $sys) { return $sys }
    }
    $t = Get-Command tar -ErrorAction SilentlyContinue
    if ($t) { $t.Source } else { throw 'tar not found (Windows 10 1803+ ships tar.exe)' }
}

# ---------------------------------------------------------------- status
function Get-KcStatus {
    $c = Get-KcConfig
    $now = (Get-Date).ToUniversalTime()
    $st = [ordered]@{
        schema = 1; server = $c.SERVER_NAME; state = 'down'; pid = $null; uptime_s = $null
        players = [ordered]@{ online = 0; max = $null; names = @() }
        tps = $null; mspt = $null; mc = $null; release = $null
        last_backup = [ordered]@{ age_s = $null; ok = $null }
        last_restore_test = [ordered]@{ age_s = $null; ok = $null }
        crashes_in_window = (Get-KcCrashCount); disk_free_bytes = (Get-KcDiskFree $c.SERVER_DIR); restart_pending = $null
    }
    $mc = Get-KcMcVersion; if ($mc) { $st.mc = $mc }
    $cur = Join-Path $c.SERVER_DIR 'current'
    if (Test-Path -LiteralPath $cur) {
        $item = Get-Item -LiteralPath $cur -Force
        if ($item.PSObject.Properties.Name -contains 'Target' -and $item.Target) { $st.release = Split-Path (@($item.Target)[0]) -Leaf }
    }
    $lb = Read-KcJson $c.LAST_BACKUP
    if ($lb -and $lb.at) { $st.last_backup = [ordered]@{ age_s = [int]($now - (ConvertFrom-KcIso $lb.at)).TotalSeconds; ok = $lb.ok } }
    foreach ($b in Get-KcBackups $c.BACKUP_DIR) {
        if ($b.Manifest -and $b.Manifest.restore_test -and $b.Manifest.restore_test.at) {
            $st.last_restore_test = [ordered]@{ age_s = [int]($now - (ConvertFrom-KcIso $b.Manifest.restore_test.at)).TotalSeconds; ok = $b.Manifest.restore_test.ok }
            break
        }
    }
    $pend = Read-KcJson $c.RESTART_PENDING
    if ($pend) { $st.restart_pending = $pend }
    $procId = Get-KcServerPid
    if ($procId) {
        $st.pid = $procId
        $st.uptime_s = Get-KcUptime $procId
        $st.state = if (Test-Path -LiteralPath $c.READY_FLAG) { 'up' } else { 'starting' }
        try {
            $p = Get-KcPlayers -TimeoutSec 5
            $st.players = [ordered]@{ online = $p.Online; max = $p.Max; names = @($p.Names) }
            try {
                $sp = Send-Rcon -Command 'spark tps' -TimeoutSec 5
                if ($sp -notmatch 'Unknown') { $s = ConvertFrom-KcSpark $sp; $st.tps = $s.Tps; $st.mspt = $s.Mspt }
            } catch { }
        } catch {
            if ($st.state -eq 'up') { $st.rcon_unreachable = $true }
        }
    } elseif (Test-Path -LiteralPath $c.CRASH_LIMIT_FLAG) {
        $st.state = 'crash_limit'
    }
    $st
}

# Run another ops script in its own process (each script imports the module fresh and holds
# its own locks). Returns the exit code.
function Invoke-KcOpsScript {
    param([string]$Name, [string[]]$Arguments = @())
    $c = Get-KcConfig
    $a = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', (Join-Path $c.OPS_DIR $Name)) + $Arguments + @('-OpsEnv', $c.OPS_ENV)
    # not -Wait: that waits for grandchildren too (the detached supervisor)
    $p = Start-Process -FilePath (Get-KcHostExe) -ArgumentList (ConvertTo-KcArgString $a) -NoNewWindow -PassThru
    [void]$p.Handle  # cache the handle so ExitCode is available after exit
    $p.WaitForExit()
    $p.ExitCode
}

# Start through whatever supervises this instance (scheduled task or a detached supervisor).
function Start-KcServer {
    (Invoke-KcOpsScript 'Start-Server.ps1' @('-Detach')) -eq 0
}

function Get-KcHostExe { (Get-Process -Id $PID).Path }

Export-ModuleMember -Function * -Variable E_OK, E_FAILED, E_UNREACHABLE, E_CONFIG, E_SKIPPED, E_GAVE_UP
