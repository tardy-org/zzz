pub fn handshake(
    rt: *zzz.tardy.Runtime,
    transport: *zzz.Secsock,
    provision: *Server.Provision,
    config: zzz.Config,
) !Server.State {
    if (try http.Server.loop.receiveHeadersAndPopulateHeadersMap(
        rt,
        transport,
        &provision.handshake.request,
        &provision.handshake.response,
        config,
        null,
    )) |state| return .{ .respond = state.respond };

    debug.assert(mem.findScalar(
        u8,
        provision.handshake.request.uri.?,
        '#',
    ) == null);

    debug.assert(provision.handshake.request.method.? == .GET);

    const upgrade = provision.handshake.request.headers.map.get("Upgrade").?;
    debug.assert(
        mem.eql(u8, upgrade, "websocket") or
            mem.eql(u8, upgrade, "WebSocket"),
    );

    debug.assert(mem.eql(
        u8,
        provision.handshake.request.headers.map.get("Connection").?,
        "Upgrade",
    ));
    debug.assert((std.fmt.parseInt(
        u32,
        provision.handshake.request.headers.map.get("Sec-WebSocket-Version").?,
        10,
    ) catch unreachable) == protocal_version);

    if (provision.handshake.request.headers.map.get(
        "Sec-WebSocket-Protocol",
    )) |protocals| {
        var itr = mem.tokenizeScalar(
            u8,
            protocals,
            ',',
        );
        while (itr.next()) |protocal| {
            debug.assert(protocal.len != 0);
            try provision.protocals.putNoClobber(
                rt.gpa,
                protocal,
                {},
            );
        }
    }

    if (provision.handshake.request.headers.map.get(
        "Sec-WebSocket-Extensions",
    )) |extensions| {
        var itr = mem.tokenizeScalar(
            u8,
            extensions,
            ';',
        );
        while (itr.next()) |extension| {
            debug.assert(extension.len != 0);
            try provision.extensions.putNoClobber(
                rt.gpa,
                extension,
                {},
            );
        }
    }

    const secure_info = transport.info();
    log.info("rt{d} - '{t} {s}' - {s} - ({s})", .{
        rt.id,
        provision.handshake.request.method.?,
        provision.handshake.request.uri.?,
        provision.handshake.request.headers.map.get("User-Agent") orelse "N/A",
        secure_info.address,
    });

    // Prepare Server Responses
    provision.handshake.response.status = .@"Switching Protocols";
    provision.handshake.response.headers.map.putAssumeCapacityNoClobber(
        "Upgrade",
        provision.handshake.request.headers.map.get("Upgrade").?,
    );
    provision.handshake.response.headers.map.putAssumeCapacityNoClobber(
        "Connection",
        provision.handshake.request.headers.map.get("Connection").?,
    );

    // TODO: protocal selection should be based on the servers support
    if (provision.protocals.count() != 0)
        provision.handshake.response.headers.map.putAssumeCapacityNoClobber(
            "Sec-WebSocket-Protocol",
            provision.protocals.keys()[0],
        );

    const handshake_accept_key = handshaker.acceptKey(
        rt.gpa,
        provision.handshake.request.headers.map.get("Sec-WebSocket-Key").?,
    );

    provision.handshake.response.headers.map.putAssumeCapacityNoClobber(
        "Sec-WebSocket-Accept",
        handshake_accept_key[0..],
    );

    const headers = try provision.handshake.response.writeHeaders(null);

    const sent_count = transport.sendAll(
        rt,
        headers,
    ) catch |err| {
        log.err("handshake: sendAll headers | {t}", .{err});
        return .{ .respond = .close };
    };
    if (sent_count != headers.len) {
        log.err(
            "client closed connection with {Bi}/{Bi} of WebSocket Handshake Response Headers sent",
            .{ sent_count * byte_unit, headers.len * byte_unit },
        );

        return .{ .respond = .close };
    }

    return .{ .handler = {} };
}

