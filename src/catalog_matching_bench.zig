//! Production ReadLease.findCatalogFaceFiltered benchmark, baseline-compatible
//! with 9354d03. Build this identical source in two separate checkouts/binaries.
//! Build: zig build-exe src/catalog_matching_bench.zig -O ReleaseFast -femit-bin=/tmp/fontz-catalog-bench
//! Run: /tmp/fontz-catalog-bench --iterations=10000 --json=/tmp/catalog.json
//! Main timing holds one acquired lease and invokes the real catalog query on
//! every iteration, with family="" and no resolution-cache shortcut. Timing
//! includes scalar filter sequence/count and a selected-identity signature
//! lookup. Literal identities, expected order, corpus/source SHA, setup, and
//! optional trace dumps are checked/generated outside the timed interval.
const std = @import("std");
const builtin = @import("builtin");
const index = @import("metadata/index.zig");
const types = @import("types.zig");
const fixture = @import("catalog_matching_fixture.zig");

const seed: u64 = 0xcbf29ce484222325;
const prime: u64 = 0x100000001b3;
const Mode = enum { preferred_accept, preferred_reject };
const SelectionMode = enum { all, preferred_accept, preferred_reject };
const OpticalMode = enum { all, opsz20, none };
const specs = [_]fixture.Spec{
    .{ .name = "n64", .faces = 64 },
    .{ .name = "n512", .faces = 512 },
    .{ .name = "n513", .faces = 513 },
    .{ .name = "n4096", .faces = 4096 },
    .{ .name = "mixed513_385", .faces = 513, .mixed_hidden = true },
    .{ .name = "named_ttc", .faces = 4, .named_ttc = true },
};

const Options = struct {
    iterations: usize = 10_000,
    warmup: usize = 32,
    case: []const u8 = "all",
    mode: SelectionMode = .all,
    optical: OpticalMode = .all,
    include_named_ttc: bool = false,
    profile: bool = false,
    json_path: ?[]const u8 = null,
    dump_path: ?[]const u8 = null,
    expect_checksum: ?u64 = null,
};

const Identity = struct {
    path: []const u8,
    face_index: u32,
    named_instance: u16,
    family: []const u8,
    subfamily: []const u8,
    full_name: []const u8,
    postscript_name: []const u8,
    weight: u16,
    stretch: u16,
    width_class: u16,
    italic: bool,
    style: types.Style,
    monospaced: bool,
    opsz_min: ?f32,
    opsz_default: ?f32,
    opsz_max: ?f32,

    fn fromFace(allocator: std.mem.Allocator, face: *const index.Face) !Identity {
        return .{
            .path = try allocator.dupe(u8, face.path),
            .face_index = face.face_index,
            .named_instance = face.named_instance,
            .family = try allocator.dupe(u8, face.family),
            .subfamily = try allocator.dupe(u8, face.subfamily),
            .full_name = try allocator.dupe(u8, face.full_name),
            .postscript_name = try allocator.dupe(u8, face.postscript_name),
            .weight = face.weight,
            .stretch = face.stretch,
            .width_class = face.width_class,
            .italic = face.italic,
            .style = face.style,
            .monospaced = face.monospaced,
            .opsz_min = face.opsz_min,
            .opsz_default = face.opsz_default,
            .opsz_max = face.opsz_max,
        };
    }

    fn signature(self: Identity) u64 {
        // Canonical field order and explicit boundaries; never hash a struct's
        // padding, pointer values, or host-endian native representation.
        var result = seed;
        inline for (.{ "path", "family", "subfamily", "full_name", "postscript_name" }) |field| {
            const value = @field(self, field);
            mix(&result, @intCast(value.len));
            for (value) |byte| mix(&result, byte);
        }
        mix(&result, self.face_index);
        mix(&result, self.named_instance);
        mix(&result, self.weight);
        mix(&result, self.stretch);
        mix(&result, self.width_class);
        mix(&result, @intFromBool(self.italic));
        mix(&result, @intFromEnum(self.style));
        mix(&result, @intFromBool(self.monospaced));
        inline for (.{ "opsz_min", "opsz_default", "opsz_max" }) |field| {
            const value = @field(self, field);
            mix(&result, @intFromBool(value != null));
            if (value) |number| mix(&result, @as(u32, @bitCast(number)));
        }
        return result;
    }
};

