//! The proto3 JSON form of a message.
//!
//! The same `Descriptor` table that drives the binary encoder drives this one,
//! so a message has one schema and two encodings. JSON is what a gateway, a
//! browser, or `curl` can read; the binary form is what goes on the wire.
//!
//! ```zig
//! try pb.json.encode(Person, person, .{}, &io);
//! var parsed = try pb.json.decode(Person, json_bytes, .{}, gpa);
//! defer parsed.deinit();
//! ```
//!
//! The rules this follows are the proto3 JSON mapping:
//!
//! - A field name is written in lowerCamelCase, and a camelCase name and the
//!   original name are both accepted on the way in.
//! - A 64-bit integer is a JSON string, because JSON numbers lose precision
//!   above 2^53. A 32-bit integer is a number. Both accept a number or a
//!   string when parsing.
//! - `bytes` is standard base64. The parser also accepts the URL-safe
//!   alphabet and missing padding.
//! - An enum is its name, and a number is accepted. A number with no member is
//!   `error.UnknownEnumTag`, the same way the binary decoder refuses it.
//! - A `float` is a number, and `NaN`, `Infinity`, and `-Infinity` are the
//!   strings of those names.
//! - A field that holds its default and has no presence is not written.
//! - A key that no field claims is `error.UnknownField`, unless
//!   `Options.ignore_unknown_fields` is set.
//! - A well-known type has its own form: a `Timestamp` is RFC 3339, a
//!   `Duration` is `"3.5s"`, a wrapper is the bare value, a `FieldMask` is a
//!   comma-separated string, and `Empty` is `{}`.
//!
//! Two places differ from the reference parsers, and both are honest limits:
//! a duplicate key takes the last value instead of failing, and the binary
//! decoder's rules apply to numbers (a value that does not fit its field is an
//! error, never a truncation).

const std = @import("std");
const ascii = std.ascii;
const Io = std.Io;
const Scanner = std.json.Scanner;
const math = std.math;
const mem = std.mem;
const Allocator = mem.Allocator;
const simd = std.simd;
const testing = std.testing;

const decode_mod = @import("decode.zig");
const encode_mod = @import("encode.zig");
const proto = @import("proto.zig");
const wire = @import("wire.zig");
const wkt = @import("wkt.zig");

/// Options for `encode`, `decode`, and `decodeLeaky`.
// ast-grep-ignore: public-struct-field-default -- options bag: call sites override one knob
pub const Options = struct {
    /// Write the Zig field names instead of their lowerCamelCase JSON names.
    /// The parser accepts either spelling whatever this is set to.
    use_proto_names: bool = false,
    /// Accept an object key that no field claims instead of failing with
    /// `error.UnknownField`. The value behind it is skipped.
    ignore_unknown_fields: bool = false,
    /// The base64 codec for `bytes` fields. The default is `base64_std`.
    /// A caller can pass a vectorized codec such as `stdx.base64`.
    base64: Base64 = base64_std,
};

/// The base64 codec a JSON pass uses for `bytes`. Four functions, no state:
/// both std and `stdx.base64` fit, and the one selected is the whole of the
/// dependency question.
pub const Base64 = struct {
    /// The byte count `encode` writes for `source_len` input bytes.
    encoded_len: *const fn (source_len: usize) usize,
    /// Encode `source` into `dest`, which holds at least
    /// `encoded_len(source.len)` bytes.
    encode: *const fn (dest: []u8, source: []const u8) []const u8,
    /// The exact byte count `decode` produces, or why `source` is not base64.
    decoded_len: *const fn (source: []const u8) std.base64.Error!usize,
    /// Decode `source` into `dest`, which holds at least `decoded_len(source)`
    /// bytes. The result is the bytes written.
    decode: *const fn (dest: []u8, source: []const u8) std.base64.Error![]const u8,
};

/// The standard library codec for padded base64.
pub const base64_std: Base64 = .{
    .encoded_len = stdEncodedLen,
    .encode = stdEncode,
    .decoded_len = stdDecodedLen,
    .decode = stdDecode,
};

fn stdEncodedLen(source_len: usize) usize {
    return std.base64.standard.Encoder.calcSize(source_len);
}

fn stdEncode(dest: []u8, source: []const u8) []const u8 {
    return std.base64.standard.Encoder.encode(dest, source);
}

fn stdDecodedLen(source: []const u8) std.base64.Error!usize {
    return std.base64.standard.Decoder.calcSizeForSlice(source);
}

fn stdDecode(dest: []u8, source: []const u8) std.base64.Error![]const u8 {
    const size = try std.base64.standard.Decoder.calcSizeForSlice(source);
    try std.base64.standard.Decoder.decode(dest[0..size], source);
    return dest[0..size];
}

/// Every error a JSON codec returns: the scanner's, the allocator's, and the
/// mapping's own.
pub const Error = Scanner.AllocError || Allocator.Error || error{
    /// An object key that no field claims, with `ignore_unknown_fields` off.
    UnknownField,
    /// A number that the field's enum has no member for.
    UnknownEnumTag,
    /// A string in a `bytes` field that is not base64.
    InvalidBase64,
    /// A value the field cannot hold: a number out of range, a timestamp that
    /// is not a date, a duration with two signs.
    InvalidValue,
    /// A token in a place the schema does not allow it.
    UnexpectedToken,
    /// A streaming scanner that ran out of buffer. The complete-input scanner
    /// this package uses does not return it.
    BufferUnderrun,
};

/// A decoded message and the arena behind it.
pub const Parsed = decode_mod.Parsed;

/// Write `value` as proto3 JSON.
pub fn encode(comptime T: type, value: T, options: Options, writer: *Io.Writer) !void {
    var e: Encoder = .{ .io = writer, .options = options };
    try e.message(T, value);
}

/// Read one JSON message, copying every string and array into an arena. Free
/// the result with `Parsed.deinit`.
pub fn decode(
    comptime T: type,
    bytes: []const u8,
    options: Options,
    gpa: Allocator,
) Error!Parsed(T) {
    var parsed: Parsed(T) = .{ .arena = .init(gpa), .value = undefined };
    errdefer parsed.arena.deinit();
    var d: Decoder = .{
        .scanner = .initCompleteInput(parsed.arena.allocator(), bytes),
        .gpa = parsed.arena.allocator(),
        .options = options,
    };
    defer d.scanner.deinit();
    parsed.value = try d.read(T);
    try d.end();
    return parsed;
}

