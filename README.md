# CPUI

纯 Zig 实现的即时模式 CPU 软件渲染 UI 库（Windows），零 C 依赖、零第三方库。
原为 DAW 项目 [DAW](https://github.com/furina707/DAW) 的界面层，现独立为可复用库。

## 效果预览
![widgets](assets/widgets.png)
![graphics](assets/graphics.png)

## 特性
- 软件光栅化：抗锯齿圆角矩形、渐变、多层悬浮阴影、高斯近似磨砂模糊、玻璃高光、圆形、线条、文本（含中文/数字字体）、PNG 导出
- 磨砂玻璃与悬浮：可配置模糊半径/着色/内描边/光泽的玻璃面板，悬停平滑上浮与辉光反馈
- 高清渲染：原生 HiDPI 感知、2× 超采样抗锯齿（`runHd` / `Canvas.downsample`）、有序抖动消除渐变色带
- Flex 布局（行/列、grow/fit/px、padding/gap/align）、嵌套裁剪栈
- 完整输入路由：鼠标、滚轮、右键、键盘、焦点、剪贴板（Win32 系统剪贴板）
- 控件：按钮、开关、复选框、滑块、文本输入框、自定义绘制区域
- 原生 Win32 窗口宿主，按显示器刷新率 vsync 绘制（EnumDisplaySettingsW + DwmFlush）
- DPI 感知（PER_MONITOR_AWARE_V2）

## 快速开始

```zig
const std = @import("std");
const cpui = @import("cpui");

fn buildHook(ctx: *cpui.Context) void {
    _ = ctx.beginBox(.{ .dir = .column, .w = .grow(), .h = .grow(), .pad = .all(12) });
    if (cpui.button(ctx, "点击我", .accent).clicked) {}
    ctx.closeBox();
}
fn paintHook(_: *cpui.Context, _: *cpui.Canvas) void {}

pub fn main() !void {
    try cpui.win32.runWithPaint(std.heap.page_allocator, "CPUI Demo", 800, 600, 1.0, buildHook, paintHook);
}
```

每一帧的流程：宿主先调用 `beginFrame` 派发上一帧收集的输入事件并清空场景，再调用 `buildHook` 用 `beginBox` / `closeBox` 和控件函数声明这一帧的界面，最后 `endFrame(canvas)` 完成布局、状态更新和光栅化。`paintHook` 在 `endFrame` 之后拿到 `Canvas`，可以直接用底层绘制 API 追加内容。

`cpui.win32` 的窗口宿主入口：

| 入口 | 说明 |
| --- | --- |
| `run(alloc, title, w, h, scale, hook)` | 最简窗口 |
| `runWithPaint(alloc, title, w, h, scale, hook, paintHook)` | 额外提供 `Canvas` 回调 |
| `runHd(alloc, title, w, h, scale, supersample, hook)` | 带超采样倍率 |
| `runWithPaintHd(alloc, title, w, h, scale, supersample, hook, paintHook)` | 超采样 + `Canvas` 回调 |

## 在其他 Zig 项目中使用

在 `build.zig.zon` 中声明依赖：
```zig
.dependencies = .{
    .cpui = .{
        .url = "https://github.com/furina707/CPUI/archive/refs/heads/main.tar.gz",
    },
},
```
在 `build.zig` 中导入模块：
```zig
const cpui_dep = b.dependency("cpui", .{
    .target = target,
    .optimize = optimize,
});
const exe_mod = b.createModule(.{
    .root_source_file = b.path("src/main.zig"),
    .target = target,
    .optimize = optimize,
    .imports = &.{.{ .name = "cpui", .module = cpui_dep.module("cpui") }},
});
```
代码中 `@import("cpui")` 即可使用 `Context`、`Canvas`、`widgets`、`win32.runWithPaint` 等。

## 布局

`ctx.beginBox(style)` 开始一个 Flex 容器，`ctx.closeBox()` 结束；`ctx.beginOverlay()` / `ctx.endOverlay()` 在内容之上叠加一层独立布局（用于玻璃面板等浮层）。

```zig
_ = ctx.beginBox(.{
    .dir = .row, .w = .grow(), .h = .px(44),
    .pad = .xy(12, 8), .gap = 8, .align_items = .center,
});
cpui.label(ctx, "标题", 15, 0x1b2233, true);
_ = cpui.button(ctx, "确定", .accent);
ctx.closeBox();
```

- `dir`：`.row` / `.column`
- `w` / `h`：`.grow()` 填满剩余空间、`.fit()` 包裹内容、`.px(n)` 固定逻辑像素
- `pad`：`.all(n)` / `.xy(x, y)` 或逐边 `top/right/bottom/left`；`gap`、`align_items`（`.start` / `.center` / `.end` / `.stretch`）
- 外观：`bg`、`border`、`border_width`、`radius`、`clip`、`shadow`
- 玻璃/悬浮：`glass`、`glass_liquid`、`glass_blur`、`glass_tint`、`glass_border`、`glass_highlight`、`gloss`、`float`、`elevation`、`hover_lift`、`glow`

## 控件

所有控件都是即时模式函数，每帧调用一次即可；返回值 `WidgetResult` 包含 `clicked` / `changed` / `focused` / `hovered` / `id`。`id` 传 `null` 时按调用顺序自动分配稳定标识。

| 控件 | 调用 |
| --- | --- |
| 文本 | `cpui.label(ctx, text, size, col, bold)`、`cpui.monoLabel(ctx, text, size, col)` |
| 按钮 | `cpui.button(ctx, text, kind)`、`cpui.buttonOpts(ctx, id, text, kind, enabled)` |
| 图标按钮 | `cpui.iconButton(ctx, id, icon, kind, size)`，图标 `.play` `.pause` `.stop` `.rewind` `.loop` |
| 开关 | `cpui.toggle(ctx, id, text, *bool)` |
| 复选框 | `cpui.checkbox(ctx, id, text, *bool)` |
| 滑块 | `cpui.slider(ctx, id, text, *f32, min, max, step)`、`cpui.sliderEx(ctx, id, text, *f32, min, max, step, width, show_value)` |
| 进度条 | `cpui.progressBar(ctx, value, max, width)` |
| 文本输入 | `cpui.textField(ctx, id, *TextBuffer, placeholder, width)` |
| 分隔线 | `cpui.separator(ctx, vertical)` |

按钮风格：`.normal` / `.accent` / `.danger` / `.ghost`。控件状态通过 `ctx.stateOf(id)` 读取，`State.hover_t` 是平滑后的悬浮进度（0–1），驱动上浮、辉光与顶部高光。

### 自定义绘制

`ctx.customArea(id, style)` 声明一块自定义绘制区域，`ctx.attachCustomDraw(node, drawFn, user)` 绑定回调（`node` 是 `ctx.nodes` 中该区域的节点索引，按 `widget_id` 查找）。回调收到 `Canvas`、`Context`、节点矩形和用户指针：

```zig
fn drawDeco(cnv: *cpui.Canvas, ctx: *cpui.Context, r: cpui.Rect, _: ?*anyopaque) void {
    const old = cnv.pushClip(r);
    defer cnv.setClip(old);
    cnv.fillRoundRect(r, 10 * ctx.scale, 0x0a84ff);
}
```

`Canvas` 提供 `fillRect`、`fillRoundRect`、`blendRoundRect`、`strokeRoundRect`、`fillTriangle`、`fillCircle`、`strokeLine`、`fillLinearGradient`、`blendLinearGradient`、`glossSheen`、`dropShadow`、`elevatedShadow`、`blurBackdrop`、`frostedGlass`、`liquidGlass`、`blendAlphaBitmap` 等底层绘制函数。

## 磨砂 / 玻璃 / 悬浮

```zig
// 磨砂玻璃悬浮卡片：模糊背景 + 半透明着色 + 高光内描边 + 多层柔和阴影
_ = cpui.glassBox(ctx, .{
    .w = .grow(), .h = .px(160), .pad = .all(18),
    .radius = 16, .glass_blur = 16, .glass_highlight = 0.95,
    .float = true, .elevation = 18, .hover_lift = 3, .glow = 0x9d75ff,
});
cpui.label(ctx, "玻璃面板", 15, 0xffffff, true);
ctx.closeBox();
```

`cpui.glassBox` 打开一个磨砂玻璃容器（等价于 `BoxStyle.glass = true`），`cpui.floatBox` 打开一个悬浮容器（`float` + 默认 `elevation`/`hover_lift`）。也可以直接在 `BoxStyle` 中设置 `glass / glass_blur / glass_tint / glass_border / gloss / float / elevation / hover_lift / glow`，或在 `Canvas` 层调用 `blurBackdrop`、`frostedGlass`、`liquidGlass`、`blendLinearGradient`、`glossSheen`、`elevatedShadow`。

`Theme` 提供全套设计令牌（表面、边框、文本、玻璃着色、阴影、强调色、圆角、字号、控件尺寸），通过 `ctx.setTheme(...)` 整体替换；单个表面可用 `glass_tint` / `bg` 覆盖。

## 制作字体

不需要外部字体文件也能造字：`FontBuilder` 用代码定义字形轮廓，生成的 TTF 数据既可直接安装到 `Context` 渲染，也能写成标准 `.ttf` 文件供其他程序使用。

```zig
const fb = cpui.FontBuilder.init(alloc);
defer fb.deinit();

// 字形轮廓以字体单位表示（y 轴向上，基线为 0）。
// 连续 on_curve 点连成直线；on_curve = false 为二次贝塞尔控制点。
const outline = [_]cpui.font_builder.Point{
    .{ .x = 50, .y = 0 },
    .{ .x = 500, .y = 0 },
    .{ .x = 275, .y = 700 },
};
const contours = [_][]const cpui.font_builder.Point{&outline};
try fb.addGlyph('A', 600, &contours);
try fb.addBoxGlyph('B', 600, 50, 0, 500, 700); // 矩形快捷方法

// 直接装进 UI（primary / cjk / bold / mono 四个字面均可替换）
const bytes = try fb.fontBytes();
try ctx.fonts.setFontBytes(alloc, .primary, bytes);

// 或导出标准 TrueType 文件
try fb.writeTtf("myfont.ttf");
```

`units_per_em`、`ascent`、`descent`、`line_gap` 可在构建前直接改 `FontBuilder` 的字段调整度量；`toFont()` 返回一个可直接 `rasterize` 的 `TrueTypeFont`。导出的是标准 TrueType（cmap format 4 + glyf/loca/hmtx/head/hhea/maxp/name/post），可被 FreeType 等外部光栅器加载。

库还内置了 `cpui.buildSfBold(alloc)`：以笔画骨架 + 圆头胶囊轮廓生成一套完整 ASCII（95 个可打印字符）的 SF Pro Rounded Bold 风格粗体，可 `writeTtf` 导出或经 `setFontBytes` 直接装入 UI；现成的导出文件见 `assets/CPUI-SF-Bold.ttf`。

## 高清化 / 超采样

- 窗口宿主已启用 `PER_MONITOR_AWARE_V2`，默认按真实 DPI 物理像素渲染；调用 `cpui.win32.runHd(..., 2, hook)` 可开启 2× 超采样（SSAA），离屏渲染后经盒式滤波降采样到物理像素，文字与圆角边缘更锐利。
- 离线导出时可将 `ctx.scale = 2` 并以 2× 画布尺寸渲染，再调用 `canvas.downsample(alloc, 2)` 得到超采样抗锯齿的 1× PNG，或直接保存 2× 高清图。
- 半透明混合与光泽渐变使用 4×4 Bayer 有序抖动，避免大面积平滑渐变出现 8-bit 色带。

## 输入与事件

`ctx.pushEvent(...)` 注入事件，在下一帧 `beginFrame` 时派发：

```zig
ctx.pushEvent(.{ .kind = .mouse_move, .x = 120, .y = 80 });
ctx.pushEvent(.{ .kind = .mouse_down, .x = 120, .y = 80 });
ctx.pushEvent(.{ .kind = .mouse_up, .x = 120, .y = 80 });
ctx.pushEvent(.{ .kind = .char, .char = 'a' });
```

事件类型：`mouse_move` / `mouse_down` / `mouse_up` / `wheel` / `hwheel` / `key_down` / `key_up` / `char` / `right_down` / `right_up` / `middle_down` / `middle_up`。焦点、Tab 遍历、文本选择/复制/粘贴和滑块拖拽都由 `Context` 内部路由；系统剪贴板通过 `clipboard_get` / `clipboard_set` 回调接入（Win32 宿主已提供）。

## 性能

- 每帧只重绘发生变化的节点（脏矩形追踪，基于节点签名），没有变化的帧不产生任何光栅化工作。
- 全帧渲染时磨砂玻璃表面按几何+材质+背景代次缓存，命中后直接回放像素。
- 玻璃的局部重绘会把脏区扩展到模糊采样支撑区，保证模糊读到的都是本帧背景。

## 构建与测试

```bash
zig build
zig build test
```
默认 ReleaseFast；调试构建用 `zig build -Drelease=false`。

## 宿主只接受 GUI 子系统（拒绝「黑框」启动）

`runWithPaint*` 入口第一步是 `win32.forbidConsoleHost()`：读取**自身 PE 可选头的
Subsystem 字段**，若为控制台子系统（`IMAGE_SUBSYSTEM_WINDOWS_CUI = 3`）就直接返回
`error.ConsoleSubsystemNotAllowed`，不创建任何窗口——因为控制台子系统构建会让 Windows
在界面前面弹出那个黑色控制台窗口。宿主程序必须这样构建：

```zig
const exe = b.addExecutable(.{ .name = "myapp", .root_module = app_mod });
exe.subsystem = .windows; // 关键：GUI 子系统，不再有黑框
```

运行时可用 `win32.subsystem()` 查询当前二进制的子系统值，`win32.isConsoleSubsystem()`
返回布尔判断。（不用 `GetConsoleWindow()`：进程未挂控制台时它对控制台程序也返回 NULL。）