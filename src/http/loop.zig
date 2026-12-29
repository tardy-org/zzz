pub fn request(
    rt: *zzz.tardy.Runtime,
    transport: *Secsock,
    provision: *http.Server.Provision,
    config: zzz.Config,
    kind: *http.Server.Request,
) !http.Server.State {
    switch (kind.*) {
        .header => {
            var headers_end: usize = 0;
            if (try receiveHeadersAndPopulateHeadersMap(
                rt,
                transport,
                &provision.request,
                &provision.response,
                config,
                &headers_end,
            )) |state| return state;

            const secure_info = transport.info();
            log.info("rt{d} - \"{t} {s}\" {s} ({s})", .{
                rt.id,
                provision.request.method.?,
                provision.request.uri.?,
                provision.request.headers.map.get("User-Agent") orelse "N/A",
                secure_info.address,
            });

            const content_length_str = provision.request.headers.map.get(
                "Content-Length",
            ) orelse return .{ .handler = {} };

            // https://datatracker.ietf.org/doc/html/rfc9112#name-message-body
            if (!provision.request.expectBody()) return .{
                .respond = provision.response.apply(.{
                    .status = .@"Bad Request",
                    .mime = .JSON,
                    .body =
                    \\{"err" : "Body expected only on a GET|HEAD|DELETE|CONNECT|OPTIONS|TRACE request"}
                    ,
                }),
            };

            const content_length = std.fmt.parseUnsigned(
                usize,
                content_length_str,
                10,
            ) catch unreachable;
            log.debug("content length={d}", .{content_length});

            const headers_buffer = &provision.request.headers.buffer;
            const full_len = headers_buffer.len();
            if (content_length != 0) return .{ .request = .{
                .body = .{
                    .received_bytes = full_len - headers_end,
                    .content_length = content_length,
                },
            } } else return .{ .handler = {} }; // empty body
        },
        .body => |*body| {
            if (body.received_bytes == body.content_length) {
                provision.request.body = try .init(
                    rt.gpa,
                    body.received_bytes,
                );
                provision.request.body.?.list.lockPointers();
                copyReceivedBodyFromHeaders(provision, body);

                return .{ .handler = {} };
            }

            const bytes_remaining = body.content_length - body.received_bytes;
            const headers_buffer = &provision.request.headers.buffer;

            if (headers_buffer.len() + bytes_remaining > config.request_size_max.Usize()) {
                log.warn(
                    \\request=>body: Receiving a body of size {Bi} will increase
                    \\in memory buffers beyound config.request_size_max:{Bi}
                    \\consider optimizing Request body size or increasing
                    \\config.request_size_max
                , .{
                    body.received_bytes + bytes_remaining,
                    config.request_size_max.Usize(),
                });
                return .{ .respond = .close };
            }

            provision.request.body = try .init(
                rt.gpa,
                body.received_bytes + bytes_remaining,
            );
            provision.request.body.?.list.lockPointers();
            copyReceivedBodyFromHeaders(provision, body);

            const request_body = &provision.request.body.?;
            const body_buffer = request_body.get_write_area_assume_space(
                bytes_remaining,
            );

            const body_count = transport.recvAll(
                rt,
                body_buffer,
            ) catch |err| {
                log.err(
                    "request=>body: recvAll body_buffer failed | {t}",
                    .{err},
                );
                return .{ .respond = .close };
            };
            request_body.mark_written(body_count);
            if (bytes_remaining != body_count) {
                log.err(
                    "client closed connection with {Bi}/{Bi} of Request Body received",
                    .{ body_count * byte_unit, body_buffer.len * byte_unit },
                );
                return .{ .respond = .close };
            }

            debug.assert(bytes_remaining == body_count);
            body.received_bytes += body_count;
            debug.assert(body.received_bytes == body.content_length);

            return .{ .handler = {} };
        },
    }
}

