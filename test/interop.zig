//! The typed layer against bytes `protoc` wrote.
//!
//! `data/interop/interop.proto` and its `All.txt` text-format message describe
//! every wire shape this library claims to carry. `data/fixtures.txtar` holds
//! `protoc --encode=interop.All` over them, and `just proto` regenerates it.
//! These tests encode the same values and expect those bytes, decode those
//! bytes and expect those values, and re-encode to the same bytes.
//!
//! The JSON beside it, in `data/json.txtar`, is the same set of messages as
//! `google.protobuf`'s `json_format` prints them, so the JSON side of each
//! message is checked against the reference implementation too.

const std = @import("std");
const testing = std.testing;

const pb = @import("protobuf");
const testingx = @import("testingx");

const json_eql = @import("json_fixtures.zig");

/// A case name is what JSON writes for the value, so it is the `.proto` name.
const EnumKind = enum(i32) {
    UNKNOWN = 0,
    FIRST = 1,
    SECOND = 2,
};

const Inner = struct {
    pub const protobuf: pb.Descriptor(@This()) = .{
        .n = pb.field(1),
        .label = pb.string(2),
    };

    n: i32 = 0,
    label: []const u8 = "",
};

/// Fields are declared in field-number order, because that is the order they
/// are written in, and `protoc` writes in number order too. Re-encoding has to
/// match byte for byte.
/// A `map<string, int64>`: a repeated message with field 1 as the key and
/// field 2 as the value. The wire form is that entry list; JSON is one object.
const AttrsEntry = struct {
    pub const protobuf: pb.Descriptor(@This()) = .{
        .key = pb.string(1),
        .value = pb.field(2),
    };

    key: []const u8 = "",
    value: i64 = 0,
};

const All = struct {
    pub const protobuf: pb.Descriptor(@This()) = .{
        .i32 = pb.field(1),
        .i64 = pb.field(2),
        .u32 = pb.field(3),
        .u64 = pb.field(4),
        .s32 = pb.sint(5),
        .s64 = pb.sint(6),
        .fx32 = pb.fixed(7),
        .fx64 = pb.fixed(8),
        .sfx32 = pb.fixed(9),
        .sfx64 = pb.fixed(10),
        .flt = pb.field(11),
        .dbl = pb.field(12),
        .flag = pb.field(13),
        .text = pb.string(14),
        .blob = pb.bytes(15),
        .inner = pb.field(16),
        .packed_i32 = pb.field(18),
        .packed_s64 = pb.sint(19),
        .packed_fx32 = pb.fixed(20),
        .unpacked_i32 = pb.unpacked(21),
        .words = pb.string(22),
        .items = pb.field(23),
        .kind = pb.field(24),
        .attrs = pb.map(25),
        .high = pb.field(2047),
        .higher = pb.field(16384),
    };

    i32: i32 = 0,
    i64: i64 = 0,
    u32: u32 = 0,
    u64: u64 = 0,
    s32: i32 = 0,
    s64: i64 = 0,
    fx32: u32 = 0,
    fx64: u64 = 0,
    sfx32: i32 = 0,
    sfx64: i64 = 0,
    flt: f32 = 0,
    dbl: f64 = 0,
    flag: bool = false,
    text: []const u8 = "",
    blob: []const u8 = "",
    inner: Inner = .{},
    packed_i32: []const i32 = &.{},
    packed_s64: []const i64 = &.{},
    packed_fx32: []const u32 = &.{},
    unpacked_i32: []const i32 = &.{},
    words: []const []const u8 = &.{},
    items: []const Inner = &.{},
    kind: EnumKind = .UNKNOWN,
    attrs: []const AttrsEntry = &.{},
    high: i32 = 0,
    higher: u32 = 0,
};

