[CmdletBinding()]
param(
    [Alias("Lock")]
    [string]$LockPath,
    [switch]$AuthorizeLaunch,
    [switch]$SelfTest
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$script:ToolDirectory = $PSScriptRoot
$script:ProjectRoot = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
$script:GateResults = [System.Collections.Generic.List[object]]::new()
$script:Lock = $null
$script:Attestation = $null
$script:RunRoot = $null
$script:ReservationWritten = $false
$script:LaunchStarted = $false
$script:GameRoot = $null
$script:GameLogPath = $null
$script:BackupRoot = $null
$script:WatcherProcess = $null
$script:StallGuardProcess = $null
$script:FreshLogArchived = $false
$script:CurrentGate = "G0"
$script:OverridesInstalled = $false
$script:ProfileOverridesInstalled = $false
$script:D3d12Installed = $false
$script:DxgiInstalled = $false

function Get-Sha256 {
    param([Parameter(Mandatory = $true)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        throw "File not found: $Path"
    }
    return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant()
}

function Get-GateExitCode {
    param([string]$Gate)
    if ($Gate -match '^G([0-9])(?:-|$)') { return (10 + [int]$Matches[1]) }
    if ($Gate -eq "RESTORE") { return 20 }
    if ($Gate -eq "LEDGER") { return 21 }
    return 1
}

function Assert-CMakeHome {
    param([Parameter(Mandatory = $true)][string]$BinaryDirectory,
        [Parameter(Mandatory = $true)][string]$ExpectedRoot)
    $actual = [IO.Path]::GetFullPath((Read-CMakeHome -BinaryDirectory $BinaryDirectory))
    $expected = [IO.Path]::GetFullPath($ExpectedRoot)
    if (-not $actual.Equals($expected, [StringComparison]::OrdinalIgnoreCase)) {
        throw "G1 STOP: CMAKE_HOME_DIRECTORY '$actual' differs from '$expected'."
    }
}

function Get-TextSha256 {
    param([Parameter(Mandatory = $true)][string]$Text)
    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        return ([BitConverter]::ToString(
            $sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($Text))
        )).Replace("-", "").ToLowerInvariant()
    } finally {
        $sha.Dispose()
    }
}

function Get-SourceFiles {
    param([Parameter(Mandatory = $true)][string]$Root)
    $sourceRoot = Join-Path $Root "src"
    if (-not (Test-Path -LiteralPath $sourceRoot -PathType Container)) {
        throw "Source directory missing: $sourceRoot"
    }
    $files = @(Get-ChildItem -LiteralPath $sourceRoot -Recurse -File |
        Where-Object { $_.Extension -in @(".cpp", ".h") })
    if ($files.Count -eq 0) { throw "No src/*.cpp or src/*.h files found." }
    return $files
}

function Get-SourceFingerprint {
    param([Parameter(Mandatory = $true)][string]$Root)
    $fullRoot = [IO.Path]::GetFullPath($Root).TrimEnd("\") + "\"
    $items = foreach ($file in (Get-SourceFiles -Root $Root)) {
        $relative = $file.FullName.Substring($fullRoot.Length).Replace("\", "/")
        "{0}:{1}" -f $relative, (Get-Sha256 -Path $file.FullName)
    }
    $sorted = [string[]]$items
    [Array]::Sort($sorted, [StringComparer]::Ordinal)
    $canonical = (($sorted -join "`n") + "`n")
    return [pscustomobject]@{
        Sha256 = Get-TextSha256 -Text $canonical
        Files = $sorted
        LatestWriteUtc = ((Get-SourceFiles -Root $Root |
            Measure-Object -Property LastWriteTimeUtc -Maximum).Maximum)
    }
}

function Get-ManifestSetHash {
    param([Parameter(Mandatory = $true)]$Manifest)
    $items = foreach ($property in $Manifest.overrides.PSObject.Properties) {
        "{0}:{1}" -f $property.Name, ([string]$property.Value).ToLowerInvariant()
    }
    $sorted = [string[]]$items
    [Array]::Sort($sorted, [StringComparer]::Ordinal)
    return Get-TextSha256 -Text ((($sorted -join "`n") + "`n"))
}

function Get-HardlinkPaths {
    param([Parameter(Mandatory = $true)][string]$Path)
    $fsutil = Join-Path $env:SystemRoot "System32\fsutil.exe"
    if (-not (Test-Path -LiteralPath $fsutil -PathType Leaf)) {
        throw "fsutil.exe is unavailable; hardlink provenance cannot be verified."
    }
    $output = & $fsutil hardlink list $Path 2>&1
    if ($LASTEXITCODE -ne 0) {
        throw "fsutil hardlink list failed for '$Path': $($output -join ' ')"
    }
    $paths = @($output | ForEach-Object { ([string]$_).Trim() } |
        Where-Object { $_ -and $_ -notmatch '^(Hardlink|The file|The system)' })
    if ($paths.Count -eq 0) { throw "fsutil returned no hardlink paths for '$Path'." }
    return $paths
}

function Get-BmpInspection {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][int]$ExpectedWidth,
        [Parameter(Mandatory = $true)][int]$ExpectedHeight
    )
    $bytes = [IO.File]::ReadAllBytes($Path)
    if ($bytes.Length -lt 54 -or [Text.Encoding]::ASCII.GetString($bytes, 0, 2) -ne "BM") {
        throw "G9 INVALID: invalid or incomplete BMP: $Path"
    }
    $pixelOffset = [BitConverter]::ToInt32($bytes, 10)
    $width = [BitConverter]::ToInt32($bytes, 18)
    $signedHeight = [BitConverter]::ToInt32($bytes, 22)
    $height = [Math]::Abs($signedHeight)
    $bitsPerPixel = [BitConverter]::ToUInt16($bytes, 28)
    $compression = [BitConverter]::ToUInt32($bytes, 30)
    if ($width -ne $ExpectedWidth -or $height -ne $ExpectedHeight -or
        ($bitsPerPixel -ne 24 -and $bitsPerPixel -ne 32) -or $compression -ne 0) {
        throw "G9 INVALID: unexpected BMP dimensions/format: ${width}x${height}, ${bitsPerPixel}bpp, compression=$compression"
    }
    $stride = [int]([Math]::Ceiling(($width * $bitsPerPixel) / 32.0) * 4)
    if ($pixelOffset + ($stride * $height) -gt $bytes.Length) {
        throw "G9 INVALID: BMP pixel data is truncated: $Path"
    }
    $bytesPerPixel = [int]($bitsPerPixel / 8)
    $nonBlack = 0
    for ($y = 0; $y -lt $height; $y++) {
        $row = $pixelOffset + ($y * $stride)
        for ($x = 0; $x -lt $width; $x++) {
            $pixel = $row + ($x * $bytesPerPixel)
            if ($bytes[$pixel] -ne 0 -or $bytes[$pixel + 1] -ne 0 -or $bytes[$pixel + 2] -ne 0) {
                $nonBlack++
            }
        }
    }
    return [pscustomobject]@{
        Width = $width
        Height = $height
        BitsPerPixel = $bitsPerPixel
        Total = $width * $height
        NonBlack = $nonBlack
        Sha256 = Get-Sha256 -Path $Path
    }
}

function Get-AsciiAndUnicodeText {
    param([Parameter(Mandatory = $true)][string]$Path)
    $bytes = [IO.File]::ReadAllBytes($Path)
    return [pscustomobject]@{
        Ascii = [Text.Encoding]::ASCII.GetString($bytes)
        Unicode = [Text.Encoding]::Unicode.GetString($bytes)
    }
}

function Assert-RequiredProperties {
    param([Parameter(Mandatory = $true)]$Object, [Parameter(Mandatory = $true)][string[]]$Names)
    foreach ($name in $Names) {
        if ($null -eq $Object.PSObject.Properties[$name]) {
            throw "Required lock field missing: $name"
        }
    }
}

function Assert-RunLock {
    param([Parameter(Mandatory = $true)]$Value)
    Assert-RequiredProperties $Value @(
        "schema", "run_id", "source", "build", "runtime", "overrides",
        "launch_profile", "install", "run", "denylist_ref", "pre_state", "ledger_path"
    )
    if ($Value.schema -cne "hela-run-lock/v1" -or $Value.run_id -notmatch '^950m-v\d{3}-[a-z0-9-]+$') {
        throw "Unsupported lock schema or invalid GTX_950M run_id."
    }
    foreach ($pair in @(
        @($Value.source, @("root", "files_sha256")),
        @($Value.build, @("cmake_home", "binary_dir", "config", "target", "output", "sha256", "build_id")),
        @($Value.runtime, @("d3d12", "dxgi")),
        @($Value.overrides, @("manifest", "manifest_sha256", "count", "set_hash", "inventory_cache")),
        @($Value.launch_profile, @("sha256", "require_env")),
        @($Value.install, @("mode", "junction", "target")),
        @($Value.run, @("target_present", "monitor_timeout_s", "stall_policy", "trace", "evidence",
            "game_directory", "game_executable", "authorized")),
        @($Value.denylist_ref, @("path", "sha256")),
        @($Value.pre_state, @("d3d12", "dxgi", "overrides", "log"))
    )) {
        Assert-RequiredProperties $pair[0] $pair[1]
    }
    Assert-RequiredProperties $Value.run.evidence @(
        "root", "monitor_report", "process_status", "source_bmp", "backbuffer_bmp", "tcp_log", "stall_log"
    )
    Assert-RequiredProperties $Value.overrides.inventory_cache @("path", "sha256")
    Assert-RequiredProperties $Value.run.trace @("enabled", "min", "max")
    Assert-RequiredProperties $Value.pre_state.overrides @("present", "target")
    foreach ($pair in @(
        @($Value.source.files_sha256, "source.files_sha256"),
        @($Value.build.sha256, "build.sha256"),
        @($Value.build.build_id, "build.build_id"),
        @($Value.runtime.d3d12, "runtime.d3d12"),
        @($Value.runtime.dxgi, "runtime.dxgi"),
        @($Value.overrides.manifest_sha256, "overrides.manifest_sha256"),
        @($Value.overrides.set_hash, "overrides.set_hash"),
        @($Value.overrides.inventory_cache.sha256, "overrides.inventory_cache.sha256"),
        @($Value.launch_profile.sha256, "launch_profile.sha256"),
        @($Value.denylist_ref.sha256, "denylist_ref.sha256")
    )) {
        if ([string]$pair[0] -cnotmatch '^[0-9a-f]{64}$') {
            throw "Lock field $($pair[1]) must be a lowercase SHA-256."
        }
    }
    foreach ($stateName in @("d3d12", "dxgi", "log")) {
        $state = $Value.pre_state.PSObject.Properties[$stateName].Value
        Assert-RequiredProperties $state @("present")
        if ($state.present -and
            [string]$state.sha256 -cnotmatch '^[0-9a-f]{64}$') {
            throw "pre_state.$stateName requires a lowercase SHA-256 when present."
        }
    }
    if ($Value.pre_state.overrides.present -and
        [string]::IsNullOrWhiteSpace([string]$Value.pre_state.overrides.target)) {
        throw "pre_state.overrides.target is required when the junction exists."
    }
    if (-not $Value.pre_state.overrides.present -and $null -ne $Value.pre_state.overrides.target) {
        throw "pre_state.overrides.target must be null when the junction is absent."
    }
    if ($Value.build.config -cne "Release" -or $Value.build.target -cne "d3d12" -or
        $Value.install.mode -cne "junction" -or $Value.run.stall_policy -cne "log-only" -or
        $Value.run.trace.enabled -ne $true -or $Value.run.trace.min -gt $Value.run.trace.max -or
        $Value.run.monitor_timeout_s -lt 420) {
        throw "Lock contains unsupported build/install/timer/trace settings."
    }
    if ($Value.build.sha256 -cne $Value.runtime.d3d12) {
        throw "Lock build SHA must equal the pinned d3d12 runtime SHA."
    }
    if ($Value.run.authorized -ne $true) {
        throw "Lock does not contain explicit run authorization."
    }
    if ($Value.run.target_present -lt 100 -or $Value.run.target_present % 100 -ne 0) {
        throw "target_present must be a positive multiple of 100."
    }
    if ($Value.run.trace.min -gt $Value.run.target_present -or
        $Value.run.trace.max -lt $Value.run.target_present) {
        throw "Trace window must include target_present."
    }
}

