//! Native backend scaffold: emit LLVM IR text for a lowered module.
//!
//! This proves the ABI and memory decisions against the executable IR while
//! `zig cc` (the pinned toolchain's bundled Clang/LLD) handles encoding and
//! linking (see `docs/BACKEND_DESIGN.md`):
//!
//! - all-spill frames: every IR local and every IR value gets an alloca slot
//!   in the entry block, instructions store results into their slot, and
//!   operands load from slots. No register allocation yet.
//! - internal convention: scalars pass by value; every non-scalar (string,
//!   slice, record, array, enum, wrapper) passes by pointer to a
//!   caller-owned copy and returns through a hidden `sret` pointer.
//!   Externals use the same convention in this scaffold, except the
//!   compiler-provided `read_text`, which is defined natively below.
//! - aggregates are byte-exact `TypeTable` layouts: records are named LLVM
//!   structs with explicit padding, enums and optional/fallible wrappers are
//!   byte storage with tag/payload at layout offsets, all accessed through
//!   `getelementptr i8`.
//! - checked operations (overflow, division by zero, out-of-range casts and
//!   bounds) trap through `@ko_check(cond, msg, len)`, which writes the
//!   message to stderr and exits 1, mirroring interpreter traps.
//! - dynamic allocation is a single virtual-memory arena: a large
//!   `PROT_NONE` reservation committed page-by-page with `mprotect` (the
//!   reserve/commit split from Ginger Bill's virtual-memory article), bump
//!   allocation with alignment, whole-arena lifetime. `fill_slice` and
//!   `read_text` allocate from it.
//!
//! Anything outside the supported subset is
//! `error.UnsupportedIrOperation`, never a guess.

const std = @import("std");
const Ast = @import("Ast.zig");
const ir = @import("ir.zig");
const interpreter = @import("interpreter.zig");
const sema = @import("sema.zig");
const records = @import("records.zig");
const modules = @import("modules.zig");
const runtime = @import("runtime.zig");
const ir_interpreter = @import("ir_interpreter.zig");
const x86_backend = @import("x86_backend.zig");

pub const EmitError = std.mem.Allocator.Error || std.Io.Writer.Error || error{
    UnsupportedIrOperation,
    InvalidIr,
};

