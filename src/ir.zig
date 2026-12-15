//! Lower checked procedure bodies into typed values, locals, and basic blocks.
//! A module borrows the checked program for declaration identities and target layouts.

const std = @import("std");
const Ast = @import("Ast.zig");
const sema = @import("sema.zig");
const interpreter = @import("interpreter.zig");
const records = @import("records.zig");

pub const ValueId = u32;
pub const BlockId = u32;
pub const LocalId = u32;

const IndexedUpdate = struct { base: ValueId, subscript: ValueId, value: ValueId };

pub const Instruction = struct {
    span: Ast.Span,
    ty: sema.ScalarType,
    operation: Operation,

    pub const TypeCtor = struct { site: Ast.NodeId, operand: ValueId };

    pub const Operation = union(enum) {
        constant: i128,
        float: f64,
        boolean: bool,
        string: Range,
        failure: ValueId,
        absent: void,
        present: ValueId,
        success: ValueId,
        // A failed operand returns from the procedure; a successful operand yields its payload.
        try_value: ValueId,
        is_failure: ValueId,
        is_present: ValueId,
        unwrap_optional: ValueId,
        unwrap_success: ValueId,
        // Runtime conversions preserve the checker's overflow and truncation rules.
        numeric_cast: ValueId,
        /// A compile-time type value (from a builtin type name or a type constant).
        type_value: sema.ScalarType,
        /// `optional_type(T)` applied to a type value.
        optional_type: ValueId,
        /// `fallible_type(T)` applied to a type value.
        fallible_type: ValueId,
        /// `slice_type(T)` / `pointer_type(T)` / `many_pointer_type(T)`:
        /// intern a composite type for a type-value operand (site for
        /// preparation-service diagnostics).
        slice_type: TypeCtor,
        pointer_type: TypeCtor,
        many_pointer_type: TypeCtor,
        /// `array_type(T, n)`: intern an array type.
        array_type: struct { site: Ast.NodeId, elem: ValueId, len: ValueId },
        /// `layout_size("Name")` applied to a string value; the site identifies the
        /// call for the layout dependency diagnostics in the preparation services.
        layout_size: struct { name: ValueId, site: Ast.NodeId },
        /// `record_type_of(name, T, ...)` over evaluated name/type argument pairs.
        construct_record: struct { site: Ast.NodeId, arguments: Range },
        /// Anonymous struct type expression over evaluated field type values
        /// (field names come from the site node's field children).
        anon_record_type: struct { site: Ast.NodeId, fields: Range },
        /// ASCII whitespace trim / lowercase over a string or byte slice operand.
        trim: ValueId,
        lowercase: ValueId,
        /// View the operand's bytes as a string (builder freeze); storage shared.
        bytes_to_string: ValueId,
        parameter: Ast.NodeId,
        load_local: LocalId,
        /// Refers to the local's storage across subsequent stores to that local.
        array_view: LocalId,
        address_of: LocalId,
        /// Address of a field chain inside a local record. Indices are root-first
        /// positions in `Procedure.field_paths`; a backend adds each field offset.
        address_field: struct { local: LocalId, fields: Range },
        address_index: struct { base: ValueId, subscript: ValueId },
        dereference: ValueId,
        check_pointer_write: ValueId,
        store_pointer: struct { pointer: ValueId, value: ValueId },
        store_local: struct { local: LocalId, value: ValueId },
        record: struct { type_id: records.TypeId, fields: Range },
        array: Range,
        enumeration: struct { type_id: records.TypeId, variant: u32, payload: Range },
        variant_is: struct { value: ValueId, variant: u32 },
        enum_payload: struct { value: ValueId, index: u32 },
        /// Index into the base type's fields. Codegen gets the byte offset from the target layout.
        field: struct { base: ValueId, index: u32 },
        field_update: struct { base: ValueId, index: u32, value: ValueId },
        length: ValueId,
        index: struct { base: ValueId, subscript: ValueId },
        subslice: struct { base: ValueId, begin: ValueId, end: ValueId },
        fill_slice: struct { count: ValueId, initial: ValueId },
        raw_data: ValueId,
        slice_from_parts: struct { pointer: ValueId, count: ValueId },
        /// Returns the base after checking bounds and writability, before the assignment's RHS runs.
        check_index_write: struct { base: ValueId, subscript: ValueId },
        store_index: IndexedUpdate,
        array_update: IndexedUpdate,
        logical_not: ValueId,
        negate: ValueId,
        bit_not: ValueId,
        equal: [2]ValueId,
        not_equal: [2]ValueId,
        less_than: [2]ValueId,
        greater_than: [2]ValueId,
        less_or_equal: [2]ValueId,
        greater_or_equal: [2]ValueId,
        add: [2]ValueId,
        sub: [2]ValueId,
        mul: [2]ValueId,
        div: [2]ValueId,
        mod: [2]ValueId,
        bit_and: [2]ValueId,
        bit_or: [2]ValueId,
        bit_xor: [2]ValueId,
        shift_left: [2]ValueId,
        shift_right: [2]ValueId,
        wrapping_add: [2]ValueId,
        wrapping_sub: [2]ValueId,
        wrapping_mul: [2]ValueId,
        /// Resolved declaration in the checked program, by file-local identity.
        /// Arguments index Procedure.operands.
        call: struct { declaration: Ast.NodeId, arguments: Range },
    };
};

pub const Range = struct { start: u32, count: u32 };

pub const Procedure = struct {
    /// Instruction indices are also value IDs. Each block owns a contiguous instruction range.
    instructions: []const Instruction,
    /// Calls and aggregate constructors store their variable-length operand lists here.
    operands: []const ValueId,
    /// Field indices for `address_field` operations, referenced by range.
    field_paths: []const u32,
    string_bytes: []const u8,
    blocks: []const Block,
    locals: []const Local,
    result_type: ?sema.ScalarType,

    pub const Local = struct { declaration: Ast.NodeId, ty: sema.ScalarType };

    pub const Block = struct {
        instructions: Range,
        terminator: Terminator,
    };

    pub const Terminator = struct {
        span: Ast.Span,
        operation: union(enum) {
            return_value: ValueId,
            return_void: void,
            invalid_path: void,
            jump: BlockId,
            branch: struct { condition: ValueId, then_block: BlockId, else_block: BlockId },
        },
    };

    pub fn deinit(self: Procedure, allocator: std.mem.Allocator) void {
        allocator.free(self.instructions);
        allocator.free(self.operands);
        allocator.free(self.field_paths);
        allocator.free(self.string_bytes);
        allocator.free(self.blocks);
        allocator.free(self.locals);
    }

    pub fn verify(self: Procedure, allocator: std.mem.Allocator) !void {
        if (self.blocks.len == 0) return error.InvalidIr;
        const owners = try allocator.alloc(usize, self.instructions.len);
        defer allocator.free(owners);
        @memset(owners, self.blocks.len);

        for (self.blocks, 0..) |block, block_id| {
            const start: usize = block.instructions.start;
            const count: usize = block.instructions.count;
            if (start > self.instructions.len or count > self.instructions.len - start) return error.InvalidIr;
            const end = start + count;
            for (start..end) |index| {
                if (owners[index] != self.blocks.len) return error.InvalidIr;
                owners[index] = block_id;
            }
            switch (block.terminator.operation) {
                .return_value, .return_void, .invalid_path => {},
                .jump => |target| if (target >= self.blocks.len) return error.InvalidIr,
                .branch => |branch| {
                    if (branch.then_block >= self.blocks.len or branch.else_block >= self.blocks.len)
                        return error.InvalidIr;
                },
            }
        }
        for (owners) |owner| if (owner == self.blocks.len) return error.InvalidIr;

        const reachable = try allocator.alloc(bool, self.blocks.len);
        defer allocator.free(reachable);
        @memset(reachable, false);
        reachable[0] = true;
        var changed = true;
        while (changed) {
            changed = false;
            for (self.blocks, 0..) |block, source| {
                if (!reachable[source]) continue;
                for (0..self.blocks.len) |target| {
                    if (pointsTo(block.terminator, target) and !reachable[target]) {
                        reachable[target] = true;
                        changed = true;
                    }
                }
            }
        }

        const matrix_len = std.math.mul(usize, self.blocks.len, self.blocks.len) catch return error.InvalidIr;
        const dominators = try allocator.alloc(bool, matrix_len);
        defer allocator.free(dominators);
        for (0..self.blocks.len) |block_id| {
            for (0..self.blocks.len) |candidate| {
                dominators[block_id * self.blocks.len + candidate] =
                    if (block_id == 0 or !reachable[block_id]) block_id == candidate else true;
            }
        }
        changed = true;
        while (changed) {
            changed = false;
            for (1..self.blocks.len) |block_id| {
                if (!reachable[block_id]) continue;
                for (0..self.blocks.len) |candidate| {
                    var dominates = candidate == block_id;
                    if (!dominates) {
                        dominates = true;
                        for (self.blocks, 0..) |predecessor, predecessor_id| {
                            if (reachable[predecessor_id] and pointsTo(predecessor.terminator, block_id))
                                dominates = dominates and dominators[predecessor_id * self.blocks.len + candidate];
                        }
                    }
                    const cell = &dominators[block_id * self.blocks.len + candidate];
                    if (cell.* != dominates) {
                        cell.* = dominates;
                        changed = true;
                    }
                }
            }
        }

        for (self.blocks, 0..) |block, block_id| {
            const start: usize = block.instructions.start;
            const end = start + block.instructions.count;
            for (start..end) |index| {
                const instruction = self.instructions[index];
                switch (instruction.operation) {
                    .constant, .float, .boolean, .absent, .parameter, .type_value => {},
                    .string => |range| {
                        if (range.start > self.string_bytes.len or range.count > self.string_bytes.len - range.start)
                            return error.InvalidIr;
                    },
                    .load_local => |local| {
                        if (local >= self.locals.len or !std.meta.eql(instruction.ty, self.locals[local].ty))
                            return error.InvalidIr;
                    },
                    .array_view => |local| {
                        if (local >= self.locals.len or self.locals[local].ty != .array or instruction.ty != .slice)
                            return error.InvalidIr;
                    },
                    .address_of => |local| {
                        if (local >= self.locals.len or instruction.ty != .pointer) return error.InvalidIr;
                    },
                    .address_field => |address| {
                        if (address.local >= self.locals.len or instruction.ty != .pointer or
                            address.fields.count == 0 or
                            address.fields.start > self.field_paths.len or
                            address.fields.count > self.field_paths.len - address.fields.start)
                            return error.InvalidIr;
                    },
                    .address_index => |access| {
                        if (!self.validValue(owners, dominators, block_id, access.base, index) or
                            !self.validValue(owners, dominators, block_id, access.subscript, index) or
                            instruction.ty != .pointer or self.instructions[access.subscript].ty != .integer)
                            return error.InvalidIr;
                        const ty = self.instructions[access.base].ty;
                        if (ty != .slice and ty != .many_pointer) return error.InvalidIr;
                    },
                    .dereference, .check_pointer_write => |pointer| {
                        if (!self.validValue(owners, dominators, block_id, pointer, index) or
                            self.instructions[pointer].ty != .pointer) return error.InvalidIr;
                        if (instruction.operation == .check_pointer_write and
                            !std.meta.eql(instruction.ty, self.instructions[pointer].ty)) return error.InvalidIr;
                    },
                    .store_pointer => |store| {
                        if (!self.validValue(owners, dominators, block_id, store.pointer, index) or
                            !self.validValue(owners, dominators, block_id, store.value, index) or
                            self.instructions[store.pointer].operation != .check_pointer_write or
                            !std.meta.eql(instruction.ty, self.instructions[store.value].ty)) return error.InvalidIr;
                    },
                    .store_local => |store| {
                        if (store.local >= self.locals.len or !self.validValue(owners, dominators, block_id, store.value, index) or
                            !std.meta.eql(self.locals[store.local].ty, self.instructions[store.value].ty))
                            return error.InvalidIr;
                    },
                    .record => |record| {
                        if (record.fields.start > self.operands.len or
                            record.fields.count > self.operands.len - record.fields.start)
                            return error.InvalidIr;
                        for (self.operands[record.fields.start..][0..record.fields.count]) |value| {
                            if (!self.validValue(owners, dominators, block_id, value, index)) return error.InvalidIr;
                        }
                    },
                    .array => |range| {
                        if (instruction.ty != .array or range.start > self.operands.len or
                            range.count > self.operands.len - range.start) return error.InvalidIr;
                        for (self.operands[range.start..][0..range.count]) |value| {
                            if (!self.validValue(owners, dominators, block_id, value, index)) return error.InvalidIr;
                        }
                    },
                    .enumeration => |enumeration| {
                        if (enumeration.payload.start > self.operands.len or
                            enumeration.payload.count > self.operands.len - enumeration.payload.start)
                            return error.InvalidIr;
                        for (self.operands[enumeration.payload.start..][0..enumeration.payload.count]) |value| {
                            if (!self.validValue(owners, dominators, block_id, value, index)) return error.InvalidIr;
                        }
                    },
                    .variant_is => |variant| {
                        if (!self.validValue(owners, dominators, block_id, variant.value, index) or
                            self.instructions[variant.value].ty != .enumeration or instruction.ty != .boolean)
                            return error.InvalidIr;
                    },
                    .enum_payload => |payload| {
                        if (!self.validValue(owners, dominators, block_id, payload.value, index) or
                            self.instructions[payload.value].ty != .enumeration)
                            return error.InvalidIr;
                    },
                    .field => |field| {
                        if (!self.validValue(owners, dominators, block_id, field.base, index)) return error.InvalidIr;
                    },
                    .field_update => |update| {
                        if (!self.validValue(owners, dominators, block_id, update.base, index) or
                            !self.validValue(owners, dominators, block_id, update.value, index) or
                            self.instructions[update.base].ty != .record or
                            !std.meta.eql(instruction.ty, self.instructions[update.base].ty))
                            return error.InvalidIr;
                    },
                    .length => |base| {
                        if (!self.validValue(owners, dominators, block_id, base, index) or
                            (self.instructions[base].ty != .slice and self.instructions[base].ty != .array and self.instructions[base].ty != .string))
                            return error.InvalidIr;
                    },
                    .index => |access| {
                        if (!self.validValue(owners, dominators, block_id, access.base, index) or
                            !self.validValue(owners, dominators, block_id, access.subscript, index) or
                            (self.instructions[access.base].ty != .slice and self.instructions[access.base].ty != .string and
                                self.instructions[access.base].ty != .array and self.instructions[access.base].ty != .many_pointer) or
                            self.instructions[access.subscript].ty != .integer)
                            return error.InvalidIr;
                    },
                    .subslice => |slice| {
                        if (!self.validValue(owners, dominators, block_id, slice.base, index) or
                            !self.validValue(owners, dominators, block_id, slice.begin, index) or
                            !self.validValue(owners, dominators, block_id, slice.end, index) or
                            (self.instructions[slice.base].ty != .slice and self.instructions[slice.base].ty != .string) or
                            self.instructions[slice.begin].ty != .integer or self.instructions[slice.end].ty != .integer)
                            return error.InvalidIr;
                    },
                    .fill_slice => |fill| {
                        if (instruction.ty != .slice or
                            !self.validValue(owners, dominators, block_id, fill.count, index) or
                            !self.validValue(owners, dominators, block_id, fill.initial, index) or
                            self.instructions[fill.count].ty != .integer)
                            return error.InvalidIr;
                    },
                    .raw_data => |base| {
                        if (instruction.ty != .many_pointer or
                            !self.validValue(owners, dominators, block_id, base, index) or self.instructions[base].ty != .slice)
                            return error.InvalidIr;
                    },
                    .slice_from_parts => |view| {
                        if (instruction.ty != .slice or
                            !self.validValue(owners, dominators, block_id, view.pointer, index) or
                            !self.validValue(owners, dominators, block_id, view.count, index) or
                            self.instructions[view.pointer].ty != .many_pointer or self.instructions[view.count].ty != .integer)
                            return error.InvalidIr;
                    },
                    .check_index_write => |access| {
                        if (!self.validValue(owners, dominators, block_id, access.base, index) or
                            !self.validValue(owners, dominators, block_id, access.subscript, index) or
                            (instruction.ty != .slice and instruction.ty != .array and instruction.ty != .many_pointer) or
                            !std.meta.eql(instruction.ty, self.instructions[access.base].ty) or
                            self.instructions[access.subscript].ty != .integer)
                            return error.InvalidIr;
                    },
                    .store_index, .array_update => |store| {
                        if (!self.validValue(owners, dominators, block_id, store.base, index) or
                            !self.validValue(owners, dominators, block_id, store.value, index))
                            return error.InvalidIr;
                        const check = self.instructions[store.base].operation;
                        if (check != .check_index_write or check.check_index_write.subscript != store.subscript)
                            return error.InvalidIr;
                        const base_type = self.instructions[store.base].ty;
                        if (instruction.operation == .array_update) {
                            if (base_type != .array or !std.meta.eql(base_type, instruction.ty)) return error.InvalidIr;
                        } else if ((base_type != .slice and base_type != .many_pointer) or
                            !std.meta.eql(instruction.ty, self.instructions[store.value].ty)) return error.InvalidIr;
                    },
                    .failure, .present, .success, .try_value, .is_failure, .is_present, .unwrap_success, .unwrap_optional, .numeric_cast, .logical_not, .negate, .bit_not, .optional_type, .fallible_type, .trim, .lowercase, .bytes_to_string => |value| {
                        if (!self.validValue(owners, dominators, block_id, value, index)) return error.InvalidIr;
                    },
                    .layout_size => |op| {
                        if (!self.validValue(owners, dominators, block_id, op.name, index)) return error.InvalidIr;
                    },
                    .slice_type, .pointer_type, .many_pointer_type => |op| {
                        if (!self.validValue(owners, dominators, block_id, op.operand, index)) return error.InvalidIr;
                    },
                    .array_type => |op| {
                        if (!self.validValue(owners, dominators, block_id, op.elem, index)) return error.InvalidIr;
                        if (!self.validValue(owners, dominators, block_id, op.len, index)) return error.InvalidIr;
                    },
                    .construct_record => |op| {
                        if (op.arguments.start > self.operands.len or
                            op.arguments.count > self.operands.len - op.arguments.start)
                            return error.InvalidIr;
                        for (self.operands[op.arguments.start..][0..op.arguments.count]) |value| {
                            if (!self.validValue(owners, dominators, block_id, value, index)) return error.InvalidIr;
                        }
                    },
                    .anon_record_type => |op| {
                        if (op.fields.start > self.operands.len or
                            op.fields.count > self.operands.len - op.fields.start)
                            return error.InvalidIr;
                        for (self.operands[op.fields.start..][0..op.fields.count]) |value| {
                            if (!self.validValue(owners, dominators, block_id, value, index)) return error.InvalidIr;
                        }
                    },
                    .equal, .not_equal, .less_than, .greater_than, .less_or_equal, .greater_or_equal, .add, .sub, .mul, .div, .mod, .bit_and, .bit_or, .bit_xor, .shift_left, .shift_right, .wrapping_add, .wrapping_sub, .wrapping_mul => |values| {
                        for (values) |value| if (!self.validValue(owners, dominators, block_id, value, index)) return error.InvalidIr;
                    },
                    .call => |call| {
                        if (call.arguments.start > self.operands.len or
                            call.arguments.count > self.operands.len - call.arguments.start)
                            return error.InvalidIr;
                        for (self.operands[call.arguments.start..][0..call.arguments.count]) |value| {
                            if (!self.validValue(owners, dominators, block_id, value, index)) return error.InvalidIr;
                        }
                    },
                }
            }
            switch (block.terminator.operation) {
                .return_value => |value| {
                    const ty = self.result_type orelse return error.InvalidIr;
                    if (!self.validValue(owners, dominators, block_id, value, end) or
                        !std.meta.eql(ty, self.instructions[value].ty)) return error.InvalidIr;
                },
                .return_void => if (self.result_type != null) return error.InvalidIr,
                .invalid_path => {},
                .jump => {},
                .branch => |branch| {
                    if (!self.validValue(owners, dominators, block_id, branch.condition, end) or
                        self.instructions[branch.condition].ty != .boolean)
                        return error.InvalidIr;
                },
            }
        }
    }

    fn validValue(self: Procedure, owners: []const usize, dominators: []const bool, block: usize, value: ValueId, upper: usize) bool {
        return value < upper and dominators[block * self.blocks.len + owners[value]];
    }

    fn pointsTo(terminator: Terminator, target: usize) bool {
        return switch (terminator.operation) {
            .return_value, .return_void, .invalid_path => false,
            .jump => |next| next == target,
            .branch => |branch| branch.then_block == target or branch.else_block == target,
        };
    }
};