function Add-Gate {
    param([string]$Id, [string]$Result, [string]$Detail)
    $record = [ordered]@{
        gate = $Id
        result = $Result
        detail = $Detail
        observed_utc = [DateTime]::UtcNow.ToString("o")
    }
    $script:GateResults.Add([pscustomobject]$record)
    if ($null -ne $script:Attestation) {
        $script:Attestation.gates = @($script:GateResults)
        Write-Attestation
    }
}

function Write-Attestation {
    if ($null -eq $script:Attestation -or [string]::IsNullOrWhiteSpace($script:RunRoot)) { return }
    $path = Join-Path $script:RunRoot "run-attestation.json"
    $tempPath = "$path.tmp"
    $json = ConvertTo-Json -InputObject $script:Attestation -Depth 30
    [IO.File]::WriteAllText($tempPath, $json, [Text.UTF8Encoding]::new($false))
    if ([IO.File]::Exists($path)) {
        [IO.File]::Replace($tempPath, $path, $null)
    } else {
        [IO.File]::Move($tempPath, $path)
    }
}

function Read-CMakeHome {
    param([Parameter(Mandatory = $true)][string]$BinaryDirectory)
    $cache = Join-Path $BinaryDirectory "CMakeCache.txt"
    if (-not (Test-Path -LiteralPath $cache -PathType Leaf)) { throw "CMake cache missing: $cache" }
    $line = Get-Content -LiteralPath $cache |
        Where-Object { $_ -match '^CMAKE_HOME_DIRECTORY:INTERNAL=' } |
        Select-Object -First 1
    if (-not $line) { throw "CMAKE_HOME_DIRECTORY missing from $cache" }
    return $line.Substring($line.IndexOf("=") + 1).Trim()
}

function Assert-SourceFunctionalChecks {
    param([Parameter(Mandatory = $true)][string]$Root)
    $commands = Get-Content -LiteralPath (Join-Path $Root "src\commands.cpp") -Raw
    $types = Get-Content -LiteralPath (Join-Path $Root "src\core.h") -Raw
    $resource = Get-Content -LiteralPath (Join-Path $Root "src\resource.cpp") -Raw
    $backbuffer = Get-Content -LiteralPath (Join-Path $Root "src\backbuffer.cpp") -Raw
    $indirect = [regex]::Match($commands,
        'void STDMETHODCALLTYPE CommandList::ExecuteIndirect\((?s:.*?)void STDMETHODCALLTYPE CommandList::CopyBufferRegion')
    $checks = [ordered]@{
        GetResource_RAIIOwnership = ($types -match '~Ptr\(\)\s*\{\s*if\s*\(p\)\s*p->Release\(\);' -and
            $types -match 'void Reset\(\)\s*\{\s*if\s*\(p\)\s*\{\s*p->Release\(\);')
        Dataflow_BindingUsesPut = ($commands -match 'GetResource\(srvResource\.Put\(\)\)' -and
            $commands -match 'GetResource\(uavResource\.Put\(\)\)')
        MissingCopyIdsAndOutcome = ($commands -match 'src_id=%s dst_id=%s' -and
            [regex]::IsMatch($commands, 'sourceIdText\s*=\s*source\s*\?.*?:\s*"null"',
                [Text.RegularExpressions.RegexOptions]::Singleline) -and
            [regex]::IsMatch($commands, 'destinationIdText\s*=\s*.*?:\s*"null"',
                [Text.RegularExpressions.RegexOptions]::Singleline) -and
            $commands -match 'id_missing=%u' -and $commands -match 'outcome=%s' -and
            $commands -match 'LogDataflowCopy\("CopyBufferRegion", src, dst' -and
            $commands -match 'LogDataflowCopy\("CopyTextureRegion", src, dst' -and
            $commands -match 'LogDataflowCopy\("CopyResource", src, dst')
        ResourceCreateIncludesDescriptor = ([regex]::IsMatch(
            $resource, '\[RESOURCE_CREATE\].*?dim=%u.*?width=%llu.*?height=%u.*?depth_or_array=%u.*?mips=%u.*?format=%u.*?sample_count=%u.*?sample_quality=%u.*?layout=%u.*?flags=0x%x.*?heap_type=%u.*?heap_flags=0x%x.*?tiled=%u',
            [Text.RegularExpressions.RegexOptions]::Singleline))
        BackbufferCreateIncludesDescriptor = ([regex]::IsMatch(
            $backbuffer, '\[RESOURCE_CREATE\].*?dim=%u.*?width=%llu.*?height=%u.*?depth_or_array=%u.*?mips=%u.*?format=%u.*?sample_count=%u.*?sample_quality=%u.*?layout=%u.*?flags=0x%x.*?heap_type=%u.*?heap_flags=0x%x.*?tiled=%u',
            [Text.RegularExpressions.RegexOptions]::Singleline))
        IndirectInitializesEvent = ($indirect.Success -and $indirect.Value -match 'BeginDataflowEvent\(state\)')
        DataflowWindowAndBinding = ($commands -match 'struct DataflowPresentWindow' -and
            $commands -match '\[DATAFLOW_BINDING\]')
    }
    $failed = @($checks.GetEnumerator() | Where-Object { -not $_.Value } | ForEach-Object { $_.Key })
    if ($failed.Count -gt 0) { throw "Functional source checks failed: $($failed -join ', ')" }
    return $checks
}

function Assert-DllFreshness {
    param([Parameter(Mandatory = $true)][DateTime]$DllTimeUtc,
        [Parameter(Mandatory = $true)][DateTime]$LatestSourceTimeUtc)
    if ($DllTimeUtc -le $LatestSourceTimeUtc) {
        throw "G3 STOP: DLL is not newer than every source file."
    }
}

function Assert-HardlinkExclusive {
    param([Parameter(Mandatory = $true)][string[]]$Paths)
    if ($Paths.Count -ne 1) { throw "G8 STOP: file is hard-linked/shared ($($Paths.Count) links)." }
}

function Assert-RuntimeLog {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$BuildId,
        [Parameter(Mandatory = $true)][string]$D3d12Sha256,
        [Parameter(Mandatory = $true)][string]$DxgiSha256
    )
    $text = Get-Content -LiteralPath $Path -Raw
    $buildMatches = [regex]::Matches($text, '\[BUILD_ID\] id=([0-9a-f]{64})')
    if ($buildMatches.Count -ne 1 -or $buildMatches[0].Groups[1].Value -cne $BuildId) {
        throw "G9 INVALID: runtime log is missing expected BUILD_ID."
    }
    $d3d12Line = @($text -split "`r?`n" | Where-Object { $_ -match 'MODULE_FINGERPRINT role=d3d12 ' })
    $dxgiLine = @($text -split "`r?`n" | Where-Object { $_ -match 'MODULE_FINGERPRINT role=dxgi_proxy ' })
    $d3d12Match = if ($d3d12Line.Count -eq 1) {
        [regex]::Match($d3d12Line[0], 'sha256=([0-9a-f]{64})')
    }
    $dxgiMatch = if ($dxgiLine.Count -eq 1) {
        [regex]::Match($dxgiLine[0], 'sha256=([0-9a-f]{64})')
    }
    if ($d3d12Line.Count -ne 1 -or $dxgiLine.Count -ne 1 -or
        -not $d3d12Match.Success -or -not $dxgiMatch.Success -or
        $d3d12Match.Groups[1].Value -cne $D3d12Sha256 -or
        $dxgiMatch.Groups[1].Value -cne $DxgiSha256) {
        throw "G9 INVALID: module fingerprints are missing or differ from installed runtime."
    }
    return [pscustomobject]@{
        build_id = $buildMatches[0].Groups[1].Value
        d3d12_sha256 = $d3d12Match.Groups[1].Value
        dxgi_sha256 = $dxgiMatch.Groups[1].Value
    }
}

function Get-IndirectTraceEvidence {
    param([Parameter(Mandatory = $true)][string]$Path)
    $text = Get-Content -LiteralPath $Path -Raw
    $matches = [regex]::Matches($text,
        '(?m)\[DATAFLOW_(?:DRAW|DISPATCH)\]\s+event=(\d+)\s+api=ExecuteIndirect(?:\s|$)')
    $ids = @($matches | ForEach-Object { [UInt64]$_.Groups[1].Value } |
        Where-Object { $_ -gt 0 } | Sort-Object -Unique)
    return [pscustomobject]@{
        observed = ($ids.Count -gt 0)
        event_ids = $ids
        count = $ids.Count
    }
}

function Invoke-VerifiedCMakeBuild {
    param([Parameter(Mandatory = $true)]$Build)
    $cmake = Get-Command cmake -ErrorAction Stop
    $arguments = @("--build", $Build.binary_dir, "--config", $Build.config, "--target", $Build.target)
    & $cmake.Source @arguments
    if ($LASTEXITCODE -ne 0) { throw "G2 STOP: CMake build failed with exit code $LASTEXITCODE." }
}

function Assert-MarkerGate {
    param([Parameter(Mandatory = $true)][string]$DllPath)
    $text = Get-AsciiAndUnicodeText -Path $DllPath
    $markers = @("RESOURCE_CREATE", "src_id=", "TARGET_SRV_BACKING",
        "DATAFLOW_BINDING", "DATAFLOW_DISPATCH", "event=")
    $result = [ordered]@{}
    $missing = [System.Collections.Generic.List[string]]::new()
    foreach ($marker in $markers) {
        $result[$marker] = [pscustomobject]@{
            ascii = $text.Ascii.Contains($marker)
            utf16le = $text.Unicode.Contains($marker)
        }
        if (-not $result[$marker].ascii -and -not $result[$marker].utf16le) {
            $missing.Add($marker)
        }
    }
    if ($missing.Count -gt 0) {
        throw "G4 STOP: markers absent in ASCII and UTF-16LE: $($missing -join ', ')."
    }
    return $result
}

function Assert-BuildIdBinary {
    param([Parameter(Mandatory = $true)][string]$DllPath, [Parameter(Mandatory = $true)][string]$BuildId)
    $text = Get-AsciiAndUnicodeText -Path $DllPath
    if (-not $text.Ascii.Contains($BuildId) -and -not $text.Unicode.Contains($BuildId)) {
        throw "G5 STOP: BUILD_ID $BuildId is absent from the DLL."
    }
}

function Read-Denylist {
    param([Parameter(Mandatory = $true)][string]$Path)
    $denylist = Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json
    if ($denylist.schema -cne "hela-artifact-denylist/v1" -or $null -eq $denylist.artifacts) {
        throw "Invalid denylist schema: $Path"
    }
    return $denylist
}

function Test-DenylistedHash {
    param([Parameter(Mandatory = $true)]$Denylist, [Parameter(Mandatory = $true)][string]$Sha256)
    return [bool](@($Denylist.artifacts | Where-Object {
        ([string]$_.sha256).ToLowerInvariant() -ceq $Sha256.ToLowerInvariant()
    }).Count)
}

