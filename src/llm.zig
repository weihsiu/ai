const std = @import("std");
const builtin = @import("builtin");
const Config = @import("config.zig").Config;
const ProviderTag = @import("config.zig").Provider;

const os_name = switch (builtin.os.tag) {
    .macos => "macOS",
    .linux => "Linux",
    .windows => "Windows",
    else => @tagName(builtin.os.tag),
};

fn detectShell() []const u8 {
    if (comptime builtin.os.tag == .windows) {
        if (std.posix.getenv("PSModulePath") != null) return "PowerShell";
        return "cmd.exe";
    }
    const shell = std.posix.getenv("SHELL") orelse return "sh";
    return if (std.mem.lastIndexOfScalar(u8, shell, '/')) |i| shell[i + 1 ..] else shell;
}

// Returns an allocated string with the distro pretty name, e.g. "Ubuntu 22.04.3 LTS".
// Falls back to null on any failure so callers can use the comptime os_name instead.
fn readLinuxDistro(allocator: std.mem.Allocator) ?[]u8 {
    const file = std.fs.openFileAbsolute("/etc/os-release", .{}) catch return null;
    defer file.close();
    const content = file.readToEndAlloc(allocator, 4096) catch return null;
    defer allocator.free(content);

    var lines = std.mem.splitScalar(u8, content, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "PRETTY_NAME=")) {
            const value = line["PRETTY_NAME=".len..];
            const trimmed = std.mem.trim(u8, value, "\"");
            return allocator.dupe(u8, trimmed) catch null;
        }
    }
    return null;
}

// Returns an allocated string like "macOS 15.3.1".
// Falls back to null on any failure.
fn readMacOSVersion(allocator: std.mem.Allocator) ?[]u8 {
    const file = std.fs.openFileAbsolute(
        "/System/Library/CoreServices/SystemVersion.plist",
        .{},
    ) catch return null;
    defer file.close();
    const content = file.readToEndAlloc(allocator, 8192) catch return null;
    defer allocator.free(content);

    const key = "<key>ProductUserVisibleVersion</key>";
    const pos = std.mem.indexOf(u8, content, key) orelse return null;
    const rest = content[pos + key.len ..];
    const open = "<string>";
    const close = "</string>";
    const start = (std.mem.indexOf(u8, rest, open) orelse return null) + open.len;
    const end = start + (std.mem.indexOf(u8, rest[start..], close) orelse return null);
    return std.fmt.allocPrint(allocator, "macOS {s}", .{rest[start..end]}) catch null;
}

pub fn buildSystemPrompt(allocator: std.mem.Allocator) ![]u8 {
    const os_buf: ?[]u8 = switch (comptime builtin.os.tag) {
        .macos => readMacOSVersion(allocator),
        .linux => readLinuxDistro(allocator),
        else => null,
    };
    defer if (os_buf) |b| allocator.free(b);

    return std.fmt.allocPrint(
        allocator,
        "You are a shell command generator for {s} running {s}. " ++
            "Given a prompt of what the user wants to accomplish, " ++
            "respond with ONLY the shell command to accomplish it. " ++
            "No explanation, no markdown, no backticks — just the raw command.",
        .{ os_buf orelse os_name, detectShell() },
    );
}

// ---------------------------------------------------------------------------
// Interface
// ---------------------------------------------------------------------------

pub const LLM = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        complete: *const fn (
            ptr: *anyopaque,
            allocator: std.mem.Allocator,
            system_prompt: []const u8,
            prompt: []const u8,
        ) anyerror![]u8,
    };

    pub fn complete(self: LLM, allocator: std.mem.Allocator, system_prompt: []const u8, prompt: []const u8) ![]u8 {
        return self.vtable.complete(self.ptr, allocator, system_prompt, prompt);
    }
};

// ---------------------------------------------------------------------------
// ProviderUnion — holds whichever concrete provider is active.
// Call .llm() to get an LLM interface that borrows from it.
// The union must not move after .llm() is called.
// ---------------------------------------------------------------------------

pub const ProviderUnion = union(ProviderTag) {
    anthropic: Anthropic,
    openai: OpenAI,
    gemini: Gemini,
    ollama: Ollama,

    pub fn llm(self: *ProviderUnion) LLM {
        return switch (self.*) {
            inline else => |*p| p.llm(),
        };
    }
};

pub fn fromConfig(config: Config) !ProviderUnion {
    return switch (config.provider) {
        .anthropic => .{ .anthropic = .{
            .api_key = config.api_key orelse return error.NoApiKey,
            .model = config.model,
            .base_url = config.base_url,
        } },
        .openai => .{ .openai = .{
            .api_key = config.api_key orelse return error.NoApiKey,
            .model = config.model,
            .base_url = config.base_url,
        } },
        .gemini => .{ .gemini = .{
            .api_key = config.api_key orelse return error.NoApiKey,
            .model = config.model,
            .base_url = config.base_url,
        } },
        .ollama => .{ .ollama = .{
            .model = config.model,
            .base_url = config.base_url,
        } },
    };
}

