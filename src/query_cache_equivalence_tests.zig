//! Literal public Cache.put/get contracts; no implementation-derived oracle.

const std = @import("std");
const types = @import("types.zig");
const cache_mod = @import("query_cache.zig");
const a = std.testing.allocator;

const base = types.Query{
    .family = "Cache Family, sans-serif",
    .postscript_name = "CacheFace-Regular",
    .language = "zh-Hant",
    .weight = 600,
    .stretch = 125,
    .style = .italic,
    .required_codepoint = 0x4e2d,
    .required_variation_selector = 0xe0100,
    .opsz = 20,
    .max_candidates = 3,
};
const probes = [_]types.CoverageProbe{
    .{ .codepoint = 0x4e2d, .variation_selector = 0xe0100 },
    .{ .codepoint = 'a' },
    .{ .codepoint = 0x0301 },
};
const coverage = cache_mod.CoverageRequest{ .probes = &probes, .allow_catalog_fallback = true };

fn changed(comptime field: []const u8, value: anytype) types.Query {
    var query = base;
    @field(query, field) = value;
    return query;
}

fn put(cache: *cache_mod.Cache, query: types.Query, request: cache_mod.CoverageRequest, generation: u64, epoch: u64, positive: bool) !void {
    const candidates = try a.alloc(types.Candidate, if (positive) 1 else 0);
    errdefer a.free(candidates);
    if (positive) {
        candidates[0] = try types.Candidate.init(a, "/fixture/query-cache.ttc", "Stored Family", "Stored-Bold", 3, 3, 2, .metadata_index);
        candidates[0].setMetadata(600, 125, .italic, true);
    }
    const resolution = types.Resolution{ .allocator = a, .candidates = candidates, .provider = .metadata_index };
    // Once Candidate storage exists, resolution owns the whole array.
    cache.put(query, request, generation, epoch, resolution) catch |err| {
        for (candidates) |*candidate| candidate.deinit();
        return err;
    };
}

fn expectPayload(resolution: types.Resolution, positive: bool) !void {
    try std.testing.expectEqual(types.Provider.metadata_index, resolution.provider);
    try std.testing.expect(resolution.shared != null);
    try std.testing.expectEqual(@as(usize, if (positive) 1 else 0), resolution.candidates.len);
    if (!positive) return;
    const selected = resolution.candidates[0];
    try std.testing.expectEqualStrings("/fixture/query-cache.ttc", selected.path);
    try std.testing.expectEqualStrings("Stored Family", selected.family.?);
    try std.testing.expectEqualStrings("Stored-Bold", selected.postscript_name.?);
    try std.testing.expectEqual(@as(?u32, 3), selected.face_index);
    try std.testing.expectEqual(@as(u32, 3), selected.provider_index);
    try std.testing.expectEqual(@as(u16, 2), selected.named_instance);
    try std.testing.expectEqual(@as(u16, 600), selected.weight);
    try std.testing.expectEqual(@as(u16, 125), selected.stretch);
    try std.testing.expectEqual(types.Style.italic, selected.style);
    try std.testing.expect(selected.monospaced);
}

fn hit(cache: *cache_mod.Cache, query: types.Query, request: cache_mod.CoverageRequest, generation: u64, epoch: u64, positive: bool) !types.Resolution {
    const stamp = cache.stamp;
    const hits = cache.hits;
    const misses = cache.misses;
    var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
    var result = (try cache.get(query, request, generation, epoch, failing.allocator())) orelse return error.TestUnexpectedResult;
    errdefer result.deinit();
    try expectPayload(result, positive);
    try std.testing.expectEqual(stamp +% 1, cache.stamp);
    try std.testing.expectEqual(hits + 1, cache.hits);
    try std.testing.expectEqual(misses, cache.misses);
    try std.testing.expectEqual(@as(usize, 0), failing.allocations);
    try std.testing.expect(!failing.has_induced_failure);
    return result;
}

fn miss(cache: *cache_mod.Cache, query: types.Query, request: cache_mod.CoverageRequest, generation: u64, epoch: u64) !void {
    const stamp = cache.stamp;
    const hits = cache.hits;
    const misses = cache.misses;
    var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
    const result = try cache.get(query, request, generation, epoch, failing.allocator());
    if (result) |unexpected| {
        var owned = unexpected;
        owned.deinit();
        return error.TestUnexpectedResult;
    }
    try std.testing.expectEqual(stamp, cache.stamp);
    try std.testing.expectEqual(hits, cache.hits);
    try std.testing.expectEqual(misses + 1, cache.misses);
    try std.testing.expectEqual(@as(usize, 0), failing.allocations);
    try std.testing.expect(!failing.has_induced_failure);
}

