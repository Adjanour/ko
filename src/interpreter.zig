const std = @import("std");
const Ast = @import("Ast.zig");
const Parser = @import("parser.zig").Parser;
const Tokenizer = @import("tokenizer.zig").Tokenizer;
const sema = @import("sema.zig");
const records = @import("records.zig");
const ir = @import("ir.zig");
const ir_interpreter = @import("ir_interpreter.zig");

pub const Value = @import("value.zig").Value;

pub const RunError = std.mem.Allocator.Error || error{
    InvalidTypeConstruction,
    CompileTimeProcedure,
    RuntimeValueUnavailable,
    ImmutablePointer,
    UnknownProcedure,
    InvalidArguments,
    MissingReturn,
    IntegerOverflow,
    FloatOverflow,
    DivisionByZero,
    CallDepthExceeded,
    LoopBudgetExceeded,
    IndexOutOfBounds,
    ImmutableSlice,
    PointerAccessUnavailable,
    InvalidHostCall,
    GenerationLimitExceeded,
    CompileError,
    ExternalUnavailable,
    RuntimeOnlyExternal,
    AggregateResultRequiresArena,
    InvalidScalar,
};

pub const Host = struct {
    context: *const anyopaque,
    call: *const fn (*const anyopaque, []const u8, []const Value, ?Ast.Span) RunError!?Value,
};

const ConstantExecution = struct {
    host: ?Host,
    loop_budget: *usize,
};

pub const Diagnostic = union(enum) {
    syntax: @import("parser.zig").Diagnostic,
    resolution: sema.ResolutionDiagnostic,
    type_check: sema.ScalarDiagnostic,
};

pub const Program = struct {
    /// Per-file trees this program traverses. Single-file programs own their
    /// forest (freed in `deinit`); graph programs borrow the graph's trees
    /// and own only the forest's converted children buffers.
    forest: Ast.Forest,
    checked: sema.ScalarFile,
    allocator: std.mem.Allocator,
    preparation: ?sema.ProcedurePreparation = null,

    /// The source must outlive the program.
    pub fn init(allocator: std.mem.Allocator, source: [:0]const u8) !Program {
        return initWithDiagnostic(allocator, source, null);
    }

    pub fn initWithDiagnostic(allocator: std.mem.Allocator, source: [:0]const u8, diagnostic: ?*?Diagnostic) !Program {
        return initForTarget(allocator, source, .native, diagnostic);
    }

    pub fn initForTarget(
        allocator: std.mem.Allocator,
        source: [:0]const u8,
        target: records.TargetLayout,
        diagnostic: ?*?Diagnostic,
    ) !Program {
        return initWithExternals(allocator, source, target, diagnostic, &.{});
    }

    /// The embedder supplies the implementations for these empty procedure declarations.
    pub fn initWithExternals(
        allocator: std.mem.Allocator,
        source: [:0]const u8,
        target: records.TargetLayout,
        diagnostic: ?*?Diagnostic,
        external_names: []const []const u8,
    ) !Program {
        return initWithConstantHost(allocator, source, target, diagnostic, external_names, null);
    }

    /// The constant host is borrowed for checking and should expose only deterministic queries.
    pub fn initWithConstantHost(
        allocator: std.mem.Allocator,
        source: [:0]const u8,
        target: records.TargetLayout,
        diagnostic: ?*?Diagnostic,
        external_names: []const []const u8,
        constant_host: ?Host,
    ) !Program {
        var loop_budget: usize = 1_000_000;
        return initWithConstantHostAndBudget(allocator, source, target, diagnostic, external_names, constant_host, &loop_budget);
    }

    pub fn initWithConstantHostAndBudget(
        allocator: std.mem.Allocator,
        source: [:0]const u8,
        target: records.TargetLayout,
        diagnostic: ?*?Diagnostic,
        external_names: []const []const u8,
        constant_host: ?Host,
        loop_budget: *usize,
    ) !Program {
        return initChecked(allocator, source, target, diagnostic, external_names, constant_host, loop_budget, .full);
    }

    /// The caller keeps the source graph alive for the program's lifetime; the
    /// program traverses the graph's per-file trees directly via its forest.
    pub fn initWithGraph(
        allocator: std.mem.Allocator,
        graph: @import("modules.zig").SourceGraph,
        diagnostic: ?*?Diagnostic,
    ) !Program {
        var loop_budget: usize = 1_000_000;
        return initGraphForTarget(allocator, graph, .native, diagnostic, &.{}, null, &loop_budget, .full);
    }

    pub fn initGraphForTarget(
        allocator: std.mem.Allocator,
        graph: @import("modules.zig").SourceGraph,
        target: records.TargetLayout,
        diagnostic: ?*?Diagnostic,
        external_names: []const []const u8,
        constant_host: ?Host,
        loop_budget: *usize,
        mode: sema.CheckMode,
    ) !Program {
        if (diagnostic) |out| out.* = null;
        var forest = try Ast.Forest.init(allocator, graph.files, graph.source_files, graph.modules);
        errdefer forest.deinit(allocator);
        return checkParsed(allocator, forest, target, diagnostic, external_names, constant_host, loop_budget, mode);
    }

    pub fn checkGraphLayouts(
        arena: std.mem.Allocator,
        graph: @import("modules.zig").SourceGraph,
        target: records.TargetLayout,
        diagnostic: ?*?Diagnostic,
        loop_budget: *usize,
    ) !records.TypeTable {
        var program = try initGraphForTarget(arena, graph, target, diagnostic, &.{}, null, loop_budget, .layouts);
        defer program.deinit();
        return program.checked.record_types;
    }

    /// The caller owns the layout data in its compilation arena.
    pub fn checkLayouts(
        allocator: std.mem.Allocator,
        source: [:0]const u8,
        target: records.TargetLayout,
        diagnostic: ?*?Diagnostic,
        loop_budget: *usize,
    ) !records.TypeTable {
        var program = try initChecked(allocator, source, target, diagnostic, &.{}, null, loop_budget, .layouts);
        defer program.deinit();
        return program.checked.record_types;
    }

    fn initChecked(
        allocator: std.mem.Allocator,
        source: [:0]const u8,
        target: records.TargetLayout,
        diagnostic: ?*?Diagnostic,
        external_names: []const []const u8,
        constant_host: ?Host,
        loop_budget: *usize,
        mode: sema.CheckMode,
    ) !Program {
        if (diagnostic) |out| out.* = null;
        // Tokenize and parse in an inner block: on success the token backing
        // moves into the tree (and thence the forest), so the token list's
        // errdefer must only run for failures inside this block.
        const tree = blk: {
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
            _ = parser.parseProgram() catch |err| {
                if (diagnostic) |out| {
                    if (parser.diagnostics.items.len != 0) out.* = .{ .syntax = parser.diagnostics.items[0] };
                }
                return err;
            };
            break :blk parser.takeAst();
        };
        var forest = Ast.Forest.single(allocator, tree) catch |err| {
            var owned = tree;
            owned.tokens.deinit(allocator);
            owned.deinit(allocator);
            return err;
        };
        errdefer forest.deinit(allocator);
        return checkParsed(allocator, forest, target, diagnostic, external_names, constant_host, loop_budget, mode);
    }

    fn checkParsed(
        allocator: std.mem.Allocator,
        forest: Ast.Forest,
        target: records.TargetLayout,
        diagnostic: ?*?Diagnostic,
        external_names: []const []const u8,
        constant_host: ?Host,
        loop_budget: *usize,
        mode: sema.CheckMode,
    ) !Program {
        var constant_execution: ConstantExecution = .{ .host = constant_host, .loop_budget = loop_budget };
        const evaluator: sema.ConstantEvaluator = .{ .context = &constant_execution, .evaluate = evaluateConstantWithBudget };
        const checked = switch (try sema.checkFile(allocator, &forest, target, evaluator, external_names, mode)) {
            .file => |file| file,
            .resolution_error => |failure| {
                if (diagnostic) |out| out.* = .{ .resolution = failure };
                return error.SemanticError;
            },
            .type_error => |failure| {
                if (diagnostic) |out| out.* = .{ .type_check = failure };
                return error.SemanticError;
            },
        };
        return .{ .forest = forest, .checked = checked, .allocator = allocator };
    }

    pub fn deinit(program: *Program) void {
        program.checked.deinit(program.allocator);
        program.forest.deinit(program.allocator);
    }

    pub fn run(program: *const Program, entry: []const u8, arguments: []const Value, host: ?Host) RunError!Value {
        var loop_budget: usize = 1_000_000;
        return program.runWithBudget(entry, arguments, host, &loop_budget);
    }

    pub fn runWithBudget(program: *const Program, entry: []const u8, arguments: []const Value, host: ?Host, loop_budget: *usize) RunError!Value {
        var arena = std.heap.ArenaAllocator.init(program.allocator);
        defer arena.deinit();
        const result = try program.runInArenaWithBudget(entry, arguments, host, &arena, loop_budget);
        if (result == .record or result == .string or result == .enumeration or result == .slice or result == .array or
            (result == .pointer and result.pointer.view != null) or result == .failure_message)
            return error.AggregateResultRequiresArena;
        return result;
    }

    pub fn procedureSpan(program: *const Program, name: []const u8) ?Ast.Span {
        const declaration = program.entryDeclaration(name) orelse return null;
        return program.forest.span(declaration);
    }

    pub fn procedureParameterCount(program: *const Program, name: []const u8) ?usize {
        const declaration = program.entryDeclaration(name) orelse return null;
        const procedure = program.forest.child(declaration);
        return program.children(program.children(procedure)[0]).len;
    }

    fn entryDeclaration(program: *const Program, name: []const u8) ?Ast.NodeId {
        for (0..program.forest.fileCount()) |file| {
            if (program.forest.moduleOfFile(@intCast(file)) != 0) continue;
            for (program.forest.children(program.forest.root(@intCast(file)))) |declaration| {
                if (program.forest.tag(declaration) != .named_decl) continue;
                if (program.forest.tag(program.forest.child(declaration)) == .procedure and
                    std.mem.eql(u8, name, program.forest.spelling(declaration)))
                    return declaration;
            }
        }
        return null;
    }

    /// Record and string values produced by this execution live in the caller's arena.
    pub fn runInArena(program: *const Program, entry: []const u8, arguments: []const Value, host: ?Host, arena: *std.heap.ArenaAllocator) RunError!Value {
        var loop_budget: usize = 1_000_000;
        return program.runInArenaWithBudget(entry, arguments, host, arena, &loop_budget);
    }

    pub fn runInArenaWithBudget(program: *const Program, entry: []const u8, arguments: []const Value, host: ?Host, arena: *std.heap.ArenaAllocator, loop_budget: *usize) RunError!Value {
        const declaration = program.entryDeclaration(entry) orelse return error.UnknownProcedure;
        const result = try program.invoke(declaration, arguments, host, null, 0, loop_budget, arena.allocator());
        return result.copyInto(arena.allocator());
    }

    pub fn runTest(program: *const Program, declaration: Ast.NodeId, host: ?Host, arena: *std.heap.ArenaAllocator) RunError!Value {
        if (declaration.file >= program.forest.fileCount() or !program.forest.isTest(declaration)) return error.UnknownProcedure;
        var loop_budget: usize = 1_000_000;
        return program.invoke(declaration, &.{}, host, null, 0, &loop_budget, arena.allocator());
    }

    fn children(program: *const Program, node: Ast.NodeId) []const Ast.NodeId {
        return program.forest.children(node);
    }

    fn tag(program: *const Program, node: Ast.NodeId) Ast.Node.Tag {
        return program.forest.tag(node);
    }

    fn data(program: *const Program, node: Ast.NodeId) Ast.Node.Data {
        return program.forest.data(node);
    }

    fn spelling(program: *const Program, node: Ast.NodeId) []const u8 {
        return program.forest.spelling(node);
    }

    fn invoke(program: *const Program, declaration: Ast.NodeId, arguments: []const Value, host: ?Host, call_span: ?Ast.Span, depth: usize, loop_budget: *usize, value_allocator: std.mem.Allocator) RunError!Value {
        if (depth == 128) return error.CallDepthExceeded;
        const procedure = program.forest.child(declaration);
        if (program.preparation) |preparation| try preparation.prepare(preparation.context, procedure);
        const parts = program.children(procedure);
        const parameters = program.children(parts[0]);
        if (parameters.len != arguments.len) return error.InvalidArguments;
        const result_type = if (parts.len == 3) program.checked.typeOf(parts[1]) else null;
        if (program.preparation == null) {
            if (result_type != null and result_type.? == .meta_type) return error.CompileTimeProcedure;
            for (parameters) |parameter| {
                if (program.checked.typeOf(parameter).? == .meta_type) return error.CompileTimeProcedure;
            }
        }
        var frame: Frame = .{ .program = program, .host = host, .depth = depth, .loop_budget = loop_budget, .value_allocator = value_allocator };
        defer frame.locals.deinit(program.allocator);
        defer frame.deferred.deinit(program.allocator);
        for (parameters, arguments) |parameter, value| {
            if (!accepts(program, program.checked.typeOf(parameter).?, value)) return error.InvalidArguments;
            try frame.locals.put(program.allocator, parameter, value);
        }
        if (program.checked.isExternal(procedure)) {
            if (program.preparation != null and program.forest.isExtern(declaration))
                return error.RuntimeOnlyExternal;
            const services = host orelse return error.ExternalUnavailable;
            const value = try services.call(services.context, program.spelling(declaration), arguments, call_span) orelse
                return error.ExternalUnavailable;
            if (result_type) |ty| {
                if (!accepts(program, ty, value)) return error.InvalidHostCall;
            } else if (value != .unit) return error.InvalidHostCall;
            return value;
        }
        _ = frame.block(parts[parts.len - 1]) catch |err| switch (err) {
            error.Return => return frame.result,
            error.Break, error.Continue => unreachable,
            else => |runtime_error| return runtime_error,
        };
        if (result_type != null) return error.MissingReturn;
        return .unit;
    }
};

pub fn evaluateConstant(
    context: ?*const anyopaque,
    allocator: std.mem.Allocator,
    constant_allocator: std.mem.Allocator,
    forest: *const Ast.Forest,
    checked: sema.ScalarFile,
    expression: Ast.NodeId,
    preparation: sema.ProcedurePreparation,
) anyerror!Value {
    var loop_budget: usize = 1_000_000;
    const host = if (context) |ptr| @as(*const Host, @ptrCast(@alignCast(ptr))).* else null;
    return evaluateConstantWithHostAndBudget(host, &loop_budget, allocator, constant_allocator, forest, checked, expression, preparation);
}

fn evaluateConstantWithBudget(
    context: ?*const anyopaque,
    allocator: std.mem.Allocator,
    constant_allocator: std.mem.Allocator,
    forest: *const Ast.Forest,
    checked: sema.ScalarFile,
    expression: Ast.NodeId,
    preparation: sema.ProcedurePreparation,
) anyerror!Value {
    const execution: *const ConstantExecution = @ptrCast(@alignCast(context.?));
    return evaluateConstantWithHostAndBudget(execution.host, execution.loop_budget, allocator, constant_allocator, forest, checked, expression, preparation);
}

