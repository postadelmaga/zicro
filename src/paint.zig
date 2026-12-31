//! # zicro.paint — the software canvas
//!
//! Everything zicro puts on screen is drawn here, on the CPU, into a premultiplied
//! ARGB8888 buffer (the wl_shm wire format). The window chrome is analytic: a rounded
//! rectangle is a signed-distance function, the drop shadow is a smooth falloff of the
//! same SDF, anti-aliasing falls out of the distance for free. No textures, no GPU —
//! a decorated frame is just math over pixels.

const std = @import("std");
const builtin = @import("builtin");
pub const text = @import("text.zig");

/// Text drawing options: pixel size, style (face) and color.
pub const TextOpts = struct {
    size: u16 = 14,
    style: text.Style = .regular,
    color: Color = .{ .r = 1, .g = 1, .b = 1, .a = 1 },
};

/// A straight (non-premultiplied) color; premultiplication happens at draw time.
pub const Color = struct {
    r: f32,
    g: f32,
    b: f32,
    a: f32,

    pub fn rgba(r: u8, g: u8, b: u8, a: f32) Color {
        return .{
            .r = @as(f32, @floatFromInt(r)) / 255.0,
            .g = @as(f32, @floatFromInt(g)) / 255.0,
            .b = @as(f32, @floatFromInt(b)) / 255.0,
            .a = a,
        };
    }

    /// Component-wise linear blend `a→b` (all four channels). The one place color lerping
    /// lives — the widget toolkit and every demo share it instead of re-rolling their own.
    pub fn lerp(a: Color, b: Color, t: f32) Color {
        return .{ .r = a.r + (b.r - a.r) * t, .g = a.g + (b.g - a.g) * t, .b = a.b + (b.b - a.b) * t, .a = a.a + (b.a - a.a) * t };
    }

    /// Tint toward white (`amt > 0`) or black (`amt < 0`), alpha preserved — the sheen/hover
    /// lightening the widgets and demos use.
    pub fn shade(c: Color, amt: f32) Color {
        if (amt >= 0) return .{ .r = c.r + (1 - c.r) * amt, .g = c.g + (1 - c.g) * amt, .b = c.b + (1 - c.b) * amt, .a = c.a };
        const k = -amt;
        return .{ .r = c.r * (1 - k), .g = c.g * (1 - k), .b = c.b * (1 - k), .a = c.a };
    }

    /// The same color at a different alpha.
    pub fn withAlpha(c: Color, a: f32) Color {
        return .{ .r = c.r, .g = c.g, .b = c.b, .a = a };
    }
};

/// Reciprocal-alpha table for un-premultiplication: `recip[a] ≈ 255·65536/a` (a=0 → 0), so
/// `premul·recip[a] >> 16` recovers the straight channel with a multiply+shift instead of a
/// per-pixel divide. See [`premulToStraightRgba`].
const unpremul_recip: [256]u32 = blk: {
    var t: [256]u32 = undefined;
    t[0] = 0;
    var a: usize = 1;
    while (a < 256) : (a += 1) t[a] = @intCast((255 * 65536 + a / 2) / a);
    break :blk t;
};

/// Convert a premultiplied-ARGB8888 buffer (`0xAARRGGBB`) to straight RGBA8888 bytes
/// (`R,G,B,A` in memory — exactly a browser `ImageData`). Un-multiplies via the reciprocal
/// LUT (no per-pixel divide). The shared present-conversion for any backend that composes
/// in premultiplied ARGB (the analytic chrome/glyph path) but presents straight RGBA.
pub fn premulToStraightRgba(src: []const u32, dst: []u32) void {
    const n = @min(src.len, dst.len);
    const vec_len = 4;
    var i: usize = 0;
    while (i + vec_len <= n) : (i += vec_len) {
        const p_vec: @Vector(4, u32) = src[i..][0..4].*;
        const a_vec = (p_vec >> @as(@Vector(4, u5), @splat(24))) & @as(@Vector(4, u32), @splat(0xff));

        // Trivial transparent block fast-path
        if (@reduce(.And, a_vec == @as(@Vector(4, u32), @splat(0)))) {
            dst[i..][0..4].* = @splat(0);
            continue;
        }

        // Trivial opaque block fast-path (R <-> B byte swap)
        if (@reduce(.And, a_vec == @as(@Vector(4, u32), @splat(255)))) {
            const r = (p_vec >> @as(@Vector(4, u5), @splat(16))) & @as(@Vector(4, u32), @splat(0xff));
            const g = p_vec & @as(@Vector(4, u32), @splat(0x0000ff00));
            const b = (p_vec & @as(@Vector(4, u32), @splat(0xff))) << @as(@Vector(4, u5), @splat(16));
            const a = @as(@Vector(4, u32), @splat(0xff000000));
            dst[i..][0..4].* = a | b | g | r;
            continue;
        }

        // General SIMD path per lane
        const a_arr: [4]u32 = a_vec;
        const m_vec: @Vector(4, u32) = .{
            unpremul_recip[a_arr[0]],
            unpremul_recip[a_arr[1]],
            unpremul_recip[a_arr[2]],
            unpremul_recip[a_arr[3]],
        };

        const r_in = (p_vec >> @as(@Vector(4, u5), @splat(16))) & @as(@Vector(4, u32), @splat(0xff));
        const g_in = (p_vec >> @as(@Vector(4, u5), @splat(8))) & @as(@Vector(4, u32), @splat(0xff));
        const b_in = p_vec & @as(@Vector(4, u32), @splat(0xff));

        const sr_v: @Vector(4, u32) = @min(@as(@Vector(4, u32), @splat(255)), (r_in * m_vec) >> @as(@Vector(4, u5), @splat(16)));
        const sg_v: @Vector(4, u32) = @min(@as(@Vector(4, u32), @splat(255)), (g_in * m_vec) >> @as(@Vector(4, u5), @splat(16)));
        const sb_v: @Vector(4, u32) = @min(@as(@Vector(4, u32), @splat(255)), (b_in * m_vec) >> @as(@Vector(4, u5), @splat(16)));

        const is_zero = a_vec == @as(@Vector(4, u32), @splat(0));
        const res_a = a_vec << @as(@Vector(4, u5), @splat(24));
        const res_b = sb_v << @as(@Vector(4, u5), @splat(16));
        const res_g = sg_v << @as(@Vector(4, u5), @splat(8));
        const res_r = sr_v;

        const out_vec = res_a | res_b | res_g | res_r;
        dst[i..][0..4].* = @select(u32, is_zero, @as(@Vector(4, u32), @splat(0)), out_vec);
    }

    // Scalar tail loop for remaining pixels
    while (i < n) : (i += 1) {
        const p = src[i];
        const a: u32 = (p >> 24) & 0xff;
        if (a == 0) {
            dst[i] = 0;
            continue;
        }
        if (a == 255) {
            dst[i] = (@as(u32, 255) << 24) | ((p & 0xff) << @as(u5, 16)) | (p & 0x0000ff00) | ((p >> 16) & 0xff);
            continue;
        }
        const m = unpremul_recip[a];
        const sr: u32 = @min(@as(u32, 255), (((p >> 16) & 0xff) * m) >> 16);
        const sg: u32 = @min(@as(u32, 255), (((p >> 8) & 0xff) * m) >> 16);
        const sb: u32 = @min(@as(u32, 255), ((p & 0xff) * m) >> 16);
        dst[i] = (a << @as(u5, 24)) | (sb << @as(u5, 16)) | (sg << @as(u5, 8)) | sr;
    }
}

/// Per-corner radii for a rounded rectangle, in screen space (y grows downward), so
/// `nw` is the top-left corner and `sw` the bottom-left. This is the shape the GPU
/// instanced-quad path wants too: one struct, four radii, drives rect (all 0), circle
/// (all = half the shorter side), pill, tab (top two only), or the window panel.
pub const Corners = struct {
    nw: f32 = 0,
    ne: f32 = 0,
    se: f32 = 0,
    sw: f32 = 0,

    /// The same radius on every corner (the plain rounded rect).
    pub fn all(r: f32) Corners {
        return .{ .nw = r, .ne = r, .se = r, .sw = r };
    }
    /// Round only the top two corners (tabs, sheet headers).
    pub fn top(r: f32) Corners {
        return .{ .nw = r, .ne = r, .se = 0, .sw = 0 };
    }
    /// Round only the bottom two corners.
    pub fn bottom(r: f32) Corners {
        return .{ .nw = 0, .ne = 0, .se = r, .sw = r };
    }
};

/// Signed distance from `(px,py)` to a rounded rectangle with independent corner radii:
/// negative inside. The active radius is picked by the quadrant the point falls in
/// (relative to the rect centre), then clamped to the box's half-extent so an oversized
/// radius degrades to a capsule/circle instead of inverting the field.
pub fn roundedRectSdfPerCorner(px: f32, py: f32, x: f32, y: f32, w: f32, h: f32, c: Corners) f32 {
    const hw = w / 2.0;
    const hh = h / 2.0;
    const cx = x + hw;
    const cy = y + hh;
    const dx = px - cx;
    const dy = py - cy;
    // Quadrant select: right half → ne/se, left half → nw/sw; then bottom vs top by dy.
    const r_unclamped = if (dx > 0.0)
        (if (dy > 0.0) c.se else c.ne)
    else
        (if (dy > 0.0) c.sw else c.nw);
    const r = @min(r_unclamped, @min(hw, hh));
    const qx = @abs(dx) - (hw - r);
    const qy = @abs(dy) - (hh - r);
    const ox = @max(qx, 0.0);
    const oy = @max(qy, 0.0);
    return @sqrt(ox * ox + oy * oy) + @min(@max(qx, qy), 0.0) - r;
}

/// Signed distance from point `(px, py)` to a rounded rectangle: negative inside.
/// Thin wrapper over [`roundedRectSdfPerCorner`] with one radius on every corner.
pub fn roundedRectSdf(px: f32, py: f32, x: f32, y: f32, w: f32, h: f32, radius: f32) f32 {
    return roundedRectSdfPerCorner(px, py, x, y, w, h, Corners.all(radius));
}

/// Signed distance from `(px,py)` to the line segment `a`→`b`: the capsule/stadium
/// distance (zero on the segment's spine, growing outward). Feeds thin strokes — the
/// close ✕ and the minimize – are just two/one of these.
pub fn segmentSdf(px: f32, py: f32, ax: f32, ay: f32, bx: f32, by: f32) f32 {
    const pax = px - ax;
    const pay = py - ay;
    const bax = bx - ax;
    const bay = by - ay;
    const len2 = bax * bax + bay * bay;
    const h = if (len2 > 0.0) std.math.clamp((pax * bax + pay * bay) / len2, 0.0, 1.0) else 0.0;
    const dx = pax - bax * h;
    const dy = pay - bay * h;
    return @sqrt(dx * dx + dy * dy);
}

fn smoothstep(edge0: f32, edge1: f32, x: f32) f32 {
    // Degenerate edges would divide by zero (NaN); step instead — same guard as anim.smoothstep.
    if (edge1 == edge0) return if (x < edge0) 0.0 else 1.0;
    const t = std.math.clamp((x - edge0) / (edge1 - edge0), 0.0, 1.0);
    return t * t * (3.0 - 2.0 * t);
}

/// Pixel coverage of an SDF: full at d <= -0.5, zero at d >= 0.5.
pub fn coverage(d: f32) f32 {
    return std.math.clamp(0.5 - d, 0.0, 1.0);
}

/// sRGB (0..1) → linear light (0..1). Needed to blend glyph antialiasing in
/// linear space (typographic rendering): blending coverage directly in sRGB
/// thins and dirties text edges, especially on a dark background.
/// Pub: apps with their own text rasterizer (e.g. zuer's document layout)
/// reuse EXACTLY these curves, so the typographic rendering is identical by
/// construction everywhere.
pub fn srgbToLinear(u: f32) f32 {
    return if (u <= 0.04045) u / 12.92 else std.math.pow(f32, (u + 0.055) / 1.055, 2.4);
}

/// Linear light (0..1) → sRGB (0..1).
pub fn linearToSrgb(u: f32) f32 {
    const x = std.math.clamp(u, 0.0, 1.0);
    return if (x <= 0.0031308) x * 12.92 else 1.055 * std.math.pow(f32, x, 1.0 / 2.4) - 0.055;
}

/// macOS-style "font smoothing": lifts mid coverage to slightly fatten the
/// strokes (macOS renders text fuller and softer than raw grayscale). Exponent
/// < 1 → fuller.
pub fn smoothCoverage(a: f32) f32 {
    return std.math.pow(f32, std.math.clamp(a, 0.0, 1.0), 0.72);
}

/// [`smoothCoverage`] tabulated over every u8 coverage value: glyph blitting reads
/// coverage as a byte, so the table is exact (no interpolation) and replaces a `pow`
/// per pixel with a load.
pub const smooth_coverage_lut: [256]f32 = blk: {
    @setEvalBranchQuota(2_000_000);
    var t: [256]f32 = undefined;
    for (&t, 0..) |*v, i| v.* = smoothCoverage(@as(f32, @floatFromInt(i)) / 255.0);
    break :blk t;
};

/// LUT sRGB byte (0..255) → linear light (0..1), for apps' byte-oriented
/// blending loops (a load instead of a `pow` per channel).
pub const srgb_byte_to_linear: [256]f32 = blk: {
    @setEvalBranchQuota(20_000);
    var t: [256]f32 = undefined;
    for (&t, 0..) |*v, i| {
        const u = @as(f64, @floatFromInt(i)) / 255.0;
        v.* = @floatCast(if (u <= 0.04045) u / 12.92 else std.math.pow(f64, (u + 0.055) / 1.055, 2.4));
    }
    break :blk t;
};

/// LUT linear (0..1) → sRGB byte, indexed by `round(x*4095)`. With 4096
/// samples the quantization error stays within ~half an LSB even in the
/// steepest part of the curve (the linear one near zero).
pub const linear_to_srgb_byte: [4096]u8 = blk: {
    @setEvalBranchQuota(2_000_000);
    var t: [4096]u8 = undefined;
    for (&t, 0..) |*v, i| {
        const u = @as(f64, @floatFromInt(i)) / 4095.0;
        const s = if (u <= 0.0031308) u * 12.92 else 1.055 * std.math.pow(f64, u, 1.0 / 2.4) - 0.055;
        v.* = @intFromFloat(@round(std.math.clamp(s, 0.0, 1.0) * 255.0));
    }
    break :blk t;
};

/// Luce lineare (0..1) → sRGB byte via [`linear_to_srgb_byte`].
pub fn linearToSrgbByte(x: f32) u8 {
    const q: u32 = @intFromFloat(@round(std.math.clamp(x, 0.0, 1.0) * 4095.0));
    return linear_to_srgb_byte[q];
}

/// Pack already-premultiplied channels (each in [0,1]) into an ARGB8888 pixel.
fn packPremul(r: f32, g: f32, b: f32, a: f32) u32 {
    const ai: u32 = @intFromFloat(std.math.clamp(a, 0.0, 1.0) * 255.0 + 0.5);
    const ri: u32 = @intFromFloat(std.math.clamp(r, 0.0, 1.0) * 255.0 + 0.5);
    const gi: u32 = @intFromFloat(std.math.clamp(g, 0.0, 1.0) * 255.0 + 0.5);
    const bi: u32 = @intFromFloat(std.math.clamp(b, 0.0, 1.0) * 255.0 + 0.5);
    return (ai << 24) | (ri << 16) | (gi << 8) | bi;
}

/// Unpack an ARGB8888 pixel into premultiplied `{ r, g, b, a }` floats.
fn unpackPremul(px: u32) [4]f32 {
    return .{
        @as(f32, @floatFromInt((px >> 16) & 0xff)) / 255.0,
        @as(f32, @floatFromInt((px >> 8) & 0xff)) / 255.0,
        @as(f32, @floatFromInt(px & 0xff)) / 255.0,
        @as(f32, @floatFromInt(px >> 24)) / 255.0,
    };
}

/// Pack straight-alpha channels (each in [0,1]) into an RGBA8888 pixel — bytes
/// `R,G,B,A` in memory (little-endian), the layout an app hands to a compositor.
fn packStraight(r: f32, g: f32, b: f32, a: f32) u32 {
    const ri: u32 = @intFromFloat(std.math.clamp(r, 0.0, 1.0) * 255.0 + 0.5);
    const gi: u32 = @intFromFloat(std.math.clamp(g, 0.0, 1.0) * 255.0 + 0.5);
    const bi: u32 = @intFromFloat(std.math.clamp(b, 0.0, 1.0) * 255.0 + 0.5);
    const ai: u32 = @intFromFloat(std.math.clamp(a, 0.0, 1.0) * 255.0 + 0.5);
    return (ai << 24) | (bi << 16) | (gi << 8) | ri;
}

/// Unpack an RGBA8888 pixel (bytes `R,G,B,A`) into straight `{ r, g, b, a }` floats.
fn unpackStraight(px: u32) [4]f32 {
    return .{
        @as(f32, @floatFromInt(px & 0xff)) / 255.0,
        @as(f32, @floatFromInt((px >> 8) & 0xff)) / 255.0,
        @as(f32, @floatFromInt((px >> 16) & 0xff)) / 255.0,
        @as(f32, @floatFromInt(px >> 24)) / 255.0,
    };
}

