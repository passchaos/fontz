//! An inline retained-table plan; group bytes remain owned by coverage cache.
const std = @import("std");
const cmap = @import("cmap.zig");
const unicode = @import("../variation.zig");

pub const Order = enum { unprepared, fallback, ordered };
const bucket_width: u32 = 1 << 9;
const bucket_count: usize = 2176;

const ResultKind = enum { coverage, glyph };

fn LookupResult(comptime result_kind: ResultKind) type {
    return if (result_kind == .coverage) bool else ?u32;
}

inline fn missing(comptime result_kind: ResultKind) LookupResult(result_kind) {
    return if (result_kind == .coverage) false else null;
}

inline fn mapped(comptime result_kind: ResultKind, glyph: u32) LookupResult(result_kind) {
    return if (result_kind == .coverage) glyph != 0 else if (glyph != 0) glyph else null;
}

pub const Plan = struct {
    offset: u32 = 0,
    group_count: u32 = 0,
    format: u16 = 0,
    order: Order = .unprepared,
    bucket_first: [bucket_count]u32 = @splat(0),

    pub inline fn covers(self: *const Plan, comptime counted: bool, bytes: []const u8, cp: u21, work: ?*cmap.WorkStats) bool {
        if (self.order != .ordered) return if (counted) cmap.tableCoversCounted(bytes, cp, work.?) else cmap.tableCovers(bytes, cp);
        return orderedGlyphFor(self, .coverage, true, counted, bytes, cp, work);
    }
};

inline fn orderedGlyphFor(self: anytype, comptime result_kind: ResultKind, comptime bucketed: bool, comptime counted: bool, bytes: []const u8, cp: u21, work: ?*cmap.WorkStats) LookupResult(result_kind) {
    if (!unicode.isScalar(cp)) return missing(result_kind);
    if (self.format == 4) {
        if (cp > 0xffff) return missing(result_kind);
        return format4GlyphFor(self, result_kind, bucketed, counted, bytes, @intCast(cp), work);
    }
    if (self.format == 0 or self.format == 6) {
        return simpleGlyphFor(self, result_kind, bytes, cp);
    }
    if (counted) work.?.binary_queries += 1;
    const bucket: usize = if (bucketed) @intCast(cp / bucket_width) else 0;
    const bucket_start = if (bucketed) self.bucket_first[bucket] else 0;
    var lo: usize = if (bucket_start == 0) 0 else @as(usize, bucket_start) - 1;
    var hi: usize = if (bucketed and bucket + 1 < bucket_count) self.bucket_first[bucket + 1] else self.group_count;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const row = @as(usize, self.offset) + 16 + mid * 12;
        if (counted) work.?.group_visits += 1;
        const start = u32At(bytes, row);
        if (cp < start) {
            hi = mid;
        } else {
            lo = mid + 1;
        }
    }
    if (lo == 0) return missing(result_kind);
    const index = lo - 1;
    const row = @as(usize, self.offset) + 16 + index * 12;
    if (counted) work.?.group_visits += 1;
    const start = u32At(bytes, row);
    const end = u32At(bytes, row + 4);
    if (cp < start or cp > end) return missing(result_kind);
    const first_glyph = u32At(bytes, row + 8);
    // Preserve legacy nominal glyph arithmetic, including max-u32
    // success at the first codepoint and overflow on the next.
    const glyph = if (self.format == 13) first_glyph else std.math.add(u32, first_glyph, @as(u32, cp) - start) catch return missing(result_kind);
    return mapped(result_kind, glyph);
}

inline fn simpleGlyphFor(self: anytype, comptime result_kind: ResultKind, bytes: []const u8, cp: u21) LookupResult(result_kind) {
    const offset: usize = self.offset;
    const table = bytes[offset..];
    if (self.format == 0) {
        if (cp > 255 or table.len < 6 + 256) return missing(result_kind);
        const glyph = table[6 + @as(usize, @intCast(cp))];
        return mapped(result_kind, glyph);
    }
    if (table.len < 10) return missing(result_kind);
    const first_code = u16At(table, 6);
    const entry_count = u16At(table, 8);
    if (cp < first_code or cp >= @as(u32, first_code) + entry_count) return missing(result_kind);
    const index: usize = @intCast(cp - first_code);
    if (10 + index * 2 + 2 > table.len) return missing(result_kind);
    const glyph = u16At(table, 10 + index * 2);
    return mapped(result_kind, glyph);
}

