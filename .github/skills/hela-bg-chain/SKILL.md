---
name: hela-bg-chain
description: "Trace Hela black-background rendering backward through compute inputs, UAV writers, copies, pixel-shader bindings, and the backbuffer using same-run evidence."
---

# Hela black-background chain

Use this workflow for read-only attribution before authorizing a new runtime test. A logged draw, dispatch, copy, or binding establishes proxy-observed activity, not GPU completion or visual contribution.

## Working chain and candidates

The current candidate path is:

```text
backbuffer
  <- CopyResource <- render targets observed as ...C1B8 / ...D178 / ...E3B8
  <- baseline PS draws (VS 20e0... with PS 44b0... or d776...)
  <- t0 sampled by the baseline PS
  <- CopyTextureRegion <- source resources observed as 01EA134B8 / 01EA13738
  <- UAV writes <- candidate CS 924bb98a8137a06b / bc499d352809fe73
  <- inputs to those CS: unresolved; trace backward from here
```

Treat the entire chain, including the CS-to-source edge, and all hash/resource labels above as hypotheses to re-verify from an integrity-checked run. They were derived from v067-era evidence whose log provenance is uncertain. They are not established facts or proof that a shader caused the black background. Pointer values and logical IDs are run-local. Use resource descriptors/semantic signatures and same-run edges; do not align pointers or ordinal IDs across runs.

## Read-only tracing procedure

1. Select the exact GPU, run version, manifest, package inventory, runtime hashes, and a fresh run log. For harness-controlled runs, inspect `run-attestation.json` first: G0-G9 and restoration must be recorded, G9 must match the installed module fingerprints, and the archived log must be a verified copy with no hard links. A blocked/invalid attestation is not attribution evidence. Confirm that the log was not reused, hard-linked to prior evidence, appended from another process, or truncated.
2. Verify the effective staged override set against the manifest and gate. Resolve any contradiction between a shader marked removed and a runtime `[SHADER_READY]` or executed dispatch for that hash before interpreting the run.
3. For each candidate CS dispatch in the bounded Present interval, identify its matching binding snapshot using the source's event/logging semantics. Do not pair neighboring event numbers by assumption. If the attribution depends on `ExecuteIndirect`, require a same-run nonzero event ID in the attested trace; static marker strings alone establish only compiled instrumentation.
4. Extract SRVs by shader register and register space, including root parameter/range mapping, descriptor-table base, resource12, backing11/view resource, HRESULT, and `fail_id`. Verify descriptor indexing as `baseReg + n` only where the actual root-signature range supports that mapping.
5. From each valid input resource, find earlier writes in the same run: UAV bindings plus dispatches, RTV bindings plus draws, and copy edges. Record resource identity and order. A bound resource is not proof it was read; a writer call is not proof that it produced correct pixels.
6. Recurse one level at a time until the path reaches a clean-only writer, a missing pass, an unresolved edge, or the earliest observable source. Compare clean versus altered runs by semantic resource signatures and graph edges, not cross-run addresses.
7. Label the first clean-only writer or missing pass as a candidate only after validating the exact package delta, log freshness, stage, and same-run resource path. Do not launch another run until this read-only chain yields a discriminating, bounded test.

## Established limits and historical evidence

- A failed SRV mapping (`fail_id=1`) means the binding did not resolve successfully; do not call it a consumed input or declare it irrelevant without checking the shader's actual reads and the exact binding path.
- `DATAFLOW_DISPATCH outcome=executed` and `DATAFLOW_DRAW outcome=executed` mean the proxy issued the call. They do not prove the GPU completed it or that it contributed pixels.
- v067 is `clean - bgpair` (`4e13becb9574db72.cso` and `f4facd643878c97d.cso`), not `clean - {924bb98a8137a06b, bc499d352809fe73}`. The latter pair was present in v067 as expected; `4e1341dc1741a0f0.cso` was present too, so identify exclusions by full hash rather than a short prefix. The v067 report records `incomplete-crash`, `menu_visible=true`, `menu_text_visible=true`, and `background=black`; it also says the monitor used the wrong log path and the game-root log was hard-linked to v064 evidence. The archived v067 log is a separate file but has the same SHA-256 as the changed v064 log, so v064/v067 log provenance must be treated as uncertain until the append/link history is reconciled. Do not use either log as independent evidence for a cross-run causal claim.
- v070 reached Present 2500 and wrote full-frame source/backbuffer BMPs with 0 non-black pixels. That proves a black capture at that point, not that the menu was reached or that excluding the pair caused the result. Preserve the clean package as the working baseline; the causal role of the pair remains unproven until valid, menu-correlated evidence is available.
- Historical summaries mentioning clean, v050, seven writers, or the two-CS pair must be rechecked against their immutable manifests, actual staged file inventories, same-run logs, and pixel captures before they are treated as causal facts.
