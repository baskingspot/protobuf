//! Quoted ProtoJSON strings and map keys.

const std = @import("std");
const fmt = std.fmt;
const Io = std.Io;
const testing = std.testing;
const unicode = std.unicode;

/// Reject malformed UTF-8 before the first quote. A byte array cannot stand in for a string.
pub fn write(io: *Io.Writer, text: []const u8) (Io.Writer.Error || error{InvalidValue})!void {
    if (!unicode.utf8ValidateSlice(text)) return error.InvalidValue;

    try io.writeByte('"');
    var start: usize = 0;
    for (text, 0..) |byte, i| {
        const escaped: []const u8 = switch (byte) {
            '"' => "\\\"",
            '\\' => "\\\\",
            0x08 => "\\b",
            '\t' => "\\t",
            '\n' => "\\n",
            0x0c => "\\f",
            '\r' => "\\r",
            0x00...0x07, 0x0b, 0x0e...0x1f => &("\\u00".* ++ fmt.hex(byte)),
            else => continue,
        };
        try io.writeAll(text[start..i]);
        try io.writeAll(escaped);
        start = i + 1;
    }
    try io.writeAll(text[start..]);
    try io.writeByte('"');
}

test "strings escape quotes, backslashes and controls but preserve UTF-8" {
    try expectQuoted("", "\"\"");
    try expectQuoted("a\"b\\c/d", "\"a\\\"b\\\\c/d\"");
    try expectQuoted("\x00\x07\x08\t\n\x0b\x0c\r\x0e\x1f",
        \\"\u0000\u0007\b\t\n\u000b\f\r\u000e\u001f"
    );
    const plain = "\x7f\u{e9}\u{2028}\u{2029}\u{1d11e}";
    try expectQuoted(plain, "\"" ++ plain ++ "\"");
}

fn expectQuoted(text: []const u8, comptime quoted: []const u8) !void {
    var buffer: [quoted.len]u8 = undefined;
    var io: Io.Writer = .fixed(&buffer);
    try write(&io, text);
    try testing.expectEqualStrings(quoted, io.buffered());

    for (0..quoted.len) |capacity| {
        io = .fixed(buffer[0..capacity]);
        try testing.expectError(error.WriteFailed, write(&io, text));
    }
}

test "malformed UTF-8 leaves the writer untouched" {
    const invalid = [_][]const u8{
        "\x80", // Lone continuation byte.
        "\xc0\xaf", // Overlong slash.
        "\xed\xa0\x80", // Surrogate.
        "\xf4\x90\x80\x80", // Above U+10FFFF.
        "prefix\n\xe2\x82", // Truncated final character.
    };
    var buffer: [32]u8 = undefined;
    var io: Io.Writer = .fixed(&buffer);
    for (invalid) |text| {
        try testing.expectError(error.InvalidValue, write(&io, text));
        try testing.expectEqualStrings("", io.buffered());
    }
}
