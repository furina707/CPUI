//! Offline component/rendering showcase: generates the README previews with
//! real CPUI widgets. widgets.png is an animated APNG loop driven by scripted
//! (but fully real) CPUI input events - hover, clicks, slider drags, typing.
//! graphics.png is a static render of the drawing/blur showcase.
const std = @import("std");
const cpui = @import("cpui.zig");
const image_mod = @import("image.zig");
const apng_mod = @import("apng.zig");

fn findNodeByWidget(ctx: *cpui.Context, id: cpui.Id) usize {
    var i = ctx.nodes.items.len;
    while (i > 0) {
        i -= 1;
        if (ctx.nodes.items[i].widget_id) |wid| if (wid == id) return i;
    }
    return ctx.root_idx;
}

const BACKDROP_ID = cpui.hashId(0xB00, "aurora");

// Explicit ids for every widget the scripted demo interacts with.
const BTN_NORMAL = cpui.hashId(7, "btn_normal");
const BTN_ACCENT = cpui.hashId(7, "hover_primary");
const BTN_DANGER = cpui.hashId(7, "btn_danger");
const BTN_GHOST = cpui.hashId(7, "btn_ghost");
const ICON_PLAY = cpui.hashId(7, "icon_play");
const ICON_PAUSE = cpui.hashId(7, "hover_icon");
const ICON_LOOP = cpui.hashId(7, "icon_loop");
const TOGGLE_LOOP = cpui.hashId(7, "toggle_loop");
const TOGGLE_FOLLOW = cpui.hashId(7, "toggle_follow");
const CHECK_AUDIO = cpui.hashId(7, "check_audio");
const CHECK_GRID = cpui.hashId(7, "check_grid");
const SLIDER_VOL = cpui.hashId(1, "vol");
const SLIDER_VEL = cpui.hashId(1, "vel");
const TEXT_NAME = cpui.hashId(7, "text_name");

/// Character wallpaper backdrop: the frosted glass panels blur it for real.
const Backdrop = struct {
    img: *const image_mod.Image,
    cover: image_mod.Cover,
};

fn drawBackdrop(cnv: *cpui.Canvas, _: *cpui.Context, r: cpui.Rect, user: ?*anyopaque) void {
    const bd: *const Backdrop = @ptrCast(@alignCast(user.?));
    const old = cnv.pushClip(r);
    defer cnv.setClip(old);
    cnv.clear(0xe9edf4);
    image_mod.drawCoverFramed(cnv, bd.img.*, r, bd.cover);
    // Gentle scrim: the artwork is pastel and bright, and the glass panels sit on
    // top of it, so pull the whole wallpaper down a notch to keep label contrast.
    cnv.blendRoundRect(r, 0, cpui.render.rgba(0x08, 0x0e, 0x1e, 0x3d));
}

fn addImageBackdrop(ctx: *cpui.Context, bd: *const Backdrop) void {
    _ = ctx.beginBox(.{ .dir = .column, .w = .grow(), .h = .grow(), .bg = ctx.theme.bg });
    _ = ctx.customArea(BACKDROP_ID, .{ .w = .grow(), .h = .grow(), .clip = true });
    ctx.attachCustomDraw(findNodeByWidget(ctx, BACKDROP_ID), drawBackdrop, @constCast(bd));
    ctx.closeBox();
}

