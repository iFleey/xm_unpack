const std = @import("std");

pub const CliConfig = struct {
    input_path: []u8,
    recursive: bool,
    overwrite: bool,
    dry_run: bool,
    jobs: usize,
    output_directory: ?[]u8,
    quiet: bool,

    pub fn deinit(self: *CliConfig, allocator: std.mem.Allocator) void {
        allocator.free(self.input_path);
        if (self.output_directory) |value| allocator.free(value);
        self.* = undefined;
    }
};

pub fn parseCliArgs(allocator: std.mem.Allocator, args: []const []const u8) !CliConfig {
    const cwd = try std.process.getCwdAlloc(allocator);
    defer allocator.free(cwd);

    var input_path: ?[]u8 = null;
    errdefer if (input_path) |value| allocator.free(value);

    var recursive = false;
    var overwrite = false;
    var dry_run = false;
    var quiet = false;
    var jobs = std.Thread.getCpuCount() catch 1;

    var output_directory: ?[]u8 = null;
    errdefer if (output_directory) |value| allocator.free(value);

    var index: usize = 1;
    while (index < args.len) : (index += 1) {
        const arg = args[index];

        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            printUsage(args[0]);
            std.process.exit(0);
        } else if (std.mem.eql(u8, arg, "-r") or std.mem.eql(u8, arg, "--recursive")) {
            recursive = true;
        } else if (std.mem.eql(u8, arg, "-f") or std.mem.eql(u8, arg, "--overwrite")) {
            overwrite = true;
        } else if (std.mem.eql(u8, arg, "--dry-run")) {
            dry_run = true;
        } else if (std.mem.eql(u8, arg, "-q") or std.mem.eql(u8, arg, "--quiet")) {
            quiet = true;
        } else if (std.mem.eql(u8, arg, "-j") or std.mem.eql(u8, arg, "--jobs")) {
            index += 1;
            if (index >= args.len) return error.InvalidJobs;
            jobs = try std.fmt.parseInt(usize, args[index], 10);
            if (jobs == 0) return error.InvalidJobs;
        } else if (std.mem.eql(u8, arg, "-o") or std.mem.eql(u8, arg, "--output-dir")) {
            index += 1;
            if (index >= args.len) return error.InvalidOutputDir;

            const resolved = try resolvePathAlloc(allocator, cwd, args[index]);
            if (output_directory) |old| allocator.free(old);
            output_directory = resolved;
        } else if (std.mem.startsWith(u8, arg, "-")) {
            return error.UnknownOption;
        } else {
            if (input_path != null) return error.TooManyInputs;
            input_path = try resolvePathAlloc(allocator, cwd, arg);
        }
    }

    return .{
        .input_path = input_path orelse return error.MissingInputPath,
        .recursive = recursive,
        .overwrite = overwrite,
        .dry_run = dry_run,
        .jobs = jobs,
        .output_directory = output_directory,
        .quiet = quiet,
    };
}

fn resolvePathAlloc(allocator: std.mem.Allocator, cwd: []const u8, path: []const u8) ![]u8 {
    if (std.fs.path.isAbsolute(path)) {
        return std.fs.path.resolve(allocator, &.{path});
    }

    return std.fs.path.resolve(allocator, &.{ cwd, path });
}

pub fn printUsage(program_name: []const u8) void {
    std.debug.print("Usage: {s} [options] <input-file-or-dir>\n", .{program_name});
    std.debug.print("\n", .{});
    std.debug.print("Options:\n", .{});
    std.debug.print("  -r, --recursive         Recursively scan directories\n", .{});
    std.debug.print("  -f, --overwrite         Overwrite existing files\n", .{});
    std.debug.print("  --dry-run               Preview output paths without writing files\n", .{});
    std.debug.print("  -j, --jobs <N>          Parallel worker count\n", .{});
    std.debug.print("  -o, --output-dir <DIR>  Output directory\n", .{});
    std.debug.print("  -q, --quiet             Summary + errors only\n", .{});
}
