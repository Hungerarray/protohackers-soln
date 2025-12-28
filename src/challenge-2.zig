const std = @import("std");

const Connection = std.net.Server.Connection;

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

const Message = union(enum) {
    insert: struct {
        timestamp: i32,
        price: i32,
    },
    query: struct {
        mintime: i32,
        maxtime: i32,
    },

    pub fn init(bytes: []const u8) !@This() {
        const t = bytes[0];
        const first = std.mem.readInt(i32, bytes[1..5], .big);
        const second = std.mem.readInt(i32, bytes[5..9], .big);

        switch (t) {
            'I' => return .{
                .insert = .{
                    .timestamp = first,
                    .price = second,
                },
            },
            'Q' => return .{
                .query = .{
                    .mintime = first,
                    .maxtime = second,
                },
            },
            else => return error.InvalidMessageType,
        }
    }
};

const Store = std.AutoHashMap(i32, i32);

fn run(client: Connection) !void {
    defer {
        std.log.info("client connection closed", .{});
        client.stream.close();
    }

    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    const alloc = gpa.allocator();
    defer {
        const leaked = gpa.deinit();
        switch (leaked) {
            .ok => {},
            .leak => std.log.err("gpa memory leak detected", .{}),
        }
    }

    var reader_buffer: [1024]u8 = undefined;
    var writer_buffer: [1024]u8 = undefined;

    var client_reader = client.stream.reader(reader_buffer[0..]);
    var client_writer = client.stream.writer(writer_buffer[0..]);

    var cr: *std.io.Reader = client_reader.interface();
    const cw = &client_writer.interface;

    var buffer: [9]u8 = undefined;
    var store = Store.init(alloc);
    defer store.deinit();

    while (true) {
        defer cw.flush() catch std.log.err("failed to flush writer", .{});

        cr.readSliceAll(&buffer) catch |e| switch (e) {
            error.EndOfStream => return,
            else => return e,
        };

        const msg = try Message.init(&buffer);
        switch (msg) {
            .insert => |i| {
                std.log.info("received insert: ({d},{d})", .{ i.timestamp, i.price });
                try store.put(i.timestamp, i.price);
            },
            .query => |q| {
                std.log.info("received query: ({d}, {d})", .{ q.mintime, q.maxtime });

                const ans = compute_average(store, q.mintime, q.maxtime);
                std.log.info("computed average: {d}", .{ans});

                std.mem.writeInt(i32, buffer[0..4], ans, .big);
                _ = try cw.write(buffer[0..4]);
            },
        }
    }
}

fn compute_average(store: Store, mintime: i32, maxtime: i32) i32 {
    if (mintime > maxtime) return 0;

    var count: i64 = 0;
    var total: i64 = 0;

    var it = store.iterator();
    while (it.next()) |e| {
        if (e.key_ptr.* >= mintime and e.key_ptr.* <= maxtime) {
            count += 1;
            total += e.value_ptr.*;
        }
    }

    if (count == 0) return 0;

    return @intCast(@divTrunc(total, count));
}