fn drawDeco(cnv: *cpui.Canvas, ctx: *cpui.Context, r: cpui.Rect, _: ?*anyopaque) void {
    const s = ctx.scale;
    const old = cnv.pushClip(r);
    defer cnv.setClip(old);
    cnv.blendRoundRect(r, 10 * s, cpui.render.withAlpha(0xffffff, 0.52));
    const swatches = [_]u32{ 0x0a84ff, 0x30d158, 0x64d2ff, 0xff9f0a, 0xff375f, 0xbf5af2 };
    const cw = (r.w - 48 * s) / @as(f32, @floatFromInt(swatches.len));
    for (swatches, 0..) |col, i| {
        const x = r.x + 24 * s + @as(f32, @floatFromInt(i)) * cw;
        cnv.fillRoundRect(cpui.Rect.init(x + 3 * s, r.y + 14 * s, cw - 6 * s, 28 * s), 6 * s, col);
        cnv.glossSheen(cpui.Rect.init(x + 3 * s, r.y + 14 * s, cw - 6 * s, 28 * s), 6 * s, 0.5);
    }
    _ = ctx.fonts.draw(cnv, r.x + 24 * s, r.y + 58 * s, "自定义绘制区域 · 圆角 / 描边 / 色板 / 中文文本", 12 * s, 0x1b2233, false);
    cnv.fillCircle(r.x + 34 * s, r.y + 100 * s, 9 * s, cpui.render.withAlpha(0x0a84ff, 0.9));
    cnv.fillCircle(r.x + 56 * s, r.y + 100 * s, 9 * s, cpui.render.withAlpha(0x30d158, 0.75));
    cnv.fillTriangle(.{ .x = r.x + 80 * s, .y = r.y + 91 * s }, .{ .x = r.x + 80 * s, .y = r.y + 109 * s }, .{ .x = r.x + 98 * s, .y = r.y + 100 * s }, 0xff9f0a);
    _ = ctx.fonts.draw(cnv, r.x + 120 * s, r.y + 92 * s, "圆 / 半透明叠加 / 三角形", 11 * s, 0x4a5568, false);
}

// ==================== scripted animation ====================

/// 20 fps: every rendered frame advances the clock by 50 ms.
const DT_MS: u64 = 50;
const DELAY = apng_mod.Delay{ .num = 5, .den = 100 };

const DemoState = struct {
    loop_on: bool = true,
    follow: bool = false,
    audio_on: bool = true,
    grid_on: bool = false,
    volume: f32 = 72,
    velocity: f32 = 108,
    clock_buf: [16]u8 = undefined,
    clock_text: []const u8 = "00:00.000",
    name_buf: cpui.TextBuffer = undefined,
};

/// Transport clock, quantized to 100 ms so idle frames stay pixel-identical
/// (smaller APNG deltas). It restarts each loop, like a looping DAW transport.
fn updateClock(st: *DemoState, time_ms: u64) void {
    const q = time_ms / 100 * 100;
    st.clock_text = std.fmt.bufPrint(
        &st.clock_buf,
        "00:{d:0>2}.{d:0>3}",
        .{ (q / 1000) % 60, q % 1000 },
    ) catch "00:00.000";
}

