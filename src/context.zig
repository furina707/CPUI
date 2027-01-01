//! Core context for `cpui`: pure CPU rendering, Flex layout, full input routing.
//!
//! Frame timing (classic immediate-mode, reliable and deterministic):
//!   1. `beginFrame(w, h)` — dispatches queued input events against the layout
//!      computed on the previous frame, updating hover / active / focus state
//!      and executing widget mutations (toggle bool, change slider value,
//!      insert/delete/paste text in TextBuffer).
//!   2. Build phase — caller invokes widgets. Widgets read up-to-date `State`
//!      for this frame and emit draw commands into the node tree, bind values.
//!   3. `endFrame(canvas)` — runs Flex layout and rasterizes the tree. Each
//!      widget's new rect is written to persistent state for next frame's input.
const std = @import("std");
const text_mod = @import("text.zig");
const render = @import("render.zig");
const perf = @import("perf.zig");

pub const Rect = render.Rect;
pub const Color = render.Color;
pub const Canvas = render.Canvas;
pub const Id = u64;
pub const Theme = @import("theme.zig").Theme;
/// One fully composited glass surface (elevation shadow + blurred backdrop +
/// film + rim) captured from a clean full frame. Switching pages keeps the
/// wallpaper, the panel rects and the tint, so the costly blur and per-pixel
/// compositing can be blitted back instead of recomputed.
pub const GlassCache = struct {
    key: u64,
    x: i32,
    y: i32,
    w: i32,
    h: i32,
    stamp: u32,
    buf: []u32,
};
pub const EventKind = enum { mouse_move, mouse_down, mouse_up, wheel, hwheel, key_down, key_up, char, right_down, right_up, middle_down, middle_up };

pub const Key = enum(u16) {
    backspace = 8,
    tab = 9,
    enter = 13,
    escape = 27,
    space = 32,
    left = 37,
    up = 38,
    right = 39,
    down = 40,
    home = 36,
    end = 35,
    delete = 46,
    a = 'A', b = 'B', c = 'C', d = 'D', e = 'E', f = 'F', g = 'G', h = 'H', i = 'I',
    j = 'J', k = 'K', l = 'L', m = 'M', n = 'N', o = 'O', p = 'P', q = 'Q', r = 'R',
    s = 'S', t = 'T', u = 'U', v = 'V', w = 'W', x = 'X', y = 'Y', z = 'Z',
    n0 = '0', n1 = '1', n2 = '2', n3 = '3', n4 = '4',
    n5 = '5', n6 = '6', n7 = '7', n8 = '8', n9 = '9',
    other = 255,
};

pub const Event = struct {
    kind: EventKind,
    x: f32 = 0,
    y: f32 = 0,
    wheel: f32 = 0,
    key: Key = .other,
    char: u21 = 0,
    ctrl: bool = false,
    shift: bool = false,
    alt: bool = false,
    /// Set by an app handler during buildUi so other panels ignore this key event.
    consumed: bool = false,
};

/// Custom canvas drawing callback executed during endFrame inside the node's clip rect.
pub const CustomDrawFn = *const fn (cnv: *Canvas, ctx: *Context, rect: Rect, user: ?*anyopaque) void;

pub fn hashId(seed: Id, key: []const u8) Id {
    var h: u64 = seed ^ 0x9e3779b97f4a7c15;
    for (key) |b| {
        h ^= @as(u64, b) * 0x9e3779b1;
        h = std.math.rotl(u64, h, 11) +% 0x517cc1b727220a95;
    }
    return h;
}

pub const Direction = enum { row, column };
pub const SizeKind = enum { fixed, fit, grow };

pub const Dim = struct {
    kind: SizeKind = .fit,
    value: f32 = 0,
    min: f32 = 0,
    max: f32 = 1e9,

    pub fn px(v: f32) Dim {
        return .{ .kind = .fixed, .value = v, .min = v, .max = v };
    }
    pub fn fit() Dim {
        return .{};
    }
    pub fn grow() Dim {
        return .{ .kind = .grow };
    }
};

pub const Padding = struct {
    top: f32 = 0,
    right: f32 = 0,
    bottom: f32 = 0,
    left: f32 = 0,

    pub fn all(v: f32) Padding {
        return .{ .top = v, .right = v, .bottom = v, .left = v };
    }
    pub fn xy(x: f32, y: f32) Padding {
        return .{ .left = x, .right = x, .top = y, .bottom = y };
    }
};

pub const Align = enum { start, center, end, stretch };

pub const BoxStyle = struct {
    dir: Direction = .column,
    w: Dim = .fit(),
    h: Dim = .fit(),
    pad: Padding = .{},
    gap: f32 = 0,
    align_items: Align = .start,
    bg: ?Color = null,
    border: ?Color = null,
    border_width: f32 = 1,
    radius: f32 = 0,
    clip: bool = false,
    shadow: bool = false,
    /// Frosted glass surface (blurs the backdrop beneath this box).
    glass: bool = false,
    /// Use the liquid-glass material (lens bevel + adaptive pour) instead of the
    /// plain frosted film. Falls back to the theme token when false.
    glass_liquid: bool = false,
    /// Blur radius in logical px for glass surfaces.
    glass_blur: f32 = 12,
    /// Override the theme glass tint (straight alpha).
    glass_tint: ?render.Rgba = null,
    /// Override the theme glass border (straight alpha).
    glass_border: ?render.Rgba = null,
    /// Specular highlight strength [0, 1] for glass / glossy surfaces.
    glass_highlight: f32 = 0.85,
    /// Top gloss sheen on opaque surfaces (0 disables).
    gloss: f32 = 0,
    /// Elevated floating card: layered ambient + contact shadows.
    float: bool = false,
    /// Shadow elevation in logical px (defaults to 12 when float is true).
    elevation: f32 = 0,
    /// Logical px this box rises on hover (works with float).
    hover_lift: f32 = 0,
    /// Optional accent glow on hover.
    glow: ?Color = null,
};

pub const PaintCmd = union(enum) {
    rect: struct { r: Rect, radius: f32, col: Color },
    border: struct { r: Rect, radius: f32, width: f32, col: Color },
    gradient: struct { r: Rect, radius: f32, top: Color, bottom: Color },
    shadow: struct { r: Rect, radius: f32, blur: f32, oy: f32, col: render.Rgba },
    glass: struct { r: Rect, radius: f32, blur: f32, tint: render.Rgba, border: render.Rgba, highlight: f32, liquid: bool = false },
    sheen: struct { r: Rect, radius: f32, strength: f32 },
    elevation: struct { r: Rect, radius: f32, amount: f32, col: render.Rgba },
    circle: struct { cx: f32, cy: f32, r: f32, col: render.Rgba },
    line: struct { x0: f32, y0: f32, x1: f32, y1: f32, width: f32, col: render.Rgba },
    text: struct { x: f32, y: f32, s: []const u8, size: f32, col: Color, bold: bool },
    widget_bg: struct { node_rect_relative: bool = true, kind: WidgetVisual },
    custom_draw: struct { draw: CustomDrawFn, user: ?*anyopaque = null },
};

/// Widgets store a deferred visual spec that is painted after layout using the
/// widget's computed rect. This lets widget functions be one-liners that don't
/// care about exact coordinates.
pub const WidgetVisual = union(enum) {
    button: struct { label: []const u8, kind: ButtonStyleKind, enabled: bool, wd: State },
    icon_button: struct { icon: IconKind, kind: ButtonStyleKind, enabled: bool, wd: State },
    toggle: struct { label: []const u8, value: bool, wd: State },
    checkbox: struct { label: []const u8, value: bool, wd: State },
    slider: struct { label: []const u8, value: f32, min: f32, max: f32, step: f32, show_value: bool, wd: State },
    text_field: struct { placeholder: []const u8, buffer: *const TextBuffer, cursor: usize, anchor: usize, wd: State },
    progress: struct { value: f32, max: f32 },
    separator: struct { vertical: bool },
    label: struct { text: []const u8, size: f32, col: ?Color, bold: bool },
    mono_label: struct { text: []const u8, size: f32, col: Color },
    panel: struct { title: []const u8, wd_unused: bool = false },
};

pub const ButtonStyleKind = enum { normal, accent, danger, ghost };
pub const IconKind = enum { play, pause, stop, rewind, loop };

pub const State = struct {
    hovered: bool = false,
    /// Smoothed hover progress [0, 1] used for glow / lift / sheen.
    hover_t: f32 = 0,
    pressed: bool = false,
    focused: bool = false,
    clicked: bool = false,
    changed: bool = false,
    cursor: usize = 0,
    anchor: usize = 0,
    rect: Rect = .init(0, 0, 0, 0), // last laid-out rect (screen coords)
    clip: Rect = .init(0, 0, 1e6, 1e6),
    just_pressed: bool = false,
    just_released: bool = false,
    right_clicked: bool = false,
    middle_clicked: bool = false,
    press_x: f32 = 0,
    press_y: f32 = 0,
    local_x: f32 = 0,
    local_y: f32 = 0,
};

pub const Node = struct {
    style: BoxStyle = .{},
    rect: Rect = .init(0, 0, 0, 0),
    clip_rect: Rect = .init(0, 0, 0, 0),
    /// Vertical draw offset from hover lift (children inherit it).
    visual_offset_y: f32 = 0,
    measured_w: f32 = 0,
    measured_h: f32 = 0,
    parent: ?usize = null,
    first_child: ?usize = null,
    last_child: ?usize = null,
    next_sibling: ?usize = null,
    cmds: std.ArrayListUnmanaged(PaintCmd) = .empty,
    widget_id: ?Id = null,
    visual: ?WidgetVisual = null,
    is_overlay: bool = false,
    /// Custom draw output never changes between frames (cached wallpaper etc.).
    static_draw: bool = false,
};

// ------------------------------------------------------- damage signatures
//
// Immediate-mode rasterizers normally repaint the whole canvas every frame. A
// 1.7M-pixel glass UI cannot afford that, so each node gets a cheap signature
// of everything that can change its pixels. Unchanged frames produce no
// work at all; a hover only repaints the nodes it moved.

/// Extra device px around a dirty node so its shadow / glass rim is included.
const DAMAGE_PAD: f32 = 72;

/// Per-node expansion of the damage rect: only as wide as that node's own
/// shadow / glass rim can reach, so small widgets stay cheap to repaint.
fn damagePad(n: *const Node, scale: f32) f32 {
    const st = n.style;
    var pad: f32 = 10;
    if (st.float or st.elevation > 0) {
        const elev = if (st.elevation > 0) st.elevation else 12;
        pad = elev * 2.6 + 8;
    } else if (st.shadow) {
        pad = st.glass_blur * 1.2 + 14;
    } else if (st.glass) {
        pad = st.glass_blur * 0.8 + 8;
    }
    return @min(DAMAGE_PAD, pad) * scale;
}

fn rectUnion(a: Rect, b: Rect) Rect {
    if (a.w <= 0 or a.h <= 0) return b;
    if (b.w <= 0 or b.h <= 0) return a;
    const x0 = @min(a.x, b.x);
    const y0 = @min(a.y, b.y);
    const x1 = @max(a.x + a.w, b.x + b.w);
    const y1 = @max(a.y + a.h, b.y + b.h);
    return Rect.init(x0, y0, x1 - x0, y1 - y0);
}

