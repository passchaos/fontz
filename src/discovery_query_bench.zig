//! Public Discovery.resolveQueryWithCoverage + Resolution.deinit benchmark.
//! Build the identical source on f03a06c and the candidate in ReleaseFast.
//! Build: zig build-exe src/discovery_query_bench.zig -O ReleaseFast -femit-bin=/tmp/fontz-discovery-query-bench
//! Run: /tmp/fontz-discovery-query-bench --case=grapheme --capacity=32 --mode=hit-last --iterations=100000 --warmup=64 --json=/tmp/fontz-query.json
//! No arguments runs 14 short rows: single/grapheme, first/last at population
//! 1, and first/last/mixed/turnover at population 32, plus two family-only
//! reverse controls (population 1/32). The production query cache limit
//! remains 32; --capacity selects the resident query population.
//! Turnover cycles 33 covered descriptors against that actual 32-entry cache.
//! The sole font is immutable, SHA-addressed, and copied once from a real
//! HarfRust benchmark corpus. Setup, font parsing, coverage/identity proofs,
//! cache population, expected checksums, and SHA computation are not timed.
//! Every timed iteration uses the public wrapper and normal allocator, enters
//! the production owner mutex/cache, observes scalar candidate metadata, and
//! releases the returned shared resolution. No fabricated entries or index.
const std = @import("std");
const builtin = @import("builtin");
const fontz = @import("root.zig");
const pure = @import("pure_discovery.zig");
const cmap = @import("metadata/cmap.zig");

const font_source = "/Users/bytedance/Work/harfrust/harfrust/benches/fonts/NotoSansDevanagari-Regular.ttf";
const font_name = "NotoSansDevanagari-Regular.ttf";
const font_sha = "11fa517464dbd568e855e449650a9004d1072c4a54ac1845aaafc462c0652b64";
const corpus_root = "/tmp/fontz-discovery-query-" ++ font_sha;
const corpus_path = corpus_root ++ "/" ++ font_name;
const query_limit = 32;
const descriptor_count = query_limit + 1;
const vowel_sign_i: u21 = 0x093f;
const query = fontz.Query{ .family = "", .language = "hi", .opsz = 16, .max_candidates = 1 };
const family_only_probes = [_]fontz.CoverageProbe{.{ .codepoint = 0x0915 }};
const family_only_strings = blk: {
    @setEvalBranchQuota(100_000);
    var strings: [descriptor_count][]const u8 = undefined;
    for (&strings, 0..) |*string, i| string.* = std.fmt.comptimePrint("\"Noto Sans Devanagari\", \"CacheAlias{d:0>3}\"", .{i});
    break :blk strings;
};
const checksum_seed: u64 = 0xcbf29ce484222325;
const checksum_prime: u64 = 0x100000001b3;

const Case = enum { single, grapheme, @"family-only" };
const Mode = enum { @"hit-first", @"hit-last", mixed, turnover };
const Options = struct {
    iterations: usize = 10_000,
    warmup: usize = 64,
    case: ?Case = null,
    capacity: ?usize = null,
    mode: ?Mode = null,
    probes: ?usize = null,
    json_path: ?[]const u8 = null,
};
const Config = struct { case: Case, capacity: usize, mode: Mode };
const Corpus = struct { bytes: usize, copied: bool };

const Allocations = struct {
    alloc_calls: usize = 0,
    resize_calls: usize = 0,
    remap_calls: usize = 0,
    free_calls: usize = 0,
    successful_allocations: usize = 0,
    successful_resizes: usize = 0,
    successful_remaps: usize = 0,
    allocated_bytes: usize = 0,
    freed_bytes: usize = 0,
    live_bytes: usize = 0,
    peak_live_bytes: usize = 0,
};

/// Forwards every operation to the normal process allocator without failure
/// injection. Counts Discovery, query-key, coverage, and Resolution ownership.
/// The process-wide metadata index owns its separate page-backed arena.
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
        self.stats.successful_resizes += 1;
        self.grow(memory.len, new_len);
        return true;
    }
    fn remap(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) ?[*]u8 {
        const self = state(context);
        self.stats.remap_calls += 1;
        const memory_out = self.backing.rawRemap(memory, alignment, new_len, ra) orelse return null;
        self.stats.successful_remaps += 1;
        self.grow(memory.len, new_len);
        return memory_out;
    }
    fn free(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const self = state(context);
        self.stats.free_calls += 1;
        self.grow(memory.len, 0);
        self.backing.rawFree(memory, alignment, ra);
    }
};

