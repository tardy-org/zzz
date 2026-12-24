/// https://datatracker.ietf.org/doc/html/rfc3986/#section-6.2.2.1
/// Queries are case sensitive by default
pub const Queries = @This();

arena_state: ArenaAllocator.State,
map: std.StringHashMapUnmanaged([]const u8),

pub fn init(gpa: mem.Allocator, config: Config) OoM!Queries {
    var new: Queries = .{
        .arena_state = .init,
        .map = .empty,
    };

    try new.map.ensureTotalCapacity(
        gpa,
        config.queries_count_max,
    );
    errdefer new.map.deinit(gpa);

    return new;
}

pub fn deinit(queries: *Queries, gpa: mem.Allocator) void {
    var arena_alloc = queries.arena_state.promote(gpa);
    defer queries.arena_state = arena_alloc.state;

    queries.map.deinit(gpa);
    arena_alloc.deinit();
}

pub fn clear(queries: *Queries, gpa: mem.Allocator) void {
    var arena_alloc = queries.arena_state.promote(gpa);
    defer queries.arena_state = arena_alloc.state;

    queries.map.clearRetainingCapacity();
    _ = arena_alloc.reset(.retain_capacity);
}

pub fn put(
    queries: *Queries,
    key: []const u8,
    value: []const u8,
) void {
    queries.map.putAssumeCapacity(key, value);
}

pub fn get(
    queries: *Queries,
    key: []const u8,
) ?[]const u8 {
    return queries.map.get(key);
}

/// https://url.spec.whatwg.org/#urlencoded-parsing
pub fn urlDecoding(
    queries: *Queries,
    gpa: mem.Allocator,
    url: []const u8,
) !void {
    if (url.len == 0) return;
    debug.assert(url[0] != '?');

    var iter = mem.tokenizeScalar(
        u8,
        url[0..],
        '&',
    );

    var arena_alloc = queries.arena_state.promote(gpa);
    const arena = arena_alloc.allocator();

    while (iter.next()) |key_value| {
        const split_idx = mem.findScalar(
            u8,
            key_value,
            '=',
        ) orelse return error.MissingValue;

        const hex_bytes_size = 2;
        if (key_value.len < split_idx + hex_bytes_size) return error.MissingValue;

        const key = key_value[0..split_idx];
        const value = key_value[(split_idx + 1)..];

        if (mem.findScalar(u8, value, '=') != null)
            return error.MalformedPair;

        defer queries.arena_state = arena_alloc.state;

        const decoded_key = try percentDecode(
            arena,
            key,
        );
        errdefer arena.free(decoded_key);

        const decoded_value = try percentDecode(
            arena,
            value,
        );
        errdefer arena.free(decoded_value);

        // Later values will clobber earlier ones.
        queries.put(decoded_key, decoded_value);
    }
}

/// https://url.spec.whatwg.org/#percent-decode
/// Caller owns the returned memory and must free it
pub fn percentDecode(gpa: mem.Allocator, input: []const u8) ![]const u8 {
    var list: std.ArrayList(u8) = try .initCapacity(gpa, input.len);
    defer list.deinit(gpa);

    var input_index: usize = 0;
    while (input_index < input.len) : (input_index += 1) {
        const byte = input[input_index];
        switch (byte) {
            '%' => {
                const hex_bytes_size = 2;
                debug.assert(input_index + hex_bytes_size < input.len);

                const next_hex =
                    input[input_index + 1 ..][0..hex_bytes_size];

                switch (next_hex[0]) {
                    // 0...9, A...F, a...f
                    0x30...0x39, 0x41...0x46, 0x61...0x66 => {
                        switch (next_hex[1]) {
                            0x30...0x39, 0x41...0x46, 0x61...0x66 => {
                                const next_byte = try fmt.parseInt(
                                    u8,
                                    next_hex,
                                    16,
                                );
                                defer input_index += hex_bytes_size;

                                list.appendAssumeCapacity(next_byte);
                            },
                            else => {
                                list.appendAssumeCapacity(byte);
                            },
                        }
                    },
                    else => {
                        list.appendAssumeCapacity(byte);
                    },
                }
            },
            // https://url.spec.whatwg.org/#application/x-www-form-urlencoded
            // Replace any 0x2B (+) in name and value with 0x20 (SP)
            '+' => list.appendAssumeCapacity(' '),
            else => list.appendAssumeCapacity(byte),
        }
    }

    try list.shrinkToLen(gpa);

    return list.toOwnedSliceAssert();
}

test percentDecode {
    const gpa = testing.allocator;

    const inputs: [2]struct { []const u8, []const u8 } = .{
        .{ "%25%s%1G", "%%s%1G" },
        .{ "‽%25%2E", &.{ 0xE2, 0x80, 0xBD, 0x25, 0x2E } },
    };

    for (inputs) |tests_values| {
        const input, const expected = tests_values;
        const actual = try percentDecode(gpa, input);
        defer gpa.free(actual);

        try testing.expectEqualSlices(u8, expected[0..], actual);
    }
}

test "Queries reuse after clear()" {
    const gpa = std.testing.allocator;

    var queries: Queries = try .init(gpa, .{ .queries_count_max = 8 });
    defer queries.deinit(gpa);

    try queries.urlDecoding(gpa, "user_id=1&filter=all&param=value");

    try testing.expectEqualStrings("1", queries.get("user_id").?);
    try testing.expectEqualStrings("all", queries.get("filter").?);
    try testing.expectEqualStrings("value", queries.get("param").?);

    queries.clear(gpa);

    try queries.urlDecoding(gpa, "user_id=2");
    try testing.expectEqualStrings("2", queries.get("user_id").?);
}

test {
    testing.refAllDecls(@This());
}

const Config = struct {
    queries_count_max: u32,
};

const std = @import("std");
const mem = std.mem;
const fmt = std.fmt;
const debug = std.debug;
const testing = std.testing;
const ArenaAllocator = std.heap.ArenaAllocator;
const OoM = mem.Allocator.Error;