const Allocations = struct {
    alloc_calls: usize = 0,
    resize_calls: usize = 0,
    remap_calls: usize = 0,
    free_calls: usize = 0,
    successful_allocations: usize = 0,
    allocated_bytes: usize = 0,
    freed_bytes: usize = 0,
    live_bytes: usize = 0,
    peak_live_bytes: usize = 0,
};

/// Instrument only the API's caller-provided scratch allocator. The catalog
/// build owns a separate page-backed arena and is reported independently.
const CountingAllocator = struct {
    backing: std.mem.Allocator,
    stats: Allocations = .{},

    fn allocator(self: *CountingAllocator) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn state(context: *anyopaque) *CountingAllocator {
        return @ptrCast(@alignCast(context));
    }

    fn grow(self: *CountingAllocator, old_len: usize, new_len: usize) void {
        if (new_len >= old_len) {
            self.stats.allocated_bytes += new_len - old_len;
            self.stats.live_bytes += new_len - old_len;
        } else {
            self.stats.freed_bytes += old_len - new_len;
            self.stats.live_bytes -= old_len - new_len;
        }
        self.stats.peak_live_bytes = @max(self.stats.peak_live_bytes, self.stats.live_bytes);
    }

    fn alloc(context: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self = state(context);
        self.stats.alloc_calls += 1;
        const memory = self.backing.rawAlloc(len, alignment, ra) orelse return null;
        self.stats.successful_allocations += 1;
        self.grow(0, len);
        return memory;
    }

    fn resize(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) bool {
        const self = state(context);
        self.stats.resize_calls += 1;
        if (!self.backing.rawResize(memory, alignment, new_len, ra)) return false;
        self.grow(memory.len, new_len);
        return true;
    }

    fn remap(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) ?[*]u8 {
        const self = state(context);
        self.stats.remap_calls += 1;
        const result = self.backing.rawRemap(memory, alignment, new_len, ra) orelse return null;
        self.grow(memory.len, new_len);
        return result;
    }

    fn free(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const self = state(context);
        self.stats.free_calls += 1;
        self.grow(memory.len, 0);
        self.backing.rawFree(memory, alignment, ra);
    }
};

const TraceCall = struct { slot: usize, accepted: bool };
const Filter = struct {
    faces: []const index.Face,
    accepted_slot: usize,
    count: usize = 0,
    sequence_checksum: u64 = seed,
    // The buffer is present only during the untimed literal trace audit.
    trace: ?[]TraceCall = null,

    pub fn accept(self: *Filter, face: *const index.Face) !bool {
        const slot = faceSlot(self.faces, face);
        if (slot >= self.faces.len) return error.FaceOutsideLeasedSnapshot;
        const accepted = slot == self.accepted_slot;
        traceMix(&self.sequence_checksum, slot, accepted);
        if (self.trace) |buffer| {
            if (self.count >= buffer.len) return error.TooManyFilterCalls;
            buffer[self.count] = .{ .slot = slot, .accepted = accepted };
        }
        self.count += 1;
        return accepted;
    }
};

const QueryResult = struct { selected_slot: usize, count: usize, sequence_checksum: u64, contribution: u64 };
const QueryContext = struct {
    lease: index.ReadLease,
    allocator: std.mem.Allocator,
    query: types.Query,
    signatures: []const u64,
    filter: Filter,
};

