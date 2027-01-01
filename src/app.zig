//! Interactive showcase app: a live window that exercises every CPUI feature —
//! widgets, layout, glass materials, themes, custom raster drawing.
const std = @import("std");
const cpui = @import("cpui.zig");
const image_mod = @import("image.zig");

const W: i32 = 1100;
const H: i32 = 690;

const PAGES = [_][]const u8{ "基础控件", "数值与进度", "输入与排版", "玻璃材质", "自绘能力" };

const App = struct {
    inited: bool = false,
    alloc: std.mem.Allocator = undefined,
    img: ?image_mod.Image = null,
    name_buf: cpui.TextBuffer = undefined,

    liquid: bool = true,
    show_perf: bool = true,
    page: usize = 0,

    loop_on: bool = true,
    follow: bool = false,
    audio: bool = true,
    grid: bool = false,
    volume: f32 = 64,
    speed: f32 = 1.2,
    progress: f32 = 46,
    clicks: u32 = 3,

    frames: u32 = 0,
    last_ms: u64 = 0,
    fps: f32 = 60,
};
var app: App = .{};

const SIDEBAR_W: f32 = 214;
const BACKDROP_ID = cpui.hashId(0xB0, "backdrop");

fn findNodeByWidget(ctx: *cpui.Context, id: cpui.Id) usize {
    var i = ctx.nodes.items.len;
    while (i > 0) {
        i -= 1;
        if (ctx.nodes.items[i].widget_id) |wid| if (wid == id) return i;
    }
    return ctx.root_idx;
}

// ---------------------------------------------------------------- backdrop

/// The wallpaper + scrim is static per window size, but the frame it lands in is
/// rebuilt every tick. Render it once into its own layer and memcpy it, instead
/// of re-sampling the 2048x1152 photo 1.7M times per frame.
const BackdropLayer = struct {
    canvas: ?cpui.Canvas = null,
    src: ?*anyopaque = null,
};
var backdrop_layer: BackdropLayer = .{};

fn paintBackdrop(cnv: *cpui.Canvas, r: cpui.Rect, user: ?*anyopaque) void {
    cnv.clear(0xe9edf4);
    if (user) |p| {
        const img: *const image_mod.Image = @ptrCast(@alignCast(p));
        const cover: image_mod.Cover = .{ .focus_x = 0.402, .focus_y = 0.458, .zoom = 1.35 };
        image_mod.drawCoverFramed(cnv, img.*, r, cover);
        // Gentle scrim so the glass keeps its depth over the bright artwork.
        cnv.blendRoundRect(r, 0, cpui.render.rgba(0x1b, 0x27, 0x40, 0x24));
    } else {
        cnv.fillLinearGradient(r, 0, cpui.render.rgb(0xdf, 0xe6, 0xf2), cpui.render.rgb(0xf4, 0xf7, 0xfc));
    }
}

fn drawBackdrop(cnv: *cpui.Canvas, ctx: *cpui.Context, r: cpui.Rect, user: ?*anyopaque) void {
    const old = cnv.pushClip(r);
    defer cnv.setClip(old);
    const full = cpui.Rect.init(0, 0, @floatFromInt(cnv.width), @floatFromInt(cnv.height));
    const cache_ok = if (backdrop_layer.canvas) |c|
        (c.width == cnv.width and c.height == cnv.height and backdrop_layer.src == user)
    else
        false;
    if (!cache_ok) {
        if (backdrop_layer.canvas) |c| ctx.alloc.free(c.px);
        backdrop_layer.canvas = cpui.Canvas.init(ctx.alloc, cnv.width, cnv.height) catch null;
        backdrop_layer.src = null;
        if (backdrop_layer.canvas) |*c| {
            paintBackdrop(c, full, user);
            backdrop_layer.src = user;
        }
    }
    if (backdrop_layer.canvas) |c| {
        // Only the clipped region: under damage tracking this doubles as the
        // "reset the dirty rect to the pristine wallpaper" step.
        const dst = cnv.clip.intersect(full);
        const x0: i32 = @intFromFloat(@max(0, dst.x));
        const y0: i32 = @intFromFloat(@max(0, dst.y));
        const x1: i32 = @intFromFloat(@min(@as(f32, @floatFromInt(cnv.width)), dst.x + dst.w));
        const y1: i32 = @intFromFloat(@min(@as(f32, @floatFromInt(cnv.height)), dst.y + dst.h));
        if (x1 > x0 and y1 > y0) {
            var y = y0;
            while (y < y1) : (y += 1) {
                const row: usize = @as(usize, @intCast(y)) * @as(usize, @intCast(c.width));
                const a: usize = row + @as(usize, @intCast(x0));
                const b: usize = row + @as(usize, @intCast(x1));
                @memcpy(cnv.px[a..b], c.px[a..b]);
            }
        }
    } else {
        paintBackdrop(cnv, r, user);
    }
}