const AllocationDelta = struct {
    alloc_calls: usize,
    resize_calls: usize,
    remap_calls: usize,
    free_calls: usize,
    successful_allocations: usize,
    successful_resizes: usize,
    successful_remaps: usize,
    allocated_bytes: usize,
    freed_bytes: usize,
    live_bytes_change: i64,
    peak_additional_live_bytes: usize,

    fn between(before: Allocations, after: Allocations) AllocationDelta {
        return .{
            .alloc_calls = after.alloc_calls - before.alloc_calls,
            .resize_calls = after.resize_calls - before.resize_calls,
            .remap_calls = after.remap_calls - before.remap_calls,
            .free_calls = after.free_calls - before.free_calls,
            .successful_allocations = after.successful_allocations - before.successful_allocations,
            .successful_resizes = after.successful_resizes - before.successful_resizes,
            .successful_remaps = after.successful_remaps - before.successful_remaps,
            .allocated_bytes = after.allocated_bytes - before.allocated_bytes,
            .freed_bytes = after.freed_bytes - before.freed_bytes,
            .live_bytes_change = signedDifference(after.live_bytes, before.live_bytes),
            .peak_additional_live_bytes = after.peak_live_bytes - before.live_bytes,
        };
    }
    fn empty(self: AllocationDelta) bool {
        return self.alloc_calls == 0 and self.resize_calls == 0 and self.remap_calls == 0 and self.free_calls == 0 and
            self.allocated_bytes == 0 and self.freed_bytes == 0 and self.live_bytes_change == 0;
    }
};

const StatsDelta = struct {
    generation: u64,
    cache_hits: u64,
    cache_misses: u64,
    cache_entries: i64,
    coverage_cache_hits: u64,
    coverage_cache_misses: u64,
    coverage_cache_entries: i64,
    coverage_cache_bytes: i64,
    coverage_file_opens: u64,
    coverage_read_calls: u64,
    coverage_bytes_read: u64,

    fn between(before: fontz.DiscoveryStats, after: fontz.DiscoveryStats) StatsDelta {
        return .{
            .generation = after.generation - before.generation,
            .cache_hits = after.cache_hits - before.cache_hits,
            .cache_misses = after.cache_misses - before.cache_misses,
            .cache_entries = signedDifference(after.cache_entries, before.cache_entries),
            .coverage_cache_hits = after.coverage_cache_hits - before.coverage_cache_hits,
            .coverage_cache_misses = after.coverage_cache_misses - before.coverage_cache_misses,
            .coverage_cache_entries = signedDifference(after.coverage_cache_entries, before.coverage_cache_entries),
            .coverage_cache_bytes = signedDifference(after.coverage_cache_bytes, before.coverage_cache_bytes),
            .coverage_file_opens = after.coverage_file_opens - before.coverage_file_opens,
            .coverage_read_calls = after.coverage_read_calls - before.coverage_read_calls,
            .coverage_bytes_read = after.coverage_bytes_read - before.coverage_bytes_read,
        };
    }
    fn noIo(self: StatsDelta) bool {
        return self.coverage_file_opens == 0 and self.coverage_read_calls == 0 and self.coverage_bytes_read == 0;
    }
};

const Identity = struct {
    path: []const u8,
    face_index: u32,
    named_instance: u16,
    family: []const u8,
    postscript_name: []const u8,
    weight: u16,
    stretch: u16,
    style: fontz.Style,
    monospaced: bool,
    provider: fontz.Provider = .metadata_index,
    provider_index: u32 = 0,

    fn fromFace(allocator: std.mem.Allocator, face: fontz.metadata_index.Face) !Identity {
        const family = try allocator.dupe(u8, face.family);
        errdefer allocator.free(family);
        return .{
            .path = corpus_path,
            .face_index = face.face_index,
            .named_instance = face.named_instance,
            .family = family,
            .postscript_name = try allocator.dupe(u8, face.postscript_name),
            .weight = face.weight,
            .stretch = face.stretch,
            .style = face.style,
            .monospaced = face.monospaced,
        };
    }
    fn deinit(self: Identity, allocator: std.mem.Allocator) void {
        allocator.free(self.family);
        allocator.free(self.postscript_name);
    }
    fn validate(self: Identity, resolution: fontz.Resolution) !void {
        if (resolution.provider != .metadata_index or resolution.candidates.len != 1 or resolution.shared == null)
            return error.WrongResolutionIdentity;
        const candidate = resolution.candidates[0];
        if (!std.mem.eql(u8, candidate.path, self.path) or candidate.face_index != self.face_index or
            candidate.named_instance != self.named_instance or candidate.provider_index != self.provider_index or
            candidate.provider != self.provider or !std.mem.eql(u8, candidate.family orelse "", self.family) or
            !std.mem.eql(u8, candidate.postscript_name orelse "", self.postscript_name) or
            candidate.weight != self.weight or candidate.stretch != self.stretch or candidate.style != self.style or
            candidate.monospaced != self.monospaced) return error.WrongCandidateIdentity;
    }
    fn scalar(self: Identity) u64 {
        return metadataScalar(1, self.provider, self.path.len, self.family.len, self.postscript_name.len, self.face_index, self.named_instance, self.provider_index, self.weight, self.stretch, self.style, self.monospaced, self.provider);
    }
};

