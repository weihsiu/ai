const std = @import("std");
const builtin = @import("builtin");
const config_mod = @import("config.zig");
const llm = @import("llm.zig");
const history_mod = @import("history.zig");
const readline = @import("readline.zig");

pub fn run(allocator: std.mem.Allocator, description: []const u8) !void {
    var stderr_buf: [1024]u8 = undefined;
    var stderr_writer = std.fs.File.stderr().writer(&stderr_buf);
    const stderr = &stderr_writer.interface;

    var stdout_buf: [4096]u8 = undefined;
    var stdout_writer = std.fs.File.stdout().writer(&stdout_buf);
    const stdout = &stdout_writer.interface;

    const cfg = config_mod.load(allocator) catch |err| switch (err) {
        error.NoHomeDir => {
            try stderr.print("error: could not determine home directory\n", .{});
            try stderr_writer.interface.flush();
            std.process.exit(1);
        },
        error.UnknownProvider => std.process.exit(1),
        else => return err,
    };
    defer cfg.deinit(allocator);

    if (cfg.provider != .ollama and cfg.api_key == null) {
        const path = try config_mod.configPath(allocator);
        defer allocator.free(path);
        try stderr.print(
            "error: no API key found for {s}\n" ++
                "  Set {?s} or add \"api_key\" to:\n  {s}\n",
            .{ @tagName(cfg.provider), cfg.provider.envKeyName(), path },
        );
        try stderr_writer.interface.flush();
        std.process.exit(1);
    }

    // Save to history regardless of what happens next; ignore failures.
    history_mod.append(allocator, description, cfg.history_size) catch {};

    const system_prompt = try llm.buildSystemPrompt(allocator);
    defer allocator.free(system_prompt);

    var provider = try llm.fromConfig(cfg);
    const iface = provider.llm();

    var prompt: []u8 = try allocator.dupe(u8, description);
    defer allocator.free(prompt);

    while (true) {
        const raw = try callWithSpinner(allocator, iface, system_prompt, prompt);
        defer allocator.free(raw);
        const command = std.mem.trim(u8, raw, " \t\r\n");

        try stdout.print("\n  {s}\n\n[r]un  [a]bort  [c]opy  ", .{command});
        try stdout_writer.interface.flush();

        switch (try waitForKey(&.{ 'r', 'a', 'c' })) {
            'r' => {
                try stdout.print("\n\n", .{});
                try stdout_writer.interface.flush();
            },
            'a' => {
                try stdout.print("\nAborted.\n", .{});
                try stdout_writer.interface.flush();
                return;
            },
            'c' => {
                if (copyToClipboard(allocator, command)) {
                    try stdout.print("\nCopied.\n", .{});
                } else |_| {
                    try stdout.print("\nCopy failed.\n", .{});
                }
                try stdout_writer.interface.flush();
                return;
            },
            else => unreachable,
        }

        const result = try executeAndCapture(allocator, command);
        defer allocator.free(result.output);

        if (result.exit_code == 0) break;

        try stdout.print("\nFailed (exit {d}). Fix it? [y/n]  ", .{result.exit_code});
        try stdout_writer.interface.flush();

        if ((try waitForKey(&.{ 'y', 'n' })) != 'y') {
            try stdout.print("\n", .{});
            try stdout_writer.interface.flush();
            break;
        }

        try stdout.print("\n", .{});
        try stdout_writer.interface.flush();

        const new_prompt = try std.fmt.allocPrint(
            allocator,
            "Goal: {s}\n" ++
                "Previous command `{s}` failed with exit code {d}:\n{s}\n" ++
                "Suggest a corrected command.",
            .{ description, command, result.exit_code, result.output },
        );
        allocator.free(prompt);
        prompt = new_prompt;
    }
}

pub fn runInteractive(allocator: std.mem.Allocator) !void {
    const entries = history_mod.load(allocator) catch try allocator.alloc([]u8, 0);
    defer history_mod.freeEntries(allocator, entries);

    const description = (try readline.readLine(allocator, entries)) orelse return;
    defer allocator.free(description);

    try run(allocator, description);
}

// ---------------------------------------------------------------------------
// Spinner
// ---------------------------------------------------------------------------

const spinner_frames = [_][]const u8{ "⣾", "⣽", "⣻", "⢿", "⡿", "⣟", "⣯", "⣷" };

fn spinnerThread(stop: *std.atomic.Value(bool)) void {
    const stderr = std.fs.File.stderr();
    var i: usize = 0;
    while (!stop.load(.acquire)) {
        stderr.writeAll("\r") catch {};
        stderr.writeAll(spinner_frames[i % spinner_frames.len]) catch {};
        stderr.writeAll(" Thinking...") catch {};
        i +%= 1;
        std.Thread.sleep(80 * std.time.ns_per_ms);
    }
    stderr.writeAll("\r\x1b[2K") catch {};
}

