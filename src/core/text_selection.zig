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

/// One end of a selection: byte `offset`, on a cluster boundary, of the text `id`.
pub const End = struct {
    id: ElementId,
    offset: u32,

    pub const none: End = .{ .id = .root, .offset = 0 };
};

/// A selection runs from `anchor`, where the press landed, to `head`, where the pointer is,
/// over every selectable text between them in tree order within one fragment (the window's
/// content or one layer), as a browser's selection runs over a document.
pub const TextSelection = struct {
    anchor: End,
    head: End,
    mode: Mode,
    /// The word or paragraph the gesture pressed in the anchor's text, kept whole while a
    /// drag extends the selection.
    origin: Range,
    /// The fragment both ends are in.
    fragment: u8,
    /// Hashes of each end's text bytes before its offset when the selection was last set. A
    /// frame whose text no longer starts with them clears it, so appending keeps it.
    anchor_hash: u64,
    head_hash: u64,
    /// A press holds the pointer and drags extend the selection until release.
    dragging: bool,
    /// The drag left the press's click slop, so the press no longer clicks.
    moved: bool,
    press: Point,
    /// Emit's walk over one frame: which ends it drew, and whether it is between them.
    anchor_seen: bool,
    head_seen: bool,
    emit_open: bool,

    pub const none: TextSelection = .{
        .anchor = .none,
        .head = .none,
        .mode = .char,
        .origin = .{ .start = 0, .end = 0 },
        .fragment = 0,
        .anchor_hash = 0,
        .head_hash = 0,
        .dragging = false,
        .moved = false,
        .press = .{ .x = 0, .y = 0 },
        .anchor_seen = false,
        .head_seen = false,
        .emit_open = false,
    };

    pub fn active(self: *const TextSelection) bool {
        if (self.anchor.id == .root) assert(self.head.id == .root);
        return self.anchor.id != .root;
    }

    pub fn collapsed(self: *const TextSelection) bool {
        assert(self.active());
        return self.anchor.id == self.head.id and self.anchor.offset == self.head.offset;
    }

    /// Emit calls this once per selectable text, in tree order: the bytes of a text of
    /// `len` bytes that the selection covers, if any. A text with one end covers from or to
    /// that end, by whether the walk is already between the ends.
    pub fn emitRange(self: *TextSelection, id: ElementId, len: u32) ?Range {
        if (!self.active()) return null;
        const is_anchor = id == self.anchor.id;
        const is_head = id == self.head.id;
        if (is_anchor and is_head) {
            const first = @min(self.anchor.offset, self.head.offset);
            const last = @max(self.anchor.offset, self.head.offset);
            return if (first < last) .{ .start = first, .end = @min(last, len) } else null;
        }
        if (is_anchor or is_head) {
            const offset = @min(if (is_anchor) self.anchor.offset else self.head.offset, len);
            self.emit_open = !self.emit_open;
            const range: Range = if (self.emit_open)
                .{ .start = offset, .end = len }
            else
                .{ .start = 0, .end = offset };
            return if (range.start < range.end) range else null;
        }
        if (self.emit_open and len > 0) return .{ .start = 0, .end = len };
        return null;
    }
};

