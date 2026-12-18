//! Visible-catalog matching over real sfnt metadata and retained read leases.

const std = @import("std");
const types = @import("types.zig");
const index = @import("metadata_index.zig");
const matching = @import("metadata/matching.zig");
const font = @import("metadata/test_font.zig");
const hooks = @import("concurrency_hooks.zig");
const a = std.testing.allocator;
const io = std.testing.io;

const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,

    fn init() !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const len = try tmp.dir.realPath(io, &buffer);
        return .{ .tmp = tmp, .root = try a.dupe(u8, buffer[0..len]) };
    }

    fn deinit(self: *Fixture) void {
        a.free(self.root);
        self.tmp.cleanup();
    }

    fn options(self: *const Fixture, roots: *[1][]const u8) index.Options {
        roots.* = .{self.root};
        return .{ .roots = roots, .enable_cache = false };
    }

    fn write(self: *Fixture, options_list: []const font.TestFontOptions) !void {
        var scratch = std.heap.ArenaAllocator.init(a);
        defer scratch.deinit();
        const allocator = scratch.allocator();
        const fonts = try allocator.alloc([]const u8, options_list.len);
        for (options_list, fonts) |font_options, *bytes| bytes.* = try font.buildTestFont(allocator, font_options);
        const collection = try font.buildTestCollection(allocator, fonts);
        try self.tmp.dir.writeFile(io, .{ .sub_path = "catalog.ttc", .data = collection });
    }

    // One real fvar face per cohort supplies N records without hundreds of
    // files. A base face plus 512 legal named instances reaches N = 513.
    fn writeCohorts(self: *Fixture, hidden: usize, visible: usize) !void {
        var scratch = std.heap.ArenaAllocator.init(a);
        defer scratch.deinit();
        const allocator = scratch.allocator();
        var options_list: [2]font.TestFontOptions = undefined;
        var count: usize = 0;
        for ([_]usize{ hidden, visible }, 0..) |face_count, cohort| {
            if (face_count == 0) continue;
            const prefix = if (cohort == 0) "H" else "V";
            const instances = try allocator.alloc(font.TestInstance, face_count - 1);
            for (instances, 1..) |*instance, number| instance.* = .{
                .subfamily = "Named",
                .postscript_name = try std.fmt.allocPrint(allocator, "{s}{d}", .{ prefix, number }),
                .weight = if (number == face_count - 1) 400 else 700,
            };
            options_list[count] = .{
                .family = if (cohort == 0) ".Catalog Hidden" else "Catalog Visible",
                .postscript_name = try std.fmt.allocPrint(allocator, "{s}0", .{prefix}),
                .weight = 700,
                .instances = instances,
            };
            count += 1;
        }
        if (count != 0) try self.write(options_list[0..count]);
    }
};

const Filter = struct {
    const Mode = enum { all, regular, none };

    mode: Mode = .all,
    reject_postscript: ?[]const u8 = null,
    fail_at: ?usize = null,
    calls: usize = 0,
    visited: [513]*const index.Face = undefined,

    pub fn accept(self: *Filter, face: *const index.Face) !bool {
        if (self.calls >= self.visited.len) return error.TestUnexpectedResult;
        const call = self.calls;
        self.visited[call] = face;
        self.calls += 1;
        if (self.fail_at == call) return error.OutOfMemory;
        if (self.reject_postscript) |name| {
            if (std.mem.eql(u8, name, face.postscript_name)) return false;
        }
        return switch (self.mode) {
            .all => true,
            .regular => face.weight == 400,
            .none => false,
        };
    }
};

