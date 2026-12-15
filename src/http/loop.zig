pub fn request(
    rt: *zzz.tardy.Runtime,
    secure: *Secsock,
    provision: *http.Server.Provision,
    config: zzz.Config,
    kind: *http.Server.Request,
) !http.Server.State {
    const arena = provision.arena.allocator();
    switch (kind.*) {
        .header => {
            const bytes_count, const headers_end = blk: {
                const res = try http.recvAll(
                    rt,
                    secure,
                    &provision.zc_recv_buffer,
                    &config,
                );
                break :blk .{ res.bytes_count, res.headers_end };
            };
            if (provision.zc_recv_buffer.len() > config.request_size_max.Usize()) {
                const respond = provision.response.apply(.{
                    .status = .@"Content Too Large",
                    .mime = .JSON,
                    .body = core.json(arena, .{
                        .err = "413 | Content Too Large",
                    }),
                });
                return .{ .respond = respond };
            }

            const full_len = provision.zc_recv_buffer.len();
            const begin = full_len - bytes_count;

            provision.request.parse(
                rt.gpa,
                provision.zc_recv_buffer.subslice(
                    .{ .start = begin, .end = begin + headers_end },
                ),
                .{
                    .request_bytes_max = config.request_size_max,
                    .request_uri_bytes_max = config.request_uri_size_max,
                    .cookie_size_max = config.cookie_size_max,
                    .header_fields_count_max = config.header_fields_count_max,
                },
            ) catch |err| switch (err) {
                error.InvalidMethod => unreachable,
                error.ContentTooLarge => {
                    const respond = provision.response.apply(.{
                        .status = .@"Content Too Large",
                        .mime = .JSON,
                        .body = core.json(arena, .{
                            .err = "413 | Request header size too large",
                        }),
                    });
                    return .{ .respond = respond };
                },
                error.HeadersTooMany => {
                    const respond = provision.response.apply(.{
                        .status = .@"Request Header Fields Too Large",
                        .mime = .JSON,
                        .body = core.json(arena, .{
                            .err = "431 | Too Many Headers in Request",
                        }),
                    });
                    return .{ .respond = respond };
                },
                error.InvalidURI, error.MalformedRequest => {
                    const respond = provision.response.apply(.{
                        .status = .@"Bad Request",
                        .mime = .JSON,
                        .body = core.json(arena, .{
                            .err = "400 | Malformed Request",
                        }),
                    });
                    return .{ .respond = respond };
                },
                error.URITooLong => {
                    const respond = provision.response.apply(.{
                        .status = .@"URI Too Long",
                        .mime = .JSON,
                        .body = core.json(arena, .{
                            .err = "414 | URI Too Long",
                        }),
                    });
                    return .{ .respond = respond };
                },
                error.UnSupportedHTTPVersion => {
                    const respond = provision.response.apply(.{
                        .status = .@"HTTP Version Not Supported",
                        .mime = .JSON,
                        .body = core.json(arena, .{
                            .err = "505 | HTTP Version Not Supported",
                        }),
                    });
                    return .{ .respond = respond };
                },
                error.OutOfMemory => return error.OutOfMemory,
            };

            const secure_info = secure.info();
            log.info("rt{d} - \"{t} {s}\" {s} ({s})", .{
                rt.id,
                provision.request.method.?,
                provision.request.uri.?,
                provision.request.headers.get("User-Agent") orelse "N/A",
                secure_info.address,
            });

            const content_length_str = provision.request.headers.get(
                "Content-Length",
            ) orelse return .{ .handler = {} };

            // https://datatracker.ietf.org/doc/html/rfc9112#name-message-body
            if (!provision.request.expectBody()) return .{
                .respond = provision.response.apply(.{
                    .status = .@"Bad Request",
                    .mime = .JSON,
                    .body = core.json(arena, .{
                        .err = "Body expected only on a GET|HEAD|DELETE|CONNECT|OPTIONS|TRACE request",
                    }),
                }),
            };

            const content_length = std.fmt.parseUnsigned(
                usize,
                content_length_str,
                10,
            ) catch unreachable;
            log.debug("content length={d}", .{content_length});

            if (content_length != 0) return .{ .request = .{
                .body = .{
                    .received_bytes = full_len - headers_end,
                    .content_length = content_length,
                },
            } } else return .{ .handler = {} }; // empty body
        },
        .body => |*body| {
            if (body.received_bytes == body.content_length) {
                provision.request.body = provision.zc_recv_buffer.subslice(
                    .{
                        .start = provision.zc_recv_buffer.len() - body.received_bytes,
                    },
                );

                return .{ .handler = {} };
            }

            const bytes_remaining = body.content_length - body.received_bytes;

            if (provision.zc_recv_buffer.len() + bytes_remaining >
                config.request_size_max.Usize())
            {
                log.warn(
                    "request=>body: Receiving a body of size {Bi} while increase in memory buffers beyound config.request_size_max:{Bi}",
                    .{ bytes_remaining, config.request_size_max.Usize() },
                );
                return .{ .respond = .close };
            }

            // We use `config.recv_buffer_size.Usize()` instead of `bytes_remaining`
            // so that we amortize potencial memory syscalls
            const recv_slice = try provision.zc_recv_buffer.get_write_area(
                rt.gpa,
                config.recv_buffer_size.Usize(),
            );

            const bytes_count = secure.recv(
                rt,
                recv_slice,
            ) catch |e| switch (e) {
                error.Closed => return .{ .respond = .close },
                else => |err| {
                    log.err(
                        "request=>body: recv failed on socket | {t}",
                        .{err},
                    );
                    return .{ .respond = .close };
                },
            };
            provision.zc_recv_buffer.mark_written(bytes_count);

            debug.assert(bytes_remaining == bytes_count);
            body.received_bytes += bytes_count;
            debug.assert(body.received_bytes == body.content_length);

            return .{ .handler = {} };
        },
    }
}

