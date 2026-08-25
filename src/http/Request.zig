pub const Request = @This();

method: ?http.Method = null,
uri: ?[]const u8 = null,
version: ?http.Version = .@"HTTP/1.1",
headers: http.Headers,
cookies: Cookie.Map,
body: ?[]const u8 = null,

/// This is for constructing a Request.
pub const empty: Request = .{
    .headers = .empty,
    .cookies = .empty,
};

pub fn deinit(request: *Request, gpa: mem.Allocator) void {
    request.cookies.deinit(gpa);
    request.headers.deinit(gpa);
}

pub fn clear(request: *Request) void {
    request.method = null;
    request.uri = null;
    request.body = null;
    request.cookies.clear();
    request.headers.clearRetainingCapacity();
}

const ParseOptions = struct {
    max_request_bytes: core.Size,
    max_uri_bytes: core.Size,
};

pub fn parse_headers(
    request: *Request,
    header: []const u8,
    options: ParseOptions,
) (OoM || http.Error)!void {
    request.clear();

    var lines = mem.tokenizeAny(
        u8,
        header,
        "\r\n",
    );

    if (lines.peek() == null) return error.MalformedRequest;

    const request_line = lines.next().?;

    var chunks = mem.tokenizeScalar(
        u8,
        request_line,
        ' ',
    );

    const method_string = chunks.next() orelse
        return error.MalformedRequest;

    const method: http.Method = try .parse(method_string);

    const uri_string = chunks.next() orelse
        return error.MalformedRequest;

    if (uri_string.len >= options.max_uri_bytes.Usize())
        return error.URITooLong;

    if (uri_string[0] != '/') return error.MalformedRequest;

    const version_string = chunks.next() orelse
        return error.MalformedRequest;

    if (!mem.eql(u8, version_string, "HTTP/1.1"))
        return error.UnSupportedHTTPVersion;

    request.set(
        .{ .method = method, .uri = uri_string },
    );

    // There shouldn't be anything else.
    if (chunks.next() != null) return error.MalformedRequest;

    var total_size: usize = 0;
    while (lines.next()) |line| : ({
        total_size += line.len;
    }) {
        if (total_size > options.max_request_bytes.Usize())
            return error.ContentTooLarge;

        var header_iter = mem.tokenizeScalar(
            u8,
            line,
            ':',
        );
        const key = header_iter.next() orelse
            return error.MalformedRequest;

        const value = mem.trimStart(
            u8,
            header_iter.rest(),
            " ",
        );

        if (value.len == 0) return error.MalformedRequest;

        request.headers.putAssumeCapacity(key, value);
    }

    if (request.headers.get("Cookie")) |cookies| {
        // https://www.rfc-editor.org/info/rfc6265/#section-6.1
        // half the supported max bytes per cookie
        debug.assert(cookies.len <= 2048);
        try request.cookies.parse(cookies);
    }
}

pub const SetOptions = struct {
    method: ?http.Method = null,
    uri: ?[]const u8 = null,
    body: ?[]const u8 = null,
};

pub fn set(request: *Request, options: SetOptions) void {
    if (options.method) |method| {
        request.method = method;
    }

    if (options.uri) |uri| {
        request.uri = uri;
    }

    if (options.body) |body| {
        request.body = body;
    }
}

/// Should this specific Request expect to capture a body.
pub fn expect_body(request: *const Request) bool {
    return switch (request.method orelse return false) {
        .POST, .PUT, .PATCH => true,
        .GET, .HEAD, .DELETE, .CONNECT, .OPTIONS, .TRACE => false,
    };
}

test "Parse Request" {
    const gpa = testing.allocator;
    const request_text =
        \\GET / HTTP/1.1
        \\Host: localhost:9862
        \\Connection: keep-alive
        \\Accept: text/html
    ;

    var request: Request = .empty;
    defer request.deinit(gpa);

    try request.headers.parse(gpa, request_text[0..], .{
        .max_request_bytes = .KiB(1),
        .max_uri_bytes = .Bytes(256),
    });

    try testing.expectEqual(.GET, request.method);
    try testing.expectEqualStrings("/", request.uri.?);
    try testing.expectEqual(.@"HTTP/1.1", request.version);

    try testing.expectEqualStrings(
        "localhost:9862",
        request.headers.get("Host").?,
    );
    try testing.expectEqualStrings(
        "keep-alive",
        request.headers.get("Connection").?,
    );
    try testing.expectEqualStrings(
        "text/html",
        request.headers.get("Accept").?,
    );
}