/// Compile-time evaluation executes through the IR interpreter: the checked
/// expression is lowered as a synthetic wrapper procedure, every procedure it
/// (transitively) calls is prepared by the checker and lowered into the same
/// module, and the module runs with the compile-time host and budget. There is
/// no tree-walking fallback; expressions the IR cannot lower are errors here,
/// which the checker reports as constant-execution failures.
fn evaluateConstantWithHostAndBudget(
    host: ?Host,
    loop_budget: *usize,
    allocator: std.mem.Allocator,
    constant_allocator: std.mem.Allocator,
    forest: *const Ast.Forest,
    checked: sema.ScalarFile,
    expression: Ast.NodeId,
    preparation: sema.ProcedurePreparation,
) anyerror!Value {
    const program: Program = .{
        .allocator = allocator,
        .forest = forest.*,
        .checked = checked,
        .preparation = preparation,
    };
    try prepareReachable(&program, preparation, expression);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const module = try lowerConstantModule(allocator, &program, expression);
    defer module.deinit(allocator);
    var value: Value = undefined;
    {
        const result = ir_interpreter.run(&module, &.{}, .{
            .frame_allocator = allocator,
            .value_allocator = arena.allocator(),
            .host = host,
            .step_budget = loop_budget,
            .compile_time = .{
                .context = preparation.context,
                .layout_size = preparation.layout_size,
                .construct_record = preparation.construct_record,
                .construct_anon_record = preparation.construct_anon_record,
                .intern_slice = preparation.intern_slice,
                .intern_pointer = preparation.intern_pointer,
                .intern_array = preparation.intern_array,
            },
        });
        if (result) |completed| {
            value = completed;
        } else |err| {
            // The shared compile-time budget is denominated in loop iterations
            // by the checker; IR execution spends it per instruction.
            if (err == error.StepBudgetExceeded) return error.LoopBudgetExceeded;
            return err;
        }
    }
    return value.freezeInto(constant_allocator);
}

/// Lower the expression wrapper plus every procedure reachable from it through
/// IR calls. Externals get signature-only entries, as in `ir.lowerModule`.
fn lowerConstantModule(allocator: std.mem.Allocator, program: *const Program, expression: Ast.NodeId) !ir.Module {
    var entries: std.ArrayList(ir.Module.Entry) = .empty;
    errdefer {
        for (entries.items) |entry| if (entry.body) |body| body.deinit(allocator);
        entries.deinit(allocator);
    }
    const wrapper = try ir.lowerExpression(allocator, program, expression);
    try entries.append(allocator, .{ .declaration = expression, .body = wrapper });
    var visited: std.ArrayList(Ast.NodeId) = .empty;
    defer visited.deinit(allocator);
    var queue: std.ArrayList(Ast.NodeId) = .empty;
    defer queue.deinit(allocator);
    try appendCallees(allocator, &queue, wrapper);
    var next: usize = 0;
    while (next < queue.items.len) : (next += 1) {
        const declaration = queue.items[next];
        if (containsNode(visited.items, declaration)) continue;
        try visited.append(allocator, declaration);
        const definition = program.forest.child(declaration);
        const body: ?ir.Procedure = if (program.checked.isExternal(definition)) null else try ir.lower(allocator, program, declaration);
        if (body) |lowered| try appendCallees(allocator, &queue, lowered);
        try entries.append(allocator, .{ .declaration = declaration, .body = body });
    }
    return .{ .program = program, .procedures = try entries.toOwnedSlice(allocator) };
}

fn containsNode(items: []const Ast.NodeId, node: Ast.NodeId) bool {
    for (items) |item| if (std.meta.eql(item, node)) return true;
    return false;
}

fn appendCallees(allocator: std.mem.Allocator, queue: *std.ArrayList(Ast.NodeId), body: ir.Procedure) !void {
    for (body.instructions) |instruction| {
        if (instruction.operation != .call) continue;
        try queue.append(allocator, instruction.operation.call.declaration);
    }
}

/// Check every procedure reachable from `expression` (and, transitively, from
/// those procedures' signatures and bodies) so the in-progress checked tables
/// describe the whole call graph before IR lowering reads them. This mirrors
/// what the tree-walking evaluator achieved by preparing callees lazily at
/// each call; lowering needs the full set up front.
fn prepareReachable(program: *const Program, preparation: sema.ProcedurePreparation, expression: Ast.NodeId) !void {
    const allocator = program.allocator;
    var prepared: std.ArrayList(Ast.NodeId) = .empty;
    defer prepared.deinit(allocator);
    var queue: std.ArrayList(Ast.NodeId) = .empty;
    defer queue.deinit(allocator);
    try collectCallees(program, &queue, expression);
    var next: usize = 0;
    while (next < queue.items.len) : (next += 1) {
        const procedure = queue.items[next];
        if (containsNode(prepared.items, procedure)) continue;
        try prepared.append(allocator, procedure);
        try preparation.prepare(preparation.context, procedure);
        // The declaration subtree includes the signature, whose annotation
        // calls may themselves need preparing before this body lowers.
        try collectCallees(program, &queue, procedure);
    }
}

fn collectCallees(program: *const Program, queue: *std.ArrayList(Ast.NodeId), root: Ast.NodeId) !void {
    const allocator = program.allocator;
    const forest = &program.forest;
    var stack: std.ArrayList(Ast.NodeId) = .empty;
    defer stack.deinit(allocator);
    try stack.append(allocator, root);
    while (stack.pop()) |node| {
        switch (forest.tag(node)) {
            .call, .pipe => {
                const site = sema.callSite(forest, node);
                if (program.checked.bindingOf(site.callee)) |declaration| {
                    if (forest.tag(declaration) == .named_decl) {
                        // Extern declarations have no compile-time body; the AST
                        // evaluator rejected them with RuntimeOnlyExternal.
                        if (forest.isExtern(declaration)) return error.RuntimeOnlyExternal;
                        const definition = forest.child(declaration);
                        if (forest.tag(definition) == .procedure and
                            !containsNode(queue.items, definition))
                            try queue.append(allocator, definition);
                    }
                }
            },
            else => {},
        }
        switch (forest.data(node)) {
            .node => try stack.append(allocator, forest.child(node)),
            .node_and_node => {
                const pair = forest.pair(node);
                try stack.append(allocator, pair[0]);
                try stack.append(allocator, pair[1]);
            },
            .node_range => {
                for (forest.children(node)) |child| try stack.append(allocator, child);
            },
            .none, .token => {},
        }
    }
}

pub fn accepts(program: *const Program, ty: sema.ScalarType, value: Value) bool {
    return acceptsValue(program, ty, value, null);
}

const SliceVisit = struct {
    view: Value.Slice,
    previous: ?*const SliceVisit,
};

fn acceptsValue(program: *const Program, ty: sema.ScalarType, value: Value, previous: ?*const SliceVisit) bool {
    const types = if (program.preparation) |preparation| blk: {
        if (preparation.type_table) |get| break :blk get(preparation.context);
        break :blk program.checked.record_types;
    } else program.checked.record_types;
    return switch (ty) {
        .unit => value == .unit,
        .meta_type => value == .type_value,
        .boolean => value == .boolean,
        .string => value == .string,
        .integer => |kind| value == .integer and sema.integerFits(kind, value.integer),
        .float => |kind| value == .float and (kind == .f64 or std.math.isNan(value.float) or
            @as(f64, @as(f32, @floatCast(value.float))) == value.float),
        .optional => |payload| value == .absent or acceptsValue(program, payload.scalar(), value, previous),
        .fallible => |payload| value.isFailure() or acceptsValue(program, payload.scalar(), value, previous),
        .fallible_optional => |payload| value.isFailure() or value == .absent or acceptsValue(program, payload.scalar(), value, previous),
        .slice => |id| blk: {
            if (value != .slice or value.slice.type_id != id) break :blk false;
            const slice = value.slice;
            if (slice.start > slice.storage.len or slice.len > slice.storage.len - slice.start) break :blk false;
            var cursor = previous;
            while (cursor) |entry| : (cursor = entry.previous) {
                if (entry.view.type_id == id and entry.view.storage.ptr == slice.storage.ptr and
                    entry.view.start == slice.start and entry.view.len == slice.len) break :blk true;
            }
            const visit: SliceVisit = .{ .view = slice, .previous = previous };
            const element = sema.fieldType(types, types.sliceElement(id) orelse break :blk false) orelse break :blk false;
            for (slice.elements()) |item| {
                if (!acceptsValue(program, element, item, &visit)) break :blk false;
            }
            break :blk true;
        },
        .array => |id| blk: {
            if (value != .array or value.array.type_id != id) break :blk false;
            const array = types.array(id) orelse break :blk false;
            if (value.array.elements.len != array.ty.len) break :blk false;
            const element = sema.fieldType(types, array.ty.element) orelse break :blk false;
            for (value.array.elements) |item| {
                if (!acceptsValue(program, element, item, previous)) break :blk false;
            }
            break :blk true;
        },
        .pointer, .many_pointer => |id| value == .pointer and value.pointer.type_id == id,
        .record => |id| blk: {
            if (value != .record or value.record.type_id != id) break :blk false;
            const descriptor = types.record(id).?;
            if (descriptor.fields.len != value.record.fields.len) break :blk false;
            for (descriptor.fields, value.record.fields) |field, field_value| {
                const field_type = sema.fieldType(types, field.type_id) orelse break :blk false;
                if (!acceptsValue(program, field_type, field_value, previous)) break :blk false;
            }
            break :blk true;
        },
        .enumeration => |id| blk: {
            if (value != .enumeration or value.enumeration.type_id != id) break :blk false;
            const descriptor = sema.enumDescriptor(program.checked.enums, id).?;
            const variant = value.enumeration.variant;
            if (variant >= descriptor.variants.len) break :blk false;
            const payload = descriptor.variants[variant].payload;
            if (payload.len != value.enumeration.payload.len) break :blk false;
            for (payload, value.enumeration.payload) |arg_ty, argument| {
                if (!acceptsValue(program, arg_ty, argument, previous)) break :blk false;
            }
            break :blk true;
        },
    };
}

