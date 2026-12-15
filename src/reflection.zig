const std = @import("std");
const Ast = @import("Ast.zig");
const Parser = @import("parser.zig").Parser;
const Tokenizer = @import("tokenizer.zig").Tokenizer;
const interpreter = @import("interpreter.zig");
const Value = interpreter.Value;

const records = @import("records.zig");
const metadata = @import("metadata.zig");
const modules = @import("modules.zig");
const ir = @import("ir.zig");
const ir_interpreter = @import("ir_interpreter.zig");

pub const TypeId = records.TypeId;
pub const TargetLayout = records.TargetLayout;
pub const Field = records.Field;
pub const Descriptor = records.Descriptor;
pub const Pointer = records.Pointer;
const TypeTable = records.TypeTable;
const recordId = records.recordId;

pub const CompileLimits = struct {
    generation_waves: usize = 64,
    submissions: usize = 16_384,
    generated_bytes: usize = 16 * 1024 * 1024,
    loop_iterations: usize = 10_000_000,
};

pub const Image = struct {
    arena: *std.heap.ArenaAllocator,
    descriptors: []const Descriptor,
    pointers: []const Pointer,
    enums: []const records.EnumLayout,
    slice_elements: []const TypeId,
    tables: metadata.Tables,
    program: interpreter.Program,

    pub fn deinit(image: *Image) void {
        image.program.deinit();
        const backing = image.arena.child_allocator;
        image.arena.deinit();
        backing.destroy(image.arena);
    }

    pub fn run(image: *const Image) interpreter.RunError!Value {
        const services: Services = .{ .tables = image.tables, .modules = image.program.forest.modules };
        return image.program.run("main", &.{}, services.host());
    }

    pub fn runInArena(image: *const Image, arena: *std.heap.ArenaAllocator) interpreter.RunError!Value {
        return image.runInArenaWithHost(&.{}, null, arena);
    }

    pub fn runInArenaWithHost(image: *const Image, arguments: []const Value, host: ?interpreter.Host, arena: *std.heap.ArenaAllocator) interpreter.RunError!Value {
        const services: Services = .{ .tables = image.tables, .fallback = host, .modules = image.program.forest.modules };
        return image.program.runInArena("main", arguments, services.host(), arena);
    }

    /// Run `main` through the executable IR interpreter (differential
    /// conformance leg): lowers the image program and executes it with
    /// the reflection host, mirroring runInArenaWithHost's semantics.
    pub fn runViaIr(image: *const Image, arguments: []const Value, host: ?interpreter.Host, arena: *std.heap.ArenaAllocator) !Value {
        const services: Services = .{ .tables = image.tables, .fallback = host, .modules = image.program.forest.modules };
        const allocator = arena.allocator();
        const module = try ir.lowerModule(allocator, &image.program, "main");
        defer module.deinit(allocator);
        return ir_interpreter.run(&module, arguments, .{
            .frame_allocator = allocator,
            .value_allocator = allocator,
            .host = services.host(),
        });
    }

    pub fn runTest(image: *const Image, declaration: Ast.NodeId, fallback: ?interpreter.Host, arena: *std.heap.ArenaAllocator) interpreter.RunError!Value {
        const services: Services = .{ .tables = image.tables, .fallback = fallback, .modules = image.program.forest.modules };
        return image.program.runTest(declaration, services.host(), arena);
    }

    pub fn pointer(image: *const Image, id: TypeId) ?Pointer {
        const table: TypeTable = .{ .records = image.descriptors, .pointers = image.pointers };
        return table.pointer(@backingInt(id));
    }
};

/// Check record layouts, run the handler for each record, and check the generated program.
pub fn compile(
    backing: std.mem.Allocator,
    record_source: [:0]const u8,
    metaprogram: []const u8,
    runtime_source: []const u8,
) !Image {
    return compileForTarget(backing, .native, record_source, metaprogram, runtime_source);
}

pub const GenerationLimit = enum { generation_waves, submissions, generated_bytes, loop_iterations };

pub const GeneratedDiagnostic = struct {
    phase: enum { declarations, metaprogram, generated, runtime } = .generated,
    record_type: ?TypeId = null,
    submission: ?usize = null,
    diagnostic: interpreter.Diagnostic,
    /// Subtract this offset to locate the diagnostic in the original input.
    source_start: usize = 0,
    /// True when the diagnostic's offsets are relative to the submitted fragment.
    fragment_relative: bool = false,
    generation_site: ?Ast.Span = null,
    generation_source_start: usize = 0,
    limit_exceeded: ?GenerationLimit = null,
    /// Set when a handler invoked `compile_error(message)`: the message is
    /// the diagnostic, attributed to the generating site.
    compile_error_message: ?[]const u8 = null,
    /// True when `generation_site` has been remapped from build-program
    /// coordinates into entry-source coordinates (inline extraction);
    /// `generation_source_start` is then 0 and the site prints against the
    /// entry file.
    generation_site_in_entry: bool = false,
    /// Index into the original file graph for diagnostics in handwritten source.
    file: ?usize = null,

    /// Free the owned compile_error message (allocated from the backing
    /// allocator passed to compile*). Call after printing.
    pub fn deinit(self: *GeneratedDiagnostic, allocator: std.mem.Allocator) void {
        if (self.compile_error_message) |message| allocator.free(message);
        self.compile_error_message = null;
    }
};

const Submission = struct {
    record_type: ?TypeId,
    source: [:0]const u8,
    generation_site: Ast.Span,
    /// True when generation_site is in entry-source coordinates (remapped
    /// from build-program coordinates at emit time).
    site_in_entry: bool = false,
    module: usize,
};

pub fn compileWithLimits(
    backing: std.mem.Allocator,
    target: TargetLayout,
    record_source: [:0]const u8,
    metaprogram: []const u8,
    runtime_source: []const u8,
    limits: CompileLimits,
) !Image {
    return compileWithLimitsAndDiagnostic(backing, target, record_source, metaprogram, runtime_source, limits, null);
}

pub fn compileForTarget(
    backing: std.mem.Allocator,
    target: TargetLayout,
    record_source: [:0]const u8,
    metaprogram: []const u8,
    runtime_source: []const u8,
) !Image {
    return compileWithLimits(backing, target, record_source, metaprogram, runtime_source, .{});
}

pub fn compileWithDiagnostic(
    backing: std.mem.Allocator,
    target: TargetLayout,
    record_source: [:0]const u8,
    metaprogram: []const u8,
    runtime_source: []const u8,
    diagnostic: ?*?GeneratedDiagnostic,
) !Image {
    return compileWithLimitsAndDiagnostic(backing, target, record_source, metaprogram, runtime_source, .{}, diagnostic);
}

pub fn compileWithLimitsAndDiagnostic(
    backing: std.mem.Allocator,
    target: TargetLayout,
    record_source: [:0]const u8,
    metaprogram: []const u8,
    runtime_source: []const u8,
    limits: CompileLimits,
    diagnostic: ?*?GeneratedDiagnostic,
) !Image {
    return compileInputs(backing, target, record_source, metaprogram, runtime_source, null, limits, diagnostic);
}

/// The input graph outlives the image. A checked-type handler emits into the named
/// declaration's module. The build entry emits into module zero.
pub fn compileGraph(
    backing: std.mem.Allocator,
    target: TargetLayout,
    graph: modules.SourceGraph,
    metaprogram: []const u8,
    limits: CompileLimits,
    diagnostic: ?*?GeneratedDiagnostic,
) !Image {
    return compileInputs(backing, target, "", metaprogram, "", graph, limits, diagnostic);
}

/// Collect names referenced by the subtree at `root` in a single-file Ast:
/// identifier spellings plus named-type last segments. Build-closure
/// extraction uses these sets (an earlier text scan over-approximated,
/// pulling in declarations merely mentioned in comments or strings).
fn collectRefs(ast: *const Ast, root: Ast.NodeIndex, allocator: std.mem.Allocator, out: *std.StringHashMapUnmanaged(void)) !void {
    var stack: std.ArrayList(Ast.NodeIndex) = .empty;
    defer stack.deinit(allocator);
    try stack.append(allocator, root);
    while (stack.pop()) |current| {
        switch (ast.nodes.items(.tag)[current]) {
            .identifier => _ = try out.getOrPut(allocator, ast.tokenText(ast.nodes.items(.main_token)[current])),
            .type_named => {
                const start = ast.nodes.items(.main_token)[current];
                const end = ast.nodes.items(.data)[current].token;
                if (end > start) _ = try out.getOrPut(allocator, ast.tokenText(end - 1));
            },
            else => {},
        }
        switch (ast.nodes.items(.data)[current]) {
            .node_range => |range| for (ast.extra_data.items[range.start..range.end]) |child| try stack.append(allocator, child),
            .node => |child| try stack.append(allocator, child),
            .node_and_node => |pair| {
                try stack.append(allocator, pair[0]);
                try stack.append(allocator, pair[1]);
            },
            else => {},
        }
    }
}

/// True when `text` has a top-level declaration of `name` (`name ::` at a
/// line start), used to dedupe host signatures and inline extractions.
fn declaresName(text: []const u8, name: []const u8) bool {
    if (std.mem.startsWith(u8, text, name) and std.mem.startsWith(u8, text[name.len..], " ::")) return true;
    var needle_buf: [80]u8 = undefined;
    const needle = std.fmt.bufPrint(&needle_buf, "\n{s} ::", .{name}) catch return false;
    return std.mem.indexOf(u8, text, needle) != null;
}

