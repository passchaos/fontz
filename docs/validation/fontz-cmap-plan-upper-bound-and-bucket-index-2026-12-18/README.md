# Fontz Cmap Plan Upper-Bound and Bucket Index 验证

对应 [架构记录](../../architecture/fontz-cmap-plan-upper-bound-and-bucket-index-2026-12-18.md)。
工作树基线 `016ade5792c21d55f710677a1045270049dca980`，文件 SHA256 见
[source-manifest.json](source-manifest.json)。

## 最终门禁

| 日志 | 结果 |
| --- | --- |
| [fontz-tests-debug-20261218.log.gz](fontz-tests-debug-20261218.log.gz) | `zig build test --summary all` Debug：17/17 steps，172/172 tests passed |
| [fontz-tests-release-20261218.log.gz](fontz-tests-release-20261218.log.gz) | `zig build test -Doptimize=ReleaseFast --summary all`：17/17 steps，172/172 tests passed |

## 性能 A/B

| 日志 | 结果 |
| --- | --- |
| [fontz-cmap-ab-20261218.log.gz](fontz-cmap-ab-20261218.log.gz) | 交错 3 组 `cmap-lookup-bench --repetitions=64`：format 12 warm_ns_per_query median 261.17 → 189.81（1.376x）；format 13 258.08 → 187.80（1.374x）；checksum `2378987732992` 一致；cache_allocated_bytes 397383 → 394439，resident_bytes 不变，warm allocations/reads/opens 为 0 |

## 关键断言

- ordered plan 的 upper-bound 搜索依赖 `prepare` 对 `start <= end` 与
  `start > previous_end` 的完整校验；unsorted/overlapping/reversed groups 仍
  走 fallback 线性语义，既有 prepared 测试全部通过。
- bucket 目录在原有校验扫描中填充，不增加额外表遍历；counted work 统计与
  `<=16` visit 断言保持通过。
- `Cache.put` 按需扩容 entries，OOM 语义仍为先扩容后淘汰，不提前驱逐。
- A/B 中 checksum 与 warm I/O/allocation 统计一致。

## 复现

```sh
zig build test --summary all
zig build test -Doptimize=ReleaseFast --summary all
zig build bench-cmap
./zig-out/bin/cmap-lookup-bench --repetitions=64
```