/// Read one JSON message into allocations the caller owns. Free them, or pass
/// an allocator that outlives the value.
pub fn decodeLeaky(comptime T: type, bytes: []const u8, options: Options, gpa: Allocator) Error!T {
    var d: Decoder = .{
        .scanner = .initCompleteInput(gpa, bytes),
        .gpa = gpa,
        .options = options,
    };
    defer d.scanner.deinit();
    const value = try d.read(T);
    try d.end();
    return value;
}

/// The lowerCamelCase name the JSON form writes for a field, and the parser
/// accepts beside the original: `user_id` is `userId`.
fn jsonName(comptime name: []const u8) []const u8 {
    comptime {
        var buf: [name.len]u8 = undefined;
        var len: usize = 0;
        var upper = false;
        for (name) |c| {
            if (c == '_') {
                upper = true;
                continue;
            }
            buf[len] = if (upper) ascii.toUpper(c) else c;
            len += 1;
            upper = false;
        }
        const final = buf[0..len].*;
        return &final;
    }
}

/// Whether `name` is how a field named `proto_name` is spelled in JSON. Both
/// spellings are always accepted: `use_proto_names` only affects output.
fn matches(comptime proto_name: []const u8, name: []const u8) bool {
    return mem.eql(u8, proto_name, name) or
        mem.eql(u8, comptime jsonName(proto_name), name);
}

/// Two fields whose JSON names collide would make one of them unreachable:
/// `user_id` and `userId` both answer to `userId`.
fn assertDistinctNames(comptime T: type) void {
    comptime {
        @setEvalBranchQuota(10_000);
        const fields = proto.info(T).fields;
        for (fields, 0..) |a, i| {
            for (fields[i + 1 ..]) |b| {
                if (mem.eql(u8, jsonName(a.name), jsonName(b.name))) {
                    @compileError(@typeName(T) ++ "." ++ a.name ++ " and " ++ b.name ++
                        " both answer to the JSON name " ++ jsonName(a.name));
                }
            }
            switch (a.elem) {
                .oneof => |U| {
                    const cases = proto.variants(U).fields;
                    for (cases, 0..) |c, ci| {
                        // A case shares the object with every field, and with
                        // its own siblings.
                        for (fields) |other| {
                            if (other.number != 0 and
                                mem.eql(u8, jsonName(c.name), jsonName(other.name)))
                            {
                                @compileError(@typeName(U) ++ "." ++ c.name ++
                                    " and " ++ @typeName(T) ++ "." ++ other.name ++
                                    " both answer to the JSON name " ++ jsonName(c.name));
                            }
                        }
                        for (cases[ci + 1 ..]) |d| {
                            if (mem.eql(u8, jsonName(c.name), jsonName(d.name))) {
                                @compileError(@typeName(U) ++ "." ++ c.name ++ " and " ++ d.name ++
                                    " both answer to the JSON name " ++ jsonName(c.name));
                            }
                        }
                    }
                },
                else => {},
            }
        }
    }
}

