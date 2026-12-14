//! Load a source graph before semantic checking. Each file keeps its own import scope.

const std = @import("std");
const Ast = @import("Ast.zig");
const parser = @import("parser.zig");
const Tokenizer = @import("tokenizer.zig").Tokenizer;

pub const SourceGraph = struct {
    source: [:0]const u8,
    modules: []const Ast.Module,
    source_files: []const Ast.SourceFile,
    /// Trees use file-local byte offsets and node IDs for their entire lifetime.
    files: []const Ast,

    pub const Fragment = struct {
        path: []const u8,
        source: [:0]const u8,
        module: usize,
    };

    /// Add already generated source to existing module scopes. Imports belong to the loaded graph.
    /// The original graph and fragment bytes outlive the returned graph.
    pub fn extend(graph: SourceGraph, arena: std.mem.Allocator, fragments: []const Fragment, diagnostic: *?Diagnostic) !SourceGraph {
        diagnostic.* = null;
        var source: std.ArrayList(u8) = .empty;
        var source_files: std.ArrayList(Ast.SourceFile) = .empty;
        var files: std.ArrayList(Ast) = .empty;
        try source.appendSlice(arena, graph.source);
        try source_files.appendSlice(arena, graph.source_files);
        try files.appendSlice(arena, graph.files);
        for (fragments) |fragment| {
            if (fragment.module >= graph.modules.len) return error.UnknownModule;
            const file = try parseFile(arena, fragment.path, fragment.source, diagnostic);
            const range = file.nodes.items(.data)[0].node_range;
            for (file.extra_data.items[range.start..range.end]) |node| {
                if (file.nodes.items(.tag)[node] == .import_decl) {
                    diagnostic.* = .{
                        .site = .{ .path = fragment.path, .source = fragment.source, .span = file.spans.items[node] },
                        .reason = .generated_import,
                    };
                    return error.InvalidModule;
                }
            }
            const span = try appendSource(arena, &source, fragment.source);
            try source_files.append(arena, .{ .path = fragment.path, .source = span, .module = fragment.module });
            try files.append(arena, file);
        }
        return .{
            .source = try source.toOwnedSliceSentinel(arena, 0),
            .modules = graph.modules,
            .source_files = try source_files.toOwnedSlice(arena),
            .files = try files.toOwnedSlice(arena),
        };
    }
};

pub const Site = struct {
    path: []const u8,
    source: []const u8 = "",
    span: Ast.Span = .{ .start = 0, .end = 0 },
};

pub const Diagnostic = struct {
    site: Site,
    reason: union(enum) {
        syntax: parser.Diagnostic,
        read_failed: struct { path: []const u8, cause: anyerror },
        cycle: []const []const u8,
        duplicate_alias: []const u8,
        dependency_limit,
        generated_import,
        conflicting_root: struct { first: []const u8, second: []const u8 },
        invalid_dependency: []const u8,
        duplicate_dependency: []const u8,
    },
};

pub const Dependency = struct { name: []const u8, entry: []const u8 };

/// The standard library ships inside the compiler binary: `import std.mem;`
/// resolves to the embedded sources below unless the project binds its own
/// `std` dependency root (via ko.deps or --dep), which takes precedence.
/// Virtual paths use a `<ko-std>` root that the loader maps back to the
/// embedded bytes in `visit`; the root string never touches the filesystem.
const std_virtual_root = "<ko-std>";
const std_sources = struct {
    const mem = @embedFile("std/mem.ko");
    const strings = @embedFile("std/strings.ko");
    const io = @embedFile("std/io.ko");
    const sort = @embedFile("std/sort.ko");

    fn lookup(path: []const u8) ?[]const u8 {
        const name = path[std_virtual_root.len + 1 ..];
        if (std.mem.eql(u8, name, "mem.ko")) return mem;
        if (std.mem.eql(u8, name, "strings.ko")) return strings;
        if (std.mem.eql(u8, name, "io.ko")) return io;
        if (std.mem.eql(u8, name, "sort.ko")) return sort;
        return null;
    }
};

