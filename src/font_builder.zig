//! Build TrueType fonts programmatically: define glyph outlines in code,
//! use them directly in CPUI, or export a standard .ttf file.
//! Pure Zig, zero C dependencies - the written TTF loads in CPUI's parser
//! and in external rasterizers (FreeType, etc.).
const std = @import("std");
const text_mod = @import("text.zig");

/// A TrueType outline point in font units (y up, origin at baseline).
/// Consecutive on_curve points form a line; an off_curve point is a quadratic
/// Bezier control point (TrueType's native curve representation).
pub const Point = struct {
    x: i16,
    y: i16,
    on_curve: bool = true,
};

const Glyph = struct {
    codepoint: u21,
    advance: u16,
    lsb: i16,
    points: []Point,
    end_pts: []u16,

    fn deinit(self: *Glyph, alloc: std.mem.Allocator) void {
        alloc.free(self.points);
        alloc.free(self.end_pts);
    }
};

pub const FontBuilder = struct {
    alloc: std.mem.Allocator,
    units_per_em: u16 = 1000,
    ascent: i16 = 800,
    descent: i16 = -200,
    line_gap: i16 = 0,
    glyphs: std.ArrayListUnmanaged(Glyph) = .empty,

    pub fn init(alloc: std.mem.Allocator) FontBuilder {
        return .{ .alloc = alloc };
    }

    pub fn deinit(self: *FontBuilder) void {
        for (self.glyphs.items) |*g| g.deinit(self.alloc);
        self.glyphs.deinit(self.alloc);
    }

    /// Register one glyph. `contours` is a list of closed contours; each
    /// contour's points are copied, so temporary arrays can be reused.
    pub fn addGlyph(self: *FontBuilder, codepoint: u21, advance: u16, contours: []const []const Point) !void {
        var pts = std.ArrayListUnmanaged(Point).empty;
        errdefer pts.deinit(self.alloc);
        var ends = std.ArrayListUnmanaged(u16).empty;
        errdefer ends.deinit(self.alloc);
        var total: usize = 0;
        for (contours) |c| {
            if (c.len == 0) continue;
            total += c.len;
            if (total > 65535) return error.TooManyPoints;
            try pts.appendSlice(self.alloc, c);
            try ends.append(self.alloc, @intCast(total - 1));
        }
        var xmin: i16 = 0;
        if (pts.items.len > 0) {
            xmin = pts.items[0].x;
            for (pts.items[1..]) |p| xmin = @min(xmin, p.x);
        }
        try self.glyphs.append(self.alloc, .{
            .codepoint = codepoint,
            .advance = advance,
            .lsb = xmin,
            .points = try pts.toOwnedSlice(self.alloc),
            .end_pts = try ends.toOwnedSlice(self.alloc),
        });
    }

    /// Convenience: a rectangular glyph (useful for block / pixel fonts).
    pub fn addBoxGlyph(self: *FontBuilder, codepoint: u21, advance: u16, x0: i16, y0: i16, x1: i16, y1: i16) !void {
        const contour = [_]Point{
            .{ .x = x0, .y = y0 },
            .{ .x = x1, .y = y0 },
            .{ .x = x1, .y = y1 },
            .{ .x = x0, .y = y1 },
        };
        const contours = [_][]const Point{&contour};
        return self.addGlyph(codepoint, advance, &contours);
    }

    /// Build the complete .ttf byte buffer. Caller owns the returned slice.
    pub fn fontBytes(self: *FontBuilder) ![]u8 {
        const glyphs = try self.alloc.dupe(Glyph, self.glyphs.items);
        defer self.alloc.free(glyphs);
        var si: usize = 1;
        while (si < glyphs.len) : (si += 1) {
            const key = glyphs[si];
            var j = si;
            while (j > 0 and glyphs[j - 1].codepoint > key.codepoint) : (j -= 1) {
                glyphs[j] = glyphs[j - 1];
            }
            glyphs[j] = key;
        }
        for (glyphs, 0..) |g, i| {
            if (i > 0 and g.codepoint == glyphs[i - 1].codepoint) return error.DuplicateGlyph;
            if (g.codepoint > 0xffff) return error.CodepointOutOfRange;
        }
        const num_glyphs: u16 = @intCast(glyphs.len + 1); // gid 0 = .notdef

        // ---- glyf + loca (long offsets) ----
        var glyf = std.ArrayListUnmanaged(u8).empty;
        defer glyf.deinit(self.alloc);
        var loca = std.ArrayListUnmanaged(u32).empty;
        defer loca.deinit(self.alloc);
        try loca.append(self.alloc, 0); // .notdef starts at 0 (empty)

        var bbox = Box{ .x0 = 0, .y0 = 0, .x1 = 0, .y1 = 0 };
        var max_points: u16 = 0;
        var max_contours: u16 = 0;
        var advance_max: u16 = @divTrunc(self.units_per_em, 2);
        var min_lsb: i16 = 0;
        var min_rsb: i16 = 0;
        var x_max_extent: i16 = 0;

        for (glyphs) |g| {
            try loca.append(self.alloc, @intCast(glyf.items.len)); // this glyph's start
            advance_max = @max(advance_max, g.advance);
            min_lsb = @min(min_lsb, g.lsb);
            if (g.points.len > 0) {
                const gb = boxOf(g.points);
                bbox = boxUnion(bbox, gb);
                max_points = @max(max_points, @as(u16, @intCast(g.points.len)));
                max_contours = @max(max_contours, @as(u16, @intCast(g.end_pts.len)));
                const rsb: i16 = @intCast(@as(i32, g.advance) - gb.x1);
                min_rsb = @min(min_rsb, rsb);
                x_max_extent = @max(x_max_extent, gb.x1);
            }
            try appendSimpleGlyph(self.alloc, &glyf, g);
            while (glyf.items.len % 4 != 0) try glyf.append(self.alloc, 0);
        }
        try loca.append(self.alloc, @intCast(glyf.items.len)); // final end offset

        const loca_bytes = try allocU32Array(self.alloc, loca.items);
        defer self.alloc.free(loca_bytes);

        // ---- hmtx ----
        var hmtx = std.ArrayListUnmanaged(u8).empty;
        defer hmtx.deinit(self.alloc);
        try appendU16(&hmtx, self.alloc, @divTrunc(self.units_per_em, 2)); // .notdef
        try appendI16(&hmtx, self.alloc, 0);
        for (glyphs) |g| {
            try appendU16(&hmtx, self.alloc, g.advance);
            try appendI16(&hmtx, self.alloc, g.lsb);
        }

        // ---- cmap (format 4, one segment per codepoint) ----
        const cmap = try buildCmap(self.alloc, glyphs);
        defer self.alloc.free(cmap);

        // ---- head (54 bytes) ----
        var head: [54]u8 = @splat(@as(u8, 0));
        writeU32(head[0..4], 0x00010000); // version
        writeU32(head[4..8], 0x00010000); // fontRevision
        writeU32(head[8..12], 0); // checkSumAdjustment (patched later)
        writeU32(head[12..16], 0x5f0f3cf5); // magicNumber
        writeU16(head[16..18], 0x000b); // flags
        writeU16(head[18..20], self.units_per_em);
        writeI16(head[36..38], bbox.x0);
        writeI16(head[38..40], bbox.y0);
        writeI16(head[40..42], bbox.x1);
        writeI16(head[42..44], bbox.y1);
        writeU16(head[44..46], 0); // macStyle
        writeU16(head[46..48], 8); // lowestRecPPEM
        writeI16(head[48..50], 2); // fontDirectionHint
        writeI16(head[50..52], 1); // indexToLocFormat: long offsets
        writeI16(head[52..54], 0); // glyphDataFormat

        // ---- hhea (36 bytes) ----
        var hhea: [36]u8 = @splat(@as(u8, 0));
        writeU32(hhea[0..4], 0x00010000);
        writeI16(hhea[4..6], self.ascent);
        writeI16(hhea[6..8], self.descent);
        writeI16(hhea[8..10], self.line_gap);
        writeU16(hhea[10..12], advance_max);
        writeI16(hhea[12..14], min_lsb);
        writeI16(hhea[14..16], min_rsb);
        writeI16(hhea[16..18], x_max_extent);
        writeI16(hhea[18..20], 1); // caretSlopeRise
        writeI16(hhea[20..22], 0); // caretSlopeRun
        writeI16(hhea[22..24], 0); // caretOffset
        writeU16(hhea[34..36], num_glyphs); // numberOfHMetrics

        // ---- maxp (32 bytes, version 1.0) ----
        var maxp: [32]u8 = @splat(@as(u8, 0));
        writeU32(maxp[0..4], 0x00010000);
        writeU16(maxp[4..6], num_glyphs);
        writeU16(maxp[6..8], max_points);
        writeU16(maxp[8..10], max_contours);
        writeU16(maxp[10..12], 0); // maxCompositePoints
        writeU16(maxp[12..14], 0); // maxCompositeContours
        writeU16(maxp[14..16], 2); // maxZones

        // ---- post (version 3.0, no glyph names) & name (empty) ----
        var post: [32]u8 = @splat(@as(u8, 0));
        writeU32(post[0..4], 0x00030000);
        const name = [_]u8{ 0, 0, 0, 0, 0, 0 };

        const tables = [_]Tbl{
            .{ .tag = "cmap", .bytes = cmap },
            .{ .tag = "glyf", .bytes = glyf.items },
            .{ .tag = "head", .bytes = &head },
            .{ .tag = "hhea", .bytes = &hhea },
            .{ .tag = "hmtx", .bytes = hmtx.items },
            .{ .tag = "loca", .bytes = loca_bytes },
            .{ .tag = "maxp", .bytes = &maxp },
            .{ .tag = "name", .bytes = &name },
            .{ .tag = "post", .bytes = &post },
        };
        return assemble(self.alloc, &tables);
    }

    /// Build the font and write it as a standard .ttf file (Unicode path).
    pub fn writeTtf(self: *FontBuilder, path: []const u8) !void {
        const bytes = try self.fontBytes();
        defer self.alloc.free(bytes);
        const wp = try std.unicode.utf8ToUtf16LeAllocZ(self.alloc, path);
        defer self.alloc.free(wp);
        const h = CreateFileW(wp.ptr, 0x40000000, 0, null, 2, 0x80, null); // GENERIC_WRITE, CREATE_ALWAYS
        if (h == null or @intFromPtr(h.?) == ~@as(usize, 0)) return error.CreateFileFailed;
        defer _ = CloseHandle(h);
        var written: u32 = 0;
        if (WriteFile(h, bytes.ptr, @intCast(bytes.len), &written, null) == 0 or written != bytes.len) {
            return error.WriteFailed;
        }
    }

    /// Build an in-memory TrueTypeFont ready for `Text.setFontBytes` or direct
    /// rasterization. The returned font owns the TTF bytes.
    pub fn toFont(self: *FontBuilder) !text_mod.TrueTypeFont {
        const bytes = try self.fontBytes();
        return text_mod.TrueTypeFont.parse(self.alloc, bytes);
    }
};