pub const Module = struct {
    program: *const interpreter.Program,
    procedures: []const Entry,

    pub const Entry = struct {
        declaration: Ast.NodeId,
        /// External declarations have a signature in the checked program and no lowered body.
        body: ?Procedure = null,
    };

    pub fn deinit(module: Module, allocator: std.mem.Allocator) void {
        for (module.procedures) |entry| if (entry.body) |body| body.deinit(allocator);
        allocator.free(module.procedures);
    }
};

/// The caller keeps program alive until it has finished using the module.
pub fn lowerModule(allocator: std.mem.Allocator, program: *const interpreter.Program, entry_name: []const u8) !Module {
    const forest = &program.forest;
    const entry = blk: {
        for (0..forest.fileCount()) |file| {
            if (forest.moduleOfFile(@intCast(file)) != 0) continue;
            for (forest.children(forest.root(@intCast(file)))) |declaration| {
                if (procedureNode(forest, declaration) != null and
                    std.mem.eql(u8, forest.spelling(declaration), entry_name))
                    break :blk declaration;
            }
        }
        break :blk null;
    } orelse return error.UnknownProcedure;

    var procedures: std.ArrayList(Module.Entry) = .empty;
    errdefer {
        for (procedures.items) |item| if (item.body) |body| body.deinit(allocator);
        procedures.deinit(allocator);
    }
    try procedures.append(allocator, .{ .declaration = entry });

    // Each entry doubles as a worklist item. Mark callees when queued so recursive calls reuse it.
    var next: usize = 0;
    while (next < procedures.items.len) : (next += 1) {
        const declaration = procedures.items[next].declaration;
        const procedure = procedureNode(forest, declaration) orelse return error.InvalidIr;
        if (program.checked.isExternal(procedure)) continue;
        const body = try lower(allocator, program, declaration);
        procedures.items[next].body = body;
        try verifyCheckedOperands(program, body);
        for (body.instructions) |instruction| {
            if (instruction.operation != .call) continue;
            const callee = instruction.operation.call.declaration;
            var seen = false;
            for (procedures.items) |queued| if (std.meta.eql(queued.declaration, callee)) {
                seen = true;
                break;
            };
            if (seen) continue;
            try procedures.append(allocator, .{ .declaration = callee });
        }
    }
    return .{ .program = program, .procedures = try procedures.toOwnedSlice(allocator) };
}

fn procedureNode(forest: *const Ast.Forest, declaration: Ast.NodeId) ?Ast.NodeId {
    if (declaration.file >= forest.fileCount() or declaration.index >= forest.nodeCount(declaration.file)) return null;
    if (forest.tag(declaration) != .named_decl) return null;
    const node = forest.child(declaration);
    return if (forest.tag(node) == .procedure) node else null;
}

pub fn recordField(types: records.TypeTable, base: sema.ScalarType, index: u32) ?records.Field {
    if (base != .record) return null;
    const record = types.record(base.record) orelse return null;
    return if (index < record.fields.len) record.fields[index] else null;
}

// Procedure.verify has already checked value IDs and operand ranges. These checks use the signatures
// and record layouts shared by all procedures in the compilation.
fn verifyCheckedOperands(program: *const interpreter.Program, body: Procedure) error{InvalidIr}!void {
    const types = program.checked.record_types;
    const ast = &program.forest;
    for (body.instructions) |instruction| switch (instruction.operation) {
        .array_view => |local| {
            const array = types.array(body.locals[local].ty.array) orelse return error.InvalidIr;
            if (array.slice != instruction.ty.slice) return error.InvalidIr;
        },
        .address_of => |local| try verifyPointee(types, instruction.ty, body.locals[local].ty),
        .address_field => |address| {
            var ty = body.locals[address.local].ty;
            for (body.field_paths[address.fields.start..][0..address.fields.count]) |index| {
                const descriptor = recordField(types, ty, index) orelse return error.InvalidIr;
                ty = sema.fieldType(types, descriptor.type_id) orelse return error.InvalidIr;
            }
            try verifyPointee(types, instruction.ty, ty);
        },
        .is_present => |value| {
            if (body.instructions[value].ty != .optional or instruction.ty != .boolean) return error.InvalidIr;
        },
        .unwrap_optional => |value| {
            const optional = body.instructions[value].ty;
            if (optional != .optional or !std.meta.eql(optional.optional.scalar(), instruction.ty)) return error.InvalidIr;
        },
        .address_index => |access| {
            const element = indexedType(types, body.instructions[access.base].ty) orelse return error.InvalidIr;
            try verifyPointee(types, instruction.ty, element);
        },
        .dereference => |pointer| try verifyPointee(types, body.instructions[pointer].ty, instruction.ty),
        .store_pointer => |store| try verifyPointee(types, body.instructions[store.pointer].ty, instruction.ty),
        .record => |record| {
            if (instruction.ty != .record or instruction.ty.record != record.type_id) return error.InvalidIr;
            const descriptor = types.record(record.type_id) orelse return error.InvalidIr;
            const values = body.operands[record.fields.start..][0..record.fields.count];
            if (values.len != descriptor.fields.len) return error.InvalidIr;
            for (values, descriptor.fields) |value, field| {
                const ty = sema.fieldType(types, field.type_id) orelse return error.InvalidIr;
                if (!std.meta.eql(ty, body.instructions[value].ty)) return error.InvalidIr;
            }
        },
        .field => |field| {
            const member = recordField(types, body.instructions[field.base].ty, field.index) orelse return error.InvalidIr;
            const ty = sema.fieldType(types, member.type_id) orelse return error.InvalidIr;
            if (!std.meta.eql(ty, instruction.ty)) return error.InvalidIr;
        },
        .field_update => |update| {
            const member = recordField(types, body.instructions[update.base].ty, update.index) orelse return error.InvalidIr;
            const ty = sema.fieldType(types, member.type_id) orelse return error.InvalidIr;
            if (!std.meta.eql(ty, body.instructions[update.value].ty)) return error.InvalidIr;
        },
        .fill_slice => |fill| {
            const element = types.sliceElement(instruction.ty.slice) orelse return error.InvalidIr;
            const ty = sema.fieldType(types, element) orelse return error.InvalidIr;
            if (!std.meta.eql(ty, body.instructions[fill.initial].ty)) return error.InvalidIr;
        },
        .raw_data => |base| {
            const pointer = types.pointer(@backingInt(instruction.ty.many_pointer)) orelse return error.InvalidIr;
            const element = types.sliceElement(body.instructions[base].ty.slice) orelse return error.InvalidIr;
            if (pointer.kind != .many or pointer.pointee != element) return error.InvalidIr;
        },
        .slice_from_parts => |view| {
            const pointer = types.pointer(@backingInt(body.instructions[view.pointer].ty.many_pointer)) orelse return error.InvalidIr;
            const element = types.sliceElement(instruction.ty.slice) orelse return error.InvalidIr;
            if (pointer.kind != .many or pointer.pointee != element) return error.InvalidIr;
        },
        .array => |range| {
            const descriptor = types.array(instruction.ty.array) orelse return error.InvalidIr;
            if (descriptor.ty.len != range.count) return error.InvalidIr;
            const ty = sema.fieldType(types, descriptor.ty.element) orelse return error.InvalidIr;
            for (body.operands[range.start..][0..range.count]) |value| {
                if (!std.meta.eql(ty, body.instructions[value].ty)) return error.InvalidIr;
            }
        },
        .index => |access| {
            const ty = indexedType(types, body.instructions[access.base].ty) orelse return error.InvalidIr;
            if (!std.meta.eql(ty, instruction.ty)) return error.InvalidIr;
        },
        .store_index, .array_update => |store| {
            const ty = indexedType(types, body.instructions[store.base].ty) orelse return error.InvalidIr;
            if (!std.meta.eql(ty, body.instructions[store.value].ty)) return error.InvalidIr;
        },
        .call => |call| {
            const callee = procedureNode(ast, call.declaration) orelse return error.InvalidIr;
            const parts = ast.children(callee);
            const parameters = ast.children(parts[0]);
            const arguments = body.operands[call.arguments.start..][0..call.arguments.count];
            if (arguments.len != parameters.len) return error.InvalidIr;
            const result = procedureResult(program, parts) orelse .unit;
            if (!std.meta.eql(result, instruction.ty)) return error.InvalidIr;
            for (arguments, parameters) |argument, parameter| {
                const ty = program.checked.typeOf(parameter) orelse return error.InvalidIr;
                if (!std.meta.eql(ty, body.instructions[argument].ty)) return error.InvalidIr;
            }
        },
        else => {},
    };
}

fn verifyPointee(types: records.TypeTable, pointer_type: sema.ScalarType, value_type: sema.ScalarType) error{InvalidIr}!void {
    const pointer = types.pointer(@backingInt(pointer_type.pointer)) orelse return error.InvalidIr;
    const pointee = sema.fieldType(types, pointer.pointee) orelse return error.InvalidIr;
    if (pointer.kind != .single or !std.meta.eql(pointee, value_type)) return error.InvalidIr;
}

fn indexedType(types: records.TypeTable, base: sema.ScalarType) ?sema.ScalarType {
    const element = switch (base) {
        .array => |id| (types.array(id) orelse return null).ty.element,
        .slice => |id| types.sliceElement(id) orelse return null,
        .many_pointer => |id| (types.pointer(@backingInt(id)) orelse return null).pointee,
        .string => return .{ .integer = .u8 },
        else => return null,
    };
    return sema.fieldType(types, element);
}

fn procedureResult(program: *const interpreter.Program, parts: []const Ast.NodeId) ?sema.ScalarType {
    return if (parts.len == 3) program.checked.typeOf(parts[1]) else null;
}

pub fn lower(allocator: std.mem.Allocator, program: *const interpreter.Program, declaration: Ast.NodeId) !Procedure {
    const ast = &program.forest;
    const procedure = procedureNode(ast, declaration) orelse return error.ExpectedProcedure;
    const parts = ast.children(procedure);
    var builder: Builder = .{ .allocator = allocator, .program = program };
    errdefer builder.deinit();
    for (ast.children(parts[0])) |parameter| {
        const local = try builder.addLocal(parameter);
        const value = try builder.emit(parameter, .{ .parameter = parameter });
        _ = try builder.emit(parameter, .{ .store_local = .{ .local = local, .value = value } });
    }
    const result_type = procedureResult(program, parts);
    builder.result_type = result_type;
    _ = try builder.lowerBlock(parts[parts.len - 1], result_type == null);
    // Scoped lowering pops every defer frame it pushes, so only the stack remains.
    // Reset it to empty so the errdefer above cannot deinite it a second time
    // if verification fails after this point.
    std.debug.assert(builder.defer_frames.items.len == 0);
    builder.defer_frames.deinit(allocator);
    builder.defer_frames = .empty;
    const instructions = try builder.instructions.toOwnedSlice(allocator);
    errdefer allocator.free(instructions);
    const operands = try builder.operands.toOwnedSlice(allocator);
    errdefer allocator.free(operands);
    const field_paths = try builder.field_paths.toOwnedSlice(allocator);
    errdefer allocator.free(field_paths);
    const blocks = try builder.blocks.toOwnedSlice(allocator);
    errdefer allocator.free(blocks);
    const locals = try builder.local_slots.toOwnedSlice(allocator);
    errdefer allocator.free(locals);
    const string_bytes = try builder.string_bytes.toOwnedSlice(allocator);
    const result: Procedure = .{
        .instructions = instructions,
        .operands = operands,
        .field_paths = field_paths,
        .string_bytes = string_bytes,
        .blocks = blocks,
        .locals = locals,
        .result_type = result_type,
    };
    errdefer allocator.free(string_bytes);
    try result.verify(allocator);
    // Mirror lower()'s success-path cleanup: scoped lowering pops every
    // defer frame it pushes, leaving only the (now empty) stack buffer.
    std.debug.assert(builder.defer_frames.items.len == 0);
    builder.defer_frames.deinit(allocator);
    builder.defer_frames = .empty;
    builder.locals.deinit(allocator);
    return result;
}

/// Lower one checked expression as a synthetic zero-argument procedure that
/// returns the expression's value. This is how compile-time evaluation runs
/// arbitrary expressions (constant initializers, annotation calls, array
/// lengths) through the IR interpreter instead of a tree-walking evaluator:
/// the wrapper's entry identity is the expression's `NodeId`, and calls inside
/// the expression resolve to ordinary module entries. The caller lowers any
/// callees it discovers in the returned procedure and runs a module whose
/// first entry is this wrapper. Expressions are evaluated at module scope, so
/// they may reference named constants (re-lowered from their initializers)
/// but not locals.
pub fn lowerExpression(allocator: std.mem.Allocator, program: *const interpreter.Program, expression: Ast.NodeId) !Procedure {
    const result_type = program.checked.typeOf(expression) orelse return error.UnsupportedIrOperation;
    var builder: Builder = .{ .allocator = allocator, .program = program, .result_type = if (result_type == .unit) null else result_type };
    errdefer builder.deinit();
    const entry = try builder.reserveBlock();
    try builder.startBlock(entry);
    // A fallback `or return ...` inside the expression terminates its own
    // block with a return; the final return below then covers the success path.
    const value = try builder.expression(expression);
    try builder.finishActive(.{
        .span = program.forest.span(expression),
        .operation = if (result_type == .unit) .return_void else .{ .return_value = value },
    });
    const instructions = try builder.instructions.toOwnedSlice(allocator);
    errdefer allocator.free(instructions);
    const operands = try builder.operands.toOwnedSlice(allocator);
    errdefer allocator.free(operands);
    const field_paths = try builder.field_paths.toOwnedSlice(allocator);
    errdefer allocator.free(field_paths);
    const blocks = try builder.blocks.toOwnedSlice(allocator);
    errdefer allocator.free(blocks);
    const locals = try builder.local_slots.toOwnedSlice(allocator);
    errdefer allocator.free(locals);
    const string_bytes = try builder.string_bytes.toOwnedSlice(allocator);
    const result: Procedure = .{
        .instructions = instructions,
        .operands = operands,
        .field_paths = field_paths,
        .string_bytes = string_bytes,
        .blocks = blocks,
        .locals = locals,
        .result_type = if (result_type == .unit) null else result_type,
    };
    errdefer allocator.free(string_bytes);
    try result.verify(allocator);
    // Mirror lower()'s success-path cleanup: scoped lowering pops every
    // defer frame it pushes, leaving only the (now empty) stack buffer.
    std.debug.assert(builder.defer_frames.items.len == 0);
    builder.defer_frames.deinit(allocator);
    builder.defer_frames = .empty;
    builder.locals.deinit(allocator);
    return result;
}

