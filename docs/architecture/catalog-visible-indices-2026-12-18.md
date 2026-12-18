# Catalog 可见索引：在 snapshot 准备，在查询复用

2026-12-18。基线为 `9354d0312ed086f5e7605519c97bae7c02326c3c`。本批修改 Fontz 的
metadata index，并添加真实 SFNT/TTC 功能测试和完整 retained-lease benchmark。
验证归档见 [README](../validation/catalog-visible-indices-2026-12-18/README.md)。

## 问题和实现

原 `ReadLease.findCatalogFaceFiltered` 每次查询遍历全部 N 条 face，按主 family
过滤隐藏字体，再把可见 face 的原始索引交给 `matching.selectFiltered`。N 超过
512 时，查询先分配 `4N` 字节临时索引；即使首选 face 一次筛选就通过，也要先完成
这次分配和整表遍历。隐藏 face 也计入这次分配的 N。

`Index.visible_catalog_indices` 将这份列表移到 catalog 准备阶段。`finishIndex`
在已有的 family/PostScript 构建循环中统计可见数量 V，随后分配恰好 V 个 `u32`，
按原始 face 顺序填充。查询直接把 arena owned slice 交给既有 matcher。

可见性继续只取决于主 `face.family`：非空且首字符为 `.` 的 family 隐藏。一个
主 family 隐藏、但含可见 localized alias 的 face 仍可由该 alias 查询；它不参与
catalog fallback。主 family 可见、localized alias 隐藏的 face 仍参与 catalog。
TTC 的原始 `face_index`、1-based `named_instance`、CSS stretch/style/weight 和
opsz 排序均由原记录和原 matcher 保留。

`buildIndex` 的文件扫描和 `metadata_cache.load(Face, ...)` 都经过同一个
`finishIndex`。列表由当前 generation 重新派生，不写进磁盘 cache；cache 格式、
版本和 limits hash 保持原样。snapshot 的 arena 同时拥有 faces、名字与这份索引，
`ReadLease` 持有 snapshot 引用，reset 只移除全局 publisher 引用。筛选回调期间
发生 reset、发布新 generation 后，旧 lease 的索引和 face 继续有效，直到释放。

## 实际 Zui 消费路径

`zui-opt/src/render/font_manager.zig::resolveClusterFallback` 从 cluster 构造 nominal
或 UVS probes，以空 family、语言和字号 opsz 调用
`fontz.Discovery.resolveQueryWithCoverage`。Fontz 先验证全部 probes，使用第一个
probe 做 script routing，并保留其余 probes 的完整 coverage 约束。

`root.zig` 仅对有 probes、没有显式 PostScript 名称、且 authored family 全为空或
generic 的请求允许 catalog fallback。`pure_discovery.resolveUncachedLocked`
在 owner mutex 内取得 lease，先尝试 authored family/generic 映射，再尝试 script
hint；这些路径仍缺少 coverage proof 时，才调用 `findCatalogFaceFiltered`。
筛选继续通过 `coverage_filter.Filter` 使用该 lease 的 epoch 校验所有 probes。

选中的 face 被复制成 owned Candidate；Zui 按 path/TTC face/named instance 查询
已安装 cluster fallback，必要时读取字体并交给 Cangjie admission。查询 cache 的
命中可绕过本次 catalog 查询。本批没有测量 glyph raster、shaping、layout、帧率或
Zui 端到端输入延迟，也没有从 catalog 微测量推导这些路径的性能提升。

## 内存、错误与质量边界

列表的逻辑 retained storage 为 `4V` 字节；本机 target 上 `Index` 从 96 增至
112 字节，包含它的 snapshot 从 144 增至 160 字节。这两个 `+16` 描述同一新增
slice 在内嵌结构中的影响，不能相加当作 `+32`。arena capacity 受已有空闲空间、
增长策略和 backing allocation 粒度影响，实际 RSS 增量不能用 `4V` 直接代替。

查询临时分配遵循以下公式，R 表示首选 face 被 filter 拒绝：

