//! Execute typed IR modules directly.
//!
//! This is the executable form of the frontend's IR: the same lowered module
//! that `dump` prints and a future native backend consumes can also run, which
//! makes IR semantics testable independently of the AST interpreter and usable
//! for compile-time evaluation in the style of Jai's bytecode interpreter.
//! The AST interpreter remains the reference until this executor covers the
//! full operation set and the metaprogramming host integration; differential
//! tests compare the two on shared programs.
//!
//! Values reuse `interpreter.Value`, including interpreter-backed slice and
//! pointer views. Aggregate storage a result can retain is allocated from the
//! caller's `value_allocator` (an arena owned by the caller); per-activation
//! bookkeeping uses `frame_allocator` and is freed on return.

const std = @import("std");
const Ast = @import("Ast.zig");
const ir = @import("ir.zig");
const interpreter = @import("interpreter.zig");
const sema = @import("sema.zig");
const records = @import("records.zig");

pub const Value = interpreter.Value;

pub const RunError = interpreter.RunError || error{
    UnsupportedIrOperation,
    InvalidIr,
    InvalidPath,
    StepBudgetExceeded,
};

/// Host services for compile-time builtin types, mirroring
/// `sema.ProcedurePreparation`: layout queries and computed-record
/// construction during checking. The checker supplies these; a plain runtime
/// execution leaves them null and the corresponding operations fail with
/// `CompileTimeProcedure`, as in the AST interpreter.
pub const CompileTimeServices = struct {
    context: *anyopaque,
    layout_size: ?*const fn (*anyopaque, []const u8, Ast.NodeId) error{ InvalidScalar, OutOfMemory }!usize = null,
    construct_record: ?*const fn (*anyopaque, Ast.NodeId, []const Value) error{ InvalidScalar, OutOfMemory }!records.TypeId = null,
    construct_anon_record: ?*const fn (*anyopaque, Ast.NodeId, []const sema.ScalarType) error{ InvalidScalar, OutOfMemory }!records.TypeId = null,
    intern_slice: ?*const fn (*anyopaque, Ast.NodeId, records.TypeId) error{ InvalidScalar, OutOfMemory }!records.TypeId = null,
    intern_pointer: ?*const fn (*anyopaque, Ast.NodeId, bool, records.TypeId) error{ InvalidScalar, OutOfMemory }!records.TypeId = null,
    intern_array: ?*const fn (*anyopaque, Ast.NodeId, records.TypeId, u32) error{ InvalidScalar, OutOfMemory }!records.TypeId = null,
};

pub const Options = struct {
    /// Scratch for per-activation arrays; freed when a call returns.
    frame_allocator: std.mem.Allocator,
    /// Storage that may be retained by returned sums: slice, record, and array
    /// backing. Owned by the caller (typically an arena).
    value_allocator: std.mem.Allocator,
    host: ?interpreter.Host = null,
    max_steps: usize = 1_000_000,
    /// Shared remaining budget, decremented in place. Compile-time callers pass
    /// the checker's loop budget here, so IR execution and AST execution draw
    /// from one cumulative budget. Takes precedence over `max_steps`.
    step_budget: ?*usize = null,
    compile_time: ?CompileTimeServices = null,
    max_call_depth: usize = 128,
};

/// Run the module entry procedure (`procedures[0]`, the one `lowerModule`
/// started from).
pub fn run(module: *const ir.Module, arguments: []const Value, options: Options) RunError!Value {
    if (module.procedures.len == 0) return error.UnknownProcedure;
    var runner = Runner.init(options);
    return runner.callEntry(module, module.procedures[0], arguments, null, 0);
}

/// Run one module procedure by file-local declaration identity.
pub fn call(module: *const ir.Module, declaration: Ast.NodeId, arguments: []const Value, options: Options) RunError!Value {
    var runner = Runner.init(options);
    for (module.procedures) |entry| {
        if (std.meta.eql(entry.declaration, declaration))
            return runner.callEntry(module, entry, arguments, null, 0);
    }
    return error.UnknownProcedure;
}

const Runner = struct {
    options: Options,
    fallback_steps: usize = 0,
    steps: *usize = undefined,

    fn init(options: Options) Runner {
        var runner: Runner = .{ .options = options, .fallback_steps = options.max_steps };
        runner.steps = options.step_budget orelse &runner.fallback_steps;
        return runner;
    }

    fn spend(self: *Runner) RunError!void {
        if (self.steps.* == 0) return error.StepBudgetExceeded;
        self.steps.* -= 1;
    }

    fn parameterTypes(self: *Runner, body: ir.Procedure) RunError![]sema.ScalarType {
        var count: usize = 0;
        for (body.instructions) |instruction| if (instruction.operation == .parameter) {
            count += 1;
        };
        const types = try self.options.frame_allocator.alloc(sema.ScalarType, count);
        var index: usize = 0;
        for (body.instructions) |instruction| if (instruction.operation == .parameter) {
            types[index] = instruction.ty;
            index += 1;
        };
        return types;
    }

    fn callEntry(
        self: *Runner,
        module: *const ir.Module,
        entry: ir.Module.Entry,
        arguments: []const Value,
        call_span: ?Ast.Span,
        depth: usize,
    ) RunError!Value {
        if (depth == self.options.max_call_depth) return error.CallDepthExceeded;
        const program = module.program;
        if (entry.body) |body| {
            // Internal entries take their signature from the body itself, so
            // synthetic expression wrappers (which have no AST procedure) run
            // through the same path as lowered declarations.
            const parameter_types = try self.parameterTypes(body);
            defer self.options.frame_allocator.free(parameter_types);
            if (parameter_types.len != arguments.len) return error.InvalidArguments;
            for (parameter_types, arguments) |ty, value| {
                if (!interpreter.accepts(program, ty, value)) return error.InvalidArguments;
            }
            var activation = try Activation.init(self, module, body, arguments, depth);
            defer activation.deinit();
            const result = try activation.execute();
            if (body.result_type) |ty| {
                if (!interpreter.accepts(program, ty, result)) return error.InvalidIr;
            }
            return result;
        }
        const declaration = entry.declaration;
        const procedure = procedureNode(&program.forest, declaration) orelse return error.InvalidIr;
        const parts = program.forest.children(procedure);
        const parameters = program.forest.children(parts[0]);
        if (parameters.len != arguments.len) return error.InvalidArguments;
        for (parameters, arguments) |parameter, value| {
            const ty = program.checked.typeOf(parameter) orelse return error.InvalidIr;
            if (!interpreter.accepts(program, ty, value)) return error.InvalidArguments;
        }
        const result_type: ?sema.ScalarType = if (parts.len == 3) program.checked.typeOf(parts[1]) else null;
        const host = self.options.host orelse return error.ExternalUnavailable;
        const value = try host.call(host.context, program.forest.spelling(declaration), arguments, call_span) orelse
            return error.ExternalUnavailable;
        if (result_type) |ty| {
            if (!interpreter.accepts(program, ty, value)) return error.InvalidHostCall;
        } else if (value != .unit) return error.InvalidHostCall;
        return value;
    }
};