function Copy-ToQuarantine {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$Sha256,
        [string]$DestinationDirectory = (Join-Path $script:ToolDirectory "quarantine")
    )
    $directory = $DestinationDirectory
    [IO.Directory]::CreateDirectory($directory) | Out-Null
    $destination = Join-Path $directory ("{0}-{1}" -f $Sha256.ToLowerInvariant(),
        [IO.Path]::GetFileName($Path))
    $sourceFull = [IO.Path]::GetFullPath($Path)
    $destinationFull = [IO.Path]::GetFullPath($destination)
    if (-not $sourceFull.Equals($destinationFull, [StringComparison]::OrdinalIgnoreCase)) {
        if ([IO.File]::Exists($destination)) {
            if ((Get-Sha256 -Path $destination) -cne $Sha256.ToLowerInvariant()) {
                throw "Quarantine destination already exists with a different hash: $destination"
            }
            [IO.File]::Delete($Path)
        } else {
            [IO.File]::Move($Path, $destination)
        }
    }
    if ((Get-Sha256 -Path $destination) -cne $Sha256.ToLowerInvariant()) {
        throw "Quarantine copy hash mismatch: $destination"
    }
    return $destination
}

function Assert-InventoryCache {
    param([Parameter(Mandatory = $true)]$Lock, [Parameter(Mandatory = $true)]$Manifest)
    $cacheInfo = $Lock.overrides.inventory_cache
    if ((Get-Sha256 -Path $cacheInfo.path) -cne $cacheInfo.sha256) {
        throw "G7 STOP: override inventory cache hash differs from lock."
    }
    $cache = Get-Content -LiteralPath $cacheInfo.path -Raw | ConvertFrom-Json
    if ($cache.schema -cne "hela-override-inventory/v1" -or
        $cache.manifest_sha256 -cne $Lock.overrides.manifest_sha256 -or
        $cache.set_hash -cne $Lock.overrides.set_hash) {
        throw "G7 STOP: override inventory cache is not pinned to this manifest/set."
    }
    if (@($cache.files).Count -ne [int]$Lock.overrides.count) {
        throw "G7 STOP: override inventory cache has the wrong number of files."
    }
    return $cache
}

function Assert-OverrideDirectory {
    param(
        [Parameter(Mandatory = $true)][string]$Directory,
        [Parameter(Mandatory = $true)]$Manifest,
        [Parameter(Mandatory = $true)]$Cache
    )
    if (-not (Test-Path -LiteralPath $Directory -PathType Container)) {
        throw "G7 STOP: override directory missing: $Directory"
    }
    $expectedNames = @($Manifest.overrides.PSObject.Properties.Name)
    [Array]::Sort($expectedNames, [StringComparer]::Ordinal)
    if (@(Get-ChildItem -LiteralPath $Directory -Directory).Count -gt 0) {
        throw "G7 STOP: unexpected subdirectory in override set."
    }
    $actualFiles = @(Get-ChildItem -LiteralPath $Directory -File)
    $actualNames = @($actualFiles | ForEach-Object { $_.Name })
    [Array]::Sort($actualNames, [StringComparer]::Ordinal)
    if (($expectedNames -join "`n") -cne ($actualNames -join "`n")) {
        throw "G7 STOP: installed override filenames/count differ from manifest."
    }
    $cacheMap = @{}
    foreach ($entry in $Cache.files) { $cacheMap[[string]$entry.name] = $entry }
    if ($cacheMap.Count -ne $expectedNames.Count) { throw "G7 STOP: inventory cache file count mismatch." }
    foreach ($file in $actualFiles) {
        $entry = $cacheMap[$file.Name]
        if ($null -eq $entry) { throw "G7 STOP: override missing from inventory cache: $($file.Name)" }
        $manifestHash = [string]$Manifest.overrides.PSObject.Properties[$file.Name].Value
        if ($manifestHash -cne [string]$entry.sha256) { throw "G7 STOP: cache/manifest hash mismatch: $($file.Name)" }
        if ([int64]$file.Length -ne [int64]$entry.bytes -or
            $file.LastWriteTimeUtc.ToString("o") -cne [string]$entry.last_write_utc) {
            if ((Get-Sha256 -Path $file.FullName) -cne $manifestHash) {
                throw "G7 STOP: changed override hash mismatch: $($file.Name)"
            }
        }
    }
}

function Get-EnvironmentFromManifest {
    param([Parameter(Mandatory = $true)]$Manifest, [Parameter(Mandatory = $true)][string]$RunDirectory)
    $profile = $Manifest.launchProfile
    $environment = @{}
    foreach ($property in $profile.environment.PSObject.Properties) {
        $value = [string]$property.Value
        if ($value -ceq "@RUN_OVERRIDES@") {
            $value = Join-Path $RunDirectory "launch-profile\overrides"
        } elseif ($value -ceq "@RUN_DUMP@") {
            $value = Join-Path $RunDirectory "launch-profile\dump"
        }
        $environment[$property.Name] = $value
    }
    $lines = foreach ($property in @($profile.environment.PSObject.Properties | Sort-Object Name)) {
        "$($property.Name)=$([string]$property.Value)"
    }
    if ((Get-TextSha256 -Text ((($lines -join "`n") + "`n"))) -cne [string]$profile.sha256) {
        throw "Manifest launch profile environment hash is invalid."
    }
    if ([string]$profile.sha256 -cne [string]$script:Lock.launch_profile.sha256) {
        throw "Launch profile hash differs from lock."
    }
    foreach ($name in $script:Lock.launch_profile.require_env) {
        if (-not $environment.ContainsKey([string]$name) -or
            [string]::IsNullOrWhiteSpace([string]$environment[[string]$name])) {
            throw "Required launch environment missing: $name"
        }
    }
    if ($environment["D3D12ON11_BINDING_MAP"] -notmatch '\S') {
        throw "D3D12ON11_BINDING_MAP is required."
    }
    if ($environment["D3D12ON11_DATAFLOW_TRACE"] -cne "1" -or
        $environment["D3D12ON11_DATAFLOW_PRESENT_MIN"] -cne [string]$script:Lock.run.trace.min -or
        $environment["D3D12ON11_DATAFLOW_PRESENT_MAX"] -cne [string]$script:Lock.run.trace.max) {
        throw "Launch profile trace settings do not match the run lock."
    }
    return $environment
}

function Get-ArgumentsFromManifest {
    param([Parameter(Mandatory = $true)]$Manifest)
    $profile = $Manifest.launchProfile
    $argumentProperty = $profile.PSObject.Properties["arguments"]
    if ($null -eq $argumentProperty) { return ,([string[]]@()) }
    $arguments = @($argumentProperty.Value)
    foreach ($argument in $arguments) {
        if ($argument -isnot [string] -or $argument -match '[\r\n]') {
            throw "Manifest launch profile contains an invalid argument."
        }
    }
    return ,([string[]]$arguments)
}

