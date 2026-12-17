# Fontz matching: combined weight and opsz selection pass

Date: 2026-12-18. Zig 0.16.0, macOS aarch64, ReleaseFast.

## Scope

- `src/metadata/matching.zig`:
  - `selectBestFace` for queries with `opsz` now selects CSS weight and resolves
    the opsz tie-break in a single candidate pass instead of scanning the full
    candidate list once for weight and again for opsz.
  - Ranking stays lexicographic: lower `weightRank` always wins regardless of
    opsz score; equal weights keep the lowest opsz score and preserve first-in-
    index tie order. Early return still happens only at rank 0 with opsz score
    0 (or the first rank-0 face when opsz is absent).
  - The `opsz == null` path keeps the existing `matchingWeight` scan plus the
    early first-match loop, preserving behavior and avoiding extra per-face
    branches for the common non-opsz case.

## A/B method

The benchmark harness `src/matching_bench.zig` was compiled at baseline commit
`80585ee` and at the optimized working tree. Both binaries were run alternately
for 12 rounds at `--iterations=200000` on the same machine while other builds
were active; min/median/max are reported to account for system load.

```sh
TRAE_ZIG_GUARD_DISABLED=1 zig build bench-matching -Doptimize=ReleaseFast
# baseline binary: /tmp/fontz-matching-base
# optimized binary: /tmp/fontz-matching-new3
for i in 1 2 3 4 5 6 7 8 9 10 11 12; do
  /tmp/fontz-matching-base --iterations=200000
  /tmp/fontz-matching-new3 --iterations=200000
done
```

## Results (ns per iteration, 12 alternating rounds)

| Metric | Baseline min / median / max | Optimized min / median / max |
|---|---|---|
| `best_ns_per_iter` | 288.19 / 297.39 / 310.44 | 254.86 / 262.82 / 271.87 |
| `filtered_ns_per_iter` | 394.54 / 413.98 / 441.69 | 394.88 / 423.68 / 452.24 |

- `selectBestFace` (mixed opsz/non-opsz query set): median **297.39 ->
  262.82 ns/iter (1.13x)**, minimum-time speedup 288.19 / 254.86 = **1.13x**.
- `selectFiltered` (non-opsz query): unchanged path; min 394.54 -> 394.88 ns
  and median 413.98 -> 423.68 ns, within run-to-run noise under system load.
- Checksums identical in both binaries: `9482082595778195104` at 100k
  iterations and `7102490902447049152` at 200k iterations.

## Verification

```sh
zig build test --summary all                       # 172/172 passed (Debug)
zig build test -Doptimize=ReleaseFast --summary all # 172/172 passed
zig build test-coverage-matching --summary all     # 35/35 passed
```

Coverage includes CSS face matching tests, coverage-aware matching tests, and
the benchmark's deterministic checksum.