// ---------------------------------------------------------------------------
// Shared HTTP helper
// ---------------------------------------------------------------------------

fn httpPost(
    allocator: std.mem.Allocator,
    url: []const u8,
    headers: []const std.http.Header,
    body: []const u8,
) ![]u8 {
    var client = std.http.Client{ .allocator = allocator };
    defer client.deinit();

    var aw: std.Io.Writer.Allocating = .init(allocator);
    defer aw.deinit();

    const result = try client.fetch(.{
        .method = .POST,
        .location = .{ .url = url },
        .extra_headers = headers,
        .payload = body,
        .response_writer = &aw.writer,
    });

    if (result.status != .ok) {
        std.debug.print("API error {}: {s}\n", .{ result.status, aw.written() });
        return error.APIError;
    }

    return allocator.dupe(u8, aw.written());
}

// ---------------------------------------------------------------------------
// Anthropic
// POST /v1/messages
// ---------------------------------------------------------------------------

pub const Anthropic = struct {
    api_key: []const u8,
    model: []const u8,
    base_url: []const u8,

    pub fn llm(self: *Anthropic) LLM {
        return .{ .ptr = self, .vtable = &vtable };
    }

    const vtable = LLM.VTable{ .complete = complete };

    fn complete(ptr: *anyopaque, allocator: std.mem.Allocator, system_prompt: []const u8, prompt: []const u8) anyerror![]u8 {
        const self: *Anthropic = @ptrCast(@alignCast(ptr));

        const body = try std.json.Stringify.valueAlloc(allocator, AnthropicRequest{
            .model = self.model,
            .max_tokens = 512,
            .system = system_prompt,
            .messages = &.{.{ .role = "user", .content = prompt }},
        }, .{});
        defer allocator.free(body);

        const url = try std.fmt.allocPrint(allocator, "{s}/v1/messages", .{self.base_url});
        defer allocator.free(url);

        const headers = [_]std.http.Header{
            .{ .name = "x-api-key", .value = self.api_key },
            .{ .name = "anthropic-version", .value = "2023-06-01" },
            .{ .name = "content-type", .value = "application/json" },
        };

        const response = try httpPost(allocator, url, &headers, body);
        defer allocator.free(response);

        const parsed = try std.json.parseFromSlice(AnthropicResponse, allocator, response, .{
            .ignore_unknown_fields = true,
        });
        defer parsed.deinit();

        for (parsed.value.content) |block| {
            if (std.mem.eql(u8, block.type, "text")) {
                if (block.text) |text| return allocator.dupe(u8, text);
            }
        }
        return error.NoCommandInResponse;
    }

    const AnthropicMessage = struct { role: []const u8, content: []const u8 };
    const AnthropicRequest = struct {
        model: []const u8,
        max_tokens: u32,
        system: []const u8,
        messages: []const AnthropicMessage,
    };
    const AnthropicContentBlock = struct { type: []const u8, text: ?[]const u8 = null };
    const AnthropicResponse = struct { content: []const AnthropicContentBlock };
};

// ---------------------------------------------------------------------------
// OpenAI
// POST /v1/chat/completions
// Also works with any OpenAI-compatible API (set base_url in config)
// ---------------------------------------------------------------------------

pub const OpenAI = struct {
    api_key: []const u8,
    model: []const u8,
    base_url: []const u8,

    pub fn llm(self: *OpenAI) LLM {
        return .{ .ptr = self, .vtable = &vtable };
    }

    const vtable = LLM.VTable{ .complete = complete };

    fn complete(ptr: *anyopaque, allocator: std.mem.Allocator, system_prompt: []const u8, prompt: []const u8) anyerror![]u8 {
        const self: *OpenAI = @ptrCast(@alignCast(ptr));

        const body = try std.json.Stringify.valueAlloc(allocator, ChatRequest{
            .model = self.model,
            .messages = &.{
                .{ .role = "system", .content = system_prompt },
                .{ .role = "user", .content = prompt },
            },
        }, .{});
        defer allocator.free(body);

        const url = try std.fmt.allocPrint(allocator, "{s}/v1/chat/completions", .{self.base_url});
        defer allocator.free(url);

        const auth = try std.fmt.allocPrint(allocator, "Bearer {s}", .{self.api_key});
        defer allocator.free(auth);

        const headers = [_]std.http.Header{
            .{ .name = "Authorization", .value = auth },
            .{ .name = "content-type", .value = "application/json" },
        };

        const response = try httpPost(allocator, url, &headers, body);
        defer allocator.free(response);

        const parsed = try std.json.parseFromSlice(ChatResponse, allocator, response, .{
            .ignore_unknown_fields = true,
        });
        defer parsed.deinit();

        if (parsed.value.choices.len > 0) {
            if (parsed.value.choices[0].message.content) |content| {
                return allocator.dupe(u8, content);
            }
        }
        return error.NoCommandInResponse;
    }
};

