const Self = @This();
const std = @import("std");
const Config = @import("../config/Config.zig");
const types = @import("./types.zig");
const Snapshot = @import("../services/PdfSnapshot.zig");

pub const c = @cImport({
    @cInclude("fitz-z.h");
    @cInclude("mupdf/fitz.h");
    @cInclude("mupdf/pdf.h");
});

allocator: std.mem.Allocator,
ctx: [*c]c.fz_context,
doc: [*c]c.fz_document,
total_pages: u16,
path: []const u8,
snapshot: *Snapshot,
dual_page: bool = false,
// Degrees clockwise: 0, 90, 180 or 270.
rotation: u16 = 0,
picture_cache: [2]?PageRects = .{ null, null },
search_needle: ?[:0]u8 = null,
search_backward: bool = false,
search_hit: ?Hit = null,
hit_cache: [8]?PageHits = @splat(null),
hit_next: usize = 0,
search_revision: u64 = 0,
marks_cache: [max_marks]?PageMarks = [_]?PageMarks{null} ** max_marks,
marks_next: u8 = 0,
lists: [max_lists]?PageList = [_]?PageList{null} ** max_lists,
lists_next: u8 = 0,
text_pages: [16]?TextPage = @splat(null),
text_clock: u64 = 0,
selection_revision: u64 = 0,
selection_page: ?u16 = null,
selection_quads: std.ArrayList(c.fz_quad) = .empty,
config: *Config,

/// Store budget for the main/reload contexts, which only read bounds, text, links and outlines.
pub const main_store_size = 32 * 1024 * 1024;

pub fn init(
    allocator: std.mem.Allocator,
    path: []const u8,
    config: *Config,
) !Self {
    const snapshot = try Snapshot.capture(allocator, path, null);
    defer snapshot.release();
    return initWithStore(allocator, path, config, main_store_size, snapshot);
}

pub fn initWithStore(allocator: std.mem.Allocator, path: []const u8, config: *Config, store: usize, snapshot: *Snapshot) !Self {
    const ctx = c.fz_new_context(null, null, store) orelse {
        std.debug.print("Failed to create mupdf context\n", .{});
        return types.DocumentError.FailedToCreateContext;
    };
    errdefer c.fz_drop_context(ctx);

    c.fz_set_error_callback(ctx, null, null);
    c.fz_set_warning_callback(ctx, null, null);
    if (c.fz_register_document_handlers_z(ctx) == 0) return types.DocumentError.FailedToCreateContext;

    const doc = c.fz_open_document_z(ctx, snapshot.path.ptr) orelse return types.DocumentError.FailedToOpenDocument;
    errdefer c.fz_drop_document(ctx, doc);

    const count = c.fz_count_pages_z(ctx, doc);
    if (count <= 0 or count > std.math.maxInt(u16)) return types.DocumentError.InvalidPageNumber;
    const total_pages: u16 = @intCast(count);
    snapshot.retain();

    return .{
        .allocator = allocator,
        .ctx = ctx,
        .doc = doc,
        .total_pages = total_pages,
        .path = path,
        .snapshot = snapshot,
        .config = config,
    };
}

pub fn deinit(self: *Self) void {
    self.clearSearch();
    self.dropLists();
    self.dropText();
    self.selection_quads.deinit(self.allocator);
    c.fz_drop_document(self.ctx, self.doc);
    c.fz_drop_context(self.ctx);
    self.snapshot.release();
}

pub fn toggleColor(self: *Self) void {
    self.config.general.colorize = !self.config.general.colorize;
}

const page_gap = 6.0;

pub fn toggleDualPage(self: *Self) void {
    self.dual_page = !self.dual_page;
}

// With first_page_column 2, zathura's default, page 1 sits alone on the right.
pub fn spread(self: *Self, page: u16) [2]?u16 {
    const first: u32 = if (self.config.general.first_page_column == 1) 0 else 1;
    const slot = @as(u32, page) + first;
    const left_slot = slot - slot % 2;
    const left: ?u16 = if (left_slot >= first) @as(u16, @intCast(left_slot - first)) else null;
    const right_index = left_slot + 1 - first;
    const right: ?u16 = if (right_index < self.total_pages) @as(u16, @intCast(right_index)) else null;
    return .{ left, right };
}