fn compileInputs(
    backing: std.mem.Allocator,
    target: TargetLayout,
    record_source: [:0]const u8,
    metaprogram: []const u8,
    runtime_source: []const u8,
    graph: ?modules.SourceGraph,
    limits: CompileLimits,
    diagnostic: ?*?GeneratedDiagnostic,
) !Image {
    if (diagnostic) |out| out.* = null;
    if (limits.generation_waves == 0) return error.InvalidCompileLimits;
    var loop_budget = limits.loop_iterations;
    try target.validate();
    const arena = try backing.create(std.heap.ArenaAllocator);
    errdefer backing.destroy(arena);
    arena.* = std.heap.ArenaAllocator.init(backing);
    errdefer arena.deinit();
    const allocator = arena.allocator();
    const input_file_count = if (graph) |input| input.source_files.len else 0;
    var current_graph = graph;
    var declaration_failure: ?interpreter.Diagnostic = null;
    var types = (if (graph) |input|
        interpreter.Program.checkGraphLayouts(allocator, input, target, &declaration_failure, &loop_budget)
    else
        checkRecords(allocator, target, record_source, false, &declaration_failure, &loop_budget)) catch |err| {
        const budget_exhausted = if (declaration_failure) |problem| isLoopBudgetFailure(problem) else false;
        if (diagnostic) |out| if (declaration_failure) |problem| {
            out.* = .{
                .phase = .declarations,
                .diagnostic = problem,
                .limit_exceeded = if (budget_exhausted) .loop_iterations else null,
            };
            if (graph) |input| attributeGraphDiagnostic(out, input, input_file_count, &.{}, 0, problem);
        };
        if (budget_exhausted) return error.GenerationLimitExceeded;
        return err;
    };
    var generated: std.ArrayList(u8) = .empty;
    var submissions: std.ArrayList(Submission) = .empty;
    try generated.appendSlice(allocator, "generated_field_bytes :: () -> u64 { return 0");
    var generation: Generation = .{
        .source = &generated,
        .submissions = &submissions,
        .allocator = allocator,
        .backing = backing,
        .limits = limits,
        .diagnostic = diagnostic,
        .loop_budget = &loop_budget,
    };
    var services: Services = .{ .tables = try metadata.emit(allocator, target, types), .generation = &generation, .modules = if (graph) |input| input.modules else &.{} };
    // Inline metaprogramming: the build closure of entry-module
    // declarations (build/handlers/comptime blocks and what they transitively
    // reference, minus `main`) joins the build program, so
    // `build`/`type_decl_checked`/`enum_decl_checked` can live in main.ko.
    // Names the metaprogram source already declares win over extracted ones.
    var extracted: std.ArrayList(u8) = .empty;
    defer extracted.deinit(allocator);
    // Entry-source offset chunks (extracted-relative for now; rebased by
    // the host-signature length once the build source is assembled).
    var site_chunks: std.ArrayList(Generation.SiteChunk) = .empty;
    defer site_chunks.deinit(allocator);
    var comptime_names: std.ArrayList([]const u8) = .empty;
    defer comptime_names.deinit(allocator);
    if (graph) |input| {
        if (input.files.len != 0) {
            const ast = &input.files[0];
            const root_range = ast.nodes.items(.data)[0].node_range;
            const children = ast.extra_data.items[root_range.start..root_range.end];
            // Only the build closure joins the build program: seeds are
            // `build`, the checked-type handlers, and comptime blocks;
            // other declarations join transitively when a seed references
            // them by name. Extracting the whole entry module would drag
            // runtime-only declarations (whose annotations may mention
            // imported types the import-less build program cannot resolve)
            // into the build check and fail unrelated programs.
            var decl_ordinal: std.AutoHashMapUnmanaged(u32, usize) = .empty;
            defer decl_ordinal.deinit(allocator);
            var decl_count: usize = 0;
            for (children) |child| {
                if (ast.nodes.items(.tag)[child] != .named_decl) continue;
                try decl_ordinal.put(allocator, child, decl_count);
                decl_count += 1;
            }
            const decl_names = try allocator.alloc([]const u8, decl_count);
            const decl_texts = try allocator.alloc([]const u8, decl_count);
            @memset(decl_names, "");
            @memset(decl_texts, "");
            const included = try allocator.alloc(bool, decl_count);
            @memset(included, false);
            var queue: std.ArrayList(usize) = .empty;
            defer queue.deinit(allocator);
            const decl_refs = try allocator.alloc(std.StringHashMapUnmanaged(void), decl_count);
            for (decl_refs) |*refs| refs.* = .empty;
            defer for (decl_refs) |*refs| refs.deinit(allocator);
            var seed_refs: std.ArrayList(std.StringHashMapUnmanaged(void)) = .empty;
            defer {
                for (seed_refs.items) |*refs| refs.deinit(allocator);
                seed_refs.deinit(allocator);
            }
            for (children) |child| {
                const tag = ast.nodes.items(.tag)[child];
                if (tag == .comptime_decl) {
                    var refs: std.StringHashMapUnmanaged(void) = .empty;
                    try collectRefs(ast, child, allocator, &refs);
                    try seed_refs.append(allocator, refs);
                    continue;
                }
                if (tag != .named_decl) continue;
                const ordinal = decl_ordinal.get(child).?;
                if (ast.nodes.items(.is_test)[child]) continue;
                const name = ast.tokenText(ast.nodes.items(.main_token)[child]);
                if (std.mem.eql(u8, name, "main")) continue;
                if (declaresName(metaprogram, name)) continue;
                const span = ast.spans.items[child];
                decl_names[ordinal] = name;
                decl_texts[ordinal] = ast.source[span.start..span.end];
                try collectRefs(ast, child, allocator, &decl_refs[ordinal]);
                if (std.mem.eql(u8, name, "build") or std.mem.eql(u8, name, "type_decl_checked") or std.mem.eql(u8, name, "enum_decl_checked")) {
                    included[ordinal] = true;
                    try queue.append(allocator, ordinal);
                }
            }
            var seed_cursor: usize = 0;
            var queue_cursor: usize = 0;
            while (true) {
                const refs: *const std.StringHashMapUnmanaged(void) = if (seed_cursor < seed_refs.items.len) blk: {
                    defer seed_cursor += 1;
                    break :blk &seed_refs.items[seed_cursor];
                } else if (queue_cursor < queue.items.len) blk: {
                    defer queue_cursor += 1;
                    break :blk &decl_refs[queue.items[queue_cursor]];
                } else break;
                for (decl_names, 0..) |candidate, ordinal| {
                    if (candidate.len == 0 or included[ordinal]) continue;
                    if (refs.contains(candidate)) {
                        included[ordinal] = true;
                        try queue.append(allocator, ordinal);
                    }
                }
            }
            for (children) |child| {
                if (ast.nodes.items(.tag)[child] == .comptime_decl) {
                    // Rewrite `comptime { ... }` as a synthetic procedure the
                    // pipeline dispatches right after `build`.
                    const span = ast.spans.items[child];
                    const text = ast.source[span.start..span.end];
                    const brace = std.mem.indexOfScalar(u8, text, '{') orelse continue;
                    const synth = try std.fmt.allocPrint(allocator, "__comptime_{d}", .{comptime_names.items.len});
                    try comptime_names.append(allocator, synth);
                    try site_chunks.append(allocator, .{
                        .build_start = std.math.cast(u32, extracted.items.len + synth.len + " :: () ".len) orelse return error.SourceTooLarge,
                        .entry_start = span.start + @as(u32, @intCast(brace)),
                        .len = std.math.cast(u32, text.len - brace) orelse return error.SourceTooLarge,
                    });
                    try extracted.appendSlice(allocator, synth);
                    try extracted.appendSlice(allocator, " :: () ");
                    try extracted.appendSlice(allocator, text[brace..]);
                    try extracted.append(allocator, '\n');
                    continue;
                }
                if (ast.nodes.items(.tag)[child] != .named_decl) continue;
                const ordinal = decl_ordinal.get(child) orelse continue;
                if (!included[ordinal]) continue;
                const span = ast.spans.items[child];
                try site_chunks.append(allocator, .{
                    .build_start = std.math.cast(u32, extracted.items.len) orelse return error.SourceTooLarge,
                    .entry_start = span.start,
                    .len = span.end - span.start,
                });
                try extracted.appendSlice(allocator, decl_texts[ordinal]);
                try extracted.append(allocator, '\n');
            }
        }
    }
    // Comptime declarations in the separate metaprogram source dispatch too,
    // after `build` and after the inline entry-module comptime blocks.
    // Rewrite each to a synthetic procedure and blank it out of the text
    // (length-preserving, so diagnostic offsets still line up): the build
    // program checker does not execute top-level comptime declarations.
    // A parse failure here is not reported — the build-program check below
    // reports it in the metaprogram phase.
    var cleaned_metaprogram: []const u8 = metaprogram;
    if (metaprogram.len != 0) {
        var parse_failure: ?interpreter.Diagnostic = null;
        const sentinel = try allocator.dupeSentinel(u8, metaprogram, 0);
        if (parseSource(allocator, sentinel, &parse_failure)) |parsed_value| {
            var parsed = parsed_value;
            defer parsed.deinit(allocator);
            const ast = &parsed.ast;
            const meta_root_range = ast.nodes.items(.data)[parsed.root].node_range;
            var cleaned: ?[]u8 = null;
            for (ast.extra_data.items[meta_root_range.start..meta_root_range.end]) |child| {
                if (ast.nodes.items(.tag)[child] != .comptime_decl) continue;
                const span = ast.spans.items[child];
                const text = sentinel[span.start..span.end];
                const brace = std.mem.indexOfScalar(u8, text, '{') orelse continue;
                const synth = try std.fmt.allocPrint(allocator, "__comptime_{d}", .{comptime_names.items.len});
                try comptime_names.append(allocator, synth);
                try extracted.appendSlice(allocator, synth);
                try extracted.appendSlice(allocator, " :: () ");
                try extracted.appendSlice(allocator, text[brace..]);
                try extracted.append(allocator, '\n');
                if (cleaned == null) cleaned = try allocator.dupe(u8, metaprogram);
                for (cleaned.?[span.start..span.end]) |*byte| {
                    if (byte.* != '\n') byte.* = ' ';
                }
            }
            if (cleaned) |text| cleaned_metaprogram = text;
        } else |_| {}
    }
    const user_meta_len = extracted.items.len + metaprogram.len;
    const declares_emit_field = declaresName(extracted.items, "emit_field") or declaresName(metaprogram, "emit_field");
    const declares_emit_source = declaresName(extracted.items, "emit_source") or declaresName(metaprogram, "emit_source");
    _ = user_meta_len;
    var build_writer: std.Io.Writer.Allocating = .init(allocator);
    defer build_writer.deinit();
    // Host signatures, minus any the user already declared themselves.
    var sig_lines = std.mem.splitScalar(u8, host_signatures, '\n');
    while (sig_lines.next()) |line| {
        if (line.len == 0) continue;
        const name_end = std.mem.indexOf(u8, line, " ::") orelse continue;
        const sig_name = line[0..name_end];
        if (declaresName(extracted.items, sig_name) or declaresName(metaprogram, sig_name)) continue;
        try build_writer.writer.writeAll(line);
        try build_writer.writer.writeAll("\n");
    }
    const metaprogram_start = build_writer.written().len;
    try build_writer.writer.writeAll(extracted.items);
    try build_writer.writer.writeAll(cleaned_metaprogram);
    try build_writer.writer.writeAll("\n");
    if (!declares_emit_field) try build_writer.writer.writeAll("emit_field :: (id: u64, index: u64) {}\n");
    if (!declares_emit_source) try build_writer.writer.writeAll("emit_source :: (source: string) {}\n");
    const build_source = try build_writer.toOwnedSliceSentinel(0);
    const metaprogram_start_span: Ast.Span = .{
        .start = std.math.cast(u32, metaprogram_start) orelse return error.SourceTooLarge,
        .end = std.math.cast(u32, metaprogram_start) orelse return error.SourceTooLarge,
    };
    generation.metaprogram_start = metaprogram_start;
    // Rebase extracted-relative chunks by the host-signature length.
    for (site_chunks.items) |*chunk| chunk.build_start += @intCast(metaprogram_start);
    generation.site_chunks = try site_chunks.toOwnedSlice(allocator);
    const build_queries: Services = .{ .tables = services.tables, .modules = services.modules };
    var build_failure: ?interpreter.Diagnostic = null;
    var build_program = interpreter.Program.initWithConstantHostAndBudget(
        backing,
        build_source,
        target,
        &build_failure,
        &(reflection_externals ++ [_][]const u8{ "emit_field", "emit_source" }),
        build_queries.host(),
        &loop_budget,
    ) catch |err| {
        const budget_exhausted = if (build_failure) |problem| isLoopBudgetFailure(problem) else false;
        if (diagnostic) |out| if (build_failure) |problem| {
            const remapped = remapDiagnostic(&generation, problem);
            out.* = .{
                .phase = .metaprogram,
                .diagnostic = remapped.diagnostic,
                .source_start = if (remapped.mapped) 0 else metaprogram_start,
                .file = if (remapped.mapped) 0 else null,
                .limit_exceeded = if (budget_exhausted) .loop_iterations else null,
            };
        };
        if (budget_exhausted) return error.GenerationLimitExceeded;
        return err;
    };
    defer build_program.deinit();
    _ = try dispatch(&build_program, &services, "build", null, &.{});
    for (comptime_names.items) |comptime_name| {
        _ = try dispatch(&build_program, &services, comptime_name, null, &.{});
    }
    var wave_arena = std.heap.ArenaAllocator.init(backing);
    defer wave_arena.deinit();
    var dispatched: usize = 0;
    var dispatched_enums: usize = 0;
    var checked_submissions: usize = 0;
    var wave: usize = 0;
    while (dispatched < types.namedRecords().len or dispatched_enums < types.enums.len or
        checked_submissions < submissions.items.len) : (wave += 1)
    {
        if (wave == limits.generation_waves) {
            const origin = if (submissions.items.len != 0)
                submissions.items[submissions.items.len - 1].generation_site
            else
                build_program.procedureSpan("type_decl_checked") orelse build_program.procedureSpan("enum_decl_checked") orelse metaprogram_start_span;
            const origin_in_entry = submissions.items.len != 0 and submissions.items[submissions.items.len - 1].site_in_entry;
            reportGenerationLimit(&generation, .generation_waves, origin, origin_in_entry);
            return error.GenerationLimitExceeded;
        }
        // Computed records have layouts and metadata, but no declaration event of their own.
        const named_records = types.namedRecords();
        for (named_records[dispatched..], dispatched..) |descriptor, index| {
            generation.destination_module = descriptor.module;
            if (!try dispatchTypeEvent(&build_program, &services, "type_decl_checked", recordId(index), descriptor.fields.len)) break;
        }
        for (types.enums[dispatched_enums..], dispatched_enums..) |descriptor, index| {
            generation.destination_module = descriptor.module;
            if (!try dispatchTypeEvent(&build_program, &services, "enum_decl_checked", records.enumId(index), descriptor.variants.len)) break;
        }
        dispatched = named_records.len;
        dispatched_enums = types.enums.len;
        if (checked_submissions == submissions.items.len) break;
        if (current_graph) |input| {
            current_graph = try appendGraphSubmissions(allocator, input, submissions.items, checked_submissions, metaprogram_start, diagnostic);
            checked_submissions = submissions.items.len;
            _ = wave_arena.reset(.retain_capacity);
            const scratch = wave_arena.allocator();
            var failure: ?interpreter.Diagnostic = null;
            types = interpreter.Program.checkGraphLayouts(scratch, current_graph.?, target, &failure, &loop_budget) catch |err| {
                const exhausted = if (failure) |problem| isLoopBudgetFailure(problem) else false;
                if (diagnostic) |out| {
                    if (failure) |problem| {
                        attributeGraphDiagnostic(out, current_graph.?, input_file_count, submissions.items, metaprogram_start, problem);
                        if (exhausted) out.*.?.limit_exceeded = .loop_iterations;
                    }
                }
                if (exhausted) return error.GenerationLimitExceeded;
                return err;
            };
            services.tables = try metadata.emit(scratch, target, types);
            continue;
        }
        for (submissions.items[checked_submissions..], checked_submissions..) |submission, index| {
            _ = wave_arena.reset(.retain_capacity);
            const scratch = wave_arena.allocator();
            const fragment = try scratch.dupeSentinel(u8, submission.source, 0);
            var failure: ?interpreter.Diagnostic = null;
            var parsed = parseSource(scratch, fragment, &failure) catch |err| {
                if (diagnostic) |out| if (failure) |problem| {
                    out.* = .{
                        .record_type = submission.record_type,
                        .submission = index,
                        .diagnostic = problem,
                        .fragment_relative = true,
                        .generation_site = submission.generation_site,
                        .generation_site_in_entry = submission.site_in_entry,
                        .generation_source_start = if (submission.site_in_entry) 0 else metaprogram_start,
                    };
                };
                return err;
            };
            parsed.deinit(scratch);
        }
        checked_submissions = submissions.items.len;

        _ = wave_arena.reset(.retain_capacity);
        const scratch = wave_arena.allocator();
        var candidate: std.ArrayList(u8) = .empty;
        try candidate.appendSlice(scratch, record_source);
        try candidate.append(scratch, '\n');
        const start = candidate.items.len;
        try appendSubmissions(&candidate, scratch, submissions.items);
        var failure: ?interpreter.Diagnostic = null;
        types = checkRecords(scratch, target, try candidate.toOwnedSliceSentinel(scratch, 0), true, &failure, &loop_budget) catch |err| {
            if (failure) |problem| {
                attributeDiagnostic(diagnostic, problem, submissions.items, start, metaprogram_start);
                if (isLoopBudgetFailure(problem)) {
                    if (diagnostic) |out| {
                        if (out.*) |*attributed| attributed.limit_exceeded = .loop_iterations;
                    }
                    return error.GenerationLimitExceeded;
                }
            }
            return err;
        };
        services.tables = try metadata.emit(scratch, target, types);
    }
    try generated.appendSlice(allocator, "; }");
    if (current_graph) |input| {
        var module_failure: ?modules.Diagnostic = null;
        const final_graph = try input.extend(allocator, &.{
            .{ .path = "<reflection>", .source = try std.fmt.allocPrintSentinel(allocator, "{s}\nemit_field :: (id: u64, index: u64) {{}}\nemit_source :: (source: string) {{}}\n", .{host_signatures}, 0), .module = 0 },
            .{ .path = "<generated-field-bytes>", .source = try generated.toOwnedSliceSentinel(allocator, 0), .module = 0 },
        }, &module_failure);
        const runtime_queries: Services = .{ .tables = services.tables, .modules = services.modules };
        var failure: ?interpreter.Diagnostic = null;
        var program = interpreter.Program.initGraphForTarget(
            backing,
            final_graph,
            target,
            &failure,
            &(reflection_externals ++ [_][]const u8{ "emit_field", "emit_source" }),
            runtime_queries.host(),
            &loop_budget,
            .full,
        ) catch |err| {
            const exhausted = if (failure) |problem| isLoopBudgetFailure(problem) else false;
            if (diagnostic) |out| {
                if (failure) |problem| {
                    attributeGraphDiagnostic(out, final_graph, input_file_count, submissions.items, metaprogram_start, problem);
                    if (exhausted) out.*.?.limit_exceeded = .loop_iterations;
                }
            }
            if (exhausted) return error.GenerationLimitExceeded;
            return err;
        };
        errdefer program.deinit();
        return finishImage(arena, target, program);
    }

    var source: std.ArrayList(u8) = .empty;
    for ([_][]const u8{ record_source, host_signatures, "emit_field :: (id: u64, index: u64) {}\nemit_source :: (source: string) {}\n", generated.items }) |part| {
        try source.appendSlice(allocator, part);
        try source.append(allocator, '\n');
    }
    const submissions_start = source.items.len;
    try appendSubmissions(&source, allocator, submissions.items);
    const runtime_start = source.items.len;
    try source.appendSlice(allocator, runtime_source);
    var failure: ?interpreter.Diagnostic = null;
    const runtime_queries: Services = .{ .tables = services.tables, .modules = services.modules };
    var program = interpreter.Program.initWithConstantHostAndBudget(
        backing,
        try source.toOwnedSliceSentinel(allocator, 0),
        target,
        &failure,
        &(reflection_externals ++ [_][]const u8{ "emit_field", "emit_source" }),
        runtime_queries.host(),
        &loop_budget,
    ) catch |err| {
        const budget_exhausted = if (failure) |problem| isLoopBudgetFailure(problem) else false;
        if (failure) |problem| {
            attributeDiagnostic(diagnostic, problem, submissions.items, submissions_start, metaprogram_start);
            if (diagnostic) |out| {
                if (out.* == null and diagnosticStart(problem) >= runtime_start)
                    out.* = .{
                        .phase = .runtime,
                        .diagnostic = problem,
                        .source_start = runtime_start,
                        .limit_exceeded = if (budget_exhausted) .loop_iterations else null,
                    };
                if (budget_exhausted and out.* != null) out.*.?.limit_exceeded = .loop_iterations;
            }
        }
        if (budget_exhausted) return error.GenerationLimitExceeded;
        return err;
    };
    errdefer program.deinit();
    return finishImage(arena, target, program);
}

