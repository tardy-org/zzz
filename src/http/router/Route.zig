/// Structure of a server route definition.
pub const Route = @This();

/// Defined route path.
path: []const u8,
/// Route Handlers.
handlers: [http.Method.count]?Handler.WithData = @splat(null),

/// Initialize a route for the given path.
pub fn init(path: []const u8) Route {
    return .{ .path = path };
}

/// Returns a comma delinated list of allowed Methods for this route. This
/// is meant to be used as the value for the 'Allow' header in the Response.
pub fn allowed(route: Route, gpa: mem.Allocator) []const u8 {
    // This gets allocated within the context of the connection's arena.
    const allowed_size = comptime blk: {
        var size = 0;
        for (meta.tags(http.Method)) |method| {
            size += @tagName(method).len + 1;
        }
        break :blk size;
    };

    const buffer = gpa.alloc(u8, allowed_size) catch @panic("OoM");

    var current: []u8 = "";
    inline for (meta.tags(http.Method)) |method| {
        if (route.handlers[@backingInt(method)] != null) {
            current = mem.print(
                buffer,
                "{t},{s}",
                .{ method, current },
            ) catch unreachable;
        }
    }

    if (current.len == 0)
        return current
    else
        return current[0 .. current.len - 1];
}

/// Get a defined request handler for the provided method.
/// Return NULL if no handler is defined for this method.
pub fn handler(route: Route, method: http.Method) ?Handler.WithData {
    return route.handlers[@backingInt(method)];
}

pub fn layer(route: Route) Middleware.Layer {
    return .{ .route = route };
}

/// Set a handler function for the provided method.
inline fn create(
    route: Route,
    comptime method: http.Method,
    args: anytype,
    handler_fn: Handler.TypedFn(@TypeOf(args)),
) Route {
    const arg: core.Args = .init(args);
    var new_handlers = route.handlers;
    new_handlers[comptime @backingInt(method)] = .{
        .func = @ptrCast(
            handler_fn,
        ),
        .middlewares = &.{},
        .args = arg,
    };

    return .{
        .path = route.path,
        .handlers = new_handlers,
    };
}

/// Set a handler function for all methods.
pub fn all(
    route: Route,
    args: anytype,
    handler_fn: Handler.TypedFn(@TypeOf(args)),
) Route {
    const arg: core.Args = .init(args);
    var new_handlers = route.handlers;

    for (&new_handlers) |*new_handler| {
        new_handler.* = .{
            .func = @ptrCast(
                handler_fn,
            ),
            .middlewares = &.{},
            .args = arg,
        };
    }

    return .{
        .path = route.path,
        .handlers = new_handlers,
    };
}

pub fn get(
    route: Route,
    args: anytype,
    handler_fn: Handler.TypedFn(@TypeOf(args)),
) Route {
    return route.create(.GET, args, handler_fn);
}

pub fn head(
    route: Route,
    args: anytype,
    handler_fn: Handler.TypedFn(@TypeOf(args)),
) Route {
    return route.create(.HEAD, args, handler_fn);
}

pub fn post(
    route: Route,
    args: anytype,
    handler_fn: Handler.TypedFn(@TypeOf(args)),
) Route {
    return route.create(.POST, args, handler_fn);
}

pub fn put(
    route: Route,
    args: anytype,
    handler_fn: Handler.TypedFn(@TypeOf(args)),
) Route {
    return route.create(.PUT, args, handler_fn);
}

pub fn delete(
    route: Route,
    args: anytype,
    handler_fn: Handler.TypedFn(@TypeOf(args)),
) Route {
    return route.create(.DELETE, args, handler_fn);
}

pub fn connect(
    route: Route,
    args: anytype,
    handler_fn: Handler.TypedFn(@TypeOf(args)),
) Route {
    return route.create(.CONNECT, args, handler_fn);
}

pub fn options(
    route: Route,
    args: anytype,
    handler_fn: Handler.TypedFn(@TypeOf(args)),
) Route {
    return route.create(.OPTIONS, args, handler_fn);
}

pub fn trace(
    route: Route,
    args: anytype,
    handler_fn: Handler.TypedFn(@TypeOf(args)),
) Route {
    return route.create(.TRACE, args, handler_fn);
}

pub fn patch(
    route: Route,
    args: anytype,
    handler_fn: Handler.TypedFn(@TypeOf(args)),
) Route {
    return route.create(.PATCH, args, handler_fn);
}

/// Define a GET handler to serve an embedded file.
pub fn embedFile(
    route: *const Route,
    comptime opts: EmbeddedOptions,
    comptime bytes: []const u8,
) Route {
    return route.get({}, struct {
        fn handler_fn(ctx: *const http.Context, _: void) !http.Respond {
            const response = ctx.response;

            const cache_control: []const u8 = if (comptime builtin.mode == .debug)
                "no-cache"
            else
                comptime fmt.comptimePrint(
                    "max-age={d}",
                    .{std.time.s_per_day * 30},
                );

            try response.headers.map.put(
                ctx.arena,
                "Cache-Control",
                cache_control,
            );

            // If our static item is greater than 1KB,
            // it might be more beneficial to using caching.
            if (comptime bytes.len > 1024) {
                @setEvalBranchQuota(1_000_000);
                const etag = comptime fmt.comptimePrint(
                    "\"{d}\"",
                    .{std.hash.Wyhash.hash(0, bytes)},
                );
                try response.headers.map.put(
                    ctx.arena,
                    "ETag",
                    etag[0..],
                );

                if (ctx.request.headers.map.get("If-None-Match")) |match| {
                    if (mem.eql(u8, etag, match)) {
                        return response.apply(.{
                            .status = .@"Not Modified",
                            .mime = .HTML,
                        });
                    }
                }
            }

            if (opts.compression) |compression|
                try response.headers.map.put(
                    ctx.arena,
                    "Content-Encoding",
                    @tagName(compression),
                );

            return response.apply(.{
                .status = .OK,
                .mime = opts.mime orelse .BIN,
                .body = bytes,
            });
        }
    }.handler_fn);
}

pub const Handler = struct {
    pub const Fn = *const fn (
        *const http.Context,
        core.Args,
    ) anyerror!http.Respond;

    pub const WithData = struct {
        func: Handler.Fn,
        args: core.Args,
        middlewares: []const Middleware.WithData,
    };

    pub fn TypedFn(comptime T: type) type {
        return *const fn (*const http.Context, T) anyerror!http.Respond;
    }
};

const EmbeddedOptions = struct {
    /// If you are serving a compressed file, please
    /// set the correct encoding type.
    compression: ?http.Compression = null,
    mime: ?http.Mime = null,
};

const log = std.log.scoped(.@"zzz/http/route");

const std = @import("std");
const mem = std.mem;
const fmt = std.fmt;
const meta = std.meta;
const assert = std.debug.assert;
const builtin = @import("builtin");

const zzz = @import("zzz");
const http = zzz.http;
const core = zzz.core;

const Middleware = @import("Middleware.zig");
