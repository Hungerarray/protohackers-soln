const std = @import("std");
const posix = std.posix;

// ====================
// ====================

// Message types

pub const ClientMessageType = enum(u8) {
    IAmCamera = 0x80,
    IAmDispatcher = 0x81,
    Plate = 0x20,
    WantHeartbeat = 0x40,
};

pub const InitResult = struct {
    client: ?*ClientMessage,
    readSize: usize,
};

pub const Camera = struct {
    fd: posix.fd_t,
    road: u16,
    mile: u16,
    limit: u16,
};

pub const Dispatcher = struct {
    fd: posix.fd_t,
    roads: []const u16,
};

pub const Plate = struct {
    fd: posix.fd_t,
    plate: []const u8,
    timestamp: u32,
};

pub const WantHeartbeat = struct {
    fd: posix.fd_t,
    interval: u32,
};

pub const ClientMessage = union(ClientMessageType) {
    IAmCamera: Camera,
    IAmDispatcher: Dispatcher,
    Plate: Plate,
    WantHeartbeat: WantHeartbeat,

    const Reader = std.io.Reader;
    const Allocator = std.mem.Allocator;

    fn initIAmCamera(reader: *Reader, fd: posix.fd_t, msg: *ClientMessage) !*ClientMessage {
        const road = try reader.takeInt(u16, .big);
        const mile = try reader.takeInt(u16, .big);
        const limit = try reader.takeInt(u16, .big);

        msg.* = .{
            .IAmCamera = .{
                .fd = fd,
                .road = road,
                .mile = mile,
                .limit = limit,
            },
        };
        return msg;
    }

    fn initIAmDispatcher(reader: *Reader, allocator: Allocator, fd: posix.fd_t, msg: *ClientMessage) !*ClientMessage {
        const numRoads = try reader.takeByte();

        const roads = try allocator.alloc(u16, numRoads);
        errdefer allocator.free(roads);

        for (roads[0..]) |*r| {
            r.* = try reader.takeInt(u16, .big);
        }

        msg.* = .{
            .IAmDispatcher = .{
                .fd = fd,
                .roads = roads,
            },
        };
        return msg;
    }

    fn initPlate(reader: *Reader, allocator: Allocator, fd: posix.fd_t, msg: *ClientMessage) !*ClientMessage {
        const strSize: usize = try reader.takeByte();

        const plate = try reader.readAlloc(allocator, strSize);
        errdefer allocator.free(plate);

        const timeStamp = try reader.takeInt(u32, .big);

        msg.* = .{
            .Plate = .{
                .fd = fd,
                .plate = plate,
                .timestamp = timeStamp,
            },
        };
        return msg;
    }

    fn initWantHeartbeat(reader: *Reader, fd: posix.fd_t, msg: *ClientMessage) !*ClientMessage {
        const interval = try reader.takeInt(u32, .big);

        msg.* = .{
            .WantHeartbeat = .{
                .fd = fd,
                .interval = interval,
            },
        };
        return msg;
    }

    pub fn init(allocator: std.mem.Allocator, msg: *ClientMessage, buff: []const u8, fd: posix.fd_t) !InitResult {
        if (buff.len < 2) {
            return .{
                .client = null,
                .readSize = 0,
            };
        }

        var reader = std.io.Reader.fixed(buff);

        const tag = try reader.takeByte();
        const msgType = try std.meta.intToEnum(ClientMessageType, tag);

        const clientMsg = switch (msgType) {
            .IAmCamera => initIAmCamera(&reader, fd, msg),
            .IAmDispatcher => initIAmDispatcher(&reader, allocator, fd, msg),
            .Plate => initPlate(&reader, allocator, fd, msg),
            .WantHeartbeat => initWantHeartbeat(&reader, fd, msg),
        } catch |e| {
            if (e == std.io.Reader.Error.EndOfStream) {
                return .{ .client = null, .readSize = 0 };
            }
            return e;
        };

        return .{ .client = clientMsg, .readSize = reader.seek };
    }

    pub fn deinit(self: *ClientMessage, allocator: std.mem.Allocator) void {
        allocator.destroy(self);
    }
};

