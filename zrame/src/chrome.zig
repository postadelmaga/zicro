//! # zrame.chrome — the backend-agnostic frame composition
//!
//! Everything a window backend does that is *not* talking to the OS: the cross-thread
//! frame mailbox (`Staged` + `SpinLock`, staged under `presentRgba`, swapped on the window
//! thread) and the composition itself (`composeContent`: the app `on_draw` overlay, the
//! newest staged content frame blitted into the content rect, then the panel stack on
//! top). Every adapter (`window_native.zig` for Wayland and Win32, the macOS / web /
//! Android ones) shares this, so the one thing most likely to drift between platforms —
//! *how a frame is composited* — lives in one place.
//!
//! The transport — acquiring a writable pixel buffer, pumping events, presenting — is
//! zicro's window on every OS; an adapter fills the background (glass chrome, or an
//! opaque fill), calls `composeContent`, and hands the buffer back.

const std = @import("std");
const builtin = @import("builtin");
const zicro = @import("zicro");
const paint = zicro.paint;
const plugin = @import("plugin.zig");

const Rect = plugin.Rect;

/// Route a zicro mouse event through the panel stack, then — if no panel claimed it —
/// into the app's `on_mouse`, in the app's presentation space (see `appEvent`). Shared by
/// the web/android/macOS thin adapters. Scroll units are zicro's on every backend.
///
/// `self` is `*Window` for whichever backend calls this (comptime duck-typed): it needs
/// `.panels`, `.host()`, `.opts.{on_mouse,user}`, `.contentRect()` and `.mailbox.front`, plus
/// the optional `.pointer_x`/`.pointer_y` tracking fields some backends keep for other uses.
/// True when a panel or the app consumed the event.
pub fn forwardMouse(self: anytype, event: zicro.window.MouseEvent) bool {
    const Self = @TypeOf(self.*);
    if (event.kind == .motion) {
        if (@hasField(Self, "pointer_x")) self.pointer_x = event.x;
        if (@hasField(Self, "pointer_y")) self.pointer_y = event.y;
    }
    if (event.kind == .leave) {
        // Every panel hears it (hover states fade out), then the app.
        _ = self.panels.route(.leave, self.host());
    } else if (self.panels.route(panelEvent(event), self.host())) return true;
    if (self.opts.on_mouse) |cb| {
        const o = appOrigin(self.contentRect(), &self.mailbox.front);
        return cb(self, appEvent(event, o.x, o.y), self.opts.user);
    }
    return false;
}

/// The panel-seam form of a zicro mouse event (canvas coordinates).
pub fn panelEvent(ev: zicro.window.MouseEvent) plugin.Event {
    return switch (ev.kind) {
        .motion => .{ .motion = .{ .x = ev.x, .y = ev.y } },
        .press, .release => .{ .button = .{ .x = ev.x, .y = ev.y, .button = ev.button, .pressed = ev.kind == .press } },
        .scroll => if (ev.scroll_dx != 0)
            .{ .axis = .{ .x = ev.x, .y = ev.y, .axis = 1, .value = ev.scroll_dx, .line = true } }
        else
            .{ .axis = .{ .x = ev.x, .y = ev.y, .axis = 0, .value = ev.scroll_dy, .line = true } },
        .leave => .leave,
    };
}

/// The app's form of a canvas-space event: the same event, its position moved into the
/// presentation space whose origin is (`ox`,`oy`) in the canvas.
pub fn appEvent(ev: zicro.window.MouseEvent, ox: f32, oy: f32) zicro.window.MouseEvent {
    var e = ev;
    if (e.kind != .leave) {
        e.x -= ox;
        e.y -= oy;
    }
    return e;
}

/// Route a multi-touch gesture (pinch, …) from the shared `zicro.gesture` recognizer into
/// the app's `on_gesture`, translating its center into the app's presentation space (same
/// origin `forwardMouse` uses). Shared by the web/android adapters — the only backends
/// that feed a touchscreen into the recognizer.
pub fn forwardGesture(self: anytype, g: anytype) void {
    if (self.opts.on_gesture) |cb| {
        const o = appOrigin(self.contentRect(), &self.mailbox.front);
        var gg = g;
        gg.cx -= o.x;
        gg.cy -= o.y;
        cb(self, gg, self.opts.user);
    }
}

