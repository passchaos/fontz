#!/usr/bin/env python3
"""Serialize real Fontz A/B samples and validate the recorded evidence.

Run: compare.py BASE CANDIDATE --rounds=7 --iterations=1000000 --output=run.json
Recompute: compare.py --recompute=pilot.json --output=recomputed.json
Recompute never executes binaries. Old archives without raw process output
remain usable for analysis, with raw_evidence_complete=false. The source
closure gate covers the five SHA fields actually recorded by the benchmark;
it does not attest to unrecorded transitive source files or whole-UI results.
"""

import argparse
import hashlib
import json
import math
import re
import statistics
import subprocess
from pathlib import Path

FINAL_ROUNDS = 7
REGRESSION_LIMIT = 1.02
FONT_SHA = "11fa517464dbd568e855e449650a9004d1072c4a54ac1845aaafc462c0652b64"
SOURCE_KEYS = {"benchmark", "query_cache", "root", "pure_discovery", "types"}
EXPECTED_ROWS = tuple(
    [(case, capacity, mode, probes)
     for case, probes in (("single", 1), ("grapheme", 2))
     for capacity, modes in ((1, ("hit-first", "hit-last")),
                             (32, ("hit-first", "hit-last", "mixed", "turnover")))
     for mode in modes]
    + [("family-only", 1, "hit-first", 1), ("family-only", 32, "hit-last", 1)]
)
EXPECTED_QUALITY = {
    "font_sha_and_bytes_verified": True,
    "single_real_catalog_verified": True,
    "every_descriptor_identity_verified_before_timing": True,
    "all_probes_covered_by_real_cmap": True,
    "shared_retain_release_and_eviction_verified": True,
    "ambient_fallback_candidates_admitted": False,
    "warm_file_io": False,
}
STATS_KEYS = {
    "generation", "cache_hits", "cache_misses", "cache_entries",
    "coverage_cache_hits", "coverage_cache_misses", "coverage_cache_entries",
    "coverage_cache_bytes", "coverage_file_opens", "coverage_read_calls",
    "coverage_bytes_read",
}
ALLOCATOR_KEYS = {
    "alloc_calls", "resize_calls", "remap_calls", "free_calls",
    "successful_allocations", "successful_resizes", "successful_remaps",
    "allocated_bytes", "freed_bytes", "live_bytes_change",
    "peak_additional_live_bytes",
}
ROW_TIMING_KEYS = {"warm_ns", "ns_per_query"}
RSS_PATTERN = re.compile(r"(\d+)\s+maximum resident set size")


def require(condition, message):
    if not condition:
        raise ValueError(message)


def positive_int(value, name, zero=False):
    require(type(value) is int and value >= (0 if zero else 1), name + " invalid integer")


def sha256(path):
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


def digest(value, name):
    require(isinstance(value, str) and re.fullmatch(r"[0-9a-f]{64}", value) is not None,
            name + " invalid SHA-256")


def row_key(row):
    return tuple(row[k] for k in ("case", "capacity", "mode", "probe_count"))


def expected_sequence(rounds):
    return [(rnd, variant) for rnd in range(rounds)
            for variant in (("base", "candidate") if rnd % 2 == 0 else ("candidate", "base"))]


def stable_report(report):
    """Only run-local corpus creation and intentional cache SHA may differ."""
    stable = {k: v for k, v in report.items() if k not in {"rows", "source_sha256", "font"}}
    stable["font"] = {k: v for k, v in report["font"].items() if k != "copied_this_run"}
    stable["source_sha256"] = {k: v for k, v in report["source_sha256"].items() if k != "query_cache"}
    return stable


