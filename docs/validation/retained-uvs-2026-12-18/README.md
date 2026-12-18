# Retained UVS、strict nominal 与冷路径隔离验证

2026-12-18，Apple M5 Pro / aarch64-macos / Zig 0.16.0。
基线 `d1c0b74217a2583abd40fde5127970782bf04f4f`。最终源码身份见
[source manifest](source-manifest.json)，设计、八库边界与后续队列见
[architecture](../../architecture/retained-variation-plan-2026-12-18.md)。
Iris/Lux 正在其他设备优化，本批仅修改 Fontz。

## 实现

- 完整 header/directory proof + 按 selector 的 lazy valid/invalid proof；相同
  immutable cmap/payload offsets/maxp 复用最近的完整 payload proof。
- Warm 对 default/nondefault 有序数组做二分，不重复验证 lists/directory。
- Strict nominal plan 为 20B，保持 Unicode selection、declared length、zero/
  overflow、requested glyph/maxp 与 fixed-selected first-match fallback。
  2/8/10 继续消费 owner 的完整 context qualification。
- Mapping 与 compact nominal 同一 allocation，按 byte budget 计费；首次
  Default UVS 无第二次 allocation。Budget/OOM 保留原查询与完整 counted work。
- Cold read/qualify/install 与 8KB scalar preparation 有独立调用边界；Entry
  lifecycle 使用指针。Scalar/glyph 返回表示在编译期区分，glyph 算术只有一份。

## 最小相关门禁

Debug 与 ReleaseFast 各 **18/18 steps，136/136 tests**：

| step | tests |
| --- | ---: |
| `test-variation-plan` | 30 |
| `test-variation-sequences` | 25 |
| `test-coverage-matching` | 35 |
| `test-prepared-cmap` | 12 |
| `test-unicode-cmap` | 20 |
| `test-concurrency` | 14 |

日志：[Debug](final-qualification-debug.log.gz)、
[ReleaseFast](final-qualification-releasefast.log.gz)。本批未执行默认全量 `test`。

覆盖 independent explicit/default/gap 期望、所有合法 selector 范围、坏 sibling
隔离、共享 payload、无效尾项、prefix/truncated header、TTC/generation/maxp IO
重试、预算/OOM/重试、准确 LRU resident bytes/clear、首次 nominal 无 allocation、
strict/scalar 选择与长度差异、per-cp maxp、无序/重叠 fallback、glyph-array bounds、
numeric context 与完整 grapheme matching。32K warm counted 查询不再访问
directory/validation，lookup visits 有界；warm 无 IO/allocation。

质量证据是精确 coverage、glyph 与 font-selection 等价。Renderer、hinting、颜色、
几何、SVG 和 UI 显示路径未修改，不把本批测试表述为新的像素/窗口验收。

## 最终七轮交错 A/B

同一 benchmark source 复制到冻结基线与最终工作树，运行预编译 binaries。
执行顺序逐轮交替；两个模式均核对实际 SFNT SHA/checksum，UVS 还核对 cmap SHA
和独立 expected checksum。Cold、selector/default preparation、warmup 与 steady
分列，warm 检查零 IO/allocation 和零重复 directory/list validation。

**UVS 12/12 场景均满足 `max(candidate) < min(base)`。**

| ranges/mappings | selectors | base median ns/query | candidate median ns/query | speedup |
| ---: | ---: | ---: | ---: | ---: |
| 1 | 1 | 11.704 | 7.554 | 1.55x |
| 1 | 16 | 19.802 | 7.272 | 2.72x |
| 1 | 240 | 145.125 | 7.099 | 20.44x |
| 8 | 1 | 23.673 | 9.074 | 2.61x |
| 8 | 16 | 31.775 | 8.818 | 3.60x |
| 8 | 240 | 156.117 | 8.799 | 17.74x |
| 256 | 1 | 468.611 | 20.363 | 23.01x |
| 256 | 16 | 471.479 | 20.470 | 23.03x |
| 256 | 240 | 598.358 | 20.701 | 28.91x |
| 32768 | 1 | 56061.808 | 49.696 | 1128.09x |
| 32768 | 16 | 55999.824 | 49.303 | 1135.84x |
| 32768 | 240 | 57583.315 | 49.454 | 1164.39x |

原 scalar 控制组也保留全部五种格式、相同 payload/checksum 与零 warm IO/allocation。
先运行 128 repetitions，再固定七轮 1024 repetitions 延长采样；两份数据都归档。
最终中位数全部改善，0/6/12/13 严格分离；format4 的区间仍重叠，作为无持续回退的
控制证据，不声称其确定加速。

| scalar format | base median ns/query | candidate median ns/query | median ratio |
| ---: | ---: | ---: | ---: |
| 0 | 4.878 | 4.292 | 1.14x |
| 4 | 8.526 | 8.130 | 1.05x |
| 6 | 5.077 | 4.576 | 1.11x |
| 12 | 13.217 | 12.532 | 1.05x |
| 13 | 13.066 | 12.068 | 1.08x |

