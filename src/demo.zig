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

const BACKDROP_ID = cpui.hashId(0xB00, "aurora");
const HOVER_BTN = cpui.hashId(7, "hover_primary");
const HOVER_ICON = cpui.hashId(7, "hover_icon");

/// Vivid backdrop so frosted glass blur is visibly demonstrated.
fn drawAurora(cnv: *cpui.Canvas, ctx: *cpui.Context, r: cpui.Rect, _: ?*anyopaque) void {
    const s = ctx.scale;
    const old = cnv.pushClip(r);
    defer cnv.setClip(old);
    cnv.clear(0x090d18);
    cnv.dropShadow(cpui.Rect.init(r.x - 110 * s, r.y - 60 * s, 320 * s, 240 * s), 120 * s, 150 * s, 0, cpui.render.withAlpha(0x7c3aed, 0.9));
    cnv.dropShadow(cpui.Rect.init(r.right() - 280 * s, r.y + 20 * s, 300 * s, 240 * s), 120 * s, 160 * s, 0, cpui.render.withAlpha(0x06b6d4, 0.8));
    cnv.dropShadow(cpui.Rect.init(r.x + 160 * s, r.bottom() - 250 * s, 380 * s, 220 * s), 120 * s, 160 * s, 0, cpui.render.withAlpha(0xf43f5e, 0.7));
    cnv.dropShadow(cpui.Rect.init(r.right() - 200 * s, r.bottom() - 200 * s, 280 * s, 200 * s), 110 * s, 150 * s, 0, cpui.render.withAlpha(0xf59e0b, 0.65));
    const cols = [_]u32{ 0x8b5cf6, 0x38bdf8, 0x2dd4bf, 0xf59e0b, 0xf472ac, 0x45d48e };
    for (cols, 0..) |col, i| {
        const x = r.x + (26 + @as(f32, @floatFromInt(i)) * 172) * s;
        cnv.blendRoundRect(cpui.Rect.init(x, r.y + 120 * s, 96 * s, r.h - 180 * s), 44 * s, cpui.render.withAlpha(col, 0.78));
    }
    for (0..7) |i| {
        const y = r.y + (36 + @as(f32, @floatFromInt(i)) * 92) * s;
        cnv.strokeLine(r.x, y, r.right(), y - 70 * s, 2 * s, cpui.render.withAlpha(0xffffff, 0.07));
    }
}

fn addAuroraBackdrop(ctx: *cpui.Context) void {
    _ = ctx.beginBox(.{ .dir = .column, .w = .grow(), .h = .grow(), .bg = ctx.theme.bg });
    const idx = ctx.customArea(BACKDROP_ID, .{ .w = .grow(), .h = .grow(), .clip = true });
    ctx.attachCustomDraw(findNodeByWidget(ctx, BACKDROP_ID), drawAurora, null);
    _ = idx;
    ctx.closeBox();
}

fn drawDeco(cnv: *cpui.Canvas, ctx: *cpui.Context, r: cpui.Rect, _: ?*anyopaque) void {
    const s = ctx.scale;
    const old = cnv.pushClip(r);
    defer cnv.setClip(old);
    cnv.blendRoundRect(r, 10 * s, cpui.render.withAlpha(0x0b1020, 0.45));
    const swatches = [_]u32{ 0x8b5cf6, 0x2dd4bf, 0x38bdf8, 0xf59e0b, 0xf472ac, 0x45d48e };
    const cw = (r.w - 48 * s) / @as(f32, @floatFromInt(swatches.len));
    for (swatches, 0..) |col, i| {
        const x = r.x + 24 * s + @as(f32, @floatFromInt(i)) * cw;
        cnv.fillRoundRect(cpui.Rect.init(x + 3 * s, r.y + 14 * s, cw - 6 * s, 28 * s), 6 * s, col);
        cnv.glossSheen(cpui.Rect.init(x + 3 * s, r.y + 14 * s, cw - 6 * s, 28 * s), 6 * s, 0.5);
    }
    _ = ctx.fonts.draw(cnv, r.x + 24 * s, r.y + 58 * s, "自定义绘制区域 · 圆角 / 描边 / 色板 / 中文文本", 12 * s, 0xdbe4f7, false);
    cnv.fillCircle(r.x + 34 * s, r.y + 100 * s, 9 * s, cpui.render.withAlpha(0x8b5cf6, 0.9));
    cnv.fillCircle(r.x + 56 * s, r.y + 100 * s, 9 * s, cpui.render.withAlpha(0x2dd4bf, 0.75));
    cnv.fillTriangle(.{ .x = r.x + 80 * s, .y = r.y + 91 * s }, .{ .x = r.x + 80 * s, .y = r.y + 109 * s }, .{ .x = r.x + 98 * s, .y = r.y + 100 * s }, 0xf59e0b);
    _ = ctx.fonts.draw(cnv, r.x + 120 * s, r.y + 92 * s, "圆 / 半透明叠加 / 三角形", 11 * s, 0xc4d0e8, false);
}

