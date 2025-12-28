const std = @import("std");
const posix = std.posix;

const KVPair = struct {
    key: []u8,
    val: ?[]u8,
};

pub fn main() !void {
    const address = "0.0.0.0";
    const port = 8000;
    const parsedAddress = try std.net.Address.parseIp(
        address,
        port,
    );

    const serverFd = try posix.socket(
        posix.AF.INET,
        posix.SOCK.DGRAM,
        posix.IPPROTO.UDP,
    );
    defer posix.close(serverFd);

    // bind the socket
    try posix.bind(
        serverFd,
        &parsedAddress.any,
        parsedAddress.getOsSockLen(),
    );

    std.log.info("UDP Server listening on {s}:{d}", .{ address, port });

    // allocator
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    // database is a hash map
    var maps = std.StringHashMap([]u8).init(allocator);
    defer maps.deinit();

    {
        const entry = try maps.getOrPut("version");
        entry.value_ptr.* = try allocator.dupe(u8, "Key-Value store 1.0");
    }

    // buffer
    var readBuff: [1024]u8 = undefined;
    var writeBuff: [1024]u8 = undefined;

    // storage for client's address to reply
    var clientAddr: posix.sockaddr = undefined;
    var clientAddrLen: posix.socklen_t = @sizeOf(posix.sockaddr);

    while (true) {
        // clear the buffer first before using it always
        @memset(readBuff[0..], 0);

        const bRecv = try posix.recvfrom(
            serverFd,
            readBuff[0..],
            0,
            &clientAddr,
            &clientAddrLen,
        );

        const msg = readBuff[0..bRecv];

        std.log.info("Recieved message {d} bytes :> {s}", .{ bRecv, msg });

        const pair = getKeyAndVal(msg);
        // check if val exists
        if (pair.val) |v| {
            // do not allow version to be reset
            if (std.mem.eql(u8, pair.key, "version")) {
                continue;
            }

            // if it does it's insert mode
            // if it does we need to write to the db
            const possV = try maps.getOrPut(pair.key);
            if (!possV.found_existing) {
                possV.key_ptr.* = try allocator.dupe(u8, pair.key);
            }

            // we overwrite the value
            possV.value_ptr.* = try allocator.dupe(u8, v);
        } else {
            // its query mode
            // write to the client back on same address and port

            var wMsg: []u8 = undefined;

            const possV = maps.get(pair.key);
            if (possV) |v| {
                wMsg = try std.fmt.bufPrint(
                    writeBuff[0..],
                    "{s}={s}",
                    .{ pair.key, v },
                );
            } else {
                wMsg = try std.fmt.bufPrint(
                    writeBuff[0..],
                    "{s}=",
                    .{pair.key},
                );
            }

            const bWrite = try posix.sendto(
                serverFd,
                wMsg,
                0,
                &clientAddr,
                clientAddrLen,
            );

            std.log.info("Written {d} bytes <: {s}", .{ bWrite, wMsg[0 .. wMsg.len - 1] });
        }
    }
}

fn getKeyAndVal(line: []u8) KVPair {
    if (std.mem.indexOfScalar(u8, line, '=')) |i| {
        return .{
            .key = line[0..i],
            .val = if (i == line.len - 1) line[i..i] else line[i + 1 ..],
        };
    }
    return .{
        .key = line,
        .val = null,
    };
}
