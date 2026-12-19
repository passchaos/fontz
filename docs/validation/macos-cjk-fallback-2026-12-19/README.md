# macOS 中文/日韩回退字重与命名实例 — 2026-12-19

基线 `0e98d547b99124f52245d11194df03e0de09b2dc`。本批修复 `fontz.fallback_paths` 在 macOS 上丢失 CJK 区域/字重身份的问题，并让 named instance 身份贯穿 `Discovery` 和 Zui `FontManager`。

## 问题与修复

`PingFangUI.ttc` 是可变字体集合：face 20/21/22 分别是 SC/TC/HK，默认实例（`named_instance = 0`）是 Medium，Regular 是 `named_instance = 1`，Semibold 是 `named_instance = 6`。基线回退列表没有 HK 的 PingFang face，也完全没有 macOS CJK bold 候选；同时 `CandidatePath` 不能表达 `fvar` named instance，导致即使命中 PingFang 也落到默认 Medium 而不是 Regular。

- `CandidatePath` 增加 `named_instance: u16 = 0`，并传遍 `root.zig` / `pure_discovery.zig` 的回退候选构造和去重键。
- SC/TC/HK 常规回退加入 PingFangUI face 20/21/22 + `named_instance = 1`；粗体回退加入同 face + `named_instance = 6`，并补充 Hiragino Sans GB W6、Apple SD Gothic Neo Bold。
- macOS 旧 `cjk()` 列表移除不存在的 `/System/Library/Fonts/PingFang.ttc`。
- Zui `FontManager.RoleFallbackCandidates` 传递 named instance；`loadRenderableFontCandidate` 校验并发布 `ResolvedFontBytes.named_instance`。
- `variation_matching_tests` 的负例只断言没有命中 fixture 的 `UVS-*` face，允许真实 host CJK fallback 补齐缺失字形，避免测试依赖本机是否安装了粗体 CJK 回退路径。

## 验证

- 元数据实测（本机 `PingFangUI.ttc`）：SC face 20、TC face 21、HK face 22；Regular 为 `named_instance = 1`、Semibold 为 `named_instance = 6`；Hiragino Sans GB W6 face 2；Apple SD Gothic Neo Bold face 6。
- `zig build test -Doptimize=Debug`：23/23 steps，241/241 tests passed。
- `zig build test -Doptimize=ReleaseFast`：23/23 steps，241/241 tests passed。
- `zig build test-macos-coretext -Doptimize=Debug`：3/3 steps，4/4 tests passed（PingFang SC/TC/HK 与 Core Text 的静态/可变实例匹配对照）。

## 边界

本批只改变回退候选的身份表达和传递，不改变字体解析、shaping 或 raster 结果；仍缺真实中文文档/多字重 UI 截图像素对照、Windows/Linux 真机 CJK 粗体验证，以及同质量行业全栈 matrix。整体八库长期目标保持 active。