// ---------------------------------------------------------------------------
// Gemini
// POST /v1beta/models/{model}:generateContent?key={api_key}
// ---------------------------------------------------------------------------

pub const Gemini = struct {
    api_key: []const u8,
    model: []const u8,
    base_url: []const u8,

    pub fn llm(self: *Gemini) LLM {
        return .{ .ptr = self, .vtable = &vtable };
    }

    const vtable = LLM.VTable{ .complete = complete };

    fn complete(ptr: *anyopaque, allocator: std.mem.Allocator, system_prompt: []const u8, prompt: []const u8) anyerror![]u8 {
        const self: *Gemini = @ptrCast(@alignCast(ptr));

        const body = try std.json.Stringify.valueAlloc(allocator, GeminiRequest{
            .contents = &.{.{ .role = "user", .parts = &.{.{ .text = prompt }} }},
            .systemInstruction = .{ .parts = &.{.{ .text = system_prompt }} },
        }, .{});
        defer allocator.free(body);

        const base = std.mem.trimRight(u8, self.base_url, "/");
        const url = try std.fmt.allocPrint(
            allocator,
            "{s}/v1beta/models/{s}:generateContent?key={s}",
            .{ base, self.model, self.api_key },
        );
        defer allocator.free(url);

        const headers = [_]std.http.Header{
            .{ .name = "content-type", .value = "application/json" },
        };

        const response = try httpPost(allocator, url, &headers, body);
        defer allocator.free(response);

        const parsed = try std.json.parseFromSlice(GeminiResponse, allocator, response, .{
            .ignore_unknown_fields = true,
        });
        defer parsed.deinit();

        if (parsed.value.candidates.len > 0) {
            const parts = parsed.value.candidates[0].content.parts;
            if (parts.len > 0) {
                if (parts[0].text) |text| return allocator.dupe(u8, text);
            }
        }
        return error.NoCommandInResponse;
    }

    const GeminiPart = struct { text: []const u8 };
    const GeminiContent = struct { role: []const u8, parts: []const GeminiPart };
    const GeminiSystemInstruction = struct { parts: []const GeminiPart };
    const GeminiRequest = struct {
        contents: []const GeminiContent,
        systemInstruction: GeminiSystemInstruction,
    };
    const GeminiResponsePart = struct { text: ?[]const u8 = null };
    const GeminiResponseContent = struct { parts: []const GeminiResponsePart };
    const GeminiCandidate = struct { content: GeminiResponseContent };
    const GeminiResponse = struct { candidates: []const GeminiCandidate };
};

// ---------------------------------------------------------------------------
// Ollama
// POST /api/chat  (native Ollama API)
// ---------------------------------------------------------------------------

pub const Ollama = struct {
    model: []const u8,
    base_url: []const u8,

    pub fn llm(self: *Ollama) LLM {
        return .{ .ptr = self, .vtable = &vtable };
    }

    const vtable = LLM.VTable{ .complete = complete };

    fn complete(ptr: *anyopaque, allocator: std.mem.Allocator, system_prompt: []const u8, prompt: []const u8) anyerror![]u8 {
        const self: *Ollama = @ptrCast(@alignCast(ptr));

        const body = try std.json.Stringify.valueAlloc(allocator, OllamaRequest{
            .model = self.model,
            .messages = &.{
                .{ .role = "system", .content = system_prompt },
                .{ .role = "user", .content = prompt },
            },
            .stream = false,
        }, .{});
        defer allocator.free(body);

        const base = std.mem.trimRight(u8, self.base_url, "/");
        const url = try std.fmt.allocPrint(allocator, "{s}/api/chat", .{base});
        defer allocator.free(url);

        const headers = [_]std.http.Header{
            .{ .name = "content-type", .value = "application/json" },
        };

        const response = try httpPost(allocator, url, &headers, body);
        defer allocator.free(response);

        const parsed = try std.json.parseFromSlice(OllamaResponse, allocator, response, .{
            .ignore_unknown_fields = true,
        });
        defer parsed.deinit();

        if (parsed.value.message.content) |content| {
            return allocator.dupe(u8, content);
        }
        return error.NoCommandInResponse;
    }

    const OllamaRequest = struct {
        model: []const u8,
        messages: []const ChatMessage,
        stream: bool,
    };
    const OllamaResponseMessage = struct { content: ?[]const u8 = null };
    const OllamaResponse = struct { message: OllamaResponseMessage };
};

// ---------------------------------------------------------------------------
// Shared request/response types (OpenAI-compatible format)
// ---------------------------------------------------------------------------

const ChatMessage = struct { role: []const u8, content: []const u8 };
const ChatRequest = struct { model: []const u8, messages: []const ChatMessage };
const ChatResponseMessage = struct { content: ?[]const u8 = null };
const ChatChoice = struct { message: ChatResponseMessage };
const ChatResponse = struct { choices: []const ChatChoice };
