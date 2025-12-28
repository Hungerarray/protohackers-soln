const std = @import("std");

pub fn main() !void {
    var buff: [1024]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(buff[0..]);
    const alloc = fba.allocator();

    var address: []const u8 = undefined;
    var port: u16 = undefined;

    const args = try std.process.argsAlloc(alloc);
    if (args.len < 2) {
        address = "0.0.0.0";
        port = 8000;
    } else {
        address = args[1];
        port = try std.fmt.parseInt(u16, args[2], 10);
    }

    const addr = try std.net.Address.parseIp(address, port);
    var server = try addr.listen(.{
        .reuse_address = true,
    });

    std.log.info("Server listening on addr: {s} port: {d}", .{ address, port });

    while (true) {
        const client = try server.accept();
        const t = try std.Thread.spawn(.{}, run, .{client});
        t.detach();
    }
}

const Connection = std.net.Server.Connection;

fn run(client: Connection) !void {
    defer client.stream.close();

    std.log.info("connected to client", .{});

    var reader_buffer: [1024]u8 = undefined;
    var writer_buffer: [1024]u8 = undefined;

    var client_reader = client.stream.reader(reader_buffer[0..]);
    var client_writer = client.stream.writer(writer_buffer[0..]);

    var cr = client_reader.interface();
    const cw = &client_writer.interface;

    while (true) {
        const sl = cr.stream(cw, .unlimited) catch |e| switch (e) {
            error.EndOfStream => return,
            else => return e,
        };
        if (sl <= 0) {
            continue;
        }

        try cw.flush();
        std.log.info("streamed {d} bytes", .{sl});
    }
}