const Sig = struct {
    h: u64 = 0xcbf29ce484222325,

    fn u(self: *Sig, v: u64) void {
        self.h = (self.h ^ v) *% 0x100000001b3;
        self.h ^= self.h >> 27;
    }
    fn f(self: *Sig, v: f32) void {
        const q: i64 = @intFromFloat(std.math.clamp(@as(f64, v) * 32.0, -9.0e15, 9.0e15));
        self.u(@bitCast(q));
    }
    fn b(self: *Sig, v: bool) void {
        self.u(@intFromBool(v));
    }
    fn txt(self: *Sig, s: []const u8) void {
        // Hash the CONTENT, not the slice identity: labels that rewrite a
        // stable buffer in place (clocks, counters) must still invalidate.
        self.u(s.len);
        for (s) |c| self.u(c);
    }
    fn col(self: *Sig, c: render.Rgba) void {
        self.u(@as(u32, @bitCast(c)));
    }
    fn optCol(self: *Sig, c: ?render.Rgba) void {
        if (c) |v| {
            self.u(1);
            self.col(v);
        } else self.u(0);
    }
    fn bytes(self: *Sig, s: []const u8) void {        self.u(s.len);
        for (s) |c| self.u(c);
    }
    fn state(self: *Sig, wd: State) void {
        self.f(wd.hover_t);
        self.f(@floatFromInt(wd.cursor));
        self.f(@floatFromInt(wd.anchor));
        self.b(wd.hovered);
        self.b(wd.pressed);
        self.b(wd.focused);
    }
    fn style(self: *Sig, st: BoxStyle) void {
        if (st.bg) |c| {
            self.u(1);
            self.u(c);
        } else self.u(0);
        if (st.border) |c| {
            self.u(1);
            self.u(c);
        } else self.u(0);
        self.f(st.border_width);
        self.f(st.radius);
        self.f(st.glass_blur);
        self.f(st.glass_highlight);
        self.f(st.gloss);
        self.f(st.elevation);
        self.f(st.hover_lift);
        self.b(st.clip);
        self.b(st.shadow);
        self.b(st.glass);
        self.b(st.glass_liquid);
        self.b(st.float);
        if (st.glass_tint) |c| {
            self.u(1);
            self.col(c);
        } else self.u(0);
        if (st.glass_border) |c| {
            self.u(1);
            self.col(c);
        } else self.u(0);
        if (st.glow) |c| {
            self.u(1);
            self.u(c);
        } else self.u(0);
    }
    fn visual(self: *Sig, v: WidgetVisual) void {
        switch (v) {
            .button => |x| {
                self.u(1);
                self.txt(x.label);
                self.u(@intFromEnum(x.kind));
                self.b(x.enabled);
                self.state(x.wd);
            },
            .icon_button => |x| {
                self.u(2);
                self.u(@intFromEnum(x.icon));
                self.u(@intFromEnum(x.kind));
                self.b(x.enabled);
                self.state(x.wd);
            },
            .toggle => |x| {
                self.u(3);
                self.txt(x.label);
                self.b(x.value);
                self.state(x.wd);
            },
            .checkbox => |x| {
                self.u(4);
                self.txt(x.label);
                self.b(x.value);
                self.state(x.wd);
            },
            .slider => |x| {
                self.u(5);
                self.txt(x.label);
                self.f(x.value);
                self.b(x.show_value);
                self.state(x.wd);
            },
            .text_field => |x| {
                self.u(6);
                self.f(@floatFromInt(x.cursor));
                self.f(@floatFromInt(x.anchor));
                self.bytes(x.buffer.buf.items);
                self.state(x.wd);
            },
            .progress => |x| {
                self.u(7);
                self.f(x.value);
            },
            .separator => |x| {
                self.u(8);
                self.b(x.vertical);
            },
            .label => |x| {
                self.u(9);
                self.txt(x.text);
                self.f(x.size);
                self.b(x.bold);
            },
            .mono_label => |x| {
                self.u(10);
                self.txt(x.text);
                self.f(x.size);
            },
            .panel => |x| {
                self.u(11);
                self.txt(x.title);
            },
        }
    }
};

fn nodeSig(n: *const Node) u64 {
    var s: Sig = .{};
    s.f(n.rect.x);
    s.f(n.rect.y);
    s.f(n.rect.w);
    s.f(n.rect.h);
    s.f(n.clip_rect.x);
    s.f(n.clip_rect.y);
    s.f(n.clip_rect.w);
    s.f(n.clip_rect.h);
    s.f(n.visual_offset_y);
    s.style(n.style);
    if (n.visual) |v| {
        s.u(0x9e37);
        s.visual(v);
    } else s.u(0);
    // Custom draw callbacks can animate from the clock; assume they do unless
    // the app marks the node static (a cached wallpaper layer, for instance).
    for (n.cmds.items) |cmd| switch (cmd) {
        .custom_draw => |cd| {
            if (!n.static_draw) s.u(0xdeadbeef);
            s.u(@intFromPtr(cd.draw));
            s.u(if (cd.user) |p| @intFromPtr(p) else 0);
        },
        else => {},
    };
    return s.h;
}

pub const TextFilter = fn (u21) bool;

pub const TextBuffer = struct {
    alloc: std.mem.Allocator,
    buf: std.ArrayListUnmanaged(u8) = .empty,
    filter: ?*const TextFilter = null,
    max_len: usize = 512,

    pub fn init(alloc: std.mem.Allocator, initial: []const u8) TextBuffer {
        var t = TextBuffer{ .alloc = alloc };
        t.setText(initial);
        return t;
    }

    pub fn deinit(self: *TextBuffer) void {
        self.buf.deinit(self.alloc);
    }

    pub fn text(self: *const TextBuffer) []const u8 {
        return self.buf.items;
    }

    pub fn setText(self: *TextBuffer, s: []const u8) void {
        self.buf.clearRetainingCapacity();
        for (s) |ch| {
            if (ch >= 0x20 and ch != 0x7f) self.buf.append(self.alloc, ch) catch {};
        }
    }
};

const Meta = struct {
    rect: Rect = .init(0, 0, 0, 0),
    clip: Rect = .init(0, 0, 1e6, 1e6),
    kind: WidgetKind,
    enabled: bool,
    focusable: bool,
    binding: Binding,
};

pub const WidgetKind = enum { button, text_field, slider, toggle, checkbox, none, custom };

pub const Binding = union(enum) {
    none,
    toggle: *bool,
    slider: struct { value: *f32, min: f32, max: f32, step: f32 },
    text: *TextBuffer,
};

