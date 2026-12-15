const std = @import("std");
const ko = @import("ko");

const Command = enum { run, ast, ir, check, @"test", build };

pub fn main(init: std.process.Init) !void {
    const arena: std.mem.Allocator = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const explicit_command = if (args.len > 1) std.meta.stringToEnum(Command, args[1]) else null;
    const command = explicit_command orelse .run;
    var index: usize = if (explicit_command == null) 1 else 2;
    var dependencies: std.ArrayList(ko.modules.Dependency) = .empty;
    var emit_ir = false;
    var emit_llvm = false;
    var native_output: ?[]const u8 = null;
    var native_x86_output: ?[]const u8 = null;
    while (index < args.len and std.mem.startsWith(u8, args[index], "--") and !std.mem.eql(u8, args[index], "--")) {
        const option = args[index];
        index += 1;
        if (std.mem.eql(u8, option, "--dep")) {
            if (index == args.len or command == .ast) return error.InvalidArguments;
            const binding = args[index];
            index += 1;
            const equals = std.mem.indexOfScalar(u8, binding, '=') orelse return error.InvalidArguments;
            if (equals + 1 == binding.len) return error.InvalidArguments;
            try dependencies.append(arena, .{ .name = binding[0..equals], .entry = binding[equals + 1 ..] });
        } else if (command == .build and !emit_ir and !emit_llvm and std.mem.eql(u8, option, "--emit-ir")) {
            emit_ir = true;
        } else if (command == .build and !emit_ir and !emit_llvm and std.mem.eql(u8, option, "--emit-llvm")) {
            emit_llvm = true;
        } else if (command == .build and !emit_ir and !emit_llvm and native_output == null and native_x86_output == null and
            std.mem.startsWith(u8, option, "--native="))
        {
            if (option.len == "--native=".len) return error.InvalidArguments;
            native_output = option["--native=".len..];
        } else if (command == .build and !emit_ir and !emit_llvm and native_output == null and native_x86_output == null and
            std.mem.startsWith(u8, option, "--native-x86="))
        {
            if (option.len == "--native-x86=".len) return error.InvalidArguments;
            native_x86_output = option["--native-x86=".len..];
        } else return error.InvalidArguments;
    }
    const separator = for (index..args.len) |i| {
        if (std.mem.eql(u8, args[i], "--")) break i;
    } else args.len;
    const paths = args[index..separator];
    const arguments = if (separator == args.len) &.{} else args[separator + 1 ..];
    if (arguments.len != 0 and command != .run and (command != .build or emit_ir or emit_llvm or native_output != null or native_x86_output != null)) return error.InvalidArguments;
    const values = try arena.alloc(ko.interpreter.Value, arguments.len);
    for (values, arguments) |*value, argument| value.* = .{ .string = argument };
    if (command == .build) {
        if (paths.len == 0 or paths.len > 3) {
            std.debug.print(
                "Usage: ko build [--emit-ir|--emit-llvm|--native=prog|--native-x86=prog] [--dep name=file.ko] <main.ko> [<build.ko>]\n" ++
                    "       ko build [--emit-ir|--emit-llvm|--native=prog|--native-x86=prog] <declarations.ko> <build.ko> <main.ko>\n",
                .{},
            );
            return error.InvalidArguments;
        }
        if (paths.len == 3 and dependencies.items.len != 0) return error.InvalidArguments;
        return runBuild(init, paths, dependencies.items, values, if (emit_ir) .emit_ir else if (emit_llvm) .emit_llvm else if (native_output != null) .native else if (native_x86_output != null) .native_x86 else .run, native_output orelse native_x86_output);
    }
    const path: ?[]const u8 = switch (command) {
        .run => if (paths.len != 0) paths[0] else null,
        .ast, .ir, .check, .@"test" => if (paths.len != 0) paths[0] else return error.ExpectedSourceFile,
        .build => unreachable,
    };
    if (paths.len > @as(usize, if (command == .ir) 2 else 1) or
        (path == null and dependencies.items.len != 0)) return error.InvalidArguments;
    var buffer: [256]u8 = undefined;
    var writer = std.Io.File.stdout().writer(init.io, &buffer);
    if (command == .ast) {
        try dumpParsedAst(arena, try readSource(init, path.?), &writer.interface);
        try writer.interface.flush();
        return;
    }
    const graph = if (path) |file| try loadGraph(init, file, dependencies.items) else null;
    const demo = "main :: () -> u64 { return double(21); } double :: (n: u64) -> u64 { return n + n; }";
    var diagnostic: ?ko.interpreter.Diagnostic = null;
    // Inline metaprogramming: when the entry module itself declares
    // build/type_decl_checked/enum_decl_checked, run the reflection
    // pipeline (which extracts and dispatches them) instead of plain
    // checking, so generated declarations exist for run/test/ir/native.
    var image: ?ko.reflection.Image = null;
    var program: ko.interpreter.Program = undefined;
    var prog_ptr: *ko.interpreter.Program = &program;
    if (graph) |loaded| {
        if (entryDeclaresInlineBuild(loaded)) {
            var gen_failure: ?ko.reflection.GeneratedDiagnostic = null;
            image = ko.reflection.compileGraph(init.gpa, .native, loaded, "", .{}, &gen_failure) catch |err| {
                if (gen_failure) |problem| {
                    printInlineFailure(problem, loaded, path.?, init.gpa);
                    return std.process.exit(1);
                }
                return err;
            };
            prog_ptr = &image.?.program;
        } else {
            program = ko.interpreter.Program.initWithGraph(arena, loaded, &diagnostic) catch |err| {
                if (diagnostic) |problem| {
                    printGraphDiagnostic(loaded, problem);
                    return std.process.exit(1);
                }
                return err;
            };
        }
    } else {
        program = ko.interpreter.Program.initWithDiagnostic(arena, demo, &diagnostic) catch |err| {
            if (diagnostic) |problem| {
                printDiagnostic(demo, problem);
                return std.process.exit(1);
            }
            return err;
        };
    }
    defer if (image) |*img| img.deinit() else program.deinit();
    if (command == .check) return;
    if (command == .@"test") {
        const passed = try runTests(init.io, init.gpa, prog_ptr, &writer.interface, if (image) |*img| img else null);
        try writer.interface.flush();
        if (!passed) std.process.exit(1);
        return;
    }
    if (command == .ir) {
        var found = false;
        var failed = false;
        for (0..prog_ptr.forest.fileCount()) |file| {
            if (prog_ptr.forest.moduleOfFile(@intCast(file)) != 0) continue;
            for (prog_ptr.forest.children(prog_ptr.forest.root(@intCast(file)))) |declaration| {
                if (prog_ptr.forest.tag(declaration) != .named_decl) continue;
                const name = prog_ptr.forest.spelling(declaration);
                if (paths.len == 2 and !std.mem.eql(u8, paths[1], name)) continue;
                const definition = prog_ptr.forest.child(declaration);
                if (prog_ptr.forest.tag(definition) != .procedure) continue;
                found = true;
                try writer.interface.print("procedure {s}:\n", .{name});
                const body = ko.ir.lower(arena, prog_ptr, declaration) catch |err| {
                    try writer.interface.print("  lower: {s}\n", .{@errorName(err)});
                    failed = true;
                    continue;
                };
                defer body.deinit(arena);
                try ko.dump.procedure(&writer.interface, body);
            }
        }
        if (!found) return error.UnknownProcedure;
        try writer.interface.flush();
        if (failed) return std.process.exit(1);
        return;
    }
    validateEntryArguments(prog_ptr, values.len);
    const files: ko.runtime.Files = .{ .io = init.io, .allocator = arena, .out = &writer.interface };
    const result = if (image) |*img|
        try img.runInArenaWithHost(values, files.host(), init.arena)
    else
        try prog_ptr.runInArena("main", values, files.host(), init.arena);
    try printResult(&writer.interface, result);
    try writer.interface.flush();
}

