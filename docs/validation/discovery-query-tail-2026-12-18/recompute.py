#!/usr/bin/env python3
"""Read and verify archived rejection evidence; never execute benchmarks."""
import argparse
import ast
import gzip
import hashlib
import json
import re
from pathlib import Path, PurePosixPath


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



def function_block(source, name):
    match = re.search(r"(?m)^[ \t]*(?:(?:pub|inline|noinline)\s+)*fn " + name + r"\(", source)
    require(match is not None, "missing method " + name)
    start = source.index("{", match.end())
    end, depth = start + 1, 1
    while depth:
        require(end < len(source), "unclosed method " + name)
        depth += (source[end] == "{") - (source[end] == "}")
        end += 1
    return source[match.start():start].strip(), source[start + 1:end - 1]


def compact(source):
    return re.sub(r"\s+", "", source)


def state_prefix(source, type_name, first_method):
    marker = ("pub const " if type_name == "Cache" else "const ") + type_name + " = struct {"
    start = source.index(marker)
    return source[start:source.index(first_method, start)]


def typed_proof(baseline, basic, selective, pointer):
    sources = [baseline.decode(), basic.decode(), selective.decode(), pointer.decode()]
    original = sources[0]
    original_key = compact(function_block(original, "eql")[1])
    retain_expected = compact("""self.stamp +%= 1;
        entry.stamp = self.stamp;
        self.hits += 1;
        if (entry.resolution.shared != null) return entry.resolution.retain();
        return try entry.resolution.clone(out_allocator);""")
    for source in sources[1:]:
        for name, method in (("Key", "fn init("), ("Entry", "fn deinit("), ("Cache", "pub fn init(")):
            require(state_prefix(source, name, method) == state_prefix(original, name, method), "new state in " + name)
        require(source[:source.index("const Key = struct {")] == original[:original.index("const Key = struct {")],
                "new global/policy state")
        body = function_block(source, "eql")[1].replace("@setFloatMode(.strict);", "")
        require(compact(body) == original_key, "original equality condition order/body changed")
        require(compact(function_block(source, "retainHit")[1]) == retain_expected, "retain/counter ownership changed")
        require(function_block(source, "put")[1] == function_block(original, "put")[1], "allocation/eviction path changed")
        first = compact(function_block(source, "get")[1])
        require(first.index("first.generation==generation") < first.index("first.index_generation==index_generation") <
                first.index("first.key.eql(query,coverage)"), "first epoch/generation guards")
    require("inline fn eql" not in function_block(sources[1], "eql")[0], "basic method type")
    for source in sources[2:]:
        header, body = function_block(source, "eql")
        require("inline fn eql" in header and "@setFloatMode(.strict);" in body, "inline strict equality")
        require("pub inline fn get" in function_block(source, "get")[0], "inline public lookup")
        get = compact(function_block(source, "get")[1])
        require("if(coverage.allow_catalog_fallback)findTail(true,items[1..],query,coverage,generation,index_generation)"
                "elsefindTail(false,items[1..],query,coverage,generation,index_generation)" in get,
                "existing fallback flag routing")
        header, tail = function_block(source, "findTail")
        require("noinline fn findTail" in header and "comptime filter_primary: bool" in header and
                compact(header).endswith(")?*Entry"), "typed stateless tail method")
        tail = compact(tail)
        expected = compact("""for (items) |*entry| {
            if (entry.generation != generation or entry.index_generation != index_generation) continue;
            if (filter_primary and entry.key.required_codepoint != query.required_codepoint) continue;
            if (entry.key.eql(query, coverage)) return entry;
        }
        return null;""")
        require(tail == expected, "tail guard/order/state/allocation behavior")
    require(pointer.replace(b"self: *const Key", b"self: Key", 1) == selective, "pointer trial changed more than self type")
    header = function_block(sources[3], "eql")[0]
    require("self: *const Key" in header and "query: types.Query" in header and
            "coverage: CoverageRequest" in header and header.endswith("bool"), "readonly pointer method signature")
    return dict(original_equality_order=True, no_new_state_or_allocation_path=True,
                first_generation_epoch_before_key=True, existing_fallback_flag_routes_tail=True,
                inline_get_and_strict_eql=True, noinline_typed_stateless_tail=True,
                pointer_only_self_type_changed=True, readonly_pointer_not_returned_or_retained=True)


def validate_manifest(name, manifest, source, proposal, baseline, test_bytes, common_source_map):
    require(manifest["baseline_revision"] == "7c1ddd098a06a1f3d1043d6b6053a1afad87e6a0", "trial baseline revision")
    files = manifest["source_files"]
    ordered = sorted(files) if name == "first-entry" else sorted(files, key=lambda path: PurePosixPath(path).parts)
    payload = "".join(path + "\x00" + files[path]["sha256"] + "\n" for path in ordered).encode()
    inserted = "".join(path + "\x00" + info["sha256"] + "\n" for path, info in files.items()).encode()
    require(digest(payload) == digest(inserted) == manifest["source_manifest_sha256"], "exact source ordering/hash " + name)
    require(all(path.startswith("src/") and re.fullmatch(r"[0-9a-f]{64}", info["sha256"]) and
                type(info["bytes"]) is int and info["bytes"] >= 0 for path, info in files.items()), "source manifest fields")
    require(files["src/query_cache.zig"] == {"bytes": len(source), "sha256": digest(source)}, "exact trial source " + name)
    require(files["src/query_cache_equivalence_tests.zig"] == {"bytes": len(test_bytes), "sha256": digest(test_bytes)},
            "frozen public tail negative test " + name)
    require(digest(proposal) == manifest["proposal_diff"]["sha256"], "proposal SHA " + name)
    require(apply_unified_diff(baseline, proposal) == source, "proposal/exact source " + name)
    common = {path: info for path, info in files.items() if path != "src/query_cache.zig"}
    require(common == common_source_map, "unrelated recorded source closure changed " + name)
    return files


