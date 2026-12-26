pub const Request = @This();

version: http.Version = .@"HTTP/1.1",
method: ?http.Method = null,
uri: ?[]const u8 = null,
headers: struct {
    map: http.Headers,
    buffer: zzz.tardy.core.ZeroCopy(u8),
},
cookies: Cookie.Map,
body: ?zzz.tardy.core.ZeroCopy(u8) = null,
// TODO: Implement FormData so I can extract body mime type
mime: ?Mime = null,

/// Construct a new Request.
pub fn init(gpa: mem.Allocator, config: Config) OoM!Request {
    var new: Request = .{
        .headers = .{
            .map = .empty,
            .buffer = try .init(
                gpa,
                config.header_size_max.Usize(),
            ),
        },
        .cookies = .empty,
    };
    // prevent `buffer` from reallocating or moving
    new.headers.buffer.list.lockPointers();

    try new.headers.map.ensureTotalCapacity(
        gpa,
        config.header_fields_count_max,
    );

    try new.cookies.cookies.ensureTotalCapacity(
        gpa,
        config.cookies_count_max,
    );
    return new;
}

pub fn deinit(request: *Request, gpa: mem.Allocator) void {
    request.cookies.deinit(gpa);

    // Request `headers.map`s key <-> value pair are managed in the `headers.buffer`
    // so there isn't a need to free them since the associated memory is released on
    // `buffer.deinit`
    request.headers.map.deinit(gpa);

    request.headers.buffer.list.unlockPointers();
    request.headers.buffer.deinit(gpa);

    if (request.body) |*body| {
        body.list.unlockPointers();
        body.deinit(gpa);
    }
}

pub fn clear(request: *Request, gpa: mem.Allocator) void {
    request.method = null;
    request.uri = null;
    request.body = null;
    request.cookies.clear(gpa);
    request.headers.map.clearRetainingCapacity();
    request.headers.buffer.clear_retaining_capacity();
    if (request.body) |*body| body.clear_retaining_capacity();
}

// TODO: use arena for the allocator (Cookies, allocator)
pub fn parse(
    request: *Request,
    gpa: mem.Allocator,
    slice: Slice,
    options: Options,
) (OoM || http.Error)!void {
    const headers = request.headers.buffer.subslice(
        .{ .start = slice.start, .end = slice.end },
    );
    var lines = mem.tokenizeAny(
        u8,
        headers,
        "\r\n",
    );

    const request_line = lines.next().?;

    var chunks = mem.tokenizeScalar(
        u8,
        request_line,
        ' ',
    );

    const method_string = chunks.next() orelse
        return error.MalformedRequest;

    const method: http.Method = try .parse(method_string);
    request.method = method;

    const uri = chunks.next() orelse
        return error.MalformedRequest;

    if (uri.len > options.request_uri_bytes_max.Usize())
        return error.URITooLong;

    if (uri[0] != '/' and mem.find(u8, uri[0..4], "http") == null)
        return error.InvalidURI;
    request.uri = uri;

    const version_string = chunks.next() orelse
        return error.MalformedRequest;

    const version = meta.stringToEnum(
        http.Version,
        version_string,
    ) orelse return error.UnSupportedHTTPVersion;
    request.version = version;

    // There shouldn't be anything else.
    if (chunks.next() != null) return error.MalformedRequest;

    var request_header_size: usize = request_line.len;
    var header_count: usize = 0;
    while (lines.next()) |header| : ({
        request_header_size += header.len;
        header_count += 1;
    }) {
        if (request_header_size > options.request_bytes_max.Usize())
            return error.ContentTooLarge;

        // https://datatracker.ietf.org/doc/html/rfc9112#name-field-line-parsing
        var header_iter = mem.tokenizeScalar(
            u8,
            header,
            ':',
        );
        const key = header_iter.next() orelse
            return error.MalformedRequest;

        if (key[key.len - 1] == ' ') return error.MalformedRequest;

        const value = mem.trimStart(
            u8,
            header_iter.rest(),
            " ",
        );

        if (value.len == 0) return error.MalformedRequest;

        if (header_count > options.header_fields_count_max) return error.HeadersTooMany;
        // FIXME(bernardassan): when a key is repeated with values
        // https://datatracker.ietf.org/doc/html/rfc9110#name-field-lines-and-combined-fi
        request.headers.map.putAssumeCapacity(key, value);
    }

    if (request.headers.map.get("Cookie")) |cookies| {
        // https://www.rfc-editor.org/info/rfc6265/#section-6.1
        // half the supported max bytes per cookie
        debug.assert(cookies.len <= options.cookie_size_max.Usize());
        try request.cookies.parse(gpa, cookies);
    }
}