const Builder = struct {
    allocator: std.mem.Allocator,
    program: *const interpreter.Program,
    instructions: std.ArrayList(Instruction) = .empty,
    operands: std.ArrayList(ValueId) = .empty,
    field_paths: std.ArrayList(u32) = .empty,
    string_bytes: std.ArrayList(u8) = .empty,
    blocks: std.ArrayList(Procedure.Block) = .empty,
    local_slots: std.ArrayList(Procedure.Local) = .empty,
    locals: std.AutoHashMapUnmanaged(Ast.NodeId, LocalId) = .empty,
    /// One deferred-expression list per enclosing block, innermost last. Lowering is a
    /// single depth-first pass, so the stack mirrors block nesting at each statement.
    /// The same frame can be emitted on several exit paths (return, break, fallthrough),
    /// so emission detaches and restores the lists instead of draining them.
    defer_frames: std.ArrayList(std.ArrayList(Ast.NodeId)) = .empty,
    /// Result type of the procedure being lowered, used to wrap `try` failures
    /// propagated through deferred cleanup (see the `try_expr` case).
    result_type: ?sema.ScalarType = null,
    active: struct { block: BlockId, start: u32 } = undefined,

    fn deinit(self: *Builder) void {
        self.instructions.deinit(self.allocator);
        self.operands.deinit(self.allocator);
        self.field_paths.deinit(self.allocator);
        self.string_bytes.deinit(self.allocator);
        self.blocks.deinit(self.allocator);
        self.local_slots.deinit(self.allocator);
        self.locals.deinit(self.allocator);
        for (self.defer_frames.items) |*frame| frame.deinit(self.allocator);
        self.defer_frames.deinit(self.allocator);
    }

    fn pushDeferScope(self: *Builder) !void {
        try self.defer_frames.append(self.allocator, .empty);
    }

    fn popDeferScope(self: *Builder) void {
        var frame = self.defer_frames.pop().?;
        frame.deinit(self.allocator);
    }

    fn registerDefer(self: *Builder, node: Ast.NodeId) !void {
        try self.defer_frames.items[self.defer_frames.items.len - 1].append(self.allocator, node);
    }

    fn hasDefers(self: *const Builder, frame_from: usize) bool {
        for (self.defer_frames.items[frame_from..]) |frame| if (frame.items.len != 0) return true;
        return false;
    }

    /// Emit the deferred expressions of frames `frame_from..`, innermost frame first and
    /// reverse registration order within a frame, matching the interpreter's exit order.
    /// The frames are detached while emitting so a deferred `if`/`match`, whose own block
    /// exits emit the innermost frame, cannot re-emit the expressions being emitted.
    fn emitDefers(self: *Builder, frame_from: usize) !void {
        if (frame_from >= self.defer_frames.items.len or !self.hasDefers(frame_from)) return;
        const saved = try self.allocator.alloc(std.ArrayList(Ast.NodeId), self.defer_frames.items.len - frame_from);
        defer self.allocator.free(saved);
        for (saved, frame_from..) |*slot, index| {
            slot.* = self.defer_frames.items[index];
            self.defer_frames.items[index] = .empty;
        }
        errdefer for (saved, frame_from..) |*slot, index| {
            self.defer_frames.items[index].deinit(self.allocator);
            self.defer_frames.items[index] = slot.*;
        };
        var frame_index = saved.len;
        while (frame_index != 0) {
            frame_index -= 1;
            var stray: usize = saved[frame_index].items.len;
            while (stray != 0) {
                stray -= 1;
                try self.emitDeferred(saved[frame_index].items[stray]);
            }
        }
        for (saved, frame_from..) |*slot, index| {
            self.defer_frames.items[index].deinit(self.allocator);
            self.defer_frames.items[index] = slot.*;
        }
    }

    fn emitDeferred(self: *Builder, node: Ast.NodeId) anyerror!void {
        const ast = &self.program.forest;
        const expression_node = sema.unwrapGroups(ast, node);
        switch (ast.tag(expression_node)) {
            .match_expr => {
                _ = try self.lowerMatch(expression_node, false);
            },
            .if_expr => {
                // The checker rejects return/break/continue/`try` inside a deferred
                // expression, so a discarded statement lowering needs no loop targets.
                const continuation = try self.reserveBlock();
                try self.lowerInto(self.active.block, &.{expression_node}, continuation, null, expression_node, null);
                try self.startBlock(continuation);
            },
            else => {
                _ = try self.expression(expression_node);
            },
        }
    }

    /// Lower one AST block with a fresh defer scope. Continuation slices of an enclosing
    /// block call `lowerInto` directly and share its scope instead.
    fn lowerScoped(
        self: *Builder,
        block: BlockId,
        block_node: Ast.NodeId,
        fallthrough: ?BlockId,
        loop: ?LoopTargets,
        result_local: ?LocalId,
    ) anyerror!void {
        try self.pushDeferScope();
        errdefer self.popDeferScope();
        try self.lowerInto(block, self.program.forest.children(block_node), fallthrough, loop, block_node, result_local);
        self.popDeferScope();
    }

    fn addLocal(self: *Builder, declaration: Ast.NodeId) !LocalId {
        const id = std.math.cast(LocalId, self.local_slots.items.len) orelse return error.IrTooLarge;
        try self.local_slots.append(self.allocator, .{
            .declaration = declaration,
            .ty = self.program.checked.typeOf(declaration).?,
        });
        try self.locals.put(self.allocator, declaration, id);
        return id;
    }

    fn addTemporary(self: *Builder, node: Ast.NodeId, ty: sema.ScalarType) !LocalId {
        const id = std.math.cast(LocalId, self.local_slots.items.len) orelse return error.IrTooLarge;
        try self.local_slots.append(self.allocator, .{ .declaration = node, .ty = ty });
        return id;
    }

    /// `defer_depth` counts the defer frames outside the loop body block. Break and
    /// continue emit the frames at and above it (the body's frame and any nested ones)
    /// before leaving the iteration, as the interpreter does on loop control transfer.
    const LoopTargets = struct { continue_block: BlockId, exit: BlockId, defer_depth: usize };

    fn reserveBlock(self: *Builder) !BlockId {
        const id = std.math.cast(BlockId, self.blocks.items.len) orelse return error.IrTooLarge;
        try self.blocks.append(self.allocator, undefined);
        return id;
    }

    fn finishBlock(self: *Builder, block: BlockId, start: u32, terminator: Procedure.Terminator) !void {
        const count = std.math.cast(u32, self.instructions.items.len - start) orelse return error.IrTooLarge;
        self.blocks.items[block] = .{
            .instructions = .{ .start = start, .count = count },
            .terminator = terminator,
        };
    }

    fn startBlock(self: *Builder, block: BlockId) !void {
        self.active = .{
            .block = block,
            .start = std.math.cast(u32, if (block == 0) 0 else self.instructions.items.len) orelse return error.IrTooLarge,
        };
    }

    fn finishActive(self: *Builder, terminator: Procedure.Terminator) !void {
        try self.finishBlock(self.active.block, self.active.start, terminator);
    }

    fn lowerBlock(self: *Builder, block: Ast.NodeId, returns_void: bool) !BlockId {
        const entry = try self.reserveBlock();
        const exit = if (returns_void) try self.reserveBlock() else null;
        try self.lowerScoped(entry, block, exit, null, null);
        if (exit) |target| {
            try self.startBlock(target);
            try self.finishActive(.{ .span = self.program.forest.span(block), .operation = .return_void });
        }
        return entry;
    }

    fn lowerInto(
        self: *Builder,
        block: BlockId,
        statements: []const Ast.NodeId,
        fallthrough: ?BlockId,
        loop: ?LoopTargets,
        scope: Ast.NodeId,
        result_local: ?LocalId,
    ) !void {
        const ast = &self.program.forest;
        try self.startBlock(block);

        for (statements, 0..) |statement, index| switch (ast.tag(statement)) {
            .inferred_decl, .typed_decl => {
                const initializer = if (ast.tag(statement) == .inferred_decl) ast.child(statement) else ast.pair(statement)[1];
                const value = try self.expression(initializer);
                const local = try self.addLocal(statement);
                _ = try self.emit(statement, .{ .store_local = .{ .local = local, .value = value } });
            },
            .assignment => {
                try self.lowerAssignment(statement);
            },
            .expr_stmt => {
                const expression_node = sema.unwrapGroups(ast, ast.child(statement));
                if (ast.tag(expression_node) == .match_expr) {
                    _ = try self.lowerMatch(expression_node, false);
                } else {
                    _ = try self.expression(expression_node);
                }
            },
            .block => {
                // Bare block statement: nested scope (own defer frame via
                // lowerScoped), control rejoins at the join block and the
                // remaining statements lower there.
                const inner = try self.reserveBlock();
                const join = try self.reserveBlock();
                try self.finishActive(.{ .span = ast.span(statement), .operation = .{ .jump = inner } });
                try self.lowerScoped(inner, statement, join, loop, null);
                try self.startBlock(join);
            },
            .match_expr => {
                // Bare match statement: arms lower into blocks, control rejoins
                // at the match join block, and the loop continues there.
                _ = try self.lowerMatch(statement, false);
            },
            .comptime_stmt => {
                if (self.program.checked.constantOf(statement) == null) {
                    // References enclosing locals: only meaningful in
                    // build/handler procs, which run at compile time by
                    // dispatch — lower the block inline so it executes then.
                    const operand = ast.child(statement);
                    const inner = try self.reserveBlock();
                    const join = try self.reserveBlock();
                    try self.finishActive(.{ .span = ast.span(statement), .operation = .{ .jump = inner } });
                    try self.lowerScoped(inner, operand, join, loop, null);
                    try self.startBlock(join);
                }
                // Otherwise the checker already executed it at compile time.
            },
            .return_stmt => {
                try self.lowerReturn(statement);
                return;
            },
            .defer_stmt => {
                try self.registerDefer(ast.child(statement));
            },
            .block_tail => {
                const tail = ast.child(statement);
                if (result_local == null) {
                    // Statement-context tail (the checker discards it): a bare
                    // `if` lowers through the statement path, a `match` through
                    // discarded-match lowering, anything else evaluates and is
                    // discarded. Defers still run on the way to fallthrough.
                    const discarded = sema.unwrapGroups(ast, tail);
                    if (ast.tag(discarded) == .if_expr) {
                        try self.lowerIfStatement(discarded, &.{}, fallthrough, loop, scope, null);
                        return;
                    }
                    if (ast.tag(discarded) == .match_expr) {
                        _ = try self.lowerMatch(discarded, false);
                        // At a value-returning block end there is no
                        // fallthrough block: the checker only lets lowering
                        // reach here when every arm terminates (return /
                        // break / continue), so the match join (now active)
                        // is unreachable. Close it as invalid_path, mirroring
                        // lowerMatch's exhaustion block, instead of demanding
                        // a continuation that cannot exist.
                        const next = fallthrough orelse {
                            try self.finishActive(.{ .span = ast.span(statement), .operation = .invalid_path });
                            return;
                        };
                        try self.emitDefers(self.defer_frames.items.len - 1);
                        try self.finishActive(.{ .span = ast.span(statement), .operation = .{ .jump = next } });
                        return;
                    }
                    _ = try self.expression(tail);
                    const next = fallthrough orelse return error.MissingReturn;
                    try self.emitDefers(self.defer_frames.items.len - 1);
                    try self.finishActive(.{ .span = ast.span(statement), .operation = .{ .jump = next } });
                    return;
                }
                const destination = result_local.?;
                const value = try self.expression(tail);
                _ = try self.emitTyped(statement, self.local_slots.items[destination].ty, .{
                    .store_local = .{ .local = destination, .value = value },
                });
                const next = fallthrough orelse return error.MissingReturn;
                // The tail value is stored first; this block's defers then run at exit,
                // before the value's consumers in the continuation block read it.
                try self.emitDefers(self.defer_frames.items.len - 1);
                try self.finishActive(.{ .span = ast.span(statement), .operation = .{ .jump = next } });
                return;
            },
            .if_expr => {
                try self.lowerIfStatement(statement, statements[index + 1 ..], fallthrough, loop, scope, result_local);
                return;
            },
            .while_stmt => {
                const parts = ast.children(statement);
                const capture = parts.len == 3 and ast.tag(parts[1]) == .capture;
                const body_index: usize = if (capture) 2 else 1;
                if (parts.len != body_index + 1 or ast.tag(parts[body_index]) != .block) return error.UnsupportedIrOperation;
                const header = try self.reserveBlock();
                const body = try self.reserveBlock();
                const capture_block = if (capture) try self.reserveBlock() else body;
                const exit_block = try self.reserveBlock();
                try self.finishActive(.{ .span = ast.span(statement), .operation = .{ .jump = header } });
                try self.startBlock(header);
                const tested = try self.expression(parts[0]);
                const condition = if (capture)
                    try self.emitTyped(statement, .boolean, .{ .is_present = tested })
                else
                    tested;
                try self.finishActive(.{ .span = ast.span(statement), .operation = .{ .branch = .{
                    .condition = condition,
                    .then_block = capture_block,
                    .else_block = exit_block,
                } } });
                if (capture) {
                    try self.startBlock(capture_block);
                    const local = try self.addLocal(parts[1]);
                    const value = try self.emitTyped(parts[1], self.local_slots.items[local].ty, .{ .unwrap_optional = tested });
                    _ = try self.emitTyped(parts[1], self.local_slots.items[local].ty, .{
                        .store_local = .{ .local = local, .value = value },
                    });
                    try self.finishActive(.{ .span = ast.span(parts[1]), .operation = .{ .jump = body } });
                }
                try self.lowerScoped(body, parts[body_index], header, .{
                    .continue_block = header,
                    .exit = exit_block,
                    .defer_depth = self.defer_frames.items.len,
                }, null);
                try self.lowerInto(exit_block, statements[index + 1 ..], fallthrough, loop, scope, result_local);
                return;
            },
            .for_stmt => {
                const parts = ast.children(statement);
                if (parts.len != 3 or ast.tag(parts[2]) != .block) return error.UnsupportedIrOperation;
                const iterable = sema.unwrapGroups(ast, parts[1]);
                const bindings = ast.children(parts[0]);
                if (bindings.len != 1 and bindings.len != 2) return error.UnsupportedIrOperation;
                if (bindings.len == 2 and ast.tag(iterable) == .range) return error.UnsupportedIrOperation;
                var slice: ?ValueId = null;
                const first, const last = if (ast.tag(iterable) == .range) blk: {
                    const range_start, const range_end = ast.pair(iterable);
                    break :blk .{ try self.expression(range_start), try self.expression(range_end) };
                } else blk: {
                    const base = try self.expression(parts[1]);
                    if (self.instructions.items[base].ty != .slice and self.instructions.items[base].ty != .array)
                        return error.UnsupportedIrOperation;
                    slice = base;
                    const index_type: sema.ScalarType = .{ .integer = .u64 };
                    break :blk .{
                        try self.emitTyped(statement, index_type, .{ .constant = 0 }),
                        try self.emitTyped(statement, index_type, .{ .length = base }),
                    };
                };
                const counter_type = self.instructions.items[first].ty;
                const counter = try self.addTemporary(statement, counter_type);
                const limit = try self.addTemporary(statement, counter_type);
                const binding = try self.addLocal(bindings[0]);
                const index_binding: ?LocalId = if (bindings.len == 2) try self.addLocal(bindings[1]) else null;
                _ = try self.emitTyped(statement, counter_type, .{ .store_local = .{ .local = counter, .value = first } });
                const limit_value = if (ast.tag(iterable) == .range and ast.tokenTag(ast.mainToken(iterable)) == .period_period_equal) blk2: {
                    // Inclusive range: exclusive limit is hi+1 (wrapping;
                    // hi == type max is the documented degenerate edge).
                    const one = try self.emitTyped(statement, counter_type, .{ .constant = 1 });
                    break :blk2 try self.emitTyped(statement, counter_type, .{ .wrapping_add = .{ last, one } });
                } else last;
                _ = try self.emitTyped(statement, counter_type, .{ .store_local = .{ .local = limit, .value = limit_value } });

                const header = try self.reserveBlock();
                const bind_block = try self.reserveBlock();
                const body = try self.reserveBlock();
                const increment = try self.reserveBlock();
                const exit_block = try self.reserveBlock();
                try self.finishActive(.{ .span = ast.span(statement), .operation = .{ .jump = header } });

                try self.startBlock(header);
                const current = try self.emitTyped(statement, counter_type, .{ .load_local = counter });
                const end = try self.emitTyped(statement, counter_type, .{ .load_local = limit });
                const condition = try self.emitTyped(statement, .boolean, .{ .less_than = .{ current, end } });
                try self.finishActive(.{ .span = ast.span(statement), .operation = .{ .branch = .{
                    .condition = condition,
                    .then_block = bind_block,
                    .else_block = exit_block,
                } } });

                try self.startBlock(bind_block);
                const subscript = try self.emitTyped(bindings[0], counter_type, .{ .load_local = counter });
                const iteration = if (slice) |base|
                    try self.emit(bindings[0], .{ .index = .{ .base = base, .subscript = subscript } })
                else
                    subscript;
                _ = try self.emit(bindings[0], .{ .store_local = .{ .local = binding, .value = iteration } });
                if (index_binding) |index_local| {
                    _ = try self.emitTyped(bindings[1], counter_type, .{ .store_local = .{ .local = index_local, .value = subscript } });
                }
                try self.finishActive(.{ .span = ast.span(parts[0]), .operation = .{ .jump = body } });

                try self.lowerScoped(body, parts[2], increment, .{
                    .continue_block = increment,
                    .exit = exit_block,
                    .defer_depth = self.defer_frames.items.len,
                }, null);

                try self.startBlock(increment);
                const previous = try self.emitTyped(statement, counter_type, .{ .load_local = counter });
                const one = try self.emitTyped(statement, counter_type, .{ .constant = 1 });
                const next = try self.emitTyped(statement, counter_type, .{ .add = .{ previous, one } });
                _ = try self.emitTyped(statement, counter_type, .{ .store_local = .{ .local = counter, .value = next } });
                try self.finishActive(.{ .span = ast.span(statement), .operation = .{ .jump = header } });

                try self.lowerInto(exit_block, statements[index + 1 ..], fallthrough, loop, scope, result_local);
                return;
            },
            .break_stmt, .continue_stmt => {
                const targets = loop orelse return error.UnsupportedIrOperation;
                const target = if (ast.tag(statement) == .break_stmt) targets.exit else targets.continue_block;
                if (!self.hasDefers(targets.defer_depth)) {
                    try self.finishActive(.{ .span = ast.span(statement), .operation = .{ .jump = target } });
                    return;
                }
                // Loop control leaves the loop body block, so its defers (and those of
                // blocks nested inside it) run before the transfer.
                const cleanup = try self.reserveBlock();
                try self.finishActive(.{ .span = ast.span(statement), .operation = .{ .jump = cleanup } });
                try self.startBlock(cleanup);
                try self.emitDefers(targets.defer_depth);
                try self.finishActive(.{ .span = ast.span(statement), .operation = .{ .jump = target } });
                return;
            },
            else => return error.UnsupportedIrOperation,
        };
        const next = fallthrough orelse {
            // No continuation block: the checker proved this block cannot
            // fall through (every path returns/breaks/continues), so the
            // still-active block (e.g. a match join whose arms all return)
            // is unreachable. Close it as invalid_path rather than demanding
            // a continuation that cannot exist.
            try self.finishActive(.{ .span = ast.span(scope), .operation = .invalid_path });
            return;
        };
        try self.emitDefers(self.defer_frames.items.len - 1);
        try self.finishActive(.{ .span = ast.span(scope), .operation = .{ .jump = next } });
    }

    /// Lower an `if` in statement position within the active block, then the
    /// remaining statements (`rest`) in its continuation. Shared by the
    /// statement case and discarded block tails, which must continue the
    /// active block without restarting it.
    fn lowerIfStatement(
        self: *Builder,
        statement: Ast.NodeId,
        rest: []const Ast.NodeId,
        fallthrough: ?BlockId,
        loop: ?LoopTargets,
        scope: Ast.NodeId,
        result_local: ?LocalId,
    ) anyerror!void {
        const ast = &self.program.forest;
        const parts = ast.children(statement);
        const capture = ast.tag(parts[1]) == .capture;
        const then_index: usize = if (capture) 2 else 1;
        if (parts.len < then_index + 1 or parts.len > then_index + 2 or ast.tag(parts[then_index]) != .block)
            return error.UnsupportedIrOperation;
        const tested = try self.expression(parts[0]);
        const condition = if (capture)
            try self.emitTyped(statement, .boolean, .{ .is_present = tested })
        else
            tested;
        const continuation: ?BlockId = if (rest.len != 0 or fallthrough != null) try self.reserveBlock() else null;
        const then_block = try self.reserveBlock();
        const capture_block = if (capture) try self.reserveBlock() else then_block;
        const else_block = if (parts.len == then_index + 2) try self.reserveBlock() else continuation orelse return error.MissingReturn;
        try self.finishActive(.{ .span = ast.span(statement), .operation = .{ .branch = .{
            .condition = condition,
            .then_block = capture_block,
            .else_block = else_block,
        } } });
        if (capture) {
            try self.startBlock(capture_block);
            const local = try self.addLocal(parts[1]);
            const value = try self.emitTyped(parts[1], self.local_slots.items[local].ty, .{ .unwrap_optional = tested });
            _ = try self.emitTyped(parts[1], self.local_slots.items[local].ty, .{
                .store_local = .{ .local = local, .value = value },
            });
            try self.finishActive(.{ .span = ast.span(parts[1]), .operation = .{ .jump = then_block } });
        }
        try self.lowerScoped(then_block, parts[then_index], continuation, loop, null);
        if (parts.len == then_index + 2) {
            const alternative = parts[then_index + 1];
            switch (ast.tag(alternative)) {
                .block => try self.lowerScoped(else_block, alternative, continuation, loop, null),
                .if_expr => try self.lowerInto(else_block, &.{alternative}, continuation, loop, alternative, null),
                else => return error.UnsupportedIrOperation,
            }
        }
        if (continuation) |next| try self.lowerInto(next, rest, fallthrough, loop, scope, result_local);
    }

    fn lowerReturn(self: *Builder, statement: Ast.NodeId) !void {
        const ast = &self.program.forest;
        const data = ast.data(statement);
        // Evaluate the return value before any deferred expression runs, as the
        // interpreter does; the cleanup block then returns that already-computed value.
        const value: ?ValueId = if (data == .node) try self.expression(ast.child(statement)) else null;
        if (!self.hasDefers(0)) {
            try self.finishActive(.{ .span = ast.span(statement), .operation = if (value) |v| .{ .return_value = v } else .return_void });
            return;
        }
        const cleanup = try self.reserveBlock();
        try self.finishActive(.{ .span = ast.span(statement), .operation = .{ .jump = cleanup } });
        try self.startBlock(cleanup);
        try self.emitDefers(0);
        try self.finishActive(.{ .span = ast.span(statement), .operation = if (value) |v| .{ .return_value = v } else .return_void });
    }

    fn lowerAssignment(self: *Builder, statement: Ast.NodeId) !void {
        const ast = &self.program.forest;
        const left, const right = ast.pair(statement);
        const target = sema.unwrapGroups(ast, left);
        const operator = ast.tokenTag(ast.mainToken(statement));
        const pointer = if (ast.tag(target) == .dereference) blk: {
            const operand = try self.expression(ast.child(target));
            break :blk try self.emitTyped(target, self.instructions.items[operand].ty, .{ .check_pointer_write = operand });
        } else null;
        const element = if (ast.tag(target) == .index) blk: {
            const base_node, const subscript_node = ast.pair(target);
            const base = try self.lowerIndexBase(base_node);
            const subscript = try self.expression(subscript_node);
            const checked_base = try self.emitTyped(target, self.instructions.items[base].ty, .{
                .check_index_write = .{ .base = base, .subscript = subscript },
            });
            break :blk Instruction.Operation{ .index = .{ .base = checked_base, .subscript = subscript } };
        } else null;
        const old = if (operator == .equal)
            null
        else if (element) |access|
            try self.emit(target, access)
        else if (pointer) |address|
            try self.emit(target, .{ .dereference = address })
        else
            try self.expression(left);
        const replacement = try self.expression(right);
        const value = if (old) |previous| try self.emit(target, switch (operator) {
            .plus_equal => .{ .add = .{ previous, replacement } },
            .minus_equal => .{ .sub = .{ previous, replacement } },
            .asterisk_equal => .{ .mul = .{ previous, replacement } },
            .slash_equal => .{ .div = .{ previous, replacement } },
            .ampersand_equal => .{ .bit_and = .{ previous, replacement } },
            .pipe_equal => .{ .bit_or = .{ previous, replacement } },
            .caret_equal => .{ .bit_xor = .{ previous, replacement } },
            .angle_bracket_left_angle_bracket_left_equal => .{ .shift_left = .{ previous, replacement } },
            .angle_bracket_right_angle_bracket_right_equal => .{ .shift_right = .{ previous, replacement } },
            .plus_percent_equal => .{ .wrapping_add = .{ previous, replacement } },
            .minus_percent_equal => .{ .wrapping_sub = .{ previous, replacement } },
            .asterisk_percent_equal => .{ .wrapping_mul = .{ previous, replacement } },
            else => return error.UnsupportedIrOperation,
        }) else replacement;
        if (element) |access| {
            const base = access.index.base;
            const update: IndexedUpdate = .{ .base = base, .subscript = access.index.subscript, .value = value };
            const base_type = self.instructions.items[base].ty;
            if (base_type == .array) {
                const array = try self.emitTyped(target, base_type, .{ .array_update = update });
                try self.writeTarget(ast.pair(target)[0], array);
            } else {
                _ = try self.emit(target, .{ .store_index = update });
            }
        } else if (pointer) |address| {
            _ = try self.emit(target, .{ .store_pointer = .{ .pointer = address, .value = value } });
        } else try self.writeTarget(left, value);
    }

    fn writeTarget(self: *Builder, expression_node: Ast.NodeId, value: ValueId) !void {
        const ast = &self.program.forest;
        var path: std.ArrayList(Ast.NodeId) = .empty;
        defer path.deinit(self.allocator);
        var target = sema.unwrapGroups(ast, expression_node);
        while (ast.tag(target) == .field_access) {
            try path.append(self.allocator, target);
            target = sema.unwrapGroups(ast, ast.child(target));
        }
        if (ast.tag(target) != .identifier) return error.UnsupportedIrOperation;
        const declaration = self.program.checked.bindingOf(target).?;
        const local = self.locals.get(declaration) orelse return error.UnsupportedIrOperation;
        if (path.items.len == 0) {
            _ = try self.emit(target, .{ .store_local = .{ .local = local, .value = value } });
            return;
        }

        var parents: std.ArrayList(ValueId) = .empty;
        defer parents.deinit(self.allocator);
        var record = try self.emit(target, .{ .load_local = local });
        var remaining = path.items.len;
        while (remaining != 0) {
            remaining -= 1;
            const field = path.items[remaining];
            try parents.append(self.allocator, record);
            if (remaining != 0) {
                record = try self.emit(field, .{ .field = .{
                    .base = record,
                    .index = std.math.cast(u32, self.program.checked.fieldIndexOf(field).?) orelse return error.IrTooLarge,
                } });
            }
        }

        var replacement = value;
        for (path.items, 0..) |field, index| {
            const parent = parents.items[path.items.len - 1 - index];
            replacement = try self.emitTyped(field, self.instructions.items[parent].ty, .{ .field_update = .{
                .base = parent,
                .index = std.math.cast(u32, self.program.checked.fieldIndexOf(field).?) orelse return error.IrTooLarge,
                .value = replacement,
            } });
        }
        _ = try self.emit(target, .{ .store_local = .{ .local = local, .value = replacement } });
    }

    fn emit(self: *Builder, node: Ast.NodeId, operation: Instruction.Operation) !ValueId {
        const ty = self.program.checked.typeOf(node) orelse return error.UnsupportedIrOperation;
        return self.emitTyped(node, ty, operation);
    }

    fn emitTyped(self: *Builder, node: Ast.NodeId, ty: sema.ScalarType, operation: Instruction.Operation) !ValueId {
        const id = std.math.cast(ValueId, self.instructions.items.len) orelse return error.IrTooLarge;
        try self.instructions.append(self.allocator, .{
            .span = self.program.forest.span(node),
            .ty = ty,
            .operation = operation,
        });
        return id;
    }

    fn expression(self: *Builder, node: Ast.NodeId) anyerror!ValueId {
        var value = try self.rawExpression(node);
        const coercion = self.program.checked.coercionOf(node);
        if (coercion.present) {
            const payload = primitive(self.instructions.items[value].ty) orelse return error.UnsupportedIrOperation;
            value = try self.emitTyped(node, .{ .optional = payload }, .{ .present = value });
        }
        if (coercion.success) {
            const ty = self.instructions.items[value].ty;
            const result: sema.ScalarType = if (ty == .optional)
                .{ .fallible_optional = ty.optional }
            else
                .{ .fallible = primitive(ty) orelse return error.UnsupportedIrOperation };
            value = try self.emitTyped(node, result, .{ .success = value });
        }
        return value;
    }

    fn rawExpression(self: *Builder, node: Ast.NodeId) anyerror!ValueId {
        const ast = &self.program.forest;
        const tag = ast.tag(node);
        if (self.program.checked.constantOf(node)) |value| {
            if (value == .integer) return self.emit(node, .{ .constant = value.integer });
            if (value == .float) return self.emit(node, .{ .float = value.float });
            if (value == .absent) return self.emit(node, .{ .absent = {} });
            if (value == .boolean) return self.emit(node, .{ .boolean = value.boolean });
            if (value == .type_value) return self.emit(node, .{ .type_value = value.type_value });
            if (value == .string) {
                const start = std.math.cast(u32, self.string_bytes.items.len) orelse return error.IrTooLarge;
                const count = std.math.cast(u32, value.string.len) orelse return error.IrTooLarge;
                try self.string_bytes.appendSlice(self.allocator, value.string);
                return self.emit(node, .{ .string = .{ .start = start, .count = count } });
            }
            // Aggregate constants fall through: the identifier case re-lowers
            // the named declaration's initializer, reproducing copy semantics.
        }
        return switch (tag) {
            .literal, .pattern_literal => blk: {
                const token = ast.mainToken(node);
                const token_tag = ast.tokenTag(token);
                if (token_tag == .keyword_true or token_tag == .keyword_false)
                    break :blk self.emit(node, .{ .boolean = token_tag == .keyword_true });
                if (token_tag == .string_literal) {
                    const decoded = try std.zig.string_literal.parseAlloc(self.allocator, ast.spelling(node));
                    defer self.allocator.free(decoded);
                    const start = std.math.cast(u32, self.string_bytes.items.len) orelse return error.IrTooLarge;
                    const count = std.math.cast(u32, decoded.len) orelse return error.IrTooLarge;
                    try self.string_bytes.appendSlice(self.allocator, decoded);
                    break :blk self.emit(node, .{ .string = .{ .start = start, .count = count } });
                }
                break :blk error.UnsupportedIrOperation;
            },
            .identifier => blk: {
                const binding = self.program.checked.bindingOf(node).?;
                if (self.locals.get(binding)) |local| break :blk self.emit(node, .{ .load_local = local });
                // A named constant's value is its initializer, lowered afresh so
                // aggregate constants keep copy semantics at each reference.
                const definition = ast.child(binding);
                if (ast.tag(binding) == .named_decl and
                    ast.tag(definition) != .procedure and
                    ast.tag(definition) != .struct_type and
                    ast.tag(definition) != .enum_type)
                    break :blk self.expression(definition);
                return error.UnsupportedIrOperation;
            },
            .grouped_expr => self.expression(ast.child(node)),
            .comptime_expr => blk: {
                // The checker evaluated this at compile time and stored the
                // folded value; emit it as a literal (scalars/strings v1).
                const value = self.program.checked.constantOf(node) orelse return error.UnsupportedIrOperation;
                break :blk switch (value) {
                    .integer => |int| try self.emit(node, .{ .constant = int }),
                    .boolean => |flag| try self.emit(node, .{ .boolean = flag }),
                    .float => |float| try self.emit(node, .{ .float = float }),
                    .string => |bytes| blk2: {
                        const start: u32 = @intCast(self.string_bytes.items.len);
                        try self.string_bytes.appendSlice(self.allocator, bytes);
                        break :blk2 try self.emit(node, .{ .string = .{ .start = start, .count = @intCast(bytes.len) } });
                    },
                    else => return error.UnsupportedIrOperation,
                };
            },
            .block => blk: {
                // Block as a value (comptime blocks reach here through the
                // evaluator's synthetic wrapper): lower scoped, load the tail.
                const ty = self.program.checked.typeOf(node) orelse .unit;
                const local = try self.addTemporary(node, ty);
                const join = try self.reserveBlock();
                const inner = try self.reserveBlock();
                try self.finishActive(.{ .span = ast.span(node), .operation = .{ .jump = inner } });
                try self.lowerScoped(inner, node, join, null, local);
                try self.startBlock(join);
                break :blk try self.emitTyped(node, ty, .{ .load_local = local });
            },
            .try_expr => blk: {
                const operand = try self.expression(ast.child(node));
                if (!self.hasDefers(0)) break :blk self.emit(node, .{ .try_value = operand });
                // A failure propagates like a return: deferred expressions in
                // every enclosing block run first. Branch to a cleanup block
                // that emits them (innermost first) and returns the failure,
                // success-wrapped if the operand's fallible type differs from
                // the procedure result type; the success path continues here.
                const failed = try self.emitTyped(node, .boolean, .{ .is_failure = operand });
                const cleanup = try self.reserveBlock();
                const success_block = try self.reserveBlock();
                try self.finishActive(.{ .span = ast.span(node), .operation = .{ .branch = .{
                    .condition = failed,
                    .then_block = cleanup,
                    .else_block = success_block,
                } } });
                try self.startBlock(cleanup);
                try self.emitDefers(0);
                const failure_value = if (self.result_type) |result| wrap: {
                    if (std.meta.eql(self.instructions.items[operand].ty, result)) break :wrap operand;
                    break :wrap try self.emitTyped(node, result, .{ .success = operand });
                } else operand;
                try self.finishActive(.{ .span = ast.span(node), .operation = .{ .return_value = failure_value } });
                try self.startBlock(success_block);
                break :blk self.emit(node, .{ .try_value = operand });
            },
            .recover => self.lowerRecovery(node),
            .match_expr => (try self.lowerMatch(node, true)).?,
            .if_expr => self.lowerValueIf(node),
            .struct_literal => self.lowerRecordLiteral(node),
            .array_literal => blk: {
                const elements = ast.children(node);
                const values = try self.allocator.alloc(ValueId, elements.len);
                defer self.allocator.free(values);
                for (values, elements) |*value, element| value.* = try self.expression(element);
                break :blk self.emit(node, .{ .array = try self.appendOperands(values) });
            },
            .enum_literal => self.emit(node, .{ .enumeration = .{
                .type_id = self.program.checked.typeOf(node).?.enumeration,
                .variant = std.math.cast(u32, self.program.checked.fieldIndexOf(node).?) orelse return error.IrTooLarge,
                .payload = .{ .start = 0, .count = 0 },
            } }),
            .field_access => self.lowerFieldAccess(node, ast.child(node)),
            .index => self.lowerIndex(node, ast.pair(node)),
            .address_of => blk: {
                const place = sema.unwrapGroups(ast, ast.child(node));
                if (ast.tag(place) == .index) {
                    const base, const subscript = ast.pair(place);
                    break :blk self.emit(node, .{ .address_index = .{
                        .base = try self.lowerIndexBase(base),
                        .subscript = try self.expression(subscript),
                    } });
                }
                if (ast.tag(place) == .field_access) {
                    var chain: std.ArrayList(u32) = .empty;
                    defer chain.deinit(self.allocator);
                    var target = place;
                    while (ast.tag(target) == .field_access) {
                        try chain.append(self.allocator, std.math.cast(u32, self.program.checked.fieldIndexOf(target).?) orelse return error.IrTooLarge);
                        target = sema.unwrapGroups(ast, ast.child(target));
                    }
                    const local = self.locals.get(self.program.checked.bindingOf(target).?) orelse return error.UnsupportedIrOperation;
                    const start = std.math.cast(u32, self.field_paths.items.len) orelse return error.IrTooLarge;
                    // The chain was collected leaf-first; store it root-first.
                    var index = chain.items.len;
                    while (index != 0) {
                        index -= 1;
                        try self.field_paths.append(self.allocator, chain.items[index]);
                    }
                    const count = std.math.cast(u32, chain.items.len) orelse return error.IrTooLarge;
                    break :blk self.emit(node, .{ .address_field = .{ .local = local, .fields = .{ .start = start, .count = count } } });
                }
                const local = self.locals.get(self.program.checked.bindingOf(place).?) orelse return error.UnsupportedIrOperation;
                break :blk self.emit(node, .{ .address_of = local });
            },
            .dereference => self.emit(node, .{ .dereference = try self.expression(ast.child(node)) }),
            .logical_and, .logical_or => self.lowerShortCircuit(node, tag == .logical_and),
            .anon_record_type => blk: {
                var operands: std.ArrayList(ValueId) = .empty;
                defer operands.deinit(self.allocator);
                for (ast.children(node)) |child| {
                    if (ast.tag(child) != .field) continue;
                    const field_children = ast.children(child);
                    try operands.append(self.allocator, try self.typeValueExpression(field_children[field_children.len - 1]));
                }
                const range = try self.appendOperands(operands.items);
                break :blk self.emit(node, .{ .anon_record_type = .{ .site = node, .fields = range } });
            },
            .logical_not, .negate, .bit_not => blk: {
                const operand = try self.expression(ast.child(node));
                break :blk self.emit(node, switch (tag) {
                    .logical_not => .{ .logical_not = operand },
                    .negate => .{ .negate = operand },
                    .bit_not => .{ .bit_not = operand },
                    else => unreachable,
                });
            },
            .equal, .not_equal, .less_than, .greater_than, .less_or_equal, .greater_or_equal => blk: {
                const left_value = try self.expression(ast.pair(node)[0]);
                const right_value = try self.expression(ast.pair(node)[1]);
                break :blk self.emit(node, switch (tag) {
                    .equal => .{ .equal = .{ left_value, right_value } },
                    .not_equal => .{ .not_equal = .{ left_value, right_value } },
                    .less_than => .{ .less_than = .{ left_value, right_value } },
                    .greater_than => .{ .greater_than = .{ left_value, right_value } },
                    .less_or_equal => .{ .less_or_equal = .{ left_value, right_value } },
                    .greater_or_equal => .{ .greater_or_equal = .{ left_value, right_value } },
                    else => unreachable,
                });
            },
            .add, .sub, .mul, .div, .mod, .bit_and, .bit_or, .bit_xor, .shift_left, .shift_right, .wrapping_add, .wrapping_sub, .wrapping_mul => blk: {
                const left_value = try self.expression(ast.pair(node)[0]);
                const right_value = try self.expression(ast.pair(node)[1]);
                break :blk try self.emit(node, switch (tag) {
                    .add => .{ .add = .{ left_value, right_value } },
                    .sub => .{ .sub = .{ left_value, right_value } },
                    .mul => .{ .mul = .{ left_value, right_value } },
                    .div => .{ .div = .{ left_value, right_value } },
                    .mod => .{ .mod = .{ left_value, right_value } },
                    .bit_and => .{ .bit_and = .{ left_value, right_value } },
                    .bit_or => .{ .bit_or = .{ left_value, right_value } },
                    .bit_xor => .{ .bit_xor = .{ left_value, right_value } },
                    .shift_left => .{ .shift_left = .{ left_value, right_value } },
                    .shift_right => .{ .shift_right = .{ left_value, right_value } },
                    .wrapping_add => .{ .wrapping_add = .{ left_value, right_value } },
                    .wrapping_sub => .{ .wrapping_sub = .{ left_value, right_value } },
                    .wrapping_mul => .{ .wrapping_mul = .{ left_value, right_value } },
                    else => unreachable,
                });
            },
            .call, .pipe => self.lowerCall(node),
            else => error.UnsupportedIrOperation,
        };
    }

    fn lowerRecordLiteral(self: *Builder, node: Ast.NodeId) !ValueId {
        const ast = &self.program.forest;
        const initializers = ast.children(node);
        const field_values = try self.allocator.alloc(ValueId, initializers.len);
        defer self.allocator.free(field_values);
        // Initializers run in source order. The aggregate consumes their results in field order.
        for (initializers) |initializer| {
            const field_index = self.program.checked.fieldIndexOf(initializer).?;
            field_values[field_index] = try self.expression(ast.child(initializer));
        }
        return self.emit(node, .{ .record = .{
            .type_id = self.program.checked.typeOf(node).?.record,
            .fields = try self.appendOperands(field_values),
        } });
    }

    fn lowerFieldAccess(self: *Builder, node: Ast.NodeId, base_node: Ast.NodeId) !ValueId {
        const base = try self.expression(base_node);
        switch (self.instructions.items[base].ty) {
            .slice, .array, .string => return self.emit(node, .{ .length = base }),
            .record => {},
            else => return error.UnsupportedIrOperation,
        }
        const index = std.math.cast(u32, self.program.checked.fieldIndexOf(node).?) orelse return error.IrTooLarge;
        return self.emit(node, .{ .field = .{ .base = base, .index = index } });
    }

    fn lowerIndex(self: *Builder, node: Ast.NodeId, operands: struct { Ast.NodeId, Ast.NodeId }) !ValueId {
        const ast = &self.program.forest;
        const subscript = sema.unwrapGroups(ast, operands[1]);
        const ty = self.program.checked.typeOf(operands[0]).?;
        const base = if (ty == .array and ast.tag(subscript) == .range)
            try self.lowerArrayView(operands[0], ty.array)
        else
            try self.expression(operands[0]);
        if (ast.tag(subscript) == .range) {
            const begin, const end = ast.pair(subscript);
            const raw_end = try self.expression(end);
            const end_value = if (ast.tokenTag(ast.mainToken(subscript)) == .period_period_equal) blk: {
                const end_ty = self.instructions.items[raw_end].ty;
                const one = try self.emitTyped(node, end_ty, .{ .constant = 1 });
                break :blk try self.emitTyped(node, end_ty, .{ .wrapping_add = .{ raw_end, one } });
            } else raw_end;
            return self.emit(node, .{ .subslice = .{
                .base = base,
                .begin = try self.expression(begin),
                .end = end_value,
            } });
        }
        return self.emit(node, .{ .index = .{ .base = base, .subscript = try self.expression(subscript) } });
    }

    fn lowerArrayView(self: *Builder, operand: Ast.NodeId, array: records.TypeId) !ValueId {
        const node = sema.unwrapGroups(&self.program.forest, operand);
        const local = self.locals.get(self.program.checked.bindingOf(node).?) orelse return error.UnsupportedIrOperation;
        const slice = self.program.checked.record_types.array(array).?.slice;
        return self.emitTyped(operand, .{ .slice = slice }, .{ .array_view = local });
    }

    fn lowerIndexBase(self: *Builder, operand: Ast.NodeId) !ValueId {
        const ast = &self.program.forest;
        const ty = self.program.checked.typeOf(operand).?;
        return if (ty == .array and ast.tag(sema.unwrapGroups(ast, operand)) == .identifier)
            self.lowerArrayView(operand, ty.array)
        else
            self.expression(operand);
    }

    /// Evaluate a type node to a type value: parameters load their bound
    /// type, named types become type_value constants, and composites reuse
    /// the constructor IR ops.
    fn typeValueExpression(self: *Builder, node: Ast.NodeId) anyerror!ValueId {
        const ast = &self.program.forest;
        return switch (ast.tag(node)) {
            .type_named => blk: {
                if (self.program.checked.bindingOf(node)) |binding| {
                    if (ast.tag(binding) == .parameter) {
                        const local = self.locals.get(binding) orelse return error.UnsupportedIrOperation;
                        break :blk try self.emitTyped(node, .meta_type, .{ .load_local = local });
                    }
                }
                const start = ast.mainToken(node);
                const end = ast.tokenData(node);
                const key = ast.scopedPath(start, end) orelse return error.UnsupportedIrOperation;
                if (end.index == start.index + 1) {
                    if (sema.builtinType(key.name)) |ty| break :blk try self.emitTyped(node, .meta_type, .{ .type_value = ty });
                }
                if (self.program.checked.record_types.namedRecord(key)) |id|
                    break :blk try self.emitTyped(node, .meta_type, .{ .type_value = .{ .record = id } });
                for (self.program.checked.enums) |descriptor| {
                    if (ast.nodeModule(descriptor.declaration) == key.module and std.mem.eql(u8, descriptor.name, key.name))
                        break :blk try self.emitTyped(node, .meta_type, .{ .type_value = .{ .enumeration = descriptor.type_id } });
                }
                // Computed alias: fall back to the checked type if recorded.
                if (self.program.checked.typeOf(node)) |ty|
                    break :blk try self.emitTyped(node, .meta_type, .{ .type_value = ty });
                return error.UnsupportedIrOperation;
            },
            .type_slice => self.emitTyped(node, .meta_type, .{ .slice_type = .{ .site = node, .operand = try self.typeValueExpression(ast.child(node)) } }),
            .type_pointer => self.emitTyped(node, .meta_type, .{ .pointer_type = .{ .site = node, .operand = try self.typeValueExpression(ast.child(node)) } }),
            .type_many_pointer => self.emitTyped(node, .meta_type, .{ .many_pointer_type = .{ .site = node, .operand = try self.typeValueExpression(ast.child(node)) } }),
            .type_optional => self.emitTyped(node, .meta_type, .{ .optional_type = try self.typeValueExpression(ast.child(node)) }),
            .type_array => blk: {
                const length_node, const element_node = ast.pair(node);
                const len_value = if (self.program.checked.constantOf(length_node)) |constant| blk2: {
                    if (constant != .integer) return error.UnsupportedIrOperation;
                    break :blk2 try self.emitTyped(length_node, .{ .integer = .u64 }, .{ .constant = constant.integer });
                } else if (ast.tag(length_node) == .literal) blk2: {
                    const parsed = sema.integerLiteral(ast.spelling(length_node), false, .u64) catch return error.UnsupportedIrOperation;
                    break :blk2 try self.emitTyped(length_node, .{ .integer = .u64 }, .{ .constant = parsed });
                } else
                    try self.expression(length_node);
                break :blk self.emitTyped(node, .meta_type, .{ .array_type = .{
                    .site = node,
                    .elem = try self.typeValueExpression(element_node),
                    .len = len_value,
                } });
            },
            else => self.expression(node),
        };
    }

    fn lowerCall(self: *Builder, node: Ast.NodeId) !ValueId {
        const ast = &self.program.forest;
        const site = sema.callSite(ast, node);
        const is_variant = ast.tag(site.callee) == .enum_literal;
        const declaration = self.program.checked.bindingOf(site.callee);
        if (declaration == null and !is_variant) {
            const name = ast.spelling(site.callee);
            if (std.mem.eql(u8, name, "fill_slice")) {
                return self.emit(node, .{ .fill_slice = .{
                    .count = try self.expression(site.arguments.at(0)),
                    .initial = try self.expression(site.arguments.at(1)),
                } });
            }
            if (std.mem.eql(u8, name, "raw_data")) {
                return self.emit(node, .{ .raw_data = try self.expression(site.arguments.at(0)) });
            }
            if (std.mem.eql(u8, name, "slice_from_parts")) {
                return self.emit(node, .{ .slice_from_parts = .{
                    .pointer = try self.expression(site.arguments.at(0)),
                    .count = try self.expression(site.arguments.at(1)),
                } });
            }
            if (std.mem.eql(u8, name, "bytes_to_string")) {
                return self.emit(node, .{ .bytes_to_string = try self.expression(site.arguments.at(0)) });
            }
            if (std.mem.eql(u8, name, "trim")) {
                return self.emit(node, .{ .trim = try self.expression(site.arguments.at(0)) });
            }
            if (std.mem.eql(u8, name, "lowercase")) {
                return self.emit(node, .{ .lowercase = try self.expression(site.arguments.at(0)) });
            }
            if (std.mem.eql(u8, name, "optional_type")) {
                return self.emit(node, .{ .optional_type = try self.expression(site.arguments.at(0)) });
            }
            if (std.mem.eql(u8, name, "fallible_type")) {
                return self.emit(node, .{ .fallible_type = try self.expression(site.arguments.at(0)) });
            }
            if (std.mem.eql(u8, name, "slice_type")) {
                return self.emit(node, .{ .slice_type = .{ .site = node, .operand = try self.expression(site.arguments.at(0)) } });
            }
            if (std.mem.eql(u8, name, "pointer_type")) {
                return self.emit(node, .{ .pointer_type = .{ .site = node, .operand = try self.expression(site.arguments.at(0)) } });
            }
            if (std.mem.eql(u8, name, "many_pointer_type")) {
                return self.emit(node, .{ .many_pointer_type = .{ .site = node, .operand = try self.expression(site.arguments.at(0)) } });
            }
            if (std.mem.eql(u8, name, "array_type")) {
                return self.emit(node, .{ .array_type = .{
                    .site = node,
                    .elem = try self.expression(site.arguments.at(0)),
                    .len = try self.expression(site.arguments.at(1)),
                } });
            }
            if (std.mem.eql(u8, name, "layout_size")) {
                return self.emit(node, .{ .layout_size = .{
                    .name = try self.expression(site.arguments.at(0)),
                    .site = node,
                } });
            }
            if (std.mem.eql(u8, name, "record_type_of")) {
                const arguments = try self.allocator.alloc(ValueId, site.arguments.len());
                defer self.allocator.free(arguments);
                for (arguments, 0..) |*value, index| value.* = try self.expression(site.arguments.at(index));
                return self.emit(node, .{ .construct_record = .{
                    .site = node,
                    .arguments = try self.appendOperands(arguments),
                } });
            }
            if (site.arguments.len() != 1) return error.UnsupportedIrOperation;
            const argument = site.arguments.at(0);
            if (std.mem.eql(u8, ast.spelling(site.callee), "fail"))
                return self.emit(node, .{ .failure = try self.expression(argument) });
            const target = self.program.checked.typeOf(node) orelse return error.UnsupportedIrOperation;
            if (target != .integer and target != .float) return error.UnsupportedIrOperation;
            return self.emit(node, .{ .numeric_cast = try self.expression(argument) });
        }

        const arguments = try self.allocator.alloc(ValueId, site.arguments.len());
        defer self.allocator.free(arguments);
        // Lowering an argument can append operands for another call. Save this call's range afterwards.
        for (arguments, 0..) |*value, index| value.* = try self.expression(site.arguments.at(index));
        const operand_range = try self.appendOperands(arguments);
        if (is_variant) return self.emit(node, .{ .enumeration = .{
            .type_id = self.program.checked.typeOf(node).?.enumeration,
            .variant = std.math.cast(u32, self.program.checked.fieldIndexOf(node).?) orelse return error.IrTooLarge,
            .payload = operand_range,
        } });
        return self.emitTyped(node, self.program.checked.typeOf(node) orelse .unit, .{
            .call = .{ .declaration = declaration.?, .arguments = operand_range },
        });
    }

    fn lowerShortCircuit(self: *Builder, node: Ast.NodeId, is_and: bool) !ValueId {
        const ast = &self.program.forest;
        const left, const right = ast.pair(node);
        const condition = try self.expression(left);
        const result = try self.addTemporary(node, .boolean);
        _ = try self.emitTyped(node, .boolean, .{ .store_local = .{ .local = result, .value = condition } });

        const rhs = try self.reserveBlock();
        const join = try self.reserveBlock();
        const span = ast.span(node);
        try self.finishActive(.{ .span = span, .operation = .{ .branch = .{
            .condition = condition,
            .then_block = if (is_and) rhs else join,
            .else_block = if (is_and) join else rhs,
        } } });
        try self.startBlock(rhs);
        const value = try self.expression(right);
        _ = try self.emitTyped(node, .boolean, .{ .store_local = .{ .local = result, .value = value } });
        try self.finishActive(.{ .span = span, .operation = .{ .jump = join } });
        try self.startBlock(join);
        return self.emitTyped(node, .boolean, .{ .load_local = result });
    }

    fn lowerValueIf(self: *Builder, node: Ast.NodeId) anyerror!ValueId {
        const ty = self.program.checked.typeOf(node).?;
        const result = try self.addTemporary(node, ty);
        const join = try self.reserveBlock();
        try self.lowerValueIfInto(node, result, join);
        try self.startBlock(join);
        return self.emitTyped(node, ty, .{ .load_local = result });
    }

    fn lowerValueIfInto(self: *Builder, node: Ast.NodeId, result: LocalId, join: BlockId) anyerror!void {
        const ast = &self.program.forest;
        const parts = ast.children(node);
        const capture = ast.tag(parts[1]) == .capture;
        const then_index: usize = if (capture) 2 else 1;
        const tested = try self.expression(parts[0]);
        const condition = if (capture)
            try self.emitTyped(node, .boolean, .{ .is_present = tested })
        else
            tested;
        const then_block = try self.reserveBlock();
        const capture_block = if (capture) try self.reserveBlock() else then_block;
        const else_block = try self.reserveBlock();
        try self.finishActive(.{ .span = ast.span(node), .operation = .{ .branch = .{
            .condition = condition,
            .then_block = capture_block,
            .else_block = else_block,
        } } });
        if (capture) {
            try self.startBlock(capture_block);
            const local = try self.addLocal(parts[1]);
            const value = try self.emitTyped(parts[1], self.local_slots.items[local].ty, .{ .unwrap_optional = tested });
            _ = try self.emitTyped(parts[1], self.local_slots.items[local].ty, .{
                .store_local = .{ .local = local, .value = value },
            });
            try self.finishActive(.{ .span = ast.span(parts[1]), .operation = .{ .jump = then_block } });
        }
        const then_node = parts[then_index];
        try self.lowerScoped(then_block, then_node, join, null, result);
        const else_node = parts[then_index + 1];
        if (ast.tag(else_node) == .if_expr) {
            try self.startBlock(else_block);
            try self.lowerValueIfInto(else_node, result, join);
        } else {
            try self.lowerScoped(else_block, else_node, join, null, result);
        }
    }

    fn appendOperands(self: *Builder, values: []const ValueId) !Range {
        const start = std.math.cast(u32, self.operands.items.len) orelse return error.IrTooLarge;
        const count = std.math.cast(u32, values.len) orelse return error.IrTooLarge;
        try self.operands.appendSlice(self.allocator, values);
        return .{ .start = start, .count = count };
    }

    fn lowerMatch(self: *Builder, node: Ast.NodeId, wants_value: bool) anyerror!?ValueId {
        const ast = &self.program.forest;
        const parts = ast.children(node);
        const input_value = try self.expression(parts[0]);
        const input_type = self.instructions.items[input_value].ty;
        if (input_type != .enumeration and input_type != .integer) return error.UnsupportedIrOperation;
        const input = try self.addTemporary(node, input_type);
        _ = try self.emitTyped(node, input_type, .{ .store_local = .{ .local = input, .value = input_value } });

        const result_type = if (wants_value) self.program.checked.typeOf(node).? else null;
        const result = if (result_type) |ty| try self.addTemporary(node, ty) else null;
        const join = try self.reserveBlock();
        var test_block = try self.reserveBlock();
        try self.finishActive(.{ .span = ast.span(node), .operation = .{ .jump = test_block } });

        for (parts[1..]) |arm| {
            const arm_parts = ast.children(arm);
            const pattern = arm_parts[0];
            const body_node = arm_parts[arm_parts.len - 1];
            const guard = if (arm_parts.len == 3) arm_parts[1] else null;
            const body_entry = try self.reserveBlock();
            const pattern_success = if (guard != null) try self.reserveBlock() else body_entry;
            const next_test = try self.reserveBlock();

            try self.startBlock(test_block);
            const candidate = try self.emitTyped(pattern, input_type, .{ .load_local = input });
            try self.lowerPattern(pattern, candidate, pattern_success, next_test);

            if (guard) |guard_node| {
                try self.startBlock(pattern_success);
                const condition = try self.expression(guard_node);
                try self.finishActive(.{ .span = ast.span(guard_node), .operation = .{ .branch = .{
                    .condition = condition,
                    .then_block = body_entry,
                    .else_block = next_test,
                } } });
            }

            try self.startBlock(body_entry);
            if (ast.tag(body_node) == .block) {
                const body_block = try self.reserveBlock();
                try self.finishActive(.{ .span = ast.span(arm), .operation = .{ .jump = body_block } });
                try self.lowerScoped(body_block, body_node, join, null, result);
            } else {
                const value = try self.expression(body_node);
                if (result) |local| {
                    _ = try self.emitTyped(arm, result_type.?, .{ .store_local = .{ .local = local, .value = value } });
                }
                try self.finishActive(.{ .span = ast.span(arm), .operation = .{ .jump = join } });
            }
            test_block = next_test;
        }

        try self.startBlock(test_block);
        try self.finishActive(.{ .span = ast.span(node), .operation = .{ .invalid_path = {} } });
        try self.startBlock(join);
        return if (result) |local| try self.emitTyped(node, result_type.?, .{ .load_local = local }) else null;
    }

    fn lowerPattern(self: *Builder, pattern: Ast.NodeId, value: ValueId, success: BlockId, failure: BlockId) !void {
        const ast = &self.program.forest;
        const tag = ast.tag(pattern);
        switch (tag) {
            .pattern_wildcard => try self.finishActive(.{
                .span = ast.span(pattern),
                .operation = .{ .jump = success },
            }),
            .pattern_binding => {
                const local = try self.addLocal(pattern);
                _ = try self.emitTyped(pattern, self.local_slots.items[local].ty, .{
                    .store_local = .{ .local = local, .value = value },
                });
                try self.finishActive(.{ .span = ast.span(pattern), .operation = .{ .jump = success } });
            },
            .pattern_literal, .pattern_negative_number => {
                const expected = try self.expression(pattern);
                const equal = try self.emitTyped(pattern, .boolean, .{ .equal = .{ value, expected } });
                try self.finishActive(.{ .span = ast.span(pattern), .operation = .{ .branch = .{
                    .condition = equal,
                    .then_block = success,
                    .else_block = failure,
                } } });
            },
            .pattern_range => {
                const lo_node, const hi_node = ast.pair(pattern);
                const lo = try self.expression(lo_node);
                const inclusive = ast.tokenTag(ast.mainToken(pattern)) == .period_period_equal;
                // An exclusive hi bound of exactly max+1 (const-folded
                // sentinel, e.g. 2^64 for u64) is always true for values
                // of the scrutinee type: skip the hi check entirely
                // (the constant itself would truncate to 0 in width).
                const value_ty = self.instructions.items[value].ty;
                const hi_sentinel = blk: {
                    if (inclusive) break :blk false;
                    const constant = self.program.checked.constantOf(hi_node) orelse break :blk false;
                    if (constant != .integer or value_ty != .integer) break :blk false;
                    const bits = interpreter.integerBits(value_ty);
                    const sentinel: i128 = switch (value_ty.integer) {
                        .i8, .i16, .i32, .i64 => @as(i128, 1) << (bits - 1),
                        else => @as(i128, 1) << bits,
                    };
                    break :blk constant.integer == sentinel;
                };
                const below_lo = try self.emitTyped(pattern, .boolean, .{ .less_than = .{ value, lo } });
                if (hi_sentinel) {
                    try self.finishActive(.{ .span = ast.span(pattern), .operation = .{ .branch = .{
                        .condition = below_lo,
                        .then_block = failure,
                        .else_block = success,
                    } } });
                } else {
                    const hi = try self.expression(hi_node);
                    const check_hi = try self.reserveBlock();
                    try self.finishActive(.{ .span = ast.span(pattern), .operation = .{ .branch = .{
                        .condition = below_lo,
                        .then_block = failure,
                        .else_block = check_hi,
                    } } });
                    try self.startBlock(check_hi);
                    const within_hi = if (inclusive)
                        try self.emitTyped(pattern, .boolean, .{ .less_or_equal = .{ value, hi } })
                    else
                        try self.emitTyped(pattern, .boolean, .{ .less_than = .{ value, hi } });
                    const below_hi = within_hi;
                    try self.finishActive(.{ .span = ast.span(pattern), .operation = .{ .branch = .{
                        .condition = below_hi,
                        .then_block = success,
                        .else_block = failure,
                    } } });
                }
            },
            .pattern_variant => {
                const variant = std.math.cast(u32, self.program.checked.fieldIndexOf(pattern).?) orelse return error.IrTooLarge;
                const payload_block = try self.reserveBlock();
                const matches = try self.emitTyped(pattern, .boolean, .{ .variant_is = .{
                    .value = value,
                    .variant = variant,
                } });
                try self.finishActive(.{ .span = ast.span(pattern), .operation = .{ .branch = .{
                    .condition = matches,
                    .then_block = payload_block,
                    .else_block = failure,
                } } });
                const fields = ast.children(pattern);
                if (fields.len == 0) {
                    try self.startBlock(payload_block);
                    try self.finishActive(.{ .span = ast.span(pattern), .operation = .{ .jump = success } });
                    return;
                }
                var field_block = payload_block;
                for (fields, 0..) |field_pattern, index| {
                    try self.startBlock(field_block);
                    const child_type = self.program.checked.typeOf(field_pattern).?;
                    const child = try self.emitTyped(field_pattern, child_type, .{ .enum_payload = .{
                        .value = value,
                        .index = std.math.cast(u32, index) orelse return error.IrTooLarge,
                    } });
                    const next = if (index + 1 == fields.len) success else try self.reserveBlock();
                    try self.lowerPattern(field_pattern, child, next, failure);
                    field_block = next;
                }
            },
            else => return error.UnsupportedIrOperation,
        }
    }

    fn lowerRecovery(self: *Builder, node: Ast.NodeId) !ValueId {
        const ast = &self.program.forest;
        const left_node, const fallback_node = ast.pair(node);
        const left = try self.expression(left_node);
        const operand_type = self.instructions.items[left].ty;
        const input = try self.addTemporary(node, operand_type);
        _ = try self.emitTyped(node, operand_type, .{ .store_local = .{ .local = input, .value = left } });
        const failed = try self.emitTyped(node, .boolean, .{ .is_failure = left });
        const success_block = try self.reserveBlock();
        const fallback_block = try self.reserveBlock();
        const join_block = try self.reserveBlock();
        try self.finishActive(.{ .span = ast.span(node), .operation = .{ .branch = .{
            .condition = failed,
            .then_block = fallback_block,
            .else_block = success_block,
        } } });

        const result_type = self.program.checked.typeOf(node).?;
        const result = try self.addTemporary(node, result_type);
        try self.startBlock(success_block);
        const saved = try self.emitTyped(node, operand_type, .{ .load_local = input });
        const value = try self.emitTyped(node, result_type, .{ .unwrap_success = saved });
        _ = try self.emitTyped(node, result_type, .{ .store_local = .{ .local = result, .value = value } });
        try self.finishActive(.{ .span = ast.span(node), .operation = .{ .jump = join_block } });

        const fallback_tag = ast.tag(fallback_node);
        if (fallback_tag == .block) {
            try self.lowerScoped(fallback_block, fallback_node, join_block, null, result);
        } else if (fallback_tag == .return_stmt) {
            try self.startBlock(fallback_block);
            try self.lowerReturn(fallback_node);
        } else {
            try self.startBlock(fallback_block);
            const fallback = try self.expression(fallback_node);
            _ = try self.emitTyped(node, result_type, .{ .store_local = .{ .local = result, .value = fallback } });
            try self.finishActive(.{ .span = ast.span(node), .operation = .{ .jump = join_block } });
        }

        try self.startBlock(join_block);
        return self.emitTyped(node, result_type, .{ .load_local = result });
    }
};

