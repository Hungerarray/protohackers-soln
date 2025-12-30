const std = @import("std");
const App = @import("app.zig");

pub fn main() !void {
    const address = "0.0.0.0";
    const port = 8000;

    var app: App = undefined;
    try app.init(std.heap.page_allocator, address, port);

    defer app.deinit();

    try app.run();
}
