//! Full public Discovery query benchmark for repeated named-instance aliases.
//! Build identical source in baseline/candidate: zig build-exe src/discovery_alias_bench.zig -O ReleaseFast -femit-bin=/tmp/fontz-discovery-alias-bench
//! Short run: /tmp/fontz-discovery-alias-bench --smoke --json=/tmp/fontz-alias-smoke.json
//! Fixed measurement: /tmp/fontz-discovery-alias-bench --iterations=10000 --warmup=33
//! --portable runs only the six portable SFNT/fvar cases; no host font needed.
//! One timed iteration is the public resolveQueryWithCoverage plus deinit,
//! including the production owner mutex, query cache, ranking and coverage.
//! max_candidates=8 is explicit; returned candidate counts are observed.
//! The portable files are legal checksummed TrueType fonts with two valid empty
//! glyphs and genuine fvar/name records. They test matching, not raster quality.
//! The real source corpus keeps SFNS, Rail Lilex/Plex/CJK and Noto Devanagari
//! original bytes. Hashes, index/identity/probe proofs, prefill, coverage warmup
//! and expected checksums are outside timing. No cache Entry is fabricated.
const std = @import("std");
const builtin = @import("builtin");
const fontz = @import("root.zig");
const pure = @import("pure_discovery.zig");
const cmap = @import("metadata/cmap.zig");
const coverage_cache = @import("metadata/coverage_cache.zig");
const parse = @import("metadata/parse.zig");
const test_font = @import("metadata/test_font.zig");
const descriptor_count = 33;
const probe_count = 8;
const seed: u64 = 0xcbf29ce484222325;
const prime: u64 = 0x100000001b3;
const Source = enum { portable, real };
const Case = enum { pass, primary_miss, late_miss };
const Options = struct { iterations: usize = 1000, warmup: usize = 33, portable: bool = false, json_path: ?[]const u8 = null };
const source_paths = [_][]const u8{
    "/System/Library/Fonts/SFNS.ttf",
    "/Users/bytedance/project-z/rail/assets/fonts/Lilex-Regular.ttf",
    "/Users/bytedance/project-z/rail/assets/fonts/IBMPlexSans-Regular.ttf",
    "/Users/bytedance/project-z/rail/assets/fonts/NotoSansMonoCJKsc-Regular.otf",
    "/Users/bytedance/Work/harfrust/harfrust/benches/fonts/NotoSansDevanagari-Regular.ttf",
};
const portable_names = [_][]const u8{ "alias64.ttf", "alias1.ttf", "static.ttf", "covered.ttf" };
const Font = struct { path: []const u8, source_path: ?[]const u8, sha256: [64]u8, bytes: usize, meta: parse.FaceMetadata, cmap_bytes: []const u8, glyph_count: u16 };
const FallbackFont = struct { path: []const u8, face_index: u32, sha256: [64]u8, bytes: usize, table: ?[]const u8, glyph_count: ?u16 };
const Corpus = struct {
    arena: std.heap.ArenaAllocator,
    source: Source,
    root: []const u8,
    sha256: [64]u8,
    fonts: []Font,
    missing_cp: u21,
    fallback_fonts: []FallbackFont,
    fn deinit(self: *Corpus) void {
        self.arena.deinit();
        self.* = undefined;
    }
};
const Spec = struct { label: []const u8, source: Source, first_font: usize, case: Case, warm_hit: bool = false };
const specs = [_]Spec{
    .{ .label = "alias64-late", .source = .portable, .first_font = 0, .case = .late_miss },
    .{ .label = "alias64-primary", .source = .portable, .first_font = 0, .case = .primary_miss },
    .{ .label = "alias64-pass", .source = .portable, .first_font = 0, .case = .pass },
    .{ .label = "alias1-late", .source = .portable, .first_font = 1, .case = .late_miss },
    .{ .label = "static-late", .source = .portable, .first_font = 2, .case = .late_miss },
    .{ .label = "alias64-warm-hit", .source = .portable, .first_font = 0, .case = .late_miss, .warm_hit = true },
    .{ .label = "SFNS-late", .source = .real, .first_font = 0, .case = .late_miss },
    .{ .label = "SFNS-primary", .source = .real, .first_font = 0, .case = .primary_miss },
    .{ .label = "SFNS-pass", .source = .real, .first_font = 0, .case = .pass },
    .{ .label = "NotoDeva-warm-hit", .source = .real, .first_font = 4, .case = .late_miss, .warm_hit = true },
};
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

fn signedDifference(after: usize, before: usize) i64 {
    return @as(i64, @intCast(after)) - @as(i64, @intCast(before));
}

const CandidateIdentity = struct {
    path: []const u8,
    face_index: u32,
    named_instance: u16,
    provider_index: u32,
    provider: fontz.Provider,
    family: []const u8,
    postscript_name: ?[]const u8,
    weight: u16,
    stretch: u16,
    style: fontz.Style,
    monospaced: bool,
};
const Expected = struct { font_index: usize, named_instance: u16, scalar: u64, opsz_score: ?f32, items: [8]CandidateIdentity, count: usize };
const Descriptor = struct { label: []const u8, query: fontz.Query, probes: [probe_count]fontz.CoverageProbe, expected: Expected, signature: u64 };
const EntryStamp = struct { path: []const u8, face_index: u32, stamp: u64 };
const Snapshot = struct {
    stats: fontz.DiscoveryStats,
    query_stamp: u64,
    coverage_stamp: u64,
    index_generation: u64,
    allocations: Allocations,
    entry_stamps: []const EntryStamp,
    fn take(discovery: *fontz.Discovery, allocator: *const CountingAllocator, corpus: *const Corpus, out_allocator: std.mem.Allocator) !Snapshot {
        const entries = discovery.platform.coverage.entries.items;
        const stamps = try out_allocator.alloc(EntryStamp, entries.len);
        errdefer out_allocator.free(stamps);
        for (entries, stamps) |entry, *stamp| {
            const path = try stableCoveragePath(corpus, entry.path, entry.face_index);
            stamp.* = .{ .path = path, .face_index = entry.face_index, .stamp = entry.stamp };
        }
        return .{ .stats = discovery.stats(), .query_stamp = discovery.platform.cache.stamp, .coverage_stamp = discovery.platform.coverage.stamp, .index_generation = fontz.metadata_index.generation(), .allocations = allocator.stats, .entry_stamps = stamps };
    }
};
const Row = struct {
    label: []const u8,
    source: Source,
    case: Case,
    mode: []const u8,
    max_candidates: usize = 8,
    actual_candidate_count_min: usize,
    actual_candidate_count_max: usize,
    actual_candidate_count_sum: u64,
    expected_candidate_count: usize,
    aliases_in_first_physical_face: usize,
    named_instance_records: usize,
    query_population: usize,
    probes: usize = probe_count,
    iterations: usize,
    warmup: usize,
    elapsed_ns: u64,
    ns_per_query: f64,
    checksum: u64,
    expected_checksum: u64,
    stats_before: fontz.DiscoveryStats,
    stats_after: fontz.DiscoveryStats,
    stats_delta: fontz.DiscoveryStats,
    query_stamp_delta: u64,
    coverage_stamp_delta: u64,
    coverage_entry_stamps_before: []const EntryStamp,
    coverage_entry_stamps_after: []const EntryStamp,
    index_generation: u64,
    allocator_delta: AllocationDelta,
    identity_checks_before: usize,
    identity_checks_after: usize,
    first_query: fontz.Query,
    first_probes: [probe_count]fontz.CoverageProbe,
    first_expected_candidates: []const CandidateIdentity,
    first_expected_path: []const u8,
    first_expected_named_instance: u16,
    first_expected_opsz_score: ?f32,
    first_expected_face_index: u32 = 0,
    all_query_signatures: [descriptor_count]u64,
    allocator_live_bytes_after_deinit: usize,
    quality_passed: bool = true,
};

