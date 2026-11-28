# Hot-reload continuation handoff — 2026-11-28

## Scope and hardware

The machine used for the available build and Hela runs has an NVIDIA GeForce
GTX 1050 Ti. The GTX 950M is a separate replication target; no 950M hot-reload
run is claimed here.

This handoff covers only the proxy hot-reload changes, their satellite, and
the results needed to continue that work. Raw game logs, stdout, BMPs, shader
payloads, and staged run packages remain local and are intentionally not
published.

The source is on branch
`qwen/analysis-only-hela-black-menu-20261124`, commit `fc4ca0f`
(`Add experimental Hela shader hot reload`).

## Proxy and satellite files

The implementation and tests are in:

- `proxy-source/src/pipeline.cpp`: experimental hot-reload lookup and a
  maximum of four PSO checks per `ExecuteCommandLists` submission.
- `proxy-source/src/commands.cpp`, `core.h`, `types.h`, `util.cpp`: active
  pipeline tracking, dispatch/draw integration, and configuration support.
- `proxy-source/tools/LiveFrameMonitor/ProxyManager.ps1`: run-profile and
  package handling used to attest the runtime and overrides.
- `proxy-source/tools/ShaderHotReload/watch.mjs`: Node satellite that watches
  run-local DXIL dumps and stages eligible Shader-Lab translations.
- `proxy-source/tools/ShaderHotReload/watch.test.mjs`: isolated watcher test;
  it does not launch Hela.
- `proxy-source/tools/tests/Block-HelaEgressDefensive.Tests.ps1`: defensive
  egress test added alongside the proxy work.
- `proxy-source/tools/LiveFrameMonitor/README.md`: Proxy Manager and watcher
  operating instructions.

Shader-Lab is a separate checkout, not vendored into Hela. The satellite
imports its built `dist\hela-pipeline.js`.

## Builds and validation already performed

The proxy was rebuilt from this checkout with Visual Studio 2022, Release:

```powershell
cmake --build proxy-source\build\vs2022 --config Release
```

The build succeeded. The resulting local DLL hashes are:

| Output | SHA-256 |
| --- | --- |
| `d3d12.dll` | `c93ac189cfa4fc06ee80198b8d80cb9daef0bd530c7c2061928f835f75d12de0` |
| `dxgi.dll` | `821ccf8c2fce11cfc690a1ae42ae52d9765c283b42ad98b33a4408e75b29e51b` |

These are **not** the DLLs attested by the November 28 A/B runs below. Do not
describe those runs as validation of this freshly built pair or install the
pair over Hela's runtime without a separately requested run and backup.

Shader-Lab's TypeScript build succeeded from its separate checkout:

```powershell
Set-Location 'D:\Plugin_ChatGpt\GHIDRA MCP\Plugin Nuovi\sm6-to-sm5-mcp'
npm run build
```

Before the request to stop running tests, the watcher syntax check succeeded
and `node --test proxy-source\tools\ShaderHotReload\watch.test.mjs` passed 1/1.
No further tests were started afterward. The current proxy build was **not**
followed by CTest; the build command only compiled the targets. No new in-game
run was started.

## November 28 GTX 1050 Ti A/B evidence

Both runs used the same historical launch arguments:

```text
-graphicsadapter=0 -windowed -ResX=1280 -ResY=720 -stdout
-FullStdOutLogOutput -forcelogflush
```

Both also used the same historical profile: NVIDIA diagnostic mask enabled,
vendor ID `ffff`, diagnostic capabilities enabled, tiled-resource tier `3`,
shader model `6_7`, caller tracing off, render tracing on, shader dumping off,
750 ms hot-reload interval, and run-local `D3D12ON11_OVERRIDES`/`D3D12ON11_DUMP`
paths. The runtime DLL hashes in both package manifests were:

- `d3d12.dll`: `1f8b7abb1bc25521784f2a7db7f1267e2f1fd8a39ff55382ba96a6a9df4472b3`
- `dxgi.dll`: `4569c4b46589e88714e13555b38446a18299c040fe9500fd64a58789ab11475f`

| Run | Hot-reload | Override set | Result |
| --- | --- | --- | --- |
| `proxy-main-4450b7d-1050ti-stepA-off-empty-20261128-071258204` | Off | Empty | Present 1500 source and backbuffer were black; all 14,400 sampled pixels in each image were near-black. No executed draws; missing-VS draws were skipped. |
| `proxy-main-4450b7d-1050ti-stepB-on-five-overrides-20261128-071659159` | On, 750 ms | Five files | Present 1500 source and backbuffer were black; all 14,400 sampled pixels in each image were near-black. Some shaders logged `SHADER READY`; no `SHADER HOT_RELOAD_OK` was observed. A later heartbeat showed zero executed draws, over 1 million skipped VS draws, zero executed dispatches, and over 600,000 skipped CS dispatches. |

The launch-profile environment fingerprints were `b36455a203013bfbc0a16d096ce00943a53988d140a93b8a67a1fd7ffdf4bd1d`
for A and `72e1bc1371123954fa4b95aedb857fcfe039f2d668749961532991eecf16e6dc`
for B. They are historical fingerprints; any profile changes require a new
hash.

The five B overrides and their SHA-256 fingerprints were:

