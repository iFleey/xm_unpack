const std = @import("std");

const BASE64_LUT = initBase64Lut();

pub fn Base64FilterDecoder(comptime filtered_chunk_bytes: usize, comptime decoded_chunk_bytes: usize) type {
    comptime {
        if (filtered_chunk_bytes == 0 or decoded_chunk_bytes == 0) {
            @compileError("Base64FilterDecoder buffer sizes must be > 0");
        }
    }

    return struct {
        b64_buf: [filtered_chunk_bytes]u8 = undefined,
        out_buf: [decoded_chunk_bytes]u8 = undefined,
        len: usize = 0,

        pub fn pushFiltered(self: *@This(), raw: []const u8, sink: anytype) !void {
            for (raw) |ch| {
                if (!isBase64Byte(ch)) continue;

                self.b64_buf[self.len] = ch;
                self.len += 1;

                if (self.len == self.b64_buf.len) {
                    try self.flushDecodeable(sink);
                }
            }
        }

        pub fn pushExact(self: *@This(), b64: []const u8, sink: anytype) !void {
            for (b64) |ch| {
                self.b64_buf[self.len] = ch;
                self.len += 1;
                if (self.len == self.b64_buf.len) {
                    try self.flushDecodeable(sink);
                }
            }
        }

        pub fn finish(self: *@This(), sink: anytype) !void {
            if (self.len == 0) return;
            if ((self.len % 4) != 0) return error.InvalidPadding;
            try self.decodeAndSend(self.b64_buf[0..self.len], sink);
            self.len = 0;
        }

        fn flushDecodeable(self: *@This(), sink: anytype) !void {
            const decode_len = self.len - (self.len % 4);
            if (decode_len == 0) return;

            try self.decodeAndSend(self.b64_buf[0..decode_len], sink);

            const remain = self.len - decode_len;
            if (remain > 0) {
                std.mem.copyForwards(u8, self.b64_buf[0..remain], self.b64_buf[decode_len..self.len]);
            }
            self.len = remain;
        }

        fn decodeAndSend(self: *@This(), b64: []const u8, sink: anytype) !void {
            const decoded_len = try decodedLenForAlignedBase64(b64);
            if (decoded_len > self.out_buf.len) return error.InvalidDecodedLength;
            try std.base64.standard.Decoder.decode(self.out_buf[0..decoded_len], b64);
            try sink.consume(self.out_buf[0..decoded_len]);
        }
    };
}

pub fn isBase64Byte(ch: u8) bool {
    return BASE64_LUT[ch];
}

pub fn appendBase64Filtered(list: *std.array_list.Managed(u8), input: []const u8) !void {
    if (input.len == 0) return;

    try list.ensureUnusedCapacity(input.len);
    for (input) |ch| {
        if (!isBase64Byte(ch)) continue;
        list.appendAssumeCapacity(ch);
    }
}

pub fn extractBase64LikeTextAlloc(allocator: std.mem.Allocator, input: []const u8) ![]u8 {
    return extractBase64LikeTextAllocLimit(allocator, input, input.len);
}

pub fn extractBase64LikeTextAllocLimit(
    allocator: std.mem.Allocator,
    input: []const u8,
    limit: usize,
) ![]u8 {
    const cap = @min(input.len, limit);
    var out = try allocator.alloc(u8, cap);
    errdefer allocator.free(out);

    var len: usize = 0;
    for (input) |ch| {
        if (!isBase64Byte(ch)) continue;
        if (len == cap) break;
        out[len] = ch;
        len += 1;
    }

    if (len == 0) return error.EmptyBase64Payload;
    if (len == out.len) return out;
    return try allocator.realloc(out, len);
}

pub fn decodeBase64Alloc(allocator: std.mem.Allocator, text: []const u8) ![]u8 {
    const out_len = try decodedLenForAlignedBase64(text);
    const out = try allocator.alloc(u8, out_len);
    errdefer allocator.free(out);

    try std.base64.standard.Decoder.decode(out, text);
    return out;
}

pub fn decodeBase64PartsToWriter(
    writer: anytype,
    prefix: []const u8,
    stage2_tail_b64: []const u8,
    comptime decoded_chunk_bytes: usize,
) !void {
    if (prefix.len == 0) {
        try decodeBase64AlignedToWriter(writer, stage2_tail_b64, decoded_chunk_bytes);
        return;
    }
    if (stage2_tail_b64.len == 0) {
        try decodeBase64AlignedToWriter(writer, prefix, decoded_chunk_bytes);
        return;
    }

    const prefix_aligned_len = prefix.len - (prefix.len % 4);
    if (prefix_aligned_len > 0) {
        try decodeBase64AlignedToWriter(writer, prefix[0..prefix_aligned_len], decoded_chunk_bytes);
    }

    var stage2_offset: usize = 0;
    const prefix_remainder = prefix[prefix_aligned_len..];
    if (prefix_remainder.len > 0) {
        const need = 4 - prefix_remainder.len;
        if (stage2_tail_b64.len < need) return error.InvalidPadding;

        var quartet: [4]u8 = undefined;
        @memcpy(quartet[0..prefix_remainder.len], prefix_remainder);
        @memcpy(quartet[prefix_remainder.len..], stage2_tail_b64[0..need]);

        var block: [3]u8 = undefined;
        const block_decoded_len = try decodedLenForAlignedBase64(&quartet);
        try std.base64.standard.Decoder.decode(block[0..block_decoded_len], &quartet);
        try writer.writeAll(block[0..block_decoded_len]);
        stage2_offset = need;
    }

    const stage2_rest = stage2_tail_b64[stage2_offset..];
    if (stage2_rest.len > 0) {
        try decodeBase64AlignedToWriter(writer, stage2_rest, decoded_chunk_bytes);
    }
}

