const Self = @This();
const std = @import("std");
const fastb64z = @import("fastb64z");
const FastZlib = @import("FastZlib.zig");
const Config = @import("config/Config.zig");
const PdfHandler = @import("handlers/PdfHandler.zig");
const Snapshot = @import("services/PdfSnapshot.zig");
const c = PdfHandler.c;
const Graphics = @import("Graphics.zig");
const Transport = Graphics.Transport;

pub const Key = struct { unit: u16, row: u16, col: u16, tint: u64 = 0 };
pub const Mark = struct { rect: c.fz_irect, color: [4]u8 };
pub const Request = struct {
    key: Key,
    area: c.fz_irect,
    bytes: usize,
    visible: bool,
    mark_start: usize = 0,
    mark_count: usize = 0,
};
pub const capacity = 32;
const max_workers = 2;
const completed_capacity = max_workers * 2;
const pool_capacity = 2;
const max_pooled_buffer = 4 * 1024 * 1024;

pub const Settings = struct {
    generation: u64,
    document: u64,
    transport: Transport,
    medium: Graphics.Medium = .direct,
    file_fallback: bool = false,
    snapshot: *Snapshot,
    zoom: f32,
    dual_page: bool,
    rotation: u16,
    general: Config.General,
};

pub const Image = struct {
    data: std.ArrayList(u8) = .empty,
    file: ?[]u8 = null,
    shm: ?[:0]u8 = null,
    payload_len: usize = 0,
    fell_back: bool = false,
    format: u8,
    width: usize,
    height: usize,
    compressed: bool,

    pub fn deinit(self: *Image, allocator: std.mem.Allocator) void {
        self.data.deinit(allocator);
        if (self.file) |path| {
            Graphics.disposeFile(allocator, path);
            self.file = null;
        }
        if (self.shm) |name| {
            Graphics.disposeShm(allocator, name);
            self.shm = null;
        }
    }

    pub fn transmitFile(self: Image, batch: *Graphics.TmuxBatch, id: u32, cols: usize, rows: usize) !void {
        const encoder = fastb64z.standard.Encoder;
        var encoded: [std.fs.max_path_bytes * 2]u8 = undefined;
        const path = encoder.encode(&encoded, self.file.?);
        const w = try batch.beginCommand();
        try w.print("a=T,t=f,U=1,i={d},c={d},r={d},f={d},s={d},v={d},q=2{s};{s}", .{
            id, cols, rows, self.format, self.width, self.height, if (self.compressed) ",o=z" else "", path,
        });
        try batch.endCommand();
    }

    // Keep multipart uploads contiguous.
    pub fn transmit(self: Image, w: *std.Io.Writer, id: u32) !void {
        const encoder = fastb64z.standard.Encoder;
        if (self.shm) |name| {
            var encoded: [64]u8 = undefined;
            const payload = encoder.encode(&encoded, name);
            try w.print("\x1b_Ga=t,t=s,f={d},s={d},v={d},S={d},i={d},q=2{s};{s}\x1b\\", .{
                self.format, self.width, self.height, self.payload_len, id, if (self.compressed) ",o=z" else "", payload,
            });
            return;
        }
        if (self.file) |path| {
            var encoded: [std.fs.max_path_bytes * 2]u8 = undefined;
            const payload = encoder.encode(&encoded, path);
            try w.print("\x1b_Ga=t,t=t,f={d},s={d},v={d},i={d},q=2{s};{s}\x1b\\", .{
                self.format, self.width, self.height, id, if (self.compressed) ",o=z" else "", payload,
            });
            return;
        }
        const bytes = self.data.items;
        var start: usize = 0;
        while (true) {
            const end = @min(start + 4096, bytes.len);
            const more: u8 = if (end < bytes.len) 1 else 0;
            if (start == 0) {
                try w.print("\x1b_Ga=t,f={d},s={d},v={d},i={d},q=2,m={d}{s};", .{
                    self.format, self.width, self.height, id, more, if (self.compressed) ",o=z" else "",
                });
            } else {
                try w.print("\x1b_Gm={d};", .{more});
            }
            try w.writeAll(bytes[start..end]);
            try w.writeAll("\x1b\\");
            if (more == 0) break;
            start = end;
        }
    }
};

