//! Soft wrap for multi-line text fields: row marks and greedy word wrapping.
//!
//! A wrapped field keeps one row mark per byte position, `marks[0..len + 1]`. Position `p`
//! starts a visual row when `marks[p]` is not `none`: `hard` right after a newline, `soft`
//! where a paragraph wraps. Marks past `len` are never read, so a slot needs no zeroing on
//! reuse. Marks move with the text on every splice, so rows outside an edit stay valid with
//! no measurement, and only the edited paragraphs are wrapped again.
//!
//! Resource sketch, for `ResourceLimits.text.area`:
//! - Memory: `bytes_max + 1` mark bytes per area slot, reserved with the slot's text.
//! - Splice: one move of the marks tail, the same work as the text splice it follows.
//! - Wrap: each break unit (a word, or one CJK character) is measured once, and an overlong
//!   unit adds a binary search of about `log2(run_codepoint_count_max)` measurements. An edit
//!   rewraps only the paragraphs it touches, and the engine caps a paragraph at
//!   `run_codepoint_count_max` codepoints, so typing measures at most that many units. A
//!   width or font change rewraps the whole text once.
//! - Row queries scan marks linearly: at most `bytes_max` byte compares and no measurement.

const std = @import("std");

const assert = std.debug.assert;

pub const Mark = enum(u8) { none = 0, hard = 1, soft = 2 };

const mark_none: u8 = @backingInt(Mark.none);
const mark_hard: u8 = @backingInt(Mark.hard);
const mark_soft: u8 = @backingInt(Mark.soft);

/// Units longer than this are measured by binary search instead of whole, so one overlong
/// word cannot cost a full-length measurement per row it fills.
const unit_measure_whole_bytes_max: u32 = 256;

pub fn measureWidth(text_system: anytype, value: []const u8) f32 {
    if (value.len == 0) return 0;
    return text_system.measureText(.app, value, .regular) catch |err| {
        std.debug.panic("text measurement failed: {s}", .{@errorName(err)});
    };
}

pub fn isLineSpace(byte: u8) bool {
    return byte == ' ' or byte == '\t' or byte == '\r';
}

/// Rebuild the marks for `text` with hard rows only.
pub fn marksReset(marks: []u8, text: []const u8) void {
    assert(text.len < marks.len);
    assert(text.len <= std.math.maxInt(u32));
    marks[0] = mark_none;
    for (text, 1..) |byte, position| {
        marks[position] = if (byte == '\n') mark_hard else mark_none;
    }
    assert(marks[0] == mark_none);
}

/// Move the marks the way `Engine.splice` moves the text: positions after `end` shift by the
/// length change, and the replaced positions take hard marks from `value`. Soft marks
/// around the edit may be stale until the edited paragraphs are wrapped again, but every
/// mark stays on a codepoint boundary of the new text and every newline keeps its mark.
pub fn marksSplice(marks: []u8, options: struct {
    len_before: u32,
    start: u32,
    end: u32,
}, value: []const u8) void {
    assert(options.start <= options.end);
    assert(options.end <= options.len_before);
    const removed = options.end - options.start;
    const len_after = options.len_before - removed + @as(u32, @intCast(value.len));
    assert(len_after < marks.len);
    const tail_len = options.len_before - options.end;
    const source = options.end + 1;
    const target = options.start + @as(u32, @intCast(value.len)) + 1;
    if (target < source) {
        std.mem.copyForwards(u8, marks[target..][0..tail_len], marks[source..][0..tail_len]);
    } else {
        std.mem.copyBackwards(u8, marks[target..][0..tail_len], marks[source..][0..tail_len]);
    }
    for (value, options.start + 1..) |byte, position| {
        marks[position] = if (byte == '\n') mark_hard else mark_none;
    }
    assert(marks[0] == mark_none);
}

/// The start of the row containing `index`, where a soft break belongs to the next row.
pub fn rowStart(marks: []const u8, index: u32) u32 {
    assert(index < marks.len);
    assert(marks[0] == mark_none);
    var position = index;
    while (position > 0 and marks[position] == mark_none) position -= 1;
    assert(position <= index);
    return position;
}

