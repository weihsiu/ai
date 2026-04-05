const std = @import("std");
const builtin = @import("builtin");

/// Interactive line reader with history navigation (Up/Down), cursor movement,
/// and basic editing. Returns an owned slice (caller must free) or null on
/// abort (Ctrl-C / Ctrl-D / lone ESC) or empty input.
pub fn readLine(allocator: std.mem.Allocator, history: [][]u8) !?[]u8 {
    if (comptime builtin.os.tag == .windows) {
        return readLineWindows(allocator, history);
    } else {
        return readLinePosix(allocator, history);
    }
}

// ---------------------------------------------------------------------------
// Shared key type
// ---------------------------------------------------------------------------

const Key = union(enum) {
    char: u8,
    up, down, left, right,
    home, end,
    delete, backspace,
    enter,
    abort,
};

// ---------------------------------------------------------------------------
// Line editor — shared state and key-handling logic
// ---------------------------------------------------------------------------

const LineEditor = struct {
    allocator: std.mem.Allocator,
    buf: std.ArrayListUnmanaged(u8) = .empty,
    cursor: usize = 0,
    history: [][]u8,
    hist_idx: ?usize = null,
    saved: std.ArrayListUnmanaged(u8) = .empty,
    stdout: std.fs.File,

    fn deinit(self: *LineEditor) void {
        self.buf.deinit(self.allocator);
        self.saved.deinit(self.allocator);
    }

    const Result = enum { cont, abort, done };

    fn process(self: *LineEditor, key: Key) !Result {
        switch (key) {
            .abort => {
                try self.stdout.writeAll("\n");
                return .abort;
            },
            .enter => {
                try self.stdout.writeAll("\n");
                return .done;
            },
            .backspace => {
                if (self.cursor > 0) {
                    self.cursor -= 1;
                    _ = self.buf.orderedRemove(self.cursor);
                    try self.redisplay();
                }
            },
            .delete => {
                if (self.cursor < self.buf.items.len) {
                    _ = self.buf.orderedRemove(self.cursor);
                    try self.redisplay();
                }
            },
            .left => {
                if (self.cursor > 0) {
                    self.cursor -= 1;
                    try self.stdout.writeAll("\x1b[D");
                }
            },
            .right => {
                if (self.cursor < self.buf.items.len) {
                    self.cursor += 1;
                    try self.stdout.writeAll("\x1b[C");
                }
            },
            .home => {
                if (self.cursor > 0) {
                    var tmp: [16]u8 = undefined;
                    const seq = std.fmt.bufPrint(&tmp, "\x1b[{d}D", .{self.cursor}) catch unreachable;
                    try self.stdout.writeAll(seq);
                    self.cursor = 0;
                }
            },
            .end => {
                if (self.cursor < self.buf.items.len) {
                    var tmp: [16]u8 = undefined;
                    const seq = std.fmt.bufPrint(&tmp, "\x1b[{d}C", .{self.buf.items.len - self.cursor}) catch unreachable;
                    try self.stdout.writeAll(seq);
                    self.cursor = self.buf.items.len;
                }
            },
            .up => {
                if (self.history.len > 0) {
                    const new_idx: usize = if (self.hist_idx) |i|
                        (if (i > 0) i - 1 else 0)
                    else
                        self.history.len - 1;
                    if (self.hist_idx == null or new_idx != self.hist_idx.?) {
                        if (self.hist_idx == null) {
                            self.saved.clearRetainingCapacity();
                            try self.saved.appendSlice(self.allocator, self.buf.items);
                        }
                        self.hist_idx = new_idx;
                        self.buf.clearRetainingCapacity();
                        try self.buf.appendSlice(self.allocator, self.history[new_idx]);
                        self.cursor = self.buf.items.len;
                        try self.redisplay();
                    }
                }
            },
            .down => {
                if (self.hist_idx) |i| {
                    if (i + 1 < self.history.len) {
                        self.hist_idx = i + 1;
                        self.buf.clearRetainingCapacity();
                        try self.buf.appendSlice(self.allocator, self.history[i + 1]);
                    } else {
                        self.hist_idx = null;
                        self.buf.clearRetainingCapacity();
                        try self.buf.appendSlice(self.allocator, self.saved.items);
                    }
                    self.cursor = self.buf.items.len;
                    try self.redisplay();
                }
            },
            .char => |c| {
                if (c >= 32 and c != 127) {
                    try self.buf.insert(self.allocator, self.cursor, c);
                    self.cursor += 1;
                    if (self.cursor == self.buf.items.len) {
                        try self.stdout.writeAll(&.{c});
                    } else {
                        try self.redisplay();
                    }
                }
            },
        }
        return .cont;
    }

    fn redisplay(self: *LineEditor) !void {
        try self.stdout.writeAll("\r> ");
        try self.stdout.writeAll(self.buf.items);
        try self.stdout.writeAll("\x1b[K"); // clear to end of line
        const back = self.buf.items.len - self.cursor;
        if (back > 0) {
            var tmp: [16]u8 = undefined;
            const seq = std.fmt.bufPrint(&tmp, "\x1b[{d}D", .{back}) catch unreachable;
            try self.stdout.writeAll(seq);
        }
    }
};

