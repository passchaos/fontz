# Fontz cmap: direct scalar plans for format 0 and format 6

Date: 2026-12-18. Zig 0.16.0, macOS aarch64, ReleaseFast.

## Scope

- `src/metadata/cmap_plan.zig`:
  - `prepare` marks selected format-0 and format-6 subtables as `ordered`
    (retaining `offset`/`format`) when the offset is in bounds.
  - `Plan.covers` dispatches format 0 and format 6 to `coversSimpleFormat`,
    performing the same bounds and zero-glyph checks as the raw
    `format0Glyph` / `format6Glyph` paths without re-running cmap record
    selection and extended-context scans on every warm query.
  - Malformed/short bodies still return false like the raw lookup. Plan size
    is unchanged (`entry_size` remains 8768 bytes).
- `src/metadata/prepared_tests.zig`:
  - Added format-0 and format-6 direct-plan equivalence tests, including
    in-range hits, zero-glyph entries, out-of-range codepoints, and short
    subtable behavior.
- `src/cmap_bench.zig`:
  - Refactored synthetic measurement into `measureSynthetic` and added
    synthetic format-0 (256 glyphs) and format-6 (16,384 entries) benchmark
    rows alongside the existing format 12/13/4 rows.

## A/B method

Baseline is commit `7398d44`; the same updated `src/cmap_bench.zig` driver was
compiled against the baseline tree and the optimized working tree. Both
binaries were ReleaseFast and run in 5 alternating rounds with
`--repetitions=64` (1,048,576 warm queries per format).

```sh
TRAE_ZIG_GUARD_DISABLED=1 zig build-exe src/cmap_bench.zig -O ReleaseFast
# baseline binary: /tmp/fontz-cmap-f06-base
# optimized binary: /tmp/fontz-cmap-f06-new
for i in 1 2 3 4 5; do
  /tmp/fontz-cmap-f06-base --repetitions=64
  /tmp/fontz-cmap-f06-new --repetitions=64
done
```

## Results (warm ns per query)

| Format | Baseline median | Optimized median | Speedup |
| --- | ---: | ---: | ---: |
| format 0 | 12.27 ns | 5.12 ns | **2.40x** |
| format 6 | 12.41 ns | 5.48 ns | **2.27x** |

- Checksums identical for every format row:
  - format 0: `121107812352`
  - format 6: `136864062528`
- Existing rows remain flat/noise: format 4 `9.26 -> 8.93 ns`, format 12
  `14.07 -> 13.90 ns`, format 13 `14.36 -> 14.57 ns` (same checksums).
- Warm allocations/opens/reads remain zero; `entry_size` remains 8768;
  format-0 `resident_bytes=316`, format-6 `resident_bytes=32832`.

## Verification

```sh
zig build test --summary all                                      # 176/176 passed (Debug)
zig build test-prepared-cmap -Doptimize=ReleaseFast --summary all # 12/12 passed
```

Coverage includes format-0/6 direct lookup equivalence and bounds/zero-glyph
cases, plus existing format-4/12/13 ordered plans, malformed fallback, cache
lifecycle, variation sequences, and Unicode cmap regressions.