| File | SHA-256 |
| --- | --- |
| `25e657206d761172.cso` | `84e92d1475080ac8919f855a2eb6f06e8c0829dad0fe76c5e453b6d1101e99ad` |
| `38acdb88bb8801b9.cso` | `0724669de377f5bcd07ccb96f3b3172e955d1fa7c56c99e09c997601d12df9cc` |
| `74867736557b00e8.cso` | `fd8dbefb9aba6699fa8bfed527a6388ed65682b8e9ce28cd529f1f7112fc3e40` |
| `a7f30e5d1d5fc6fb.cso` | `5a993c0d07474aa541ab5436fcd7dadc6bda5a312a00a4c88b82f8aa81e83eb5` |
| `f79b80f0f2f58f68.cso` | `bf56dd5f681dd2fa8f483f5e1fa308dd432b39e78af032ace10634255fc15711` |

The package required runtime readiness for
`25e657206d761172.cso`, `74867736557b00e8.cso`,
`a7f30e5d1d5fc6fb.cso`, and `f79b80f0f2f58f68.cso`.
The shader payloads and staged packages are not included in this repository;
the fingerprints document the run inputs and are not substitutes for those
files.

These runs do **not** isolate the effect of hot-reload: A had no overrides,
while B had five, and B observed no successful hot-reload. The evidence shows
that the empty-override profile was black and that the five-override profile
was also black; it does not show that enabling hot-reload caused either
result. The earlier user-observed partial menu/cinematics view remains a
separate observation from these black readbacks.

The sanitized result summary is
[`hot-reload-ab-summary-20261128.md`](./hot-reload-ab-summary-20261128.md).
Both game processes are closed and the installed DLL/override restore was
verified after the runs.

## Continue with a discriminating test

For the next hot-reload stability comparison, keep the same runtime DLL pair,
same GPU-specific known-good override set, same launch arguments, same readback
settings, and same profile in both runs. Change only:

1. Control: `D3D12ON11_HOTRELOAD_ENABLED=0`.
2. Treatment: `D3D12ON11_HOTRELOAD_ENABLED=1` and
   `D3D12ON11_HOTRELOAD_INTERVAL_MS=750`.

Recompute the launch-profile SHA-256 after changing the manifest environment.
Use `ProxyManager.ps1 -Action Prepare` and then `-Action Run` with the correct
GPU-specific `-RunRoot` (`evidence\GTX_1050TI\runs` here; use
`evidence\GTX_950M\runs` on the 950M machine). Do not use the empty-override
run as the control for this comparison. It is a separate reproduction of the
no-override failure.

`ProxyManager.ps1` computes the launch-profile hash from environment entries
sorted by name, each encoded as `NAME=value`, joined with LF, with one trailing
LF, then SHA-256 over UTF-8 bytes. For a manifest already loaded as `$m`, the
equivalent PowerShell calculation is:

```powershell
$lines = foreach ($property in @($m.launchProfile.environment.PSObject.Properties | Sort-Object Name)) {
    "$($property.Name)=$([string]$property.Value)"
}
$canonical = (($lines -join "`n") + "`n")
$bytes = [Text.Encoding]::UTF8.GetBytes($canonical)
$sha = [Security.Cryptography.SHA256]::Create()
try {
    $m.launchProfile.sha256 = ([BitConverter]::ToString($sha.ComputeHash($bytes))).Replace("-", "").ToLowerInvariant()
} finally {
    $sha.Dispose()
}
```

To exercise the satellite, make a **separate** run profile with
`D3D12ON11_DUMP_SHADERS=1` and hot-reload enabled, then recalculate and attest
the profile hash. Start `ProxyManager.ps1 -Action Run`; after it creates the
run's `launch-profile` directory, start the watcher in a separate PowerShell
with:

```powershell
$run = "evidence\GTX_1050TI\runs\<date>\<run-id>\launch-profile"
$env:HELA_DUMP_DIR = Join-Path $run "dump"
$env:HELA_OVERRIDES_DIR = Join-Path $run "overrides"
$env:HELA_STAGING_ROOT = Join-Path (Split-Path -Parent $run) "shader-hot-reload-staging"
$env:HELA_SHADERLAB_MODULE = "D:\Plugin_ChatGpt\GHIDRA MCP\Plugin Nuovi\sm6-to-sm5-mcp\dist\hela-pipeline.js"
$env:HELA_PROXY_LOG = "D:\SteamLibrary\steamapps\common\Hela Demo\Hela\Binaries\Win64\d3d12on11.log"
node proxy-source\tools\ShaderHotReload\watch.mjs
```

The watcher must use the exact dump, override, staging, and live-log paths for
that run. Preserve its staging reports. A successful translation or `SHADER
READY` is not proof of a successful hot-reload; require an observed
`SHADER HOT_RELOAD_OK` and correlated readback evidence before claiming it
worked visually.

For a 950M replication, use that machine's own known-good runtime and override
package and its own evidence `RunRoot`. Do not copy the 1050 Ti DLLs or assume
the five 1050 Ti overrides are a valid 950M baseline. The 950M's existing
checkpoint is [`../GTX_950M/checkpoint-20261111.md`](../GTX_950M/checkpoint-20261111.md).