test "Expect ContentTooLong Error" {
    const request_text_format =
        \\GET {s} HTTP/1.1
        \\Host: localhost:9862
        \\Connection: keep-alive
        \\Accept: text/html
    ;

    const large_content: [4096]u8 = @splat('a');
    const request_text = fmt.comptimePrint(
        request_text_format,
        .{large_content},
    );
    const gpa = testing.allocator;
    var request: Request = .empty;
    defer request.deinit(gpa);

    const err = request.headers.parse(
        gpa,
        request_text[0..],
        .{
            .max_request_bytes = .Bytes(128),
            .max_uri_bytes = .Bytes(64),
        },
    );
    try testing.expectError(
        error.ContentTooLarge,
        err,
    );
}

test "Expect URITooLong Error" {
    const request_text_format =
        \\GET {s} HTTP/1.1
        \\Host: localhost:9862
        \\Connection: keep-alive
        \\Accept: text/html
    ;

    const large_content: [4096]u8 = @splat('a');
    const request_text = fmt.comptimePrint(
        request_text_format,
        .{large_content[0..]},
    );
    const gpa = testing.allocator;
    var request: Request = .empty;
    defer request.deinit(gpa);

    const err = request.headers.parse(
        gpa,
        request_text[0..],
        .{
            .max_request_bytes = .@"1MiB",
            .max_uri_bytes = .@"2KiB",
        },
    );
    try testing.expectError(error.URITooLong, err);
}

test "Expect Malformed when URI missing /" {
    const request_text_format =
        \\GET {s} HTTP/1.1
        \\Host: localhost:9862
        \\Connection: keep-alive
        \\Accept: text/html
    ;
    const content: [256]u8 = @splat('a');
    const request_text = fmt.comptimePrint(
        request_text_format,
        .{content[0..]},
    );
    const gpa = testing.allocator;
    var request: Request = .empty;
    defer request.deinit(gpa);

    const err = request.headers.parse(
        gpa,
        request_text[0..],
        .{
            .max_request_bytes = .KiB(1),
            .max_uri_bytes = .Bytes(512),
        },
    );
    try testing.expectError(
        error.MalformedRequest,
        err,
    );
}

test "Expect Incorrect HTTP Version" {
    const request_text =
        \\GET / HTTP/1.4
        \\Host: localhost:9862
        \\Connection: keep-alive
        \\Accept: text/html
    ;

    const gpa = testing.allocator;
    var request: Request = .empty;
    defer request.deinit(gpa);

    const err = request.headers.parse(
        gpa,
        request_text[0..],
        .{
            .max_request_bytes = .KiB(1),
            .max_uri_bytes = .Bytes(512),
        },
    );
    try testing.expectError(
        error.UnSupportedHTTPVersion,
        err,
    );
}

test "Malformed Request" {
    const request_text =
        \\GET / HTTP/1.1
        \\Host: localhost:9862
        \\Connection:
        \\Accept: text/html
    ;

    const gpa = testing.allocator;
    var request: Request = .empty;
    defer request.deinit(gpa);

    const err = request.headers.parse(
        gpa,
        request_text[0..],
        .{
            .max_request_bytes = .KiB(1),
            .max_uri_bytes = .Bytes(512),
        },
    );
    try testing.expectError(
        error.MalformedRequest,
        err,
    );
}

const Options = struct {
    method: ?http.Method = null,
    uri: ?[]const u8 = null,
    body: ?[]const u8 = null,
};

const log = std.log.scoped(.@"zzz/http/request");

const std = @import("std");
const mem = std.mem;
const fmt = std.fmt;
const debug = std.debug;
const testing = std.testing;
const OoM = mem.Allocator.Error;

const zzz = @import("zzz");
const core = zzz.core;
const http = zzz.http;
const Cookie = @import("Cookie.zig");
