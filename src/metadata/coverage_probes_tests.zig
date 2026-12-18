const std = @import("std");
const coverage = @import("coverage_cache.zig");
const cmap = @import("cmap.zig");
const types = @import("../types.zig");
const font = @import("test_font.zig");
const variation = @import("test_variation.zig");
const a = std.testing.allocator;
const io = std.testing.io;

const first = types.CoverageProbe{ .codepoint = 'A' };
const rest = [_]types.CoverageProbe{
    .{ .codepoint = 'Z' },
    .{ .codepoint = 0x2764, .variation_selector = 0xfe0f },
    .{ .codepoint = 0x4e2d, .variation_selector = 0xe0100 },
    .{ .codepoint = 'B' },
};

fn bytesFor() ![]u8 {
    const table = try variation.buildCmap(a, &.{
        .{ .start = 'A', .end = 'Z', .glyph = 1 },
        .{ .start = 0x2764, .end = 0x2764, .glyph = 1 },
    }, &.{
        .{ .selector = 0xfe0f, .defaults = &.{.{ .start = 0x2764 }} },
        .{ .selector = 0xe0100, .mappings = &.{.{ .base = 0x4e2d, .glyph = 2 }} },
    });
    defer a.free(table);
    const offset = std.mem.readInt(u32, table[8..12], .big);
    std.mem.writeInt(u16, table[offset..][0..2], 13, .big);
    return font.buildTestFont(a, .{ .family = "Coverage Probes", .cmap = table, .num_glyphs = 4 });
}

fn write(tmp: *std.testing.TmpDir, name: []const u8, bytes: []const u8) ![]u8 {
    try tmp.dir.writeFile(io, .{ .sub_path = name, .data = bytes });
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(io, &buffer);
    return std.fs.path.join(a, &.{ buffer[0..len], name });
}

fn single(cache: *coverage.Cache, path: []const u8, face: u32, probe: types.CoverageProbe, generation: u64) !bool {
    return if (probe.variation_selector) |selector|
        cache.coversVariationSequence(io, path, face, probe.codepoint, selector, generation)
    else
        cache.coversCodepoint(io, path, face, probe.codepoint, generation);
}

fn sequential(cache: *coverage.Cache, path: []const u8, face: u32, primary: types.CoverageProbe, probes: []const types.CoverageProbe, generation: u64) !bool {
    if (!try single(cache, path, face, primary, generation)) return false;
    for (probes) |probe| if (!try single(cache, path, face, probe, generation)) return false;
    return true;
}

fn stateEqual(reference: *const coverage.Cache, batch: *const coverage.Cache) !void {
    try std.testing.expectEqual(reference.reads, batch.reads);
    try std.testing.expectEqual(reference.hits, batch.hits);
    try std.testing.expectEqual(reference.misses, batch.misses);
    try std.testing.expectEqual(reference.stamp, batch.stamp);
    try std.testing.expectEqual(reference.generation, batch.generation);
    try std.testing.expectEqual(reference.resident_bytes, batch.resident_bytes);
    try std.testing.expectEqual(reference.entries.items.len, batch.entries.items.len);
    for (reference.entries.items, batch.entries.items) |left, right| {
        try std.testing.expectEqualStrings(left.path, right.path);
        try std.testing.expectEqual(left.face_index, right.face_index);
        try std.testing.expectEqual(left.stamp, right.stamp);
        try std.testing.expectEqual(left.num_glyphs, right.num_glyphs);
        try std.testing.expectEqual(left.glyph_count_loaded, right.glyph_count_loaded);
        try std.testing.expectEqual(left.scalar_plan.order, right.scalar_plan.order);
        try std.testing.expectEqual(left.variation != null, right.variation != null);
    }
}

fn compare(reference: *coverage.Cache, batch: *coverage.Cache, path: []const u8, face: u32, primary: types.CoverageProbe, probes: []const types.CoverageProbe, generation: u64) !void {
    const expected = sequential(reference, path, face, primary, probes, generation);
    const actual = batch.coversProbes(io, path, face, primary, probes, generation);
    if (expected) |value| {
        try std.testing.expectEqual(value, try actual);
    } else |err| {
        try std.testing.expectError(err, actual);
    }
    try stateEqual(reference, batch);
}

