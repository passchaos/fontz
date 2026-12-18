# Catalog visible indices 验证档案

2026-12-18，Apple M5 Pro / aarch64-macos / macOS 26.6.2 / Zig 0.16.0。
基线 `9354d0312ed086f5e7605519c97bae7c02326c3c`，设计见
[architecture](../../architecture/catalog-visible-indices-2026-12-18.md)。
最终源码与嵌套归档绑定由父任务写入 `source-manifest.json`。

## 功能与错误处理

| gate | Debug | ReleaseFast | 已归档证据 |
| --- | ---: | ---: | --- |
| `test-coverage-matching` | 42/42 | 42/42 | [Debug](tests-Debug.log.gz)、[ReleaseFast](tests-ReleaseFast.log.gz) |
| `test-concurrency` | 14/14 | 14/14 | [fresh Debug](concurrency-Debug.log.gz)、ReleaseFast 同上 |

Debug 最终 coverage 日志是修正测试变量遮蔽后重新运行的 42/42。早期 combined
Debug 命令中 concurrency 已通过14项，而 coverage compile 曾因 fixture 方法与
捕获变量重名失败；该失败不能写成 coverage test 通过，最终重跑证据才用于 coverage
门禁。A/B后重新运行Debug concurrency，14/14通过并单独归档；未运行默认全量 `test`。

六项新增 catalog 测试使用实际 SFNT/TTC scanner 和 `index.acquireRead`，在同一
lease 上重建旧的主 family 可见索引，调用实际 matcher，对照选择指针、filter
顺序和次数。覆盖空/all-hidden N513、可见 localized alias 不公开隐藏主 family、
隐藏首选、非法/显式 PostScript catalog 请求、opsz 同分、合法 named instance/TTC
身份、N512/V512、N513/V513、N513/V385、cache-loaded 派生索引及筛选期间 reset。
destruction hook 证明旧 snapshot 直到旧 lease 释放才销毁，新 lease 使用新 epoch。

查询 OOM 验证保留 eligibility 的错误点和释放：V>512 首选拒绝后一次筛选即遇到
分配失败；filter 自身失败时释放已分配列表。首选接受、空/all-hidden 和 mixed
V385 拒绝路径在 fail-at-zero 查询 allocator 下保持可用。没有要求消失的旧前置
分配继续造成 OOM 或保留它的副作用前缀。

第六项用 N64/V48 的单 TTC 夹具和 `checkAllAllocationFailures`，将既有
`persistent_allocator`、`snapshot_allocator` 同时注入完整 catalog 准备/发布。
不可用 lease 映射为 OOM；正常执行校验全部记录、索引16..63和合法 V47 instance
身份。清理顺序为 lease deinit → index reset → clear hooks，随后正常 retry。
这是 arena backing 和 snapshot 的物理分配失败覆盖，不宣称某个 backing alloc
恰好等于内部 `4V` 逻辑数组；独立 private helper 测试校验逻辑 visible-array OOM。

## 查询分配与准备成本

`Index.visible_catalog_indices` 恰好请求 `4V` 字节并由 snapshot arena 持有。主
family 非空且以 `.` 开头的记录排除，其他记录保留原顺序。file scan 和磁盘 cache
load 都经过 `finishIndex`；磁盘格式、版本、limits hash 保持原样。

| N / V | 候选 retained 索引字节 | 接受：基线 → 候选查询字节 | 拒绝：基线 → 候选查询字节 |
| --- | ---: | ---: | ---: |
| 64 / 64 | 256 | 0 → 0 | 0 → 0 |
| 512 / 512 | 2048 | 0 → 0 | 0 → 0 |
| 513 / 513 | 2052 | 2052 → 0 | 4104 → 2052 |
| 4096 / 4096 | 16384 | 16384 → 0 | 32768 → 16384 |
| 513 / 385 | 1540 | 2052 → 0 | 2052 → 0 |
| named TTC，4 / 4 | 16 | 0 → 0 | 未纳入拒绝场景 |

表是 API 分配契约，完整 runner 已逐样本核对 allocation/free calls、成功次数、
allocated/freed bytes、零 live bytes 和零 resize/remap。warm backing 是实际
`init.gpa`，没有使用假的不分配 allocator。cold catalog 的 page-backed arena
capacity、payload/snapshot struct、face storage、corpus setup 和 cold prepare
另列，不并入 warm 查询计时。

本机 payload struct `96 → 112`、snapshot struct `144 → 160`；这两个增量是同一
内嵌 slice 的观察，不能累加。`4V` 是逻辑请求字节，不是 arena capacity 或 RSS
的精确增量。全部sample的arena capacity在两版本间相同，说明新增逻辑数组使用
了现有capacity；短smoke仅验证report/身份协议。Cold prepare单列如下，取该catalog
所有mode/opsz样本的median，不据此声称启动提升。