/// Route a key event ALREADY TRANSLATED TO EVDEV through the panel stack, the app's
/// `on_key`, and — on press — the shared US-layout keymap into `on_text`. Tracks shift
/// state on `self.shift_down` for that keymap lookup. Shared by the web/android
/// adapters: neither platform hands zrame real layout-aware text (unlike Wayland's
/// xkbcommon or Win32's `WM_CHAR`), so both synthesize it the same way from raw keys.
pub fn forwardKey(self: anytype, evdev: u32, state: u32) void {
    const pressed = state == 1;
    if (evdev == 42 or evdev == 54) self.shift_down = pressed; // Left/Right Shift
    if (self.panels.route(.{ .key = .{ .key = evdev, .pressed = pressed } }, self.host())) return;
    if (self.opts.on_key) |cb| cb(self, evdev, state, self.opts.user);
    if (pressed) {
        if (self.opts.on_text) |cb| {
            if (zicro.keymap.toChar(evdev, self.shift_down)) |ch| cb(self, .{ ch, 0, 0, 0 }, 1, self.opts.user);
        }
    }
}

/// The staged/front RGBA frame. `presentRgba` fills `staged` (or `presentRgbaSwap` hands
/// over an aligned buffer); the window thread swaps it into `front` before compositing,
/// so per-pixel blitting never runs under the lock. `pixels` may be larger than
/// `width * height * 4` (capacity retained across resizes): readers always slice by
/// `width` and `height`, never `pixels.len`.
pub const Staged = struct {
    pixels: []align(4) u8 = &.{},
    width: u32 = 0,
    height: u32 = 0,
    /// Set by `stageFrame`, cleared when `swapFront` moves to front slot.
    fresh: bool = false,
    /// What changed since the frame before it, in frame pixels (`stageFrameRegion`);
    /// null = all of it. Frames that replace an unconsumed one merge their areas.
    dirty: ?Rect = null,

    pub fn deinit(self: *Staged, gpa: std.mem.Allocator) void {
        if (self.pixels.len > 0) gpa.free(self.pixels);
        self.* = .{};
    }
};

/// Zig 0.16 keeps blocking mutexes behind `std.Io`; the staging handoff is a short,
/// bounded copy at frame cadence, so a spin on a lock-free flag is simpler than threading
/// an `Io` through the window.
pub const SpinLock = struct {
    flag: std.atomic.Value(bool) = .init(false),
    pub fn lock(self: *SpinLock) void {
        while (self.flag.swap(true, .acquire)) std.atomic.spinLoopHint();
    }
    pub fn unlock(self: *SpinLock) void {
        self.flag.store(false, .release);
    }
};

/// Stage a straight-alpha RGBA frame (thread-safe, newest wins). Returns true when a fresh
/// frame is staged — the caller then wakes its window thread (eventfd write / PostMessage).
/// On OOM the staged frame is invalidated (so a stale width can't send a later blit out of
/// bounds) and false is returned.
pub fn stageFrame(gpa: std.mem.Allocator, lock: *SpinLock, staged: *Staged, width: u32, height: u32, rgba: []const u8) bool {
    return stageFrameRegion(gpa, lock, staged, width, height, rgba, null);
}

fn mergeDirty(staged: *const Staged, width: u32, height: u32, dirty: ?Rect) ?Rect {
    if (!staged.fresh) return dirty;
    const same_size = staged.width == width and staged.height == height;
    const prev = staged.dirty orelse return null;
    const cur = dirty orelse return null;
    return if (same_size) plugin.unionOf(prev, cur) else null;
}