pub fn rotateClockwise(self: *Self) void {
    self.rotation = (self.rotation + 90) % 360;
}

// The view scrolls through units: single pages, or spreads in two-page mode.

pub fn unitOf(self: *Self, page: u16) u16 {
    if (!self.dual_page) return page;
    const columns = self.spread(page);
    return columns[0] orelse columns[1].?;
}

pub fn nextUnit(self: *Self, unit: u16) ?u16 {
    var last = unit;
    if (self.dual_page) {
        const columns = self.spread(unit);
        last = columns[1] orelse columns[0].?;
    }
    if (@as(u32, last) + 1 >= self.total_pages) return null;
    return self.unitOf(last + 1);
}

pub fn prevUnit(self: *Self, unit: u16) ?u16 {
    var first = unit;
    if (self.dual_page) {
        const columns = self.spread(unit);
        first = columns[0] orelse columns[1].?;
    }
    if (first == 0) return null;
    return self.unitOf(first - 1);
}

pub fn lastUnit(self: *Self) u16 {
    return self.unitOf(self.total_pages - 1);
}

/// The worker owns the pixmap and its MuPDF context.
pub fn renderTile(self: *Self, unit: u16, zoom: f32, area: c.fz_irect) ?[*c]c.fz_pixmap {
    if (unit >= self.total_pages) return null;
    const loaded = self.loadSpread(unit) orelse return null;
    defer loaded.deinit(self.ctx);
    const layout = self.computeLayout(loaded) orelse return null;

    const bbox = c.fz_make_irect(0, 0, area.x1 - area.x0, area.y1 - area.y0);
    var pix: [*c]c.fz_pixmap = null;
    const dev = c.fz_new_tile_device_z(self.ctx, bbox, &pix) orelse return null;
    var keep_pixmap = false;
    defer if (!keep_pixmap) c.fz_drop_pixmap(self.ctx, pix);
    defer c.fz_drop_device(self.ctx, dev);

    const ctm = c.fz_concat(
        c.fz_scale(zoom, zoom),
        c.fz_translate(-@as(f32, @floatFromInt(area.x0)), -@as(f32, @floatFromInt(area.y0))),
    );
    const scissor = c.fz_rect_from_irect(bbox);
    for (loaded.pages, layout.columns) |page, column| {
        const col = column orelse continue;
        const transform = c.fz_concat(col.transform, ctm);
        const list = self.displayList(page, col.page);
        const ok = if (list != null)
            c.fz_run_display_list_z(self.ctx, list, dev, transform, scissor)
        else
            c.fz_run_page_z(self.ctx, page, dev, transform);
        if (ok == 0) return null;
    }
    if (c.fz_close_device_z(self.ctx, dev) == 0) return null;

    if (self.config.general.colorize) {
        if (self.config.general.recolor_keephue) {
            self.recolorKeepHue(pix, loaded, layout, ctm);
        } else if (c.fz_tint_pixmap_z(self.ctx, pix, self.config.general.black, self.config.general.white) == 0) return null;
    }
    keep_pixmap = true;
    return pix;
}

const max_lists = 6;

const PageList = struct {
    page: u16,
    list: *c.fz_display_list,
};

// Recorded once, so each strip replays only its part of the page.
fn displayList(self: *Self, page: [*c]c.fz_page, number: u16) ?*c.fz_display_list {
    for (self.lists) |entry| {
        if (entry) |cached| {
            if (cached.page == number) return cached.list;
        }
    }
    const list = c.fz_new_display_list_from_page_z(self.ctx, page) orelse return null;
    if (self.lists[self.lists_next]) |old| c.fz_drop_display_list(self.ctx, old.list);
    self.lists[self.lists_next] = .{ .page = number, .list = list };
    self.lists_next = (self.lists_next + 1) % max_lists;
    return list;
}

fn dropLists(self: *Self) void {
    for (&self.lists) |*entry| {
        if (entry.*) |cached| c.fz_drop_display_list(self.ctx, cached.list);
        entry.* = null;
    }
}

pub fn layoutPoint(self: *Self, page: u16, x: f32, y: f32) ?c.fz_point {
    const layout = self.layoutOf(page) orelse return null;
    for (layout.columns) |column| {
        const col = column orelse continue;
        if (col.page == page) return c.fz_transform_point(.{ .x = x, .y = y }, col.transform);
    }
    return null;
}

