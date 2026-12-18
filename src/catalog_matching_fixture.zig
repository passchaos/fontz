//! SHA-addressed, reusable on-disk SFNT input for the catalog API benchmark.
//! These fonts contain a real .notdef glyph, metrics, cmap, and checksummed
//! tables. They are parsed by the production scanner, never injected as Face.
const std = @import("std");
const test_font = @import("metadata/test_font.zig");
const named_a = [_]test_font.TestInstance{.{ .subfamily = "Semibold", .postscript_name = "CatalogBench-Semibold", .weight = 600 }};
const named_b = [_]test_font.TestInstance{.{ .subfamily = "Bold", .postscript_name = "CatalogBench-Bold", .weight = 700 }};

pub const Spec = struct {
    name: []const u8,
    faces: usize,
    mixed_hidden: bool = false,
    named_ttc: bool = false,

    pub fn fileCount(self: Spec) usize {
        return if (self.named_ttc) 1 else self.faces;
    }

    pub fn visibleCount(self: Spec) usize {
        return if (self.mixed_hidden) self.faces - self.faces / 4 else self.faces;
    }

    pub fn hidden(self: Spec, slot: usize) bool {
        return self.mixed_hidden and slot % 4 == 1;
    }

    pub fn preferredSlot(self: Spec) usize {
        return if (self.named_ttc) 3 else 0;
    }
};

pub const Corpus = struct {
    root: []const u8,
    sha256: [64]u8,
    bytes: usize,
    files_created: usize,
};

pub fn relativePath(buffer: []u8, spec: Spec, slot: usize) ![]const u8 {
    if (spec.named_ttc) return "catalog.ttc";
    return std.fmt.bufPrint(buffer, "face-{d:0>4}.ttf", .{slot});
}

pub fn fontOptions(spec: Spec, slot: usize) test_font.TestFontOptions {
    return .{
        .family = if (spec.hidden(slot)) ".Catalog Bench" else "Catalog Bench",
        .full_name = "Catalog Bench Regular",
        .postscript_name = if (spec.named_ttc and slot == 1) "CatalogBench-Medium" else "CatalogBench-Regular",
        .weight = if (spec.named_ttc and slot == 1) 500 else 400,
        .opsz = .{ .min = 8, .default = if (slot == 0 or spec.named_ttc) 20 else 12, .max = 72 },
        .instances = if (spec.named_ttc) (if (slot == 0) &named_a else &named_b) else &.{},
    };
}

/// All setup, byte verification, and hashing happens before catalog timing.
/// A completed corpus is reused without opening any font for writing. A bad
/// existing byte is an error rather than an excuse to rewrite A/B inputs.
pub fn prepare(allocator: std.mem.Allocator, io: std.Io, spec: Spec) !Corpus {
    var variants: [3][]const u8 = undefined;
    var variant_count: usize = 0;
    defer for (variants[0..variant_count]) |bytes| allocator.free(bytes);
    if (spec.named_ttc) {
        const a = try buildFont(allocator, fontOptions(spec, 0));
        defer allocator.free(a);
        const b = try buildFont(allocator, fontOptions(spec, 1));
        defer allocator.free(b);
        const collection = try test_font.buildTestCollection(allocator, &.{ a, b });
        // TTC uses table checksums; each member's whole-font adjustment is
        // undefined and must be zero, rather than its standalone adjustment.
        for (0..2) |i| {
            const offset = std.mem.readInt(u32, collection[12 + i * 4 ..][0..4], .big);
            const count = std.mem.readInt(u16, collection[offset + 4 ..][0..2], .big);
            for (0..count) |j| {
                const record = collection[offset + 12 + j * 16 ..][0..16];
                if (std.mem.eql(u8, record[0..4], "head")) {
                    const head_offset = std.mem.readInt(u32, record[8..12], .big);
                    @memset(collection[head_offset + 8 ..][0..4], 0);
                }
            }
        }
        variants[0] = collection;
        variant_count = 1;
    } else {
        variants[0] = try buildFont(allocator, fontOptions(spec, 0));
        variant_count = 1;
        variants[1] = try buildFont(allocator, fontOptions(spec, 2));
        variant_count = 2;
        if (spec.mixed_hidden) {
            variants[2] = try buildFont(allocator, fontOptions(spec, 1));
            variant_count = 3;
        }
    }

    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    hash.update("fontz-catalog-sfnt-corpus-v1\x00");
    var total_bytes: usize = 0;
    for (0..spec.fileCount()) |slot| {
        var name_buffer: [32]u8 = undefined;
        const name = try relativePath(&name_buffer, spec, slot);
        const bytes = variants[variantIndex(spec, slot)];
        hash.update(name);
        hash.update("\x00");
        hash.update(bytes);
        total_bytes += bytes.len;
    }
    var digest: [32]u8 = undefined;
    hash.final(&digest);
    const hex = std.fmt.bytesToHex(digest, .lower);
    const root = try std.fmt.allocPrint(allocator, "/tmp/fontz-catalog-matching-v1-{s}", .{hex});
    try std.Io.Dir.cwd().createDirPath(io, root);
    var dir = try std.Io.Dir.openDirAbsolute(io, root, .{ .iterate = true });
    defer dir.close(io);
    var created: usize = 0;
    for (0..spec.fileCount()) |slot| {
        var name_buffer: [32]u8 = undefined;
        const name = try relativePath(&name_buffer, spec, slot);
        const expected = variants[variantIndex(spec, slot)];
        const actual = dir.readFileAlloc(io, name, allocator, .limited(expected.len + 1)) catch |err| switch (err) {
            error.FileNotFound => blk: {
                var file = try dir.createFile(io, name, .{ .exclusive = true });
                defer file.close(io);
                try file.writeStreamingAll(io, expected);
                created += 1;
                break :blk try dir.readFileAlloc(io, name, allocator, .limited(expected.len + 1));
            },
            else => return err,
        };
        defer allocator.free(actual);
        if (!std.mem.eql(u8, expected, actual)) return error.CorpusBytesChanged;
    }
    var iterator = dir.iterate();
    var entries: usize = 0;
    while (try iterator.next(io)) |entry| {
        if (entry.kind != .file) return error.UnexpectedCorpusEntry;
        entries += 1;
    }
    if (entries != spec.fileCount()) return error.UnexpectedCorpusEntry;
    return .{ .root = root, .sha256 = hex, .bytes = total_bytes, .files_created = created };
}