fn renderWidgets(alloc: std.mem.Allocator, path: []const u8) !void {
    const HD: f32 = 2.0; // 2x supersampled output (2160x1200)
    const W: i32 = 1080 * @as(i32, @intFromFloat(HD));
    const H: i32 = 600 * @as(i32, @intFromFloat(HD));
    var ctx = cpui.Context.init(alloc);
    ctx.scale = HD;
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

    var hx: f32 = 0;
    var hy: f32 = 0;
    var hover_ready = false;
    for (0..12) |_| {
        ctx.time_ms +%= 16;
        if (hover_ready) ctx.pushEvent(.{ .kind = .mouse_move, .x = hx, .y = hy });
        ctx.beginFrame(@floatFromInt(W), @floatFromInt(H));
        addAuroraBackdrop(&ctx);

        ctx.beginOverlay();
        _ = ctx.beginBox(.{ .dir = .column, .w = .grow(), .h = .grow(), .pad = .all(20), .gap = 14 });

        // Floating frosted-glass header
        _ = cpui.glassBox(&ctx, .{
            .dir = .row, .w = .grow(), .h = .px(60), .pad = .xy(20, 0),
            .align_items = .center, .gap = 16, .radius = 16, .glass_blur = 14,
            .glass_highlight = 1.0, .float = true, .elevation = 14, .hover_lift = 2,
        });
        cpui.label(&ctx, "CPUI 组件展示 · 磨砂玻璃 / 悬浮态", 20, 0xf4f6ff, true);
        cpui.label(&ctx, "纯 Zig 即时模式 CPU 软件渲染 UI 库（Windows / 零 C 依赖）", 12, 0xc8d4ee, false);
        ctx.closeBox();

        // Main frosted-glass floating panel
        _ = cpui.glassBox(&ctx, .{
            .dir = .column, .w = .grow(), .h = .grow(), .pad = .all(18), .gap = 11,
            .radius = 18, .glass_blur = 20, .glass_highlight = 0.95,
            .float = true, .elevation = 18, .hover_lift = 3, .glow = 0x9d75ff,
        });
        _ = ctx.beginBox(.{ .dir = .row, .w = .grow(), .h = .px(36), .gap = 10, .align_items = .center });
        cpui.label(&ctx, "按钮", 12, 0xbcc8e4, false);
        _ = cpui.button(&ctx, "普通", .normal);
        _ = cpui.buttonOpts(&ctx, HOVER_BTN, "主按钮 · 悬浮", .accent, true);
        _ = cpui.button(&ctx, "危险", .danger);
        _ = cpui.button(&ctx, "幽灵", .ghost);
        ctx.closeBox();

        _ = ctx.beginBox(.{ .dir = .row, .w = .grow(), .h = .px(48), .gap = 8, .align_items = .center });
        cpui.label(&ctx, "图标", 12, 0xbcc8e4, false);
        _ = cpui.iconButton(&ctx, null, .play, .accent, 44);
        _ = cpui.iconButton(&ctx, HOVER_ICON, .pause, .normal, 44);
        _ = cpui.iconButton(&ctx, null, .stop, .normal, 44);
        _ = cpui.iconButton(&ctx, null, .rewind, .normal, 44);
        _ = cpui.iconButton(&ctx, null, .loop, .accent, 44);
        ctx.closeBox();

        cpui.separator(&ctx, false);
        _ = ctx.beginBox(.{ .dir = .row, .w = .grow(), .h = .px(34), .gap = 26, .align_items = .center });
        cpui.label(&ctx, "开关/复选", 12, 0xbcc8e4, false);
        _ = cpui.toggle(&ctx, null, "循环播放", &loop_on);
        _ = cpui.toggle(&ctx, null, "自动跟随", &follow);
        _ = cpui.checkbox(&ctx, null, "启用音频", &audio_on);
        _ = cpui.checkbox(&ctx, null, "显示网格", &grid_on);
        ctx.closeBox();

        cpui.separator(&ctx, false);
        _ = ctx.beginBox(.{ .dir = .row, .w = .grow(), .h = .px(40), .gap = 24, .align_items = .center });
        cpui.label(&ctx, "滑块/进度", 12, 0xbcc8e4, false);
        _ = cpui.sliderEx(&ctx, cpui.hashId(1, "vol"), "音量", &volume, 0, 100, 1, 200, true);
        _ = cpui.sliderEx(&ctx, cpui.hashId(1, "vel"), "力度", &velocity, 1, 127, 1, 200, true);
        _ = cpui.progressBar(&ctx, 68, 100, 120);
        ctx.closeBox();

        cpui.separator(&ctx, false);
        _ = ctx.beginBox(.{ .dir = .row, .w = .grow(), .h = .px(34), .gap = 20, .align_items = .center });
        cpui.label(&ctx, "文本输入", 12, 0xbcc8e4, false);
        _ = cpui.textField(&ctx, null, &name_buf, "输入名称", 260);
        cpui.monoLabel(&ctx, "00:12.345", 18, 0x35d6bb);
        ctx.closeBox();

        cpui.separator(&ctx, false);
        const deco_id = cpui.hashId(2, "deco_box");
        _ = ctx.customArea(deco_id, .{ .w = .grow(), .h = .px(150), .clip = true });
        ctx.attachCustomDraw(findNodeByWidget(&ctx, deco_id), drawDeco, null);
        ctx.closeBox();

        ctx.closeBox(); // main panel
        ctx.closeBox(); // overlay padding
        ctx.endOverlay();
        ctx.endFrame(&cnv);

        if (!hover_ready) {
            for (ctx.nodes.items) |n| {
                if (n.widget_id == HOVER_BTN) {
                    hx = n.rect.centerX();
                    hy = n.rect.centerY();
                    hover_ready = true;
                }
            }
        }
    }
    try cnv.savePng(alloc, path);
}

