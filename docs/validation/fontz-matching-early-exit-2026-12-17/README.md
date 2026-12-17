# Fontz Matching Early Exit 验证

对应 [架构记录](../architecture/fontz-matching-early-exit-2026-12-17.md)。
工作树基线 `77f66bbba4cbc76a1bc4ffe934ec70ad943f2260`，文件 SHA256 见
[source-manifest.json](source-manifest.json)。

## 最终门禁

| 日志 | 结果 |
| --- | --- |
| [fontz-test-debug-20261217.log.gz](fontz-test-debug-20261217.log.gz) | `zig build test` Debug：17/17 steps，172/172 tests |
| [fontz-test-releasefast-20261217.log.gz](fontz-test-releasefast-20261217.log.gz) | `zig build test -Doptimize=ReleaseFast`：17/17 steps，172/172 tests |
| [fontz-matching-ab-20261217.log.gz](fontz-matching-ab-20261217.log.gz) | 交错 A/B `bench-matching --iterations=200000` 2 组：best 351.04–393.90 → **294.81–325.36**；filtered 511.12–555.92 → **387.57–470.90**；checksum `7102490902447049152` 一致 |

## 关键断言

- `matchingStretch` 单次扫描保持 exact/below/above 的 CSS 选择优先级。
- `matchingWeight` 在 exact weight（rank 0）处提前返回；`opsz` 在 score 0 处提前返回。
- `matchingStyle` 保留 early-exit，避免大候选集上的全量扫描回归。
- `selectFiltered` 与 `findCatalogFaceFiltered` 的 512 项栈缓冲消除常见系统
  字体目录规模的临时分配；513-face 测试继续覆盖超限 allocator 路径。

## 复现

```sh
zig build test --summary all
zig build test -Doptimize=ReleaseFast --summary all
zig build bench-matching -- --iterations=200000
```