/// The noinline boundary and memory compiler barrier prevent the compiler from
/// replacing repeated immutable-catalog queries with one precomputed result.
noinline fn runQuery(context: *QueryContext) !QueryResult {
    std.mem.doNotOptimizeAway(context);
    context.filter.count = 0;
    context.filter.sequence_checksum = seed;
    const selected = try context.lease.findCatalogFaceFiltered(context.allocator, context.query, &context.filter) orelse return error.NoCatalogFace;
    const slot = faceSlot(context.filter.faces, selected);
    if (slot >= context.signatures.len) return error.FaceOutsideLeasedSnapshot;
    var contribution = context.signatures[slot];
    mix(&contribution, context.filter.sequence_checksum);
    mix(&contribution, @intCast(context.filter.count));
    std.mem.doNotOptimizeAway(contribution);
    return .{ .selected_slot = slot, .count = context.filter.count, .sequence_checksum = context.filter.sequence_checksum, .contribution = contribution };
}

const SnapshotInfo = struct {
    faces: usize,
    visible_faces: usize,
    arena_capacity_bytes: usize,
    snapshot_struct_bytes: usize,
    payload_struct_bytes: usize,
    faces_requested_bytes: usize,
    derived_visible_indices_requested_bytes: usize,
    stored_visible_indices_requested_bytes: ?usize,
    from_metadata_cache: bool,
};

const Row = struct {
    case: []const u8,
    mode: Mode,
    query: types.Query,
    iterations: usize,
    warmup_iterations: usize,
    corpus_root: []const u8,
    corpus_sha256: []const u8,
    corpus_bytes: usize,
    corpus_files: usize,
    corpus_files_created: usize,
    setup_ns: u64,
    cold_prepare_ns: u64,
    snapshot: SnapshotInfo,
    warm_ns: u64,
    ns_per_query: f64,
    warm_query_scratch: Allocations,
    selected: Identity,
    selected_identity_checksum: u64,
    filter_calls_per_query: usize,
    filter_sequence_checksum: u64,
    expected_filter_calls_per_query: usize,
    expected_filter_sequence_checksum: u64,
    checksum: u64,
    expected_checksum: u64,
    exact_identity_and_sequence_passed: bool,
};

const DumpRow = struct { case: []const u8, mode: Mode, opsz: ?f32, calls: []const TraceCall, identities: []const Identity };
const Report = struct {
    schema: []const u8 = "fontz.catalog_matching.v1",
    baseline_revision: []const u8 = "9354d03",
    optimize: std.builtin.OptimizeMode = builtin.mode,
    input_sha256: []const u8,
    benchmark_source_sha256: []const u8,
    fixture_source_sha256: []const u8,
    production_index_source_sha256: []const u8,
    production_matching_source_sha256: []const u8,
    corpus_is_real_sfnt: bool = true,
    timed_contract: []const u8 = "one lease outside timer; noinline lease.findCatalogFaceFiltered with empty family every iteration; scalar filter order/count and precomputed full selected identity consume; memory compiler barrier",
    allocation_contract: []const u8 = "warm caller API allocator scratch including eligibility; cold page-backed arena capacity separate; >512 visible reject fallback may allocate",
    checksum_contract: []const u8 = "FNV-style canonical full selected path/face_index/named_instance/all attrs; scalar slot+accept ordered filter trace/count; wrapping per-query checksum; exact literal identities/order audited outside timer",
    cold_build_allocator_counts_available: bool = false,
    rows: []const Row,
    checksum: u64,
    passed: bool,
};

