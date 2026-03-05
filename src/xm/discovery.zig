const std = @import("std");

pub const XmPathList = std.array_list.Managed([]const u8);

pub fn discoverXmPaths(
    allocator: std.mem.Allocator,
    input_path: []const u8,
    recursive: bool,
) !XmPathList {
    var paths = XmPathList.init(allocator);
    errdefer deinitXmPathList(allocator, &paths);

    if (std.fs.openFileAbsolute(input_path, .{})) |file| {
        defer file.close();

        const stat = try file.stat();
        switch (stat.kind) {
            .file => {
                if (!hasXmExtension(input_path)) return error.InputNotXm;
                try paths.append(try allocator.dupe(u8, input_path));
                return paths;
            },
            .directory => {
                // Continue below and treat as directory input.
            },
            else => return error.UnsupportedInputType,
        }
    } else |open_err| {
        switch (open_err) {
            error.IsDir => {},
            error.FileNotFound => return error.InputNotFound,
            else => {},
        }
    }

    {
        var root = try std.fs.openDirAbsolute(input_path, .{ .iterate = true });
        root.close();
    }

    if (recursive) {
        var pending_dirs = std.array_list.Managed([]u8).init(allocator);
        defer {
            for (pending_dirs.items) |item| allocator.free(item);
            pending_dirs.deinit();
        }

        try pending_dirs.append(try allocator.dupe(u8, input_path));

        while (pending_dirs.items.len > 0) {
            const dir_path = pending_dirs.pop().?;
            defer allocator.free(dir_path);

            var dir = try std.fs.openDirAbsolute(dir_path, .{ .iterate = true });
            defer dir.close();

            var iterator = dir.iterate();
            while (try iterator.next()) |entry| {
                const full_path = try std.fs.path.join(allocator, &.{ dir_path, entry.name });
                if (entry.kind == .directory) {
                    try pending_dirs.append(full_path);
                } else if (entry.kind == .file and hasXmExtension(entry.name)) {
                    try paths.append(full_path);
                } else {
                    allocator.free(full_path);
                }
            }
        }
    } else {
        var dir = try std.fs.openDirAbsolute(input_path, .{ .iterate = true });
        defer dir.close();

        var iterator = dir.iterate();
        while (try iterator.next()) |entry| {
            if (entry.kind != .file) continue;
            if (!hasXmExtension(entry.name)) continue;

            const full_path = try std.fs.path.join(allocator, &.{ input_path, entry.name });
            try paths.append(full_path);
        }
    }

    std.sort.heap([]const u8, paths.items, {}, sortPathAscending);
    return paths;
}

pub fn deinitXmPathList(allocator: std.mem.Allocator, paths: *XmPathList) void {
    for (paths.items) |path| allocator.free(path);
    paths.deinit();
}

pub fn hasXmExtension(path: []const u8) bool {
    const ext = std.fs.path.extension(path);
    if (ext.len == 0) return false;

    const ext_no_dot = if (ext[0] == '.') ext[1..] else ext;
    return std.ascii.eqlIgnoreCase(ext_no_dot, "xm");
}

fn sortPathAscending(_: void, lhs: []const u8, rhs: []const u8) bool {
    return std.mem.order(u8, lhs, rhs) == .lt;
}

test "xm extension detection" {
    try std.testing.expect(hasXmExtension("abc.xm"));
    try std.testing.expect(hasXmExtension("abc.XM"));
    try std.testing.expect(!hasXmExtension("abc.mp3"));
}
