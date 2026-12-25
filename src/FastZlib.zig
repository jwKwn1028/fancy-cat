//! Fast RFC 1950 zlib compression for flat RGB/RGBA strips.
//! Uses a SIMD pixel-stride RLE fixed-Huffman deflate pass first, falling back
//! to the system's libz.
const std = @import("std");
const zlib = @cImport(@cInclude("zlib.h"));

const adler_base: u64 = 65521;

const Code = struct { bits: u32, len: u5 };

fn bitReverse(comptime width: u5, value: u16) u16 {
    var v = value;
    var out: u16 = 0;
    for (0..width) |_| {
        out = (out << 1) | (v & 1);
        v >>= 1;
    }
    return out;
}

const lit_codes: [256]Code = blk: {
    @setEvalBranchQuota(10_000);
    var table: [256]Code = undefined;
    for (0..144) |i| {
        table[i] = .{ .bits = bitReverse(8, @intCast(0x30 + i)), .len = 8 };
    }
    for (144..256) |i| {
        table[i] = .{ .bits = bitReverse(9, @intCast(0x190 + (i - 144))), .len = 9 };
    }
    break :blk table;
};

const LenEntry = struct { bits: u32, len: u5 };

// Precomputed RFC 1951 fixed-Huffman length code + extra bits for lengths 3..258.
const len_codes: [259]LenEntry = blk: {
    @setEvalBranchQuota(20_000);
    const base_len = [29]u16{
        3,  4,  5,  6,  7,  8,  9,  10, 11,  13,  15,  17,  19,  23,  27,
        31, 35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258,
    };
    const extra_bits = [29]u5{
        0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2,
        2, 3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0,
    };
    var table: [259]LenEntry = @splat(.{ .bits = 0, .len = 0 });
    for (0..29) |idx| {
        const sym: u16 = 257 + @as(u16, @intCast(idx));
        const huff_len: u5 = if (sym <= 279) 7 else 8;
        const huff_code: u32 = if (sym <= 279)
            bitReverse(7, sym - 256)
        else
            bitReverse(8, 0xC0 + (sym - 280));
        const eb = extra_bits[idx];
        const count: usize = if (idx == 28) 1 else if (idx == 27) 31 else (@as(usize, 1) << eb);
        for (0..count) |extra| {
            const length = base_len[idx] + extra;
            table[length] = .{
                .bits = huff_code | (@as(u32, @intCast(extra)) << huff_len),
                .len = huff_len + eb,
            };
        }
    }
    break :blk table;
};

fn distBits(channels: usize) u32 {
    return switch (channels) {
        1 => bitReverse(5, 0),
        2 => bitReverse(5, 1),
        3 => bitReverse(5, 2),
        4 => bitReverse(5, 3),
        else => unreachable,
    };
}

const BitWriter = struct {
    out: []u8,
    pos: usize = 0,
    bits: u64 = 0,
    nbits: u6 = 0,

    inline fn put(self: *BitWriter, code: u32, len: u5) bool {
        self.bits |= @as(u64, code) << self.nbits;
        self.nbits += len;
        if (self.nbits >= 32) {
            if (self.pos + 8 > self.out.len) return false;
            std.mem.writeInt(u32, self.out[self.pos..][0..4], @truncate(self.bits), .little);
            self.pos += 4;
            self.bits >>= 32;
            self.nbits -= 32;
        }
        return true;
    }

    fn finish(self: *BitWriter, adler: u32) ?[]u8 {
        // End-of-block symbol 256 is seven 0-bits in fixed Huffman.
        if (!self.put(0, 7)) return null;
        while (self.nbits > 0) {
            if (self.pos + 4 >= self.out.len) return null;
            self.out[self.pos] = @truncate(self.bits);
            self.pos += 1;
            self.bits >>= 8;
            self.nbits -|= 8;
        }
        if (self.pos + 4 > self.out.len) return null;
        std.mem.writeInt(u32, self.out[self.pos..][0..4], adler, .big);
        self.pos += 4;
        return self.out[0..self.pos];
    }
};

