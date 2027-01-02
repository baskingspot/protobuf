//! Complete-input JSON for the ProtoJSON decoder. The schema walks known
//! containers. Only a skipped value needs a stack for arbitrary nesting.

const std = @import("std");
const ascii = std.ascii;
const BitStack = std.BitStack;
const fmt = std.fmt;
const mem = std.mem;
const Allocator = mem.Allocator;
const simd = std.simd;
const unicode = std.unicode;

const Cursor = @This();

rest: []const u8,

pub const Error = Allocator.Error || error{
    SyntaxError,
    UnexpectedEndOfInput,
    UnexpectedToken,
    ValueTooLong,
};

pub const Container = enum(u1) { object, array };

pub const Text = union(enum) {
    borrowed: []const u8,
    owned: []u8,

    pub fn slice(text: Text) []const u8 {
        return switch (text) {
            .borrowed, .owned => |s| s,
        };
    }

    pub fn release(text: Text, gpa: Allocator) void {
        if (text == .owned) gpa.free(text.owned);
    }

    pub fn take(text: Text, gpa: Allocator) Allocator.Error![]const u8 {
        return switch (text) {
            .borrowed => |s| gpa.dupe(u8, s),
            .owned => |s| s,
        };
    }
};

pub const Value = union(enum) {
    object,
    array,
    null,
    boolean: bool,
    number: []const u8,
    string: Text,

    pub fn release(v: Value, gpa: Allocator) void {
        if (v == .string) v.string.release(gpa);
    }
};

pub fn init(input: []const u8) Cursor {
    return .{ .rest = input };
}

pub fn end(c: *Cursor) Error!void {
    c.whitespace();
    if (c.rest.len != 0) return error.SyntaxError;
}

// RFC 8259 section 2 permits only these four whitespace bytes.
fn whitespace(c: *Cursor) void {
    while (c.rest.len != 0) switch (c.rest[0]) {
        ' ', '\n', '\r', '\t' => c.rest = c.rest[1..],
        else => break,
    };
}

fn byte(c: *const Cursor) Error!u8 {
    if (c.rest.len == 0) return error.UnexpectedEndOfInput;
    return c.rest[0];
}

fn eat(c: *Cursor, ch: u8) bool {
    if (c.rest.len == 0 or c.rest[0] != ch) return false;
    c.rest = c.rest[1..];
    return true;
}

fn literal(c: *Cursor, comptime word: []const u8) Error!void {
    inline for (word) |ch| {
        if (try c.byte() != ch) return error.SyntaxError;
        c.rest = c.rest[1..];
    }
}

// Check the name against the schema before the colon. An unknown name
// remains UnknownField even when the rest of the member is malformed.
pub fn colon(c: *Cursor) Error!void {
    c.whitespace();
    try c.literal(":");
}

pub fn more(c: *Cursor, kind: Container, first: bool) Error!bool {
    c.whitespace();
    const close: u8 = if (kind == .object) '}' else ']';
    if (c.eat(close)) return false;
    if (!first) try c.literal(",");
    // After a comma the caller must read a key or value, never a close.
    return true;
}

pub fn key(c: *Cursor, gpa: ?Allocator) Error!Text {
    c.whitespace();
    if (try c.byte() != '"') return error.SyntaxError;
    return c.string(gpa);
}

pub fn peek(c: *Cursor) Error!std.meta.Tag(Value) {
    c.whitespace();
    return switch (try c.byte()) {
        '{' => .object,
        '[' => .array,
        'n' => .null,
        't', 'f' => .boolean,
        '-', '0'...'9' => .number,
        '"' => .string,
        else => error.SyntaxError,
    };
}

pub fn takeNull(c: *Cursor) Error!bool {
    if (try c.peek() != .null) return false;
    try c.literal("null");
    return true;
}

