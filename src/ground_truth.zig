const std = @import("std");
const posix = std.posix;
const linux = std.os.linux;

pub fn main() !void {
    // create the epollfd
    const epfd = try posix.epoll_create1(0);
    defer posix.close(epfd);

    const thread = try std.Thread.spawn(.{}, run, .{epfd});

    // create timerfd
    const tfd = try posix.timerfd_create(linux.TIMERFD_CLOCK.MONOTONIC, .{ .NONBLOCK = true });
    defer posix.close(tfd);

    // set timeout for timerfd, is triggered every second from 1 second
    const tspec: linux.itimerspec = .{
        .it_interval = .{
            .nsec = 0,
            .sec = 1,
        },
        .it_value = .{
            .nsec = 0,
            .sec = 1,
        },
    };
    try posix.timerfd_settime(tfd, .{ .ABSTIME = false }, &tspec, null);

    var tevent: linux.epoll_event = .{
        .events = linux.EPOLL.IN,
        .data = .{ .fd = tfd },
    };
    try posix.epoll_ctl(epfd, linux.EPOLL.CTL_ADD, tfd, &tevent);

    thread.join();

    // var events: [20]linux.epoll_event = undefined;
    // var buff: [8]u8 = undefined;
    // while (true) {
    //     const nev = posix.epoll_wait(epfd, events[0..], -1);
    //
    //     for (events[0..nev]) |e| {
    //         _ = try posix.read(e.data.fd, buff[0..]);
    //         std.log.info("Triggered read: {d}", .{std.mem.readInt(u64, buff[0..], .little)});
    //     }
    // }
}

fn run(epfd: posix.fd_t) !void {
    var events: [20]linux.epoll_event = undefined;
    var buff: [8]u8 = undefined;
    while (true) {
        const nev = posix.epoll_wait(epfd, events[0..], 500);

        for (events[0..nev]) |e| {
            _ = try posix.read(e.data.fd, buff[0..]);
            std.log.info("Triggered read: {d}", .{std.mem.readInt(u64, buff[0..], .little)});
        }
    }
}