/// The first row start after `index`, or null on the last row.
pub fn rowNext(marks: []const u8, len: u32, index: u32) ?u32 {
    assert(len < marks.len);
    assert(index <= len);
    var position = index + 1;
    while (position <= len) : (position += 1) {
        if (marks[position] != mark_none) return position;
    }
    return null;
}

/// The end of the row containing `index`: the newline that ends it, the soft break that
/// ends it, or `text.len`.
pub fn rowEnd(text: []const u8, marks: []const u8, index: u32) u32 {
    assert(index <= text.len);
    const len: u32 = @intCast(text.len);
    const next = rowNext(marks, len, index) orelse return len;
    if (marks[next] == mark_hard) {
        assert(text[next - 1] == '\n');
        return next - 1;
    }
    assert(marks[next] == mark_soft);
    return next;
}

/// The zero-based row containing `index`.
pub fn rowOf(marks: []const u8, index: u32) u32 {
    assert(index < marks.len);
    var count: u32 = 0;
    for (marks[1 .. index + 1]) |mark| count += @intFromBool(mark != mark_none);
    assert(count <= index);
    return count;
}

pub fn rowCount(marks: []const u8, len: u32) u32 {
    assert(len < marks.len);
    const count = rowOf(marks, len) + 1;
    assert(count <= len + 1);
    return count;
}

/// The start of row `row`, or of the last row when `row` is past it.
pub fn rowStartAt(marks: []const u8, len: u32, row: u32) u32 {
    assert(len < marks.len);
    if (row == 0) return 0;
    var seen: u32 = 0;
    var last: u32 = 0;
    var position: u32 = 1;
    while (position <= len) : (position += 1) {
        if (marks[position] == mark_none) continue;
        seen += 1;
        last = position;
        if (seen == row) return position;
    }
    assert(seen < row);
    return last;
}

pub fn isSoftBreak(marks: []const u8, len: u32, index: u32) bool {
    assert(len < marks.len);
    assert(index <= len);
    return marks[index] == mark_soft;
}

/// Wrap every paragraph that holds a position in `[from, through]` to `width`, measuring with
/// `text_system`. Paragraphs outside the range keep their marks.
pub fn wrapParagraphs(
    text_system: anytype,
    text: []const u8,
    marks: []u8,
    width: f32,
    range: struct { from: u32, through: u32 },
) void {
    assert(text.len < marks.len);
    assert(range.from <= range.through);
    assert(range.through <= text.len);
    assert(width > 0);
    const len: u32 = @intCast(text.len);
    const before = text[0..range.from];
    var start: u32 = if (std.mem.lastIndexOfScalar(u8, before, '\n')) |newline|
        @intCast(newline + 1)
    else
        0;
    var paragraph_count: u32 = 0;
    while (paragraph_count <= len) : (paragraph_count += 1) {
        const end: u32 = if (std.mem.indexOfScalarPos(u8, text, start, '\n')) |newline|
            @intCast(newline)
        else
            len;
        wrapParagraph(text_system, text[0..end], marks, width, start);
        if (end >= range.through) break;
        start = end + 1;
    } else unreachable;
}

/// Mark the soft rows of the paragraph `paragraph[start..]`, which ends at a newline or at
/// the end of the text, clearing its stale soft marks first.
fn wrapParagraph(
    text_system: anytype,
    paragraph: []const u8,
    marks: []u8,
    width: f32,
    start: u32,
) void {
    assert(start <= paragraph.len);
    assert(start == 0 or marks[start] == mark_hard);
    const end: u32 = @intCast(paragraph.len);
    for (marks[start + 1 .. end + 1]) |*mark| {
        assert(mark.* != mark_hard);
        mark.* = mark_none;
    }
    var row = start;
    var row_count: u32 = 0;
    while (row < end) : (row_count += 1) {
        assert(row_count < end - start);
        const next = fillRow(text_system, paragraph, row, width);
        assert(next > row);
        if (next == end) break;
        marks[next] = mark_soft;
        row = next;
    }
}