def validate_report(report, iterations, warmup):
    require(report["schema_version"] == 1 and report["passed"] is True, "report schema/passed")
    require(report["build_mode"] == "ReleaseFast", "benchmark must be ReleaseFast")
    require(report["timer"] == "std.Io.Clock.awake" and report["duration_unit"] == "ns", "timer/unit")
    require(report["driver"] == "fontz.Discovery.resolveQueryWithCoverage + fontz.Resolution.deinit", "driver")
    require(report["baseline_commit"] == "f03a06c", "baseline commit")
    require(set(report["source_sha256"]) == SOURCE_KEYS, "recorded source closure keys")
    for name, value in report["source_sha256"].items():
        digest(value, name)
    require(report["quality"] == EXPECTED_QUALITY, "report quality gates")
    font = report["font"]
    require(font["sha256"] == FONT_SHA and font["bytes"] == 204336, "real font SHA/size")
    require(font["font_files"] == font["metadata_faces"] == 1, "single real font/catalog")
    require(font["corpus_root"] == "/tmp/fontz-discovery-query-" + FONT_SHA, "immutable corpus root")
    require(font["path"] == font["corpus_root"] + "/NotoSansDevanagari-Regular.ttf", "corpus path")
    require(type(font["copied_this_run"]) is bool, "corpus creation flag")
    identity = report["identity"]
    require(identity["path"] == font["path"] and identity["face_index"] == 0 and
            identity["named_instance"] == 0 and identity["provider_index"] == 0, "exact face identity")
    require(identity["provider"] == "metadata_index" and identity["family"] == "Noto Sans Devanagari" and
            identity["postscript_name"] == "NotoSansDevanagari-Regular", "real metadata identity")
    require(report["query"]["family"] == "" and report["query"]["language"] == "hi" and
            report["query"]["opsz"] == 16 and report["query"]["max_candidates"] == 1, "query boundary")
    require(report["production_query_cache_limit"] == 32, "real query cache limit")
    require(report["query_signature_case_order"] == ["single", "grapheme", "family-only"], "signature order")
    require(len(report["query_signatures"]) == 3 and all(len(x) == 33 for x in report["query_signatures"]),
            "query signature dimensions")
    require(len(report["consonant_codepoints"]) == 33 and len(set(report["consonant_codepoints"])) == 33,
            "distinct covered consonants")
    require(report["grapheme_second_codepoint"] == 0x093F, "grapheme mark")
    control = report["family_only_control"]
    require(control["primary_codepoint"] == 0x0915 and control["probe_count"] == 1 and
            control["other_query_fields"] == report["query"], "family-only fixed scalar fields")
    require(control["raw_family_strings"] == ['"Noto Sans Devanagari", "CacheAlias%03d"' % i
                                               for i in range(33)], "family-only raw query population")
    rows = report["rows"]
    require(len(rows) == 14 and tuple(map(row_key, rows)) == EXPECTED_ROWS, "complete 14-row key/sequence")
    for row in rows:
        validate_row(row, iterations, warmup)


def validate_row(row, iterations, warmup):
    key = str(row_key(row))
    require(row["iterations"] == iterations and row["warmup"] == warmup, key + " iteration/warmup drift")
    require(row["production_query_cache_limit"] == 32 and row["capacity"] in (1, 32), key + " population")
    positive_int(row["warm_ns"], key + " elapsed")
    ns = row["ns_per_query"]
    require(type(ns) in (int, float) and math.isfinite(ns) and ns > 0 and
            math.isclose(ns, row["warm_ns"] / iterations, rel_tol=1e-12, abs_tol=1e-9), key + " timing arithmetic")
    require(row["checksum"] == row["expected_checksum"] and
            row["warmup_checksum"] == row["expected_warmup_checksum"], key + " checksum")
    require(row["quality_passed"] is True and row["shared_retain_release_verified"] is True and
            row["allocator_live_bytes_after_deinit"] == 0, key + " ownership/quality")
    turnover = row["mode"] == "turnover"
    require(row["post_timing_identity_checks"] == (33 if turnover else row["capacity"]), key + " identity checks")
    expected_distinct = min(33, iterations) if turnover else min(row["capacity"], iterations) if row["mode"] == "mixed" else 1
    require(row["distinct_timed_queries"] == expected_distinct, key + " timed query population")
    before, after, delta = (row[k] for k in ("stats_before", "stats_after", "stats_delta"))
    require(set(before) == set(after) == set(delta) == STATS_KEYS, key + " full stats fields")
    require(all(delta[k] == after[k] - before[k] for k in STATS_KEYS), key + " stats delta arithmetic")
    require(before["cache_entries"] == after["cache_entries"] == row["capacity"] and
            before["coverage_cache_entries"] == after["coverage_cache_entries"] == 1, key + " real resident entries")
    require(before["coverage_cache_bytes"] > 0 and delta["coverage_cache_bytes"] == 0, key + " resident cmap")
    for name in ("generation", "cache_entries", "coverage_cache_entries", "coverage_cache_misses",
                 "coverage_file_opens", "coverage_read_calls", "coverage_bytes_read"):
        require(delta[name] == 0, key + " unexpected hot " + name)
    require(delta["cache_hits"] == (0 if turnover else iterations) and
            delta["cache_misses"] == (iterations if turnover else 0), key + " hits/misses")
    # Actual scalar/batched coverage semantics in the frozen smoke receipts:
    # a positive two-probe miss records two coverage hits; exact query hits
    # bypass coverage entirely. No font read occurs in either warmed case.
    require(delta["coverage_cache_hits"] == (iterations * row["probe_count"] if turnover else 0), key + " coverage hits")
    require(before["cache_hits"] == (0 if turnover else warmup) and
            before["cache_misses"] == row["capacity"] + (warmup if turnover else 0), key + " public prefill/warmup")
    allocation = row["allocator_delta"]
    require(set(allocation) == ALLOCATOR_KEYS, key + " full allocator fields")
    for name, value in allocation.items():
        require(type(value) is int, key + " allocator integer " + name)
        if name != "live_bytes_change":
            require(value >= 0, key + " negative allocator " + name)
    require(allocation["live_bytes_change"] == 0 and allocation["allocated_bytes"] == allocation["freed_bytes"],
            key + " hot ownership balance")
    if not turnover:
        require(all(value == 0 for value in allocation.values()), key + " allocation on exact hit")
    else:
        require(allocation["alloc_calls"] > 0 and allocation["successful_allocations"] > 0 and
                allocation["free_calls"] > 0 and allocation["allocated_bytes"] > 0, key + " missing turnover ownership work")