const Encoder = struct {
    io: *Io.Writer,
    options: Options,

    fn message(e: *Encoder, T: type, v: T) !void {
        if (comptime wkt.form(T)) |form| return e.special(T, form, v);
        comptime assertDistinctNames(T);

        const fields = comptime proto.info(T).fields;
        try e.io.writeByte('{');
        var first = true;
        inline for (fields) |f| {
            if (comptime f.elem == .oneof) {
                try e.oneof(f, @field(v, f.name), &first);
            } else {
                try e.field(f, @field(v, f.name), &first);
            }
        }
        try e.io.writeByte('}');
    }

    /// One field, unless it has nothing to say: an absent optional, an empty
    /// repeated field, or a default value in a field with no presence.
    fn field(e: *Encoder, comptime f: proto.Field, v: f.type, first: *bool) !void {
        if (f.optional) {
            const present = v orelse return;
            try e.key(f.name, first);
            return e.value(f.elem, present);
        }
        if (f.repeated) {
            if (v.len == 0) return;
            try e.key(f.name, first);
            if (f.is_map) return e.map(f, v);
            return e.array(f, v);
        }
        if (!encode_mod.isDefault(v)) {
            try e.key(f.name, first);
            return e.value(f.elem, v);
        }
    }

    /// The case of a oneof that is set. A case is written even when its value
    /// is its type's zero, because the tag is the presence.
    fn oneof(e: *Encoder, comptime f: proto.Field, v: f.type, first: *bool) !void {
        const U = f.elem.oneof;
        const present = v orelse return;
        const tag = std.meta.activeTag(present);
        inline for (comptime proto.variants(U).fields) |case| {
            if (tag == @field(@typeInfo(U).@"union".tag_type.?, case.name)) {
                try e.key(case.name, first);
                try e.value(case.elem, @field(present, case.name));
            }
        }
    }

    fn key(e: *Encoder, comptime name: []const u8, first: *bool) !void {
        if (!first.*) try e.io.writeByte(',');
        first.* = false;
        try e.io.writeByte('"');
        try e.io.writeAll(if (e.options.use_proto_names) name else comptime jsonName(name));
        try e.io.writeAll("\":");
    }

    fn value(e: *Encoder, comptime elem: proto.Elem, v: proto.ElemType(elem)) !void {
        return switch (elem) {
            .scalar => |s| e.scalar(s, v),
            .@"enum" => e.string(@tagName(v)),
            .string => e.string(v),
            .bytes => e.base64(v),
            .message => |M| e.message(M, v),
            .oneof => unreachable,
        };
    }

    fn array(
        e: *Encoder,
        comptime f: proto.Field,
        values: []const proto.ElemType(f.elem),
    ) !void {
        try e.io.writeByte('[');
        for (values, 0..) |element, i| {
            if (i != 0) try e.io.writeByte(',');
            try e.value(f.elem, element);
        }
        try e.io.writeByte(']');
    }

    /// A map is one JSON object, not a list of entries: the reference mapping
    /// says so, and a peer that expects an object reads a list as a type
    /// error.
    fn map(e: *Encoder, comptime f: proto.Field, values: []const proto.ElemType(f.elem)) !void {
        const E = proto.ElemType(f.elem);
        const kv = comptime proto.mapFields(E);
        try e.io.writeByte('{');
        for (values, 0..) |entry, i| {
            if (i != 0) try e.io.writeByte(',');
            try e.mapKey(kv.key, @field(entry, kv.key.name));
            try e.io.writeByte(':');
            try e.value(kv.value.elem, @field(entry, kv.value.name));
        }
        try e.io.writeByte('}');
    }

    /// A member name is always a JSON string, so an integer key is its
    /// digits in quotes.
    fn mapKey(e: *Encoder, comptime k: proto.Field, v: proto.ElemType(k.elem)) !void {
        switch (k.elem) {
            .string => try std.json.Stringify.value(v, .{}, e.io),
            .scalar => |s| switch (s) {
                .bool => try e.io.writeAll(if (v) "\"true\"" else "\"false\""),
                else => try e.io.print("\"{d}\"", .{v}),
            },
            else => unreachable,
        }
    }

    fn scalar(e: *Encoder, comptime s: wire.Scalar, v: wire.Scalar.Type(s)) !void {
        const V = @TypeOf(v);
        switch (@typeInfo(V)) {
            .int => |int| {
                // A 64-bit integer is a string: JSON numbers stop counting
                // exactly at 2^53.
                if (comptime int.bits == 64) {
                    try e.io.print("\"{d}\"", .{v});
                } else {
                    try e.io.print("{d}", .{v});
                }
            },
            .float => try e.float(V, v),
            .bool => try e.io.writeAll(if (v) "true" else "false"),
            else => unreachable,
        }
    }

    fn float(e: *Encoder, comptime F: type, v: F) !void {
        if (math.isNan(v)) return e.string("NaN");
        if (math.isInf(v)) return e.string(if (v > 0) "Infinity" else "-Infinity");
        // `{d}` writes a plain decimal, which turns 1e300 into 301 digits.
        // Past the range where a reader expects digits, ask for the exponent.
        const magnitude = @abs(v);
        if (v != 0 and (magnitude >= 1e21 or magnitude < 1e-6)) {
            try e.io.print("{e}", .{v});
        } else {
            try e.io.print("{d}", .{v});
        }
    }

    fn string(e: *Encoder, s: []const u8) !void {
        try std.json.Stringify.value(s, .{}, e.io);
    }

    /// Standard base64, in chunks, so no allocation is needed for the output.
    /// A chunk is a multiple of three bytes, so every call but the last is
    /// padding-free and lands on a four-character boundary.
    fn base64(e: *Encoder, bytes: []const u8) !void {
        const codec = e.options.base64;
        const chunk: usize = 3072;
        var buffer: [chunk / 3 * 4]u8 = undefined;

        try e.io.writeByte('"');
        var rest = bytes;
        while (rest.len > chunk) {
            try e.io.writeAll(codec.encode(&buffer, rest[0..chunk]));
            rest = rest[chunk..];
        }
        if (rest.len > 0) try e.io.writeAll(codec.encode(&buffer, rest));
        try e.io.writeByte('"');
    }

    fn special(e: *Encoder, T: type, comptime form: wkt.Form, v: T) !void {
        switch (form) {
            .empty => try e.io.writeAll("{}"),
            .timestamp => {
                try e.io.writeByte('"');
                try wkt.writeTimestamp(e.io, v);
                try e.io.writeByte('"');
            },
            .duration => {
                try e.io.writeByte('"');
                try wkt.writeDuration(e.io, v);
                try e.io.writeByte('"');
            },
            .wrapper => try e.wrapper(T, wkt.wrapped(T).?, v.value),
            .field_mask => try e.fieldMask(v),
        }
    }

    /// A wrapper holds its value bare, with no object around it.
    fn wrapper(e: *Encoder, T: type, V: type, v: V) !void {
        if (V == []const u8) {
            if (comptime wkt.isBytesWrapper(T)) return e.base64(v);
            return e.string(v);
        }
        switch (@typeInfo(V)) {
            .int => |int| if (comptime int.bits == 64)
                try e.io.print("\"{d}\"", .{v})
            else
                try e.io.print("{d}", .{v}),
            .float => try e.float(V, v),
            .bool => try e.io.writeAll(if (v) "true" else "false"),
            else => unreachable,
        }
    }

    /// Field paths are snake_case on the wire and camelCase in JSON.
    fn fieldMask(e: *Encoder, v: wkt.FieldMask) !void {
        try e.io.writeByte('"');
        for (v.paths, 0..) |path, i| {
            if (i != 0) try e.io.writeByte(',');
            var upper = false;
            for (path) |c| {
                if (c == '_') {
                    upper = true;
                    continue;
                }
                try e.io.writeByte(if (upper) ascii.toUpper(c) else c);
                upper = false;
            }
        }
        try e.io.writeByte('"');
    }
};