/// True when the entry module declares build/handlers itself, opting the
/// whole compilation into the reflection pipeline (inline comptime).
fn entryDeclaresInlineBuild(graph: ko.modules.SourceGraph) bool {
    if (graph.files.len == 0) return false;
    const ast = &graph.files[0];
    const root_range = ast.nodes.items(.data)[0].node_range;
    for (ast.extra_data.items[root_range.start..root_range.end]) |child| {
        if (ast.nodes.items(.tag)[child] == .comptime_decl) return true;
        if (ast.nodes.items(.tag)[child] != .named_decl) continue;
        const name = ast.tokenText(ast.nodes.items(.main_token)[child]);
        if (std.mem.eql(u8, name, "build") or std.mem.eql(u8, name, "type_decl_checked") or std.mem.eql(u8, name, "enum_decl_checked")) return true;
    }
    return false;
}

fn printInlineFailure(problem: ko.reflection.GeneratedDiagnostic, graph: ko.modules.SourceGraph, entry_path: []const u8, allocator: std.mem.Allocator) void {
    defer if (problem.compile_error_message) |message| allocator.free(message);
    if (problem.file) |index| {
        const file = graph.source_files[index];
        printFileDiagnostic(file.path, graph.source[file.source.start..file.source.end], problem);
    } else {
        if (problem.submission) |index| std.debug.print("Generated fragment {d}\n", .{index + 1});
        if (problem.compile_error_message == null)
            printDiagnosticAt("", problem.diagnostic, problem.source_start);
        if (problem.generation_site) |span| {
            const entry = graph.source_files[0];
            std.debug.print("{s}: ", .{entry_path});
            printLocation(graph.source[entry.source.start..entry.source.end], span, problem.generation_source_start, "generated here");
        }
    }
    if (problem.limit_exceeded) |limit| std.debug.print("Compilation limit exceeded: {s}\n", .{@tagName(limit)});
    if (problem.compile_error_message) |message| std.debug.print("compile error: {s}\n", .{message});
}