pub fn handler(
    rt: *zzz.tardy.Runtime,
    router: *const Router,
    transport: *zzz.Secsock,
    provision: *Server.Provision,
) !Server.State {
    const routing = try router.routingInfo(
        rt.gpa,
        provision.handshake.request.uri.?,
        provision.captures,
        &provision.queries,
    );

    const handler_: Route.Handler.WithData = routing.route.handler(
        provision.handshake.request.method.?,
    ) orelse {
        provision.handshake.response.clear();
        const methods = routing.route.allowed(provision.arena.allocator());

        const arena = provision.arena.allocator();
        const respond = provision.handshake.response.apply(.{
            .status = .@"Method Not Allowed",
            .mime = .JSON,
            .body = core.json(arena, .{
                .err = try arena.print(
                    "No handler registered for {t} method",
                    .{provision.handshake.request.method.?},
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
        .request = &provision.handshake.request,
        .response = &provision.handshake.response,
        .storage = &provision.storage,
        .websocket = .{
            .request = &provision.request,
            .response = &provision.response,
        },
        .tls = transport,
        .captures = routing.captures,
        .queries = routing.queries,
    };

    var next: Middleware.Next = .{
        .ctx = &ctx,
        .middlewares = handler_.middlewares,
        .handler = handler_,
    };

    // Note that the request handler sets the `ctx.response` when run
    const respond: http.Respond = next.run() catch |err| respond: {
        const secure_info = transport.info();
        log.err("rt{d} - \"{t} {s}\" {t} ({s})", .{
            rt.id,
            provision.handshake.request.method.?,
            provision.handshake.request.uri.?,
            err,
            secure_info.address,
        });

        // If in Debug Mode, we will return the error name. In other modes,
        // we won't to avoid leaking implemenation details.
        const body = if (comptime builtin.mode == .debug)
            @errorName(err)
        else
            "";

        break :respond provision.handshake.response.apply(.{
            .status = .@"Internal Server Error",
            .mime = .JSON,
            .body = core.json(ctx.arena, .{ .err = body }),
        });
    };

    return .{ .respond = respond };
}

pub fn response(
    rt: *zzz.tardy.Runtime,
    transport: *zzz.Secsock,
    provision: *Server.Provision,
    config: zzz.Config,
    respond: http.Respond,
) !Server.State {
    switch (respond) {
        .responding => {
            const frame = &provision.response;

            const protocol_buf =
                try provision.zc_recv_buffer.get_write_area(
                    rt.gpa,
                    if (frame.header.isControl())
                        Frame.Opcode.control_frame_payload_size_max
                    else
                        config.recv_buffer_size.Usize(),
                );

            const protocol_bytes: []const u8 = frame.toBytes(protocol_buf);
            provision.zc_recv_buffer.mark_written(protocol_bytes.len);

            const sent_count = transport.sendAll(
                rt,
                protocol_bytes,
            ) catch |err| {
                log.err(
                    "Frame {t}: sendAll protocol_bytes failed | {t}",
                    .{ frame.header.opcode, err },
                );
                return .{ .respond = .close };
            };

            if (sent_count != protocol_bytes.len) {
                log.err(
                    "Frame {t}: client closed connection with {Bi}/{Bi} of protocol bytes sent",
                    .{
                        frame.header.opcode,
                        sent_count * byte_unit,
                        protocol_bytes.len * byte_unit,
                    },
                );
                return .{ .respond = .close };
            }

            switch (frame.header.opcode) {
                .close => {
                    return .{ .respond = .close };
                },
                else => return .{ .communication = .receive },
            }
        },
        .responded => unreachable,
        .close => return .{ .respond = .close },
    }
}

const byte_unit = 8;
const log = std.log.scoped(.@"websocket/loop");
/// WebSocket protocal version
const protocal_version = 13;

const std = @import("std");
const mem = std.mem;
const debug = std.debug;
const builtin = @import("builtin");

const zzz = @import("zzz");
const core = zzz.core;
const http = zzz.http;
const Router = http.Router;
const Route = Router.Route;
const Middleware = Router.Middleware;

const Frame = @import("Frame.zig");
const handshaker = @import("handshake.zig");
const Server = @import("Server.zig");