/// Dependencies declared by a `ko.deps` file beside the entry file: one
/// `name=path` per line, `#` comments and blank lines ignored, paths relative to
/// the entry file's directory. A missing manifest means no dependencies. The
/// caller keeps the arena alive; explicit command-line dependencies override
/// manifest entries with the same name.
pub fn discoverDependencies(
    io: std.Io,
    arena: std.mem.Allocator,
    entry_path: []const u8,
    diagnostic: *?Diagnostic,
) ![]const Dependency {
    diagnostic.* = null;
    const directory = std.fs.path.dirname(entry_path) orelse return &.{};
    const manifest_path = try std.fs.path.join(arena, &.{ directory, "ko.deps" });
    const source = std.Io.Dir.cwd().readFileAllocOptions(
        io,
        manifest_path,
        arena,
        .limited(std.math.maxInt(u32)),
        .of(u8),
        0,
    ) catch |err| {
        if (err == error.FileNotFound) return &.{};
        if (err == error.OutOfMemory) return err;
        diagnostic.* = .{ .site = .{ .path = manifest_path }, .reason = .{ .read_failed = .{ .path = manifest_path, .cause = err } } };
        return error.InvalidModule;
    };
    var dependencies: std.ArrayList(Dependency) = .empty;
    var lines = std.mem.splitScalar(u8, source, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        const equals = std.mem.indexOfScalar(u8, line, '=') orelse {
            diagnostic.* = .{ .site = .{ .path = manifest_path }, .reason = .{ .invalid_dependency = line } };
            return error.InvalidModule;
        };
        const name = std.mem.trim(u8, line[0..equals], " \t");
        const path = std.mem.trim(u8, line[equals + 1 ..], " \t\r");
        if (!dependencyName(name) or path.len == 0) {
            diagnostic.* = .{ .site = .{ .path = manifest_path }, .reason = .{ .invalid_dependency = name } };
            return error.InvalidModule;
        }
        for (dependencies.items) |existing| {
            if (std.mem.eql(u8, existing.name, name)) {
                diagnostic.* = .{ .site = .{ .path = manifest_path }, .reason = .{ .duplicate_dependency = name } };
                return error.InvalidModule;
            }
        }
        const entry = if (std.fs.path.isAbsolute(path)) path else try std.fs.path.join(arena, &.{ directory, path });
        try dependencies.append(arena, .{ .name = name, .entry = entry });
    }
    return try dependencies.toOwnedSlice(arena);
}

/// The graph and any diagnostic data live in the caller's arena.
pub fn load(io: std.Io, arena: std.mem.Allocator, entry_path: []const u8, diagnostic: *?Diagnostic) !SourceGraph {
    return loadWithDependencies(io, arena, entry_path, &.{}, diagnostic);
}

pub fn loadWithDependencies(
    io: std.Io,
    arena: std.mem.Allocator,
    entry_path: []const u8,
    dependencies: []const Dependency,
    diagnostic: *?Diagnostic,
) !SourceGraph {
    diagnostic.* = null;
    const directory = std.Io.Dir.cwd();
    const canonical = directory.realPathFileAlloc(io, entry_path, arena) catch |err| {
        if (err == error.OutOfMemory) return err;
        diagnostic.* = .{ .site = .{ .path = entry_path }, .reason = .{ .read_failed = .{ .path = entry_path, .cause = err } } };
        return error.InvalidModule;
    };
    var loader: Loader = .{
        .io = io,
        .arena = arena,
        .diagnostic = diagnostic,
    };
    for (dependencies) |dependency| {
        const site: Site = .{ .path = entry_path };
        if (!dependencyName(dependency.name)) {
            diagnostic.* = .{ .site = site, .reason = .{ .invalid_dependency = dependency.name } };
            return error.InvalidModule;
        }
        const slot = try loader.dependencies.getOrPut(arena, dependency.name);
        if (slot.found_existing) {
            diagnostic.* = .{ .site = site, .reason = .{ .duplicate_dependency = dependency.name } };
            return error.InvalidModule;
        }
        const path = directory.realPathFileAlloc(io, dependency.entry, arena) catch |err| {
            if (err == error.OutOfMemory) return err;
            return loader.readFailed(site, dependency.entry, err);
        };
        slot.value_ptr.* = .{ .path = path, .root = std.fs.path.dirname(path) orelse path };
    }
    _ = try loader.visit(.{ .path = canonical, .root = std.fs.path.dirname(canonical) orelse canonical }, .{ .path = canonical });
    return .{
        .source = try loader.source.toOwnedSliceSentinel(arena, 0),
        .modules = try loader.modules.toOwnedSlice(arena),
        .source_files = try loader.source_files.toOwnedSlice(arena),
        .files = try loader.files.toOwnedSlice(arena),
    };
}

