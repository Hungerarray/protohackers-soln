const std = @import("std");
const posix = std.posix;
const linux = std.os.linux;

const EventData = union(enum) {
    server: posix.fd_t,
    client: struct {
        arenaAlloc: std.heap.ArenaAllocator,
        clientFd: posix.fd_t,
        upstreamFd: posix.fd_t,

        readBuff: []u8,
        offset: usize,

        currFd: posix.fd_t,
    },
};

const MaxEvents = 128;
const MaxBuffSize = 1024;

const BudgetChatAddress = "chat.protohackers.com";
const BudgetChatPort = 16963;
const TonyAddress = "7YWHMfk9JZe0LM0g1ZauHuiSxhI";

pub fn main() !void {
    const listenAddress = "0.0.0.0";
    const port = 8000;

    const serverAddress = try std.net.Address.parseIp(listenAddress, port);
    var server = try serverAddress.listen(.{ .reuse_address = true });
    defer server.deinit();

    std.log.info("Server listening at tcp://{s}:{d}", .{ listenAddress, port });

    const server_fd = server.stream.handle;

    const epollFd = try posix.epoll_create1(0);
    defer posix.close(epollFd);

    const sEvent: EventData = .{ .server = server_fd };

    var event: linux.epoll_event = .{
        .events = linux.EPOLL.IN,
        .data = .{
            .ptr = @intFromPtr(&sEvent),
        },
    };
    try posix.epoll_ctl(
        epollFd,
        linux.EPOLL.CTL_ADD,
        server_fd,
        &event,
    );

    var events: [MaxEvents]linux.epoll_event = undefined;

    var wBuff: [MaxBuffSize]u8 = undefined;

    while (true) {
        const nFds = posix.epoll_wait(epollFd, events[0..], -1);

        std.log.info("{d} clients ready", .{nFds});

        for (events[0..nFds]) |ev| {
            const eData: *EventData = @ptrFromInt(ev.data.ptr);

            switch (eData.*) {
                .server => |s| {
                    std.log.info("Accepting client", .{});

                    // -- accept
                    const cFd = try posix.accept(s, null, null, 0);

                    var arenaAlloc = std.heap.ArenaAllocator.init(std.heap.page_allocator);
                    const alloc = arenaAlloc.allocator();

                    // for each cFd we need a new connection to Server
                    const upstream = try std.net.tcpConnectToHost(alloc, BudgetChatAddress, BudgetChatPort);
                    const upstreamFd = upstream.handle;

                    const fds = [_]posix.fd_t{ cFd, upstreamFd };

                    for (fds) |fd| {
                        const buff = try alloc.alloc(u8, MaxBuffSize);

                        const cEventData = try alloc.create(EventData);
                        cEventData.* = .{
                            .client = .{
                                .arenaAlloc = arenaAlloc,
                                .clientFd = cFd,
                                .upstreamFd = upstreamFd,
                                .readBuff = buff,
                                .currFd = fd,
                                .offset = 0,
                            },
                        };

                        const evn = try alloc.create(linux.epoll_event);
                        evn.* = .{
                            .events = linux.EPOLL.IN,
                            .data = .{
                                .ptr = @intFromPtr(cEventData),
                            },
                        };

                        try posix.epoll_ctl(epollFd, linux.EPOLL.CTL_ADD, fd, evn);
                    }
                },
                .client => |*c| {
                    std.log.info("Streaming to client", .{});

                    const alloc = c.arenaAlloc.allocator();

                    const read_fd = c.currFd;
                    const write_fd = if (read_fd == c.upstreamFd) c.clientFd else c.upstreamFd;

                    // std.log.info("Reading from: {d}, writing to: {d}", .{ read_fd, write_fd });

                    var bRead = try posix.read(read_fd, c.readBuff[c.offset..]);
                    if (bRead == 0) {
                        std.log.info("Closing clients, [{d},{d}]", .{ read_fd, write_fd });

                        // since we have a single threaded program, we don't need to call ctl_del
                        // close will remove it automatically
                        defer c.arenaAlloc.deinit();
                        defer posix.close(write_fd);
                        defer posix.close(read_fd);
                        continue;
                    }
                    bRead += c.offset;
                    if (c.readBuff[bRead - 1] != '\n') {
                        c.offset = bRead;
                        continue;
                    }

                    const readMsg = c.readBuff[0..bRead];
                    const writeMsg = try getProxiedMsg(alloc, wBuff[0..], readMsg);

                    std.log.info("Writing: {s}", .{writeMsg});
                    const bWrite = try posix.write(write_fd, writeMsg);

                    std.log.info("streamed {d} bytes => {d} bytes", .{ bRead, bWrite });
                    c.offset = 0;
                },
            }
        }
    }
}

fn getProxiedMsg(alloc: std.mem.Allocator, buff: []u8, input: []u8) ![]u8 {
    var arenaAlloc = std.heap.ArenaAllocator.init(alloc);
    defer arenaAlloc.deinit();

    const allocator = arenaAlloc.allocator();

    var replacements = try std.ArrayList([]u8).initCapacity(allocator, 10);

    if (input.len < 27) {
        @memcpy(buff[0..input.len], input);
        return buff[0..input.len];
    }

    // this will handle replacement anytime it finds it
    for (input[0..], 0..) |c, i| {
        // ensure it starts from 7
        if (c != '7') {
            // std.log.debug("doesn't start with 7", .{});
            continue;
        }

        // make sure that 7 is the start word
        if (i != 0 and input[i - 1] != ' ') {
            std.log.debug("7 isn't the start", .{});
            continue;
        }

        // count the number of alphanumeric characters after 7
        var earlyEnd = false;
        var count: usize = 0;
        for (input[i + 1 ..]) |cr| {
            count += 1;

            if (!std.ascii.isAlphanumeric(cr)) {
                earlyEnd = true;
                break;
            }
        }

        // ensure the number of alphanumeric matches the address constraint
        if (count < 26 or count > 35) {
            std.log.debug("count isn't in range: {d}", .{count});
            continue;
        }

        // perform the end check
        if (i + count != input.len and (input[i + count] != ' ' and input[i + count] != '\n')) {
            std.log.debug("end doesn't match, got {x} from {s}", .{ input[i + count], input });
            continue;
        }

        const capAddress = input[i .. i + count];

        std.log.info("Captured: {s}", .{capAddress});

        if (std.mem.eql(u8, capAddress, TonyAddress)) {
            continue;
        }

        try replacements.append(allocator, capAddress);

        if (i != input.len) {
            // we still might have more replacements to make
            continue;
        }
    }

    var tmpBuffer: [1024]u8 = undefined;
    @memcpy(tmpBuffer[0..input.len], input);
    @memcpy(buff[0..input.len], input);

    var len = input.len;
    for (replacements.items) |r| {
        const rlen = std.mem.replacementSize(u8, tmpBuffer[0..len], r, TonyAddress);
        _ = std.mem.replace(u8, tmpBuffer[0..len], r, TonyAddress, buff[0..rlen]);

        @memcpy(tmpBuffer[0..rlen], buff[0..rlen]);
        len = rlen;
    }

    return buff[0..len];
}
