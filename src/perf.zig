//! Opt-in frame instrumentation for CPUI.
//!
//! Every function in here is a no-op unless the build sets `-Dprofile=true`
//! (default: off), because the guards are `comptime`-evaluated — the release
//! build drops the timers, the counters and the log writer entirely.
//!
//! Phases measured per frame:
//!   build   — the app's `build` hook (widget tree + event handling)
//!   layout  — measure + flex layout in `Context.endFrame`
//!   paint   — command replay: blur, glass, text, shapes
//!   present — downsample + StretchDIBits blit + vsync wait
//!
//! Counters: nodes, paint cmds, glass blur area (megapixels), rasterized glyphs.
//! `perf.log` gets one CSV row every 60 frames for offline analysis.
const std = @import("std");
const build_options = @import("build_options");

pub const enabled: bool = build_options.profile;

pub const Phase = enum { build, layout, paint, present };

/// Nested work categories inside the paint phase. They are timed with explicit
/// begin/end pairs so a hotspot can be attributed without a sampler.
pub const Sub = enum(usize) { blur, composite, text, shapes };

const HIST = 256;

pub const Stats = struct {
    frames: u64 = 0,
    fps: f64 = 0,

    /// Milliseconds of the last frame and of each phase.
    total_ms: f64 = 0,
    build_ms: f64 = 0,
    layout_ms: f64 = 0,
    paint_ms: f64 = 0,
    present_ms: f64 = 0,

    /// Rolling window statistics over the last HIST frames.
    avg_ms: f64 = 0,
    p50_ms: f64 = 0,
    p95_ms: f64 = 0,
    min_ms: f64 = 0,
    max_ms: f64 = 0,
    avg_build_ms: f64 = 0,
    avg_layout_ms: f64 = 0,
    avg_paint_ms: f64 = 0,
    avg_present_ms: f64 = 0,

    /// Per-frame work counters.
    nodes: u32 = 0,
    cmds: u32 = 0,
    glyphs: u32 = 0,
    blur_mpx: f64 = 0,
    /// 1 when the frame repainted everything (first frame, resize, page switch).
    full: bool = false,
    /// Canvas area actually repainted this frame, in megapixels.
    damage_mpx: f64 = 0,
    glass_mpx: f64 = 0,
    glass_surfaces: u32 = 0,

    /// Rolling per-frame totals of the nested categories inside `paint`.
    blur_ms: f64 = 0,
    composite_ms: f64 = 0,
    text_ms: f64 = 0,
    shapes_ms: f64 = 0,
};

var t_frame: i64 = 0;
var t_phase: i64 = 0;
var frames: u64 = 0;

var cur: Stats = .{};
/// Snapshot of the last completed frame, read by the on-screen HUD.
var last: Stats = .{};
var hist: [HIST]f64 = undefined;
var hist_i: usize = 0;
var hist_n: usize = 0;
var ema: [4]f64 = .{ 0, 0, 0, 0 };
var sub_ns: [4]f64 = .{ 0, 0, 0, 0 };
var ema_fps: f64 = 0;
var t_prev_begin: i64 = 0;

var log_handle: ?*anyopaque = null;
var log_failed: bool = false;

extern "kernel32" fn CreateFileW(name: [*:0]const u16, access: u32, share: u32, sa: ?*anyopaque, disp: u32, flags: u32, tmpl: ?*anyopaque) ?*anyopaque;
extern "kernel32" fn WriteFile(h: ?*anyopaque, buf: [*]const u8, n: u32, written: *u32, ov: ?*anyopaque) i32;
extern "kernel32" fn SetFilePointer(h: ?*anyopaque, lo: i32, hi: ?*i32, method: u32) u32;
extern "kernel32" fn QueryPerformanceCounter(cnt: *i64) i32;
extern "kernel32" fn QueryPerformanceFrequency(freq: *i64) i32;

var qpc_freq: f64 = 0;

inline fn now() i64 {
    var c: i64 = 0;
    _ = QueryPerformanceCounter(&c);
    return c;
}