fn validateEntryArguments(program: *const ko.interpreter.Program, count: usize) void {
    const expected = program.procedureParameterCount("main") orelse return;
    if (count == expected) return;
    std.debug.print("main expects {d} program argument(s), but received {d}. Pass program arguments after '--'.\n", .{ expected, count });
    std.process.exit(1);
}

fn loadGraph(init: std.process.Init, path: []const u8, dependencies: []const ko.modules.Dependency) !ko.modules.SourceGraph {
    const arena = init.arena.allocator();
    var failure: ?ko.modules.Diagnostic = null;
    // A ko.deps manifest beside the entry file declares the project's normal
    // dependencies; explicit --dep bindings override manifest entries by name.
    const discovered = ko.modules.discoverDependencies(init.io, arena, path, &failure) catch |err| {
        if (failure) |problem| {
            printModuleDiagnostic(problem);
            std.process.exit(1);
        }
        return err;
    };
    var merged: std.ArrayList(ko.modules.Dependency) = .empty;
    try merged.appendSlice(arena, discovered);
    for (dependencies) |dependency| {
        for (merged.items) |*existing| {
            if (std.mem.eql(u8, existing.name, dependency.name)) {
                existing.entry = dependency.entry;
                break;
            }
        } else try merged.append(arena, dependency);
    }
    return ko.modules.loadWithDependencies(init.io, arena, path, merged.items, &failure) catch |err| {
        if (failure) |problem| {
            printModuleDiagnostic(problem);
            std.process.exit(1);
        }
        return err;
    };
}