pub fn receiveHeadersAndPopulateHeadersMap(
    rt: *zzz.tardy.Runtime,
    transport: *Secsock,
    request_: *http.Request,
    response_: *http.Response,
    config: zzz.Config,
    headers_end_: ?*usize,
) !?http.Server.State {
    const bytes_count, const headers_end = blk: {
        const result = request_.recvHeaders(
            rt,
            transport,
            &config,
        ) catch |err| switch (err) {
            error.Closed => return .{ .respond = .close },
            else => |e| return e,
        };
        break :blk .{ result.bytes_count, result.headers_end };
    };
    if (headers_end_) |end| end.* = headers_end;

    const headers_buffer = &request_.headers.buffer;
    if (headers_buffer.len() > config.request_size_max.Usize())
        return .{ .respond = response_.apply(.{
            .status = .@"Content Too Large",
            .mime = .JSON,
            .body =
            \\{"err" : "413 | Request Too Large"}
            ,
        }) };

    const full_len = headers_buffer.len();
    const begin = full_len - bytes_count;

    request_.parse(
        rt.gpa,
        .{ .start = begin, .end = begin + headers_end },
        .{
            .request_bytes_max = config.request_size_max,
            .request_uri_bytes_max = config.request_uri_size_max,
            .cookie_size_max = config.cookie_size_max,
            .header_fields_count_max = config.header_fields_count_max,
        },
    ) catch |err| switch (err) {
        error.InvalidMethod => unreachable,
        error.ContentTooLarge => {
            const respond = response_.apply(.{
                .status = .@"Content Too Large",
                .mime = .JSON,
                .body =
                \\{"err" : "413 | Request header size too large"}
                ,
            });
            return .{ .respond = respond };
        },
        error.HeadersTooMany => {
            const respond = response_.apply(.{
                .status = .@"Request Header Fields Too Large",
                .mime = .JSON,
                .body =
                \\{"err" : "431 | Too Many Headers in Request"}
                ,
            });
            return .{ .respond = respond };
        },
        error.InvalidURI, error.MalformedRequest => {
            const respond = response_.apply(.{
                .status = .@"Bad Request",
                .mime = .JSON,
                .body =
                \\{"err" : "400 | Malformed Request"}
                ,
            });
            return .{ .respond = respond };
        },
        error.URITooLong => {
            const respond = response_.apply(.{
                .status = .@"URI Too Long",
                .mime = .JSON,
                .body =
                \\{"err" : "414 | URI Too Long"}
                ,
            });
            return .{ .respond = respond };
        },
        error.UnSupportedHTTPVersion => {
            const respond = response_.apply(.{
                .status = .@"HTTP Version Not Supported",
                .mime = .JSON,
                .body =
                \\{"err" : "505 | HTTP Version Not Supported"}
                ,
            });
            return .{ .respond = respond };
        },
        error.OutOfMemory => return error.OutOfMemory,
    };
    return null;
}

fn copyReceivedBodyFromHeaders(
    provision: *http.Server.Provision,
    body: *http.Server.Request.Body,
) void {
    const request_body = &provision.request.body.?;
    const headers_buffer = &provision.request.headers.buffer;

    // set `len` before calling `slice` so that `slice` length assertions pass
    request_body.mark_written(body.received_bytes);
    @memcpy(
        request_body.slice(.{ .end = body.received_bytes }),
        headers_buffer.slice(.{
            .start = headers_buffer.len() - body.received_bytes,
        }),
    );
    headers_buffer.mark_consumed(body.received_bytes);
}