fn stageRegionLocked(gpa: std.mem.Allocator, staged: *Staged, width: u32, height: u32, rgba: []const u8, dirty: ?Rect) bool {
    const need = @as(usize, width) * @as(usize, height) * 4;
    if (rgba.len < need) return false;
    const next_dirty = mergeDirty(staged, width, height, dirty);
    if (staged.pixels.len < need) {
        if (staged.pixels.len > 0) gpa.free(staged.pixels);
        staged.pixels = gpa.alignedAlloc(u8, .@"4", need) catch {
            staged.pixels = &.{};
            staged.width = 0;
            staged.height = 0;
            staged.fresh = false;
            return false;
        };
    }
    @memcpy(staged.pixels[0..need], rgba[0..need]);
    staged.dirty = next_dirty;
    staged.width = width;
    staged.height = height;
    staged.fresh = true;
    return true;
}

fn stageSwapLocked(staged: *Staged, width: u32, height: u32, buf: *[]align(4) u8, dirty: ?Rect) bool {
    const need = @as(usize, width) * @as(usize, height) * 4;
    if (width == 0 or height == 0 or buf.len < need) return false;
    staged.dirty = mergeDirty(staged, width, height, dirty);
    std.mem.swap([]align(4) u8, buf, &staged.pixels);
    staged.width = width;
    staged.height = height;
    staged.fresh = true;
    return true;
}

/// `stageFrame` for a frame that differs from the previous one only inside `dirty` (frame
/// pixels; null = everywhere): the window recomposes just that part of it. A frame that
/// replaces one not yet composed inherits its area too (union; null wins).
pub fn stageFrameRegion(gpa: std.mem.Allocator, lock: *SpinLock, staged: *Staged, width: u32, height: u32, rgba: []const u8, dirty: ?Rect) bool {
    const need = @as(usize, width) * @as(usize, height) * 4;
    if (rgba.len < need) return false;
    lock.lock();
    defer lock.unlock();
    return stageRegionLocked(gpa, staged, width, height, rgba, dirty);
}

/// Zero-copy staging: swaps the caller's 4-byte-aligned buffer into `staged` under the
/// spinlock and returns the previous `staged` buffer for reuse. The caller MUST have
/// allocated `buf.*` with the same allocator used to destroy `staged`.
pub fn stageFrameSwap(lock: *SpinLock, staged: *Staged, width: u32, height: u32, buf: *[]align(4) u8, dirty: ?Rect) bool {
    const need = @as(usize, width) * @as(usize, height) * 4;
    if (width == 0 or height == 0 or buf.len < need) return false;
    lock.lock();
    defer lock.unlock();
    return stageSwapLocked(staged, width, height, buf, dirty);
}

/// Take the newest staged frame with a buffer swap: the lock is held for a few word writes,
/// never for the per-pixel blit, so producers don't spin behind it. The swapped-out front
/// buffer becomes the producer's next staging capacity.
pub fn swapFront(lock: *SpinLock, staged: *Staged, front: *Staged) void {
    lock.lock();
    defer lock.unlock();
    if (staged.fresh) {
        std.mem.swap(Staged, staged, front);
        staged.fresh = false;
    }
}