/// A oneof: at most one case is set, and each case has its own number. The
/// case that was set last on the wire wins.
const Choice = struct {
    pub const Pick = union(enum) {
        pub const protobuf: pb.Variants(@This()) = .{
            .number = pb.field(2),
            .name = pb.string(3),
            .detail = pb.field(6),
        };

        number: i32,
        name: []const u8,
        detail: Inner,
    };

    pub const protobuf: pb.Descriptor(@This()) = .{
        .before = pb.field(1),
        .pick = pb.oneof(),
        .after = pb.field(7),
    };

    before: i32 = 0,
    pick: ?Pick = null,
    after: i32 = 0,
};

/// A map with an integer key and one with a message value.
const Maps = struct {
    pub const ById = struct {
        pub const protobuf: pb.Descriptor(@This()) = .{
            .key = pb.field(1),
            .value = pb.string(2),
        };

        key: i32 = 0,
        value: []const u8 = "",
    };

    pub const Node = struct {
        pub const protobuf: pb.Descriptor(@This()) = .{
            .key = pb.string(1),
            .value = pb.field(2),
        };

        key: []const u8 = "",
        value: Inner = .{},
    };

    pub const protobuf: pb.Descriptor(@This()) = .{
        .by_id = pb.map(1),
        .nodes = pb.map(2),
    };

    by_id: []const ById = &.{},
    nodes: []const Node = &.{},
};

/// The well-known types, each with a JSON form of its own.
const When = struct {
    pub const protobuf: pb.Descriptor(@This()) = .{
        .when = pb.field(1),
        .how_long = pb.field(2),
        .count = pb.field(3),
        .raw = pb.field(4),
        .mask = pb.field(5),
        .nothing = pb.field(6),
    };

    when: ?pb.wkt.Timestamp = null,
    how_long: ?pb.wkt.Duration = null,
    count: ?pb.wkt.Int32Value = null,
    raw: ?pb.wkt.BytesValue = null,
    mask: ?pb.wkt.FieldMask = null,
    nothing: ?pb.wkt.Empty = null,
};

const fixtures = testingx.fixtures(@embedFile("data/fixtures.txtar"));
const golden = fixtures.hex("interop/All.pb");

/// JSON written by google.protobuf's `json_format`, the reference printer,
/// over the same text-format messages that protoc turned into the binary
/// fixtures. `just protojson` regenerates it.
const json_fixtures = testingx.fixtures(@embedFile("data/json.txtar"));

fn sample() All {
    return .{
        .i32 = -1,
        .i64 = -9_000_000_000,
        .u32 = 4_000_000_000,
        .u64 = std.math.maxInt(u64),
        .s32 = -2,
        .s64 = -9_000_000_000,
        .fx32 = 70_000,
        .fx64 = 5_000_000_000,
        .sfx32 = -70_000,
        .sfx64 = -5_000_000_000,
        .flt = 1.5,
        .dbl = -2.25,
        .flag = true,
        .text = "hello, baskingspot",
        .blob = &.{ 0x00, 0x01, 0xff },
        .inner = .{ .n = 7, .label = "in" },
        .packed_i32 = &.{ 1, 2, -1 },
        .packed_s64 = &.{ -1, 300 },
        .packed_fx32 = &.{ 1, std.math.maxInt(u32) },
        .unpacked_i32 = &.{ 5, 6 },
        .words = &.{ "a", "", "ccc" },
        .items = &.{ .{ .n = 1, .label = "one" }, .{ .n = 2, .label = "two" } },
        .kind = .SECOND,
        .attrs = &.{
            .{ .key = "a", .value = 1 },
            .{ .key = "b", .value = 2 },
            .{ .key = "c", .value = 3 },
        },
        .high = 2047,
        .higher = 16384,
    };
}

test "encode matches protoc" {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try pb.encode(All, sample(), .{}, &out.writer);

    try testing.expectEqualSlices(u8, golden, out.written());
    try testing.expectEqual(golden.len, pb.encodedSize(All, sample(), .{}));
}