pub const Encoder = struct {
    allocator: std.mem.Allocator,
    compressed: std.ArrayList(u8) = .empty,
    packed_rows: std.ArrayList(u8) = .empty,

    pub fn deinit(self: *Encoder) void {
        self.compressed.deinit(self.allocator);
        self.packed_rows.deinit(self.allocator);
    }

    fn pixmap(self: *Encoder, ctx: [*c]c.fz_context, pix: [*c]c.fz_pixmap, transport: Transport, medium: Graphics.Medium, file_fallback: bool, recycled: *std.ArrayList(u8)) !Image {
        const width: usize = @intCast(c.fz_pixmap_width(ctx, pix));
        const height: usize = @intCast(c.fz_pixmap_height(ctx, pix));
        const stride: usize = @intCast(c.fz_pixmap_stride(ctx, pix));
        const samples = c.fz_pixmap_samples(ctx, pix);
        const row_len = width * 3;
        const raw_len = row_len * height;
        if (stride == row_len) return self.encodePixels(24, width, height, samples[0..raw_len], transport, medium, file_fallback, recycled);

        try self.packed_rows.resize(self.allocator, raw_len);
        for (0..height) |y| {
            @memcpy(self.packed_rows.items[y * row_len ..][0..row_len], samples[y * stride ..][0..row_len]);
        }
        return self.encodePixels(24, width, height, self.packed_rows.items, transport, medium, file_fallback, recycled);
    }

    // Deflate flat text strips. Sampling avoids spending CPU on noisy scans.
    fn compress(self: *Encoder, pixels_data: []const u8, channels: usize) ?[]const u8 {
        if (pixels_data.len < 32 * 1024) return null;
        const sample_count = 128;
        const step = (pixels_data.len / channels - 2) / sample_count * channels;
        var flat: usize = 0;
        for (0..sample_count) |i| {
            const start = i * step;
            const next = start + channels;
            if (std.mem.eql(u8, pixels_data[start..next], pixels_data[next..][0..channels])) flat += 1;
        }
        if (flat < sample_count * 7 / 8) return null;

        self.compressed.resize(self.allocator, pixels_data.len / 2) catch return null;
        return FastZlib.compress(self.compressed.items, pixels_data, channels);
    }

    pub fn pixels(self: *Encoder, format: u8, width: usize, height: usize, data: []const u8) !Image {
        var empty: std.ArrayList(u8) = .empty;
        errdefer empty.deinit(self.allocator);
        return self.encodePixels(format, width, height, data, .direct, .direct, false, &empty);
    }

    fn encodePixels(self: *Encoder, format: u8, width: usize, height: usize, data: []const u8, transport: Transport, medium: Graphics.Medium, file_fallback: bool, recycled: *std.ArrayList(u8)) !Image {
        if (transport == .tmux) {
            const compressed = self.compress(data, format / 8);
            const payload = compressed orelse data;
            return .{
                .file = try Graphics.writeTileFile(self.allocator, payload),
                .format = format,
                .width = width,
                .height = height,
                .compressed = compressed != null,
            };
        }
        var fell_back = false;
        if (medium == .shm) {
            // Raw RGB saves compression work at both ends.
            if (Graphics.writeTileShm(self.allocator, data)) |name| {
                return .{
                    .shm = name,
                    .payload_len = data.len,
                    .format = format,
                    .width = width,
                    .height = height,
                    .compressed = false,
                };
            } else |_| {
                fell_back = true;
            }
        }
        const compressed = self.compress(data, format / 8);
        const payload = compressed orelse data;
        if (medium == .file or (fell_back and file_fallback)) {
            if (Graphics.writeTileFile(self.allocator, payload)) |path| {
                return .{
                    .file = path,
                    .fell_back = fell_back,
                    .format = format,
                    .width = width,
                    .height = height,
                    .compressed = compressed != null,
                };
            } else |_| {
                fell_back = true;
            }
        }
        const encoder = fastb64z.standard.Encoder;
        try recycled.resize(self.allocator, encoder.calcSize(payload.len));
        _ = encoder.encode(recycled.items, payload);
        const out = recycled.*;
        recycled.* = .empty;
        return .{ .data = out, .fell_back = fell_back, .format = format, .width = width, .height = height, .compressed = compressed != null };
    }
};

const Pending = struct { request: Request, marks: []Mark };

const Job = struct {
    request: Request,
    generation: u64,
};
pub const Result = struct {
    job: Job,
    image: ?Image,
};

allocator: std.mem.Allocator,
path: []const u8,
config: Config,
notify: *const fn (*anyopaque) void,
notify_context: *anyopaque,
mutex: std.Thread.Mutex = .{},
wake: std.Thread.Condition = .{},
settings: ?Settings = null,
pending: [capacity]Pending = undefined,
count: usize = 0,
active: [max_workers]?Job = @splat(null),
active_count: usize = 0,
completed: [completed_capacity]Result = undefined,
completed_head: usize = 0,
completed_len: usize = 0,
doc_unopened: usize = 0,
free_buffers: [pool_capacity]std.ArrayList(u8) = undefined,
free_count: usize = 0,
stopping: bool = false,
threads: [max_workers]std.Thread = undefined,
worker_count: usize = 0,

