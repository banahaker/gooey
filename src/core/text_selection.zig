//! The window's one static-text selection (`ui.Text.selectable`), resolved against the
//! rendered frame's text records. Design: docs/selectable-text.md.
//!
//! The router presses, drags, copies, and clears it inside the drain with no text
//! measurement: emit records every drawn grapheme-cluster boundary of a selectable text as
//! a stop, so a point maps to a byte offset by scanning one line's stops. Emit validates the
//! selection on every frame it builds and draws its highlight.
//!
//! Resource sketch: the selection is one value in the `Window`. A press or drag step scans
//! the frame's text hits (at most `records.text_hit_count_frame_max`) and one line's stops; a
//! word or paragraph range scans at most one paragraph's bytes; a copy writes the selected
//! bytes once; emit hashes the selected text's prefix once per frame. Nothing allocates.

const std = @import("std");
const records = @import("records.zig");
const id_mod = @import("id.zig");

const assert = std.debug.assert;

const ElementId = id_mod.ElementId;
const Frame = records.Frame;
const TextHit = records.TextHit;
const TextLine = records.TextLine;
const index_none = records.index_none;

pub const Point = struct { x: f32, y: f32 };

pub const Mode = enum(u8) { char, word, line };

pub const Range = struct { start: u32, end: u32 };

pub const TextSelection = struct {
    /// The selected text, or `.root` when nothing is selected.
    id: ElementId,
    anchor: u32,
    head: u32,
    mode: Mode,
    /// The word or paragraph the gesture pressed, kept whole while a drag extends it.
    origin: Range,
    /// Hash of the text's bytes `[0, end())` when the selection was last set. A frame whose
    /// text no longer starts with them clears it, so appending to a text keeps it.
    prefix_hash: u64,
    /// A press holds the pointer and drags extend the selection until release.
    dragging: bool,
    /// The drag left the press's click slop, so the press no longer clicks.
    moved: bool,
    press: Point,
    /// Set while emit builds a frame that still shows the selected text.
    seen: bool,

    pub const none: TextSelection = .{
        .id = .root,
        .anchor = 0,
        .head = 0,
        .mode = .char,
        .origin = .{ .start = 0, .end = 0 },
        .prefix_hash = 0,
        .dragging = false,
        .moved = false,
        .press = .{ .x = 0, .y = 0 },
        .seen = false,
    };

    pub fn active(self: *const TextSelection) bool {
        if (self.id == .root) assert(self.anchor == 0 and self.head == 0);
        return self.id != .root;
    }

    pub fn start(self: *const TextSelection) u32 {
        return @min(self.anchor, self.head);
    }

    pub fn end(self: *const TextSelection) u32 {
        return @max(self.anchor, self.head);
    }

    /// The selected byte range of text `id`, or null when it holds no selection.
    pub fn rangeOf(self: *const TextSelection, id: ElementId) ?Range {
        if (!self.active() or self.id != id) return null;
        if (self.anchor == self.head) return null;
        return .{ .start = self.start(), .end = self.end() };
    }
};

pub fn prefixHash(text: []const u8, end: u32) u64 {
    assert(end <= text.len);
    return std.hash.Wyhash.hash(0x5e1ec7ab1e, text[0..end]);
}

/// The selectable text under `point` that sits directly in hit record `target`, the
/// topmost record there, or at the top level when `target` is `index_none`. A text behind
/// a later record or behind an open modal never takes the press.
pub fn textAt(frame: *const Frame, point: Point, target: u32) ?u32 {
    assert(frame.text_hit_count <= frame.text_hits.len);
    assert(target == index_none or target < frame.hit_count);
    assert(frame.modal_text_start <= frame.text_hit_count);
    var index = frame.text_hit_count;
    while (index > frame.modal_text_start) {
        index -= 1;
        const hit = &frame.text_hits[index];
        if (hit.parent != target) continue;
        if (!hit.visible.contains(point.x, point.y)) continue;
        if (hit.lines_count == 0) continue;
        return index;
    }
    return null;
}

