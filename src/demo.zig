//! Offline component/rendering showcase: generates preview PNGs with real CPUI widgets.
const std = @import("std");
const cpui = @import("cpui.zig");

fn findNodeByWidget(ctx: *cpui.Context, id: cpui.Id) usize {
    var i = ctx.nodes.items.len;
    while (i > 0) {
        i -= 1;
        if (ctx.nodes.items[i].widget_id) |wid| if (wid == id) return i;
    }
    return ctx.root_idx;
}

const DECO_ID = cpui.hashId(0xD0C0, "decoration");

fn drawDeco(cnv: *cpui.Canvas, ctx: *cpui.Context, r: cpui.Rect, _: ?*anyopaque) void {
    const s = ctx.scale;
    const old = cnv.pushClip(r);
    defer cnv.setClip(old);
    cnv.fillRect(r, 0x0e1320);
    cnv.fillRoundRect(cpui.Rect.init(r.x + 12 * s, r.y + 12 * s, r.w - 24 * s, r.h - 24 * s), 10 * s, 0x161e30);
    cnv.strokeRoundRect(cpui.Rect.init(r.x + 12 * s, r.y + 12 * s, r.w - 24 * s, r.h - 24 * s), 10 * s, 1.2 * s, cpui.render.withAlpha(0x35476c, 1));
    const swatches = [_]u32{ 0x8b5cf6, 0x2dd4bf, 0x38bdf8, 0xf59e0b, 0xf472ac, 0x45d48e };
    const cw = (r.w - 48 * s) / @as(f32, @floatFromInt(swatches.len));
    for (swatches, 0..) |col, i| {
        const x = r.x + 24 * s + @as(f32, @floatFromInt(i)) * cw;
        cnv.fillRoundRect(cpui.Rect.init(x + 3 * s, r.y + 26 * s, cw - 6 * s, 28 * s), 6 * s, col);
    }
    _ = ctx.fonts.draw(cnv, r.x + 24 * s, r.y + 66 * s, "自定义绘制区域 · 圆角 / 描边 / 色板 / 中文文本", 12 * s, 0xb9c5dd, false);
    cnv.fillCircle(r.x + 34 * s, r.y + 108 * s, 9 * s, cpui.render.withAlpha(0x8b5cf6, 0.85));
    cnv.fillCircle(r.x + 56 * s, r.y + 108 * s, 9 * s, cpui.render.withAlpha(0x2dd4bf, 0.65));
    cnv.fillTriangle(.{ .x = r.x + 80 * s, .y = r.y + 99 * s }, .{ .x = r.x + 80 * s, .y = r.y + 117 * s }, .{ .x = r.x + 98 * s, .y = r.y + 108 * s }, 0xf59e0b);
    _ = ctx.fonts.draw(cnv, r.x + 120 * s, r.y + 100 * s, "圆 / 半透明叠加 / 三角形", 11 * s, 0x9aa9c6, false);
}