fn finishLine(editor: *LineEditor, allocator: std.mem.Allocator) !?[]u8 {
    const line = try editor.buf.toOwnedSlice(allocator);
    if (line.len == 0) {
        allocator.free(line);
        return null;
    }
    return line;
}

// ---------------------------------------------------------------------------
// Escape sequence parser (shared between platforms)
// ---------------------------------------------------------------------------

fn parseEscape(seq: []const u8) Key {
    if (seq.len == 0) return .abort; // lone ESC
    if (seq.len >= 2 and seq[0] == '[') {
        switch (seq[1]) {
            'A' => return .up,
            'B' => return .down,
            'C' => return .right,
            'D' => return .left,
            'H' => return .home,
            'F' => return .end,
            '1', '7' => if (seq.len >= 3 and seq[2] == '~') return .home,
            '4', '8' => if (seq.len >= 3 and seq[2] == '~') return .end,
            '3' => if (seq.len >= 3 and seq[2] == '~') return .delete,
            else => {},
        }
    }
    // Application cursor key mode: terminals may send \x1bOA instead of \x1b[A
    if (seq.len >= 2 and seq[0] == 'O') {
        switch (seq[1]) {
            'A' => return .up,
            'B' => return .down,
            'C' => return .right,
            'D' => return .left,
            'H' => return .home,
            'F' => return .end,
            else => {},
        }
    }
    return .{ .char = 0x1b };
}

// ---------------------------------------------------------------------------
// POSIX implementation
// ---------------------------------------------------------------------------

fn readLinePosix(allocator: std.mem.Allocator, history: [][]u8) !?[]u8 {
    const fd = std.posix.STDIN_FILENO;
    const orig = try std.posix.tcgetattr(fd);
    var raw = orig;
    raw.lflag.ICANON = false;
    raw.lflag.ECHO = false;
    raw.cc[@intFromEnum(std.posix.V.MIN)] = 1;
    raw.cc[@intFromEnum(std.posix.V.TIME)] = 0;
    try std.posix.tcsetattr(fd, .NOW, raw);
    defer std.posix.tcsetattr(fd, .NOW, orig) catch {};

    const stdin = std.fs.File.stdin();
    var editor = LineEditor{
        .allocator = allocator,
        .history = history,
        .stdout = std.fs.File.stdout(),
    };
    defer editor.deinit();

    // Disable bracketed paste mode so pasted text arrives as plain bytes.
    // Re-enable on exit so the shell gets it back.
    try editor.stdout.writeAll("\x1b[?2004l");
    defer editor.stdout.writeAll("\x1b[?2004h") catch {};

    try editor.stdout.writeAll("> ");

    while (true) {
        const key = try readRawKeyPosix(stdin, fd, raw);
        switch (try editor.process(key)) {
            .cont => {},
            .abort => return null,
            .done => return finishLine(&editor, allocator),
        }
    }
}

