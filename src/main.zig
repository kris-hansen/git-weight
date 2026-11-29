const std = @import("std");
const args_mod = @import("cli/args.zig");
const output = @import("cli/output.zig");
const json = @import("cli/json.zig");
const progress = @import("cli/progress.zig");
const repository = @import("git/repository.zig");
const refs_mod = @import("git/refs.zig");
const revision = @import("git/revision.zig");
const objects = @import("analysis/objects.zig");
const paths = @import("analysis/paths.zig");
const largest = @import("analysis/largest.zig");
const summary = @import("analysis/summary.zig");
const packs = @import("analysis/packs.zig");
const reachability = @import("analysis/reachability.zig");
const refs_analysis = @import("analysis/refs.zig");
const explain_mod = @import("analysis/explain.zig");
const changed_mod = @import("analysis/changed.zig");
const check_mod = @import("analysis/check.zig");
const scan_mod = @import("analysis/scan.zig");
const dupes_mod = @import("analysis/dupes.zig");
const growth_mod = @import("analysis/growth.zig");
const pr_mod = @import("analysis/pr.zig");
const repo_complexity = @import("analysis/repo_complexity.zig");

const ExitCode = u8;
pub const exit_success: ExitCode = 0;
pub const exit_general: ExitCode = 1;
pub const exit_invalid_args: ExitCode = 2;
pub const exit_not_found: ExitCode = 3;
pub const exit_unsupported: ExitCode = 4;
pub const exit_corrupt: ExitCode = 5;
pub const exit_threshold: ExitCode = 6;

/// Phase timer for `--verbose`: each mark prints the delta since the
/// previous mark and the cumulative total.
const Timer = struct {
    io: std.Io,
    errw: *std.Io.Writer,
    start: std.Io.Timestamp,
    last: std.Io.Timestamp,
    enabled: bool,

    fn init(io: std.Io, errw: *std.Io.Writer, enabled: bool) Timer {
        const now = std.Io.Timestamp.now(io, .awake);
        return .{ .io = io, .errw = errw, .start = now, .last = now, .enabled = enabled };
    }

    fn mark(self: *Timer, comptime fmt: []const u8, args: anytype) void {
        if (!self.enabled) return;
        const now = std.Io.Timestamp.now(self.io, .awake);
        const delta = self.last.durationTo(now).toMilliseconds();
        const total = self.start.durationTo(now).toMilliseconds();
        self.last = now;
        self.errw.print("verbose: " ++ fmt ++ " {d} ms (total {d} ms)\n", args ++ .{ delta, total }) catch {};
    }
};

comptime {
    // Reference all modules so `zig build test` compiles and runs their tests.
    _ = @import("cli/args.zig");
    _ = @import("cli/output.zig");
    _ = @import("cli/json.zig");
    _ = @import("cli/progress.zig");
    _ = @import("git/repository.zig");
    _ = @import("git/refs.zig");
    _ = @import("git/revision.zig");
    _ = @import("git/object_id.zig");
    _ = @import("git/object.zig");
    _ = @import("git/loose.zig");
    _ = @import("git/pack/index.zig");
    _ = @import("git/pack/pack.zig");
    _ = @import("git/pack/delta.zig");
    _ = @import("git/commit.zig");
    _ = @import("git/commit_graph.zig");
    _ = @import("git/tree.zig");
    _ = @import("git/tag.zig");
    _ = @import("analysis/summary.zig");
    _ = @import("analysis/largest.zig");
    _ = @import("analysis/paths.zig");
    _ = @import("analysis/objects.zig");
    _ = @import("analysis/packs.zig");
    _ = @import("analysis/reachability.zig");
    _ = @import("analysis/refs.zig");
    _ = @import("analysis/explain.zig");
    _ = @import("analysis/changed.zig");
    _ = @import("analysis/check.zig");
    _ = @import("analysis/scan.zig");
    _ = @import("analysis/dupes.zig");
    _ = @import("analysis/growth.zig");
    _ = @import("analysis/pr.zig");
    _ = @import("analysis/repo_complexity.zig");
    _ = @import("platform/mmap.zig");
    _ = @import("platform/filesystem.zig");
}