fn buildWidgetsUi(ctx: *cpui.Context, bd: *const Backdrop, st: *DemoState) void {
    addImageBackdrop(ctx, bd);

    ctx.beginOverlay();
    _ = ctx.beginBox(.{ .dir = .column, .w = .grow(), .h = .grow(), .pad = .{
        .top = 20, .bottom = 20, .left = 20, .right = 300,
    }, .gap = 14 });

    // Floating frosted-glass header
    _ = cpui.glassBox(ctx, .{
        .dir = .row, .w = .grow(), .h = .px(60), .pad = .xy(20, 0),
        .align_items = .center, .gap = 16, .radius = 22, .glass_blur = 34,
        .glass_highlight = 1.0, .float = true, .elevation = 14, .hover_lift = 2,
    });
    cpui.label(ctx, "CPUI 组件展示 · 磨砂玻璃 / 悬浮态", 20, 0x1b2233, true);
    cpui.label(ctx, "纯 Zig 即时模式 CPU 软件渲染 UI 库（Windows / 零 C 依赖）", 12, 0x3d475c, false);
    ctx.closeBox();

    // Main frosted-glass floating panel
    _ = cpui.glassBox(ctx, .{
        .dir = .column, .w = .grow(), .h = .grow(), .pad = .all(18), .gap = 11,
        .radius = 26, .glass_blur = 46, .glass_highlight = 1.0,
        .float = true, .elevation = 18, .hover_lift = 3, .glow = 0x9d75ff,
    });
    _ = ctx.beginBox(.{ .dir = .row, .w = .grow(), .h = .px(36), .gap = 10, .align_items = .center });
    cpui.label(ctx, "按钮", 12, 0x6d778b, false);
    _ = cpui.buttonOpts(ctx, BTN_NORMAL, "普通", .normal, true);
    _ = cpui.buttonOpts(ctx, BTN_ACCENT, "主按钮 · 悬浮", .accent, true);
    _ = cpui.buttonOpts(ctx, BTN_DANGER, "危险", .danger, true);
    _ = cpui.buttonOpts(ctx, BTN_GHOST, "幽灵", .ghost, true);
    ctx.closeBox();

    _ = ctx.beginBox(.{ .dir = .row, .w = .grow(), .h = .px(48), .gap = 8, .align_items = .center });
    cpui.label(ctx, "图标", 12, 0x6d778b, false);
    _ = cpui.iconButton(ctx, ICON_PLAY, .play, .accent, 44);
    _ = cpui.iconButton(ctx, ICON_PAUSE, .pause, .normal, 44);
    _ = cpui.iconButton(ctx, null, .stop, .normal, 44);
    _ = cpui.iconButton(ctx, null, .rewind, .normal, 44);
    _ = cpui.iconButton(ctx, ICON_LOOP, .loop, .accent, 44);
    ctx.closeBox();

    cpui.separator(ctx, false);
    _ = ctx.beginBox(.{ .dir = .row, .w = .grow(), .h = .px(34), .gap = 26, .align_items = .center });
    cpui.label(ctx, "开关/复选", 12, 0x6d778b, false);
    _ = cpui.toggle(ctx, TOGGLE_LOOP, "循环播放", &st.loop_on);
    _ = cpui.toggle(ctx, TOGGLE_FOLLOW, "自动跟随", &st.follow);
    _ = cpui.checkbox(ctx, CHECK_AUDIO, "启用音频", &st.audio_on);
    _ = cpui.checkbox(ctx, CHECK_GRID, "显示网格", &st.grid_on);
    ctx.closeBox();

    cpui.separator(ctx, false);
    _ = ctx.beginBox(.{ .dir = .row, .w = .grow(), .h = .px(40), .gap = 24, .align_items = .center });
    cpui.label(ctx, "滑块/进度", 12, 0x6d778b, false);
    _ = cpui.sliderEx(ctx, SLIDER_VOL, "音量", &st.volume, 0, 100, 1, 200, true);
    _ = cpui.sliderEx(ctx, SLIDER_VEL, "力度", &st.velocity, 1, 127, 1, 200, true);
    _ = cpui.progressBar(ctx, 68, 100, 120);
    ctx.closeBox();

    cpui.separator(ctx, false);
    _ = ctx.beginBox(.{ .dir = .row, .w = .grow(), .h = .px(34), .gap = 20, .align_items = .center });
    cpui.label(ctx, "文本输入", 12, 0x6d778b, false);
    _ = cpui.textField(ctx, TEXT_NAME, &st.name_buf, "输入名称", 260);
    cpui.monoLabel(ctx, st.clock_text, 18, 0x0f766e);
    ctx.closeBox();

    cpui.separator(ctx, false);
    const deco_id = cpui.hashId(2, "deco_box");
    _ = ctx.customArea(deco_id, .{ .w = .grow(), .h = .px(150), .clip = true });
    ctx.attachCustomDraw(findNodeByWidget(ctx, deco_id), drawDeco, null);
    ctx.closeBox();

    ctx.closeBox(); // main panel
    ctx.closeBox(); // overlay padding
    ctx.endOverlay();
}

