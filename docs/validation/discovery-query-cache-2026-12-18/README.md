# Discovery query cache：两个被拒绝的比较顺序候选

两个候选均不采用。最终生产 `src/query_cache.zig` 已逐字节恢复 baseline/HEAD，
`Key.eql` 保持先比较 family、PostScript name 和 language 字符串的原有顺序。
保留本批新增的完整公共 Discovery benchmark、query-cache 等价性测试及 build 入口。
这份归档记录负面证据，不代表生产查询性能已提升。

baseline 是 `f03a06cf8e50dd003235b759dabe54cc16e2d496`。`scalar-first.diff.gz`
移动全部主要标量检查到字符串前；`primary-first.diff.gz` 只移动
`required_codepoint` 检查到最前。两个 diff 都是被拒绝的试验，不是待应用补丁。
benchmark 实现与独立消费者/测量审查并行开展；同一台机器的 A/B 性能测量由父任务串行执行。

## 拒绝结果

`pilot.json.gz` 是 scalar-first 的 3 轮探索，14 case 中 3 个超过 +2% 时间门禁。
其中 family-only 的 population 32 / hit-last 回退 **21.01%**，population 1 / hit-first
回退 **5.70%**；single / population 1 / hit-first 回退 **5.66%**。
`scalar-first-validated.json.gz` 用冻结后的最终 runner 对原始样本重新计算：数据、质量与
资源门禁通过；3 轮且缺少原始 stdout/stderr，明确不满足最终证据完备性。
此次重新计算没有执行 benchmark。

`primary-qualified.json.gz` 是 primary-first 的 **7 轮、每行 1,000,000 次 query、
1,000 次 warmup、14 case** 最终测量，**6/14 时间门禁失败**：

| case | resident population | mode | candidate/base 时间回退 |
| --- | ---: | --- | ---: |
| single | 1 | hit-first | +13.98% |
| single | 1 | hit-last | +10.87% |
| single | 32 | hit-first | +15.14% |
| grapheme | 1 | hit-first | +12.14% |
| grapheme | 1 | hit-last | +9.20% |
| grapheme | 32 | hit-first | +11.31% |

primary-first 的两个 family-only 反向控制通过，仍因上述 six case 的
**9.20%–15.14%** 回退拒绝采用。时间门禁逐 case 比较七轮 median，要求
`median(candidate) / median(base) <= 1.02`；所有逐轮 paired time ratios 同时保留。
process RSS 的 median ratio、max ratio 和每轮 paired ratio 均通过 +2% 门禁。
不能因 hit-last/mixed/turnover 改善就忽略 first/singleton 回退。

## 正确性与统计证据

两个候选的全部归档样本均通过：同一真实字体 SHA/字节数、完整候选路径、face 0、
named instance 0、family/PostScript/metadata 身份、共享 Resolution retain/release 与淘汰存活；
query signatures、预期与实际 checksum、完整 DiscoveryStats、allocator/resource/quality
结果在 baseline/candidate 和各轮间等价。命中行没有调用提供给 Discovery 的 allocator，
没有新增 coverage 文件 IO；turnover 每次真实 miss，允许且报告分配，释放后字节平衡。
这里的 zero IO 指 `coverage_file_opens/read_calls/bytes_read` 的计时区间增量为零，
不包括计时外字体复制、metadata/cmap 解析、预热和 JSON 输出。

scalar-first 已有 Debug/ReleaseFast 各 **65/65** 验证：query cache 9、coverage matching 42、
concurrency 14。primary-first 最小复验为 Debug/ReleaseFast 各 **9/9** query-cache 测试。
原 query-cache 两个 ownership/UVS 测试以及三个 benchmark build 日志也保留。
本次归档和复核不重复构建、测试或测量。候选身份相同是这一查询层的质量证据；
本矩阵没有证明完整 shaping/raster 像素结果或完整 UI 吞吐。

最终恢复原生产字节后，`restored-tests-ReleaseFast.log.gz` 记录 **9/9** query-cache 测试
以及真实 `bench-discovery-query` build/install step 通过；`restored-smoke.json.gz` 的
**14 行全部 passed**，每行 1000 次、warmup 64，仍对应单候选 `hi`/16 的受控参数。
父任务同时将 query-cache 测试接入默认 `test` 与 `test-query-cache`；这不是一次全量测试声明。
历史 primary source manifest 保持原样，最终恢复验证使用这些单独的日志与 smoke。

