//! Pure CPU rasterizer: anti-aliased rounded rectangles (SDF), borders, soft
//! shadows, linear gradients, alpha blending and a nested clip stack.
//! Pixel buffer is stored as `0xAARRGGBB` (u32: low byte = R, next = G, high byte B).
//! PNG export unpacks R/G/B channels directly; Win32 GDI presentation swaps R<->B
//! into native BGRA format.
const std = @import("std");


pub const Color = u32;
pub const Vec2 = struct { x: f32, y: f32 };

pub const Rgba = packed struct {
    r: u8,
    g: u8,
    b: u8,
    a: u8,
};

pub inline fn rgb(r: u8, g: u8, b: u8) Color {
    return (@as(u32, r) << 16) | (@as(u32, g) << 8) | b;
}

pub inline fn withAlpha(col: Color, a: f32) Rgba {
    return .{
        .r = @truncate(col >> 16),
        .g = @truncate(col >> 8),
        .b = @truncate(col),
        .a = @intFromFloat(@round(std.math.clamp(a, 0, 1) * 255.0)),
    };
}

pub inline fn rgba(r: u8, g: u8, b: u8, a: u8) Rgba {
    return .{ .r = r, .g = g, .b = b, .a = a };
}

pub fn mixColor(a: Color, b: Color, t: f32) Color {
    const f = std.math.clamp(t, 0, 1);
    const inv = 1.0 - f;
    const ar: f32 = @floatFromInt((a >> 16) & 0xff);
    const ag: f32 = @floatFromInt((a >> 8) & 0xff);
    const ab: f32 = @floatFromInt(a & 0xff);
    const br: f32 = @floatFromInt((b >> 16) & 0xff);
    const bg: f32 = @floatFromInt((b >> 8) & 0xff);
    const bb: f32 = @floatFromInt(b & 0xff);
    const r: u8 = @intFromFloat(ar * inv + br * f);
    const g: u8 = @intFromFloat(ag * inv + bg * f);
    const bl: u8 = @intFromFloat(ab * inv + bb * f);
    return rgb(r, g, bl);
}

/// Extract the 0xRRGGBB color from an Rgba value.
pub inline fn rgbaColor(c: Rgba) Color {
    return rgb(c.r, c.g, c.b);
}

pub inline fn scaleAlpha(c: Rgba, factor: f32) Rgba {
    return .{ .r = c.r, .g = c.g, .b = c.b, .a = @intFromFloat(@round(std.math.clamp(@as(f32, @floatFromInt(c.a)) / 255.0 * factor, 0, 1) * 255.0)) };
}

/// 4x4 ordered Bayer dither matrix to remove 8-bit banding in smooth gradients.
const BAYER4 = [16]f32{ 0, 8, 2, 10, 12, 4, 14, 6, 3, 11, 1, 9, 15, 7, 13, 5 };

inline fn ditherOffset(x: i32, y: i32) f32 {
    return (BAYER4[@as(usize, @intCast((y & 3) * 4 + (x & 3)))] + 0.5) / 16.0 - 0.5;
}

inline fn blendChannel(src: f32, dst: f32, a: f32, d: f32) u8 {
    return @intFromFloat(std.math.clamp(src * a + dst * (1.0 - a) + d, 0, 255));
}

pub const Rect = struct {
    x: f32,
    y: f32,
    w: f32,
    h: f32,

    pub fn init(x: f32, y: f32, w: f32, h: f32) Rect {
        return .{ .x = x, .y = y, .w = @max(0, w), .h = @max(0, h) };
    }

    pub fn right(self: Rect) f32 {
        return self.x + self.w;
    }
    pub fn bottom(self: Rect) f32 {
        return self.y + self.h;
    }

    pub fn contains(self: Rect, px: f32, py: f32) bool {
        return px >= self.x and px < self.right() and py >= self.y and py < self.bottom();
    }

    pub fn intersect(self: Rect, o: Rect) Rect {
        const x0 = @max(self.x, o.x);
        const y0 = @max(self.y, o.y);
        const x1 = @min(self.right(), o.right());
        const y1 = @min(self.bottom(), o.bottom());
        return Rect.init(x0, y0, @max(0, x1 - x0), @max(0, y1 - y0));
    }

    pub fn inset(self: Rect, dx: f32, dy: f32) Rect {
        return Rect.init(self.x + dx, self.y + dy, @max(0, self.w - 2 * dx), @max(0, self.h - 2 * dy));
    }

    pub fn centerX(self: Rect) f32 {
        return self.x + self.w * 0.5;
    }
    pub fn centerY(self: Rect) f32 {
        return self.y + self.h * 0.5;
    }
};