def analyze(samples, rounds, iterations, warmup, binaries):
    errors = []
    try:
        require(len(samples) <= 2 * rounds, "too many samples")
        require([(s["round"], s["variant"]) for s in samples] == expected_sequence(rounds)[:len(samples)],
                "alternating serialized sample order/duplicate pair")
        for variant in ("base", "candidate"):
            digest(binaries[variant]["sha256"], variant + " binary")
        require(binaries["base"]["sha256"] != binaries["candidate"]["sha256"], "identical binaries")
        reference = None
        row_reference = None
        cache_sources = {}
        for sample in samples:
            positive_int(sample["rss_bytes"], "process RSS bytes")
            report = sample["report"]
            validate_report(report, iterations, warmup)
            stable = stable_report(report)
            rows_stable = [{k: v for k, v in row.items() if k not in ROW_TIMING_KEYS} for row in report["rows"]]
            if reference is None:
                reference, row_reference = stable, rows_stable
            require(stable == reference, "font/query/signature/recorded non-query-cache source closure drift")
            require(rows_stable == row_reference, "cross-sample checksum/stats/allocator/resource/quality drift")
            cache_sha = report["source_sha256"]["query_cache"]
            variant = sample["variant"]
            require(cache_sources.setdefault(variant, cache_sha) == cache_sha, variant + " query_cache source changed")
            if "process" in sample:
                process = sample["process"]
                require(process["returncode"] == 0 and json.loads(process["stdout"]) == report, "raw stdout/report mismatch")
                rss_match = RSS_PATTERN.search(process["stderr"])
                require(rss_match is not None and int(rss_match.group(1)) == sample["rss_bytes"], "raw time/RSS mismatch")
                require(process["binary_sha256"] == binaries[variant]["sha256"], "sample binary SHA changed")
        if len(cache_sources) == 2:
            require(cache_sources["base"] != cache_sources["candidate"], "unchanged production query_cache sources")
    except (ValueError, KeyError, TypeError) as error:
        errors.append(str(error))
    complete = len(samples) == 2 * rounds and not errors
    raw_complete = bool(samples) and all("process" in s for s in samples)
    cases, rss = [], None
    if not errors:
        by_pair = {(s["round"], s["variant"]): s for s in samples}
        paired_rounds = [rnd for rnd in range(rounds) if (rnd, "base") in by_pair and (rnd, "candidate") in by_pair]
        for index, key in enumerate(EXPECTED_ROWS):
            pairs = [{"round": rnd,
                      "base_ns": by_pair[(rnd, "base")]["report"]["rows"][index]["ns_per_query"],
                      "candidate_ns": by_pair[(rnd, "candidate")]["report"]["rows"][index]["ns_per_query"]}
                     for rnd in paired_rounds]
            if not pairs:
                continue
            for pair in pairs:
                pair["candidate_over_base_ratio"] = pair["candidate_ns"] / pair["base_ns"]
            old, new = ([p[name] for p in pairs] for name in ("base_ns", "candidate_ns"))
            ratio = statistics.median(new) / statistics.median(old)
            paired_ratios = [p["candidate_over_base_ratio"] for p in pairs]
            cases.append(dict(case=key[0], capacity=key[1], mode=key[2], probe_count=key[3], paired_rounds=len(pairs),
                              base_median=statistics.median(old), candidate_median=statistics.median(new),
                              base_min=min(old), base_max=max(old), candidate_min=min(new), candidate_max=max(new),
                              speedup=1 / ratio, candidate_over_base_ratio=ratio,
                              paired_ratios=paired_ratios, paired_ratio_median=statistics.median(paired_ratios),
                              paired_ratio_max=max(paired_ratios), pairs=pairs,
                              strict=max(new) < min(old), time_gate=ratio <= REGRESSION_LIMIT))
        if paired_rounds:
            pairs = [{"round": rnd, "base_bytes": by_pair[(rnd, "base")]["rss_bytes"],
                      "candidate_bytes": by_pair[(rnd, "candidate")]["rss_bytes"]} for rnd in paired_rounds]
            for pair in pairs:
                pair["candidate_over_base_ratio"] = pair["candidate_bytes"] / pair["base_bytes"]
            old, new = ([p[name] for p in pairs] for name in ("base_bytes", "candidate_bytes"))
            ratios = [p["candidate_over_base_ratio"] for p in pairs]
            median_ratio, max_ratio = statistics.median(new) / statistics.median(old), max(new) / max(old)
            rss = dict(unit="bytes", paired_rounds=len(pairs), base_median=statistics.median(old),
                       candidate_median=statistics.median(new), base_max=max(old), candidate_max=max(new),
                       median_ratio=median_ratio, max_ratio=max_ratio, paired_ratios=ratios,
                       paired_ratio_median=statistics.median(ratios), paired_ratio_max=max(ratios), pairs=pairs,
                       median_gate=median_ratio <= REGRESSION_LIMIT, max_gate=max_ratio <= REGRESSION_LIMIT,
                       paired_gate=max(ratios) <= REGRESSION_LIMIT)
    all_time = complete and len(cases) == 14 and all(c["time_gate"] for c in cases)
    rss_gate = complete and rss is not None and all(rss[k] for k in ("median_gate", "max_gate", "paired_gate"))
    rounds_gate = complete and rounds >= FINAL_ROUNDS
    ready = complete and rounds_gate and raw_complete
    return dict(cases=cases, process_rss=rss, validation_errors=errors,
                measurement_validation_passed=not errors, complete=complete,
                raw_evidence_complete=raw_complete, final_rounds_gate=rounds_gate,
                final_evidence_ready=ready, all_time_gates=all_time, process_rss_gate=rss_gate,
                passed=ready and all_time and rss_gate)


