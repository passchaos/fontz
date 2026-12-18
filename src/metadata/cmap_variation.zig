//! Authoritative OpenType cmap 14 eligibility, independent of nominal cmap.
const std = @import("std");
const unicode = @import("../variation.zig");
const WorkStats = @import("cmap_selection.zig").WorkStats;

pub const Mapping = union(enum) { unsupported, default, nondefault: u16 };

pub const Header = struct {
    offset: usize,
    length: usize,
    records_end: usize,
    selected_row: ?usize,
};

/// A malformed selector row never falls through to nominal coverage. Validate
/// both lists before accepting a matching base, including rows after it.
pub fn lookup(cmap: []const u8, base: u21, selector: u21, num_glyphs: u16) Mapping {
    return lookupImpl(false, cmap, base, selector, num_glyphs, null);
}

pub fn lookupCounted(cmap: []const u8, base: u21, selector: u21, num_glyphs: u16, work: *WorkStats) Mapping {
    return lookupImpl(true, cmap, base, selector, num_glyphs, work);
}

fn lookupImpl(comptime counted: bool, cmap: []const u8, base: u21, selector: u21, num_glyphs: u16, work: ?*WorkStats) Mapping {
    if (!unicode.validCoverage(base, selector) or num_glyphs == 0) return .unsupported;
    const header = prepareHeader(counted, cmap, selector, null, work) orelse return .unsupported;
    const row = header.selected_row orelse return .unsupported;
    return checkedRow(counted, cmap[header.offset..][0..header.length], row, header.records_end, base, num_glyphs, work) orelse .unsupported;
}

/// Prove the complete format-14 directory without validating unrelated rows'
/// payloads. A retained owner may populate the dense Unicode selector index.
pub fn prepareHeader(comptime counted: bool, cmap: []const u8, selector: ?u21, directory: ?*[256]u32, work: ?*WorkStats) ?Header {
    if (cmap.len < 4 or u16At(cmap, 0) != 0) return null;
    const count = u16At(cmap, 2) orelse return null;
    if (count == 0 or count > 1024 or 4 + @as(usize, count) * 8 > cmap.len) return null;
    var found: ?usize = null;
    for (0..count) |i| {
        if (counted) work.?.variation_selector_visits += 1;
        const record = 4 + i * 8;
        // Format 14 is defined exclusively for Unicode platform encoding 5.
        if (u16At(cmap, record) != 0 or u16At(cmap, record + 2) != 5) continue;
        const offset = u32At(cmap, record + 4) orelse return null;
        if (offset < 4 + @as(usize, count) * 8 or offset > cmap.len or cmap.len - offset < 10) return null;
        if (u16At(cmap, offset) != 14) continue;
        if (found != null) return null;
        found = offset;
    }
    const offset = found orelse return null;
    const bytes = cmap[offset..];
    const length = u32At(bytes, 2) orelse return null;
    if (length < 10 or length > bytes.len) return null;
    const table = bytes[0..length];
    const rows = u32At(table, 6) orelse return null;
    if (@as(u64, rows) * 11 > table.len - 10) return null;
    const records_end: usize = 10 + @as(usize, rows) * 11;
    var previous: ?u32 = null;
    var selected: ?usize = null;
    for (0..rows) |i| {
        if (counted) work.?.variation_selector_visits += 1;
        const row = 10 + i * 11;
        const value = u24At(table, row) orelse return null;
        if (value > 0x10ffff) return null;
        const index = selectorIndex(@intCast(value)) orelse return null;
        if (previous) |prev| if (value <= prev) return null;
        previous = value;
        if (selector) |wanted| if (wanted == value) {
            selected = row;
        };
        if (directory) |entries| entries[index] = @intCast(row);
    }
    return .{ .offset = offset, .length = length, .records_end = records_end, .selected_row = selected };
}

pub fn selectorIndex(selector: u21) ?usize {
    if (selector >= 0xfe00 and selector <= 0xfe0f) return selector - 0xfe00;
    if (selector >= 0xe0100 and selector <= 0xe01ef) return 16 + @as(usize, selector - 0xe0100);
    return null;
}