fn primitive(ty: sema.ScalarType) ?sema.ScalarType.Primitive {
    return switch (ty) {
        .boolean => .boolean,
        .string => .string,
        .integer => |kind| .{ .integer = kind },
        .float => |kind| .{ .float = kind },
        .slice => |id| .{ .slice = id },
        .array => |id| .{ .array = id },
        .pointer => |id| .{ .pointer = id },
        .many_pointer => |id| .{ .many_pointer = id },
        .record => |id| .{ .record = id },
        .enumeration => |id| .{ .enumeration = id },
        else => null,
    };
}

fn children(ast: *const Ast, node: Ast.NodeId) []const Ast.NodeId {
    const range = ast.nodes.items(.data)[node].node_range;
    return ast.extra_data.items[range.start..range.end];
}

fn spelling(ast: *const Ast, node: Ast.NodeId) []const u8 {
    const token = ast.nodes.items(.main_token)[node];
    return ast.source[ast.tokens.items(.start)[token]..ast.tokens.items(.end)[token]];
}

test "module lowering visits recursive callees once and preserves external references" {
    const allocator = std.testing.allocator;
    var program = try interpreter.Program.initWithExternals(allocator,
        \\read :: () -> u64 {}
        \\main :: () -> u64 { return again(); }
        \\again :: () -> u64 { if read() == 0 { return main(); } return 42; }
        \\unrelated :: () -> u64 { return 99; }
    , .native, null, &.{"read"});
    defer program.deinit();

    const module = try lowerModule(allocator, &program, "main");
    defer module.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 3), module.procedures.len);
    for (module.procedures, [_][]const u8{ "main", "again", "read" }) |entry, name| {
        try std.testing.expectEqualStrings(name, program.forest.spelling(entry.declaration));
    }
    try std.testing.expect(module.procedures[0].body != null);
    try std.testing.expect(module.procedures[1].body != null);
    try std.testing.expect(module.procedures[2].body == null);
}