pub fn main(init: std.process.Init) !void {
    const options = try parseOptions(init);
    var arena = std.heap.ArenaAllocator.init(init.gpa);
    defer arena.deinit();
    const allocator = arena.allocator();
    var rows: std.ArrayList(Row) = .empty;
    var dumps: std.ArrayList(DumpRow) = .empty;
    var input_hash = std.crypto.hash.sha2.Sha256.init(.{});
    input_hash.update("fontz-catalog-matching-input-v1\x00");
    const iterations_string = try std.fmt.allocPrint(allocator, "iterations={d};warmup={d};", .{ options.iterations, options.warmup });
    input_hash.update(iterations_string);
    for (specs) |spec| {
        if (!std.mem.eql(u8, options.case, "all") and !std.mem.eql(u8, options.case, spec.name)) continue;
        if (spec.named_ttc and !options.include_named_ttc and !std.mem.eql(u8, options.case, "named_ttc")) continue;
        if (spec.named_ttc and options.mode == .preferred_reject) continue;
        try runCase(init, allocator, options, spec, &rows, &dumps, &input_hash);
    }
    if (rows.items.len == 0) return error.NoBenchmarkCasesSelected;
    var digest: [32]u8 = undefined;
    input_hash.final(&digest);
    var checksum_value = seed;
    for (rows.items) |row| mix(&checksum_value, row.checksum);
    const passed = if (options.expect_checksum) |expected| checksum_value == expected else true;
    const report = Report{
        .input_sha256 = try hexCopy(allocator, digest),
        .benchmark_source_sha256 = try sourceSha(allocator, @embedFile("catalog_matching_bench.zig")),
        .fixture_source_sha256 = try sourceSha(allocator, @embedFile("catalog_matching_fixture.zig")),
        .production_index_source_sha256 = try sourceSha(allocator, @embedFile("metadata/index.zig")),
        .production_matching_source_sha256 = try sourceSha(allocator, @embedFile("metadata/matching.zig")),
        .rows = rows.items,
        .checksum = checksum_value,
        .passed = passed,
    };
    const json = try std.json.Stringify.valueAlloc(allocator, report, .{ .whitespace = .indent_2 });
    var output_buffer: [4096]u8 = undefined;
    var output = std.Io.File.Writer.init(.stdout(), init.io, &output_buffer);
    try output.interface.writeAll(json);
    try output.interface.writeByte('\n');
    try output.interface.flush();
    if (options.json_path) |path| try writeJson(init.io, path, json);
    if (options.dump_path) |path| {
        const dump_json = try std.json.Stringify.valueAlloc(allocator, dumps.items, .{ .whitespace = .indent_2 });
        try writeJson(init.io, path, dump_json);
    }
    if (!passed) return error.CatalogBenchmarkChecksumMismatch;
}