pub fn findText(frame: *const Frame, id: ElementId) ?u32 {
    assert(id != .root);
    for (frame.text_hits[0..frame.text_hit_count], 0..) |*hit, index| {
        if (hit.id == id) return @intCast(index);
    }
    return null;
}

/// Where a point falls in a text: `caret` is the nearest drawn boundary, `char_at` the start
/// of the cluster drawn under the point (the last cluster past a line's end).
pub const TextPoint = struct { caret: u32, char_at: u32 };

/// Maps a point to the text's drawn boundaries: the line under it by y, clamped to the
/// first and last drawn lines, then the nearest stop by x.
pub fn pointIn(frame: *const Frame, hit: *const TextHit, point: Point) TextPoint {
    assert(hit.lines_count > 0);
    assert(hit.pitch > 0);
    const lines = frame.textLines(hit);
    var line = &lines[lines.len - 1];
    for (lines) |*candidate| {
        if (point.y < candidate.top + hit.pitch) {
            line = candidate;
            break;
        }
    }
    const stops = frame.textStops(line);
    assert(stops.len > 0);
    if (point.x <= stops[0].x) return .{ .caret = stops[0].offset, .char_at = stops[0].offset };
    var index: u32 = 1;
    while (index < stops.len) : (index += 1) {
        const before = stops[index - 1];
        const after = stops[index];
        if (point.x < after.x) {
            const caret = if (point.x - before.x <= after.x - point.x) before else after;
            return .{ .caret = caret.offset, .char_at = before.offset };
        }
    }
    const last = stops[stops.len - 1];
    const char_at = if (stops.len > 1) stops[stops.len - 2].offset else last.offset;
    return .{ .caret = last.offset, .char_at = char_at };
}

/// The range a press or drag point selects in `mode`.
pub fn rangeAt(text: []const u8, mode: Mode, at: TextPoint) Range {
    assert(at.caret <= text.len);
    assert(at.char_at <= text.len);
    return switch (mode) {
        .char => .{ .start = at.caret, .end = at.caret },
        .word => wordAt(text, at.char_at),
        .line => paragraphAt(text, at.char_at),
    };
}

/// The run of spaces or of other characters holding byte `char_at`, within its paragraph.
fn wordAt(text: []const u8, char_at: u32) Range {
    assert(char_at <= text.len);
    const paragraph = paragraphBounds(text, char_at);
    if (paragraph.start == paragraph.end) return paragraph;
    const at = @min(char_at, paragraph.end - 1);
    const space = isWordSpace(text[at]);
    var first = at;
    while (first > paragraph.start and isWordSpace(text[first - 1]) == space) first -= 1;
    var last = at + 1;
    while (last < paragraph.end and isWordSpace(text[last]) == space) last += 1;
    assert(first < last);
    assert(last <= paragraph.end);
    return .{ .start = first, .end = last };
}

/// The paragraph holding `char_at` and the newline that ends it, as a triple click selects.
fn paragraphAt(text: []const u8, char_at: u32) Range {
    const paragraph = paragraphBounds(text, char_at);
    const end = if (paragraph.end < text.len) paragraph.end + 1 else paragraph.end;
    assert(paragraph.start <= end);
    return .{ .start = paragraph.start, .end = end };
}

/// The paragraph around byte `index`, without its newline.
fn paragraphBounds(text: []const u8, index: u32) Range {
    assert(index <= text.len);
    const before = text[0..index];
    const first: u32 = if (std.mem.lastIndexOfScalar(u8, before, '\n')) |newline|
        @intCast(newline + 1)
    else
        0;
    const last: u32 = if (std.mem.indexOfScalarPos(u8, text, index, '\n')) |newline|
        @intCast(newline)
    else
        @intCast(text.len);
    assert(first <= last);
    return .{ .start = first, .end = last };
}