test "query cache equivalence isolates every scalar and string for positive and negative keys" {
    const different = [_]types.Query{
        changed("family", "Other Family, sans-serif"),
        changed("family", "cache Family, sans-serif"),
        changed("family", " Cache Family, sans-serif"),
        changed("family", ""),
        changed("postscript_name", "OtherFace-Regular"),
        changed("postscript_name", null),
        changed("postscript_name", ""),
        changed("language", "zh-Hans"),
        changed("language", null),
        changed("language", ""),
        changed("weight", 601),
        changed("stretch", 126),
        changed("style", .normal),
        changed("required_codepoint", @as(u21, 0x4e00)),
        changed("required_codepoint", null),
        changed("required_variation_selector", @as(u21, 0xe0101)),
        changed("required_variation_selector", null),
        changed("opsz", @as(f32, 21)),
        changed("opsz", null),
        changed("max_candidates", @as(usize, 2)),
        changed("max_candidates", @as(usize, 0)),
    };
    for ([_]bool{ true, false }) |positive| {
        var cache = cache_mod.Cache.init(a);
        defer cache.deinit();
        try put(&cache, base, coverage, 11, 17, positive);
        var first = try hit(&cache, base, coverage, 11, 17, positive);
        defer first.deinit();
        for (different) |query| try miss(&cache, query, coverage, 11, 17);
        var again = try hit(&cache, base, coverage, 11, 17, positive);
        defer again.deinit();
        try std.testing.expect(first.shared == again.shared);
        const stats = cache.stats(11);
        try std.testing.expectEqual(@as(u64, 2), stats.cache_hits);
        try std.testing.expectEqual(@as(u64, different.len), stats.cache_misses);
        try std.testing.expectEqual(@as(usize, 1), stats.cache_entries);
        try std.testing.expectEqual(@as(u64, 11), stats.generation);
    }
}

test "query cache equivalence keeps optional null and empty strings as distinct keys" {
    var cache = cache_mod.Cache.init(a);
    defer cache.deinit();
    const queries = [_]types.Query{
        .{ .family = "", .postscript_name = null, .language = null },
        .{ .family = "", .postscript_name = "", .language = null },
        .{ .family = "", .postscript_name = null, .language = "" },
        .{ .family = "", .postscript_name = "", .language = "" },
    };
    for (queries, 0..) |query, number| try put(&cache, query, .{}, 1, 2, number % 2 == 1);
    var held: [4]types.Resolution = undefined;
    var count: usize = 0;
    defer for (held[0..count]) |*result| result.deinit();
    for (queries, &held, 0..) |query, *result, number| {
        result.* = try hit(&cache, query, .{}, 1, 2, number % 2 == 1);
        count += 1;
        for (held[0..number]) |previous| try std.testing.expect(previous.shared != result.shared);
    }
    try miss(&cache, .{ .family = " " }, .{}, 1, 2);
    try miss(&cache, .{ .family = "", .postscript_name = "", .language = "en" }, .{}, 1, 2);
    try std.testing.expectEqual(@as(usize, 4), cache.stats(1).cache_entries);
}

