const std = @import("std");
const posix = std.posix;
const linux = std.os.linux;

const Timer = @This();

const TimerInfo = struct {
    clientFd: posix.fd_t,
    timerFd: posix.fd_t,
};

epFd: posix.fd_t,
arena: std.heap.ArenaAllocator,
timers: std.ArrayList(TimerInfo),
active: bool = true,
thread: ?std.Thread = null,
rwlock: std.Thread.RwLock,

const MaxTimerEvents = 150;

pub fn init(self: *Timer, alloc: std.mem.Allocator) !void {
    self.arena = std.heap.ArenaAllocator.init(alloc);
    errdefer self.arena.deinit();

    const allocator = self.arena.allocator();

    const epFd = try posix.epoll_create1(0);
    errdefer posix.close(epFd);

    self.active = true;
    self.epFd = epFd;
    self.timers = try std.ArrayList(TimerInfo).initCapacity(allocator, 150);
    self.rwlock = .{};

    std.log.info("Timers initialized", .{});
}

pub fn deinit(self: *Timer, alloc: std.mem.Allocator) void {
    std.log.info("Cleaning up Timers...", .{});

    self.active = false;
    self.wait_for_completion();

    self.arena.deinit();

    alloc.destroy(self);
}

pub fn addHeartbeat(self: *Timer, clientFd: posix.fd_t, interval: u32) !void {
    std.log.info("Request for heartbeat for {any}, with interval of: {d}", .{ clientFd, interval });

    self.rwlock.lock();
    defer self.rwlock.unlock();

    if (interval == 0) {
        // default case of no heartbeat but register as having heartbeat
        try self.timers.append(self.arena.allocator(), .{ .clientFd = clientFd, .timerFd = 0 });

        return;
    }

    const fd = try posix.timerfd_create(linux.TIMERFD_CLOCK.MONOTONIC, .{ .NONBLOCK = true });
    const ns = @as(u64, interval) * std.time.ns_per_s / 10;
    const itimerspec: linux.itimerspec = .{
        .it_value = .{
            .nsec = @intCast(ns % std.time.ns_per_s),
            .sec = @intCast(ns / std.time.ns_per_s),
        },
        .it_interval = .{
            .nsec = @intCast(ns % std.time.ns_per_s),
            .sec = @intCast(ns / std.time.ns_per_s),
        },
    };
    try posix.timerfd_settime(fd, .{ .ABSTIME = false }, &itimerspec, null);

    const alloc = self.arena.allocator();

    const tInfo = try alloc.create(TimerInfo);
    errdefer alloc.destroy(tInfo);

    tInfo.* = .{
        .clientFd = clientFd,
        .timerFd = fd,
    };

    var epollEvent: linux.epoll_event = .{
        .events = linux.EPOLL.IN,
        .data = .{ .ptr = @intFromPtr(tInfo) },
    };

    try posix.epoll_ctl(self.epFd, linux.EPOLL.CTL_ADD, fd, &epollEvent);

    try self.timers.append(self.arena.allocator(), tInfo.*);
    std.log.info("Heartbeat added for cfd: {any}, tfd: {any}, tspec: {any}", .{ clientFd, fd, itimerspec });
}

pub fn checkRegistered(self: *Timer, clientFd: posix.fd_t) bool {
    self.rwlock.lockShared();
    defer self.rwlock.unlockShared();

    for (self.timers.items) |t| {
        if (t.clientFd == clientFd) {
            return true;
        }
    }
    return false;
}

pub fn removeHeartbeat(self: *Timer, clientFd: posix.fd_t) void {
    self.rwlock.lock();
    defer self.rwlock.unlock();

    for (self.timers.items, 0..) |t, i| {
        if (t.clientFd == clientFd) {
            std.log.info("Removing heartbeat for {any}", .{clientFd});

            const tr = self.timers.swapRemove(i);
            if (tr.timerFd != 0) {
                posix.epoll_ctl(self.epFd, linux.EPOLL.CTL_DEL, tr.timerFd, null) catch |e| {
                    std.log.err("caught error on timer epoll delete, {s}", .{@errorName(e)});
                };
                posix.close(tr.timerFd);
            }

            return;
        }
    }
}

pub fn deactivate(self: *Timer) void {
    self.active = false;
}

pub fn run_in_thread(self: *Timer) !void {
    self.thread = try std.Thread.spawn(.{}, run, .{self});
}

pub fn wait_for_completion(self: *Timer) void {
    if (self.thread) |t| {
        std.log.info("Waiting for timer thread loop to complete...", .{});

        t.join();
    }
}

fn run(self: *Timer) void {
    std.log.info("running epoll loop for timer", .{});

    var events: [MaxTimerEvents]linux.epoll_event = undefined;
    var timerBuff: [8]u8 = undefined;

    while (self.active) {
        const nEvents = posix.epoll_wait(self.epFd, &events, 500);

        if (nEvents == 0) continue;

        for (events[0..nEvents]) |e| {
            const tInfo: *TimerInfo = @ptrFromInt(e.data.ptr);

            const t = posix.read(tInfo.timerFd, timerBuff[0..]) catch |err| blk: {
                std.log.err(
                    "caught error while reading, fd: {any}, error: {s}",
                    .{ tInfo.timerFd, @errorName(err) },
                );
                break :blk 0;
            };
            if (t == 0) continue;

            std.debug.assert(t == 8);

            const passedTime = std.mem.readInt(u64, timerBuff[0..], .little);

            if (passedTime != 1) {
                std.log.warn("server overloaded missed {d} heartbeat timings", .{passedTime});
            }

            std.log.info("Sending heartbeat for {any}", .{tInfo.clientFd});

            _ = posix.write(tInfo.clientFd, &[_]u8{0x41}) catch |err| {
                std.log.err("write error caught on timer, {s}", .{@errorName(err)});
            };
        }
    }
}
