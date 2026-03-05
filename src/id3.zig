const std = @import("std");

pub const XmInfo = struct {
    title: ?[]u8 = null,
    artist: ?[]u8 = null,
    album: ?[]u8 = null,
    track_number: u64 = 0,
    size: usize = 0,
    header_size: usize = 0,
    isrc: ?[]u8 = null,
    encoded_by: ?[]u8 = null,
    encoding_technology: ?[]u8 = null,

    pub fn deinit(self: *XmInfo, allocator: std.mem.Allocator) void {
        if (self.title) |v| allocator.free(v);
        if (self.artist) |v| allocator.free(v);
        if (self.album) |v| allocator.free(v);
        if (self.isrc) |v| allocator.free(v);
        if (self.encoded_by) |v| allocator.free(v);
        if (self.encoding_technology) |v| allocator.free(v);
        self.* = .{};
    }

    pub fn iv(self: *const XmInfo) ![16]u8 {
        const src = if (self.isrc) |isrc| isrc else if (self.encoded_by) |enc| enc else return error.NoIv;

        if (src.len != 32) return error.InvalidIvHexLength;

        var out: [16]u8 = undefined;
        var idx: usize = 0;
        while (idx < out.len) : (idx += 1) {
            out[idx] = try std.fmt.parseInt(u8, src[idx * 2 .. idx * 2 + 2], 16);
        }
        return out;
    }

    pub fn fileName(self: *const XmInfo, allocator: std.mem.Allocator, header: []const u8) ![]u8 {
        const ext = detectExtension(header);
        var out = std.array_list.Managed(u8).init(allocator);
        defer out.deinit();

        try appendSanitizedOrFallback(&out, self.artist, "Unknown Artist");
        try out.appendSlice(" - ");
        try appendSanitizedOrFallback(&out, self.album, "Unknown Album");
        try out.appendSlice(" - ");
        try appendSanitizedOrFallback(&out, self.title, "Unknown Title");
        try out.append('.');
        try out.appendSlice(ext);

        return try out.toOwnedSlice();
    }
};

pub fn parseXmInfo(allocator: std.mem.Allocator, content: []const u8) !XmInfo {
    if (content.len < 10) return error.InvalidId3Header;
    if (!std.mem.eql(u8, content[0..3], "ID3")) return error.InvalidId3Header;

    const version = content[3];
    if (version != 3 and version != 4) return error.UnsupportedId3Version;

    const flags = content[5];
    const body_size = try decodeSynchsafe32(content[6..10]);

    var total_tag_size = @as(usize, body_size) + 10;
    if ((flags & 0x10) != 0) total_tag_size += 10;
    if (total_tag_size > content.len) return error.InvalidId3Bounds;

    var info = XmInfo{ .header_size = total_tag_size };
    errdefer info.deinit(allocator);

    const body = content[10 .. 10 + body_size];
    var offset: usize = 0;
    while (offset + 10 <= body.len) {
        const frame_id = body[offset .. offset + 4];
        if (isZeroFrameId(frame_id)) break;

        const frame_size = try decodeFrameSize(version, body[offset + 4 .. offset + 8]);
        const frame_header_end = offset + 10;
        const frame_end = frame_header_end + frame_size;
        if (frame_end > body.len) break;

        const payload = body[frame_header_end..frame_end];
        try parseFrame(allocator, &info, frame_id, payload);

        offset = frame_end;
    }

    return info;
}