pub const Context = struct {
    alloc: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,
    theme: Theme,
    scale: f32 = 1.0,
    fonts: text_mod.Text,

    nodes: std.ArrayListUnmanaged(Node) = .empty,
    parent_stack: std.ArrayListUnmanaged(usize) = .empty,
    root_idx: usize = 0,
    overlay_idx: ?usize = null,

    states: std.AutoHashMapUnmanaged(Id, State) = .empty,
    metas: std.AutoHashMapUnmanaged(Id, Meta) = .empty,
    meta_order: std.ArrayListUnmanaged(Id) = .empty,
    key_hook: ?*const fn (*Context, Event) bool = null,
    focus_order: std.ArrayListUnmanaged(Id) = .empty,

    events: std.ArrayListUnmanaged(Event) = .empty,
    /// True while a non-text-field numeric/custom input owns keyboard focus (e.g. BPM card).
    text_input_active: bool = false,
    /// Detected monitor refresh rate in Hz (drives vsync frame pacing).
    refresh_hz: f32 = 60,
    mouse_x: f32 = 0,
    mouse_y: f32 = 0,
    mouse_down: bool = false,
    mouse_shift: bool = false,
    middle_down: bool = false,
    right_down: bool = false,
    active_id: Id = 0,
    focus_id: Id = 0,
    next_auto_id: Id = 1,
    time_ms: u64 = 0,
    last_hover_ms: u64 = 0,
    hover_step: f32 = 0.233,
    /// Reusable scratch for CPU blur (2 * canvas pixels, allocated lazily).
    blur_scratch: std.ArrayListUnmanaged(u32) = .empty,
    /// Per-node smoothed hover state, retained across frames by build order.
    node_hover: std.ArrayListUnmanaged(f32) = .empty,

    // ---- incremental repaint state (see nodeSig above) --------------------
    prev_sigs: std.ArrayListUnmanaged(u64) = .empty,
    prev_rects: std.ArrayListUnmanaged(Rect) = .empty,
    prev_w: i32 = 0,
    prev_h: i32 = 0,
    has_prev: bool = false,
    /// Force the next endFrame to rasterize the whole canvas.
    repaint_full: bool = true,
    /// True when this frame actually wrote pixels; the host can skip its blit.
    frame_dirty: bool = true,
    /// Region repainted this frame (device px), for the perf HUD.
    damage_rect: Rect = Rect.init(0, 0, 0, 0),
    /// True while the canvas is being replayed without a damage clip, i.e. the
    /// frame paints every pixel. Only then is the glass cache trustworthy.
    full_render: bool = true,
    /// Bumped whenever the pixels under the glass (backdrop, canvas size)
    /// change, so cached glass surfaces must be rebuilt.
    backdrop_gen: u64 = 0,
    glass_cache: std.ArrayListUnmanaged(GlassCache) = .empty,
    glass_clock: u32 = 0,

    // clipboard callbacks (default: internal memory clipboard)
    clipboard_get: ?*const fn (*Context) ?[]const u8 = null,
    clipboard_set: ?*const fn (*Context, []const u8) void = null,
    internal_clip: std.ArrayListUnmanaged(u8) = .empty,
    changed_ids: std.ArrayListUnmanaged(Id) = .empty,
    key_events: std.ArrayListUnmanaged(Event) = .empty,
    dispatching_id: Id = 0,

    pub fn init(alloc: std.mem.Allocator) Context {
        return .{
            .alloc = alloc,
            .arena = std.heap.ArenaAllocator.init(alloc),
            .theme = .{},
            .fonts = text_mod.Text.init(alloc),
        };
    }

    pub fn deinit(self: *Context) void {
        for (self.nodes.items) |*n| n.cmds.deinit(self.alloc);
        self.nodes.deinit(self.alloc);
        self.parent_stack.deinit(self.alloc);
        self.states.deinit(self.alloc);
        self.metas.deinit(self.alloc);
        self.meta_order.deinit(self.alloc);
        self.focus_order.deinit(self.alloc);
        self.events.deinit(self.alloc);
        self.internal_clip.deinit(self.alloc);
        self.changed_ids.deinit(self.alloc);
        self.key_events.deinit(self.alloc);
        self.blur_scratch.deinit(self.alloc);
        self.node_hover.deinit(self.alloc);
        self.prev_sigs.deinit(self.alloc);
        self.prev_rects.deinit(self.alloc);
        for (self.glass_cache.items) |*g| self.alloc.free(g.buf);
        self.glass_cache.deinit(self.alloc);
        self.arena.deinit();
        self.fonts.deinit();
    }

    /// Ensure the blur scratch buffer holds at least 2 * width * height u32.
    pub fn ensureBlurScratch(self: *Context, width: i32, height: i32) void {
        const need: usize = @intCast(@as(i64, width) * @as(i64, height) * 2);
        if (self.blur_scratch.items.len >= need) return;
        self.blur_scratch.clearRetainingCapacity();
        self.blur_scratch.appendNTimes(self.alloc, 0, need) catch {};
    }

    fn hoverDelta(self: *Context) f32 {
        if (self.time_ms != self.last_hover_ms) {
            const dt: f32 = if (self.time_ms > self.last_hover_ms)
                @min(0.05, @as(f32, @floatFromInt(self.time_ms - self.last_hover_ms)) / 1000.0)
            else
                1.0 / 60.0;
            self.last_hover_ms = self.time_ms;
            self.hover_step = @min(1.0, dt * 14.0);
        }
        return self.hover_step;
    }

    pub fn setTheme(self: *Context, t: Theme) void {
        self.theme = t;
    }

    pub fn s(self: *Context, v: f32) f32 {
        return v * self.scale;
    }

    pub fn fa(self: *Context) std.mem.Allocator {
        return self.arena.allocator();
    }

    pub fn pushEvent(self: *Context, ev: Event) void {
        self.events.append(self.alloc, ev) catch {};
    }

    pub fn setClipboardText(self: *Context, txt: []const u8) void {
        self.internal_clip.clearRetainingCapacity();
        self.internal_clip.appendSlice(self.alloc, txt) catch {};
    }

    fn getClipboard(self: *Context) []const u8 {
        if (self.clipboard_get) |cb| {
            if (cb(self)) |t| return t;
        }
        return self.internal_clip.items;
    }

    fn setClipboard(self: *Context, txt: []const u8) void {
        if (self.clipboard_set) |cb| {
            cb(self, txt);
            return;
        }
        self.setClipboardText(txt);
    }

    fn clearFlags(self: *Context) void {
        var it = self.states.valueIterator();
        while (it.next()) |d| {
            d.clicked = false;
            d.changed = false;
            d.just_pressed = false;
            d.just_released = false;
            d.right_clicked = false;
            d.middle_clicked = false;
        }
    }

    pub fn beginFrame(self: *Context, width: f32, height: f32) void {        // clear flags produced by the previous frame's dispatch BEFORE new input
        self.clearFlags();
        // 1. dispatch input against last frame's layout
        // NOTE: keep key_events until endFrame so App.buildUi can handle global shortcuts!
        self.dispatchEvents();
        self.events.clearRetainingCapacity();
        self.metas.clearRetainingCapacity();
        self.meta_order.clearRetainingCapacity();

        // 2. reset per-frame scene storage
        for (self.nodes.items) |*n| n.cmds.deinit(self.alloc);
        self.nodes.clearRetainingCapacity();
        self.parent_stack.clearRetainingCapacity();
        self.focus_order.clearRetainingCapacity();
        self.overlay_idx = null;
        self.next_auto_id = 1;
        _ = self.arena.reset(.retain_capacity);

        self.root_idx = self.addNode(.{
            .dir = .column,
            .w = .{ .kind = .fixed, .value = width / self.scale },
            .h = .{ .kind = .fixed, .value = height / self.scale },
            .pad = .{},
            .gap = 10,
            .bg = self.theme.bg,
        });
        self.current_parent_reset(self.root_idx);
    }

    fn current_parent_reset(self: *Context, idx: usize) void {
        self.parent_stack.clearRetainingCapacity();
        self.parent_stack.append(self.alloc, idx) catch {};
    }

    fn addNode(self: *Context, style: BoxStyle) usize {
        const idx = self.nodes.items.len;
        self.nodes.append(self.alloc, .{ .style = style }) catch @panic("OOM");
        if (self.parent_stack.items.len > 0) {
            const p = self.parent_stack.items[self.parent_stack.items.len - 1];
            self.nodes.items[idx].parent = p;
            if (self.nodes.items[p].last_child) |lc| {
                self.nodes.items[lc].next_sibling = idx;
            } else {
                self.nodes.items[p].first_child = idx;
            }
            self.nodes.items[p].last_child = idx;
        }
        return idx;
    }

    pub fn beginBox(self: *Context, style: BoxStyle) usize {
        const idx = self.addNode(style);
        self.parent_stack.append(self.alloc, idx) catch {};
        return idx;
    }

    pub fn closeBox(self: *Context) void {
        if (self.parent_stack.items.len > 1) _ = self.parent_stack.pop();
    }

    pub fn currentNode(self: *Context) usize {
        return self.parent_stack.items[self.parent_stack.items.len - 1];
    }

    pub fn beginOverlay(self: *Context) void {
        self.parent_stack.clearRetainingCapacity();
        const idx = self.addNode(.{
            .dir = .column,
            .w = .px(self.nodes.items[self.root_idx].style.w.value),
            .h = .px(self.nodes.items[self.root_idx].style.h.value),
        });
        self.nodes.items[idx].is_overlay = true;
        self.overlay_idx = idx;
        self.parent_stack.append(self.alloc, idx) catch {};
    }

    pub fn endOverlay(self: *Context) void {
        self.current_parent_reset(self.root_idx);
    }

    pub fn nodeRect(self: *Context, idx: usize) Rect {
        return self.nodes.items[idx].rect;
    }

    pub fn stateOf(self: *Context, id: Id) State {
        return self.states.get(id) orelse .{};
    }

    pub fn setFocus(self: *Context, id: Id) void {
        self.focus_id = id;
    }

    pub fn autoId(self: *Context) Id {
        self.next_auto_id +%= 1;
        return self.next_auto_id *% 0x9e3779b97f4a7c15;
    }

    /// Drop the damage tracking and rasterize the next frame in full (page
    /// switches, theme changes, anything the signatures cannot see).
    pub fn invalidate(self: *Context) void {
        self.repaint_full = true;
    }

    /// Register an interactive widget for state tracking & input next frame.
    pub fn registerWidget(self: *Context, id: Id, kind: WidgetKind, enabled: bool, focusable: bool, binding: Binding, initial_cursor: usize) void {
        const gop = self.states.getOrPut(self.alloc, id) catch @panic("OOM");
        if (!gop.found_existing) {
            gop.value_ptr.* = .{ .cursor = initial_cursor, .anchor = initial_cursor };
        }
        if (kind == .text_field) {
            // clamp cursor/anchor into valid utf8 boundaries
            const blen = binding.text.buf.items.len;
            if (gop.value_ptr.cursor > blen) gop.value_ptr.cursor = blen;
            if (gop.value_ptr.anchor > blen) gop.value_ptr.anchor = blen;
        } else if (kind == .slider and self.focus_id == id) {
            self.focus_id = 0;
        }
        if (!self.metas.contains(id)) self.meta_order.append(self.alloc, id) catch {};
        self.metas.put(self.alloc, id, .{
            .rect = gop.value_ptr.rect,
            .clip = gop.value_ptr.clip,
            .kind = kind,
            .enabled = enabled,
            .focusable = focusable,
            .binding = binding,
        }) catch {};
        gop.value_ptr.focused = (self.focus_id == id and enabled and kind != .slider);
        if (focusable and enabled and kind != .slider) {
            self.focus_order.append(self.alloc, id) catch {};
        }
    }

    pub fn attachVisual(self: *Context, node_idx: usize, id: ?Id, v: WidgetVisual) void {
        self.nodes.items[node_idx].visual = v;
        self.nodes.items[node_idx].widget_id = id;
    }

    /// Attach a custom drawing callback to a node; runs inside clip rect at endFrame.
    pub fn attachCustomDraw(self: *Context, node_idx: usize, draw: CustomDrawFn, user: ?*anyopaque) void {
        self.nodes.items[node_idx].cmds.append(self.alloc, .{ .custom_draw = .{ .draw = draw, .user = user } }) catch {};
    }

    /// Register an interactive canvas area with custom drag/press handling by the caller.
    pub fn customArea(self: *Context, id: Id, style: BoxStyle) State {
        self.registerWidget(id, .custom, true, true, .none, 0);
        const idx = self.beginBox(style);
        self.closeBox();
        self.nodes.items[idx].widget_id = id;
        self.nodes.items[idx].clip_rect = self.nodes.items[idx].rect;
        return self.stateOf(id);
    }

    // ================= endFrame =================

    pub fn endFrame(self: *Context, cnv: *Canvas) void {
        const root_w: f32 = @floatFromInt(cnv.width);
        const root_h: f32 = @floatFromInt(cnv.height);
        const full = Rect.init(0, 0, root_w, root_h);
        _ = self.measureNode(self.root_idx, root_w, root_h);
        self.layoutNode(self.root_idx, full, full);
        if (self.overlay_idx) |oi| {
            _ = self.measureNode(oi, root_w, root_h);
            self.layoutNode(oi, full, full);
        }
        perf.mark(.layout);

        // write back laid-out rects to persistent state for next frame's input
        for (self.nodes.items) |n| {
            if (n.widget_id) |id| {
                if (self.states.getPtr(id)) |d| {
                    d.rect = n.rect;
                    d.clip = n.clip_rect;
                }
                if (self.metas.getPtr(id)) |m| {
                    m.rect = n.rect;
                    m.clip = n.clip_rect;
                }
            }
        }
        // set clip for custom widgets' states to their own rect
        for (self.nodes.items) |n| {
            if (n.widget_id) |wid| {
                if (self.findMeta(wid)) |m| {
                    if (m.kind == .custom) {
                        if (self.states.getPtr(wid)) |d| d.clip = n.clip_rect;
                    }
                }
            }
        }

        self.ensureBlurScratch(cnv.width, cnv.height);
        self.updateNodeHover(cnv.width, cnv.height);

        // ---- damage tracking: only rasterize what actually changed ----
        const n_nodes = self.nodes.items.len;
        var do_full = self.repaint_full or !self.has_prev or self.prev_w != cnv.width or
            self.prev_h != cnv.height or self.prev_sigs.items.len != n_nodes;
        var damage = Rect.init(0, 0, 0, 0);
        if (!do_full) {
            var dirty_area: f64 = 0;
            var i: usize = 0;
            while (i < n_nodes) : (i += 1) {
                const node = &self.nodes.items[i];
                const sig = nodeSig(node);
                if (sig == self.prev_sigs.items[i]) continue;
                const pad = damagePad(node, self.scale);
                var d = node.rect;
                d.y += node.visual_offset_y;
                d = d.inset(-pad, -pad);
                damage = rectUnion(damage, d);
                if (i < self.prev_rects.items.len) damage = rectUnion(damage, self.prev_rects.items[i]);
                dirty_area += @as(f64, d.w) * @as(f64, d.h);
            }
            if (dirty_area > @as(f64, root_w) * @as(f64, root_h) * 0.45) do_full = true;
            // A frosted surface blurs the canvas in a margin around its rect, so
            // a partial repaint has to refresh the backdrop over that whole
            // support region too - otherwise the blur reads the previous
            // frame's glass there and the surface picks up visible noise.
            if (!do_full and !damage.isEmpty()) {
                var gi: usize = 0;
                while (gi < n_nodes) : (gi += 1) {
                    const node = &self.nodes.items[gi];
                    if (!node.style.glass) continue;
                    var gr = node.rect;
                    gr.y += node.visual_offset_y;
                    const blur = self.s(node.style.glass_blur);
                    const cap: f32 = @min(160, @as(f32, @floatFromInt(@max(8, @divTrunc(@min(cnv.width, cnv.height), 4)))));
                    const rad: i32 = @intFromFloat(@round(std.math.clamp(blur, 0, cap)));
                    const rad2: i32 = @max(1, @divTrunc(rad, 2));
                    const margin: f32 = @as(f32, @floatFromInt(rad + rad2 + 1));
                    const pad = @max(margin, damagePad(node, self.scale));
                    const support = gr.inset(-pad, -pad);
                    if (support.intersect(damage).isEmpty()) continue;
                    damage = rectUnion(damage, support);
                }
                if (@as(f64, damage.w) * @as(f64, damage.h) > @as(f64, root_w) * @as(f64, root_h) * 0.45) do_full = true;
            }
        }

        // Skip full-screen clear when a full-canvas opaque background will overwrite it.
        var skip_clear = false;
        if (self.nodes.items[self.root_idx].first_child) |ci| {
            const n = self.nodes.items[ci];
            if (n.style.bg != null and n.style.radius == 0 and n.rect.w >= root_w and n.rect.h >= root_h) {
                skip_clear = true;
            }
        }
        if (do_full) {
            if (self.prev_w != cnv.width or self.prev_h != cnv.height) self.invalidateGlass();
            self.full_render = true;
            if (!skip_clear) cnv.clear(self.theme.bg);
            self.renderNode(cnv, self.root_idx, 0);
            if (self.overlay_idx) |oi| self.renderNode(cnv, oi, 0);
            self.frame_dirty = true;
            self.damage_rect = full;
            self.full_render = false;
        } else if (damage.w <= 0 or damage.h <= 0) {
            // Nothing moved: the window keeps the previous frame untouched.
            self.frame_dirty = false;
            self.damage_rect = Rect.init(0, 0, 0, 0);
        } else {
            // Repaint the dirty region only. The backdrop layer resets it to the
            // pristine wallpaper, then every node is replayed clipped to it.
            const dc = damage.intersect(full);
            const saved = cnv.clip;
            cnv.setClip(dc);
            self.renderNode(cnv, self.root_idx, 0);
            if (self.overlay_idx) |oi| self.renderNode(cnv, oi, 0);
            cnv.setClip(saved);
            self.frame_dirty = true;
            self.damage_rect = dc;
        }

        if (comptime perf.enabled) {
            const dw = @max(0.0, self.damage_rect.w);
            const dh = @max(0.0, self.damage_rect.h);
            perf.setDamage(do_full, @intFromFloat(dw * dh));
        }

        // Snapshot signatures/rects for the next frame's damage test.
        self.prev_sigs.resize(self.alloc, n_nodes) catch {};
        self.prev_rects.resize(self.alloc, n_nodes) catch {};
        for (self.nodes.items, 0..) |*node, i| {
            if (i >= self.prev_sigs.items.len) break;
            self.prev_sigs.items[i] = nodeSig(node);
            var d = node.rect;
            d.y += node.visual_offset_y;
            const pad = damagePad(node, self.scale);
            d = d.inset(-pad, -pad);
            self.prev_rects.items[i] = d;
        }
        self.prev_w = cnv.width;
        self.prev_h = cnv.height;
        self.has_prev = true;
        self.repaint_full = false;
        perf.mark(.paint);

        // clean focus if focused widget disappeared
        if (self.focus_id != 0) {
            if (!self.metas.contains(self.focus_id)) self.focus_id = 0;
        }
        self.key_events.clearRetainingCapacity();

        if (comptime perf.enabled) {
            var cmds: usize = 0;
            for (self.nodes.items) |n| cmds += n.cmds.items.len;
            perf.setScene(self.nodes.items.len, cmds);
        }
    }

    /// Determine the topmost floating box under the pointer and animate its lift.
    fn updateNodeHover(self: *Context, width: i32, height: i32) void {
        const n = self.nodes.items.len;
        while (self.node_hover.items.len < n) {
            self.node_hover.append(self.alloc, 0) catch break;
        }
        const hr = self.hoverDelta();
        const bounds = Rect.init(0, 0, @floatFromInt(width), @floatFromInt(height));
        var best: ?usize = null;
        var best_depth: usize = 0;
        var i: usize = 0;
        while (i < n) : (i += 1) {
            const node = &self.nodes.items[i];
            if (!(node.style.float or node.style.hover_lift > 0)) continue;
            if (!node.clip_rect.intersect(bounds).contains(self.mouse_x, self.mouse_y)) continue;
            var depth: usize = 0;
            var p = node.parent;
            while (p) |pi| : (depth += 1) p = self.nodes.items[pi].parent;
            if (best == null or depth > best_depth) {
                best = i;
                best_depth = depth;
            }
        }
        i = 0;
        while (i < n) : (i += 1) {
            const target: f32 = if (best == i) 1.0 else 0.0;
            self.node_hover.items[i] += (target - self.node_hover.items[i]) * hr;
            const lift = self.nodes.items[i].style.hover_lift;
            self.nodes.items[i].visual_offset_y = if (lift > 0) -self.s(lift) * self.node_hover.items[i] else 0;
        }
    }

    // ================= Flex layout =================

    fn measureNode(self: *Context, idx: usize, avail_w: f32, avail_h: f32) [2]f32 {
        const st = self.nodes.items[idx].style;
        const pad_w = self.s(st.pad.left + st.pad.right);
        const pad_h = self.s(st.pad.top + st.pad.bottom);
        const min_w = self.s(st.w.min);
        const min_h = self.s(st.h.min);
        const max_w = self.s(st.w.max);
        const max_h = self.s(st.h.max);
        if (self.nodes.items[idx].first_child == null and self.nodes.items[idx].visual == null) {
            const mw = std.math.clamp(if (st.w.kind == .fixed) self.s(st.w.value) else 0, min_w, max_w);
            const mh = std.math.clamp(if (st.h.kind == .fixed) self.s(st.h.value) else 0, min_h, max_h);
            self.nodes.items[idx].measured_w = mw;
            self.nodes.items[idx].measured_h = mh;
            return .{ mw, mh };
        }

        // intrinsic size of leaf with visual
        var intrinsic_w: f32 = 0;
        var intrinsic_h: f32 = 0;
        var n_children: usize = 0;
        if (self.nodes.items[idx].visual) |v| {
            const sz = self.visualIntrinsic(v, st);
            intrinsic_w = sz[0] + pad_w;
            intrinsic_h = sz[1] + pad_h;
        } else {
            var c = self.nodes.items[idx].first_child;
            while (c) |ci| : (c = self.nodes.items[ci].next_sibling) {
                const cst = self.nodes.items[ci].style;
                const aw: f32 = if (cst.w.kind == .fixed) self.s(cst.w.value) else avail_w;
                const ah: f32 = if (cst.h.kind == .fixed) self.s(cst.h.value) else avail_h;
                const sz = self.measureNode(ci, aw, ah);
                n_children += 1;
                if (st.dir == .row) {
                    if (cst.w.kind != .grow) intrinsic_w += sz[0];
                    intrinsic_h = @max(intrinsic_h, sz[1]);
                } else {
                    if (cst.h.kind != .grow) intrinsic_h += sz[1];
                    intrinsic_w = @max(intrinsic_w, sz[0]);
                }
            }
            if (n_children > 1) {
                const g = self.s(st.gap) * @as(f32, @floatFromInt(n_children - 1));
                if (st.dir == .row) intrinsic_w += g else intrinsic_h += g;
            }
            intrinsic_w += pad_w;
            intrinsic_h += pad_h;
        }

        var mw: f32 = switch (st.w.kind) {
            .fixed => self.s(st.w.value),
            .fit => intrinsic_w,
            .grow => @min(avail_w, @max(intrinsic_w, min_w)),
        };
        var mh: f32 = switch (st.h.kind) {
            .fixed => self.s(st.h.value),
            .fit => intrinsic_h,
            .grow => @min(avail_h, @max(intrinsic_h, min_h)),
        };
        mw = std.math.clamp(mw, min_w, max_w);
        mh = std.math.clamp(mh, min_h, max_h);
        self.nodes.items[idx].measured_w = mw;
        self.nodes.items[idx].measured_h = mh;
        return .{ mw, mh };
    }

    fn visualIntrinsic(self: *Context, v: WidgetVisual, st: BoxStyle) [2]f32 {
        const t = self.theme;
        switch (v) {
            .button => |b| {
                const w = self.fonts.measure(b.label, self.s(t.font_md), true);
                return .{ w + self.s(22), self.s(t.button_h) };
            },
            .icon_button => {
                return .{ 0, 0 }; // size is fixed by BoxStyle
            },
            .toggle => |b| {
                const w = self.fonts.measure(b.label, self.s(t.font_md), false);
                return .{ self.s(36) + (if (w > 0) w + self.s(8) else 0), self.s(22) };
            },
            .checkbox => |b| {
                const w = self.fonts.measure(b.label, self.s(t.font_md), false);
                return .{ self.s(20) + (if (w > 0) w + self.s(8) else 0), self.s(22) };
            },
            .slider => |sl| {
                const h: f32 = if (sl.label.len > 0) self.s(36) else self.s(22);
                return .{ self.s(140), h };
            },
            .text_field => {
                return .{ self.s(180), self.s(32) };
            },
            .progress => return .{ self.s(120), self.s(8) },
            .separator => |sp| {
                return if (sp.vertical) .{ self.s(1), self.s(24) } else .{ self.s(100), self.s(1) };
            },
            .label => |l| {
                const w = self.fonts.measure(l.text, self.s(l.size), l.bold);
                return .{ w, self.fonts.lineHeight(self.s(l.size), l.bold) };
            },
            .mono_label => |l| {
                const w = self.fonts.measureMono(l.text, self.s(l.size));
                return .{ w, self.fonts.lineHeight(self.s(l.size), false) };
            },
            .panel => |p| {
                return .{ self.s(200), if (p.title.len > 0) self.s(32) else self.s(16) };
            },
        }
        _ = st;
    }

    fn layoutNode(self: *Context, idx: usize, r: Rect, parent_clip: Rect) void {
        const st = self.nodes.items[idx].style;
        self.nodes.items[idx].rect = r;
        const self_clip = r.intersect(parent_clip);
        self.nodes.items[idx].clip_rect = self_clip;
        const child_clip = if (st.clip) self_clip else parent_clip;
        if (self.nodes.items[idx].first_child == null) return;

        const ix = r.x + self.s(st.pad.left);
        const iy = r.y + self.s(st.pad.top);
        const iw = @max(0, r.w - self.s(st.pad.left + st.pad.right));
        const ih = @max(0, r.h - self.s(st.pad.top + st.pad.bottom));

        var fixed_main: f32 = 0;
        var grow_count: f32 = 0;
        var count: usize = 0;
        var c = self.nodes.items[idx].first_child;
        while (c) |ci| : (c = self.nodes.items[ci].next_sibling) {
            count += 1;
            if (st.dir == .row) {
                if (self.nodes.items[ci].style.w.kind == .grow) grow_count += 1 else fixed_main += self.nodes.items[ci].measured_w;
            } else {
                if (self.nodes.items[ci].style.h.kind == .grow) grow_count += 1 else fixed_main += self.nodes.items[ci].measured_h;
            }
        }
        const gaps = if (count > 1) self.s(st.gap) * @as(f32, @floatFromInt(count - 1)) else 0;
        const main_avail = if (st.dir == .row) iw else ih;
        const grow_unit: f32 = if (grow_count > 0) @max(0, main_avail - fixed_main - gaps) / grow_count else 0;

        var cursor: f32 = 0;
        c = self.nodes.items[idx].first_child;
        while (c) |ci| : (c = self.nodes.items[ci].next_sibling) {
            const cst = self.nodes.items[ci].style;
            var cw: f32 = 0;
            var ch: f32 = 0;
            if (st.dir == .row) {
                cw = switch (cst.w.kind) {
                    .fixed => self.s(cst.w.value),
                    .fit => self.nodes.items[ci].measured_w,
                    .grow => std.math.clamp(grow_unit, self.s(cst.w.min), self.s(cst.w.max)),
                };
                ch = switch (cst.h.kind) {
                    .fixed => self.s(cst.h.value),
                    .fit => self.nodes.items[ci].measured_h,
                    .grow => ih,
                };
            } else {
                ch = switch (cst.h.kind) {
                    .fixed => self.s(cst.h.value),
                    .fit => self.nodes.items[ci].measured_h,
                    .grow => std.math.clamp(grow_unit, self.s(cst.h.min), self.s(cst.h.max)),
                };
                cw = switch (cst.w.kind) {
                    .fixed => self.s(cst.w.value),
                    .fit => self.nodes.items[ci].measured_w,
                    .grow => iw,
                };
            }

            const cross_avail = if (st.dir == .row) ih else iw;
            const cross_size = if (st.dir == .row) ch else cw;
            var cross_off: f32 = 0;
            switch (st.align_items) {
                .stretch => {
                    if (st.dir == .row) ch = cross_avail else cw = cross_avail;
                },
                .start => {},
                .center => cross_off = @max(0, (cross_avail - cross_size) * 0.5),
                .end => cross_off = @max(0, cross_avail - cross_size),
            }

            const cx = if (st.dir == .row) ix + cursor else ix + cross_off;
            const cy = if (st.dir == .row) iy + cross_off else iy + cursor;
            self.layoutNode(ci, Rect.init(cx, cy, cw, ch), child_clip);
            if (st.dir == .row) cursor += cw + self.s(st.gap) else cursor += ch + self.s(st.gap);
        }
    }

    // ================= input dispatch =================

    fn findMeta(self: *Context, id: Id) ?Meta {
        return self.metas.get(id);
    }

    fn hitTest(self: *Context, x: f32, y: f32) ?Id {
        // Traverse in widget registration (paint) order, topmost (last drawn) wins.
        var i = self.meta_order.items.len;
        while (i > 0) {
            i -= 1;
            const id = self.meta_order.items[i];
            if (self.metas.get(id)) |m| {
                if (!m.enabled) continue;
                const r = m.rect.intersect(m.clip);
                if (r.contains(x, y)) return id;
            }
        }
        return null;
    }

    fn dispatchEvents(self: *Context) void {
        self.changed_ids.clearRetainingCapacity();
        self.key_events.clearRetainingCapacity();
        // keyboard & mouse events processed in order
        for (self.events.items) |ev| {
            switch (ev.kind) {
                .mouse_move => {
                    self.mouse_x = ev.x;
                    self.mouse_y = ev.y;
                    if (self.mouse_down and self.active_id != 0) {
                        self.dispatching_id = self.active_id;
                        if (self.findMeta(self.active_id)) |m| {
                            if (m.kind == .slider and m.enabled) self.dragSlider(m, ev.x);
                            if (m.kind == .custom and m.enabled) {
                                if (self.states.getPtr(self.active_id)) |d| {
                                    d.local_x = ev.x - m.rect.x;
                                    d.local_y = ev.y - m.rect.y;
                                }
                            }
                        }
                    }
                },
                .mouse_down => {
                    self.mouse_x = ev.x;
                    self.mouse_y = ev.y;
                    self.mouse_down = true;
                    self.mouse_shift = ev.shift;
                    if (self.hitTest(ev.x, ev.y)) |id| {
                        self.dispatching_id = id;
                        const m = self.findMeta(id).?;
                        self.active_id = id;
                        self.focus_id = if (m.focusable) id else 0;
                        if (m.kind == .slider) self.dragSlider(m, ev.x);
                        if (m.kind == .text_field) self.placeCaret(id, m, ev.x, ev.shift);
                        if (m.kind == .custom) {
                            if (self.states.getPtr(id)) |d| {
                                d.just_pressed = true;
                                d.press_x = ev.x - m.rect.x;
                                d.press_y = ev.y - m.rect.y;
                                d.local_x = d.press_x;
                                d.local_y = d.press_y;
                            }
                        }
                    } else {
                        self.active_id = 0;
                        self.focus_id = 0;
                    }
                },
                .key_up => {
                    self.key_events.append(self.alloc, ev) catch {};
                },
                .right_up => {
                    self.right_down = false;
                },
                .middle_up => {
                    self.middle_down = false;
                },
                .middle_down => {
                    self.mouse_x = ev.x;
                    self.mouse_y = ev.y;
                    self.middle_down = true;
                    if (self.hitTest(ev.x, ev.y)) |id| {
                        if (self.findMeta(id)) |m| {
                            if (m.kind == .custom) {
                                if (self.states.getPtr(id)) |d| {
                                    d.middle_clicked = true;
                                    d.press_x = ev.x - m.rect.x;
                                    d.press_y = ev.y - m.rect.y;
                                    d.local_x = d.press_x;
                                    d.local_y = d.press_y;
                                }
                            }
                        }
                    }
                },
                .right_down => {
                    self.mouse_x = ev.x;
                    self.mouse_y = ev.y;
                    self.right_down = true;
                    self.mouse_shift = ev.shift;
                    if (self.hitTest(ev.x, ev.y)) |id| {
                        if (self.findMeta(id)) |m| {
                            if (m.kind == .custom) {
                                if (self.states.getPtr(id)) |d| {
                                    d.right_clicked = true;
                                    d.local_x = ev.x - m.rect.x;
                                    d.local_y = ev.y - m.rect.y;
                                    d.press_x = d.local_x;
                                    d.press_y = d.local_y;
                                }
                            }
                        }
                    }
                },
                .mouse_up => {
                    self.mouse_x = ev.x;
                    self.mouse_y = ev.y;
                    self.mouse_down = false;
                    if (self.active_id != 0) {
                        self.dispatching_id = self.active_id;
                        if (self.findMeta(self.active_id)) |m| {
                            const r = m.rect.intersect(m.clip);
                            if (m.enabled and r.contains(ev.x, ev.y)) {
                                self.activateWidget(self.active_id, m);
                            }
                            if (m.kind == .custom) {
                                if (self.states.getPtr(self.active_id)) |d| {
                                    d.just_released = true;
                                    d.local_x = ev.x - m.rect.x;
                                    d.local_y = ev.y - m.rect.y;
                                }
                            }
                        }
                    }
                    self.active_id = 0;
                },
                .wheel, .hwheel => {
                    self.key_events.append(self.alloc, ev) catch {};
                    // Never hijack wheel for piano roll / timeline scrolling!
                    // Only adjust slider on Alt+wheel while actively hovered.
                    if (ev.alt and self.active_id == 0 and self.focus_id != 0) {
                        if (self.findMeta(self.focus_id)) |m| {
                            if (m.kind == .slider and m.binding == .slider and m.rect.contains(self.mouse_x, self.mouse_y)) {
                                const b = m.binding.slider;
                                self.setSlider(m, b.value, b.value.* + @as(f32, if (ev.wheel > 0) 1 else -1) * b.step * 4);
                            }
                        }
                    }
                },
                .key_down => {
                    self.key_events.append(self.alloc, ev) catch {};
                    if (self.key_hook) |hook| {
                        if (hook(self, ev)) {
                            self.key_events.items[self.key_events.items.len - 1].consumed = true;
                            continue;
                        }
                    }
                    if (ev.key == .tab) {
                        self.tabFocus(ev.shift);
                    } else if (ev.key == .escape) {
                        self.focus_id = 0;
                    } else if (self.focus_id != 0) {
                        self.dispatching_id = self.focus_id;
                        if (self.findMeta(self.focus_id)) |m| {
                            if (!m.enabled) continue;
                            switch (m.kind) {
                                .text_field => self.handleTextKey(m, ev),
                                .button, .toggle, .checkbox => {
                                    // Only Enter activates focused button via keyboard; Space is reserved for transport play/pause
                                    if (ev.key == .enter and !ev.ctrl and !ev.alt) self.activateWidget(self.focus_id, m);
                                },
                                .slider => {
                                    if (m.binding == .slider) {
                                        const b = m.binding.slider;
                                        if (ev.key == .left or ev.key == .down) self.setSlider(m, b.value, b.value.* - b.step);
                                        if (ev.key == .right or ev.key == .up) self.setSlider(m, b.value, b.value.* + b.step);
                                    }
                                },
                                else => {},
                            }
                        }
                    }
                },
                .char => {
                    self.key_events.append(self.alloc, ev) catch {};
                    if (self.focus_id != 0) {
                        self.dispatching_id = self.focus_id;
                        if (self.findMeta(self.focus_id)) |m| {
                            if (m.kind == .text_field and m.enabled and m.binding == .text) {
                                self.insertChar(m, ev.char);
                            }
                        }
                    }
                },
            }
        }

        // update per-widget flags
        const hr = self.hoverDelta();
        var it = self.metas.iterator();
        while (it.next()) |entry| {
            const m = entry.value_ptr.*;
            if (self.states.getPtr(entry.key_ptr.*)) |d| {
                const r = m.rect.intersect(m.clip);
                d.hovered = m.enabled and r.contains(self.mouse_x, self.mouse_y);
                d.pressed = m.enabled and self.mouse_down and self.active_id == entry.key_ptr.*;
                d.focused = m.enabled and self.focus_id == entry.key_ptr.*;
                const target: f32 = if (d.hovered) 1.0 else 0.0;
                d.hover_t += (target - d.hover_t) * hr;
            }
        }
        for (self.changed_ids.items) |cid| {
            if (self.states.getPtr(cid)) |d| d.changed = true;
        }
    }

    fn markChanged(self: *Context, id: Id) void {
        for (self.changed_ids.items) |existing| {
            if (existing == id) return;
        }
        self.changed_ids.append(self.alloc, id) catch {};
    }

    fn tabFocus(self: *Context, backwards: bool) void {
        // walk registered focusables in deterministic build order: collect from metas? use last frame's focus_order
        // focus_order was cleared in beginFrame AFTER dispatch, so it still holds previous frame's order
        const list = self.focus_order.items;
        if (list.len == 0) return;
        var cur: ?usize = null;
        for (list, 0..) |fid, i| {
            if (fid == self.focus_id) cur = i;
        }
        if (cur) |ci| {
            const n = list.len;
            self.focus_id = if (backwards) list[(ci + n - 1) % n] else list[(ci + 1) % n];
        } else {
            self.focus_id = list[0];
        }
    }

    fn activateWidget(self: *Context, id: Id, m: Meta) void {
        const d = self.states.getPtr(id) orelse return;
        switch (m.kind) {
            .button => d.clicked = true,
            .toggle, .checkbox => {
                d.clicked = true;
                if (m.binding == .toggle) {
                    m.binding.toggle.* = !m.binding.toggle.*;
                    d.changed = true;
                }
            },
            else => {},
        }
    }

    fn setSlider(self: *Context, m: Meta, ptr: *f32, v: f32) void {
        const next = std.math.clamp(v, m.binding.slider.min, m.binding.slider.max);
        if (ptr.* != next) {
            ptr.* = next;
            self.markChanged(self.dispatching_id);
        }
    }

    fn dragSlider(self: *Context, m: Meta, mx: f32) void {
        if (m.binding != .slider) return;
        const b = m.binding.slider;
        // Match visual track rect: slider label occupies top ~20 logical px and side inset ~7px
        const inset = self.s(if (m.kind == .slider) 7 else 0);
        const r_x = m.rect.x + inset;
        const r_w = @max(1, m.rect.w - inset * 2);
        if (r_w <= 0) return;
        const t = std.math.clamp((mx - r_x) / r_w, 0, 1);
        const raw = b.min + t * (b.max - b.min);
        const stepped = if (b.step > 0) std.math.round(raw / b.step) * b.step else raw;
        b.value.* = std.math.clamp(stepped, b.min, b.max);
        self.markChanged(self.dispatching_id);
    }

    fn placeCaret(self: *Context, id: Id, m: Meta, mx: f32, shift: bool) void {
        if (m.binding != .text) return;
        const tb = m.binding.text;
        const r = m.rect.intersect(m.clip);
        const pad = self.s(8);
        const avail = @max(1, r.w - pad * 2);
        const txt = tb.text();
        const d = self.states.getPtr(id) orelse return;
        const before_w = self.fonts.measure(txt[0..@min(d.cursor, txt.len)], self.s(self.theme.font_md), false);
        const scroll_off: f32 = if (before_w > avail) before_w - avail else 0;
        const target_x = mx - (r.x + pad) + scroll_off;

        var x: f32 = 0;
        var i: usize = 0;
        var best: usize = txt.len;
        while (i < txt.len) {
            const l = std.unicode.utf8ByteSequenceLength(txt[i]) catch 1;
            const end = @min(txt.len, i + l);
            const w = self.fonts.measure(txt[i..end], self.s(self.theme.font_md), false);
            if (target_x <= x + w * 0.5) {
                best = i;
                break;
            }
            x += w;
            i = end;
        }
        d.cursor = best;
        if (!shift) d.anchor = best;
    }

    fn insertChar(self: *Context, m: Meta, cp: u21) void {
        if (cp < 32 or cp == 127) return;
        const tb = m.binding.text;
        if (tb.filter) |f| {
            if (!f(cp)) return;
        }
        const id = self.dispatching_id;
        const d = self.states.getPtr(id) orelse return;
        self.deleteSelection(tb, d);
        var tmp: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(cp, &tmp) catch return;
        if (tb.buf.items.len + n > tb.max_len) return;
        tb.buf.insertSlice(tb.alloc, d.cursor, tmp[0..n]) catch return;
        d.cursor += n;
        d.anchor = d.cursor;
        self.markChanged(id);
    }

    fn deleteSelection(_: *Context, tb: *TextBuffer, d: *State) void {
        if (d.cursor == d.anchor) return;
        const lo = @min(d.cursor, d.anchor);
        const hi = @max(d.cursor, d.anchor);
        const n = hi - lo;
        const end = @min(tb.buf.items.len, hi);
        const start = @min(tb.buf.items.len, lo);
        if (start < end) {
            // shift tail left
            const tail = tb.buf.items.len - end;
            std.mem.copyForwards(u8, tb.buf.items[start .. start + tail], tb.buf.items[end .. end + tail]);
            tb.buf.items.len -= n;
        }
        d.cursor = start;
        d.anchor = start;
        d.changed = true;
    }

    fn handleTextKey(self: *Context, m: Meta, ev: Event) void {
        if (m.binding != .text) return;
        const id = self.dispatching_id;
        const d = self.states.getPtr(id) orelse return;
        const tb = m.binding.text;
        const txt = tb.text();
        switch (ev.key) {
            .backspace => {
                if (d.cursor != d.anchor) {
                    self.deleteSelection(tb, d);
                } else if (d.cursor > 0) {
                    d.anchor = prevBoundary(txt, d.cursor);
                    self.deleteSelection(tb, d);
                }
            },
            .delete => {
                if (d.cursor != d.anchor) {
                    self.deleteSelection(tb, d);
                } else if (d.cursor < txt.len) {
                    d.anchor = nextBoundary(txt, d.cursor);
                    self.deleteSelection(tb, d);
                }
            },
            .left => {
                if (d.cursor != d.anchor and !ev.shift) {
                    d.cursor = @min(d.cursor, d.anchor);
                } else if (d.cursor > 0) {
                    d.cursor = prevBoundary(txt, d.cursor);
                }
                if (!ev.shift) d.anchor = d.cursor;
            },
            .right => {
                if (d.cursor != d.anchor and !ev.shift) {
                    d.cursor = @max(d.cursor, d.anchor);
                } else if (d.cursor < txt.len) {
                    d.cursor = nextBoundary(txt, d.cursor);
                }
                if (!ev.shift) d.anchor = d.cursor;
            },
            .home => {
                d.cursor = 0;
                if (!ev.shift) d.anchor = 0;
            },
            .end => {
                d.cursor = txt.len;
                if (!ev.shift) d.anchor = txt.len;
            },
            .enter => self.focus_id = 0,
            else => {
                if (ev.ctrl) {
                    switch (ev.key) {
                        .a => {
                            d.anchor = 0;
                            d.cursor = txt.len;
                        },
                        .c => {
                            if (d.cursor != d.anchor) {
                                const lo = @min(d.cursor, d.anchor);
                                const hi = @min(txt.len, @max(d.cursor, d.anchor));
                                self.setClipboard(txt[lo..hi]);
                            }
                        },
                        .x => {
                            if (d.cursor != d.anchor) {
                                const lo = @min(d.cursor, d.anchor);
                                const hi = @min(txt.len, @max(d.cursor, d.anchor));
                                self.setClipboard(txt[lo..hi]);
                                self.deleteSelection(tb, d);
                            }
                        },
                        .v => {
                            const clip = self.getClipboard();
                            self.deleteSelection(tb, d);
                            for (clip) |ch| {
                                if (ch < 0x20 or ch == 0x7f) continue;
                                if (tb.filter) |f| {
                                    if (!f(ch)) continue;
                                }
                                if (tb.buf.items.len >= tb.max_len) break;
                                tb.buf.insert(tb.alloc, d.cursor, ch) catch break;
                                d.cursor += 1;
                                d.anchor = d.cursor;
                            }
                            d.changed = true;
                        },
                        else => {},
                    }
                }
            },
        }
    }

    // ================= render =================

    /// Drop every cached glass surface (call when the wallpaper or size changes).
    pub fn invalidateGlass(self: *Context) void {
        self.backdrop_gen +%= 1;
        for (self.glass_cache.items) |*g| self.alloc.free(g.buf);
        self.glass_cache.clearRetainingCapacity();
    }

    inline fn qk(v: f32) u64 {
        return @as(u32, @bitCast(@as(i32, @intFromFloat(@round(v * 64.0)))));
    }

    fn glassKey(
        self: *Context,
        x0: i32, y0: i32, x1: i32, y1: i32,
        radius: f32, blur: f32, elev: f32,
        tint: render.Rgba, border: render.Rgba, shadow: render.Rgba,
        hi: f32, liquid: bool,
    ) u64 {
        var k: u64 = 0xcbf29ce484222325 ^ (self.backdrop_gen *% 0x9e3779b97f4a7c15);
        const vals = [_]u64{
            @as(u32, @bitCast(x0)), @as(u32, @bitCast(y0)),
            @as(u32, @bitCast(x1)), @as(u32, @bitCast(y1)),
            qk(radius), qk(blur), qk(elev), qk(hi),
            (@as(u64, tint.r) << 24) | (@as(u64, tint.g) << 16) | (@as(u64, tint.b) << 8) | tint.a,
            (@as(u64, border.r) << 24) | (@as(u64, border.g) << 16) | (@as(u64, border.b) << 8) | border.a,
            (@as(u64, shadow.r) << 24) | (@as(u64, shadow.g) << 16) | (@as(u64, shadow.b) << 8) | shadow.a,
            @intFromBool(liquid),
        };
        inline for (vals) |v| {
            k = (k ^ v) *% 0x100000001b3;
        }
        return k;
    }

    /// Only a clean full frame whose surface lies completely inside the canvas
    /// and the active clip can be captured or replayed.
    fn glassCacheable(self: *Context, cnv: *Canvas, x0: i32, y0: i32, x1: i32, y1: i32) bool {
        if (!self.full_render) return false;
        if (x0 >= x1 or y0 >= y1) return false;
        if (x0 < 0 or y0 < 0 or x1 > cnv.width or y1 > cnv.height) return false;
        const c = cnv.clip;
        return @as(f32, @floatFromInt(x0)) >= c.x and @as(f32, @floatFromInt(y0)) >= c.y and
            @as(f32, @floatFromInt(x1)) <= c.right() and @as(f32, @floatFromInt(y1)) <= c.bottom();
    }

    fn glassTake(self: *Context, key: u64) ?*GlassCache {
        self.glass_clock +%= 1;
        for (self.glass_cache.items) |*g| {
            if (g.key == key) {
                g.stamp = self.glass_clock;
                return g;
            }
        }
        return null;
    }

    fn glassBlit(self: *Context, cnv: *Canvas, e: *const GlassCache) void {
        _ = self;
        const w: usize = @intCast(e.w);
        const dst_stride: usize = @intCast(cnv.width);
        var y: i32 = 0;
        while (y < e.h) : (y += 1) {
            const d = @as(usize, @intCast(e.y + y)) * dst_stride + @as(usize, @intCast(e.x));
            const srow = @as(usize, @intCast(y)) * w;
            @memcpy(cnv.px[d .. d + w], e.buf[srow .. srow + w]);
        }
    }

    fn glassPut(self: *Context, cnv: *Canvas, key: u64, x0: i32, y0: i32, x1: i32, y1: i32) void {
        const w: usize = @intCast(x1 - x0);
        const h: usize = @intCast(y1 - y0);
        const need = w * h;
        if (need == 0) return;
        // Keep the cache bounded: reuse the least recently used slot.
        var slot: ?*GlassCache = null;
        for (self.glass_cache.items) |*g| {
            if (g.key == key) {
                slot = g;
                break;
            }
        }
        self.glass_clock +%= 1;
        if (slot == null) {
            if (self.glass_cache.items.len >= 24) {
                var oldest: *GlassCache = &self.glass_cache.items[0];
                for (self.glass_cache.items) |*g| {
                    if (g.stamp < oldest.stamp) oldest = g;
                }
                slot = oldest;
            } else {
                self.glass_cache.append(self.alloc, .{
                    .key = key,
                    .x = 0,
                    .y = 0,
                    .w = 0,
                    .h = 0,
                    .stamp = 0,
                    .buf = &.{},
                }) catch return;
                slot = &self.glass_cache.items[self.glass_cache.items.len - 1];
            }
        }
        const e = slot.?;
        if (e.buf.len != need) {
            self.alloc.free(e.buf);
            e.buf = self.alloc.alloc(u32, need) catch {
                e.buf = &.{};
                e.key = 0;
                return;
            };
        }
        e.key = key;
        e.x = x0;
        e.y = y0;
        e.w = @intCast(w);
        e.h = @intCast(h);
        e.stamp = self.glass_clock;
        const dst_stride: usize = @intCast(cnv.width);
        var y: usize = 0;
        while (y < h) : (y += 1) {
            const d = @as(usize, @intCast(y0 + @as(i32, @intCast(y)))) * dst_stride + @as(usize, @intCast(x0));
            @memcpy(e.buf[y * w .. y * w + w], cnv.px[d .. d + w]);
        }
    }

    fn renderNode(self: *Context, cnv: *Canvas, idx: usize, oy: f32) void {
        const node = &self.nodes.items[idx];
        const total_oy = oy + node.visual_offset_y;
        const old_clip = cnv.clip;
        const st = node.style;
        const radius = self.s(st.radius);
        var r = node.rect;
        r.y += total_oy;
        const elev = self.s(if (st.elevation > 0) st.elevation else 12);
        if (st.glass) {
            const tint = st.glass_tint orelse self.theme.glass_tint;
            const gborder = st.glass_border orelse self.theme.glass_border;
            const liquid = st.glass_liquid or self.theme.liquid_glass;
            const gblur = self.s(st.glass_blur);
            const shadowed = st.float or st.elevation > 0 or st.shadow;
            // Padding that the elevation shadow spreads around the surface.
            const spad: f32 = if (shadowed) @min(elev, 40) * 2.9 + 26 else 2;
            // Only the part of the surface that survives clipping ever lands on
            // the canvas, so the cached block is that clipped box: replaying it
            // can never touch pixels this node would not have painted.
            const cx0: i32 = @max(0, @max(@as(i32, @intFromFloat(@floor(r.x - spad))), @as(i32, @intFromFloat(@ceil(cnv.clip.x)))));
            const cy0: i32 = @max(0, @max(@as(i32, @intFromFloat(@floor(r.y - spad))), @as(i32, @intFromFloat(@ceil(cnv.clip.y)))));
            const cx1: i32 = @min(cnv.width, @min(@as(i32, @intFromFloat(@ceil(r.right() + spad))), @as(i32, @intFromFloat(@floor(cnv.clip.right())))));
            const cy1: i32 = @min(cnv.height, @min(@as(i32, @intFromFloat(@ceil(r.bottom() + spad))), @as(i32, @intFromFloat(@floor(cnv.clip.bottom())))));
            var key: u64 = 0;
            if (self.full_render and cx1 > cx0 and cy1 > cy0) {
                key = self.glassKey(cx0, cy0, cx1, cy1, radius, gblur, elev, tint, gborder, self.theme.shadow, st.glass_highlight, liquid);
            }
            const hit: ?*GlassCache = if (key != 0) self.glassTake(key) else null;
            if (hit) |e| {
                self.glassBlit(cnv, e);
            } else {
                if (shadowed) {
                    cnv.elevatedShadow(r, radius, elev, self.theme.shadow);
                }
                if (liquid) {
                    cnv.liquidGlass(r, radius, gblur, tint, gborder, st.glass_highlight, self.blur_scratch.items);
                } else {
                    cnv.frostedGlass(r, radius, gblur, tint, gborder, st.glass_highlight, self.blur_scratch.items);
                }
                if (key != 0) self.glassPut(cnv, key, cx0, cy0, cx1, cy1);
            }
        } else {
            if (st.float or st.elevation > 0) {
                cnv.elevatedShadow(r, radius, elev, self.theme.shadow);
            } else if (st.shadow) {
                cnv.dropShadow(r, radius, self.s(18), self.s(6), render.withAlpha(0x000000, 0.35));
            }
            if (st.bg) |bg| cnv.fillRoundRect(r, radius, bg);
            if (st.gloss > 0) cnv.glossSheen(r, radius, st.gloss);
            if (st.border) |bc| {
                cnv.strokeRoundRect(r, radius, self.s(st.border_width), render.withAlpha(bc, 1.0));
            }
        }
        const hov = if (idx < self.node_hover.items.len) self.node_hover.items[idx] else 0;
        if (st.glow) |gc| {
            if (hov > 0.01) {
                cnv.strokeRoundRect(r.inset(-self.s(1), -self.s(1)), radius + self.s(1), self.s(1.5), render.withAlpha(gc, hov * 0.6));
            }
        }
        var clip = node.clip_rect;
        clip.y += total_oy;
        cnv.setClip(clip.intersect(old_clip));
        for (node.cmds.items) |cmd| self.execCmd(cnv, cmd, r);
        if (node.visual) |v| self.paintVisual(cnv, v, node, total_oy);
        var c = node.first_child;
        while (c) |ci| : (c = self.nodes.items[ci].next_sibling) {
            self.renderNode(cnv, ci, total_oy);
        }
        cnv.setClip(old_clip);
    }

    fn execCmd(self: *Context, cnv: *Canvas, cmd: PaintCmd, node_rect: Rect) void {
        switch (cmd) {
            .rect => |c| cnv.fillRoundRect(c.r, c.radius, c.col),
            .border => |c| cnv.strokeRoundRect(c.r, c.radius, c.width, render.withAlpha(c.col, 1.0)),
            .gradient => |c| cnv.fillLinearGradient(c.r, c.radius, c.top, c.bottom),
            .shadow => |c| cnv.dropShadow(c.r, c.radius, c.blur, c.oy, c.col),
            .glass => |c| if (c.liquid)
                cnv.liquidGlass(c.r, c.radius, c.blur, c.tint, c.border, c.highlight, self.blur_scratch.items)
            else
                cnv.frostedGlass(c.r, c.radius, c.blur, c.tint, c.border, c.highlight, self.blur_scratch.items),
            .sheen => |c| cnv.glossSheen(c.r, c.radius, c.strength),
            .elevation => |c| cnv.elevatedShadow(c.r, c.radius, c.amount, c.col),
            .circle => |c| cnv.fillCircle(c.cx, c.cy, c.r, c.col),
            .line => |c| cnv.strokeLine(c.x0, c.y0, c.x1, c.y1, c.width, c.col),
            .text => |c| _ = self.fonts.draw(cnv, c.x, c.y, c.s, c.size, c.col, c.bold),
            .widget_bg => {},
            .custom_draw => |cd| cd.draw(cnv, self, node_rect, cd.user),
        }
    }

    fn paintVisual(self: *Context, cnv: *Canvas, v: WidgetVisual, node: *const Node, oy: f32) void {
        const t = self.theme;
        var r = node.rect;
        r.y += oy;
        const sc = self.scale;
        switch (v) {
            .button => |b| {
                var bg: ?Color = null;
                var fg: Color = t.text_secondary;
                var glow: ?Color = null;
                switch (b.kind) {
                    .normal => {
                        if (!b.enabled) {
                            fg = t.text_muted;
                        } else if (b.wd.pressed) {
                            bg = render.mixColor(t.bg, t.accent, 0.24);
                            fg = t.text;
                        } else if (b.wd.hover_t > 0.005) {
                            const ht = b.wd.hover_t;
                            bg = render.mixColor(t.bg, t.accent, 0.04 + 0.14 * ht);
                            fg = render.mixColor(t.text_secondary, t.text, ht);
                            glow = t.accent;
                        }
                    },
                    .accent => {
                        bg = if (!b.enabled) render.mixColor(t.bg, t.accent, 0.2) else if (b.wd.pressed) t.accent_pressed else if (b.wd.hovered) t.accent_hover else t.accent;
                        fg = 0xffffff;
                        glow = t.accent_hover;
                    },
                    .danger => {
                        bg = t.danger;
                        fg = 0xffffff;
                        if (b.wd.pressed) fg = 0xf0f0f0;
                        glow = t.danger;
                    },
                    .ghost => {
                        if (b.enabled and b.wd.hover_t > 0.005) bg = render.mixColor(t.bg, t.accent, 0.14 * b.wd.hover_t);
                        fg = if (b.wd.hover_t > 0.5 and b.enabled) t.text else t.text_secondary;
                        glow = t.accent;
                    },
                }
                const ht = if (b.enabled) b.wd.hover_t else 0;
                const rad = self.s(t.radius_sm);
                var br = r;
                br.y -= self.s(2.0) * ht;
                if (ht > 0.005 and !b.wd.pressed) {
                    cnv.elevatedShadow(br, rad, self.s(2 + 6 * ht), render.withAlpha(glow orelse t.accent, 0.22 * ht));
                }
                if (bg) |c| {
                    cnv.fillRoundRect(br, rad, c);
                    cnv.glossSheen(br, rad, 0.22 + 0.48 * ht);
                } else if (ht > 0.005) {
                    cnv.blendRoundRect(br, rad, render.withAlpha(0xffffff, 0.035 * ht));
                }
                const bcol = if (b.wd.pressed) t.accent else if (ht > 0.005) render.mixColor(t.border, glow orelse t.accent, 0.34 * ht) else t.border;
                cnv.strokeRoundRect(br, rad, 1.0, render.withAlpha(bcol, 0.30 + 0.30 * ht));
                if (glow) |gc| {
                    if (ht > 0.005) {
                        cnv.strokeRoundRect(br.inset(-self.s(0.75), -self.s(0.75)), rad + self.s(0.75), self.s(1.2), render.withAlpha(gc, 0.42 * ht));
                    }
                }
                _ = self.fonts.drawCentered(cnv, br, b.label, self.s(t.font_md), fg, b.kind == .accent);
            },
            .icon_button => |ib| {
                var bg: Color = t.elevated; // milk chip on the glass
                var fg: Color = t.text;
                var glow: Color = t.accent_hover;
                switch (ib.kind) {
                    .accent => {
                        bg = if (ib.wd.pressed) t.accent_pressed else if (ib.wd.hovered) t.accent_hover else t.accent;
                        fg = 0xffffff;
                    },
                    .normal => {
                        if (ib.wd.pressed) bg = t.field else if (ib.wd.hovered) bg = t.panel;
                        glow = t.accent;
                    },
                    .danger => { bg = t.danger; fg = 0xffffff; glow = t.danger; },
                    .ghost => { bg = if (ib.wd.hovered) t.panel else t.field; glow = t.accent; },
                }
                const ht = ib.wd.hover_t;
                const rad = self.s(t.radius_sm);
                var ir = r;
                ir.y -= self.s(2.5) * ht;
                if (ht > 0.005 and !ib.wd.pressed) {
                    cnv.elevatedShadow(ir, rad, self.s(3 + 7 * ht), render.withAlpha(glow, 0.24 * ht));
                }
                cnv.fillRoundRect(ir, rad, bg);
                cnv.glossSheen(ir, rad, 0.28 + 0.55 * ht);
                cnv.strokeRoundRect(ir, rad, 1.0, render.withAlpha(render.mixColor(t.border, glow, 0.32 * ht), 0.26 + 0.34 * ht));
                if (ht > 0.005) {
                    cnv.strokeRoundRect(ir.inset(-self.s(0.75), -self.s(0.75)), rad + self.s(0.75), self.s(1.2), render.withAlpha(glow, 0.4 * ht));
                }
                const cx = ir.centerX();
                const cy = ir.centerY();
                const u = self.s(1.0);
                switch (ib.icon) {
                    .play => {
                        // Right-pointing play triangle
                        cnv.fillTriangle(
                            .{ .x = cx - 6 * u, .y = cy - 9 * u },
                            .{ .x = cx - 6 * u, .y = cy + 9 * u },
                            .{ .x = cx + 9 * u, .y = cy },
                            fg,
                        );
                    },
                    .pause => {
                        cnv.fillRect(Rect.init(cx - 7 * u, cy - 9 * u, 5 * u, 18 * u), fg);
                        cnv.fillRect(Rect.init(cx + 2 * u, cy - 9 * u, 5 * u, 18 * u), fg);
                    },
                    .stop => {
                        cnv.fillRoundRect(Rect.init(cx - 8 * u, cy - 8 * u, 16 * u, 16 * u), self.s(2), fg);
                    },
                    .rewind => {
                        // Bar + left-pointing triangle (jump to start)
                        cnv.fillRect(Rect.init(cx - 10 * u, cy - 9 * u, 3 * u, 18 * u), fg);
                        cnv.fillTriangle(
                            .{ .x = cx + 8 * u, .y = cy - 9 * u },
                            .{ .x = cx + 8 * u, .y = cy + 9 * u },
                            .{ .x = cx - 6 * u, .y = cy },
                            fg,
                        );
                    },
                    .loop => {
                        cnv.strokeRoundRect(Rect.init(cx - 10 * u, cy - 7 * u, 20 * u, 14 * u), 6 * u, 2 * u, render.withAlpha(fg, 1.0));
                        cnv.fillTriangle(
                            .{ .x = cx + 6 * u, .y = cy - 11 * u },
                            .{ .x = cx + 12 * u, .y = cy - 7 * u },
                            .{ .x = cx + 5 * u, .y = cy - 3 * u },
                            fg,
                        );
                    },
                }
            },
            .toggle => |tg| {
                const pill_w = self.s(36);
                const pill_h = self.s(20);
                const px = r.x;
                const py = r.y + (r.h - pill_h) * 0.5;
                const pill_r = Rect.init(px, py, pill_w, pill_h);
                const on = tg.value;
                const ht = tg.wd.hover_t;
                const bg: Color = if (!on) render.mixColor(t.border_strong, t.accent, 0.22 * ht) else if (tg.wd.hovered) t.accent_hover else t.accent;
                if (ht > 0.005) cnv.dropShadow(pill_r, pill_h * 0.5, self.s(4 + 4 * ht), self.s(1), render.withAlpha(if (on) t.accent else 0x000000, 0.28 * ht));
                cnv.fillRoundRect(pill_r, pill_h * 0.5, bg);
                cnv.glossSheen(pill_r, pill_h * 0.5, 0.45 + 0.45 * ht);
                const knob_r = pill_h - self.s(4);
                const kx = if (on) px + pill_w - knob_r - self.s(2) else px + self.s(2);
                cnv.dropShadow(Rect.init(kx, py + self.s(2), knob_r, knob_r), knob_r * 0.5, self.s(2.5), self.s(1), render.withAlpha(0x000000, 0.45));
                cnv.fillCircle(kx + knob_r * 0.5, py + pill_h * 0.5, knob_r * 0.5, render.withAlpha(0xffffff, 1.0));
                if (tg.label.len > 0) {
                    _ = self.fonts.draw(cnv, px + pill_w + self.s(8), r.y + (r.h - self.fonts.lineHeight(self.s(t.font_md), false)) * 0.5, tg.label, self.s(t.font_md), t.text, false);
                }
            },
            .checkbox => |cb| {
                const box = self.s(18);
                const bx = r.x;
                const by = r.y + (r.h - box) * 0.5;
                const br = Rect.init(bx, by, box, box);
                const rad = self.s(4);
                const ht = cb.wd.hover_t;
                if (ht > 0.005) cnv.elevatedShadow(br, rad, self.s(2 + 4 * ht), render.withAlpha(t.accent, 0.26 * ht));
                cnv.fillRoundRect(br, rad, if (cb.value) t.accent else t.field);
                cnv.glossSheen(br, rad, 0.25 + 0.4 * ht);
                cnv.strokeRoundRect(br, rad, 1.2, render.withAlpha(render.mixColor(if (cb.value) t.accent else t.border_strong, t.accent, 0.4 * ht), 0.45 + 0.35 * ht));
                if (cb.value) {
                    const cx = br.centerX();
                    const cy = br.centerY();
                    cnv.strokeLine(cx - self.s(4), cy, cx - self.s(1), cy + self.s(3.5), self.s(2), render.withAlpha(0xffffff, 1));
                    cnv.strokeLine(cx - self.s(1), cy + self.s(3.5), cx + self.s(4.5), cy - self.s(3), self.s(2), render.withAlpha(0xffffff, 1));
                }
                if (cb.label.len > 0) {
                    _ = self.fonts.draw(cnv, bx + box + self.s(8), r.y + (r.h - self.fonts.lineHeight(self.s(t.font_md), false)) * 0.5, cb.label, self.s(t.font_md), t.text, false);
                }
            },
            .slider => |sl| {
                var top_y = r.y;
                if (sl.label.len > 0) {
                    _ = self.fonts.draw(cnv, r.x, r.y, sl.label, self.s(t.font_sm), t.text_secondary, false);
                    if (sl.show_value) {
                        var buf: [32]u8 = undefined;
                        const vs = if (sl.step >= 1)
                            std.fmt.bufPrint(&buf, "{d:.0}", .{sl.value}) catch ""
                        else
                            std.fmt.bufPrint(&buf, "{d:.2}", .{sl.value}) catch "";
                        const vw = self.fonts.measure(vs, self.s(t.font_sm), false);
                        _ = self.fonts.draw(cnv, r.right() - vw, r.y, vs, self.s(t.font_sm), t.text, false);
                    }
                    top_y += self.s(20);
                }
                const inset = self.s(7);
                const track_h = self.s(4);
                const ty = top_y + self.s(7) - track_h * 0.5;
                const track = Rect.init(r.x + inset, ty, r.w - inset * 2, track_h);
                cnv.fillRoundRect(track, track_h * 0.5, t.field);
                cnv.strokeRoundRect(track, track_h * 0.5, 1.0, render.withAlpha(t.border, 0.35));
                const ratio: f32 = if (sl.max > sl.min) std.math.clamp((sl.value - sl.min) / (sl.max - sl.min), 0, 1) else 0;
                const fill_w = (r.w - inset * 2) * ratio;
                if (fill_w > 1) {
                    const fill = Rect.init(r.x + inset, ty, fill_w, track_h);
                    cnv.fillRoundRect(fill, track_h * 0.5, t.accent);
                    cnv.blendLinearGradient(fill, track_h * 0.5, render.withAlpha(0xffffff, 0.25), render.withAlpha(0xffffff, 0));
                }
                const knob_x = r.x + inset + fill_w;
                const ht = sl.wd.hover_t;
                const knob_r = self.s(6 + 1.5 * ht);
                cnv.dropShadow(Rect.init(knob_x - knob_r, ty + track_h * 0.5 - knob_r, knob_r * 2, knob_r * 2), knob_r, self.s(3 + 3 * ht), self.s(1.2), render.withAlpha(if (sl.wd.hovered) t.accent else 0x000000, 0.4));
                cnv.fillCircle(knob_x, ty + track_h * 0.5, knob_r, render.withAlpha(if (sl.wd.pressed) t.accent_hover else 0xffffff, 1));
            },
            .text_field => |tf| {
                const rad = self.s(t.radius_sm);
                cnv.fillRoundRect(r, rad, t.field);
                cnv.glossSheen(r, rad, 0.18 + 0.22 * tf.wd.hover_t);
                const bcol: Color = if (tf.wd.focused) t.accent else if (tf.wd.hovered) render.mixColor(t.border_strong, t.accent, 0.45) else t.border;
                cnv.strokeRoundRect(r, rad, if (tf.wd.focused) 1.2 else 1.0, render.withAlpha(bcol, if (tf.wd.focused) 0.95 else 0.55));
                if (tf.wd.focused) {
                    cnv.strokeRoundRect(r.inset(-self.s(2), -self.s(2)), rad + self.s(2), 1, render.withAlpha(t.accent, 0.28));
                } else if (tf.wd.hover_t > 0.005) {
                    cnv.strokeRoundRect(r.inset(-self.s(1), -self.s(1)), rad + self.s(1), 1, render.withAlpha(t.accent, 0.22 * tf.wd.hover_t));
                }
                const pad = self.s(9);
                const inner_r = Rect.init(r.x + pad, r.y, @max(0, r.w - pad * 2), r.h);
                const old_c = cnv.clip;
                cnv.setClip(inner_r.intersect(old_c));

                const size = self.s(t.font_md);
                const txt = tf.buffer.text();
                const lh = self.fonts.lineHeight(size, false);
                const ty = r.y + (r.h - lh) * 0.5;

                const cursor_clamped = @min(tf.cursor, txt.len);
                const before_w = self.fonts.measure(txt[0..cursor_clamped], size, false);
                const avail = inner_r.w;
                var scroll_x: f32 = 0;
                if (before_w > avail) scroll_x = before_w - avail;

                if (txt.len == 0) {
                    if (tf.placeholder.len > 0) _ = self.fonts.draw(cnv, inner_r.x, ty, tf.placeholder, size, t.text_muted, false);
                } else {
                    // selection highlight
                    if (tf.wd.focused and tf.anchor != cursor_clamped) {
                        const a = @min(tf.anchor, cursor_clamped);
                        const z = @min(@max(tf.anchor, cursor_clamped), txt.len);
                        const ax = inner_r.x + self.fonts.measure(txt[0..a], size, false) - scroll_x;
                        const zx = inner_r.x + self.fonts.measure(txt[0..z], size, false) - scroll_x;
                        cnv.blendRoundRect(Rect.init(ax, r.y + self.s(5), @max(1, zx - ax), r.h - self.s(10)), self.s(2), render.withAlpha(t.accent, 0.38));
                    }
                    _ = self.fonts.draw(cnv, inner_r.x - scroll_x, ty, txt, size, t.text, false);
                }

                // caret
                if (tf.wd.focused and (self.time_ms / 500) % 2 == 0) {
                    const cx = inner_r.x + before_w - scroll_x;
                    cnv.fillRect(Rect.init(cx, r.y + self.s(7), self.s(1.5), r.h - self.s(14)), t.accent);
                }
                cnv.setClip(old_c);
            },
            .progress => |pg| {
                const bar_h = @min(r.h, self.s(6));
                const by = r.y + (r.h - bar_h) * 0.5;
                const bar = Rect.init(r.x, by, r.w, bar_h);
                cnv.fillRoundRect(bar, bar_h * 0.5, t.border);
                const ratio = if (pg.max > 0) std.math.clamp(pg.value / pg.max, 0, 1) else 0;
                if (ratio > 0) {
                    const fill = Rect.init(r.x, by, r.w * ratio, bar_h);
                    cnv.fillRoundRect(fill, bar_h * 0.5, t.accent);
                    cnv.blendLinearGradient(fill, bar_h * 0.5, render.withAlpha(0xffffff, 0.32), render.withAlpha(0xffffff, 0));
                }
            },
            .separator => |sp| {
                if (sp.vertical) {
                    cnv.fillRect(Rect.init(r.x + r.w * 0.5, r.y, 1, r.h), t.border);
                } else {
                    cnv.fillRect(Rect.init(r.x, r.y, r.w, 1), t.border);
                }
            },
            .label => |l| {
                const col = l.col orelse t.text;
                const lh = self.fonts.lineHeight(self.s(l.size), l.bold);
                _ = self.fonts.draw(cnv, r.x, r.y + (r.h - lh) * 0.5, l.text, self.s(l.size), col, l.bold);
            },
            .mono_label => |l| {
                const lh = self.fonts.lineHeight(self.s(l.size), false);
                _ = self.fonts.drawMono(cnv, r.x, r.y + (r.h - lh) * 0.5, l.text, self.s(l.size), l.col);
            },
            .panel => |p| {
                if (p.title.len > 0) {
                    const pad = self.s(12);
                    _ = self.fonts.draw(cnv, r.x + pad, r.y + self.s(9), p.title, self.s(t.font_md), t.text, true);
                    cnv.fillRect(Rect.init(r.x + 1, r.y + self.s(32), @max(0, r.w - 2), 1), t.border);
                }
            },
        }
        _ = sc;
    }
};

fn prevBoundary(s: []const u8, from: usize) usize {
    if (from == 0) return 0;
    var i = from - 1;
    while (i > 0 and (s[i] & 0xC0) == 0x80) i -= 1;
    return i;
}

fn nextBoundary(s: []const u8, from: usize) usize {
    if (from >= s.len) return s.len;
    var i = from + 1;
    while (i < s.len and (s[i] & 0xC0) == 0x80) i += 1;
    return i;
}
