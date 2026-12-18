# Default-root metadata cache and discovery startup

The persistent metadata index cache was unreachable for the default system-font
catalog. `metadata_index.resolveCachePath` disabled the cache whenever
`Options.roots` was non-null, because explicit roots were assumed to be
synthetic test/embedder roots. `pure_discovery.Discovery.init` always resolves
the platform/fontconfig root list explicitly, so every process (and every app
launch) rescanned the font directories, parsed every face, and hashed every
font file. The cold path showed up as SHA-256, CFF/PNG table parsing, and
directory-walk samples in a startup profile.

`Options` now has `default_roots: bool = false`. `Discovery.init` sets it to
true for the platform/fontconfig catalog; `Discovery.initWithRoots` keeps it
false so synthetic roots still cannot write into the user's real cache
directory. The cache remains keyed by the root list, every font file's path,
size, and mtime, and the limits hash, so a font or fontconfig change still
invalidates it.

## Measurement

`zig build bench-discovery` runs `Discovery.init` plus `prewarm` and prints the
elapsed time, cache-hit flag, and family count. The step has side effects so it
executes on every invocation; run it twice, deleting the cache between runs to
reproduce the cold number.

Host: Intel i9-13900K, Linux 6.8, Zig 0.16.0, ReleaseFast bench artifact,
2026-11-28. Cache: `~/.cache/fontz/metadata-v1.bin`, 782,819 bytes.

| Run | from_cache | elapsed | family_count |
| --- | --- | ---: | ---: |
| cold (no cache file) | false | 46.9 ms | 398 |
| warm | true | 10.5 ms | 398 |

The warm path removes about 36 ms of startup work and returns the same catalog.
The cache stores parsed metadata only; font files are not copied.

## Verification

```sh
rm -rf ~/.cache/fontz
zig build bench-discovery   # cold
zig build bench-discovery   # warm
zig build test-concurrency  # catalog lifecycle, cache epoch, OOM
zig build check             # Windows/macOS provider compile
```

`zig build test` has one pre-existing failure on this host
(`variation_matching_tests.zig`: "coverage matching variation sequence query
cache isolates positive negative base selector and scalar", expected 0
candidates, found 1) that also reproduces with these changes stashed. The new
`default-root discovery opts into the persistent metadata cache` test passes.

## Role font selection

`zig build bench-discovery` also prints the first resolved candidate for each
role through the same metadata index. On the measurement host (Linux,
fontconfig) the five roles resolve to five distinct files:

| Role | First candidate |
| --- | --- |
| ui | `/usr/share/fonts/truetype/noto/NotoSans-Regular.ttf` |
| cjk | `/usr/share/fonts/opentype/noto/NotoSansCJK-Regular.ttc` |
| emoji | `/usr/share/fonts/truetype/noto/NotoColorEmoji.ttf` |
| monospace | `/usr/share/fonts/truetype/dejavu/DejaVuSansMono.ttf` |
| symbol | `/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf` |

Because the paths are distinct, per-role install deduplication would not save
work here. The remaining startup cost is the eager parse/hash of every role
(notably the CJK collection and the emoji bitmap tables). Zui's headless
session and windowed renderer now expose `lazy_fallback_roles`, which installs
the CJK/emoji/symbol roles on the first text that needs them; the headless
receipt drops `--frames=1` wall time from 0.09-0.10 s to 0.01 s.

## macOS bulk directory attributes

On macOS the warm metadata-cache path still paid a directory walk plus one
`fstatat` per font file before the cache could be validated. `collectFileStamps`
now uses `getattrlistbulk(2)` on Darwin: one syscall batch per directory returns
`ATTR_CMN_NAME`, `ATTR_CMN_OBJTYPE`, `ATTR_CMN_MODTIME` and
`ATTR_FILE_DATALENGTH`, so the walk and the per-file stamps are collected in a
single pass. Symlinks still go through `statFile` to preserve follow-symlink
mtime/size semantics, and any unexpected attribute-set layout or syscall failure
returns `null` so the portable walker remains the correctness fallback. The
generic walker path also stats files in parallel with `std.Io.Group` using
root-relative directory handles.

Measurement host: macOS 26.6.2 (aarch64), Zig 0.16.0, ReleaseFast bench artifact,
2026-12-18. Cache: `~/Library/Caches/fontz/metadata-v1.bin` warm
(`from_cache=true`, 662 font stamps, 308 families). 30 interleaved A/B pairs:

| Binary | median | mean | min |
| --- | ---: | ---: | ---: |
| HEAD before change | 5.826 ms | 5.909 ms | 5.481 ms |
| `getattrlistbulk` + parallel generic | 3.305 ms | 3.390 ms | 3.060 ms |

Median warm discovery speedup: **1.76x** (5.826 ms -> 3.305 ms). Instrumented
breakdown of the new path: ~1.5 ms `getattrlistbulk` syscalls across 7
directories / 666 entries, ~0.47 ms cache load, ~0.58 ms index finish.

Verification:

```sh
zig build test --summary all        # 173/173 passed
zig build bench-discovery           # cold/warm startup check
```

New regression test `macOS bulk stamp scan matches portable walker` compares
bulk and walker stamps (path, mtime, size) on a temporary tree with nested
directories, a non-font file and a symlinked font file.

### Warm cache load and index finish

The remaining warm path loaded the cache by duplicating every family/name
string and normalized every localized family key through a temporary
`ArrayList`. `readCache` now returns slices into the arena-owned cache buffer
for root/stamp comparisons and face strings, and `finishIndex` normalizes family
keys into a stack buffer and uses `getOrPutAdapted` so repeated family keys do
not allocate temporary strings.

On the same macOS host, 40 interleaved pairs against the `getattrlistbulk`
commit (`dc1d234`):

| Binary | median | mean | min |
| --- | ---: | ---: | ---: |
| `dc1d234` | 4.178 ms | 4.215 ms | 3.662 ms |
| borrow cache strings + adapted keys | 3.858 ms | 3.843 ms | 3.356 ms |

Median warm discovery speedup: **1.08x** (mean **1.10x**). `zig build test
--summary all` remains 173/173 passed.
