const std = @import("std");
const assert = std.debug.assert;
const input_mod = @import("events.zig");

const KeyCode = input_mod.KeyCode;
const Modifiers = input_mod.Modifiers;

pub const Keystroke = struct {
    key: KeyCode,
    modifiers: Modifiers,

    const Self = @This();

    pub fn parse(str: []const u8) ?Self {
        var mods = Modifiers{};
        var remaining = str;

        while (true) {
            if (startsWith(remaining, "cmd-") or startsWith(remaining, "super-")) {
                mods.cmd = true;
                remaining = remaining[4..];
            } else if (startsWith(remaining, "ctrl-")) {
                mods.ctrl = true;
                remaining = remaining[5..];
            } else if (startsWith(remaining, "alt-") or startsWith(remaining, "opt-")) {
                mods.alt = true;
                remaining = remaining[4..];
            } else if (startsWith(remaining, "shift-")) {
                mods.shift = true;
                remaining = remaining[6..];
            } else {
                break;
            }
        }

        const key = parseKeyName(remaining) orelse return null;

        return .{ .key = key, .modifiers = mods };
    }

    pub fn matches(self: Self, key: KeyCode, mods: Modifiers) bool {
        return self.key == key and
            self.modifiers.cmd == mods.cmd and
            self.modifiers.ctrl == mods.ctrl and
            self.modifiers.alt == mods.alt and
            self.modifiers.shift == mods.shift;
    }

    fn startsWith(haystack: []const u8, needle: []const u8) bool {
        if (haystack.len < needle.len) return false;
        return std.mem.eql(u8, haystack[0..needle.len], needle);
    }

    /// Map a key name to its key code. A one-character name is a letter, a digit, or the
    /// unshifted punctuation character printed on a US ANSI key, so `"cmd-,"` and
    /// `"cmd-comma"` name the same key. Shifted characters such as `+` are not key names:
    /// a binding names the key and its modifiers, as in `"cmd-shift-="`.
    fn parseKeyName(name: []const u8) ?KeyCode {
        if (name.len == 1) {
            if (punctuationKey(name[0])) |key| return key;
            return std.meta.stringToEnum(KeyCode, name);
        }

        const map = std.StaticStringMap(KeyCode).initComptime(.{
            .{ "escape", .escape },               .{ "esc", .escape },
            .{ "return", .@"return" },            .{ "enter", .@"return" },
            .{ "tab", .tab },                     .{ "space", .space },
            .{ "numpadenter", .keypad_enter },    .{ "backspace", .delete },
            .{ "delete", .forward_delete },       .{ "up", .up },
            .{ "down", .down },                   .{ "left", .left },
            .{ "right", .right },                 .{ "home", .home },
            .{ "end", .end },                     .{ "pageup", .page_up },
            .{ "pagedown", .page_down },          .{ "f1", .f1 },
            .{ "f2", .f2 },                       .{ "f3", .f3 },
            .{ "f4", .f4 },                       .{ "f5", .f5 },
            .{ "f6", .f6 },                       .{ "f7", .f7 },
            .{ "f8", .f8 },                       .{ "f9", .f9 },
            .{ "f10", .f10 },                     .{ "f11", .f11 },
            .{ "f12", .f12 },                     .{ "minus", .minus },
            .{ "equal", .equal },                 .{ "left_bracket", .left_bracket },
            .{ "right_bracket", .right_bracket }, .{ "backslash", .backslash },
            .{ "semicolon", .semicolon },         .{ "quote", .quote },
            .{ "comma", .comma },                 .{ "period", .period },
            .{ "slash", .slash },                 .{ "grave", .grave },
        });

        return map.get(name);
    }

    /// The key whose unshifted character is `character` on a US ANSI layout, matching the
    /// characters the macOS menu bar shows for these keys.
    fn punctuationKey(character: u8) ?KeyCode {
        const key: KeyCode = switch (character) {
            '-' => .minus,
            '=' => .equal,
            '[' => .left_bracket,
            ']' => .right_bracket,
            '\\' => .backslash,
            ';' => .semicolon,
            '\'' => .quote,
            ',' => .comma,
            '.' => .period,
            '/' => .slash,
            '`' => .grave,
            else => return null,
        };
        assert(@backingInt(key) < 0x80); // Punctuation keys are main-block virtual key codes.
        return key;
    }
};