fn ms(a: i64, b: i64) f64 {
    if (qpc_freq <= 0) return 0; // freq is set in beginFrame
    return @as(f64, @floatFromInt(a - b)) * 1000.0 / qpc_freq;
}

// ------------------------------------------------------------- frame hooks

pub inline fn beginFrame() void {
    if (!enabled) return;
    if (qpc_freq <= 0) {
        var f: i64 = 1;
        _ = QueryPerformanceFrequency(&f);
        qpc_freq = @floatFromInt(f);
    }
    cur = .{};
    cur.frames = frames;
    sub_ns = .{ 0, 0, 0, 0 };
    t_frame = now();
    t_phase = t_frame;
    // Real frame period (render + vsync wait): begin-to-begin, not paint time.
    if (t_prev_begin != 0) {
        const period = ms(t_frame, t_prev_begin);
        if (period > 0.3) ema_fps += (1000.0 / period - ema_fps) * 0.1;
    }
    t_prev_begin = t_frame;
}

/// Mark the given phase as finished (its time is stamped from the previous mark).
pub inline fn mark(phase: Phase) void {
    if (!enabled) return;
    const t = now();
    const dt = ms(t, t_phase);
    t_phase = t;
    switch (phase) {
        .build => cur.build_ms = dt,
        .layout => cur.layout_ms = dt,
        .paint => cur.paint_ms = dt,
        .present => cur.present_ms = dt,
    }
}

pub inline fn setScene(nodes: usize, cmds: usize) void {
    if (!enabled) return;
    cur.nodes = @intCast(nodes);
    cur.cmds = @intCast(cmds);
}

/// Damage tracking bookkeeping: full repaint vs. the repainted region size.
pub inline fn setDamage(full: bool, damage_px: usize) void {
    if (!enabled) return;
    cur.full = full;
    cur.damage_mpx = @as(f64, @floatFromInt(damage_px)) / 1_000_000.0;
}

/// Diagnostic sink (profiling builds only): append one line to perf_detail.log.
pub fn detail(comptime fmt: []const u8, args: anytype) void {
    if (!enabled) return;
    var buf: [512]u8 = undefined;
    const line = std.fmt.bufPrint(&buf, fmt, args) catch return;
    const h = openDetail() orelse return;
    var written: u32 = 0;
    _ = WriteFile(h, line.ptr, @intCast(line.len), &written, null);
}

var detail_handle: ?*anyopaque = null;
var detail_failed = false;

fn openDetail() ?*anyopaque {
    if (detail_handle) |h| return h;
    if (detail_failed) return null;
    const wide = std.unicode.utf8ToUtf16LeAllocZ(std.heap.page_allocator, "perf_detail.log") catch {
        detail_failed = true;
        return null;
    };
    defer std.heap.page_allocator.free(wide);
    const h = CreateFileW(wide.ptr, 0x40000000, 1, null, 4, 0x80, null) orelse {
        detail_failed = true;
        return null;
    };
    _ = SetFilePointer(h, 0, null, 2);
    detail_handle = h;
    return h;
}

pub inline fn endFrame() void {
    if (!enabled) return;
    cur.total_ms = ms(now(), t_frame);
    frames +%= 1;
    // Nested category totals for this frame.
    cur.blur_ms = sub_ns[0];
    cur.composite_ms = sub_ns[1];
    cur.text_ms = sub_ns[2];
    cur.shapes_ms = sub_ns[3];
    cur.fps = ema_fps;
    cur.frames = frames;
    last = cur; // snapshot for the on-screen HUD (cur is reset next frame)

    hist[hist_i] = cur.total_ms;
    hist_i = (hist_i + 1) % HIST;
    if (hist_n < HIST) hist_n += 1;

    // Exponential moving averages (~1s at 60fps).
    const k = 0.08;
    ema[0] += (cur.build_ms - ema[0]) * k;
    ema[1] += (cur.layout_ms - ema[1]) * k;
    ema[2] += (cur.paint_ms - ema[2]) * k;
    ema[3] += (cur.present_ms - ema[3]) * k;

    updateStats(); // refreshes percentiles/EMAs into `last` (profiling build only)
    if (frames % 60 == 0) writeLogRow();
}