/// Reusable cross-thread frame mailbox encapsulating a `SpinLock` and `staged`/`front` buffers.
pub const FrameMailbox = struct {
    lock: SpinLock = .{},
    staged: Staged = .{},
    front: Staged = .{},
    /// Monotonic count of staged frames consumed by the window thread (`swap`).
    taken: std.atomic.Value(u32) = .init(0),
    /// Futex state for `waitTaken`: 0 = idle/taken, 1 = unconsumed staged frame, 2 = closed.
    wait_state: std.atomic.Value(u32) = .init(0),
    /// Active threads parked inside `waitTaken` (gates the futex wake syscall).
    waiters: std.atomic.Value(u32) = .init(0),

    pub fn deinit(self: *FrameMailbox, gpa: std.mem.Allocator) void {
        self.cancelWaiters();
        self.staged.deinit(gpa);
        self.front.deinit(gpa);
        self.* = .{};
    }

    pub fn stage(self: *FrameMailbox, gpa: std.mem.Allocator, width: u32, height: u32, rgba: []const u8) bool {
        return self.stageRegion(gpa, width, height, rgba, null);
    }

    pub fn stageRegion(self: *FrameMailbox, gpa: std.mem.Allocator, width: u32, height: u32, rgba: []const u8, dirty: ?Rect) bool {
        const need = @as(usize, width) * @as(usize, height) * 4;
        if (rgba.len < need) return false;
        self.lock.lock();
        defer self.lock.unlock();
        if (!stageRegionLocked(gpa, &self.staged, width, height, rgba, dirty)) return false;
        if (self.wait_state.load(.acquire) != 2) self.wait_state.store(1, .release);
        return true;
    }

    /// Zero-copy staging into the mailbox: swaps `buf.*` with `staged.pixels` under the
    /// spinlock. Caller must allocate/free `buf.*` with the window's allocator.
    pub fn stageSwap(self: *FrameMailbox, width: u32, height: u32, buf: *[]align(4) u8, dirty: ?Rect) bool {
        const need = @as(usize, width) * @as(usize, height) * 4;
        if (width == 0 or height == 0 or buf.len < need) return false;
        self.lock.lock();
        defer self.lock.unlock();
        if (!stageSwapLocked(&self.staged, width, height, buf, dirty)) return false;
        if (self.wait_state.load(.acquire) != 2) self.wait_state.store(1, .release);
        return true;
    }

    pub fn swap(self: *FrameMailbox) void {
        var need_wake = false;
        {
            self.lock.lock();
            defer self.lock.unlock();
            if (self.staged.fresh) {
                std.mem.swap(Staged, &self.staged, &self.front);
                self.staged.fresh = false;
                _ = self.taken.fetchAdd(1, .release);
                if (self.wait_state.load(.acquire) != 2) {
                    self.wait_state.store(0, .seq_cst);
                }
                need_wake = self.waiters.load(.seq_cst) != 0;
            }
        }
        if (need_wake) wakeFutex(&self.wait_state);
    }

    pub fn isFresh(self: *const FrameMailbox) bool {
        return self.staged.fresh;
    }

    /// Number of staged frames taken by the window thread so far. Safe from any thread.
    pub fn framesTaken(self: *const FrameMailbox) u32 {
        return self.taken.load(.acquire);
    }

    /// Block until the window thread consumes the pending staged frame (or `timeout_ms`
    /// elapses, or the window closes). Returns true immediately when no frame is pending,
    /// when closing, and on non-Linux targets.
    pub fn waitTaken(self: *FrameMailbox, timeout_ms: u32) bool {
        if (self.wait_state.load(.acquire) != 1) return true;
        if (comptime builtin.os.tag != .linux) return true;
        const deadline = monotonicNs() + @as(u64, timeout_ms) * std.time.ns_per_ms;
        _ = self.waiters.fetchAdd(1, .seq_cst);
        defer _ = self.waiters.fetchSub(1, .release);
        while (true) {
            if (self.wait_state.load(.seq_cst) != 1) return true;
            const now = monotonicNs();
            if (now >= deadline) return self.wait_state.load(.acquire) != 1;
            const rem = deadline - now;
            var ts = std.os.linux.timespec{
                .sec = @intCast(rem / std.time.ns_per_s),
                .nsec = @intCast(rem % std.time.ns_per_s),
            };
            _ = std.os.linux.futex_4arg(&self.wait_state.raw, .{ .cmd = .WAIT, .private = true }, 1, &ts);
        }
    }

    /// Permanently unblock any thread waiting in `waitTaken` (window close / teardown).
    pub fn cancelWaiters(self: *FrameMailbox) void {
        {
            self.lock.lock();
            defer self.lock.unlock();
            self.wait_state.store(2, .seq_cst);
        }
        wakeFutex(&self.wait_state);
    }

    fn wakeFutex(atom: *std.atomic.Value(u32)) void {
        if (comptime builtin.os.tag == .linux) {
            _ = std.os.linux.futex_3arg(&atom.raw, .{ .cmd = .WAKE, .private = true }, std.math.maxInt(i32));
        }
    }

    fn monotonicNs() u64 {
        var ts: std.os.linux.timespec = undefined;
        _ = std.os.linux.clock_gettime(.MONOTONIC, &ts);
        return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
    }
};

