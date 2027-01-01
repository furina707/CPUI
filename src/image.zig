//! Pure-Zig image support for the showcase: PNG decode (8-bit RGB/RGBA,
//! non-interlaced) via std.compress.flate, plus a cover-fit bilinear blit.
//! Zero C dependencies, same as the rest of CPUI.
const std = @import("std");
const cpui = @import("cpui.zig");
const Canvas = cpui.Canvas;
const Rect = cpui.Rect;

pub const Image = struct {
    w: u32,
    h: u32,
    /// 0xAARRGGBB, same layout as Canvas.px.
    px: []u32,

    pub fn deinit(self: *const Image, alloc: std.mem.Allocator) void {
        alloc.free(self.px);
    }
};

// -------- Win32 file read (wide paths, no libc) --------

const INVALID_HANDLE: usize = ~@as(usize, 0);

extern "kernel32" fn CreateFileW(name: [*:0]const u16, access: u32, share: u32, sa: ?*anyopaque, disp: u32, flags: u32, tmpl: ?*anyopaque) ?*anyopaque;
extern "kernel32" fn GetFileSizeEx(h: ?*anyopaque, size: *i64) i32;
extern "kernel32" fn ReadFile(h: ?*anyopaque, buf: [*]u8, n: u32, read: *u32, ov: ?*anyopaque) i32;
extern "kernel32" fn CloseHandle(h: ?*anyopaque) i32;

fn readFileAlloc(alloc: std.mem.Allocator, path: []const u8) ![]u8 {
    const wp = try std.unicode.utf8ToUtf16LeAllocZ(alloc, path);
    defer alloc.free(wp);
    const h = CreateFileW(wp.ptr, 0x80000000, 1, null, 3, 0x80, null); // GENERIC_READ, OPEN_EXISTING
    if (h == null or @intFromPtr(h.?) == INVALID_HANDLE) return error.OpenFailed;
    defer _ = CloseHandle(h);
    var size: i64 = 0;
    if (GetFileSizeEx(h, &size) == 0 or size < 0) return error.SizeFailed;
    const buf = try alloc.alloc(u8, @intCast(size));
    errdefer alloc.free(buf);
    var got: u32 = 0;
    if (ReadFile(h, buf.ptr, @intCast(buf.len), &got, null) == 0) return error.ReadFailed;
    if (got != buf.len) return error.ShortRead;
    return buf;
}

fn readU32Be(bytes: []const u8, off: usize) u32 {
    return (@as(u32, bytes[off]) << 24) | (@as(u32, bytes[off + 1]) << 16) |
        (@as(u32, bytes[off + 2]) << 8) | @as(u32, bytes[off + 3]);
}

fn paeth(a: i32, b: i32, c: i32) u8 {
    const p = a + b - c;
    const pa = @abs(p - a);
    const pb = @abs(p - b);
    const pc = @abs(p - c);
    var out: i32 = c;
    if (pa <= pb and pa <= pc) {
        out = a;
    } else if (pb <= pc) {
        out = b;
    }
    return @intCast(out);
}

/// Undo the per-scanline PNG filters in place. `raw` holds h rows of
/// (filter byte + w * bpp bytes).
fn unfilter(raw: []u8, w: u32, h: u32, bpp: usize) void {
    const stride: usize = @as(usize, w) * bpp;
    var y: usize = 0;
    while (y < h) : (y += 1) {
        const base = y * (stride + 1);
        const ft = raw[base];
        const row = raw[base + 1 .. base + 1 + stride];
        const prev_off = (y -| 1) * (stride + 1) + 1;
        const has_prev = y > 0;
        switch (ft) {
            0 => {},
            1 => {
                var i: usize = bpp;
                while (i < stride) : (i += 1) row[i] +%= row[i - bpp];
            },
            2 => {
                if (has_prev) {
                    const prev = raw[prev_off .. prev_off + stride];
                    var i: usize = 0;
                    while (i < stride) : (i += 1) row[i] +%= prev[i];
                }
            },
            3 => {
                const prev: ?[]const u8 = if (has_prev) raw[prev_off .. prev_off + stride] else null;
                var i: usize = 0;
                while (i < stride) : (i += 1) {
                    const a: u16 = if (i >= bpp) row[i - bpp] else 0;
                    const b: u16 = if (prev) |p| p[i] else 0;
                    row[i] +%= @truncate((a + b) / 2);
                }
            },
            4 => {
                const prev: ?[]const u8 = if (has_prev) raw[prev_off .. prev_off + stride] else null;
                var i: usize = 0;
                while (i < stride) : (i += 1) {
                    const a: i32 = if (i >= bpp) row[i - bpp] else 0;
                    const b: i32 = if (prev) |p| p[i] else 0;
                    const c: i32 = if (prev != null and i >= bpp) prev.?[i - bpp] else 0;
                    row[i] +%= paeth(a, b, c);
                }
            },
            else => {},
        }
    }
}

