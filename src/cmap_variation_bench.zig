//! Matched retained UVS benchmark of the real Cache.coversVariationSequence.
//! Build once: zig build-exe src/cmap_variation_bench.zig -O ReleaseFast -femit-bin=/tmp/fontz-uvs-bench
//! Run a case: /tmp/fontz-uvs-bench --iterations=8 --count=32768 --selectors=16
//! Omitting count/selectors runs their respective 1/8/256/32768 and 1/16/240 matrices.
//! Fixture generation, writes, independent expectations, and the legacy semantic
//! oracle precede every measurement. The first cache lookup includes file reads;
//! preparation_ns measures the first subsequent lookup for every present selector.
//! Warm timing includes only real cache lookups and the observable checksum.
const std = @import("std");
const coverage = @import("metadata/coverage_cache.zig");
const cmap = @import("metadata/cmap.zig");
const variation = @import("metadata/test_variation.zig");
const font = @import("metadata/test_font.zig");

const first_base: u32 = 0x10000;
const base_stride: u32 = 8;
const first_selector: u32 = 0xe0100;
const absent_selector: u21 = 0xfe00;
const num_glyphs: u16 = 4;
const kinds_per_selector = 8;
const samples_per_selector = 3;
const minimum_queries = 1536;

const Kind = enum { default, nondefault, gap, below, above, absent_selector, invalid_selector, invalid_base };
const Query = struct { base: u21, selector: u21, kind: Kind };
const KindCounts = struct {
    default: usize = 0,
    nondefault: usize = 0,
    gap: usize = 0,
    below: usize = 0,
    above: usize = 0,
    absent_selector: usize = 0,
    invalid_selector: usize = 0,
    invalid_base: usize = 0,

    fn add(self: *KindCounts, kind: Kind) void {
        switch (kind) {
            inline else => |value| @field(self, @tagName(value)) += 1,
        }
    }
};

/// This proof uses the designed Unicode sets, not either cmap implementation.
/// Each i has default [0x10000 + 8*i, +1], explicit nondefault +4, and
/// gaps +2/+3/+5/+6/+7. The nominal format13 group maps the whole fixture
/// domain to glyph 1; nondefaults map to glyph 2. Both are below maxp=4.
fn expectedCoverage(query: Query, count: usize, selector_count: usize) bool {
    const base: u32 = query.base;
    const selector: u32 = query.selector;
    if (base > 0x10ffff or (base >= 0xd800 and base <= 0xdfff)) return false;
    if (selector < first_selector or selector - first_selector >= selector_count) return false;
    if (base < first_base) return false;
    const delta = base - first_base;
    if (delta / base_stride >= count) return false;
    return switch (delta % base_stride) {
        0, 1 => 1 < num_glyphs,
        4 => 2 < num_glyphs,
        else => false,
    };
}

fn contribution(query: Query, hit: bool) u64 {
    // Include both scalar and selector so dropping either from a lookup changes
    // the expected checksum. Wrapping accumulation is defined for long runs.
    const key = @as(u64, query.base) * 257 + @as(u64, query.selector) * 17;
    return if (hit) key * 3 + 1 else key * 7 + 2;
}

