//! Per-discovery cmap reuse across different descriptor/codepoint queries.
//!
//! Keys own the path and distinguish TTC face indexes. A generation change
//! drops all entries. The provider mutex protects this cache; no table bytes
//! escape into a Resolution or the process-wide metadata index.

const std = @import("std");
const cmap = @import("cmap.zig");
const cmap_plan = @import("cmap_plan.zig");

/// Benchmark preparation separately from the existing public cache driver.
pub fn prepareScalarPlan(bytes: []const u8) cmap_plan.Plan {
    return cmap_plan.prepare(false, bytes, null);
}

pub const max_entries = 64;
pub const max_bytes = 16 * 1024 * 1024;

pub const Limits = struct {
    entries: usize = max_entries,
    /// Retained cmap bytes plus owned path bytes. A table that cannot fit is
    /// still queried, then freed; the cache budget never changes coverage.
    bytes: usize = max_bytes,
};

test {
    _ = @import("coverage_tests.zig");
}

const Entry = struct {
    path: []const u8,
    face_index: u32,
    /// Null records a structural failure, such as a missing cmap. IO failures
    /// are not installed and therefore remain retryable.
    table: ?[]u8,
    num_glyphs: ?u16,
    glyph_count_loaded: bool,
    extended_context: bool,
    context_proof: ?bool,
    scalar_plan: cmap_plan.Plan,
    stamp: u64,

    fn qualifyContext(self: *Entry, comptime counted: bool, table: []const u8, work: ?*cmap.WorkStats) bool {
        if (!self.extended_context) return true;
        if (self.context_proof) |valid| return valid;
        self.context_proof = if (self.num_glyphs) |count| cmap.extendedContextQualified(counted, table, count, work) else false;
        return self.context_proof.?;
    }

    fn variationCovers(self: *Entry, comptime counted: bool, base: u21, selector: u21, work: ?*cmap.WorkStats) bool {
        const table = self.table orelse return false;
        const count = self.num_glyphs orelse return false;
        if (!self.qualifyContext(counted, table, work)) return false;
        return cmap.tableCoversVariationValidated(table, base, selector, count);
    }

    fn bytes(self: Entry) usize {
        return self.path.len + if (self.table) |table| table.len else 0;
    }

    fn deinit(self: Entry, allocator: std.mem.Allocator) void {
        allocator.free(self.path);
        if (self.table) |table| allocator.free(table);
    }
};

