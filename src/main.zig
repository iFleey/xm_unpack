const std = @import("std");
const cli = @import("cli/options.zig");
const runner = @import("app/runner.zig");

pub fn main() !void {
    const allocator = std.heap.c_allocator;

    const args = try std.process.argsAlloc(allocator);
    defer std.process.argsFree(allocator, args);

    var config = cli.parseCliArgs(allocator, args) catch |err| {
        if (err == error.MissingInputPath) {
            cli.printUsage(args[0]);
            return err;
        }
        return err;
    };
    defer config.deinit(allocator);

    _ = try runner.execute(allocator, &config);
}
