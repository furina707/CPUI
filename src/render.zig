//! Pure CPU rasterizer: anti-aliased rounded rectangles (SDF), borders, soft
//! shadows, linear gradients, alpha blending and a nested clip stack.
//! Pixel buffer is stored as `0xAARRGGBB` (u32: low byte = R, next = G, high byte B).
//! PNG export unpacks R/G/B channels directly; Win32 GDI presentation swaps R<->B
//! into native BGRA format.
const std = @import("std");
const perf = @import("perf.zig");

// ---------------------------------------------------------------- material
//
// Milky liquid glass (macOS 27 setup-sheet look): the slab pours a near-white
// film whose density barely tracks the backdrop's brightness, so the wallpaper
// stays a soft low-frequency wash instead of being tinted or crushed. Shared by
// the scalar edge band and the SIMD flat core so the two can never disagree.
const GLASS_A_BASE: f32 = 0.90; // film density floor
const GLASS_A_LUM: f32 = 0.16; // extra density over bright backdrops
const GLASS_A_MAX: f32 = 0.96;
const GLASS_MILK: f32 = 0.10; // diffuse white film
const GLASS_MILK_DARK: f32 = 0.05; // a touch more over dark backdrops
const GLASS_MILK_TOP: f32 = 0.07; // thicker film towards the top edge
const GLASS_MILK_R: f32 = 250.0;
const GLASS_MILK_G: f32 = 252.0;
const GLASS_MILK_B: f32 = 255.0;
const GLASS_BEVEL: f32 = 0.45; // specular on the bevel itself
const GLASS_BLOOM: f32 = 0.08; // soft halo just outside the rim
const GLASS_SPEC_MAX: f32 = 0.35;
const GLASS_TOP_GLOW: f32 = 0.035;
const GLASS_LENS_K: f32 = 0.26;
const GLASS_DIRW_FLOOR: f32 = 0.62;

inline fn glassLensWidth(rad: f32) f32 {
    return @max(5.0, @min(28.0, rad * 0.34));
}