test "query cache equivalence preserves probe order duplicates lengths selectors and fallback flag" {
    var cache = cache_mod.Cache.init(a);
    defer cache.deinit();
    try put(&cache, base, coverage, 11, 17, true);
    const copied = probes;
    var copied_hit = try hit(&cache, base, .{ .probes = &copied, .allow_catalog_fallback = true }, 11, 17, true);
    defer copied_hit.deinit();
    const changed_probes = [_][]const types.CoverageProbe{
        &.{ probes[1], probes[0], probes[2] },
        &.{ probes[0], probes[0], probes[2] },
        probes[0..2],
        &.{ probes[0], probes[1], probes[2], probes[0] },
        &.{ .{ .codepoint = 0x4e2d }, probes[1], probes[2] },
        &.{ .{ .codepoint = 0x4e00, .variation_selector = 0xe0100 }, probes[1], probes[2] },
        &.{ .{ .codepoint = 0x4e2d, .variation_selector = 0xe0101 }, probes[1], probes[2] },
        &.{},
    };
    for (changed_probes) |values| try miss(&cache, base, .{ .probes = values, .allow_catalog_fallback = true }, 11, 17);
    try miss(&cache, base, .{ .probes = &probes, .allow_catalog_fallback = false }, 11, 17);
    const duplicates = [_]types.CoverageProbe{ probes[0], probes[0], probes[1] };
    const duplicate_request = cache_mod.CoverageRequest{ .probes = &duplicates, .allow_catalog_fallback = true };
    try put(&cache, base, duplicate_request, 11, 17, false);
    var duplicate_hit = try hit(&cache, base, duplicate_request, 11, 17, false);
    defer duplicate_hit.deinit();
    try miss(&cache, base, .{ .probes = &.{ probes[0], probes[1], probes[1] }, .allow_catalog_fallback = true }, 11, 17);
    try put(&cache, base, .{ .allow_catalog_fallback = true }, 11, 17, false);
    var empty_hit = try hit(&cache, base, .{ .allow_catalog_fallback = true }, 11, 17, false);
    defer empty_hit.deinit();
    var original = try hit(&cache, base, coverage, 11, 17, true);
    defer original.deinit();
    try std.testing.expect(original.shared == copied_hit.shared);
    try std.testing.expect(duplicate_hit.shared != empty_hit.shared);
}

test "query cache equivalence owns mutable strings and ordered probes after put" {
    var cache = cache_mod.Cache.init(a);
    defer cache.deinit();
    var family_buffer = "Owned Family".*;
    var postscript_buffer = "Owned-Regular".*;
    var language_buffer = "en-US".*;
    var mutable_probes = probes;
    var expected = base;
    expected.family = "Owned Family";
    expected.postscript_name = "Owned-Regular";
    expected.language = "en-US";
    var borrowed = expected;
    borrowed.family = &family_buffer;
    borrowed.postscript_name = &postscript_buffer;
    borrowed.language = &language_buffer;
    try put(&cache, borrowed, .{ .probes = &mutable_probes, .allow_catalog_fallback = true }, 11, 17, true);
    @memset(&family_buffer, 'x');
    @memset(&postscript_buffer, 'y');
    @memset(&language_buffer, 'z');
    mutable_probes[0].codepoint = 0x4e00;
    var retained = try hit(&cache, expected, coverage, 11, 17, true);
    defer retained.deinit();
    try miss(&cache, borrowed, .{ .probes = &mutable_probes, .allow_catalog_fallback = true }, 11, 17);
    cache.clear();
    try expectPayload(retained, true);
}

test "query cache equivalence uses numeric opsz equality for signed zero infinity null and NaN" {
    var cache = cache_mod.Cache.init(a);
    defer cache.deinit();
    const plus_zero = changed("opsz", @as(f32, 0));
    const negative_zero: f32 = @bitCast(@as(u32, 0x80000000));
    try put(&cache, plus_zero, coverage, 11, 17, true);
    var zero_hit = try hit(&cache, changed("opsz", negative_zero), coverage, 11, 17, true);
    defer zero_hit.deinit();
    try miss(&cache, changed("opsz", null), coverage, 11, 17);
    try put(&cache, changed("opsz", null), coverage, 11, 17, false);
    var null_hit = try hit(&cache, changed("opsz", null), coverage, 11, 17, false);
    defer null_hit.deinit();
    const nan_query = changed("opsz", std.math.nan(f32));
    try put(&cache, nan_query, coverage, 11, 17, true);
    try miss(&cache, nan_query, coverage, 11, 17);
    try miss(&cache, changed("opsz", @as(f32, @bitCast(@as(u32, 0x7fc00001)))), coverage, 11, 17);
    const infinity = changed("opsz", std.math.inf(f32));
    try put(&cache, infinity, coverage, 11, 17, true);
    var infinity_hit = try hit(&cache, infinity, coverage, 11, 17, true);
    defer infinity_hit.deinit();
    try miss(&cache, changed("opsz", -std.math.inf(f32)), coverage, 11, 17);
    var again = try hit(&cache, plus_zero, coverage, 11, 17, true);
    defer again.deinit();
    try std.testing.expect(again.shared == zero_hit.shared);
    try std.testing.expectEqual(@as(usize, 4), cache.stats(11).cache_entries);
}

