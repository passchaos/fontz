#!/usr/bin/env python3
"""Collect serial seven-pair AB/BA runs or recompute their archived evidence."""
import argparse
import hashlib
import json
import math
from pathlib import Path
import re
import statistics
import subprocess
import time


def sha(path):
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


def save(path, value):
    Path(path).write_text(json.dumps(value, indent=2, ensure_ascii=False) + '\n')


def invariant(kind, report, row):
    keys = ('case', 'api', 'mode', 'font', 'iterations', 'size',
            'location_policy', 'metrics_cache_policy', 'nominal_codepoints',
            'nominal_glyph_ids', 'glyph_metrics', 'glyph_indices', 'checksum',
            'reference_checksum', 'complete_output_equality_passed', 'first', 'last')
    if kind == 'fontz':
        keys = ('label', 'source', 'case', 'mode', 'expected_candidate_count',
                'actual_candidate_count_min', 'actual_candidate_count_max',
                'actual_candidate_count_sum', 'aliases_in_first_physical_face',
                'named_instance_records', 'query_population', 'iterations', 'warmup',
                'checksum', 'expected_checksum', 'stats_before', 'stats_after',
                'stats_delta', 'query_stamp_delta', 'coverage_stamp_delta',
                'coverage_entry_stamps_before', 'coverage_entry_stamps_after',
                'allocator_delta', 'identity_checks_before', 'identity_checks_after',
                'first_probes', 'first_query', 'first_expected_candidates', 'max_candidates', 'probes', 'first_expected_path', 'first_expected_named_instance',
                'first_expected_opsz_score', 'first_expected_face_index',
                'all_query_signatures', 'allocator_live_bytes_after_deinit')
    return {key: row[key] for key in keys if key in row}