const Descriptor = struct {
    probes: [2]fontz.CoverageProbe,
    signature: [2]u64,
    family_only_query: fontz.Query,
    family_only_signature: u64,

    fn slice(self: *const Descriptor, case: Case) []const fontz.CoverageProbe {
        if (case == .@"family-only") return &family_only_probes;
        return self.probes[0..probeCount(case)];
    }
    fn salt(self: Descriptor, case: Case) u64 {
        if (case == .@"family-only") return self.family_only_signature;
        return self.signature[probeCount(case) - 1];
    }
    fn request(self: Descriptor, case: Case) fontz.Query {
        return if (case == .@"family-only") self.family_only_query else query;
    }
};
const Row = struct {
    case: Case,
    capacity: usize,
    production_query_cache_limit: usize = query_limit,
    mode: Mode,
    probe_count: usize,
    distinct_timed_queries: usize,
    iterations: usize,
    warmup: usize,
    warm_ns: u64,
    ns_per_query: f64,
    checksum: u64,
    expected_checksum: u64,
    warmup_checksum: u64,
    expected_warmup_checksum: u64,
    stats_before: fontz.DiscoveryStats,
    stats_after: fontz.DiscoveryStats,
    stats_delta: StatsDelta,
    allocator_delta: AllocationDelta,
    post_timing_identity_checks: usize,
    shared_retain_release_verified: bool = true,
    allocator_live_bytes_after_deinit: usize,
    quality_passed: bool = true,
};