fn renderWidgets(alloc: std.mem.Allocator, path: []const u8) !void {
    const W: i32 = 1080;
    const H: i32 = 600;
    var ctx = cpui.Context.init(alloc);
    defer ctx.deinit();
    var cnv = try cpui.Canvas.init(alloc, W, H);
    defer alloc.free(cnv.px);

    var loop_on = true;
    var follow = false;
    var audio_on = true;
    var grid_on = false;
    var volume: f32 = 72;
    var velocity: f32 = 108;
    var name_buf = cpui.TextBuffer.init(alloc, "CPUI 纯 Zig UI");
    defer name_buf.deinit();

    for (0..3) |_| {
        ctx.time_ms +%= 16;
        ctx.beginFrame(@floatFromInt(W), @floatFromInt(H));
        _ = ctx.beginBox(.{ .dir = .column, .w = .grow(), .h = .grow(), .pad = .all(20), .gap = 12, .bg = ctx.theme.bg });
        cpui.label(&ctx, "CPUI 组件展示 · Widgets", 20, 0x9d75ff, true);
        cpui.label(&ctx, "纯 Zig 即时模式软件渲染 UI 库（Windows / 零 C 依赖）", 12, 0x8c9ab8, false);
        cpui.separator(&ctx, false);

        _ = ctx.beginBox(.{ .dir = .row, .w = .grow(), .h = .px(36), .gap = 10, .align_items = .center });
        cpui.label(&ctx, "按钮", 12, 0x8c9ab8, false);
        _ = cpui.button(&ctx, "普通", .normal);
        _ = cpui.button(&ctx, "主按钮", .accent);
        _ = cpui.button(&ctx, "危险", .danger);
        _ = cpui.button(&ctx, "幽灵", .ghost);
        ctx.closeBox();

        _ = ctx.beginBox(.{ .dir = .row, .w = .grow(), .h = .px(48), .gap = 8, .align_items = .center });
        cpui.label(&ctx, "图标", 12, 0x8c9ab8, false);
        _ = cpui.iconButton(&ctx, null, .play, .accent, 44);
        _ = cpui.iconButton(&ctx, null, .pause, .normal, 44);
        _ = cpui.iconButton(&ctx, null, .stop, .normal, 44);
        _ = cpui.iconButton(&ctx, null, .rewind, .normal, 44);
        _ = cpui.iconButton(&ctx, null, .loop, .accent, 44);
        ctx.closeBox();

        cpui.separator(&ctx, false);
        _ = ctx.beginBox(.{ .dir = .row, .w = .grow(), .h = .px(34), .gap = 26, .align_items = .center });
        cpui.label(&ctx, "开关/复选", 12, 0x8c9ab8, false);
        _ = cpui.toggle(&ctx, null, "循环播放", &loop_on);
        _ = cpui.toggle(&ctx, null, "自动跟随", &follow);
        _ = cpui.checkbox(&ctx, null, "启用音频", &audio_on);
        _ = cpui.checkbox(&ctx, null, "显示网格", &grid_on);
        ctx.closeBox();

        cpui.separator(&ctx, false);
        _ = ctx.beginBox(.{ .dir = .row, .w = .grow(), .h = .px(40), .gap = 24, .align_items = .center });
        cpui.label(&ctx, "滑块/进度", 12, 0x8c9ab8, false);
        _ = cpui.sliderEx(&ctx, cpui.hashId(1, "vol"), "音量", &volume, 0, 100, 1, 200, true);
        _ = cpui.sliderEx(&ctx, cpui.hashId(1, "vel"), "力度", &velocity, 1, 127, 1, 200, true);
        _ = cpui.progressBar(&ctx, 68, 100, 120);
        ctx.closeBox();

        cpui.separator(&ctx, false);
        _ = ctx.beginBox(.{ .dir = .row, .w = .grow(), .h = .px(34), .gap = 20, .align_items = .center });
        cpui.label(&ctx, "文本输入", 12, 0x8c9ab8, false);
        _ = cpui.textField(&ctx, null, &name_buf, "输入名称", 260);
        cpui.monoLabel(&ctx, "00:12.345", 18, 0x35d6bb);
        ctx.closeBox();

        cpui.separator(&ctx, false);
        const deco_id = cpui.hashId(2, "deco_box");
        _ = ctx.customArea(deco_id, .{ .w = .grow(), .h = .px(150), .clip = true });
        ctx.attachCustomDraw(findNodeByWidget(&ctx, deco_id), drawDeco, null);
        ctx.closeBox();
        ctx.endFrame(&cnv);
    }
    try cnv.savePng(alloc, path);
}