// Reconstruct the old primary-family visibility predicate and original face
// order, then use the actual matcher. This reference intentionally does not
// model the removed query-time allocation or its earlier OOM point.
fn reference(lease: index.ReadLease, query: types.Query, filter: anytype) !?*const index.Face {
    if (!query.validCoverage() or query.postscript_name != null) return null;
    const snapshot = lease.snapshot orelse return null;
    const faces = snapshot.payload.faces;
    var indices: [513]u32 = undefined;
    var count: usize = 0;
    for (faces, 0..) |face, face_index| {
        if (face.family.len != 0 and face.family[0] == '.') continue;
        if (count == indices.len) return error.TestUnexpectedResult;
        indices[count] = @intCast(face_index);
        count += 1;
    }
    return matching.selectFiltered(index.Face, a, faces, indices[0..count], query, filter);
}

fn expectTrace(expected: *const Filter, actual: *const Filter) !void {
    try std.testing.expectEqual(expected.calls, actual.calls);
    for (expected.visited[0..expected.calls], actual.visited[0..actual.calls]) |before, after| {
        try std.testing.expect(before == after);
        try std.testing.expect(after.family.len == 0 or after.family[0] != '.');
    }
}

fn expectReference(lease: index.ReadLease, query: types.Query, mode: Filter.Mode, reject_postscript: ?[]const u8) !?*const index.Face {
    var expected = Filter{ .mode = mode, .reject_postscript = reject_postscript };
    var actual = Filter{ .mode = mode, .reject_postscript = reject_postscript };
    const before = try reference(lease, query, &expected);
    const after = try lease.findCatalogFaceFiltered(a, query, &actual);
    try std.testing.expect(before == after);
    try expectTrace(&expected, &actual);
    return after;
}

test "coverage matching catalog empty and all-hidden lists do not screen or allocate" {
    for ([_]usize{ 0, 513 }) |hidden| {
        var fixture = try Fixture.init();
        defer fixture.deinit();
        index.reset(io);
        defer index.reset(io);
        try fixture.writeCohorts(hidden, 0);
        var roots: [1][]const u8 = undefined;
        var lease = index.acquireRead(io, fixture.options(&roots));
        defer lease.deinit();
        try std.testing.expect(lease.available());
        try std.testing.expectEqual(hidden, lease.snapshot.?.payload.faces.len);
        try std.testing.expect((try expectReference(lease, .{ .family = "" }, .all, null)) == null);
        var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
        var filter: Filter = .{};
        try std.testing.expect((try lease.findCatalogFaceFiltered(failing.allocator(), .{ .family = "" }, &filter)) == null);
        try std.testing.expectEqual(@as(usize, 0), filter.calls);
        try std.testing.expectEqual(@as(usize, 0), failing.allocations);
        try std.testing.expect(!failing.has_induced_failure);
    }
}

test "coverage matching catalog visibility uses primary family despite localized aliases" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    index.reset(io);
    defer index.reset(io);
    try fixture.write(&.{
        .{ .family = ".Catalog Hidden", .localized_family = .{ .name = "Catalog Public Alias" }, .postscript_name = "Hidden-Bold", .weight = 700 },
        .{ .family = "Catalog Visible", .localized_family = .{ .name = ".Catalog Hidden Alias" }, .postscript_name = "Visible-Regular", .weight = 400 },
    });
    var roots: [1][]const u8 = undefined;
    const options = fixture.options(&roots);
    var lease = index.acquireRead(io, options);
    defer lease.deinit();
    const hidden = lease.findByPostScript("Hidden-Bold").?;
    var family_filter: Filter = .{};
    try std.testing.expect((try lease.findFaceFiltered(a, .{ .family = "Catalog Public Alias", .weight = 700 }, options, &family_filter)).? == hidden);
    const faces = lease.snapshot.?.payload.faces;
    const all_indices = [_]u32{ 0, 1 };
    try std.testing.expect(matching.selectBestFace(index.Face, faces, &all_indices, .{ .family = "", .weight = 700 }).? == hidden);
    const selected = (try expectReference(lease, .{ .family = "", .weight = 700 }, .all, null)).?;
    try std.testing.expectEqualStrings("Visible-Regular", selected.postscript_name);

    for ([_]types.Query{
        .{ .family = "", .postscript_name = "Hidden-Bold" },
        .{ .family = "", .postscript_name = "Visible-Regular" },
        .{ .family = "", .required_codepoint = 0x110000 },
        .{ .family = "", .required_variation_selector = 0xfe0f },
    }) |query| {
        var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
        var filter: Filter = .{};
        try std.testing.expect((try lease.findCatalogFaceFiltered(failing.allocator(), query, &filter)) == null);
        try std.testing.expectEqual(@as(usize, 0), filter.calls);
        try std.testing.expect(!failing.has_induced_failure);
    }
}

