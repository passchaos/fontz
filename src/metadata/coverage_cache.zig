//! Per-discovery cmap reuse across different descriptor/codepoint queries.
//!
//! Keys own the path and distinguish TTC face indexes. A generation change
//! drops all entries. The provider mutex protects this cache; no table bytes
//! escape into a Resolution or the process-wide metadata index.

const std = @import("std");
const cmap = @import("cmap.zig");
const cmap_plan = @import("cmap_plan.zig");
const variation_plan = @import("cmap_variation_plan.zig");
const variation_mapping = @import("cmap_variation.zig");
const CoverageProbe = @import("../types.zig").CoverageProbe;

/// Benchmark preparation separately from the existing public cache driver.
pub fn prepareScalarPlan(bytes: []const u8) cmap_plan.Plan {
    return cmap_plan.prepare(false, bytes, null);
}

pub const max_entries = 64;
pub const max_bytes = 16 * 1024 * 1024;

pub const Limits = struct {
    entries: usize = max_entries,
    /// Retained cmap/path bytes plus lazily allocated UVS and nominal plans. A table that cannot fit is
    /// still queried, then freed; the cache budget never changes coverage.
    bytes: usize = max_bytes,
};

test {
    _ = @import("coverage_tests.zig");
}

const VariationState = struct {
    mapping: variation_plan.Plan,
    nominal: cmap_plan.StrictNominalPlan = .{},
};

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
    variation: ?*VariationState = null,
    stamp: u64,

    fn qualifyContext(self: *Entry, comptime counted: bool, table: []const u8, work: ?*cmap.WorkStats) bool {
        if (!self.extended_context) return true;
        if (self.context_proof) |valid| return valid;
        self.context_proof = if (self.num_glyphs) |count| cmap.extendedContextQualified(counted, table, count, work) else false;
        return self.context_proof.?;
    }

    fn bytes(self: *const Entry) usize {
        const plans: usize = if (self.variation != null) @sizeOf(VariationState) else 0;
        return self.path.len + (if (self.table) |table| table.len else 0) + plans;
    }

    fn deinit(self: *const Entry, allocator: std.mem.Allocator) void {
        if (self.variation) |state| {
            allocator.destroy(state);
        }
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
        for (self.entries.items) |*entry| entry.deinit(self.allocator);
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
            if (counted) work.?.cache_entry_visits += 1;
            if (entry.face_index != face_index or !std.mem.eql(u8, entry.path, path)) continue;
            self.hits += 1;
            entry.stamp = self.stamp;
            if (selector == null) {
                const bytes = entry.table orelse return false;
                if (entry.scalar_plan.order == .unprepared) @call(.never_inline, prepareScalarEntry, .{ entry, counted, bytes, work });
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
            return self.variationCovers(counted, entry, codepoint, selector.?, work);
        }
        self.misses += 1;
        return @call(.never_inline, coldCover, .{ self, counted, io, path, face_index, codepoint, selector, work });
    }

    /// Validate the primary probe and remaining probes in order. A cached
    /// entry stays stable while querying it: no eviction/append occurs, and
    /// the provider mutex protects this complete operation.
    pub fn coversProbes(self: *Cache, io: std.Io, path: []const u8, face_index: u32, first: CoverageProbe, rest: []const CoverageProbe, generation: u64) !bool {
        if (rest.len == 0) return self.covers(false, io, path, face_index, first.codepoint, first.variation_selector, generation, null);
        return self.coversProbesImpl(false, io, path, face_index, first, rest, generation, null);
    }

    pub fn coversProbesCounted(self: *Cache, io: std.Io, path: []const u8, face_index: u32, first: CoverageProbe, rest: []const CoverageProbe, generation: u64, work: *cmap.WorkStats) !bool {
        if (rest.len == 0) return self.covers(true, io, path, face_index, first.codepoint, first.variation_selector, generation, work);
        return self.coversProbesImpl(true, io, path, face_index, first, rest, generation, work);
    }

    fn coversProbesImpl(self: *Cache, comptime counted: bool, io: std.Io, path: []const u8, face_index: u32, first: CoverageProbe, rest: []const CoverageProbe, generation: u64, work: ?*cmap.WorkStats) !bool {
        if (!first.valid()) return false;
        self.touch(generation);
        var target: ?*Entry = null;
        for (self.entries.items) |*entry| {
            if (counted) work.?.cache_entry_visits += 1;
            if (entry.face_index == face_index and std.mem.eql(u8, entry.path, path)) {
                target = entry;
                break;
            }
        }
        if (target) |entry| {
            self.hits += 1;
            entry.stamp = self.stamp;
            if (!try self.queryEntry(counted, io, entry, path, face_index, first.codepoint, first.variation_selector, work)) return false;
        } else {
            self.misses += 1;
            if (!try @call(.never_inline, coldCover, .{ self, counted, io, path, face_index, first.codepoint, first.variation_selector, work })) return false;
            // Successful installation appends the queried entry. Best-effort
            // installation may fail or be disabled; keep the original driver
            // in that case rather than holding an uncached borrowed table.
            if (self.entries.items.len != 0) {
                const last = &self.entries.items[self.entries.items.len - 1];
                if (counted) work.?.cache_entry_visits += 1;
                if (last.face_index == face_index and std.mem.eql(u8, last.path, path)) target = last;
            }
        }
        if (target) |entry| {
            for (rest) |probe| {
                if (!probe.valid()) return false;
                self.touch(generation);
                self.hits += 1;
                entry.stamp = self.stamp;
                if (!try self.queryEntry(counted, io, entry, path, face_index, probe.codepoint, probe.variation_selector, work)) return false;
            }
        } else {
            for (rest) |probe| {
                if (!try self.covers(counted, io, path, face_index, probe.codepoint, probe.variation_selector, generation, work)) return false;
            }
        }
        return true;
    }

    inline fn touch(self: *Cache, generation: u64) void {
        if (self.generation == null or self.generation.? != generation) {
            self.clear();
            self.generation = generation;
        }
        if (self.stamp == std.math.maxInt(u64)) {
            for (self.entries.items) |*entry| entry.stamp >>= 1;
            self.stamp >>= 1;
        }
        self.stamp += 1;
    }

    inline fn queryEntry(self: *Cache, comptime counted: bool, io: std.Io, entry: *Entry, path: []const u8, face_index: u32, codepoint: u21, selector: ?u21, work: ?*cmap.WorkStats) !bool {
        if (selector == null) {
            const bytes = entry.table orelse return false;
            if (entry.scalar_plan.order == .unprepared) @call(.never_inline, prepareScalarEntry, .{ entry, counted, bytes, work });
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
        return self.variationCovers(counted, entry, codepoint, selector.?, work);
    }

    /// Reading, qualification and installation have their own stack frame;
    /// neither IO scratch nor the large scalar plan belongs to warm lookup.
    fn coldCover(self: *Cache, comptime counted: bool, io: std.Io, path: []const u8, face_index: u32, codepoint: u21, selector: ?u21, work: ?*cmap.WorkStats) !bool {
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
            if (selector) |vs| break :blk variationCoversTable(counted, table.?, codepoint, vs, data.num_glyphs.?, work);
            const selected = cmap.scalarSubtable(table.?) orelse break :blk false;
            break :blk cmap.scalarSelectedValidatedCovers(counted, table.?, selected, codepoint, work);
        } else coveredBy(counted, table, data.num_glyphs, codepoint, selector, work);
        // Cache installation is best effort. A failed key/entry allocation must
        // not turn a successfully read glyph into a missing glyph.
        adopted = self.put(counted, path, face_index, table, data.num_glyphs, data.glyph_count_loaded, selector == null, data.extended_context, proof, work) catch false;
        return covered;
    }

    fn variationCovers(self: *Cache, comptime counted: bool, entry: *Entry, base: u21, selector: u21, work: ?*cmap.WorkStats) bool {
        const table = entry.table orelse return false;
        const count = entry.num_glyphs orelse return false;
        if (count == 0 or !entry.qualifyContext(counted, table, work)) return false;
        // Cache bytes are immutable and owned until eviction/refresh. Proof is
        // allocated only for UVS consumers and charged to the same byte budget.
        // Allocation/budget failure keeps the exact checked query available.
        if (entry.variation == null and @sizeOf(VariationState) <= self.limits.bytes - self.resident_bytes) {
            if (self.allocator.create(VariationState)) |state| {
                state.* = .{ .mapping = variation_plan.Plan.init(counted, table, count, work) };
                entry.variation = state;
                self.resident_bytes += @sizeOf(VariationState);
            } else |_| {}
        }
        const state = entry.variation orelse return variationCoversTable(counted, table, base, selector, count, work);
        return switch (state.mapping.lookup(counted, table, base, selector, work)) {
            .unsupported => false,
            .nondefault => true,
            .default => blk: {
                // The compact 20-byte nominal plan lives with its mapping
                // proof: first default use performs no second allocation.
                // It has its own strict Unicode/declared-length contract.
                if (state.nominal.state == .unprepared) state.nominal = cmap_plan.prepareStrictNominal(counted, table, work);
                break :blk state.nominal.covers(counted, table, base, count, work);
            },
        };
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
    if (selector) |value| return variationCoversTable(counted, bytes, base, value, num_glyphs orelse return false, work);
    if (cmap.scalarNeedsGlyphCount(bytes)) return cmap.tableCoversBounded(bytes, base, num_glyphs orelse return false);
    return if (counted) cmap.tableCoversCounted(bytes, base, work.?) else cmap.tableCovers(bytes, base);
}

/// The owner has qualified extended contexts before reaching this fallback.
/// Budget/OOM fallback still charges its complete UVS and nominal table work.
fn variationCoversTable(comptime counted: bool, table: []const u8, base: u21, selector: u21, count: u16, work: ?*cmap.WorkStats) bool {
    const result = if (counted) variation_mapping.lookupCounted(table, base, selector, count, work.?) else variation_mapping.lookup(table, base, selector, count);
    return switch (result) {
        .unsupported => false,
        .nondefault => true,
        .default => nominalCoversTable(counted, table, base, count, work),
    };
}

fn nominalCoversTable(comptime counted: bool, table: []const u8, base: u21, count: u16, work: ?*cmap.WorkStats) bool {
    const selected = (if (counted) cmap.strictScalarSubtableCounted(table, work.?) else cmap.strictScalarSubtable(table)) orelse return false;
    return cmap.defaultNominalSelectedValidatedCovers(counted, table, selected, base, count, work);
}

// Keep the retained scalar plan's 8KB return temporary out of warm lookup.
fn prepareScalarEntry(entry: *Entry, comptime counted: bool, bytes: []const u8, work: ?*cmap.WorkStats) void {
    entry.scalar_plan = cmap_plan.prepare(counted, bytes, work);
}