fn runTests(io: std.Io, allocator: std.mem.Allocator, program: *const ko.interpreter.Program, writer: *std.Io.Writer, image: ?*ko.reflection.Image) !bool {
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    var passed: usize = 0;
    var failed: usize = 0;
    for (0..program.forest.fileCount()) |file_index| {
        for (program.forest.children(program.forest.root(@intCast(file_index)))) |declaration| {
            if (!program.forest.isTest(declaration)) continue;
            _ = scratch.reset(.retain_capacity);
            const name = program.forest.spelling(declaration);
            const path = if (program.forest.source_files.len > declaration.file)
                program.forest.source_files[declaration.file].path
            else
                "<source>";
            const files: ko.runtime.Files = .{ .io = io, .allocator = scratch.allocator(), .out = writer };
            const result = (if (image) |img| img.runTest(declaration, files.host(), &scratch) else program.runTest(declaration, files.host(), &scratch)) catch |err| {
                if (err == error.OutOfMemory) return err;
                try writer.print("FAIL {s}: {s}: {s}\n", .{ path, name, @errorName(err) });
                failed += 1;
                continue;
            };
            switch (result) {
                .boolean => |ok| if (ok) {
                    try writer.print("PASS {s}: {s}\n", .{ path, name });
                    passed += 1;
                    continue;
                } else try writer.print("FAIL {s}: {s}: returned false\n", .{ path, name }),
                .failure_message => |message| try writer.print("FAIL {s}: {s}: {s}\n", .{ path, name, message }),
                .failure => try writer.print("FAIL {s}: {s}\n", .{ path, name }),
                else => return error.InvalidTestResult,
            }
            failed += 1;
        }
    }
    try writer.print("{d} passed, {d} failed\n", .{ passed, failed });
    return failed == 0 and passed != 0;
}

fn printModuleDiagnostic(problem: ko.modules.Diagnostic) void {
    const site = problem.site;
    std.debug.print("{s}: ", .{site.path});
    switch (problem.reason) {
        .syntax => |syntax| printDiagnostic(site.source, .{ .syntax = syntax }),
        .read_failed => |failure| {
            printLocation(site.source, site.span, 0, "could not load module");
            std.debug.print("  {s}: {s}\n", .{ failure.path, @errorName(failure.cause) });
        },
        .cycle => |paths| {
            printLocation(site.source, site.span, 0, "import cycle");
            for (paths, 0..) |path, index| {
                std.debug.print("  {s}{s}\n", .{ if (index == 0) "" else "-> ", path });
            }
        },
        .duplicate_alias => |alias| {
            printLocation(site.source, site.span, 0, "duplicate import alias");
            std.debug.print("  {s}\n", .{alias});
        },
        .dependency_limit => printLocation(site.source, site.span, 0, "import dependency limit exceeded"),
        .generated_import => printLocation(site.source, site.span, 0, "generated files use their destination module's imports"),
        .conflicting_root => |roots| {
            printLocation(site.source, site.span, 0, "file imported through incompatible dependency roots");
            std.debug.print("  {s}\n  {s}\n", .{ roots.first, roots.second });
        },
        .invalid_dependency => |name| std.debug.print("invalid dependency name '{s}'\n", .{name}),
        .duplicate_dependency => |name| std.debug.print("duplicate dependency name '{s}'\n", .{name}),
    }
}

fn printGraphDiagnostic(graph: ko.modules.SourceGraph, diagnostic: ko.interpreter.Diagnostic) void {
    const span = switch (diagnostic) {
        .syntax => |problem| problem.span,
        .type_check => |problem| problem.span,
        .resolution => |problem| switch (problem) {
            .unknown_name, .private_name, .unsupported_syntax => |span| span,
            .duplicate_name => |duplicate| duplicate.repeated,
        },
    };
    var location: ?ko.Ast.SourceFile = null;
    for (graph.source_files) |candidate| {
        if (span.start < candidate.source.start) break;
        location = candidate;
    }
    if (location) |file| {
        std.debug.print("{s}:", .{file.path});
        printDiagnosticAt(graph.source[file.source.start..file.source.end], diagnostic, file.source.start);
    } else printDiagnostic(graph.source, diagnostic);
}