fn runCase(init: std.process.Init, allocator: std.mem.Allocator, options: Options, spec: fixture.Spec, rows: *std.ArrayList(Row), dumps: *std.ArrayList(DumpRow), input_hash: *std.crypto.hash.sha2.Sha256) !void {
    const setup_start = std.Io.Clock.awake.now(init.io);
    const corpus = try fixture.prepare(allocator, init.io, spec);
    const setup_ns = elapsed(init.io, setup_start);
    const roots = [_][]const u8{corpus.root};
    const index_options = index.Options{ .roots = &roots, .max_files = spec.fileCount(), .max_faces = spec.faces, .enable_cache = false };
    index.reset(init.io);
    defer index.reset(init.io);
    const cold_start = std.Io.Clock.awake.now(init.io);
    var lease = index.acquireRead(init.io, index_options);
    const cold_ns = elapsed(init.io, cold_start);
    defer lease.deinit();
    const snapshot = lease.snapshot orelse return error.CatalogBuildFailed;
    const faces = snapshot.payload.faces;
    if (faces.len != spec.faces) return error.WrongCatalogFaceCount;
    const identities = try allocator.alloc(Identity, faces.len);
    const signatures = try allocator.alloc(u64, faces.len);
    for (faces, 0..) |*face, slot| {
        try validateIdentity(allocator, corpus.root, spec, slot, face);
        identities[slot] = try Identity.fromFace(allocator, face);
        signatures[slot] = identities[slot].signature();
    }
    const stored_indices_bytes: ?usize = if (@hasField(@TypeOf(snapshot.payload), "visible_catalog_indices")) snapshot.payload.visible_catalog_indices.len * @sizeOf(u32) else null;
    if (stored_indices_bytes) |bytes| if (bytes != spec.visibleCount() * @sizeOf(u32)) return error.WrongStoredVisibleIndexCount;
    const snapshot_info = SnapshotInfo{
        .faces = faces.len,
        .visible_faces = spec.visibleCount(),
        .arena_capacity_bytes = snapshot.payload.arena.queryCapacity(),
        .snapshot_struct_bytes = @sizeOf(@TypeOf(snapshot.*)),
        .payload_struct_bytes = @sizeOf(@TypeOf(snapshot.payload)),
        .faces_requested_bytes = faces.len * @sizeOf(index.Face),
        .derived_visible_indices_requested_bytes = spec.visibleCount() * @sizeOf(u32),
        .stored_visible_indices_requested_bytes = stored_indices_bytes,
        .from_metadata_cache = snapshot.from_cache,
    };
    if (snapshot.from_cache or index.lastBuildUsedCache()) return error.UnexpectedMetadataCacheHit;
    for ([_]Mode{ .preferred_accept, .preferred_reject }) |mode| {
        if (options.mode != .all and !std.mem.eql(u8, @tagName(options.mode), @tagName(mode))) continue;
        if (spec.named_ttc and mode == .preferred_reject) continue;
        for ([_]?f32{ 20, null }) |opsz| {
            if (options.optical == .opsz20 and opsz == null) continue;
            if (options.optical == .none and opsz != null) continue;
            const accepted_slot = if (mode == .preferred_accept) spec.preferredSlot() else spec.faces - 1;
            const query = types.Query{ .family = "", .weight = if (spec.named_ttc) 700 else 400, .stretch = 100, .style = .normal, .opsz = opsz };
            var counting = CountingAllocator{ .backing = init.gpa };
            var context = QueryContext{ .lease = lease, .allocator = counting.allocator(), .query = query, .signatures = signatures, .filter = .{ .faces = faces, .accepted_slot = accepted_slot } };
            const trace = try allocator.alloc(TraceCall, spec.visibleCount());
            context.filter.trace = trace;
            const audit = try runQuery(&context);
            const expected_count = if (mode == .preferred_accept) 1 else spec.visibleCount();
            var expected_sequence = seed;
            var position: usize = 0;
            try checkCall(trace[0], spec.preferredSlot(), mode == .preferred_accept);
            traceMix(&expected_sequence, spec.preferredSlot(), mode == .preferred_accept);
            position += 1;
            if (mode == .preferred_reject) {
                for (0..spec.faces) |slot| {
                    if (spec.hidden(slot) or slot == spec.preferredSlot()) continue;
                    try checkCall(trace[position], slot, slot == accepted_slot);
                    traceMix(&expected_sequence, slot, slot == accepted_slot);
                    position += 1;
                }
            }
            if (position != expected_count or audit.count != expected_count or audit.sequence_checksum != expected_sequence or audit.selected_slot != accepted_slot) return error.WrongCatalogResultOrFilterSequence;
            if (options.dump_path != null) try dumps.append(allocator, .{ .case = spec.name, .mode = mode, .opsz = opsz, .calls = trace[0..audit.count], .identities = identities });
            context.filter.trace = null;
            for (0..options.warmup) |_| {
                const result = try runQuery(&context);
                if (result.contribution != audit.contribution) return error.WrongWarmupResult;
            }
            if (counting.stats.live_bytes != 0) return error.QueryScratchLeak;
            counting.stats = .{};
            var actual_checksum = seed;
            if (options.profile) try profileMarker(init.io, spec.name, mode, opsz);
            const warm_start = std.Io.Clock.awake.now(init.io);
            for (0..options.iterations) |_| {
                const result = try runQuery(&context);
                mix(&actual_checksum, result.contribution);
            }
            const warm_ns = elapsed(init.io, warm_start);
            var expected_contribution = signatures[accepted_slot];
            mix(&expected_contribution, expected_sequence);
            mix(&expected_contribution, @intCast(expected_count));
            var expected_checksum = seed;
            for (0..options.iterations) |_| mix(&expected_checksum, expected_contribution);
            if (actual_checksum != expected_checksum or counting.stats.live_bytes != 0) return error.WrongTimedResultOrScratchLeak;
            input_hash.update(spec.name);
            input_hash.update("\x00");
            input_hash.update(&corpus.sha256);
            input_hash.update(@tagName(mode));
            input_hash.update(if (opsz == null) "null" else "20");
            try rows.append(allocator, .{
                .case = spec.name,
                .mode = mode,
                .query = query,
                .iterations = options.iterations,
                .warmup_iterations = options.warmup,
                .corpus_root = corpus.root,
                .corpus_sha256 = try allocator.dupe(u8, &corpus.sha256),
                .corpus_bytes = corpus.bytes,
                .corpus_files = spec.fileCount(),
                .corpus_files_created = corpus.files_created,
                .setup_ns = setup_ns,
                .cold_prepare_ns = cold_ns,
                .snapshot = snapshot_info,
                .warm_ns = warm_ns,
                .ns_per_query = @as(f64, @floatFromInt(warm_ns)) / @as(f64, @floatFromInt(options.iterations)),
                .warm_query_scratch = counting.stats,
                .selected = identities[accepted_slot],
                .selected_identity_checksum = signatures[accepted_slot],
                .filter_calls_per_query = audit.count,
                .filter_sequence_checksum = audit.sequence_checksum,
                .expected_filter_calls_per_query = expected_count,
                .expected_filter_sequence_checksum = expected_sequence,
                .checksum = actual_checksum,
                .expected_checksum = expected_checksum,
                .exact_identity_and_sequence_passed = true,
            });
        }
    }
}