fn addBackdrop(ctx: *cpui.Context) void {
    _ = ctx.beginBox(.{ .dir = .column, .w = .grow(), .h = .grow(), .bg = ctx.theme.bg });
    _ = ctx.customArea(BACKDROP_ID, .{ .w = .grow(), .h = .grow(), .clip = true });
    const user: ?*anyopaque = if (app.img) |*img| @ptrCast(img) else null;
    const ni = findNodeByWidget(ctx, BACKDROP_ID);
    ctx.nodes.items[ni].static_draw = true;
    ctx.attachCustomDraw(ni, drawBackdrop, user);
    ctx.closeBox();
}

// ------------------------------------------------------------------- theme

fn themeFor(liquid: bool) cpui.Theme {
    // One designed look: no light/dark variants, only the material toggle.
    var t = cpui.Theme{};
    t.liquid_glass = liquid;
    return t;
}

// ------------------------------------------------------------ custom draws

fn drawSwatches(cnv: *cpui.Canvas, ctx: *cpui.Context, r: cpui.Rect, _: ?*anyopaque) void {
    const s = ctx.scale;
    const old = cnv.pushClip(r);
    defer cnv.setClip(old);
    const swatches = [_]u32{ 0x0a84ff, 0x30d158, 0x64d2ff, 0xff9f0a, 0xff375f, 0xbf5af2 };
    const cw = (r.w - 24 * s) / @as(f32, @floatFromInt(swatches.len));
    for (swatches, 0..) |col, i| {
        const x = r.x + 12 * s + @as(f32, @floatFromInt(i)) * cw;
        const bar = cpui.Rect.init(x + 2 * s, r.y + 10 * s, cw - 4 * s, 26 * s);
        cnv.fillRoundRect(bar, 7 * s, col);
        cnv.glossSheen(bar, 7 * s, 0.6);
    }
    _ = ctx.fonts.draw(cnv, r.x + 12 * s, r.y + 56 * s, "色板 · 圆角 · 顶部光泽", 11 * s, ctx.theme.text_secondary, false);
}

fn drawCanvasDemo(cnv: *cpui.Canvas, ctx: *cpui.Context, r: cpui.Rect, _: ?*anyopaque) void {
    const s = ctx.scale;
    const old = cnv.pushClip(r);
    defer cnv.setClip(old);
    const t: f32 = @floatFromInt(ctx.time_ms % 4000);

    // Animated spectrum: direct pixel-pushing through fillRoundRect.
    const bars: usize = 28;
    const gap = 3 * s;
    const bw = (r.w - 40 * s - gap * @as(f32, @floatFromInt(bars - 1))) / @as(f32, @floatFromInt(bars));
    for (0..bars) |i| {
        const phase: f32 = @as(f32, @floatFromInt(i)) * 0.42;
        const a = 0.5 + 0.5 * @sin(t / 700.0 + phase);
        const b = 0.5 + 0.5 * @sin(t / 430.0 + phase * 1.7);
        const hh = (14 + 62 * (a * 0.6 + b * 0.4)) * s;
        const x = r.x + 20 * s + @as(f32, @floatFromInt(i)) * (bw + gap);
        const y = r.y + 96 * s - hh;
        const col = cpui.render.mixColor(ctx.theme.accent, ctx.theme.success, a);
        cnv.fillRoundRect(cpui.Rect.init(x, y, bw, hh), 3 * s, col);
    }

    // Gradient, alpha stacking, primitives.
    cnv.fillLinearGradient(
        cpui.Rect.init(r.x + 20 * s, r.y + 108 * s, r.w - 40 * s, 16 * s),
        8 * s,
        cpui.render.rgb(0x0a, 0x84, 0xff),
        cpui.render.rgb(0xbf, 0x5a, 0xf2),
    );
    var i: usize = 0;
    while (i < 6) : (i += 1) {
        const rr = (9.0 + @as(f32, @floatFromInt(i)) * 2.0) * s;
        cnv.fillCircle(r.x + (36.0 + @as(f32, @floatFromInt(i)) * 26.0) * s, r.y + 156 * s, rr, cpui.render.withAlpha(0x0a84ff, 0.18 + 0.1 * @as(f32, @floatFromInt(i))));
    }
    cnv.fillTriangle(
        .{ .x = r.x + (250) * s, .y = r.y + 142 * s },
        .{ .x = r.x + (250) * s, .y = r.y + 172 * s },
        .{ .x = r.x + (286) * s, .y = r.y + 157 * s },
        0xff9f0a,
    );
    cnv.blendRoundRect(
        cpui.Rect.init(r.x + 300 * s, r.y + 140 * s, 120 * s, 34 * s),
        10 * s,
        cpui.render.rgba(0xff, 0x37, 0x5f, 0x66),
    );
    cnv.strokeRoundRect(
        cpui.Rect.init(r.x + 300 * s, r.y + 140 * s, 120 * s, 34 * s),
        10 * s,
        1.5 * s,
        cpui.render.withAlpha(0xffffff, 0.5),
    );
    _ = ctx.fonts.draw(cnv, r.x + 20 * s, r.y + 186 * s, "渐变 / 半透明叠加 / 圆 / 三角 / 描边 / 中文文本渲染", 11 * s, ctx.theme.text_secondary, false);
}