pub fn main(init: std.process.Init) !void {
    const options = try parseOptions(init);
    defer if (options.json_path) |path| init.gpa.free(path);
    const corpus = try prepareCorpus(init.io, init.gpa);
    // Freeze the exact compiled benchmark and production sources before any
    // timing. Source hashes are deliberately absent from the timed wrapper.
    const bench_sha = sha256(@embedFile("discovery_query_bench.zig"));
    const cache_sha = sha256(@embedFile("query_cache.zig"));
    const root_sha = sha256(@embedFile("root.zig"));
    const pure_sha = sha256(@embedFile("pure_discovery.zig"));
    const types_sha = sha256(@embedFile("types.zig"));
    const descriptors = try collectDescriptors(init.io, init.gpa);
    const identity = try preflight(init.io, init.gpa, &descriptors);
    defer identity.deinit(init.gpa);
    var rows: std.ArrayList(Row) = .empty;
    defer rows.deinit(init.gpa);
    for ([_]Case{ .single, .grapheme, .@"family-only" }) |case| {
        if (options.case) |chosen| if (chosen != case) continue;
        if (options.probes) |chosen| if (chosen != probeCount(case)) continue;
        for ([_]usize{ 1, query_limit }) |capacity| {
            if (options.capacity) |chosen| if (chosen != capacity) continue;
            for ([_]Mode{ .@"hit-first", .@"hit-last", .mixed, .turnover }) |mode| {
                if (options.mode) |chosen| if (chosen != mode) continue;
                if (case == .@"family-only" and options.mode == null and
                    ((capacity == 1 and mode != .@"hit-first") or (capacity == query_limit and mode != .@"hit-last"))) continue;
                // A one-query population has no mixed distribution. The
                // real 32-entry cache cannot turn over with two descriptors.
                if (capacity == 1 and (mode == .turnover or (mode == .mixed and options.mode == null))) continue;
                const row = try runRow(init, options, .{ .case = case, .capacity = capacity, .mode = mode }, &descriptors, identity);
                try rows.append(init.gpa, row);
            }
        }
    }
    if (rows.items.len == 0) return error.NoSelectedRows;
    const json = try std.json.Stringify.valueAlloc(init.gpa, .{
        .schema_version = @as(u32, 1),
        .driver = "fontz.Discovery.resolveQueryWithCoverage + fontz.Resolution.deinit",
        .timer = "std.Io.Clock.awake",
        .duration_unit = "ns",
        .build_mode = @tagName(builtin.mode),
        .baseline_commit = "f03a06c",
        .source_sha256 = .{ .benchmark = bench_sha[0..], .query_cache = cache_sha[0..], .root = root_sha[0..], .pure_discovery = pure_sha[0..], .types = types_sha[0..] },
        .font = .{ .source_path = font_source, .corpus_root = corpus_root, .path = corpus_path, .sha256 = font_sha, .bytes = corpus.bytes, .copied_this_run = corpus.copied, .font_files = @as(usize, 1), .metadata_faces = @as(usize, 1) },
        .query = query,
        .family_only_control = .{ .primary_codepoint = @as(u21, 0x0915), .probe_count = @as(usize, 1), .raw_family_strings = family_only_strings, .other_query_fields = query },
        .identity = identity,
        .consonant_codepoints = consonantCodepoints(&descriptors),
        .query_signatures = querySignatures(&descriptors),
        .query_signature_case_order = .{ "single", "grapheme", "family-only" },
        .grapheme_second_codepoint = vowel_sign_i,
        .production_query_cache_limit = @as(usize, query_limit),
        .capacity_meaning = "resident query population; production cache remains 32",
        .mixed_pattern = "resident query index = ordinal * 17 modulo population",
        .turnover_pattern = "prefill 0..31, then cycle 32,0,1,...,31 continuously across warmup and timing",
        .timing_boundary = "one public query, scalar result observation, and Resolution.deinit per iteration; includes routing, owner mutex, query cache, and miss coverage/catalog work",
        .allocator_scope = "normal process allocator forwarding counts for Discovery and returned Resolution; process-wide metadata arena built before timing",
        .quality = .{ .font_sha_and_bytes_verified = true, .single_real_catalog_verified = true, .every_descriptor_identity_verified_before_timing = true, .all_probes_covered_by_real_cmap = true, .shared_retain_release_and_eviction_verified = true, .ambient_fallback_candidates_admitted = false, .warm_file_io = false },
        .rows = rows.items,
        .passed = true,
    }, .{ .whitespace = .indent_2 });
    defer init.gpa.free(json);
    var output_buffer: [4096]u8 = undefined;
    var output = std.Io.File.Writer.init(.stdout(), init.io, &output_buffer);
    try output.interface.writeAll(json);
    try output.interface.writeByte('\n');
    try output.interface.flush();
    if (options.json_path) |path| {
        if (std.mem.lastIndexOfScalar(u8, path, '/')) |slash| if (slash > 0) try std.Io.Dir.cwd().createDirPath(init.io, path[0..slash]);
        try std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = path, .data = json });
    }
}

fn prepareCorpus(io: std.Io, allocator: std.mem.Allocator) !Corpus {
    const source = try std.Io.Dir.cwd().readFileAlloc(io, font_source, allocator, .limited(16 * 1024 * 1024));
    defer allocator.free(source);
    if (!std.mem.eql(u8, &sha256(source), font_sha)) return error.WrongSourceFontSha256;
    try std.Io.Dir.cwd().createDirPath(io, corpus_root);
    var dir = try std.Io.Dir.openDirAbsolute(io, corpus_root, .{ .iterate = true });
    defer dir.close(io);
    var copied = false;
    const actual = dir.readFileAlloc(io, font_name, allocator, .limited(source.len + 1)) catch |err| switch (err) {
        error.FileNotFound => blk: {
            var file = try dir.createFile(io, font_name, .{ .exclusive = true });
            defer file.close(io);
            try file.writeStreamingAll(io, source);
            try file.setPermissions(io, std.Io.File.Permissions.fromMode(0o444));
            copied = true;
            break :blk try dir.readFileAlloc(io, font_name, allocator, .limited(source.len + 1));
        },
        else => return err,
    };
    defer allocator.free(actual);
    if (!std.mem.eql(u8, source, actual) or !std.mem.eql(u8, &sha256(actual), font_sha)) return error.CorpusBytesChanged;
    var iterator = dir.iterate();
    var entries: usize = 0;
    while (try iterator.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.eql(u8, entry.name, font_name)) return error.UnexpectedCorpusEntry;
        entries += 1;
    }
    if (entries != 1) return error.WrongCorpusFileCount;
    return .{ .bytes = source.len, .copied = copied };
}

