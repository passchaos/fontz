const std = @import("std");
const plans = @import("cmap_variation_plan.zig");
const variation = @import("cmap_variation.zig");
const cmap = @import("cmap.zig");
const coverage = @import("coverage_cache.zig");
const fixture = @import("test_variation.zig");
const font = @import("test_font.zig");
const a = std.testing.allocator;
const io = std.testing.io;

fn tableFor(count: usize) ![]u8 {
    const defaults = try a.alloc(fixture.Range, count);
    defer a.free(defaults);
    const mappings = try a.alloc(fixture.Mapping, count);
    defer a.free(mappings);
    for (defaults, mappings, 0..) |*range, *mapping, index| {
        const base: u21 = @intCast(0x10000 + index * 4);
        range.* = .{ .start = base + 1, .additional = 1 };
        mapping.* = .{ .base = base, .glyph = 2 };
    }
    const table = try fixture.buildCmap(a, &.{.{ .start = 0x10000, .end = @intCast(0x10000 + count * 4), .glyph = 1 }}, &.{.{ .selector = 0xe0100, .defaults = defaults, .mappings = mappings }});
    const offset = std.mem.readInt(u32, table[8..12], .big);
    std.mem.writeInt(u16, table[offset..][0..2], 13, .big);
    return table;
}

fn writeTable(tmp: *std.testing.TmpDir, table: []const u8) ![]u8 {
    return writeNamedTable(tmp, "font.ttf", table);
}

fn writeNamedTable(tmp: *std.testing.TmpDir, name: []const u8, table: []const u8) ![]u8 {
    const bytes = try font.buildTestFont(a, .{ .family = "Retained UVS", .cmap = table, .num_glyphs = 4 });
    defer a.free(bytes);
    try tmp.dir.writeFile(io, .{ .sub_path = name, .data = bytes });
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(io, &buffer);
    return std.fs.path.join(a, &.{ buffer[0..len], name });
}

test "variation sequence retained plan preserves independent explicit default and gap mappings" {
    for ([_]usize{ 1, 8, 9, 256, 32768 }) |count| {
        const table = try tableFor(count);
        defer a.free(table);
        var plan = plans.Plan.init(false, table, 4, null);
        // A valid row with an absent first base must not become an invalid row.
        try std.testing.expectEqual(variation.Mapping.unsupported, plan.lookup(false, table, 0x10003, 0xe0100, null));
        for (0..count * 4) |relative| {
            const expected: variation.Mapping = switch (relative % 4) {
                0 => .{ .nondefault = 2 },
                1, 2 => .default,
                else => .unsupported,
            };
            const base: u21 = @intCast(0x10000 + relative);
            try std.testing.expectEqual(expected, plan.lookup(false, table, base, 0xe0100, null));
            if (count <= 9) try std.testing.expectEqual(expected, variation.lookup(table, base, 0xe0100, 4));
        }
        for ([_]u21{ 0xffff, @intCast(0x10000 + count * 4), 0x10ffff, 0xd800, 0x110000 }) |base| {
            try std.testing.expectEqual(variation.Mapping.unsupported, plan.lookup(false, table, base, 0xe0100, null));
        }
        for ([_]u21{ 0xfe00, 0xe0101, 0xe01ef, 0xfe10 }) |selector| {
            try std.testing.expectEqual(variation.Mapping.unsupported, plan.lookup(false, table, 0x10000, selector, null));
        }
    }
}

test "variation sequence retained row proof isolates malformed siblings and caches invalid tails" {
    const table = try fixture.buildCmap(a, &.{}, &.{
        .{ .selector = 0xfe00, .mappings = &.{.{ .base = 'A', .glyph = 2 }} },
        .{ .selector = 0xfe01, .mappings = &.{ .{ .base = 'A', .glyph = 2 }, .{ .base = 'Z', .glyph = 4 } } },
    });
    defer a.free(table);
    var prep: cmap.WorkStats = .{};
    var plan = plans.Plan.init(true, table, 4, &prep);
    try std.testing.expect(prep.variation_selector_visits > 0);
    try std.testing.expectEqual(@as(u64, 0), prep.variation_validation_visits);
    try std.testing.expectEqual(variation.Mapping{ .nondefault = 2 }, plan.lookup(false, table, 'A', 0xfe00, null));
    var work: cmap.WorkStats = .{};
    try std.testing.expectEqual(variation.Mapping.unsupported, plan.lookup(true, table, 'A', 0xfe01, &work));
    try std.testing.expect(work.variation_validation_visits > 0);
    work = .{};
    try std.testing.expectEqual(variation.Mapping.unsupported, plan.lookup(true, table, 'Z', 0xfe01, &work));
    try std.testing.expectEqual(@as(u64, 0), work.variation_validation_visits);
    try std.testing.expectEqual(variation.Mapping{ .nondefault = 2 }, plan.lookup(true, table, 'A', 0xfe00, &work));
    try std.testing.expectEqual(@as(u64, 0), work.variation_selector_visits);
}

