import json
import statistics
import sys
from collections import defaultdict
from pathlib import Path

for name in sys.argv[1:]:
    report = defaultdict(lambda: defaultdict(dict))
    for line in Path(name).read_text().splitlines():
        r = json.loads(line)
        workload = r['capacity'], r['target_slot'], r['probe_count'], r['mode'], r['case']
        report[workload][r['round']][r['arm']] = r['warm_ns_per_batch']
    assert len(report) == 8 and all(len(rounds) == 8 for rounds in report.values())
    print('| 容量 | 槽位 | probes | 模式 | 基线 ns | 候选 ns | 变化 | 候选胜出 | 严格区间 |')
    print('| ---: | ---: | ---: | --- | ---: | ---: | ---: | ---: | --- |')
    for workload, rounds in report.items():
        capacity, slot, probes, mode, case = workload
        a, b = ([rounds[i][arm] for i in range(8)] for arm in ('baseline', 'candidate'))
        base, after = statistics.median(a), statistics.median(b)
        change = 100 * (after / base - 1)
        wins = sum(y < x for x, y in zip(a, b))
        separation = '通过' if max(b) < min(a) else '未通过'
        print(f'| {capacity} | {slot} | {probes} | {mode}/{case} | {base:.3f} | {after:.3f} | {change:+.2f}% | {wins}/8 | {separation} |')
    print()
