# CPUI

纯 Zig 实现的即时模式 CPU 软件渲染 UI 库（Windows），零 C 依赖、零第三方库。
原为 DAW 项目 [DAW](https://github.com/furina707/DAW) 的界面层，现独立为可复用库。

## 效果预览
![widgets](widgets.png)
![graphics](graphics.png)

运行 `zig build demo` 可重新生成这两张预览图。

## 特性
- 软件光栅化：抗锯齿圆角矩形、渐变、阴影、圆形、线条、文本（含中文/数字字体）、PNG 导出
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