test "lower a checked arithmetic procedure into typed values" {
    var program = try interpreter.Program.init(
        std.testing.allocator,
        "double :: (n: u64) -> u64 { result := n + n; return result; }",
    );
    defer program.deinit();
    const declaration = program.forest.children(program.forest.root(0))[0];
    const procedure = try lower(std.testing.allocator, &program, declaration);
    defer procedure.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 2), procedure.locals.len);
    const result = procedure.blocks[0].terminator.operation.return_value;
    try std.testing.expect(procedure.instructions[result].operation == .load_local);
    const sum = procedure.instructions[result - 1].operation.store_local.value;
    try std.testing.expect(procedure.instructions[sum].operation == .add);
    try std.testing.expectEqual(sema.ScalarType{ .integer = .u64 }, procedure.instructions[sum].ty);
}

test "nested call arguments keep a contiguous operand range" {
    var program = try interpreter.Program.init(std.testing.allocator,
        \\add :: (left: u64, right: u64) -> u64 { return left + right; }
        \\double :: (value: u64) -> u64 { return value + value; }
        \\main :: () -> u64 { return add(double(20), double(1)); }
    );
    defer program.deinit();

    const declarations = program.forest.children(program.forest.root(0));
    const procedure = try lower(std.testing.allocator, &program, declarations[2]);
    defer procedure.deinit(std.testing.allocator);

    const outer = procedure.instructions[procedure.blocks[0].terminator.operation.return_value].operation.call;
    try std.testing.expectEqual(@as(u32, 2), outer.arguments.count);
    const arguments = procedure.operands[outer.arguments.start..][0..outer.arguments.count];
    try std.testing.expect(procedure.instructions[arguments[0]].operation == .call);
    try std.testing.expect(procedure.instructions[arguments[1]].operation == .call);
    try std.testing.expectEqual(declarations[1], procedure.instructions[arguments[0]].operation.call.declaration);
    try std.testing.expectEqual(declarations[1], procedure.instructions[arguments[1]].operation.call.declaration);
}