fn dependencyName(name: []const u8) bool {
    if (name.len == 0 or std.mem.eql(u8, name, "_")) return false;
    if (!std.ascii.isAlphabetic(name[0]) and name[0] != '_') return false;
    for (name[1..]) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '_') return false;
    }
    return @import("tokenizer.zig").Token.getKeyword(name) == null;
}

const Loader = struct {
    const State = enum { visiting, ready };
    const Location = struct { path: []const u8, root: []const u8 };
    const FileState = struct { state: State, root: []const u8 };

    io: std.Io,
    arena: std.mem.Allocator,
    diagnostic: *?Diagnostic,
    dependencies: std.StringHashMapUnmanaged(Location) = .empty,
    by_path: std.StringHashMapUnmanaged(usize) = .empty,
    stack: std.ArrayList(usize) = .empty,
    states: std.ArrayList(FileState) = .empty,
    modules: std.ArrayList(Ast.Module) = .empty,
    source_files: std.ArrayList(Ast.SourceFile) = .empty,
    files: std.ArrayList(Ast) = .empty,
    source: std.ArrayList(u8) = .empty,

    fn visit(self: *Loader, location: Location, incoming: Site) anyerror!usize {
        const path = location.path;
        if (self.by_path.get(path)) |index| {
            const previous = self.states.items[index];
            if (!std.mem.eql(u8, previous.root, location.root)) {
                self.diagnostic.* = .{
                    .site = incoming,
                    .reason = .{ .conflicting_root = .{ .first = previous.root, .second = location.root } },
                };
                return error.InvalidModule;
            }
            if (previous.state == .ready) return index;
            return self.reportCycle(index, incoming);
        }
        if (self.stack.items.len == 128) {
            self.diagnostic.* = .{ .site = incoming, .reason = .dependency_limit };
            return error.InvalidModule;
        }
        const source = if (std.mem.startsWith(u8, path, std_virtual_root ++ "/")) blk: {
            // Embedded stdlib source: borrowed static bytes, copied into the
            // graph source buffer below like any other file.
            const embedded = std_sources.lookup(path) orelse return self.readFailed(incoming, path, error.FileNotFound);
            const owned = try self.arena.allocSentinel(u8, embedded.len, 0);
            @memcpy(owned, embedded);
            break :blk owned;
        } else std.Io.Dir.cwd().readFileAllocOptions(
            self.io,
            path,
            self.arena,
            .limited(std.math.maxInt(u32)),
            .of(u8),
            0,
        ) catch |err| {
            if (err == error.OutOfMemory) return err;
            return self.readFailed(incoming, path, err);
        };

        const file = try parseFile(self.arena, path, source, self.diagnostic);
        const index = self.modules.items.len;
        try self.by_path.put(self.arena, path, index);
        try self.states.append(self.arena, .{ .state = .visiting, .root = location.root });
        try self.stack.append(self.arena, index);
        defer _ = self.stack.pop();
        const span = try appendSource(self.arena, &self.source, source);
        try self.modules.append(self.arena, .{ .path = path });
        try self.source_files.append(self.arena, .{ .path = path, .source = span, .module = index });
        try self.files.append(self.arena, file);

        const range = file.nodes.items(.data)[0].node_range;
        var imports: std.ArrayList(Ast.Module.Import) = .empty;
        for (file.extra_data.items[range.start..range.end]) |node| {
            if (file.nodes.items(.tag)[node] != .import_decl) continue;
            const start = file.nodes.items(.main_token)[node] + 1;
            const end = file.nodes.items(.data)[node].token;
            const alias = file.tokenText(end - 1);
            const site: Site = .{ .path = path, .source = source, .span = file.spans.items[node] };
            for (imports.items) |existing| {
                if (std.mem.eql(u8, existing.alias, alias)) {
                    self.diagnostic.* = .{ .site = site, .reason = .{ .duplicate_alias = alias } };
                    return error.InvalidModule;
                }
            }
            const requested = try self.resolveImport(location.root, &file, start, end, site);
            try imports.append(self.arena, .{ .alias = alias, .module = try self.visit(requested, site) });
        }
        self.modules.items[index].imports = try imports.toOwnedSlice(self.arena);
        self.states.items[index].state = .ready;
        return index;
    }

    fn resolveImport(self: *Loader, file_root: []const u8, file: *const Ast, start: u32, end: u32, site: Site) !Location {
        var path: std.ArrayList(u8) = .empty;
        var root = file_root;
        var index = start;
        if (self.dependencies.get(file.tokenText(start))) |dependency| {
            if (end == start + 1) return dependency;
            root = dependency.root;
            index += 2;
        } else if (std.mem.eql(u8, file.tokenText(start), "std") and end > start + 1) {
            // No explicit std binding: use the compiler's embedded stdlib.
            try path.appendSlice(self.arena, std_virtual_root);
            var segment = start + 2;
            while (segment < end) : (segment += 2) {
                try path.append(self.arena, std.fs.path.sep);
                try path.appendSlice(self.arena, file.tokenText(segment));
            }
            try path.appendSlice(self.arena, ".ko");
            return .{ .path = try path.toOwnedSlice(self.arena), .root = std_virtual_root };
        }
        try path.appendSlice(self.arena, root);
        while (index < end) : (index += 2) {
            try path.append(self.arena, std.fs.path.sep);
            try path.appendSlice(self.arena, file.tokenText(index));
        }
        try path.appendSlice(self.arena, ".ko");
        const requested = try path.toOwnedSlice(self.arena);
        const canonical = std.Io.Dir.cwd().realPathFileAlloc(self.io, requested, self.arena) catch |err| {
            if (err == error.OutOfMemory) return err;
            return self.readFailed(site, requested, err);
        };
        return .{ .path = canonical, .root = root };
    }

    fn reportCycle(self: *Loader, index: usize, site: Site) !usize {
        const start = std.mem.indexOfScalar(usize, self.stack.items, index).?;
        const cycle = try self.arena.alloc([]const u8, self.stack.items.len - start + 1);
        for (self.stack.items[start..], cycle[0 .. cycle.len - 1]) |item, *path| path.* = self.modules.items[item].path;
        cycle[cycle.len - 1] = self.modules.items[index].path;
        self.diagnostic.* = .{ .site = site, .reason = .{ .cycle = cycle } };
        return error.InvalidModule;
    }

    fn readFailed(self: *Loader, site: Site, path: []const u8, cause: anyerror) error{InvalidModule} {
        self.diagnostic.* = .{ .site = site, .reason = .{ .read_failed = .{ .path = path, .cause = cause } } };
        return error.InvalidModule;
    }
};

