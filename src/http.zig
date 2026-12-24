const std = @import("std");
const testing = std.testing;
const debug = std.debug;
const mem = std.mem;

pub const Context = @import("http/Context.zig");
pub const Cookie = @import("http/Cookie.zig");
pub const Date = @import("http/Date.zig");
pub const form = @import("http/form.zig");
pub const Headers = @import("http/header.zig").Headers;
pub const Method = @import("http/method.zig").Method;
pub const middleware = @import("http/middleware.zig");
pub const Mime = @import("http/Mime.zig");
pub const Queries = @import("http/Queries.zig");
pub const Request = @import("http/Request.zig");
pub const Response = @import("http/Response.zig");
pub const Router = @import("http/Router.zig");
pub const Server = @import("http/Server.zig");
pub const SSE = @import("http/SSE.zig");
pub const Status = @import("http/status.zig").Status;
const zzz = @import("root.zig");

const log = std.log.scoped(.http);

pub const Version = enum {
    @"HTTP/1.1",
};

pub const Respond = enum {
    // When we are returning a real HTTP request, we use this.
    responding,
    // If we responded and we want to give control back to the HTTP engine.
    responded,
    // If we want the connection to close.
    close,
};

pub const Compression = enum {
    gzip,
    compress,
    deflate,
    br,
    zstd,
};

pub const Error = error{
    HeadersTooMany,
    ContentTooLarge,
    MalformedRequest,
    InvalidMethod,
    InvalidURI,
    URITooLong,
    UnSupportedHTTPVersion,
};

pub fn recvAll(
    rt_: *zzz.tardy.Runtime,
    transport: *zzz.Secsock,
    zc_buf: *zzz.tardy.core.ZeroCopy(u8),
    config: *const zzz.Config,
) !struct { bytes_count: usize, headers_end: usize } {
    const end_marker = "\r\n\r\n";

    var total_recv: usize = 0;
    while (true) {
        const recv_slice = try zc_buf.get_write_area(
            rt_.gpa,
            config.recv_buffer_size.Usize(),
        );

        const count = transport.recv(
            rt_,
            recv_slice,
        ) catch |err|
            switch (err) {
                // 0 is always waiting for I/O
                // TODO: error.Closed has to be observable
                error.Closed => return error.Closed,
                else => |e| {
                    log.err(
                        "request=>header: recv failed on socket | {t}",
                        .{e},
                    );
                    return e;
                },
            };
        total_recv += count;
        zc_buf.mark_written(count);

        if (mem.find(
            u8,
            recv_slice[0..count],
            end_marker,
        )) |header_end_index| {
            if (total_recv > config.recv_buffer_size.Usize()) log.warn(
                "consider setting `config.recv_buffer_size` >= {Bi} to reduce memory pressure and make Server more efficient",
                .{total_recv},
            );

            const body_recv = count - (header_end_index + end_marker.len);
            const headers_end = total_recv - body_recv;
            return .{
                .bytes_count = total_recv,
                .headers_end = headers_end,
            };
        }
    }
    unreachable;
}

test {
    std.testing.refAllDecls(@This());
}