pub fn main(init: std.process.Init) !void {
    const options = try parseOptions(init);
    defer if (options.json_path) |path| init.gpa.free(path);
    const self_source = @embedFile("discovery_alias_bench.zig");
    const kernel_start = std.mem.indexOf(u8, self_source, "\nnoinline fn queryAndRelease(") orelse return error.MissingKernel;
    const kernel_end = std.mem.indexOfPos(u8, self_source, kernel_start, "\nfn statDelta(") orelse return error.MissingKernel;
    const bench_sha = sha256(self_source);
    const kernel_sha = sha256(self_source[kernel_start..kernel_end]);
    const hashes = .{ .root = sha256(@embedFile("root.zig")), .pure_discovery = sha256(@embedFile("pure_discovery.zig")), .query_cache = sha256(@embedFile("query_cache.zig")), .types = sha256(@embedFile("types.zig")), .coverage_filter = sha256(@embedFile("metadata/coverage_filter.zig")), .coverage_cache = sha256(@embedFile("metadata/coverage_cache.zig")), .matching = sha256(@embedFile("metadata/matching.zig")), .metadata_index = sha256(@embedFile("metadata/index.zig")), .metadata_parse = sha256(@embedFile("metadata/parse.zig")), .cmap = sha256(@embedFile("metadata/cmap.zig")), .fixture_builder = sha256(@embedFile("metadata/test_font.zig")), .fallback_paths = sha256(@embedFile("fallback_paths.zig")) };
    var corpora: [2]Corpus = undefined;
    var count: usize = 0;
    defer for (corpora[0..count]) |*corpus| corpus.deinit();
    corpora[0] = try prepareCorpus(init, .portable);
    count = 1;
    if (!options.portable) {
        corpora[1] = try prepareCorpus(init, .real);
        count = 2;
    }
    var rows: std.ArrayList(Row) = .empty;
    defer {
        for (rows.items) |row| {
            init.gpa.free(row.first_query.family);
            init.gpa.free(row.first_expected_candidates);
            init.gpa.free(row.coverage_entry_stamps_before);
            init.gpa.free(row.coverage_entry_stamps_after);
        }
        rows.deinit(init.gpa);
    }
    for (corpora[0..count]) |*corpus| {
        fontz.metadata_index.reset(init.io);
        for (specs) |spec| if (spec.source == corpus.source) {
            const row = try runRow(init, options, corpus, spec);
            rows.append(init.gpa, row) catch |err| {
                init.gpa.free(row.first_query.family);
                init.gpa.free(row.first_expected_candidates);
                init.gpa.free(row.coverage_entry_stamps_before);
                init.gpa.free(row.coverage_entry_stamps_after);
                return err;
            };
        };
    }
    fontz.metadata_index.reset(init.io);
    var font_rows: std.ArrayList(struct { source: Source, path: []const u8, original_path: ?[]const u8, sha256: []const u8, bytes: usize, family: []const u8, face_index: u32, default_weight: u16, stretch: u16, style: fontz.Style, named_instance_records: usize, opsz_min: ?f32, opsz_default: ?f32, opsz_max: ?f32 }) = .empty;
    defer font_rows.deinit(init.gpa);
    for (corpora[0..count]) |*corpus| {
        for (corpus.fonts) |*font| {
            try font_rows.append(init.gpa, .{ .source = corpus.source, .path = font.path, .original_path = font.source_path, .sha256 = font.sha256[0..], .bytes = font.bytes, .family = font.meta.family, .face_index = font.meta.face_index, .default_weight = font.meta.weight, .stretch = font.meta.stretch, .style = font.meta.style, .named_instance_records = font.meta.instances.len, .opsz_min = font.meta.opsz_min, .opsz_default = font.meta.opsz_default, .opsz_max = font.meta.opsz_max });
        }
    }
    var fallback_rows: std.ArrayList(struct { source: Source, path: []const u8, face_index: u32, sha256: []const u8, bytes: usize }) = .empty;
    defer fallback_rows.deinit(init.gpa);
    for (corpora[0..count]) |*corpus| {
        for (corpus.fallback_fonts) |*font| try fallback_rows.append(init.gpa, .{ .source = corpus.source, .path = font.path, .face_index = font.face_index, .sha256 = font.sha256[0..], .bytes = font.bytes });
    }
    const json = try std.json.Stringify.valueAlloc(init.gpa, .{
        .schema_version = @as(u32, 1),
        .driver = "fontz.Discovery.resolveQueryWithCoverage + Resolution.deinit",
        .timer = "std.Io.Clock.awake",
        .build_mode = @tagName(builtin.mode),
        .iteration_definition = "one full public query plus scalar observation and deinit",
        .benchmark_sha256 = bench_sha[0..],
        .kernel_sha256 = kernel_sha[0..],
        .kernel_scope = "query wrapper, scalar observation, index and checksum helpers; the main loop is covered by benchmark SHA",
        .source_sha256 = .{ .root = hashes.root[0..], .pure_discovery = hashes.pure_discovery[0..], .query_cache = hashes.query_cache[0..], .types = hashes.types[0..], .coverage_filter = hashes.coverage_filter[0..], .coverage_cache = hashes.coverage_cache[0..], .matching = hashes.matching[0..], .metadata_index = hashes.metadata_index[0..], .metadata_parse = hashes.metadata_parse[0..], .cmap = hashes.cmap[0..], .fixture_builder = hashes.fixture_builder[0..], .fallback_paths = hashes.fallback_paths[0..] },
        .source_fonts = font_rows.items,
        .static_fallback_source_fonts = fallback_rows.items,
        .rows = rows.items,
        .discovery_stat_fields = statFieldNames(),
        .extra_work_stat_fields_available = extraWorkFields(),
        .counted_memo_cache_api_available = @hasDecl(coverage_cache.Cache, "coversProbesMemoizedCounted"),
        .glyph_work_scope = "only work counters exposed by actual DiscoveryStats are reported; no reconstructed glyph-loop estimate or bypass sample",
        .portable_fixture = "four legal checksummed SFNTs; alias64 has base+63 actual fvar records; two valid empty glyphs, not a raster benchmark",
        .candidate_limit_scope = "8 is an upper limit; complete ordered metadata and production static fallback candidates are independently verified, with actual counts observed",
        .allocator_scope = "normal process allocator forwarding counts for Discovery/Resolution; process-wide index and corpus setup are outside timing",
        .query_cache_scope = "warm-hit population1; misses continuously cycle33 descriptors over actual32 cache, including warmup",
        .io_counter_scope = "coverage opens/reads/bytes only; full API also performs uncached static-path access checks",
        .coverage_stamp_scope = "every actual retained coverage entry, including static fallback paths",
        .quality = .{ .ordered_candidate_identity = true, .catalog_identity = true, .independent_cmap_all8probes = true, .independent_CSS_named_identity = true, .shared_retain_release = true, .warm_coverage_file_io_zero = true, .no_fake_entries = true },
        .scope = "full query API; no shaping/raster/pixel/FPS/industry comparison",
        .passed = true,
    }, .{ .whitespace = .indent_2 });
    defer init.gpa.free(json);
    var buffer: [4096]u8 = undefined;
    var output = std.Io.File.Writer.init(.stdout(), init.io, &buffer);
    try output.interface.writeAll(json);
    try output.interface.writeByte('\n');
    try output.interface.flush();
    if (options.json_path) |path| try std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = path, .data = json });
}

