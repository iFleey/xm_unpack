const std = @import("std");
const builtin = @import("builtin");
const cli = @import("../cli/options.zig");
const progress = @import("progress.zig");
const discovery = @import("../xm/discovery.zig");
const xm_processor = @import("../xm/processor.zig");

const c = if (builtin.os.tag == .macos) @cImport({
    @cInclude("pthread.h");
}) else struct {};

const DEFAULT_WORK_BATCH_SIZE: usize = 8;
const WORKER_ARENA_RETAIN_LIMIT_BYTES: usize = 32 * 1024 * 1024;

pub const RunSummary = progress.ProgressSnapshot;

const WorkerSharedState = struct {
    allocator: std.mem.Allocator,
    options: *const cli.CliConfig,
    paths: []const []const u8,
    next_index: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    batch_size: usize = DEFAULT_WORK_BATCH_SIZE,
    progress_tracker: *progress.ProgressTracker,
    failure_log: *progress.FailureLog,
};

const XmWorker = struct {
    shared: *WorkerSharedState,
    arena: std.heap.ArenaAllocator,

    fn init(shared: *WorkerSharedState) XmWorker {
        return .{
            .shared = shared,
            .arena = std.heap.ArenaAllocator.init(shared.allocator),
        };
    }

    fn deinit(self: *XmWorker) void {
        self.arena.deinit();
        self.* = undefined;
    }

    fn run(self: *XmWorker) void {
        while (true) {
            const start = self.shared.next_index.fetchAdd(self.shared.batch_size, .monotonic);
            if (start >= self.shared.paths.len) return;

            const end = @min(start + self.shared.batch_size, self.shared.paths.len);
            for (start..end) |index| {
                _ = self.arena.reset(.{ .retain_with_limit = WORKER_ARENA_RETAIN_LIMIT_BYTES });

                const input_path = self.shared.paths[index];
                const outcome = xm_processor.processXmPath(
                    self.arena.allocator(),
                    self.shared.options,
                    input_path,
                );

                if (outcome) |target_path| {
                    self.shared.progress_tracker.onSuccessPath(input_path, target_path);
                } else |err| {
                    if (err == error.TargetExists) {
                        self.shared.progress_tracker.onSkippedPath(input_path, "target exists");
                        continue;
                    }

                    const error_message = @errorName(err);
                    self.shared.failure_log.append(input_path, error_message) catch {};
                    self.shared.progress_tracker.onFailurePath(input_path, error_message);
                }
            }
        }
    }
};

pub fn execute(allocator: std.mem.Allocator, options: *const cli.CliConfig) !RunSummary {
    if (!options.dry_run) {
        if (options.output_directory) |dir| {
            try std.fs.cwd().makePath(dir);
        }
    }

    var paths = try discovery.discoverXmPaths(allocator, options.input_path, options.recursive);
    defer discovery.deinitXmPathList(allocator, &paths);

    if (paths.items.len == 0) {
        return error.NoXmFilesFound;
    }

    var failure_log = progress.FailureLog.init(allocator);
    defer failure_log.deinit();

    const worker_count = @max(@as(usize, 1), @min(options.jobs, paths.items.len));

    var progress_tracker = progress.ProgressTracker.init(paths.items.len, options.quiet, worker_count);
    progress_tracker.begin();

    var shared_state = WorkerSharedState{
        .allocator = allocator,
        .options = options,
        .paths = paths.items,
        .progress_tracker = &progress_tracker,
        .failure_log = &failure_log,
    };

    var workers = try allocator.alloc(XmWorker, worker_count);
    defer allocator.free(workers);
    for (workers) |*worker| worker.* = XmWorker.init(&shared_state);
    defer for (workers) |*worker| worker.deinit();

    var threads = try allocator.alloc(std.Thread, worker_count);
    defer allocator.free(threads);

    var launched: usize = 0;
    errdefer {
        for (threads[0..launched]) |thread| thread.join();
    }

    while (launched < worker_count) : (launched += 1) {
        threads[launched] = try std.Thread.spawn(.{}, workerMain, .{&workers[launched]});
    }
    for (threads[0..launched]) |thread| thread.join();

    progress_tracker.finish();

    if (options.quiet) {
        failure_log.printAll();
    }

    const summary = progress_tracker.snapshot();
    std.debug.print(
        "done: total={d}, success={d}, skipped={d}, failed={d}\n",
        .{ summary.total, summary.success, summary.skipped, summary.failed },
    );

    if (summary.failed > 0) {
        return error.PartialFailure;
    }

    return summary;
}

fn workerMain(worker: *XmWorker) void {
    if (comptime builtin.os.tag == .macos) {
        _ = c.pthread_set_qos_class_self_np(c.QOS_CLASS_USER_INITIATED, 0);
    }
    worker.run();
}