/// Use the built-in programmatic SF-style bold face for Latin/digits/punctuation;
/// CJK glyphs fall back to the theme's CJK face automatically.
fn useBoldFont(ctx: *cpui.Context, alloc: std.mem.Allocator) !void {
    var fb = try cpui.buildSfBold(alloc);
    defer fb.deinit();
    try ctx.fonts.setFontBytes(alloc, .primary, try fb.fontBytes());
    try ctx.fonts.setFontBytes(alloc, .bold, try fb.fontBytes());
}

fn rectOf(ctx: *cpui.Context, id: cpui.Id) cpui.Rect {
    const m = ctx.metas.get(id) orelse @panic("demo: widget meta missing");
    return m.rect;
}

/// One scripted step. Positions are device pixels (same space as events).
const Action = union(enum) {
    /// Idle frames with the mouse parked.
    rest: u32,
    /// Glide the pointer onto a widget (fraction of its rect), then dwell.
    move: struct { id: cpui.Id, frames: u32, dwell: u32 = 4, ox: f32 = 0.5, oy: f32 = 0.5 },
    /// Glide back to the computed rest point (between two rows).
    move_rest: u32,
    /// Press + release on a widget (mouse must already be moving there).
    click: struct { id: cpui.Id, ox: f32 = 0.5, oy: f32 = 0.5 },
    /// Real slider drag: press on the current thumb, glide to `to_value`, release.
    drag: struct { id: cpui.Id, to_value: f32, frames: u32 },
    /// Move a bound value frame by frame without the mouse (thumb follows).
    tween: struct { ptr: *f32, from: f32, to: f32, frames: u32 },
    /// Type characters into the focused text field, one every two frames.
    type_chars: []const u21,
    /// Send a key to the focused widget (e.g. backspace), then an idle frame.
    key: cpui.Key,
};

const Runner = struct {
    ctx: *cpui.Context,
    cnv: *cpui.Canvas,
    bd: *const Backdrop,
    st: *DemoState,
    apng: *apng_mod.Apng,
    encoded: u32 = 0,

    fn frame(self: *Runner, events: []const cpui.Event, encode: bool) !void {
        for (events) |ev| self.ctx.pushEvent(ev);
        self.ctx.time_ms +%= DT_MS;
        updateClock(self.st, self.ctx.time_ms);
        self.ctx.beginFrame(@floatFromInt(self.cnv.width), @floatFromInt(self.cnv.height));
        buildWidgetsUi(self.ctx, self.bd, self.st);
        self.ctx.endFrame(self.cnv);
        if (encode) {
            try self.apng.addFrame(self.cnv.px, DELAY);
            self.encoded += 1;
        }
    }

    fn glide(self: *Runner, from_x: f32, from_y: f32, to_x: f32, to_y: f32, frames: u32, encode: bool) !void {
        var i: u32 = 1;
        while (i <= frames) : (i += 1) {
            const t = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(frames));
            const x = from_x + (to_x - from_x) * t;
            const y = from_y + (to_y - from_y) * t;
            try self.frame(&.{.{ .kind = .mouse_move, .x = x, .y = y }}, encode);
        }
    }
};

