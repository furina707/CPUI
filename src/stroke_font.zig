//! Procedural SF-style bold font built on FontBuilder.
//! Glyphs are defined as stroked centerlines (lines and arcs); each stroke
//! segment becomes a rounded capsule contour. Because CPUI's rasterizer and
//! FreeType both use the non-zero winding rule, overlapping capsules merge
//! cleanly into a uniform bold, rounded sans-serif of Apple SF Pro Rounded
//! proportions - no hand-tuned Bezier outlines required.
const std = @import("std");
const fb_mod = @import("font_builder.zig");
const Point = fb_mod.Point;
const Vec2 = struct { x: f32, y: f32 };

const CAP: f32 = 700; // cap height
const XH: f32 = 520; // x-height
const DESC: f32 = -190; // descender
const SW: f32 = 118; // bold stroke width
const HA: f32 = SW * 0.5; // half stroke
const R: f32 = CAP * 0.5; // round bowl radius

/// Collect capsule contours for a glyph; convert to integer FontBuilder points.
const Pen = struct {
    alloc: std.mem.Allocator,
    contours: std.ArrayListUnmanaged([]Point) = .empty,
    cur: std.ArrayListUnmanaged(Point) = .empty,
    w: f32 = SW,

    fn deinit(self: *Pen) void {
        for (self.contours.items) |c| self.alloc.free(c);
        self.contours.deinit(self.alloc);
        self.cur.deinit(self.alloc);
    }

    fn finish(self: *Pen) !void {
        if (self.cur.items.len > 0) {
            try self.contours.append(self.alloc, try self.cur.toOwnedSlice(self.alloc));
            self.cur = .empty;
        }
    }

    fn pt(self: *Pen, x: f32, y: f32, on: bool) !void {
        try self.cur.append(self.alloc, .{
            .x = @intFromFloat(@round(x)),
            .y = @intFromFloat(@round(y)),
            .on_curve = on,
        });
    }

    /// One rounded capsule from a to b (uniform winding = CCW).
    fn seg(self: *Pen, ax: f32, ay: f32, bx: f32, by: f32) !void {
        const dx = bx - ax;
        const dy = by - ay;
        const len = @sqrt(dx * dx + dy * dy);
        const h = self.w * 0.5;
        if (len < 0.01) return self.disc(ax, ay, h);
        const nx = -dy / len * h;
        const ny = dx / len * h;
        const ang = std.math.atan2(dy, dx);
        // a+n -> b+n -> round cap at b -> b-n -> a-n -> round cap at a
        try self.pt(ax + nx, ay + ny, true);
        try self.pt(bx + nx, by + ny, true);
        var i: usize = 1;
        while (i <= 6) : (i += 1) {
            const t = ang + std.math.pi * 0.5 - std.math.pi * @as(f32, @floatFromInt(i)) / 6.0;
            try self.pt(bx + @cos(t) * h, by + @sin(t) * h, true);
        }
        try self.pt(ax - nx, ay - ny, true);
        i = 1;
        while (i <= 6) : (i += 1) {
            const t = ang - std.math.pi * 0.5 - std.math.pi * @as(f32, @floatFromInt(i)) / 6.0;
            try self.pt(ax + @cos(t) * h, ay + @sin(t) * h, true);
        }
        try self.finish();
    }

    fn disc(self: *Pen, cx: f32, cy: f32, r: f32) !void {
        var i: usize = 0;
        while (i < 12) : (i += 1) {
            const t = 2.0 * std.math.pi * @as(f32, @floatFromInt(i)) / 12.0;
            try self.pt(cx + @cos(t) * r, cy + @sin(t) * r, true);
        }
        try self.finish();
    }

    /// Polyline of connected segments.
    fn poly(self: *Pen, pts: []const Vec2) !void {
        var i: usize = 1;
        while (i < pts.len) : (i += 1) {
            try self.seg(pts[i - 1].x, pts[i - 1].y, pts[i].x, pts[i].y);
        }
    }

    /// Elliptical arc from angle a0 to a1 (degrees, y up).
    fn arc(self: *Pen, cx: f32, cy: f32, rx: f32, ry: f32, a0: f32, a1: f32, steps: usize) !void {
        var prev = Vec2{
            .x = cx + @cos(a0 * std.math.pi / 180.0) * rx,
            .y = cy + @sin(a0 * std.math.pi / 180.0) * ry,
        };
        var i: usize = 1;
        while (i <= steps) : (i += 1) {
            const a = (a0 + (a1 - a0) * @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(steps))) * std.math.pi / 180.0;
            const cur = Vec2{ .x = cx + @cos(a) * rx, .y = cy + @sin(a) * ry };
            try self.seg(prev.x, prev.y, cur.x, cur.y);
            prev = cur;
        }
    }

    fn line(self: *Pen, ax: f32, ay: f32, bx: f32, by: f32) !void {
        try self.seg(ax, ay, bx, by);
    }

    fn push(self: *Pen, fb: *fb_mod.FontBuilder, cp: u21, advance: u16) !void {
        try self.finish();
        const slices = try self.alloc.alloc([]const Point, self.contours.items.len);
        defer self.alloc.free(slices);
        @memcpy(slices, self.contours.items);
        try fb.addGlyph(cp, advance, slices);
        for (self.contours.items) |c| self.alloc.free(c);
        self.contours.clearRetainingCapacity();
    }
};

