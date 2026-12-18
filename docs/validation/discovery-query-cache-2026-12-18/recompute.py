#!/usr/bin/env python3
"""Read and verify archived rejection evidence; never execute benchmarks."""
import argparse
import ast
import gzip
import hashlib
import json
import re
from pathlib import Path


def require(condition, message):
    if not condition:
        raise ValueError(message)


def digest(data):
    return hashlib.sha256(data).hexdigest()


def read_archive(directory):
    manifest_bytes = (directory / "archive-manifest.json").read_bytes()
    manifest = json.loads(manifest_bytes)
    require(manifest["schema_version"] == 1, "archive manifest schema")
    expected_files = set(manifest["artifacts"]) | {"archive-manifest.json"}
    require({p.name for p in directory.iterdir()} == expected_files, "unexpected or missing archive file")
    payloads = {}
    for name, record in sorted(manifest["artifacts"].items()):
        require(Path(name).name == name and name not in (".", ".."), "archive filename")
        data = (directory / name).read_bytes()
        require(len(data) == record["bytes"] and digest(data) == record["sha256"], name + " stored hash/size")
        if name.endswith(".gz"):
            require(data[:4] == b"\x1f\x8b\x08\x00" and data[4:8] == b"\x00" * 4,
                    name + " deterministic gzip header")
            data = gzip.decompress(data)
            require(len(data) == record["uncompressed_bytes"] and digest(data) == record["uncompressed_sha256"],
                    name + " payload hash/size")
        payloads[name] = data
    return manifest, payloads, digest(manifest_bytes)


def load_pure_analyzer(source):
    """Load only the runner's pure data constants and validation functions.

    Execution/CLI/archive functions and subprocess imports are excluded from
    the AST, so even invoking this verifier cannot start a measured process.
    """
    functions = {"require", "positive_int", "digest", "row_key", "expected_sequence", "stable_report",
                 "validate_report", "validate_row", "analyze"}
    constants = {"FINAL_ROUNDS", "REGRESSION_LIMIT", "FONT_SHA", "SOURCE_KEYS", "EXPECTED_ROWS",
                 "EXPECTED_QUALITY", "STATS_KEYS", "ALLOCATOR_KEYS", "ROW_TIMING_KEYS", "RSS_PATTERN"}
    imports = {"hashlib", "json", "math", "re", "statistics"}
    selected = []
    found_functions, found_constants = set(), set()
    for node in ast.parse(source, filename="archived_compare.py").body:
        if isinstance(node, ast.Import):
            names = [name for name in node.names if name.name in imports]
            if names:
                selected.append(ast.Import(names=names))
        elif isinstance(node, ast.Assign):
            names = {target.id for target in node.targets if isinstance(target, ast.Name)}
            if names and names <= constants:
                selected.append(node)
                found_constants.update(names)
        elif isinstance(node, ast.FunctionDef) and node.name in functions:
            selected.append(node)
            found_functions.add(node.name)
    require(found_functions == functions and found_constants == constants, "pure analyzer definitions")
    namespace = {"__name__": "archived_pure_analyzer"}
    module = ast.fix_missing_locations(ast.Module(body=selected, type_ignores=[]))
    exec(compile(module, "archived_pure_analyzer", "exec"), namespace)
    require("subprocess" not in namespace and "main" not in namespace and "archive" not in namespace,
            "execution entry unexpectedly loaded")
    return namespace


def apply_unified_diff(original, patch):
    source = original.decode().splitlines(keepends=True)
    lines = patch.decode().splitlines(keepends=True)
    output, cursor, index = [], 0, 0
    while index < len(lines):
        line = lines[index]
        if not line.startswith("@@ "):
            index += 1
            continue
        match = re.match(r"@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@", line)
        require(match is not None, "diff hunk header")
        start = int(match.group(1)) - 1
        require(start >= cursor, "overlapping diff hunks")
        output.extend(source[cursor:start])
        cursor = start
        index += 1
        while index < len(lines) and not lines[index].startswith("@@ "):
            line = lines[index]
            if line.startswith(("diff --git ", "index ", "--- ", "+++ ")):
                break
            require(line and line[0] in " +-", "diff body")
            if line[0] in " -":
                require(cursor < len(source) and source[cursor] == line[1:], "diff baseline context")
                cursor += 1
            if line[0] in " +":
                output.append(line[1:])
            index += 1
    require(output, "missing diff hunks")
    output.extend(source[cursor:])
    return "".join(output).encode()