pub const Canvas = struct {
    /// premultiplied-free straight BGRA pixel buffer (u32 little-endian: 0xFFBBGGRR)
    px: []u32,
    width: i32,
    height: i32,
    clip: Rect,

    pub fn init(alloc: std.mem.Allocator, width: i32, height: i32) !Canvas {
        const px = try alloc.alloc(u32, @intCast(width * height));
        @memset(px, 0xff000000);
        return .{
            .px = px,
            .width = width,
            .height = height,
            .clip = Rect.init(0, 0, @floatFromInt(width), @floatFromInt(height)),
        };
    }

    pub fn fromBuffer(px: []u32, width: i32, height: i32) Canvas {
        return .{
            .px = px,
            .width = width,
            .height = height,
            .clip = Rect.init(0, 0, @floatFromInt(width), @floatFromInt(height)),
        };
    }

    /// `col` is 0xRRGGBB
    pub fn clear(self: *Canvas, col: Color) void {
        @memset(self.px, 0xff000000 | col);
    }

    pub fn pushClip(self: *Canvas, r: Rect) Rect {
        const old = self.clip;
        self.clip = self.clip.intersect(r);
        return old;
    }

    pub fn setClip(self: *Canvas, r: Rect) void {
        self.clip = r;
    }

    /// Write an sRGB color over pixel (x, y) with straight alpha [0,255].
    inline fn writeBlend(self: *Canvas, x: i32, y: i32, c: Rgba, extra_alpha: f32) void {
        const alpha_f: f32 = (@as(f32, @floatFromInt(c.a)) / 255.0) * extra_alpha;
        if (alpha_f <= 0.0005) return;
        if (alpha_f >= 0.9995) {
            const idx: usize = @intCast(y * self.width + x);
            self.px[idx] = 0xff000000 | (@as(u32, c.r) << 16) | (@as(u32, c.g) << 8) | c.b;
            return;
        }
        const idx: usize = @intCast(y * self.width + x);
        const dst = self.px[idx];
        const db: f32 = @floatFromInt(dst & 0xff);
        const dg: f32 = @floatFromInt(dst >> 8 & 0xff);
        const dr: f32 = @floatFromInt(dst >> 16 & 0xff);
        const d = ditherOffset(x, y);
        const ob = blendChannel(@floatFromInt(c.b), db, alpha_f, d);
        const og = blendChannel(@floatFromInt(c.g), dg, alpha_f, d);
        const orr = blendChannel(@floatFromInt(c.r), dr, alpha_f, d);
        self.px[idx] = 0xff000000 | (@as(u32, orr) << 16) | (@as(u32, og) << 8) | ob;
    }

    pub fn blendPixel(self: *Canvas, x: i32, y: i32, c: Rgba) void {
        const fx: f32 = @floatFromInt(x);
        const fy: f32 = @floatFromInt(y);
        if (!self.clip.contains(fx + 0.5, fy + 0.5)) return;
        self.writeBlend(x, y, c, 1.0);
    }

    /// Coverage of a rounded box at sample point (px, py) for a rectangle with
    /// half-extents (hw, hh) and corner radius r centered at (cx, cy).
    inline fn roundBoxCoverage(cx: f32, cy: f32, hw: f32, hh: f32, r: f32, px: f32, py: f32) f32 {
        const rad = std.math.clamp(r, 0, @min(hw, hh));
        const qx = @abs(px - cx) - (hw - rad);
        const qy = @abs(py - cy) - (hh - rad);
        const mx = @max(qx, 0);
        const my = @max(qy, 0);
        const outside = @sqrt(mx * mx + my * my);
        const inside = @min(@max(qx, qy), 0);
        const dist = outside + inside - rad; // signed distance (negative inside)
        return std.math.clamp(0.5 - dist, 0, 1);
    }

    pub fn fillRect(self: *Canvas, r: Rect, col: Color) void {
        // Fast opaque path: no SDF/sqrt per pixel (hot path for grid lines, notes, waveforms).
        if (r.w <= 0 or r.h <= 0) return;
        const bb = r.intersect(self.clip).intersect(Rect.init(0, 0, @floatFromInt(self.width), @floatFromInt(self.height)));
        const x0: i32 = @intFromFloat(@round(bb.x));
        const y0: i32 = @intFromFloat(@round(bb.y));
        const x1: i32 = @intFromFloat(@round(bb.right()));
        const y1: i32 = @intFromFloat(@round(bb.bottom()));
        if (x0 < 0 or y0 < 0 or x1 > self.width or y1 > self.height) return;
        if (x1 <= x0 or y1 <= y0) return;
        const pixel: u32 = 0xff000000 | col;
        const row_stride: usize = @intCast(self.width);
        const sx0: usize = @intCast(x0);
        const sx1: usize = @intCast(x1);
        var y: usize = @intCast(y0);
        const ey: usize = @intCast(y1);
        while (y < ey) : (y += 1) {
            const base = y * row_stride;
            @memset(self.px[base + sx0 .. base + sx1], pixel);
        }
    }

    pub fn fillRoundRect(self: *Canvas, r: Rect, radius: f32, col: Color) void {
        self.blendRoundRect(r, radius, withAlpha(col, 1.0));
    }

    pub fn blendRoundRect(self: *Canvas, r: Rect, radius: f32, col: Rgba) void {
        if (r.w <= 0 or r.h <= 0 or col.a == 0) return;
        const bb = Rect.init(r.x - 1, r.y - 1, r.w + 2, r.h + 2).intersect(self.clip)
            .intersect(Rect.init(0, 0, @floatFromInt(self.width), @floatFromInt(self.height)));
        const x0: i32 = @intFromFloat(@floor(bb.x));
        const y0: i32 = @intFromFloat(@floor(bb.y));
        const x1: i32 = @intFromFloat(@ceil(bb.right()));
        const y1: i32 = @intFromFloat(@ceil(bb.bottom()));
        if (x1 <= x0 or y1 <= y0) return;
        const cx = r.centerX();
        const cy = r.centerY();
        const hw = r.w * 0.5;
        const hh = r.h * 0.5;
        const rad = @min(radius, @min(hw, hh));
        const is_opaque = col.a == 255;
        const solid_pixel: u32 = 0xff000000 | (@as(u32, col.r) << 16) | (@as(u32, col.g) << 8) | col.b;
        const stride: usize = @intCast(self.width);
        var y: i32 = y0;
        while (y < y1) : (y += 1) {
            const py = @as(f32, @floatFromInt(y)) + 0.5;
            // Fast opaque span where coverage is exactly 1.0; SDF only on edges/corners.
            var fast_lo: i32 = x1;
            var fast_hi: i32 = x0;
            if (rad <= 0) {
                if (py >= r.y and py <= r.bottom()) {
                    fast_lo = @intFromFloat(@ceil(r.x));
                    fast_hi = @intFromFloat(@floor(r.right()));
                }
            } else if (py >= r.y + 1 and py <= r.bottom() - 1) {
                if (py >= r.y + rad and py <= r.bottom() - rad) {
                    fast_lo = @intFromFloat(@ceil(r.x + 1));
                    fast_hi = @intFromFloat(@floor(r.right() - 1));
                } else {
                    fast_lo = @intFromFloat(@ceil(r.x + rad));
                    fast_hi = @intFromFloat(@floor(r.right() - rad));
                }
            }
            fast_lo = @max(x0, @min(x1, fast_lo));
            fast_hi = @max(fast_lo, @min(x1, fast_hi));
            if (fast_hi > fast_lo) {
                if (is_opaque) {
                    const base = @as(usize, @intCast(y)) * stride;
                    @memset(self.px[base + @as(usize, @intCast(fast_lo)) .. base + @as(usize, @intCast(fast_hi))], solid_pixel);
                } else {
                    var fx = fast_lo;
                    while (fx < fast_hi) : (fx += 1) self.writeBlend(fx, y, col, 1.0);
                }
            }
            var x: i32 = x0;
            while (x < x1) : (x += 1) {
                if (x >= fast_lo and x < fast_hi) continue;
                const px = @as(f32, @floatFromInt(x)) + 0.5;
                const cov = roundBoxCoverage(cx, cy, hw, hh, rad, px, py);
                if (cov > 0) self.writeBlend(x, y, col, cov);
            }
        }
    }

    /// Anti-aliased filled triangle via 4x sub-sampling of barycentric coordinates.
    pub fn fillTriangle(self: *Canvas, p0: Vec2, p1: Vec2, p2: Vec2, col: Color) void {
        const c = withAlpha(col, 1.0);
        const min_x = @min(p0.x, @min(p1.x, p2.x));
        const max_x = @max(p0.x, @max(p1.x, p2.x));
        const min_y = @min(p0.y, @min(p1.y, p2.y));
        const max_y = @max(p0.y, @max(p1.y, p2.y));
        const bb = Rect.init(min_x - 1, min_y - 1, max_x - min_x + 2, max_y - min_y + 2).intersect(self.clip);
        const x0: i32 = @intFromFloat(@floor(bb.x));
        const y0: i32 = @intFromFloat(@floor(bb.y));
        const x1: i32 = @intFromFloat(@ceil(bb.right()));
        const y1: i32 = @intFromFloat(@ceil(bb.bottom()));
        const area = (p1.x - p0.x) * (p2.y - p0.y) - (p2.x - p0.x) * (p1.y - p0.y);
        if (@abs(area) < 1e-6) return;
        const inv_area = 1.0 / area;
        const offsets = [_]f32{ 0.25, 0.75 };
        var y = y0;
        while (y < y1) : (y += 1) {
            var x = x0;
            while (x < x1) : (x += 1) {
                var hits: f32 = 0;
                for (offsets) |ox| {
                    for (offsets) |oy| {
                        const px = @as(f32, @floatFromInt(x)) + ox;
                        const py = @as(f32, @floatFromInt(y)) + oy;
                        const w1 = ((px - p0.x) * (p2.y - p0.y) - (p2.x - p0.x) * (py - p0.y)) * inv_area;
                        const w2 = ((p1.x - p0.x) * (py - p0.y) - (px - p0.x) * (p1.y - p0.y)) * inv_area;
                        if (w1 >= 0 and w2 >= 0 and w1 + w2 <= 1) hits += 1;
                    }
                }
                if (hits > 0) self.writeBlend(x, y, c, hits * 0.25);
            }
        }
    }

    pub fn strokeRoundRect(self: *Canvas, r: Rect, radius: f32, width: f32, col: Rgba) void {
        if (r.w <= 0 or r.h <= 0 or col.a == 0 or width <= 0) return;
        const pad = width + 1;
        const bb = Rect.init(r.x - pad, r.y - pad, r.w + 2 * pad, r.h + 2 * pad).intersect(self.clip);
        const x0: i32 = @intFromFloat(@floor(bb.x));
        const y0: i32 = @intFromFloat(@floor(bb.y));
        const x1: i32 = @intFromFloat(@ceil(bb.right()));
        const y1: i32 = @intFromFloat(@ceil(bb.bottom()));
        const cx = r.centerX();
        const cy = r.centerY();
        const hw = r.w * 0.5;
        const hh = r.h * 0.5;
        const rad = @min(radius, @min(hw, hh));
        const half_w = width * 0.5;
        const inner_l = r.x + rad;
        const inner_r = r.right() - rad;
        const inner_t = r.y + rad;
        const inner_b = r.bottom() - rad;
        // Ring occupies distance [-half_w, +half_w] around the box edge.
        // Only pixels near the four edges/corners can have nonzero coverage; skip the hollow interior.
        var y = y0;
        while (y < y1) : (y += 1) {
            const py = @as(f32, @floatFromInt(y)) + 0.5;
            const corner_rows = py < inner_t or py > inner_b;
            var x = x0;
            while (x < x1) : (x += 1) {
                const px = @as(f32, @floatFromInt(x)) + 0.5;
                if (px >= inner_l and px <= inner_r and !corner_rows) continue;
                const qx = @abs(px - cx) - (hw - rad);
                const qy = @abs(py - cy) - (hh - rad);
                const mx = @max(qx, 0);
                const my = @max(qy, 0);
                const dist = @sqrt(mx * mx + my * my) + @min(@max(qx, qy), 0) - rad;
                // signed distance from center of stroke band
                const cov = std.math.clamp(half_w + 0.5 - @abs(dist), 0, 1);
                if (cov > 0) self.writeBlend(x, y, col, cov);
            }
        }
    }

    /// Vertical linear gradient inside a rounded rect.
    pub fn fillLinearGradient(self: *Canvas, r: Rect, radius: f32, top_col: Color, bottom_col: Color) void {
        if (r.w <= 0 or r.h <= 0) return;
        const bb = Rect.init(r.x - 1, r.y - 1, r.w + 2, r.h + 2).intersect(self.clip);
        const x0: i32 = @intFromFloat(@floor(bb.x));
        const y0: i32 = @intFromFloat(@floor(bb.y));
        const x1: i32 = @intFromFloat(@ceil(bb.right()));
        const y1: i32 = @intFromFloat(@ceil(bb.bottom()));
        const cx = r.centerX();
        const cy = r.centerY();
        const hw = r.w * 0.5;
        const hh = r.h * 0.5;
        const rad = @min(radius, @min(hw, hh));
        if (rad <= 0) {
            const row_stride: usize = @intCast(self.width);
            const sx0: usize = @intCast(@max(0, x0));
            const sx1: usize = @intCast(@min(self.width, x1));
            var y: i32 = @max(0, y0);
            const ey: i32 = @min(self.height, y1);
            while (y < ey) : (y += 1) {
                const py = @as(f32, @floatFromInt(y)) + 0.5;
                const t = std.math.clamp((py - r.y) / r.h, 0, 1);
                const c = mixColor(top_col, bottom_col, t);
                const base: usize = @as(usize, @intCast(y)) * row_stride;
                if (sx1 > sx0) @memset(self.px[base + sx0 .. base + sx1], 0xff000000 | c);
            }
            return;
        }
        var y = y0;
        while (y < y1) : (y += 1) {
            const py = @as(f32, @floatFromInt(y)) + 0.5;
            const t = std.math.clamp((py - r.y) / r.h, 0, 1);
            const c = withAlpha(mixColor(top_col, bottom_col, t), 1.0);
            var x = x0;
            while (x < x1) : (x += 1) {
                const px = @as(f32, @floatFromInt(x)) + 0.5;
                const cov = roundBoxCoverage(cx, cy, hw, hh, rad, px, py);
                if (cov > 0) self.writeBlend(x, y, c, cov);
            }
        }
    }

    /// Soft drop shadow: Gaussian-like falloff via a 3-pass box approximation
    /// approximated directly from distance to the rounded silhouette.
    pub fn dropShadow(self: *Canvas, r: Rect, radius: f32, blur: f32, offset_y: f32, col: Rgba) void {
        if (col.a == 0) return;
        const sr = Rect.init(r.x, r.y + offset_y, r.w, r.h);
        const b: f32 = @max(1, blur);
        const bb = Rect.init(sr.x - b * 2, sr.y - b * 2, sr.w + b * 4, sr.h + b * 4).intersect(self.clip);
        const x0: i32 = @intFromFloat(@floor(bb.x));
        const y0: i32 = @intFromFloat(@floor(bb.y));
        const x1: i32 = @intFromFloat(@ceil(bb.right()));
        const y1: i32 = @intFromFloat(@ceil(bb.bottom()));
        if (x1 <= x0 or y1 <= y0) return;
        const cx = sr.centerX();
        const cy = sr.centerY();
        const hw = sr.w * 0.5;
        const hh = sr.h * 0.5;
        const rad = @min(radius, @min(hw, hh));
        var y = y0;
        while (y < y1) : (y += 1) {
            const py = @as(f32, @floatFromInt(y)) + 0.5;
            var x = x0;
            while (x < x1) : (x += 1) {
                const px = @as(f32, @floatFromInt(x)) + 0.5;
                const qx = @abs(px - cx) - (hw - rad);
                const qy = @abs(py - cy) - (hh - rad);
                const mx = @max(qx, 0);
                const my = @max(qy, 0);
                const dist = @sqrt(mx * mx + my * my) + @min(@max(qx, qy), 0) - rad;
                // smoothstep falloff from inside (-b*0.25) to outside (+b)
                const t = std.math.clamp(1.0 - (dist + b * 0.35) / (b * 1.35), 0, 1);
                const smooth = t * t * (3.0 - 2.0 * t);
                if (smooth > 0.002) self.writeBlend(x, y, col, smooth);
            }
        }
    }

    /// Multi-layer elevation shadow: a wide ambient penumbra plus a tight contact
    /// shadow.
    pub fn elevatedShadow(self: *Canvas, r: Rect, radius: f32, elevation: f32, col: Rgba) void {
        if (col.a == 0 or elevation <= 0) return;
        const e = @min(elevation, 40);
        self.dropShadow(r, radius, 10 + e * 1.4, 2 + e * 0.65, scaleAlpha(col, 0.45));
        self.dropShadow(r, radius, 3 + e * 0.35, 0.6 + e * 0.22, scaleAlpha(col, 0.75));
    }

    /// Vertical alpha gradient inside a rounded rect (specular sheen over an
    /// already painted surface).
    pub fn blendLinearGradient(self: *Canvas, r: Rect, radius: f32, top: Rgba, bottom: Rgba) void {
        if (r.w <= 0 or r.h <= 0 or (top.a == 0 and bottom.a == 0)) return;
        const bb = Rect.init(r.x - 1, r.y - 1, r.w + 2, r.h + 2).intersect(self.clip)
            .intersect(Rect.init(0, 0, @floatFromInt(self.width), @floatFromInt(self.height)));
        const x0: i32 = @intFromFloat(@floor(bb.x));
        const y0: i32 = @intFromFloat(@floor(bb.y));
        const x1: i32 = @intFromFloat(@ceil(bb.right()));
        const y1: i32 = @intFromFloat(@ceil(bb.bottom()));
        const cx = r.centerX();
        const cy = r.centerY();
        const hw = r.w * 0.5;
        const hh = r.h * 0.5;
        const rad = @min(radius, @min(hw, hh));
        const inv_h = if (r.h > 0) 1.0 / r.h else 0;
        var y = y0;
        while (y < y1) : (y += 1) {
            const py = @as(f32, @floatFromInt(y)) + 0.5;
            const t = std.math.clamp((py - r.y) * inv_h, 0, 1);
            const c: Rgba = .{
                .r = @intFromFloat(@as(f32, @floatFromInt(top.r)) * (1 - t) + @as(f32, @floatFromInt(bottom.r)) * t),
                .g = @intFromFloat(@as(f32, @floatFromInt(top.g)) * (1 - t) + @as(f32, @floatFromInt(bottom.g)) * t),
                .b = @intFromFloat(@as(f32, @floatFromInt(top.b)) * (1 - t) + @as(f32, @floatFromInt(bottom.b)) * t),
                .a = @intFromFloat(@as(f32, @floatFromInt(top.a)) * (1 - t) + @as(f32, @floatFromInt(bottom.a)) * t),
            };
            if (c.a == 0) continue;
            var x = x0;
            while (x < x1) : (x += 1) {
                const px = @as(f32, @floatFromInt(x)) + 0.5;
                const cov = roundBoxCoverage(cx, cy, hw, hh, rad, px, py);
                if (cov > 0) self.writeBlend(x, y, c, cov);
            }
        }
    }

    /// Subtle top gloss + inner light rim for glassy / elevated surfaces.
    pub fn glossSheen(self: *Canvas, r: Rect, radius: f32, strength: f32) void {
        if (strength <= 0 or r.w <= 0 or r.h <= 0) return;
        const s = std.math.clamp(strength, 0, 1);
        const rad = @min(radius, @min(r.w * 0.5, r.h * 0.5));
        self.blendLinearGradient(r, rad, withAlpha(0xffffff, s * 0.22), withAlpha(0xffffff, 0));
        const inner = r.inset(0.75, 0.75);
        if (inner.w > 2 and inner.h > 2) {
            self.strokeRoundRect(inner, @max(0, rad - 0.75), 1.0, withAlpha(0xffffff, s * 0.34));
        }
    }

    fn boxBlurH(src: []const u32, dst: []u32, w: i32, x0: i32, x1: i32, y0: i32, y1: i32, rad: i32) void {
        if (rad <= 0 or x0 >= x1 or y0 >= y1) return;
        const wi: usize = @intCast(w);
        const inv: f32 = 1.0 / @as(f32, @floatFromInt(2 * rad + 1));
        var y = y0;
        while (y < y1) : (y += 1) {
            const row: usize = @as(usize, @intCast(y)) * wi;
            var sr: f32 = 0;
            var sg: f32 = 0;
            var sb: f32 = 0;
            var k: i32 = -rad;
            while (k <= rad) : (k += 1) {
                const sx: usize = @intCast(std.math.clamp(x0 + k, 0, w - 1));
                const p = src[row + sx];
                sr += @floatFromInt((p >> 16) & 0xff);
                sg += @floatFromInt((p >> 8) & 0xff);
                sb += @floatFromInt(p & 0xff);
            }
            var x = x0;
            while (x < x1) : (x += 1) {
                const ux: usize = @intCast(x);
                dst[row + ux] = 0xff000000 | (@as(u32, @intFromFloat(sr * inv)) << 16) |
                    (@as(u32, @intFromFloat(sg * inv)) << 8) | @as(u32, @intFromFloat(sb * inv));
                const drop = x - rad;
                if (drop >= 0) {
                    const p = src[row + @as(usize, @intCast(drop))];
                    sr -= @floatFromInt((p >> 16) & 0xff);
                    sg -= @floatFromInt((p >> 8) & 0xff);
                    sb -= @floatFromInt(p & 0xff);
                }
                const add = x + rad + 1;
                if (add < w) {
                    const p = src[row + @as(usize, @intCast(add))];
                    sr += @floatFromInt((p >> 16) & 0xff);
                    sg += @floatFromInt((p >> 8) & 0xff);
                    sb += @floatFromInt(p & 0xff);
                }
            }
        }
    }

    fn boxBlurV(src: []const u32, dst: []u32, w: i32, h: i32, x0: i32, x1: i32, y0: i32, y1: i32, rad: i32) void {
        if (rad <= 0 or x0 >= x1 or y0 >= y1) return;
        const wi: usize = @intCast(w);
        const inv: f32 = 1.0 / @as(f32, @floatFromInt(2 * rad + 1));
        var x = x0;
        while (x < x1) : (x += 1) {
            const ux: usize = @intCast(x);
            var sr: f32 = 0;
            var sg: f32 = 0;
            var sb: f32 = 0;
            var k: i32 = -rad;
            while (k <= rad) : (k += 1) {
                const sy: usize = @intCast(std.math.clamp(y0 + k, 0, h - 1));
                const p = src[sy * wi + ux];
                sr += @floatFromInt((p >> 16) & 0xff);
                sg += @floatFromInt((p >> 8) & 0xff);
                sb += @floatFromInt(p & 0xff);
            }
            var y = y0;
            while (y < y1) : (y += 1) {
                const uy: usize = @intCast(y);
                dst[uy * wi + ux] = 0xff000000 | (@as(u32, @intFromFloat(sr * inv)) << 16) |
                    (@as(u32, @intFromFloat(sg * inv)) << 8) | @as(u32, @intFromFloat(sb * inv));
                const drop = y - rad;
                if (drop >= 0) {
                    const p = src[@as(usize, @intCast(drop)) * wi + ux];
                    sr -= @floatFromInt((p >> 16) & 0xff);
                    sg -= @floatFromInt((p >> 8) & 0xff);
                    sb -= @floatFromInt(p & 0xff);
                }
                const add = y + rad + 1;
                if (add < h) {
                    const p = src[@as(usize, @intCast(add)) * wi + ux];
                    sr += @floatFromInt((p >> 16) & 0xff);
                    sg += @floatFromInt((p >> 8) & 0xff);
                    sb += @floatFromInt(p & 0xff);
                }
            }
        }
    }

    /// Separable two-pass box blur approximating a Gaussian of the backdrop
    /// around r. scratch holds at least 2 * width * height u32 values and
    /// returns a buffer indexed like px; falls back to px if too small.
    pub fn blurBackdrop(self: *Canvas, r: Rect, blur: f32, scratch: []u32) []const u32 {
        const n: usize = @intCast(@as(i64, self.width) * @as(i64, self.height));
        if (scratch.len < n * 2) return self.px;
        const rad: i32 = @intFromFloat(std.math.clamp(blur, 0, 36));
        const tmp = scratch[0..n];
        const out = scratch[n .. n * 2];
        if (rad <= 0 or r.w <= 0 or r.h <= 0) {
            @memcpy(out, self.px);
            return out;
        }
        const rad2: i32 = @max(1, @divTrunc(rad, 2));
        const margin: f32 = @as(f32, @floatFromInt(rad + rad2 + 1));
        const er = Rect.init(r.x - margin, r.y - margin, r.w + margin * 2, r.h + margin * 2)
            .intersect(Rect.init(0, 0, @floatFromInt(self.width), @floatFromInt(self.height)));
        const x0: i32 = @intFromFloat(@floor(er.x));
        const y0: i32 = @intFromFloat(@floor(er.y));
        const x1: i32 = @intFromFloat(@ceil(er.right()));
        const y1: i32 = @intFromFloat(@ceil(er.bottom()));
        if (x1 <= x0 or y1 <= y0) {
            @memcpy(out, self.px);
            return out;
        }
        Canvas.boxBlurH(self.px, tmp, self.width, x0, x1, y0, y1, rad);
        Canvas.boxBlurV(tmp, out, self.width, self.height, x0, x1, y0, y1, rad);
        Canvas.boxBlurH(out, tmp, self.width, x0, x1, y0, y1, rad2);
        Canvas.boxBlurV(tmp, out, self.width, self.height, x0, x1, y0, y1, rad2);
        return out;
    }

    /// Frosted glass surface: blurred backdrop, translucent tint, vertical gloss
    /// gradient, inner rim highlight and crisp outer border.
    pub fn frostedGlass(
        self: *Canvas,
        r: Rect,
        radius: f32,
        blur: f32,
        tint: Rgba,
        border: Rgba,
        highlight: f32,
        scratch: []u32,
    ) void {
        if (r.w <= 0 or r.h <= 0) return;
        const blurred = self.blurBackdrop(r, blur, scratch);
        const bb = r.intersect(self.clip).intersect(Rect.init(0, 0, @floatFromInt(self.width), @floatFromInt(self.height)));
        const x0: i32 = @intFromFloat(@floor(bb.x));
        const y0: i32 = @intFromFloat(@floor(bb.y));
        const x1: i32 = @intFromFloat(@ceil(bb.right()));
        const y1: i32 = @intFromFloat(@ceil(bb.bottom()));
        if (x1 <= x0 or y1 <= y0) return;
        const cx = r.centerX();
        const cy = r.centerY();
        const hw = r.w * 0.5;
        const hh = r.h * 0.5;
        const rad = @min(radius, @min(hw, hh));
        const ta: f32 = @as(f32, @floatFromInt(tint.a)) / 255.0;
        const inv_ta = 1.0 - ta;
        const inv_h = if (r.h > 0) 1.0 / r.h else 0;
        const hi = std.math.clamp(highlight, 0, 1);
        const wi: usize = @intCast(self.width);
        var y = y0;
        while (y < y1) : (y += 1) {
            const py = @as(f32, @floatFromInt(y)) + 0.5;
            const v = std.math.clamp((py - r.y) * inv_h, 0, 1);
            const top_sheen = hi * 0.26 * (1 - v) * (1 - v);
            const bottom_sheen = hi * 0.06 * v * v;
            var x = x0;
            while (x < x1) : (x += 1) {
                const px = @as(f32, @floatFromInt(x)) + 0.5;
                const cov = roundBoxCoverage(cx, cy, hw, hh, rad, px, py);
                if (cov <= 0) continue;
                const idx: usize = @as(usize, @intCast(y)) * wi + @as(usize, @intCast(x));
                const src = blurred[idx];
                const sr: f32 = @floatFromInt((src >> 16) & 0xff);
                const sg: f32 = @floatFromInt((src >> 8) & 0xff);
                const sb: f32 = @floatFromInt(src & 0xff);
                var cr = @as(f32, @floatFromInt(tint.r)) * ta + sr * inv_ta;
                var cg = @as(f32, @floatFromInt(tint.g)) * ta + sg * inv_ta;
                var cb = @as(f32, @floatFromInt(tint.b)) * ta + sb * inv_ta;
                const qx = @abs(px - cx) - (hw - rad);
                const qy = @abs(py - cy) - (hh - rad);
                const mx = @max(qx, 0);
                const my = @max(qy, 0);
                const dist = @sqrt(mx * mx + my * my) + @min(@max(qx, qy), 0) - rad;
                const rim_falloff = std.math.clamp(1.0 - @abs(dist + 1.0) / 1.6, 0, 1);
                const rim_dir: f32 = if (py < cy and px < cx + hw * 0.5) 1.0 else 0.32;
                const sheen = std.math.clamp(top_sheen + bottom_sheen + hi * 0.30 * rim_falloff * rim_dir, 0, 0.55);
                cr += (255.0 - cr) * sheen;
                cg += (255.0 - cg) * sheen;
                cb += (255.0 - cb) * sheen;
                self.writeBlend(x, y, .{
                    .r = @intFromFloat(cr),
                    .g = @intFromFloat(cg),
                    .b = @intFromFloat(cb),
                    .a = 255,
                }, cov);
            }
        }
        if (border.a > 0) self.strokeRoundRect(r, rad, 1.0, border);
    }

    pub fn fillCircle(self: *Canvas, cx: f32, cy: f32, r: f32, col: Rgba) void {
        if (r <= 0 or col.a == 0) return;
        const bb = Rect.init(cx - r - 1, cy - r - 1, r * 2 + 2, r * 2 + 2).intersect(self.clip);
        const x0: i32 = @intFromFloat(@floor(bb.x));
        const y0: i32 = @intFromFloat(@floor(bb.y));
        const x1: i32 = @intFromFloat(@ceil(bb.right()));
        const y1: i32 = @intFromFloat(@ceil(bb.bottom()));
        var y = y0;
        while (y < y1) : (y += 1) {
            const py = @as(f32, @floatFromInt(y)) + 0.5 - cy;
            var x = x0;
            while (x < x1) : (x += 1) {
                const px = @as(f32, @floatFromInt(x)) + 0.5 - cx;
                const d = @sqrt(px * px + py * py) - r;
                const cov = std.math.clamp(0.5 - d, 0, 1);
                if (cov > 0) self.writeBlend(x, y, col, cov);
            }
        }
    }

    /// Anti-aliased line segment with round caps.
    pub fn strokeLine(self: *Canvas, x0: f32, y0: f32, x1: f32, y1: f32, width: f32, col: Rgba) void {
        const hw = @max(0.5, width * 0.5);
        const bb = Rect.init(@min(x0, x1) - hw - 2, @min(y0, y1) - hw - 2, @abs(x1 - x0) + hw * 2 + 4, @abs(y1 - y0) + hw * 2 + 4).intersect(self.clip);
        const bx0: i32 = @intFromFloat(@floor(bb.x));
        const by0: i32 = @intFromFloat(@floor(bb.y));
        const bx1: i32 = @intFromFloat(@ceil(bb.right()));
        const by1: i32 = @intFromFloat(@ceil(bb.bottom()));
        const dx = x1 - x0;
        const dy = y1 - y0;
        const len2 = dx * dx + dy * dy;
        var y = by0;
        while (y < by1) : (y += 1) {
            const py = @as(f32, @floatFromInt(y)) + 0.5;
            var x = bx0;
            while (x < bx1) : (x += 1) {
                const px = @as(f32, @floatFromInt(x)) + 0.5;
                const t = if (len2 < 1e-6) 0 else std.math.clamp(((px - x0) * dx + (py - y0) * dy) / len2, 0, 1);
                const cxp = x0 + t * dx;
                const cyp = y0 + t * dy;
                const ddx = px - cxp;
                const ddy = py - cyp;
                const dist = @sqrt(ddx * ddx + ddy * ddy) - hw;
                const cov = std.math.clamp(0.5 - dist, 0, 1);
                if (cov > 0) self.writeBlend(x, y, col, cov);
            }
        }
    }

    /// Blend an 8-bit alpha coverage bitmap with a color.
    pub fn blendAlphaBitmap(self: *Canvas, x: i32, y: i32, w: i32, h: i32, bitmap: []const u8, col: Color) void {
        if (bitmap.len < @as(usize, @intCast(@max(0, w * h)))) return;
        const rgba_col = withAlpha(col, 1.0);
        var by: i32 = 0;
        while (by < h) : (by += 1) {
            const dy = y + by;
            if (dy < 0 or dy >= self.height) continue;
            const fy: f32 = @floatFromInt(dy);
            if (fy < self.clip.y or fy >= self.clip.bottom()) continue;
            var bx: i32 = 0;
            while (bx < w) : (bx += 1) {
                const dx = x + bx;
                if (dx < 0 or dx >= self.width) continue;
                const fx: f32 = @floatFromInt(dx);
                if (fx < self.clip.x or fx >= self.clip.right()) continue;
                const a = bitmap[@intCast(by * w + bx)];
                if (a == 0) continue;
                const c = rgba_col;
                self.writeBlend(dx, dy, .{ .r = c.r, .g = c.g, .b = c.b, .a = a }, 1.0);
            }
        }
    }

    /// Box-filter downsample by an integer factor (2x/3x/4x supersampling AA).
    /// dst must be at least (width / factor) x (height / factor).
    pub fn downsampleInto(self: *const Canvas, dst: *Canvas, factor: u32) void {
        const f: u32 = @max(1, factor);
        const fi: i32 = @intCast(f);
        const fw: usize = @intCast(f);
        const dw = @divTrunc(self.width, fi);
        const dh = @divTrunc(self.height, fi);
        if (dw <= 0 or dh <= 0) return;
        if (f == 1) {
            var y: i32 = 0;
            while (y < dh) : (y += 1) {
                const row = @as(usize, @intCast(y)) * @as(usize, @intCast(self.width));
                const drow = @as(usize, @intCast(y)) * @as(usize, @intCast(dst.width));
                @memcpy(dst.px[drow .. drow + @as(usize, @intCast(dw))], self.px[row .. row + @as(usize, @intCast(dw))]);
            }
            return;
        }
        const inv: f32 = 1.0 / @as(f32, @floatFromInt(f * f));
        const sw: usize = @intCast(self.width);
        const dw_us: usize = @intCast(dst.width);
        var y: i32 = 0;
        while (y < dh) : (y += 1) {
            var x: i32 = 0;
            while (x < dw) : (x += 1) {
                var sr: f32 = 0;
                var sg: f32 = 0;
                var sb: f32 = 0;
                var sy: i32 = 0;
                while (sy < fi) : (sy += 1) {
                    const row = @as(usize, @intCast(y * fi + sy)) * sw;
                    const base = row + @as(usize, @intCast(x * fi));
                    var sx: usize = 0;
                    while (sx < fw) : (sx += 1) {
                        const p = self.px[base + sx];
                        sr += @floatFromInt((p >> 16) & 0xff);
                        sg += @floatFromInt((p >> 8) & 0xff);
                        sb += @floatFromInt(p & 0xff);
                    }
                }
                dst.px[@as(usize, @intCast(y)) * dw_us + @as(usize, @intCast(x))] =
                    0xff000000 | (@as(u32, @intFromFloat(sr * inv)) << 16) |
                    (@as(u32, @intFromFloat(sg * inv)) << 8) | @as(u32, @intFromFloat(sb * inv));
            }
        }
    }

    /// Allocate a new canvas box-filtered down by `factor` (SSAA export).
    pub fn downsample(self: *const Canvas, alloc: std.mem.Allocator, factor: u32) !Canvas {
        const f: u32 = @max(1, factor);
        var out = try Canvas.init(alloc, @divTrunc(self.width, @as(i32, @intCast(f))), @divTrunc(self.height, @as(i32, @intCast(f))));
        self.downsampleInto(&out, f);
        return out;
    }

    /// Save PNG (writes RGBA8). `alloc` is used for temporary conversion.
    /// Save PNG via pure Zig zlib/deflate writer (supports Chinese paths).
    pub fn savePng(self: *const Canvas, alloc: std.mem.Allocator, path: []const u8) !void {
        const rgba_buf = try alloc.alloc(u8, self.px.len * 4);
        defer alloc.free(rgba_buf);
        for (self.px, 0..) |p, i| {
            rgba_buf[i * 4 + 0] = @truncate(p >> 16);
            rgba_buf[i * 4 + 1] = @truncate(p >> 8);
            rgba_buf[i * 4 + 2] = @truncate(p);
            rgba_buf[i * 4 + 3] = 255;
        }
        try writePng(alloc, path, rgba_buf, self.width, self.height);
    }
};