/// How the window chrome looks. All lengths are in buffer pixels.
pub const Style = struct {
    /// Corner radius of the glass panel.
    corner_radius: f32 = 18,
    /// Transparent gutter around the panel that hosts the drop shadow.
    margin: u32 = 44,
    /// Penumbra half-width of the shadow falloff.
    shadow_blur: f32 = 26,
    /// Vertical offset of the shadow, a light-from-above cue.
    shadow_offset_y: f32 = 10,
    /// Peak shadow opacity.
    shadow_alpha: f32 = 0.55,
    /// The translucent panel fill; the compositor blur behind it makes it frosted.
    glass: Color = Color.rgba(22, 22, 32, 0.58),
    /// Opacity of the 1px highlight ring that catches the panel edge.
    border_alpha: f32 = 0.22,
    /// Progressive fade-out width of the glass color near the edges (0 to disable).
    glass_fade_width: f32 = 0,
    /// Metallic sheen: vertical gradient of the glass (lighter at top, darker at bottom).
    /// 0 = flat. ~0.3 = metallic/wet.
    sheen: f32 = 0,
    /// Specular highlight near the top edge (glassy/wet reflection). 0 = off.
    specular: f32 = 0,
    /// Corner radius of the content frames.
    content_radius: f32 = 14,
    /// Progressive fade-out width of the content near its edges (0 to disable).
    content_fade_width: f32 = 0,
    /// Fade-out width applied ONLY in the rounded-corner zones of the content (where
    /// the nearest edge point lies on the arc): straight edges stay crisp, the corners
    /// melt softly into the glass. 0 to disable. Composes with `content_fade_width`.
    corner_fade_width: f32 = 0,
    /// Opacity of a 1px definition ring drawn OVER the content along the panel edge
    /// (light on top, darker at the bottom): keeps a bright frameless window readable
    /// on a bright desktop. 0 = off. Drawn by the host after the content blit.
    edge_ring_alpha: f32 = 0,
    /// Inset of the compositor blur region relative to the panel (0 for full panel blur).
    blur_inset: f32 = 0,
    /// Width of the animated border band: blitted frames only show within this
    /// distance of the panel edge, fading toward the center (0 = frames fill the
    /// panel). Orthogonal to the presets — compose it onto any of them with
    /// [`withBorderAnim`].
    border_anim_width: f32 = 0,

    /// Copy of the style with the animated border band enabled; composes with every
    /// preset: `Style.fluent().withBorderAnim(80)`.
    pub fn withBorderAnim(self: Style, width: f32) Style {
        var s = self;
        s.border_anim_width = width;
        return s;
    }

    /// Collapse the style to a plain content-filling fill: every field that carves out
    /// a gutter/panel/border/shadow zeroed, so `drawChrome`/`blitRgba` degrade to a flat
    /// fill instead of a glass panel with nothing behind it to shine through. For a
    /// fullscreen host with no compositor blur to frost against (a browser `<canvas>`,
    /// an Android surface) — a translucent "glass" there is just a grey ring and a veil
    /// over the app's own background.
    ///
    /// The one thing this does NOT flatten is `glass.a`: an alpha of exactly 0 stays 0
    /// (a deliberate HOLE — something else is drawn behind this window, e.g. a software
    /// HUD stacked over a WebGPU canvas); any other alpha collapses to fully opaque.
    pub fn contentFill(self: Style) Style {
        var s = self;
        s.margin = 0;
        s.corner_radius = 0;
        s.content_radius = 0;
        s.content_fade_width = 0;
        s.corner_fade_width = 0;
        s.edge_ring_alpha = 0;
        s.border_anim_width = 0;
        s.border_alpha = 0;
        s.shadow_alpha = 0;
        s.glass_fade_width = 0;
        s.sheen = 0;
        s.specular = 0;
        if (s.glass.a != 0.0) s.glass.a = 1.0;
        return s;
    }

    /// Preset: Apple macOS Vision Pro Glassmorphism
    pub fn macos() Style {
        return .{
            .corner_radius = 28,
            .glass = Color.rgba(255, 255, 255, 0.08),
            .border_alpha = 0.35,
            .shadow_alpha = 0.30,
            .shadow_blur = 30,
            .shadow_offset_y = 12,
        };
    }

    /// Preset: Windows 11 Fluent Design / Acrylic
    pub fn fluent() Style {
        return .{
            .corner_radius = 12,
            .glass = Color.rgba(32, 32, 32, 0.65),
            .border_alpha = 0.15,
            .shadow_alpha = 0.40,
            .shadow_blur = 20,
            .shadow_offset_y = 8,
        };
    }

    /// Preset: Carbon Glass — dark metallic/wet glass, rounded corners and a thin
    /// glassy border. Meant for titlebar/chrome over the compositor blur.
    pub fn carbon() Style {
        return .{
            .corner_radius = 20,
            .glass = Color.rgba(24, 26, 32, 0.62),
            .border_alpha = 0.30,
            .sheen = 0.38,
            .specular = 0.14,
            .shadow_alpha = 0.45,
            .shadow_blur = 28,
            .shadow_offset_y = 12,
            .blur_inset = 12,
        };
    }
    /// Preset: Aurora Glass (inset blur with wide color fade)
    pub fn aurora() Style {
        return .{
            .corner_radius = 24,
            .glass = Color.rgba(137, 180, 250, 0.40),
            .glass_fade_width = 30.0,
            .blur_inset = 16.0,
            .border_alpha = 0.20,
        };
    }

    /// Preset: Material Design 3 (highly rounded, high opacity surface, flat borders)
    pub fn material() Style {
        return .{
            .corner_radius = 28,
            .glass = Color.rgba(28, 27, 31, 0.85),
            .border_alpha = 0.0,
            .shadow_alpha = 0.45,
            .shadow_blur = 30,
            .shadow_offset_y = 8,
        };
    }

    /// Preset: Psychedelic Neon (vibrant magenta tint, reflective border, heavy content fade)
    pub fn psy() Style {
        return .{
            .corner_radius = 32,
            .glass = Color.rgba(240, 0, 255, 0.30),
            .glass_fade_width = 80.0,
            .border_alpha = 0.60,
            .content_radius = 24,
            .content_fade_width = 60.0,
            .shadow_alpha = 0.40,
            .shadow_blur = 25,
            .shadow_offset_y = 10,
            .border_anim_width = 80.0,
        };
    }
};

/// Pixel layout a [`Canvas`] reads and writes.
pub const Format = enum {
    /// Premultiplied ARGB8888 (the wl_shm wire format) — the default.
    argb_premul,
    /// Straight-alpha RGBA8888 (bytes `R,G,B,A` in memory), e.g. an app's own
    /// compositor buffer that it hands to a Wayland surface as content. Currently
    /// honored by [`Canvas.fillRoundedRect`] (all `zicro.scroll` needs); the
    /// chrome/glyph/blit primitives assume `argb_premul`.
    rgba_straight,
};

/// A premultiplied ARGB8888 pixel canvas, the exact bytes a wl_shm buffer wants.
/// An interchangeable 2D GPU backend (GLES3/WebGL2): when a [`Canvas`] has one, every
/// primitive in this vtable delegates to it instead of writing pixels. `paint.zig` stays
/// **agnostic** — it knows only the interface, not the implementation (which lives in
/// `paint_gl`). Every op is in canvas pixel coordinates; `clip` is the current scissor
/// (`null` = the whole canvas).
///
/// NOT every `Canvas` primitive is in this vtable — `drawChrome`, `blitRgba`,
/// `blitImageRounded`, `dropShadowRoundedRect`, `drawArc`/`drawSpinner` have no GL path
/// yet and stay CPU-only. Each of those asserts `self.gl == null` in debug builds: with
/// a GL canvas they would rasterize into `Canvas.pixels`, which the GL backend never
/// presents, so the shape would simply not appear — the assert turns that into a loud
/// failure instead of a silent one.
pub const GlBackend = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        fillRoundedRect: *const fn (*anyopaque, x: f32, y: f32, w: f32, h: f32, radius: f32, color: Color, clip: ?Canvas.Clip) void,
        fillRoundedRectPerCorner: *const fn (*anyopaque, x: f32, y: f32, w: f32, h: f32, corners: Corners, color: Color, clip: ?Canvas.Clip) void,
        fillRoundedRectVGradient: *const fn (*anyopaque, x: f32, y: f32, w: f32, h: f32, radius: f32, top: Color, bottom: Color, clip: ?Canvas.Clip) void,
        fillConcaveCorner: *const fn (*anyopaque, x: f32, y: f32, size: f32, cx: f32, cy: f32, color: Color, clip: ?Canvas.Clip) void,
        strokeSegment: *const fn (*anyopaque, ax: f32, ay: f32, bx: f32, by: f32, width: f32, color: Color, clip: ?Canvas.Clip) void,
        strokeRoundedRect: *const fn (*anyopaque, x: f32, y: f32, w: f32, h: f32, radius: f32, stroke: f32, color: Color, clip: ?Canvas.Clip) void,
        blitImage: *const fn (*anyopaque, dst_x: i32, dst_y: i32, dst_w: u32, dst_h: u32, src: []const u8, src_w: u32, src_h: u32, clip: ?Canvas.Clip) void,
        // Come blitImage ma il sorgente è una MASCHERA: solo il canale alpha conta, tinto da
        // `tint` (in shader). Per le icone UI (alpha mask) senza buffer tinto transiente.
        blitMask: *const fn (*anyopaque, dst_x: i32, dst_y: i32, dst_w: u32, dst_h: u32, src: []const u8, src_w: u32, src_h: u32, tint: Color, clip: ?Canvas.Clip) void,
        blitImageRot: *const fn (*anyopaque, dx: f32, dy: f32, dw: f32, dh: f32, src: []const u8, src_w: u32, src_h: u32, angle: f32, clip: ?Canvas.Clip) void,
        drawText: *const fn (*anyopaque, font: *text.Font, x: i32, baseline_y: i32, s: []const u8, opts: TextOpts, clip: ?Canvas.Clip) void,
    };
};