def reanalyze(namespace, report):
    row = report["samples"][0]["report"]["rows"][0]
    result = namespace["analyze"](report["samples"], report["rounds"], row["iterations"], row["warmup"], report["binaries"])
    require(result["measurement_validation_passed"] and result["complete"], "archive measurement/resource validation")
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--directory", type=Path, default=Path(__file__).resolve().parent)
    args = parser.parse_args()
    manifest, data, manifest_sha = read_archive(args.directory)
    namespace = load_pure_analyzer(data["compare.py"].decode())
    pilot = json.loads(data["pilot.json.gz"])
    scalar_recorded = json.loads(data["scalar-first-validated.json.gz"])
    primary = json.loads(data["primary-qualified.json.gz"])
    restored_smoke = json.loads(data["restored-smoke.json.gz"])
    summary = json.loads(data["summary.json"])
    sources = json.loads(data["source-manifest.json.gz"])
    scalar_result = reanalyze(namespace, pilot)
    primary_result = reanalyze(namespace, primary)
    require(scalar_result == {key: scalar_recorded[key] for key in scalar_result}, "scalar-first recompute drift")
    require(primary_result == {key: primary[key] for key in primary_result}, "primary recompute drift")
    scalar_failures = [row for row in scalar_result["cases"] if not row["time_gate"]]
    primary_failures = [row for row in primary_result["cases"] if not row["time_gate"]]
    require(len(scalar_failures) == 3 and len(primary_failures) == 6, "rejected candidate failure counts")
    require(not scalar_result["passed"] and not primary_result["passed"], "candidate unexpectedly adopted")
    require(primary["rounds"] == 7 and primary_result["final_evidence_ready"] and primary_result["process_rss_gate"],
            "primary seven-round/resource qualification")
    require(all(row["time_gate"] for row in primary_result["cases"] if row["case"] == "family-only"),
            "primary reverse control drift")
    base_sources = sources["variants"]["base"]["sources"]
    tested_sources = sources["variants"]["candidate"]["sources"]
    for variant in sources["variants"].values():
        ordered = json.dumps(variant["sources"], sort_keys=True, separators=(",", ":")).encode()
        require(digest(ordered) == variant["ordered_source_manifest_sha256"], "ordered source manifest")
    require({name for name in base_sources.keys() & tested_sources.keys()
             if base_sources[name] != tested_sources[name]} == {"src/query_cache.zig"}, "source closure differences")
    require(set(tested_sources) - set(base_sources) == {"src/query_cache_equivalence_tests.zig", "src/query_cache_test_root.zig"}
            and not set(base_sources) - set(tested_sources), "added retained tests")
    restored = data["query-cache-restored.zig.gz"]
    restored_sha = digest(restored)
    require(restored_sha == base_sources["src/query_cache.zig"] == summary["restored_production"]["sha256"] and
            summary["restored_production"]["full_bytes_equal_baseline_snapshot"] is True, "restored production snapshot")
    namespace["validate_report"](restored_smoke, 1000, 64)
    require(restored_smoke["source_sha256"]["query_cache"] == restored_sha and
            restored_smoke["query"]["max_candidates"] == 1, "final restored controlled smoke")
    restored_log = data["restored-tests-ReleaseFast.log.gz"].decode()
    require("9/9 tests passed" in restored_log and "bench-discovery-query success" in restored_log,
            "final restored test/build receipts")
    scalar_sha = digest(apply_unified_diff(restored, data["scalar-first.diff.gz"]))
    primary_sha = digest(apply_unified_diff(restored, data["primary-first.diff.gz"]))
    require(primary_sha == tested_sources["src/query_cache.zig"] != restored_sha, "historical primary source state")
    for report, candidate_sha in ((pilot, scalar_sha), (primary, primary_sha)):
        for sample in report["samples"]:
            expected_sha = restored_sha if sample["variant"] == "base" else candidate_sha
            require(sample["report"]["source_sha256"]["query_cache"] == expected_sha, "diff/measured query_cache identity")
    require(summary["source_manifest_candidate_state"] == "rejected_primary_tested_source_not_restored_production",
            "historical source manifest label")
    require(digest(data["compare-measured.py.gz"]) == primary["runner_sha256"], "historical measured runner identity")
    for name, source_name in (("discovery_query_bench.zig.gz", "src/discovery_query_bench.zig"),
                              ("query_cache_equivalence_tests.zig.gz", "src/query_cache_equivalence_tests.zig"),
                              ("query_cache_test_root.zig.gz", "src/query_cache_test_root.zig")):
        require(digest(data[name]) == tested_sources[source_name], name + " frozen source")
    expected_failed_keys = [[row[key] for key in ("case", "capacity", "mode", "probe_count")] for row in primary_failures]
    require(expected_failed_keys == summary["primary"]["failed_case_keys"], "summary rejection cases")
    print(json.dumps(dict(archive_hashes_passed=True, manifest_sha256=manifest_sha,
                          source_manifest_passed=True, restored_snapshot_sha256=restored_sha,
                          scalar_first_failed_cases=len(scalar_failures), primary_failed_cases=len(primary_failures),
                          primary_reverse_controls_passed=True, quality_stats_allocator_io_passed=True,
                          restored_smoke_14_rows_passed=True, restored_query_cache_tests=9,
                          both_candidates_rejected=True, benchmark_executed=False,
                          files_checked=len(manifest["artifacts"])), sort_keys=True))


if __name__ == "__main__":
    main()