## 输入、真实消费者与范围

字体来源为 HarfRust 的 `NotoSansDevanagari-Regular.ttf`，SHA-256
`11fa517464dbd568e855e449650a9004d1072c4a54ac1845aaafc462c0652b64`，204336 bytes。
测试通过 `pure.Discovery.initWithRoots` 建立一个真实 metadata face，运行完整公开
`fontz.Discovery.resolveQueryWithCoverage` 并在每次 query 后 `Resolution.deinit`。
family 为空、language `hi`、opsz 16、**max_candidates 1**；single probes 与 consonant +
U+093F grapheme probes 使用已证实覆盖的 Devanagari 字符。family-only 固定 U+0915，
仅改变原始 family 字符串的第二个 `CacheAliasNNN`，第一项始终选中同一真实 Noto 字体。

`capacity` 是真实 query cache 的驻留 query population 1/32；生产 limit 一直是 32。
turnover 预填 32 个公开请求，随后连续循环 33 个不同公开请求。没有伪造 cache entries、
绕过 query cache 的计时路径或替代 index；冷解析、预填、预期 checksum/SHA 均在计时外。

真实 Zui `FontManager.resolveClusterFallback` 使用同一个公开入口，但默认
**max_candidates 8**，还要生成 probes、检查已安装 face、读取/安装字体，并受 Resources
的 **256 项 cluster cache** 保护；该外层 cache 命中时会在 Fontz 之前返回。
Rail 引用 canonical `../zui`，canonical Zui 和 zui-opt 均引用 `../fontz`；Rail 常用
bundled fonts、13px 与 `zh-Hans` 配置。因此此处是单候选 `hi`/16 的受控完整 API
测量，不是实际 8 候选/13px/zh-Hans 的每帧收益，也不证明 Rail/Zui FPS、交互延迟、
多线程 contention 或行业比较。process RSS 是整个进程的最高 RSS，包含 setup/输出，
不能归因于 query cache 自身占用。

## 源码身份与可移植复核

**`source-manifest.json.gz` 的 `variants.candidate` 是 primary-first 测试源码，
不是最终 restored production。** 其 `src/query_cache.zig` SHA 为
`926a612b49b7e9af1cf6a1808bedc5a05dbffd2c9fb6dc9374ab663ef94507d4`。
最终恢复源码与 baseline 的 SHA 均为
`db14ab8462247d70499667f51bb801283f61d19a964bd7b3f161dcd1207c15d4`；
`query-cache-restored.zig.gz` 保留这份恢复后的字节，`summary.json` 记录完整字节对比结果。
完整 source manifest 中所有共同源码除 query_cache 外相同，candidate 另外包含两份新测试模块。
这个 manifest 覆盖 Fontz 的 src Zig 文件；本地 sibling dependencies 并非 hermetic 包装证据。

`compare.py` 是最终 runner 副本，SHA 为
`8925f833598965f5a84e3f11662087a7b865bfb536c5dead90c247af6043a7d2`。
primary 原始测量使用的 runner SHA 是
`c2837846fbba921322a8bc0248141781b3e2a431f2f1f7a9c660535c14da6a4e`；
`compare-measured.py.gz` 保存精确匹配该 SHA 的历史脚本。最终脚本的补充只涉及范围说明、
旧归档来源 hash 和失败 exit status，`analyze`/统计门禁与历史脚本相同。

所有 `.gz` 固定 mtime=0 且不嵌入文件名；`archive-manifest.json` 记录压缩文件 hash、
解压后 hash 和字节数。未收录 binaries、字体或缓存。

```sh
python3 docs/validation/discovery-query-cache-2026-12-18/recompute.py
```

该脚本只读取此目录、校验归档 hash、对 diff 做内存应用并重新验证现有 JSON。
它不会加载 runner 的执行入口、运行 benchmark、构建、测试、读取当前生产源码或写文件。
成功意味着负面证据与恢复记录成立；**不意味着候选通过性能门禁**。