fn prepareCorpus(init: std.process.Init, source: Source) !Corpus {
    var arena = std.heap.ArenaAllocator.init(init.gpa);
    errdefer arena.deinit();
    const allocator = arena.allocator();
    const n: usize = if (source == .portable) 4 else source_paths.len;
    const bytes = try allocator.alloc([]const u8, n);
    const names = try allocator.alloc([]const u8, n);
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    hash.update("fontz-alias-corpus-v1\x00");
    for (0..n) |i| {
        if (source == .real) {
            bytes[i] = try std.Io.Dir.cwd().readFileAlloc(init.io, source_paths[i], allocator, .limited(64 * 1024 * 1024));
            if (i == source_paths.len - 1) {
                const deva_sha = sha256(bytes[i]);
                if (!std.mem.eql(u8, &deva_sha, "11fa517464dbd568e855e449650a9004d1072c4a54ac1845aaafc462c0652b64")) return error.WrongNotoDevanagariSource;
            }
            names[i] = try std.fmt.allocPrint(allocator, "source-{d}.ttf", .{i});
        } else {
            names[i] = portable_names[i];
            var instances: [63]test_font.TestInstance = undefined;
            for (&instances, 0..) |*instance, j| instance.* = .{ .subfamily = try std.fmt.allocPrint(allocator, "Instance {d}", .{j}), .postscript_name = try std.fmt.allocPrint(allocator, "AliasFixture-Instance{d:0>3}", .{j}), .weight = 700 };
            const groups: []const test_font.TestCoverageGroup = if (i == 3) &[_]test_font.TestCoverageGroup{ .{ .start = 0x41, .end = 0x48, .glyph = 1 }, .{ .start = 0x915, .end = 0x939, .glyph = 1 } } else &[_]test_font.TestCoverageGroup{.{ .start = 0x41, .end = 0x48, .glyph = 1 }};
            const table = try test_font.buildTestCmap(allocator, groups, 13);
            bytes[i] = try buildLegalFont(allocator, .{ .family = switch (i) {
                0 => "Alias Coverage",
                1 => "One Alias",
                2 => "Static Alias",
                else => "Alias Covered",
            }, .postscript_name = switch (i) {
                0 => "AliasFixture-Regular",
                1 => "OneAlias-Regular",
                2 => "StaticAlias-Regular",
                else => "AliasCovered-Regular",
            }, .weight = if (i == 0) 400 else 700, .instances = if (i == 0) &instances else &.{}, .opsz = if (i == 2) null else .{ .min = 8, .default = if (i == 3) 12 else 20, .max = 72 }, .cmap = table, .num_glyphs = 2 });
            if (checksum(bytes[i]) != 0xb1b0afba) return error.IllegalFixtureChecksum;
        }
        hash.update(names[i]);
        hash.update("\x00");
        hash.update(bytes[i]);
    }
    var digest: [32]u8 = undefined;
    hash.final(&digest);
    const hex = std.fmt.bytesToHex(digest, .lower);
    const root = try std.fmt.allocPrint(allocator, "/tmp/fontz-discovery-alias-v1-{s}", .{hex});
    try std.Io.Dir.cwd().createDirPath(init.io, root);
    var dir = try std.Io.Dir.openDirAbsolute(init.io, root, .{ .iterate = true });
    defer dir.close(init.io);
    const fonts = try allocator.alloc(Font, n);
    for (0..n) |i| {
        const actual = dir.readFileAlloc(init.io, names[i], allocator, .limited(bytes[i].len + 1)) catch |err| switch (err) {
            error.FileNotFound => blk: {
                var file = try dir.createFile(init.io, names[i], .{ .exclusive = true });
                defer file.close(init.io);
                try file.writeStreamingAll(init.io, bytes[i]);
                try file.setPermissions(init.io, std.Io.File.Permissions.fromMode(0o444));
                break :blk try dir.readFileAlloc(init.io, names[i], allocator, .limited(bytes[i].len + 1));
            },
            else => return err,
        };
        if (!std.mem.eql(u8, actual, bytes[i])) return error.CorpusBytesChanged;
        const path = try std.fs.path.join(allocator, &.{ root, names[i] });
        var file = try std.Io.Dir.openFileAbsolute(init.io, path, .{});
        defer file.close(init.io);
        const metadata = (try parse.readFileMetadata(init.io, file, allocator, allocator, 1024 * 1024, 64 * 1024 * 1024)) orelse return error.InvalidCorpusMetadata;
        if (metadata.count != 1 or metadata.faces[0].face_index != 0) return error.UnexpectedCorpusFace;
        const data = try cmap.readCoverageData(init.io, allocator, path, 0, true, null);
        fonts[i] = .{ .path = path, .source_path = if (source == .real) source_paths[i] else null, .sha256 = sha256(actual), .bytes = actual.len, .meta = metadata.faces[0], .cmap_bytes = data.table orelse return error.InvalidCorpusCmap, .glyph_count = data.num_glyphs orelse return error.InvalidCorpusGlyphCount };
    }
    var iterator = dir.iterate();
    var files: usize = 0;
    while (try iterator.next(init.io)) |entry| {
        if (entry.kind != .file) return error.UnexpectedCorpusEntry;
        files += 1;
    }
    if (files != n) return error.UnexpectedCorpusEntry;
    if (source == .portable and (fonts[0].meta.instances.len != 63 or fonts[1].meta.instances.len != 0 or fonts[2].meta.opsz_min != null)) return error.WrongFixtureAliases;
    if (source == .portable) for (fonts, 0..) |font, index| {
        for (0x41..0x49) |cp| if (!fontCovers(font, @intCast(cp))) return error.WrongDeclaredAsciiCoverage;
        if (fontCovers(font, 0x915) != (index == 3)) return error.WrongDeclaredDevanagariCoverage;
    };
    var missing: u21 = 0x915;
    if (source == .real) {
        var found = false;
        for (0x915..0x93a) |cp| {
            const candidate: u21 = @intCast(cp);
            if (!fontCovers(fonts[n - 1], candidate)) continue;
            var absent = true;
            for (fonts[0 .. n - 1]) |font| {
                if (fontCovers(font, candidate)) {
                    absent = false;
                    break;
                }
            }
            if (absent) {
                missing = candidate;
                found = true;
                break;
            }
        }
        if (!found) return error.NoRealLateMissCorpus;
    }
    const fallback_fonts = try loadStaticFallbackFonts(init.io, allocator, missing, if (source == .portable) 700 else fonts[0].meta.weight);
    return .{ .arena = arena, .source = source, .root = root, .sha256 = hex, .fonts = fonts, .missing_cp = missing, .fallback_fonts = fallback_fonts };
}

