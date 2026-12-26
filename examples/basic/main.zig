const Tardy = tardy.Tardy(.auto);
pub const std_options: std.Options = .{
    .log_level = switch (@import("builtin").optimize) {
        .debug => .debug,
        .safe => .info,
        else => .err,
    },
};

fn hello_world(ctx: *const http.Context, _: void) !http.Respond {
    const headers: [1][2][]const u8 = .{
        .{ "Name", "Welcome" },
    };

    return ctx.response.apply(.{
        .status = .OK,
        .mime = .JSON,
        .body =
        \\{"msg": "Hello, world!"}
        ,
        .headers = &headers,
    });
}

fn echo_body(ctx: *const http.Context, _: void) !http.Respond {
    if (ctx.request.body) |body| {
        return ctx.response.apply(.{
            .status = .OK,
            .mime = .BIN,
            .body = body.subslice(.{}),
        });
    } else return ctx.response.apply(.{
        .status = .OK,
        .mime = .JSON,
        .body =
        \\{"msg": "no body"}
        ,
    });
}

pub fn main(init: std.process.Init) !void {
    const host: []const u8 = "0.0.0.0";
    const port: u16 = 9862;

    const transport: Secsock.Unsecured = .empty;
    const tcp = try transport.tcp(init.gpa, .{
        .host = host,
        .port = port,
    });
    defer tcp.deinit(init.gpa);

    var router: http.Router = try .init(init.gpa, &.{
        Route.init("/").get({}, hello_world).layer(),
        Route.init("/").post({}, echo_body).layer(),
    }, .{});
    defer router.deinit(init.gpa);

    const EntryParams = struct {
        router: *const http.Router,
        tls: *const Secsock,
    };
    const params: EntryParams = .{
        .router = &router,
        .tls = &tcp,
    };

    var t: Tardy = try .init(init.gpa, init.io, .{
        .threading = .auto,
    });
    defer t.deinit();

    try t.entry(
        params,
        struct {
            fn start(rt: *tardy.Runtime, p: EntryParams) !void {
                var server: http.Server = .init(.{
                    .stack_size = .@"64KiB",
                    .recv_buffer_size = .Bytes(640),
                    .keepalive_count_max = null,
                    .connection_count_max = 16,
                });

                try server.serve(rt, p.router, p.tls);
            }
        }.start,
    );
}

const log = std.log.scoped(.@"examples/basic");

const std = @import("std");

const zzz = @import("zzz");
const http = zzz.http;
const Secsock = zzz.Secsock;
const tardy = zzz.tardy;
const Route = http.Router.Route;