test "decode what protoc wrote" {
    var parsed = try pb.decodeFromSlice(All, testing.allocator, golden, .{});
    defer parsed.deinit();
    const got = parsed.value;
    const want = sample();

    try testing.expectEqual(want.i32, got.i32);
    try testing.expectEqual(want.i64, got.i64);
    try testing.expectEqual(want.u32, got.u32);
    try testing.expectEqual(want.u64, got.u64);
    try testing.expectEqual(want.s32, got.s32);
    try testing.expectEqual(want.s64, got.s64);
    try testing.expectEqual(want.fx32, got.fx32);
    try testing.expectEqual(want.fx64, got.fx64);
    try testing.expectEqual(want.sfx32, got.sfx32);
    try testing.expectEqual(want.sfx64, got.sfx64);
    try testing.expectEqual(want.flt, got.flt);
    try testing.expectEqual(want.dbl, got.dbl);
    try testing.expectEqual(want.flag, got.flag);
    try testing.expectEqualStrings(want.text, got.text);
    try testing.expectEqualSlices(u8, want.blob, got.blob);
    try testing.expectEqual(want.inner.n, got.inner.n);
    try testing.expectEqualStrings(want.inner.label, got.inner.label);
    try testing.expectEqual(want.kind, got.kind);
    try testing.expectEqualSlices(i32, want.packed_i32, got.packed_i32);
    try testing.expectEqualSlices(i64, want.packed_s64, got.packed_s64);
    try testing.expectEqualSlices(u32, want.packed_fx32, got.packed_fx32);
    try testing.expectEqualSlices(i32, want.unpacked_i32, got.unpacked_i32);
    try testing.expectEqual(want.words.len, got.words.len);
    try testing.expectEqualStrings("", got.words[1]);
    try testing.expectEqual(want.items.len, got.items.len);
    try testing.expectEqualStrings("two", got.items[1].label);
    try testing.expectEqual(want.attrs.len, got.attrs.len);
    try testing.expectEqualStrings("a", got.attrs[0].key);
    try testing.expectEqual(2, got.attrs[1].value);
    try testing.expectEqualStrings("c", got.attrs[2].key);
    try testing.expectEqual(3, got.attrs[2].value);
    try testing.expectEqual(want.high, got.high);
    try testing.expectEqual(want.higher, got.higher);
}

test "re-encode what protoc wrote" {
    var parsed = try pb.decodeFromSlice(All, testing.allocator, golden, .{});
    defer parsed.deinit();

    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try pb.encode(All, parsed.value, .{}, &out.writer);
    try testing.expectEqualSlices(u8, golden, out.written());
}

test "a map entry decodes, and its zero value is not written back" {
    // protoc writes the value of a map entry even when it is the default:
    // `10 00` below is `value: 0`. This library treats an entry as the message
    // it is, so the zero is dropped. Both forms decode to the same entry, and
    // both are valid protobuf; only the bytes differ.
    const from_protoc = [_]u8{ 0xca, 0x01, 0x05, 0x0a, 0x01, 'c', 0x10, 0x00 };

    var parsed = try pb.decodeFromSlice(All, testing.allocator, &from_protoc, .{});
    defer parsed.deinit();
    try testing.expectEqual(1, parsed.value.attrs.len);
    try testing.expectEqualStrings("c", parsed.value.attrs[0].key);
    try testing.expectEqual(0, parsed.value.attrs[0].value);

    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try pb.encode(All, parsed.value, .{}, &out.writer);
    try testing.expectEqualSlices(u8, &.{ 0xca, 0x01, 0x03, 0x0a, 0x01, 'c' }, out.written());

    // Which decodes back to the same entry.
    var again = try pb.decodeFromSlice(All, testing.allocator, out.written(), .{});
    defer again.deinit();
    try testing.expectEqualStrings("c", again.value.attrs[0].key);
    try testing.expectEqual(0, again.value.attrs[0].value);
}

/// An editions 2023 schema's choices, in this table. `explicit` is
/// `features.field_presence = EXPLICIT`, so a zero is a value and not absence.
/// `expanded` is `features.repeated_field_encoding = EXPANDED`, which is what
/// `pb.unpacked` says. `text` is `features.utf8_validation = NONE`, which is
/// what `pb.bytes` says.
const Editions = struct {
    pub const protobuf: pb.Descriptor(@This()) = .{
        .explicit = pb.field(1),
        .packed_values = pb.field(3),
        .expanded_values = pb.unpacked(4),
        .text = pb.bytes(5),
    };

    explicit: ?i32 = null,
    packed_values: []const i32 = &.{},
    expanded_values: []const i32 = &.{},
    text: []const u8 = "",
};

