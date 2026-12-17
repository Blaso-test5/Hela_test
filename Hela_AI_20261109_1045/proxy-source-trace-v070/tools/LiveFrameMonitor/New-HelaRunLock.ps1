[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$ManifestPath,
    [Parameter(Mandatory = $true)][string]$EvidenceRoot,
    [Parameter(Mandatory = $true)][string]$PackageOverrides,
    [Parameter(Mandatory = $true)][string]$PackageRuntimeDirectory,
    [Parameter(Mandatory = $true)][string]$GameDirectory,
    [Parameter(Mandatory = $true)][string]$LedgerPath,
    [string]$OutputPath = "",
    [ValidateSet("950M")][string]$Gpu = "950M",
    [switch]$Authorize
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

function Get-Sha256 {
    param([Parameter(Mandatory = $true)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        throw "File not found: $Path"
    }
    return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant()
}

function Get-TextSha256 {
    param([Parameter(Mandatory = $true)][string]$Text)
    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        $bytes = [Text.Encoding]::UTF8.GetBytes($Text)
        return ([BitConverter]::ToString($sha.ComputeHash($bytes))).Replace("-", "").ToLowerInvariant()
    } finally {
        $sha.Dispose()
    }
}

function Get-SourceFingerprint {
    param([Parameter(Mandatory = $true)][string]$SourceRoot)
    $sourceDirectory = Join-Path $SourceRoot "src"
    $prefix = [IO.Path]::GetFullPath($SourceRoot).TrimEnd("\") + "\"
    $files = @(Get-ChildItem -LiteralPath $sourceDirectory -Recurse -File |
        Where-Object { $_.Extension -in @(".cpp", ".h") })
    if ($files.Count -eq 0) { throw "No src/*.cpp or src/*.h files found." }
    $lines = @(
        $files |
            ForEach-Object {
                $relative = $_.FullName.Substring($prefix.Length).Replace("\", "/")
                "{0}:{1}" -f $relative, (Get-Sha256 -Path $_.FullName)
            }
    )
    [Array]::Sort([string[]]$lines, [StringComparer]::Ordinal)
    $canonical = (($lines -join "`n") + "`n")
    return [pscustomobject]@{
        Sha256 = Get-TextSha256 -Text $canonical
        Lines = $lines
        LatestWriteUtc = ($files | Measure-Object -Property LastWriteTimeUtc -Maximum).Maximum
    }
}

function Get-ManifestSetHash {
    param([Parameter(Mandatory = $true)]$Manifest)
    $lines = @(
        $Manifest.overrides.PSObject.Properties |
            ForEach-Object { "{0}:{1}" -f $_.Name, ([string]$_.Value).ToLowerInvariant() }
    )
    [Array]::Sort([string[]]$lines, [StringComparer]::Ordinal)
    return Get-TextSha256 -Text ((($lines -join "`n") + "`n"))
}

function Get-Hardlinks {
    param([Parameter(Mandatory = $true)][string]$Path)
    $fsutil = Join-Path $env:SystemRoot "System32\fsutil.exe"
    if (-not (Test-Path -LiteralPath $fsutil -PathType Leaf)) {
        throw "fsutil.exe unavailable."
    }
    $output = & $fsutil hardlink list $Path 2>&1
    if ($LASTEXITCODE -ne 0) {
        throw "Could not list hardlinks for $Path."
    }
    return @($output | ForEach-Object { ([string]$_).Trim() } |
        Where-Object { $_ -and $_ -notmatch '^(Hardlink|The file|The system)' })
}

function Get-LaunchProfileSha256 {
    param([Parameter(Mandatory = $true)]$Profile)
    $lines = foreach ($property in @($Profile.environment.PSObject.Properties | Sort-Object Name)) {
        "$($property.Name)=$([string]$property.Value)"
    }
    return Get-TextSha256 -Text ((($lines -join "`n") + "`n"))
}

function Assert-DiagnosticDll {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$BuildId,
        [Parameter(Mandatory = $true)][DateTime]$LatestSourceWriteUtc,
        [Parameter(Mandatory = $true)]$Denylist
    )
    $file = Get-Item -LiteralPath $Path
    if ($file.LastWriteTimeUtc -le $LatestSourceWriteUtc) {
        throw "Diagnostic DLL is not newer than the source files."
    }
    $sha256 = Get-Sha256 -Path $Path
    if (@($Denylist.artifacts | Where-Object {
        ([string]$_.sha256).ToLowerInvariant() -ceq $sha256
    }).Count -gt 0) {
        throw "Diagnostic DLL is denylisted: $sha256"
    }
    $bytes = [IO.File]::ReadAllBytes($Path)
    $ascii = [Text.Encoding]::ASCII.GetString($bytes)
    $unicode = [Text.Encoding]::Unicode.GetString($bytes)
    $markers = @("RESOURCE_CREATE", "src_id=", "TARGET_SRV_BACKING",
        "DATAFLOW_BINDING", "DATAFLOW_DISPATCH", "event=")
    $missing = @($markers | Where-Object {
        -not $ascii.Contains($_) -and -not $unicode.Contains($_)
    })
    if ($missing.Count -gt 0 -or
        (-not $ascii.Contains($BuildId) -and -not $unicode.Contains($BuildId))) {
        throw "Diagnostic DLL does not contain its BUILD_ID and all instrumentation markers."
    }
    return $sha256
}

$toolDirectory = $PSScriptRoot
$sourceRoot = [IO.Path]::GetFullPath((Split-Path -Parent (Split-Path -Parent $toolDirectory)))
$manifestFull = [IO.Path]::GetFullPath($ManifestPath)
$evidenceFull = [IO.Path]::GetFullPath($EvidenceRoot)
$overridesFull = [IO.Path]::GetFullPath($PackageOverrides)
$runtimeFull = [IO.Path]::GetFullPath($PackageRuntimeDirectory)
$gameFull = [IO.Path]::GetFullPath($GameDirectory).TrimEnd("\")
$ledgerFull = [IO.Path]::GetFullPath($LedgerPath)

if (-not (Test-Path -LiteralPath $manifestFull -PathType Leaf)) { throw "Manifest missing: $manifestFull" }
if (-not (Test-Path -LiteralPath $evidenceFull -PathType Container)) { throw "Evidence root missing: $evidenceFull" }
if (-not (Test-Path -LiteralPath $overridesFull -PathType Container)) { throw "Overrides missing: $overridesFull" }
if (-not (Test-Path -LiteralPath $runtimeFull -PathType Container)) { throw "Runtime directory missing: $runtimeFull" }
if (-not (Test-Path -LiteralPath $ledgerFull -PathType Leaf)) { throw "Ledger missing: $ledgerFull" }
if (Test-Path -LiteralPath (Join-Path $evidenceFull "run-attestation.json") -PathType Leaf) {
    throw "Refusing to create a lock beside an existing run attestation."
}

$manifest = Get-Content -LiteralPath $manifestFull -Raw | ConvertFrom-Json
if ($manifest.schema -cne "hela-run-manifest/v1" -or
    $null -eq $manifest.launchProfile -or
    $null -eq $manifest.overrides -or
    $null -eq $manifest.runtime -or
    $manifest.runtimeAttestation -cne "module-and-shader-sha256") {
    throw "Invalid run manifest."
}
if ((Get-LaunchProfileSha256 -Profile $manifest.launchProfile) -cne
    [string]$manifest.launchProfile.sha256) {
    throw "Manifest launch profile hash is invalid."
}

$sourceFingerprint = Get-SourceFingerprint -SourceRoot $sourceRoot
$buildDirectory = Join-Path $sourceRoot "build-v070"
$cmakeCache = Join-Path $buildDirectory "CMakeCache.txt"
if (-not (Test-Path -LiteralPath $cmakeCache -PathType Leaf)) {
    throw "CMake cache missing: $cmakeCache"
}
$cacheLine = Get-Content -LiteralPath $cmakeCache |
    Where-Object { $_ -match '^CMAKE_HOME_DIRECTORY:INTERNAL=' } |
    Select-Object -First 1
if (-not $cacheLine -or
    -not [IO.Path]::GetFullPath($cacheLine.Substring($cacheLine.IndexOf("=") + 1)).Equals(
        $sourceRoot, [StringComparison]::OrdinalIgnoreCase)) {
    throw "CMake cache does not point to this diagnostic source tree."
}
$dllPath = Join-Path $buildDirectory "Release\d3d12.dll"
if (-not (Test-Path -LiteralPath $dllPath -PathType Leaf)) { throw "Pinned build DLL missing: $dllPath" }
$denylistPath = Join-Path $toolDirectory "denylist.json"
$denylist = Get-Content -LiteralPath $denylistPath -Raw | ConvertFrom-Json
if ($denylist.schema -cne "hela-artifact-denylist/v1" -or $null -eq $denylist.artifacts) {
    throw "Invalid denylist: $denylistPath"
}
$dllSha = Assert-DiagnosticDll -Path $dllPath -BuildId $sourceFingerprint.Sha256 `
    -LatestSourceWriteUtc $sourceFingerprint.LatestWriteUtc -Denylist $denylist
$dxgiSha = Get-Sha256 -Path (Join-Path $runtimeFull "dxgi.dll")
$packageD3d12 = Join-Path $runtimeFull "d3d12.dll"
if ((Get-Sha256 -Path $packageD3d12) -cne $dllSha -or
    [string]$manifest.runtime.d3d12 -cne $dllSha -or
    [string]$manifest.runtime.dxgi -cne $dxgiSha) {
    throw "Package runtime hashes do not match the build DLL and manifest pins."
}

$expectedNames = @($manifest.overrides.PSObject.Properties.Name)
[Array]::Sort($expectedNames, [StringComparer]::Ordinal)
$overrideDirectories = @(Get-ChildItem -LiteralPath $overridesFull -Directory -Force)
$overrideFiles = @(Get-ChildItem -LiteralPath $overridesFull -File -Force)
$actualNames = @($overrideFiles | ForEach-Object { $_.Name })
[Array]::Sort($actualNames, [StringComparer]::Ordinal)
if ($overrideDirectories.Count -gt 0 -or
    ($expectedNames -join "`n") -cne ($actualNames -join "`n")) {
    throw "Package override filenames/count differ from the manifest."
}
$cacheFiles = foreach ($file in $overrideFiles) {
    $expectedHash = [string]$manifest.overrides.PSObject.Properties[$file.Name].Value
    if ($expectedHash -notmatch '^[0-9a-f]{64}$' -or
        (Get-Sha256 -Path $file.FullName) -cne $expectedHash) {
        throw "Package override does not match the manifest: $($file.Name)"
    }
    [ordered]@{
        name = $file.Name
        sha256 = $expectedHash
        bytes = [int64]$file.Length
        last_write_utc = $file.LastWriteTimeUtc.ToString("o")
    }
}
$manifestSetHash = Get-ManifestSetHash -Manifest $manifest
$manifestSha = Get-Sha256 -Path $manifestFull
$cachePath = Join-Path $evidenceFull "override-inventory-v1.json"
$cache = [ordered]@{
    schema = "hela-override-inventory/v1"
    manifest_sha256 = $manifestSha
    set_hash = $manifestSetHash
    files = @($cacheFiles)
}
$cacheJson = ConvertTo-Json -InputObject $cache -Depth 20
$cacheHash = Get-TextSha256 -Text $cacheJson
if (Test-Path -LiteralPath $cachePath -PathType Leaf) {
    throw "Refusing to overwrite existing inventory cache: $cachePath"
}

$gameExe = Join-Path $gameFull "Binaries\Win64\Hela-Win64-Shipping.exe"
$gameLog = Join-Path $gameFull "d3d12on11.log"
$logPresent = Test-Path -LiteralPath $gameLog -PathType Leaf
$logState = [ordered]@{ present = $logPresent }
$d3d12Game = Join-Path $gameFull "d3d12.dll"
$dxgiGame = Join-Path $gameFull "dxgi.dll"

function Get-PreStateFile {
    param([Parameter(Mandatory = $true)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        return [ordered]@{ present = $false }
    }
    return [ordered]@{ present = $true; sha256 = Get-Sha256 -Path $Path }
}

if ($logPresent) {
    $logState.sha256 = Get-Sha256 -Path $gameLog
    $logState.hardlinks = @(Get-Hardlinks -Path $gameLog)
} else {
    $logState.hardlinks = @()
}

$junction = Join-Path $gameFull "D3D12On11Patch\overrides"
$junctionPresent = Test-Path -LiteralPath $junction
$junctionTarget = $null
if ($junctionPresent) {
    $item = Get-Item -LiteralPath $junction -Force
    $targetProperty = $item.PSObject.Properties["Target"]
    if (-not ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -or
        [string]$item.LinkType -cne "Junction" -or
        $null -eq $targetProperty -or
        [string]::IsNullOrWhiteSpace([string]$item.Target)) {
        throw "Existing overrides path is not a readable directory junction: $junction"
    }
    $junctionTarget = [IO.Path]::GetFullPath([string]$item.Target)
}

$requireEnv = @(
    "D3D12ON11_BINDING_MAP",
    "D3D12ON11_OVERRIDES",
    "D3D12ON11_DUMP",
    "D3D12ON11_DATAFLOW_TRACE",
    "D3D12ON11_DATAFLOW_PRESENT_MIN",
    "D3D12ON11_DATAFLOW_PRESENT_MAX"
)
$launchProfileSha = [string]$manifest.launchProfile.sha256
$lock = [ordered]@{
    schema = "hela-run-lock/v1"
    run_id = [string]$manifest.testVersion
    source = [ordered]@{
        root = $sourceRoot
        files_sha256 = $sourceFingerprint.Sha256
    }
    build = [ordered]@{
        cmake_home = $sourceRoot
        binary_dir = $buildDirectory
        config = "Release"
        target = "d3d12"
        output = $dllPath
        sha256 = $dllSha
        build_id = $sourceFingerprint.Sha256
    }
    runtime = [ordered]@{
        d3d12 = $dllSha
        dxgi = $dxgiSha
    }
    overrides = [ordered]@{
        manifest = $manifestFull
        manifest_sha256 = $manifestSha
        count = @($manifest.overrides.PSObject.Properties).Count
        set_hash = $manifestSetHash
        inventory_cache = [ordered]@{
            path = $cachePath
            sha256 = $cacheHash
        }
    }
    launch_profile = [ordered]@{
        sha256 = $launchProfileSha
        require_env = $requireEnv
    }
    install = [ordered]@{
        mode = "junction"
        junction = $junction
        target = $overridesFull
    }
    run = [ordered]@{
        target_present = 2500
        monitor_timeout_s = 600
        stall_policy = "log-only"
        trace = [ordered]@{ enabled = $true; min = 2000; max = 2600 }
        evidence = [ordered]@{
            root = $evidenceFull
            monitor_report = "live-present.json"
            process_status = "process-status.json"
            source_bmp = "HelaReadback_Present2500_source.bmp"
            backbuffer_bmp = "HelaReadback_Present2500_backbuffer.bmp"
            tcp_log = "network-observations.jsonl"
            stall_log = "stall-observations.jsonl"
        }
        game_directory = $gameFull
        game_executable = $gameExe
        authorized = [bool]$Authorize
        require_indirect_event = $true
    }
    denylist_ref = [ordered]@{
        path = $denylistPath
        sha256 = Get-Sha256 -Path $denylistPath
    }
    pre_state = [ordered]@{
        d3d12 = Get-PreStateFile -Path $d3d12Game
        dxgi = Get-PreStateFile -Path $dxgiGame
        overrides = [ordered]@{
            present = [bool]$junctionPresent
            target = $junctionTarget
        }
        log = $logState
    }
    ledger_path = $ledgerFull
}

if ([string]::IsNullOrWhiteSpace($OutputPath)) {
    $OutputPath = Join-Path $evidenceFull "run-lock.json"
}
$outputFull = [IO.Path]::GetFullPath($OutputPath)
if (Test-Path -LiteralPath $outputFull -PathType Leaf) {
    throw "Refusing to overwrite existing lock: $outputFull"
}
$evidencePrefix = $evidenceFull.TrimEnd("\") + "\"
if (-not $outputFull.StartsWith($evidencePrefix, [StringComparison]::OrdinalIgnoreCase)) {
    throw "Lock output must be inside the locked evidence root."
}
$lockJson = ConvertTo-Json -InputObject $lock -Depth 30
try {
    [IO.File]::WriteAllText($cachePath, $cacheJson, [Text.UTF8Encoding]::new($false))
    [IO.File]::WriteAllText($outputFull, $lockJson, [Text.UTF8Encoding]::new($false))
} catch {
    if (Test-Path -LiteralPath $cachePath -PathType Leaf) {
        Remove-Item -LiteralPath $cachePath -Force
    }
    throw
}

[pscustomobject]@{
    LockPath = $outputFull
    InventoryCachePath = $cachePath
    SourceBuildId = $sourceFingerprint.Sha256
    D3d12Sha256 = $dllSha
    DxgiSha256 = $dxgiSha
    ManifestSetHash = $manifestSetHash
    Authorized = [bool]$Authorize
} | Format-List