inline fn format4GlyphFor(
    self: anytype,
    comptime result_kind: ResultKind,
    comptime bucketed: bool,
    comptime counted: bool,
    bytes: []const u8,
    cp: u16,
    work: ?*cmap.WorkStats,
) LookupResult(result_kind) {
    if (counted) work.?.binary_queries += 1;
    const bucket: usize = if (bucketed) @intCast(cp / bucket_width) else 0;
    const bucket_start = if (bucketed) self.bucket_first[bucket] else 0;
    const bucket_end = if (bucketed) self.bucket_first[bucket + 1] else self.group_count;
    const seg_count: usize = self.group_count;
    var lo: usize = bucket_start;
    var hi: usize = if (bucketed) @min(@as(usize, bucket_end) + 1, seg_count) else seg_count;
    const offset: usize = self.offset;
    const end_codes = 14;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (counted) work.?.group_visits += 1;
        const end = u16At(bytes, offset + end_codes + mid * 2);
        if (end < cp) {
            lo = mid + 1;
        } else {
            hi = mid;
        }
    }
    if (lo >= seg_count) return missing(result_kind);
    const end = u16At(bytes, offset + end_codes + lo * 2);
    if (cp > end) return missing(result_kind);
    const start_codes = 16 + seg_count * 2;
    const start = u16At(bytes, offset + start_codes + lo * 2);
    if (cp < start) return missing(result_kind);
    const id_deltas = start_codes + seg_count * 2;
    const id_range_offsets = id_deltas + seg_count * 2;
    const delta: i16 = @bitCast(u16At(bytes, offset + id_deltas + lo * 2));
    const range_offset = u16At(bytes, offset + id_range_offsets + lo * 2);
    if (range_offset == 0) {
        const glyph = (cp +% @as(u16, @bitCast(delta))) & 0xffff;
        return mapped(result_kind, glyph);
    }
    const address = id_range_offsets + lo * 2 + @as(usize, range_offset) +
        @as(usize, cp - start) * 2;
    const table_len = bytes.len - offset;
    if (address + 2 > table_len) return missing(result_kind);
    var glyph = u16At(bytes, offset + address);
    if (glyph == 0) return missing(result_kind);
    glyph = (glyph +% @as(u16, @bitCast(delta))) & 0xffff;
    return mapped(result_kind, glyph);
}

/// The strict nominal plan needs no scalar bucket index. Retain only the
/// selected subtable and whether its rows admit an ordinary binary lookup.
pub const StrictCompactNominal = struct {
    offset: u32 = 0,
    group_count: u32 = 0,
    format: u16 = 0,
    order: Order = .unprepared,
};

pub const StrictNominalState = enum { unprepared, unavailable, prepared };

/// A separately retained Unicode nominal selection for default UVS queries.
/// Its owner qualifies every new-format context before preparing this plan.
pub const StrictNominalPlan = struct {
    plan: StrictCompactNominal = .{},
    length: u32 = 0,
    state: StrictNominalState = .unprepared,

    pub fn covers(self: *const StrictNominalPlan, comptime counted: bool, bytes: []const u8, cp: u21, num_glyphs: u16, work: ?*cmap.WorkStats) bool {
        if (self.state != .prepared or num_glyphs == 0) return false;
        if (self.plan.order != .ordered) {
            const selected = cmap.Subtable{ .offset = self.plan.offset, .format = self.plan.format };
            return cmap.defaultNominalSelectedValidatedCovers(counted, bytes, selected, cp, num_glyphs, work);
        }
        const end = @as(usize, self.plan.offset) + self.length;
        if (end > bytes.len) return false;
        const glyph = orderedGlyphFor(&self.plan, .glyph, false, counted, bytes[0..end], cp, work) orelse return false;
        return glyph < num_glyphs;
    }
};

/// Selection and declared bounds are retained even when ordered lookup cannot
/// preserve the selected subtable's historical first-match semantics.
pub fn prepareStrictNominal(comptime counted: bool, bytes: []const u8, work: ?*cmap.WorkStats) StrictNominalPlan {
    var result = StrictNominalPlan{ .state = .unavailable, .plan = .{ .order = .fallback } };
    const selected = (if (counted) cmap.strictScalarSubtableCounted(bytes, work.?) else cmap.strictScalarSubtable(bytes)) orelse return result;
    result.plan.offset = selected.offset;
    result.plan.format = selected.format;
    const table = bytes[selected.offset..];
    const wide_length = selected.format == 8 or selected.format == 10 or selected.format == 12 or selected.format == 13;
    if (table.len < (if (wide_length) @as(usize, 8) else @as(usize, 4))) return result;
    const length: u32 = if (wide_length) u32At(table, 4) else u16At(table, 2);
    if (length > table.len or !strictBodyAvailable(table[0..length], selected.format)) return result;
    result.length = length;
    result.plan = prepareSelectedFor(StrictCompactNominal, false, counted, bytes[0 .. @as(usize, selected.offset) + length], selected, work);
    result.state = .prepared;
    return result;
}