test "coverage matching catalog preserves optical ties and legal named TTC identities" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    index.reset(io);
    defer index.reset(io);
    const near = font.TestAxis{ .min = 12, .default = 24, .max = 36 };
    try fixture.write(&.{
        .{ .family = ".Hidden Optical", .postscript_name = "Hidden-Optical", .weight = 700, .opsz = near },
        .{ .family = "Catalog Static", .postscript_name = "Static-Bold", .weight = 700 },
        .{ .family = "Catalog Near", .postscript_name = "Near-Regular", .instances = &.{.{ .subfamily = "Bold", .postscript_name = "Near-Bold", .weight = 700 }}, .opsz = near },
        .{ .family = "Catalog Twin", .postscript_name = "Twin-Regular", .instances = &.{.{ .subfamily = "Bold", .postscript_name = "Twin-Bold", .weight = 700 }}, .opsz = near },
        .{ .family = "Catalog Far", .postscript_name = "Far-Bold", .weight = 700, .opsz = .{ .min = 36, .default = 48, .max = 72 } },
    });
    var roots: [1][]const u8 = undefined;
    var lease = index.acquireRead(io, fixture.options(&roots));
    defer lease.deinit();
    const cases = [_]struct { opsz: ?f32, reject: ?[]const u8 = null, postscript: []const u8, face_index: u32, instance: u16 }{
        .{ .opsz = null, .postscript = "Static-Bold", .face_index = 1, .instance = 0 },
        .{ .opsz = 24, .postscript = "Near-Bold", .face_index = 2, .instance = 1 },
        .{ .opsz = 24, .reject = "Near-Bold", .postscript = "Twin-Bold", .face_index = 3, .instance = 1 },
        .{ .opsz = 48, .postscript = "Far-Bold", .face_index = 4, .instance = 0 },
    };
    for (cases) |case| {
        const selected = (try expectReference(lease, .{ .family = "", .weight = 700, .opsz = case.opsz }, .all, case.reject)).?;
        try std.testing.expectEqualStrings(case.postscript, selected.postscript_name);
        try std.testing.expectEqual(case.face_index, selected.face_index);
        try std.testing.expectEqual(case.instance, selected.named_instance);
        try std.testing.expectEqual(@as(u16, 700), selected.weight);
        try std.testing.expect(std.mem.endsWith(u8, selected.path, "/catalog.ttc"));
    }
}