function Get-ExpectedPath {
    param([string]$Root, [string]$Relative)
    $fullRoot = [IO.Path]::GetFullPath($Root).TrimEnd("\") + "\"
    $fullPath = if ([IO.Path]::IsPathRooted($Relative)) {
        [IO.Path]::GetFullPath($Relative)
    } else {
        [IO.Path]::GetFullPath((Join-Path $Root $Relative))
    }
    if (-not $fullPath.StartsWith($fullRoot, [StringComparison]::OrdinalIgnoreCase)) {
        throw "Evidence output path must be inside run root: $fullPath"
    }
    return $fullPath
}

function Add-LedgerEntry {
    param([Parameter(Mandatory = $true)]$Entry)
    $ledgerPath = [IO.Path]::GetFullPath([string]$script:Lock.ledger_path)
    if (-not (Test-Path -LiteralPath $ledgerPath -PathType Leaf)) {
        throw "Ledger does not exist: $ledgerPath"
    }
    $ledger = Get-Content -LiteralPath $ledgerPath -Raw | ConvertFrom-Json
    if ($ledger.schema -cne "hela-950m-test-version-ledger/v1") {
        throw "Unexpected ledger schema."
    }
    $oldCount = @($ledger.test_versions).Count
    $oldEntriesJson = ConvertTo-Json -InputObject @($ledger.test_versions) -Compress -Depth 100
    $ledgerHashBefore = Get-Sha256 -Path $ledgerPath
    $ledger.test_versions = @($ledger.test_versions) + @($Entry)
    $ledger.latest_update = [DateTime]::UtcNow.ToString("o")
    $recordType = [string]$Entry.record_type
    $backup = Join-Path $script:RunRoot ("ledger\test-version-ledger.before-{0}.json" -f $recordType)
    [IO.Directory]::CreateDirectory((Split-Path -Parent $backup)) | Out-Null
    if (-not (Test-Path -LiteralPath $backup)) { [IO.File]::Copy($ledgerPath, $backup, $false) }
    if ((Get-Sha256 -Path $backup) -cne $ledgerHashBefore) {
        throw "Append-only ledger backup hash verification failed."
    }
    $temp = "$ledgerPath.tmp"
    [IO.File]::WriteAllText($temp, (ConvertTo-Json -InputObject $ledger -Depth 100),
        [Text.UTF8Encoding]::new($false))
    [IO.File]::Replace($temp, $ledgerPath, $null)
    $check = Get-Content -LiteralPath $ledgerPath -Raw | ConvertFrom-Json
    $preservedEntriesJson = ConvertTo-Json -InputObject @($check.test_versions | Select-Object -First $oldCount) `
        -Compress -Depth 100
    if (@($check.test_versions).Count -ne ($oldCount + 1) -or
        $check.test_versions[-1].version -cne $Entry.version -or
        $preservedEntriesJson -cne $oldEntriesJson) {
        throw "Append-only ledger verification failed."
    }
}

function ConvertTo-QuotedWin32Arg {
    param([Parameter(Mandatory = $true)][AllowEmptyString()][string]$Arg)
    if ($Arg.Length -eq 0) { return '""' }
    if ($Arg -notmatch '[\s"]') { return $Arg }
    $escaped = [regex]::Replace($Arg, '(\\*)"', '$1$1\"')
    $escaped = [regex]::Replace($escaped, '(\\+)$', '$1$1')
    return '"' + $escaped + '"'
}

function Join-Win32CommandLine {
    param([Parameter(Mandatory = $true)][string[]]$ArgsList)
    return (($ArgsList | ForEach-Object { ConvertTo-QuotedWin32Arg -Arg $_ }) -join " ")
}

function Get-RunDirectory {
    return Split-Path -Parent ([IO.Path]::GetFullPath([string]$script:Lock.overrides.manifest))
}

function Move-ExistingFile {
    param([string]$Path, [string]$BackupPath, $State)
    $exists = Test-Path -LiteralPath $Path -PathType Leaf
    if ([bool]$State.present -ne $exists) { throw "Pre-state presence mismatch: $Path" }
    if (-not $exists) { return }
    $hash = Get-Sha256 -Path $Path
    if ([string]$State.sha256 -cne $hash) { throw "Pre-state SHA mismatch: $Path" }
    if ($Path -ieq $script:GameLogPath) {
        $links = @(Get-HardlinkPaths -Path $Path)
        if ($null -eq $State.hardlinks -or
            (($links | Sort-Object) -join "`n") -cne ((@($State.hardlinks) | Sort-Object) -join "`n")) {
            throw "Pre-run log hardlink list differs from lock."
        }
        Assert-HardlinkExclusive -Paths $links
        $archive = Join-Path $script:BackupRoot "original-d3d12on11.log"
        [IO.Directory]::CreateDirectory((Split-Path -Parent $archive)) | Out-Null
        [IO.File]::Copy($Path, $archive, $false)
        if ((Get-Sha256 -Path $archive) -cne $hash) {
            throw "Pre-run log archive copy hash mismatch."
        }
        Assert-HardlinkExclusive -Paths @(Get-HardlinkPaths -Path $archive)
    }
    [IO.Directory]::CreateDirectory((Split-Path -Parent $BackupPath)) | Out-Null
    [IO.File]::Move($Path, $BackupPath)
}

function Restore-RunState {
    $restoreErrors = [System.Collections.Generic.List[string]]::new()
    $gameD3d12 = Join-Path $script:GameRoot "d3d12.dll"
    $gameDxgi = Join-Path $script:GameRoot "dxgi.dll"
    $backupD3d12 = Join-Path $script:BackupRoot "d3d12.dll"
    $backupDxgi = Join-Path $script:BackupRoot "dxgi.dll"
    $backupLog = Join-Path $script:BackupRoot "d3d12on11.log"
    $backupOverrides = Join-Path $script:BackupRoot "overrides"
    if ($script:LaunchStarted) {
        $matchingProcesses = @(Get-CimInstance Win32_Process -Filter "Name='Hela-Win64-Shipping.exe'" |
            Where-Object { $_.ExecutablePath -and
                $_.ExecutablePath.StartsWith($script:GameRoot, [StringComparison]::OrdinalIgnoreCase) })
        foreach ($process in $matchingProcesses) {
            try { Stop-Process -Id ([int]$process.ProcessId) -Force -ErrorAction Stop }
            catch { $restoreErrors.Add("Could not stop game PID $($process.ProcessId): $($_.Exception.Message)") }
        }
    }
    if ($null -ne $script:WatcherProcess -and -not $script:WatcherProcess.HasExited) {
        try {
            Stop-Process -Id $script:WatcherProcess.Id -Force -ErrorAction Stop
            $null = $script:WatcherProcess.WaitForExit(5000)
            if (-not $script:WatcherProcess.HasExited) { throw "Watcher did not exit." }
        }
        catch { $restoreErrors.Add("Could not stop watcher PID $($script:WatcherProcess.Id).") }
    }
    if ($null -ne $script:StallGuardProcess -and -not $script:StallGuardProcess.HasExited) {
        try {
            Stop-Process -Id $script:StallGuardProcess.Id -Force -ErrorAction Stop
            $null = $script:StallGuardProcess.WaitForExit(5000)
            if (-not $script:StallGuardProcess.HasExited) { throw "Stall guard did not exit." }
        } catch { $restoreErrors.Add("Could not stop log-only stall guard PID $($script:StallGuardProcess.Id).") }
    }

    $profileJunction = Join-Path (Get-RunDirectory) "launch-profile\overrides"
    if ($script:ProfileOverridesInstalled -and (Test-Path -LiteralPath $profileJunction)) {
        try {
            $profileLink = Get-Item -LiteralPath $profileJunction
            if ($profileLink.LinkType -ne "Junction" -or
                [IO.Path]::GetFullPath([string]$profileLink.Target).TrimEnd("\") -ine
                [IO.Path]::GetFullPath([string]$script:Lock.install.target).TrimEnd("\")) {
                throw "Run profile junction target/type changed unexpectedly."
            }
            [IO.Directory]::Delete($profileJunction)
        } catch { $restoreErrors.Add("Could not safely remove run profile junction: $($_.Exception.Message)") }
    }
    if (Test-Path -LiteralPath $script:Lock.install.junction) {
        try {
            $currentLink = Get-Item -LiteralPath $script:Lock.install.junction
            $currentTarget = [IO.Path]::GetFullPath([string]$currentLink.Target).TrimEnd("\")
            $runTarget = [IO.Path]::GetFullPath([string]$script:Lock.install.target).TrimEnd("\")
            $preTarget = $null
            if ([bool]$script:Lock.pre_state.overrides.present) {
                $preTarget = [IO.Path]::GetFullPath(
                    [string]$script:Lock.pre_state.overrides.target).TrimEnd("\")
            }
            if ($currentLink.LinkType -ne "Junction") {
                throw "Installed override path is no longer a junction."
            }
            if ([bool]$script:Lock.pre_state.overrides.present -and
                -not (Test-Path -LiteralPath $backupOverrides -PathType Container) -and
                $currentTarget -ieq $preTarget) {
                # Installation had not displaced the pre-run junction.
            } elseif ($script:OverridesInstalled -and $currentTarget -ieq $runTarget) {
                [IO.Directory]::Delete([string]$script:Lock.install.junction)
            } else {
                throw "Installed override target is neither the pre-state nor run target."
            }
        } catch { $restoreErrors.Add("Could not safely remove installed override junction: $($_.Exception.Message)") }
    }
    foreach ($item in @(
        @{ Path = $gameD3d12; Backup = $backupD3d12; State = $script:Lock.pre_state.d3d12 },
        @{ Path = $gameDxgi; Backup = $backupDxgi; State = $script:Lock.pre_state.dxgi }
    )) {
        $backupExists = Test-Path -LiteralPath $item.Backup -PathType Leaf
        $currentExists = Test-Path -LiteralPath $item.Path -PathType Leaf
        if ($currentExists) {
            try {
                $currentHash = Get-Sha256 -Path $item.Path
                $expectedInstalledHash = if ($item.Path -ieq $gameD3d12) {
                    [string]$script:Lock.runtime.d3d12
                } else { [string]$script:Lock.runtime.dxgi }
                $installedByRunner = if ($item.Path -ieq $gameD3d12) {
                    $script:D3d12Installed
                } else { $script:DxgiInstalled }
                if ([bool]$item.State.present -and
                    $currentHash -ceq [string]$item.State.sha256 -and -not $backupExists) {
                    # The pre-state file was never moved; leave it untouched.
                } elseif ($installedByRunner -and $currentHash -ceq $expectedInstalledHash) {
                    [IO.File]::Delete($item.Path)
                    $currentExists = $false
                } elseif ($backupExists -and $installedByRunner) {
                    $null = Copy-ToQuarantine -Path $item.Path -Sha256 $currentHash
                    $currentExists = $false
                } else {
                    throw "Unexpected runtime file changed; preserved at $($item.Path)."
                }
            } catch { $restoreErrors.Add("Could not safely remove installed DLL: $($item.Path): $($_.Exception.Message)") }
        }
        if ([bool]$item.State.present -and $backupExists) {
            if (Test-Path -LiteralPath $item.Path -PathType Leaf) {
                $restoreErrors.Add("Cannot restore pre-run DLL over an existing file: $($item.Path)")
            } else {
                try {
                    [IO.File]::Move($item.Backup, $item.Path)
                    if ((Get-Sha256 -Path $item.Path) -cne [string]$item.State.sha256) {
                        throw "Restored file hash mismatch: $($item.Path)"
                    }
                } catch { $restoreErrors.Add($_.Exception.Message) }
            }
        } elseif ([bool]$item.State.present) {
            if (-not (Test-Path -LiteralPath $item.Path -PathType Leaf) -or
                (Get-Sha256 -Path $item.Path) -cne [string]$item.State.sha256) {
                $restoreErrors.Add("Pre-run DLL was not restored: $($item.Path)")
            }
        } elseif (Test-Path -LiteralPath $item.Path -PathType Leaf) {
            $restoreErrors.Add("Unexpected file remains after restore: $($item.Path)")
        }
    }
    if ($script:LaunchStarted -and (Test-Path -LiteralPath $script:GameLogPath -PathType Leaf)) {
        try {
            $archive = Join-Path $script:RunRoot "logs\d3d12on11.log"
            [IO.Directory]::CreateDirectory((Split-Path -Parent $archive)) | Out-Null
            Assert-HardlinkExclusive -Paths @(Get-HardlinkPaths -Path $script:GameLogPath)
            [IO.File]::Copy($script:GameLogPath, $archive, $false)
            $archivedHash = Get-Sha256 -Path $archive
            $links = @(Get-HardlinkPaths -Path $archive)
            Assert-HardlinkExclusive -Paths $links
            $script:Attestation.log = [pscustomobject]@{
                path = $archive
                sha256 = $archivedHash
                hardlinks = $links
                archived_by_copy = $true
            }
            $script:Attestation.log_sha256 = $archivedHash
            $script:Attestation.log_hardlinks = $links
            $script:FreshLogArchived = $true
            [IO.File]::Delete($script:GameLogPath)
        } catch { $restoreErrors.Add("Fresh log archive failed: $($_.Exception.Message)") }
    }
    $stallPath = Get-ExpectedPath -Root $script:RunRoot -Relative $script:Lock.run.evidence.stall_log
    if (Test-Path -LiteralPath $stallPath -PathType Leaf) {
        $script:Attestation.stall_guard = [ordered]@{
            path = $stallPath
            sha256 = Get-Sha256 -Path $stallPath
            policy = "log-only"
            termination_enabled = $false
        }
    }
    if ([bool]$script:Lock.pre_state.log.present -and (Test-Path -LiteralPath $backupLog -PathType Leaf)) {
        try {
            if (Test-Path -LiteralPath $script:GameLogPath -PathType Leaf) {
                $restoreErrors.Add("Fresh log remains at game path before restoring original.")
            } else {
                [IO.File]::Move($backupLog, $script:GameLogPath)
                if ((Get-Sha256 -Path $script:GameLogPath) -cne [string]$script:Lock.pre_state.log.sha256) {
                    throw "Restored game log hash mismatch."
                }
                $restoredLinks = @(Get-HardlinkPaths -Path $script:GameLogPath)
                if (($restoredLinks | Sort-Object) -join "`n" -cne
                    ((@($script:Lock.pre_state.log.hardlinks) | Sort-Object) -join "`n")) {
                    throw "Restored game log hardlink list differs from pre-state."
                }
            }
        } catch { $restoreErrors.Add($_.Exception.Message) }
    } elseif ([bool]$script:Lock.pre_state.log.present) {
        if (-not (Test-Path -LiteralPath $script:GameLogPath -PathType Leaf)) {
            $restoreErrors.Add("Pre-run game log was not restored.")
        } elseif ((Get-Sha256 -Path $script:GameLogPath) -cne [string]$script:Lock.pre_state.log.sha256) {
            $restoreErrors.Add("Pre-run game log changed unexpectedly.")
        }
    } elseif (Test-Path -LiteralPath $script:GameLogPath -PathType Leaf) {
        $restoreErrors.Add("Unexpected game log remains after restore.")
    }
    if ([bool]$script:Lock.pre_state.overrides.present) {
        $junction = [string]$script:Lock.install.junction
        if (Test-Path -LiteralPath $backupOverrides -PathType Container) {
            try {
                if (Test-Path -LiteralPath $junction) {
                    throw "Cannot restore pre-run override junction over an existing path."
                }
                [IO.Directory]::Move($backupOverrides, $junction)
            }
            catch { $restoreErrors.Add("Could not restore pre-run override directory.") }
        } elseif (-not (Test-Path -LiteralPath $junction)) {
            $restoreErrors.Add("Pre-run override directory was not restored.")
        }
        if (Test-Path -LiteralPath $junction) {
            $restored = Get-Item -LiteralPath $junction
            $actualTarget = [string]$restored.Target
            if ($actualTarget -cne [string]$script:Lock.pre_state.overrides.target) {
                $restoreErrors.Add("Restored override target differs from pre-state.")
            }
        }
    } elseif (Test-Path -LiteralPath $script:Lock.install.junction) {
        $restoreErrors.Add("Unexpected override junction remains.")
    }
    return $restoreErrors
}