const Emitter = struct {
    allocator: std.mem.Allocator,
    module: *const ir.Module,
    writer: *std.Io.Writer,
    types: records.TypeTable,
    string_literals: std.ArrayList(StringLiteral) = .empty,
    record_types_needed: std.ArrayList(records.TypeId) = .empty,
    enum_types_seen: std.ArrayList(records.TypeId) = .empty,
    array_types_seen: std.ArrayList(records.TypeId) = .empty,
    slice_types_seen: std.ArrayList(records.TypeId) = .empty,
    needs_string_type: bool = false,
    needs_slice_type: bool = false,
    needs_memcmp: bool = false,
    needs_read_text: bool = false,
    needs_trim: bool = false,
    needs_lowercase: bool = false,
    needs_print_text: bool = false,
    needs_print_bytes: bool = false,
    needs_eprint_text: bool = false,
    needs_eprint_bytes: bool = false,
    needs_write_text: bool = false,
    overflow_intrinsics: std.StringHashMapUnmanaged(void) = .empty,

    const StringLiteral = struct { declaration: Ast.NodeId, range: ir.Range };

    const TrapKind = enum { overflow, div_zero, bounds };

    fn emitModule(self: *Emitter) EmitError!void {
        defer self.overflow_intrinsics.deinit(self.allocator);
        defer self.string_literals.deinit(self.allocator);
        defer self.record_types_needed.deinit(self.allocator);
        defer self.enum_types_seen.deinit(self.allocator);
        defer self.array_types_seen.deinit(self.allocator);
        defer self.slice_types_seen.deinit(self.allocator);
        try self.scan();
        try self.writer.writeAll("; ko LLVM IR (scaffold emitter)\n\n");
        if (self.needs_string_type) try self.writer.writeAll("%ko_string = type { ptr, i64 }\n");
        if (self.needs_slice_type) try self.writer.writeAll("%ko_slice = type { ptr, i64 }\n");
        if (self.needs_string_type or self.needs_slice_type) try self.writer.writeAll("\n");
        try self.emitTypeDefinitions();
        try self.emitStringGlobals();
        try self.emitTrapRuntime();
        try self.emitArenaRuntime();
        try self.emitReadText();
        try self.emitTextBuiltins();
        try self.emitOutputExterns();
        try self.emitWriteText();
        try self.emitDeclarations();
        for (self.module.procedures) |entry| {
            if (entry.body) |body| try self.emitFunction(entry, body);
        }
        try self.emitShim();
    }

    fn collectType(self: *Emitter, ty: sema.ScalarType) EmitError!void {
        switch (ty) {
            .record => |id| {
                for (self.record_types_needed.items) |existing| if (existing == id) return;
                try self.record_types_needed.append(self.allocator, id);
                const descriptor = self.types.record(id) orelse return error.InvalidIr;
                for (descriptor.fields) |field| {
                    const field_ty = sema.fieldType(self.types, field.type_id) orelse return error.UnsupportedIrOperation;
                    try self.collectType(field_ty);
                }
            },
            .enumeration => |id| {
                // Recursive enums (e.g. Json via []Json) revisit this type:
                // mark visited before descending into variant fields.
                for (self.enum_types_seen.items) |existing| if (existing == id) return;
                try self.enum_types_seen.append(self.allocator, id);
                const layout = self.types.enumeration(id) orelse return error.InvalidIr;
                for (layout.variants) |variant| {
                    for (variant.fields) |field| {
                        const field_ty = sema.fieldType(self.types, field.type_id) orelse return error.UnsupportedIrOperation;
                        try self.collectType(field_ty);
                    }
                }
            },
            .array => |id| {
                for (self.array_types_seen.items) |existing| if (existing == id) return;
                try self.array_types_seen.append(self.allocator, id);
                const layout = self.types.array(id) orelse return error.InvalidIr;
                const elem_ty = sema.fieldType(self.types, layout.ty.element) orelse return error.UnsupportedIrOperation;
                try self.collectType(elem_ty);
            },
            .slice => |id| {
                self.needs_slice_type = true;
                for (self.slice_types_seen.items) |existing| if (existing == id) return;
                try self.slice_types_seen.append(self.allocator, id);
                const elem = self.types.sliceElement(id) orelse return error.InvalidIr;
                const elem_ty = sema.fieldType(self.types, elem) orelse return error.UnsupportedIrOperation;
                try self.collectType(elem_ty);
            },
            .string => self.needs_string_type = true,
            .optional => |payload| try self.collectType(payload.scalar()),
            .fallible => |payload| try self.collectType(payload.scalar()),
            .fallible_optional => |payload| try self.collectType(payload.scalar()),
            else => {},
        }
    }

    fn scan(self: *Emitter) EmitError!void {
        const frame = self.allocator;
        for (self.module.procedures) |entry| {
            if (entry.body) |body| {
                for (body.locals) |local| try self.collectType(local.ty);
                if (body.result_type) |ty| try self.collectType(ty);
                for (body.instructions) |instruction| {
                    try self.collectType(instruction.ty);
                    if (instruction.ty == .string) self.needs_string_type = true;
                    switch (instruction.operation) {
                        .string => |range| {
                            self.needs_string_type = true;
                            for (self.string_literals.items) |existing| {
                                if (std.meta.eql(existing.declaration, entry.declaration) and
                                    existing.range.start == range.start and existing.range.count == range.count) break;
                            } else try self.string_literals.append(frame, .{ .declaration = entry.declaration, .range = range });
                        },
                        .trim => self.needs_trim = true,
                        .lowercase => self.needs_lowercase = true,
                        .equal, .not_equal => {
                            if (instruction.ty == .boolean) {
                                const operands = if (instruction.operation == .equal) instruction.operation.equal else instruction.operation.not_equal;
                                if (body.instructions[operands[0]].ty == .string) self.needs_memcmp = true;
                            }
                        },
                        .add, .sub, .mul => {
                            const ty = instruction.ty;
                            if (ty == .integer) {
                                const name = try std.fmt.allocPrint(frame, "llvm.{s}{s}.with.overflow.{s}", .{
                                    switch (instruction.operation) {
                                        .add => if (isSigned(ty.integer)) "sadd" else "uadd",
                                        .sub => if (isSigned(ty.integer)) "ssub" else "usub",
                                        else => if (isSigned(ty.integer)) "smul" else "umul",
                                    },
                                    "",
                                    try self.intType(ty),
                                });
                                try self.overflow_intrinsics.put(frame, name, {});
                            }
                        },
                        else => {},
                    }
                }
            } else {
                // Externals: collect signature types so record definitions exist
                // for aggregate params/results, and recognize the one external
                // the compiler defines natively (`read_text`).
                const program = self.module.program;
                const procedure = self.procedureNode(entry.declaration) orelse return error.InvalidIr;
                const parts = program.forest.children(procedure);
                for (program.forest.children(parts[0])) |parameter| {
                    try self.collectType(program.checked.typeOf(parameter) orelse return error.InvalidIr);
                }
                // Void results have an untyped result node; only collect typed ones.
                if (parts.len == 3) {
                    if (program.checked.typeOf(parts[1])) |result_node_ty| try self.collectType(result_node_ty);
                }
                const result_ty = if (parts.len == 3) program.checked.typeOf(parts[1]) else null;
                const param_ty = if (program.forest.children(parts[0]).len == 1)
                    program.checked.typeOf(program.forest.children(parts[0])[0])
                else
                    null;
                if (std.mem.eql(u8, program.forest.spelling(entry.declaration), "read_text") and
                    param_ty != null and param_ty.? == .string and
                    result_ty != null and result_ty.? == .fallible and result_ty.?.fallible == .string)
                    self.needs_read_text = true;
                // std.io output externals, likewise defined natively below.
                const ext_name = program.forest.spelling(entry.declaration);
                const is_text = param_ty != null and param_ty.? == .string;
                const is_bytes = param_ty != null and param_ty.? == .slice and blk: {
                    const elem = self.types.sliceElement(param_ty.?.slice) orelse break :blk false;
                    break :blk std.meta.eql(sema.fieldType(self.types, elem) orelse break :blk false, .{ .integer = .u8 });
                };
                if (std.mem.eql(u8, ext_name, "print_text") and is_text) self.needs_print_text = true;
                if (std.mem.eql(u8, ext_name, "print_bytes") and is_bytes) self.needs_print_bytes = true;
                if (std.mem.eql(u8, ext_name, "eprint_text") and is_text) self.needs_eprint_text = true;
                if (std.mem.eql(u8, ext_name, "eprint_bytes") and is_bytes) self.needs_eprint_bytes = true;
                // write_text(path, text) -> !void: two string params, fallible result.
                const params = program.forest.children(parts[0]);
                if (std.mem.eql(u8, ext_name, "write_text") and params.len == 2 and
                    result_ty != null and result_ty.? == .fallible and
                    program.checked.typeOf(params[0]) != null and program.checked.typeOf(params[0]).? == .string and
                    program.checked.typeOf(params[1]) != null and program.checked.typeOf(params[1]).? == .string)
                    self.needs_write_text = true;
            }
        }
    }

    fn emitStringGlobals(self: *Emitter) EmitError!void {
        for (self.string_literals.items) |literal| {
            var bytes: []const u8 = &.{};
            for (self.module.procedures) |entry| {
                if (!std.meta.eql(entry.declaration, literal.declaration)) continue;
                const body = entry.body orelse continue;
                bytes = body.string_bytes[literal.range.start..][0..literal.range.count];
                break;
            }
            try self.writer.print("@ko_str_{d}_{d}_{d}_{d} = private constant [{d} x i8] c\"", .{
                literal.declaration.file, literal.declaration.index, literal.range.start, literal.range.count, literal.range.count,
            });
            for (bytes) |byte| {
                if (byte >= 0x20 and byte < 0x7f and byte != '"' and byte != '\\') {
                    try self.writer.writeByte(byte);
                } else {
                    try self.writer.print("\\{x:0>2}", .{byte});
                }
            }
            try self.writer.writeAll("\"\n");
        }
        if (self.string_literals.items.len != 0) try self.writer.writeAll("\n");
    }

    fn emitTrapRuntime(self: *Emitter) EmitError!void {
        try self.writer.writeAll(
            \\@ko_msg_overflow = private constant [8 x i8] c"overflow"
            \\@ko_msg_divzero = private constant [16 x i8] c"division by zero"
            \\@ko_msg_bounds = private constant [6 x i8] c"bounds"
            \\@ko_msg_invalid = private constant [12 x i8] c"invalid path"
            \\
            \\declare i64 @write(i32, ptr, i64)
            \\declare void @exit(i32)
            \\declare i32 @printf(ptr, ...)
            \\declare i64 @strlen(ptr)
            \\
        );
        if (self.needs_memcmp) try self.writer.writeAll("declare i64 @memcmp(ptr, ptr, i64)\n");
        try self.writer.writeAll(
            \\declare void @llvm.memcpy.p0.p0.i64(ptr, ptr, i64, i1)
            \\declare void @llvm.memset.p0.i64(ptr, i8, i64, i1)
            \\
        );
        var intrinsic_iter = self.overflow_intrinsics.keyIterator();
        while (intrinsic_iter.next()) |name| {
            const width = name.*[std.mem.lastIndexOfScalar(u8, name.*, '.').? + 1 ..];
            try self.writer.print("declare {{ {0s}, i1 }} @{1s}({0s}, {0s})\n", .{ width, name.* });
        }
        if (self.overflow_intrinsics.count() != 0) try self.writer.writeAll("\n");
        try self.writer.writeAll(
            \\define private void @ko_check(i1 %cond, ptr %msg, i64 %len) {
            \\entry:
            \\  br i1 %cond, label %fail, label %ok
            \\fail:
            \\  %written = call i64 @write(i32 2, ptr %msg, i64 %len)
            \\  call void @exit(i32 1)
            \\  unreachable
            \\ok:
            \\  ret void
            \\}
            \\
        );
    }

    fn emitTypeDefinitions(self: *Emitter) EmitError!void {
        for (self.record_types_needed.items) |id| {
            const descriptor = self.types.record(id) orelse return error.InvalidIr;
            try self.writer.print("%ko_rec_{d} = type {{", .{@backingInt(id)});
            var cursor: usize = 0;
            var first = true;
            for (descriptor.fields) |field| {
                if (field.offset > cursor) {
                    if (!first) try self.writer.writeAll(", ");
                    first = false;
                    try self.writer.print("[{d} x i8]", .{field.offset - cursor});
                }
                if (!first) try self.writer.writeAll(", ");
                first = false;
                const field_ty = sema.fieldType(self.types, field.type_id) orelse return error.UnsupportedIrOperation;
                try self.writer.writeAll(try self.llvmType(field_ty));
                cursor = field.offset + field.size;
            }
            if (descriptor.size > cursor) {
                if (!first) try self.writer.writeAll(", ");
                try self.writer.print("[{d} x i8]", .{descriptor.size - cursor});
            }
            try self.writer.writeAll(" }\n");
        }
        if (self.record_types_needed.items.len != 0) try self.writer.writeAll("\n");
    }

    /// The root arena: one large `PROT_NONE` reservation committed in 1 MiB
    /// chunks as the bump offset grows (reserve/commit split, never moves).
    /// See `docs/BACKEND_DESIGN.md` §Memory model.
    fn emitArenaRuntime(self: *Emitter) EmitError!void {
        try self.writer.writeAll(
            \\@ko_arena_base = private global ptr null
            \\@ko_arena_reserved = private global i64 0
            \\@ko_arena_committed = private global i64 0
            \\@ko_arena_offset = private global i64 0
            \\@ko_msg_oom = private constant [14 x i8] c"out of memory\0A"
            \\
            \\declare ptr @mmap(ptr, i64, i32, i32, i32, i64)
            \\declare i32 @mprotect(ptr, i64, i32)
            \\
            \\define i32 @ko_arena_init(i64 %reserve) {
            \\entry:
            \\  %base = call ptr @mmap(ptr null, i64 %reserve, i32 0, i32 34, i32 -1, i64 0)
            \\  %raw = ptrtoint ptr %base to i64
            \\  %failed = icmp eq i64 %raw, -1
            \\  br i1 %failed, label %fail, label %ok
            \\fail:
            \\  call void @ko_check(i1 true, ptr @ko_msg_oom, i64 14)
            \\  unreachable
            \\ok:
            \\  store ptr %base, ptr @ko_arena_base
            \\  store i64 %reserve, ptr @ko_arena_reserved
            \\  ret i32 0
            \\}
            \\
            \\define ptr @ko_arena_alloc(i64 %size, i64 %align) {
            \\entry:
            \\  %off = load i64, ptr @ko_arena_offset
            \\  %mask = sub i64 0, %align
            \\  %sum = add i64 %off, %align
            \\  %aligned = and i64 %sum, %mask
            \\  %end = add i64 %aligned, %size
            \\  %committed = load i64, ptr @ko_arena_committed
            \\  %need = icmp ugt i64 %end, %committed
            \\  br i1 %need, label %commit, label %ok
            \\commit:
            \\  %rounded = add i64 %end, 1048575
            \\  %new_committed = and i64 %rounded, -1048576
            \\  %reserved = load i64, ptr @ko_arena_reserved
            \\  %too_big = icmp ugt i64 %new_committed, %reserved
            \\  br i1 %too_big, label %fail, label %grow
            \\grow:
            \\  %base = load ptr, ptr @ko_arena_base
            \\  %at = getelementptr i8, ptr %base, i64 %committed
            \\  %pages = sub i64 %new_committed, %committed
            \\  %rc = call i32 @mprotect(ptr %at, i64 %pages, i32 3)
            \\  %rc_ok = icmp eq i32 %rc, 0
            \\  br i1 %rc_ok, label %store_commit, label %fail
            \\store_commit:
            \\  store i64 %new_committed, ptr @ko_arena_committed
            \\  br label %ok
            \\fail:
            \\  call void @ko_check(i1 true, ptr @ko_msg_oom, i64 14)
            \\  unreachable
            \\ok:
            \\  store i64 %end, ptr @ko_arena_offset
            \\  %base2 = load ptr, ptr @ko_arena_base
            \\  %result = getelementptr i8, ptr %base2, i64 %aligned
            \\  ret ptr %result
            \\}
            \\
            \\define private void @ko_fill(ptr %dst, ptr %src, i64 %count, i64 %elem) {
            \\entry:
            \\  %i_slot = alloca i64
            \\  store i64 0, ptr %i_slot
            \\  br label %header
            \\header:
            \\  %i = load i64, ptr %i_slot
            \\  %done = icmp uge i64 %i, %count
            \\  br i1 %done, label %exit, label %body
            \\body:
            \\  %off = mul i64 %i, %elem
            \\  %d = getelementptr i8, ptr %dst, i64 %off
            \\  call void @llvm.memcpy.p0.p0.i64(ptr %d, ptr %src, i64 %elem, i1 false)
            \\  %next = add i64 %i, 1
            \\  store i64 %next, ptr %i_slot
            \\  br label %header
            \\exit:
            \\  ret void
            \\}
            \\
        );
    }

    fn emitReadText(self: *Emitter) EmitError!void {
        if (!self.needs_read_text and !self.needs_write_text) return;
        // Shared failure-message globals for read_text/write_text.
        try self.writer.writeAll(
            \\@ko_msg_invalid_path = private constant [17 x i8] c"invalid file path"
            \\@ko_suffix_openfail = private constant [12 x i8] c": OpenFailed"
            \\
        );
        if (!self.needs_read_text) return;
        const layout = try self.wrapperLayout(.{ .fallible = .string });
        try self.writer.writeAll(
            \\@ko_mode_rb = private constant [3 x i8] c"rb\00"
            \\
            \\declare ptr @fopen(ptr, ptr)
            \\declare i32 @fseek(ptr, i64, i32)
            \\declare i64 @ftell(ptr)
            \\declare i64 @fread(ptr, i64, i64, ptr)
            \\declare i32 @fclose(ptr)
            \\declare ptr @memchr(ptr, i32, i64)
            \\
        );
        try self.writer.print(
            \\define void @ko_ext_read_text(ptr %ko_sret, ptr %ko_arg_0) {{
            \\entry:
            \\  %path = load %ko_string, ptr %ko_arg_0
            \\  %pptr = extractvalue %ko_string %path, 0
            \\  %plen = extractvalue %ko_string %path, 1
            \\  %nul = call ptr @memchr(ptr %pptr, i32 0, i64 %plen)
            \\  %has_nul = icmp ne ptr %nul, null
            \\  br i1 %has_nul, label %fail_invalid, label %open_path
            \\fail_invalid:
            \\  call void @llvm.memset.p0.i64(ptr %ko_sret, i8 0, i64 {d}, i1 false)
            \\  %inv_ptr = getelementptr i8, ptr %ko_sret, i64 {d}
            \\  %inv_global = getelementptr i8, ptr @ko_msg_invalid_path, i64 0
            \\  call void @llvm.memcpy.p0.p0.i64(ptr %inv_ptr, ptr %inv_global, i64 17, i1 false)
            \\  %inv_len_ptr = getelementptr i8, ptr %inv_ptr, i64 8
            \\  store i64 17, ptr %inv_len_ptr
            \\  ret void
            \\open_path:
            \\  %buf_size = add i64 %plen, 1
            \\  %buf = call ptr @ko_arena_alloc(i64 %buf_size, i64 1)
            \\  call void @llvm.memcpy.p0.p0.i64(ptr %buf, ptr %pptr, i64 %plen, i1 false)
            \\  %buf_end = getelementptr i8, ptr %buf, i64 %plen
            \\  store i8 0, ptr %buf_end
            \\  %mode = getelementptr i8, ptr @ko_mode_rb, i64 0
            \\  %file = call ptr @fopen(ptr %buf, ptr %mode)
            \\  %is_null = icmp eq ptr %file, null
            \\  br i1 %is_null, label %fail_open, label %read
            \\fail_open:
            \\  call void @llvm.memset.p0.i64(ptr %ko_sret, i8 0, i64 {d}, i1 false)
            \\  %msg_size = add i64 %plen, 12
            \\  %msg_buf = call ptr @ko_arena_alloc(i64 %msg_size, i64 1)
            \\  call void @llvm.memcpy.p0.p0.i64(ptr %msg_buf, ptr %pptr, i64 %plen, i1 false)
            \\  %suffix_at = getelementptr i8, ptr %msg_buf, i64 %plen
            \\  %suffix_global = getelementptr i8, ptr @ko_suffix_openfail, i64 0
            \\  call void @llvm.memcpy.p0.p0.i64(ptr %suffix_at, ptr %suffix_global, i64 12, i1 false)
            \\  %of_ptr = getelementptr i8, ptr %ko_sret, i64 {d}
            \\  store ptr %msg_buf, ptr %of_ptr
            \\  %of_len_ptr = getelementptr i8, ptr %of_ptr, i64 8
            \\  store i64 %msg_size, ptr %of_len_ptr
            \\  ret void
            \\read:
            \\  %seek_rc = call i32 @fseek(ptr %file, i64 0, i32 2)
            \\  %size = call i64 @ftell(ptr %file)
            \\  %rewind_rc = call i32 @fseek(ptr %file, i64 0, i32 0)
            \\  %data = call ptr @ko_arena_alloc(i64 %size, i64 1)
            \\  %readn = call i64 @fread(ptr %data, i64 1, i64 %size, ptr %file)
            \\  %close_rc = call i32 @fclose(ptr %file)
            \\  call void @llvm.memset.p0.i64(ptr %ko_sret, i8 0, i64 {d}, i1 false)
            \\  store i8 1, ptr %ko_sret
            \\  %ok_ptr = getelementptr i8, ptr %ko_sret, i64 {d}
            \\  store ptr %data, ptr %ok_ptr
            \\  %ok_len_ptr = getelementptr i8, ptr %ok_ptr, i64 8
            \\  store i64 %size, ptr %ok_len_ptr
            \\  ret void
            \\}}
            \\
        , .{ layout.size, layout.payload_offset, layout.size, layout.payload_offset, layout.size, layout.payload_offset });
    }

    /// `trim`/`lowercase` runtime helpers over a `{ptr, len}` header (string
    /// and `[]u8` share that layout). `trim` returns a view into the input;
    /// `lowercase` arena-copies, so literals/shared buffers are never mutated.
    fn emitTextBuiltins(self: *Emitter) EmitError!void {
        if (self.needs_trim) {
            try self.writer.writeAll(
                \\define private void @ko_trim(ptr %src, i64 %len, ptr %out) {
                \\entry:
                \\  %start_slot = alloca i64
                \\  %end_slot = alloca i64
                \\  store i64 0, ptr %start_slot
                \\  store i64 %len, ptr %end_slot
                \\  br label %head_start
                \\head_start:
                \\  %start = load i64, ptr %start_slot
                \\  %end0 = load i64, ptr %end_slot
                \\  %more_start = icmp ult i64 %start, %end0
                \\  br i1 %more_start, label %check_start, label %done_start
                \\check_start:
                \\  %sptr = getelementptr i8, ptr %src, i64 %start
                \\  %sbyte = load i8, ptr %sptr
                \\  %is_space_s = call i1 @ko_is_space(i8 %sbyte)
                \\  br i1 %is_space_s, label %adv_start, label %done_start
                \\adv_start:
                \\  %next_start = add i64 %start, 1
                \\  store i64 %next_start, ptr %start_slot
                \\  br label %head_start
                \\done_start:
                \\  br label %head_end
                \\head_end:
                \\  %start1 = load i64, ptr %start_slot
                \\  %end1 = load i64, ptr %end_slot
                \\  %more_end = icmp ugt i64 %end1, %start1
                \\  br i1 %more_end, label %check_end, label %done_end
                \\check_end:
                \\  %last = sub i64 %end1, 1
                \\  %eptr = getelementptr i8, ptr %src, i64 %last
                \\  %ebyte = load i8, ptr %eptr
                \\  %is_space_e = call i1 @ko_is_space(i8 %ebyte)
                \\  br i1 %is_space_e, label %dec_end, label %done_end
                \\dec_end:
                \\  store i64 %last, ptr %end_slot
                \\  br label %head_end
                \\done_end:
                \\  %start2 = load i64, ptr %start_slot
                \\  %end2 = load i64, ptr %end_slot
                \\  %new_ptr = getelementptr i8, ptr %src, i64 %start2
                \\  %new_len = sub i64 %end2, %start2
                \\  store ptr %new_ptr, ptr %out
                \\  %len_ptr = getelementptr i8, ptr %out, i64 8
                \\  store i64 %new_len, ptr %len_ptr
                \\  ret void
                \\}
                \\
                \\define private i1 @ko_is_space(i8 %byte) {
                \\entry:
                \\  %is32 = icmp eq i8 %byte, 32
                \\  %is9 = icmp eq i8 %byte, 9
                \\  %is10 = icmp eq i8 %byte, 10
                \\  %is13 = icmp eq i8 %byte, 13
                \\  %or0 = or i1 %is32, %is9
                \\  %or1 = or i1 %or0, %is10
                \\  %or2 = or i1 %or1, %is13
                \\  ret i1 %or2
                \\}
                \\
            );
        }
        if (self.needs_lowercase) {
            try self.writer.writeAll(
                \\define private void @ko_lowercase(ptr %src, i64 %len, ptr %out) {
                \\entry:
                \\  %dst = call ptr @ko_arena_alloc(i64 %len, i64 1)
                \\  %i_slot = alloca i64
                \\  store i64 0, ptr %i_slot
                \\  br label %head
                \\head:
                \\  %i = load i64, ptr %i_slot
                \\  %done = icmp uge i64 %i, %len
                \\  br i1 %done, label %exit, label %body
                \\body:
                \\  %s = getelementptr i8, ptr %src, i64 %i
                \\  %byte = load i8, ptr %s
                \\  %ge_a = icmp uge i8 %byte, 65
                \\  %le_z = icmp ule i8 %byte, 90
                \\  %is_upper = and i1 %ge_a, %le_z
                \\  %shifted = add i8 %byte, 32
                \\  %lowered = select i1 %is_upper, i8 %shifted, i8 %byte
                \\  %d = getelementptr i8, ptr %dst, i64 %i
                \\  store i8 %lowered, ptr %d
                \\  %next = add i64 %i, 1
                \\  store i64 %next, ptr %i_slot
                \\  br label %head
                \\exit:
                \\  store ptr %dst, ptr %out
                \\  %len_ptr = getelementptr i8, ptr %out, i64 8
                \\  store i64 %len, ptr %len_ptr
                \\  ret void
                \\}
                \\
            );
        }
    }

    /// `std.io` output externals: one `write(2)` over the header's bytes.
    /// String and byte-slice headers share the `{ptr, len}` layout.
    fn emitOutputExterns(self: *Emitter) EmitError!void {
        const outputs = [_]struct { name: []const u8, needed: bool, fd: u32, header: []const u8 }{
            .{ .name = "print_text", .needed = self.needs_print_text, .fd = 1, .header = "%ko_string" },
            .{ .name = "print_bytes", .needed = self.needs_print_bytes, .fd = 1, .header = "%ko_slice" },
            .{ .name = "eprint_text", .needed = self.needs_eprint_text, .fd = 2, .header = "%ko_string" },
            .{ .name = "eprint_bytes", .needed = self.needs_eprint_bytes, .fd = 2, .header = "%ko_slice" },
        };
        for (outputs) |output| {
            if (!output.needed) continue;
            try self.writer.print(
                \\define void @ko_ext_{s}(ptr %ko_arg_0) {{
                \\entry:
                \\  %header = load {s}, ptr %ko_arg_0
                \\  %data = extractvalue {s} %header, 0
                \\  %len = extractvalue {s} %header, 1
                \\  %written = call i64 @write(i32 {d}, ptr %data, i64 %len)
                \\  ret void
                \\}}
                \\
            , .{ output.name, output.header, output.header, output.header, output.fd });
        }
    }

    /// `write_text(path, text) -> !void`, mirroring `read_text`'s failure
    /// shape: memset the sret wrapper, then store the message header at the
    /// fallible layout's payload offset; success stores tag byte 1.
    fn emitWriteText(self: *Emitter) EmitError!void {
        if (!self.needs_write_text) return;
        const layout = try self.wrapperLayout(.{ .fallible = .unit });
        try self.writer.writeAll(
            \\@ko_mode_wb = private constant [3 x i8] c"wb\00"
            \\
        );
        // fopen/fclose are already declared by emitReadText when both are used;
        // LLVM text rejects duplicate declarations.
        if (!self.needs_read_text) {
            try self.writer.writeAll(
                \\declare ptr @fopen(ptr, ptr)
                \\declare i32 @fclose(ptr)
                \\
            );
        }
        try self.writer.writeAll("declare i64 @fwrite(ptr, i64, i64, ptr)\n\n");
        if (!self.needs_read_text) try self.writer.writeAll("declare ptr @memchr(ptr, i32, i64)\n");
        try self.writer.print(
            \\define void @ko_ext_write_text(ptr %ko_sret, ptr %ko_arg_0, ptr %ko_arg_1) {{
            \\entry:
            \\  %path = load %ko_string, ptr %ko_arg_0
            \\  %pptr = extractvalue %ko_string %path, 0
            \\  %plen = extractvalue %ko_string %path, 1
            \\  %text = load %ko_string, ptr %ko_arg_1
            \\  %tptr = extractvalue %ko_string %text, 0
            \\  %tlen = extractvalue %ko_string %text, 1
            \\  %nul = call ptr @memchr(ptr %pptr, i32 0, i64 %plen)
            \\  %has_nul = icmp ne ptr %nul, null
            \\  br i1 %has_nul, label %fail_invalid, label %open_path
            \\fail_invalid:
            \\  call void @llvm.memset.p0.i64(ptr %ko_sret, i8 0, i64 {d}, i1 false)
            \\  %inv_ptr = getelementptr i8, ptr %ko_sret, i64 {d}
            \\  %inv_global = getelementptr i8, ptr @ko_msg_invalid_path, i64 0
            \\  call void @llvm.memcpy.p0.p0.i64(ptr %inv_ptr, ptr %inv_global, i64 17, i1 false)
            \\  %inv_len_ptr = getelementptr i8, ptr %inv_ptr, i64 8
            \\  store i64 17, ptr %inv_len_ptr
            \\  ret void
            \\open_path:
            \\  %buf_size = add i64 %plen, 1
            \\  %buf = call ptr @ko_arena_alloc(i64 %buf_size, i64 1)
            \\  call void @llvm.memcpy.p0.p0.i64(ptr %buf, ptr %pptr, i64 %plen, i1 false)
            \\  %buf_end = getelementptr i8, ptr %buf, i64 %plen
            \\  store i8 0, ptr %buf_end
            \\  %mode = getelementptr i8, ptr @ko_mode_wb, i64 0
            \\  %file = call ptr @fopen(ptr %buf, ptr %mode)
            \\  %is_null = icmp eq ptr %file, null
            \\  br i1 %is_null, label %fail_open, label %write
            \\fail_open:
            \\  call void @llvm.memset.p0.i64(ptr %ko_sret, i8 0, i64 {d}, i1 false)
            \\  %msg_size = add i64 %plen, 12
            \\  %msg_buf = call ptr @ko_arena_alloc(i64 %msg_size, i64 1)
            \\  call void @llvm.memcpy.p0.p0.i64(ptr %msg_buf, ptr %pptr, i64 %plen, i1 false)
            \\  %suffix_at = getelementptr i8, ptr %msg_buf, i64 %plen
            \\  %suffix_global = getelementptr i8, ptr @ko_suffix_openfail, i64 0
            \\  call void @llvm.memcpy.p0.p0.i64(ptr %suffix_at, ptr %suffix_global, i64 12, i1 false)
            \\  %of_ptr = getelementptr i8, ptr %ko_sret, i64 {d}
            \\  store ptr %msg_buf, ptr %of_ptr
            \\  %of_len_ptr = getelementptr i8, ptr %of_ptr, i64 8
            \\  store i64 %msg_size, ptr %of_len_ptr
            \\  ret void
            \\write:
            \\  %written = call i64 @fwrite(ptr %tptr, i64 1, i64 %tlen, ptr %file)
            \\  %close_rc = call i32 @fclose(ptr %file)
            \\  call void @llvm.memset.p0.i64(ptr %ko_sret, i8 0, i64 {d}, i1 false)
            \\  store i8 1, ptr %ko_sret
            \\  ret void
            \\}}
            \\
        , .{ layout.size, layout.payload_offset, layout.size, layout.payload_offset, layout.size });
    }

    fn definesExternNatively(self: *Emitter, entry: ir.Module.Entry) bool {
        const name = self.module.program.forest.spelling(entry.declaration);
        if (self.needs_read_text and std.mem.eql(u8, name, "read_text")) return true;
        if (self.needs_print_text and std.mem.eql(u8, name, "print_text")) return true;
        if (self.needs_print_bytes and std.mem.eql(u8, name, "print_bytes")) return true;
        if (self.needs_eprint_text and std.mem.eql(u8, name, "eprint_text")) return true;
        if (self.needs_eprint_bytes and std.mem.eql(u8, name, "eprint_bytes")) return true;
        if (self.needs_write_text and std.mem.eql(u8, name, "write_text")) return true;
        return false;
    }

    fn emitDeclarations(self: *Emitter) EmitError!void {
        // Only externals are declared: LLVM assembly rejects a declare followed
        // by a define of the same function, while calls to later-defined
        // internal functions resolve implicitly.
        for (self.module.procedures) |entry| {
            if (entry.body != null) continue;
            if (self.definesExternNatively(entry)) continue;
            const sig = try self.signature(entry);
            try self.writer.print("declare {s} @{s}({s})\n", .{ sig.result, try self.externalName(entry), sig.params });
        }
        try self.writer.writeAll("\n");
    }

    const Signature = struct { result: []const u8, params: []const u8 };

    fn signature(self: *Emitter, entry: ir.Module.Entry) EmitError!Signature {
        var params_buf: std.Io.Writer.Allocating = .init(self.allocator);
        defer params_buf.deinit();
        const writer = &params_buf.writer;
        const body = entry.body;
        const result_type: ?sema.ScalarType = if (body) |b| b.result_type else self.externalResultType(entry);
        const returns_nonscalar = if (result_type) |ty| !isScalarType(ty) else false;
        if (returns_nonscalar) try writer.writeAll("ptr %ko_sret");
        if (body) |b| {
            var first_param = !returns_nonscalar;
            var arg_index: usize = 0;
            for (b.instructions) |instruction| {
                if (instruction.operation != .parameter) continue;
                if (!first_param) try writer.writeAll(", ");
                first_param = false;
                if (isScalarType(instruction.ty)) {
                    try writer.print("{s} %ko_arg_{d}", .{ try self.llvmType(instruction.ty), arg_index });
                } else {
                    try writer.print("ptr %ko_arg_{d}", .{arg_index});
                }
                arg_index += 1;
            }
        } else {
            // Externals: derive the parameter list from the checked signature.
            const program = self.module.program;
            const declaration = entry.declaration;
            const procedure = self.procedureNode(declaration) orelse return error.InvalidIr;
            const parts = program.forest.children(procedure);
            const parameters = program.forest.children(parts[0]);
            var first_param = !returns_nonscalar;
            var arg_index: usize = 0;
            for (parameters) |parameter| {
                const ty = program.checked.typeOf(parameter) orelse return error.InvalidIr;
                if (!first_param) try writer.writeAll(", ");
                first_param = false;
                if (isScalarType(ty)) {
                    try writer.print("{s} %ko_arg_{d}", .{ try self.llvmType(ty), arg_index });
                } else {
                    try writer.print("ptr %ko_arg_{d}", .{arg_index});
                }
                arg_index += 1;
            }
        }
        const result = if (returns_nonscalar)
            "void"
        else if (result_type) |ty| switch (ty) {
            .unit => "void",
            else => try self.llvmType(ty),
        } else "void";
        return .{ .result = result, .params = try params_buf.toOwnedSlice() };
    }

    fn externalResultType(self: *Emitter, entry: ir.Module.Entry) ?sema.ScalarType {
        const program = self.module.program;
        const procedure = self.procedureNode(entry.declaration) orelse return null;
        const parts = program.forest.children(procedure);
        return if (parts.len == 3) program.checked.typeOf(parts[1]) else null;
    }

    fn procedureNode(self: *Emitter, declaration: Ast.NodeId) ?Ast.NodeId {
        const forest = &self.module.program.forest;
        if (declaration.file >= forest.fileCount() or declaration.index >= forest.nodeCount(declaration.file)) return null;
        if (forest.tag(declaration) != .named_decl) return null;
        const node = forest.child(declaration);
        return if (forest.tag(node) == .procedure) node else null;
    }

    fn functionName(self: *Emitter, declaration: Ast.NodeId) EmitError![]const u8 {
        return try std.fmt.allocPrint(self.allocator, "ko_fn_{d}_{d}", .{ declaration.file, declaration.index });
    }

    fn externalName(self: *Emitter, entry: ir.Module.Entry) EmitError![]const u8 {
        return try std.fmt.allocPrint(self.allocator, "ko_ext_{s}", .{self.module.program.forest.spelling(entry.declaration)});
    }

    fn intType(self: *Emitter, ty: sema.ScalarType) EmitError![]const u8 {
        _ = self;
        return switch (ty) {
            .integer => |kind| switch (kind) {
                .i8, .u8 => "i8",
                .i16, .u16 => "i16",
                .i32, .u32 => "i32",
                .i64, .u64 => "i64",
            },
            else => return error.UnsupportedIrOperation,
        };
    }

    fn intBits(self: *Emitter, ty: sema.ScalarType) EmitError!u7 {
        _ = self;
        return switch (ty) {
            .integer => |kind| switch (kind) {
                .i8, .u8 => 8,
                .i16, .u16 => 16,
                .i32, .u32 => 32,
                .i64, .u64 => 64,
            },
            else => return error.UnsupportedIrOperation,
        };
    }

    fn primitiveTypeId(self: *Emitter, primitive: sema.ScalarType.Primitive) EmitError!records.TypeId {
        _ = self;
        return switch (primitive) {
            .unit => .unit,
            .boolean => .boolean,
            .string => .string,
            .integer => |kind| std.meta.stringToEnum(records.TypeId, @tagName(kind)) orelse return error.UnsupportedIrOperation,
            .float => |kind| std.meta.stringToEnum(records.TypeId, @tagName(kind)) orelse return error.UnsupportedIrOperation,
            .slice => |id| id,
            .array => |id| id,
            .pointer => |id| id,
            .many_pointer => |id| id,
            .record => |id| id,
            .enumeration => |id| id,
        };
    }

    const WrapperLayout = struct { size: usize, payload_offset: usize };

    fn wrapperLayout(self: *Emitter, ty: sema.ScalarType) EmitError!WrapperLayout {
        const optional_id = if (ty == .optional) blk: {
            const payload_id = try self.primitiveTypeId(ty.optional);
            break :blk self.findWrapper(.optional, payload_id);
        } else null;
        const id: records.TypeId = switch (ty) {
            .optional => optional_id orelse return error.UnsupportedIrOperation,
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

    fn findWrapper(self: *Emitter, kind: @FieldType(records.WrappedType, "kind"), payload: records.TypeId) ?records.TypeId {
        for (self.types.wrappers, 0..) |wrapper, index| {
            if (wrapper.ty.kind == kind and wrapper.ty.payload == payload)
                return @fromBackingInt(records.wrapper_base + @as(u32, @intCast(index)));
        }
        return null;
    }

    fn successType(ty: sema.ScalarType) ?sema.ScalarType {
        return switch (ty) {
            .fallible => |payload| payload.scalar(),
            .fallible_optional => |payload| .{ .optional = payload },
            else => null,
        };
    }

    fn llvmType(self: *Emitter, ty: sema.ScalarType) EmitError![]const u8 {
        return switch (ty) {
            .unit => "void",
            .meta_type => return error.UnsupportedIrOperation,
            .boolean => "i1",
            .integer => try self.intType(ty),
            .float => |kind| switch (kind) {
                .f32 => "float",
                .f64 => "double",
            },
            .string => "%ko_string",
            .slice => "%ko_slice",
            .array => |id| blk: {
                const layout = self.types.array(id) orelse return error.UnsupportedIrOperation;
                const elem_ty = sema.fieldType(self.types, layout.ty.element) orelse return error.UnsupportedIrOperation;
                break :blk try std.fmt.allocPrint(self.allocator, "[{d} x {s}]", .{ layout.ty.len, try self.llvmType(elem_ty) });
            },
            .record => |id| try std.fmt.allocPrint(self.allocator, "%ko_rec_{d}", .{@backingInt(id)}),
            .enumeration => |id| blk: {
                const layout = self.types.enumeration(id) orelse return error.UnsupportedIrOperation;
                break :blk try std.fmt.allocPrint(self.allocator, "[{d} x i8]", .{layout.size});
            },
            .pointer, .many_pointer => "ptr",
            .optional, .fallible, .fallible_optional => blk: {
                const layout = try self.wrapperLayout(ty);
                break :blk try std.fmt.allocPrint(self.allocator, "[{d} x i8]", .{layout.size});
            },
        };
    }

    fn slotType(self: *Emitter, ty: sema.ScalarType) EmitError![]const u8 {
        if (ty == .unit) return "i8";
        return self.llvmType(ty);
    }

    fn sizeOf(self: *Emitter, ty: sema.ScalarType) EmitError!usize {
        return switch (ty) {
            .unit => 1,
            .meta_type => return error.UnsupportedIrOperation,
            .boolean => 1,
            .integer => (try self.intBits(ty)) / 8,
            .float => |kind| switch (kind) {
                .f32 => 4,
                .f64 => 8,
            },
            .string => 16,
            .slice => 16,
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

    fn alignOf(self: *Emitter, ty: sema.ScalarType) EmitError!usize {
        return switch (ty) {
            .unit => 1,
            .meta_type => return error.UnsupportedIrOperation,
            .boolean => 1,
            .integer => (try self.intBits(ty)) / 8,
            .float => |kind| switch (kind) {
                .f32 => 4,
                .f64 => 8,
            },
            .string => 8,
            .slice => 8,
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
                const payload_align = try self.alignOf(payload_ty);
                // Payload offset already encodes alignment padding; the wrapper's
                // own alignment is the payload alignment (tag packs before it).
                break :blk @max(payload_align, 1);
            },
        };
    }

    const FunctionEmitter = struct {
        emitter: *Emitter,
        entry: ir.Module.Entry,
        body: ir.Procedure,
        result_type: ?sema.ScalarType,
        sret: bool,
        temps: usize = 0,
        param_slots: []usize,
        next_block: usize,
        active_block: usize = 0,

        fn freshTemp(self: *FunctionEmitter) EmitError![]const u8 {
            defer self.temps += 1;
            return try std.fmt.allocPrint(self.emitter.allocator, "%ko_t{d}", .{self.temps});
        }

        fn freshBlock(self: *FunctionEmitter) usize {
            defer self.next_block += 1;
            return self.next_block;
        }

        fn valueSlot(self: *FunctionEmitter, id: ir.ValueId) EmitError![]const u8 {
            return try std.fmt.allocPrint(self.emitter.allocator, "%ko_v{d}", .{id});
        }

        fn localSlot(self: *FunctionEmitter, local: ir.LocalId) EmitError![]const u8 {
            return try std.fmt.allocPrint(self.emitter.allocator, "%ko_loc_{d}", .{local});
        }

        fn write(self: *FunctionEmitter, comptime fmt: []const u8, args: anytype) EmitError!void {
            try self.emitter.writer.print(fmt, args);
        }

        fn trap(self: *FunctionEmitter, kind: Emitter.TrapKind, cond: []const u8) EmitError!void {
            const msg_name = switch (kind) {
                .overflow => "@ko_msg_overflow",
                .div_zero => "@ko_msg_divzero",
                .bounds => "@ko_msg_bounds",
            };
            const msg_len: usize = switch (kind) {
                .overflow => 8,
                .div_zero => 16,
                .bounds => 6,
            };
            try self.write("  call void @ko_check(i1 {s}, ptr {s}, i64 {d})\n", .{ cond, msg_name, msg_len });
        }

        fn scalarTypeOf(self: *FunctionEmitter, id: ir.ValueId) sema.ScalarType {
            return self.body.instructions[id].ty;
        }

        fn loadScalar(self: *FunctionEmitter, id: ir.ValueId) EmitError![]const u8 {
            const ty = self.scalarTypeOf(id);
            const slot_type = try self.emitter.slotType(ty);
            const temp = try self.freshTemp();
            try self.write("  {s} = load {s}, ptr {s}\n", .{ temp, slot_type, try self.valueSlot(id) });
            return temp;
        }

        fn storeScalar(self: *FunctionEmitter, id: ir.ValueId, expr: []const u8) EmitError!void {
            const ty = self.scalarTypeOf(id);
            try self.write("  store {s} {s}, ptr {s}\n", .{ try self.emitter.slotType(ty), expr, try self.valueSlot(id) });
        }

        fn memcpy(self: *FunctionEmitter, dst: []const u8, src: []const u8, size: usize) EmitError!void {
            try self.write("  call void @llvm.memcpy.p0.p0.i64(ptr {s}, ptr {s}, i64 {d}, i1 false)\n", .{ dst, src, size });
        }

        fn memset(self: *FunctionEmitter, dst: []const u8, size: usize) EmitError!void {
            try self.write("  call void @llvm.memset.p0.i64(ptr {s}, i8 0, i64 {d}, i1 false)\n", .{ dst, size });
        }

        fn gepOffset(self: *FunctionEmitter, base: []const u8, offset: usize) EmitError![]const u8 {
            const temp = try self.freshTemp();
            try self.write("  {s} = getelementptr i8, ptr {s}, i64 {d}\n", .{ temp, base, offset });
            return temp;
        }

        fn loadTag(self: *FunctionEmitter, slot: []const u8) EmitError![]const u8 {
            const temp = try self.freshTemp();
            try self.write("  {s} = load i8, ptr {s}\n", .{ temp, slot });
            return temp;
        }

        fn emit(self: *FunctionEmitter) EmitError!void {
            const emitter = self.emitter;
            const sig = try emitter.signature(self.entry);
            try emitter.writer.print("define {s} @{s}({s}) {{\n", .{
                sig.result,
                try emitter.functionName(self.entry.declaration),
                sig.params,
            });
            // All-spill frame: every local and every SSA value gets a slot in
            // the entry block, before any branching can occur.
            for (self.body.locals, 0..) |local, index| {
                try self.write("  {s} = alloca {s}\n", .{
                    try self.localSlot(@intCast(index)),
                    try emitter.slotType(local.ty),
                });
            }
            for (self.body.instructions, 0..) |instruction, id| {
                try self.write("  {s} = alloca {s}\n", .{
                    try self.valueSlot(@intCast(id)),
                    try emitter.slotType(instruction.ty),
                });
            }
            for (self.body.blocks, 0..) |block, block_id| {
                if (block_id != self.active_block) {
                    try self.write("b{d}:\n", .{block_id});
                    self.active_block = block_id;
                }
                const end = block.instructions.start + block.instructions.count;
                for (block.instructions.start..end) |id| {
                    try self.emitInstruction(@intCast(id));
                }
                try self.emitTerminator(block.terminator);
            }
            try emitter.writer.writeAll("}\n\n");
        }

        fn emitTerminator(self: *FunctionEmitter, terminator: ir.Procedure.Terminator) EmitError!void {
            switch (terminator.operation) {
                .return_value => |value| {
                    const ty = self.scalarTypeOf(value);
                    if (isScalarType(ty)) {
                        const loaded = try self.loadScalar(value);
                        try self.write("  ret {s} {s}\n", .{ try self.emitter.llvmType(ty), loaded });
                    } else {
                        try self.memcpy("%ko_sret", try self.valueSlot(value), try self.emitter.sizeOf(ty));
                        try self.write("  ret void\n", .{});
                    }
                },
                .return_void => try self.write("  ret void\n", .{}),
                .invalid_path => {
                    try self.trap(.bounds, "true");
                    try self.write("  unreachable\n", .{});
                },
                .jump => |target| try self.write("  br label %b{d}\n", .{target}),
                .branch => |branch| {
                    const condition = try self.loadScalar(branch.condition);
                    try self.write("  br i1 {s}, label %b{d}, label %b{d}\n", .{ condition, branch.then_block, branch.else_block });
                },
            }
        }

        fn storeWrapperPayload(self: *FunctionEmitter, slot: []const u8, ty: sema.ScalarType, operand: ir.ValueId) EmitError!void {
            const layout = try self.emitter.wrapperLayout(ty);
            const payload_ty = wrapperPayloadType(ty) orelse return error.UnsupportedIrOperation;
            const dest = try self.gepOffset(slot, layout.payload_offset);
            if (isScalarType(payload_ty)) {
                const loaded = try self.loadScalar(operand);
                try self.write("  store {s} {s}, ptr {s}\n", .{ try self.emitter.llvmType(payload_ty), loaded, dest });
            } else {
                try self.memcpy(dest, try self.valueSlot(operand), try self.emitter.sizeOf(payload_ty));
            }
        }

        fn loadWrapperPayload(self: *FunctionEmitter, slot: []const u8, ty: sema.ScalarType, result: ir.ValueId) EmitError!void {
            const layout = try self.emitter.wrapperLayout(ty);
            const payload_ty = wrapperPayloadType(ty) orelse return error.UnsupportedIrOperation;
            const src = try self.gepOffset(slot, layout.payload_offset);
            if (isScalarType(payload_ty)) {
                const temp = try self.freshTemp();
                try self.write("  {s} = load {s}, ptr {s}\n", .{ temp, try self.emitter.llvmType(payload_ty), src });
                try self.storeScalar(result, temp);
            } else {
                try self.memcpy(try self.valueSlot(result), src, try self.emitter.sizeOf(payload_ty));
            }
        }

        fn binaryNumeric(self: *FunctionEmitter, op: enum { add, sub, mul, div, mod, bit_and, bit_or, bit_xor, shift_left, shift_right, wrapping_add, wrapping_sub, wrapping_mul, less, greater, less_eq, greater_eq }, ty: sema.ScalarType, a: ir.ValueId, b: ir.ValueId, result: ir.ValueId) EmitError!void {
            const emitter = self.emitter;
            const av = try self.loadScalar(a);
            const bv = try self.loadScalar(b);
            const llvm_ty = try emitter.llvmType(ty);
            switch (ty) {
                .float => {
                    const temp = try self.freshTemp();
                    switch (op) {
                        .less, .greater, .less_eq, .greater_eq => {
                            const pred = switch (op) {
                                .less => "olt",
                                .greater => "ogt",
                                .less_eq => "ole",
                                else => "oge",
                            };
                            try self.write("  {s} = fcmp {s} {s} {s}, {s}\n", .{ temp, pred, llvm_ty, av, bv });
                        },
                        .add, .sub, .mul, .div => {
                            const opcode = switch (op) {
                                .add => "fadd",
                                .sub => "fsub",
                                .mul => "fmul",
                                else => "fdiv",
                            };
                            try self.write("  {s} = {s} {s} {s}, {s}\n", .{ temp, opcode, llvm_ty, av, bv });
                        },
                        .mod, .bit_and, .bit_or, .bit_xor, .shift_left, .shift_right, .wrapping_add, .wrapping_sub, .wrapping_mul => return error.UnsupportedIrOperation,
                    }
                    try self.storeScalar(result, temp);
                },
                .integer => |kind| {
                    const bits = try emitter.intBits(ty);
                    const int_name = try emitter.intType(ty);
                    switch (op) {
                        .less, .greater, .less_eq, .greater_eq => {
                            const pred = if (isSigned(kind))
                                switch (op) {
                                    .less => "slt",
                                    .greater => "sgt",
                                    .less_eq => "sle",
                                    else => "sge",
                                }
                            else switch (op) {
                                .less => "ult",
                                .greater => "ugt",
                                .less_eq => "ule",
                                else => "uge",
                            };
                            const temp = try self.freshTemp();
                            try self.write("  {s} = icmp {s} {s} {s}, {s}\n", .{ temp, pred, int_name, av, bv });
                            try self.storeScalar(result, temp);
                        },
                        .div, .mod => {
                            const zero_check = try self.freshTemp();
                            try self.write("  {s} = icmp eq {s} {s}, 0\n", .{ zero_check, int_name, bv });
                            try self.trap(.div_zero, zero_check);
                            if (isSigned(kind)) {
                                const min_value: i128 = -(@as(i128, 1) << @intCast(bits - 1));
                                const at_min = try self.freshTemp();
                                const at_neg_one = try self.freshTemp();
                                const both = try self.freshTemp();
                                try self.write("  {s} = icmp eq {s} {s}, {d}\n", .{ at_min, int_name, av, @as(i64, @intCast(min_value)) });
                                try self.write("  {s} = icmp eq {s} {s}, -1\n", .{ at_neg_one, int_name, bv });
                                try self.write("  {s} = and i1 {s}, {s}\n", .{ both, at_min, at_neg_one });
                                try self.trap(.overflow, both);
                            }
                            const temp = try self.freshTemp();
                            const opcode = if (isSigned(kind)) (if (op == .div) "sdiv" else "srem") else (if (op == .div) "udiv" else "urem");
                            try self.write("  {s} = {s} {s} {s}, {s}\n", .{ temp, opcode, int_name, av, bv });
                            try self.storeScalar(result, temp);
                        },
                        .bit_and, .bit_or, .bit_xor => {
                            const temp = try self.freshTemp();
                            const opcode = switch (op) {
                                .bit_and => "and",
                                .bit_or => "or",
                                else => "xor",
                            };
                            try self.write("  {s} = {s} {s} {s}, {s}\n", .{ temp, opcode, int_name, av, bv });
                            try self.storeScalar(result, temp);
                        },
                        .wrapping_add, .wrapping_sub, .wrapping_mul => {
                            // Plain LLVM arithmetic wraps by definition.
                            const temp = try self.freshTemp();
                            const opcode = switch (op) {
                                .wrapping_add => "add",
                                .wrapping_sub => "sub",
                                else => "mul",
                            };
                            try self.write("  {s} = {s} {s} {s}, {s}\n", .{ temp, opcode, int_name, av, bv });
                            try self.storeScalar(result, temp);
                        },
                        .shift_left, .shift_right => {
                            // Range-check the count in its own width first
                            // (negative or >= bits traps), then convert to
                            // the LHS width (sext/zext/trunc as needed).
                            const count_ty = self.scalarTypeOf(b);
                            const count_bits = try emitter.intBits(count_ty);
                            const count_name = try emitter.intType(count_ty);
                            if (isSigned(count_ty.integer)) {
                                const neg = try self.freshTemp();
                                const big = try self.freshTemp();
                                const either = try self.freshTemp();
                                try self.write("  {s} = icmp slt {s} {s}, 0\n", .{ neg, count_name, bv });
                                try self.write("  {s} = icmp sge {s} {s}, {d}\n", .{ big, count_name, bv, bits });
                                try self.write("  {s} = or i1 {s}, {s}\n", .{ either, neg, big });
                                try self.trap(.overflow, either);
                            } else {
                                const too_big = try self.freshTemp();
                                try self.write("  {s} = icmp uge {s} {s}, {d}\n", .{ too_big, count_name, bv, bits });
                                try self.trap(.overflow, too_big);
                            }
                            var count_val = bv;
                            if (count_bits != bits) {
                                const widened = try self.freshTemp();
                                const opcode = if (count_bits < bits)
                                    (if (isSigned(count_ty.integer)) "sext" else "zext")
                                else
                                    "trunc";
                                try self.write("  {s} = {s} {s} {s} to {s}\n", .{ widened, opcode, count_name, bv, int_name });
                                count_val = widened;
                            }
                            const temp = try self.freshTemp();
                            const opcode = switch (op) {
                                .shift_left => "shl",
                                else => if (isSigned(kind)) "ashr" else "lshr",
                            };
                            try self.write("  {s} = {s} {s} {s}, {s}\n", .{ temp, opcode, int_name, av, count_val });
                            if (op == .shift_left) {
                                // Back-shift check: bits lost off the top
                                // cannot be recovered by shifting back.
                                const back = try self.freshTemp();
                                const lost = try self.freshTemp();
                                try self.write("  {s} = {s} {s} {s}, {s}\n", .{ back, if (isSigned(kind)) "ashr" else "lshr", int_name, temp, count_val });
                                try self.write("  {s} = icmp ne {s} {s}, {s}\n", .{ lost, int_name, back, av });
                                try self.trap(.overflow, lost);
                            }
                            try self.storeScalar(result, temp);
                        },
                        .add, .sub, .mul => {
                            const intrinsic = try std.fmt.allocPrint(emitter.allocator, "llvm.{s}{s}.with.overflow.{s}", .{
                                switch (op) {
                                    .add => if (isSigned(kind)) "sadd" else "uadd",
                                    .sub => if (isSigned(kind)) "ssub" else "usub",
                                    else => if (isSigned(kind)) "smul" else "umul",
                                },
                                "",
                                int_name,
                            });
                            const raw = try self.freshTemp();
                            const value_temp = try self.freshTemp();
                            try self.write("  {s} = call {{ {s}, i1 }} @{s}({s} {s}, {s} {s})\n", .{ raw, int_name, intrinsic, int_name, av, int_name, bv });
                            try self.write("  {s} = extractvalue {{ {s}, i1 }} {s}, 0\n", .{ value_temp, int_name, raw });
                            const ovf = try self.freshTemp();
                            try self.write("  {s} = extractvalue {{ {s}, i1 }} {s}, 1\n", .{ ovf, int_name, raw });
                            try self.trap(.overflow, ovf);
                            try self.storeScalar(result, value_temp);
                        },
                    }
                },
                else => return error.UnsupportedIrOperation,
            }
        }

        fn toI64(self: *FunctionEmitter, operand: ir.ValueId) EmitError![]const u8 {
            const ty = self.scalarTypeOf(operand);
            const loaded = try self.loadScalar(operand);
            if (ty == .boolean) {
                const temp = try self.freshTemp();
                try self.write("  {s} = zext i1 {s} to i64\n", .{ temp, loaded });
                return temp;
            }
            const bits = try self.emitter.intBits(ty);
            if (bits == 64) return loaded;
            const temp = try self.freshTemp();
            try self.write("  {s} = {s} {s} {s} to i64\n", .{ temp, if (isSigned(ty.integer)) "sext" else "zext", try self.emitter.intType(ty), loaded });
            return temp;
        }

        fn headerField(self: *FunctionEmitter, slot: []const u8, struct_name: []const u8, field: usize) EmitError![]const u8 {
            const loaded = try self.freshTemp();
            const temp = try self.freshTemp();
            try self.write("  {s} = load {s}, ptr {s}\n", .{ loaded, struct_name, slot });
            try self.write("  {s} = extractvalue {s} {s}, {d}\n", .{ temp, struct_name, loaded, field });
            return temp;
        }

        fn basePtr(self: *FunctionEmitter, operand: ir.ValueId) EmitError![]const u8 {
            const ty = self.scalarTypeOf(operand);
            const slot = try self.valueSlot(operand);
            return switch (ty) {
                .string => self.headerField(slot, "%ko_string", 0),
                .slice => self.headerField(slot, "%ko_slice", 0),
                .many_pointer, .pointer => self.loadScalar(operand),
                .array => slot,
                else => error.UnsupportedIrOperation,
            };
        }

        fn lengthOf(self: *FunctionEmitter, operand: ir.ValueId) EmitError![]const u8 {
            const ty = self.scalarTypeOf(operand);
            const slot = try self.valueSlot(operand);
            return switch (ty) {
                .string => self.headerField(slot, "%ko_string", 1),
                .slice => self.headerField(slot, "%ko_slice", 1),
                .array => |id| blk: {
                    const layout = self.emitter.types.array(id) orelse return error.InvalidIr;
                    break :blk try std.fmt.allocPrint(self.emitter.allocator, "{d}", .{layout.ty.len});
                },
                else => return error.UnsupportedIrOperation,
            };
        }

        fn boundsCheck(self: *FunctionEmitter, index: []const u8, len: []const u8) EmitError!void {
            const bad = try self.freshTemp();
            try self.write("  {s} = icmp uge i64 {s}, {s}\n", .{ bad, index, len });
            try self.trap(.bounds, bad);
        }

        fn elemPtr(self: *FunctionEmitter, base: []const u8, index: []const u8, elem_size: usize) EmitError![]const u8 {
            if (elem_size == 1) {
                const temp = try self.freshTemp();
                try self.write("  {s} = getelementptr i8, ptr {s}, i64 {s}\n", .{ temp, base, index });
                return temp;
            }
            const scaled = try self.freshTemp();
            const temp = try self.freshTemp();
            try self.write("  {s} = mul i64 {s}, {d}\n", .{ scaled, index, elem_size });
            try self.write("  {s} = getelementptr i8, ptr {s}, i64 {s}\n", .{ temp, base, scaled });
            return temp;
        }

        fn loadFromPtr(self: *FunctionEmitter, ptr_expr: []const u8, ty: sema.ScalarType, result: ir.ValueId) EmitError!void {
            if (isScalarType(ty) or ty == .unit) {
                const temp = try self.freshTemp();
                try self.write("  {s} = load {s}, ptr {s}\n", .{ temp, try self.emitter.slotType(ty), ptr_expr });
                try self.storeScalar(result, temp);
            } else {
                try self.memcpy(try self.valueSlot(result), ptr_expr, try self.emitter.sizeOf(ty));
            }
        }

        fn storeToPtr(self: *FunctionEmitter, ptr_expr: []const u8, ty: sema.ScalarType, operand: ir.ValueId) EmitError!void {
            if (isScalarType(ty) or ty == .unit) {
                const loaded = try self.loadScalar(operand);
                try self.write("  store {s} {s}, ptr {s}\n", .{ try self.emitter.slotType(ty), loaded, ptr_expr });
            } else {
                try self.memcpy(ptr_expr, try self.valueSlot(operand), try self.emitter.sizeOf(ty));
            }
        }

        fn indexedElemType(self: *FunctionEmitter, base_ty: sema.ScalarType) EmitError!sema.ScalarType {
            const types = self.emitter.types;
            const element_id: records.TypeId = switch (base_ty) {
                .slice => |id| types.sliceElement(id) orelse return error.UnsupportedIrOperation,
                .array => |id| (types.array(id) orelse return error.UnsupportedIrOperation).ty.element,
                .many_pointer, .pointer => |id| (types.pointer(@backingInt(id)) orelse return error.UnsupportedIrOperation).pointee,
                .string => return .{ .integer = .u8 },
                else => return error.UnsupportedIrOperation,
            };
            return sema.fieldType(types, element_id) orelse return error.UnsupportedIrOperation;
        }

        fn discardResult(self: *FunctionEmitter, id: ir.ValueId) EmitError!void {
            const ty = self.scalarTypeOf(id);
            if (isScalarType(ty) or ty == .unit) {
                try self.storeScalar(id, "0");
            } else {
                try self.memset(try self.valueSlot(id), try self.emitter.sizeOf(ty));
            }
        }

        fn emitCast(self: *FunctionEmitter, id: ir.ValueId, operand: ir.ValueId) EmitError!void {
            const emitter = self.emitter;
            const src_ty = self.scalarTypeOf(operand);
            const dst_ty = self.scalarTypeOf(id);
            const av = try self.loadScalar(operand);
            const result = try self.freshTemp();
            switch (src_ty) {
                .integer => |src_kind| switch (dst_ty) {
                    .integer => |dst_kind| {
                        const src_bits = try emitter.intBits(src_ty);
                        const dst_bits = try emitter.intBits(dst_ty);
                        if (src_bits == dst_bits and std.meta.eql(src_ty, dst_ty)) {
                            // Identity cast (e.g. `x |> u64`): LLVM has no
                            // same-width zext/sext, so store the operand as-is.
                            try self.storeScalar(id, av);
                            return;
                        } else if (src_bits < dst_bits) {
                            const op = if (isSigned(src_kind)) "sext" else "zext";
                            try self.write("  {s} = {s} {s} {s} to {s}\n", .{ result, op, try emitter.intType(src_ty), av, try emitter.intType(dst_ty) });
                        } else {
                            const wide = try self.freshTemp();
                            try self.write("  {s} = {s} {s} {s} to i128\n", .{ wide, if (isSigned(src_kind)) "sext" else "zext", try emitter.intType(src_ty), av });
                            const lo: i128 = if (isSigned(dst_kind)) -(@as(i128, 1) << @intCast(dst_bits - 1)) else 0;
                            const hi: i128 = if (isSigned(dst_kind)) (@as(i128, 1) << @intCast(dst_bits - 1)) - 1 else (@as(i128, 1) << @intCast(dst_bits)) - 1;
                            const below = try self.freshTemp();
                            const above = try self.freshTemp();
                            const in_range = try self.freshTemp();
                            const out_of_range = try self.freshTemp();
                            try self.write("  {s} = icmp sge i128 {s}, {d}\n", .{ below, wide, lo });
                            try self.write("  {s} = icmp sle i128 {s}, {d}\n", .{ above, wide, hi });
                            try self.write("  {s} = and i1 {s}, {s}\n", .{ in_range, below, above });
                            try self.write("  {s} = xor i1 {s}, true\n", .{ out_of_range, in_range });
                            try self.trap(.overflow, out_of_range);
                            try self.write("  {s} = trunc {s} {s} to {s}\n", .{ result, "i128", wide, try emitter.intType(dst_ty) });
                        }
                        try self.storeScalar(id, result);
                    },
                    .float => {
                        const op = if (isSigned(src_kind)) "sitofp" else "uitofp";
                        try self.write("  {s} = {s} {s} {s} to {s}\n", .{ result, op, try emitter.intType(src_ty), av, try emitter.llvmType(dst_ty) });
                        try self.storeScalar(id, result);
                    },
                    else => return error.UnsupportedIrOperation,
                },
                .float => |src_kind| switch (dst_ty) {
                    .integer => |dst_kind| {
                        // Range-check in double (exact for powers of two) before the
                        // conversion, whose out-of-range result would be poison.
                        const widened = if (src_kind == .f32) blk: {
                            const temp = try self.freshTemp();
                            try self.write("  {s} = fpext float {s} to double\n", .{ temp, av });
                            break :blk temp;
                        } else av;
                        const dst_bits = try emitter.intBits(dst_ty);
                        const lo_excl: f64 = if (isSigned(dst_kind)) -std.math.pow(f64, 2, @floatFromInt(@as(i32, @intCast(dst_bits - 1)))) - 1 else -1;
                        const hi_excl: f64 = std.math.pow(f64, 2, @floatFromInt(@as(i32, @intCast(if (isSigned(dst_kind)) dst_bits - 1 else dst_bits))));
                        const above_lo = try self.freshTemp();
                        const below_hi = try self.freshTemp();
                        const in_range = try self.freshTemp();
                        const out_of_range = try self.freshTemp();
                        // {:.1} keeps a decimal point: LLVM rejects bare
                        // integer constants as float operands.
                        try self.write("  {s} = fcmp ogt double {s}, {d:.1}\n", .{ above_lo, widened, lo_excl });
                        try self.write("  {s} = fcmp olt double {s}, {d:.1}\n", .{ below_hi, widened, hi_excl });
                        try self.write("  {s} = and i1 {s}, {s}\n", .{ in_range, above_lo, below_hi });
                        try self.write("  {s} = xor i1 {s}, true\n", .{ out_of_range, in_range });
                        try self.trap(.overflow, out_of_range);
                        try self.write("  {s} = {s} double {s} to {s}\n", .{ result, if (isSigned(dst_kind)) "fptosi" else "fptoui", widened, try emitter.intType(dst_ty) });
                        try self.storeScalar(id, result);
                    },
                    .float => |dst_kind| {
                        if (src_kind == dst_kind) {
                            try self.storeScalar(id, av);
                            return;
                        }
                        if (dst_kind == .f64) {
                            try self.write("  {s} = fpext float {s} to double\n", .{ result, av });
                            try self.storeScalar(id, result);
                            return;
                        }
                        // Narrowing: trap only when a finite source becomes infinite.
                        try self.write("  {s} = fptrunc double {s} to float\n", .{ result, av });
                        const src_bits = try self.freshTemp();
                        const src_is_inf = try self.freshTemp();
                        const dst_bits_name = try self.freshTemp();
                        const dst_exp = try self.freshTemp();
                        const dst_mantissa = try self.freshTemp();
                        const dst_exp_full = try self.freshTemp();
                        const dst_inf = try self.freshTemp();
                        const finite = try self.freshTemp();
                        const bad = try self.freshTemp();
                        try self.write("  {s} = bitcast double {s} to i64\n", .{ src_bits, av });
                        try self.write("  {s} = and i64 {s}, 9218868437227405312\n", .{ src_is_inf, src_bits });
                        try self.write("  {s} = icmp eq i64 {s}, 9218868437227405312\n", .{ dst_bits_name, src_is_inf });
                        try self.write("  {s} = bitcast float {s} to i32\n", .{ dst_exp, result });
                        try self.write("  {s} = and i32 {s}, 2139095040\n", .{ dst_exp_full, dst_exp });
                        try self.write("  {s} = and i32 {s}, 8388607\n", .{ dst_mantissa, dst_exp });
                        const dst_exp_ok = try self.freshTemp();
                        const dst_mant_ok = try self.freshTemp();
                        try self.write("  {s} = icmp eq i32 {s}, 2139095040\n", .{ dst_exp_ok, dst_exp_full });
                        try self.write("  {s} = icmp eq i32 {s}, 0\n", .{ dst_mant_ok, dst_mantissa });
                        try self.write("  {s} = and i1 {s}, {s}\n", .{ dst_inf, dst_exp_ok, dst_mant_ok });
                        try self.write("  {s} = xor i1 {s}, true\n", .{ finite, dst_bits_name });
                        try self.write("  {s} = and i1 {s}, {s}\n", .{ bad, finite, dst_inf });
                        try self.trap(.overflow, bad);
                        try self.storeScalar(id, result);
                    },
                    else => return error.UnsupportedIrOperation,
                },
                else => return error.UnsupportedIrOperation,
            }
        }

        fn emitCall(self: *FunctionEmitter, id: ir.ValueId, call_op: @FieldType(ir.Instruction.Operation, "call")) EmitError!void {
            const emitter = self.emitter;
            var entry: ?ir.Module.Entry = null;
            for (emitter.module.procedures) |candidate| {
                if (std.meta.eql(candidate.declaration, call_op.declaration)) {
                    entry = candidate;
                    break;
                }
            }
            const callee = entry orelse return error.InvalidIr;
            const result_ty = self.scalarTypeOf(id);
            const sret_result = result_ty != .unit and !isScalarType(result_ty);
            var args_buf: std.Io.Writer.Allocating = .init(emitter.allocator);
            defer args_buf.deinit();
            const writer = &args_buf.writer;
            if (sret_result) try writer.print("ptr {s}", .{try self.valueSlot(id)});
            for (self.body.operands[call_op.arguments.start..][0..call_op.arguments.count], 0..) |operand, index| {
                if (sret_result or index != 0) try writer.writeAll(", ");
                const operand_ty = self.scalarTypeOf(operand);
                if (isScalarType(operand_ty)) {
                    const loaded = try self.loadScalar(operand);
                    try writer.print("{s} {s}", .{ try emitter.slotType(operand_ty), loaded });
                } else {
                    try writer.print("ptr {s}", .{try self.valueSlot(operand)});
                }
            }
            const args = try args_buf.toOwnedSlice();
            const name = if (callee.body == null) try emitter.externalName(callee) else try emitter.functionName(callee.declaration);
            if (sret_result or result_ty == .unit) {
                try self.write("  call void @{s}({s})\n", .{ name, args });
            } else {
                const temp = try self.freshTemp();
                try self.write("  {s} = call {s} @{s}({s})\n", .{ temp, try emitter.llvmType(result_ty), name, args });
                try self.storeScalar(id, temp);
            }
        }

        fn emitInstruction(self: *FunctionEmitter, id: ir.ValueId) EmitError!void {
            const emitter = self.emitter;
            const instruction = self.body.instructions[id];
            const slot = try self.valueSlot(id);
            switch (instruction.operation) {
                .constant => |integer| {
                    try self.storeScalar(id, try std.fmt.allocPrint(emitter.allocator, "{d}", .{integer}));
                },
                .float => |float| {
                    const temp = try self.freshTemp();
                    switch (instruction.ty.float) {
                        .f32 => {
                            const bits: i32 = @bitCast(@as(u32, @bitCast(@as(f32, @floatCast(float)))));
                            try self.write("  {s} = bitcast i32 {d} to float\n", .{ temp, bits });
                        },
                        .f64 => {
                            const bits: i64 = @bitCast(@as(u64, @bitCast(float)));
                            try self.write("  {s} = bitcast i64 {d} to double\n", .{ temp, bits });
                        },
                    }
                    try self.storeScalar(id, temp);
                },
                .boolean => |boolean| try self.storeScalar(id, if (boolean) "true" else "false"),
                .string => |range| {
                    const struct_name = if (instruction.ty == .string) "%ko_string" else if (instruction.ty == .slice) "%ko_slice" else return error.UnsupportedIrOperation;
                    const first = try self.freshTemp();
                    const second = try self.freshTemp();
                    try self.write("  {s} = insertvalue {s} zeroinitializer, ptr @ko_str_{d}_{d}_{d}_{d}, 0\n", .{ first, struct_name, self.entry.declaration.file, self.entry.declaration.index, range.start, range.count });
                    try self.write("  {s} = insertvalue {s} {s}, i64 {d}, 1\n", .{ second, struct_name, first, range.count });
                    try self.write("  store {s} {s}, ptr {s}\n", .{ struct_name, second, slot });
                },
                .failure => |operand| {
                    const layout = try emitter.wrapperLayout(instruction.ty);
                    try self.memset(slot, layout.size);
                    const dest = try self.gepOffset(slot, layout.payload_offset);
                    try self.memcpy(dest, try self.valueSlot(operand), 16);
                },
                .absent => {
                    const layout = try emitter.wrapperLayout(instruction.ty);
                    try self.memset(slot, layout.size);
                },
                .present, .success => |operand| {
                    const layout = try emitter.wrapperLayout(instruction.ty);
                    try self.memset(slot, layout.size);
                    try self.write("  store i8 1, ptr {s}\n", .{slot});
                    try self.storeWrapperPayload(slot, instruction.ty, operand);
                },
                .try_value => |operand| {
                    if (!self.sret) return error.UnsupportedIrOperation;
                    const operand_ty = self.scalarTypeOf(operand);
                    const layout = try emitter.wrapperLayout(operand_ty);
                    const operand_slot = try self.valueSlot(operand);
                    const tag = try self.loadTag(operand_slot);
                    const failed = try self.freshTemp();
                    try self.write("  {s} = icmp eq i8 {s}, 0\n", .{ failed, tag });
                    const fail_block = self.freshBlock();
                    const ok_block = self.freshBlock();
                    try self.write("  br i1 {s}, label %b{d}, label %b{d}\n", .{ failed, fail_block, ok_block });
                    try self.write("b{d}:\n", .{fail_block});
                    try self.memcpy("%ko_sret", operand_slot, layout.size);
                    try self.write("  ret void\n", .{});
                    try self.write("b{d}:\n", .{ok_block});
                    self.active_block = ok_block;
                    try self.loadWrapperPayload(operand_slot, operand_ty, id);
                },
                .is_failure => |operand| {
                    const tag = try self.loadTag(try self.valueSlot(operand));
                    const temp = try self.freshTemp();
                    try self.write("  {s} = icmp eq i8 {s}, 0\n", .{ temp, tag });
                    try self.storeScalar(id, temp);
                },
                .is_present => |operand| {
                    const tag = try self.loadTag(try self.valueSlot(operand));
                    const temp = try self.freshTemp();
                    try self.write("  {s} = icmp ne i8 {s}, 0\n", .{ temp, tag });
                    try self.storeScalar(id, temp);
                },
                .unwrap_optional, .unwrap_success => |operand| {
                    try self.loadWrapperPayload(try self.valueSlot(operand), self.scalarTypeOf(operand), id);
                },
                .numeric_cast => |operand| try self.emitCast(id, operand),
                .type_value, .optional_type, .fallible_type, .layout_size, .construct_record, .slice_type, .pointer_type, .many_pointer_type, .array_type, .anon_record_type => return error.UnsupportedIrOperation,
                .parameter => {
                    const arg = self.param_slots[id];
                    if (arg == std.math.maxInt(usize)) return error.InvalidIr;
                    const name = try std.fmt.allocPrint(emitter.allocator, "%ko_arg_{d}", .{arg});
                    if (isScalarType(instruction.ty)) {
                        try self.storeScalar(id, name);
                    } else {
                        try self.memcpy(slot, name, try emitter.sizeOf(instruction.ty));
                    }
                },
                .load_local => |local| {
                    const local_ty = self.body.locals[local].ty;
                    if (isScalarType(local_ty) or local_ty == .unit) {
                        const temp = try self.freshTemp();
                        try self.write("  {s} = load {s}, ptr {s}\n", .{ temp, try emitter.slotType(local_ty), try self.localSlot(local) });
                        try self.storeScalar(id, temp);
                    } else {
                        try self.memcpy(slot, try self.localSlot(local), try emitter.sizeOf(local_ty));
                    }
                },
                .store_local => |store| {
                    const local_ty = self.body.locals[store.local].ty;
                    if (isScalarType(local_ty) or local_ty == .unit) {
                        const loaded = try self.loadScalar(store.value);
                        try self.write("  store {s} {s}, ptr {s}\n", .{ try emitter.slotType(local_ty), loaded, try self.localSlot(store.local) });
                    } else {
                        try self.memcpy(try self.localSlot(store.local), try self.valueSlot(store.value), try emitter.sizeOf(local_ty));
                    }
                    try self.storeScalar(id, if (local_ty == .unit) "i8 0" else try self.loadScalar(store.value));
                },
                .length => |operand| {
                    const len = try self.lengthOf(operand);
                    try self.storeScalar(id, len);
                },
                .logical_not => |operand| {
                    const loaded = try self.loadScalar(operand);
                    const temp = try self.freshTemp();
                    try self.write("  {s} = xor i1 {s}, true\n", .{ temp, loaded });
                    try self.storeScalar(id, temp);
                },
                .negate => |operand| {
                    const ty = instruction.ty;
                    const loaded = try self.loadScalar(operand);
                    const temp = try self.freshTemp();
                    switch (ty) {
                        .float => {
                            try self.write("  {s} = fneg {s} {s}\n", .{ temp, try emitter.llvmType(ty), loaded });
                        },
                        .integer => |kind| {
                            if (isSigned(kind)) {
                                const bits = try emitter.intBits(ty);
                                const min_value: i64 = if (bits == 64) std.math.minInt(i64) else -(@as(i64, 1) << @intCast(bits - 1));
                                const at_min = try self.freshTemp();
                                try self.write("  {s} = icmp eq {s} {s}, {d}\n", .{ at_min, try emitter.intType(ty), loaded, min_value });
                                try self.trap(.overflow, at_min);
                            } else {
                                const nonzero = try self.freshTemp();
                                try self.write("  {s} = icmp ne {s} {s}, 0\n", .{ nonzero, try emitter.intType(ty), loaded });
                                try self.trap(.overflow, nonzero);
                            }
                            try self.write("  {s} = sub {s} 0, {s}\n", .{ temp, try emitter.intType(ty), loaded });
                        },
                        else => return error.UnsupportedIrOperation,
                    }
                    try self.storeScalar(id, temp);
                },
                .equal, .not_equal => |operands| {
                    const a_ty = self.scalarTypeOf(operands[0]);
                    const temp = try self.freshTemp();
                    if (a_ty == .string) {
                        const la = try self.freshTemp();
                        const lb = try self.freshTemp();
                        try self.write("  {s} = load %ko_string, ptr {s}\n", .{ la, try self.valueSlot(operands[0]) });
                        try self.write("  {s} = load %ko_string, ptr {s}\n", .{ lb, try self.valueSlot(operands[1]) });
                        const pa = try self.freshTemp();
                        const pb = try self.freshTemp();
                        const na = try self.freshTemp();
                        const nb = try self.freshTemp();
                        try self.write("  {s} = extractvalue %ko_string {s}, 0\n", .{ pa, la });
                        try self.write("  {s} = extractvalue %ko_string {s}, 0\n", .{ pb, lb });
                        try self.write("  {s} = extractvalue %ko_string {s}, 1\n", .{ na, la });
                        try self.write("  {s} = extractvalue %ko_string {s}, 1\n", .{ nb, lb });
                        const len_eq = try self.freshTemp();
                        const cmp = try self.freshTemp();
                        const bytes_eq = try self.freshTemp();
                        const both = try self.freshTemp();
                        try self.write("  {s} = icmp eq i64 {s}, {s}\n", .{ len_eq, na, nb });
                        try self.write("  {s} = call i64 @memcmp(ptr {s}, ptr {s}, i64 {s})\n", .{ cmp, pa, pb, na });
                        try self.write("  {s} = icmp eq i64 {s}, 0\n", .{ bytes_eq, cmp });
                        try self.write("  {s} = and i1 {s}, {s}\n", .{ both, len_eq, bytes_eq });
                        if (instruction.operation == .equal) {
                            try self.storeScalar(id, both);
                        } else {
                            try self.write("  {s} = xor i1 {s}, true\n", .{ temp, both });
                            try self.storeScalar(id, temp);
                        }
                    } else if (isScalarType(a_ty)) {
                        const av = try self.loadScalar(operands[0]);
                        const bv = try self.loadScalar(operands[1]);
                        if (a_ty == .float) {
                            const pred = if (instruction.operation == .equal) "oeq" else "one";
                            try self.write("  {s} = fcmp {s} {s} {s}, {s}\n", .{ temp, pred, try emitter.slotType(a_ty), av, bv });
                        } else {
                            try self.write("  {s} = icmp {s} {s} {s}, {s}\n", .{ temp, if (instruction.operation == .equal) "eq" else "ne", try emitter.slotType(a_ty), av, bv });
                        }
                        try self.storeScalar(id, temp);
                    } else return error.UnsupportedIrOperation;
                },
                .less_than => |operands| try self.binaryNumeric(.less, self.scalarTypeOf(operands[0]), operands[0], operands[1], id),
                .greater_than => |operands| try self.binaryNumeric(.greater, self.scalarTypeOf(operands[0]), operands[0], operands[1], id),
                .less_or_equal => |operands| try self.binaryNumeric(.less_eq, self.scalarTypeOf(operands[0]), operands[0], operands[1], id),
                .greater_or_equal => |operands| try self.binaryNumeric(.greater_eq, self.scalarTypeOf(operands[0]), operands[0], operands[1], id),
                .add => |operands| try self.binaryNumeric(.add, instruction.ty, operands[0], operands[1], id),
                .sub => |operands| try self.binaryNumeric(.sub, instruction.ty, operands[0], operands[1], id),
                .mul => |operands| try self.binaryNumeric(.mul, instruction.ty, operands[0], operands[1], id),
                .div => |operands| try self.binaryNumeric(.div, instruction.ty, operands[0], operands[1], id),
                .mod => |operands| try self.binaryNumeric(.mod, instruction.ty, operands[0], operands[1], id),
                .bit_and => |operands| try self.binaryNumeric(.bit_and, instruction.ty, operands[0], operands[1], id),
                .bit_or => |operands| try self.binaryNumeric(.bit_or, instruction.ty, operands[0], operands[1], id),
                .bit_xor => |operands| try self.binaryNumeric(.bit_xor, instruction.ty, operands[0], operands[1], id),
                .shift_left => |operands| try self.binaryNumeric(.shift_left, instruction.ty, operands[0], operands[1], id),
                .shift_right => |operands| try self.binaryNumeric(.shift_right, instruction.ty, operands[0], operands[1], id),
                .wrapping_add => |operands| try self.binaryNumeric(.wrapping_add, instruction.ty, operands[0], operands[1], id),
                .wrapping_sub => |operands| try self.binaryNumeric(.wrapping_sub, instruction.ty, operands[0], operands[1], id),
                .wrapping_mul => |operands| try self.binaryNumeric(.wrapping_mul, instruction.ty, operands[0], operands[1], id),
                .bit_not => |operand| {
                    const loaded = try self.loadScalar(operand);
                    const temp = try self.freshTemp();
                    try self.write("  {s} = xor {s} {s}, -1\n", .{ temp, try emitter.llvmType(instruction.ty), loaded });
                    try self.storeScalar(id, temp);
                },
                .record => |record| {
                    try self.memset(slot, try emitter.sizeOf(instruction.ty));
                    const descriptor = emitter.types.record(record.type_id) orelse return error.InvalidIr;
                    for (self.body.operands[record.fields.start..][0..record.fields.count], descriptor.fields) |operand, field| {
                        const field_ty = sema.fieldType(emitter.types, field.type_id) orelse return error.UnsupportedIrOperation;
                        const dest = try self.gepOffset(slot, field.offset);
                        try self.storeToPtr(dest, field_ty, operand);
                    }
                },
                .array => |range| {
                    try self.memset(slot, try emitter.sizeOf(instruction.ty));
                    const elem_ty = try self.indexedElemType(instruction.ty);
                    const elem_size = try emitter.sizeOf(elem_ty);
                    for (self.body.operands[range.start..][0..range.count], 0..) |operand, index| {
                        const dest = try self.gepOffset(slot, index * elem_size);
                        try self.storeToPtr(dest, elem_ty, operand);
                    }
                },
                .enumeration => |enumeration| {
                    try self.memset(slot, try emitter.sizeOf(instruction.ty));
                    const layout = emitter.types.enumeration(enumeration.type_id) orelse return error.InvalidIr;
                    const tag_ty = tagTypeName(layout.tag_type) orelse return error.UnsupportedIrOperation;
                    try self.write("  store {s} {d}, ptr {s}\n", .{ tag_ty, enumeration.variant, slot });
                    const variant = layout.variants[enumeration.variant];
                    for (self.body.operands[enumeration.payload.start..][0..enumeration.payload.count], variant.fields) |operand, field| {
                        const field_ty = sema.fieldType(emitter.types, field.type_id) orelse return error.UnsupportedIrOperation;
                        const dest = try self.gepOffset(slot, layout.payload_offset + field.offset);
                        try self.storeToPtr(dest, field_ty, operand);
                    }
                },
                .variant_is => |variant| {
                    const layout = emitter.types.enumeration(self.scalarTypeOf(variant.value).enumeration) orelse return error.InvalidIr;
                    const tag_ty = tagTypeName(layout.tag_type) orelse return error.UnsupportedIrOperation;
                    const temp = try self.freshTemp();
                    const loaded = try self.freshTemp();
                    try self.write("  {s} = load {s}, ptr {s}\n", .{ loaded, tag_ty, try self.valueSlot(variant.value) });
                    try self.write("  {s} = icmp eq {s} {s}, {d}\n", .{ temp, tag_ty, loaded, variant.variant });
                    try self.storeScalar(id, temp);
                },
                .enum_payload => |payload| {
                    // Field offsets differ per variant, so select the address by
                    // runtime tag: ptr = payload_base + offset_of(tag's field).
                    const layout = emitter.types.enumeration(self.scalarTypeOf(payload.value).enumeration) orelse return error.InvalidIr;
                    const tag_ty = tagTypeName(layout.tag_type) orelse return error.UnsupportedIrOperation;
                    const base_slot = try self.valueSlot(payload.value);
                    const tag = try self.freshTemp();
                    try self.write("  {s} = load {s}, ptr {s}\n", .{ tag, tag_ty, base_slot });
                    var current: []const u8 = try self.gepOffset(base_slot, layout.payload_offset);
                    for (layout.variants, 0..) |variant, variant_index| {
                        if (payload.index >= variant.fields.len) continue;
                        const cond = try self.freshTemp();
                        const candidate = try self.gepOffset(base_slot, layout.payload_offset + variant.fields[payload.index].offset);
                        const selected = try self.freshTemp();
                        try self.write("  {s} = icmp eq {s} {s}, {d}\n", .{ cond, tag_ty, tag, variant_index });
                        try self.write("  {s} = select i1 {s}, ptr {s}, ptr {s}\n", .{ selected, cond, candidate, current });
                        current = selected;
                    }
                    try self.loadFromPtr(current, instruction.ty, id);
                },
                .field => |access| {
                    const base_ty = self.scalarTypeOf(access.base);
                    if (base_ty != .record) return error.UnsupportedIrOperation;
                    const descriptor = emitter.types.record(base_ty.record) orelse return error.InvalidIr;
                    const src = try self.gepOffset(try self.valueSlot(access.base), descriptor.fields[access.index].offset);
                    try self.loadFromPtr(src, instruction.ty, id);
                },
                .field_update => |update| {
                    const base_ty = self.scalarTypeOf(update.base);
                    if (base_ty != .record) return error.UnsupportedIrOperation;
                    const descriptor = emitter.types.record(base_ty.record) orelse return error.InvalidIr;
                    try self.memcpy(slot, try self.valueSlot(update.base), try emitter.sizeOf(base_ty));
                    const dest = try self.gepOffset(slot, descriptor.fields[update.index].offset);
                    try self.storeToPtr(dest, self.scalarTypeOf(update.value), update.value);
                },
                .index => |access| {
                    const base_ty = self.scalarTypeOf(access.base);
                    const elem_ty = try self.indexedElemType(base_ty);
                    const index = try self.toI64(access.subscript);
                    if (base_ty == .slice or base_ty == .array or base_ty == .string) {
                        try self.boundsCheck(index, try self.lengthOf(access.base));
                    }
                    const ptr = try self.elemPtr(try self.basePtr(access.base), index, try emitter.sizeOf(elem_ty));
                    if (base_ty == .string) {
                        const byte = try self.freshTemp();
                        try self.write("  {s} = load i8, ptr {s}\n", .{ byte, ptr });
                        try self.storeScalar(id, byte);
                    } else {
                        try self.loadFromPtr(ptr, elem_ty, id);
                    }
                },
                .subslice => |slice| {
                    const base_ty = self.scalarTypeOf(slice.base);
                    const elem_ty = try self.indexedElemType(base_ty);
                    const begin = try self.toI64(slice.begin);
                    const end = try self.toI64(slice.end);
                    const len = try self.lengthOf(slice.base);
                    const begin_gt_end = try self.freshTemp();
                    const end_gt_len = try self.freshTemp();
                    const bad = try self.freshTemp();
                    try self.write("  {s} = icmp ugt i64 {s}, {s}\n", .{ begin_gt_end, begin, end });
                    try self.write("  {s} = icmp ugt i64 {s}, {s}\n", .{ end_gt_len, end, len });
                    try self.write("  {s} = or i1 {s}, {s}\n", .{ bad, begin_gt_end, end_gt_len });
                    try self.trap(.bounds, bad);
                    const base = try self.basePtr(slice.base);
                    const start_ptr = try self.elemPtr(base, begin, try emitter.sizeOf(elem_ty));
                    const new_len = try self.freshTemp();
                    try self.write("  {s} = sub i64 {s}, {s}\n", .{ new_len, end, begin });
                    const len_ptr = try self.gepOffset(slot, 8);
                    try self.write("  store ptr {s}, ptr {s}\n", .{ start_ptr, slot });
                    try self.write("  store i64 {s}, ptr {s}\n", .{ new_len, len_ptr });
                },
                .fill_slice => |fill| {
                    const elem_ty = try self.indexedElemType(instruction.ty);
                    const count = try self.toI64(fill.count);
                    const elem_size = try emitter.sizeOf(elem_ty);
                    const bytes = try self.freshTemp();
                    try self.write("  {s} = mul i64 {s}, {d}\n", .{ bytes, count, elem_size });
                    const data_ptr = try self.freshTemp();
                    try self.write("  {s} = call ptr @ko_arena_alloc(i64 {s}, i64 {d})\n", .{ data_ptr, bytes, try emitter.alignOf(elem_ty) });
                    try self.write("  call void @ko_fill(ptr {s}, ptr {s}, i64 {s}, i64 {d})\n", .{ data_ptr, try self.valueSlot(fill.initial), count, elem_size });
                    const len_ptr = try self.gepOffset(slot, 8);
                    try self.write("  store ptr {s}, ptr {s}\n", .{ data_ptr, slot });
                    try self.write("  store i64 {s}, ptr {s}\n", .{ count, len_ptr });
                },
                .bytes_to_string => |operand| {
                    // Same {ptr, len} layout as string: copy the header across.
                    const len_ptr = try self.gepOffset(slot, 8);
                    try self.write("  store ptr {s}, ptr {s}\n", .{ try self.basePtr(operand), slot });
                    try self.write("  store i64 {s}, ptr {s}\n", .{ try self.lengthOf(operand), len_ptr });
                },
                .trim, .lowercase => |operand| {
                    const helper = if (instruction.operation == .trim) "@ko_trim" else "@ko_lowercase";
                    try self.write("  call void {s}(ptr {s}, i64 {s}, ptr {s})\n", .{
                        helper, try self.basePtr(operand), try self.lengthOf(operand), slot,
                    });
                },
                .raw_data => |operand| {
                    const ptr_field = try self.headerField(try self.valueSlot(operand), "%ko_slice", 0);
                    try self.storeScalar(id, ptr_field);
                },
                .slice_from_parts => |view| {
                    // No bounds check is possible natively: a many-item pointer
                    // carries no length, so the count relies on the caller's
                    // guarantee (see docs/BACKEND_DESIGN.md).
                    const ptr = try self.loadScalar(view.pointer);
                    const count = try self.toI64(view.count);
                    const len_ptr = try self.gepOffset(slot, 8);
                    try self.write("  store ptr {s}, ptr {s}\n", .{ ptr, slot });
                    try self.write("  store i64 {s}, ptr {s}\n", .{ count, len_ptr });
                },
                .array_view => |local| {
                    const local_ty = self.body.locals[local].ty;
                    const layout = emitter.types.array(local_ty.array) orelse return error.InvalidIr;
                    const len_ptr = try self.gepOffset(slot, 8);
                    try self.write("  store ptr {s}, ptr {s}\n", .{ try self.localSlot(local), slot });
                    try self.write("  store i64 {d}, ptr {s}\n", .{ layout.ty.len, len_ptr });
                },
                .address_of => |local| try self.storeScalar(id, try self.localSlot(local)),
                .address_field => |address| {
                    var cur_ty = self.body.locals[address.local].ty;
                    var cur = try self.localSlot(address.local);
                    for (self.body.field_paths[address.fields.start..][0..address.fields.count]) |field_index| {
                        if (cur_ty != .record) return error.UnsupportedIrOperation;
                        const descriptor = emitter.types.record(cur_ty.record) orelse return error.InvalidIr;
                        cur = try self.gepOffset(cur, descriptor.fields[field_index].offset);
                        cur_ty = sema.fieldType(emitter.types, descriptor.fields[field_index].type_id) orelse return error.UnsupportedIrOperation;
                    }
                    try self.storeScalar(id, cur);
                },
                .address_index => |access| {
                    const base_ty = self.scalarTypeOf(access.base);
                    const elem_ty = try self.indexedElemType(base_ty);
                    const index = try self.toI64(access.subscript);
                    if (base_ty == .slice or base_ty == .array) {
                        try self.boundsCheck(index, try self.lengthOf(access.base));
                    }
                    const ptr = try self.elemPtr(try self.basePtr(access.base), index, try emitter.sizeOf(elem_ty));
                    try self.storeScalar(id, ptr);
                },
                .dereference => |operand| {
                    const ptr = try self.loadScalar(operand);
                    try self.loadFromPtr(ptr, instruction.ty, id);
                },
                .check_pointer_write => |operand| {
                    const ptr = try self.loadScalar(operand);
                    const is_null = try self.freshTemp();
                    try self.write("  {s} = icmp eq ptr {s}, null\n", .{ is_null, ptr });
                    try self.trap(.bounds, is_null);
                    try self.storeScalar(id, ptr);
                },
                .store_pointer => |store| {
                    const ptr = try self.loadScalar(store.pointer);
                    try self.storeToPtr(ptr, instruction.ty, store.value);
                    try self.discardResult(id);
                },
                .check_index_write => |access| {
                    const base_ty = self.scalarTypeOf(access.base);
                    if (base_ty == .slice or base_ty == .array or base_ty == .string) {
                        try self.boundsCheck(try self.toI64(access.subscript), try self.lengthOf(access.base));
                    }
                    try self.memcpy(slot, try self.valueSlot(access.base), try emitter.sizeOf(base_ty));
                },
                .store_index => |store| {
                    const base_ty = self.scalarTypeOf(store.base);
                    const elem_ty = try self.indexedElemType(base_ty);
                    const index = try self.toI64(store.subscript);
                    if (base_ty == .slice or base_ty == .array) {
                        try self.boundsCheck(index, try self.lengthOf(store.base));
                    }
                    const ptr = try self.elemPtr(try self.basePtr(store.base), index, try emitter.sizeOf(elem_ty));
                    try self.storeToPtr(ptr, elem_ty, store.value);
                    try self.discardResult(id);
                },
                .array_update => |store| {
                    const base_ty = self.scalarTypeOf(store.base);
                    const elem_ty = try self.indexedElemType(base_ty);
                    const index = try self.toI64(store.subscript);
                    try self.boundsCheck(index, try self.lengthOf(store.base));
                    try self.memcpy(slot, try self.valueSlot(store.base), try emitter.sizeOf(base_ty));
                    const ptr = try self.elemPtr(slot, index, try emitter.sizeOf(elem_ty));
                    try self.storeToPtr(ptr, elem_ty, store.value);
                },
                .call => |call_op| try self.emitCall(id, call_op),
            }
        }
    };

    fn emitFunction(self: *Emitter, entry: ir.Module.Entry, body: ir.Procedure) EmitError!void {
        const param_slots = try self.allocator.alloc(usize, body.instructions.len);
        @memset(param_slots, std.math.maxInt(usize));
        var param_count: usize = 0;
        for (body.instructions, 0..) |instruction, id| {
            if (instruction.operation != .parameter) continue;
            param_slots[id] = param_count;
            param_count += 1;
        }
        const result_type = body.result_type;
        var fn_emitter: FunctionEmitter = .{
            .emitter = self,
            .entry = entry,
            .body = body,
            .result_type = result_type,
            .sret = if (result_type) |ty| !isScalarType(ty) else false,
            .param_slots = param_slots,
            .next_block = body.blocks.len,
        };
        try fn_emitter.emit();
    }

    const ShimEmitter = struct {
        emitter: *Emitter,
        temps: usize = 0,
        blocks: usize = 0,

        fn freshTemp(self: *ShimEmitter) EmitError![]const u8 {
            defer self.temps += 1;
            return try std.fmt.allocPrint(self.emitter.allocator, "%ko_shim_t{d}", .{self.temps});
        }

        fn freshLabel(self: *ShimEmitter) EmitError![]const u8 {
            defer self.blocks += 1;
            return try std.fmt.allocPrint(self.emitter.allocator, "ko_shim_{d}", .{self.blocks});
        }

        fn write(self: *ShimEmitter, comptime fmt: []const u8, args: anytype) EmitError!void {
            try self.emitter.writer.print(fmt, args);
        }

        fn writeBytes(self: *ShimEmitter, fd: i32, ptr_expr: []const u8, len_expr: []const u8) EmitError!void {
            const temp = try self.freshTemp();
            try self.write("  {s} = call i64 @write(i32 {d}, ptr {s}, i64 {s})\n", .{ temp, fd, ptr_expr, len_expr });
        }

        fn printScalar(self: *ShimEmitter, expr: []const u8, ty: sema.ScalarType) EmitError!void {
            const emitter = self.emitter;
            switch (ty) {
                .boolean => {
                    const msg = try self.freshTemp();
                    const len = try self.freshTemp();
                    try self.write("  {s} = select i1 {s}, ptr @ko_true, ptr @ko_false\n", .{ msg, expr });
                    try self.write("  {s} = select i1 {s}, i64 4, i64 5\n", .{ len, expr });
                    try self.writeBytes(1, msg, len);
                },
                .integer => |kind| {
                    const wide = try self.freshTemp();
                    const bits = try emitter.intBits(ty);
                    if (bits < 64) {
                        const op = if (isSigned(kind)) "sext" else "zext";
                        try self.write("  {s} = {s} {s} {s} to i64\n", .{ wide, op, try emitter.intType(ty), expr });
                    } else {
                        try self.write("  {s} = add i64 {s}, 0\n", .{ wide, expr });
                    }
                    try self.write("  %ko_shim_printed = call i32 (ptr, ...) @printf(ptr @ko_fmt_{s}, i64 {s})\n", .{ if (isSigned(kind)) "ll" else "lu", wide });
                },
                .float => |kind| {
                    var value = expr;
                    if (kind == .f32) {
                        const widened = try self.freshTemp();
                        try self.write("  {s} = fpext float {s} to double\n", .{ widened, expr });
                        value = widened;
                    }
                    try self.write("  %ko_shim_printed = call i32 (ptr, ...) @printf(ptr @ko_fmt_g, double {s})\n", .{value});
                },
                else => return error.UnsupportedIrOperation,
            }
        }

        /// Print a value stored in a slot, mirroring the CLI result contract:
        /// absent prints nothing, a failure prints its message to stderr and
        /// exits 1 (handled by the caller via the fallible branch below).
        fn printFromSlot(self: *ShimEmitter, slot: []const u8, ty: sema.ScalarType) EmitError!void {
            const emitter = self.emitter;
            switch (ty) {
                .unit => {},
                .boolean, .integer, .float => {
                    const loaded = try self.freshTemp();
                    try self.write("  {s} = load {s}, ptr {s}\n", .{ loaded, try emitter.slotType(ty), slot });
                    try self.printScalar(loaded, ty);
                },
                .string => {
                    const loaded = try self.freshTemp();
                    const ptr_field = try self.freshTemp();
                    const len_field = try self.freshTemp();
                    try self.write("  {s} = load %ko_string, ptr {s}\n", .{ loaded, slot });
                    try self.write("  {s} = extractvalue %ko_string {s}, 0\n", .{ ptr_field, loaded });
                    try self.write("  {s} = extractvalue %ko_string {s}, 1\n", .{ len_field, loaded });
                    try self.writeBytes(1, ptr_field, len_field);
                    const nl = try self.freshTemp();
                    try self.write("  {s} = getelementptr i8, ptr @ko_nl, i64 0\n", .{nl});
                    try self.writeBytes(1, nl, "1");
                },
                .optional => {
                    const layout = try emitter.wrapperLayout(ty);
                    const payload_ty = ty.optional.scalar();
                    const tag = try self.freshTemp();
                    try self.write("  {s} = load i8, ptr {s}\n", .{ tag, slot });
                    const present = try self.freshTemp();
                    try self.write("  {s} = icmp ne i8 {s}, 0\n", .{ present, tag });
                    const present_block = try self.freshLabel();
                    const done_block = try self.freshLabel();
                    try self.write("  br i1 {s}, label %{s}, label %{s}\n", .{ present, present_block, done_block });
                    try self.write("{s}:\n", .{present_block});
                    const payload_ptr = try self.freshTemp();
                    try self.write("  {s} = getelementptr i8, ptr {s}, i64 {d}\n", .{ payload_ptr, slot, layout.payload_offset });
                    try self.printFromSlot(payload_ptr, payload_ty);
                    try self.write("  br label %{s}\n{s}:\n", .{ done_block, done_block });
                },
                .fallible, .fallible_optional => {
                    const layout = try emitter.wrapperLayout(ty);
                    const payload_ty = successPayloadType(ty) orelse return error.UnsupportedIrOperation;
                    const tag = try self.freshTemp();
                    try self.write("  {s} = load i8, ptr {s}\n", .{ tag, slot });
                    const failed = try self.freshTemp();
                    try self.write("  {s} = icmp eq i8 {s}, 0\n", .{ failed, tag });
                    const fail_block = try self.freshLabel();
                    const ok_block = try self.freshLabel();
                    try self.write("  br i1 {s}, label %{s}, label %{s}\n", .{ failed, fail_block, ok_block });
                    try self.write("{s}:\n", .{fail_block});
                    const msg_ptr = try self.freshTemp();
                    const len_ptr = try self.freshTemp();
                    const msg = try self.freshTemp();
                    const len = try self.freshTemp();
                    try self.write("  {s} = getelementptr i8, ptr {s}, i64 {d}\n", .{ msg_ptr, slot, layout.payload_offset });
                    try self.write("  {s} = getelementptr i8, ptr {s}, i64 {d}\n", .{ len_ptr, slot, layout.payload_offset + 8 });
                    try self.write("  {s} = load ptr, ptr {s}\n", .{ msg, msg_ptr });
                    try self.write("  {s} = load i64, ptr {s}\n", .{ len, len_ptr });
                    try self.writeBytes(2, msg, len);
                    const nl = try self.freshTemp();
                    try self.write("  {s} = getelementptr i8, ptr @ko_nl, i64 0\n", .{nl});
                    try self.writeBytes(2, nl, "1");
                    try self.write("  ret i32 1\n", .{});
                    try self.write("{s}:\n", .{ok_block});
                    const payload_ptr = try self.freshTemp();
                    try self.write("  {s} = getelementptr i8, ptr {s}, i64 {d}\n", .{ payload_ptr, slot, layout.payload_offset });
                    try self.printFromSlot(payload_ptr, payload_ty);
                },
                else => return error.UnsupportedIrOperation,
            }
        }
    };

    fn emitShim(self: *Emitter) EmitError!void {
        if (self.module.procedures.len == 0) return error.UnsupportedIrOperation;
        const entry = self.module.procedures[0];
        const body = entry.body orelse return error.UnsupportedIrOperation;
        var param_count: usize = 0;
        for (body.instructions) |instruction| {
            if (instruction.operation != .parameter) continue;
            if (instruction.ty != .string) return error.UnsupportedIrOperation;
            param_count += 1;
        }
        const result_type = body.result_type;
        if (result_type) |ty| {
            if (!shimSupported(ty)) return error.UnsupportedIrOperation;
        }
        try self.writer.writeAll(
            \\@ko_fmt_ll = private constant [6 x i8] c"%lld\0A\00"
            \\@ko_fmt_lu = private constant [6 x i8] c"%llu\0A\00"
            \\@ko_fmt_g = private constant [4 x i8] c"%g\0A\00"
            \\@ko_true = private constant [4 x i8] c"true"
            \\@ko_false = private constant [5 x i8] c"false"
            \\@ko_nl = private constant [1 x i8] c"\0A"
            \\@ko_empty = private constant [1 x i8] c"\00"
            \\
        );
        var shim: ShimEmitter = .{ .emitter = self };
        try self.writer.writeAll("define i32 @main(i32 %ko_argc, ptr %ko_argv) {\n");
        try self.writer.writeAll("  %ko_arena_rc = call i32 @ko_arena_init(i64 268435456)\n");
        // Marshal string parameters from argv (missing arguments become empty
        // strings; C guarantees argv[argc] is null).
        for (0..param_count) |index| {
            try self.writer.print("  %ko_main_arg_{d} = alloca %ko_string\n", .{index});
        }
        for (0..param_count) |index| {
            const slot = try std.fmt.allocPrint(self.allocator, "%ko_main_arg_{d}", .{index});
            const argv_ptr = try shim.freshTemp();
            const text_ptr = try shim.freshTemp();
            const is_null = try shim.freshTemp();
            const empty_block = try shim.freshLabel();
            const present_block = try shim.freshLabel();
            const join_block = try shim.freshLabel();
            try shim.write("  {s} = getelementptr i8, ptr %ko_argv, i64 {d}\n", .{ argv_ptr, (index + 1) * 8 });
            try shim.write("  {s} = load ptr, ptr {s}\n", .{ text_ptr, argv_ptr });
            try shim.write("  {s} = icmp eq ptr {s}, null\n", .{ is_null, text_ptr });
            try shim.write("  br i1 {s}, label %{s}, label %{s}\n", .{ is_null, empty_block, present_block });
            try shim.write("{s}:\n", .{empty_block});
            const empty_ptr = try shim.freshTemp();
            try shim.write("  {s} = getelementptr i8, ptr @ko_empty, i64 0\n", .{empty_ptr});
            try shim.write("  store ptr {s}, ptr {s}\n", .{ empty_ptr, slot });
            const empty_len_ptr = try shim.freshTemp();
            try shim.write("  {s} = getelementptr i8, ptr {s}, i64 8\n", .{ empty_len_ptr, slot });
            try shim.write("  store i64 0, ptr {s}\n", .{empty_len_ptr});
            try shim.write("  br label %{s}\n{s}:\n", .{ join_block, present_block });
            const len = try shim.freshTemp();
            try shim.write("  {s} = call i64 @strlen(ptr {s})\n", .{ len, text_ptr });
            try shim.write("  store ptr {s}, ptr {s}\n", .{ text_ptr, slot });
            const len_ptr = try shim.freshTemp();
            try shim.write("  {s} = getelementptr i8, ptr {s}, i64 8\n", .{ len_ptr, slot });
            try shim.write("  store i64 {s}, ptr {s}\n", .{ len, len_ptr });
            try shim.write("  br label %{s}\n{s}:\n", .{ join_block, join_block });
        }
        const name = try self.functionName(entry.declaration);
        var args_buf: std.Io.Writer.Allocating = .init(self.allocator);
        defer args_buf.deinit();
        const sret = if (result_type) |ty| !isScalarType(ty) and ty != .unit else false;
        if (sret) try args_buf.writer.writeAll("ptr %ko_main_result");
        for (0..param_count) |index| {
            if (sret or index != 0) try args_buf.writer.writeAll(", ");
            try args_buf.writer.print("ptr %ko_main_arg_{d}", .{index});
        }
        const args = try args_buf.toOwnedSlice();
        if (result_type) |ty| switch (ty) {
            .unit => {
                try self.writer.print("  call void @{s}({s})\n", .{ name, args });
                try self.writer.writeAll("  ret i32 0\n");
            },
            else => {
                if (isScalarType(ty)) {
                    try self.writer.print("  %ko_main_value = call {s} @{s}({s})\n", .{ try self.llvmType(ty), name, args });
                    try shim.printScalar("%ko_main_value", ty);
                } else {
                    try self.writer.print("  %ko_main_result = alloca {s}\n", .{try self.slotType(ty)});
                    try self.writer.print("  call void @{s}({s})\n", .{ name, args });
                    try shim.printFromSlot("%ko_main_result", ty);
                }
                try self.writer.writeAll("  ret i32 0\n");
            },
        } else {
            try self.writer.print("  call void @{s}({s})\n", .{ name, args });
            try self.writer.writeAll("  ret i32 0\n");
        }
        try self.writer.writeAll("}\n");
    }
};

fn isSigned(kind: sema.IntegerType) bool {
    return switch (kind) {
        .i8, .i16, .i32, .i64 => true,
        .u8, .u16, .u32, .u64 => false,
    };
}

fn successPayloadType(ty: sema.ScalarType) ?sema.ScalarType {
    return switch (ty) {
        .fallible => |payload| payload.scalar(),
        .fallible_optional => |payload| .{ .optional = payload },
        else => null,
    };
}

/// The payload type stored at a wrapper's payload offset, for any wrapper kind.
fn wrapperPayloadType(ty: sema.ScalarType) ?sema.ScalarType {
    return switch (ty) {
        .optional => |payload| payload.scalar(),
        else => successPayloadType(ty),
    };
}

fn tagTypeName(tag_type: records.TypeId) ?[]const u8 {
    return switch (tag_type) {
        .u8 => "i8",
        .u16 => "i16",
        .u32 => "i32",
        else => null,
    };
}

fn shimSupported(ty: sema.ScalarType) bool {
    return switch (ty) {
        .unit, .boolean, .integer, .float, .string => true,
        .optional => |payload| shimSupported(payload.scalar()),
        .fallible => |payload| shimSupported(payload.scalar()),
        .fallible_optional => |payload| shimSupported(payload.scalar()) or shimSupported(.{ .optional = payload }),
        else => false,
    };
}

fn isScalarType(ty: sema.ScalarType) bool {
    return switch (ty) {
        .boolean, .integer, .float, .pointer, .many_pointer => true,
        else => false,
    };
}

pub fn emitModule(allocator: std.mem.Allocator, module: *const ir.Module, writer: *std.Io.Writer) EmitError!void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var emitter: Emitter = .{
        .allocator = arena.allocator(),
        .module = module,
        .writer = writer,
        .types = module.program.checked.record_types,
    };
    try emitter.emitModule();
}

const RunOutcome = struct { stdout: []u8, stderr: []u8, exited_cleanly: bool };

fn compileAndRun(allocator: std.mem.Allocator, ll_text: []const u8, helper_c: ?[]const u8, run_args: []const []const u8) !RunOutcome {
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    const io = std.testing.io;
    try dir.dir.writeFile(io, .{ .sub_path = "prog.ll", .data = ll_text });
    const ll_path = try dir.dir.realPathFileAlloc(io, "prog.ll", allocator);
    defer allocator.free(ll_path);
    const exe_path = try std.fs.path.join(allocator, &.{ std.fs.path.dirname(ll_path).?, "prog" });
    defer allocator.free(exe_path);
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(allocator);
    try argv.appendSlice(allocator, &.{ "zig", "cc", ll_path });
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
        std.debug.print("zig cc failed:\n{s}\n{s}\n--- prog.ll ---\n{s}\n", .{ compiled.stdout, compiled.stderr, ll_text });
        return error.CompileFailed;
    }
    var run_argv: std.ArrayList([]const u8) = .empty;
    defer run_argv.deinit(allocator);
    try run_argv.append(allocator, exe_path);
    try run_argv.appendSlice(allocator, run_args);
    const ran = try std.process.run(allocator, io, .{ .argv = run_argv.items });
    return .{
        .stdout = ran.stdout,
        .stderr = ran.stderr,
        .exited_cleanly = ran.term.success(),
    };
}

fn emitSource(allocator: std.mem.Allocator, source: [:0]const u8) ![]u8 {
    var program = try interpreter.Program.init(allocator, source);
    defer program.deinit();
    const module = try ir.lowerModule(allocator, &program, "main");
    defer module.deinit(allocator);
    var aw: std.Io.Writer.Allocating = .init(allocator);
    defer aw.deinit();
    try emitModule(allocator, &module, &aw.writer);
    return try aw.toOwnedSlice();
}

fn expectNative(allocator: std.mem.Allocator, source: [:0]const u8, expected_stdout: []const u8) !void {
    const ll_text = try emitSource(allocator, source);
    defer allocator.free(ll_text);
    const outcome = try compileAndRun(allocator, ll_text, null, &.{});
    defer allocator.free(outcome.stdout);
    defer allocator.free(outcome.stderr);
    try std.testing.expect(outcome.exited_cleanly);
    try std.testing.expectEqualStrings(expected_stdout, outcome.stdout);
}

test "LLVM arithmetic agrees with checked semantics on bitwise, shifts, and wrapping" {
    const allocator = std.testing.allocator;
    // Bitwise ops and bit-not (width-canonicalized).
    try expectNative(allocator, "main :: () -> u64 { a: u32 = 12; b: u32 = 10; return u64(a & b) + u64(a | b) * 100 + u64(a ^ b) * 10000 + u64(~a & 255); }", "61651\n");
    // Arithmetic right shift on signed values.
    try expectNative(allocator, "main :: () -> u64 { a: i64 = -64; return u64(-(a >> 2)); }", "16\n");
    // Logical right shift on unsigned values.
    try expectNative(allocator, "main :: () -> u64 { a: u64 = 1024; return a >> 3; }", "128\n");
    // Left shift.
    try expectNative(allocator, "main :: () -> u64 { a: u8 = 3; return u64(a << 4); }", "48\n");
    // Wrapping arithmetic wraps instead of trapping.
    try expectNative(allocator, "main :: () -> u64 { a: u8 = 200; b: u8 = 100; return u64(a +% b); }", "44\n");
    try expectNative(allocator, "main :: () -> u64 { a: i64 = 9223372036854775807; return u64(-((a +% 1) + 1)); }", "9223372036854775807\n");
    try expectNative(allocator, "main :: () -> u64 { a: u64 = 18446744073709551615; return a *% 2; }", "18446744073709551614\n");
    // Checked ops still trap on LLVM.
    {
        const ll_text = try emitSource(allocator, "main :: () -> u64 { a: i64 = 9223372036854775807; return u64(a + 1); }");
        defer allocator.free(ll_text);
        const outcome = try compileAndRun(allocator, ll_text, null, &.{});
        defer allocator.free(outcome.stdout);
        defer allocator.free(outcome.stderr);
        try std.testing.expect(!outcome.exited_cleanly);
        try std.testing.expectEqualStrings("overflow", outcome.stderr);
    }
    {
        const ll_text = try emitSource(allocator, "main :: () -> u64 { a: u64 = 1; b: u64 = 64; return a << b; }");
        defer allocator.free(ll_text);
        const outcome = try compileAndRun(allocator, ll_text, null, &.{});
        defer allocator.free(outcome.stdout);
        defer allocator.free(outcome.stderr);
        try std.testing.expect(!outcome.exited_cleanly);
        try std.testing.expectEqualStrings("overflow", outcome.stderr);
    }
    {
        // Bits shifted off the top are lost silently by plain `shl`:
        // 2^62 << 1 must trap via the back-shift check.
        const ll_text = try emitSource(allocator, "main :: () -> u64 { a: i64 = 4611686018427387904; return u64(a << 1); }");
        defer allocator.free(ll_text);
        const outcome = try compileAndRun(allocator, ll_text, null, &.{});
        defer allocator.free(outcome.stdout);
        defer allocator.free(outcome.stderr);
        try std.testing.expect(!outcome.exited_cleanly);
        try std.testing.expectEqualStrings("overflow", outcome.stderr);
    }
}

test "LLVM emission runs a factorial natively" {
    try expectNative(std.testing.allocator,
        \\factorial :: (n: u64) -> u64 {
        \\    result: u64 = 1;
        \\    for i in 1..n + 1 { result *= i; }
        \\    return result;
        \\}
        \\main :: () -> u64 { return factorial(10); }
    , "3628800\n");
}

test "LLVM emission runs recursion and branches natively" {
    try expectNative(std.testing.allocator,
        \\fib :: (n: u64) -> u64 {
        \\    if n < 2 { return n; }
        \\    return fib(n - 1) + fib(n - 2);
        \\}
        \\main :: () -> u64 { return fib(15); }
    , "610\n");
}

test "LLVM emission runs floats, optionals, fallibles, and strings natively" {
    try expectNative(std.testing.allocator, "main :: () -> f64 { return 3.5 * 2.0 + 1.0; }", "8\n");
    try expectNative(std.testing.allocator, "main :: () -> ?u64 { return 42; }", "42\n");
    try expectNative(std.testing.allocator, "main :: () -> ?u64 { return none; }", "");
    try expectNative(std.testing.allocator, "main :: () -> string { return \"hello\"; }", "hello\n");
    const ll_text = try emitSource(std.testing.allocator,
        \\parse :: (n: u64) -> !u64 {
        \\    if n == 0 { return fail("boom"); }
        \\    return n;
        \\}
        \\main :: () -> !u64 { value := parse(0) or return 42; return value; }
    );
    defer std.testing.allocator.free(ll_text);
    const outcome = try compileAndRun(std.testing.allocator, ll_text, null, &.{});
    defer std.testing.allocator.free(outcome.stdout);
    defer std.testing.allocator.free(outcome.stderr);
    try std.testing.expect(outcome.exited_cleanly);
    try std.testing.expectEqualStrings("42\n", outcome.stdout);
}

test "LLVM emission runs trim and lowercase natively, piped or called" {
    try expectNative(std.testing.allocator,
        \\main :: () -> u64 {
        \\    text := "  AbC\t" |> trim |> lowercase;
        \\    bytes: []u8 = fill_slice(4, 0);
        \\    bytes[0] = ' ';
        \\    bytes[1] = 'X';
        \\    bytes[2] = 'Y';
        \\    bytes[3] = ' ';
        \\    lowered := lowercase(trim(bytes));
        \\    return u64(text.len) * 1000 + u64(text[0]) * 10 + u64(text[2]) +
        \\        u64(lowered.len) * 100 + u64(lowered[0]) + u64(bytes[0]);
        \\}
    , "4421\n"); // "abc": 3000+970+99; "xy" copy: 200+120; input bytes[0] still ' ' = 32
}

test "LLVM emission runs piped builtins and identity casts natively" {
    try expectNative(std.testing.allocator,
        \\main :: () -> u64 {
        \\    values: []u64 = 3 |> fill_slice(7);
        \\    values[1] = 42;
        \\    data: [*many]u64 = values |> raw_data;
        \\    view: []u64 = data |> slice_from_parts(2);
        \\    casted: u64 = 42 |> u64;
        \\    return casted + view[0] + view[1];
        \\}
    , "91\n");
}

test "LLVM emission compares floats natively" {
    try expectNative(std.testing.allocator, "main :: () -> u64 { if 1.5 < 2.5 { return 42; } return 0; }", "42\n");
    // Float equality must emit fcmp, not icmp.
    try expectNative(std.testing.allocator, "main :: () -> u64 { if 2.5 == 2.5 && 2.5 != 3.5 { return 42; } return 0; }", "42\n");
    // Float-to-int casts: range-check constants must be float literals.
    try expectNative(std.testing.allocator, "main :: () -> u64 { v := u64(61.75); return v; }", "61\n");
    try expectNative(std.testing.allocator, "main :: () -> u64 { v := u8(200.0); return u64(v); }", "200\n");
}

test "LLVM emission runs indexed slice loops natively" {
    try expectNative(std.testing.allocator,
        \\main :: () -> u64 {
        \\    values: []u64 = fill_slice(3, 0);
        \\    values[0] = 10;
        \\    values[1] = 20;
        \\    values[2] = 30;
        \\    total: u64 = 0;
        \\    for value, index in values { total += value * (index + 1); }
        \\    return total;
        \\}
    , "140\n");
}

test "LLVM emission traps checked integer overflow" {
    const ll_text = try emitSource(std.testing.allocator, "main :: () -> u8 { value: u8 = 255; return value + 1; }");
    defer std.testing.allocator.free(ll_text);
    const outcome = try compileAndRun(std.testing.allocator, ll_text, null, &.{});
    defer std.testing.allocator.free(outcome.stdout);
    defer std.testing.allocator.free(outcome.stderr);
    try std.testing.expect(!outcome.exited_cleanly);
    try std.testing.expect(std.mem.indexOf(u8, outcome.stderr, "overflow") != null);
}

test "LLVM emission calls a scalar extern through the C helper" {
    var program = try interpreter.Program.initWithExternals(std.testing.allocator,
        \\add_one :: (n: u64) -> u64 {}
        \\main :: () -> u64 { return add_one(41) + 1; }
    , .native, null, &.{"add_one"});
    defer program.deinit();
    const module = try ir.lowerModule(std.testing.allocator, &program, "main");
    defer module.deinit(std.testing.allocator);
    var aw: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer aw.deinit();
    try emitModule(std.testing.allocator, &module, &aw.writer);
    const ll_text = try aw.toOwnedSlice();
    defer std.testing.allocator.free(ll_text);
    const outcome = try compileAndRun(std.testing.allocator, ll_text, "unsigned long long ko_ext_add_one(unsigned long long n) { return n + 1; }\n", &.{});
    defer std.testing.allocator.free(outcome.stdout);
    defer std.testing.allocator.free(outcome.stderr);
    try std.testing.expect(outcome.exited_cleanly);
    try std.testing.expectEqualStrings("43\n", outcome.stdout);
}

test "LLVM emission runs records, enums, and field addresses natively" {
    try expectNative(std.testing.allocator,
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
    , "42\n");
}

test "LLVM emission runs slices, fill_slice, and pointers natively" {
    try expectNative(std.testing.allocator,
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
    , "42\n");
    try expectNative(std.testing.allocator,
        \\main :: () -> u64 {
        \\    rows: [3]u64 = [10, 20, 12];
        \\    view := rows[0..2];
        \\    view[1] += 2;
        \\    return rows[1] + rows[2];
        \\}
    , "34\n");
}

test "LLVM emission defines write_text natively alongside read_text" {
    const allocator = std.testing.allocator;
    defer std.Io.Dir.cwd().deleteFile(std.testing.io, "ko_write_test_output.txt") catch {};
    try expectNative(allocator,
        \\extern read_text :: (path: string) -> !string;
        \\extern write_text :: (path: string, text: string) -> !void;
        \\main :: () -> !u64 {
        \\    try write_text("ko_write_test_output.txt", "hello");
        \\    text := try read_text("ko_write_test_output.txt");
        \\    return u64(text.len);
        \\}
    , "5\n");
    const written = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, "ko_write_test_output.txt", allocator, .limited(64));
    defer allocator.free(written);
    try std.testing.expectEqualStrings("hello", written);
}