// ==================== PNG writer (pure Zig) ====================


pub fn writePng(alloc: std.mem.Allocator, path: []const u8, pixels: []const u8, width: i32, height: i32) !void {
    const w: usize = @intCast(width);
    const h: usize = @intCast(height);
    if (w * h * 4 != pixels.len) return error.InvalidBufferSize;

    // build raw scanlines (filter byte 0 + RGBA row)
    const stride = w * 4;
    const raw = try alloc.alloc(u8, (stride + 1) * h);
    defer alloc.free(raw);
    for (0..h) |y| {
        raw[y * (stride + 1)] = 0;
        @memcpy(raw[y * (stride + 1) + 1 .. (y + 1) * (stride + 1)], pixels[y * stride .. (y + 1) * stride]);
    }

    // zlib stream: header 0x78 0x01, deflate stored blocks (<=65535 bytes each), Adler32
    var zlib = std.ArrayListUnmanaged(u8).empty;
    defer zlib.deinit(alloc);
    try zlib.appendSlice(alloc, &.{ 0x78, 0x01 });

    const chunk_max: usize = 65535;
    var pos: usize = 0;
    while (pos < raw.len) {
        const len = @min(chunk_max, raw.len - pos);
        const is_last: u8 = if (pos + len == raw.len) 1 else 0;
        try zlib.append(alloc, is_last); // BFINAL, BTYPE=00
        const l16: u16 = @intCast(len);
        const nl16: u16 = ~l16;
        try appendU16Le(&zlib, alloc, l16);
        try appendU16Le(&zlib, alloc, nl16);
        try zlib.appendSlice(alloc, raw[pos .. pos + len]);
        pos += len;
    }
    var adler: u32 = adler32(raw);
    var adler_be: [4]u8 = undefined;
    std.mem.writeInt(u32, &adler_be, adler, .big);
    try zlib.appendSlice(alloc, &adler_be);
    adler = 0;

    var out = std.ArrayListUnmanaged(u8).empty;
    defer out.deinit(alloc);
    try out.appendSlice(alloc, "\x89PNG\r\n\x1a\n");

    // IHDR chunk
    var ihdr: [13]u8 = undefined;
    std.mem.writeInt(u32, ihdr[0..4], @intCast(w), .big);
    std.mem.writeInt(u32, ihdr[4..8], @intCast(h), .big);
    ihdr[8] = 8; // bit depth
    ihdr[9] = 6; // color type RGBA
    ihdr[10] = 0; // compression
    ihdr[11] = 0; // filter
    ihdr[12] = 0; // interlace
    try appendChunk(alloc, &out, "IHDR", &ihdr);
    try appendChunk(alloc, &out, "IDAT", zlib.items);
    try appendChunk(alloc, &out, "IEND", &.{});

    try writeFilePureZig(path, out.items);
}