pub const Canvas = struct {
    pixels: []u32,
    width: u32,
    height: u32,
    /// Pixel layout of `pixels` (see [`Format`]).
    format: Format = .argb_premul,
    /// Optional scissor rect (pixel bounds, `x1`/`y1` exclusive). When set, every draw
    /// primitive is confined to it — how apps keep scrolled content from bleeding over
    /// the chrome. `null` = draw to the whole canvas.
    clip: ?Clip = null,
    /// Backend GPU opzionale: se presente, i primitivi delegano alla sua vtable (GLES3/
    /// WebGL2) invece di rasterizzare su CPU. `null` = raster CPU (default, output invariato).
    gl: ?*GlBackend = null,
    /// Damage tracking: accumulated bounding box of pixels modified since last reset.
    damage: ?DamageRect = null,

    pub const Clip = struct { x0: u32, y0: u32, x1: u32, y1: u32 };

    pub const DamageRect = struct {
        x0: u32,
        y0: u32,
        x1: u32,
        y1: u32,

        pub fn width(self: DamageRect) u32 {
            return self.x1 -| self.x0;
        }

        pub fn height(self: DamageRect) u32 {
            return self.y1 -| self.y0;
        }

        pub fn unionWith(self: DamageRect, other: DamageRect) DamageRect {
            return .{
                .x0 = @min(self.x0, other.x0),
                .y0 = @min(self.y0, other.y0),
                .x1 = @max(self.x1, other.x1),
                .y1 = @max(self.y1, other.y1),
            };
        }
    };

    pub fn resetDamage(self: *Canvas) void {
        self.damage = null;
    }

    pub fn markFullDamage(self: *Canvas) void {
        self.damage = .{ .x0 = 0, .y0 = 0, .x1 = self.width, .y1 = self.height };
    }

    pub fn addDamage(self: *Canvas, x0: u32, y0: u32, x1: u32, y1: u32) void {
        var cx0 = @min(x0, self.width);
        var cy0 = @min(y0, self.height);
        var cx1 = @min(x1, self.width);
        var cy1 = @min(y1, self.height);

        if (self.clip) |c| {
            cx0 = @max(cx0, c.x0);
            cy0 = @max(cy0, c.y0);
            cx1 = @min(cx1, c.x1);
            cy1 = @min(cy1, c.y1);
        }

        if (cx0 >= cx1 or cy0 >= cy1) return;

        if (self.damage) |*d| {
            d.x0 = @min(d.x0, cx0);
            d.y0 = @min(d.y0, cy0);
            d.x1 = @max(d.x1, cx1);
            d.y1 = @max(d.y1, cy1);
        } else {
            self.damage = .{ .x0 = cx0, .y0 = cy0, .x1 = cx1, .y1 = cy1 };
        }
    }

    pub fn init(pixels: []u32, width: u32, height: u32) Canvas {
        std.debug.assert(pixels.len == @as(usize, width) * @as(usize, height));
        return .{ .pixels = pixels, .width = width, .height = height };
    }

    /// Wrap a straight-alpha RGBA8888 buffer (bytes `R,G,B,A` per pixel — the layout
    /// an app hands to a compositor as surface content) as a canvas. `pixels` is the
    /// `u32` view of that buffer (its backing bytes must be 4-byte aligned). Lets apps
    /// that composite their own frame reuse `zicro.scroll`'s bar drawing in place.
    pub fn initRgba8(pixels: []u32, width: u32, height: u32) Canvas {
        std.debug.assert(pixels.len == @as(usize, width) * @as(usize, height));
        return .{ .pixels = pixels, .width = width, .height = height, .format = .rgba_straight };
    }

    /// Source-over a straight color (`sr,sg,sb` straight in [0,1], coverage-scaled
    /// alpha `sa`) onto packed pixel `dst`, honoring the canvas [`Format`]. The
    /// premultiplied branch is the hot default and is byte-identical to the inline
    /// blend it replaced.
    inline fn overColor(self: *const Canvas, dst: u32, sr: f32, sg: f32, sb: f32, sa: f32) u32 {
        // Opaque source: source-over with alpha 1 IS the source. Skipping the read-blend
        // saves an unpack and — on the straight-alpha path — four divisions per pixel,
        // which on a phone CPU is the difference between a 70 ms background and a 1 ms one.
        if (sa >= 1.0) return self.packOpaque(sr, sg, sb);
        switch (self.format) {
            .argb_premul => {
                const dr, const dg, const db, const da = unpackPremul(dst);
                const inv = 1.0 - sa;
                return packPremul(sr * sa + dr * inv, sg * sa + dg * inv, sb * sa + db * inv, sa + da * inv);
            },
            .rgba_straight => {
                const dr, const dg, const db, const da = unpackStraight(dst);
                const inv = 1.0 - sa;
                // Destinazione OPACA: il caso normale di una UI (si dipinge sopra uno sfondo,
                // non su un buco). L'alpha risultante è 1, quindi la de-premoltiplicazione è
                // una divisione per 1 — e sono QUATTRO divisioni per pixel che spariscono. Su
                // un velo a schermo intero (il pannello laterale) valevano 70 ms a frame.
                if (da >= 1.0) return packStraight(sr * sa + dr * inv, sg * sa + dg * inv, sb * sa + db * inv, 1.0);
                const oa = sa + da * inv;
                if (oa <= 0.0) return packStraight(0, 0, 0, 0);
                // De-premultiply the blended result back to straight alpha.
                return packStraight(
                    (sr * sa + dr * da * inv) / oa,
                    (sg * sa + dg * da * inv) / oa,
                    (sb * sa + db * da * inv) / oa,
                    oa,
                );
            },
        }
    }

    /// Pack a fully opaque color in this canvas's [`Format`] — the value an opaque fill
    /// stores directly (and a whole run of which is a `@memset`).
    inline fn packOpaque(self: *const Canvas, r: f32, g: f32, b: f32) u32 {
        return switch (self.format) {
            .argb_premul => packPremul(r, g, b, 1.0),
            .rgba_straight => packStraight(r, g, b, 1.0),
        };
    }

    inline fn packOpaqueU8(self: *const Canvas, r: u8, g: u8, b: u8) u32 {
        return switch (self.format) {
            .argb_premul => (0xFF000000) | (@as(u32, r) << 16) | (@as(u32, g) << 8) | @as(u32, b),
            .rgba_straight => (0xFF000000) | (@as(u32, b) << 16) | (@as(u32, g) << 8) | @as(u32, r),
        };
    }

    /// Fast integer alpha-over path for straight RGBA u8 pixels onto packed `dst`.
    inline fn overColorU8(self: *const Canvas, dst: u32, sr: u8, sg: u8, sb: u8, sa: u8) u32 {
        if (sa == 0) return dst;
        if (sa == 255) return self.packOpaqueU8(sr, sg, sb);
        switch (self.format) {
            .argb_premul => {
                const inv_a: u32 = 255 - sa;
                const da = (dst >> 24) & 0xff;
                const dr = (dst >> 16) & 0xff;
                const dg = (dst >> 8) & 0xff;
                const db = dst & 0xff;

                const sr_p = (@as(u32, sr) * sa * 257 + 257) >> 16;
                const sg_p = (@as(u32, sg) * sa * 257 + 257) >> 16;
                const sb_p = (@as(u32, sb) * sa * 257 + 257) >> 16;

                const oa = sa + ((da * inv_a * 257 + 257) >> 16);
                const or_c = sr_p + ((dr * inv_a * 257 + 257) >> 16);
                const og_c = sg_p + ((dg * inv_a * 257 + 257) >> 16);
                const ob_c = sb_p + ((db * inv_a * 257 + 257) >> 16);

                return (@as(u32, @intCast(@min(255, oa))) << 24) |
                    (@as(u32, @intCast(@min(255, or_c))) << 16) |
                    (@as(u32, @intCast(@min(255, og_c))) << 8) |
                    @as(u32, @intCast(@min(255, ob_c)));
            },
            .rgba_straight => {
                const inv: f32 = 1.0 / 255.0;
                return self.overColor(
                    dst,
                    @as(f32, @floatFromInt(sr)) * inv,
                    @as(f32, @floatFromInt(sg)) * inv,
                    @as(f32, @floatFromInt(sb)) * inv,
                    @as(f32, @floatFromInt(sa)) * inv,
                );
            },
        }
    }

    /// Restrict subsequent drawing to `(x,y,w,h)` (canvas coords), intersected with the
    /// canvas. Returns the previous clip so callers can restore it
    /// (`const saved = canvas.setClip(...); defer canvas.clip = saved;`).
    pub fn setClip(self: *Canvas, x: u32, y: u32, w: u32, h: u32) ?Clip {
        const saved = self.clip;
        self.clip = .{
            .x0 = @min(x, self.width),
            .y0 = @min(y, self.height),
            .x1 = @min(x +| w, self.width),
            .y1 = @min(y +| h, self.height),
        };
        return saved;
    }

    /// Iteration bounds `[x0,x1)×[y0,y1)` intersected with the active clip (if any).
    fn clipBounds(self: *const Canvas, x0: u32, y0: u32, x1: u32, y1: u32) [4]u32 {
        if (self.clip) |c| {
            return .{ @max(x0, c.x0), @max(y0, c.y0), @min(x1, c.x1), @min(y1, c.y1) };
        }
        return .{ x0, y0, x1, y1 };
    }

    /// Is pixel `(x,y)` inside the active clip? (For per-pixel primitives like glyphs.)
    fn inClip(self: *const Canvas, x: u32, y: u32) bool {
        if (self.clip) |c| return x >= c.x0 and x < c.x1 and y >= c.y0 and y < c.y1;
        return true;
    }

    /// Paint the full window chrome: transparent gutter, drop shadow, glass panel,
    /// highlight ring. The panel occupies the canvas minus `style.margin` on each side.
    /// Anti-aliased ring of `width` px hugging the rounded rect `(x,y,w,h)` from the
    /// inside, color lerped from `top` (y = top edge) to `bottom`. Only the pixels of
    /// the edge band are visited (~perimeter × band), so it is cheap even full-frame.
    /// Honors `clip`: a partial recompose repaints the background only inside it, so a
    /// ring drawn outside would blend over itself and brighten at every partial frame.
    pub fn strokeRoundedRectGradient(self: *Canvas, x: f32, y: f32, w: f32, h: f32, radius: f32, width: f32, top: Color, bottom: Color) void {
        if (w <= 0 or h <= 0 or width <= 0) return;
        // Only pixels that can carry ring coverage are visited: a `width+1.5` strip along
        // the straight edges and the `radius+1.5` corner quadrants (where the arc runs).
        const edge_band = width + 1.5;
        const corner = radius + 1.5;
        const x0: i64 = @intFromFloat(@floor(x));
        const y0: i64 = @intFromFloat(@floor(y));
        const x1: i64 = @intFromFloat(@ceil(x + w));
        const y1: i64 = @intFromFloat(@ceil(y + h));
        const eb: i64 = @intFromFloat(@ceil(edge_band));
        const cb: i64 = @intFromFloat(@ceil(corner));
        const lim = self.clipBounds(0, 0, self.width, self.height);
        var py: i64 = @max(lim[1], y0);
        const py_end: i64 = @min(@as(i64, lim[3]), y1);
        while (py < py_end) : (py += 1) {
            const fy = @as(f32, @floatFromInt(py)) + 0.5;
            const t = std.math.clamp((fy - y) / h, 0.0, 1.0);
            const cr = top.r + (bottom.r - top.r) * t;
            const cg = top.g + (bottom.g - top.g) * t;
            const cb_ = top.b + (bottom.b - top.b) * t;
            const ca = top.a + (bottom.a - top.a) * t;
            const row = self.pixels[@as(usize, @intCast(py)) * self.width ..][0..self.width];
            const in_corner_rows = (py < y0 + cb) or (py >= y1 - cb);
            const in_edge_rows = (py < y0 + eb) or (py >= y1 - eb);
            // Straight edge rows: the whole row; corner rows: the two corner quadrants;
            // every other row: only the thin left/right strips.
            var spans: [2][2]i64 = .{ .{ x0, x0 + eb }, .{ x1 - eb, x1 } };
            if (in_edge_rows) {
                spans = .{ .{ x0, x1 }, .{ 0, 0 } };
            } else if (in_corner_rows) {
                spans = .{ .{ x0, x0 + cb }, .{ x1 - cb, x1 } };
            }
            for (spans) |sp| {
                var px: i64 = @max(lim[0], sp[0]);
                const px_end: i64 = @min(@as(i64, lim[2]), sp[1]);
                while (px < px_end) : (px += 1) {
                    const fx = @as(f32, @floatFromInt(px)) + 0.5;
                    const d = roundedRectSdf(fx, fy, x, y, w, h, radius);
                    // Band centred `width/2` inside the edge, clipped to the rect itself.
                    const a = coverage(@abs(d + width / 2.0) - width / 2.0) * coverage(d) * ca;
                    if (a <= 0.002) continue;
                    const i: usize = @intCast(px);
                    row[i] = self.overColor(row[i], cr, cg, cb_, a);
                }
            }
        }
    }

    pub fn drawChrome(self: *Canvas, style: Style) void {
        std.debug.assert(self.gl == null); // no GL path yet — see `GlBackend`'s doc
        self.markFullDamage();
        const m: f32 = @floatFromInt(style.margin);
        const pw = @as(f32, @floatFromInt(self.width)) - 2.0 * m;
        const ph = @as(f32, @floatFromInt(self.height)) - 2.0 * m;
        if (pw <= 0 or ph <= 0) return;

        const g = style.glass;

        // Deep inside the panel the shadow is gone, the highlight ring has faded out and
        // the glass fade is saturated, so every pixel is the same premultiplied glass
        // colour. Fill that flat core with a memset and pay for the per-pixel SDF only in
        // the edge/corner/shadow band — on a big window that skips the vast majority of
        // pixels (each of which otherwise costs two `roundedRectSdf` evaluations).
        const ga_full = g.a;
        const core_px = packPremul(g.r * ga_full, g.g * ga_full, g.b * ga_full, ga_full);

        // Band where anything varies: the ring reaches ~2.5px, the glass fade its own
        // width; also stay clear of the rounded corners (guard >= corner radius).
        const band = @max(@as(f32, 3.0), style.glass_fade_width + 1.0);
        const guard = @max(style.corner_radius, band);
        const cx0f = m + guard;
        const cx1f = m + pw - guard;
        const cy0f = m + guard;
        const cy1f = m + ph - guard;
        const has_core = (cx1f - cx0f) >= 1.0 and (cy1f - cy0f) >= 1.0;
        const cx0: u32 = if (has_core) @intFromFloat(@ceil(cx0f)) else 0;
        const cx1: u32 = if (has_core) @intFromFloat(@floor(cx1f)) else 0;
        const cy0: u32 = if (has_core) @intFromFloat(@ceil(cy0f)) else 0;
        const cy1: u32 = if (has_core) @intFromFloat(@floor(cy1f)) else 0;

        const dynamic_core = style.sheen != 0.0 or style.specular != 0.0;
        var y: u32 = 0;
        while (y < self.height) : (y += 1) {
            const fy = @as(f32, @floatFromInt(y)) + 0.5;
            const row = self.pixels[@as(usize, y) * self.width ..][0..self.width];
            const core_row = has_core and y >= cy0 and y < cy1;
            // Flat core (fast memset): per-row color if the glass has a vertical gradient.
            const row_core_px = if (dynamic_core) blk: {
                const gc = glassColorAt(style, g, m, ph, fy);
                break :blk packPremul(gc[0] * ga_full, gc[1] * ga_full, gc[2] * ga_full, ga_full);
            } else core_px;
            var x: u32 = 0;
            while (x < self.width) : (x += 1) {
                if (core_row and x == cx0 and cx1 > cx0) {
                    @memset(row[cx0..cx1], row_core_px);
                    x = cx1 - 1; // the loop's ++ resumes the band at cx1
                    continue;
                }
                const fx = @as(f32, @floatFromInt(x)) + 0.5;
                row[x] = chromePixel(fx, fy, style, g, m, pw, ph);
            }
        }
    }

    /// One chrome pixel at sub-pixel `(fx,fy)`: drop shadow, rounded glass and the 1px
    /// highlight ring, composited back-to-front in premultiplied space. The hot inner body
    /// of `drawChrome`, kept separate so the flat-core fast path can skip it.
    /// Glass color (straight RGB) at row `fy`: applies sheen (vertical gradient) and
    /// top specular. Basis for the panel shader and the core fill.
    fn glassColorAt(style: Style, g: Color, m: f32, ph: f32, fy: f32) [3]f32 {
        const ty = std.math.clamp((fy - m) / @max(1.0, ph), 0.0, 1.0);
        const sheen_mul = 1.0 + style.sheen * (0.5 - ty);
        var cr = std.math.clamp(g.r * sheen_mul, 0.0, 1.0);
        var cg = std.math.clamp(g.g * sheen_mul, 0.0, 1.0);
        var cb = std.math.clamp(g.b * sheen_mul, 0.0, 1.0);
        if (style.specular > 0.0) {
            const spec = style.specular * (1.0 - smoothstep(0.0, 0.12, ty));
            cr = cr + (1.0 - cr) * spec;
            cg = cg + (1.0 - cg) * spec;
            cb = cb + (1.0 - cb) * spec;
        }
        return .{ cr, cg, cb };
    }
    fn chromePixel(fx: f32, fy: f32, style: Style, g: Color, m: f32, pw: f32, ph: f32) u32 {
        const d_panel = roundedRectSdf(fx, fy, m, m, pw, ph, style.corner_radius);
        const panel_cov = coverage(d_panel);

        // Shadow: same shape, nudged down, smooth penumbra — clipped to the outside of the
        // panel so the glass stays clean over the blur.
        const d_shadow = roundedRectSdf(fx, fy - style.shadow_offset_y, m, m, pw, ph, style.corner_radius);
        const shadow = style.shadow_alpha *
            (1.0 - smoothstep(-style.shadow_blur, style.shadow_blur, d_shadow)) *
            (1.0 - panel_cov);

        // 1px highlight ring hugging the panel edge from the inside.
        const ring = coverage(@abs(d_panel + 1.0) - 1.0) * style.border_alpha * panel_cov;

        var glass_cov = panel_cov;
        if (style.glass_fade_width > 0.0) {
            glass_cov *= smoothstep(0.0, style.glass_fade_width, -d_panel);
        }
        const gc = glassColorAt(style, g, m, ph, fy);
        const ga = g.a * glass_cov;
        var pr: f32 = gc[0] * ga;
        var pg: f32 = gc[1] * ga;
        var pb: f32 = gc[2] * ga;
        var pa: f32 = ga + shadow * (1.0 - ga);
        pr = ring + pr * (1.0 - ring);
        pg = ring + pg * (1.0 - ring);
        pb = ring + pb * (1.0 - ring);
        pa = ring + pa * (1.0 - ring);
        return packPremul(pr, pg, pb, pa);
    }

    /// Single-pass composition of straight-alpha RGBA `src` over a premultiplied ARGB8888
    /// `bg` buffer into `self.pixels`: skips pre-copying `bg` into `self.pixels` over the
    /// flat interior where every rounded-rect mask is saturated at 1. Outside the flat
    /// interior (rounded edges, corners, margins outside the frame rect) it copies `bg`
    /// into `self.pixels` and runs the same masked SDF blend as `blitRgba`.
    /// Byte-identical to copying `bg` into `self.pixels` (within `self.clip`) followed by
    /// `blitRgba`.
    pub fn blitRgbaOver(
        self: *Canvas,
        bg: []const u32,
        dst_x: u32,
        dst_y: u32,
        src: []const u8,
        src_w: u32,
        src_h: u32,
        style: Style,
    ) void {
        std.debug.assert(self.gl == null);
        std.debug.assert(bg.len == self.pixels.len);

        const cx0: u32 = if (self.clip) |c| @min(c.x0, self.width) else 0;
        const cy0: u32 = if (self.clip) |c| @min(c.y0, self.height) else 0;
        const cx1: u32 = if (self.clip) |c| @min(c.x1, self.width) else self.width;
        const cy1: u32 = if (self.clip) |c| @min(c.y1, self.height) else self.height;
        if (cx0 >= cx1 or cy0 >= cy1) return;

        const m: f32 = @floatFromInt(style.margin);
        const pw = @as(f32, @floatFromInt(self.width)) - 2.0 * m;
        const ph = @as(f32, @floatFromInt(self.height)) - 2.0 * m;
        const dx_f: f32 = @floatFromInt(dst_x);
        const dy_f: f32 = @floatFromInt(dst_y);
        const sw_f: f32 = @floatFromInt(src_w);
        const sh_f: f32 = @floatFromInt(src_h);

        const trivial = style.margin == 0 and style.corner_radius == 0 and style.content_radius == 0 and
            style.content_fade_width == 0 and style.corner_fade_width == 0 and style.border_anim_width == 0;

        const guard = @max(
            @max(style.corner_radius, style.content_radius),
            @max(@max(style.content_fade_width, style.corner_fade_width), style.border_anim_width),
        ) + 1.0;
        const flat_px0 = m + guard;
        const flat_px1 = m + pw - guard;
        const flat_py0 = m + guard;
        const flat_py1 = m + ph - guard;
        const flat_cx0 = dx_f + guard;
        const flat_cx1 = dx_f + sw_f - guard;
        const flat_cy0 = dy_f + guard;
        const flat_cy1 = dy_f + sh_f - guard;

        const frame_x0 = @max(cx0, dst_x);
        const frame_y0 = @max(cy0, dst_y);
        const frame_x1 = @min(cx1, dst_x +| src_w);
        const frame_y1 = @min(cy1, dst_y +| src_h);

        var fx0: u32 = frame_x1;
        var fx1: u32 = frame_x1;
        var fy0: u32 = frame_y1;
        var fy1: u32 = frame_y1;
        if (frame_x0 < frame_x1 and frame_y0 < frame_y1) {
            if (trivial) {
                fx0 = frame_x0;
                fx1 = frame_x1;
                fy0 = frame_y0;
                fy1 = frame_y1;
            } else if (style.border_anim_width == 0.0) {
                const gx0: u32 = @intFromFloat(@max(0.0, @ceil(@max(flat_px0, flat_cx0) - 0.5)));
                const gx1: u32 = @intFromFloat(@max(0.0, @floor(@min(flat_px1, flat_cx1) - 0.5) + 1.0));
                const gy0: u32 = @intFromFloat(@max(0.0, @ceil(@max(flat_py0, flat_cy0) - 0.5)));
                const gy1: u32 = @intFromFloat(@max(0.0, @floor(@min(flat_py1, flat_cy1) - 0.5) + 1.0));
                if (gx0 < gx1 and gy0 < gy1) {
                    fx0 = @max(frame_x0, gx0);
                    fx1 = @min(frame_x1, gx1);
                    fy0 = @max(frame_y0, gy0);
                    fy1 = @min(frame_y1, gy1);
                }
            }
        }
        if (fx0 >= fx1 or fy0 >= fy1) {
            var y: u32 = cy0;
            while (y < cy1) : (y += 1) {
                const off = @as(usize, y) * self.width + cx0;
                @memcpy(self.pixels[off .. off + (cx1 - cx0)], bg[off .. off + (cx1 - cx0)]);
            }
            self.blitRgba(dst_x, dst_y, src, src_w, src_h, style);
            return;
        }

        // 1. Copy bg for top band [cy0..fy0) and bottom band [fy1..cy1).
        {
            var y: u32 = cy0;
            while (y < fy0) : (y += 1) {
                const off = @as(usize, y) * self.width + cx0;
                @memcpy(self.pixels[off .. off + (cx1 - cx0)], bg[off .. off + (cx1 - cx0)]);
            }
            y = fy1;
            while (y < cy1) : (y += 1) {
                const off = @as(usize, y) * self.width + cx0;
                @memcpy(self.pixels[off .. off + (cx1 - cx0)], bg[off .. off + (cx1 - cx0)]);
            }
        }

        // 2. Middle band [fy0..fy1): copy left/right bg margins, single-pass flat interior.
        const n_flat: usize = fx1 - fx0;
        const src_x_off: usize = @as(usize, fx0 - dst_x) * 4;
        const left_w: usize = fx0 - cx0;
        const right_w: usize = cx1 - fx1;
        {
            var y: u32 = fy0;
            while (y < fy1) : (y += 1) {
                const row_off = @as(usize, y) * self.width;
                const dst_row = self.pixels[row_off..][0..self.width];
                const bg_row = bg[row_off..][0..self.width];
                if (left_w > 0) @memcpy(dst_row[cx0..fx0], bg_row[cx0..fx0]);
                const sy: usize = y - dst_y;
                const src_row = src[sy * @as(usize, src_w) * 4 ..][src_x_off .. src_x_off + n_flat * 4];
                blitSpanOverBg(dst_row[fx0..fx1], bg_row[fx0..fx1], src_row);
                if (right_w > 0) @memcpy(dst_row[fx1..cx1], bg_row[fx1..cx1]);
            }
        }

        // 3. Masked border strips of the frame outside [fx0..fx1) x [fy0..fy1).
        const saved_clip = self.clip;
        defer self.clip = saved_clip;
        if (frame_y0 < fy0) {
            self.clip = .{ .x0 = frame_x0, .y0 = frame_y0, .x1 = frame_x1, .y1 = fy0 };
            self.blitRgba(dst_x, dst_y, src, src_w, src_h, style);
        }
        if (fy1 < frame_y1) {
            self.clip = .{ .x0 = frame_x0, .y0 = fy1, .x1 = frame_x1, .y1 = frame_y1 };
            self.blitRgba(dst_x, dst_y, src, src_w, src_h, style);
        }
        if (frame_x0 < fx0) {
            self.clip = .{ .x0 = frame_x0, .y0 = fy0, .x1 = fx0, .y1 = fy1 };
            self.blitRgba(dst_x, dst_y, src, src_w, src_h, style);
        }
        if (fx1 < frame_x1) {
            self.clip = .{ .x0 = fx1, .y0 = fy0, .x1 = frame_x1, .y1 = fy1 };
            self.blitRgba(dst_x, dst_y, src, src_w, src_h, style);
        }
    }

    /// Single-pass straight-alpha RGBA "over" a premultiplied ARGB8888 background row
    /// with all masks saturated at 1: opaque runs skip reading `bg`, transparent runs
    /// copy `bg`, mixed binary `0/255` runs (text/code/tables) use a branchless SIMD
    /// select, and true semi-transparent pixels use the same f32 blend as `pixelOver`.
    fn blitSpanOverBg(dst: []u32, bg: []const u32, src: []const u8) void {
        var i: usize = 0;
        if (comptime builtin.cpu.arch.endian() == .little) {
            const V = @Vector(8, u32);
            while (i + 8 <= dst.len) : (i += 8) {
                const v: V = @bitCast(src[i * 4 ..][0..32].*);
                const a = v >> @splat(24);
                const is_opaque = a == @as(V, @splat(255));
                if (@reduce(.And, is_opaque)) {
                    const sw = (v & @as(V, @splat(0xFF00FF00))) |
                        ((v & @as(V, @splat(0xFF))) << @splat(16)) |
                        ((v >> @splat(16)) & @as(V, @splat(0xFF)));
                    dst[i..][0..8].* = @as([8]u32, sw);
                    continue;
                }
                const is_zero = a == @as(V, @splat(0));
                if (@reduce(.And, is_zero)) {
                    dst[i..][0..8].* = bg[i..][0..8].*;
                    continue;
                }
                if (@reduce(.And, is_opaque | is_zero)) {
                    const sw = (v & @as(V, @splat(0xFF00FF00))) |
                        ((v & @as(V, @splat(0xFF))) << @splat(16)) |
                        ((v >> @splat(16)) & @as(V, @splat(0xFF)));
                    const bg_v: V = bg[i..][0..8].*;
                    dst[i..][0..8].* = @as([8]u32, @select(u32, is_opaque, sw, bg_v));
                    continue;
                }
                for (0..8) |k| dst[i + k] = pixelOverBg(bg[i + k], src[(i + k) * 4 ..][0..4]);
            }
        }
        while (i < dst.len) : (i += 1) dst[i] = pixelOverBg(bg[i], src[i * 4 ..][0..4]);
    }

    fn pixelOverBg(bg_px: u32, sp: *const [4]u8) u32 {
        if (sp[3] == 0) return bg_px;
        if (sp[3] == 255) {
            return 0xFF000000 | (@as(u32, sp[0]) << 16) | (@as(u32, sp[1]) << 8) | @as(u32, sp[2]);
        }
        const sa = @as(f32, @floatFromInt(sp[3])) / 255.0;
        const dr, const dg, const db, const da = unpackPremul(bg_px);
        const inv = 1.0 - sa;
        return packPremul(
            @as(f32, @floatFromInt(sp[0])) / 255.0 * sa + dr * inv,
            @as(f32, @floatFromInt(sp[1])) / 255.0 * sa + dg * inv,
            @as(f32, @floatFromInt(sp[2])) / 255.0 * sa + db * inv,
            sa + da * inv,
        );
    }

    /// Blit straight-alpha RGBA pixels (zicro's `media.Frame` layout) into the canvas
    /// at `(dst_x, dst_y)`, premultiplying and source-over compositing as it goes,
    /// clipped to both the canvas and a rounded-rect mask matching the panel.
    pub fn blitRgba(
        self: *Canvas,
        dst_x: u32,
        dst_y: u32,
        src: []const u8,
        src_w: u32,
        src_h: u32,
        style: Style,
    ) void {
        std.debug.assert(self.gl == null); // no GL path yet — see `GlBackend`'s doc
        const m: f32 = @floatFromInt(style.margin);
        const pw = @as(f32, @floatFromInt(self.width)) - 2.0 * m;
        const ph = @as(f32, @floatFromInt(self.height)) - 2.0 * m;

        const dx_f: f32 = @floatFromInt(dst_x);
        const dy_f: f32 = @floatFromInt(dst_y);
        const sw_f: f32 = @floatFromInt(src_w);
        const sh_f: f32 = @floatFromInt(src_h);

        // When the style asks for no rounding, fade or margin, the panel/content masks are 1
        // everywhere — skip both per-pixel `roundedRectSdf` evals (two sqrts each). Opaque
        // source pixels then become a straight packed write with no blend. This is the opaque
        // full-window present path (ZUER_OPAQUE); the glass path keeps the full SDF masking.
        const trivial = style.margin == 0 and style.corner_radius == 0 and style.content_radius == 0 and
            style.content_fade_width == 0 and style.corner_fade_width == 0 and style.border_anim_width == 0;

        // Flat-interior fast path for the glass (non-trivial) styles, mirroring the
        // `drawChrome` core: deep enough inside *both* rounded rects every mask is
        // saturated — panel coverage 1, content coverage 1 (or 0 with a border band:
        // the band factor hits zero in the center, so those pixels are skipped whole).
        // Inside the guard band both per-pixel `roundedRectSdf` evals (two sqrts each)
        // vanish; this runs full-frame at 60Hz for glass windows.
        const guard = @max(
            @max(style.corner_radius, style.content_radius),
            @max(@max(style.content_fade_width, style.corner_fade_width), style.border_anim_width),
        ) + 1.0;
        const flat_px0 = m + guard;
        const flat_px1 = m + pw - guard;
        const flat_py0 = m + guard;
        const flat_py1 = m + ph - guard;
        const flat_cx0 = dx_f + guard;
        const flat_cx1 = dx_f + sw_f - guard;
        const flat_cy0 = dy_f + guard;
        const flat_cy1 = dy_f + sh_f - guard;

        // Respect the canvas's active clip (used by zrame's partial present:
        // the damage region limits which pixels of the frame get recomposited).
        var sy_start: u32 = 0;
        var sy_end: u32 = src_h;
        var sx_start: u32 = 0;
        var sx_end: u32 = src_w;
        if (self.clip) |c| {
            sx_start = @min(src_w, c.x0 -| dst_x);
            sy_start = @min(src_h, c.y0 -| dst_y);
            sx_end = @min(src_w, c.x1 -| dst_x);
            sy_end = @min(src_h, c.y1 -| dst_y);
            if (sx_start >= sx_end or sy_start >= sy_end) return;
        }
        // Columns (destination x) where every mask is saturated, the same on every row
        // inside the flat band: there a pixel is plain "source over", done in bulk by
        // `blitSpanOver` — the per-pixel SDF/flat tests stay for the rounded edges only.
        // Video and image frames spend almost all their pixels here.
        const flat_x0: u32 = @intFromFloat(@max(0.0, @ceil(@max(flat_px0, flat_cx0) - 0.5)));
        const flat_x1: u32 = @intFromFloat(@max(0.0, @floor(@min(flat_px1, flat_cx1) - 0.5) + 1.0));
        var sy: u32 = sy_start;
        while (sy < sy_end) : (sy += 1) {
            const y = dst_y + sy;
            if (y >= self.height) break;
            const fy = @as(f32, @floatFromInt(y)) + 0.5;
            const row = self.pixels[@as(usize, y) * self.width ..][0..self.width];
            const src_row = src[@as(usize, sy) * src_w * 4 ..][0 .. @as(usize, src_w) * 4];
            const row_end = @min(dst_x + sx_end, self.width);
            var span0: u32 = 0;
            var span1: u32 = 0;
            if (trivial) {
                span0 = dst_x + sx_start;
                span1 = row_end;
            } else if (style.border_anim_width == 0.0 and fy >= flat_py0 and fy <= flat_py1 and fy >= flat_cy0 and fy <= flat_cy1) {
                span0 = flat_x0;
                span1 = @min(flat_x1, row_end);
            }
            var sx: u32 = sx_start;
            while (sx < sx_end) : (sx += 1) {
                const x = dst_x + sx;
                if (x >= self.width) break;
                if (x >= span0 and x < span1) {
                    const n = span1 - x;
                    blitSpanOver(row[x..][0..n], src_row[@as(usize, sx) * 4 ..][0 .. @as(usize, n) * 4]);
                    sx += n - 1;
                    continue;
                }
                const sp = src_row[@as(usize, sx) * 4 ..][0..4];
                // A transparent source pixel changes nothing on any path (its `sa` is 0):
                // skip it before the masks — along the rounded edges two SDFs per pixel,
                // and a video HUD is transparent almost everywhere.
                if (sp[3] == 0) continue;

                // Trivial-mask fast path: no SDF, and a fully-opaque source pixel is a direct
                // packed write (ARGB8888, premultiplied == the color for a==255).
                if (trivial) {
                    if (sp[3] == 255) {
                        row[x] = 0xFF000000 | (@as(u32, sp[0]) << 16) | (@as(u32, sp[1]) << 8) | @as(u32, sp[2]);
                        continue;
                    }
                }

                const fx = @as(f32, @floatFromInt(x)) + 0.5;
                var mask: f32 = 1.0;
                var content_cov: f32 = 1.0;
                if (!trivial) {
                    const flat = fx >= flat_px0 and fx <= flat_px1 and fy >= flat_py0 and fy <= flat_py1 and
                        fx >= flat_cx0 and fx <= flat_cx1 and fy >= flat_cy0 and fy <= flat_cy1;
                    if (flat) {
                        // Deep interior: with a border band the content faded to zero here.
                        if (style.border_anim_width > 0.0) continue;
                        // Both masks are saturated at 1 here, so an opaque source pixel is a
                        // plain overwrite and a transparent one a no-op: skip the float
                        // unpack/blend/pack round-trip. This is the full-frame hot path for
                        // opaque content (images, video, mesh) under glass styles, where the
                        // `trivial` shortcut above never applies.
                        if (sp[3] == 255) {
                            row[x] = 0xFF000000 | (@as(u32, sp[0]) << 16) | (@as(u32, sp[1]) << 8) | @as(u32, sp[2]);
                            continue;
                        }
                        // Otherwise mask and content_cov stay saturated at 1 — no SDF.
                    } else {
                        const d_panel = roundedRectSdf(fx, fy, m, m, pw, ph, style.corner_radius);
                        mask = coverage(d_panel);
                        if (mask <= 0.0) continue;

                        const d_content = roundedRectSdf(fx, fy, dx_f, dy_f, sw_f, sh_f, style.content_radius);
                        content_cov = coverage(d_content);
                        if (content_cov <= 0.0) continue;

                        if (style.content_fade_width > 0.0) {
                            content_cov *= smoothstep(0.0, style.content_fade_width, -d_content);
                        }
                        if (style.corner_fade_width > 0.0 and style.content_radius > 0.0) {
                            // Corner zone: past the straight segments on BOTH axes, i.e. the
                            // nearest boundary point lies on the arc. Only there the content
                            // fades over `corner_fade_width`; the straight edges stay crisp.
                            const qx = @abs(fx - (dx_f + sw_f / 2.0)) - (sw_f / 2.0 - style.content_radius);
                            const qy = @abs(fy - (dy_f + sh_f / 2.0)) - (sh_f / 2.0 - style.content_radius);
                            if (qx > 0.0 and qy > 0.0) content_cov *= smoothstep(0.0, style.corner_fade_width, -d_content);
                        }
                        if (style.border_anim_width > 0.0) {
                            content_cov *= 1.0 - smoothstep(0.0, style.border_anim_width, -d_panel);
                        }
                    }
                }

                const sa = @as(f32, @floatFromInt(sp[3])) / 255.0 * mask * content_cov;
                if (sa <= 0.0) continue;
                const sr = @as(f32, @floatFromInt(sp[0])) / 255.0;
                const sg = @as(f32, @floatFromInt(sp[1])) / 255.0;
                const sb = @as(f32, @floatFromInt(sp[2])) / 255.0;

                const dr, const dg, const db, const da = unpackPremul(row[x]);
                const inv = 1.0 - sa;
                row[x] = packPremul(
                    sr * sa + dr * inv,
                    sg * sa + dg * inv,
                    sb * sa + db * inv,
                    sa + da * inv,
                );
            }
        }
    }

    /// Straight-alpha RGBA "over" a premultiplied ARGB8888 row with every mask at 1
    /// (the inner part of `blitRgba`): opaque pixels are a byte swizzle, transparent
    /// ones a no-op, the rest the same float blend as the masked path. Eight pixels at
    /// a time when they are all opaque or all transparent — a video frame's case.
    fn blitSpanOver(dst: []u32, src: []const u8) void {
        var i: usize = 0;
        if (comptime builtin.cpu.arch.endian() == .little) {
            const V = @Vector(8, u32);
            while (i + 8 <= dst.len) : (i += 8) {
                const v: V = @bitCast(src[i * 4 ..][0..32].*);
                const a = v >> @splat(24);
                if (@reduce(.And, a == @as(V, @splat(255)))) {
                    // Little-endian RGBA as u32 is 0xAABBGGRR: swap R and B for 0xAARRGGBB.
                    const sw = (v & @as(V, @splat(0xFF00FF00))) |
                        ((v & @as(V, @splat(0xFF))) << @splat(16)) |
                        ((v >> @splat(16)) & @as(V, @splat(0xFF)));
                    dst[i..][0..8].* = @as([8]u32, sw);
                    continue;
                }
                if (@reduce(.And, a == @as(V, @splat(0)))) continue;
                for (0..8) |k| pixelOver(&dst[i + k], src[(i + k) * 4 ..][0..4]);
            }
        }
        while (i < dst.len) : (i += 1) pixelOver(&dst[i], src[i * 4 ..][0..4]);
    }

    fn pixelOver(d: *u32, sp: *const [4]u8) void {
        if (sp[3] == 0) return;
        if (sp[3] == 255) {
            d.* = 0xFF000000 | (@as(u32, sp[0]) << 16) | (@as(u32, sp[1]) << 8) | @as(u32, sp[2]);
            return;
        }
        const sa = @as(f32, @floatFromInt(sp[3])) / 255.0;
        const dr, const dg, const db, const da = unpackPremul(d.*);
        const inv = 1.0 - sa;
        d.* = packPremul(
            @as(f32, @floatFromInt(sp[0])) / 255.0 * sa + dr * inv,
            @as(f32, @floatFromInt(sp[1])) / 255.0 * sa + dg * inv,
            @as(f32, @floatFromInt(sp[2])) / 255.0 * sa + db * inv,
            sa + da * inv,
        );
    }

    /// Precomputed per-column nearest-neighbour source-x lookup for a scaled blit's row
    /// loop (shared by `blitImage`/`blitMask`): the mapping is the same for every row, so
    /// computing it once instead of per-pixel drops the integer division to O(width) instead
    /// of O(width*height). `null` when the span doesn't fit `buf` — the caller falls back to
    /// the inline per-pixel computation.
    fn scaleXMap(buf: []u32, x0: u32, x1: u32, dst_x: i32, dst_w: u32, src_w: u32) ?[]const u32 {
        const span = x1 - x0;
        if (span > buf.len) return null;
        const m = buf[0..span];
        var px: u32 = x0;
        var i: usize = 0;
        while (px < x1) : (px += 1) {
            const rel_x: u32 = @intCast(@as(i32, @intCast(px)) - dst_x);
            m[i] = @min(src_w - 1, rel_x * src_w / dst_w);
            i += 1;
        }
        return m;
    }

    /// Blit an RGBA8 (straight-alpha, bytes R,G,B,A) sprite into the dst rect, source-over,
    /// nearest-neighbour scaled and honoring clip + canvas [`Format`]. For app icons/thumbnails.
    pub fn blitImage(self: *Canvas, dst_x: i32, dst_y: i32, dst_w: u32, dst_h: u32, src: []const u8, src_w: u32, src_h: u32) void {
        if (self.gl) |g| return g.vtable.blitImage(g.ptr, dst_x, dst_y, dst_w, dst_h, src, src_w, src_h, self.clip);
        if (dst_w == 0 or dst_h == 0 or src_w == 0 or src_h == 0) return;
        const bx0: u32 = @intCast(@max(0, dst_x));
        const by0: u32 = @intCast(@max(0, dst_y));
        const bx1: u32 = @min(self.width, @as(u32, @intCast(@max(0, dst_x + @as(i32, @intCast(dst_w))))));
        const by1: u32 = @min(self.height, @as(u32, @intCast(@max(0, dst_y + @as(i32, @intCast(dst_h))))));
        const x0, const y0, const x1, const y1 = self.clipBounds(bx0, by0, bx1, by1);
        if (x0 >= x1 or y0 >= y1) return;
        self.addDamage(x0, y0, x1, y1);

        var stack_sx_buf: [8192]u32 = undefined;
        const sx_map = scaleXMap(&stack_sx_buf, x0, x1, dst_x, dst_w, src_w);

        var py: u32 = y0;
        while (py < y1) : (py += 1) {
            const rel_y: u32 = @intCast(@as(i32, @intCast(py)) - dst_y);
            const sy = @min(src_h - 1, rel_y * src_h / dst_h);
            const row = self.pixels[@as(usize, py) * self.width ..][0..self.width];
            var px: u32 = x0;
            while (px < x1) : (px += 1) {
                const sx = if (sx_map) |m| m[px - x0] else blk: {
                    const rel_x: u32 = @intCast(@as(i32, @intCast(px)) - dst_x);
                    break :blk @min(src_w - 1, rel_x * src_w / dst_w);
                };
                const si = (@as(usize, sy) * src_w + sx) * 4;
                const a = src[si + 3];
                if (a == 0) continue;
                row[px] = self.overColorU8(row[px], src[si], src[si + 1], src[si + 2], a);
            }
        }
    }

    /// Come [`blitImage`], ma **con gli angoli arrotondati**: l'alpha del sorgente viene
    /// moltiplicata per la copertura della stessa SDF che disegna i pannelli. Serve a una cosa
    /// sola, ma è quella che distingue una griglia disegnata da una griglia incollata: una
    /// miniatura quadrata dentro una tessera tonda mostra quattro angoli che sbordano, e non
    /// c'è palette che tenga. Il costo è la SDF, e solo dove serve — l'interno è blit puro.
    pub fn blitImageRounded(self: *Canvas, dst_x: i32, dst_y: i32, dst_w: u32, dst_h: u32, src: []const u8, src_w: u32, src_h: u32, radius: f32) void {
        if (dst_w == 0 or dst_h == 0 or src_w == 0 or src_h == 0) return;
        if (radius <= 0.5) return self.blitImage(dst_x, dst_y, dst_w, dst_h, src, src_w, src_h);
        std.debug.assert(self.gl == null); // no GL path yet — see `GlBackend`'s doc
        const bx0: u32 = @intCast(@max(0, dst_x));
        const by0: u32 = @intCast(@max(0, dst_y));
        const bx1: u32 = @min(self.width, @as(u32, @intCast(@max(0, dst_x + @as(i32, @intCast(dst_w))))));
        const by1: u32 = @min(self.height, @as(u32, @intCast(@max(0, dst_y + @as(i32, @intCast(dst_h))))));
        const x0, const y0, const x1, const y1 = self.clipBounds(bx0, by0, bx1, by1);
        if (x0 >= x1 or y0 >= y1) return;
        self.addDamage(x0, y0, x1, y1);
        const inv: f32 = 1.0 / 255.0;
        const rx: f32 = @floatFromInt(dst_x);
        const ry: f32 = @floatFromInt(dst_y);
        const rw: f32 = @floatFromInt(dst_w);
        const rh: f32 = @floatFromInt(dst_h);
        // Passo di campionamento in virgola fissa 16.16: `rel_x * src_w / dst_w` sarebbe una
        // DIVISIONE INTERA per pixel — su una griglia di miniature, decine di migliaia a frame.
        const step_x: u32 = (src_w << 16) / dst_w;
        var py: u32 = y0;
        while (py < y1) : (py += 1) {
            const fy = @as(f32, @floatFromInt(py)) + 0.5;
            const rel_y: u32 = @intCast(@as(i32, @intCast(py)) - dst_y);
            const sy = @min(src_h - 1, rel_y * src_h / dst_h);
            const src_row = src[@as(usize, sy) * src_w * 4 ..];
            const row = self.pixels[@as(usize, py) * self.width ..][0..self.width];
            const s0, const s1 = self.fullSpan(fy, rx, ry, rw, rh, radius, x0, x1);
            var px: u32 = x0;
            while (px < x1) : (px += 1) {
                const cov = if (px >= s0 and px < s1)
                    1.0
                else
                    coverage(roundedRectSdf(@as(f32, @floatFromInt(px)) + 0.5, fy, rx, ry, rw, rh, radius));
                if (cov <= 0.0) continue;
                const rel_x: u32 = @intCast(@as(i32, @intCast(px)) - dst_x);
                const sx = @min(src_w - 1, (rel_x * step_x) >> 16);
                const si = sx * 4;
                const a = @as(f32, @floatFromInt(src_row[si + 3])) * inv * cov;
                if (a <= 0.0) continue;
                row[px] = self.overColor(
                    row[px],
                    @as(f32, @floatFromInt(src_row[si])) * inv,
                    @as(f32, @floatFromInt(src_row[si + 1])) * inv,
                    @as(f32, @floatFromInt(src_row[si + 2])) * inv,
                    a,
                );
            }
        }
    }

    /// Come [`blitImage`] ma il sorgente è una MASCHERA (conta solo l'alpha), tinta da
    /// `tint`. Per le icone-maschera (UI): niente buffer tinto transiente lato chiamante
    /// (che sul backend GL sarebbe un puntatore penzolante/collidente).
    pub fn blitMask(self: *Canvas, dst_x: i32, dst_y: i32, dst_w: u32, dst_h: u32, src: []const u8, src_w: u32, src_h: u32, tint: Color) void {
        if (self.gl) |g| return g.vtable.blitMask(g.ptr, dst_x, dst_y, dst_w, dst_h, src, src_w, src_h, tint, self.clip);
        if (dst_w == 0 or dst_h == 0 or src_w == 0 or src_h == 0) return;
        const bx0: u32 = @intCast(@max(0, dst_x));
        const by0: u32 = @intCast(@max(0, dst_y));
        const bx1: u32 = @min(self.width, @as(u32, @intCast(@max(0, dst_x + @as(i32, @intCast(dst_w))))));
        const by1: u32 = @min(self.height, @as(u32, @intCast(@max(0, dst_y + @as(i32, @intCast(dst_h))))));
        const x0, const y0, const x1, const y1 = self.clipBounds(bx0, by0, bx1, by1);
        if (x0 >= x1 or y0 >= y1) return;
        self.addDamage(x0, y0, x1, y1);

        var stack_sx_buf: [8192]u32 = undefined;
        const sx_map = scaleXMap(&stack_sx_buf, x0, x1, dst_x, dst_w, src_w);

        const inv: f32 = 1.0 / 255.0;
        var py: u32 = y0;
        while (py < y1) : (py += 1) {
            const rel_y: u32 = @intCast(@as(i32, @intCast(py)) - dst_y);
            const sy = @min(src_h - 1, rel_y * src_h / dst_h);
            const row = self.pixels[@as(usize, py) * self.width ..][0..self.width];
            var px: u32 = x0;
            while (px < x1) : (px += 1) {
                const sx = if (sx_map) |m| m[px - x0] else blk: {
                    const rel_x: u32 = @intCast(@as(i32, @intCast(px)) - dst_x);
                    break :blk @min(src_w - 1, rel_x * src_w / dst_w);
                };
                const a = src[(@as(usize, sy) * src_w + sx) * 4 + 3];
                if (a == 0) continue;
                row[px] = self.overColor(row[px], tint.r, tint.g, tint.b, @as(f32, @floatFromInt(a)) * inv * tint.a);
            }
        }
    }

    /// Like [`blitImage`] but rotated by `angle` radians about the dst-rect centre. Inverse-
    /// rotates each output pixel back into the sprite; nearest-neighbour, alpha-over, clipped.
    pub fn blitImageRot(self: *Canvas, dx: f32, dy: f32, dw: f32, dh: f32, src: []const u8, src_w: u32, src_h: u32, angle: f32) void {
        if (self.gl) |g| return g.vtable.blitImageRot(g.ptr, dx, dy, dw, dh, src, src_w, src_h, angle, self.clip);
        if (dw <= 0 or dh <= 0 or src_w == 0 or src_h == 0) return;
        const cx = dx + dw * 0.5;
        const cy = dy + dh * 0.5;
        const hd = 0.5 * @sqrt(dw * dw + dh * dh); // half-diagonal → bounding box
        const bx0: u32 = @intFromFloat(@max(0.0, @floor(cx - hd)));
        const by0: u32 = @intFromFloat(@max(0.0, @floor(cy - hd)));
        const bx1: u32 = @min(self.width, @as(u32, @intFromFloat(@max(0.0, @ceil(cx + hd)))));
        const by1: u32 = @min(self.height, @as(u32, @intFromFloat(@max(0.0, @ceil(cy + hd)))));
        const x0, const y0, const x1, const y1 = self.clipBounds(bx0, by0, bx1, by1);
        if (x0 >= x1 or y0 >= y1) return;
        self.addDamage(x0, y0, x1, y1);

        const ca = @cos(-angle);
        const sa = @sin(-angle);
        const inv_dw = 1.0 / dw;
        const inv_dh = 1.0 / dh;
        const half_dw = dw * 0.5;
        const half_dh = dh * 0.5;
        const src_w_f = @as(f32, @floatFromInt(src_w));
        const src_h_f = @as(f32, @floatFromInt(src_h));

        var py: u32 = y0;
        while (py < y1) : (py += 1) {
            const ry = @as(f32, @floatFromInt(py)) + 0.5 - cy;
            const row = self.pixels[@as(usize, py) * self.width ..][0..self.width];
            var px: u32 = x0;
            while (px < x1) : (px += 1) {
                const rx = @as(f32, @floatFromInt(px)) + 0.5 - cx;
                const lx = rx * ca - ry * sa; // inverse-rotate into local dst space
                const ly = rx * sa + ry * ca;
                const u = (lx + half_dw) * inv_dw;
                const v = (ly + half_dh) * inv_dh;
                if (u < 0 or u >= 1 or v < 0 or v >= 1) continue;
                const sx: u32 = @min(src_w - 1, @as(u32, @intFromFloat(u * src_w_f)));
                const sy: u32 = @min(src_h - 1, @as(u32, @intFromFloat(v * src_h_f)));
                const si = (@as(usize, sy) * src_w + sx) * 4;
                const a = src[si + 3];
                if (a == 0) continue;
                row[px] = self.overColorU8(row[px], src[si], src[si + 1], src[si + 2], a);
            }
        }
    }

    /// Fill a rounded rect with a straight-alpha color (source-over). For decorative
    /// content drawn by apps that don't push zicro frames.
    /// Fill a CONCAVE fillet (Chrome-tab-style flare): a `size`×`size` square at (x,y)
    /// where pixels at distance >= `size` from the center (cx,cy) are filled → concave arc with AA.
    /// With cx,cy at the square's outer-top corner you get the wing that widens the tab at the bottom.
    pub fn fillConcaveCorner(self: *Canvas, x: f32, y: f32, size: f32, cx: f32, cy: f32, color: Color) void {
        if (self.gl) |g| return g.vtable.fillConcaveCorner(g.ptr, x, y, size, cx, cy, color, self.clip);
        const bx0: u32 = @intFromFloat(@max(0.0, @floor(x)));
        const by0: u32 = @intFromFloat(@max(0.0, @floor(y)));
        const bx1: u32 = @min(self.width, @as(u32, @intFromFloat(@max(0.0, @ceil(x + size)))));
        const by1: u32 = @min(self.height, @as(u32, @intFromFloat(@max(0.0, @ceil(y + size)))));
        const x0, const y0, const x1, const y1 = self.clipBounds(bx0, by0, bx1, by1);
        if (x0 >= x1 or y0 >= y1) return;
        self.addDamage(x0, y0, x1, y1);
        var py: u32 = y0;
        while (py < y1) : (py += 1) {
            const fy = @as(f32, @floatFromInt(py)) + 0.5;
            const row = self.pixels[@as(usize, py) * self.width ..][0..self.width];
            var px: u32 = x0;
            while (px < x1) : (px += 1) {
                const fx = @as(f32, @floatFromInt(px)) + 0.5;
                const dx = fx - cx;
                const dy = fy - cy;
                const dist = @sqrt(dx * dx + dy * dy);
                const cov = coverage(size - dist);
                if (cov <= 0.0) continue;
                row[px] = self.overColor(row[px], color.r, color.g, color.b, color.a * cov);
            }
        }
    }
    pub fn fillRoundedRect(self: *Canvas, x: f32, y: f32, w: f32, h: f32, radius: f32, color: Color) void {
        if (self.gl) |g| return g.vtable.fillRoundedRect(g.ptr, x, y, w, h, radius, color, self.clip);
        const bx0: u32 = @intFromFloat(@max(0.0, @floor(x - 1)));
        const by0: u32 = @intFromFloat(@max(0.0, @floor(y - 1)));
        const bx1: u32 = @min(self.width, @as(u32, @intFromFloat(@max(0.0, @ceil(x + w + 1)))));
        const by1: u32 = @min(self.height, @as(u32, @intFromFloat(@max(0.0, @ceil(y + h + 1)))));
        const x0, const y0, const x1, const y1 = self.clipBounds(bx0, by0, bx1, by1);
        if (x0 >= x1 or y0 >= y1) return;
        self.addDamage(x0, y0, x1, y1);
        // Interior fast-path: beyond a margin (radius+0.5) from every edge the coverage is
        // EXACTLY 1.0 (neither corner curve nor edge AA) → skip the SDF/@sqrt there. For
        // large fills (backdrop, stage, panels) that's the vast majority of the pixels:
        // per-pixel sqrt → plain blend. Identical output (cov=1 on both paths).
        const solid: ?u32 = if (color.a >= 1.0) self.packOpaque(color.r, color.g, color.b) else null;
        var py: u32 = y0;
        while (py < y1) : (py += 1) {
            const fy = @as(f32, @floatFromInt(py)) + 0.5;
            const row = self.pixels[@as(usize, py) * self.width ..][0..self.width];
            // La corsa a copertura PIENA di questa riga (vedi fullSpan): tutto il resto della
            // riga sta in un angolo o sul filo del bordo, ed è l'unico posto dove serve la SDF.
            const s0, const s1 = self.fullSpan(fy, x, y, w, h, radius, x0, x1);
            if (s1 > s0) {
                if (solid) |s| @memset(row[s0..s1], s) else {
                    var px: u32 = s0;
                    while (px < s1) : (px += 1) row[px] = self.overColor(row[px], color.r, color.g, color.b, color.a);
                }
            }
            var px: u32 = x0;
            while (px < x1) : (px += 1) {
                if (px >= s0 and px < s1) continue; // già coperto sopra
                const fx = @as(f32, @floatFromInt(px)) + 0.5;
                const cov = coverage(roundedRectSdf(fx, fy, x, y, w, h, radius));
                if (cov <= 0.0) continue;
                row[px] = self.overColor(row[px], color.r, color.g, color.b, color.a * cov);
            }
        }
    }

    /// Erase a rounded rect to transparent (destination-out, antialiased edges): a hole
    /// through which a surface stacked BELOW this one shows — the dmabuf video plane.
    /// Premultiplied pixels scale whole; straight ones lose only alpha.
    pub fn eraseRoundedRect(self: *Canvas, x: f32, y: f32, w: f32, h: f32, radius: f32) void {
        std.debug.assert(self.gl == null); // CPU canvases only, like `blitRgba`
        const bx0: u32 = @intFromFloat(@max(0.0, @floor(x - 1)));
        const by0: u32 = @intFromFloat(@max(0.0, @floor(y - 1)));
        const bx1: u32 = @min(self.width, @as(u32, @intFromFloat(@max(0.0, @ceil(x + w + 1)))));
        const by1: u32 = @min(self.height, @as(u32, @intFromFloat(@max(0.0, @ceil(y + h + 1)))));
        const x0, const y0, const x1, const y1 = self.clipBounds(bx0, by0, bx1, by1);
        if (x0 >= x1 or y0 >= y1) return;
        self.addDamage(x0, y0, x1, y1);
        var py: u32 = y0;
        while (py < y1) : (py += 1) {
            const fy = @as(f32, @floatFromInt(py)) + 0.5;
            const row = self.pixels[@as(usize, py) * self.width ..][0..self.width];
            const s0, const s1 = self.fullSpan(fy, x, y, w, h, radius, x0, x1);
            if (s1 > s0) @memset(row[s0..s1], 0);
            var px: u32 = x0;
            while (px < x1) : (px += 1) {
                if (px >= s0 and px < s1) continue;
                const fx = @as(f32, @floatFromInt(px)) + 0.5;
                const cov = coverage(roundedRectSdf(fx, fy, x, y, w, h, radius));
                if (cov <= 0.0) continue;
                row[px] = eraseBy(row[px], 1.0 - cov, self.format);
            }
        }
    }

    fn eraseBy(px: u32, keep: f32, format: Format) u32 {
        const k: u32 = @intFromFloat(@round(std.math.clamp(keep, 0.0, 1.0) * 256.0));
        switch (format) {
            .argb_premul => {
                const rb = ((px & 0x00ff00ff) * k >> 8) & 0x00ff00ff;
                const ag = (((px >> 8) & 0x00ff00ff) * k) & 0xff00ff00;
                return rb | ag;
            },
            .rgba_straight => {
                const a = (px >> 24) * k >> 8;
                return (px & 0x00ffffff) | (a << 24);
            },
        }
    }

    /// L'intervallo di colonne `[s0, s1)` in cui, su questa riga, la copertura del rettangolo
    /// arrotondato è **esattamente 1** — l'unico modo per non pagare una `@sqrt` per pixel su
    /// una forma che di curvo ha solo quattro angoli.
    ///
    /// La prima versione di questa ottimizzazione escludeva un bordo di `raggio+0.5` su tutti
    /// e quattro i lati: su una tessera di 170 px con raggio 27 quel bordo è **metà** della
    /// tessera, e lì la SDF girava lo stesso — 40 ms a frame per riempire dei quadrati.
    /// La geometria dice altro: la copertura è piena ovunque tranne che nei quattro dischi
    /// d'angolo (e sul mezzo pixel di antialiasing lungo i bordi dritti). Quindi:
    ///
    ///   * riga dentro la fascia centrale (`y+r .. y+h-r`) → pieno da `x+0.5` a `x+w-0.5`;
    ///   * riga nella fascia d'angolo → pieno solo da `x+r` a `x+w-r`, e le due code passano
    ///     dalla SDF perché lì c'è davvero la curva;
    ///   * riga fuori dal rettangolo (o nel mezzo pixel di bordo) → nessuna corsa piena.
    fn fullSpan(self: *const Canvas, fy: f32, x: f32, y: f32, w: f32, h: f32, radius: f32, x0: u32, x1: u32) struct { u32, u32 } {
        if (fy < y + 0.5 or fy > y + h - 0.5) return .{ x0, x0 }; // riga di solo antialiasing
        const corner_row = fy < y + radius or fy > y + h - radius;
        const f0 = if (corner_row) x + radius else x + 0.5;
        const f1 = if (corner_row) x + w - radius else x + w - 0.5;
        if (f1 <= f0) return .{ x0, x0 };
        // Centro pixel `px + 0.5` dentro [f0, f1] ⟺ px ∈ [ceil(f0-0.5), floor(f1-0.5)].
        const a: u32 = std.math.clamp(@as(u32, @intFromFloat(@max(0.0, @ceil(f0 - 0.5)))), x0, x1);
        const b: u32 = std.math.clamp(@as(u32, @intFromFloat(@max(0.0, @floor(f1 - 0.5) + 1))), x0, x1);
        _ = self;
        return .{ a, @max(a, b) };
    }

    /// Fill a rounded rect with independent corner radii (source-over, honoring the
    /// canvas [`Format`]). Same primitive as [`fillRoundedRect`] but takes a [`Corners`]
    /// — for tabs, sheet headers and any panel that rounds only some corners.
    pub fn fillRoundedRectPerCorner(self: *Canvas, x: f32, y: f32, w: f32, h: f32, corners: Corners, color: Color) void {
        if (self.gl) |g| return g.vtable.fillRoundedRectPerCorner(g.ptr, x, y, w, h, corners, color, self.clip);
        const bx0: u32 = @intFromFloat(@max(0.0, @floor(x - 1)));
        const by0: u32 = @intFromFloat(@max(0.0, @floor(y - 1)));
        const bx1: u32 = @min(self.width, @as(u32, @intFromFloat(@max(0.0, @ceil(x + w + 1)))));
        const by1: u32 = @min(self.height, @as(u32, @intFromFloat(@max(0.0, @ceil(y + h + 1)))));
        const x0, const y0, const x1, const y1 = self.clipBounds(bx0, by0, bx1, by1);
        // Stesso fast-path interno di fillRoundedRect, con margine = max raggio d'angolo.
        const m = @max(@max(corners.nw, corners.ne), @max(corners.se, corners.sw)) + 0.5;
        const iy0 = y + m;
        const iy1 = y + h - m;
        const ix0 = x + m;
        const ix1 = x + w - m;
        var py: u32 = y0;
        while (py < y1) : (py += 1) {
            const fy = @as(f32, @floatFromInt(py)) + 0.5;
            const row = self.pixels[@as(usize, py) * self.width ..][0..self.width];
            const interior_row = fy >= iy0 and fy <= iy1;
            var px: u32 = x0;
            while (px < x1) : (px += 1) {
                const fx = @as(f32, @floatFromInt(px)) + 0.5;
                const cov = if (interior_row and fx >= ix0 and fx <= ix1) 1.0 else coverage(roundedRectSdfPerCorner(fx, fy, x, y, w, h, corners));
                if (cov <= 0.0) continue;
                row[px] = self.overColor(row[px], color.r, color.g, color.b, color.a * cov);
            }
        }
    }

    /// Fill a rounded rect with a **vertical gradient** from `top` (at `y`) to `bottom`
    /// (at `y+h`), the two straight colors lerped per scanline. Same AA/SDF coverage and
    /// [`Format`] handling as [`fillRoundedRect`]; the depth cue widgets use for a subtle
    /// top-sheen (macOS) or a tonal accent (the signature theme). Pass equal colors for a
    /// flat fill (a no-op gradient).
    pub fn fillRoundedRectVGradient(self: *Canvas, x: f32, y: f32, w: f32, h: f32, radius: f32, top: Color, bottom: Color) void {
        if (self.gl) |g| return g.vtable.fillRoundedRectVGradient(g.ptr, x, y, w, h, radius, top, bottom, self.clip);
        const bx0: u32 = @intFromFloat(@max(0.0, @floor(x - 1)));
        const by0: u32 = @intFromFloat(@max(0.0, @floor(y - 1)));
        const bx1: u32 = @min(self.width, @as(u32, @intFromFloat(@max(0.0, @ceil(x + w + 1)))));
        const by1: u32 = @min(self.height, @as(u32, @intFromFloat(@max(0.0, @ceil(y + h + 1)))));
        const x0, const y0, const x1, const y1 = self.clipBounds(bx0, by0, bx1, by1);
        const inv_h = if (h > 0.0) 1.0 / h else 0.0;
        // Same interior fast-path as `fillRoundedRect`: past `radius+0.5` from every edge
        // the coverage is exactly 1, so neither the SDF nor its @sqrt is needed. And since
        // a vertical gradient is CONSTANT along a scanline, an opaque interior row isn't a
        // blend loop at all — it's one @memset. A full-screen backdrop is the commonest
        // fill in any UI: it must cost a memory write per pixel, nothing more.
        var py: u32 = y0;
        while (py < y1) : (py += 1) {
            const fy = @as(f32, @floatFromInt(py)) + 0.5;
            // Gradient parameter is constant across the scanline: lerp the color once.
            const g = std.math.clamp((fy - y) * inv_h, 0.0, 1.0);
            const cr = top.r + (bottom.r - top.r) * g;
            const cg = top.g + (bottom.g - top.g) * g;
            const cb = top.b + (bottom.b - top.b) * g;
            const ca = top.a + (bottom.a - top.a) * g;
            const row = self.pixels[@as(usize, py) * self.width ..][0..self.width];
            const s0, const s1 = self.fullSpan(fy, x, y, w, h, radius, x0, x1);

            if (s1 > s0) {
                if (ca >= 1.0) {
                    @memset(row[s0..s1], self.packOpaque(cr, cg, cb));
                } else {
                    var px: u32 = s0;
                    while (px < s1) : (px += 1) row[px] = self.overColor(row[px], cr, cg, cb, ca);
                }
            }
            self.gradEdge(row, x0, s0, fy, x, y, w, h, radius, cr, cg, cb, ca);
            self.gradEdge(row, s1, x1, fy, x, y, w, h, radius, cr, cg, cb, ca);
        }
    }

    /// The antialiased sliver of a gradient scanline left of/right of the memset interior.
    fn gradEdge(self: *const Canvas, row: []u32, from: u32, to: u32, fy: f32, x: f32, y: f32, w: f32, h: f32, radius: f32, cr: f32, cg: f32, cb: f32, ca: f32) void {
        var px: u32 = from;
        while (px < to) : (px += 1) {
            const fx = @as(f32, @floatFromInt(px)) + 0.5;
            const cov = coverage(roundedRectSdf(fx, fy, x, y, w, h, radius));
            if (cov <= 0.0) continue;
            row[px] = self.overColor(row[px], cr, cg, cb, ca * cov);
        }
    }

    /// Paint a **soft drop shadow** for the rounded rect `(x,y,w,h,radius)`: solid under
    /// the shape (the widget's own fill, drawn on top afterward, hides it) and a smooth
    /// `blur`-wide penumbra fading outward, offset down by `offset_y`. This is the
    /// elevation lever — the analytic falloff of the same SDF the fill uses, so shadow and
    /// shape share one silhouette. `color.a` is the peak opacity. Honors [`Format`].
    pub fn dropShadowRoundedRect(self: *Canvas, x: f32, y: f32, w: f32, h: f32, radius: f32, blur: f32, offset_y: f32, color: Color) void {
        if (color.a <= 0.0) return;
        std.debug.assert(self.gl == null); // no GL path yet — see `GlBackend`'s doc
        const b = @max(blur, 0.5);
        const sy = y + offset_y;
        const pad = b + 1.0;
        const bx0: u32 = @intFromFloat(@max(0.0, @floor(x - pad)));
        const by0: u32 = @intFromFloat(@max(0.0, @floor(sy - pad)));
        const bx1: u32 = @min(self.width, @as(u32, @intFromFloat(@max(0.0, @ceil(x + w + pad)))));
        const by1: u32 = @min(self.height, @as(u32, @intFromFloat(@max(0.0, @ceil(sy + h + pad)))));
        const x0, const y0, const x1, const y1 = self.clipBounds(bx0, by0, bx1, by1);
        var py: u32 = y0;
        while (py < y1) : (py += 1) {
            const fy = @as(f32, @floatFromInt(py)) + 0.5;
            const row = self.pixels[@as(usize, py) * self.width ..][0..self.width];
            var px: u32 = x0;
            while (px < x1) : (px += 1) {
                const fx = @as(f32, @floatFromInt(px)) + 0.5;
                const d = roundedRectSdf(fx, fy, x, sy, w, h, radius);
                // Solid at/inside the edge, smooth falloff to zero over `blur` outside.
                const shade = 1.0 - smoothstep(0.0, b, @max(d, 0.0));
                if (shade <= 0.0) continue;
                row[px] = self.overColor(row[px], color.r, color.g, color.b, color.a * shade);
            }
        }
    }

    /// Stroke a circular arc from angle `a0` to `a1` (radians, 0 = +x, growing clockwise
    /// in screen space) at radius `radius` around `(cx,cy)`, as a rounded stroke of the
    /// given `width`. The arc is flattened into short capsule segments and the whole span
    /// is composited with a single coverage per pixel (min distance over the segments), so
    /// the joints never darken from double-blending. Honors the canvas [`Format`].
    pub fn drawArc(self: *Canvas, cx: f32, cy: f32, radius: f32, width: f32, a0: f32, a1: f32, color: Color) void {
        std.debug.assert(self.gl == null); // no GL path yet — see `GlBackend`'s doc
        const max_pts = 33;
        // One segment per ~12°, clamped to the buffer we have; at least a couple.
        const span = @abs(a1 - a0);
        const want: usize = @intFromFloat(@ceil(span / (std.math.pi / 15.0)));
        const segs = std.math.clamp(want, 2, max_pts - 1);
        var pts: [max_pts][2]f32 = undefined;
        var i: usize = 0;
        while (i <= segs) : (i += 1) {
            const t = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(segs));
            const a = a0 + (a1 - a0) * t;
            pts[i] = .{ cx + radius * @cos(a), cy + radius * @sin(a) };
        }

        const r = width / 2.0;
        const sag = radius * (1.0 - @cos(std.math.pi / 30.0));
        const pad = radius + r + 1.0;
        const bx0: u32 = @intFromFloat(@max(0.0, @floor(cx - pad)));
        const by0: u32 = @intFromFloat(@max(0.0, @floor(cy - pad)));
        const bx1: u32 = @min(self.width, @as(u32, @intFromFloat(@max(0.0, @ceil(cx + pad)))));
        const by1: u32 = @min(self.height, @as(u32, @intFromFloat(@max(0.0, @ceil(cy + pad)))));
        const x0, const y0, const x1, const y1 = self.clipBounds(bx0, by0, bx1, by1);
        var py: u32 = y0;
        while (py < y1) : (py += 1) {
            const fy = @as(f32, @floatFromInt(py)) + 0.5;
            const row = self.pixels[@as(usize, py) * self.width ..][0..self.width];
            var px: u32 = x0;
            while (px < x1) : (px += 1) {
                const fx = @as(f32, @floatFromInt(px)) + 0.5;
                // Ring-band early-out: every segment lies on the circle, so a pixel
                // farther than the stroke half-width (+AA) from the ring can never get
                // ink — skip the whole segment loop (one sqrt instead of up to 32).
                // The bounding box is mostly interior/exterior; the spinner runs at 60Hz.
                const dcx = fx - cx;
                const dcy = fy - cy;
                const dc = @sqrt(dcx * dcx + dcy * dcy);
                // The chords dip inside the circle by up to the sagitta
                // (radius·(1−cos 6°) at 12°/segment) — widen the band so
                // large-radius arcs keep their inner AA pixels.
                if (@abs(dc - radius) - r > 0.5 + sag) continue;
                var d: f32 = std.math.floatMax(f32);
                var s: usize = 0;
                while (s < segs) : (s += 1) {
                    d = @min(d, segmentSdf(fx, fy, pts[s][0], pts[s][1], pts[s + 1][0], pts[s + 1][1]));
                }
                const cov = coverage(d - r);
                if (cov <= 0.0) continue;
                row[px] = self.overColor(row[px], color.r, color.g, color.b, color.a * cov);
            }
        }
    }

    /// Draw an indeterminate loading spinner: a rotating arc whose length breathes,
    /// exactly egui's `Spinner` geometry driven by an elapsed-time `phase` (seconds).
    /// Feed a monotonic clock; the caller owns the tick, so this stays a pure primitive.
    pub fn drawSpinner(self: *Canvas, cx: f32, cy: f32, radius: f32, width: f32, phase: f32, color: Color) void {
        const start = phase * std.math.tau;
        const end = start + (240.0 * std.math.pi / 180.0) * @sin(phase);
        self.drawArc(cx, cy, radius, width, start, end, color);
    }

    /// Draw a determinate progress bar: a rounded `track` the full width, overlaid by a
    /// rounded `fill` covering `progress` (clamped 0..1) of it. `radius` rounds both (pass
    /// `h/2` for a pill). Honors the canvas [`Format`].
    pub fn fillProgressBar(self: *Canvas, x: f32, y: f32, w: f32, h: f32, radius: f32, progress: f32, track: Color, fill: Color) void {
        self.fillRoundedRect(x, y, w, h, radius, track);
        const p = std.math.clamp(progress, 0.0, 1.0);
        const fw = w * p;
        // Below a pill's width the fill would render as a lens; skip it so an empty bar
        // reads as empty rather than as a stray dot.
        if (fw < @min(w, 2.0 * radius) - 0.5 and p < 1.0 and fw < 1.0) return;
        self.fillRoundedRect(x, y, @max(fw, 2.0 * radius), h, radius, fill);
    }

    /// Draw an indeterminate progress bar: a rounded `track` with a `fill` chunk that
    /// sweeps back and forth, driven by an elapsed-time `phase` (seconds). The chunk is a
    /// third of the track and eases at the ends (a sine sweep), so it feels alive at rest.
    pub fn fillProgressBarIndeterminate(self: *Canvas, x: f32, y: f32, w: f32, h: f32, radius: f32, phase: f32, track: Color, fill: Color) void {
        self.fillRoundedRect(x, y, w, h, radius, track);
        const chunk = w / 3.0;
        // Sine sweep of the chunk's left edge across the free travel [0, w-chunk].
        const travel = @max(0.0, w - chunk);
        const s = (1.0 - @cos(phase * 2.0)) / 2.0; // 0..1, eased at both ends
        const fx = x + travel * s;
        const saved = self.setClip(
            @intFromFloat(@max(0.0, x)),
            @intFromFloat(@max(0.0, y)),
            @intFromFloat(@max(0.0, w)),
            @intFromFloat(@max(0.0, h)),
        );
        defer self.clip = saved;
        self.fillRoundedRect(fx, y, chunk, h, radius, fill);
    }

    /// Stroke the line segment `a`→`b` as a rounded (capsule) stroke of the given
    /// `width`, anti-aliased and source-over composited. The building block for the
    /// procedural window-control glyphs (✕, –). Honors the canvas [`Format`].
    pub fn strokeSegment(self: *Canvas, ax: f32, ay: f32, bx: f32, by: f32, width: f32, color: Color) void {
        if (self.gl) |g| return g.vtable.strokeSegment(g.ptr, ax, ay, bx, by, width, color, self.clip);
        const r = width / 2.0;
        const minx = @min(ax, bx) - r - 1.0;
        const miny = @min(ay, by) - r - 1.0;
        const maxx = @max(ax, bx) + r + 1.0;
        const maxy = @max(ay, by) + r + 1.0;
        const bx0: u32 = @intFromFloat(@max(0.0, @floor(minx)));
        const by0: u32 = @intFromFloat(@max(0.0, @floor(miny)));
        const bx1: u32 = @min(self.width, @as(u32, @intFromFloat(@max(0.0, @ceil(maxx)))));
        const by1: u32 = @min(self.height, @as(u32, @intFromFloat(@max(0.0, @ceil(maxy)))));
        const x0, const y0, const x1, const y1 = self.clipBounds(bx0, by0, bx1, by1);
        var py: u32 = y0;
        while (py < y1) : (py += 1) {
            const fy = @as(f32, @floatFromInt(py)) + 0.5;
            const row = self.pixels[@as(usize, py) * self.width ..][0..self.width];
            var px: u32 = x0;
            while (px < x1) : (px += 1) {
                const fx = @as(f32, @floatFromInt(px)) + 0.5;
                const cov = coverage(segmentSdf(fx, fy, ax, ay, bx, by) - r);
                if (cov <= 0.0) continue;
                row[px] = self.overColor(row[px], color.r, color.g, color.b, color.a * cov);
            }
        }
    }

    /// Stroke the outline of a rounded rect: coverage of `|sdf| - stroke/2`, so the fill
    /// stays hollow. The maximize ▢ and the restore double-square are drawn with this.
    /// Honors the canvas [`Format`].
    pub fn strokeRoundedRect(self: *Canvas, x: f32, y: f32, w: f32, h: f32, radius: f32, stroke: f32, color: Color) void {
        if (self.gl) |g| return g.vtable.strokeRoundedRect(g.ptr, x, y, w, h, radius, stroke, color, self.clip);
        const hs = stroke / 2.0;
        const bx0: u32 = @intFromFloat(@max(0.0, @floor(x - hs - 1)));
        const by0: u32 = @intFromFloat(@max(0.0, @floor(y - hs - 1)));
        const bx1: u32 = @min(self.width, @as(u32, @intFromFloat(@max(0.0, @ceil(x + w + hs + 1)))));
        const by1: u32 = @min(self.height, @as(u32, @intFromFloat(@max(0.0, @ceil(y + h + hs + 1)))));
        const x0, const y0, const x1, const y1 = self.clipBounds(bx0, by0, bx1, by1);
        var py: u32 = y0;
        while (py < y1) : (py += 1) {
            const fy = @as(f32, @floatFromInt(py)) + 0.5;
            const row = self.pixels[@as(usize, py) * self.width ..][0..self.width];
            var px: u32 = x0;
            while (px < x1) : (px += 1) {
                const fx = @as(f32, @floatFromInt(px)) + 0.5;
                const cov = coverage(@abs(roundedRectSdf(fx, fy, x, y, w, h, radius)) - hs);
                if (cov <= 0.0) continue;
                row[px] = self.overColor(row[px], color.r, color.g, color.b, color.a * cov);
            }
        }
    }

    /// Draws `s` with `font` starting at `x` (left edge) and `baseline_y` (the
    /// text baseline), advancing the pen glyph by glyph. Composites the coverage
    /// over the premultiplied pixels (source-over). Use `font.ascent` to convert
    /// a top edge into a baseline if needed.
    pub fn drawText(self: *Canvas, font: *text.Font, x: i32, baseline_y: i32, s: []const u8, opts: TextOpts) void {
        if (self.gl) |g| return g.vtable.drawText(g.ptr, font, x, baseline_y, s, opts, self.clip);
        var w: text.GlyphWalker = .initAt(font, opts.size, opts.style, s, @floatFromInt(x));
        defer w.deinit();
        while (w.next()) |gp| self.blitGlyph(gp.glyph, gp.pen_x, baseline_y, opts.color);
    }

    /// Blends a glyph's coverage (straight color) onto the premultiplied canvas.
    fn blitGlyph(self: *Canvas, g: *const text.Glyph, pen_x: i32, baseline_y: i32, color: Color) void {
        if (g.bitmap.len == 0) return;
        const gx0 = pen_x + g.xoff;
        const gy0 = baseline_y + g.yoff;
        if (g.w > 0 and g.h > 0) {
            const bx0: u32 = @intCast(@max(0, gx0));
            const by0: u32 = @intCast(@max(0, gy0));
            const bx1: u32 = @min(self.width, @as(u32, @intCast(@max(0, gx0 + g.w))));
            const by1: u32 = @min(self.height, @as(u32, @intCast(@max(0, gy0 + g.h))));
            self.addDamage(bx0, by0, bx1, by1);
        }
        const W: i32 = @intCast(self.width);
        const H: i32 = @intCast(self.height);
        // The text color is constant across the glyph: linearize it once, not per pixel.
        const lin_r = srgbToLinear(color.r);
        const lin_g = srgbToLinear(color.g);
        const lin_b = srgbToLinear(color.b);
        // Il formato del canvas decide DOVE stanno rosso e blu nella parola: ARGB8888 (premul)
        // li tiene a 16 e 0, RGBA8888 (straight, il formato delle surface Android) a 0 e 16.
        // Comporre sempre come premoltiplicato — che è quel che faceva questa funzione —
        // scambia i due canali su un canvas straight: il testo giallo diventava ciano.
        const sh_r: u5 = if (self.format == .argb_premul) 16 else 0;
        const sh_b: u5 = if (self.format == .argb_premul) 0 else 16;
        var gy: i32 = 0;
        while (gy < g.h) : (gy += 1) {
            const py = gy0 + gy;
            if (py < 0 or py >= H) continue;
            var gx: i32 = 0;
            while (gx < g.w) : (gx += 1) {
                const px = gx0 + gx;
                if (px < 0 or px >= W) continue;
                if (!self.inClip(@intCast(px), @intCast(py))) continue;
                const cov = g.bitmap[@intCast(gy * g.w + gx)];
                if (cov == 0) continue;
                // macOS-style stem darkening + coverage → alpha (LUT: coverage is a byte).
                const a0 = smooth_coverage_lut[cov];
                const sa = color.a * a0;
                if (sa <= 0.0) continue;
                const idx = @as(usize, @intCast(py)) * self.width + @as(usize, @intCast(px));
                const p = self.pixels[idx];
                const dr_b: u8 = @truncate(p >> sh_r);
                const dg_b: u8 = @truncate(p >> 8);
                const db_b: u8 = @truncate(p >> sh_b);
                const da_b: u8 = @truncate(p >> 24);
                const inv = 1.0 - sa;
                // Gamma-correct "over": blend RGB in linear light (the premultiplied
                // channels are ~straight over the chrome's opaque panel), then back to
                // sRGB. The alpha stays linear (geometric coverage). Tutto per LUT: la
                // conversione sRGB↔lineare a `pow` costava SEI potenze per pixel di glifo —
                // su una griglia piena di etichette era metà del frame.
                const nr: u32 = linearToSrgbByte(lin_r * sa + srgb_byte_to_linear[dr_b] * inv);
                const ng: u32 = linearToSrgbByte(lin_g * sa + srgb_byte_to_linear[dg_b] * inv);
                const nb: u32 = linearToSrgbByte(lin_b * sa + srgb_byte_to_linear[db_b] * inv);
                const na: u32 = @intFromFloat(@round(std.math.clamp(sa + @as(f32, @floatFromInt(da_b)) / 255.0 * inv, 0.0, 1.0) * 255.0));
                self.pixels[idx] = (na << 24) | (nr << sh_r) | (ng << 8) | (nb << sh_b);
            }
        }
    }
};

