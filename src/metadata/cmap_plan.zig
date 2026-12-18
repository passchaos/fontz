//! An inline retained-table plan; group bytes remain owned by coverage cache.
const std = @import("std");
const cmap = @import("cmap.zig");
const unicode = @import("../variation.zig");

pub const Order = enum { unprepared, fallback, ordered };
const bucket_width: u32 = 1 << 9;
const bucket_count: usize = 2176;

pub const Plan = struct {
    offset: u32 = 0,
    group_count: u32 = 0,
    format: u16 = 0,
    order: Order = .unprepared,
    bucket_first: [bucket_count]u32 = @splat(0),

    pub fn covers(self: *const Plan, comptime counted: bool, bytes: []const u8, cp: u21, work: ?*cmap.WorkStats) bool {
        if (self.order != .ordered) return if (counted) cmap.tableCoversCounted(bytes, cp, work.?) else cmap.tableCovers(bytes, cp);
        if (!unicode.isScalar(cp)) return false;
        if (self.format == 4) {
            if (cp > 0xffff) return false;
            return self.coversFormat4(counted, bytes, @intCast(cp), work);
        }
        if (self.format == 0 or self.format == 6) {
            return self.coversSimpleFormat(bytes, cp);
        }
        if (counted) work.?.binary_queries += 1;
        const bucket: usize = @intCast(cp / bucket_width);
        const bucket_start = self.bucket_first[bucket];
        var lo: usize = if (bucket_start == 0) 0 else @as(usize, bucket_start) - 1;
        var hi: usize = if (bucket + 1 < bucket_count) self.bucket_first[bucket + 1] else self.group_count;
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
        if (lo == 0) return false;
        const index = lo - 1;
        const row = @as(usize, self.offset) + 16 + index * 12;
        if (counted) work.?.group_visits += 1;
        const start = u32At(bytes, row);
        const end = u32At(bytes, row + 4);
        if (cp < start or cp > end) return false;
        const first_glyph = u32At(bytes, row + 8);
        // Preserve legacy nominal glyph arithmetic, including max-u32
        // success at the first codepoint and overflow on the next.
        const glyph = if (self.format == 13) first_glyph else std.math.add(u32, first_glyph, @as(u32, cp) - start) catch return false;
        return glyph != 0;
    }

    fn coversSimpleFormat(self: *const Plan, bytes: []const u8, cp: u21) bool {
        const offset: usize = self.offset;
        const table = bytes[offset..];
        if (self.format == 0) {
            if (cp > 255 or table.len < 6 + 256) return false;
            return table[6 + @as(usize, @intCast(cp))] != 0;
        }
        if (table.len < 10) return false;
        const first_code = u16At(table, 6);
        const entry_count = u16At(table, 8);
        if (cp < first_code or cp >= @as(u32, first_code) + entry_count) return false;
        const index: usize = @intCast(cp - first_code);
        if (10 + index * 2 + 2 > table.len) return false;
        return u16At(table, 10 + index * 2) != 0;
    }

    fn coversFormat4(
        self: *const Plan,
        comptime counted: bool,
        bytes: []const u8,
        cp: u16,
        work: ?*cmap.WorkStats,
    ) bool {
        if (counted) work.?.binary_queries += 1;
        const bucket: usize = @intCast(cp / bucket_width);
        const bucket_start = self.bucket_first[bucket];
        const bucket_end = self.bucket_first[bucket + 1];
        const seg_count: usize = self.group_count;
        var lo: usize = bucket_start;
        var hi: usize = @min(@as(usize, bucket_end) + 1, seg_count);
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
        if (lo >= seg_count) return false;
        const end = u16At(bytes, offset + end_codes + lo * 2);
        if (cp > end) return false;
        const start_codes = 16 + seg_count * 2;
        const start = u16At(bytes, offset + start_codes + lo * 2);
        if (cp < start) return false;
        const id_deltas = start_codes + seg_count * 2;
        const id_range_offsets = id_deltas + seg_count * 2;
        const delta: i16 = @bitCast(u16At(bytes, offset + id_deltas + lo * 2));
        const range_offset = u16At(bytes, offset + id_range_offsets + lo * 2);
        if (range_offset == 0) {
            const glyph = (cp +% @as(u16, @bitCast(delta))) & 0xffff;
            return glyph != 0;
        }
        const address = id_range_offsets + lo * 2 + @as(usize, range_offset) +
            @as(usize, cp - start) * 2;
        const table_len = bytes.len - offset;
        if (address + 2 > table_len) return false;
        var glyph = u16At(bytes, offset + address);
        if (glyph == 0) return false;
        glyph = (glyph +% @as(u16, @bitCast(delta))) & 0xffff;
        return glyph != 0;
    }
};

pub fn prepare(comptime counted: bool, bytes: []const u8, work: ?*cmap.WorkStats) Plan {
    const selected = (if (counted) cmap.scalarSubtableCounted(bytes, work.?) else cmap.scalarSubtable(bytes)) orelse return .{ .order = .fallback };
    var plan = Plan{ .offset = selected.offset, .format = selected.format, .order = .fallback };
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
            while (next_bucket <= 128 and @as(u32, end) >= @as(u32, @intCast(next_bucket)) * bucket_width) {
                plan.bucket_first[next_bucket] = @intCast(i);
                next_bucket += 1;
            }
        }
        while (next_bucket <= 128) {
            plan.bucket_first[next_bucket] = @intCast(seg_count);
            next_bucket += 1;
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
        while (next_bucket < bucket_count and start >= @as(u32, @intCast(next_bucket)) * bucket_width) {
            plan.bucket_first[next_bucket] = @intCast(i);
            next_bucket += 1;
        }
        if (start > end) return plan;
        if (previous_end) |previous| if (start <= previous) return plan;
        previous_end = end;
    }
    while (next_bucket < bucket_count) {
        plan.bucket_first[next_bucket] = count;
        next_bucket += 1;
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
