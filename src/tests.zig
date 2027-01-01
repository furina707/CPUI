const std = @import("std");
const cpui = @import("cpui.zig");
const text_mod = @import("text.zig");
const png_writer = @import("render.zig");
const testing = std.testing;

fn runFrame(ctx: *cpui.Context, cnv: *cpui.Canvas, comptime buildFn: fn (*cpui.Context) void) void {
    ctx.beginFrame(@floatFromInt(cnv.width), @floatFromInt(cnv.height));
    buildFn(ctx);
    ctx.endFrame(cnv);
}

const Pair = struct { ctx: cpui.Context, cnv: cpui.Canvas };

fn setupCtx() !Pair {
    const alloc = testing.allocator;
    const ctx = cpui.Context.init(alloc);
    const cnv = try cpui.Canvas.init(alloc, 400, 300);
    return .{ .ctx = ctx, .cnv = cnv };
}

fn cleanup(pair: *Pair) void {
    pair.ctx.deinit();
    testing.allocator.free(pair.cnv.px);
}

// ----- 1. Layout tests -----

test "Flex row: fixed + grow distributes remaining width" {
    var pair = try setupCtx();
    defer cleanup(&pair);

    const B = struct {
        fn build(ctx: *cpui.Context) void {
            _ = ctx.beginBox(.{ .dir = .row, .w = .px(300), .h = .px(50), .gap = 10 });
            _ = ctx.beginBox(.{ .w = .px(60), .h = .px(20) });
            ctx.closeBox();
            _ = ctx.beginBox(.{ .w = .grow(), .h = .px(20) });
            ctx.closeBox();
            ctx.closeBox();
        }
    };
    runFrame(&pair.ctx, &pair.cnv, B.build);
    runFrame(&pair.ctx, &pair.cnv, B.build);

    const root_child = pair.ctx.nodes.items[pair.ctx.root_idx].first_child.?;
    const c1 = pair.ctx.nodes.items[root_child].first_child.?;
    const c2 = pair.ctx.nodes.items[c1].next_sibling.?;
    try testing.expectApproxEqAbs(60, pair.ctx.nodes.items[c1].rect.w, 0.01);
    // 300 - 60 - 10 gap = 230
    try testing.expectApproxEqAbs(230, pair.ctx.nodes.items[c2].rect.w, 0.01);
}

test "Flex column: padding + gap + grow fills container" {
    var pair = try setupCtx();
    defer cleanup(&pair);
    const B = struct {
        fn build(ctx: *cpui.Context) void {
            _ = ctx.beginBox(.{ .dir = .column, .w = .px(200), .h = .px(200), .pad = cpui.Padding.all(10), .gap = 8 });
            _ = ctx.beginBox(.{ .w = .grow(), .h = .px(30) });
            ctx.closeBox();
            _ = ctx.beginBox(.{ .w = .grow(), .h = .grow() });
            ctx.closeBox();
            ctx.closeBox();
        }
    };
    runFrame(&pair.ctx, &pair.cnv, B.build);
    runFrame(&pair.ctx, &pair.cnv, B.build);

    const outer = pair.ctx.nodes.items[pair.ctx.root_idx].first_child.?;
    const c1 = pair.ctx.nodes.items[outer].first_child.?;
    const c2 = pair.ctx.nodes.items[c1].next_sibling.?;
    // inner width = 200 - 20 = 180; inner height = 180; c2 = 180 - 30 - 8 = 142
    try testing.expectApproxEqAbs(180, pair.ctx.nodes.items[c1].rect.w, 0.01);
    try testing.expectApproxEqAbs(142, pair.ctx.nodes.items[c2].rect.h, 0.01);
    // x starts after left padding (root pad = 0, outer pad = 10)
    try testing.expectApproxEqAbs(10, pair.ctx.nodes.items[c1].rect.x, 0.01);
    try testing.expectApproxEqAbs(48, pair.ctx.nodes.items[c2].rect.y, 0.01);
}