pub fn hitRect(self: *Self, hit: Hit) ?c.fz_rect {
    const hits = self.hitsOn(hit.page);
    if (hit.index >= hits.len) return null;
    const rect = c.fz_rect_from_quad(hits[hit.index]);
    const layout = self.layoutOf(hit.page) orelse return null;
    for (layout.columns) |column| {
        const col = column orelse continue;
        if (col.page == hit.page) return c.fz_transform_rect(rect, col.transform);
    }
    return null;
}

pub const Column = struct {
    page: u16,
    transform: c.fz_matrix,
    bounds: c.fz_rect,
};

/// The caller frees a matching link's URI.
pub fn linkAt(self: *Self, number: u16, point: c.fz_point) !?[:0]u8 {
    const page = c.fz_load_page_z(self.ctx, self.doc, number) orelse return null;
    defer c.fz_drop_page(self.ctx, page);
    const links = c.fz_load_links_z(self.ctx, page);
    defer c.fz_drop_link(self.ctx, links);
    var link = links;
    while (link != null) : (link = link.*.next) {
        if (link.*.uri != null and c.fz_is_point_inside_rect(point, link.*.rect) != 0) {
            return try self.allocator.dupeZ(u8, std.mem.span(link.*.uri));
        }
    }
    return null;
}

const TextPage = struct { page: u16, search: bool, text: *anyopaque, used: u64 };

fn textOn(self: *Self, number: u16, search: bool) ?*anyopaque {
    self.text_clock +%= 1;
    var oldest: usize = 0;
    for (&self.text_pages, 0..) |*entry, i| {
        if (entry.*) |*cached| {
            if (cached.page == number and cached.search == search) {
                cached.used = self.text_clock;
                return cached.text;
            }
            if (self.text_pages[oldest]) |prior| {
                if (cached.used < prior.used) oldest = i;
            }
        } else {
            oldest = i;
        }
    }
    const page = c.fz_load_page_z(self.ctx, self.doc, number) orelse return null;
    defer c.fz_drop_page(self.ctx, page);
    const text = c.fz_load_text_z(self.ctx, page, @intFromBool(search)) orelse return null;
    if (self.text_pages[oldest]) |prior| c.fz_drop_text_z(self.ctx, prior.text);
    self.text_pages[oldest] = .{ .page = number, .search = search, .text = text, .used = self.text_clock };
    return text;
}

fn dropText(self: *Self) void {
    for (&self.text_pages) |*entry| {
        if (entry.*) |cached| c.fz_drop_text_z(self.ctx, cached.text);
        entry.* = null;
    }
}

pub fn textAt(self: *Self, number: u16, point: c.fz_point) ?c.fz_quad {
    const text = self.textOn(number, false) orelse return null;
    var quad: c.fz_quad = undefined;
    return if (c.fz_text_at_z(text, point, &quad) != 0) quad else null;
}

/// Nearest rendered line, released by the caller with fz_free.
pub fn lineAt(self: *Self, number: u16, point: c.fz_point) ?[*:0]u8 {
    const text = self.textOn(number, false) orelse return null;
    return c.fz_copy_line_at_z(self.ctx, text, point);
}

pub fn clearSelection(self: *Self) void {
    if (self.selection_page != null) self.selection_revision +%= 1;
    self.selection_page = null;
    self.selection_quads.clearRetainingCapacity();
}

pub fn highlightSelection(self: *Self, number: u16, a: c.fz_point, b: c.fz_point) !void {
    self.clearSelection();
    const text = self.textOn(number, false) orelse return;
    var limit = @max(32, self.selection_quads.capacity);
    while (true) {
        try self.selection_quads.resize(self.allocator, limit);
        const count: usize = @intCast(c.fz_highlight_selection_z(self.ctx, text, a, b, self.selection_quads.items.ptr, @intCast(limit)));
        if (count < limit) {
            self.selection_quads.shrinkRetainingCapacity(count);
            if (count != 0) {
                self.selection_page = number;
                self.selection_revision +%= 1;
            }
            return;
        }
        limit *= 2;
    }
}