pub fn main(init: std.process.Init) !void {
    var stdout_buffer: [8192]u8 = undefined;
    var stdout_writer = std.Io.File.stdout().writer(init.io, &stdout_buffer);
    const w = &stdout_writer.interface;

    var stderr_buffer: [4096]u8 = undefined;
    var stderr_writer = std.Io.File.stderr().writer(init.io, &stderr_buffer);
    const errw = &stderr_writer.interface;

    var flushed = false;
    defer if (!flushed) w.flush() catch {};

    const allocator = init.arena.allocator();
    const argv = try init.minimal.args.toSlice(allocator);

    const opts = args_mod.parse(argv[1..]) catch {
        try errw.writeAll("error: invalid arguments\n\n");
        try errw.writeAll(args_mod.usage_text);
        try errw.flush();
        flushed = true;
        std.process.exit(exit_invalid_args);
    };

    if (opts.help) {
        try w.writeAll(args_mod.usage_text);
        try w.flush();
        flushed = true;
        return;
    }
    if (opts.version) {
        try w.print("git-weight {s}\n", .{args_mod.version_string});
        try w.flush();
        flushed = true;
        return;
    }

    // Dot heartbeat for a bare `git-weight` run. It writes straight to the
    // stderr file (not through `errw`), and `run` stops it before emitting
    // any output, so nothing else touches stderr while it is live.
    var hb_buffer: [16]u8 = undefined;
    var hb_writer = std.Io.File.stderr().writerStreaming(init.io, &hb_buffer);
    var heartbeat: progress.Heartbeat = .{ .io = init.io, .out = &hb_writer.interface };
    defer heartbeat.finish();
    const stderr_tty = std.Io.File.stderr().isTty(init.io) catch false;
    const show_progress = progress.shouldShow(argv.len - 1, stderr_tty);
    if (show_progress) heartbeat.start();

    const git_dir_env = init.environ_map.get("GIT_DIR");
    const work_tree_env = init.environ_map.get("GIT_WORK_TREE");

    const code = run(init.io, allocator, w, errw, &opts, if (show_progress) &heartbeat else null, git_dir_env, work_tree_env);
    try w.flush();
    try errw.flush();
    flushed = true;
    if (code != exit_success) std.process.exit(code);
}

