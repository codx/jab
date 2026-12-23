const std = @import("std");
const diagnostic = @import("../diagnostic.zig");
const indent_mod = @import("../indent.zig");
const RuleId = diagnostic.RuleId;
const Diagnostic = diagnostic.Diagnostic;
const DiagnosticList = diagnostic.DiagnosticList;
const SkipSet = diagnostic.SkipSet;
const FixResult = diagnostic.FixResult;

pub fn fix(
    allocator: std.mem.Allocator,
    source: []const u8,
    path: []const u8,
    skip: SkipSet,
    dry_run: bool,
) FixResult {
    var diags: DiagnosticList = .{};
    const is_jsonc = std.mem.endsWith(u8, path, ".jsonc");

    const commas = if (is_jsonc) &.{} else detectTrailingCommas(allocator, source);
    const fix_commas = commas.len > 0 and !skip.shouldSkip(.json_trailing_comma);
    if (fix_commas) {
        for (commas) |pos| {
            const loc = lineCol(source, pos);
            diags.add(allocator, .{
                .rule = .json_trailing_comma,
                .line = loc.line,
                .col = loc.col,
                .message = "Trailing comma",
                .span_len = 1,
                .suggestion = "Remove trailing comma",
            }) catch {};
        }
    }

    // Validate without trailing commas, even when the user wants to keep them.
    const clean = if (commas.len > 0) stripTrailingCommas(allocator, source, commas) else source;
    // Only reserialize a lossless parse. Choosing a duplicate key would discard data.
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, clean, .{}) catch |err| blk: {
        if (!skip.shouldSkip(.json_dup_keys)) {
            if (err == error.DuplicateField) {
                findDuplicateKeyPositions(allocator, clean, &diags);
            } else {
                diags.add(allocator, .{
                    .rule = .json_dup_keys,
                    .line = 1,
                    .col = 1,
                    .message = "Invalid JSON syntax",
                }) catch {};
            }
        }
        break :blk null;
    };

    var output = source;
    if (!dry_run) {
        if (fix_commas) output = clean;
        if (!skip.skip_format and (commas.len == 0 or fix_commas)) {
            if (parsed) |json| output = formatJson(allocator, json.value, source) orelse output;
        }
    }
    return .{
        .output = output,
        .diagnostics = diags.slice(),
        .changed = !std.mem.eql(u8, output, source),
    };
}

fn formatJson(allocator: std.mem.Allocator, value: std.json.Value, original: []const u8) ?[]const u8 {
    const style = indent_mod.detect(original);
    const opts: std.json.Stringify.Options = switch (style) {
        .tabs => .{ .whitespace = .indent_tab },
        .spaces_4 => .{ .whitespace = .indent_4 },
        else => .{ .whitespace = .indent_2 },
    };

    const json_str = std.json.Stringify.valueAlloc(allocator, value, opts) catch return null;

    var result: std.ArrayList(u8) = .empty;
    result.appendSlice(allocator, json_str) catch return null;
    result.append(allocator, '\n') catch return null;
    return result.items;
}

fn detectTrailingCommas(allocator: std.mem.Allocator, source: []const u8) []usize {
    var positions: std.ArrayList(usize) = .empty;
    var in_string = false;
    var escape = false;
    var last_comma: ?usize = null;

    for (source, 0..) |c, idx| {
        if (escape) {
            escape = false;
            continue;
        }
        if (in_string) {
            if (c == '\\') escape = true;
            if (c == '"') in_string = false;
            continue;
        }
        switch (c) {
            '"' => in_string = true,
            ',' => last_comma = idx,
            ']', '}' => {
                if (last_comma) |pos| {
                    var only_ws = true;
                    var j = pos + 1;
                    while (j < idx) : (j += 1) {
                        if (source[j] != ' ' and source[j] != '\t' and source[j] != '\n' and source[j] != '\r') {
                            only_ws = false;
                            break;
                        }
                    }
                    if (only_ws) {
                        positions.append(allocator, pos) catch {};
                    }
                }
                last_comma = null;
            },
            ' ', '\t', '\n', '\r' => {},
            else => last_comma = null,
        }
    }
    return positions.items;
}

fn stripTrailingCommas(allocator: std.mem.Allocator, source: []const u8, positions: []const usize) []const u8 {
    var result: std.ArrayList(u8) = .empty;
    for (source, 0..) |c, idx| {
        var should_skip = false;
        for (positions) |p| {
            if (p == idx) {
                should_skip = true;
                break;
            }
        }
        if (!should_skip) {
            result.append(allocator, c) catch {};
        }
    }
    return result.items;
}