fn renderWidgetsAnim(alloc: std.mem.Allocator, path: []const u8, bd: *const Backdrop) !void {
    const HD: f32 = 2.0; // 2x supersampled output (2160x1200)
    const W: i32 = 1080 * @as(i32, @intFromFloat(HD));
    const H: i32 = 600 * @as(i32, @intFromFloat(HD));
    var ctx = cpui.Context.init(alloc);
    ctx.scale = HD;
    defer ctx.deinit();
    try useBoldFont(&ctx, alloc);
    var cnv = try cpui.Canvas.init(alloc, W, H);
    defer alloc.free(cnv.px);

    var st = DemoState{ .name_buf = cpui.TextBuffer.init(alloc, "CPUI 纯 Zig UI") };
    defer st.name_buf.deinit();

    var apng = try apng_mod.Apng.init(alloc, @intCast(W), @intCast(H), 0); // loop forever
    defer apng.deinit();

    var runner = Runner{ .ctx = &ctx, .cnv = &cnv, .bd = bd, .st = &st, .apng = &apng };

    // Warm-up frame (not encoded): populates widget metas so the script can
    // resolve rects. Mouse sits at (0,0), over the backdrop, hovering nothing.
    try runner.frame(&.{}, false);

    // Rest point: between the buttons row and the icons row - inside the glass
    // panel but on no widget, so every hover effect can decay to zero there.
    const btn_r = rectOf(&ctx, BTN_NORMAL);
    const icon_r = rectOf(&ctx, ICON_PLAY);
    const rest_x: f32 = 300;
    const rest_y: f32 = (btn_r.bottom() + icon_r.y) * 0.5;
    var mx = rest_x;
    var my = rest_y;

    // Settle: move the mouse onto the rest point and let the panel hover lift
    // and glow converge, so encoded frame 0 matches the loop's final state and
    // the wrap-around stays seamless.
    try runner.frame(&.{.{ .kind = .mouse_move, .x = rest_x, .y = rest_y }}, false);
    var settle: u32 = 0;
    while (settle < 20) : (settle += 1) try runner.frame(&.{}, false);

    // Encoded frame 0: settled panel, nothing else hovered.
    try runner.frame(&.{}, true);

    const actions = [_]Action{
        .{ .rest = 8 },
        .{ .move = .{ .id = BTN_NORMAL, .frames = 3, .dwell = 5 } },
        .{ .move = .{ .id = BTN_ACCENT, .frames = 3, .dwell = 6 } },
        .{ .click = .{ .id = BTN_ACCENT } },
        .{ .rest = 4 },
        .{ .move = .{ .id = BTN_DANGER, .frames = 3, .dwell = 4 } },
        .{ .move = .{ .id = BTN_GHOST, .frames = 3, .dwell = 4 } },
        .{ .move = .{ .id = ICON_PLAY, .frames = 3, .dwell = 3 } },
        .{ .click = .{ .id = ICON_PLAY } },
        .{ .rest = 3 },
        .{ .move = .{ .id = ICON_LOOP, .frames = 2, .dwell = 4 } },
        .{ .move = .{ .id = TOGGLE_LOOP, .frames = 3, .dwell = 2 } },
        .{ .click = .{ .id = TOGGLE_LOOP } }, // 循环播放: on -> off
        .{ .rest = 6 },
        .{ .move = .{ .id = TOGGLE_FOLLOW, .frames = 2, .dwell = 2 } },
        .{ .click = .{ .id = TOGGLE_FOLLOW } }, // 自动跟随: off -> on
        .{ .rest = 6 },
        .{ .move = .{ .id = CHECK_GRID, .frames = 3, .dwell = 2 } },
        .{ .click = .{ .id = CHECK_GRID } }, // 显示网格: off -> on
        .{ .rest = 6 },
        .{ .drag = .{ .id = SLIDER_VOL, .to_value = 41, .frames = 10 } },
        .{ .rest = 3 },
        .{ .drag = .{ .id = SLIDER_VEL, .to_value = 86, .frames = 8 } },
        .{ .rest = 4 },
        .{ .click = .{ .id = TEXT_NAME, .ox = 0.88 } }, // focus + caret at end
        .{ .rest = 4 },
        .{ .type_chars = &.{ ' ', '动', '态', '!' } },
        .{ .rest = 10 },
        .{ .key = .backspace },
        .{ .key = .backspace },
        .{ .key = .backspace },
        .{ .key = .backspace },
        .{ .rest = 2 },
        // ---- restore every state for a seamless loop ----
        .{ .move = .{ .id = TOGGLE_LOOP, .frames = 3, .dwell = 2 } },
        .{ .click = .{ .id = TOGGLE_LOOP } }, // off -> on
        .{ .rest = 4 },
        .{ .move = .{ .id = TOGGLE_FOLLOW, .frames = 2, .dwell = 2 } },
        .{ .click = .{ .id = TOGGLE_FOLLOW } }, // on -> off
        .{ .rest = 4 },
        .{ .move = .{ .id = CHECK_GRID, .frames = 2, .dwell = 2 } },
        .{ .click = .{ .id = CHECK_GRID } }, // on -> off
        .{ .rest = 4 },
        .{ .tween = .{ .ptr = &st.volume, .from = 41, .to = 72, .frames = 8 } },
        .{ .tween = .{ .ptr = &st.velocity, .from = 86, .to = 108, .frames = 8 } },
        .{ .move_rest = 3 },
        .{ .rest = 20 }, // let all widget hover states decay to zero
    };

    for (actions) |a| {
        switch (a) {
            .rest => |n| {
                var i: u32 = 0;
                while (i < n) : (i += 1) try runner.frame(&.{}, true);
            },
            .move => |m| {
                const r = rectOf(runner.ctx, m.id);
                const tx = r.x + r.w * m.ox;
                const ty = r.y + r.h * m.oy;
                try runner.glide(mx, my, tx, ty, m.frames, true);
                mx = tx;
                my = ty;
                var i: u32 = 0;
                while (i < m.dwell) : (i += 1) try runner.frame(&.{}, true);
            },
            .move_rest => |n| {
                try runner.glide(mx, my, rest_x, rest_y, n, true);
                mx = rest_x;
                my = rest_y;
            },
            .click => |c| {
                const r = rectOf(runner.ctx, c.id);
                mx = r.x + r.w * c.ox;
                my = r.y + r.h * c.oy;
                try runner.frame(&.{.{ .kind = .mouse_move, .x = mx, .y = my }}, true);
                try runner.frame(&.{.{ .kind = .mouse_down, .x = mx, .y = my }}, true);
                try runner.frame(&.{.{ .kind = .mouse_up, .x = mx, .y = my }}, true);
            },
            .drag => |d| {
                const r = rectOf(runner.ctx, d.id);
                const meta = runner.ctx.metas.get(d.id) orelse @panic("demo: slider meta missing");
                const b = meta.binding.slider;
                // Mirror Context.dragSlider geometry: label above, 7px side inset.
                const inset = 7 * runner.ctx.scale;
                const r_x = r.x + inset;
                const r_w = @max(1, r.w - inset * 2);
                const from = b.value.*;
                my = r.y + r.h * 0.5;
                mx = r_x + std.math.clamp((from - b.min) / (b.max - b.min), 0, 1) * r_w;
                try runner.frame(&.{.{ .kind = .mouse_move, .x = mx, .y = my }}, true);
                try runner.frame(&.{.{ .kind = .mouse_down, .x = mx, .y = my }}, true);
                var i: u32 = 1;
                while (i <= d.frames) : (i += 1) {
                    const t = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(d.frames));
                    const v = from + (d.to_value - from) * t;
                    mx = r_x + std.math.clamp((v - b.min) / (b.max - b.min), 0, 1) * r_w;
                    try runner.frame(&.{.{ .kind = .mouse_move, .x = mx, .y = my }}, true);
                }
                try runner.frame(&.{.{ .kind = .mouse_up, .x = mx, .y = my }}, true);
                b.value.* = d.to_value; // settle exactly on the scripted target
            },
            .tween => |t| {
                var i: u32 = 1;
                while (i <= t.frames) : (i += 1) {
                    const f = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(t.frames));
                    t.ptr.* = t.from + (t.to - t.from) * f;
                    try runner.frame(&.{}, true);
                }
            },
            .type_chars => |chars| {
                for (chars) |c| {
                    try runner.frame(&.{.{ .kind = .char, .char = c }}, true);
                    try runner.frame(&.{}, true);
                }
            },
            .key => |k| {
                try runner.frame(&.{.{ .kind = .key_down, .key = k }}, true);
                try runner.frame(&.{}, true);
            },
        }
    }

    try apng.finish(path);
    std.debug.print("{s}: {d} APNG frames, {d:.1} s loop\n", .{ path, apng.frames, @as(f32, @floatFromInt(apng.frames)) * 0.05 });
}