pub inline fn countGlyph(n: u32) void {
    if (!enabled) return;
    cur.glyphs +%= n;
}

pub inline fn countBlur(area_px: f64) void {
    if (!enabled) return;
    cur.blur_mpx += area_px / 1_000_000.0;
    cur.glass_surfaces +%= 1;
}

pub inline fn countComposite(area_px: f64) void {
    if (!enabled) return;
    cur.glass_mpx += area_px / 1_000_000.0;
}

/// Start a nested timing scope; returns 0 when profiling is compiled out.
pub inline fn subBegin() i64 {
    if (!enabled) return 0;
    return now();
}

pub inline fn subEnd(slot: Sub, t0: i64) void {
    if (!enabled) return;
    sub_ns[@intFromEnum(slot)] += ms(now(), t0);
}

pub fn stats() Stats {
    if (!enabled) return .{};
    updateStats();
    return last;
}

fn avgHist() f64 {
    var sum: f64 = 0;
    for (hist[0..hist_n]) |v| sum += v;
    return sum / @as(f64, @floatFromInt(hist_n));
}

fn percentiles() [4]f64 {
    if (hist_n == 0) return .{ 0, 0, 0, 0 };
    var tmp: [HIST]f64 = undefined;
    @memcpy(tmp[0..hist_n], hist[0..hist_n]);
    std.mem.sort(f64, tmp[0..hist_n], {}, std.sort.asc(f64));
    return .{
        tmp[(hist_n - 1) * 50 / 100],
        tmp[(hist_n - 1) * 95 / 100],
        tmp[0],
        tmp[hist_n - 1],
    };
}

fn updateStats() void {
    const p = percentiles();
    last.p50_ms = p[0];
    last.p95_ms = p[1];
    last.min_ms = p[2];
    last.max_ms = p[3];
    last.avg_ms = if (hist_n > 0) avgHist() else 0;
    last.avg_build_ms = ema[0];
    last.avg_layout_ms = ema[1];
    last.avg_paint_ms = ema[2];
    last.avg_present_ms = ema[3];
    last.fps = ema_fps;
    last.frames = frames;
}

// --------------------------------------------------------------- CSV log

fn openLog() ?*anyopaque {
    if (log_handle) |h| return h;
    if (log_failed) return null;
    const path = "perf.log";
    const wide = std.unicode.utf8ToUtf16LeAllocZ(std.heap.page_allocator, path) catch {
        log_failed = true;
        return null;
    };
    defer std.heap.page_allocator.free(wide);
    // GENERIC_WRITE | share read | OPEN_ALWAYS
    const h = CreateFileW(wide.ptr, 0x40000000, 1, null, 4, 0x80, null) orelse {
        log_failed = true;
        return null;
    };
    _ = SetFilePointer(h, 0, null, 2); // FILE_END
    log_handle = h;
    var written: u32 = 0;
    const header = "frame,fps,total_ms,p50_ms,p95_ms,build_ms,layout_ms,paint_ms,present_ms,blur_ms,composite_ms,text_ms,nodes,cmds,glyphs,blur_mpx,full,damage_mpx\n";
    _ = WriteFile(h, header.ptr, @intCast(header.len), &written, null);
    return h;
}

fn writeLogRow() void {
    const h = openLog() orelse return;
    var buf: [400]u8 = undefined;
    const line = std.fmt.bufPrint(&buf, "{d},{d:.1},{d:.2},{d:.2},{d:.2},{d:.2},{d:.2},{d:.2},{d:.2},{d:.2},{d:.2},{d:.2},{d},{d},{d},{d:.2},{d},{d:.3}\n", .{
        last.frames,  last.fps,     last.total_ms, last.p50_ms,       last.p95_ms,
        last.build_ms, last.layout_ms, last.paint_ms, last.present_ms, last.blur_ms,
        last.composite_ms, last.text_ms, last.nodes, last.cmds,        last.glyphs,
        last.blur_mpx, @intFromBool(last.full), last.damage_mpx,
    }) catch return;
    var written: u32 = 0;
    _ = WriteFile(h, line.ptr, @intCast(line.len), &written, null);
}