const Tbl = struct { tag: *const [4]u8, bytes: []const u8 };
const Box = struct { x0: i16, y0: i16, x1: i16, y1: i16 };

fn boxOf(points: []const Point) Box {
    var b = Box{ .x0 = points[0].x, .y0 = points[0].y, .x1 = points[0].x, .y1 = points[0].y };
    for (points[1..]) |p| {
        b.x0 = @min(b.x0, p.x);
        b.y0 = @min(b.y0, p.y);
        b.x1 = @max(b.x1, p.x);
        b.y1 = @max(b.y1, p.y);
    }
    return b;
}

fn boxUnion(a: Box, b: Box) Box {
    return .{
        .x0 = @min(a.x0, b.x0),
        .y0 = @min(a.y0, b.y0),
        .x1 = @max(a.x1, b.x1),
        .y1 = @max(a.y1, b.y1),
    };
}

fn appendSimpleGlyph(alloc: std.mem.Allocator, out: *std.ArrayListUnmanaged(u8), g: Glyph) !void {
    const nc: i16 = @intCast(g.end_pts.len);
    const b = if (g.points.len > 0) boxOf(g.points) else Box{ .x0 = 0, .y0 = 0, .x1 = 0, .y1 = 0 };
    try appendI16(out, alloc, nc);
    try appendI16(out, alloc, b.x0);
    try appendI16(out, alloc, b.y0);
    try appendI16(out, alloc, b.x1);
    try appendI16(out, alloc, b.y1);
    for (g.end_pts) |e| try appendU16(out, alloc, e);
    try appendU16(out, alloc, 0); // instructionLength
    for (g.points) |p| try out.append(alloc, if (p.on_curve) 1 else 0);
    var px: i32 = 0;
    for (g.points) |p| {
        try appendI16(out, alloc, @intCast(@as(i32, p.x) - px));
        px = p.x;
    }
    var py: i32 = 0;
    for (g.points) |p| {
        try appendI16(out, alloc, @intCast(@as(i32, p.y) - py));
        py = p.y;
    }
}