/// The greedy end of the row that starts at `row_start`: as many whole units as fit, with
/// trailing spaces hanging past the edge. A unit that does not fit an empty row breaks
/// between grapheme clusters, keeping at least one cluster on the row.
fn fillRow(text_system: anytype, paragraph: []const u8, row_start: u32, width: f32) u32 {
    assert(row_start < paragraph.len);
    assert(width > 0);
    const end: u32 = @intCast(paragraph.len);
    var x: f32 = 0;
    var position = row_start;
    while (position < end) {
        const unit_end = unitEnd(paragraph, position);
        if (unit_end > position) {
            const unit = paragraph[position..unit_end];
            const room = width - x;
            if (unit.len > unit_measure_whole_bytes_max) {
                const fit = prefixFitting(text_system, unit, room);
                if (fit < unit.len) return breakUnit(position, row_start, fit);
                x += measureWidth(text_system, unit);
            } else {
                const unit_width = measureWidth(text_system, unit);
                if (unit_width > room) {
                    if (position > row_start) return position;
                    return row_start + prefixFitting(text_system, unit, room);
                }
                x += unit_width;
            }
        }
        const space_end = spaceEnd(paragraph, unit_end);
        if (space_end > unit_end) x += measureWidth(text_system, paragraph[unit_end..space_end]);
        assert(space_end > position);
        position = space_end;
    }
    return end;
}

fn breakUnit(position: u32, row_start: u32, fit: u32) u32 {
    assert(position >= row_start);
    if (position > row_start) return position;
    assert(fit > 0);
    return row_start + fit;
}

/// The largest grapheme-cluster prefix of `unit` no wider than `room`, and at least its first
/// cluster. Binary search over codepoint boundaries keeps the measurement count logarithmic.
fn prefixFitting(text_system: anytype, unit: []const u8, room: f32) u32 {
    assert(unit.len > 0);
    assert(unit.len <= std.math.maxInt(u32));
    var low: u32 = 0;
    var high: u32 = @intCast(unit.len);
    while (low < high) {
        var middle = low + (high - low + 1) / 2;
        while (middle > low and middle < unit.len and isContinuation(unit[middle])) middle -= 1;
        if (middle == low) middle = codepointEnd(unit, low);
        if (middle > high) break;
        if (measureWidth(text_system, unit[0..middle]) <= room) {
            low = middle;
        } else {
            high = middle - 1;
        }
    }
    var cluster: u32 = 0;
    var cluster_count: u32 = 0;
    while (cluster < unit.len) : (cluster_count += 1) {
        assert(cluster_count < unit.len);
        const next = clusterEnd(unit, cluster);
        if (next > low) break;
        cluster = next;
    }
    const fit = if (cluster == 0) clusterEnd(unit, 0) else cluster;
    assert(fit > 0);
    assert(fit <= unit.len);
    return fit;
}

/// The end of the break unit at `position`: `position` itself on a space, otherwise the end
/// of the run of clusters up to a space or a line-break opportunity.
fn unitEnd(paragraph: []const u8, position: u32) u32 {
    assert(position < paragraph.len);
    if (isLineSpace(paragraph[position])) return position;
    const end: u32 = @intCast(paragraph.len);
    var before = codepointAt(paragraph, position);
    var cursor = clusterEnd(paragraph, position);
    while (cursor < end) {
        if (isLineSpace(paragraph[cursor])) break;
        const after = codepointAt(paragraph, cursor);
        if (breaksBetween(before, after)) break;
        before = after;
        cursor = clusterEnd(paragraph, cursor);
    }
    assert(cursor > position);
    assert(cursor <= end);
    return cursor;
}

fn spaceEnd(paragraph: []const u8, position: u32) u32 {
    assert(position <= paragraph.len);
    var cursor = position;
    while (cursor < paragraph.len and isLineSpace(paragraph[cursor])) cursor += 1;
    assert(cursor >= position);
    return cursor;
}

/// A line may break between two clusters when either is ideographic, as UAX #14 allows for
/// CJK text, except before closing and after opening CJK punctuation.
fn breaksBetween(before: u21, after: u21) bool {
    if (closesCJK(after)) return false;
    if (opensCJK(before)) return false;
    return isIdeographic(before) or isIdeographic(after);
}

fn isIdeographic(codepoint: u21) bool {
    return (codepoint >= 0x2E80 and codepoint <= 0x9FFF) or
        (codepoint >= 0xAC00 and codepoint <= 0xD7AF) or
        (codepoint >= 0xF900 and codepoint <= 0xFAFF) or
        (codepoint >= 0xFF00 and codepoint <= 0xFFEF) or
        (codepoint >= 0x20000 and codepoint <= 0x3FFFF);
}