const Frame = struct {
    program: *const Program,
    host: ?Host,
    depth: usize,
    loop_budget: *usize,
    value_allocator: std.mem.Allocator,
    locals: std.AutoHashMapUnmanaged(Ast.NodeId, Value) = .empty,
    array_storage: std.AutoHashMapUnmanaged(Ast.NodeId, []Value) = .empty,
    addressed_locals: std.AutoHashMapUnmanaged(Ast.NodeId, []Value) = .empty,
    result: Value = .unit,
    deferred: std.ArrayList(Ast.NodeId) = .empty,

    const Error = RunError || error{ Return, Break, Continue };

    fn block(self: *Frame, node: Ast.NodeId) Error!Value {
        const mark = self.deferred.items.len;
        const result = self.blockBody(node);
        var cleanup_error: ?Error = null;
        while (self.deferred.items.len > mark) {
            const expression = self.deferred.pop().?;
            _ = self.eval(expression) catch |err| {
                if (cleanup_error == null) cleanup_error = err;
                continue;
            };
        }
        if (cleanup_error) |failure| {
            if (result) |_| return failure else |err| switch (err) {
                error.Return, error.Break, error.Continue => return failure,
                else => return err,
            }
        }
        return result;
    }

    fn blockBody(self: *Frame, node: Ast.NodeId) Error!Value {
        const program = self.program;
        for (program.children(node)) |statement| {
            const data = program.data(statement);
            switch (program.tag(statement)) {
                .inferred_decl, .typed_decl => {
                    const initializer = if (data == .node) program.forest.child(statement) else program.forest.pair(statement)[1];
                    const value = try self.eval(initializer);
                    _ = self.array_storage.remove(statement);
                    _ = self.addressed_locals.remove(statement);
                    try self.locals.put(program.allocator, statement, value);
                },
                .block_tail => return self.eval(program.forest.child(statement)),
                .defer_stmt => try self.deferred.append(program.allocator, program.forest.child(statement)),
                else => _ = try self.eval(statement),
            }
        }
        return .unit;
    }

    fn branch(self: *Frame, node: Ast.NodeId) Error!Value {
        const program = self.program;
        const parts = program.children(node);
        const captured = program.tag(parts[1]) == .capture;
        const then_index: usize = if (captured) 2 else 1;
        const condition = try self.eval(parts[0]);
        const selected = if (captured) condition != .absent else condition.boolean;
        if (selected) {
            if (captured) try self.locals.put(program.allocator, parts[1], condition);
            return self.block(parts[then_index]);
        }
        if (parts.len > then_index + 1) return self.eval(parts[then_index + 1]);
        return .unit;
    }

    fn match(self: *Frame, node: Ast.NodeId) Error!Value {
        const program = self.program;
        const parts = program.children(node);
        const subject = try self.eval(parts[0]);
        for (parts[1..]) |arm| {
            const arm_parts = program.children(arm);
            if (!try self.matches(arm_parts[0], subject)) continue;
            if (arm_parts.len == 3 and !(try self.eval(arm_parts[1])).boolean) continue;
            return self.eval(arm_parts[arm_parts.len - 1]);
        }
        unreachable;
    }

    fn matches(self: *Frame, pattern: Ast.NodeId, value: Value) Error!bool {
        const program = self.program;
        switch (program.tag(pattern)) {
            .pattern_wildcard => return true,
            .pattern_binding => {
                try self.locals.put(program.allocator, pattern, value);
                return true;
            },
            .pattern_variant => {
                if (program.checked.fieldIndexOf(pattern).? != value.enumeration.variant) return false;
                for (program.children(pattern), value.enumeration.payload) |child, argument| {
                    if (!try self.matches(child, argument)) return false;
                }
                return true;
            },
            .pattern_literal, .pattern_negative_number => return (try self.eval(pattern)).eql(value),
            .pattern_range => {
                const lo_node, const hi_node = program.forest.pair(pattern);
                const lo = (try self.eval(lo_node)).integer;
                const hi = (try self.eval(hi_node)).integer;
                const inclusive = program.forest.tokenTag(program.forest.mainToken(pattern)) == .period_period_equal;
                return value.integer >= lo and (if (inclusive) value.integer <= hi else value.integer < hi);
            },
            else => unreachable,
        }
    }

    /// Evaluate a type node to a type value (see ir.typeValueExpression).
    fn evalTypeValue(self: *Frame, node: Ast.NodeId) Error!Value {
        const program = self.program;
        const forest = &program.forest;
        return switch (forest.tag(node)) {
            .type_named => blk: {
                if (program.checked.bindingOf(node)) |binding| {
                    if (forest.tag(binding) == .parameter) {
                        if (self.locals.get(binding)) |value| break :blk value;
                    }
                }
                const start = forest.mainToken(node);
                const end = forest.tokenData(node);
                const key = forest.scopedPath(start, end) orelse return error.InvalidTypeConstruction;
                if (end.index == start.index + 1) {
                    if (sema.builtinType(key.name)) |ty| break :blk .{ .type_value = ty };
                }
                if (program.checked.record_types.namedRecord(key)) |id|
                    break :blk .{ .type_value = .{ .record = id } };
                for (program.checked.enums) |descriptor| {
                    if (forest.nodeModule(descriptor.declaration) == key.module and std.mem.eql(u8, descriptor.name, key.name))
                        break :blk .{ .type_value = .{ .enumeration = descriptor.type_id } };
                }
                if (program.checked.typeOf(node)) |ty| break :blk .{ .type_value = ty };
                return error.InvalidTypeConstruction;
            },
            .type_slice, .type_pointer, .type_many_pointer => blk: {
                const preparation = program.preparation orelse return error.CompileTimeProcedure;
                const elem_value = try self.evalTypeValue(forest.child(node));
                if (elem_value != .type_value) return error.InvalidTypeConstruction;
                const elem = sema.typeIdOf(elem_value.type_value) orelse return error.InvalidTypeConstruction;
                break :blk switch (forest.tag(node)) {
                    .type_slice => .{ .type_value = .{ .slice = try (preparation.intern_slice orelse return error.CompileTimeProcedure)(preparation.context, node, elem) } },
                    .type_pointer => .{ .type_value = .{ .pointer = try (preparation.intern_pointer orelse return error.CompileTimeProcedure)(preparation.context, node, false, elem) } },
                    else => .{ .type_value = .{ .many_pointer = try (preparation.intern_pointer orelse return error.CompileTimeProcedure)(preparation.context, node, true, elem) } },
                };
            },
            .type_optional => blk: {
                const elem_value = try self.evalTypeValue(forest.child(node));
                if (elem_value != .type_value) return error.InvalidTypeConstruction;
                const payload = elem_value.type_value.primitive() orelse return error.InvalidTypeConstruction;
                break :blk .{ .type_value = .{ .optional = payload } };
            },
            .type_array => blk: {
                const preparation = program.preparation orelse return error.CompileTimeProcedure;
                const intern = preparation.intern_array orelse return error.CompileTimeProcedure;
                const length_node, const element_node = forest.pair(node);
                const elem_value = try self.evalTypeValue(element_node);
                if (elem_value != .type_value) return error.InvalidTypeConstruction;
                const elem = sema.typeIdOf(elem_value.type_value) orelse return error.InvalidTypeConstruction;
                const len_value = try self.eval(length_node);
                if (len_value != .integer or len_value.integer < 0) return error.InvalidTypeConstruction;
                const len = std.math.cast(u32, len_value.integer) orelse return error.InvalidTypeConstruction;
                break :blk .{ .type_value = .{ .array = try intern(preparation.context, node, elem, len) } };
            },
            else => self.eval(node),
        };
    }

    fn eval(self: *Frame, node: Ast.NodeId) Error!Value {
        const program = self.program;
        if (program.checked.constantOf(node)) |value| return value;
        const data = program.data(node);
        const tag = program.tag(node);
        switch (tag) {
            .identifier => {
                const binding = program.checked.bindingOf(node).?;
                if (self.addressed_locals.get(binding)) |storage| return storage[0];
                const value = self.locals.get(binding) orelse return error.RuntimeValueUnavailable;
                if (self.array_storage.get(binding)) |storage| return .{ .array = .{
                    .type_id = value.array.type_id,
                    .elements = try self.value_allocator.dupe(Value, storage),
                } };
                return value;
            },
            .grouped_expr, .expr_stmt => return self.eval(program.forest.child(node)),
            .comptime_expr => {
                // Folded by the checker when possible; evaluating a pure
                // operand here yields the same value in the interpreter.
                if (program.checked.constantOf(node)) |value| return value;
                return self.eval(program.forest.child(node));
            },
            .anon_record_type => {
                const preparation = program.preparation orelse return error.CompileTimeProcedure;
                const construct = preparation.construct_anon_record orelse return error.CompileTimeProcedure;
                var field_types: std.ArrayList(sema.ScalarType) = .empty;
                defer field_types.deinit(program.allocator);
                for (program.children(node)) |child| {
                    if (program.forest.tag(child) != .field) continue;
                    const field_children = program.children(child);
                    const field_value = try self.evalTypeValue(field_children[field_children.len - 1]);
                    if (field_value != .type_value) return error.InvalidTypeConstruction;
                    try field_types.append(program.allocator, field_value.type_value);
                }
                return .{ .type_value = .{ .record = try construct(preparation.context, node, field_types.items) } };
            },
            .comptime_stmt => {
                if (program.checked.constantOf(node) != null) return .unit;
                return self.block(program.forest.child(node));
            },
            .address_of => {
                const place = sema.unwrapGroups(&program.forest, program.forest.child(node));
                const type_id = program.checked.typeOf(node).?.pointer;
                if (program.tag(place) == .index) {
                    const indexed = try self.indexedStorage(place);
                    const view = try checkedElementView(indexed.base, indexed.index);
                    return .{ .pointer = .{ .type_id = type_id, .view = view } };
                }
                if (program.tag(place) == .field_access) {
                    const storage = try self.addressedStorage(place);
                    var path: std.ArrayList(usize) = .empty;
                    defer path.deinit(program.allocator);
                    var target = place;
                    while (program.tag(target) == .field_access) {
                        try path.append(program.allocator, program.checked.fieldIndexOf(target).?);
                        target = sema.unwrapGroups(&program.forest, program.forest.child(target));
                    }
                    var slot: *Value = &storage[0];
                    var index = path.items.len;
                    while (index > 1) {
                        index -= 1;
                        slot = &@constCast(slot.record.fields)[path.items[index]];
                    }
                    const fields = @constCast(slot.record.fields);
                    return .{ .pointer = .{ .type_id = type_id, .view = .{
                        .type_id = type_id,
                        .storage = fields,
                        .start = path.items[0],
                        .len = 1,
                    } } };
                }
                const storage = try self.addressedStorage(place);
                return .{ .pointer = .{ .type_id = type_id, .view = .init(type_id, storage) } };
            },
            .dereference => {
                const view = try self.pointeeView(program.forest.child(node));
                return view.elements()[0];
            },
            .return_stmt => {
                const value = if (data == .node) try self.eval(program.forest.child(node)) else .unit;
                self.result = value;
                return error.Return;
            },
            .block => return self.block(node),
            .if_expr => return self.branch(node),
            .match_expr => return self.match(node),
            .break_stmt => return error.Break,
            .continue_stmt => return error.Continue,
            .while_stmt => {
                const parts = program.children(node);
                const captured = parts.len == 3;
                while (true) {
                    const condition = try self.eval(parts[0]);
                    if (if (captured) condition == .absent else !condition.boolean) break;
                    if (self.loop_budget.* == 0) return error.LoopBudgetExceeded;
                    self.loop_budget.* -= 1;
                    if (captured) try self.locals.put(program.allocator, parts[1], condition);
                    _ = self.block(parts[parts.len - 1]) catch |err| switch (err) {
                        error.Break => break,
                        error.Continue => continue,
                        else => return err,
                    };
                }
                return .unit;
            },
            .for_stmt => {
                const parts = program.children(node);
                const iterable = sema.unwrapGroups(&program.forest, parts[1]);
                var cursor: i128 = 0;
                var limit: i128 = undefined;
                const items: ?[]const Value = if (program.tag(iterable) == .range) blk: {
                    const start, const end = program.forest.pair(iterable);
                    cursor = (try self.eval(start)).integer;
                    limit = (try self.eval(end)).integer;
                    if (program.forest.tokenTag(program.forest.mainToken(iterable)) == .period_period_equal)
                        limit += 1;
                    break :blk null;
                } else blk: {
                    const sequence = try self.eval(iterable);
                    const items = if (sequence == .array) sequence.array.elements else sequence.slice.elements();
                    limit = items.len;
                    break :blk items;
                };
                const bindings = program.children(parts[0]);
                while (cursor < limit) : (cursor += 1) {
                    if (self.loop_budget.* == 0) return error.LoopBudgetExceeded;
                    self.loop_budget.* -= 1;
                    const value: Value = if (items) |elements| elements[@intCast(cursor)] else .{ .integer = cursor };
                    try self.locals.put(program.allocator, bindings[0], value);
                    if (bindings.len == 2) {
                        try self.locals.put(program.allocator, bindings[1], .{ .integer = cursor });
                    }
                    _ = self.block(parts[2]) catch |err| switch (err) {
                        error.Break => break,
                        error.Continue => continue,
                        else => return err,
                    };
                }
                return .unit;
            },
            .assignment => {
                const left, const right = program.forest.pair(node);
                const operator = program.forest.tokenTag(program.forest.mainToken(node));
                const target = sema.unwrapGroups(&program.forest, left);
                // Capture the element before evaluating the right side, including for compound assignments.
                const place: ?IndexedPlace = switch (program.tag(target)) {
                    .index => try self.indexedPlace(target),
                    .dereference => blk: {
                        const view = try self.pointeeView(program.forest.child(target));
                        if (view.frozen) return error.ImmutablePointer;
                        break :blk .{ .view = &view.elements()[0] };
                    },
                    else => null,
                };
                const value = if (operator == .equal)
                    try self.eval(right)
                else blk: {
                    const old = if (place) |element| element.read() else try self.eval(left);
                    const rhs = try self.eval(right);
                    const operation: Ast.Node.Tag = switch (operator) {
                        .plus_equal => .add,
                        .minus_equal => .sub,
                        .asterisk_equal => .mul,
                        .slash_equal => .div,
                        .ampersand_equal => .bit_and,
                        .pipe_equal => .bit_or,
                        .caret_equal => .bit_xor,
                        .angle_bracket_left_angle_bracket_left_equal => .shift_left,
                        .angle_bracket_right_angle_bracket_right_equal => .shift_right,
                        .plus_percent_equal => .wrapping_add,
                        .minus_percent_equal => .wrapping_sub,
                        .asterisk_percent_equal => .wrapping_mul,
                        else => unreachable,
                    };
                    break :blk try arithmetic(operation, program.checked.typeOf(left).?, old, rhs);
                };
                if (place) |element| switch (element) {
                    .view => |slot| slot.* = value,
                    .array => |array| {
                        // Replacing the array keeps values copied from it independent.
                        const elements = try self.value_allocator.dupe(Value, array.value.array.elements);
                        elements[array.index] = value;
                        try self.writeLocal(array.base, .{ .array = .{
                            .type_id = array.value.array.type_id,
                            .elements = elements,
                        } });
                    },
                } else try self.writeLocal(left, value);
                return .unit;
            },
            .literal, .pattern_literal => {
                const ty = program.checked.typeOf(node).?;
                if (ty == .string or ty == .slice) {
                    const decoded = std.zig.string_literal.parseAlloc(self.value_allocator, program.spelling(node)) catch |err| switch (err) {
                        error.OutOfMemory => return error.OutOfMemory,
                        error.InvalidLiteral => unreachable,
                    };
                    if (ty == .string) return .{ .string = decoded };
                    const elements = try self.value_allocator.alloc(Value, decoded.len);
                    for (elements, decoded) |*element, byte| element.* = .{ .integer = byte };
                    return .{ .slice = .init(ty.slice, elements) };
                }
                return .{ .boolean = std.mem.eql(u8, program.spelling(node), "true") };
            },
            .struct_literal => {
                const id = program.checked.typeOf(node).?.record;
                const initializers = program.children(node);
                const fields = try self.value_allocator.alloc(Value, initializers.len);
                for (initializers) |initializer| {
                    const index = program.checked.fieldIndexOf(initializer).?;
                    fields[index] = try self.eval(program.forest.child(initializer));
                }
                return .{ .record = .{ .type_id = id, .fields = fields } };
            },
            .array_literal => {
                const initializers = program.children(node);
                const elements = try self.value_allocator.alloc(Value, initializers.len);
                for (elements, initializers) |*element, initializer| element.* = try self.eval(initializer);
                return .{ .array = .{ .type_id = program.checked.typeOf(node).?.array, .elements = elements } };
            },
            .field_access => {
                const base = try self.eval(program.forest.child(node));
                return switch (base) {
                    .slice => |slice| .{ .integer = slice.len },
                    .array => |array| .{ .integer = array.elements.len },
                    .string => |string| .{ .integer = string.len },
                    .record => |record| record.fields[program.checked.fieldIndexOf(node).?],
                    else => unreachable,
                };
            },
            .index => {
                const base_node = program.forest.pair(node)[0];
                const subscript = sema.unwrapGroups(&program.forest, program.forest.pair(node)[1]);
                const base = if (program.tag(subscript) == .range and program.checked.typeOf(base_node).? == .array)
                    try self.arrayView(base_node, program.checked.typeOf(node).?.slice)
                else
                    try self.eval(base_node);
                if (program.tag(subscript) == .range) {
                    const begin_node, const end_node = program.forest.pair(subscript);
                    const begin_value = (try self.eval(begin_node)).integer;
                    var end_value = (try self.eval(end_node)).integer;
                    if (program.forest.tokenTag(program.forest.mainToken(subscript)) == .period_period_equal)
                        end_value += 1;
                    const begin = std.math.cast(usize, begin_value) orelse return error.IndexOutOfBounds;
                    const end = std.math.cast(usize, end_value) orelse return error.IndexOutOfBounds;
                    const len = if (base == .slice) base.slice.len else base.string.len;
                    if (begin > end or end > len) return error.IndexOutOfBounds;
                    return switch (base) {
                        .slice => |slice| .{ .slice = slice.subview(begin, end) },
                        .string => |string| .{ .string = string[begin..end] },
                        else => error.PointerAccessUnavailable,
                    };
                }
                const index = std.math.cast(usize, (try self.eval(program.forest.pair(node)[1])).integer) orelse
                    return error.IndexOutOfBounds;
                return switch (base) {
                    .slice => |slice| if (index < slice.len) slice.elements()[index] else error.IndexOutOfBounds,
                    .array => |array| if (index < array.elements.len) array.elements[index] else error.IndexOutOfBounds,
                    .pointer => |pointer| blk: {
                        const view = pointer.view orelse return error.PointerAccessUnavailable;
                        if (index >= view.len) return error.IndexOutOfBounds;
                        break :blk view.elements()[index];
                    },
                    .string => |string| if (index < string.len) .{ .integer = string[index] } else error.IndexOutOfBounds,
                    else => error.PointerAccessUnavailable,
                };
            },
            .enum_literal => return self.variant(node, .{}),
            .call, .pipe => {
                const site = sema.callSite(&program.forest, node);
                if (program.tag(site.callee) == .enum_literal) return self.variant(node, site.arguments);
                if (program.checked.bindingOf(site.callee) == null) {
                    const name = program.spelling(site.callee);
                    if (std.mem.eql(u8, name, "record_type_of")) {
                        const preparation = program.preparation orelse return error.CompileTimeProcedure;
                        const construct = preparation.construct_record orelse return error.CompileTimeProcedure;
                        const arguments = try program.allocator.alloc(Value, site.arguments.len());
                        defer program.allocator.free(arguments);
                        for (arguments, 0..) |*value, index| value.* = try self.eval(site.arguments.at(index));
                        return .{ .type_value = .{ .record = try construct(preparation.context, node, arguments) } };
                    }
                    const argument = try self.eval(site.arguments.at(0));
                    if (std.mem.eql(u8, name, "bytes_to_string")) {
                        if (argument != .slice) return error.InvalidTypeConstruction;
                        const elements = argument.slice.elements();
                        const bytes = try self.value_allocator.alloc(u8, elements.len);
                        for (bytes, elements) |*byte, element| byte.* = @intCast(element.integer);
                        return .{ .string = bytes };
                    }
                    if (std.mem.eql(u8, name, "trim")) return try self.trimmed(argument);
                    if (std.mem.eql(u8, name, "lowercase"))
                        return try self.lowercased(argument, program.checked.typeOf(node).?);
                    if (std.mem.eql(u8, name, "raw_data"))
                        return .{ .pointer = .{ .type_id = program.checked.typeOf(node).?.many_pointer, .view = argument.slice } };
                    if (std.mem.eql(u8, name, "slice_from_parts")) {
                        const count = std.math.cast(usize, (try self.eval(site.arguments.at(1))).integer) orelse return error.IndexOutOfBounds;
                        const view = argument.pointer.view orelse return error.PointerAccessUnavailable;
                        if (count > view.len) return error.IndexOutOfBounds;
                        var result = view.subview(0, count);
                        result.type_id = program.checked.typeOf(node).?.slice;
                        return .{ .slice = result };
                    }
                    if (std.mem.eql(u8, name, "fill_slice")) {
                        const initial = try self.eval(site.arguments.at(1));
                        const count = std.math.cast(usize, argument.integer) orelse return error.IntegerOverflow;
                        if (count > self.loop_budget.*) return error.LoopBudgetExceeded;
                        self.loop_budget.* -= count;
                        const elements = try self.value_allocator.alloc(Value, count);
                        @memset(elements, initial);
                        return .{ .slice = .init(program.checked.typeOf(node).?.slice, elements) };
                    }
                    if (std.mem.eql(u8, name, "layout_size")) {
                        const preparation = program.preparation orelse return error.CompileTimeProcedure;
                        const query = preparation.layout_size orelse return error.CompileTimeProcedure;
                        return .{ .integer = try query(preparation.context, argument.string, node) };
                    }
                    if (std.mem.eql(u8, name, "optional_type")) {
                        const payload = argument.type_value.primitive() orelse return error.InvalidTypeConstruction;
                        return .{ .type_value = .{ .optional = payload } };
                    }
                    if (std.mem.eql(u8, name, "fallible_type")) {
                        const payload = argument.type_value.primitive() orelse return error.InvalidTypeConstruction;
                        return .{ .type_value = .{ .fallible = payload } };
                    }
                    if (std.mem.eql(u8, name, "slice_type")) {
                        const preparation = program.preparation orelse return error.CompileTimeProcedure;
                        const intern = preparation.intern_slice orelse return error.CompileTimeProcedure;
                        const elem = sema.typeIdOf(argument.type_value) orelse return error.InvalidTypeConstruction;
                        return .{ .type_value = .{ .slice = try intern(preparation.context, node, elem) } };
                    }
                    if (std.mem.eql(u8, name, "pointer_type") or std.mem.eql(u8, name, "many_pointer_type")) {
                        const preparation = program.preparation orelse return error.CompileTimeProcedure;
                        const intern = preparation.intern_pointer orelse return error.CompileTimeProcedure;
                        const elem = sema.typeIdOf(argument.type_value) orelse return error.InvalidTypeConstruction;
                        const many = std.mem.eql(u8, name, "many_pointer_type");
                        const id = try intern(preparation.context, node, many, elem);
                        return .{ .type_value = if (many) .{ .many_pointer = id } else .{ .pointer = id } };
                    }
                    if (std.mem.eql(u8, name, "array_type")) {
                        const preparation = program.preparation orelse return error.CompileTimeProcedure;
                        const intern = preparation.intern_array orelse return error.CompileTimeProcedure;
                        const elem = sema.typeIdOf(argument.type_value) orelse return error.InvalidTypeConstruction;
                        const len_value = try self.eval(site.arguments.at(1));
                        if (len_value != .integer or len_value.integer < 0) return error.InvalidTypeConstruction;
                        const len = std.math.cast(u32, len_value.integer) orelse return error.InvalidTypeConstruction;
                        return .{ .type_value = .{ .array = try intern(preparation.context, node, elem, len) } };
                    }
                    if (std.mem.eql(u8, name, "fail"))
                        return .{ .failure_message = argument.string };
                    return convertNumeric(program.checked.typeOf(node).?, argument);
                }
                const arguments = try program.allocator.alloc(Value, site.arguments.len());
                defer program.allocator.free(arguments);
                for (arguments, 0..) |*value, index| value.* = try self.eval(site.arguments.at(index));
                return program.invoke(program.checked.bindingOf(site.callee).?, arguments, self.host, program.forest.span(node), self.depth + 1, self.loop_budget, self.value_allocator);
            },
            .try_expr => {
                const value = try self.eval(program.forest.child(node));
                if (!value.isFailure()) return value;
                self.result = value;
                return error.Return;
            },
            .recover => {
                const pair = program.forest.pair(node);
                const value = try self.eval(pair[0]);
                return if (value.isFailure()) self.eval(pair[1]) else value;
            },
            .logical_not => return .{ .boolean = !(try self.eval(program.forest.child(node))).boolean },
            .negate => {
                const value = try self.eval(program.forest.child(node));
                if (value == .float) return .{ .float = -value.float };
                return arithmetic(.sub, program.checked.typeOf(node).?, .{ .integer = 0 }, value);
            },
            .bit_not => {
                const value = try self.eval(program.forest.child(node));
                const ty = program.checked.typeOf(node).?;
                const bits = integerBits(ty);
                const inverted = ~value.integer;
                // Unsigned values are canonical non-negative i128: mask
                // back into the type width (~0u8 == 255, not -1).
                const signed = switch (ty.integer) {
                    .i8, .i16, .i32, .i64 => true,
                    else => false,
                };
                const masked = if (signed)
                    inverted
                else
                    inverted & ((@as(i128, 1) << bits) - 1);
                return .{ .integer = masked };
            },
            .logical_and, .logical_or => {
                const pair = program.forest.pair(node);
                const left = (try self.eval(pair[0])).boolean;
                if ((tag == .logical_and and !left) or (tag == .logical_or and left))
                    return .{ .boolean = left };
                return self.eval(pair[1]);
            },
            .equal, .not_equal => {
                const pair = program.forest.pair(node);
                const left = try self.eval(pair[0]);
                const right = try self.eval(pair[1]);
                const same = left.eql(right);
                return .{ .boolean = if (tag == .equal) same else !same };
            },
            .add, .sub, .mul, .div, .mod, .bit_and, .bit_or, .bit_xor, .shift_left, .shift_right, .wrapping_add, .wrapping_sub, .wrapping_mul, .less_than, .less_or_equal, .greater_than, .greater_or_equal => {
                const left_node, const right_node = program.forest.pair(node);
                const left = try self.eval(left_node);
                const right = try self.eval(right_node);
                return arithmetic(tag, program.checked.typeOf(left_node).?, left, right);
            },
            else => unreachable,
        }
    }

    fn trimmed(self: *Frame, value: Value) Error!Value {
        _ = self;
        var start: usize = 0;
        var end = byteLength(value);
        while (start < end and isSpaceByte(byteAt(value, start))) start += 1;
        while (end > start and isSpaceByte(byteAt(value, end - 1))) end -= 1;
        return switch (value) {
            .string => |text| .{ .string = text[start..end] },
            .slice => |slice| .{ .slice = slice.subview(start, end) },
            else => error.InvalidTypeConstruction,
        };
    }

    fn lowercased(self: *Frame, value: Value, result_ty: sema.ScalarType) Error!Value {
        const len = byteLength(value);
        if (value == .string) {
            const bytes = try self.value_allocator.alloc(u8, len);
            for (bytes, 0..) |*byte, i| byte.* = lowerByte(byteAt(value, i));
            return .{ .string = bytes };
        }
        if (value == .slice and result_ty == .slice) {
            const elements = try self.value_allocator.alloc(Value, len);
            for (elements, 0..) |*element, i| element.* = .{ .integer = lowerByte(byteAt(value, i)) };
            return .{ .slice = .init(result_ty.slice, elements) };
        }
        return error.InvalidTypeConstruction;
    }

    fn variant(self: *Frame, node: Ast.NodeId, arguments: sema.CallArguments) Error!Value {
        const payload = try self.value_allocator.alloc(Value, arguments.len());
        for (payload, 0..) |*value, index| value.* = try self.eval(arguments.at(index));
        return .{ .enumeration = .{
            .type_id = self.program.checked.typeOf(node).?.enumeration,
            .variant = self.program.checked.fieldIndexOf(node).?,
            .payload = payload,
        } };
    }

    fn writeLocal(self: *Frame, expression: Ast.NodeId, value: Value) Error!void {
        const program = self.program;
        var path: std.ArrayList(usize) = .empty;
        defer path.deinit(program.allocator);
        var target = sema.unwrapGroups(&program.forest, expression);
        while (program.tag(target) == .field_access) {
            try path.append(program.allocator, program.checked.fieldIndexOf(target).?);
            target = sema.unwrapGroups(&program.forest, program.forest.child(target));
        }
        const binding = program.checked.bindingOf(target).?;
        const addressed = self.addressed_locals.get(binding);
        const local = if (addressed) |storage| &storage[0] else self.locals.getPtr(binding).?;
        if (self.array_storage.get(binding)) |storage| {
            @memcpy(storage, value.array.elements);
            return;
        }
        if (addressed != null and path.items.len != 0) {
            // Mutate the addressed copy in place so outstanding field views (which
            // point into its field storage) observe the write, unlike replaceField's
            // fresh backing allocation. Addressed storage is a private deep copy,
            // so no other local aliases the mutated fields.
            var slot: *Value = local;
            var index = path.items.len;
            while (index > 1) {
                index -= 1;
                slot = &@constCast(slot.record.fields)[path.items[index]];
            }
            @constCast(slot.record.fields)[path.items[0]] = value;
            return;
        }
        local.* = try replaceField(self.value_allocator, local.*, path.items, value);
    }

    fn pointeeView(self: *Frame, operand: Ast.NodeId) Error!Value.Slice {
        const pointer = (try self.eval(operand)).pointer;
        return pointer.view orelse error.PointerAccessUnavailable;
    }

    /// Storage for an addressed local. Materializing deep-copies the local value so
    /// field views and field writes through the addressed copy cannot alias another
    /// local that happens to share record field storage with it.
    fn addressedStorage(self: *Frame, place: Ast.NodeId) Error![]Value {
        const program = self.program;
        var root = sema.unwrapGroups(&program.forest, place);
        while (program.tag(root) == .field_access)
            root = sema.unwrapGroups(&program.forest, program.forest.child(root));
        const binding = program.checked.bindingOf(root).?;
        if (self.addressed_locals.get(binding)) |storage| return storage;
        const allocated = try self.value_allocator.alloc(Value, 1);
        allocated[0] = try self.locals.get(binding).?.copyInto(self.value_allocator);
        try self.addressed_locals.put(self.value_allocator, binding, allocated);
        return allocated;
    }

    fn arrayView(self: *Frame, expression: Ast.NodeId, slice_type: records.TypeId) Error!Value {
        const node = sema.unwrapGroups(&self.program.forest, expression);
        const binding = self.program.checked.bindingOf(node).?;
        if (self.array_storage.get(binding)) |storage| return .{ .slice = .init(slice_type, storage) };
        // Materialize a private backing allocation before exposing the local as a view.
        const array = self.locals.get(binding).?.array;
        const storage = try self.value_allocator.dupe(Value, array.elements);
        try self.array_storage.put(self.value_allocator, binding, storage);
        return .{ .slice = .init(slice_type, storage) };
    }

    const IndexedPlace = union(enum) {
        view: *Value,
        array: struct { value: Value, base: Ast.NodeId, index: usize },

        fn read(place: IndexedPlace) Value {
            return switch (place) {
                .view => |slot| slot.*,
                .array => |array| array.value.array.elements[array.index],
            };
        }
    };

    fn indexedStorage(self: *Frame, node: Ast.NodeId) Error!struct { base: Value, index: usize } {
        const base_node, const index_node = self.program.forest.pair(node);
        const ty = self.program.checked.typeOf(base_node).?;
        const base = if (ty == .array and self.program.tag(sema.unwrapGroups(&self.program.forest, base_node)) == .identifier)
            try self.arrayView(base_node, self.program.checked.record_types.array(ty.array).?.slice)
        else
            try self.eval(base_node);
        const index = std.math.cast(usize, (try self.eval(index_node)).integer) orelse return error.IndexOutOfBounds;
        return .{ .base = base, .index = index };
    }

    fn indexedPlace(self: *Frame, node: Ast.NodeId) Error!IndexedPlace {
        const indexed = try self.indexedStorage(node);
        if (indexed.base == .array) {
            if (indexed.index >= indexed.base.array.elements.len) return error.IndexOutOfBounds;
            return .{ .array = .{ .value = indexed.base, .base = self.program.forest.pair(node)[0], .index = indexed.index } };
        }
        const view = try checkedElementView(indexed.base, indexed.index);
        if (view.frozen) return error.ImmutableSlice;
        return .{ .view = &view.elements()[0] };
    }

    fn checkedElementView(base: Value, index: usize) Error!Value.Slice {
        const view = switch (base) {
            .slice => |slice| slice,
            .pointer => |pointer| pointer.view orelse return error.PointerAccessUnavailable,
            else => unreachable,
        };
        if (index >= view.len) return error.IndexOutOfBounds;
        return view.subview(index, index + 1);
    }
};