fn collectDescriptors(io: std.Io, allocator: std.mem.Allocator) ![descriptor_count]Descriptor {
    const data = try cmap.readCoverageData(io, allocator, corpus_path, 0, true, null);
    const table = data.table orelse return error.MissingRealCmap;
    defer allocator.free(table);
    const num_glyphs = data.num_glyphs orelse return error.MissingRealGlyphCount;
    if (!cmap.tableCoversBounded(table, vowel_sign_i, num_glyphs)) return error.UncoveredGraphemeMark;
    if (!cmap.tableCoversBounded(table, family_only_probes[0].codepoint, num_glyphs)) return error.UncoveredFamilyControlProbe;
    var descriptors: [descriptor_count]Descriptor = undefined;
    var count: usize = 0;
    // U+0915..U+0934 are the 32 primary consonant queries; U+0935
    // supplies the 33rd turnover query. Collect only proved consonants.
    for (0x0915..0x093a) |value| {
        const cp: u21 = @intCast(value);
        if (!cmap.tableCoversBounded(table, cp, num_glyphs)) continue;
        const probes = [2]fontz.CoverageProbe{ .{ .codepoint = cp }, .{ .codepoint = vowel_sign_i } };
        var family_query = query;
        family_query.family = family_only_strings[count];
        descriptors[count] = .{
            .probes = probes,
            .signature = .{ requestSignature(query, probes[0..1]), requestSignature(query, &probes) },
            .family_only_query = family_query,
            .family_only_signature = requestSignature(family_query, &family_only_probes),
        };
        count += 1;
        if (count == descriptors.len) break;
    }
    if (count != descriptors.len) return error.TooFewCoveredConsonants;
    return descriptors;
}

fn newDiscovery(allocator: std.mem.Allocator) !fontz.Discovery {
    const roots = [_][]const u8{corpus_root};
    return .{ .allocator = allocator, .platform = try pure.Discovery.initWithRoots(allocator, &roots) };
}

fn preflight(io: std.Io, allocator: std.mem.Allocator, descriptors: *const [descriptor_count]Descriptor) !Identity {
    var discovery = try newDiscovery(allocator);
    defer discovery.deinit();
    if (!discovery.prewarm()) return error.RealCatalogBuildFailed;
    const identity = blk: {
        var lease = fontz.metadata_index.acquireRead(io, .{ .roots = discovery.platform.roots, .generic_mappings = discovery.platform.generic_mappings });
        defer lease.deinit();
        const snapshot = lease.snapshot orelse return error.MissingRealCatalog;
        if (snapshot.payload.faces.len != 1 or snapshot.from_cache) return error.WrongRealCatalog;
        const face = snapshot.payload.faces[0];
        if (!std.mem.eql(u8, face.path, corpus_path) or face.face_index != 0 or face.named_instance != 0 or
            !std.mem.eql(u8, face.family, "Noto Sans Devanagari") or
            !std.mem.eql(u8, face.postscript_name, "NotoSansDevanagari-Regular")) return error.WrongRealFontIdentity;
        break :blk try Identity.fromFace(allocator, face);
    };
    errdefer identity.deinit(allocator);
    for ([_]Case{ .single, .grapheme, .@"family-only" }) |case| {
        for (descriptors) |*descriptor| {
            var resolution = try discovery.resolveQueryWithCoverage(allocator, descriptor.request(case), descriptor.slice(case));
            defer resolution.deinit();
            try identity.validate(resolution);
        }
    }
    // One cache reference plus one caller reference, then an exact hit adds
    // one. Verify public hits share ownership and releases restore the count.
    var held = try discovery.resolveQueryWithCoverage(allocator, query, descriptors[0].slice(.grapheme));
    defer held.deinit();
    const shared = held.shared orelse return error.UnsharedResolution;
    if (shared.refs.load(.acquire) != 2) return error.WrongInitialReferenceCount;
    var hit = try discovery.resolveQueryWithCoverage(allocator, query, descriptors[0].slice(.grapheme));
    if (hit.shared != shared or shared.refs.load(.acquire) != 3) {
        hit.deinit();
        return error.WrongHitRetain;
    }
    hit.deinit();
    if (shared.refs.load(.acquire) != 2) return error.WrongHitRelease;
    {
        var explicit = held.retain();
        defer explicit.deinit();
        if (shared.refs.load(.acquire) != 3) return error.WrongExplicitRetain;
    }
    if (shared.refs.load(.acquire) != 2) return error.WrongExplicitRelease;
    // Thirty-two distinct public requests evict the held key. Its caller
    // reference must survive the cache release with an exact valid identity.
    for (descriptors[1..]) |*descriptor| {
        var resolution = try discovery.resolveQueryWithCoverage(allocator, query, descriptor.slice(.grapheme));
        defer resolution.deinit();
        try identity.validate(resolution);
    }
    if (shared.refs.load(.acquire) != 1) return error.WrongEvictionRelease;
    try identity.validate(held);
    return identity;
}