/// The caller releases the returned UTF-8 text with fz_free.
pub fn copySelection(self: *Self, number: u16, a: c.fz_point, b: c.fz_point) ?[*:0]u8 {
    if (self.selection_page != number) return null;
    const text = self.textOn(number, false) orelse return null;
    return c.fz_copy_selection_z(self.ctx, text, a, b);
}

pub fn snapWord(self: *Self, number: u16, a: *c.fz_point, b: *c.fz_point) void {
    const text = self.textOn(number, false) orelse return;
    c.fz_snap_word_z(self.ctx, text, a, b);
}

pub const Layout = struct {
    columns: [2]?Column = .{ null, null },
    width: f32 = 0,
    height: f32 = 0,
};

const LoadedSpread = struct {
    numbers: [2]?u16,
    pages: [2][*c]c.fz_page,

    fn deinit(self: LoadedSpread, ctx: [*c]c.fz_context) void {
        for (self.pages) |page| c.fz_drop_page(ctx, page);
    }
};

const max_pictures = 32;

const PageRects = struct {
    page: u16,
    len: u8,
    rects: [max_pictures]c.fz_rect,
};

// From a two-entry cache; the slice is valid until the next call.
fn pictureRects(self: *Self, page: [*c]c.fz_page, number: u16) []const c.fz_rect {
    for (&self.picture_cache) |*entry| {
        if (entry.*) |*cached| {
            if (cached.page == number) return cached.rects[0..cached.len];
        }
    }
    var fresh = PageRects{ .page = number, .len = 0, .rects = undefined };
    const n = c.fz_page_image_rects_z(self.ctx, page, &fresh.rects, max_pictures);
    fresh.len = @intCast(@max(0, n));
    self.picture_cache[1] = self.picture_cache[0];
    self.picture_cache[0] = fresh;
    return self.picture_cache[0].?.rects[0..fresh.len];
}

// RGB weights for lightness, as in zathura.
const weights = [3]f32{ 0.30, 0.59, 0.11 };
// Larger than f32 rounding noise on gray pixels, well below 0.11/255 (~4.3e-4).
const epsilon: f32 = 1e-6;

const RecolorParams = struct {
    l1: f32,
    l2: f32,
    dl: f32,
    abs_dl: f32,
    has_dl: bool,
    dark_off: [3]f32,
    light_off: [3]f32,

    fn init(black: i32, white: i32) RecolorParams {
        const dark = rgbOf(black);
        const light = rgbOf(white);
        const l1 = lightness(dark);
        const l2 = lightness(light);
        const dl = l2 - l1;
        const abs_dl = @abs(dl);
        return .{
            .l1 = l1,
            .l2 = l2,
            .dl = dl,
            .abs_dl = abs_dl,
            .has_dl = abs_dl > epsilon,
            .dark_off = .{ dark[0] - l1, dark[1] - l1, dark[2] - l1 },
            .light_off = .{ light[0] - l2, light[1] - l2, light[2] - l2 },
        };
    }
};

fn lightness(rgb: [3]f32) f32 {
    return weights[0] * rgb[0] + weights[1] * rgb[1] + weights[2] * rgb[2];
}

fn rgbOf(color: i32) [3]f32 {
    const bits: u32 = @bitCast(color);
    return .{
        @as(f32, @floatFromInt((bits >> 16) & 0xff)) / 255.0,
        @as(f32, @floatFromInt((bits >> 8) & 0xff)) / 255.0,
        @as(f32, @floatFromInt(bits & 0xff)) / 255.0,
    };
}