| 路径 | 每次查询的索引分配字节 |
| --- | --- |
| 基线 | `N > 512 ? 4N : 0` 加上 `R && V > 512 ? 4V : 0` |
| 候选 | `R && V > 512 ? 4V : 0` |

`matching.selectFiltered` 的 eligibility 数组仍在：首选通过时零查询分配；首选
拒绝且 V 超过 512 时仍分配 `4V`，失败继续传播 `OutOfMemory`。N513/V385 的
混合 catalog 首选拒绝后也使用 matcher 的栈数组。可见性列表的准备失败属于
完整 catalog build/publication OOM；query 的旧前置分配已经消失，故不能要求
旧 OOM 的 filter 副作用前缀不变。新的 eligibility OOM 发生在一次首选筛选之后，
尚未检查其他 visible face。

功能证据比较真实 SFNT/TTC 记录上的精确选择和 filter trace；reference 重建旧
主 family 可见性与顺序，再调用实际 `matching.selectFiltered`。覆盖空/all-hidden、
localized alias、隐藏首选、opsz 同分、合法 named/TTC 身份、512/513、mixed、
disk-cache load、reset/new generation、filter OOM 和全准备阶段的物理分配失败。
完整准备 OOM 使用既有 allocator hooks 和 N64/V48 的夹具，逐个注入 arena backing
与 snapshot 失败点，先释放 lease/reset，再清除 hooks，随后正常重建。

本批以相同 face 身份、coverage proof、描述符与调用顺序作为等价质量验证。
没有修改渲染、hinting、颜色或几何，也没有引入低质量模式。该证据证明 catalog
选择语义保持；真实文档截图和完整应用吞吐仍属于后续验证范围。

## 测量范围与当前状态

功能门禁为 Debug/ReleaseFast 各 42 项 coverage matching 和 14 项 concurrency。
完整证据、初始失败记录的分类及 CPU capture 限制见验证 README。

benchmark 在计时外取得一个 lease，每次在 noinline 边界调用真实 catalog API，
包含 scalar filter 计数/顺序和预计算完整身份 signature 的消费；不使用 resolution
cache 快捷方式。fixture、source、完整选中身份、独立 expected checksum、filter
sequence、查询 allocator 和 cold arena capacity 均单独记录。查询 allocator 的
backing 是实际 `std.process.Init.gpa`，catalog 准备仍是独立 page-backed arena。

22 个场景各七轮 AB/BA 交错，覆盖 N64/N512/N513/N4096/N513-V385、首选接受/
拒绝、opsz20/null，以及两项合法 named TTC 接受场景。308 个原始样本离线重算
通过，22/22 均满足严格时间区间、median 时间及 RSS gate，最大 median RSS ratio
为1.0。采用候选索引。普通 catalog 接受场景为3.705–731.641x，拒绝场景为
1.096–1.346x，named TTC约1.142x；完整表与 raw samples 在验证 README。
这些倍率限定于 fixture 的 retained catalog API，不能外推为 UI 或字体引擎收益。

全部样本的两版本 arena capacity 相同；逻辑 `4V` 数组使用已有 capacity，不能据此
声称它无 retained 成本。Cold prepare 单列，没有以 warm 结果或容量相同推导启动
提升。源码/runner/冻结 binary SHA、完整身份、filter 顺序、查询分配与每轮顺序
均得到独立离线复核，归档包含初始 smoke/setup capture，并明确排除其采用权重。

初始 `baseline.sample` 主要采到 setup 的文件准备，不能用于 warm query 归因。
在明确 `catalog_query_phase` marker 后开始的 `baseline-warm.sample` 才覆盖 query；
ReleaseFast 内联将多数成本归入 `runQuery`，不能把该行拆成已量出的独立 allocator、
visibility 和 matching 时间。它支持继续调查 catalog 查询路径，不是行业或 UI
性能排名。下一步补真实系统字体 catalog 与 Zui/Rail 的完整工作集。