test "editions change the encoding policy, not the wire" {
    // protoc 36.2 --encode=ed.Fields over an `edition = "2023"` file with
    // field_presence EXPLICIT on field 1, repeated_field_encoding PACKED on 3
    // and EXPANDED on 4, and utf8_validation NONE on 5. The explicit zero is
    // written, field 3 is one packed block, and field 4 is one tag per element.
    const from_protoc = [_]u8{
        0x08, 0x00, // explicit: 0, written because presence is explicit
        0x1a, 0x02, 0x01, 0x02, // packed: { 1, 2 }
        0x20, 0x03, 0x20, 0x04, // expanded: 3, then 4
        0x2a, 0x02, 'h', 'i', // text: "hi", not checked as UTF-8
    };

    var parsed = try pb.decodeFromSlice(Editions, testing.allocator, &from_protoc, .{});
    defer parsed.deinit();

    // Present, and zero: the one thing proto3 implicit presence cannot say.
    try testing.expect(parsed.value.explicit != null);
    try testing.expectEqual(0, parsed.value.explicit.?);
    try testing.expectEqualSlices(i32, &.{ 1, 2 }, parsed.value.packed_values);
    try testing.expectEqualSlices(i32, &.{ 3, 4 }, parsed.value.expanded_values);
    try testing.expectEqualStrings("hi", parsed.value.text);

    // Every editions choice here has a table entry that says the same thing,
    // so re-encoding reproduces protoc's bytes exactly.
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try pb.encode(Editions, parsed.value, .{}, &out.writer);
    try testing.expectEqualSlices(u8, &from_protoc, out.written());
}

test "a group is not a field this reader can parse" {
    // The same editions file with `message_encoding = DELIMITED` on field 6:
    // protoc writes START_GROUP, the contents, and END_GROUP. Wire types 3 and
    // 4 were removed from proto3 and are back through editions, so a message
    // that uses them fails before any field is looked at.
    const delimited = [_]u8{ 0x33, 0x08, 0x07, 0x34 };

    try testing.expectError(
        error.InvalidWireType,
        pb.decodeFromSlice(Editions, testing.allocator, &delimited, .{}),
    );
}

test "decode from a reader copies instead of borrowing" {
    var io: std.Io.Reader = .fixed(golden);

    var parsed = try pb.decode(All, testing.allocator, &io, .{});
    defer parsed.deinit();
    const got = parsed.value;
    const want = sample();

    try testing.expectEqualStrings(want.text, got.text);
    try testing.expectEqualSlices(u8, want.blob, got.blob);
    try testing.expectEqualStrings(want.inner.label, got.inner.label);
    try testing.expectEqualSlices(i32, want.packed_i32, got.packed_i32);
    try testing.expectEqualStrings("a", got.attrs[0].key);
    try testing.expectEqualSlices(i32, want.unpacked_i32, got.unpacked_i32);

    // Copied, not borrowed: the text does not point into the input.
    const start = @intFromPtr(golden.ptr);
    const text_at = @intFromPtr(got.text.ptr);
    try testing.expect(text_at < start or text_at >= start + golden.len);
}

