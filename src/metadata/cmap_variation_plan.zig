//! Dense selector directory and lazy row proof over cache-owned cmap bytes.
//! Neither bytes nor maxp may change for the lifetime of this plan.
const std = @import("std");
const unicode = @import("../variation.zig");
const variation = @import("cmap_variation.zig");
const WorkStats = @import("cmap_selection.zig").WorkStats;

pub const Plan = struct {
    header: ?variation.Header,
    num_glyphs: u16,
    rows: [256]u32 = @splat(0),
    valid: std.StaticBitSet(256) = .initEmpty(),
    invalid: std.StaticBitSet(256) = .initEmpty(),
    last_defaults: u32 = 0,
    last_mappings: u32 = 0,
    last_proof: enum { none, valid, invalid } = .none,

    pub fn init(comptime counted: bool, bytes: []const u8, num_glyphs: u16, work: ?*WorkStats) Plan {
        var plan = Plan{ .header = null, .num_glyphs = num_glyphs };
        if (num_glyphs != 0) plan.header = variation.prepareHeader(counted, bytes, null, &plan.rows, work);
        return plan;
    }

    pub fn lookup(self: *Plan, comptime counted: bool, bytes: []const u8, base: u21, selector: u21, work: ?*WorkStats) variation.Mapping {
        if (!unicode.validCoverage(base, selector)) return .unsupported;
        const header = self.header orelse return .unsupported;
        const index = variation.selectorIndex(selector).?;
        const row = self.rows[index];
        if (row == 0 or self.invalid.isSet(index)) return .unsupported;
        const table = bytes[header.offset..][0..header.length];
        const defaults = variation.u32At(table, row + 3).?;
        const mappings = variation.u32At(table, row + 7).?;
        if (!self.valid.isSet(index)) {
            // Selectors may legally share complete payloads. Row validity is
            // independent of selector/base, so equal offsets in this same
            // immutable table reuse the most recent complete payload proof.
            if (self.last_proof != .none and defaults == self.last_defaults and mappings == self.last_mappings) {
                if (self.last_proof == .invalid) {
                    self.invalid.set(index);
                    return .unsupported;
                }
                self.valid.set(index);
            } else {
                self.last_defaults = defaults;
                self.last_mappings = mappings;
                const result = variation.checkedRow(counted, table, row, header.records_end, base, self.num_glyphs, work) orelse {
                    self.last_proof = .invalid;
                    self.invalid.set(index);
                    return .unsupported;
                };
                self.last_proof = .valid;
                self.valid.set(index);
                return result;
            }
        }
        if (mappings != 0) {
            const count = variation.u32At(table, mappings).?;
            const offset = @as(usize, mappings) + 4;
            var low: usize = 0;
            var high: usize = count;
            while (low < high) {
                const middle = low + (high - low) / 2;
                if (counted) work.?.variation_lookup_visits += 1;
                if (variation.u24At(table, offset + middle * 5).? < base) low = middle + 1 else high = middle;
            }
            if (low < count) {
                if (counted) work.?.variation_lookup_visits += 1;
                const mapping = offset + low * 5;
                if (variation.u24At(table, mapping).? == base) return .{ .nondefault = variation.u16At(table, mapping + 3).? };
            }
        }
        if (defaults != 0) {
            const count = variation.u32At(table, defaults).?;
            const offset = @as(usize, defaults) + 4;
            var low: usize = 0;
            var high: usize = count;
            while (low < high) {
                const middle = low + (high - low) / 2;
                const range = offset + middle * 4;
                if (counted) work.?.variation_lookup_visits += 1;
                const end = variation.u24At(table, range).? + table[range + 3];
                if (end < base) low = middle + 1 else high = middle;
            }
            if (low < count) {
                if (counted) work.?.variation_lookup_visits += 1;
                if (variation.u24At(table, offset + low * 4).? <= base) return .default;
            }
        }
        return .unsupported;
    }
};
