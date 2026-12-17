const std = @import("std");
const matching = @import("metadata/matching.zig");
const types = @import("types.zig");

const default_iterations: usize = 100_000;
const face_count = 512;

const Face = struct {
    id: u32,
    stretch: u16,
    style: types.Style,
    weight: u16,
    opsz_min: ?f32 = null,
    opsz_max: ?f32 = null,
    opsz_default: ?f32 = null,
};

const RejectPreferredFilter = struct {
    pub fn accept(_: *const RejectPreferredFilter, face: *const Face) !bool {
        return face.id != 0;
    }
};

const Options = struct {
    iterations: usize = default_iterations,
    scale_divisor: usize = 1,
    json_path: ?[]const u8 = null,
    expect_checksum: ?u64 = null,

    fn scaledIterations(self: Options) usize {
        return @max(@as(usize, 1), self.iterations / @max(self.scale_divisor, 1));
    }
};

const BenchReport = struct {
    iterations: usize,
    face_count: usize,
    best_ns_per_iter: f64,
    filtered_ns_per_iter: f64,
    checksum: u64,
    quality_passed: bool,
    passed: bool,
};

const queries = [_]types.Query{
    .{ .family = "bench", .weight = 400, .stretch = 100, .style = .normal },
    .{ .family = "bench", .weight = 500, .stretch = 87, .style = .italic, .opsz = 14 },
    .{ .family = "bench", .weight = 700, .stretch = 125, .style = .oblique },
    .{ .family = "bench", .weight = 300, .stretch = 100, .style = .normal, .opsz = 20 },
};

pub fn main(init: std.process.Init) !void {
    const options = try parseOptions(init);
    const allocator = init.gpa;
    const iterations = options.scaledIterations();
    var faces: [face_count]Face = undefined;
    const stretches = [_]u16{ 75, 100, 112, 125 };
    const styles = [_]types.Style{ .normal, .italic, .oblique };
    for (&faces, 0..) |*face, index| {
        face.* = .{
            .id = @intCast(index),
            .stretch = if (index == 0) 100 else stretches[index % stretches.len],
            .style = if (index == 0) .normal else styles[(index / 4) % styles.len],
            .weight = if (index == 0) 400 else @intCast(100 + ((index * 37) % 9) * 100),
            .opsz_min = if (index % 5 == 0) 8 else null,
            .opsz_max = if (index % 5 == 0) 24 else null,
            .opsz_default = if (index % 5 == 0) 12 else null,
        };
    }
    var indices: [face_count]u32 = undefined;
    for (&indices, 0..) |*index, slot| index.* = @intCast(slot);
    const filter = RejectPreferredFilter{};

    var checksum: u64 = 0;
    const best_start = std.Io.Clock.awake.now(init.io);
    for (0..iterations) |iteration| {
        const result = matching.selectBestFace(Face, &faces, &indices, queries[iteration % queries.len]);
        mix(&checksum, if (result) |face| face.id else std.math.maxInt(u32));
    }
    const best_ns: u64 = @intCast(best_start.durationTo(std.Io.Clock.awake.now(init.io)).toNanoseconds());

    const filtered_start = std.Io.Clock.awake.now(init.io);
    for (0..iterations) |_| {
        const result = try matching.selectFiltered(Face, allocator, &faces, &indices, queries[0], filter);
        mix(&checksum, if (result) |face| face.id else std.math.maxInt(u32));
    }
    const filtered_ns: u64 = @intCast(filtered_start.durationTo(std.Io.Clock.awake.now(init.io)).toNanoseconds());

    const checksum_passed = if (options.expect_checksum) |expected| checksum == expected else true;
    const report = BenchReport{
        .iterations = iterations,
        .face_count = face_count,
        .best_ns_per_iter = @as(f64, @floatFromInt(best_ns)) / @as(f64, @floatFromInt(iterations)),
        .filtered_ns_per_iter = @as(f64, @floatFromInt(filtered_ns)) / @as(f64, @floatFromInt(iterations)),
        .checksum = checksum,
        .quality_passed = iterations > 0 and checksum != 0,
        .passed = checksum_passed,
    };
    try printReport(init.io, report);
    if (options.json_path) |path| try writeJsonReport(init.gpa, init.io, path, report);
    if (!report.passed) return error.FontzMatchingBenchChecksumMismatch;
}

fn mix(checksum: *u64, value: u32) void {
    checksum.* = checksum.* *% 0x9e3779b97f4a7c15 ^ @as(u64, value);
}

fn parseOptions(init: std.process.Init) !Options {
    var args = try std.process.Args.Iterator.initAllocator(init.minimal.args, init.gpa);
    defer args.deinit();
    var argv = std.ArrayList([]const u8).empty;
    defer argv.deinit(init.gpa);
    while (args.next()) |arg| try argv.append(init.gpa, arg);
    return parseOptionsFromArgs(argv.items);
}

fn parseOptionsFromArgs(args: []const []const u8) !Options {
    var options = Options{};
    var i: usize = if (args.len > 0 and !std.mem.startsWith(u8, args[0], "--")) 1 else 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.startsWith(u8, arg, "--iterations=")) options.iterations = try std.fmt.parseInt(usize, arg["--iterations=".len..], 10) else if (std.mem.startsWith(u8, arg, "--scale-divisor=")) options.scale_divisor = try std.fmt.parseInt(usize, arg["--scale-divisor=".len..], 10) else if (std.mem.startsWith(u8, arg, "--json=")) options.json_path = arg["--json=".len..] else if (std.mem.startsWith(u8, arg, "--expect-checksum=")) options.expect_checksum = try std.fmt.parseInt(u64, arg["--expect-checksum=".len..], 10) else return error.InvalidArgument;
    }
    if (options.iterations == 0 or options.scale_divisor == 0) return error.InvalidArguments;
    return options;
}

fn printReport(io: std.Io, report: BenchReport) !void {
    var buffer: [1024]u8 = undefined;
    var stdout_file_writer: std.Io.File.Writer = .init(.stdout(), io, &buffer);
    const stdout = &stdout_file_writer.interface;
    try stdout.print("fontz matching bench: iterations={d} faces={d} best_ns_per_iter={d:.3} filtered_ns_per_iter={d:.3} checksum={d}\n", .{ report.iterations, report.face_count, report.best_ns_per_iter, report.filtered_ns_per_iter, report.checksum });
    try stdout.flush();
}

fn writeJsonReport(allocator: std.mem.Allocator, io: std.Io, path: []const u8, report: BenchReport) !void {
    const json = try std.json.Stringify.valueAlloc(allocator, report, .{ .whitespace = .indent_2 });
    defer allocator.free(json);
    if (std.mem.lastIndexOfScalar(u8, path, '/')) |slash| {
        if (slash > 0 and !std.fs.path.isAbsolute(path)) try std.Io.Dir.cwd().createDirPath(io, path[0..slash]);
    }
    var file = try std.Io.Dir.cwd().createFile(io, path, .{ .truncate = true });
    defer file.close(io);
    try file.writeStreamingAll(io, json);
}