pub fn decodeBase64WithTailPartsAlloc(
    allocator: std.mem.Allocator,
    prefix: []const u8,
    stage2_tail_b64: []const u8,
    tail: []const u8,
) ![]u8 {
    if (prefix.len == 0) {
        return decodeBase64WithTailAlloc(allocator, stage2_tail_b64, tail);
    }
    if (stage2_tail_b64.len == 0) {
        return decodeBase64WithTailAlloc(allocator, prefix, tail);
    }

    const decoded_len = try calcJoinedBase64DecodedLen(prefix, stage2_tail_b64);
    const out = try allocator.alloc(u8, decoded_len + tail.len);
    errdefer allocator.free(out);

    var written: usize = 0;
    const prefix_aligned_len = prefix.len - (prefix.len % 4);

    if (prefix_aligned_len > 0) {
        const chunk = prefix[0..prefix_aligned_len];
        const chunk_decoded_len = try decodedLenForAlignedBase64(chunk);
        try std.base64.standard.Decoder.decode(out[written..][0..chunk_decoded_len], chunk);
        written += chunk_decoded_len;
    }

    var stage2_offset: usize = 0;
    const prefix_remainder = prefix[prefix_aligned_len..];
    if (prefix_remainder.len > 0) {
        const need = 4 - prefix_remainder.len;
        if (stage2_tail_b64.len < need) return error.InvalidPadding;

        var quartet: [4]u8 = undefined;
        @memcpy(quartet[0..prefix_remainder.len], prefix_remainder);
        @memcpy(quartet[prefix_remainder.len..], stage2_tail_b64[0..need]);

        const block_decoded_len = try decodedLenForAlignedBase64(&quartet);
        try std.base64.standard.Decoder.decode(out[written..][0..block_decoded_len], &quartet);
        written += block_decoded_len;
        stage2_offset = need;
    }

    const stage2_rest = stage2_tail_b64[stage2_offset..];
    if (stage2_rest.len > 0) {
        const stage2_decoded_len = try decodedLenForAlignedBase64(stage2_rest);
        try std.base64.standard.Decoder.decode(out[written..][0..stage2_decoded_len], stage2_rest);
        written += stage2_decoded_len;
    }

    std.debug.assert(written == decoded_len);
    @memcpy(out[decoded_len..], tail);
    return out;
}

pub fn decodeHeaderSampleAlloc(
    allocator: std.mem.Allocator,
    prefix: []const u8,
    stage2_tail_b64: []const u8,
    tail: []const u8,
    sample_len: usize,
) ![]u8 {
    if (sample_len == 0) return allocator.alloc(u8, 0);

    const total_b64_len = prefix.len + stage2_tail_b64.len;
    if (total_b64_len == 0) {
        const out_len = @min(sample_len, tail.len);
        const out = try allocator.alloc(u8, out_len);
        @memcpy(out, tail[0..out_len]);
        return out;
    }

    const needed_b64 = @min(total_b64_len, requiredBase64CharsForOutput(sample_len));
    const decode_b64_len = needed_b64 - (needed_b64 % 4);

    const b64_slice = if (decode_b64_len == 0) &.{} else blk: {
        const joined = try allocator.alloc(u8, decode_b64_len);
        errdefer allocator.free(joined);
        copyJoinedPrefix(joined, prefix, stage2_tail_b64);
        break :blk joined;
    };
    defer if (decode_b64_len > 0) allocator.free(b64_slice);

    const decoded_len = if (decode_b64_len == 0) 0 else try decodedLenForAlignedBase64(b64_slice);
    const out_len = @min(sample_len, decoded_len + tail.len);
    const out = try allocator.alloc(u8, out_len);

    var written: usize = 0;
    if (decoded_len > 0) {
        const decoded = try allocator.alloc(u8, decoded_len);
        defer allocator.free(decoded);
        try std.base64.standard.Decoder.decode(decoded, b64_slice);

        const take = @min(out_len, decoded_len);
        @memcpy(out[0..take], decoded[0..take]);
        written = take;
    }

    if (written < out_len) {
        @memcpy(out[written..], tail[0 .. out_len - written]);
    }
    return out;
}

