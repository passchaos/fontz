import json
from pathlib import Path
import re
import statistics
import subprocess
import sys

root = Path(sys.argv[1]).resolve()
output = Path(sys.argv[2])
cases = {1: 8192, 8: 6144, 256: 4096, 32768: 2048}
selectors = (1, 16, 240)
samples = []
with output.open('x') as raw:
    for round_index in range(7):
        for count, iterations in cases.items():
            for selector_count in selectors:
                order = ('baseline', 'candidate')
                if round_index % 2:
                    order = tuple(reversed(order))
                for arm in order:
                    result = subprocess.run([
                        '/usr/bin/time', '-l', str(root / arm / 'probe'),
                        f'--iterations={iterations if selector_count != 240 else iterations // 4}',
                        f'--count={count}', f'--selectors={selector_count}',
                    ], capture_output=True, text=True, check=True)
                    data = json.loads(result.stderr.splitlines()[0])
                    assert data['quality_passed'] and data['checksum'] == data['expected_checksum']
                    assert data['count'] == count and data['selector_count'] == selector_count
                    assert data['warm_reads'] == data['warm_opens'] == data['warm_allocations'] == 0
                    row = {
                        'round': round_index, 'arm': arm, 'report': data,
                        'rss_bytes': int(re.search(r'(\d+)\s+maximum resident set size', result.stderr)[1]),
                    }
                    samples.append(row)
                    print(json.dumps(row), file=raw, flush=True)
for count in cases:
    for selector_count in selectors:
        cohort = [r for r in samples
                  if r['report']['count'] == count and r['report']['selector_count'] == selector_count]
        for key in ('checksum', 'cmap_sha256', 'allocated_bytes', 'resident_bytes', 'warm_lookup_visits'):
            assert len({json.dumps(r['report'][key]) for r in cohort}) == 1
        a = [r['report']['warm_ns_per_query'] for r in cohort if r['arm'] == 'baseline']
        b = [r['report']['warm_ns_per_query'] for r in cohort if r['arm'] == 'candidate']
        apeak = max(r['rss_bytes'] for r in cohort if r['arm']=='baseline')
        bpeak = max(r['rss_bytes'] for r in cohort if r['arm']=='candidate')
        print(count, selector_count, *(round(x,3) for x in (
            statistics.median(a), statistics.median(b),
            100 * (1-statistics.median(b)/statistics.median(a)), min(a), max(b))),
            max(b)<min(a), apeak, bpeak)
