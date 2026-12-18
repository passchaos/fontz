//! Real catalog coverage-filter benchmark, including owned path/key lookup.
//! Build: zig build-exe src/coverage_probes_bench.zig -O ReleaseFast -femit-bin=/tmp/fontz-coverage-probes-bench
//! Run: /tmp/fontz-coverage-probes-bench --iterations=100000 --capacity=64 --probes=32 --mode=mixed --case=pass
//! One iteration is ONE Filter.accept batch, including all probes until a miss.
//! All durations are nanoseconds from std.Io.Clock.awake; warm_ns_per_batch is
//! the complete Filter.accept cost, not a directly measured glyph-loop cost.
//! No arguments runs four small pass cases (capacity 1/64, probes 1/32).
//! Fixture files use stable names for matched comparisons; serialize runs.
//! This source also builds on the scalar/UVS-only cache baseline: counted
//! instrumentation detects the newer batch API without changing timed code.
const std = @import("std");
const coverage = @import("metadata/coverage_cache.zig");
const coverage_filter = @import("metadata/coverage_filter.zig");
const cmap = @import("metadata/cmap.zig");
const font = @import("metadata/test_font.zig");
const variation = @import("metadata/test_variation.zig");
const types = @import("types.zig");

const first_base: u21 = 0x10000;
const base_stride: u32 = 8;
const max_probes: usize = 32;
const last_base: u21 = first_base + max_probes * base_stride - 1;
const selector: u21 = 0xe0100;
const num_glyphs: u16 = 4;
const generation: u64 = 1;

const Mode = enum { scalar, mixed };
const Case = enum { pass, early_miss, late_miss };
const Face = struct { path: []const u8, face_index: u32 = 0 };
const Config = struct {
    iterations: usize = 10_000,
    capacity: usize,
    probes: usize,
    mode: Mode,
    case: Case = .pass,
};

const Snapshot = struct {
    hits: u64,
    misses: u64,
    stamp: u64,
    reads: cmap.ReadStats,
    allocations: usize,
    allocated_bytes: usize,
    deallocations: usize,
    freed_bytes: usize,

    fn take(cache: *const coverage.Cache, allocator: *const std.testing.FailingAllocator) Snapshot {
        return .{
            .hits = cache.hits,
            .misses = cache.misses,
            .stamp = cache.stamp,
            .reads = cache.reads,
            .allocations = allocator.allocations,
            .allocated_bytes = allocator.allocated_bytes,
            .deallocations = allocator.deallocations,
            .freed_bytes = allocator.freed_bytes,
        };
    }
};

const Delta = struct {
    hits: u64,
    misses: u64,
    stamp: u64,
    file_opens: u64,
    read_calls: u64,
    bytes_read: u64,
    allocations: usize,
    allocated_bytes: usize,
    deallocations: usize,
    freed_bytes: usize,

    fn between(before: Snapshot, after: Snapshot) Delta {
        return .{
            .hits = after.hits - before.hits,
            .misses = after.misses - before.misses,
            .stamp = after.stamp - before.stamp,
            .file_opens = after.reads.file_opens - before.reads.file_opens,
            .read_calls = after.reads.read_calls - before.reads.read_calls,
            .bytes_read = after.reads.bytes_read - before.reads.bytes_read,
            .allocations = after.allocations - before.allocations,
            .allocated_bytes = after.allocated_bytes - before.allocated_bytes,
            .deallocations = after.deallocations - before.deallocations,
            .freed_bytes = after.freed_bytes - before.freed_bytes,
        };
    }

    fn requireNoWarmWork(self: Delta) !void {
        if (self.file_opens != 0 or self.read_calls != 0 or self.bytes_read != 0 or
            self.allocations != 0 or self.allocated_bytes != 0 or
            self.deallocations != 0 or self.freed_bytes != 0 or self.misses != 0)
            return error.UnexpectedWarmWork;
    }
};

