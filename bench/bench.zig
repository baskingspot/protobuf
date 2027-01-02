//! Benchmarks for the protobuf wire codec and the message codec.
//!
//! The message the read benchmarks consume is built once, by this library's
//! own writer. Unit tests pin correctness against hand-encoded bytes; these
//! measure speed.

const std = @import("std");
const Io = std.Io;
const testingx = @import("testingx");
const pb = @import("protobuf");

var message_buf: [256]u8 = undefined;
var message: []const u8 = &.{};

/// The shape a repeated field arrives in: one record per element on the wire.
const Item = struct {
    pub const protobuf: pb.Descriptor(@This()) = .{
        .n = pb.field(1),
        .label = pb.string(2),
    };

    n: i32 = 0,
    label: []const u8 = "",
};

const Batch = struct {
    pub const protobuf: pb.Descriptor(@This()) = .{
        .nums = pb.field(1),
        .items = pb.field(2),
    };

    nums: []const u32 = &.{},
    items: []const Item = &.{},
};

var batch_buf: [4096]u8 = undefined;
var batch: []const u8 = &.{};

/// One of each wire type, a nested message, and a packed repeated field.
fn emit(w: *pb.Writer) !void {
    try w.writeTag(try .init(1, .varint));
    try w.writeScalar(.u32, 150);

    try w.writeTag(try .init(2, .len));
    try w.writeLen("hello, baskingspot");

    try w.writeTag(try .init(3, .len));
    {
        var nested_buf: [32]u8 = undefined;
        var nested_io: Io.Writer = .fixed(&nested_buf);
        var nested: pb.Writer = .init(&nested_io);
        try nested.writeTag(try .init(1, .varint));
        try nested.writeScalar(.i64, 42);
        try nested.writeTag(try .init(2, .fixed64));
        try nested.writeScalar(.double, 3.14);
        try w.writeLen(nested_io.buffered());
    }

    try w.writeTag(try .init(4, .len));
    {
        var repeated_buf: [16]u8 = undefined;
        var repeated_io: Io.Writer = .fixed(&repeated_buf);
        var repeated: pb.Writer = .init(&repeated_io);
        for ([_]u32{ 1, 2, 3, 4, 5 }) |v| try repeated.writeScalar(.u32, v);
        try w.writeLen(repeated_io.buffered());
    }
}

pub fn benchmarkMain(b: *testingx.B) !void {
    var io: Io.Writer = .fixed(&message_buf);
    var w: pb.Writer = .init(&io);
    try emit(&w);
    message = io.buffered();

    try b.add("Varint/Decode", benchmarkVarintDecode);
    try b.add("Varint/Encode", benchmarkVarintEncode);
    try b.add("Varint/Zigzag", benchmarkZigzag);
    try b.add("Tag/Parse", benchmarkTagParse);
    try b.add("Read/Walk", benchmarkReadWalk);
    try b.add("Read/String", benchmarkReadString);
    try b.add("Write/Message", benchmarkWriteMessage);

    var items: [128]Item = undefined;
    for (&items, 0..) |*item, i| item.* = .{ .n = @intCast(i + 1), .label = "item" };
    var nums: [128]u32 = undefined;
    for (&nums, 0..) |*num, i| num.* = @intCast(i);

    var batch_io: Io.Writer = .fixed(&batch_buf);
    try pb.encode(Batch, .{ .nums = &nums, .items = &items }, .{}, &batch_io);
    batch = batch_io.buffered();

    try b.add("Decode/Repeated", benchmarkDecodeRepeated);
    try b.add("JSON/Short", benchmarkJsonText(16, ""));
    try b.add("JSON/Plain/1KiB", benchmarkJsonText(1024, ""));
    try b.add("JSON/Plain/64KiB", benchmarkJsonText(65536, ""));
    try b.add("JSON/Escaped/64KiB", benchmarkJsonText(65536, "\n"));
    try b.add("JSON/Bytes/1MiB", benchmarkJsonBytes);
}

fn benchmarkVarintDecode(b: *testingx.B) !void {
    const data = [_]u8{ 0x96, 0x80, 0x80, 0x01 };
    b.setBytes(@intCast(data.len));
    var sink: u64 = 0;
    defer b.keepAlive(sink);
    while (try b.loop()) {
        const value, const n = try pb.wire.decodeVarint(u64, &data);
        sink +%= value +% n;
    }
}

fn benchmarkVarintEncode(b: *testingx.B) !void {
    var buf: [pb.wire.max_varint_len]u8 = undefined;
    var value: u64 = 0x3fffffff;
    var sink: usize = 0;
    defer b.keepAlive(sink);
    while (try b.loop()) {
        const data = try pb.wire.encodeVarint(u64, value, &buf);
        sink +%= data.len;
        value +%= 1;
    }
}

