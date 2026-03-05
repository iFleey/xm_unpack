const std = @import("std");
const builtin = @import("builtin");
const id3 = @import("../id3.zig");

const c = if (builtin.os.tag == .macos) @cImport({
    @cInclude("fcntl.h");
}) else struct {};

const HEADER_PROBE_BYTES: usize = 0x100;
const HEADER_DETECT_MIN_BYTES: usize = 12;
const NOCACHE_MIN_WRITE_BYTES: usize = 1024 * 1024 * 1024;

pub const OutputSessionOptions = struct {
    overwrite: bool,
    target_dir: []const u8,
    input_bytes: usize,
};

pub const OutputStreamSession = struct {
    allocator: std.mem.Allocator,
    metadata: *const id3.XmInfo,
    options: OutputSessionOptions,
    header_buf: [HEADER_PROBE_BYTES]u8 = undefined,
    header_len: usize = 0,
    pending: std.array_list.Managed(u8),
    output_path: ?[]const u8 = null,
    atomic_file: ?std.fs.AtomicFile = null,
    write_buffer: [512 * 1024]u8 = undefined,

    pub fn init(
        allocator: std.mem.Allocator,
        metadata: *const id3.XmInfo,
        options: OutputSessionOptions,
    ) OutputStreamSession {
        return .{
            .allocator = allocator,
            .metadata = metadata,
            .options = options,
            .pending = std.array_list.Managed(u8).init(allocator),
        };
    }

    pub fn deinit(self: *OutputStreamSession) void {
        if (self.atomic_file) |*atomic_file| atomic_file.deinit();
        self.pending.deinit();
        self.* = undefined;
    }

    pub fn consume(self: *OutputStreamSession, chunk: []const u8) !void {
        if (chunk.len == 0) return;

        if (self.header_len < HEADER_PROBE_BYTES) {
            const take = @min(HEADER_PROBE_BYTES - self.header_len, chunk.len);
            @memcpy(self.header_buf[self.header_len..][0..take], chunk[0..take]);
            self.header_len += take;
        }

        if (self.output_path == null and self.header_len >= HEADER_DETECT_MIN_BYTES) {
            try self.ensureDestinationOpen();
        }

        if (self.atomic_file) |*atomic_file| {
            try atomic_file.file_writer.interface.writeAll(chunk);
            return;
        }

        try self.pending.appendSlice(chunk);
    }

    pub fn finalize(self: *OutputStreamSession) ![]const u8 {
        try self.ensureDestinationOpen();

        if (self.atomic_file) |*atomic_file| {
            if (self.pending.items.len > 0) {
                try atomic_file.file_writer.interface.writeAll(self.pending.items);
                self.pending.clearRetainingCapacity();
            }
            try atomic_file.finish();
            return self.output_path.?;
        }
        return error.WriteFailed;
    }

    fn ensureDestinationOpen(self: *OutputStreamSession) !void {
        if (self.output_path != null) return;

        const header = self.header_buf[0..self.header_len];
        const output_name = try self.metadata.fileName(self.allocator, header);
        const output_path = try std.fs.path.join(self.allocator, &.{ self.options.target_dir, output_name });

        if (!self.options.overwrite and fileExists(output_path)) return error.TargetExists;

        var atomic_file = try std.fs.cwd().atomicFile(output_path, .{
            .make_path = true,
            .write_buffer = &self.write_buffer,
        });

        if (comptime builtin.os.tag == .macos) {
            if (self.options.input_bytes >= NOCACHE_MIN_WRITE_BYTES) {
                _ = std.posix.fcntl(atomic_file.file_writer.file.handle, c.F_NOCACHE, 1) catch {};
            }
        }

        if (self.pending.items.len > 0) {
            try atomic_file.file_writer.interface.writeAll(self.pending.items);
            self.pending.clearRetainingCapacity();
        }

        self.output_path = output_path;
        self.atomic_file = atomic_file;
    }
};

fn fileExists(path: []const u8) bool {
    std.fs.cwd().access(path, .{}) catch return false;
    return true;
}