test "the std_demo example runs natively through strings and io" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const arena_alloc = arena.allocator();
    const entry = try std.Io.Dir.cwd().realPathFileAlloc(io, "examples/std_demo/main.ko", arena_alloc);
    var failure: ?modules.Diagnostic = null;
    const graph = try modules.load(io, arena_alloc, entry, &failure);
    var program = try interpreter.Program.initWithGraph(allocator, graph, null);
    defer program.deinit();
    const module = try ir.lowerModule(allocator, &program, "main");
    defer module.deinit(allocator);
    var aw: std.Io.Writer.Allocating = .init(allocator);
    defer aw.deinit();
    try emitModule(allocator, &module, &aw.writer);
    const ll_text = try aw.toOwnedSlice();
    defer allocator.free(ll_text);
    const outcome = try compileAndRun(allocator, ll_text, null, &.{});
    defer allocator.free(outcome.stdout);
    defer allocator.free(outcome.stderr);
    try std.testing.expect(outcome.exited_cleanly);
    try std.testing.expectEqualStrings("answer=42\n1007\n", outcome.stdout);
}

test "the std.mem arena example runs natively" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const arena_alloc = arena.allocator();
    const entry = try std.Io.Dir.cwd().realPathFileAlloc(io, "examples/arena/main.ko", arena_alloc);
    var failure: ?modules.Diagnostic = null;
    const deps = try modules.discoverDependencies(io, arena_alloc, entry, &failure);
    const graph = try modules.loadWithDependencies(io, arena_alloc, entry, deps, &failure);
    var program = try interpreter.Program.initWithGraph(allocator, graph, null);
    defer program.deinit();
    const module = try ir.lowerModule(allocator, &program, "main");
    defer module.deinit(allocator);
    var aw: std.Io.Writer.Allocating = .init(allocator);
    defer aw.deinit();
    try emitModule(allocator, &module, &aw.writer);
    const ll_text = try aw.toOwnedSlice();
    defer allocator.free(ll_text);
    const outcome = try compileAndRun(allocator, ll_text, null, &.{});
    defer allocator.free(outcome.stdout);
    defer allocator.free(outcome.stderr);
    try std.testing.expect(outcome.exited_cleanly);
    try std.testing.expectEqualStrings("1047002\n", outcome.stdout);
}

