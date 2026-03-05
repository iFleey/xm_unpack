const std = @import("std");
const builtin = @import("builtin");
const id3 = @import("../../id3.zig");
const base64 = @import("base64.zig");
const crypto = @import("crypto.zig");

const XM_KEY = "ximalayaximalayaximalayaximalaya";
const STAGE2_KEY_TEMPLATE = "123456781234567812345678";
const STREAM_PATH_MIN_CIPHER_BYTES: usize = 384 * 1024 * 1024;

const IS_APPLE_SILICON = builtin.target.os.tag == .macos and builtin.target.cpu.arch == .aarch64;
const STREAM_DECODED_CHUNK_BYTES: usize = if (IS_APPLE_SILICON) 128 * 1024 else 64 * 1024;
const STREAM_STAGE1_CIPHER_CHUNK_BYTES: usize = if (IS_APPLE_SILICON) 1024 * 1024 else 512 * 1024;
const STREAM_FILTERED_B64_CHUNK_BYTES: usize = if (IS_APPLE_SILICON) 256 * 1024 else 128 * 1024;
const STREAM_FILTERED_B64_DECODED_BYTES: usize = (STREAM_FILTERED_B64_CHUNK_BYTES / 4) * 3;
const STREAM_STAGE1_UPDATE_OUT_BYTES: usize = STREAM_STAGE1_CIPHER_CHUNK_BYTES + 32;
const STREAM_STAGE2_UPDATE_OUT_BYTES: usize = STREAM_FILTERED_B64_DECODED_BYTES + 32;

const StreamBase64Decoder = base64.Base64FilterDecoder(
    STREAM_FILTERED_B64_CHUNK_BYTES,
    STREAM_FILTERED_B64_DECODED_BYTES,
);

const ProbeControlError = error{HeaderSampleLimitReached};

pub const DecodedAudio = struct {
    info: id3.XmInfo,
    audio: []u8,

    pub fn deinit(self: *DecodedAudio, allocator: std.mem.Allocator) void {
        self.info.deinit(allocator);
        allocator.free(self.audio);
        self.* = undefined;
    }
};

pub const HeaderProbe = struct {
    info: id3.XmInfo,
    header_sample: []u8,

    pub fn deinit(self: *HeaderProbe, allocator: std.mem.Allocator) void {
        self.info.deinit(allocator);
        allocator.free(self.header_sample);
        self.* = undefined;
    }
};

pub const DecodeArtifacts = struct {
    info: id3.XmInfo,
    prefix: []const u8,
    stage2_tail_b64: []u8,
    tail: []const u8,

    pub fn deinit(self: *DecodeArtifacts, allocator: std.mem.Allocator) void {
        self.info.deinit(allocator);
        allocator.free(self.stage2_tail_b64);
        self.* = undefined;
    }

    pub fn headerSampleAlloc(self: *const DecodeArtifacts, allocator: std.mem.Allocator, sample_len: usize) ![]u8 {
        return base64.decodeHeaderSampleAlloc(
            allocator,
            self.prefix,
            self.stage2_tail_b64,
            self.tail,
            sample_len,
        );
    }

    pub fn decodeToWriter(self: *const DecodeArtifacts, writer: anytype) !void {
        try base64.decodeBase64PartsToWriter(
            writer,
            self.prefix,
            self.stage2_tail_b64,
            STREAM_DECODED_CHUNK_BYTES,
        );
        try writer.writeAll(self.tail);
    }
};