fn buildCmap(allocator: std.mem.Allocator, count: usize, selector_count: usize) ![]u8 {
    const defaults = try allocator.alloc(variation.Range, count);
    defer allocator.free(defaults);
    const mappings = try allocator.alloc(variation.Mapping, count);
    defer allocator.free(mappings);
    for (defaults, mappings, 0..) |*range, *mapping, i| {
        const base = first_base + @as(u32, @intCast(i)) * base_stride;
        range.* = .{ .start = @intCast(base), .additional = 1 };
        mapping.* = .{ .base = @intCast(base + 4), .glyph = 2 };
    }
    const selectors = try allocator.alloc(variation.Selector, selector_count);
    defer allocator.free(selectors);
    for (selectors, 0..) |*selector, i| selector.* = .{
        .selector = @intCast(first_selector + @as(u32, @intCast(i))),
        .defaults = if (i == 0) defaults else &.{},
        .mappings = if (i == 0) mappings else &.{},
    };
    const nominal = [_]font.TestCoverageGroup{.{
        .start = first_base,
        .end = first_base + @as(u32, @intCast(count)) * base_stride - 1,
        .glyph = 1,
    }};
    const table = try variation.buildCmap(allocator, &nominal, selectors);
    errdefer allocator.free(table);
    const nominal_offset = std.mem.readInt(u32, table[8..12], .big);
    // The shared fixture builder emits format12. Keep its complete legal
    // header/group and change the format to 13: glyph stays 1 for every base,
    // with one constant-cost nominal group even when count is 32768.
    std.mem.writeInt(u16, table[nominal_offset..][0..2], 13, .big);
    const variation_offset = std.mem.readInt(u32, table[16..20], .big);
    const first_row = variation_offset + 10;
    for (1..selector_count) |i| {
        const row = first_row + i * 11;
        // Format14 offsets are relative to its subtable. Sharing each complete
        // list between selector records keeps the largest case below Cache's
        // byte limit; default and nondefault lists remain disjoint in storage
        // and Unicode sets. This exercises selector preparation independently.
        @memcpy(table[row + 3 ..][0..8], table[first_row + 3 ..][0..8]);
    }
    return table;
}

fn buildQueries(allocator: std.mem.Allocator, count: usize, selector_count: usize) ![]Query {
    const length = @max(minimum_queries, selector_count * samples_per_selector * kinds_per_selector);
    const queries = try allocator.alloc(Query, length);
    var state: u32 = 0x67ac1234;
    for (queries, 0..) |*query, i| {
        const selector_index = (i / kinds_per_selector) % selector_count;
        const round = i / (selector_count * kinds_per_selector);
        state = state *% 1664525 +% 1013904223;
        const index = switch (round) {
            0 => 0,
            1 => count / 2,
            2 => count - 1,
            else => @as(usize, state) % count,
        };
        const base = first_base + @as(u32, @intCast(index)) * base_stride;
        const selector: u21 = @intCast(first_selector + @as(u32, @intCast(selector_index)));
        const kind: Kind = @enumFromInt(i % kinds_per_selector);
        query.* = switch (kind) {
            .default => .{ .base = @intCast(base + (round & 1)), .selector = selector, .kind = kind },
            .nondefault => .{ .base = @intCast(base + 4), .selector = selector, .kind = kind },
            .gap => .{ .base = @intCast(base + 2), .selector = selector, .kind = kind },
            .below => .{ .base = @intCast(first_base - 1), .selector = selector, .kind = kind },
            .above => .{ .base = @intCast(first_base + @as(u32, @intCast(count)) * base_stride), .selector = selector, .kind = kind },
            .absent_selector => .{ .base = @intCast(base), .selector = absent_selector, .kind = kind },
            .invalid_selector => .{ .base = @intCast(base), .selector = 0xfe10, .kind = kind },
            .invalid_base => .{ .base = if (round & 1 == 0) 0xd800 else 0x110000, .selector = selector, .kind = kind },
        };
    }
    return queries;
}

fn stat(work: cmap.WorkStats, comptime field: []const u8) i64 {
    return if (@hasField(cmap.WorkStats, field)) @intCast(@field(work, field)) else -1;
}

