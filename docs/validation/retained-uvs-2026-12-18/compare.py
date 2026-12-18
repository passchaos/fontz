#!/usr/bin/env python3
"""Interleave prebuilt Fontz cache benchmarks and preserve every observation."""
import argparse
import hashlib
import json
from pathlib import Path
import statistics
import subprocess

parser = argparse.ArgumentParser()
parser.add_argument("base")
parser.add_argument("candidate")
parser.add_argument("--mode", choices=("uvs", "scalar"), default="uvs")
parser.add_argument("--rounds", type=int, default=7)
parser.add_argument("--scalar-repetitions", type=int, default=128)
parser.add_argument("--output", required=True)
args = parser.parse_args()
if args.rounds < 3:
    parser.error("at least three interleaved rounds are required")
if args.scalar_repetitions <= 0:
    parser.error("scalar repetitions must be positive")

samples = []
cohorts = [(n, s) for n in (1, 8, 256, 32768) for s in (1, 16, 240)] if args.mode == "uvs" else [(0, 0)]
for count, selectors in cohorts:
    iterations = 256 if count <= 8 else 32 if count <= 256 else 2
    flags = [f"--iterations={iterations}", f"--count={count}", f"--selectors={selectors}"] if args.mode == "uvs" else [f"--repetitions={args.scalar_repetitions}"]
    for round_index in range(args.rounds):
        order = ("base", "candidate") if round_index % 2 == 0 else ("candidate", "base")
        for label in order:
            completed = subprocess.run([getattr(args, label), *flags], text=True, capture_output=True, check=True)
            rows = [json.loads(line) for line in (completed.stdout + completed.stderr).splitlines() if line.startswith("{")]
            if len(rows) != (1 if args.mode == "uvs" else 5):
                raise RuntimeError("incomplete benchmark output")
            for row in rows:
                if args.mode == "scalar" and "font_sha256" not in row:
                    # Existing compact-format controls omit payload identity;
                    # their generated files remain after this serial process.
                    row["font_sha256"] = hashlib.sha256(Path(row["path"]).read_bytes()).hexdigest()
                    row["payload_hash_source"] = "generated SFNT after the same serial benchmark process"
                if row["warm_reads"] or row["warm_opens"] or row["warm_allocations"]:
                    raise RuntimeError("warm cache performs IO or allocation")
                if args.mode == "uvs":
                    if row["checksum"] != row["expected_checksum"] or not row["quality_passed"]:
                        raise RuntimeError("independent UVS expected checksum failed")
                    if label == "candidate" and (row["warm_validation_visits"] or row["warm_selector_visits"]):
                        raise RuntimeError("warm UVS proof revalidates tables")
                samples.append(dict(round=round_index, variant=label, report=row))
    print(f"completed {args.mode} cohort {count}/{selectors}", flush=True)

def key(row):
    return (row["count"], row["selector_count"]) if args.mode == "uvs" else (row["format"],)

cases = []
for cohort_key in sorted({key(s["report"]) for s in samples}):
    cohort = [s for s in samples if key(s["report"]) == cohort_key]
    for field in ("checksum", "font_sha256"):
        if len({s["report"][field] for s in cohort}) != 1:
            raise RuntimeError(f"cross-binary {field} differs")
    if args.mode == "uvs" and len({s["report"]["cmap_sha256"] for s in cohort}) != 1:
        raise RuntimeError("cross-binary cmap payload differs")
    variants = {label: [s["report"] for s in cohort if s["variant"] == label] for label in ("base", "candidate")}
    old = [r["warm_ns_per_query"] for r in variants["base"]]
    new = [r["warm_ns_per_query"] for r in variants["candidate"]]
    case = dict(key=cohort_key, base_min=min(old), base_max=max(old), base_median=statistics.median(old),
                candidate_min=min(new), candidate_max=max(new), candidate_median=statistics.median(new),
                speedup=statistics.median(old) / statistics.median(new),
                every_candidate_beats_every_base=max(new) < min(old), checksum=cohort[0]["report"]["checksum"])
    for field in ("cold_ns", "preparation_ns", "warmup_ns", "allocated_bytes", "resident_bytes", "entry_size", "alloc"):
        if field in cohort[0]["report"]:
            case[field] = {label: statistics.median([r[field] for r in rows]) for label, rows in variants.items()}
    cases.append(case)
    print(json.dumps(case), flush=True)

report = dict(mode=args.mode, rounds=args.rounds, semantics_passed=True,
              strict_performance_passed=all(c["every_candidate_beats_every_base"] for c in cases),
              binaries={label: dict(path=getattr(args, label), sha256=hashlib.sha256(Path(getattr(args, label)).read_bytes()).hexdigest())
                        for label in ("base", "candidate")}, cases=cases, samples=samples)
Path(args.output).write_text(json.dumps(report, indent=2) + "\n")