/// Only reject bodies for which the existing strict parser cannot map any cp.
/// In particular, old formats retain per-query glyph and glyph-array bounds.
fn strictBodyAvailable(table: []const u8, format: u16) bool {
    return switch (format) {
        0 => table.len >= 6 + 256,
        2 => table.len >= 526,
        4 => blk: {
            if (table.len < 14) break :blk false;
            const seg_count_x2 = u16At(table, 6);
            if (seg_count_x2 == 0 or (seg_count_x2 & 1) != 0) break :blk false;
            break :blk 16 + @as(usize, seg_count_x2) * 4 <= table.len;
        },
        6 => table.len >= 10,
        8 => table.len >= 8208,
        10 => table.len >= 20,
        12, 13 => blk: {
            if (table.len < 16) break :blk false;
            const count = u32At(table, 12);
            break :blk count != 0 and count <= 1_000_000 and @as(u64, count) * 12 <= table.len - 16;
        },
        else => false,
    };
}

pub fn prepare(comptime counted: bool, bytes: []const u8, work: ?*cmap.WorkStats) Plan {
    const selected = (if (counted) cmap.scalarSubtableCounted(bytes, work.?) else cmap.scalarSubtable(bytes)) orelse return .{ .order = .fallback };
    return prepareSelectedFor(Plan, true, counted, bytes, selected, work);
}

fn prepareSelectedFor(comptime P: type, comptime bucketed: bool, comptime counted: bool, bytes: []const u8, selected: cmap.Subtable, work: ?*cmap.WorkStats) P {
    var plan = P{ .offset = selected.offset, .format = selected.format, .order = .fallback };
    if (selected.format == 0 or selected.format == 6) {
        if (selected.offset > bytes.len) return plan;
        plan.order = .ordered;
        return plan;
    }
    if (selected.format == 4) {
        if (selected.offset > bytes.len) return plan;
        const table = bytes[selected.offset..];
        if (table.len < 14) return plan;
        const seg_count_x2 = u16At(table, 6);
        if (seg_count_x2 == 0 or (seg_count_x2 & 1) != 0) return plan;
        const seg_count: usize = @as(usize, seg_count_x2) / 2;
        const id_range_offsets = 16 + seg_count * 6;
        if (id_range_offsets + seg_count * 2 > table.len) return plan;
        plan.group_count = @intCast(seg_count);
        var previous_end: ?u16 = null;
        var next_bucket: usize = 1;
        for (0..seg_count) |i| {
            if (counted) work.?.preparation_visits += 1;
            const end = u16At(table, 14 + i * 2);
            if (previous_end) |previous| if (end < previous) {
                plan.order = .fallback;
                return plan;
            };
            previous_end = end;
            if (bucketed) {
                while (next_bucket <= 128 and @as(u32, end) >= @as(u32, @intCast(next_bucket)) * bucket_width) {
                    plan.bucket_first[next_bucket] = @intCast(i);
                    next_bucket += 1;
                }
            }
        }
        if (bucketed) {
            while (next_bucket <= 128) {
                plan.bucket_first[next_bucket] = @intCast(seg_count);
                next_bucket += 1;
            }
        }
        plan.order = .ordered;
        return plan;
    }
    if (selected.format != 12 and selected.format != 13) return plan;
    const table = bytes[selected.offset..];
    if (table.len < 16) return plan;
    const count = u32At(table, 12);
    plan.group_count = count;
    // Nominal lookup historically ignores the subtable's declared length.
    if (count == 0 or count > 1_000_000 or @as(u64, count) * 12 > table.len - 16) return plan;
    var previous_end: ?u32 = null;
    var next_bucket: usize = 1;
    for (0..count) |i| {
        if (counted) work.?.preparation_visits += 1;
        const row = 16 + i * 12;
        const start = u32At(table, row);
        const end = u32At(table, row + 4);
        if (bucketed) {
            while (next_bucket < bucket_count and start >= @as(u32, @intCast(next_bucket)) * bucket_width) {
                plan.bucket_first[next_bucket] = @intCast(i);
                next_bucket += 1;
            }
        }
        if (start > end) return plan;
        if (previous_end) |previous| if (start <= previous) return plan;
        previous_end = end;
    }
    if (bucketed) {
        while (next_bucket < bucket_count) {
            plan.bucket_first[next_bucket] = count;
            next_bucket += 1;
        }
    }
    plan.order = .ordered;
    return plan;
}

fn u32At(bytes: []const u8, offset: usize) u32 {
    return std.mem.readInt(u32, bytes[offset..][0..4], .big);
}

fn u16At(bytes: []const u8, offset: usize) u16 {
    return std.mem.readInt(u16, bytes[offset..][0..2], .big);
}