fn run(init: std.process.Init, iterations: usize, count: usize, selector_count: usize) !void {
    const allocator = init.gpa;
    const table = try buildCmap(allocator, count, selector_count);
    defer allocator.free(table);
    const bytes = try font.buildTestFont(allocator, .{
        .family = "Retained UVS Bench",
        .postscript_name = "RetainedUVSBench-Regular",
        .cmap = table,
        .num_glyphs = num_glyphs,
    });
    defer allocator.free(bytes);
    const path = try std.fmt.allocPrint(allocator, "/tmp/fontz-cmap-variation-bench-{d}-{d}.ttf", .{ count, selector_count });
    defer allocator.free(path);
    try std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = path, .data = bytes });
    defer std.Io.Dir.deleteFileAbsolute(init.io, path) catch {};
    const queries = try buildQueries(allocator, count, selector_count);
    defer allocator.free(queries);
    var expected_checksum: u64 = 0;
    var kind_counts: KindCounts = .{};
    for (queries) |query| {
        const expected = expectedCoverage(query, count, selector_count);
        // Legacy full-table parsing remains an additional semantic oracle;
        // the expected answer above never depends on its output.
        if (cmap.tableCoversVariationSequence(table, query.base, query.selector, num_glyphs) != expected) return error.WrongFixture;
        expected_checksum +%= contribution(query, expected);
        kind_counts.add(query.kind);
    }

    var counted = std.testing.FailingAllocator.init(allocator, .{});
    var cache = coverage.Cache.init(counted.allocator());
    defer cache.deinit();
    const first = queries[0];
    const start_cold = std.Io.Clock.awake.now(init.io);
    const cold_result = try cache.coversVariationSequence(init.io, path, 0, first.base, first.selector, 1);
    const cold_ns = start_cold.durationTo(std.Io.Clock.awake.now(init.io)).toNanoseconds();
    if (cold_result != expectedCoverage(first, count, selector_count)) return error.WrongColdCoverage;
    const cold_reads = cache.reads;
    const cold_allocations = counted.allocations;

    var first_warm_selector_ns: i96 = 0;
    const start_preparation = std.Io.Clock.awake.now(init.io);
    for (0..selector_count) |i| {
        const selector: u21 = @intCast(first_selector + @as(u32, @intCast(i)));
        const start_selector = std.Io.Clock.awake.now(init.io);
        const result = try cache.coversVariationSequence(init.io, path, 0, @intCast(first_base), selector, 1);
        const selector_ns = start_selector.durationTo(std.Io.Clock.awake.now(init.io)).toNanoseconds();
        if (i == 0) first_warm_selector_ns = selector_ns;
        if (!result) return error.WrongPreparationCoverage;
    }
    const preparation_ns = start_preparation.durationTo(std.Io.Clock.awake.now(init.io)).toNanoseconds();
    const start_warmup = std.Io.Clock.awake.now(init.io);
    // Warm every query, including absent and invalid selectors, before taking
    // snapshots: no retained proof or memo entry can first appear in timing.
    for (queries) |query| {
        const result = try cache.coversVariationSequence(init.io, path, 0, query.base, query.selector, 1);
        if (result != expectedCoverage(query, count, selector_count)) return error.WrongWarmCoverage;
    }
    const warmup_ns = start_warmup.durationTo(std.Io.Clock.awake.now(init.io)).toNanoseconds();
    if (cache.entries.items.len != 1) return error.TableNotRetained;
    const reads = cache.reads;
    const allocations = counted.allocations;
    const allocated_bytes = counted.allocated_bytes;
    const freed_bytes = counted.freed_bytes;
    const deallocations = counted.deallocations;
    var checksum: u64 = 0;
    const start_warm = std.Io.Clock.awake.now(init.io);
    for (0..iterations) |_| for (queries) |query| {
        const hit = try cache.coversVariationSequence(init.io, path, 0, query.base, query.selector, 1);
        checksum +%= contribution(query, hit);
    };
    const warm_ns = start_warm.durationTo(std.Io.Clock.awake.now(init.io)).toNanoseconds();
    std.mem.doNotOptimizeAway(checksum);
    if (checksum != expected_checksum *% @as(u64, @intCast(iterations))) return error.WrongChecksum;
    if (!std.meta.eql(reads, cache.reads) or allocations != counted.allocations or
        allocated_bytes != counted.allocated_bytes or freed_bytes != counted.freed_bytes or
        deallocations != counted.deallocations) return error.WarmWork;

    // Optional instrumentation runs after timing and uses the same warmed
    // Cache API. Emit all fields too, so additions require no benchmark edits.
    var work: cmap.WorkStats = .{};
    var counted_queries: usize = 0;
    if (@hasDecl(coverage.Cache, "coversVariationSequenceCounted")) {
        for (queries) |query| {
            const result = try cache.coversVariationSequenceCounted(init.io, path, 0, query.base, query.selector, 1, &work);
            if (result != expectedCoverage(query, count, selector_count)) return error.WrongCountedCoverage;
            counted_queries += 1;
        }
    }
    if (!std.meta.eql(reads, cache.reads) or allocations != counted.allocations) return error.CountedWarmWork;
    const query_count = queries.len * iterations;
    var font_hash: [32]u8 = undefined;
    var cmap_hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &font_hash, .{});
    std.crypto.hash.sha2.Sha256.hash(table, &cmap_hash, .{});
    const font_sha = std.fmt.bytesToHex(font_hash, .lower);
    const cmap_sha = std.fmt.bytesToHex(cmap_hash, .lower);
    const json = try std.json.Stringify.valueAlloc(allocator, .{
        .driver = "Cache.coversVariationSequence",
        .font_sha256 = font_sha[0..],
        .cmap_sha256 = cmap_sha[0..],
        .quality_passed = true,
        .count = count,
        .counts = .{ .default_ranges = count, .nondefault_mappings = count, .probes = kind_counts },
        .selector_count = selector_count,
        .iterations = iterations,
        .probe_count = queries.len,
        .query_count = query_count,
        .warm_ns = warm_ns,
        .warm_ns_per_query = @as(f64, @floatFromInt(warm_ns)) / @as(f64, @floatFromInt(query_count)),
        .checksum = checksum,
        .expected_checksum = expected_checksum *% @as(u64, @intCast(iterations)),
        .cold_ns = cold_ns,
        .preparation_ns = preparation_ns,
        .warmup_ns = warmup_ns,
        .first_warm_selector_ns = first_warm_selector_ns,
        .preparation_queries = selector_count,
        .cold_reads = cold_reads,
        .cold_allocations = cold_allocations,
        .reads = reads,
        .alloc = allocations,
        .warm_reads = cache.reads.read_calls - reads.read_calls,
        .warm_opens = cache.reads.file_opens - reads.file_opens,
        .warm_allocations = counted.allocations - allocations,
        .allocated_bytes = allocated_bytes,
        .resident_bytes = cache.resident_bytes,
        .entry_size = @sizeOf(@TypeOf(cache.entries.items[0])),
        .nominal_format = @as(u16, 13),
        .nominal_groups = @as(usize, 1),
        .nominal_glyph = @as(u16, 1),
        .nominal_contract = "one legal constant-glyph format13 group isolates UVS cost; not a full default-font performance workload",
        .num_glyphs = num_glyphs,
        .shared_selector_payload = true,
        .counted_queries = counted_queries,
        .warm_work = work,
        .warm_validation_visits = stat(work, "variation_validation_visits"),
        .warm_lookup_visits = stat(work, "variation_lookup_visits"),
        .warm_selector_visits = stat(work, "variation_selector_visits"),
    }, .{});
    defer allocator.free(json);
    std.debug.print("{s}\n", .{json});
}

