const std = @import("std");

var progress_draw_buffer: [16 * 1024]u8 = undefined;
const DERIVED_REFRESH_INTERVAL_NS: u64 = 80 * std.time.ns_per_ms;

pub const FailureEntry = struct {
    source_path: []u8,
    error_message: []u8,
};

pub const FailureLog = struct {
    allocator: std.mem.Allocator,
    mutex: std.Thread.Mutex = .{},
    entries: std.array_list.Managed(FailureEntry),

    pub fn init(allocator: std.mem.Allocator) FailureLog {
        return .{
            .allocator = allocator,
            .entries = std.array_list.Managed(FailureEntry).init(allocator),
        };
    }

    pub fn deinit(self: *FailureLog) void {
        for (self.entries.items) |entry| {
            self.allocator.free(entry.source_path);
            self.allocator.free(entry.error_message);
        }
        self.entries.deinit();
    }

    pub fn append(self: *FailureLog, source_path: []const u8, error_message: []const u8) !void {
        const path_copy = try self.allocator.dupe(u8, source_path);
        errdefer self.allocator.free(path_copy);

        const message_copy = try self.allocator.dupe(u8, error_message);
        errdefer self.allocator.free(message_copy);

        self.mutex.lock();
        defer self.mutex.unlock();

        try self.entries.append(.{
            .source_path = path_copy,
            .error_message = message_copy,
        });
    }

    pub fn printAll(self: *const FailureLog) void {
        for (self.entries.items) |failure| {
            std.debug.print("error: {s}: {s}\n", .{ failure.source_path, failure.error_message });
        }
    }
};

pub const ProgressSnapshot = struct {
    total: usize,
    done: usize,
    success: usize,
    skipped: usize,
    failed: usize,
};

