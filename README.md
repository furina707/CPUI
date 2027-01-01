# CPUI

纯 Zig 实现的即时模式 CPU 软件渲染 UI 库（Windows），零 C 依赖、零第三方库。
原为 DAW 项目 [DAW](https://github.com/furina707/DAW) 的界面层，现独立为可复用库。

## 效果预览
![widgets](widgets.png)

`widgets.png` 是一段自动循环的 APNG 动态演示（2160×1200，20 fps，约 12 秒）：由脚本向真实的 CPUI 输入系统注入鼠标悬浮 / 点击 / 滑块拖拽 / 键盘输入事件，实时驱动控件交互后逐帧导出。

![graphics](graphics.png)

运行 `zig build demo` 可重新生成这两张 2× 高清预览图（widgets.png 为动态 APNG，graphics.png 为 1920×1280 静态图）。

## 特性
- 软件光栅化：抗锯齿圆角矩形、渐变、多层悬浮阴影、高斯近似磨砂模糊、玻璃高光、圆形、线条、文本（含中文/数字字体）、PNG 导出
- 磨砂玻璃与悬浮：可配置模糊半径/着色/内描边/光泽的玻璃面板，悬停平滑上浮与辉光反馈
- 高清渲染：原生 HiDPI 感知、2× 超采样抗锯齿（`runHd` / `Canvas.downsample`）、有序抖动消除渐变色带
- Flex 布局（行/列、grow/fit/px、padding/gap/align）、嵌套裁剪栈
- 完整输入路由：鼠标、滚轮、右键、键盘、焦点、剪贴板（Win32 系统剪贴板）
- 控件：按钮、开关、复选框、滑块、文本输入框、自定义绘制区域
- 原生 Win32 窗口宿主，按显示器刷新率 vsync 绘制（EnumDisplaySettingsW + DwmFlush）
- DPI 感知（PER_MONITOR_AWARE_V2）

## 构建与测试
```bash
zig build
zig build test
```
默认 ReleaseFast；调试构建用 `zig build -Drelease=false`。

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

### 磨砂 / 玻璃 / 悬浮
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
也可直接在 `BoxStyle` 中设置 `glass / glass_blur / glass_tint / glass_border / gloss / float / elevation / hover_lift / glow`，
或在 `Canvas` 层调用 `blurBackdrop`、`frostedGlass`、`blendLinearGradient`、`glossSheen`、`elevatedShadow`。
所有控件（按钮、图标按钮、开关、复选框、滑块、输入框）均带平滑悬浮进度 `State.hover_t`，驱动上浮、辉光与顶部高光。

### 高清化 / 超采样
- 窗口宿主已启用 `PER_MONITOR_AWARE_V2`，默认按真实 DPI 物理像素渲染；调用 `cpui.win32.runHd(..., 2, hook)` 可开启 2× 超采样（SSAA），离屏渲染后经盒式滤波降采样到物理像素，文字与圆角边缘更锐利。
- 离线导出时可将 `ctx.scale = 2` 并以 2× 画布尺寸渲染，再调用 `canvas.downsample(alloc, 2)` 得到超采样抗锯齿的 1× PNG，或直接保存 2× 高清图。
- 半透明混合与光泽渐变使用 4×4 Bayer 有序抖动，避免大面积平滑渐变出现 8-bit 色带。

最小示例：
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

### 宿主只接受 GUI 子系统（拒绝「黑框」启动）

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