| catalog | arena capacity bytes，两版本相同 | base cold prepare median ms | candidate cold prepare median ms |
| --- | ---: | ---: | ---: |
| n64 | 86916 | 1.335 | 1.322 |
| n512 | 858122 | 137.166 | 136.969 |
| n513 | 858122 | 148.465 | 143.570 |
| n4096 | 6385706 | 1718.239 | 1714.494 |
| mixed513_385 | 858122 | 167.298 | 172.551 |
| named_ttc | 7080 | 0.177 | 0.182 |

## 七轮交错 A/B：采用候选索引

共22行、每行七轮、顺序 AB/BA 交替。前五种 catalog 各含首选接受/拒绝和
opsz20/null（20行），另有合法 named TTC 的两个接受场景。每行先校准 iteration
数，再用同一 iteration 数运行冻结的两个 ReleaseFast binary。`compare.py` 从
`/usr/bin/time -l` 读取每个进程 RSS，校验精确选择、完整身份和 filter order/count。

采用条件为每行 candidate median 不超过 baseline 的102%，RSS median 不超过
baseline 的105%；另报告 `max(candidate) < min(base)` 的严格区间，不把区间重叠
改写成严格优势。完整22行、七轮交错、308个样本已完成，全部时间/RSS门禁通过，
且全部满足严格区间。最大 candidate/baseline median RSS ratio 为1.0。采用候选 visible 索引；
下面各行均通过严格区间、时间和RSS门禁。完整精度及每轮原始 report 见
[qualified](qualified.json.gz)、[runner log](qualified.log.gz) 和 [summary](summary.json)。

| catalog | filter | opsz | base median ns/query | candidate median ns/query | speedup | RSS ratio |
| --- | --- | --- | ---: | ---: | ---: | ---: |
| n64 | accept | 20 | 25.707 | 6.939 | 3.705x | 1.0000 |
| n64 | accept | null | 27.649 | 6.445 | 4.290x | 1.0000 |
| n64 | reject | 20 | 233.178 | 212.771 | 1.096x | 1.0000 |
| n64 | reject | null | 234.540 | 213.323 | 1.099x | 1.0000 |
| n512 | accept | 20 | 165.592 | 6.987 | 23.699x | 1.0000 |
| n512 | accept | null | 172.174 | 7.406 | 23.248x | 1.0000 |
| n512 | reject | 20 | 1900.586 | 1720.618 | 1.105x | 1.0000 |
| n512 | reject | null | 1910.196 | 1735.081 | 1.101x | 1.0000 |
| n513 | accept | 20 | 198.829 | 7.836 | 25.374x | 0.9942 |
| n513 | accept | null | 198.941 | 6.874 | 28.939x | 0.9942 |
| n513 | reject | 20 | 1943.744 | 1751.965 | 1.109x | 1.0000 |
| n513 | reject | null | 1940.181 | 1751.139 | 1.108x | 1.0000 |
| n4096 | accept | 20 | 4681.479 | 7.066 | 662.489x | 0.9978 |
| n4096 | accept | null | 4718.215 | 6.449 | 731.641x | 0.9978 |
| n4096 | reject | 20 | 18508.446 | 13752.288 | 1.346x | 0.9979 |
| n4096 | reject | null | 18544.250 | 13808.888 | 1.343x | 0.9979 |
| mixed513_385 | accept | 20 | 171.017 | 6.929 | 24.682x | 0.9942 |
| mixed513_385 | accept | null | 174.027 | 6.420 | 27.108x | 0.9942 |
| mixed513_385 | reject | 20 | 1494.648 | 1292.766 | 1.156x | 0.9884 |
| mixed513_385 | reject | null | 1479.260 | 1295.946 | 1.141x | 0.9884 |
| named_ttc | accept | 20 | 12.912 | 11.305 | 1.142x | 0.9924 |
| named_ttc | accept | null | 11.380 | 9.962 | 1.142x | 1.0000 |

普通 catalog 的10项接受场景为3.705–731.641x，几何平均34.034x；10项拒绝场景
为1.096–1.346x，几何平均1.157x；两项 named TTC 为约1.142x。接受场景的巨大
倍率来自本 fixture 的首选一次通过，以及消除整表索引收集/分配；它不包含真实
coverage filter IO、字体引擎、Zui延迟或行业比较，不能外推为这些路径的倍数。

计时每次调用 noinline `runQuery` 内的真实 `lease.findCatalogFaceFiltered`，包含
scalar filter trace/count 和一次预计算 full identity signature 的消费。每次重置
filter，使用 memory compiler barrier，lease acquisition/corpus准备不在计时内。
没有 resolution-cache 命中捷径。untimed audit 校验每条原始 face 与 literal
expected 身份，report 含完整 selected 字段、独立 expected checksum 和 corpus SHA。
benchmark/helper/matching source SHA 跨两版本相同，index source SHA 分版本记录，
冻结binary/source/runner SHA与全部308个sample相符。