// -------------------------------------------------------------- pages

fn pageBasic(ctx: *cpui.Context) void {
    cpui.label(ctx, "按钮", 12, ctx.theme.text_muted, true);
    _ = ctx.beginBox(.{ .dir = .row, .w = .grow(), .h = .px(34), .gap = 10, .align_items = .center });
    if (cpui.button(ctx, "普通", .normal).clicked) app.clicks += 1;
    if (cpui.button(ctx, "主按钮", .accent).clicked) app.clicks += 1;
    if (cpui.button(ctx, "危险", .danger).clicked) app.clicks += 1;
    if (cpui.button(ctx, "幽灵", .ghost).clicked) app.clicks += 1;
    _ = cpui.buttonOpts(ctx, null, "禁用", .normal, false);
    ctx.closeBox();

    cpui.label(ctx, "图标按钮", 12, ctx.theme.text_muted, true);
    _ = ctx.beginBox(.{ .dir = .row, .w = .grow(), .h = .px(52), .gap = 8, .align_items = .center });
    if (cpui.iconButton(ctx, null, .play, .accent, 44).clicked) app.clicks += 1;
    if (cpui.iconButton(ctx, null, .pause, .normal, 44).clicked) app.clicks += 1;
    if (cpui.iconButton(ctx, null, .stop, .normal, 44).clicked) app.clicks += 1;
    if (cpui.iconButton(ctx, null, .rewind, .normal, 44).clicked) app.clicks += 1;
    if (cpui.iconButton(ctx, null, .loop, .accent, 44).clicked) app.clicks += 1;
    ctx.closeBox();

    cpui.separator(ctx, false);

    cpui.label(ctx, "开关 / 复选", 12, ctx.theme.text_muted, true);
    _ = ctx.beginBox(.{ .dir = .row, .w = .grow(), .h = .px(34), .gap = 24, .align_items = .center });
    _ = cpui.toggle(ctx, null, "循环播放", &app.loop_on);
    _ = cpui.toggle(ctx, null, "自动跟随", &app.follow);
    _ = cpui.checkbox(ctx, null, "启用音频", &app.audio);
    _ = cpui.checkbox(ctx, null, "显示网格", &app.grid);
    ctx.closeBox();

    cpui.separator(ctx, false);

    cpui.label(ctx, "滑块", 12, ctx.theme.text_muted, true);
    _ = ctx.beginBox(.{ .dir = .row, .w = .grow(), .h = .px(40), .gap = 26, .align_items = .center });
    _ = cpui.sliderEx(ctx, cpui.hashId(1, "vol"), "音量", &app.volume, 0, 100, 1, 240, true);
    _ = cpui.sliderEx(ctx, cpui.hashId(1, "spd"), "速度", &app.speed, 0.2, 4, 0.1, 240, true);
    ctx.closeBox();

    cpui.label(
        ctx,
        "所有控件支持悬停高亮、按下反馈、键盘焦点与禁用态；交互结果直接写回调用方指针。",
        11,
        ctx.theme.text_muted,
        false,
    );
}