pub fn byteLength(value: Value) usize {
    return switch (value) {
        .string => |text| text.len,
        .slice => |slice| slice.len,
        else => 0,
    };
}

fn byteAt(value: Value, index: usize) u8 {
    return switch (value) {
        .string => |text| text[index],
        .slice => |slice| @intCast(slice.elements()[index].integer),
        else => unreachable,
    };
}

fn isSpaceByte(byte: u8) bool {
    return byte == ' ' or byte == '\t' or byte == '\n' or byte == '\r';
}

fn lowerByte(byte: u8) u8 {
    return if (byte >= 'A' and byte <= 'Z') byte + 32 else byte;
}

pub fn convertNumeric(target: sema.ScalarType, source: Value) RunError!Value {
    switch (target) {
        .integer => |kind| {
            const integer = if (source == .integer) source.integer else blk: {
                const float = source.float;
                if (!std.math.isFinite(float) or float < -0x1p127 or float >= 0x1p127)
                    return error.IntegerOverflow;
                break :blk @as(i128, @intFromFloat(float));
            };
            if (!sema.integerFits(kind, integer)) return error.IntegerOverflow;
            return .{ .integer = integer };
        },
        .float => |kind| {
            if (source == .integer) {
                return .{ .float = switch (kind) {
                    .f32 => @as(f32, @floatFromInt(source.integer)),
                    .f64 => @floatFromInt(source.integer),
                } };
            }
            if (kind == .f64) return source;
            const narrowed: f32 = @floatCast(source.float);
            if (std.math.isFinite(source.float) and !std.math.isFinite(narrowed))
                return error.FloatOverflow;
            return .{ .float = narrowed };
        },
        else => unreachable,
    }
}

fn replaceField(allocator: std.mem.Allocator, original: Value, path: []const usize, value: Value) std.mem.Allocator.Error!Value {
    if (path.len == 0) return value;
    const index = path[path.len - 1];
    const replacement = try replaceField(allocator, original.record.fields[index], path[0 .. path.len - 1], value);
    const fields = try allocator.dupe(Value, original.record.fields);
    fields[index] = replacement;
    return .{ .record = .{ .type_id = original.record.type_id, .fields = fields } };
}

fn arithmetic(tag: Ast.Node.Tag, ty: sema.ScalarType, a: Value, b: Value) RunError!Value {
    if (ty == .float) {
        return switch (tag) {
            .less_than => .{ .boolean = a.float < b.float },
            .less_or_equal => .{ .boolean = a.float <= b.float },
            .greater_than => .{ .boolean = a.float > b.float },
            .greater_or_equal => .{ .boolean = a.float >= b.float },
            else => .{ .float = switch (ty.float) {
                .f32 => floatArithmetic(f32, tag, @floatCast(a.float), @floatCast(b.float)),
                .f64 => floatArithmetic(f64, tag, a.float, b.float),
            } },
        };
    }
    const left = a.integer;
    const right = b.integer;
    if ((tag == .div or tag == .mod) and right == 0) return error.DivisionByZero;
    const raw: struct { i128, u1 } = switch (tag) {
        .add => @addWithOverflow(left, right),
        .sub => @subWithOverflow(left, right),
        .mul => @mulWithOverflow(left, right),
        .div => .{ @divTrunc(left, right), 0 },
        .mod => .{ @rem(left, right), 0 },
        .bit_and => .{ left & right, 0 },
        .bit_or => .{ left | right, 0 },
        .bit_xor => .{ left ^ right, 0 },
        .wrapping_add => .{ wrapInteger(ty, left +% right), 0 },
        .wrapping_sub => .{ wrapInteger(ty, left -% right), 0 },
        .wrapping_mul => .{ wrapInteger(ty, left *% right), 0 },
        .shift_left, .shift_right => blk: {
            const bits = integerBits(ty);
            if (right < 0 or right >= bits) return error.IntegerOverflow;
            const count: u7 = @intCast(right);
            break :blk .{ if (tag == .shift_left) left << count else left >> count, 0 };
        },
        .less_than => return .{ .boolean = left < right },
        .less_or_equal => return .{ .boolean = left <= right },
        .greater_than => return .{ .boolean = left > right },
        .greater_or_equal => return .{ .boolean = left >= right },
        else => unreachable,
    };
    if (raw[1] != 0 or !sema.integerFits(ty.integer, raw[0])) return error.IntegerOverflow;
    return .{ .integer = raw[0] };
}