/// Build a complete ASCII bold font in Apple SF Pro Rounded style.
pub fn buildSfBold(alloc: std.mem.Allocator) !fb_mod.FontBuilder {
    var fb = fb_mod.FontBuilder.init(alloc);
    errdefer fb.deinit();
    fb.units_per_em = 1000;
    fb.ascent = 800;
    fb.descent = -200;
    var p = Pen{ .alloc = alloc };
    defer p.deinit();
    try buildAll(&p, &fb);
    return fb;
}

fn buildAll(p: *Pen, fb: *fb_mod.FontBuilder) !void {
    // ---- Uppercase ----
    // A
    try p.line(90, 0, 350, CAP);
    try p.line(350, CAP, 610, 0);
    try p.line(180, 240, 520, 240);
    try p.push(fb, 'A', 700);
    // B
    try p.line(130, 0, 130, CAP);
    try p.line(130, CAP, 380, CAP);
    try p.arc(380, 525, 170, 175, 90, -90, 8);
    try p.line(130, 350, 380, 350);
    try p.line(130, 0, 390, 0);
    try p.arc(390, 175, 180, 175, -90, -270, 8);
    try p.push(fb, 'B', 680);
    // C
    try p.arc(380, 350, 280, 350, 40, 320, 14);
    try p.push(fb, 'C', 740);
    // D
    try p.line(130, 0, 130, CAP);
    try p.line(130, CAP, 330, CAP);
    try p.arc(330, 350, 280, 350, 90, -90, 10);
    try p.line(130, 0, 330, 0);
    try p.push(fb, 'D', 760);
    // E
    try p.line(130, 0, 130, CAP);
    try p.line(130, CAP, 570, CAP);
    try p.line(130, 350, 510, 350);
    try p.line(130, 0, 570, 0);
    try p.push(fb, 'E', 660);
    // F
    try p.line(130, 0, 130, CAP);
    try p.line(130, CAP, 570, CAP);
    try p.line(130, 350, 500, 350);
    try p.push(fb, 'F', 620);
    // G
    try p.arc(380, 350, 280, 350, 40, 325, 14);
    try p.line(660, 340, 660, 120);
    try p.line(660, 120, 420, 120);
    try p.push(fb, 'G', 780);
    // H
    try p.line(130, 0, 130, CAP);
    try p.line(590, 0, 590, CAP);
    try p.line(130, 350, 590, 350);
    try p.push(fb, 'H', 720);
    // I
    try p.line(200, 0, 200, CAP);
    try p.push(fb, 'I', 400);
    // J
    try p.line(480, CAP, 480, 160);
    try p.arc(310, 160, 170, 160, 0, -180, 8);
    try p.push(fb, 'J', 580);
    // K
    try p.line(130, 0, 130, CAP);
    try p.line(580, CAP, 140, 310);
    try p.line(290, 220, 600, 0);
    try p.push(fb, 'K', 700);
    // L
    try p.line(130, CAP, 130, 0);
    try p.line(130, 0, 560, 0);
    try p.push(fb, 'L', 610);
    // M
    try p.line(110, 0, 110, CAP);
    try p.line(110, CAP, 420, 220);
    try p.line(420, 220, 730, CAP);
    try p.line(730, CAP, 730, 0);
    try p.push(fb, 'M', 840);
    // N
    try p.line(130, 0, 130, CAP);
    try p.line(130, CAP, 590, 0);
    try p.line(590, 0, 590, CAP);
    try p.push(fb, 'N', 720);
    // O
    try p.arc(380, 350, 290, 350, 0, 360, 20);
    try p.push(fb, 'O', 780);
    // P
    try p.line(130, 0, 130, CAP);
    try p.line(130, CAP, 390, CAP);
    try p.arc(390, 510, 180, 190, 90, -90, 8);
    try p.line(130, 320, 390, 320);
    try p.push(fb, 'P', 660);
    // Q
    try p.arc(380, 350, 290, 350, 0, 360, 20);
    try p.line(480, 160, 710, -60);
    try p.push(fb, 'Q', 790);
    // R
    try p.line(130, 0, 130, CAP);
    try p.line(130, CAP, 390, CAP);
    try p.arc(390, 510, 180, 190, 90, -90, 8);
    try p.line(130, 320, 390, 320);
    try p.line(360, 310, 610, 0);
    try p.push(fb, 'R', 700);
    // S
    try p.arc(360, 525, 220, 175, 25, 270, 10);
    try p.arc(360, 175, 230, 175, 90, -160, 10);
    try p.push(fb, 'S', 680);
    // T
    try p.line(80, CAP, 640, CAP);
    try p.line(360, CAP, 360, 0);
    try p.push(fb, 'T', 700);
    // U
    try p.line(130, CAP, 130, 200);
    try p.arc(360, 200, 230, 200, 180, 360, 10);
    try p.line(590, 200, 590, CAP);
    try p.push(fb, 'U', 720);
    // V
    try p.line(100, CAP, 360, 0);
    try p.line(360, 0, 620, CAP);
    try p.push(fb, 'V', 700);
    // W
    try p.line(80, CAP, 260, 0);
    try p.line(260, 0, 460, 470);
    try p.line(460, 470, 660, 0);
    try p.line(660, 0, 840, CAP);
    try p.push(fb, 'W', 920);
    // X
    try p.line(120, CAP, 600, 0);
    try p.line(600, CAP, 120, 0);
    try p.push(fb, 'X', 700);
    // Y
    try p.line(110, CAP, 360, 340);
    try p.line(610, CAP, 360, 340);
    try p.line(360, 340, 360, 0);
    try p.push(fb, 'Y', 700);
    // Z
    try p.line(120, CAP, 600, CAP);
    try p.line(600, CAP, 120, 0);
    try p.line(120, 0, 600, 0);
    try p.push(fb, 'Z', 680);

    // ---- Lowercase ----
    // a (single-storey, SF Rounded style)
    try p.arc(270, 260, 180, 260, 0, 360, 16);
    try p.line(450, XH, 450, 0);
    try p.push(fb, 'a', 620);
    // b
    try p.line(130, 0, 130, 780);
    try p.arc(310, 260, 180, 260, 90, -270, 16);
    try p.push(fb, 'b', 620);
    // c
    try p.arc(300, 260, 200, 260, 40, 320, 12);
    try p.push(fb, 'c', 560);
    // d
    try p.line(490, 0, 490, 780);
    try p.arc(310, 260, 180, 260, 90, 270, 16);
    try p.push(fb, 'd', 620);
    // e
    try p.arc(300, 260, 200, 260, -15, 290, 16);
    try p.line(110, 250, 490, 250);
    try p.push(fb, 'e', 600);
    // f
    try p.arc(280, 580, 150, 200, 0, 180, 8);
    try p.line(130, 580, 130, 0);
    try p.line(60, XH, 340, XH);
    try p.push(fb, 'f', 420);
    // g (single-storey)
    try p.arc(270, 260, 180, 260, 0, 360, 16);
    try p.line(450, XH, 450, -110);
    try p.arc(280, -110, 170, 120, 0, -170, 8);
    try p.push(fb, 'g', 620);
    // h
    try p.line(130, 0, 130, 780);
    try p.arc(310, 310, 180, 210, 180, 0, 8);
    try p.line(490, 310, 490, 0);
    try p.push(fb, 'h', 620);
    // i
    try p.line(160, 0, 160, XH);
    try p.disc(160, 690, SW * 0.62);
    try p.push(fb, 'i', 320);
    // j
    try p.line(270, 0, 270, XH);
    try p.arc(180, -110, 90, 110, 0, -170, 6);
    try p.disc(270, 690, SW * 0.62);
    try p.push(fb, 'j', 340);
    // k
    try p.line(130, 0, 130, 780);
    try p.line(470, XH, 140, 230);
    try p.line(270, 150, 500, 0);
    try p.push(fb, 'k', 580);
    // l
    try p.line(160, 0, 160, 780);
    try p.push(fb, 'l', 320);
    // m
    try p.line(110, 0, 110, XH);
    try p.arc(270, 310, 160, 210, 180, 0, 8);
    try p.line(430, 310, 430, 0);
    try p.arc(590, 310, 160, 210, 180, 0, 8);
    try p.line(750, 310, 750, 0);
    try p.push(fb, 'm', 860);
    // n
    try p.line(130, 0, 130, XH);
    try p.arc(310, 310, 180, 210, 180, 0, 8);
    try p.line(490, 310, 490, 0);
    try p.push(fb, 'n', 620);
    // o
    try p.arc(300, 260, 200, 260, 0, 360, 16);
    try p.push(fb, 'o', 620);
    // p
    try p.line(130, DESC, 130, XH);
    try p.arc(310, 260, 180, 260, 90, -270, 16);
    try p.push(fb, 'p', 620);
    // q
    try p.line(490, DESC, 490, XH);
    try p.arc(310, 260, 180, 260, 90, 270, 16);
    try p.push(fb, 'q', 620);
    // r
    try p.line(130, 0, 130, XH);
    try p.arc(290, 330, 160, 190, 180, 60, 6);
    try p.push(fb, 'r', 440);
    // s
    try p.arc(280, 390, 160, 130, 25, 270, 8);
    try p.arc(280, 130, 170, 130, 90, -160, 8);
    try p.push(fb, 's', 540);
    // t
    try p.line(200, 0, 200, 680);
    try p.line(80, XH, 400, XH);
    try p.arc(300, -60, 100, 60, 0, -90, 4);
    try p.push(fb, 't', 440);
    // u
    try p.line(130, XH, 130, 210);
    try p.arc(310, 210, 180, 210, 180, 360, 8);
    try p.line(490, XH, 490, 0);
    try p.push(fb, 'u', 620);
    // v
    try p.line(100, XH, 300, 0);
    try p.line(300, 0, 500, XH);
    try p.push(fb, 'v', 580);
    // w
    try p.line(80, XH, 220, 0);
    try p.line(220, 0, 360, 350);
    try p.line(360, 350, 500, 0);
    try p.line(500, 0, 640, XH);
    try p.push(fb, 'w', 720);
    // x
    try p.line(110, XH, 470, 0);
    try p.line(470, XH, 110, 0);
    try p.push(fb, 'x', 560);
    // y
    try p.line(100, XH, 300, 0);
    try p.line(500, XH, 220, DESC);
    try p.push(fb, 'y', 580);
    // z
    try p.line(110, XH, 470, XH);
    try p.line(470, XH, 110, 0);
    try p.line(110, 0, 470, 0);
    try p.push(fb, 'z', 560);

    // ---- Digits (tabular width 620) ----
    // 0
    try p.arc(310, 350, 210, 350, 0, 360, 18);
    try p.line(160, 90, 460, 610);
    try p.push(fb, '0', 620);
    // 1
    try p.line(180, 520, 340, CAP);
    try p.line(340, CAP, 340, 0);
    try p.line(170, 0, 510, 0);
    try p.push(fb, '1', 620);
    // 2
    try p.arc(310, 495, 205, 205, 160, -20, 12);
    try p.line(503, 425, 120, 0);
    try p.line(120, 0, 510, 0);
    try p.push(fb, '2', 620);
    // 3
    try p.arc(310, 525, 190, 175, 150, -70, 12);
    try p.arc(310, 175, 200, 175, 80, -160, 10);
    try p.push(fb, '3', 620);
    // 4
    try p.line(410, 0, 410, CAP);
    try p.line(410, CAP, 110, 210);
    try p.line(110, 210, 520, 210);
    try p.push(fb, '4', 620);
    // 5
    try p.line(490, CAP, 170, CAP);
    try p.line(170, CAP, 150, 390);
    try p.arc(310, 200, 190, 200, 130, 360, 12);
    try p.push(fb, '5', 620);
    // 6
    try p.arc(310, 220, 185, 220, 0, 360, 14);
    try p.arc(320, 490, 180, 210, 180, 30, 8);
    try p.push(fb, '6', 620);
    // 7
    try p.line(110, CAP, 520, CAP);
    try p.line(520, CAP, 230, 0);
    try p.push(fb, '7', 620);
    // 8
    try p.arc(310, 520, 180, 180, 0, 360, 14);
    try p.arc(310, 175, 205, 175, 0, 360, 14);
    try p.push(fb, '8', 620);
    // 9
    try p.arc(310, 480, 185, 220, 0, 360, 14);
    try p.arc(300, 210, 180, 210, 0, -150, 8);
    try p.push(fb, '9', 620);

    // ---- Space & punctuation (all 33 ASCII non-alphanumerics) ----
    try p.push(fb, ' ', 300);
    // !
    try p.line(160, 40, 160, 220);
    try p.disc(160, 560, SW * 0.58);
    try p.push(fb, '!', 340);
    // "
    try p.line(130, 420, 180, 660);
    try p.line(320, 420, 370, 660);
    try p.push(fb, '"', 480);
    // #
    try p.line(190, 0, 150, CAP);
    try p.line(430, 0, 390, CAP);
    try p.line(70, 230, 490, 230);
    try p.line(50, 470, 470, 470);
    try p.push(fb, '#', 580);
    // $
    try p.arc(280, 515, 160, 165, 20, 270, 8);
    try p.arc(280, 185, 170, 165, 90, -160, 8);
    try p.line(280, 760, 280, -60);
    try p.push(fb, '$', 580);
    // %
    try p.arc(160, 530, 110, 110, 0, 360, 10);
    try p.arc(420, 170, 110, 110, 0, 360, 10);
    try p.line(100, 0, 490, CAP);
    try p.push(fb, '%', 620);
    // &
    try p.arc(280, 490, 150, 190, 30, 360, 12);
    try p.arc(280, 180, 190, 180, 0, 360, 14);
    try p.line(430, 260, 520, 0);
    try p.push(fb, '&', 660);
    // '
    try p.line(150, 420, 190, 660);
    try p.push(fb, '\'', 260);
    // (
    try p.arc(350, 350, 200, 400, 110, 250, 10);
    try p.push(fb, '(', 440);
    // )
    try p.arc(90, 350, 200, 400, -70, 70, 10);
    try p.push(fb, ')', 440);
    // *
    try p.line(280, 180, 280, 620);
    try p.line(110, 280, 450, 520);
    try p.line(110, 520, 450, 280);
    try p.push(fb, '*', 560);
    // +
    try p.line(80, 350, 480, 350);
    try p.line(280, 150, 280, 550);
    try p.push(fb, '+', 560);
    // ,
    try p.line(180, 110, 90, -80);
    try p.push(fb, ',', 300);
    // -
    try p.line(100, 330, 420, 330);
    try p.push(fb, '-', 520);
    // .
    try p.disc(160, 60, SW * 0.58);
    try p.push(fb, '.', 300);
    // /
    try p.line(100, -40, 420, 740);
    try p.push(fb, '/', 500);
    // :
    try p.disc(160, 60, SW * 0.58);
    try p.disc(160, 340, SW * 0.58);
    try p.push(fb, ':', 300);
    // ;
    try p.disc(160, 340, SW * 0.58);
    try p.line(180, 110, 90, -80);
    try p.push(fb, ';', 300);
    // <
    try p.line(420, 520, 100, 330);
    try p.line(100, 330, 420, 140);
    try p.push(fb, '<', 520);
    // =
    try p.line(100, 230, 440, 230);
    try p.line(100, 450, 440, 450);
    try p.push(fb, '=', 540);
    // >
    try p.line(100, 520, 420, 330);
    try p.line(420, 330, 100, 140);
    try p.push(fb, '>', 520);
    // ?
    try p.arc(260, 510, 180, 190, 170, -20, 10);
    try p.line(420, 440, 260, 240);
    try p.disc(260, 60, SW * 0.58);
    try p.push(fb, '?', 560);
    // @
    try p.arc(340, 350, 260, 310, 0, 360, 18);
    try p.arc(340, 350, 130, 160, 0, 360, 12);
    try p.line(470, 260, 470, 490);
    try p.arc(380, 490, 90, 90, 0, 180, 6);
    try p.push(fb, '@', 760);
    // [
    try p.line(380, -40, 380, 740);
    try p.line(380, 740, 120, 740);
    try p.line(380, -40, 120, -40);
    try p.push(fb, '[', 460);
    // \
    try p.line(100, 740, 420, -40);
    try p.push(fb, '\\', 500);
    // ]
    try p.line(120, -40, 120, 740);
    try p.line(120, 740, 380, 740);
    try p.line(120, -40, 380, -40);
    try p.push(fb, ']', 460);
    // ^
    try p.line(100, 390, 280, 660);
    try p.line(280, 660, 460, 390);
    try p.push(fb, '^', 560);
    // _
    try p.line(80, -80, 460, -80);
    try p.push(fb, '_', 540);
    // `
    try p.line(230, 660, 360, 470);
    try p.push(fb, '`', 340);
    // {
    try p.arc(340, 560, 130, 160, 90, 180, 5);
    try p.line(210, 400, 140, 350);
    try p.arc(260, 160, 120, 190, 180, 270, 5);
    try p.push(fb, '{', 480);
    // |
    try p.line(160, -100, 160, 800);
    try p.push(fb, '|', 320);
    // }
    try p.arc(140, 560, 130, 160, 90, 0, 5);
    try p.line(270, 400, 340, 350);
    try p.arc(220, 160, 120, 190, 0, -90, 5);
    try p.push(fb, '}', 480);
    // ~
    try p.arc(180, 330, 110, 100, 180, 360, 6);
    try p.arc(400, 370, 110, 100, 180, 360, 6);
    try p.push(fb, '~', 580);
}