/// Decode a PNG file (8-bit, color type 2 or 6, no interlace).
pub fn loadPng(alloc: std.mem.Allocator, path: []const u8) !Image {
    const file = try readFileAlloc(alloc, path);
    defer alloc.free(file);
    return decodePng(alloc, file);
}

pub fn decodePng(alloc: std.mem.Allocator, data: []const u8) !Image {
    const sig = "\x89PNG\r\n\x1a\n";
    if (data.len < 8 or !std.mem.eql(u8, data[0..8], sig)) return error.NotPng;

    var w: u32 = 0;
    var h: u32 = 0;
    var bit_depth: u8 = 0;
    var color_type: u8 = 0;
    var interlace: u8 = 0;
    var idat = std.ArrayListUnmanaged(u8).empty;
    defer idat.deinit(alloc);

    var pos: usize = 8;
    while (pos + 12 <= data.len) {
        const len = readU32Be(data, pos);
        const kind = data[pos + 4 .. pos + 8];
        const body_len: usize = @intCast(len);
        if (pos + 12 + body_len > data.len) return error.CorruptPng;
        const body = data[pos + 8 .. pos + 8 + body_len];
        pos += 12 + body_len;
        if (std.mem.eql(u8, kind, "IHDR")) {
            if (body_len < 13) return error.CorruptPng;
            w = readU32Be(body, 0);
            h = readU32Be(body, 4);
            bit_depth = body[8];
            color_type = body[9];
            interlace = body[12];
        } else if (std.mem.eql(u8, kind, "IDAT")) {
            try idat.appendSlice(alloc, body);
        } else if (std.mem.eql(u8, kind, "IEND")) {
            break;
        }
    }
    if (w == 0 or h == 0) return error.CorruptPng;
    if (bit_depth != 8 or interlace != 0) return error.UnsupportedPng;
    const bpp: usize = switch (color_type) {
        2 => 3, // RGB
        6 => 4, // RGBA
        else => return error.UnsupportedPng,
    };

    var in: std.Io.Reader = .fixed(idat.items);
    var window: [std.compress.flate.max_window_len]u8 = undefined;
    var dec = std.compress.flate.Decompress.init(&in, .zlib, &window);
    const raw = try dec.reader.allocRemaining(alloc, .unlimited);
    defer alloc.free(raw);

    const stride: usize = @as(usize, w) * bpp;
    if (raw.len < (stride + 1) * @as(usize, h)) return error.CorruptPng;
    unfilter(raw, w, h, bpp);

    const px = try alloc.alloc(u32, @as(usize, w) * @as(usize, h));
    errdefer alloc.free(px);
    var y: usize = 0;
    while (y < h) : (y += 1) {
        const src_row = raw[y * (stride + 1) + 1 ..][0..stride];
        const dst_row = px[y * @as(usize, w) ..][0..@as(usize, w)];
        var x: usize = 0;
        while (x < w) : (x += 1) {
            const s = x * bpp;
            const a: u32 = if (bpp == 4) src_row[s + 3] else 255;
            dst_row[x] = (a << 24) | (@as(u32, src_row[s]) << 16) |
                (@as(u32, src_row[s + 1]) << 8) | @as(u32, src_row[s + 2]);
        }
    }
    return .{ .w = w, .h = h, .px = px };
}

fn texel(img: Image, x: i32, y: i32) u32 {
    const cx: i32 = std.math.clamp(x, 0, @as(i32, @intCast(img.w)) - 1);
    const cy: i32 = std.math.clamp(y, 0, @as(i32, @intCast(img.h)) - 1);
    return img.px[@as(usize, @intCast(cy)) * @as(usize, img.w) + @as(usize, @intCast(cx))];
}