pub fn launch(self: *Self) !void {
    const cpus = std.Thread.getCpuCount() catch 1;
    const target: usize = @min(max_workers, @max(1, cpus));
    const store_size = @max(16 * 1024 * 1024, (64 * 1024 * 1024) / target);
    errdefer self.stop();
    for (0..target) |i| {
        self.threads[i] = try std.Thread.spawn(.{}, run, .{ self, i, store_size });
        self.worker_count += 1;
    }
}

pub fn stop(self: *Self) void {
    self.mutex.lock();
    self.stopping = true;
    self.wake.broadcast();
    self.mutex.unlock();
    for (0..self.worker_count) |i| self.threads[i].join();
    self.worker_count = 0;
    self.clearPending();
    self.clearCompleted(false);
    for (0..self.free_count) |i| self.free_buffers[i].deinit(self.allocator);
    self.free_count = 0;
    if (self.settings) |settings| {
        settings.snapshot.release();
        self.settings = null;
    }
}

pub fn replace(self: *Self, settings: Settings, requests: []const Request, marks: []const Mark) !void {
    self.mutex.lock();
    defer self.mutex.unlock();
    if (self.settings == null or self.settings.?.snapshot != settings.snapshot) {
        settings.snapshot.retain();
        if (self.settings) |previous| {
            previous.snapshot.unlink();
            previous.snapshot.release();
        }
        self.doc_unopened = self.worker_count;
    }
    if (self.settings == null or self.settings.?.generation != settings.generation) {
        self.clearCompleted(true);
    }
    self.settings = settings;
    self.clearPending();
    for (requests) |request| {
        const job: Job = .{ .request = request, .generation = settings.generation };
        if (self.isInFlight(job)) continue;
        self.pending[self.count] = .{
            .request = request,
            .marks = if (request.mark_count != 0) try self.allocator.dupe(Mark, marks[request.mark_start..][0..request.mark_count]) else &.{},
        };
        self.count += 1;
    }
    self.wake.broadcast();
}

fn isInFlight(self: *const Self, job: Job) bool {
    for (self.active[0..self.worker_count]) |slot| {
        if (matches(slot, job)) return true;
    }
    for (0..self.completed_len) |offset| {
        const idx = (self.completed_head + offset) % completed_capacity;
        if (matches(self.completed[idx].job, job)) return true;
    }
    return false;
}

fn matches(other: ?Job, job: Job) bool {
    const candidate = other orelse return false;
    return candidate.generation == job.generation and std.meta.eql(candidate.request.key, job.request.key);
}

pub fn hasCompleted(self: *Self) bool {
    self.mutex.lock();
    defer self.mutex.unlock();
    return self.completed_len > 0;
}

pub fn take(self: *Self) ?Result {
    self.mutex.lock();
    defer self.mutex.unlock();
    if (self.completed_len == 0) return null;
    const was_full = self.completed_len + self.active_count >= completed_capacity;
    const result = self.completed[self.completed_head];
    self.completed_head = (self.completed_head + 1) % completed_capacity;
    self.completed_len -= 1;
    if (was_full and self.count > 0) self.wake.broadcast();
    return result;
}

pub fn recycle(self: *Self, image: *Image) void {
    if (image.file) |path| {
        Graphics.disposeFile(self.allocator, path);
        image.file = null;
    }
    if (image.shm) |name| {
        Graphics.disposeShm(self.allocator, name);
        image.shm = null;
    }
    if (image.data.capacity == 0) return;
    self.mutex.lock();
    self.recycleBufferLocked(&image.data);
    self.mutex.unlock();
}

fn acquireBufferLocked(self: *Self) std.ArrayList(u8) {
    if (self.free_count == 0) return .empty;
    self.free_count -= 1;
    return self.free_buffers[self.free_count];
}

fn recycleBufferLocked(self: *Self, buf: *std.ArrayList(u8)) void {
    if (buf.capacity > 0 and buf.capacity <= max_pooled_buffer and self.free_count < pool_capacity) {
        buf.clearRetainingCapacity();
        self.free_buffers[self.free_count] = buf.*;
        self.free_count += 1;
        buf.* = .empty;
    } else {
        buf.deinit(self.allocator);
    }
}

fn releaseImageLocked(self: *Self, image: *Image, reuse_buffer: bool) void {
    if (image.file) |path| {
        Graphics.disposeFile(self.allocator, path);
        image.file = null;
    }
    if (image.shm) |name| {
        Graphics.disposeShm(self.allocator, name);
        image.shm = null;
    }
    if (reuse_buffer) {
        self.recycleBufferLocked(&image.data);
    } else {
        image.data.deinit(self.allocator);
    }
}