fn renderGraphics(alloc: std.mem.Allocator, path: []const u8) !void {
    const HD: f32 = 2.0; // 2x supersampled output (1920x1280)
    const W: i32 = 960 * @as(i32, @intFromFloat(HD));
    const H: i32 = 640 * @as(i32, @intFromFloat(HD));
    var ctx = cpui.Context.init(alloc);
    ctx.scale = HD;
    defer ctx.deinit();
    var cnv = try cpui.Canvas.init(alloc, W, H);
    defer alloc.free(cnv.px);

    const HOVER_CARD = cpui.hashId(9, "hover_card");
    _ = HOVER_CARD;
    for (0..10) |_| {
        ctx.time_ms +%= 16;
        ctx.pushEvent(.{ .kind = .mouse_move, .x = @as(f32, @floatFromInt(W)) * 0.5, .y = @as(f32, @floatFromInt(H)) * 0.375 });
        ctx.beginFrame(@floatFromInt(W), @floatFromInt(H));
        addAuroraBackdrop(&ctx);

        ctx.beginOverlay();
        _ = ctx.beginBox(.{ .dir = .column, .w = .grow(), .h = .grow(), .pad = .all(28), .gap = 18 });

        // Frosted header bar
        _ = cpui.glassBox(&ctx, .{
            .dir = .column, .w = .grow(), .h = .px(82), .pad = .xy(24, 0),
            .align_items = .center, .gap = 4, .radius = 16, .glass_blur = 12,
            .glass_highlight = 1.0, .float = true, .elevation = 16,
        });
        cpui.label(&ctx, "CPUI 渲染能力 · 磨砂 / 玻璃 / 悬浮", 22, 0xf4f6ff, true);
        cpui.label(&ctx, "模糊背景 · 半透明着色 · 高光内描边 · 多层柔和阴影 · 平滑悬浮反馈", 12, 0xc8d4ee, false);
        ctx.closeBox();

        // Three glass cards with different blur strengths
        _ = ctx.beginBox(.{ .dir = .row, .w = .grow(), .h = .px(220), .gap = 16 });
        _ = cpui.glassBox(&ctx, .{
            .dir = .column, .w = .grow(), .h = .grow(), .pad = .all(16), .gap = 8,
            .radius = 16, .glass_blur = 6, .float = true, .elevation = 10, .hover_lift = 3,
            .glass_tint = cpui.render.rgba(0x18, 0x20, 0x36, 0x80),
        });
        cpui.label(&ctx, "轻磨砂 · blur 6", 14, 0xffffff, true);
        cpui.label(&ctx, "保留更多背景细节", 11, 0xd6e0f5, false);
        _ = cpui.progressBar(&ctx, 38, 100, 120);
        ctx.closeBox();
        _ = cpui.glassBox(&ctx, .{
            .dir = .column, .w = .grow(), .h = .grow(), .pad = .all(16), .gap = 8,
            .radius = 16, .glass_blur = 16, .float = true, .elevation = 16, .hover_lift = 3,
            .glass_tint = cpui.render.rgba(0x1a, 0x24, 0x3d, 0x9c),
            .glow = 0x38bdf8,
        });
        cpui.label(&ctx, "标准玻璃 · blur 16", 14, 0xffffff, true);
        cpui.label(&ctx, "模糊 / 着色 / 光泽 / 内描边", 11, 0xd6e0f5, false);
        _ = cpui.button(&ctx, "悬浮高亮", .accent);
        ctx.closeBox();
        _ = cpui.glassBox(&ctx, .{
            .dir = .column, .w = .grow(), .h = .grow(), .pad = .all(16), .gap = 8,
            .radius = 16, .glass_blur = 30, .float = true, .elevation = 22, .hover_lift = 4,
            .glass_tint = cpui.render.rgba(0x24, 0x1a, 0x42, 0xa8),
        });
        cpui.label(&ctx, "深磨砂 · blur 30", 14, 0xffffff, true);
        cpui.label(&ctx, "柔和散景与高悬浮高度", 11, 0xd6e0f5, false);
        _ = cpui.progressBar(&ctx, 82, 100, 120);
        ctx.closeBox();
        ctx.closeBox(); // card row

        // Wide floating glass card with interactive controls
        _ = cpui.glassBox(&ctx, .{
            .dir = .column, .w = .grow(), .h = .grow(), .pad = .all(18), .gap = 12,
            .radius = 18, .glass_blur = 22, .glass_highlight = 1.0,
            .float = true, .elevation = 20, .hover_lift = 4, .glow = 0x9d75ff,
        });
        _ = ctx.beginBox(.{ .dir = .row, .w = .grow(), .h = .px(36), .gap = 12, .align_items = .center });
        cpui.label(&ctx, "悬浮控件", 13, 0xe8eeff, true);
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
        cpui.monoLabel(&ctx, "00:00.000  120 BPM  1/8", 18, 0x35d6bb);
        ctx.closeBox();
        cpui.separator(&ctx, false);
        _ = ctx.beginBox(.{ .dir = .row, .w = .grow(), .h = .px(40), .gap = 20, .align_items = .center });
        cpui.label(&ctx, "中文 / English / 1234567890", 18, 0xf4f6ff, true);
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
    try renderWidgets(alloc, "widgets.png");
    try renderGraphics(alloc, "graphics.png");
    std.debug.print("CPUI demo wrote widgets.png and graphics.png\n", .{});
}
