const std = @import("std");
const builtin = @import("builtin");
const fastb64z = @import("fastb64z");
const Writer = std.Io.Writer;

pub const Transport = enum {
    direct,
    tmux,
};

pub const Medium = enum {
    direct,
    file,
    shm,
};

pub fn delete(w: *Writer, id: u32) !void {
    try w.print("\x1b_Ga=d,d=I,i={d},q=2\x1b\\", .{id});
}

pub fn disposeFile(allocator: std.mem.Allocator, path: []u8) void {
    std.fs.cwd().deleteFile(path) catch {};
    allocator.free(path);
}

pub fn writeTileFile(allocator: std.mem.Allocator, data: []const u8) ![]u8 {
    const tmpdir = std.posix.getenv("TMPDIR") orelse "";
    const trimmed = if (std.fs.path.isAbsolute(tmpdir)) std.mem.trimEnd(u8, tmpdir, "/") else "/tmp";
    const parent = if (trimmed.len == 0) "/" else trimmed;
    var random: [16]u8 = undefined;
    std.crypto.random.bytes(&random);
    const name = std.fmt.bytesToHex(random, .lower);
    const path = try std.fmt.allocPrint(allocator, "{s}/tty-graphics-protocol-fancy-cat-{s}", .{ parent, name });
    errdefer allocator.free(path);
    const file = try std.fs.cwd().createFile(path, .{ .exclusive = true, .mode = 0o600 });
    defer file.close();
    errdefer std.fs.cwd().deleteFile(path) catch {};
    try file.writeAll(data);
    return path;
}

pub fn disposeShm(allocator: std.mem.Allocator, name: [:0]u8) void {
    _ = std.c.shm_unlink(name.ptr);
    allocator.free(name);
}

/// Keep shared memory names within the 31-byte macOS limit.
pub fn writeTileShm(allocator: std.mem.Allocator, data: []const u8) ![:0]u8 {
    var random: [10]u8 = undefined;
    std.crypto.random.bytes(&random);
    const hex = std.fmt.bytesToHex(random, .lower);
    var name_buf: [32]u8 = undefined;
    const slice = std.fmt.bufPrint(&name_buf, "/fc-{s}", .{hex}) catch unreachable;
    const name = try allocator.dupeZ(u8, slice);
    errdefer allocator.free(name);

    const flags: std.c.O = .{ .ACCMODE = .RDWR, .CREAT = true, .EXCL = true };
    const fd = std.c.shm_open(name.ptr, @bitCast(flags), 0o600);
    if (fd < 0) return error.ShmOpenFailed;
    errdefer _ = std.c.shm_unlink(name.ptr);
    defer std.posix.close(fd);

    if (data.len > 0) {
        if (builtin.os.tag == .linux) {
            const file: std.fs.File = .{ .handle = fd };
            try file.writeAll(data);
        } else {
            // macOS requires mmap for shared memory writes.
            try std.posix.ftruncate(fd, data.len);
            const mapped = try std.posix.mmap(
                null,
                data.len,
                std.posix.PROT.READ | std.posix.PROT.WRITE,
                .{ .TYPE = .SHARED },
                fd,
                0,
            );
            defer std.posix.munmap(mapped);
            @memcpy(mapped, data);
        }
    }
    return name;
}

pub const LocalProbe = struct {
    shm: ?[:0]u8 = null,
    file: ?[]u8 = null,

    pub fn init(allocator: std.mem.Allocator) LocalProbe {
        const pixel = [3]u8{ 0, 0, 0 };
        return .{
            .shm = writeTileShm(allocator, &pixel) catch null,
            .file = writeTileFile(allocator, &pixel) catch null,
        };
    }

    // Let vaxis handle the sole DA1 reply and any keystrokes.
    pub fn send(self: LocalProbe, w: *Writer) !void {
        const encoder = fastb64z.standard.Encoder;
        var buf: [std.fs.max_path_bytes * 2]u8 = undefined;
        if (self.shm) |name| {
            try w.print("\x1b_Ga=q,t=s,f=24,s=1,v=1,S=3,i=31337,q=2;{s}\x1b\\", .{encoder.encode(&buf, name)});
        }
        if (self.file) |path| {
            try w.print("\x1b_Ga=q,t=t,f=24,s=1,v=1,i=31338,q=2;{s}\x1b\\", .{encoder.encode(&buf, path)});
        }
    }

    // A missing probe means the terminal unlinked it.
    pub fn finish(self: LocalProbe, allocator: std.mem.Allocator) struct { medium: Medium, file_fallback: bool } {
        const shm_ok = if (self.shm) |name| blk: {
            defer allocator.free(name);
            break :blk std.posix.errno(std.c.shm_unlink(name.ptr)) == .NOENT;
        } else false;
        const file_ok = if (self.file) |path| blk: {
            defer allocator.free(path);
            std.fs.cwd().deleteFile(path) catch |err| break :blk err == error.FileNotFound;
            break :blk false;
        } else false;
        return .{
            .medium = if (shm_ok) .shm else if (file_ok) .file else .direct,
            .file_fallback = file_ok,
        };
    }
};

/// tmux resets modes after each passthrough envelope; batch a frame's images.
pub const TmuxBatch = struct {
    writer: *Writer,
    started: bool = false,

    pub fn beginCommand(self: *TmuxBatch) !*Writer {
        if (!self.started) {
            try self.writer.writeAll("\x1bPtmux;");
            self.started = true;
        }
        try self.writer.writeAll("\x1b\x1b_G");
        return self.writer;
    }

    pub fn endCommand(self: *TmuxBatch) !void {
        try self.writer.writeAll("\x1b\x1b\\");
    }

    pub fn deleteImage(self: *TmuxBatch, id: u32) !void {
        const w = try self.beginCommand();
        try w.print("a=d,d=I,i={d},q=2", .{id});
        try self.endCommand();
    }

    pub fn finish(self: *TmuxBatch) !void {
        if (self.started) try self.writer.writeAll("\x1b\\");
    }
};

test "only consumed probes enable local uploads" {
    const allocator = std.testing.allocator;
    const ignored = LocalProbe.init(allocator).finish(allocator);
    try std.testing.expectEqual(Medium.direct, ignored.medium);
    try std.testing.expect(!ignored.file_fallback);

    const probe = LocalProbe.init(allocator);
    if (probe.file) |path| try std.fs.cwd().deleteFile(path);
    const result = probe.finish(allocator);
    try std.testing.expectEqual(if (probe.file != null) Medium.file else Medium.direct, result.medium);
    try std.testing.expectEqual(probe.file != null, result.file_fallback);
}