fn parseFile(arena: std.mem.Allocator, path: []const u8, source: [:0]const u8, diagnostic: *?Diagnostic) !Ast {
    var tokens: Ast.TokenList = .empty;
    errdefer tokens.deinit(arena);
    var tokenizer = Tokenizer.init(source);
    while (true) {
        const token = tokenizer.next();
        try tokens.append(arena, token);
        if (token.tag == .eof) break;
    }
    var syntax = parser.Parser.init(arena, source, tokens.slice());
    defer syntax.deinit();
    _ = syntax.parseProgram() catch |err| {
        if (syntax.diagnostics.items.len == 0) return err;
        const problem = syntax.diagnostics.items[0];
        diagnostic.* = .{
            .site = .{ .path = path, .source = source, .span = problem.span },
            .reason = .{ .syntax = problem },
        };
        return error.InvalidModule;
    };
    return syntax.takeAst();
}

fn appendSource(arena: std.mem.Allocator, buffer: *std.ArrayList(u8), source: [:0]const u8) !Ast.Span {
    const start = std.math.cast(u32, buffer.items.len) orelse return error.SourceTooLarge;
    const size = std.math.cast(u32, source.len) orelse return error.SourceTooLarge;
    const end = std.math.add(u32, start, size) catch return error.SourceTooLarge;
    if (end == std.math.maxInt(u32)) return error.SourceTooLarge;
    try buffer.appendSlice(arena, source);
    try buffer.append(arena, '\n');
    return .{ .start = start, .end = end };
}