test "Flex align_items center positions cross-axis correctly" {
    var pair = try setupCtx();
    defer cleanup(&pair);
    const B = struct {
        fn build(ctx: *cpui.Context) void {
            _ = ctx.beginBox(.{ .dir = .row, .w = .px(200), .h = .px(100), .align_items = .center });
            _ = ctx.beginBox(.{ .w = .px(50), .h = .px(20) });
            ctx.closeBox();
            ctx.closeBox();
        }
    };
    runFrame(&pair.ctx, &pair.cnv, B.build);
    runFrame(&pair.ctx, &pair.cnv, B.build);
    const outer = pair.ctx.nodes.items[pair.ctx.root_idx].first_child.?;
    const c1 = pair.ctx.nodes.items[outer].first_child.?;
    try testing.expectApproxEqAbs(40, pair.ctx.nodes.items[c1].rect.y, 0.01);
}

// ----- 2. Rendering tests -----

test "Rounded rect leaves corner pixel untouched, fills center" {
    var cnv = try cpui.Canvas.init(testing.allocator, 100, 100);
    defer testing.allocator.free(cnv.px);
    cnv.clear(0x000000);
    cnv.fillRoundRect(cpui.Rect.init(10, 10, 60, 60), 18, 0xffffff);
    // corner pixel (10, 10) must stay black
    try testing.expectEqual(@as(u32, 0xff000000), cnv.px[10 * 100 + 10]);
    // center (40, 40) must be white
    try testing.expectEqual(@as(u32, 0xffffffff), cnv.px[40 * 100 + 40]);
    // on straight edge (12, 40) must be white
    try testing.expectEqual(@as(u32, 0xffffffff), cnv.px[40 * 100 + 12]);
}

test "Clip stack prevents drawing outside bounds" {
    var cnv = try cpui.Canvas.init(testing.allocator, 100, 100);
    defer testing.allocator.free(cnv.px);
    cnv.clear(0x000000);
    const old = cnv.pushClip(cpui.Rect.init(20, 20, 30, 30));
    cnv.fillRect(cpui.Rect.init(0, 0, 100, 100), 0xff0000);
    cnv.setClip(old);
    try testing.expectEqual(@as(u32, 0xff000000), cnv.px[10 * 100 + 10]);
    try testing.expectEqual(@as(u32, 0xffff0000), cnv.px[25 * 100 + 25]);
}

test "Drop shadow and gradient write within memory bounds" {
    var cnv = try cpui.Canvas.init(testing.allocator, 120, 120);
    defer testing.allocator.free(cnv.px);
    cnv.clear(0x101010);
    cnv.dropShadow(cpui.Rect.init(10, 10, 40, 40), 8, 12, 4, cpui.render.withAlpha(0x000000, 0.6));
    cnv.fillLinearGradient(cpui.Rect.init(10, 10, 40, 40), 8, 0xff0000, 0x0000ff);
    // outer background untouched
    try testing.expectEqual(@as(u32, 0xff101010), cnv.px[2 * 120 + 2]);
}

// ----- 3. Widget interaction tests -----

test "Button click fires only when pressed and released inside" {
    var pair = try setupCtx();
    defer cleanup(&pair);
    const Ctx = struct {
        var clicks: i32 = 0;
        fn build(ctx: *cpui.Context) void {
            const r = cpui.buttonOpts(ctx, 101, "Click me", .normal, true);
            if (r.clicked) clicks += 1;
        }
    };
    Ctx.clicks = 0;
    runFrame(&pair.ctx, &pair.cnv, Ctx.build);

    // find button center
    var bx: f32 = 0;
    var by: f32 = 0;
    for (pair.ctx.nodes.items) |n| {
        if (n.widget_id == 101) {
            bx = n.rect.centerX();
            by = n.rect.centerY();
        }
    }
    // press inside
    pair.ctx.pushEvent(.{ .kind = .mouse_down, .x = bx, .y = by });
    runFrame(&pair.ctx, &pair.cnv, Ctx.build);
    try testing.expectEqual(@as(i32, 0), Ctx.clicks);
    // release inside -> 1 click
    pair.ctx.pushEvent(.{ .kind = .mouse_up, .x = bx, .y = by });
    runFrame(&pair.ctx, &pair.cnv, Ctx.build);
    try testing.expectEqual(@as(i32, 1), Ctx.clicks);

    // press inside, drag out, release outside -> no click
    pair.ctx.pushEvent(.{ .kind = .mouse_down, .x = bx, .y = by });
    runFrame(&pair.ctx, &pair.cnv, Ctx.build);
    pair.ctx.pushEvent(.{ .kind = .mouse_up, .x = bx + 300, .y = by + 200 });
    runFrame(&pair.ctx, &pair.cnv, Ctx.build);
    try testing.expectEqual(@as(i32, 1), Ctx.clicks);
}