// zathura's recolor-keephue for opaque colors, simplified using lv == original.
fn recolorPixel(r_u8: u8, g_u8: u8, b_u8: u8, p: RecolorParams) [3]u8 {
    const inv255: f32 = 1.0 / 255.0;
    const rgb = [3]f32{
        @as(f32, @floatFromInt(r_u8)) * inv255,
        @as(f32, @floatFromInt(g_u8)) * inv255,
        @as(f32, @floatFromInt(b_u8)) * inv255,
    };
    const orig = lightness(rgb);
    const h = [3]f32{ rgb[0] - orig, rgb[1] - orig, rgb[2] - orig };
    const l = orig * p.dl + p.l1;

    var su: f32 = 0;
    if (p.has_dl and (@abs(h[0]) > epsilon or @abs(h[1]) > epsilon or @abs(h[2]) > epsilon)) {
        var u_orig = std.math.floatMax(f32);
        var u_dest = std.math.floatMax(f32);
        for (h) |hk| {
            if (hk > epsilon) {
                u_orig = @min(@abs((1.0 - orig) / hk), u_orig);
                u_dest = @min(@abs((1.0 - l) / hk), u_dest);
            } else if (hk < -epsilon) {
                u_orig = @min(@abs(orig / hk), u_orig);
                u_dest = @min(@abs(l / hk), u_dest);
            }
        }
        if (u_orig > epsilon) su = @min(u_dest / u_orig, p.abs_dl);
    }

    const tr1 = 1.0 - @max(@max(rgb[0], rgb[1]), rgb[2]);
    const tr2 = @min(@min(rgb[0], rgb[1]), rgb[2]);
    var out: [3]u8 = undefined;
    for (0..3) |k| {
        const value = tr1 * p.dark_off[k] + tr2 * p.light_off[k] + (l + su * h[k]);
        out[k] = @intFromFloat(std.math.clamp(value, 0.0, 1.0) * 255.0 + 0.5);
    }
    return out;
}

fn recolorSpanSimd(row_pixels: [*]u8, start_x: usize, end_x: usize, p: RecolorParams) void {
    const Vec = @Vector(4, f32);
    const ones: Vec = @splat(1.0);
    const zeros: Vec = @splat(0.0);
    const half: Vec = @splat(0.5);
    const inv255: Vec = @splat(1.0 / 255.0);
    const scale255: Vec = @splat(255.0);
    const eps_v: Vec = @splat(epsilon);
    const neg_eps_v: Vec = @splat(-epsilon);
    const max_v: Vec = @splat(std.math.floatMax(f32));
    const w0: Vec = @splat(weights[0]);
    const w1: Vec = @splat(weights[1]);
    const w2: Vec = @splat(weights[2]);
    const l1_v: Vec = @splat(p.l1);
    const dl_v: Vec = @splat(p.dl);
    const abs_dl_v: Vec = @splat(p.abs_dl);
    const dark_off_v = [3]Vec{ @splat(p.dark_off[0]), @splat(p.dark_off[1]), @splat(p.dark_off[2]) };
    const light_off_v = [3]Vec{ @splat(p.light_off[0]), @splat(p.light_off[1]), @splat(p.light_off[2]) };

    var x = start_x;
    while (x + 4 <= end_x) : (x += 4) {
        const base = row_pixels + x * 3;
        const r: Vec = Vec{
            @floatFromInt(base[0]),
            @floatFromInt(base[3]),
            @floatFromInt(base[6]),
            @floatFromInt(base[9]),
        } * inv255;
        const g: Vec = Vec{
            @floatFromInt(base[1]),
            @floatFromInt(base[4]),
            @floatFromInt(base[7]),
            @floatFromInt(base[10]),
        } * inv255;
        const b: Vec = Vec{
            @floatFromInt(base[2]),
            @floatFromInt(base[5]),
            @floatFromInt(base[8]),
            @floatFromInt(base[11]),
        } * inv255;

        const orig = w0 * r + w1 * g + w2 * b;
        const h = [3]Vec{ r - orig, g - orig, b - orig };
        const l = orig * dl_v + l1_v;

        var su: Vec = zeros;
        if (p.has_dl) {
            var u_orig: Vec = max_v;
            var u_dest: Vec = max_v;
            var any_h: @Vector(4, bool) = @splat(false);
            inline for (0..3) |k| {
                const hk = h[k];
                const pos = hk > eps_v;
                const neg = hk < neg_eps_v;
                const active = pos | neg;
                any_h = any_h | active;
                const safe_hk = @select(f32, active, hk, ones);
                const num_orig = @select(f32, pos, ones - orig, orig);
                const num_dest = @select(f32, pos, ones - l, l);
                u_orig = @min(u_orig, @select(f32, active, @abs(num_orig / safe_hk), max_v));
                u_dest = @min(u_dest, @select(f32, active, @abs(num_dest / safe_hk), max_v));
            }
            const valid = any_h & (u_orig > eps_v);
            const safe_u_orig = @select(f32, valid, u_orig, ones);
            su = @select(f32, valid, @min(u_dest / safe_u_orig, abs_dl_v), zeros);
        }

        const tr1 = ones - @max(@max(r, g), b);
        const tr2 = @min(@min(r, g), b);
        const out_r: @Vector(4, u32) = @intFromFloat(@min(@max(tr1 * dark_off_v[0] + tr2 * light_off_v[0] + (l + su * h[0]), zeros), ones) * scale255 + half);
        const out_g: @Vector(4, u32) = @intFromFloat(@min(@max(tr1 * dark_off_v[1] + tr2 * light_off_v[1] + (l + su * h[1]), zeros), ones) * scale255 + half);
        const out_b: @Vector(4, u32) = @intFromFloat(@min(@max(tr1 * dark_off_v[2] + tr2 * light_off_v[2] + (l + su * h[2]), zeros), ones) * scale255 + half);
        inline for (0..4) |lane| {
            base[lane * 3 + 0] = @intCast(out_r[lane]);
            base[lane * 3 + 1] = @intCast(out_g[lane]);
            base[lane * 3 + 2] = @intCast(out_b[lane]);
        }
    }
    while (x < end_x) : (x += 1) {
        const i = x * 3;
        const out = recolorPixel(row_pixels[i], row_pixels[i + 1], row_pixels[i + 2], p);
        row_pixels[i] = out[0];
        row_pixels[i + 1] = out[1];
        row_pixels[i + 2] = out[2];
    }
}

