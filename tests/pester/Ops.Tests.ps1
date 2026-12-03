# Integration tests: every Windows ops script against the fake java (real RCON).
BeforeAll { . (Join-Path $PSScriptRoot 'Helpers.ps1') }

Describe 'lifecycle' {
    BeforeEach { $T = New-KcTestServer }
    AfterEach { Remove-KcTestServer $T }

    It 'starts detached, waits for Done and reports status v1' {
        $r = Invoke-Ops 'Start-Server.ps1' @('-Detach') -T $T
        $r.Code | Should -Be 0 -Because $r.All
        Set-Fake $T '{"players":["alice","bob"]}'
        $s = Invoke-Ops 'Get-ServerStatus.ps1' @('-Json') -T $T
        $s.Code | Should -Be 0 -Because $s.All
        $j = $s.Out | ConvertFrom-Json
        $j.schema | Should -Be 1
        $j.state | Should -Be 'up'
        $j.players.online | Should -Be 2
        @($j.players.names) | Should -Be @('alice', 'bob')
        $j.tps | Should -Be 20.0
        $j.mc | Should -Be '1.21.4'
    }

    It 'reports down with exit 1' {
        $s = Invoke-Ops 'Get-ServerStatus.ps1' @('-Json') -T $T
        $s.Code | Should -Be 1
        ($s.Out | ConvertFrom-Json).state | Should -Be 'down'
    }

    It 'refuses to start without an accepted EULA' {
        Set-Content (Join-Path $T.Server 'eula.txt') 'eula=false'
        $r = Invoke-Ops 'Start-Server.ps1' @('-Detach') -T $T
        $r.Code | Should -Be 3
        $r.All | Should -Match 'EULA'
    }

    It 'refuses a Java that is too old' {
        $env:FAKE_JAVA_VERSION = '17.0.2'
        try { $r = Invoke-Ops 'Start-Server.ps1' @('-Detach') -T $T } finally { Remove-Item Env:FAKE_JAVA_VERSION }
        $r.Code | Should -Be 3
        $r.All | Should -Match 'needs Java 21'
    }

    It 'stops cleanly with a countdown and writes clean-stop' {
        (Invoke-Ops 'Start-Server.ps1' @('-Detach') -T $T).Code | Should -Be 0
        $r = Invoke-Ops 'Stop-Server.ps1' @('-Warn') -T $T
        $r.Code | Should -Be 0 -Because $r.All
        Test-Path (Join-Path $T.State 'clean-stop') | Should -BeTrue
        $cmds = Get-Commands $T
        $cmds | Should -Contain 'say Server stopping in 2 s'
        $cmds | Should -Contain 'save-all flush'
        $cmds | Should -Contain 'stop'
        Wait-Until { -not (Test-Path (Join-Path $T.State 'server.pid')) } | Should -BeTrue
    }

    It 'restarts after a crash and sends a crash notice' {
        (Invoke-Ops 'Start-Server.ps1' @('-Detach') -T $T).Code | Should -Be 0
        $first = Get-ServerPidFile $T
        Set-Fake $T '{"crash_after":0,"once":true}'
        Wait-Until { $p = Get-ServerPidFile $T; $p -and $p -ne $first -and (Test-Path (Join-Path $T.State 'ready')) } 40 | Should -BeTrue
        Get-Content (Join-Path $T.State 'ops.log') -Raw | Should -Match 'notify crash: server crashed, restarting: exit code 1: Exception in server tick loop'
    }

    It 'gives up at the crash limit' {
        Set-Fake $T '{"crash_after":0.3}'
        [void](Invoke-Ops 'Start-Server.ps1' @('-Detach') -T $T)
        Wait-Until { Test-Path (Join-Path $T.State 'crash-limit') } 60 | Should -BeTrue
        # the flag is written just before the notice; wait for the log line too
        Wait-Until { (Get-Content (Join-Path $T.State 'ops.log') -Raw) -match 'notify crash_limit' } | Should -BeTrue
    }
}