test "Disabled button never fires" {
    var pair = try setupCtx();
    defer cleanup(&pair);
    const Ctx = struct {
        var clicks: i32 = 0;
        fn build(ctx: *cpui.Context) void {
            if (cpui.buttonOpts(ctx, 102, "Disabled", .normal, false).clicked) clicks += 1;
        }
    };
    Ctx.clicks = 0;
    runFrame(&pair.ctx, &pair.cnv, Ctx.build);
    var bx: f32 = 20;
    var by: f32 = 15;
    for (pair.ctx.nodes.items) |n| {
        if (n.widget_id == 102) {
            bx = n.rect.centerX();
            by = n.rect.centerY();
        }
    }
    pair.ctx.pushEvent(.{ .kind = .mouse_down, .x = bx, .y = by });
    pair.ctx.pushEvent(.{ .kind = .mouse_up, .x = bx, .y = by });
    runFrame(&pair.ctx, &pair.cnv, Ctx.build);
    try testing.expectEqual(@as(i32, 0), Ctx.clicks);
}

test "Slider pointer capture: drag outside bounds still tracks" {
    var pair = try setupCtx();
    defer cleanup(&pair);
    const Ctx = struct {
        var val: f32 = 0.0;
        fn build(ctx: *cpui.Context) void {
            _ = cpui.slider(ctx, 201, "Vol", &val, 0, 1, 0.01);
        }
    };
    Ctx.val = 0.0;
    runFrame(&pair.ctx, &pair.cnv, Ctx.build);
    runFrame(&pair.ctx, &pair.cnv, Ctx.build);

    var sr: cpui.Rect = undefined;
    for (pair.ctx.nodes.items) |n| {
        if (n.widget_id == 201) sr = n.rect;
    }
    // press on the slider's left-ish area
    pair.ctx.pushEvent(.{ .kind = .mouse_down, .x = sr.x + sr.w * 0.5, .y = sr.bottom() - 6 });
    runFrame(&pair.ctx, &pair.cnv, Ctx.build);
    const mid_val = Ctx.val;
    try testing.expect(mid_val > 0.2);

    // move far to the right beyond slider width: should clamp to max (1.0) due to pointer capture
    pair.ctx.pushEvent(.{ .kind = .mouse_move, .x = sr.right() + 200, .y = sr.y });
    runFrame(&pair.ctx, &pair.cnv, Ctx.build);
    try testing.expectApproxEqAbs(1.0, Ctx.val, 0.001);

    // release outside -> slider not clicked state, value stays 1.0
    pair.ctx.pushEvent(.{ .kind = .mouse_up, .x = sr.right() + 200, .y = sr.y });
    runFrame(&pair.ctx, &pair.cnv, Ctx.build);
    try testing.expectApproxEqAbs(1.0, Ctx.val, 0.001);
}