fn printResult(writer: *std.Io.Writer, result: ko.interpreter.Value) !void {
    switch (result) {
        .integer => |value| try writer.print("{d}\n", .{value}),
        .float => |value| try writer.print("{d}\n", .{value}),
        .boolean => |value| try writer.print("{}\n", .{value}),
        .string => |value| try writer.print("{s}\n", .{value}),
        .failure => return error.MainFailed,
        .failure_message => |message| {
            std.debug.print("{s}\n", .{message});
            return std.process.exit(1);
        },
        .absent, .unit => {},
        .record, .enumeration, .slice, .array, .pointer, .type_value => return error.InvalidMainResult,
    }
}

fn readSource(init: std.process.Init, path: []const u8) ![:0]const u8 {
    return std.Io.Dir.cwd().readFileAllocOptions(
        init.io,
        path,
        init.arena.allocator(),
        .limited(std.math.maxInt(u32)),
        .of(u8),
        0,
    );
}

fn runBuild(
    init: std.process.Init,
    paths: []const []const u8,
    dependencies: []const ko.modules.Dependency,
    arguments: []const ko.interpreter.Value,
    output: enum { run, emit_ir, emit_llvm, native, native_x86 },
    native_output: ?[]const u8,
) !void {
    const build_path = if (paths.len >= 2) paths[1] else paths[0];
    const metaprogram = if (paths.len >= 2) try readSource(init, build_path) else "";
    const graph = if (paths.len != 3) try loadGraph(init, paths[0], dependencies) else null;
    const declarations = if (graph == null) try readSource(init, paths[0]) else "";
    const runtime = if (graph == null) try readSource(init, paths[2]) else "";
    var failure: ?ko.reflection.GeneratedDiagnostic = null;
    var image = (if (graph) |loaded|
        ko.reflection.compileGraph(init.gpa, .native, loaded, metaprogram, .{}, &failure)
    else
        ko.reflection.compileWithDiagnostic(init.gpa, .native, declarations, metaprogram, runtime, &failure)) catch |err| {
        if (failure) |*problem| {
            if (problem.file) |index| {
                const loaded = graph.?;
                const file = loaded.source_files[index];
                printFileDiagnostic(file.path, loaded.source[file.source.start..file.source.end], problem.*);
            } else if (problem.generation_site_in_entry) {
                if (problem.generation_site) |span| {
                    const loaded = graph.?;
                    const entry = loaded.source_files[0];
                    std.debug.print("{s}: ", .{paths[0]});
                    printLocation(loaded.source[entry.source.start..entry.source.end], span, 0, "generated here");
                }
            } else switch (problem.phase) {
                .declarations => printFileDiagnostic(paths[0], declarations, problem.*),
                .metaprogram => {
                    if (problem.compile_error_message != null) {
                        if (problem.generation_site) |span| {
                            std.debug.print("{s}: ", .{build_path});
                            printLocation(metaprogram, span, problem.generation_source_start, "compile_error");
                        }
                    } else printFileDiagnostic(build_path, metaprogram, problem.*);
                },
                .runtime => printFileDiagnostic(paths[paths.len - 1], runtime, problem.*),
                .generated => {
                    if (problem.submission) |index| std.debug.print("Generated fragment {d}\n", .{index + 1});
                    printDiagnosticAt("", problem.diagnostic, problem.source_start);
                    if (problem.generation_site) |span| {
                        std.debug.print("{s}: ", .{build_path});
                        printLocation(metaprogram, span, problem.generation_source_start, "generated here");
                    }
                },
            }
            if (problem.limit_exceeded) |limit| std.debug.print("Compilation limit exceeded: {s}\n", .{@tagName(limit)});
            if (problem.compile_error_message) |message| std.debug.print("compile error: {s}\n", .{message});
            problem.deinit(init.gpa);
            return std.process.exit(1);
        }
        return err;
    };
    defer image.deinit();
    var buffer: [256]u8 = undefined;
    var writer = std.Io.File.stdout().writer(init.io, &buffer);
    switch (output) {
        .run => {
            validateEntryArguments(&image.program, arguments.len);
            const files: ko.runtime.Files = .{ .io = init.io, .allocator = init.arena.allocator(), .out = &writer.interface };
            try printResult(&writer.interface, try image.runInArenaWithHost(arguments, files.host(), init.arena));
        },
        .emit_ir => {
            const lowered = try ko.ir.lowerModule(init.gpa, &image.program, "main");
            defer lowered.deinit(init.gpa);
            try ko.dump.module(&writer.interface, lowered);
        },
        .emit_llvm => {
            const lowered = try ko.ir.lowerModule(init.gpa, &image.program, "main");
            defer lowered.deinit(init.gpa);
            try ko.llvm_backend.emitModule(init.gpa, &lowered, &writer.interface);
        },
        .native => {
            const lowered = try ko.ir.lowerModule(init.gpa, &image.program, "main");
            defer lowered.deinit(init.gpa);
            var aw: std.Io.Writer.Allocating = .init(init.gpa);
            defer aw.deinit();
            try ko.llvm_backend.emitModule(init.gpa, &lowered, &aw.writer);
            const ll_text = try aw.toOwnedSlice();
            defer init.gpa.free(ll_text);
            const exe_path = native_output orelse return error.InvalidArguments;
            const ll_path = try std.fmt.allocPrint(init.arena.allocator(), "{s}.ll", .{exe_path});
            var ll_file = try std.Io.Dir.cwd().createFile(init.io, ll_path, .{});
            defer ll_file.close(init.io);
            var ll_buffer: [4096]u8 = undefined;
            var ll_writer = ll_file.writer(init.io, &ll_buffer);
            try ll_writer.interface.writeAll(ll_text);
            try ll_writer.interface.flush();
            const compiled = try std.process.run(init.gpa, init.io, .{
                .argv = &.{ "zig", "cc", ll_path, "-o", exe_path },
            });
            defer init.gpa.free(compiled.stdout);
            defer init.gpa.free(compiled.stderr);
            if (!compiled.term.success()) {
                std.debug.print("zig cc failed:\n{s}{s}", .{ compiled.stdout, compiled.stderr });
                return std.process.exit(1);
            }
        },
        .native_x86 => {
            const lowered = try ko.ir.lowerModule(init.gpa, &image.program, "main");
            defer lowered.deinit(init.gpa);
            var aw: std.Io.Writer.Allocating = .init(init.gpa);
            defer aw.deinit();
            ko.x86_backend.emitObject(init.gpa, &lowered, &aw.writer) catch |err| {
                std.debug.print("x86 emitter: {s} (direct backend is scalar-subset only)\n", .{@errorName(err)});
                return std.process.exit(1);
            };
            const object = try aw.toOwnedSlice();
            defer init.gpa.free(object);
            const exe_path = native_output orelse return error.InvalidArguments;
            const obj_path = try std.fmt.allocPrint(init.arena.allocator(), "{s}.o", .{exe_path});
            var obj_file = try std.Io.Dir.cwd().createFile(init.io, obj_path, .{});
            defer obj_file.close(init.io);
            var obj_buffer: [4096]u8 = undefined;
            var obj_writer = obj_file.writer(init.io, &obj_buffer);
            try obj_writer.interface.writeAll(object);
            try obj_writer.interface.flush();
            const compiled = try std.process.run(init.gpa, init.io, .{
                .argv = &.{ "zig", "cc", obj_path, "-o", exe_path },
            });
            defer init.gpa.free(compiled.stdout);
            defer init.gpa.free(compiled.stderr);
            if (!compiled.term.success()) {
                std.debug.print("zig cc failed:\n{s}{s}", .{ compiled.stdout, compiled.stderr });
                return std.process.exit(1);
            }
        },
    }
    try writer.interface.flush();
}