fn loadStaticFallbackFonts(io: std.Io, allocator: std.mem.Allocator, missing: u21, weight: u16) ![]FallbackFont {
    var fonts: std.ArrayList(FallbackFont) = .empty;
    for ([_]u21{ 0x41, missing }) |cp| {
        const query = fontz.Query{ .family = "\"Alias reference family\"", .language = "hi", .weight = weight, .opsz = 16, .max_candidates = 8, .required_codepoint = cp };
        for (fontz.fallback_paths.forQuery(query)) |path| {
            if (!std.fs.path.isAbsolute(path.path)) continue;
            std.Io.Dir.accessAbsolute(io, path.path, .{}) catch continue;
            var exists = false;
            for (fonts.items) |font| if (font.face_index == path.face_index and std.mem.eql(u8, font.path, path.path)) {
                exists = true;
                break;
            };
            if (exists) continue;
            const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path.path, allocator, .limited(64 * 1024 * 1024));
            const data = cmap.readCoverageData(io, allocator, path.path, path.face_index, true, null) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => @import("metadata/cmap_io.zig").CoverageData{},
            };
            try fonts.append(allocator, .{ .path = try allocator.dupe(u8, path.path), .face_index = path.face_index, .sha256 = sha256(bytes), .bytes = bytes.len, .table = data.table, .glyph_count = data.num_glyphs });
        }
    }
    return fonts.toOwnedSlice(allocator);
}
fn stableCoveragePath(corpus: *const Corpus, path: []const u8, face: u32) ![]const u8 {
    for (corpus.fonts) |font| if (face == 0 and std.mem.eql(u8, path, font.path)) return font.path;
    for (corpus.fallback_fonts) |font| if (face == font.face_index and std.mem.eql(u8, path, font.path)) return font.path;
    std.debug.print("alias unmodelled coverage path={s} face={}\n", .{ path, face });
    return error.UnmodelledCoveragePath;
}
fn fallbackFont(corpus: *const Corpus, path: []const u8, face: u32) ?FallbackFont {
    for (corpus.fallback_fonts) |font| if (face == font.face_index and std.mem.eql(u8, path, font.path)) return font;
    return null;
}
fn fallbackCovers(font: FallbackFont, probes: []const fontz.CoverageProbe) bool {
    const table = font.table orelse return false;
    for (probes) |probe| {
        if (probe.variation_selector) |selector| {
            if (!cmap.tableCoversVariationSequence(table, probe.codepoint, selector, font.glyph_count orelse return false)) return false;
        } else if (font.glyph_count) |count| {
            if (!cmap.tableCoversBounded(table, probe.codepoint, count)) return false;
        } else if (!cmap.tableCovers(table, probe.codepoint)) return false;
    }
    return true;
}
fn routedQuery(query: fontz.Query, probes: []const fontz.CoverageProbe) fontz.Query {
    var result = query;
    if (result.required_codepoint == null and probes.len != 0) {
        result.required_codepoint = probes[0].codepoint;
        result.required_variation_selector = probes[0].variation_selector;
    }
    return result;
}

