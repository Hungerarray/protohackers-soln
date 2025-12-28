const std = @import("std");

const linux = std.os.linux;
const posix = std.posix;

const MaxEntries = 256;
const BufferSize = 1024;
const MaxUsernameLength = 20;

const Client = struct {
    handle: posix.fd_t,
    buffer: *Buffer,
    username_back: [MaxUsernameLength]u8 = undefined,
    username_len: usize = 0,

    const Self = @This();

    pub fn setUsername(self: *Self, name: []const u8) void {
        @memset(self.username_back[0..], 0);
        @memcpy(self.username_back[0..name.len], name);
        self.username_len = name.len;
    }

    pub fn username(self: *const Self) []const u8 {
        return self.username_back[0..self.username_len];
    }
};

const Buffer = struct {
    backing: [BufferSize]u8 = undefined,
    len: usize = 0,

    const Self = @This();

    pub fn reset(self: *Self) void {
        @memset(self.backing[0..], 0);
        self.len = 0;
    }

    pub fn setBuff(self: *Self, b: []const u8) void {
        @memset(self.backing[0..], 0);
        @memcpy(self.backing[0..b.len], b);
        self.len = b.len;
    }

    pub fn buff(self: *const Self) []const u8 {
        return self.backing[0..self.len];
    }
};

const UserData = union(enum) {
    accept: struct {
        server_fd: posix.fd_t,
    },
    initial_write: struct {
        client_fd: posix.fd_t,
        buffer: *Buffer,
    },
    username_read: struct {
        client_fd: posix.fd_t,
        buffer: *Buffer,
    },
    read: struct {
        client_fd: posix.fd_t,
        client: *Client,
    },
    write: struct {
        client_fd: posix.fd_t,
        client: *Client,
        buffer: *Buffer,
    },
    close: struct {
        client_fd: posix.fd_t,
    },

    pub fn acceptInit(allocator: std.mem.Allocator, server_fd: posix.fd_t) !*UserData {
        const req = try allocator.create(UserData);
        req.* = .{ .accept = .{ .server_fd = server_fd } };

        return req;
    }

    pub fn initialWriteInit(allocator: std.mem.Allocator, client_fd: posix.fd_t, buffer: *Buffer) !*UserData {
        const req = try allocator.create(UserData);
        req.* = .{ .initial_write = .{ .buffer = buffer, .client_fd = client_fd } };

        return req;
    }

    pub fn usernameReadInit(allocator: std.mem.Allocator, client_fd: posix.fd_t, buffer: *Buffer) !*UserData {
        const req = try allocator.create(UserData);
        req.* = .{ .username_read = .{ .buffer = buffer, .client_fd = client_fd } };

        return req;
    }

    pub fn readInit(allocator: std.mem.Allocator, client_fd: posix.fd_t, client: *Client) !*UserData {
        const req = try allocator.create(UserData);
        req.* = .{ .read = .{ .client = client, .client_fd = client_fd } };

        return req;
    }

    pub fn writeInit(allocator: std.mem.Allocator, client_fd: posix.fd_t, client: *Client, buffer: *Buffer) !*UserData {
        const req = try allocator.create(UserData);
        req.* = .{ .write = .{ .buffer = buffer, .client = client, .client_fd = client_fd } };

        return req;
    }

    pub fn closeInit(allocator: std.mem.Allocator, client: posix.fd_t) !*UserData {
        const req = try allocator.create(UserData);
        req.* = .{ .close = .{ .client_fd = client } };

        return req;
    }

    pub fn deinit(self: *@This(), allocator: std.mem.Allocator) void {
        allocator.destroy(self);
    }
};

const BufferPool = std.heap.MemoryPoolExtra(Buffer, .{ .growable = true });
const Clients = std.ArrayList(*Client);

