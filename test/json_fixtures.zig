//! Structural equality for the JSON fixture tests.
//!
//! Two JSON documents say the same thing when they hold the same values, in
//! the same array order, under the same member names. Whitespace and the order
//! of an object's members carry no meaning, so they are not compared.

const std = @import("std");
const json = std.json;
const testing = std.testing;

/// Compare two JSON documents, or fail with an error naming what differs.
pub fn expectSame(expected: []const u8, actual: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();

    const want = try json.parseFromSliceLeaky(json.Value, gpa, expected, .{});
    const got = try json.parseFromSliceLeaky(json.Value, gpa, actual, .{});
    try same(want, got);
}

fn same(want: json.Value, got: json.Value) !void {
    if (std.meta.activeTag(want) != std.meta.activeTag(got)) return error.JsonTypeMismatch;

    switch (want) {
        .null => {},
        .bool => |x| try testing.expectEqual(x, got.bool),
        .integer => |x| try testing.expectEqual(x, got.integer),
        .float => |x| try testing.expectEqual(x, got.float),
        .number_string => |x| try testing.expectEqualStrings(x, got.number_string),
        .string => |x| try testing.expectEqualStrings(x, got.string),
        .array => |x| {
            try testing.expectEqual(x.items.len, got.array.items.len);
            for (x.items, got.array.items) |a, b| try same(a, b);
        },
        .object => |x| {
            try testing.expectEqual(x.count(), got.object.count());
            var members = x.iterator();
            while (members.next()) |member| {
                // A JSON object is a set of members, not a list: a peer that
                // writes the map in another order says the same thing.
                const other = got.object.get(member.key_ptr.*) orelse
                    return error.JsonMissingMember;
                try same(member.value_ptr.*, other);
            }
        },
    }
}
