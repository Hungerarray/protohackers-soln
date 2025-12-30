const std = @import("std");

const Msg = @import("messages.zig");

const PlateDb = @This();

// ====================
// struct members
// ====================

//
// arena allocator used by the Database for the
// entire of the lifetime
//
arena: std.heap.ArenaAllocator,

//
// datastructures to facilitate our storage
//
plateMeasurements: std.StringHashMap(std.ArrayList(Measurement)),
roadsWithLimit: std.AutoHashMap(u16, u16),

tickets: std.ArrayList(Ticket),

// ==========================
// initialization functions
// ==========================

pub fn init(self: *PlateDb, allocator: std.mem.Allocator) !void {
    self.arena = std.heap.ArenaAllocator.init(allocator);

    const alloc = self.arena.allocator();

    self.plateMeasurements = std.StringHashMap(std.ArrayList(Measurement)).init(alloc);
    self.roadsWithLimit = std.AutoHashMap(u16, u16).init(alloc);
    self.tickets = try std.ArrayList(Ticket).initCapacity(alloc, DefaultTicketCount);

    std.log.info("Plate database initialized", .{});
}

pub fn deinit(self: *PlateDb) void {
    std.log.info("Cleaning up Plate database...", .{});

    self.arena.deinit();
}

// add this plate
//  - A plate can be seen on a road,
//  - at a particular point.
//
// When cameras join, they report a road,
//  - a road has a speed limit,
//  - and is identified by an integer
//  => I need a way to add roads
//
//
// When a plate measurement is made it needs to be stored,
// particularly on store
//  - we need to find if there are measurements just before and after this point
//  - we then compute the speed from the previous and the after point,
//  - if the speed exceeds the limit then we need to dispatch a ticket
//
//  We need a way to get out voilations from the database.
//  - this returns the tickets that have yet to be dispatched
//  - we need a way to acknowledge that the tickets have been dispatched

// ========================================
// Types to be used in the application
// ========================================

const Measurement = struct {
    // Ideally this should be inside key, however
    // it's currently too much work to add it into
    // std.HashMap with context so we will be storing
    // duplicate information,
    road: u16,
    mile: u16,
    timestamp: u32,
};

const Ticket = struct {
    // required segments
    plate: []const u8,
    road: u16,
    mile1: u16,
    timestamp1: u32,
    mile2: u16,
    timestamp2: u32,
    speed: u16,

    // custom segments
    dispatched: bool = false,
};

const DefaultTicketCount = 100;

pub const Error = error{DifferentRoadLimit};

// =========================
// public member functions
// =========================

/// Used to add any road entries along with their limits
pub fn addRoad(self: *PlateDb, road: u16, limit: u16) !void {
    const entry = try self.roadsWithLimit.getOrPut(road);

    // the road was already added
    if (entry.found_existing) {
        // we just validate that the road
        // has same limit
        // it is error to have multiple limits
        // on the same road
        // we assume such cases doesn't happen
        if (entry.value_ptr.* != limit) {
            std.log.err(
                "new limit for the road doesn't match existing limit, new: {d}, existing: {d}",
                .{ limit, entry.value_ptr.* },
            );

            return Error.DifferentRoadLimit;
        }

        return;
    }

    std.log.info("Adding road to database, road: {d}, limit: {d}", .{ road, limit });

    // new entry for road need to set the limit for the road
    entry.value_ptr.* = limit;
}

/// Used to add any new plate measurement that was captured.
/// Internally it also generates ticket if given measurement
/// creates a voilation.
pub fn addPlateMeasurement(self: *PlateDb, plate: []const u8, road: u16, mile: u16, timestamp: u32) !void {
    const entry = try self.plateMeasurements.getOrPut(plate);

    const alloc = self.arena.allocator();

    // no measurements are there yet
    if (!entry.found_existing) {

        // we own the key as well, so we make sure to dupe
        // it with our allocator
        entry.key_ptr.* = try alloc.dupe(u8, plate);

        // ensure that the array exists
        entry.value_ptr.* = try std.ArrayList(Measurement).initCapacity(alloc, 15);
    }

    std.log.info(
        "Adding new measurement for car, plate: {s}, road: {d}, mile: {d}, timestamp: {d}",
        .{ plate, road, mile, timestamp },
    );

    const measurements = entry.value_ptr;
    try measurements.append(alloc, .{
        .mile = mile,
        .road = road,
        .timestamp = timestamp,
    });

    try self.checkVoilations(measurements, entry.key_ptr.*, timestamp, road);
}

/// Get a pointer to internal Ticket handler, and user are expected to
/// mark the Ticket as dispatched when done.
/// The buffer is allocated using the passed in allocator, and should
/// be freed by the caller.
/// TODO: Think of a better way to mark dispatched,
/// if the internal array was modified in any way then this is an error.
pub fn getTickets(self: *PlateDb, allocator: std.mem.Allocator) ![]*Ticket {
    var count: usize = 0;
    for (self.tickets.items) |r| {
        if (!r.dispatched) {
            count += 1;
        }
    }

    var buff = try allocator.alloc(*Ticket, count);

    count = 0;
    for (self.tickets.items) |*r| {
        if (!r.dispatched) {
            buff[count] = r;
            count += 1;
        }
    }

    return buff;
}

