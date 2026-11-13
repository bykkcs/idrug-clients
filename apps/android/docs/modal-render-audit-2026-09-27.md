# Profile modal rendering audit — 2026-09-27

Observed on signed iDrug 113 (`2.0.85-alpha.16`) using Pixel 9 Pro XL. Redmi Note 5 was connected but inactive during this pass.

## Reproduction and evidence

- Profile → Devices: opening the sheet visibly changes its position; closing with the header × has no exit animation.
- Support → scroll the topics/archive list → open a resolved ticket: the content jumps and appears to redraw abruptly.
- Pixel `dumpsys gfxinfo pw.idrug.connections` after the pass: 5769 rendered frames, 67 janky frames (1.16%), 99th percentile 23 ms. These aggregate values do not prove the specific transitions were smooth; position jumps are distinct from slow frames.
- Raw ADB logs and per-device `gfxinfo` snapshots: `/tmp/idrug-modal-render-Ksh97e/`. Logs were stopped when the Pixel left iDrug; they may contain unrelated system data and must not be committed or shared unredacted.

## Code-level causes to verify after a patch

- `ProfileSheetScaffold` passes the caller's `onDismiss` directly to both `ModalBottomSheet.onDismissRequest` and the × button. The caller immediately removes the sheet from composition, so the × cannot run `SheetState.hide()` first.
- Devices uses a content-sized sheet while its content can change after loading or refresh. The sheet top therefore moves when its measured height changes.
- `SupportConversationBody` replaces the topics `LazyColumn` with a ticket `LazyColumn` and creates list state only inside each branch. The topics scroll position is lost when a ticket opens.
- On opening a resolved ticket, the code calls `scrollToItem(messages.size)`, placing the view at the resolved notice instead of at the start; this is an explicit instant jump, not a GPU stall.

## Verification target

Repeat the same interactions on Pixel and Redmi with the same release-like build. Compare `gfxinfo` after resetting counters and inspect the actual screen positions and close animation. Do not claim a CPU or battery improvement from the layout fix alone.

## Follow-up: signed 114, user-guided reproduction

- Pixel 9 Pro XL, signed `114` (`2.0.85-alpha.17`). Full user-guided screen recording: `/tmp/idrug-user-demo-114.mp4`; frame summary: `/tmp/idrug-gfx-user-demo-114.txt`. These files are local diagnostics and may expose account information; do not commit or share them unredacted.
- Correction after the user guided a second capture: the main regression is **while dragging the sheet downward with a finger**, before release. The prior interpretation that tapping × was the main trigger was wrong. Do not classify this as only a load-time or close-button issue.
- Close-frame contact sheets: `/tmp/idrug-family-close-114.png`, `/tmp/idrug-devices-close-114.png`. The frames confirm discontinuous-looking sheet/content movement during exit; a recording alone cannot count Compose recompositions or identify which state write caused them.
- Aggregate Pixel `gfxinfo`: 3094 frames, 23 deadline-missed frames (0.74%), 99th percentile 18 ms. This does not rule out bad exit motion; collect transition-specific tracing before claiming CPU/GPU causality.
- Support still inserts `LinearProgressIndicator` as the first `LazyColumn` item when `state.loading` is true (`SupportSheet.kt`); the temporary row visibly breaks the top padding and shifts the archive content.
- Do not ship 114 as a modal-animation fix. The × exit path is a separate concern; the next experiment must trace the gesture, sheet offset, and nested-scroll consumption during a finger drag, then retest on Pixel and Redmi.

## Second capture: downward finger drag on signed 114

- Pixel 9 Pro XL. Screen recording: `/tmp/idrug-drag-user-114.mp4`; app-PID logcat: `/tmp/idrug-drag-114.log`; frame summary: `/tmp/idrug-drag-gfxinfo-114.txt`. These diagnostics contain private account information; keep them local.
- At approximately 3–8 seconds of the recording, the family sheet's top edge and its content visibly change position in uneven increments during the drag; the issue is not limited to tapping × or to a post-release dismissal animation. The recording does not include a touch trace, so it cannot prove the exact finger trajectory or count recompositions.
- The app-PID logcat has no Compose recompose/measure counters or actionable exception for this gesture. Aggregate `gfxinfo`: 2475 frames, 13 missed deadlines (0.53%), p50 5 ms, p90 8 ms, p95 9 ms, p99 17 ms. Smooth frame deadlines do not rule out geometry or gesture-consumption jitter.
- Shared `ProfileSheetScaffold` fixes the content Column to 88% of `screenHeightDp` for family/devices; family nests a `LazyColumn`, devices nests a `verticalScroll` Column inside `ModalBottomSheet`. This makes sheet drag and inner scrolling the first interaction to inspect, but it is a hypothesis, not yet a confirmed root cause. Measure sheet offset and nested-scroll deltas in a diagnostic build before changing behavior.
