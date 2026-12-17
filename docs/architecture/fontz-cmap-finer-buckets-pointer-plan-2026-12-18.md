# Fontz cmap: finer lookup buckets and pointer Plan receiver

Date: 2026-12-18. Zig 0.16.0, macOS aarch64, ReleaseFast.

## Scope

- `src/metadata/cmap_plan.zig`:
  - Narrowed ordered-plan codepoint buckets from 4096 to 512 codepoints:
    `bucket_width = 1 << 9`, `bucket_count = 2176` (covers all Unicode
    scalars up to `0x10FFFF`). This reduces the group range searched per
    query and cuts synthetic format12/13 probe group visits from 12 to 9.
  - Changed `Plan.covers` receiver from `self: Plan` to `self: *const Plan`
    so the 8.7 KiB plan is not passed/copied by value per lookup.
- Memory tradeoff: `Entry` size grows from 1152 to 8768 bytes (the
  `bucket_first` table grows from 1088 to 8704 bytes). The coverage cache caps
  entries at 64, so the worst-case extra plan storage is ~0.5 MiB, while the
  retained cmap table budget remains unchanged. A 256-codepoint bucket variant
  was also measured (entry 17472 bytes, ~148-151 ns/query) and rejected as no
  faster than 512-codepoint buckets.

## A/B method

`src/cmap_bench.zig` was compiled at baseline commit `fdf411c` and at the
optimized working tree. Both binaries were run in 5 alternating rounds with
`--repetitions=64` (1,048,576 warm queries per format) on the same machine.

```sh
TRAE_ZIG_GUARD_DISABLED=1 zig build bench-cmap -Doptimize=ReleaseFast
# baseline binary: /tmp/fontz-cmap-base
# optimized binary: /tmp/fontz-cmap-new
for i in 1 2 3 4 5; do
  /tmp/fontz-cmap-base --repetitions=64
  /tmp/fontz-cmap-new --repetitions=64
done
```

## Results (warm ns per query)

| Format | Base median / min | Opt median / min | Median speedup | Min speedup |
|---|---:|---:|---:|---:|
| format 12 | 211.78 / 203.29 | 160.02 / 152.49 | **1.323x** | 1.333x |
| format 13 | 206.59 / 202.40 | 157.43 / 150.98 | **1.312x** | 1.341x |

- `probe_group_visits`: `[0, 0, 12]` -> `[0, 0, 9]`.
- Checksum identical: `2378987732992` for both formats.
- `resident_bytes` unchanged (`393287`); `entry_size` `1152 -> 8768`;
  single-entry `cache_allocated_bytes` `394439 -> 402055`.
- Cold/preparation timings remain in the same range (cold ~0.8-0.9 ms,
  preparation ~0.4 ms).

## Verification

```sh
zig build test --summary all                       # 172/172 passed (Debug)
zig build test -Doptimize=ReleaseFast --summary all # 172/172 passed
zig build test-prepared-cmap --summary all         # 9/9 passed
zig build test-variation-sequences --summary all   # 17/17 passed
zig build test-unicode-cmap --summary all          # 20/20 passed
```

Coverage includes ordered-plan boundary/format tests, prepared cmap lookup and
cache lifecycle tests, Unicode format 2/8/10/12/13 tests, and variation
sequence coverage.