test "drawText produces ink and renders a preview" {
    const gpa = std.testing.allocator;
    const W: u32 = 460;
    const H: u32 = 90;
    const pixels = try gpa.alloc(u32, W * H);
    defer gpa.free(pixels);
    // Opaque dark background.
    @memset(pixels, packPremul(0.07, 0.07, 0.1, 1.0));

    var canvas = Canvas.init(pixels, W, H);
    var font = try text.Font.initDefault(gpa);
    defer font.deinit();

    const v = font.vmetrics(34, .bold);
    canvas.drawText(&font, 20, 16 + v.ascent, "zrame text ✓ Ag", .{ .size = 34, .style = .bold, .color = Color.rgba(235, 238, 250, 1.0) });

    // Many pixels differ from the background (the glyphs left ink).
    const bg = packPremul(0.07, 0.07, 0.1, 1.0);
    var ink: usize = 0;
    for (pixels) |p| {
        if (p != bg) ink += 1;
    }
    try std.testing.expect(ink > 100);
}

test "straight-alpha canvas: fillRoundedRect over opaque RGBA8 background" {
    const gpa = std.testing.allocator;
    const W: u32 = 40;
    const H: u32 = 40;
    const pixels = try gpa.alloc(u32, W * H);
    defer gpa.free(pixels);
    // Opaque red background in straight RGBA8 bytes (R=255,G=0,B=0,A=255).
    @memset(pixels, packStraight(1.0, 0.0, 0.0, 1.0));

    var canvas = Canvas.initRgba8(pixels, W, H);
    // Fully opaque white fill over the whole canvas → center pixel becomes white.
    canvas.fillRoundedRect(0, 0, W, H, 4, Color.rgba(255, 255, 255, 1.0));

    const center = pixels[@as(usize, H / 2) * W + W / 2];
    const r, const g, const b, const a = unpackStraight(center);
    try std.testing.expect(r > 0.98 and g > 0.98 and b > 0.98 and a > 0.98);

    // Half-alpha black over the opaque red leaves a *straight* result: alpha stays 1,
    // RGB darkens toward black (0.5*0 + 0.5*red).
    @memset(pixels, packStraight(1.0, 0.0, 0.0, 1.0));
    canvas.fillRoundedRect(0, 0, W, H, 0, Color.rgba(0, 0, 0, 0.5));
    const cr, const cg, const cb, const ca = unpackStraight(pixels[@as(usize, H / 2) * W + W / 2]);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), cr, 0.02);
    try std.testing.expect(cg < 0.02 and cb < 0.02);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), ca, 0.01);
}