fn renderGraphics(alloc: std.mem.Allocator, path: []const u8, bd: *const Backdrop) !void {
    const HD: f32 = 2.0; // 2x supersampled output (1920x1280)
    const W: i32 = 960 * @as(i32, @intFromFloat(HD));
    const H: i32 = 640 * @as(i32, @intFromFloat(HD));
    var ctx = cpui.Context.init(alloc);
    ctx.scale = HD;
    defer ctx.deinit();
    try useBoldFont(&ctx, alloc);
    var cnv = try cpui.Canvas.init(alloc, W, H);
    defer alloc.free(cnv.px);

    for (0..10) |_| {
        ctx.time_ms +%= 16;
        ctx.pushEvent(.{ .kind = .mouse_move, .x = @as(f32, @floatFromInt(W)) * 0.5, .y = @as(f32, @floatFromInt(H)) * 0.375 });
        ctx.beginFrame(@floatFromInt(W), @floatFromInt(H));
        addImageBackdrop(&ctx, bd);

        ctx.beginOverlay();
        _ = ctx.beginBox(.{ .dir = .column, .w = .grow(), .h = .grow(), .pad = .{
            .top = 28, .bottom = 28, .left = 28, .right = 220,
        }, .gap = 18 });

        // Frosted header bar
        _ = cpui.glassBox(&ctx, .{
            .dir = .column, .w = .grow(), .h = .px(82), .pad = .xy(24, 0),
            .align_items = .center, .gap = 4, .radius = 22, .glass_blur = 30,
            .glass_highlight = 1.0, .float = true, .elevation = 16,
        });
        cpui.label(&ctx, "CPUI 渲染能力 · 磨砂 / 玻璃 / 悬浮", 22, 0x1b2233, true);
        cpui.label(&ctx, "Liquid Glass 材质（macOS 26/27）· 透镜边缘 · 自适应着色 · 高光内描边 · 多层柔和阴影", 12, 0x3d475c, false);
        ctx.closeBox();

        // Three glass cards with different blur strengths
        _ = ctx.beginBox(.{ .dir = .row, .w = .grow(), .h = .px(220), .gap = 16 });
        _ = cpui.glassBox(&ctx, .{
            .dir = .column, .w = .grow(), .h = .grow(), .pad = .all(16), .gap = 8,
            .radius = 22, .glass_blur = 14, .float = true, .elevation = 10, .hover_lift = 3,
        });
        cpui.label(&ctx, "轻磨砂 · blur 14", 14, 0x1b2233, true);
        cpui.label(&ctx, "保留更多背景细节", 11, 0x4a5568, false);
        _ = cpui.progressBar(&ctx, 38, 100, 120);
        ctx.closeBox();
        _ = cpui.glassBox(&ctx, .{
            .dir = .column, .w = .grow(), .h = .grow(), .pad = .all(16), .gap = 8,
            .radius = 22, .glass_blur = 30, .float = true, .elevation = 16, .hover_lift = 3,
            .glow = 0x38bdf8,
        });
        cpui.label(&ctx, "标准玻璃 · blur 30", 14, 0x1b2233, true);
        cpui.label(&ctx, "模糊 / 着色 / 光泽 / 内描边", 11, 0x4a5568, false);
        _ = cpui.button(&ctx, "悬浮高亮", .accent);
        ctx.closeBox();
        _ = cpui.glassBox(&ctx, .{
            .dir = .column, .w = .grow(), .h = .grow(), .pad = .all(16), .gap = 8,
            .radius = 22, .glass_blur = 44, .float = true, .elevation = 22, .hover_lift = 4,
        });
        cpui.label(&ctx, "深磨砂 · blur 44", 14, 0x1b2233, true);
        cpui.label(&ctx, "柔和散景与高悬浮高度", 11, 0x4a5568, false);
        _ = cpui.progressBar(&ctx, 82, 100, 120);
        ctx.closeBox();
        ctx.closeBox(); // card row

        // Wide floating glass card with interactive controls
        _ = cpui.glassBox(&ctx, .{
            .dir = .column, .w = .grow(), .h = .grow(), .pad = .all(18), .gap = 12,
            .radius = 26, .glass_blur = 40, .glass_highlight = 1.0,
            .float = true, .elevation = 20, .hover_lift = 4, .glow = 0x9d75ff,
        });
        _ = ctx.beginBox(.{ .dir = .row, .w = .grow(), .h = .px(36), .gap = 12, .align_items = .center });
        cpui.label(&ctx, "悬浮控件", 13, 0x1b2233, true);
        _ = cpui.button(&ctx, "普通", .normal);
        _ = cpui.button(&ctx, "主按钮", .accent);
        _ = cpui.button(&ctx, "危险", .danger);
        _ = cpui.button(&ctx, "幽灵", .ghost);
        ctx.closeBox();
        _ = ctx.beginBox(.{ .dir = .row, .w = .grow(), .h = .px(44), .gap = 10, .align_items = .center });
        _ = cpui.iconButton(&ctx, null, .play, .accent, 40);
        _ = cpui.iconButton(&ctx, null, .pause, .normal, 40);
        _ = cpui.iconButton(&ctx, null, .stop, .normal, 40);
        _ = cpui.iconButton(&ctx, null, .rewind, .normal, 40);
        _ = cpui.iconButton(&ctx, null, .loop, .accent, 40);
        cpui.separator(&ctx, true);
        cpui.monoLabel(&ctx, "00:00.000  120 BPM  1/8", 18, 0x0f766e);
        ctx.closeBox();
        cpui.separator(&ctx, false);
        _ = ctx.beginBox(.{ .dir = .row, .w = .grow(), .h = .px(40), .gap = 20, .align_items = .center });
        cpui.label(&ctx, "中文 / English / 1234567890", 18, 0x1b2233, true);
        _ = cpui.progressBar(&ctx, 68, 100, 160);
        ctx.closeBox();
        ctx.closeBox(); // bottom card

        ctx.closeBox(); // overlay padding
        ctx.endOverlay();
        ctx.endFrame(&cnv);
    }
    try cnv.savePng(alloc, path);
}

pub fn main() !void {
    const alloc = std.heap.page_allocator;
    const img = image_mod.loadPng(alloc, "assets/backdrop_xuanling.png") catch |err| {
        std.debug.print("backdrop assets/backdrop_xuanling.png: {t}\n", .{err});
        return err;
    };
    defer img.deinit(alloc);
    std.debug.print("backdrop {d}x{d}\n", .{ img.w, img.h });

    // Framing: zoom slightly past the plain cover fit and park the character in
    // the wallpaper column the panels leave open on the right.
    const widgets_bd = Backdrop{ .img = &img, .cover = .{ .focus_x = 0.402, .focus_y = 0.458, .zoom = 1.35 } };
    const graphics_bd = Backdrop{ .img = &img, .cover = .{ .focus_x = 0.365, .focus_y = 0.458, .zoom = 1.25 } };

    try renderWidgetsAnim(alloc, "assets/widgets.png", &widgets_bd);
    try renderGraphics(alloc, "assets/graphics.png", &graphics_bd);
    std.debug.print("CPUI demo wrote animated widgets.png (APNG) and graphics.png\n", .{});
}