完整 observations/min/max/binary SHA：
[UVS](uvs-qualified.json.gz)、[scalar 128](scalar-qualified.json.gz)、
[scalar 1024](scalar-qualified-long.json.gz)；精简摘要见 [summary](summary.json)。

### 准备、内存和证据范围

每个实际 UVS cache entry 新增一块 **1176B** 的 owned state；普通 Entry 增加
8B optional pointer，scalar 不分配 UVS state。相对基线 allocator 请求字节增加
1184B，State 全额纳入 `resident_bytes`/byte limit。初始 nominal 8724B 改成20B，
随后合入同一 allocation。没有增加每次查询分配或缓存容量。

Final scalar warm function 的本机反汇编从 **17712B 栈帧、921 条指令**降至
**192B、522 条**；[code summary](hot-code-summary.json)、
[base](scalar-base-hot-code.s.gz)、[candidate](scalar-candidate-hot-code.s.gz)。
这是 compiler/host 证据，不承诺所有 target 都得到相同 machine code。

240 selectors / 32K lists 的 preparation median `22.09 ms → 121.17 us`；
single selector / 32K lists `89.75 → 93.17 us`，首次仍需要完整 payload proof。
小表 single selector `208 → 1792 ns`，steady 收益需要摊销这次准备成本。
Cold 含文件/首次 IO 成本，样本波动明显，未据此声称 cold-start 提升。

矩阵使用一个合法 constant-glyph format13 nominal group来隔离 UVS 成本，所有
selector 共享完整合法 payload；不据此宣称大 nominal font、平台 fallback、真实
Rail 输入到呈现或 CoreText/HarfBuzz/fontations 的整体排名。后续继续补这些工作集。

## 负例与定位

- [large nominal screen](rejected-large-nominal-screen.json)：最初8724B nominal
  带固定 bucket，改为20B并取消第二次 allocation；该单轮 screen不是最终门禁。
- [shared kernel scalar regression](rejected-scalar-interleaved.json.gz)：format0
  约 `4.98 → 15.07 ns`，未采用；[source](rejected-shared-kernel.patch.gz)。
- [inline probe](rejected-inline-scalar.json.gz) 和
  [typed-result probe](rejected-typed-scalar.json.gz)：format6仍约3倍回退。
- [canonical scalar isolation](probe-canonical-scalar.json.gz)：恢复原始 scalar
  Plan后仍有format6回退，排除共享kernel作为唯一原因。随后分离 cold/prepare 栈帧，
  保留共享typed kernel，重新运行完整最终门禁。没有筛掉失败格式或只采用UVS结果。

## 复现

在 Fontz 根目录使用 Zig 0.16.0，保持 heavy gate 与性能测量串行。共享工作区可能
清理 `.zig-cache`，本轮最终构建使用 `/tmp` 下独立 cache；仅成功重建的 binary
进入最终 A/B。

```sh
fontz_uvs_dir=$(mktemp -d)
cp -R src "$fontz_uvs_dir/src"
git archive d1c0b74 src | tar -x -C "$fontz_uvs_dir"
cp src/cmap_variation_bench.zig "$fontz_uvs_dir/src/"
zig build-exe "$fontz_uvs_dir/src/cmap_variation_bench.zig" -O ReleaseFast --cache-dir "$fontz_uvs_dir/cache" -femit-bin="$fontz_uvs_dir/base"
zig build-exe src/cmap_variation_bench.zig -O ReleaseFast --cache-dir "$fontz_uvs_dir/cache" -femit-bin="$fontz_uvs_dir/candidate"
zig build-exe "$fontz_uvs_dir/src/cmap_bench.zig" -O ReleaseFast --cache-dir "$fontz_uvs_dir/cache" -femit-bin="$fontz_uvs_dir/scalar-base"
zig build-exe src/cmap_bench.zig -O ReleaseFast --cache-dir "$fontz_uvs_dir/cache" -femit-bin="$fontz_uvs_dir/scalar-candidate"
python3 docs/validation/retained-uvs-2026-12-18/compare.py "$fontz_uvs_dir/base" "$fontz_uvs_dir/candidate" --output "$fontz_uvs_dir/uvs.json"
python3 docs/validation/retained-uvs-2026-12-18/compare.py "$fontz_uvs_dir/scalar-base" "$fontz_uvs_dir/scalar-candidate" --mode scalar --scalar-repetitions=1024 --output "$fontz_uvs_dir/scalar.json"
zig build test-variation-plan test-variation-sequences test-coverage-matching test-prepared-cmap test-unicode-cmap test-concurrency --cache-dir "$fontz_uvs_dir/cache" -j1 --summary all
```

ReleaseFast 验证追加 `-Doptimize=ReleaseFast`。`bench-cmap-variation` 提供永久
benchmark构建入口；raw json.gz 可用 `gzip -dc` 读取。长期目标继续 active，Iris/Lux
暂不修改；下一批按 architecture 中的 Fontz/Cangjie/Imx/Ztex/Zui 队列推进。