pub fn main() !void {
    // create allocator
    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    defer {
        const status = gpa.deinit();
        if (status == .leak) {
            std.log.err("memory leak detected", .{});
        }
    }
    const allocator = gpa.allocator();
    std.log.info("allocator initialized", .{});

    // create io uring ring
    var ring = try linux.IoUring.init(MaxEntries, 0);
    defer ring.deinit();
    std.log.info("Io Uring initialized", .{});

    // create verified clients
    var v_clients = try Clients.initCapacity(allocator, 10);
    defer v_clients.deinit(allocator);
    std.log.info("Verified clients list initialized", .{});

    // create buffer pool
    var bfPool = try BufferPool.initPreheated(allocator, 20);
    defer bfPool.deinit();
    std.log.info("Buffer pool initialized", .{});

    // setup server
    const address = "0.0.0.0";
    const port = 8000;

    const addr = try std.net.Address.parseIp(address, port);
    var server = try addr.listen(.{ .reuse_address = true });
    defer server.deinit();

    const server_fd = server.stream.handle;

    std.log.info("Server listening on {s}:{d}", .{ address, port });

    const user_data = try UserData.acceptInit(allocator, server_fd);
    _ = try ring.accept(@intFromPtr(user_data), server_fd, null, null, 0);

    while (true) {
        const sqe_sent = try ring.submit_and_wait(1);
        std.log.info("Submitted {d} events, waiting...", .{sqe_sent});

        var completion_events: [MaxEntries]linux.io_uring_cqe = undefined;
        const num_events = try ring.copy_cqes(&completion_events, 1);
        std.log.info("received {d} completed events.", .{num_events});

        for (completion_events[0..num_events]) |e| {
            const req: *UserData = @ptrFromInt(e.user_data);
            defer req.deinit(allocator);

            switch (req.*) {
                .accept => |a| {
                    // check if accept was success
                    if (e.err() != .SUCCESS) {
                        std.log.err("Something went wrong during accept!!! {any}", .{e.err()});
                        continue;
                    }

                    // we then queue a new accept request
                    const a_req = try UserData.acceptInit(allocator, a.server_fd);
                    errdefer a_req.deinit(allocator);

                    _ = try ring.accept(@intFromPtr(a_req), a.server_fd, null, null, 0);

                    // we send out initial welcome message to the user
                    const buffer = try bfPool.create();
                    buffer.reset();

                    errdefer bfPool.destroy(buffer);

                    const client_fd = e.res;
                    const msg = try std.fmt.bufPrint(buffer.backing[0..], "Welcome to budgetchat! What shall we call you?\n", .{});
                    buffer.len = msg.len;

                    const iw_req = try UserData.initialWriteInit(allocator, client_fd, buffer);
                    errdefer iw_req.deinit(allocator);

                    _ = try ring.write(@intFromPtr(iw_req), client_fd, msg, 0);
                },
                .initial_write => |iw| {
                    // check if initial write was successful
                    if (e.err() != .SUCCESS) {
                        std.log.err("Something went wrong during inital write!!! {any}", .{e.err()});

                        try closeFd(&ring, iw.client_fd, allocator);
                        continue;
                    }
                    // reset the buffer as we can reuse it
                    iw.buffer.reset();

                    // send out username read request
                    const ur_req = try UserData.usernameReadInit(allocator, iw.client_fd, iw.buffer);
                    errdefer ur_req.deinit(allocator);

                    _ = try ring.read(@intFromPtr(ur_req), iw.client_fd, .{ .buffer = iw.buffer.backing[0..] }, 0);
                },
                .username_read => |ur| {
                    // check if read was successfull
                    if (e.err() != .SUCCESS or e.res == 0) {
                        if (e.res == 0) {
                            std.log.info("Client disconnected, before username read", .{});
                        } else {
                            std.log.err("Something went wrong during username read!!! {any}", .{e.err()});
                        }

                        try closeFd(&ring, ur.client_fd, allocator);
                        continue;
                    }

                    // find bytes read
                    const bytes_read: usize = @intCast(e.res);
                    ur.buffer.len += bytes_read;
                    // check if the last character is '\n'
                    if (ur.buffer.backing[ur.buffer.len - 1] != '\n') {
                        // we didn't get the entire line, request for another seq of bytes again.
                        const ur_req = try UserData.usernameReadInit(allocator, ur.client_fd, ur.buffer);
                        errdefer ur_req.deinit(allocator);

                        _ = try ring.read(@intFromPtr(ur_req), ur.client_fd, .{ .buffer = ur.buffer.backing[ur.buffer.len..] }, 0);
                        continue;
                    }

                    // we read the entire line until new line, so need to truncate newline
                    ur.buffer.len -= 1;
                    const username = ur.buffer.buff();

                    // if not valid username we close
                    if (!isValidUsername(username)) {
                        std.log.info("invalid username specified: {s}", .{username});

                        try closeFd(&ring, ur.client_fd, allocator);
                        continue;
                    }

                    // we now create the client
                    const client = try allocator.create(Client);
                    errdefer allocator.destroy(client);

                    client.* = .{
                        .buffer = ur.buffer,
                        .handle = ur.client_fd,
                    };
                    // we first set the username, where the username gets copied into client
                    client.setUsername(ur.buffer.buff());
                    // then we reset the buffer for use by client for any other read operations
                    ur.buffer.reset();

                    // Send out write message to client about current users
                    // -> get users names
                    var temp_buffer: [BufferSize]u8 = undefined;
                    @memset(temp_buffer[0..], 0);

                    const usersNames = try getUsersListStr(&v_clients, temp_buffer[0..]);

                    const client_buffer = try bfPool.create();
                    errdefer bfPool.destroy(client_buffer);

                    client_buffer.reset();

                    const client_msg = try std.fmt.bufPrint(client_buffer.backing[0..], "* The room has: {s}\n", .{usersNames});
                    client_buffer.len = client_msg.len;

                    const w_req = try UserData.writeInit(allocator, client.handle, client, client_buffer);
                    errdefer w_req.deinit(allocator);

                    _ = try ring.write(@intFromPtr(w_req), client.handle, client_buffer.buff(), 0);

                    // -> send out broadcast message to rest
                    @memset(temp_buffer[0..], 0);

                    const b_msg = try std.fmt.bufPrint(temp_buffer[0..], "* {s} has joined the chat\n", .{client.username()});
                    try broadcastMessage(&ring, b_msg, client, &v_clients, &bfPool, allocator);

                    // -> finally add the client to the v_clients
                    try v_clients.append(allocator, client);

                    // now we start the read from client
                    const r_req = try UserData.readInit(allocator, ur.client_fd, client);
                    errdefer r_req.deinit(allocator);

                    _ = try ring.read(@intFromPtr(r_req), client.handle, .{ .buffer = client.buffer.backing[0..] }, 0);
                },
                .read => |r| {
                    // check if read was successfull
                    if (e.err() != .SUCCESS or e.res == 0) {
                        if (e.res == 0) {
                            std.log.info("Client disconnected", .{});
                        } else {
                            std.log.err("Something went wrong during read!!! {any}", .{e.err()});
                        }

                        const p_client = try closeClient(&ring, r.client_fd, &v_clients, &bfPool, allocator);
                        if (p_client) |c| {
                            bfPool.destroy(c.buffer);
                            allocator.destroy(c);
                        }
                        continue;
                    }

                    // find bytes read
                    const bytes_read: usize = @intCast(e.res);
                    r.client.buffer.len += bytes_read;
                    // check if the last character is '\n'
                    if (r.client.buffer.backing[r.client.buffer.len - 1] != '\n') {

                        // we didn't get the entire line, request for another seq of bytes again.
                        const ur_req = try UserData.readInit(allocator, r.client_fd, r.client);
                        errdefer ur_req.deinit(allocator);

                        _ = try ring.read(@intFromPtr(ur_req), r.client_fd, .{ .buffer = r.client.buffer.backing[r.client.buffer.len..] }, 0);
                        continue;
                    }

                    var temp_buffer: [BufferSize]u8 = undefined;
                    @memset(temp_buffer[0..], 0);

                    const msg = try std.fmt.bufPrint(temp_buffer[0..], "[{s}] {s}", .{ r.client.username(), r.client.buffer.buff() });
                    try broadcastMessage(&ring, msg, r.client, &v_clients, &bfPool, allocator);

                    // resend the read event
                    const r_req = try UserData.readInit(allocator, r.client_fd, r.client);
                    errdefer r_req.deinit(allocator);

                    // also make sure to reset the buffer
                    r.client.buffer.reset();

                    _ = try ring.read(@intFromPtr(r_req), r.client_fd, .{ .buffer = r.client.buffer.backing[0..] }, 0);
                },
                .write => |w| {
                    defer bfPool.destroy(w.buffer);

                    // check if write is successful
                    if (e.err() != .SUCCESS) {
                        std.log.err("Something went wrong during write!!! {any}", .{e.err()});

                        const p_client = try closeClient(&ring, w.client_fd, &v_clients, &bfPool, allocator);
                        if (p_client) |c| {
                            bfPool.destroy(c.buffer);
                            allocator.destroy(c);
                        }

                        continue;
                    }

                    const bytes_written: usize = @intCast(e.res);
                    if (bytes_written != w.buffer.len) {
                        std.log.err("we didn't write enough bytes back, bytes_written: {}, len: {}", .{ bytes_written, w.buffer.len });
                    }
                },
                .close => |c| {
                    if (e.err() != .SUCCESS) {
                        std.log.err("Something went wrong during close!!! {any} fd:{}", .{
                            e.err(),
                            c.client_fd,
                        });
                    }
                },
            }
        }
    }
}