fn finishImage(arena: *std.heap.ArenaAllocator, target: TargetLayout, program: interpreter.Program) !Image {
    const runtime_types = program.checked.record_types;
    return .{
        .arena = arena,
        .descriptors = runtime_types.records,
        .pointers = runtime_types.pointers,
        .enums = runtime_types.enums,
        .slice_elements = runtime_types.slice_elements,
        .tables = try metadata.emit(arena.allocator(), target, runtime_types),
        .program = program,
    };
}

fn appendGraphSubmissions(
    allocator: std.mem.Allocator,
    graph: modules.SourceGraph,
    submissions: []const Submission,
    first: usize,
    metaprogram_start: usize,
    diagnostic: ?*?GeneratedDiagnostic,
) !modules.SourceGraph {
    const fragments = try allocator.alloc(modules.SourceGraph.Fragment, submissions.len - first);
    defer allocator.free(fragments);
    for (fragments, submissions[first..], first..) |*fragment, submission, index| {
        fragment.* = .{
            .path = try std.fmt.allocPrint(allocator, "<generated {d}>", .{index + 1}),
            .source = submission.source,
            .module = submission.module,
        };
    }
    var failure: ?modules.Diagnostic = null;
    return graph.extend(allocator, fragments, &failure) catch |err| {
        if (diagnostic) |out| {
            if (failure) |problem| for (fragments, first..) |fragment, index| {
                if (fragment.path.ptr != problem.site.path.ptr) continue;
                const submission = submissions[index];
                out.* = .{
                    .record_type = submission.record_type,
                    .submission = index,
                    .diagnostic = switch (problem.reason) {
                        .syntax => |syntax| .{ .syntax = syntax },
                        else => .{ .resolution = .{ .unsupported_syntax = problem.site.span } },
                    },
                    .fragment_relative = true,
                    .generation_site = submission.generation_site,
                    .generation_site_in_entry = submission.site_in_entry,
                    .generation_source_start = if (submission.site_in_entry) 0 else metaprogram_start,
                };
                break;
            };
        }
        return err;
    };
}

fn attributeGraphDiagnostic(
    out: *?GeneratedDiagnostic,
    graph: modules.SourceGraph,
    input_file_count: usize,
    submissions: []const Submission,
    metaprogram_start: usize,
    diagnostic: interpreter.Diagnostic,
) void {
    const offset = diagnosticStart(diagnostic);
    var index: usize = 0;
    for (graph.source_files, 0..) |file, candidate| {
        if (file.source.start > offset) break;
        index = candidate;
    }
    const file = graph.source_files[index];
    if (index < input_file_count) {
        out.* = .{ .phase = .runtime, .file = index, .source_start = file.source.start, .diagnostic = diagnostic };
    } else if (index - input_file_count < submissions.len) {
        const submission = submissions[index - input_file_count];
        out.* = .{
            .record_type = submission.record_type,
            .submission = index - input_file_count,
            .source_start = file.source.start,
            .diagnostic = diagnostic,
            .generation_site = submission.generation_site,
            .generation_site_in_entry = submission.site_in_entry,
            .generation_source_start = if (submission.site_in_entry) 0 else metaprogram_start,
        };
    } else {
        out.* = .{ .phase = .runtime, .source_start = file.source.start, .diagnostic = diagnostic };
    }
}

fn dispatchTypeEvent(
    program: *const interpreter.Program,
    services: *const Services,
    callback: []const u8,
    id: TypeId,
    count: usize,
) !bool {
    return dispatch(program, services, callback, id, &.{
        .{ .integer = @backingInt(id) },
        .{ .integer = count },
    });
}

fn dispatch(
    program: *const interpreter.Program,
    services: *const Services,
    callback: []const u8,
    record_type: ?TypeId,
    arguments: []const Value,
) !bool {
    const span = program.procedureSpan(callback) orelse return false;
    const generation = services.generation.?;
    generation.record_type = record_type;
    runBuildProcedure(program, services, callback, arguments) catch |err| {
        if (err == error.LoopBudgetExceeded) {
            reportGenerationLimit(generation, .loop_iterations, span, false);
            return error.GenerationLimitExceeded;
        }
        if (err != error.OutOfMemory) {
            if (generation.diagnostic) |out| {
                if (out.* == null) {
                    const mapped = generation.remapSite(span);
                    out.* = .{
                        .phase = .metaprogram,
                        .record_type = record_type,
                        .source_start = if (mapped.mapped) 0 else generation.metaprogram_start,
                        .generation_site = mapped.span,
                        .generation_site_in_entry = mapped.mapped,
                        .generation_source_start = if (mapped.mapped) 0 else generation.metaprogram_start,
                        .diagnostic = .{ .type_check = .{
                            .span = mapped.span,
                            .kind = .callback_execution,
                            .execution_error = err,
                        } },
                    };
                }
            }
        }
        return err;
    };
    return true;
}

/// Metaprograms execute through the IR interpreter: the checked build program
/// is lowered per dispatch entry and run with the compiler services as host,
/// drawing on the shared compile-time loop budget. Lowering or execution
/// failures surface as callback-execution diagnostics at the dispatch site.
fn runBuildProcedure(
    program: *const interpreter.Program,
    services: *const Services,
    name: []const u8,
    arguments: []const Value,
) !void {
    const allocator = program.allocator;
    const module = try ir.lowerModule(allocator, program, name);
    defer module.deinit(allocator);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const result = ir_interpreter.run(&module, arguments, .{
        .frame_allocator = allocator,
        .value_allocator = arena.allocator(),
        .host = services.host(),
        .step_budget = services.generation.?.loop_budget,
    });
    if (result) |completed| {
        if (completed != .unit) return error.InvalidEventHandlerResult;
        return;
    } else |err| {
        if (err == error.StepBudgetExceeded) return error.LoopBudgetExceeded;
        return err;
    }
}

fn appendSubmissions(source: *std.ArrayList(u8), allocator: std.mem.Allocator, submissions: []const Submission) !void {
    for (submissions) |submission| {
        try source.appendSlice(allocator, submission.source);
        try source.append(allocator, '\n');
    }
}

fn attributeDiagnostic(
    diagnostic: ?*?GeneratedDiagnostic,
    problem: interpreter.Diagnostic,
    submissions: []const Submission,
    first: usize,
    generation_source_start: usize,
) void {
    const out = diagnostic orelse return;
    const position = diagnosticStart(problem);
    var start = first;
    for (submissions, 0..) |submission, index| {
        const end = start + submission.source.len + 1;
        if (position >= start and position < end) {
            out.* = .{
                .record_type = submission.record_type,
                .submission = index,
                .diagnostic = problem,
                .source_start = start,
                .generation_site = submission.generation_site,
                .generation_site_in_entry = submission.site_in_entry,
                .generation_source_start = if (submission.site_in_entry) 0 else generation_source_start,
            };
            return;
        }
        start = end;
    }
}

fn diagnosticStart(problem: interpreter.Diagnostic) usize {
    return switch (problem) {
        .syntax => |value| value.span.start,
        .resolution => |value| switch (value) {
            .unknown_name, .private_name, .unsupported_syntax => |span| span.start,
            .duplicate_name => |duplicate| duplicate.repeated.start,
        },
        .type_check => |value| value.span.start,
    };
}

fn isLoopBudgetFailure(problem: interpreter.Diagnostic) bool {
    return switch (problem) {
        .type_check => |failure| failure.execution_error != null and failure.execution_error.? == error.LoopBudgetExceeded,
        else => false,
    };
}

const ParsedSource = struct {
    tokens: Ast.TokenList,
    ast: Ast,
    root: Ast.NodeIndex,

    fn deinit(source: *ParsedSource, allocator: std.mem.Allocator) void {
        source.ast.deinit(allocator);
        source.tokens.deinit(allocator);
    }
};

fn parseSource(
    allocator: std.mem.Allocator,
    source: [:0]const u8,
    diagnostic: ?*?interpreter.Diagnostic,
) !ParsedSource {
    var tokens: Ast.TokenList = .empty;
    errdefer tokens.deinit(allocator);
    var lexer = Tokenizer.init(source);
    while (true) {
        const token = lexer.next();
        try tokens.append(allocator, token);
        if (token.tag == .eof) break;
    }
    var parser = Parser.init(allocator, source, tokens.slice());
    defer parser.deinit();
    const root = parser.parseProgram() catch |err| {
        if (diagnostic) |out| {
            if (parser.diagnostics.items.len != 0) out.* = .{ .syntax = parser.diagnostics.items[0] };
        }
        return err;
    };
    return .{ .tokens = tokens, .ast = parser.takeAst(), .root = root };
}

fn checkRecords(
    allocator: std.mem.Allocator,
    target: TargetLayout,
    source: [:0]const u8,
    filter_records: bool,
    diagnostic: ?*?interpreter.Diagnostic,
    loop_budget: *usize,
) !TypeTable {
    var parsed = try parseSource(allocator, source, diagnostic);
    defer parsed.tokens.deinit(allocator);
    // Computed layouts need the checker to bind and evaluate their expressions.
    if (needsLayoutEvaluation(&parsed.ast)) return interpreter.Program.checkLayouts(allocator, source, target, diagnostic, loop_budget);
    var forest = try Ast.Forest.single(allocator, parsed.ast);
    defer {
        var owned = forest;
        owned.deinit(allocator);
    }
    var selected: std.ArrayList(Ast.NodeId) = .empty;
    defer selected.deinit(allocator);
    for (forest.children(forest.root(0))) |declaration| {
        if (!filter_records or (forest.tag(declaration) == .named_decl and
            (forest.tag(forest.child(declaration)) == .struct_type or forest.tag(forest.child(declaration)) == .enum_type)))
            try selected.append(allocator, declaration);
    }
    if (selected.items.len == 0) return .{ .records = &.{}, .pointers = &.{} };
    var failure_node = forest.root(0);
    return records.checkWithDiagnostic(allocator, target, &forest, selected.items, &failure_node) catch |err| {
        if (diagnostic) |out| {
            if (err != error.OutOfMemory) out.* = .{ .type_check = .{
                .span = forest.span(failure_node),
                .kind = .invalid_record,
                .record_error = err,
            } };
        }
        return err;
    };
}

fn needsLayoutEvaluation(ast: *const Ast) bool {
    const tags = ast.nodes.items(.tag);
    const data = ast.nodes.items(.data);
    for (tags, 0..) |tag, index| {
        if (tag == .type_array and tags[data[index].node_and_node[0]] != .literal) return true;
        if (tag != .field) continue;
        const field_range = data[index].node_range;
        if (field_range.end - field_range.start != 1) continue;
        var annotation = ast.extra_data.items[field_range.start];
        while (true) {
            switch (tags[annotation]) {
                .call => return true,
                .type_optional, .type_error_union, .type_pointer, .type_many_pointer, .type_slice => annotation = data[annotation].node,
                else => break,
            }
        }
    }
    return false;
}

