[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$ManifestPath,
    [Parameter(Mandatory = $true)]
    [string]$OverrideSource,
    [Parameter(Mandatory = $true)]
    [string]$RuntimeSource,
    [Parameter(Mandatory = $true)]
    [string]$OutputPath,
    [string]$PackageGateScript = ""
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"
if ([string]::IsNullOrWhiteSpace($PackageGateScript)) {
    $PackageGateScript = Join-Path $PSScriptRoot "Assert-HelaPackageGate.ps1"
}

function Get-Sha256 {
    param([Parameter(Mandatory = $true)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        throw "Required file not found: $Path"
    }
    return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant()
}

function Write-JsonFile {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)]$Value
    )
    $json = ConvertTo-Json -InputObject $Value -Depth 8
    [IO.File]::WriteAllText($Path, $json, (New-Object System.Text.UTF8Encoding($false)))
}

function Test-PathWithin {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$Parent
    )
    $normalizedPath = [IO.Path]::GetFullPath($Path).TrimEnd('\')
    $normalizedParent = [IO.Path]::GetFullPath($Parent).TrimEnd('\')
    return $normalizedPath.StartsWith(
        $normalizedParent + '\',
        [StringComparison]::OrdinalIgnoreCase
    )
}

$manifestFile = [IO.Path]::GetFullPath($ManifestPath)
$overrideRoot = [IO.Path]::GetFullPath($OverrideSource)
$runtimeRoot = [IO.Path]::GetFullPath($RuntimeSource)
$outputRoot = [IO.Path]::GetFullPath($OutputPath)
$gateFile = [IO.Path]::GetFullPath($PackageGateScript)

if (-not (Test-Path -LiteralPath $manifestFile -PathType Leaf)) {
    throw "Run manifest not found: $manifestFile"
}
if (-not (Test-Path -LiteralPath $overrideRoot -PathType Container)) {
    throw "Override source directory not found: $overrideRoot"
}
if (-not (Test-Path -LiteralPath $runtimeRoot -PathType Container)) {
    throw "Runtime source directory not found: $runtimeRoot"
}
if (-not (Test-Path -LiteralPath $gateFile -PathType Leaf)) {
    throw "Package gate script not found: $gateFile"
}
if (Test-Path -LiteralPath $outputRoot) {
    throw "Refusing to overwrite existing package path: $outputRoot"
}
foreach ($sourceRoot in @($overrideRoot, $runtimeRoot)) {
    if ((Test-PathWithin -Path $outputRoot -Parent $sourceRoot) -or
        (Test-PathWithin -Path $sourceRoot -Parent $outputRoot) -or
        $outputRoot.Equals($sourceRoot, [StringComparison]::OrdinalIgnoreCase)) {
        throw "Output path must not overlap a source directory: $outputRoot"
    }
}
if ((Test-PathWithin -Path $manifestFile -Parent $outputRoot) -or
    $manifestFile.Equals($outputRoot, [StringComparison]::OrdinalIgnoreCase)) {
    throw "Output path must not contain or replace the run manifest: $outputRoot"
}

$manifest = Get-Content -LiteralPath $manifestFile -Raw | ConvertFrom-Json
if ($manifest.schema -ne "hela-run-manifest/v1" -or
    $manifest.runtimeAttestation -ne "module-and-shader-sha256" -or
    [string]::IsNullOrWhiteSpace([string]$manifest.testVersion)) {
    throw "Manifest schema, runtime attestation, or testVersion is invalid: $manifestFile"
}
if ($null -eq $manifest.runtime -or $null -eq $manifest.overrides) {
    throw "Manifest must contain runtime and overrides objects: $manifestFile"
}

$runtimeSources = [ordered]@{}
foreach ($role in @("d3d12", "dxgi")) {
    $expectedHash = [string]$manifest.runtime.$role
    if ($expectedHash -notmatch '^[0-9a-fA-F]{64}$') {
        throw "Invalid runtime SHA-256 for $role in manifest."
    }
    $sourcePath = Join-Path $runtimeRoot ($role + ".dll")
    if (-not (Test-Path -LiteralPath $sourcePath -PathType Leaf)) {
        throw "Runtime source DLL not found: $sourcePath"
    }
    $runtimeSources[$role] = [ordered]@{
        path = $sourcePath
        sha256 = $expectedHash.ToLowerInvariant()
    }
}

$overrideProperties = @($manifest.overrides.PSObject.Properties | Sort-Object Name)
$overrideSources = New-Object 'System.Collections.Generic.List[object]'
foreach ($property in $overrideProperties) {
    $name = [string]$property.Name
    $expectedHash = [string]$property.Value
    if ($name -notmatch '^[0-9a-fA-F]{16}\.cso$') {
        throw "Manifest override name is not a 16-hex .cso filename: $name"
    }
    if ($expectedHash -notmatch '^[0-9a-fA-F]{64}$') {
        throw "Invalid override SHA-256 in manifest: $name"
    }
    $sourcePath = Join-Path $overrideRoot $name
    if (-not (Test-Path -LiteralPath $sourcePath -PathType Leaf)) {
        throw "Override source file not found: $sourcePath"
    }
    $overrideSources.Add([pscustomobject]@{
        name = $name
        path = $sourcePath
        sha256 = $expectedHash.ToLowerInvariant()
    })
}

$createdOutput = $false
try {
    New-Item -ItemType Directory -Path $outputRoot | Out-Null
    $createdOutput = $true
    $runtimeDirectory = Join-Path $outputRoot "runtime"
    $overrideDirectory = Join-Path $outputRoot "overrides"
    New-Item -ItemType Directory -Path $runtimeDirectory | Out-Null
    New-Item -ItemType Directory -Path $overrideDirectory | Out-Null

    $runtimeEntries = New-Object 'System.Collections.Generic.List[object]'
    foreach ($role in @("d3d12", "dxgi")) {
        $source = $runtimeSources[$role]
        $destination = Join-Path $runtimeDirectory ($role + ".dll")
        Copy-Item -LiteralPath $source.path -Destination $destination
        $runtimeEntries.Add([ordered]@{
            path = "runtime/$role.dll"
            sha256 = $source.sha256
            bytes = (Get-Item -LiteralPath $destination).Length
        })
    }

    $candidateOverrides = New-Object 'System.Collections.Generic.List[object]'
    $inventoryOverrides = New-Object 'System.Collections.Generic.List[object]'
    $index = 0
    foreach ($entry in $overrideSources) {
        $destination = Join-Path $overrideDirectory $entry.name
        Copy-Item -LiteralPath $entry.path -Destination $destination
        $relativePath = "overrides/$($entry.name)"
        $id = "override-$index-$([IO.Path]::GetFileNameWithoutExtension($entry.name))"
        $bytes = (Get-Item -LiteralPath $destination).Length
        $candidateOverrides.Add([ordered]@{
            id = $id
            path = $relativePath
            sha256 = $entry.sha256
        })
        $inventoryOverrides.Add([ordered]@{
            id = $id
            path = $relativePath
            sha256 = $entry.sha256
            bytes = $bytes
        })
        $index++
    }

    $candidate = [ordered]@{
        schemaVersion = 1
        packageId = [string]$manifest.testVersion
        runtime = @($runtimeEntries.ToArray())
        overrides = @($candidateOverrides.ToArray())
    }
    $candidatePath = Join-Path $outputRoot "candidate-package.json"
    Write-JsonFile -Path $candidatePath -Value $candidate
    $candidateHash = Get-Sha256 -Path $candidatePath

    $inventory = [ordered]@{
        schemaVersion = 1
        packageId = [string]$manifest.testVersion
        overrides = @($inventoryOverrides.ToArray())
    }
    $inventoryPath = Join-Path $outputRoot "override-inventory.json"
    Write-JsonFile -Path $inventoryPath -Value $inventory

    $report = [ordered]@{
        schemaVersion = 1
        tool = "hela-bisect-package-stager"
        toolVersion = "1.0.0"
        mode = "build"
        stagingDir = $outputRoot
        packageId = [string]$manifest.testVersion
        ok = $true
        lifecycle = "staged-only"
        installed = $false
        networkUsed = $false
        generatedAt = [DateTime]::UtcNow.ToString("o")
        manifestSha256 = $candidateHash
        runtime = @($runtimeEntries.ToArray())
        inventory = [ordered]@{
            path = "override-inventory.json"
            sha256 = Get-Sha256 -Path $inventoryPath
            entryCount = $inventoryOverrides.Count
        }
        issues = @()
        warnings = @()
    }
    Write-JsonFile -Path (Join-Path $outputRoot "package-report.json") -Value $report

    $gateResult = & $gateFile -PackagePath $outputRoot -RunManifestPath $manifestFile
    if ($null -eq $gateResult -or
        [string]$gateResult.package_id -cne [string]$manifest.testVersion -or
        [int]$gateResult.override_count -ne $overrideProperties.Count -or
        $gateResult.lifecycle -cne "staged-only" -or
        [bool]$gateResult.mutation_performed) {
        throw "Package gate returned an invalid staged-only attestation."
    }

    [ordered]@{
        ok = $true
        package_path = $outputRoot
        package_id = [string]$manifest.testVersion
        override_count = $overrideProperties.Count
        runtime_source = $runtimeRoot
        package_gate = $gateResult
    } | ConvertTo-Json -Depth 8
} catch {
    $failure = $_
    if ($createdOutput -and (Test-Path -LiteralPath $outputRoot -PathType Container)) {
        Remove-Item -LiteralPath $outputRoot -Recurse -Force
    }
    throw $failure
}