test "coverage probes cold warm and mixed scalar UVS preserve ordered observations" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const bytes = try bytesFor();
    defer a.free(bytes);
    const path = try write(&tmp, "font.ttf", bytes);
    defer a.free(path);
    var reference = coverage.Cache.init(a);
    defer reference.deinit();
    var batch = coverage.Cache.init(a);
    defer batch.deinit();
    try compare(&reference, &batch, path, 0, first, &rest, 1);
    try compare(&reference, &batch, path, 0, first, &rest, 1);
    try compare(&reference, &batch, path, 0, rest[2], &.{ first, rest[1], rest[0] }, 1);
    try compare(&reference, &batch, path, 0, first, &.{}, 1);
    // Scalar first use reads cmap; the first later UVS lazily opens maxp once.
    try std.testing.expectEqual(@as(u64, 2), batch.reads.file_opens);
    try std.testing.expect(try batch.coversProbes(io, path, 0, first, &rest, 1));
}

test "coverage probes invalid and missing probes preserve short circuit and prefix IO" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const bytes = try bytesFor();
    defer a.free(bytes);
    const path = try write(&tmp, "font.ttf", bytes);
    defer a.free(path);
    for ([_]types.CoverageProbe{
        .{ .codepoint = 0xd800 },
        .{ .codepoint = 'A', .variation_selector = 0xfe10 },
        .{ .codepoint = 0x1f600 },
        .{ .codepoint = 0x4e2d, .variation_selector = 0xe0101 },
    }) |bad| {
        var reference = coverage.Cache.init(a);
        defer reference.deinit();
        var batch = coverage.Cache.init(a);
        defer batch.deinit();
        try compare(&reference, &batch, path, 0, bad, &rest, 9);
        if (!bad.valid()) try std.testing.expectEqual(cmap.ReadStats{}, batch.reads);
        try compare(&reference, &batch, path, 0, first, &.{ rest[0], bad, rest[2] }, 9);
        try std.testing.expect(!try batch.coversProbes(io, path, 0, first, &.{bad}, 9));
    }
}

test "coverage probes retain failed maxp IO as retryable without a stale entry" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const bytes = try bytesFor();
    defer a.free(bytes);
    const path = try write(&tmp, "font.ttf", bytes);
    defer a.free(path);
    var reference = coverage.Cache.init(a);
    defer reference.deinit();
    var batch = coverage.Cache.init(a);
    defer batch.deinit();
    try compare(&reference, &batch, path, 0, first, &.{}, 1);
    try tmp.dir.deleteFile(io, "font.ttf");
    try compare(&reference, &batch, path, 0, first, &rest, 1);
    try std.testing.expect(!batch.entries.items[0].glyph_count_loaded);
    try tmp.dir.writeFile(io, .{ .sub_path = "font.ttf", .data = bytes });
    try compare(&reference, &batch, path, 0, first, &rest, 1);
    try std.testing.expect(batch.entries.items[0].glyph_count_loaded);
}

test "coverage probes budget disabled and allocation failure preserve uncached results" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const bytes = try bytesFor();
    defer a.free(bytes);
    const path = try write(&tmp, "font.ttf", bytes);
    defer a.free(path);
    for ([_]coverage.Limits{ .{ .entries = 0 }, .{ .bytes = 1 } }) |limits| {
        var reference = coverage.Cache.initWithLimits(a, limits);
        defer reference.deinit();
        var batch = coverage.Cache.initWithLimits(a, limits);
        defer batch.deinit();
        try compare(&reference, &batch, path, 0, first, &rest, 1);
        try std.testing.expectEqual(@as(usize, 0), batch.entries.items.len);
    }
    for (0..6) |fail_index| {
        var left_allocator = std.testing.FailingAllocator.init(a, .{ .fail_index = fail_index });
        var right_allocator = std.testing.FailingAllocator.init(a, .{ .fail_index = fail_index });
        var reference = coverage.Cache.init(left_allocator.allocator());
        defer reference.deinit();
        var batch = coverage.Cache.init(right_allocator.allocator());
        defer batch.deinit();
        try compare(&reference, &batch, path, 0, first, &rest, 1);
        try std.testing.expectEqual(left_allocator.has_induced_failure, right_allocator.has_induced_failure);
        left_allocator.fail_index = std.math.maxInt(usize);
        right_allocator.fail_index = std.math.maxInt(usize);
        try compare(&reference, &batch, path, 0, first, &rest, 1);
    }
}