fn validateIdentity(allocator: std.mem.Allocator, root: []const u8, spec: fixture.Spec, slot: usize, face: *const index.Face) !void {
    var relative_buffer: [32]u8 = undefined;
    const relative = try fixture.relativePath(&relative_buffer, spec, slot);
    const path = try std.fs.path.join(allocator, &.{ root, relative });
    const options = fixture.fontOptions(spec, if (spec.named_ttc) slot / 2 else slot);
    const named = spec.named_ttc and slot % 2 == 1;
    const expected_subfamily = if (named) options.instances[0].subfamily else options.subfamily;
    const expected_postscript = if (named) options.instances[0].postscript_name else options.postscript_name;
    const expected_weight: u16 = if (named) @intFromFloat(options.instances[0].weight) else options.weight;
    if (!std.mem.eql(u8, face.path, path) or face.face_index != (if (spec.named_ttc) slot / 2 else 0) or face.named_instance != @intFromBool(named) or
        !std.mem.eql(u8, face.family, options.family) or !std.mem.eql(u8, face.subfamily, expected_subfamily) or
        !std.mem.eql(u8, face.full_name, options.full_name.?) or !std.mem.eql(u8, face.postscript_name, expected_postscript) or
        face.weight != expected_weight or face.stretch != 100 or face.width_class != 5 or face.italic or face.style != .normal or face.monospaced or
        face.opsz_min != options.opsz.?.min or face.opsz_default != options.opsz.?.default or face.opsz_max != options.opsz.?.max) return error.WrongLiteralCatalogIdentity;
    if (face.families.len != 1 or !std.mem.eql(u8, face.families[0].name, options.family)) return error.WrongLocalizedCatalogIdentity;
}

fn faceSlot(faces: []const index.Face, face: *const index.Face) usize {
    const pointer = @intFromPtr(face);
    const base = @intFromPtr(faces.ptr);
    if (pointer < base or (pointer - base) % @sizeOf(index.Face) != 0) return std.math.maxInt(usize);
    return (pointer - base) / @sizeOf(index.Face);
}