fn parseFrame(allocator: std.mem.Allocator, info: *XmInfo, frame_id: []const u8, payload: []const u8) !void {
    if (payload.len == 0) return;

    if (std.mem.eql(u8, frame_id, "TRCK")) {
        var parsed: u64 = if (payload.len > 1) parseTrackNumberRaw(payload[1..]) else 0;
        if (parsed == 0) if (try decodeTextFrame(allocator, payload)) |text| {
            defer allocator.free(text);
            parsed = parseTrackNumber(text);
        };
        info.track_number = parsed;
        return;
    }

    if (std.mem.eql(u8, frame_id, "TSIZ")) {
        var parsed: usize = if (payload.len > 1) parseSizeRaw(payload[1..]) else 0;
        if (parsed == 0) if (try decodeTextFrame(allocator, payload)) |text| {
            defer allocator.free(text);
            parsed = parseSize(text);
        };
        info.size = parsed;
        return;
    }

    if (std.mem.eql(u8, frame_id, "TIT2")) {
        if (info.title != null) return;
        if (try decodeTextFrame(allocator, payload)) |text| {
            try setOptionalOwned(allocator, &info.title, text);
        }
        return;
    }

    if (std.mem.eql(u8, frame_id, "TPE1")) {
        if (info.artist != null) return;
        if (try decodeTextFrame(allocator, payload)) |text| {
            try setOptionalOwned(allocator, &info.artist, text);
        }
        return;
    }

    if (std.mem.eql(u8, frame_id, "TALB")) {
        if (info.album != null) return;
        if (try decodeTextFrame(allocator, payload)) |text| {
            try setOptionalOwned(allocator, &info.album, text);
        }
        return;
    }

    if (std.mem.eql(u8, frame_id, "TSRC")) {
        if (info.isrc != null) return;
        if (try decodeTextFrame(allocator, payload)) |text| {
            try setOptionalOwned(allocator, &info.isrc, text);
        }
        return;
    }

    if (std.mem.eql(u8, frame_id, "TENC")) {
        if (info.encoded_by != null) return;
        if (try decodeTextFrame(allocator, payload)) |text| {
            try setOptionalOwned(allocator, &info.encoded_by, text);
        }
        return;
    }

    if (std.mem.eql(u8, frame_id, "TSSE")) {
        if (info.encoding_technology != null) return;
        if (try decodeTextFrame(allocator, payload)) |text| {
            try setOptionalOwned(allocator, &info.encoding_technology, text);
        }
        return;
    }
}

fn setOptionalOwned(allocator: std.mem.Allocator, dst: *?[]u8, value: []u8) !void {
    if (dst.*) |old| allocator.free(old);
    dst.* = value;
}

fn isZeroFrameId(frame_id: []const u8) bool {
    for (frame_id) |ch| {
        if (ch != 0) return false;
    }
    return true;
}

fn decodeFrameSize(version: u8, size_bytes: []const u8) !usize {
    if (size_bytes.len != 4) return error.InvalidFrameSize;
    if (version == 4) return try decodeSynchsafe32(size_bytes);
    return std.mem.readInt(u32, size_bytes[0..4], .big);
}

fn decodeSynchsafe32(bytes: []const u8) !u32 {
    if (bytes.len != 4) return error.InvalidSynchsafe;
    var value: u32 = 0;
    for (bytes) |b| {
        if ((b & 0x80) != 0) return error.InvalidSynchsafe;
        value = (value << 7) | b;
    }
    return value;
}

fn decodeTextFrame(allocator: std.mem.Allocator, payload: []const u8) !?[]u8 {
    if (payload.len < 2) return null;

    const encoding = payload[0];
    const raw = switch (encoding) {
        1, 2 => stripTrailingUtf16NullPairs(payload[1..]),
        else => stripTrailingNulls(payload[1..]),
    };
    if (raw.len == 0) return null;

    const decoded = switch (encoding) {
        0 => try latin1ToUtf8Alloc(allocator, raw),
        1 => decodeUtf16Alloc(allocator, raw, null) catch return null,
        2 => decodeUtf16Alloc(allocator, raw, .big) catch return null,
        3 => if (std.unicode.utf8ValidateSlice(raw))
            try allocator.dupe(u8, raw)
        else
            try latin1ToUtf8Alloc(allocator, raw),
        else => return null,
    };
    errdefer allocator.free(decoded);

    const normalized = try trimAndCollapseSpacesAlloc(allocator, decoded);
    allocator.free(decoded);

    if (normalized.len == 0) {
        allocator.free(normalized);
        return null;
    }
    return normalized;
}

