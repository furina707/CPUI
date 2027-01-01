//! Pure-Zig APNG (animated PNG) writer for the showcase - zero C dependencies.
//! Frame 0 is stored as the full default image (IDAT). Every later frame is
//! diffed against the composited canvas and encoded as the smallest changed
//! rectangle (dispose=none, blend=source), so a mostly-static UI scene
//! animates at a fraction of the full-image cost.
const std = @import("std");

/// Frame duration. num/den seconds; den=0 is treated as 100 by the spec.
pub const Delay = struct {
    num: u16 = 5,
    den: u16 = 100, // 5/100 s = 50 ms -> 20 fps
};

const BPP: usize = 4;

pub const Apng = struct {
    alloc: std.mem.Allocator,
    w: u32,
    h: u32,
    /// 0 = loop forever.
    num_plays: u32,
    seq: u32 = 0,
    frames: u32 = 0,
    head: std.ArrayListUnmanaged(u8) = .empty, // signature + IHDR
    chunks: std.ArrayListUnmanaged(u8) = .empty, // fcTL / IDAT / fdAT
    /// Composited canvas after the last emitted frame (device RGBA pixels).
    prev: []u32,
    cur_row: []u8,
    up_row: []u8,
    filtered: []u8,

    pub fn init(alloc: std.mem.Allocator, w: u32, h: u32, num_plays: u32) !Apng {
        const n = @as(usize, w) * @as(usize, h);
        var self = Apng{
            .alloc = alloc,
            .w = w,
            .h = h,
            .num_plays = num_plays,
            .prev = try alloc.alloc(u32, n),
            .cur_row = try alloc.alloc(u8, @as(usize, w) * BPP),
            .up_row = try alloc.alloc(u8, @as(usize, w) * BPP),
            .filtered = try alloc.alloc(u8, ((@as(usize, w) * BPP) + 1) * @as(usize, h)),
        };
        errdefer self.deinit();
        try self.head.appendSlice(alloc, "\x89PNG\r\n\x1a\n");
        var ihdr: [13]u8 = undefined;
        std.mem.writeInt(u32, ihdr[0..4], w, .big);
        std.mem.writeInt(u32, ihdr[4..8], h, .big);
        ihdr[8] = 8; // bit depth
        ihdr[9] = 6; // color type RGBA
        ihdr[10] = 0; // compression method
        ihdr[11] = 0; // filter method
        ihdr[12] = 0; // interlace
        try appendChunk(alloc, &self.head, "IHDR", &ihdr);
        return self;
    }

    pub fn deinit(self: *Apng) void {
        self.head.deinit(self.alloc);
        self.chunks.deinit(self.alloc);
        self.alloc.free(self.prev);
        self.alloc.free(self.cur_row);
        self.alloc.free(self.up_row);
        self.alloc.free(self.filtered);
    }

    /// Append one full-canvas frame (ARGB u32, same layout as Canvas.px).
    pub fn addFrame(self: *Apng, px: []const u32, delay: Delay) !void {
        const n = @as(usize, self.w) * self.h;
        if (px.len != n) return error.InvalidBufferSize;
        if (self.frames == 0) {
            try self.emitFrame(px, delay, 0, 0, self.w, self.h, true);
            @memcpy(self.prev, px);
        } else {
            // Bounding box of pixels that differ from the composited canvas.
            // Scan order is row-major, so the last hit is the maximum.
            var min_x: u32 = self.w;
            var min_y: u32 = self.h;
            var max_x: i64 = -1;
            var max_y: i64 = -1;
            var y: u32 = 0;
            while (y < self.h) : (y += 1) {
                const row = y * self.w;
                var x: u32 = 0;
                while (x < self.w) : (x += 1) {
                    if (px[row + x] != self.prev[row + x]) {
                        if (x < min_x) min_x = x;
                        if (y < min_y) min_y = y;
                        if (x > max_x) max_x = x;
                        if (y > max_y) max_y = y;
                    }
                }
            }
            if (max_x < 0) {
                // No visual change: emit a 1x1 no-op region so the delay elapses.
                try self.emitFrame(px, delay, 0, 0, 1, 1, false);
            } else {
                const rw: u32 = @intCast(max_x - min_x + 1);
                const rh: u32 = @intCast(max_y - min_y + 1);
                try self.emitFrame(px, delay, min_x, min_y, rw, rh, false);
                var yy: u32 = min_y;
                while (yy < min_y + rh) : (yy += 1) {
                    const off = yy * self.w + min_x;
                    @memcpy(self.prev[off .. off + rw], px[off ..][0..rw]);
                }
            }
        }
        self.frames += 1;
    }

    /// Assemble and write the APNG file (acTL must precede IDAT).
    pub fn finish(self: *Apng, path: []const u8) !void {
        if (self.frames == 0) return error.NoFrames;
        var actl: [8]u8 = undefined;
        std.mem.writeInt(u32, actl[0..4], self.frames, .big);
        std.mem.writeInt(u32, actl[4..8], self.num_plays, .big);
        var out = std.ArrayListUnmanaged(u8).empty;
        defer out.deinit(self.alloc);
        try out.appendSlice(self.alloc, self.head.items);
        try appendChunk(self.alloc, &out, "acTL", &actl);
        try out.appendSlice(self.alloc, self.chunks.items);
        try appendChunk(self.alloc, &out, "IEND", &.{});
        try writeFileW(self.alloc, path, out.items);
    }

    fn emitFrame(self: *Apng, px: []const u32, delay: Delay, rx: u32, ry: u32, rw: u32, rh: u32, default_img: bool) !void {
        var fctl: [26]u8 = undefined;
        std.mem.writeInt(u32, fctl[0..4], self.seq, .big);
        std.mem.writeInt(u32, fctl[4..8], rw, .big);
        std.mem.writeInt(u32, fctl[8..12], rh, .big);
        std.mem.writeInt(u32, fctl[12..16], rx, .big);
        std.mem.writeInt(u32, fctl[16..20], ry, .big);
        std.mem.writeInt(u16, fctl[20..22], delay.num, .big);
        std.mem.writeInt(u16, fctl[22..24], delay.den, .big);
        fctl[24] = 0; // dispose_op: none (keep previous canvas)
        fctl[25] = 0; // blend_op: source (region replaces canvas)
        try appendChunk(self.alloc, &self.chunks, "fcTL", &fctl);
        self.seq += 1;

        const stride = @as(usize, rw) * BPP;
        const raw = self.filtered[0 .. (stride + 1) * @as(usize, rh)];
        var up: ?[]const u8 = null;
        var y: usize = 0;
        while (y < rh) : (y += 1) {
            const src_row = px[(@as(usize, ry) + y) * self.w + rx ..][0..rw];
            const cur = self.cur_row[0..stride];
            for (src_row, 0..) |p, x| {
                cur[x * 4 + 0] = @truncate(p >> 16);
                cur[x * 4 + 1] = @truncate(p >> 8);
                cur[x * 4 + 2] = @truncate(p);
                cur[x * 4 + 3] = 255;
            }
            const out = raw[y * (stride + 1) + 1 ..][0..stride];
            raw[y * (stride + 1)] = pickFilter(cur, up, out);
            @memcpy(self.up_row[0..stride], cur);
            up = self.up_row[0..stride];
        }

        const z = try self.zlibCompress(raw);
        defer self.alloc.free(z);
        if (default_img) {
            try appendChunk(self.alloc, &self.chunks, "IDAT", z);
        } else {
            const fdat = try self.alloc.alloc(u8, z.len + 4);
            defer self.alloc.free(fdat);
            std.mem.writeInt(u32, fdat[0..4], self.seq, .big);
            @memcpy(fdat[4..], z);
            try appendChunk(self.alloc, &self.chunks, "fdAT", fdat);
            self.seq += 1;
        }
    }

    fn zlibCompress(self: *Apng, raw: []const u8) ![]u8 {
        var aw = try std.Io.Writer.Allocating.initCapacity(self.alloc, 1 << 16);
        defer aw.deinit();
        var window: [std.compress.flate.max_window_len]u8 = undefined;
        var comp = try std.compress.flate.Compress.init(&aw.writer, &window, .zlib, .default);
        try comp.writer.writeAll(raw);
        try comp.finish();
        return self.alloc.dupe(u8, aw.written());
    }
};

