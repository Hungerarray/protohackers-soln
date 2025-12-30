const std = @import("std");
const posix = std.posix;
const linux = std.os.linux;

const Msg = @import("messages.zig");
const Timer = @import("timer.zig");
const PlateDb = @import("platedb.zig");

const App = @This();

// allocators for the application
arena: std.heap.ArenaAllocator,

// server
serverFd: posix.fd_t,

// data structures that should live along with the app
cameras: std.ArrayList(Msg.Camera),
dispatchers: std.ArrayList(Msg.Dispatcher),
timers: Timer,
plateDb: PlateDb,

const DefaultEntities = 150;

pub fn init(self: *App, allocator: std.mem.Allocator, address: []const u8, port: u16) !void {
    self.arena = std.heap.ArenaAllocator.init(allocator);
    errdefer self.arena.deinit();

    // we don't really want to close server anyway so this should be fine
    // the server structure that gets allocated here is destroyed,
    const server = try start_server(address, port);
    std.log.info("Server is running on tcp://{s}:{d}", .{ address, port });

    self.serverFd = server.stream.handle;
    self.cameras = try std.ArrayList(Msg.Camera).initCapacity(self.arena.allocator(), DefaultEntities);
    self.dispatchers = try std.ArrayList(Msg.Dispatcher).initCapacity(self.arena.allocator(), DefaultEntities);

    self.timers = undefined;
    self.plateDb = undefined;

    try self.timers.init(self.arena.allocator());
    try self.plateDb.init(self.arena.allocator());

    std.log.info("App initialized", .{});
}

// our program doesn't even expect this to run, but whatever
pub fn deinit(self: *App) void {
    std.log.info("App shutdown initiated", .{});

    // we only need to deactivate the timer,
    // and wait for completion
    self.timers.deactivate();
    self.timers.wait_for_completion();

    // since all the allocations for this object was made with
    // this arena, freeing the arena should free the entire memory
    // used by the App
    self.arena.deinit();
}

// ====================
// member functions
// ====================

const MaxEvents = 1024;
const MaxReadBuffer = 300;

const ClientEventData = struct {
    arena: std.heap.ArenaAllocator,
    fd: posix.fd_t,

    readBuffer: [MaxReadBuffer]u8 = undefined,
    offset: usize = 0,
};

const EventData = union(enum) {
    Server,
    Client: ClientEventData,
};

pub fn run(self: *App) !void {
    try self.timers.run_in_thread();

    try self.read_loop();
}

// ====================
// Private functions
// ====================

fn read_loop(self: *App) !void {
    std.log.info("running epoll loop for client message read", .{});

    const epFd = try posix.epoll_create1(0);

    var serverEvent = create_server_event();

    try posix.epoll_ctl(epFd, linux.EPOLL.CTL_ADD, self.serverFd, &serverEvent);

    var events: [MaxEvents]linux.epoll_event = undefined;

    const alloc = self.arena.allocator();

    const cmsg = try alloc.create(Msg.ClientMessage);
    defer cmsg.deinit(alloc);

    while (true) {
        const nEvnts = posix.epoll_wait(epFd, events[0..], -1);

        for (events[0..nEvnts]) |e| {
            const ed: *EventData = @ptrFromInt(e.data.ptr);

            switch (ed.*) {
                .Server => {
                    try self.read_server(epFd);
                },
                .Client => |*c| {
                    try self.read_client(c, cmsg);
                },
            }
        }
    }
}

fn read_server(self: *App, epollFd: i32) !void {
    // accept the client
    const clientFd = try posix.accept(self.serverFd, null, null, 0);

    const lEvent = try create_client_event(self.arena.allocator(), clientFd);

    try posix.epoll_ctl(epollFd, linux.EPOLL.CTL_ADD, clientFd, lEvent);

    std.log.info("new client connected: {any}", .{clientFd});
}