const Decoder = struct {
    scanner: Scanner,
    gpa: Allocator,
    options: Options,

    fn read(d: *Decoder, comptime T: type) Error!T {
        var value: T = proto.init(T);
        try d.readInto(T, &value);
        return value;
    }

    fn readInto(d: *Decoder, comptime T: type, dst: *T) Error!void {
        if (comptime wkt.form(T)) |form| return d.readSpecial(T, form, dst);

        try d.take(.object_begin);
        while (true) {
            const key = try d.next();
            const name: []const u8 = switch (key) {
                .object_end => return,
                .string, .allocated_string => |s| s,
                else => return error.UnexpectedToken,
            };
            defer d.freeToken(key);
            try d.readField(T, name, dst);
        }
    }

    fn readField(d: *Decoder, comptime T: type, name: []const u8, dst: *T) Error!void {
        const fields = comptime proto.info(T).fields;
        inline for (fields) |f| {
            if (comptime f.elem == .oneof) {
                const U = f.elem.oneof;
                inline for (comptime proto.variants(U).fields) |v| {
                    if (matches(v.name, name)) return d.readCase(U, f.name, v, dst);
                }
            } else if (matches(f.name, name)) {
                return d.readValue(f, &@field(dst, f.name));
            }
        }
        if (d.options.ignore_unknown_fields) return d.skip();
        return error.UnknownField;
    }

    fn readCase(
        d: *Decoder,
        comptime U: type,
        comptime field_name: []const u8,
        comptime v: proto.Field,
        dst: anytype,
    ) Error!void {
        const value = try d.element(proto.ElemType(v.elem), v.elem);
        @field(dst, field_name) = @unionInit(U, v.name, value);
    }

    /// `null` is accepted for any field and leaves it as it was, which is the
    /// proto3 JSON rule for a field that is not set.
    fn readValue(d: *Decoder, comptime f: proto.Field, dst: *f.type) Error!void {
        const kind = try d.scanner.peekNextTokenType();
        if (kind == .null) {
            _ = try d.next();
            return;
        }
        if (f.repeated) {
            if (f.is_map) return d.readMap(f, dst);
            return d.readArray(f, dst);
        }
        if (f.optional) {
            const E = @typeInfo(f.type).optional.child;
            dst.* = try d.element(E, f.elem);
            return;
        }
        dst.* = try d.element(proto.ElemType(f.elem), f.elem);
    }

    fn readMap(d: *Decoder, comptime f: proto.Field, dst: *f.type) Error!void {
        if (try d.scanner.peekNextTokenType() != .object_begin) return error.UnexpectedToken;
        _ = try d.next();

        const E = proto.ElemType(f.elem);
        const kv = comptime proto.mapFields(E);
        var list: std.ArrayList(E) = .empty;
        defer list.deinit(d.gpa);
        while (true) {
            const tok = try d.next();
            const text: []const u8 = switch (tok) {
                .object_end => break,
                .string, .allocated_string => |s| s,
                else => return error.UnexpectedToken,
            };
            defer d.freeToken(tok);

            var entry: E = proto.init(E);
            @field(entry, kv.key.name) = try d.mapKeyValue(kv.key, text);
            const V = proto.ElemType(kv.value.elem);
            @field(entry, kv.value.name) = try d.element(V, kv.value.elem);
            try list.append(d.gpa, entry);
        }
        dst.* = try list.toOwnedSlice(d.gpa);
    }

    fn mapKeyValue(
        d: *Decoder,
        comptime k: proto.Field,
        text: []const u8,
    ) Error!proto.ElemType(k.elem) {
        const E = proto.ElemType(k.elem);
        return switch (k.elem) {
            .string => try d.gpa.dupe(u8, text),
            .scalar => |s| switch (s) {
                .bool => if (mem.eql(u8, text, "true"))
                    true
                else if (mem.eql(u8, text, "false"))
                    false
                else
                    return error.InvalidValue,
                else => std.fmt.parseInt(E, text, 10) catch return error.InvalidValue,
            },
            else => unreachable,
        };
    }

    fn readArray(d: *Decoder, comptime f: proto.Field, dst: *f.type) Error!void {
        if (try d.scanner.peekNextTokenType() != .array_begin) return error.UnexpectedToken;
        _ = try d.next();

        const E = proto.ElemType(f.elem);
        var list: std.ArrayList(E) = .empty;
        defer list.deinit(d.gpa);
        while (true) {
            const kind = try d.scanner.peekNextTokenType();
            if (kind == .array_end) {
                _ = try d.next();
                break;
            }
            // A null element has no meaning in a repeated field: there is no
            // presence to clear.
            if (kind == .null) return error.UnexpectedToken;
            try list.append(d.gpa, try d.element(E, f.elem));
        }
        dst.* = try list.toOwnedSlice(d.gpa);
    }

    fn element(d: *Decoder, E: type, comptime elem: proto.Elem) Error!E {
        return switch (elem) {
            .scalar => d.scalar(E),
            .@"enum" => |E1| d.enumValue(E1),
            .string => d.stringValue(),
            .bytes => d.bytesValue(),
            .message => |M| d.message(M),
            .oneof => unreachable,
        };
    }

    fn message(d: *Decoder, comptime M: type) Error!M {
        var value: M = proto.init(M);
        try d.readInto(M, &value);
        return value;
    }

    fn scalar(d: *Decoder, comptime E: type) Error!E {
        const tok = try d.next();
        defer d.freeToken(tok);

        const text: []const u8 = switch (tok) {
            .true => if (E == bool) return true else return error.UnexpectedToken,
            .false => if (E == bool) return false else return error.UnexpectedToken,
            .number, .allocated_number, .string, .allocated_string => |t| t,
            else => return error.UnexpectedToken,
        };

        return switch (@typeInfo(E)) {
            .int => std.fmt.parseInt(E, text, 10) catch error.InvalidValue,
            .float => parseFloatText(E, text),
            .bool => error.UnexpectedToken,
            else => @compileError(@typeName(E) ++ " is not a JSON scalar"),
        };
    }

    fn enumValue(d: *Decoder, comptime E: type) Error!E {
        const tok = try d.next();
        defer d.freeToken(tok);

        switch (tok) {
            .number, .allocated_number => |text| {
                const value = std.fmt.parseInt(@typeInfo(E).@"enum".tag_type, text, 10) catch
                    return error.InvalidValue;
                return std.enums.fromInt(E, value) orelse error.UnknownEnumTag;
            },
            .string, .allocated_string => |text| {
                inline for (@typeInfo(E).@"enum".field_names) |member| {
                    if (mem.eql(u8, member, text)) return @field(E, member);
                }
                return error.UnknownEnumTag;
            },
            else => return error.UnexpectedToken,
        }
    }

    // Zig 0.17 Scanner.next walks plain ASCII one byte at a time. Resume its
    // .string state after whole plain blocks. Keep value_start at the first
    // byte so that the scanner returns the full slice even for a late escape.
    fn stringToken(d: *Decoder) Error!Scanner.Token {
        const s = &d.scanner;
        if (try s.peekNextTokenType() == .string and s.state == .value) {
            const start = s.cursor + 1;
            const len = plainStringPrefix(s.input[start..]);
            if (len != 0) {
                s.value_start = start;
                s.cursor = start + len;
                s.state = .string;
            }
        }
        return d.next();
    }

    fn stringValue(d: *Decoder) Error![]const u8 {
        const tok = try d.stringToken();
        return switch (tok) {
            .string => |s| d.gpa.dupe(u8, s),
            // nextAlloc used the caller's allocator for the unescaped text.
            .allocated_string => |s| s,
            else => {
                d.freeToken(tok);
                return error.UnexpectedToken;
            },
        };
    }

    fn bytesValue(d: *Decoder) Error![]const u8 {
        const tok = try d.stringToken();
        defer d.freeToken(tok);
        const text: []const u8 = switch (tok) {
            .string, .allocated_string => |s| s,
            else => return error.UnexpectedToken,
        };
        return decodeBase64(d.gpa, text, d.options.base64);
    }

    fn readSpecial(d: *Decoder, T: type, comptime form: wkt.Form, dst: *T) Error!void {
        switch (form) {
            .empty => {
                try d.take(.object_begin);
                try d.take(.object_end);
            },
            .timestamp => {
                const text = try d.stringValue();
                defer d.gpa.free(text);
                dst.* = wkt.parseTimestamp(text) catch return error.InvalidValue;
            },
            .duration => {
                const text = try d.stringValue();
                defer d.gpa.free(text);
                dst.* = wkt.parseDuration(text) catch return error.InvalidValue;
            },
            .field_mask => dst.paths = try d.fieldMask(),
            .wrapper => {
                const kind = try d.scanner.peekNextTokenType();
                if (kind == .null) {
                    _ = try d.next();
                    return;
                }
                const V = wkt.wrapped(T).?;
                if (comptime V == []const u8) {
                    dst.value = if (comptime wkt.isBytesWrapper(T))
                        try d.bytesValue()
                    else
                        try d.stringValue();
                } else {
                    dst.value = try d.scalar(V);
                }
            },
        }
    }

    fn fieldMask(d: *Decoder) Error![]const []const u8 {
        const text = try d.stringValue();
        defer d.gpa.free(text);
        var list: std.ArrayList([]const u8) = .empty;
        errdefer list.deinit(d.gpa);
        var rest = text;
        while (rest.len != 0) {
            const comma = mem.findScalar(u8, rest, ',') orelse rest.len;
            try list.append(d.gpa, try snakeCase(d.gpa, rest[0..comma]));
            rest = if (comma == rest.len) "" else rest[comma + 1 ..];
        }
        return list.toOwnedSlice(d.gpa);
    }

    fn end(d: *Decoder) Error!void {
        const tok = try d.next();
        defer d.freeToken(tok);
        if (std.meta.activeTag(tok) != .end_of_document) return error.UnexpectedToken;
    }

    fn skip(d: *Decoder) Error!void {
        const kind = try d.scanner.peekNextTokenType();
        switch (kind) {
            .object_begin, .array_begin => {
                _ = try d.next();
                var depth: usize = 1;
                while (depth > 0) {
                    const inner = try d.scanner.peekNextTokenType();
                    const tok = try d.next();
                    d.freeToken(tok);
                    switch (inner) {
                        .object_begin, .array_begin => depth += 1,
                        .object_end, .array_end => depth -= 1,
                        else => {},
                    }
                }
            },
            else => {
                const tok = try d.next();
                d.freeToken(tok);
            },
        }
    }

    fn take(d: *Decoder, comptime tag: std.meta.Tag(Scanner.Token)) Error!void {
        const tok = try d.next();
        defer d.freeToken(tok);
        if (std.meta.activeTag(tok) != tag) return error.UnexpectedToken;
    }

    fn next(d: *Decoder) Error!Scanner.Token {
        return d.scanner.nextAlloc(d.gpa, .alloc_if_needed);
    }

    fn freeToken(d: *Decoder, tok: Scanner.Token) void {
        switch (tok) {
            .allocated_string => |s| d.gpa.free(s),
            .allocated_number => |s| d.gpa.free(s),
            else => {},
        }
    }
};