test "imports share a dependency and keep declarations in their own scopes" {
    const testing = std.testing;
    var files = testing.tmpDir(.{});
    defer files.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    try files.dir.writeFile(testing.io, .{ .sub_path = "main.ko", .data =
        \\;; import math;
        \\import numbers;
        \\answer :: 999;
        \\main :: () -> u64 {
        \\    point: math.Point = math.Point { x: numbers.answer };
        \\    total: math.Identity(u64) = math.total(point);
        \\    return total;
        \\}
    });
    try files.dir.writeFile(testing.io, .{ .sub_path = "math.ko", .data =
        \\import numbers;
        \\private answer :: 2;
        \\Point :: struct { x: u64 }
        \\Identity :: (T: type) -> type { return T; }
        \\total :: (point: Point) -> u64 { return point.x + answer + numbers.extra; }
        \\main :: () -> u64 { return 0; }
    });
    try files.dir.writeFile(testing.io, .{ .sub_path = "numbers.ko", .data = "\xEF\xBB\xBFanswer :: 39; extra :: 1;" });
    const path = try files.dir.realPathFileAlloc(testing.io, "main.ko", allocator);
    var diagnostic: ?Diagnostic = null;
    const graph = try load(testing.io, allocator, path, &diagnostic);
    try testing.expectEqual(@as(usize, 3), graph.modules.len);
    try testing.expectEqual(graph.modules[0].imports[1].module, graph.modules[1].imports[0].module);

    const interpreter = @import("interpreter.zig");
    var program = try interpreter.Program.initWithGraph(testing.allocator, graph, null);
    defer program.deinit();
    try testing.expectEqual(interpreter.Value{ .integer = 42 }, try program.run("main", &.{}, null));

    const ir = @import("ir.zig");
    const lowered = try ir.lowerModule(testing.allocator, &program, "main");
    defer lowered.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 2), lowered.procedures.len);
    // The second procedure is declared in math.ko, the graph's second source file.
    try testing.expectEqual(@as(u32, 1), lowered.procedures[1].declaration.file);
    // Declarations carry the file-local identity of their own source file.
    for (0..program.forest.fileCount()) |file| {
        for (program.forest.children(program.forest.root(@intCast(file)))) |declaration| {
            try testing.expectEqual(@as(u32, @intCast(file)), declaration.file);
        }
    }
}

test "an unknown imported member reports the use in the importing file" {
    const testing = std.testing;
    var files = testing.tmpDir(.{});
    defer files.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const source = "import math;\nmain :: () -> u64 { return math.missing(); }";
    try files.dir.writeFile(testing.io, .{ .sub_path = "main.ko", .data = source });
    try files.dir.writeFile(testing.io, .{ .sub_path = "math.ko", .data = "available :: 1;" });
    const path = try files.dir.realPathFileAlloc(testing.io, "main.ko", allocator);
    var loader_diagnostic: ?Diagnostic = null;
    const graph = try load(testing.io, allocator, path, &loader_diagnostic);
    const interpreter = @import("interpreter.zig");
    var diagnostic: ?interpreter.Diagnostic = null;
    try testing.expectError(error.SemanticError, interpreter.Program.initWithGraph(
        testing.allocator,
        graph,
        &diagnostic,
    ));
    const span = diagnostic.?.resolution.unknown_name;
    try testing.expectEqualStrings("missing", source[span.start..span.end]);
}