const Activation = struct {
    runner: *Runner,
    module: *const ir.Module,
    body: ir.Procedure,
    arguments: []const Value,
    depth: usize,
    values: []Value,
    locals: []Value,
    /// Private deep-copied storage for locals whose address was taken.
    addressed: []?[]Value,
    /// Materialized backing storage for array locals exposed as views.
    arrays: []?[]Value,
    parameter_slots: []usize,
    pending_return: ?Value = null,

    fn init(runner: *Runner, module: *const ir.Module, body: ir.Procedure, arguments: []const Value, depth: usize) RunError!Activation {
        const frame = runner.options.frame_allocator;
        const values = try frame.alloc(Value, body.instructions.len);
        @memset(values, .unit);
        errdefer frame.free(values);
        const locals = try frame.alloc(Value, body.locals.len);
        @memset(locals, .unit);
        errdefer frame.free(locals);
        const addressed = try frame.alloc(?[]Value, body.locals.len);
        @memset(addressed, null);
        errdefer frame.free(addressed);
        const arrays = try frame.alloc(?[]Value, body.locals.len);
        @memset(arrays, null);
        errdefer frame.free(arrays);
        const parameter_slots = try frame.alloc(usize, body.instructions.len);
        @memset(parameter_slots, std.math.maxInt(usize));
        errdefer frame.free(parameter_slots);

        var activation: Activation = .{
            .runner = runner,
            .module = module,
            .body = body,
            .arguments = arguments,
            .depth = depth,
            .values = values,
            .locals = locals,
            .addressed = addressed,
            .arrays = arrays,
            .parameter_slots = parameter_slots,
        };
        for (body.locals, 0..) |local, index| {
            activation.locals[index] = try defaultValue(local.ty, module.program.checked.record_types, runner.options.value_allocator, 0);
        }
        var parameter_count: usize = 0;
        for (body.instructions, 0..) |instruction, id| {
            if (instruction.operation != .parameter) continue;
            parameter_slots[id] = parameter_count;
            parameter_count += 1;
        }
        if (parameter_count != arguments.len) return error.InvalidArguments;
        return activation;
    }

    fn deinit(self: *Activation) void {
        const frame = self.runner.options.frame_allocator;
        frame.free(self.parameter_slots);
        frame.free(self.arrays);
        frame.free(self.addressed);
        frame.free(self.locals);
        frame.free(self.values);
    }

    fn execute(self: *Activation) RunError!Value {
        var block_id: ir.BlockId = 0;
        while (true) {
            const block = self.body.blocks[block_id];
            const end = block.instructions.start + block.instructions.count;
            for (block.instructions.start..end) |id| {
                try self.runner.spend();
                self.values[id] = try self.executeInstruction(@intCast(id));
                if (self.pending_return) |value| return value;
            }
            switch (block.terminator.operation) {
                .return_value => |value| return self.values[value],
                .return_void => return .unit,
                .invalid_path => return error.InvalidPath,
                .jump => |target| block_id = target,
                .branch => |branch| {
                    const condition = self.values[branch.condition];
                    if (condition != .boolean) return error.InvalidIr;
                    block_id = if (condition.boolean) branch.then_block else branch.else_block;
                },
            }
        }
    }

    fn rangeOperands(self: *const Activation, range: ir.Range) []const ir.ValueId {
        return self.body.operands[range.start..][0..range.count];
    }

    fn loadLocal(self: *Activation, local: ir.LocalId) Value {
        if (self.addressed[local]) |storage| return storage[0];
        if (self.arrays[local]) |storage| {
            const logical = self.locals[local];
            if (logical == .array) return .{ .array = .{ .type_id = logical.array.type_id, .elements = storage } };
        }
        return self.locals[local];
    }

    fn storeLocal(self: *Activation, local: ir.LocalId, value: Value) void {
        if (self.addressed[local]) |storage| storage[0] = value;
        if (self.arrays[local]) |storage| {
            if (value == .array and value.array.elements.len == storage.len) @memcpy(storage, value.array.elements);
        }
        self.locals[local] = value;
    }

    fn addressedStorage(self: *Activation, local: ir.LocalId) RunError![]Value {
        if (self.addressed[local]) |storage| return storage;
        const allocated = try self.runner.options.value_allocator.alloc(Value, 1);
        allocated[0] = try self.locals[local].copyInto(self.runner.options.value_allocator);
        self.addressed[local] = allocated;
        return allocated;
    }

    fn arrayStorage(self: *Activation, local: ir.LocalId) RunError![]Value {
        if (self.arrays[local]) |storage| return storage;
        const logical = self.locals[local];
        if (logical != .array) return error.InvalidIr;
        const storage = try self.runner.options.value_allocator.dupe(Value, logical.array.elements);
        self.arrays[local] = storage;
        return storage;
    }

    fn executeCall(self: *Activation, instruction: ir.Instruction, call_op: @FieldType(ir.Instruction.Operation, "call")) RunError!Value {
        const arguments = try self.runner.options.frame_allocator.alloc(Value, self.rangeOperands(call_op.arguments).len);
        defer self.runner.options.frame_allocator.free(arguments);
        for (arguments, self.rangeOperands(call_op.arguments)) |*value, operand| value.* = self.values[operand];
        for (self.module.procedures) |entry| {
            if (std.meta.eql(entry.declaration, call_op.declaration))
                return self.runner.callEntry(self.module, entry, arguments, instruction.span, self.depth + 1);
        }
        return error.InvalidIr;
    }

    fn executeInstruction(self: *Activation, id: ir.ValueId) RunError!Value {
        const instruction = self.body.instructions[id];
        const allocator = self.runner.options.value_allocator;
        const value = self.values;
        return switch (instruction.operation) {
            .constant => |integer| .{ .integer = integer },
            .float => |float| .{ .float = float },
            .boolean => |boolean| .{ .boolean = boolean },
            .string => |range| blk: {
                const bytes = self.body.string_bytes[range.start..][0..range.count];
                if (instruction.ty == .string) break :blk .{ .string = bytes };
                if (instruction.ty == .slice) {
                    const elements = try allocator.alloc(Value, bytes.len);
                    for (elements, bytes) |*element, byte| element.* = .{ .integer = byte };
                    break :blk .{ .slice = .init(instruction.ty.slice, elements) };
                }
                return error.InvalidIr;
            },
            .failure => |operand| blk: {
                const message = value[operand];
                if (message != .string) return error.InvalidIr;
                break :blk .{ .failure_message = message.string };
            },
            .absent => .absent,
            .present, .success, .unwrap_optional, .unwrap_success => |operand| value[operand],
            .try_value => |operand| blk: {
                const unwrapped = value[operand];
                if (unwrapped.isFailure()) self.pending_return = unwrapped;
                break :blk unwrapped;
            },
            .is_failure => |operand| .{ .boolean = value[operand].isFailure() },
            .is_present => |operand| .{ .boolean = value[operand] != .absent },
            .numeric_cast => |operand| try interpreter.convertNumeric(instruction.ty, value[operand]),
            .bytes_to_string => |operand| blk: {
                const input = value[operand];
                if (input != .slice) return error.InvalidIr;
                const elements = input.slice.elements();
                const bytes = try allocator.alloc(u8, elements.len);
                for (bytes, elements) |*byte, element| byte.* = @intCast(element.integer);
                break :blk .{ .string = bytes };
            },
            .trim => |operand| blk: {
                const input = value[operand];
                var start: usize = 0;
                var end = byteLengthOf(input);
                while (start < end and isSpaceByte(byteAtOf(input, start))) start += 1;
                while (end > start and isSpaceByte(byteAtOf(input, end - 1))) end -= 1;
                break :blk switch (input) {
                    .string => |text| .{ .string = text[start..end] },
                    .slice => |slice| .{ .slice = slice.subview(start, end) },
                    else => return error.InvalidIr,
                };
            },
            .lowercase => |operand| blk: {
                const input = value[operand];
                const len = byteLengthOf(input);
                break :blk switch (input) {
                    .string => str_blk: {
                        const bytes = try allocator.alloc(u8, len);
                        for (bytes, 0..) |*byte, i| byte.* = lowerByteOf(byteAtOf(input, i));
                        break :str_blk .{ .string = bytes };
                    },
                    .slice => slice_blk: {
                        const elements = try allocator.alloc(Value, len);
                        for (elements, 0..) |*element, i| element.* = .{ .integer = lowerByteOf(byteAtOf(input, i)) };
                        break :slice_blk .{ .slice = .init(instruction.ty.slice, elements) };
                    },
                    else => return error.InvalidIr,
                };
            },
            .type_value => |ty| .{ .type_value = ty },
            .optional_type => |operand| blk: {
                const payload = value[operand];
                if (payload != .type_value) return error.InvalidIr;
                const inner = payload.type_value.primitive() orelse return error.InvalidTypeConstruction;
                break :blk .{ .type_value = .{ .optional = inner } };
            },
            .fallible_type => |operand| blk: {
                const payload = value[operand];
                if (payload != .type_value) return error.InvalidIr;
                const inner = payload.type_value.primitive() orelse return error.InvalidTypeConstruction;
                break :blk .{ .type_value = .{ .fallible = inner } };
            },
            .slice_type => |op| blk: {
                const payload = value[op.operand];
                if (payload != .type_value) return error.InvalidIr;
                const elem = sema.typeIdOf(payload.type_value) orelse return error.InvalidTypeConstruction;
                const services = self.runner.options.compile_time orelse return error.CompileTimeProcedure;
                const intern = services.intern_slice orelse return error.CompileTimeProcedure;
                break :blk .{ .type_value = .{ .slice = try intern(services.context, op.site, elem) } };
            },
            .pointer_type, .many_pointer_type => |op| blk: {
                const payload = value[op.operand];
                if (payload != .type_value) return error.InvalidIr;
                const elem = sema.typeIdOf(payload.type_value) orelse return error.InvalidTypeConstruction;
                const services = self.runner.options.compile_time orelse return error.CompileTimeProcedure;
                const intern = services.intern_pointer orelse return error.CompileTimeProcedure;
                const many = instruction.operation == .many_pointer_type;
                const type_id = try intern(services.context, op.site, many, elem);
                break :blk .{ .type_value = if (many) .{ .many_pointer = type_id } else .{ .pointer = type_id } };
            },
            .array_type => |op| blk: {
                const payload = value[op.elem];
                if (payload != .type_value) return error.InvalidIr;
                const elem = sema.typeIdOf(payload.type_value) orelse return error.InvalidTypeConstruction;
                const len_value = value[op.len];
                if (len_value != .integer or len_value.integer < 0) return error.InvalidTypeConstruction;
                const len = std.math.cast(u32, len_value.integer) orelse return error.InvalidTypeConstruction;
                const services = self.runner.options.compile_time orelse return error.CompileTimeProcedure;
                const intern = services.intern_array orelse return error.CompileTimeProcedure;
                break :blk .{ .type_value = .{ .array = try intern(services.context, op.site, elem, len) } };
            },
            .layout_size => |op| blk: {
                const services = self.runner.options.compile_time orelse return error.CompileTimeProcedure;
                const query = services.layout_size orelse return error.CompileTimeProcedure;
                const name = value[op.name];
                if (name != .string) return error.InvalidIr;
                const site = op.site;
                break :blk .{ .integer = @intCast(try query(services.context, name.string, site)) };
            },
            .construct_record => |op| blk: {
                const services = self.runner.options.compile_time orelse return error.CompileTimeProcedure;
                const construct = services.construct_record orelse return error.CompileTimeProcedure;
                const arguments = try self.runner.options.frame_allocator.alloc(Value, self.rangeOperands(op.arguments).len);
                defer self.runner.options.frame_allocator.free(arguments);
                for (arguments, self.rangeOperands(op.arguments)) |*argument, operand| argument.* = value[operand];
                const site = op.site;
                break :blk .{ .type_value = .{ .record = try construct(services.context, site, arguments) } };
            },
            .anon_record_type => |op| blk: {
                const services = self.runner.options.compile_time orelse return error.CompileTimeProcedure;
                const construct = services.construct_anon_record orelse return error.CompileTimeProcedure;
                const field_types = try self.runner.options.frame_allocator.alloc(sema.ScalarType, self.rangeOperands(op.fields).len);
                defer self.runner.options.frame_allocator.free(field_types);
                for (field_types, self.rangeOperands(op.fields)) |*field_ty, operand| {
                    const payload = value[operand];
                    if (payload != .type_value) return error.InvalidIr;
                    field_ty.* = payload.type_value;
                }
                const site = op.site;
                break :blk .{ .type_value = .{ .record = try construct(services.context, site, field_types) } };
            },
            .parameter => blk: {
                const slot = self.parameter_slots[id];
                if (slot == std.math.maxInt(usize)) return error.InvalidIr;
                break :blk self.arguments[slot];
            },
            .load_local => |local| self.loadLocal(local),
            .array_view => |local| .{ .slice = .init(instruction.ty.slice, try self.arrayStorage(local)) },
            .address_of => |local| blk: {
                const storage = try self.addressedStorage(local);
                break :blk .{ .pointer = .{ .type_id = instruction.ty.pointer, .view = .init(instruction.ty.pointer, storage) } };
            },
            .address_field => |address| blk: {
                const storage = try self.addressedStorage(address.local);
                const indices = self.body.field_paths[address.fields.start..][0..address.fields.count];
                if (indices.len == 0) return error.InvalidIr;
                var slot: *Value = &storage[0];
                for (indices[0 .. indices.len - 1]) |index| {
                    if (slot.* != .record) return error.InvalidIr;
                    const fields = @constCast(slot.record.fields);
                    if (index >= fields.len) return error.InvalidIr;
                    slot = &fields[index];
                }
                if (slot.* != .record) return error.InvalidIr;
                const fields = @constCast(slot.record.fields);
                const last = indices[indices.len - 1];
                if (last >= fields.len) return error.InvalidIr;
                break :blk .{ .pointer = .{ .type_id = instruction.ty.pointer, .view = .{
                    .type_id = instruction.ty.pointer,
                    .storage = fields,
                    .start = last,
                    .len = 1,
                } } };
            },
            .address_index => |access| blk: {
                const view = try elementView(value[access.base], try indexValue(value[access.subscript]));
                break :blk .{ .pointer = .{ .type_id = instruction.ty.pointer, .view = view } };
            },
            .dereference => |operand| blk: {
                const view = try pointerView(value[operand]);
                break :blk view.elements()[0];
            },
            .check_pointer_write => |operand| blk: {
                const view = try pointerView(value[operand]);
                if (view.frozen) return error.ImmutablePointer;
                break :blk value[operand];
            },
            .store_pointer => |store| blk: {
                var view = try pointerView(value[store.pointer]);
                if (view.frozen) return error.ImmutablePointer;
                view.elements()[0] = value[store.value];
                break :blk .unit;
            },
            .store_local => |store| blk: {
                self.storeLocal(store.local, value[store.value]);
                break :blk .unit;
            },
            .record => |record| blk: {
                const fields = try allocator.alloc(Value, self.rangeOperands(record.fields).len);
                for (fields, self.rangeOperands(record.fields)) |*field, operand| field.* = value[operand];
                break :blk .{ .record = .{ .type_id = record.type_id, .fields = fields } };
            },
            .array => |range| blk: {
                const elements = try allocator.alloc(Value, self.rangeOperands(range).len);
                for (elements, self.rangeOperands(range)) |*element, operand| element.* = value[operand];
                break :blk .{ .array = .{ .type_id = instruction.ty.array, .elements = elements } };
            },
            .enumeration => |enumeration| blk: {
                const payload = try allocator.alloc(Value, self.rangeOperands(enumeration.payload).len);
                for (payload, self.rangeOperands(enumeration.payload)) |*item, operand| item.* = value[operand];
                break :blk .{ .enumeration = .{
                    .type_id = enumeration.type_id,
                    .variant = enumeration.variant,
                    .payload = payload,
                } };
            },
            .variant_is => |variant| blk: {
                const subject = value[variant.value];
                if (subject != .enumeration) return error.InvalidIr;
                break :blk .{ .boolean = subject.enumeration.variant == variant.variant };
            },
            .enum_payload => |payload| blk: {
                const subject = value[payload.value];
                if (subject != .enumeration or payload.index >= subject.enumeration.payload.len) return error.InvalidIr;
                break :blk subject.enumeration.payload[payload.index];
            },
            .field => |access| blk: {
                const base = value[access.base];
                if (base != .record or access.index >= base.record.fields.len) return error.InvalidIr;
                break :blk base.record.fields[access.index];
            },
            .field_update => |update| blk: {
                const base = value[update.base];
                if (base != .record or update.index >= base.record.fields.len) return error.InvalidIr;
                const fields = try allocator.dupe(Value, base.record.fields);
                fields[update.index] = value[update.value];
                break :blk .{ .record = .{ .type_id = base.record.type_id, .fields = fields } };
            },
            .length => |operand| .{ .integer = try lengthOf(value[operand]) },
            .index => |access| try indexedValue(value[access.base], try indexValue(value[access.subscript])),
            .subslice => |slice| try subslice(value[slice.base], try indexValue(value[slice.begin]), try indexValue(value[slice.end])),
            .fill_slice => |fill| blk: {
                const count = try indexValue(value[fill.count]);
                if (count > self.runner.steps.*) return error.StepBudgetExceeded;
                self.runner.steps.* -= count;
                const elements = try allocator.alloc(Value, count);
                @memset(elements, value[fill.initial]);
                break :blk .{ .slice = .init(instruction.ty.slice, elements) };
            },
            .raw_data => |operand| blk: {
                const base = value[operand];
                if (base != .slice) return error.InvalidIr;
                break :blk .{ .pointer = .{ .type_id = instruction.ty.many_pointer, .view = base.slice } };
            },
            .slice_from_parts => |view| blk: {
                const pointer = value[view.pointer];
                if (pointer != .pointer) return error.InvalidIr;
                const storage = pointer.pointer.view orelse return error.PointerAccessUnavailable;
                const count = try indexValue(value[view.count]);
                if (count > storage.len) return error.IndexOutOfBounds;
                var result = storage.subview(0, count);
                result.type_id = instruction.ty.slice;
                break :blk .{ .slice = result };
            },
            .check_index_write => |access| blk: {
                const base = value[access.base];
                _ = try writableElement(base, try indexValue(value[access.subscript]));
                break :blk base;
            },
            .store_index => |store| blk: {
                const elements = try writableElement(value[store.base], try indexValue(value[store.subscript]));
                @constCast(elements)[try indexValue(value[store.subscript])] = value[store.value];
                break :blk .unit;
            },
            .array_update => |store| blk: {
                const base = value[store.base];
                if (base != .array) return error.InvalidIr;
                const index = try indexValue(value[store.subscript]);
                if (index >= base.array.elements.len) return error.IndexOutOfBounds;
                const elements = try allocator.dupe(Value, base.array.elements);
                elements[index] = value[store.value];
                break :blk .{ .array = .{ .type_id = base.array.type_id, .elements = elements } };
            },
            .logical_not => |operand| .{ .boolean = !value[operand].boolean },
            .negate => |operand| try numeric(.sub, instruction.ty, .{ .integer = 0 }, value[operand]),
            .bit_not => |operand| blk: {
                const operand_value = value[operand].integer;
                const signed = switch (instruction.ty.integer) {
                    .i8, .i16, .i32, .i64 => true,
                    else => false,
                };
                const inverted = ~operand_value;
                break :blk .{ .integer = if (signed)
                    inverted
                else
                    inverted & ((@as(i128, 1) << interpreter.integerBits(instruction.ty)) - 1) };
            },
            .equal => |operands| .{ .boolean = value[operands[0]].eql(value[operands[1]]) },
            .not_equal => |operands| .{ .boolean = !value[operands[0]].eql(value[operands[1]]) },
            .less_than => |operands| try numeric(.less_than, self.body.instructions[operands[0]].ty, value[operands[0]], value[operands[1]]),
            .greater_than => |operands| try numeric(.greater_than, self.body.instructions[operands[0]].ty, value[operands[0]], value[operands[1]]),
            .less_or_equal => |operands| try numeric(.less_or_equal, self.body.instructions[operands[0]].ty, value[operands[0]], value[operands[1]]),
            .greater_or_equal => |operands| try numeric(.greater_or_equal, self.body.instructions[operands[0]].ty, value[operands[0]], value[operands[1]]),
            .add => |operands| try numeric(.add, instruction.ty, value[operands[0]], value[operands[1]]),
            .sub => |operands| try numeric(.sub, instruction.ty, value[operands[0]], value[operands[1]]),
            .mul => |operands| try numeric(.mul, instruction.ty, value[operands[0]], value[operands[1]]),
            .div => |operands| try numeric(.div, instruction.ty, value[operands[0]], value[operands[1]]),
            .mod => |operands| try numeric(.mod, instruction.ty, value[operands[0]], value[operands[1]]),
            .bit_and => |operands| try numeric(.bit_and, instruction.ty, value[operands[0]], value[operands[1]]),
            .bit_or => |operands| try numeric(.bit_or, instruction.ty, value[operands[0]], value[operands[1]]),
            .bit_xor => |operands| try numeric(.bit_xor, instruction.ty, value[operands[0]], value[operands[1]]),
            .shift_left => |operands| try numeric(.shift_left, instruction.ty, value[operands[0]], value[operands[1]]),
            .shift_right => |operands| try numeric(.shift_right, instruction.ty, value[operands[0]], value[operands[1]]),
            .wrapping_add => |operands| try numeric(.wrapping_add, instruction.ty, value[operands[0]], value[operands[1]]),
            .wrapping_sub => |operands| try numeric(.wrapping_sub, instruction.ty, value[operands[0]], value[operands[1]]),
            .wrapping_mul => |operands| try numeric(.wrapping_mul, instruction.ty, value[operands[0]], value[operands[1]]),
            .call => |call_op| try self.executeCall(instruction, call_op),
        };
    }
};