test "TextField: focus, typing, UTF-8, selection, clipboard & filter" {
    var pair = try setupCtx();
    defer cleanup(&pair);
    var name_buf = cpui.TextBuffer.init(testing.allocator, "");
    defer name_buf.deinit();
    var num_buf = cpui.TextBuffer.init(testing.allocator, "");
    defer num_buf.deinit();
    const F = struct {
        fn numFilter(cp: u21) bool {
            return cp >= '0' and cp <= '9';
        }
    };
    num_buf.filter = F.numFilter;

    const Ctx = struct {
        var name_ptr: *cpui.TextBuffer = undefined;
        var num_ptr: *cpui.TextBuffer = undefined;
        fn build(ctx: *cpui.Context) void {
            _ = cpui.textField(ctx, 301, name_ptr, "name", 200);
            _ = cpui.textField(ctx, 302, num_ptr, "num", 200);
        }
    };
    Ctx.name_ptr = &name_buf;
    Ctx.num_ptr = &num_buf;

    runFrame(&pair.ctx, &pair.cnv, Ctx.build);
    runFrame(&pair.ctx, &pair.cnv, Ctx.build);
    var r1: cpui.Rect = undefined;
    for (pair.ctx.nodes.items) |n| {
        if (n.widget_id == 301) r1 = n.rect;
    }
    // click field 1
    pair.ctx.pushEvent(.{ .kind = .mouse_down, .x = r1.centerX(), .y = r1.centerY() });
    pair.ctx.pushEvent(.{ .kind = .mouse_up, .x = r1.centerX(), .y = r1.centerY() });
    runFrame(&pair.ctx, &pair.cnv, Ctx.build);
    try testing.expectEqual(@as(u64, 301), pair.ctx.focus_id);

    // type ASCII and Chinese
    pair.ctx.pushEvent(.{ .kind = .char, .char = 'H' });
    pair.ctx.pushEvent(.{ .kind = .char, .char = 'i' });
    pair.ctx.pushEvent(.{ .kind = .char, .char = '乐' });
    runFrame(&pair.ctx, &pair.cnv, Ctx.build);
    try testing.expectEqualStrings("Hi乐", name_buf.text());

    // Ctrl+A then Ctrl+C
    pair.ctx.pushEvent(.{ .kind = .key_down, .key = .a, .ctrl = true });
    pair.ctx.pushEvent(.{ .kind = .key_down, .key = .c, .ctrl = true });
    runFrame(&pair.ctx, &pair.cnv, Ctx.build);
    try testing.expectEqualStrings("Hi乐", pair.ctx.internal_clip.items);

    // Tab moves focus to field 2
    pair.ctx.pushEvent(.{ .kind = .key_down, .key = .tab });
    runFrame(&pair.ctx, &pair.cnv, Ctx.build);
    try testing.expectEqual(@as(u64, 302), pair.ctx.focus_id);

    // numeric filter rejects letters, accepts digits
    pair.ctx.pushEvent(.{ .kind = .char, .char = 'a' });
    pair.ctx.pushEvent(.{ .kind = .char, .char = '4' });
    pair.ctx.pushEvent(.{ .kind = .char, .char = 'x' });
    pair.ctx.pushEvent(.{ .kind = .char, .char = '2' });
    runFrame(&pair.ctx, &pair.cnv, Ctx.build);
    try testing.expectEqualStrings("42", num_buf.text());

    // Ctrl+V pastes filtered content from clipboard? Clipboard is "Hi乐" (all filtered out)
    pair.ctx.setClipboardText("987");
    pair.ctx.pushEvent(.{ .kind = .key_down, .key = .v, .ctrl = true });
    runFrame(&pair.ctx, &pair.cnv, Ctx.build);
    try testing.expectEqualStrings("42987", num_buf.text());

    // Backspace removes last char
    pair.ctx.pushEvent(.{ .kind = .key_down, .key = .backspace });
    runFrame(&pair.ctx, &pair.cnv, Ctx.build);
    try testing.expectEqualStrings("4298", num_buf.text());

    // Clicking outside unfocuses
    pair.ctx.pushEvent(.{ .kind = .mouse_down, .x = 390, .y = 290 });
    pair.ctx.pushEvent(.{ .kind = .mouse_up, .x = 390, .y = 290 });
    runFrame(&pair.ctx, &pair.cnv, Ctx.build);
    try testing.expectEqual(@as(u64, 0), pair.ctx.focus_id);
}

