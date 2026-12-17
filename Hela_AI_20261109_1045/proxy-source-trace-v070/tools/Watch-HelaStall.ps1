[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$GameDirectory,
    [Parameter(Mandatory = $true)][string]$LogPath,
    [Parameter(Mandatory = $true)][string]$OutputPath,
    [Parameter(Mandatory = $true)][ValidateRange(1, 86400)][int]$DurationSeconds
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$gameRoot = [IO.Path]::GetFullPath($GameDirectory).TrimEnd("\") + "\"
$outputFullPath = [IO.Path]::GetFullPath($OutputPath)
if (Test-Path -LiteralPath $outputFullPath) {
    throw "Stall evidence file already exists: $outputFullPath"
}
[IO.Directory]::CreateDirectory((Split-Path -Parent $outputFullPath)) | Out-Null
$utf8NoBom = [Text.UTF8Encoding]::new($false)

function Write-StallEvent {
    param([Parameter(Mandatory = $true)]$Event)
    $line = ConvertTo-Json -InputObject $Event -Compress -Depth 5
    [IO.File]::AppendAllText($outputFullPath, $line + [Environment]::NewLine, $utf8NoBom)
}

Write-StallEvent ([ordered]@{
    type = "monitor-start"
    observedUtc = [DateTime]::UtcNow.ToString("o")
    policy = "log-only"
    terminationEnabled = $false
    adaptive = $true
})

$deadline = [DateTime]::UtcNow.AddSeconds($DurationSeconds)
$seenGame = $false
$lastHeartbeatUpMs = -1L
$lastPresent = -1L
$lastProgressUtc = $null
$lastHeartbeatUtc = $null
$maxProgressGapSeconds = 0.0
$progressIntervals = 0
$stallLogged = $false

while ([DateTime]::UtcNow -lt $deadline) {
    $now = [DateTime]::UtcNow
    $processes = @(Get-CimInstance -ClassName Win32_Process `
        -Filter "Name='Hela-Win64-Shipping.exe'" |
        Where-Object { $_.ExecutablePath -and
            $_.ExecutablePath.StartsWith($gameRoot, [StringComparison]::OrdinalIgnoreCase) })
    if ($processes.Count -gt 0) { $seenGame = $true }

    if (Test-Path -LiteralPath $LogPath -PathType Leaf) {
        foreach ($line in (Get-Content -LiteralPath $LogPath -Tail 300)) {
            if ($line -notmatch '\[HEARTBEAT\].*?\bup=(\d+)ms.*?\bpresent=(\d+)\b') { continue }
            $upMs = [int64]$Matches[1]
            $present = [int64]$Matches[2]
            if ($upMs -le $lastHeartbeatUpMs) { continue }
            $lastHeartbeatUpMs = $upMs
            $lastHeartbeatUtc = $now
            if ($present -gt $lastPresent) {
                $priorProgressUtc = $lastProgressUtc
                if ($null -ne $lastProgressUtc) {
                    $gap = ($now - $lastProgressUtc).TotalSeconds
                    $maxProgressGapSeconds = [Math]::Max($maxProgressGapSeconds, $gap)
                    $progressIntervals++
                }
                $lastPresent = $present
                $lastProgressUtc = $now
                if ($stallLogged) {
                    Write-StallEvent ([ordered]@{
                        type = "present-progress-resumed"
                        observedUtc = $now.ToString("o")
                        present = $present
                        priorStallSeconds = if ($null -ne $priorProgressUtc) {
                            [Math]::Round(($now - $priorProgressUtc).TotalSeconds, 3)
                        } else { $null }
                    })
                } else {
                    Write-StallEvent ([ordered]@{
                        type = "present-progress"
                        observedUtc = $now.ToString("o")
                        present = $present
                        intervalsObserved = $progressIntervals
                    })
                }
                $stallLogged = $false
            }
        }
    }

    if ($progressIntervals -ge 3 -and $null -ne $lastProgressUtc) {
        $thresholdSeconds = [Math]::Max(30.0, 3.0 * $maxProgressGapSeconds)
        $stalledSeconds = ($now - $lastProgressUtc).TotalSeconds
        if ($stalledSeconds -ge $thresholdSeconds -and -not $stallLogged) {
            Write-StallEvent ([ordered]@{
                type = "stall-observed"
                observedUtc = $now.ToString("o")
                policy = "log-only"
                present = $lastPresent
                stalledSeconds = [Math]::Round($stalledSeconds, 3)
                thresholdSeconds = [Math]::Round($thresholdSeconds, 3)
                maxObservedProgressGapSeconds = [Math]::Round($maxProgressGapSeconds, 3)
                action = "none"
            })
            $stallLogged = $true
        }
    }

    if ($seenGame -and $processes.Count -eq 0) { break }
    Start-Sleep -Milliseconds 1000
}

Write-StallEvent ([ordered]@{
    type = "monitor-stop"
    observedUtc = [DateTime]::UtcNow.ToString("o")
    reason = if ($seenGame -and $processes.Count -eq 0) { "game-exited" } else { "duration-expired" }
    finalPresent = if ($lastPresent -ge 0) { $lastPresent } else { $null }
    calibratedIntervals = $progressIntervals
    maxObservedProgressGapSeconds = [Math]::Round($maxProgressGapSeconds, 3)
    terminationEnabled = $false
})