fn buildCmap(allocator: std.mem.Allocator) ![]u8 {
    var defaults: [max_probes]variation.Range = undefined;
    var mappings: [max_probes]variation.Mapping = undefined;
    for (&defaults, &mappings, 0..) |*range, *mapping, i| {
        const base: u21 = @intCast(first_base + @as(u32, @intCast(i)) * base_stride);
        range.* = .{ .start = base, .additional = 1 };
        mapping.* = .{ .base = base + 4, .glyph = 2 };
    }
    const nominal = [_]font.TestCoverageGroup{.{ .start = first_base, .end = last_base, .glyph = 1 }};
    const selectors = [_]variation.Selector{.{ .selector = selector, .defaults = &defaults, .mappings = &mappings }};
    const table = try variation.buildCmap(allocator, &nominal, &selectors);
    const nominal_offset = std.mem.readInt(u32, table[8..12], .big);
    // The builder supplies a complete legal format12 header/group. Format13
    // uses that same representation with constant glyph 1 across the group.
    std.mem.writeInt(u16, table[nominal_offset..][0..2], 13, .big);
    return table;
}

fn makeProbes(buffer: *[max_probes]types.CoverageProbe, config: Config) []const types.CoverageProbe {
    for (buffer[0..config.probes], 0..) |*probe, i| {
        const base: u21 = @intCast(first_base + @as(u32, @intCast(i)) * base_stride);
        // First probe always exercises the scalar entry; mixed batches then
        // alternate default UVS, nondefault UVS and nominal scalar coverage.
        probe.* = if (config.mode == .scalar or i == 0) .{
            .codepoint = base,
        } else switch (i % 3) {
            1 => .{ .codepoint = base, .variation_selector = selector },
            2 => .{ .codepoint = base + 4, .variation_selector = selector },
            else => .{ .codepoint = base + 2 },
        };
    }
    switch (config.case) {
        .pass => {},
        .early_miss => buffer[0].codepoint = first_base - 1,
        .late_miss => buffer[config.probes - 1].codepoint = last_base + 1,
    }
    return buffer[0..config.probes];
}

/// Independent set/glyph proof. This does not call a parser or cache.
fn expectedProbe(probe: types.CoverageProbe) bool {
    if (probe.codepoint < first_base or probe.codepoint > last_base) return false;
    if (probe.variation_selector) |value| {
        if (value != selector) return false;
        return switch ((@as(u32, probe.codepoint) - first_base) % base_stride) {
            0, 1 => 1 < num_glyphs,
            4 => 2 < num_glyphs,
            else => false,
        };
    }
    return 1 < num_glyphs;
}

fn probeSignature(probes: []const types.CoverageProbe) u64 {
    var signature: u64 = 0xcbf29ce484222325;
    for (probes, 0..) |probe, i| {
        signature = (signature ^ probe.codepoint) *% 0x100000001b3;
        signature = (signature ^ @as(u64, probe.variation_selector orelse 0)) *% 0x100000001b3;
        signature = (signature ^ @as(u64, @intCast(i))) *% 0x100000001b3;
    }
    return signature;
}

fn contribution(signature: u64, accepted: bool) u64 {
    // Results differ by exactly one, so an incorrect result cannot disappear
    // in the wrapping checksum for any admitted iteration count.
    return signature *% 3 +% @as(u64, if (accepted) 1 else 2);
}

fn workStat(work: cmap.WorkStats, comptime field: []const u8) i64 {
    return if (@hasField(cmap.WorkStats, field)) @intCast(@field(work, field)) else -1;
}

fn countedAccept(filter: *const coverage_filter.Filter, face: Face, work: *cmap.WorkStats) !bool {
    const first = types.CoverageProbe{ .codepoint = filter.codepoint, .variation_selector = filter.variation_selector };
    if (@hasDecl(coverage.Cache, "coversProbesCounted")) {
        return filter.cache.coversProbesCounted(filter.io, face.path, face.face_index, first, filter.probes, filter.epoch, work);
    }
    // Instrument the baseline's actual scalar/UVS cache APIs, including each
    // repeated path lookup. Timed execution always calls the real Filter.
    if (!try countedProbe(filter, face, first, work)) return false;
    for (filter.probes) |probe| if (!try countedProbe(filter, face, probe, work)) return false;
    return true;
}

