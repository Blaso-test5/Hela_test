---
name: hela-run-timers
description: "Set Hela monitor, stall-guard, capture, and post-monitor timing from measured run behavior instead of fixed guesses."
---

# Hela run timers

Treat the monitor timeout, stall guard, and post-monitor hold as separate controls. None is a substitute for confirming the game's visual state.

## Defaults and calibration

- **Monitor timeout:** use at least 420 seconds for clean-scale packages until better same-GPU measurements exist. Thereafter use `max(420, last_successful_boot_to_target_seconds + 60)`. Increase the margin when the package, runtime, GPU, or startup conditions change. A timeout is a maximum wait, not evidence that the game reached the menu.
- **Stall guard:** never use a fixed 45-second force-kill threshold calibrated on a small package for a clean package with roughly 23k overrides. Prefer log-only monitoring. If a kill guard is explicitly needed, derive it from Present intervals observed in the current run and make it adaptive (for example, at least three times the largest observed gap, with an adequate safety margin). Do not enable force-kill before enough current-run intervals have been observed to calibrate it; missing observations are not proof of a hang.
- **Post-monitor hold:** stop shortly after a successful target readback, normally 0-5 seconds. Do not add a fixed 250-second hold. If the process exits before the target, record an early exit and inspect its exit code and logs; do not attribute it to a timer without evidence.
- **Capture target:** choose a Present observed for the intended menu state on the same GPU and launch profile. A remembered value such as 2500 is a starting point only, not a universal default. Confirm the capture is fresh and complete.

## Run behavior

1. Record wall-clock launch time, first Present, each observed Present/time pair, target capture time, and process exit time.
2. Keep the monitor timeout long enough to cover the measured boot-to-target interval plus margin. A monitor stopping early is a monitor configuration failure, not a game crash.
3. Let the stall guard observe rather than terminate by default. If Present pauses during shader/PSO compilation, keep waiting unless an independent failure signal is established.
4. Once the target BMP readback is complete, allow only a short shutdown grace period, then stop the game through the reviewed runner and verify no process remains.
5. Distinguish outcomes: target captured, target timed out, game exited early, confirmed hang, and capture failure. Preserve each attempt without an automatic rerun.

For harness-controlled v070 runs, `Invoke-HelaRun.ps1` starts `Watch-HelaStall.ps1` before launch. It calibrates a log-only observation threshold from at least three observed Present-progress intervals (three times the largest measured gap, with a 30-second floor), records stalls/resumes, and never terminates Hela. An uncalibrated guard is not evidence of a hang.

## Interpretation limits

- Reaching a Present count does not prove that the menu was reached.
- A black BMP proves the captured pixels are black under the BMP decoding path; it does not by itself prove the UI was absent, the game was at the menu, or which shader caused the result.
- Do not use monitor timeout, stall timeout, or post-monitor hold to infer causality from a visual result.