fn callWithSpinner(
    allocator: std.mem.Allocator,
    iface: llm.LLM,
    system_prompt: []const u8,
    prompt: []const u8,
) ![]u8 {
    var stop = std.atomic.Value(bool).init(false);
    const thread = try std.Thread.spawn(.{}, spinnerThread, .{&stop});
    const result = iface.complete(allocator, system_prompt, prompt);
    stop.store(true, .release);
    thread.join();
    return result;
}

// ---------------------------------------------------------------------------
// Key input — raw mode via native OS APIs, restored immediately after each read
// ---------------------------------------------------------------------------

fn readKey() !u8 {
    if (comptime builtin.os.tag == .windows) {
        return readKeyWindows();
    } else {
        return readKeyPosix();
    }
}

fn readKeyPosix() !u8 {
    const fd = std.posix.STDIN_FILENO;
    const orig = try std.posix.tcgetattr(fd);
    var raw = orig;
    raw.lflag.ICANON = false;
    raw.lflag.ECHO = false;
    raw.cc[@intFromEnum(std.posix.V.MIN)] = 1;
    raw.cc[@intFromEnum(std.posix.V.TIME)] = 0;
    try std.posix.tcsetattr(fd, .NOW, raw);
    defer std.posix.tcsetattr(fd, .NOW, orig) catch {};
    var buf: [1]u8 = undefined;
    _ = try std.fs.File.stdin().read(&buf);
    return std.ascii.toLower(buf[0]);
}

fn readKeyWindows() !u8 {
    const windows = std.os.windows;
    const handle = windows.GetStdHandle(windows.STD_INPUT_HANDLE) catch return error.NoStdin;
    var orig_mode: windows.DWORD = undefined;
    if (windows.kernel32.GetConsoleMode(handle, &orig_mode) == 0) return error.GetConsoleModeError;
    const raw_mode = orig_mode & ~@as(windows.DWORD, windows.ENABLE_LINE_INPUT | windows.ENABLE_ECHO_INPUT);
    if (windows.kernel32.SetConsoleMode(handle, raw_mode) == 0) return error.SetConsoleModeError;
    defer _ = windows.kernel32.SetConsoleMode(handle, orig_mode);
    var buf: [1]u8 = undefined;
    _ = try std.fs.File.stdin().read(&buf);
    return std.ascii.toLower(buf[0]);
}

fn waitForKey(valid: []const u8) !u8 {
    while (true) {
        const k = try readKey();
        for (valid) |v| if (k == v) return k;
    }
}

// ---------------------------------------------------------------------------
// Clipboard
// ---------------------------------------------------------------------------

fn copyToClipboard(allocator: std.mem.Allocator, text: []const u8) !void {
    const argv: []const []const u8 = switch (comptime builtin.os.tag) {
        .macos => &.{"pbcopy"},
        .windows => &.{"clip"},
        else => if (std.posix.getenv("WAYLAND_DISPLAY") != null)
            &.{"wl-copy"}
        else
            &.{ "xclip", "-selection", "clipboard" },
    };

    var child = std.process.Child.init(argv, allocator);
    child.stdin_behavior = .Pipe;
    child.stdout_behavior = .Ignore;
    child.stderr_behavior = .Ignore;
    try child.spawn();
    try child.stdin.?.writeAll(text);
    child.stdin.?.close();
    child.stdin = null;
    _ = try child.wait();
}

// ---------------------------------------------------------------------------
// Execute and capture
// ---------------------------------------------------------------------------

const ExecResult = struct { exit_code: u32, output: []u8 };

fn executeAndCapture(allocator: std.mem.Allocator, command: []const u8) !ExecResult {
    const wrapped = try std.fmt.allocPrint(allocator, "( {s} ) 2>&1", .{command});
    defer allocator.free(wrapped);

    var child = std.process.Child.init(&.{ "sh", "-c", wrapped }, allocator);
    child.stdin_behavior = .Inherit;
    child.stdout_behavior = .Pipe;
    child.stderr_behavior = .Inherit;
    try child.spawn();

    var capture: std.ArrayList(u8) = .empty;
    errdefer capture.deinit(allocator);

    const stdout_file = std.fs.File.stdout();
    var buf: [4096]u8 = undefined;
    while (true) {
        const n = child.stdout.?.read(&buf) catch break;
        if (n == 0) break;
        try stdout_file.writeAll(buf[0..n]);
        if (capture.items.len < 8192)
            try capture.appendSlice(allocator, buf[0..n]);
    }

    const term = try child.wait();
    const exit_code: u32 = switch (term) {
        .Exited => |code| code,
        else => 1,
    };

    return .{ .exit_code = exit_code, .output = try capture.toOwnedSlice(allocator) };
}
