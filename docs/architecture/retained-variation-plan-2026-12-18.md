# Retained UVS 与严格 nominal 查询

2026-12-18。属于 lux/iris/cangjie/fontz/imx/zsvg/ztex/zui 八库的底层优化主线。
八库归属与前一批 Cangjie 查询证据见
[stack checkpoint](../../../cangjie/docs/architecture/ui-stack-low-level-review-2026-12-18.md)。

用户本轮确认：Iris/Lux 正在其他设备上优化，暂时不修改这两个库。本批写集仅在
Fontz；后续先推进 Cangjie、Imx、Ztex 和 Zui 的底层/消费路径。旧检查点中的
Iris/Lux 代码任务暂停纳入本地批次，后续在允许时消费其已发布契约并验证集成。

## 成本与归属

真实路径是 `coverage_filter` → `coverage_cache.Cache.coversVariationSequence`
→ immutable owned cmap。原 warm 查找每次扫描 encoding/selector directory，
完整验证 selected selector 的 default/nondefault lists 和 disjointness，再查询
nominal glyph。字体发现继续归 Fontz，glyph/shaping/文本几何归 Cangjie；renderer
和 UI 不拥有新的 font coverage 引擎。

Fontz 与 Cangjie 的证明范围不同：Fontz 只验证被请求 selector 的 payload。
提前把全部 selector 的 payload 全局判坏会改变其他有效 selector 的结果。因此
新计划验证完整 header/directory，按 selector 首次访问验证 payload 并分别缓存
valid/invalid。合法未命中仍是 valid row；坏 sibling 保持隔离。相同 immutable
table、相同 payload offsets 和 maxp 可以共享最近的完整 payload proof。

## 最终设计

- `cmap_variation` 提供 header 与 checked row 的唯一验证逻辑；纯文件/byte-table
  API 继续完整验证，retained plan 只在已有 proof 上使用有序查找。
- `cmap_variation_plan.Plan` 用 256 个 Unicode selector 槽、valid/invalid bitset
  和最近 payload tuple。Warm 不重复验证 directory/lists，查找是有界二分。
- `cmap_plan.StrictNominalPlan` 只保留严格选中的 subtable、声明长度、group count
  和状态，大小 20B。与 scalar 共用排序/glyph 算术；strict 不携带 2176 个 bucket。
  有序 4/12/13 采用二分，0/6 直接查询；不满足排序证明时对同一 strict selected
  保留原 first-match fallback。0/4/6/12/13 的 maxp 仅检查 requested glyph，
  2/8/10 仍由 owner 完整 qualify context。
- `VariationState` 将 mapping 和 20B nominal 计划放在同一 allocation。首次
  Default UVS 只计算 nominal metadata，不做第二次 allocation。Nominal 保持
  Unicode identity、declared bounds、zero/overflow 和 requested glyph 上界。
- Cache 按 `(path, face_index, generation)` 拥有 immutable bytes 和计划；maxp IO
  失败仍重试，成功前不建立 proof。新增 allocation 按同一 byte limit 计费；预算
  或 OOM 不安装计划时仍查询原路径，不把成功的 glyph 变成缺失。
- LRU/refresh/clear 一次释放 owned state 与 bytes。普通 scalar 路径不创建 UVS
  state，原 scalar plan 与 selector policy 保持独立。
- glyph kernel 按编译期消费类型返回 scalar 的 `bool` 或 strict nominal 的实际
  glyph，保留一份算术。冷 IO/qualification/installation 和大型 scalar prepare
  使用明确的独立调用边界；warm 不承担其大栈帧。Entry 生命周期方法借用指针，
  避免按值传递大型 scalar plan。

## 验证与成本边界

定向门禁覆盖独立 mapping 期望、selector 隔离/共享、无效尾项、TTC/generation、
maxp IO 重试、预算/OOM、LRU 的准确 resident bytes、strict length/preference、
per-cp maxp、无序 fallback 和 numeric context。Counted fallback 仍报告完整
directory、validation 和 nominal work；不能用零计数掩盖预算回退。

性能用同一 benchmark 源码、同一完整 SFNT/cmap、独立 expected checksum，比较
真实 Cache 查找。Cold、首次 selector/default preparation、全部 probe warmup、
steady 分列；warm 同时检查无 IO/allocation 和无重复 directory/list validation。
另保留原 scalar benchmark 的 0/4/6/12/13 控制组。

UVS 成本隔离矩阵使用一个合法 constant-glyph format13 nominal group，不把它
表述为完整大字体 nominal、平台 font fallback、窗口 FPS 或行业排名。质量证据
是精确 coverage/font selection 等价与已有完整 grapheme matching 回归。本批不
改变 raster/hinting/颜色和布局。结果与原始证据见
[validation](../validation/retained-uvs-2026-12-18/README.md)。

## 后续能力与终点

1. Fontz：真实系统字体/variable/named-instance/完整 grapheme UVS cohort、满
   coverage cache 的多 probe 查找、默认 scalar plan 的 cold storage 与内存治理。
2. Cangjie/Zui：最终 layout/revision/witness、styled paint/caret/selection/IME 和
   font lease 契约；用 Rail 的真实多语种/富文本工作集测输入到呈现的 P95/P99。
3. Imx/Ztex：codec、公式 layout/snapshot 和真实 image/resource 路径，保持 byte/
   geometry/像素质量与资源失败语义。
4. Zui：默认增量执行、复杂控件/workspace/app shell/devtools、真实 UI 吞吐；
   Accessibility 随相关功能保持基础验收，SVG/vector 继续按需维护。
5. 同质量行业对照、发布闭包与 Linux/Windows/Web/mobile 运行证据仍需继续。
   Iris/Lux 当前由其他设备优化，遵守本轮不修改的约束。

长期目标继续 active；局部性能门禁不能证明八库整体已超越最佳实现。按当前可验证
能力和未闭合的真实应用/行业/平台矩阵，整体完成度仍保守估算 15%–25%。