// =========================
// private member functions
// =========================

fn getRoadLimit(self: *PlateDb, road: u16) ?u16 {
    return self.roadsWithLimit.get(road);
}

/// Given the measurements it computes the voilations based on provided
/// timestamp on the given road. It does this by finding the nearest measurement
/// values corresponding to previous and next timestamp from existing array
fn checkVoilations(self: *PlateDb, measurements: *const std.ArrayList(Measurement), plate: []const u8, timestamp: u32, road: u16) !void {
    // checking voilations for a given timestamp works by finding,
    // 3 possible values measurements,
    // - the value
    // - immediately before
    // - immediately after

    var currentMeasurement: Measurement = undefined;
    var prevMeasurement: ?Measurement = null;
    var nextMeasurement: ?Measurement = null;

    for (measurements.items) |m| {
        if (m.road != road) {
            continue;
        }

        if (m.timestamp == timestamp) {
            currentMeasurement = m;
        } else if (m.timestamp < timestamp) {
            if (prevMeasurement) |p| {
                if (p.timestamp > m.timestamp) {
                    continue;
                }
            }

            prevMeasurement = m;
        } else if (m.timestamp > timestamp) {
            if (nextMeasurement) |n| {
                if (n.timestamp < m.timestamp) {
                    continue;
                }
            }

            nextMeasurement = m;
        }
    }

    // compare with prevMeasurement
    if (prevMeasurement) |p| {
        try self.genTicketOnVoilation(plate, p, currentMeasurement);
    }

    // compare with nextMesasurement
    if (nextMeasurement) |n| {
        try self.genTicketOnVoilation(plate, currentMeasurement, n);
    }
}

/// Create a ticket if speed voilation is detected between the 2 measurement
/// the ticket is only generated if the plate hasn't already been ticketed
/// on the day,
/// TODO: we could add algorithm to maximize the ticket revenue but for now
/// we only dispatch ticket on the basis of first come first served
fn genTicketOnVoilation(self: *PlateDb, plate: []const u8, small: Measurement, big: Measurement) !void {
    const v = try computeSpeed(
        small.mile,
        big.mile,
        small.timestamp,
        big.timestamp,
    );

    const limit = self.getRoadLimit(small.road) orelse return error.RoadLimitNotFound;
    if (v >= (limit * 100 + 50)) {
        const alloc = self.arena.allocator();

        const t: Ticket = .{
            .plate = plate,
            .road = small.road,
            .mile1 = small.mile,
            .timestamp1 = small.timestamp,
            .mile2 = big.mile,
            .timestamp2 = big.timestamp,
            .speed = v,

            .dispatched = false,
        };

        if (self.isTicketAvailable(t)) {
            std.log.info("New Voilation detected, adding to database", .{});

            try self.tickets.append(alloc, t);
        } else {
            std.log.info("Skipped on ticket already applied date", .{});
        }
    }
}

/// Checks to see if we have already added a ticket
/// for the same day
fn isTicketAvailable(self: *const PlateDb, t: Ticket) bool {
    const newStartDay = computeDay(t.timestamp1);
    const newEndDay = computeDay(t.timestamp2);

    for (self.tickets.items) |tt| {
        // since this is holds all tickets, we need to ensure
        // we are working with a car on the same road
        if (tt.road != t.road or !std.mem.eql(u8, tt.plate, t.plate)) {
            continue;
        }

        const startDay = computeDay(tt.timestamp1);
        const endDay = computeDay(tt.timestamp2);

        if (newStartDay <= endDay and newEndDay >= startDay) {
            return false;
        }
    }

    return true;
}

// =============================
// standalone helper functions
// =============================

/// Computes the speed between (p1,t1) and (p2,t2), in miles per hour
/// Validates (p2, t2) is larger than (p1, t1)
fn computeSpeed(point1: u16, point2: u16, timestamp1: u32, timestamp2: u32) !u16 {
    if (timestamp1 > timestamp2) {
        return error.InvalidUsageOfComputeSpeed;
    }
    if (timestamp1 == timestamp2) {
        return error.SameTimeStampProvided;
    }

    const secInHour: f32 = std.time.s_per_hour;

    const timeTakenInSec = timestamp2 - timestamp1;
    const timeTakenInHour = @as(f32, @floatFromInt(timeTakenInSec)) / secInHour;

    const milesTraveled = if (point2 > point1) point2 - point1 else point1 - point2;

    const milesPerHour = @as(f32, @floatFromInt(milesTraveled)) / timeTakenInHour;

    return @intFromFloat(@round(milesPerHour * 100));
}

fn computeDay(timestamp: u32) u32 {
    return @divFloor(timestamp, std.time.s_per_day);
}
