//! Strict nominal plans retain the default UVS parser's independent contract.
const std = @import("std");
const cmap = @import("cmap.zig");
const plans = @import("cmap_plan.zig");
const font = @import("test_font.zig");
const fixture = @import("test_extended.zig");
const a = std.testing.allocator;

fn equivalent(bytes: []const u8, count: u16, state: plans.StrictNominalState, order: plans.Order) !void {
    var preparation: cmap.WorkStats = .{};
    const plan = plans.prepareStrictNominal(true, bytes, &preparation);
    try std.testing.expectEqual(state, plan.state);
    try std.testing.expectEqual(order, plan.plan.order);
    for (0..256) |value| try equivalentCp(bytes, &plan, @intCast(value), count);
    for ([_]u21{ 0x0102, 0x2764, 0xd7ff, 0xd800, 0xdfff, 0xe000, 0xffff, 0x10000, 0x10400, 0x1f600, 0x1f601, 0x1f602, 0x10ffff, 0x110000 }) |cp|
        try equivalentCp(bytes, &plan, cp, count);
}

fn equivalentCp(bytes: []const u8, plan: *const plans.StrictNominalPlan, cp: u21, count: u16) !void {
    const expected = cmap.defaultNominalValidatedCovers(bytes, cp, count);
    try std.testing.expectEqual(expected, plan.covers(false, bytes, cp, count, null));
    var work: cmap.WorkStats = .{};
    try std.testing.expectEqual(expected, plan.covers(true, bytes, cp, count, &work));
    try std.testing.expectEqual(@as(u64, 0), work.encoding_records);
    try std.testing.expectEqual(@as(u64, 0), work.preparation_visits);
    try std.testing.expectEqual(@as(u64, 0), work.new_subtable_validations);
}

test "strict nominal preference and declared length remain independent of scalar plans" {
    const nominal = try font.buildTestCmap(a, &.{.{ .start = 'A', .end = 'Z', .glyph = 1 }}, 12);
    defer a.free(nominal);
    const bmp = try fixture.buildBmp4(a, 'B', 2);
    defer a.free(bmp);
    const mixed = try fixture.join(a, &.{
        .{ .platform = 1, .encoding = 0, .table = nominal[12..] },
        .{ .platform = 3, .encoding = 1, .table = bmp },
    });
    defer a.free(mixed);
    // The non-Unicode format12 outranks this low-ranked Unicode format4 only
    // in the historical scalar picker; strict nominal rejects its identity.
    fixture.put16(mixed, 12, 0);
    fixture.put16(mixed, 14, 0);
    const scalar = plans.prepare(false, mixed, null);
    const strict = plans.prepareStrictNominal(false, mixed, null);
    try std.testing.expectEqual(@as(u16, 12), scalar.format);
    try std.testing.expectEqual(@as(u16, 4), strict.plan.format);
    try std.testing.expect(scalar.covers(false, mixed, 'A', null));
    try std.testing.expect(!strict.covers(false, mixed, 'A', 8, null));
    try std.testing.expect(strict.covers(false, mixed, 'B', 8, null));
    try equivalent(mixed, 8, .prepared, .ordered);

    for ([_]u32{ 0, 15, 16, std.math.maxInt(u32) }) |length| {
        fixture.put32(nominal, 16, length);
        const retained = plans.prepare(false, nominal, null);
        try std.testing.expect(retained.covers(false, nominal, 'A', null));
        try equivalent(nominal, 8, .unavailable, .fallback);
    }
}

test "strict nominal format12 maxp checks only the requested glyph" {
    const bytes = try font.buildTestCmap(a, &.{.{ .start = 'A', .end = 'Z', .glyph = 1 }}, 12);
    defer a.free(bytes);
    const plan = plans.prepareStrictNominal(false, bytes, null);
    try std.testing.expectEqual(plans.StrictNominalState.prepared, plan.state);
    for ('A'..'Z' + 1) |value| {
        const cp: u21 = @intCast(value);
        try std.testing.expectEqual(cp <= 'G', plan.covers(false, bytes, cp, 8, null));
    }
    try equivalent(bytes, 8, .prepared, .ordered);
    try std.testing.expect(!plan.covers(false, bytes, 'A', 0, null));
    try std.testing.expect(plans.prepare(false, bytes, null).covers(false, bytes, 'Z', null));
}

