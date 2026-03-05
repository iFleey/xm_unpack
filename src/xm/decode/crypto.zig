const std = @import("std");
const builtin = @import("builtin");

const is_macos = builtin.target.os.tag == .macos;
const is_windows = builtin.target.os.tag == .windows;

const mac = if (is_macos)
    struct {
        pub const c = @cImport({
            @cInclude("CommonCrypto/CommonCryptor.h");
        });
    }
else
    struct {};

const win = if (is_windows)
    struct {
        pub const c = @cImport({
            @cDefine("WIN32_LEAN_AND_MEAN", "1");
            @cInclude("windows.h");
            @cInclude("bcrypt.h");
        });

        pub const AES_ALGORITHM = [_:0]u16{ 'A', 'E', 'S' };
        pub const CHAINING_MODE_PROP = [_:0]u16{ 'C', 'h', 'a', 'i', 'n', 'i', 'n', 'g', 'M', 'o', 'd', 'e' };
        pub const CHAIN_MODE_CBC = [_:0]u16{ 'C', 'h', 'a', 'i', 'n', 'i', 'n', 'g', 'M', 'o', 'd', 'e', 'C', 'B', 'C' };
        pub const OBJECT_LENGTH_PROP = [_:0]u16{ 'O', 'b', 'j', 'e', 'c', 't', 'L', 'e', 'n', 'g', 't', 'h' };

        pub fn chainModeCbcBytes() u32 {
            return @intCast((CHAIN_MODE_CBC.len + 1) * @sizeOf(u16));
        }

        pub fn statusOk(status: c.NTSTATUS) bool {
            return status >= 0;
        }
    }
else
    struct {};

pub const AesCbcDecryptor = if (is_macos)
    MacAesCbcDecryptor
else if (is_windows)
    WindowsAesCbcDecryptor
else
    UnsupportedAesCbcDecryptor;

const MacAesCbcDecryptor = struct {
    ref: mac.c.CCCryptorRef,

    pub fn init(key: []const u8, iv: []const u8) !MacAesCbcDecryptor {
        if (iv.len != 16) return error.InvalidIvLength;
        if (key.len != 16 and key.len != 24 and key.len != 32) return error.InvalidKeyLength;

        var ref: mac.c.CCCryptorRef = undefined;
        const status = mac.c.CCCryptorCreate(
            mac.c.kCCDecrypt,
            mac.c.kCCAlgorithmAES128,
            mac.c.kCCOptionPKCS7Padding,
            key.ptr,
            key.len,
            iv.ptr,
            &ref,
        );
        if (status != mac.c.kCCSuccess) return error.CryptoFailure;

        return .{ .ref = ref };
    }

    pub fn deinit(self: *MacAesCbcDecryptor) void {
        _ = mac.c.CCCryptorRelease(self.ref);
        self.* = undefined;
    }

    pub fn update(self: *MacAesCbcDecryptor, input: []const u8, out: []u8) !usize {
        if (input.len == 0) return 0;

        var moved: usize = 0;
        const status = mac.c.CCCryptorUpdate(
            self.ref,
            input.ptr,
            input.len,
            out.ptr,
            out.len,
            &moved,
        );
        if (status != mac.c.kCCSuccess) return error.CryptoFailure;
        return moved;
    }

    pub fn finish(self: *MacAesCbcDecryptor, out: []u8) !usize {
        var moved: usize = 0;
        const status = mac.c.CCCryptorFinal(
            self.ref,
            out.ptr,
            out.len,
            &moved,
        );
        if (status != mac.c.kCCSuccess) return error.CryptoFailure;
        return moved;
    }
};