fn benchmarkZigzag(b: *testingx.B) !void {
    var value: i64 = -1234567;
    var sink: u64 = 0;
    defer b.keepAlive(sink);
    while (try b.loop()) {
        sink +%= pb.wire.zigzagEncode(i64, value);
        value = -%value;
    }
}

fn benchmarkTagParse(b: *testingx.B) !void {
    var raw: u64 = (0x1F << 3) | @as(u64, @backingInt(pb.WireType.len));
    var sink: u32 = 0;
    defer b.keepAlive(sink);
    while (try b.loop()) {
        const tag = try pb.Tag.parse(raw);
        sink +%= tag.field_number;
        raw +%= 8;
    }
}

/// Walk every field of the message, skipping length-delimited payloads. This
/// is the cost of reading a message whose schema the caller does not know.
fn benchmarkReadWalk(b: *testingx.B) !void {
    b.setBytes(@intCast(message.len));
    var fields: usize = 0;
    var sink: u64 = 0;
    defer b.keepAlive(sink + fields);
    while (try b.loop()) {
        var io: Io.Reader = .fixed(message);
        var r: pb.Reader = .init(&io);
        while (try r.next()) |field| {
            fields +%= 1;
            switch (field) {
                .varint => |f| sink +%= f.value,
                .fixed32 => |f| sink +%= f.value,
                .fixed64 => |f| sink +%= f.value,
                .len => |f| {
                    sink +%= f.length;
                    try f.skip();
                },
            }
        }
    }
}

/// Copy the message's string field out, which is the LEN path a caller with a
/// schema takes.
fn benchmarkReadString(b: *testingx.B) !void {
    var buf: [64]u8 = undefined;
    var sink: usize = 0;
    defer b.keepAlive(sink);
    while (try b.loop()) {
        var io: Io.Reader = .fixed(message);
        var r: pb.Reader = .init(&io);
        while (try r.next()) |field| {
            switch (field) {
                .len => |f| {
                    if (f.field_number == 2) {
                        sink +%= (try f.string(&buf)).len;
                    } else try f.skip();
                },
                else => {},
            }
        }
    }
}

/// Decode a message whose two repeated fields hold 128 records each. A
/// decoder that rebuilds the array per record goes quadratic here, and
/// `--benchmem` shows the arena it leaves behind.
fn benchmarkDecodeRepeated(b: *testingx.B) !void {
    b.setBytes(@intCast(batch.len));
    var sink: usize = 0;
    defer b.keepAlive(sink);
    while (try b.loop()) {
        var parsed = try pb.decodeFromSlice(Batch, b.allocator, batch, .{});
        sink +%= parsed.value.nums.len + parsed.value.items.len;
        parsed.deinit();
    }
}

fn benchmarkJsonText(comptime size: comptime_int, comptime suffix: []const u8) testingx.Function {
    return struct {
        fn run(b: *testingx.B) !void {
            var text: [size]u8 = @splat('a');
            @memcpy(text[size - suffix.len ..], suffix);
            try benchmarkJson(b, Item, .{ .n = 42, .label = &text });
        }
    }.run;
}

fn benchmarkJsonBytes(b: *testingx.B) !void {
    const data = try b.allocator.alloc(u8, 1024 * 1024);
    defer b.allocator.free(data);
    var rng: std.Random.DefaultPrng = .init(42);
    rng.random().bytes(data);
    try benchmarkJson(b, pb.wkt.BytesValue, .{ .value = data });
}

// The first b.loop call resets the timer and allocation counts after encode.
fn benchmarkJson(b: *testingx.B, comptime T: type, value: T) !void {
    var out: Io.Writer.Allocating = .init(b.allocator);
    defer out.deinit();
    try pb.json.encode(T, value, .{}, &out.writer);
    const input = out.written();
    b.setBytes(@intCast(input.len));
    while (try b.loop()) {
        var parsed = try pb.json.decode(T, input, .{}, b.allocator);
        b.keepAlive(parsed.value);
        parsed.deinit();
    }
}

fn benchmarkWriteMessage(b: *testingx.B) !void {
    b.setBytes(@intCast(message.len));
    var buf: [256]u8 = undefined;
    var sink: usize = 0;
    defer b.keepAlive(sink);
    while (try b.loop()) {
        var io: Io.Writer = .fixed(&buf);
        var w: pb.Writer = .init(&io);
        try emit(&w);
        sink +%= io.buffered().len;
    }
}