// A null allocator validates strings without materializing their contents.
// For a container this consumes only the open delimiter.
pub fn value(c: *Cursor, gpa: ?Allocator) Error!Value {
    switch (try c.peek()) {
        .object => {
            c.rest = c.rest[1..];
            return .object;
        },
        .array => {
            c.rest = c.rest[1..];
            return .array;
        },
        .null => {
            try c.literal("null");
            return .null;
        },
        .boolean => {
            const yes = c.rest[0] == 't';
            if (yes) try c.literal("true") else try c.literal("false");
            return .{ .boolean = yes };
        },
        .number => return .{ .number = try c.number() },
        .string => return .{ .string = try c.string(gpa) },
    }
}

pub fn quoted(c: *Cursor, gpa: Allocator) Error!Text {
    const v = try c.value(gpa);
    if (v != .string) return error.UnexpectedToken;
    return v.string;
}

// The stack holds one bit per open container. Each pass consumes at least
// one byte. Unknown fields cannot force recursion on the native stack.
pub fn skip(c: *Cursor, gpa: Allocator) Error!void {
    var stack: BitStack = .init(gpa);
    defer stack.deinit();
    while (true) {
        var first = true;
        switch (try c.value(null)) {
            .object => try stack.push(@backingInt(Container.object)),
            .array => try stack.push(@backingInt(Container.array)),
            else => first = false,
        }
        while (stack.bit_len != 0) {
            const kind: Container = @fromBackingInt(stack.peek());
            if (try c.more(kind, first)) {
                if (kind == .object) {
                    _ = try c.key(null);
                    try c.colon();
                }
                break;
            }
            _ = stack.pop();
            first = false;
        } else return;
    }
}

// RFC 8259 section 6. The schema decides how to interpret the lexeme.
fn number(c: *Cursor) Error![]const u8 {
    const start = c.rest;
    _ = c.eat('-');
    if (!c.eat('0')) try c.digits();
    if (c.eat('.')) try c.digits();
    if (c.eat('e') or c.eat('E')) {
        if (!c.eat('-')) _ = c.eat('+');
        try c.digits();
    }
    return start[0 .. start.len - c.rest.len];
}

fn digits(c: *Cursor) Error!void {
    if (!ascii.isDigit(try c.byte())) return error.SyntaxError;
    while (c.rest.len != 0 and ascii.isDigit(c.rest[0])) c.rest = c.rest[1..];
}

// Preserve the limit on a token that needs an unescape buffer. A slice
// of plain input never needs that buffer, regardless of its length.
const max_unescaped_len = 4 * 1024 * 1024;

fn string(c: *Cursor, gpa: ?Allocator) Error!Text {
    c.rest = c.rest[1..];
    const start = c.rest;
    var removed: usize = 0;
    while (true) {
        c.rest = c.rest[plainPrefix(c.rest)..];
        const len = start.len - c.rest.len;
        switch (try c.byte()) {
            '"' => {
                c.rest = c.rest[1..];
                if (removed == 0) return .{ .borrowed = start[0..len] };
                // A single leading quote, slash or backslash escape leaves
                // the contents contiguous after its first backslash.
                if (removed == 1 and start[0] == '\\') switch (start[1]) {
                    '"', '/', '\\' => return .{ .borrowed = start[1..len] },
                    else => {},
                };
                const size = len - removed;
                if (size > max_unescaped_len) return error.ValueTooLong;
                const alloc = gpa orelse return .{ .borrowed = "" };
                const out = try alloc.alloc(u8, size);
                errdefer alloc.free(out);
                try unescape(start[0..len], out);
                return .{ .owned = out };
            },
            '\\' => {
                if (len - removed > max_unescaped_len) return error.ValueTooLong;
                var buf: [4]u8 = undefined;
                const before = c.rest.len;
                const n = try c.escape(&buf);
                removed += before - c.rest.len - n;
                if (start.len - c.rest.len - removed > max_unescaped_len) return error.ValueTooLong;
            },
            0...0x1f => return error.SyntaxError,
            else => try c.utf8(),
        }
    }
}