test "coverage matching catalog 512 and 513 thresholds preserve screening and OOM boundaries" {
    const cases = [_]struct { hidden: usize, visible: usize }{
        .{ .hidden = 0, .visible = 512 },
        .{ .hidden = 0, .visible = 513 },
        .{ .hidden = 128, .visible = 385 },
    };
    for (cases) |case| {
        var fixture = try Fixture.init();
        defer fixture.deinit();
        index.reset(io);
        defer index.reset(io);
        try fixture.writeCohorts(case.hidden, case.visible);
        var roots: [1][]const u8 = undefined;
        var options = fixture.options(&roots);
        const cache_path = if (case.hidden != 0)
            try std.fs.path.join(a, &.{ fixture.root, "metadata.cache" })
        else
            null;
        defer if (cache_path) |path| a.free(path);
        if (cache_path) |path| {
            options.enable_cache = true;
            options.cache_path = path;
        }
        var lease = index.acquireRead(io, options);
        defer lease.deinit();
        try std.testing.expect(lease.available());
        try std.testing.expect(!index.lastBuildUsedCache());
        const faces = lease.snapshot.?.payload.faces;
        try std.testing.expectEqual(case.hidden + case.visible, faces.len);
        const query = types.Query{ .family = "", .weight = 700 };
        const preferred = lease.findByPostScript("V0").?;
        for ([_]Filter.Mode{ .all, .regular, .none }) |mode| {
            var expected = Filter{ .mode = mode };
            var actual = Filter{ .mode = mode };
            const before = try reference(lease, query, &expected);
            var tracked = std.testing.FailingAllocator.init(a, .{});
            const after = try lease.findCatalogFaceFiltered(tracked.allocator(), query, &actual);
            try std.testing.expect(before == after);
            try expectTrace(&expected, &actual);
            try std.testing.expectEqual(@as(usize, if (mode == .all) 1 else case.visible), actual.calls);
            try std.testing.expectEqual(@as(usize, if (mode != .all and case.visible > 512) 1 else 0), tracked.allocations);
            try std.testing.expectEqual(tracked.allocated_bytes, tracked.freed_bytes);
            if (mode == .regular) {
                try std.testing.expectEqual(@as(u16, @intCast(case.visible - 1)), after.?.named_instance);
                try std.testing.expectEqual(@as(u32, if (case.hidden == 0) 0 else 1), after.?.face_index);
            }
        }
        for ([_]types.Query{
            .{ .family = "", .weight = 450 },
            .{ .family = "", .weight = 700, .style = .italic, .stretch = 75 },
            .{ .family = "", .weight = 700, .opsz = 24 },
        }) |descriptor_query| {
            _ = try expectReference(lease, descriptor_query, .regular, null);
        }

        // The preferred hit now succeeds even with a failing query allocator:
        // visibility belongs to the snapshot and needs no query allocation.
        var hit_allocator = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
        var hit_filter: Filter = .{};
        try std.testing.expect((try lease.findCatalogFaceFiltered(hit_allocator.allocator(), query, &hit_filter)).? == preferred);
        try std.testing.expectEqual(@as(usize, 1), hit_filter.calls);
        try std.testing.expectEqual(@as(usize, 0), hit_allocator.allocations);
        try std.testing.expect(!hit_allocator.has_induced_failure);

        var fallback_allocator = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
        var fallback_filter = Filter{ .mode = .regular };
        if (case.visible > 512) {
            // Only the matcher's eligibility storage can fail now, after the
            // preferred face rejects and before screening another visible face.
            try std.testing.expectError(error.OutOfMemory, lease.findCatalogFaceFiltered(fallback_allocator.allocator(), query, &fallback_filter));
            try std.testing.expectEqual(@as(usize, 1), fallback_filter.calls);
            try std.testing.expect(fallback_filter.visited[0] == preferred);
            try std.testing.expect(fallback_allocator.has_induced_failure);
            try std.testing.expectEqual(fallback_allocator.allocated_bytes, fallback_allocator.freed_bytes);

            var filter_allocator = std.testing.FailingAllocator.init(a, .{});
            var error_filter = Filter{ .mode = .regular, .fail_at = 2 };
            try std.testing.expectError(error.OutOfMemory, lease.findCatalogFaceFiltered(filter_allocator.allocator(), query, &error_filter));
            try std.testing.expectEqual(@as(usize, 3), error_filter.calls);
            try std.testing.expect(error_filter.visited[0] == preferred);
            try std.testing.expect(error_filter.visited[1] == &faces[1]);
            try std.testing.expect(error_filter.visited[2] == &faces[2]);
            try std.testing.expectEqual(@as(usize, 1), filter_allocator.allocations);
            try std.testing.expectEqual(case.visible * @sizeOf(u32), filter_allocator.allocated_bytes);
            try std.testing.expectEqual(filter_allocator.allocated_bytes, filter_allocator.freed_bytes);
        } else {
            const selected = (try lease.findCatalogFaceFiltered(fallback_allocator.allocator(), query, &fallback_filter)).?;
            try std.testing.expectEqual(@as(u16, 400), selected.weight);
            try std.testing.expectEqual(case.visible, fallback_filter.calls);
            try std.testing.expect(!fallback_allocator.has_induced_failure);
            try std.testing.expectEqual(@as(usize, 0), fallback_allocator.allocations);
        }
        var preferred_error_allocator = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
        var preferred_error = Filter{ .fail_at = 0 };
        try std.testing.expectError(error.OutOfMemory, lease.findCatalogFaceFiltered(preferred_error_allocator.allocator(), query, &preferred_error));
        try std.testing.expectEqual(@as(usize, 1), preferred_error.calls);
        try std.testing.expect(!preferred_error_allocator.has_induced_failure);

        if (cache_path != null) {
            // Reuse the mixed fixture to prove cache-loaded records derive the
            // same ordered visible list, while the scan-built lease stays alive.
            index.reset(io);
            var cached = index.acquireRead(io, options);
            defer cached.deinit();
            try std.testing.expect(cached.available());
            try std.testing.expect(index.lastBuildUsedCache());
            try std.testing.expect(cached.epoch != lease.epoch);
            try std.testing.expectEqual(case.hidden + case.visible, cached.snapshot.?.payload.faces.len);
            try std.testing.expectEqualSlices(u32, lease.snapshot.?.payload.visible_catalog_indices, cached.snapshot.?.payload.visible_catalog_indices);
            _ = try expectReference(cached, query, .regular, null);
            var cached_allocator = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
            var cached_filter = Filter{ .mode = .regular };
            const selected = (try cached.findCatalogFaceFiltered(cached_allocator.allocator(), query, &cached_filter)).?;
            try std.testing.expectEqual(@as(u16, 400), selected.weight);
            try std.testing.expectEqual(case.visible, cached_filter.calls);
            try std.testing.expect(!cached_allocator.has_induced_failure);
        }
    }
}

