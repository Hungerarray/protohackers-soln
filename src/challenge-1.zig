const std = @import("std");

const Connection = std.net.Server.Connection;
const BigInt = std.math.big.int.Managed;

const failMessage =
    \\{"method": "isPrime", "prime": false}
    \\
;
const passMessage =
    \\{"method": "isPrime", "prime": true}
    \\
;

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

    std.log.info("Connected to client", .{});

    var reader_buffer: [1024 * 1024]u8 = undefined;
    var writer_buffer: [1024]u8 = undefined;

    var client_reader = client.stream.reader(reader_buffer[0..]);
    var client_writer = client.stream.writer(writer_buffer[0..]);

    var cr = client_reader.interface();
    const cw = &client_writer.interface;
    defer cw.flush() catch std.log.err("failed to flush writer", .{});

    const Msg = struct {
        method: []const u8,
        number: std.json.Value,
    };

    while (try cr.takeDelimiter('\n')) |line| {
        defer cw.flush() catch {
            std.log.warn("failed to flush at the end of loop", .{});
        };

        std.log.info("received: {s}", .{line});

        const msg_parsed = std.json.parseFromSlice(Msg, alloc, line, .{
            .ignore_unknown_fields = true,
        }) catch {
            std.log.info("malformed json provided", .{});
            _ = try cw.write("malformed\n");
            return;
        };
        defer msg_parsed.deinit();

        const msg = msg_parsed.value;

        // make sure we have isPrime method
        if (!std.mem.eql(u8, msg.method, "isPrime")) {
            std.log.info("invalid message method", .{});
            _ = try cw.write("malformed\n");
            return;
        }

        switch (msg.number) {
            .integer => |num| {
                const result = check_for_int(num);
                _ = try cw.write(result);
            },
            .float => |numf| {
                const result = check_for_float(numf);
                _ = try cw.write(result);
            },
            .number_string => |s| {
                if (!std.json.isNumberFormattedLikeAnInteger(s)) {
                    const f = std.fmt.parseFloat(f128, s) catch unreachable;

                    const result = check_for_float(f);
                    _ = try cw.write(result);
                    continue;
                }

                var num = try std.math.big.int.Managed.init(alloc);
                defer num.deinit();

                try num.setString(10, s);

                const result = check_for_int_big(alloc, num) catch {
                    _ = try cw.write("malformed");
                    break;
                };
                _ = try cw.write(result);
            },
            else => {
                std.log.info("invalid number type", .{});
                _ = try cw.write("malformed");
                break;
            },
        }
    }
}

fn is_prime_big(alloc: std.mem.Allocator, num: BigInt) !bool {
    if (num.isEven()) return false;

    var lim = try BigInt.init(alloc);
    defer lim.deinit();

    try lim.copy(num.toConst());

    try lim.sqrt(&lim);

    var i = try BigInt.init(alloc);
    defer i.deinit();

    try i.set(3);

    var r = try BigInt.init(alloc);
    defer r.deinit();

    while (i.order(lim) != .gt) {
        try r.gcd(&num, &lim);
        try r.addScalar(&r, -1);

        if (!r.eqlZero()) return false;

        try i.addScalar(&i, 2);
    }

    return true;
}

fn is_prime(num: i128) bool {
    if (num < 2) return false;

    if (num == 2 or num == 3) return true;

    if (@rem(num, 2) == 0) return false;

    const limf = @sqrt(@as(f128, @floatFromInt(num)));
    const lim: i128 = @intFromFloat(@trunc(limf));

    var i: i128 = 3;
    while (i <= lim) : (i += 2) {
        if (@rem(num, i) == 0) return false;
    }

    return true;
}

fn check_for_float(num: f128) []const u8 {
    // make sure we have valid integer number
    if (num != @trunc(num)) {
        std.log.info("received float number {any}", .{num});
        return failMessage;
    }

    const numI: i128 = @intFromFloat(@trunc(num));
    return check_for_int(numI);
}

fn check_for_int(num: i128) []const u8 {
    if (is_prime(num)) {
        std.log.info("received: {d}, is prime", .{num});
        return passMessage;
    } else {
        std.log.info("received: {d}, isn't prime", .{num});
        return failMessage;
    }
}

fn check_for_int_big(alloc: std.mem.Allocator, num: BigInt) ![]const u8 {
    if (try is_prime_big(alloc, num)) {
        std.log.info("received: {d}, is prime", .{num});
        return passMessage;
    } else {
        std.log.info("received: {d}, isn't prime", .{num});
        return failMessage;
    }
}
