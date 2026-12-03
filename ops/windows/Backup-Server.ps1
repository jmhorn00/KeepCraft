<#
.SYNOPSIS
  Back up the world(s).
.DESCRIPTION
  lock -> save-off + save-all flush (if up) -> tar.exe (gzip) to a temp file -> verify level.dat ->
  move into place + manifest v1 -> GFS prune -> optional rclone offsite -> last-backup.json.
  save-on always runs (finally). Never uses Compress-Archive.
  Exit: 0 ok, 1 failed, 4 skipped (another backup holds the lock).
#>
[CmdletBinding()]
param(
    [ValidateSet('scheduled', 'pre-restart', 'pre-deploy', 'manual')][string]$Trigger = 'manual',
    [switch]$NoPrune,
    [string]$OpsEnv,
    [switch]$Json
)
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'Keepcraft.psm1') -Force -DisableNameChecking
Set-KcScriptName 'backup'
$c = Import-KcConfig $OpsEnv
New-Item -ItemType Directory -Force -Path $c.BACKUP_DIR | Out-Null

if (-not (Enter-KcLock backup)) {
    Write-KcInfo 'skipped: another backup is running'
    if ($Json) { '{"result":"skipped"}' }
    exit 4
}

$t0 = Get-Date
$tmp = $null
$savesOff = $false
function Resume-Saves {
    if ($script:savesOff) {
        try { [void](Invoke-KcConsole 'save-on') } catch { Write-KcWarn 'could not re-enable autosave (save-on)' }
        $script:savesOff = $false
    }
}
function Fail([string]$Message) {
    Resume-Saves
    if ($script:tmp -and (Test-Path -LiteralPath $script:tmp)) { Remove-Item -LiteralPath $script:tmp -Force }
    Write-KcErr $Message
    Write-KcJson $c.LAST_BACKUP ([ordered]@{ at = (Get-KcNowIso); ok = $false; trigger = $Trigger })
    Send-KcNotify backup_failed $Message
    if ($Json) { [ordered]@{ result = 'failed'; error = $Message } | ConvertTo-Json -Compress }
    exit 1
}

try {
    # ---- quiesce
    if (Get-KcServerPid) {
        try {
            [void](Invoke-KcConsole 'save-off')
            $savesOff = $true
            $out = ''
            try { $out = Send-Rcon -Command 'save-all flush' -TimeoutSec ([int]$c.SAVE_TIMEOUT) } catch { [void](Invoke-KcConsole 'save-all flush') }
            if ($out -notmatch 'Saved the game') {
                $deadline = (Get-Date).AddSeconds([int]$c.SAVE_TIMEOUT)
                while ((Get-Date) -lt $deadline -and -not (Read-KcSharedText $c.CONSOLE_LOG).Contains('Saved the game')) { Start-Sleep -Milliseconds 500 }
            }
        } catch {
            Write-KcWarn 'server is up but the console is unreachable; backing up without pausing saves'
        }
    }

    $worlds = @($c.WORLD_DIRS -split '[,\s]+' | Where-Object { $_ -and (Test-Path -LiteralPath (Join-Path $c.SERVER_DIR $_)) })
    if (-not $worlds.Count) { Fail "no world directories found in $($c.SERVER_DIR) (WORLD_DIRS=$($c.WORLD_DIRS))" }

    $meta = Get-KcLockMeta (Join-Path $c.SERVER_DIR 'keepcraft.lock')
    if (-not $meta.mc) { $mc = Get-KcMcVersion; if ($mc) { $meta.mc = $mc } }

    $stamp = Get-Date -Format 'yyyy-MM-dd_HHmm'
    $name = "$($c.SERVER_NAME)_$stamp.tar.gz"
    if (Test-Path -LiteralPath (Join-Path $c.BACKUP_DIR $name)) { $name = "$($c.SERVER_NAME)_$stamp$(Get-Date -Format ss).tar.gz" }
    $tmp = Join-Path $c.BACKUP_DIR ".tmp-$name"
    $tar = Get-KcTar

    Write-KcInfo "archiving $($worlds -join ', ') -> $name"
    $r = Invoke-KcNative -FilePath $tar -ArgumentList (@('-czf', $tmp, '-C', $c.SERVER_DIR) + $worlds) -TimeoutSec 7200
    if ($r.ExitCode -ne 0) { Fail "tar failed: $($r.Error.Trim())" }
    Resume-Saves

    # ---- verify
    $list = Invoke-KcNative -FilePath $tar -ArgumentList @('-tzf', $tmp) -TimeoutSec 3600
    if ($list.ExitCode -ne 0 -or -not ($list.Output -split "`r?`n" | Where-Object { $_ -match '(^|/)level\.dat$' })) {
        Fail 'verification failed: level.dat not found in archive'
    }

    $final = Join-Path $c.BACKUP_DIR $name
    Move-Item -LiteralPath $tmp -Destination $final
    $tmp = $null
    $size = (Get-Item -LiteralPath $final).Length
    $manifest = [ordered]@{
        schema = 1; server = $c.SERVER_NAME; file = $name; created = (Get-KcNowIso); trigger = $Trigger
        mc = $meta.mc; loader = $meta.loader; lock_hash = $meta.lock_hash; size = $size
        sha256 = (Get-FileHash -LiteralPath $final -Algorithm SHA256).Hash.ToLower()
        duration_s = [int]((Get-Date) - $t0).TotalSeconds; verified = $true; engine = 'tar'
        restore_test = [ordered]@{ at = $null; ok = $null }
    }
    Write-KcJson "$final.json" $manifest

    if (-not $NoPrune) {
        foreach ($gone in Invoke-KcPrune -Directory $c.BACKUP_DIR -Hourly ([int]$c.KEEP_HOURLY) -Daily ([int]$c.KEEP_DAILY) -Weekly ([int]$c.KEEP_WEEKLY)) {
            Write-KcInfo "pruned $gone"
        }
    }

    if ($c.OFFSITE_RCLONE) {
        $rclone = Get-Command rclone -ErrorAction SilentlyContinue
        if ($rclone) {
            $ok = (Invoke-KcNative $rclone.Source @('copy', $final, $c.OFFSITE_RCLONE) -TimeoutSec 7200).ExitCode -eq 0
            $ok = $ok -and (Invoke-KcNative $rclone.Source @('copy', "$final.json", $c.OFFSITE_RCLONE) -TimeoutSec 600).ExitCode -eq 0
            if (-not $ok) { Send-KcNotify backup_failed "offsite copy to $($c.OFFSITE_RCLONE) failed (local backup ok)" }
        } else { Write-KcWarn 'OFFSITE_RCLONE set but rclone is not installed' }
    }

    Write-KcJson $c.LAST_BACKUP ([ordered]@{ at = (Get-KcNowIso); ok = $true; file = $name; size = $size; trigger = $Trigger })
    $free = Get-KcDiskFree $c.BACKUP_DIR
    if ($free -and $free -lt 2 * $size) {
        Send-KcNotify disk_low "only $([int]($free / 1MB))M free in $($c.BACKUP_DIR); last backup was $([int]($size / 1MB))M"
    }
    Write-KcInfo ("backup ok: $name ({0}K in {1}s)" -f [int]($size / 1KB), $manifest.duration_s)
    if ($Json) { $manifest | ConvertTo-Json -Depth 4 -Compress }
} finally {
    Resume-Saves
    if ($tmp -and (Test-Path -LiteralPath $tmp)) { Remove-Item -LiteralPath $tmp -Force }
}
exit 0