/// Where an end sits in a frame: its text's index among the text hits, then its offset.
pub const Position = struct {
    index: u32,
    offset: u32,

    pub fn before(self: Position, other: Position) bool {
        if (self.index != other.index) return self.index < other.index;
        return self.offset < other.offset;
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

/// Extends from the pressed range in the anchor's text, at index `anchor_index`, to the
/// range `hit` in the text at `hit_index`, keeping the pressed word or paragraph whole, as a
/// text field's drag does.
pub fn extend(
    selection: *TextSelection,
    frame: *const Frame,
    anchor_index: u32,
    hit_index: u32,
    hit: Range,
) void {
    assert(selection.active());
    assert(hit.start <= hit.end);
    assert(anchor_index < frame.text_hit_count);
    assert(hit_index < frame.text_hit_count);
    const origin = selection.origin;
    assert(origin.start <= origin.end);
    const anchor_id = frame.text_hits[anchor_index].id;
    const hit_id = frame.text_hits[hit_index].id;
    assert(anchor_id == selection.anchor.id);
    const origin_start: Position = .{ .index = anchor_index, .offset = origin.start };
    const origin_end: Position = .{ .index = anchor_index, .offset = origin.end };
    const hit_start: Position = .{ .index = hit_index, .offset = hit.start };
    const hit_end: Position = .{ .index = hit_index, .offset = hit.end };
    if (hit_start.before(origin_start)) {
        selection.anchor = .{ .id = anchor_id, .offset = origin.end };
        selection.head = .{ .id = hit_id, .offset = hit.start };
    } else {
        selection.anchor = .{ .id = anchor_id, .offset = origin.start };
        selection.head = if (origin_end.before(hit_end))
            .{ .id = hit_id, .offset = hit.end }
        else
            .{ .id = anchor_id, .offset = origin.end };
    }
    assert(selection.anchor.id == anchor_id);
}

/// The selectable text in `fragment` nearest `point`: one whose visible box holds it, or
/// else the one nearest by y, then by x. Texts with no drawn line are skipped.
pub fn textNear(frame: *const Frame, point: Point, fragment: u8) ?u32 {
    var best: ?u32 = null;
    var best_dy: f32 = std.math.inf(f32);
    var best_dx: f32 = std.math.inf(f32);
    var index = frame.modal_text_start;
    while (index < frame.text_hit_count) : (index += 1) {
        const hit = &frame.text_hits[index];
        if (hit.fragment != fragment or hit.lines_count == 0) continue;
        const box = hit.visible;
        const dy = gap(point.y, box.y, box.y + box.height);
        const dx = gap(point.x, box.x, box.x + box.width);
        if (dy < best_dy or (dy == best_dy and dx < best_dx)) {
            best = index;
            best_dy = dy;
            best_dx = dx;
        }
    }
    if (best) |found| assert(frame.text_hits[found].fragment == fragment);
    return best;
}

fn gap(value: f32, low: f32, high: f32) f32 {
    assert(low <= high);
    if (value < low) return low - value;
    if (value > high) return value - high;
    return 0;
}

/// What goes between two selected texts when they are copied: a newline when the second
/// starts below the first, else a space unless either side already has whitespace there.
pub fn separator(before: *const TextHit, before_text: []const u8, after: *const TextHit, after_text: []const u8) []const u8 {
    const before_bottom = before.bounds.y + before.bounds.height;
    if (after.bounds.y >= before_bottom - 0.5) return "\n";
    if (before_text.len > 0 and std.ascii.isWhitespace(before_text[before_text.len - 1])) return "";
    if (after_text.len > 0 and std.ascii.isWhitespace(after_text[0])) return "";
    return " ";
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
        const top: f32 = @floatFromInt(frame.text_hit_count * 100);
        const box: records.Rect = .{ .x = 0, .y = top, .width = 200, .height = 100 };
        const index = frame.appendTextHit(.{
            .id = id,
            .text = range,
            .bounds = box,
            .visible = box,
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
                .top = top + @as(f32, @floatFromInt(line_index)) * 20,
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
}

test "a selection extends across texts in tree order and emit walks it in that order" {
    // Goal: ends compare by text index, then offset, and the pressed word stays whole.
    // Method: two texts; extend forward into the second, back before the word, and inside
    // it; then walk three texts as emit does with the ends reversed.
    var t: TestFrame = undefined;
    try t.init();
    defer t.frame.deinit(testing.allocator);
    const first = try t.addText(@fromBackingInt(@intCast(1)), "one two", &.{});
    const second = try t.addText(@fromBackingInt(@intCast(2)), "three four", &.{});
    var selection = TextSelection.none;
    selection.anchor = .{ .id = @fromBackingInt(@intCast(1)), .offset = 4 };
    selection.head = selection.anchor;
    selection.origin = .{ .start = 4, .end = 7 };
    extend(&selection, &t.frame, first, second, .{ .start = 6, .end = 10 });
    try testing.expectEqual(End{ .id = @fromBackingInt(@intCast(1)), .offset = 4 }, selection.anchor);
    try testing.expectEqual(End{ .id = @fromBackingInt(@intCast(2)), .offset = 10 }, selection.head);
    extend(&selection, &t.frame, first, first, .{ .start = 0, .end = 3 });
    try testing.expectEqual(End{ .id = @fromBackingInt(@intCast(1)), .offset = 7 }, selection.anchor);
    try testing.expectEqual(End{ .id = @fromBackingInt(@intCast(1)), .offset = 0 }, selection.head);
    extend(&selection, &t.frame, first, first, .{ .start = 5, .end = 5 });
    try testing.expectEqual(End{ .id = @fromBackingInt(@intCast(1)), .offset = 4 }, selection.anchor);
    try testing.expectEqual(End{ .id = @fromBackingInt(@intCast(1)), .offset = 7 }, selection.head);
    try testing.expect(!selection.collapsed());

    selection.anchor = .{ .id = @fromBackingInt(@intCast(2)), .offset = 6 };
    selection.head = .{ .id = @fromBackingInt(@intCast(1)), .offset = 4 };
    try testing.expectEqual(Range{ .start = 4, .end = 7 }, selection.emitRange(@fromBackingInt(@intCast(1)), 7).?);
    try testing.expectEqual(Range{ .start = 0, .end = 5 }, selection.emitRange(@fromBackingInt(@intCast(3)), 5).?);
    try testing.expectEqual(Range{ .start = 0, .end = 6 }, selection.emitRange(@fromBackingInt(@intCast(2)), 10).?);
    try testing.expectEqual(@as(?Range, null), selection.emitRange(@fromBackingInt(@intCast(4)), 5));
    try testing.expect(!selection.emit_open);

    const above = t.frame.text_hits[first];
    const below = t.frame.text_hits[second];
    try testing.expectEqualStrings("\n", separator(&above, "one", &below, "two"));
    var beside = below;
    beside.bounds.y = above.bounds.y;
    try testing.expectEqualStrings(" ", separator(&above, "one", &beside, "two"));
    try testing.expectEqualStrings("", separator(&above, "one ", &beside, "two"));
    try testing.expectEqual(@as(?u32, second), textNear(&t.frame, .{ .x = 500, .y = 150 }, 0));
    try testing.expectEqual(@as(?u32, first), textNear(&t.frame, .{ .x = 5, .y = -40 }, 0));
    try testing.expectEqual(@as(?u32, null), textNear(&t.frame, .{ .x = 5, .y = 5 }, 1));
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