pub const XmDecodePipeline = struct {
    info: id3.XmInfo,
    prefix: []const u8,
    tail: []const u8,
    stage1_cipher: []const u8,

    pub fn deinit(self: *XmDecodePipeline, allocator: std.mem.Allocator) void {
        self.info.deinit(allocator);
        self.* = undefined;
    }

    pub fn run(self: *const XmDecodePipeline, emit: anytype) !void {
        const stage2_key = deriveStage2Key(self.info.track_number);
        const stage2_iv = stage2_key[0..16];
        const stage1_iv = try self.info.iv();

        var stage1_decryptor = try crypto.AesCbcDecryptor.init(XM_KEY, &stage1_iv);
        defer stage1_decryptor.deinit();

        var stage2_decryptor = try crypto.AesCbcDecryptor.init(&stage2_key, stage2_iv);
        defer stage2_decryptor.deinit();

        var stage1_plain_buf: [STREAM_STAGE1_UPDATE_OUT_BYTES]u8 = undefined;
        var stage2_plain_buf: [STREAM_STAGE2_UPDATE_OUT_BYTES]u8 = undefined;

        var final_b64_decoder: StreamBase64Decoder = .{};
        try final_b64_decoder.pushExact(self.prefix, emit);

        const EmitType = @TypeOf(emit);
        const Stage2ToFinalSink = struct {
            decryptor: *crypto.AesCbcDecryptor,
            decrypt_out_buf: []u8,
            final_b64_decoder: *StreamBase64Decoder,
            emit: EmitType,

            pub fn consume(sink: *@This(), stage2_cipher_chunk: []const u8) !void {
                const plain_len = try sink.decryptor.update(stage2_cipher_chunk, sink.decrypt_out_buf);
                if (plain_len == 0) return;
                try sink.final_b64_decoder.pushFiltered(sink.decrypt_out_buf[0..plain_len], sink.emit);
            }
        };

        var stage2_sink = Stage2ToFinalSink{
            .decryptor = &stage2_decryptor,
            .decrypt_out_buf = stage2_plain_buf[0..],
            .final_b64_decoder = &final_b64_decoder,
            .emit = emit,
        };

        var stage1_b64_decoder: StreamBase64Decoder = .{};

        var offset: usize = 0;
        while (offset < self.stage1_cipher.len) {
            const chunk_len = @min(STREAM_STAGE1_CIPHER_CHUNK_BYTES, self.stage1_cipher.len - offset);
            const chunk = self.stage1_cipher[offset..][0..chunk_len];

            const plain_len = try stage1_decryptor.update(chunk, stage1_plain_buf[0..]);
            if (plain_len > 0) {
                try stage1_b64_decoder.pushFiltered(stage1_plain_buf[0..plain_len], &stage2_sink);
            }
            offset += chunk_len;
        }

        const stage1_final_len = try stage1_decryptor.finish(stage1_plain_buf[0..]);
        if (stage1_final_len > 0) {
            try stage1_b64_decoder.pushFiltered(stage1_plain_buf[0..stage1_final_len], &stage2_sink);
        }
        try stage1_b64_decoder.finish(&stage2_sink);

        const stage2_final_len = try stage2_decryptor.finish(stage2_plain_buf[0..]);
        if (stage2_final_len > 0) {
            try final_b64_decoder.pushFiltered(stage2_plain_buf[0..stage2_final_len], emit);
        }
        try final_b64_decoder.finish(emit);

        if (self.tail.len > 0) {
            try emit.consume(self.tail);
        }
    }
};

pub fn openXmDecodePipeline(allocator: std.mem.Allocator, content: []const u8) !XmDecodePipeline {
    var info = try id3.parseXmInfo(allocator, content);
    errdefer info.deinit(allocator);

    if (info.size == 0) return error.InvalidEncryptedSize;

    const encrypted_end = try std.math.add(usize, info.header_size, info.size);
    if (encrypted_end > content.len) return error.InvalidPayloadBounds;

    return .{
        .info = info,
        .prefix = info.encoding_technology orelse "",
        .tail = content[encrypted_end..],
        .stage1_cipher = content[info.header_size..encrypted_end],
    };
}