pub const Cache = struct {
    allocator: std.mem.Allocator,
    limits: Limits,
    entries: std.ArrayList(Entry) = .empty,
    generation: ?u64 = null,
    resident_bytes: usize = 0,
    stamp: u64 = 0,
    hits: u64 = 0,
    misses: u64 = 0,
    reads: cmap.ReadStats = .{},

    pub fn init(allocator: std.mem.Allocator) Cache {
        return initWithLimits(allocator, .{});
    }

    pub fn initWithLimits(allocator: std.mem.Allocator, limits: Limits) Cache {
        return .{
            .allocator = allocator,
            .limits = .{
                .entries = @min(limits.entries, max_entries),
                .bytes = @min(limits.bytes, max_bytes),
            },
        };
    }

    pub fn deinit(self: *Cache) void {
        self.clear();
        self.entries.deinit(self.allocator);
        self.* = undefined;
    }

    /// Clear retained tables without resetting cumulative work counters.
    pub fn clear(self: *Cache) void {
        for (self.entries.items) |entry| entry.deinit(self.allocator);
        self.entries.clearRetainingCapacity();
        self.resident_bytes = 0;
        self.generation = null;
    }

    pub fn coversCodepoint(
        self: *Cache,
        io: std.Io,
        path: []const u8,
        face_index: u32,
        codepoint: u21,
        generation: u64,
    ) !bool {
        return self.covers(false, io, path, face_index, codepoint, null, generation, null);
    }

    pub fn coversVariationSequence(
        self: *Cache,
        io: std.Io,
        path: []const u8,
        face_index: u32,
        base: u21,
        selector: u21,
        generation: u64,
    ) !bool {
        return self.covers(false, io, path, face_index, base, selector, generation, null);
    }

    /// Instrument actual table work only when explicitly requested.
    pub fn coversCodepointCounted(self: *Cache, io: std.Io, path: []const u8, face_index: u32, codepoint: u21, generation: u64, work: *cmap.WorkStats) !bool {
        return self.covers(true, io, path, face_index, codepoint, null, generation, work);
    }

    pub fn coversVariationSequenceCounted(self: *Cache, io: std.Io, path: []const u8, face_index: u32, base: u21, selector: u21, generation: u64, work: *cmap.WorkStats) !bool {
        return self.covers(true, io, path, face_index, base, selector, generation, work);
    }

    fn covers(
        self: *Cache,
        comptime counted: bool,
        io: std.Io,
        path: []const u8,
        face_index: u32,
        codepoint: u21,
        selector: ?u21,
        generation: u64,
        work: ?*cmap.WorkStats,
    ) !bool {
        if (!@import("../variation.zig").validCoverage(codepoint, selector)) return false;
        if (self.generation == null or self.generation.? != generation) {
            self.clear();
            self.generation = generation;
        }
        if (self.stamp == std.math.maxInt(u64)) {
            for (self.entries.items) |*entry| entry.stamp >>= 1;
            self.stamp >>= 1;
        }
        self.stamp += 1;
        for (self.entries.items) |*entry| {
            if (entry.face_index != face_index or !std.mem.eql(u8, entry.path, path)) continue;
            self.hits += 1;
            entry.stamp = self.stamp;
            if (selector == null) {
                const bytes = entry.table orelse return false;
                if (entry.scalar_plan.order == .unprepared) entry.scalar_plan = cmap_plan.prepare(counted, bytes, work);
                if (entry.extended_context) {
                    if (!entry.glyph_count_loaded) {
                        entry.num_glyphs = try cmap.readGlyphCount(io, path, face_index, &self.reads);
                        entry.glyph_count_loaded = true;
                    }
                    if (!entry.qualifyContext(counted, bytes, work)) return false;
                    if (entry.scalar_plan.order != .ordered) return cmap.scalarSelectedValidatedCovers(counted, bytes, .{ .offset = entry.scalar_plan.offset, .format = entry.scalar_plan.format }, codepoint, work);
                }
                return entry.scalar_plan.covers(counted, bytes, codepoint, work);
            }
            if (selector != null and entry.table != null and !entry.glyph_count_loaded) {
                // Failed IO remains retryable; do not record a missing maxp.
                entry.num_glyphs = try cmap.readGlyphCount(io, path, face_index, &self.reads);
                entry.glyph_count_loaded = true;
            }
            return entry.variationCovers(counted, codepoint, selector.?, work);
        }
        self.misses += 1;
        const data = if (selector == null)
            try cmap.readScalarCoverageData(io, self.allocator, path, face_index, &self.reads)
        else
            try cmap.readCoverageData(io, self.allocator, path, face_index, true, &self.reads);
        const table = data.table;
        var adopted = false;
        defer if (!adopted) {
            if (table) |bytes| self.allocator.free(bytes);
        };
        const proof: ?bool = if (data.extended_context)
            (if (data.num_glyphs) |count| cmap.extendedContextQualified(counted, table.?, count, work) else false)
        else
            null;
        const covered = if (proof) |qualified| blk: {
            if (!qualified) break :blk false;
            if (selector) |vs| break :blk cmap.tableCoversVariationValidated(table.?, codepoint, vs, data.num_glyphs.?);
            const selected = cmap.scalarSubtable(table.?) orelse break :blk false;
            break :blk cmap.scalarSelectedValidatedCovers(counted, table.?, selected, codepoint, work);
        } else coveredBy(counted, table, data.num_glyphs, codepoint, selector, work);
        // Cache installation is best effort. A failed key/entry allocation must
        // not turn a successfully read glyph into a missing glyph.
        adopted = self.put(counted, path, face_index, table, data.num_glyphs, data.glyph_count_loaded, selector == null, data.extended_context, proof, work) catch false;
        return covered;
    }

    /// Adopts table only on true. Oversized/disabled caches query uncached.
    fn put(self: *Cache, comptime counted: bool, path: []const u8, face_index: u32, table: ?[]u8, num_glyphs: ?u16, glyph_count_loaded: bool, prepare_scalar: bool, extended_context: bool, context_proof: ?bool, work: ?*cmap.WorkStats) !bool {
        const bytes = std.math.add(usize, path.len, if (table) |data| data.len else 0) catch return false;
        if (self.limits.entries == 0 or bytes > self.limits.bytes) return false;
        const owned_path = try self.allocator.dupe(u8, path);
        errdefer self.allocator.free(owned_path);
        if (self.entries.items.len == self.entries.capacity) {
            const target = @min(
                self.limits.entries,
                @max(self.entries.items.len + 1, self.entries.items.len * 2),
            );
            try self.entries.ensureTotalCapacityPrecise(self.allocator, target);
        }
        while (self.entries.items.len >= self.limits.entries or
            self.resident_bytes > self.limits.bytes - bytes)
        {
            self.evictOldest();
        }
        self.entries.appendAssumeCapacity(.{
            .path = owned_path,
            .face_index = face_index,
            .table = table,
            .num_glyphs = num_glyphs,
            .glyph_count_loaded = glyph_count_loaded,
            .extended_context = extended_context,
            .context_proof = context_proof,
            .scalar_plan = if (prepare_scalar and table != null) cmap_plan.prepare(counted, table.?, work) else .{},
            .stamp = self.stamp,
        });
        self.resident_bytes += bytes;
        return true;
    }

    fn evictOldest(self: *Cache) void {
        var oldest: usize = 0;
        for (self.entries.items[1..], 1..) |entry, index| {
            if (entry.stamp < self.entries.items[oldest].stamp) oldest = index;
        }
        const entry = self.entries.swapRemove(oldest);
        self.resident_bytes -= entry.bytes();
        entry.deinit(self.allocator);
    }
};

fn coveredBy(comptime counted: bool, table: ?[]const u8, num_glyphs: ?u16, base: u21, selector: ?u21, work: ?*cmap.WorkStats) bool {
    const bytes = table orelse return false;
    if (selector) |value| return cmap.tableCoversVariationSequence(bytes, base, value, num_glyphs orelse return false);
    if (cmap.scalarNeedsGlyphCount(bytes)) return cmap.tableCoversBounded(bytes, base, num_glyphs orelse return false);
    return if (counted) cmap.tableCoversCounted(bytes, base, work.?) else cmap.tableCovers(bytes, base);
}