fn pageValues(ctx: *cpui.Context) void {
    cpui.label(ctx, "数值控件", 12, ctx.theme.text_muted, true);
    _ = ctx.beginBox(.{ .dir = .row, .w = .grow(), .h = .px(40), .gap = 26, .align_items = .center });
    _ = cpui.sliderEx(ctx, cpui.hashId(2, "v1"), "音量", &app.volume, 0, 100, 1, 220, true);
    _ = cpui.sliderEx(ctx, cpui.hashId(2, "v2"), "速度", &app.speed, 0.2, 4, 0.1, 220, true);
    ctx.closeBox();

    _ = ctx.beginBox(.{ .dir = .row, .w = .grow(), .h = .px(26), .gap = 18, .align_items = .center });
    cpui.monoLabel(ctx, "音量 62.0%   速度 1.2x   进度 46%", 16, ctx.theme.success);
    ctx.closeBox();

    cpui.separator(ctx, false);

    cpui.label(ctx, "进度条", 12, ctx.theme.text_muted, true);
    _ = cpui.progressBar(ctx, app.progress, 100, 360);
    _ = cpui.progressBar(ctx, 80, 100, 360);
    _ = cpui.progressBar(ctx, 12, 100, 360);

    _ = ctx.beginBox(.{ .dir = .row, .w = .grow(), .h = .px(34), .gap = 12, .align_items = .center });
    cpui.label(ctx, "自定义进度值", 12, ctx.theme.text_secondary, false);
    _ = cpui.slider(ctx, cpui.hashId(2, "prog"), "", &app.progress, 0, 100, 1);
    ctx.closeBox();

    cpui.label(ctx, "进度条与滑块共用同一套几何/抗锯齿路径，数值实时回写。", 11, ctx.theme.text_muted, false);
}

fn pageText(ctx: *cpui.Context) void {
    cpui.label(ctx, "文本输入", 12, ctx.theme.text_muted, true);
    _ = ctx.beginBox(.{ .dir = .row, .w = .grow(), .h = .px(38), .gap = 16, .align_items = .center });
    _ = cpui.textField(ctx, null, &app.name_buf, "输入点什么…", 320);
    cpui.label(ctx, app.name_buf.text(), 14, ctx.theme.text, false);
    ctx.closeBox();

    cpui.separator(ctx, false);

    cpui.label(ctx, "排版", 12, ctx.theme.text_muted, true);
    cpui.label(ctx, "标题 · 24px 粗体", 24, ctx.theme.text, true);
    cpui.label(ctx, "小标题 · 18px", 18, ctx.theme.text, false);
    cpui.label(ctx, "正文 · 14px regular，用于说明性文字与长句排版。", 14, ctx.theme.text_secondary, false);
    cpui.label(ctx, "辅助文字 · 12px，min 行距 1.5", 12, ctx.theme.text_muted, false);
    cpui.label(ctx, "辅助文字 · 11px", 11, ctx.theme.text_muted, false);
    cpui.monoLabel(ctx, "00:12.345   120 BPM   1/8   MONO", 16, ctx.theme.success);
    cpui.label(ctx, "混合排版：中文 / English / 1234567890 / 标点，”“！？——", 14, ctx.theme.text, false);

    cpui.separator(ctx, false);
    cpui.label(ctx, "文本框支持光标、选区、Ctrl+C/V、输入法预编辑框。", 11, ctx.theme.text_muted, false);
}