const Adler32 = struct {
    s1: u64 = 1,
    s2: u64 = 0,
    unreduced: u32 = 0,

    inline fn addByte(self: *Adler32, byte: u8) void {
        self.s1 += byte;
        self.s2 += self.s1;
        self.unreduced += 1;
        if (self.unreduced >= 4096) self.reduce();
    }

    inline fn reduce(self: *Adler32) void {
        self.s1 %= adler_base;
        self.s2 %= adler_base;
        self.unreduced = 0;
    }

    /// Closed-form Adler-32 advance for `len` bytes repeating `period` (`3` or `4` bytes).
    fn addRepeat(self: *Adler32, period: []const u8, len: usize) void {
        self.reduce();
        const k = period.len;
        const ku: u64 = k;
        var p: u64 = 0;
        var w: u64 = 0;
        for (period, 0..) |b, idx| {
            const v: u64 = b;
            p += v;
            w += (@as(u64, k - idx)) * v;
        }
        var full = len / k;
        while (full > 0) {
            const m: u64 = @min(full, 1024);
            // After m full periods of length k:
            //   s2' = s2 + k*m*s1 + m*w + k*(m*(m-1)/2)*p
            //   s1' = s1 + m*p
            self.s2 = (self.s2 + ku * m * self.s1 + m * w + ku * (m * (m - 1) / 2) * p) % adler_base;
            self.s1 = (self.s1 + m * p) % adler_base;
            full -= m;
        }
        const rem = len % k;
        for (0..rem) |idx| {
            self.s1 += period[idx];
            self.s2 += self.s1;
        }
        if (rem != 0) self.reduce();
    }

    fn final(self: *Adler32) u32 {
        self.reduce();
        return @intCast((self.s2 << 16) | self.s1);
    }
};

/// Fast SIMD pixel-stride RLE deflate wrapped in RFC 1950 zlib framing.
/// Returns null if the output does not fit in `out`.
pub fn compressRle(out: []u8, src: []const u8, channels: usize) ?[]u8 {
    if (channels != 3 and channels != 4) return null;
    if (src.len < channels or out.len < 16) return null;

    // RFC 1950 header: CM=8 (deflate), CINFO=7 (32K window), FLEVEL=0, FCHECK=1.
    out[0] = 0x78;
    out[1] = 0x01;
    var bw: BitWriter = .{ .out = out, .pos = 2 };
    // RFC 1951 block header: BFINAL=1, BTYPE=01 (fixed Huffman).
    if (!bw.put(0b011, 3)) return null;

    var adler: Adler32 = .{};
    for (src[0..channels]) |b| {
        const c = lit_codes[b];
        if (!bw.put(c.bits, c.len)) return null;
        adler.addByte(b);
    }

    const dbits = distBits(channels);
    const max_len_entry = len_codes[258];
    const max_token_bits: u32 = max_len_entry.bits | (dbits << max_len_entry.len);
    const max_token_len: u5 = max_len_entry.len + 5;

    var i: usize = channels;
    while (i < src.len) {
        if (i + 3 <= src.len and
            src[i] == src[i - channels] and
            src[i + 1] == src[i + 1 - channels] and
            src[i + 2] == src[i + 2 - channels])
        {
            var run_end = i + 3;
            while (run_end + 32 <= src.len) {
                const cur: @Vector(32, u8) = src[run_end..][0..32].*;
                const prev: @Vector(32, u8) = src[run_end - channels ..][0..32].*;
                const diff = cur != prev;
                if (@reduce(.Or, diff)) {
                    const mask: u32 = @bitCast(diff);
                    run_end += @ctz(mask);
                    break;
                }
                run_end += 32;
            } else {
                while (run_end < src.len and src[run_end] == src[run_end - channels]) : (run_end += 1) {}
            }

            const run_len = run_end - i;
            adler.addRepeat(src[i - channels .. i], run_len);

            var rem = run_len;
            while (rem >= 258) : (rem -= 258) {
                if (!bw.put(max_token_bits, max_token_len)) return null;
            }
            if (rem >= 3) {
                const le = len_codes[rem];
                if (!bw.put(le.bits | (dbits << le.len), le.len + 5)) return null;
            } else if (rem > 0) {
                for (src[run_end - rem .. run_end]) |b| {
                    const c = lit_codes[b];
                    if (!bw.put(c.bits, c.len)) return null;
                }
            }
            i = run_end;
        } else {
            const b = src[i];
            const c = lit_codes[b];
            if (!bw.put(c.bits, c.len)) return null;
            adler.addByte(b);
            i += 1;
        }
    }

    return bw.finish(adler.final());
}