test "Ensure client message works as intended" {
    const alloc = std.testing.allocator;

    const testCases = [_]struct {
        bytes: []const u8,
        expected: ?ClientMessage,
    }{
        .{
            .bytes = &[_]u8{ 0x80, 0x00, 0x42, 0x00, 0x64, 0x00, 0x3c },
            .expected = .{
                .IAmCamera = .{
                    .limit = 60,
                    .road = 66,
                    .mile = 100,
                },
            },
        },
        .{
            .bytes = &[_]u8{ 0x80, 0x01, 0x70, 0x04, 0xd2, 0x00, 0x28 },
            .expected = .{
                .IAmCamera = .{
                    .road = 368,
                    .mile = 1234,
                    .limit = 40,
                },
            },
        },
        .{
            .bytes = &[_]u8{ 0x80, 0x00, 0x42 },
            .expected = null,
        },
        .{
            .bytes = &[_]u8{ 0x81, 0x01, 0x00, 0x42 },
            .expected = .{
                .IAmDispatcher = .{
                    .numroads = 1,
                    .roads = &[_]u16{66},
                },
            },
        },
        .{
            .bytes = &[_]u8{ 0x81, 0x03, 0x00, 0x42, 0x01, 0x70, 0x13, 0x88 },
            .expected = .{
                .IAmDispatcher = .{
                    .numroads = 3,
                    .roads = &[_]u16{ 66, 368, 5000 },
                },
            },
        },
        .{
            .bytes = &[_]u8{ 0x20, 0x04, 0x55, 0x4e, 0x31, 0x58, 0x00, 0x00, 0x03, 0xe8 },
            .expected = .{
                .Plate = .{
                    .plate = "UN1X",
                    .timestamp = 1000,
                },
            },
        },
        .{
            .bytes = &[_]u8{ 0x20, 0x07, 0x52, 0x45, 0x30, 0x35, 0x42, 0x4b, 0x47, 0x00, 0x01, 0xe2, 0x40 },
            .expected = .{
                .Plate = .{
                    .plate = "RE05BKG",
                    .timestamp = 123456,
                },
            },
        },
        .{
            .bytes = &[_]u8{ 0x40, 0x00, 0x00, 0x00, 0x0a },
            .expected = .{
                .WantHeartbeat = .{
                    .interval = 10,
                },
            },
        },
        .{
            .bytes = &[_]u8{ 0x40, 0x00, 0x00, 0x04, 0xdb },
            .expected = .{
                .WantHeartbeat = .{
                    .interval = 1243,
                },
            },
        },
    };

    const invalidType = error.InvalidType;
    const fd = 0;

    const m = try alloc.create(ClientMessage);
    defer m.deinit(alloc);

    for (testCases) |testcase| {
        const msg = try ClientMessage.init(alloc, m, testcase.bytes, fd);
        if (testcase.expected == null) {
            try std.testing.expect(msg.readSize == 0);
            try std.testing.expect(msg.client == null);
            continue;
        }
        defer msg.client.?.reset(alloc);

        try std.testing.expect(msg.readSize == testcase.bytes.len);

        const c = msg.client.?.*;
        const e = testcase.expected.?;

        switch (e) {
            .IAmCamera => |ev| switch (c) {
                .IAmCamera => |cv| {
                    try std.testing.expect(ev.road == cv.road);
                    try std.testing.expect(ev.limit == cv.limit);
                    try std.testing.expect(ev.mile == cv.mile);
                },
                else => return invalidType,
            },
            .IAmDispatcher => |ev| switch (c) {
                .IAmDispatcher => |cv| {
                    try std.testing.expect(ev.numroads == cv.numroads);
                    try std.testing.expectEqualSlices(u16, ev.roads, cv.roads);
                },
                else => return invalidType,
            },
            .Plate => |ev| switch (c) {
                .Plate => |cv| {
                    try std.testing.expectEqualStrings(ev.plate, cv.plate);
                    try std.testing.expect(ev.timestamp == cv.timestamp);
                },
                else => return invalidType,
            },
            .WantHeartbeat => |ev| switch (c) {
                .WantHeartbeat => |cv| {
                    try std.testing.expect(ev.interval == cv.interval);
                },
                else => return invalidType,
            },
        }
    }
}

// ====================