test "sdf signs" {
    // Center of a 100x100 rounded rect is deep inside, far corner is outside.
    try std.testing.expect(roundedRectSdf(50, 50, 0, 0, 100, 100, 10) < 0);
    try std.testing.expect(roundedRectSdf(150, 150, 0, 0, 100, 100, 10) > 0);
    // The very corner pixel of the bounding box is outside the rounded shape.
    try std.testing.expect(roundedRectSdf(1, 1, 0, 0, 100, 100, 12) > 0);
}

test "per-corner sdf: uniform matches the single-radius field, asymmetry rounds one corner only" {
    // With all four radii equal, the per-corner field is bit-for-bit the scalar one
    // (this is what keeps the chrome fast-path reference test green).
    var gx: f32 = 0.5;
    while (gx < 100.0) : (gx += 7.0) {
        var gy: f32 = 0.5;
        while (gy < 100.0) : (gy += 7.0) {
            const a = roundedRectSdf(gx, gy, 0, 0, 100, 100, 14);
            const b = roundedRectSdfPerCorner(gx, gy, 0, 0, 100, 100, Corners.all(14));
            try std.testing.expectEqual(a, b);
        }
    }
    // A "tab" (top corners rounded, bottom square): the bottom-left pixel that a big
    // radius would carve away is now *inside* the shape, while the top-left is outside.
    const tab = Corners.top(20);
    try std.testing.expect(roundedRectSdfPerCorner(2, 98, 0, 0, 100, 100, tab) < 0); // bottom-left: square
    try std.testing.expect(roundedRectSdfPerCorner(2, 2, 0, 0, 100, 100, tab) > 0); // top-left: rounded away
}

