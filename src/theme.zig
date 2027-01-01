//! Theme tokens: all colors, radii, spacing and typography come from here so a
//! single edit restyles every widget at once.
//!
//! CPUI has **one** designed look (Liquid Glass over a wallpaper backdrop).
//! There is no light/dark switch any more: keep the material consistent and
//! let per-surface `glass_tint` / `bg` overrides do the rest.
const render = @import("render.zig");
const Color = render.Color;
const rgb = render.rgb;

pub const Theme = struct {
    // surfaces
    bg: Color = rgb(0xe9, 0xed, 0xf4),
    panel: Color = rgb(0xf3, 0xf5, 0xfa),
    elevated: Color = rgb(0xfc, 0xfd, 0xff),
    field: Color = rgb(0xea, 0xee, 0xf6),

    // borders & text
    border: Color = rgb(0xd6, 0xdb, 0xe5),
    border_strong: Color = rgb(0xc2, 0xc9, 0xd6),
    text: Color = rgb(0x1b, 0x22, 0x33),
    text_secondary: Color = rgb(0x3d, 0x47, 0x5c),
    text_muted: Color = rgb(0x6d, 0x77, 0x8b),

    // frosted glass / elevation tokens: a milky, near-white film that keeps the
    // backdrop readable as a soft low-frequency wash instead of tinting it dark.
    glass_tint: render.Rgba = render.rgba(0xf9, 0xfa, 0xfe, 0xe2),
    glass_border: render.Rgba = render.rgba(0xff, 0xff, 0xff, 0x4a),
    glass_highlight: f32 = 1.0,
    shadow: render.Rgba = render.rgba(0x10, 0x18, 0x2c, 0x2e),
    /// Render glass surfaces with the liquid-glass material (lens bevel +
    /// adaptive pour + wrapping specular) instead of the flat frosted film.
    liquid_glass: bool = true,

    // semantic colors (Apple system palette)
    accent: Color = rgb(0x0a, 0x84, 0xff),
    accent_hover: Color = rgb(0x40, 0x9c, 0xff),
    accent_pressed: Color = rgb(0x00, 0x5f, 0xd6),
    success: Color = rgb(0x30, 0xd1, 0x58),
    danger: Color = rgb(0xff, 0x45, 0x3a),
    warning: Color = rgb(0xff, 0x9f, 0x0a),

    // geometry (logical px before UI scale)
    radius_sm: f32 = 10,
    radius_md: f32 = 13,
    radius_lg: f32 = 18,

    // typography
    font_sm: f32 = 12,
    font_md: f32 = 13,
    font_lg: f32 = 15,
    font_xl: f32 = 20,

    // control metrics
    control_h: f32 = 30,
    button_h: f32 = 30,
};
