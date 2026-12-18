# Discovery query tail：独立试验归档

本目录独立于已冻结的 `discovery-query-cache-2026-12-18`。first-entry 与 selective-tail
均被拒绝；**pointer-tail 七轮 14/14 时间与 RSS 门禁通过，已正式采用**。
未采用的前两种试验不能称为生产加速；pointer 的收益仅限下述受控测量范围。
生产主线在本轮开始时保持 `7c1ddd098a06a1f3d1043d6b6053a1afad87e6a0`，query cache
字节 SHA 为 `db14ab8462247d70499667f51bb801283f61d19a964bd7b3f161dcd1207c15d4`。
本归档不修改 src/build/git，不重复运行 tests 或性能测量。

## 两个负面结果

first-entry/basic 先按原 generation/index epoch 与完整 key 检查第一个 entry，
尾部才先排除不同 required codepoint，再使用原 key equality。hit 的 stamp、counter、
shared retain/legacy clone 收敛至原语义的 `retainHit`，没有新 Cache/Key 字段或新的分配行为。
`first-entry-pilot.json.gz` 是 3 轮、14 case，其中 **7/14** 超过 +2% median 时间门禁：

| case | resident population | mode | 时间回退 |
| --- | ---: | --- | ---: |
| single | 1 | hit-first | +21.59% |
| single | 1 | hit-last | +17.51% |
| single | 32 | hit-first | +17.99% |
| grapheme | 1 | hit-first | +22.87% |
| grapheme | 1 | hit-last | +25.18% |
| grapheme | 32 | hit-first | +21.94% |
| family-only | 32 | hit-last | +55.89% |

selective-tail 将 `Cache.get` 和保持原条件顺序的 `Key.eql` 明确 inline，
`Key.eql` 使用 strict float mode；第一个 entry 保持原完整 key 检查，尾部由 noinline
`findTail(comptime filter_primary)` 搜索。它直接使用已有
`CoverageRequest.allow_catalog_fallback`：true 才启用 codepoint 预筛，false 保持原字符串优先。
没有新增 policy flag、key/cache state、容量或分配路径。
`selective-tail-pilot.json.gz` 的 3 轮 **13/14** 时间门禁通过，但
**family-only / population 32 / hit-last 回退 25.293%**，所以仍拒绝。
compiler inline/函数边界改变会影响实际成本；不能因未启用 codepoint 预筛就假定 tail 成本不变。

两份 pilot 的所有 checksum、query signatures、完整 stats、allocator/resource/quality
字段与 baseline 等价，coverage 文件 IO 增量为零，process RSS 的 median/max/paired +2%
门禁均通过。它们是充分的拒绝信号；3 轮数据不满足七轮最终采用证据。
first-entry 的 Debug/ReleaseFast 各 **10/10**；selective-tail Debug **10/10**，
ReleaseFast **66/66**（query cache 10、coverage matching 42、concurrency 14）。
原始 stdout/stderr、二进制 SHA 与完整逐轮 paired ratios 位于 pilot JSON 内。

## Pointer-tail：七轮验证后采用

冻结源码、manifest 与相对于 baseline 的 proposal 已归档。
它相对于 selective-tail **只将 `Key.eql` 的 `self: Key` 改为 `self: *const Key`**；
query/coverage 参数、严格浮点与原条件顺序、两个现有 method 调用、first/tail/retainHit
逻辑均相同。只读指针不保存到缓存或返回给 caller；现有 owner mutex 保证 Entry.key
在调用期间存活。typed method proof 是精确源码核对，不能替代后续 compiler/tests/perf 结果。
pointer 的 3 轮 pilot 有 14/14 时间门禁通过；7 轮 qualified 同样 14/14 通过，
所有 case 的 median 均改善，原始 stdout/stderr 与逐轮 ratios 完整归档。

| 受控 case | 七轮 median speedup |
| --- | ---: |
| single/grapheme first 与 singleton | 1.083–1.125x |
| family-only singleton | 1.035x |
| family-only population 32 tail | 1.141x |
| single/grapheme population 32 tail | 3.039–3.053x |
| single/grapheme population 32 mixed | 2.336–2.368x |
| single/grapheme turnover | 1.322–1.335x |

process RSS median/max ratios 均为 1.0，最大 paired ratio 为 1.005208（小于 1.02）。
全部 query/source/identity/checksum/stats/allocator/IO 门禁通过。隔离 Debug **10/10**、
隔离 ReleaseFast **66/66** 和落地主线后的 ReleaseFast **10/10** 均通过。
`main-source-snapshot.json.gz` 记录主线全部 65 src 文件与隔离 pointer 源码逐字节一致；
最终生产改动只有 query_cache 和新增 tail-negative 测试两份源码，父任务负责提交与同步。

新增 tail-negative 测试独立于优化是否采用，由父任务负责保留并 apply/test/sync。
它通过公开 `Cache.put/get` 预填不同 codepoint 和 language 的正项，再命中后面的负项，
校验 counter/stamp 与 shared identity；不构造私有 `Entry`。该单元测试和实际公共
Discovery benchmark 的边界不同。

## 精确源码与测量边界

每个 trial 保存 exact query-cache source、source manifest、proposal、原始 pilot/runner、
test/build logs。manifest 中复用了 `/tmp/fontz-query-20261218/first-entry-src` 的历史路径；
该目录后续被不同 trial 覆盖，所以以归档 snapshot/hash 为准，不能根据历史路径读当前源码。
manifest 的 `frozen unbuilt untested performance-unmeasured` 描述冻结时点；后续日志与 JSON
另外证明已完成的验证，不修改原 manifest 来抹去这个时序。

测量使用真实 Noto Sans Devanagari 字体、单 font/face 的真实 index，完整公开
`Discovery.resolveQueryWithCoverage` 加每次 `Resolution.deinit`；固定
**max_candidates 1、language hi、opsz 16**，按真实缓存 population 1/32、single/grapheme
和固定 scalar 的 family-only 反向控制比较。命中没有使用提供给 Discovery 的 allocator；
turnover 是真实 33 个 query 循环淘汰 32 项，分配允许且如实计数。cold/setup/prefill/
SHA/expected checksum 不在 timer 内。

真实 Zui fallback 默认 8 候选，还包括 probe 生成、安装字体与 256 项 cluster cache；
Rail 常用 bundled fonts、13px、zh-Hans。此处不证明该完整消费者的每帧收益、FPS、
交互延迟、contention、shaping/raster 质量或行业比较。zero IO 仅指 warmed coverage
opens/reads/bytes 增量；RSS 是含 setup/JSON 的整个进程峰值。baseline 的源码 revision
由 trial manifest 固定为 7c1ddd0；benchmark 内保留的 `f03a06c` 文本是最初 benchmark
定义的标签，7c 的 query-cache baseline 字节与它相同。

实现/独立审查并行，同机性能由父任务串行测量。所有 `.gz` 固定 mtime=0、不嵌入文件名，
`archive-manifest.json` 同时记录压缩与解压 hash；不包含 binary、字体或 cache。

```sh
python3 docs/validation/discovery-query-tail-2026-12-18/recompute.py
```

offline checker 只读取此目录，从冻结 compare.py 提取纯分析函数，不加载执行入口。
它验证 archive/source hash、内存应用 diff、typed methods、已有 flag routing、无新增 state，
以及归档 stats/allocator/IO/RSS。checker 成功表示两个负面记录、pointer 七轮采用门禁和
主线源码/验证记录全部一致。