// RFC 8259 section 7. Leave the first block with a quote, escape, control
// byte or non-ASCII byte to the scanner, along with any partial block.
fn plainStringPrefix(text: []const u8) usize {
    const width = simd.suggestVectorLength(u8) orelse return 0;
    const Block = @Vector(width, u8);
    var rest = text;
    while (rest.len >= width) : (rest = rest[width..]) {
        const bytes: Block = rest[0..width].*;
        const stop = (bytes == @as(Block, @splat('"'))) | (bytes == @as(Block, @splat('\\'))) |
            (bytes < @as(Block, @splat(0x20))) | (bytes >= @as(Block, @splat(0x80)));
        if (@reduce(.Or, stop)) break;
    }
    return text.len - rest.len;
}

fn parseFloatText(comptime E: type, text: []const u8) Error!E {
    if (mem.eql(u8, text, "NaN")) return math.nan(E);
    if (mem.eql(u8, text, "Infinity")) return math.inf(E);
    if (mem.eql(u8, text, "-Infinity")) return -math.inf(E);
    return std.fmt.parseFloat(E, text) catch error.InvalidValue;
}

/// Base64 into memory the caller owns. The mapping accepts the standard and
/// URL-safe alphabets, with or without padding, so the text is normalized
/// before the codec sees it. A codec takes one alphabet and one padding rule.
fn decodeBase64(gpa: Allocator, text: []const u8, codec: Base64) Error![]const u8 {
    if (text.len == 0) return &.{};

    // Most text is already canonical, and then the normalization is a check
    // rather than a copy.
    var owned: ?[]u8 = null;
    defer if (owned) |buffer| gpa.free(buffer);

    var source = text;
    if (!isCanonicalBase64(text)) {
        const padded = try gpa.alloc(u8, mem.alignForward(usize, text.len, 4));
        owned = padded;
        for (text, 0..) |c, i| {
            padded[i] = switch (c) {
                '-' => '+',
                '_' => '/',
                else => c,
            };
        }
        @memset(padded[text.len..], '=');
        source = padded;
    }

    const size = codec.decoded_len(source) catch return error.InvalidBase64;
    const out = try gpa.alloc(u8, size);
    errdefer gpa.free(out);
    const written = codec.decode(out, source) catch return error.InvalidBase64;
    // The allocation is the exact size the codec promised, so a codec that
    // disagrees with itself is a bug and not a slice to hand back.
    if (written.len != size) return error.InvalidBase64;
    return out;
}

/// Whether `text` is standard base64 with padding, the form every codec in
/// the world takes: a multiple of four characters, no pad in the middle, and
/// the standard alphabet.
fn isCanonicalBase64(text: []const u8) bool {
    if (text.len % 4 != 0) return false;
    const body = mem.trimEnd(u8, text, "=");
    if (text.len - body.len > 2) return false;
    // In Zig 0.17, findScalar uses vectors but findAny tests each byte.
    inline for ("-_=") |c| {
        if (mem.findScalar(u8, body, c) != null) return false;
    }
    return true;
}

/// `userName` becomes `user_name`: the field-mask form is camelCase, and the
/// paths it names are snake_case.
fn snakeCase(gpa: Allocator, path: []const u8) Error![]const u8 {
    var extra: usize = 0;
    for (path) |c| {
        if (ascii.isUpper(c)) extra += 1;
    }
    const out = try gpa.alloc(u8, path.len + extra);
    var len: usize = 0;
    for (path) |c| {
        if (ascii.isUpper(c)) {
            out[len] = '_';
            len += 1;
            out[len] = ascii.toLower(c);
        } else {
            out[len] = c;
        }
        len += 1;
    }
    return out;
}

test jsonName {
    try testing.expectEqualStrings("userId", comptime jsonName("user_id"));
    try testing.expectEqualStrings("type", comptime jsonName("type"));
    try testing.expectEqualStrings("i32", comptime jsonName("i32"));
    try testing.expectEqualStrings(
        "sourceContextFilePath",
        comptime jsonName("source_context_file_path"),
    );
}

test "snake case is the inverse for the paths it writes" {
    const gpa = testing.allocator;
    const snake = try snakeCase(gpa, "user.displayName");
    defer gpa.free(snake);
    try testing.expectEqualStrings("user.display_name", snake);
}

