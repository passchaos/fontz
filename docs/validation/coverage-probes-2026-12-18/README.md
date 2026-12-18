# 完整 Filter.accept 多 probe 验证

2026-12-18，Apple M5 Pro / aarch64-macos / Zig 0.16.0，基线
`8e3418d3c3a2374046a2e6fe3dd6c16eea41aef4`。本批只修改 Fontz，Iris/Lux继续由其他
设备优化。设计与后续队列见 [architecture](../../architecture/coverage-probes-2026-12-18.md)，
最终源码身份见 [source manifest](source-manifest.json)。

## 执行与正确性

`coversProbes` 定位 `(path, face_index)` 后，在固定generation和owner mutex下复用
同一owned Entry；后续query不会append/evict entries。Cold成功安装后才捕获最新
entry；disabled/budget/OOM安装失败时仍逐probe查询原路径。每个valid probe保留
原touch/hit/miss/stamp及短路，invalid后缀不增加计数；上层完整grapheme预验证保持
零IO拒绝。Scalar/UVS单probe入口保持独立，不承担batch调度。

专属8项测试逐probe reference与batch比较结果、IO、计数、generation、resident和
entry状态，覆盖cold/warm、mixed、invalid/missing、maxp IO重试、budget/disabled/
OOM、首次eviction、stamp rollover、TTC及实际文件替换后的refresh。确定性检查：
16 entries × 5 probes的定位访问从 **80 → 16**，glyph work保持一致。

最终 Debug与ReleaseFast 各 **15/15 steps，105/105 tests**：

| step | tests |
| --- | ---: |
| `test-coverage-probes` | 8 |
| `test-coverage-matching` | 35 |
| `test-variation-plan` | 30 |
| `test-prepared-cmap` | 12 |
| `test-unicode-cmap` | 20 |

日志：[Debug](final-debug.log.gz)、[ReleaseFast](final-releasefast.log.gz)。另外
`test-concurrency` Debug/ReleaseFast 各14/14通过；Debug包含相关scalar/numeric
重叠检查：[overlap](overlap-debug.log.gz)、[concurrency release](concurrency-releasefast.log.gz)。
未运行默认全量`test`。

## 七轮交错 A/B

同一benchmark source分别构建冻结基线和候选，运行预编译binary，每场景
100,000次完整`Filter.accept`，七轮交替base/candidate顺序。SFNT/cmap SHA、独立
expected checksum、executed probe数、每probe观察和cache resident全部一致。
Warm两个版本都零IO/分配/缓存miss；candidate每batch只访问capacity个cache entries。

**七个多probe主场景均满足 `max(candidate) < min(base)`。**

| capacity | probes | mode/case | base median ns/batch | candidate median ns/batch | speedup |
| ---: | ---: | --- | ---: | ---: | ---: |
| 1 | 32 | mixed/pass | 379.545 | 324.889 | 1.17x |
| 16 | 8 | mixed/pass | 249.729 | 98.216 | 2.54x |
| 16 | 32 | mixed/pass | 983.100 | 337.533 | 2.91x |
| 64 | 8 | mixed/pass | 890.855 | 168.816 | 5.28x |
| 64 | 32 | mixed/pass | 3539.709 | 402.235 | 8.80x |
| 64 | 32 | scalar/pass | 3088.684 | 198.199 | 15.58x |
| 64 | 32 | mixed/late_miss | 3548.657 | 412.982 | 8.59x |

64 entries、32 probes从2048次逐probe定位降为64次，执行probe数、hits/stamp不减少。
不同owned路径指向完整相同SFNT，target为真实尾项；没有使用缺失文件或伪造TTC
index代替合法cached字体。

单probe（capacity1/64）与early miss保留为控制，区间重叠，不声称确定加速。另有
原scalar 0/4/6/12/13五个控制组，各七轮512 repetitions：所有payload/checksum、
IO、分配和resident一致，区间重叠，保持控制范围。完整结果见
[batches](qualified.json.gz)、[scalar controls](scalar-qualified.json.gz)、
[summary](summary.json)。

Cold fill、first batch和second preparation单列；cold含首次IO/填充，未据此声称
启动提升。Fixture使用一条合法constant-glyph nominal format13和format14映射，
用于隔离key lookup/batch成本；不是完整system-font/Rail/行业性能排名。

质量证据是精确coverage/font selection及完整grapheme matching等价，不改变
raster/hinting/颜色/几何。不用glyph-only微循环替代完整Filter.accept度量。

## 负例

初始batch封装让单probe、capacity1从median约`6.10 → 7.02ns`（约13%回退），未采用。
随后明确分离单probe执行和bulk执行，保留原单次Cache路径，再重跑完整矩阵与控制。
初始[batch samples](probe-interleaved.json.gz)与
[scalar controls](probe-scalar-controls.json.gz)均归档，没有筛掉失败场景。

## 复现

```sh
fontz_probe_dir=$(mktemp -d)
git archive 8e3418d src | tar -x -C "$fontz_probe_dir"
cp src/coverage_probes_bench.zig "$fontz_probe_dir/src/"
zig build-exe "$fontz_probe_dir/src/coverage_probes_bench.zig" -O ReleaseFast --cache-dir "$fontz_probe_dir/cache" -femit-bin="$fontz_probe_dir/base"
zig build-exe src/coverage_probes_bench.zig -O ReleaseFast --cache-dir "$fontz_probe_dir/cache" -femit-bin="$fontz_probe_dir/candidate"
python3 docs/validation/coverage-probes-2026-12-18/compare.py "$fontz_probe_dir/base" "$fontz_probe_dir/candidate" --rounds=7 --iterations=100000 --output "$fontz_probe_dir/qualified.json"
zig build bench-coverage-probes -Doptimize=ReleaseFast --cache-dir "$fontz_probe_dir/cache" -j1
zig build test-coverage-probes test-coverage-matching test-variation-plan test-prepared-cmap test-unicode-cmap --cache-dir "$fontz_probe_dir/cache" -j1 --summary all
```

ReleaseFast测试追加`-Doptimize=ReleaseFast`。Raw JSON用`gzip -dc`读取；benchmark
临时字体文件名固定，性能/重量级gate必须串行。后续补真实系统字体/复杂grapheme、
catalog identity和cache cold storage；全栈长期目标保持active，保守估算仍15%–25%。
