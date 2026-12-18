# Performance

SweetMX must open and respond to every keystroke immediately while costing
nearly nothing idle in the menu bar. This guide explains the release benchmark
gate, metric budgets, and live profiling tools.

Animations are not measured; SwiftUI and display refresh rate govern them.

## Tools

| Command | What it does | When |
| --- | --- | --- |
| `make benchmark` | Runs the performance gate against `benchmarks/baseline.json`; fails on regression | Every push (`pre-push`), or manually |
| `make benchmark-baseline` | Records new limits from this Mac into `benchmarks/baseline.json` | Only after an intended change |
| `make profile-app` | Samples CPU, wakeups, memory, disk I/O, and disk footprint of running SweetMX | Checking daily-use cost |
| `make profile-trace` | Records an Instruments Time Profiler trace into `.build/profiles/` | Investigating slow paths |

## The Performance Gate

`make benchmark` builds the shipped `SweetMX` binary in release mode and runs
`SweetMXBenchmarks` with optimizations (`-c release -Xswiftc -enable-testing`
under `.build/benchmark`). Benchmarks measure deterministic isolated inputs
(600 fixture apps and 50 clips with five 64 KiB entries via `SandboxFileSystem`)
and never touch real apps, clipboard contents, or user history.

| Metric | Unit | What it measures |
| --- | --- | --- |
| `app_index_scan_ms` | ms | Full rescan of 600 app bundles on disk |
| `app_index_retained_kib` | KiB | Heap held by the index loaded from its cache |
| `app_search_typing_ms` | ms | Typing four queries (39 keystrokes): search and rows |
| `app_empty_query_rows_ms` | ms | Alphabetical rows with recents first, on panel show |
| `history_save_ms` | ms | Encode and write a full history |
| `history_load_ms` | ms | Read, decode, and restore a full history |
| `history_archive_kib` | KiB | Size of the history file on disk |
| `clip_search_typing_ms` | ms | Typing three queries (30 keystrokes): search and rows |
| `clip_search_cold_ms` | ms | First clipboard search, which folds every clip |
| `clip_search_retained_kib` | KiB | Heap held by the search cache after one search |
| `startup_services_ms` | ms | Index cache, history load, and first rows, as at launch |
| `idle_clipboard_polls_per_s` | 1/s | Clipboard checks per second with the panel hidden |
| `idle_cpu_ms_per_s` | ms/s | Process CPU per second while idle |
| `app_binary_kib` | KiB | Size of the release executable |
| `wm_reduce_layout_ms` | ms | Worst of 10 inputs with 100 windows: `reduce`, then `layout` |
| `wm_gesture_dispatch_ms` | ms | 4-finger swipe / 5-finger pinch: recognize, bind lookup, queue dispatch |
| `wm_tile_3_windows_ms` | ms | Command to last real frame, 3 windows (`make benchmark-windows`) |
| `wm_tile_10_windows_ms` | ms | Command to last real frame, 10 windows (`make benchmark-windows`) |
| `wm_workspace_switch_10_windows_ms` | ms | Workspace switch hiding 10 and showing 10 real windows (`make benchmark-windows`) |

Each time metric uses the median of 15 runs after 3 warm-up passes (7 and 1 for
`app_index_scan_ms` and `startup_services_ms`) to ignore scheduler spikes.

### How Limits Are Set

| Kind | Limit | Why |
| --- | --- | --- |
| Time | `max(1.5 × baseline, baseline + 0.25 ms)` | Desktop wall time varies with background load |
| Memory | `max(1.25 × baseline, baseline + 128 KiB)` | Heap readings shift slightly with allocator rounding |
| Size | `max(1.10 × baseline, baseline + 16 KiB)` | Sizes move only with code or toolchain updates |
| Rate | Fixed ceilings: `2.2` polls/s, `1.0` ms/s idle CPU | Enforces 2 polls/s and 0.1% core idle budgets |

Fixed design budgets override relative noise formulas for six metrics:

- `app_index_scan_ms`: `200 ms`
- `wm_reduce_layout_ms`: `1 ms` (worst of 10 model inputs, no real windows)
- `wm_gesture_dispatch_ms`: `50 ms` (finger-lift-to-command dispatch budget)
- `wm_tile_3_windows_ms` (`35.57 ms`), `wm_tile_10_windows_ms` (`71.9 ms`),
  `wm_workspace_switch_10_windows_ms` (`123.8 ms`): `5.19 ms × moved + 20 ms`
  (`20` moved windows for the 10-per-side switch)

The three live window metrics move real `wm-windows` helpers and require an
unlocked screen and Accessibility permission for the terminal, so `make benchmark`
and `pre-push` skip them without failing. Run `make benchmark-windows` before
pushing changes that touch window movement (missing window access fails).
Record live limits with:

```bash
make benchmark-baseline METRICS=wm_tile_3_windows_ms,wm_tile_10_windows_ms,wm_workspace_switch_10_windows_ms WINDOWS=1
```

`benchmarks/baseline.json` also records the host model and core count; compare
hosts first if a gate fails on a different Mac.

### When the Gate Fails

1. Inspect the failed `REGRESSION` row in the gate table.
2. Confirm against the previous commit with `make benchmark`, and profile with
   `make profile-trace` or Instruments if needed.
3. Fix the regression in code; never raise a limit just to pass.

### Recording a New Baseline

Re-record only when a change intentionally improves or shifts a metric:

```bash
make benchmark-baseline
git diff benchmarks/baseline.json
```

Pass `METRICS=name,name` to update only selected metrics. Commit the baseline
change together with the code change and explain why in the commit body. Adding
or removing a metric must update both the benchmark suite and
`benchmarks/baseline.json` in the same commit; missing baseline coverage fails.

## Profiling the Real App

`make profile-app` samples running SweetMX for 10 seconds (override via
`PROFILE_SECONDS=30`) via kernel counters (`scripts/profile-app.swift`,
read-only):

```text
cpu               0.32 ms/s (0.032% of one core)
wakeups           2.00 /s (idle and interrupt)
threads           4
memory footprint  37.2 MiB (peak 57.0 MiB since launch)
disk read         0.0 KiB in window
disk written      0.0 KiB in window
data on disk      1276.0 KiB
app bundle        4.9 MiB
```

Idle expectations: `< 1 ms/s` CPU, `2` wakeups/s from clipboard polling, and
zero disk reads or writes.

`make profile-trace` attaches Instruments Time Profiler for 30 seconds
(`TRACE_SECONDS=10` to override) and writes `.build/profiles/<name>.trace`. The
**Points of Interest** track displays `PerformanceSignposts` from
[AppTelemetry.swift](../Sources/SweetMX/App/AppTelemetry.swift) (`Startup`,
`App scan`, `App search`, `Clip search`, `History load`, `History save`—names
only, never queries or clip text).

## Adding a Benchmark

1. Add the measurement to
   [LauncherBenchmarks.swift](../Tests/SweetMXBenchmarks/LauncherBenchmarks.swift)
   or
   [WindowManagerBenchmarks.swift](../Tests/SweetMXBenchmarks/WindowManagerBenchmarks.swift)
   and wire it into
   [PerformanceGateTests.swift](../Tests/SweetMXBenchmarks/PerformanceGateTests.swift)
   using `BenchmarkFixtures` and `SandboxFileSystem`.
2. Run `make benchmark-baseline METRICS=<new_metric_name>` and review the diff.
3. Add the metric to the table above and commit the benchmark, baseline, and
   doc together.