fn closesCJK(codepoint: u21) bool {
    return switch (codepoint) {
        0x3001, 0x3002, 0x3009, 0x300B, 0x300D, 0x300F, 0x3011, 0x3015 => true,
        0xFF01, 0xFF09, 0xFF0C, 0xFF0E, 0xFF1A, 0xFF1B, 0xFF1F => true,
        else => false,
    };
}

fn opensCJK(codepoint: u21) bool {
    return switch (codepoint) {
        0x3008, 0x300A, 0x300C, 0x300E, 0x3010, 0x3014, 0xFF08 => true,
        else => false,
    };
}

/// Codepoints that extend the cluster before them: combining marks, variation selectors,
/// emoji modifiers and tags, and the joiner that glues emoji sequences.
fn extendsCluster(codepoint: u21) bool {
    return (codepoint >= 0x0300 and codepoint <= 0x036F) or
        (codepoint >= 0x1AB0 and codepoint <= 0x1AFF) or
        (codepoint >= 0x1DC0 and codepoint <= 0x1DFF) or
        (codepoint >= 0x20D0 and codepoint <= 0x20FF) or
        codepoint == 0x200D or
        (codepoint >= 0x3099 and codepoint <= 0x309A) or
        (codepoint >= 0xFE00 and codepoint <= 0xFE0F) or
        (codepoint >= 0xFE20 and codepoint <= 0xFE2F) or
        (codepoint >= 0x1F3FB and codepoint <= 0x1F3FF) or
        (codepoint >= 0xE0020 and codepoint <= 0xE007F) or
        (codepoint >= 0xE0100 and codepoint <= 0xE01EF);
}

/// The end of the grapheme cluster at `position`, approximated by its base codepoint plus
/// extending codepoints and anything a zero-width joiner attaches.
fn clusterEnd(bytes: []const u8, position: u32) u32 {
    assert(position < bytes.len);
    var previous = codepointAt(bytes, position);
    var cursor = codepointEnd(bytes, position);
    while (cursor < bytes.len) {
        const next = codepointAt(bytes, cursor);
        if (!extendsCluster(next) and previous != 0x200D) break;
        previous = next;
        cursor = codepointEnd(bytes, cursor);
    }
    assert(cursor > position);
    assert(cursor <= bytes.len);
    return cursor;
}

fn codepointEnd(bytes: []const u8, position: u32) u32 {
    assert(position < bytes.len);
    var cursor = position + 1;
    while (cursor < bytes.len and isContinuation(bytes[cursor])) cursor += 1;
    assert(cursor > position);
    return cursor;
}

/// The codepoint at `position`, or U+FFFD where the bytes are not valid UTF-8.
fn codepointAt(bytes: []const u8, position: u32) u21 {
    assert(position < bytes.len);
    const end = codepointEnd(bytes, position);
    return std.unicode.utf8Decode(bytes[position..end]) catch 0xFFFD;
}

fn isContinuation(byte: u8) bool {
    return byte & 0xC0 == 0x80;
}

/// Test measurement: every codepoint is ten points wide, so widths are exact.
const Monospace = struct {
    fn measureText(_: Monospace, _: anytype, value: []const u8, _: anytype) !f32 {
        const count = std.unicode.utf8CountCodepoints(value) catch value.len;
        return @floatFromInt(count * 10);
    }
};

fn expectMarks(text: []const u8, marks: []const u8, expected: []const u8) !void {
    // `expected` spells each position: '.' none, '|' hard, '^' soft.
    try std.testing.expectEqual(text.len + 1, expected.len);
    for (expected, 0..) |symbol, position| {
        const mark: u8 = switch (symbol) {
            '.' => mark_none,
            '|' => mark_hard,
            '^' => mark_soft,
            else => unreachable,
        };
        try std.testing.expectEqual(mark, marks[position]);
    }
}

fn wrapAll(text: []const u8, marks: []u8, width: f32) void {
    marksReset(marks, text);
    wrapParagraphs(Monospace{}, text, marks, width, .{
        .from = 0,
        .through = @intCast(text.len),
    });
}