Describe 'backup and restore' {
    BeforeEach { $T = New-KcTestServer }
    AfterEach { Remove-KcTestServer $T }

    It 'backs up a running server with saves paused and a verified manifest' {
        (Invoke-Ops 'Start-Server.ps1' @('-Detach') -T $T).Code | Should -Be 0
        $r = Invoke-Ops 'Backup-Server.ps1' @('-Trigger', 'scheduled', '-Json') -T $T
        $r.Code | Should -Be 0 -Because $r.All
        $m = $r.Out | ConvertFrom-Json
        $m.schema | Should -Be 1
        $m.verified | Should -BeTrue
        $m.trigger | Should -Be 'scheduled'
        $m.sha256.Length | Should -Be 64
        Test-Path (Join-Path $T.Backups $m.file) | Should -BeTrue
        $saves = @(Get-Commands $T | Where-Object { $_ -match '^save-(off|all flush|on)$' })
        $saves[0..2] | Should -Be @('save-off', 'save-all flush', 'save-on')
    }

    It 'skips with exit 4 while another backup holds the lock' {
        New-Item -ItemType Directory -Force -Path (Join-Path $T.Server 'world'), $T.State | Out-Null
        Set-Content (Join-Path $T.Server 'world/level.dat') 'x'
        $fs = [IO.File]::Open((Join-Path $T.State 'backup.lock'), 'OpenOrCreate', 'ReadWrite', 'None')
        try { $r = Invoke-Ops 'Backup-Server.ps1' -T $T } finally { $fs.Dispose() }
        $r.Code | Should -Be 4
    }

    It 'fails and notifies when there is no level.dat' {
        New-Item -ItemType Directory -Force -Path (Join-Path $T.Server 'world') | Out-Null
        Set-Content (Join-Path $T.Server 'world/other.txt') 'x'
        $r = Invoke-Ops 'Backup-Server.ps1' -T $T
        $r.Code | Should -Be 1
        $r.All | Should -Match 'level.dat not found'
        (Get-Content (Join-Path $T.State 'last-backup.json') -Raw | ConvertFrom-Json).ok | Should -BeFalse
    }

    It 'restores latest, keeping the old world, and restarts the server' {
        (Invoke-Ops 'Start-Server.ps1' @('-Detach') -T $T).Code | Should -Be 0
        Set-Content (Join-Path $T.Server 'world/marker') 'original'
        (Invoke-Ops 'Backup-Server.ps1' -T $T).Code | Should -Be 0
        Set-Content (Join-Path $T.Server 'world/marker') 'changed'
        $r = Invoke-Ops 'Restore-Server.ps1' @('-Backup', 'latest', '-Yes') -T $T
        $r.Code | Should -Be 0 -Because $r.All
        (Get-Content (Join-Path $T.Server 'world/marker')).Trim() | Should -Be 'original'
        $pre = Get-ChildItem $T.Server -Directory -Filter 'world.pre-restore-*'
        (Get-Content (Join-Path $pre.FullName 'marker')).Trim() | Should -Be 'changed'
        Get-ServerPidFile $T | Should -Not -BeNullOrEmpty
    }

    It 'refuses a newer-MC backup unless -Force' {
        New-Item -ItemType Directory -Force -Path (Join-Path $T.Server 'world') | Out-Null
        Set-Content (Join-Path $T.Server 'world/level.dat') 'x'
        (Invoke-Ops 'Backup-Server.ps1' -T $T).Code | Should -Be 0
        $mf = Get-ChildItem $T.Backups -Filter '*.json' | Select-Object -First 1
        $m = Get-Content $mf.FullName -Raw | ConvertFrom-Json; $m.mc = '26.1'
        $m | ConvertTo-Json -Depth 5 | Set-Content $mf.FullName
        (Invoke-Ops 'Restore-Server.ps1' @('-Backup', 'latest', '-Yes') -T $T).Code | Should -Be 3
        (Invoke-Ops 'Restore-Server.ps1' @('-Backup', 'latest', '-Yes', '-Force') -T $T).Code | Should -Be 0
    }
}