fn read_client(self: *App, c: *ClientEventData, cmsg: *Msg.ClientMessage) !void {
    const readBytes = posix.read(c.fd, c.readBuffer[c.offset..]) catch |e| {
        std.log.info("read error on client {d}, err: {s}", .{ c.fd, @errorName(e) });

        self.cleanup(c.fd);
        c.arena.deinit();
        return;
    };

    if (readBytes == 0) {
        // client got closed here,
        // clearing all the memory of the client
        defer c.arena.deinit();

        self.cleanup(c.fd);

        return;
    }

    // std.log.info("read {any} bytes from client {any}", .{ readBytes, c.fd });

    const clientAlloc = c.arena.allocator();

    var readOffset: usize = 0;
    const lim = c.offset + readBytes;
    while (true) {
        if (readOffset == lim) {
            // we were lucky and were able to
            // process all the bytes, so we can reuse the entire segment
            c.offset = 0;
            break;
        }

        const m = Msg.ClientMessage.init(clientAlloc, cmsg, c.readBuffer[readOffset..lim], c.fd) catch |e| {
            if (e == error.InvalidEnumTag) {
                writeError(c.fd, "invalid message tag");
                posix.close(c.fd);
            } else {
                std.log.err("Caught error: {s} while parsing user message", .{@errorName(e)});
            }
            break;
        };
        if (m.client == null) {
            const rem = lim - readOffset;

            @memmove(c.readBuffer[0..rem], c.readBuffer[readOffset..lim]);
            c.offset = rem;
            break;
        }
        const cm = m.client.?;

        const isError = try self.process(cm);
        if (!isError) {
            defer c.arena.deinit();

            self.cleanup(c.fd);
        }

        readOffset += m.readSize;
    }
}

fn cleanup(self: *App, fd: posix.fd_t) void {
    std.log.info("Cleaning up resources for client {any}", .{fd});

    for (self.cameras.items[0..], 0..) |c, i| {
        if (c.fd == fd) {
            std.log.info("Removing camera", .{});

            _ = self.cameras.swapRemove(i);
            break;
        }
    }

    for (self.dispatchers.items[0..], 0..) |d, i| {
        if (d.fd == fd) {
            std.log.info("Removing dispatcher", .{});

            _ = self.dispatchers.swapRemove(i);
            break;
        }
    }

    self.timers.removeHeartbeat(fd);

    posix.close(fd);
}

fn process(self: *App, msg: *const Msg.ClientMessage) !bool {
    switch (msg.*) {
        .IAmCamera => |cm| {
            std.log.info("Client {any} sent IAmCamera message", .{cm.fd});

            // validate that this client has not registered as a camera already
            for (self.cameras.items) |c| {
                if (c.fd == cm.fd) {
                    std.log.info("Client is already registered as a camera, closing connection", .{});

                    writeError(cm.fd, "Already registered as camera");
                    return false;
                }
            }

            // validate that this client has not registered as a dispatcher already
            for (self.dispatchers.items) |c| {
                if (c.fd == cm.fd) {
                    std.log.info("Client is already registered as a dispatcher, closing connection", .{});

                    writeError(cm.fd, "Already registered as dispatcher");
                    return false;
                }
            }

            try self.cameras.append(self.arena.allocator(), cm);

            self.plateDb.addRoad(cm.road, cm.limit) catch |e| switch (e) {
                PlateDb.Error.DifferentRoadLimit => {
                    std.log.info("road limit mismatch", .{});

                    writeError(cm.fd, "Road was previously set to have a different limit");
                    return false;
                },
                else => return e,
            };
        },
        .IAmDispatcher => |d| {
            std.log.info("Client {any} sent IAmDispatcher message", .{d.fd});

            // validate the client has not already registered as a camera
            for (self.cameras.items) |c| {
                if (c.fd == d.fd) {
                    std.log.info("Client already registered as camera, closing connection", .{});

                    writeError(d.fd, "Already registered as camera");
                    return false;
                }
            }

            // validate the client has not already registered as a dispatcher
            for (self.dispatchers.items) |c| {
                if (c.fd == d.fd) {
                    std.log.info("Client already registered as dispatcher, closing connection", .{});

                    writeError(d.fd, "Already registered as a dispatcher");
                    return false;
                }
            }

            try self.dispatchers.append(self.arena.allocator(), d);

            try self.dispatchTickets();
        },
        .Plate => |p| {
            std.log.info("Client {any} sent Plate information", .{p.fd});

            // we need to first find the camera  that made this measurement
            var possCam: ?Msg.Camera = null;

            for (self.cameras.items) |c| {
                if (c.fd == p.fd) {
                    possCam = c;
                    break;
                }
            }

            // the measurement was made by a client
            // that didn't announce itself as a camera
            if (possCam == null) {
                std.log.info("Client unregistred as camera sent plate info, closing connection", .{});

                writeError(p.fd, "Not registered as a camera");
                return false;
            }

            const cam = possCam.?;

            try self.plateDb.addPlateMeasurement(p.plate, cam.road, cam.mile, p.timestamp);

            try self.dispatchTickets();
        },
        .WantHeartbeat => |h| {
            std.log.info("Client {any} sent WantHeartbeat message", .{h.fd});

            if (self.timers.checkRegistered(h.fd)) {
                std.log.info("Client tried to re-register it's heartbeat", .{});

                writeError(h.fd, "Multiple registrations for heartbeat not allowed");
                return false;
            }

            try self.timers.addHeartbeat(h.fd, h.interval);
        },
    }
    return true;
}