test "spinner and progress primitives leave ink" {
    const gpa = std.testing.allocator;
    const W: u32 = 120;
    const H: u32 = 60;
    const pixels = try gpa.alloc(u32, W * H);
    defer gpa.free(pixels);

    const bg = packStraight(0.0, 0.0, 0.0, 1.0);
    var canvas = Canvas.initRgba8(pixels, W, H);

    // Spinner: a partial ring, so some pixels change and the very centre stays background.
    @memset(pixels, bg);
    canvas.drawSpinner(30, 30, 18, 4, 0.3, Color.rgba(120, 200, 255, 1.0));
    var ink: usize = 0;
    for (pixels) |p| {
        if (p != bg) ink += 1;
    }
    try std.testing.expect(ink > 20);
    try std.testing.expectEqual(bg, pixels[30 * W + 30]); // hollow centre

    // Determinate bar at 50%: the left edge is filled, past 60% is still track colour.
    @memset(pixels, bg);
    const track = Color.rgba(40, 40, 50, 1.0);
    const fill = Color.rgba(120, 200, 255, 1.0);
    canvas.fillProgressBar(10, 25, 100, 10, 5, 0.5, track, fill);
    const r_lo = unpackStraight(pixels[30 * W + 20]); // ~10% across → filled
    const r_hi = unpackStraight(pixels[30 * W + 100]); // ~90% across → track
    try std.testing.expect(r_lo[2] > r_hi[2]); // fill is bluer (higher B) than the track
}