/// One corpus case: an example program executed through all three engines.
/// AST and IR runs capture program output via the runtime host and compare
/// the returned value; the native run compares full stdout (program output
/// plus the shim's result line). Guest tests in the loaded graph (entry and
/// dependencies, including stdlib files) must also pass under the AST engine.
const CorpusCase = struct {
    source: []const u8,
    args: []const []const u8 = &.{},
    expected_printed: []const u8 = "",
    expected_native_stdout: []const u8,
    expected_result: interpreter.Value,
};

fn runCorpusCase(allocator: std.mem.Allocator, case: CorpusCase) !void {
    const io = std.testing.io;
    var graph_arena = std.heap.ArenaAllocator.init(allocator);
    defer graph_arena.deinit();
    const ga = graph_arena.allocator();
    const entry = try std.Io.Dir.cwd().realPathFileAlloc(io, case.source, ga);
    var failure: ?modules.Diagnostic = null;
    const deps = try modules.discoverDependencies(io, ga, entry, &failure);
    const graph = try modules.loadWithDependencies(io, ga, entry, deps, &failure);
    var program = try interpreter.Program.initWithGraph(allocator, graph, null);
    defer program.deinit();

    const arg_paths = try ga.alloc([]const u8, case.args.len);
    const arg_values = try ga.alloc(interpreter.Value, case.args.len);
    for (case.args, 0..) |arg, i| {
        // "@path" args are canonicalized files; anything else is a literal.
        if (std.mem.startsWith(u8, arg, "@")) {
            arg_paths[i] = try std.Io.Dir.cwd().realPathFileAlloc(io, arg[1..], ga);
        } else {
            arg_paths[i] = arg;
        }
        arg_values[i] = .{ .string = arg_paths[i] };
    }

    // Engine 1: AST interpreter.
    {
        var exec_arena = std.heap.ArenaAllocator.init(allocator);
        defer exec_arena.deinit();
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        const files: runtime.Files = .{ .io = io, .allocator = exec_arena.allocator(), .out = &out.writer };
        const result = try program.runInArena("main", arg_values, files.host(), &exec_arena);
        try std.testing.expectEqual(case.expected_result, result);
        try std.testing.expectEqualStrings(case.expected_printed, out.written());
    }

    // Engine 2: IR interpreter over the lowered module.
    const module = try ir.lowerModule(allocator, &program, "main");
    defer module.deinit(allocator);
    {
        var frame_arena = std.heap.ArenaAllocator.init(allocator);
        defer frame_arena.deinit();
        var value_arena = std.heap.ArenaAllocator.init(allocator);
        defer value_arena.deinit();
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        const files: runtime.Files = .{ .io = io, .allocator = value_arena.allocator(), .out = &out.writer };
        const result = try ir_interpreter.run(&module, arg_values, .{
            .frame_allocator = frame_arena.allocator(),
            .value_allocator = value_arena.allocator(),
            .host = files.host(),
        });
        try std.testing.expectEqual(case.expected_result, result);
        try std.testing.expectEqualStrings(case.expected_printed, out.written());
    }

    // Engine 3: native via LLVM text + pinned zig cc.
    {
        var aw: std.Io.Writer.Allocating = .init(allocator);
        defer aw.deinit();
        try emitModule(allocator, &module, &aw.writer);
        const ll_text = try aw.toOwnedSlice();
        defer allocator.free(ll_text);
        const outcome = try compileAndRun(allocator, ll_text, null, arg_paths);
        defer allocator.free(outcome.stdout);
        defer allocator.free(outcome.stderr);
        try std.testing.expect(outcome.exited_cleanly);
        try std.testing.expectEqualStrings(case.expected_native_stdout, outcome.stdout);
    }

    // Engine 4: direct x86-64 ELF emitter, linked and run the same way.
    {
        var aw: std.Io.Writer.Allocating = .init(allocator);
        defer aw.deinit();
        try x86_backend.emitObject(allocator, &module, &aw.writer);
        const object = try aw.toOwnedSlice();
        defer allocator.free(object);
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
        const run_argv = try allocator.alloc([]const u8, arg_paths.len + 1);
        defer allocator.free(run_argv);
        run_argv[0] = exe_path;
        @memcpy(run_argv[1..], arg_paths);
        const ran = try std.process.run(allocator, io, .{ .argv = run_argv });
        defer allocator.free(ran.stdout);
        defer allocator.free(ran.stderr);
        try std.testing.expect(ran.term.success());
        try std.testing.expectEqualStrings(case.expected_native_stdout, ran.stdout);
    }

    // Guest tests anywhere in the graph (including stdlib dependencies).
    {
        var scratch = std.heap.ArenaAllocator.init(allocator);
        defer scratch.deinit();
        var sink: std.Io.Writer.Allocating = .init(allocator);
        defer sink.deinit();
        const files: runtime.Files = .{ .io = io, .allocator = scratch.allocator(), .out = &sink.writer };
        for (0..program.forest.fileCount()) |file| {
            for (program.forest.children(program.forest.root(@intCast(file)))) |declaration| {
                if (!program.forest.isTest(declaration)) continue;
                _ = scratch.reset(.retain_capacity);
                const result = try program.runTest(declaration, files.host(), &scratch);
                const ok = switch (result) {
                    .boolean => |b| b,
                    else => false,
                };
                try std.testing.expect(ok);
            }
        }
    }
}