const host_signatures =
    \\record_type :: () -> u64 {}
    \\field_count :: (id: u64) -> u64 {}
    \\field_offset :: (id: u64, index: u64) -> u64 {}
    \\field_size :: (id: u64, index: u64) -> u64 {}
    \\field_type :: (id: u64, index: u64) -> u64 {}
    \\pointer_pointee :: (id: u64) -> u64 {}
    \\slice_element :: (id: u64) -> u64 {}
    \\enum_type :: (index: u64) -> u64 {}
    \\enum_size :: (id: u64) -> u64 {}
    \\enum_tag_type :: (id: u64) -> u64 {}
    \\enum_payload_offset :: (id: u64) -> u64 {}
    \\variant_count :: (id: u64) -> u64 {}
    \\variant_field_count :: (id: u64, variant: u64) -> u64 {}
    \\variant_field_offset :: (id: u64, variant: u64, index: u64) -> u64 {}
    \\variant_field_type :: (id: u64, variant: u64, index: u64) -> u64 {}
    \\type_name :: (id: u64) -> string {}
    \\type_module :: (id: u64) -> u64 {}
    \\module_import_name :: (from_module: u64, to_module: u64) -> ?string {}
    \\find_type :: (name: string) -> ?u64 {}
    \\type_size :: (id: u64) -> u64 {}
    \\type_alignment :: (id: u64) -> u64 {}
    \\wrapped_payload_type :: (id: u64) -> u64 {}
    \\wrapped_payload_offset :: (id: u64) -> u64 {}
    \\type_tag :: (id: u64) -> ?u64 {}
    \\failure_payload_type :: (id: u64) -> ?u64 {}
    \\is_integer_type :: (id: u64) -> bool {}
    \\is_float_type :: (id: u64) -> bool {}
    \\is_bool_type :: (id: u64) -> bool {}
    \\is_string_type :: (id: u64) -> bool {}
    \\is_record_type :: (id: u64) -> bool {}
    \\is_enum_type :: (id: u64) -> bool {}
    \\is_optional_type :: (id: u64) -> bool {}
    \\is_slice_type :: (id: u64) -> bool {}
    \\is_array_type :: (id: u64) -> bool {}
    \\is_signed_integer_type :: (id: u64) -> bool {}
    \\is_unsigned_integer_type :: (id: u64) -> bool {}
    \\is_pointer_type :: (id: u64) -> bool {}
    \\array_element :: (id: u64) -> u64 {}
    \\variant_field_name :: (id: u64, variant: u64, index: u64) -> string {}
    \\compile_error :: (message: string) -> void {}
    \\field_name :: (id: u64, index: u64) -> string {}
    \\variant_name :: (id: u64, variant: u64) -> string {}
;

const reflection_externals = [_][]const u8{
    "find_type",
    "record_type",
    "field_count",
    "field_offset",
    "field_size",
    "field_type",
    "pointer_pointee",
    "slice_element",
    "enum_type",
    "enum_size",
    "enum_tag_type",
    "enum_payload_offset",
    "variant_count",
    "variant_field_count",
    "variant_field_offset",
    "variant_field_type",
    "type_name",
    "type_module",
    "module_import_name",
    "type_size",
    "type_alignment",
    "wrapped_payload_type",
    "wrapped_payload_offset",
    "type_tag",
    "failure_payload_type",
    "is_integer_type",
    "is_float_type",
    "is_bool_type",
    "is_string_type",
    "is_record_type",
    "is_enum_type",
    "is_optional_type",
    "is_slice_type",
    "is_array_type",
    "is_signed_integer_type",
    "is_unsigned_integer_type",
    "is_pointer_type",
    "array_element",
    "variant_field_name",
    "compile_error",
    "field_name",
    "variant_name",
};

const Generation = struct {
    source: *std.ArrayList(u8),
    submissions: *std.ArrayList(Submission),
    allocator: std.mem.Allocator,
    /// Backing allocator for the compile_error message copy, which must
    /// outlive the generation arena (freed on the error path before the
    /// caller prints). Released via GeneratedDiagnostic.deinit.
    backing: std.mem.Allocator,
    record_type: ?TypeId = null,
    destination_module: usize = 0,
    limits: CompileLimits,
    diagnostic: ?*?GeneratedDiagnostic,
    loop_budget: *usize,
    metaprogram_start: usize = 0,
    generated_bytes: usize = 0,
    /// Build-program → entry-source offset chunks for inline extraction,
    /// used to remap generation sites into entry coordinates (F4).
    site_chunks: []const SiteChunk = &.{},

    const SiteChunk = struct { build_start: u32, entry_start: u32, len: u32 };

    pub const RemappedSite = struct { span: Ast.Span, mapped: bool };

    fn remapSite(self: *const Generation, span: Ast.Span) RemappedSite {
        for (self.site_chunks) |chunk| {
            if (span.start >= chunk.build_start and span.start < chunk.build_start + chunk.len) {
                const delta = @as(i64, chunk.entry_start) - @as(i64, chunk.build_start);
                return .{
                    .span = .{
                        .start = @intCast(@as(i64, span.start) + delta),
                        .end = @intCast(@as(i64, span.end) + delta),
                    },
                    .mapped = true,
                };
            }
        }
        return .{ .span = span, .mapped = false };
    }
};

/// Remap the primary span of a build-program diagnostic into entry
/// coordinates when it falls inside an extracted chunk.
fn remapDiagnostic(generation: *const Generation, diagnostic: interpreter.Diagnostic) struct { diagnostic: interpreter.Diagnostic, mapped: bool } {
    switch (diagnostic) {
        .syntax => |problem| {
            const r = generation.remapSite(problem.span);
            if (!r.mapped) return .{ .diagnostic = diagnostic, .mapped = false };
            var copy = problem;
            copy.span = r.span;
            return .{ .diagnostic = .{ .syntax = copy }, .mapped = true };
        },
        .type_check => |problem| {
            const r = generation.remapSite(problem.span);
            if (!r.mapped) return .{ .diagnostic = diagnostic, .mapped = false };
            var copy = problem;
            copy.span = r.span;
            return .{ .diagnostic = .{ .type_check = copy }, .mapped = true };
        },
        .resolution => |problem| {
            const span = switch (problem) {
                .unknown_name, .private_name, .unsupported_syntax => |s| s,
                .duplicate_name => |dup| dup.repeated,
            };
            const r = generation.remapSite(span);
            if (!r.mapped) return .{ .diagnostic = diagnostic, .mapped = false };
            const moved: interpreter.Diagnostic = switch (problem) {
                .unknown_name => .{ .resolution = .{ .unknown_name = r.span } },
                .private_name => .{ .resolution = .{ .private_name = r.span } },
                .unsupported_syntax => .{ .resolution = .{ .unsupported_syntax = r.span } },
                .duplicate_name => |dup| .{ .resolution = .{ .duplicate_name = .{ .first = generation.remapSite(dup.first).span, .repeated = r.span } } },
            };
            return .{ .diagnostic = moved, .mapped = true };
        },
    }
}

const Services = struct {
    tables: metadata.Tables,
    generation: ?*Generation = null,
    fallback: ?interpreter.Host = null,
    /// Graph modules for type_module/module_import_name (0 = standalone).
    modules: []const Ast.Module = &.{},

    fn host(self: *const Services) interpreter.Host {
        return .{ .context = self, .call = call };
    }

    fn call(context: *const anyopaque, name: []const u8, arguments: []const Value, call_span: ?Ast.Span) interpreter.RunError!?Value {
        const self: *const Services = @ptrCast(@alignCast(context));
        const operation = std.meta.stringToEnum(enum {
            record_type,
            field_count,
            field_offset,
            field_size,
            field_type,
            pointer_pointee,
            slice_element,
            emit_field,
            emit_source,
            enum_type,
            enum_size,
            enum_tag_type,
            enum_payload_offset,
            variant_count,
            variant_field_count,
            variant_field_offset,
            variant_field_type,
            type_name,
            type_module,
            module_import_name,
            find_type,
            type_size,
            type_alignment,
            wrapped_payload_type,
            wrapped_payload_offset,
            type_tag,
            failure_payload_type,
            is_integer_type,
            is_float_type,
            is_bool_type,
            is_string_type,
            is_record_type,
            is_enum_type,
            is_optional_type,
            is_slice_type,
            is_array_type,
            is_signed_integer_type,
            is_unsigned_integer_type,
            is_pointer_type,
            array_element,
            variant_field_name,
            compile_error,
            field_name,
            variant_name,
        }, name) orelse {
            const fallback = self.fallback orelse return null;
            return fallback.call(fallback.context, name, arguments, call_span);
        };
        const argument_count: usize = switch (operation) {
            .find_type => 1,
            .wrapped_payload_type, .wrapped_payload_offset, .type_tag, .failure_payload_type, .is_integer_type, .is_float_type, .is_bool_type, .is_string_type, .is_record_type, .is_enum_type, .is_optional_type, .is_slice_type, .is_array_type, .is_signed_integer_type, .is_unsigned_integer_type, .is_pointer_type, .array_element, .compile_error => 1,
            .record_type => 0,
            .field_count, .pointer_pointee, .slice_element, .emit_source, .enum_type, .enum_size, .enum_tag_type, .enum_payload_offset, .variant_count, .type_name, .type_module, .type_size, .type_alignment => 1,
            .module_import_name => 2,
            .variant_field_offset, .variant_field_type, .variant_field_name => 3,
            else => 2,
        };
        if (arguments.len != argument_count) return error.InvalidHostCall;
        if (operation == .find_type) {
            if (arguments[0] != .string) return error.InvalidHostCall;
            const found = self.tables.findNamedType(arguments[0].string) orelse return .absent;
            return .{ .integer = @backingInt(found) };
        }
        if (operation == .emit_source) {
            const generation = self.generation orelse return null;
            const generation_site = call_span orelse return error.InvalidHostCall;
            if (arguments[0] != .string) return error.InvalidHostCall;
            const bytes = arguments[0].string;
            if (std.mem.indexOfScalar(u8, bytes, 0) != null) return error.InvalidHostCall;
            if (generation.submissions.items.len >= generation.limits.submissions) {
                reportGenerationLimit(generation, .submissions, generation_site, false);
                return error.GenerationLimitExceeded;
            }
            try reserveGeneratedBytes(generation, bytes.len, generation_site);
            const copy = try generation.allocator.dupeSentinel(u8, bytes, 0);
            const mapped_site = generation.remapSite(generation_site);
            try generation.submissions.append(generation.allocator, .{
                .record_type = generation.record_type,
                .source = copy,
                .generation_site = mapped_site.span,
                .site_in_entry = mapped_site.mapped,
                .module = generation.destination_module,
            });
            return .unit;
        }
        if (operation == .compile_error) {
            const generation = self.generation orelse return null;
            const site = call_span orelse return error.InvalidHostCall;
            if (arguments[0] != .string) return error.InvalidHostCall;
            // The generation arena is freed on the error path before the
            // caller prints this diagnostic, so the message is owned by the
            // diagnostic itself (backing allocator; freed by
            // GeneratedDiagnostic.deinit after printing).
            const copy = try generation.backing.dupe(u8, arguments[0].string);
            const mapped = generation.remapSite(site);
            if (generation.diagnostic) |out| {
                out.* = .{
                    .phase = .metaprogram,
                    .record_type = generation.record_type,
                    .generation_site = mapped.span,
                    .generation_site_in_entry = mapped.mapped,
                    .generation_source_start = if (mapped.mapped) 0 else generation.metaprogram_start,
                    .compile_error_message = copy,
                    .diagnostic = .{ .type_check = .{
                        .span = mapped.span,
                        .kind = .callback_execution,
                        .execution_error = error.CompileError,
                    } },
                };
            }
            return error.CompileError;
        }
        if (operation == .record_type) {
            if (self.tables.record_count == 0) return error.InvalidHostCall;
            return .{ .integer = @backingInt(TypeId.record) };
        }
        for (arguments) |argument| if (argument != .integer) return error.InvalidHostCall;
        const id = std.math.cast(usize, arguments[0].integer) orelse return error.InvalidHostCall;
        const raw = std.math.cast(u32, id) orelse return error.InvalidHostCall;
        switch (operation) {
            .type_module => {
                if (raw <= @backingInt(TypeId.f64)) return .{ .integer = 0 };
                const descriptor = self.tables.lookup(@fromBackingInt(raw)) orelse return error.InvalidHostCall;
                return .{ .integer = descriptor.module };
            },
            .module_import_name => {
                const from = std.math.cast(usize, arguments[0].integer) orelse return error.InvalidHostCall;
                const to = std.math.cast(usize, arguments[1].integer) orelse return error.InvalidHostCall;
                if (from >= self.modules.len or to >= self.modules.len) return error.InvalidHostCall;
                if (from == to) return .{ .string = "" };
                for (self.modules[from].imports) |entry| {
                    if (entry.module == to) return .{ .string = entry.alias };
                }
                return .absent;
            },
            .is_signed_integer_type, .is_unsigned_integer_type => {
                const valid = raw <= @backingInt(TypeId.f64) or self.tables.lookup(@fromBackingInt(raw)) != null;
                if (!valid) return error.InvalidHostCall;
                const result = if (operation == .is_signed_integer_type)
                    raw >= @backingInt(TypeId.i8) and raw <= @backingInt(TypeId.i64)
                else
                    raw >= @backingInt(TypeId.u8) and raw <= @backingInt(TypeId.u64);
                return .{ .boolean = result };
            },
            .is_bool_type, .is_string_type, .is_record_type, .is_enum_type, .is_optional_type, .is_slice_type, .is_array_type, .is_pointer_type => {
                const ty: TypeId = @fromBackingInt(raw);
                const descriptor = self.tables.lookup(ty);
                if (descriptor == null and raw > @backingInt(TypeId.f64)) return error.InvalidHostCall;
                const result = switch (operation) {
                    .is_bool_type => ty == .boolean,
                    .is_string_type => ty == .string,
                    .is_record_type => descriptor != null and descriptor.?.kind == .record,
                    .is_enum_type => descriptor != null and descriptor.?.kind == .enumeration,
                    .is_optional_type => descriptor != null and descriptor.?.kind == .optional,
                    .is_slice_type => descriptor != null and descriptor.?.kind == .slice,
                    .is_array_type => descriptor != null and descriptor.?.kind == .array,
                    .is_pointer_type => descriptor != null and (descriptor.?.kind == .single_pointer or descriptor.?.kind == .many_pointer),
                    else => unreachable,
                };
                return .{ .boolean = result };
            },
            .is_integer_type, .is_float_type => {
                // Semantic kind predicates over host TypeIds, so handlers
                // never compare against backing-value magic numbers.
                // Primitive ids are always valid; other ids must resolve
                // in the descriptor tables (as for the other lookups).
                const valid = raw <= @backingInt(TypeId.f64) or self.tables.lookup(@fromBackingInt(raw)) != null;
                if (!valid) return error.InvalidHostCall;
                const result = if (operation == .is_integer_type)
                    raw >= @backingInt(TypeId.i8) and raw <= @backingInt(TypeId.u64)
                else
                    raw >= @backingInt(TypeId.f32) and raw <= @backingInt(TypeId.f64);
                return .{ .boolean = result };
            },
            .type_tag, .failure_payload_type => {
                const descriptor = self.tables.lookup(@fromBackingInt(raw)) orelse return error.InvalidHostCall;
                const related = if (operation == .type_tag)
                    descriptor.tagType()
                else if (descriptor.kind == .fallible)
                    descriptor.failure_type
                else
                    null;
                return if (related) |ty| .{ .integer = @backingInt(ty) } else .absent;
            },
            .wrapped_payload_type, .wrapped_payload_offset => {
                const descriptor = self.tables.lookup(@fromBackingInt(raw)) orelse return error.InvalidHostCall;
                if (descriptor.kind != .optional and descriptor.kind != .fallible) return error.InvalidHostCall;
                return .{ .integer = if (operation == .wrapped_payload_type)
                    @backingInt(descriptor.related_type)
                else
                    descriptor.payload_offset };
            },
            .type_name, .type_size, .type_alignment => {
                const descriptor = self.tables.lookup(@fromBackingInt(raw)) orelse return error.InvalidHostCall;
                return switch (operation) {
                    .type_name => .{ .string = descriptor.name.items(u8, self.tables.names) },
                    .type_size => .{ .integer = descriptor.size },
                    .type_alignment => .{ .integer = descriptor.alignment },
                    else => unreachable,
                };
            },
            else => {},
        }
        if (operation == .pointer_pointee) {
            const pointer = self.tables.lookup(@fromBackingInt(raw)) orelse return error.InvalidHostCall;
            if (pointer.kind != .single_pointer and pointer.kind != .many_pointer) return error.InvalidHostCall;
            return .{ .integer = @backingInt(pointer.related_type) };
        }
        if (operation == .slice_element) {
            const slice = self.tables.lookup(@fromBackingInt(raw)) orelse return error.InvalidHostCall;
            if (slice.kind != .slice) return error.InvalidHostCall;
            return .{ .integer = @backingInt(slice.related_type) };
        }
        if (operation == .array_element) {
            const array = self.tables.lookup(@fromBackingInt(raw)) orelse return error.InvalidHostCall;
            if (array.kind != .array) return error.InvalidHostCall;
            return .{ .integer = @backingInt(array.related_type) };
        }
        if (operation == .enum_type) {
            if (id >= self.tables.enum_count) return error.InvalidHostCall;
            return .{ .integer = @backingInt(records.enumId(id)) };
        }
        switch (operation) {
            .enum_size, .enum_tag_type, .enum_payload_offset, .variant_count, .variant_field_count, .variant_field_offset, .variant_field_type, .variant_name, .variant_field_name => {
                const descriptor = self.tables.lookup(@fromBackingInt(raw)) orelse return error.InvalidHostCall;
                if (descriptor.kind != .enumeration) return error.InvalidHostCall;
                switch (operation) {
                    .enum_size => return .{ .integer = descriptor.size },
                    .enum_tag_type => return .{ .integer = @backingInt(descriptor.related_type) },
                    .enum_payload_offset => return .{ .integer = descriptor.payload_offset },
                    .variant_count => return .{ .integer = descriptor.members.count },
                    else => {},
                }
                const variant = std.math.cast(usize, arguments[1].integer) orelse return error.InvalidHostCall;
                if (variant >= descriptor.members.count) return error.InvalidHostCall;
                const variants = descriptor.members.items(metadata.Variant, self.tables.variants);
                if (operation == .variant_name) return .{ .string = variants[variant].name.items(u8, self.tables.names) };
                const fields = variants[variant].fields.items(metadata.Field, self.tables.fields);
                if (operation == .variant_field_count) return .{ .integer = fields.len };
                const index = std.math.cast(usize, arguments[2].integer) orelse return error.InvalidHostCall;
                if (index >= fields.len) return error.InvalidHostCall;
                if (operation == .variant_field_name) return .{ .string = fields[index].name.items(u8, self.tables.names) };
                return .{ .integer = if (operation == .variant_field_offset) fields[index].offset else @backingInt(fields[index].type_id) };
            },
            else => {},
        }
        const descriptor = self.tables.lookup(@fromBackingInt(raw)) orelse return error.InvalidHostCall;
        if (descriptor.kind != .record) return error.InvalidHostCall;
        if (operation == .field_count) return .{ .integer = descriptor.members.count };
        const index = std.math.cast(usize, arguments[1].integer) orelse return error.InvalidHostCall;
        if (index >= descriptor.members.count) return error.InvalidHostCall;
        const field = descriptor.members.items(metadata.Field, self.tables.fields)[index];
        return switch (operation) {
            else => unreachable,
            .field_offset => .{ .integer = field.offset },
            .field_size => .{ .integer = field.size },
            .field_type => .{ .integer = @backingInt(field.type_id) },
            .field_name => .{ .string = field.name.items(u8, self.tables.names) },
            .emit_field => blk: {
                const generation = self.generation orelse return null;
                const generation_site = call_span orelse return error.InvalidHostCall;
                const out = try std.fmt.allocPrint(generation.allocator, " + field_size({d}, {d})", .{
                    id, index,
                });
                try reserveGeneratedBytes(generation, out.len, generation_site);
                try generation.source.appendSlice(generation.allocator, out);
                break :blk .unit;
            },
        };
    }
};