function Invoke-SelfTest {
    $tempRoot = Join-Path $env:TEMP ("hela-run-selftest-" + [Guid]::NewGuid().ToString("N"))
    [IO.Directory]::CreateDirectory($tempRoot) | Out-Null
    try {
        $cases = [System.Collections.Generic.List[object]]::new()
        $sentinel = Join-Path $tempRoot "valid-ledger-record.json"
        function Add-SelfTestCase {
            param([string]$Name, [string]$ExpectedPattern, [scriptblock]$Action)
            if (Test-Path -LiteralPath $sentinel) { Remove-Item -LiteralPath $sentinel -Force }
            $stopped = $false
            $failure = ""
            try {
                & $Action
                [IO.File]::WriteAllText($sentinel, "valid runtime-test-result")
            } catch {
                $failure = $_.Exception.Message
                $stopped = $failure -match $ExpectedPattern
            }
            $noValidRecord = -not (Test-Path -LiteralPath $sentinel)
            $cases.Add([pscustomobject]@{
                case = $Name
                expected = "STOP/INVALID; no valid ledger record"
                result = $(if ($stopped -and $noValidRecord) { "PASS" } else { "FAIL" })
            })
        }

        $originalBuild = Join-Path (Split-Path -Parent (Split-Path -Parent $script:ProjectRoot)) "build"
        if (-not (Test-Path -LiteralPath (Join-Path $originalBuild "CMakeCache.txt") -PathType Leaf)) {
            throw "Self-test fixture is missing the original Hela-Export\build CMake cache."
        }
        Add-SelfTestCase "1 cache points to wrong source root" "^G1 STOP" {
            Assert-CMakeHome -BinaryDirectory $originalBuild -ExpectedRoot $script:ProjectRoot
        }

        Add-SelfTestCase "2 DLL older than commands.cpp" "^G3 STOP" {
            Assert-DllFreshness -DllTimeUtc ([DateTime]::UtcNow.AddMinutes(-2)) `
                -LatestSourceTimeUtc ([DateTime]::UtcNow.AddMinutes(-1))
        }

        $markerPath = Join-Path $tempRoot "missing-marker.dll"
        $knownBad = Join-Path (Split-Path -Parent (Split-Path -Parent $script:ProjectRoot)) `
            "build\Release\d3d12.non-v070-FA65577F.dll"
        $knownBadHash = "fa65577f19676ef8cfb341ee5127df164632b69736e970ea6cad80298e8e1ab4"
        if ((Get-Sha256 -Path $knownBad) -cne $knownBadHash) {
            throw "Self-test fixture FA65577F is missing or has an unexpected hash."
        }
        [IO.File]::Copy($knownBad, $markerPath, $false)
        Add-SelfTestCase "3 quarantined FA65577F DLL fails DATAFLOW_BINDING marker" "^G4 STOP" {
            if ($((Get-AsciiAndUnicodeText -Path $markerPath).Ascii).Contains("DATAFLOW_BINDING")) {
                throw "G4 fixture unexpectedly contains DATAFLOW_BINDING."
            }
            Assert-MarkerGate -DllPath $markerPath
        }

        $idPath = Join-Path $tempRoot "wrong-build-id.dll"
        [IO.File]::WriteAllBytes($idPath, [Text.Encoding]::ASCII.GetBytes("a" * 64))
        Add-SelfTestCase "4 BUILD_ID differs from DLL" "^G5 STOP" {
            Assert-BuildIdBinary -DllPath $idPath -BuildId ("b" * 64)
        }

        $deny = [pscustomobject]@{ artifacts = @([pscustomobject]@{ sha256 = ("c" * 64) }) }
        $denyDll = Join-Path $tempRoot "denylisted.dll"
        [IO.File]::WriteAllBytes($denyDll, [Text.Encoding]::ASCII.GetBytes("denylisted"))
        $denyHash = Get-Sha256 -Path $denyDll
        $deny.artifacts[0].sha256 = $denyHash
        Add-SelfTestCase "5 denylisted DLL hash is quarantined" "^G6 STOP" {
            if (-not (Test-DenylistedHash -Denylist $deny -Sha256 $denyHash)) {
                throw "G6 did not deny this hash."
            }
            $quarantine = Join-Path $tempRoot "quarantine"
            $copy = Copy-ToQuarantine -Path $denyDll -Sha256 $denyHash -DestinationDirectory $quarantine
            if ((Get-Sha256 -Path $copy) -cne $denyHash) { throw "G6 quarantine hash mismatch." }
            throw "G6 STOP: quarantined denylisted DLL."
        }

        $overrideDir = Join-Path $tempRoot "overrides"
        [IO.Directory]::CreateDirectory($overrideDir) | Out-Null
        $oneBytes = [Text.Encoding]::ASCII.GetBytes("one")
        [IO.File]::WriteAllBytes((Join-Path $overrideDir "one.cso"), $oneBytes)
        $oneHash = Get-Sha256 -Path (Join-Path $overrideDir "one.cso")
        $manifestFixture = [pscustomobject]@{
            overrides = [pscustomobject]@{
                "one.cso" = $oneHash
                "two.cso" = ("d" * 64)
            }
        }
        $cacheFixture = [pscustomobject]@{
            files = @([pscustomobject]@{
                name = "one.cso"
                sha256 = $oneHash
                bytes = 3
                last_write_utc = (Get-Item (Join-Path $overrideDir "one.cso")).LastWriteTimeUtc.ToString("o")
            })
        }
        Add-SelfTestCase "6 installed override count differs" "^G7 STOP" {
            Assert-OverrideDirectory -Directory $overrideDir -Manifest $manifestFixture -Cache $cacheFixture
        }

        $hardlinkSource = Join-Path $tempRoot "game.log"
        $hardlinkPeer = Join-Path $tempRoot "other-run.log"
        [IO.File]::WriteAllText($hardlinkSource, "fixture")
        New-Item -ItemType HardLink -Path $hardlinkPeer -Target $hardlinkSource | Out-Null
        Add-SelfTestCase "7 game log hardlinked to another run" "^G8 STOP" {
            $links = @(Get-HardlinkPaths -Path $hardlinkSource)
            Assert-HardlinkExclusive -Paths $links
        }

        $badLog = Join-Path $tempRoot "bad.log"
        Set-Content -LiteralPath $badLog -Value "MODULE_FINGERPRINT role=d3d12 sha256=wrong"
        Add-SelfTestCase "8 log missing BUILD_ID/fingerprints" "^G9 INVALID" {
            Assert-RuntimeLog -Path $badLog -BuildId ("e" * 64) `
                -D3d12Sha256 ("f" * 64) -DxgiSha256 ("0" * 64)
        }

        $goodId = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
        $goodBinary = Join-Path $tempRoot "positive.dll"
        $markerText = "RESOURCE_CREATE src_id= TARGET_SRV_BACKING DATAFLOW_BINDING DATAFLOW_DISPATCH event= $goodId"
        [IO.File]::WriteAllBytes($goodBinary, [Text.Encoding]::ASCII.GetBytes($markerText))
        Assert-MarkerGate -DllPath $goodBinary | Out-Null
        Assert-BuildIdBinary -DllPath $goodBinary -BuildId $goodId
        $positiveDirectory = Join-Path $tempRoot "positive-overrides"
        [IO.Directory]::CreateDirectory($positiveDirectory) | Out-Null
        [IO.File]::WriteAllBytes((Join-Path $positiveDirectory "one.cso"), $oneBytes)
        $positiveManifest = [pscustomobject]@{ overrides = [pscustomobject]@{ "one.cso" = $oneHash } }
        $argumentFixture = [pscustomobject]@{
            launchProfile = [pscustomobject]@{
                arguments = @("-windowed", "-ResX=1280", "-ResY=720")
            }
        }
        $forwardedArguments = Get-ArgumentsFromManifest -Manifest $argumentFixture
        $argumentsForwarded = ($forwardedArguments.Count -eq 3 -and
            $forwardedArguments[0] -ceq "-windowed" -and
            $forwardedArguments[1] -ceq "-ResX=1280" -and
            $forwardedArguments[2] -ceq "-ResY=720")
        $positiveCache = [pscustomobject]@{ files = @([pscustomobject]@{
            name = "one.cso"
            sha256 = $oneHash
            bytes = 3
            last_write_utc = (Get-Item (Join-Path $positiveDirectory "one.cso")).LastWriteTimeUtc.ToString("o")
        }) }
        Assert-OverrideDirectory -Directory $positiveDirectory -Manifest $positiveManifest -Cache $positiveCache
        $sourceFunctional = Assert-SourceFunctionalChecks -Root $script:ProjectRoot
        $stallGuardText = Get-Content -LiteralPath (Join-Path $script:ProjectRoot "tools\Watch-HelaStall.ps1") -Raw
        $stallGuardSafe = ($stallGuardText -match 'terminationEnabled\s*=\s*\$false' -and
            $stallGuardText -match 'Math\]::Max\(30\.0,\s*3\.0\s*\*\s*\$maxProgressGapSeconds\)' -and
            $stallGuardText -match 'action\s*=\s*"none"' -and
            $stallGuardText -notmatch '\bStop-Process\b|\btaskkill\b')
        if (-not $stallGuardSafe) { throw "Log-only stall guard is missing adaptive observation or contains termination." }
        $positiveDllHash = Get-Sha256 -Path $goodBinary
        if ($positiveDllHash -cne (Get-Sha256 -Path $goodBinary) -or
            (Get-ManifestSetHash -Manifest $positiveManifest) -cne
                (Get-TextSha256 -Text ("one.cso:{0}`n" -f $oneHash))) {
            throw "Positive fixture hashes or override set are inconsistent."
        }
        $positiveVerdict = "FILE CORRETTI: " + ("s" + [char]0xEC)
        $cases.Add([pscustomobject]@{
            case = "positive markers, BUILD_ID, arguments and installed set"
            expected = $positiveVerdict
            result = $(if ($positiveDllHash -and $argumentsForwarded -and
                $positiveVerdict -match 'FILE CORRETTI: s' -and
                $sourceFunctional.Count -gt 0 -and $stallGuardSafe) { "PASS" } else { "FAIL" })
        })
        $exitCodes = @(0..9 | ForEach-Object { Get-GateExitCode -Gate "G$_" })
        if (@($exitCodes | Select-Object -Unique).Count -ne 10) {
            throw "Gate exit codes are not distinct."
        }
        $cases | Format-Table -AutoSize | Out-String | Write-Output
        $failed = @($cases | Where-Object { $_.result -ne "PASS" })
        if ($failed.Count -gt 0) { throw "Self-test failed: $($failed.Count) case(s)." }
        Write-Output "SELFTEST: PASS (8 negative cases + positive fixture; no Hela launch; no ledger writes)"
        $si = "s" + [char]0xEC
        Write-Output "VERDICT EXAMPLE: FILE CORRETTI: $si (BUILD_ID 0123456789ab..., DLL A1B2C3D4E5F6...) | MENU: no (0/921600 non neri; non validato)"
    } finally {
        if (Test-Path -LiteralPath $tempRoot -PathType Container) {
            Remove-Item -LiteralPath $tempRoot -Recurse -Force
        }
    }
}

if ($SelfTest) {
    Invoke-SelfTest
    exit 0
}

Invoke-SelfTest

if ([string]::IsNullOrWhiteSpace($LockPath)) {
    throw "Usage: Invoke-HelaRun.ps1 -LockPath <run-lock.json> -AuthorizeLaunch"
}
if (-not $AuthorizeLaunch) {
    throw "Launch blocked: explicit -AuthorizeLaunch confirmation is required."
}

$exitCode = 0
$reserved = $false
$restoreStatus = @()
try {
    $script:CurrentGate = "G0"
    $lockFullPath = [IO.Path]::GetFullPath($LockPath)
    $script:Lock = Get-Content -LiteralPath $lockFullPath -Raw | ConvertFrom-Json
    Assert-RunLock -Value $script:Lock
    $script:GameRoot = [IO.Path]::GetFullPath([string]$script:Lock.run.game_directory).TrimEnd("\") + "\"
    $script:GameLogPath = Join-Path $script:GameRoot "d3d12on11.log"
    $script:RunRoot = [IO.Path]::GetFullPath([string]$script:Lock.run.evidence.root)
    if (-not (Test-Path -LiteralPath $script:RunRoot -PathType Container)) {
        throw "G0 STOP: run evidence/package root must already exist."
    }
    if (Test-Path -LiteralPath (Join-Path $script:RunRoot "run-attestation.json") -PathType Leaf) {
        throw "G0 STOP: run-attestation already exists; refusing to overwrite."
    }
    $script:BackupRoot = Join-Path $script:RunRoot "pre-state"
    if (Test-Path -LiteralPath $script:BackupRoot) {
        throw "G0 STOP: pre-state backup directory already exists."
    }
    foreach ($outputPath in @(
        $script:Lock.run.evidence.monitor_report,
        $script:Lock.run.evidence.process_status,
        $script:Lock.run.evidence.source_bmp,
        $script:Lock.run.evidence.backbuffer_bmp,
        $script:Lock.run.evidence.tcp_log,
        $script:Lock.run.evidence.stall_log,
        "logs\d3d12on11.log"
    )) {
        $fullOutput = Get-ExpectedPath -Root $script:RunRoot -Relative ([string]$outputPath)
        if (Test-Path -LiteralPath $fullOutput) {
            throw "G0 STOP: evidence output already exists: $fullOutput"
        }
    }
    $script:Attestation = [ordered]@{
        schema = "hela-run-attestation/v1"
        run_id = $script:Lock.run_id
        gpu = "NVIDIA GeForce GTX 950M"
        runtime_test_performed = $false
        lock_sha256 = Get-Sha256 -Path $lockFullPath
        lock = $script:Lock
        started_utc = [DateTime]::UtcNow.ToString("o")
        gates = @()
        status = "incomplete"
        build_id_expected = [string]$script:Lock.build.build_id
        verdict = [ordered]@{ files_correct = $false; menu_validated = $false; menu_pixels_nonblack = $null; total_pixels = 921600 }
    }
    Add-Gate "G0" "PASS" "Lock parsed; unique run root and output paths verified."

    $script:CurrentGate = "G1"
    $sourceRoot = [IO.Path]::GetFullPath([string]$script:Lock.source.root)
    if (-not $sourceRoot.Equals([IO.Path]::GetFullPath($script:ProjectRoot),
            [StringComparison]::OrdinalIgnoreCase)) {
        throw "G1 STOP: source.root must be this proxy-source-trace-v070 tree."
    }
    $expectedBuildDirectory = [IO.Path]::GetFullPath((Join-Path $sourceRoot "build-v070"))
    if (-not [IO.Path]::GetFullPath([string]$script:Lock.build.binary_dir).Equals(
            $expectedBuildDirectory, [StringComparison]::OrdinalIgnoreCase)) {
        throw "G1 STOP: build directory must be the single build-v070 directory."
    }
    $expectedDllPath = [IO.Path]::GetFullPath((Join-Path $expectedBuildDirectory "Release\d3d12.dll"))
    if (-not [IO.Path]::GetFullPath([string]$script:Lock.build.output).Equals(
            $expectedDllPath, [StringComparison]::OrdinalIgnoreCase)) {
        throw "G1 STOP: DLL output must be build-v070\Release\d3d12.dll."
    }
    $sourceFingerprint = Get-SourceFingerprint -Root $sourceRoot
    if ($sourceFingerprint.Sha256 -cne [string]$script:Lock.source.files_sha256 -or
        $sourceFingerprint.Sha256 -cne [string]$script:Lock.build.build_id) {
        throw "G1 STOP: source files fingerprint differs from lock/build_id."
    }
    Assert-CMakeHome -BinaryDirectory $script:Lock.build.binary_dir -ExpectedRoot $sourceRoot
    if (-not [IO.Path]::GetFullPath([string]$script:Lock.build.cmake_home).Equals(
            $sourceRoot, [StringComparison]::OrdinalIgnoreCase)) {
        throw "G1 STOP: lock.build.cmake_home differs from lock.source.root."
    }
    Add-Gate "G1" "PASS" "Build cache and source root agree; source fingerprint $($sourceFingerprint.Sha256)."

    $script:CurrentGate = "G2"
    $dllPath = [IO.Path]::GetFullPath([string]$script:Lock.build.output)
    $alreadyBuilt = $false
    if (Test-Path -LiteralPath $dllPath -PathType Leaf) {
        try {
            $existingHash = Get-Sha256 -Path $dllPath
                    Assert-MarkerGate -DllPath $dllPath | Out-Null
                    Assert-BuildIdBinary -DllPath $dllPath -BuildId $sourceFingerprint.Sha256
                    $existingTime = (Get-Item -LiteralPath $dllPath).LastWriteTimeUtc
                    $alreadyBuilt = ($existingHash -ceq [string]$script:Lock.build.sha256 -and
                        $existingTime -gt $sourceFingerprint.LatestWriteUtc)
        } catch { $alreadyBuilt = $false }
    }
    if (-not $alreadyBuilt) {
        Invoke-VerifiedCMakeBuild -Build $script:Lock.build
    }
    if ((Get-Sha256 -Path $dllPath) -cne [string]$script:Lock.build.sha256) {
        $actual = Get-Sha256 -Path $dllPath
        $quarantined = Copy-ToQuarantine -Path $dllPath -Sha256 $actual
        throw "G2 STOP: built DLL SHA differs from lock; copied to quarantine: $quarantined"
    }
    Add-Gate "G2" $(if ($alreadyBuilt) { "SKIP" } else { "PASS" }) "Pinned build artifact SHA verified."

    $script:CurrentGate = "G3"
    $latestSourceTime = $sourceFingerprint.LatestWriteUtc
    $dllTime = (Get-Item -LiteralPath $dllPath).LastWriteTimeUtc
    Assert-DllFreshness -DllTimeUtc $dllTime -LatestSourceTimeUtc $latestSourceTime
    Add-Gate "G3" "PASS" "DLL timestamp is newer than source tree."

    $script:CurrentGate = "G4"
    $markers = Assert-MarkerGate -DllPath $dllPath
    $functional = Assert-SourceFunctionalChecks -Root $sourceRoot
    $script:Attestation.marker_gate = $markers
    $script:Attestation.functional_source_checks = $functional
    Add-Gate "G4" "PASS" "Binary markers (ASCII/UTF-16LE) and functional source checks passed."

    $script:CurrentGate = "G5"
    Assert-BuildIdBinary -DllPath $dllPath -BuildId $sourceFingerprint.Sha256
    $script:Attestation.build_id = $sourceFingerprint.Sha256
    Add-Gate "G5" "PASS" "BUILD_ID in binary matches current source fingerprint."

    $script:CurrentGate = "G6"
    $denylistPath = [IO.Path]::GetFullPath([string]$script:Lock.denylist_ref.path)
    $expectedDenylist = [IO.Path]::GetFullPath((Join-Path $script:ToolDirectory "denylist.json"))
    if (-not $denylistPath.Equals($expectedDenylist, [StringComparison]::OrdinalIgnoreCase)) {
        throw "G6 STOP: lock must reference this repository's permanent denylist."
    }
    if ((Get-Sha256 -Path $denylistPath) -cne [string]$script:Lock.denylist_ref.sha256) {
        throw "G6 STOP: denylist hash differs from lock."
    }
    $denylist = Read-Denylist -Path $denylistPath
    $dllHash = Get-Sha256 -Path $dllPath
    if (Test-DenylistedHash -Denylist $denylist -Sha256 $dllHash) {
        $quarantined = Copy-ToQuarantine -Path $dllPath -Sha256 $dllHash
        throw "G6 STOP: DLL hash is denylisted; copied to quarantine: $quarantined"
    }
    if ($dllHash -cne [string]$script:Lock.runtime.d3d12 -or
        $dllHash -cne [string]$script:Lock.build.sha256) {
        throw "G6 STOP: d3d12 runtime pin differs from the attested build."
    }
    Add-Gate "G6" "PASS" "Runtime SHA is pinned and absent from denylist."

    $script:CurrentGate = "G7"
    $manifestPath = [IO.Path]::GetFullPath([string]$script:Lock.overrides.manifest)
    if (-not [IO.Path]::GetFullPath((Get-RunDirectory)).Equals(
            [IO.Path]::GetFullPath([string]$script:Lock.run.evidence.root),
            [StringComparison]::OrdinalIgnoreCase)) {
        throw "G7 STOP: run manifest must be inside the locked evidence root."
    }
    if ((Get-Sha256 -Path $manifestPath) -cne [string]$script:Lock.overrides.manifest_sha256) {
        throw "G7 STOP: run manifest hash differs from lock."
    }
    $manifest = Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json
    if ($manifest.schema -cne "hela-run-manifest/v1" -or
        $manifest.testVersion -cne [string]$script:Lock.run_id -or
        @($manifest.overrides.PSObject.Properties).Count -ne [int]$script:Lock.overrides.count -or
        (Get-ManifestSetHash -Manifest $manifest) -cne [string]$script:Lock.overrides.set_hash) {
        throw "G7 STOP: manifest count/set hash/run id mismatch."
    }
    $cache = Assert-InventoryCache -Lock $script:Lock -Manifest $manifest
    $packageOverrides = [IO.Path]::GetFullPath([string]$script:Lock.install.target)
    Assert-OverrideDirectory -Directory $packageOverrides -Manifest $manifest -Cache $cache
    $packageRoot = Split-Path -Parent $packageOverrides
    $packageD3d12 = Join-Path $packageRoot "runtime\d3d12.dll"
    $packageDxgi = Join-Path $packageRoot "runtime\dxgi.dll"
    if ((Get-Sha256 -Path $packageD3d12) -cne [string]$script:Lock.runtime.d3d12 -or
        (Get-Sha256 -Path $packageDxgi) -cne [string]$script:Lock.runtime.dxgi) {
        throw "G7 STOP: package runtime hashes differ from lock."
    }
    if (Test-DenylistedHash -Denylist $denylist -Sha256 ([string]$script:Lock.runtime.dxgi)) {
        throw "G7 STOP: DXGI runtime hash is denylisted."
    }
    if (-not (Test-Path -LiteralPath ([string]$script:Lock.ledger_path) -PathType Leaf)) {
        throw "G7 STOP: test ledger is missing."
    }
    $environment = Get-EnvironmentFromManifest -Manifest $manifest -RunDirectory (Get-RunDirectory)
    if ((Test-Path -LiteralPath (Join-Path (Get-RunDirectory) "launch-profile\overrides")) -or
        (Test-Path -LiteralPath (Join-Path (Get-RunDirectory) "launch-profile\dump"))) {
        throw "G7 STOP: launch-profile output directories already exist."
    }
    $script:Attestation.launch_profile_sha256 = [string]$manifest.launchProfile.sha256
    Add-Gate "G7" "PASS" "Package, manifest, inventory cache, runtime and launch profile agree."

    $script:CurrentGate = "G8"
    $gameExe = [IO.Path]::GetFullPath([string]$script:Lock.run.game_executable)
    if (-not $gameExe.StartsWith($script:GameRoot, [StringComparison]::OrdinalIgnoreCase) -or
        -not (Test-Path -LiteralPath $gameExe -PathType Leaf)) {
        throw "G8 STOP: game executable is missing or outside game root."
    }
    $running = @(Get-CimInstance Win32_Process -Filter "Name='Hela-Win64-Shipping.exe'")
    if ($running.Count -gt 0) { throw "G8 STOP: Hela is already running." }
    if (-not (Test-Path -LiteralPath $script:Lock.run.evidence.root)) {
        throw "G8 STOP: evidence directory missing."
    }
    if ($script:Lock.run.authorized -ne $true) { throw "Run lock lacks authorization." }
    if ((Test-Path -LiteralPath $script:Lock.install.junction) -ne
        [bool]$script:Lock.pre_state.overrides.present) {
        throw "G8 STOP: installed override junction presence differs from pre_state."
    }
    if ([bool]$script:Lock.pre_state.overrides.present) {
        $preStateJunction = Get-Item -LiteralPath $script:Lock.install.junction
        if ($preStateJunction.LinkType -ne "Junction" -or
            [IO.Path]::GetFullPath([string]$preStateJunction.Target).TrimEnd("\") -ine
            [IO.Path]::GetFullPath([string]$script:Lock.pre_state.overrides.target).TrimEnd("\")) {
            throw "G8 STOP: pre-state override junction target/type differs from lock."
        }
    }
    foreach ($item in @(
        @{ Path = (Join-Path $script:GameRoot "d3d12.dll"); State = $script:Lock.pre_state.d3d12 },
        @{ Path = (Join-Path $script:GameRoot "dxgi.dll"); State = $script:Lock.pre_state.dxgi },
        @{ Path = $script:GameLogPath; State = $script:Lock.pre_state.log }
    )) {
        if ((Test-Path -LiteralPath $item.Path -PathType Leaf) -ne [bool]$item.State.present) {
            throw "G8 STOP: pre-state presence mismatch: $($item.Path)"
        }
        if ($item.State.present -and (Get-Sha256 -Path $item.Path) -cne [string]$item.State.sha256) {
            throw "G8 STOP: pre-state SHA mismatch: $($item.Path)"
        }
    }
    if (Test-Path -LiteralPath $script:GameLogPath) {
        $links = @(Get-HardlinkPaths -Path $script:GameLogPath)
        if ($null -eq $script:Lock.pre_state.log.hardlinks) {
            throw "G8 STOP: lock lacks pre-run hardlink attestation."
        }
        Assert-HardlinkExclusive -Paths $links
        if (($links | Sort-Object) -join "`n" -cne
            ((@($script:Lock.pre_state.log.hardlinks) | Sort-Object) -join "`n")) {
            throw "G8 STOP: game log is shared/hard-linked or differs from lock."
        }
    }

    $ledger = Get-Content -LiteralPath $script:Lock.ledger_path -Raw | ConvertFrom-Json
    $versions = @($ledger.test_versions | ForEach-Object { [string]$_.version })
    if ($versions -contains [string]$script:Lock.run_id) {
        throw "Run version already exists in ledger."
    }
    $numbers = @($versions | ForEach-Object {
        if ($_ -match '^950m-v(\d{3})-') { [int]$Matches[1] }
    } | Where-Object { $null -ne $_ })
    $next = 1
    if ($numbers.Count -gt 0) { $next = (($numbers | Measure-Object -Maximum).Maximum + 1) }
    if ($script:Lock.run_id -notmatch '^950m-v(\d{3})-' -or [int]$Matches[1] -ne $next) {
        throw "Run version must reserve the next unused sequential vNNN ($next)."
    }

    $script:BackupRoot = Join-Path $script:RunRoot "pre-state"
    [IO.Directory]::CreateDirectory($script:BackupRoot) | Out-Null
    $reservation = [ordered]@{
        record_type = "runtime-test-reservation"
        version = [string]$script:Lock.run_id
        recorded_utc = [DateTime]::UtcNow.ToString("o")
        gpu = [string]$ledger.gpu
        status = "reserved-preparing"
        runtime_d3d12_sha256 = [string]$script:Lock.runtime.d3d12
        runtime_dxgi_sha256 = [string]$script:Lock.runtime.dxgi
        source_files_sha256 = [string]$script:Lock.source.files_sha256
        build_id = [string]$script:Lock.build.build_id
        launch_profile_sha256 = [string]$script:Lock.launch_profile.sha256
        target_present = [int]$script:Lock.run.target_present
        runtime_test_performed = $false
        append_only_note = "Reserved by Invoke-HelaRun before installation/launch."
    }
    Add-LedgerEntry -Entry $reservation
    $script:ReservationWritten = $true

    $script:CurrentGate = "G7-install"
    $junction = [IO.Path]::GetFullPath([string]$script:Lock.install.junction)
    $target = [IO.Path]::GetFullPath([string]$script:Lock.install.target)
    if (-not $junction.StartsWith($script:GameRoot, [StringComparison]::OrdinalIgnoreCase)) {
        throw "Install junction must be under game directory."
    }
    if ([IO.Path]::GetPathRoot($junction) -ine [IO.Path]::GetPathRoot($script:RunRoot)) {
        throw "Run backups and game install must share a volume for reversible moves."
    }
    Move-ExistingFile -Path (Join-Path $script:GameRoot "d3d12.dll") `
        -BackupPath (Join-Path $script:BackupRoot "d3d12.dll") -State $script:Lock.pre_state.d3d12
    Move-ExistingFile -Path (Join-Path $script:GameRoot "dxgi.dll") `
        -BackupPath (Join-Path $script:BackupRoot "dxgi.dll") -State $script:Lock.pre_state.dxgi
    Move-ExistingFile -Path $script:GameLogPath `
        -BackupPath (Join-Path $script:BackupRoot "d3d12on11.log") -State $script:Lock.pre_state.log
    if ([bool]$script:Lock.pre_state.overrides.present) {
        $oldTarget = [string](Get-Item -LiteralPath $junction).Target
        if ($oldTarget -cne [string]$script:Lock.pre_state.overrides.target) {
            throw "Pre-state junction target differs from lock."
        }
        [IO.Directory]::Move($junction, (Join-Path $script:BackupRoot "overrides"))
    }
    $profileOverrides = Join-Path (Get-RunDirectory) "launch-profile\overrides"
    $profileDump = Join-Path (Get-RunDirectory) "launch-profile\dump"
    [IO.Directory]::CreateDirectory((Split-Path -Parent $profileOverrides)) | Out-Null
    [IO.Directory]::CreateDirectory($profileDump) | Out-Null
    New-Item -ItemType Junction -Path $junction -Target $target | Out-Null
    $script:OverridesInstalled = $true
    New-Item -ItemType Junction -Path $profileOverrides -Target $target | Out-Null
    $script:ProfileOverridesInstalled = $true
    $script:D3d12Installed = $true
    [IO.File]::Copy($dllPath, (Join-Path $script:GameRoot "d3d12.dll"), $false)
    $script:DxgiInstalled = $true
    [IO.File]::Copy($packageDxgi, (Join-Path $script:GameRoot "dxgi.dll"), $false)
    if ((Get-Sha256 -Path (Join-Path $script:GameRoot "d3d12.dll")) -cne [string]$script:Lock.runtime.d3d12 -or
        (Get-Sha256 -Path (Join-Path $script:GameRoot "dxgi.dll")) -cne [string]$script:Lock.runtime.dxgi) {
        throw "Installed runtime hashes differ from lock."
    }
    Assert-OverrideDirectory -Directory $junction -Manifest $manifest -Cache $cache
    $junctionInfo = Get-Item -LiteralPath $junction
    if ($junctionInfo.LinkType -ne "Junction" -or
        [IO.Path]::GetFullPath([string]$junctionInfo.Target).TrimEnd("\") -ine $target.TrimEnd("\")) {
        throw "G7 STOP: installed override junction target differs from lock."
    }
    Add-Gate "G7-install" "PASS" "Junction target, installed set and runtime hashes verified."

    $script:CurrentGate = "G8"
    if (Test-Path -LiteralPath $script:GameLogPath -PathType Leaf) {
        throw "G8 STOP: previous game log was not archived and removed."
    }
    $watchScript = Join-Path $script:ProjectRoot "tools\Watch-HelaTcp.ps1"
    $tcpPath = Get-ExpectedPath -Root $script:RunRoot -Relative $script:Lock.run.evidence.tcp_log
    if (-not (Test-Path -LiteralPath $watchScript -PathType Leaf)) {
        throw "G8 STOP: TCP watcher script is missing: $watchScript"
    }
    $watchHost = Join-Path $PSHOME "pwsh.exe"
    if (-not (Test-Path -LiteralPath $watchHost -PathType Leaf)) {
        $watchHostCommand = Get-Command powershell.exe -ErrorAction Stop
        $watchHost = $watchHostCommand.Source
    }
    $watchArgs = @("-NoProfile", "-ExecutionPolicy", "Bypass", "-File", $watchScript,
        "-GameDirectory", $script:GameRoot.TrimEnd("\"), "-OutputPath", $tcpPath)
    $watchCommandLine = Join-Win32CommandLine -ArgsList $watchArgs
    $script:WatcherProcess = Start-Process -FilePath $watchHost `
        -ArgumentList $watchCommandLine -PassThru -WindowStyle Hidden
    $watchDeadline = [DateTime]::UtcNow.AddSeconds(15)
    while ([DateTime]::UtcNow -lt $watchDeadline -and
        (-not (Test-Path -LiteralPath $tcpPath -PathType Leaf) -or
            -not (Select-String -LiteralPath $tcpPath -Pattern '"type":"monitor-start"' -Quiet))) {
        Start-Sleep -Milliseconds 100
        if ($script:WatcherProcess.HasExited) { throw "G8 STOP: TCP watcher exited during startup." }
    }
    if (-not (Test-Path -LiteralPath $tcpPath -PathType Leaf) -or
        -not (Select-String -LiteralPath $tcpPath -Pattern '"type":"monitor-start"' -Quiet)) {
        throw "G8 STOP: TCP watcher did not write its start record."
    }
    $stallScript = Join-Path $script:ProjectRoot "tools\Watch-HelaStall.ps1"
    if (-not (Test-Path -LiteralPath $stallScript -PathType Leaf)) {
        throw "G8 STOP: log-only stall guard is missing: $stallScript"
    }
    $stallPath = Get-ExpectedPath -Root $script:RunRoot -Relative $script:Lock.run.evidence.stall_log
    $stallArgs = @("-NoProfile", "-ExecutionPolicy", "Bypass", "-File", $stallScript,
        "-GameDirectory", $script:GameRoot.TrimEnd("\"), "-LogPath", $script:GameLogPath,
        "-OutputPath", $stallPath, "-DurationSeconds",
        ([Math]::Min(86400, [int]$script:Lock.run.monitor_timeout_s + 30)).ToString())
    $stallCommandLine = Join-Win32CommandLine -ArgsList $stallArgs
    $script:StallGuardProcess = Start-Process -FilePath $watchHost `
        -ArgumentList $stallCommandLine -PassThru -WindowStyle Hidden
    $stallDeadline = [DateTime]::UtcNow.AddSeconds(15)
    while ([DateTime]::UtcNow -lt $stallDeadline -and
        (-not (Test-Path -LiteralPath $stallPath -PathType Leaf) -or
            -not (Select-String -LiteralPath $stallPath -Pattern '"terminationEnabled":false' -Quiet))) {
        Start-Sleep -Milliseconds 100
        if ($script:StallGuardProcess.HasExited) { throw "G8 STOP: log-only stall guard exited during startup." }
    }
    if (-not (Test-Path -LiteralPath $stallPath -PathType Leaf) -or
        -not (Select-String -LiteralPath $stallPath -Pattern '"terminationEnabled":false' -Quiet)) {
        throw "G8 STOP: log-only stall guard did not write its start record."
    }
    $script:Attestation.status = "preflight"
    Add-Gate "G8" "PASS" "No Hela process; fresh log path, TCP watcher and adaptive log-only stall guard verified."

    $monitor = Join-Path $script:ToolDirectory "Start-HelaLiveMonitor.ps1"
    $runDirectory = Get-RunDirectory
    $reportPath = Get-ExpectedPath -Root $script:RunRoot -Relative $script:Lock.run.evidence.monitor_report
    $processStatusPath = Get-ExpectedPath -Root $script:RunRoot -Relative $script:Lock.run.evidence.process_status
    $sourceBmp = Get-ExpectedPath -Root $script:RunRoot -Relative $script:Lock.run.evidence.source_bmp
    $backbufferBmp = Get-ExpectedPath -Root $script:RunRoot -Relative $script:Lock.run.evidence.backbuffer_bmp
    foreach ($output in @($reportPath, $processStatusPath, $sourceBmp, $backbufferBmp)) {
        if (Test-Path -LiteralPath $output) { throw "Refusing to overwrite run output: $output" }
        [IO.Directory]::CreateDirectory((Split-Path -Parent $output)) | Out-Null
    }
    $monitorArgs = @{
        GameExePath = [string]$script:Lock.run.game_executable
        LogPath = $script:GameLogPath
        JsonOutPath = $reportPath
        ProcessStatusPath = $processStatusPath
        SourceBmpPath = $sourceBmp
        BackbufferBmpPath = $backbufferBmp
        RunManifestPath = $manifestPath
        OverrideInventoryCachePath = [string]$script:Lock.overrides.inventory_cache.path
        OverrideInventoryCacheSha256 = [string]$script:Lock.overrides.inventory_cache.sha256
        OverrideSetHash = [string]$script:Lock.overrides.set_hash
        LaunchEnvironmentProfileName = [string]$manifest.launchProfile.name
        LaunchEnvironmentProfileSha256 = [string]$script:Lock.launch_profile.sha256
        LaunchEnvironment = $environment
        MonitorMaxWaitSeconds = [UInt32]$script:Lock.run.monitor_timeout_s
        LaunchGame = $true
        EnableReadback = $true
        EnableFullBmpReadback = $true
        FullBmpPresent = [UInt32]$script:Lock.run.target_present
        StopAfterPresent = [UInt32]$script:Lock.run.target_present
        StopGameAfterMonitor = $true
        LaunchArguments = Get-ArgumentsFromManifest -Manifest $manifest
    }
    $running = @(Get-CimInstance Win32_Process -Filter "Name='Hela-Win64-Shipping.exe'")
    if ($running.Count -gt 0) { throw "G8 STOP: Hela started after preflight; refusing to launch another instance." }
    if ($script:WatcherProcess.HasExited -or $script:StallGuardProcess.HasExited) {
        throw "G8 STOP: TCP watcher or log-only stall guard exited before launch."
    }
    $script:CurrentGate = "G9"
    $script:LaunchStarted = $true
    $script:Attestation.status = "running"
    $script:Attestation.launch_started_utc = [DateTime]::UtcNow.ToString("o")
    $script:Attestation.runtime_test_performed = $true
    Write-Attestation
    & $monitor @monitorArgs

    if (-not (Test-Path -LiteralPath $reportPath -PathType Leaf)) { throw "G9 INVALID: monitor report missing." }
    if (-not (Test-Path -LiteralPath $processStatusPath -PathType Leaf)) {
        throw "G9 INVALID: launcher process status is missing."
    }
    $processStatus = Get-Content -LiteralPath $processStatusPath -Raw | ConvertFrom-Json
    if ($processStatus.schema -cne "hela-launcher-process-status/v1" -or
        $null -eq $processStatus.game.process_id -or
        $processStatus.game.exited_after_cleanup -ne $true) {
        throw "G9 INVALID: launcher did not attest a started and stopped Hela process."
    }
    $remainingGame = @(Get-CimInstance Win32_Process -Filter "Name='Hela-Win64-Shipping.exe'")
    if ($remainingGame.Count -gt 0) {
        throw "G9 INVALID: Hela remains running after the target monitor completed."
    }
    $script:Attestation.process_status = $processStatus
    $report = Get-Content -LiteralPath $reportPath -Raw | ConvertFrom-Json
    if ($report.capture_target.complete -ne $true -or
        $report.capture_target.present -ne [int]$script:Lock.run.target_present) {
        throw "G9 INVALID: target Present readback incomplete."
    }
    if ($null -eq $report.capture_target.source_readback -or
        $null -eq $report.capture_target.backbuffer_readback) {
        throw "G9 INVALID: target source/backbuffer readback records are missing."
    }
    $sourceInfo = Get-BmpInspection -Path $sourceBmp -ExpectedWidth 1280 -ExpectedHeight 720
    $backInfo = Get-BmpInspection -Path $backbufferBmp -ExpectedWidth 1280 -ExpectedHeight 720
    if ($sourceInfo.Total -ne 921600 -or $backInfo.Total -ne 921600) {
        throw "G9 INVALID: unexpected full-frame pixel count."
    }
    foreach ($pair in @(
        @{ Name = "source"; Actual = $sourceInfo; Report = $report.bmp_verification.source },
        @{ Name = "backbuffer"; Actual = $backInfo; Report = $report.bmp_verification.backbuffer }
    )) {
        if ($null -eq $pair.Report -or
            [int]$pair.Report.non_black_pixels -ne $pair.Actual.NonBlack -or
            [int]$pair.Report.total_pixels -ne $pair.Actual.Total) {
            throw "G9 INVALID: BMP inspection differs from monitor report for $($pair.Name)."
        }
    }
    $logTime = (Get-Item -LiteralPath $script:GameLogPath).LastWriteTimeUtc
    if ($logTime -lt [DateTime]::Parse($script:Attestation.launch_started_utc).ToUniversalTime()) {
        throw "G9 INVALID: game log is not fresh for this run."
    }
    Assert-HardlinkExclusive -Paths @(Get-HardlinkPaths -Path $script:GameLogPath)
    $runtimeLogIdentity = Assert-RuntimeLog -Path $script:GameLogPath -BuildId ([string]$script:Lock.build.build_id) `
        -D3d12Sha256 ([string]$script:Lock.runtime.d3d12) -DxgiSha256 ([string]$script:Lock.runtime.dxgi)
    $script:Attestation.build_id_letto_dal_log = $runtimeLogIdentity.build_id
    $script:Attestation.fingerprint_letti_dal_log = [ordered]@{
        d3d12 = $runtimeLogIdentity.d3d12_sha256
        dxgi = $runtimeLogIdentity.dxgi_sha256
    }
    $indirectEvidence = Get-IndirectTraceEvidence -Path $script:GameLogPath
    $script:Attestation.indirect_event_evidence = $indirectEvidence
    if ($script:Lock.run.PSObject.Properties["require_indirect_event"] -and
        [bool]$script:Lock.run.require_indirect_event -and -not $indirectEvidence.observed) {
        throw "G9 INVALID: lock requires a nonzero ExecuteIndirect event ID, but none was observed."
    }
    $script:Attestation.bmp = [ordered]@{
        source_nonblack = $sourceInfo.NonBlack
        backbuffer_nonblack = $backInfo.NonBlack
        total = $sourceInfo.Total
        source_sha256 = $sourceInfo.Sha256
        backbuffer_sha256 = $backInfo.Sha256
    }
    Add-Gate "G9" "PASS" "BUILD_ID, module fingerprints, target and both BMPs verified."
    $script:Attestation.status = "captured-menu-unvalidated"
    $script:Attestation.verdict.files_correct = $true
    $script:Attestation.verdict.capture_complete = $true
    $script:Attestation.verdict.test_success = $false
    $script:Attestation.verdict.menu_pixels_nonblack = [int]$sourceInfo.NonBlack
    $script:Attestation.verdict.menu_validated = $false
    $script:Attestation.verdict.note = "Non-black pixels do not independently validate menu visibility."
} catch {
    $exitCode = Get-GateExitCode -Gate $script:CurrentGate
    $message = $_.Exception.Message
    if ($script:CurrentGate -match '^G[0-9](?:-[a-z-]+)?$' -and
        $message -notmatch "^$([regex]::Escape($script:CurrentGate)) (STOP|INVALID):") {
        $message = "$($script:CurrentGate) STOP: $message"
    }
    if ($null -ne $script:Attestation) {
        $script:Attestation.status = if ($script:LaunchStarted) { "invalid" } else { "blocked" }
        $script:Attestation.failure = $message
        $existingFailure = @($script:GateResults | Where-Object {
            $_.gate -ceq $script:CurrentGate -and $_.result -ceq "FAIL"
        })
        if ($script:CurrentGate -match '^G[0-9](?:-[a-z-]+)?$' -and $existingFailure.Count -eq 0) {
            Add-Gate -Id $script:CurrentGate -Result "FAIL" -Detail $message
        }
        Write-Attestation
    }
    [Console]::Error.WriteLine($message)
} finally {
    if ($null -ne $script:Lock -and -not [string]::IsNullOrWhiteSpace($script:RunRoot)) {
        $script:CurrentGate = "RESTORE"
        if ($script:ReservationWritten) {
            $restoreStatus = Restore-RunState
        } else {
            $restoreStatus = @()
        }
        if ($null -ne $script:Attestation) {
            $script:Attestation.restoration = [pscustomobject]@{
                passed = ($restoreStatus.Count -eq 0)
                errors = @($restoreStatus)
            }
            if ($restoreStatus.Count -gt 0) {
                $exitCode = 20
                $script:Attestation.status = "invalid"
                $script:Attestation.verdict.files_correct = $false
                $script:Attestation.failure = "Restore failed: $($restoreStatus -join '; ')"
            }
            $script:Attestation.completed_utc = [DateTime]::UtcNow.ToString("o")
            if ($script:ReservationWritten) {
                $script:Attestation.ledger_result = [ordered]@{
                    record_type = "runtime-test-result"
                    status = [string]$script:Attestation.status
                    runtime_test_performed = [bool]$script:LaunchStarted
                }
            }
            Write-Attestation
            if ($script:ReservationWritten) {
                $attestationPath = Join-Path $script:RunRoot "run-attestation.json"
                $completedAttestation = Get-Content -LiteralPath $attestationPath -Raw | ConvertFrom-Json
                $resultRecord = [ordered]@{
                    record_type = "runtime-test-result"
                    version = [string]$completedAttestation.run_id
                    recorded_utc = [DateTime]::UtcNow.ToString("o")
                    gpu = [string]$completedAttestation.gpu
                    status = [string]$completedAttestation.status
                    runtime_test_performed = [bool]$completedAttestation.runtime_test_performed
                    source_files_sha256 = [string]$completedAttestation.lock.source.files_sha256
                    build_id = [string]$completedAttestation.lock.build.build_id
                    run_manifest_sha256 = [string]$completedAttestation.lock.overrides.manifest_sha256
                    runtime_d3d12_sha256 = [string]$completedAttestation.lock.runtime.d3d12
                    runtime_dxgi_sha256 = [string]$completedAttestation.lock.runtime.dxgi
                    launch_profile_sha256 = [string]$completedAttestation.lock.launch_profile.sha256
                    target_present = [int]$completedAttestation.lock.run.target_present
                    attestation_path = $attestationPath
                    attestation_sha256 = Get-Sha256 -Path $attestationPath
                    gates = @($completedAttestation.gates)
                    log_sha256 = $completedAttestation.log_sha256
                    log_hardlinks = $completedAttestation.log_hardlinks
                    bmp = $completedAttestation.bmp
                    verdict = $completedAttestation.verdict
                    restoration = $completedAttestation.restoration
                    append_only_note = "Result generated from run-attestation by Invoke-HelaRun; prior ledger records were not edited."
                }
                try { Add-LedgerEntry -Entry $resultRecord }
                catch {
                    $exitCode = 21
                    [Console]::Error.WriteLine("Could not append run result to ledger: $($_.Exception.Message)")
                }
            }
        }
    }
}

if ($null -ne $script:Attestation) {
    $filesLabel = if ($script:Attestation.verdict.files_correct) { "s" + [char]0xEC } else { "no" }
    $menuPixels = $script:Attestation.verdict.menu_pixels_nonblack
    if ($null -eq $menuPixels) { $menuPixels = "n/d" }
    $menuLabel = if ($script:Attestation.verdict.menu_validated) { "s" + [char]0xEC } else { "no (non validato)" }
    $buildPrefix = ([string]$script:Lock.build.build_id).Substring(0, 12)
    $dllPrefix = if (Test-Path -LiteralPath $script:Lock.build.output -PathType Leaf) {
        (Get-Sha256 -Path $script:Lock.build.output).Substring(0, 12)
    } else { "n/d" }
    Write-Output "FILE CORRETTI: $filesLabel (BUILD_ID $buildPrefix..., DLL $dllPrefix...) | MENU: $menuLabel ($menuPixels/921600 non neri)"
}
exit $exitCode