fn buildCmap(alloc: std.mem.Allocator, glyphs: []const Glyph) ![]u8 {
    const segs = glyphs.len + 1; // + terminator
    const seg_x2: u16 = @intCast(segs * 2);
    const length: u16 = @intCast(14 + seg_x2 * 4 + 2);
    var out = std.ArrayListUnmanaged(u8).empty;
    errdefer out.deinit(alloc);
    // cmap header + one encoding record (platform 3, encoding 1)
    try appendU16(&out, alloc, 0);
    try appendU16(&out, alloc, 1);
    try appendU16(&out, alloc, 3);
    try appendU16(&out, alloc, 1);
    try appendU32(&out, alloc, 12);
    // format 4 subtable
    try appendU16(&out, alloc, 4);
    try appendU16(&out, alloc, length);
    try appendU16(&out, alloc, 0); // language
    try appendU16(&out, alloc, seg_x2);
    const entry_selector = std.math.log2_int(u32, @intCast(segs));
    const search_range: u16 = @intCast(2 * (@as(u32, 1) << @intCast(entry_selector)));
    try appendU16(&out, alloc, search_range);
    try appendU16(&out, alloc, entry_selector);
    try appendU16(&out, alloc, seg_x2 - search_range);
    for (glyphs) |g| {
        try appendU16(&out, alloc, @intCast(g.codepoint)); // endCode
    }
    try appendU16(&out, alloc, 0xffff);
    try appendU16(&out, alloc, 0); // reservedPad
    for (glyphs) |g| {
        try appendU16(&out, alloc, @intCast(g.codepoint)); // startCode
    }
    try appendU16(&out, alloc, 0xffff);
    for (glyphs, 0..) |g, i| {
        const gid = i + 1;
        const delta: u16 = @truncate(@as(u32, @intCast(gid)) -% @as(u32, @intCast(g.codepoint)));
        try appendU16(&out, alloc, delta); // idDelta
    }
    try appendU16(&out, alloc, 1); // terminator idDelta
    for (0..segs) |_| try appendU16(&out, alloc, 0); // idRangeOffset
    return out.toOwnedSlice(alloc);
}