test "coverage probes generation eviction and stamp rollover preserve per probe accounting" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const bytes = try bytesFor();
    defer a.free(bytes);
    const old = try write(&tmp, "old.ttf", bytes);
    defer a.free(old);
    const path = try write(&tmp, "target.ttf", bytes);
    defer a.free(path);
    var reference = coverage.Cache.initWithLimits(a, .{ .entries = 1 });
    defer reference.deinit();
    var batch = coverage.Cache.initWithLimits(a, .{ .entries = 1 });
    defer batch.deinit();
    try compare(&reference, &batch, old, 0, first, &rest, 1);
    try compare(&reference, &batch, path, 0, first, &rest, 1);
    try std.testing.expectEqualStrings(path, batch.entries.items[0].path);
    reference.stamp = std.math.maxInt(u64) - 2;
    batch.stamp = reference.stamp;
    try compare(&reference, &batch, path, 0, first, &rest, 1);
    try compare(&reference, &batch, path, 0, first, &rest, 2);
}

test "coverage probes full cache performs one lookup while preserving glyph work" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const bytes = try bytesFor();
    defer a.free(bytes);
    var paths: [16][]u8 = undefined;
    var count: usize = 0;
    defer for (paths[0..count]) |path| a.free(path);
    var reference = coverage.Cache.init(a);
    defer reference.deinit();
    var batch = coverage.Cache.init(a);
    defer batch.deinit();
    for (&paths, 0..) |*path, index| {
        var buffer: [32]u8 = undefined;
        const name = try std.fmt.bufPrint(&buffer, "face-{d}.ttf", .{index});
        path.* = try write(&tmp, name, bytes);
        count += 1;
        try compare(&reference, &batch, path.*, 0, first, &rest, 1);
    }
    const path = paths[15];
    var old_work: cmap.WorkStats = .{};
    var new_work: cmap.WorkStats = .{};
    for ([_]types.CoverageProbe{first} ++ rest) |probe| {
        const hit = if (probe.variation_selector) |selector|
            try reference.coversVariationSequenceCounted(io, path, 0, probe.codepoint, selector, 1, &old_work)
        else
            try reference.coversCodepointCounted(io, path, 0, probe.codepoint, 1, &old_work);
        try std.testing.expect(hit);
    }
    try std.testing.expect(try batch.coversProbesCounted(io, path, 0, first, &rest, 1, &new_work));
    try std.testing.expectEqual(@as(u64, 80), old_work.cache_entry_visits);
    try std.testing.expectEqual(@as(u64, 16), new_work.cache_entry_visits);
    try std.testing.expectEqual(old_work.group_visits, new_work.group_visits);
    try std.testing.expectEqual(old_work.variation_lookup_visits, new_work.variation_lookup_visits);
    try stateEqual(&reference, &batch);
}

test "coverage probes TTC face identity and refreshed generations remain independent" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const complete = try bytesFor();
    defer a.free(complete);
    const table = try font.buildTestCmap(a, &.{.{ .start = 'A', .end = 'Z', .glyph = 1 }}, 13);
    defer a.free(table);
    const nominal = try font.buildTestFont(a, .{ .family = "Nominal Face", .cmap = table, .num_glyphs = 4 });
    defer a.free(nominal);
    const collection = try font.buildTestCollection(a, &.{ nominal, complete });
    defer a.free(collection);
    const path = try write(&tmp, "faces.ttc", collection);
    defer a.free(path);
    var reference = coverage.Cache.init(a);
    defer reference.deinit();
    var batch = coverage.Cache.init(a);
    defer batch.deinit();
    try compare(&reference, &batch, path, 0, first, &rest, 1);
    try std.testing.expect(!try batch.coversProbes(io, path, 0, first, &rest, 1));
    // Repeat on reference to retain identical observation counters.
    try std.testing.expect(!try sequential(&reference, path, 0, first, &rest, 1));
    try compare(&reference, &batch, path, 1, first, &rest, 1);
    try std.testing.expect(try batch.coversProbes(io, path, 1, first, &rest, 1));
    try std.testing.expect(try sequential(&reference, path, 1, first, &rest, 1));
    const replacement = try font.buildTestCollection(a, &.{ complete, nominal });
    defer a.free(replacement);
    try tmp.dir.writeFile(io, .{ .sub_path = "faces.ttc", .data = replacement });
    try compare(&reference, &batch, path, 0, first, &rest, 1);
    try compare(&reference, &batch, path, 0, first, &rest, 2);
    try std.testing.expect(try batch.coversProbes(io, path, 0, first, &rest, 2));
}