def recompute(root):
    manifest = json.loads((root / 'manifest.json').read_text())
    samples = json.loads((root / 'samples.json').read_text())
    kind = manifest['kind']
    row_key = 'case' if kind == 'hvar' else 'label'
    time_key = 'ns_per_complete_api' if kind == 'hvar' else 'ns_per_query'
    observations = {}
    proofs = {}
    rss = {'baseline': [], 'candidate': []}
    paired_rss = {}
    bench_sha = None
    fonts = None
    static_fonts = None
    for position, sample in enumerate(samples):
        pair = position // 2
        expected = ('baseline', 'candidate') if pair % 2 == 0 else ('candidate', 'baseline')
        assert sample['pair'] == pair and sample['variant'] == expected[position % 2]
        report_path = root / sample['report']
        log_path = root / sample['log']
        assert sha(report_path) == sample['report_sha256']
        assert sha(log_path) == sample['log_sha256']
        report = json.loads(report_path.read_text())
        expected_rows = 32 if kind == 'hvar' else 10
        assert len(report['rows']) == expected_rows
        assert len({r[row_key] for r in report['rows']}) == expected_rows
        assert all(r['iterations'] == manifest['iterations'] for r in report['rows'])
        assert report['passed'] is True
        if bench_sha is None:
            bench_sha = report['benchmark_sha256']
        assert report['benchmark_sha256'] == bench_sha
        if kind == 'fontz':
            current_fonts = [{k: v for k, v in f.items() if k not in ('path',)}
                             for f in report['source_fonts']]
            if fonts is None:
                fonts = current_fonts
            assert current_fonts == fonts
            if static_fonts is None:
                static_fonts = report['static_fallback_source_fonts']
            assert report['static_fallback_source_fonts'] == static_fonts
        rss[sample['variant']].append(sample['maximum_resident_set_size_bytes'])
        paired_rss.setdefault(pair, {})[sample['variant']] = sample['maximum_resident_set_size_bytes']
        for row in report['rows']:
            name = row[row_key]
            proof = invariant(kind, report, row)
            if kind == 'hvar':
                assert row['complete_output_equality_passed'] is True
                assert row['checksum'] == row['reference_checksum']
            else:
                assert row['checksum'] == row['expected_checksum']
                assert row['actual_candidate_count_min'] == row['actual_candidate_count_max']
            if name not in proofs:
                proofs[name] = proof
            assert proof == proofs[name], (name, 'output/work invariant mismatch')
            value = row[time_key]
            assert math.isfinite(value) and value > 0
            observations.setdefault(name, {'baseline': [], 'candidate': []})[sample['variant']].append(value)
    assert len(samples) == manifest['pairs'] * 2
    rows = []
    for name, values in observations.items():
        assert len(values['baseline']) == len(values['candidate']) == manifest['pairs']
        a, b = statistics.median(values['baseline']), statistics.median(values['candidate'])
        rows.append({'case': name, 'baseline_ns': a, 'candidate_ns': b,
                     'speedup': a / b, 'regression_pct': (b / a - 1) * 100,
                     'time_gate': b <= a * 1.02, 'median_win': b < a,
                     'strict': max(values['candidate']) < min(values['baseline']),
                     'samples_ns': values})
    a, b = statistics.median(rss['baseline']), statistics.median(rss['candidate'])
    rss_result = {'scope': 'maximum RSS of each complete process; includes parsing, reference, setup and all rows',
                  'baseline_median_bytes': a, 'candidate_median_bytes': b,
                  'median_ratio': b / a, 'median_gate': b <= a * 1.02,
                  'max_paired_gate': max(p['candidate'] / p['baseline'] for p in paired_rss.values()) <= 1.02,
                  'gate': b <= a * 1.02 and max(p['candidate'] / p['baseline'] for p in paired_rss.values()) <= 1.02,
                  'baseline_peak_bytes': max(rss['baseline']), 'candidate_peak_bytes': max(rss['candidate']),
                  'max_paired_ratio': max(p['candidate'] / p['baseline'] for p in paired_rss.values()),
                  'samples_bytes': rss}
    return {'kind': kind, 'pairs': manifest['pairs'], 'process_samples': len(samples),
            'row_observations': sum(len(v['baseline']) + len(v['candidate']) for v in observations.values()),
            'benchmark_sha256': bench_sha, 'quality_and_work_invariants': True,
            'row_count': len(rows), 'recompute_sha256': sha(__file__), 'time_gates_passed': sum(r['time_gate'] for r in rows),
            'median_wins': sum(r['median_win'] for r in rows), 'strict_wins': sum(r['strict'] for r in rows),
            'geomean_speedup': math.exp(statistics.mean(math.log(r['speedup']) for r in rows)),
            'rss': rss_result, 'rows': rows,
            'all_gates_passed': all(r['time_gate'] for r in rows) and rss_result['gate']}


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--kind', choices=('hvar', 'fontz'))
    parser.add_argument('--baseline')
    parser.add_argument('--candidate')
    parser.add_argument('--output', type=Path, required=True)
    parser.add_argument('--iterations', type=int)
    parser.add_argument('--pairs', type=int, default=7)
    parser.add_argument('--recompute', action='store_true')
    args = parser.parse_args()
    root = args.output
    if not args.recompute:
        assert args.kind and args.baseline and args.candidate and args.iterations and args.pairs >= 1
        root.mkdir(parents=True, exist_ok=True)
        assert not (root / 'samples.json').exists(), 'refuse to overwrite measured evidence'
        binaries = {v: str(Path(getattr(args, v)).resolve()) for v in ('baseline', 'candidate')}
        hashes = {v: sha(p) for v, p in binaries.items()}
        assert hashes['baseline'] != hashes['candidate']
        save(root / 'manifest.json', {'kind': args.kind, 'iterations': args.iterations,
             'pairs': args.pairs, 'binaries': binaries, 'binary_sha256': hashes,
             'runner_sha256': sha(__file__), 'order': 'AB,BA alternating; serial full processes',
             'measurement_scope': 'local unpinned macOS; row API time and whole-process RSS',
             'started_at_unix': time.time()})
        samples = []
        for pair in range(args.pairs):
            order = ('baseline', 'candidate') if pair % 2 == 0 else ('candidate', 'baseline')
            for variant in order:
                name = f'{pair:02d}-{variant}'
                report, log = root / f'{name}.json', root / f'{name}.log'
                command = ['/usr/bin/time', '-l', binaries[variant], f'--iterations={args.iterations}']
                started = time.time()
                with report.open('wb') as out, log.open('wb') as err:
                    completed = subprocess.run(command, stdout=out, stderr=err)
                assert completed.returncode == 0, (variant, pair, log.read_text()[-2000:])
                match = re.search(r'(\d+)\s+maximum resident set size', log.read_text())
                assert match
                samples.append({'pair': pair, 'variant': variant, 'argv': command,
                    'started_at_unix': started, 'finished_at_unix': time.time(),
                    'report': report.name, 'report_sha256': sha(report),
                    'log': log.name, 'log_sha256': sha(log),
                    'maximum_resident_set_size_bytes': int(match.group(1))})
                save(root / 'samples.json', samples)
                print(f'{pair + 1}/{args.pairs} {variant} completed', flush=True)
        assert all(sha(p) == hashes[v] for v, p in binaries.items())
    result = recompute(root)
    save(root / 'summary.json', result)
    print(json.dumps({k: v for k, v in result.items() if k not in ('rows', 'rss')}, indent=2))


if __name__ == '__main__':
    main()