test "pipelines pass their input before explicit arguments" {
    var program = try interpreter.Program.init(std.testing.allocator,
        \\add :: (left: u64, right: u64) -> u64 { return left + right; }
        \\double :: (value: u64) -> u64 { return value + value; }
        \\main :: () -> u64 { return 20 |> add(1) |> double; }
    );
    defer program.deinit();
    try std.testing.expectEqual(@as(i128, 42), (try program.run("main", &.{}, null)).integer);
    const module = try lowerModule(std.testing.allocator, &program, "main");
    defer module.deinit(std.testing.allocator);
    const body = module.procedures[0].body.?;
    var add_arguments: ?[]const ValueId = null;
    for (body.instructions) |instruction| {
        if (instruction.operation != .call) continue;
        const call = instruction.operation.call;
        if (call.arguments.count == 2)
            add_arguments = body.operands[call.arguments.start..][0..call.arguments.count];
    }
    const arguments = add_arguments orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(i128, 20), body.instructions[arguments[0]].operation.constant);
    try std.testing.expectEqual(@as(i128, 1), body.instructions[arguments[1]].operation.constant);
}

test "a checked conditional lowers into three terminated blocks" {
    var program = try interpreter.Program.init(std.testing.allocator,
        \\choose :: (flag: bool, n: u64) -> u64 {
        \\    if flag { return n + 1; } else { return n + 2; }
        \\}
    );
    defer program.deinit();

    const declaration = program.forest.children(program.forest.root(0))[0];
    const procedure = try lower(std.testing.allocator, &program, declaration);
    defer procedure.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 3), procedure.blocks.len);
    const entry = procedure.blocks[0];
    try std.testing.expectEqual(@as(u32, 0), entry.instructions.start);
    try std.testing.expectEqual(@as(u32, 5), entry.instructions.count);
    const branch = entry.terminator.operation.branch;
    try std.testing.expectEqual(@as(BlockId, 1), branch.then_block);
    try std.testing.expectEqual(@as(BlockId, 2), branch.else_block);
    try std.testing.expectEqual(sema.ScalarType.boolean, procedure.instructions[branch.condition].ty);
    try std.testing.expect(procedure.instructions[procedure.blocks[1].terminator.operation.return_value].operation == .add);
    try std.testing.expect(procedure.instructions[procedure.blocks[2].terminator.operation.return_value].operation == .add);
}

