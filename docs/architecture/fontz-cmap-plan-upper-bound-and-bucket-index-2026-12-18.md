# Fontz Cmap Plan Upper-Bound Search, Bucket Index, and Lazy Cache Entries

2026-12-18。`cmap-lookup-bench` warm 路径（32K ordered format 12/13 groups，
131072 queries）此前每次 `Plan.covers` 都做标准二分查找，每轮同时读取
`start` 与 `end` 两个大端 32-bit 字段，约 15 轮随机表访问；coverage cache
安装时还一次性按 `limits.entries = 64` 预留全部 entry 容量（entry 内含 plan）。

## 实现

`src/metadata/cmap_plan.zig`：

- ordered 路径改为对 group `start` 做 upper-bound 二分：每轮只读取
  `start`，找到前驱 group 后一次性读取其 `end` 与 `first_glyph` 并验证
  `start <= cp <= end`；依赖 `prepare` 已证明 group 有序且不重叠。
- 增加 272 桶（`bucket_width = 1 << 12`）的 `bucket_first` 目录；`prepare`
  在原有校验扫描中同时填充每桶首个 group index，`covers` 只在
  `[bucket_first[b]-1, bucket_first[b+1])` 范围内二分，把 32K groups 的
  搜索收敛到约 2K groups。
- `counted` 统计保持 `binary_queries` 每次查询 +1，`group_visits` 覆盖
  实际比较轮次与前驱检查；原有 `<=16` 的 warm visit 断言保持通过。

`src/metadata/coverage_cache.zig`：

- `Cache.put` 改为按需扩容 entries（1、2、4… 上限 `limits.entries`），不再
  为单条记录预分配 64 个 entry；仍保留先扩容再淘汰的顺序，OOM 时不会
  提前驱逐已有条目。

## 验证

- `zig build test --summary all`（Debug）：17/17 steps，172/172 tests passed。
- `zig build test -Doptimize=ReleaseFast --summary all`：17/17 steps，
  172/172 tests passed。
- 同二进制交错 A/B `cmap-lookup-bench --repetitions=64`（3 组交替）：
  - format 12 `warm_ns_per_query`：median `261.17 → 189.81 ns`（**1.376x**）；
    checksum `2378987732992` 一致；
  - format 13：median `258.08 → 187.80 ns`（**1.374x**）；
    checksum `2378987732992` 一致；
  - `cache_allocated_bytes`：`397383 → 394439`；`resident_bytes` 不变，
    warm allocations / file reads / opens 均为 0。
  - `probe_group_visits` 从 `[16,16,7]` 变为 `[0,0,12]`（计数反映桶内
    比较轮次；prepared warm visit 测试仍满足 `<=16`）。

原始日志与 manifest 见
[validation/fontz-cmap-plan-upper-bound-and-bucket-index-2026-12-18](../validation/fontz-cmap-plan-upper-bound-and-bucket-index-2026-12-18/README.md)。

## 尚未完成

- 后台 wrapped measurement、渐进离屏测量、Cangjie retained styled width-only
  reflow 正式发布工厂、默认应用公式图像缓存生命周期、Rail 真实桌面/web cohort
  与 ReleaseFast input-to-present 测量、仅刷新 scope 的 retained owner 清理、
  macOS 外接显示器/刷新率/HDR/窗口迁移仍待后续批次。
- Fontz 后续候选：query cache 线性 32 项查找的 hash/LRU 索引、coverage cache
  多 entry 路径匹配、持久 metadata cache 的 warm 解码、discovery startup
  benchmark 冷/热路径分析。
- 长期完成比例保持保守：L0 45–55%，L3 55–65%，DAW/DCC/AppKit 级桌面 UI 长期
  目标约 25–30%。