test "Keystroke parsing" {
    const ks1 = Keystroke.parse("cmd-z").?;
    try std.testing.expectEqual(KeyCode.z, ks1.key);
    try std.testing.expect(ks1.modifiers.cmd);
    try std.testing.expect(!ks1.modifiers.shift);

    const ks2 = Keystroke.parse("ctrl-shift-s").?;
    try std.testing.expectEqual(KeyCode.s, ks2.key);
    try std.testing.expect(ks2.modifiers.ctrl);
    try std.testing.expect(ks2.modifiers.shift);

    const ks3 = Keystroke.parse("escape").?;
    try std.testing.expectEqual(KeyCode.escape, ks3.key);

    try std.testing.expectEqual(KeyCode.@"5", Keystroke.parse("alt-5").?.key);
    try std.testing.expectEqual(KeyCode.@"return", Keystroke.parse("enter").?.key);
    try std.testing.expectEqual(KeyCode.page_down, Keystroke.parse("pagedown").?.key);
    try std.testing.expectEqual(KeyCode.f12, Keystroke.parse("f12").?.key);
    try std.testing.expect(Keystroke.parse("forward_delete") == null);
    try std.testing.expect(Keystroke.parse("cmd-ab") == null);
}

test "Keystroke parses punctuation by character and by name" {
    // Goal: every punctuation key is bindable both as its unshifted character and as its
    // KeyCode tag name, with and without modifiers, including the `-` that also separates
    // modifiers. Method: parse each pair and compare against the expected key code.
    const Case = struct { character: []const u8, name: []const u8, key: KeyCode };
    const cases = [_]Case{
        .{ .character = "-", .name = "minus", .key = .minus },
        .{ .character = "=", .name = "equal", .key = .equal },
        .{ .character = "[", .name = "left_bracket", .key = .left_bracket },
        .{ .character = "]", .name = "right_bracket", .key = .right_bracket },
        .{ .character = "\\", .name = "backslash", .key = .backslash },
        .{ .character = ";", .name = "semicolon", .key = .semicolon },
        .{ .character = "'", .name = "quote", .key = .quote },
        .{ .character = ",", .name = "comma", .key = .comma },
        .{ .character = ".", .name = "period", .key = .period },
        .{ .character = "/", .name = "slash", .key = .slash },
        .{ .character = "`", .name = "grave", .key = .grave },
    };
    var buffer: [32]u8 = undefined;
    for (cases) |case| {
        try std.testing.expectEqual(case.key, Keystroke.parse(case.character).?.key);
        try std.testing.expectEqual(case.key, Keystroke.parse(case.name).?.key);
        const by_character = try std.fmt.bufPrint(&buffer, "cmd-{s}", .{case.character});
        const stroke = Keystroke.parse(by_character).?;
        try std.testing.expectEqual(case.key, stroke.key);
        try std.testing.expect(stroke.modifiers.cmd);
        try std.testing.expect(!stroke.modifiers.shift);
        const by_name = try std.fmt.bufPrint(&buffer, "ctrl-shift-{s}", .{case.name});
        const named = Keystroke.parse(by_name).?;
        try std.testing.expectEqual(case.key, named.key);
        try std.testing.expect(named.modifiers.ctrl);
        try std.testing.expect(named.modifiers.shift);
    }
}

test "Keystroke rejects shifted characters and empty key names" {
    // Goal: the boundary around punctuation stays strict. Shifted characters name no key,
    // a trailing modifier leaves an empty key name, and `--` is not a modifier.
    try std.testing.expect(Keystroke.parse("cmd-+") == null);
    try std.testing.expect(Keystroke.parse("cmd-<") == null);
    try std.testing.expect(Keystroke.parse("cmd-?") == null);
    try std.testing.expect(Keystroke.parse("cmd-") == null);
    try std.testing.expect(Keystroke.parse("") == null);
    try std.testing.expect(Keystroke.parse("cmd---") == null);
    try std.testing.expect(Keystroke.parse("cmd-commas") == null);
    const shifted_equal = Keystroke.parse("cmd-shift-=").?;
    try std.testing.expectEqual(KeyCode.equal, shifted_equal.key);
    try std.testing.expect(shifted_equal.modifiers.shift);
}