fn printFileDiagnostic(path: []const u8, source: []const u8, problem: ko.reflection.GeneratedDiagnostic) void {
    std.debug.print("{s}: ", .{path});
    printDiagnosticAt(source, problem.diagnostic, problem.source_start);
}

fn dumpParsedAst(allocator: std.mem.Allocator, source: [:0]const u8, writer: *std.Io.Writer) !void {
    var tokens: ko.Ast.TokenList = .empty;
    defer tokens.deinit(allocator);
    var lexer = ko.tokenizer.Tokenizer.init(source);
    while (true) {
        const token = lexer.next();
        try tokens.append(allocator, token);
        if (token.tag == .eof) break;
    }
    var parser = ko.Parser.init(allocator, source, tokens.slice());
    defer parser.deinit();
    _ = parser.parseProgram() catch |err| {
        if (parser.diagnostics.items.len != 0)
            printDiagnostic(source, .{ .syntax = parser.diagnostics.items[0] });
        return err;
    };
    var ast = parser.takeAst();
    defer ast.deinit(allocator);
    try ko.dump.ast(writer, &ast);
}

fn astChildren(ast: *const ko.Ast, node: ko.Ast.NodeIndex) []const ko.Ast.NodeIndex {
    const range = ast.nodes.items(.data)[node].node_range;
    return ast.extra_data.items[range.start..range.end];
}