const ResetFilter = struct {
    base: Filter,
    reset_done: bool = false,

    pub fn accept(self: *ResetFilter, face: *const index.Face) !bool {
        if (!self.reset_done) {
            index.reset(io);
            self.reset_done = true;
        }
        return self.base.accept(face);
    }
};

const Destruction = struct {
    epoch: u64,
    calls: usize = 0,

    fn callback(context: *anyopaque, point: hooks.Point, epoch: u64) void {
        const self: *Destruction = @ptrCast(@alignCast(context));
        if (point == .snapshot_destroyed and epoch == self.epoch) self.calls += 1;
    }
};

test "coverage matching catalog filter reset retains old indices until lease release" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    index.reset(io);
    defer index.reset(io);
    try fixture.write(&.{
        .{ .family = "Old Catalog", .postscript_name = "Old-Bold", .weight = 700 },
        .{ .family = "Old Catalog", .postscript_name = "Old-Regular", .weight = 400 },
    });
    var roots: [1][]const u8 = undefined;
    const options = fixture.options(&roots);
    var old = index.acquireRead(io, options);
    var released = false;
    defer if (!released) old.deinit();
    try std.testing.expect(old.available());
    const old_epoch = old.epoch;
    const query = types.Query{ .family = "", .weight = 700 };
    var expected = Filter{ .mode = .regular };
    const before = (try reference(old, query, &expected)).?;
    var destruction = Destruction{ .epoch = old_epoch };
    hooks.active = .{ .context = &destruction, .callback = Destruction.callback };
    defer hooks.active = null;

    // The file changes while the old metadata is borrowed. Reset occurs from
    // the first filter callback, so the remaining indices must retain the
    // old snapshot rather than consulting the next global generation.
    try fixture.write(&.{.{ .family = "New Catalog", .postscript_name = "New-Regular", .weight = 400 }});
    var filter = ResetFilter{ .base = .{ .mode = .regular } };
    const selected = (try old.findCatalogFaceFiltered(a, query, &filter)).?;
    try std.testing.expect(selected == before);
    try expectTrace(&expected, &filter.base);
    try std.testing.expectEqualStrings("Old-Regular", selected.postscript_name);
    try std.testing.expectEqualStrings("Old Catalog", selected.family);
    try std.testing.expect(index.generation() != old_epoch);
    try std.testing.expectEqual(@as(usize, 0), destruction.calls);

    var newer = index.acquireRead(io, options);
    defer newer.deinit();
    try std.testing.expect(newer.available());
    try std.testing.expectEqual(index.generation(), newer.epoch);
    try std.testing.expect(newer.epoch != old_epoch);
    const next = (try expectReference(newer, query, .all, null)).?;
    try std.testing.expectEqualStrings("New-Regular", next.postscript_name);
    try std.testing.expectEqualStrings("New Catalog", next.family);
    try std.testing.expect((try expectReference(old, query, .regular, null)).? == selected);
    try std.testing.expectEqual(@as(usize, 0), destruction.calls);
    old.deinit();
    released = true;
    try std.testing.expectEqual(@as(usize, 1), destruction.calls);
    try std.testing.expectEqualStrings("New-Regular", next.postscript_name);
}