fn sampleBilinear(img: Image, tx: f32, ty: f32) u32 {
    const fx = @floor(tx);
    const fy = @floor(ty);
    const ix: i32 = @intFromFloat(fx);
    const iy: i32 = @intFromFloat(fy);
    const ax = tx - fx;
    const ay = ty - fy;
    const p00 = texel(img, ix, iy);
    const p10 = texel(img, ix + 1, iy);
    const p01 = texel(img, ix, iy + 1);
    const p11 = texel(img, ix + 1, iy + 1);
    var out: u32 = 0xff000000;
    var shift: u5 = 16;
    while (true) {
        const c00: f32 = @floatFromInt((p00 >> shift) & 0xff);
        const c10: f32 = @floatFromInt((p10 >> shift) & 0xff);
        const c01: f32 = @floatFromInt((p01 >> shift) & 0xff);
        const c11: f32 = @floatFromInt((p11 >> shift) & 0xff);
        const top = c00 + (c10 - c00) * ax;
        const bottom = c01 + (c11 - c01) * ax;
        const v = top + (bottom - top) * ay;
        out |= @as(u32, @intFromFloat(std.math.clamp(@round(v), 0, 255))) << shift;
        if (shift == 0) break;
        shift -= 8;
    }
    return out;
}

/// Framing for `drawCover`: `focus_*` is the source-space point (0..1) parked at
/// the centre of the destination rect, `zoom` multiplies the plain cover scale.
/// Large zoom values are what let a character be panned out from under a panel.
pub const Cover = struct {
    focus_x: f32 = 0.5,
    focus_y: f32 = 0.5,
    zoom: f32 = 1.0,
};

/// Draw `img` over `r` with "cover" fit (fills r, keeps aspect, crops the rest).
pub fn drawCover(cnv: *Canvas, img: Image, r: Rect) void {
    drawCoverFramed(cnv, img, r, .{});
}

/// Top-left source coordinate of a window of `span` px that keeps `focus` near
/// the middle but never leaves the image.
fn frameOrigin(focus: f32, full: f32, span: f32) f32 {
    if (span >= full) return (full - span) * 0.5;
    const f = std.math.clamp(focus, 0, 1);
    return std.math.clamp(f * full - span * 0.5, 0, full - span);
}

pub fn drawCoverFramed(cnv: *Canvas, img: Image, r: Rect, cover: Cover) void {
    if (r.w <= 0 or r.h <= 0 or img.w == 0 or img.h == 0) return;
    const fw: f32 = @floatFromInt(img.w);
    const fh: f32 = @floatFromInt(img.h);
    const scale = @max(r.w / fw, r.h / fh) * @max(cover.zoom, 0.05);
    const src_w = r.w / scale;
    const src_h = r.h / scale;
    const ox = frameOrigin(cover.focus_x, fw, src_w);
    const oy = frameOrigin(cover.focus_y, fh, src_h);

    const canvas_rect = Rect.init(0, 0, @floatFromInt(cnv.width), @floatFromInt(cnv.height));
    const bb = r.intersect(cnv.clip).intersect(canvas_rect);
    const x0: i32 = @intFromFloat(@floor(bb.x));
    const y0: i32 = @intFromFloat(@floor(bb.y));
    const x1: i32 = @intFromFloat(@ceil(bb.right()));
    const y1: i32 = @intFromFloat(@ceil(bb.bottom()));
    if (x1 <= x0 or y1 <= y0) return;

    const wi: usize = @intCast(cnv.width);
    var y = y0;
    while (y < y1) : (y += 1) {
        const ty = oy + (@as(f32, @floatFromInt(y)) + 0.5 - r.y) / scale - 0.5;
        var x = x0;
        while (x < x1) : (x += 1) {
            const tx = ox + (@as(f32, @floatFromInt(x)) + 0.5 - r.x) / scale - 0.5;
            cnv.px[@as(usize, @intCast(y)) * wi + @as(usize, @intCast(x))] = sampleBilinear(img, tx, ty);
        }
    }
}