fn dispatchTickets(self: *App) !void {
    const alloc = self.arena.allocator();

    const tickets = try self.plateDb.getTickets(alloc);
    defer alloc.free(tickets);

    for (tickets) |t| {
        const d = self.getDispatcherForRoad(t.road) orelse continue;

        const msg: Msg.ServerMessage = .{
            .Ticket = .{
                .road = t.road,
                .plate = t.plate,
                .mile1 = t.mile1,
                .timestamp1 = t.timestamp1,
                .mile2 = t.mile2,
                .timestamp2 = t.timestamp2,
                .speed = t.speed,
            },
        };

        std.log.info(
            "Dispatching ticket to {any}, for plate: {s} on {any}-{any}",
            .{ d.fd, t.plate, t.timestamp1, t.timestamp2 },
        );

        // TODO:
        // if dispatcher closes, then the message is considered lost
        writeTo(d.fd, msg);

        // mark as dispatched
        t.dispatched = true;
    }
}

fn getDispatcherForRoad(self: *App, road: u16) ?Msg.Dispatcher {
    for (self.dispatchers.items) |d| {
        if (std.mem.indexOfScalar(u16, d.roads, road)) |_| {
            return d;
        }
    }
    return null;
}

// ====================
// Private helper functions
// ====================

fn writeError(fd: posix.fd_t, errMsg: []const u8) void {
    const m: Msg.ServerMessage = .{ .Error = .{ .msg = errMsg } };
    writeTo(fd, m);
}

fn writeTo(fd: posix.fd_t, msg: Msg.ServerMessage) void {
    var buff: [300]u8 = undefined;

    const b = msg.toBytes(buff[0..]) catch unreachable;
    _ = posix.write(fd, b) catch |e| {
        std.log.err("writing to client {d} failed: {s}", .{ fd, @errorName(e) });
    };
}

fn create_server_event() linux.epoll_event {
    const serverED: EventData = .{ .Server = {} };
    return .{
        .events = linux.EPOLL.IN,
        .data = .{
            .ptr = @intFromPtr(&serverED),
        },
    };
}

fn create_client_event(allocator: std.mem.Allocator, clientFd: posix.fd_t) !*linux.epoll_event {
    var arena = std.heap.ArenaAllocator.init(allocator);
    const alloc = arena.allocator();

    const cEventData = try alloc.create(EventData);
    cEventData.* = .{
        .Client = .{
            .arena = arena,
            .fd = clientFd,
        },
    };

    const lEvent = try alloc.create(linux.epoll_event);
    lEvent.* = .{
        .events = linux.EPOLL.IN,
        .data = .{
            .ptr = @intFromPtr(cEventData),
        },
    };

    return lEvent;
}

fn start_server(address: []const u8, port: u16) !std.net.Server {
    const addr = try std.net.Address.parseIp(address, port);
    return try addr.listen(.{ .reuse_address = true });
}