fn byteLengthOf(value: Value) usize {
    return switch (value) {
        .string => |text| text.len,
        .slice => |slice| slice.len,
        else => 0,
    };
}

fn byteAtOf(value: Value, index: usize) u8 {
    return switch (value) {
        .string => |text| text[index],
        .slice => |slice| @intCast(slice.elements()[index].integer),
        else => unreachable,
    };
}

fn isSpaceByte(byte: u8) bool {
    return byte == ' ' or byte == '\t' or byte == '\n' or byte == '\r';
}

fn lowerByteOf(byte: u8) u8 {
    return if (byte >= 'A' and byte <= 'Z') byte + 32 else byte;
}

fn pointerView(value: Value) RunError!Value.Slice {
    if (value != .pointer) return error.InvalidIr;
    return value.pointer.view orelse error.PointerAccessUnavailable;
}

fn indexValue(value: Value) RunError!usize {
    if (value != .integer) return error.InvalidIr;
    return std.math.cast(usize, value.integer) orelse error.IndexOutOfBounds;
}

/// The one-element view starting at `index`, with the same bounds rules as the
/// AST interpreter's checked element access.
fn elementView(base: Value, index: usize) RunError!Value.Slice {
    const view: Value.Slice = switch (base) {
        .slice => |slice| slice,
        .pointer => |pointer| pointer.view orelse return error.PointerAccessUnavailable,
        .array => |array| .{ .type_id = array.type_id, .storage = @constCast(array.elements), .len = array.elements.len },
        else => return error.InvalidIr,
    };
    if (index >= view.len) return error.IndexOutOfBounds;
    return view.subview(index, index + 1);
}