test "decodeBorrowed borrows strings and nested messages, allocating nothing" {
    // A flat message: scalars by value, strings borrowed, nothing repeated.
    const Flat = struct {
        pub const protobuf: pb.Descriptor(@This()) = .{
            .text = pb.string(1),
            .inner = pb.field(2),
        };

        text: []const u8 = "",
        inner: Inner = .{},
    };

    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try pb.encode(Flat, .{ .text = "hi", .inner = .{ .n = 7, .label = "in" } }, .{}, &out.writer);
    const bytes = out.written();

    const got = try pb.decodeBorrowed(Flat, bytes, .{});
    try testing.expectEqualStrings("hi", got.text);
    try testing.expectEqual(@as(i32, 7), got.inner.n);
    try testing.expectEqualStrings("in", got.inner.label);

    // Borrowed, not copied: both strings point into the input, including the
    // one the nested message holds.
    const start = @intFromPtr(bytes.ptr);
    const end = start + bytes.len;
    const text_at = @intFromPtr(got.text.ptr);
    const label_at = @intFromPtr(got.inner.label.ptr);
    try testing.expect(text_at >= start and text_at < end);
    try testing.expect(label_at >= start and label_at < end);

    // The options still apply: a string field is checked as UTF-8.
    // Field 2, string, two bytes that are not UTF-8.
    const invalid = [_]u8{ 0x12, 0x02, 0xc3, 0x28 };
    try testing.expectError(error.InvalidUtf8, pb.decodeBorrowed(Inner, &invalid, .{}));
}

test "packed on the wire decodes into an unpacked field" {
    // Field 21 as a packed length-delimited field: tag 0xaa 0x01, two values.
    const bytes = [_]u8{ 0xaa, 0x01, 0x02, 0x05, 0x06 };

    var parsed = try pb.decodeFromSlice(All, testing.allocator, &bytes, .{});
    defer parsed.deinit();
    try testing.expectEqualSlices(i32, &.{ 5, 6 }, parsed.value.unpacked_i32);
}

test "string fields are checked as UTF-8, bytes fields are not" {
    const invalid = [_]u8{ 0xc3, 0x28 };

    // field 14, string, two bytes that are not UTF-8
    const as_text = [_]u8{ 0x72, 0x02, 0xc3, 0x28 };
    try testing.expectError(
        error.InvalidUtf8,
        pb.decodeFromSlice(All, testing.allocator, &as_text, .{}),
    );

    var lenient = try pb.decodeFromSlice(All, testing.allocator, &as_text, .{
        .validate_utf8 = false,
    });
    defer lenient.deinit();
    try testing.expectEqualSlices(u8, &invalid, lenient.value.text);

    // field 15, bytes, the same two bytes
    const as_blob = [_]u8{ 0x7a, 0x02, 0xc3, 0x28 };
    var parsed = try pb.decodeFromSlice(All, testing.allocator, &as_blob, .{});
    defer parsed.deinit();
    try testing.expectEqualSlices(u8, &invalid, parsed.value.blob);
}

test "duplicate fields: last one wins for a scalar, messages merge" {
    // i32 = 1, then i32 = 2; inner.n = 7, then inner.label = "x".
    const bytes = [_]u8{
        0x08, 0x01, // i32 = 1
        0x08, 0x02, // i32 = 2
        0x82, 0x01, 0x02, 0x08, 0x07, // inner { n: 7 }
        0x82, 0x01, 0x03, 0x12, 0x01, 'x', // inner { label: "x" }
    };

    var parsed = try pb.decodeFromSlice(All, testing.allocator, &bytes, .{});
    defer parsed.deinit();
    try testing.expectEqual(2, parsed.value.i32);
    try testing.expectEqual(7, parsed.value.inner.n);
    try testing.expectEqualStrings("x", parsed.value.inner.label);
}

test "write_defaults writes the zero values too" {
    const zeros: Inner = .{};
    try testing.expectEqual(0, pb.encodedSize(Inner, zeros, .{}));
    // n = 0 and label = "" are two tags and nothing else.
    try testing.expectEqual(4, pb.encodedSize(Inner, zeros, .{ .write_defaults = true }));
}