fn checkCall(call: TraceCall, slot: usize, accepted: bool) !void {
    if (call.slot != slot or call.accepted != accepted) return error.WrongLiteralFilterOrder;
}

fn traceMix(value: *u64, slot: usize, accepted: bool) void {
    mix(value, @intCast(slot));
    mix(value, @intFromBool(accepted));
}

fn mix(value: *u64, number: u64) void {
    value.* = (value.* ^ number) *% prime;
}
fn elapsed(io: std.Io, start: std.Io.Timestamp) u64 {
    return @intCast(start.durationTo(std.Io.Clock.awake.now(io)).toNanoseconds());
}

fn sourceSha(allocator: std.mem.Allocator, source: []const u8) ![]const u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(source, &digest, .{});
    return hexCopy(allocator, digest);
}

fn hexCopy(allocator: std.mem.Allocator, digest: [32]u8) ![]const u8 {
    const hex = std.fmt.bytesToHex(digest, .lower);
    return allocator.dupe(u8, &hex);
}

fn writeJson(io: std.Io, path: []const u8, json: []const u8) !void {
    if (std.mem.lastIndexOfScalar(u8, path, '/')) |slash| if (slash > 0) try std.Io.Dir.cwd().createDirPath(io, path[0..slash]);
    var file = try std.Io.Dir.cwd().createFile(io, path, .{ .truncate = true });
    defer file.close(io);
    try file.writeStreamingAll(io, json);
    try file.writeStreamingAll(io, "\n");
}

fn profileMarker(io: std.Io, case: []const u8, mode: Mode, opsz: ?f32) !void {
    var buffer: [256]u8 = undefined;
    var output = std.Io.File.Writer.init(.stderr(), io, &buffer);
    try output.interface.print("catalog_query_phase case={s} mode={s} opsz={s}\n", .{ case, @tagName(mode), if (opsz == null) "null" else "20" });
    try output.interface.flush();
}

fn parseOptions(init: std.process.Init) !Options {
    var iterator = try std.process.Args.Iterator.initAllocator(init.minimal.args, init.gpa);
    defer iterator.deinit();
    _ = iterator.next();
    var options = Options{};
    while (iterator.next()) |arg| {
        if (std.mem.startsWith(u8, arg, "--iterations=")) options.iterations = try std.fmt.parseInt(usize, arg[13..], 10) else if (std.mem.startsWith(u8, arg, "--warmup=")) options.warmup = try std.fmt.parseInt(usize, arg[9..], 10) else if (std.mem.startsWith(u8, arg, "--case=")) options.case = arg[7..] else if (std.mem.startsWith(u8, arg, "--mode=")) options.mode = std.meta.stringToEnum(SelectionMode, arg[7..]) orelse return error.InvalidArguments else if (std.mem.startsWith(u8, arg, "--opsz=")) {
            const value = arg[7..];
            options.optical = if (std.mem.eql(u8, value, "all")) .all else if (std.mem.eql(u8, value, "20")) .opsz20 else if (std.mem.eql(u8, value, "null")) .none else return error.InvalidArguments;
        } else if (std.mem.eql(u8, arg, "--include-named-ttc")) options.include_named_ttc = true else if (std.mem.eql(u8, arg, "--profile")) options.profile = true else if (std.mem.startsWith(u8, arg, "--json=")) options.json_path = arg[7..] else if (std.mem.startsWith(u8, arg, "--dump=")) options.dump_path = arg[7..] else if (std.mem.startsWith(u8, arg, "--expect-checksum=")) options.expect_checksum = try std.fmt.parseInt(u64, arg[18..], 10) else return error.InvalidArguments;
    }
    if (options.iterations == 0) return error.InvalidArguments;
    var valid_case = std.mem.eql(u8, options.case, "all");
    for (specs) |spec| valid_case = valid_case or std.mem.eql(u8, options.case, spec.name);
    if (!valid_case) return error.InvalidArguments;
    return options;
}
