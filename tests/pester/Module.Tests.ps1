# Unit tests for Keepcraft.psm1 (no server needed).
BeforeAll { . (Join-Path $PSScriptRoot 'Helpers.ps1') }

Describe 'env files' {
    It 'parses comments, quotes and export' {
        $e = Read-KcEnvText @"
# identity
SERVER_NAME=craft-01
RCON_PORT=25575                # password read from server.properties
export JAVA=java
MOTD="Hello # not a comment"
EMPTY=
"@
        $e.SERVER_NAME | Should -Be 'craft-01'
        $e.RCON_PORT | Should -Be '25575'
        $e.JAVA | Should -Be 'java'
        $e.MOTD | Should -Be 'Hello # not a comment'
        $e.EMPTY | Should -Be ''
    }
    It 'names the file and line on errors' {
        { Read-KcEnvText "OK=1`nNOEQUALS" 'ops.env' } | Should -Throw '*ops.env:2*'
    }
}

Describe 'parsers' {
    It 'durations' {
        ConvertTo-KcSeconds '3h' | Should -Be 10800
        ConvertTo-KcSeconds '90' | Should -Be 90
        ConvertTo-KcSeconds '30m' | Should -Be 1800
    }
    It 'player lists' {
        $p = ConvertFrom-KcPlayerList 'There are 2 of a max of 20 players online: a, b'
        $p.Online | Should -Be 2; $p.Max | Should -Be 20; $p.Names | Should -Be @('a', 'b')
        (ConvertFrom-KcPlayerList 'There are 0 of a max of 10 players online:').Online | Should -Be 0
    }
    It 'spark tps' {
        $s = ConvertFrom-KcSpark "TPS from last 5s, 10s, 1m, 5m, 15m:`n *20.0, 20.0, 19.9`nTick durations (min/med/95%ile/max ms) for last 10s, 1m:`n 1.2/22.1/30.0/45.0"
        $s.Tps | Should -Be 20.0; $s.Mspt | Should -Be 22.1
    }
    It 'Minecraft versions in both schemes' {
        Compare-KcMcVersion '1.21.4' '26.1' | Should -Be -1
        Compare-KcMcVersion '26.1.1' '26.1' | Should -Be 1
        Compare-KcMcVersion '1.21' '1.21.0' | Should -Be 0
        Get-KcJavaRequired '1.21.4' | Should -Be 21
        Get-KcJavaRequired '1.20.4' | Should -Be 17
        Get-KcJavaRequired '26.1' | Should -Be 25
    }
    It 'quotes process arguments' {
        ConvertTo-KcArgString @('a', 'b c', 'd"e', '') | Should -Be 'a "b c" "d\"e" ""'
    }
}

Describe 'server.properties' {
    It 'updates in place and appends new keys' {
        $f = Join-Path ([IO.Path]::GetTempPath()) "kc-props-$([Guid]::NewGuid()).properties"
        Set-Content -LiteralPath $f -Value @('#comment', 'server-port=25565', 'enable-rcon=false')
        Set-KcProps $f @{ 'enable-rcon' = 'true'; 'rcon.password' = 'x' }
        $p = Get-KcProps $f
        $p['enable-rcon'] | Should -Be 'true'; $p['rcon.password'] | Should -Be 'x'; $p['server-port'] | Should -Be '25565'
        (Get-Content $f)[0] | Should -Be '#comment'
        Remove-Item $f
    }
}

Describe 'GFS retention' {
    It 'keeps hourly/daily/weekly representatives and pre-deploy backups' {
        $now = (Get-Date).Date.AddHours((Get-Date).Hour)
        $b = @()
        for ($h = 0; $h -lt 24 * 60; $h += 6) {
            $b += [pscustomobject]@{ Path = "p$h"; Time = $now.AddHours(-$h); Manifest = [pscustomobject]@{ trigger = 'scheduled' } }
        }
        $b += [pscustomobject]@{ Path = 'old-deploy'; Time = $now.AddDays(-90); Manifest = [pscustomobject]@{ trigger = 'pre-deploy' } }
        $keep = Get-KcGfsKeep -Backups $b -Hourly 24 -Daily 7 -Weekly 4 -Now $now
        $keep.ContainsKey('p0') | Should -BeTrue
        $keep.ContainsKey('old-deploy') | Should -BeTrue
        $keep.Count | Should -BeGreaterOrEqual 9
        $keep.Count | Should -BeLessOrEqual 16
    }
}