fn runRow(init: std.process.Init, options: Options, config: Config, descriptors: *const [descriptor_count]Descriptor, identity: Identity) !Row {
    var counting = CountingAllocator{ .backing = init.gpa };
    const allocator = counting.allocator();
    var discovery = try newDiscovery(allocator);
    var alive = true;
    defer if (alive) discovery.deinit();
    if (!discovery.prewarm()) return error.RealCatalogBuildFailed;
    // Prewarm the real retained cmap for every timed scalar/mark, keeping the
    // query cache empty until its population is filled through the public API.
    for (descriptors) |descriptor| {
        for (descriptor.probes) |probe| if (!try discovery.platform.coversCodepoint(corpus_path, 0, probe.codepoint)) return error.WrongWarmCoverage;
    }
    if (discovery.stats().cache_entries != 0 or discovery.stats().coverage_cache_entries != 1) return error.WrongInitialCacheState;
    for (descriptors[0..config.capacity]) |*descriptor| {
        var resolution = try discovery.resolveQueryWithCoverage(allocator, descriptor.request(config.case), descriptor.slice(config.case));
        defer resolution.deinit();
        try identity.validate(resolution);
    }
    if (discovery.stats().cache_entries != config.capacity) return error.WrongResidentQueryPopulation;
    const expected_scalar = identity.scalar();
    const expected_warmup = expectedChecksum(descriptors, config, 0, options.warmup, expected_scalar);
    const expected = expectedChecksum(descriptors, config, options.warmup, options.iterations, expected_scalar);
    var warmup_checksum = checksum_seed;
    for (0..options.warmup) |ordinal| {
        const descriptor = &descriptors[queryIndex(config, ordinal)];
        const observed = try queryAndRelease(&discovery, allocator, descriptor.request(config.case), descriptor.slice(config.case));
        mixChecksum(&warmup_checksum, observed, descriptor.salt(config.case));
    }
    std.mem.doNotOptimizeAway(warmup_checksum);
    if (warmup_checksum != expected_warmup) return error.WrongWarmupChecksum;
    const before = discovery.stats();
    counting.stats.peak_live_bytes = counting.stats.live_bytes;
    const allocator_before = counting.stats;
    var checksum = checksum_seed;
    const start = std.Io.Clock.awake.now(init.io);
    for (0..options.iterations) |iteration| {
        const descriptor = &descriptors[queryIndex(config, options.warmup + iteration)];
        const observed = try queryAndRelease(&discovery, allocator, descriptor.request(config.case), descriptor.slice(config.case));
        mixChecksum(&checksum, observed, descriptor.salt(config.case));
    }
    const elapsed_ns: u64 = @intCast(start.durationTo(std.Io.Clock.awake.now(init.io)).toNanoseconds());
    std.mem.doNotOptimizeAway(checksum);
    const allocator_after = counting.stats;
    const after = discovery.stats();
    const stats_delta = StatsDelta.between(before, after);
    const allocation_delta = AllocationDelta.between(allocator_before, allocator_after);
    if (checksum != expected) return error.WrongObservedChecksum;
    if (!stats_delta.noIo() or stats_delta.generation != 0 or stats_delta.coverage_cache_misses != 0 or
        stats_delta.coverage_cache_entries != 0 or stats_delta.coverage_cache_bytes != 0 or stats_delta.cache_entries != 0)
        return error.UnexpectedWarmIoOrCacheChange;
    if (config.mode == .turnover) {
        if (stats_delta.cache_misses != options.iterations or stats_delta.cache_hits != 0 or after.cache_entries != query_limit)
            return error.WrongTurnoverStats;
    } else {
        if (stats_delta.cache_hits != options.iterations or stats_delta.cache_misses != 0 or !allocation_delta.empty() or
            stats_delta.coverage_cache_hits != 0) return error.UnexpectedHitWork;
    }
    // Full identities are checked outside timing both before and after. These
    // checks do not enter the reported stats/allocator delta or elapsed time.
    const post_count = if (config.mode == .turnover) descriptor_count else config.capacity;
    for (descriptors[0..post_count]) |*descriptor| {
        var resolution = try discovery.resolveQueryWithCoverage(allocator, descriptor.request(config.case), descriptor.slice(config.case));
        defer resolution.deinit();
        try identity.validate(resolution);
        if (resolution.shared.?.refs.load(.acquire) != 2) return error.WrongPostTimingReferenceCount;
    }
    if (!StatsDelta.between(after, discovery.stats()).noIo()) return error.UnexpectedPostTimingIo;
    discovery.deinit();
    alive = false;
    if (counting.stats.live_bytes != 0) return error.DiscoveryOwnershipLeak;
    return .{
        .case = config.case,
        .capacity = config.capacity,
        .mode = config.mode,
        .probe_count = probeCount(config.case),
        .distinct_timed_queries = if (config.mode == .turnover) @min(descriptor_count, options.iterations) else if (config.mode == .mixed) @min(config.capacity, options.iterations) else 1,
        .iterations = options.iterations,
        .warmup = options.warmup,
        .warm_ns = elapsed_ns,
        .ns_per_query = @as(f64, @floatFromInt(elapsed_ns)) / @as(f64, @floatFromInt(options.iterations)),
        .checksum = checksum,
        .expected_checksum = expected,
        .warmup_checksum = warmup_checksum,
        .expected_warmup_checksum = expected_warmup,
        .stats_before = before,
        .stats_after = after,
        .stats_delta = stats_delta,
        .allocator_delta = allocation_delta,
        .post_timing_identity_checks = post_count,
        .allocator_live_bytes_after_deinit = counting.stats.live_bytes,
    };
}