fn elementsOf(base: Value) RunError![]Value {
    return switch (base) {
        .slice => |slice| slice.elements(),
        .pointer => |pointer| (pointer.view orelse return error.PointerAccessUnavailable).elements(),
        .array => |array| @constCast(array.elements),
        else => error.InvalidIr,
    };
}

fn writableElement(base: Value, index: usize) RunError![]const Value {
    if (base == .string) return error.InvalidIr;
    const view = elementView(base, index) catch |err| switch (err) {
        error.InvalidIr => return error.InvalidIr,
        error.PointerAccessUnavailable => return error.PointerAccessUnavailable,
        error.IndexOutOfBounds => return error.IndexOutOfBounds,
        else => return err,
    };
    if (view.frozen) return error.ImmutableSlice;
    return elementsOf(base);
}

fn indexedValue(base: Value, index: usize) RunError!Value {
    return switch (base) {
        .string => blk: {
            if (index >= base.string.len) return error.IndexOutOfBounds;
            break :blk .{ .integer = base.string[index] };
        },
        else => blk: {
            const elements = try elementsOf(base);
            if (index >= elements.len) return error.IndexOutOfBounds;
            break :blk elements[index];
        },
    };
}

fn subslice(base: Value, begin: usize, end: usize) RunError!Value {
    return switch (base) {
        .slice => blk: {
            if (begin > end or end > base.slice.len) return error.IndexOutOfBounds;
            break :blk .{ .slice = base.slice.subview(begin, end) };
        },
        .string => blk: {
            if (begin > end or end > base.string.len) return error.IndexOutOfBounds;
            break :blk .{ .string = base.string[begin..end] };
        },
        else => error.InvalidIr,
    };
}

