//! Direct backend: hand-encoded x86-64 machine code in ELF64
//! relocatable objects, linked by `zig cc` (see docs/BACKEND_DESIGN.md).
//!
//! Aggregate slots use the checked type layout. Callers pass their addresses
//! and reserve the result slot for a hidden first argument. Floating-point
//! operations still require the LLVM backend.
//!
//! Frames spill locals and IR values below rbp. Scalars use SysV registers
//! (rdi rsi rdx rcx r8 r9 in, rax out), values stored canonically
//! (sign-/zero-extended to 64 bits), checked arithmetic traps through a
//! syscall-based `@ko_trap`-equivalent helper instead of libc writes.

const std = @import("std");
const Ast = @import("Ast.zig");
const ir = @import("ir.zig");
const interpreter = @import("interpreter.zig");
const sema = @import("sema.zig");
const metadata = @import("metadata.zig");
const records = @import("records.zig");

pub const EmitError = std.mem.Allocator.Error || std.Io.Writer.Error || error{
    UnsupportedIrOperation,
    InvalidIr,
};

const Reg = enum(u4) {
    rax = 0,
    rcx = 1,
    rdx = 2,
    rbx = 3,
    rsp = 4,
    rbp = 5,
    rsi = 6,
    rdi = 7,
    r8 = 8,
    r9 = 9,
    r10 = 10,
    r11 = 11,
    r12 = 12,
    r13 = 13,
    r14 = 14,
    r15 = 15,

    fn code(self: Reg) u4 {
        return @fromBackingInt(@intCast(@backingInt(self)));
    }
    fn low(self: Reg) u3 {
        return @truncate(@backingInt(self));
    }
    fn bit(self: Reg) u4 {
        return @as(u4, 1) << @intCast(@backingInt(self) >> 3);
    }
};

const arg_regs = [_]Reg{ .rdi, .rsi, .rdx, .rcx, .r8, .r9 };

const TrapKind = enum { overflow, div_zero, bounds, invalid_path };

const PatchKind = enum {
    block,
    trap_stub,
    func_call,
    trap_call,
    print_signed_call,
    print_unsigned_call,
    write_stdout_call,
    rodata_lea,
    label,
    memcpy_call,
    memset_call,
    arena_alloc_call,
    arena_init_call,
    ext_call,
    bss_lea,
    fill_call,
    memcmp_call,
    trim_call,
    lowercase_call,
    print_f64_call,
    print_u64_raw_call,
};

const Patch = struct {
    pos: u32, // offset of the rel32 field within this function's bytes
    kind: PatchKind,
    target: u32, // block id / trap kind ordinal / entry index / rodata offset / label id
};

const FuncCode = struct {
    bytes: std.ArrayList(u8) = .empty,
    patches: std.ArrayList(Patch) = .empty,
    labels: std.AutoHashMapUnmanaged(u32, u32) = .empty,

    fn deinit(self: *FuncCode, allocator: std.mem.Allocator) void {
        self.bytes.deinit(allocator);
        self.patches.deinit(allocator);
        self.labels.deinit(allocator);
    }
};

const IntegerInfo = struct { bits: u7, signed: bool };

fn integerInfo(ty: sema.ScalarType) ?IntegerInfo {
    return switch (ty) {
        .integer => |kind| .{
            .bits = switch (kind) {
                .i8, .u8 => 8,
                .i16, .u16 => 16,
                .i32, .u32 => 32,
                .i64, .u64 => 64,
            },
            .signed = switch (kind) {
                .i8, .i16, .i32, .i64 => true,
                else => false,
            },
        },
        else => null,
    };
}

fn boundsOf(info: IntegerInfo) struct { lo: u64, hi: u64 } {
    if (info.signed) {
        const lo: i128 = -(@as(i128, 1) << @intCast(info.bits - 1));
        const hi: i128 = (@as(i128, 1) << @intCast(info.bits - 1)) - 1;
        return .{ .lo = @bitCast(@as(i64, @intCast(lo))), .hi = @bitCast(@as(i64, @intCast(hi))) };
    }
    const hi: u128 = (@as(u128, 1) << @intCast(info.bits)) - 1;
    return .{ .lo = 0, .hi = @intCast(hi) };
}

fn isScalarSubset(ty: sema.ScalarType) bool {
    return ty == .unit or ty == .boolean or integerInfo(ty) != null;
}

/// Supported types: everything except meta types. Floats travel in xmm
/// registers per SysV; f32 values occupy the low 4 bytes of their slot.
fn isSupportedType(ty: sema.ScalarType) bool {
    return ty != .meta_type;
}

/// ABI phase 1: scalars (bool/int/float/pointer/unit) by value in registers;
/// everything else by pointer to a caller-owned copy, result via sret.
fn isByPointer(ty: sema.ScalarType) bool {
    return switch (ty) {
        .unit, .boolean, .integer, .float, .pointer, .many_pointer => false,
        else => true,
    };
}

fn successPayloadType(ty: sema.ScalarType) ?sema.ScalarType {
    return switch (ty) {
        .fallible => |payload| payload.scalar(),
        .fallible_optional => |payload| .{ .optional = payload },
        else => null,
    };
}

fn wrapperPayloadType(ty: sema.ScalarType) ?sema.ScalarType {
    return switch (ty) {
        .optional => |payload| payload.scalar(),
        else => successPayloadType(ty),
    };
}

const Emitter = struct {
    allocator: std.mem.Allocator,
    module: *const ir.Module,
    types: @import("records.zig").TypeTable,
    /// Trap/helper function slots appended after the user procedures.
    trap_index: usize,
    print_signed_index: usize,
    print_unsigned_index: usize,
    write_stdout_index: usize,
    memcpy_index: usize,
    memset_index: usize,
    arena_init_index: usize,
    arena_alloc_index: usize,
    fill_index: usize,
    memcmp_index: usize,
    trim_index: usize,
    lowercase_index: usize,
    print_f64_index: usize,
    print_raw_index: usize,
    libc_base: u32 = 0,
    rodata: std.ArrayList(u8) = .empty,
    read_text_index: ?usize = null,
    write_text_index: ?usize = null,
    print_text_index: ?usize = null,
    print_bytes_index: ?usize = null,
    eprint_text_index: ?usize = null,
    eprint_bytes_index: ?usize = null,
    refl_find_type_index: ?usize = null,
    refl_type_name_index: ?usize = null,
    refl_type_size_index: ?usize = null,
    refl_field_count_index: ?usize = null,
    refl_field_offset_index: ?usize = null,
    refl_field_size_index: ?usize = null,
    refl_field_name_index: ?usize = null,
    refl_alignment_index: ?usize = null,
    refl_record_type_index: ?usize = null,
    refl_field_type_index: ?usize = null,
    refl_pointer_pointee_index: ?usize = null,
    refl_slice_element_index: ?usize = null,
    refl_enum_type_index: ?usize = null,
    refl_enum_size_index: ?usize = null,
    refl_enum_tag_type_index: ?usize = null,
    refl_enum_payload_offset_index: ?usize = null,
    refl_variant_count_index: ?usize = null,
    refl_variant_field_count_index: ?usize = null,
    refl_variant_field_offset_index: ?usize = null,
    refl_variant_field_type_index: ?usize = null,
    refl_variant_name_index: ?usize = null,
    refl_wrapped_payload_type_index: ?usize = null,
    refl_wrapped_payload_offset_index: ?usize = null,
    refl_type_tag_index: ?usize = null,
    refl_failure_payload_type_index: ?usize = null,
    refl_is_integer_index: ?usize = null,
    refl_is_float_index: ?usize = null,
    refl_is_bool_index: ?usize = null,
    refl_is_string_index: ?usize = null,
    refl_is_record_index: ?usize = null,
    refl_is_enum_index: ?usize = null,
    refl_is_optional_index: ?usize = null,
    refl_is_slice_index: ?usize = null,
    refl_is_array_index: ?usize = null,
    refl_array_element_index: ?usize = null,
    refl_variant_field_name_index: ?usize = null,
    refl_is_signed_index: ?usize = null,
    refl_is_unsigned_index: ?usize = null,
    refl_is_pointer_index: ?usize = null,
    refl_type_module_index: ?usize = null,
    refl_module_import_name_index: ?usize = null,
    /// Module entry index -> index into the funcs list (bodies only), or
    /// null for externs. Helper indices are body-count based, not
    /// entry-count based, when externs are interleaved.
    body_ordinals: []const ?usize,

    const rodata_msgs = [_][]const u8{ "overflow", "division by zero", "bounds", "invalid path" };

    const Sig = struct {
        result: ?sema.ScalarType,
        params: [6]sema.ScalarType = @splat(.unit),
        count: usize = 0,
    };

    fn signatureFor(self: *const Emitter, entry: ir.Module.Entry) EmitError!Sig {
        var sig: Sig = .{ .result = null };
        if (entry.body) |body| {
            sig.result = body.result_type;
            for (body.instructions) |instruction| {
                if (instruction.operation != .parameter) continue;
                if (sig.count >= 6) return error.UnsupportedIrOperation;
                sig.params[sig.count] = instruction.ty;
                sig.count += 1;
            }
            return sig;
        }
        const program = self.module.program;
        const node = program.forest.child(entry.declaration);
        const parts = program.forest.children(node);
        for (program.forest.children(parts[0])) |parameter| {
            if (sig.count >= 6) return error.UnsupportedIrOperation;
            sig.params[sig.count] = program.checked.typeOf(parameter) orelse return error.InvalidIr;
            sig.count += 1;
        }
        if (parts.len == 3) sig.result = program.checked.typeOf(parts[1]);
        return sig;
    }

    fn nativeExtIndex(self: *const Emitter, name: []const u8) ?usize {
        if (std.mem.eql(u8, name, "read_text")) return self.read_text_index;
        if (std.mem.eql(u8, name, "write_text")) return self.write_text_index;
        if (std.mem.eql(u8, name, "print_text")) return self.print_text_index;
        if (std.mem.eql(u8, name, "print_bytes")) return self.print_bytes_index;
        if (std.mem.eql(u8, name, "eprint_text")) return self.eprint_text_index;
        if (std.mem.eql(u8, name, "eprint_bytes")) return self.eprint_bytes_index;
        if (std.mem.eql(u8, name, "find_type")) return self.refl_find_type_index;
        if (std.mem.eql(u8, name, "type_name")) return self.refl_type_name_index;
        if (std.mem.eql(u8, name, "type_size")) return self.refl_type_size_index;
        if (std.mem.eql(u8, name, "field_count")) return self.refl_field_count_index;
        if (std.mem.eql(u8, name, "field_offset")) return self.refl_field_offset_index;
        if (std.mem.eql(u8, name, "field_size")) return self.refl_field_size_index;
        if (std.mem.eql(u8, name, "field_name")) return self.refl_field_name_index;
        if (std.mem.eql(u8, name, "type_alignment")) return self.refl_alignment_index;
        if (std.mem.eql(u8, name, "record_type")) return self.refl_record_type_index;
        if (std.mem.eql(u8, name, "field_type")) return self.refl_field_type_index;
        if (std.mem.eql(u8, name, "pointer_pointee")) return self.refl_pointer_pointee_index;
        if (std.mem.eql(u8, name, "slice_element")) return self.refl_slice_element_index;
        if (std.mem.eql(u8, name, "enum_type")) return self.refl_enum_type_index;
        if (std.mem.eql(u8, name, "enum_size")) return self.refl_enum_size_index;
        if (std.mem.eql(u8, name, "enum_tag_type")) return self.refl_enum_tag_type_index;
        if (std.mem.eql(u8, name, "enum_payload_offset")) return self.refl_enum_payload_offset_index;
        if (std.mem.eql(u8, name, "variant_count")) return self.refl_variant_count_index;
        if (std.mem.eql(u8, name, "variant_field_count")) return self.refl_variant_field_count_index;
        if (std.mem.eql(u8, name, "variant_field_offset")) return self.refl_variant_field_offset_index;
        if (std.mem.eql(u8, name, "variant_field_type")) return self.refl_variant_field_type_index;
        if (std.mem.eql(u8, name, "variant_name")) return self.refl_variant_name_index;
        if (std.mem.eql(u8, name, "wrapped_payload_type")) return self.refl_wrapped_payload_type_index;
        if (std.mem.eql(u8, name, "wrapped_payload_offset")) return self.refl_wrapped_payload_offset_index;
        if (std.mem.eql(u8, name, "type_tag")) return self.refl_type_tag_index;
        if (std.mem.eql(u8, name, "failure_payload_type")) return self.refl_failure_payload_type_index;
        if (std.mem.eql(u8, name, "is_integer_type")) return self.refl_is_integer_index;
        if (std.mem.eql(u8, name, "is_float_type")) return self.refl_is_float_index;
        if (std.mem.eql(u8, name, "is_bool_type")) return self.refl_is_bool_index;
        if (std.mem.eql(u8, name, "is_string_type")) return self.refl_is_string_index;
        if (std.mem.eql(u8, name, "is_record_type")) return self.refl_is_record_index;
        if (std.mem.eql(u8, name, "is_enum_type")) return self.refl_is_enum_index;
        if (std.mem.eql(u8, name, "is_optional_type")) return self.refl_is_optional_index;
        if (std.mem.eql(u8, name, "is_slice_type")) return self.refl_is_slice_index;
        if (std.mem.eql(u8, name, "is_array_type")) return self.refl_is_array_index;
        if (std.mem.eql(u8, name, "array_element")) return self.refl_array_element_index;
        if (std.mem.eql(u8, name, "variant_field_name")) return self.refl_variant_field_name_index;
        if (std.mem.eql(u8, name, "is_signed_integer_type")) return self.refl_is_signed_index;
        if (std.mem.eql(u8, name, "is_unsigned_integer_type")) return self.refl_is_unsigned_index;
        if (std.mem.eql(u8, name, "is_pointer_type")) return self.refl_is_pointer_index;
        if (std.mem.eql(u8, name, "type_module")) return self.refl_type_module_index;
        if (std.mem.eql(u8, name, "module_import_name")) return self.refl_module_import_name_index;
        return null;
    }

    fn isDefinedExtern(self: *const Emitter, name: []const u8) bool {
        return self.nativeExtIndex(name) != null;
    }

    fn appendRodata(self: *Emitter, bytes: []const u8) EmitError!u32 {
        const offset: u32 = @intCast(self.rodata.items.len);
        try self.rodata.appendSlice(self.allocator, bytes);
        return offset;
    }

    fn entryIndex(self: *const Emitter, declaration: Ast.NodeId) ?usize {
        for (self.module.procedures, 0..) |entry, i| {
            if (std.meta.eql(entry.declaration, declaration)) return i;
        }
        return null;
    }

    fn functionName(_: *const Emitter, declaration: Ast.NodeId, allocator: std.mem.Allocator) EmitError![]const u8 {
        return try std.fmt.allocPrint(allocator, "ko_fn_{d}_{d}", .{ declaration.file, declaration.index });
    }

    fn primitiveTypeId(_: *const Emitter, primitive: sema.ScalarType.Primitive) EmitError!@import("records.zig").TypeId {
        return switch (primitive) {
            .unit => .unit,
            .boolean => .boolean,
            .string => .string,
            .integer => |kind| std.meta.stringToEnum(@import("records.zig").TypeId, @tagName(kind)) orelse return error.UnsupportedIrOperation,
            .float => |kind| std.meta.stringToEnum(@import("records.zig").TypeId, @tagName(kind)) orelse return error.UnsupportedIrOperation,
            .slice, .array, .pointer, .many_pointer, .record, .enumeration => |id| id,
        };
    }

    fn findWrapper(self: *const Emitter, kind: @FieldType(@import("records.zig").WrappedType, "kind"), payload: @import("records.zig").TypeId) ?@import("records.zig").TypeId {
        for (self.types.wrappers, 0..) |wrapper, index| {
            if (wrapper.ty.kind == kind and wrapper.ty.payload == payload)
                return @fromBackingInt(@import("records.zig").wrapper_base + @as(u32, @intCast(index)));
        }
        return null;
    }

    const WrapperLayout = struct { size: usize, payload_offset: usize };

    fn wrapperLayout(self: *const Emitter, ty: sema.ScalarType) EmitError!WrapperLayout {
        const id: records.TypeId = switch (ty) {
            .optional => |payload| self.findWrapper(.optional, try self.primitiveTypeId(payload)) orelse return error.UnsupportedIrOperation,
            .fallible => |payload| self.findWrapper(.fallible, try self.primitiveTypeId(payload)) orelse return error.UnsupportedIrOperation,
            .fallible_optional => |payload| blk: {
                const inner = self.findWrapper(.optional, try self.primitiveTypeId(payload)) orelse return error.UnsupportedIrOperation;
                break :blk self.findWrapper(.fallible, inner) orelse return error.UnsupportedIrOperation;
            },
            else => return error.UnsupportedIrOperation,
        };
        const layout = self.types.wrapped(id) orelse return error.UnsupportedIrOperation;
        if (layout.size == 0) return error.UnsupportedIrOperation;
        return .{ .size = layout.size, .payload_offset = layout.payload_offset };
    }

    fn sizeOf(self: *const Emitter, ty: sema.ScalarType) EmitError!usize {
        return switch (ty) {
            .unit => 1,
            .meta_type => return error.UnsupportedIrOperation,
            .boolean => 1,
            .integer => |kind| @as(usize, switch (kind) {
                .i8, .u8 => 1,
                .i16, .u16 => 2,
                .i32, .u32 => 4,
                else => 8,
            }),
            .float => 8,
            .string, .slice => 16,
            .array => |id| blk: {
                const layout = self.types.array(id) orelse return error.UnsupportedIrOperation;
                if (layout.layout.size != 0) break :blk layout.layout.size;
                const elem_ty = sema.fieldType(self.types, layout.ty.element) orelse return error.UnsupportedIrOperation;
                break :blk (try self.sizeOf(elem_ty)) * layout.ty.len;
            },
            .record => |id| (self.types.record(id) orelse return error.UnsupportedIrOperation).size,
            .enumeration => |id| (self.types.enumeration(id) orelse return error.UnsupportedIrOperation).size,
            .pointer, .many_pointer => 8,
            .optional, .fallible, .fallible_optional => (try self.wrapperLayout(ty)).size,
        };
    }

    fn alignOf(self: *const Emitter, ty: sema.ScalarType) EmitError!usize {
        return switch (ty) {
            .unit => 1,
            .meta_type => return error.UnsupportedIrOperation,
            .boolean => 1,
            .integer => |kind| @as(usize, switch (kind) {
                .i8, .u8 => 1,
                .i16, .u16 => 2,
                .i32, .u32 => 4,
                else => 8,
            }),
            .float => 8,
            .string, .slice => 8,
            .array => |id| blk: {
                const layout = self.types.array(id) orelse return error.UnsupportedIrOperation;
                if (layout.layout.alignment != 0) break :blk layout.layout.alignment;
                const elem_ty = sema.fieldType(self.types, layout.ty.element) orelse return error.UnsupportedIrOperation;
                break :blk try self.alignOf(elem_ty);
            },
            .record => |id| (self.types.record(id) orelse return error.UnsupportedIrOperation).alignment,
            .enumeration => |id| (self.types.enumeration(id) orelse return error.UnsupportedIrOperation).alignment,
            .pointer, .many_pointer => 8,
            .optional, .fallible, .fallible_optional => blk: {
                const payload_ty = wrapperPayloadType(ty) orelse return error.UnsupportedIrOperation;
                break :blk @max(try self.alignOf(payload_ty), 1);
            },
        };
    }

    fn slotSize(self: *const Emitter, ty: sema.ScalarType) EmitError!usize {
        const size = try self.sizeOf(ty);
        return (size + 7) & ~@as(usize, 7);
    }
};

/// Rodata message offsets, assigned per emitObject call (single-threaded
/// emitter; the CLI and tests are sequential).
var rodata_offsets: [4]u32 = .{ 0, 0, 0, 0 };
var rodata_oom: u32 = 0;
var rodata_newline: u32 = 0;
var rodata_rb: u32 = 0;
var rodata_wb: u32 = 0;
var rodata_invalid_path: u32 = 0;
var rodata_openfail_suffix: u32 = 0;
var rodata_empty: u32 = 0;
var refl_names_off: u32 = 0;
var refl_names_data_off: u32 = 0;
var refl_sizes_off: u32 = 0;
var refl_counts_off: u32 = 0;
var refl_starts_off: u32 = 0;
var refl_fields_off: u32 = 0;
var refl_string_off: u32 = 0;
var refl_named_count: u64 = 0;
var refl_total_count: u64 = 0;
var refl_kinds_off: u32 = 0;
var refl_modules_off: u32 = 0;
var refl_module_count: u64 = 0;
var refl_mod_starts_off: u32 = 0;
var refl_mod_counts_off: u32 = 0;
var refl_imp_to_off: u32 = 0;
var refl_imp_alias_off: u32 = 0;
var refl_imp_alias_len_off: u32 = 0;
var refl_related_off: u32 = 0;
var refl_failure_off: u32 = 0;
var refl_tagtypes_off: u32 = 0;
var refl_payload_offs_off: u32 = 0;
var refl_var_starts_off: u32 = 0;
var refl_var_counts_off: u32 = 0;
var refl_var_names_off: u32 = 0;
var refl_field_types_off: u32 = 0;
var refl_blob_off: u32 = 0;
var refl_invalid_hostcall_off: u32 = 0;
var refl_records_end: u64 = 0;
var refl_enums_end: u64 = 0;
var refl_pointers_end: u64 = 0;
var refl_slices_end: u64 = 0;
var refl_arrays_end: u64 = 0;
var refl_enum_count: u64 = 0;
var refl_pointer_count: u64 = 0;
var refl_slice_count: u64 = 0;
var refl_array_count: u64 = 0;
var refl_wrapper_count: u64 = 0;

const libc_names = [_][]const u8{ "fopen", "fseek", "ftell", "fread", "fwrite", "fclose", "memchr", "strlen" };

fn scanDefinedExterns(module: *const ir.Module) [6]bool {
    var needs: [6]bool = @splat(false);
    const program = module.program;
    for (module.procedures) |entry| {
        if (entry.body != null) continue;
        const name = program.forest.spelling(entry.declaration);
        const node = program.forest.child(entry.declaration);
        const parts = program.forest.children(node);
        const params = program.forest.children(parts[0]);
        const param_ty = if (params.len >= 1) program.checked.typeOf(params[0]) else null;
        const result_ty = if (parts.len == 3) program.checked.typeOf(parts[1]) else null;
        const is_string_param = param_ty != null and param_ty.? == .string;
        const is_bytes_param = param_ty != null and param_ty.? == .slice and blk: {
            const elem = program.checked.record_types.sliceElement(param_ty.?.slice) orelse break :blk false;
            break :blk std.meta.eql(sema.fieldType(program.checked.record_types, elem) orelse break :blk false, .{ .integer = .u8 });
        };
        if (std.mem.eql(u8, name, "read_text") and is_string_param and result_ty != null and result_ty.? == .fallible and result_ty.?.fallible == .string) needs[0] = true;
        if (std.mem.eql(u8, name, "write_text") and params.len == 2 and is_string_param and
            program.checked.typeOf(params[1]) != null and program.checked.typeOf(params[1]).? == .string and
            result_ty != null and result_ty.? == .fallible) needs[1] = true;
        if (std.mem.eql(u8, name, "print_text") and is_string_param) needs[2] = true;
        if (std.mem.eql(u8, name, "print_bytes") and is_bytes_param) needs[3] = true;
        if (std.mem.eql(u8, name, "eprint_text") and is_string_param) needs[4] = true;
        if (std.mem.eql(u8, name, "eprint_bytes") and is_bytes_param) needs[5] = true;
    }
    return needs;
}
var rodata_true: u32 = 0;
var rodata_false: u32 = 0;
var rodata_minus: u32 = 0;

/// Per-function code generation state.
const FuncGen = struct {
    emitter: *const Emitter,
    body: ir.Procedure,
    code: FuncCode = .{},
    local_disp: []i32,
    value_disp: []i32,
    /// Incoming-register spills (6 x 8 bytes at frame bottom) and the saved
    /// sret pointer slot, allocated before locals/values.
    param_spill_disp: []i32 = &.{},
    sret_disp: ?i32 = null,
    frame_total: i32 = 0,
    rodata: *std.ArrayList(u8) = undefined,
    block_pos: std.AutoHashMapUnmanaged(u32, u32) = .empty,
    trap_stub: std.AutoHashMapUnmanaged(u32, u32) = .empty,
    param_counter: usize = 0,
    next_label: u32 = 0,

    fn deinit(self: *FuncGen) void {
        const a = self.emitter.allocator;
        self.code.deinit(a);
        self.block_pos.deinit(a);
        self.trap_stub.deinit(a);
        if (self.param_spill_disp.len != 0) a.free(self.param_spill_disp);
        a.free(self.local_disp);
        a.free(self.value_disp);
    }

    // -- byte helpers ------------------------------------------------------
    fn b(self: *FuncGen, byte: u8) EmitError!void {
        try self.code.bytes.append(self.emitter.allocator, byte);
    }
    fn bs(self: *FuncGen, bytes: []const u8) EmitError!void {
        try self.code.bytes.appendSlice(self.emitter.allocator, bytes);
    }
    fn imm32(self: *FuncGen, value: i32) EmitError!void {
        var tmp: [4]u8 = undefined;
        std.mem.writeInt(i32, &tmp, value, .little);
        try self.bs(&tmp);
    }
    fn imm64(self: *FuncGen, value: u64) EmitError!void {
        var tmp: [8]u8 = undefined;
        std.mem.writeInt(u64, &tmp, value, .little);
        try self.bs(&tmp);
    }
    fn pos(self: *const FuncGen) u32 {
        return @intCast(self.code.bytes.items.len);
    }
    fn rex(self: *FuncGen, w: bool, r: Reg, breg: Reg) EmitError!void {
        var byte: u8 = 0x40;
        if (w) byte |= 0x08;
        if (@backingInt(r) >= 8) byte |= 0x04;
        if (@backingInt(breg) >= 8) byte |= 0x01;
        try self.b(byte);
    }
    fn modrm(self: *FuncGen, mod: u2, reg: Reg, rm: u3) EmitError!void {
        try self.b((@as(u8, mod) << 6) | (@as(u8, @intCast(@backingInt(reg) & 7)) << 3) | @as(u8, rm));
    }
    /// [rbp+disp] operand helpers. disp is negative (slots below rbp).
    fn memModrm(self: *FuncGen, reg: Reg, disp: i32) EmitError!void {
        if (disp >= -128 and disp <= 127) {
            try self.modrm(1, reg, 5);
            try self.b(@bitCast(@as(i8, @intCast(disp))));
        } else {
            try self.modrm(2, reg, 5);
            try self.imm32(disp);
        }
    }
    fn loadSlot(self: *FuncGen, reg: Reg, disp: i32) EmitError!void {
        try self.rex(true, reg, .rbp);
        try self.b(0x8b);
        try self.memModrm(reg, disp);
    }
    fn storeSlot(self: *FuncGen, disp: i32, reg: Reg) EmitError!void {
        try self.rex(true, reg, .rbp);
        try self.b(0x89);
        try self.memModrm(reg, disp);
    }
    fn baseMod(self: *FuncGen, base: Reg, disp: i32) EmitError!void {
        if (disp == 0 and base != .rbp) {
            try self.modrm(0, .rax, base.low());
        } else if (disp >= -128 and disp <= 127) {
            try self.modrm(1, .rax, base.low());
            try self.b(@bitCast(@as(i8, @intCast(disp))));
        } else {
            try self.modrm(2, .rax, base.low());
            try self.imm32(disp);
        }
    }
    fn loadBaseDisp(self: *FuncGen, reg: Reg, base: Reg, disp: i32) EmitError!void {
        try self.rex(true, reg, base);
        try self.b(0x8b);
        // baseMod writes modrm with .rax as placeholder reg; rewrite reg field:
        const saved = self.code.bytes.items.len;
        try self.baseMod(base, disp);
        // Patch the reg field of the modrm just emitted.
        const modrm_at = saved;
        const rm_bits = self.code.bytes.items[modrm_at] & 0x07;
        self.code.bytes.items[modrm_at] = (self.code.bytes.items[modrm_at] & 0xc0) | (@as(u8, @intCast(@backingInt(reg) & 7)) << 3) | rm_bits;
    }
    fn storeBaseDisp(self: *FuncGen, base: Reg, disp: i32, reg: Reg) EmitError!void {
        try self.rex(true, reg, base);
        try self.b(0x89);
        const at = self.code.bytes.items.len;
        try self.baseMod(base, disp);
        const rm_bits = self.code.bytes.items[at] & 0x07;
        self.code.bytes.items[at] = (self.code.bytes.items[at] & 0xc0) | (@as(u8, @intCast(@backingInt(reg) & 7)) << 3) | rm_bits;
    }
    fn leaBaseDisp(self: *FuncGen, reg: Reg, base: Reg, disp: i32) EmitError!void {
        try self.rex(true, reg, base);
        try self.b(0x8d);
        const at = self.code.bytes.items.len;
        try self.baseMod(base, disp);
        const rm_bits = self.code.bytes.items[at] & 0x07;
        self.code.bytes.items[at] = (self.code.bytes.items[at] & 0xc0) | (@as(u8, @intCast(@backingInt(reg) & 7)) << 3) | rm_bits;
    }
    fn leaBss(self: *FuncGen, reg: Reg, bss_offset: u32) EmitError!void {
        try self.rex(true, reg, .rbp);
        try self.b(0x8d);
        try self.modrm(0, reg, 5);
        _ = try self.patch(.bss_lea, bss_offset);
    }
    // -- SSE helpers (xmm register numbers 0-15 as u4) ---------------------
    fn rexRaw(self: *FuncGen, w: bool, r: u4, breg: u4) EmitError!void {
        var byte: u8 = 0x40;
        if (w) byte |= 0x08;
        if (r >= 8) byte |= 0x04;
        if (breg >= 8) byte |= 0x01;
        try self.b(byte);
    }
    fn ssePrefix(self: *FuncGen, ty: sema.ScalarType) EmitError!void {
        try self.b(if (ty == .float and ty.float == .f32) 0xf3 else 0xf2);
    }
    fn loadXmmSlot(self: *FuncGen, xmm: u4, disp: i32, ty: sema.ScalarType) EmitError!void {
        try self.ssePrefix(ty);
        try self.rexRaw(false, xmm, 5);
        try self.bs(&.{ 0x0f, 0x10 });
        try self.memModrm(@fromBackingInt(@intCast(xmm)), disp);
    }
    fn storeXmmSlot(self: *FuncGen, disp: i32, xmm: u4, ty: sema.ScalarType) EmitError!void {
        try self.ssePrefix(ty);
        try self.rexRaw(false, xmm, 5);
        try self.bs(&.{ 0x0f, 0x11 });
        try self.memModrm(@fromBackingInt(@intCast(xmm)), disp);
    }
    fn xmmArith(self: *FuncGen, opcode: u8, dst: u4, src: u4, ty: sema.ScalarType) EmitError!void {
        try self.ssePrefix(ty);
        try self.rexRaw(false, dst, src);
        try self.b(0x0f);
        try self.b(opcode);
        try self.modrm(3, @fromBackingInt(@intCast(dst)), @as(u3, @truncate(src)));
    }
    fn movqToXmm(self: *FuncGen, xmm: u4, reg: Reg) EmitError!void {
        try self.b(0x66);
        try self.rexRaw(true, xmm, @backingInt(reg));
        try self.b(0x0f);
        try self.b(0x6e);
        try self.modrm(3, @fromBackingInt(@intCast(xmm)), reg.low());
    }
    fn movqFromXmm(self: *FuncGen, reg: Reg, xmm: u4) EmitError!void {
        try self.b(0x66);
        try self.rexRaw(true, xmm, @backingInt(reg));
        try self.b(0x0f);
        try self.b(0x7e);
        try self.modrm(3, @fromBackingInt(@intCast(xmm)), reg.low());
    }
    fn leaSlot(self: *FuncGen, reg: Reg, disp: i32) EmitError!void {
        try self.rex(true, reg, .rbp);
        try self.b(0x8d);
        try self.memModrm(reg, disp);
    }
    /// memcpy(dst-slot, srcReg-as-pointer, len): rdi=dst, rsi=src, rdx=len.
    fn callMemcpyFromReg(self: *FuncGen, dst_disp: i32, src_reg: Reg, len: usize) EmitError!void {
        try self.leaSlot(.rdi, dst_disp);
        try self.movRegReg(.rsi, src_reg);
        try self.movRegImm(.rdx, len);
        try self.callPatch(.memcpy_call, 0);
    }
    /// memcpy(dst-reg-as-pointer loaded from slot dispSrc, src slot disp, len).
    fn callMemcpySlots(self: *FuncGen, dst_reg: Reg, src_disp: i32, len: usize) EmitError!void {
        try self.movRegReg(.rdi, dst_reg);
        try self.leaSlot(.rsi, src_disp);
        try self.movRegImm(.rdx, len);
        try self.callPatch(.memcpy_call, 0);
    }
    fn regReg(self: *FuncGen, opcode: u8, dst: Reg, src: Reg) EmitError!void {
        try self.rex(true, src, dst);
        try self.b(opcode);
        try self.modrm(3, src, dst.low());
    }
    fn movRegReg(self: *FuncGen, dst: Reg, src: Reg) EmitError!void {
        try self.regReg(0x89, dst, src);
    }
    fn movRegImm(self: *FuncGen, reg: Reg, value: u64) EmitError!void {
        const signed_value: i64 = @bitCast(value);
        if (signed_value >= std.math.minInt(i32) and signed_value <= std.math.maxInt(i32)) {
            try self.rex(true, .rax, reg);
            try self.b(0xc7);
            try self.modrm(3, .rax, reg.low());
            try self.imm32(@intCast(signed_value));
        } else {
            try self.rex(true, .rax, reg);
            try self.b(0xb8 | @as(u8, reg.low()));
            try self.imm64(value);
        }
    }
    fn xorZero(self: *FuncGen, reg: Reg) EmitError!void {
        try self.regReg(0x31, reg, reg);
    }
    fn testReg(self: *FuncGen, reg: Reg) EmitError!void {
        try self.regReg(0x85, reg, reg);
    }
    fn cmpReg(self: *FuncGen, dst: Reg, src: Reg) EmitError!void {
        try self.regReg(0x39, dst, src);
    }
    fn addRegImm8(self: *FuncGen, reg: Reg, imm: i8) EmitError!void {
        try self.rex(true, .rax, reg);
        try self.b(0x83);
        try self.modrm(3, .rax, reg.low());
        try self.b(@bitCast(imm));
    }
    fn patch(self: *FuncGen, kind: PatchKind, target: u32) EmitError!u32 {
        const at = self.pos();
        try self.imm32(0);
        try self.code.patches.append(self.emitter.allocator, .{ .pos = at, .kind = kind, .target = target });
        return at;
    }
    fn jmpPatch(self: *FuncGen, kind: PatchKind, target: u32) EmitError!void {
        try self.b(0xe9);
        _ = try self.patch(kind, target);
    }
    fn jccPatch(self: *FuncGen, cc: u8, kind: PatchKind, target: u32) EmitError!void {
        try self.bs(&.{ 0x0f, 0x80 + cc });
        _ = try self.patch(kind, target);
    }
    fn callPatch(self: *FuncGen, kind: PatchKind, target: u32) EmitError!void {
        try self.b(0xe8);
        _ = try self.patch(kind, target);
    }
    fn trapCond(self: *FuncGen, cc: u8, kind: TrapKind) EmitError!void {
        try self.jccPatch(cc, .trap_stub, @backingInt(kind));
    }
    fn leaRodata(self: *FuncGen, reg: Reg, rodata_offset: u32) EmitError!void {
        try self.rex(true, reg, .rbp);
        try self.b(0x8d);
        try self.modrm(0, reg, 5);
        _ = try self.patch(.rodata_lea, rodata_offset);
    }
    fn storeRax(self: *FuncGen, value_id: ir.ValueId) EmitError!void {
        try self.storeSlot(self.value_disp[value_id], .rax);
    }
    fn loadValue(self: *FuncGen, reg: Reg, value_id: ir.ValueId) EmitError!void {
        try self.loadSlot(reg, self.value_disp[value_id]);
    }
    /// Canonicalize `reg` to `ty`'s width from its low bits.
    fn extendReg(self: *FuncGen, reg: Reg, ty: sema.ScalarType) EmitError!void {
        if (ty == .boolean) {
            try self.b(0x40 | @as(u8, @intCast(@backingInt(reg) >> 3)) << 2 | @as(u8, @intCast(@backingInt(reg) >> 3)));
            // movzx reg64, reg8: REX.W + 0F B6
            self.code.bytes.items[self.code.bytes.items.len - 1] = 0x40 | (@as(u8, 0x08) | @as(u8, @intCast(@backingInt(reg) >> 3)) << 2 | @as(u8, @intCast(@backingInt(reg) >> 3)));
            try self.bs(&.{ 0x0f, 0xb6 });
            try self.modrm(3, reg, reg.low());
            return;
        }
        const info = integerInfo(ty) orelse return;
        switch (info.bits) {
            8 => {
                try self.rex(true, reg, reg);
                try self.bs(&.{ 0x0f, if (info.signed) 0xbe else 0xb6 });
                try self.modrm(3, reg, reg.low());
            },
            16 => {
                try self.rex(true, reg, reg);
                try self.bs(&.{ 0x0f, if (info.signed) 0xbf else 0xb7 });
                try self.modrm(3, reg, reg.low());
            },
            32 => {
                if (info.signed) {
                    try self.rex(true, reg, reg);
                    try self.b(0x63);
                    try self.modrm(3, reg, reg.low());
                } else {
                    // mov reg32, reg32 zero-extends.
                    try self.b(0x40 | @as(u8, @intCast(@backingInt(reg) >> 3)) << 2 | @as(u8, @intCast(@backingInt(reg) >> 3)));
                    self.code.bytes.items[self.code.bytes.items.len - 1] = 0x40 | (@as(u8, @intCast(@backingInt(reg) >> 3)) << 2 | @as(u8, @intCast(@backingInt(reg) >> 3)));
                    try self.b(0x89);
                    try self.modrm(3, reg, reg.low());
                }
            },
            else => {},
        }
    }

    /// Range-check rdx:rax (a 128-bit result) against `info` bounds; traps overflow.
    fn checkRange128(self: *FuncGen, info: IntegerInfo) EmitError!void {
        const bounds = boundsOf(info);
        if (info.signed) {
            // high must equal sign-extension of low
            try self.movRegReg(.rcx, .rax);
            try self.rex(true, .rax, .rcx);
            try self.bs(&.{ 0xc1, 0xf9, 63 }); // sar rcx, 63 (modrm: mod3 reg7 rm1 = 0xf9)
            try self.cmpReg(.rdx, .rcx);
            try self.trapCond(0x5, .overflow); // jne
            try self.movRegImm(.rcx, bounds.lo);
            try self.cmpReg(.rax, .rcx);
            try self.trapCond(0xc, .overflow); // jl
            try self.movRegImm(.rcx, bounds.hi);
            try self.cmpReg(.rax, .rcx);
            try self.trapCond(0xf, .overflow); // jg
        } else {
            try self.testReg(.rdx);
            try self.trapCond(0x5, .overflow);
            try self.movRegImm(.rcx, bounds.hi);
            try self.cmpReg(.rax, .rcx);
            try self.trapCond(0x7, .overflow); // ja
        }
    }
    /// Range-check rax (canonical 64-bit) against `info` bounds.
    fn checkRange64(self: *FuncGen, info: IntegerInfo) EmitError!void {
        const bounds = boundsOf(info);
        if (info.signed) {
            try self.movRegImm(.rcx, bounds.lo);
            try self.cmpReg(.rax, .rcx);
            try self.trapCond(0xc, .overflow);
        }
        try self.movRegImm(.rcx, bounds.hi);
        try self.cmpReg(.rax, .rcx);
        try self.trapCond(if (info.signed) 0xf else 0x7, .overflow);
    }

    fn setccFromFlags(self: *FuncGen, cc: u8) EmitError!void {
        // mov eax, 0 (does not affect flags; xor would): setcc only writes
        // al, so the upper bits must be cleared without touching flags.
        try self.bs(&.{ 0xb8, 0x00, 0x00, 0x00, 0x00 });
        try self.bs(&.{ 0x0f, 0x90 + cc, 0xc0 });
    }

    fn memModrmBase(self: *FuncGen, reg: Reg, base: Reg, disp: i32) EmitError!void {
        if (disp == 0 and base != .rbp) {
            try self.modrm(0, reg, base.low());
        } else if (disp >= -128 and disp <= 127) {
            try self.modrm(1, reg, base.low());
            try self.b(@bitCast(@as(i8, @intCast(disp))));
        } else {
            try self.modrm(2, reg, base.low());
            try self.imm32(disp);
        }
    }
    fn rexOnlyB(self: *FuncGen, breg: Reg) EmitError!void {
        try self.b(0x40 | @as(u8, @intCast(@backingInt(breg) >> 3)));
    }
    /// Load a scalar-typed value from [rbp+disp] into reg, extending to 64 bits.
    fn loadTypedDisp(self: *FuncGen, reg: Reg, disp: i32, ty: sema.ScalarType) EmitError!void {
        if (ty == .unit) {
            try self.xorZero(reg);
            return;
        }
        const size = try self.emitter.sizeOf(ty);
        const signed = if (integerInfo(ty)) |info| info.signed else false;
        switch (size) {
            1 => {
                try self.rex(true, reg, .rbp);
                try self.bs(&.{ 0x0f, if (signed) 0xbe else 0xb6 });
                try self.memModrm(reg, disp);
            },
            2 => {
                try self.rex(true, reg, .rbp);
                try self.bs(&.{ 0x0f, if (signed) 0xbf else 0xb7 });
                try self.memModrm(reg, disp);
            },
            4 => {
                if (signed) {
                    try self.rex(true, reg, .rbp);
                    try self.b(0x63);
                    try self.memModrm(reg, disp);
                } else {
                    try self.rexOnlyB(reg);
                    try self.b(0x89);
                    // mov reg32, [rbp+disp] -- opcode is 8B, fix the 89 above:
                    self.code.bytes.items[self.code.bytes.items.len - 1] = 0x8b;
                    try self.memModrm(reg, disp);
                }
            },
            else => try self.loadSlot(reg, disp),
        }
    }
    /// Load a scalar-typed value from [base+disp] into reg.
    fn loadTypedBase(self: *FuncGen, reg: Reg, base: Reg, disp: i32, ty: sema.ScalarType) EmitError!void {
        if (base == .rbp) return self.loadTypedDisp(reg, disp, ty);
        if (ty == .unit) {
            try self.xorZero(reg);
            return;
        }
        const size = try self.emitter.sizeOf(ty);
        const signed = if (integerInfo(ty)) |info| info.signed else false;
        switch (size) {
            1 => {
                try self.rex(true, reg, base);
                try self.bs(&.{ 0x0f, if (signed) 0xbe else 0xb6 });
                try self.memModrmBase(reg, base, disp);
            },
            2 => {
                try self.rex(true, reg, base);
                try self.bs(&.{ 0x0f, if (signed) 0xbf else 0xb7 });
                try self.memModrmBase(reg, base, disp);
            },
            4 => {
                if (signed) {
                    try self.rex(true, reg, base);
                    try self.b(0x63);
                    try self.memModrmBase(reg, base, disp);
                } else {
                    try self.b(0x40 | (@as(u8, @intCast(@backingInt(reg) >> 3)) << 2) | @as(u8, @intCast(@backingInt(base) >> 3)));
                    try self.b(0x8b);
                    try self.memModrmBase(reg, base, disp);
                }
            },
            else => try self.loadBaseDisp(reg, base, disp),
        }
    }
    /// Store low bytes of rax (canonical) to [rbp+disp] at ty's width.
    fn storeTypedDisp(self: *FuncGen, disp: i32, ty: sema.ScalarType) EmitError!void {
        const size = try self.emitter.sizeOf(ty);
        switch (size) {
            1 => {
                try self.b(0x88);
                try self.memModrm(.rax, disp);
            },
            2 => {
                try self.bs(&.{ 0x66, 0x89 });
                try self.memModrm(.rax, disp);
            },
            4 => {
                try self.b(0x89);
                try self.memModrm(.rax, disp);
            },
            else => try self.storeSlot(disp, .rax),
        }
    }
    /// Store low bytes of srcReg to [base+disp] at ty's width.
    fn storeTypedBase(self: *FuncGen, base: Reg, disp: i32, ty: sema.ScalarType, src: Reg) EmitError!void {
        const size = try self.emitter.sizeOf(ty);
        switch (size) {
            1 => {
                if (@backingInt(src) >= 8) try self.rexOnlyB(src);
                try self.b(0x88);
                try self.memModrmBase(src, base, disp);
            },
            2 => {
                try self.b(0x66);
                if (@backingInt(src) >= 8) try self.rexOnlyB(src);
                try self.b(0x89);
                try self.memModrmBase(src, base, disp);
            },
            4 => {
                if (@backingInt(src) >= 8) try self.rexOnlyB(src);
                try self.b(0x89);
                try self.memModrmBase(src, base, disp);
            },
            else => try self.storeBaseDisp(base, disp, src),
        }
    }
    fn scaleReg(self: *FuncGen, reg: Reg, scale: usize) EmitError!void {
        if (scale <= 1) return;
        if (std.math.isPowerOfTwo(scale)) {
            try self.rex(true, .rax, reg);
            try self.b(0xc1);
            try self.modrm(3, .rsp, reg.low()); // shl reg, k (/4 == rsp's code)
            try self.b(@as(u8, @intCast(@ctz(scale))));
            return;
        }
        // reg *= scale via rdx scratch: mov rdx, scale; imul reg, rdx
        try self.movRegImm(.rdx, scale);
        try self.rex(true, reg, .rdx);
        try self.bs(&.{ 0x0f, 0xaf });
        try self.modrm(3, reg, Reg.rdx.low());
    }
    fn zeroSlot(self: *FuncGen, value_id: ir.ValueId, ty: sema.ScalarType) EmitError!void {
        try self.leaSlot(.rdi, self.value_disp[value_id]);
        try self.xorZero(.rsi);
        try self.movRegImm(.rdx, try self.emitter.sizeOf(ty));
        try self.callPatch(.memset_call, 0);
    }
    fn copyToSlot(self: *FuncGen, dst_disp: i32, src_disp: i32, size: usize) EmitError!void {
        try self.leaSlot(.rdi, dst_disp);
        try self.leaSlot(.rsi, src_disp);
        try self.movRegImm(.rdx, size);
        try self.callPatch(.memcpy_call, 0);
    }
    fn copySlotFromPtrReg(self: *FuncGen, dst_id: ir.ValueId, src_reg: Reg, size: usize) EmitError!void {
        try self.leaSlot(.rdi, self.value_disp[dst_id]);
        try self.movRegReg(.rsi, src_reg);
        try self.movRegImm(.rdx, size);
        try self.callPatch(.memcpy_call, 0);
    }
    /// Store operand `value` (in its slot) to [rbp+disp] at ty.
    fn storeValueToDisp(self: *FuncGen, disp: i32, ty: sema.ScalarType, value: ir.ValueId) EmitError!void {
        if (isByPointer(ty)) {
            try self.copyToSlot(disp, self.value_disp[value], try self.emitter.sizeOf(ty));
        } else {
            try self.loadValue(.rax, value);
            try self.storeTypedDisp(disp, ty);
        }
    }
    /// Store operand `value` to [ptrReg] at ty. ptrReg must survive until the
    /// memcpy args are set (by-pointer path moves it into rdi first).
    fn storeValueToPtrReg(self: *FuncGen, ptr_reg: Reg, ty: sema.ScalarType, value: ir.ValueId) EmitError!void {
        if (isByPointer(ty)) {
            try self.movRegReg(.rdi, ptr_reg);
            try self.leaSlot(.rsi, self.value_disp[value]);
            try self.movRegImm(.rdx, try self.emitter.sizeOf(ty));
            try self.callPatch(.memcpy_call, 0);
        } else {
            try self.loadValue(.rcx, value);
            try self.storeTypedBase(ptr_reg, 0, ty, .rcx);
        }
    }
    /// Load from [rbp+disp] at ty into value slot id.
    fn loadFromDisp(self: *FuncGen, id: ir.ValueId, disp: i32, ty: sema.ScalarType) EmitError!void {
        if (isByPointer(ty)) {
            try self.copyToSlot(self.value_disp[id], disp, try self.emitter.sizeOf(ty));
        } else {
            try self.loadTypedDisp(.rax, disp, ty);
            try self.storeRax(id);
        }
    }
    /// Load from [ptrReg] at ty into value slot id.
    fn loadFromPtrReg(self: *FuncGen, id: ir.ValueId, ptr_reg: Reg, ty: sema.ScalarType) EmitError!void {
        if (isByPointer(ty)) {
            try self.copySlotFromPtrReg(id, ptr_reg, try self.emitter.sizeOf(ty));
        } else {
            try self.loadTypedBase(.rax, ptr_reg, 0, ty);
            try self.storeRax(id);
        }
    }
    fn scalarTypeOf(self: *const FuncGen, id: ir.ValueId) sema.ScalarType {
        return self.body.instructions[id].ty;
    }
    fn indexedElemType(self: *const FuncGen, base_ty: sema.ScalarType) EmitError!sema.ScalarType {
        const types = self.emitter.types;
        return switch (base_ty) {
            .string => .{ .integer = .u8 },
            .slice => |id| sema.fieldType(types, types.sliceElement(id) orelse return error.InvalidIr) orelse return error.UnsupportedIrOperation,
            .array => |id| blk: {
                const layout = types.array(id) orelse return error.InvalidIr;
                break :blk sema.fieldType(types, layout.ty.element) orelse return error.UnsupportedIrOperation;
            },
            .many_pointer => |id| blk: {
                const pointer = types.pointer(@backingInt(id)) orelse return error.InvalidIr;
                break :blk sema.fieldType(types, pointer.pointee) orelse return error.UnsupportedIrOperation;
            },
            .pointer => |id| blk: {
                const pointer = types.pointer(@backingInt(id)) orelse return error.InvalidIr;
                break :blk sema.fieldType(types, pointer.pointee) orelse return error.UnsupportedIrOperation;
            },
            else => return error.UnsupportedIrOperation,
        };
    }
    /// Load base pointer (string/slice header ptr, array slot addr, or pointer
    /// value) into rax.
    fn loadBasePtr(self: *FuncGen, base: ir.ValueId) EmitError!void {
        const base_ty = self.scalarTypeOf(base);
        switch (base_ty) {
            .string, .slice => try self.loadSlot(.rax, self.value_disp[base]),
            .array => try self.leaSlot(.rax, self.value_disp[base]),
            .many_pointer, .pointer => try self.loadValue(.rax, base),
            else => return error.UnsupportedIrOperation,
        }
    }
    /// Load length of string/slice/array into rcx.
    fn loadLength(self: *FuncGen, base: ir.ValueId) EmitError!void {
        const base_ty = self.scalarTypeOf(base);
        switch (base_ty) {
            .string, .slice => try self.loadSlot(.rcx, self.value_disp[base] + 8),
            .array => |id| {
                const layout = self.emitter.types.array(id) orelse return error.InvalidIr;
                try self.movRegImm(.rcx, layout.ty.len);
            },
            else => return error.UnsupportedIrOperation,
        }
    }
    fn boundsCheck(self: *FuncGen, base: ir.ValueId, subscript: ir.ValueId) EmitError!void {
        try self.loadValue(.rax, subscript);
        try self.loadLength(base);
        try self.cmpReg(.rax, .rcx);
        try self.trapCond(0x3, .bounds); // jae
    }
    /// rax = basePtr + subscript*elemSize (bounds checking is the caller's job).
    fn elemPtr(self: *FuncGen, base: ir.ValueId, subscript: ir.ValueId, elem_ty: sema.ScalarType) EmitError!void {
        try self.loadBasePtr(base);
        try self.loadValue(.rcx, subscript);
        try self.scaleReg(.rcx, try self.emitter.sizeOf(elem_ty));
        try self.regReg(0x01, .rax, .rcx);
    }

    fn cvtIntToDouble(self: *FuncGen, xmm: u4, reg: Reg) EmitError!void {
        try self.b(0xf2);
        try self.rexRaw(true, xmm, @backingInt(reg));
        try self.bs(&.{ 0x0f, 0x2a }); // CVTSI2SD (2D is a different instr)
        try self.modrm(3, @fromBackingInt(@intCast(xmm)), reg.low());
    }
    fn cvtDoubleToInt(self: *FuncGen, reg: Reg, xmm: u4) EmitError!void {
        try self.b(0xf2);
        try self.rexRaw(true, @backingInt(reg), xmm);
        try self.bs(&.{ 0x0f, 0x2c });
        try self.modrm(3, reg, @as(u3, @truncate(xmm)));
    }
    fn ucomi(self: *FuncGen, ty: sema.ScalarType, a: u4, breg: u4) EmitError!void {
        // UCOMISD is 66 0F 2F (not F2); UCOMISS is F3 0F 2F.
        // Encoding compares reg-field operand (a) against rm operand (breg).
        try self.b(if (ty == .float and ty.float == .f32) 0xf3 else 0x66);
        try self.rexRaw(false, a, breg);
        try self.bs(&.{ 0x0f, 0x2f });
        try self.modrm(3, @fromBackingInt(@intCast(a)), @as(u3, @truncate(breg)));
    }
    /// rax = u64(xmm) for a range-checked finite double in [0, 2^64).
    /// Below 2^63 the direct conversion is exact; at/above it the
    /// subtract-2^63 + sign-xor trick is exact (Sterbenz), and the naive
    /// trick alone would round small values to 0.
    fn cvtDoubleToU64(self: *FuncGen) EmitError!void {
        const slow_label = self.next_label;
        self.next_label += 1;
        const done_label = self.next_label;
        self.next_label += 1;
        try self.loadConstDouble(1, 9223372036854775808.0);
        try self.ucomi(.{ .float = .f64 }, 0, 1);
        try self.jccPatch(0x2, .label, slow_label); // jb x < 2^63: direct path below is actually the slow label name; invert: jb = direct
        // x >= 2^63: trick path.
        try self.xmmArith(0x5c, 0, 1, .{ .float = .f64 }); // subsd xmm0, xmm1
        try self.cvtDoubleToInt(.rax, 0);
        try self.movRegImm(.rcx, @bitCast(@as(i64, std.math.minInt(i64))));
        try self.regReg(0x31, .rax, .rcx);
        try self.jmpPatch(.label, done_label);
        try self.code.labels.put(self.emitter.allocator, slow_label, self.pos());
        try self.cvtDoubleToInt(.rax, 0);
        try self.code.labels.put(self.emitter.allocator, done_label, self.pos());
    }
    fn loadConstDouble(self: *FuncGen, xmm: u4, value: f64) EmitError!void {
        try self.movRegImm(.rcx, @bitCast(value));
        try self.movqToXmm(xmm, .rcx);
    }
    /// Float comparison into rax (0/1) with IEEE unordered handling:
    /// ordered ops are false on NaN; not_equal is true on NaN.
    fn floatCompare(self: *FuncGen, ty: sema.ScalarType, a: ir.ValueId, rhs: ir.ValueId, op: enum { less, greater, less_eq, greater_eq, equal, not_equal }) EmitError!void {
        try self.loadXmmSlot(0, self.value_disp[a], ty);
        try self.loadXmmSlot(1, self.value_disp[rhs], ty);
        try self.ucomi(ty, 0, 1);
        const false_label = self.next_label;
        self.next_label += 1;
        const end_label = self.next_label;
        self.next_label += 1;
        if (op == .not_equal) {
            const true_label = self.next_label;
            self.next_label += 1;
            try self.jccPatch(0xa, .label, true_label); // jp -> true
            try self.setccFromFlags(0x5); // setne
            try self.jmpPatch(.label, end_label);
            try self.code.labels.put(self.emitter.allocator, true_label, self.pos());
            try self.movRegImm(.rax, 1);
            try self.code.labels.put(self.emitter.allocator, end_label, self.pos());
        } else {
            try self.jccPatch(0xa, .label, false_label); // jp -> false
            const cc: u8 = switch (op) {
                .less => 0x2,
                .greater => 0x7,
                .less_eq => 0x6,
                .greater_eq => 0x3,
                .equal => 0x4,
                .not_equal => unreachable,
            };
            try self.setccFromFlags(cc);
            try self.jmpPatch(.label, end_label);
            try self.code.labels.put(self.emitter.allocator, false_label, self.pos());
            try self.bs(&.{ 0xb8, 0, 0, 0, 0 }); // mov eax, 0
            try self.code.labels.put(self.emitter.allocator, end_label, self.pos());
        }
    }

    fn emitInstruction(self: *FuncGen, id: ir.ValueId, instruction: ir.Instruction) EmitError!void {
        switch (instruction.operation) {
            .constant => |value| {
                try self.movRegImm(.rax, @bitCast(@as(i64, @truncate(value))));
                try self.storeRax(id);
            },
            .boolean => |value| {
                try self.movRegImm(.rax, if (value) 1 else 0);
                try self.storeRax(id);
            },
            .float => |value| {
                if (instruction.ty == .float and instruction.ty.float == .f32) {
                    const bits32: u32 = @bitCast(@as(f32, @floatCast(value)));
                    try self.movRegImm(.rax, @as(u64, bits32));
                } else {
                    try self.movRegImm(.rax, @bitCast(value));
                }
                try self.storeRax(id);
            },
            .parameter => {
                // Incoming registers were spilled in the prologue, so calls
                // made while materializing earlier by-pointer parameters
                // cannot clobber later ones.
                const index = self.param_counter;
                self.param_counter += 1;
                const spill = self.param_spill_disp[index + @intFromBool(self.sret_disp != null)];
                if (instruction.ty == .float) {
                    try self.loadXmmSlot(0, spill, instruction.ty);
                    try self.storeXmmSlot(self.value_disp[id], 0, instruction.ty);
                } else if (isByPointer(instruction.ty)) {
                    try self.loadSlot(.rcx, spill);
                    try self.callMemcpyFromReg(self.value_disp[id], .rcx, try self.emitter.sizeOf(instruction.ty));
                } else {
                    try self.loadSlot(.rax, spill);
                    try self.extendReg(.rax, instruction.ty);
                    try self.storeRax(id);
                }
            },
            .load_local => |local| {
                const local_ty = self.body.locals[local].ty;
                if (isByPointer(local_ty)) {
                    try self.copyToSlot(self.value_disp[id], self.local_disp[local], try self.emitter.sizeOf(local_ty));
                } else {
                    try self.loadSlot(.rax, self.local_disp[local]);
                    try self.storeRax(id);
                }
            },
            .store_local => |store| {
                const local_ty = self.body.locals[store.local].ty;
                if (isByPointer(local_ty)) {
                    try self.copyToSlot(self.local_disp[store.local], self.value_disp[store.value], try self.emitter.sizeOf(local_ty));
                } else {
                    try self.loadValue(.rax, store.value);
                    try self.storeSlot(self.local_disp[store.local], .rax);
                }
            },
            .add, .sub, .mul => |operands| {
                if (instruction.ty == .float) {
                    const opcode: u8 = switch (instruction.operation) {
                        .add => 0x58,
                        .sub => 0x5c,
                        else => 0x59,
                    };
                    try self.loadXmmSlot(0, self.value_disp[operands[0]], instruction.ty);
                    try self.loadXmmSlot(1, self.value_disp[operands[1]], instruction.ty);
                    try self.xmmArith(opcode, 0, 1, instruction.ty);
                    try self.storeXmmSlot(self.value_disp[id], 0, instruction.ty);
                    return;
                }
                const info = integerInfo(instruction.ty) orelse return error.UnsupportedIrOperation;
                try self.loadValue(.rax, operands[0]);
                try self.loadValue(.rcx, operands[1]);
                if (instruction.operation == .add or instruction.operation == .sub) {
                    const is_add = instruction.operation == .add;
                    if (info.signed) {
                        // 128-bit sign-extended arithmetic: high halves are
                        // the operand signs combined with carry/borrow.
                        // (Zero-extending here made every negative result
                        // fail the range check as a false overflow.)
                        try self.movRegReg(.rdx, .rax);
                        try self.rex(true, .rax, .rdx);
                        try self.bs(&.{ 0xc1, 0xfa, 63 }); // sar rdx, 63
                        try self.movRegReg(.r8, .rcx);
                        try self.rex(true, .rax, .r8);
                        try self.bs(&.{ 0xc1, 0xf8, 63 }); // sar r8, 63
                        try self.regReg(if (is_add) 0x01 else 0x29, .rax, .rcx);
                        // 0x11/0x19 are the r/m-destination forms (ADC/SBB
                        // r/m64, r64): regReg puts dst in r/m, src in reg.
                        // 0x13/0x1b would update r8 instead of rdx.
                        try self.regReg(if (is_add) 0x11 else 0x19, .rdx, .r8); // adc/sbb rdx, r8
                    } else {
                        try self.xorZero(.rdx);
                        try self.regReg(if (is_add) 0x01 else 0x29, .rax, .rcx);
                        try self.rex(true, .rax, .rdx);
                        try self.bs(&.{ 0x83, if (is_add) @as(u8, 0xd2) else 0xda, 0x00 }); // adc/sbb rdx, 0
                    }
                } else {
                    try self.rex(true, .rax, .rcx);
                    try self.bs(&.{ 0xf7, if (info.signed) 0xe9 else 0xe1 }); // imul rcx / mul rcx (modrm: reg5=/5 imul, reg4=/4 mul, rm=rcx: e9/e1)
                }
                try self.checkRange128(info);
                try self.storeRax(id);
            },
            .div, .mod => |operands| {
                if (instruction.ty == .float) {
                    if (instruction.operation != .div) return error.UnsupportedIrOperation;
                    try self.loadXmmSlot(0, self.value_disp[operands[0]], instruction.ty);
                    try self.loadXmmSlot(1, self.value_disp[operands[1]], instruction.ty);
                    try self.xmmArith(0x5e, 0, 1, instruction.ty);
                    try self.storeXmmSlot(self.value_disp[id], 0, instruction.ty);
                    return;
                }
                const info = integerInfo(instruction.ty) orelse return error.UnsupportedIrOperation;
                const is_div = instruction.operation == .div;
                try self.loadValue(.rax, operands[0]);
                try self.loadValue(.rcx, operands[1]);
                try self.testReg(.rcx);
                try self.trapCond(0x4, .div_zero); // je
                var done_label: u32 = 0;
                if (info.signed) {
                    // INT64_MIN / -1 would #DE: div traps overflow, mod yields 0.
                    const min_label = self.next_label;
                    self.next_label += 1;
                    done_label = self.next_label;
                    self.next_label += 1;
                    try self.movRegImm(.rdx, @bitCast(@as(i64, std.math.minInt(i64))));

                    try self.cmpReg(.rax, .rdx);
                    try self.jccPatch(0x5, .label, min_label); // jne do_div
                    try self.movRegImm(.rdx, @bitCast(@as(i64, -1)));
                    try self.cmpReg(.rcx, .rdx);
                    try self.jccPatch(0x5, .label, min_label);
                    if (is_div) {
                        try self.jmpPatch(.trap_stub, @backingInt(TrapKind.overflow));
                    } else {
                        try self.xorZero(.rax);
                        try self.jmpPatch(.label, done_label);
                    }
                    try self.code.labels.put(self.emitter.allocator, min_label, self.pos());
                    try self.movRegImm(.rdx, 0); // placeholder overwritten by cqo below
                    try self.bs(&.{ 0x48, 0x99 }); // cqo (sign-extend rax into rdx)
                    try self.rex(true, .rax, .rcx);
                    try self.bs(&.{ 0xf7, 0xf9 }); // idiv rcx
                    if (!is_div) try self.movRegReg(.rax, .rdx);
                    try self.jmpPatch(.label, done_label);
                    try self.code.labels.put(self.emitter.allocator, done_label, self.pos());
                } else {
                    try self.xorZero(.rdx);
                    try self.rex(true, .rax, .rcx);
                    try self.bs(&.{ 0xf7, 0xf1 }); // div rcx
                    if (!is_div) try self.movRegReg(.rax, .rdx);
                }
                if (is_div) try self.checkRange64(info);
                try self.storeRax(id);
            },
            .negate => |operand| {
                if (instruction.ty == .float) {
                    try self.loadSlot(.rax, self.value_disp[operand]);
                    try self.movRegImm(.rcx, if (instruction.ty.float == .f32) 0x8000_0000 else @bitCast(@as(i64, std.math.minInt(i64))));
                    try self.regReg(0x31, .rax, .rcx);
                    try self.storeRax(id);
                    return;
                }
                const info = integerInfo(instruction.ty) orelse return error.UnsupportedIrOperation;
                try self.loadValue(.rax, operand);
                try self.movRegReg(.rdx, .rax);
                try self.rex(true, .rax, .rdx);
                try self.bs(&.{ 0xc1, 0xfa, 63 }); // sar rdx, 63
                try self.rex(true, .rax, .rax);
                try self.bs(&.{ 0xf7, 0xd8 }); // neg rax
                try self.rex(true, .rax, .rdx);
                try self.bs(&.{ 0x83, 0xd2, 0x00 }); // adc rdx, 0 (128-bit negate)
                try self.checkRange128(info);
                try self.storeRax(id);
            },
            .bit_and, .bit_or, .bit_xor => |operands| {
                const info = integerInfo(instruction.ty) orelse return error.UnsupportedIrOperation;
                try self.loadValue(.rax, operands[0]);
                try self.loadValue(.rcx, operands[1]);
                try self.regReg(switch (instruction.operation) {
                    .bit_and => 0x21,
                    .bit_or => 0x09,
                    .bit_xor => 0x31,
                    else => unreachable,
                }, .rax, .rcx);
                try self.checkRange64(info);
                try self.extendReg(.rax, instruction.ty);
                try self.storeRax(id);
            },
            .shift_left, .shift_right => |operands| {
                const info = integerInfo(instruction.ty) orelse return error.UnsupportedIrOperation;
                try self.loadValue(.rax, operands[0]);
                try self.loadValue(.rcx, operands[1]);
                // Shift counts are checked (< bit width); hardware masks.
                try self.movRegImm(.rdx, info.bits);
                try self.cmpReg(.rcx, .rdx);
                try self.trapCond(0x3, .overflow); // jae count >= bits
                const opcode: u8 = switch (instruction.operation) {
                    .shift_left => 0xe0, // shl rax, cl (D3 /4)
                    .shift_right => if (info.signed) @as(u8, 0xf8) else 0xe8, // sar /7, shr /5
                    else => unreachable,
                };
                if (instruction.operation == .shift_left) {
                    // Back-shift check: bits lost off the top cannot be
                    // recovered by shifting the result back, unlike the
                    // in-range cases checkRange64 catches below.
                    try self.movRegReg(.r9, .rax); // original
                    try self.bs(&.{ 0x48, 0xd3, opcode });
                    try self.movRegReg(.r10, .rax); // shifted result
                    try self.bs(&.{ 0x48, 0xd3, if (info.signed) @as(u8, 0xf8) else 0xe8 }); // back-shift rax by cl
                    try self.cmpReg(.rax, .r9);
                    try self.trapCond(0x5, .overflow); // jne lost bits
                    try self.movRegReg(.rax, .r10);
                } else {
                    try self.bs(&.{ 0x48, 0xd3, opcode });
                }
                try self.checkRange64(info);
                try self.extendReg(.rax, instruction.ty);
                try self.storeRax(id);
            },
            .bit_not => |operand| {
                try self.loadValue(.rax, operand);
                try self.rex(true, .rax, .rax);
                try self.bs(&.{ 0xf7, 0xd0 }); // not rax
                try self.extendReg(.rax, instruction.ty);
                try self.storeRax(id);
            },
            .wrapping_add, .wrapping_sub, .wrapping_mul => |operands| {
                // Hardware arithmetic wraps naturally; canonicalize width
                // afterwards without a range trap.
                try self.loadValue(.rax, operands[0]);
                try self.loadValue(.rcx, operands[1]);
                switch (instruction.operation) {
                    .wrapping_add => try self.regReg(0x01, .rax, .rcx),
                    .wrapping_sub => try self.regReg(0x29, .rax, .rcx),
                    .wrapping_mul => {
                        // IMUL r64, r/m64 (0F AF): destination is the reg
                        // field (rax), source is r/m (rcx) — opposite of
                        // regReg's dst-in-rm convention for ALU ops.
                        try self.rex(true, .rax, .rcx);
                        try self.bs(&.{ 0x0f, 0xaf }); // imul rax, rcx
                        try self.modrm(3, .rax, Reg.rcx.low());
                    },
                    else => unreachable,
                }
                try self.extendReg(.rax, instruction.ty);
                try self.storeRax(id);
            },
            .logical_not => |operand| {
                try self.loadValue(.rax, operand);
                try self.testReg(.rax);
                try self.setccFromFlags(0x4); // sete
                try self.storeRax(id);
            },
            .less_than, .greater_than, .less_or_equal, .greater_or_equal => |operands| {
                if (self.scalarTypeOf(operands[0]) == .float) {
                    try self.floatCompare(self.scalarTypeOf(operands[0]), operands[0], operands[1], switch (instruction.operation) {
                        .less_than => .less,
                        .greater_than => .greater,
                        .less_or_equal => .less_eq,
                        else => .greater_eq,
                    });
                    try self.storeRax(id);
                    return;
                }
                const info = integerInfo(self.body.instructions[operands[0]].ty) orelse return error.UnsupportedIrOperation;
                try self.loadValue(.rax, operands[0]);
                try self.loadValue(.rcx, operands[1]);
                try self.cmpReg(.rax, .rcx);
                const cc: u8 = switch (instruction.operation) {
                    .less_than => if (info.signed) 0xc else 0x2,
                    .greater_than => if (info.signed) 0xf else 0x7,
                    .less_or_equal => if (info.signed) 0xe else 0x6,
                    else => if (info.signed) 0xd else 0x3,
                };
                try self.setccFromFlags(cc);
                try self.storeRax(id);
            },
            .equal, .not_equal => |operands| {
                const a_ty = self.scalarTypeOf(operands[0]);
                if (a_ty == .string) {
                    const false_label = self.next_label;
                    self.next_label += 1;
                    const store_label = self.next_label;
                    self.next_label += 1;
                    try self.loadSlot(.rdx, self.value_disp[operands[0]] + 8);
                    try self.loadSlot(.rcx, self.value_disp[operands[1]] + 8);
                    try self.cmpReg(.rdx, .rcx);
                    try self.jccPatch(0x5, .label, false_label); // jne len mismatch
                    try self.loadSlot(.rdi, self.value_disp[operands[0]]);
                    try self.loadSlot(.rsi, self.value_disp[operands[1]]);
                    try self.callPatch(.memcmp_call, 0);
                    try self.testReg(.rax);
                    try self.jccPatch(0x5, .label, false_label); // jne bytes differ
                    try self.movRegImm(.rax, 1);
                    try self.jmpPatch(.label, store_label);
                    try self.code.labels.put(self.emitter.allocator, false_label, self.pos());
                    try self.xorZero(.rax);
                    try self.code.labels.put(self.emitter.allocator, store_label, self.pos());
                    if (instruction.operation == .not_equal) {
                        try self.movRegImm(.rcx, 1);
                        try self.regReg(0x31, .rax, .rcx);
                    }
                    try self.storeRax(id);
                } else if (a_ty == .float) {
                    try self.floatCompare(a_ty, operands[0], operands[1], if (instruction.operation == .equal) .equal else .not_equal);
                    try self.storeRax(id);
                } else if (isScalarSubset(a_ty)) {
                    try self.loadValue(.rax, operands[0]);
                    try self.loadValue(.rcx, operands[1]);
                    try self.cmpReg(.rax, .rcx);
                    try self.setccFromFlags(if (instruction.operation == .equal) 0x4 else 0x5);
                    try self.storeRax(id);
                } else return error.UnsupportedIrOperation;
            },
            .numeric_cast => |operand| {
                const src_ty = self.scalarTypeOf(operand);
                if (instruction.ty == .float) {
                    const dst_kind = instruction.ty.float;
                    if (src_ty == .float) {
                        if (src_ty.float == dst_kind) {
                            try self.loadXmmSlot(0, self.value_disp[operand], src_ty);
                        } else if (dst_kind == .f64) {
                            // f32 -> f64: cvtss2sd xmm0, xmm0
                            try self.loadXmmSlot(0, self.value_disp[operand], src_ty);
                            try self.bs(&.{ 0xf3, 0x0f, 0x5a, 0xc0 });
                        } else {
                            // f64 -> f32: trap when a finite source becomes infinite
                            // (inf/NaN sources pass through, as in the interpreter).
                            const skip_label = self.next_label;
                            self.next_label += 1;
                            try self.loadSlot(.rax, self.value_disp[operand]);
                            try self.movRegReg(.rcx, .rax);
                            try self.rex(true, .rax, .rcx);
                            try self.bs(&.{ 0x48, 0xc1, 0xe9, 52 }); // shr rcx, 52 (exp bits incl sign in low)
                            try self.movRegImm(.rdx, 0x7ff);
                            try self.cmpReg(.rcx, .rdx);
                            try self.jccPatch(0x4, .label, skip_label); // je inf/nan: skip trap
                            try self.loadSlot(.rax, self.value_disp[operand]);
                            try self.rex(true, .rax, .rcx);
                            try self.bs(&.{ 0x48, 0x25, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x7f }); // and rax, abs mask
                            try self.movRegImm(.rdx, @bitCast(@as(f64, 3.4028234663852886e38)));
                            try self.cmpReg(.rax, .rdx);
                            try self.trapCond(0x7, .overflow); // ja finite-too-large
                            try self.code.labels.put(self.emitter.allocator, skip_label, self.pos());
                            try self.loadXmmSlot(0, self.value_disp[operand], src_ty);
                            try self.bs(&.{ 0xf2, 0x0f, 0x5a, 0xc0 }); // cvtsd2ss xmm0, xmm0
                        }
                        try self.storeXmmSlot(self.value_disp[id], 0, instruction.ty);
                        return;
                    }
                    const src = integerInfo(src_ty) orelse return error.UnsupportedIrOperation;
                    try self.loadValue(.rax, operand);
                    if (src.signed or src.bits < 64) {
                        try self.cvtIntToDouble(0, .rax);
                    } else {
                        // u64: negative-looking values adjust by 2^64.
                        const signed_label = self.next_label;
                        self.next_label += 1;
                        const done_label = self.next_label;
                        self.next_label += 1;
                        try self.testReg(.rax);
                        try self.jccPatch(0xd, .label, signed_label); // jns
                        try self.cvtIntToDouble(0, .rax);
                        try self.loadConstDouble(1, 18446744073709551616.0);
                        try self.xmmArith(0x58, 0, 1, .{ .float = .f64 });
                        try self.jmpPatch(.label, done_label);
                        try self.code.labels.put(self.emitter.allocator, signed_label, self.pos());
                        try self.cvtIntToDouble(0, .rax);
                        try self.code.labels.put(self.emitter.allocator, done_label, self.pos());
                    }
                    if (dst_kind == .f32) try self.bs(&.{ 0xf2, 0x0f, 0x5a, 0xc0 }); // cvtsd2ss
                    try self.storeXmmSlot(self.value_disp[id], 0, instruction.ty);
                    return;
                }
                const dst = integerInfo(instruction.ty) orelse return error.UnsupportedIrOperation;
                if (src_ty == .float) {
                    // Widen to double, range-check in double, then convert.
                    if (src_ty.float == .f32) {
                        try self.loadXmmSlot(0, self.value_disp[operand], src_ty);
                        try self.bs(&.{ 0xf3, 0x0f, 0x5a, 0xc0 }); // cvtss2sd xmm0, xmm0
                    } else {
                        try self.loadXmmSlot(0, self.value_disp[operand], src_ty);
                    }
                    const lo_excl: f64 = if (dst.signed) -std.math.pow(f64, 2, @floatFromInt(@as(i32, @intCast(dst.bits - 1)))) - 1 else -1;
                    const hi_excl: f64 = std.math.pow(f64, 2, @floatFromInt(@as(i32, @intCast(if (dst.signed) dst.bits - 1 else dst.bits))));
                    try self.loadConstDouble(1, lo_excl);
                    try self.ucomi(.{ .float = .f64 }, 0, 1);
                    try self.trapCond(0xa, .overflow); // jp unordered
                    try self.trapCond(0x6, .overflow); // jbe <= lo_excl
                    try self.loadConstDouble(1, hi_excl);
                    try self.ucomi(.{ .float = .f64 }, 0, 1);
                    try self.trapCond(0xa, .overflow); // jp
                    try self.trapCond(0x3, .overflow); // jae >= hi_excl
                    if (dst.signed) {
                        try self.cvtDoubleToInt(.rax, 0);
                    } else {
                        try self.cvtDoubleToU64();
                    }
                    try self.extendReg(.rax, instruction.ty);
                    try self.storeRax(id);
                    return;
                }
                try self.loadValue(.rax, operand);
                // Checked casts: a negative signed source never fits an
                // unsigned destination (the interpreter traps here too;
                // checkRange64 alone would wrap it silently).
                if (!dst.signed) {
                    const src_info = integerInfo(src_ty) orelse return error.UnsupportedIrOperation;
                    if (src_info.signed) {
                        try self.testReg(.rax);
                        try self.trapCond(0x8, .overflow); // js negative -> unsigned
                    }
                }
                try self.checkRange64(dst);
                try self.extendReg(.rax, instruction.ty);
                try self.storeRax(id);
            },
            .call => |call| {
                const emitter = self.emitter;
                const args = self.body.operands[call.arguments.start..][0..call.arguments.count];
                const entry_index = emitter.entryIndex(call.declaration) orelse return error.InvalidIr;
                const entry = emitter.module.procedures[entry_index];
                const sig = try emitter.signatureFor(entry);
                if (sig.count != args.len) return error.InvalidIr;
                const sret = if (sig.result) |ty| isByPointer(ty) else false;
                // Assign SysV registers: integer-class and xmm counters are
                // independent; sret consumes the first integer register.
                var int_assign: [6]usize = @splat(0);
                var xmm_assign: [6]u4 = @splat(0);
                {
                    var next_int: usize = @intFromBool(sret);
                    var next_xmm: u4 = 0;
                    for (sig.params[0..sig.count], 0..) |param_ty, i| {
                        if (param_ty == .float) {
                            xmm_assign[i] = next_xmm;
                            next_xmm += 1;
                        } else {
                            int_assign[i] = next_int;
                            next_int += 1;
                        }
                    }
                    if (next_int > arg_regs.len or next_xmm > 8) return error.UnsupportedIrOperation;
                }
                if (sret) {
                    // The result value's own slot is the sret destination.
                    try self.leaSlot(arg_regs[0], self.value_disp[id]);
                }
                var i: usize = args.len;
                while (i > 0) {
                    i -= 1;
                    const param_ty = sig.params[i];
                    if (param_ty == .float) {
                        try self.loadXmmSlot(xmm_assign[i], self.value_disp[args[i]], param_ty);
                    } else if (isByPointer(param_ty)) {
                        try self.leaSlot(arg_regs[int_assign[i]], self.value_disp[args[i]]);
                    } else {
                        try self.loadValue(arg_regs[int_assign[i]], args[i]);
                    }
                }
                // Defined-natively externals (read_text etc.) are appended as
                // helper functions; route to them by spelling.
                const spelling = emitter.module.program.forest.spelling(entry.declaration);
                if (emitter.nativeExtIndex(spelling)) |helper_index| {
                    try self.callPatch(.func_call, @intCast(helper_index));
                } else if (entry.body != null) {
                    try self.callPatch(.func_call, @intCast(emitter.body_ordinals[entry_index].?));
                } else {
                    try self.b(0xe8);
                    const at = self.pos();
                    try self.imm32(0);
                    try self.code.patches.append(emitter.allocator, .{ .pos = at, .kind = .func_call, .target = @intCast(entry_index + FuncGen.extern_bias) });
                }
                if (instruction.ty == .float) {
                    try self.storeXmmSlot(self.value_disp[id], 0, instruction.ty);
                } else if (!sret and instruction.ty != .unit) try self.storeRax(id);
            },
            .string => |range| {
                const bytes = self.body.string_bytes[range.start..][0..range.count];
                const offset = blk: {
                    const rodata = self.rodata;
                    const off: u32 = @intCast(rodata.items.len);
                    try rodata.appendSlice(self.emitter.allocator, bytes);
                    break :blk off;
                };
                try self.leaRodata(.rax, offset);
                try self.storeSlot(self.value_disp[id], .rax);
                try self.movRegImm(.rax, range.count);
                try self.storeSlot(self.value_disp[id] + 8, .rax);
            },
            .record => |record| {
                try self.zeroSlot(id, instruction.ty);
                const descriptor = self.emitter.types.record(record.type_id) orelse return error.InvalidIr;
                const fields = self.body.operands[record.fields.start..][0..record.fields.count];
                for (fields, descriptor.fields) |operand, field| {
                    const field_ty = sema.fieldType(self.emitter.types, field.type_id) orelse return error.UnsupportedIrOperation;
                    try self.storeValueToDisp(self.value_disp[id] + @as(i32, @intCast(field.offset)), field_ty, operand);
                }
            },
            .array => |range| {
                try self.zeroSlot(id, instruction.ty);
                const elem_ty = try self.indexedElemType(instruction.ty);
                const elem_size = try self.emitter.sizeOf(elem_ty);
                const elements = self.body.operands[range.start..][0..range.count];
                for (elements, 0..) |operand, index| {
                    try self.storeValueToDisp(self.value_disp[id] + @as(i32, @intCast(index * elem_size)), elem_ty, operand);
                }
            },
            .enumeration => |enumeration| {
                try self.zeroSlot(id, instruction.ty);
                const layout = self.emitter.types.enumeration(enumeration.type_id) orelse return error.InvalidIr;
                const tag_ty = sema.fieldType(self.emitter.types, layout.tag_type) orelse return error.UnsupportedIrOperation;
                try self.movRegImm(.rax, enumeration.variant);
                try self.storeTypedDisp(self.value_disp[id], tag_ty);
                const variant = layout.variants[enumeration.variant];
                const payload = self.body.operands[enumeration.payload.start..][0..enumeration.payload.count];
                for (payload, variant.fields) |operand, field| {
                    const field_ty = sema.fieldType(self.emitter.types, field.type_id) orelse return error.UnsupportedIrOperation;
                    try self.storeValueToDisp(self.value_disp[id] + @as(i32, @intCast(layout.payload_offset + field.offset)), field_ty, operand);
                }
            },
            .variant_is => |variant| {
                const layout = self.emitter.types.enumeration(self.scalarTypeOf(variant.value).enumeration) orelse return error.InvalidIr;
                const tag_ty = sema.fieldType(self.emitter.types, layout.tag_type) orelse return error.UnsupportedIrOperation;
                try self.loadTypedDisp(.rax, self.value_disp[variant.value], tag_ty);
                try self.movRegImm(.rcx, variant.variant);
                try self.cmpReg(.rax, .rcx);
                try self.setccFromFlags(0x4);
                try self.storeRax(id);
            },
            .enum_payload => |payload| {
                const layout = self.emitter.types.enumeration(self.scalarTypeOf(payload.value).enumeration) orelse return error.InvalidIr;
                const tag_ty = sema.fieldType(self.emitter.types, layout.tag_type) orelse return error.UnsupportedIrOperation;
                // rax := address of the matching variant's field, selected by tag.
                try self.loadTypedDisp(.r8, self.value_disp[payload.value], tag_ty);
                try self.leaSlot(.rax, self.value_disp[payload.value] + @as(i32, @intCast(layout.payload_offset)));
                for (layout.variants, 0..) |variant, variant_index| {
                    if (payload.index >= variant.fields.len) continue;
                    const skip_label = self.next_label;
                    self.next_label += 1;
                    try self.movRegImm(.rcx, variant_index);
                    try self.cmpReg(.r8, .rcx);
                    try self.jccPatch(0x5, .label, skip_label); // jne next
                    try self.leaSlot(.rax, self.value_disp[payload.value] + @as(i32, @intCast(layout.payload_offset + variant.fields[payload.index].offset)));
                    try self.code.labels.put(self.emitter.allocator, skip_label, self.pos());
                }
                try self.loadFromPtrReg(id, .rax, instruction.ty);
            },
            .field => |access| {
                const base_ty = self.scalarTypeOf(access.base);
                if (base_ty != .record) return error.UnsupportedIrOperation;
                const descriptor = self.emitter.types.record(base_ty.record) orelse return error.InvalidIr;
                try self.loadFromDisp(id, self.value_disp[access.base] + @as(i32, @intCast(descriptor.fields[access.index].offset)), instruction.ty);
            },
            .field_update => |update| {
                const base_ty = self.scalarTypeOf(update.base);
                if (base_ty != .record) return error.UnsupportedIrOperation;
                const descriptor = self.emitter.types.record(base_ty.record) orelse return error.InvalidIr;
                try self.copyToSlot(self.value_disp[id], self.value_disp[update.base], try self.emitter.sizeOf(base_ty));
                const field_ty = sema.fieldType(self.emitter.types, descriptor.fields[update.index].type_id) orelse return error.UnsupportedIrOperation;
                try self.storeValueToDisp(self.value_disp[id] + @as(i32, @intCast(descriptor.fields[update.index].offset)), field_ty, update.value);
            },
            .length => |operand| {
                try self.loadLength(operand);
                try self.movRegReg(.rax, .rcx);
                try self.storeRax(id);
            },
            .index => |access| {
                const base_ty = self.scalarTypeOf(access.base);
                const elem_ty = try self.indexedElemType(base_ty);
                if (base_ty == .slice or base_ty == .array or base_ty == .string) {
                    try self.boundsCheck(access.base, access.subscript);
                }
                try self.elemPtr(access.base, access.subscript, elem_ty);
                try self.loadFromPtrReg(id, .rax, elem_ty);
            },
            .subslice => |slice| {
                const base_ty = self.scalarTypeOf(slice.base);
                const elem_ty = try self.indexedElemType(base_ty);
                try self.loadValue(.rax, slice.begin);
                try self.loadValue(.rcx, slice.end);
                try self.cmpReg(.rax, .rcx);
                try self.trapCond(0x7, .bounds); // ja begin>end
                // Save in r10/r8: elemPtr's scaleReg clobbers rdx/rcx/rax.
                try self.loadValue(.r10, slice.begin);
                try self.loadValue(.r8, slice.end);
                try self.loadLength(slice.base); // rcx = len
                try self.cmpReg(.r8, .rcx);
                try self.trapCond(0x7, .bounds); // ja end>len
                try self.elemPtr(slice.base, slice.begin, elem_ty);
                try self.storeSlot(self.value_disp[id], .rax);
                try self.movRegReg(.rax, .r8);
                try self.regReg(0x29, .rax, .r10); // len = end - begin
                try self.storeSlot(self.value_disp[id] + 8, .rax);
            },
            .fill_slice => |fill| {
                const elem_ty = try self.indexedElemType(instruction.ty);
                const elem_size = try self.emitter.sizeOf(elem_ty);
                try self.loadValue(.rax, fill.count);
                try self.scaleReg(.rax, elem_size);
                try self.movRegReg(.rdi, .rax);
                try self.movRegImm(.rsi, try self.emitter.alignOf(elem_ty));
                try self.callPatch(.arena_alloc_call, 0);
                try self.storeSlot(self.value_disp[id], .rax);
                // ko_fill(dst, initial_slot, count, elem_size)
                try self.movRegReg(.rdi, .rax);
                try self.leaSlot(.rsi, self.value_disp[fill.initial]);
                try self.loadValue(.rdx, fill.count);
                try self.movRegImm(.rcx, elem_size);
                try self.callPatch(.fill_call, 0);
                try self.loadValue(.rax, fill.count);
                try self.storeSlot(self.value_disp[id] + 8, .rax);
            },
            .raw_data => |operand| {
                try self.loadSlot(.rax, self.value_disp[operand]);
                try self.storeRax(id);
            },
            .slice_from_parts => |view| {
                try self.loadValue(.rax, view.pointer);
                try self.storeSlot(self.value_disp[id], .rax);
                try self.loadValue(.rax, view.count);
                try self.storeSlot(self.value_disp[id] + 8, .rax);
            },
            .array_view => |local| {
                const local_ty = self.body.locals[local].ty;
                const layout = self.emitter.types.array(local_ty.array) orelse return error.InvalidIr;
                try self.leaSlot(.rax, self.local_disp[local]);
                try self.storeSlot(self.value_disp[id], .rax);
                try self.movRegImm(.rax, layout.ty.len);
                try self.storeSlot(self.value_disp[id] + 8, .rax);
            },
            .address_of => |local| {
                try self.leaSlot(.rax, self.local_disp[local]);
                try self.storeRax(id);
            },
            .address_field => |address| {
                var cur_ty = self.body.locals[address.local].ty;
                var total: i32 = 0;
                for (self.body.field_paths[address.fields.start..][0..address.fields.count]) |field_index| {
                    if (cur_ty != .record) return error.UnsupportedIrOperation;
                    const descriptor = self.emitter.types.record(cur_ty.record) orelse return error.InvalidIr;
                    total += @intCast(descriptor.fields[field_index].offset);
                    cur_ty = sema.fieldType(self.emitter.types, descriptor.fields[field_index].type_id) orelse return error.UnsupportedIrOperation;
                }
                try self.leaSlot(.rax, self.local_disp[address.local] + total);
                try self.storeRax(id);
            },
            .address_index => |access| {
                const base_ty = self.scalarTypeOf(access.base);
                const elem_ty = try self.indexedElemType(base_ty);
                if (base_ty == .slice or base_ty == .array) {
                    try self.boundsCheck(access.base, access.subscript);
                }
                try self.elemPtr(access.base, access.subscript, elem_ty);
                try self.storeRax(id);
            },
            .dereference => |operand| {
                try self.loadValue(.rax, operand);
                try self.loadFromPtrReg(id, .rax, instruction.ty);
            },
            .check_pointer_write => |operand| {
                try self.loadValue(.rax, operand);
                try self.testReg(.rax);
                try self.trapCond(0x4, .bounds); // je null
                try self.storeRax(id);
            },
            .store_pointer => |store| {
                try self.loadValue(.rax, store.pointer);
                try self.storeValueToPtrReg(.rax, self.scalarTypeOf(store.value), store.value);
            },
            .check_index_write => |access| {
                const base_ty = self.scalarTypeOf(access.base);
                if (base_ty == .slice or base_ty == .array or base_ty == .string) {
                    try self.boundsCheck(access.base, access.subscript);
                }
                try self.copyToSlot(self.value_disp[id], self.value_disp[access.base], try self.emitter.sizeOf(base_ty));
            },
            .store_index => |store| {
                const base_ty = self.scalarTypeOf(store.base);
                const elem_ty = try self.indexedElemType(base_ty);
                if (base_ty == .slice or base_ty == .array) {
                    try self.boundsCheck(store.base, store.subscript);
                }
                try self.elemPtr(store.base, store.subscript, elem_ty);
                try self.storeValueToPtrReg(.rax, elem_ty, store.value);
            },
            .array_update => |update| {
                const base_ty = self.scalarTypeOf(update.base);
                const elem_ty = try self.indexedElemType(base_ty);
                try self.elemPtr(update.base, update.subscript, elem_ty);
                try self.storeValueToPtrReg(.rax, elem_ty, update.value);
            },
            .failure => |operand| {
                try self.zeroSlot(id, instruction.ty);
                const layout = try self.emitter.wrapperLayout(instruction.ty);
                try self.copyToSlot(self.value_disp[id] + @as(i32, @intCast(layout.payload_offset)), self.value_disp[operand], 16);
            },
            .absent => {
                try self.zeroSlot(id, instruction.ty);
            },
            .present, .success => |operand| {
                try self.zeroSlot(id, instruction.ty);
                try self.movRegImm(.rax, 1);
                try self.storeTypedDisp(self.value_disp[id], .{ .integer = .u8 });
                const layout = try self.emitter.wrapperLayout(instruction.ty);
                const payload_ty = wrapperPayloadType(instruction.ty) orelse return error.UnsupportedIrOperation;
                try self.copyToSlot(self.value_disp[id] + @as(i32, @intCast(layout.payload_offset)), self.value_disp[operand], try self.emitter.sizeOf(payload_ty));
            },
            .try_value => |operand| {
                const payload_ty = wrapperPayloadType(self.scalarTypeOf(operand)) orelse return error.UnsupportedIrOperation;
                const layout = try self.emitter.wrapperLayout(self.scalarTypeOf(operand));
                const src_disp = self.value_disp[operand] + @as(i32, @intCast(layout.payload_offset));
                if (isByPointer(payload_ty)) {
                    try self.copyToSlot(self.value_disp[id], src_disp, try self.emitter.sizeOf(payload_ty));
                } else {
                    try self.loadTypedDisp(.rax, src_disp, payload_ty);
                    try self.storeRax(id);
                }
            },
            .is_failure => |operand| {
                try self.loadTypedDisp(.rax, self.value_disp[operand], .{ .integer = .u8 });
                try self.testReg(.rax);
                try self.setccFromFlags(0x4);
                try self.storeRax(id);
            },
            .is_present => |operand| {
                try self.loadTypedDisp(.rax, self.value_disp[operand], .{ .integer = .u8 });
                try self.testReg(.rax);
                try self.setccFromFlags(0x5);
                try self.storeRax(id);
            },
            .unwrap_optional, .unwrap_success => |operand| {
                const payload_ty = wrapperPayloadType(self.scalarTypeOf(operand)) orelse return error.UnsupportedIrOperation;
                const layout = try self.emitter.wrapperLayout(self.scalarTypeOf(operand));
                const src_disp = self.value_disp[operand] + @as(i32, @intCast(layout.payload_offset));
                if (isByPointer(payload_ty)) {
                    try self.copyToSlot(self.value_disp[id], src_disp, try self.emitter.sizeOf(payload_ty));
                } else {
                    try self.loadTypedDisp(.rax, src_disp, payload_ty);
                    try self.storeRax(id);
                }
            },
            .trim => |operand| {
                try self.loadSlot(.rdi, self.value_disp[operand]);
                try self.loadSlot(.rsi, self.value_disp[operand] + 8);
                try self.callPatch(.trim_call, 0);
                try self.storeSlot(self.value_disp[id], .rax);
                try self.storeSlot(self.value_disp[id] + 8, .rdx);
            },
            .lowercase => |operand| {
                try self.loadSlot(.rdi, self.value_disp[operand]);
                try self.loadSlot(.rsi, self.value_disp[operand] + 8);
                try self.callPatch(.lowercase_call, 0);
                try self.storeSlot(self.value_disp[id], .rax);
                try self.loadSlot(.rax, self.value_disp[operand] + 8);
                try self.storeSlot(self.value_disp[id] + 8, .rax);
            },
            .bytes_to_string => |operand| {
                try self.loadSlot(.rax, self.value_disp[operand]);
                try self.storeSlot(self.value_disp[id], .rax);
                try self.loadSlot(.rax, self.value_disp[operand] + 8);
                try self.storeSlot(self.value_disp[id] + 8, .rax);
            },
            else => return error.UnsupportedIrOperation,
        }
    }

    const extern_bias = 0x8000_0000;

    fn emitTerminator(self: *FuncGen, terminator: ir.Procedure.Terminator) EmitError!void {
        switch (terminator.operation) {
            .return_value => |value| {
                if (self.body.result_type != null and self.body.result_type.? == .float) {
                    try self.loadXmmSlot(0, self.value_disp[value], self.body.result_type.?);
                } else if (self.sret_disp) |disp| {
                    const size = try self.emitter.sizeOf(self.body.result_type.?);
                    try self.loadSlot(.rcx, disp);
                    try self.callMemcpySlots(.rcx, self.value_disp[value], size);
                } else {
                    try self.loadValue(.rax, value);
                    if (self.body.result_type) |ty| try self.extendReg(.rax, ty);
                }
                try self.bs(&.{ 0xc9, 0xc3 }); // leave; ret
            },
            .return_void => {
                try self.bs(&.{ 0xc9, 0xc3 });
            },
            .invalid_path => {
                try self.jmpPatch(.trap_stub, @backingInt(TrapKind.invalid_path));
            },
            .jump => |target| {
                try self.jmpPatch(.block, target);
            },
            .branch => |branch| {
                try self.loadValue(.rax, branch.condition);
                try self.testReg(.rax);
                try self.jccPatch(0x5, .block, branch.then_block); // jne
                try self.jmpPatch(.block, branch.else_block);
            },
        }
    }

    fn generate(self: *FuncGen) EmitError!void {
        const allocator = self.emitter.allocator;
        const frame_size: u32 = @intCast((@as(usize, @intCast(self.frame_total)) + 15) & ~@as(usize, 15));
        try self.b(0x55); // push rbp
        try self.bs(&.{ 0x48, 0x89, 0xe5 }); // mov rbp, rsp
        if (frame_size != 0) {
            try self.bs(&.{ 0x48, 0x81, 0xec });
            try self.imm32(@intCast(frame_size));
        }
        // Spill incoming argument registers before any instruction can call.
        // Integer-class and xmm-class counters advance independently (SysV);
        // spill slot index is by parameter ordinal (sret occupies slot 0).
        {
            var int_reg: usize = @intFromBool(self.sret_disp != null);
            var xmm_reg: u4 = 0;
            var ordinal: usize = 0;
            if (self.sret_disp) |disp| try self.storeSlot(disp, arg_regs[0]);
            for (self.body.instructions) |instruction| {
                if (instruction.operation != .parameter) continue;
                const spill = self.param_spill_disp[ordinal + @intFromBool(self.sret_disp != null)];
                if (instruction.ty == .float) {
                    try self.storeXmmSlot(spill, xmm_reg, instruction.ty);
                    xmm_reg += 1;
                } else {
                    try self.storeSlot(spill, arg_regs[int_reg]);
                    int_reg += 1;
                }
                ordinal += 1;
            }
        }
        for (self.body.blocks) |block| {
            try self.block_pos.put(allocator, @intCast(self.block_pos.count()), self.pos());
            // Block ids are positional in emission order; record by index:
            const block_id: u32 = @intCast(self.block_pos.count() - 1);
            _ = block_id;
            for (self.body.instructions[block.instructions.start..][0..block.instructions.count], 0..) |instruction, offset| {
                try self.emitInstruction(block.instructions.start + @as(u32, @intCast(offset)), instruction);
            }
            try self.emitTerminator(block.terminator);
        }
        // Safety net, then per-kind trap stubs (reached only via cond jumps).
        try self.bs(&.{ 0xc9, 0xc3 });
        var kind_i: usize = 0;
        while (kind_i < 4) : (kind_i += 1) {
            var used = false;
            for (self.code.patches.items) |existing| {
                if (existing.kind == .trap_stub and existing.target == kind_i) used = true;
            }
            if (!used) continue;
            try self.trap_stub.put(allocator, @intCast(kind_i), self.pos());
            try self.leaRodata(.rsi, rodata_offsets[kind_i]);
            try self.b(0xba); // mov edx, len
            try self.imm32(@intCast(Emitter.rodata_msgs[kind_i].len));
            try self.callPatch(.trap_call, 0);
            try self.b(0xc3);
        }
        // Resolve in-function patches: blocks, trap stubs, labels.
        for (self.code.patches.items) |*entry_patch| {
            const target_pos: u32 = switch (entry_patch.kind) {
                .block => self.block_pos.get(entry_patch.target) orelse return error.InvalidIr,
                .trap_stub => self.trap_stub.get(entry_patch.target) orelse return error.InvalidIr,
                .label => self.code.labels.get(entry_patch.target) orelse return error.InvalidIr,
                else => continue,
            };
            const disp: i32 = @intCast(@as(i64, target_pos) - (@as(i64, entry_patch.pos) + 4));
            std.mem.writeInt(i32, self.code.bytes.items[entry_patch.pos..][0..4], disp, .little);
        }
    }
};

fn makeGen(emitter: *const Emitter, body: ir.Procedure) EmitError!FuncGen {
    const allocator = emitter.allocator;
    var cursor: i32 = 0;
    const param_spill_disp = try allocator.alloc(i32, 8); // 6 params + sret + slack
    errdefer allocator.free(param_spill_disp);
    for (param_spill_disp) |*disp| {
        cursor -= 8;
        disp.* = cursor;
    }
    // The sret pointer arrives in arg register 0 and is spilled there;
    // parameter i lives in spill slot i+1 when sret is present.
    var sret_disp: ?i32 = null;
    if (body.result_type) |ty| {
        if (isByPointer(ty)) {
            sret_disp = param_spill_disp[0];
        }
    }
    const local_disp = try allocator.alloc(i32, body.locals.len);
    errdefer allocator.free(local_disp);
    for (local_disp, body.locals) |*disp, local| {
        cursor -= @intCast(try emitter.slotSize(local.ty));
        disp.* = cursor;
    }
    const value_disp = try allocator.alloc(i32, body.instructions.len);
    errdefer allocator.free(value_disp);
    for (value_disp, body.instructions) |*disp, instruction| {
        cursor -= @intCast(try emitter.slotSize(instruction.ty));
        disp.* = cursor;
    }
    return .{
        .emitter = emitter,
        .body = body,
        .local_disp = local_disp,
        .value_disp = value_disp,
        .param_spill_disp = param_spill_disp,
        .sret_disp = sret_disp,
        .frame_total = -cursor,
        .rodata = @constCast(&emitter.rodata),
    };
}

fn validateModule(module: *const ir.Module) EmitError!void {
    if (module.procedures.len == 0) return error.InvalidIr;
    for (module.procedures) |entry| {
        if (entry.body) |body| {
            var regs_used: usize = 0;
            if (body.result_type) |ty| {
                if (!isSupportedType(ty)) return error.UnsupportedIrOperation;
                if (isByPointer(ty)) regs_used += 1;
            }
            for (body.locals) |local| {
                if (!isSupportedType(local.ty)) return error.UnsupportedIrOperation;
            }
            for (body.instructions) |instruction| {
                if (!isSupportedType(instruction.ty)) return error.UnsupportedIrOperation;
                if (instruction.operation == .parameter and instruction.ty != .float) regs_used += 1;
            }
            if (regs_used > arg_regs.len) return error.UnsupportedIrOperation;
        } else {
            const program = module.program;
            const declaration = entry.declaration;
            const forest = &program.forest;
            const node = forest.child(declaration);
            if (forest.tag(node) != .procedure) return error.InvalidIr;
            const parts = forest.children(node);
            const parameters = forest.children(parts[0]);
            if (parameters.len > arg_regs.len) return error.UnsupportedIrOperation;
            for (parameters) |parameter| {
                const ty = program.checked.typeOf(parameter) orelse return error.InvalidIr;
                if (!isSupportedType(ty)) return error.UnsupportedIrOperation;
            }
            if (parts.len == 3) {
                if (program.checked.typeOf(parts[1])) |ty| {
                    if (!isSupportedType(ty)) return error.UnsupportedIrOperation;
                }
            }
        }
    }
}

/// syscall write/exit trap: rsi=msg ptr, rdx=len.
fn genTrap(emitter: *const Emitter) EmitError!FuncCode {
    var gen = FuncGen{ .emitter = emitter, .body = undefined, .local_disp = &.{}, .value_disp = &.{} };
    try gen.b(0xb8); // mov eax, 1
    try gen.imm32(1);
    try gen.b(0x48);
    try gen.bs(&.{ 0xc7, 0xc7 });
    try gen.imm32(2); // mov rdi, 2
    try gen.bs(&.{ 0x0f, 0x05 }); // syscall write
    try gen.b(0xb8);
    try gen.imm32(60); // mov eax, 60
    try gen.bs(&.{ 0x48, 0xc7, 0xc7 });
    try gen.imm32(1); // mov rdi, 1
    try gen.bs(&.{ 0x0f, 0x05 }); // syscall exit
    return gen.code;
}

fn genWriteStdout(emitter: *const Emitter) EmitError!FuncCode {
    var gen = FuncGen{ .emitter = emitter, .body = undefined, .local_disp = &.{}, .value_disp = &.{} };
    try gen.b(0xb8);
    try gen.imm32(1);
    try gen.bs(&.{ 0x48, 0xc7, 0xc7 });
    try gen.imm32(1); // mov rdi, 1
    try gen.bs(&.{ 0x0f, 0x05 });
    try gen.b(0xc3);
    return gen.code;
}

fn genMemcpy(emitter: *const Emitter) EmitError!FuncCode {
    var gen = FuncGen{ .emitter = emitter, .body = undefined, .local_disp = &.{}, .value_disp = &.{} };
    const loop_label: u32 = 0;
    const done_label: u32 = 1;
    try gen.testReg(.rdx);
    try gen.jccPatch(0x4, .label, done_label); // je done
    try gen.code.labels.put(emitter.allocator, loop_label, gen.pos());
    try gen.bs(&.{ 0x8a, 0x06 }); // mov al, [rsi]
    try gen.bs(&.{ 0x88, 0x07 }); // mov [rdi], al
    try gen.bs(&.{ 0x48, 0xff, 0xc6 }); // inc rsi
    try gen.bs(&.{ 0x48, 0xff, 0xc7 }); // inc rdi
    try gen.bs(&.{ 0x48, 0xff, 0xca }); // dec rdx
    try gen.jccPatch(0x5, .label, loop_label); // jne loop
    try gen.code.labels.put(emitter.allocator, done_label, gen.pos());
    try gen.b(0xc3);
    for (gen.code.patches.items) |*patch| {
        if (patch.kind != .label) continue;
        const target_pos = gen.code.labels.get(patch.target) orelse return error.InvalidIr;
        const disp: i32 = @intCast(@as(i64, target_pos) - (@as(i64, patch.pos) + 4));
        std.mem.writeInt(i32, gen.code.bytes.items[patch.pos..][0..4], disp, .little);
    }
    return gen.code;
}

fn genMemset(emitter: *const Emitter) EmitError!FuncCode {
    var gen = FuncGen{ .emitter = emitter, .body = undefined, .local_disp = &.{}, .value_disp = &.{} };
    const loop_label: u32 = 0;
    const done_label: u32 = 1;
    try gen.testReg(.rdx);
    try gen.jccPatch(0x4, .label, done_label);
    try gen.code.labels.put(emitter.allocator, loop_label, gen.pos());
    try gen.bs(&.{ 0x40, 0x88, 0x37 }); // mov [rdi], sil
    try gen.bs(&.{ 0x48, 0xff, 0xc7 }); // inc rdi
    try gen.bs(&.{ 0x48, 0xff, 0xca }); // dec rdx
    try gen.jccPatch(0x5, .label, loop_label);
    try gen.code.labels.put(emitter.allocator, done_label, gen.pos());
    try gen.b(0xc3);
    for (gen.code.patches.items) |*patch| {
        if (patch.kind != .label) continue;
        const target_pos = gen.code.labels.get(patch.target) orelse return error.InvalidIr;
        const disp: i32 = @intCast(@as(i64, target_pos) - (@as(i64, patch.pos) + 4));
        std.mem.writeInt(i32, gen.code.bytes.items[patch.pos..][0..4], disp, .little);
    }
    return gen.code;
}

fn genArenaInit(emitter: *const Emitter) EmitError!FuncCode {
    var gen = FuncGen{ .emitter = emitter, .body = undefined, .local_disp = &.{}, .value_disp = &.{} };
    try gen.b(0x53); // push rbx (helpers preserve callee-saved rbx)
    const ok_label: u32 = 0;
    // mmap(0, reserve=rdi, PROT_NONE=0, MAP_PRIVATE|MAP_ANONYMOUS=0x22, -1, 0)
    try gen.movRegReg(.rsi, .rdi);
    try gen.xorZero(.rdi);
    try gen.xorZero(.rdx);
    try gen.movRegImm(.r10, 0x22);
    try gen.movRegImm(.r8, @bitCast(@as(i64, -1)));
    try gen.xorZero(.r9);
    try gen.movRegImm(.rax, 9);
    try gen.bs(&.{ 0x0f, 0x05 }); // syscall
    try gen.movRegImm(.rcx, @bitCast(@as(i64, -1)));
    try gen.cmpReg(.rax, .rcx);
    try gen.jccPatch(0x5, .label, ok_label); // jne ok
    try gen.leaRodata(.rsi, rodata_oom);
    try gen.movRegImm(.rdx, 14);
    try gen.callPatch(.trap_call, 0);
    try gen.code.labels.put(emitter.allocator, ok_label, gen.pos());
    // globals via rbx (caller-saved here: helpers may clobber; callers spill)
    try gen.leaBss(.rbx, 0);
    try gen.storeBaseDisp(.rbx, 0, .rax); // base
    try gen.storeBaseDisp(.rbx, 8, .rsi); // reserved
    try gen.xorZero(.rax);
    try gen.b(0x5b); // pop rbx
    try gen.b(0xc3);
    for (gen.code.patches.items) |*patch| {
        if (patch.kind != .label) continue;
        const target_pos = gen.code.labels.get(patch.target) orelse return error.InvalidIr;
        const disp: i32 = @intCast(@as(i64, target_pos) - (@as(i64, patch.pos) + 4));
        std.mem.writeInt(i32, gen.code.bytes.items[patch.pos..][0..4], disp, .little);
    }
    return gen.code;
}

fn genArenaAlloc(emitter: *const Emitter) EmitError!FuncCode {
    var gen = FuncGen{ .emitter = emitter, .body = undefined, .local_disp = &.{}, .value_disp = &.{} };
    try gen.b(0x53); // push rbx
    const ok_label: u32 = 0;
    const oom_label: u32 = 1;
    // r8=size, r9=align; rbx=&globals, rax=aligned, rcx=end
    try gen.movRegReg(.r8, .rdi);
    try gen.movRegReg(.r9, .rsi);
    try gen.leaBss(.rbx, 0);
    try gen.loadBaseDisp(.rax, .rbx, 24); // offset
    try gen.regReg(0x01, .rax, .r9); // add rax, align
    try gen.addRegImm8(.rax, -1); // aligned = (off + align - 1) & -align
    try gen.movRegReg(.rdx, .r9);
    try gen.rex(true, .rax, .rdx);
    try gen.bs(&.{ 0xf7, 0xda }); // neg rdx
    try gen.regReg(0x21, .rax, .rdx); // and rax, rdx
    try gen.movRegReg(.rcx, .rax);
    try gen.regReg(0x01, .rcx, .r8); // end = aligned + size
    try gen.loadBaseDisp(.rdx, .rbx, 16); // committed
    try gen.cmpReg(.rcx, .rdx);
    try gen.jccPatch(0x6, .label, ok_label); // jbe ok (unsigned)
    // Commit more pages: new_committed = align_up(end, 1MiB) in rcx; keep
    // aligned in r10 and end in r9 across the syscall (clobbers rcx/r11).
    try gen.movRegReg(.r10, .rax);
    try gen.movRegReg(.r9, .rcx);
    try gen.movRegImm(.rsi, 1048575);
    try gen.regReg(0x01, .rcx, .rsi);
    try gen.movRegImm(.rsi, @bitCast(@as(i64, -1048576)));
    try gen.regReg(0x21, .rcx, .rsi); // and rcx, -1MiB
    try gen.loadBaseDisp(.rdx, .rbx, 8); // reserved
    try gen.cmpReg(.rcx, .rdx);
    try gen.jccPatch(0x7, .label, oom_label); // ja oom
    try gen.loadBaseDisp(.rsi, .rbx, 16); // old committed
    try gen.loadBaseDisp(.rdi, .rbx, 0); // base
    try gen.regReg(0x01, .rdi, .rsi); // rdi = base + old committed
    try gen.movRegReg(.rdx, .rcx);
    try gen.regReg(0x29, .rdx, .rsi); // pages = new - old
    try gen.movRegReg(.rsi, .rdx);
    try gen.movRegImm(.rdx, 3); // PROT_READ|PROT_WRITE
    try gen.movRegImm(.rax, 10); // mprotect
    try gen.bs(&.{ 0x0f, 0x05 });
    try gen.testReg(.rax);
    try gen.jccPatch(0x5, .label, oom_label); // jne oom
    try gen.loadBaseDisp(.rdx, .rbx, 16);
    // store new committed: rcx was clobbered by syscall; recompute from end in r9
    try gen.movRegReg(.rcx, .r9);
    try gen.movRegImm(.rsi, 1048575);
    try gen.regReg(0x01, .rcx, .rsi);
    try gen.movRegImm(.rsi, @bitCast(@as(i64, -1048576)));
    try gen.regReg(0x21, .rcx, .rsi);
    try gen.storeBaseDisp(.rbx, 16, .rcx);
    try gen.movRegReg(.rax, .r10); // aligned
    try gen.movRegReg(.rcx, .r9); // end
    try gen.code.labels.put(emitter.allocator, ok_label, gen.pos());
    try gen.storeBaseDisp(.rbx, 24, .rcx); // offset = end
    try gen.loadBaseDisp(.rdx, .rbx, 0); // base
    try gen.regReg(0x01, .rax, .rdx); // result = base + aligned
    try gen.b(0x5b); // pop rbx
    try gen.b(0xc3);
    try gen.code.labels.put(emitter.allocator, oom_label, gen.pos());
    try gen.leaRodata(.rsi, rodata_oom);
    try gen.movRegImm(.rdx, 14);
    try gen.callPatch(.trap_call, 0);
    try gen.b(0xc3);
    for (gen.code.patches.items) |*patch| {
        if (patch.kind != .label) continue;
        const target_pos = gen.code.labels.get(patch.target) orelse return error.InvalidIr;
        const disp: i32 = @intCast(@as(i64, target_pos) - (@as(i64, patch.pos) + 4));
        std.mem.writeInt(i32, gen.code.bytes.items[patch.pos..][0..4], disp, .little);
    }
    return gen.code;
}

/// fill(dst=rdi, src=rsi, count=rdx, elemSize=rcx): repeat-copy src pattern.
fn genFill(emitter: *const Emitter) EmitError!FuncCode {
    var gen = FuncGen{ .emitter = emitter, .body = undefined, .local_disp = &.{}, .value_disp = &.{} };
    const loop_label: u32 = 0;
    const done_label: u32 = 1;
    // rbx=dst cursor, r8=src, r9=remaining, r10=elem size (all caller-saved
    // in this backend's convention; callers spill values in slots).
    try gen.movRegReg(.rbx, .rdi);
    try gen.movRegReg(.r8, .rsi);
    try gen.movRegReg(.r9, .rdx);
    try gen.movRegReg(.r10, .rcx);
    try gen.testReg(.r9);
    try gen.jccPatch(0x4, .label, done_label);
    try gen.code.labels.put(emitter.allocator, loop_label, gen.pos());
    try gen.movRegReg(.rdi, .rbx);
    try gen.movRegReg(.rsi, .r8);
    try gen.movRegReg(.rdx, .r10);
    try gen.callPatch(.memcpy_call, 0);
    try gen.regReg(0x01, .rbx, .r10);
    try gen.bs(&.{ 0x49, 0xff, 0xc9 }); // dec r9
    try gen.jccPatch(0x5, .label, loop_label);
    try gen.code.labels.put(emitter.allocator, done_label, gen.pos());
    try gen.b(0xc3);
    for (gen.code.patches.items) |*patch| {
        if (patch.kind != .label) continue;
        const target_pos = gen.code.labels.get(patch.target) orelse return error.InvalidIr;
        const disp: i32 = @intCast(@as(i64, target_pos) - (@as(i64, patch.pos) + 4));
        std.mem.writeInt(i32, gen.code.bytes.items[patch.pos..][0..4], disp, .little);
    }
    return gen.code;
}

/// memcmp(a=rdi, b=rsi, len=rdx) -> rax 0 if equal, else 1.
fn genMemcmp(emitter: *const Emitter) EmitError!FuncCode {
    var gen = FuncGen{ .emitter = emitter, .body = undefined, .local_disp = &.{}, .value_disp = &.{} };
    const loop_label: u32 = 0;
    const equal_label: u32 = 1;
    const diff_label: u32 = 2;
    try gen.testReg(.rdx);
    try gen.jccPatch(0x4, .label, equal_label);
    try gen.code.labels.put(emitter.allocator, loop_label, gen.pos());
    try gen.bs(&.{ 0x8a, 0x07 }); // mov al, [rdi]
    try gen.bs(&.{ 0x8a, 0x0e }); // mov cl, [rsi]
    try gen.bs(&.{ 0x38, 0xc8 }); // cmp al, cl
    try gen.jccPatch(0x5, .label, diff_label);
    try gen.bs(&.{ 0x48, 0xff, 0xc7 }); // inc rdi
    try gen.bs(&.{ 0x48, 0xff, 0xc6 }); // inc rsi
    try gen.bs(&.{ 0x48, 0xff, 0xca }); // dec rdx
    try gen.jccPatch(0x5, .label, loop_label);
    try gen.code.labels.put(emitter.allocator, equal_label, gen.pos());
    try gen.xorZero(.rax);
    try gen.b(0xc3);
    try gen.code.labels.put(emitter.allocator, diff_label, gen.pos());
    try gen.movRegImm(.rax, 1);
    try gen.b(0xc3);
    for (gen.code.patches.items) |*patch| {
        if (patch.kind != .label) continue;
        const target_pos = gen.code.labels.get(patch.target) orelse return error.InvalidIr;
        const disp: i32 = @intCast(@as(i64, target_pos) - (@as(i64, patch.pos) + 4));
        std.mem.writeInt(i32, gen.code.bytes.items[patch.pos..][0..4], disp, .little);
    }
    return gen.code;
}

/// Print rdi as unsigned decimal (carry=false) or signed decimal (carry=true
/// via print_unsigned tail logic with a leading '-' when negative). The
/// signed variant is a separate function: test sign, optionally write '-',
/// negate, then fall through into the unsigned digit loop.
fn genTrim(emitter: *const Emitter) EmitError!FuncCode {
    var gen = FuncGen{ .emitter = emitter, .body = undefined, .local_disp = &.{}, .value_disp = &.{} };
    const loop_start: u32 = 0;
    const done_start: u32 = 1;
    const loop_end: u32 = 2;
    const done: u32 = 3;
    const adv_labels = [_]u32{ 4, 5, 6, 7 };
    _ = adv_labels;
    try gen.movRegReg(.r8, .rdi);
    try gen.movRegReg(.r9, .rsi);
    try gen.xorZero(.r10);
    try gen.movRegReg(.r11, .rsi);
    try gen.code.labels.put(emitter.allocator, loop_start, gen.pos());
    try gen.cmpReg(.r10, .r11);
    try gen.jccPatch(0x3, .label, done_start); // jae
    try gen.movRegReg(.rax, .r8);
    try gen.regReg(0x01, .rax, .r10);
    try gen.loadTypedBase(.rax, .rax, 0, .{ .integer = .u8 });
    for ([_]u8{ 32, 9, 10, 13 }) |space| {
        try gen.movRegImm(.rcx, space);
        try gen.cmpReg(.rax, .rcx);
        try gen.jccPatch(0x4, .label, 4); // je advance (shared target patched below)
    }
    try gen.jmpPatch(.label, done_start);
    try gen.code.labels.put(emitter.allocator, 4, gen.pos());
    try gen.bs(&.{ 0x49, 0xff, 0xc2 }); // inc r10
    try gen.jmpPatch(.label, loop_start);
    try gen.code.labels.put(emitter.allocator, done_start, gen.pos());
    try gen.code.labels.put(emitter.allocator, loop_end, gen.pos());
    try gen.cmpReg(.r11, .r10);
    try gen.jccPatch(0x6, .label, done); // jbe
    try gen.movRegReg(.rax, .r8);
    try gen.regReg(0x01, .rax, .r11);
    try gen.bs(&.{ 0x48, 0xff, 0xc8 }); // dec rax (point at last byte)
    try gen.loadTypedBase(.rax, .rax, 0, .{ .integer = .u8 });
    for ([_]u8{ 32, 9, 10, 13 }) |space| {
        try gen.movRegImm(.rcx, space);
        try gen.cmpReg(.rax, .rcx);
        try gen.jccPatch(0x4, .label, 5); // je retreat
    }
    try gen.jmpPatch(.label, done);
    try gen.code.labels.put(emitter.allocator, 5, gen.pos());
    try gen.bs(&.{ 0x49, 0xff, 0xcb }); // dec r11
    try gen.jmpPatch(.label, loop_end);
    try gen.code.labels.put(emitter.allocator, done, gen.pos());
    try gen.movRegReg(.rax, .r8);
    try gen.regReg(0x01, .rax, .r10);
    try gen.movRegReg(.rdx, .r11);
    try gen.regReg(0x29, .rdx, .r10);
    try gen.b(0xc3);
    for (gen.code.patches.items) |*patch| {
        if (patch.kind != .label) continue;
        const target_pos = gen.code.labels.get(patch.target) orelse return error.InvalidIr;
        const disp: i32 = @intCast(@as(i64, target_pos) - (@as(i64, patch.pos) + 4));
        std.mem.writeInt(i32, gen.code.bytes.items[patch.pos..][0..4], disp, .little);
    }
    return gen.code;
}

fn genLowercase(emitter: *const Emitter) EmitError!FuncCode {
    var gen = FuncGen{ .emitter = emitter, .body = undefined, .local_disp = &.{}, .value_disp = &.{} };
    const loop_label: u32 = 0;
    const done_label: u32 = 1;
    const store_label: u32 = 2;
    try gen.movRegReg(.r8, .rdi);
    try gen.movRegReg(.r9, .rsi);
    // arena_alloc clobbers r8/r9: park src/len on the stack across the call.
    try gen.bs(&.{ 0x49, 0x50 }); // push r8
    try gen.bs(&.{ 0x49, 0x51 }); // push r9
    try gen.movRegReg(.rdi, .r9);
    try gen.movRegImm(.rsi, 1);
    try gen.callPatch(.arena_alloc_call, 0);
    try gen.movRegReg(.r10, .rax);
    try gen.bs(&.{ 0x49, 0x59 }); // pop r9
    try gen.bs(&.{ 0x49, 0x58 }); // pop r8
    try gen.xorZero(.rcx);
    try gen.code.labels.put(emitter.allocator, loop_label, gen.pos());
    try gen.cmpReg(.rcx, .r9);
    try gen.jccPatch(0x3, .label, done_label); // jae
    try gen.movRegReg(.rax, .r8);
    try gen.regReg(0x01, .rax, .rcx);
    try gen.loadTypedBase(.rax, .rax, 0, .{ .integer = .u8 });
    try gen.movRegImm(.rdx, 65);
    try gen.cmpReg(.rax, .rdx);
    try gen.jccPatch(0x2, .label, store_label); // jb store
    try gen.movRegImm(.rdx, 90);
    try gen.cmpReg(.rax, .rdx);
    try gen.jccPatch(0x7, .label, store_label); // ja store
    try gen.addRegImm8(.rax, 32);
    try gen.code.labels.put(emitter.allocator, store_label, gen.pos());
    try gen.movRegReg(.rdx, .rax);
    try gen.movRegReg(.rax, .r10);
    try gen.regReg(0x01, .rax, .rcx);
    try gen.storeTypedBase(.rax, 0, .{ .integer = .u8 }, .rdx);
    try gen.bs(&.{ 0x48, 0xff, 0xc1 }); // inc rcx
    try gen.jmpPatch(.label, loop_label);
    try gen.code.labels.put(emitter.allocator, done_label, gen.pos());
    try gen.movRegReg(.rax, .r10);
    try gen.b(0xc3);
    for (gen.code.patches.items) |*patch| {
        if (patch.kind != .label) continue;
        const target_pos = gen.code.labels.get(patch.target) orelse return error.InvalidIr;
        const disp: i32 = @intCast(@as(i64, target_pos) - (@as(i64, patch.pos) + 4));
        std.mem.writeInt(i32, gen.code.bytes.items[patch.pos..][0..4], disp, .little);
    }
    return gen.code;
}

fn callLibc(gen: *FuncGen, libc_index: u32) EmitError!void {
    try gen.b(0xe8);
    _ = try gen.patch(.ext_call, libc_index);
}

/// Frame layout shared by read_text/write_text helpers:
/// push rbp; mov rbp,rsp; push rbx; push r8; push r9; sub rsp,32
/// [rbp-8]=sret, [rbp-16]=path ptr, [rbp-24]=path len, scratch -32/-40/-48.
fn genTextFileCommon(gen: *FuncGen) EmitError!void {
    try gen.b(0x55);
    try gen.bs(&.{ 0x48, 0x89, 0xe5 });
    try gen.b(0x53); // push rbx
    try gen.bs(&.{ 0x49, 0x50 }); // push r8
    try gen.bs(&.{ 0x49, 0x51 }); // push r9
    try gen.bs(&.{ 0x48, 0x83, 0xec, 0x20 }); // sub rsp, 32
}
fn genTextFileEpilogue(gen: *FuncGen) EmitError!void {
    try gen.bs(&.{ 0x48, 0x83, 0xc4, 0x20 }); // add rsp, 32
    try gen.bs(&.{ 0x49, 0x59 }); // pop r9
    try gen.bs(&.{ 0x49, 0x58 }); // pop r8
    try gen.b(0x5b); // pop rbx
    try gen.bs(&.{ 0xc9, 0xc3 });
}
/// Shared failure tail: memset sret, then either invalid-path message
/// (target=label body already jumped here with mode in rcx: 0=invalid, 1=open-with-path).
/// Mode 1 builds "<path>: OpenFailed" in the arena. Ends by jumping to `done`.
fn emitFailMessage(gen: *FuncGen, layout: Emitter.WrapperLayout, mode: u8, done_label: u32) EmitError!void {
    try gen.movRegReg(.rdi, .rbx);
    try gen.xorZero(.rsi);
    try gen.movRegImm(.rdx, layout.size);
    try gen.callPatch(.memset_call, 0);
    if (mode == 0) {
        try gen.movRegReg(.rdi, .rbx);
        try gen.addRegImm8(.rdi, @intCast(layout.payload_offset));
        try gen.leaRodata(.rsi, rodata_invalid_path);
        try gen.movRegImm(.rdx, 17);
        try gen.callPatch(.memcpy_call, 0);
        try gen.movRegImm(.rcx, 17);
        try gen.storeBaseDisp(.rbx, @intCast(layout.payload_offset + 8), .rcx);
    } else {
        // arena_alloc(plen+12, 1) -> [rbp-48]
        try gen.loadSlot(.rdi, -24);
        try gen.addRegImm8(.rdi, 12);
        try gen.movRegImm(.rsi, 1);
        try gen.callPatch(.arena_alloc_call, 0);
        try gen.storeSlot(-48, .rax);
        try gen.movRegReg(.rdi, .rax);
        try gen.loadSlot(.rsi, -16);
        try gen.loadSlot(.rdx, -24);
        try gen.callPatch(.memcpy_call, 0);
        try gen.loadSlot(.rdi, -48);
        try gen.loadSlot(.rcx, -24);
        try gen.regReg(0x01, .rdi, .rcx);
        try gen.leaRodata(.rsi, rodata_openfail_suffix);
        try gen.movRegImm(.rdx, 12);
        try gen.callPatch(.memcpy_call, 0);
        try gen.loadSlot(.rax, -48);
        try gen.storeBaseDisp(.rbx, @intCast(layout.payload_offset), .rax);
        try gen.loadSlot(.rcx, -24);
        try gen.addRegImm8(.rcx, 12);
        try gen.storeBaseDisp(.rbx, @intCast(layout.payload_offset + 8), .rcx);
    }
    try gen.jmpPatch(.label, done_label);
}

fn genReadText(emitter: *const Emitter) EmitError!FuncCode {
    var gen = FuncGen{ .emitter = emitter, .body = undefined, .local_disp = &.{}, .value_disp = &.{} };
    const layout = try emitter.wrapperLayout(.{ .fallible = .string });
    const fail_invalid: u32 = 0;
    const fail_open: u32 = 1;
    const done: u32 = 2;
    try genTextFileCommon(&gen);
    try gen.movRegReg(.rbx, .rdi);
    try gen.loadBaseDisp(.r8, .rsi, 0);
    try gen.loadBaseDisp(.r9, .rsi, 8);
    try gen.storeSlot(-16, .r8);
    try gen.storeSlot(-24, .r9);
    // memchr(pptr, 0, plen)
    try gen.loadSlot(.rdi, -16);
    try gen.xorZero(.rsi);
    try gen.loadSlot(.rdx, -24);
    try callLibc(&gen, 6);
    try gen.testReg(.rax);
    try gen.jccPatch(0x5, .label, fail_invalid);
    // buf = arena_alloc(plen+1, 1); memcpy(buf, pptr, plen); buf[plen]=0
    try gen.loadSlot(.rdi, -24);
    try gen.addRegImm8(.rdi, 1);
    try gen.movRegImm(.rsi, 1);
    try gen.callPatch(.arena_alloc_call, 0);
    try gen.storeSlot(-32, .rax);
    try gen.movRegReg(.rdi, .rax);
    try gen.loadSlot(.rsi, -16);
    try gen.loadSlot(.rdx, -24);
    try gen.callPatch(.memcpy_call, 0);
    try gen.loadSlot(.rcx, -24);
    try gen.loadSlot(.rax, -32);
    try gen.xorZero(.rdx);
    // mov byte [rax+rcx], dl via SIB byte addressing (rcx holds plen here).
    try gen.rex(true, .rax, .rax);
    try gen.b(0x88);
    try gen.modrm(0, .rdx, 4); // rm=100 -> SIB follows
    try gen.b(0x08); // SIB: scale0, index=rcx (plen), base=rax
    // fopen(buf, "rb")
    try gen.loadSlot(.rdi, -32);
    try gen.leaRodata(.rsi, rodata_rb);
    try callLibc(&gen, 0);
    try gen.testReg(.rax);
    try gen.jccPatch(0x4, .label, fail_open);
    try gen.storeSlot(-32, .rax); // file
    // fseek(file, 0, SEEK_END); size = ftell; fseek back
    try gen.loadSlot(.rdi, -32);
    try gen.xorZero(.rsi);
    try gen.movRegImm(.rdx, 2);
    try callLibc(&gen, 1);
    try gen.loadSlot(.rdi, -32);
    try callLibc(&gen, 2);
    try gen.storeSlot(-40, .rax); // size
    try gen.loadSlot(.rdi, -32);
    try gen.xorZero(.rsi);
    try gen.xorZero(.rdx);
    try callLibc(&gen, 1);
    // data = arena_alloc(size, 1); fread(data, 1, size, file); fclose
    try gen.loadSlot(.rdi, -40);
    try gen.movRegImm(.rsi, 1);
    try gen.callPatch(.arena_alloc_call, 0);
    try gen.storeSlot(-48, .rax);
    try gen.movRegReg(.rdi, .rax);
    try gen.movRegImm(.rsi, 1);
    try gen.loadSlot(.rdx, -40);
    try gen.loadSlot(.rcx, -32);
    try callLibc(&gen, 3);
    try gen.loadSlot(.rdi, -32);
    try callLibc(&gen, 5);
    // success wrapper
    try gen.movRegReg(.rdi, .rbx);
    try gen.xorZero(.rsi);
    try gen.movRegImm(.rdx, layout.size);
    try gen.callPatch(.memset_call, 0);
    try gen.movRegImm(.rcx, 1);
    try gen.storeTypedBase(.rbx, 0, .{ .integer = .u8 }, .rcx);
    try gen.loadSlot(.rax, -48);
    try gen.storeBaseDisp(.rbx, @intCast(layout.payload_offset), .rax);
    try gen.loadSlot(.rax, -40);
    try gen.storeBaseDisp(.rbx, @intCast(layout.payload_offset + 8), .rax);
    try gen.jmpPatch(.label, done);
    try gen.code.labels.put(emitter.allocator, fail_invalid, gen.pos());
    try emitFailMessage(&gen, layout, 0, done);
    try gen.code.labels.put(emitter.allocator, fail_open, gen.pos());
    try emitFailMessage(&gen, layout, 1, done);
    try gen.code.labels.put(emitter.allocator, done, gen.pos());
    try genTextFileEpilogue(&gen);
    for (gen.code.patches.items) |*patch| {
        if (patch.kind != .label) continue;
        const target_pos = gen.code.labels.get(patch.target) orelse return error.InvalidIr;
        const disp: i32 = @intCast(@as(i64, target_pos) - (@as(i64, patch.pos) + 4));
        std.mem.writeInt(i32, gen.code.bytes.items[patch.pos..][0..4], disp, .little);
    }
    return gen.code;
}

fn genWriteText(emitter: *const Emitter) EmitError!FuncCode {
    var gen = FuncGen{ .emitter = emitter, .body = undefined, .local_disp = &.{}, .value_disp = &.{} };
    const layout = try emitter.wrapperLayout(.{ .fallible = .unit });
    const fail_invalid: u32 = 0;
    const fail_open: u32 = 1;
    const done: u32 = 2;
    try genTextFileCommon(&gen);
    try gen.movRegReg(.rbx, .rdi);
    try gen.loadBaseDisp(.r8, .rsi, 0);
    try gen.loadBaseDisp(.r9, .rsi, 8);
    try gen.storeSlot(-16, .r8);
    try gen.storeSlot(-24, .r9);
    try gen.loadBaseDisp(.rax, .rdx, 0);
    try gen.storeSlot(-40, .rax); // text ptr
    try gen.loadBaseDisp(.rax, .rdx, 8);
    try gen.storeSlot(-48, .rax); // text len
    try gen.loadSlot(.rdi, -16);
    try gen.xorZero(.rsi);
    try gen.loadSlot(.rdx, -24);
    try callLibc(&gen, 6);
    try gen.testReg(.rax);
    try gen.jccPatch(0x5, .label, fail_invalid);
    try gen.loadSlot(.rdi, -24);
    try gen.addRegImm8(.rdi, 1);
    try gen.movRegImm(.rsi, 1);
    try gen.callPatch(.arena_alloc_call, 0);
    try gen.storeSlot(-32, .rax);
    try gen.movRegReg(.rdi, .rax);
    try gen.loadSlot(.rsi, -16);
    try gen.loadSlot(.rdx, -24);
    try gen.callPatch(.memcpy_call, 0);
    try gen.loadSlot(.rcx, -24);
    try gen.loadSlot(.rax, -32);
    try gen.xorZero(.rdx);
    try gen.rex(true, .rax, .rax);
    try gen.b(0x88);
    try gen.modrm(0, .rdx, 4);
    try gen.b(0x08); // SIB: scale0, index=rcx (plen), base=rax
    try gen.loadSlot(.rdi, -32);
    try gen.leaRodata(.rsi, rodata_wb);
    try callLibc(&gen, 0);
    try gen.testReg(.rax);
    try gen.jccPatch(0x4, .label, fail_open);
    try gen.storeSlot(-32, .rax);
    // fwrite(tptr, 1, tlen, file); fclose
    try gen.loadSlot(.rdi, -40);
    try gen.movRegImm(.rsi, 1);
    try gen.loadSlot(.rdx, -48);
    try gen.loadSlot(.rcx, -32);
    try callLibc(&gen, 4);
    try gen.loadSlot(.rdi, -32);
    try callLibc(&gen, 5);
    try gen.movRegReg(.rdi, .rbx);
    try gen.xorZero(.rsi);
    try gen.movRegImm(.rdx, layout.size);
    try gen.callPatch(.memset_call, 0);
    try gen.movRegImm(.rcx, 1);
    try gen.storeTypedBase(.rbx, 0, .{ .integer = .u8 }, .rcx);
    try gen.jmpPatch(.label, done);
    try gen.code.labels.put(emitter.allocator, fail_invalid, gen.pos());
    try emitFailMessage(&gen, layout, 0, done);
    try gen.code.labels.put(emitter.allocator, fail_open, gen.pos());
    try emitFailMessage(&gen, layout, 1, done);
    try gen.code.labels.put(emitter.allocator, done, gen.pos());
    try genTextFileEpilogue(&gen);
    for (gen.code.patches.items) |*patch| {
        if (patch.kind != .label) continue;
        const target_pos = gen.code.labels.get(patch.target) orelse return error.InvalidIr;
        const disp: i32 = @intCast(@as(i64, target_pos) - (@as(i64, patch.pos) + 4));
        std.mem.writeInt(i32, gen.code.bytes.items[patch.pos..][0..4], disp, .little);
    }
    return gen.code;
}

fn genPrintExt(emitter: *const Emitter, fd: u32) EmitError!FuncCode {
    var gen = FuncGen{ .emitter = emitter, .body = undefined, .local_disp = &.{}, .value_disp = &.{} };
    try gen.loadBaseDisp(.rsi, .rdi, 0);
    try gen.loadBaseDisp(.rdx, .rdi, 8);
    try gen.movRegImm(.rax, 1);
    try gen.movRegImm(.rdi, fd);
    try gen.bs(&.{ 0x0f, 0x05 });
    try gen.b(0xc3);
    return gen.code;
}

const ReflectionOp = enum {
    find_type,
    type_name,
    type_size,
    field_count,
    field_offset,
    field_size,
    field_name,
    type_alignment,
    record_type,
    field_type,
    pointer_pointee,
    slice_element,
    enum_type,
    enum_size,
    enum_tag_type,
    enum_payload_offset,
    variant_count,
    variant_field_count,
    variant_field_offset,
    variant_field_type,
    variant_name,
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
    array_element,
    variant_field_name,
    is_signed_integer_type,
    is_unsigned_integer_type,
    is_pointer_type,
    type_module,
    module_import_name,
};

fn scanReflectionNeeds(module: *const ir.Module) std.EnumSet(ReflectionOp) {
    var needs: std.EnumSet(ReflectionOp) = .empty;
    const program = module.program;
    for (module.procedures) |entry| {
        if (entry.body != null) continue;
        const spelling = program.forest.spelling(entry.declaration);
        if (std.meta.stringToEnum(ReflectionOp, spelling)) |op| needs.insert(op);
    }
    return needs;
}

/// Translate a host TypeId (in `id_reg`) to its sequential index in
/// `tables.types`, landing in rax. Mirrors metadata.Tables.lookup ranges.
/// Invalid ids trap with "invalid host call" (host returns InvalidHostCall).
fn emitTranslateId(gen: *FuncGen, id_reg: Reg) EmitError!void {
    const done_label = gen.next_label;
    gen.next_label += 1;
    const string_label = gen.next_label;
    gen.next_label += 1;
    const enum_label = gen.next_label;
    gen.next_label += 1;
    const pointer_label = gen.next_label;
    gen.next_label += 1;
    const slice_label = gen.next_label;
    gen.next_label += 1;
    const array_label = gen.next_label;
    gen.next_label += 1;
    const wrapper_label = gen.next_label;
    gen.next_label += 1;
    const trap_label = gen.next_label;
    gen.next_label += 1;
    const allocator = gen.emitter.allocator;

    const bases = [_]struct { base: u64, count: u64, label: u32, seq_base: u64 }{
        .{ .base = records.enum_base, .count = refl_enum_count, .label = enum_label, .seq_base = refl_records_end },
        .{ .base = records.pointer_base, .count = refl_pointer_count, .label = pointer_label, .seq_base = refl_enums_end },
        .{ .base = records.slice_base, .count = refl_slice_count, .label = slice_label, .seq_base = refl_pointers_end },
        .{ .base = records.array_base, .count = refl_array_count, .label = array_label, .seq_base = refl_slices_end },
        .{ .base = records.wrapper_base, .count = refl_wrapper_count, .label = wrapper_label, .seq_base = refl_arrays_end },
    };
    const cmpImm = struct {
        fn call(g: *FuncGen, imm: u64) EmitError!void {
            try g.movRegImm(.rcx, imm);
            try g.cmpReg(.rax, .rcx);
        }
    };
    try gen.movRegReg(.rax, id_reg);
    try cmpImm.call(gen, @backingInt(records.TypeId.string));
    try gen.jccPatch(0x4, .label, string_label); // je
    try cmpImm.call(gen, refl_records_end);
    try gen.jccPatch(0x2, .label, done_label); // jb primitives+records: seq == id
    for (bases, 0..) |cat, i| {
        try cmpImm.call(gen, cat.base);
        try gen.jccPatch(0x2, .label, trap_label); // jb below base (gap) -> trap... first cat handles enum; others reached only if >= prev ranges
        try cmpImm.call(gen, cat.base + cat.count);
        try gen.jccPatch(0x2, .label, cat.label); // jb in range
        _ = i;
    }
    try gen.jmpPatch(.label, trap_label);
    for (bases) |cat| {
        try gen.code.labels.put(allocator, cat.label, gen.pos());
        try gen.movRegImm(.rcx, cat.base);
        try gen.regReg(0x29, .rax, .rcx);
        try gen.movRegImm(.rcx, cat.seq_base);
        try gen.regReg(0x01, .rax, .rcx);
        try gen.jmpPatch(.label, done_label);
    }
    try gen.code.labels.put(allocator, string_label, gen.pos());
    try gen.movRegImm(.rax, refl_total_count - 1);
    try gen.jmpPatch(.label, done_label);
    try gen.code.labels.put(allocator, trap_label, gen.pos());
    try gen.leaRodata(.rsi, refl_invalid_hostcall_off);
    try gen.movRegImm(.rdx, 17);
    try gen.callPatch(.trap_call, 0);
    try gen.b(0xc3);
    try gen.code.labels.put(allocator, done_label, gen.pos());
}

/// rax = [rax_base + idx*8] where rax_base currently holds the table base
/// in rax and idx is in rcx: `mov rax, [rax+rcx*8]`.
fn loadIdx8(gen: *FuncGen) EmitError!void {
    try gen.bs(&.{ 0x48, 0x8b, 0x04, 0xc8 });
}

fn genReflFindType(emitter: *const Emitter) EmitError!FuncCode {
    var gen = FuncGen{ .emitter = emitter, .body = undefined, .local_disp = &.{}, .value_disp = &.{} };
    const layout = try emitter.wrapperLayout(.{ .optional = .{ .integer = .u64 } });
    const loop_label: u32 = 0;
    const next_label: u32 = 1;
    const absent_label: u32 = 3;
    const done_label: u32 = 4;
    try gen.b(0x55);
    try gen.bs(&.{ 0x48, 0x89, 0xe5 });
    try gen.b(0x53); // push rbx (sret)
    try gen.bs(&.{ 0x48, 0x83, 0xec, 0x08 }); // sub rsp, 8 (alignment)
    try gen.movRegReg(.rbx, .rdi);
    try gen.loadBaseDisp(.r12, .rsi, 0); // name ptr (preserved across calls below)
    try gen.loadBaseDisp(.r13, .rsi, 8); // name len
    // memset sret zero (absent default)
    try gen.movRegReg(.rdi, .rbx);
    try gen.xorZero(.rsi);
    try gen.movRegImm(.rdx, layout.size);
    try gen.callPatch(.memset_call, 0);
    try gen.xorZero(.r14); // i = 0
    try gen.code.labels.put(emitter.allocator, loop_label, gen.pos());
    try gen.movRegImm(.rcx, refl_named_count);
    try gen.cmpReg(.r14, .rcx);
    try gen.jccPatch(0x3, .label, absent_label); // jae absent
    try gen.leaRodata(.rax, refl_names_off);
    try gen.movRegReg(.rcx, .r14);
    try gen.scaleReg(.rcx, 16);
    try gen.regReg(0x01, .rax, .rcx);
    try gen.loadBaseDisp(.rdx, .rax, 8); // entry len
    try gen.loadBaseDisp(.rcx, .rax, 0); // entry name offset
    try gen.cmpReg(.rdx, .r13);
    try gen.jccPatch(0x5, .label, next_label); // jne len mismatch
    try gen.leaRodata(.rsi, refl_names_data_off);
    try gen.regReg(0x01, .rsi, .rcx);
    try gen.movRegReg(.rdi, .r12);
    try gen.callPatch(.memcmp_call, 0);
    try gen.testReg(.rax);
    try gen.jccPatch(0x5, .label, next_label); // jne bytes differ
    // found: tag=1, payload = host TypeId for sequential index r14
    // (primitives/records are identity; enums shift by enum_base-records_end).
    try gen.movRegReg(.rax, .r14);
    try gen.movRegImm(.rcx, refl_records_end);
    try gen.cmpReg(.rax, .rcx);
    try gen.jccPatch(0x2, .label, 90); // jb identity (label 90 allocated below via put)
    try gen.movRegImm(.rcx, records.enum_base - refl_records_end);
    try gen.regReg(0x01, .rax, .rcx);
    try gen.code.labels.put(emitter.allocator, 90, gen.pos());
    try gen.storeBaseDisp(.rbx, @intCast(layout.payload_offset), .rax);
    try gen.movRegImm(.rcx, 1);
    try gen.storeTypedBase(.rbx, 0, .{ .integer = .u8 }, .rcx);
    try gen.jmpPatch(.label, done_label);
    try gen.code.labels.put(emitter.allocator, next_label, gen.pos());
    try gen.bs(&.{ 0x49, 0xff, 0xc6 }); // inc r14
    try gen.jmpPatch(.label, loop_label);
    try gen.code.labels.put(emitter.allocator, absent_label, gen.pos());
    // "string" special case (host parity): sequential id = total-1.
    try gen.movRegImm(.rcx, 6);
    try gen.cmpReg(.r13, .rcx);
    try gen.jccPatch(0x5, .label, done_label);
    try gen.movRegReg(.rdi, .r12);
    try gen.leaRodata(.rsi, refl_string_off);
    try gen.movRegImm(.rdx, 6);
    try gen.callPatch(.memcmp_call, 0);
    try gen.testReg(.rax);
    try gen.jccPatch(0x5, .label, done_label);
    try gen.movRegImm(.rax, @backingInt(records.TypeId.string));
    try gen.storeBaseDisp(.rbx, @intCast(layout.payload_offset), .rax);
    try gen.movRegImm(.rcx, 1);
    try gen.storeTypedBase(.rbx, 0, .{ .integer = .u8 }, .rcx);
    try gen.code.labels.put(emitter.allocator, done_label, gen.pos());
    try gen.bs(&.{ 0x48, 0x83, 0xc4, 0x08 });
    try gen.b(0x5b);
    try gen.bs(&.{ 0xc9, 0xc3 });
    for (gen.code.patches.items) |*patch| {
        if (patch.kind != .label) continue;
        const target_pos = gen.code.labels.get(patch.target) orelse return error.InvalidIr;
        const disp: i32 = @intCast(@as(i64, target_pos) - (@as(i64, patch.pos) + 4));
        std.mem.writeInt(i32, gen.code.bytes.items[patch.pos..][0..4], disp, .little);
    }
    return gen.code;
}

fn genReflName(emitter: *const Emitter, names: u32, data: u32, field: bool) EmitError!FuncCode {
    var gen = FuncGen{ .emitter = emitter, .body = undefined, .local_disp = &.{}, .value_disp = &.{} };
    const trap_label = gen.next_label;
    gen.next_label += 1;
    // The hidden result pointer takes rdi, so id and field index arrive in rsi and rdx.
    try emitTranslateId(&gen, .rsi);
    if (field) {
        try emitValidateKind(&gen, @backingInt(metadata.Kind.record), trap_label);
        try emitValidateBelowCount(&gen, .rdx, refl_counts_off, trap_label);
        try gen.movRegReg(.rcx, .r10);
        try gen.leaRodata(.rax, refl_starts_off);
        try loadIdx8(&gen);
        try gen.regReg(0x01, .rax, .rdx);
        try gen.movRegReg(.rcx, .rax);
    } else {
        try gen.movRegReg(.rcx, .rax);
    }
    try gen.scaleReg(.rcx, 16);
    try gen.leaRodata(.rax, names);
    try gen.regReg(0x01, .rax, .rcx);
    try gen.loadBaseDisp(.rdx, .rax, 8); // len
    try gen.loadBaseDisp(.rcx, .rax, 0); // off
    try gen.leaRodata(.rax, data);
    try gen.regReg(0x01, .rax, .rcx);
    try gen.storeBaseDisp(.rdi, 0, .rax);
    try gen.storeBaseDisp(.rdi, 8, .rdx);
    try gen.b(0xc3);
    try emitTrapInvalidBlock(&gen, trap_label);
    return gen.code;
}

fn genReflArrayLoad(emitter: *const Emitter, rodata_off: u32) EmitError!FuncCode {
    var gen = FuncGen{ .emitter = emitter, .body = undefined, .local_disp = &.{}, .value_disp = &.{} };
    // rax = table[seq(id)] with host id in rdi translated first.
    try emitTranslateId(&gen, .rdi);
    try gen.movRegReg(.rcx, .rax);
    try gen.leaRodata(.rax, rodata_off);
    try loadIdx8(&gen);
    try gen.b(0xc3);
    try resolveLabelPatches(&gen);
    return gen.code;
}

/// Park the translated seq (in rax) in r10 and trap unless kinds[seq] is
/// `kind` — mirrors the interpreter's kind checks (InvalidHostCall).
fn emitValidateKind(gen: *FuncGen, kind: u64, trap_label: u32) EmitError!void {
    try gen.movRegReg(.r10, .rax);
    try gen.movRegReg(.rcx, .r10);
    try gen.leaRodata(.rax, refl_kinds_off);
    try loadIdx8(gen);
    try gen.movRegImm(.rcx, kind);
    try gen.cmpReg(.rax, .rcx);
    try gen.jccPatch(0x5, .label, trap_label); // jne trap
}

/// Trap unless `reg` < table8[r10] (counts of the validated type in r10).
fn emitValidateBelowCount(gen: *FuncGen, reg: Reg, table: u32, trap_label: u32) EmitError!void {
    try gen.movRegReg(.rcx, .r10);
    try gen.leaRodata(.rax, table);
    try loadIdx8(gen);
    try gen.cmpReg(reg, .rax);
    try gen.jccPatch(0x3, .label, trap_label); // jae trap
}

fn genReflFieldLoad(emitter: *const Emitter, table: u32) EmitError!FuncCode {
    var gen = FuncGen{ .emitter = emitter, .body = undefined, .local_disp = &.{}, .value_disp = &.{} };
    const trap_label = gen.next_label;
    gen.next_label += 1;
    // seq(id) -> starts[seq] + idx(rsi); load table entry.
    try emitTranslateId(&gen, .rdi);
    try emitValidateKind(&gen, @backingInt(metadata.Kind.record), trap_label);
    try emitValidateBelowCount(&gen, .rsi, refl_counts_off, trap_label);
    try gen.movRegReg(.rcx, .r10);
    try gen.leaRodata(.rax, refl_starts_off);
    try loadIdx8(&gen);
    try gen.regReg(0x01, .rax, .rsi);
    try gen.leaRodata(.rcx, table);
    // mov rax, [rcx+rax*8]: 48 8B 04 C1
    try gen.bs(&.{ 0x48, 0x8b, 0x04, 0xc1 });
    try gen.b(0xc3);
    try emitTrapInvalidBlock(&gen, trap_label);
    return gen.code;
}

fn genReflFieldCount(emitter: *const Emitter) EmitError!FuncCode {
    var gen = FuncGen{ .emitter = emitter, .body = undefined, .local_disp = &.{}, .value_disp = &.{} };
    const trap_label = gen.next_label;
    gen.next_label += 1;
    try emitTranslateId(&gen, .rdi);
    try emitValidateKind(&gen, @backingInt(metadata.Kind.record), trap_label);
    try gen.movRegReg(.rcx, .r10);
    try gen.leaRodata(.rax, refl_counts_off);
    try loadIdx8(&gen);
    try gen.b(0xc3);
    try emitTrapInvalidBlock(&gen, trap_label);
    return gen.code;
}

/// print_f64(xmm0): decimal rendering mirroring std.io's print_f64
/// (integer part via print_unsigned, up to 10 fractional digits, trailing
/// zeros dropped by construction). Non-finite values trap overflow, as the
/// interpreter's u64 cast of inf/NaN does.
fn genPrintF64(emitter: *const Emitter) EmitError!FuncCode {
    var gen = FuncGen{ .emitter = emitter, .body = undefined, .local_disp = &.{}, .value_disp = &.{} };
    const positive_label: u32 = 0;
    const done_label: u32 = 1;
    const trap_label: u32 = 2;
    const loop_label: u32 = 3;
    const done_digits_label: u32 = 4;
    try gen.b(0x55);
    try gen.bs(&.{ 0x48, 0x89, 0xe5 });
    try gen.bs(&.{ 0x48, 0x81, 0xec, 48, 0, 0, 0 }); // sub rsp, 48
    try gen.storeXmmSlot(-8, 0, .{ .float = .f64 });
    // NaN check: ucomisd x, x sets PF on unordered.
    try gen.ucomi(.{ .float = .f64 }, 0, 0);
    try gen.jccPatch(0xa, .label, trap_label); // jp
    // Inf check: convert would overflow anyway via whole-part range; the
    // sign/whole conversion below traps through the same path when the
    // truncated value is out of u64 range (cvttsd2si saturates to INT64_MIN
    // only for >i64max; inf converts to INT64_MIN then XOR trick yields
    // 2^63 -- wrong). Guard: |x| >= 2^64 traps.
    try gen.loadConstDouble(1, 18446744073709551616.0);
    try gen.ucomi(.{ .float = .f64 }, 0, 1);
    try gen.jccPatch(0x3, .label, trap_label); // jae >= 2^64 (also after fabs below for negatives)
    // Sign: ucomisd x, 0; jae positive (also catches -0.0 as positive, fine).
    try gen.bs(&.{ 0x66, 0x0f, 0xef, 0xc9 }); // pxor xmm1, xmm1
    try gen.ucomi(.{ .float = .f64 }, 0, 1);
    try gen.jccPatch(0x3, .label, positive_label); // jae
    // Negative: print '-', flip sign bit in the stored copy.
    try gen.leaRodata(.rsi, rodata_minus);
    try gen.movRegImm(.rdx, 1);
    try gen.callPatch(.write_stdout_call, 0);
    try gen.loadSlot(.rax, -8);
    try gen.movRegImm(.rcx, @bitCast(@as(i64, std.math.minInt(i64))));
    try gen.regReg(0x31, .rax, .rcx);
    try gen.storeSlot(-8, .rax);
    // |x| >= 2^64 check for negatives (sign flipped copy).
    try gen.loadXmmSlot(0, -8, .{ .float = .f64 });
    try gen.loadConstDouble(1, 18446744073709551616.0);
    try gen.ucomi(.{ .float = .f64 }, 0, 1);
    try gen.jccPatch(0x3, .label, trap_label);
    try gen.code.labels.put(emitter.allocator, positive_label, gen.pos());
    // whole = u64(x) (branched conversion; see cvtDoubleToU64).
    // Keep its allocated labels clear of this function's hardcoded 0-4.
    gen.next_label = 100;
    try gen.loadXmmSlot(0, -8, .{ .float = .f64 });
    try gen.cvtDoubleToU64();
    try gen.storeSlot(-16, .rax);
    try gen.movRegReg(.rdi, .rax);
    try gen.callPatch(.print_u64_raw_call, 0);
    // frac = x - f64(whole) into [rbp-24]
    try gen.loadXmmSlot(0, -8, .{ .float = .f64 });
    try gen.bs(&.{ 0xf2, 0x48, 0x0f, 0x2a, 0x4d, 0xf0 }); // cvtsi2sd xmm1, [rbp-16]
    try gen.xmmArith(0x5c, 0, 1, .{ .float = .f64 });
    try gen.storeXmmSlot(-24, 0, .{ .float = .f64 });
    // frac == 0 -> done
    try gen.bs(&.{ 0x66, 0x0f, 0xef, 0xc9 });
    try gen.ucomi(.{ .float = .f64 }, 0, 1);
    try gen.jccPatch(0x4, .label, done_label);
    // Buffer at rsp: '.' then digits.
    try gen.movRegReg(.rbx, .rsp);
    try gen.bs(&.{ 0xc6, 0x03, 0x2e }); // mov byte [rbx], '.'
    try gen.bs(&.{ 0x48, 0xff, 0xc3 }); // inc rbx
    try gen.loadConstDouble(2, 10.0);
    try gen.xorZero(.r8);
    try gen.code.labels.put(emitter.allocator, loop_label, gen.pos());
    try gen.loadXmmSlot(0, -24, .{ .float = .f64 });
    try gen.bs(&.{ 0x66, 0x0f, 0xef, 0xc9 });
    try gen.ucomi(.{ .float = .f64 }, 0, 1);
    try gen.jccPatch(0x4, .label, done_digits_label); // je frac==0
    try gen.movRegImm(.rcx, 10);
    try gen.cmpReg(.r8, .rcx);
    try gen.jccPatch(0x3, .label, done_digits_label); // jae 10 digits
    try gen.xmmArith(0x59, 0, 2, .{ .float = .f64 }); // mulsd xmm0, xmm2(10)
    try gen.cvtDoubleToInt(.rax, 0);
    try gen.movRegReg(.rcx, .rax);
    try gen.cvtIntToDouble(1, .rcx);
    try gen.xmmArith(0x5c, 0, 1, .{ .float = .f64 });
    try gen.storeXmmSlot(-24, 0, .{ .float = .f64 });
    try gen.addRegImm8(.rcx, 48);
    try gen.bs(&.{ 0x88, 0x0b }); // mov [rbx], cl
    try gen.bs(&.{ 0x48, 0xff, 0xc3 }); // inc rbx
    try gen.bs(&.{ 0x49, 0xff, 0xc0 }); // inc r8
    try gen.jmpPatch(.label, loop_label);
    try gen.code.labels.put(emitter.allocator, done_digits_label, gen.pos());
    try gen.movRegReg(.rsi, .rsp);
    try gen.movRegReg(.rdx, .rbx);
    try gen.regReg(0x29, .rdx, .rsp);
    try gen.callPatch(.write_stdout_call, 0);
    try gen.code.labels.put(emitter.allocator, done_label, gen.pos());
    try gen.leaRodata(.rsi, rodata_newline);
    try gen.movRegImm(.rdx, 1);
    try gen.callPatch(.write_stdout_call, 0);
    try gen.bs(&.{ 0xc9, 0xc3 });
    try gen.code.labels.put(emitter.allocator, trap_label, gen.pos());
    try gen.leaRodata(.rsi, rodata_offsets[@backingInt(TrapKind.overflow)]);
    try gen.movRegImm(.rdx, 8);
    try gen.callPatch(.trap_call, 0);
    try gen.bs(&.{ 0xc9, 0xc3 });
    for (gen.code.patches.items) |*patch| {
        if (patch.kind != .label) continue;
        const target_pos = gen.code.labels.get(patch.target) orelse return error.InvalidIr;
        const disp: i32 = @intCast(@as(i64, target_pos) - (@as(i64, patch.pos) + 4));
        std.mem.writeInt(i32, gen.code.bytes.items[patch.pos..][0..4], disp, .little);
    }
    return gen.code;
}

fn emitTrapInvalidHostCall(gen: *FuncGen, trap_label: u32, done_label: u32) EmitError!void {
    try gen.jmpPatch(.label, trap_label);
    try gen.code.labels.put(gen.emitter.allocator, trap_label, gen.pos());
    try gen.leaRodata(.rsi, refl_invalid_hostcall_off);
    try gen.movRegImm(.rdx, 17);
    try gen.callPatch(.trap_call, 0);
    try gen.b(0xc3);
    try gen.code.labels.put(gen.emitter.allocator, done_label, gen.pos());
}

/// Kind-gated single-array load: rax = table[seq(id)] after translating id
/// in rdi and checking kind in `kinds` (metadata.Kind ordinals).
fn genReflKindLoad(emitter: *const Emitter, table: u32, kinds: []const u32) EmitError!FuncCode {
    var gen = FuncGen{ .emitter = emitter, .body = undefined, .local_disp = &.{}, .value_disp = &.{} };
    const trap_label = gen.next_label;
    gen.next_label += 1;
    const done_label = gen.next_label;
    gen.next_label += 1;
    try emitTranslateId(&gen, .rdi);
    try gen.movRegReg(.r10, .rax); // seq preserved across kind load
    try gen.movRegReg(.rcx, .rax);
    try gen.leaRodata(.rax, refl_kinds_off);
    try loadIdx8(&gen);
    for (kinds, 0..) |kind, i| {
        try gen.movRegImm(.rcx, kind);
        try gen.cmpReg(.rax, .rcx);
        if (i + 1 < kinds.len) {
            const next_label = gen.next_label;
            gen.next_label += 1;
            try gen.jccPatch(0x5, .label, next_label); // jne next kind
            try gen.jmpPatch(.label, done_label);
            try gen.code.labels.put(emitter.allocator, next_label, gen.pos());
        }
    }
    try gen.movRegImm(.rcx, kinds[kinds.len - 1]);
    try gen.cmpReg(.rax, .rcx);
    try gen.jccPatch(0x5, .label, trap_label); // jne trap
    try gen.code.labels.put(emitter.allocator, done_label, gen.pos());
    try gen.movRegReg(.rcx, .r10);
    try gen.leaRodata(.rax, table);
    try loadIdx8(&gen);
    try gen.b(0xc3);
    try emitTrapInvalidBlock(&gen, trap_label);
    return gen.code;
}

fn resolveLabelPatches(gen: *FuncGen) EmitError!void {
    for (gen.code.patches.items) |*patch| {
        if (patch.kind != .label) continue;
        const target_pos = gen.code.labels.get(patch.target) orelse return error.InvalidIr;
        const disp: i32 = @intCast(@as(i64, target_pos) - (@as(i64, patch.pos) + 4));
        std.mem.writeInt(i32, gen.code.bytes.items[patch.pos..][0..4], disp, .little);
    }
}

fn emitTrapInvalidBlock(gen: *FuncGen, trap_label: u32) EmitError!void {
    try gen.b(0xc3);
    try gen.code.labels.put(gen.emitter.allocator, trap_label, gen.pos());
    try gen.leaRodata(.rsi, refl_invalid_hostcall_off);
    try gen.movRegImm(.rdx, 17);
    try gen.callPatch(.trap_call, 0);
    try gen.b(0xc3);
    for (gen.code.patches.items) |*patch| {
        if (patch.kind != .label) continue;
        const target_pos = gen.code.labels.get(patch.target) orelse continue;
        const disp: i32 = @intCast(@as(i64, target_pos) - (@as(i64, patch.pos) + 4));
        std.mem.writeInt(i32, gen.code.bytes.items[patch.pos..][0..4], disp, .little);
    }
}

fn genReflRecordType(emitter: *const Emitter) EmitError!FuncCode {
    var gen = FuncGen{ .emitter = emitter, .body = undefined, .local_disp = &.{}, .value_disp = &.{} };
    if (refl_records_end == @backingInt(records.TypeId.record)) {
        try gen.leaRodata(.rsi, refl_invalid_hostcall_off);
        try gen.movRegImm(.rdx, 17);
        try gen.callPatch(.trap_call, 0);
    } else {
        try gen.movRegImm(.rax, @backingInt(records.TypeId.record));
    }
    try gen.b(0xc3);
    return gen.code;
}

fn genReflEnumType(emitter: *const Emitter) EmitError!FuncCode {
    var gen = FuncGen{ .emitter = emitter, .body = undefined, .local_disp = &.{}, .value_disp = &.{} };
    const trap_label = gen.next_label;
    gen.next_label += 1;
    try gen.movRegImm(.rcx, refl_enum_count);
    try gen.cmpReg(.rdi, .rcx);
    try gen.jccPatch(0x3, .label, trap_label); // jae trap
    try gen.movRegReg(.rax, .rdi);
    try gen.movRegImm(.rcx, records.enum_base);
    try gen.regReg(0x01, .rax, .rcx);
    try gen.b(0xc3);
    try emitTrapInvalidBlock(&gen, trap_label);
    return gen.code;
}

/// Variant field load: rax = table[variant_fields_start + index] where
/// variant identity comes from (id=v0 rdi, variant rsi, index rdx).
fn genReflVariantFieldLoad(emitter: *const Emitter, table: u32) EmitError!FuncCode {
    var gen = FuncGen{ .emitter = emitter, .body = undefined, .local_disp = &.{}, .value_disp = &.{} };
    const trap_label = gen.next_label;
    gen.next_label += 1;
    try emitTranslateId(&gen, .rdi);
    try emitValidateKind(&gen, @backingInt(metadata.Kind.enumeration), trap_label);
    try emitValidateBelowCount(&gen, .rsi, refl_counts_off, trap_label);
    try gen.movRegReg(.rcx, .r10);
    try gen.leaRodata(.rax, refl_starts_off);
    try loadIdx8(&gen); // rax = members.start (first variant seq)
    try gen.regReg(0x01, .rax, .rsi); // + variant (seq of the variant)
    try gen.movRegReg(.r11, .rax);
    try gen.movRegReg(.rcx, .r11);
    try gen.leaRodata(.rax, refl_var_counts_off);
    try loadIdx8(&gen); // rax = variant field count
    try gen.cmpReg(.rdx, .rax);
    try gen.jccPatch(0x3, .label, trap_label); // jae trap (index bound)
    try gen.movRegReg(.rcx, .r11);
    try gen.leaRodata(.rax, refl_var_starts_off);
    try loadIdx8(&gen); // rax = variant fields.start
    try gen.regReg(0x01, .rax, .rdx); // + index
    try gen.movRegReg(.rcx, .rax);
    try gen.leaRodata(.rax, table);
    try gen.bs(&.{ 0x48, 0x8b, 0x04, 0xc8 }); // mov rax, [rax+rcx*8]
    try gen.b(0xc3);
    try emitTrapInvalidBlock(&gen, trap_label);
    return gen.code;
}

fn genReflVariantFieldCount(emitter: *const Emitter) EmitError!FuncCode {
    var gen = FuncGen{ .emitter = emitter, .body = undefined, .local_disp = &.{}, .value_disp = &.{} };
    const trap_label = gen.next_label;
    gen.next_label += 1;
    try emitTranslateId(&gen, .rdi);
    try emitValidateKind(&gen, @backingInt(metadata.Kind.enumeration), trap_label);
    try emitValidateBelowCount(&gen, .rsi, refl_counts_off, trap_label);
    try gen.movRegReg(.rcx, .r10);
    try gen.leaRodata(.rax, refl_starts_off);
    try loadIdx8(&gen);
    try gen.regReg(0x01, .rax, .rsi);
    try gen.movRegReg(.rcx, .rax);
    try gen.leaRodata(.rax, refl_var_counts_off);
    try loadIdx8(&gen);
    try gen.b(0xc3);
    try emitTrapInvalidBlock(&gen, trap_label);
    return gen.code;
}

fn genReflVariantName(emitter: *const Emitter) EmitError!FuncCode {
    var gen = FuncGen{ .emitter = emitter, .body = undefined, .local_disp = &.{}, .value_disp = &.{} };
    const trap_label = gen.next_label;
    gen.next_label += 1;
    // sret=rdi, id=rsi, variant=rdx. Header from refl_var_names entry.
    try emitTranslateId(&gen, .rsi);
    try emitValidateKind(&gen, @backingInt(metadata.Kind.enumeration), trap_label);
    try emitValidateBelowCount(&gen, .rdx, refl_counts_off, trap_label);
    try gen.movRegReg(.rcx, .r10);
    try gen.leaRodata(.rax, refl_starts_off);
    try loadIdx8(&gen);
    try gen.regReg(0x01, .rax, .rdx);
    try gen.scaleReg(.rax, 16);
    try gen.leaRodata(.rcx, refl_var_names_off);
    try gen.regReg(0x01, .rcx, .rax);
    try gen.loadBaseDisp(.rdx, .rcx, 8);
    try gen.loadBaseDisp(.rax, .rcx, 0);
    try gen.leaRodata(.rcx, refl_blob_off);
    try gen.regReg(0x01, .rcx, .rax);
    try gen.storeBaseDisp(.rdi, 0, .rcx);
    try gen.storeBaseDisp(.rdi, 8, .rdx);
    try gen.b(0xc3);
    try emitTrapInvalidBlock(&gen, trap_label);
    return gen.code;
}

/// ?u64-returning lookups (type_tag / failure_payload_type) over sret.
/// mode: 0 = tag type table (absent on sentinel), 1 = fallible failure type.
fn genReflOptionalLookup(emitter: *const Emitter, mode: u8) EmitError!FuncCode {
    var gen = FuncGen{ .emitter = emitter, .body = undefined, .local_disp = &.{}, .value_disp = &.{} };
    const layout = try emitter.wrapperLayout(.{ .optional = .{ .integer = .u64 } });
    const done_label = gen.next_label;
    gen.next_label += 1;
    try gen.b(0x55);
    try gen.bs(&.{ 0x48, 0x89, 0xe5 });
    try gen.b(0x53); // push rbx (sret)
    try gen.bs(&.{ 0x48, 0x83, 0xec, 0x08 });
    try gen.movRegReg(.rbx, .rdi);
    // Translate first (memset setup clobbers rsi), keep seq in r12.
    try emitTranslateId(&gen, .rsi);
    try gen.movRegReg(.r12, .rax);
    try gen.movRegReg(.rdi, .rbx);
    try gen.xorZero(.rsi);
    try gen.movRegImm(.rdx, layout.size);
    try gen.callPatch(.memset_call, 0);
    if (mode == 0) {
        try gen.movRegReg(.rcx, .r12);
        try gen.leaRodata(.rax, refl_tagtypes_off);
        try loadIdx8(&gen);
        try gen.movRegImm(.rcx, @bitCast(@as(i64, -1)));
        try gen.cmpReg(.rax, .rcx);
        try gen.jccPatch(0x4, .label, done_label); // je absent
    } else {
        // kind must be fallible (7); otherwise absent.
        try gen.movRegReg(.rcx, .r12);
        try gen.leaRodata(.rax, refl_kinds_off);
        try loadIdx8(&gen);
        try gen.movRegImm(.rcx, 7);
        try gen.cmpReg(.rax, .rcx);
        try gen.jccPatch(0x5, .label, done_label); // jne absent
        try gen.movRegReg(.rcx, .r12);
        try gen.leaRodata(.rax, refl_failure_off);
        try loadIdx8(&gen);
    }
    try gen.storeBaseDisp(.rbx, @intCast(layout.payload_offset), .rax);
    try gen.movRegImm(.rcx, 1);
    try gen.storeTypedBase(.rbx, 0, .{ .integer = .u8 }, .rcx);
    try gen.code.labels.put(emitter.allocator, done_label, gen.pos());
    try gen.bs(&.{ 0x48, 0x83, 0xc4, 0x08 });
    try gen.b(0x5b);
    try gen.bs(&.{ 0xc9, 0xc3 });
    for (gen.code.patches.items) |*patch| {
        if (patch.kind != .label) continue;
        const target_pos = gen.code.labels.get(patch.target) orelse return error.InvalidIr;
        const disp: i32 = @intCast(@as(i64, target_pos) - (@as(i64, patch.pos) + 4));
        std.mem.writeInt(i32, gen.code.bytes.items[patch.pos..][0..4], disp, .little);
    }
    return gen.code;
}

/// Semantic kind predicates (is_integer_type / is_float_type): validate the
/// id via translation (traps on gaps like the host), then range-check the
/// original host id in rdi. Returns 1/0 in rax.
fn genReflPredicate(emitter: *const Emitter, lo: u64, hi: u64) EmitError!FuncCode {
    var gen = FuncGen{ .emitter = emitter, .body = undefined, .local_disp = &.{}, .value_disp = &.{} };
    const false_label = gen.next_label;
    gen.next_label += 1;
    try emitTranslateId(&gen, .rdi);
    try gen.movRegImm(.rcx, lo);
    try gen.cmpReg(.rdi, .rcx);
    try gen.jccPatch(0x2, .label, false_label); // jb below lo
    try gen.movRegImm(.rcx, hi + 1);
    try gen.cmpReg(.rdi, .rcx);
    try gen.jccPatch(0x3, .label, false_label); // jae above hi
    try gen.movRegImm(.rax, 1);
    try gen.b(0xc3);
    try gen.code.labels.put(emitter.allocator, false_label, gen.pos());
    try gen.xorZero(.rax);
    try gen.b(0xc3);
    try resolveLabelPatches(&gen);
    return gen.code;
}

/// Kind predicates over the descriptor kind table (record/enum/optional/
/// slice/array/pointer): translate (validates), load kind, compare against
/// any of `kinds`. Returns 1/0.
fn genReflKindPredicate(emitter: *const Emitter, kinds: []const u64) EmitError!FuncCode {
    var gen = FuncGen{ .emitter = emitter, .body = undefined, .local_disp = &.{}, .value_disp = &.{} };
    const true_label = gen.next_label;
    gen.next_label += 1;
    try emitTranslateId(&gen, .rdi);
    try gen.movRegReg(.rcx, .rax);
    try gen.leaRodata(.rax, refl_kinds_off);
    try loadIdx8(&gen);
    for (kinds) |kind| {
        try gen.movRegImm(.rcx, kind);
        try gen.cmpReg(.rax, .rcx);
        try gen.jccPatch(0x4, .label, true_label); // je
    }
    try gen.xorZero(.rax);
    try gen.b(0xc3);
    try gen.code.labels.put(emitter.allocator, true_label, gen.pos());
    try gen.movRegImm(.rax, 1);
    try gen.b(0xc3);
    try resolveLabelPatches(&gen);
    return gen.code;
}

/// variant_field_name over sret: id=rsi, variant=rdx, index=rcx (SysV third
/// integer arg is rdx... sret=rdi shifts: id=rsi, variant=rdx, index=rcx).
fn genReflVariantFieldName(emitter: *const Emitter, field_names: u32) EmitError!FuncCode {
    var gen = FuncGen{ .emitter = emitter, .body = undefined, .local_disp = &.{}, .value_disp = &.{} };
    const trap_label = gen.next_label;
    gen.next_label += 1;
    // seq(id) -> starts[seq] + variant -> var_starts[var] + index -> field entry.
    // Park the index (rcx) in r8 first: translation clobbers rcx.
    try gen.movRegReg(.r8, .rcx);
    try emitTranslateId(&gen, .rsi);
    try emitValidateKind(&gen, @backingInt(metadata.Kind.enumeration), trap_label);
    try emitValidateBelowCount(&gen, .rdx, refl_counts_off, trap_label);
    try gen.movRegReg(.rcx, .r10);
    try gen.leaRodata(.rax, refl_starts_off);
    try loadIdx8(&gen); // first variant seq (in rax)
    try gen.regReg(0x01, .rax, .rdx); // + variant
    try gen.movRegReg(.r11, .rax);
    try gen.movRegReg(.rcx, .r11);
    try gen.leaRodata(.rax, refl_var_counts_off);
    try loadIdx8(&gen); // rax = variant field count
    try gen.cmpReg(.r8, .rax);
    try gen.jccPatch(0x3, .label, trap_label); // jae trap (index bound)
    try gen.movRegReg(.rcx, .r11);
    try gen.leaRodata(.rax, refl_var_starts_off);
    try loadIdx8(&gen); // first field index (in rax)
    try gen.regReg(0x01, .rax, .r8); // + index
    try gen.scaleReg(.rax, 16);
    try gen.leaRodata(.rcx, field_names);
    try gen.regReg(0x01, .rcx, .rax);
    try gen.loadBaseDisp(.rdx, .rcx, 8); // len
    try gen.loadBaseDisp(.rax, .rcx, 0); // off
    try gen.leaRodata(.rcx, refl_blob_off);
    try gen.regReg(0x01, .rcx, .rax);
    try gen.storeBaseDisp(.rdi, 0, .rcx);
    try gen.storeBaseDisp(.rdi, 8, .rdx);
    try gen.b(0xc3);
    try emitTrapInvalidBlock(&gen, trap_label);
    return gen.code;
}

/// module_import_name(from, to) -> ?string over sret: presents the alias
/// under which module `from` imports module `to` ("" when from == to),
/// absent when not imported. Out-of-range modules trap invalid host call.
fn genReflImportName(emitter: *const Emitter) EmitError!FuncCode {
    var gen = FuncGen{ .emitter = emitter, .body = undefined, .local_disp = &.{}, .value_disp = &.{} };
    const layout = try emitter.wrapperLayout(.{ .optional = .string });
    const trap_label = gen.next_label;
    gen.next_label += 1;
    const loop_label = gen.next_label;
    gen.next_label += 1;
    const found_label = gen.next_label;
    gen.next_label += 1;
    const empty_label = gen.next_label;
    gen.next_label += 1;
    const done_label = gen.next_label;
    gen.next_label += 1;
    try gen.b(0x55);
    try gen.bs(&.{ 0x48, 0x89, 0xe5 });
    try gen.b(0x53); // push rbx (sret)
    try gen.bs(&.{ 0x48, 0x83, 0xec, 0x08 });
    try gen.movRegReg(.rbx, .rdi);
    try gen.movRegReg(.r12, .rsi); // from (callee-saved, survives memset)
    try gen.movRegReg(.r13, .rdx); // to
    try gen.movRegImm(.rcx, refl_module_count);
    try gen.cmpReg(.r12, .rcx);
    try gen.jccPatch(0x3, .label, trap_label); // jae trap
    try gen.cmpReg(.r13, .rcx);
    try gen.jccPatch(0x3, .label, trap_label); // jae trap
    try gen.movRegReg(.rdi, .rbx);
    try gen.xorZero(.rsi);
    try gen.movRegImm(.rdx, layout.size);
    try gen.callPatch(.memset_call, 0);
    try gen.cmpReg(.r12, .r13);
    try gen.jccPatch(0x4, .label, empty_label); // je same module -> ""
    try gen.movRegReg(.rcx, .r12);
    try gen.leaRodata(.rax, refl_mod_counts_off);
    try loadIdx8(&gen);
    try gen.movRegReg(.r9, .rax); // count
    try gen.movRegReg(.rcx, .r12);
    try gen.leaRodata(.rax, refl_mod_starts_off);
    try loadIdx8(&gen);
    try gen.movRegReg(.r10, .rax); // start
    try gen.xorZero(.r8); // i = 0
    try gen.code.labels.put(emitter.allocator, loop_label, gen.pos());
    try gen.cmpReg(.r8, .r9);
    try gen.jccPatch(0x3, .label, done_label); // jae absent (tag stays 0)
    try gen.movRegReg(.rcx, .r10);
    try gen.regReg(0x01, .rcx, .r8); // rcx = start + i
    try gen.leaRodata(.rax, refl_imp_to_off);
    try loadIdx8(&gen);
    try gen.cmpReg(.rax, .r13);
    try gen.jccPatch(0x4, .label, found_label); // je
    try gen.addRegImm8(.r8, 1);
    try gen.jmpPatch(.label, loop_label);
    try gen.code.labels.put(emitter.allocator, found_label, gen.pos());
    try gen.movRegReg(.rcx, .r10);
    try gen.regReg(0x01, .rcx, .r8);
    try gen.leaRodata(.rax, refl_imp_alias_off);
    try loadIdx8(&gen);
    try gen.storeBaseDisp(.rbx, @intCast(layout.payload_offset), .rax);
    try gen.movRegReg(.rcx, .r10);
    try gen.regReg(0x01, .rcx, .r8);
    try gen.leaRodata(.rax, refl_imp_alias_len_off);
    try loadIdx8(&gen);
    try gen.storeBaseDisp(.rbx, @intCast(layout.payload_offset + 8), .rax);
    try gen.movRegImm(.rcx, 1);
    try gen.storeTypedBase(.rbx, 0, .{ .integer = .u8 }, .rcx);
    try gen.jmpPatch(.label, done_label);
    try gen.code.labels.put(emitter.allocator, empty_label, gen.pos());
    try gen.leaRodata(.rax, rodata_empty);
    try gen.storeBaseDisp(.rbx, @intCast(layout.payload_offset), .rax);
    try gen.xorZero(.rax);
    try gen.storeBaseDisp(.rbx, @intCast(layout.payload_offset + 8), .rax);
    try gen.movRegImm(.rcx, 1);
    try gen.storeTypedBase(.rbx, 0, .{ .integer = .u8 }, .rcx);
    try gen.code.labels.put(emitter.allocator, done_label, gen.pos());
    try gen.bs(&.{ 0x48, 0x83, 0xc4, 0x08 });
    try gen.b(0x5b);
    try gen.bs(&.{ 0xc9, 0xc3 });
    try emitTrapInvalidBlock(&gen, trap_label);
    return gen.code;
}

fn genPrint(emitter: *const Emitter, signed: bool, newline: bool) EmitError!FuncCode {
    var gen = FuncGen{ .emitter = emitter, .body = undefined, .local_disp = &.{}, .value_disp = &.{} };
    const loop_label: u32 = 0;
    try gen.b(0x55);
    try gen.bs(&.{ 0x48, 0x89, 0xe5 }); // mov rbp, rsp
    try gen.bs(&.{ 0x48, 0x81, 0xec });
    try gen.imm32(32); // sub rsp, 32
    if (signed) {
        const positive_label: u32 = 1;
        try gen.testReg(.rdi);
        try gen.jccPatch(0xd, .label, positive_label); // jns
        try gen.rex(true, .rax, .rdi);
        try gen.bs(&.{ 0xf7, 0xdf }); // neg rdi (magnitude)
        // write '-': the helper clobbers rdi (fd arg), so park it on the stack.
        try gen.b(0x57); // push rdi
        try gen.leaRodata(.rsi, rodata_minus);
        try gen.movRegImm(.rdx, 1);
        try gen.callPatch(.write_stdout_call, 0);
        try gen.b(0x5f); // pop rdi
        try gen.code.labels.put(emitter.allocator, positive_label, gen.pos());
    }
    // rcx = rsp + 32 (end of buffer)
    try gen.movRegReg(.rcx, .rsp);
    try gen.addRegImm8(.rcx, 32);
    try gen.code.labels.put(emitter.allocator, loop_label, gen.pos());
    // rax=rdi; rdx=0; div r8(=10); digit dl -> store
    try gen.movRegReg(.rax, .rdi);
    try gen.xorZero(.rdx);
    try gen.movRegImm(.r8, 10);
    try gen.rex(true, .rax, .r8);
    try gen.bs(&.{ 0xf7, 0xf0 }); // div r8
    try gen.b(0x80);
    try gen.modrm(3, .rax, Reg.rdx.low()); // add dl, '0'
    try gen.b('0');
    try gen.bs(&.{ 0x48, 0xff, 0xc9 }); // dec rcx
    try gen.b(0x88);
    try gen.modrm(0, .rdx, Reg.rcx.low()); // mov [rcx], dl
    try gen.movRegReg(.rdi, .rax);
    // test rax,rax; jne loop -- but jne needs label target; the div used rdi as remaining
    // Recompute: loop condition on remaining in rdi (we moved quotient there), but loop top
    // expects value in rdi at entry only; subsequent iterations enter with rdi=quotient. OK.
    try gen.testReg(.rdi);
    try gen.jccPatch(0x5, .label, loop_label);
    // write(1, rcx, rsp+32-rcx): rsi=rcx; rdx = rsp+32-rcx; rax=1; rdi=1
    try gen.movRegReg(.rsi, .rcx);
    try gen.movRegReg(.rdx, .rsp);
    try gen.addRegImm8(.rdx, 32);
    try gen.regReg(0x29, .rdx, .rcx); // sub rdx, rcx (29: r/m -= reg)
    try gen.b(0xb8);
    try gen.imm32(1);
    try gen.bs(&.{ 0x48, 0xc7, 0xc7 });
    try gen.imm32(1);
    try gen.bs(&.{ 0x0f, 0x05 }); // syscall write buffer
    if (newline) {
        // write "\n": mov byte [rsp], 10; lea rsi,[rsp]; mov edx,1; mov eax,1; mov edi,1; syscall
        try gen.bs(&.{ 0xc6, 0x04, 0x24, 0x0a });
        try gen.movRegReg(.rsi, .rsp);
        try gen.movRegImm(.rdx, 1);
        try gen.b(0xb8);
        try gen.imm32(1);
        try gen.bs(&.{ 0x48, 0xc7, 0xc7 });
        try gen.imm32(1);
        try gen.bs(&.{ 0x0f, 0x05 });
    }
    try gen.bs(&.{ 0xc9, 0xc3 }); // leave; ret
    // Resolve label patches.
    for (gen.code.patches.items) |*patch| {
        if (patch.kind != .label) continue;
        const target_pos = gen.code.labels.get(patch.target) orelse return error.InvalidIr;
        const disp: i32 = @intCast(@as(i64, target_pos) - (@as(i64, patch.pos) + 4));
        std.mem.writeInt(i32, gen.code.bytes.items[patch.pos..][0..4], disp, .little);
    }
    // Patches and labels are retained: emitObject resolves func/rodata
    // patches later and FuncCode.deinit owns both lists.
    return gen.code;
}

fn genShim(emitter: *const Emitter, entry_result: ?sema.ScalarType) EmitError!FuncCode {
    var gen = FuncGen{ .emitter = emitter, .body = undefined, .local_disp = &.{}, .value_disp = &.{} };
    const result_ty = entry_result orelse .unit;
    const by_pointer = isByPointer(result_ty);
    const result_size: usize = if (by_pointer) try emitter.slotSize(result_ty) else 0;
    // String parameters of the entry procedure (argv marshaling); any other
    // parameter shape is unsupported in the shim.
    var param_tys: [6]sema.ScalarType = @splat(.unit);
    var param_count: usize = 0;
    if (emitter.module.procedures[0].body) |body| {
        for (body.instructions) |instruction| {
            if (instruction.operation != .parameter) continue;
            if (instruction.ty != .string) return error.UnsupportedIrOperation;
            param_tys[param_count] = instruction.ty;
            param_count += 1;
        }
    }
    _ = &param_tys;
    // Frame: push rbp; mov rbp,rsp; push rbx; push rdi(argc); push rsi(argv);
    // sub rsp, sub_amount. Slots: [rbp-8]=rbx, -16=argc, -24=argv, sret
    // buffer at -(24+result_size), string headers above it (16 bytes each).
    // sub_amount = align16(frame_bytes) + 8 keeps rsp 16-aligned at calls.
    const frame_bytes: usize = 24 + result_size + 16 * param_count;
    const sub_amount: u32 = @intCast(((frame_bytes + 15) & ~@as(usize, 15)) + 8);
    const buf_disp: i32 = -@as(i32, @intCast(24 + result_size));
    try gen.b(0x55);
    try gen.bs(&.{ 0x48, 0x89, 0xe5 });
    try gen.b(0x53); // push rbx
    try gen.b(0x57); // push rdi (argc)
    try gen.b(0x56); // push rsi (argv)
    try gen.bs(&.{ 0x48, 0x81, 0xec });
    try gen.imm32(@intCast(sub_amount));
    try gen.movRegImm(.rdi, 268435456); // 256 MiB arena reservation
    try gen.callPatch(.arena_init_call, 0);
    // Build string headers from argv slots; missing args become empty.
    for (0..param_count) |i| {
        const hdr_disp: i32 = buf_disp - @as(i32, @intCast(16 * (i + 1)));
        const empty_label: u32 = 100 + @as(u32, @intCast(i * 2));
        const next_label: u32 = 101 + @as(u32, @intCast(i * 2));
        try gen.loadSlot(.rax, -24); // argv
        try gen.loadBaseDisp(.rax, .rax, @as(i32, @intCast(8 * (i + 1))));
        try gen.testReg(.rax);
        try gen.jccPatch(0x4, .label, empty_label); // je missing
        try gen.movRegReg(.rcx, .rax);
        try gen.movRegReg(.rdi, .rax);
        try callLibc(&gen, 7); // strlen
        try gen.storeSlot(hdr_disp, .rcx);
        try gen.storeSlot(hdr_disp + 8, .rax);
        try gen.jmpPatch(.label, next_label);
        try gen.code.labels.put(emitter.allocator, empty_label, gen.pos());
        try gen.leaRodata(.rcx, rodata_empty);
        try gen.storeSlot(hdr_disp, .rcx);
        try gen.xorZero(.rax);
        try gen.storeSlot(hdr_disp + 8, .rax);
        try gen.code.labels.put(emitter.allocator, next_label, gen.pos());
    }
    if (by_pointer) try gen.leaSlot(.rdi, buf_disp);
    for (0..param_count) |i| {
        const hdr_disp: i32 = buf_disp - @as(i32, @intCast(16 * (i + 1)));
        try gen.leaSlot(arg_regs[@intFromBool(by_pointer) + i], hdr_disp);
    }
    try gen.callPatch(.func_call, 0);
    if (!by_pointer) try gen.movRegReg(.rbx, .rax);
    // Helper (inline closure as a block): print a scalar payload in rax.
    const printScalar = struct {
        fn call(g: *FuncGen, ty: sema.ScalarType) EmitError!void {
            if (ty == .float) {
                // rax holds the payload bits on the wrapper path.
                try g.movqToXmm(0, .rax);
                if (ty.float == .f32) try g.bs(&.{ 0xf3, 0x0f, 0x5a, 0xc0 }); // cvtss2sd xmm0, xmm0
                try g.callPatch(.print_f64_call, 0);
            } else if (ty == .boolean) {
                const false_label: u32 = 90;
                const done_label: u32 = 91;
                try g.testReg(.rax);
                try g.jccPatch(0x4, .label, false_label);
                try g.leaRodata(.rsi, rodata_true);
                try g.movRegImm(.rdx, 5);
                try g.callPatch(.write_stdout_call, 0);
                try g.jmpPatch(.label, done_label);
                try g.code.labels.put(g.emitter.allocator, false_label, g.pos());
                try g.leaRodata(.rsi, rodata_false);
                try g.movRegImm(.rdx, 6);
                try g.callPatch(.write_stdout_call, 0);
                try g.code.labels.put(g.emitter.allocator, done_label, g.pos());
            } else if (integerInfo(ty)) |info| {
                try g.movRegReg(.rdi, .rax);
                try g.callPatch(if (info.signed) .print_signed_call else .print_unsigned_call, 0);
            }
        }
    };
    if (by_pointer) {
        if (wrapperPayloadType(result_ty) != null or result_ty == .optional or result_ty == .fallible or result_ty == .fallible_optional) {
            const layout = try emitter.wrapperLayout(result_ty);
            const payload_ty = wrapperPayloadType(result_ty) orelse return error.UnsupportedIrOperation;
            const absent_label: u32 = 92;
            const present_label: u32 = 93;
            // tag byte at buffer offset 0; failure messages for fallible.
            try gen.loadTypedDisp(.rax, buf_disp, .{ .integer = .u8 });
            try gen.testReg(.rax);
            if (result_ty == .optional) {
                try gen.jccPatch(0x4, .label, absent_label); // je absent
            } else {
                // fallible: tag 0 = failure -> trap with the message payload.
                try gen.jccPatch(0x5, .label, present_label); // jne success
                try gen.loadSlot(.rsi, buf_disp + @as(i32, @intCast(layout.payload_offset)));
                try gen.loadSlot(.rdx, buf_disp + @as(i32, @intCast(layout.payload_offset)) + 8);
                try gen.callPatch(.trap_call, 0);
                try gen.code.labels.put(emitter.allocator, present_label, gen.pos());
            }
            if (payload_ty == .string) {
                try gen.loadSlot(.rsi, buf_disp + @as(i32, @intCast(layout.payload_offset)));
                try gen.loadSlot(.rdx, buf_disp + @as(i32, @intCast(layout.payload_offset)) + 8);
                try gen.callPatch(.write_stdout_call, 0);
                try gen.leaRodata(.rsi, rodata_newline);
                try gen.movRegImm(.rdx, 1);
                try gen.callPatch(.write_stdout_call, 0);
            } else {
                try gen.loadTypedDisp(.rax, buf_disp + @as(i32, @intCast(layout.payload_offset)), payload_ty);
                try printScalar.call(&gen, payload_ty);
            }
            if (result_ty == .optional) try gen.code.labels.put(emitter.allocator, absent_label, gen.pos());
        } else if (result_ty == .string) {
            try gen.loadSlot(.rsi, buf_disp);
            try gen.loadSlot(.rdx, buf_disp + 8);
            try gen.callPatch(.write_stdout_call, 0);
            try gen.leaRodata(.rsi, rodata_newline);
            try gen.movRegImm(.rdx, 1);
            try gen.callPatch(.write_stdout_call, 0);
        }
    } else if (result_ty == .float) {
        // Direct float result already sits in xmm0; widen f32 for print_f64.
        if (result_ty.float == .f32) try gen.bs(&.{ 0xf3, 0x0f, 0x5a, 0xc0 }); // cvtss2sd xmm0, xmm0
        try gen.callPatch(.print_f64_call, 0);
    } else {
        try printScalar.call(&gen, result_ty);
    }
    try gen.xorZero(.rax);
    try gen.bs(&.{ 0x48, 0x81, 0xc4 });
    try gen.imm32(@intCast(sub_amount));
    try gen.b(0x5e); // pop rsi
    try gen.b(0x5f); // pop rdi
    try gen.b(0x5b); // pop rbx
    try gen.bs(&.{ 0xc9, 0xc3 });
    for (gen.code.patches.items) |*patch| {
        if (patch.kind != .label) continue;
        const target_pos = gen.code.labels.get(patch.target) orelse return error.InvalidIr;
        const disp: i32 = @intCast(@as(i64, target_pos) - (@as(i64, patch.pos) + 4));
        std.mem.writeInt(i32, gen.code.bytes.items[patch.pos..][0..4], disp, .little);
    }
    return gen.code;
}

const Reloc = struct { offset: u32, sym: u32, addend: i64 };
const Sym = struct { name: []const u8, info: u8, shndx: u16, value: u64, size: u64 };

pub fn emitObject(allocator: std.mem.Allocator, module: *const ir.Module, writer: *std.Io.Writer) EmitError!void {
    try validateModule(module);
    const body_ordinals = try allocator.alloc(?usize, module.procedures.len);
    defer allocator.free(body_ordinals);
    var body_count: usize = 0;
    for (module.procedures, 0..) |entry, i| {
        if (entry.body != null) {
            body_ordinals[i] = body_count;
            body_count += 1;
        } else {
            body_ordinals[i] = null;
        }
    }
    const ext_needs = scanDefinedExterns(module);
    var next_helper = body_count + 14;
    var emitter: Emitter = .{
        .allocator = allocator,
        .module = module,
        .trap_index = body_count,
        .print_signed_index = body_count + 1,
        .print_unsigned_index = body_count + 2,
        .write_stdout_index = body_count + 3,
        .memcpy_index = body_count + 4,
        .memset_index = body_count + 5,
        .arena_init_index = body_count + 6,
        .arena_alloc_index = body_count + 7,
        .fill_index = body_count + 8,
        .memcmp_index = body_count + 9,
        .trim_index = body_count + 10,
        .lowercase_index = body_count + 11,
        .print_f64_index = body_count + 12,
        .print_raw_index = body_count + 13,
        .body_ordinals = body_ordinals,
        .types = module.program.checked.record_types,
    };
    if (ext_needs[0]) {
        emitter.read_text_index = next_helper;
        next_helper += 1;
    }
    if (ext_needs[1]) {
        emitter.write_text_index = next_helper;
        next_helper += 1;
    }
    if (ext_needs[2]) {
        emitter.print_text_index = next_helper;
        next_helper += 1;
    }
    if (ext_needs[3]) {
        emitter.print_bytes_index = next_helper;
        next_helper += 1;
    }
    if (ext_needs[4]) {
        emitter.eprint_text_index = next_helper;
        next_helper += 1;
    }
    if (ext_needs[5]) {
        emitter.eprint_bytes_index = next_helper;
        next_helper += 1;
    }
    const refl_needs = scanReflectionNeeds(module);
    if (refl_needs.contains(.find_type)) {
        emitter.refl_find_type_index = next_helper;
        next_helper += 1;
    }
    if (refl_needs.contains(.type_name)) {
        emitter.refl_type_name_index = next_helper;
        next_helper += 1;
    }
    if (refl_needs.contains(.type_size)) {
        emitter.refl_type_size_index = next_helper;
        next_helper += 1;
    }
    if (refl_needs.contains(.field_count)) {
        emitter.refl_field_count_index = next_helper;
        next_helper += 1;
    }
    if (refl_needs.contains(.field_offset)) {
        emitter.refl_field_offset_index = next_helper;
        next_helper += 1;
    }
    if (refl_needs.contains(.field_size)) {
        emitter.refl_field_size_index = next_helper;
        next_helper += 1;
    }
    if (refl_needs.contains(.field_name)) {
        emitter.refl_field_name_index = next_helper;
        next_helper += 1;
    }
    if (refl_needs.contains(.type_alignment)) {
        emitter.refl_alignment_index = next_helper;
        next_helper += 1;
    }
    const refl_assign = [_]struct { op: ReflectionOp, field: *?usize }{
        .{ .op = .record_type, .field = &emitter.refl_record_type_index },
        .{ .op = .field_type, .field = &emitter.refl_field_type_index },
        .{ .op = .pointer_pointee, .field = &emitter.refl_pointer_pointee_index },
        .{ .op = .slice_element, .field = &emitter.refl_slice_element_index },
        .{ .op = .enum_type, .field = &emitter.refl_enum_type_index },
        .{ .op = .enum_size, .field = &emitter.refl_enum_size_index },
        .{ .op = .enum_tag_type, .field = &emitter.refl_enum_tag_type_index },
        .{ .op = .enum_payload_offset, .field = &emitter.refl_enum_payload_offset_index },
        .{ .op = .variant_count, .field = &emitter.refl_variant_count_index },
        .{ .op = .variant_field_count, .field = &emitter.refl_variant_field_count_index },
        .{ .op = .variant_field_offset, .field = &emitter.refl_variant_field_offset_index },
        .{ .op = .variant_field_type, .field = &emitter.refl_variant_field_type_index },
        .{ .op = .variant_name, .field = &emitter.refl_variant_name_index },
        .{ .op = .wrapped_payload_type, .field = &emitter.refl_wrapped_payload_type_index },
        .{ .op = .wrapped_payload_offset, .field = &emitter.refl_wrapped_payload_offset_index },
        .{ .op = .type_tag, .field = &emitter.refl_type_tag_index },
        .{ .op = .failure_payload_type, .field = &emitter.refl_failure_payload_type_index },
        .{ .op = .is_integer_type, .field = &emitter.refl_is_integer_index },
        .{ .op = .is_float_type, .field = &emitter.refl_is_float_index },
        .{ .op = .is_bool_type, .field = &emitter.refl_is_bool_index },
        .{ .op = .is_string_type, .field = &emitter.refl_is_string_index },
        .{ .op = .is_record_type, .field = &emitter.refl_is_record_index },
        .{ .op = .is_enum_type, .field = &emitter.refl_is_enum_index },
        .{ .op = .is_optional_type, .field = &emitter.refl_is_optional_index },
        .{ .op = .is_slice_type, .field = &emitter.refl_is_slice_index },
        .{ .op = .is_array_type, .field = &emitter.refl_is_array_index },
        .{ .op = .array_element, .field = &emitter.refl_array_element_index },
        .{ .op = .variant_field_name, .field = &emitter.refl_variant_field_name_index },
        .{ .op = .is_signed_integer_type, .field = &emitter.refl_is_signed_index },
        .{ .op = .is_unsigned_integer_type, .field = &emitter.refl_is_unsigned_index },
        .{ .op = .is_pointer_type, .field = &emitter.refl_is_pointer_index },
        .{ .op = .type_module, .field = &emitter.refl_type_module_index },
        .{ .op = .module_import_name, .field = &emitter.refl_module_import_name_index },
    };
    for (refl_assign) |entry| {
        if (refl_needs.contains(entry.op)) {
            entry.field.* = next_helper;
            next_helper += 1;
        }
    }
    var field_sizes: u32 = 0;
    var field_names: u32 = 0;
    var field_data: u32 = 0;
    var alignments: u32 = 0;
    if (refl_needs.count() != 0) {
        // Descriptor tables in .rodata (sequential ids; records/primitives
        // match host TypeId backing values).
        var scratch = std.heap.ArenaAllocator.init(allocator);
        defer scratch.deinit();
        const tables = metadata.emit(scratch.allocator(), .native, module.program.checked.record_types) catch return error.UnsupportedIrOperation;
        refl_named_count = @backingInt(records.TypeId.record) + tables.record_count + tables.enum_count;
        refl_total_count = tables.types.len;
        refl_names_data_off = @intCast(emitter.rodata.items.len);
        var name_rels: std.ArrayList(u64) = .empty;
        defer name_rels.deinit(scratch.allocator());
        for (tables.types) |ty| {
            const name = ty.name.items(u8, tables.names);
            const abs_off = try emitter.appendRodata(name);
            try name_rels.append(scratch.allocator(), abs_off - refl_names_data_off);
        }
        var encoded: std.ArrayList(u8) = .empty;
        defer encoded.deinit(scratch.allocator());
        const sa = scratch.allocator();
        for (tables.types, name_rels.items) |ty, rel| {
            try encoded.appendSlice(sa, std.mem.asBytes(&rel));
            const len64: u64 = ty.name.count;
            try encoded.appendSlice(sa, std.mem.asBytes(&len64));
        }
        refl_names_off = try emitter.appendRodata(encoded.items);
        encoded.clearRetainingCapacity();
        for (tables.types) |ty| try encoded.appendSlice(sa, std.mem.asBytes(&ty.size));
        refl_sizes_off = try emitter.appendRodata(encoded.items);
        encoded.clearRetainingCapacity();
        for (tables.types) |ty| {
            const count64: u64 = ty.members.count;
            try encoded.appendSlice(sa, std.mem.asBytes(&count64));
        }
        refl_counts_off = try emitter.appendRodata(encoded.items);
        encoded.clearRetainingCapacity();
        for (tables.types) |ty| {
            const start64: u64 = ty.members.start;
            try encoded.appendSlice(sa, std.mem.asBytes(&start64));
        }
        refl_starts_off = try emitter.appendRodata(encoded.items);
        encoded.clearRetainingCapacity();
        for (tables.fields) |field| try encoded.appendSlice(sa, std.mem.asBytes(&field.offset));
        refl_fields_off = try emitter.appendRodata(encoded.items);
        if (refl_needs.contains(.field_size)) {
            encoded.clearRetainingCapacity();
            for (tables.fields) |field| try encoded.appendSlice(sa, std.mem.asBytes(&field.size));
            field_sizes = try emitter.appendRodata(encoded.items);
        }
        refl_blob_off = try emitter.appendRodata(tables.names);
        field_data = refl_blob_off;
        if (refl_needs.contains(.field_name) or refl_needs.contains(.variant_field_name)) {
            encoded.clearRetainingCapacity();
            for (tables.fields) |field| {
                const entry = [2]u64{ field.name.start, field.name.count };
                try encoded.appendSlice(sa, std.mem.asBytes(&entry));
            }
            field_names = try emitter.appendRodata(encoded.items);
        }
        if (refl_needs.contains(.type_alignment)) {
            encoded.clearRetainingCapacity();
            for (tables.types) |ty| {
                const alignment: u64 = ty.alignment;
                try encoded.appendSlice(sa, std.mem.asBytes(&alignment));
            }
            alignments = try emitter.appendRodata(encoded.items);
        }
        refl_string_off = try emitter.appendRodata("string");
        refl_invalid_hostcall_off = try emitter.appendRodata("invalid host call");
        refl_records_end = @backingInt(records.TypeId.record) + tables.record_count;
        refl_enums_end = refl_records_end + tables.enum_count;
        refl_pointers_end = refl_enums_end + tables.pointer_count;
        refl_slices_end = refl_pointers_end + tables.slice_count;
        refl_arrays_end = refl_slices_end + tables.array_count;
        refl_enum_count = tables.enum_count;
        refl_pointer_count = tables.pointer_count;
        refl_slice_count = tables.slice_count;
        refl_array_count = tables.array_count;
        refl_wrapper_count = tables.wrapper_count;
        encoded.clearRetainingCapacity();
        for (tables.types) |ty| {
            const kind64: u64 = @backingInt(ty.kind);
            try encoded.appendSlice(sa, std.mem.asBytes(&kind64));
        }
        refl_kinds_off = try emitter.appendRodata(encoded.items);
        encoded.clearRetainingCapacity();
        for (tables.types) |ty| {
            const module64: u64 = ty.module;
            try encoded.appendSlice(sa, std.mem.asBytes(&module64));
        }
        refl_modules_off = try emitter.appendRodata(encoded.items);
        encoded.clearRetainingCapacity();
        for (tables.types) |ty| {
            const related: u64 = @backingInt(ty.related_type);
            try encoded.appendSlice(sa, std.mem.asBytes(&related));
        }
        refl_related_off = try emitter.appendRodata(encoded.items);
        encoded.clearRetainingCapacity();
        for (tables.types) |ty| {
            const failure: u64 = @backingInt(ty.failure_type);
            try encoded.appendSlice(sa, std.mem.asBytes(&failure));
        }
        refl_failure_off = try emitter.appendRodata(encoded.items);
        encoded.clearRetainingCapacity();
        for (tables.types) |ty| {
            const tag: u64 = if (ty.tagType()) |tag_id| @backingInt(tag_id) else std.math.maxInt(u64);
            try encoded.appendSlice(sa, std.mem.asBytes(&tag));
        }
        refl_tagtypes_off = try emitter.appendRodata(encoded.items);
        encoded.clearRetainingCapacity();
        for (tables.types) |ty| try encoded.appendSlice(sa, std.mem.asBytes(&ty.payload_offset));
        refl_payload_offs_off = try emitter.appendRodata(encoded.items);
        encoded.clearRetainingCapacity();
        for (tables.variants) |variant| {
            const start64: u64 = variant.fields.start;
            try encoded.appendSlice(sa, std.mem.asBytes(&start64));
        }
        refl_var_starts_off = try emitter.appendRodata(encoded.items);
        encoded.clearRetainingCapacity();
        for (tables.variants) |variant| {
            const count64: u64 = variant.fields.count;
            try encoded.appendSlice(sa, std.mem.asBytes(&count64));
        }
        refl_var_counts_off = try emitter.appendRodata(encoded.items);
        encoded.clearRetainingCapacity();
        for (tables.variants) |variant| {
            const entry = [2]u64{ variant.name.start, variant.name.count };
            try encoded.appendSlice(sa, std.mem.asBytes(&entry));
        }
        refl_var_names_off = try emitter.appendRodata(encoded.items);
        encoded.clearRetainingCapacity();
        for (tables.fields) |field| {
            const field_ty: u64 = @backingInt(field.type_id);
            try encoded.appendSlice(sa, std.mem.asBytes(&field_ty));
        }
        refl_field_types_off = try emitter.appendRodata(encoded.items);
        // Module import tables for module_import_name: per-module starts/
        // counts plus parallel (to_module, alias_off, alias_len) entries.
        refl_module_count = module.program.forest.modules.len;
        var mod_starts: std.ArrayList(u64) = .empty;
        defer mod_starts.deinit(sa);
        var mod_counts: std.ArrayList(u64) = .empty;
        defer mod_counts.deinit(sa);
        var imp_to: std.ArrayList(u64) = .empty;
        defer imp_to.deinit(sa);
        var imp_alias_off: std.ArrayList(u64) = .empty;
        defer imp_alias_off.deinit(sa);
        var imp_alias_len: std.ArrayList(u64) = .empty;
        defer imp_alias_len.deinit(sa);
        for (module.program.forest.modules) |mod| {
            try mod_starts.append(sa, imp_to.items.len);
            try mod_counts.append(sa, mod.imports.len);
            for (mod.imports) |entry| {
                try imp_to.append(sa, entry.module);
                const abs_off = try emitter.appendRodata(entry.alias);
                try imp_alias_off.append(sa, abs_off);
                try imp_alias_len.append(sa, entry.alias.len);
            }
        }
        encoded.clearRetainingCapacity();
        for (mod_starts.items) |v| try encoded.appendSlice(sa, std.mem.asBytes(&v));
        refl_mod_starts_off = try emitter.appendRodata(encoded.items);
        encoded.clearRetainingCapacity();
        for (mod_counts.items) |v| try encoded.appendSlice(sa, std.mem.asBytes(&v));
        refl_mod_counts_off = try emitter.appendRodata(encoded.items);
        encoded.clearRetainingCapacity();
        for (imp_to.items) |v| try encoded.appendSlice(sa, std.mem.asBytes(&v));
        refl_imp_to_off = try emitter.appendRodata(encoded.items);
        encoded.clearRetainingCapacity();
        for (imp_alias_off.items) |v| try encoded.appendSlice(sa, std.mem.asBytes(&v));
        refl_imp_alias_off = try emitter.appendRodata(encoded.items);
        encoded.clearRetainingCapacity();
        for (imp_alias_len.items) |v| try encoded.appendSlice(sa, std.mem.asBytes(&v));
        refl_imp_alias_len_off = try emitter.appendRodata(encoded.items);
    }

    // Rodata layout (owned by the emitter so codegen can append literals).
    const rodata = &emitter.rodata;
    defer rodata.deinit(allocator);
    for (Emitter.rodata_msgs, 0..) |msg, i| {
        rodata_offsets[i] = @intCast(rodata.items.len);
        try rodata.appendSlice(allocator, msg);
    }
    rodata_true = @intCast(rodata.items.len);
    try rodata.appendSlice(allocator, "true\n");
    rodata_false = @intCast(rodata.items.len);
    try rodata.appendSlice(allocator, "false\n");
    rodata_minus = @intCast(rodata.items.len);
    try rodata.append(allocator, '-');
    rodata_oom = @intCast(rodata.items.len);
    try rodata.appendSlice(allocator, "out of memory\n");
    rodata_newline = @intCast(rodata.items.len);
    try rodata.append(allocator, '\n');
    rodata_rb = @intCast(rodata.items.len);
    try rodata.appendSlice(allocator, "rb\x00");
    rodata_wb = @intCast(rodata.items.len);
    try rodata.appendSlice(allocator, "wb\x00");
    rodata_invalid_path = @intCast(rodata.items.len);
    try rodata.appendSlice(allocator, "invalid file path");
    rodata_openfail_suffix = @intCast(rodata.items.len);
    try rodata.appendSlice(allocator, ": OpenFailed");
    rodata_empty = @intCast(rodata.items.len);
    try rodata.append(allocator, 0);

    var funcs: std.ArrayList(FuncCode) = .empty;
    defer {
        for (funcs.items) |*func| func.deinit(allocator);
        funcs.deinit(allocator);
    }
    for (module.procedures) |entry| {
        if (entry.body) |body| {
            var gen = try makeGen(&emitter, body);
            // Block-scope defer: frees slot tables and maps at iteration end.
            // gen.code ownership moves into funcs (reset to empty so the
            // deferred deinit does not free the transferred buffers).
            defer gen.deinit();
            try gen.generate();
            try funcs.append(allocator, gen.code);
            gen.code = .{};
        }
    }
    try funcs.append(allocator, try genTrap(&emitter));
    try funcs.append(allocator, try genPrint(&emitter, true, true));
    try funcs.append(allocator, try genPrint(&emitter, false, true));
    try funcs.append(allocator, try genWriteStdout(&emitter));
    try funcs.append(allocator, try genMemcpy(&emitter));
    try funcs.append(allocator, try genMemset(&emitter));
    try funcs.append(allocator, try genArenaInit(&emitter));
    try funcs.append(allocator, try genArenaAlloc(&emitter));
    try funcs.append(allocator, try genFill(&emitter));
    try funcs.append(allocator, try genMemcmp(&emitter));
    try funcs.append(allocator, try genTrim(&emitter));
    try funcs.append(allocator, try genLowercase(&emitter));
    try funcs.append(allocator, try genPrintF64(&emitter));
    try funcs.append(allocator, try genPrint(&emitter, false, false)); // raw unsigned, no newline (for print_f64)
    if (emitter.read_text_index != null) try funcs.append(allocator, try genReadText(&emitter));
    if (emitter.write_text_index != null) try funcs.append(allocator, try genWriteText(&emitter));
    if (emitter.print_text_index != null) try funcs.append(allocator, try genPrintExt(&emitter, 1));
    if (emitter.print_bytes_index != null) try funcs.append(allocator, try genPrintExt(&emitter, 1));
    if (emitter.eprint_text_index != null) try funcs.append(allocator, try genPrintExt(&emitter, 2));
    if (emitter.eprint_bytes_index != null) try funcs.append(allocator, try genPrintExt(&emitter, 2));
    if (emitter.refl_find_type_index != null) try funcs.append(allocator, try genReflFindType(&emitter));
    if (emitter.refl_type_name_index != null) try funcs.append(allocator, try genReflName(&emitter, refl_names_off, refl_names_data_off, false));
    if (emitter.refl_type_size_index != null) try funcs.append(allocator, try genReflArrayLoad(&emitter, refl_sizes_off));
    if (emitter.refl_field_count_index != null) try funcs.append(allocator, try genReflFieldCount(&emitter));
    if (emitter.refl_field_offset_index != null) try funcs.append(allocator, try genReflFieldLoad(&emitter, refl_fields_off));
    if (emitter.refl_field_size_index != null) try funcs.append(allocator, try genReflFieldLoad(&emitter, field_sizes));
    if (emitter.refl_field_name_index != null) try funcs.append(allocator, try genReflName(&emitter, field_names, field_data, true));
    if (emitter.refl_alignment_index != null) try funcs.append(allocator, try genReflArrayLoad(&emitter, alignments));
    if (emitter.refl_record_type_index != null) try funcs.append(allocator, try genReflRecordType(&emitter));
    if (emitter.refl_field_type_index != null) try funcs.append(allocator, try genReflFieldLoad(&emitter, refl_field_types_off));
    if (emitter.refl_pointer_pointee_index != null) try funcs.append(allocator, try genReflKindLoad(&emitter, refl_related_off, &.{ 3, 4 }));
    if (emitter.refl_slice_element_index != null) try funcs.append(allocator, try genReflKindLoad(&emitter, refl_related_off, &.{5}));
    if (emitter.refl_enum_type_index != null) try funcs.append(allocator, try genReflEnumType(&emitter));
    if (emitter.refl_enum_size_index != null) try funcs.append(allocator, try genReflKindLoad(&emitter, refl_sizes_off, &.{2}));
    if (emitter.refl_enum_tag_type_index != null) try funcs.append(allocator, try genReflKindLoad(&emitter, refl_related_off, &.{2}));
    if (emitter.refl_enum_payload_offset_index != null) try funcs.append(allocator, try genReflKindLoad(&emitter, refl_payload_offs_off, &.{2}));
    if (emitter.refl_variant_count_index != null) try funcs.append(allocator, try genReflKindLoad(&emitter, refl_counts_off, &.{2}));
    if (emitter.refl_variant_field_count_index != null) try funcs.append(allocator, try genReflVariantFieldCount(&emitter));
    if (emitter.refl_variant_field_offset_index != null) try funcs.append(allocator, try genReflVariantFieldLoad(&emitter, refl_fields_off));
    if (emitter.refl_variant_field_type_index != null) try funcs.append(allocator, try genReflVariantFieldLoad(&emitter, refl_field_types_off));
    if (emitter.refl_variant_name_index != null) try funcs.append(allocator, try genReflVariantName(&emitter));
    if (emitter.refl_wrapped_payload_type_index != null) try funcs.append(allocator, try genReflKindLoad(&emitter, refl_related_off, &.{ 6, 7 }));
    if (emitter.refl_wrapped_payload_offset_index != null) try funcs.append(allocator, try genReflKindLoad(&emitter, refl_payload_offs_off, &.{ 6, 7 }));
    if (emitter.refl_type_tag_index != null) try funcs.append(allocator, try genReflOptionalLookup(&emitter, 0));
    if (emitter.refl_failure_payload_type_index != null) try funcs.append(allocator, try genReflOptionalLookup(&emitter, 1));
    if (emitter.refl_is_integer_index != null) try funcs.append(allocator, try genReflPredicate(&emitter, @backingInt(records.TypeId.i8), @backingInt(records.TypeId.u64)));
    if (emitter.refl_is_float_index != null) try funcs.append(allocator, try genReflPredicate(&emitter, @backingInt(records.TypeId.f32), @backingInt(records.TypeId.f64)));
    if (emitter.refl_is_bool_index != null) try funcs.append(allocator, try genReflPredicate(&emitter, @backingInt(records.TypeId.boolean), @backingInt(records.TypeId.boolean)));
    if (emitter.refl_is_string_index != null) try funcs.append(allocator, try genReflPredicate(&emitter, @backingInt(records.TypeId.string), @backingInt(records.TypeId.string)));
    if (emitter.refl_is_signed_index != null) try funcs.append(allocator, try genReflPredicate(&emitter, @backingInt(records.TypeId.i8), @backingInt(records.TypeId.i64)));
    if (emitter.refl_is_unsigned_index != null) try funcs.append(allocator, try genReflPredicate(&emitter, @backingInt(records.TypeId.u8), @backingInt(records.TypeId.u64)));
    if (emitter.refl_is_record_index != null) try funcs.append(allocator, try genReflKindPredicate(&emitter, &.{@backingInt(metadata.Kind.record)}));
    if (emitter.refl_is_enum_index != null) try funcs.append(allocator, try genReflKindPredicate(&emitter, &.{@backingInt(metadata.Kind.enumeration)}));
    if (emitter.refl_is_optional_index != null) try funcs.append(allocator, try genReflKindPredicate(&emitter, &.{@backingInt(metadata.Kind.optional)}));
    if (emitter.refl_is_slice_index != null) try funcs.append(allocator, try genReflKindPredicate(&emitter, &.{@backingInt(metadata.Kind.slice)}));
    if (emitter.refl_is_array_index != null) try funcs.append(allocator, try genReflKindPredicate(&emitter, &.{@backingInt(metadata.Kind.array)}));
    if (emitter.refl_is_pointer_index != null) try funcs.append(allocator, try genReflKindPredicate(&emitter, &.{ @backingInt(metadata.Kind.single_pointer), @backingInt(metadata.Kind.many_pointer) }));
    if (emitter.refl_array_element_index != null) try funcs.append(allocator, try genReflKindLoad(&emitter, refl_related_off, &.{8}));
    if (emitter.refl_variant_field_name_index != null) try funcs.append(allocator, try genReflVariantFieldName(&emitter, field_names));
    if (emitter.refl_type_module_index != null) try funcs.append(allocator, try genReflArrayLoad(&emitter, refl_modules_off));
    if (emitter.refl_module_import_name_index != null) try funcs.append(allocator, try genReflImportName(&emitter));
    const entry_result = if (module.procedures[0].body) |body| body.result_type else null;
    try funcs.append(allocator, try genShim(&emitter, entry_result));

    // Layout: align each function to 16 within .text.
    const func_offsets = try allocator.alloc(u32, funcs.items.len);
    defer allocator.free(func_offsets);
    var text_size: u32 = 0;
    for (funcs.items, 0..) |*func, i| {
        text_size = @intCast((@as(usize, text_size) + 15) & ~@as(usize, 15));
        func_offsets[i] = text_size;
        text_size += @intCast(func.bytes.items.len);
    }
    const trap_offset = func_offsets[emitter.trap_index];
    const print_signed_offset = func_offsets[emitter.print_signed_index];
    const print_unsigned_offset = func_offsets[emitter.print_unsigned_index];
    const write_stdout_offset = func_offsets[emitter.write_stdout_index];
    const memcpy_offset = func_offsets[emitter.memcpy_index];
    const memset_offset = func_offsets[emitter.memset_index];
    const arena_alloc_offset = func_offsets[emitter.arena_alloc_index];
    const shim_index = funcs.items.len - 1;

    // Extern symbols in module order, named like the LLVM backend's.
    // Defined-natively externals become global defined symbols instead;
    // libc names follow for the file helpers' relocations.
    var extern_names: std.ArrayList([]const u8) = .empty;
    defer extern_names.deinit(allocator);
    for (module.procedures) |entry| {
        if (entry.body != null) continue;
        if (emitter.nativeExtIndex(module.program.forest.spelling(entry.declaration)) != null) continue;
        try extern_names.append(allocator, try std.fmt.allocPrint(allocator, "ko_ext_{s}", .{module.program.forest.spelling(entry.declaration)}));
    }
    emitter.libc_base = @intCast(extern_names.items.len);
    var entry_param_count: usize = 0;
    if (module.procedures[0].body) |body| {
        for (body.instructions) |instruction| {
            if (instruction.operation == .parameter) entry_param_count += 1;
        }
    }
    if (ext_needs[0] or ext_needs[1] or entry_param_count > 0) {
        for (libc_names) |libc_name| {
            try extern_names.append(allocator, try allocator.dupe(u8, libc_name));
        }
    }
    defer for (extern_names.items) |name| allocator.free(name);

    var relocs: std.ArrayList(Reloc) = .empty;
    defer relocs.deinit(allocator);

    // Symbol table: 0 null, 1 .text, 2 .rodata, 3 .bss, locals, then globals
    // (user funcs, main shim, defined externals), then undefined externs.
    const first_global: u32 = 4 + 14;
    var syms: std.ArrayList(Sym) = .empty;
    defer syms.deinit(allocator);
    try syms.append(allocator, .{ .name = "", .info = 0, .shndx = 0, .value = 0, .size = 0 });
    try syms.append(allocator, .{ .name = "", .info = 0x03, .shndx = 1, .value = 0, .size = 0 });
    try syms.append(allocator, .{ .name = "", .info = 0x03, .shndx = 3, .value = 0, .size = 0 });
    try syms.append(allocator, .{ .name = "", .info = 0x03, .shndx = 4, .value = 0, .size = 0 });
    const local_funcs = [_]struct { name: []const u8, idx: usize }{
        .{ .name = "ko_trap", .idx = emitter.trap_index },
        .{ .name = "ko_print_signed", .idx = emitter.print_signed_index },
        .{ .name = "ko_print_unsigned", .idx = emitter.print_unsigned_index },
        .{ .name = "ko_write_stdout", .idx = emitter.write_stdout_index },
        .{ .name = "ko_memcpy", .idx = emitter.memcpy_index },
        .{ .name = "ko_memset", .idx = emitter.memset_index },
        .{ .name = "ko_arena_init", .idx = emitter.arena_init_index },
        .{ .name = "ko_arena_alloc", .idx = emitter.arena_alloc_index },
        .{ .name = "ko_fill", .idx = emitter.fill_index },
        .{ .name = "ko_memcmp", .idx = emitter.memcmp_index },
        .{ .name = "ko_trim", .idx = emitter.trim_index },
        .{ .name = "ko_lowercase", .idx = emitter.lowercase_index },
        .{ .name = "ko_print_f64", .idx = emitter.print_f64_index },
        .{ .name = "ko_print_u64_raw", .idx = emitter.print_raw_index },
    };
    for (local_funcs) |lf| {
        try syms.append(allocator, .{ .name = lf.name, .info = 0x02, .shndx = 1, .value = func_offsets[lf.idx], .size = @intCast(funcs.items[lf.idx].bytes.items.len) });
    }
    var owned_names: std.ArrayList([]const u8) = .empty;
    defer owned_names.deinit(allocator);
    defer for (owned_names.items) |owned| allocator.free(owned);
    for (module.procedures, 0..) |entry, i| {
        if (entry.body == null) continue;
        const name = try emitter.functionName(entry.declaration, allocator);
        try owned_names.append(allocator, name);
        const ord = body_ordinals[i].?;
        try syms.append(allocator, .{ .name = name, .info = 0x12, .shndx = 1, .value = func_offsets[ord], .size = @intCast(funcs.items[ord].bytes.items.len) });
    }
    const defined_exts = [_]struct { name: []const u8, idx: ?usize }{
        .{ .name = "ko_ext_read_text", .idx = emitter.read_text_index },
        .{ .name = "ko_ext_write_text", .idx = emitter.write_text_index },
        .{ .name = "ko_ext_print_text", .idx = emitter.print_text_index },
        .{ .name = "ko_ext_print_bytes", .idx = emitter.print_bytes_index },
        .{ .name = "ko_ext_eprint_text", .idx = emitter.eprint_text_index },
        .{ .name = "ko_ext_eprint_bytes", .idx = emitter.eprint_bytes_index },
        .{ .name = "ko_ext_find_type", .idx = emitter.refl_find_type_index },
        .{ .name = "ko_ext_type_name", .idx = emitter.refl_type_name_index },
        .{ .name = "ko_ext_type_size", .idx = emitter.refl_type_size_index },
        .{ .name = "ko_ext_field_count", .idx = emitter.refl_field_count_index },
        .{ .name = "ko_ext_field_offset", .idx = emitter.refl_field_offset_index },
        .{ .name = "ko_ext_field_size", .idx = emitter.refl_field_size_index },
        .{ .name = "ko_ext_field_name", .idx = emitter.refl_field_name_index },
        .{ .name = "ko_ext_type_alignment", .idx = emitter.refl_alignment_index },
        .{ .name = "ko_ext_record_type", .idx = emitter.refl_record_type_index },
        .{ .name = "ko_ext_field_type", .idx = emitter.refl_field_type_index },
        .{ .name = "ko_ext_pointer_pointee", .idx = emitter.refl_pointer_pointee_index },
        .{ .name = "ko_ext_slice_element", .idx = emitter.refl_slice_element_index },
        .{ .name = "ko_ext_enum_type", .idx = emitter.refl_enum_type_index },
        .{ .name = "ko_ext_enum_size", .idx = emitter.refl_enum_size_index },
        .{ .name = "ko_ext_enum_tag_type", .idx = emitter.refl_enum_tag_type_index },
        .{ .name = "ko_ext_enum_payload_offset", .idx = emitter.refl_enum_payload_offset_index },
        .{ .name = "ko_ext_variant_count", .idx = emitter.refl_variant_count_index },
        .{ .name = "ko_ext_variant_field_count", .idx = emitter.refl_variant_field_count_index },
        .{ .name = "ko_ext_variant_field_offset", .idx = emitter.refl_variant_field_offset_index },
        .{ .name = "ko_ext_variant_field_type", .idx = emitter.refl_variant_field_type_index },
        .{ .name = "ko_ext_variant_name", .idx = emitter.refl_variant_name_index },
        .{ .name = "ko_ext_wrapped_payload_type", .idx = emitter.refl_wrapped_payload_type_index },
        .{ .name = "ko_ext_wrapped_payload_offset", .idx = emitter.refl_wrapped_payload_offset_index },
        .{ .name = "ko_ext_type_tag", .idx = emitter.refl_type_tag_index },
        .{ .name = "ko_ext_failure_payload_type", .idx = emitter.refl_failure_payload_type_index },
        .{ .name = "ko_ext_is_integer_type", .idx = emitter.refl_is_integer_index },
        .{ .name = "ko_ext_is_float_type", .idx = emitter.refl_is_float_index },
        .{ .name = "ko_ext_is_bool_type", .idx = emitter.refl_is_bool_index },
        .{ .name = "ko_ext_is_string_type", .idx = emitter.refl_is_string_index },
        .{ .name = "ko_ext_is_record_type", .idx = emitter.refl_is_record_index },
        .{ .name = "ko_ext_is_enum_type", .idx = emitter.refl_is_enum_index },
        .{ .name = "ko_ext_is_optional_type", .idx = emitter.refl_is_optional_index },
        .{ .name = "ko_ext_is_slice_type", .idx = emitter.refl_is_slice_index },
        .{ .name = "ko_ext_is_array_type", .idx = emitter.refl_is_array_index },
        .{ .name = "ko_ext_array_element", .idx = emitter.refl_array_element_index },
        .{ .name = "ko_ext_variant_field_name", .idx = emitter.refl_variant_field_name_index },
        .{ .name = "ko_ext_is_signed_integer_type", .idx = emitter.refl_is_signed_index },
        .{ .name = "ko_ext_is_unsigned_integer_type", .idx = emitter.refl_is_unsigned_index },
        .{ .name = "ko_ext_is_pointer_type", .idx = emitter.refl_is_pointer_index },
        .{ .name = "ko_ext_type_module", .idx = emitter.refl_type_module_index },
        .{ .name = "ko_ext_module_import_name", .idx = emitter.refl_module_import_name_index },
    };
    for (defined_exts) |defined| {
        const idx = defined.idx orelse continue;
        try syms.append(allocator, .{ .name = defined.name, .info = 0x12, .shndx = 1, .value = func_offsets[idx], .size = @intCast(funcs.items[idx].bytes.items.len) });
    }
    try syms.append(allocator, .{ .name = "main", .info = 0x12, .shndx = 1, .value = func_offsets[shim_index], .size = @intCast(funcs.items[shim_index].bytes.items.len) });
    const extern_sym_base: u32 = @intCast(syms.items.len);
    for (extern_names.items) |name| {
        try syms.append(allocator, .{ .name = name, .info = 0x10, .shndx = 0, .value = 0, .size = 0 });
    }

    // Resolve cross-function patches and collect relocations.
    for (funcs.items, 0..) |*func, fi| {
        for (func.patches.items) |patch| {
            const global_pos = func_offsets[fi] + patch.pos;
            switch (patch.kind) {
                .func_call => {
                    if (patch.target >= FuncGen.extern_bias) {
                        // External: reloc against its symbol.
                        const entry_idx = patch.target - FuncGen.extern_bias;
                        var ordinal: u32 = 0;
                        for (module.procedures[0..entry_idx]) |entry| {
                            if (entry.body == null and emitter.nativeExtIndex(module.program.forest.spelling(entry.declaration)) == null) ordinal += 1;
                        }
                        try relocs.append(allocator, .{ .offset = global_pos, .sym = extern_sym_base + ordinal, .addend = -4 });
                    } else {
                        const target_pos = func_offsets[patch.target];
                        const disp: i32 = @intCast(@as(i64, target_pos) - (@as(i64, global_pos) + 4));
                        std.mem.writeInt(i32, func.bytes.items[patch.pos..][0..4], disp, .little);
                    }
                },
                .trap_call => {
                    const disp: i32 = @intCast(@as(i64, trap_offset) - (@as(i64, global_pos) + 4));
                    std.mem.writeInt(i32, func.bytes.items[patch.pos..][0..4], disp, .little);
                },
                .print_signed_call => {
                    const disp: i32 = @intCast(@as(i64, print_signed_offset) - (@as(i64, global_pos) + 4));
                    std.mem.writeInt(i32, func.bytes.items[patch.pos..][0..4], disp, .little);
                },
                .print_unsigned_call => {
                    const disp: i32 = @intCast(@as(i64, print_unsigned_offset) - (@as(i64, global_pos) + 4));
                    std.mem.writeInt(i32, func.bytes.items[patch.pos..][0..4], disp, .little);
                },
                .write_stdout_call => {
                    const disp: i32 = @intCast(@as(i64, write_stdout_offset) - (@as(i64, global_pos) + 4));
                    std.mem.writeInt(i32, func.bytes.items[patch.pos..][0..4], disp, .little);
                },
                .memcpy_call => {
                    const disp: i32 = @intCast(@as(i64, memcpy_offset) - (@as(i64, global_pos) + 4));
                    std.mem.writeInt(i32, func.bytes.items[patch.pos..][0..4], disp, .little);
                },
                .memset_call => {
                    const disp: i32 = @intCast(@as(i64, memset_offset) - (@as(i64, global_pos) + 4));
                    std.mem.writeInt(i32, func.bytes.items[patch.pos..][0..4], disp, .little);
                },
                .arena_alloc_call => {
                    const disp: i32 = @intCast(@as(i64, arena_alloc_offset) - (@as(i64, global_pos) + 4));
                    std.mem.writeInt(i32, func.bytes.items[patch.pos..][0..4], disp, .little);
                },
                .arena_init_call => {
                    const target_pos = func_offsets[emitter.arena_init_index];
                    const disp: i32 = @intCast(@as(i64, target_pos) - (@as(i64, global_pos) + 4));
                    std.mem.writeInt(i32, func.bytes.items[patch.pos..][0..4], disp, .little);
                },
                .fill_call => {
                    const target_pos = func_offsets[emitter.fill_index];
                    const disp: i32 = @intCast(@as(i64, target_pos) - (@as(i64, global_pos) + 4));
                    std.mem.writeInt(i32, func.bytes.items[patch.pos..][0..4], disp, .little);
                },
                .memcmp_call => {
                    const target_pos = func_offsets[emitter.memcmp_index];
                    const disp: i32 = @intCast(@as(i64, target_pos) - (@as(i64, global_pos) + 4));
                    std.mem.writeInt(i32, func.bytes.items[patch.pos..][0..4], disp, .little);
                },
                .print_f64_call => {
                    const target_pos = func_offsets[emitter.print_f64_index];
                    const disp: i32 = @intCast(@as(i64, target_pos) - (@as(i64, global_pos) + 4));
                    std.mem.writeInt(i32, func.bytes.items[patch.pos..][0..4], disp, .little);
                },
                .print_u64_raw_call => {
                    const target_pos = func_offsets[emitter.print_raw_index];
                    const disp: i32 = @intCast(@as(i64, target_pos) - (@as(i64, global_pos) + 4));
                    std.mem.writeInt(i32, func.bytes.items[patch.pos..][0..4], disp, .little);
                },
                .trim_call => {
                    const target_pos = func_offsets[emitter.trim_index];
                    const disp: i32 = @intCast(@as(i64, target_pos) - (@as(i64, global_pos) + 4));
                    std.mem.writeInt(i32, func.bytes.items[patch.pos..][0..4], disp, .little);
                },
                .lowercase_call => {
                    const target_pos = func_offsets[emitter.lowercase_index];
                    const disp: i32 = @intCast(@as(i64, target_pos) - (@as(i64, global_pos) + 4));
                    std.mem.writeInt(i32, func.bytes.items[patch.pos..][0..4], disp, .little);
                },
                .bss_lea => {
                    try relocs.append(allocator, .{ .offset = global_pos, .sym = 3, .addend = @as(i64, patch.target) - 4 });
                },
                .ext_call => {
                    try relocs.append(allocator, .{ .offset = global_pos, .sym = extern_sym_base + emitter.libc_base + @as(u32, @intCast(patch.target)), .addend = -4 });
                },
                .rodata_lea => {
                    try relocs.append(allocator, .{ .offset = global_pos, .sym = 2, .addend = @as(i64, patch.target) - 4 });
                },
                else => {},
            }
        }
    }

    // Assemble the .text image with alignment padding.
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(allocator);
    for (funcs.items, 0..) |*func, i| {
        while (@as(u32, @intCast(text.items.len)) < func_offsets[i]) try text.append(allocator, 0x90);
        try text.appendSlice(allocator, func.bytes.items);
    }
    while (@as(u32, @intCast(text.items.len)) < text_size) try text.append(allocator, 0x90);

    // Sort relocations by offset (emission order is already ascending per
    // function but functions concatenate in order, so a stable insertion
    // pass by simple sort suffices for typical sizes).
    std.mem.sort(Reloc, relocs.items, {}, struct {
        fn lt(_: void, a: Reloc, b: Reloc) bool {
            return a.offset < b.offset;
        }
    }.lt);

    // String tables.
    var strtab: std.ArrayList(u8) = .empty;
    defer strtab.deinit(allocator);
    try strtab.append(allocator, 0);
    const sym_name_offsets = try allocator.alloc(u32, syms.items.len);
    defer allocator.free(sym_name_offsets);
    for (syms.items, 0..) |sym, i| {
        sym_name_offsets[i] = @intCast(strtab.items.len);
        try strtab.appendSlice(allocator, sym.name);
        try strtab.append(allocator, 0);
    }
    const shstr = "\x00.text\x00.rela.text\x00.rodata\x00.bss\x00.symtab\x00.strtab\x00.shstrtab\x00";
    const sh_name = struct {
        fn off(needle: []const u8) u32 {
            return @intCast(std.mem.indexOf(u8, shstr, needle).?);
        }
    };

    // Section layout after the ELF header.
    const ehsize: u32 = 64;
    const text_off = ehsize;
    const rela_off = alignUp(text_off + text_size, 8);
    const rela_size: u32 = @intCast(relocs.items.len * 24);
    const rodata_off = rela_off + rela_size;
    const symtab_off = alignUp(rodata_off + @as(u32, @intCast(rodata.items.len)), 8);
    const symtab_size: u32 = @intCast(syms.items.len * 24);
    const strtab_off = symtab_off + symtab_size;
    const shstr_off = strtab_off + @as(u32, @intCast(strtab.items.len));
    const shoff = alignUp(shstr_off + @as(u32, @intCast(shstr.len)), 8);
    const shnum: u16 = 8;
    const total_size = shoff + @as(u32, shnum) * 64;

    var image: std.ArrayList(u8) = .empty;
    defer image.deinit(allocator);
    try image.appendNTimes(allocator, 0, total_size);
    const img = image.items;
    // ELF header.
    img[0] = 0x7f;
    @memcpy(img[1..4], "ELF");
    img[4] = 2; // 64-bit
    img[5] = 1; // little-endian
    img[6] = 1; // version
    std.mem.writeInt(u16, img[16..][0..2], 1, .little); // ET_REL
    std.mem.writeInt(u16, img[18..][0..2], 62, .little); // EM_X86_64
    std.mem.writeInt(u32, img[20..][0..4], 1, .little); // EV_CURRENT
    std.mem.writeInt(u64, img[40..][0..8], shoff, .little); // e_shoff
    std.mem.writeInt(u16, img[52..][0..2], ehsize, .little);
    std.mem.writeInt(u16, img[58..][0..2], 64, .little);
    std.mem.writeInt(u16, img[60..][0..2], shnum, .little);
    std.mem.writeInt(u16, img[62..][0..2], 7, .little); // shstrndx = .shstrtab

    @memcpy(img[text_off..][0..text.items.len], text.items);
    for (relocs.items, 0..) |reloc, i| {
        const at = rela_off + i * 24;
        std.mem.writeInt(u64, img[at..][0..8], reloc.offset, .little);
        std.mem.writeInt(u64, img[at + 8 ..][0..8], (@as(u64, reloc.sym) << 32) | 2, .little); // R_X86_64_PC32 = 2
        std.mem.writeInt(i64, img[at + 16 ..][0..24][0..8], reloc.addend, .little);
    }
    @memcpy(img[rodata_off..][0..rodata.items.len], rodata.items);
    for (syms.items, 0..) |sym, i| {
        const at = symtab_off + i * 24;
        std.mem.writeInt(u32, img[at..][0..4], sym_name_offsets[i], .little);
        img[at + 4] = sym.info;
        std.mem.writeInt(u16, img[at + 6 ..][0..2], sym.shndx, .little);
        std.mem.writeInt(u64, img[at + 8 ..][0..8], sym.value, .little);
        std.mem.writeInt(u64, img[at + 16 ..][0..8], sym.size, .little);
    }
    @memcpy(img[strtab_off..][0..strtab.items.len], strtab.items);
    @memcpy(img[shstr_off..][0..shstr.len], shstr);

    const Section = struct {
        name_off: u32,
        ty: u32,
        flags: u64,
        offset: u32,
        size: u32,
        link: u32,
        info: u32,
        align_: u64,
        entsize: u64,
    };
    const sections = [_]Section{
        .{ .name_off = 0, .ty = 0, .flags = 0, .offset = 0, .size = 0, .link = 0, .info = 0, .align_ = 0, .entsize = 0 },
        .{ .name_off = sh_name.off(".text"), .ty = 1, .flags = 0x6, .offset = text_off, .size = text_size, .link = 0, .info = 0, .align_ = 16, .entsize = 0 },
        .{ .name_off = sh_name.off(".rela.text"), .ty = 4, .flags = 0, .offset = rela_off, .size = rela_size, .link = 5, .info = 1, .align_ = 8, .entsize = 24 },
        .{ .name_off = sh_name.off(".rodata"), .ty = 1, .flags = 0x2, .offset = rodata_off, .size = @intCast(rodata.items.len), .link = 0, .info = 0, .align_ = 8, .entsize = 0 },
        .{ .name_off = sh_name.off(".bss"), .ty = 8, .flags = 0x3, .offset = symtab_off, .size = 32, .link = 0, .info = 0, .align_ = 8, .entsize = 0 },
        .{ .name_off = sh_name.off(".symtab"), .ty = 2, .flags = 0, .offset = symtab_off, .size = symtab_size, .link = 6, .info = first_global, .align_ = 8, .entsize = 24 },
        .{ .name_off = sh_name.off(".strtab"), .ty = 3, .flags = 0, .offset = strtab_off, .size = @intCast(strtab.items.len), .link = 0, .info = 0, .align_ = 1, .entsize = 0 },
        .{ .name_off = sh_name.off(".shstrtab"), .ty = 3, .flags = 0, .offset = shstr_off, .size = @intCast(shstr.len), .link = 0, .info = 0, .align_ = 1, .entsize = 0 },
    };
    for (sections, 0..) |section, i| {
        const at = shoff + i * 64;
        std.mem.writeInt(u32, img[at..][0..4], section.name_off, .little);
        std.mem.writeInt(u32, img[at + 4 ..][0..4], section.ty, .little);
        std.mem.writeInt(u64, img[at + 8 ..][0..8], section.flags, .little);
        std.mem.writeInt(u64, img[at + 24 ..][0..8], section.offset, .little);
        std.mem.writeInt(u64, img[at + 32 ..][0..8], section.size, .little);
        std.mem.writeInt(u32, img[at + 40 ..][0..4], section.link, .little);
        std.mem.writeInt(u32, img[at + 44 ..][0..4], section.info, .little);
        std.mem.writeInt(u64, img[at + 48 ..][0..8], section.align_, .little);
        std.mem.writeInt(u64, img[at + 56 ..][0..8], section.entsize, .little);
    }

    try writer.writeAll(img);
}

test "the metaprogramming showcase runs interpreted and natively" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const aa = arena.allocator();
    const entry = try std.Io.Dir.cwd().realPathFileAlloc(io, "examples/metaprogramming_showcase/main.ko", aa);
    var failure: ?@import("modules.zig").Diagnostic = null;
    const graph = try @import("modules.zig").load(io, aa, entry, &failure);
    const metaprogram = try std.Io.Dir.cwd().readFileAllocOptions(io, "examples/metaprogramming_showcase/build.ko", aa, .limited(1 << 20), .of(u8), 0);
    var gen_failure: ?@import("reflection.zig").GeneratedDiagnostic = null;
    var image = try @import("reflection.zig").compileGraph(allocator, .native, graph, metaprogram, .{}, &gen_failure);
    defer image.deinit();
    // Interpreted through the build pipeline (generated decls exist here).
    try std.testing.expectEqual(interpreter.Value{ .integer = 2334 }, try image.run());
    // Direct-native from the same compiled image.
    const module = try ir.lowerModule(allocator, &image.program, "main");
    defer module.deinit(allocator);
    var aw: std.Io.Writer.Allocating = .init(allocator);
    defer aw.deinit();
    try emitObject(allocator, &module, &aw.writer);
    const object = try aw.toOwnedSlice();
    defer allocator.free(object);
    const outcome = try linkAndRun(allocator, object, null);
    defer allocator.free(outcome.stdout);
    defer allocator.free(outcome.stderr);
    try std.testing.expect(outcome.exited_cleanly);
    try std.testing.expectEqualStrings("2334\n", outcome.stdout);
}

test "the three-file metaprogramming example runs interpreted and natively" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const aa = arena.allocator();
    const declarations = try std.Io.Dir.cwd().readFileAllocOptions(io, "examples/metaprogramming/types.ko", aa, .limited(1 << 20), .of(u8), 0);
    const metaprogram = try std.Io.Dir.cwd().readFileAllocOptions(io, "examples/metaprogramming/build.ko", aa, .limited(1 << 20), .of(u8), 0);
    const runtime = try std.Io.Dir.cwd().readFileAllocOptions(io, "examples/metaprogramming/main.ko", aa, .limited(1 << 20), .of(u8), 0);
    var gen_failure: ?@import("reflection.zig").GeneratedDiagnostic = null;
    var image = try @import("reflection.zig").compileWithDiagnostic(allocator, .native, declarations, metaprogram, runtime, &gen_failure);
    defer image.deinit();
    try std.testing.expectEqual(interpreter.Value{ .integer = 42 }, try image.run());
    const module = try ir.lowerModule(allocator, &image.program, "main");
    defer module.deinit(allocator);
    var aw: std.Io.Writer.Allocating = .init(allocator);
    defer aw.deinit();
    try emitObject(allocator, &module, &aw.writer);
    const object = try aw.toOwnedSlice();
    defer allocator.free(object);
    const outcome = try linkAndRun(allocator, object, null);
    defer allocator.free(outcome.stdout);
    defer allocator.free(outcome.stderr);
    try std.testing.expect(outcome.exited_cleanly);
    try std.testing.expectEqualStrings("42\n", outcome.stdout);
}

test "generated JSON serializers run interpreted and natively" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const aa = arena.allocator();
    const entry = try std.Io.Dir.cwd().realPathFileAlloc(io, "examples/serialize/main.ko", aa);
    var failure: ?@import("modules.zig").Diagnostic = null;
    const graph = try @import("modules.zig").load(io, aa, entry, &failure);
    var gen_failure: ?@import("reflection.zig").GeneratedDiagnostic = null;
    var image = try @import("reflection.zig").compileGraph(allocator, .native, graph, "", .{}, &gen_failure);
    defer image.deinit();
    // Interpreted through the pipeline with an IO host capturing print_line.
    var capture: std.Io.Writer.Allocating = .init(aa);
    defer capture.deinit();
    const files: @import("runtime.zig").Files = .{ .io = io, .allocator = aa, .out = &capture.writer };
    var run_arena = std.heap.ArenaAllocator.init(allocator);
    defer run_arena.deinit();
    try std.testing.expectEqual(interpreter.Value{ .integer = 227 }, try image.runInArenaWithHost(&.{}, files.host(), &run_arena));
    try std.testing.expectEqualStrings(
        "{\"name\":\"Ada \\\"A\\\" Lovelace\",\"age\":36,\"address\":{\"city\":\"Accra\",\"country\":\"Ghana\"},\"email\":\"ada@example.com\",\"tags\":[\"math\",\"code\"],\"scores\":[1,2,3],\"favorite\":{\"Pair\":{\"first\":5,\"second\":7}},\"active\":true,\"debt\":-42,\"gpa\":3.5}\n" ++
            "{\"value\":3,\"next\":{\"value\":2,\"next\":{\"value\":1,\"next\":null}}}\n",
        capture.written(),
    );
    const module = try ir.lowerModule(allocator, &image.program, "main");
    defer module.deinit(allocator);
    var aw: std.Io.Writer.Allocating = .init(allocator);
    defer aw.deinit();
    try emitObject(allocator, &module, &aw.writer);
    const object = try aw.toOwnedSlice();
    defer allocator.free(object);
    const outcome = try linkAndRun(allocator, object, null);
    defer allocator.free(outcome.stdout);
    defer allocator.free(outcome.stderr);
    try std.testing.expect(outcome.exited_cleanly);
    try std.testing.expectEqualStrings(
        "{\"name\":\"Ada \\\"A\\\" Lovelace\",\"age\":36,\"address\":{\"city\":\"Accra\",\"country\":\"Ghana\"},\"email\":\"ada@example.com\",\"tags\":[\"math\",\"code\"],\"scores\":[1,2,3],\"favorite\":{\"Pair\":{\"first\":5,\"second\":7}},\"active\":true,\"debt\":-42,\"gpa\":3.5}\n" ++
            "{\"value\":3,\"next\":{\"value\":2,\"next\":{\"value\":1,\"next\":null}}}\n" ++
            "227\n",
        outcome.stdout,
    );
}

test "handler-generated specialized map runs interpreted and natively" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const aa = arena.allocator();
    const entry = try std.Io.Dir.cwd().realPathFileAlloc(io, "examples/hashmap/main.ko", aa);
    var failure: ?@import("modules.zig").Diagnostic = null;
    const graph = try @import("modules.zig").load(io, aa, entry, &failure);
    var gen_failure: ?@import("reflection.zig").GeneratedDiagnostic = null;
    var image = try @import("reflection.zig").compileGraph(allocator, .native, graph, "", .{}, &gen_failure);
    defer image.deinit();
    try std.testing.expectEqual(interpreter.Value{ .integer = 111 }, try image.run());
    const module = try ir.lowerModule(allocator, &image.program, "main");
    defer module.deinit(allocator);
    var aw: std.Io.Writer.Allocating = .init(allocator);
    defer aw.deinit();
    try emitObject(allocator, &module, &aw.writer);
    const object = try aw.toOwnedSlice();
    defer allocator.free(object);
    const outcome = try linkAndRun(allocator, object, null);
    defer allocator.free(outcome.stdout);
    defer allocator.free(outcome.stderr);
    try std.testing.expect(outcome.exited_cleanly);
    try std.testing.expectEqualStrings("111\n", outcome.stdout);
}

test "inline metaprogramming in the entry module runs interpreted and natively" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const aa = arena.allocator();
    const entry = try std.Io.Dir.cwd().realPathFileAlloc(io, "examples/inline_meta/main.ko", aa);
    var failure: ?@import("modules.zig").Diagnostic = null;
    const graph = try @import("modules.zig").load(io, aa, entry, &failure);
    var gen_failure: ?@import("reflection.zig").GeneratedDiagnostic = null;
    var image = try @import("reflection.zig").compileGraph(allocator, .native, graph, "", .{}, &gen_failure);
    defer image.deinit();
    try std.testing.expectEqual(interpreter.Value{ .integer = 2353 }, try image.run());
    const module = try ir.lowerModule(allocator, &image.program, "main");
    defer module.deinit(allocator);
    var aw: std.Io.Writer.Allocating = .init(allocator);
    defer aw.deinit();
    try emitObject(allocator, &module, &aw.writer);
    const object = try aw.toOwnedSlice();
    defer allocator.free(object);
    const outcome = try linkAndRun(allocator, object, null);
    defer allocator.free(outcome.stdout);
    defer allocator.free(outcome.stderr);
    try std.testing.expect(outcome.exited_cleanly);
    try std.testing.expectEqualStrings("2353\n", outcome.stdout);
}

test "the file parser runs on the direct emitter" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const arena_alloc = arena.allocator();
    const entry = try std.Io.Dir.cwd().realPathFileAlloc(io, "examples/file_parser/app/main.ko", arena_alloc);
    var failure: ?@import("modules.zig").Diagnostic = null;
    const deps = try @import("modules.zig").discoverDependencies(io, arena_alloc, entry, &failure);
    const graph = try @import("modules.zig").loadWithDependencies(io, arena_alloc, entry, deps, &failure);
    var program = try interpreter.Program.initWithGraph(allocator, graph, null);
    defer program.deinit();
    const module = try ir.lowerModule(allocator, &program, "main");
    defer module.deinit(allocator);
    var aw: std.Io.Writer.Allocating = .init(allocator);
    defer aw.deinit();
    try emitObject(allocator, &module, &aw.writer);
    const object = try aw.toOwnedSlice();
    defer allocator.free(object);
    const input = try std.Io.Dir.cwd().realPathFileAlloc(io, "examples/file_parser/input.txt", arena_alloc);
    // linkAndRun takes no argv; run the linked binary manually with the input path.
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    try dir.dir.writeFile(io, .{ .sub_path = "prog.o", .data = object });
    const obj_path = try dir.dir.realPathFileAlloc(io, "prog.o", allocator);
    defer allocator.free(obj_path);
    const exe_path = try std.fs.path.join(allocator, &.{ std.fs.path.dirname(obj_path).?, "prog" });
    defer allocator.free(exe_path);
    const compiled = try std.process.run(allocator, io, .{ .argv = &.{ "zig", "cc", obj_path, "-o", exe_path } });
    defer allocator.free(compiled.stdout);
    defer allocator.free(compiled.stderr);
    try std.testing.expect(compiled.term.success());
    const ran = try std.process.run(allocator, io, .{ .argv = &.{ exe_path, input } });
    defer allocator.free(ran.stdout);
    defer allocator.free(ran.stderr);
    try std.testing.expect(ran.term.success());
    try std.testing.expectEqualStrings("42\n", ran.stdout);
}

test "the std_demo and reflection examples run on the direct emitter" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    // std_demo: embedded std.strings + std.io through the graph loader.
    {
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const entry = try std.Io.Dir.cwd().realPathFileAlloc(io, "examples/std_demo/main.ko", arena.allocator());
        var failure: ?@import("modules.zig").Diagnostic = null;
        const graph = try @import("modules.zig").load(io, arena.allocator(), entry, &failure);
        var program = try interpreter.Program.initWithGraph(allocator, graph, null);
        defer program.deinit();
        const module = try ir.lowerModule(allocator, &program, "main");
        defer module.deinit(allocator);
        var aw: std.Io.Writer.Allocating = .init(allocator);
        defer aw.deinit();
        try emitObject(allocator, &module, &aw.writer);
        const object = try aw.toOwnedSlice();
        defer allocator.free(object);
        const outcome = try linkAndRun(allocator, object, null);
        defer allocator.free(outcome.stdout);
        defer allocator.free(outcome.stderr);
        try std.testing.expect(outcome.exited_cleanly);
        try std.testing.expectEqualStrings("answer=42\n1007\n", outcome.stdout);
    }
    // reflection: lookup externals defined natively over .rodata tables.
    {
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const aa = arena.allocator();
        const entry = try std.Io.Dir.cwd().realPathFileAlloc(io, "examples/reflection/main.ko", aa);
        var failure: ?@import("modules.zig").Diagnostic = null;
        const graph = try @import("modules.zig").load(io, aa, entry, &failure);
        const metaprogram = try std.Io.Dir.cwd().readFileAllocOptions(io, "examples/reflection/build.ko", aa, .limited(1 << 20), .of(u8), 0);
        var gen_failure: ?@import("reflection.zig").GeneratedDiagnostic = null;
        var image = try @import("reflection.zig").compileGraph(allocator, .native, graph, metaprogram, .{}, &gen_failure);
        defer image.deinit();
        const module = try ir.lowerModule(allocator, &image.program, "main");
        defer module.deinit(allocator);
        var aw: std.Io.Writer.Allocating = .init(allocator);
        defer aw.deinit();
        try emitObject(allocator, &module, &aw.writer);
        const object = try aw.toOwnedSlice();
        defer allocator.free(object);
        const outcome = try linkAndRun(allocator, object, null);
        defer allocator.free(outcome.stdout);
        defer allocator.free(outcome.stderr);
        try std.testing.expect(outcome.exited_cleanly);
        try std.testing.expectEqualStrings("208\n", outcome.stdout);
    }
}

fn alignUp(value: u32, alignment: u32) u32 {
    return (value + alignment - 1) & ~(alignment - 1);
}

const RunOutcome = struct { stdout: []u8, stderr: []u8, exited_cleanly: bool };

fn emitSourceObject(allocator: std.mem.Allocator, source: [:0]const u8) ![]u8 {
    var program = try interpreter.Program.init(allocator, source);
    defer program.deinit();
    const module = try ir.lowerModule(allocator, &program, "main");
    defer module.deinit(allocator);
    var aw: std.Io.Writer.Allocating = .init(allocator);
    defer aw.deinit();
    try emitObject(allocator, &module, &aw.writer);
    return try aw.toOwnedSlice();
}

fn linkAndRun(allocator: std.mem.Allocator, object: []const u8, helper_c: ?[]const u8) !RunOutcome {
    return linkAndRunArgs(allocator, object, helper_c, &.{});
}

fn linkAndRunArgs(allocator: std.mem.Allocator, object: []const u8, helper_c: ?[]const u8, exe_args: []const []const u8) !RunOutcome {
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    const io = std.testing.io;
    try dir.dir.writeFile(io, .{ .sub_path = "prog.o", .data = object });
    const obj_path = try dir.dir.realPathFileAlloc(io, "prog.o", allocator);
    defer allocator.free(obj_path);
    const exe_path = try std.fs.path.join(allocator, &.{ std.fs.path.dirname(obj_path).?, "prog" });
    defer allocator.free(exe_path);
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(allocator);
    try argv.appendSlice(allocator, &.{ "zig", "cc", obj_path });
    var c_path: ?[:0]u8 = null;
    defer if (c_path) |path| allocator.free(path);
    if (helper_c) |source| {
        try dir.dir.writeFile(io, .{ .sub_path = "ext.c", .data = source });
        c_path = try dir.dir.realPathFileAlloc(io, "ext.c", allocator);
        try argv.append(allocator, c_path.?);
    }
    try argv.appendSlice(allocator, &.{ "-o", exe_path });
    const compiled = try std.process.run(allocator, io, .{ .argv = argv.items });
    defer allocator.free(compiled.stdout);
    defer allocator.free(compiled.stderr);
    if (!compiled.term.success()) {
        std.debug.print("zig cc failed:\n{s}\n{s}\n", .{ compiled.stdout, compiled.stderr });
        return error.CompileFailed;
    }
    var run_argv: std.ArrayList([]const u8) = .empty;
    defer run_argv.deinit(allocator);
    try run_argv.append(allocator, exe_path);
    try run_argv.appendSlice(allocator, exe_args);
    const ran = try std.process.run(allocator, io, .{ .argv = run_argv.items });
    return .{ .stdout = ran.stdout, .stderr = ran.stderr, .exited_cleanly = ran.term.success() };
}

fn expectX86(allocator: std.mem.Allocator, source: [:0]const u8, helper_c: ?[]const u8, expected_stdout: []const u8) !void {
    const object = try emitSourceObject(allocator, source);
    defer allocator.free(object);
    const outcome = try linkAndRun(allocator, object, helper_c);
    defer allocator.free(outcome.stdout);
    defer allocator.free(outcome.stderr);
    try std.testing.expect(outcome.exited_cleanly);
    try std.testing.expectEqualStrings(expected_stdout, outcome.stdout);
}

test "x86 emission runs the factorial and fib corpus natively" {
    try expectX86(std.testing.allocator,
        \\factorial :: (n: u64) -> u64 {
        \\    result: u64 = 1;
        \\    for i in 1..n + 1 { result *= i; }
        \\    return result;
        \\}
        \\main :: () -> u64 { return factorial(10); }
    , null, "3628800\n");
    try expectX86(std.testing.allocator,
        \\fib :: (n: u64) -> u64 {
        \\    if n < 2 { return n; }
        \\    return fib(n - 1) + fib(n - 2);
        \\}
        \\main :: () -> u64 { return fib(15); }
    , null, "610\n");
}

test "x86 comparisons zero-extend setcc results" {
    // Regression: setcc only writes al; without zeroing, high operand bits
    // (1007 = 0x3EF) leak into the boolean result.
    try expectX86(std.testing.allocator, "main :: () -> u64 { if 1007 == 1007 && 1007 != 5 { return 42; } return 0; }", null, "42\n");
}

test "x86 emission runs floats natively" {
    // Arithmetic + shim decimal printing.
    try expectX86(std.testing.allocator, "main :: () -> f64 { return 1.5 + 2.25; }", null, "3.75\n");
    try expectX86(std.testing.allocator, "main :: () -> f64 { return 61.75; }", null, "61.75\n");
    try expectX86(std.testing.allocator, "main :: () -> f64 { return -2.5 * 4.0; }", null, "-10\n");
    // f32 arithmetic and widening.
    try expectX86(std.testing.allocator, "main :: () -> f32 { a: f32 = 1.5; return a + 2.25; }", null, "3.75\n");
    // Comparisons incl. NaN (unordered): every ordered comparison is false.
    try expectX86(std.testing.allocator,
        \\main :: () -> u64 {
        \\    nan := 0.0 / 0.0;
        \\    if nan == nan { return 1; }
        \\    if nan != nan { return 42; }
        \\    return 0;
        \\}
    , null, "42\n");
    try expectX86(std.testing.allocator, "main :: () -> u64 { if 1.5 < 2.5 && 2.5 >= 2.5 { return 42; } return 0; }", null, "42\n");
    // Casts both directions, incl. u64-range values and narrowing traps.
    try expectX86(std.testing.allocator, "main :: () -> u64 { v := u64(61.75); return v; }", null, "61\n");
    try expectX86(std.testing.allocator, "main :: () -> f64 { n: u64 = 42; return f64(n) + 0.5; }", null, "42.5\n");
    // Largest f64 below 2^64 round-trips exactly; u64::MAX itself rounds up
    // to 2^64 and correctly traps overflow in both engines.
    try expectX86(std.testing.allocator, "main :: () -> u64 { big: u64 = 18446744073709549568; return u64(f64(big)); }", null, "18446744073709549568\n");
    // Float parameters through xmm registers (mixed with integer params).
    try expectX86(std.testing.allocator,
        \\mix :: (a: u64, x: f64, b: u64) -> f64 { return f64(a) + x + f64(b); }
        \\main :: () -> f64 { return mix(1, 0.5, 2); }
    , null, "3.5\n");
}

test "x86 emission runs aggregates, slices, and enums natively" {
    // Nested record + field address mutation through a pointer.
    try expectX86(std.testing.allocator,
        \\Point :: struct { x: u64, y: u64 }
        \\Wrap :: struct { p: Point, tag: u64 }
        \\Color :: enum { Red, Pair(first: u64, second: u64) }
        \\main :: () -> u64 {
        \\    w: Wrap = Wrap { p: Point { x: 20, y: 22 }, tag: 1 };
        \\    amount: *u64 = &w.p.x;
        \\    amount.* += 21;
        \\    c: Color = .Pair(0, 0);
        \\    total: u64 = 0;
        \\    match c {
        \\        .Red => { total = 0; },
        \\        .Pair(a, b) => { total = a + b + w.p.x + w.tag; },
        \\    }
        \\    return total;
        \\}
    , null, "42\n");
    // Slices, fill_slice, raw_data, slice_from_parts, index writes.
    try expectX86(std.testing.allocator,
        \\main :: () -> u64 {
        \\    values: []u64 = fill_slice(3, 20);
        \\    first: *u64 = &values[0];
        \\    first.* += 2;
        \\    data: [*many]u64 = raw_data(values);
        \\    view: []u64 = slice_from_parts(data, 2);
        \\    total: u64 = 0;
        \\    for value in view { total += value; }
        \\    return total;
        \\}
    , null, "42\n");
    // Strings: literal header, indexing, length, equality.
    try expectX86(std.testing.allocator,
        \\main :: () -> u64 {
        \\    s := "hello";
        \\    if s == "hello" { return u64(s.len) * 10 + u64(s[1]); }
        \\    return 0;
        \\}
    , null, "151\n");
    // Arrays + subslices share storage.
    try expectX86(std.testing.allocator,
        \\main :: () -> u64 {
        \\    rows: [3]u64 = [10, 20, 12];
        \\    view := rows[0..2];
        \\    view[1] += 2;
        \\    return rows[1] + rows[2];
        \\}
    , null, "34\n");
    // Optionals and fallibles through the sret shim contract.
    try expectX86(std.testing.allocator, "main :: () -> ?u64 { return 42; }", null, "42\n");
    try expectX86(std.testing.allocator, "main :: () -> ?u64 { return none; }", null, "");
    try expectX86(std.testing.allocator,
        \\parse :: (n: u64) -> !u64 {
        \\    if n == 0 { return fail("boom"); }
        \\    return n;
        \\}
        \\main :: () -> !u64 { value := parse(0) or return 42; return value; }
    , null, "42\n");
}

test "x86 emission runs trim, lowercase, and text externals natively" {
    try expectX86(std.testing.allocator,
        \\main :: () -> u64 {
        \\    text := "  AbC\t" |> trim |> lowercase;
        \\    return u64(text.len) * 1000 + u64(text[0]) * 10 + u64(text[2]);
        \\}
    , null, "4069\n");
    // print_text via the defined-natively extern (stdout captured).
    try expectX86(std.testing.allocator,
        \\extern print_text :: (text: string) -> void;
        \\main :: () -> u64 { print_text("hi\n"); return 7; }
    , null, "hi\n7\n");
}

test "x86 emission runs read_text and write_text natively" {
    const allocator = std.testing.allocator;
    defer std.Io.Dir.cwd().deleteFile(std.testing.io, "ko_x86_write_test.txt") catch {};
    try expectX86(allocator,
        \\extern read_text :: (path: string) -> !string;
        \\extern write_text :: (path: string, text: string) -> !void;
        \\main :: () -> !u64 {
        \\    try write_text("ko_x86_write_test.txt", "hello");
        \\    text := try read_text("ko_x86_write_test.txt");
        \\    return u64(text.len);
        \\}
    , null, "5\n");
    const written = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, "ko_x86_write_test.txt", allocator, .limited(64));
    defer allocator.free(written);
    try std.testing.expectEqualStrings("hello", written);
}

test "x86 emission defines the remaining reflection lookups natively" {
    // Host-id semantics: enum ids are enum_base-based, record ids start at
    // TypeId.record (11), primitive ids are the TypeId backing values.
    try expectX86(std.testing.allocator,
        \\extern record_type :: () -> u64;
        \\extern find_type :: (name: string) -> ?u64;
        \\extern variant_count :: (id: u64) -> u64;
        \\extern variant_field_type :: (id: u64, variant: u64, index: u64) -> u64;
        \\extern enum_type :: (index: u64) -> u64;
        \\extern pointer_pointee :: (id: u64) -> u64;
        \\extern slice_element :: (id: u64) -> u64;
        \\extern field_type :: (id: u64, index: u64) -> u64;
        \\extern wrapped_payload_type :: (id: u64) -> u64;
        \\extern wrapped_payload_offset :: (id: u64) -> u64;
        \\extern type_tag :: (id: u64) -> ?u64;
        \\extern failure_payload_type :: (id: u64) -> ?u64;
        \\Color :: enum { Red, Pair(first: u64, second: u64) }
        \\Node :: struct { next: *Node, items: []u64, maybe: ?u64, result: !u64 }
        \\main :: () -> u64 {
        \\    total: u64 = record_type();
        \\    if find_type("Color") |cid| {
        \\        if enum_type(0) != cid { return 0; }
        \\        total += variant_count(cid) * 100;
        \\        total += variant_field_type(cid, 1, 0) * 10;
        \\        if type_tag(cid) |tag| { total += 0; } else { return 0; }
        \\    } else { return 0; }
        \\    if find_type("Node") |nid| {
        \\        total += pointer_pointee(field_type(nid, 0));
        \\        total += slice_element(field_type(nid, 1));
        \\        maybe_ty := field_type(nid, 2);
        \\        total += wrapped_payload_type(maybe_ty) * 1000;
        \\        total += wrapped_payload_offset(maybe_ty) * 100000;
        \\        if type_tag(maybe_ty) |tag| { total += tag * 10000000; } else { return 0; }
        \\        if failure_payload_type(field_type(nid, 3)) |fid| {
        \\            if fid != 1073741823 { return 0; }
        \\        } else { return 0; }
        \\    } else { return 0; }
        \\    return total;
        \\}
    , null, "50808310\n");
}

test "x86 emission defines the semantic type predicates natively" {
    try expectX86(std.testing.allocator,
        \\extern is_integer_type :: (id: u64) -> bool;
        \\extern is_float_type :: (id: u64) -> bool;
        \\extern find_type :: (name: string) -> ?u64;
        \\extern field_type :: (id: u64, index: u64) -> u64;
        \\Node :: struct { a: u64, b: f32, c: string }
        \\main :: () -> u64 {
        \\    total: u64 = 0;
        \\    if is_integer_type(5) { total += 100; }
        \\    if is_integer_type(8) { total += 1000; }
        \\    if is_float_type(9) { total += 10; }
        \\    if is_float_type(10) { total += 1; }
        \\    if find_type("Node") |nid| {
        \\        if is_integer_type(field_type(nid, 0)) { total += 10000; }
        \\        if is_float_type(field_type(nid, 1)) { total += 100000; }
        \\        if is_integer_type(field_type(nid, 2)) { total += 1; }
        \\    } else { return 0; }
        \\    return total;
        \\}
    , null, "111111\n");
}

test "signed add and subtract of negative values do not trap" {
    const allocator = std.testing.allocator;
    // Regression: the 128-bit add/sub path zero-extended operands, so any
    // negative signed result failed the range check as a false overflow.
    // A second bug used the reg-destination ADC/SBB opcodes (0x13/0x1b),
    // updating r8 instead of the rdx high half.
    try expectX86(std.testing.allocator,
        \\main :: () -> u64 {
        \\    a: i64 = -42;
        \\    b: i64 = 7;
        \\    return u64(-(a + b)) * 100 + u64(b - a);
        \\}
    , null, "3549\n");
    try expectX86(std.testing.allocator,
        \\f :: (x: i64) -> i64 { return x - 100; }
        \\main :: () -> u64 { return u64(-f(-42)); }
    , null, "142\n");
    // Operand-order boundary cases: the high halves of both operands
    // differ in sign, so a reversed adc/sbb (updating r8 instead of rdx)
    // cannot hide behind the first operand's sign-extension.
    try expectX86(std.testing.allocator,
        \\main :: () -> u64 {
        \\    p: i64 = 7;
        \\    n: i64 = -42;
        \\    total: u64 = 0;
        \\    total += u64(-(p + n)) * 1000;
        \\    total += u64(-n - p) * 100;
        \\    total += u64(-(n + p)) * 10;
        \\    total += u64(p - n - 14);
        \\    return total;
        \\}
    , null, "38885\n");
    // Boundary traps must still fire.
    {
        const object = try emitSourceObject(allocator, "main :: () -> u64 { m: i64 = 9223372036854775807; return u64(m + 1); }");
        defer allocator.free(object);
        const outcome = try linkAndRun(allocator, object, null);
        defer allocator.free(outcome.stdout);
        defer allocator.free(outcome.stderr);
        try std.testing.expect(!outcome.exited_cleanly);
        try std.testing.expectEqualStrings("overflow", outcome.stderr);
    }
    {
        const object = try emitSourceObject(allocator, "main :: () -> u64 { m: i64 = -9223372036854775807 - 1; return u64(m - 1); }");
        defer allocator.free(object);
        const outcome = try linkAndRun(allocator, object, null);
        defer allocator.free(outcome.stdout);
        defer allocator.free(outcome.stderr);
        try std.testing.expect(!outcome.exited_cleanly);
        try std.testing.expectEqualStrings("overflow", outcome.stderr);
    }
}

test "native reflection validates kinds and indices" {
    const allocator = std.testing.allocator;
    // Out-of-range variant index must trap "invalid host call" (the
    // interpreter returns InvalidHostCall), not read unrelated tables.
    const bad_variant =
        \\extern find_type :: (name: string) -> ?u64;
        \\extern variant_field_name :: (id: u64, variant: u64, index: u64) -> string;
        \\Color :: enum { Red, Pair(first: u64, second: u64) }
        \\main :: () -> u64 { if find_type("Color") |cid| { s := variant_field_name(cid, 9, 0); return s.len; } return 0; }
    ;
    const object = try emitSourceObject(allocator, bad_variant);
    defer allocator.free(object);
    const outcome = try linkAndRun(allocator, object, null);
    defer allocator.free(outcome.stdout);
    defer allocator.free(outcome.stderr);
    try std.testing.expect(!outcome.exited_cleanly);
    try std.testing.expectEqualStrings("invalid host call", outcome.stderr);
    // Field index out of range on a record must trap the same way.
    const bad_field =
        \\extern find_type :: (name: string) -> ?u64;
        \\extern field_type :: (id: u64, index: u64) -> u64;
        \\Item :: struct { v: u64 }
        \\main :: () -> u64 { if find_type("Item") |iid| { return field_type(iid, 7); } return 0; }
    ;
    const object2 = try emitSourceObject(allocator, bad_field);
    defer allocator.free(object2);
    const outcome2 = try linkAndRun(allocator, object2, null);
    defer allocator.free(outcome2.stdout);
    defer allocator.free(outcome2.stderr);
    try std.testing.expect(!outcome2.exited_cleanly);
    try std.testing.expectEqualStrings("invalid host call", outcome2.stderr);
}

const ArithOp = enum { add, sub, mul, div, mod, bit_and, bit_or, bit_xor, shift_left, shift_right, wrapping_add, wrapping_sub, wrapping_mul };

fn evalArithOp(a: i128, b: i128, op: ArithOp) i128 {
    return switch (op) {
        .add => a + b,
        .sub => a - b,
        .mul => a * b,
        .div => @divTrunc(a, b),
        .mod => @rem(a, b),
        .bit_and => a & b,
        .bit_or => a | b,
        .bit_xor => a ^ b,
        .shift_left => a << @as(u7, @intCast(b)),
        .shift_right => a >> @as(u7, @intCast(b)),
        .wrapping_add => a +% b,
        .wrapping_sub => a -% b,
        .wrapping_mul => a *% b,
    };
}

fn arithOpText(op: ArithOp) []const u8 {
    return switch (op) {
        .add => "+",
        .sub => "-",
        .mul => "*",
        .div => "/",
        .mod => "%",
        .bit_and => "&",
        .bit_or => "|",
        .bit_xor => "^",
        .shift_left => "<<",
        .shift_right => ">>",
        .wrapping_add => "+%",
        .wrapping_sub => "-%",
        .wrapping_mul => "*%",
    };
}

fn wrapArith(ty: []const u8, value: i128) i128 {
    const bits: u7 = if (std.mem.eql(u8, ty, "i8") or std.mem.eql(u8, ty, "u8"))
        8
    else if (std.mem.eql(u8, ty, "i16") or std.mem.eql(u8, ty, "u16"))
        16
    else if (std.mem.eql(u8, ty, "i32") or std.mem.eql(u8, ty, "u32"))
        32
    else
        64;
    const masked = value & ((@as(i128, 1) << bits) - 1);
    const signed = ty[0] == 'i';
    if (signed and masked >= (@as(i128, 1) << (bits - 1))) {
        return masked - (@as(i128, 1) << bits);
    }
    return masked;
}

fn arithFits(ty: []const u8, value: i128) bool {
    const lo_hi = struct { lo: i128, hi: i128 };
    const range = if (std.mem.eql(u8, ty, "i8")) lo_hi{ .lo = -128, .hi = 127 } else if (std.mem.eql(u8, ty, "i16")) lo_hi{ .lo = -32768, .hi = 32767 } else if (std.mem.eql(u8, ty, "i32")) lo_hi{ .lo = -2147483648, .hi = 2147483647 } else if (std.mem.eql(u8, ty, "i64")) lo_hi{ .lo = -9223372036854775808, .hi = 9223372036854775807 } else if (std.mem.eql(u8, ty, "u8")) lo_hi{ .lo = 0, .hi = 255 } else if (std.mem.eql(u8, ty, "u16")) lo_hi{ .lo = 0, .hi = 65535 } else if (std.mem.eql(u8, ty, "u32")) lo_hi{ .lo = 0, .hi = 4294967295 } else lo_hi{ .lo = 0, .hi = 18446744073709551615 };
    return value >= range.lo and value <= range.hi;
}

test "differential arithmetic agrees across interpreter and direct backend" {
    const allocator = std.testing.allocator;
    const Op = ArithOp;
    const signed_types = [_][]const u8{ "i8", "i16", "i32", "i64" };
    const unsigned_types = [_][]const u8{ "u8", "u16", "u32", "u64" };
    const pairs = [_][2]i64{ .{ 7, 3 }, .{ -7, 3 }, .{ -7, -3 }, .{ 7, -3 } };
    const ops = [_]Op{ .add, .sub, .mul, .div, .mod, .bit_and, .bit_or, .bit_xor, .wrapping_add, .wrapping_sub, .wrapping_mul };
    for (signed_types) |ty| {
        for (pairs) |pair| {
            for (ops) |op| {
                const source = try std.fmt.allocPrintSentinel(allocator, "main :: () -> u64 {{ a: {s} = {d}; b: {s} = {d}; return u64(i64(a {s} b) + 1000); }}", .{ ty, pair[0], ty, pair[1], arithOpText(op) }, 0);
                defer allocator.free(source);
                const result: i128 = evalArithOp(pair[0], pair[1], op) + 1000;
                const expected_u64 = @as(u64, @intCast(result));
                var program = try interpreter.Program.init(allocator, source);
                defer program.deinit();
                try std.testing.expectEqual(interpreter.Value{ .integer = result }, try program.run("main", &.{}, null));
                const object = try emitSourceObject(allocator, source);
                defer allocator.free(object);
                const outcome = try linkAndRun(allocator, object, null);
                defer allocator.free(outcome.stdout);
                defer allocator.free(outcome.stderr);
                try std.testing.expect(outcome.exited_cleanly);
                const expected_text = try std.fmt.allocPrint(allocator, "{d}\n", .{expected_u64});
                defer allocator.free(expected_text);
                try std.testing.expectEqualStrings(expected_text, outcome.stdout);
            }
        }
    }
    const upairs = [_][2]u64{ .{ 7, 3 }, .{ 42, 6 }, .{ 0, 5 }, .{ 100, 2 } };
    for (unsigned_types) |ty| {
        for (upairs) |pair| {
            for (ops) |op| {
                if (op == .sub and pair[0] < pair[1]) continue;
                const source = try std.fmt.allocPrintSentinel(allocator, "main :: () -> u64 {{ a: {s} = {d}; b: {s} = {d}; return u64(a {s} b); }}", .{ ty, pair[0], ty, pair[1], arithOpText(op) }, 0);
                defer allocator.free(source);
                const raw_result: i128 = evalArithOp(pair[0], pair[1], op);
                const result: i128 = if (op == .wrapping_add or op == .wrapping_sub or op == .wrapping_mul)
                    wrapArith(ty, raw_result)
                else
                    raw_result;
                var program = try interpreter.Program.init(allocator, source);
                defer program.deinit();
                try std.testing.expectEqual(interpreter.Value{ .integer = result }, try program.run("main", &.{}, null));
                const object = try emitSourceObject(allocator, source);
                defer allocator.free(object);
                const outcome = try linkAndRun(allocator, object, null);
                defer allocator.free(outcome.stdout);
                defer allocator.free(outcome.stderr);
                try std.testing.expect(outcome.exited_cleanly);
                const expected_text = try std.fmt.allocPrint(allocator, "{d}\n", .{@as(u64, @intCast(result))});
                defer allocator.free(expected_text);
                try std.testing.expectEqualStrings(expected_text, outcome.stdout);
            }
        }
    }
    // Shifts and bit-not, with per-type fit filtering (overflow results
    // are covered by the trap cases below instead).
    const shift_ops = [_]Op{ .shift_left, .shift_right };
    const signed_shift_pairs = [_][2]i64{ .{ 7, 1 }, .{ -7, 1 }, .{ 7, 2 }, .{ -8, 2 }, .{ -8, 1 } };
    for (signed_types) |ty| {
        for (signed_shift_pairs) |pair| {
            for (shift_ops) |op| {
                const raw_result: i128 = evalArithOp(pair[0], pair[1], op);
                if (!arithFits(ty, raw_result)) continue;
                const source = try std.fmt.allocPrintSentinel(allocator, "main :: () -> u64 {{ a: {s} = {d}; b: {s} = {d}; return u64(i64(a {s} b) + 1000); }}", .{ ty, pair[0], ty, pair[1], arithOpText(op) }, 0);
                defer allocator.free(source);
                const result: i128 = raw_result + 1000;
                var program = try interpreter.Program.init(allocator, source);
                defer program.deinit();
                try std.testing.expectEqual(interpreter.Value{ .integer = result }, try program.run("main", &.{}, null));
                const object = try emitSourceObject(allocator, source);
                defer allocator.free(object);
                const outcome = try linkAndRun(allocator, object, null);
                defer allocator.free(outcome.stdout);
                defer allocator.free(outcome.stderr);
                try std.testing.expect(outcome.exited_cleanly);
                const expected_text = try std.fmt.allocPrint(allocator, "{d}\n", .{@as(u64, @intCast(result))});
                defer allocator.free(expected_text);
                try std.testing.expectEqualStrings(expected_text, outcome.stdout);
            }
        }
        // bit_not per signed type (result always fits its own type).
        {
            const source = try std.fmt.allocPrintSentinel(allocator, "main :: () -> u64 {{ a: {s} = 12; return u64(i64(~a) + 1000); }}", .{ty}, 0);
            defer allocator.free(source);
            var program = try interpreter.Program.init(allocator, source);
            defer program.deinit();
            try std.testing.expectEqual(interpreter.Value{ .integer = 987 }, try program.run("main", &.{}, null));
            const object = try emitSourceObject(allocator, source);
            defer allocator.free(object);
            const outcome = try linkAndRun(allocator, object, null);
            defer allocator.free(outcome.stdout);
            defer allocator.free(outcome.stderr);
            try std.testing.expect(outcome.exited_cleanly);
            try std.testing.expectEqualStrings("987\n", outcome.stdout);
        }
    }
    const unsigned_shift_pairs = [_][2]u64{ .{ 7, 1 }, .{ 100, 2 }, .{ 1, 3 }, .{ 255, 1 } };
    for (unsigned_types) |ty| {
        for (unsigned_shift_pairs) |pair| {
            for (shift_ops) |op| {
                const raw_result: i128 = evalArithOp(pair[0], pair[1], op);
                if (!arithFits(ty, raw_result)) continue;
                const source = try std.fmt.allocPrintSentinel(allocator, "main :: () -> u64 {{ a: {s} = {d}; b: {s} = {d}; return u64(a {s} b); }}", .{ ty, pair[0], ty, pair[1], arithOpText(op) }, 0);
                defer allocator.free(source);
                var program = try interpreter.Program.init(allocator, source);
                defer program.deinit();
                try std.testing.expectEqual(interpreter.Value{ .integer = raw_result }, try program.run("main", &.{}, null));
                const object = try emitSourceObject(allocator, source);
                defer allocator.free(object);
                const outcome = try linkAndRun(allocator, object, null);
                defer allocator.free(outcome.stdout);
                defer allocator.free(outcome.stderr);
                try std.testing.expect(outcome.exited_cleanly);
                const expected_text = try std.fmt.allocPrint(allocator, "{d}\n", .{@as(u64, @intCast(raw_result))});
                defer allocator.free(expected_text);
                try std.testing.expectEqualStrings(expected_text, outcome.stdout);
            }
        }
        {
            const source = try std.fmt.allocPrintSentinel(allocator, "main :: () -> u64 {{ a: {s} = 12; return u64(~a); }}", .{ty}, 0);
            defer allocator.free(source);
            const raw_result: i128 = blk: {
                const bits: u7 = if (std.mem.eql(u8, ty, "u8")) 8 else if (std.mem.eql(u8, ty, "u16")) 16 else if (std.mem.eql(u8, ty, "u32")) 32 else 64;
                break :blk (~@as(i128, 12)) & ((@as(i128, 1) << bits) - 1);
            };
            var program = try interpreter.Program.init(allocator, source);
            defer program.deinit();
            try std.testing.expectEqual(interpreter.Value{ .integer = raw_result }, try program.run("main", &.{}, null));
            const object = try emitSourceObject(allocator, source);
            defer allocator.free(object);
            const outcome = try linkAndRun(allocator, object, null);
            defer allocator.free(outcome.stdout);
            defer allocator.free(outcome.stderr);
            try std.testing.expect(outcome.exited_cleanly);
            const expected_text = try std.fmt.allocPrint(allocator, "{d}\n", .{@as(u64, @intCast(raw_result))});
            defer allocator.free(expected_text);
            try std.testing.expectEqualStrings(expected_text, outcome.stdout);
        }
    }
    // Wrapping ops overflow silently modulo 2^width (signed cases encode
    // the sign bit as a 2^63 marker plus magnitude, avoiding checked casts).
    const wrap_signed_cases = [_]struct { ty: []const u8, a: i128, b: i128, op: Op }{
        .{ .ty = "i8", .a = 100, .b = 100, .op = .wrapping_add },
        .{ .ty = "i8", .a = -100, .b = 100, .op = .wrapping_sub },
        .{ .ty = "i16", .a = -32768, .b = -1, .op = .wrapping_mul },
        .{ .ty = "i32", .a = 2147483647, .b = 1, .op = .wrapping_add },
        .{ .ty = "i64", .a = 9223372036854775807, .b = 1, .op = .wrapping_add },
        .{ .ty = "i64", .a = -9223372036854775807 - 1, .b = -1, .op = .wrapping_mul },
    };
    for (wrap_signed_cases) |case| {
        const source = try std.fmt.allocPrintSentinel(allocator, "main :: () -> u64 {{ a: {s} = {d}; b: {s} = {d}; r: {s} = a {s} b; if r < 0 {{ return u64(-(r + 1)) + 9223372036854775808; }} return u64(r); }}", .{ case.ty, case.a, case.ty, case.b, case.ty, arithOpText(case.op) }, 0);
        defer allocator.free(source);
        const wrapped = wrapArith(case.ty, evalArithOp(case.a, case.b, case.op));
        const expected_u64: u64 = if (wrapped < 0)
            @as(u64, @intCast(-(wrapped + 1))) + 9223372036854775808
        else
            @as(u64, @intCast(wrapped));
        var program = try interpreter.Program.init(allocator, source);
        defer program.deinit();
        try std.testing.expectEqual(interpreter.Value{ .integer = @as(i128, expected_u64) }, try program.run("main", &.{}, null));
        const object = try emitSourceObject(allocator, source);
        defer allocator.free(object);
        const outcome = try linkAndRun(allocator, object, null);
        defer allocator.free(outcome.stdout);
        defer allocator.free(outcome.stderr);
        try std.testing.expect(outcome.exited_cleanly);
        const expected_text = try std.fmt.allocPrint(allocator, "{d}\n", .{expected_u64});
        defer allocator.free(expected_text);
        try std.testing.expectEqualStrings(expected_text, outcome.stdout);
    }
    const wrap_unsigned_cases = [_]struct { ty: []const u8, a: i128, b: i128, op: Op }{
        .{ .ty = "u8", .a = 200, .b = 100, .op = .wrapping_add },
        .{ .ty = "u8", .a = 16, .b = 16, .op = .wrapping_mul },
        .{ .ty = "u32", .a = 4294967295, .b = 2, .op = .wrapping_mul },
        .{ .ty = "u64", .a = 18446744073709551615, .b = 1, .op = .wrapping_add },
    };
    for (wrap_unsigned_cases) |case| {
        const source = try std.fmt.allocPrintSentinel(allocator, "main :: () -> u64 {{ a: {s} = {d}; b: {s} = {d}; return u64(a {s} b); }}", .{ case.ty, case.a, case.ty, case.b, arithOpText(case.op) }, 0);
        defer allocator.free(source);
        const wrapped = wrapArith(case.ty, evalArithOp(case.a, case.b, case.op));
        var program = try interpreter.Program.init(allocator, source);
        defer program.deinit();
        try std.testing.expectEqual(interpreter.Value{ .integer = wrapped }, try program.run("main", &.{}, null));
        const object = try emitSourceObject(allocator, source);
        defer allocator.free(object);
        const outcome = try linkAndRun(allocator, object, null);
        defer allocator.free(outcome.stdout);
        defer allocator.free(outcome.stderr);
        try std.testing.expect(outcome.exited_cleanly);
        const expected_text = try std.fmt.allocPrint(allocator, "{d}\n", .{@as(u64, @intCast(wrapped))});
        defer allocator.free(expected_text);
        try std.testing.expectEqualStrings(expected_text, outcome.stdout);
    }
    // Float operands to bitwise/shift ops are rejected by the checker.
    try std.testing.expectError(error.SemanticError, interpreter.Program.init(allocator, "main :: () -> u64 { x: f64 = 1.5; return u64(x & 1.0); }"));
    // Trap agreement: both engines must fail on boundary violations.
    const traps = [_]struct { source: []const u8, stderr: []const u8 }{
        .{ .source = "main :: () -> u64 { a: i64 = 9223372036854775807; return u64(a + 1); }", .stderr = "overflow" },
        .{ .source = "main :: () -> u64 { a: i64 = -9223372036854775807 - 1; return u64(a - 1); }", .stderr = "overflow" },
        .{ .source = "main :: () -> u64 { a: i8 = 100; b: i8 = 100; return u64(a + b); }", .stderr = "overflow" },
        .{ .source = "main :: () -> u64 { a: u64 = 18446744073709551615; return a + 1; }", .stderr = "overflow" },
        .{ .source = "main :: () -> u64 { a: i64 = -9223372036854775807 - 1; b: i64 = -1; return u64(a / b); }", .stderr = "overflow" },
        .{ .source = "main :: () -> u64 { a: i64 = 42; return u64(a / 0); }", .stderr = "division by zero" },
        .{ .source = "main :: () -> u64 { a: i64 = 42; return u64(a % 0); }", .stderr = "division by zero" },
        .{ .source = "main :: () -> u64 { a: u64 = 1; b: u64 = 64; return a << b; }", .stderr = "overflow" },
        .{ .source = "main :: () -> u64 { a: i64 = 4611686018427387904; return u64(a << 1); }", .stderr = "overflow" },
        .{ .source = "main :: () -> u64 { a: u64 = 18446744073709551615; return a << 1; }", .stderr = "overflow" },
        .{ .source = "main :: () -> u64 { a: u64 = 9223372036854775808; return a << 1; }", .stderr = "overflow" },
        .{ .source = "main :: () -> u64 { a: i8 = 1; b: i8 = 8; return u64(a << b); }", .stderr = "overflow" },
        .{ .source = "main :: () -> u64 { a: i64 = 8; b: i64 = -1; return u64(a >> b); }", .stderr = "overflow" },
        .{ .source = "main :: () -> u64 { a: i8 = 100; b: i8 = 2; return u64(a << b); }", .stderr = "overflow" },
    };
    for (traps) |trap| {
        const source_z = try allocator.dupeSentinel(u8, trap.source, 0);
        defer allocator.free(source_z);
        var program = try interpreter.Program.init(allocator, source_z);
        defer program.deinit();
        const interpreted = program.run("main", &.{}, null);
        if (interpreted) |_| {
            return error.TestExpectedEqual;
        } else |_| {}
        const object = try emitSourceObject(allocator, source_z);
        defer allocator.free(object);
        const outcome = try linkAndRun(allocator, object, null);
        defer allocator.free(outcome.stdout);
        defer allocator.free(outcome.stderr);
        try std.testing.expect(!outcome.exited_cleanly);
        try std.testing.expectEqualStrings(trap.stderr, outcome.stderr);
    }
}

test "range patterns match natively and reject invalid bounds" {
    const allocator = std.testing.allocator;
    try expectX86(allocator,
        \\grade :: (score: i64) -> u64 {
        \\    return match score {
        \\        90..101 => 4,
        \\        80..90 => 3,
        \\        70..80 => 2,
        \\        60..70 => 1,
        \\        _ => 0,
        \\    };
        \\}
        \\kind :: (c: u8) -> u64 {
        \\    return match c {
        \\        '0'..'9' => 1,
        \\        'a'..'z' => 2,
        \\        'A'..'Z' => 3,
        \\        _ => 4,
        \\    };
        \\}
        \\sign :: (n: i64) -> i64 {
        \\    return match n {
        \\        -100..0 => -1,
        \\        0 => 0,
        \\        1..100 => 1,
        \\        _ => 2,
        \\    };
        \\}
        \\Reading :: enum { Value(n: i64), Missing }
        \\reading_band :: (r: Reading) -> u64 {
        \\    return match r {
        \\        .Value(90..101) => 9,
        \\        .Value(_) => 1,
        \\        .Missing => 0,
        \\    };
        \\}
        \\main :: () -> u64 {
        \\    total: u64 = 0;
        \\    total += grade(95) * 1000;
        \\    total += grade(80) * 100;
        \\    total += grade(59) * 10;
        \\    total += kind('7') * 10000;
        \\    total += kind('q') * 100000;
        \\    total += u64(sign(-50) + 10);
        \\    total += u64(sign(50) + 10);
        \\    total += reading_band(.Value(95)) * 1000000;
        \\    return total;
        \\}
    , null, "9214320\n");
    // Empty/inverted ranges and non-exhaustive integer matches are errors.
    try std.testing.expectError(error.SemanticError, interpreter.Program.init(allocator, "main :: () -> u64 { return match 5 { 5..5 => 1, _ => 0 }; }"));
    try std.testing.expectError(error.SemanticError, interpreter.Program.init(allocator, "main :: () -> u64 { return match 5 { 9..2 => 1, _ => 0 }; }"));
    try std.testing.expectError(error.SemanticError, interpreter.Program.init(allocator, "main :: () -> u64 { x: i64 = 5; return match x { 0..10 => 1 }; }"));
    // Full-range interval coverage needs no wildcard (single-column).
    {
        var program = try interpreter.Program.init(allocator, "main :: () -> u64 { x: u8 = 200; return match x { 0..128 => 1, 128..256 => 2 }; }");
        defer program.deinit();
        try std.testing.expectEqual(interpreter.Value{ .integer = 2 }, try program.run("main", &.{}, null));
    }
    try expectX86(allocator, "main :: () -> u64 { x: u8 = 200; return match x { 0..128 => 1, 128..256 => 2 }; }", null, "2\n");
    try std.testing.expectError(error.SemanticError, interpreter.Program.init(allocator, "main :: () -> u64 { x: u8 = 5; return match x { 0..128 => 1, 129..256 => 2 }; }"));
    try std.testing.expectError(error.SemanticError, interpreter.Program.init(allocator, "E :: enum { A }\nmain :: () -> u64 { return match E.A { 0..10 => 1, _ => 0 }; }"));
}

test "type constructors build computed records with composite fields" {
    try expectX86(std.testing.allocator,
        \\SliceOf :: (T: type) -> type { return slice_type(T); }
        \\Wrap :: (T: type) -> type {
        \\    return struct { items: SliceOf(T), fixed: [3]T, next: *T, opt: ?T, many: [*many]T };
        \\}
        \\Bag :: Wrap(u64);
        \\main :: () -> u64 {
        \\    ones: []u64 = fill_slice(1, 7);
        \\    bag := Bag { items: fill_slice(2, 9), fixed: [10, 20, 30], next: &ones[0], opt: 5, many: raw_data(ones) };
        \\    total: u64 = 0;
        \\    total += bag.items[0] + bag.items[1];
        \\    total += bag.fixed[2];
        \\    total += bag.next.*;
        \\    if bag.opt |v| { total += v; }
        \\    total += u64(bag.many[0]);
        \\    return total;
        \\}
    , null, "67\n");
}

test "native module reflection resolves imports and traps out of range" {
    const allocator = std.testing.allocator;
    try expectX86(allocator,
        \\extern find_type :: (name: string) -> ?u64;
        \\extern type_module :: (id: u64) -> u64;
        \\extern module_import_name :: (from_module: u64, to_module: u64) -> ?string;
        \\Item :: struct { v: u64 }
        \\main :: () -> u64 {
        \\    total: u64 = 0;
        \\    if find_type("Item") |iid| {
        \\        total += type_module(iid);
        \\    } else { return 0; }
        \\    if module_import_name(0, 0) |alias| {
        \\        total += 100 + alias.len;
        \\    } else { return 0; }
        \\    return total;
        \\}
    , null, "100\n");
    // Out-of-range module indices trap instead of reading past the tables.
    {
        const object = try emitSourceObject(allocator,
            \\extern module_import_name :: (from_module: u64, to_module: u64) -> ?string;
            \\main :: () -> u64 { if module_import_name(0, 99) |alias| { return alias.len; } return 0; }
        );
        defer allocator.free(object);
        const outcome = try linkAndRun(allocator, object, null);
        defer allocator.free(outcome.stdout);
        defer allocator.free(outcome.stderr);
        try std.testing.expect(!outcome.exited_cleanly);
        try std.testing.expectEqualStrings("invalid host call", outcome.stderr);
    }
}

test "anonymous struct types construct generically and natively" {
    try expectX86(std.testing.allocator,
        \\SliceOf :: (T: type) -> type { return slice_type(T); }
        \\PairOf :: (T: type) -> type { return struct { first: T, second: T }; }
        \\Box :: (T: type) -> type { return struct { items: SliceOf(T), one: T, fixed: [2]T }; }
        \\PairU64 :: PairOf(u64);
        \\BoxU64 :: Box(u64);
        \\main :: () -> u64 {
        \\    p := PairU64 { first: 20, second: 22 };
        \\    b := BoxU64 { items: fill_slice(1, 3), one: 4, fixed: [5, 6] };
        \\    return p.first + p.second + b.items[0] + b.one + b.fixed[0] + b.fixed[1];
        \\}
    , null, "60\n");
}

test "generated data structures run interpreted and natively" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const aa = arena.allocator();
    const entry = try std.Io.Dir.cwd().realPathFileAlloc(io, "examples/datastructures/main.ko", aa);
    var failure: ?@import("modules.zig").Diagnostic = null;
    const graph = try @import("modules.zig").load(io, aa, entry, &failure);
    var gen_failure: ?@import("reflection.zig").GeneratedDiagnostic = null;
    var image = try @import("reflection.zig").compileGraph(allocator, .native, graph, "", .{}, &gen_failure);
    defer image.deinit();
    try std.testing.expectEqual(interpreter.Value{ .integer = 1218 }, try image.run());
    const module = try ir.lowerModule(allocator, &image.program, "main");
    defer module.deinit(allocator);
    var aw: std.Io.Writer.Allocating = .init(allocator);
    defer aw.deinit();
    try emitObject(allocator, &module, &aw.writer);
    const object = try aw.toOwnedSlice();
    defer allocator.free(object);
    const outcome = try linkAndRun(allocator, object, null);
    defer allocator.free(outcome.stdout);
    defer allocator.free(outcome.stderr);
    try std.testing.expect(outcome.exited_cleanly);
    try std.testing.expectEqualStrings("1218\n", outcome.stdout);
}

test "tokenizer example runs interpreted and natively with printed tokens" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const aa = arena.allocator();
    const entry = try std.Io.Dir.cwd().realPathFileAlloc(io, "examples/tokenizer/main.ko", aa);
    var failure: ?@import("modules.zig").Diagnostic = null;
    const graph = try @import("modules.zig").load(io, aa, entry, &failure);
    var gen_failure: ?@import("reflection.zig").GeneratedDiagnostic = null;
    var image = try @import("reflection.zig").compileGraph(allocator, .native, graph, "", .{}, &gen_failure);
    defer image.deinit();
    var capture: std.Io.Writer.Allocating = .init(aa);
    defer capture.deinit();
    const files: @import("runtime.zig").Files = .{ .io = io, .allocator = aa, .out = &capture.writer };
    var run_arena = std.heap.ArenaAllocator.init(allocator);
    defer run_arena.deinit();
    const sample_path = try std.Io.Dir.cwd().realPathFileAlloc(io, "examples/tokenizer/sample.ko", aa);
    try std.testing.expectEqual(interpreter.Value{ .integer = 26 }, try image.runInArenaWithHost(&.{.{ .string = sample_path }}, files.host(), &run_arena));
    const expected_program_output =
        "Ident main\n" ++
        "Op ::\n" ++
        "Op (\n" ++
        "Ident x\n" ++
        "Op :\n" ++
        "Ident u64\n" ++
        "Op )\n" ++
        "Op ->\n" ++
        "Ident u64\n" ++
        "Op {\n" ++
        "Ident y\n" ++
        "Op :=\n" ++
        "Ident x\n" ++
        "Op +\n" ++
        "Number 41\n" ++
        "Op ;\n" ++
        "Ident return\n" ++
        "Ident y\n" ++
        "Op ;\n" ++
        "Op .\n" ++
        "Ident listing\n" ++
        "Str \"hi\\n\"\n" ++
        "Chr 'a'\n" ++
        "Number 1\n" ++
        "Op ..=\n" ++
        "Number 4\n";
    try std.testing.expectEqualStrings(expected_program_output, capture.written());
    const module = try ir.lowerModule(allocator, &image.program, "main");
    defer module.deinit(allocator);
    var aw: std.Io.Writer.Allocating = .init(allocator);
    defer aw.deinit();
    try emitObject(allocator, &module, &aw.writer);
    const object = try aw.toOwnedSlice();
    defer allocator.free(object);
    const outcome = try linkAndRunArgs(allocator, object, null, &.{sample_path});
    defer allocator.free(outcome.stdout);
    defer allocator.free(outcome.stderr);
    try std.testing.expect(outcome.exited_cleanly);
    try std.testing.expectEqualStrings(expected_program_output ++ "26\n", outcome.stdout);
}

test "discard capture runs natively" {
    try expectX86(std.testing.allocator,
        \\main :: () -> u64 {
        \\    n: ?u64 = 42;
        \\    c: u64 = 0;
        \\    if n |_| { c = 7; }
        \\    while n |_| { c += 1; if c == 10 { n = none; } }
        \\    return c;
        \\}
    , null, "10\n");
}

test "match statements whose arms all return lower at block end" {
    // Regression: a discarded match in tail position at a value-returning
    // block end demanded a fallthrough block; the join is unreachable when
    // every arm returns and is now closed as invalid_path.
    try expectX86(std.testing.allocator,
        \\E :: enum { A, B }
        \\f :: (x: E) -> u64 {
        \\    match x {
        \\        .A => { return 1; },
        \\        .B => { return 2; },
        \\    }
        \\}
        \\main :: () -> u64 { return f(.A) + f(.B); }
    , null, "3\n");
}

test "x86 subslices of non-power-of-two elements keep their length" {
    // Regression: subslice saved `begin` in rdx, which scaleReg clobbers
    // with the element size, producing a huge length and walking off the
    // arena. Element size 24 (enum with slice payload) exercises imul.
    try expectX86(std.testing.allocator,
        \\J :: enum { A, B(s: []u64), C(x: u64) }
        \\append_j :: (items: *[]J, count: *u64, value: J) -> void {
        \\    if count.* == items.*.len {
        \\        grown: []J = fill_slice(8, .A);
        \\        for i in 0..count.* { grown[i] = items.*[i]; }
        \\        items.* = grown;
        \\    }
        \\    items.*[count.*] = value;
        \\    count.* += 1;
        \\}
        \\main :: () -> u64 {
        \\    items: []J = fill_slice(0, .A);
        \\    count: u64 = 0;
        \\    append_j(&items, &count, .B(fill_slice(2, 7)));
        \\    append_j(&items, &count, .C(3));
        \\    total: u64 = 0;
        \\    s: []J = items[0..count];
        \\    for item in s {
        \\        match item {
        \\            .A => { total += 0; },
        \\            .B(s2) => { total += s2.len; },
        \\            .C(x) => { total += 40; },
        \\        }
        \\    }
        \\    return total + count;
        \\}
    , null, "44\n");
}

test "comptime-marked procedures fold at call sites" {
    // String-returning comptime proc called from runtime code.
    try expectX86(std.testing.allocator,
        \\comptime greeting :: () -> string { return "hi"; }
        \\main :: () -> u64 { s := greeting(); return u64(s.len) * 100 + u64(s[0]); }
    , null, "304\n");
    // layout_size inside a comptime proc body (type values allowed there).
    try expectX86(std.testing.allocator,
        \\Seed :: struct { v: u16 }
        \\comptime seed_size :: () -> u64 { return layout_size("Seed"); }
        \\main :: () -> u64 { return seed_size() * 10 + 2; }
    , null, "22\n");
    // Local comptime declaration desugars to a comptime expression.
    try expectX86(std.testing.allocator,
        \\main :: () -> u64 {
        \\    comptime base: u64 = 40;
        \\    return base + 2;
        \\}
    , null, "42\n");
}

test "x86 emission traps checked overflow and division by zero" {
    const allocator = std.testing.allocator;
    {
        const object = try emitSourceObject(allocator, "main :: () -> u64 { max: u64 = 18446744073709551615; return max + 1; }");
        defer allocator.free(object);
        const outcome = try linkAndRun(allocator, object, null);
        defer allocator.free(outcome.stdout);
        defer allocator.free(outcome.stderr);
        try std.testing.expect(!outcome.exited_cleanly);
        try std.testing.expectEqualStrings("overflow", outcome.stderr);
    }
    {
        const object = try emitSourceObject(allocator, "main :: () -> u64 { return 42 / 0; }");
        defer allocator.free(object);
        const outcome = try linkAndRun(allocator, object, null);
        defer allocator.free(outcome.stdout);
        defer allocator.free(outcome.stderr);
        try std.testing.expect(!outcome.exited_cleanly);
        try std.testing.expectEqualStrings("division by zero", outcome.stderr);
    }
}

// Conformance corpus runner: every `conformance/**/*.ko` case declares
// its expected outcome in a `// EXPECT:` header line (run <value>,
// trap [stderr], or reject) and must agree across the AST interpreter
// and the direct x86 backend. See docs/CONFORMANCE.md.

const LlvmOutcome = struct { stdout: []u8, stderr: []u8, exited_cleanly: bool };

fn linkRunLlvm(allocator: std.mem.Allocator, module: *const ir.Module, exe_args: []const []const u8) !LlvmOutcome {
    var aw: std.Io.Writer.Allocating = .init(allocator);
    defer aw.deinit();
    try @import("llvm_backend.zig").emitModule(allocator, module, &aw.writer);
    const ll_text = try aw.toOwnedSlice();
    defer allocator.free(ll_text);
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    const io = std.testing.io;
    try dir.dir.writeFile(io, .{ .sub_path = "prog.ll", .data = ll_text });
    const ll_path = try dir.dir.realPathFileAlloc(io, "prog.ll", allocator);
    defer allocator.free(ll_path);
    const exe_path = try std.fs.path.join(allocator, &.{ std.fs.path.dirname(ll_path).?, "prog" });
    defer allocator.free(exe_path);
    const compiled = try std.process.run(allocator, io, .{ .argv = &.{ "zig", "cc", ll_path, "-o", exe_path } });
    defer allocator.free(compiled.stdout);
    defer allocator.free(compiled.stderr);
    if (!compiled.term.success()) {
        std.debug.print("conformance zig cc failed:\n{s}{s}\n--- prog.ll ---\n{s}\n", .{ compiled.stdout, compiled.stderr, ll_text });
        return error.CompileFailed;
    }
    var run_argv: std.ArrayList([]const u8) = .empty;
    defer run_argv.deinit(allocator);
    try run_argv.append(allocator, exe_path);
    try run_argv.appendSlice(allocator, exe_args);
    const ran = try std.process.run(allocator, io, .{ .argv = run_argv.items });
    return .{ .stdout = ran.stdout, .stderr = ran.stderr, .exited_cleanly = ran.term.success() };
}


/// True when the source calls runtime reflection host procedures (which
/// are undefined symbols on the LLVM backend by design).
fn usesRuntimeReflection(data: []const u8) bool {
    const names = [_][]const u8{
        "find_type",          "type_name",        "type_size",       "type_alignment",
        "field_count",        "field_offset",     "field_size",      "field_name",
        "field_type",         "record_type",      "pointer_pointee", "slice_element",
        "enum_type",          "enum_size",        "enum_tag_type",   "enum_payload_offset",
        "variant_count",      "variant_field_count", "variant_field_offset",
        "variant_field_type", "variant_name",     "variant_field_name",
        "wrapped_payload_type", "wrapped_payload_offset", "type_tag",
        "failure_payload_type", "is_integer_type", "is_float_type", "is_bool_type",
        "is_string_type", "is_record_type", "is_enum_type", "is_optional_type",
        "is_slice_type", "is_array_type", "is_signed_integer_type",
        "is_unsigned_integer_type", "is_pointer_type", "array_element",
        "type_module", "module_import_name",
    };
    for (names) |name| {
        if (std.mem.indexOf(u8, data, name) != null) return true;
    }
    return false;
}

fn decodeConformanceEscapes(allocator: std.mem.Allocator, raw: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    var i: usize = 0;
    while (i < raw.len) {
        if (raw[i] == '\\' and i + 1 < raw.len) {
            i += 1;
            try out.append(allocator, switch (raw[i]) {
                'n' => '\n',
                't' => '\t',
                'r' => '\r',
                else => raw[i],
            });
        } else {
            try out.append(allocator, raw[i]);
        }
        i += 1;
    }
    return out.toOwnedSlice(allocator);
}

fn runConformanceCase(allocator: std.mem.Allocator, case_name: []const u8, main_path: []const u8, data: []const u8) !void {
    const Expectation = enum { run, trap, reject };
    var kind: Expectation = undefined;
    var expected_value: i128 = 0;
    var check_value = true;
    var expected_stderr: []const u8 = "";
    var expected_stdout_raw: ?[]const u8 = null;
    var arg_buf: [16][]const u8 = undefined;
    var arg_count: usize = 0;
    var found = false;
    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \r\t");
        if (!std.mem.startsWith(u8, trimmed, "// EXPECT:")) continue;
        const rest = std.mem.trim(u8, trimmed["// EXPECT:".len..], " \r\t");
        found = true;
        const is_run = std.mem.startsWith(u8, rest, "run ");
        const is_output = std.mem.startsWith(u8, rest, "output ");
        if (is_run or is_output) {
            kind = .run;
            var cursor = std.mem.trim(u8, rest[if (is_run) 4 else 7..], " \r\t");
            // Value token (or `-` for unchecked/unit return).
            const value_end = std.mem.indexOfAny(u8, cursor, " \t") orelse cursor.len;
            const value_token = cursor[0..value_end];
            cursor = std.mem.trim(u8, cursor[value_end..], " \r\t");
            if (!std.mem.eql(u8, value_token, "-")) {
                expected_value = std.fmt.parseInt(i128, value_token, 10) catch {
                    std.debug.print("conformance {s}: bad run expectation\n", .{case_name});
                    return error.TestExpectedEqual;
                };
            } else {
                check_value = false;
            }
            // Suffix parameters: args=a,b,c and stdout="...escapes...".
            while (cursor.len != 0) {
                if (std.mem.startsWith(u8, cursor, "args=")) {
                    const arg_text = cursor[5..];
                    const arg_end = std.mem.indexOfAny(u8, arg_text, " \t") orelse arg_text.len;
                    const list = arg_text[0..arg_end];
                    if (list.len != 0) {
                        var parts = std.mem.splitScalar(u8, list, ',');
                        while (parts.next()) |part| {
                            if (arg_count >= arg_buf.len) return error.TestExpectedEqual;
                            arg_buf[arg_count] = part;
                            arg_count += 1;
                        }
                    }
                    cursor = std.mem.trim(u8, arg_text[arg_end..], " \r\t");
                } else if (std.mem.startsWith(u8, cursor, "stdout=\"")) {
                    const body = cursor["stdout=\"".len..];
                    var scan: usize = 0;
                    var closing: usize = body.len;
                    while (scan < body.len) {
                        if (body[scan] == '\\') {
                            scan += 2;
                            continue;
                        }
                        if (body[scan] == '"') {
                            closing = scan;
                            break;
                        }
                        scan += 1;
                    }
                    expected_stdout_raw = body[0..closing];
                    cursor = std.mem.trim(u8, body[closing + 1 ..], " \r\t");
                } else {
                    std.debug.print("conformance {s}: bad expectation suffix '{s}'\n", .{ case_name, cursor });
                    return error.TestExpectedEqual;
                }
            }
            if (is_output and expected_stdout_raw == null) {
                std.debug.print("conformance {s}: output expectation needs stdout=\"...\"\n", .{case_name});
                return error.TestExpectedEqual;
            }
        } else if (std.mem.startsWith(u8, rest, "trap")) {
            kind = .trap;
            const after = std.mem.trim(u8, rest[4..], " \r\t");
            if (std.mem.startsWith(u8, after, "args=")) {
                const arg_end = std.mem.indexOfAny(u8, after[5..], " \t") orelse after.len - 5;
                const list = after[5..][0..arg_end];
                if (list.len != 0) {
                    var parts = std.mem.splitScalar(u8, list, ',');
                    while (parts.next()) |part| {
                        if (arg_count >= arg_buf.len) return error.TestExpectedEqual;
                        arg_buf[arg_count] = part;
                        arg_count += 1;
                    }
                }
                expected_stderr = std.mem.trim(u8, after[5 + arg_end ..], " \r\t");
            } else {
                expected_stderr = after;
            }
        } else if (std.mem.eql(u8, rest, "reject")) {
            kind = .reject;
        } else {
            std.debug.print("conformance {s}: unknown expectation '{s}'\n", .{ case_name, rest });
            return error.TestExpectedEqual;
        }
        break;
    }
    if (!found) {
        std.debug.print("conformance {s}: missing EXPECT header\n", .{case_name});
        return error.TestExpectedEqual;
    }

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const aa = arena.allocator();
    const case_args = arg_buf[0..arg_count];
    const io = std.testing.io;
    const entry = try std.Io.Dir.cwd().realPathFileAlloc(io, main_path, aa);
    var load_failure: ?@import("modules.zig").Diagnostic = null;
    const deps = @import("modules.zig").discoverDependencies(io, aa, entry, &load_failure) catch |err| {
        if (kind == .reject) return;
        std.debug.print("conformance {s}: deps discovery failed: {s}\n", .{ case_name, @errorName(err) });
        return err;
    };
    const graph = @import("modules.zig").loadWithDependencies(io, aa, entry, deps, &load_failure) catch |err| {
        if (kind == .reject) return;
        std.debug.print("conformance {s}: graph load failed: {s}\n", .{ case_name, @errorName(err) });
        return err;
    };
    var gen_failure: ?@import("reflection.zig").GeneratedDiagnostic = null;
    var image = @import("reflection.zig").compileGraph(allocator, .native, graph, "", .{}, &gen_failure) catch |err| {
        if (gen_failure) |*problem| problem.deinit(allocator);
        if (kind == .reject and (err == error.SemanticError or err == error.CompileError)) return;
        std.debug.print("conformance {s}: compile failed: {s}\n", .{ case_name, @errorName(err) });
        return err;
    };
    defer image.deinit();
    if (gen_failure) |*problem| problem.deinit(allocator);
    if (kind == .reject) {
        std.debug.print("conformance {s}: expected reject but compiled\n", .{case_name});
        return error.TestExpectedEqual;
    }
    // Argument values shared by the interpreter legs (native legs pass
    // the raw strings as argv).
    const arg_values = try aa.alloc(interpreter.Value, case_args.len);
    for (arg_values, case_args) |*value, argument| value.* = .{ .string = argument };
    const expected_stdout: ?[]u8 = if (expected_stdout_raw) |raw| try decodeConformanceEscapes(aa, raw) else null;
    if (kind == .run) {
        // AST-interpreter leg with captured stdout.
        var capture: std.Io.Writer.Allocating = .init(aa);
        var err_capture: std.Io.Writer.Allocating = .init(aa);
        const files: @import("runtime.zig").Files = .{ .io = io, .allocator = aa, .out = &capture.writer, .err_out = &err_capture.writer };
        var run_arena = std.heap.ArenaAllocator.init(allocator);
        defer run_arena.deinit();
        const interpreted = try image.runInArenaWithHost(arg_values, files.host(), &run_arena);
        if (check_value and (interpreted != .integer or interpreted.integer != expected_value)) {
            std.debug.print("conformance {s}: interpreter gave {any}, want {d}\n", .{ case_name, interpreted, expected_value });
            return error.TestExpectedEqual;
        }
        if (expected_stdout) |want| {
            if (!std.mem.eql(u8, want, capture.written())) {
                std.debug.print("conformance {s}: interpreter stdout '{s}', want '{s}'\n", .{ case_name, capture.written(), want });
                return error.TestExpectedEqual;
            }
        }
        // IR-interpreter leg.
        {
            var scratch = std.heap.ArenaAllocator.init(allocator);
            defer scratch.deinit();
            var ir_capture: std.Io.Writer.Allocating = .init(scratch.allocator());
            var ir_err: std.Io.Writer.Allocating = .init(scratch.allocator());
            const ir_files: @import("runtime.zig").Files = .{ .io = io, .allocator = scratch.allocator(), .out = &ir_capture.writer, .err_out = &ir_err.writer };
            const ir_result = try image.runViaIr(arg_values, ir_files.host(), &scratch);
            if (check_value and (ir_result != .integer or ir_result.integer != expected_value)) {
                std.debug.print("conformance {s}: IR interpreter gave {any}, want {d}\n", .{ case_name, ir_result, expected_value });
                return error.TestExpectedEqual;
            }
            if (expected_stdout) |want| {
                if (!std.mem.eql(u8, want, ir_capture.written())) {
                    std.debug.print("conformance {s}: IR stdout '{s}', want '{s}'\n", .{ case_name, ir_capture.written(), want });
                    return error.TestExpectedEqual;
                }
            }
        }
        const module = try ir.lowerModule(allocator, &image.program, "main");
        defer module.deinit(allocator);
        var aw: std.Io.Writer.Allocating = .init(allocator);
        defer aw.deinit();
        try emitObject(allocator, &module, &aw.writer);
        const object = try aw.toOwnedSlice();
        defer allocator.free(object);
        const outcome = try linkAndRunArgs(allocator, object, null, case_args);
        defer allocator.free(outcome.stdout);
        defer allocator.free(outcome.stderr);
        if (!outcome.exited_cleanly) {
            std.debug.print("conformance {s}: native trapped: {s}\n", .{ case_name, outcome.stderr });
            return error.TestExpectedEqual;
        }
        // Native stdout = program output + the shim's printed return value
        // (only when the return value is checked).
        const expected_text = if (check_value)
            try std.fmt.allocPrint(allocator, "{s}{d}\n", .{ expected_stdout orelse "", expected_value })
        else
            try aa.dupe(u8, expected_stdout orelse "");
        defer if (check_value) allocator.free(expected_text);
        if (!std.mem.eql(u8, expected_text, outcome.stdout)) {
            std.debug.print("conformance {s}: native gave '{s}', want '{s}'\n", .{ case_name, outcome.stdout, expected_text });
            return error.TestExpectedEqual;
        }
        // LLVM leg (skipped for runtime-reflection cases: those host
        // procedures are undefined symbols on LLVM by design).
        if (!usesRuntimeReflection(data)) {
            const llvm_outcome = try linkRunLlvm(allocator, &module, case_args);
            defer allocator.free(llvm_outcome.stdout);
            defer allocator.free(llvm_outcome.stderr);
            if (!llvm_outcome.exited_cleanly or !std.mem.eql(u8, expected_text, llvm_outcome.stdout)) {
                std.debug.print("conformance {s}: LLVM gave '{s}' (clean={any}), want '{s}'\n", .{ case_name, llvm_outcome.stdout, llvm_outcome.exited_cleanly, expected_text });
                return error.TestExpectedEqual;
            }
        }
        return;
    }
    // trap: interpreter must error, native must exit uncleanly.
    {
        var trap_arena = std.heap.ArenaAllocator.init(allocator);
        defer trap_arena.deinit();
        if (image.runInArenaWithHost(arg_values, null, &trap_arena)) |value| {
            std.debug.print("conformance {s}: interpreter returned {any}, want trap\n", .{ case_name, value });
            return error.TestExpectedEqual;
        } else |_| {}
    }
    const module = try ir.lowerModule(allocator, &image.program, "main");
    defer module.deinit(allocator);
    var aw: std.Io.Writer.Allocating = .init(allocator);
    defer aw.deinit();
    try emitObject(allocator, &module, &aw.writer);
    const object = try aw.toOwnedSlice();
    defer allocator.free(object);
    const outcome = try linkAndRunArgs(allocator, object, null, case_args);
    defer allocator.free(outcome.stdout);
    defer allocator.free(outcome.stderr);
    if (outcome.exited_cleanly) {
        std.debug.print("conformance {s}: native exited cleanly, want trap\n", .{case_name});
        return error.TestExpectedEqual;
    }
    if (expected_stderr.len != 0 and !std.mem.eql(u8, expected_stderr, outcome.stderr)) {
        std.debug.print("conformance {s}: native stderr '{s}', want '{s}'\n", .{ case_name, outcome.stderr, expected_stderr });
        return error.TestExpectedEqual;
    }
    // IR-interpreter leg must also trap.
    {
        var scratch = std.heap.ArenaAllocator.init(allocator);
        defer scratch.deinit();
        if (image.runViaIr(arg_values, null, &scratch)) |value| {
            std.debug.print("conformance {s}: IR interpreter returned {any}, want trap\n", .{ case_name, value });
            return error.TestExpectedEqual;
        } else |_| {}
    }
    // LLVM leg must also trap (reuse the module lowered above; skipped
    // for runtime-reflection cases, undefined symbols there by design).
    if (usesRuntimeReflection(data)) return;
    const llvm_outcome = try linkRunLlvm(allocator, &module, case_args);
    defer allocator.free(llvm_outcome.stdout);
    defer allocator.free(llvm_outcome.stderr);
    if (llvm_outcome.exited_cleanly) {
        std.debug.print("conformance {s}: LLVM exited cleanly, want trap\n", .{case_name});
        return error.TestExpectedEqual;
    }
    if (expected_stderr.len != 0 and !std.mem.eql(u8, expected_stderr, llvm_outcome.stderr)) {
        std.debug.print("conformance {s}: LLVM stderr '{s}', want '{s}'\n", .{ case_name, llvm_outcome.stderr, expected_stderr });
        return error.TestExpectedEqual;
    }
}

// Conformance corpus runner: every case under conformance/ declares its
// expected outcome in a `// EXPECT:` header line (run <value>, trap
// [stderr], or reject) and must agree across the pipeline interpreter
// and the direct x86 backend. Single-file cases are written to a temp
// dir; directory cases (with main.ko) load in place, including ko.deps
// discovery. See docs/CONFORMANCE.md.
test "conformance corpus agrees across interpreter and direct backend" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const categories = [_][]const u8{
        "arithmetic",      "comptime",       "control-flow", "diagnostics",
        "lifetimes",       "modules",        "ownership",    "pattern-matching",
        "reflection",      "runtime",        "specialization", "syntax",
        "types",
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var count: usize = 0;
    for (categories) |cat| {
        const dir_path = try std.fmt.allocPrint(allocator, "conformance/{s}", .{cat});
        defer allocator.free(dir_path);
        var dir = try std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true });
        defer dir.close(io);
        var it = dir.iterate();
        while (try it.next(io)) |entry| {
            if (entry.kind == .file and std.mem.endsWith(u8, entry.name, ".ko")) {
                const full = try std.fmt.allocPrint(allocator, "conformance/{s}/{s}", .{ cat, entry.name });
                defer allocator.free(full);
                const data = try std.Io.Dir.cwd().readFileAlloc(io, full, allocator, .limited(1 << 20));
                defer allocator.free(data);
                const sub = try std.fmt.allocPrint(allocator, "case{d}", .{count});
                defer allocator.free(sub);
                try tmp.dir.createDirPath(io, sub);
                const rel = try std.fs.path.join(allocator, &.{ sub, "main.ko" });
                defer allocator.free(rel);
                try tmp.dir.writeFile(io, .{ .sub_path = rel, .data = data });
                const main_path = try tmp.dir.realPathFileAlloc(io, rel, allocator);
                defer allocator.free(main_path);
                try runConformanceCase(allocator, full, main_path, data);
                count += 1;
            } else if (entry.kind == .directory) {
                const main_rel = try std.fmt.allocPrint(allocator, "conformance/{s}/{s}/main.ko", .{ cat, entry.name });
                defer allocator.free(main_rel);
                const data = std.Io.Dir.cwd().readFileAlloc(io, main_rel, allocator, .limited(1 << 20)) catch continue;
                defer allocator.free(data);
                try runConformanceCase(allocator, main_rel, main_rel, data);
                count += 1;
            }
        }
    }
    try std.testing.expect(count >= 15);
}

test "x86 emission runs signed arithmetic, casts, booleans, and externals" {
    try expectX86(std.testing.allocator, "main :: () -> i64 { return -7 / 2; }", null, "-3\n");
    try expectX86(std.testing.allocator, "main :: () -> i64 { return -7 % 2; }", null, "-1\n");
    try expectX86(std.testing.allocator, "main :: () -> u64 { v: u64 = 200; return u64(u8(v)); }", null, "200\n");
    try expectX86(std.testing.allocator, "main :: () -> bool { return 1 < 2 && 3 == 3; }", null, "true\n");
    try expectX86(std.testing.allocator,
        \\extern add_one :: (n: u64) -> u64;
        \\main :: () -> u64 { return add_one(41); }
    , "unsigned long long ko_ext_add_one(unsigned long long n) { return n + 1; }\n", "42\n");
}