test "base64 accepts both alphabets and no padding, and a codec can be supplied" {
    const gpa = testing.allocator;
    const cases = [_]struct { text: []const u8, bytes: []const u8 }{
        .{ .text = "aGVsbG8=", .bytes = "hello" },
        .{ .text = "aGVsbG8", .bytes = "hello" },
        .{ .text = "aGVsbG8h", .bytes = "hello!" },
        .{ .text = "-_8", .bytes = &.{ 0xfb, 0xff } },
        .{ .text = "+/8=", .bytes = &.{ 0xfb, 0xff } },
        .{ .text = "", .bytes = "" },
    };
    for (cases) |case| {
        const bytes = try decodeBase64(gpa, case.text, base64_std);
        defer gpa.free(bytes);
        try testing.expectEqualSlices(u8, case.bytes, bytes);
    }

    // Only the padded standard form skips the copy.
    try testing.expect(isCanonicalBase64("aGVsbG8="));
    try testing.expect(isCanonicalBase64(""));
    try testing.expect(!isCanonicalBase64("aGVsbG8"));
    try testing.expect(!isCanonicalBase64("-_8="));
    try testing.expect(!isCanonicalBase64("A==="));
}

/// A codec that counts calls, to show that `Options.base64` is the one used.
const Counting = struct {
    var encoded: usize = 0;
    var decoded: usize = 0;

    const codec: Base64 = .{
        .encoded_len = stdEncodedLen,
        .encode = countEncode,
        .decoded_len = stdDecodedLen,
        .decode = countDecode,
    };

    fn countEncode(dest: []u8, source: []const u8) []const u8 {
        encoded += 1;
        return stdEncode(dest, source);
    }

    fn countDecode(dest: []u8, source: []const u8) std.base64.Error![]const u8 {
        decoded += 1;
        return stdDecode(dest, source);
    }
};

test "a bytes field larger than a chunk survives, and the codec is the one passed" {
    const gpa = testing.allocator;

    var blob: [8000]u8 = undefined;
    var seed: u64 = 1;
    for (&blob) |*b| {
        seed = seed *% 6364136223846793005 +% 1442695040888963407;
        b.* = @truncate(seed >> 33);
    }

    // 8000 bytes is more than one chunk's worth of base64, which is where the
    // chunk arithmetic has to be right.
    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    Counting.encoded = 0;
    Counting.decoded = 0;
    try encode(test_Msg, .{ .blob = &blob }, .{ .base64 = Counting.codec }, &out.writer);
    try testing.expect(Counting.encoded > 1);

    var parsed = try decode(
        test_Msg,
        out.written(),
        .{ .base64 = Counting.codec },
        gpa,
    );
    defer parsed.deinit();
    try testing.expect(Counting.decoded >= 1);
    try testing.expectEqualSlices(u8, &blob, parsed.value.blob);

    // The bytes on the wire are the same whichever codec wrote them.
    var plain: Io.Writer.Allocating = .init(gpa);
    defer plain.deinit();
    try encode(test_Msg, .{ .blob = &blob }, .{}, &plain.writer);
    try testing.expectEqualStrings(plain.written(), out.written());
}

const test_Kind = enum(i32) {
    UNKNOWN = 0,
    FIRST = 1,
};

const test_Inner = struct {
    pub const protobuf: proto.Descriptor(@This()) = .{
        .n = proto.field(1),
        .label = proto.string(2),
    };

    n: i32 = 0,
    label: []const u8 = "",
};

const test_Pick = union(enum) {
    pub const protobuf: proto.Variants(@This()) = .{
        .number = proto.field(20),
        .note = proto.string(21),
    };

    number: i32,
    note: []const u8,
};

const test_Msg = struct {
    pub const protobuf: proto.Descriptor(@This()) = .{
        .id = proto.field(1),
        .big = proto.field(2),
        .flag = proto.field(3),
        .flt = proto.field(4),
        .text = proto.string(5),
        .blob = proto.bytes(6),
        .kind = proto.field(7),
        .inner = proto.field(8),
        .words = proto.string(9),
        .nums = proto.field(10),
        .nick = proto.string(11),
        .pick = proto.oneof(),
        .user_id = proto.field(13),
    };

    id: i32 = 0,
    big: i64 = 0,
    flag: bool = false,
    flt: f64 = 0,
    text: []const u8 = "",
    blob: []const u8 = "",
    kind: test_Kind = .UNKNOWN,
    inner: test_Inner = .{},
    words: []const []const u8 = &.{},
    nums: []const i32 = &.{},
    nick: ?[]const u8 = null,
    pick: ?test_Pick = null,
    user_id: i32 = 0,
};

fn testSample() test_Msg {
    return .{
        .id = 7,
        .big = -9_000_000_000_000,
        .flag = true,
        .flt = 1.5,
        .text = "hello",
        .blob = &.{ 0xfb, 0xff },
        .kind = .FIRST,
        .inner = .{ .n = 1, .label = "x" },
        .words = &.{ "a", "" },
        .nums = &.{ 1, -2 },
        .pick = .{ .number = 3 },
        .user_id = 42,
    };
}

const test_sample_json =
    "{\"id\":7,\"big\":\"-9000000000000\",\"flag\":true,\"flt\":1.5,\"text\":\"hello\"," ++
    "\"blob\":\"+/8=\",\"kind\":\"FIRST\",\"inner\":{\"n\":1,\"label\":\"x\"}," ++
    "\"words\":[\"a\",\"\"],\"nums\":[1,-2],\"number\":3,\"userId\":42}";

test "a message writes the mapping, and reads it back" {
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try encode(test_Msg, testSample(), .{}, &out.writer);
    try testing.expectEqualStrings(test_sample_json, out.written());

    var parsed = try decode(test_Msg, test_sample_json, .{}, testing.allocator);
    defer parsed.deinit();
    const back = parsed.value;

    try testing.expectEqual(@as(i32, 7), back.id);
    try testing.expectEqual(@as(i64, -9_000_000_000_000), back.big);
    try testing.expect(back.flag);
    try testing.expectEqual(@as(f64, 1.5), back.flt);
    try testing.expectEqualStrings("hello", back.text);
    try testing.expectEqualSlices(u8, &.{ 0xfb, 0xff }, back.blob);
    try testing.expectEqual(test_Kind.FIRST, back.kind);
    try testing.expectEqual(@as(i32, 1), back.inner.n);
    try testing.expectEqualStrings("x", back.inner.label);
    try testing.expectEqual(@as(usize, 2), back.words.len);
    try testing.expectEqualStrings("", back.words[1]);
    try testing.expectEqualSlices(i32, &.{ 1, -2 }, back.nums);
    try testing.expectEqual(@as(i32, 3), back.pick.?.number);
    try testing.expectEqual(@as(i32, 42), back.user_id);
}