/// Explicit memory compiler barriers and the noinline public-query boundary
/// preserve the real repeated calls. Scalar metadata observation avoids a
/// path/string hash in every iteration while ownership release stays timed.
noinline fn queryAndRelease(discovery: *fontz.Discovery, allocator: std.mem.Allocator, request: fontz.Query, probes: []const fontz.CoverageProbe) !u64 {
    asm volatile (""
        :
        : [owner] "r" (discovery),
          [probes] "r" (probes.ptr),
        : .{ .memory = true });
    var resolution = try discovery.resolveQueryWithCoverage(allocator, request, probes);
    if (resolution.candidates.len != 1 or resolution.shared == null) {
        resolution.deinit();
        return error.WrongTimedResolution;
    }
    const candidate = resolution.candidates[0];
    const observed = metadataScalar(resolution.candidates.len, resolution.provider, candidate.path.len, if (candidate.family) |value| value.len else 0, if (candidate.postscript_name) |value| value.len else 0, candidate.face_index orelse std.math.maxInt(u32), candidate.named_instance, candidate.provider_index, candidate.weight, candidate.stretch, candidate.style, candidate.monospaced, candidate.provider);
    std.mem.doNotOptimizeAway(observed);
    resolution.deinit();
    asm volatile (""
        :
        : [owner] "r" (discovery),
        : .{ .memory = true });
    return observed;
}

fn metadataScalar(count: usize, provider: fontz.Provider, path_len: usize, family_len: usize, postscript_len: usize, face_index: u32, named_instance: u16, provider_index: u32, weight: u16, stretch: u16, style: fontz.Style, monospaced: bool, candidate_provider: fontz.Provider) u64 {
    var value: u64 = @intCast(count);
    inline for (.{ @intFromEnum(provider), path_len, family_len, postscript_len, face_index, named_instance, provider_index, weight, stretch, @intFromEnum(style), @intFromBool(monospaced), @intFromEnum(candidate_provider) }) |field|
        value = value *% 131 +% @as(u64, @intCast(field));
    return value;
}