test "vertical gradient interpolates top→bottom and matches flat fill when colors are equal" {
    const gpa = std.testing.allocator;
    const W: u32 = 60;
    const H: u32 = 60;
    const px = try gpa.alloc(u32, W * H);
    defer gpa.free(px);
    const bg = packStraight(0.0, 0.0, 0.0, 1.0);
    var canvas = Canvas.initRgba8(px, W, H);

    // A gradient from red at the top to blue at the bottom: top row is redder, bottom bluer.
    @memset(px, bg);
    const top = Color.rgba(255, 0, 0, 1.0);
    const bot = Color.rgba(0, 0, 255, 1.0);
    canvas.fillRoundedRectVGradient(6, 6, 48, 48, 6, top, bot);
    const near_top = unpackStraight(px[12 * W + 30]);
    const near_bot = unpackStraight(px[48 * W + 30]);
    try std.testing.expect(near_top[0] > near_bot[0]); // more red up top
    try std.testing.expect(near_bot[2] > near_top[2]); // more blue at the bottom

    // Equal endpoints must be byte-identical to the flat rounded-rect fill.
    const flat = Color.rgba(90, 140, 210, 0.8);
    const a = try gpa.alloc(u32, W * H);
    defer gpa.free(a);
    const b = try gpa.alloc(u32, W * H);
    defer gpa.free(b);
    @memset(a, bg);
    @memset(b, bg);
    var ca = Canvas.initRgba8(a, W, H);
    var cb = Canvas.initRgba8(b, W, H);
    ca.fillRoundedRectVGradient(6, 6, 48, 48, 10, flat, flat);
    cb.fillRoundedRect(6, 6, 48, 48, 10, flat);
    try std.testing.expectEqualSlices(u32, b, a);
}

test "drop shadow is solid under the shape and fades outward to nothing" {
    const gpa = std.testing.allocator;
    const W: u32 = 100;
    const H: u32 = 100;
    const px = try gpa.alloc(u32, W * H);
    defer gpa.free(px);
    // Opaque white background: a black shadow shows as darkened RGB (alpha stays 1).
    const bg = packStraight(1.0, 1.0, 1.0, 1.0);
    var canvas = Canvas.initRgba8(px, W, H);
    @memset(px, bg);

    // Shadow of a centered box, no offset, wide blur.
    canvas.dropShadowRoundedRect(30, 30, 40, 40, 8, 12, 0, Color.rgba(0, 0, 0, 0.6));
    const center = unpackStraight(px[50 * W + 50]);
    const just_out = unpackStraight(px[50 * W + 74]); // ~4px past the right edge
    const far_out = unpackStraight(px[50 * W + 92]); // well beyond the blur
    // Under the shape the shadow is at peak (darkest); it decays with distance; far away it is gone.
    try std.testing.expect(center[0] < just_out[0]);
    try std.testing.expect(just_out[0] < far_out[0]);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), far_out[0], 0.02); // untouched white background
    // Zero-alpha shadow is a no-op.
    const before = px[10 * W + 10];
    canvas.dropShadowRoundedRect(30, 30, 40, 40, 8, 12, 0, Color.rgba(0, 0, 0, 0.0));
    try std.testing.expectEqual(before, px[10 * W + 10]);
}

test "premulToStraightRgba un-multiplies and swaps to RGBA byte order" {
    // Premul ARGB 0xAARRGGBB: a=128, premul (r,g,b)=(64,32,16). Straight = premul*255/128.
    var src = [_]u32{ (128 << 24) | (64 << 16) | (32 << 8) | 16, 0, (255 << 24) | (10 << 16) | (20 << 8) | 30 };
    var dst: [3]u32 = undefined;
    premulToStraightRgba(&src, &dst);
    // dst is straight RGBA bytes → u32 = (A<<24)|(B<<16)|(G<<8)|R.
    const a0 = (dst[0] >> 24) & 0xff;
    const r0 = dst[0] & 0xff;
    const b0 = (dst[0] >> 16) & 0xff;
    try std.testing.expectEqual(@as(u32, 128), a0);
    try std.testing.expect(r0 >= 126 and r0 <= 128); // 64*255/128 = 127.5
    try std.testing.expect(b0 >= 31 and b0 <= 32); // 16*255/128 = 31.9
    try std.testing.expectEqual(@as(u32, 0), dst[1]); // alpha 0 → transparent
    // Opaque fast path: R↔B swap, alpha 255, channels unchanged.
    try std.testing.expectEqual(@as(u32, (255 << 24) | (30 << 16) | (20 << 8) | 10), dst[2]);
}