fn decodeUtf16Alloc(
    allocator: std.mem.Allocator,
    raw: []const u8,
    default_endian: ?std.builtin.Endian,
) ![]u8 {
    if (raw.len < 2 or (raw.len % 2) != 0) return error.InvalidUtf16;

    var data = raw;
    var endian = default_endian orelse std.builtin.Endian.little;

    if (default_endian == null and raw.len >= 2) {
        const bom = std.mem.readInt(u16, raw[0..2], .big);
        if (bom == 0xFEFF) {
            endian = .big;
            data = raw[2..];
        } else if (bom == 0xFFFE) {
            endian = .little;
            data = raw[2..];
        }
    }

    if (data.len == 0) return error.InvalidUtf16;
    if ((data.len % 2) != 0) return error.InvalidUtf16;

    const units = try allocator.alloc(u16, data.len / 2);
    defer allocator.free(units);

    for (units, 0..) |*unit, idx| {
        const start = idx * 2;
        const pair: [2]u8 = data[start..][0..2].*;
        unit.* = std.mem.readInt(u16, &pair, endian);
    }

    return try std.unicode.utf16LeToUtf8Alloc(allocator, units);
}

fn stripTrailingNulls(input: []const u8) []const u8 {
    var end = input.len;
    while (end > 0 and input[end - 1] == 0) : (end -= 1) {}
    return input[0..end];
}

fn stripTrailingUtf16NullPairs(input: []const u8) []const u8 {
    var end = input.len;
    while (end >= 2 and input[end - 1] == 0 and input[end - 2] == 0) : (end -= 2) {}
    return input[0..end];
}

fn trimAndCollapseSpacesAlloc(allocator: std.mem.Allocator, input: []const u8) ![]u8 {
    var out = try allocator.alloc(u8, input.len);
    errdefer allocator.free(out);

    var len: usize = 0;
    var saw_space = true;
    for (input) |ch| {
        if (std.ascii.isWhitespace(ch) or ch == 0) {
            if (!saw_space) {
                out[len] = ' ';
                len += 1;
                saw_space = true;
            }
            continue;
        }

        if (std.ascii.isControl(ch)) continue;

        out[len] = ch;
        len += 1;
        saw_space = false;
    }

    if (len > 0 and out[len - 1] == ' ') {
        len -= 1;
    }

    if (len == out.len) return out;
    return try allocator.realloc(out, len);
}

fn latin1ToUtf8Alloc(allocator: std.mem.Allocator, input: []const u8) ![]u8 {
    var extra: usize = 0;
    for (input) |ch| {
        if (ch >= 0x80) extra += 1;
    }

    const out = try allocator.alloc(u8, input.len + extra);
    var len: usize = 0;
    for (input) |ch| {
        if (ch < 0x80) {
            out[len] = ch;
            len += 1;
            continue;
        }

        out[len] = 0xC0 | (ch >> 6);
        out[len + 1] = 0x80 | (ch & 0x3F);
        len += 2;
    }
    return out;
}

fn parseTrackNumber(input: []const u8) u64 {
    const slash = std.mem.indexOfScalar(u8, input, '/') orelse input.len;
    const candidate = std.mem.trim(u8, input[0..slash], " ");
    return std.fmt.parseInt(u64, candidate, 10) catch 0;
}

fn parseSize(input: []const u8) usize {
    const trimmed = std.mem.trim(u8, input, " ");
    return std.fmt.parseInt(usize, trimmed, 10) catch 0;
}

fn parseTrackNumberRaw(raw: []const u8) u64 {
    var buf: [64]u8 = undefined;
    const text = extractAsciiSubset(raw, &buf, true);
    if (text.len == 0) return 0;
    return parseTrackNumber(text);
}