fn reportGenerationLimit(generation: *Generation, limit: GenerationLimit, span: Ast.Span, span_in_entry: bool) void {
    const out = generation.diagnostic orelse return;
    const mapped: Generation.RemappedSite = if (span_in_entry)
        .{ .span = span, .mapped = true }
    else
        generation.remapSite(span);
    out.* = .{
        .phase = .metaprogram,
        .record_type = generation.record_type,
        .submission = if (generation.submissions.items.len == 0) null else generation.submissions.items.len - 1,
        .generation_site = mapped.span,
        .generation_site_in_entry = mapped.mapped,
        .generation_source_start = if (mapped.mapped) 0 else generation.metaprogram_start,
        .limit_exceeded = limit,
        .diagnostic = .{ .type_check = .{
            .span = mapped.span,
            .kind = .callback_execution,
            .execution_error = error.GenerationLimitExceeded,
        } },
    };
}

fn reserveGeneratedBytes(generation: *Generation, amount: usize, span: Ast.Span) !void {
    if (amount > generation.limits.generated_bytes or
        generation.generated_bytes > generation.limits.generated_bytes - amount)
    {
        reportGenerationLimit(generation, .generated_bytes, span, false);
        return error.GenerationLimitExceeded;
    }
    generation.generated_bytes += amount;
}

test "type-checked Player drives Kō code generation and runtime reflection" {
    var image = try compile(
        std.testing.allocator,
        "Player :: struct { level: u8, score: u64 }",
        \\type_decl_checked :: (id: u64, count: u64) {
        \\    for index in 0..count {
        \\        if field_size(id, index) > 1 { emit_field(id, index); }
        \\    }
        \\}
    ,
        \\main :: () -> u64 {
        \\    id := record_type();
        \\    total: u64 = 0;
        \\    for index in 0..field_count(id) {
        \\        total += field_offset(id, index) + field_size(id, index);
        \\    }
        \\    player := Player { level: 1, score: 1 };
        \\    player.score += 1;
        \\    return total + generated_field_bytes() + player.score;
        \\}
        ,
    );
    defer image.deinit();
    const Player = extern struct { level: u8, score: u64 };
    try std.testing.expectEqualStrings("Player", image.descriptors[0].name);
    try std.testing.expectEqual(@sizeOf(Player), image.descriptors[0].size);
    try std.testing.expectEqual(@alignOf(Player), image.descriptors[0].alignment);
    try std.testing.expectEqualDeep(@as([]const Field, &.{
        .{ .name = "level", .offset = @offsetOf(Player, "level"), .size = 1, .type_id = .u8 },
        .{ .name = "score", .offset = @offsetOf(Player, "score"), .size = 8, .type_id = .u64 },
    }), image.descriptors[0].fields);
    try std.testing.expectEqual(
        Value{ .integer = @offsetOf(Player, "score") + @sizeOf(u8) + 2 * @sizeOf(u64) + 2 },
        try image.run(),
    );
}

test "runtime reflection image returns aggregate values in the caller arena" {
    var image = try compile(
        std.testing.allocator,
        "Player :: struct { score: u64 }",
        "",
        "main :: () -> Player { return Player { score: 42 }; }",
    );
    defer image.deinit();

    var result_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer result_arena.deinit();
    const result = try image.runInArena(&result_arena);
    try std.testing.expect(result == .record);
    try std.testing.expectEqual(@as(i64, 42), result.record.fields[0].integer);
}

test "build-time and runtime reflection both use the selected layout" {
    const metaprogram =
        \\type_decl_checked :: (id: u64, count: u64) {
        \\    if count == 2 && field_offset(id, 1) == 4 { emit_field(id, 1); }
        \\}
    ;
    const runtime =
        \\main :: () -> u64 { return field_offset(record_type(), 1) + generated_field_bytes(); }
    ;
    const layouts = [_]TargetLayout{
        .{ .integer_alignments = .{ 1, 2, 4, 4 } },
        .{ .integer_alignments = .{ 1, 2, 4, 8 } },
    };
    for (layouts, [_]usize{ 12, 16 }, [_]i128{ 12, 8 }) |target, size, result| {
        var image = try compileForTarget(std.testing.allocator, target, "Player :: struct { level: u8, score: u64 }", metaprogram, runtime);
        defer image.deinit();
        try std.testing.expectEqual(size, image.descriptors[0].size);
        try std.testing.expectEqual(size - 8, image.descriptors[0].fields[1].offset);
        try std.testing.expectEqual(Value{ .integer = result }, try image.run());
    }
    try std.testing.expectError(error.InvalidTargetLayout, compileForTarget(
        std.testing.allocator,
        .{ .integer_alignments = .{ 1, 2, 4, 3 } },
        "",
        "",
        "",
    ));
}

test "nested record descriptors resolve forward fields and dispatch each checked declaration" {
    var image = try compileForTarget(
        std.testing.allocator,
        .{ .integer_alignments = .{ 1, 2, 4, 8 } },
        \\Player :: struct { active: bool, stats: Stats }
        \\Stats :: struct { score: u64, level: u8 }
    ,
        \\type_decl_checked :: (id: u64, count: u64) {
        \\    if count == 2 { emit_field(id, 0); }
        \\}
    ,
        \\main :: () -> u64 {
        \\    player := record_type();
        \\    stats := field_type(player, 1);
        \\    return field_offset(player, 1) + field_size(player, 1) + field_offset(stats, 1) + generated_field_bytes();
        \\}
        ,
    );
    defer image.deinit();
    try std.testing.expectEqual(@as(usize, 2), image.descriptors.len);
    try std.testing.expectEqualStrings("Stats", image.descriptors[1].name);
    try std.testing.expectEqual(recordId(1), image.descriptors[0].fields[1].type_id);
    try std.testing.expectEqual(@as(usize, 24), image.descriptors[0].size);
    try std.testing.expectEqual(Value{ .integer = 41 }, try image.run());
}

test "record layout rejects recursive values and unknown field types" {
    const cases = [_]struct { source: [:0]const u8, failure: anyerror }{
        .{ .source = "A :: struct { field: B } B :: struct { field: A }", .failure = error.RecursiveRecordLayout },
        .{ .source = "A :: struct { field: Missing }", .failure = error.UnknownFieldType },
        .{ .source = "A :: struct { field: *Missing }", .failure = error.UnknownFieldType },
        .{ .source = "A :: struct {} A :: struct {}", .failure = error.DuplicateRecord },
    };
    for (cases) |case| {
        try std.testing.expectError(case.failure, compile(std.testing.allocator, case.source, "", ""));
    }
}

test "recursive pointer fields preserve identity and use target pointer layout" {
    var image = try compileForTarget(
        std.testing.allocator,
        .{ .integer_alignments = .{ 1, 2, 4, 8 }, .pointer_size = 4, .pointer_alignment = 4 },
        "Link :: struct { count: u8, next: *Link, prev: *Link, links: [*many]Link, indirect: **Link }",
        \\type_decl_checked :: (id: u64, count: u64) {
        \\    if count == 5 && pointer_pointee(field_type(id, 1)) == id { emit_field(id, 1); }
        \\}
    ,
        \\main :: () -> u64 {
        \\    link := record_type();
        \\    return field_offset(link, 4) + generated_field_bytes();
        \\}
        ,
    );
    defer image.deinit();
    const fields = image.descriptors[0].fields;
    try std.testing.expectEqual(@as(usize, 20), image.descriptors[0].size);
    try std.testing.expectEqual(@as(usize, 4), image.descriptors[0].alignment);
    try std.testing.expectEqual(fields[1].type_id, fields[2].type_id);
    try std.testing.expectEqual(Pointer{ .kind = .single, .pointee = .record }, image.pointer(fields[1].type_id).?);
    try std.testing.expectEqual(Pointer{ .kind = .many, .pointee = .record }, image.pointer(fields[3].type_id).?);
    try std.testing.expectEqual(fields[1].type_id, image.pointer(fields[4].type_id).?.pointee);
    try std.testing.expectEqual(Value{ .integer = 20 }, try image.run());
}

test "build-time source submissions are resolved with ordinary declarations" {
    var image = try compile(
        std.testing.allocator,
        "Player :: struct { score: u64 }",
        \\raw_source :: "#player_score :: (p: Player) -> !u64 {\n    if p.score == 0 { return fail(\"no score\"); }\n    return p.score + adjustment;\n}#";
        \\score_source :: raw_source[1..raw_source.len - 1];
        \\submit :: (source: string) { source |> emit_source; }
        \\type_decl_checked :: (id: u64, count: u64) {
        \\    if count == 1 {
        \\        submit(score_source);
        \\        defer submit("adjustment :: 2;");
        \\    }
        \\}
    ,
        "main :: () -> u64 { return player_score(Player { score: 40 }) or 0; }",
    );
    defer image.deinit();
    try std.testing.expectEqual(Value{ .integer = 42 }, try image.run());
}