test "words wrap greedily with hanging spaces and newlines keep their rows" {
    // Goal: the greedy fill puts whole words on a row while they fit, lets spaces hang past
    // the edge, and starts every paragraph on its own row. Method: ten-point glyphs and a
    // fifty-point width, so a row holds five glyphs.
    var marks: [64]u8 = undefined;
    const text = "one two three\nfour  five";
    wrapAll(text, &marks, 50);
    try expectMarks(text, &marks, "....^...^.....|.....^....");
    try std.testing.expectEqual(@as(u32, 5), rowCount(&marks, text.len));
    try std.testing.expectEqual(@as(u32, 4), rowStart(&marks, 7));
    try std.testing.expectEqual(@as(u32, 8), rowStart(&marks, 8));
    try std.testing.expectEqual(@as(u32, 4), rowEnd(text, &marks, 0));
    try std.testing.expectEqual(@as(u32, 8), rowEnd(text, &marks, 4));
    try std.testing.expectEqual(@as(u32, 13), rowEnd(text, &marks, 8));
    try std.testing.expectEqual(@as(u32, 20), rowEnd(text, &marks, 14));
    try std.testing.expectEqual(@as(u32, 24), rowEnd(text, &marks, 20));
    try std.testing.expectEqual(@as(u32, 2), rowOf(&marks, 8));
    try std.testing.expectEqual(@as(u32, 1), rowOf(&marks, 7));
    try std.testing.expectEqual(@as(u32, 8), rowStartAt(&marks, text.len, 2));
    try std.testing.expectEqual(@as(u32, 14), rowStartAt(&marks, text.len, 3));
    try std.testing.expectEqual(@as(u32, 20), rowStartAt(&marks, text.len, 4));
    try std.testing.expectEqual(@as(u32, 20), rowStartAt(&marks, text.len, 9));
    try std.testing.expect(isSoftBreak(&marks, text.len, 8));
    try std.testing.expect(!isSoftBreak(&marks, text.len, 14));
}

test "an overlong word breaks between clusters and keeps at least one per row" {
    // Goal: a word wider than the row breaks inside, never splits a cluster, and still makes
    // progress when even one cluster is wider than the row.
    var marks: [64]u8 = undefined;
    const text = "abcdefgh ij";
    wrapAll(text, &marks, 30);
    try expectMarks(text, &marks, "...^..^..^..");
    const accented = "e\u{301}e\u{301}e\u{301}";
    wrapAll(accented, &marks, 20);
    try expectMarks(accented, &marks, "...^..^...");
    wrapAll("abc", &marks, 5);
    try expectMarks("abc", &marks, ".^^.");
    const family = "\u{1F469}\u{200D}\u{1F4BB}x";
    wrapAll(family, &marks, 10);
    try std.testing.expectEqual(@as(u32, 2), rowCount(&marks, family.len));
    try std.testing.expect(isSoftBreak(&marks, family.len, family.len - 1));
}

test "CJK text breaks between ideographs but not before closing punctuation" {
    var marks: [64]u8 = undefined;
    const text = "漢字漢字。漢";
    wrapAll(text, &marks, 30);
    // Rows: 漢字漢 | 字。漢 — the full stop stays with the ideograph before it.
    try std.testing.expectEqual(@as(u32, 2), rowCount(&marks, text.len));
    try std.testing.expect(isSoftBreak(&marks, text.len, 9));
    const opening = "ab「漢」";
    wrapAll(opening, &marks, 30);
    try std.testing.expectEqual(@as(u32, 2), rowCount(&marks, opening.len));
    try std.testing.expect(isSoftBreak(&marks, opening.len, 2));
    try std.testing.expect(breaksBetween('a', 0x6F22));
    try std.testing.expect(!breaksBetween('a', 'b'));
    try std.testing.expect(!breaksBetween(0x6F22, 0x3002));
    try std.testing.expect(!breaksBetween(0x300C, 0x6F22));
}