fn isValidUsername(buffer: []const u8) bool {
    if (buffer.len > MaxUsernameLength or buffer.len < 1) {
        return false;
    }

    for (buffer) |c| {
        if (!std.ascii.isAlphanumeric(c)) {
            return false;
        }
    }
    return true;
}

fn closeFd(ring: *linux.IoUring, fd: posix.fd_t, allocator: std.mem.Allocator) !void {
    const c_req = try UserData.closeInit(allocator, fd);
    errdefer c_req.deinit(allocator);

    _ = try ring.close(@intFromPtr(c_req), fd);
}

fn closeClient(ring: *linux.IoUring, client_fd: posix.fd_t, clients: *Clients, bfPool: *BufferPool, allocator: std.mem.Allocator) !?*Client {
    var found = false;
    var idx: usize = undefined;
    for (clients.items, 0..) |c, i| {
        if (c.handle == client_fd) {
            idx = i;
            found = true;
            break;
        }
    }

    if (!found) {
        return null;
    }

    const c = clients.swapRemove(idx);

    var temp_buff: [1024]u8 = undefined;
    @memset(temp_buff[0..], 0);

    const msg = try std.fmt.bufPrint(temp_buff[0..], "* {s} has left the chat\n", .{c.username()});
    try broadcastMessage(ring, msg, c, clients, bfPool, allocator);

    _ = try closeFd(ring, c.handle, allocator);

    return c;
}

fn getUsersListStr(clients: *const Clients, buff: []u8) ![]u8 {
    var offset: usize = 0;
    for (clients.items) |c| {
        var m: []u8 = undefined;
        if (offset == 0) {
            m = try std.fmt.bufPrint(buff[offset..], "{s}", .{c.username()});
        } else {
            m = try std.fmt.bufPrint(buff[offset..], ", {s}", .{c.username()});
        }
        offset += m.len;
    }
    return buff[0..offset];
}

fn broadcastMessage(
    ring: *linux.IoUring,
    buffer: []const u8,
    ex_client: *Client,
    clients: *const Clients,
    bfPool: *BufferPool,
    allocator: std.mem.Allocator,
) !void {
    for (clients.items) |vc| {
        if (vc.handle == ex_client.handle) {
            continue;
        }

        const b = try bfPool.create();
        errdefer bfPool.destroy(b);

        b.setBuff(buffer);

        const w_req = try UserData.writeInit(allocator, vc.handle, vc, b);
        errdefer w_req.deinit(allocator);

        _ = try ring.write(@intFromPtr(w_req), vc.handle, b.buff(), 0);
    }
}