test "a generated type error identifies its compiler message and submission" {
    var diagnostic: ?GeneratedDiagnostic = null;
    const metaprogram =
        \\type_decl_checked :: (id: u64, count: u64) {
        \\    if count == 1 { emit_source("adjustment :: 2;"); }
        \\    else { emit_source("bad :: () -> u64 { return true; }"); }
        \\}
    ;
    try std.testing.expectError(error.SemanticError, compileWithDiagnostic(
        std.testing.allocator,
        .native,
        "Player :: struct { score: u64 } Stats :: struct {}",
        metaprogram,
        "main :: () -> u64 { return adjustment; }",
        &diagnostic,
    ));
    try std.testing.expectEqual(recordId(1), diagnostic.?.record_type);
    try std.testing.expectEqual(@as(usize, 1), diagnostic.?.submission);
    try std.testing.expectEqual(.type_mismatch, diagnostic.?.diagnostic.type_check.kind);
    const site = diagnostic.?.generation_site.?;
    const relative_start = site.start - diagnostic.?.generation_source_start;
    const relative_end = site.end - diagnostic.?.generation_source_start;
    try std.testing.expect(std.mem.startsWith(u8, metaprogram[relative_start..relative_end], "emit_source("));
}

test "generated records receive checked-declaration messages in later waves" {
    var image = try compile(
        std.testing.allocator,
        "Seed :: struct {}",
        \\type_decl_checked :: (id: u64, count: u64) {
        \\    if count == 0 {
        \\        emit_source("Pair :: struct { first: Word, second: u64 }");
        \\        emit_source("Word :: struct { value: u64 }");
        \\    } else if count == 2 {
        \\        emit_source("sum :: (p: Pair) -> u64 { return p.first.value + p.second; }");
        \\    } else {
        \\        emit_field(id, 0);
        \\    }
        \\}
    ,
        \\main :: () -> u64 {
        \\    return sum(Pair { first: Word { value: 20 }, second: 14 }) + generated_field_bytes();
        \\}
        ,
    );
    defer image.deinit();
    try std.testing.expectEqual(@as(usize, 3), image.descriptors.len);
    try std.testing.expectEqualStrings("Pair", image.descriptors[1].name);
    try std.testing.expectEqual(recordId(2), image.descriptors[1].fields[0].type_id);
    try std.testing.expectEqual(Value{ .integer = 42 }, try image.run());
}

test "compile limits stop submitted source and report its emitting call" {
    const metaprogram =
        \\type_decl_checked :: (id: u64, count: u64) {
        \\    emit_source("Added :: struct {}");
        \\}
    ;
    var diagnostic: ?GeneratedDiagnostic = null;
    try std.testing.expectError(error.GenerationLimitExceeded, compileWithLimitsAndDiagnostic(
        std.testing.allocator,
        .native,
        "Seed :: struct {}",
        metaprogram,
        "main :: () {}",
        .{ .submissions = 0 },
        &diagnostic,
    ));
    try std.testing.expectEqual(GenerationLimit.submissions, diagnostic.?.limit_exceeded.?);
    const site = diagnostic.?.generation_site.?;
    const start = site.start - diagnostic.?.generation_source_start;
    const end = site.end - diagnostic.?.generation_source_start;
    try std.testing.expect(std.mem.startsWith(u8, metaprogram[start..end], "emit_source("));
}

test "compile limits stop generated bytes before storing the fragment" {
    var diagnostic: ?GeneratedDiagnostic = null;
    try std.testing.expectError(error.GenerationLimitExceeded, compileWithLimitsAndDiagnostic(
        std.testing.allocator,
        .native,
        "Seed :: struct {}",
        \\type_decl_checked :: (id: u64, count: u64) { emit_source("Added :: struct {}"); }
    ,
        "main :: () {}",
        .{ .generated_bytes = 0 },
        &diagnostic,
    ));
    try std.testing.expectEqual(GenerationLimit.generated_bytes, diagnostic.?.limit_exceeded.?);
}

test "compile limits stop generation when another wave is required" {
    var diagnostic: ?GeneratedDiagnostic = null;
    try std.testing.expectError(error.GenerationLimitExceeded, compileWithLimitsAndDiagnostic(
        std.testing.allocator,
        .native,
        "Seed :: struct {}",
        \\type_decl_checked :: (id: u64, count: u64) { if count == 0 { emit_source("Added :: struct {}"); } }
    ,
        "main :: () {}",
        .{ .generation_waves = 1 },
        &diagnostic,
    ));
    try std.testing.expectEqual(GenerationLimit.generation_waves, diagnostic.?.limit_exceeded.?);
}

test "compile time loop budget is shared across generated type waves" {
    var diagnostic: ?GeneratedDiagnostic = null;
    try std.testing.expectError(error.GenerationLimitExceeded, compileWithLimitsAndDiagnostic(
        std.testing.allocator,
        .native,
        "Seed :: struct {}",
        \\type_decl_checked :: (id: u64, count: u64) {
        \\    for index in 0..2 {}
        \\    if type_name(id) == "Seed" { emit_source("Added :: struct {}"); }
        \\}
    ,
        "main :: () {}",
        .{ .loop_iterations = 3 },
        &diagnostic,
    ));
    try std.testing.expectEqual(GenerationLimit.loop_iterations, diagnostic.?.limit_exceeded.?);
}

test "compile time constant exhaustion is reported as a loop limit" {
    var diagnostic: ?GeneratedDiagnostic = null;
    try std.testing.expectError(error.GenerationLimitExceeded, compileWithLimitsAndDiagnostic(
        std.testing.allocator,
        .native,
        "Seed :: struct {}",
        \\spend :: () -> u64 { for index in 0..2 {} return 1; }
        \\answer :: spend();
        \\type_decl_checked :: (id: u64, count: u64) {}
    ,
        "main :: () {}",
        .{ .loop_iterations = 1 },
        &diagnostic,
    ));
    try std.testing.expectEqual(GenerationLimit.loop_iterations, diagnostic.?.limit_exceeded.?);
    try std.testing.expectEqual(.metaprogram, diagnostic.?.phase);
}

test "a duplicate emitted in a later wave identifies its submitting record" {
    var diagnostic: ?GeneratedDiagnostic = null;
    try std.testing.expectError(error.DuplicateRecord, compileWithDiagnostic(
        std.testing.allocator,
        .native,
        "Seed :: struct {}",
        \\type_decl_checked :: (id: u64, count: u64) {
        \\    emit_source("Repeat :: struct { value: u64 }");
        \\}
    ,
        "main :: () {}",
        &diagnostic,
    ));
    try std.testing.expectEqual(recordId(1), diagnostic.?.record_type);
    try std.testing.expectEqual(@as(usize, 1), diagnostic.?.submission);
    try std.testing.expectEqual(error.DuplicateRecord, diagnostic.?.diagnostic.type_check.record_error.?);
}

test "both compilation phases can evaluate constants against target reflection data" {
    var image = try compileForTarget(
        std.testing.allocator,
        .{ .integer_alignments = .{ 1, 2, 4, 4 } },
        "Player :: struct { level: u8, score: u64 }",
        \\score_offset :: field_offset(record_type(), 1);
        \\type_decl_checked :: (id: u64, count: u64) {
        \\    if id == record_type() && score_offset == 4 { emit_source("Bonus :: struct { points: u64 }"); }
        \\}
    ,
        \\bonus_type :: record_type() + 1;
        \\bonus_size :: field_size(bonus_type, 0);
        \\main :: () -> u64 { return bonus_size + 34; }
        ,
    );
    defer image.deinit();
    try std.testing.expectEqualStrings("Bonus", image.descriptors[1].name);
    try std.testing.expectEqual(Value{ .integer = 42 }, try image.run());
}

test "constant evaluation cannot submit declarations" {
    try std.testing.expectError(error.SemanticError, compile(
        std.testing.allocator,
        "Player :: struct {}",
        \\try_emit :: () -> u64 {
        \\    emit_source("leaked :: 1;");
        \\    return 1;
        \\}
        \\value :: try_emit();
        \\type_decl_checked :: (id: u64, count: u64) {}
    ,
        "main :: () {}",
    ));
}

test "target enum layout drives generation and runtime reflection" {
    var image = try compileForTarget(
        std.testing.allocator,
        .{ .integer_alignments = .{ 1, 2, 4, 8 } },
        \\Packet :: struct { header: u8, body: Reading }
        \\Reading :: enum { Missing, Present(ok: bool, score: u64) }
    ,
        \\type_decl_checked :: (id: u64, count: u64) {}
        \\enum_decl_checked :: (id: u64, count: u64) {
        \\    if count == 2 && enum_payload_offset(id) == 8 && variant_field_offset(id, 1, 1) == 8 {
        \\        emit_source("score :: (p: Packet) -> u64 { return match p.body { .Missing => 0, .Present(_, n) => n }; }");
        \\    }
        \\}
    ,
        \\body_type :: field_type(record_type(), 1);
        \\body_size :: enum_size(body_type);
        \\main :: () -> u64 {
        \\    p := Packet { header: 1, body: .Present(true, 10) };
        \\    return score(p) + body_size + field_offset(record_type(), 1);
        \\}
        ,
    );
    defer image.deinit();
    const reading = image.enums[0];
    try std.testing.expectEqual(TypeId.u8, reading.tag_type);
    try std.testing.expectEqual(@as(usize, 8), reading.payload_offset);
    try std.testing.expectEqual(@as(usize, 24), reading.size);
    try std.testing.expectEqual(@as(usize, 32), image.descriptors[0].size);
    try std.testing.expectEqual(Value{ .integer = 42 }, try image.run());

    try std.testing.expectError(error.RecursiveRecordLayout, compile(
        std.testing.allocator,
        "Packet :: struct { body: Reading } Reading :: enum { Loop(packet: Packet) }",
        "",
        "",
    ));
}

test "slice layout and element identity are available during generation and execution" {
    var image = try compileForTarget(
        std.testing.allocator,
        .{ .integer_alignments = .{ 1, 2, 4, 8 }, .pointer_size = 4, .pointer_alignment = 4 },
        "Packet :: struct { tag: u8, body: []u8 }",
        \\type_decl_checked :: (id: u64, count: u64) {
        \\    if count == 2 && field_size(id, 1) == 8 && slice_element(field_type(id, 1)) == field_type(id, 0) {
        \\        emit_source("first :: (p: Packet) -> u8 { return p.body[0]; }");
        \\    }
        \\}
    ,
        \\main :: () -> u8 { return first(Packet { tag: 0, body: "*" }); }
        ,
    );
    defer image.deinit();
    try std.testing.expectEqual(@as(usize, 4), image.descriptors[0].fields[1].offset);
    try std.testing.expectEqual(@as(usize, 12), image.descriptors[0].size);
    try std.testing.expectEqual(Value{ .integer = 42 }, try image.run());
}

test "fixed arrays expose target layout and element count during generation" {
    var image = try compileForTarget(
        std.testing.allocator,
        .{ .integer_alignments = .{ 1, 2, 4, 4 }, .pointer_size = 4, .pointer_alignment = 4 },
        \\Count :: base_count() + 1;
        \\base_count :: () -> u64 { return 2; }
        \\Packet :: struct { tag: u8, body: [Count]u64 }
    ,
        \\type_decl_checked :: (id: u64, count: u64) {
        \\    if count == 2 && type_size(field_type(id, 1)) == 24 {
        \\        emit_source("first :: (p: Packet) -> u64 { return p.body[0]; }");
        \\    }
        \\}
    ,
        \\main :: () -> u64 { return first(Packet { tag: 0, body: [42, 0, 0] }); }
        ,
    );
    defer image.deinit();
    const body = image.descriptors[0].fields[1];
    const array = image.tables.lookup(body.type_id).?;
    try std.testing.expectEqual(@as(usize, 4), body.offset);
    try std.testing.expectEqual(metadata.Kind.array, array.kind);
    try std.testing.expectEqual(TypeId.u64, array.related_type);
    try std.testing.expectEqual(@as(u32, 3), array.element_count);
    try std.testing.expectEqual(Value{ .integer = 42 }, try image.run());
}

test "build-time code can reflect float layout independently of integer alignment" {
    var image = try compileForTarget(
        std.testing.allocator,
        .{ .integer_alignments = .{ 1, 2, 4, 8 }, .float_alignments = .{ 4, 4 } },
        "Stats :: struct { kind: u8, score: f64, count: u64 }",
        \\type_decl_checked :: (id: u64, count: u64) {
        \\    if count == 3 && field_offset(id, 1) == 4 && field_offset(id, 2) == 16 {
        \\        emit_source("finish :: (s: Stats) -> f64 { return s.score + 2; }");
        \\    }
        \\}
    ,
        \\main :: () -> f64 { return finish(Stats { kind: 1, score: 40.0, count: 1 }); }
        ,
    );
    defer image.deinit();
    try std.testing.expectEqual(TypeId.f64, image.descriptors[0].fields[1].type_id);
    try std.testing.expectEqual(Value{ .float = 42 }, try image.run());
}

test "wrapped fields expose their payload type and target layout" {
    var image = try compileForTarget(
        std.testing.allocator,
        .{ .integer_alignments = .{ 1, 2, 4, 8 }, .pointer_size = 4, .pointer_alignment = 4 },
        "Packet :: struct { score: !?u64 }",
        \\type_decl_checked :: (id: u64, count: u64) {
        \\    wrapper := field_type(id, 0);
        \\    if type_tag(wrapper) |tag| {
        \\        if type_name(tag) == "u8" && wrapped_payload_offset(wrapper) == 8 {
        \\            emit_source("read :: (packet: Packet) -> u64 { score := packet.score or return 0; if score |value| { return value; } return 1; }");
        \\        }
        \\    }
        \\}
    ,
        \\main :: () -> u64 {
        \\    wrapper := field_type(record_type(), 0);
        \\    if failure_payload_type(wrapped_payload_type(wrapper)) |unexpected| { return 1; }
        \\    if failure_payload_type(wrapper) |error_type| {
        \\        if type_name(error_type) == "string" { return read(Packet { score: 42 }); }
        \\    }
        \\    return 0;
        \\}
        ,
    );
    defer image.deinit();
    const fallible = image.tables.lookup(image.descriptors[0].fields[0].type_id).?;
    try std.testing.expectEqual(metadata.Kind.fallible, fallible.kind);
    try std.testing.expectEqual(TypeId.u8, fallible.tagType().?);
    try std.testing.expectEqual(TypeId.string, fallible.failure_type);
    try std.testing.expectEqual(@as(u64, 24), fallible.size);
    const optional = image.tables.lookup(fallible.related_type).?;
    try std.testing.expectEqual(metadata.Kind.optional, optional.kind);
    try std.testing.expectEqual(TypeId.u8, optional.tagType().?);
    try std.testing.expectEqual(TypeId.u64, optional.related_type);
    try std.testing.expectEqual(Value{ .integer = 42 }, try image.run());
}