fn recolorKeepHue(self: *Self, pix: [*c]c.fz_pixmap, loaded: LoadedSpread, layout: Layout, ctm: c.fz_matrix) void {
    const params = RecolorParams.init(self.config.general.black, self.config.general.white);

    var keep: [2 * max_pictures]c.fz_irect = undefined;
    var keep_len: usize = 0;
    if (self.config.general.recolor_reverse_video) {
        for (loaded.pages, layout.columns) |page, column| {
            const col = column orelse continue;
            for (self.pictureRects(page, col.page)) |r| {
                const on_image = c.fz_transform_rect(c.fz_transform_rect(r, col.transform), ctm);
                keep[keep_len] = c.fz_round_rect(on_image);
                keep_len += 1;
            }
        }
    }

    const width: usize = @intCast(c.fz_pixmap_width(self.ctx, pix));
    const height: usize = @intCast(c.fz_pixmap_height(self.ctx, pix));
    const stride: usize = @intCast(c.fz_pixmap_stride(self.ctx, pix));
    const samples = c.fz_pixmap_samples(self.ctx, pix);
    // Text pages hold few colors; switch to SIMD once high color diversity appears.
    const slots = 4096;
    const simd_miss_threshold = 1024;
    var memo_key = [_]u32{0} ** slots;
    var memo_out: [slots][3]u8 = undefined;
    var misses: usize = 0;
    var prev_key: u32 = 0;
    var prev_out: [3]u8 = undefined;

    for (0..height) |y| {
        const row_pixels = samples + y * stride;
        const yi: i32 = @intCast(y);

        // Collect x-spans of image rects intersecting this row once per row.
        var skip: [2 * max_pictures][2]usize = undefined;
        var skip_len: usize = 0;
        for (keep[0..keep_len]) |r| {
            if (yi < r.y0 or yi >= r.y1) continue;
            // A picture can lie wholly left or right of this tile.
            const x0: usize = @intCast(@max(0, r.x0));
            const x1: usize = @intCast(@max(0, @min(@as(i32, @intCast(width)), r.x1)));
            if (x0 < x1) {
                skip[skip_len] = .{ x0, x1 };
                skip_len += 1;
            }
        }
        // Sort the tiny list of intersecting x-intervals (insertion sort).
        if (skip_len > 1) {
            for (1..skip_len) |idx| {
                const cur = skip[idx];
                var j = idx;
                while (j > 0 and skip[j - 1][0] > cur[0]) : (j -= 1) skip[j] = skip[j - 1];
                skip[j] = cur;
            }
        }

        var cursor: usize = 0;
        var interval_idx: usize = 0;
        while (cursor < width) {
            var span_end = width;
            while (interval_idx < skip_len) {
                const iv = skip[interval_idx];
                if (iv[1] <= cursor) {
                    interval_idx += 1;
                    continue;
                }
                if (iv[0] <= cursor) {
                    cursor = iv[1];
                    interval_idx += 1;
                    continue;
                }
                span_end = iv[0];
                break;
            }
            if (cursor >= span_end) break;

            if (misses >= simd_miss_threshold) {
                recolorSpanSimd(row_pixels, cursor, span_end, params);
            } else {
                var x = cursor;
                while (x < span_end) : (x += 1) {
                    const i = x * 3;
                    const r = row_pixels[i];
                    const g = row_pixels[i + 1];
                    const b = row_pixels[i + 2];
                    const packed_rgb = (@as(u32, r) << 16) | (@as(u32, g) << 8) | b;
                    const key = packed_rgb | 0x8000_0000;
                    if (key == prev_key) {
                        row_pixels[i] = prev_out[0];
                        row_pixels[i + 1] = prev_out[1];
                        row_pixels[i + 2] = prev_out[2];
                        continue;
                    }
                    const slot = (packed_rgb *% 2654435761) >> 20 & (slots - 1);
                    if (memo_key[slot] != key) {
                        misses += 1;
                        if (misses >= simd_miss_threshold) {
                            recolorSpanSimd(row_pixels, x, span_end, params);
                            break;
                        }
                        memo_out[slot] = recolorPixel(r, g, b, params);
                        memo_key[slot] = key;
                    }
                    prev_key = key;
                    prev_out = memo_out[slot];
                    row_pixels[i] = prev_out[0];
                    row_pixels[i + 1] = prev_out[1];
                    row_pixels[i + 2] = prev_out[2];
                }
            }
            cursor = span_end;
        }
    }
}