fn countedProbe(filter: *const coverage_filter.Filter, face: Face, probe: types.CoverageProbe, work: *cmap.WorkStats) !bool {
    if (probe.variation_selector) |value|
        return filter.cache.coversVariationSequenceCounted(filter.io, face.path, face.face_index, probe.codepoint, value, filter.epoch, work);
    return filter.cache.coversCodepointCounted(filter.io, face.path, face.face_index, probe.codepoint, filter.epoch, work);
}

fn run(init: std.process.Init, config: Config) !void {
    const allocator = init.gpa;
    const table = try buildCmap(allocator);
    defer allocator.free(table);
    const bytes = try font.buildTestFont(allocator, .{
        .family = "Coverage Probes Bench",
        .postscript_name = "CoverageProbesBench-Regular",
        .cmap = table,
        .num_glyphs = num_glyphs,
    });
    defer allocator.free(bytes);
    var buffer: [max_probes]types.CoverageProbe = undefined;
    const probes = makeProbes(&buffer, config);
    var expected = true;
    var executed_probes: usize = 0;
    var scalar_probes: usize = 0;
    var default_uvs_probes: usize = 0;
    var nondefault_uvs_probes: usize = 0;
    for (probes) |probe| {
        const covered = expectedProbe(probe);
        if (!probe.valid()) return error.InvalidFixtureProbe;
        const oracle = if (probe.variation_selector) |value|
            cmap.tableCoversVariationSequence(table, probe.codepoint, value, num_glyphs)
        else
            cmap.tableCoversBounded(table, probe.codepoint, num_glyphs);
        if (oracle != covered) return error.WrongFixture;
        if (expected) {
            executed_probes += 1;
            expected = covered;
        }
        if (probe.variation_selector != null) {
            if (probe.codepoint >= first_base and (probe.codepoint - first_base) % base_stride == 4)
                nondefault_uvs_probes += 1
            else
                default_uvs_probes += 1;
        } else scalar_probes += 1;
    }
    if (expected != (config.case == .pass)) return error.WrongIndependentExpectation;

    // Every entry owns a different real path identity pointing to the same
    // complete SFNT bytes. No fabricated TTC indexes or missing-font entries.
    var paths: [coverage.max_entries][]u8 = undefined;
    var path_count: usize = 0;
    defer for (paths[0..path_count]) |path| {
        std.Io.Dir.deleteFileAbsolute(init.io, path) catch {};
        allocator.free(path);
    };
    for (0..config.capacity) |i| {
        const path = try std.fmt.allocPrint(allocator, "/tmp/fontz-coverage-probes-bench-cap{d:0>2}-slot{d:0>2}.ttf", .{ config.capacity, i });
        paths[i] = path;
        path_count += 1;
        try std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = path, .data = bytes });
    }
    var counted_allocator = std.testing.FailingAllocator.init(allocator, .{});
    var cache = coverage.Cache.initWithLimits(counted_allocator.allocator(), .{ .entries = config.capacity });
    defer cache.deinit();
    const before_cold = Snapshot.take(&cache, &counted_allocator);
    const cold_start = std.Io.Clock.awake.now(init.io);
    for (paths[0..path_count]) |path| {
        if (!try cache.coversCodepoint(init.io, path, 0, first_base, generation)) return error.WrongColdCoverage;
    }
    const cold_ns = cold_start.durationTo(std.Io.Clock.awake.now(init.io)).toNanoseconds();
    const after_cold = Snapshot.take(&cache, &counted_allocator);
    const cold_delta = Delta.between(before_cold, after_cold);
    if (cache.entries.items.len != config.capacity) return error.CacheNotFilled;
    for (cache.entries.items, paths[0..path_count]) |entry, path| {
        if (entry.table == null or entry.face_index != 0 or !std.mem.eql(u8, entry.path, path) or entry.path.ptr == path.ptr)
            return error.WrongOwnedPathIdentity;
    }
    const target_slot = config.capacity - 1;
    const face = Face{ .path = paths[target_slot] };
    const filter = coverage_filter.Filter{
        .cache = &cache,
        .io = init.io,
        .codepoint = probes[0].codepoint,
        .variation_selector = probes[0].variation_selector,
        .probes = probes[1..],
        .epoch = generation,
    };

    const first_start = std.Io.Clock.awake.now(init.io);
    const first_result = try filter.accept(face);
    const first_ns = first_start.durationTo(std.Io.Clock.awake.now(init.io)).toNanoseconds();
    const after_first = Snapshot.take(&cache, &counted_allocator);
    if (first_result != expected) return error.WrongFirstBatch;
    const preparation_start = std.Io.Clock.awake.now(init.io);
    const preparation_result = try filter.accept(face);
    const preparation_ns = preparation_start.durationTo(std.Io.Clock.awake.now(init.io)).toNanoseconds();
    const before_warm = Snapshot.take(&cache, &counted_allocator);
    if (preparation_result != expected) return error.WrongPreparationBatch;
    const preparation_delta = Delta.between(after_first, before_warm);
    try preparation_delta.requireNoWarmWork();

    const signature = probeSignature(probes);
    var checksum: u64 = 0;
    const warm_start = std.Io.Clock.awake.now(init.io);
    for (0..config.iterations) |_| {
        const accepted = try filter.accept(face);
        checksum +%= contribution(signature, accepted);
    }
    const warm_ns = warm_start.durationTo(std.Io.Clock.awake.now(init.io)).toNanoseconds();
    std.mem.doNotOptimizeAway(checksum);
    const after_warm = Snapshot.take(&cache, &counted_allocator);
    const warm_delta = Delta.between(before_warm, after_warm);
    try warm_delta.requireNoWarmWork();
    const expected_checksum = contribution(signature, expected) *% @as(u64, @intCast(config.iterations));
    if (checksum != expected_checksum) return error.WrongChecksum;

    // The optional counted sample is outside timing, with the same warmed
    // cache and early/late termination as Filter.accept.
    var work: cmap.WorkStats = .{};
    const counted_result = try countedAccept(&filter, face, &work);
    if (counted_result != expected) return error.WrongCountedBatch;
    const after_counted = Snapshot.take(&cache, &counted_allocator);
    const counted_delta = Delta.between(after_warm, after_counted);
    try counted_delta.requireNoWarmWork();
    if (!std.mem.eql(u8, cache.entries.items[target_slot].path, face.path)) return error.TargetSlotChanged;

    var font_hash: [32]u8 = undefined;
    var cmap_hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &font_hash, .{});
    std.crypto.hash.sha2.Sha256.hash(table, &cmap_hash, .{});
    const font_sha = std.fmt.bytesToHex(font_hash, .lower);
    const cmap_sha = std.fmt.bytesToHex(cmap_hash, .lower);
    const json = try std.json.Stringify.valueAlloc(allocator, .{
        .driver = "coverage_filter.Filter.accept",
        .timer = "std.Io.Clock.awake",
        .duration_unit = "ns",
        .font_sha256 = font_sha[0..],
        .cmap_sha256 = cmap_sha[0..],
        .font_bytes = bytes.len,
        .capacity = config.capacity,
        .resident_entries = cache.entries.items.len,
        .target_slot = target_slot,
        .target_face_index = face.face_index,
        .distinct_owned_paths = true,
        .probe_count = config.probes,
        .mode = @tagName(config.mode),
        .case = @tagName(config.case),
        .probe_types = .{ .scalar = scalar_probes, .default_uvs = default_uvs_probes, .nondefault_uvs = nondefault_uvs_probes },
        .executed_probes_per_batch = executed_probes,
        .iterations = config.iterations,
        .query_iterations = config.iterations,
        .batch_count = config.iterations,
        .warm_query_count = config.iterations * executed_probes,
        .cold_fill_ns = cold_ns,
        .cold_fill_queries = config.capacity,
        .cold_fill = cold_delta,
        .first_batch_ns = first_ns,
        .first_batch = Delta.between(after_cold, after_first),
        .preparation_ns = preparation_ns,
        .preparation_batches = @as(usize, 1),
        .preparation = preparation_delta,
        .warmup_filter_batches = @as(usize, 2),
        .warm_ns = warm_ns,
        .warm_ns_per_batch = @as(f64, @floatFromInt(warm_ns)) / @as(f64, @floatFromInt(config.iterations)),
        .warm = warm_delta,
        .checksum = checksum,
        .expected_checksum = expected_checksum,
        .checksum_quality = .{ .passed = true, .independent_expected = expected, .legacy_oracle_passed = true, .first_batch = first_result, .preparation_batch = preparation_result, .counted_batch = counted_result },
        .quality_passed = true,
        .counted_batches = @as(usize, 1),
        .counted_driver = if (@hasDecl(coverage.Cache, "coversProbesCounted")) "Cache.coversProbesCounted" else "Cache.coversCodepointCounted/coversVariationSequenceCounted",
        .counted = counted_delta,
        .counted_work = work,
        .cache_entry_visits_available = @hasField(cmap.WorkStats, "cache_entry_visits"),
        .cache_entry_visits_per_counted_batch = workStat(work, "cache_entry_visits"),
        .resident_bytes = cache.resident_bytes,
        .entry_size = @sizeOf(@TypeOf(cache.entries.items[0])),
        .nominal_format = @as(u16, 13),
        .nominal_groups = @as(usize, 1),
        .nominal_glyph = @as(u16, 1),
        .nondefault_glyph = @as(u16, 2),
        .num_glyphs = num_glyphs,
        .fixture_contract = "one legal constant-glyph format13 group and format14 default/nondefault mappings; isolates key lookup and batch overhead, not a full system-font workload",
    }, .{});
    defer allocator.free(json);
    std.debug.print("{s}\n", .{json});
}