test "enum-only compilation dispatches enum events and runs the generated code" {
    var image = try compile(
        std.testing.allocator,
        "Status :: enum { Ready, Count(value: u8) }",
        \\enum_decl_checked :: (id: u64, count: u64) {
        \\    if find_type("Status") |actual| {
        \\        if actual == id && variant_name(id, 1) == "Count" {
        \\            emit_source("read :: (status: Status) -> u8 { return match status { .Ready => 0, .Count(n) => n }; }");
        \\        }
        \\    }
        \\}
    ,
        \\main :: () -> u8 {
        \\    if find_type("Missing") |id| { return 1; }
        \\    if find_type("u8") |id| { if type_size(id) == 1 { return read(.Count(42)); } }
        \\    return 0;
        \\}
        ,
    );
    defer image.deinit();
    try std.testing.expectEqual(@as(usize, 0), image.descriptors.len);
    try std.testing.expectEqual(null, image.tables.lookup(.record));
    try std.testing.expectEqual(TypeId.string, image.tables.findNamedType("string").?);
    try std.testing.expectEqual(records.enumId(0), image.tables.findNamedType("Status").?);
    try std.testing.expectEqual(Value{ .integer = 42 }, try image.run());
}

test "compile diagnostics identify the original metaprogram and runtime inputs" {
    const handler = "type_decl_checked :: (id: u64, count: u64) {}";
    const invalid_handler = "type_decl_checked :: (id: u64, count: u64) { missing(); }";
    const invalid_runtime = "main :: () -> u64 { return missing(); }";
    for ([_][]const u8{ invalid_handler, invalid_runtime }, 0..) |source, index| {
        var diagnostic: ?GeneratedDiagnostic = null;
        try std.testing.expectError(error.SemanticError, compileWithDiagnostic(
            std.testing.allocator,
            .native,
            "Seed :: struct {}",
            if (index == 0) source else handler,
            if (index == 1) source else "main :: () {}",
            &diagnostic,
        ));
        const failure = diagnostic.?;
        const phase: @FieldType(GeneratedDiagnostic, "phase") = if (index == 0) .metaprogram else .runtime;
        try std.testing.expectEqual(phase, failure.phase);
        try std.testing.expectEqual(null, failure.submission);
        const span = failure.diagnostic.resolution.unknown_name;
        try std.testing.expectEqualStrings("missing", source[span.start - failure.source_start .. span.end - failure.source_start]);
    }
}

test "callback failures identify the checked type and handler declaration" {
    const handler =
        \\enum_decl_checked :: (id: u64, count: u64) {
        \\    variant_name(id, count);
        \\}
    ;
    var diagnostic: ?GeneratedDiagnostic = null;
    try std.testing.expectError(error.InvalidHostCall, compileWithDiagnostic(
        std.testing.allocator,
        .native,
        "Status :: enum { Ready }",
        handler,
        "main :: () {}",
        &diagnostic,
    ));
    const failure = diagnostic.?;
    try std.testing.expectEqual(.metaprogram, failure.phase);
    try std.testing.expectEqual(records.enumId(0), failure.record_type);
    try std.testing.expectEqual(null, failure.submission);
    const problem = failure.diagnostic.type_check;
    try std.testing.expectEqual(.callback_execution, problem.kind);
    try std.testing.expectEqual(error.InvalidHostCall, problem.execution_error.?);
    try std.testing.expectEqualStrings(handler, handler[problem.span.start - failure.source_start .. problem.span.end - failure.source_start]);
}

test "generated submissions cannot complete each other's syntax" {
    const fragment = "answer ::";
    var diagnostic: ?GeneratedDiagnostic = null;
    try std.testing.expectError(error.UnexpectedToken, compileWithDiagnostic(
        std.testing.allocator,
        .native,
        "Seed :: struct {}",
        \\type_decl_checked :: (id: u64, count: u64) {
        \\    emit_source("answer ::");
        \\    emit_source("42;");
        \\}
    ,
        "main :: () -> u64 { return answer; }",
        &diagnostic,
    ));
    const failure = diagnostic.?;
    try std.testing.expectEqual(TypeId.record, failure.record_type);
    try std.testing.expectEqual(@as(usize, 0), failure.submission);
    try std.testing.expect(failure.fragment_relative);
    try std.testing.expectEqual(@as(u32, fragment.len), failure.diagnostic.syntax.span.start);
}

test "flat metadata is usable after the compiler image is released" {
    var copied = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer copied.deinit();
    const allocator = copied.allocator();
    const tables = blk: {
        var image = try compileForTarget(
            std.testing.allocator,
            .{ .integer_alignments = .{ 1, 2, 4, 8 }, .pointer_size = 4, .pointer_alignment = 4 },
            "Packet :: struct { state: State, body: []u8 } State :: enum { Empty, Full(score: u64) }",
            \\type_decl_checked :: (id: u64, count: u64) {}
            \\enum_decl_checked :: (id: u64, count: u64) {
            \\    if type_name(id) == "State" && variant_name(id, 1) == "Full" {
            \\        emit_source("score :: () -> u64 { return 42; }");
            \\    }
            \\}
        ,
            \\main :: () -> u64 {
            \\    if field_name(record_type(), 1) == "body" { return score(); }
            \\    return 0;
            \\}
            ,
        );
        defer image.deinit();
        try std.testing.expectEqual(Value{ .integer = 42 }, try image.run());
        var result = image.tables;
        result.types = try allocator.dupe(metadata.Type, result.types);
        result.fields = try allocator.dupe(metadata.Field, result.fields);
        result.variants = try allocator.dupe(metadata.Variant, result.variants);
        result.names = try allocator.dupe(u8, result.names);
        break :blk result;
    };
    const packet = tables.lookup(.record).?;
    const fields = packet.members.items(metadata.Field, tables.fields);
    try std.testing.expectEqualStrings("Packet", packet.name.items(u8, tables.names));
    try std.testing.expectEqual(records.enumId(0), fields[0].type_id);
    try std.testing.expectEqual(@as(u64, 8), tables.lookup(fields[1].type_id).?.size);
    const state = tables.lookup(fields[0].type_id).?;
    const variant = state.members.items(metadata.Variant, tables.variants)[1];
    try std.testing.expectEqualStrings("Full", variant.name.items(u8, tables.names));
    try std.testing.expectEqual(TypeId.u64, variant.fields.items(metadata.Field, tables.fields)[0].type_id);
    try std.testing.expectEqual(null, tables.lookup(records.enumId(1)));
}

test "build runs before events and may submit the first record" {
    var image = try compile(
        std.testing.allocator,
        "",
        \\build :: () { emit_source("Player :: struct { score: u64 }"); }
        \\type_decl_checked :: (id: u64, count: u64) {
        \\    if type_name(id) == "Player" && count == 1 {
        \\        emit_source("score :: () -> u64 { return 42; }");
        \\    }
        \\}
    ,
        "main :: () -> u64 { return score(); }",
    );
    defer image.deinit();
    try std.testing.expectEqual(Value{ .integer = 42 }, try image.run());
}

test "computed fields have the same layout and reflection as written optional fields" {
    var image = try compile(
        std.testing.allocator,
        \\Player :: struct { level: u8, score: ScoreType() }
        \\Written :: struct { level: u8, score: ?u64 }
        \\ScoreType :: () -> type {
        \\    if layout_size("Seed") == 2 { return optional_type(u64); }
        \\    return optional_type(u8);
        \\}
        \\Seed :: struct { value: u16 }
    ,
        \\type_decl_checked :: (id: u64, count: u64) {
        \\    if type_name(id) == "Player" && count == 2 {
        \\        emit_source("score :: () -> u64 { return 42; }");
        \\    }
        \\}
    ,
        \\main :: () -> u64 {
        \\    player := Player { level: 1, score: score() };
        \\    if player.score |value| { return value; }
        \\    return 0;
        \\}
        ,
    );
    defer image.deinit();

    const computed = image.descriptors[0];
    const written = image.descriptors[1];
    try std.testing.expectEqual(written.size, computed.size);
    try std.testing.expectEqual(written.alignment, computed.alignment);
    try std.testing.expectEqual(written.fields[1].offset, computed.fields[1].offset);
    try std.testing.expectEqual(written.fields[1].type_id, computed.fields[1].type_id);
    const reflected_computed = image.tables.lookup(recordId(0)).?.members.items(metadata.Field, image.tables.fields);
    const reflected_written = image.tables.lookup(recordId(1)).?.members.items(metadata.Field, image.tables.fields);
    try std.testing.expectEqual(reflected_written[1].type_id, reflected_computed[1].type_id);
    try std.testing.expectEqual(reflected_written[1].offset, reflected_computed[1].offset);
    try std.testing.expectEqual(Value{ .integer = 42 }, try image.run());
}

test "a field type function cannot query its own unfinished record layout" {
    const source =
        \\Player :: struct { score: ScoreType() }
        \\ScoreType :: () -> type {
        \\    if layout_size("Player") == 8 { return u8; }
        \\    return u64;
        \\}
    ;
    var diagnostic: ?GeneratedDiagnostic = null;
    try std.testing.expectError(error.SemanticError, compileWithDiagnostic(
        std.testing.allocator,
        .native,
        source,
        "",
        "",
        &diagnostic,
    ));
    try std.testing.expectEqual(.declarations, diagnostic.?.phase);
    const problem = diagnostic.?.diagnostic.type_check;
    try std.testing.expectEqual(.layout_dependency_cycle, problem.kind);
    try std.testing.expectEqualStrings("layout_size(\"Player\")", source[problem.span.start..problem.span.end]);
}

test "generated records resolve computed fields before their checked-type event" {
    var image = try compile(
        std.testing.allocator,
        "",
        \\build :: () {
        \\    emit_source("Player :: struct { score: ScoreType() } ScoreType :: () -> type { return u64; }");
        \\}
        \\type_decl_checked :: (id: u64, count: u64) {
        \\    if type_name(id) == "Player" && count == 1 && field_size(id, 0) == 8 {
        \\        emit_source("score :: () -> u64 { return 42; }");
        \\    }
        \\}
    ,
        "main :: () -> u64 { return score(); }",
    );
    defer image.deinit();
    try std.testing.expectEqual(Value{ .integer = 42 }, try image.run());
}

test "computed record aliases construct values and share identity with signature calls" {
    var image = try compile(
        std.testing.allocator,
        "",
        "",
        \\PairOf :: (T: type) -> type { return record_type_of("first", T, "second", T); }
        \\PairU64 :: PairOf(u64);
        \\PairU8 :: PairOf(u8);
        \\sum :: (pair: PairOf(u64)) -> u64 { return pair.first + pair.second; }
        \\main :: () -> u64 {
        \\    pair := PairU64 { first: 20, second: 22 };
        \\    return sum(pair);
        \\}
        ,
    );
    defer image.deinit();
    try std.testing.expectEqual(Value{ .integer = 42 }, try image.run());
    try std.testing.expectEqual(@as(usize, 2), image.tables.record_count);

    const id = recordId(0);
    const reflected = image.tables.lookup(id).?;
    const fields = reflected.members.items(metadata.Field, image.tables.fields);
    try std.testing.expectEqual(.record, reflected.kind);
    try std.testing.expectEqual(@as(u64, 2 * @sizeOf(u64)), reflected.size);
    try std.testing.expectEqualStrings("first", fields[0].name.items(u8, image.tables.names));
    try std.testing.expectEqualStrings("second", fields[1].name.items(u8, image.tables.names));
    try std.testing.expectEqual(@as(u64, @sizeOf(u64)), fields[1].offset);
    try std.testing.expectEqual(.u64, fields[1].type_id);
    try std.testing.expectEqual(@as(u64, 2), image.tables.lookup(recordId(1)).?.size);
}

test "computed record fields feed generated declarations and later checked-type events" {
    var image = try compile(
        std.testing.allocator,
        \\Bounds :: struct { endpoints: PairOf(Point) }
        \\Point :: struct { x: u64 }
        \\PairOf :: (T: type) -> type { return record_type_of("first", T, "second", T); }
    ,
        \\type_decl_checked :: (id: u64, count: u64) {
        \\    if type_name(id) == "Bounds" && count == 1 {
        \\        pair_id := field_type(id, 0);
        \\        if field_count(pair_id) == 2 && field_type(pair_id, 0) == field_type(pair_id, 1) {
        \\            emit_source("Envelope :: struct { bounds: Bounds }");
        \\        }
        \\    }
        \\    if type_name(id) == "Envelope" {
        \\        emit_source("sum :: (b: Bounds) -> u64 { return b.endpoints.first.x + b.endpoints.second.x; }");
        \\    }
        \\    if type_name(id) == "" { emit_source("unexpected declaration event"); }
        \\}
    ,
        \\Endpoints :: PairOf(Point);
        \\main :: () -> u64 {
        \\    pair := Endpoints { first: Point { x: 20 }, second: Point { x: 22 } };
        \\    return sum(Bounds { endpoints: pair });
        \\}
        ,
    );
    defer image.deinit();

    try std.testing.expectEqual(Value{ .integer = 42 }, try image.run());
    try std.testing.expectEqual(@as(usize, 4), image.descriptors.len);
    const pair_id = image.descriptors[0].fields[0].type_id;
    const pair = image.tables.lookup(pair_id).?;
    try std.testing.expectEqual(@as(u64, 2 * @sizeOf(u64)), pair.size);
    const fields = pair.members.items(metadata.Field, image.tables.fields);
    try std.testing.expectEqual(recordId(1), fields[1].type_id);
    try std.testing.expectEqual(@as(u64, @sizeOf(u64)), fields[1].offset);

    const lowered = try ir.lowerModule(std.testing.allocator, &image.program, "main");
    defer lowered.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 2), lowered.procedures.len);

    const entry = lowered.procedures[0].body.?;
    const callee = lowered.procedures[1];
    try std.testing.expectEqualStrings("sum", image.program.forest.spelling(callee.declaration));
    const call = for (entry.instructions) |instruction| {
        if (instruction.operation == .call) break instruction.operation.call;
    } else return error.TestUnexpectedResult;
    try std.testing.expectEqual(callee.declaration, call.declaration);
    try std.testing.expectEqual(@as(u32, 1), call.arguments.count);
    const bounds = entry.operands[call.arguments.start];
    try std.testing.expectEqual(recordId(0), entry.instructions[bounds].ty.record);

    const body = callee.body.?;
    try std.testing.expectEqual(entry.instructions[bounds].ty, body.instructions[0].ty);
    var saw_pair_field = false;
    for (body.instructions) |instruction| {
        if (instruction.operation != .field) continue;
        const field = instruction.operation.field;
        const base = body.instructions[field.base].ty;
        if (base != .record or base.record != pair_id or field.index != 1) continue;
        const member = ir.recordField(image.program.checked.record_types, base, field.index).?;
        try std.testing.expectEqualStrings("second", member.name);
        try std.testing.expectEqual(fields[1].offset, member.offset);
        saw_pair_field = true;
    }
    try std.testing.expect(saw_pair_field);
}