fn lengthOf(base: Value) RunError!i128 {
    return switch (base) {
        .slice => |slice| @intCast(slice.len),
        .array => |array| @intCast(array.elements.len),
        .string => |string| @intCast(string.len),
        else => error.InvalidIr,
    };
}

const BinaryOp = enum { add, sub, mul, div, mod, bit_and, bit_or, bit_xor, shift_left, shift_right, wrapping_add, wrapping_sub, wrapping_mul, less_than, greater_than, less_or_equal, greater_or_equal };

fn numeric(operation: BinaryOp, ty: sema.ScalarType, a: Value, b: Value) RunError!Value {
    if (ty == .float) {
        if (a != .float or b != .float) return error.InvalidIr;
        return switch (operation) {
            .less_than => .{ .boolean = a.float < b.float },
            .greater_than => .{ .boolean = a.float > b.float },
            .less_or_equal => .{ .boolean = a.float <= b.float },
            .greater_or_equal => .{ .boolean = a.float >= b.float },
            .add, .sub, .mul, .div => .{ .float = floatBinary(operation, ty.float, a.float, b.float) },
            .mod, .bit_and, .bit_or, .bit_xor, .shift_left, .shift_right, .wrapping_add, .wrapping_sub, .wrapping_mul => unreachable,
        };
    }
    if (ty != .integer) return error.InvalidIr;
    if (a != .integer or b != .integer) return error.InvalidIr;
    const left = a.integer;
    const right = b.integer;
    if ((operation == .div or operation == .mod) and right == 0) return error.DivisionByZero;
    switch (operation) {
        .less_than => return .{ .boolean = left < right },
        .greater_than => return .{ .boolean = left > right },
        .less_or_equal => return .{ .boolean = left <= right },
        .greater_or_equal => return .{ .boolean = left >= right },
        else => {},
    }
    const raw: struct { i128, u1 } = switch (operation) {
        .add => @addWithOverflow(left, right),
        .sub => @subWithOverflow(left, right),
        .mul => @mulWithOverflow(left, right),
        .div => blk: {
            if (left == std.math.minInt(i128) and right == -1) break :blk .{ std.math.minInt(i128), 1 };
            break :blk .{ @divTrunc(left, right), 0 };
        },
        .mod => blk: {
            if (left == std.math.minInt(i128) and right == -1) break :blk .{ 0, 0 };
            break :blk .{ @rem(left, right), 0 };
        },
        .bit_and => .{ left & right, 0 },
        .bit_or => .{ left | right, 0 },
        .bit_xor => .{ left ^ right, 0 },
        .shift_left, .shift_right => blk: {
            const bits = interpreter.integerBits(ty);
            if (right < 0 or right >= bits) return error.IntegerOverflow;
            const count: u7 = @intCast(right);
            break :blk .{ if (operation == .shift_left) left << count else left >> count, 0 };
        },
        .wrapping_add => .{ interpreter.wrapInteger(ty, left +% right), 0 },
        .wrapping_sub => .{ interpreter.wrapInteger(ty, left -% right), 0 },
        .wrapping_mul => .{ interpreter.wrapInteger(ty, left *% right), 0 },
        else => unreachable,
    };
    if (raw[1] != 0 or !sema.integerFits(ty.integer, raw[0])) return error.IntegerOverflow;
    return .{ .integer = raw[0] };
}

