# Named-alias coverage memo：不采用候选

2026-12-19，Fontz，Apple M5 Pro / macOS / Zig 0.16.0 ReleaseFast。
最终七轮 AB/BA 交错为 **14 个完整进程、140 行观察、10 个场景**。
质量/工作观察一致，RSS 门禁全部通过，但时间门禁仅 **5/10** 通过；仅两项
median/严格区间胜出。决定 **不采用** resolve-local named-alias memo 候选。
五个失败场景完整保留，不以 late-miss 的收益或几何平均抵消回退。

源码、binary、实际字体和静态 fallback 身份见 root 提供的
[source manifest](source-manifest.json)。归档只含源码、diff、JSON、日志与脚本，
不含 executable、build cache、fonts 或 corpus。Canonical production 由 root 保持
原有 baseline 字节；本档案中的 candidate patch 是负例证据，未请求应用。

## 完整 API 与输入范围

计时实际 `fontz.Discovery.resolveQueryWithCoverage`、完整 candidate 观察和
`Resolution.deinit`，使用正常 process allocator。它包含完整 family/script/catalog
匹配、query cache 和 production static fallback；不是跳过公共 API 的 glyph 微循环。
query cache turnover 持续循环33个 descriptor，超过实际32项cache；warm-hit控制
使用population1。一次计时含完整公开query，index/corpus准备在计时外。

候选限制为8，含义是上限。实际每次返回 **2–3** 个候选，完整有序 metadata 与
静态 fallback 候选都按独立 expected 身份核对，不能把限制8写成始终返回8个字体。
Portable corpus 含合法 checksummed SFNT，alias64为default+63个实际fvar records；
真实SFNS第一physical face含 **369** aliases（default+368 named instances）。
本组8个probes主要是ASCII序列加Devanagari scalar，selector均为null。它验证多probe覆盖压力；真实complex grapheme、UVS与shaping矩阵仍需另行验收。
其余真实字体、完整路径/TTC face/named instance/属性、cmap与文件SHA及静态fallback
输入全部保留在raw report。字体没有复制进归档。

计时前后独立核对全套ordered candidate identities、所有8个probe、CSS/named
选择、checksum、shared retain/release。14份report的DiscoveryStats、allocator
calls/bytes/live、query/coverage stamps、每个retained entry stamp、coverage opens/
reads/bytes完全一致。Coverage IO计数只覆盖cmap相关读取；完整API仍会执行静态
fallback路径access检查，不能将这些检查写成零系统调用。

本benchmark没有从未公开的glyph-loop计数重建性能。额外counted Memo API的
scalar/UVS work省略由独立功能测试验证，不能冒充完整DiscoveryStats中的字段。
未测 shaping、glyph raster、pixel、FPS、UI输入延迟或行业实现对照。

## 七轮结果与拒绝理由

每个进程各场景100,000次完整query；同一场景两版本iteration、输入和观察一致。
时间门禁为candidate median不超过baseline的102%。严格区间要求
`max(candidate) < min(baseline)`。完整原始样本见
[manifest](qualified/manifest.json.gz)、[samples](qualified/samples.json.gz)、
[summary](qualified/summary.json.gz)；每份report和对应`time -l`日志在qualified目录。

| case | baseline ns/query | candidate ns/query | speedup | 回退百分比 | 时间门禁 | 严格区间 |
| --- | ---: | ---: | ---: | ---: | --- | --- |
| alias64-late | 3600.201 | 2778.461 | 1.296x | -22.825% | pass | pass |
| alias64-primary | 2335.588 | 2633.555 | 0.887x | +12.758% | fail | overlap |
| alias64-pass | 1652.463 | 1688.014 | 0.979x | +2.151% | fail | overlap |
| alias1-late | 1524.737 | 1582.623 | 0.963x | +3.796% | fail | overlap |
| static-late | 1547.633 | 1602.093 | 0.966x | +3.519% | fail | overlap |
| alias64-warm-hit | 41.886 | 42.184 | 0.993x | +0.712% | pass | overlap |
| SFNS-late | 99850.054 | 20229.259 | 4.936x | -79.740% | pass | pass |
| SFNS-primary | 10524.692 | 14489.704 | 0.726x | +37.673% | fail | overlap |
| SFNS-pass | 2136.955 | 2170.607 | 0.984x | +1.575% | pass | overlap |
| NotoDeva-warm-hit | 44.512 | 44.910 | 0.991x | +0.895% | pass | overlap |

五项失败：alias64-primary **+12.758%**、alias64-pass **+2.151%**、alias1-late
**+3.796%**、static-late **+3.519%**、SFNS-primary **+37.673%**。
两项严格胜出是alias64-late **1.296x** 和SFNS-late **4.936x**。
SFNS-pass及两个warm-hit控制虽在+2%以内，median仍略慢，不能标成加速。
十场景几何平均1.138x也不能替代逐场景门禁，因此没有采用候选或继续提出新variant。

RSS是整个进程的maximum RSS，包含解析、reference、setup与全部场景；不是单个
query的resident分配。baseline/candidate median分别为104,153,088与104,103,936字节，
median ratio **0.999528**；最大paired ratio **1.000315**，median与paired +2%门禁
全部通过。这一观察没有推导出逐query内存优化结论。