pub fn recvHeaders(
    request: *Request,
    rt: *zzz.tardy.Runtime,
    transport: *zzz.Secsock,
    config: *const zzz.Config,
) !struct { bytes_count: usize, headers_end: usize } {
    const end_marker = "\r\n\r\n";

    // TODO: return `Header Too Large` error to the user when `config.header_size_max`
    // is too small to fit the Request header
    const recv_slice = request.headers.buffer.get_write_area_assume_space(
        config.header_size_max.Usize(),
    );

    var total_recv: usize = 0;
    while (true) {
        const bytes_count = transport.recv(
            rt,
            recv_slice,
        ) catch |err| switch (err) {
            error.Closed => return error.Closed,
            else => |e| {
                log.err(
                    "request=>header: recv failed on socket | {t}",
                    .{e},
                );
                return e;
            },
        };
        total_recv += bytes_count;
        request.headers.buffer.mark_written(bytes_count);

        debug.assert(total_recv <= config.header_size_max.Usize());

        if (mem.find(
            u8,
            recv_slice[total_recv - bytes_count ..][0..bytes_count],
            end_marker,
        )) |header_end_index| {
            const body_recv = bytes_count - (header_end_index + end_marker.len);
            const headers_end = total_recv - body_recv;
            return .{
                .bytes_count = total_recv,
                .headers_end = headers_end,
            };
        }
    }
    unreachable;
}

/// Should this specific Request expect to capture a body.
pub fn expectBody(request: *const Request) bool {
    return switch (request.method orelse return false) {
        .POST, .PUT, .PATCH => true,
        .GET, .HEAD, .DELETE, .CONNECT, .OPTIONS, .TRACE => false,
    };
}

test "Parse Request" {
    const request_header =
        \\GET / HTTP/1.1
        \\Host: localhost:9862
        \\Connection: keep-alive
        \\Accept: text/html
    ;

    const gpa = testing.allocator;
    var request: Request = try .init(gpa, .{
        .header_fields_count_max = 4,
        .cookies_count_max = 0,
        .header_size_max = .Bytes(request_header.len),
    });
    defer request.deinit(gpa);

    const headers_buffer = request.headers.buffer.get_write_area_assume_space(
        request_header.len,
    );
    @memcpy(headers_buffer, request_header);
    request.headers.buffer.mark_written(headers_buffer.len);

    try request.parse(gpa, .{ .end = request_header.len }, .{
        .request_bytes_max = .Bytes(64),
        .request_uri_bytes_max = .Bytes(1),
        .cookie_size_max = .Bytes(0),
        .header_fields_count_max = 3,
    });

    try testing.expectEqual(.GET, request.method);
    try testing.expectEqualStrings("/", request.uri.?);
    try testing.expectEqual(.@"HTTP/1.1", request.version);

    try testing.expectEqualStrings(
        "localhost:9862",
        request.headers.map.get("Host").?,
    );
    try testing.expectEqualStrings(
        "keep-alive",
        request.headers.map.get("Connection").?,
    );
    try testing.expectEqualStrings(
        "text/html",
        request.headers.map.get("Accept").?,
    );
}

test "Expect ContentTooLong Error" {
    const request_text_fmt =
        \\GET /{s} HTTP/1.1
        \\Host: localhost:9862
        \\Connection: keep-alive
        \\Accept: text/html
    ;

    const uri: [10]u8 = @splat('a');
    const request_header = fmt.comptimePrint(
        request_text_fmt,
        .{uri},
    );

    const gpa = testing.allocator;
    var request: Request = try .init(gpa, .{
        .header_fields_count_max = 4,
        .cookies_count_max = 0,
        .header_size_max = .Bytes(request_header.len),
    });
    defer request.deinit(gpa);

    const headers_buffer = request.headers.buffer.get_write_area_assume_space(
        request_header.len,
    );
    @memcpy(headers_buffer, request_header);
    request.headers.buffer.mark_written(headers_buffer.len);

    const err = request.parse(gpa, .{
        .end = request_header.len,
    }, .{
        .request_bytes_max = .Bytes(42),
        .request_uri_bytes_max = .Bytes(34), // + /
        .cookie_size_max = .Bytes(0),
        .header_fields_count_max = 3,
    });
    try testing.expectError(
        error.ContentTooLarge,
        err,
    );
}