/// Compress `src` into `out` with the RLE pass, or with zlib where that does not
/// fit. Returns null if neither fits.
pub fn compress(out: []u8, src: []const u8, channels: usize) ?[]u8 {
    if (compressRle(out, src, channels)) |slice| return slice;

    var size: c_ulong = @intCast(out.len);
    const result = zlib.compress2(out.ptr, &size, src.ptr, @intCast(src.len), zlib.Z_BEST_SPEED);
    return if (result == zlib.Z_OK) out[0..@intCast(size)] else null;
}

fn verifyRoundtrip(allocator: std.mem.Allocator, src: []const u8, channels: usize) !void {
    const out = try allocator.alloc(u8, @max(src.len * 2 + 64, 128));
    defer allocator.free(out);
    const compressed = compressRle(out, src, channels) orelse return error.CompressionFailed;

    const restored = try allocator.alloc(u8, src.len);
    defer allocator.free(restored);
    var dest_len: c_ulong = @intCast(restored.len);
    const rc = zlib.uncompress(restored.ptr, &dest_len, compressed.ptr, @intCast(compressed.len));
    try std.testing.expectEqual(@as(c_int, zlib.Z_OK), rc);
    try std.testing.expectEqual(src.len, @as(usize, @intCast(dest_len)));
    try std.testing.expectEqualSlices(u8, src, restored);
}

test "FastZlib roundtrips uniform white, RGB, RGBA, and edge lengths" {
    const allocator = std.testing.allocator;
    // White runs across every edge length including 257, 258, 259, 5552, 100000
    for ([_]usize{ 3, 4, 5, 6, 9, 31, 32, 33, 35, 257, 258, 259, 260, 261, 516, 519, 5552, 65536 }) |n| {
        const buf = try allocator.alloc(u8, n);
        defer allocator.free(buf);
        @memset(buf, 0xFF);
        try verifyRoundtrip(allocator, buf, 3);
    }

    // Solid non-gray RGB pattern with embedded noise at every SIMD lane offset 0..31
    const rgb = try allocator.alloc(u8, 4096 * 3);
    defer allocator.free(rgb);
    for (0..4096) |p| {
        rgb[p * 3 + 0] = 0x1e;
        rgb[p * 3 + 1] = 0x2a;
        rgb[p * 3 + 2] = 0x3b;
    }
    for (0..35) |offset| {
        const at = (offset + 10) * 64 + offset;
        if (at + 5 < rgb.len) {
            rgb[at] = @truncate(offset * 7 + 1);
            rgb[at + 1] = @truncate(offset * 13 + 3);
            rgb[at + 2] = @truncate(offset * 29 + 5);
        }
    }
    try verifyRoundtrip(allocator, rgb, 3);

    // RGBA overlay (256x64)
    const rgba = try allocator.alloc(u8, 256 * 64 * 4);
    defer allocator.free(rgba);
    for (0..256 * 64) |p| {
        rgba[p * 4 + 0] = 48;
        rgba[p * 4 + 1] = 130;
        rgba[p * 4 + 2] = 255;
        rgba[p * 4 + 3] = 100;
    }
    try verifyRoundtrip(allocator, rgba, 4);

    // Fallback path: 1-channel input skips RLE and uses libz.
    const out = try allocator.alloc(u8, rgba.len);
    defer allocator.free(out);
    const fb = compress(out, rgba, 1) orelse return error.FallbackFailed;
    const restored = try allocator.alloc(u8, rgba.len);
    defer allocator.free(restored);
    var dest_len: c_ulong = @intCast(restored.len);
    try std.testing.expectEqual(@as(c_int, zlib.Z_OK), zlib.uncompress(restored.ptr, &dest_len, fb.ptr, @intCast(fb.len)));
    try std.testing.expectEqualSlices(u8, rgba, restored);
}