fn findDuplicateKeyPositions(allocator: std.mem.Allocator, source: []const u8, diags: *DiagnosticList) void {
    // Simple approach: track keys at each nesting depth
    // We scan for string keys in object context
    var depth: u32 = 0;
    var in_string = false;
    var escape = false;
    var in_object_stack: [64]bool = @splat(false);
    var key_expected = false;
    var after_colon = false;

    // Track seen keys per depth (simple reset on depth change)
    var seen_keys: [64]KeyTracker = undefined;
    for (&seen_keys) |*k| k.* = KeyTracker{};

    var i: usize = 0;
    while (i < source.len) : (i += 1) {
        const c = source[i];
        if (escape) {
            escape = false;
            continue;
        }
        if (in_string) {
            if (c == '\\') escape = true;
            if (c == '"') in_string = false;
            continue;
        }
        switch (c) {
            '{' => {
                if (depth < 63) {
                    depth += 1;
                    in_object_stack[depth] = true;
                    key_expected = true;
                    after_colon = false;
                    seen_keys[depth] = KeyTracker{};
                }
            },
            '[' => {
                if (depth < 63) {
                    depth += 1;
                    in_object_stack[depth] = false;
                    key_expected = false;
                    after_colon = false;
                }
            },
            '}', ']' => {
                if (depth > 0) depth -= 1;
                key_expected = false;
                after_colon = false;
            },
            ':' => {
                after_colon = true;
                key_expected = false;
            },
            ',' => {
                if (depth > 0 and in_object_stack[depth]) {
                    key_expected = true;
                    after_colon = false;
                }
            },
            '"' => {
                if (depth > 0 and in_object_stack[depth] and key_expected and !after_colon) {
                    // This is a key — extract it
                    const key_start = i + 1;
                    var j = key_start;
                    var esc = false;
                    while (j < source.len) : (j += 1) {
                        if (esc) {
                            esc = false;
                            continue;
                        }
                        if (source[j] == '\\') {
                            esc = true;
                            continue;
                        }
                        if (source[j] == '"') break;
                    }
                    const key = source[key_start..j];
                    if (seen_keys[depth].isDuplicate(key)) {
                        const loc = lineCol(source, i);
                        diags.add(allocator, .{
                            .rule = .json_dup_keys,
                            .line = loc.line,
                            .col = loc.col,
                            .message = "Duplicate key",
                            .span_len = @intCast(key.len + 2),
                        }) catch {};
                    }
                    seen_keys[depth].add(key);
                    in_string = true; // skip past the string content
                } else {
                    in_string = true;
                }
            },
            else => {},
        }
    }
}

const KeyTracker = struct {
    keys: [128][]const u8 = undefined,
    count: usize = 0,

    fn isDuplicate(self: *const KeyTracker, key: []const u8) bool {
        for (self.keys[0..self.count]) |k| {
            if (std.mem.eql(u8, k, key)) return true;
        }
        return false;
    }

    fn add(self: *KeyTracker, key: []const u8) void {
        if (self.count < 128) {
            self.keys[self.count] = key;
            self.count += 1;
        }
    }
};

fn lineCol(source: []const u8, pos: usize) struct { line: u32, col: u32 } {
    var line: u32 = 1;
    var last_nl: usize = 0;
    for (source[0..pos], 0..) |c, idx| {
        if (c == '\n') {
            line += 1;
            last_nl = idx + 1;
        }
    }
    return .{ .line = line, .col = @intCast(pos - last_nl + 1) };
}

test "detect trailing commas" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const source = "{\"a\": 1, \"b\": 2,}";
    const positions = detectTrailingCommas(alloc, source);
    try std.testing.expectEqual(@as(usize, 1), positions.len);
}

test "fix removes trailing commas" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const source = "{\"a\": 1, \"b\": 2,}";
    const result = fix(alloc, source, "test.json", SkipSet{}, false);
    var found_trailing_comma = false;
    for (result.diagnostics) |d| {
        if (d.rule == .json_trailing_comma) found_trailing_comma = true;
    }
    try std.testing.expect(found_trailing_comma);
    try std.testing.expect(result.changed);
}

test "valid json no diagnostics" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const source = "{\"a\": 1}\n";
    const result = fix(alloc, source, "test.json", SkipSet{}, true);
    try std.testing.expect(!result.changed);
}

test "detect duplicate keys" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const source = "{\"a\": 1, \"a\": 2}\n";
    const result = fix(alloc, source, "test.json", SkipSet{}, true);
    var found_dup = false;
    for (result.diagnostics) |d| {
        if (d.rule == .json_dup_keys) found_dup = true;
    }
    try std.testing.expect(found_dup);
}

test "dry run does not modify" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const source = "{\"a\": 1, \"b\": 2,}\n";
    const result = fix(alloc, source, "test.json", SkipSet{}, true);
    try std.testing.expect(!result.changed);
    try std.testing.expectEqual(source.ptr, result.output.ptr);
}

test "jsonc allows trailing commas" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const source = "{\"a\": 1,}\n";
    const result = fix(alloc, source, "test.jsonc", SkipSet{}, true);
    var found_trailing_comma = false;
    for (result.diagnostics) |d| {
        if (d.rule == .json_trailing_comma) found_trailing_comma = true;
    }
    try std.testing.expect(!found_trailing_comma);
}

test "fix preserves duplicate keys even if their diagnostic is skipped" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const source = "{\"a\":1,\"a\":2,}";
    const result = fix(arena.allocator(), source, "file.json", SkipSet.parse("JB4001"), false);
    try std.testing.expectEqualStrings("{\"a\":1,\"a\":2}", result.output);
    try std.testing.expectEqual(1, result.diagnostics.len);
}

test "JSON formatting and trailing comma fixes can be skipped independently" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const source = "{\"a\":1,}";
    const alloc = arena.allocator();
    try std.testing.expectEqualStrings(source, fix(alloc, source, "file.json", SkipSet.parse("JB4002"), false).output);
    try std.testing.expectEqualStrings("{\"a\":1}", fix(alloc, source, "file.json", SkipSet.parse("format"), false).output);
}