test "strict nominal ordered format12 and13 preserve zero and overflow mapping" {
    for ([_]u16{ 12, 13 }) |format| {
        const bytes = try font.buildTestCmap(a, &.{
            .{ .start = 0, .end = 1, .glyph = 0 },
            .{ .start = 'A', .end = 'B', .glyph = std.math.maxInt(u32) },
            .{ .start = 'C', .end = 'D', .glyph = 1 },
        }, format);
        defer a.free(bytes);
        for ([_]u16{ 0, 1, 8, std.math.maxInt(u16) }) |count| try equivalent(bytes, count, .prepared, .ordered);
        const plan = plans.prepareStrictNominal(false, bytes, null);
        try std.testing.expect(!plan.covers(false, bytes, 0, 8, null));
        try std.testing.expectEqual(format == 12, plan.covers(false, bytes, 1, 8, null));
        try std.testing.expect(!plan.covers(false, bytes, 'A', 8, null));
        try std.testing.expect(!plan.covers(false, bytes, 'B', 8, null));
        try std.testing.expect(plan.covers(false, bytes, 'C', 8, null));
        try std.testing.expect(plan.covers(false, bytes, 'D', 8, null));
    }
}

test "strict nominal unsorted and overlapping fallback retains the strict selected table" {
    for ([_][]const font.TestCoverageGroup{
        &.{ .{ .start = 'a', .end = 'z', .glyph = 1 }, .{ .start = 'A', .end = 'Z', .glyph = 2 } },
        &.{ .{ .start = 'A', .end = 'C', .glyph = 0 }, .{ .start = 'A', .end = 'Z', .glyph = 2 } },
        &.{ .{ .start = 'B', .end = 'A', .glyph = 0 }, .{ .start = 'A', .end = 'Z', .glyph = 2 } },
    }) |groups| for ([_]u16{ 12, 13 }) |format| {
        const nominal = try font.buildTestCmap(a, groups, format);
        defer a.free(nominal);
        const wrong = try font.buildTestCmap(a, &.{.{ .start = 'A', .end = 'Z', .glyph = 7 }}, format);
        defer a.free(wrong);
        const bytes = try fixture.join(a, &.{
            .{ .platform = 1, .encoding = 0, .table = wrong[12..] },
            .{ .encoding = 1, .table = nominal[12..] },
        });
        defer a.free(bytes);
        try std.testing.expect(cmap.scalarSubtable(bytes).?.offset != cmap.strictScalarSubtable(bytes).?.offset);
        try equivalent(bytes, 8, .prepared, .fallback);
        var work: cmap.WorkStats = .{};
        _ = plans.prepareStrictNominal(false, bytes, null).covers(true, bytes, 'B', 8, &work);
        try std.testing.expectEqual(@as(u64, 1), work.linear_queries);
        try std.testing.expectEqual(@as(u64, 0), work.binary_queries);
    };
}

fn format4Array() [30]u8 {
    var table = [_]u8{0} ** 30;
    fixture.put16(&table, 0, 4);
    fixture.put16(&table, 2, 30);
    fixture.put16(&table, 6, 2);
    fixture.put16(&table, 14, 'C');
    fixture.put16(&table, 18, 'A');
    fixture.put16(&table, 20, 1); // delta applies only to a nonzero array glyph
    fixture.put16(&table, 22, 2);
    fixture.put16(&table, 24, 1);
    fixture.put16(&table, 26, 0);
    fixture.put16(&table, 28, 7);
    return table;
}