test "query cache equivalence isolates generations and epochs while held results survive clear" {
    var cache = cache_mod.Cache.init(a);
    defer cache.deinit();
    try put(&cache, base, coverage, 11, 17, true);
    var old = try hit(&cache, base, coverage, 11, 17, true);
    defer old.deinit();
    try miss(&cache, base, coverage, 12, 17);
    try miss(&cache, base, coverage, 11, 18);
    try miss(&cache, base, coverage, 17, 11);
    try put(&cache, base, coverage, 12, 18, false);
    var newer = try hit(&cache, base, coverage, 12, 18, false);
    defer newer.deinit();
    try std.testing.expect(old.shared != newer.shared);
    const stamp = cache.stamp;
    const hits = cache.hits;
    const misses = cache.misses;
    cache.clear();
    try std.testing.expectEqual(stamp, cache.stamp);
    try std.testing.expectEqual(hits, cache.hits);
    try std.testing.expectEqual(misses, cache.misses);
    try std.testing.expectEqual(@as(usize, 0), cache.stats(12).cache_entries);
    try expectPayload(old, true);
    try expectPayload(newer, false);
    try miss(&cache, base, coverage, 11, 17);
    try miss(&cache, base, coverage, 12, 18);
    try put(&cache, base, coverage, 12, 18, true);
    var replacement = try hit(&cache, base, coverage, 12, 18, true);
    defer replacement.deinit();
    try std.testing.expect(replacement.shared != old.shared and replacement.shared != newer.shared);
    try expectPayload(newer, false);
}

test "query cache equivalence evicts least recently used at 32 entries with retained ownership" {
    var cache = cache_mod.Cache.init(a);
    defer cache.deinit();
    for (0..32) |number| try put(&cache, changed("required_codepoint", @as(u21, @intCast(0xe000 + number))), coverage, 11, 17, true);
    var held = try hit(&cache, changed("required_codepoint", @as(u21, 0xe000)), coverage, 11, 17, true);
    defer held.deinit();
    try put(&cache, changed("required_codepoint", @as(u21, 0xe020)), coverage, 11, 17, true);
    try std.testing.expectEqual(@as(usize, 32), cache.stats(11).cache_entries);
    try miss(&cache, changed("required_codepoint", @as(u21, 0xe001)), coverage, 11, 17);
    var touched = try hit(&cache, changed("required_codepoint", @as(u21, 0xe000)), coverage, 11, 17, true);
    defer touched.deinit();
    try std.testing.expect(touched.shared == held.shared);
    for (33..65) |number| try put(&cache, changed("required_codepoint", @as(u21, @intCast(0xe000 + number))), coverage, 11, 17, true);
    try miss(&cache, changed("required_codepoint", @as(u21, 0xe000)), coverage, 11, 17);
    try std.testing.expectEqual(@as(usize, 32), cache.stats(11).cache_entries);
    try expectPayload(held, true);
    var latest = try hit(&cache, changed("required_codepoint", @as(u21, 0xe040)), coverage, 11, 17, true);
    defer latest.deinit();
    try std.testing.expect(latest.shared != held.shared);
    cache.clear();
    try std.testing.expectEqual(@as(usize, 0), cache.stats(11).cache_entries);
    try expectPayload(held, true);
    try expectPayload(latest, true);
}

test "query cache equivalence reaches tail negative after different codepoint and language entries" {
    var cache = cache_mod.Cache.init(a);
    defer cache.deinit();
    var target = base;
    target.language = "ja";
    var different_codepoint = target;
    different_codepoint.required_codepoint = 0x4e00;
    var different_language = target;
    different_language.language = "en";
    try put(&cache, different_codepoint, coverage, 11, 17, true);
    try put(&cache, different_language, coverage, 11, 17, true);
    try put(&cache, target, coverage, 11, 17, false);
    try std.testing.expectEqual(@as(usize, 3), cache.stats(11).cache_entries);

    // Public hits keep insertion order and identify both preceding positive
    // entries. The target must reach the later negative entry, using the same
    // fail-at-zero output allocator and counter/stamp checks as every hit.
    var first = try hit(&cache, different_codepoint, coverage, 11, 17, true);
    defer first.deinit();
    var second = try hit(&cache, different_language, coverage, 11, 17, true);
    defer second.deinit();
    var negative = try hit(&cache, target, coverage, 11, 17, false);
    defer negative.deinit();
    try std.testing.expect(negative.shared != first.shared and negative.shared != second.shared);
    try std.testing.expectEqual(@as(u64, 3), cache.hits);
    try std.testing.expectEqual(@as(u64, 0), cache.misses);
    try std.testing.expectEqual(@as(u64, 6), cache.stamp);
}
