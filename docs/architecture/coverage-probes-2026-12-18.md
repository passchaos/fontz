# 多 probe 字体匹配：一次定位，同一 owned entry

2026-12-18。属于八库技术栈的底层优化主线。本批只修改 Fontz，继续遵守 Iris/Lux
在其他设备优化、暂不修改的约束。上一批 UVS/strict nominal 和跨库队列见
[retained variation plan](retained-variation-plan-2026-12-18.md)。

## 问题与实际消费

`pure_discovery` 的完整 grapheme/fallback 匹配通过 `coverage_filter.Filter.accept`
校验主 probe 和其余 probes。原实现每个 probe 都从头定位 `(path, face_index)`，
最多扫描64个 cache entries，并重复 path比较。多个 combining marks/UVS 即使使用
同一字体，也承担 `O(probes × entries)` 定位成本。

## 执行与身份边界

- `Cache.coversProbes` 接收主 probe 与剩余 slice，不创建拼接数组。首次 valid
  probe 执行 generation/stamp 更新和一次 key 定位；后续复用同一 owned Entry。
- 若首次是 cold miss，则沿原 cold read/qualification/install 路径执行，安装后
  才检查最新 appended entry 的 identity。禁用、oversized 或 best-effort安装失败
  时仍逐 probe 查询，不借用即将释放的临时 bytes。
- Entry 的稳定性来自完整操作期间的既有 owner mutex、固定 generation 和不执行
  append/evict 的 entry query。maxp 的懒读取、scalar/UVS plan准备与独立state分配
  都不移动 entries。stamp rollover只原地更新值。
- 每个 valid probe 仍各自 touch/hit，并保留原顺序和短路。后续 invalid probe
  不增加计数；其前缀已经发生的IO保持。顶层 `resolveQueryWithCoverage` 继续先
  验证完整 probe集合，任一 invalid 即零IO返回空结果。
- OOM仍传播，其他IO错误仍由Filter转为false。IO重试、TTC、generation、LRU、
  bytes预算、字体/instance身份与质量语义保持。
- 单 probe 使用原 scalar/UVS入口；普通 Cache API保持其既有执行路径。Bulk
  仅复用相同的glyph/qualification规则，不让简单请求承担bulk调度成本。
- `WorkStats.cache_entry_visits` 只在明确 counted API中记录真实定位访问，单次
  API和batch都有对应计数。不能把批次的glyph work或失败probe从度量中删去。

## 验证和性能范围

专属测试比较原逐 probe reference与batch的结果、reads、hit/miss/stamp、generation、
resident bytes、entry状态，覆盖cold/warm、混合scalar/UVS、invalid/missing、maxp
IO重试、budget/disabled/OOM、首次安装/淘汰、rollover、TTC和真实文件替换后的刷新。
16 entries、5 probes的确定性门禁要求定位访问 `80 → 16`，glyph work完全相同。

Benchmark计时真实 `Filter.accept`，以不同真实路径填充缓存，目标固定尾项；
scalar/mixed、1/8/32 probes、1/16/64 entries及early/late miss分别对照。它核对
相同SFNT/cmap SHA、独立expected checksum、每probe观察与warm零IO/allocation，
并单列cold fill、first batch和preparation。表数据与实际系统字体工作集有明确区别。
完整正负例见 [validation](../validation/coverage-probes-2026-12-18/README.md)。

## 下一阶段

Fontz继续补真实系统字体/variable/named-instance/复杂grapheme cohort、可复用
catalog identity与cache cold storage；不以synthetic查询优势声称平台或行业排名。
Cangjie/Zui继续最终layout/witness、styled paint/caret/selection/IME、Rail真实工作集
与复杂UI/app shell/devtools吞吐；Imx/Ztex继续codec/数学布局和图像资源路径。
SVG/vector保持按需维护，Iris/Lux当前不纳入本地写集。

全栈的真实应用、跨平台、发布闭包与行业对照仍未闭合。长期目标继续active，整体
完成度仍保守估算15%–25%；局部门禁不证明八库整体已超过最佳实现。