test "variation sequence retained headers preserve complete malformed directory rejection" {
    const table = try fixture.buildCmap(a, &.{}, &.{
        .{ .selector = 0xfe00, .mappings = &.{.{ .base = 'A', .glyph = 2 }} },
        .{ .selector = 0xfe01 },
    });
    defer a.free(table);
    for (0..table.len) |length| {
        var plan = plans.Plan.init(false, table[0..length], 4, null);
        try std.testing.expectEqual(variation.lookup(table[0..length], 'A', 0xfe00, 4), plan.lookup(false, table[0..length], 'A', 0xfe00, null));
    }
    const offset = std.mem.readInt(u32, table[8..12], .big);
    for ([_]u21{ 0xfe00, 0xfdf0, 0xfe10 }) |selector| {
        fixture.writeU24(table[offset + 21 ..][0..3], selector);
        var plan = plans.Plan.init(false, table, 4, null);
        try std.testing.expectEqual(variation.Mapping.unsupported, plan.lookup(false, table, 'A', 0xfe00, null));
    }
}

test "variation sequence retained selectors share complete payload proof" {
    const table = try fixture.buildCmap(a, &.{}, &.{
        .{ .selector = 0xfe00, .defaults = &.{.{ .start = 'A' }}, .mappings = &.{.{ .base = 'B', .glyph = 2 }} },
        .{ .selector = 0xfe01 },
    });
    defer a.free(table);
    const offset = std.mem.readInt(u32, table[8..12], .big);
    @memcpy(table[offset + 24 ..][0..8], table[offset + 13 ..][0..8]);
    var plan = plans.Plan.init(false, table, 4, null);
    var first: cmap.WorkStats = .{};
    try std.testing.expectEqual(variation.Mapping.default, plan.lookup(true, table, 'A', 0xfe00, &first));
    try std.testing.expect(first.variation_validation_visits > 0);
    var second: cmap.WorkStats = .{};
    try std.testing.expectEqual(variation.Mapping{ .nondefault = 2 }, plan.lookup(true, table, 'B', 0xfe01, &second));
    try std.testing.expectEqual(@as(u64, 0), second.variation_validation_visits);
    try std.testing.expectEqual(variation.lookup(table, 'B', 0xfe01, 4), plan.lookup(false, table, 'B', 0xfe01, null));
}

test "variation sequence retained cache warm work is logarithmic with no IO or allocations" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const table = try tableFor(32768);
    defer a.free(table);
    const path = try writeTable(&tmp, table);
    defer a.free(path);
    var allocator = std.testing.FailingAllocator.init(a, .{});
    var cache = coverage.Cache.init(allocator.allocator());
    defer cache.deinit();
    try std.testing.expect(try cache.coversVariationSequence(io, path, 0, 0x10000, 0xe0100, 1));
    try std.testing.expect(try cache.coversVariationSequence(io, path, 0, 0x10001, 0xe0100, 1));
    const reads = cache.reads;
    const allocations = allocator.allocations;
    const bytes = allocator.allocated_bytes;
    for ([_]u21{ 0x10000, 0x10001, 0x1fffd, 0x2fffc, 0x2fffe, 0x2ffff, 0xffff, 0x30000 }) |base| {
        var work: cmap.WorkStats = .{};
        try std.testing.expectEqual(cmap.tableCoversVariationSequence(table, base, 0xe0100, 4), try cache.coversVariationSequenceCounted(io, path, 0, base, 0xe0100, 1, &work));
        try std.testing.expectEqual(@as(u64, 0), work.variation_selector_visits);
        try std.testing.expectEqual(@as(u64, 0), work.variation_validation_visits);
        try std.testing.expect(work.variation_lookup_visits <= 34);
    }
    try std.testing.expectEqual(reads, cache.reads);
    try std.testing.expectEqual(allocations, allocator.allocations);
    try std.testing.expectEqual(bytes, allocator.allocated_bytes);
    cache.clear();
    try std.testing.expectEqual(@as(usize, 0), cache.resident_bytes);
}

test "variation sequence retained plan budget and OOM preserve coverage and retry" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const table = try tableFor(8);
    defer a.free(table);
    const path = try writeTable(&tmp, table);
    defer a.free(path);
    const base_bytes = table.len + path.len;
    var bounded = coverage.Cache.initWithLimits(a, .{ .bytes = base_bytes });
    defer bounded.deinit();
    for ([_]u21{ 0x10000, 0x10001, 0x1001c, 0x1001d, 0x1001f }) |base| {
        try std.testing.expectEqual(cmap.tableCoversVariationSequence(table, base, 0xe0100, 4), try bounded.coversVariationSequence(io, path, 0, base, 0xe0100, 1));
        try std.testing.expectEqual(base_bytes, bounded.resident_bytes);
    }
    var fallback_work: cmap.WorkStats = .{};
    try std.testing.expect(try bounded.coversVariationSequenceCounted(io, path, 0, 0x10001, 0xe0100, 1, &fallback_work));
    try std.testing.expect(fallback_work.variation_selector_visits > 0);
    try std.testing.expect(fallback_work.variation_validation_visits > 0);
    var allocator = std.testing.FailingAllocator.init(a, .{});
    var cache = coverage.Cache.init(allocator.allocator());
    defer cache.deinit();
    try std.testing.expect(try cache.coversVariationSequence(io, path, 0, 0x10001, 0xe0100, 1));
    allocator.fail_index = allocator.allocations;
    try std.testing.expect(try cache.coversVariationSequence(io, path, 0, 0x10001, 0xe0100, 1));
    try std.testing.expect(allocator.has_induced_failure);
    try std.testing.expectEqual(base_bytes, cache.resident_bytes);
    allocator.fail_index = std.math.maxInt(usize);
    try std.testing.expect(try cache.coversVariationSequence(io, path, 0, 0x10001, 0xe0100, 1));
    try std.testing.expect(cache.resident_bytes > base_bytes);
    try std.testing.expect(cache.resident_bytes <= cache.limits.bytes);
}