test "private names are visible within their module but not through an import" {
    const testing = std.testing;
    var files = testing.tmpDir(.{});
    defer files.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const source = "import math;\nmain :: () -> u64 { return math.secret(); }";
    try files.dir.writeFile(testing.io, .{ .sub_path = "main.ko", .data = source });
    try files.dir.writeFile(testing.io, .{ .sub_path = "math.ko", .data = "private secret :: () -> u64 { return 42; }" });
    const path = try files.dir.realPathFileAlloc(testing.io, "main.ko", allocator);
    var loader_diagnostic: ?Diagnostic = null;
    const graph = try load(testing.io, allocator, path, &loader_diagnostic);
    const interpreter = @import("interpreter.zig");
    var diagnostic: ?interpreter.Diagnostic = null;
    try testing.expectError(error.SemanticError, interpreter.Program.initWithGraph(testing.allocator, graph, &diagnostic));
    const span = diagnostic.?.resolution.private_name;
    try testing.expectEqualStrings("secret", source[span.start..span.end]);
}

test "named dependency roots resolve sibling files and discover library tests" {
    const testing = std.testing;
    var files = testing.tmpDir(.{});
    defer files.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    try files.dir.createDirPath(testing.io, "app");
    try files.dir.createDirPath(testing.io, "library");
    try files.dir.writeFile(testing.io, .{ .sub_path = "app/main.ko", .data =
        \\import numbers;
        \\import numbers.digits;
        \\main :: () -> u64 { return numbers.answer() + digits.two(); }
    });
    try files.dir.writeFile(testing.io, .{ .sub_path = "library/lib.ko", .data =
        \\import digits;
        \\private base :: 38;
        \\answer :: () -> u64 { return base + digits.two(); }
        \\test answer_is_40 :: () -> !bool { return answer() == 40; }
    });
    try files.dir.writeFile(testing.io, .{ .sub_path = "library/digits.ko", .data = "two :: () -> u64 { return 2; }" });
    const path = try files.dir.realPathFileAlloc(testing.io, "app/main.ko", allocator);
    const entry = try files.dir.realPathFileAlloc(testing.io, "library/lib.ko", allocator);
    var diagnostic: ?Diagnostic = null;
    const graph = try loadWithDependencies(testing.io, allocator, path, &.{.{ .name = "numbers", .entry = entry }}, &diagnostic);
    try testing.expectEqual(@as(usize, 3), graph.files.len);
    try testing.expectEqual(graph.modules[0].imports[1].module, graph.modules[1].imports[0].module);

    const interpreter = @import("interpreter.zig");
    var program = try interpreter.Program.initWithGraph(testing.allocator, graph, null);
    defer program.deinit();
    try testing.expectEqual(interpreter.Value{ .integer = 42 }, try program.run("main", &.{}, null));

    var test_node: Ast.NodeId = undefined;
    for (0..program.forest.fileCount()) |file| {
        for (program.forest.children(program.forest.root(@intCast(file)))) |declaration| {
            if (program.forest.isTest(declaration)) test_node = declaration;
        }
    }
    try testing.expectEqual(@as(usize, 1), program.forest.nodeModule(test_node));
    try testing.expectEqual(interpreter.Value{ .boolean = true }, try program.runTest(test_node, null, &arena));
}

test "a ko.deps manifest beside the entry declares dependency roots" {
    const testing = std.testing;
    var files = testing.tmpDir(.{});
    defer files.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    try files.dir.createDirPath(testing.io, "app");
    try files.dir.createDirPath(testing.io, "library");
    try files.dir.writeFile(testing.io, .{ .sub_path = "app/main.ko", .data =
        \\import numbers;
        \\main :: () -> u64 { return numbers.answer(); }
    });
    try files.dir.writeFile(testing.io, .{ .sub_path = "library/lib.ko", .data = "answer :: () -> u64 { return 42; }" });
    try files.dir.writeFile(testing.io, .{ .sub_path = "app/ko.deps", .data =
        \\# project dependencies
        \\numbers = ../library/lib.ko
        \\
    });
    const path = try files.dir.realPathFileAlloc(testing.io, "app/main.ko", allocator);
    var diagnostic: ?Diagnostic = null;
    const discovered = try discoverDependencies(testing.io, allocator, path, &diagnostic);
    try testing.expectEqual(@as(usize, 1), discovered.len);
    try testing.expectEqualStrings("numbers", discovered[0].name);

    const graph = try loadWithDependencies(testing.io, allocator, path, discovered, &diagnostic);
    const interpreter = @import("interpreter.zig");
    var program = try interpreter.Program.initWithGraph(testing.allocator, graph, null);
    defer program.deinit();
    try testing.expectEqual(interpreter.Value{ .integer = 42 }, try program.run("main", &.{}, null));

    // A malformed manifest line is a diagnostic, not a silent skip.
    try files.dir.writeFile(testing.io, .{ .sub_path = "app/ko.deps", .data = "numbers ../library/lib.ko\n" });
    try testing.expectError(error.InvalidModule, discoverDependencies(testing.io, allocator, path, &diagnostic));
    try testing.expectEqualStrings("numbers ../library/lib.ko", diagnostic.?.reason.invalid_dependency);
}