## Memo proof 与修复反例

候选保留所有CSS instances，只在同一resolve里复用完整probe set的实际覆盖结果。
Memo为局部inline storage，复制至多64个完整有序probe值；更大集合走原路径。
它不保存跨accept的裸Entry/table指针，用cache owner、epoch/generation、stamp、
owned key/slot及table地址整数/长度重验持有证明。期间clear、另一个query、eviction/
reallocation或不同TTC face使proof失效。重新执行真实key lookup并重放原shortcircuit
前缀的touch/hits/LRU；首次arming多一次真实entry扫描，counted entry_visits如实记录。

IO/OOM、未installed table、disabled/oversized原路径、未完成的lazy maxp/nominal/
UVS proof不memo。相同输入上的实际false只在cache仍持有稳定table且这些前提成立时
复用，不能把所有cache false概括为持久负缓存。

收尾发现并修复一个可信反例：首次probe A从A..Z表读出true，owned-path安装分配
失败时同步把文件替换为B..Z；后续probe B重新读取并安装新表，首batch `[A,B]`
依旧返回true。最终持有B..Z并不能证明A也来自这个table。旧的结束后capture若保存
true，下一alias会错误命中，原driver此时应因缺A返回false。

最小保守修复是：**只要本batch发生任何coverage miss，就不capture**，包括cold
成功安装。proof已在driver前清空；下一alias完整warm查询才可arming，之后再replay。
修复见 [proof diff](sources/proof-fix.patch.gz) 和
[12项测试源码](sources/candidate/src/metadata/coverage_alias_tests.zig.gz)。新回归用真实
文件替换和仅首次owned-path allocation失败证明cold无proof、warm拒绝再arm、第三次
replay拒绝。保存的[pre-fix源码](sources/reconstructed-pre-proof-fix-coverage_cache.zig.gz)
是从最终源码精确移除3行guard重建，SHA与此前冻结版本相同；明确标为重建材料，
不是额外测量的variant。

## 两阶段功能门禁

| 范围 | Debug | ReleaseFast | 证据 |
| --- | --- | --- | --- |
| proof修复前的广泛检查 | 78/78 | 78/78 | [D](logs/pre-proof-fix-final-tests-Debug.log.gz)、[RF](logs/pre-proof-fix-final-tests-ReleaseFast.log.gz) |
| proof修复后alias专项 | 15/15 | 15/15 | [D](logs/proof-fix-Debug.log.gz)、[RF](logs/proof-fix-ReleaseFast.log.gz) |

旧78项范围为alias step14（11项named测试及支持test blocks）、coverage-matching42、
coverage-probes8、concurrency14；它不包含新增第12项cold-proof回归。
修复后15项为12项named alias测试及支持test blocks。两阶段日志分别归档，不将
旧78项写成新源码的79项全通过。Root的canonical恢复build与[main smoke](canonical/main-smoke.json.gz)已经通过，
[build日志](canonical/main-build.log.gz)另存canonical目录。Main smoke的10个场景与
frozen baseline的12项source SHA一致，完整身份/Stats/allocator/stamps/IO相同，
`counted_memo_cache_api_available=false`。这些恢复检查验证baseline状态，不是
candidate采用验证。

新测试涵盖实际64 named instances与8 probes、CSS/opsz/精确named/TTC身份、false
shortcircuit、epoch/clear/intervening query、eviction/reallocation/rollover、ordered/
duplicate/mutated probes、64/65边界、文件及lazy maxp IO重试、budget/disabled/OOM、
UVS plan重试，以及上述cold混表反例。未运行默认全量test。

## 压缩归档与离线复核

所有raw JSON，包括qualified manifest/samples/summary，均以`.gz`保存。gzip使用
空filename、mtime0、level9；[archive inventory](archive-manifest.json)保存压缩文件
及解压后原始bytes/SHA。完整source patch与冻结benchmark source也压缩归档；
benchmark SHA为`019f8bd3c311da7fe4f5ab52e8f6a958e06b6866307492b2f0832fce7fd9d2ae`。

[scripts/compare_fontz.py](scripts/compare_fontz.py)逐字复制实际测量runner，SHA为
`9077d117cbc0dd8c2301943666ec506e6d9b0a7a54648b8fbb596b05a9762966`，没有改动。
[offline wrapper](scripts/check_archive.py)只解压到临时目录并调用该runner的
`--recompute`分支：复核raw report/log SHA、七轮AB/BA顺序、完整身份/输入/work
invariants、median/strict/time/RSS和summary。它不运行benchmark binary，不需要
字体/corpus/cache存在，也不读取旧/tmp半份结果。

```sh
python3 docs/validation/discovery-alias-coverage-2026-12-19/scripts/check_archive.py
```

baseline-only10k pilot和8次iteration smoke另存pilot/smoke目录，全部作为协议/
identity检查资料；它们不替代七轮数据或改变最终拒绝结论。源码commit、14份报告的source closure、
两份binary和真实font/static-fallback绑定由root的source manifest负责；root已核验
14项source closure及9份source fonts、6项static fallback记录的原始bytes。