/// Wrap a value into the canonical i128 representation of integer type
/// `ty` (modulo 2^width, reinterpreted signed for signed types).
pub fn wrapInteger(ty: sema.ScalarType, value: i128) i128 {
    const bits = integerBits(ty);
    const masked = value & ((@as(i128, 1) << bits) - 1);
    const signed = switch (ty.integer) {
        .i8, .i16, .i32, .i64 => true,
        else => false,
    };
    if (signed and masked >= (@as(i128, 1) << (bits - 1))) {
        return masked - (@as(i128, 1) << bits);
    }
    return masked;
}

/// Bit width of an integer ScalarType (for shift-count validation).
pub fn integerBits(ty: sema.ScalarType) u7 {
    return switch (ty.integer) {
        .i8, .u8 => 8,
        .i16, .u16 => 16,
        .i32, .u32 => 32,
        .i64, .u64 => 64,
    };
}

fn floatArithmetic(comptime T: type, tag: Ast.Node.Tag, left: T, right: T) T {
    return switch (tag) {
        .add => left + right,
        .sub => left - right,
        .mul => left * right,
        .div => left / right,
        else => unreachable,
    };
}

test "execute checked calls, scoped branches, and fallible scalar values" {
    var diagnostic: ?Diagnostic = null;
    var program = Program.initWithDiagnostic(std.testing.allocator,
        \\main :: () -> u64 { return report(6); }
        \\report :: (n: u64) -> u64 {
        \\    if n >= 6 && n < 10 {
        \\        subtotal := n * 7;
        \\        return subtotal;
        \\    } else { return 0; }
        \\}
        \\capture_value :: (n: ?u64) -> u64 {
        \\    if n |present| { return present + 1; }
        \\    return 0;
        \\}
        \\discard_capture :: (n: ?u64) -> u64 {
        \\    c: u64 = 0;
        \\    if n |_| { c = 41; }
        \\    return c;
        \\}
        \\propagate :: (n: !?u64) -> !?u64 { next := try n; return next; }
        \\recover_value :: (n: !u64) -> u64 { return n or { fallback: u64 = 17; fallback }; }
        \\recover_return :: (n: !u64) -> u64 { return (n or return 17) + 1; }
        \\recover_block_return :: (n: !u64) -> u64 { return (n or { return 18; }) + 1; }
        \\overflows :: (n: u8) -> u8 { return n + 1; }
        \\folded :: () -> u8 { return (256 - 1) * 1; }
        \\folded_negative :: () -> i8 { return -(127 + 1); }
    , &diagnostic) catch |err| {
        std.debug.print("unexpected diagnostic: {any}\n", .{diagnostic});
        return err;
    };
    defer program.deinit();
    const expectEqual = std.testing.expectEqual;
    try expectEqual(Value{ .integer = 42 }, try program.run("main", &.{}, null));
    try expectEqual(Value{ .integer = 4 }, try program.run("capture_value", &.{.{ .integer = 3 }}, null));
    try expectEqual(Value{ .integer = 0 }, try program.run("capture_value", &.{.absent}, null));
    try expectEqual(Value{ .integer = 41 }, try program.run("discard_capture", &.{.{ .integer = 3 }}, null));
    try expectEqual(Value{ .integer = 0 }, try program.run("discard_capture", &.{.absent}, null));
    try expectEqual(Value.failure, try program.run("propagate", &.{.failure}, null));
    try expectEqual(Value.absent, try program.run("propagate", &.{.absent}, null));
    try expectEqual(Value{ .integer = 17 }, try program.run("recover_value", &.{.failure}, null));
    try expectEqual(Value{ .integer = 9 }, try program.run("recover_value", &.{.{ .integer = 9 }}, null));
    try expectEqual(Value{ .integer = 17 }, try program.run("recover_return", &.{.failure}, null));
    try expectEqual(Value{ .integer = 10 }, try program.run("recover_return", &.{.{ .integer = 9 }}, null));
    try expectEqual(Value{ .integer = 18 }, try program.run("recover_block_return", &.{.failure}, null));
    try expectEqual(Value{ .integer = 255 }, try program.run("folded", &.{}, null));
    try expectEqual(Value{ .integer = -128 }, try program.run("folded_negative", &.{}, null));
    try std.testing.expectError(error.IntegerOverflow, program.run("overflows", &.{.{ .integer = 255 }}, null));
}

test "the try.ko example executes records, enums, match and loops" {
    const source = try std.testing.allocator.dupeSentinel(u8, @embedFile("try.ko"), 0);
    defer std.testing.allocator.free(source);
    var program = try Program.init(std.testing.allocator, source);
    defer program.deinit();
    try std.testing.expectEqual(Value{ .integer = 363 }, try program.run("main", &.{}, null));
}

test "branch bindings do not escape and try requires a fallible result" {
    const cases = [_]struct {
        source: [:0]const u8,
        name: []const u8 = "",
    }{
        .{ .source = "main :: () -> u64 { if true { if true { nested := 1; } return nested; } return 0; }", .name = "nested" },
        .{ .source = "main :: (arg: ?u64) -> u64 { if arg |value| {} else { return value; } return 0; }", .name = "value" },
        .{ .source = "main :: (arg: !u64) -> u64 { return try arg; }" },
    };
    for (cases) |case| {
        var diagnostic: ?Diagnostic = null;
        try std.testing.expectError(error.SemanticError, Program.initWithDiagnostic(std.testing.allocator, case.source, &diagnostic));
        if (case.name.len != 0) {
            const span = diagnostic.?.resolution.unknown_name;
            try std.testing.expectEqualStrings(case.name, case.source[span.start..span.end]);
            try std.testing.expectEqual(std.mem.lastIndexOf(u8, case.source, case.name).?, span.start);
        } else {
            try std.testing.expectEqual(.try_outside_fallible, diagnostic.?.type_check.kind);
        }
    }
}

test "reject integer constant overflow during checking" {
    const cases = [_]struct {
        source: [:0]const u8,
        expression: []const u8,
        kind: @FieldType(sema.ScalarDiagnostic, "kind"),
    }{
        .{ .source = "main :: () -> u8 { return 255 + 1; }", .expression = "255 + 1", .kind = .out_of_range },
        .{
            .source = "main :: () -> u64 { return 18446744073709551615 * 18446744073709551615; }",
            .expression = "18446744073709551615 * 18446744073709551615",
            .kind = .constant_overflow,
        },
    };
    for (cases) |case| {
        var diagnostic: ?Diagnostic = null;
        try std.testing.expectError(error.SemanticError, Program.initWithDiagnostic(std.testing.allocator, case.source, &diagnostic));
        const failure = diagnostic.?.type_check;
        try std.testing.expectEqual(case.kind, failure.kind);
        try std.testing.expectEqualStrings(case.expression, case.source[failure.span.start..failure.span.end]);
    }
}

test "named constants remain untyped across forward references and uses" {
    var program = try Program.init(std.testing.allocator,
        \\limit :: base - 1;
        \\main :: () -> u8 { return limit; }
        \\wide :: () -> u64 { return limit + 1; }
        \\base :: 256;
        \\unsigned_max :: 18446744073709551615;
        \\maximum :: () -> u64 { return unsigned_max; }
    );
    defer program.deinit();
    const expectEqual = std.testing.expectEqual;
    try expectEqual(Value{ .integer = 255 }, try program.run("main", &.{}, null));
    try expectEqual(Value{ .integer = 256 }, try program.run("wide", &.{}, null));
    try expectEqual(Value{ .integer = std.math.maxInt(u64) }, try program.run("maximum", &.{}, null));
    try std.testing.expectError(error.UnknownProcedure, program.run("limit", &.{}, null));
}

test "named constant diagnostics identify the use that fails" {
    const cases = [_]struct {
        source: [:0]const u8,
        spelling: []const u8,
        kind: @FieldType(sema.ScalarDiagnostic, "kind"),
    }{
        .{ .source = "value :: 256; main :: () -> u8 { return value; }", .spelling = "value", .kind = .out_of_range },
        .{ .source = "first :: second + 1; second :: first - 1;", .spelling = "first", .kind = .constant_cycle },
        .{ .source = "unused :: action(); action :: () {}", .spelling = "action()", .kind = .void_value },
    };
    for (cases) |case| {
        var diagnostic: ?Diagnostic = null;
        try std.testing.expectError(error.SemanticError, Program.initWithDiagnostic(std.testing.allocator, case.source, &diagnostic));
        const failure = diagnostic.?.type_check;
        try std.testing.expectEqual(case.kind, failure.kind);
        try std.testing.expectEqualStrings(case.spelling, case.source[failure.span.start..failure.span.end]);
        try std.testing.expectEqual(std.mem.lastIndexOf(u8, case.source, case.spelling).?, failure.span.start);
    }
}

test "loop control and compound assignment preserve checked local types" {
    var program = try Program.init(std.testing.allocator,
        \\main :: () -> u8 {
        \\    index: u8 = 0;
        \\    sum: u8 = 0;
        \\    while true {
        \\        index += 1;
        \\        if index == 2 { continue; }
        \\        if index == 5 { break; };
        \\        (sum) += index;
        \\    }
        \\    return sum;
        \\}
        \\captured :: (input: ?u8) -> u8 {
        \\    while input |value| { return value; }
        \\    return 0;
        \\}
        \\overflow :: () -> u8 { value: u8 = 255; value += 1; return value; }
    );
    defer program.deinit();
    try std.testing.expectEqual(Value{ .integer = 8 }, try program.run("main", &.{}, null));
    try std.testing.expectEqual(Value{ .integer = 42 }, try program.run("captured", &.{.{ .integer = 42 }}, null));
    try std.testing.expectEqual(Value{ .integer = 0 }, try program.run("captured", &.{.absent}, null));
    try std.testing.expectError(error.IntegerOverflow, program.run("overflow", &.{}, null));
}

test "reject constant assignment and loop control outside a loop" {
    const cases = [_]struct { source: [:0]const u8, kind: @FieldType(sema.ScalarDiagnostic, "kind") }{
        .{ .source = "limit :: 42; main :: () { limit = 5; }", .kind = .invalid_assignment },
        .{ .source = "main :: () { break; }", .kind = .loop_control_outside_loop },
    };
    for (cases) |case| {
        var diagnostic: ?Diagnostic = null;
        try std.testing.expectError(error.SemanticError, Program.initWithDiagnostic(std.testing.allocator, case.source, &diagnostic));
        try std.testing.expectEqual(case.kind, diagnostic.?.type_check.kind);
    }
}

test "value if checks branch tails and escapes through returns" {
    var program = try Program.init(std.testing.allocator,
        \\choose :: (input: ?u8, fallback: bool) -> u8 {
        \\    chosen: u8 = if input |value| { value } else if fallback { 256 - 1 } else { return 9; };
        \\    return chosen + 0;
        \\}
    );
    defer program.deinit();
    const expectEqual = std.testing.expectEqual;
    try expectEqual(Value{ .integer = 42 }, try program.run("choose", &.{ .{ .integer = 42 }, .{ .boolean = false } }, null));
    try expectEqual(Value{ .integer = 255 }, try program.run("choose", &.{ .absent, .{ .boolean = true } }, null));
    try expectEqual(Value{ .integer = 9 }, try program.run("choose", &.{ .absent, .{ .boolean = false } }, null));
}

test "value if rejects missing branches, missing tails and incompatible branch types" {
    const cases = [_]struct { source: [:0]const u8, kind: @FieldType(sema.ScalarDiagnostic, "kind") }{
        .{ .source = "main :: () -> u8 { return if true { 1 }; }", .kind = .missing_else },
        .{ .source = "main :: () -> u8 { return if true { 1 } else {}; }", .kind = .missing_block_value },
        .{ .source = "main :: () { chosen := if true { 1 } else { false }; }", .kind = .type_mismatch },
    };
    for (cases) |case| {
        var diagnostic: ?Diagnostic = null;
        try std.testing.expectError(error.SemanticError, Program.initWithDiagnostic(std.testing.allocator, case.source, &diagnostic));
        try std.testing.expectEqual(case.kind, diagnostic.?.type_check.kind);
    }
}

test "procedure return contracts distinguish void calls from values" {
    var program = try Program.init(std.testing.allocator,
        \\main :: () -> u8 {
        \\    (prepare());
        \\    if true { return 42; } else { return 0; }
        \\}
        \\prepare :: () -> void { return; }
    );
    defer program.deinit();
    try std.testing.expectEqual(Value{ .integer = 42 }, try program.run("main", &.{}, null));

    const cases = [_]struct { source: [:0]const u8, kind: @FieldType(sema.ScalarDiagnostic, "kind") }{
        .{ .source = "main :: (flag: bool) -> u8 { if flag { return 1; } }", .kind = .missing_return },
        .{ .source = "main :: () -> u8 { return prepare(); } prepare :: () -> void {}", .kind = .void_value },
    };
    for (cases) |case| {
        var diagnostic: ?Diagnostic = null;
        try std.testing.expectError(error.SemanticError, Program.initWithDiagnostic(std.testing.allocator, case.source, &diagnostic));
        try std.testing.expectEqual(case.kind, diagnostic.?.type_check.kind);
    }
}

test "ordinary programs check record layouts alongside constants and procedures" {
    var program = try Program.init(std.testing.allocator,
        \\Node :: struct { next: *Node, data: Payload }
        \\answer :: 6 * 7;
        \\main :: () -> u64 { return answer; }
        \\Payload :: struct { code: u8 }
    );
    defer program.deinit();
    const types = program.checked.record_types;
    try std.testing.expectEqual(@as(usize, 2), types.records.len);
    try std.testing.expectEqual(@as(usize, @sizeOf(*u8)), types.records[0].fields[1].offset);
    try std.testing.expectEqual(@import("records.zig").recordId(1), types.records[0].fields[1].type_id);
    try std.testing.expectEqual(Value{ .integer = 42 }, try program.run("main", &.{}, null));

    const source = "Broken :: struct { field: *Missing } main :: () {}";
    var diagnostic: ?Diagnostic = null;
    try std.testing.expectError(error.SemanticError, Program.initWithDiagnostic(std.testing.allocator, source, &diagnostic));
    const failure = diagnostic.?.type_check;
    try std.testing.expectEqual(.invalid_record, failure.kind);
    try std.testing.expectEqual(error.UnknownFieldType, failure.record_error.?);
    try std.testing.expectEqualStrings("Missing", source[failure.span.start..failure.span.end]);
}

test "record values support nested construction, field reads and calls" {
    var program = try Program.init(std.testing.allocator,
        \\Player :: struct { active: bool, stats: Stats }
        \\Stats :: struct { score: u8, rank: u8 }
        \\make :: () -> Player {
        \\    return Player { stats: Stats { rank: 1, score: 41 }, active: true };
        \\}
        \\score :: (player: Player) -> u8 { return 1 + player.stats.score; }
        \\main :: () -> u8 { return score(make()); }
    );
    defer program.deinit();
    try std.testing.expectEqual(Value{ .integer = 42 }, try program.run("main", &.{}, null));
    try std.testing.expectError(error.AggregateResultRequiresArena, program.run("make", &.{}, null));
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const player = try program.runInArena("make", &.{}, null, &arena);
    try std.testing.expectEqual(Value{ .boolean = true }, player.record.fields[0]);
    try std.testing.expectEqual(Value{ .integer = 41 }, player.record.fields[1].record.fields[0]);
}

test "record values diagnose invalid construction and mismatched nominal types" {
    const tests = [_]struct { source: [:0]const u8, kind: @FieldType(sema.ScalarDiagnostic, "kind") }{
        .{ .source = "A :: struct { x: u8 } main :: () -> A { return A {}; }", .kind = .missing_initializer },
        .{ .source = "A :: struct { x: u8 } main :: () -> A { return A { x: 1, x: 2 }; }", .kind = .duplicate_initializer },
        .{ .source = "A :: struct { x: u8 } main :: () -> A { return A { y: 1 }; }", .kind = .unknown_field },
        .{ .source = "A :: struct { x: u8 } main :: () -> A { return A { x: 256 }; }", .kind = .out_of_range },
        .{ .source = "A :: struct { x: u8 } B :: struct { x: u8 } main :: () -> A { return B { x: 1 }; }", .kind = .type_mismatch },
    };
    for (tests) |case| {
        var diagnostic: ?Diagnostic = null;
        try std.testing.expectError(error.SemanticError, Program.initWithDiagnostic(std.testing.allocator, case.source, &diagnostic));
        try std.testing.expectEqual(case.kind, diagnostic.?.type_check.kind);
    }
}

