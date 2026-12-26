// TODO: add examples to excercis these
/// Compression Middleware.
///
/// Provides a Compression Layer for all routes under this that
/// will properly compress the body and add the proper `Content-Encoding` header.
pub fn Compression(comptime compression: Kind) Middleware.Layer {
    const func: Middleware.TypedFn(void) = switch (compression) {
        .gzip => |gzip| struct {
            fn gzip_mw(next: *Middleware.Next, args: void) !http.Respond {
                _ = args;

                const respond = try next.run();
                const response = next.ctx.response;
                if (response.body) |body| if (body.len != 0 and
                    respond == .responding)
                {
                    var compressed: std.Io.Writer.Allocating = try .initCapacity(
                        next.ctx.arena,
                        // flate compress requires a buffer > 8
                        if (body.len < 9) body.len + 8 else body.len,
                    );
                    errdefer compressed.deinit();

                    var history_window: [flate.max_window_len]u8 = undefined;
                    var body_stream: flate.Compress = try .init(
                        &compressed.writer,
                        &history_window,
                        gzip.container,
                        gzip.level,
                    );
                    try body_stream.writer.writeAll(body);
                    try body_stream.writer.flush();

                    try response.headers.map.put(
                        next.ctx.arena,
                        "Content-Encoding",
                        "gzip",
                    );
                    response.body = try compressed.toOwnedSlice();
                    errdefer compressed.allocator.free(response.body);

                    return .responding;
                };

                return respond;
            }
        }.gzip_mw,
    };

    return Middleware.init({}, func).layer();
}

const Kind = union(enum) {
    gzip: struct {
        container: flate.Container = .gzip,
        level: flate.Compress.Options = .default,
    },
};

const std = @import("std");
const flate = std.compress.flate;

const zzz = @import("zzz");
const http = zzz.http;
const Router = http.Router;
const Middleware = Router.Middleware;
