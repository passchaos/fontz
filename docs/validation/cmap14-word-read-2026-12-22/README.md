# Fontz cmap14 validated record reads

In a retained format 14 selector, the validated default range occupies four
bytes and a validated nondefault mapping occupies five. Read the first four
as a big-endian word and use its high 24 bits as the scalar. The low byte
provides the default range's additional count. Nondefault glyph reads still
use the two-byte glyph field after an exact scalar match. The existing
selector proof and scalar fallback enforce the original table and glyph
contracts.

## Results

Apple M5 Pro, macOS 26.6.2, Zig 0.16.0 ReleaseFast, baseline
`85888a27cfa74e1610062101cc781399bbdded89`. The existing Zig benchmark
times `Cache.coversVariationSequence` using generated SFNTs with independent
explicit/default/gap expectations. Seven alternating A/B and B/A rounds
run as serial processes. CPU affinity was not set and other guarded builds
were live.

| Default ranges and nondefault mappings per list | Selectors | Baseline ns/query | New ns/query | Time reduction | Strict ranges |
| ---: | ---: | ---: | ---: | ---: | --- |
| 1 | 1 | 7.974 | 7.372 | 7.5% | Overlap |
| 1 | 16 | 7.600 | 6.971 | 8.3% | Overlap |
| 1 | 240 | 7.401 | 6.912 | 6.6% | Overlap |
| 8 | 1 | 9.591 | 8.362 | 12.8% | Separated |
| 8 | 16 | 9.506 | 8.181 | 13.9% | Separated |
| 8 | 240 | 9.382 | 8.009 | 14.6% | Separated |
| 256 | 1 | 20.753 | 13.169 | 36.5% | Separated |
| 256 | 16 | 21.085 | 13.619 | 35.4% | Separated |
| 256 | 240 | 20.730 | 13.475 | 35.0% | Separated |
| 32768 | 1 | 49.821 | 31.877 | 36.0% | Separated |
| 32768 | 16 | 49.106 | 29.922 | 39.1% | Separated |
| 32768 | 240 | 48.290 | 29.837 | 38.2% | Separated |

The slowest candidate sample is faster than the fastest baseline for nine
cases. All 168 final samples agree with the independent expected checksum.
Cmap identity, visited records, requested allocation bytes and retained bytes
agree between arms. Warm queries perform zero reads, opens, allocations or
extra validation. Maximum process RSS changes range from 0% to +1.77%
across the 12 cases.

Debug and ReleaseFast each pass 67 tests from `test-variation-plan`,
`test-variation-sequences` and `test-prepared-cmap`. They cover malformed
selected and sibling tables, shared row proof, exact mapping results, LRU and
budget accounting, OOM fallback and nominal lookup. The timing covers retained
coverage queries with generated fixtures. Real Rail fallback, text-to-pixel
latency and the CoreText comparison remain separate measurements.

## Replay

From the Fontz checkout, set `evidence` to this directory and run:

```sh
evidence="$PWD/docs/validation/cmap14-word-read-2026-12-22"
scratch=$(mktemp -d)
mkdir -p "$scratch/baseline" "$scratch/candidate"
git archive 85888a27cfa74e1610062101cc781399bbdded89 src | tar -x -C "$scratch/baseline"
git archive HEAD src | tar -x -C "$scratch/candidate"
for arm in baseline candidate; do
  zig build-exe -O ReleaseFast "$scratch/$arm/src/cmap_variation_bench.zig" \
    -femit-bin="$scratch/$arm/probe"
done
python3 "$evidence/run_matrix.py" "$scratch" "$scratch/samples.jsonl"
```
