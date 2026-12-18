#!/usr/bin/env python3
"""Recompute archived samples offline; never execute a benchmark or corpus IO."""

import argparse
import collections
import functools
import gzip
import hashlib
import json
import math
from pathlib import Path
import statistics
import struct

SEED = 0xCBF29CE484222325
PRIME = 0x100000001B3
MASK = (1 << 64) - 1
FACES = dict(n64=64, n512=512, n513=513, n4096=4096, mixed513_385=513, named_ttc=4)


def mix(value, number):
    return ((value ^ number) * PRIME) & MASK


def identity(root, name, slot):
    named = name == "named_ttc"
    return dict(
        path=root + ("/catalog.ttc" if named else f"/face-{slot:04d}.ttf"),
        face_index=slot // 2 if named else 0,
        named_instance=slot % 2 if named else 0,
        family=".Catalog Bench" if name == "mixed513_385" and slot % 4 == 1 else "Catalog Bench",
        subfamily=({1: "Semibold", 3: "Bold"}.get(slot, "Regular") if named else "Regular"),
        full_name="Catalog Bench Regular",
        postscript_name=({1: "CatalogBench-Semibold", 2: "CatalogBench-Medium", 3: "CatalogBench-Bold"}.get(slot, "CatalogBench-Regular") if named else "CatalogBench-Regular"),
        weight=({1: 600, 2: 500, 3: 700}.get(slot, 400) if named else 400),
        stretch=100, width_class=5, italic=False, style="normal", monospaced=False,
        opsz_min=8, opsz_default=20 if slot == 0 or named else 12, opsz_max=72,
    )


def signature(face):
    value = SEED
    for field in ["path", "family", "subfamily", "full_name", "postscript_name"]:
        encoded = face[field].encode()
        value = mix(value, len(encoded))
        for byte in encoded:
            value = mix(value, byte)
    for field in ["face_index", "named_instance", "weight", "stretch", "width_class", "italic"]:
        value = mix(value, int(face[field]))
    value = mix(value, {"normal": 0, "italic": 1, "oblique": 2}[face["style"]])
    value = mix(value, int(face["monospaced"]))
    for field in ["opsz_min", "opsz_default", "opsz_max"]:
        value = mix(value, int(face[field] is not None))
        if face[field] is not None:
            value = mix(value, struct.unpack("<I", struct.pack("<f", face[field]))[0])
    return value


@functools.lru_cache(maxsize=None)
def checksum(contribution, iterations):
    value = SEED
    for _ in range(iterations):
        value = mix(value, contribution)
    return value