/// Top-left, in canvas/pointer pixels, where a staged frame of size `fw`×`fh` lands when
/// centered in `content` — the same math `composeContent` uses for the blit. Apps map
/// pointer coordinates into frame-local space by subtracting this origin, so draw and
/// hit-test stay in the same space.
pub fn frameOrigin(content: Rect, fw: u32, fh: u32) struct { x: u32, y: u32 } {
    const w = @min(fw, content.w);
    const h = @min(fh, content.h);
    return .{ .x = content.x + (content.w - w) / 2, .y = content.y + (content.h - h) / 2 };
}

/// Canvas-space rectangle a staged frame of `fw`×`fh` occupies when composed:
/// `frameOrigin` plus the clamped blit size. Used by the backend damage tracking
/// to recompose only what the frame actually covers.
pub fn frameRect(content: Rect, fw: u32, fh: u32) Rect {
    const o = frameOrigin(content, fw, fh);
    return .{ .x = o.x, .y = o.y, .w = @min(fw, content.w), .h = @min(fh, content.h) };
}

/// Origin of the app's presentation space in canvas pixels: where its staged frame lands
/// (or the bare content origin before any frame is staged). Backends subtract this from
/// pointer coordinates before calling `on_mouse` — the client-coordinates contract of
/// mainstream toolkits (Win32 client area, Cocoa view coords, SDL logical presentation) —
/// so an app hit-tests in the very space it drew. Reading `front` here is safe: both
/// input dispatch and `swapFront` run on the window thread.
pub fn appOrigin(content: Rect, front: *const Staged) struct { x: f32, y: f32 } {
    if (front.width > 0) {
        const o = frameOrigin(content, front.width, front.height);
        return .{ .x = @floatFromInt(o.x), .y = @floatFromInt(o.y) };
    }
    return .{ .x = @floatFromInt(content.x), .y = @floatFromInt(content.y) };
}

/// Single-pass `composeContent` when there is no `on_draw` callback and no video hole:
/// composites `front` directly over `bg` (`decor`) without pre-copying `bg` into the
/// destination slot, then draws the definition ring and panel stack on top.
pub fn composeContentOver(
    canvas: *paint.Canvas,
    bg: []const u32,
    content: Rect,
    frame_area: Rect,
    front: *const Staged,
    style: paint.Style,
    panels: *plugin.Registry,
    host: plugin.Host,
) void {
    const fw = @min(front.width, frame_area.w);
    const fh = @min(front.height, frame_area.h);
    const origin = frameOrigin(frame_area, front.width, front.height);
    canvas.blitRgbaOver(bg, origin.x, origin.y, front.pixels[0 .. @as(usize, fw) * fh * 4], fw, fh, style);

    if (style.edge_ring_alpha > 0.0 and content.w > 0 and content.h > 0) {
        canvas.strokeRoundedRectGradient(
            @floatFromInt(content.x),
            @floatFromInt(content.y),
            @floatFromInt(content.w),
            @floatFromInt(content.h),
            style.content_radius,
            1.0,
            paint.Color.rgba(255, 255, 255, style.edge_ring_alpha),
            paint.Color.rgba(0, 0, 0, style.edge_ring_alpha * 2.0),
        );
    }

    panels.draw(canvas, host);
}

