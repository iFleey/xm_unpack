const std = @import("std");
const builtin = @import("builtin");
const cli = @import("../cli/options.zig");
const decryptor = @import("../decryptor.zig");
const output_session = @import("output_session.zig");

const HEADER_PROBE_BYTES: usize = 0x100;
const MMAP_TRIGGER_BYTES: usize = 256 * 1024;

const InputPayload = union(enum) {
    owned: []u8,
    mapped: []align(std.heap.page_size_min) const u8,

    fn bytes(self: InputPayload) []const u8 {
        return switch (self) {
            .owned => |buf| buf,
            .mapped => |buf| buf,
        };
    }

    fn deinit(self: *InputPayload, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .owned => |buf| allocator.free(buf),
            .mapped => |buf| {
                if (comptime builtin.os.tag == .windows) {
                    unreachable;
                } else {
                    std.posix.munmap(buf);
                }
            },
        }
        self.* = undefined;
    }
};

pub fn processXmPath(
    scratch: std.mem.Allocator,
    config: *const cli.CliConfig,
    input_path: []const u8,
) ![]const u8 {
    var input_payload = try loadInputPayload(scratch, input_path);
    defer input_payload.deinit(scratch);

    const input_bytes = input_payload.bytes();
    const target_dir = config.output_directory orelse std.fs.path.dirname(input_path) orelse return error.NoParentDirectory;

    if (config.dry_run) {
        const header_probe = try decryptor.probeXmHeaderSample(scratch, input_bytes, HEADER_PROBE_BYTES);
        const output_name = try header_probe.info.fileName(scratch, header_probe.header_sample);
        const output_path = try std.fs.path.join(scratch, &.{ target_dir, output_name });
        if (!config.overwrite and pathExists(output_path)) return error.TargetExists;
        return output_path;
    }

    var decode_pipeline = try decryptor.openXmDecodePipeline(scratch, input_bytes);
    defer decode_pipeline.deinit(scratch);

    var writer = output_session.OutputStreamSession.init(
        scratch,
        &decode_pipeline.info,
        .{
            .overwrite = config.overwrite,
            .target_dir = target_dir,
            .input_bytes = input_bytes.len,
        },
    );
    defer writer.deinit();

    try decode_pipeline.run(&writer);
    return try writer.finalize();
}

fn loadInputPayload(allocator: std.mem.Allocator, input_path: []const u8) !InputPayload {
    var file = try std.fs.openFileAbsolute(input_path, .{});
    defer file.close();

    const stat = try file.stat();
    if (stat.kind != .file) return error.UnsupportedInputType;
    const input_size = std.math.cast(usize, stat.size) orelse return error.FileTooBig;

    if (builtin.os.tag != .windows and stat.size >= MMAP_TRIGGER_BYTES) {
        const mapped = std.posix.mmap(
            null,
            input_size,
            std.posix.PROT.READ,
            .{ .TYPE = .PRIVATE },
            file.handle,
            0,
        ) catch {
            const owned = try file.readToEndAlloc(allocator, input_size);
            return .{ .owned = owned };
        };
        std.posix.madvise(mapped.ptr, mapped.len, std.posix.MADV.SEQUENTIAL) catch {};
        return .{ .mapped = mapped };
    }

    const owned = try file.readToEndAlloc(allocator, input_size);
    return .{ .owned = owned };
}

fn pathExists(path: []const u8) bool {
    std.fs.cwd().access(path, .{}) catch return false;
    return true;
}