pub fn main(init: std.process.Init) !void {
    var args = try std.process.Args.Iterator.initAllocator(init.minimal.args, init.gpa);
    defer args.deinit();
    _ = args.skip();
    var iterations: usize = 8;
    var count: ?usize = null;
    var selector_count: ?usize = null;
    while (args.next()) |arg| {
        if (std.mem.startsWith(u8, arg, "--iterations=")) {
            iterations = try std.fmt.parseInt(usize, arg[13..], 10);
        } else if (std.mem.startsWith(u8, arg, "--count=")) {
            count = try std.fmt.parseInt(usize, arg[8..], 10);
        } else if (std.mem.startsWith(u8, arg, "--selectors=")) {
            selector_count = try std.fmt.parseInt(usize, arg[12..], 10);
        } else return error.UnknownArgument;
    }
    if (iterations == 0 or iterations > std.math.maxInt(usize) / (240 * samples_per_selector * kinds_per_selector)) return error.InvalidIterations;
    if (count) |value| if (value == 0 or value > 32768) return error.InvalidCount;
    if (selector_count) |value| if (value == 0 or value > 240) return error.InvalidSelectorCount;
    const counts = [_]usize{ 1, 8, 256, 32768 };
    const selector_counts = [_]usize{ 1, 16, 240 };
    const one_count = [_]usize{count orelse 1};
    const one_selector_count = [_]usize{selector_count orelse 1};
    const selected_counts: []const usize = if (count != null) &one_count else &counts;
    const selected_selector_counts: []const usize = if (selector_count != null) &one_selector_count else &selector_counts;
    for (selected_counts) |n| {
        for (selected_selector_counts) |s| try run(init, iterations, n, s);
    }
}