// RFC 8259 section 7. Stop before a quote, escape, control or UTF-8 byte.
fn plainPrefix(text: []const u8) usize {
    var rest = text;
    if (simd.suggestVectorLength(u8)) |width| {
        const Block = @Vector(width, u8);
        while (rest.len >= width) : (rest = rest[width..]) {
            const bytes: Block = rest[0..width].*;
            const stop = (bytes == @as(Block, @splat('"'))) | (bytes == @as(Block, @splat('\\'))) |
                (bytes < @as(Block, @splat(0x20))) | (bytes >= @as(Block, @splat(0x80)));
            if (@reduce(.Or, stop)) break;
        }
    }
    for (rest, text.len - rest.len..) |ch, i| switch (ch) {
        '"', '\\', 0...0x1f, 0x80...0xff => return i,
        else => {},
    };
    return text.len;
}

fn utf8(c: *Cursor) Error!void {
    const first = c.rest[0];
    if (first < 0xc2 or first > 0xf4) return error.SyntaxError;
    const n = unicode.utf8ByteSequenceLength(first) catch return error.SyntaxError;
    if (c.rest.len < n) {
        // Only a valid prefix counts as truncated. After the second byte
        // every valid prefix admits 0x80 for all absent continuation bytes.
        if (c.rest.len > 1) {
            var full: [4]u8 = @splat(0x80);
            @memcpy(full[0..c.rest.len], c.rest);
            if (!unicode.utf8ValidateSlice(full[0..n])) return error.SyntaxError;
        }
        return error.UnexpectedEndOfInput;
    }
    if (!unicode.utf8ValidateSlice(c.rest[0..n])) return error.SyntaxError;
    c.rest = c.rest[n..];
}

// Only escaped strings need a second pass. Copy spans directly into the
// exact allocation that the caller can retain or free.
fn unescape(raw: []const u8, out: []u8) Error!void {
    var c: Cursor = .init(raw);
    var dest = out;
    while (mem.findScalar(u8, c.rest, '\\')) |i| {
        @memcpy(dest[0..i], c.rest[0..i]);
        c.rest = c.rest[i..];
        var buf: [4]u8 = undefined;
        const n = try c.escape(&buf);
        @memcpy(dest[i..][0..n], buf[0..n]);
        dest = dest[i + n ..];
    }
    @memcpy(dest, c.rest);
}

fn escape(c: *Cursor, buf: *[4]u8) Error!u3 {
    c.rest = c.rest[1..];
    const ch = try c.byte();
    c.rest = c.rest[1..];
    buf[0] = switch (ch) {
        '"', '\\', '/' => ch,
        'b' => 8,
        'f' => 12,
        'n' => '\n',
        'r' => '\r',
        't' => '\t',
        'u' => {
            const first = try c.codeUnit(.first);
            var cp: u21 = first;
            if (unicode.utf16IsHighSurrogate(first)) {
                try c.literal("\\u");
                const second = try c.codeUnit(.low);
                cp = unicode.utf16DecodeSurrogatePair(&.{ first, second }) catch
                    return error.SyntaxError;
            }
            return unicode.utf8Encode(cp, buf) catch error.SyntaxError;
        },
        else => return error.SyntaxError,
    };
    return 1;
}

fn codeUnit(c: *Cursor, comptime part: enum { first, low }) Error!u16 {
    var unit: u16 = 0;
    for (0..4) |i| {
        const digit = fmt.charToDigit(try c.byte(), 16) catch return error.SyntaxError;
        // Reject an impossible low half even if the input stops mid-escape.
        if (part == .low) {
            if (i == 0 and digit != 0xd) return error.SyntaxError;
            if (i == 1 and digit < 0xc) return error.SyntaxError;
        }
        unit = (unit << 4) | digit;
        c.rest = c.rest[1..];
    }
    return unit;
}