def archive(output, samples, config, binaries, status, error=None, recomputed_from=None):
    result = dict(schema_version=2, status=status, rounds=config["rounds"], iterations=config["iterations"],
                  warmup=config["warmup"], scope="real Noto single-candidate public Discovery/cache query+deinit; unpinned macOS; no whole-UI/FPS claim",
                  gate_policy=dict(minimum_final_rounds=FINAL_ROUNDS, regression_limit=REGRESSION_LIMIT,
                                   per_case_time="median(candidate)/median(base) <= 1.02",
                                   rss="median ratio, max ratio, and every matched-round ratio <= 1.02",
                                   rss_scope="whole-process maximum RSS from macOS time -l, including setup and JSON output",
                                   source_closure="benchmark-recorded five source SHA fields; only query_cache may differ"),
                  runner_sha256=sha256(__file__), samples=samples, binaries=binaries,
                  recomputed_from=recomputed_from, **analyze(samples, **config, binaries=binaries))
    if error:
        result["execution_error"] = str(error)
        result["passed"] = result["final_evidence_ready"] = False
    output.parent.mkdir(parents=True, exist_ok=True)
    temporary = output.with_name(output.name + ".tmp")
    temporary.write_text(json.dumps(result, indent=2, allow_nan=False) + "\n")
    temporary.replace(output)
    return result