test "Toggle and checkbox update bound booleans" {
    var pair = try setupCtx();
    defer cleanup(&pair);
    var flag = false;
    const Ctx = struct {
        var p: *bool = undefined;
        fn build(ctx: *cpui.Context) void {
            _ = cpui.toggle(ctx, 401, "Enable", p);
        }
    };
    Ctx.p = &flag;
    runFrame(&pair.ctx, &pair.cnv, Ctx.build);
    runFrame(&pair.ctx, &pair.cnv, Ctx.build);
    var r: cpui.Rect = undefined;
    for (pair.ctx.nodes.items) |n| {
        if (n.widget_id == 401) r = n.rect;
    }
    pair.ctx.pushEvent(.{ .kind = .mouse_down, .x = r.centerX(), .y = r.centerY() });
    pair.ctx.pushEvent(.{ .kind = .mouse_up, .x = r.centerX(), .y = r.centerY() });
    runFrame(&pair.ctx, &pair.cnv, Ctx.build);
    try testing.expect(flag);
}

test "Theme token override changes rendered background pixels" {
    var pair = try setupCtx();
    defer cleanup(&pair);
    runFrame(&pair.ctx, &pair.cnv, struct {
        fn build(_: *cpui.Context) void {}
    }.build);
    const base_bg = pair.cnv.px[0];
    // CPUI ships a single theme; callers restyle it by overriding tokens.
    var restyled = cpui.Theme{};
    restyled.bg = cpui.render.rgb(0xec, 0xef, 0xf5);
    pair.ctx.setTheme(restyled);
    runFrame(&pair.ctx, &pair.cnv, struct {
        fn build(_: *cpui.Context) void {}
    }.build);
    const new_bg = pair.cnv.px[0];
    try testing.expect(base_bg != new_bg);
}

test "Pure-Zig TrueType parser rasterizes Latin and CJK glyphs" {
    const alloc = testing.allocator;
    var font = try text_mod.TrueTypeFont.load(alloc, "C:\\Windows\\Fonts\\segoeui.ttf");
    defer font.deinit(alloc);
    const gA = font.glyphIndex('A');
    try testing.expect(gA != 0);
    try testing.expect(font.advanceUnits(gA) > 100);
    const r = (try font.rasterize(alloc, gA, 32)).?;
    defer alloc.free(r.bitmap);
    try testing.expect(r.w > 5 and r.h > 10);
    // non-zero pixels inside glyph bitmap
    var non_zero: usize = 0;
    for (r.bitmap) |b| {
        if (b > 64) non_zero += 1;
    }
    try testing.expect(non_zero > 20);

    var cjk = try text_mod.TrueTypeFont.load(alloc, "C:\\Windows\\Fonts\\msyh.ttc");
    defer cjk.deinit(alloc);
    const gZhong = cjk.glyphIndex('中');
    try testing.expect(gZhong != 0);
    const rc = (try cjk.rasterize(alloc, gZhong, 32)).?;
    defer alloc.free(rc.bitmap);
    try testing.expect(rc.w >= 20);
}

test "Pure-Zig PNG writer produces valid PNG signature and chunks" {
    const path = "cpui_test_png_test.png";
    var rgba: [16 * 16 * 4]u8 = @splat(0);
    for (0..256) |i| rgba[i * 4] = @truncate(i);
    try png_writer.writePng(testing.allocator, path, &rgba, 16, 16);
    const bytes = try text_mod.readFilePureZig(testing.allocator, path);
    defer testing.allocator.free(bytes);
    // delete test file via Win32
    const wp = try std.unicode.utf8ToUtf16LeAllocZ(testing.allocator, path);
    defer testing.allocator.free(wp);
    _ = DeleteFileW(wp.ptr);

    try testing.expect(bytes.len > 100);
    try testing.expectEqualSlices(u8, "\x89PNG\r\n\x1a\n", bytes[0..8]);
    try testing.expectEqualStrings("IHDR", bytes[12..16]);
    // uncompressed zlib stream => fairly large file
    try testing.expect(bytes.len > 16 * 16 * 4);
}

extern "kernel32" fn DeleteFileW(path: [*:0]const u16) i32;

// ----- 4. Frosted glass / floating / hover tests -----

