const Self = @This();
const std = @import("std");
const vaxis = @import("vaxis");
const Context = @import("../Context.zig").Context;
const Config = @import("../config/Config.zig");
const c = @import("../handlers/PdfHandler.zig").c;

// Newer MuPDF's fz_outline has bitfields, so Zig sees it as opaque; read
// its fields through fitz-z.c.
const Entry = struct {
    node: ?*c.fz_outline,
    depth: u16,
    // 0-based, or -1 for entries without a page in this document.
    page: i32,
    // The target's y; NaN shows the page top.
    y: f32,
    // Drawn text must outlive the frame.
    number: [12]u8 = undefined,
    number_len: u8 = 0,
};

context: *Context,
outline: ?*c.fz_outline,
entries: std.ArrayList(Entry) = .{},
selected: usize = 0,
top: usize = 0,
pending_g: bool = false,

/// Null when the document has no outline.
pub fn init(context: *Context) ?Self {
    const pdf = &context.document_handler.pdf_handler;
    const outline = c.fz_load_outline_z(pdf.ctx, pdf.doc);
    if (outline == null) return null;

    var self = Self{ .context = context, .outline = outline };
    self.rebuild() catch {
        self.deinit();
        return null;
    };
    if (self.entries.items.len == 0) {
        self.deinit();
        return null;
    }
    const current: i32 = context.currentPage();
    for (self.entries.items, 0..) |entry, i| {
        if (entry.page >= 0 and entry.page <= current) self.selected = i;
    }
    return self;
}

pub fn deinit(self: *Self) void {
    self.entries.deinit(self.context.allocator);
    c.fz_drop_outline(self.context.document_handler.pdf_handler.ctx, self.outline);
}

fn rebuild(self: *Self) error{OutOfMemory}!void {
    self.entries.clearRetainingCapacity();
    try self.walk(self.outline, 0);
    if (self.selected >= self.entries.items.len) self.selected = self.entries.items.len -| 1;
}

fn walk(self: *Self, first: ?*c.fz_outline, depth: u16) error{OutOfMemory}!void {
    const pdf = &self.context.document_handler.pdf_handler;
    var node = first;
    while (node != null) : (node = c.fz_outline_next_z(node)) {
        var y = std.math.nan(f32);
        const page = c.fz_outline_page_z(pdf.ctx, pdf.doc, node, &y);
        var entry = Entry{ .node = node, .depth = depth, .page = page, .y = y };
        if (page >= 0) {
            const text = std.fmt.bufPrint(&entry.number, " {d}", .{page + 1}) catch "";
            entry.number_len = @intCast(text.len);
        }
        try self.entries.append(self.context.allocator, entry);
        const down = c.fz_outline_down_z(node);
        if (c.fz_outline_is_open_z(node) != 0 and down != null) try self.walk(down, depth + 1);
    }
}

pub fn handleKeyStroke(self: *Self, key: vaxis.Key, _: Config.KeyMap) !void {
    const was_g = self.pending_g;
    self.pending_g = false;
    const last = self.entries.items.len -| 1;

    if (key.matches(vaxis.Key.escape, .{}) or key.matches(vaxis.Key.tab, .{}) or key.matches('q', .{})) {
        self.context.changeMode(.view);
    } else if (key.matches(vaxis.Key.enter, .{}) or key.matches(vaxis.Key.space, .{})) {
        self.jump();
    } else if (key.matches('j', .{}) or key.matches(vaxis.Key.down, .{})) {
        self.selected = @min(self.selected + 1, last);
    } else if (key.matches('k', .{}) or key.matches(vaxis.Key.up, .{})) {
        self.selected -|= 1;
    } else if (key.matches('l', .{}) or key.matches(vaxis.Key.right, .{})) {
        try self.setOpen(true);
    } else if (key.matches('h', .{}) or key.matches(vaxis.Key.left, .{})) {
        try self.close();
    } else if (key.matches('g', .{})) {
        if (was_g) self.selected = 0 else self.pending_g = true;
    } else if (key.matches('g', .{ .shift = true })) {
        self.selected = last;
    }
}

fn setOpen(self: *Self, open: bool) !void {
    const node = self.entries.items[self.selected].node;
    if (c.fz_outline_down_z(node) == null) return;
    c.fz_outline_set_open_z(node, @intFromBool(open));
    try self.rebuild();
}

fn close(self: *Self) !void {
    const entry = self.entries.items[self.selected];
    if (c.fz_outline_down_z(entry.node) != null and c.fz_outline_is_open_z(entry.node) != 0)
        return self.setOpen(false);
    var i = self.selected;
    while (i > 0) {
        i -= 1;
        if (self.entries.items[i].depth < entry.depth) {
            self.selected = i;
            return;
        }
    }
}

fn jump(self: *Self) void {
    const entry = self.entries.items[self.selected];
    if (entry.page < 0) return;
    const page: u16 = @intCast(entry.page);
    const y = entry.y;
    const ctx = self.context;
    // Leaving drops the outline and this IndexMode; use only copies after.
    ctx.changeMode(.view);
    ctx.view.recordJump();
    ctx.view.goToPoint(page, y);
}

pub fn draw(self: *Self, win: vaxis.Window) void {
    const rows: usize = win.height;
    if (rows == 0 or self.entries.items.len == 0) return;
    if (self.selected < self.top) self.top = self.selected;
    if (self.selected >= self.top + rows) self.top = self.selected + 1 - rows;

    const end = @min(self.entries.items.len, self.top + rows);
    for (self.entries.items[self.top..end], 0..) |*entry, row| {
        const node = entry.node;
        const style = vaxis.Cell.Style{ .reverse = self.top + row == self.selected };
        const line = win.child(.{ .y_off = @intCast(row), .height = 1 });
        line.fill(.{ .style = style });

        const marker = if (c.fz_outline_down_z(node) == null) "  " else if (c.fz_outline_is_open_z(node) != 0) "▾ " else "▸ ";
        const c_title = c.fz_outline_title_z(node);
        const title: []const u8 = if (c_title != null) std.mem.span(c_title) else "";
        const indent: u16 = @intCast(@min(@as(usize, entry.depth) * 2, win.width));
        _ = line.print(&.{
            .{ .text = marker, .style = style },
            .{ .text = title, .style = style },
        }, .{ .col_offset = indent, .wrap = .none });

        const number = entry.number[0..entry.number_len];
        _ = line.print(&.{.{ .text = number, .style = style }}, .{
            .col_offset = @intCast(win.width -| number.len),
            .wrap = .none,
        });
    }
}