pub const ServerMessageType = enum(u8) {
    Error = 0x10,
    Ticket = 0x21,
    HeartBeat = 0x41,
};

pub const ServerMessage = union(ServerMessageType) {
    Error: struct {
        msg: []const u8,
    },
    Ticket: struct {
        plate: []const u8, // 256 + 1
        road: u16, // 2
        mile1: u16, // 2
        timestamp1: u32, // 4
        mile2: u16, // 2
        timestamp2: u32, // 4
        speed: u16, // 2
    },
    HeartBeat,

    pub fn toBytes(self: *const ServerMessage, buff: []u8) ![]const u8 {
        var writer = std.io.Writer.fixed(buff);

        switch (self.*) {
            .Error => |e| {
                try writer.writeByte(@intFromEnum(ServerMessageType.Error));
                try writer.writeByte(@truncate(e.msg.len));
                try writer.writeAll(e.msg);
            },
            .Ticket => |t| {
                try writer.writeByte(@intFromEnum(ServerMessageType.Ticket));

                try writer.writeByte(@truncate(t.plate.len));
                try writer.writeAll(t.plate);

                try writer.writeInt(u16, t.road, .big);
                try writer.writeInt(u16, t.mile1, .big);
                try writer.writeInt(u32, t.timestamp1, .big);
                try writer.writeInt(u16, t.mile2, .big);
                try writer.writeInt(u32, t.timestamp2, .big);
                try writer.writeInt(u16, t.speed, .big);
            },
            .HeartBeat => {
                try writer.writeByte(@intFromEnum(ServerMessageType.HeartBeat));
            },
        }

        return writer.buffered();
    }
};

test "Server Message is written properly" {
    var buff: [300]u8 = undefined;

    const testcases = [_]struct { name: []const u8, input: ServerMessage, expected: []const u8 }{
        .{
            .name = "Heartbeat test",
            .input = .{ .HeartBeat = {} },
            .expected = &[_]u8{0x41},
        },
        .{
            .name = "Error test",
            .input = .{
                .Error = .{ .msg = "bad" },
            },
            .expected = &[_]u8{ 0x10, 0x03, 0x62, 0x61, 0x64 },
        },
        .{
            .name = "Error test",
            .input = .{
                .Error = .{ .msg = "illegal msg" },
            },
            .expected = &[_]u8{ 0x10, 0x0b, 0x69, 0x6c, 0x6c, 0x65, 0x67, 0x61, 0x6c, 0x20, 0x6d, 0x73, 0x67 },
        },
        .{
            .name = "Ticket test 1",
            .input = .{
                .Ticket = .{
                    .plate = "UN1X",
                    .road = 66,
                    .mile1 = 100,
                    .timestamp1 = 123456,
                    .mile2 = 110,
                    .timestamp2 = 123816,
                    .speed = 10000,
                },
            },
            .expected = &[_]u8{ 0x21, 0x04, 0x55, 0x4e, 0x31, 0x58, 0x00, 0x42, 0x00, 0x64, 0x00, 0x01, 0xe2, 0x40, 0x00, 0x6e, 0x00, 0x01, 0xe3, 0xa8, 0x27, 0x10 },
        },
        .{
            .name = "Ticket test 2",
            .input = .{
                .Ticket = .{
                    .plate = "RE05BKG",
                    .road = 368,
                    .mile1 = 1234,
                    .timestamp1 = 1000000,
                    .mile2 = 1235,
                    .timestamp2 = 1000060,
                    .speed = 6000,
                },
            },
            .expected = &[_]u8{ 0x21, 0x07, 0x52, 0x45, 0x30, 0x35, 0x42, 0x4b, 0x47, 0x01, 0x70, 0x04, 0xd2, 0x00, 0x0f, 0x42, 0x40, 0x04, 0xd3, 0x00, 0x0f, 0x42, 0x7c, 0x17, 0x70 },
        },
    };

    for (testcases) |testcase| {
        const b = try testcase.input.toBytes(buff[0..]);

        std.debug.print("*> Testing: {s}\n", .{testcase.name});

        try std.testing.expectEqual(testcase.expected.len, b.len);
        try std.testing.expectEqualStrings(testcase.expected, b);
    }
}