const WindowsAesCbcDecryptor = struct {
    alg_handle: win.c.BCRYPT_ALG_HANDLE,
    key_handle: win.c.BCRYPT_KEY_HANDLE,
    key_object: []u8,
    iv_state: [16]u8,

    partial_cipher: [16]u8 = [_]u8{0} ** 16,
    partial_len: usize = 0,

    hold_plain: [16]u8 = [_]u8{0} ** 16,
    has_hold: bool = false,

    pub fn init(key: []const u8, iv: []const u8) !WindowsAesCbcDecryptor {
        if (iv.len != 16) return error.InvalidIvLength;
        if (key.len != 16 and key.len != 24 and key.len != 32) return error.InvalidKeyLength;

        var alg: win.c.BCRYPT_ALG_HANDLE = null;
        var key_handle: win.c.BCRYPT_KEY_HANDLE = null;

        var status = win.c.BCryptOpenAlgorithmProvider(
            &alg,
            &win.AES_ALGORITHM,
            null,
            0,
        );
        if (!win.statusOk(status)) return error.CryptoFailure;
        errdefer _ = win.c.BCryptCloseAlgorithmProvider(alg, 0);

        status = win.c.BCryptSetProperty(
            @ptrCast(alg),
            &win.CHAINING_MODE_PROP,
            @ptrCast(@constCast(&win.CHAIN_MODE_CBC)),
            win.chainModeCbcBytes(),
            0,
        );
        if (!win.statusOk(status)) return error.CryptoFailure;

        var key_object_len_u32: u32 = 0;
        var bytes_written: u32 = 0;
        status = win.c.BCryptGetProperty(
            @ptrCast(alg),
            &win.OBJECT_LENGTH_PROP,
            @ptrCast(&key_object_len_u32),
            @sizeOf(u32),
            &bytes_written,
            0,
        );
        if (!win.statusOk(status) or bytes_written != @sizeOf(u32) or key_object_len_u32 == 0) {
            return error.CryptoFailure;
        }

        const key_object_len: usize = key_object_len_u32;
        const key_object = try std.heap.c_allocator.alloc(u8, key_object_len);
        errdefer std.heap.c_allocator.free(key_object);

        status = win.c.BCryptGenerateSymmetricKey(
            alg,
            &key_handle,
            key_object.ptr,
            @intCast(key_object.len),
            @ptrCast(@constCast(key.ptr)),
            @intCast(key.len),
            0,
        );
        if (!win.statusOk(status)) return error.CryptoFailure;
        errdefer _ = win.c.BCryptDestroyKey(key_handle);

        var iv_state: [16]u8 = undefined;
        @memcpy(&iv_state, iv);

        return .{
            .alg_handle = alg,
            .key_handle = key_handle,
            .key_object = key_object,
            .iv_state = iv_state,
        };
    }

    pub fn deinit(self: *WindowsAesCbcDecryptor) void {
        _ = win.c.BCryptDestroyKey(self.key_handle);
        _ = win.c.BCryptCloseAlgorithmProvider(self.alg_handle, 0);
        std.heap.c_allocator.free(self.key_object);
        self.* = undefined;
    }

    pub fn update(self: *WindowsAesCbcDecryptor, input: []const u8, out: []u8) !usize {
        if (input.len == 0) return 0;

        var produced: usize = 0;
        var consumed: usize = 0;

        if (self.partial_len > 0) {
            const need = 16 - self.partial_len;
            const take = @min(need, input.len);
            @memcpy(self.partial_cipher[self.partial_len .. self.partial_len + take], input[0..take]);
            self.partial_len += take;
            consumed += take;

            if (self.partial_len == 16) {
                var block_plain: [16]u8 = undefined;
                try self.decryptAlignedNoPadding(self.partial_cipher[0..], block_plain[0..]);

                if (self.has_hold) {
                    if (out.len < produced + 16) return error.OutputTooSmall;
                    @memcpy(out[produced .. produced + 16], &self.hold_plain);
                    produced += 16;
                }

                @memcpy(&self.hold_plain, &block_plain);
                self.has_hold = true;
                self.partial_len = 0;
            }
        }

        const aligned_remaining = ((input.len - consumed) / 16) * 16;
        if (aligned_remaining > 0) {
            const preflush = if (self.has_hold) @as(usize, 16) else 0;
            if (out.len < produced + preflush + aligned_remaining) return error.OutputTooSmall;

            if (self.has_hold) {
                @memcpy(out[produced .. produced + 16], &self.hold_plain);
                produced += 16;
                self.has_hold = false;
            }

            const cipher_chunk = input[consumed..][0..aligned_remaining];
            const plain_chunk = out[produced .. produced + aligned_remaining];
            try self.decryptAlignedNoPadding(cipher_chunk, plain_chunk);

            const last_block_start = produced + aligned_remaining - 16;
            @memcpy(&self.hold_plain, out[last_block_start .. last_block_start + 16]);
            self.has_hold = true;

            produced += aligned_remaining - 16;
            consumed += aligned_remaining;
        }

        const trailing = input.len - consumed;
        if (trailing > 0) {
            @memcpy(self.partial_cipher[self.partial_len .. self.partial_len + trailing], input[consumed..]);
            self.partial_len += trailing;
        }

        return produced;
    }

    pub fn finish(self: *WindowsAesCbcDecryptor, out: []u8) !usize {
        if (self.partial_len != 0) return error.InvalidCiphertextLength;
        if (!self.has_hold) return error.InvalidCiphertextLength;

        const pad = self.hold_plain[15];
        if (pad == 0 or pad > 16) return error.InvalidPadding;

        const pad_len: usize = pad;
        var idx: usize = 0;
        while (idx < pad_len) : (idx += 1) {
            if (self.hold_plain[16 - pad_len + idx] != pad) return error.InvalidPadding;
        }

        const plain_len = 16 - pad_len;
        if (out.len < plain_len) return error.OutputTooSmall;
        if (plain_len > 0) {
            @memcpy(out[0..plain_len], self.hold_plain[0..plain_len]);
        }

        self.has_hold = false;
        return plain_len;
    }

    fn decryptAlignedNoPadding(self: *WindowsAesCbcDecryptor, cipher: []const u8, out: []u8) !void {
        if (cipher.len == 0) return;
        if ((cipher.len % 16) != 0) return error.InvalidCiphertextLength;
        if (out.len < cipher.len) return error.OutputTooSmall;

        var produced_u32: u32 = 0;
        const status = win.c.BCryptDecrypt(
            self.key_handle,
            @ptrCast(@constCast(cipher.ptr)),
            @intCast(cipher.len),
            null,
            self.iv_state[0..].ptr,
            self.iv_state.len,
            out.ptr,
            @intCast(out.len),
            &produced_u32,
            0,
        );
        if (!win.statusOk(status)) return error.CryptoFailure;
        if (produced_u32 != cipher.len) return error.CryptoFailure;
    }
};