fn isWordSpace(byte: u8) bool {
    return byte == ' ' or byte == '\t' or byte == '\r';
}

/// Extends from the pressed range to the range under the pointer, keeping the pressed word
/// or paragraph whole, as a text field's drag does.
pub fn extend(selection: *TextSelection, hit: Range) void {
    assert(selection.active());
    assert(hit.start <= hit.end);
    const origin = selection.origin;
    assert(origin.start <= origin.end);
    if (hit.start < origin.start) {
        selection.anchor = origin.end;
        selection.head = hit.start;
    } else {
        selection.anchor = origin.start;
        selection.head = @max(hit.end, origin.end);
    }
    assert(selection.anchor <= @max(origin.end, hit.end));
}

/// The x of byte `offset` on a drawn line: its stop, or the last stop before it.
pub fn stopX(stops: []const records.TextStop, offset: u32) f32 {
    assert(stops.len > 0);
    var x = stops[0].x;
    for (stops) |stop| {
        if (stop.offset > offset) break;
        x = stop.x;
    }
    assert(std.math.isFinite(x));
    return x;
}

const testing = std.testing;

const TestFrame = struct {
    frame: Frame,

    fn init(self: *TestFrame) !void {
        try self.frame.initInPlace(testing.allocator, &.{
            .paint_record_count_max = 1,
            .hit_record_count_max = 1,
            .text_hit_count_max = 2,
            .text_line_count_max = 4,
            .text_stop_count_max = 32,
            .handler_count_max = 1,
            .a11y_node_count_max = 1,
            .announcements = .{ .polite_pending_max = 1, .message_bytes_max = 8 },
            .text_bytes_max = 64,
            .mesh_point_count_max = 0,
            .params_slot_count_max = 0,
            .params_stride = 0,
        });
    }

    /// Records `text` as drawn lines split at `breaks`, ten points per byte from x = 0, on
    /// rows twenty points apart.
    fn addText(self: *TestFrame, id: ElementId, text: []const u8, breaks: []const u32) !u32 {
        const frame = &self.frame;
        const range = frame.copyText(text);
        const index = frame.appendTextHit(.{
            .id = id,
            .text = range,
            .visible = .{ .x = 0, .y = 0, .width = 200, .height = 100 },
            .parent = index_none,
            .fragment = 0,
            .pitch = 20,
            .lines_start = frame.text_line_count,
            .lines_count = 0,
        });
        var line_start: u32 = 0;
        for (0..breaks.len + 1) |line_index| {
            const line_end: u32 = if (line_index < breaks.len)
                breaks[line_index]
            else
                @intCast(text.len);
            frame.appendTextLine(.{
                .start = line_start,
                .length = line_end - line_start,
                .top = @as(f32, @floatFromInt(line_index)) * 20,
                .stops_start = frame.text_stop_count,
                .stops_count = 0,
            });
            var offset = line_start;
            while (offset <= line_end) : (offset += 1) {
                const x: f32 = @floatFromInt((offset - line_start) * 10);
                frame.appendTextStop(.{ .offset = offset, .x = x });
            }
            line_start = line_end;
        }
        return index;
    }
};

