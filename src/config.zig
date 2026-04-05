const std = @import("std");
const builtin = @import("builtin");

pub const Provider = enum {
    anthropic,
    openai,
    gemini,
    ollama,

    pub fn fromStr(s: []const u8) ?Provider {
        return std.meta.stringToEnum(Provider, s);
    }

    pub fn defaultModel(p: Provider) []const u8 {
        return switch (p) {
            .anthropic => "claude-haiku-4-5-20251001",
            .openai => "gpt-4o-mini",
            .gemini => "gemini-1.5-flash",
            .ollama => "llama3.2",
        };
    }

    pub fn defaultBaseUrl(p: Provider) []const u8 {
        return switch (p) {
            .anthropic => "https://api.anthropic.com",
            .openai => "https://api.openai.com",
            .gemini => "https://generativelanguage.googleapis.com",
            .ollama => "http://localhost:11434",
        };
    }

    pub fn envKeyName(p: Provider) ?[]const u8 {
        return switch (p) {
            .anthropic => "ANTHROPIC_API_KEY",
            .openai => "OPENAI_API_KEY",
            .gemini => "GEMINI_API_KEY",
            .ollama => null,
        };
    }
};

pub const Config = struct {
    provider: Provider,
    api_key: ?[]const u8,
    model: []const u8,
    base_url: []const u8,
    history_size: u32,

    pub fn deinit(self: Config, allocator: std.mem.Allocator) void {
        if (self.api_key) |k| allocator.free(k);
        allocator.free(self.model);
        allocator.free(self.base_url);
    }
};

// Raw struct mirrors the JSON file schema
const RawConfig = struct {
    provider: []const u8 = "openai",
    api_key: ?[]const u8 = null,
    model: ?[]const u8 = null,
    base_url: ?[]const u8 = null,
    history_size: ?u32 = null,
};

pub fn configDir(allocator: std.mem.Allocator) ![]u8 {
    if (comptime builtin.os.tag == .windows) {
        const appdata = std.posix.getenv("APPDATA") orelse return error.NoAppDataDir;
        return std.fmt.allocPrint(allocator, "{s}\\ai", .{appdata});
    }
    const home = std.posix.getenv("HOME") orelse return error.NoHomeDir;
    return switch (builtin.os.tag) {
        .macos => std.fmt.allocPrint(allocator, "{s}/Library/Application Support/ai", .{home}),
        else => if (std.posix.getenv("XDG_CONFIG_HOME")) |xdg|
            std.fmt.allocPrint(allocator, "{s}/ai", .{xdg})
        else
            std.fmt.allocPrint(allocator, "{s}/.config/ai", .{home}),
    };
}

pub fn configPath(allocator: std.mem.Allocator) ![]u8 {
    const dir = try configDir(allocator);
    defer allocator.free(dir);
    return std.fmt.allocPrint(allocator, "{s}/config.json", .{dir});
}

pub fn load(allocator: std.mem.Allocator) !Config {
    // Use an arena for temporary parsing; all returned strings are duped to allocator
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const tmp = arena.allocator();

    const path = try configPath(tmp);
    var raw: RawConfig = .{};

    if (std.fs.openFileAbsolute(path, .{})) |file| {
        defer file.close();
        const content = try file.readToEndAlloc(tmp, 64 * 1024);
        raw = try std.json.parseFromSliceLeaky(RawConfig, tmp, content, .{
            .ignore_unknown_fields = true,
        });
    } else |err| switch (err) {
        error.FileNotFound => {}, // use defaults
        else => return err,
    }

    const provider = Provider.fromStr(raw.provider) orelse {
        std.debug.print("error: unknown provider '{s}' in config\n", .{raw.provider});
        return error.UnknownProvider;
    };

    // API key priority: config file → environment variable
    const api_key_raw: ?[]const u8 = raw.api_key orelse
        if (provider.envKeyName()) |name| std.posix.getenv(name) else null;

    return Config{
        .provider = provider,
        .api_key = if (api_key_raw) |k| try allocator.dupe(u8, k) else null,
        .model = try allocator.dupe(u8, raw.model orelse provider.defaultModel()),
        .base_url = try allocator.dupe(u8, raw.base_url orelse provider.defaultBaseUrl()),
        .history_size = raw.history_size orelse 1000,
    };
}