test "unknown fields keep their wire value and write it back" {
    const Keeping = struct {
        pub const protobuf: pb.Descriptor(@This()) = .{ .id = pb.field(1) };

        id: u32 = 0,
        unknown: pb.Unknown = .empty,
    };

    const kept: Keeping = .{
        .id = 1,
        .unknown = .{ .records = &.{
            .{ .varint = .{ .number = 10, .value = 300 } },
            .{ .fixed32 = .{ .number = 11, .value = 0x11223344 } },
            .{ .fixed64 = .{ .number = 12, .value = 0x1122334455667788 } },
            .{ .len = .{ .number = 13, .bytes = "hi" } },
        } },
    };

    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try pb.encode(Keeping, kept, .{}, &out.writer);

    const expected = [_]u8{
        0x08, 0x01, // id = 1
        0x50, 0xac, 0x02, // field 10, varint 300
        0x5d, 0x44, 0x33, 0x22, 0x11, // field 11, fixed32
        0x61, 0x88, 0x77, 0x66, 0x55, 0x44, 0x33, 0x22, 0x11, // field 12, fixed64
        0x6a, 0x02, 'h', 'i', // field 13, "hi"
    };
    try testing.expectEqualSlices(u8, &expected, out.written());

    // The record array is allocated even by the borrowing decoder, but the
    // length-delimited payload inside a record still borrows its bytes.
    var parsed = try pb.decodeFromSlice(Keeping, testing.allocator, &expected, .{});
    defer parsed.deinit();
    try testing.expectEqual(@as(usize, 4), parsed.value.unknown.records.len);
    try testing.expectEqual(@as(u64, 300), parsed.value.unknown.records[0].varint.value);
    try testing.expectEqual(@as(u32, 0x11223344), parsed.value.unknown.records[1].fixed32.value);
    try testing.expectEqual(
        @as(u64, 0x1122334455667788),
        parsed.value.unknown.records[2].fixed64.value,
    );
    const len = parsed.value.unknown.records[3].len;
    try testing.expectEqualStrings("hi", len.bytes);
    try testing.expectEqual(@intFromPtr(&expected[21]), @intFromPtr(len.bytes.ptr));
}

test "a nested message that holds only unknown fields is still written" {
    const Knot = struct {
        pub const protobuf: pb.Descriptor(@This()) = .{ .n = pb.field(1) };

        n: u32 = 0,
        unknown: pb.Unknown = .empty,
    };

    const Wrap = struct {
        pub const protobuf: pb.Descriptor(@This()) = .{ .inner = pb.field(1) };

        inner: Knot = .{},
    };

    const value: Wrap = .{ .inner = .{
        .unknown = .{ .records = &.{.{ .varint = .{ .number = 9, .value = 42 } }} },
    } };

    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try pb.encode(Wrap, value, .{}, &out.writer);
    try testing.expectEqualSlices(u8, &[_]u8{ 0x0a, 0x02, 0x48, 0x2a }, out.written());
}

test "a oneof matches protoc" {
    const choice: Choice = .{ .before = 11, .pick = .{ .name = "picked" }, .after = 22 };
    const protoc_wrote = fixtures.hex("interop/Choice.pb");

    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try pb.encode(Choice, choice, .{}, &out.writer);
    try testing.expectEqualSlices(u8, protoc_wrote, out.written());

    var parsed = try pb.decodeFromSlice(Choice, testing.allocator, protoc_wrote, .{});
    defer parsed.deinit();
    try testing.expectEqual(11, parsed.value.before);
    try testing.expectEqualStrings("picked", parsed.value.pick.?.name);
    try testing.expectEqual(22, parsed.value.after);
}

test "a oneof case set to zero is still written" {
    // The tag is the presence: `.number = 0` is not the same message as null.
    try testing.expectEqual(
        @as(usize, 2),
        pb.encodedSize(Choice, .{ .pick = .{ .number = 0 } }, .{}),
    );
    try testing.expectEqual(@as(usize, 0), pb.encodedSize(Choice, .{}, .{}));

    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try pb.encode(Choice, .{ .pick = .{ .number = 0 } }, .{}, &out.writer);
    try testing.expectEqualSlices(u8, &[_]u8{ 0x10, 0x00 }, out.written());
}

test "the last oneof case on the wire wins" {
    // Both cases are on the wire, which a well-behaved writer does not do.
    // The parser keeps the last one, the way the reference parsers do.
    const bytes = [_]u8{
        0x10, 0x07, // number = 7
        0x1a, 0x02, 'h', 'i', // name = "hi"
    };
    const parsed = try pb.decodeFromSliceLeaky(Choice, testing.allocator, &bytes, .{});
    try testing.expectEqualStrings("hi", parsed.pick.?.name);
    try testing.expect(std.meta.activeTag(parsed.pick.?) == .name);
}