test "differential corpus: examples agree across AST, IR, and native engines" {
    const allocator = std.testing.allocator;
    const cases = [_]CorpusCase{
        .{ .source = "examples/letter_histogram/main.ko", .args = &.{"@examples/letter_histogram/input.txt"}, .expected_native_stdout = "78\n", .expected_result = .{ .integer = 78 } },
        .{ .source = "examples/sort_search/main.ko", .expected_native_stdout = "406\n", .expected_result = .{ .integer = 406 } },
        .{ .source = "examples/grades/main.ko", .expected_native_stdout = "260\n", .expected_result = .{ .integer = 260 } },
        .{
            .source = "examples/csv_report/main.ko",
            .args = &.{"@examples/csv_report/rows.csv"},
            .expected_printed = "valid: 3\nincomplete: 2\ncorrupt: 1\ntotal: 61.75\n",
            .expected_native_stdout = "valid: 3\nincomplete: 2\ncorrupt: 1\ntotal: 61.75\n3002001\n",
            .expected_result = .{ .integer = 3002001 },
        },
        .{ .source = "examples/file_parser/app/main.ko", .args = &.{"@examples/file_parser/input.txt"}, .expected_native_stdout = "42\n", .expected_result = .{ .integer = 42 } },
        .{ .source = "examples/arena/main.ko", .expected_native_stdout = "1047002\n", .expected_result = .{ .integer = 1047002 } },
        .{ .source = "examples/std_demo/main.ko", .expected_printed = "answer=42\n1007\n", .expected_native_stdout = "answer=42\n1007\n", .expected_result = .unit },
        .{ .source = "examples/line_count/main.ko", .args = &.{ "@examples/line_count/main.ko", "import" }, .expected_native_stdout = "2\n", .expected_result = .{ .integer = 2 } },
        .{
            .source = "examples/grep/main.ko",
            .args = &.{ "@examples/grep/sample.txt", "error" },
            .expected_printed = "error: device timeout after 30s\nerror: auth token expired\n",
            .expected_native_stdout = "error: device timeout after 30s\nerror: auth token expired\n2\n",
            .expected_result = .{ .integer = 2 },
        },
        .{
            .source = "examples/json/main.ko",
            .args = &.{"@examples/json/sample.json"},
            .expected_printed = "{\n  \"name\": \"ko\",\n  \"version\": 1,\n  \"stable\": true,\n  \"notes\": null,\n  \"tags\": [\n    \"compiler\",\n    \"arena\",\n    \"native\"\n  ],\n  \"limits\": {\n    \"max_int\": 18446744073709551615,\n    \"ratio\": -1.5e3\n  },\n  \"nested\": {\n    \"empty\": [],\n    \"obj\": {},\n    \"quote\": \"say \\\"hi\\\"\",\n    \"unicode\": \"snowman: \xE2\x98\x83\"\n  }\n}\n",
            .expected_native_stdout = "{\n  \"name\": \"ko\",\n  \"version\": 1,\n  \"stable\": true,\n  \"notes\": null,\n  \"tags\": [\n    \"compiler\",\n    \"arena\",\n    \"native\"\n  ],\n  \"limits\": {\n    \"max_int\": 18446744073709551615,\n    \"ratio\": -1.5e3\n  },\n  \"nested\": {\n    \"empty\": [],\n    \"obj\": {},\n    \"quote\": \"say \\\"hi\\\"\",\n    \"unicode\": \"snowman: \xE2\x98\x83\"\n  }\n}\n312\n",
            .expected_result = .{ .integer = 312 },
        },
        .{
            .source = "examples/access_log/main.ko",
            .args = &.{"@examples/access_log/sample.log"},
            .expected_printed = "Requests: 11\nSkipped lines: 2\nResponse bytes: 895\n1xx: 0\n2xx: 6\n3xx: 1\n4xx: 2\n5xx: 2\nTop tracked paths (requests, 5xx, path):\n4  2  /api/items\n3  0  /health\n1  0  /missing\n1  0  /static/logo.png\n1  0  /api/users/42\n1  0  /favicon.ico\n",
            .expected_native_stdout = "Requests: 11\nSkipped lines: 2\nResponse bytes: 895\n1xx: 0\n2xx: 6\n3xx: 1\n4xx: 2\n5xx: 2\nTop tracked paths (requests, 5xx, path):\n4  2  /api/items\n3  0  /health\n1  0  /missing\n1  0  /static/logo.png\n1  0  /api/users/42\n1  0  /favicon.ico\n11\n",
            .expected_result = .{ .integer = 11 },
        },
    };
    for (cases) |case| try runCorpusCase(allocator, case);
}