fn newDiscovery(allocator: std.mem.Allocator, corpus: *const Corpus) !fontz.Discovery {
    const roots = [_][]const u8{corpus.root};
    return .{ .allocator = allocator, .platform = try pure.Discovery.initWithRoots(allocator, &roots) };
}
fn fontCovers(font: Font, cp: u21) bool {
    return cmap.tableCoversBounded(font.cmap_bytes, cp, font.glyph_count);
}
fn makeDescriptors(allocator: std.mem.Allocator, corpus: *const Corpus, spec: Spec) ![descriptor_count]Descriptor {
    var descriptors: [descriptor_count]Descriptor = undefined;
    for (&descriptors, 0..) |*descriptor, i| {
        var family: std.Io.Writer.Allocating = .init(allocator);
        defer family.deinit();
        if (corpus.source == .portable) try family.writer.print("\"{s}\", \"{s}\"", .{ corpus.fonts[spec.first_font].meta.family, corpus.fonts[3].meta.family }) else for (corpus.fonts[spec.first_font..], 0..) |font, j| {
            if (j != 0) try family.writer.writeAll(", ");
            try family.writer.print("\"{s}\"", .{font.meta.family});
        }
        try family.writer.print(", \"Descriptor{d:0>2}\"", .{i});
        const query = fontz.Query{ .family = try allocator.dupe(u8, family.written()), .language = "hi", .opsz = 16 + @as(f32, @floatFromInt(i)) * 0.01, .weight = if (corpus.source == .portable) 700 else corpus.fonts[0].meta.weight, .max_candidates = 8 };
        var probes: [probe_count]fontz.CoverageProbe = undefined;
        for (&probes, 0..) |*probe, j| probe.* = .{ .codepoint = @intCast(0x41 + j) };
        if (spec.case == .late_miss) probes[7].codepoint = corpus.missing_cp;
        if (spec.case == .primary_miss) {
            probes[0].codepoint = corpus.missing_cp;
            for (probes[1..], 0..) |*probe, j| probe.codepoint = @intCast(0x41 + j);
        }
        const expected = try independentlyExpected(corpus, spec, query, &probes);
        descriptor.* = .{ .label = spec.label, .query = query, .probes = probes, .expected = expected, .signature = requestSignature(query, &probes) };
    }
    return descriptors;
}
fn independentlyExpected(corpus: *const Corpus, spec: Spec, query: fontz.Query, probes: []const fontz.CoverageProbe) !Expected {
    var selected: ?usize = null;
    if (corpus.source == .portable) {
        for ([_]usize{ spec.first_font, 3 }) |index| {
            var yes = true;
            for (probes) |probe| {
                if (!fontCovers(corpus.fonts[index], probe.codepoint)) {
                    yes = false;
                    break;
                }
            }
            if (yes) {
                selected = index;
                break;
            }
        }
    } else for (corpus.fonts[spec.first_font..], spec.first_font..) |font, index| {
        var yes = true;
        for (probes) |probe| {
            if (!fontCovers(font, probe.codepoint)) {
                yes = false;
                break;
            }
        }
        if (yes) {
            selected = index;
            break;
        }
    }
    const index = selected orelse return error.UncoveredExpectedBatch;
    const font = corpus.fonts[index];
    if (font.meta.stretch != 100 or font.meta.style != .normal) return error.UnsupportedOracleStyle;
    var named: u16 = 0;
    var best_rank = weightRank(font.meta.weight, query.weight);
    for (font.meta.instances) |instance| {
        if (instance.stretch != 100 or instance.style != .normal) continue;
        const rank = weightRank(instance.weight, query.weight);
        if (rank < best_rank) {
            best_rank = rank;
            named = instance.index + 1;
        }
    }
    // Every named alias inherits the same opsz range/default in production
    // metadata. Exact equal weight/opsz ties keep the first authored record.
    const instance: ?parse.InstanceMetadata = if (named == 0) null else try findInstance(font, named);
    const weight = if (instance) |value| value.weight else font.meta.weight;
    const name = if (instance) |value| value.postscript_name else font.meta.postscript_name;
    const opsz_score: ?f32 = if (font.meta.opsz_min) |minimum| blk: {
        const maximum = font.meta.opsz_max orelse minimum;
        const wanted = query.opsz.?;
        break :blk if (wanted < minimum) minimum - wanted else if (wanted > maximum) wanted - maximum else @abs(wanted - (font.meta.opsz_default orelse minimum)) * 1e-6;
    } else null;
    var expected = Expected{ .font_index = index, .named_instance = named, .opsz_score = opsz_score, .scalar = 0, .items = undefined, .count = 1 };
    expected.items[0] = .{ .path = font.path, .face_index = 0, .named_instance = named, .provider_index = 0, .provider = .metadata_index, .family = font.meta.family, .postscript_name = name, .weight = weight, .stretch = 100, .style = .normal, .monospaced = font.meta.monospaced };
    for (fontz.fallback_paths.forQuery(routedQuery(query, probes))) |path| {
        if (expected.count >= query.max_candidates) break;
        const candidate = fallbackFont(corpus, path.path, path.face_index) orelse continue;
        if (!fallbackCovers(candidate, probes)) continue;
        var duplicate = false;
        for (expected.items[0..expected.count]) |item| if (item.face_index == path.face_index and std.mem.eql(u8, item.path, path.path)) {
            duplicate = true;
            break;
        };
        if (duplicate) continue;
        expected.items[expected.count] = .{ .path = candidate.path, .face_index = path.face_index, .named_instance = 0, .provider_index = path.face_index, .provider = .fallback_paths, .family = corpus.fonts[spec.first_font].meta.family, .postscript_name = null, .weight = if (query.weight >= 600) 700 else 400, .stretch = query.stretch, .style = query.style, .monospaced = false };
        expected.count += 1;
    }
    for (expected.items[0..expected.count]) |item| expected.scalar = expected.scalar *% 131 +% identityScalar(expected.count, .metadata_index, item);
    return expected;
}
fn findInstance(font: Font, named: u16) !parse.InstanceMetadata {
    for (font.meta.instances) |instance| if (instance.index + 1 == named) return instance;
    return error.UnknownNamedInstance;
}
fn weightRank(actual: u16, wanted: u16) u32 {
    const distance: u32 = if (actual > wanted) actual - wanted else wanted - actual;
    const phase: u32 = if (wanted < 400) @intFromBool(actual > wanted) else if (wanted <= 500) (if (actual >= wanted and actual <= 500) @as(u32, 0) else if (actual < wanted) @as(u32, 1) else @as(u32, 2)) else @intFromBool(actual < wanted);
    return phase * 65536 + distance;
}
fn validateIdentity(corpus: *const Corpus, expected: Expected, result: fontz.Resolution) !void {
    _ = corpus;
    if (result.candidates.len != expected.count or result.provider != .metadata_index or result.shared == null) return error.WrongCandidateCountOrOwnership;
    for (result.candidates, expected.items[0..expected.count]) |candidate, wanted| {
        if (!std.mem.eql(u8, candidate.path, wanted.path) or candidate.face_index != wanted.face_index or candidate.named_instance != wanted.named_instance or
            candidate.provider_index != wanted.provider_index or candidate.provider != wanted.provider or
            !std.mem.eql(u8, candidate.family orelse "", wanted.family) or !optionalStringEqual(candidate.postscript_name, wanted.postscript_name) or
            candidate.weight != wanted.weight or candidate.stretch != wanted.stretch or candidate.style != wanted.style or candidate.monospaced != wanted.monospaced)
            return error.WrongIndependentIdentity;
    }
    if (candidateScalar(result) != expected.scalar) return error.WrongIndependentScalar;
}
fn optionalStringEqual(a: ?[]const u8, b: ?[]const u8) bool {
    return if (a) |value| if (b) |other| std.mem.eql(u8, value, other) else false else b == null;
}
fn diagnose(d: *const Descriptor, result: fontz.Resolution, err: anyerror) void {
    std.debug.print("alias failure row={s} err={s} expected_count={} actual_count={} provider={s} shared={} shared_ptr=0x{x} refs={} family={s} opsz={?d}\n", .{ d.label, @errorName(err), d.expected.count, result.candidates.len, @tagName(result.provider), result.shared != null, if (result.shared) |shared| @intFromPtr(shared) else @as(usize, 0), if (result.shared) |shared| shared.refs.load(.acquire) else @as(usize, 0), d.query.family, d.query.opsz });
    for (d.expected.items[0..d.expected.count], 0..) |item, i| std.debug.print(" expected[{}] path={s} face={} named={} provider={s} family={s} ps={?s} weight={}\n", .{ i, item.path, item.face_index, item.named_instance, @tagName(item.provider), item.family, item.postscript_name, item.weight });
    for (result.candidates, 0..) |item, i| std.debug.print(" actual[{}] path={s} face={?} named={} provider={s} family={?s} ps={?s} weight={}\n", .{ i, item.path, item.face_index, item.named_instance, @tagName(item.provider), item.family, item.postscript_name, item.weight });
}
fn validateDescriptor(corpus: *const Corpus, d: *const Descriptor, result: fontz.Resolution) !void {
    validateIdentity(corpus, d.expected, result) catch |err| {
        diagnose(d, result, err);
        return err;
    };
}
fn validateCatalog(io: std.Io, discovery: *fontz.Discovery, corpus: *const Corpus) !void {
    var lease = fontz.metadata_index.acquireRead(io, .{ .roots = discovery.platform.roots, .generic_mappings = discovery.platform.generic_mappings });
    defer lease.deinit();
    const snapshot = lease.snapshot orelse return error.MissingActualCatalog;
    var expected: usize = 0;
    for (corpus.fonts) |font| expected += 1 + font.meta.instances.len;
    if (snapshot.payload.faces.len != expected or snapshot.from_cache) return error.WrongActualAliasCatalog;
    var counts: [5]usize = @splat(0);
    for (snapshot.payload.faces) |face| {
        var found = false;
        for (corpus.fonts, 0..) |font, i| {
            if (std.mem.eql(u8, font.path, face.path)) {
                found = true;
                counts[i] += 1;
                if (face.face_index != 0 or !std.mem.eql(u8, face.family, font.meta.family) or
                    face.opsz_min != font.meta.opsz_min or face.opsz_default != font.meta.opsz_default or face.opsz_max != font.meta.opsz_max) return error.WrongActualAliasIdentity;
                const named = face.named_instance;
                if (named == 0) {
                    if (face.weight != font.meta.weight or !std.mem.eql(u8, face.postscript_name, font.meta.postscript_name)) return error.WrongBaseMetadata;
                } else {
                    const instance = try findInstance(font, named);
                    if (face.weight != instance.weight or face.stretch != instance.stretch or face.style != instance.style or !std.mem.eql(u8, face.postscript_name, instance.postscript_name)) return error.WrongNamedMetadata;
                }
                break;
            }
        }
        if (!found) return error.AmbientCatalogFace;
    }
    for (corpus.fonts, 0..) |font, i| if (counts[i] != 1 + font.meta.instances.len) return error.WrongActualAliasGroup;
}
fn runRow(init: std.process.Init, options: Options, corpus: *const Corpus, spec: Spec) !Row {
    var scratch = std.heap.ArenaAllocator.init(init.gpa);
    defer scratch.deinit();
    const descriptors = try makeDescriptors(scratch.allocator(), corpus, spec);
    {
        var audit = try newDiscovery(init.gpa, corpus);
        defer audit.deinit();
        if (!audit.prewarm()) return error.CatalogPrewarmFailed;
        try validateCatalog(init.io, &audit, corpus);
        for (&descriptors) |*descriptor| {
            var resolution = try audit.resolveQueryWithCoverage(init.gpa, descriptor.query, &descriptor.probes);
            defer resolution.deinit();
            try validateDescriptor(corpus, descriptor, resolution);
        }
        var held = try audit.resolveQueryWithCoverage(init.gpa, descriptors[0].query, &descriptors[0].probes);
        defer held.deinit();
        var hit = try audit.resolveQueryWithCoverage(init.gpa, descriptors[0].query, &descriptors[0].probes);
        if (hit.shared != held.shared or held.shared.?.refs.load(.acquire) != 3) {
            hit.deinit();
            return error.WrongSharedRetain;
        }
        hit.deinit();
        if (held.shared.?.refs.load(.acquire) != 2) return error.WrongSharedRelease;
    }
    var counting = CountingAllocator{ .backing = init.gpa };
    const allocator = counting.allocator();
    var discovery = try newDiscovery(allocator, corpus);
    var alive = true;
    defer if (alive) discovery.deinit();
    if (!discovery.prewarm()) return error.CatalogPrewarmFailed;
    for (corpus.fonts) |font| {
        for (descriptors[0].probes) |probe| {
            _ = try discovery.platform.coversCodepoint(font.path, 0, probe.codepoint);
        }
    }
    for (corpus.fallback_fonts) |font| {
        for (descriptors[0].probes) |probe| _ = try discovery.platform.coversCodepoint(font.path, font.face_index, probe.codepoint);
    }
    const population: usize = if (spec.warm_hit) 1 else 32;
    for (descriptors[0..population]) |*descriptor| {
        var resolution = try discovery.resolveQueryWithCoverage(allocator, descriptor.query, &descriptor.probes);
        defer resolution.deinit();
        try validateDescriptor(corpus, descriptor, resolution);
    }
    if (discovery.stats().cache_entries != population) return error.WrongQueryPopulation;
    const expected = expectedChecksum(&descriptors, spec.warm_hit, options.warmup, options.iterations);
    const expected_warm = expectedChecksum(&descriptors, spec.warm_hit, 0, options.warmup);
    var warm = seed;
    for (0..options.warmup) |i| {
        const d = &descriptors[queryIndex(spec.warm_hit, i)];
        const observed = try queryAndRelease(&discovery, allocator, d);
        mix(&warm, observed.scalar, d.signature);
    }
    if (warm != expected_warm) return error.WrongWarmupChecksum;
    counting.stats.peak_live_bytes = counting.stats.live_bytes;
    const before = try Snapshot.take(&discovery, &counting, corpus, init.gpa);
    errdefer init.gpa.free(before.entry_stamps);
    var checksum_value = seed;
    var minimum: usize = std.math.maxInt(usize);
    var maximum: usize = 0;
    var candidate_sum: u64 = 0;
    const start = std.Io.Clock.awake.now(init.io);
    for (0..options.iterations) |i| {
        const d = &descriptors[queryIndex(spec.warm_hit, options.warmup + i)];
        const observed = try queryAndRelease(&discovery, allocator, d);
        mix(&checksum_value, observed.scalar, d.signature);
        minimum = @min(minimum, observed.count);
        maximum = @max(maximum, observed.count);
        candidate_sum += observed.count;
    }
    const elapsed: u64 = @intCast(start.durationTo(std.Io.Clock.awake.now(init.io)).toNanoseconds());
    std.mem.doNotOptimizeAway(checksum_value);
    const after = try Snapshot.take(&discovery, &counting, corpus, init.gpa);
    errdefer init.gpa.free(after.entry_stamps);
    const delta = statDelta(fontz.DiscoveryStats, before.stats, after.stats);
    const allocation_delta = AllocationDelta.between(before.allocations, after.allocations);
    if (checksum_value != expected or minimum != descriptors[0].expected.count or maximum != descriptors[0].expected.count) return error.WrongTimedCountOrChecksum;
    if (delta.coverage_file_opens != 0 or delta.coverage_read_calls != 0 or delta.coverage_bytes_read != 0 or delta.coverage_cache_misses != 0 or
        delta.coverage_cache_entries != 0 or delta.coverage_cache_bytes != 0 or before.index_generation != after.index_generation or delta.cache_entries != 0 or
        after.query_stamp - before.query_stamp != options.iterations) return error.UnexpectedHotIoOrEpoch;
    if (spec.warm_hit) {
        if (delta.cache_hits != options.iterations or delta.cache_misses != 0 or delta.coverage_cache_hits != 0 or
            after.coverage_stamp != before.coverage_stamp or !stampsEqual(after.entry_stamps, before.entry_stamps) or !allocation_delta.empty()) return error.UnexpectedWarmHitWork;
    } else if (delta.cache_misses != options.iterations or delta.cache_hits != 0) return error.WrongTurnoverStats;
    for (&descriptors) |*descriptor| {
        var resolution = try discovery.resolveQueryWithCoverage(allocator, descriptor.query, &descriptor.probes);
        defer resolution.deinit();
        try validateDescriptor(corpus, descriptor, resolution);
    }
    if (discovery.stats().coverage_file_opens != after.stats.coverage_file_opens or discovery.stats().coverage_read_calls != after.stats.coverage_read_calls or
        discovery.stats().coverage_bytes_read != after.stats.coverage_bytes_read) return error.PostCheckIo;
    discovery.deinit();
    alive = false;
    if (counting.stats.live_bytes != 0) return error.DiscoveryOwnershipLeak;
    var signatures: [descriptor_count]u64 = undefined;
    for (descriptors, &signatures) |d, *s| s.* = d.signature;
    var first_query = descriptors[0].query;
    first_query.family = try init.gpa.dupe(u8, first_query.family);
    errdefer init.gpa.free(first_query.family);
    const expected_candidates = try init.gpa.dupe(CandidateIdentity, descriptors[0].expected.items[0..descriptors[0].expected.count]);
    return .{ .label = spec.label, .source = spec.source, .case = spec.case, .mode = if (spec.warm_hit) "warm-hit" else "turnover33", .expected_candidate_count = descriptors[0].expected.count, .first_expected_candidates = expected_candidates, .actual_candidate_count_min = minimum, .actual_candidate_count_max = maximum, .actual_candidate_count_sum = candidate_sum, .aliases_in_first_physical_face = 1 + corpus.fonts[spec.first_font].meta.instances.len, .named_instance_records = corpus.fonts[spec.first_font].meta.instances.len, .query_population = population, .iterations = options.iterations, .warmup = options.warmup, .elapsed_ns = elapsed, .ns_per_query = @as(f64, @floatFromInt(elapsed)) / @as(f64, @floatFromInt(options.iterations)), .checksum = checksum_value, .expected_checksum = expected, .stats_before = before.stats, .stats_after = after.stats, .stats_delta = delta, .query_stamp_delta = after.query_stamp - before.query_stamp, .coverage_stamp_delta = after.coverage_stamp - before.coverage_stamp, .coverage_entry_stamps_before = before.entry_stamps, .coverage_entry_stamps_after = after.entry_stamps, .index_generation = before.index_generation, .allocator_delta = allocation_delta, .identity_checks_before = descriptor_count, .identity_checks_after = descriptor_count, .first_query = first_query, .first_probes = descriptors[0].probes, .first_expected_path = corpus.fonts[descriptors[0].expected.font_index].path, .first_expected_named_instance = descriptors[0].expected.named_instance, .first_expected_opsz_score = descriptors[0].expected.opsz_score, .all_query_signatures = signatures, .allocator_live_bytes_after_deinit = counting.stats.live_bytes };
}
const Observation = struct { scalar: u64, count: usize };
noinline fn queryAndRelease(discovery: *fontz.Discovery, allocator: std.mem.Allocator, d: *const Descriptor) !Observation {
    asm volatile (""
        :
        : [owner] "r" (discovery),
          [descriptor] "r" (d),
        : .{ .memory = true });
    var result = try discovery.resolveQueryWithCoverage(allocator, d.query, &d.probes);
    if (result.candidates.len != d.expected.count or result.candidates.len > 8 or result.shared == null) {
        diagnose(d, result, error.InvalidTimedResult);
        result.deinit();
        return error.InvalidTimedResult;
    }
    const observed = Observation{ .scalar = candidateScalar(result), .count = result.candidates.len };
    std.mem.doNotOptimizeAway(observed.scalar);
    result.deinit();
    asm volatile (""
        :
        : [owner] "r" (discovery),
        : .{ .memory = true });
    return observed;
}
fn candidateScalar(result: fontz.Resolution) u64 {
    var value: u64 = 0;
    for (result.candidates) |c| {
        const scalar = scalarParts(result.candidates.len, result.provider, c.path.len, if (c.family) |s| s.len else 0, if (c.postscript_name) |s| s.len else 0, c.face_index orelse std.math.maxInt(u32), c.named_instance, c.provider_index, c.weight, c.stretch, c.style, c.monospaced) *% 131 +% @as(u64, @intFromEnum(c.provider));
        value = value *% 131 +% scalar;
    }
    return value;
}
fn identityScalar(count: usize, provider: fontz.Provider, item: CandidateIdentity) u64 {
    return scalarParts(count, provider, item.path.len, item.family.len, if (item.postscript_name) |name| name.len else 0, item.face_index, item.named_instance, item.provider_index, item.weight, item.stretch, item.style, item.monospaced) *% 131 +% @as(u64, @intFromEnum(item.provider));
}
fn stampsEqual(a: []const EntryStamp, b: []const EntryStamp) bool {
    if (a.len != b.len) return false;
    for (a, b) |left, right| if (left.face_index != right.face_index or left.stamp != right.stamp or !std.mem.eql(u8, left.path, right.path)) return false;
    return true;
}
fn scalarParts(count: usize, provider: fontz.Provider, path_len: usize, family_len: usize, name_len: usize, face: u32, named: u16, provider_index: u32, weight: u16, stretch: u16, style: fontz.Style, mono: bool) u64 {
    var value: u64 = @intCast(count);
    inline for (.{ @intFromEnum(provider), path_len, family_len, name_len, face, named, provider_index, weight, stretch, @intFromEnum(style), @intFromBool(mono) }) |n| value = value *% 131 +% @as(u64, @intCast(n));
    return value;
}
fn queryIndex(hit: bool, i: usize) usize {
    return if (hit) 0 else (32 + i) % descriptor_count;
}
fn expectedChecksum(ds: *const [descriptor_count]Descriptor, hit: bool, first: usize, n: usize) u64 {
    var value = seed;
    for (0..n) |i| {
        const d = ds[queryIndex(hit, first + i)];
        mix(&value, d.expected.scalar, d.signature);
    }
    return value;
}
fn mix(value: *u64, observed: u64, salt: u64) void {
    value.* = (value.* ^ observed ^ salt) *% prime;
}
fn requestSignature(request: fontz.Query, probes: []const fontz.CoverageProbe) u64 {
    var value = seed;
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
    value.* = (value.* ^ number) *% prime;
}
fn statDelta(comptime T: type, before: T, after: T) T {
    return switch (@typeInfo(T)) {
        .int, .float => after - before,
        .@"struct" => blk: {
            var out = after;
            inline for (@typeInfo(T).@"struct".fields) |f| @field(out, f.name) = statDelta(f.type, @field(before, f.name), @field(after, f.name));
            break :blk out;
        },
        .bool => after != before,
        else => @compileError("unsupported DiscoveryStats field"),
    };
}
fn statFieldNames() [@typeInfo(fontz.DiscoveryStats).@"struct".fields.len][]const u8 {
    var out: [@typeInfo(fontz.DiscoveryStats).@"struct".fields.len][]const u8 = undefined;
    inline for (@typeInfo(fontz.DiscoveryStats).@"struct".fields, 0..) |f, i| out[i] = f.name;
    return out;
}
fn extraWorkFields() bool {
    inline for (@typeInfo(fontz.DiscoveryStats).@"struct".fields) |f| {
        if (std.mem.indexOf(u8, f.name, "work") != null or std.mem.indexOf(u8, f.name, "memo") != null) return true;
    }
    return false;
}
fn sha256(bytes: []const u8) [64]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}
fn parseOptions(init: std.process.Init) !Options {
    var args = try std.process.Args.Iterator.initAllocator(init.minimal.args, init.gpa);
    defer args.deinit();
    _ = args.next();
    var options = Options{};
    errdefer if (options.json_path) |p| init.gpa.free(p);
    while (args.next()) |arg| {
        if (std.mem.startsWith(u8, arg, "--iterations=")) options.iterations = try std.fmt.parseInt(usize, arg[13..], 10) else if (std.mem.startsWith(u8, arg, "--warmup=")) options.warmup = try std.fmt.parseInt(usize, arg[9..], 10) else if (std.mem.eql(u8, arg, "--smoke")) {
            options.iterations = 8;
            options.warmup = 33;
        } else if (std.mem.eql(u8, arg, "--portable")) options.portable = true else if (std.mem.startsWith(u8, arg, "--json=")) {
            if (options.json_path) |p| init.gpa.free(p);
            options.json_path = null;
            options.json_path = try init.gpa.dupe(u8, arg[7..]);
        } else return error.InvalidArguments;
    }
    if (options.iterations == 0 or options.iterations > 10_000_000 or options.warmup > 10_000_000) return error.InvalidArguments;
    return options;
}
const Table = struct { tag: [4]u8, bytes: []const u8 };