pub fn main(init: std.process.Init) !void {
    var args = try std.process.Args.Iterator.initAllocator(init.minimal.args, init.gpa);
    defer args.deinit();
    _ = args.skip();
    var iterations: usize = 10_000;
    var capacity: ?usize = null;
    var probe_count: ?usize = null;
    var mode: ?Mode = null;
    var case: Case = .pass;
    while (args.next()) |arg| {
        if (std.mem.startsWith(u8, arg, "--iterations=")) {
            iterations = try std.fmt.parseInt(usize, arg[13..], 10);
        } else if (std.mem.startsWith(u8, arg, "--capacity=")) {
            capacity = try std.fmt.parseInt(usize, arg[11..], 10);
        } else if (std.mem.startsWith(u8, arg, "--probes=")) {
            probe_count = try std.fmt.parseInt(usize, arg[9..], 10);
        } else if (std.mem.startsWith(u8, arg, "--mode=")) {
            mode = std.meta.stringToEnum(Mode, arg[7..]) orelse return error.InvalidMode;
        } else if (std.mem.startsWith(u8, arg, "--case=")) {
            case = std.meta.stringToEnum(Case, arg[7..]) orelse return error.InvalidCase;
        } else return error.UnknownArgument;
    }
    if (iterations == 0 or iterations > std.math.maxInt(usize) / max_probes) return error.InvalidIterations;
    if (capacity) |value| if (value == 0 or value > coverage.max_entries) return error.InvalidCapacity;
    if (probe_count) |value| if (value == 0 or value > max_probes) return error.InvalidProbes;
    if (capacity != null or probe_count != null or mode != null or case != .pass) {
        try run(init, .{
            .iterations = iterations,
            .capacity = capacity orelse 64,
            .probes = probe_count orelse 32,
            .mode = mode orelse .mixed,
            .case = case,
        });
        return;
    }
    // A short smoke matrix; choose explicit CLI options for matched A/B runs.
    for ([_]usize{ 1, 64 }) |cap| {
        try run(init, .{ .iterations = iterations, .capacity = cap, .probes = 1, .mode = .scalar });
        try run(init, .{ .iterations = iterations, .capacity = cap, .probes = 32, .mode = .mixed });
    }
}