pub const ProgressTracker = struct {
    mutex: std.Thread.Mutex = .{},
    total: usize,
    done: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    success: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    skipped: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    failed: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    quiet: bool,
    worker_count: usize,
    started_ns: i128,
    last_refresh_ns: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    use_std_progress: bool,

    root_node: std.Progress.Node,
    processed_node: std.Progress.Node,
    success_node: std.Progress.Node,
    skipped_node: std.Progress.Node,
    failed_node: std.Progress.Node,
    rate_node: std.Progress.Node,
    eta_node: std.Progress.Node,
    workers_node: std.Progress.Node,

    pub fn init(total: usize, quiet: bool, worker_count: usize) ProgressTracker {
        const started_ns = std.time.nanoTimestamp();
        const started_u64: u64 = if (started_ns > 0) @intCast(started_ns) else 0;

        const root = if (quiet)
            std.Progress.Node.none
        else
            std.Progress.start(.{
                .root_name = "xm_unpack",
                .estimated_total_items = total,
                .draw_buffer = &progress_draw_buffer,
                .refresh_rate_ns = 60 * std.time.ns_per_ms,
                .initial_delay_ns = 100 * std.time.ns_per_ms,
            });

        const processed = root.start("processed", total);
        const success = root.start("success", total);
        const skipped = root.start("skipped", total);
        const failed = root.start("failed", total);
        const rate = root.start("rate(/s)", 0);
        const eta = root.start("eta(s)", 0);
        const workers = root.start("workers", worker_count);
        workers.setCompletedItems(worker_count);

        return .{
            .total = total,
            .quiet = quiet,
            .worker_count = worker_count,
            .started_ns = started_ns,
            .last_refresh_ns = std.atomic.Value(u64).init(started_u64),
            .use_std_progress = root.index != .none,
            .root_node = root,
            .processed_node = processed,
            .success_node = success,
            .skipped_node = skipped,
            .failed_node = failed,
            .rate_node = rate,
            .eta_node = eta,
            .workers_node = workers,
        };
    }

    pub fn begin(self: *ProgressTracker) void {
        if (self.quiet or !self.use_std_progress) return;
        self.refreshDerivedNodesLocked();
    }

    pub fn onSuccessPath(self: *ProgressTracker, source_path: []const u8, target_path: []const u8) void {
        _ = self.done.fetchAdd(1, .monotonic);
        _ = self.success.fetchAdd(1, .monotonic);

        if (self.quiet) return;
        if (self.use_std_progress) {
            self.maybeRefreshDerivedNodes();
            return;
        }

        self.mutex.lock();
        defer self.mutex.unlock();
        std.debug.print("ok: {s} -> {s}\n", .{ source_path, target_path });
        self.printPlainStatusLineLocked();
    }

    pub fn onFailurePath(self: *ProgressTracker, source_path: []const u8, error_message: []const u8) void {
        _ = self.done.fetchAdd(1, .monotonic);
        _ = self.failed.fetchAdd(1, .monotonic);

        if (self.quiet) return;
        if (self.use_std_progress) {
            self.mutex.lock();
            defer self.mutex.unlock();
            self.refreshDerivedNodesLocked();
            std.Progress.setStatus(.failure_working);
            std.Progress.lockStdErr();
            defer std.Progress.unlockStdErr();
            std.debug.print("fail: {s}: {s}\n", .{ source_path, error_message });
            return;
        }

        self.mutex.lock();
        defer self.mutex.unlock();
        std.debug.print("fail: {s}: {s}\n", .{ source_path, error_message });
        self.printPlainStatusLineLocked();
    }

    pub fn onSkippedPath(self: *ProgressTracker, source_path: []const u8, reason: []const u8) void {
        _ = self.done.fetchAdd(1, .monotonic);
        _ = self.skipped.fetchAdd(1, .monotonic);

        if (self.quiet) return;
        if (self.use_std_progress) {
            self.mutex.lock();
            defer self.mutex.unlock();
            self.refreshDerivedNodesLocked();
            std.Progress.lockStdErr();
            defer std.Progress.unlockStdErr();
            std.debug.print("skip: {s}: {s}\n", .{ source_path, reason });
            return;
        }

        self.mutex.lock();
        defer self.mutex.unlock();
        std.debug.print("skip: {s}: {s}\n", .{ source_path, reason });
        self.printPlainStatusLineLocked();
    }

    pub fn finish(self: *ProgressTracker) void {
        if (self.quiet) return;

        self.mutex.lock();
        defer self.mutex.unlock();

        if (!self.use_std_progress) return;

        self.refreshDerivedNodesLocked();
        std.Progress.setStatus(if (self.failed.load(.acquire) > 0) .failure else .success);
        self.root_node.end();
    }

    pub fn snapshot(self: *ProgressTracker) ProgressSnapshot {
        return .{
            .total = self.total,
            .done = self.done.load(.acquire),
            .success = self.success.load(.acquire),
            .skipped = self.skipped.load(.acquire),
            .failed = self.failed.load(.acquire),
        };
    }

    fn printPlainStatusLineLocked(self: *ProgressTracker) void {
        const done = self.done.load(.monotonic);
        const success = self.success.load(.monotonic);
        const skipped = self.skipped.load(.monotonic);
        const failed = self.failed.load(.monotonic);
        std.debug.print(
            "progress: {d}/{d} success={d} skip={d} fail={d}\n",
            .{ done, self.total, success, skipped, failed },
        );
    }

    fn refreshDerivedNodesLocked(self: *ProgressTracker) void {
        const done = self.done.load(.acquire);
        const success = self.success.load(.acquire);
        const skipped = self.skipped.load(.acquire);
        const failed = self.failed.load(.acquire);

        self.root_node.setCompletedItems(done);
        self.processed_node.setCompletedItems(done);
        self.success_node.setCompletedItems(success);
        self.skipped_node.setCompletedItems(skipped);
        self.failed_node.setCompletedItems(failed);
        self.workers_node.setCompletedItems(self.worker_count);

        const now_ns = std.time.nanoTimestamp();
        const elapsed_i128 = now_ns - self.started_ns;
        const elapsed_ns: u128 = if (elapsed_i128 > 0) @intCast(elapsed_i128) else 1;

        const rate: usize = if (done == 0)
            0
        else
            @intCast((@as(u128, done) * @as(u128, std.time.ns_per_s)) / elapsed_ns);
        self.rate_node.setCompletedItems(rate);

        const eta: usize = if (done == 0 or done >= self.total)
            0
        else
            @intCast((@as(u128, self.total - done) * elapsed_ns) /
                @as(u128, done) /
                @as(u128, std.time.ns_per_s));
        self.eta_node.setCompletedItems(eta);
    }

    fn maybeRefreshDerivedNodes(self: *ProgressTracker) void {
        const done = self.done.load(.monotonic);
        if (done >= self.total) {
            self.mutex.lock();
            defer self.mutex.unlock();
            self.refreshDerivedNodesLocked();
            return;
        }

        const now_ns = std.time.nanoTimestamp();
        const now: u64 = if (now_ns > 0) @intCast(now_ns) else 0;
        const last = self.last_refresh_ns.load(.monotonic);
        if ((now -| last) < DERIVED_REFRESH_INTERVAL_NS) return;
        if (self.last_refresh_ns.cmpxchgWeak(last, now, .monotonic, .monotonic) != null) return;

        self.mutex.lock();
        defer self.mutex.unlock();
        self.refreshDerivedNodesLocked();
    }
};
