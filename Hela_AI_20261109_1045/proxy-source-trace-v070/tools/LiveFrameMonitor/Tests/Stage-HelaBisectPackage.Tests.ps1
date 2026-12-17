#Requires -Version 5.1
Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

$StageScript = [IO.Path]::GetFullPath([IO.Path]::Combine($PSScriptRoot, '..', 'Stage-HelaBisectPackage.ps1'))
$TempRoot = [IO.Path]::Combine([IO.Path]::GetTempPath(), 'hela-bisect-stage-tests-' + [Guid]::NewGuid().ToString('N'))
$Utf8 = New-Object System.Text.UTF8Encoding($false)
[void][IO.Directory]::CreateDirectory($TempRoot)
$script:Assertions = 0

function Assert-True {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw "Assertion failed: $Message" }
    $script:Assertions++
}

function Get-Hash {
    param([string]$Path)
    return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant()
}

function Write-Json {
    param([string]$Path, $Value)
    [IO.File]::WriteAllText($Path, (ConvertTo-Json -InputObject $Value -Depth 8), $Utf8)
}

try {
    $runtimeSource = Join-Path $TempRoot 'runtime-source'
    $overrideSource = Join-Path $TempRoot 'override-source'
    [void][IO.Directory]::CreateDirectory($runtimeSource)
    [void][IO.Directory]::CreateDirectory($overrideSource)

    $d3d12Source = Join-Path $runtimeSource 'd3d12.dll'
    $dxgiSource = Join-Path $runtimeSource 'dxgi.dll'
    $selectedSource = Join-Path $overrideSource '0123456789abcdef.cso'
    $unselectedSource = Join-Path $overrideSource 'fedcba9876543210.cso'
    [IO.File]::WriteAllBytes($d3d12Source, [Text.Encoding]::ASCII.GetBytes('fixture-d3d12'))
    [IO.File]::WriteAllBytes($dxgiSource, [Text.Encoding]::ASCII.GetBytes('fixture-dxgi'))
    [IO.File]::WriteAllBytes($selectedSource, [Text.Encoding]::ASCII.GetBytes('selected-override'))
    [IO.File]::WriteAllBytes($unselectedSource, [Text.Encoding]::ASCII.GetBytes('unselected-override'))

    $manifestPath = Join-Path $TempRoot 'run-manifest.json'
    $manifest = [ordered]@{
        schema = 'hela-run-manifest/v1'
        runtimeAttestation = 'module-and-shader-sha256'
        testVersion = 'bisect-step-001'
        runtime = [ordered]@{
            d3d12 = Get-Hash $d3d12Source
            dxgi = Get-Hash $dxgiSource
        }
        overrides = [ordered]@{
            '0123456789abcdef.cso' = Get-Hash $selectedSource
        }
        requiredOverrides = @('0123456789abcdef.cso')
    }
    Write-Json $manifestPath $manifest

    $packagePath = Join-Path $TempRoot 'package'
    $stageOutput = & $StageScript `
        -ManifestPath $manifestPath `
        -OverrideSource $overrideSource `
        -RuntimeSource $runtimeSource `
        -OutputPath $packagePath
    $stageResult = ($stageOutput -join "`n") | ConvertFrom-Json

    Assert-True ($stageResult.ok -eq $true) 'stager reports success'
    Assert-True ($stageResult.package_id -eq 'bisect-step-001') 'package id follows the manifest testVersion'
    Assert-True ($stageResult.override_count -eq 1) 'package contains only the manifest override'
    Assert-True (Test-Path -LiteralPath (Join-Path $packagePath 'overrides\0123456789abcdef.cso') -PathType Leaf) 'selected override was copied'
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $packagePath 'overrides\fedcba9876543210.cso'))) 'unselected override was not copied'
    Assert-True ((Get-Hash (Join-Path $packagePath 'runtime\d3d12.dll')) -eq $manifest.runtime.d3d12) 'd3d12 runtime matches manifest'
    Assert-True ((Get-Hash (Join-Path $packagePath 'runtime\dxgi.dll')) -eq $manifest.runtime.dxgi) 'dxgi runtime matches manifest'

    $overwriteRejected = $false
    try {
        $null = & $StageScript `
            -ManifestPath $manifestPath `
            -OverrideSource $overrideSource `
            -RuntimeSource $runtimeSource `
            -OutputPath $packagePath
    } catch {
        $overwriteRejected = $_.Exception.Message -like '*Refusing to overwrite existing package path*'
    }
    Assert-True $overwriteRejected 'existing output package is never overwritten'

    $badManifestPath = Join-Path $TempRoot 'bad-run-manifest.json'
    $badManifest = [ordered]@{
        schema = $manifest.schema
        runtimeAttestation = $manifest.runtimeAttestation
        testVersion = 'bisect-step-bad-hash'
        runtime = $manifest.runtime
        overrides = [ordered]@{
            '0123456789abcdef.cso' = ('0' * 64)
        }
        requiredOverrides = @('0123456789abcdef.cso')
    }
    Write-Json $badManifestPath $badManifest
    $badOutputPath = Join-Path $TempRoot 'bad-package'
    $badHashRejected = $false
    try {
        $null = & $StageScript `
            -ManifestPath $badManifestPath `
            -OverrideSource $overrideSource `
            -RuntimeSource $runtimeSource `
            -OutputPath $badOutputPath
    } catch {
        $badHashRejected = $_.Exception.Message -like '*hash differs from candidate-package*'
    }
    Assert-True $badHashRejected 'package gate rejects override bytes that do not match the manifest'
    Assert-True (-not (Test-Path -LiteralPath $badOutputPath)) 'failed staging output is cleaned up'

    Write-Output "PASS: $script:Assertions assertions for exact subset, runtime hashes, overwrite refusal, and gate failure."
} finally {
    if (Test-Path -LiteralPath $TempRoot -PathType Container) {
        Remove-Item -LiteralPath $TempRoot -Recurse -Force
    }
}