test "std.mem loads through the ko.deps std root and runs" {
    const testing = std.testing;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const entry = try std.Io.Dir.cwd().realPathFileAlloc(testing.io, "examples/arena/main.ko", allocator);
    var diagnostic: ?Diagnostic = null;
    const deps = try discoverDependencies(testing.io, allocator, entry, &diagnostic);
    try testing.expectEqual(@as(usize, 1), deps.len);
    try testing.expectEqualStrings("std", deps[0].name);
    const graph = try loadWithDependencies(testing.io, allocator, entry, deps, &diagnostic);
    var program = try @import("interpreter.zig").Program.initWithGraph(testing.allocator, graph, null);
    defer program.deinit();
    try testing.expectEqual(@import("interpreter.zig").Value{ .integer = 1047002 }, try program.run("main", &.{}, null));
}

test "import std.* resolves to the embedded standard library without a binding" {
    const testing = std.testing;
    var files = testing.tmpDir(.{});
    defer files.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    try files.dir.writeFile(testing.io, .{ .sub_path = "main.ko", .data =
        \\import std.strings;
        \\import std.mem;
        \\main :: () -> u64 {
        \\    b := strings.init();
        \\    strings.write_string(&b, "ko");
        \\    arena := mem.init(4);
        \\    if mem.dup_bytes(&arena, strings.slice(b)) |bytes| {
        \\        return u64(bytes.len) * 100 + u64(bytes[1]);
        \\    }
        \\    return 0;
        \\}
    });
    const path = try files.dir.realPathFileAlloc(testing.io, "main.ko", allocator);
    var diagnostic: ?Diagnostic = null;
    const graph = try load(testing.io, allocator, path, &diagnostic);
    var program = try @import("interpreter.zig").Program.initWithGraph(testing.allocator, graph, null);
    defer program.deinit();
    try testing.expectEqual(@import("interpreter.zig").Value{ .integer = 200 + 111 }, try program.run("main", &.{}, null));
}

test "an import cycle reports the closing import and full cycle" {
    const testing = std.testing;
    var files = testing.tmpDir(.{});
    defer files.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    try files.dir.writeFile(testing.io, .{ .sub_path = "a.ko", .data = "import b;" });
    try files.dir.writeFile(testing.io, .{ .sub_path = "b.ko", .data = "import c;" });
    try files.dir.writeFile(testing.io, .{ .sub_path = "c.ko", .data = "import a;" });
    const path = try files.dir.realPathFileAlloc(testing.io, "a.ko", allocator);
    var diagnostic: ?Diagnostic = null;
    try testing.expectError(error.InvalidModule, load(testing.io, allocator, path, &diagnostic));
    const problem = diagnostic.?;
    try testing.expectEqualStrings("c.ko", std.fs.path.basename(problem.site.path));
    try testing.expectEqualStrings("import a;", problem.site.source[problem.site.span.start..problem.site.span.end]);
    const cycle = problem.reason.cycle;
    try testing.expectEqual(@as(usize, 4), cycle.len);
    for (cycle, [_][]const u8{ "a.ko", "b.ko", "c.ko", "a.ko" }) |file, expected| {
        try testing.expectEqualStrings(expected, std.fs.path.basename(file));
    }
}