test "a point maps to the nearest drawn boundary on the line under it" {
    // Goal: offsets come from the recorded stops alone. Method: a text drawn as two lines,
    // "hello " and "world", at ten points per byte; points on, between, and past each line.
    var t: TestFrame = undefined;
    try t.init();
    defer t.frame.deinit(testing.allocator);
    const index = try t.addText(@fromBackingInt(@intCast(7)), "hello world", &.{6});
    const hit = &t.frame.text_hits[index];
    try testing.expectEqual(TextPoint{ .caret = 0, .char_at = 0 }, pointIn(&t.frame, hit, .{
        .x = -5,
        .y = 5,
    }));
    try testing.expectEqual(TextPoint{ .caret = 1, .char_at = 0 }, pointIn(&t.frame, hit, .{
        .x = 6,
        .y = 5,
    }));
    try testing.expectEqual(TextPoint{ .caret = 2, .char_at = 1 }, pointIn(&t.frame, hit, .{
        .x = 16,
        .y = 5,
    }));
    try testing.expectEqual(TextPoint{ .caret = 9, .char_at = 8 }, pointIn(&t.frame, hit, .{
        .x = 26,
        .y = 25,
    }));
    try testing.expectEqual(TextPoint{ .caret = 11, .char_at = 10 }, pointIn(&t.frame, hit, .{
        .x = 500,
        .y = 500,
    }));
    try testing.expectEqual(@as(?u32, index), textAt(&t.frame, .{ .x = 5, .y = 5 }, index_none));
    try testing.expectEqual(@as(?u32, null), textAt(&t.frame, .{ .x = 5, .y = 150 }, index_none));
    try testing.expectEqual(@as(?u32, index), findText(&t.frame, @fromBackingInt(@intCast(7))));
    try testing.expectEqual(@as(f32, 30), stopX(t.frame.textStops(&t.frame.text_lines[1]), 9));
}

test "words and paragraphs select within newlines and drags keep the pressed range" {
    const text = "one  two\nthree";
    try testing.expectEqual(Range{ .start = 0, .end = 3 }, rangeAt(text, .word, .{
        .caret = 1,
        .char_at = 1,
    }));
    try testing.expectEqual(Range{ .start = 3, .end = 5 }, rangeAt(text, .word, .{
        .caret = 4,
        .char_at = 3,
    }));
    try testing.expectEqual(Range{ .start = 5, .end = 8 }, rangeAt(text, .word, .{
        .caret = 8,
        .char_at = 8,
    }));
    try testing.expectEqual(Range{ .start = 0, .end = 9 }, rangeAt(text, .line, .{
        .caret = 2,
        .char_at = 2,
    }));
    try testing.expectEqual(Range{ .start = 9, .end = 14 }, rangeAt(text, .line, .{
        .caret = 14,
        .char_at = 14,
    }));
    try testing.expectEqual(Range{ .start = 4, .end = 4 }, rangeAt("one\n\n", .word, .{
        .caret = 4,
        .char_at = 4,
    }));

    var selection = TextSelection.none;
    selection.id = @fromBackingInt(@intCast(3));
    selection.origin = .{ .start = 5, .end = 8 };
    extend(&selection, .{ .start = 9, .end = 14 });
    try testing.expectEqual(Range{ .start = 5, .end = 14 }, selection.rangeOf(@fromBackingInt(@intCast(3))).?);
    extend(&selection, .{ .start = 0, .end = 3 });
    try testing.expectEqual(@as(u32, 8), selection.anchor);
    try testing.expectEqual(@as(u32, 0), selection.head);
    extend(&selection, .{ .start = 6, .end = 6 });
    try testing.expectEqual(Range{ .start = 5, .end = 8 }, selection.rangeOf(@fromBackingInt(@intCast(3))).?);
    try testing.expectEqual(@as(?Range, null), selection.rangeOf(@fromBackingInt(@intCast(4))));
}

test "a frame holds exactly its text record budgets" {
    // Goal: the three text pools fill to capacity and count what they hold. Method: fill the
    // test frame's two hits, four lines, and thirty-two stops; the exhaustion panic itself is
    // covered by the fail-fast check `core-text-stop-count`.
    var t: TestFrame = undefined;
    try t.init();
    defer t.frame.deinit(testing.allocator);
    _ = try t.addText(@fromBackingInt(@intCast(1)), "abcdefghijklm", &.{ 4, 9 });
    _ = try t.addText(@fromBackingInt(@intCast(2)), "abcdefghijklmno", &.{});
    try testing.expectEqual(@as(u32, 2), t.frame.text_hit_count);
    try testing.expectEqual(@as(u32, 4), t.frame.text_line_count);
    try testing.expectEqual(@as(u32, 32), t.frame.text_stop_count);
}