test "blurBackdrop smooths high-contrast stripes without touching canvas" {
    var cnv = try cpui.Canvas.init(testing.allocator, 64, 64);
    defer testing.allocator.free(cnv.px);
    var x: usize = 0;
    while (x < 64) : (x += 1) {
        const col: u32 = if ((x / 4) % 2 == 0) 0xff0000 else 0x0000ff;
        var y: usize = 0;
        while (y < 64) : (y += 1) cnv.px[y * 64 + x] = 0xff000000 | col;
    }
    const scratch = try testing.allocator.alloc(u32, 64 * 64 * 2);
    defer testing.allocator.free(scratch);
    const blurred = cnv.blurBackdrop(cpui.Rect.init(8, 8, 48, 48), 8, scratch);
    const p = blurred[32 * 64 + 32];
    try testing.expect(((p >> 16) & 0xff) > 20);
    try testing.expect((p & 0xff) > 20);
    try testing.expectEqual(@as(u32, 0xffff0000), cnv.px[32 * 64 + 32]);
    cnv.frostedGlass(
        cpui.Rect.init(8, 8, 48, 48), 12, 8,
        cpui.render.rgba(0x20, 0x28, 0x40, 0x80),
        cpui.render.withAlpha(0xffffff, 0.38), 0.9, scratch,
    );
    try testing.expect((cnv.px[32 * 64 + 32] & 0xff) > 0);
    try testing.expectEqual(@as(u32, 0xffff0000), cnv.px[2 * 64 + 2]);
}

test "blurBackdrop: flat backdrop stays flat (no window drift, no scratch bleed)" {
    var cnv = try cpui.Canvas.init(testing.allocator, 64, 48);
    defer testing.allocator.free(cnv.px);
    cnv.clear(0x808080);
    const scratch = try testing.allocator.alloc(u32, 64 * 48 * 2);
    defer testing.allocator.free(scratch);
    // Poison the scratch buffer: a correct blur must never read stale values back
    // out of the part of the region it did not write.
    @memset(scratch, 0xff000000);
    const r = cpui.Rect.init(12, 10, 40, 28);
    const blurred = cnv.blurBackdrop(r, 8, scratch);
    var worst: i32 = 0;
    var y: usize = 0;
    while (y < 48) : (y += 1) {
        var x: usize = 0;
        while (x < 64) : (x += 1) {
            const in_rect = @as(f32, @floatFromInt(x)) >= r.x and @as(f32, @floatFromInt(x)) < r.right() and
                @as(f32, @floatFromInt(y)) >= r.y and @as(f32, @floatFromInt(y)) < r.bottom();
            if (!in_rect) continue;
            const p = blurred[y * 64 + x];
            const rr: i32 = @intCast((p >> 16) & 0xff);
            const gg: i32 = @intCast((p >> 8) & 0xff);
            const bb: i32 = @intCast(p & 0xff);
            const d = @max(@abs(rr - 0x80), @max(@abs(gg - 0x80), @abs(bb - 0x80)));
            worst = @max(worst, @as(i32, @intCast(d)));
        }
    }
    try testing.expect(worst <= 1);
}

test "frostedGlass keeps rim light continuous along the top edge" {
    var cnv = try cpui.Canvas.init(testing.allocator, 200, 80);
    defer testing.allocator.free(cnv.px);
    cnv.clear(0x303030);
    const scratch = try testing.allocator.alloc(u32, 200 * 80 * 2);
    defer testing.allocator.free(scratch);
    const r = cpui.Rect.init(10, 10, 180, 60);
    cnv.frostedGlass(r, 12, 6, cpui.render.rgba(0x20, 0x28, 0x40, 0x99), cpui.render.withAlpha(0xffffff, 0.0), 1.0, scratch);
    // Walk the inner rim one pixel below the top edge (skipping the rounded
    // corners): neighbouring pixels must not jump (the old quadrant switch put a
    // step at 3/4 of the width).
    var prev: i32 = -1;
    var max_step: i32 = 0;
    var x: usize = 40;
    while (x < 160) : (x += 1) {
        const lum: i32 = @intCast((cnv.px[11 * 200 + x] >> 16) & 0xff);
        if (prev >= 0) max_step = @max(max_step, @as(i32, @intCast(@abs(lum - prev))));
        prev = lum;
    }
    try testing.expect(max_step <= 4);
}