test "else if chains lower every branch and rejoin after the chain" {
    var program = try interpreter.Program.init(std.testing.allocator,
        \\choose :: (value: u64) -> u64 {
        \\    result: u64 = 0;
        \\    if value == 1 { result = 10; }
        \\    else if value == 2 { result = 20; }
        \\    else { result = 30; }
        \\    return result + 12;
        \\}
    );
    defer program.deinit();
    const declaration = program.forest.children(program.forest.root(0))[0];
    const procedure = try lower(std.testing.allocator, &program, declaration);
    defer procedure.deinit(std.testing.allocator);
    for ([_]i128{ 1, 2, 3 }, [_]i128{ 22, 32, 42 }) |argument, expected| {
        const value = try program.run("choose", &.{.{ .integer = argument }}, null);
        try std.testing.expectEqual(expected, value.integer);
    }
}

test "optional capture lowers the present value inside its branch" {
    var program = try interpreter.Program.init(std.testing.allocator,
        \\choose :: (value: ?u64) -> u64 {
        \\    if value |number| { return number; }
        \\    else if true { return 42; }
        \\    return 0;
        \\}
    );
    defer program.deinit();
    const declaration = program.forest.children(program.forest.root(0))[0];
    const procedure = try lower(std.testing.allocator, &program, declaration);
    defer procedure.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(i128, 21), (try program.run("choose", &.{.{ .integer = 21 }}, null)).integer);
    try std.testing.expectEqual(@as(i128, 42), (try program.run("choose", &.{.absent}, null)).integer);
    var checks: usize = 0;
    var unwraps: usize = 0;
    for (procedure.instructions) |instruction| switch (instruction.operation) {
        .is_present => checks += 1,
        .unwrap_optional => unwraps += 1,
        else => {},
    };
    try std.testing.expectEqual(@as(usize, 1), checks);
    try std.testing.expectEqual(@as(usize, 1), unwraps);
}

test "value producing if chains join their branch values" {
    var program = try interpreter.Program.init(std.testing.allocator,
        \\choose :: (value: ?u64) -> u64 {
        \\    chosen: u64 = if value |number| { number }
        \\        else if true { 42 }
        \\        else { 0 };
        \\    return chosen;
        \\}
    );
    defer program.deinit();
    const declaration = program.forest.children(program.forest.root(0))[0];
    const procedure = try lower(std.testing.allocator, &program, declaration);
    defer procedure.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(i128, 21), (try program.run("choose", &.{.{ .integer = 21 }}, null)).integer);
    try std.testing.expectEqual(@as(i128, 42), (try program.run("choose", &.{.absent}, null)).integer);
    const result_local = for (procedure.locals, 0..) |local, index| {
        if (program.forest.tag(local.declaration) == .if_expr) break @as(LocalId, @intCast(index));
    } else unreachable;
    var branch_results: usize = 0;
    for (procedure.instructions) |instruction| {
        if (instruction.operation == .store_local and instruction.operation.store_local.local == result_local)
            branch_results += 1;
    }
    try std.testing.expectEqual(@as(usize, 3), branch_results);
}

test "discarded match arms lower calls and assignments" {
    var program = try interpreter.Program.init(std.testing.allocator,
        \\Choice :: enum { First, Second }
        \\set :: (target: *u64) -> void { target.* = 42; }
        \\choose :: (choice: Choice) -> u64 {
        \\    result: u64 = 0;
        \\    address: *u64 = &result;
        \\    match choice {
        \\        .First => set(address),
        \\        .Second => { result = 22; },
        \\    };
        \\    return result;
        \\}
        \\main :: () -> u64 { return choose(.First) + choose(.Second); }
    );
    defer program.deinit();
    const declaration = program.forest.children(program.forest.root(0))[2];
    const procedure = try lower(std.testing.allocator, &program, declaration);
    defer procedure.deinit(std.testing.allocator);
    try std.testing.expect(procedure.blocks.len > 1);
    try std.testing.expectEqual(@as(i128, 64), (try program.run("main", &.{}, null)).integer);
}

test "mutable local assignments use one slot across writes and reads" {
    var program = try interpreter.Program.init(std.testing.allocator,
        \\update :: (n: u64) -> u64 {
        \\    total: u64 = n;
        \\    total += 3;
        \\    total = total * 2;
        \\    return total;
        \\}
    );
    defer program.deinit();

    const declaration = program.forest.children(program.forest.root(0))[0];
    const procedure = try lower(std.testing.allocator, &program, declaration);
    defer procedure.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 2), procedure.locals.len);
    const result = procedure.blocks[0].terminator.operation.return_value;
    const slot = procedure.instructions[result].operation.load_local;
    try std.testing.expectEqual(@as(LocalId, 1), slot);
    var writes: usize = 0;
    for (procedure.instructions) |instruction| {
        if (instruction.operation == .store_local and instruction.operation.store_local.local == slot) writes += 1;
    }
    try std.testing.expectEqual(@as(usize, 3), writes);
}

test "while lowering joins after conditional continue and break" {
    var program = try interpreter.Program.init(std.testing.allocator,
        \\sum_until :: () -> u64 {
        \\    index: u64 = 0;
        \\    sum: u64 = 0;
        \\    while index < 6 {
        \\        index += 1;
        \\        if index == 2 { continue; }
        \\        if index == 5 { break; }
        \\        sum += index;
        \\    }
        \\    return sum;
        \\}
    );
    defer program.deinit();

    const declaration = program.forest.children(program.forest.root(0))[0];
    const procedure = try lower(std.testing.allocator, &program, declaration);
    defer procedure.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 2), procedure.locals.len);
    const header = procedure.blocks[0].terminator.operation.jump;
    const loop_branch = procedure.blocks[header].terminator.operation.branch;
    try std.testing.expect(procedure.instructions[loop_branch.condition].operation == .less_than);
    const exit_result = procedure.blocks[loop_branch.else_block].terminator.operation.return_value;
    try std.testing.expectEqual(@as(LocalId, 1), procedure.instructions[exit_result].operation.load_local);

    var back_edges: usize = 0;
    var break_edges: usize = 0;
    for (procedure.blocks) |block| {
        if (block.terminator.operation != .jump) continue;
        const target = block.terminator.operation.jump;
        if (target == header) back_edges += 1;
        if (target == loop_branch.else_block) break_edges += 1;
    }
    try std.testing.expectEqual(@as(usize, 3), back_edges);
    try std.testing.expectEqual(@as(usize, 1), break_edges);
}

test "range for evaluates bounds once and advances independently of its binding" {
    var program = try interpreter.Program.init(std.testing.allocator,
        \\sum :: (limit: u64) -> u64 {
        \\    total: u64 = 0;
        \\    for index in 0..limit {
        \\        if index == 2 { continue; }
        \\        if index == 5 { break; }
        \\        total += index;
        \\    }
        \\    return total;
        \\}
    );
    defer program.deinit();
    const declaration = program.forest.children(program.forest.root(0))[0];
    const procedure = try lower(std.testing.allocator, &program, declaration);
    defer procedure.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 5), procedure.locals.len);
    const header = procedure.blocks[0].terminator.operation.jump;
    const branch = procedure.blocks[header].terminator.operation.branch;
    const binding_block = procedure.blocks[branch.then_block];
    try std.testing.expectEqual(@as(u32, 2), binding_block.instructions.count);
    try std.testing.expect(binding_block.terminator.operation == .jump);
    var increment: ?BlockId = null;
    for (procedure.blocks, 0..) |block, block_id| {
        if (block.terminator.operation == .jump and block.terminator.operation.jump == header and block_id != 0) {
            increment = @intCast(block_id);
            break;
        }
    }
    try std.testing.expect(increment != null);
    try std.testing.expectEqual(@as(u32, 4), procedure.blocks[increment.?].instructions.count);
}

test "the executable example lowers its main procedure" {
    const source = try std.testing.allocator.dupeSentinel(u8, @embedFile("try.ko"), 0);
    defer std.testing.allocator.free(source);
    var program = try interpreter.Program.init(std.testing.allocator, source);
    defer program.deinit();
    const declarations = program.forest.children(program.forest.root(0));
    const procedure = try lower(std.testing.allocator, &program, declarations[4]);
    defer procedure.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 6), procedure.blocks.len);
    var casts: usize = 0;
    for (procedure.instructions) |instruction| {
        if (instruction.operation == .numeric_cast) casts += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), casts);
    try std.testing.expect(procedure.blocks[5].terminator.operation == .return_value);
}

test "the executable example lowers enum construction in score" {
    const source = try std.testing.allocator.dupeSentinel(u8, @embedFile("try.ko"), 0);
    defer std.testing.allocator.free(source);
    var program = try interpreter.Program.init(std.testing.allocator, source);
    defer program.deinit();
    const declarations = program.forest.children(program.forest.root(0));
    const procedure = try lower(std.testing.allocator, &program, declarations[2]);
    defer procedure.deinit(std.testing.allocator);

    var seen = [_]bool{ false, false, false };
    for (procedure.blocks) |block| {
        if (block.terminator.operation != .return_value) continue;
        const value = procedure.instructions[block.terminator.operation.return_value];
        if (value.operation != .enumeration) continue;
        const variant = value.operation.enumeration;
        seen[variant.variant] = true;
        try std.testing.expectEqual(@as(u32, if (variant.variant == 0) 0 else 1), variant.payload.count);
    }
    for (seen) |present| try std.testing.expect(present);
}

test "every executable example procedure lowers to verified IR" {
    const source = try std.testing.allocator.dupeSentinel(u8, @embedFile("try.ko"), 0);
    defer std.testing.allocator.free(source);
    var program = try interpreter.Program.init(std.testing.allocator, source);
    defer program.deinit();
    const declarations = program.forest.children(program.forest.root(0));
    for (declarations[2..]) |declaration| {
        const procedure = try lower(std.testing.allocator, &program, declaration);
        procedure.deinit(std.testing.allocator);
    }
}

test "nested enum patterns, literal payloads, guards and value blocks lower" {
    var program = try interpreter.Program.init(std.testing.allocator,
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
    );
    defer program.deinit();
    const declaration = program.forest.children(program.forest.root(0))[2];
    const procedure = try lower(std.testing.allocator, &program, declaration);
    defer procedure.deinit(std.testing.allocator);

    var variant_tests: usize = 0;
    var literal_tests: usize = 0;
    var payload_reads: usize = 0;
    for (procedure.instructions) |instruction| switch (instruction.operation) {
        .variant_is => variant_tests += 1,
        .equal => literal_tests += 1,
        .enum_payload => payload_reads += 1,
        else => {},
    };
    try std.testing.expect(variant_tests >= 4);
    try std.testing.expectEqual(@as(usize, 1), literal_tests);
    try std.testing.expect(payload_reads >= 3);
}

test "partial enum and boolean product patterns lower across arms" {
    var program = try interpreter.Program.init(std.testing.allocator,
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
    );
    defer program.deinit();
    const declaration = program.forest.children(program.forest.root(0))[2];
    const procedure = try lower(std.testing.allocator, &program, declaration);
    defer procedure.deinit(std.testing.allocator);
    try std.testing.expect(procedure.blocks.len > 12);
}

test "numeric conversions keep checked integer and float destinations" {
    var program = try interpreter.Program.init(std.testing.allocator,
        \\to_int :: (n: f64) -> u8 { return u8(n); }
        \\to_float :: (n: i64) -> f32 { return f32(n); }
    );
    defer program.deinit();
    const declarations = program.forest.children(program.forest.root(0));
    const integer = try lower(std.testing.allocator, &program, declarations[0]);
    defer integer.deinit(std.testing.allocator);
    const floating = try lower(std.testing.allocator, &program, declarations[1]);
    defer floating.deinit(std.testing.allocator);
    const integer_result = integer.blocks[0].terminator.operation.return_value;
    const float_result = floating.blocks[0].terminator.operation.return_value;
    try std.testing.expect(integer.instructions[integer_result].operation == .numeric_cast);
    try std.testing.expectEqual(sema.ScalarType{ .integer = .u8 }, integer.instructions[integer_result].ty);
    try std.testing.expect(floating.instructions[float_result].operation == .numeric_cast);
    try std.testing.expectEqual(sema.ScalarType{ .float = .f32 }, floating.instructions[float_result].ty);
}

test "record construction stores fields in layout order and field reads use indices" {
    var program = try interpreter.Program.init(std.testing.allocator,
        \\Stats :: struct { score: u8, rank: u8 }
        \\Player :: struct { active: bool, stats: Stats }
        \\make :: () -> Player {
        \\    return Player { stats: Stats { rank: 1, score: 41 }, active: true };
        \\}
        \\score :: (player: Player) -> u8 { return player.stats.score; }
    );
    defer program.deinit();

    const declarations = program.forest.children(program.forest.root(0));
    const make = try lower(std.testing.allocator, &program, declarations[2]);
    defer make.deinit(std.testing.allocator);
    const player = make.instructions[make.blocks[0].terminator.operation.return_value].operation.record;
    try std.testing.expectEqual(@as(u32, 2), player.fields.count);
    const fields = make.operands[player.fields.start..][0..player.fields.count];
    try std.testing.expect(make.instructions[fields[0]].operation == .boolean);
    const stats = make.instructions[fields[1]].operation.record;
    const stats_fields = make.operands[stats.fields.start..][0..stats.fields.count];
    try std.testing.expectEqual(@as(i128, 41), make.instructions[stats_fields[0]].operation.constant);
    try std.testing.expectEqual(@as(i128, 1), make.instructions[stats_fields[1]].operation.constant);

    const score = try lower(std.testing.allocator, &program, declarations[3]);
    defer score.deinit(std.testing.allocator);
    const result = score.instructions[score.blocks[0].terminator.operation.return_value].operation.field;
    try std.testing.expectEqual(@as(u32, 0), result.index);
    try std.testing.expectEqual(@as(u32, 1), score.instructions[result.base].operation.field.index);
}

test "nested field writes rebuild the record stored in the assigned local" {
    var program = try interpreter.Program.init(std.testing.allocator,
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
    );
    defer program.deinit();
    const declaration = program.forest.children(program.forest.root(0))[3];
    const procedure = try lower(std.testing.allocator, &program, declaration);
    defer procedure.deinit(std.testing.allocator);

    var updates: usize = 0;
    for (procedure.instructions) |instruction| {
        if (instruction.operation == .field_update) updates += 1;
    }
    try std.testing.expectEqual(@as(usize, 4), updates);
    try std.testing.expectEqual(@as(usize, 2), procedure.locals.len);
    try std.testing.expect(procedure.blocks[0].terminator.operation == .return_value);
}

test "array copies and explicit pointer views lower to distinct operations" {
    var program = try interpreter.Program.init(std.testing.allocator,
        \\Capacity :: 1 + 1;
        \\main :: () -> u64 {
        \\    original: [Capacity]u64 = [20, 21];
        \\    copy: [2]u64 = original;
        \\    copy[1] = 22;
        \\    storage: []u64 = fill_slice(copy.len, 0);
        \\    data: [*many]u64 = raw_data(storage);
        \\    data[1] = copy[1];
        \\    view: []u64 = slice_from_parts(data, 2);
        \\    total: u64 = 0;
        \\    for value in original {
        \\        total += value;
        \\    }
        \\    return total + view[1];
        \\}
    );
    defer program.deinit();

    const result = try program.run("main", &.{}, null);
    try std.testing.expectEqual(@as(i128, 63), result.integer);

    const procedure = try lower(std.testing.allocator, &program, program.forest.children(program.forest.root(0))[1]);
    defer procedure.deinit(std.testing.allocator);
    var array_views: usize = 0;
    var pointer_views: usize = 0;
    var slice_views: usize = 0;
    for (procedure.instructions) |instruction| {
        switch (instruction.operation) {
            .array_view => array_views += 1,
            .raw_data => pointer_views += 1,
            .slice_from_parts => slice_views += 1,
            else => {},
        }
    }
    try std.testing.expectEqual(@as(usize, 1), array_views);
    try std.testing.expectEqual(@as(usize, 1), pointer_views);
    try std.testing.expectEqual(@as(usize, 1), slice_views);
}

test "array views share local storage across calls and array assignment" {
    var program = try interpreter.Program.init(std.testing.allocator,
        \\update :: (items: []u64) -> u64 {
        \\    items[1] = 22;
        \\    return 20;
        \\}
        \\main :: () -> u64 {
        \\    rows: [2]u64 = [1, 2];
        \\    before := rows;
        \\    rows[0] = update(rows[0..2]);
        \\    view := rows[0..2];
        \\    if rows[0] != 20 { return 0; }
        \\    if rows[1] != 22 { return 0; }
        \\    rows = [40, 0];
        \\    return view[0] + before[1];
        \\}
    );
    defer program.deinit();
    const result = try program.run("main", &.{}, null);
    try std.testing.expectEqual(@as(i128, 42), result.integer);
    const procedure = try lower(std.testing.allocator, &program, program.forest.children(program.forest.root(0))[1]);
    defer procedure.deinit(std.testing.allocator);
}