fn renderGraphics(alloc: std.mem.Allocator, path: []const u8) !void {
    const W: i32 = 960;
    const H: i32 = 640;
    var ctx = cpui.Context.init(alloc);
    defer ctx.deinit();
    var cnv = try cpui.Canvas.init(alloc, W, H);
    defer alloc.free(cnv.px);
    cnv.clear(ctx.theme.bg);
    const s: f32 = 1.0;

    // Header with gradient and shadow
    cnv.dropShadow(cpui.Rect.init(30, 26, W - 60, 80), 14, 24, 6, cpui.render.withAlpha(0x000000, 0.5));
    cnv.fillLinearGradient(cpui.Rect.init(30, 26, W - 60, 80), 14, 0x2a2148, 0x161e30);
    cnv.strokeRoundRect(cpui.Rect.init(30, 26, W - 60, 80), 14, 1.5, cpui.render.withAlpha(0x8b5cf6, 0.7));
    _ = ctx.fonts.draw(&cnv, 56, 46, "CPUI 渲染能力展示", 22 * s, 0xf0f4ff, true);
    _ = ctx.fonts.draw(&cnv, 56, 76, "圆角 / 渐变 / 阴影 / 抗锯齿 / 混合 / 裁剪 / 字体", 12 * s, 0xb9c5dd, false);

    // Cards with overlapping alpha rounded rects
    cnv.fillRoundRect(cpui.Rect.init(30, 130, 430, 220), 16, 0x161e30);
    cnv.blendRoundRect(cpui.Rect.init(50, 150, 180, 90), 12, cpui.render.withAlpha(0x8b5cf6, 0.55));
    cnv.blendRoundRect(cpui.Rect.init(130, 185, 180, 90), 12, cpui.render.withAlpha(0x2dd4bf, 0.55));
    cnv.fillCircle(120, 310, 24, cpui.render.withAlpha(0xf59e0b, 0.9));
    cnv.fillCircle(175, 310, 24, cpui.render.withAlpha(0x38bdf8, 0.6));
    cnv.strokeLine(220, 300, 420, 300, 3, cpui.render.withAlpha(0xf472ac, 1.0));
    cnv.strokeLine(220, 315, 420, 315, 1.5, cpui.render.withAlpha(0x7d8ba6, 1.0));
    _ = ctx.fonts.draw(&cnv, 50, 326, "Alpha 混合 / 圆形 / 线条", 11 * s, 0x9aa9c6, false);

    // Clipped region
    cnv.fillRoundRect(cpui.Rect.init(490, 130, 440, 220), 16, 0x161e30);
    const old_clip = cnv.pushClip(cpui.Rect.init(510, 150, 400, 140));
    for (0..12) |i| {
        const x: f32 = 510 + @as(f32, @floatFromInt(i)) * 36;
        cnv.fillRoundRect(cpui.Rect.init(x, 155, 22, 130), 6, cpui.render.mixColor(0x38bdf8, 0xf59e0b, @as(f32, @floatFromInt(i)) / 11.0));
    }
    cnv.setClip(old_clip);
    _ = ctx.fonts.draw(&cnv, 510, 310, "嵌套裁剪栈 + 颜色插值", 11 * s, 0x9aa9c6, false);

    // Typography / palette strip
    cnv.fillRoundRect(cpui.Rect.init(30, 376, 900, 234), 16, 0x161e30);
    _ = ctx.fonts.draw(&cnv, 52, 398, "中文 / English / 1234567890", 24 * s, 0xf0f4ff, true);
    _ = ctx.fonts.drawMono(&cnv, 52, 440, "00:00.000  120 BPM  1/8", 20 * s, 0x35d6bb);
    _ = ctx.fonts.draw(&cnv, 52, 480, "等宽数字、粗体/常规字重、抗锯齿字形光栅化", 13 * s, 0x9aa9c6, false);
    const palette = [_]u32{ 0x8b5cf6, 0x2dd4bf, 0x38bdf8, 0xf59e0b, 0xf472ac, 0x45d48e, 0xd94362, 0x35d6bb };
    for (palette, 0..) |col, i| {
        cnv.fillRoundRect(cpui.Rect.init(52 + @as(f32, @floatFromInt(i)) * 104, 520, 92, 56), 10, col);
    }
    try cnv.savePng(alloc, path);
}

pub fn main() !void {
    const alloc = std.heap.page_allocator;
    try renderWidgets(alloc, "widgets.png");
    try renderGraphics(alloc, "graphics.png");
    std.debug.print("CPUI demo wrote widgets.png and graphics.png\n", .{});
}