test "an unknown number inside a oneof is not a case" {
    const bytes = [_]u8{
        0x10, 0x07, // number = 7
        0x22, 0x01, 0xff, // field 4, which the oneof does not declare
    };
    const parsed = try pb.decodeFromSliceLeaky(Choice, testing.allocator, &bytes, .{});
    try testing.expectEqual(@as(i32, 7), parsed.pick.?.number);
}

/// The JSON fixture next to a binary one describes the same message, so both
/// decoders must land on the same value. Rather than compare two structs field
/// by field, this checks the two paths that matter: the fixture parses into
/// this layer and writes back the same JSON, and this layer writes the JSON the
/// reference printer wrote.
fn expectSameJson(comptime T: type, comptime name: []const u8, value: T) !void {
    const reference = json_fixtures.get(name);

    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try pb.json.encode(T, value, .{}, &out.writer);
    try json_eql.expectSame(reference, out.written());

    var parsed = try pb.json.decode(T, reference, .{}, testing.allocator);
    defer parsed.deinit();
    var again: std.Io.Writer.Allocating = .init(testing.allocator);
    defer again.deinit();
    try pb.json.encode(T, parsed.value, .{}, &again.writer);
    try json_eql.expectSame(reference, again.written());
}

test "the reference JSON printer and this layer agree" {
    try expectSameJson(All, "interop/All.json", sample());
    try expectSameJson(Choice, "interop/Choice.json", .{
        .before = 11,
        .pick = .{ .name = "picked" },
        .after = 22,
    });
    try expectSameJson(Maps, "interop/Maps.json", .{
        .by_id = &.{
            .{ .key = 1, .value = "one" },
            .{ .key = 2, .value = "two" },
        },
        .nodes = &.{.{ .key = "a", .value = .{ .n = 1, .label = "first" } }},
    });
    try expectSameJson(When, "interop/When.json", .{
        .when = .{ .seconds = 1_712_320_496, .nanos = 500_000_000 },
        .how_long = .{ .seconds = -3, .nanos = -500_000_000 },
        .count = .{ .value = 5 },
        .raw = .{ .value = &.{ 0xfb, 0xff } },
        .mask = .{ .paths = &.{ "user_id", "display_name" } },
        .nothing = .{},
    });
}

test "the JSON fixture and the protoc fixture are the same message" {
    // Pick has no map, so the two encodings pin one value with no ordering
    // question between them.
    const bytes = fixtures.hex("interop/When.pb");
    var parsed = try pb.json.decode(
        When,
        json_fixtures.get("interop/When.json"),
        .{},
        testing.allocator,
    );
    defer parsed.deinit();

    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try pb.encode(When, parsed.value, .{}, &out.writer);
    try testing.expectEqualSlices(u8, bytes, out.written());
}

test "a map is a JSON object and an entry list on the wire" {
    const maps: Maps = .{
        .by_id = &.{
            .{ .key = 1, .value = "one" },
            .{ .key = 2, .value = "two" },
        },
        .nodes = &.{.{ .key = "a", .value = .{ .n = 1, .label = "first" } }},
    };

    // The wire form is what protoc wrote for the same message.
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try pb.encode(Maps, maps, .{}, &out.writer);
    try testing.expectEqualSlices(u8, fixtures.hex("interop/Maps.pb"), out.written());

    // An integer key is a member name in quotes, and a message value is an
    // object.
    var json: std.Io.Writer.Allocating = .init(testing.allocator);
    defer json.deinit();
    try pb.json.encode(Maps, maps, .{}, &json.writer);
    try testing.expectEqualStrings(
        "{\"byId\":{\"1\":\"one\",\"2\":\"two\"},\"nodes\":{\"a\":{\"n\":1,\"label\":\"first\"}}}",
        json.written(),
    );

    var parsed = try pb.json.decode(Maps, json.written(), .{}, testing.allocator);
    defer parsed.deinit();
    try testing.expectEqual(@as(usize, 2), parsed.value.by_id.len);
    try testing.expectEqual(@as(i32, 2), parsed.value.by_id[1].key);
    try testing.expectEqualStrings("two", parsed.value.by_id[1].value);
    try testing.expectEqualStrings("first", parsed.value.nodes[0].value.label);
}