test "Expect URITooLong Error" {
    const request_text_fmt =
        \\GET {s} HTTP/1.1
        \\Host: localhost:9862
        \\Connection: keep-alive
        \\Accept: text/html
    ;

    const uri: [11]u8 = @splat('a');
    const request_header = fmt.comptimePrint(
        request_text_fmt,
        .{uri[0..]},
    );

    const gpa = testing.allocator;
    var request: Request = try .init(gpa, .{
        .header_fields_count_max = 4,
        .cookies_count_max = 0,
        .header_size_max = .Bytes(request_header.len),
    });
    defer request.deinit(gpa);

    const headers_buffer = request.headers.buffer.get_write_area_assume_space(
        request_header.len,
    );
    @memcpy(headers_buffer, request_header);
    request.headers.buffer.mark_written(headers_buffer.len);

    const err = request.parse(gpa, .{
        .end = request_header.len,
    }, .{
        .request_bytes_max = .Bytes(64),
        .request_uri_bytes_max = .Bytes(9),
        .cookie_size_max = .Bytes(0),
        .header_fields_count_max = 3,
    });
    try testing.expectError(error.URITooLong, err);
}

test "Expect Malformed when URI missing /" {
    const request_text_fmt =
        \\GET {s} HTTP/1.1
        \\Host: localhost:9862
        \\Connection: keep-alive
        \\Accept: text/html
    ;
    const uri: [11]u8 = @splat('a');
    const request_header = fmt.comptimePrint(
        request_text_fmt,
        .{uri[0..]},
    );

    const gpa = testing.allocator;
    var request: Request = try .init(gpa, .{
        .header_fields_count_max = 4,
        .cookies_count_max = 0,
        .header_size_max = .Bytes(request_header.len),
    });
    defer request.deinit(gpa);

    const headers_buffer = request.headers.buffer.get_write_area_assume_space(
        request_header.len,
    );
    @memcpy(headers_buffer, request_header);
    request.headers.buffer.mark_written(headers_buffer.len);

    const err = request.parse(gpa, .{
        .end = request_header.len,
    }, .{
        .request_bytes_max = .Bytes(64),
        .request_uri_bytes_max = .Bytes(33),
        .cookie_size_max = .Bytes(0),
        .header_fields_count_max = 3,
    });
    try testing.expectError(error.InvalidURI, err);
}

test "Expect Incorrect HTTP Version" {
    const request_header =
        \\GET / HTTP/1.4
        \\Host: localhost:9862
        \\Connection: keep-alive
        \\Accept: text/html
    ;

    const gpa = testing.allocator;
    var request: Request = try .init(gpa, .{
        .header_fields_count_max = 4,
        .cookies_count_max = 0,
        .header_size_max = .Bytes(request_header.len),
    });
    defer request.deinit(gpa);

    const headers_buffer = request.headers.buffer.get_write_area_assume_space(
        request_header.len,
    );
    @memcpy(headers_buffer, request_header);
    request.headers.buffer.mark_written(headers_buffer.len);

    const err = request.parse(gpa, .{
        .end = request_header.len,
    }, .{
        .request_bytes_max = .Bytes(64),
        .request_uri_bytes_max = .Bytes(1),
        .cookie_size_max = .Bytes(0),
        .header_fields_count_max = 3,
    });
    try testing.expectError(
        error.UnSupportedHTTPVersion,
        err,
    );
}

test "Malformed Request" {
    const request_header =
        \\GET / HTTP/1.1
        \\Host: localhost:9862
        \\Connection:
        \\Accept: text/html
    ;

    const gpa = testing.allocator;
    var request: Request = try .init(gpa, .{
        .header_fields_count_max = 4,
        .cookies_count_max = 0,
        .header_size_max = .Bytes(request_header.len),
    });
    defer request.deinit(gpa);

    const headers_buffer = request.headers.buffer.get_write_area_assume_space(
        request_header.len,
    );
    @memcpy(headers_buffer, request_header);
    request.headers.buffer.mark_written(headers_buffer.len);

    const err = request.parse(gpa, .{
        .end = request_header.len,
    }, .{
        .request_bytes_max = .Bytes(64),
        .request_uri_bytes_max = .Bytes(1),
        .cookie_size_max = .Bytes(0),
        .header_fields_count_max = 3,
    });
    try testing.expectError(
        error.MalformedRequest,
        err,
    );
}

const Options = struct {
    request_bytes_max: core.Size,
    request_uri_bytes_max: core.Size,
    cookie_size_max: core.Size,
    header_fields_count_max: u32,
};

const Config = struct {
    header_fields_count_max: u32,
    cookies_count_max: u32,
    header_size_max: core.Size,
};

const Slice = struct {
    start: usize = 0,
    end: usize,
};

const log = std.log.scoped(.@"zzz/http/request");

const std = @import("std");
const mem = std.mem;
const fmt = std.fmt;
const debug = std.debug;
const meta = std.meta;
const testing = std.testing;
const OoM = mem.Allocator.Error;

const zzz = @import("zzz");
const core = zzz.core;
const http = zzz.http;

const Cookie = @import("Cookie.zig");
const Mime = @import("Mime.zig");