def inspect(sample):
    report = sample["report"]
    assert report["passed"] and report["corpus_is_real_sfnt"] and len(report["rows"]) == 1
    row = report["rows"][0]
    name, mode = row["case"], row["mode"]
    n = FACES[name]
    visible = [slot for slot in range(n) if name != "mixed513_385" or slot % 4 != 1]
    preferred = 3 if name == "named_ttc" else 0
    accepted = preferred if mode == "preferred_accept" else n - 1
    calls = [dict(slot=preferred, accepted=mode == "preferred_accept")]
    if mode == "preferred_reject":
        calls += [dict(slot=slot, accepted=slot == accepted) for slot in visible if slot != preferred]
    selected = identity(row["corpus_root"], name, accepted)
    assert row["selected"] == selected
    assert row["selected_identity_checksum"] == signature(selected)
    trace = SEED
    for call in calls:
        trace = mix(mix(trace, call["slot"]), int(call["accepted"]))
    assert row["filter_calls_per_query"] == row["expected_filter_calls_per_query"] == len(calls)
    assert row["filter_sequence_checksum"] == row["expected_filter_sequence_checksum"] == trace
    contribution = mix(mix(signature(selected), trace), len(calls))
    expected = checksum(contribution, row["iterations"])
    assert row["checksum"] == row["expected_checksum"] == expected
    assert report["checksum"] == mix(SEED, expected)
    assert row["exact_identity_and_sequence_passed"]
    query = row["query"]
    optical = "null" if query["opsz"] is None else "20"
    digest = hashlib.sha256(b"fontz-catalog-matching-input-v1\0")
    digest.update(f"iterations={row['iterations']};warmup={row['warmup_iterations']};".encode())
    digest.update(name.encode() + b"\0" + row["corpus_sha256"].encode() + mode.encode() + optical.encode())
    assert report["input_sha256"] == digest.hexdigest()
    snapshot = row["snapshot"]
    v = len(visible)
    assert snapshot["faces"] == n and snapshot["visible_faces"] == v
    assert snapshot["faces_requested_bytes"] == 136 * n
    assert snapshot["derived_visible_indices_requested_bytes"] == 4 * v
    assert not snapshot["from_metadata_cache"] and row["corpus_files_created"] == 0
    baseline = sample["variant"] == "base"
    assert snapshot["stored_visible_indices_requested_bytes"] == (None if baseline else 4 * v)
    assert snapshot["payload_struct_bytes"] == (96 if baseline else 112)
    assert snapshot["snapshot_struct_bytes"] == (144 if baseline else 160)
    allocations = int(baseline and n > 512) + int(mode == "preferred_reject" and v > 512)
    bytes_per_query = (4 * n if baseline and n > 512 else 0) + (4 * v if mode == "preferred_reject" and v > 512 else 0)
    scratch = row["warm_query_scratch"]
    for field in ["alloc_calls", "successful_allocations", "free_calls"]:
        assert scratch[field] == row["iterations"] * allocations
    for field in ["allocated_bytes", "freed_bytes"]:
        assert scratch[field] == row["iterations"] * bytes_per_query
    assert scratch["peak_live_bytes"] == bytes_per_query
    assert scratch["live_bytes"] == scratch["resize_calls"] == scratch["remap_calls"] == 0
    assert math.isclose(row["ns_per_query"], row["warm_ns"] / row["iterations"], rel_tol=1e-14)
    return (name, mode, optical), row, calls


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("input")
    parser.add_argument("--summary", required=True)
    parser.add_argument("--identities", required=True)
    args = parser.parse_args()
    raw = Path(args.input).read_bytes()
    data = json.loads(gzip.decompress(raw) if args.input.endswith(".gz") else raw)
    assert data["rounds"] == 7 and len(data["cases"]) == 22 and len(data["samples"]) == 308
    groups = collections.defaultdict(list)
    corpora, queries = {}, {}
    for sample in data["samples"]:
        key, row, calls = inspect(sample)
        groups[key].append(sample)
        name = key[0]
        if name not in corpora:
            corpora[name] = dict(corpus_sha256=row["corpus_sha256"], corpus_bytes=row["corpus_bytes"], corpus_files=row["corpus_files"], expected_identities=[identity(row["corpus_root"], name, slot) for slot in range(FACES[name])])
        queries[key] = dict(case=name, mode=key[1], opsz=key[2], selected_literal_identity=row["selected"], expected_filter_calls=calls)
    assert len(groups) == 22
    cases = []
    for recorded in data["cases"]:
        key = recorded["case"], recorded["mode"], recorded["opsz"]
        samples = groups[key]
        assert [(s["round"], s["variant"]) for s in samples] == [(r, label) for r in range(7) for label in (["base", "candidate"] if r % 2 == 0 else ["candidate", "base"])]
        for field in ["benchmark_source_sha256", "fixture_source_sha256", "production_matching_source_sha256", "input_sha256"]:
            assert len({s["report"][field] for s in samples}) == 1
        for field in ["selected", "corpus_sha256", "corpus_bytes", "corpus_files", "checksum", "filter_sequence_checksum"]:
            assert len({json.dumps(s["report"]["rows"][0][field], sort_keys=True) for s in samples}) == 1
        assert len({s["report"]["rows"][0]["snapshot"]["arena_capacity_bytes"] for s in samples}) == 1
        old = [s["report"]["rows"][0]["ns_per_query"] for s in samples if s["variant"] == "base"]
        new = [s["report"]["rows"][0]["ns_per_query"] for s in samples if s["variant"] == "candidate"]
        recomputed = dict(base_min=min(old), base_max=max(old), base_median=statistics.median(old), candidate_min=min(new), candidate_max=max(new), candidate_median=statistics.median(new), speedup=statistics.median(old) / statistics.median(new))
        for field, value in recomputed.items():
            assert math.isclose(recorded[field], value, rel_tol=1e-14)
        rss = {label:statistics.median(s["rss_bytes"] for s in samples if s["variant"] == label) for label in ["base", "candidate"]}
        assert recorded["rss_median"] == rss
        assert recorded["strict"] == (max(new) < min(old))
        assert recorded["time_gate"] == (recomputed["candidate_median"] <= recomputed["base_median"] * 1.02)
        assert recorded["rss_gate"] == (rss["candidate"] <= rss["base"] * 1.05)
        cases.append(dict(recorded, rss_ratio=rss["candidate"] / rss["base"]))
    preparation = []
    for name in FACES:
        samples = [s for group in groups.values() for s in group if s["report"]["rows"][0]["case"] == name]
        preparation.append(dict(case=name, snapshot=samples[0]["report"]["rows"][0]["snapshot"], cold_prepare_median_ns={label:statistics.median(s["report"]["rows"][0]["cold_prepare_ns"] for s in samples if s["variant"] == label) for label in ["base", "candidate"]}))
    modes = {}
    for name, selected in [("main_accept", [c for c in cases if c["case"] != "named_ttc" and c["mode"] == "preferred_accept"]), ("main_reject", [c for c in cases if c["mode"] == "preferred_reject"]), ("named_ttc_accept", [c for c in cases if c["case"] == "named_ttc"])]:
        speeds = [c["speedup"] for c in selected]
        modes[name] = dict(rows=len(speeds), min_speedup=min(speeds), max_speedup=max(speeds), geometric_mean_speedup=statistics.geometric_mean(speeds))
    assert data["quality_passed"] and data["all_time_gates"] and data["all_rss_gates"]
    assert all(c["strict"] and c["time_gate"] and c["rss_gate"] for c in cases)
    summary = dict(scope="offline recomputation of full retained catalog query fixture; no UI or industry claim", cases=cases, modes=modes, preparation=preparation, samples_checked=308, rounds=7, strict_rows=22, time_gate_rows=22, rss_gate_rows=22, max_median_rss_ratio=max(c["rss_ratio"] for c in cases), identity_and_trace_and_allocator_contracts_passed=True)
    Path(args.summary).write_text(json.dumps(summary, indent=2) + "\n")
    expected = dict(scope="source-derived expected corpus identities; selected literal identities copied from raw samples; ordered filter calls independently reconstructed and checksum-verified", corpora=corpora, queries=list(queries.values()))
    with Path(args.identities).open("wb") as stream:
        with gzip.GzipFile(filename="", mode="wb", fileobj=stream, compresslevel=9, mtime=0) as output:
            output.write((json.dumps(expected, indent=2) + "\n").encode())
    print(json.dumps({k:v for k,v in summary.items() if k not in ["cases", "preparation"]}, indent=2))


if __name__ == "__main__":
    main()