/// Adaptive per-row PNG filtering: try all five filter types, keep the one
/// with the smallest sum of absolute differences (best deflate input).
fn pickFilter(cur: []const u8, up: ?[]const u8, out: []u8) u8 {
    var best_ft: u8 = 0;
    var best_score: u64 = std.math.maxInt(u64);
    var ft: u8 = 0;
    while (ft < 5) : (ft += 1) {
        applyFilter(ft, cur, up, out);
        const score = sads(out);
        if (score < best_score) {
            best_score = score;
            best_ft = ft;
        }
    }
    applyFilter(best_ft, cur, up, out);
    return best_ft;
}

fn applyFilter(ft: u8, cur: []const u8, up: ?[]const u8, out: []u8) void {
    for (cur, 0..) |c, i| {
        const left: u8 = if (i >= BPP) cur[i - BPP] else 0;
        const upv: u8 = if (up) |u| u[i] else 0;
        const upleft: u8 = if (up != null and i >= BPP) up.?[i - BPP] else 0;
        const pred: u8 = switch (ft) {
            0 => 0,
            1 => left,
            2 => upv,
            3 => @truncate((@as(u16, left) + @as(u16, upv)) / 2),
            4 => paethPred(left, upv, upleft),
            else => unreachable,
        };
        out[i] = c -% pred;
    }
}

