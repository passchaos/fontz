#!/usr/bin/env python3
"""Compare complete Filter.accept batches with identical fonts and probes."""
import argparse
import hashlib
import json
from pathlib import Path
import statistics
import subprocess

parser = argparse.ArgumentParser()
parser.add_argument("base")
parser.add_argument("candidate")
parser.add_argument("--rounds", type=int, default=7)
parser.add_argument("--iterations", type=int, default=100000)
parser.add_argument("--output", required=True)
args = parser.parse_args()
if args.rounds < 3 or args.iterations <= 0:
    parser.error("at least three rounds and positive iterations are required")

cohorts = [(1, 1, "mixed", "pass"), (64, 1, "mixed", "pass"),
           (1, 32, "mixed", "pass"), (16, 8, "mixed", "pass"),
           (16, 32, "mixed", "pass"), (64, 8, "mixed", "pass"),
           (64, 32, "mixed", "pass"), (64, 32, "scalar", "pass"),
           (64, 32, "mixed", "early_miss"), (64, 32, "mixed", "late_miss")]
samples = []
cases = []
for capacity, probes, mode, case in cohorts:
    cohort = []
    flags = [f"--iterations={args.iterations}", f"--capacity={capacity}", f"--probes={probes}", f"--mode={mode}", f"--case={case}"]
    for round_index in range(args.rounds):
        order = ("base", "candidate") if round_index % 2 == 0 else ("candidate", "base")
        for label in order:
            process = subprocess.run([getattr(args, label), *flags], text=True, capture_output=True, check=True)
            lines = [line for line in (process.stdout + process.stderr).splitlines() if line.startswith("{")]
            if len(lines) != 1:
                raise RuntimeError("incomplete benchmark output")
            row = json.loads(lines[0])
            if not row["quality_passed"] or row["checksum"] != row["expected_checksum"]:
                raise RuntimeError("independent expected checksum failed")
            for field in ("file_opens", "read_calls", "allocations", "misses"):
                if row["warm"][field]:
                    raise RuntimeError("warm batch performs IO/allocation or misses cache")
            expected_queries = row["executed_probes_per_batch"] * args.iterations
            if row["warm"]["hits"] != expected_queries or row["warm"]["stamp"] != expected_queries:
                raise RuntimeError("per-probe observations differ")
            if label == "candidate" and row["cache_entry_visits_per_counted_batch"] != capacity:
                raise RuntimeError("batch performs more than one cache lookup")
            sample = dict(round=round_index, variant=label, report=row)
            cohort.append(sample)
            samples.append(sample)
    for field in ("font_sha256", "cmap_sha256", "checksum", "resident_bytes", "entry_size"):
        if len({s["report"][field] for s in cohort}) != 1:
            raise RuntimeError(f"cross-binary {field} differs")
    variants = {label: [s["report"] for s in cohort if s["variant"] == label] for label in ("base", "candidate")}
    old = [r["warm_ns_per_batch"] for r in variants["base"]]
    new = [r["warm_ns_per_batch"] for r in variants["candidate"]]
    result = dict(capacity=capacity, probes=probes, mode=mode, case=case,
                  base_min=min(old), base_max=max(old), base_median=statistics.median(old),
                  candidate_min=min(new), candidate_max=max(new), candidate_median=statistics.median(new),
                  speedup=statistics.median(old) / statistics.median(new),
                  every_candidate_beats_every_base=max(new) < min(old), checksum=cohort[0]["report"]["checksum"])
    for field in ("cold_fill_ns", "first_batch_ns", "preparation_ns", "resident_bytes"):
        result[field] = {label: statistics.median([r[field] for r in rows]) for label, rows in variants.items()}
    cases.append(result)
    print(json.dumps(result), flush=True)

report = dict(rounds=args.rounds, iterations=args.iterations, semantics_passed=True,
              strict_performance_passed=all(c["every_candidate_beats_every_base"] for c in cases), cases=cases, samples=samples,
              binaries={label: dict(path=getattr(args, label), sha256=hashlib.sha256(Path(getattr(args, label)).read_bytes()).hexdigest())
                        for label in ("base", "candidate")})
Path(args.output).write_text(json.dumps(report, indent=2) + "\n")