pub fn buildDecodeArtifacts(allocator: std.mem.Allocator, content: []const u8) !DecodeArtifacts {
    var info = try id3.parseXmInfo(allocator, content);
    errdefer info.deinit(allocator);

    if (info.size == 0) return error.InvalidEncryptedSize;

    const encrypted_end = try std.math.add(usize, info.header_size, info.size);
    if (encrypted_end > content.len) return error.InvalidPayloadBounds;

    const iv = try info.iv();
    const stage1_cipher = content[info.header_size..encrypted_end];

    const stage2_tail_b64 = if (stage1_cipher.len >= STREAM_PATH_MIN_CIPHER_BYTES) blk: {
        break :blk try buildStage2TailB64Streamed(
            allocator,
            stage1_cipher,
            &iv,
            info.track_number,
        );
    } else blk: {
        const stage1_plain = try crypto.aesCbcDecryptPkcs7Alloc(allocator, stage1_cipher, XM_KEY, &iv);
        defer allocator.free(stage1_plain);

        const stage1_b64 = try base64.extractBase64LikeTextAlloc(allocator, stage1_plain);
        defer allocator.free(stage1_b64);

        break :blk try runStage2Transform(allocator, stage1_b64, info.track_number);
    };
    errdefer allocator.free(stage2_tail_b64);

    return .{
        .info = info,
        .prefix = info.encoding_technology orelse "",
        .stage2_tail_b64 = stage2_tail_b64,
        .tail = content[encrypted_end..],
    };
}

pub fn decodeXmAudioAlloc(allocator: std.mem.Allocator, content: []const u8) !DecodedAudio {
    var artifacts = try buildDecodeArtifacts(allocator, content);
    errdefer artifacts.deinit(allocator);

    const audio = try base64.decodeBase64WithTailPartsAlloc(
        allocator,
        artifacts.prefix,
        artifacts.stage2_tail_b64,
        artifacts.tail,
    );

    allocator.free(artifacts.stage2_tail_b64);
    const info = artifacts.info;
    artifacts.info = .{};

    return .{ .info = info, .audio = audio };
}

pub fn probeXmHeaderSample(
    allocator: std.mem.Allocator,
    content: []const u8,
    sample_len: usize,
) !HeaderProbe {
    var pipeline = try openXmDecodePipeline(allocator, content);
    defer pipeline.deinit(allocator);

    var sample_list = std.array_list.Managed(u8).init(allocator);
    defer sample_list.deinit();

    if (sample_len > 0) {
        try sample_list.ensureTotalCapacity(sample_len);

        const HeaderSampleCollector = struct {
            output: *std.array_list.Managed(u8),
            limit: usize,

            pub fn consume(collector: *@This(), chunk: []const u8) anyerror!void {
                if (chunk.len == 0 or collector.limit == 0) return;
                const current = collector.output.items.len;
                if (current >= collector.limit) return ProbeControlError.HeaderSampleLimitReached;

                const to_copy = @min(collector.limit - current, chunk.len);
                try collector.output.appendSlice(chunk[0..to_copy]);

                if (collector.output.items.len >= collector.limit) {
                    return ProbeControlError.HeaderSampleLimitReached;
                }
            }
        };

        var collector = HeaderSampleCollector{
            .output = &sample_list,
            .limit = sample_len,
        };

        pipeline.run(&collector) catch |err| switch (err) {
            ProbeControlError.HeaderSampleLimitReached => {},
            else => return err,
        };
    }

    const header_sample = try sample_list.toOwnedSlice();

    const info = pipeline.info;
    pipeline.info = .{};

    return .{
        .info = info,
        .header_sample = header_sample,
    };
}

pub fn runStage2Transform(allocator: std.mem.Allocator, stage1_text: []const u8, track_number: u64) ![]u8 {
    const stage2_cipher = try base64.decodeBase64Alloc(allocator, stage1_text);
    defer allocator.free(stage2_cipher);

    const key = deriveStage2Key(track_number);
    const iv = key[0..16];

    const stage2_plain = try crypto.aesCbcDecryptPkcs7Alloc(allocator, stage2_cipher, &key, iv);
    defer allocator.free(stage2_plain);

    return try base64.extractBase64LikeTextAlloc(allocator, stage2_plain);
}