fn pageGlass(ctx: *cpui.Context) void {
    cpui.label(ctx, "同一材质的三种模糊强度", 12, ctx.theme.text_muted, true);
    _ = ctx.beginBox(.{ .dir = .row, .w = .grow(), .h = .px(180), .gap = 16 });
    const blur_vals = [_]f32{ 14, 30, 44 };
    const titles = [_][]const u8{ "轻磨砂 · blur 14", "标准玻璃 · blur 30", "深磨砂 · blur 44" };
    const notes = [_][]const u8{ "保留背景细节", "透镜边缘 + 自适应着色", "柔和散景，最高悬浮" };
    for (blur_vals, 0..) |bv, i| {
        _ = cpui.glassBox(ctx, .{
            .dir = .column, .w = .grow(), .h = .grow(), .pad = .all(16), .gap = 8,
            .radius = 22, .glass_blur = bv, .glass_highlight = 1.0,
            .float = true, .elevation = 10 + @as(f32, @floatFromInt(i)) * 6, .hover_lift = 3,
        });
        cpui.label(ctx, titles[i], 13, ctx.theme.text, true);
        cpui.label(ctx, notes[i], 11, ctx.theme.text_secondary, false);
        _ = cpui.progressBar(ctx, 30 + @as(f32, @floatFromInt(i)) * 30, 100, 150);
        ctx.closeBox();
    }
    ctx.closeBox();

    cpui.separator(ctx, false);
    cpui.label(ctx, "悬浮卡（floatBox）与发光", 12, ctx.theme.text_muted, true);
    _ = ctx.beginBox(.{ .dir = .row, .w = .grow(), .h = .px(120), .gap = 16 });
    _ = cpui.floatBox(ctx, .{
        .dir = .column, .w = .grow(), .h = .grow(), .pad = .all(14), .gap = 6,
        .radius = 20, .glass = true, .glass_blur = 22, .elevation = 16,
    });
    cpui.label(ctx, "浮动玻璃卡", 13, ctx.theme.text, true);
    cpui.label(ctx, "悬停时整体上浮 3px，阴影随之扩散。", 11, ctx.theme.text_secondary, false);
    ctx.closeBox();
    _ = cpui.glassBox(ctx, .{
        .dir = .column, .w = .grow(), .h = .grow(), .pad = .all(14), .gap = 6,
        .radius = 20, .glass_blur = 26, .float = true, .elevation = 18, .hover_lift = 4,
        .glow = 0x0a84ff,
    });
    cpui.label(ctx, "悬停发光", 13, ctx.theme.text, true);
    cpui.label(ctx, "glow 会沿轮廓外描一圈主题色。", 11, ctx.theme.text_secondary, false);
    ctx.closeBox();
    ctx.closeBox();
    cpui.label(ctx, "当前材质：Liquid Glass（透镜边缘 / 自适应着色 / 环状高光 / 乳白提亮）。", 11, ctx.theme.text_muted, false);
}

fn pageDraw(ctx: *cpui.Context) void {
    cpui.label(ctx, "色板与光泽", 12, ctx.theme.text_muted, true);
    const sw_id = cpui.hashId(4, "swatches");
    _ = ctx.customArea(sw_id, .{ .w = .grow(), .h = .px(70), .clip = true });
    ctx.attachCustomDraw(findNodeByWidget(ctx, sw_id), drawSwatches, null);
    ctx.closeBox();

    cpui.label(ctx, "直接光栅化", 12, ctx.theme.text_muted, true);
    const cd_id = cpui.hashId(4, "canvas_demo");
    _ = ctx.customArea(cd_id, .{ .w = .grow(), .h = .grow(), .clip = true });
    ctx.attachCustomDraw(findNodeByWidget(ctx, cd_id), drawCanvasDemo, null);
    ctx.closeBox();
}

// ------------------------------------------------------- performance HUD

/// One readout: tiny caption above a monospaced value.
fn cell(ctx: *cpui.Context, caption: []const u8, value: []const u8) void {
    _ = ctx.beginBox(.{ .dir = .column, .w = .fit(), .h = .px(40), .gap = 1 });
    cpui.label(ctx, caption, 9, ctx.theme.text_muted, false);
    cpui.monoLabel(ctx, value, 12, ctx.theme.success);
    ctx.closeBox();
}

// The HUD only refreshes its text a few times per second: a stats overlay that
// rewrites itself every frame would keep the damage tracker busy for no reason.
var hud_strs: [6][40]u8 = std.mem.zeroes([6][40]u8);
var hud_lens: [6]usize = std.mem.zeroes([6]usize);
var hud_fmt_ms: u64 = 0;

fn hudText(i: usize, comptime fmt: []const u8, args: anytype) []const u8 {
    return std.fmt.bufPrint(hud_strs[i][0..], fmt, args) catch "-";
}