/// Density of the pour for a given tint alpha and backdrop luminance. Nearly
/// flat on purpose: a milky slab should look the same over a bright sky and a
/// dark rock, only slightly denser where the backdrop is bright.
inline fn glassFilm(ta: f32, lum: f32) f32 {
    return std.math.clamp(ta * (GLASS_A_BASE + GLASS_A_LUM * lum), 0, GLASS_A_MAX);
}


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

    pub fn isEmpty(self: Rect) bool {
        return self.w <= 0 or self.h <= 0;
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

    /// `col` is 0xRRGGBB. Honors the current clip rect: a partial repaint of a
    /// custom-drawn backdrop (drawBackdrop + damage rects) must not wipe the
    /// rest of the canvas. Full-clip clears keep the single-memset fast path.
    pub fn clear(self: *Canvas, col: Color) void {
        const c = 0xff000000 | col;
        const x0: i32 = @intFromFloat(@max(0, self.clip.x));
        const y0: i32 = @intFromFloat(@max(0, self.clip.y));
        const x1: i32 = @intFromFloat(@min(@as(f32, @floatFromInt(self.width)), self.clip.right()));
        const y1: i32 = @intFromFloat(@min(@as(f32, @floatFromInt(self.height)), self.clip.bottom()));
        if (x1 <= x0 or y1 <= y0) return;
        if (x0 == 0 and y0 == 0 and x1 == self.width and y1 == self.height) {
            @memset(self.px, c);
            return;
        }
        const w: usize = @intCast(self.width);
        const ux0: usize = @intCast(x0);
        const ux1: usize = @intCast(x1);
        var y = y0;
        while (y < y1) : (y += 1) {
            const base: usize = @as(usize, @intCast(y)) * w;
            @memset(self.px[base + ux0 .. base + ux1], c);
        }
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
        if (r.intersect(self.clip).isEmpty()) return;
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
            if (corner_rows) {
                self.strokeSpan(x0, x1, y, py, cx, cy, hw, hh, rad, half_w, col);
            } else {
                // Straight band: only the two side rails can be covered.
                const l_end: i32 = @intFromFloat(@ceil(inner_l + 1.0));
                const r_start: i32 = @intFromFloat(@floor(inner_r - 1.0));
                self.strokeSpan(x0, @min(l_end, x1), y, py, cx, cy, hw, hh, rad, half_w, col);
                self.strokeSpan(@max(r_start, x0), x1, y, py, cx, cy, hw, hh, rad, half_w, col);
            }
        }
    }

    inline fn strokeSpan(
        self: *Canvas,
        xs: i32,
        xe: i32,
        y: i32,
        py: f32,
        cx: f32,
        cy: f32,
        hw: f32,
        hh: f32,
        rad: f32,
        half_w: f32,
        col: Rgba,
    ) void {
        var x = xs;
        while (x < xe) : (x += 1) {
            const px = @as(f32, @floatFromInt(x)) + 0.5;
            const qx = @abs(px - cx) - (hw - rad);
            const qy = @abs(py - cy) - (hh - rad);
            const mx = @max(qx, 0);
            const my = @max(qy, 0);
            const dist = @sqrt(mx * mx + my * my) + @min(@max(qx, qy), 0) - rad;
            const cov = std.math.clamp(half_w + 0.5 - @abs(dist), 0, 1);
            if (cov > 0) self.writeBlend(x, y, col, cov);
        }
    }

    /// Vertical linear gradient inside a rounded rect.
    pub fn fillLinearGradient(self: *Canvas, r: Rect, radius: f32, top_col: Color, bottom_col: Color) void {
        if (r.w <= 0 or r.h <= 0) return;
        if (r.intersect(self.clip).isEmpty()) return;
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
                // A shadow is only visible outside its occluder, so the interior is
                // skipped. Painting it there was harmless for opaque cards but it
                // crushed the backdrop under translucent glass panels (~67% darker),
                // which killed the whole point of blurring a wallpaper through them.
                if (dist < 0) continue;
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

    /// Signed unit normal of the rounded-box distance field, pointing away from
    /// the shape center. (qx, qy) come from the SDF, (sx, sy) is the offset from
    /// the box center.
    inline fn sdfNormal(qx: f32, qy: f32, sx: f32, sy: f32) [2]f32 {
        var nx: f32 = 0;
        var ny: f32 = 0;
        if (qx > 0 and qy > 0) {
            const len = @sqrt(qx * qx + qy * qy);
            nx = qx / len;
            ny = qy / len;
        } else if (qx > qy) {
            nx = 1;
        } else {
            ny = 1;
        }
        if (sx < 0) nx = -nx;
        if (sy < 0) ny = -ny;
        return .{ nx, ny };
    }

    /// How much of the specular rim faces the light. (qx, qy) is the rounded-box
    /// distance field pair, (sx, sy) the offset from the box center; returns the
    /// clamped dot product with a light coming from the upper left.
    inline fn rimLight(qx: f32, qy: f32, sx: f32, sy: f32) f32 {
        const n = sdfNormal(qx, qy, sx, sy);
        return std.math.clamp(n[0] * -0.45 + n[1] * -0.89, 0, 1);
    }

    inline fn packBlur(sr: f32, sg: f32, sb: f32, inv: f32) u32 {
        return 0xff000000 |
            (@as(u32, @intFromFloat(std.math.clamp(@round(sr * inv), 0, 255))) << 16) |
            (@as(u32, @intFromFloat(std.math.clamp(@round(sg * inv), 0, 255))) << 8) |
            @as(u32, @intFromFloat(std.math.clamp(@round(sb * inv), 0, 255)));
    }

    /// One horizontal box-blur pass restricted to [x0,x1) x [y0,y1).
    ///
    /// Samples clamp to the *region* bounds, never to the image bounds: the
    /// source of later passes is a scratch buffer whose bytes are only defined
    /// inside the region, so reading outside it would pull in stale pixels from
    /// the previous frosted panel. The sliding window also subtracts and adds the
    /// clamped taps unconditionally - skipping the update at the edges (as an
    /// image-clamped window would) makes the accumulator drift by up to `rad`
    /// taps and lights up whole rows.
    fn boxBlurH(src: []const u32, dst: []u32, w: i32, x0: i32, x1: i32, y0: i32, y1: i32, rad: i32) void {
        if (rad <= 0 or x0 >= x1 or y0 >= y1) return;
        const wi: usize = @intCast(w);
        const inv: f32 = 1.0 / @as(f32, @floatFromInt(2 * rad + 1));
        const lo = x0;
        const hi = x1 - 1;
        var y = y0;
        while (y < y1) : (y += 1) {
            const row: usize = @as(usize, @intCast(y)) * wi;
            var sr: f32 = 0;
            var sg: f32 = 0;
            var sb: f32 = 0;
            var k: i32 = -rad;
            while (k <= rad) : (k += 1) {
                const p = src[row + @as(usize, @intCast(std.math.clamp(x0 + k, lo, hi)))];
                sr += @floatFromInt((p >> 16) & 0xff);
                sg += @floatFromInt((p >> 8) & 0xff);
                sb += @floatFromInt(p & 0xff);
            }
            var x = x0;
            while (x < x1) : (x += 1) {
                dst[row + @as(usize, @intCast(x))] = packBlur(sr, sg, sb, inv);
                const out = src[row + @as(usize, @intCast(std.math.clamp(x - rad, lo, hi)))];
                sr -= @floatFromInt((out >> 16) & 0xff);
                sg -= @floatFromInt((out >> 8) & 0xff);
                sb -= @floatFromInt(out & 0xff);
                const in = src[row + @as(usize, @intCast(std.math.clamp(x + rad + 1, lo, hi)))];
                sr += @floatFromInt((in >> 16) & 0xff);
                sg += @floatFromInt((in >> 8) & 0xff);
                sb += @floatFromInt(in & 0xff);
            }
        }
    }

    /// Vertical counterpart of boxBlurH; same region-clamped sliding window.
    fn boxBlurV(src: []const u32, dst: []u32, w: i32, x0: i32, x1: i32, y0: i32, y1: i32, rad: i32) void {
        if (rad <= 0 or x0 >= x1 or y0 >= y1) return;
        const wi: usize = @intCast(w);
        const inv: f32 = 1.0 / @as(f32, @floatFromInt(2 * rad + 1));
        const lo = y0;
        const hi = y1 - 1;
        var x = x0;
        while (x < x1) : (x += 1) {
            const ux: usize = @intCast(x);
            var sr: f32 = 0;
            var sg: f32 = 0;
            var sb: f32 = 0;
            var k: i32 = -rad;
            while (k <= rad) : (k += 1) {
                const p = src[@as(usize, @intCast(std.math.clamp(y0 + k, lo, hi))) * wi + ux];
                sr += @floatFromInt((p >> 16) & 0xff);
                sg += @floatFromInt((p >> 8) & 0xff);
                sb += @floatFromInt(p & 0xff);
            }
            var y = y0;
            while (y < y1) : (y += 1) {
                dst[@as(usize, @intCast(y)) * wi + ux] = packBlur(sr, sg, sb, inv);
                const out = src[@as(usize, @intCast(std.math.clamp(y - rad, lo, hi))) * wi + ux];
                sr -= @floatFromInt((out >> 16) & 0xff);
                sg -= @floatFromInt((out >> 8) & 0xff);
                sb -= @floatFromInt(out & 0xff);
                const in = src[@as(usize, @intCast(std.math.clamp(y + rad + 1, lo, hi))) * wi + ux];
                sr += @floatFromInt((in >> 16) & 0xff);
                sg += @floatFromInt((in >> 8) & 0xff);
                sb += @floatFromInt(in & 0xff);
            }
        }
    }

    /// Separable box blur (two radii, four passes) approximating a Gaussian of
    /// the backdrop around r. scratch holds at least 2 * width * height u32
    /// values and returns a buffer indexed like px; falls back to px if too small.
    pub fn blurBackdrop(self: *Canvas, r: Rect, blur: f32, scratch: []u32) []const u32 {
        const t_blur = perf.subBegin();
        defer perf.subEnd(.blur, t_blur);
        const n: usize = @intCast(@as(i64, self.width) * @as(i64, self.height));
        if (scratch.len < n * 2) return self.px;
        const tmp = scratch[0..n];
        const out = scratch[n .. n * 2];
        if (!(blur > 0) or r.w <= 0 or r.h <= 0) {
            @memcpy(out, self.px);
            return out;
        }
        // Radius is in device pixels, so the cap has to follow the canvas size
        // rather than a fixed 36: under 2x supersampling that old cap flattened
        // every strong blur into the same value.
        const cap: f32 = @min(160, @as(f32, @floatFromInt(@max(8, @divTrunc(@min(self.width, self.height), 4)))));
        const rad: i32 = @intFromFloat(@round(std.math.clamp(blur, 0, cap)));
        if (rad <= 0) {
            @memcpy(out, self.px);
            return out;
        }
        // Profiling: each glass surface blurs its own region + margin, so this
        // counter tracks real blurred pixels (region × 4 passes), not canvas size.
        const rad2: i32 = @max(1, @divTrunc(rad, 2));
        const margin: f32 = @as(f32, @floatFromInt(rad + rad2 + 1));
        // Only the part of the surface that survives clipping is ever composited,
        // so the blur region follows the clip as well: a small damage rect then
        // costs a small blur instead of the whole panel. The region still carries
        // a full `margin` of support around every pixel that gets written.
        const clip_exp = Rect.init(
            self.clip.x - margin,
            self.clip.y - margin,
            self.clip.w + margin * 2,
            self.clip.h + margin * 2,
        );
        const er = Rect.init(r.x - margin, r.y - margin, r.w + margin * 2, r.h + margin * 2)
            .intersect(Rect.init(0, 0, @floatFromInt(self.width), @floatFromInt(self.height)))
            .intersect(clip_exp);
        const x0: i32 = @intFromFloat(@floor(er.x));
        const y0: i32 = @intFromFloat(@floor(er.y));
        const x1: i32 = @intFromFloat(@ceil(er.right()));
        const y1: i32 = @intFromFloat(@ceil(er.bottom()));
        if (x1 <= x0 or y1 <= y0) {
            @memcpy(out, self.px);
            return out;
        }
        perf.countBlur(@as(f64, @floatFromInt(@as(i64, x1 - x0) * @as(i64, y1 - y0))) * 4.0);
        // Half-resolution blur pipeline: a frosted film only needs low
        // frequencies, so downsample the region 2x, run the four box passes on
        // a quarter of the pixels and bilinearly upsample back into `out`.
        // Callers keep sampling `out` in full-canvas coordinates.
        const hw: i32 = @divTrunc(self.width, 2) + 1;
        // Half-res buffers need room for the region padded to the half grid.
        const hn: usize = n / 4 + @as(usize, @intCast(self.width + self.height)) + 8;
        const half_a = tmp[0..hn];
        const half_b = tmp[hn .. hn * 2];
        Canvas.down2(self.px, half_a, self.width, hw, x0, x1, y0, y1);
        const hx0: i32 = @divFloor(x0, 2);
        const hy0: i32 = @divFloor(y0, 2);
        const hx1: i32 = @divFloor(x1 - 1, 2) + 1;
        const hy1: i32 = @divFloor(y1 - 1, 2) + 1;
        const rh: i32 = @max(1, @divTrunc(rad, 2));
        const rh2: i32 = @max(1, @divTrunc(rad2, 2));
        Canvas.boxBlurH(half_a, half_b, hw, hx0, hx1, hy0, hy1, rh);
        Canvas.boxBlurV(half_b, half_a, hw, hx0, hx1, hy0, hy1, rh);
        Canvas.boxBlurH(half_a, half_b, hw, hx0, hx1, hy0, hy1, rh2);
        Canvas.boxBlurV(half_b, half_a, hw, hx0, hx1, hy0, hy1, rh2);
        Canvas.up2(half_a, out, self.width, hw, x0, x1, y0, y1, hx0, hx1, hy0, hy1);
        return out;
    }

    /// 2x box downsample of [x0,x1) x [y0,y1) into a half-resolution buffer with
    /// stride `hw`. Edges clamp to the region so the buffer stays defined.
    fn down2(src: []const u32, dst: []u32, w: i32, hw: i32, x0: i32, x1: i32, y0: i32, y1: i32) void {
        if (x1 <= x0 or y1 <= y0) return;
        const wi: usize = @intCast(w);
        const hwi: usize = @intCast(hw);
        const hx0 = @divFloor(x0, 2);
        const hx1 = @divFloor(x1 - 1, 2) + 1;
        const hy0 = @divFloor(y0, 2);
        const hy1 = @divFloor(y1 - 1, 2) + 1;
        const y_hi = y1 - 1;
        const x_hi = x1 - 1;
        var hy = hy0;
        while (hy < hy1) : (hy += 1) {
            const ra: usize = @as(usize, @intCast(std.math.clamp(hy * 2, y0, y_hi))) * wi;
            const rb: usize = @as(usize, @intCast(std.math.clamp(hy * 2 + 1, y0, y_hi))) * wi;
            var hx = hx0;
            while (hx < hx1) : (hx += 1) {
                const xa: usize = @intCast(std.math.clamp(hx * 2, x0, x_hi));
                const xb: usize = @intCast(std.math.clamp(hx * 2 + 1, x0, x_hi));
                const p00 = src[ra + xa];
                const p01 = src[ra + xb];
                const p10 = src[rb + xa];
                const p11 = src[rb + xb];
                const r = (((p00 >> 16) & 0xff) + ((p01 >> 16) & 0xff) + ((p10 >> 16) & 0xff) + ((p11 >> 16) & 0xff)) >> 2;
                const g = (((p00 >> 8) & 0xff) + ((p01 >> 8) & 0xff) + ((p10 >> 8) & 0xff) + ((p11 >> 8) & 0xff)) >> 2;
                const b = ((p00 & 0xff) + (p01 & 0xff) + (p10 & 0xff) + (p11 & 0xff)) >> 2;
                dst[@as(usize, @intCast(hy)) * hwi + @as(usize, @intCast(hx))] = 0xff000000 | (r << 16) | (g << 8) | b;
            }
        }
    }

    /// Bilinear upsample of the half-resolution buffer back into the full-canvas
    /// `out` buffer over [x0,x1) x [y0,y1).
    fn up2(src: []const u32, dst: []u32, w: i32, hw: i32, x0: i32, x1: i32, y0: i32, y1: i32, hx0: i32, hx1: i32, hy0: i32, hy1: i32) void {
        if (x1 <= x0 or y1 <= y0) return;
        const wi: usize = @intCast(w);
        const hwi: usize = @intCast(hw);
        const x_last = hx1 - 1;
        const y_last = hy1 - 1;
        var y = y0;
        while (y < y1) : (y += 1) {
            var fy: f32 = (@as(f32, @floatFromInt(y)) + 0.5) * 0.5 - 0.5;
            if (fy < @as(f32, @floatFromInt(hy0))) fy = @as(f32, @floatFromInt(hy0));
            if (fy > @as(f32, @floatFromInt(y_last))) fy = @as(f32, @floatFromInt(y_last));
            const iy0 = @as(i32, @intFromFloat(@floor(fy)));
            const iy1 = std.math.clamp(iy0 + 1, hy0, y_last);
            const wy: u32 = @intFromFloat((fy - @floor(fy)) * 256.0);
            const r0: usize = @as(usize, @intCast(std.math.clamp(iy0, hy0, y_last))) * hwi;
            const r1: usize = @as(usize, @intCast(iy1)) * hwi;
            const drow: usize = @as(usize, @intCast(y)) * wi;
            var x = x0;
            while (x < x1) : (x += 1) {
                var fx: f32 = (@as(f32, @floatFromInt(x)) + 0.5) * 0.5 - 0.5;
                if (fx < @as(f32, @floatFromInt(hx0))) fx = @as(f32, @floatFromInt(hx0));
                if (fx > @as(f32, @floatFromInt(x_last))) fx = @as(f32, @floatFromInt(x_last));
                const ix0 = @as(i32, @intFromFloat(@floor(fx)));
                const ix1 = std.math.clamp(ix0 + 1, hx0, x_last);
                const wx: u32 = @intFromFloat((fx - @floor(fx)) * 256.0);
                const c0: usize = @intCast(std.math.clamp(ix0, hx0, x_last));
                const c1: usize = @intCast(ix1);
                const iwx: u32 = 256 - wx;
                const iwy: u32 = 256 - wy;
                const a = src[r0 + c0];
                const b = src[r0 + c1];
                const c = src[r1 + c0];
                const d = src[r1 + c1];
                const r = lerpChan(a, b, c, d, iwx, wx, iwy, wy, 16);
                const g = lerpChan(a, b, c, d, iwx, wx, iwy, wy, 8);
                const bl = lerpChan(a, b, c, d, iwx, wx, iwy, wy, 0);
                dst[drow + @as(usize, @intCast(x))] = 0xff000000 | (r << 16) | (g << 8) | bl;
            }
        }
    }

    /// One channel of a 4-tap bilinear interpolate (fixed point, 1/256 steps).
    inline fn lerpChan(a: u32, b: u32, c: u32, d: u32, iwx: u32, wx: u32, iwy: u32, wy: u32, comptime shift: u5) u32 {
        const t0 = (((a >> shift) & 0xff) * iwx + ((b >> shift) & 0xff) * wx) >> 8;
        const t1 = (((c >> shift) & 0xff) * iwx + ((d >> shift) & 0xff) * wx) >> 8;
        return (t0 * iwy + t1 * wy) >> 8;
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
        if (r.intersect(self.clip).isEmpty()) return;
        const blurred = self.blurBackdrop(r, blur, scratch);
        const t_comp = perf.subBegin();
        defer perf.subEnd(.composite, t_comp);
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
                // Directional rim light (upper left) has to fall off continuously
                // around the silhouette; picking a strength per quadrant leaves a
                // visible step in the highlight along the top edge.
                const rim_dir = 0.30 + 0.70 * rimLight(qx, qy, px - cx, py - cy);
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

    /// macOS-style liquid glass: the backdrop is blurred, then the slab bends it
    /// near the silhouette (lens bevel), pours a tint whose density follows the
    /// backdrop's brightness, and catches a specular line that wraps the shape.
    /// Reference material: macOS 26/27 "Liquid Glass" panels.
    pub fn liquidGlass(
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
        if (r.intersect(self.clip).isEmpty()) return;
        const blurred = self.blurBackdrop(r, blur, scratch);
        const t_comp = perf.subBegin();
        defer perf.subEnd(.composite, t_comp);
        const canvas_r = Rect.init(0, 0, @floatFromInt(self.width), @floatFromInt(self.height));
        const bb = r.intersect(self.clip).intersect(canvas_r);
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
        const hi = std.math.clamp(highlight, 0, 1);
        const inv_h = if (r.h > 0) 1.0 / r.h else 0;
        // Width of the lens band and how far the bevel displaces the backdrop.
        const lens_w: f32 = glassLensWidth(rad);
        const lens_k: f32 = lens_w * GLASS_LENS_K;
        const wi: usize = @intCast(self.width);
        const fw_last: f32 = @floatFromInt(self.width - 1);
        const fh_last: f32 = @floatFromInt(self.height - 1);
        // Deep inside the surface the lens has no displacement, no rim light and
        // no bevel left, so the whole per-pixel SDF/normal/rim path collapses to
        // "sample this pixel, pour tint, blend". Compute that flat core per row
        // and run a tight loop over it instead of the general path.
        // Everything the general path adds over "sample + tint" (lens bend, rim
        // light, bevel, bloom) is driven purely by the signed distance and dies
        // out by `core_depth` inside the edge. Beyond that depth the pixel is a
        // flat film: sample, pour tint, milk, top glow. Split each row into that
        // flat core and the thin edge band, and run the core as 8-wide SIMD.
        const core_depth = @max(lens_w * 1.6, 3.4);
        const core_r = rad - core_depth;
        const inv_255 = 1.0 / 255.0;
        const tr: f32 = @floatFromInt(tint.r);
        const tg: f32 = @floatFromInt(tint.g);
        const tb: f32 = @floatFromInt(tint.b);
        const ta_v: @Vector(8, f32) = @splat(ta);
        const tr_v: @Vector(8, f32) = @splat(tr);
        const tg_v: @Vector(8, f32) = @splat(tg);
        const tb_v: @Vector(8, f32) = @splat(tb);
        const zero_v: @Vector(8, f32) = @splat(0);
        const one_v: @Vector(8, f32) = @splat(1);
        const c_milkr: @Vector(8, f32) = @splat(GLASS_MILK_R);
        const c_milkg: @Vector(8, f32) = @splat(GLASS_MILK_G);
        const c_milkb: @Vector(8, f32) = @splat(GLASS_MILK_B);
        const c255_v: @Vector(8, f32) = @splat(255.0);
        const inv255_v: @Vector(8, f32) = @splat(inv_255);
        const lim_v: @Vector(8, f32) = @splat(0.95);
        const vr_lr: @Vector(8, f32) = @splat(0.2126);
        const vg_lg: @Vector(8, f32) = @splat(0.7152);
        const vb_lb: @Vector(8, f32) = @splat(0.0722);
        const v_base: @Vector(8, f32) = @splat(GLASS_A_BASE);
        const v_lum: @Vector(8, f32) = @splat(GLASS_A_LUM);
        const v_milkdark: @Vector(8, f32) = @splat(GLASS_MILK_DARK);
        const v_alpha: @Vector(8, u32) = @splat(0xff000000);
        const sh8: @Vector(8, u32) = @splat(8);
        const sh16: @Vector(8, u32) = @splat(16);
        const mask_v: @Vector(8, u32) = @splat(0xff);
        var y = y0;
        while (y < y1) : (y += 1) {
            const py = @as(f32, @floatFromInt(y)) + 0.5;
            const v = std.math.clamp((py - r.y) * inv_h, 0, 1);
            const top_glow = hi * GLASS_TOP_GLOW * (1 - v) * (1 - v);
            const milk_row = GLASS_MILK + GLASS_MILK_TOP * (1 - v);
            const dyp = py - cy;
            const qy = @abs(dyp) - (hh - rad);
            // Flat-core x span for this row (distance <= -core_depth).
            var fx0: i32 = 0;
            var fx1: i32 = 0;
            {
                var half_span: f32 = 0;
                if (qy <= 0) {
                    half_span = hw - core_depth;
                } else if (qy < core_r) {
                    half_span = @sqrt(core_r * core_r - qy * qy);
                }
                if (half_span > 0) {
                    fx0 = @intFromFloat(@ceil(cx - half_span));
                    fx1 = @intFromFloat(@floor(cx + half_span));
                    if (fx0 < x0) fx0 = x0;
                    if (fx1 > x1) fx1 = x1;
                }
            }
            if (fx0 < fx1) {
                // ---- flat core ----
                const row_base: usize = @as(usize, @intCast(y)) * wi;
                var x = fx0;
                const glow_v: @Vector(8, f32) = @splat(top_glow);
                const milk_v: @Vector(8, f32) = @splat(milk_row);
                while (x + 8 <= fx1) : (x += 8) {
                    const off = row_base + @as(usize, @intCast(x));
                    const pv: @Vector(8, u32) = @as(*const [8]u32, @ptrCast(@alignCast(blurred.ptr + off))).*;
                    const vr: @Vector(8, f32) = @floatFromInt((pv >> sh16) & mask_v);
                    const vg: @Vector(8, f32) = @floatFromInt((pv >> sh8) & mask_v);
                    const vb: @Vector(8, f32) = @floatFromInt(pv & mask_v);
                    const lum = (vr * vr_lr + vg * vg_lg + vb * vb_lb) * inv255_v;
                    const a_eff = @min(@max(ta_v * (v_base + lum * v_lum), zero_v), lim_v);
                    const ia = one_v - a_eff;
                    const milk = milk_v + (one_v - lum) * v_milkdark;
                    var cr = tr_v * a_eff + vr * ia;
                    var cg = tg_v * a_eff + vg * ia;
                    var cb = tb_v * a_eff + vb * ia;
                    cr += (c_milkr - cr) * milk;
                    cg += (c_milkg - cg) * milk;
                    cb += (c_milkb - cb) * milk;
                    cr += (c255_v - cr) * glow_v;
                    cg += (c255_v - cg) * glow_v;
                    cb += (c255_v - cb) * glow_v;
                    const qr: @Vector(8, u32) = @intFromFloat(cr);
                    const qg: @Vector(8, u32) = @intFromFloat(cg);
                    const qb: @Vector(8, u32) = @intFromFloat(cb);
                    const out_v = v_alpha | (qr << sh16) | (qg << sh8) | qb;
                    @as(*[8]u32, @ptrCast(@alignCast(self.px.ptr + off))).* = out_v;
                }
                while (x < fx1) : (x += 1) {
                    const src = blurred[row_base + @as(usize, @intCast(x))];
                    const sr: f32 = @floatFromInt((src >> 16) & 0xff);
                    const sg: f32 = @floatFromInt((src >> 8) & 0xff);
                    const sb: f32 = @floatFromInt(src & 0xff);
                    const lum = (0.2126 * sr + 0.7152 * sg + 0.0722 * sb) * inv_255;
                    const a_eff = glassFilm(ta, lum);
                    const ia = 1.0 - a_eff;
                    const milk = milk_row + GLASS_MILK_DARK * (1 - lum);
                    var cr = tr * a_eff + sr * ia;
                    var cg = tg * a_eff + sg * ia;
                    var cb = tb * a_eff + sb * ia;
                    cr += (GLASS_MILK_R - cr) * milk;
                    cg += (GLASS_MILK_G - cg) * milk;
                    cb += (GLASS_MILK_B - cb) * milk;
                    if (top_glow > 0) {
                        cr += (255.0 - cr) * top_glow;
                        cg += (255.0 - cg) * top_glow;
                        cb += (255.0 - cb) * top_glow;
                    }
                    self.writeBlend(x, y, .{
                        .r = @intFromFloat(cr),
                        .g = @intFromFloat(cg),
                        .b = @intFromFloat(cb),
                        .a = 255,
                    }, 1.0);
                }
            }
            // ---- rim / lens band around and beside the core ----
            var x = x0;
            while (x < x1) : (x += 1) {
                if (x >= fx0 and x < fx1) {
                    x = fx1;
                    if (x >= x1) break;
                }
                const px = @as(f32, @floatFromInt(x)) + 0.5;
                const cov = roundBoxCoverage(cx, cy, hw, hh, rad, px, py);
                if (cov <= 0) continue;
                const qx = @abs(px - cx) - (hw - rad);
                const mx = @max(qx, 0);
                const my = @max(qy, 0);
                const dist = @sqrt(mx * mx + my * my) + @min(@max(qx, qy), 0) - rad;
                const nrm = sdfNormal(qx, qy, px - cx, py - cy);
                const edge = std.math.clamp(1.0 + dist / lens_w, 0, 1);
                const bend = edge * edge * (3.0 - 2.0 * edge);
                const sx = std.math.clamp(@round(px - nrm[0] * lens_k * bend), 0, fw_last);
                const sy = std.math.clamp(@round(py - nrm[1] * lens_k * bend), 0, fh_last);
                const src = blurred[@as(usize, @intFromFloat(sy)) * wi + @as(usize, @intFromFloat(sx))];
                const sr: f32 = @floatFromInt((src >> 16) & 0xff);
                const sg: f32 = @floatFromInt((src >> 8) & 0xff);
                const sb: f32 = @floatFromInt(src & 0xff);
                const lum = (0.2126 * sr + 0.7152 * sg + 0.0722 * sb) / 255.0;
                // Adaptive pour: bright backdrops get a dense film (labels stay
                // readable), dark ones a thinner one so the glass keeps a glow.
                const a_eff = glassFilm(ta, lum);
                const ia = 1.0 - a_eff;
                var cr = @as(f32, @floatFromInt(tint.r)) * a_eff + sr * ia;
                var cg = @as(f32, @floatFromInt(tint.g)) * a_eff + sg * ia;
                var cb = @as(f32, @floatFromInt(tint.b)) * a_eff + sb * ia;
                const milk = GLASS_MILK + GLASS_MILK_DARK * (1 - lum) + GLASS_MILK_TOP * (1 - v);
                cr += (GLASS_MILK_R - cr) * milk;
                cg += (GLASS_MILK_G - cg) * milk;
                cb += (GLASS_MILK_B - cb) * milk;
                const dirw = GLASS_DIRW_FLOOR + (1.0 - GLASS_DIRW_FLOOR) * rimLight(qx, qy, px - cx, py - cy);
                const bevel = std.math.clamp(1.0 - @abs(dist + 1.3) / 2.1, 0, 1);
                const bloom = std.math.clamp(1.0 + dist / (lens_w * 1.6), 0, 1);
                const spec = std.math.clamp(
                    top_glow + hi * (GLASS_BEVEL * bevel + GLASS_BLOOM * bloom * bloom) * dirw,
                    0,
                    GLASS_SPEC_MAX,
                );
                cr += (255.0 - cr) * spec;
                cg += (255.0 - cg) * spec;
                cb += (255.0 - cb) * spec;
                self.writeBlend(x, y, .{
                    .r = @intFromFloat(cr),
                    .g = @intFromFloat(cg),
                    .b = @intFromFloat(cb),
                    .a = 255,
                }, cov);
            }
        }
        if (border.a > 0) self.strokeRoundRect(r, rad, 1.0, border);
        if (hi > 0) self.strokeRoundRect(r.inset(1.0, 1.0), @max(0.5, rad - 1.0), 1.0, withAlpha(0xffffff, 0.09 * hi));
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