test "the proto names are written when asked for" {
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try encode(test_Msg, .{ .user_id = 42 }, .{ .use_proto_names = true }, &out.writer);
    try testing.expectEqualStrings("{\"user_id\":42}", out.written());

    // The parser reads either spelling whatever the option says.
    var parsed = try decode(test_Msg, "{\"user_id\":42}", .{}, testing.allocator);
    defer parsed.deinit();
    try testing.expectEqual(@as(i32, 42), parsed.value.user_id);
}

test "a number and a string both parse, and out-of-range is an error" {
    var from_string = try decode(test_Msg, "{\"big\":\"-5\"}", .{}, testing.allocator);
    defer from_string.deinit();
    try testing.expectEqual(@as(i64, -5), from_string.value.big);

    var from_number = try decode(test_Msg, "{\"big\":-5}", .{}, testing.allocator);
    defer from_number.deinit();
    try testing.expectEqual(@as(i64, -5), from_number.value.big);

    try testing.expectError(
        error.InvalidValue,
        decode(test_Msg, "{\"id\":9999999999}", .{}, testing.allocator),
    );
}

test "null leaves a field alone and unknown keys are refused" {
    var parsed = try decode(test_Msg, "{\"id\":null,\"nick\":null}", .{}, testing.allocator);
    defer parsed.deinit();
    try testing.expectEqual(@as(i32, 0), parsed.value.id);
    try testing.expectEqual(@as(?[]const u8, null), parsed.value.nick);

    try testing.expectError(
        error.UnknownField,
        decode(test_Msg, "{\"nope\":1}", .{}, testing.allocator),
    );

    var ignored = try decode(
        test_Msg,
        "{\"nope\":{\"a\":[1,2]},\"id\":5}",
        .{ .ignore_unknown_fields = true },
        testing.allocator,
    );
    defer ignored.deinit();
    try testing.expectEqual(@as(i32, 5), ignored.value.id);
}

test "floats that JSON cannot say are strings" {
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try encode(test_Msg, .{ .flt = math.nan(f64) }, .{}, &out.writer);
    try testing.expectEqualStrings("{\"flt\":\"NaN\"}", out.written());

    var parsed = try decode(test_Msg, "{\"flt\":\"-Infinity\"}", .{}, testing.allocator);
    defer parsed.deinit();
    try testing.expect(math.isInf(parsed.value.flt));
    try testing.expect(parsed.value.flt < 0);
}

test "trailing characters are refused" {
    // The scanner sees a second document before `end` does.
    try testing.expectError(
        error.SyntaxError,
        decode(test_Msg, "{} {}", .{}, testing.allocator),
    );
}

test "an enum tag with no member is refused" {
    try testing.expectError(
        error.UnknownEnumTag,
        decode(test_Msg, "{\"kind\":\"NOPE\"}", .{}, testing.allocator),
    );
    try testing.expectError(
        error.UnknownEnumTag,
        decode(test_Msg, "{\"kind\":9}", .{}, testing.allocator),
    );
}

test "a string is escaped and a slash is not" {
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try encode(test_Msg, .{ .text = "a\"b\\c\td\u{1F600}" }, .{}, &out.writer);
    try testing.expectEqualStrings(
        "{\"text\":\"a\\\"b\\\\c\\td\u{1F600}\"}",
        out.written(),
    );

    var parsed = try decode(test_Msg, out.written(), .{}, testing.allocator);
    defer parsed.deinit();
    try testing.expectEqualStrings("a\"b\\c\td\u{1F600}", parsed.value.text);
}

test "a map is an object, and an integer key is a quoted member name" {
    const ById = struct {
        pub const protobuf: proto.Descriptor(@This()) = .{
            .key = proto.field(1),
            .value = proto.string(2),
        };

        key: i32 = 0,
        value: []const u8 = "",
    };

    const Named = struct {
        pub const protobuf: proto.Descriptor(@This()) = .{
            .key = proto.string(1),
            .value = proto.field(2),
        };

        key: []const u8 = "",
        value: test_Inner = .{},
    };

    const Msg = struct {
        pub const protobuf: proto.Descriptor(@This()) = .{
            .by_id = proto.map(1),
            .named = proto.map(2),
        };

        by_id: []const ById = &.{},
        named: []const Named = &.{},
    };

    const value: Msg = .{
        .by_id = &.{ .{ .key = 2, .value = "two" }, .{ .key = 10, .value = "ten" } },
        .named = &.{.{ .key = "a", .value = .{ .n = 1, .label = "first" } }},
    };

    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try encode(Msg, value, .{}, &out.writer);
    try testing.expectEqualStrings(
        "{\"byId\":{\"2\":\"two\",\"10\":\"ten\"},\"named\":{\"a\":{\"n\":1,\"label\":\"first\"}}}",
        out.written(),
    );

    var parsed = try decode(Msg, out.written(), .{}, testing.allocator);
    defer parsed.deinit();
    try testing.expectEqual(@as(usize, 2), parsed.value.by_id.len);
    try testing.expectEqual(@as(i32, 10), parsed.value.by_id[1].key);
    try testing.expectEqualStrings("ten", parsed.value.by_id[1].value);
    try testing.expectEqualStrings("a", parsed.value.named[0].key);
    try testing.expectEqualStrings("first", parsed.value.named[0].value.label);

    // A member name that is not a number is not a key of an integer map.
    try testing.expectError(
        error.InvalidValue,
        decode(Msg, "{\"byId\":{\"one\":\"x\"}}", .{}, testing.allocator),
    );
}