test "single-object pointers read and update the addressed local" {
    var program = try interpreter.Program.init(std.testing.allocator,
        \\add :: (value: *u64) -> u64 { value.* += 2; return value.*; }
        \\main :: () -> u64 {
        \\    number: u64 = 1;
        \\    address: *u64 = &number;
        \\    number = 40;
        \\    result := add(address);
        \\    return address.* + number - result;
        \\}
    );
    defer program.deinit();
    const result = try program.run("main", &.{}, null);
    try std.testing.expectEqual(@as(i128, 42), result.integer);
    for (program.forest.children(program.forest.root(0))) |declaration| {
        const procedure = try lower(std.testing.allocator, &program, declaration);
        procedure.deinit(std.testing.allocator);
    }
}

test "element addresses preserve the storage shared by arrays, slices, and pointers" {
    var program = try interpreter.Program.init(std.testing.allocator,
        \\main :: () -> u64 {
        \\    rows: [2]u64 = [10, 20];
        \\    view := rows[1..2];
        \\    raw: [*many]u64 = raw_data(view);
        \\    from_array: *u64 = &rows[1];
        \\    from_slice: *u64 = &view[0];
        \\    from_pointer: *u64 = &raw[0];
        \\    from_array.* += 1;
        \\    from_slice.* += from_pointer.*;
        \\    return rows[1];
        \\}
        \\outside :: () -> u64 {
        \\    rows: [2]u64 = [10, 20];
        \\    address: *u64 = &rows[2];
        \\    return address.*;
        \\}
    );
    defer program.deinit();
    const result = try program.run("main", &.{}, null);
    try std.testing.expectEqual(@as(i128, 42), result.integer);
    try std.testing.expectError(error.IndexOutOfBounds, program.run("outside", &.{}, null));
    const procedure = try lower(std.testing.allocator, &program, program.forest.children(program.forest.root(0))[0]);
    defer procedure.deinit(std.testing.allocator);
    var addresses: usize = 0;
    for (procedure.instructions) |instruction| {
        if (instruction.operation == .address_index) addresses += 1;
    }
    try std.testing.expectEqual(@as(usize, 3), addresses);
}

test "address of a nested record field reads and writes the local's field storage" {
    var program = try interpreter.Program.init(std.testing.allocator,
        \\Inner :: struct { amount: u64 }
        \\Outer :: struct { inner: Inner, tag: u64 }
        \\main :: () -> u64 {
        \\    outer: Outer = Outer { inner: Inner { amount: 20 }, tag: 1 };
        \\    amount: *u64 = &outer.inner.amount;
        \\    amount.* += 21;
        \\    outer.tag = 1;
        \\    return amount.* + outer.tag;
        \\}
    );
    defer program.deinit();
    try std.testing.expectEqual(@as(i128, 42), (try program.run("main", &.{}, null)).integer);
    const procedure = try lower(std.testing.allocator, &program, program.forest.children(program.forest.root(0))[2]);
    defer procedure.deinit(std.testing.allocator);
    var found = false;
    for (procedure.instructions) |instruction| {
        if (instruction.operation != .address_field) continue;
        try std.testing.expect(!found);
        found = true;
        const fields = procedure.field_paths[instruction.operation.address_field.fields.start..][0..instruction.operation.address_field.fields.count];
        // inner is field 0 of Outer; amount is field 0 of Inner.
        try std.testing.expectEqualSlices(u32, &.{ 0, 0 }, fields);
    }
    try std.testing.expect(found);
}

test "void calls and short circuit guards lower through the module entry" {
    var program = try interpreter.Program.init(std.testing.allocator,
        \\set :: (value: *u64, skip: bool) -> void {
        \\    if skip { return; }
        \\    value.* = 42;
        \\}
        \\mark :: (value: *u64) -> bool { value.* += 1; return true; }
        \\main :: () -> u64 {
        \\    value: u64 = 0;
        \\    address: *u64 = &value;
        \\    (set(address, false));
        \\    if false && mark(address) { return 0; }
        \\    if true || mark(address) { return value; }
        \\    return 0;
        \\}
    );
    defer program.deinit();
    try std.testing.expectEqual(@as(i128, 42), (try program.run("main", &.{}, null)).integer);
    const module = try lowerModule(std.testing.allocator, &program, "main");
    defer module.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 3), module.procedures.len);
    const entry = module.procedures[0].body.?;
    var unit_calls: usize = 0;
    for (entry.instructions) |instruction| {
        if (instruction.operation == .call and instruction.ty == .unit) unit_calls += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), unit_calls);
    const mark = program.forest.children(program.forest.root(0))[1];
    var short_circuits: usize = 0;
    for (entry.blocks) |block| {
        if (block.terminator.operation != .branch) continue;
        const branch = block.terminator.operation.branch;
        const condition = entry.instructions[branch.condition].operation;
        if (condition != .boolean) continue;
        const skipped = if (condition.boolean) branch.then_block else branch.else_block;
        const evaluated = if (condition.boolean) branch.else_block else branch.then_block;
        for ([_]BlockId{ skipped, evaluated }, [_]bool{ false, true }) |target, expected_call| {
            const range = entry.blocks[target].instructions;
            var calls_mark = false;
            for (entry.instructions[range.start..][0..range.count]) |instruction| {
                if (instruction.operation == .call and std.meta.eql(instruction.operation.call.declaration, mark)) calls_mark = true;
            }
            try std.testing.expectEqual(expected_call, calls_mark);
        }
        short_circuits += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), short_circuits);
}

test "optional and fallible lifts are explicit typed values" {
    var program = try interpreter.Program.init(std.testing.allocator,
        \\present :: () -> !?u8 { return 42; }
        \\absent :: () -> !?u8 { return none; }
        \\lift :: (n: ?u8) -> !?u8 { return n; }
    );
    defer program.deinit();
    const declarations = program.forest.children(program.forest.root(0));

    const present = try lower(std.testing.allocator, &program, declarations[0]);
    defer present.deinit(std.testing.allocator);
    const present_result = present.blocks[0].terminator.operation.return_value;
    try std.testing.expect(present.instructions[present_result].operation == .success);
    const optional = present.instructions[present.instructions[present_result].operation.success];
    try std.testing.expect(optional.operation == .present);
    try std.testing.expectEqual(sema.ScalarType{ .optional = .{ .integer = .u8 } }, optional.ty);

    const absent = try lower(std.testing.allocator, &program, declarations[1]);
    defer absent.deinit(std.testing.allocator);
    const absent_result = absent.blocks[0].terminator.operation.return_value;
    try std.testing.expect(absent.instructions[absent_result].operation == .success);
    try std.testing.expect(absent.instructions[absent.instructions[absent_result].operation.success].operation == .absent);

    const lift = try lower(std.testing.allocator, &program, declarations[2]);
    defer lift.deinit(std.testing.allocator);
    const lift_result = lift.blocks[0].terminator.operation.return_value;
    try std.testing.expect(lift.instructions[lift_result].operation == .success);
    try std.testing.expectEqual(sema.ScalarType{ .fallible_optional = .{ .integer = .u8 } }, lift.instructions[lift_result].ty);
}

test "failure keeps an owned decoded message in the lowered procedure" {
    var program = try interpreter.Program.init(std.testing.allocator,
        \\failure :: () -> !?u8 { return fail("read\nfailed"); }
    );
    const declaration = program.forest.children(program.forest.root(0))[0];
    const procedure = try lower(std.testing.allocator, &program, declaration);
    program.deinit();
    defer procedure.deinit(std.testing.allocator);

    const failure = procedure.instructions[procedure.blocks[0].terminator.operation.return_value].operation.failure;
    const message = procedure.instructions[failure].operation.string;
    try std.testing.expectEqualStrings("read\nfailed", procedure.string_bytes[message.start..][0..message.count]);
}

test "try yields the checked success type and propagates failures" {
    var program = try interpreter.Program.init(std.testing.allocator,
        \\read :: (n: !?u64) -> !?u64 { return n; }
        \\propagate :: (n: !?u64) -> !?u64 {
        \\    value := try read(n);
        \\    return value;
        \\}
    );
    defer program.deinit();
    const declaration = program.forest.children(program.forest.root(0))[1];
    const procedure = try lower(std.testing.allocator, &program, declaration);
    defer procedure.deinit(std.testing.allocator);

    var found = false;
    for (procedure.instructions) |instruction| {
        if (instruction.operation != .try_value) continue;
        found = true;
        try std.testing.expectEqual(sema.ScalarType{ .optional = .{ .integer = .u64 } }, instruction.ty);
        try std.testing.expect(procedure.instructions[instruction.operation.try_value].operation == .call);
    }
    try std.testing.expect(found);
}

test "recovery evaluates the fallback only on the failure edge" {
    var program = try interpreter.Program.init(std.testing.allocator,
        \\recover :: (n: !u64) -> u64 { return n or 17; }
        \\escape :: (n: !u64) -> u64 { return n or return 19; }
        \\nested :: (n: !u64) -> u64 { return 1 + (n or 17); }
        \\nested_escape :: (n: !u64) -> u64 { return (n or return 19) + 1; }
        \\block_value :: (n: !u64) -> u64 { return n or { fallback: u64 = 17; fallback }; }
        \\block_return :: (n: !u64) -> u64 { return (n or { return 18; }) + 1; }
    );
    defer program.deinit();
    const declarations = program.forest.children(program.forest.root(0));
    for (declarations[0..2]) |declaration| {
        const procedure = try lower(std.testing.allocator, &program, declaration);
        defer procedure.deinit(std.testing.allocator);
        try std.testing.expectEqual(@as(usize, 4), procedure.blocks.len);
        const branch = procedure.blocks[0].terminator.operation.branch;
        try std.testing.expect(procedure.instructions[branch.condition].operation == .is_failure);
        const failure_block = procedure.blocks[branch.then_block];
        const success_block = procedure.blocks[branch.else_block];
        try std.testing.expect(success_block.terminator.operation == .jump);
        try std.testing.expect(failure_block.terminator.operation == .jump or
            failure_block.terminator.operation == .return_value);
        const result = procedure.blocks[success_block.terminator.operation.jump].terminator.operation.return_value;
        try std.testing.expect(procedure.instructions[result].operation == .load_local);
    }
    const nested = try lower(std.testing.allocator, &program, declarations[2]);
    defer nested.deinit(std.testing.allocator);
    try std.testing.expect(nested.instructions[nested.blocks[3].terminator.operation.return_value].operation == .add);
    const nested_escape = try lower(std.testing.allocator, &program, declarations[3]);
    defer nested_escape.deinit(std.testing.allocator);
    try std.testing.expect(nested_escape.blocks[2].terminator.operation == .return_value);
    const block_value = try lower(std.testing.allocator, &program, declarations[4]);
    defer block_value.deinit(std.testing.allocator);
    const fallback_branch = block_value.blocks[0].terminator.operation.branch;
    try std.testing.expect(block_value.blocks[fallback_branch.then_block].terminator.operation == .jump);
    const block_return = try lower(std.testing.allocator, &program, declarations[5]);
    defer block_return.deinit(std.testing.allocator);
    try std.testing.expect(block_return.blocks[block_return.blocks[0].terminator.operation.branch.then_block].terminator.operation == .return_value);
}

test "comparison and unary values retain their checked types" {
    var program = try interpreter.Program.init(std.testing.allocator,
        \\select :: (n: i64) -> i64 {
        \\    if !(n % 2 == 0) { return -n; } else { return n; }
        \\}
    );
    defer program.deinit();

    const declaration = program.forest.children(program.forest.root(0))[0];
    const procedure = try lower(std.testing.allocator, &program, declaration);
    defer procedure.deinit(std.testing.allocator);

    const condition = procedure.blocks[0].terminator.operation.branch.condition;
    try std.testing.expect(procedure.instructions[condition].operation == .logical_not);
    try std.testing.expectEqual(sema.ScalarType.boolean, procedure.instructions[condition].ty);
    const equality = procedure.instructions[procedure.instructions[condition].operation.logical_not];
    try std.testing.expect(equality.operation == .equal);
    const remainder = procedure.instructions[equality.operation.equal[0]];
    try std.testing.expect(remainder.operation == .mod);
    const then_result = procedure.blocks[1].terminator.operation.return_value;
    try std.testing.expect(procedure.instructions[then_result].operation == .negate);
}

fn callArguments(body: Procedure, instruction: Instruction) []const ValueId {
    const call = instruction.operation.call;
    return body.operands[call.arguments.start..][0..call.arguments.count];
}

test "defer before return runs in reverse order in a cleanup block after the return value" {
    var program = try interpreter.Program.init(std.testing.allocator,
        \\note :: (value: u64) {}
        \\main :: () -> u64 {
        \\    value: u64 = 1;
        \\    defer note(value);
        \\    defer note(9);
        \\    value = 42;
        \\    return value;
        \\}
    );
    defer program.deinit();
    const module = try lowerModule(std.testing.allocator, &program, "main");
    defer module.deinit(std.testing.allocator);
    const body = module.procedures[0].body.?;

    // Exactly one block returns; it holds both deferred calls, latest registered first.
    var cleanup_calls: [2]Instruction = undefined;
    var found = false;
    for (body.blocks) |block| {
        if (block.terminator.operation != .return_value) continue;
        try std.testing.expect(!found);
        found = true;
        var count: usize = 0;
        for (body.instructions[block.instructions.start..][0..block.instructions.count]) |instruction| {
            if (instruction.operation != .call) continue;
            cleanup_calls[count] = instruction;
            count += 1;
        }
        try std.testing.expectEqual(@as(usize, 2), count);
        // The returned value was computed in a predecessor block, before the defers.
        const returned = body.instructions[block.terminator.operation.return_value];
        try std.testing.expect(returned.operation == .load_local);
    }
    try std.testing.expect(found);
    const first = callArguments(body, cleanup_calls[0]);
    const second = callArguments(body, cleanup_calls[1]);
    // Reverse registration order: note(9) was registered last, so it runs first.
    try std.testing.expectEqual(@as(i128, 9), body.instructions[first[0]].operation.constant);
    try std.testing.expect(body.instructions[second[0]].operation == .load_local);
}

test "defer runs on loop break, continue, and fallthrough exits" {
    var program = try interpreter.Program.init(std.testing.allocator,
        \\note :: (value: u64) {}
        \\main :: () -> u64 {
        \\    end: u64 = 4;
        \\    for i in 0..end {
        \\        defer note(i);
        \\        if i == 1 { continue; }
        \\        if i == 2 { break; }
        \\    }
        \\    return 42;
        \\}
    );
    defer program.deinit();
    // Lowering verifies the result; before defer lowering this was UnsupportedIrOperation.
    const module = try lowerModule(std.testing.allocator, &program, "main");
    defer module.deinit(std.testing.allocator);
    const body = module.procedures[0].body.?;

    // One deferred call per exit path that leaves the loop body block.
    var exits_with_defer: usize = 0;
    for (body.blocks) |block| {
        var has_defer = false;
        for (body.instructions[block.instructions.start..][0..block.instructions.count]) |instruction| {
            if (instruction.operation == .call) has_defer = true;
        }
        if (!has_defer) continue;
        exits_with_defer += 1;
        try std.testing.expect(block.terminator.operation == .jump);
    }
    try std.testing.expectEqual(@as(usize, 3), exits_with_defer);
}

test "defer in a nested block runs before the enclosing block's defer on return" {
    var program = try interpreter.Program.init(std.testing.allocator,
        \\note :: (value: u64) {}
        \\main :: () -> u64 {
        \\    defer note(1);
        \\    if true { defer note(2); return 42; }
        \\    return 0;
        \\}
    );
    defer program.deinit();
    const module = try lowerModule(std.testing.allocator, &program, "main");
    defer module.deinit(std.testing.allocator);
    const body = module.procedures[0].body.?;

    // The second return also emits the enclosing defer, so identify the branch's
    // cleanup block by its inner defer (constant 2) and check what follows it there.
    var order: [2]i128 = undefined;
    var found = false;
    for (body.blocks) |block| {
        if (block.terminator.operation != .return_value) continue;
        var seen: usize = 0;
        var block_order: [2]i128 = undefined;
        for (body.instructions[block.instructions.start..][0..block.instructions.count]) |instruction| {
            if (instruction.operation != .call) continue;
            const arguments = callArguments(body, instruction);
            if (seen < 2) block_order[seen] = body.instructions[arguments[0]].operation.constant;
            seen += 1;
        }
        if (seen == 2) {
            try std.testing.expect(!found);
            found = true;
            order = block_order;
        }
    }
    try std.testing.expect(found);
    try std.testing.expectEqualSlices(i128, &.{ 2, 1 }, &order);
}

test "a deferred if statement lowers through the statement path" {
    var program = try interpreter.Program.init(std.testing.allocator,
        \\note :: (value: u64) {}
        \\main :: () -> u64 {
        \\    defer if true { note(3); };
        \\    return 42;
        \\}
    );
    defer program.deinit();
    const module = try lowerModule(std.testing.allocator, &program, "main");
    defer module.deinit(std.testing.allocator);
    const body = module.procedures[0].body.?;
    var found = false;
    for (body.instructions) |instruction| {
        if (instruction.operation != .call) continue;
        const arguments = callArguments(body, instruction);
        if (body.instructions[arguments[0]].operation == .constant and
            body.instructions[arguments[0]].operation.constant == 3) found = true;
    }
    try std.testing.expect(found);
}