test "variation sequence nominal preparation needs no allocation after mapping proof" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const table = try tableFor(8);
    defer a.free(table);
    const path = try writeTable(&tmp, table);
    defer a.free(path);
    const base_bytes = table.len + path.len;
    var allocator = std.testing.FailingAllocator.init(a, .{});
    var cache = coverage.Cache.init(allocator.allocator());
    defer cache.deinit();
    try std.testing.expect(try cache.coversVariationSequence(io, path, 0, 0x10000, 0xe0100, 1));
    try std.testing.expect(try cache.coversVariationSequence(io, path, 0, 0x10000, 0xe0100, 1));
    const mapping_bytes = @sizeOf(@TypeOf(cache.entries.items[0].variation.?.*));
    const allocations = allocator.allocations;
    allocator.fail_index = allocations;
    var first: cmap.WorkStats = .{};
    try std.testing.expect(try cache.coversVariationSequenceCounted(io, path, 0, 0x10001, 0xe0100, 1, &first));
    try std.testing.expect(first.encoding_records > 0);
    try std.testing.expectEqual(allocations, allocator.allocations);
    try std.testing.expect(!allocator.has_induced_failure);
    var work: cmap.WorkStats = .{};
    try std.testing.expect(try cache.coversVariationSequenceCounted(io, path, 0, 0x10002, 0xe0100, 1, &work));
    try std.testing.expectEqual(@as(u64, 0), work.encoding_records);
    try std.testing.expectEqual(@as(u64, 0), work.variation_validation_visits);
    try std.testing.expectEqual(base_bytes + mapping_bytes, cache.resident_bytes);
    var bounded = coverage.Cache.initWithLimits(a, .{ .bytes = base_bytes + mapping_bytes - 1 });
    defer bounded.deinit();
    try std.testing.expect(try bounded.coversVariationSequence(io, path, 0, 0x10001, 0xe0100, 1));
    work = .{};
    try std.testing.expect(try bounded.coversVariationSequenceCounted(io, path, 0, 0x10002, 0xe0100, 1, &work));
    try std.testing.expect(work.encoding_records > 0 and work.linear_queries > 0 and work.variation_validation_visits > 0);
    try std.testing.expectEqual(base_bytes, bounded.resident_bytes);
}

test "variation sequence byte LRU releases retained plans and accounts remaining entry" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const table = try tableFor(8);
    defer a.free(table);
    const first = try writeNamedTable(&tmp, "font.ttf", table);
    defer a.free(first);
    const second = try writeNamedTable(&tmp, "second.ttf", table);
    defer a.free(second);
    var sample = coverage.Cache.init(a);
    defer sample.deinit();
    try std.testing.expect(try sample.coversVariationSequence(io, first, 0, 0x10001, 0xe0100, 1));
    try std.testing.expect(try sample.coversVariationSequence(io, first, 0, 0x10001, 0xe0100, 1));
    const overhead = sample.resident_bytes - table.len - first.len;
    const limit = table.len + @max(first.len, second.len) + overhead;
    var cache = coverage.Cache.initWithLimits(a, .{ .bytes = limit });
    defer cache.deinit();
    try std.testing.expect(try cache.coversVariationSequence(io, first, 0, 0x10001, 0xe0100, 1));
    try std.testing.expect(try cache.coversVariationSequence(io, first, 0, 0x10001, 0xe0100, 1));
    try std.testing.expectEqual(table.len + first.len + overhead, cache.resident_bytes);
    try std.testing.expect(try cache.coversVariationSequence(io, second, 0, 0x10001, 0xe0100, 1));
    try std.testing.expectEqual(@as(usize, 1), cache.entries.items.len);
    try std.testing.expectEqualStrings(second, cache.entries.items[0].path);
    try std.testing.expectEqual(table.len + second.len, cache.resident_bytes);
    try std.testing.expect(try cache.coversVariationSequence(io, second, 0, 0x10001, 0xe0100, 1));
    try std.testing.expectEqual(table.len + second.len + overhead, cache.resident_bytes);
    try std.testing.expectEqual(@as(u64, 2), cache.reads.file_opens);
    cache.clear();
    try std.testing.expectEqual(@as(usize, 0), cache.resident_bytes);
    try std.testing.expectEqual(@as(usize, 0), cache.entries.items.len);
}