fn clearPending(self: *Self) void {
    for (self.pending[0..self.count]) |entry| self.allocator.free(entry.marks);
    self.count = 0;
}

fn clearCompleted(self: *Self, reuse_buffers: bool) void {
    for (0..self.completed_len) |offset| {
        const idx = (self.completed_head + offset) % completed_capacity;
        if (self.completed[idx].image) |*image| self.releaseImageLocked(image, reuse_buffers);
    }
    self.completed_head = 0;
    self.completed_len = 0;
}

fn run(self: *Self, worker_id: usize, store_size: usize) void {
    var config = self.config;
    var pdf: ?PdfHandler = null;
    defer if (pdf) |*handler| handler.deinit();
    var document: ?u64 = null;
    var encoder: Encoder = .{ .allocator = self.allocator };
    defer encoder.deinit();

    while (true) {
        self.mutex.lock();
        while (!self.stopping) {
            const need_doc = self.settings != null and (document == null or document.? != self.settings.?.document);
            const can_job = !need_doc and self.count > 0 and self.completed_len + self.active_count < completed_capacity;
            if (need_doc or can_job) break;
            self.wake.wait(&self.mutex);
        }
        if (self.stopping) {
            self.mutex.unlock();
            return;
        }
        const settings = self.settings.?;
        const need_doc = document == null or document.? != settings.document;
        if (need_doc) {
            settings.snapshot.retain();
            self.mutex.unlock();

            config.general = settings.general;
            if (pdf) |*handler| handler.deinit();
            pdf = PdfHandler.initWithStore(self.allocator, self.path, &config, store_size, settings.snapshot) catch null;

            self.mutex.lock();
            if (self.settings != null and self.settings.?.document == settings.document) {
                if (self.doc_unopened > 0) self.doc_unopened -= 1;
                if (self.doc_unopened == 0) settings.snapshot.unlink();
            } else {
                settings.snapshot.unlink();
            }
            self.mutex.unlock();

            settings.snapshot.release();
            document = settings.document;
            continue;
        }

        const pending = self.pending[0];
        const job: Job = .{ .request = pending.request, .generation = settings.generation };
        self.count -= 1;
        std.mem.copyForwards(Pending, self.pending[0..self.count], self.pending[1 .. self.count + 1]);
        self.active[worker_id] = job;
        self.active_count += 1;
        var recycled = if (settings.transport == .direct and settings.medium == .direct) self.acquireBufferLocked() else std.ArrayList(u8).empty;
        self.mutex.unlock();

        config.general = settings.general;
        var image = if (pdf) |*handler| render(handler, &encoder, job.request, settings, pending.marks, &recycled) else null;
        self.allocator.free(pending.marks);

        self.mutex.lock();
        if (recycled.capacity > 0) self.recycleBufferLocked(&recycled);
        self.active[worker_id] = null;
        self.active_count -= 1;
        var notify = false;
        if (self.settings == null or self.settings.?.generation != job.generation) {
            if (image) |*stale| self.releaseImageLocked(stale, true);
        } else {
            const tail = (self.completed_head + self.completed_len) % completed_capacity;
            self.completed[tail] = .{ .job = job, .image = image };
            self.completed_len += 1;
            notify = self.completed_len == 1;
        }
        self.mutex.unlock();
        if (notify) self.notify(self.notify_context);
    }
}

fn render(pdf: *PdfHandler, encoder: *Encoder, request: Request, settings: Settings, marks: []const Mark, recycled: *std.ArrayList(u8)) ?Image {
    pdf.dual_page = settings.dual_page;
    pdf.rotation = settings.rotation;
    const pix = pdf.renderTile(request.key.unit, settings.zoom, request.area) orelse return null;
    defer c.fz_drop_pixmap(pdf.ctx, pix);
    if (marks.len != 0) {
        const samples = c.fz_pixmap_samples(pdf.ctx, pix);
        const stride: usize = @intCast(c.fz_pixmap_stride(pdf.ctx, pix));
        for (marks) |mark| {
            const alpha: u16 = mark.color[3];
            const rect = mark.rect;
            for (@as(usize, @intCast(rect.y0))..@as(usize, @intCast(rect.y1))) |y| {
                for (@as(usize, @intCast(rect.x0))..@as(usize, @intCast(rect.x1))) |x| {
                    const pixel = samples[y * stride + x * 3 ..][0..3];
                    for (pixel, mark.color[0..3]) |*channel, color|
                        channel.* = @intCast((@as(u16, channel.*) * (255 - alpha) + @as(u16, color) * alpha) / 255);
                }
            }
        }
    }
    return encoder.pixmap(pdf.ctx, pix, settings.transport, settings.medium, settings.file_fallback, recycled) catch null;
}
