# Fontz cmap: ordered scalar plan for format 4 subtables

Date: 2026-12-18. Zig 0.16.0, macOS aarch64, ReleaseFast.

## Scope

- `src/metadata/cmap_plan.zig`:
  - `prepare` now recognizes legacy format-4 Unicode cmap subtables with
    valid segment bounds and non-decreasing `endCode` values. It records the
    segment count in `group_count`, keeps the existing `bucket_first` table as
    a 512-codepoint bucket index over segment end codes (buckets 0..128 for
    BMP), and marks the plan `ordered`.
  - `Plan.covers` dispatches format 4 to `coversFormat4`, which binary-searches
    the bucket's end-code range, then resolves `idDelta` or `idRangeOffset`
    glyph IDs with the same zero-glyph, overflow, and out-of-range semantics as
    the raw `format4Glyph` path. Non-BMP scalars return false.
  - Non-monotonic end codes, malformed headers, truncated arrays, or zero/odd
    `segCountX2` keep the historical linear fallback while preserving the
    selected subtable offset/format for extended-context validation.
  - Plan size is unchanged (`entry_size` remains 8768 bytes).
- `src/metadata/prepared_tests.zig`:
  - Updated the existing valid 1-segment BMP fixture expectation to `.ordered`.
  - Added a 1024-segment format-4 plan equivalence/visit-bound test and a
    `glyphIdArray` (`idRangeOffset`) lookup equivalence test; non-monotonic end
    codes still assert `.fallback`.
- `src/cmap_bench.zig`:
  - Synthetic mode now also builds a 2048-segment format-4 cmap font and runs
    the same `Cache.coversCodepoint` warm benchmark (`format=4` JSON row).

## A/B method

Baseline is commit `fb05e60`; the same updated `src/cmap_bench.zig` driver was
compiled against the baseline tree and the optimized working tree. Both
binaries were built ReleaseFast and run in 5 alternating rounds with
`--repetitions=64` (1,048,576 warm queries over 16,384 distinct scalars).

```sh
TRAE_ZIG_GUARD_DISABLED=1 zig build-exe src/cmap_bench.zig -O ReleaseFast
# baseline binary: /tmp/fontz-cmap-f4-base
# optimized binary: /tmp/fontz-cmap-f4-new-final
for i in 1 2 3 4 5; do
  /tmp/fontz-cmap-f4-base --repetitions=64
  /tmp/fontz-cmap-f4-new-final --repetitions=64
done
```

## Results (warm ns per query, format 4, 2048 segments)

| Metric | Baseline | Optimized | Speedup |
| --- | ---: | ---: | ---: |
| Median | 375.31 ns | 8.81 ns | **42.62x** |
| Min | 368.70 ns | 8.49 ns | 43.45x |

- Baseline rounds: `377.37, 390.90, 375.31, 368.70, 374.21` ns/query.
- Optimized rounds: `9.13, 9.07, 8.74, 8.81, 8.49` ns/query.
- Checksum identical: `151419555136` for both binaries (all 1,048,576 warm
  queries).
- `probe_group_visits`: baseline `[0, 0, 0]` (raw format4 has no counters) ->
  optimized `[5, 5, 1]`; the bucket-bounded binary search visits at most a few
  segments per query instead of scanning up to 2048.
- Warm allocations/opens/reads remain zero; `resident_bytes` remains `16454`;
  `entry_size` remains `8768`.
- Format 12/13 synthetic rows are untouched by the format-4 branch and retain
  their checksums.

## Verification

```sh
zig build test --summary all                            # 175/175 passed (Debug)
zig build test-prepared-cmap -Doptimize=ReleaseFast --summary all # 11/11 passed
```

Coverage includes format-4 plan equivalence over hits/gaps/non-BMP/surrogates,
bucket-bounded visit counts, `glyphIdArray` offset resolution, malformed
non-monotonic fallback, and existing format-12/13 prepared lookup, cache
lifecycle, variation-sequence, and Unicode cmap regressions.