pub fn handler(
    rt: *zzz.tardy.Runtime,
    router: *const Router,
    transport: *Secsock,
    provision: *http.Server.Provision,
) !http.Server.State {
    const routing = try router.routingInfo(
        rt.gpa,
        provision.request.uri.?,
        provision.captures,
        &provision.queries,
    );

    const handler_: Route.Handler.WithData = routing.route.handler(
        provision.request.method.?,
    ) orelse {
        provision.response.clear();
        const methods = routing.route.allowed(provision.arena.allocator());

        const arena = provision.arena.allocator();
        const respond = provision.response.apply(.{
            .status = .@"Method Not Allowed",
            .mime = .JSON,
            .body = core.json(arena, .{
                .err = try arena.print(
                    "No handler registered for {t} method",
                    .{provision.request.method.?},
                ),
            }),
            .headers = &.{
                .{ "Allow", methods },
            },
        });
        return .{ .respond = respond };
    };

    const ctx: http.Context = .{
        .runtime = rt,
        .arena = provision.arena.allocator(),
        .request = &provision.request,
        .response = &provision.response,
        .storage = &provision.storage,
        .tls = transport,
        .websocket = null,
        .captures = routing.captures,
        .queries = routing.queries,
    };

    var next: Middleware.Next = .{
        .ctx = &ctx,
        .middlewares = handler_.middlewares,
        .handler = handler_,
    };

    const secure_info = transport.info();
    // Note that the request handler sets the `ctx.response` when run
    const respond: http.Respond = next.run() catch |err| respond: {
        log.err("rt{d} - \"{t} {s}\" {t} ({s})", .{
            rt.id,
            provision.request.method.?,
            provision.request.uri.?,
            err,
            secure_info.address,
        });

        // If in Debug Mode, we will return the error name. In other modes,
        // we won't to avoid leaking implemenation details.
        const body = if (comptime builtin.mode == .debug)
            @errorName(err)
        else
            "";

        break :respond provision.response.apply(.{
            .status = .@"Internal Server Error",
            .mime = .JSON,
            .body = core.json(ctx.arena, .{ .err = body }),
        });
    };

    return .{ .respond = respond };
}

pub fn response(
    rt: *zzz.tardy.Runtime,
    transport: *Secsock,
    provision: *http.Server.Provision,
    config: zzz.Config,
    respond: http.Respond,
    keepalive_count: *u16,
) !http.Server.State {
    switch (respond) {
        .responding => {
            const headers = try provision.response.writeHeaders(
                if (provision.response.body) |body|
                    body.len
                else
                    null,
            );

            const header_count = transport.sendAll(
                rt,
                headers,
            ) catch |err| {
                log.err(
                    "responding: sendAll headers failed | {t}",
                    .{err},
                );
                return .{ .respond = .close };
            };
            if (header_count != headers.len) {
                log.err(
                    "client closed connection with {Bi}/{Bi} of Response Headers sent",
                    .{ header_count * byte_unit, headers.len * byte_unit },
                );
                return .{ .respond = .close };
            }

            if (provision.response.body) |body| {
                const body_count = transport.sendAll(
                    rt,
                    body,
                ) catch |err| {
                    log.err(
                        "responding: sendAll body failed | {t}",
                        .{err},
                    );
                    return .{ .respond = .close };
                };
                if (body_count != body.len) {
                    log.err(
                        "client closed connection with {Bi}/{Bi} of Response Body sent",
                        .{ body_count * byte_unit, body.len * byte_unit },
                    );
                    return .{ .respond = .close };
                }
            }

            return .{ .respond = .responded };
        },
        .responded => {
            const connection = provision.request.headers.map.get(
                "Connection",
            ) orelse "keep-alive";
            if (mem.eql(u8, connection, "close")) return .{
                .respond = .close,
            };

            if (config.keepalive_count_max) |max| {
                if (keepalive_count.* > max) {
                    log.debug(
                        "closing connection, exceeded keepalive max",
                        .{},
                    );
                    return .{ .respond = .close };
                }

                keepalive_count.* += 1;
            }

            return .{ .next_request = {} };
        },
        .close => return .{ .respond = .close },
    }
}

const byte_unit = 8;
const log = std.log.scoped(.@"http/loop");

const std = @import("std");
const mem = std.mem;
const debug = std.debug;
const builtin = @import("builtin");

const zzz = @import("zzz");
const http = zzz.http;
const core = zzz.core;
const Router = http.Router;
const Route = Router.Route;
const Middleware = Router.Middleware;
const Secsock = zzz.Secsock;