test "a computed record cannot contain its enclosing record by value" {
    const source =
        \\Bounds :: struct { endpoints: PairOf(Bounds) }
        \\PairOf :: (T: type) -> type { return record_type_of("first", T, "second", T); }
    ;
    var diagnostic: ?GeneratedDiagnostic = null;
    try std.testing.expectError(error.SemanticError, compileWithDiagnostic(
        std.testing.allocator,
        .native,
        source,
        "",
        "",
        &diagnostic,
    ));
    const problem = diagnostic.?.diagnostic.type_check;
    try std.testing.expectEqual(.layout_dependency_cycle, problem.kind);
    try std.testing.expectEqualStrings("record_type_of(\"first\", T, \"second\", T)", source[problem.span.start..problem.span.end]);
}

test "a graph build emits into the imported declaration's module" {
    const testing = std.testing;
    var directory = testing.tmpDir(.{});
    defer directory.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    try directory.dir.writeFile(testing.io, .{ .sub_path = "main.ko", .data =
        \\import model;
        \\value :: 100;
        \\main :: () -> u64 { return model.generated(); }
    });
    try directory.dir.writeFile(testing.io, .{ .sub_path = "model.ko", .data =
        \\value :: 42;
        \\Item :: struct { count: u64 }
    });
    const path = try directory.dir.realPathFileAlloc(testing.io, "main.ko", allocator);
    var load_failure: ?modules.Diagnostic = null;
    const graph = try modules.load(testing.io, allocator, path, &load_failure);
    var image = try compileGraph(testing.allocator, .native, graph,
        \\type_decl_checked :: (id: u64, count: u64) {
        \\    if type_name(id) == "Item" && count == 1 {
        \\        emit_source("generated :: () -> u64 { return value; }");
        \\    }
        \\}
    , .{}, null);
    defer image.deinit();
    try testing.expectEqual(Value{ .integer = 42 }, try image.run());

    const lowered = try ir.lowerModule(testing.allocator, &image.program, "main");
    defer lowered.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 2), lowered.procedures.len);
    const declaration = lowered.procedures[1].declaration;
    try testing.expectEqual(@as(usize, 1), image.program.forest.nodeModule(declaration));
    try testing.expectEqualStrings("<generated 1>", image.program.forest.source_files[declaration.file].path);
}

test "pipeline extraction includes only the build closure" {
    // A runtime-only procedure whose annotation mentions an imported type
    // must not be dragged into the import-less build program: previously
    // extracting every entry declaration made `ko build` fail on such
    // programs (e.g. examples/json) even with no build code at all.
    const testing = std.testing;
    var directory = testing.tmpDir(.{});
    defer directory.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    try directory.dir.writeFile(testing.io, .{ .sub_path = "model.ko", .data =
        \\Item :: struct { v: u64 }
    });
    try directory.dir.writeFile(testing.io, .{ .sub_path = "main.ko", .data =
        \\import model;
        \\double_item :: (item: model.Item) -> u64 { return item.v * 2; }
        \\main :: () -> u64 { return double_item(model.Item { v: 21 }); }
    });
    const path = try directory.dir.realPathFileAlloc(testing.io, "main.ko", allocator);
    var load_failure: ?modules.Diagnostic = null;
    const graph = try modules.load(testing.io, allocator, path, &load_failure);
    var image = try compileGraph(testing.allocator, .native, graph, "", .{}, null);
    defer image.deinit();
    try testing.expectEqual(Value{ .integer = 42 }, try image.run());
}

test "compile_error reports the handler message and generating site" {
    var diagnostic: ?GeneratedDiagnostic = null;
    try std.testing.expectError(error.CompileError, compileWithDiagnostic(
        std.testing.allocator,
        .native,
        "Seed :: struct { v: f64 }",
        \\type_decl_checked :: (id: u64, count: u64) { compile_error("no float serializers"); }
    ,
        "main :: () -> u64 { return 0; }",
        &diagnostic,
    ));
    try std.testing.expectEqualStrings("no float serializers", diagnostic.?.compile_error_message.?);
    try std.testing.expect(diagnostic.?.generation_site != null);
    diagnostic.?.deinit(std.testing.allocator);
}

test "inline generation sites map back to entry coordinates" {
    const testing = std.testing;
    var directory = testing.tmpDir(.{});
    defer directory.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const main_source =
        \\build :: () { compile_error("boom"); }
        \\main :: () -> u64 { return 0; }
    ;
    try directory.dir.writeFile(testing.io, .{ .sub_path = "main.ko", .data = main_source });
    const path = try directory.dir.realPathFileAlloc(testing.io, "main.ko", allocator);
    var load_failure: ?modules.Diagnostic = null;
    const graph = try modules.load(testing.io, allocator, path, &load_failure);
    var diagnostic: ?GeneratedDiagnostic = null;
    try testing.expectError(error.CompileError, compileGraph(testing.allocator, .native, graph, "", .{}, &diagnostic));
    defer diagnostic.?.deinit(testing.allocator);
    try testing.expectEqualStrings("boom", diagnostic.?.compile_error_message.?);
    try testing.expect(diagnostic.?.generation_site_in_entry);
    const site = diagnostic.?.generation_site.?;
    try testing.expect(site.start < main_source.len and site.end <= main_source.len);
    try testing.expectEqual(@as(usize, 0), diagnostic.?.generation_source_start);
}

test "inline build check failures attribute to the entry file" {
    const testing = std.testing;
    var directory = testing.tmpDir(.{});
    defer directory.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    try directory.dir.writeFile(testing.io, .{ .sub_path = "main.ko", .data =
        \\build :: () { x: u64 = "text"; }
        \\main :: () -> u64 { return 0; }
    });
    const path = try directory.dir.realPathFileAlloc(testing.io, "main.ko", allocator);
    var load_failure: ?modules.Diagnostic = null;
    const graph = try modules.load(testing.io, allocator, path, &load_failure);
    var diagnostic: ?GeneratedDiagnostic = null;
    try testing.expectError(error.SemanticError, compileGraph(testing.allocator, .native, graph, "", .{}, &diagnostic));
    try testing.expectEqual(@as(?usize, 0), diagnostic.?.file);
}

test "generated code cannot violate lifetime ownership rules" {
    try std.testing.expectError(error.SemanticError, compile(
        std.testing.allocator,
        "Seed :: struct { v: u64 }",
        \\build :: () { emit_source("leak :: () -> *u64 { x: u64 = 1; return &x; }"); }
    ,
        "main :: () -> u64 { return 0; }",
    ));
}

test "build and handler emitting the same declaration conflict" {
    try std.testing.expectError(error.SemanticError, compile(
        std.testing.allocator,
        "Seed :: struct { v: u64 }",
        \\build :: () { emit_source("dup :: () -> u64 { return 1; }"); }
        \\type_decl_checked :: (id: u64, count: u64) { emit_source("dup :: () -> u64 { return 2; }"); }
    ,
        "main :: () -> u64 { return dup(); }",
    ));
}

test "identical inputs compile deterministically" {
    const record_source = "Seed :: struct { v: u64 }";
    const metaprogram =
        \\type_decl_checked :: (id: u64, count: u64) {
        \\    if type_name(id) == "Seed" { emit_source("answer :: () -> u64 { return 42; }"); }
        \\}
    ;
    var first = try compile(std.testing.allocator, record_source, metaprogram, "main :: () -> u64 { return answer(); }");
    defer first.deinit();
    var second = try compile(std.testing.allocator, record_source, metaprogram, "main :: () -> u64 { return answer(); }");
    defer second.deinit();
    try std.testing.expectEqual(try first.run(), try second.run());
    try std.testing.expectEqual(first.descriptors.len, second.descriptors.len);
    try std.testing.expectEqual(first.tables.types.len, second.tables.types.len);
    try std.testing.expectEqual(first.program.forest.fileCount(), second.program.forest.fileCount());
    // Generated source bytes must also be identical (not just counts):
    // per-file paths and sources, including generated fragments.
    for (0..first.program.forest.fileCount()) |file_index| {
        const a_file = first.program.forest.source_files[file_index];
        const b_file = second.program.forest.source_files[file_index];
        try std.testing.expectEqualStrings(a_file.path, b_file.path);
        const a_tree = first.program.forest.tree(.{ .file = @intCast(file_index), .index = 0 });
        const b_tree = second.program.forest.tree(.{ .file = @intCast(file_index), .index = 0 });
        try std.testing.expectEqualSlices(u8, a_tree.source, b_tree.source);
    }
    // Descriptor contents (names/sizes) must match, not just counts.
    for (first.descriptors, second.descriptors) |a, b| {
        try std.testing.expectEqual(a.size, b.size);
        try std.testing.expectEqual(a.alignment, b.alignment);
        try std.testing.expectEqual(a.fields.len, b.fields.len);
    }
}

test "named type ids are stable across generation waves" {
    // Ids are assigned by declaration order over an append-only graph, so
    // a named record's id captured in wave 1 (here via emit_field's
    // accumulated `field_size(id, 0)` term) still denotes it in the final
    // program even though wave 1 also adds another record. Computed
    // record ids are NOT stable this way (they shift when the named
    // count grows) — see COMPTIME.md lifecycle semantics.
    var image = try compile(
        std.testing.allocator,
        "Seed :: struct { v: u64 }",
        \\build :: () { emit_source("Extra :: struct { a: u8 }"); }
        \\type_decl_checked :: (id: u64, count: u64) {
        \\    if type_name(id) == "Seed" { emit_field(id, 0); }
        \\}
    ,
        \\main :: () -> u64 {
        \\    if find_type("Seed") |sid| {
        \\        return generated_field_bytes() * 100 + sid;
        \\    }
        \\    return 0;
        \\}
    ,
    );
    defer image.deinit();
    // field_size(Seed, 0) == 8 and Seed's id is 11 (first record).
    try std.testing.expectEqual(Value{ .integer = 811 }, try image.run());
}

test "build closure ignores names mentioned only in strings" {
    // A runtime-only declaration whose annotation mentions an imported
    // type must not be extracted merely because a handler's emitted string
    // mentions its name (the old text scan did exactly that).
    const testing = std.testing;
    var directory = testing.tmpDir(.{});
    defer directory.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    try directory.dir.writeFile(testing.io, .{ .sub_path = "model.ko", .data =
        \\Item :: struct { v: u64 }
    });
    try directory.dir.writeFile(testing.io, .{ .sub_path = "main.ko", .data =
        \\import model;
        \\runtime_only :: (item: model.Item) -> u64 { return item.v; }
        \\type_decl_checked :: (id: u64, count: u64) { emit_source("note :: \"runtime_only is runtime code\";"); }
        \\main :: () -> u64 { return runtime_only(model.Item { v: 42 }) + model.note.len * 0; }
    });
    const path = try directory.dir.realPathFileAlloc(testing.io, "main.ko", allocator);
    var load_failure: ?modules.Diagnostic = null;
    const graph = try modules.load(testing.io, allocator, path, &load_failure);
    var image = try compileGraph(testing.allocator, .native, graph, "", .{}, null);
    defer image.deinit();
    try testing.expectEqual(Value{ .integer = 42 }, try image.run());
}

test "comptime declarations in the metaprogram source dispatch after build" {
    var image = try compile(
        std.testing.allocator,
        "Item :: struct { v: u64 }",
        \\build :: () { emit_source("extra :: () -> u64 { return 2; }"); }
        \\comptime { emit_source("generated :: () -> u64 { return 40; }"); }
    ,
        "main :: () -> u64 { return generated() + extra(); }",
    );
    defer image.deinit();
    try std.testing.expectEqual(Value{ .integer = 42 }, try image.run());
}

test "graph build diagnostics keep the generated offset and emission site" {
    const testing = std.testing;
    var directory = testing.tmpDir(.{});
    defer directory.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    try directory.dir.writeFile(testing.io, .{ .sub_path = "main.ko", .data = "main :: () -> u64 { return generated(); }" });
    const path = try directory.dir.realPathFileAlloc(testing.io, "main.ko", allocator);
    var load_failure: ?modules.Diagnostic = null;
    const graph = try modules.load(testing.io, allocator, path, &load_failure);
    const metaprogram =
        \\build :: () {
        \\    emit_source("generated :: () -> u64 { return missing; }");
        \\}
    ;
    var failure: ?GeneratedDiagnostic = null;
    try testing.expectError(error.SemanticError, compileGraph(testing.allocator, .native, graph, metaprogram, .{}, &failure));
    const problem = failure.?;
    try testing.expectEqual(@as(?usize, 0), problem.submission);
    const fragment = "generated :: () -> u64 { return missing; }";
    const span = problem.diagnostic.resolution.unknown_name;
    try testing.expectEqualStrings("missing", fragment[span.start - problem.source_start .. span.end - problem.source_start]);
    const site = problem.generation_site.?;
    const call = metaprogram[site.start - problem.generation_source_start .. site.end - problem.generation_source_start];
    try testing.expect(std.mem.startsWith(u8, call, "emit_source("));
}