fn floatBinary(operation: BinaryOp, kind: sema.FloatType, left: f64, right: f64) f64 {
    return switch (kind) {
        .f32 => blk: {
            const a: f32 = @floatCast(left);
            const b: f32 = @floatCast(right);
            break :blk @as(f64, switch (operation) {
                .add => a + b,
                .sub => a - b,
                .mul => a * b,
                .div => a / b,
                else => unreachable,
            });
        },
        .f64 => switch (operation) {
            .add => left + right,
            .sub => left - right,
            .mul => left * right,
            .div => left / right,
            else => unreachable,
        },
    };
}

fn defaultValue(ty: sema.ScalarType, types: records.TypeTable, allocator: std.mem.Allocator, depth: usize) RunError!Value {
    if (depth > 128) return error.InvalidIr;
    return switch (ty) {
        .unit => .unit,
        // Placeholder: meta-typed locals are always stored from a parameter or a
        // type-producing operation before any load, so this is never observed.
        .meta_type => .{ .type_value = .unit },
        .boolean => .{ .boolean = false },
        .string => .{ .string = "" },
        .integer => .{ .integer = 0 },
        .float => .{ .float = 0 },
        .slice => |id| blk: {
            const storage = try allocator.alloc(Value, 0);
            break :blk .{ .slice = .init(id, storage) };
        },
        .array => |id| blk: {
            const layout = types.array(id) orelse return error.InvalidIr;
            const element_ty = sema.fieldType(types, layout.ty.element) orelse return error.InvalidIr;
            const elements = try allocator.alloc(Value, layout.ty.len);
            for (elements) |*element| element.* = try defaultValue(element_ty, types, allocator, depth + 1);
            break :blk .{ .array = .{ .type_id = id, .elements = elements } };
        },
        .pointer, .many_pointer => |id| .{ .pointer = .{ .type_id = id } },
        .record => |id| blk: {
            const descriptor = types.record(id) orelse return error.InvalidIr;
            const fields = try allocator.alloc(Value, descriptor.fields.len);
            for (fields, descriptor.fields) |*field, member| {
                const field_ty = sema.fieldType(types, member.type_id) orelse return error.InvalidIr;
                field.* = try defaultValue(field_ty, types, allocator, depth + 1);
            }
            break :blk .{ .record = .{ .type_id = id, .fields = fields } };
        },
        .enumeration => |id| blk: {
            const layout = types.enumeration(id) orelse return error.InvalidIr;
            const variants = layout.variants;
            if (variants.len == 0) return error.InvalidIr;
            const payload = try allocator.alloc(Value, variants[0].fields.len);
            for (payload, variants[0].fields) |*item, member| {
                const payload_ty = sema.fieldType(types, member.type_id) orelse return error.InvalidIr;
                item.* = try defaultValue(payload_ty, types, allocator, depth + 1);
            }
            break :blk .{ .enumeration = .{ .type_id = id, .variant = 0, .payload = payload } };
        },
        .optional => .absent,
        .fallible, .fallible_optional => .failure,
    };
}