pub const max_hits = 256;

pub const Hit = struct {
    page: u16,
    index: u16,
};

const PageHits = struct {
    page: u16,
    len: u16,
    quads: [max_hits]c.fz_quad,
};

pub fn setSearch(self: *Self, needle: []const u8, backward: bool) !void {
    if (self.search_needle) |previous| {
        if (std.mem.eql(u8, previous, needle)) {
            self.search_backward = backward;
            self.search_hit = null;
            return;
        }
    }
    const owned = try self.allocator.dupeZ(u8, needle);
    self.clearSearch();
    self.search_needle = owned;
    self.search_backward = backward;
}

pub fn clearSearch(self: *Self) void {
    if (self.search_needle) |needle| self.allocator.free(needle);
    self.search_needle = null;
    self.search_hit = null;
    self.search_revision +%= 1;
    self.hit_cache = @splat(null);
    self.hit_next = 0;
}

// The slice is valid until the next call.
pub fn hitsOn(self: *Self, number: u16) []const c.fz_quad {
    const needle = self.search_needle orelse return &.{};
    for (&self.hit_cache) |*entry| {
        if (entry.*) |*cached| {
            if (cached.page == number) return cached.quads[0..cached.len];
        }
    }
    const entry = &self.hit_cache[self.hit_next];
    self.hit_next = (self.hit_next + 1) % self.hit_cache.len;
    entry.* = .{ .page = number, .len = 0, .quads = undefined };
    const fresh = &entry.*.?;
    if (self.textOn(number, true)) |text| {
        const n = c.fz_search_text_z(self.ctx, text, needle.ptr, &fresh.quads, max_hits);
        fresh.len = @intCast(@max(0, n));
    }
    return fresh.quads[0..fresh.len];
}

pub const Search = struct {
    page: u16,
    from: ?u16,
    forward: bool,
    step: u32 = 0,

    pub const Progress = union(enum) { hit: Hit, none, pending };

    pub fn advance(self: *Search, pdf: *Self) Progress {
        const total: u32 = pdf.total_pages;
        if (self.step >= total + @as(u32, @intFromBool(self.from != null))) return .none;
        const offset = self.step % total;
        const page: u16 = @intCast(if (self.forward) (self.page + offset) % total else (self.page + total - offset) % total);
        const hits = pdf.hitsOn(page);
        const first = self.step == 0;
        self.step += 1;
        if (first) {
            if (self.from) |index| {
                if (self.forward and index + 1 < hits.len) return .{ .hit = .{ .page = page, .index = index + 1 } };
                if (!self.forward and index > 0 and index - 1 < hits.len) return .{ .hit = .{ .page = page, .index = index - 1 } };
                return .pending;
            }
        }
        if (hits.len == 0) return .pending;
        return .{ .hit = .{ .page = page, .index = if (self.forward) 0 else @intCast(hits.len - 1) } };
    }
};