test "elevatedShadow and glossSheen add depth and top specular light" {
    var cnv = try cpui.Canvas.init(testing.allocator, 120, 120);
    defer testing.allocator.free(cnv.px);
    cnv.clear(0x808080);
    const card = cpui.Rect.init(30, 30, 60, 60);
    cnv.elevatedShadow(card, 8, 12, cpui.render.rgba(0, 0, 0, 0xb0));
    try testing.expect(((cnv.px[98 * 120 + 60] >> 16) & 0xff) < 0x80);
    try testing.expectEqual(@as(u32, 0xff808080), cnv.px[2 * 120 + 2]);
    cnv.fillRoundRect(card, 8, 0x303030);
    cnv.glossSheen(card, 8, 0.8);
    try testing.expect(((cnv.px[32 * 120 + 60] >> 16) & 0xff) > 0x30);
}

test "Glass/float boxes allocate blur scratch and animate hover lift" {
    var pair = try setupCtx();
    defer cleanup(&pair);
    const B = struct {
        fn build(ctx: *cpui.Context) void {
            _ = cpui.glassBox(ctx, .{
                .w = .px(200), .h = .px(120), .pad = .all(10),
                .glass_blur = 8, .float = true, .elevation = 12, .hover_lift = 4,
            });
            _ = cpui.buttonOpts(ctx, 701, "Hover", .normal, true);
            ctx.closeBox();
        }
    };
    pair.ctx.time_ms = 0;
    runFrame(&pair.ctx, &pair.cnv, B.build);
    var br: cpui.Rect = undefined;
    for (pair.ctx.nodes.items) |n| {
        if (n.widget_id == 701) br = n.rect;
    }
    for (0..8) |_| {
        pair.ctx.time_ms += 16;
        pair.ctx.pushEvent(.{ .kind = .mouse_move, .x = br.centerX(), .y = br.centerY() });
        runFrame(&pair.ctx, &pair.cnv, B.build);
    }
    try testing.expect(pair.ctx.stateOf(701).hovered);
    try testing.expect(pair.ctx.stateOf(701).hover_t > 0.7);
    var glass_idx: usize = 0;
    for (pair.ctx.nodes.items, 0..) |n, i| {
        if (n.style.glass) glass_idx = i;
    }
    try testing.expect(pair.ctx.nodes.items[glass_idx].visual_offset_y < -1);
    try testing.expect(pair.ctx.blur_scratch.items.len >= 400 * 300 * 2);
}

// ----- 5. High-DPI / supersampling tests -----

test "Canvas downsample averages 2x supersampled blocks" {
    var hi = try cpui.Canvas.init(testing.allocator, 8, 8);
    defer testing.allocator.free(hi.px);
    for (0..8) |y| {
        for (0..8) |x| {
            const col: u32 = if (x % 2 == 0) 0xff0000 else 0x0000ff;
            hi.px[y * 8 + x] = 0xff000000 | col;
        }
    }
    const lo = try hi.downsample(testing.allocator, 2);
    defer testing.allocator.free(lo.px);
    try testing.expectEqual(@as(i32, 4), lo.width);
    try testing.expectEqual(@as(i32, 4), lo.height);
    const p = lo.px[1 * 4 + 1];
    try testing.expect(((p >> 16) & 0xff) >= 120 and ((p >> 16) & 0xff) <= 135);
    try testing.expect((p & 0xff) >= 120 and (p & 0xff) <= 135);
}

test "HiDPI scale doubles physical layout dimensions" {
    var pair = try setupCtx();
    defer cleanup(&pair);
    pair.ctx.scale = 2.0;
    const B = struct {
        fn build(ctx: *cpui.Context) void {
            _ = ctx.beginBox(.{ .w = .px(50), .h = .px(20) });
            ctx.closeBox();
        }
    };
    runFrame(&pair.ctx, &pair.cnv, B.build);
    const outer = pair.ctx.nodes.items[pair.ctx.root_idx].first_child.?;
    try testing.expectApproxEqAbs(100, pair.ctx.nodes.items[outer].rect.w, 0.01);
    try testing.expectApproxEqAbs(40, pair.ctx.nodes.items[outer].rect.h, 0.01);
}

// ----- 9. Programmatic font builder -----