/// Composite the app content into a canvas whose background the backend has already filled:
/// the `on_draw` overlay (over the whole `content`), then the newest `front` frame centered
/// in `frame_area` — the content minus any gutter the app reserved for its own overlay, so
/// a side panel doesn't push the frame off-center — then the panel stack on top. No
/// windowing-system call and no lock happens here.
pub fn composeContent(
    canvas: *paint.Canvas,
    content: Rect,
    frame_area: Rect,
    front: *const Staged,
    style: paint.Style,
    panels: *plugin.Registry,
    host: plugin.Host,
    on_draw: ?*const fn (*paint.Canvas, Rect, ?*anyopaque) void,
    user: ?*anyopaque,
) void {
    if (on_draw) |draw| draw(canvas, content, user);

    if (front.width > 0) {
        const fw = @min(front.width, frame_area.w);
        const fh = @min(front.height, frame_area.h);
        const origin = frameOrigin(frame_area, front.width, front.height);
        const dx = origin.x;
        const dy = origin.y;
        if (fw == front.width) {
            // Source rows are contiguous: for a frame taller than the content
            // (a stale frame during a shrink-resize) it's enough to truncate the height,
            // so it never spills below the content rect.
            canvas.blitRgba(dx, dy, front.pixels[0 .. @as(usize, fw) * fh * 4], fw, fh, style);
        } else {
            // Frame wider than the content: `blitRgba` uses src_w as the stride too,
            // so the width clip has to be done row by row (without touching
            // zicro). The content radius is lost for those few stale frames:
            // better than spilling onto the chrome.
            var row_style = style;
            row_style.content_radius = 0;
            row_style.content_fade_width = 0;
            row_style.corner_fade_width = 0;
            var sy: u32 = 0;
            while (sy < fh) : (sy += 1) {
                const src_row = front.pixels[@as(usize, sy) * front.width * 4 ..][0 .. @as(usize, fw) * 4];
                canvas.blitRgba(dx, dy + sy, src_row, fw, 1, row_style);
            }
        }
    }

    // Definition ring OVER the content: 1px along the panel edge, light on top and
    // darker at the bottom, so a bright frameless window still reads on a bright
    // desktop. Skipped when the style has none (or the content rect is empty).
    if (style.edge_ring_alpha > 0.0 and content.w > 0 and content.h > 0) {
        canvas.strokeRoundedRectGradient(
            @floatFromInt(content.x),
            @floatFromInt(content.y),
            @floatFromInt(content.w),
            @floatFromInt(content.h),
            style.content_radius,
            1.0,
            paint.Color.rgba(255, 255, 255, style.edge_ring_alpha),
            paint.Color.rgba(0, 0, 0, style.edge_ring_alpha * 2.0),
        );
    }

    // Panels (title bar, scrollbars, context menu, plugins) composite last, on top of both
    // the app content and any video frame.
    panels.draw(canvas, host);
}

test "FrameMailbox: framesTaken and waitTaken wake on swap and cancelWaiters" {
    const gpa = std.testing.allocator;
    var mb: FrameMailbox = .{};
    defer mb.deinit(gpa);

    try std.testing.expectEqual(@as(u32, 0), mb.framesTaken());
    try std.testing.expect(mb.waitTaken(5));

    const px: [16]u8 = @splat(255);
    try std.testing.expect(mb.stage(gpa, 2, 2, &px));

    // Pending frame times out when nobody swaps (on Linux).
    if (comptime builtin.os.tag == .linux) {
        try std.testing.expect(!mb.waitTaken(2));
    }

    // Swapping from another thread wakes waitTaken and increments framesTaken.
    const Swapper = struct {
        fn run(m: *FrameMailbox) void {
            m.swap();
        }
    };
    const t = try std.Thread.spawn(.{}, Swapper.run, .{&mb});
    try std.testing.expect(mb.waitTaken(200));
    t.join();
    try std.testing.expectEqual(@as(u32, 1), mb.framesTaken());

    // Swapping with nothing fresh does not increment framesTaken.
    mb.swap();
    try std.testing.expectEqual(@as(u32, 1), mb.framesTaken());

    // cancelWaiters permanently unblocks pending waits.
    try std.testing.expect(mb.stage(gpa, 2, 2, &px));
    mb.cancelWaiters();
    try std.testing.expect(mb.waitTaken(2));
}