/// Complete the existing metadata fixture with a small valid TrueType font.
/// The fvar axes also have real name records and an empty legal gvar table.
fn buildLegalFont(allocator: std.mem.Allocator, options: test_font.TestFontOptions) ![]u8 {
    const metadata = try test_font.buildTestFont(allocator, options);
    defer allocator.free(metadata);
    var tables: std.ArrayList(Table) = .empty;
    defer tables.deinit(allocator);
    const original_count = std.mem.readInt(u16, metadata[4..6], .big);
    var owned_name: ?[]u8 = null;
    defer if (owned_name) |bytes| allocator.free(bytes);
    for (0..original_count) |i| {
        const record = metadata[12 + i * 16 ..][0..16];
        const offset = std.mem.readInt(u32, record[8..12], .big);
        const len = std.mem.readInt(u32, record[12..16], .big);
        var bytes: []const u8 = metadata[offset..][0..len];
        if (std.mem.eql(u8, record[0..4], "post") or std.mem.eql(u8, record[0..4], "cmap") or std.mem.eql(u8, record[0..4], "maxp")) continue;
        if (std.mem.eql(u8, record[0..4], "name")) {
            owned_name = try addAxisNames(allocator, bytes);
            bytes = owned_name.?;
        } else if (std.mem.eql(u8, record[0..4], "fvar")) {
            const writable = metadata[offset..][0..len];
            std.mem.writeInt(u16, writable[6..8], 2, .big);
            std.mem.writeInt(i32, writable[24..28], @as(i32, options.weight) * 65536, .big);
            std.mem.writeInt(u16, writable[34..36], 0x3ffe, .big);
            std.mem.writeInt(u16, writable[54..56], 0x3fff, .big);
        }
        try tables.append(allocator, .{ .tag = record[0..4].*, .bytes = bytes });
    }
    var head = [_]u8{0} ** 54;
    std.mem.writeInt(u32, head[0..4], 0x00010000, .big);
    std.mem.writeInt(u32, head[4..8], 0x00010000, .big);
    std.mem.writeInt(u32, head[12..16], 0x5f0f3cf5, .big);
    std.mem.writeInt(u16, head[18..20], 1000, .big);
    std.mem.writeInt(u16, head[46..48], 8, .big);
    std.mem.writeInt(i16, head[48..50], 2, .big);
    var hhea = [_]u8{0} ** 36;
    std.mem.writeInt(u32, hhea[0..4], 0x00010000, .big);
    std.mem.writeInt(i16, hhea[4..6], 800, .big);
    std.mem.writeInt(i16, hhea[6..8], -200, .big);
    std.mem.writeInt(u16, hhea[10..12], 500, .big);
    std.mem.writeInt(i16, hhea[18..20], 1, .big);
    std.mem.writeInt(u16, hhea[34..36], 2, .big);
    var hmtx = [_]u8{0} ** 8;
    std.mem.writeInt(u16, hmtx[0..2], 500, .big);
    std.mem.writeInt(u16, hmtx[4..6], 500, .big);
    var maxp = [_]u8{0} ** 32;
    std.mem.writeInt(u32, maxp[0..4], 0x00010000, .big);
    std.mem.writeInt(u16, maxp[4..6], 2, .big);
    std.mem.writeInt(u16, maxp[14..16], 2, .big);
    const glyf = [_]u8{0} ** 24;
    const loca = [_]u8{ 0, 0, 0, 6, 0, 12 };
    var post = [_]u8{0} ** 32;
    std.mem.writeInt(u32, post[0..4], 0x00030000, .big);
    const cmap_bytes = options.cmap orelse return error.MissingFixtureCmap;
    var gvar = [_]u8{0} ** 26;
    std.mem.writeInt(u16, gvar[0..2], 1, .big);
    std.mem.writeInt(u16, gvar[4..6], 2, .big);
    std.mem.writeInt(u32, gvar[8..12], 26, .big);
    std.mem.writeInt(u16, gvar[12..14], 2, .big);
    std.mem.writeInt(u32, gvar[16..20], 26, .big);
    try tables.appendSlice(allocator, &.{
        .{ .tag = "head".*, .bytes = &head }, .{ .tag = "hhea".*, .bytes = &hhea },
        .{ .tag = "hmtx".*, .bytes = &hmtx }, .{ .tag = "maxp".*, .bytes = &maxp },
        .{ .tag = "glyf".*, .bytes = &glyf }, .{ .tag = "loca".*, .bytes = &loca },
        .{ .tag = "post".*, .bytes = &post }, .{ .tag = "cmap".*, .bytes = cmap_bytes },
    });
    if (options.opsz != null or options.instances.len != 0) try tables.append(allocator, .{ .tag = "gvar".*, .bytes = &gvar });
    std.mem.sort(Table, tables.items, {}, struct {
        fn less(_: void, a: Table, b: Table) bool {
            return std.mem.order(u8, &a.tag, &b.tag) == .lt;
        }
    }.less);
    var total: usize = 12 + tables.items.len * 16;
    for (tables.items) |table| total += std.mem.alignForward(usize, table.bytes.len, 4);
    const bytes = try allocator.alloc(u8, total);
    @memset(bytes, 0);
    std.mem.writeInt(u32, bytes[0..4], 0x00010000, .big);
    const count: u16 = @intCast(tables.items.len);
    const power = std.math.floorPowerOfTwo(u16, count);
    std.mem.writeInt(u16, bytes[4..6], count, .big);
    std.mem.writeInt(u16, bytes[6..8], power * 16, .big);
    std.mem.writeInt(u16, bytes[8..10], std.math.log2_int(u16, power), .big);
    std.mem.writeInt(u16, bytes[10..12], count * 16 - power * 16, .big);
    var offset: usize = 12 + tables.items.len * 16;
    var head_offset: usize = 0;
    for (tables.items, 0..) |table, i| {
        const record = bytes[12 + i * 16 ..][0..16];
        @memcpy(record[0..4], &table.tag);
        @memcpy(bytes[offset..][0..table.bytes.len], table.bytes);
        const padded = std.mem.alignForward(usize, table.bytes.len, 4);
        std.mem.writeInt(u32, record[4..8], checksum(bytes[offset..][0..padded]), .big);
        std.mem.writeInt(u32, record[8..12], @intCast(offset), .big);
        std.mem.writeInt(u32, record[12..16], @intCast(table.bytes.len), .big);
        if (std.mem.eql(u8, &table.tag, "head")) head_offset = offset;
        offset += padded;
    }
    std.mem.writeInt(u32, bytes[head_offset + 8 ..][0..4], 0xb1b0afba -% checksum(bytes), .big);
    return bytes;
}