test "FontBuilder produces a TTF that CPUI parses, maps and rasterizes" {
    const alloc = testing.allocator;
    var fb = cpui.FontBuilder.init(alloc);
    defer fb.deinit();

    // 'A' as a simple triangle, 'B' as a box, space left undefined.
    const tri = [_]cpui.font_builder.Point{
        .{ .x = 50, .y = 0 },
        .{ .x = 500, .y = 0 },
        .{ .x = 275, .y = 700 },
    };
    const tri_contours = [_][]const cpui.font_builder.Point{&tri};
    try fb.addGlyph('A', 600, &tri_contours);
    try fb.addBoxGlyph('B', 600, 50, 0, 500, 700);

    const bytes = try fb.fontBytes();
    errdefer alloc.free(bytes); // on success, TrueTypeFont owns the buffer
    try testing.expect(std.mem.eql(u8, bytes[0..4], "\x00\x01\x00\x00"));

    var font = try text_mod.TrueTypeFont.parse(alloc, bytes);
    defer font.deinit(alloc);
    try testing.expectEqual(@as(f32, 1000), font.units_per_em);
    try testing.expectEqual(@as(u16, 3), font.num_glyphs); // .notdef + A + B
    try testing.expectEqual(@as(u16, 1), font.glyphIndex('A'));
    try testing.expectEqual(@as(u16, 2), font.glyphIndex('B'));
    try testing.expectEqual(@as(u16, 0), font.glyphIndex('C'));
    try testing.expectEqual(@as(f32, 600), font.advanceUnits(1));

    const r = (try font.rasterize(alloc, 1, 32.0)).?;
    defer alloc.free(r.bitmap);
    try testing.expect(r.w > 0 and r.h > 0);
    var covered: usize = 0;
    for (r.bitmap) |a| {
        if (a > 0) covered += 1;
    }
    try testing.expect(covered > 20);

    // Guard against loca/cmap off-by-one: 'A' is a 3-edge triangle,
    // 'B' is a 4-edge box; they must not read each other's outlines.
    var ea = std.ArrayListUnmanaged(text_mod.Edge).empty;
    defer ea.deinit(alloc);
    try font.collectEdges(alloc, font.glyphIndex('A'), &ea);
    try testing.expectEqual(@as(usize, 3), ea.items.len);
    var eb = std.ArrayListUnmanaged(text_mod.Edge).empty;
    defer eb.deinit(alloc);
    try font.collectEdges(alloc, font.glyphIndex('B'), &eb);
    try testing.expectEqual(@as(usize, 4), eb.items.len);
}

test "buildSfBold generates all 95 printable ASCII glyphs" {
    const alloc = testing.allocator;
    var fb = try cpui.buildSfBold(alloc);
    defer fb.deinit();
    try testing.expectEqual(@as(usize, 95), fb.glyphs.items.len);

    var font = try fb.toFont();
    defer font.deinit(alloc);
    for (0x20..0x7f) |cp| {
        try testing.expect(font.hasGlyph(@intCast(cp)));
    }
    // A bold stem must actually rasterize with nonzero coverage.
    const r = (try font.rasterize(alloc, font.glyphIndex('I'), 32.0)).?;
    defer alloc.free(r.bitmap);
    var ink: usize = 0;
    for (r.bitmap) |a| {
        if (a > 0) ink += 1;
    }
    try testing.expect(ink > 100);
}

test "Text.setFontBytes installs a programmatic font for UI rendering" {
    const alloc = testing.allocator;
    var fb = cpui.FontBuilder.init(alloc);
    defer fb.deinit();
    try fb.addBoxGlyph('X', 700, 50, 0, 600, 700);
    const bytes = try fb.fontBytes();

    var pair = try setupCtx();
    defer cleanup(&pair);
    try pair.ctx.fonts.setFontBytes(alloc, .primary, bytes);
    pair.ctx.invalidate();

    var cnv = try cpui.Canvas.init(alloc, 120, 60);
    defer alloc.free(cnv.px);
    _ = pair.ctx.fonts.draw(&cnv, 10, 10, "XX", 24, 0x000000, false);
    var dark: usize = 0;
    for (cnv.px) |p| {
        if ((p & 0xff) < 0x80) dark += 1;
    }
    try testing.expect(dark > 20);
}
