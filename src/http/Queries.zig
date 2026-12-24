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

    var arena_alloc = new.arena_state.promote(gpa);
    errdefer arena_alloc.deinit();
    {
        // Zig doesn't allow updating `new.arena_state` through defer on return, because
        // when return is hit, the value of the `new` variable is set in stone at it
        // result location. So though defer updates the initial copy of `new` which is
        // in some section of the local stack memory, this change isn't reflected in the
        // return value's result location copy so it remains unchanged .ie (defer isn't
        // allowed to change the return value of a function). So we instead create a new
        // scope where allocations happen and the arena allocator state changes, so that
        // on defer from this scope, `new.arena_state` is updated with the latest arena
        // state ensuring that on return, the return result location has the latest copy
        defer new.arena_state = arena_alloc.state;

        try new.map.ensureTotalCapacity(
            arena_alloc.allocator(),
            config.queries_count_max,
        );
        errdefer new.map.deinit(arena_alloc.allocator());
    }

    return new;
}

pub fn deinit(queries: *Queries, gpa: mem.Allocator) void {
    var arena_alloc = queries.arena_state.promote(gpa);
    defer queries.arena_state = arena_alloc.state;

    queries.map.deinit(arena_alloc.allocator());
    arena_alloc.deinit();
}

pub fn clear(queries: *Queries, gpa: mem.Allocator) void {
    var arena_alloc = queries.arena_state.promote(gpa);
    defer queries.arena_state = arena_alloc.state;

    queries.map.clearAndFree(arena_alloc.allocator());
    _ = arena_alloc.reset(.retain_capacity);
}

pub fn put(
    queries: *Queries,
    gpa: mem.Allocator,
    key: []const u8,
    value: []const u8,
) void {
    var arena_alloc = queries.arena_state.promote(gpa);
    defer queries.arena_state = arena_alloc.state;

    queries.map.put(
        arena_alloc.allocator(),
        key,
        value,
    ) catch @panic("OoM");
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

        // Update `arena_state` here to ensure we don't lose track of any
        // of the allocations below since `queries.put` also modifies the state
        defer queries.arena_state = arena_alloc.state;

        const decoded_key = try http.percentDecode(
            arena,
            key,
        );
        errdefer arena.free(decoded_key);

        const decoded_value = try http.percentDecode(
            arena,
            value,
        );
        errdefer arena.free(decoded_value);

        // Later values will clobber earlier ones.
        queries.put(gpa, decoded_key, decoded_value);
    }
}

const Config = struct {
    queries_count_max: u32,
};

const std = @import("std");
const mem = std.mem;
const debug = std.debug;
const ArenaAllocator = std.heap.ArenaAllocator;
const OoM = mem.Allocator.Error;

const zzz = @import("zzz");
const http = zzz.http;