fn allocU32Array(alloc: std.mem.Allocator, values: []const u32) ![]u8 {
    const buf = try alloc.alloc(u8, values.len * 4);
    for (values, 0..) |v, i| writeU32(buf[i * 4 ..][0..4], v);
    return buf;
}

fn assemble(alloc: std.mem.Allocator, tables: []const Tbl) ![]u8 {
    const n = tables.len;
    const entry_selector = std.math.log2_int(u32, @intCast(n));
    const search_range: u16 = @intCast(16 * (@as(u32, 1) << @intCast(entry_selector)));
    var out = std.ArrayListUnmanaged(u8).empty;
    errdefer out.deinit(alloc);
    try appendU32(&out, alloc, 0x00010000);
    try appendU16(&out, alloc, @intCast(n));
    try appendU16(&out, alloc, search_range);
    try appendU16(&out, alloc, entry_selector);
    try appendU16(&out, alloc, @intCast(n * 16 - search_range));
    var offset: u32 = @intCast(12 + n * 16);
    for (tables) |t| {
        try out.appendSlice(alloc, t.tag);
        try appendU32(&out, alloc, checksum(t.bytes));
        try appendU32(&out, alloc, offset);
        try appendU32(&out, alloc, @intCast(t.bytes.len));
        offset += @intCast((t.bytes.len + 3) & ~@as(usize, 3));
    }
    for (tables) |t| {
        try out.appendSlice(alloc, t.bytes);
        while (out.items.len % 4 != 0) try out.append(alloc, 0);
    }
    const total = checksum(out.items);
    // head is one of the tables; locate it in the output and patch checkSumAdjustment.
    const dir_off: usize = 12;
    for (0..n) |i| {
        const rec = dir_off + i * 16;
        if (std.mem.eql(u8, out.items[rec..][0..4], "head")) {
            const ho: usize = @intCast(readU32(out.items, rec + 8));
            writeU32(out.items[ho + 8 ..][0..4], 0xb1b0afba -% total);
            break;
        }
    }
    return out.toOwnedSlice(alloc);
}

