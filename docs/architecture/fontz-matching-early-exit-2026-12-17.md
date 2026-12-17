# Fontz CSS Matching Early Exits and Fallback Stack Buffers

2026-12-17。`matching.selectBestFace` 在 CSS face 选择中按 stretch → style →
weight 顺序扫描候选列表；`matchingWeight` 即使已经遇到 exact weight（rank 0）
仍会继续扫描剩余候选，`opsz` 命中精确 default（score 0）也同样不会提前结束。
`findCatalogFaceFiltered` 与 `selectFiltered` 对每个 catalog fallback 查询都按
全部 faces 长度分配临时 `u32` 列表（系统目录约 398 faces），增加每次查询的
分配与清理开销。

## 实现

`src/metadata/matching.zig`：

- `matchingStretch` 合并为单次扫描：记录是否 exact、最近 below、最近 above，
  保持原有 CSS 规则（requested <= 100 优先 below 再 above；> 100 优先 above
  再 below），exact 仍立即返回。
- `matchingWeight` 在 `weightRank == 0`（exact weight）时立即返回该 weight，
  保持原有“首个 exact weight 获胜”语义。
- `selectBestFace` 的 opsz 分支在 `opszScore == 0` 时立即返回当前 face。
- `matchingStyle` 保留原有按 preference 顺序的 early-exit 扫描（曾尝试全量
  位图扫描，实测在 512 faces 上退化约 30%，已回退）。
- `selectFiltered` 的 eligible 栈缓冲从 64 扩到 512，覆盖常见系统字体目录
  规模，超过 512 时仍走 allocator。

`src/metadata/index.zig`：

- `findCatalogFaceFiltered` 使用 512 项栈缓冲收集可见 faces 索引，超过 512
  时回退 allocator，避免每次 catalog fallback 查询分配整表索引数组。

`src/coverage_matching_tests.zig`：

- 更新 `coverage matching OOM frees large eligibility lists on filter errors`
  为 513 faces，继续覆盖超过栈缓冲后的分配失败与释放路径。

`src/matching_bench.zig` 与 `build.zig`：

- 新增 `bench-matching`：512 synthetic faces，测量 `selectBestFace` 与
  拒绝 preferred 后的 `selectFiltered` fallback 路径，校验 checksum。

## 验证

- `zig build test`（Debug）：17/17 steps，172/172 tests passed。
- `zig build test -Doptimize=ReleaseFast`：17/17 steps，172/172 tests passed。
- 同二进制交错 A/B `bench-matching --iterations=200000`（2 组）：
  - `best_ns_per_iter`：351.04–393.90 → **294.81–325.36**（约 13–18% 降低）；
  - `filtered_ns_per_iter`：511.12–555.92 → **387.57–470.90**（约 20–25% 降低）；
  - checksum `7102490902447049152` 一致，`quality_passed=true`、`passed=true`。
- 原始日志与 manifest 见
  [validation/fontz-matching-early-exit-2026-12-17](../validation/fontz-matching-early-exit-2026-12-17/README.md)。

## 尚未完成

- 后台 wrapped measurement、渐进离屏测量、Cangjie retained styled width-only
  reflow 正式发布工厂、默认应用公式图像缓存生命周期、Rail 真实桌面/web cohort
  与 ReleaseFast input-to-present 测量、仅刷新 scope 的 retained owner 清理、
  macOS 外接显示器/刷新率/HDR/窗口迁移仍待后续批次。
- Fontz 后续候选：query cache 线性 32 项查找的 hash/LRU 索引、coverage cache
  路径匹配、持久 metadata cache 的 warm 解码。
- 长期完成比例保持保守：L0 45–55%，L3 55–65%，DAW/DCC/AppKit 级桌面 UI 长期
  目标约 25–30%。