const UnsupportedAesCbcDecryptor = struct {
    pub fn init(_: []const u8, _: []const u8) !UnsupportedAesCbcDecryptor {
        return error.UnsupportedPlatform;
    }

    pub fn deinit(_: *UnsupportedAesCbcDecryptor) void {}

    pub fn update(_: *UnsupportedAesCbcDecryptor, _: []const u8, _: []u8) !usize {
        return error.UnsupportedPlatform;
    }

    pub fn finish(_: *UnsupportedAesCbcDecryptor, _: []u8) !usize {
        return error.UnsupportedPlatform;
    }
};

pub fn aesCbcDecryptPkcs7Alloc(
    allocator: std.mem.Allocator,
    ciphertext: []const u8,
    key: []const u8,
    iv: []const u8,
) ![]u8 {
    if (iv.len != 16) return error.InvalidIvLength;
    if (key.len != 16 and key.len != 24 and key.len != 32) return error.InvalidKeyLength;
    if (ciphertext.len == 0 or (ciphertext.len % 16) != 0) return error.InvalidCiphertextLength;

    var decryptor = try AesCbcDecryptor.init(key, iv);
    defer decryptor.deinit();

    const out = try allocator.alloc(u8, ciphertext.len);
    errdefer allocator.free(out);

    const body_len = try decryptor.update(ciphertext, out);
    const tail_len = try decryptor.finish(out[body_len..]);
    const total_len = body_len + tail_len;

    if (total_len == out.len) return out;
    return try allocator.realloc(out, total_len);
}