test "strict nominal format4 glyph arrays obey declared bounds and per glyph maxp" {
    const table = format4Array();
    const bytes = try fixture.wrap(a, &table, 3, 1);
    defer a.free(bytes);
    try equivalent(bytes, 8, .prepared, .ordered);
    var plan = plans.prepareStrictNominal(false, bytes, null);
    try std.testing.expect(plan.covers(false, bytes, 'A', 8, null));
    try std.testing.expect(!plan.covers(false, bytes, 'B', 8, null));
    try std.testing.expect(!plan.covers(false, bytes, 'C', 8, null));
    // A's array word remains valid even when a later word exceeds maxp or the
    // declared length; neither condition invalidates every glyph in the table.
    fixture.put16(bytes, 14, 26);
    fixture.put16(bytes, 40, 1);
    plan = plans.prepareStrictNominal(false, bytes, null);
    try std.testing.expect(plan.covers(false, bytes, 'A', 8, null));
    try std.testing.expect(!plan.covers(false, bytes, 'C', 8, null));
    try std.testing.expect(plans.prepare(false, bytes, null).covers(false, bytes, 'C', null));
    try equivalent(bytes, 8, .prepared, .ordered);
    // Range offsets beyond the bounded glyph array fail for the requested cp.
    fixture.put16(bytes, 34, 0xffff);
    try equivalent(bytes, 8, .prepared, .ordered);
}

test "strict nominal simple formats retain per glyph bounds and partial format6 bodies" {
    var zero = [_]u8{0} ** 262;
    fixture.put16(&zero, 2, 262);
    zero[6 + 'A'] = 1;
    zero[6 + 'Z'] = 8;
    const zero_bytes = try fixture.wrap(a, &zero, 0, 0);
    defer a.free(zero_bytes);
    try equivalent(zero_bytes, 8, .prepared, .ordered);
    var six = [_]u8{0} ** 14;
    fixture.put16(&six, 0, 6);
    fixture.put16(&six, 2, 14);
    fixture.put16(&six, 6, 'A');
    fixture.put16(&six, 8, 3);
    fixture.put16(&six, 10, 1);
    fixture.put16(&six, 12, 8);
    const six_bytes = try fixture.wrap(a, &six, 0, 0);
    defer a.free(six_bytes);
    try equivalent(six_bytes, 8, .prepared, .ordered);
    const plan = plans.prepareStrictNominal(false, six_bytes, null);
    try std.testing.expect(plan.covers(false, six_bytes, 'A', 8, null));
    try std.testing.expect(!plan.covers(false, six_bytes, 'B', 8, null));
    try std.testing.expect(!plan.covers(false, six_bytes, 'C', 8, null));
}

test "strict nominal new formats reuse owner qualification and selected strict glyph parsing" {
    for ([_]u16{ 2, 8, 10 }) |format| {
        const table = try fixture.sample(a, format);
        defer a.free(table);
        const bytes = try fixture.wrap(a, table, 0, fixture.encoding(format));
        defer a.free(bytes);
        var proof: cmap.WorkStats = .{};
        try std.testing.expect(cmap.extendedContextQualified(true, bytes, 8, &proof));
        try std.testing.expectEqual(@as(u64, 1), proof.new_subtable_validations);
        try equivalent(bytes, 8, .prepared, .fallback);
        const plan = plans.prepareStrictNominal(false, bytes, null);
        try std.testing.expectEqual(format, plan.plan.format);
        try std.testing.expect(plan.covers(false, bytes, fixture.base(format), 8, null));
    }
}

test "strict nominal missing and invalid selections retain unavailable state" {
    const empty = [_]u8{0} ** 4;
    try equivalent(&empty, 8, .unavailable, .fallback);
    try std.testing.expectEqual(plans.StrictNominalState.unprepared, (plans.StrictNominalPlan{}).state);
    try std.testing.expect(!(plans.StrictNominalPlan{}).covers(false, &empty, 'A', 8, null));
    const bytes = try font.buildTestCmap(a, &.{.{ .start = 'A', .end = 'Z' }}, 12);
    defer a.free(bytes);
    fixture.put16(bytes, 0, 1);
    try equivalent(bytes, 8, .unavailable, .fallback);
    fixture.put16(bytes, 0, 0);
    fixture.put32(bytes, 24, 2);
    try equivalent(bytes, 8, .unavailable, .fallback);
    try std.testing.expectEqual(@as(usize, 20), @sizeOf(plans.StrictNominalPlan));
}