test "chrome paints premultiplied" {
    const gpa = std.testing.allocator;
    const px = try gpa.alloc(u32, 200 * 160);
    defer gpa.free(px);
    var canvas = Canvas.init(px, 200, 160);
    canvas.drawChrome(.{});
    // Center: glass alpha, premultiplied channels never exceed alpha.
    const c = px[80 * 200 + 100];
    const a = (c >> 24) & 0xff;
    try std.testing.expect(a > 100);
    try std.testing.expect((c >> 16 & 0xff) <= a and (c >> 8 & 0xff) <= a and (c & 0xff) <= a);
    // Corner of the gutter: fully transparent.
    try std.testing.expectEqual(@as(u32, 0), px[0]);
}

test "drawChrome flat-core equals the per-pixel reference" {
    const gpa = std.testing.allocator;
    const w: u32 = 220;
    const h: u32 = 180;
    // Non-trivial fade + radius so the core boundary is exercised near the corners.
    const style = Style{ .glass_fade_width = 6.0, .corner_radius = 16.0 };

    const fast = try gpa.alloc(u32, w * h);
    defer gpa.free(fast);
    var canvas = Canvas.init(fast, w, h);
    canvas.drawChrome(style);

    const m: f32 = @floatFromInt(style.margin);
    const pw = @as(f32, @floatFromInt(w)) - 2.0 * m;
    const ph = @as(f32, @floatFromInt(h)) - 2.0 * m;
    const g = style.glass;
    var y: u32 = 0;
    while (y < h) : (y += 1) {
        var x: u32 = 0;
        while (x < w) : (x += 1) {
            const ref = Canvas.chromePixel(@as(f32, @floatFromInt(x)) + 0.5, @as(f32, @floatFromInt(y)) + 0.5, style, g, m, pw, ph);
            try std.testing.expectEqual(ref, fast[y * w + x]);
        }
    }
}

test "blitImage, blitMask and blitImageRot blit correctly" {
    const gpa = std.testing.allocator;
    const W: u32 = 64;
    const H: u32 = 64;
    const px = try gpa.alloc(u32, W * H);
    defer gpa.free(px);
    @memset(px, 0);

    var canvas = Canvas.init(px, W, H);

    // 2x2 RGBA image (red, green, blue, white)
    const src_img = [_]u8{
        255, 0, 0, 255, // Red
        0, 255, 0, 255, // Green
        0, 0, 255, 255, // Blue
        255, 255, 255, 255, // White
    };

    // Blit scaled to 16x16 at (10, 10)
    canvas.blitImage(10, 10, 16, 16, &src_img, 2, 2);

    // Top-left pixel of blitted rect (10,10) should be Red in premul ARGB: 0xFFFF0000
    try std.testing.expectEqual(@as(u32, 0xFFFF0000), px[10 * W + 10]);
    // Top-right pixel (25,10) should be Green: 0xFF00FF00
    try std.testing.expectEqual(@as(u32, 0xFF00FF00), px[10 * W + 25]);
    // Bottom-left pixel (10,25) should be Blue: 0xFF0000FF
    try std.testing.expectEqual(@as(u32, 0xFF0000FF), px[25 * W + 10]);
    // Bottom-right pixel (25,25) should be White: 0xFFFFFFFF
    try std.testing.expectEqual(@as(u32, 0xFFFFFFFF), px[25 * W + 25]);

    // Test blitMask
    @memset(px, 0);
    canvas.blitMask(0, 0, 10, 10, &src_img, 2, 2, Color.rgba(255, 0, 0, 1.0));
    // Since tint is red and alpha is 255 for all 4 pixels, output should be opaque Red 0xFFFF0000
    try std.testing.expectEqual(@as(u32, 0xFFFF0000), px[0]);

    // Test blitImageRot (0 rotation should match plain blit)
    @memset(px, 0);
    canvas.blitImageRot(10.0, 10.0, 16.0, 16.0, &src_img, 2, 2, 0.0);
    try std.testing.expectEqual(@as(u32, 0xFFFF0000), px[10 * W + 10]);
}

test "Canvas damage tracking records and unions modified regions" {
    const W: u32 = 100;
    const H: u32 = 100;
    var pixels: [W * H]u32 = undefined;
    var canvas = Canvas.init(&pixels, W, H);

    try std.testing.expectEqual(@as(?Canvas.DamageRect, null), canvas.damage);

    canvas.fillRoundedRect(10.0, 20.0, 30.0, 40.0, 0.0, Color.rgba(1.0, 0.0, 0.0, 1.0));
    try std.testing.expect(canvas.damage != null);
    const d1 = canvas.damage.?;
    try std.testing.expect(d1.x0 <= 10 and d1.y0 <= 20);
    try std.testing.expect(d1.x1 >= 40 and d1.y1 >= 60);

    canvas.resetDamage();
    try std.testing.expectEqual(@as(?Canvas.DamageRect, null), canvas.damage);

    // Test multiple draws accumulating bounding box
    canvas.fillRoundedRect(5.0, 5.0, 10.0, 10.0, 0.0, Color.rgba(0.0, 1.0, 0.0, 1.0));
    canvas.fillRoundedRect(50.0, 60.0, 20.0, 20.0, 0.0, Color.rgba(0.0, 0.0, 1.0, 1.0));
    const d2 = canvas.damage.?;
    try std.testing.expect(d2.x0 <= 5 and d2.y0 <= 5);
    try std.testing.expect(d2.x1 >= 70 and d2.y1 >= 80);
}

test "premulToStraightRgba: SIMD fast/general lanes match the scalar reference" {
    // The 3-element test above never reaches the @Vector(4, ...) path (n < 4) — this one
    // uses a length that isn't a multiple of 4 to exercise the vector loop AND its scalar
    // tail, with random + forced all-zero/all-opaque lanes to hit every fast path.
    var prng = std.Random.DefaultPrng.init(42);
    const rnd = prng.random();
    const N = 37;
    var src: [N]u32 = undefined;
    for (&src) |*p| {
        const a = rnd.uintLessThan(u32, 256);
        const r = rnd.uintLessThan(u32, 256);
        const g = rnd.uintLessThan(u32, 256);
        const b = rnd.uintLessThan(u32, 256);
        p.* = (a << 24) | (r << 16) | (g << 8) | b;
    }
    // force some exact 0 and exact 255 alpha lanes too
    src[0] = (0 << 24) | (200 << 16) | (100 << 8) | 50;
    src[1] = (255 << 24) | (200 << 16) | (100 << 8) | 50;
    src[4] = (0 << 24);
    src[5] = (255 << 24) | (1 << 16) | (2 << 8) | 3;

    var got: [N]u32 = undefined;
    premulToStraightRgba(&src, &got);

    var want: [N]u32 = undefined;
    for (src, 0..) |p, idx| {
        const a: u32 = (p >> 24) & 0xff;
        if (a == 0) {
            want[idx] = 0;
            continue;
        }
        if (a == 255) {
            want[idx] = (@as(u32, 255) << 24) | ((p & 0xff) << 16) | (p & 0x0000ff00) | ((p >> 16) & 0xff);
            continue;
        }
        const m = unpremul_recip[a];
        const sr: u32 = @min(@as(u32, 255), (((p >> 16) & 0xff) * m) >> 16);
        const sg: u32 = @min(@as(u32, 255), (((p >> 8) & 0xff) * m) >> 16);
        const sb: u32 = @min(@as(u32, 255), ((p & 0xff) * m) >> 16);
        want[idx] = (a << 24) | (sb << 16) | (sg << 8) | sr;
    }
    for (got, want, 0..) |g, w, idx| {
        if (g != w) std.debug.print("mismatch at {d}: src=0x{x:0>8} got=0x{x:0>8} want=0x{x:0>8}\n", .{ idx, src[idx], g, w });
    }
    try std.testing.expectEqualSlices(u32, &want, &got);
}

test "overColorU8 (integer fast path used by blitImage) tracks the overColor float reference" {
    // blitImage's hot loop went from overColor's float per-pixel math to overColorU8's
    // integer *257>>16 approximation — this sweeps alpha × dst × src to bound the
    // resulting rounding error instead of trusting the arithmetic by inspection.
    var canvas_buf: [1]u32 = undefined;
    var canvas = Canvas.init(&canvas_buf, 1, 1);
    var max_diff: i32 = 0;
    var sa: u32 = 1;
    while (sa < 255) : (sa += 1) {
        var dv: u32 = 0;
        while (dv <= 255) : (dv += 51) { // sample dst values across the range
            const dst: u32 = (dv << 24) | (dv << 16) | (dv << 8) | dv; // premul-consistent dst (r=g=b=a-ish)
            var sc: u32 = 0;
            while (sc <= 255) : (sc += 17) {
                const got = canvas.overColorU8(dst, @intCast(sc), @intCast(sc), @intCast(sc), @intCast(sa));
                const inv: f32 = 1.0 / 255.0;
                const want = canvas.overColor(dst, @as(f32, @floatFromInt(sc)) * inv, @as(f32, @floatFromInt(sc)) * inv, @as(f32, @floatFromInt(sc)) * inv, @as(f32, @floatFromInt(sa)) * inv);
                const ga: i32 = @intCast((got >> 24) & 0xff);
                const wa: i32 = @intCast((want >> 24) & 0xff);
                const gr: i32 = @intCast((got >> 16) & 0xff);
                const wr: i32 = @intCast((want >> 16) & 0xff);
                const diff: i32 = @max(@as(i32, @intCast(@abs(ga - wa))), @as(i32, @intCast(@abs(gr - wr))));
                if (diff > max_diff) max_diff = diff;
            }
        }
    }
    try std.testing.expect(max_diff <= 2); // ≤2/255 rounding error vs. the float reference
}

test "strokeRoundedRectGradient honors the clip: a partial repaint matches the full one" {
    const W = 40;
    const H = 30;
    const bg: u32 = 0xFF101014;
    const top = Color.rgba(255, 255, 255, 0.1);
    const bottom = Color.rgba(0, 0, 0, 0.2);
    var full: [W * H]u32 = @splat(bg);
    var c = Canvas.init(&full, W, H);
    c.strokeRoundedRectGradient(0, 0, W, H, 8, 1, top, bottom);
    // Repaint only a corner of an already finished frame, as a damaged region does.
    var part = full;
    var p = Canvas.init(&part, W, H);
    for (0..12) |y| @memset(part[y * W + 25 ..][0..15], bg);
    _ = p.setClip(25, 0, 15, 12);
    p.strokeRoundedRectGradient(0, 0, W, H, 8, 1, top, bottom);
    try std.testing.expectEqualSlices(u32, &full, &part);
}

test "eraseRoundedRect apre un buco trasparente, bordi sfumati" {
    var px: [16 * 16]u32 = @splat(0xff336699);
    var cv = Canvas.init(&px, 16, 16);
    cv.eraseRoundedRect(4, 4, 8, 8, 0);
    try std.testing.expectEqual(@as(u32, 0), px[8 * 16 + 8]); // dentro
    try std.testing.expectEqual(@as(u32, 0xff336699), px[1 * 16 + 1]); // fuori
    cv.eraseRoundedRect(0.5, 0, 1, 1, 0); // mezzo pixel: si dimezza, non sparisce
    const a = px[0] >> 24;
    try std.testing.expect(a > 0x60 and a < 0xa0);
}

test "blitRgba: the bulk span path matches the per-pixel blend, opaque runs and alpha alike" {
    var prng = std.Random.DefaultPrng.init(7);
    const r = prng.random();
    const W = 97;
    const H = 13;
    var src: [W * H * 4]u8 = undefined;
    for (0..W * H) |i| {
        r.bytes(src[i * 4 ..][0..3]);
        // Long opaque and transparent runs (the 8-wide fast cases) plus mixed alpha.
        src[i * 4 + 3] = switch ((i / 11) % 4) {
            0 => 255,
            1 => 0,
            2 => r.int(u8),
            else => if (r.boolean()) 255 else r.int(u8),
        };
    }
    var got: [W * H]u32 = undefined;
    var want: [W * H]u32 = undefined;
    for (&got, &want) |*g, *w| {
        const v = r.int(u32) | 0xFF000000;
        g.* = v;
        w.* = v;
    }
    var canvas = Canvas.init(&got, W, H);
    const flat: Style = .{ .margin = 0, .corner_radius = 0, .content_radius = 0, .content_fade_width = 0, .corner_fade_width = 0, .border_anim_width = 0 };
    canvas.blitRgba(0, 0, &src, W, H, flat);
    for (0..W * H) |i| Canvas.pixelOver(&want[i], src[i * 4 ..][0..4]);
    try std.testing.expectEqualSlices(u32, &want, &got);
    // Opaque red lands as ARGB 0xFFFF0000.
    var one = [_]u32{0};
    var c1 = Canvas.init(&one, 1, 1);
    c1.blitRgba(0, 0, &.{ 255, 0, 0, 255 }, 1, 1, flat);
    try std.testing.expectEqual(@as(u32, 0xFFFF0000), one[0]);
}

test "blitRgbaOver: byte-identical to copy + blitRgba across alpha modes, clips and corners" {
    const gpa = std.testing.allocator;
    const W: u32 = 80;
    const H: u32 = 64;
    const n = @as(usize, W) * H;

    const bg = try gpa.alloc(u32, n);
    defer gpa.free(bg);
    const ref = try gpa.alloc(u32, n);
    defer gpa.free(ref);
    const got = try gpa.alloc(u32, n);
    defer gpa.free(got);

    // Deterministic source covering opaque runs, transparent runs, mixed binary 0/255
    // chunks (like text glyphs), and semi-transparent pixels.
    const src = try gpa.alloc(u8, n * 4);
    defer gpa.free(src);
    for (0..H) |y| {
        for (0..W) |x| {
            const idx = (y * W + x) * 4;
            const a: u8 = switch (y % 4) {
                0 => 255, // all opaque
                1 => 0, // all transparent
                2 => if (((x + y) & 1) == 0) 255 else 0, // binary mixed 0/255
                else => @intCast((x * 13 + y * 7) % 256), // semi-transparent + extremes
            };
            src[idx] = @intCast((x * 3 + y) & 0xFF);
            src[idx + 1] = @intCast((y * 5 + 31) & 0xFF);
            src[idx + 2] = @intCast(((x ^ y) * 9) & 0xFF);
            src[idx + 3] = a;
        }
    }

    const styles = [_]Style{
        Style.fluent(),
        Style.carbon(),
        .{ .margin = 0, .corner_radius = 0, .content_radius = 0 },
        blk: {
            var s = Style.fluent();
            s.margin = 0;
            s.content_radius = 12;
            s.content_fade_width = 6;
            s.corner_fade_width = 8;
            break :blk s;
        },
        blk: {
            var s = Style.fluent();
            s.border_anim_width = 6;
            break :blk s;
        },
    };

    const ClipCase = ?struct { x: u32, y: u32, w: u32, h: u32 };
    const clips = [_]ClipCase{
        null,
        .{ .x = 20, .y = 18, .w = 40, .h = 28 }, // flat interior only
        .{ .x = 0, .y = 0, .w = 18, .h = 18 }, // top-left rounded corner
        .{ .x = 60, .y = 44, .w = 20, .h = 20 }, // bottom-right corner
        .{ .x = 6, .y = 10, .w = 68, .h = 44 }, // straddling border + interior
    };

    const FrameCase = struct { dx: u32, dy: u32, fw: u32, fh: u32 };
    const frames = [_]FrameCase{
        .{ .dx = 0, .dy = 0, .fw = W, .fh = H }, // full canvas
        .{ .dx = 12, .dy = 8, .fw = 56, .fh = 48 }, // smaller centered frame
    };

    for (styles) |style| {
        @memset(bg, 0);
        var bg_c = Canvas.init(bg, W, H);
        bg_c.drawChrome(style);

        for (frames) |fc| {
            const sub_src = src[0 .. @as(usize, fc.fw) * fc.fh * 4];
            for (clips) |cl| {
                // Sentinel outside clip must remain untouched in both outputs.
                @memset(ref, 0xCAFEBABE);
                @memset(got, 0xCAFEBABE);

                var c_ref = Canvas.init(ref, W, H);
                var c_got = Canvas.init(got, W, H);
                if (cl) |r| {
                    var y: u32 = r.y;
                    while (y < r.y + r.h) : (y += 1) {
                        const off = @as(usize, y) * W + r.x;
                        @memcpy(ref[off .. off + r.w], bg[off .. off + r.w]);
                    }
                    _ = c_ref.setClip(r.x, r.y, r.w, r.h);
                    _ = c_got.setClip(r.x, r.y, r.w, r.h);
                } else {
                    @memcpy(ref, bg);
                }
                c_ref.blitRgba(fc.dx, fc.dy, sub_src, fc.fw, fc.fh, style);
                c_got.blitRgbaOver(bg, fc.dx, fc.dy, sub_src, fc.fw, fc.fh, style);

                try std.testing.expectEqualSlices(u32, ref, got);
            }
        }
    }
}