fn parseSizeRaw(raw: []const u8) usize {
    var buf: [64]u8 = undefined;
    const text = extractAsciiSubset(raw, &buf, false);
    if (text.len == 0) return 0;
    return parseSize(text);
}

fn extractAsciiSubset(raw: []const u8, buf: []u8, allow_slash: bool) []const u8 {
    var len: usize = 0;
    for (raw) |b| {
        if (std.ascii.isDigit(b) or (allow_slash and b == '/')) {
            if (len >= buf.len) break;
            buf[len] = b;
            len += 1;
        }
    }
    return buf[0..len];
}

pub fn detectExtension(header: []const u8) []const u8 {
    if (header.len >= 4 and std.mem.eql(u8, header[0..4], "fLaC")) return "flac";

    if (header.len >= 3 and std.mem.eql(u8, header[0..3], "ID3")) return "mp3";
    if (header.len >= 2 and header[0] == 0xFF and (header[1] & 0xE0) == 0xE0) return "mp3";

    if (header.len >= 12 and std.mem.eql(u8, header[0..4], "RIFF") and std.mem.eql(u8, header[8..12], "WAVE")) {
        return "wav";
    }

    if (header.len >= 8 and std.mem.eql(u8, header[4..8], "ftyp")) return "m4a";

    return "m4a";
}

fn appendSanitizedOrFallback(
    out: *std.array_list.Managed(u8),
    input: ?[]const u8,
    fallback: []const u8,
) !void {
    const value = input orelse "";
    const start_len = out.items.len;
    var emitted: usize = 0;
    var saw_space = true;

    for (value) |ch| {
        if (isForbidden(ch) or std.ascii.isControl(ch)) continue;
        if (std.ascii.isWhitespace(ch)) {
            if (!saw_space) {
                if (emitted == 80) break;
                try out.append(' ');
                emitted += 1;
                saw_space = true;
            }
            continue;
        }

        if (emitted == 80) break;
        try out.append(ch);
        emitted += 1;
        saw_space = false;
    }

    if (emitted > 0 and out.items[out.items.len - 1] == ' ') {
        _ = out.pop();
        emitted -= 1;
    }

    while (emitted > 0 and !std.unicode.utf8ValidateSlice(out.items[start_len..])) {
        _ = out.pop();
        emitted -= 1;
    }

    if (emitted > 0 and out.items[out.items.len - 1] == ' ') {
        _ = out.pop();
        emitted -= 1;
    }

    if (emitted == 0) {
        out.shrinkAndFree(start_len);
        try out.appendSlice(fallback);
        return;
    }
}

fn isForbidden(ch: u8) bool {
    return switch (ch) {
        '\\', ':', '/', '*', '?', '"', '<', '>', '|' => true,
        else => false,
    };
}

test "detect extension" {
    try std.testing.expectEqualStrings("flac", detectExtension("fLaC\x00\x00"));
    try std.testing.expectEqualStrings("mp3", detectExtension("ID3\x04\x00\x00"));
    try std.testing.expectEqualStrings("mp3", detectExtension("\xFF\xFB\x90\x64"));
    try std.testing.expectEqualStrings("wav", detectExtension("RIFFabcdWAVEfmt "));
    try std.testing.expectEqualStrings("m4a", detectExtension("\x00\x00\x00\x18ftypM4A "));
}

test "track parser" {
    try std.testing.expectEqual(@as(u64, 3), parseTrackNumber("3/18"));
    try std.testing.expectEqual(@as(u64, 12), parseTrackNumber(" 12 "));
    try std.testing.expectEqual(@as(u64, 0), parseTrackNumber("x"));
}

test "raw track and size parser fallback" {
    try std.testing.expectEqual(@as(u64, 3), parseTrackNumberRaw("3\x00/\x001\x008\x00"));
    try std.testing.expectEqual(@as(usize, 12345), parseSizeRaw("1\x002\x003\x004\x005\x00"));
}
