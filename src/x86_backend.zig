//! Phase 3 direct backend: hand-encoded x86-64 machine code in ELF64
//! relocatable objects, linked by `zig cc` (see docs/BACKEND_DESIGN.md).
//!
//! Scope is the scalar subset: bool/integer/unit locals, values, parameters,
//! and results. Floats, aggregates, slices, strings, wrappers, and pointers
//! are `error.UnsupportedIrOperation` here (the LLVM backend covers them);
//! the differential corpus is the acceptance test as the subset grows.
//!
//! Conventions (unchanged from phase 1): all-spill frames (one 8-byte slot
//! per local and per IR value below rbp), scalars in SysV registers
//! (rdi rsi rdx rcx r8 r9 in, rax out), values stored canonically
//! (sign-/zero-extended to 64 bits), checked arithmetic traps through a
//! syscall-based `@ko_trap`-equivalent helper instead of libc writes.

const std = @import("std");
const Ast = @import("Ast.zig");
const ir = @import("ir.zig");
const interpreter = @import("interpreter.zig");
const sema = @import("sema.zig");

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

const PatchKind = enum { block, trap_stub, func_call, trap_call, print_signed_call, print_unsigned_call, write_stdout_call, rodata_lea, label };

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

const Emitter = struct {
    allocator: std.mem.Allocator,
    module: *const ir.Module,
    /// Trap/helper function slots appended after the user procedures.
    trap_index: usize,
    print_signed_index: usize,
    print_unsigned_index: usize,
    write_stdout_index: usize,
    /// Module entry index -> index into the funcs list (bodies only), or
    /// null for externs. Helper indices are body-count based, not
    /// entry-count based, when externs are interleaved.
    body_ordinals: []const ?usize,

    const rodata_msgs = [_][]const u8{ "overflow", "division by zero", "bounds", "invalid path" };

    fn entryIndex(self: *const Emitter, declaration: Ast.NodeId) ?usize {
        for (self.module.procedures, 0..) |entry, i| {
            if (std.meta.eql(entry.declaration, declaration)) return i;
        }
        return null;
    }

    fn functionName(_: *const Emitter, declaration: Ast.NodeId, allocator: std.mem.Allocator) EmitError![]const u8 {
        return try std.fmt.allocPrint(allocator, "ko_fn_{d}_{d}", .{ declaration.file, declaration.index });
    }
};