源码与冻结 binary footprint 见 [benchmark provenance](benchmark-provenance.json)；原始 report 保留 source
SHA、literal selected identity 和 corpus SHA。归档不包含 executable 或生成 corpus。
此矩阵隔离 retained catalog query，filter 是可预测的 scalar eligibility 检查；
没有覆盖完整 cmap cache IO、shaping、raster、Zui 输入延迟或跨平台系统字体吞吐。

[offline recomputation](recompute.py) 从原始308个sample独立重算full selected identity、
canonical signature、literal filter order、expected checksum、input SHA、allocator
calls/bytes/free/zero-live、七轮AB/BA顺序、median/min/max和RSS门禁，全部通过。
[source-derived literal identities and filter order](literal-identities-and-filter-order.json.gz)
保存六组corpus的expected完整身份和22种query的有序calls；其中selected literal
identity直接来自raw report，expected corpus身份由fixture源码派生，实际每个face
由harness在计时外逐项核对。没有将派生身份冒充额外的实测字体dump。

## CPU capture 与初始证据分类

| capture | 阶段 | 可支持的结论 |
| --- | --- | --- |
| [baseline setup](profiles/baseline-setup.sample.gz) | 初始 setup，主要文件准备 | 不可用于 warm query 归因 |
| [baseline warm](profiles/baseline-warm.sample.gz) | 明确 marker 后的 warm query | 支持定位真实 query 路径；内联限制细分归因 |

两次 capture 的样本、独立 timed report、source/corpus SHA 和适用范围见
[profile assessment](profile-assessment.json)。

初始 capture 在进程启动后立即 sample，1675个主线程样本中大量落入 `readFileAlloc`
和 `openat`。与其配套的 [initial report](profiles/baseline-setup-run.json.gz) 仍记录
了完整 warm 计时（N4096 accepted，约4.527µs/query、16KiB/query），但这不能使那份
CPU sample 变成 query profile，也不能把它当七轮 A/B 的 baseline median。

随后改用明确 [phase marker](profiles/profile-phase.txt) 开始 sample：1687个主线程
样本中1656归入 `runQuery` 的主要内联行，另外26个样本落入同函数的释放附近。
配套 [warm report](profiles/baseline-warm-profile.json.gz) 为约4.822µs/query，仍为
16KiB/query。ReleaseFast 把 catalog gathering 和 matcher 等调用内联到 `runQuery`，
无法仅凭该行给出 allocator/visibility/matching 各自百分比。profile 和 A/B 均为
本机未绑核运行，样本数、符号归因及 RSS 只在对应进程和阶段内有效。

两次 report 的 benchmark source SHA 不同：初始 smoke/第一次 capture 在加入
profile marker 前，第二次及最终 A/B 使用 marker 版本。`static-archive.json`
保留每件证据的来源、阶段和解压后 SHA，不能混用旧 harness 的短 smoke 与最终矩阵。

## 归档与复现

`.gz` 以空 filename、mtime0、固定压缩级别创建，解压后逐字节对应原始日志/report。
`compare.py` 逐字节复制当前 runner，未在归档任务执行。测试、build、sample 及短
smoke 分目录保留；初始 setup capture 保留清楚的分类。初始 combined Debug 日志
被最终 coverage 重跑覆盖，compile failure 仅作文字记录，不伪造原始日志。
父任务会用最终 `source-manifest.json` 绑定所有嵌套文件。

```sh
zig build test-coverage-matching test-concurrency -Doptimize=Debug --summary all
zig build test-coverage-matching test-concurrency -Doptimize=ReleaseFast --summary all
zig build bench-catalog-matching -Doptimize=ReleaseFast
python3 docs/validation/catalog-visible-indices-2026-12-18/compare.py /tmp/fontz-catalog-20261218/base /tmp/fontz-catalog-20261218/candidate --rounds=7 --output /tmp/fontz-catalog-20261218/qualified.json
python3 docs/validation/catalog-visible-indices-2026-12-18/recompute.py docs/validation/catalog-visible-indices-2026-12-18/qualified.json.gz --summary /tmp/catalog-summary.json --identities /tmp/catalog-identities.json.gz
```

两个 benchmark binary 需先分别用基线/候选 source 构建，再冻结执行；两边使用相同
benchmark/helper/matching 源码和 SHA-addressed 真实 SFNT corpus。上述 `/tmp` 路径
是本批运行路径，归档不依赖它继续存在。后续补真实系统字体工作集、完整 coverage
filter 和 Zui/Rail 应用验证，不以局部选择优势宣称行业或整栈排名。