fn run(io: std.Io, allocator: std.mem.Allocator, w: *std.Io.Writer, errw: *std.Io.Writer, opts: *const args_mod.Options, heartbeat: ?*progress.Heartbeat, git_dir_env: ?[]const u8, work_tree_env: ?[]const u8) ExitCode {
    // Every return path ends the heartbeat line before main flushes output
    // or error text.
    defer if (heartbeat) |hb| hb.finish();
    var timer = Timer.init(io, errw, opts.verbose);

    var repo = resolveRepo: {
        // An explicit --repo/positional path is a location to discover from;
        // it takes precedence and ignores GIT_DIR, like `git -C <path>`.
        if (opts.repo_path) |p| {
            break :resolveRepo repository.discover(allocator, p) catch |err| switch (err) {
                error.OutOfMemory => return fail(errw, exit_general, "error: out of memory"),
                else => {
                    errw.print("error: no Git repository found at '{s}'\n", .{p}) catch {};
                    return exit_not_found;
                },
            };
        }
        // No explicit path: honor GIT_DIR / GIT_WORK_TREE as `git` does, then
        // fall back to walking up from the working directory.
        if (repository.fromEnv(allocator, git_dir_env, work_tree_env)) |maybe| {
            if (maybe) |r| break :resolveRepo r;
        } else |err| switch (err) {
            error.OutOfMemory => return fail(errw, exit_general, "error: out of memory"),
            else => {
                errw.writeAll("error: GIT_DIR is set but does not point to a Git repository\n") catch {};
                return exit_not_found;
            },
        }
        break :resolveRepo repository.discover(allocator, ".") catch |err| switch (err) {
            error.OutOfMemory => return fail(errw, exit_general, "error: out of memory"),
            else => {
                errw.writeAll("error: not inside a Git repository\n") catch {};
                errw.writeAll("hint: run git-weight inside a Git working tree, pass --repo <path>, or set GIT_DIR to the repository's git directory\n") catch {};
                return exit_not_found;
            },
        };
    };

    var store = objects.ObjectStore.open(allocator, &repo) catch |err| switch (err) {
        error.OutOfMemory, error.SystemResources => return fail(errw, exit_general, "error: out of memory"),
        error.UnsupportedFormat => return fail(errw, exit_unsupported, "error: unsupported Git format"),
        error.CorruptRepository => {
            if (opts.verbose) errw.print("error: corrupt repository ({s})\n", .{@errorName(err)}) catch {};
            return fail(errw, exit_corrupt, "error: corrupt repository");
        },
        error.Unexpected => return fail(errw, exit_general, "error: failed to read object database"),
    };

    var refs = refs_mod.readAll(allocator, &repo) catch {
        return fail(errw, exit_general, "error: failed to read refs");
    };

    // `changed` resolves only a handful of objects; every other command
    // enumerates the object database, so build the full index up front.
    if (opts.command != .changed and opts.command != .pr and opts.command != .complexity) {
        store.ensureIndexed() catch |err| switch (err) {
            error.OutOfMemory, error.SystemResources => return fail(errw, exit_general, "error: out of memory"),
            error.UnsupportedFormat => return fail(errw, exit_unsupported, "error: unsupported Git format"),
            error.CorruptRepository => return fail(errw, exit_corrupt, "error: corrupt repository"),
            else => return fail(errw, exit_general, "error: failed to read object database"),
        };
    }

    store.threads = opts.threads orelse (std.Thread.getCpuCount() catch 1);

    if (store.indexed) {
        timer.mark("open: {d} objects, {d} refs in", .{ store.objectCount(), refs.refs.items.len });
    } else {
        timer.mark("open: lazy index, {d} refs in", .{refs.refs.items.len});
    }

    switch (opts.command) {
        .complexity => {
            const name = opts.rev_ref orelse "HEAD";
            const commit = revision.resolve(&store, &refs, name, allocator) catch return fail(errw, exit_invalid_args, "error: cannot resolve snapshot revision");
            var report = repo_complexity.build(&store, std.heap.page_allocator, name, commit) catch |err| return reportAnalysisError(errw, err);
            if (opts.base_ref) |base_name| {
                const base_commit = revision.resolve(&store, &refs, base_name, allocator) catch return fail(errw, exit_invalid_args, "error: cannot resolve comparison base revision");
                const base = repo_complexity.build(&store, std.heap.page_allocator, base_name, base_commit) catch |err| return reportAnalysisError(errw, err);
                report.comparison = .{
                    .base_revision = base_name,
                    .base_commit = base_commit,
                    .base_points = base.metrics.total_points,
                    .delta_points = @as(i128, @intCast(report.metrics.total_points)) - @as(i128, @intCast(base.metrics.total_points)),
                };
            }
            if (opts.json) {
                var jw: json.JsonWriter = .{ .w = w, .compact = true };
                json.printRepoComplexity(&jw, &report) catch return exit_general;
                w.writeByte('\n') catch return exit_general;
            } else {
                output.printRepoComplexity(w, &report) catch return exit_general;
            }
        },
        .pr => {
            if (opts.input_file) |input_file| {
                const data = std.Io.Dir.cwd().readFileAlloc(io, input_file, allocator, std.Io.Limit.limited(32 * 1024 * 1024)) catch return fail(errw, exit_general, "error: cannot read PR input file");
                defer allocator.free(data);
                var lines = std.mem.splitScalar(u8, data, '\n');
                var line_number: usize = 0;
                var over_limit = false;
                while (lines.next()) |raw_line| {
                    line_number += 1;
                    const line = std.mem.trim(u8, raw_line, "\r ");
                    if (line.len == 0 or line[0] == '#') continue;
                    var cols = std.mem.splitScalar(u8, line, '\t');
                    const id = cols.next() orelse unreachable;
                    const merged_at = cols.next() orelse return fail(errw, exit_invalid_args, "error: PR input needs five tab-separated columns");
                    const stage = cols.next() orelse return fail(errw, exit_invalid_args, "error: PR input needs five tab-separated columns");
                    const base_name = cols.next() orelse return fail(errw, exit_invalid_args, "error: PR input needs five tab-separated columns");
                    const to_name = cols.next() orelse return fail(errw, exit_invalid_args, "error: PR input needs five tab-separated columns");
                    if (cols.next() != null or id.len == 0 or merged_at.len == 0 or base_name.len == 0 or to_name.len == 0) return fail(errw, exit_invalid_args, "error: invalid PR input record");
                    if (line_number == 1 and std.mem.eql(u8, id, "pr_id")) continue;
                    if (!std.mem.eql(u8, stage, "pre") and !std.mem.eql(u8, stage, "post")) return fail(errw, exit_invalid_args, "error: PR stage must be pre or post");
                    const base_commit = revision.resolve(&store, &refs, base_name, allocator) catch return fail(errw, exit_invalid_args, "error: cannot resolve PR input base revision");
                    const to_commit = revision.resolve(&store, &refs, to_name, allocator) catch return fail(errw, exit_invalid_args, "error: cannot resolve PR input target revision");
                    var report = pr_mod.build(&store, std.heap.page_allocator, base_name, base_commit, to_name, to_commit) catch |err| return reportAnalysisError(errw, err);
                    defer report.deinit(std.heap.page_allocator);
                    report.id = id;
                    report.merged_at = merged_at;
                    report.stage = stage;
                    var jw: json.JsonWriter = .{ .w = w, .compact = true };
                    json.printPr(&jw, &report) catch return exit_general;
                    w.writeByte('\n') catch return exit_general;
                    if (opts.max_points) |limit| if (report.total_points > limit) {
                        over_limit = true;
                    };
                }
                if (over_limit) return exit_threshold;
            } else {
                // Prefer the fetched target branch, then a local main branch.
                const base_name: []const u8 = opts.base_ref orelse blk: {
                    if (revision.resolve(&store, &refs, "origin/main", allocator)) |_| break :blk "origin/main" else |_| {}
                    break :blk "main";
                };
                const to_name = opts.to_ref orelse "HEAD";
                const base_commit = revision.resolve(&store, &refs, base_name, allocator) catch return fail(errw, exit_invalid_args, "error: cannot resolve base revision");
                const to_commit = revision.resolve(&store, &refs, to_name, allocator) catch return fail(errw, exit_invalid_args, "error: cannot resolve target revision");
                var report = pr_mod.build(&store, std.heap.page_allocator, base_name, base_commit, to_name, to_commit) catch |err| return reportAnalysisError(errw, err);
                defer report.deinit(std.heap.page_allocator);
                if (opts.json) {
                    var jw: json.JsonWriter = .{ .w = w, .compact = true };
                    json.printPr(&jw, &report) catch return exit_general;
                    w.writeByte('\n') catch return exit_general;
                } else {
                    output.printPr(w, &report) catch return exit_general;
                }
                if (opts.max_points) |limit| if (report.total_points > limit) return exit_threshold;
            }
        },
        .summary => {
            const s = summary.build(allocator, &repo, &store, &refs) catch |err| {
                return reportAnalysisError(errw, err);
            };
            timer.mark("analysis: summary in", .{});
            if (heartbeat) |hb| hb.finish();
            if (opts.json) {
                var jw: json.JsonWriter = .{ .w = w };
                json.printSummary(&jw, &s) catch return exit_general;
            } else {
                output.printSummary(w, &s) catch return exit_general;
            }
        },
        .largest => {
            var filter: largest.Filter = .all;
            if (opts.current_only) filter = .current_only;
            if (opts.historical_only) filter = .historical_only;

            var path_map = paths.compute(&store, &refs, allocator) catch {
                return fail(errw, exit_general, "error: failed to resolve paths");
            };
            timer.mark("paths: {d} blob paths in", .{path_map.paths.count()});
            const scan_r = scan_mod.fullScan(&store, &path_map, null, opts.limit, opts.min_size, filter, allocator) catch {
                return fail(errw, exit_general, "error: failed to analyze blobs");
            };
            const entries = scan_r.top;
            timer.mark("analysis: largest in", .{});
            if (opts.json) {
                var jw: json.JsonWriter = .{ .w = w };
                json.printLargest(&jw, entries) catch return exit_general;
            } else {
                output.printLargest(w, entries) catch return exit_general;
            }
        },
        .objects => {
            const r = scan_mod.fullScan(&store, null, null, 0, 0, .all, allocator) catch {
                return fail(errw, exit_general, "error: failed to analyze objects");
            };
            timer.mark("analysis: objects in", .{});
            if (opts.json) {
                var jw: json.JsonWriter = .{ .w = w };
                json.printObjects(&jw, &r.stats) catch return exit_general;
            } else {
                output.printObjects(w, &r.stats) catch return exit_general;
            }
        },
        .packs => {
            const list = packs.analyzePacks(&store, allocator) catch {
                return fail(errw, exit_general, "error: failed to analyze packs");
            };
            const pack_summary = packs.buildSummary(list, allocator) catch {
                return fail(errw, exit_general, "error: failed to analyze packs");
            };
            timer.mark("analysis: packs in", .{});
            if (opts.json) {
                var jw: json.JsonWriter = .{ .w = w };
                json.printPacks(&jw, list, &pack_summary) catch return exit_general;
            } else {
                output.printPacks(w, list, &pack_summary) catch return exit_general;
            }
        },
        .@"unreachable" => {
            var path_map = paths.compute(&store, &refs, allocator) catch {
                return fail(errw, exit_general, "error: failed to resolve paths");
            };
            defer path_map.deinit();
            timer.mark("paths: {d} blob paths in", .{path_map.paths.count()});
            var view: scan_mod.ReachableView = .{ .map = &path_map };
            // The paths walk records only the tip object of refs that target
            // a tree or blob (directly or via an annotated tag); walk those
            // fully so their entries stay reachable.
            var extra: ?reachability.Reachable = null;
            defer if (extra) |*e| e.deinit();
            for (refs.refs.items) |r| {
                if (paths.peelToCommit(&store, &r.target, 0) != null) continue;
                if (extra == null) extra = reachability.copyReachable(allocator, &path_map.reachable) catch {
                    return fail(errw, exit_general, "error: out of memory");
                };
                var sub = reachability.computeFromTips(&store, &.{r.target}, allocator) catch |err| {
                    return reportAnalysisError(errw, err);
                };
                defer sub.deinit();
                var sit = sub.set.keyIterator();
                while (sit.next()) |k| {
                    extra.?.set.put(allocator, k.*, {}) catch {
                        return fail(errw, exit_general, "error: out of memory");
                    };
                }
            }
            if (extra) |*e| view = .{ .set = e };
            const scan_r = scan_mod.fullScan(&store, null, view, 0, 0, .all, allocator) catch |err| {
                return reportAnalysisError(errw, err);
            };
            var stats = scan_r.unreachable_stats;
            timer.mark("analysis: unreachable in", .{});
            if (opts.json) {
                var jw: json.JsonWriter = .{ .w = w };
                json.printUnreachable(&jw, &stats) catch return exit_general;
            } else {
                output.printUnreachable(w, &stats) catch return exit_general;
            }
        },
        .refs => {
            const weights = refs_analysis.uniqueWeights(&store, &refs, allocator, opts.limit) catch |err| {
                return reportAnalysisError(errw, err);
            };
            timer.mark("analysis: refs in", .{});
            if (opts.json) {
                var jw: json.JsonWriter = .{ .w = w };
                json.printRefs(&jw, weights) catch return exit_general;
            } else {
                output.printRefs(w, weights) catch return exit_general;
            }
        },
        .dupes => {
            var path_map = paths.compute(&store, &refs, allocator) catch {
                return fail(errw, exit_general, "error: failed to resolve paths");
            };
            defer path_map.deinit();
            timer.mark("paths: {d} blob paths in", .{path_map.paths.count()});
            var filter: largest.Filter = .all;
            if (opts.current_only) filter = .current_only;
            if (opts.historical_only) filter = .historical_only;
            var report = dupes_mod.build(&store, &path_map, &refs, allocator, opts.limit, opts.min_size, filter) catch |err| {
                return reportAnalysisError(errw, err);
            };
            defer report.deinit(allocator);
            timer.mark("analysis: dupes in", .{});
            if (opts.json) {
                var jw: json.JsonWriter = .{ .w = w };
                json.printDupes(&jw, &report) catch return exit_general;
            } else {
                output.printDupes(w, &report) catch return exit_general;
            }
        },
        .growth => {
            var report = growth_mod.build(&store, &refs, allocator, opts.months) catch |err| {
                return reportAnalysisError(errw, err);
            };
            defer report.deinit(allocator);
            timer.mark("analysis: growth in", .{});
            if (opts.json) {
                var jw: json.JsonWriter = .{ .w = w };
                json.printGrowth(&jw, &report) catch return exit_general;
            } else {
                output.printGrowth(w, &report) catch return exit_general;
            }
        },
        .explain => {
            const target = opts.explain_target orelse {
                return fail(errw, exit_invalid_args, "error: explain requires a path or object id");
            };
            var path_map = paths.compute(&store, &refs, allocator) catch {
                return fail(errw, exit_general, "error: failed to resolve paths");
            };
            defer path_map.deinit();
            timer.mark("paths: {d} blob paths in", .{path_map.paths.count()});
            const resolved = explain_mod.resolveTarget(&store, &path_map, target) catch |err| switch (err) {
                error.NotFound => {
                    errw.print("error: path not found in repository history: {s}\n", .{target}) catch {};
                    return exit_general;
                },
                error.OutOfMemory => return fail(errw, exit_general, "error: out of memory"),
                else => return reportAnalysisError(errw, err),
            };
            const id = switch (resolved) {
                .object => |oid| oid,
                .ambiguous_prefix => |n| {
                    errw.print("error: ambiguous object prefix '{s}' ({d} matches)\n", .{ target, n }) catch {};
                    return exit_invalid_args;
                },
            };
            timer.mark("resolve: target in", .{});
            var report = explain_mod.build(&store, &refs, &path_map, id, allocator) catch |err| {
                return reportAnalysisError(errw, err);
            };
            defer report.deinit(allocator);
            timer.mark("analysis: explain in", .{});
            if (opts.json) {
                var jw: json.JsonWriter = .{ .w = w };
                json.printExplain(&jw, target, &report) catch return exit_general;
            } else {
                output.printExplain(w, &report) catch return exit_general;
            }
        },
        .changed => {
            const path = opts.changed_path orelse {
                return fail(errw, exit_invalid_args, "error: changed requires a path");
            };
            const base_name = opts.base_ref orelse "HEAD~1";
            const to_name = opts.to_ref orelse "HEAD";
            const base_commit = revision.resolve(&store, &refs, base_name, allocator) catch |err| switch (err) {
                error.OutOfMemory => return fail(errw, exit_general, "error: out of memory"),
                else => {
                    errw.print("error: cannot resolve revision: {s}\n", .{base_name}) catch {};
                    return exit_invalid_args;
                },
            };
            const to_commit = revision.resolve(&store, &refs, to_name, allocator) catch |err| switch (err) {
                error.OutOfMemory => return fail(errw, exit_general, "error: out of memory"),
                else => {
                    errw.print("error: cannot resolve revision: {s}\n", .{to_name}) catch {};
                    return exit_invalid_args;
                },
            };
            timer.mark("resolve: revisions in", .{});
            const report = changed_mod.compare(&store, path, base_name, base_commit, to_name, to_commit, allocator) catch |err| switch (err) {
                error.PathNotFound => {
                    errw.print("error: path not found in either revision: {s}\n", .{path}) catch {};
                    return exit_general;
                },
                error.OutOfMemory => return fail(errw, exit_general, "error: out of memory"),
                else => return reportAnalysisError(errw, err),
            };
            timer.mark("analysis: changed in", .{});
            if (opts.json) {
                var jw: json.JsonWriter = .{ .w = w };
                json.printChanged(&jw, &report) catch return exit_general;
            } else {
                output.printChanged(w, &report) catch return exit_general;
            }
            if (opts.exit_code) return if (report.changed) exit_general else exit_success;
        },
        .check => {
            const s = summary.build(allocator, &repo, &store, &refs) catch |err| {
                return reportAnalysisError(errw, err);
            };
            timer.mark("analysis: summary in", .{});
            var growth_latest: ?u64 = null;
            if (opts.max_growth != null) {
                const g = growth_mod.build(&store, &refs, allocator, null) catch |err| {
                    return reportAnalysisError(errw, err);
                };
                growth_latest = if (g.buckets.len > 0) g.buckets[g.buckets.len - 1].introduced_bytes else 0;
                timer.mark("analysis: growth in", .{});
            }
            const check = check_mod.build(allocator, &s, opts.max_size, opts.max_historical, opts.max_unreachable, opts.max_blob, opts.max_growth, growth_latest) catch {
                return fail(errw, exit_general, "error: out of memory");
            };
            if (opts.json) {
                var jw: json.JsonWriter = .{ .w = w };
                json.printCheck(&jw, &s, &check) catch return exit_general;
            } else {
                output.printCheck(w, &check) catch return exit_general;
            }
            if (!check.allOk()) return exit_threshold;
        },
    }

    if (opts.verbose) {
        const ru = std.posix.getrusage(0);
        errw.print("verbose: peak RSS {d} KB\n", .{@divTrunc(ru.maxrss, 1024)}) catch {};
    }
    return exit_success;
}

fn fail(errw: *std.Io.Writer, code: ExitCode, msg: []const u8) ExitCode {
    errw.print("{s}\n", .{msg}) catch {};
    return code;
}

fn reportAnalysisError(errw: *std.Io.Writer, err: anyerror) ExitCode {
    return switch (err) {
        error.OutOfMemory, error.SystemResources => fail(errw, exit_general, "error: out of memory"),
        error.CorruptRepository => fail(errw, exit_corrupt, "error: corrupt repository"),
        error.UnsupportedFormat => fail(errw, exit_unsupported, "error: unsupported Git format"),
        else => fail(errw, exit_general, "error: analysis failed"),
    };
}