fn readRawKeyPosix(stdin: std.fs.File, fd: std.posix.fd_t, raw: std.posix.termios) !Key {
    var b: [1]u8 = undefined;
    _ = try stdin.read(&b);
    return switch (b[0]) {
        0x03, 0x04 => .abort,
        '\r', '\n' => .enter,
        0x7f, 0x08 => .backspace,
        0x1b => blk: {
            // Switch to 100 ms per-byte timeout to read the CSI sequence.
            var nb = raw;
            nb.cc[@intFromEnum(std.posix.V.MIN)] = 0;
            nb.cc[@intFromEnum(std.posix.V.TIME)] = 1;
            std.posix.tcsetattr(fd, .NOW, nb) catch {};
            defer std.posix.tcsetattr(fd, .NOW, raw) catch {};

            // Read one byte at a time so a single read() returning short
            // doesn't drop part of the sequence.
            var one: [1]u8 = undefined;
            if ((stdin.read(&one) catch 0) == 0) break :blk Key.abort;
            const c0 = one[0];
            if (c0 != '[' and c0 != 'O') break :blk parseEscape(&.{c0});

            if ((stdin.read(&one) catch 0) == 0) break :blk parseEscape(&.{c0});
            const c1 = one[0];

            // Three-byte sequences: CSI <digit> ~  (e.g. Delete = \x1b[3~)
            if (c0 == '[' and c1 >= '0' and c1 <= '9') {
                if ((stdin.read(&one) catch 0) == 0) break :blk parseEscape(&.{ c0, c1 });
                break :blk parseEscape(&.{ c0, c1, one[0] });
            }

            break :blk parseEscape(&.{ c0, c1 });
        },
        else => |c| .{ .char = c },
    };
}

// ---------------------------------------------------------------------------
// Windows implementation
// ---------------------------------------------------------------------------

fn readLineWindows(allocator: std.mem.Allocator, history: [][]u8) !?[]u8 {
    const win = std.os.windows;
    // ENABLE_VIRTUAL_TERMINAL_INPUT makes the console emit ANSI sequences for
    // special keys, letting us share the same escape-sequence parser as POSIX.
    const ENABLE_VIRTUAL_TERMINAL_INPUT: win.DWORD = 0x0200;
    const ENABLE_VIRTUAL_TERMINAL_PROCESSING: win.DWORD = 0x0004;

    const stdin_h = win.GetStdHandle(win.STD_INPUT_HANDLE) catch return error.NoStdin;
    const stdout_h = win.GetStdHandle(win.STD_OUTPUT_HANDLE) catch return error.NoStdout;

    var orig_in: win.DWORD = undefined;
    var orig_out: win.DWORD = undefined;
    if (win.kernel32.GetConsoleMode(stdin_h, &orig_in) == 0) return error.GetConsoleModeError;
    if (win.kernel32.GetConsoleMode(stdout_h, &orig_out) == 0) return error.GetConsoleModeError;

    _ = win.kernel32.SetConsoleMode(
        stdin_h,
        (orig_in & ~@as(win.DWORD, win.ENABLE_LINE_INPUT | win.ENABLE_ECHO_INPUT)) | ENABLE_VIRTUAL_TERMINAL_INPUT,
    );
    _ = win.kernel32.SetConsoleMode(stdout_h, orig_out | ENABLE_VIRTUAL_TERMINAL_PROCESSING);
    defer {
        _ = win.kernel32.SetConsoleMode(stdin_h, orig_in);
        _ = win.kernel32.SetConsoleMode(stdout_h, orig_out);
    }

    const stdin = std.fs.File.stdin();
    var editor = LineEditor{
        .allocator = allocator,
        .history = history,
        .stdout = std.fs.File.stdout(),
    };
    defer editor.deinit();

    try editor.stdout.writeAll("\x1b[?2004l");
    defer editor.stdout.writeAll("\x1b[?2004h") catch {};

    try editor.stdout.writeAll("> ");

    while (true) {
        const key = try readRawKeyWindows(stdin);
        switch (try editor.process(key)) {
            .cont => {},
            .abort => return null,
            .done => return finishLine(&editor, allocator),
        }
    }
}

fn readRawKeyWindows(stdin: std.fs.File) !Key {
    var b: [1]u8 = undefined;
    _ = try stdin.read(&b);
    return switch (b[0]) {
        0x03, 0x04 => .abort,
        '\r', '\n' => .enter,
        0x7f, 0x08 => .backspace,
        0x1b => blk: {
            // With ENABLE_VIRTUAL_TERMINAL_INPUT, CSI bytes arrive together.
            var one: [1]u8 = undefined;
            if ((stdin.read(&one) catch 0) == 0) break :blk Key.abort;
            const c0 = one[0];
            if (c0 != '[' and c0 != 'O') break :blk parseEscape(&.{c0});

            if ((stdin.read(&one) catch 0) == 0) break :blk parseEscape(&.{c0});
            const c1 = one[0];

            if (c0 == '[' and c1 >= '0' and c1 <= '9') {
                if ((stdin.read(&one) catch 0) == 0) break :blk parseEscape(&.{ c0, c1 });
                break :blk parseEscape(&.{ c0, c1, one[0] });
            }

            break :blk parseEscape(&.{ c0, c1 });
        },
        else => |c| .{ .char = c },
    };
}
