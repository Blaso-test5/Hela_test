---
name: hela-fast-run
description: "Prepare and run fast, auditable Hela shader tests using a persistent clean package, filesystem links, bounded diagnostics, and minimal captures."
---

# Hela fast-run workflow

Use this workflow to reduce package and launch overhead without weakening run identity, evidence integrity, or restoration.

## Package and runtime

1. Keep one verified clean package per GPU as the persistent baseline. Treat every test as a recorded delta from that baseline; do not silently create a new baseline.
2. Prefer a run-specific junction or hard links for immutable package files over copying the full package into the game directory. Do not modify hard-linked files in place: a mutation also changes every hard link to that file.
3. Keep an `override-inventory.json` tied to the exact baseline manifest and file set. Hash the baseline when it is first established. For later deltas, hash every changed file and verify the unchanged inventory/cache identity; invalidate the cache and rehash if package identity, file set, size, timestamp, or other trusted immutability condition changes. Do not present spot checks alone as proof that an untrusted package is intact.
4. Verify the exact staged override count and hashes, the runtime DLL hashes, the GPU-specific output directory, and the junction targets before launch. The package gate must report whether it mutated anything.
5. Use the original pinned runtime for validation or shipping. A diagnostic runtime such as v070 is allowed only when its exact hash is explicitly pinned in the run manifest and the loaded module fingerprint is verified. Never pair a diagnostic DLL with the original runtime pin.

## Diagnostic trace runtime gate

Before any bounded dataflow run, verify the exact source copy and built DLL contain both instrumentation generations:

- Gen-1: `DATAFLOW_BINDING`, `DATAFLOW_DISPATCH`, `event=`, `BeginDataflowEvent`, and `DataflowPresentWindow`.
- Gen-2: `RESOURCE_CREATE`, `src_id=`, and `TARGET_SRV_BACKING`.
- The DLL must support the requested inclusive `D3D12ON11_DATAFLOW_PRESENT_MIN/MAX` window, and the source must be the source used by the build.

An absent marker or source symbol blocks packaging and launch. Reapply instrumentation after recreating a source copy, rebuild, and re-attest the resulting DLL hash. A Gen-1-only DLL is not a substitute when the test requires the bounded window and same-run resource IDs; in particular, the v067 DLL lacks bounded-window support.

For copied CMake projects, verify the active CMake project and the selected cache's `CMAKE_HOME_DIRECTORY` before building. The cache must point to the intended source copy, and build outputs must stay in that copy's build directory. Quarantine any DLL produced from a different source tree; never use its successful build status as validation of the intended source.

Before treating the trace as attribution-ready, verify the instrumentation behavior in source and rebuilt binary:

- `GetResource` results are owned by `Ptr`/equivalent RAII through logging so each acquired COM reference is released.
- Copy wrappers emit `[DATAFLOW_COPY]` even when a wrapper is missing; missing IDs are explicit `src_id=null` / `dst_id=null` with an `id_missing` marker and a reasoned outcome, not a silent omission.
- `RESOURCE_CREATE` records the semantic resource signature (dimension, extent, array/depth, mips, format, samples, layout, flags, heap type/flags, and tiled state). D3D12 has no `Usage` member in `D3D12_RESOURCE_DESC`; retain the effective heap type/flags rather than inventing one.
- `BeginDataflowEvent` covers direct draw/dispatch and `ExecuteIndirect` paths. Static source/binary checks prove instrumentation is present, not that a path ran; require a same-run nonzero event ID for any indirect path used in attribution.

If any source-level behavior is missing, fix and rebuild before launch. A runtime path not observed in the bounded run remains unverified; do not infer coverage from the marker strings alone.

## Blocking pre-flight integrity gates

Reconcile the effective installed state for every run; never assume the previous delta or restore left it clean.

A. Compare the effective installed override set to the manifest by exact filename and SHA-256. Remove extras and restore missing files only through the reviewed, reversible delta/restore procedure. Re-read and verify the full set after reconciliation.
B. Give every run a fresh log path. Confirm it is not a hard link/shared file with another run (for example, inspect `LinkType` and `fsutil hardlink list`). Archive logs by copy, then hash the archived copy. An unexpected identical log hash across runs is also a provenance warning.
C. Compare the SHA-256 of the runtime DLL actually installed/loaded with the runtime hash pinned in the run manifest and the runtime module attestation.
D. Reconcile package, manifest, and effective installed state: counts, filenames, hashes, and package identity must agree exactly.

If any A-D gate fails, stop before launch where possible; otherwise mark the attempt `provenance-uncertain` / unclassifiable and suspend causal interpretation. Do not repair evidence by overwriting or deleting prior run records.

## Single-entry Hela runner

Use `tools\LiveFrameMonitor\Invoke-HelaRun.ps1 -Lock <run-lock.json> -AuthorizeLaunch` as the only run entry point. Never launch `Start-HelaLiveMonitor.ps1` or Hela directly for a harness-controlled test.

Before any installation or launch, the runner executes its self-test. A failed negative fixture or positive fixture blocks the run. The runner then fails closed through G0-G9: lock fields and unique evidence paths; CMake source/cache identity; build and freshness; all six ASCII/UTF-16LE markers plus source-functional checks; source-derived `BUILD_ID`; denylist and SHA pins; manifest/cache/package/runtime set; pre-state and log provenance; fresh TCP watcher plus adaptive log-only stall observer; and post-run log fingerprints/readbacks.

The inventory cache is pinned by SHA-256 and contains one entry per manifest override with `name`, `sha256`, `bytes`, and `last_write_utc`, plus `manifest_sha256` and the manifest-derived `set_hash`. The runner and launcher compare exact names/count and metadata; they rehash an override only when size or timestamp differs from the trusted cache. The set hash is SHA-256 of ordinal-sorted `name:sha256` lines from the manifest, not a 23k-file content scan.

The runner installs only the locked junction and DLL hashes, archives evidence by copy, verifies the G9 log against the installed module hashes, restores and verifies pre-state, then appends the result from `run-attestation.json`. G9 failures are invalid results, not valid tests. The printed menu verdict remains unvalidated unless separate same-run visual evidence establishes menu readiness; non-black pixel counts alone are insufficient.

Do not invoke the runner until the self-test passes and the user explicitly authorizes that exact run. `-SelfTest` never launches Hela or writes the runtime ledger.

## Evidence discipline

- Minimum visual evidence is fresh full-frame source and backbuffer BMPs at the target, plus the run-specific TCP metadata watcher. Do not take desktop screenshots by default.
- A BMP is pixel evidence, not proof that the game reached the intended menu. Record menu readiness separately when the run depends on it. A fully black BMP does not establish whether UI was reached.
- Keep dataflow tracing off by default. When needed, enable it for one explicit inclusive Present window and record the exact bounds.
- Capture and verify the module fingerprint, run manifest hash, override inventory identity, log freshness, BMP hashes, process exit, and restoration state.
- Do not compare resource pointers or constructor-order logical IDs across runs. Correlate cross-run resources by semantic signatures and observed copy/binding relationships.
- Reserve the next unique GPU-specific run version before launch. Retain failed, incomplete, negative, and invalid runs in the ledger; analysis-only work is not a runtime test.