fn perfHud(ctx: *cpui.Context) void {
    if (!cpui.perf.enabled) return; // release builds carry no monitoring UI
    const st = cpui.perf.stats();
    // Refresh the readouts ~5x/s; between refreshes the same strings are drawn,
    // so the damage tracker sees no change and the frame stays free.
    if (ctx.time_ms -| hud_fmt_ms >= 200) {
        hud_fmt_ms = ctx.time_ms;
        hud_lens[0] = hudText(0, "{d:.0}fps", .{st.fps}).len;
        hud_lens[1] = hudText(1, "{d:.1}/{d:.1}/{d:.1}", .{ st.avg_ms, st.p95_ms, st.max_ms }).len;
        hud_lens[2] = hudText(2, "{d:.1}/{d:.1}/{d:.1}/{d:.1}", .{ st.avg_build_ms, st.avg_layout_ms, st.avg_paint_ms, st.avg_present_ms }).len;
        hud_lens[3] = hudText(3, "{d:.1}/{d:.1}/{d:.1}", .{ st.blur_ms, st.composite_ms, st.text_ms }).len;
        hud_lens[4] = hudText(4, "{d:.1}/{d}", .{ st.blur_mpx, st.glass_surfaces }).len;
        hud_lens[5] = hudText(5, "{d:.2}/{d}", .{ st.damage_mpx, st.nodes }).len;
    }

    _ = cpui.glassBox(ctx, .{
        .dir = .row, .w = .grow(), .h = .px(58), .pad = .xy(16, 6),
        .align_items = .center, .gap = 22, .radius = 18, .glass_blur = 20,
        .float = true, .elevation = 8,
    });
    cell(ctx, "帧率", hud_strs[0][0..hud_lens[0]]);
    cell(ctx, "帧时间 avg/p95/max", hud_strs[1][0..hud_lens[1]]);
    cell(ctx, "构建/布局/绘制/呈现", hud_strs[2][0..hud_lens[2]]);
    cell(ctx, "模糊/合成/文本 ms", hud_strs[3][0..hud_lens[3]]);
    cell(ctx, "模糊 Mpx / 玻璃面", hud_strs[4][0..hud_lens[4]]);
    cell(ctx, "损伤 Mpx / 节点", hud_strs[5][0..hud_lens[5]]);
    ctx.closeBox();
}

// -------------------------------------------------------------- chrome

fn sidebar(ctx: *cpui.Context) void {
    _ = cpui.glassBox(ctx, .{
        .dir = .column, .w = .px(SIDEBAR_W), .h = .grow(), .pad = .all(14), .gap = 8,
        .radius = 24, .glass_blur = 34, .glass_highlight = 1.0,
        .float = true, .elevation = 14,
    });
    cpui.label(ctx, "CPUI", 30, ctx.theme.text, true);
    cpui.label(ctx, "纯 Zig 软件渲染 UI 库", 11, ctx.theme.text_secondary, false);
    cpui.separator(ctx, false);
    for (PAGES, 0..) |name, i| {
        const id = cpui.hashId(5 + @as(u64, i), "nav");
        const kind: cpui.ButtonStyle = if (app.page == i) .accent else .ghost;
        const res = cpui.buttonOpts(ctx, id, name, kind, true);
        if (res.clicked) {
            app.page = i;
            app.clicks += 1;
        }
    }
    // Spacer pushes the footer block to the bottom of the sidebar.
    _ = ctx.beginBox(.{ .dir = .column, .w = .grow(), .h = .grow() });
    ctx.closeBox();
    cpui.separator(ctx, false);
    if (cpui.buttonOpts(ctx, cpui.hashId(9, "mat"), if (app.liquid) "材质：Liquid" else "材质：磨砂", .ghost, true).clicked) {
        app.liquid = !app.liquid;
    }
    if (comptime cpui.perf.enabled) {
        if (cpui.buttonOpts(ctx, cpui.hashId(9, "hud"), if (app.show_perf) "性能 HUD：开" else "性能 HUD：关", .ghost, true).clicked) {
            app.show_perf = !app.show_perf;
        }
    }
    cpui.label(ctx, "单一主题 · 无深浅切换", 10, ctx.theme.text_muted, false);
    cpui.label(ctx, "Esc 关闭窗口 · 右上角 × 退出", 10, ctx.theme.text_muted, false);
    ctx.closeBox();
}