fn appendChunk(alloc: std.mem.Allocator, out: *std.ArrayListUnmanaged(u8), name: *const [4]u8, data: []const u8) !void {
    var len_be: [4]u8 = undefined;
    std.mem.writeInt(u32, &len_be, @intCast(data.len), .big);
    try out.appendSlice(alloc, &len_be);
    try out.appendSlice(alloc, name);
    try out.appendSlice(alloc, data);
    var crc: u32 = 0xffffffff;
    for (name) |b| crc = crcByte(crc, b);
    for (data) |b| crc = crcByte(crc, b);
    crc = ~crc;
    var crc_be: [4]u8 = undefined;
    std.mem.writeInt(u32, &crc_be, crc, .big);
    try out.appendSlice(alloc, &crc_be);
}

fn appendU16Le(list: *std.ArrayListUnmanaged(u8), alloc: std.mem.Allocator, v: u16) !void {
    try list.append(alloc, @truncate(v));
    try list.append(alloc, @truncate(v >> 8));
}

fn crcByte(crc: u32, byte: u8) u32 {
    var c = crc ^ byte;
    for (0..8) |_| {
        c = if ((c & 1) != 0) (c >> 1) ^ 0xedb88320 else c >> 1;
    }
    return c;
}

fn adler32(data: []const u8) u32 {
    var a: u32 = 1;
    var b: u32 = 0;
    for (data) |byte| {
        a = (a + byte) % 65521;
        b = (b + a) % 65521;
    }
    return (b << 16) | a;
}

fn writeFilePureZig(path: []const u8, bytes: []const u8) !void {
    const wp = try std.unicode.utf8ToUtf16LeAllocZ(std.heap.page_allocator, path);
    defer std.heap.page_allocator.free(wp);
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