fn prepareWithAllocationFailures(injected_allocator: std.mem.Allocator, fixture_root: []const u8) !void {
    index.reset(io);
    hooks.persistent_allocator = injected_allocator;
    hooks.snapshot_allocator = injected_allocator;
    defer {
        // The lease deinit below runs first. Drop the publisher reference while
        // the injected allocators are still installed, then remove the hooks.
        index.reset(io);
        hooks.persistent_allocator = null;
        hooks.snapshot_allocator = null;
    }
    const roots = [_][]const u8{fixture_root};
    var lease = index.acquireRead(io, .{ .roots = &roots, .enable_cache = false });
    defer lease.deinit();
    if (!lease.available()) return error.OutOfMemory;
    const snapshot = lease.snapshot.?;
    try std.testing.expectEqual(@as(usize, 64), snapshot.payload.faces.len);
    try std.testing.expectEqual(@as(usize, 48), snapshot.payload.visible_catalog_indices.len);
    for (snapshot.payload.visible_catalog_indices, 16..) |face_index, expected_index| {
        try std.testing.expectEqual(@as(u32, @intCast(expected_index)), face_index);
    }
    const selected = (try expectReference(lease, .{ .family = "", .weight = 700 }, .regular, null)).?;
    try std.testing.expectEqualStrings("V47", selected.postscript_name);
    try std.testing.expectEqualStrings("Catalog Visible", selected.family);
    try std.testing.expectEqual(@as(u32, 1), selected.face_index);
    try std.testing.expectEqual(@as(u16, 47), selected.named_instance);
}

test "coverage matching catalog full preparation and publication OOM releases ownership and retries" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    index.reset(io);
    defer index.reset(io);
    try fixture.writeCohorts(16, 48);
    // Exercise physical backing allocations for the complete real catalog
    // arena and snapshot. This does not target a particular arena suballocation;
    // the private index preparation test covers the logical visible-list OOM.
    try std.testing.checkAllAllocationFailures(a, prepareWithAllocationFailures, .{@as([]const u8, fixture.root)});
    try std.testing.expect(hooks.persistent_allocator == null);
    try std.testing.expect(hooks.snapshot_allocator == null);
    var roots: [1][]const u8 = undefined;
    var retry = index.acquireRead(io, fixture.options(&roots));
    defer retry.deinit();
    try std.testing.expect(retry.available());
    try std.testing.expectEqual(index.generation(), retry.epoch);
    const selected = (try expectReference(retry, .{ .family = "", .weight = 700 }, .regular, null)).?;
    try std.testing.expectEqualStrings("V47", selected.postscript_name);
    try std.testing.expectEqual(@as(usize, 48), retry.snapshot.?.payload.visible_catalog_indices.len);
}