fn checksum(bytes: []const u8) u32 {
    var sum: u32 = 0;
    var i: usize = 0;
    while (i + 4 <= bytes.len) : (i += 4) sum +%= readU32(bytes, i);
    if (i < bytes.len) {
        var last: [4]u8 = @splat(@as(u8, 0));
        @memcpy(last[0 .. bytes.len - i], bytes[i..]);
        sum +%= readU32(&last, 0);
    }
    return sum;
}

inline fn readU32(b: []const u8, off: usize) u32 {
    return (@as(u32, b[off]) << 24) | (@as(u32, b[off + 1]) << 16) | (@as(u32, b[off + 2]) << 8) | @as(u32, b[off + 3]);
}
inline fn writeU32(b: []u8, v: u32) void {
    b[0] = @truncate(v >> 24);
    b[1] = @truncate(v >> 16);
    b[2] = @truncate(v >> 8);
    b[3] = @truncate(v);
}
inline fn writeU16(b: []u8, v: u16) void {
    b[0] = @truncate(v >> 8);
    b[1] = @truncate(v);
}
inline fn writeI16(b: []u8, v: i16) void {
    writeU16(b, @bitCast(v));
}
fn appendU16(out: *std.ArrayListUnmanaged(u8), alloc: std.mem.Allocator, v: u16) !void {
    var b: [2]u8 = undefined;
    writeU16(&b, v);
    try out.appendSlice(alloc, &b);
}
fn appendI16(out: *std.ArrayListUnmanaged(u8), alloc: std.mem.Allocator, v: i16) !void {
    var b: [2]u8 = undefined;
    writeI16(&b, v);
    try out.appendSlice(alloc, &b);
}
fn appendU32(out: *std.ArrayListUnmanaged(u8), alloc: std.mem.Allocator, v: u32) !void {
    var b: [4]u8 = undefined;
    writeU32(&b, v);
    try out.appendSlice(alloc, &b);
}

extern "kernel32" fn CreateFileW(name: [*:0]const u16, access: u32, share: u32, sa: ?*anyopaque, disp: u32, flags: u32, tmpl: ?*anyopaque) ?*anyopaque;
extern "kernel32" fn CloseHandle(h: ?*anyopaque) i32;
extern "kernel32" fn WriteFile(h: ?*anyopaque, buf: [*]const u8, n: u32, written: *u32, ov: ?*anyopaque) i32;