fn probeCount(case: Case) usize {
    return if (case == .grapheme) 2 else 1;
}
fn queryIndex(config: Config, ordinal: usize) usize {
    return switch (config.mode) {
        .@"hit-first" => 0,
        .@"hit-last" => config.capacity - 1,
        .mixed => (ordinal * 17) % config.capacity,
        .turnover => (query_limit + ordinal) % descriptor_count,
    };
}
/// Canonical signature of every authored query field and ordered probe. It
/// is prepared once per descriptor and never hashes strings during timing.
fn requestSignature(request: fontz.Query, probes: []const fontz.CoverageProbe) u64 {
    var value = checksum_seed;
    signatureString(&value, request.family);
    inline for (.{ request.postscript_name, request.language }) |field| {
        signatureNumber(&value, @intFromBool(field != null));
        if (field) |string| signatureString(&value, string);
    }
    signatureNumber(&value, request.weight);
    signatureNumber(&value, request.stretch);
    signatureNumber(&value, @intFromEnum(request.style));
    inline for (.{ request.required_codepoint, request.required_variation_selector }) |field| {
        signatureNumber(&value, @intFromBool(field != null));
        if (field) |number| signatureNumber(&value, number);
    }
    signatureNumber(&value, @intFromBool(request.opsz != null));
    if (request.opsz) |number| signatureNumber(&value, @as(u32, @bitCast(number)));
    signatureNumber(&value, @intCast(request.max_candidates));
    signatureNumber(&value, @intCast(probes.len));
    for (probes) |probe| {
        signatureNumber(&value, probe.codepoint);
        signatureNumber(&value, @intFromBool(probe.variation_selector != null));
        if (probe.variation_selector) |selector| signatureNumber(&value, selector);
    }
    return value;
}
fn signatureString(value: *u64, string: []const u8) void {
    signatureNumber(value, @intCast(string.len));
    for (string) |byte| signatureNumber(value, byte);
}
fn signatureNumber(value: *u64, number: u64) void {
    value.* = (value.* ^ number) *% checksum_prime;
}
fn mixChecksum(checksum: *u64, observed: u64, salt: u64) void {
    checksum.* = (checksum.* ^ observed ^ salt) *% checksum_prime;
}
fn expectedChecksum(descriptors: *const [descriptor_count]Descriptor, config: Config, first: usize, count: usize, scalar: u64) u64 {
    var checksum = checksum_seed;
    for (0..count) |i| mixChecksum(&checksum, scalar, descriptors[queryIndex(config, first + i)].salt(config.case));
    return checksum;
}
fn consonantCodepoints(descriptors: *const [descriptor_count]Descriptor) [descriptor_count]u21 {
    var codepoints: [descriptor_count]u21 = undefined;
    for (descriptors, &codepoints) |descriptor, *cp| cp.* = descriptor.probes[0].codepoint;
    return codepoints;
}
fn querySignatures(descriptors: *const [descriptor_count]Descriptor) [3][descriptor_count]u64 {
    var signatures: [3][descriptor_count]u64 = undefined;
    for (descriptors, 0..) |descriptor, i| {
        signatures[0][i] = descriptor.signature[0];
        signatures[1][i] = descriptor.signature[1];
        signatures[2][i] = descriptor.family_only_signature;
    }
    return signatures;
}
fn signedDifference(after: usize, before: usize) i64 {
    return @as(i64, @intCast(after)) - @as(i64, @intCast(before));
}
fn sha256(bytes: []const u8) [64]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

fn parseOptions(init: std.process.Init) !Options {
    var iterator = try std.process.Args.Iterator.initAllocator(init.minimal.args, init.gpa);
    defer iterator.deinit();
    _ = iterator.next();
    var options = Options{};
    errdefer if (options.json_path) |path| init.gpa.free(path);
    while (iterator.next()) |arg| {
        if (std.mem.startsWith(u8, arg, "--iterations=")) options.iterations = try std.fmt.parseInt(usize, arg[13..], 10) else if (std.mem.startsWith(u8, arg, "--warmup=")) options.warmup = try std.fmt.parseInt(usize, arg[9..], 10) else if (std.mem.startsWith(u8, arg, "--case=")) options.case = if (std.mem.eql(u8, arg[7..], "all")) null else std.meta.stringToEnum(Case, arg[7..]) orelse return error.InvalidArguments else if (std.mem.startsWith(u8, arg, "--mode=")) options.mode = if (std.mem.eql(u8, arg[7..], "all")) null else std.meta.stringToEnum(Mode, arg[7..]) orelse return error.InvalidArguments else if (std.mem.startsWith(u8, arg, "--capacity=")) options.capacity = if (std.mem.eql(u8, arg[11..], "all")) null else try std.fmt.parseInt(usize, arg[11..], 10) else if (std.mem.startsWith(u8, arg, "--probes=")) options.probes = if (std.mem.eql(u8, arg[9..], "all")) null else try std.fmt.parseInt(usize, arg[9..], 10) else if (std.mem.startsWith(u8, arg, "--json=")) {
            if (options.json_path) |path| init.gpa.free(path);
            options.json_path = null;
            options.json_path = try init.gpa.dupe(u8, arg[7..]);
        } else return error.InvalidArguments;
    }
    if (options.iterations == 0 or options.iterations > 100_000_000 or options.warmup > 100_000_000) return error.InvalidArguments;
    if (options.capacity) |capacity| if (capacity != 1 and capacity != query_limit) return error.InvalidArguments;
    if (options.probes) |probes| if (probes != 1 and probes != 2) return error.InvalidArguments;
    if (options.case) |case| if (options.probes) |probes| if (probeCount(case) != probes) return error.InvalidArguments;
    if (options.mode == .turnover and options.capacity == 1) return error.InvalidArguments;
    if (options.json_path) |path| if (path.len == 0) return error.InvalidArguments;
    return options;
}