def parse_args():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("base", nargs="?")
    parser.add_argument("candidate", nargs="?")
    parser.add_argument("--rounds", type=int, help="matched A/B rounds (default: 7; recompute: archived count)")
    parser.add_argument("--iterations", type=int, help="queries per row (default: 1000000; recompute: archived value)")
    parser.add_argument("--warmup", type=int, help="queries before timing (default: 1000; recompute: archived value)")
    parser.add_argument("--recompute", type=Path, help="revalidate an existing archive without executing binaries")
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    if args.recompute is None and (args.base is None or args.candidate is None):
        parser.error("BASE and CANDIDATE are required unless --recompute is supplied")
    if args.recompute is not None and (args.base is not None or args.candidate is not None):
        parser.error("--recompute uses archived binary identities; omit BASE/CANDIDATE")
    for name in ("rounds", "iterations"):
        value = getattr(args, name)
        if value is not None and value <= 0:
            parser.error("--" + name + " must be greater than zero")
    if args.warmup is not None and args.warmup < 0:
        parser.error("--warmup must be nonnegative")
    return args


def main():
    args = parse_args()
    if args.recompute is not None:
        source = json.loads(args.recompute.read_text())
        samples = source["samples"]
        require(bool(samples), "cannot recompute an empty sample archive")
        first_row = samples[0]["report"]["rows"][0]
        config = dict(rounds=args.rounds if args.rounds is not None else source["rounds"],
                      iterations=args.iterations if args.iterations is not None else first_row["iterations"],
                      warmup=args.warmup if args.warmup is not None else first_row["warmup"])
        for name in ("rounds", "iterations"):
            positive_int(config[name], name)
        positive_int(config["warmup"], "warmup", zero=True)
        result = archive(args.output, samples, config, source["binaries"], "recomputed",
                         recomputed_from=dict(path=str(args.recompute), sha256=sha256(args.recompute),
                                              binary_hashes="archived identities; current binary paths are not executed or rehashed"))
    else:
        config = dict(rounds=args.rounds if args.rounds is not None else FINAL_ROUNDS,
                      iterations=args.iterations if args.iterations is not None else 1_000_000,
                      warmup=args.warmup if args.warmup is not None else 1000)
        require(config["iterations"] <= 100_000_000 and config["warmup"] <= 100_000_000, "benchmark iteration/warmup limits")
        binaries = {variant: dict(path=str(Path(getattr(args, variant)).resolve()), sha256=sha256(getattr(args, variant)))
                    for variant in ("base", "candidate")}
        require(binaries["base"]["sha256"] != binaries["candidate"]["sha256"], "identical binaries")
        samples = []
        archive(args.output, samples, config, binaries, "running")
        try:
            for rnd, variant in expected_sequence(config["rounds"]):
                binary = binaries[variant]
                require(sha256(binary["path"]) == binary["sha256"], "binary changed before sample")
                command = ["/usr/bin/time", "-l", binary["path"],
                           "--iterations=" + str(config["iterations"]), "--warmup=" + str(config["warmup"])]
                process = subprocess.run(command, capture_output=True, text=True, check=False)
                rss_match = RSS_PATTERN.search(process.stderr)
                try:
                    report = json.loads(process.stdout)
                except json.JSONDecodeError:
                    report = None
                samples.append(dict(round=rnd, variant=variant,
                                    rss_bytes=int(rss_match.group(1)) if rss_match else None, report=report,
                                    process=dict(command=command, returncode=process.returncode, stdout=process.stdout,
                                                 stderr=process.stderr, binary_sha256=binary["sha256"])))
                result = archive(args.output, samples, config, binaries, "running")
                require(process.returncode == 0, variant + " process failed; raw output archived")
                require(sha256(binary["path"]) == binary["sha256"], "binary changed during sample")
                require(not result["validation_errors"], "; ".join(result["validation_errors"]))
        except (Exception, KeyboardInterrupt) as error:
            archive(args.output, samples, config, binaries, "failed", error=error)
            raise
        result = archive(args.output, samples, config, binaries, "complete")
    print(json.dumps({k: result[k] for k in ("status", "rounds", "complete", "measurement_validation_passed",
                                            "raw_evidence_complete", "final_evidence_ready", "all_time_gates",
                                            "process_rss_gate", "passed", "validation_errors")}, sort_keys=True), flush=True)
    for case in result["cases"]:
        print(json.dumps(case, sort_keys=True), flush=True)
    if result["validation_errors"] or (result["final_rounds_gate"] and not result["passed"]):
        raise SystemExit(1)


if __name__ == "__main__":
    main()