Describe 'restarts and health' {
    BeforeEach {
        $T = New-KcTestServer
        (Invoke-Ops 'Start-Server.ps1' @('-Detach') -T $T).Code | Should -Be 0
    }
    AfterEach { Remove-KcTestServer $T }

    It 'restart -Now counts down, backs up and brings up a new process' {
        $first = Get-ServerPidFile $T
        Set-Fake $T '{"players":["alice"]}'
        $r = Invoke-Ops 'Restart-Server.ps1' @('-Now') -T $T
        $r.Code | Should -Be 0 -Because $r.All
        Get-ServerPidFile $T | Should -Not -Be $first
        Get-Commands $T | Should -Contain 'say Restart in 2 s'
        @(Get-ChildItem $T.Backups -Filter '*.json' | Where-Object { (Get-Content $_.FullName -Raw) -match 'pre-restart' }).Count | Should -Be 1
    }

    It 'empty-only skips with players online' {
        Set-Fake $T '{"players":["alice"]}'
        $first = Get-ServerPidFile $T
        $r = Invoke-Ops 'Restart-Server.ps1' @('-Policy', 'empty-only') -T $T
        $r.Code | Should -Be 4
        Get-ServerPidFile $T | Should -Be $first
        Get-Content (Join-Path $T.State 'ops.log') -Raw | Should -Match 'notify restart_skipped'
    }

    It 'empty-or-max restarts at the deadline with players online' {
        (Get-Content $T.OpsEnv) -replace '^RESTART_MAX_DELAY=.*', 'RESTART_MAX_DELAY=2s' | Set-Content $T.OpsEnv
        Set-Fake $T '{"players":["alice"]}'
        $first = Get-ServerPidFile $T
        $r = Invoke-Ops 'Restart-Server.ps1' -T $T
        $r.Code | Should -Be 0 -Because $r.All
        Get-ServerPidFile $T | Should -Not -Be $first
        Get-Commands $T | Where-Object { $_ -like 'say Restarting when empty, or at*' } | Should -Not -BeNullOrEmpty
    }

    It 'hung server is force-restarted by the supervisor health check' {
        $first = Get-ServerPidFile $T
        Set-Fake $T '{"hang":true}'
        Wait-Until { (Test-Path (Join-Path $T.State 'ops.log')) -and ((Get-Content (Join-Path $T.State 'ops.log') -Raw) -match 'notify hung_server') } 40 | Should -BeTrue
        Remove-Item (Join-Path $T.Server 'fake.json')
        Wait-Until { $p = Get-ServerPidFile $T; $p -and $p -ne $first -and (Test-Path (Join-Path $T.State 'ready')) } 40 | Should -BeTrue
    }

    It 'Send-Rcon talks to the server and reports bad auth' {
        Send-Rcon -Command 'list' -Port $T.RconPort -Password 'testpw' | Should -Match 'There are 0 of a max of 20'
        try { Send-Rcon -Command 'list' -Port $T.RconPort -Password 'wrong'; $code = 0 } catch { $code = $_.Exception.Data['KcCode'] }
        $code | Should -Be 3
    }
}

Describe 'log rotation' {
    BeforeEach { $T = New-KcTestServer }
    AfterEach { Remove-KcTestServer $T }

    It 'archives old logs and keeps CRASH_KEEP crash reports' {
        $logs = Join-Path $T.Server 'logs'; $crash = Join-Path $T.Server 'crash-reports'
        New-Item -ItemType Directory -Force -Path $logs, $crash, $T.State | Out-Null
        foreach ($i in 1..3) {
            $f = Join-Path $logs "2026-01-0$i-1.log.gz"; Set-Content $f "log $i"
            (Get-Item $f).LastWriteTime = Get-Date "2026-01-0$i"
        }
        Set-Content (Join-Path $logs 'recent.log.gz') 'recent'
        foreach ($i in 1..25) { Set-Content (Join-Path $crash "crash-$i.txt") "c$i" }
        Add-Content $T.OpsEnv 'CRASH_KEEP=20'
        $r = Invoke-Ops 'Invoke-LogRotate.ps1' -T $T
        $r.Code | Should -Be 0 -Because $r.All
        Test-Path (Join-Path $logs 'archive/2026-01.zip') | Should -BeTrue
        Test-Path (Join-Path $logs 'recent.log.gz') | Should -BeTrue
        @(Get-ChildItem $crash).Count | Should -Be 20
    }
}