test "FrameMailbox: stageSwap newest wins, dirty union, OOM and different sizes" {
    const gpa = std.testing.allocator;
    var mb: FrameMailbox = .{};
    defer mb.deinit(gpa);

    // Undersized buffer or zero dimensions fail without modifying mailbox or buffer.
    var small = try gpa.alignedAlloc(u8, .@"4", 4);
    defer gpa.free(small);
    try std.testing.expect(!mb.stageSwap(2, 2, &small, null));
    try std.testing.expect(!mb.stageSwap(0, 2, &small, null));
    try std.testing.expectEqual(@as(usize, 4), small.len);
    try std.testing.expect(!mb.isFresh());

    // Frame 1 (4x4, dirty rect A) swapped in; caller gets empty slice back.
    var buf_a = try gpa.alignedAlloc(u8, .@"4", 4 * 4 * 4);
    defer if (buf_a.len > 0) gpa.free(buf_a);
    @memset(buf_a, 0x11);
    const ptr_a = buf_a.ptr;
    const r1 = Rect{ .x = 0, .y = 0, .w = 2, .h = 2 };
    try std.testing.expect(mb.stageSwap(4, 4, &buf_a, r1));
    try std.testing.expectEqual(@as(usize, 0), buf_a.len);

    // Frame 2 (4x4, dirty rect B) replaces unconsumed Frame 1: newest wins, dirty merges.
    var buf_b = try gpa.alignedAlloc(u8, .@"4", 4 * 4 * 4);
    defer if (buf_b.len > 0) gpa.free(buf_b);
    @memset(buf_b, 0x22);
    const ptr_b = buf_b.ptr;
    const r2 = Rect{ .x = 2, .y = 1, .w = 2, .h = 3 };
    try std.testing.expect(mb.stageSwap(4, 4, &buf_b, r2));
    // Caller got Frame 1's buffer back.
    try std.testing.expectEqual(ptr_a, buf_b.ptr);

    mb.swap();
    try std.testing.expectEqual(ptr_b, mb.front.pixels.ptr);
    try std.testing.expectEqual(@as(u8, 0x22), mb.front.pixels[0]);
    try std.testing.expectEqual(Rect{ .x = 0, .y = 0, .w = 4, .h = 4 }, mb.front.dirty.?);

    // Unconsumed null dirty beats a rect dirty (null wins in both orders).
    var buf_c = try gpa.alignedAlloc(u8, .@"4", 4 * 4 * 4);
    defer if (buf_c.len > 0) gpa.free(buf_c);
    @memset(buf_c, 0x33);
    try std.testing.expect(mb.stageSwap(4, 4, &buf_c, r1));
    var buf_d = try gpa.alignedAlloc(u8, .@"4", 4 * 4 * 4);
    defer if (buf_d.len > 0) gpa.free(buf_d);
    @memset(buf_d, 0x44);
    try std.testing.expect(mb.stageSwap(4, 4, &buf_d, null));
    try std.testing.expect(mb.staged.dirty == null);
    // A subsequent rect over pending null keeps null.
    var buf_e = try gpa.alignedAlloc(u8, .@"4", 4 * 4 * 4);
    defer if (buf_e.len > 0) gpa.free(buf_e);
    @memset(buf_e, 0x55);
    try std.testing.expect(mb.stageSwap(4, 4, &buf_e, r2));
    try std.testing.expect(mb.staged.dirty == null);
    mb.swap();

    // Different size over pending rect resets dirty to null; larger buffer holds smaller frame.
    var big = try gpa.alignedAlloc(u8, .@"4", 8 * 8 * 4);
    @memset(big, 0x66);
    try std.testing.expect(mb.stageSwap(4, 4, &big, r1));
    defer if (big.len > 0) gpa.free(big);
    var small2 = try gpa.alignedAlloc(u8, .@"4", 2 * 2 * 4);
    @memset(small2, 0x77);
    try std.testing.expect(mb.stageSwap(2, 2, &small2, r2));
    defer if (small2.len > 0) gpa.free(small2);
    try std.testing.expect(mb.staged.dirty == null);
    mb.swap();
    try std.testing.expectEqual(@as(u32, 2), mb.front.width);
    try std.testing.expectEqual(@as(u32, 2), mb.front.height);

    // OOM on copying path leaves mailbox valid and returns false.
    var fail_alloc = std.testing.FailingAllocator.init(gpa, .{ .fail_index = 0 });
    var mb_oom: FrameMailbox = .{};
    defer mb_oom.deinit(gpa);
    const big_src: [64]u8 = @splat(0x88);
    try std.testing.expect(!mb_oom.stage(fail_alloc.allocator(), 4, 4, &big_src));
    try std.testing.expect(!mb_oom.isFresh());
    try std.testing.expectEqual(@as(u32, 0), mb_oom.staged.width);
}