pub fn handler(
    rt: *zzz.tardy.Runtime,
    router: *const Router,
    secure: *Secsock,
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
        provision.response.headers.clearRetainingCapacity();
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
        .header_writer = &provision.header_writer,
        .request = &provision.request,
        .response = &provision.response,
        .storage = &provision.storage,
        .tls = secure,
        .websocket = null,
        .captures = routing.captures,
        .queries = routing.queries,
    };

    var next: Middleware.Next = .{
        .ctx = &ctx,
        .middlewares = handler_.middlewares,
        .handler = handler_,
    };

    const secure_info = secure.info();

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
            .body = body,
        });
    };

    return .{ .respond = respond };
}

pub fn response(
    rt: *zzz.tardy.Runtime,
    secure: *Secsock,
    provision: *http.Server.Provision,
    config: zzz.Config,
    respond: http.Respond,
    keepalive_count: *u16,
) !http.Server.State {
    switch (respond) {
        .responding => {
            try provision.response.writeHeaders(
                &provision.header_writer,
                if (provision.response.body) |body|
                    body.len
                else
                    null,
            );
            const headers = provision.header_writer.buffered();

            // TODO: lets use optional properly
            const body = provision.response.body orelse "";

            const recv_slice = try provision.zc_recv_buffer.get_write_area(
                rt.gpa,
                config.recv_buffer_size.Usize(),
            );
            const pseudo: zzz.core.Pseudoslice = .init(
                headers,
                body,
                recv_slice,
            );

            var sent: usize = 0;
            while (sent < pseudo.len) {
                const send_slice = pseudo.get(
                    sent,
                    sent + recv_slice.len,
                );

                const sent_length = secure.send_all(
                    rt,
                    send_slice,
                ) catch |err| {
                    log.err(
                        "respond: send failed on socket | {t}",
                        .{err},
                    );
                    return .{ .respond = .close };
                };
                defer sent += sent_length;

                if (sent_length != send_slice.len) return .{
                    .respond = .close,
                };
            }

            return .{ .respond = .responded };
        },
        .responded => {
            const connection = provision.request.headers.get(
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

const log = std.log.scoped(.@"server/handler");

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