test "the well-known types have their own forms" {
    const When = struct {
        pub const protobuf: proto.Descriptor(@This()) = .{
            .when = proto.field(1),
            .how_long = proto.field(2),
            .count = proto.field(3),
            .raw = proto.field(4),
            .mask = proto.field(5),
            .nothing = proto.field(6),
        };

        when: ?wkt.Timestamp = null,
        how_long: ?wkt.Duration = null,
        count: ?wkt.Int32Value = null,
        raw: ?wkt.BytesValue = null,
        mask: ?wkt.FieldMask = null,
        nothing: ?wkt.Empty = null,
    };

    const value: When = .{
        .when = .{ .seconds = 1_712_320_496, .nanos = 500_000_000 },
        .how_long = .{ .seconds = -3, .nanos = -500_000_000 },
        .count = .{ .value = 5 },
        .raw = .{ .value = &.{ 0xfb, 0xff } },
        .mask = .{ .paths = &.{ "user_id", "display_name" } },
        .nothing = .{},
    };

    const expected =
        "{\"when\":\"2024-04-05T12:34:56.500Z\",\"howLong\":\"-3.500s\"," ++
        "\"count\":5,\"raw\":\"+/8=\",\"mask\":\"userId,displayName\"," ++
        "\"nothing\":{}}";

    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try encode(When, value, .{}, &out.writer);
    try testing.expectEqualStrings(expected, out.written());

    var parsed = try decode(When, expected, .{}, testing.allocator);
    defer parsed.deinit();
    const back = parsed.value;
    try testing.expectEqual(@as(i64, 1_712_320_496), back.when.?.seconds);
    try testing.expectEqual(@as(i32, 500_000_000), back.when.?.nanos);
    try testing.expectEqual(@as(i64, -3), back.how_long.?.seconds);
    try testing.expectEqual(@as(i32, -500_000_000), back.how_long.?.nanos);
    try testing.expectEqual(@as(i32, 5), back.count.?.value);
    try testing.expectEqualSlices(u8, &.{ 0xfb, 0xff }, back.raw.?.value);
    try testing.expectEqual(@as(usize, 2), back.mask.?.paths.len);
    try testing.expectEqualStrings("user_id", back.mask.?.paths[0]);
    try testing.expectEqualStrings("display_name", back.mask.?.paths[1]);
}

// A whole number of base64 groups and several blocks of plain ASCII.
const test_plain = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA";

test "an escaped string costs no more allocations than the scanner token" {
    const input = "\"" ++ test_plain ++ "\\nend\"";
    // Disable in-place resizes so that both runs pay the same cost for the token.
    var counter: testing.FailingAllocator = .init(testing.allocator, .{ .resize_fail_index = 0 });
    const gpa = counter.allocator();
    var scanner: Scanner = .initCompleteInput(gpa, input);
    defer scanner.deinit();
    const token = (try scanner.nextAlloc(gpa, .alloc_if_needed)).allocated_string;
    defer gpa.free(token);
    const allocations = counter.allocations;

    const result = try decodeLeaky(wkt.StringValue, input, .{}, gpa);
    defer gpa.free(result.value);
    try testing.expectEqualStrings(token, result.value);
    try testing.expectEqual(allocations, counter.allocations - allocations);
}

fn expectStringParity(input: []const u8) !void {
    const gpa = testing.allocator;
    const expected = std.json.parseFromSlice([]const u8, gpa, input, .{}) catch |err| {
        return testing.expectError(err, decode(wkt.StringValue, input, .{}, gpa));
    };
    defer expected.deinit();
    var actual = try decode(wkt.StringValue, input, .{}, gpa);
    defer actual.deinit();
    try testing.expectEqualStrings(expected.value, actual.value.value);
}

test "string values match std.json on every byte, escapes, and truncated input" {
    // A complete block follows the first block. A special byte in it must stop the scan.
    var input: [130]u8 = @splat('a');
    input[0] = '"';
    input[input.len - 1] = '"';
    for (0..256) |byte| {
        const i = 1 + 64 + byte % 32;
        input[i] = @intCast(byte);
        try expectStringParity(&input);
        input[i] = 'a';
    }

    const start = " \n\"" ++ test_plain;
    for ([_][]const u8{
        start ++ "\"",         start ++ "x\" ",           start ++ "\\\"\\\\\\/\\u0000\"",
        start ++ "é\\uD834\\uDD1E\"",
        start ++ "\\uDC00\"",  start ++ "\\uD834\"",      start ++ "\\q\"",
        start ++ "\xc0\x80\"", start ++ "\xed\xa0\x80\"", start,
        start ++ "\\",         start ++ "\\u00",          start ++ "\xf0\x90",
        start ++ "\"{}",
    }) |text| try expectStringParity(text);
}

fn checkStringOwnership(gpa: Allocator) !void {
    var input = ("{\"words\":[ \"" ++ test_plain ++ "\", \"" ++ test_plain ++ "\\n\"]," ++
        "\"inner\":{\"label\": \"" ++ test_plain ++ "\"},\"note\":\"" ++ test_plain ++ "\"," ++
        "\"blob\":\"" ++ test_plain ++ "+/8=\",\"id\":7}").*;
    var parsed = try decode(test_Msg, &input, .{}, gpa);
    defer parsed.deinit();
    @memset(&input, 0xff);
    const value = parsed.value;
    try testing.expectEqualStrings(test_plain, value.words[0]);
    try testing.expectEqualStrings(test_plain ++ "\n", value.words[1]);
    try testing.expectEqualStrings(test_plain, value.inner.label);
    try testing.expectEqualStrings(test_plain, value.pick.?.note);
    try testing.expectEqualSlices(u8, &.{ 0xfb, 0xff }, value.blob[48..]);
    try testing.expectEqual(7, value.id);
}

test "strings and bytes survive input reuse and release the arena on allocation failure" {
    try testing.checkAllAllocationFailures(testing.allocator, checkStringOwnership, .{});
}

test "bytes accept both alphabets and JSON escapes but reject malformed input" {
    const start = "\"" ++ test_plain;
    for ([_][]const u8{
        start ++ "+/8=\"",               start ++ "+/8\"", start ++ "-_8=\"", start ++ "-_8\"",
        start ++ "\\u002b\\/8\\u003d\"",
    }) |input| {
        const result = try decodeLeaky(wkt.BytesValue, input, .{}, testing.allocator);
        defer testing.allocator.free(result.value);
        const zeros: [48]u8 = @splat(0);
        try testing.expectEqualSlices(u8, &zeros, result.value[0..48]);
        try testing.expectEqualSlices(u8, &.{ 0xfb, 0xff }, result.value[48..]);
    }
    const gpa = testing.allocator;
    for ([_][]const u8{ start ++ "A===\"", start ++ "A=AA\"", start ++ "!AAA\"" }) |input| {
        try testing.expectError(error.InvalidBase64, decode(wkt.BytesValue, input, .{}, gpa));
    }
    try testing.expectError(error.SyntaxError, decode(wkt.BytesValue, start ++ "\n\"", .{}, gpa));
    try testing.expectError(error.UnexpectedEndOfInput, decode(wkt.BytesValue, start, .{}, gpa));
    try testing.expectError(error.UnexpectedToken, decode(wkt.StringValue, "42", .{}, gpa));
    const broken = "{\"words\":[\"" ++ test_plain ++ "\" \"other\"]}";
    try testing.expectError(error.SyntaxError, decode(test_Msg, broken, .{}, gpa));
}
