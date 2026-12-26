pub const Response = @This();

// TODO: add HTTP Version
status: ?Status = null,
mime: ?Mime = null,
body: ?[]const u8 = null,
headers: struct {
    map: http.Headers,
    writer: Io.Writer,
},

// TODO: there shouldn't be a need for this, we should be able to use
// reponse everywhere or update it to the needed use cases
pub const Fields = struct {
    status: Status,
    mime: Mime,
    body: []const u8 = "",
    headers: []const [2][]const u8 = &.{},
};

pub fn init(gpa: mem.Allocator, config: Config) OoM!Response {
    const writer_buffer = try gpa.alloc(u8, config.header_size_max.Usize());

    var new: Response = .{
        .headers = .{
            .map = .empty,
            .writer = .fixed(writer_buffer),
        },
    };

    try new.headers.map.ensureTotalCapacity(
        gpa,
        config.header_fields_count_max,
    );

    return new;
}

/// `headers` uses `ctx.arena` so no need to manually free values
pub fn deinit(response: *Response, gpa: mem.Allocator) void {
    response.headers.map.deinit(gpa);
    gpa.free(response.headers.writer.buffer);
}

pub fn clear(response: *Response) void {
    response.status = null;
    response.mime = null;
    response.body = null;
    _ = response.headers.writer.consumeAll();
    response.headers.map.clearRetainingCapacity();
}

pub fn apply(response: *Response, into: Fields) http.Respond {
    response.status = into.status;
    response.mime = into.mime;
    response.body = into.body;
    for (into.headers) |pair|
        response.headers.map.putAssumeCapacity(pair[0], pair[1]);
    return .responding;
}

pub fn writeHeaders(response: *Response, content_length: ?usize) ![]const u8 {
    const status = response.status.?;
    var writer = &response.headers.writer;
    // Status Line
    try writer.print(
        "HTTP/1.1 {d} {t}\r\n",
        .{ status, status },
    );

    // Headers
    try writer.writeAll("Server: Zzz\r\n");

    if (response.status != .@"Switching Protocols") {
        try writer.writeAll("Connection: keep-alive\r\n");
    }

    var iter = response.headers.map.iterator();
    while (iter.next()) |entry| try writer.print(
        "{s}: {s}\r\n",
        .{ entry.key_ptr.*, entry.value_ptr.* },
    );

    // Content-Type
    if (response.mime) |mime| {
        const content_type = switch (mime.content_type) {
            .single => |single| single,
            .multiple => |content_types| content_types[0],
        };
        try writer.print("Content-Type: {s}\r\n", .{content_type});
    }

    // Content-Length
    if (content_length) |length|
        try writer.print("Content-Length: {d}\r\n", .{length});

    try writer.writeAll("\r\n");

    return writer.buffered();
}

const Config = struct {
    header_fields_count_max: u32,
    header_size_max: zzz.core.Size,
};

const std = @import("std");
const mem = std.mem;
const OoM = mem.Allocator.Error;
const Io = std.Io;

const zzz = @import("zzz");
const tardy = zzz.tardy;
const http = zzz.http;

const Date = @import("Date.zig");
const Mime = @import("Mime.zig");
const Status = @import("status.zig").Status;