fn procedureNode(forest: *const Ast.Forest, declaration: Ast.NodeId) ?Ast.NodeId {
    if (declaration.file >= forest.fileCount() or declaration.index >= forest.nodeCount(declaration.file)) return null;
    if (forest.tag(declaration) != .named_decl) return null;
    const node = forest.child(declaration);
    return if (forest.tag(node) == .procedure) node else null;
}

fn runDifferential(allocator: std.mem.Allocator, source: [:0]const u8, arguments: []const Value) !void {
    var program = try interpreter.Program.init(allocator, source);
    defer program.deinit();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const expected = try program.runInArena("main", arguments, null, &arena);
    const module = try ir.lowerModule(allocator, &program, "main");
    defer module.deinit(allocator);
    var value_arena = std.heap.ArenaAllocator.init(allocator);
    defer value_arena.deinit();
    const actual = try run(&module, arguments, .{
        .frame_allocator = allocator,
        .value_allocator = value_arena.allocator(),
    });
    try std.testing.expect(expected.eql(actual));
}

test "IR execution matches the AST interpreter on a compile-time-style factorial" {
    // The Jai shape: an ordinary procedure evaluated by the IR interpreter,
    // with its loops and calls, giving the same result as the AST interpreter.
    try runDifferential(std.testing.allocator,
        \\factorial :: (n: u64) -> u64 {
        \\    result: u64 = 1;
        \\    for i in 1..n + 1 { result *= i; }
        \\    return result;
        \\}
        \\main :: () -> u64 { return factorial(10); }
    , &.{});
}