fn checksum(bytes: []const u8) u32 {
    var sum: u32 = 0;
    var i: usize = 0;
    while (i < bytes.len) : (i += 4) sum +%= std.mem.readInt(u32, bytes[i..][0..4], .big);
    return sum;
}

fn addAxisNames(allocator: std.mem.Allocator, original: []const u8) ![]u8 {
    const names = [_][]const u8{ "Weight", "Optical Size" };
    const count = std.mem.readInt(u16, original[2..4], .big);
    const old_offset = std.mem.readInt(u16, original[4..6], .big);
    const new_offset = old_offset + 24;
    const bytes = try allocator.alloc(u8, original.len + 24 + (names[0].len + names[1].len) * 2);
    @memset(bytes, 0);
    @memcpy(bytes[0..old_offset], original[0..old_offset]);
    @memcpy(bytes[new_offset..][0 .. original.len - old_offset], original[old_offset..]);
    std.mem.writeInt(u16, bytes[2..4], count + 2, .big);
    std.mem.writeInt(u16, bytes[4..6], new_offset, .big);
    var string_offset: usize = original.len - old_offset;
    for (names, 0..) |name, i| {
        const record = bytes[6 + (@as(usize, count) + i) * 12 ..][0..12];
        std.mem.writeInt(u16, record[0..2], 3, .big);
        std.mem.writeInt(u16, record[2..4], 1, .big);
        std.mem.writeInt(u16, record[4..6], 0x0409, .big);
        std.mem.writeInt(u16, record[6..8], @intCast(0x3ffe + i), .big);
        std.mem.writeInt(u16, record[8..10], @intCast(name.len * 2), .big);
        std.mem.writeInt(u16, record[10..12], @intCast(string_offset), .big);
        for (name, 0..) |character, j| std.mem.writeInt(u16, bytes[new_offset + string_offset + j * 2 ..][0..2], character, .big);
        string_offset += name.len * 2;
    }
    return bytes;
}