fn header(ctx: *cpui.Context) void {
    _ = cpui.glassBox(ctx, .{
        .dir = .row, .w = .grow(), .h = .px(64), .pad = .xy(20, 0),
        .align_items = .center, .gap = 14, .radius = 22, .glass_blur = 30,
        .glass_highlight = 1.0, .float = true, .elevation = 12,
    });
    _ = ctx.beginBox(.{ .dir = .column, .w = .grow(), .h = .fit(), .gap = 2 });
    cpui.label(ctx, "CPUI 组件演示 · 全部特性", 18, ctx.theme.text, true);
    cpui.label(ctx, "即时模式布局 / 输入路由 / 光栅化 / 文本 / 玻璃材质，全部纯 Zig。", 11, ctx.theme.text_secondary, false);
    ctx.closeBox();
    cpui.monoLabel(ctx, app.name_buf.text(), 12, ctx.theme.success);
    ctx.closeBox();
}

fn footer(ctx: *cpui.Context) void {
    _ = cpui.glassBox(ctx, .{
        .dir = .row, .w = .grow(), .h = .px(36), .pad = .xy(18, 0),
        .align_items = .center, .gap = 16, .radius = 16, .glass_blur = 24,
        .glass_highlight = 1.0, .float = true, .elevation = 8,
    });
    cpui.label(ctx, "交互次数", 11, ctx.theme.text_muted, false);
    _ = ctx.beginBox(.{ .dir = .row, .w = .fit(), .h = .fit() });
    cpui.monoLabel(ctx, numText(app.clicks), 12, ctx.theme.text);
    ctx.closeBox();
    cpui.separator(ctx, true);
    cpui.label(ctx, "帧率", 11, ctx.theme.text_muted, false);
    cpui.monoLabel(ctx, fpsText(app.fps), 12, ctx.theme.success);
    cpui.separator(ctx, true);
    cpui.label(ctx, if (app.loop_on) "循环：开" else "循环：关", 11, ctx.theme.text_secondary, false);
    cpui.label(ctx, if (app.audio) "音频：开" else "音频：关", 11, ctx.theme.text_secondary, false);
    ctx.closeBox();
}

var text_buf: [32]u8 = undefined;
fn numText(v: u32) []const u8 {
    return std.fmt.bufPrint(&text_buf, "{d:>5}", .{v}) catch "0";
}

var fps_buf: [32]u8 = undefined;
fn fpsText(v: f32) []const u8 {
    return std.fmt.bufPrint(&fps_buf, "{d:.0} FPS", .{v}) catch "0";
}

// ---------------------------------------------------------------- hook

fn build(ctx: *cpui.Context) void {
    if (!app.inited) {
        app.inited = true;
        app.alloc = ctx.alloc;
        app.img = image_mod.loadPng(ctx.alloc, "assets/backdrop_xuanling.png") catch null;
        app.name_buf = cpui.TextBuffer.init(ctx.alloc, "Liquid Glass");
        app.last_ms = ctx.time_ms;
    }
    // Frame timing.
    if (ctx.time_ms > app.last_ms and app.last_ms > 0) {
        const dt: f32 = @floatFromInt(ctx.time_ms - app.last_ms);
        if (dt > 0) app.fps = app.fps * 0.9 + (1000.0 / dt) * 0.1;
    }
    app.last_ms = ctx.time_ms;
    app.frames +%= 1;

    ctx.setTheme(themeFor(app.liquid));

    addBackdrop(ctx);
    ctx.beginOverlay();
    _ = ctx.beginBox(.{
        .dir = .row, .w = .grow(), .h = .grow(), .gap = 16,
        .pad = .{ .top = 16, .bottom = 16, .left = 16, .right = 16 },
    });
    sidebar(ctx);

    _ = ctx.beginBox(.{ .dir = .column, .w = .grow(), .h = .grow(), .gap = 14 });
    header(ctx);
    _ = cpui.glassBox(ctx, .{
        .dir = .column, .w = .grow(), .h = .grow(), .pad = .all(20), .gap = 12,
        .radius = 26, .glass_blur = 46, .glass_highlight = 1.0,
        .float = true, .elevation = 18,
    });
    switch (app.page) {
        0 => pageBasic(ctx),
        1 => pageValues(ctx),
        2 => pageText(ctx),
        3 => pageGlass(ctx),
        else => pageDraw(ctx),
    }
    ctx.closeBox();
    if (app.show_perf) perfHud(ctx);
    footer(ctx);
    ctx.closeBox();

    ctx.closeBox();
    ctx.endOverlay();
}

pub fn main() !void {
    const alloc = std.heap.page_allocator;
    try cpui.win32.run(alloc, "CPUI · Liquid Glass 组件演示", W, H, 1.0, build);
}