fn paethPred(a: u8, b: u8, c: u8) u8 {
    const ai: i32 = a;
    const bi: i32 = b;
    const ci: i32 = c;
    const p = ai + bi - ci;
    const pa = @abs(p - ai);
    const pb = @abs(p - bi);
    const pc = @abs(p - ci);
    if (pa <= pb and pa <= pc) return a;
    if (pb <= pc) return b;
    return c;
}

fn sads(data: []const u8) u64 {
    var s: u64 = 0;
    for (data) |v| s += @min(@as(u64, v), @as(u64, 256) - v);
    return s;
}

fn appendChunk(alloc: std.mem.Allocator, out: *std.ArrayListUnmanaged(u8), name: *const [4]u8, data: []const u8) !void {
    var len_be: [4]u8 = undefined;
    std.mem.writeInt(u32, &len_be, @intCast(data.len), .big);
    try out.appendSlice(alloc, &len_be);
    try out.appendSlice(alloc, name);
    try out.appendSlice(alloc, data);
    var crcer = std.hash.Crc32.init();
    crcer.update(name);
    crcer.update(data);
    var crc_be: [4]u8 = undefined;
    std.mem.writeInt(u32, &crc_be, crcer.final(), .big);
    try out.appendSlice(alloc, &crc_be);
}

/// Win32 file write with wide paths (same approach as render.writePng).
fn writeFileW(alloc: std.mem.Allocator, path: []const u8, bytes: []const u8) !void {
    const wp = try std.unicode.utf8ToUtf16LeAllocZ(alloc, path);
    defer alloc.free(wp);
    const h = CreateFileW(wp.ptr, 0x40000000, 0, null, 2, 0x80, null); // GENERIC_WRITE, CREATE_ALWAYS
    if (h == null or @intFromPtr(h.?) == ~@as(usize, 0)) return error.CreateFileFailed;
    defer _ = CloseHandle(h);
    var written: u32 = 0;
    if (WriteFile(h, bytes.ptr, @intCast(bytes.len), &written, null) == 0 or written != bytes.len) {
        return error.WriteFailed;
    }
}

extern "kernel32" fn CreateFileW(name: [*:0]const u16, access: u32, share: u32, sa: ?*anyopaque, disp: u32, flags: u32, tmpl: ?*anyopaque) ?*anyopaque;
extern "kernel32" fn CloseHandle(h: ?*anyopaque) i32;
extern "kernel32" fn WriteFile(h: ?*anyopaque, buf: [*]const u8, n: u32, written: *u32, ov: ?*anyopaque) i32;