/// A message with a repeated scalar, a repeated message, and a collector, for
/// the tests of fields that arrive in more than one record.
const Gather = struct {
    pub const protobuf: pb.Descriptor(@This()) = .{
        .nums = pb.field(1),
        .leaves = pb.field(2),
        .tag = pb.field(3),
    };

    nums: []const u32 = &.{},
    leaves: []const Inner = &.{},
    tag: u32 = 0,
    unknown: pb.Unknown = .empty,
};

const GatherHolder = struct {
    pub const protobuf: pb.Descriptor(@This()) = .{ .gather = pb.field(1) };

    gather: Gather = .{},
};

test "a repeated field gathers every record in wire order, across merges" {
    const bytes = [_]u8{
        0x0a, 0x12, // gather {
        0x0a, 0x02, 0x01, 0x02, // nums: packed [1, 2]
        0x12, 0x02, 0x08, 0x01, // leaves { n: 1 }
        0x48, 0x07, // field 9, unknown
        0x18, 0x09, // tag: 9
        0x08, 0x03, // nums: 3, unpacked
        0x12, 0x02, 0x08, 0x02, // leaves { n: 2 }
        // }
        0x0a, 0x08, // gather again, which merges {
        0x08, 0x04, // nums: 4
        0x50, 0x08, // field 10, unknown
        0x12, 0x02, 0x08, 0x03, // leaves { n: 3 }
        // }
    };

    var parsed = try pb.decodeFromSlice(GatherHolder, testing.allocator, &bytes, .{});
    defer parsed.deinit();
    const gather = parsed.value.gather;
    try testing.expectEqualSlices(u32, &.{ 1, 2, 3, 4 }, gather.nums);
    try testing.expectEqual(@as(usize, 3), gather.leaves.len);
    for (gather.leaves, 1..) |leaf, n| try testing.expectEqual(@as(i32, @intCast(n)), leaf.n);
    try testing.expectEqual(@as(u32, 9), gather.tag);
    try testing.expectEqual(@as(usize, 2), gather.unknown.records.len);
    try testing.expectEqual(@as(u32, 9), gather.unknown.records[0].varint.number);
    try testing.expectEqual(@as(u32, 10), gather.unknown.records[1].varint.number);
}

test "a field of n records allocates in proportion to n" {
    const n = 1000;
    const leaves = try testing.allocator.alloc(Inner, n);
    defer testing.allocator.free(leaves);
    const records = try testing.allocator.alloc(pb.Unknown.Record, n);
    defer testing.allocator.free(records);
    for (leaves, records, 0..) |*leaf, *record, i| {
        leaf.* = .{ .n = @intCast(i) };
        record.* = .{ .varint = .{ .number = 9, .value = i } };
    }

    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    const source: Gather = .{ .leaves = leaves, .unknown = .{ .records = records } };
    try pb.encode(Gather, source, .{}, &out.writer);

    var counting: testing.FailingAllocator = .init(testing.allocator, .{});
    var parsed = try pb.decodeFromSlice(Gather, counting.allocator(), out.written(), .{});
    defer parsed.deinit();
    try testing.expectEqual(@as(usize, n), parsed.value.leaves.len);
    try testing.expectEqual(@as(usize, n), parsed.value.unknown.records.len);

    // Rebuilding the array per record costs n^2 / 2 elements, about 500 times
    // this bound at n = 1000. A growing list stays within a small multiple.
    const elements = n * (@sizeOf(Inner) + @sizeOf(pb.Unknown.Record));
    try testing.expect(counting.allocated_bytes < 8 * elements);
}