/// Null is a malformed row; unsupported is a valid row without this base.
/// Keeping these states distinct lets owners cache row proof independently of
/// the requested sequence, while a broken sibling selector remains isolated.
pub fn checkedRow(comptime counted: bool, table: []const u8, row: usize, records_end: usize, base: u21, num_glyphs: u16, work: ?*WorkStats) ?Mapping {
    const defaults = u32At(table, row + 3) orelse return null;
    const nondefaults = u32At(table, row + 7) orelse return null;
    const default_match = defaultContains(counted, table, defaults, records_end, base, work) orelse return null;
    const nondefault_match = nondefaultGlyph(counted, table, nondefaults, records_end, base, num_glyphs, work) orelse return null;
    if (!disjointLists(counted, table, defaults, nondefaults, work)) return null;
    if (nondefault_match != 0) {
        if (default_match) return null;
        return .{ .nondefault = nondefault_match };
    }
    return if (default_match) .default else .unsupported;
}

/// The format requires separate storage and disjoint Unicode sets, including
/// mappings other than the requested sequence. Called after list validation.
fn disjointLists(comptime counted: bool, table: []const u8, defaults: u32, nondefaults: u32, work: ?*WorkStats) bool {
    if (defaults == 0 or nondefaults == 0) return true;
    const range_count = u32At(table, defaults).?;
    const mapping_count = u32At(table, nondefaults).?;
    const range_end = @as(usize, defaults) + 4 + @as(usize, range_count) * 4;
    const mapping_end = @as(usize, nondefaults) + 4 + @as(usize, mapping_count) * 5;
    if (defaults < mapping_end and nondefaults < range_end) return false;
    var range: usize = 0;
    for (0..mapping_count) |i| {
        if (counted) work.?.variation_validation_visits += 1;
        const value = u24At(table, @as(usize, nondefaults) + 4 + i * 5).?;
        while (range < range_count) : (range += 1) {
            if (counted) work.?.variation_validation_visits += 1;
            const row = @as(usize, defaults) + 4 + range * 4;
            const first = u24At(table, row).?;
            const last = first + table[row + 3];
            if (value > last) continue;
            if (value >= first) return false;
            break;
        }
    }
    return true;
}

fn defaultContains(comptime counted: bool, table: []const u8, offset: u32, records_end: usize, base: u21, work: ?*WorkStats) ?bool {
    if (offset == 0) return false;
    if (offset < records_end) return null;
    const count = u32At(table, offset) orelse return null;
    const start = @as(usize, offset) + 4;
    if (@as(u64, count) * 4 > table.len - start) return null;
    var previous_end: ?u32 = null;
    var matches = false;
    for (0..count) |i| {
        if (counted) work.?.variation_validation_visits += 1;
        const row = start + i * 4;
        const first = u24At(table, row) orelse return null;
        const last = first + table[row + 3];
        if (!scalarRange(first, last)) return null;
        if (previous_end) |previous| if (first <= previous) return null;
        previous_end = last;
        if (base >= first and base <= last) matches = true;
    }
    return matches;
}

/// Zero means absent; null means malformed. Even an unrelated invalid glyph
/// cannot be used as proof that this selector's mapping table is trustworthy.
fn nondefaultGlyph(comptime counted: bool, table: []const u8, offset: u32, records_end: usize, base: u21, num_glyphs: u16, work: ?*WorkStats) ?u16 {
    if (offset == 0) return 0;
    if (offset < records_end) return null;
    const count = u32At(table, offset) orelse return null;
    const start = @as(usize, offset) + 4;
    if (@as(u64, count) * 5 > table.len - start) return null;
    var previous: ?u32 = null;
    var glyph: u16 = 0;
    for (0..count) |i| {
        if (counted) work.?.variation_validation_visits += 1;
        const row = start + i * 5;
        const value = u24At(table, row) orelse return null;
        if (!scalarRange(value, value)) return null;
        if (previous) |prev| if (value <= prev) return null;
        previous = value;
        const mapped = u16At(table, row + 3) orelse return null;
        if (mapped == 0 or mapped >= num_glyphs) return null;
        if (value == base) glyph = mapped;
    }
    return glyph;
}

fn scalarRange(first: u32, last: u32) bool {
    return first <= last and last <= 0x10ffff and (last < 0xd800 or first > 0xdfff);
}

pub fn u16At(bytes: []const u8, offset: usize) ?u16 {
    if (offset > bytes.len or bytes.len - offset < 2) return null;
    return std.mem.readInt(u16, bytes[offset..][0..2], .big);
}

pub fn u24At(bytes: []const u8, offset: usize) ?u32 {
    if (offset > bytes.len or bytes.len - offset < 3) return null;
    return @as(u32, bytes[offset]) << 16 | @as(u32, bytes[offset + 1]) << 8 | bytes[offset + 2];
}

pub fn u32At(bytes: []const u8, offset: usize) ?u32 {
    if (offset > bytes.len or bytes.len - offset < 4) return null;
    return std.mem.readInt(u32, bytes[offset..][0..4], .big);
}