fn variantIndex(spec: Spec, slot: usize) usize {
    if (spec.named_ttc or slot == 0) return 0;
    return if (spec.hidden(slot)) 2 else 1;
}

const Table = struct { tag: [4]u8, bytes: []const u8 };

/// Complete the existing metadata fixture with a small valid TrueType font.
/// The fvar axes also have real name records and an empty legal gvar table.
fn buildFont(allocator: std.mem.Allocator, options: test_font.TestFontOptions) ![]u8 {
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
        if (std.mem.eql(u8, record[0..4], "post")) continue;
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
    std.mem.writeInt(u16, hhea[34..36], 1, .big);
    var hmtx = [_]u8{0} ** 4;
    std.mem.writeInt(u16, hmtx[0..2], 500, .big);
    var maxp = [_]u8{0} ** 32;
    std.mem.writeInt(u32, maxp[0..4], 0x00010000, .big);
    std.mem.writeInt(u16, maxp[4..6], 1, .big);
    std.mem.writeInt(u16, maxp[14..16], 2, .big);
    const glyf = [_]u8{0} ** 12;
    const loca = [_]u8{ 0, 0, 0, 6 };
    var post = [_]u8{0} ** 32;
    std.mem.writeInt(u32, post[0..4], 0x00030000, .big);
    var cmap = [_]u8{0} ** 36;
    std.mem.writeInt(u16, cmap[2..4], 1, .big);
    std.mem.writeInt(u16, cmap[4..6], 3, .big);
    std.mem.writeInt(u16, cmap[6..8], 1, .big);
    std.mem.writeInt(u32, cmap[8..12], 12, .big);
    const format4 = cmap[12..];
    std.mem.writeInt(u16, format4[0..2], 4, .big);
    std.mem.writeInt(u16, format4[2..4], 24, .big);
    std.mem.writeInt(u16, format4[6..8], 2, .big);
    std.mem.writeInt(u16, format4[8..10], 2, .big);
    std.mem.writeInt(u16, format4[14..16], 0xffff, .big);
    std.mem.writeInt(u16, format4[18..20], 0xffff, .big);
    std.mem.writeInt(u16, format4[20..22], 1, .big);
    var gvar = [_]u8{0} ** 24;
    std.mem.writeInt(u16, gvar[0..2], 1, .big);
    std.mem.writeInt(u16, gvar[4..6], 2, .big);
    std.mem.writeInt(u32, gvar[8..12], 24, .big);
    std.mem.writeInt(u16, gvar[12..14], 1, .big);
    std.mem.writeInt(u32, gvar[16..20], 24, .big);
    try tables.appendSlice(allocator, &.{
        .{ .tag = "head".*, .bytes = &head }, .{ .tag = "hhea".*, .bytes = &hhea },
        .{ .tag = "hmtx".*, .bytes = &hmtx }, .{ .tag = "maxp".*, .bytes = &maxp },
        .{ .tag = "glyf".*, .bytes = &glyf }, .{ .tag = "loca".*, .bytes = &loca },
        .{ .tag = "post".*, .bytes = &post }, .{ .tag = "cmap".*, .bytes = &cmap },
        .{ .tag = "gvar".*, .bytes = &gvar },
    });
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