test "nested field writes preserve record copies and check compound arithmetic" {
    var program = try Program.init(std.testing.allocator,
        \\Player :: struct { stats: Stats }
        \\Stats :: struct { score: u8, rank: u8 }
        \\make :: () -> Player { return Player { stats: Stats { score: 20, rank: 1 } }; }
        \\main :: () -> u8 {
        \\    original := make();
        \\    copy := original;
        \\    (copy.stats).score += 1;
        \\    copy.stats.rank = 2;
        \\    return original.stats.score + original.stats.rank + copy.stats.score;
        \\}
        \\overflow :: () -> u8 {
        \\    player := make();
        \\    player.stats.score = 255;
        \\    player.stats.score += 1;
        \\    return player.stats.score;
        \\}
    );
    defer program.deinit();
    try std.testing.expectEqual(Value{ .integer = 42 }, try program.run("main", &.{}, null));
    try std.testing.expectError(error.IntegerOverflow, program.run("overflow", &.{}, null));

    const source = "A :: struct { x: u8 } make :: () -> A { return A { x: 1 }; } main :: () { make().x = 2; }";
    var diagnostic: ?Diagnostic = null;
    try std.testing.expectError(error.SemanticError, Program.initWithDiagnostic(std.testing.allocator, source, &diagnostic));
    const failure = diagnostic.?.type_check;
    try std.testing.expectEqual(.invalid_assignment, failure.kind);
    try std.testing.expectEqualStrings("make().x", source[failure.span.start..failure.span.end]);
}

test "named constant calls run checked procedures and preserve their declared result type" {
    var program = try Program.init(std.testing.allocator,
        \\answer :: twice(seed);
        \\seed :: count_down(3);
        \\main :: () -> u64 { return 30 + answer; }
        \\twice :: (n: u64) -> u64 { return n + n; }
        \\count_down :: (n: u64) -> u64 {
        \\    if n == 0 { return 0; }
        \\    return n + count_down(n - 1);
        \\}
    );
    defer program.deinit();
    try std.testing.expectEqual(Value{ .integer = 42 }, try program.run("main", &.{}, null));
}

test "typed integer constant expressions compose calls, values and forward aliases" {
    var program = try Program.init(std.testing.allocator,
        \\alias :: answer;
        \\answer :: twice(20) + offset;
        \\offset :: 5 - 3;
        \\main :: () -> u64 {
        \\    if 42 == alias { return alias; }
        \\    return 0;
        \\}
        \\twice :: (n: u64) -> u64 { return n + n; }
    );
    defer program.deinit();
    try std.testing.expectEqual(Value{ .integer = 42 }, try program.run("main", &.{}, null));
}

test "typed constants retain owned strings and nested records after evaluation" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const label, const payload = blk: {
        var program = try Program.init(std.testing.allocator,
            \\Stats :: struct { score: u64 }
            \\Player :: struct { stats: Stats, ready: bool }
            \\enabled :: compare();
            \\compare :: () -> bool { return "go" == "go"; }
            \\message :: make_message();
            \\make_message :: () -> string { return "build\nready"; }
            \\saved :: make();
            \\make :: () -> Player { return Player { ready: enabled, stats: Stats { score: 42 } }; }
            \\label :: () -> string { if saved.ready { return message; } return ""; }
            \\payload :: () -> Player { return saved; }
        );
        defer program.deinit();
        break :blk .{
            try program.runInArena("label", &.{}, null, &arena),
            try program.runInArena("payload", &.{}, null, &arena),
        };
    };
    try std.testing.expectEqualStrings("build\nready", label.string);
    try std.testing.expectEqual(Value{ .integer = 42 }, payload.record.fields[0].record.fields[0]);
    try std.testing.expectEqual(Value{ .boolean = true }, payload.record.fields[1]);
}

test "explicit external declarations require an available host implementation" {
    const allocator = std.testing.allocator;
    const declared = [_][]const u8{"read"};
    var program = try Program.initWithExternals(
        allocator,
        "read :: () -> u64 {} main :: () -> u64 { return read(); }",
        .native,
        null,
        &declared,
    );
    defer program.deinit();
    try std.testing.expectError(error.ExternalUnavailable, program.run("main", &.{}, null));

    var diagnostic: ?Diagnostic = null;
    try std.testing.expectError(error.SemanticError, Program.initWithExternals(
        allocator,
        "read :: () -> u64 {} result :: read();",
        .native,
        &diagnostic,
        &declared,
    ));
    try std.testing.expectEqual(.constant_execution, diagnostic.?.type_check.kind);
    try std.testing.expectEqual(error.ExternalUnavailable, diagnostic.?.type_check.execution_error.?);

    try std.testing.expectError(error.SemanticError, Program.initWithExternals(
        allocator,
        "read :: () -> u64 { return 0; }",
        .native,
        &diagnostic,
        &declared,
    ));
    try std.testing.expectEqual(.invalid_external, diagnostic.?.type_check.kind);
}

test "single and many pointer types resolve and preserve identities at host boundaries" {
    const Echo = struct {
        fn call(_: *const anyopaque, name: []const u8, arguments: []const Value, _: ?Ast.Span) RunError!?Value {
            if (!std.mem.eql(u8, name, "identity")) return null;
            return arguments[0];
        }
    };
    var program = try Program.initWithExternals(
        std.testing.allocator,
        \\Node :: struct { next: *Node, bytes: [*many]u8 }
        \\identity :: (node: *Node) -> *Node {}
        \\main :: () -> u64 { return 0; }
    ,
        .native,
        null,
        &.{"identity"},
    );
    defer program.deinit();

    const descriptor = program.checked.record_types.records[0];
    const single_id = descriptor.fields[0].type_id;
    const many_id = descriptor.fields[1].type_id;
    try std.testing.expectEqual(.single, program.checked.record_types.pointer(@backingInt(single_id)).?.kind);
    try std.testing.expectEqual(.many, program.checked.record_types.pointer(@backingInt(many_id)).?.kind);

    const pointer_value: Value = .{ .pointer = .{ .type_id = single_id, .address = 0x1234 } };
    try std.testing.expectEqual(pointer_value, try program.run("identity", &.{pointer_value}, .{ .context = &program, .call = Echo.call }));
    const wrong_pointer: Value = .{ .pointer = .{ .type_id = many_id, .address = 0x1234 } };
    try std.testing.expectError(error.InvalidArguments, program.run("identity", &.{wrong_pointer}, .{ .context = &program, .call = Echo.call }));
}

test "many pointer indexing typechecks while the interpreter declines unsafe access" {
    const Memory = struct {
        fn bytes(_: *const anyopaque, name: []const u8, _: []const Value, _: ?Ast.Span) RunError!?Value {
            if (!std.mem.eql(u8, name, "bytes")) return null;
            return .{ .pointer = .{ .type_id = @fromBackingInt(records.pointer_base), .address = 0x1000 } };
        }
    };
    var program = try Program.initWithExternals(
        std.testing.allocator,
        \\bytes :: () -> [*many]u8 {}
        \\read :: (index: u64) -> u8 { return bytes()[index]; }
        \\main :: () -> u64 { return 0; }
    ,
        .native,
        null,
        &.{"bytes"},
    );
    defer program.deinit();
    try std.testing.expectError(
        error.PointerAccessUnavailable,
        program.run("read", &.{.{ .integer = 0 }}, .{ .context = &program, .call = Memory.bytes }),
    );

    try std.testing.expectError(error.SemanticError, Program.initWithDiagnostic(
        std.testing.allocator,
        \\read :: (pointer: *u8, index: u64) -> u8 { return pointer[index]; }
        \\main :: () -> u64 { return 0; }
    ,
        null,
    ));
}

test "closed enum values check and preserve their variant payloads" {
    var program = try Program.init(std.testing.allocator,
        \\Message :: enum { Ready, Reading(value: u8, label: string) }
        \\initial :: make();
        \\make :: () -> Message { return .Reading(42, "ready"); }
        \\main :: () -> bool {
        \\    ready: Message = .Ready;
        \\    reading: Message = initial;
        \\    return reading == .Reading(42, "ready") && reading != .Reading(43, "ready") && ready != reading;
        \\}
    );
    defer program.deinit();
    try std.testing.expectEqual(Value{ .boolean = true }, try program.run("main", &.{}, null));
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const value = try program.runInArena("make", &.{}, null, &arena);
    try std.testing.expectEqual(@as(usize, 1), value.enumeration.variant);
    try std.testing.expectEqual(Value{ .integer = 42 }, value.enumeration.payload[0]);
    try std.testing.expectEqualStrings("ready", value.enumeration.payload[1].string);
}

test "enum declarations and constructors report invalid variants and payloads" {
    const cases = [_]struct { source: [:0]const u8, kind: @FieldType(sema.ScalarDiagnostic, "kind") }{
        .{ .source = "Status :: enum { Ready, Ready }", .kind = .duplicate_variant },
        .{ .source = "Status :: enum { Data(x: u8, x: u8) }", .kind = .duplicate_payload_name },
        .{ .source = "Status :: enum { Ready } main :: () -> Status { return .Missing; }", .kind = .unknown_variant },
        .{ .source = "Status :: enum { Data(x: u8) } main :: () -> Status { return .Data; }", .kind = .argument_count },
        .{ .source = "Status :: enum { Data(x: u8) } main :: () -> Status { return .Data(256); }", .kind = .out_of_range },
        .{ .source = "A :: enum { Ready } B :: enum { Ready } a :: () -> A { return .Ready; } b :: () -> B { return a(); }", .kind = .type_mismatch },
    };
    for (cases) |case| {
        var diagnostic: ?Diagnostic = null;
        try std.testing.expectError(error.SemanticError, Program.initWithDiagnostic(std.testing.allocator, case.source, &diagnostic));
        try std.testing.expectEqual(case.kind, diagnostic.?.type_check.kind);
    }
}

test "enum match evaluates guards, binds nested payloads and yields values" {
    var program = try Program.init(std.testing.allocator,
        \\Reading :: enum { Number(value: i64) }
        \\Message :: enum { Empty, Wrapped(inner: Reading) }
        \\describe :: (message: Message) -> i64 {
        \\    return match message {
        \\        .Wrapped(.Number(-1)) => 9,
        \\        .Wrapped(.Number(value)) if value > 10 => { result := value + 1; result },
        \\        .Wrapped(.Number(value)) => value,
        \\        .Empty => { return 0; },
        \\    };
        \\}
        \\answer :: describe(.Wrapped(.Number(41)));
        \\main :: () -> i64 { return answer; }
        \\negative :: () -> i64 { return describe(.Wrapped(.Number(-1))); }
        \\small :: () -> i64 { return describe(.Wrapped(.Number(2))); }
        \\empty :: () -> i64 { return describe(.Empty); }
    );
    defer program.deinit();
    try std.testing.expectEqual(Value{ .integer = 42 }, try program.run("main", &.{}, null));
    try std.testing.expectEqual(Value{ .integer = 9 }, try program.run("negative", &.{}, null));
    try std.testing.expectEqual(Value{ .integer = 2 }, try program.run("small", &.{}, null));
    try std.testing.expectEqual(Value{ .integer = 0 }, try program.run("empty", &.{}, null));
}

test "guarded match arms do not prove exhaustiveness" {
    const source =
        \\Status :: enum { Ready, Value(n: u8) }
        \\main :: (status: Status) -> u8 {
        \\    return match status { .Ready => 0, .Value(n) if n != 0 => n };
        \\}
    ;
    var diagnostic: ?Diagnostic = null;
    try std.testing.expectError(error.SemanticError, Program.initWithDiagnostic(std.testing.allocator, source, &diagnostic));
    try std.testing.expectEqual(.non_exhaustive_match, diagnostic.?.type_check.kind);
}

test "partial patterns cover nested enum and boolean products across arms" {
    var program = try Program.init(std.testing.allocator,
        \\Flag :: enum { Off, On(value: bool) }
        \\Pair :: enum { Of(flag: Flag, enabled: bool) }
        \\pick :: (pair: Pair) -> u8 {
        \\    return match pair {
        \\        .Of(.Off, _) => 0,
        \\        .Of(.On(true), _) => 42,
        \\        .Of(.On(false), true) => 1,
        \\        .Of(.On(false), false) => 2,
        \\    };
        \\}
        \\main :: () -> u8 { return pick(.Of(.On(true), false)); }
    );
    defer program.deinit();
    try std.testing.expectEqual(Value{ .integer = 42 }, try program.run("main", &.{}, null));

    const incomplete =
        \\Pair :: enum { Of(left: bool, right: bool) }
        \\pick :: (pair: Pair) -> u8 {
        \\    return match pair { .Of(true, _) => 1, .Of(_, true) => 2 };
        \\}
    ;
    var diagnostic: ?Diagnostic = null;
    try std.testing.expectError(error.SemanticError, Program.initWithDiagnostic(std.testing.allocator, incomplete, &diagnostic));
    try std.testing.expectEqual(.non_exhaustive_match, diagnostic.?.type_check.kind);
}

test "match payload names are local to an arm" {
    const source =
        \\Status :: enum { Ready, Value(n: u8) }
        \\main :: (status: Status) -> u8 {
        \\    return match status { .Value(n) => n, .Ready => n };
        \\}
    ;
    var diagnostic: ?Diagnostic = null;
    try std.testing.expectError(error.SemanticError, Program.initWithDiagnostic(std.testing.allocator, source, &diagnostic));
    const span = diagnostic.?.resolution.unknown_name;
    try std.testing.expectEqualStrings("n", source[span.start..span.end]);
}

test "trim and lowercase builtins work on strings and byte slices, piped or called" {
    var program = try Program.init(std.testing.allocator,
        \\main :: () -> u64 {
        \\    text := "  AbC\t" |> trim |> lowercase;
        \\    bytes: []u8 = fill_slice(4, 0);
        \\    bytes[0] = ' ';
        \\    bytes[1] = 'X';
        \\    bytes[2] = 'Y';
        \\    bytes[3] = ' ';
        \\    lowered := lowercase(trim(bytes));
        \\    return u64(text.len) * 1000 + u64(text[0]) * 10 + u64(text[2]) +
        \\        u64(lowered[0]) + u64(lowered[1]) * 10 + u64(bytes[1]);
        \\}
    );
    defer program.deinit();
    // text = "abc" (len 3, 'a'=97, 'c'=99); lowered = "xy" (120 + 121*10);
    // bytes[1] must still be 'X' (88): lowercase copies, never mutates.
    // 3000 + 970 + 99 + 120 + 1210 + 88 = 5487
    try std.testing.expectEqual(Value{ .integer = 5487 }, try program.run("main", &.{}, null));

    var diagnostic: ?Diagnostic = null;
    try std.testing.expectError(error.SemanticError, Program.initWithDiagnostic(std.testing.allocator, "main :: () -> u64 { values: []u64 = fill_slice(1, 0); return u64((values |> trim).len); }", &diagnostic));
    try std.testing.expectError(error.SemanticError, Program.initWithDiagnostic(std.testing.allocator, "main :: () -> u64 { bytes: [2]u8 = [65, 66]; return u64((bytes |> lowercase).len); }", &diagnostic));
}