const max_marks = 8;

const PageMarks = struct {
    page: u16,
    rect: c.fz_rect,
};

// With trim_margins, only what is printed, plus trim_padding.
fn pageBox(self: *Self, page: [*c]c.fz_page, number: u16) ?c.fz_rect {
    var bounds: c.fz_rect = undefined;
    if (c.fz_bound_page_z(self.ctx, page, &bounds) == 0) return null;
    if (!self.config.general.trim_margins) return bounds;
    const marks = self.pageMarks(page, number);
    if (c.fz_is_empty_rect(marks) != 0) return bounds;
    const box = c.fz_intersect_rect(c.fz_expand_rect(marks, self.config.general.trim_padding), bounds);
    return if (c.fz_is_empty_rect(box) != 0) bounds else box;
}

fn pageMarks(self: *Self, page: [*c]c.fz_page, number: u16) c.fz_rect {
    for (self.marks_cache) |entry| {
        if (entry) |cached| {
            if (cached.page == number) return cached.rect;
        }
    }
    const rect = c.fz_page_marks_z(self.ctx, page);
    self.marks_cache[self.marks_next] = .{ .page = number, .rect = rect };
    self.marks_next = (self.marks_next + 1) % max_marks;
    return rect;
}

pub fn toggleTrim(self: *Self) void {
    self.config.general.trim_margins = !self.config.general.trim_margins;
}

// Either column may be empty. Null while MuPDF cannot load a page yet.
fn loadSpread(self: *Self, page_number: u16) ?LoadedSpread {
    const numbers = if (self.dual_page) self.spread(page_number) else [2]?u16{ page_number, null };
    var loaded = LoadedSpread{ .numbers = numbers, .pages = .{ null, null } };
    for (numbers, 0..) |number, i| {
        const n = number orelse continue;
        loaded.pages[i] = c.fz_load_page_z(self.ctx, self.doc, @as(c_int, n));
        if (loaded.pages[i] == null) {
            loaded.deinit(self.ctx);
            return null;
        }
    }
    return loaded;
}

fn computeLayout(self: *Self, loaded: LoadedSpread) ?Layout {
    const turn = c.fz_rotate(@floatFromInt(self.rotation));
    const empty = c.fz_rect{ .x0 = 0, .y0 = 0, .x1 = 0, .y1 = 0 };
    var boxes = [2]c.fz_rect{ empty, empty };
    for (loaded.pages, 0..) |page, i| {
        if (page != null) {
            const box = self.pageBox(page, loaded.numbers[i].?) orelse return null;
            boxes[i] = c.fz_transform_rect(box, turn);
        }
    }
    const left_width = if (loaded.pages[0] != null) rectWidth(boxes[0]) else rectWidth(boxes[1]);
    const right_width: f32 = if (!self.dual_page) 0 else if (loaded.pages[1] != null) rectWidth(boxes[1]) else left_width;
    const gap: f32 = if (self.dual_page) page_gap else 0;

    var layout = Layout{
        .width = left_width + gap + right_width,
        .height = @max(rectHeight(boxes[0]), rectHeight(boxes[1])),
    };
    const lefts = [2]f32{ 0, left_width + gap };
    for (loaded.pages, 0..) |page, i| {
        if (page == null) continue;
        const offset = c.fz_translate(lefts[i] - boxes[i].x0, -boxes[i].y0);
        layout.columns[i] = .{
            .page = loaded.numbers[i].?,
            .transform = c.fz_concat(turn, offset),
            .bounds = c.fz_transform_rect(boxes[i], offset),
        };
    }
    return layout;
}

pub fn layoutOf(self: *Self, page_number: u16) ?Layout {
    const loaded = self.loadSpread(page_number) orelse return null;
    defer loaded.deinit(self.ctx);
    return self.computeLayout(loaded);
}

fn rectWidth(r: c.fz_rect) f32 {
    return r.x1 - r.x0;
}

fn rectHeight(r: c.fz_rect) f32 {
    return r.y1 - r.y0;
}