test "IR execution matches on recursion, branches, and short-circuit calls" {
    try runDifferential(std.testing.allocator,
        \\fib :: (n: u64) -> u64 {
        \\    if n < 2 { return n; }
        \\    return fib(n - 1) + fib(n - 2);
        \\}
        \\mark :: (value: *u64) -> bool { value.* += 1; return true; }
        \\main :: () -> u64 {
        \\    count: u64 = 0;
        \\    address: *u64 = &count;
        \\    if false && mark(address) { return 0; }
        \\    if true || mark(address) { return fib(10) + count; }
        \\    return 0;
        \\}
    , &.{});
}

test "IR execution matches on records, fields, arrays, slices, and pointers" {
    try runDifferential(std.testing.allocator,
        \\Inner :: struct { amount: u64 }
        \\Outer :: struct { inner: Inner, tag: u64 }
        \\main :: () -> u64 {
        \\    outer: Outer = Outer { inner: Inner { amount: 20 }, tag: 1 };
        \\    amount: *u64 = &outer.inner.amount;
        \\    amount.* += 21;
        \\    rows: [3]u64 = [10, 20, 12];
        \\    view := rows[0..2];
        \\    total: u64 = amount.*;
        \\    for value in view { total += value; }
        \\    total += outer.tag;
        \\    return total;
        \\}
    , &.{});
}

test "IR execution matches on fallible values and recovery" {
    try runDifferential(std.testing.allocator,
        \\parse :: (n: u64) -> !u64 {
        \\    if n == 0 { return fail("zero"); }
        \\    return n;
        \\}
        \\main :: () -> !u64 {
        \\    value := parse(0) or return 42;
        \\    return value;
        \\}
    , &.{});
    try runDifferential(std.testing.allocator,
        \\parse :: (n: u64) -> !u64 {
        \\    if n == 0 { return fail("zero"); }
        \\    return n;
        \\}
        \\main :: () -> !u64 { return try parse(0); }
    , &.{});
}

test "a try failure runs deferred cleanup before propagating through IR" {
    const Trace = struct {
        entries: [2]u64 = undefined,
        count: usize = 0,

        fn note(context: *const anyopaque, name: []const u8, arguments: []const Value, _: ?Ast.Span) interpreter.RunError!?Value {
            if (!std.mem.eql(u8, name, "note")) return null;
            const self: *@This() = @ptrCast(@alignCast(@constCast(context)));
            self.entries[self.count] = @intCast(arguments[0].integer);
            self.count += 1;
            return .unit;
        }
    };
    var trace: Trace = .{};
    var program = try interpreter.Program.initWithExternals(std.testing.allocator,
        \\note :: (value: u64) {}
        \\failer :: (should_fail: bool) -> !u64 {
        \\    if should_fail { return fail("boom"); }
        \\    return 42;
        \\}
        \\main :: (should_fail: bool) -> !u64 {
        \\    defer note(7);
        \\    value := try failer(should_fail);
        \\    return value;
        \\}
    , .native, null, &.{"note"});
    defer program.deinit();
    const module = try ir.lowerModule(std.testing.allocator, &program, "main");
    defer module.deinit(std.testing.allocator);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const options: Options = .{
        .frame_allocator = std.testing.allocator,
        .value_allocator = arena.allocator(),
        .host = .{ .context = &trace, .call = Trace.note },
    };
    // Failure path: the deferred note runs exactly once, then the failure returns.
    const failed = try call(&module, module.procedures[0].declaration, &.{.{ .boolean = true }}, options);
    try std.testing.expectEqualStrings("boom", failed.failure_message);
    try std.testing.expectEqualSlices(u64, &.{7}, trace.entries[0..trace.count]);
    // Success path: defer runs once at the ordinary return, try unwraps.
    trace.count = 0;
    const succeeded = try call(&module, module.procedures[0].declaration, &.{.{ .boolean = false }}, options);
    try std.testing.expectEqual(@as(i128, 42), succeeded.integer);
    try std.testing.expectEqualSlices(u64, &.{7}, trace.entries[0..trace.count]);
}

test "IR execution preserves checked integer overflow" {
    var program = try interpreter.Program.init(
        std.testing.allocator,
        "main :: () -> u8 { value: u8 = 255; return value + 1; }",
    );
    defer program.deinit();
    try std.testing.expectError(error.IntegerOverflow, program.run("main", &.{}, null));
    const module = try ir.lowerModule(std.testing.allocator, &program, "main");
    defer module.deinit(std.testing.allocator);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectError(error.IntegerOverflow, run(&module, &.{}, .{
        .frame_allocator = std.testing.allocator,
        .value_allocator = arena.allocator(),
    }));
}

test "IR execution calls externals through the host" {
    const Trace = struct {
        seen: u64 = 0,

        fn note(context: *const anyopaque, name: []const u8, arguments: []const Value, _: ?Ast.Span) interpreter.RunError!?Value {
            if (!std.mem.eql(u8, name, "note")) return null;
            const self: *@This() = @ptrCast(@alignCast(@constCast(context)));
            self.seen = @intCast(arguments[0].integer);
            return .unit;
        }
    };
    var trace: Trace = .{};
    var program = try interpreter.Program.initWithExternals(std.testing.allocator,
        \\note :: (value: u64) {}
        \\main :: () -> u64 { note(42); return 42; }
    , .native, null, &.{"note"});
    defer program.deinit();
    const module = try ir.lowerModule(std.testing.allocator, &program, "main");
    defer module.deinit(std.testing.allocator);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try run(&module, &.{}, .{
        .frame_allocator = std.testing.allocator,
        .value_allocator = arena.allocator(),
        .host = .{ .context = &trace, .call = Trace.note },
    });
    try std.testing.expectEqual(@as(i128, 42), result.integer);
    try std.testing.expectEqual(@as(u64, 42), trace.seen);
}
