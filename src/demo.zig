//! Offline component/rendering showcase: generates preview PNGs with real CPUI widgets.
const std = @import("std");
const cpui = @import("cpui.zig");
const image_mod = @import("image.zig");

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
    const idx = ctx.customArea(BACKDROP_ID, .{ .w = .grow(), .h = .grow(), .clip = true });
    ctx.attachCustomDraw(findNodeByWidget(ctx, BACKDROP_ID), drawBackdrop, @constCast(bd));
    _ = idx;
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

fn renderWidgets(alloc: std.mem.Allocator, path: []const u8, bd: *const Backdrop) !void {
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
        addImageBackdrop(&ctx, bd);

        ctx.beginOverlay();
        _ = ctx.beginBox(.{ .dir = .column, .w = .grow(), .h = .grow(), .pad = .{
            .top = 20, .bottom = 20, .left = 20, .right = 300,
        }, .gap = 14 });

        // Floating frosted-glass header
        _ = cpui.glassBox(&ctx, .{
            .dir = .row, .w = .grow(), .h = .px(60), .pad = .xy(20, 0),
            .align_items = .center, .gap = 16, .radius = 22, .glass_blur = 34,
            .glass_highlight = 1.0, .float = true, .elevation = 14, .hover_lift = 2,
        });
        cpui.label(&ctx, "CPUI 组件展示 · 磨砂玻璃 / 悬浮态", 20, 0x1b2233, true);
        cpui.label(&ctx, "纯 Zig 即时模式 CPU 软件渲染 UI 库（Windows / 零 C 依赖）", 12, 0x3d475c, false);
        ctx.closeBox();

        // Main frosted-glass floating panel
        _ = cpui.glassBox(&ctx, .{
            .dir = .column, .w = .grow(), .h = .grow(), .pad = .all(18), .gap = 11,
            .radius = 26, .glass_blur = 46, .glass_highlight = 1.0,
            .float = true, .elevation = 18, .hover_lift = 3, .glow = 0x9d75ff,
        });
        _ = ctx.beginBox(.{ .dir = .row, .w = .grow(), .h = .px(36), .gap = 10, .align_items = .center });
        cpui.label(&ctx, "按钮", 12, 0x6d778b, false);
        _ = cpui.button(&ctx, "普通", .normal);
        _ = cpui.buttonOpts(&ctx, HOVER_BTN, "主按钮 · 悬浮", .accent, true);
        _ = cpui.button(&ctx, "危险", .danger);
        _ = cpui.button(&ctx, "幽灵", .ghost);
        ctx.closeBox();

        _ = ctx.beginBox(.{ .dir = .row, .w = .grow(), .h = .px(48), .gap = 8, .align_items = .center });
        cpui.label(&ctx, "图标", 12, 0x6d778b, false);
        _ = cpui.iconButton(&ctx, null, .play, .accent, 44);
        _ = cpui.iconButton(&ctx, HOVER_ICON, .pause, .normal, 44);
        _ = cpui.iconButton(&ctx, null, .stop, .normal, 44);
        _ = cpui.iconButton(&ctx, null, .rewind, .normal, 44);
        _ = cpui.iconButton(&ctx, null, .loop, .accent, 44);
        ctx.closeBox();

        cpui.separator(&ctx, false);
        _ = ctx.beginBox(.{ .dir = .row, .w = .grow(), .h = .px(34), .gap = 26, .align_items = .center });
        cpui.label(&ctx, "开关/复选", 12, 0x6d778b, false);
        _ = cpui.toggle(&ctx, null, "循环播放", &loop_on);
        _ = cpui.toggle(&ctx, null, "自动跟随", &follow);
        _ = cpui.checkbox(&ctx, null, "启用音频", &audio_on);
        _ = cpui.checkbox(&ctx, null, "显示网格", &grid_on);
        ctx.closeBox();

        cpui.separator(&ctx, false);
        _ = ctx.beginBox(.{ .dir = .row, .w = .grow(), .h = .px(40), .gap = 24, .align_items = .center });
        cpui.label(&ctx, "滑块/进度", 12, 0x6d778b, false);
        _ = cpui.sliderEx(&ctx, cpui.hashId(1, "vol"), "音量", &volume, 0, 100, 1, 200, true);
        _ = cpui.sliderEx(&ctx, cpui.hashId(1, "vel"), "力度", &velocity, 1, 127, 1, 200, true);
        _ = cpui.progressBar(&ctx, 68, 100, 120);
        ctx.closeBox();

        cpui.separator(&ctx, false);
        _ = ctx.beginBox(.{ .dir = .row, .w = .grow(), .h = .px(34), .gap = 20, .align_items = .center });
        cpui.label(&ctx, "文本输入", 12, 0x6d778b, false);
        _ = cpui.textField(&ctx, null, &name_buf, "输入名称", 260);
        cpui.monoLabel(&ctx, "00:12.345", 18, 0x0f766e);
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

fn renderGraphics(alloc: std.mem.Allocator, path: []const u8, bd: *const Backdrop) !void {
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

    try renderWidgets(alloc, "widgets.png", &widgets_bd);
    try renderGraphics(alloc, "graphics.png", &graphics_bd);
    std.debug.print("CPUI demo wrote widgets.png and graphics.png\n", .{});
}
