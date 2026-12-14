//! Host services provided by the command-line interpreter.

const std = @import("std");
const interpreter = @import("interpreter.zig");
const Ast = @import("Ast.zig");
const Value = interpreter.Value;

pub const Files = struct {
    io: std.Io,
    allocator: std.mem.Allocator,
    /// std.io destinations; null falls back to short-lived real stdout/stderr writers.
    out: ?*std.Io.Writer = null,
    err_out: ?*std.Io.Writer = null,

    pub fn host(self: *const Files) interpreter.Host {
        return .{ .context = self, .call = call };
    }

    fn writeOut(self: *const Files, stderr: bool, bytes: []const u8) interpreter.RunError!void {
        // Host write failures surface as InvalidHostCall: RunError has no
        // I/O-write member, and output is best-effort at this layer.
        if (!stderr and self.out == null or stderr and self.err_out == null) {
            var buffer: [256]u8 = undefined;
            var stray = (if (stderr) std.Io.File.stderr() else std.Io.File.stdout()).writer(self.io, &buffer);
            stray.interface.writeAll(bytes) catch return error.InvalidHostCall;
            stray.interface.flush() catch return error.InvalidHostCall;
            return;
        }
        const writer = (if (stderr) self.err_out else self.out).?;
        writer.writeAll(bytes) catch return error.InvalidHostCall;
    }

    fn call(context: *const anyopaque, name: []const u8, arguments: []const Value, _: ?Ast.Span) interpreter.RunError!?Value {
        const self: *const Files = @ptrCast(@alignCast(context));
        if (std.mem.eql(u8, name, "print_text") or std.mem.eql(u8, name, "eprint_text")) {
            if (arguments.len != 1 or arguments[0] != .string) return error.InvalidHostCall;
            try self.writeOut(name[0] == 'e', arguments[0].string);
            return .unit;
        }
        if (std.mem.eql(u8, name, "print_bytes") or std.mem.eql(u8, name, "eprint_bytes")) {
            if (arguments.len != 1 or arguments[0] != .slice) return error.InvalidHostCall;
            const elements = arguments[0].slice.elements();
            const bytes = try self.allocator.alloc(u8, elements.len);
            for (bytes, elements) |*byte, element| byte.* = @intCast(element.integer);
            try self.writeOut(name[0] == 'e', bytes);
            return .unit;
        }
        if (std.mem.eql(u8, name, "write_text")) {
            if (arguments.len != 2 or arguments[0] != .string or arguments[1] != .string) return error.InvalidHostCall;
            const path = arguments[0].string;
            if (std.mem.indexOfScalar(u8, path, 0) != null) return .{ .failure_message = "invalid file path" };
            std.Io.Dir.cwd().writeFile(self.io, .{ .sub_path = path, .data = arguments[1].string }) catch |err| {
                if (err == error.OutOfMemory) return error.OutOfMemory;
                return .{ .failure_message = try std.fmt.allocPrint(self.allocator, "{s}: {s}", .{ path, @errorName(err) }) };
            };
            return .unit;
        }
        if (!std.mem.eql(u8, name, "read_text")) return null;
        if (arguments.len != 1 or arguments[0] != .string) return error.InvalidHostCall;
        const path = arguments[0].string;
        if (std.mem.indexOfScalar(u8, path, 0) != null) return .{ .failure_message = "invalid file path" };
        const bytes = std.Io.Dir.cwd().readFileAlloc(
            self.io,
            path,
            self.allocator,
            .limited(std.math.maxInt(u32)),
        ) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            return .{ .failure_message = try std.fmt.allocPrint(self.allocator, "{s}: {s}", .{ path, @errorName(err) }) };
        };
        return .{ .string = bytes };
    }
};

test "the output host captures print_text, print_bytes, and stderr" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    var err_out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer err_out.deinit();
    const files: Files = .{ .io = std.testing.io, .allocator = arena.allocator(), .out = &out.writer, .err_out = &err_out.writer };
    var program = try interpreter.Program.init(std.testing.allocator,
        \\extern print_text :: (text: string) -> void;
        \\extern print_bytes :: (bytes: []u8) -> void;
        \\extern eprint_text :: (text: string) -> void;
        \\main :: () -> void {
        \\    print_text("out");
        \\    bytes: []u8 = fill_slice(2, 0);
        \\    bytes[0] = '!';
        \\    bytes[1] = '?';
        \\    print_bytes(bytes);
        \\    eprint_text("err");
        \\}
    );
    defer program.deinit();
    _ = try program.runInArena("main", &.{}, files.host(), &arena);
    try std.testing.expectEqualStrings("out!?", out.written());
    try std.testing.expectEqualStrings("err", err_out.written());
}

test "the file host writes text and reports failures as fallible messages" {
    const testing = std.testing;
    var directory = testing.tmpDir(.{});
    defer directory.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const path = try directory.dir.realPathFileAlloc(testing.io, ".", arena.allocator());
    const out_path = try std.fmt.allocPrint(arena.allocator(), "{s}/written.txt", .{path});
    const files: Files = .{ .io = testing.io, .allocator = arena.allocator() };
    var program = try interpreter.Program.init(testing.allocator,
        \\extern write_text :: (path: string, text: string) -> !void;
        \\main :: (path: string) -> !void { return try write_text(path, "hello\n"); }
    );
    defer program.deinit();
    _ = try program.runInArena("main", &.{.{ .string = out_path }}, files.host(), &arena);
    const written = try std.Io.Dir.cwd().readFileAlloc(testing.io, out_path, testing.allocator, .limited(1024));
    defer testing.allocator.free(written);
    try testing.expectEqualStrings("hello\n", written);

    const missing = try std.fmt.allocPrint(arena.allocator(), "{s}/nope/out.txt", .{path});
    const failure = try program.runInArena("main", &.{.{ .string = missing }}, files.host(), &arena);
    try testing.expect(failure.isFailure());
}

test "the file host returns file bytes and a fallible error for a missing file" {
    const testing = std.testing;
    var directory = testing.tmpDir(.{});
    defer directory.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    try directory.dir.writeFile(testing.io, .{ .sub_path = "data.txt", .data = "20\n22\n" });
    const path = try directory.dir.realPathFileAlloc(testing.io, "data.txt", allocator);
    const missing = try std.fmt.allocPrint(allocator, "{s}.missing", .{path});
    const files: Files = .{ .io = testing.io, .allocator = allocator };
    var program = try interpreter.Program.init(testing.allocator,
        \\extern read_text :: (path: string) -> !string;
        \\main :: (path: string) -> !string { return read_text(path); }
    );
    defer program.deinit();
    const result = try program.runInArena("main", &.{.{ .string = path }}, files.host(), &arena);
    try testing.expectEqualStrings("20\n22\n", result.string);
    const failure = try program.runInArena("main", &.{.{ .string = missing }}, files.host(), &arena);
    try testing.expect(failure.isFailure());
}
