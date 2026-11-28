# Hot-reload A/B test summary — 2026-11-28

## Context

These runs followed the earlier, user-confirmed partial view of the menu and
cinematics. Neither run reproduced visible rendering; both produced a black
Present readback. The report records measurements and does not include raw
launch stdout, proxy logs, or captured images.

Both runs used the GTX 1050 Ti, the historical launch arguments
(`-graphicsadapter=0 -windowed -ResX=1280 -ResY=720 -stdout
-FullStdOutLogOutput -forcelogflush`), shader dumping disabled, readback enabled,
and a Present 1500 target.

## Results

| Run | Hot-reload | Overrides | Present 1500 readback | Render evidence |
| --- | --- | ---: | --- | --- |
| `proxy-main-4450b7d-1050ti-stepA-off-empty-20261128-071258204` | Off | 0 | Source and backbuffer black; all 14,400 sampled pixels in each image were near-black | Zero executed draws; missing-VS draws were skipped. |
| `proxy-main-4450b7d-1050ti-stepB-on-five-overrides-20261128-071659159` | On, 750 ms | 5 | Source and backbuffer black; all 14,400 sampled pixels in each image were near-black | Some packaged shaders logged `SHADER READY`, but no `SHADER HOT_RELOAD_OK` was observed. A later heartbeat reported zero executed draws, over 1 million skipped VS draws, zero executed dispatches, and over 600,000 skipped CS dispatches. |

## Interpretation and limitations

- Run A shows that an empty override directory is sufficient to reproduce the
  black screen with hot-reload disabled.
- Run B also remained black with the five restored overrides. Those overrides
  did not cover all missing shaders, and no successful hot-reload was observed.
  Therefore B does not establish whether a successful shader replacement is
  stable, nor does it isolate hot-reload as the cause of the black screen.
- The earlier partial menu/cinematics view and these later black readbacks are
  separate observations; this A/B result does not explain why the visual output
  changed.
- The per-submission hot-reload check budget is a separate source change and
  these runs do not establish its visual correctness.

## Run and restore status

- A reached Present 1500 and the monitor verified the runtime identity and
  readbacks. Automatic cleanup initially failed because Hela did not exit;
  after it closed, the saved restore point was applied and verified manually.
  The original DLL fingerprints and all five installed override files matched
  the restore snapshot.
- B reached Present 1500 and both readback files were captured. The monitor
  failed to produce its JSON report before cleanup, so Proxy Manager marked the
  run failed; it did restore the original DLL fingerprints and all five
  installed overrides.
- Both Hela processes are closed. The result is a failed visual test, not a
  successful hot-reload validation.
