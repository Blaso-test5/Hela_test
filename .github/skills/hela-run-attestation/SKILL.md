---
name: hela-run-attestation
description: "Build and validate Hela diagnostic runs through the fail-closed G0-G9 runner and immutable evidence."
---

# Hela run attestation

Use this workflow for diagnostic Hela runs that need a source/runtime/package identity and reversible installation. Do not start Hela as part of planning, source inspection, build, or self-test.

## Entry point and authorization

- The only harness-controlled launch command is `tools\LiveFrameMonitor\Invoke-HelaRun.ps1 -Lock <run-lock.json> -AuthorizeLaunch`.
- Create a lock offline with `tools\LiveFrameMonitor\New-HelaRunLock.ps1`. It derives source/BUILD_ID, manifest/set hashes, runtime SHA pins, inventory cache, pre-state and evidence paths without modifying the package or launching Hela. Add `-Authorize` only after explicit authorization for the exact lock.
- The runner always executes `-SelfTest` first. A failed negative fixture or positive fixture blocks the run. `-SelfTest` never launches Hela or writes the runtime ledger.
- Require explicit user authorization for the exact run lock. Never bypass a failed gate or substitute `Start-HelaLiveMonitor.ps1` directly.
- Keep the v070 source tree and its single `build-v070` directory isolated from the original proxy source. Do not create another build directory or copy the build DLL into an unpinned location.

## Identity and gates

The lock pins the source root/hash, CMake cache/build output, full DLL hashes, manifest/set hash, inventory cache, launch-profile hash/environment, junction target, run target/timers, denylist, pre-state, and evidence paths. Launch arguments are forwarded from the hashed run manifest profile. The runner reports distinct exit codes for G0-G9.

1. **G0:** parse all required lock fields; refuse reused evidence, pre-state backup, or run-attestation paths.
2. **G1-G3:** require the exact v070 source and `build-v070` cache, build `d3d12` when needed, and require the DLL timestamp to be newer than every source file.
3. **G4-G5:** scan ASCII and UTF-16LE for all six active instrumentation markers; verify source-level COM ownership, missing-wrapper copy rows, resource descriptors, and indirect event initialization; match the generated source `BUILD_ID` in the DLL.
4. **G6:** pin runtime hashes and fail closed on denylisted hashes. Quarantine rejected DLLs under names containing their full SHA-256.
5. **G7:** verify the run manifest, inventory cache, package, and exact installed filename/count set. Compute `set_hash` only from ordinal-sorted manifest `name:sha256` lines. Cache entries contain `name`, `sha256`, `bytes`, and `last_write_utc`; rehash a file only when size or timestamp differs.
6. **G8:** require no Hela process, reconcile pre-state/log hardlinks, install only the locked junction and DLLs, and start fresh TCP and adaptive log-only stall observers before launch.
7. **G9:** require a fresh target report, both full-frame BMPs, a fresh non-hardlinked log, `[BUILD_ID]`, and module fingerprints matching installed DLLs. Record observed nonzero `ExecuteIndirect` event IDs; if the lock requires one and none appears, mark the run invalid.

Every launch attempt must archive the game log by copy and verify its SHA/no-hardlink state. Restore DLLs, junctions, and the previous game log to their exact pre-state and verify hashes/targets. Append a `runtime-test-result` only from the completed `run-attestation.json`; retain invalid outcomes as invalid, never as valid test evidence.

## Verdict limits

`FILE CORRETTI: sì` means the pinned source/build/runtime/package identities passed their gates. It does not establish menu visibility. Report `MENU: sì` only when menu readiness is independently validated; a nonzero BMP pixel count alone is not sufficient. Record source and backbuffer non-black counts separately.