test "bytes_to_string freezes a byte slice as a string" {
    var program = try Program.init(std.testing.allocator,
        \\main :: () -> u64 {
        \\    bytes: []u8 = fill_slice(3, 0);
        \\    bytes[0] = 'k';
        \\    bytes[1] = 'o';
        \\    bytes[2] = '!';
        \\    text := bytes_to_string(bytes);
        \\    if text == "ko!" { return u64(text.len) * 10 + u64(text[1]); }
        \\    return 0;
        \\}
    );
    defer program.deinit();
    try std.testing.expectEqual(Value{ .integer = 30 + 111 }, try program.run("main", &.{}, null));

    var diagnostic: ?Diagnostic = null;
    try std.testing.expectError(error.SemanticError, Program.initWithDiagnostic(std.testing.allocator, "main :: () -> u64 { text := \"ko\"; return u64((bytes_to_string(text)).len); }", &diagnostic));
}

test "builtins are pipelinable with their first argument supplied by the pipe" {
    var program = try Program.init(std.testing.allocator,
        \\main :: () -> u64 {
        \\    values: []u64 = 3 |> fill_slice(7);
        \\    values[1] = 42;
        \\    data: [*many]u64 = values |> raw_data;
        \\    view: []u64 = data |> slice_from_parts(2);
        \\    casted: u64 = 42 |> u64;
        \\    return casted + view[0] + view[1];
        \\}
    );
    defer program.deinit();
    try std.testing.expectEqual(Value{ .integer = 91 }, try program.run("main", &.{}, null));
}

test "indexed slice loops bind element and index, other counts are rejected" {
    var program = try Program.init(std.testing.allocator,
        \\main :: () -> u64 {
        \\    values: []u64 = fill_slice(3, 0);
        \\    values[0] = 10;
        \\    values[1] = 20;
        \\    values[2] = 30;
        \\    total: u64 = 0;
        \\    for value, index in values { total += value * (index + 1); }
        \\    return total;
        \\}
    );
    defer program.deinit();
    try std.testing.expectEqual(Value{ .integer = 140 }, try program.run("main", &.{}, null));

    var diagnostic: ?Diagnostic = null;
    try std.testing.expectError(error.SemanticError, Program.initWithDiagnostic(std.testing.allocator, "main :: () -> u64 { values: []u64 = fill_slice(1, 0); for a, b, c in values { return a; } return 0; }", &diagnostic));
    try std.testing.expectEqual(.slice_binding_count, diagnostic.?.type_check.kind);
    try std.testing.expectError(error.SemanticError, Program.initWithDiagnostic(std.testing.allocator, "main :: () -> u64 { for a, b in 0..3 { return a; } return 0; }", &diagnostic));
    try std.testing.expectEqual(.range_binding_count, diagnostic.?.type_check.kind);
}

test "range loops use half-open checked bounds in compile-time execution" {
    var program = try Program.init(std.testing.allocator,
        \\sum :: (limit: u8) -> u8 {
        \\    total: u8 = 0;
        \\    for index in (0..limit) {
        \\        if index == 2 { continue; }
        \\        if index == 9 { break; }
        \\        total += index;
        \\    }
        \\    for index in 5..4 { total += 100; }
        \\    return total;
        \\}
        \\upper :: (limit: u8) -> u8 {
        \\    for index in 254..limit { return index; }
        \\    return 0;
        \\}
        \\answer :: sum(8);
        \\main :: () -> u8 { return answer; }
    );
    defer program.deinit();
    try std.testing.expectEqual(Value{ .integer = 26 }, try program.run("main", &.{}, null));
    try std.testing.expectEqual(Value{ .integer = 34 }, try program.run("sum", &.{.{ .integer = 20 }}, null));
    try std.testing.expectEqual(Value{ .integer = 254 }, try program.run("upper", &.{.{ .integer = 255 }}, null));
    try std.testing.expectEqual(Value{ .integer = 0 }, try program.run("upper", &.{.{ .integer = 254 }}, null));
}

test "range checking rejects mismatched bounds and multiple bindings" {
    const cases = [_]struct { source: [:0]const u8, kind: @FieldType(sema.ScalarDiagnostic, "kind") }{
        .{ .source = "main :: (first: u8, last: u64) { for index in first..last {} }", .kind = .type_mismatch },
        .{ .source = "main :: () { for left, right in 0..3 {} }", .kind = .range_binding_count },
    };
    for (cases) |case| {
        var diagnostic: ?Diagnostic = null;
        try std.testing.expectError(error.SemanticError, Program.initWithDiagnostic(std.testing.allocator, case.source, &diagnostic));
        try std.testing.expectEqual(case.kind, diagnostic.?.type_check.kind);
    }
}

test "byte slices retain their length through constants, calls and indexing" {
    var program = try Program.init(std.testing.allocator,
        \\make :: () -> []u8 { return "\x14\x16"; }
        \\stored :: make();
        \\sum :: (items: []u8) -> u8 {
        \\    total: u8 = 0;
        \\    for value in items { total += value; }
        \\    return total;
        \\}
        \\forward :: (value: !?[]u8) -> !?[]u8 { return try value; }
        \\at :: (index: i64) -> u8 { return stored[index]; }
        \\length :: () -> u64 { return stored.len; }
        \\answer :: sum(stored);
        \\main :: () -> u8 { return answer; }
    );
    defer program.deinit();
    const expectEqual = std.testing.expectEqual;
    try expectEqual(Value{ .integer = 42 }, try program.run("main", &.{}, null));
    try expectEqual(Value{ .integer = 22 }, try program.run("at", &.{.{ .integer = 1 }}, null));
    try expectEqual(Value{ .integer = 2 }, try program.run("length", &.{}, null));
    try expectEqual(Value.absent, try program.run("forward", &.{.absent}, null));
    try expectEqual(Value.failure, try program.run("forward", &.{.failure}, null));
    try std.testing.expectError(error.IndexOutOfBounds, program.run("at", &.{.{ .integer = -1 }}, null));
    try std.testing.expectError(error.IndexOutOfBounds, program.run("at", &.{.{ .integer = 2 }}, null));
}

test "sub-slices preserve element type and check both endpoints" {
    var program = try Program.init(std.testing.allocator,
        \\make :: () -> []u8 { return "x*yz"; }
        \\part :: cut(make(), 1, 3);
        \\cut :: (items: []u8, begin: i64, end: i64) -> []u8 {
        \\    return items[(begin..end)];
        \\}
        \\main :: () -> u8 { return part[0]; }
        \\empty :: () -> u64 { return part[2..2].len; }
        \\reverse :: () -> u64 { return part[1..0].len; }
        \\negative :: () -> u64 { return part[-1..1].len; }
        \\too_long :: () -> u64 { return part[0..3].len; }
        \\text :: () -> string { return "left42right"[4..6]; }
    );
    defer program.deinit();
    try std.testing.expectEqual(Value{ .integer = 42 }, try program.run("main", &.{}, null));
    try std.testing.expectEqual(Value{ .integer = 0 }, try program.run("empty", &.{}, null));
    for ([_][]const u8{ "reverse", "negative", "too_long" }) |entry|
        try std.testing.expectError(error.IndexOutOfBounds, program.run(entry, &.{}, null));
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try program.runInArena("text", &.{}, null, &arena);
    try std.testing.expectEqualStrings("42", result.string);
}

test "float values use the declared precision through records and constants" {
    var program = try Program.init(std.testing.allocator,
        \\Stats :: struct { total: f64 }
        \\compute :: () -> f64 {
        \\    stats := Stats { total: 4.05e1 };
        \\    stats.total += 1.5;
        \\    return stats.total;
        \\}
        \\answer :: compute();
        \\main :: () -> f64 { return answer; }
        \\rounded :: () -> f32 {
        \\    value: f32 = 16777216;
        \\    return value + 1;
        \\}
        \\literal :: () -> f64 { return 1 + 0.5; }
        \\negative :: (x: f64) -> bool { return -x < 0; }
    );
    defer program.deinit();
    try std.testing.expectEqual(Value{ .float = 42 }, try program.run("main", &.{}, null));
    try std.testing.expectEqual(Value{ .float = 16_777_216 }, try program.run("rounded", &.{}, null));
    try std.testing.expectEqual(Value{ .float = 1.5 }, try program.run("literal", &.{}, null));
    try std.testing.expectEqual(Value{ .boolean = true }, try program.run("negative", &.{.{ .float = 1 }}, null));
}

test "float checking rejects lossy integers, malformed exponents and concrete width mismatches" {
    const tests = [_]struct { source: [:0]const u8, kind: @FieldType(sema.ScalarDiagnostic, "kind") }{
        .{ .source = "main :: () -> f32 { return 16777217; }", .kind = .inexact_integer_to_float },
        .{ .source = "main :: () -> f32 { return 1e100; }", .kind = .out_of_range },
        .{ .source = "main :: () -> f64 { return 1e_2; }", .kind = .invalid_float },
        .{ .source = "main :: (a: f32, b: f64) -> f32 { return a + b; }", .kind = .type_mismatch },
    };
    for (tests) |case| {
        var diagnostic: ?Diagnostic = null;
        try std.testing.expectError(error.SemanticError, Program.initWithDiagnostic(std.testing.allocator, case.source, &diagnostic));
        try std.testing.expectEqual(case.kind, diagnostic.?.type_check.kind);
    }
}

test "explicit conversions work at compile time and runtime" {
    var program = try Program.init(std.testing.allocator,
        \\answer :: u8(42.875);
        \\maximum :: u64(18446744073709551615);
        \\main :: () -> u8 { return answer; }
        \\rounded :: () -> f32 { return f32(16777217); }
        \\largest :: () -> u64 { return maximum; }
        \\narrow :: (value: u64) -> u8 { return u8(value); }
        \\narrow_float :: (value: f64) -> f32 { return f32(value); }
        \\truncate :: (value: f64) -> i8 { return i8(value); }
    );
    defer program.deinit();
    const expectEqual = std.testing.expectEqual;
    try expectEqual(Value{ .integer = 42 }, try program.run("main", &.{}, null));
    try expectEqual(Value{ .float = 16_777_216 }, try program.run("rounded", &.{}, null));
    try expectEqual(Value{ .integer = std.math.maxInt(u64) }, try program.run("largest", &.{}, null));
    try expectEqual(Value{ .integer = -42 }, try program.run("truncate", &.{.{ .float = -42.75 }}, null));
    try std.testing.expectError(error.IntegerOverflow, program.run("narrow", &.{.{ .integer = 256 }}, null));
    try std.testing.expectError(error.IntegerOverflow, program.run("truncate", &.{.{ .float = std.math.nan(f64) }}, null));
    try std.testing.expectError(error.IntegerOverflow, program.run("truncate", &.{.{ .float = 128.0 }}, null));
    try std.testing.expectError(error.FloatOverflow, program.run("narrow_float", &.{.{ .float = 1e100 }}, null));
}

test "numeric conversion uses the predeclared name only when it is not shadowed" {
    var program = try Program.init(std.testing.allocator,
        \\u8 :: (n: u64) -> u64 { return n + 1; }
        \\main :: () -> u64 { return u8(41); }
    );
    defer program.deinit();
    try std.testing.expectEqual(Value{ .integer = 42 }, try program.run("main", &.{}, null));

    const cases = [_]struct { source: [:0]const u8, kind: @FieldType(sema.ScalarDiagnostic, "kind") }{
        .{ .source = "main :: () -> u8 { return u8(256); }", .kind = .out_of_range },
        .{ .source = "main :: () -> u8 { return u8(true); }", .kind = .expected_numeric },
        .{ .source = "main :: () -> u8 { return u8(); }", .kind = .argument_count },
        .{ .source = "value :: i8(999.0);", .kind = .constant_execution },
    };
    for (cases) |case| {
        var diagnostic: ?Diagnostic = null;
        try std.testing.expectError(error.SemanticError, Program.initWithDiagnostic(std.testing.allocator, case.source, &diagnostic));
        try std.testing.expectEqual(case.kind, diagnostic.?.type_check.kind);
    }
}

test "defer evaluates at scope exit in reverse order across loop control and return" {
    const Trace = struct {
        entries: [5]i128 = undefined,
        count: usize = 0,

        fn note(context: *const anyopaque, name: []const u8, arguments: []const Value, _: ?Ast.Span) RunError!?Value {
            if (!std.mem.eql(u8, name, "note")) return null;
            const self: *@This() = @ptrCast(@alignCast(@constCast(context)));
            if (self.count == self.entries.len) return error.InvalidHostCall;
            self.entries[self.count] = arguments[0].integer;
            self.count += 1;
            return .unit;
        }
    };
    var trace: Trace = .{};
    var program = try Program.initWithExternals(
        std.testing.allocator,
        \\note :: (value: u64) {}
        \\main :: () -> u64 {
        \\    value: u64 = 1;
        \\    defer note(value);
        \\    defer note(9);
        \\    end: u64 = 4;
        \\    for i in 0..end {
        \\        defer note(i);
        \\        if i == 1 { continue; }
        \\        if i == 2 { break; }
        \\    }
        \\    value = 42;
        \\    return value;
        \\}
    ,
        .native,
        null,
        &.{"note"},
    );
    defer program.deinit();
    try std.testing.expectEqual(Value{ .integer = 42 }, try program.run("main", &.{}, .{ .context = &trace, .call = Trace.note }));
    try std.testing.expectEqualSlices(i128, &.{ 0, 1, 2, 9, 42 }, trace.entries[0..trace.count]);
}

test "defer rejects a return from its enclosing procedure" {
    var diagnostic: ?Diagnostic = null;
    try std.testing.expectError(error.SemanticError, Program.initWithDiagnostic(
        std.testing.allocator,
        "main :: () -> u64 { defer if true { return 1; }; return 42; }",
        &diagnostic,
    ));
    try std.testing.expectEqual(.defer_control_transfer, diagnostic.?.type_check.kind);
}

test "references to local storage cannot escape their procedure" {
    const allocator = std.testing.allocator;
    const escaping = [_][:0]const u8{
        // Direct return of a local's address.
        "main :: () -> *u64 { x: u64 = 1; return &x; }",
        // Return through a local binding.
        "main :: () -> *u64 { x: u64 = 1; p: *u64 = &x; return p; }",
        // Return through a borrowed call result.
        "identity :: (p: *u64) -> *u64 { return p; } main :: () -> *u64 { x: u64 = 1; return identity(&x); }",
        // Store into a record field.
        "Holder :: struct { slot: *u64 } main :: () -> u64 { x: u64 = 1; h: Holder = Holder { slot: &x }; return h.slot.*; }",
        // Store through a slice element.
        "main :: () -> u64 { x: u64 = 1; slots: [] *u64 = fill_slice(1, &x); return slots[0].*; }",
        // Return a view of a local array.
        "main :: () -> []u64 { rows: [2]u64 = [1, 2]; return rows[0..2]; }",
    };
    for (escaping) |source| {
        var diagnostic: ?Diagnostic = null;
        try std.testing.expectError(error.SemanticError, Program.initWithDiagnostic(allocator, source, &diagnostic));
        try std.testing.expectEqual(.local_reference_escape, diagnostic.?.type_check.kind);
    }

    // Borrowing locally, reading a scalar back out, returning caller-allocated
    // storage, and returning a parameter reference all stay legal.
    const allowed = [_][:0]const u8{
        "main :: () -> u64 { x: u64 = 40; p: *u64 = &x; p.* += 2; return x; }",
        "identity :: (p: *u64) -> *u64 { return p; } main :: () -> u64 { x: u64 = 42; return identity(&x).*; }",
        "make :: () -> []u64 { return fill_slice(2, 0); } main :: () -> u64 { view := make(); return view.len; }",
    };
    for (allowed) |source| {
        var program = try Program.init(allocator, source);
        defer program.deinit();
    }
}