test "the file parser runs natively through the arena and read_text" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const arena_alloc = arena.allocator();
    const entry = try std.Io.Dir.cwd().realPathFileAlloc(io, "examples/file_parser/app/main.ko", arena_alloc);
    var failure: ?modules.Diagnostic = null;
    const deps = try modules.discoverDependencies(io, arena_alloc, entry, &failure);
    const graph = try modules.loadWithDependencies(io, arena_alloc, entry, deps, &failure);
    var program = try interpreter.Program.initWithGraph(allocator, graph, null);
    defer program.deinit();
    const module = try ir.lowerModule(allocator, &program, "main");
    defer module.deinit(allocator);
    var aw: std.Io.Writer.Allocating = .init(allocator);
    defer aw.deinit();
    try emitModule(allocator, &module, &aw.writer);
    const ll_text = try aw.toOwnedSlice();
    defer allocator.free(ll_text);
    const input = try std.Io.Dir.cwd().realPathFileAlloc(io, "examples/file_parser/input.txt", arena_alloc);
    const outcome = try compileAndRun(allocator, ll_text, null, &.{input});
    defer allocator.free(outcome.stdout);
    defer allocator.free(outcome.stderr);
    try std.testing.expect(outcome.exited_cleanly);
    try std.testing.expectEqualStrings("42\n", outcome.stdout);
}