def validate_trial(namespace, report, source_map, baseline_sha, source_sha, expected_failures, final=False):
    result = reanalyze(namespace, report)
    require(result == {key: report[key] for key in result}, "recomputed trial result drift")
    failures = [case for case in result["cases"] if not case["time_gate"]]
    require(len(failures) == expected_failures and result["process_rss_gate"], "trial time/RSS decision")
    require(report["rounds"] == (7 if final else 3), "trial rounds")
    require(result["passed"] is final, "trial final qualification decision")
    mapping = {"benchmark": "src/discovery_query_bench.zig", "root": "src/root.zig",
               "pure_discovery": "src/pure_discovery.zig", "types": "src/types.zig"}
    for sample in report["samples"]:
        shas = sample["report"]["source_sha256"]
        require(shas["query_cache"] == (baseline_sha if sample["variant"] == "base" else source_sha),
                "runtime query source identity")
        require(all(shas[key] == source_map[path]["sha256"] for key, path in mapping.items()),
                "complete recorded runtime source closure")
    return result


def main():
    parser = argparse.ArgumentParser(description="Verify final tail archive data only; never run benchmarks.")
    parser.add_argument("--directory", type=Path, default=Path(__file__).resolve().parent)
    args = parser.parse_args()
    manifest, data, manifest_sha = read_archive(args.directory)
    require(manifest["phase"] == "finalized", "pointer decision still pending")
    namespace = load_pure_analyzer(data["compare.py"].decode())
    baseline = data["baseline-query-cache.zig.gz"]
    test_source = data["tail-negative-query-cache-tests.zig.gz"]
    names = ("first-entry", "selective-tail", "pointer-tail")
    sources = {name: data[name + "-query-cache.zig.gz"] for name in names}
    proof = typed_proof(baseline, *(sources[name] for name in names))
    frozen = {name: json.loads(data[name + "-source-manifest.json.gz"]) for name in names}
    common = {path: info for path, info in frozen["first-entry"]["source_files"].items() if path != "src/query_cache.zig"}
    for name in names:
        validate_manifest(name, frozen[name], sources[name], data[name + "-proposal.diff.gz"], baseline, test_source, common)
    results = {}
    for name, failure_count in (("first-entry", 7), ("selective-tail", 1), ("pointer-tail", 0)):
        pilot = json.loads(data[name + "-pilot.json.gz"])
        results[name] = validate_trial(namespace, pilot, frozen[name]["source_files"], digest(baseline),
                                       digest(sources[name]), failure_count)
        require(digest(data["compare.py"]) == pilot["runner_sha256"], "measured runner identity")
    qualified = json.loads(data["pointer-tail-qualified.json.gz"])
    require(digest(data["compare.py"]) == qualified["runner_sha256"], "qualified measured runner identity")
    final = validate_trial(namespace, qualified, frozen["pointer-tail"]["source_files"], digest(baseline),
                           digest(sources["pointer-tail"]), 0, final=True)
    require(all(case["speedup"] > 1 for case in final["cases"]) and final["final_evidence_ready"] and
            final["raw_evidence_complete"], "seven-round all-case improvement/raw evidence")
    selective_failure = next(case for case in results["selective-tail"]["cases"] if not case["time_gate"])
    require(namespace["row_key"](selective_failure) == ("family-only", 32, "hit-last", 1), "selective reverse failure identity")
    for name, expected in (("first-entry-tests-Debug.log.gz", "10/10 tests passed"),
                           ("first-entry-tests-ReleaseFast.log.gz", "10/10 tests passed"),
                           ("selective-tail-tests-Debug.log.gz", "10/10 tests passed"),
                           ("selective-tail-tests-ReleaseFast.log.gz", "66/66 tests passed"),
                           ("pointer-tail-tests-Debug.log.gz", "10/10 tests passed"),
                           ("pointer-tail-tests-ReleaseFast.log.gz", "66/66 tests passed"),
                           ("pointer-tail-main-tests.log.gz", "10/10 tests passed")):
        log = data[name].decode()
        require(expected in log and "result=0" in log, name + " completed validation receipt")
    negative = test_source.decode().split('test "query cache equivalence reaches tail negative after different codepoint and language entries"', 1)[1]
    require("var different_codepoint" in negative and "var different_language" in negative and
            "var negative = try hit(" in negative and "Entry{" not in negative and "Entry{" not in compact(negative),
            "public tail negative regression proof")
    snapshot = json.loads(data["main-source-snapshot.json.gz"])
    require(snapshot["source_files"] == frozen["pointer-tail"]["source_files"] and snapshot["matches_isolated_pointer"] is True,
            "exact applied main source snapshot")
    require(proof == json.loads(data["typed-method-proof.json"]), "recorded typed proof drift")
    summary = json.loads(data["summary.json"])
    require(summary["pointer_decision"] == "adopted" and summary["final_time_passed_cases"] == 14 and
            summary["negative_failed_cases"] == {"first-entry": 7, "selective-tail": 1}, "summary decision")
    print(json.dumps(dict(archive_hashes_passed=True, manifest_sha256=manifest_sha,
                          full_recorded_source_closure_passed=True, typed_method_proof=proof,
                          first_entry_failed_cases=7, selective_tail_failed_cases=1,
                          pointer_qualified_rounds=7, pointer_time_passed_cases=14,
                          quality_stats_allocator_io_rss_passed=True, main_query_cache_tests=10,
                          pointer_adopted=True, benchmark_executed=False, files_checked=len(manifest["artifacts"])), sort_keys=True))


if __name__ == "__main__":
    main()