fn nodeSpelling(ast: *const ko.Ast, node: ko.Ast.NodeIndex) []const u8 {
    const token = ast.nodes.items(.main_token)[node];
    return ast.source[ast.tokens.items(.start)[token]..ast.tokens.items(.end)[token]];
}

fn printDiagnostic(source: []const u8, diagnostic: ko.interpreter.Diagnostic) void {
    printDiagnosticAt(source, diagnostic, 0);
}

fn printDiagnosticAt(source: []const u8, diagnostic: ko.interpreter.Diagnostic, source_start: usize) void {
    const span, const message = switch (diagnostic) {
        .syntax => |syntax| .{ syntax.span, syntax.message.text() },
        .type_check => |failure| .{ failure.span, switch (failure.kind) {
            .unsupported_syntax => "unsupported syntax in the interpreter",
            .compile_time_type_required => "type values are only available during compilation",
            .invalid_test => "test must be a zero-argument procedure returning bool or !bool",
            .expected_slice_context => "fill_slice requires an expected slice type",
            .expected_array_context => "array literal requires an expected fixed-size array type",
            .expected_many_pointer_context => "raw_data requires an expected many-item pointer type",
            .incompatible_pointer_element => "pointer and slice element types must match",
            .array_element_count => "array literal has the wrong number of elements",
            .invalid_array_length => "array length must evaluate to an integer from 0 to 4,294,967,295 (use decimal for a bare literal)",
            .invalid_integer => "invalid integer literal",
            .out_of_range => "integer literal is out of range",
            .type_mismatch => "type mismatch",
            .argument_count => "wrong number of arguments",
            .not_callable => "value is not callable",
            .expected_optional => "expected an optional value",
            .expected_fallible => "expected a fallible value",
            .try_outside_fallible => "try requires a fallible procedure",
            .expected_integer => "expected integer operands",
            .missing_block_value => "block must yield a value or return",
            .missing_else => "a value-producing if requires an else branch",
            .no_branch_value => "neither branch yields a value to infer",
            .missing_return => "a value-returning procedure can reach its end without returning",
            .void_value => "a void call does not produce a value",
            .constant_overflow => "integer constant exceeds the evaluator's range",
            .expected_integer_constant => "expected an untyped integer constant expression",
            .constant_cycle => "integer constant dependency cycle",
            .signature_cycle => "procedure signature dependency cycle",
            .signature_dependency_limit => "procedure signature dependency limit exceeded",
            .constant_dependency_limit => "integer constant dependency limit exceeded",
            .invalid_assignment => "expected a mutable local assignment target",
            .loop_control_outside_loop => "break or continue requires a loop",
            .invalid_record => "invalid record layout",
            .layout_dependency_cycle => "record layout dependency cycle",
            .invalid_computed_field_name => "expected a field name that is a valid identifier",
            .duplicate_computed_field_name => "duplicate computed record field",
            .invalid_computed_field_type => "computed record fields require scalar or record types",
            .expected_record_field_pairs => "expected field name and type pairs",
            .unknown_record => "unknown record type",
            .unknown_field => "unknown record field",
            .duplicate_initializer => "record field is initialized more than once",
            .missing_initializer => "record literal is missing fields",
            .expected_record_value => "expected a record value",
            .invalid_string => "invalid string literal escape",
            .invalid_character_literal => "expected one Unicode scalar value or character escape",
            .constant_execution => "compile-time procedure evaluation failed",
            .callback_execution => "compiler callback execution failed",
            .invalid_external => "an external binding requires an empty procedure declaration",
            .duplicate_variant => "duplicate enum variant",
            .duplicate_payload_name => "duplicate enum payload name",
            .expected_enum_type => "variant requires a known enum type",
            .unknown_variant => "unknown enum variant",
            .non_exhaustive_match => "match does not cover every enum variant",
            .match_coverage_limit => "match coverage analysis exceeded its complexity limit",
            .expected_iterable => "expected an iterable value",
            .range_binding_count => "integer range iteration requires one binding",
            .slice_binding_count => "array and slice iteration require one binding",
            .expected_indexable => "expected an indexable value",
            .expected_local_array => "an array slice requires a mutable local array",
            .expected_local_address => "address-of requires a supported local variable or indexed element",
            .expected_single_pointer => "expected a single-object pointer type",
            .invalid_float => "invalid floating-point literal",
            .inexact_integer_to_float => "integer constant cannot be represented exactly by the float type",
            .expected_numeric => "expected numeric operands",
            .defer_control_transfer => "a deferred expression cannot return from its enclosing procedure",
            .local_reference_escape => "a reference to local storage cannot escape its procedure",
            .invalid_range_pattern => "range pattern bounds must satisfy low < high",
        } },
        .resolution => |failure| switch (failure) {
            .unknown_name => |span| .{ span, "unknown name" },
            .private_name => |span| .{ span, "declaration is private to its module" },
            .duplicate_name => |duplicate| .{ duplicate.repeated, "duplicate name" },
            .unsupported_syntax => |span| .{ span, "unsupported syntax in the interpreter" },
        },
    };
    printLocation(source, span, source_start, message);
    switch (diagnostic) {
        .type_check => |failure| {
            if (failure.execution_error) |err| std.debug.print("  {s}\n", .{@errorName(err)});
            if (failure.record_error) |err| std.debug.print("  {s}\n", .{@errorName(err)});
            if (failure.expected != null and failure.actual != null)
                std.debug.print("  expected {s}, found {s}\n", .{ typeName(failure.expected.?), typeName(failure.actual.?) });
            if (failure.argument_counts) |counts|
                std.debug.print("  expected {d}, found {d}\n", .{ counts.expected, counts.actual });
        },
        .resolution => |failure| if (failure == .duplicate_name) {
            printLocation(source, failure.duplicate_name.first, source_start, "first declaration");
        },
        .syntax => {},
    }
}

fn printLocation(source: []const u8, span: ko.Ast.Span, source_start: usize, message: []const u8) void {
    if (span.start < source_start or span.end - source_start > source.len) {
        std.debug.print("{s} (byte {d})\n", .{ message, span.start -| source_start });
        return;
    }
    const start = span.start - source_start;
    const end = span.end - source_start;
    const prefix = source[0..start];
    const line = 1 + std.mem.count(u8, prefix, "\n");
    const line_start = if (std.mem.lastIndexOfScalar(u8, prefix, '\n')) |index| index + 1 else 0;
    std.debug.print("{d}:{d}: {s}: {s}\n", .{ line, start - line_start + 1, message, source[start..end] });
}

fn typeName(ty: ko.sema.ScalarType) []const u8 {
    return switch (ty) {
        .boolean => "bool",
        .meta_type => "type",
        .integer => |kind| @tagName(kind),
        .float => |kind| @tagName(kind),
        else => @tagName(ty),
    };
}