test "splicing marks matches a fresh reset and keeps marks on the new text" {
    // Goal: after any splice the hard marks equal a reset of the new text, and the soft marks
    // outside the edit move with their text. Method: replay splices on a byte model.
    var marks: [64]u8 = undefined;
    var text_buffer: [63]u8 = undefined;
    var expected: [64]u8 = undefined;
    const initial = "ab\ncd ef gh\nij";
    @memcpy(text_buffer[0..initial.len], initial);
    var len: u32 = initial.len;
    wrapAll(text_buffer[0..len], &marks, 50);
    try std.testing.expect(isSoftBreak(&marks, len, 9));
    const Splice = struct { start: u32, end: u32, value: []const u8 };
    const splices = [_]Splice{
        .{ .start = 0, .end = 0, .value = "x\n" },
        .{ .start = 4, .end = 6, .value = "" },
        .{ .start = 1, .end = 3, .value = "\n\n\n" },
        .{ .start = 0, .end = 4, .value = "" },
    };
    for (splices) |splice| {
        const soft_after = rowNext(&marks, len, splice.end);
        const tail = text_buffer[splice.end..len];
        var moved: [63]u8 = undefined;
        @memcpy(moved[0..tail.len], tail);
        marksSplice(&marks, .{
            .len_before = len,
            .start = splice.start,
            .end = splice.end,
        }, splice.value);
        @memcpy(text_buffer[splice.start..][0..splice.value.len], splice.value);
        const tail_target = splice.start + splice.value.len;
        @memcpy(text_buffer[tail_target..][0..tail.len], moved[0..tail.len]);
        len = @intCast(tail_target + tail.len);
        marksReset(&expected, text_buffer[0..len]);
        for (0..len + 1) |position| {
            if (marks[position] == mark_soft) continue;
            try std.testing.expectEqual(expected[position], marks[position]);
        }
        if (soft_after) |position| {
            const delta = @as(i64, @intCast(splice.value.len)) - (splice.end - splice.start);
            const shifted: u32 = @intCast(@as(i64, position) + delta);
            try std.testing.expect(marks[shifted] != mark_none);
        }
    }
    try std.testing.expectEqualStrings("bd ef gh\nij", text_buffer[0..len]);
}

test "rewrapping only the edited paragraphs equals wrapping everything" {
    // Goal: incremental wrap is exact. Method: a seeded random sequence of splices on mixed
    // ASCII, CJK, and newlines; after each, rewrap the touched paragraphs and compare every
    // mark with a full wrap of the same text.
    var prng = std.Random.DefaultPrng.init(0x5eed);
    const random = prng.random();
    const alphabet = [_][]const u8{ "a", "bb", " ", "  ", "\n", "漢", "longerword", "e\u{301}" };
    var text_buffer: [512]u8 = undefined;
    var marks: [513]u8 = undefined;
    var expected: [513]u8 = undefined;
    var len: u32 = 0;
    marksReset(&marks, text_buffer[0..0]);
    var step: u32 = 0;
    while (step < 2_000) : (step += 1) {
        const value = alphabet[random.uintLessThan(usize, alphabet.len)];
        var start = random.uintAtMost(u32, len);
        while (start > 0 and isContinuation(text_buffer[start])) start -= 1;
        var end = @min(len, start + random.uintAtMost(u32, 4));
        while (end < len and isContinuation(text_buffer[end])) end += 1;
        const inserted: []const u8 = if (len - (end - start) + value.len < 256) value else "";
        const tail_len = len - end;
        marksSplice(&marks, .{ .len_before = len, .start = start, .end = end }, inserted);
        const tail_target = start + @as(u32, @intCast(inserted.len));
        const tail_source = text_buffer[end..][0..tail_len];
        const tail_destination = text_buffer[tail_target..][0..tail_len];
        if (tail_target < end) {
            std.mem.copyForwards(u8, tail_destination, tail_source);
        } else {
            std.mem.copyBackwards(u8, tail_destination, tail_source);
        }
        @memcpy(text_buffer[start..][0..inserted.len], inserted);
        len = tail_target + tail_len;
        const text = text_buffer[0..len];
        wrapParagraphs(Monospace{}, text, &marks, 40, .{ .from = start, .through = tail_target });
        wrapAll(text, &expected, 40);
        try std.testing.expectEqualSlices(u8, expected[0 .. len + 1], marks[0 .. len + 1]);
    }
}