test "pipeline evaluates its input once before explicit arguments" {
    const Trace = struct {
        values: [2]i128 = undefined,
        count: usize = 0,

        fn observe(context: *const anyopaque, name: []const u8, arguments: []const Value, _: ?Ast.Span) RunError!?Value {
            if (!std.mem.eql(u8, name, "observe")) return null;
            const trace: *@This() = @ptrCast(@alignCast(@constCast(context)));
            if (trace.count == trace.values.len) return error.InvalidHostCall;
            trace.values[trace.count] = arguments[0].integer;
            trace.count += 1;
            return arguments[0];
        }
    };
    var trace: Trace = .{};
    var program = try Program.initWithExternals(
        std.testing.allocator,
        \\observe :: (n: u64) -> u64 {}
        \\add :: (left: u64, right: u64) -> u64 { return left + right; }
        \\double :: (n: u64) -> u64 { return n + n; }
        \\main :: () -> u64 { return observe(20) |> add(observe(1)) |> double; }
    ,
        .native,
        null,
        &.{"observe"},
    );
    defer program.deinit();
    try std.testing.expectEqual(Value{ .integer = 42 }, try program.run("main", &.{}, .{ .context = &trace, .call = Trace.observe }));
    try std.testing.expectEqualSlices(i128, &.{ 20, 1 }, trace.values[0..trace.count]);
}

test "pipelines support compile-time calls and keep the first parameter check" {
    var program = try Program.init(std.testing.allocator,
        \\Choice :: enum { Number(n: u8) }
        \\make :: (n: u8) -> Choice { return n |> .Number; }
        \\extract :: (item: Choice) -> u8 { return match item { .Number(n) => n }; }
        \\answer :: 42.75 |> u8 |> make |> extract;
        \\main :: () -> u8 { return answer; }
    );
    defer program.deinit();
    try std.testing.expectEqual(Value{ .integer = 42 }, try program.run("main", &.{}, null));

    const cases = [_]struct { source: [:0]const u8, kind: @FieldType(sema.ScalarDiagnostic, "kind") }{
        .{ .source = "f :: (n: u8) -> u8 { return n; } main :: () -> u8 { return true |> f; }", .kind = .type_mismatch },
        .{ .source = "f :: (a: u8, b: u8) -> u8 { return a; } main :: () -> u8 { return 1 |> f; }", .kind = .argument_count },
    };
    for (cases) |case| {
        var diagnostic: ?Diagnostic = null;
        try std.testing.expectError(error.SemanticError, Program.initWithDiagnostic(std.testing.allocator, case.source, &diagnostic));
        try std.testing.expectEqual(case.kind, diagnostic.?.type_check.kind);
    }
}

test "ordinary procedures construct distinct absent, successful and failed values" {
    var program = try Program.init(std.testing.allocator,
        \\read :: (mode: u8) -> !?u8 {
        \\    return if mode == 0 { none } else if mode == 1 { 42 } else { fail("read failed") };
        \\}
        \\propagate :: () -> !?u8 { return try read(2); }
        \\summary :: (mode: u8) -> u8 {
        \\    result: ?u8 = read(mode) or return 7;
        \\    if result |value| { return value; }
        \\    return 0;
        \\}
        \\answer :: summary(1);
        \\main :: () -> u8 { return answer; }
    );
    defer program.deinit();
    const expectEqual = std.testing.expectEqual;
    try expectEqual(Value{ .integer = 42 }, try program.run("main", &.{}, null));
    try expectEqual(Value{ .integer = 0 }, try program.run("summary", &.{.{ .integer = 0 }}, null));
    try expectEqual(Value{ .integer = 7 }, try program.run("summary", &.{.{ .integer = 2 }}, null));
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const propagated = try program.runInArena("propagate", &.{}, null, &arena);
    try std.testing.expectEqualStrings("read failed", propagated.failure_message);
}

test "optional and failure constructors require compatible contexts" {
    const cases = [_]struct { source: [:0]const u8, kind: @FieldType(sema.ScalarDiagnostic, "kind") }{
        .{ .source = "main :: () -> u8 { return none; }", .kind = .expected_optional },
        .{ .source = "main :: () -> ?u8 { return fail(\"bad\"); }", .kind = .expected_fallible },
        .{ .source = "main :: () -> !u8 { return none; }", .kind = .expected_optional },
        .{ .source = "main :: () -> !u8 { return fail(42); }", .kind = .type_mismatch },
    };
    for (cases) |case| {
        var diagnostic: ?Diagnostic = null;
        try std.testing.expectError(error.SemanticError, Program.initWithDiagnostic(std.testing.allocator, case.source, &diagnostic));
        try std.testing.expectEqual(case.kind, diagnostic.?.type_check.kind);
    }
}

test "checked output records wrapper construction for native lowering" {
    var program = try Program.init(std.testing.allocator,
        \\present :: () -> !?u8 { return 42; }
        \\absent :: () -> !?u8 { return none; }
        \\lift :: (n: ?u8) -> !?u8 { return n; }
        \\failure :: () -> !?u8 { return fail("error"); }
    );
    defer program.deinit();
    var index: usize = 0;
    const tree = program.forest.tree(program.forest.root(0));
    for (tree.nodes.items(.tag), 0..) |tag, local| {
        if (tag != .return_stmt) continue;
        const node: Ast.NodeId = .{ .file = 0, .index = @intCast(local) };
        const expected = [_]sema.Coercion{
            .{ .present = true, .success = true },
            .{ .success = true },
            .{ .success = true },
            .{},
        };
        try std.testing.expectEqual(expected[index], program.checked.coercionOf(program.forest.child(node)));
        index += 1;
    }
    try std.testing.expectEqual(@as(usize, 4), index);
    try std.testing.expectEqual(Value{ .integer = 42 }, try program.run("present", &.{}, null));
    try std.testing.expectEqual(Value.absent, try program.run("absent", &.{}, null));
}

test "character constants work in arithmetic and payload patterns" {
    var program = try Program.init(std.testing.allocator,
        \\Token :: enum { Code(value: u32) }
        \\needle :: 'λ';
        \\main :: () -> u8 {
        \\    item: Token = .Code(needle);
        \\    return match item { .Code('\u{3bb}') => '\x2a', .Code(_) => 0 };
        \\}
    );
    defer program.deinit();
    try std.testing.expectEqual(Value{ .integer = 42 }, try program.run("main", &.{}, null));

    var diagnostic: ?Diagnostic = null;
    try std.testing.expectError(error.SemanticError, Program.initWithDiagnostic(
        std.testing.allocator,
        "main :: () -> u32 { return 'ab'; }",
        &diagnostic,
    ));
    try std.testing.expectEqual(.invalid_character_literal, diagnostic.?.type_check.kind);
    try std.testing.expectError(error.SemanticError, Program.initWithDiagnostic(
        std.testing.allocator,
        "main :: () -> u8 { return 'λ'; }",
        &diagnostic,
    ));
    try std.testing.expectEqual(.out_of_range, diagnostic.?.type_check.kind);
}

test "constant call cycles, execution errors and typed use are diagnosed" {
    const cases = [_]struct {
        source: [:0]const u8,
        kind: @FieldType(sema.ScalarDiagnostic, "kind"),
        execution_error: ?anyerror = null,
    }{
        .{
            .source = "answer :: get(); get :: () -> u64 { return answer; }",
            .kind = .constant_cycle,
        },
        .{
            .source = "answer :: div(0); div :: (n: u64) -> u64 { return 1 / n; }",
            .kind = .constant_execution,
            .execution_error = error.DivisionByZero,
        },
        .{
            .source = "answer :: get(); get :: () -> u64 { return 42; } main :: () -> u8 { return answer; }",
            .kind = .type_mismatch,
        },
        .{
            .source = "answer :: get() + 1; get :: () -> u8 { return 255; }",
            .kind = .constant_execution,
            .execution_error = error.IntegerOverflow,
        },
        .{
            .source = "answer :: get() + wide(); get :: () -> u8 { return 1; } wide :: () -> u64 { return 1; }",
            .kind = .type_mismatch,
        },
        .{
            .source = "answer :: get(); get :: () -> u64 { return helper(); } helper :: () -> u64 { return true; }",
            .kind = .type_mismatch,
        },
    };
    for (cases) |case| {
        var diagnostic: ?Diagnostic = null;
        try std.testing.expectError(error.SemanticError, Program.initWithDiagnostic(std.testing.allocator, case.source, &diagnostic));
        try std.testing.expectEqual(case.kind, diagnostic.?.type_check.kind);
        try std.testing.expectEqual(case.execution_error, diagnostic.?.type_check.execution_error);
    }
}

test "type-valued procedures compute the same local type as a written annotation" {
    var program = try Program.init(std.testing.allocator,
        \\OptionalOf :: (T: type) -> type { return optional_type(T); }
        \\main :: () -> u64 {
        \\    computed: OptionalOf(u64) = 42;
        \\    written: ?u64 = computed;
        \\    if written |value| { return value; }
        \\    return 0;
        \\}
    );
    defer program.deinit();
    const main_declaration = program.forest.children(program.forest.root(0))[1];
    const body = program.forest.children(program.forest.child(main_declaration))[2];
    const locals = program.forest.children(body);
    try std.testing.expectEqual(program.checked.typeOf(locals[1]), program.checked.typeOf(locals[0]));
    try std.testing.expectEqual(Value{ .integer = 42 }, try program.run("main", &.{}, null));
    try std.testing.expectError(error.CompileTimeProcedure, program.run(
        "OptionalOf",
        &.{.{ .type_value = .{ .integer = .u64 } }},
        null,
    ));
}

test "a local type-producing call cannot read a runtime argument" {
    var diagnostic: ?Diagnostic = null;
    try std.testing.expectError(error.SemanticError, Program.initWithDiagnostic(std.testing.allocator,
        \\Choose :: (present: bool) -> type {
        \\    if present { return u64; }
        \\    return u8;
        \\}
        \\main :: (present: bool) { value: Choose(present) = 42; }
    , &diagnostic));
    try std.testing.expectEqual(.constant_execution, diagnostic.?.type_check.kind);
}

test "computed parameter and return types resolve forward references" {
    var program = try Program.init(std.testing.allocator,
        \\main :: () -> u64 { return score_or_zero(find_score(true)); }
        \\find_score :: (found: bool) -> OptionalOf(u64) {
        \\    if found { return 42; }
        \\    return none;
        \\}
        \\score_or_zero :: (score: OptionalOf(u64)) -> u64 {
        \\    if score |value| { return value; }
        \\    return 0;
        \\}
        \\OptionalOf :: (T: type) -> type { return optional_type(T); }
    );
    defer program.deinit();
    try std.testing.expectEqual(Value{ .integer = 42 }, try program.run("main", &.{}, null));
    try std.testing.expectEqual(Value.absent, try program.run("find_score", &.{.{ .boolean = false }}, null));
}

test "mutually dependent computed signatures report the call closing the cycle" {
    const source =
        \\First :: () -> Second() { return u64; }
        \\Second :: () -> First() { return u64; }
    ;
    var diagnostic: ?Diagnostic = null;
    try std.testing.expectError(error.SemanticError, Program.initWithDiagnostic(std.testing.allocator, source, &diagnostic));
    const failure = diagnostic.?.type_check;
    try std.testing.expectEqual(.signature_cycle, failure.kind);
    try std.testing.expectEqualStrings("First()", source[failure.span.start..failure.span.end]);
}

test "computed signatures can evaluate a procedure with its own computed signature" {
    var program = try Program.init(std.testing.allocator,
        \\main :: () -> Choose() { return 42; }
        \\Choose :: () -> type {
        \\    if Enabled(true) { return u64; }
        \\    return u8;
        \\}
        \\Enabled :: (flag: PassThrough(bool)) -> bool { return flag; }
        \\PassThrough :: (T: type) -> type { return T; }
    );
    defer program.deinit();
    try std.testing.expectEqual(Value{ .integer = 42 }, try program.run("main", &.{}, null));
}

test "computed record identity includes the constructor site and field types" {
    const cases = [_][]const u8{ "Different(u64)", "PairOf(u8)", "Written" };
    for (cases) |parameter| {
        const source = try std.fmt.allocPrintSentinel(std.testing.allocator,
            \\PairOf :: (T: type) -> type {{ return record_type_of("first", T, "second", T); }}
            \\Different :: (T: type) -> type {{ return record_type_of("first", T, "second", T); }}
            \\Written :: struct {{ first: u64, second: u64 }}
            \\PairU64 :: PairOf(u64);
            \\take :: (pair: {s}) {{}}
            \\main :: () {{ take(PairU64 {{ first: 20, second: 22 }}); }}
        , .{parameter}, 0);
        defer std.testing.allocator.free(source);
        var diagnostic: ?Diagnostic = null;
        try std.testing.expectError(error.SemanticError, Program.initWithDiagnostic(std.testing.allocator, source, &diagnostic));
        try std.testing.expectEqual(.type_mismatch, diagnostic.?.type_check.kind);
    }
}

test "duplicate computed field names point to the repeated argument" {
    const source =
        \\Pair :: record_type_of("item", u64, "item", u8);
    ;
    var diagnostic: ?Diagnostic = null;
    try std.testing.expectError(error.SemanticError, Program.initWithDiagnostic(std.testing.allocator, source, &diagnostic));
    const failure = diagnostic.?.type_check;
    try std.testing.expectEqual(.duplicate_computed_field_name, failure.kind);
    try std.testing.expectEqualStrings("\"item\"", source[failure.span.start..failure.span.end]);
    try std.testing.expectEqual(std.mem.lastIndexOf(u8, source, "\"item\"").?, failure.span.start);
}

test "invalid array lengths point to the length expression" {
    for ([_][]const u8{ "1.5", "0x10", "1__0", "4294967296", "1 - 2", "2 == 2" }) |length| {
        const source = try std.fmt.allocPrintSentinel(std.testing.allocator, "main :: () {{ values: [{s}]u64 = []; }}", .{length}, 0);
        defer std.testing.allocator.free(source);
        var diagnostic: ?Diagnostic = null;
        try std.testing.expectError(error.SemanticError, Program.initWithDiagnostic(std.testing.allocator, source, &diagnostic));
        const failure = diagnostic.?.type_check;
        try std.testing.expectEqual(.invalid_array_length, failure.kind);
        try std.testing.expectEqualStrings(length, source[failure.span.start..failure.span.end]);
    }
}

test "filled slices share their backing storage with subviews" {
    const testing = std.testing;
    var program = try Program.init(testing.allocator,
        \\main :: () -> u64 {
        \\    values: []u64 = fill_slice(3, 20);
        \\    view := values[1..3];
        \\    view[0] += 2;
        \\    total: u64 = 0;
        \\    for value in values[0..2] { total += value; }
        \\    return total;
        \\}
    );
    defer program.deinit();
    try testing.expectEqual(Value{ .integer = 42 }, try program.run("main", &.{}, null));
}

test "a many-item pointer cannot create a slice past its backing storage" {
    var program = try Program.init(std.testing.allocator,
        \\main :: () -> u64 {
        \\    storage: []u64 = fill_slice(2, 0);
        \\    data: [*many]u64 = raw_data(storage);
        \\    view: []u64 = slice_from_parts(data, 3);
        \\    return view.len;
        \\}
    );
    defer program.deinit();
    try std.testing.expectError(error.IndexOutOfBounds, program.run("main", &.{}, null));
}

test "a view of a published constant slice cannot write through an alias" {
    const testing = std.testing;
    var program = try Program.init(testing.allocator,
        \\make :: () -> []u64 { return fill_slice(2, 0); }
        \\shared :: make();
        \\main :: () -> u64 {
        \\    view := shared[1..2];
        \\    view[0] = 42;
        \\    return view[0];
        \\}
    );
    defer program.deinit();
    try testing.expectError(error.ImmutableSlice, program.run("main", &.{}, null));
}

test "an extern declaration cannot be called while evaluating a constant" {
    const testing = std.testing;
    var diagnostic: ?Diagnostic = null;
    try testing.expectError(error.SemanticError, Program.initWithDiagnostic(testing.allocator,
        \\extern read_text :: (path: string) -> !string;
        \\text :: read_text("placeholder");
    , &diagnostic));
    try testing.expectEqual(error.RuntimeOnlyExternal, diagnostic.?.type_check.execution_error.?);
}