fn buildStage2TailB64Streamed(
    allocator: std.mem.Allocator,
    stage1_cipher: []const u8,
    stage1_iv: []const u8,
    track_number: u64,
) ![]u8 {
    var list = std.array_list.Managed(u8).init(allocator);
    errdefer list.deinit();

    const stage2_key = deriveStage2Key(track_number);
    const stage2_iv = stage2_key[0..16];

    var stage1_decryptor = try crypto.AesCbcDecryptor.init(XM_KEY, stage1_iv);
    defer stage1_decryptor.deinit();

    var stage2_decryptor = try crypto.AesCbcDecryptor.init(&stage2_key, stage2_iv);
    defer stage2_decryptor.deinit();

    var stage1_out: [STREAM_STAGE1_UPDATE_OUT_BYTES]u8 = undefined;
    var stage2_out: [STREAM_STAGE2_UPDATE_OUT_BYTES]u8 = undefined;

    const Stage2Sink = struct {
        decryptor: *crypto.AesCbcDecryptor,
        decrypt_out_buf: []u8,
        stage2_tail_b64: *std.array_list.Managed(u8),

        pub fn consume(self: *@This(), stage2_cipher_chunk: []const u8) !void {
            const plain_len = try self.decryptor.update(stage2_cipher_chunk, self.decrypt_out_buf);
            if (plain_len == 0) return;
            try base64.appendBase64Filtered(self.stage2_tail_b64, self.decrypt_out_buf[0..plain_len]);
        }
    };

    var stage2_sink = Stage2Sink{
        .decryptor = &stage2_decryptor,
        .decrypt_out_buf = stage2_out[0..],
        .stage2_tail_b64 = &list,
    };

    var stage1_b64_decoder: StreamBase64Decoder = .{};

    var offset: usize = 0;
    while (offset < stage1_cipher.len) {
        const chunk_len = @min(STREAM_STAGE1_CIPHER_CHUNK_BYTES, stage1_cipher.len - offset);
        const chunk = stage1_cipher[offset..][0..chunk_len];

        const plain_len = try stage1_decryptor.update(chunk, stage1_out[0..]);
        if (plain_len > 0) {
            try stage1_b64_decoder.pushFiltered(stage1_out[0..plain_len], &stage2_sink);
        }
        offset += chunk_len;
    }

    const stage1_final_len = try stage1_decryptor.finish(stage1_out[0..]);
    if (stage1_final_len > 0) {
        try stage1_b64_decoder.pushFiltered(stage1_out[0..stage1_final_len], &stage2_sink);
    }
    try stage1_b64_decoder.finish(&stage2_sink);

    const stage2_final_len = try stage2_decryptor.finish(stage2_out[0..]);
    if (stage2_final_len > 0) {
        try base64.appendBase64Filtered(&list, stage2_out[0..stage2_final_len]);
    }

    if (list.items.len == 0) return error.EmptyBase64Payload;
    return try list.toOwnedSlice();
}

fn deriveStage2Key(track_number: u64) [24]u8 {
    var key = STAGE2_KEY_TEMPLATE.*;

    var n = track_number;
    var index: usize = key.len;

    if (n == 0) {
        key[index - 1] = '0';
        return key;
    }

    while (n > 0 and index > 0) : (n /= 10) {
        index -= 1;
        key[index] = @as(u8, '0') + @as(u8, @intCast(n % 10));
    }

    return key;
}

test "stage2 key derivation" {
    const key = deriveStage2Key(12345);
    try std.testing.expectEqualStrings("123456781234567812312345", &key);
}

test "stage2 vector from wasm parity probe" {
    const got = try runStage2Transform(std.testing.allocator, "+Ry/cZW262GdvcllBb4b4lIsKcp6GrjjXCtguof5AAM=", 12345);
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings("ABCDEFGHIJKLMNOPQRSTUVWXYZ", got);
}