/// Rodata message offsets, assigned per emitObject call (single-threaded
/// emitter; the CLI and tests are sequential).
var rodata_offsets: [4]u32 = .{ 0, 0, 0, 0 };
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
    block_pos: std.AutoHashMapUnmanaged(u32, u32) = .empty,
    trap_stub: std.AutoHashMapUnmanaged(u32, u32) = .empty,
    param_counter: usize = 0,
    next_label: u32 = 0,

    fn deinit(self: *FuncGen) void {
        const a = self.emitter.allocator;
        self.code.deinit(a);
        self.block_pos.deinit(a);
        self.trap_stub.deinit(a);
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
        // setcc al; mov eax, eax
        try self.bs(&.{ 0x0f, 0x90 + cc, 0xc0 });
        try self.bs(&.{ 0x89, 0xc0 });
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
            .parameter => {
                const reg = arg_regs[self.param_counter];
                self.param_counter += 1;
                try self.extendReg(reg, instruction.ty);
                try self.storeSlot(self.value_disp[id], reg);
            },
            .load_local => |local| {
                try self.loadSlot(.rax, self.local_disp[local]);
                try self.storeRax(id);
            },
            .store_local => |store| {
                try self.loadValue(.rax, store.value);
                try self.storeSlot(self.local_disp[store.local], .rax);
            },
            .add, .sub, .mul => |operands| {
                const info = integerInfo(instruction.ty) orelse return error.UnsupportedIrOperation;
                try self.loadValue(.rax, operands[0]);
                try self.loadValue(.rcx, operands[1]);
                if (instruction.operation == .add) {
                    try self.xorZero(.rdx);
                    try self.regReg(0x01, .rax, .rcx);
                    try self.rex(true, .rax, .rdx);
                    try self.bs(&.{ 0x83, 0xd2, 0x00 }); // adc rdx, 0
                } else if (instruction.operation == .sub) {
                    try self.xorZero(.rdx);
                    try self.regReg(0x29, .rax, .rcx);
                    try self.rex(true, .rax, .rdx);
                    try self.bs(&.{ 0x83, 0xda, 0x00 }); // sbb rdx, 0
                } else {
                    try self.rex(true, .rax, .rcx);
                    try self.bs(&.{ 0xf7, if (info.signed) 0xe9 else 0xe1 }); // imul rcx / mul rcx (modrm: reg5=/5 imul, reg4=/4 mul, rm=rcx: e9/e1)
                }
                try self.checkRange128(info);
                try self.storeRax(id);
            },
            .div, .mod => |operands| {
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
            .logical_not => |operand| {
                try self.loadValue(.rax, operand);
                try self.testReg(.rax);
                try self.setccFromFlags(0x4); // sete
                try self.storeRax(id);
            },
            .less_than, .greater_than, .less_or_equal, .greater_or_equal => |operands| {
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
                try self.loadValue(.rax, operands[0]);
                try self.loadValue(.rcx, operands[1]);
                try self.cmpReg(.rax, .rcx);
                try self.setccFromFlags(if (instruction.operation == .equal) 0x4 else 0x5);
                try self.storeRax(id);
            },
            .numeric_cast => |operand| {
                const dst = integerInfo(instruction.ty) orelse return error.UnsupportedIrOperation;
                try self.loadValue(.rax, operand);
                try self.checkRange64(dst);
                try self.extendReg(.rax, instruction.ty);
                try self.storeRax(id);
            },
            .call => |call| {
                const emitter = self.emitter;
                const args = self.body.operands[call.arguments.start..][0..call.arguments.count];
                if (args.len > arg_regs.len) return error.UnsupportedIrOperation;
                var i: usize = args.len;
                while (i > 0) {
                    i -= 1;
                    try self.loadValue(arg_regs[i], args[i]);
                }
                const entry_index = emitter.entryIndex(call.declaration) orelse return error.InvalidIr;
                const entry = emitter.module.procedures[entry_index];
                if (entry.body != null) {
                    try self.callPatch(.func_call, @intCast(emitter.body_ordinals[entry_index].?));
                } else {
                    // External: PC32 relocation patched at module layout time
                    // against the extern's symbol index (recorded by name order).
                    try self.b(0xe8);
                    const at = self.pos();
                    try self.imm32(0);
                    try self.code.patches.append(emitter.allocator, .{ .pos = at, .kind = .func_call, .target = @intCast(entry_index + FuncGen.extern_bias) });
                }
                if (instruction.ty != .unit) try self.storeRax(id);
            },
            else => return error.UnsupportedIrOperation,
        }
    }

    const extern_bias = 0x8000_0000;

    fn emitTerminator(self: *FuncGen, terminator: ir.Procedure.Terminator) EmitError!void {
        switch (terminator.operation) {
            .return_value => |value| {
                try self.loadValue(.rax, value);
                if (self.body.result_type) |ty| try self.extendReg(.rax, ty);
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
        const slot_count = self.local_disp.len + self.value_disp.len;
        const frame_size: u32 = @intCast((slot_count * 8 + 15) & ~@as(usize, 15));
        try self.b(0x55); // push rbp
        try self.bs(&.{ 0x48, 0x89, 0xe5 }); // mov rbp, rsp
        if (frame_size != 0) {
            try self.bs(&.{ 0x48, 0x81, 0xec });
            try self.imm32(@intCast(frame_size));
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
    const local_disp = try allocator.alloc(i32, body.locals.len);
    errdefer allocator.free(local_disp);
    for (local_disp, 0..) |*disp, i| disp.* = -@as(i32, @intCast(8 * (i + 1)));
    const value_disp = try allocator.alloc(i32, body.instructions.len);
    errdefer allocator.free(value_disp);
    for (value_disp, 0..) |*disp, i| disp.* = -@as(i32, @intCast(8 * (body.locals.len + i + 1)));
    return .{
        .emitter = emitter,
        .body = body,
        .local_disp = local_disp,
        .value_disp = value_disp,
    };
}

fn validateModule(module: *const ir.Module) EmitError!void {
    if (module.procedures.len == 0) return error.InvalidIr;
    for (module.procedures) |entry| {
        if (entry.body) |body| {
            if (body.result_type) |ty| {
                if (!isScalarSubset(ty)) return error.UnsupportedIrOperation;
            }
            for (body.locals) |local| {
                if (!isScalarSubset(local.ty)) return error.UnsupportedIrOperation;
            }
            var params: usize = 0;
            for (body.instructions) |instruction| {
                if (!isScalarSubset(instruction.ty)) return error.UnsupportedIrOperation;
                if (instruction.operation == .parameter) params += 1;
            }
            if (params > arg_regs.len) return error.UnsupportedIrOperation;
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
                if (!isScalarSubset(ty)) return error.UnsupportedIrOperation;
            }
            if (parts.len == 3) {
                if (program.checked.typeOf(parts[1])) |ty| {
                    if (!isScalarSubset(ty)) return error.UnsupportedIrOperation;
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

/// Print rdi as unsigned decimal (carry=false) or signed decimal (carry=true
/// via print_unsigned tail logic with a leading '-' when negative). The
/// signed variant is a separate function: test sign, optionally write '-',
/// negate, then fall through into the unsigned digit loop.
fn genPrint(emitter: *const Emitter, signed: bool) EmitError!FuncCode {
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
    // newline
    try gen.bs(&.{ 0x0f, 0x05 }); // syscall write buffer
    // write "\n": push byte? use stack slot: mov byte [rsp], 10; lea rsi,[rsp]; mov edx,1; mov eax,1; mov edi,1; syscall
    try gen.bs(&.{ 0xc6, 0x04, 0x24, 0x0a }); // mov byte ptr [rsp], 10
    try gen.movRegReg(.rsi, .rsp);
    try gen.movRegImm(.rdx, 1);
    try gen.b(0xb8);
    try gen.imm32(1);
    try gen.bs(&.{ 0x48, 0xc7, 0xc7 });
    try gen.imm32(1);
    try gen.bs(&.{ 0x0f, 0x05 });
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
    try gen.b(0x55);
    try gen.bs(&.{ 0x48, 0x89, 0xe5 });
    try gen.b(0x53); // push rbx
    try gen.callPatch(.func_call, 0);
    try gen.movRegReg(.rbx, .rax);
    const result_ty = entry_result orelse .unit;
    if (result_ty == .boolean) {
        const false_label: u32 = 0;
        const done_label: u32 = 1;
        try gen.testReg(.rax);
        try gen.jccPatch(0x4, .label, false_label); // je: zero is false
        try gen.leaRodata(.rsi, rodata_true);
        try gen.movRegImm(.rdx, 5);
        try gen.callPatch(.write_stdout_call, 0);
        try gen.jmpPatch(.label, done_label);
        try gen.code.labels.put(emitter.allocator, false_label, gen.pos());
        try gen.leaRodata(.rsi, rodata_false);
        try gen.movRegImm(.rdx, 6);
        try gen.callPatch(.write_stdout_call, 0);
        try gen.code.labels.put(emitter.allocator, done_label, gen.pos());
    } else if (integerInfo(result_ty)) |info| {
        try gen.movRegReg(.rdi, .rax);
        try gen.callPatch(if (info.signed) .print_signed_call else .print_unsigned_call, 0);
    }
    try gen.xorZero(.rax);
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
    var emitter: Emitter = .{
        .allocator = allocator,
        .module = module,
        .trap_index = body_count,
        .print_signed_index = body_count + 1,
        .print_unsigned_index = body_count + 2,
        .write_stdout_index = body_count + 3,
        .body_ordinals = body_ordinals,
    };

    // Rodata layout.
    var rodata: std.ArrayList(u8) = .empty;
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
    try funcs.append(allocator, try genPrint(&emitter, true));
    try funcs.append(allocator, try genPrint(&emitter, false));
    try funcs.append(allocator, try genWriteStdout(&emitter));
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
    const shim_index = funcs.items.len - 1;

    // Extern symbols in module order, named like the LLVM backend's.
    var extern_names: std.ArrayList([]const u8) = .empty;
    defer extern_names.deinit(allocator);
    for (module.procedures) |entry| {
        if (entry.body != null) continue;
        try extern_names.append(allocator, try std.fmt.allocPrint(allocator, "ko_ext_{s}", .{module.program.forest.spelling(entry.declaration)}));
    }
    defer for (extern_names.items) |name| allocator.free(name);

    var relocs: std.ArrayList(Reloc) = .empty;
    defer relocs.deinit(allocator);

    // Symbol table: 0 null, 1 .text, 2 .rodata, locals (trap/print/write),
    // then globals (user funcs, main shim), then undefined externs.
    const local_sym_start: u32 = 3;
    const first_global: u32 = 3 + 4;
    var syms: std.ArrayList(Sym) = .empty;
    defer syms.deinit(allocator);
    try syms.append(allocator, .{ .name = "", .info = 0, .shndx = 0, .value = 0, .size = 0 });
    try syms.append(allocator, .{ .name = "", .info = 0x03, .shndx = 1, .value = 0, .size = 0 });
    try syms.append(allocator, .{ .name = "", .info = 0x03, .shndx = 3, .value = 0, .size = 0 });
    const local_funcs = [_]struct { name: []const u8, idx: usize }{
        .{ .name = "ko_trap", .idx = emitter.trap_index },
        .{ .name = "ko_print_signed", .idx = emitter.print_signed_index },
        .{ .name = "ko_print_unsigned", .idx = emitter.print_unsigned_index },
        .{ .name = "ko_write_stdout", .idx = emitter.write_stdout_index },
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
                            if (entry.body == null) ordinal += 1;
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
    const shstr = "\x00.text\x00.rela.text\x00.rodata\x00.symtab\x00.strtab\x00.shstrtab\x00";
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
    const shnum: u16 = 7;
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
    std.mem.writeInt(u16, img[62..][0..2], 6, .little); // shstrndx = .shstrtab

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
        .{ .name_off = sh_name.off(".rela.text"), .ty = 4, .flags = 0, .offset = rela_off, .size = rela_size, .link = 4, .info = 1, .align_ = 8, .entsize = 24 },
        .{ .name_off = sh_name.off(".rodata"), .ty = 1, .flags = 0x2, .offset = rodata_off, .size = @intCast(rodata.items.len), .link = 0, .info = 0, .align_ = 8, .entsize = 0 },
        .{ .name_off = sh_name.off(".symtab"), .ty = 2, .flags = 0, .offset = symtab_off, .size = symtab_size, .link = 5, .info = first_global, .align_ = 8, .entsize = 24 },
        .{ .name_off = sh_name.off(".strtab"), .ty = 3, .flags = 0, .offset = strtab_off, .size = @intCast(strtab.items.len), .link = 0, .info = 0, .align_ = 1, .entsize = 0 },
        .{ .name_off = sh_name.off(".shstrtab"), .ty = 3, .flags = 0, .offset = shstr_off, .size = @intCast(shstr.len), .link = 0, .info = 0, .align_ = 1, .entsize = 0 },
    };
    _ = local_sym_start;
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
    const ran = try std.process.run(allocator, io, .{ .argv = &.{exe_path} });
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

test "x86 emission rejects non-scalar subsets instead of guessing" {
    try std.testing.expectError(error.UnsupportedIrOperation, emitSourceObject(std.testing.allocator, "main :: () -> u64 { values: []u64 = fill_slice(2, 0); return values[0]; }"));
    try std.testing.expectError(error.UnsupportedIrOperation, emitSourceObject(std.testing.allocator, "main :: () -> f64 { return 1.5; }"));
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
