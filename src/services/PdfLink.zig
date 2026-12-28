//! Opens links to PDFs in or below the document's folder.
const std = @import("std");
const Tmux = @import("../Tmux.zig");
const Spawn = @import("../utilities/Spawn.zig");
const c = @import("../handlers/PdfHandler.zig").c;

/// The encoded path of a relative PDF link, or null.
pub fn relativePath(uri: []const u8) ?[]const u8 {
    // MuPDF gives file://PATH, or file:PATH#page=N for LaTeX's links.
    var path = uri[0 .. std.mem.indexOfScalar(u8, uri, '#') orelse uri.len];
    if (std.mem.startsWith(u8, path, "file:")) {
        path = path["file:".len..];
        if (std.mem.startsWith(u8, path, "//")) path = path[2..];
    } else if (std.mem.indexOfScalar(u8, path, ':') != null) {
        return null; // another scheme
    }
    if (!std.ascii.endsWithIgnoreCase(path, ".pdf") or std.fs.path.isAbsolute(path)) return null;
    return path;
}

/// Uses a tmux split, a Ghostty tab or the default viewer.
pub fn open(allocator: std.mem.Allocator, ctx: [*c]c.fz_context, uri: [:0]const u8, encoded_path: []const u8, document: []const u8, in_tmux: bool) !void {
    const buffer = try allocator.dupe(u8, encoded_path);
    defer allocator.free(buffer);
    const path = std.Uri.percentDecodeInPlace(buffer);
    if (std.fs.path.isAbsolute(path)) return error.OutsideFolder;
    for (path) |byte| if (std.ascii.isControl(byte)) return error.InvalidPath;

    const folder = try std.fs.cwd().realpathAlloc(allocator, std.fs.path.dirname(document) orelse ".");
    defer allocator.free(folder);
    const joined = try std.fs.path.join(allocator, &.{ folder, path });
    defer allocator.free(joined);
    const resolved = try std.fs.cwd().realpathAlloc(allocator, joined);
    defer allocator.free(resolved);
    const target = try allocator.dupeZ(u8, resolved);
    defer allocator.free(target);
    if (!within(target, folder)) return error.OutsideFolder;
    if (!std.ascii.endsWithIgnoreCase(target, ".pdf") or (try std.fs.cwd().statFile(target)).kind != .file) return error.NotPdf;

    var page_buffer: [8]u8 = undefined;
    const page = try pageArgument(ctx, target, uri, &page_buffer);
    var exe_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const viewer = [_][]const u8{ try executable(&exe_buffer), target, page orelse "" };
    const command = viewer[0..if (page == null) 2 else 3];
    const directory = std.fs.path.dirname(target).?;

    if (in_tmux) return Tmux.splitRight(allocator, directory, command);
    if (inLocalGhostty()) {
        // Fails before Ghostty 1.4.
        if (openTab(allocator, directory, command)) return else |_| {}
    }
    try Spawn.detached(allocator, &.{ "xdg-open", target }, null, null);
}

pub fn reason(err: anyerror) []const u8 {
    return switch (err) {
        error.FileNotFound => "not found",
        error.InvalidPath => "invalid file name",
        error.OutsideFolder => "outside this document's folder",
        error.NotPdf => "not a readable PDF",
        error.SplitFailed => "tmux could not split the pane",
        else => @errorName(err),
    };
}

fn within(path: []const u8, folder: []const u8) bool {
    if (!std.mem.startsWith(u8, path, folder)) return false;
    return std.mem.endsWith(u8, folder, "/") or (path.len > folder.len and path[folder.len] == '/');
}

/// The link's 1-based page, or null.
fn pageArgument(ctx: [*c]c.fz_context, path: [:0]const u8, uri: [:0]const u8, buffer: []u8) !?[]const u8 {
    const doc = c.fz_open_document_z(ctx, path.ptr) orelse return error.NotPdf;
    defer c.fz_drop_document(ctx, doc);
    // MuPDF also opens other formats named .pdf.
    if (c.fz_is_pdf_z(ctx, doc) == 0) return error.NotPdf;
    const count = c.fz_count_pages_z(ctx, doc);
    if (count <= 0 or count > std.math.maxInt(u16)) return error.NotPdf;

    const fragment = std.mem.indexOfScalar(u8, uri, '#') orelse return null;
    var x: f32 = 0;
    var y: f32 = 0;
    const page = c.fz_resolve_link_page_z(ctx, doc, uri[fragment..].ptr, &x, &y);
    if (page < 0 or page >= count) return null;
    return try std.fmt.bufPrint(buffer, "{d}", .{page + 1});
}

fn executable(buffer: *[std.fs.max_path_bytes]u8) ![]const u8 {
    const path = try std.fs.selfExePath(buffer);
    // Linux adds this once an update replaces the binary.
    const replaced = " (deleted)";
    return if (std.mem.endsWith(u8, path, replaced)) path[0 .. path.len - replaced.len] else path;
}

fn inLocalGhostty() bool {
    if (std.posix.getenv("SSH_CONNECTION")) |ssh| if (ssh.len != 0) return false;
    return std.mem.eql(u8, std.posix.getenv("TERM_PROGRAM") orelse "", "ghostty");
}

fn openTab(allocator: std.mem.Allocator, directory: []const u8, command: []const []const u8) !void {
    const argv = try std.mem.concat(allocator, []const u8, &.{ &.{ "ghostty", "+new-tab", "-e" }, command });
    defer allocator.free(argv);
    const result = try std.process.Child.run(.{ .allocator = allocator, .argv = argv, .cwd = directory });
    allocator.free(result.stdout);
    allocator.free(result.stderr);
    if (result.term != .Exited or result.term.Exited != 0) return error.TabFailed;
}