pub fn requiredBase64CharsForOutput(output_len: usize) usize {
    if (output_len == 0) return 0;
    return ((output_len + 2) / 3) * 4;
}

pub fn decodedLenForAlignedBase64(b64: []const u8) !usize {
    if ((b64.len % 4) != 0) return error.InvalidPadding;
    if (b64.len == 0) return 0;

    var pad: usize = 0;
    if (b64[b64.len - 1] == '=') pad += 1;
    if (b64.len >= 2 and b64[b64.len - 2] == '=') pad += 1;
    return (b64.len / 4) * 3 - pad;
}

fn decodeBase64WithTailAlloc(
    allocator: std.mem.Allocator,
    b64: []const u8,
    tail: []const u8,
) ![]u8 {
    const decoded_len = try decodedLenForAlignedBase64(b64);
    const out = try allocator.alloc(u8, decoded_len + tail.len);
    errdefer allocator.free(out);

    try std.base64.standard.Decoder.decode(out[0..decoded_len], b64);
    @memcpy(out[decoded_len..], tail);
    return out;
}

fn decodeBase64AlignedToWriter(
    writer: anytype,
    b64: []const u8,
    comptime decoded_chunk_bytes: usize,
) !void {
    if (b64.len == 0) return;
    if ((b64.len % 4) != 0) return error.InvalidPadding;

    comptime {
        if (decoded_chunk_bytes < 3) @compileError("decoded_chunk_bytes must be >= 3");
    }

    const base64_chunk_bytes = (decoded_chunk_bytes / 3) * 4;
    var out_buf: [decoded_chunk_bytes]u8 = undefined;

    var index: usize = 0;
    while (index < b64.len) {
        var chunk_len = @min(base64_chunk_bytes, b64.len - index);
        chunk_len -= chunk_len % 4;
        if (chunk_len == 0) chunk_len = b64.len - index;

        const chunk = b64[index..][0..chunk_len];
        const decoded_len = try decodedLenForAlignedBase64(chunk);
        if (decoded_len > out_buf.len) return error.InvalidDecodedLength;

        try std.base64.standard.Decoder.decode(out_buf[0..decoded_len], chunk);
        try writer.writeAll(out_buf[0..decoded_len]);
        index += chunk_len;
    }
}

fn calcJoinedBase64DecodedLen(a: []const u8, b: []const u8) !usize {
    const total_len = try std.math.add(usize, a.len, b.len);
    if ((total_len % 4) != 0) return error.InvalidPadding;
    if (total_len == 0) return 0;

    var pad: usize = 0;
    if (joinedByteAt(a, b, total_len - 1) == '=') pad += 1;
    if (total_len >= 2 and joinedByteAt(a, b, total_len - 2) == '=') pad += 1;
    return (total_len / 4) * 3 - pad;
}

fn joinedByteAt(a: []const u8, b: []const u8, idx: usize) u8 {
    if (idx < a.len) return a[idx];
    return b[idx - a.len];
}

fn copyJoinedPrefix(dest: []u8, a: []const u8, b: []const u8) void {
    const left_len = @min(dest.len, a.len);
    if (left_len > 0) @memcpy(dest[0..left_len], a[0..left_len]);
    if (dest.len > left_len) {
        @memcpy(dest[left_len..], b[0 .. dest.len - left_len]);
    }
}

fn initBase64Lut() [256]bool {
    var lut = [_]bool{false} ** 256;
    for ('A'..('Z' + 1)) |ch| lut[ch] = true;
    for ('a'..('z' + 1)) |ch| lut[ch] = true;
    for ('0'..('9' + 1)) |ch| lut[ch] = true;
    lut['+'] = true;
    lut['/'] = true;
    lut['='] = true;
    return lut;
}

test "decode base64 with tail using split parts" {
    const out = try decodeBase64WithTailPartsAlloc(std.testing.allocator, "QUJD", "REVG", "xy");
    defer std.testing.allocator.free(out);
    try std.testing.expectEqualStrings("ABCDEFxy", out);
}

test "decode base64 with tail using split parts with non-aligned prefix" {
    const out = try decodeBase64WithTailPartsAlloc(std.testing.allocator, "Q", "UJDREVG", "xy");
    defer std.testing.allocator.free(out);
    try std.testing.expectEqualStrings("ABCDEFxy", out);
}

test "decode header sample" {
    const out = try decodeHeaderSampleAlloc(std.testing.allocator, "QUJD", "REVG", "xyz", 5);
    defer std.testing.allocator.free(out);
    try std.testing.expectEqualStrings("ABCDE", out);
}

test "decode base64 parts to writer" {
    var list = std.array_list.Managed(u8).init(std.testing.allocator);
    defer list.deinit();
    var writer = list.writer();
    try decodeBase64PartsToWriter(&writer, "Q", "UJDREVG", 64 * 1024);
    try std.testing.expectEqualStrings("ABCDEF", list.items);
}
