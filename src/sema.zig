const std = @import("std");
const Ast = @import("Ast.zig");
const records = @import("records.zig");
const Value = @import("value.zig").Value;

pub const IntegerType = enum {
    i8,
    i16,
    i32,
    i64,
    u8,
    u16,
    u32,
    u64,
};

pub const FloatType = enum { f32, f64 };

/// Decode the number token in an integer context. The sign comes from the AST.
pub fn integerLiteral(
    spelling: []const u8,
    negative: bool,
    target: IntegerType,
) error{ InvalidInteger, OutOfRange }!i128 {
    const value = try decodeInteger(spelling, negative);
    if (!integerFits(target, value)) return error.OutOfRange;
    return value;
}

fn decodeInteger(spelling: []const u8, negative: bool) error{ InvalidInteger, OutOfRange }!i128 {
    const base: u8 = if (spelling.len >= 2 and spelling[0] == '0') switch (spelling[1]) {
        'b', 'B' => 2,
        'x', 'X' => 16,
        else => 10,
    } else 10;
    const digits = if (base == 10) spelling else spelling[2..];

    var previous_was_digit = false;
    for (digits) |byte| {
        if (byte == '_') {
            if (!previous_was_digit) return error.InvalidInteger;
            previous_was_digit = false;
        } else {
            _ = std.fmt.charToDigit(byte, base) catch return error.InvalidInteger;
            previous_was_digit = true;
        }
    }
    if (!previous_was_digit) return error.InvalidInteger;

    const magnitude = std.fmt.parseInt(u64, digits, base) catch |err| switch (err) {
        error.InvalidCharacter => return error.InvalidInteger,
        error.Overflow => return error.OutOfRange,
    };
    return if (negative) -@as(i128, magnitude) else @as(i128, magnitude);
}

pub fn integerFits(target: IntegerType, value: i128) bool {
    return switch (target) {
        inline else => |kind| blk: {
            const Target = switch (kind) {
                .i8 => i8,
                .i16 => i16,
                .i32 => i32,
                .i64 => i64,
                .u8 => u8,
                .u16 => u16,
                .u32 => u32,
                .u64 => u64,
            };
            break :blk value >= std.math.minInt(Target) and value <= std.math.maxInt(Target);
        },
    };
}

test "integer literals validate spelling and fit the complete signed value" {
    const expectEqual = std.testing.expectEqual;
    const expectError = std.testing.expectError;
    try expectEqual(@as(i128, 255), try integerLiteral("0xF_F", false, .u8));
    try expectEqual(@as(i128, 10), try integerLiteral("0b10_10", false, .u8));
    try expectEqual(@as(i128, -128), try integerLiteral("128", true, .i8));
    try expectEqual(@as(i128, std.math.minInt(i64)), try integerLiteral("9223372036854775808", true, .i64));
    try expectEqual(@as(i128, std.math.maxInt(u64)), try integerLiteral("18446744073709551615", false, .u64));
    try expectError(error.OutOfRange, integerLiteral("18446744073709551616", false, .u64));
    try expectError(error.OutOfRange, integerLiteral("256", false, .u8));
    try expectError(error.OutOfRange, integerLiteral("128", false, .i8));
    try expectError(error.OutOfRange, integerLiteral("1", true, .u8));
    for ([_][]const u8{ "0x", "0b_1", "1__0", "1_", "0b2", "1.5" }) |spelling| {
        try expectError(error.InvalidInteger, integerLiteral(spelling, false, .i64));
    }
}

pub const TopLevelNames = struct {
    by_name: std.HashMapUnmanaged(Ast.ScopedName, Ast.NodeId, Ast.ScopedName.Context, 80) = .empty,

    pub const Duplicate = struct {
        first: Ast.Span,
        repeated: Ast.Span,
    };

    pub fn deinit(names: *TopLevelNames, allocator: std.mem.Allocator) void {
        names.by_name.deinit(allocator);
    }

    pub fn lookup(names: *const TopLevelNames, name: []const u8) ?Ast.NodeId {
        return names.lookupScoped(.{ .module = 0, .name = name });
    }

    fn lookupScoped(names: *const TopLevelNames, key: Ast.ScopedName) ?Ast.NodeId {
        return names.by_name.get(key);
    }

    /// Collect names in source order. On a duplicate, the index is cleared.
    /// The forest sources must outlive the index.
    pub fn collect(
        names: *TopLevelNames,
        allocator: std.mem.Allocator,
        forest: *const Ast.Forest,
    ) std.mem.Allocator.Error!?Duplicate {
        names.by_name.clearRetainingCapacity();
        errdefer names.by_name.clearRetainingCapacity();

        for (0..forest.fileCount()) |file| {
            for (forest.children(forest.root(@intCast(file)))) |declaration| {
                if (forest.tag(declaration) != .named_decl) continue;

                const span = nameSpan(forest, declaration);
                const entry = try names.by_name.getOrPut(allocator, .{
                    .module = forest.nodeModule(declaration),
                    .name = forest.tokenText(forest.mainToken(declaration)),
                });
                if (entry.found_existing) {
                    const first = nameSpan(forest, entry.value_ptr.*);
                    names.by_name.clearRetainingCapacity();
                    return .{ .first = first, .repeated = span };
                }
                entry.value_ptr.* = declaration;
            }
        }
        return null;
    }
};

fn nameToken(forest: *const Ast.Forest, node: Ast.NodeId) Ast.TokenId {
    return if (forest.tag(node) == .capture) forest.tokenData(node) else forest.mainToken(node);
}

/// Rebase a file-local span onto the assembled source range for its file, so
/// diagnostics keep the assembled offsets main's attribution expects.
fn rebasedSpan(forest: *const Ast.Forest, file: u32, local: Ast.Span) Ast.Span {
    if (forest.source_files.len == 0) return local;
    const base = forest.source_files[file].source.start;
    return .{ .start = base + local.start, .end = base + local.end };
}

fn nameSpan(forest: *const Ast.Forest, node: Ast.NodeId) Ast.Span {
    return nameSpanOfToken(forest, nameToken(forest, node));
}

fn nameSpanOfToken(forest: *const Ast.Forest, token: Ast.TokenId) Ast.Span {
    return rebasedSpan(forest, token.file, forest.tokenSpan(token));
}

fn literalPathEnd(forest: *const Ast.Forest, start: Ast.TokenId) Ast.TokenId {
    var end = start;
    end.index += 1;
    while (forest.tokenTag(end) == .period) end.index += 2;
    return end;
}

pub const ResolutionDiagnostic = union(enum) {
    unknown_name: Ast.Span,
    private_name: Ast.Span,
    duplicate_name: TopLevelNames.Duplicate,
    unsupported_syntax: Ast.Span,
};

pub const Resolution = union(enum) {
    bindings: [][]?Ast.NodeId,
    unknown_name: Ast.Span,
    private_name: Ast.Span,
    duplicate_name: TopLevelNames.Duplicate,
    unsupported_syntax: Ast.Span,
};

fn allocBindings(allocator: std.mem.Allocator, forest: *const Ast.Forest) std.mem.Allocator.Error![][]?Ast.NodeId {
    const bindings = try allocator.alloc([]?Ast.NodeId, forest.fileCount());
    var completed: usize = 0;
    errdefer {
        for (bindings[0..completed]) |entries| allocator.free(entries);
        allocator.free(bindings);
    }
    for (0..forest.fileCount()) |file| {
        bindings[file] = try allocator.alloc(?Ast.NodeId, forest.nodeCount(@intCast(file)));
        @memset(bindings[file], null);
        completed = file + 1;
    }
    return bindings;
}

fn freeBindings(allocator: std.mem.Allocator, bindings: [][]?Ast.NodeId) void {
    for (bindings) |entries| allocator.free(entries);
    allocator.free(bindings);
}

/// Resolve value names in a scalar procedure. The caller owns the returned bindings.
pub fn resolveProcedure(
    allocator: std.mem.Allocator,
    forest: *const Ast.Forest,
    globals: *const TopLevelNames,
    procedure: Ast.NodeId,
) std.mem.Allocator.Error!Resolution {
    std.debug.assert(forest.tag(procedure) == .procedure);
    const bindings = try allocBindings(allocator, forest);
    errdefer freeBindings(allocator, bindings);

    var resolver: Resolver = .{
        .allocator = allocator,
        .forest = forest,
        .globals = globals,
        .bindings = bindings,
    };
    defer resolver.locals.deinit(allocator);

    if (try resolver.resolveBody(procedure)) |diagnostic| {
        freeBindings(allocator, bindings);
        return switch (diagnostic) {
            .unknown_name => |span| .{ .unknown_name = span },
            .private_name => |span| .{ .private_name = span },
            .duplicate_name => |duplicate| .{ .duplicate_name = duplicate },
            .unsupported_syntax => |span| .{ .unsupported_syntax = span },
        };
    }
    return .{ .bindings = bindings };
}

const Resolver = struct {
    allocator: std.mem.Allocator,
    forest: *const Ast.Forest,
    globals: *const TopLevelNames,
    bindings: [][]?Ast.NodeId,
    locals: std.StringHashMapUnmanaged(Ast.NodeId) = .empty,
    scope: ?*Scope = null,

    const Scope = struct {
        names: std.StringHashMapUnmanaged(Ast.NodeId) = .empty,
        parent: ?*Scope,
    };

    const Result = std.mem.Allocator.Error!?ResolutionDiagnostic;

    fn children(self: *const Resolver, node: Ast.NodeId) []const Ast.NodeId {
        return self.forest.children(node);
    }

    fn declare(self: *Resolver, node: Ast.NodeId) std.mem.Allocator.Error!?ResolutionDiagnostic {
        const span = nameSpan(self.forest, node);
        const names = if (self.scope) |scope| &scope.names else &self.locals;
        const entry = try names.getOrPut(self.allocator, self.forest.tokenText(nameToken(self.forest, node)));
        if (entry.found_existing) return .{ .duplicate_name = .{
            .first = nameSpan(self.forest, entry.value_ptr.*),
            .repeated = span,
        } };
        entry.value_ptr.* = node;
        return null;
    }

    fn resolveSignature(self: *Resolver, procedure: Ast.NodeId) Result {
        self.locals.clearRetainingCapacity();
        const parts = self.children(procedure);
        // Signature expressions resolve in module scope, before parameters enter scope.
        for (self.children(parts[0])) |parameter| {
            if (try self.resolveAnnotation(self.forest.child(parameter))) |diagnostic| return diagnostic;
        }
        if (parts.len == 3) return self.resolveAnnotation(self.forest.child(parts[1]));
        return null;
    }

    fn resolveBody(self: *Resolver, procedure: Ast.NodeId) Result {
        if (try self.resolveSignature(procedure)) |diagnostic| return diagnostic;
        const parts = self.children(procedure);
        for (self.children(parts[0])) |parameter| {
            if (try self.declare(parameter)) |diagnostic| return diagnostic;
        }
        return self.resolveStatements(parts[parts.len - 1]);
    }

    fn resolveBlock(self: *Resolver, block: Ast.NodeId, capture: ?Ast.NodeId) Result {
        var scope: Scope = .{ .parent = self.scope };
        self.scope = &scope;
        defer {
            self.scope = scope.parent;
            scope.names.deinit(self.allocator);
        }
        if (capture) |node| {
            // Discard captures (`|_|`) test presence without binding.
            const name_token = self.forest.tokenData(node);
            if (!std.mem.eql(u8, self.forest.tokenText(name_token), "_")) {
                if (try self.declare(node)) |diagnostic| return diagnostic;
            }
        }
        return self.resolveStatements(block);
    }

    fn resolveStatements(self: *Resolver, block: Ast.NodeId) Result {
        for (self.children(block)) |statement| {
            const data = self.forest.data(statement);
            switch (self.forest.tag(statement)) {
                .inferred_decl, .typed_decl => {
                    if (data == .node_and_node) {
                        if (try self.resolveAnnotation(self.forest.pair(statement)[0])) |diagnostic| return diagnostic;
                    }
                    const initializer = if (data == .node_and_node) self.forest.pair(statement)[1] else self.forest.child(statement);
                    if (try self.resolveExpr(initializer)) |diagnostic| return diagnostic;
                    if (try self.declare(statement)) |diagnostic| return diagnostic;
                },
                else => if (try self.resolveExpr(statement)) |diagnostic| return diagnostic,
            }
        }
        return null;
    }

    fn resolveAnnotation(self: *Resolver, node: Ast.NodeId) Result {
        return switch (self.forest.tag(node)) {
            .call => self.resolveExpr(node),
            .type_named => blk: {
                const token = self.forest.mainToken(node);
                const end = self.forest.tokenData(node);
                if (self.bindTypeName(node, token, end)) |problem| break :blk problem;
                if (end.index != token.index + 1 and self.bindings[node.file][node.index] == null)
                    break :blk .{ .unknown_name = nameSpanOfToken(self.forest, .{ .file = end.file, .index = end.index - 1 }) };
                break :blk null;
            },
            .type_optional, .type_error_union, .type_pointer, .type_many_pointer, .type_slice => self.resolveAnnotation(self.forest.child(node)),
            .type_array => self.resolveAnnotation(self.forest.pair(node)[1]),
            else => null,
        };
    }

    fn bindTypeName(self: *Resolver, node: Ast.NodeId, start: Ast.TokenId, end: Ast.TokenId) ?ResolutionDiagnostic {
        // Single names resolve through scopes first (type parameters like
        // `T` in `struct { first: T }` are locals, not globals).
        if (end.index == start.index + 1) {
            if (self.lookup(node, self.forest.tokenText(start))) |declaration| {
                self.bindings[node.file][node.index] = declaration;
                return null;
            }
        }
        const key = self.forest.scopedPath(start, end) orelse return null;
        const declaration = self.globals.lookupScoped(key) orelse return null;
        if (!self.forest.isVisibleFrom(declaration, self.forest.nodeModule(node)))
            return .{ .private_name = nameSpanOfToken(self.forest, .{ .file = end.file, .index = end.index - 1 }) };
        self.bindings[node.file][node.index] = declaration;
        return null;
    }

    fn lookup(self: *const Resolver, node: Ast.NodeId, name: []const u8) ?Ast.NodeId {
        var scope = self.scope;
        while (scope) |current| : (scope = current.parent) {
            if (current.names.get(name)) |binding| return binding;
        }
        return self.locals.get(name) orelse self.globals.lookupScoped(.{ .module = self.forest.nodeModule(node), .name = name });
    }

    fn resolvePattern(self: *Resolver, pattern: Ast.NodeId) Result {
        switch (self.forest.tag(pattern)) {
            .pattern_binding => return self.declare(pattern),
            .pattern_variant => for (self.children(pattern)) |child| {
                if (try self.resolvePattern(child)) |diagnostic| return diagnostic;
            },
            else => {},
        }
        return null;
    }

    fn resolveArm(self: *Resolver, arm: Ast.NodeId) Result {
        var scope: Scope = .{ .parent = self.scope };
        self.scope = &scope;
        defer {
            self.scope = scope.parent;
            scope.names.deinit(self.allocator);
        }
        const parts = self.children(arm);
        if (try self.resolvePattern(parts[0])) |diagnostic| return diagnostic;
        for (parts[1..]) |part| {
            if (try self.resolveExpr(part)) |diagnostic| return diagnostic;
        }
        return null;
    }

    fn resolveExpr(self: *Resolver, node: Ast.NodeId) Result {
        const data = self.forest.data(node);
        switch (self.forest.tag(node)) {
            .identifier => {
                const span = nameSpan(self.forest, node);
                const name = self.forest.tokenText(nameToken(self.forest, node));
                if (self.lookup(node, name)) |binding| {
                    self.bindings[node.file][node.index] = binding;
                } else if (!std.mem.eql(u8, name, "none") and builtinType(name) == null) return .{ .unknown_name = span };
            },
            .literal => {},
            .array_literal => for (self.children(node)) |element| {
                if (try self.resolveExpr(element)) |diagnostic| return diagnostic;
            },
            .anon_record_type => for (self.children(node)) |child| {
                if (self.forest.tag(child) != .field) continue;
                if (try self.resolveAnnotation(self.children(child)[self.children(child).len - 1])) |diagnostic| return diagnostic;
            },
            .enum_literal => {},
            .return_stmt => if (data == .node) return self.resolveExpr(self.forest.child(node)),
            .grouped_expr, .negate, .bit_not, .address_of, .dereference, .logical_not, .try_expr, .expr_stmt, .defer_stmt, .block_tail => return self.resolveExpr(self.forest.child(node)),
            .block => return self.resolveBlock(node, null),
            .comptime_expr, .comptime_stmt => {
                const operand = self.forest.child(node);
                if (self.forest.tag(operand) == .block) return self.resolveBlock(operand, null);
                return self.resolveExpr(operand);
            },
            .if_expr, .while_stmt => {
                const parts = self.children(node);
                if (try self.resolveExpr(parts[0])) |diagnostic| return diagnostic;
                const capture = self.forest.tag(parts[1]) == .capture;
                const then_index: usize = if (capture) 2 else 1;
                if (try self.resolveBlock(parts[then_index], if (capture) parts[1] else null)) |diagnostic|
                    return diagnostic;
                if (parts.len > then_index + 1) return self.resolveExpr(parts[then_index + 1]);
            },
            .for_stmt => {
                const parts = self.children(node);
                if (try self.resolveExpr(parts[1])) |diagnostic| return diagnostic;
                var scope: Scope = .{ .parent = self.scope };
                self.scope = &scope;
                defer {
                    self.scope = scope.parent;
                    scope.names.deinit(self.allocator);
                }
                for (self.children(parts[0])) |binding| {
                    if (try self.declare(binding)) |diagnostic| return diagnostic;
                }
                return self.resolveStatements(parts[2]);
            },
            .break_stmt, .continue_stmt => {},
            .add, .sub, .mul, .div, .mod, .bit_and, .bit_or, .bit_xor, .shift_left, .shift_right, .wrapping_add, .wrapping_sub, .wrapping_mul, .equal, .not_equal, .less_than, .less_or_equal, .greater_than, .greater_or_equal, .logical_and, .logical_or, .recover, .assignment, .range, .index => {
                const pair = self.forest.pair(node);
                if (try self.resolveExpr(pair[0])) |diagnostic| return diagnostic;
                return self.resolveExpr(pair[1]);
            },
            .call, .pipe => {
                const site = callSite(self.forest, node);
                if (site.arguments.first) |input| {
                    if (try self.resolveExpr(input)) |diagnostic| return diagnostic;
                }
                const callee = site.callee;
                const is_builtin = self.forest.tag(callee) == .identifier and blk: {
                    const name = self.forest.tokenText(nameToken(self.forest, callee));
                    break :blk self.lookup(callee, name) == null and (numericType(name) != null or
                        std.mem.eql(u8, name, "fail") or std.mem.eql(u8, name, "optional_type") or std.mem.eql(u8, name, "fallible_type") or
                        std.mem.eql(u8, name, "slice_type") or std.mem.eql(u8, name, "pointer_type") or
                        std.mem.eql(u8, name, "many_pointer_type") or std.mem.eql(u8, name, "array_type") or
                        std.mem.eql(u8, name, "layout_size") or std.mem.eql(u8, name, "record_type_of") or
                        std.mem.eql(u8, name, "fill_slice") or std.mem.eql(u8, name, "raw_data") or
                        std.mem.eql(u8, name, "slice_from_parts") or std.mem.eql(u8, name, "trim") or
                        std.mem.eql(u8, name, "lowercase") or std.mem.eql(u8, name, "bytes_to_string"));
                };
                if (!is_builtin) {
                    if (try self.resolveExpr(callee)) |diagnostic| return diagnostic;
                }
                for (site.arguments.explicit) |argument| {
                    if (try self.resolveExpr(argument)) |diagnostic| return diagnostic;
                }
            },
            .struct_literal => {
                const start = self.forest.mainToken(node);
                if (self.bindTypeName(node, start, literalPathEnd(self.forest, start))) |problem| return problem;
                for (self.children(node)) |initializer| {
                    if (try self.resolveExpr(self.forest.child(initializer))) |diagnostic|
                        return diagnostic;
                }
            },
            .field_access => {
                const base = self.forest.child(node);
                if (self.forest.tag(base) == .identifier) {
                    const alias = self.forest.spelling(base);
                    // A value in lexical scope keeps its ordinary field access semantics.
                    if (self.lookup(base, alias) == null) {
                        if (self.forest.importedModule(self.forest.nodeModule(base), alias)) |module| {
                            const main = self.forest.mainToken(node);
                            const token: Ast.TokenId = .{ .file = main.file, .index = main.index + 1 };
                            const declaration = self.globals.lookupScoped(.{ .module = module, .name = self.forest.tokenText(token) }) orelse
                                return .{ .unknown_name = nameSpanOfToken(self.forest, token) };
                            if (!self.forest.isVisibleFrom(declaration, self.forest.nodeModule(node)))
                                return .{ .private_name = nameSpanOfToken(self.forest, token) };
                            self.bindings[node.file][node.index] = declaration;
                            return null;
                        }
                    }
                }
                return self.resolveExpr(base);
            },
            .match_expr => {
                const parts = self.children(node);
                if (try self.resolveExpr(parts[0])) |diagnostic| return diagnostic;
                for (parts[1..]) |arm| {
                    if (try self.resolveArm(arm)) |diagnostic| return diagnostic;
                }
            },
            else => return .{ .unsupported_syntax = self.forest.span(node) },
        }
        return null;
    }
};

pub const ScalarType = union(enum) {
    unit,
    meta_type,
    boolean,
    string,
    slice: records.TypeId,
    array: records.TypeId,
    pointer: records.TypeId,
    many_pointer: records.TypeId,
    integer: IntegerType,
    float: FloatType,
    record: records.TypeId,
    enumeration: records.TypeId,
    optional: Primitive,
    fallible: Primitive,
    fallible_optional: Primitive,

    pub const Primitive = union(enum) {
        unit,
        boolean,
        string,
        integer: IntegerType,
        float: FloatType,
        slice: records.TypeId,
        array: records.TypeId,
        pointer: records.TypeId,
        many_pointer: records.TypeId,
        record: records.TypeId,
        enumeration: records.TypeId,

        pub fn scalar(self: Primitive) ScalarType {
            return switch (self) {
                .unit => .unit,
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
            };
        }
    };

    pub fn primitive(self: ScalarType) ?Primitive {
        return switch (self) {
            .unit => .unit,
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

    fn success(self: ScalarType) ?ScalarType {
        return switch (self) {
            .fallible => |payload| payload.scalar(),
            .fallible_optional => |payload| .{ .optional = payload },
            else => null,
        };
    }

    fn liftedPayload(self: ScalarType) ?ScalarType {
        if (self == .optional) return self.optional.scalar();
        return self.success();
    }
};

fn numericType(name: []const u8) ?ScalarType {
    if (std.meta.stringToEnum(IntegerType, name)) |kind| return .{ .integer = kind };
    if (std.meta.stringToEnum(FloatType, name)) |kind| return .{ .float = kind };
    return null;
}

pub fn builtinType(name: []const u8) ?ScalarType {
    if (std.mem.eql(u8, name, "void")) return .unit;
    if (std.mem.eql(u8, name, "bool")) return .boolean;
    if (std.mem.eql(u8, name, "string")) return .string;
    return numericType(name);
}

/// Map a type value to its host TypeId when it has a direct denotation
/// (primitives and already-interned composite/record/enum types).
pub fn typeIdOf(ty: ScalarType) ?records.TypeId {
    return switch (ty) {
        .boolean => .boolean,
        .string => .string,
        .unit => .unit,
        .integer => |kind| std.meta.stringToEnum(records.TypeId, @tagName(kind)),
        .float => |kind| std.meta.stringToEnum(records.TypeId, @tagName(kind)),
        .slice => |id| id,
        .array => |id| id,
        .pointer => |id| id,
        .many_pointer => |id| id,
        .record => |id| id,
        .enumeration => |id| id,
        else => null,
    };
}

pub const ScalarDiagnostic = struct {
    span: Ast.Span,
    kind: enum {
        unsupported_syntax,
        compile_time_type_required,
        invalid_test,
        expected_slice_context,
        expected_array_context,
        expected_many_pointer_context,
        incompatible_pointer_element,
        array_element_count,
        invalid_array_length,
        invalid_integer,
        out_of_range,
        type_mismatch,
        argument_count,
        not_callable,
        expected_optional,
        expected_fallible,
        try_outside_fallible,
        expected_integer,
        missing_block_value,
        missing_else,
        no_branch_value,
        missing_return,
        void_value,
        constant_overflow,
        expected_integer_constant,
        constant_cycle,
        signature_cycle,
        signature_dependency_limit,
        constant_dependency_limit,
        invalid_assignment,
        loop_control_outside_loop,
        invalid_record,
        layout_dependency_cycle,
        invalid_computed_field_name,
        duplicate_computed_field_name,
        invalid_computed_field_type,
        expected_record_field_pairs,
        unknown_record,
        unknown_field,
        duplicate_initializer,
        missing_initializer,
        expected_record_value,
        invalid_string,
        invalid_character_literal,
        constant_execution,
        callback_execution,
        invalid_external,
        duplicate_variant,
        duplicate_payload_name,
        expected_enum_type,
        unknown_variant,
        non_exhaustive_match,
        match_coverage_limit,
        expected_iterable,
        range_binding_count,
        slice_binding_count,
        expected_indexable,
        expected_local_array,
        expected_local_address,
        expected_single_pointer,
        invalid_float,
        inexact_integer_to_float,
        expected_numeric,
        defer_control_transfer,
        local_reference_escape,
        invalid_range_pattern,
    },
    expected: ?ScalarType = null,
    actual: ?ScalarType = null,
    argument_counts: ?struct { expected: usize, actual: usize } = null,
    record_error: ?anyerror = null,
    execution_error: ?anyerror = null,
};

/// Whether a value of this type is a reference into other storage, so taint in
/// `derivedReference` propagates through it. Wrappers unwrap to their payload.
pub fn isReferenceType(ty: ScalarType) bool {
    return switch (ty) {
        .pointer, .many_pointer, .slice => true,
        .optional => |payload| isReferenceType(payload.scalar()),
        .fallible => |payload| isReferenceType(payload.scalar()),
        .fallible_optional => |payload| isReferenceType(payload.scalar()),
        else => false,
    };
}

pub fn fieldType(types: records.TypeTable, id: records.TypeId) ?ScalarType {
    if (types.record(id) != null) return .{ .record = id };
    if (types.enumeration(id) != null) return .{ .enumeration = id };
    if (types.sliceElement(id) != null) return .{ .slice = id };
    if (types.array(id) != null) return .{ .array = id };
    if (types.pointer(@backingInt(id))) |pointer| return if (pointer.kind == .single)
        .{ .pointer = id }
    else
        .{ .many_pointer = id };
    if (types.wrapped(id)) |wrapper| {
        const child = fieldType(types, wrapper.ty.payload) orelse return null;
        return switch (wrapper.ty.kind) {
            .optional => .{ .optional = child.primitive() orelse return null },
            .fallible => if (child == .optional)
                .{ .fallible_optional = child.optional }
            else
                .{ .fallible = child.primitive() orelse return null },
        };
    }
    return switch (id) {
        .unit => .unit,
        .boolean => .boolean,
        .string => .string,
        .f32 => .{ .float = .f32 },
        .f64 => .{ .float = .f64 },
        .i8, .i16, .i32, .i64, .u8, .u16, .u32, .u64 => .{
            .integer = std.meta.stringToEnum(IntegerType, @tagName(id)).?,
        },
        else => null,
    };
}

pub const ScalarCheck = union(enum) {
    types: [][]?ScalarType,
    diagnostic: ScalarDiagnostic,
};

fn allocPerFile(comptime T: type, allocator: std.mem.Allocator, forest: *const Ast.Forest, init: T) std.mem.Allocator.Error![][]T {
    const outer = try allocator.alloc([]T, forest.fileCount());
    var completed: usize = 0;
    errdefer {
        for (outer[0..completed]) |entries| allocator.free(entries);
        allocator.free(outer);
    }
    for (0..forest.fileCount()) |file| {
        outer[file] = try allocator.alloc(T, forest.nodeCount(@intCast(file)));
        @memset(outer[file], init);
        completed = file + 1;
    }
    return outer;
}

fn freePerFile(allocator: std.mem.Allocator, slices: anytype) void {
    for (slices) |entries| allocator.free(entries);
    allocator.free(slices);
}

pub const EnumDescriptor = struct {
    type_id: records.TypeId,
    name: []const u8,
    declaration: Ast.NodeId,
    variants: []const Variant,

    pub const Variant = struct { name: []const u8, payload: []const ScalarType };
};

pub fn enumDescriptor(enums: []const EnumDescriptor, type_id: records.TypeId) ?*const EnumDescriptor {
    for (enums) |*descriptor| {
        if (descriptor.type_id == type_id) return descriptor;
    }
    return null;
}

pub const Coercion = packed struct(u8) {
    present: bool = false,
    success: bool = false,
    reserved: u6 = 0,
};

/// Checked results storage: one table set per source file, indexed by
/// file-local node index (`Ast.NodeId.index`). The checker allocates these
/// per-file tables directly while traversing the forest, and consumers read
/// through the `…Of` accessors keyed by `NodeId`.
pub const ScalarFile = struct {
    files: []File,
    /// False for snapshots whose per-file slices are borrowed from the
    /// checker's live tables; deinit then frees only the file array.
    owned: bool = true,
    enums: []const EnumDescriptor,
    record_types: records.TypeTable,
    record_arena: ?std.heap.ArenaAllocator,

    pub const File = struct {
        bindings: []?Ast.NodeId,
        types: []?ScalarType,
        /// Payload construction applied after evaluating the node at its recorded type.
        coercions: []Coercion,
        constants: []?Value,
        field_indices: []?usize,
        externals: []bool,
    };

    pub fn deinit(file: ScalarFile, allocator: std.mem.Allocator) void {
        if (file.owned) {
            for (file.files) |entries| {
                allocator.free(entries.bindings);
                allocator.free(entries.types);
                allocator.free(entries.coercions);
                allocator.free(entries.constants);
                allocator.free(entries.field_indices);
                allocator.free(entries.externals);
            }
        }
        allocator.free(file.files);
        if (file.record_arena) |owned| {
            var arena = owned;
            arena.deinit();
        }
    }

    pub fn bindingOf(self: *const ScalarFile, node: Ast.NodeId) ?Ast.NodeId {
        return self.files[node.file].bindings[node.index];
    }

    pub fn typeOf(self: *const ScalarFile, node: Ast.NodeId) ?ScalarType {
        return self.files[node.file].types[node.index];
    }

    pub fn constantOf(self: *const ScalarFile, node: Ast.NodeId) ?Value {
        return self.files[node.file].constants[node.index];
    }

    pub fn fieldIndexOf(self: *const ScalarFile, node: Ast.NodeId) ?usize {
        return self.files[node.file].field_indices[node.index];
    }

    pub fn coercionOf(self: *const ScalarFile, node: Ast.NodeId) Coercion {
        return self.files[node.file].coercions[node.index];
    }

    pub fn isExternal(self: *const ScalarFile, node: Ast.NodeId) bool {
        return self.files[node.file].externals[node.index];
    }
};

pub const ScalarFileCheck = union(enum) {
    file: ScalarFile,
    resolution_error: ResolutionDiagnostic,
    type_error: ScalarDiagnostic,
};

/// Check a program using the native target layout. The caller owns the result.
pub fn checkScalarFile(
    allocator: std.mem.Allocator,
    forest: *const Ast.Forest,
) std.mem.Allocator.Error!ScalarFileCheck {
    return checkScalarFileForTarget(allocator, forest, .native);
}

pub fn checkScalarFileForTarget(
    allocator: std.mem.Allocator,
    forest: *const Ast.Forest,
    target: records.TargetLayout,
) std.mem.Allocator.Error!ScalarFileCheck {
    return checkFileWithEvaluator(allocator, forest, target, null, &.{});
}

pub const ConstantEvaluator = struct {
    context: ?*const anyopaque = null,
    evaluate: *const fn (
        ?*const anyopaque,
        std.mem.Allocator,
        std.mem.Allocator,
        *const Ast.Forest,
        ScalarFile,
        Ast.NodeId,
        ProcedurePreparation,
    ) anyerror!Value,
};

pub const ProcedurePreparation = struct {
    context: *anyopaque,
    prepare: *const fn (*anyopaque, Ast.NodeId) error{ InvalidScalar, OutOfMemory }!void,
    layout_size: ?*const fn (*anyopaque, []const u8, Ast.NodeId) error{ InvalidScalar, OutOfMemory }!usize = null,
    construct_record: ?*const fn (*anyopaque, Ast.NodeId, []const Value) error{ InvalidScalar, OutOfMemory }!records.TypeId = null,
    construct_anon_record: ?*const fn (*anyopaque, Ast.NodeId, []const ScalarType) error{ InvalidScalar, OutOfMemory }!records.TypeId = null,
    intern_slice: ?*const fn (*anyopaque, Ast.NodeId, records.TypeId) error{ InvalidScalar, OutOfMemory }!records.TypeId = null,
    intern_pointer: ?*const fn (*anyopaque, Ast.NodeId, bool, records.TypeId) error{ InvalidScalar, OutOfMemory }!records.TypeId = null,
    intern_array: ?*const fn (*anyopaque, Ast.NodeId, records.TypeId, u32) error{ InvalidScalar, OutOfMemory }!records.TypeId = null,
    type_table: ?*const fn (*anyopaque) records.TypeTable = null,
};

pub fn checkFileWithEvaluator(
    allocator: std.mem.Allocator,
    forest: *const Ast.Forest,
    target: records.TargetLayout,
    evaluator: ?ConstantEvaluator,
    external_names: []const []const u8,
) std.mem.Allocator.Error!ScalarFileCheck {
    return checkFile(allocator, forest, target, evaluator, external_names, .full);
}

pub const CheckMode = enum { full, layouts };

pub fn checkFile(
    allocator: std.mem.Allocator,
    forest: *const Ast.Forest,
    target: records.TargetLayout,
    evaluator: ?ConstantEvaluator,
    external_names: []const []const u8,
    mode: CheckMode,
) std.mem.Allocator.Error!ScalarFileCheck {
    var globals: TopLevelNames = .{};
    defer globals.deinit(allocator);
    if (try globals.collect(allocator, forest)) |duplicate|
        return .{ .resolution_error = .{ .duplicate_name = duplicate } };

    var succeeded = false;
    const bindings = try allocPerFile(?Ast.NodeId, allocator, forest, null);
    defer if (!succeeded) freePerFile(allocator, bindings);
    const types = try allocPerFile(?ScalarType, allocator, forest, null);
    defer if (!succeeded) freePerFile(allocator, types);
    const constants = try allocPerFile(?Value, allocator, forest, null);
    defer if (!succeeded) freePerFile(allocator, constants);
    const field_indices = try allocPerFile(?usize, allocator, forest, null);
    defer if (!succeeded) freePerFile(allocator, field_indices);
    const coercions = try allocPerFile(Coercion, allocator, forest, .{});
    defer if (!succeeded) freePerFile(allocator, coercions);
    const evaluating = try allocPerFile(bool, allocator, forest, false);
    defer freePerFile(allocator, evaluating);
    const local_taint = try allocPerFile(bool, allocator, forest, false);
    defer freePerFile(allocator, local_taint);
    const signature_states = try allocPerFile(ScalarChecker.ProcedureState, allocator, forest, .pending);
    defer freePerFile(allocator, signature_states);
    const procedure_states = try allocPerFile(ScalarChecker.ProcedureState, allocator, forest, .pending);
    defer freePerFile(allocator, procedure_states);
    const externals = try allocPerFile(bool, allocator, forest, false);
    defer if (!succeeded) freePerFile(allocator, externals);
    const comptime_procs = try allocPerFile(bool, allocator, forest, false);
    defer freePerFile(allocator, comptime_procs);

    var module_declarations: std.ArrayList(Ast.NodeId) = .empty;
    defer module_declarations.deinit(allocator);
    for (0..forest.fileCount()) |file| {
        for (forest.children(forest.root(@intCast(file)))) |node| {
            if (forest.tag(node) != .import_decl) try module_declarations.append(allocator, node);
        }
    }
    const declarations = module_declarations.items;
    var record_declarations: std.ArrayList(Ast.NodeId) = .empty;
    defer record_declarations.deinit(allocator);
    var enum_declarations: std.ArrayList(Ast.NodeId) = .empty;
    defer enum_declarations.deinit(allocator);
    var checker: ScalarChecker = .{
        .forest = forest,
        .bindings = bindings,
        .types = types,
        .constants = constants,
        .field_indices = field_indices,
        .coercions = coercions,
        .evaluating = evaluating,
        .local_taint = local_taint,
        .allocator = allocator,
        .target = target,
        .evaluator = evaluator,
        .signature_states = signature_states,
        .procedure_states = procedure_states,
        .externals = externals,
        .comptime_procs = comptime_procs,
    };
    for (declarations) |declaration| {
        // Compile-time blocks are executed by the generation pipeline, not
        // checked as runtime declarations.
        if (forest.tag(declaration) == .comptime_decl) continue;
        if (forest.tag(declaration) != .named_decl)
            return .{ .type_error = .{ .span = forest.span(declaration), .kind = .unsupported_syntax } };
        const definition = forest.child(declaration);
        if (forest.isTest(declaration) and forest.tag(definition) != .procedure)
            return .{ .type_error = .{ .span = forest.span(declaration), .kind = .invalid_test } };
        if (forest.isExtern(declaration)) {
            externals[definition.file][definition.index] = true;
            procedure_states[definition.file][definition.index] = .ready;
        }
        if (forest.isComptime(declaration) and forest.tag(definition) == .procedure)
            comptime_procs[definition.file][definition.index] = true;
        switch (forest.tag(definition)) {
            .procedure => {},
            .struct_type => try record_declarations.append(allocator, declaration),
            .enum_type => {
                try enum_declarations.append(allocator, declaration);
                try record_declarations.append(allocator, declaration);
            },
            else => {},
        }
    }
    defer checker.computed_record_ids.deinit(allocator);
    defer checker.anon_record_ids.deinit(allocator);
    var record_arena = std.heap.ArenaAllocator.init(allocator);
    defer if (!succeeded) record_arena.deinit();
    const layout_allocator = if (mode == .layouts) allocator else record_arena.allocator();
    checker.constant_allocator = layout_allocator;
    for (external_names) |name| {
        const declaration = globals.lookup(name) orelse {
            return .{ .type_error = .{ .span = forest.span(forest.root(0)), .kind = .invalid_external } };
        };
        if (forest.tag(forest.child(declaration)) != .procedure) return .{ .type_error = .{
            .span = forest.span(declaration),
            .kind = .invalid_external,
        } };
        const definition = forest.child(declaration);
        const parts = forest.children(definition);
        if (forest.children(parts[parts.len - 1]).len != 0) return .{ .type_error = .{
            .span = forest.span(declaration),
            .kind = .invalid_external,
        } };
        externals[definition.file][definition.index] = true;
        procedure_states[definition.file][definition.index] = .ready;
    }

    var resolver: Resolver = .{ .allocator = allocator, .forest = forest, .globals = &globals, .bindings = bindings };
    defer resolver.locals.deinit(allocator);
    var failure_node = forest.root(0);
    checker.layout_resolver = &resolver;
    const computed_fields: records.FieldTypeResolver = .{
        .context = &checker,
        .resolve = ScalarChecker.resolveComputedField,
        .array_length = ScalarChecker.resolveArrayLength,
        .resolve_named = ScalarChecker.resolveNamedType,
    };
    const record_types = records.checkTypesWithResolver(
        layout_allocator,
        target,
        forest,
        record_declarations.items,
        &failure_node,
        mode == .full,
        computed_fields,
    ) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        if (checker.layout_resolution_error) |problem| return .{ .resolution_error = problem };
        if (err == error.InvalidComputedFieldType) return .{ .type_error = checker.diagnostic };
        return .{ .type_error = .{
            .span = forest.span(failure_node),
            .kind = switch (err) {
                error.DuplicateVariant => .duplicate_variant,
                error.DuplicatePayloadName => .duplicate_payload_name,
                error.InvalidArrayLength => .invalid_array_length,
                else => .invalid_record,
            },
            .record_error = err,
        } };
    };
    checker.layout_resolver = null;
    checker.record_types = record_types;

    if (mode == .full) {
        checker.collectEnums(enum_declarations.items) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidScalar => return .{ .type_error = checker.diagnostic },
        };
        resolver.locals.clearRetainingCapacity();
        for (declarations) |declaration| {
            if (forest.tag(declaration) == .comptime_decl) continue;
            const definition = forest.child(declaration);
            const definition_tag = forest.tag(definition);
            if (definition_tag == .procedure or definition_tag == .struct_type or definition_tag == .enum_type) continue;
            if (try resolver.resolveExpr(definition)) |diagnostic|
                return .{ .resolution_error = diagnostic };
        }
        for (declarations) |declaration| {
            const definition = forest.child(declaration);
            if (forest.tag(definition) != .procedure) continue;
            if (try resolver.resolveBody(definition)) |diagnostic|
                return .{ .resolution_error = diagnostic };
        }
        for (declarations) |declaration| {
            const procedure = forest.child(declaration);
            if (forest.tag(procedure) != .procedure) continue;
            checker.ensureSignature(procedure, procedure) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.InvalidScalar => return .{ .type_error = checker.diagnostic },
            };
            if (forest.isTest(declaration)) {
                const parts = forest.children(procedure);
                const result = if (parts.len == 3) types[parts[1].file][parts[1].index] else null;
                if (forest.children(parts[0]).len != 0 or externals[procedure.file][procedure.index] or
                    result == null or (result.? != .boolean and (result.? != .fallible or result.?.fallible != .boolean)))
                    return .{ .type_error = .{ .span = forest.span(declaration), .kind = .invalid_test } };
            }
        }
        for (declarations) |declaration| {
            if (forest.tag(declaration) == .comptime_decl) continue;
            const tag = forest.tag(forest.child(declaration));
            if (tag == .procedure or tag == .struct_type or tag == .enum_type) continue;
            _ = checker.namedValue(declaration, declaration) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.InvalidScalar => return .{ .type_error = checker.diagnostic },
            };
        }
        for (declarations) |declaration| {
            const procedure = forest.child(declaration);
            if (forest.tag(procedure) != .procedure) continue;
            checker.ensureProcedure(procedure) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.InvalidScalar => return .{ .type_error = checker.diagnostic },
            };
        }
    }

    // The checker's per-file tables become the result's storage directly; the
    // outer slice-of-slices arrays themselves are freed on success below
    // (their inner slices move into the result).
    const files = try allocator.alloc(ScalarFile.File, forest.fileCount());
    for (0..forest.fileCount()) |file| {
        files[file] = .{
            .bindings = bindings[file],
            .types = types[file],
            .coercions = coercions[file],
            .constants = constants[file],
            .field_indices = field_indices[file],
            .externals = externals[file],
        };
    }
    succeeded = true;
    allocator.free(bindings);
    allocator.free(types);
    allocator.free(constants);
    allocator.free(field_indices);
    allocator.free(coercions);
    allocator.free(externals);
    return .{ .file = .{
        .files = files,
        .enums = checker.enums,
        .record_types = checker.record_types,
        .record_arena = if (mode == .full) record_arena else null,
    } };
}

/// Check a resolved scalar procedure. The caller owns the returned types.
pub fn checkScalarProcedure(
    allocator: std.mem.Allocator,
    forest: *const Ast.Forest,
    procedure: Ast.NodeId,
    bindings: [][]?Ast.NodeId,
) std.mem.Allocator.Error!ScalarCheck {
    const types = try allocPerFile(?ScalarType, allocator, forest, null);
    var checker: ScalarChecker = .{ .forest = forest, .bindings = bindings, .types = types, .allocator = allocator };
    checker.checkProcedure(procedure) catch |err| {
        freePerFile(allocator, types);
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return .{ .diagnostic = checker.diagnostic };
    };
    return .{ .types = types };
}

const AnonRecordKey = struct {
    fields: []const records.FieldSpec,

    const Context = struct {
        pub fn hash(_: Context, key: AnonRecordKey) u64 {
            var hasher = std.hash.Wyhash.init(0);
            for (key.fields) |field| {
                std.hash.autoHash(&hasher, field.type_id);
                std.hash.autoHash(&hasher, field.name.len);
                hasher.update(field.name);
            }
            return hasher.final();
        }

        pub fn eql(_: Context, left: AnonRecordKey, right: AnonRecordKey) bool {
            if (left.fields.len != right.fields.len) return false;
            for (left.fields, right.fields) |a, b| {
                if (a.type_id != b.type_id or !std.mem.eql(u8, a.name, b.name)) return false;
            }
            return true;
        }
    };
};

const ComputedRecordKey = struct {
    constructor: Ast.NodeId,
    fields: []const records.FieldSpec,

    const Context = struct {
        pub fn hash(_: Context, key: ComputedRecordKey) u64 {
            var hasher = std.hash.Wyhash.init(0);
            std.hash.autoHash(&hasher, key.constructor);
            for (key.fields) |field| {
                std.hash.autoHash(&hasher, field.type_id);
                std.hash.autoHash(&hasher, field.name.len);
                hasher.update(field.name);
            }
            return hasher.final();
        }

        pub fn eql(_: Context, left: ComputedRecordKey, right: ComputedRecordKey) bool {
            if (!std.meta.eql(left.constructor, right.constructor) or left.fields.len != right.fields.len) return false;
            for (left.fields, right.fields) |a, b| {
                if (a.type_id != b.type_id or !std.mem.eql(u8, a.name, b.name)) return false;
            }
            return true;
        }
    };
};

const ScalarChecker = struct {
    forest: *const Ast.Forest,
    bindings: [][]?Ast.NodeId,
    types: [][]?ScalarType,
    constants: ?[][]?Value = null,
    field_indices: ?[][]?usize = null,
    record_types: records.TypeTable = .{ .records = &.{}, .pointers = &.{} },
    target: records.TargetLayout = .native,
    computed_records: std.ArrayList(records.Descriptor) = .empty,
    computed_record_ids: std.HashMapUnmanaged(ComputedRecordKey, records.TypeId, ComputedRecordKey.Context, 80) = .empty,
    /// Structural cache for anonymous record types: identical field lists
    /// (from any site) share one computed record id.
    anon_record_ids: std.HashMapUnmanaged(AnonRecordKey, records.TypeId, AnonRecordKey.Context, 80) = .empty,
    evaluating: ?[][]bool = null,
    /// Per-declaration taint for references derived from a local's storage (`&local`,
    /// `&local.field`, local array views). Tainted references may be borrowed as call
    /// arguments but must not escape through a return or a store into an aggregate or
    /// container; see `derivedReference`.
    local_taint: ?[][]bool = null,
    constant_depth: usize = 0,
    diagnostic: ScalarDiagnostic = undefined,
    return_type: ?ScalarType = null,
    loop_depth: usize = 0,
    inside_defer: bool = false,
    allocator: std.mem.Allocator = undefined,
    constant_allocator: std.mem.Allocator = undefined,
    evaluator: ?ConstantEvaluator = null,
    layout_resolver: ?*Resolver = null,
    layout_resolution_error: ?ResolutionDiagnostic = null,
    active_layouts: ?*records.RecordLayouts = null,
    computed_field_depth: usize = 0,
    allow_type_values: bool = false,
    coercions: ?[][]Coercion = null,
    signature_states: [][]ProcedureState = &.{},
    signature_depth: usize = 0,
    procedure_states: [][]ProcedureState = &.{},
    externals: [][]bool = &.{},
    /// Per-definition flags for `comptime`-marked procedures (checker-local;
    /// not transferred into ScalarFile results).
    comptime_procs: [][]bool = &.{},
    enums: []const EnumDescriptor = &.{},

    const ProcedureState = enum { pending, checking, ready };
    const Error = error{ InvalidScalar, OutOfMemory };
    const default_integer: ScalarType = .{ .integer = .i64 };

    fn fail(self: *ScalarChecker, node: Ast.NodeId, kind: @FieldType(ScalarDiagnostic, "kind")) Error {
        self.diagnostic = .{ .span = self.forest.span(node), .kind = kind };
        return error.InvalidScalar;
    }

    fn ensureSignature(self: *ScalarChecker, procedure: Ast.NodeId, use: Ast.NodeId) Error!void {
        // The standalone scalar checker collects its signatures before checking the body.
        if (self.signature_states.len == 0) return;
        switch (self.signature_states[procedure.file][procedure.index]) {
            .ready => return,
            .checking => return self.fail(use, .signature_cycle),
            .pending => {},
        }
        if (self.signature_depth == 128) return self.fail(use, .signature_dependency_limit);
        self.signature_states[procedure.file][procedure.index] = .checking;
        self.signature_depth += 1;
        defer self.signature_depth -= 1;
        if (self.layout_resolver) |resolver| {
            if (try resolver.resolveSignature(procedure)) |problem| {
                self.layout_resolution_error = problem;
                return error.InvalidScalar;
            }
        }
        try self.collectSignature(procedure);
        self.signature_states[procedure.file][procedure.index] = .ready;
    }

    fn ensureProcedure(self: *ScalarChecker, procedure: Ast.NodeId) Error!void {
        try self.ensureSignature(procedure, procedure);
        switch (self.procedure_states[procedure.file][procedure.index]) {
            .ready => return,
            .checking => return self.fail(procedure, .constant_cycle),
            .pending => {},
        }
        const return_type = self.return_type;
        const loop_depth = self.loop_depth;
        const inside_defer = self.inside_defer;
        defer {
            self.return_type = return_type;
            self.loop_depth = loop_depth;
            self.inside_defer = inside_defer;
        }
        self.loop_depth = 0;
        self.inside_defer = false;
        self.procedure_states[procedure.file][procedure.index] = .checking;
        if (self.layout_resolver) |resolver| {
            if (try resolver.resolveBody(procedure)) |problem| {
                self.layout_resolution_error = problem;
                return error.InvalidScalar;
            }
        }
        try self.checkBody(procedure);
        self.procedure_states[procedure.file][procedure.index] = .ready;
    }

    fn prepareProcedure(context: *anyopaque, procedure: Ast.NodeId) Error!void {
        const self: *ScalarChecker = @ptrCast(@alignCast(context));
        return self.ensureProcedure(procedure);
    }

    fn children(self: *const ScalarChecker, node: Ast.NodeId) []const Ast.NodeId {
        return self.forest.children(node);
    }

    fn spelling(self: *const ScalarChecker, node: Ast.NodeId) []const u8 {
        return self.forest.tokenText(nameToken(self.forest, node));
    }

    fn annotation(self: *ScalarChecker, node: Ast.NodeId) Error!ScalarType {
        if (self.forest.tag(node) == .anon_record_type) return self.anonRecordType(node);
        const token = self.forest.mainToken(node);
        switch (self.forest.tag(node)) {
            .type_slice, .type_array, .type_pointer, .type_many_pointer => |tag| {
                if (node.file < self.record_types.annotation_types.len and node.index < self.record_types.annotation_types[node.file].len) {
                    if (self.record_types.annotation_types[node.file][node.index]) |id| {
                        return switch (tag) {
                            .type_slice => .{ .slice = id },
                            .type_array => .{ .array = id },
                            .type_pointer => .{ .pointer = id },
                            .type_many_pointer => .{ .many_pointer = id },
                            else => unreachable,
                        };
                    }
                }
                // Fallback for composites the layout pass couldn't resolve
                // (e.g. [2]T with a type-parameter element): resolve the
                // element through the checker and intern here.
                return switch (tag) {
                    .type_slice => blk: {
                        const elem_ty = try self.checkAnnotation(self.forest.child(node));
                        const elem_id = try self.typeIdForCreate(node, elem_ty);
                        break :blk .{ .slice = try internSliceType(self, node, elem_id) };
                    },
                    .type_pointer, .type_many_pointer => blk: {
                        const elem_ty = try self.checkAnnotation(self.forest.child(node));
                        const elem_id = try self.typeIdForCreate(node, elem_ty);
                        const id = try internPointerType(self, node, tag == .type_many_pointer, elem_id);
                        break :blk if (tag == .type_many_pointer) .{ .many_pointer = id } else .{ .pointer = id };
                    },
                    .type_array => blk: {
                        const length_node, const element_node = self.forest.pair(node);
                        const len = (try self.evaluateArrayLength(length_node)) orelse
                            return self.fail(length_node, .invalid_array_length);
                        const elem_ty = try self.checkAnnotation(element_node);
                        const elem_id = try self.typeIdForCreate(element_node, elem_ty);
                        break :blk .{ .array = try internArrayType(self, node, elem_id, len) };
                    },
                    else => unreachable,
                };
            },
            .type_optional => {
                const child = try self.annotation(self.forest.child(node));
                return .{ .optional = child.primitive() orelse return self.fail(node, .unsupported_syntax) };
            },
            .type_error_union => {
                const child = try self.annotation(self.forest.child(node));
                if (child == .optional) return .{ .fallible_optional = child.optional };
                return .{ .fallible = child.primitive() orelse return self.fail(node, .unsupported_syntax) };
            },
            .type_named => {},
            else => return self.fail(node, .unsupported_syntax),
        }
        const key = self.forest.scopedPath(token, self.forest.tokenData(node)) orelse return self.fail(node, .unsupported_syntax);
        if (self.forest.tokenData(node).index == token.index + 1) {
            if (std.mem.eql(u8, key.name, "type")) return .meta_type;
            if (builtinType(key.name)) |ty| return ty;
        }
        if (self.record_types.namedRecord(key)) |id| return .{ .record = id };
        for (self.enums) |descriptor| {
            if (self.forest.nodeModule(descriptor.declaration) == key.module and std.mem.eql(u8, key.name, descriptor.name))
                return .{ .enumeration = descriptor.type_id };
        }
        const alias_ty = (try self.typeAlias(node)) orelse return self.fail(node, .unsupported_syntax);
        // Computed wrapper aliases (optional_type/fallible_type) need
        // their layout interned for the backends; source-written ?T/!T
        // annotations were already interned by the layouts pass.
        if (alias_ty == .optional or alias_ty == .fallible or alias_ty == .fallible_optional)
            _ = try self.typeIdForCreate(node, alias_ty);
        return alias_ty;
    }

    fn typeAlias(self: *ScalarChecker, node: Ast.NodeId) Error!?ScalarType {
        const declaration = self.bindings[node.file][node.index] orelse return null;
        if (!self.isConstant(declaration)) return null;
        const value = try self.namedValue(declaration, node);
        return if (value == .type_value) value.type_value else null;
    }

    fn checkAnnotation(self: *ScalarChecker, node: Ast.NodeId) Error!ScalarType {
        if (self.forest.tag(node) != .call) return self.annotation(node);
        if (self.evaluator == null) return self.fail(node, .unsupported_syntax);
        const return_type = self.return_type;
        const loop_depth = self.loop_depth;
        const inside_defer = self.inside_defer;
        const allow_type_values = self.allow_type_values;
        defer {
            self.return_type = return_type;
            self.loop_depth = loop_depth;
            self.inside_defer = inside_defer;
            self.allow_type_values = allow_type_values;
        }
        self.return_type = null;
        self.loop_depth = 0;
        self.inside_defer = false;
        self.allow_type_values = true;
        _ = try self.checkExpr(node, .meta_type);
        const value = try self.evaluateCheckedExpression(node);
        if (value != .type_value) return self.fail(node, .compile_time_type_required);
        if (value.type_value == .optional or value.type_value == .fallible or value.type_value == .fallible_optional)
            _ = try self.typeIdForCreate(node, value.type_value);
        return value.type_value;
    }

    fn resolveArrayLength(
        context: *anyopaque,
        layouts: *records.RecordLayouts,
        node: Ast.NodeId,
    ) records.RecordLayouts.LayoutError!u32 {
        const self: *ScalarChecker = @ptrCast(@alignCast(context));
        if (self.computed_field_depth == 128) return error.RecordLayoutDepthExceeded;
        self.computed_field_depth += 1;
        const previous = self.active_layouts;
        self.active_layouts = layouts;
        defer {
            self.active_layouts = previous;
            self.computed_field_depth -= 1;
        }
        const resolver = self.layout_resolver.?;
        resolver.locals.clearRetainingCapacity();
        if (try resolver.resolveExpr(node)) |problem| {
            self.layout_resolution_error = problem;
            return error.InvalidComputedFieldType;
        }
        const value = self.evaluateArrayLength(node) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidScalar => return error.InvalidComputedFieldType,
        };
        return value orelse {
            layouts.failure_node.* = node;
            return error.InvalidArrayLength;
        };
    }

    fn evaluateArrayLength(self: *ScalarChecker, node: Ast.NodeId) Error!?u32 {
        if (try self.untypedInteger(node)) |value| return std.math.cast(u32, value);
        if (try self.checkExpr(node, null) != .integer) return null;
        const value = try self.evaluateCheckedExpression(node);
        return std.math.cast(u32, value.integer);
    }

    /// Resolve a type_named node that names no written declaration:
    /// type-valued constants (computed aliases like `StringU64Map`) are
    /// evaluated and their TypeId returned (and cached by the caller).
    fn resolveNamedType(
        context: *anyopaque,
        layouts: *records.RecordLayouts,
        node: Ast.NodeId,
    ) records.RecordLayouts.LayoutError!?records.TypeId {
        const self: *ScalarChecker = @ptrCast(@alignCast(context));
        // Layout resolution runs before the resolver pass populates
        // bindings, so look the name up in the resolver's globals directly.
        const resolver = self.layout_resolver orelse return null;
        const start = self.forest.mainToken(node);
        const end = self.forest.tokenData(node);
        const key = self.forest.scopedPath(start, end) orelse return null;
        const binding = resolver.globals.lookupScoped(key) orelse return null;
        if (!self.forest.isVisibleFrom(binding, self.forest.nodeModule(node))) return null;
        if (self.forest.tag(binding) != .named_decl) return null;
        const definition = self.forest.child(binding);
        switch (self.forest.tag(definition)) {
            .procedure, .struct_type, .enum_type => return null,
            else => {},
        }
        const previous = self.active_layouts;
        self.active_layouts = layouts;
        defer self.active_layouts = previous;
        const value = self.namedValue(binding, node) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidScalar => return error.InvalidComputedFieldType,
        };
        if (value != .type_value) return null;
        // Wrapper type values (optional_type/fallible_type aliases) have
        // no primitive TypeId: intern the wrapper so its layout exists in
        // the type table the backends consume.
        switch (value.type_value) {
            .optional => |payload| {
                const payload_id = typeIdOf(payload.scalar()) orelse return null;
                return layouts.internWrapper(.{ .kind = .optional, .payload = payload_id }) catch |err| {
                    if (err == error.OutOfMemory) return error.OutOfMemory;
                    return null;
                };
            },
            .fallible => |payload| {
                const payload_id = typeIdOf(payload.scalar()) orelse return null;
                return layouts.internWrapper(.{ .kind = .fallible, .payload = payload_id }) catch |err| {
                    if (err == error.OutOfMemory) return error.OutOfMemory;
                    return null;
                };
            },
            .fallible_optional => |payload| {
                const payload_id = typeIdOf(payload.scalar()) orelse return null;
                const inner = layouts.internWrapper(.{ .kind = .optional, .payload = payload_id }) catch |err| {
                    if (err == error.OutOfMemory) return error.OutOfMemory;
                    return null;
                };
                return layouts.internWrapper(.{ .kind = .fallible, .payload = inner }) catch |err| {
                    if (err == error.OutOfMemory) return error.OutOfMemory;
                    return null;
                };
            },
            else => return typeIdOf(value.type_value),
        }
    }

    fn resolveComputedField(
        context: *anyopaque,
        layouts: *records.RecordLayouts,
        node: Ast.NodeId,
    ) records.RecordLayouts.LayoutError!records.TypeId {
        const self: *ScalarChecker = @ptrCast(@alignCast(context));
        if (self.computed_field_depth == 128) return error.RecordLayoutDepthExceeded;
        self.computed_field_depth += 1;
        const previous = self.active_layouts;
        self.active_layouts = layouts;
        defer {
            self.active_layouts = previous;
            self.computed_field_depth -= 1;
        }
        const resolver = self.layout_resolver.?;
        resolver.locals.clearRetainingCapacity();
        if (try resolver.resolveExpr(node)) |problem| {
            self.layout_resolution_error = problem;
            return error.InvalidComputedFieldType;
        }
        const ty = self.checkAnnotation(node) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidScalar => return error.InvalidComputedFieldType,
        };
        return internComputedType(layouts, ty) catch |err| {
            if (err == error.UnsupportedFieldType) {
                self.diagnostic = .{ .span = self.forest.span(node), .kind = .invalid_record, .record_error = err };
                return error.InvalidComputedFieldType;
            }
            return err;
        };
    }

    fn internComputedType(layouts: *records.RecordLayouts, ty: ScalarType) records.RecordLayouts.LayoutError!records.TypeId {
        return switch (ty) {
            .unit => .unit,
            .boolean => .boolean,
            .string => .string,
            .integer => |kind| std.meta.stringToEnum(records.TypeId, @tagName(kind)).?,
            .float => |kind| std.meta.stringToEnum(records.TypeId, @tagName(kind)).?,
            .record => |id| id,
            .optional, .fallible => |payload| try layouts.internWrapper(.{
                .kind = if (ty == .optional) .optional else .fallible,
                .payload = try internComputedType(layouts, payload.scalar()),
            }),
            .fallible_optional => |payload| try layouts.internWrapper(.{
                .kind = .fallible,
                .payload = try internComputedType(layouts, .{ .optional = payload }),
            }),
            else => error.UnsupportedFieldType,
        };
    }

    fn computedLayoutSize(context: *anyopaque, name: []const u8, node: Ast.NodeId) Error!usize {
        const self: *ScalarChecker = @ptrCast(@alignCast(context));
        if (self.active_layouts) |layouts| {
            const layout = layouts.namedLayout(.{ .module = self.forest.nodeModule(node), .name = name }) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.InvalidComputedFieldType => return error.InvalidScalar,
                error.RecursiveRecordLayout => return self.fail(node, .layout_dependency_cycle),
                else => {
                    const failure = self.fail(node, .invalid_record);
                    self.diagnostic.record_error = err;
                    return failure;
                },
            };
            return layout.size;
        }
        // Outside layout resolution (e.g. folding a comptime proc call
        // from a runtime body), answer from the semantic type table,
        // whose sizes are already computed.
        const module = self.forest.nodeModule(node);
        for (self.record_types.records) |descriptor| {
            if (descriptor.module == module and std.mem.eql(u8, descriptor.name, name))
                return descriptor.size;
        }
        if (std.mem.eql(u8, name, "string")) return 2 * self.target.pointer_size;
        const primitive_id: ?records.TypeId = if (std.mem.eql(u8, name, "bool"))
            .boolean
        else
            std.meta.stringToEnum(records.TypeId, name);
        if (primitive_id) |id| {
            if (@backingInt(id) < @backingInt(records.TypeId.record))
                return self.target.primitive(id).size;
        }
        return self.fail(node, .compile_time_type_required);
    }

    fn validFieldName(name: []const u8) bool {
        if (name.len == 0 or std.mem.eql(u8, name, "_")) return false;
        if (!std.ascii.isAlphabetic(name[0]) and name[0] != '_') return false;
        for (name[1..]) |byte| {
            if (!std.ascii.isAlphanumeric(byte) and byte != '_') return false;
        }
        return @import("tokenizer.zig").Token.getKeyword(name) == null;
    }

    fn constructRecord(context: *anyopaque, node: Ast.NodeId, arguments: []const Value) Error!records.TypeId {
        const self: *ScalarChecker = @ptrCast(@alignCast(context));

        const call = callSite(self.forest, node);
        const fields = try self.allocator.alloc(records.FieldSpec, arguments.len / 2);
        defer self.allocator.free(fields);
        var names: std.StringHashMapUnmanaged(void) = .empty;
        defer names.deinit(self.allocator);
        for (fields, 0..) |*field, index| {
            const name = arguments[index * 2].string;
            const name_node = call.arguments.at(index * 2);
            if (!validFieldName(name)) return self.fail(name_node, .invalid_computed_field_name);
            if ((try names.getOrPut(self.allocator, name)).found_existing)
                return self.fail(name_node, .duplicate_computed_field_name);
            const id: records.TypeId = switch (arguments[index * 2 + 1].type_value) {
                .optional => |payload| blk: {
                    const payload_id = typeIdOf(payload.scalar()) orelse
                        return self.fail(call.arguments.at(index * 2 + 1), .invalid_computed_field_type);
                    break :blk try self.internOptional(call.arguments.at(index * 2 + 1), payload_id);
                },
                .fallible => |payload| blk: {
                    const payload_id = typeIdOf(payload.scalar()) orelse
                        return self.fail(call.arguments.at(index * 2 + 1), .invalid_computed_field_type);
                    break :blk try self.internFallible(call.arguments.at(index * 2 + 1), payload_id);
                },
                else => typeIdOf(arguments[index * 2 + 1].type_value) orelse
                    return self.fail(call.arguments.at(index * 2 + 1), .invalid_computed_field_type),
            };
            field.* = .{ .name = name, .type_id = id };
        }

        const key: ComputedRecordKey = .{ .constructor = node, .fields = fields };
        if (self.computed_record_ids.get(key)) |id| return id;
        const allocator = self.constant_allocator;
        const saved_fields = try allocator.dupe(records.FieldSpec, fields);
        for (saved_fields) |*field| field.name = try allocator.dupe(u8, field.name);
        const id = self.appendComputedRecord(saved_fields) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.RecursiveRecordLayout => return self.fail(node, .layout_dependency_cycle),
            error.InvalidComputedFieldType => return error.InvalidScalar,
            else => {
                const failure = self.fail(node, .invalid_record);
                self.diagnostic.record_error = err;
                return failure;
            },
        };
        try self.computed_record_ids.put(self.allocator, .{ .constructor = node, .fields = saved_fields }, id);
        return id;
    }

    fn internSliceType(context: *anyopaque, node: Ast.NodeId, element: records.TypeId) Error!records.TypeId {
        const self: *ScalarChecker = @ptrCast(@alignCast(context));
        if (self.active_layouts) |layouts| {
            return layouts.internSlice(element) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {
                    const failure = self.fail(node, .invalid_computed_field_type);
                    self.diagnostic.record_error = err;
                    return failure;
                },
            };
        }
        for (self.record_types.slice_elements, 0..) |candidate, index| {
            if (candidate == element) return @fromBackingInt(records.slice_base + @as(u32, @intCast(index)));
        }
        // Semantic-phase fallback: append to the checker's table (the
        // computed-record append pattern), so novel slices intern fine.
        if (self.record_types.slice_elements.len >= records.array_base - records.slice_base)
            return self.fail(node, .invalid_computed_field_type);
        const grown = try self.constant_allocator.alloc(records.TypeId, self.record_types.slice_elements.len + 1);
        @memcpy(grown[0..self.record_types.slice_elements.len], self.record_types.slice_elements);
        grown[grown.len - 1] = element;
        self.record_types.slice_elements = grown;
        return @fromBackingInt(records.slice_base + @as(u32, @intCast(grown.len - 1)));
    }

    fn internPointerType(context: *anyopaque, node: Ast.NodeId, many: bool, pointee: records.TypeId) Error!records.TypeId {
        const self: *ScalarChecker = @ptrCast(@alignCast(context));
        const pointer: records.Pointer = .{ .kind = if (many) .many else .single, .pointee = pointee };
        if (self.active_layouts) |layouts| {
            return layouts.internPointer(pointer) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {
                    const failure = self.fail(node, .invalid_computed_field_type);
                    self.diagnostic.record_error = err;
                    return failure;
                },
            };
        }
        for (self.record_types.pointers, 0..) |candidate, index| {
            if (std.meta.eql(candidate, pointer)) return @fromBackingInt(records.pointer_base + @as(u32, @intCast(index)));
        }
        if (self.record_types.pointers.len >= records.slice_base - records.pointer_base)
            return self.fail(node, .invalid_computed_field_type);
        const grown = try self.constant_allocator.alloc(records.Pointer, self.record_types.pointers.len + 1);
        @memcpy(grown[0..self.record_types.pointers.len], self.record_types.pointers);
        grown[grown.len - 1] = pointer;
        self.record_types.pointers = grown;
        return @fromBackingInt(records.pointer_base + @as(u32, @intCast(grown.len - 1)));
    }

    fn internArrayType(context: *anyopaque, node: Ast.NodeId, element: records.TypeId, len: u32) Error!records.TypeId {
        const self: *ScalarChecker = @ptrCast(@alignCast(context));
        const array_ty: records.ArrayType = .{ .element = element, .len = len };
        if (self.active_layouts) |layouts| {
            return layouts.internArray(array_ty) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {
                    const failure = self.fail(node, .invalid_computed_field_type);
                    self.diagnostic.record_error = err;
                    return failure;
                },
            };
        }
        for (self.record_types.arrays, 0..) |candidate, index| {
            if (std.meta.eql(candidate.ty, array_ty)) return @fromBackingInt(records.array_base + @as(u32, @intCast(index)));
        }
        if (self.record_types.arrays.len >= records.wrapper_base - records.array_base)
            return self.fail(node, .invalid_computed_field_type);
        const slice_id = try internSliceType(context, node, element);
        const grown = try self.constant_allocator.alloc(records.ArrayLayout, self.record_types.arrays.len + 1);
        @memcpy(grown[0..self.record_types.arrays.len], self.record_types.arrays);
        grown[grown.len - 1] = .{ .ty = array_ty, .slice = slice_id };
        self.record_types.arrays = grown;
        return @fromBackingInt(records.array_base + @as(u32, @intCast(grown.len - 1)));
    }

    fn internOptional(self: *ScalarChecker, node: Ast.NodeId, payload: records.TypeId) Error!records.TypeId {
        return self.internWrapped(node, .optional, payload);
    }

    fn internFallible(self: *ScalarChecker, node: Ast.NodeId, payload: records.TypeId) Error!records.TypeId {
        return self.internWrapped(node, .fallible, payload);
    }

    fn internWrapped(self: *ScalarChecker, node: Ast.NodeId, kind: @FieldType(records.WrappedType, "kind"), payload: records.TypeId) Error!records.TypeId {
        const wrapped: records.WrappedType = .{ .kind = kind, .payload = payload };
        if (self.active_layouts) |layouts| {
            return layouts.internWrapper(wrapped) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {
                    const failure = self.fail(node, .invalid_computed_field_type);
                    self.diagnostic.record_error = err;
                    return failure;
                },
            };
        }
        for (self.record_types.wrappers, 0..) |candidate, index| {
            if (std.meta.eql(candidate.ty, wrapped)) return @fromBackingInt(records.wrapper_base + @as(u32, @intCast(index)));
        }
        if (self.record_types.wrappers.len > std.math.maxInt(u32) - records.wrapper_base)
            return self.fail(node, .invalid_computed_field_type);
        const grown = try self.constant_allocator.alloc(records.WrappedLayout, self.record_types.wrappers.len + 1);
        @memcpy(grown[0..self.record_types.wrappers.len], self.record_types.wrappers);
        grown[grown.len - 1] = records.layoutWrapperReady(self.target, self.record_types, wrapped) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                const failure = self.fail(node, .invalid_computed_field_type);
                self.diagnostic.record_error = err;
                return failure;
            },
        };
        self.record_types.wrappers = grown;
        return @fromBackingInt(records.wrapper_base + @as(u32, @intCast(grown.len - 1)));
    }

    fn typeIdForCreate(self: *ScalarChecker, node: Ast.NodeId, ty: ScalarType) Error!records.TypeId {
        if (typeIdOf(ty)) |id| return id;
        if (ty == .optional) {
            const payload_id = typeIdOf(ty.optional.scalar()) orelse
                return self.fail(node, .invalid_computed_field_type);
            return self.internOptional(node, payload_id);
        }
        if (ty == .fallible) {
            const payload_id = typeIdOf(ty.fallible.scalar()) orelse
                return self.fail(node, .invalid_computed_field_type);
            return self.internFallible(node, payload_id);
        }
        if (ty == .fallible_optional) {
            const payload_id = typeIdOf(ty.fallible_optional.scalar()) orelse
                return self.fail(node, .invalid_computed_field_type);
            const inner = try self.internOptional(node, payload_id);
            return self.internFallible(node, inner);
        }
        return self.fail(node, .invalid_computed_field_type);
    }

    /// Construct (or fetch from the structural cache) the computed record
    /// for an anonymous struct type node from already-resolved field types.
    fn anonRecordIdFromTypes(self: *ScalarChecker, node: Ast.NodeId, field_types: []const ScalarType) Error!records.TypeId {
        var fields: std.ArrayList(records.FieldSpec) = .empty;
        defer fields.deinit(self.allocator);
        var names: std.StringHashMapUnmanaged(void) = .empty;
        defer names.deinit(self.allocator);
        var field_index: usize = 0;
        for (self.children(node)) |child| {
            if (self.forest.tag(child) != .field) continue;
            const name = self.spelling(child);
            if (!validFieldName(name)) return self.fail(child, .invalid_computed_field_name);
            if ((try names.getOrPut(self.allocator, name)).found_existing)
                return self.fail(child, .duplicate_computed_field_name);
            const type_id = try self.typeIdForCreate(child, field_types[field_index]);
            field_index += 1;
            try fields.append(self.allocator, .{
                .name = try self.constant_allocator.dupe(u8, name),
                .type_id = type_id,
            });
        }
        const key: AnonRecordKey = .{ .fields = fields.items };
        if (self.anon_record_ids.get(key)) |existing| return existing;
        const saved = try self.constant_allocator.dupe(records.FieldSpec, fields.items);
        const id = self.appendComputedRecord(saved) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.RecursiveRecordLayout => return self.fail(node, .layout_dependency_cycle),
            error.InvalidComputedFieldType => return error.InvalidScalar,
            else => {
                const failure = self.fail(node, .invalid_record);
                self.diagnostic.record_error = err;
                return failure;
            },
        };
        try self.anon_record_ids.put(self.allocator, .{ .fields = saved }, id);
        return id;
    }

    fn constructAnonRecord(context: *anyopaque, node: Ast.NodeId, field_types: []const ScalarType) Error!records.TypeId {
        const self: *ScalarChecker = @ptrCast(@alignCast(context));
        return self.anonRecordIdFromTypes(node, field_types);
    }

    /// Resolve an anonymous struct type node to its computed record type.
    fn anonRecordType(self: *ScalarChecker, node: Ast.NodeId) Error!ScalarType {
        var field_types: std.ArrayList(ScalarType) = .empty;
        defer field_types.deinit(self.allocator);
        for (self.children(node)) |child| {
            if (self.forest.tag(child) != .field) continue;
            try field_types.append(self.allocator, try self.checkAnnotation(self.children(child)[self.children(child).len - 1]));
        }
        return .{ .record = try self.anonRecordIdFromTypes(node, field_types.items) };
    }

    fn appendComputedRecord(self: *ScalarChecker, fields: []const records.FieldSpec) records.RecordLayouts.LayoutError!records.TypeId {
        if (self.active_layouts) |layouts| return layouts.appendComputedRecord(fields);
        if (self.record_types.records.len >= @backingInt(records.TypeId.string) - @backingInt(records.TypeId.record))
            return error.TooManyTypes;
        const id = records.recordId(self.record_types.records.len);
        const allocator = self.constant_allocator;
        const descriptor = try records.layoutComputedRecord(allocator, self.target, self.record_types, fields);
        if (self.computed_records.items.len == 0)
            try self.computed_records.appendSlice(allocator, self.record_types.records);
        try self.computed_records.append(allocator, descriptor);
        self.record_types.records = self.computed_records.items;
        return id;
    }

    fn currentTypeTable(context: *anyopaque) records.TypeTable {
        const self: *ScalarChecker = @ptrCast(@alignCast(context));
        return self.record_types;
    }

    fn collectEnums(self: *ScalarChecker, declarations: []const Ast.NodeId) Error!void {
        const allocator = self.constant_allocator;
        const descriptors = try allocator.alloc(EnumDescriptor, declarations.len);
        for (declarations, descriptors, 0..) |declaration, *descriptor, index| {
            const name = self.spelling(declaration);
            if (std.mem.eql(u8, name, "bool") or std.mem.eql(u8, name, "string") or
                std.mem.eql(u8, name, "void") or std.meta.stringToEnum(IntegerType, name) != null or
                std.meta.stringToEnum(FloatType, name) != null)
                return self.fail(declaration, .invalid_record);
            descriptor.* = .{ .type_id = records.enumId(index), .name = name, .declaration = declaration, .variants = &.{} };
        }
        self.enums = descriptors;
        for (descriptors) |*descriptor| {
            const members = self.children(self.forest.child(descriptor.declaration));
            const variants = try allocator.alloc(EnumDescriptor.Variant, members.len);
            var names: std.StringHashMapUnmanaged(void) = .empty;
            defer names.deinit(self.allocator);
            for (members, variants) |member, *variant| {
                if (self.forest.tag(member) != .variant) return self.fail(member, .unsupported_syntax);
                const name = self.spelling(member);
                if ((try names.getOrPut(self.allocator, name)).found_existing)
                    return self.fail(member, .duplicate_variant);
                const parameters = self.children(member);
                const payload = try allocator.alloc(ScalarType, parameters.len);
                for (parameters, payload, 0..) |parameter, *ty, index| {
                    for (parameters[0..index]) |previous| {
                        if (std.mem.eql(u8, self.spelling(previous), self.spelling(parameter)))
                            return self.fail(parameter, .duplicate_payload_name);
                    }
                    ty.* = try self.annotation(self.forest.child(parameter));
                }
                variant.* = .{ .name = name, .payload = payload };
            }
            descriptor.variants = variants;
        }
    }

    fn checkVariant(self: *ScalarChecker, node: Ast.NodeId, name_node: Ast.NodeId, arguments: CallArguments, expected: ?ScalarType) Error!ScalarType {
        const ty = expected orelse return self.fail(name_node, .expected_enum_type);
        if (ty != .enumeration) return self.fail(name_node, .expected_enum_type);
        const descriptor = enumDescriptor(self.enums, ty.enumeration).?;
        const name = self.memberName(name_node);
        for (descriptor.variants, 0..) |variant, index| {
            if (!std.mem.eql(u8, name, variant.name)) continue;
            if (arguments.len() != variant.payload.len) {
                const err = self.fail(node, .argument_count);
                self.diagnostic.argument_counts = .{ .expected = variant.payload.len, .actual = arguments.len() };
                return err;
            }
            for (variant.payload, 0..) |arg_type, argument| {
                _ = try self.checkExpr(arguments.at(argument), arg_type);
                try self.checkNotEscaping(arguments.at(argument));
            }
            self.field_indices.?[node.file][node.index] = index;
            return ty;
        }
        return self.fail(name_node, .unknown_variant);
    }

    fn collectSignature(self: *ScalarChecker, procedure: Ast.NodeId) Error!void {
        const parts = self.children(procedure);
        for (self.children(parts[0])) |parameter| {
            self.types[parameter.file][parameter.index] = try self.checkAnnotation(self.forest.child(parameter));
        }
        if (parts.len == 3) {
            const node = self.forest.child(parts[1]);
            const token = self.forest.mainToken(node);
            if (self.forest.tag(node) == .type_named and self.forest.tokenData(node).index == token.index + 1 and
                std.mem.eql(u8, self.spelling(node), "void")) return;
            self.types[parts[1].file][parts[1].index] = try self.checkAnnotation(node);
        }
    }

    fn checkProcedure(self: *ScalarChecker, procedure: Ast.NodeId) Error!void {
        try self.collectSignature(procedure);
        for (self.bindings) |entries| {
            for (entries) |binding| {
                const declaration = binding orelse continue;
                if (self.forest.tag(declaration) != .named_decl) continue;
                const definition = self.forest.child(declaration);
                if (self.forest.tag(definition) != .procedure) continue;
                const parts = self.children(definition);
                const parameters = self.children(parts[0]);
                if (parameters.len != 0 and self.types[parameters[0].file][parameters[0].index] != null) continue;
                if (parts.len == 3 and self.types[parts[1].file][parts[1].index] != null) continue;
                try self.collectSignature(definition);
            }
        }
        try self.checkBody(procedure);
    }

    fn checkBody(self: *ScalarChecker, procedure: Ast.NodeId) Error!void {
        const parts = self.children(procedure);
        self.return_type = if (parts.len == 3) self.types[parts[1].file][parts[1].index] else null;
        const previous = self.allow_type_values;
        defer self.allow_type_values = previous;
        self.allow_type_values = self.return_type != null and self.return_type.? == .meta_type;
        for (self.children(parts[0])) |parameter| {
            if (self.types[parameter.file][parameter.index].? == .meta_type) self.allow_type_values = true;
        }
        // Comptime procedures may use layout_size/type values in their bodies
        // even with scalar signatures.
        if (procedure.file < self.comptime_procs.len and self.comptime_procs[procedure.file][procedure.index])
            self.allow_type_values = true;
        const completion = try self.checkBlock(parts[parts.len - 1], false, null);
        if (self.return_type != null and completion != .returns)
            return self.fail(procedure, .missing_return);
    }

    fn checkReturn(self: *ScalarChecker, statement: Ast.NodeId) Error!void {
        if (self.inside_defer) return self.fail(statement, .defer_control_transfer);
        const data = self.forest.data(statement);
        if (data == .none and self.return_type == null) return;
        if (data != .node or self.return_type == null) return self.fail(statement, .type_mismatch);
        _ = try self.checkExpr(self.forest.child(statement), self.return_type.?);
        if (self.derivedReference(self.forest.child(statement))) return self.fail(self.forest.child(statement), .local_reference_escape);
    }

    /// Whether evaluating `node` yields a reference (pointer, many-item pointer, or
    /// slice, possibly wrapped) whose storage belongs to a local activation.
    ///
    /// Lifetime rule: activation storage lives until the declaring procedure returns.
    /// A derived reference may be borrowed as a call argument or read locally, but it
    /// must not escape: returning it, or storing it into a record, enum payload, array
    /// element, slice element, field, or through another pointer is rejected. Reads
    /// that copy a scalar out of derived storage do not escape, so only reference-typed
    /// results propagate taint. References derived from parameters are not tainted:
    /// their storage belongs to the caller, whose arena controls the lifetime.
    /// `fill_slice` storage is caller-controlled allocation and is never tainted.
    /// Call results are tainted when a reference argument is, closing the path where a
    /// callee returns a borrowed activation reference to its caller.
    fn derivedReference(self: *const ScalarChecker, node: Ast.NodeId) bool {
        const taint = self.local_taint orelse return false;
        const expression = unwrapGroups(self.forest, node);
        const reference_result = blk: {
            const ty = self.types[expression.file][expression.index] orelse break :blk false;
            break :blk isReferenceType(ty);
        };
        return switch (self.forest.tag(expression)) {
            .identifier => blk: {
                const binding = self.bindings[expression.file][expression.index] orelse break :blk false;
                break :blk taint[binding.file][binding.index];
            },
            .address_of => self.placeDerived(self.forest.child(expression)),
            .field_access => reference_result and self.derivedReference(self.forest.child(expression)),
            .index => blk: {
                if (!reference_result) break :blk false;
                const base, const subscript = self.forest.pair(expression);
                if (self.forest.tag(unwrapGroups(self.forest, subscript)) == .range) {
                    // A view of a local array is activation storage. A subslice of a
                    // slice shares that slice's storage, tainted only if it is.
                    const base_type = self.types[unwrapGroups(self.forest, base).file][unwrapGroups(self.forest, base).index] orelse break :blk false;
                    break :blk (base_type == .array and self.placeDerived(base)) or self.derivedReference(base);
                }
                break :blk self.derivedReference(base);
            },
            .dereference => reference_result and self.derivedReference(self.forest.child(expression)),
            .try_expr => reference_result and self.derivedReference(self.forest.child(expression)),
            .recover => reference_result and blk: {
                const left, const fallback = self.forest.pair(expression);
                if (self.derivedReference(left)) break :blk true;
                break :blk switch (self.forest.tag(fallback)) {
                    .block => self.blockTailDerived(fallback),
                    .return_stmt => false,
                    else => self.derivedReference(fallback),
                };
            },
            .if_expr => blk: {
                const parts = self.children(expression);
                const then_index: usize = if (self.forest.tag(parts[1]) == .capture) 2 else 1;
                if (self.blockTailDerived(parts[then_index])) break :blk true;
                if (parts.len > then_index + 1) {
                    const alternative = parts[then_index + 1];
                    break :blk if (self.forest.tag(alternative) == .if_expr)
                        self.derivedReference(alternative)
                    else
                        self.blockTailDerived(alternative);
                }
                break :blk false;
            },
            .match_expr => blk: {
                for (self.children(expression)[1..]) |arm| {
                    const arm_parts = self.children(arm);
                    const body = arm_parts[arm_parts.len - 1];
                    if (self.forest.tag(body) == .block) {
                        if (self.blockTailDerived(body)) break :blk true;
                    } else if (self.derivedReference(body)) break :blk true;
                }
                break :blk false;
            },
            .call, .pipe => blk: {
                if (!reference_result) break :blk false;
                const site = callSite(self.forest, expression);
                if (self.isUnboundName(site.callee, "fill_slice")) break :blk false;
                // Argument 0 covers the pipe input, which the checker places first.
                for (0..site.arguments.len()) |index| {
                    if (self.derivedReference(site.arguments.at(index))) break :blk true;
                }
                break :blk false;
            },
            else => false,
        };
    }

    fn blockTailDerived(self: *const ScalarChecker, block: Ast.NodeId) bool {
        const statements = self.children(block);
        if (statements.len == 0) return false;
        const last = statements[statements.len - 1];
        if (self.forest.tag(last) != .block_tail) return false;
        return self.derivedReference(self.forest.child(last));
    }

    /// Whether addressing `place` yields activation storage: the place is a local
    /// variable or a field of one, an element of a local array, or rooted at a binding
    /// that already carries a derived reference. An element of a slice or many-item
    /// pointer instead lives in that value's storage, derived only if it is.
    fn placeDerived(self: *const ScalarChecker, place: Ast.NodeId) bool {
        const root = unwrapGroups(self.forest, place);
        return switch (self.forest.tag(root)) {
            .identifier => blk: {
                const binding = self.bindings[root.file][root.index] orelse break :blk false;
                if (self.forest.tag(binding) == .inferred_decl or self.forest.tag(binding) == .typed_decl) break :blk true;
                const taint = self.local_taint orelse break :blk false;
                break :blk taint[binding.file][binding.index];
            },
            .field_access => self.placeDerived(self.forest.child(root)),
            .index => blk: {
                const base = self.forest.pair(root)[0];
                const base_type = self.types[unwrapGroups(self.forest, base).file][unwrapGroups(self.forest, base).index] orelse break :blk false;
                break :blk if (base_type == .array)
                    self.placeDerived(base)
                else
                    self.derivedReference(base);
            },
            else => false,
        };
    }

    fn setReferenceTaint(self: *ScalarChecker, declaration: Ast.NodeId, initializer: Ast.NodeId) void {
        if (self.local_taint) |taint| taint[declaration.file][declaration.index] = self.derivedReference(initializer);
    }

    fn checkNotEscaping(self: *ScalarChecker, node: Ast.NodeId) Error!void {
        if (self.derivedReference(node)) return self.fail(node, .local_reference_escape);
    }

    const BlockResult = union(enum) { falls_through, returns, value: ScalarType };

    fn checkBlock(self: *ScalarChecker, block: Ast.NodeId, wants_value: bool, expected: ?ScalarType) Error!BlockResult {
        var returns = false;
        for (self.children(block)) |statement| {
            switch (self.forest.tag(statement)) {
                .inferred_decl => {
                    self.types[statement.file][statement.index] = try self.checkExpr(self.forest.child(statement), null);
                    self.setReferenceTaint(statement, self.forest.child(statement));
                },
                .typed_decl => {
                    const ty = try self.checkAnnotation(self.forest.pair(statement)[0]);
                    self.types[statement.file][statement.index] = try self.checkExpr(self.forest.pair(statement)[1], ty);
                    self.setReferenceTaint(statement, self.forest.pair(statement)[1]);
                },
                .return_stmt => {
                    try self.checkReturn(statement);
                    returns = true;
                },
                .if_expr => returns = (try self.checkIfStatement(statement)) or returns,
                .block => returns = (try self.checkBlock(statement, false, null) == .returns) or returns,
                .match_expr => returns = (try self.checkMatch(statement, false, null) == .returns) or returns,
                .while_stmt => {
                    const parts = self.children(statement);
                    try self.checkCondition(parts);
                    self.loop_depth += 1;
                    defer self.loop_depth -= 1;
                    _ = try self.checkBlock(parts[parts.len - 1], false, null);
                },
                .for_stmt => try self.checkFor(statement),
                .break_stmt, .continue_stmt => if (self.loop_depth == 0)
                    return self.fail(statement, .loop_control_outside_loop),
                .assignment => {
                    const left, const right = self.forest.pair(statement);
                    const place = unwrapGroups(self.forest, left);
                    const ty = if (self.forest.tag(place) == .index) blk: {
                        const base, const index = self.forest.pair(place);
                        if (self.forest.tag(unwrapGroups(self.forest, index)) == .range)
                            return self.fail(left, .invalid_assignment);
                        const element = try self.checkExpr(left, null);
                        switch (self.types[base.file][base.index].?) {
                            .slice, .many_pointer => {},
                            .array => {
                                const root = assignmentRoot(self.forest, base);
                                const binding = self.bindings[root.file][root.index] orelse return self.fail(left, .invalid_assignment);
                                if (self.forest.tag(binding) != .inferred_decl and self.forest.tag(binding) != .typed_decl)
                                    return self.fail(left, .invalid_assignment);
                            },
                            else => return self.fail(left, .invalid_assignment),
                        }
                        break :blk element;
                    } else if (self.forest.tag(place) == .dereference)
                        try self.checkExpr(left, null)
                    else blk: {
                        const target = assignmentRoot(self.forest, left);
                        const binding = self.bindings[target.file][target.index] orelse return self.fail(left, .invalid_assignment);
                        if (self.forest.tag(binding) != .inferred_decl and self.forest.tag(binding) != .typed_decl)
                            return self.fail(left, .invalid_assignment);
                        break :blk try self.checkExpr(left, null);
                    };
                    const operator = self.forest.mainToken(statement);
                    if (self.forest.tokenTag(operator) != .equal and ty != .integer and ty != .float)
                        return self.fail(left, .expected_numeric);
                    switch (self.forest.tokenTag(operator)) {
                        .ampersand_equal, .pipe_equal, .caret_equal, .angle_bracket_left_angle_bracket_left_equal, .angle_bracket_right_angle_bracket_right_equal, .plus_percent_equal, .minus_percent_equal, .asterisk_percent_equal => {
                            if (ty != .integer) return self.fail(left, .expected_numeric);
                        },
                        else => {},
                    }
                    _ = try self.checkExpr(right, ty);
                    // Storing a derived reference into a field, element, or pointee
                    // escapes the activation; storing it in a plain local rebinds taint.
                    if (self.forest.tag(place) == .identifier) {
                        if (self.bindings[place.file][place.index]) |binding| self.setReferenceTaint(binding, right);
                    } else {
                        try self.checkNotEscaping(right);
                    }
                },
                .comptime_stmt => {
                    // Self-contained blocks execute now, at compile time, and
                    // are marked in the constants table so lowering skips
                    // them. Blocks referencing enclosing locals belong to
                    // build/handler procedures (already compile-time code):
                    // they lower inline and run at dispatch.
                    const operand = self.forest.child(statement);
                    const saved_return = self.return_type;
                    const saved_loop_depth = self.loop_depth;
                    const saved_defer = self.inside_defer;
                    const saved_type_values = self.allow_type_values;
                    defer {
                        self.allow_type_values = saved_type_values;
                        self.return_type = saved_return;
                        self.loop_depth = saved_loop_depth;
                        self.inside_defer = saved_defer;
                    }
                    self.allow_type_values = true;
                    self.loop_depth = 0;
                    self.inside_defer = false;
                    self.return_type = null;
                    _ = try self.checkBlock(operand, false, null);
                    if (self.evaluator != null and self.constants != null and !self.referencesOuterLocal(operand)) {
                        self.types[operand.file][operand.index] = .unit;
                        _ = try self.evaluateCheckedExpression(operand);
                        self.constants.?[statement.file][statement.index] = .unit;
                    }
                },
                .expr_stmt => returns = (try self.checkDiscarded(self.forest.child(statement))) or returns,
                .defer_stmt => {
                    const depth = self.loop_depth;
                    const was_deferred = self.inside_defer;
                    self.loop_depth = 0;
                    self.inside_defer = true;
                    defer {
                        self.loop_depth = depth;
                        self.inside_defer = was_deferred;
                    }
                    _ = try self.checkDiscarded(self.forest.child(statement));
                },
                .block_tail => {
                    if (!wants_value) {
                        returns = (try self.checkDiscarded(self.forest.child(statement))) or returns;
                        continue;
                    }
                    const value = try self.checkExpr(self.forest.child(statement), expected);
                    return if (returns) .returns else .{ .value = value };
                },
                else => return self.fail(statement, .unsupported_syntax),
            }
        }
        return if (returns) .returns else .falls_through;
    }

    fn checkDiscarded(self: *ScalarChecker, node: Ast.NodeId) Error!bool {
        const expression = unwrapGroups(self.forest, node);
        switch (self.forest.tag(expression)) {
            .if_expr => return self.checkIfStatement(expression),
            .match_expr => return try self.checkMatch(expression, false, null) == .returns,
            .call, .pipe => self.types[expression.file][expression.index] = try self.checkCall(expression, null),
            else => _ = try self.checkExpr(expression, null),
        }
        return false;
    }

    fn checkIfStatement(self: *ScalarChecker, node: Ast.NodeId) Error!bool {
        const parts = self.children(node);
        try self.checkCondition(parts);
        const then_index: usize = if (self.forest.tag(parts[1]) == .capture) 2 else 1;
        const then_returns = try self.checkBlock(parts[then_index], false, null) == .returns;
        if (parts.len == then_index + 1) return false;
        const alternative = parts[then_index + 1];
        const else_returns = if (self.forest.tag(alternative) == .if_expr)
            try self.checkIfStatement(alternative)
        else
            try self.checkBlock(alternative, false, null) == .returns;
        return then_returns and else_returns;
    }

    fn checkIfExpr(self: *ScalarChecker, node: Ast.NodeId, expected: ?ScalarType) Error!BlockResult {
        const parts = self.children(node);
        const then_index: usize = if (self.forest.tag(parts[1]) == .capture) 2 else 1;
        if (parts.len == then_index + 1) return self.fail(node, .missing_else);
        try self.checkCondition(parts);
        const then_node = parts[then_index];
        const else_node = parts[then_index + 1];
        const first = try self.checkBlock(then_node, true, expected);
        if (first == .falls_through) return self.fail(then_node, .missing_block_value);
        const second = if (self.forest.tag(else_node) == .if_expr)
            try self.checkIfExpr(else_node, expected)
        else
            try self.checkBlock(else_node, true, expected);
        if (second == .falls_through) return self.fail(else_node, .missing_block_value);
        if (first == .value and second == .value and !std.meta.eql(first.value, second.value))
            return self.mismatch(else_node, first.value, second.value);
        const result = if (first == .value) first else second;
        if (result == .value) self.types[node.file][node.index] = result.value;
        return result;
    }

    fn checkCondition(self: *ScalarChecker, parts: []const Ast.NodeId) Error!void {
        const capture = self.forest.tag(parts[1]) == .capture;
        if (capture) {
            const condition = try self.checkExpr(parts[0], null);
            if (condition != .optional) return self.fail(parts[0], .expected_optional);
            self.types[parts[1].file][parts[1].index] = condition.optional.scalar();
            self.setReferenceTaint(parts[1], parts[0]);
        } else {
            _ = try self.checkExpr(parts[0], .boolean);
        }
    }

    fn checkFor(self: *ScalarChecker, node: Ast.NodeId) Error!void {
        const parts = self.children(node);
        const bindings = self.children(parts[0]);
        const iterable = unwrapGroups(self.forest, parts[1]);
        if (self.forest.tag(iterable) == .range) {
            if (bindings.len != 1) return self.fail(parts[0], .range_binding_count);
            self.types[bindings[0].file][bindings[0].index] = try self.checkRange(iterable);
        } else {
            const ty = try self.checkExpr(parts[1], null);
            if (ty != .slice and ty != .array) return self.fail(parts[1], .expected_iterable);
            if (bindings.len != 1 and bindings.len != 2) return self.fail(parts[0], .slice_binding_count);
            self.types[bindings[0].file][bindings[0].index] = self.elementType(ty) orelse return self.fail(parts[1], .unsupported_syntax);
            // Elements copied out of activation storage keep its lifetime.
            self.setReferenceTaint(bindings[0], parts[1]);
            if (bindings.len == 2) {
                // Second binding is the element index, always u64 like `.len`.
                self.types[bindings[1].file][bindings[1].index] = .{ .integer = .u64 };
            }
        }
        self.loop_depth += 1;
        defer self.loop_depth -= 1;
        _ = try self.checkBlock(parts[2], false, null);
    }

    fn checkRange(self: *ScalarChecker, range: Ast.NodeId) Error!ScalarType {
        const start, const end = self.forest.pair(range);
        const ty = (try self.concreteType(start)) orelse (try self.concreteType(end)) orelse default_integer;
        if (ty != .integer) return self.fail(range, .expected_integer);
        _ = try self.checkExpr(start, ty);
        _ = try self.checkExpr(end, ty);
        return ty;
    }

    fn isMutableLocal(self: *const ScalarChecker, place: Ast.NodeId) bool {
        if (self.forest.tag(place) != .identifier) return false;
        const binding = self.bindings[place.file][place.index] orelse return false;
        return self.forest.tag(binding) == .typed_decl or self.forest.tag(binding) == .inferred_decl;
    }

    fn elementType(self: *const ScalarChecker, ty: ScalarType) ?ScalarType {
        return switch (ty) {
            .slice => |id| fieldType(self.record_types, self.record_types.sliceElement(id).?),
            .array => |id| fieldType(self.record_types, self.record_types.array(id).?.ty.element),
            .many_pointer => |id| blk: {
                const pointer = self.record_types.pointer(@backingInt(id)) orelse break :blk null;
                break :blk fieldType(self.record_types, pointer.pointee);
            },
            .string => .{ .integer = .u8 },
            else => null,
        };
    }

    fn checkRangeBound(self: *ScalarChecker, node: Ast.NodeId, ty: ScalarType, allow_sentinel: bool) Error!void {
        self.types[node.file][node.index] = ty;
        const literal = if (self.forest.tag(node) == .pattern_negative_number) self.forest.child(node) else node;
        const token = self.forest.mainToken(literal);
        switch (self.forest.tokenTag(token)) {
            .char_literal => {
                const value = try self.characterValue(literal);
                if (!integerFits(ty.integer, value)) return self.fail(node, .out_of_range);
                self.constants.?[node.file][node.index] = .{ .integer = value };
            },
            .number_literal => {
                const bits: u7 = switch (ty.integer) {
                    .i8, .u8 => 8,
                    .i16, .u16 => 16,
                    .i32, .u32 => 32,
                    .i64, .u64 => 64,
                };
                const signed = switch (ty.integer) {
                    .i8, .i16, .i32, .i64 => true,
                    else => false,
                };
                // Exclusive hi sentinel: max+1 (2^bits unsigned, 2^(bits-1)
                // signed). The u64 sentinel 2^64 overflows decodeInteger's
                // u64 magnitude, so retry as i128 for that spelling.
                const sentinel_value: i128 = if (signed) @as(i128, 1) << (bits - 1) else @as(i128, 1) << bits;
                const value = decodeInteger(self.spelling(literal), self.forest.tag(node) == .pattern_negative_number) catch |err| blk: {
                    if (err == error.OutOfRange and allow_sentinel and !signed and self.forest.tag(node) != .pattern_negative_number) {
                        var buf: [64]u8 = undefined;
                        var out_len: usize = 0;
                        for (self.spelling(literal)) |ch| {
                            if (ch == '_') continue;
                            if (out_len >= buf.len) return self.fail(node, .out_of_range);
                            buf[out_len] = ch;
                            out_len += 1;
                        }
                        const wide = std.fmt.parseInt(i128, buf[0..out_len], 10) catch
                            return self.fail(node, .out_of_range);
                        if (wide == sentinel_value) break :blk wide;
                    }
                    return self.fail(node, switch (err) {
                        error.OutOfRange => .out_of_range,
                        error.InvalidInteger => .invalid_integer,
                    });
                };
                if (!integerFits(ty.integer, value)) {
                    if (!(allow_sentinel and value == sentinel_value)) return self.fail(node, .out_of_range);
                }
                self.constants.?[node.file][node.index] = .{ .integer = value };
            },
            else => return self.fail(node, .expected_integer),
        }
    }

    fn checkPattern(self: *ScalarChecker, node: Ast.NodeId, ty: ScalarType) Error!void {
        const tag = self.forest.tag(node);
        self.types[node.file][node.index] = ty;
        switch (tag) {
            .pattern_wildcard, .pattern_binding => return,
            .pattern_variant => {
                if (ty != .enumeration) return self.fail(node, .expected_enum_type);
                const descriptor = enumDescriptor(self.enums, ty.enumeration).?;
                const name = self.memberName(node);
                for (descriptor.variants, 0..) |variant, index| {
                    if (!std.mem.eql(u8, variant.name, name)) continue;
                    const patterns = self.children(node);
                    if (patterns.len != variant.payload.len) {
                        const err = self.fail(node, .argument_count);
                        self.diagnostic.argument_counts = .{ .expected = variant.payload.len, .actual = patterns.len };
                        return err;
                    }
                    self.field_indices.?[node.file][node.index] = index;
                    for (patterns, variant.payload) |pattern, payload_type|
                        try self.checkPattern(pattern, payload_type);
                    return;
                }
                return self.fail(node, .unknown_variant);
            },
            .pattern_range => {
                if (ty != .integer) return self.fail(node, .expected_integer);
                const lo_node, const hi_node = self.forest.pair(node);
                const inclusive = self.forest.tokenTag(self.forest.mainToken(node)) == .period_period_equal;
                // Bounds use the scrutinee type, except an exclusive hi
                // bound may be exactly max+1 (full-range sentinel).
                try self.checkRangeBound(lo_node, ty, false);
                try self.checkRangeBound(hi_node, ty, !inclusive);
                const lo = self.constants.?[lo_node.file][lo_node.index].?.integer;
                const hi = self.constants.?[hi_node.file][hi_node.index].?.integer;
                if (if (inclusive) lo > hi else lo >= hi) return self.fail(node, .invalid_range_pattern);
                return;
            },
            .pattern_literal, .pattern_negative_number => {
                const literal = if (tag == .pattern_negative_number) self.forest.child(node) else node;
                const token = self.forest.mainToken(literal);
                switch (self.forest.tokenTag(token)) {
                    .char_literal => {
                        if (ty != .integer) return self.fail(node, .expected_integer);
                        const value = try self.characterValue(literal);
                        if (!integerFits(ty.integer, value)) return self.fail(node, .out_of_range);
                        self.constants.?[node.file][node.index] = .{ .integer = value };
                    },
                    .number_literal => {
                        if (ty != .integer) return self.fail(node, .expected_integer);
                        const value = integerLiteral(self.spelling(literal), tag == .pattern_negative_number, ty.integer) catch |err|
                            return self.fail(node, switch (err) {
                                error.OutOfRange => .out_of_range,
                                error.InvalidInteger => .invalid_integer,
                            });
                        self.constants.?[node.file][node.index] = .{ .integer = value };
                    },
                    .keyword_true, .keyword_false => if (ty != .boolean) return self.mismatch(node, ty, .boolean),
                    .string_literal => {
                        if (ty != .string) return self.mismatch(node, ty, .string);
                        var discard: std.Io.Writer.Discarding = .init(&.{});
                        if ((std.zig.string_literal.parseWrite(&discard.writer, self.spelling(node)) catch unreachable) == .failure)
                            return self.fail(node, .invalid_string);
                    },
                    else => return self.fail(node, .unsupported_syntax),
                }
                return;
            },
            else => unreachable,
        }
    }

    const Coverage = struct {
        const Matrix = struct { cells: []const ?Ast.NodeId, rows: usize };
        const Constructor = union(enum) { default, variant: usize, boolean: bool, integer: i128 };
        const ErrorSet = std.mem.Allocator.Error || error{CoverageLimit};

        checker: *const ScalarChecker,
        budget: usize = 20_000,

        fn cell(self: *const Coverage, node: Ast.NodeId) ?Ast.NodeId {
            return switch (self.checker.forest.tag(node)) {
                .pattern_binding, .pattern_wildcard => null,
                else => node,
            };
        }

        fn specialize(
            self: *Coverage,
            matrix: Matrix,
            columns: []const ScalarType,
            constructor: Constructor,
            payload: []const ScalarType,
            depth: usize,
        ) ErrorSet!bool {
            const checker = self.checker;
            const allocator = checker.allocator;
            var cells: std.ArrayList(?Ast.NodeId) = .empty;
            defer cells.deinit(allocator);
            var rows: usize = 0;
            var explicit = false;
            for (0..matrix.rows) |index| {
                const row = matrix.cells[index * columns.len ..][0..columns.len];
                if (row[0]) |pattern| {
                    const matches = switch (constructor) {
                        .default => false,
                        .variant => |variant| checker.field_indices.?[pattern.file][pattern.index].? == variant,
                        .boolean => |value| std.mem.eql(u8, checker.spelling(pattern), if (value) "true" else "false"),
                        .integer => |value| blk: {
                            // Range patterns cover intervals, not single
                            // constructors: they never satisfy exhaustion
                            // for one value (a wildcard is still required).
                            if (checker.forest.tag(pattern) == .pattern_range) break :blk false;
                            break :blk checker.constants.?[pattern.file][pattern.index].?.integer == value;
                        },
                    };
                    if (!matches) continue;
                    explicit = true;
                    if (constructor == .variant) {
                        for (checker.children(pattern)) |child| try cells.append(allocator, self.cell(child));
                    }
                } else {
                    for (payload) |_| try cells.append(allocator, null);
                }
                try cells.appendSlice(allocator, row[1..]);
                rows += 1;
            }
            if (constructor != .default and !explicit) {
                // Default rows already failed on the tail. They cannot cover a
                // constructor carrying values without any additional rows.
                for (payload) |ty| {
                    if (ty == .enumeration and enumDescriptor(checker.enums, ty.enumeration).?.variants.len == 0)
                        return true;
                }
                return false;
            }
            const next = Matrix{ .cells = cells.items, .rows = rows };
            if (payload.len == 0) return self.covers(next, columns[1..], depth + 1);
            const next_types = try allocator.alloc(ScalarType, payload.len + columns.len - 1);
            defer allocator.free(next_types);
            @memcpy(next_types[0..payload.len], payload);
            @memcpy(next_types[payload.len..], columns[1..]);
            return self.covers(next, next_types, depth + 1);
        }

        fn covers(self: *Coverage, matrix: Matrix, columns: []const ScalarType, depth: usize) ErrorSet!bool {
            if (self.budget == 0 or depth == 512) return error.CoverageLimit;
            self.budget -= 1;
            if (columns.len == 0) return matrix.rows != 0;
            for (columns) |ty| {
                if (ty == .enumeration and enumDescriptor(self.checker.enums, ty.enumeration).?.variants.len == 0)
                    return true;
            }
            if (matrix.rows == 0) return false;

            // Wildcard rows cover every constructor if their remaining columns cover the product.
            if (try self.specialize(matrix, columns, .default, &.{}, depth)) return true;
            switch (columns[0]) {
                .enumeration => |id| {
                    const descriptor = enumDescriptor(self.checker.enums, id).?;
                    for (descriptor.variants, 0..) |variant, index| {
                        if (!try self.specialize(matrix, columns, .{ .variant = index }, variant.payload, depth)) return false;
                    }
                },
                .boolean => {
                    if (!try self.specialize(matrix, columns, .{ .boolean = false }, &.{}, depth)) return false;
                    if (!try self.specialize(matrix, columns, .{ .boolean = true }, &.{}, depth)) return false;
                },
                .integer => |kind| {
                    const bits: u7 = switch (kind) {
                        .i8, .u8 => 8,
                        .i16, .u16 => 16,
                        .i32, .u32 => 32,
                        .i64, .u64 => 64,
                    };
                    // Single-column interval coverage: literal/range rows
                    // whose union spans the whole type range are exhaustive
                    // without a wildcard (multi-column matrices keep the
                    // conservative constructor-by-constructor check below).
                    if (columns.len == 1) {
                        const signed = switch (kind) {
                            .i8, .i16, .i32, .i64 => true,
                            else => false,
                        };
                        const lo_bound: i128 = if (signed) -(@as(i128, 1) << (bits - 1)) else 0;
                        const hi_bound: i128 = if (signed)
                            (@as(i128, 1) << (bits - 1))
                        else
                            @as(i128, 1) << bits;
                        const Interval = struct { lo: i128, hi: i128 };
                        var intervals: std.ArrayList(Interval) = .empty;
                        defer intervals.deinit(self.checker.allocator);
                        for (0..matrix.rows) |index| {
                            const row_pattern = matrix.cells[index * columns.len];
                            if (row_pattern == null) continue; // wildcard handled above
                            const pattern = row_pattern.?;
                            if (self.checker.forest.tag(pattern) == .pattern_range) {
                                const lo_node, const hi_node = self.checker.forest.pair(pattern);
                                const inclusive = self.checker.forest.tokenTag(self.checker.forest.mainToken(pattern)) == .period_period_equal;
                                const hi_value = self.checker.constants.?[hi_node.file][hi_node.index].?.integer;
                                try intervals.append(self.checker.allocator, .{
                                    .lo = self.checker.constants.?[lo_node.file][lo_node.index].?.integer,
                                    .hi = if (inclusive) hi_value + 1 else hi_value,
                                });
                            } else {
                                const value = self.checker.constants.?[pattern.file][pattern.index].?.integer;
                                try intervals.append(self.checker.allocator, .{ .lo = value, .hi = value + 1 });
                            }
                        }
                        std.mem.sort(Interval, intervals.items, {}, struct {
                            fn lessThan(_: void, a: Interval, b: Interval) bool {
                                return a.lo < b.lo;
                            }
                        }.lessThan);
                        var covered_to = lo_bound;
                        var full = true;
                        for (intervals.items) |interval| {
                            if (interval.lo > covered_to) {
                                full = false;
                                break;
                            }
                            if (interval.hi > covered_to) covered_to = interval.hi;
                            if (covered_to >= hi_bound) break;
                        }
                        if (full and covered_to >= hi_bound) return true;
                    }
                    const cardinality = @as(u128, 1) << bits;
                    if (matrix.rows < cardinality) return false;
                    const allocator = self.checker.allocator;
                    var literals: std.AutoHashMapUnmanaged(i128, void) = .empty;
                    defer literals.deinit(allocator);
                    for (0..matrix.rows) |index| {
                        if (matrix.cells[index * columns.len]) |pattern| {
                            if (self.checker.forest.tag(pattern) == .pattern_range) continue;
                            try literals.put(allocator, self.checker.constants.?[pattern.file][pattern.index].?.integer, {});
                        }
                    }
                    if (literals.count() != cardinality) return false;
                    var values = literals.keyIterator();
                    while (values.next()) |value| {
                        if (!try self.specialize(matrix, columns, .{ .integer = value.* }, &.{}, depth)) return false;
                    }
                },
                else => return false,
            }
            return true;
        }
    };

    fn checkMatch(self: *ScalarChecker, node: Ast.NodeId, wants_value: bool, expected: ?ScalarType) Error!BlockResult {
        const parts = self.children(node);
        const input = try self.checkExpr(parts[0], null);
        if (input != .enumeration and input != .integer) return self.fail(parts[0], .expected_enum_type);
        var coverage: Coverage = .{ .checker = self };
        var patterns: std.ArrayList(?Ast.NodeId) = .empty;
        defer patterns.deinit(self.allocator);
        var all_return = true;
        var common: ?ScalarType = null;
        for (parts[1..]) |arm| {
            const children_nodes = self.children(arm);
            const pattern = children_nodes[0];
            try self.checkPattern(pattern, input);
            if (children_nodes.len == 3) {
                _ = try self.checkExpr(children_nodes[1], .boolean);
            } else {
                try patterns.append(self.allocator, coverage.cell(pattern));
            }
            const body = children_nodes[children_nodes.len - 1];
            const result: BlockResult = if (self.forest.tag(body) == .block)
                try self.checkBlock(body, wants_value, expected)
            else if (!wants_value and (self.forest.tag(body) == .call or self.forest.tag(body) == .pipe)) blk: {
                self.types[body.file][body.index] = try self.checkCall(body, null);
                break :blk .falls_through;
            } else .{ .value = try self.checkExpr(body, expected) };
            if (result != .returns) all_return = false;
            if (wants_value) switch (result) {
                .returns => {},
                .falls_through => return self.fail(body, .missing_block_value),
                .value => |ty| {
                    if (common) |previous| {
                        if (!std.meta.eql(previous, ty)) return self.mismatch(body, previous, ty);
                    } else common = ty;
                },
            };
        }
        const exhaustive = coverage.covers(.{ .cells = patterns.items, .rows = patterns.items.len }, &.{input}, 0) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.CoverageLimit => return self.fail(node, .match_coverage_limit),
        };
        if (!exhaustive) return self.fail(node, .non_exhaustive_match);
        if (all_return) return .returns;
        return if (common) |ty| .{ .value = ty } else .falls_through;
    }

    fn isNumber(self: *const ScalarChecker, node: Ast.NodeId) bool {
        return self.forest.tag(node) == .literal and
            self.forest.tokenTag(self.forest.mainToken(node)) == .number_literal;
    }

    fn isDecimalFloat(text: []const u8) bool {
        if (text.len >= 2 and text[0] == '0' and
            std.mem.indexOfScalar(u8, "xXbB", text[1]) != null) return false;
        return std.mem.indexOfAny(u8, text, ".eE") != null;
    }

    fn hasFloatLiteral(self: *const ScalarChecker, node: Ast.NodeId) bool {
        return switch (self.forest.tag(node)) {
            .literal => self.isNumber(node) and isDecimalFloat(self.spelling(node)),
            .grouped_expr, .negate => self.hasFloatLiteral(self.forest.child(node)),
            .add, .sub, .mul, .div => self.hasFloatLiteral(self.forest.pair(node)[0]) or self.hasFloatLiteral(self.forest.pair(node)[1]),
            else => false,
        };
    }

    fn floatLiteral(self: *ScalarChecker, node: Ast.NodeId, target: FloatType) Error!f64 {
        const text = self.spelling(node);
        for (text, 0..) |byte, index| {
            if (byte == '_' and (index == 0 or index + 1 == text.len or
                !std.ascii.isDigit(text[index - 1]) or !std.ascii.isDigit(text[index + 1])))
                return self.fail(node, .invalid_float);
        }
        const value: f64 = switch (target) {
            .f32 => std.fmt.parseFloat(f32, text) catch return self.fail(node, .invalid_float),
            .f64 => std.fmt.parseFloat(f64, text) catch return self.fail(node, .invalid_float),
        };
        if (!std.math.isFinite(value)) return self.fail(node, .out_of_range);
        return value;
    }

    fn concreteType(self: *ScalarChecker, node: Ast.NodeId) Error!?ScalarType {
        return switch (self.forest.tag(node)) {
            .identifier => blk: {
                const declaration = self.bindings[node.file][node.index] orelse break :blk null;
                if (self.isConstant(declaration)) _ = try self.namedValue(declaration, node);
                break :blk self.types[declaration.file][declaration.index];
            },
            .literal => switch (self.forest.tokenTag(self.forest.mainToken(node))) {
                .keyword_true, .keyword_false => .boolean,
                .string_literal => .string,
                else => null,
            },
            .grouped_expr, .negate, .bit_not => self.concreteType(self.forest.child(node)),
            .anon_record_type => null,
            .dereference => blk: {
                const base = (try self.concreteType(self.forest.child(node))) orelse break :blk null;
                if (base != .pointer) break :blk null;
                const pointer = self.record_types.pointer(@backingInt(base.pointer)).?;
                break :blk fieldType(self.record_types, pointer.pointee);
            },
            .add, .sub, .mul, .div, .mod, .bit_and, .bit_or, .bit_xor, .wrapping_add, .wrapping_sub, .wrapping_mul => (try self.concreteType(self.forest.pair(node)[0])) orelse try self.concreteType(self.forest.pair(node)[1]),
            .shift_left, .shift_right => try self.concreteType(self.forest.pair(node)[0]),
            .equal, .not_equal, .less_than, .less_or_equal, .greater_than, .greater_or_equal, .logical_not, .logical_and, .logical_or => .boolean,
            .try_expr => if (try self.concreteType(self.forest.child(node))) |ty| ty.success() else null,
            .recover => if (try self.concreteType(self.forest.pair(node)[0])) |ty| ty.success() else null,
            .call, .pipe => blk: {
                const site = callSite(self.forest, node);
                if (self.isUnboundName(site.callee, "layout_size")) break :blk .{ .integer = .u64 };
                if (self.castTarget(site.callee)) |target| break :blk target;
                const procedure = self.calleeProcedure(site.callee) orelse break :blk null;
                try self.ensureSignature(procedure, node);
                const parts = self.children(procedure);
                break :blk if (parts.len == 3) self.types[parts[1].file][parts[1].index] else null;
            },
            .struct_literal => if (try self.recordLiteralType(node)) |id| .{ .record = id } else null,
            .field_access => blk: {
                if (self.bindings[node.file][node.index]) |declaration| {
                    if (self.isConstant(declaration)) _ = try self.namedValue(declaration, node);
                    break :blk self.types[declaration.file][declaration.index];
                }
                const base = try self.concreteType(self.forest.child(node)) orelse break :blk null;
                if ((base == .slice or base == .array or base == .string) and std.mem.eql(u8, self.memberName(node), "len"))
                    break :blk .{ .integer = .u64 };
                if (base != .record) break :blk null;
                const descriptor = self.record_types.record(base.record).?;
                const index = fieldIndex(descriptor, self.memberName(node)) orelse break :blk null;
                break :blk fieldType(self.record_types, descriptor.fields[index].type_id);
            },
            .index => blk: {
                const base, const index = self.forest.pair(node);
                const ty = try self.concreteType(base) orelse break :blk null;
                if (self.forest.tag(unwrapGroups(self.forest, index)) == .range) break :blk switch (ty) {
                    .array => |id| .{ .slice = self.record_types.array(id).?.slice },
                    .slice, .string => ty,
                    else => null,
                };
                break :blk self.elementType(ty);
            },
            else => null,
        };
    }

    fn isConstant(self: *const ScalarChecker, declaration: Ast.NodeId) bool {
        if (self.constants == null or self.forest.tag(declaration) != .named_decl) return false;
        const definition = self.forest.child(declaration);
        return self.forest.tag(definition) != .procedure and self.forest.tag(definition) != .struct_type and self.forest.tag(definition) != .enum_type;
    }

    fn memberName(self: *const ScalarChecker, node: Ast.NodeId) []const u8 {
        const token = self.forest.mainToken(node);
        return self.forest.tokenText(.{ .file = token.file, .index = token.index + 1 });
    }

    fn fieldIndex(descriptor: *const records.Descriptor, name: []const u8) ?usize {
        for (descriptor.fields, 0..) |field, index| {
            if (std.mem.eql(u8, field.name, name)) return index;
        }
        return null;
    }

    fn recordLiteralType(self: *ScalarChecker, node: Ast.NodeId) Error!?records.TypeId {
        const start = self.forest.mainToken(node);
        const key = self.forest.scopedPath(start, literalPathEnd(self.forest, start)) orelse return null;
        if (self.record_types.namedRecord(key)) |id| return id;
        const ty = (try self.typeAlias(node)) orelse return null;
        return if (ty == .record) ty.record else null;
    }

    fn checkRecordLiteral(self: *ScalarChecker, node: Ast.NodeId) Error!ScalarType {
        const id = (try self.recordLiteralType(node)) orelse return self.fail(node, .unknown_record);
        const descriptor = self.record_types.record(id).?.*;
        const initializers = self.children(node);
        for (initializers, 0..) |initializer, position| {
            const index = fieldIndex(&descriptor, self.spelling(initializer)) orelse
                return self.fail(initializer, .unknown_field);
            const slots = self.field_indices.?;
            for (initializers[0..position]) |previous| {
                if (slots[previous.file][previous.index].? == index) return self.fail(initializer, .duplicate_initializer);
            }
            slots[initializer.file][initializer.index] = index;
            const ty = fieldType(self.record_types, descriptor.fields[index].type_id) orelse
                return self.fail(initializer, .unsupported_syntax);
            _ = try self.checkExpr(self.forest.child(initializer), ty);
            try self.checkNotEscaping(self.forest.child(initializer));
        }
        if (initializers.len != descriptor.fields.len) return self.fail(node, .missing_initializer);
        return .{ .record = id };
    }

    fn calleeProcedure(self: *const ScalarChecker, expression: Ast.NodeId) ?Ast.NodeId {
        var node = expression;
        while (self.forest.tag(node) == .grouped_expr) node = self.forest.child(node);
        if (self.forest.tag(node) != .identifier and self.forest.tag(node) != .field_access) return null;
        const declaration = self.bindings[node.file][node.index] orelse return null;
        if (self.forest.tag(declaration) != .named_decl) return null;
        const definition = self.forest.child(declaration);
        return if (self.forest.tag(definition) == .procedure) definition else null;
    }

    fn checkCall(self: *ScalarChecker, node: Ast.NodeId, expected: ?ScalarType) Error!?ScalarType {
        const site = callSite(self.forest, node);
        if (self.forest.tag(site.callee) == .enum_literal)
            return try self.checkVariant(node, site.callee, site.arguments, expected);
        if (self.castTarget(site.callee)) |target| return try self.checkCast(node, site.arguments, target);
        const raw_data = self.isUnboundName(site.callee, "raw_data");
        if (raw_data or self.isUnboundName(site.callee, "slice_from_parts")) {
            const missing_context: @FieldType(ScalarDiagnostic, "kind") = if (raw_data) .expected_many_pointer_context else .expected_slice_context;
            const target = expected orelse return self.fail(node, missing_context);
            if (if (raw_data) target != .many_pointer else target != .slice) return self.fail(node, missing_context);
            const arity: usize = if (raw_data) 1 else 2;
            if (site.arguments.len() != arity) {
                const err = self.fail(node, .argument_count);
                self.diagnostic.argument_counts = .{ .expected = arity, .actual = site.arguments.len() };
                return err;
            }
            const base_node = site.arguments.at(0);
            const base = try self.checkExpr(base_node, null);
            if (if (raw_data) base != .slice else base != .many_pointer)
                return self.fail(base_node, .incompatible_pointer_element);
            const source_element = self.elementType(base) orelse return self.fail(base_node, .incompatible_pointer_element);
            const result_element = self.elementType(target) orelse return self.fail(node, .incompatible_pointer_element);
            if (!std.meta.eql(source_element, result_element)) return self.fail(base_node, .incompatible_pointer_element);
            if (!raw_data) _ = try self.checkExpr(site.arguments.at(1), .{ .integer = .u64 });
            return target;
        }
        if (self.isUnboundName(site.callee, "bytes_to_string")) {
            // View, not a copy: the result shares the byte slice's storage.
            // Builders freeze through this and must not mutate afterwards.
            if (site.arguments.len() != 1) {
                const err = self.fail(node, .argument_count);
                self.diagnostic.argument_counts = .{ .expected = 1, .actual = site.arguments.len() };
                return err;
            }
            const arg_node = site.arguments.at(0);
            const arg = try self.checkExpr(arg_node, null);
            const is_bytes = arg == .slice and blk: {
                const elem = self.elementType(arg) orelse break :blk false;
                break :blk std.meta.eql(elem, @as(ScalarType, .{ .integer = .u8 }));
            };
            if (!is_bytes) {
                for (self.record_types.slice_elements, 0..) |elem, index| {
                    if (elem == .u8) return self.mismatch(arg_node, .{ .slice = @fromBackingInt(records.slice_base + @as(u32, @intCast(index))) }, arg);
                }
                return self.fail(arg_node, .expected_slice_context);
            }
            return .string;
        }
        if (self.isUnboundName(site.callee, "trim") or self.isUnboundName(site.callee, "lowercase")) {
            if (site.arguments.len() != 1) {
                const err = self.fail(node, .argument_count);
                self.diagnostic.argument_counts = .{ .expected = 1, .actual = site.arguments.len() };
                return err;
            }
            const arg_node = site.arguments.at(0);
            const arg = try self.checkExpr(arg_node, null);
            // Arrays and many-pointers also have u8 elements, but they carry
            // no runtime length in this form, so only string/[]u8 qualify.
            const is_bytes = arg == .string or (arg == .slice and blk: {
                const elem = self.elementType(arg) orelse break :blk false;
                break :blk std.meta.eql(elem, @as(ScalarType, .{ .integer = .u8 }));
            });
            if (!is_bytes) {
                // Expected type for the diagnostic: the []u8 already interned by
                // layout resolution, when one exists.
                for (self.record_types.slice_elements, 0..) |elem, index| {
                    if (elem == .u8) return self.mismatch(arg_node, .{ .slice = @fromBackingInt(records.slice_base + @as(u32, @intCast(index))) }, arg);
                }
                return self.fail(arg_node, .expected_slice_context);
            }
            return arg;
        }
        if (self.isUnboundName(site.callee, "fill_slice")) {
            const target = expected orelse return self.fail(node, .expected_slice_context);
            if (target != .slice) return self.fail(node, .expected_slice_context);
            if (site.arguments.len() != 2) {
                const err = self.fail(node, .argument_count);
                self.diagnostic.argument_counts = .{ .expected = 2, .actual = site.arguments.len() };
                return err;
            }
            _ = try self.checkExpr(site.arguments.at(0), .{ .integer = .u64 });
            const element = self.elementType(target) orelse return self.fail(node, .unsupported_syntax);
            _ = try self.checkExpr(site.arguments.at(1), element);
            // The initial value is stored into the new slice's caller-owned storage.
            try self.checkNotEscaping(site.arguments.at(1));
            return target;
        }
        if (self.isUnboundName(site.callee, "record_type_of")) {
            if (!self.allow_type_values) return self.fail(node, .compile_time_type_required);
            if (site.arguments.len() == 0 or site.arguments.len() % 2 != 0)
                return self.fail(node, .expected_record_field_pairs);
            for (0..site.arguments.len()) |index| {
                _ = try self.checkExpr(site.arguments.at(index), if (index % 2 == 0) .string else .meta_type);
            }
            return .meta_type;
        }
        if (self.isUnboundName(site.callee, "layout_size")) {
            if (!self.allow_type_values) return self.fail(node, .compile_time_type_required);
            if (site.arguments.len() != 1) {
                const err = self.fail(node, .argument_count);
                self.diagnostic.argument_counts = .{ .expected = 1, .actual = site.arguments.len() };
                return err;
            }
            _ = try self.checkExpr(site.arguments.at(0), .string);
            return .{ .integer = .u64 };
        }
        if (self.isUnboundName(site.callee, "optional_type") or
            self.isUnboundName(site.callee, "fallible_type") or
            self.isUnboundName(site.callee, "slice_type") or
            self.isUnboundName(site.callee, "pointer_type") or
            self.isUnboundName(site.callee, "many_pointer_type"))
        {
            if (!self.allow_type_values) return self.fail(node, .compile_time_type_required);
            if (site.arguments.len() != 1) {
                const err = self.fail(node, .argument_count);
                self.diagnostic.argument_counts = .{ .expected = 1, .actual = site.arguments.len() };
                return err;
            }
            _ = try self.checkExpr(site.arguments.at(0), .meta_type);
            return .meta_type;
        }
        if (self.isUnboundName(site.callee, "array_type")) {
            if (!self.allow_type_values) return self.fail(node, .compile_time_type_required);
            if (site.arguments.len() != 2) {
                const err = self.fail(node, .argument_count);
                self.diagnostic.argument_counts = .{ .expected = 2, .actual = site.arguments.len() };
                return err;
            }
            _ = try self.checkExpr(site.arguments.at(0), .meta_type);
            const count_type = try self.checkExpr(site.arguments.at(1), null);
            if (count_type != .integer) return self.fail(site.arguments.at(1), .expected_integer);
            return .meta_type;
        }
        if (self.isUnboundName(site.callee, "fail")) {
            const result = expected orelse return self.fail(node, .expected_fallible);
            if (result.success() == null) return self.fail(node, .expected_fallible);
            if (site.arguments.len() != 1) {
                const err = self.fail(node, .argument_count);
                self.diagnostic.argument_counts = .{ .expected = 1, .actual = site.arguments.len() };
                return err;
            }
            _ = try self.checkExpr(site.arguments.at(0), .string);
            return result;
        }
        const procedure = self.calleeProcedure(site.callee) orelse return self.fail(site.callee, .not_callable);
        try self.ensureSignature(procedure, node);
        const parts = self.children(procedure);
        const parameters = self.children(parts[0]);
        if (site.arguments.len() != parameters.len) {
            const err = self.fail(node, .argument_count);
            self.diagnostic.argument_counts = .{ .expected = parameters.len, .actual = site.arguments.len() };
            return err;
        }
        const result = if (parts.len == 3) self.types[parts[1].file][parts[1].index] else null;
        if (!self.allow_type_values) {
            if (result != null and result.? == .meta_type) return self.fail(node, .compile_time_type_required);
            for (parameters) |parameter| {
                if (self.types[parameter.file][parameter.index].? == .meta_type) return self.fail(node, .compile_time_type_required);
            }
        }
        for (parameters, 0..) |parameter, argument| {
            _ = try self.checkExpr(site.arguments.at(argument), self.types[parameter.file][parameter.index].?);
        }
        const result_ty: ?ScalarType = if (parts.len == 3) self.types[parts[1].file][parts[1].index] else null;
        // Calls to `comptime`-marked procedures fold at compile time from
        // any context: evaluate now and store the constant at the call node
        // (IR and AST interpreter both short-circuit on it). The node's type
        // must be registered first for the evaluator's IR lowering.
        if (procedure.file < self.comptime_procs.len and self.comptime_procs[procedure.file][procedure.index] and
            self.evaluator != null and self.constants != null)
        {
            if (result_ty) |ty| self.types[node.file][node.index] = ty;
            const value = try self.evaluateCheckedExpression(node);
            self.constants.?[node.file][node.index] = value;
        }
        return result_ty;
    }

    fn isUnboundName(self: *const ScalarChecker, node: Ast.NodeId, name: []const u8) bool {
        return self.forest.tag(node) == .identifier and self.bindings[node.file][node.index] == null and
            std.mem.eql(u8, self.spelling(node), name);
    }

    fn castTarget(self: *const ScalarChecker, expression: Ast.NodeId) ?ScalarType {
        const node = unwrapGroups(self.forest, expression);
        if (self.forest.tag(node) != .identifier or self.bindings[node.file][node.index] != null) return null;
        return numericType(self.spelling(node));
    }

    fn checkCast(self: *ScalarChecker, node: Ast.NodeId, arguments: CallArguments, target: ScalarType) Error!ScalarType {
        if (arguments.len() != 1) {
            const err = self.fail(node, .argument_count);
            self.diagnostic.argument_counts = .{ .expected = 1, .actual = arguments.len() };
            return err;
        }
        const argument = arguments.at(0);
        if (try self.untypedInteger(argument)) |integer| {
            const value: Value = switch (target) {
                .integer => |kind| blk: {
                    if (!integerFits(kind, integer)) return self.fail(argument, .out_of_range);
                    break :blk .{ .integer = integer };
                },
                .float => |kind| .{ .float = switch (kind) {
                    .f32 => @as(f32, @floatFromInt(integer)),
                    .f64 => @floatFromInt(integer),
                } },
                else => unreachable,
            };
            if (self.constants) |constants| constants[node.file][node.index] = value;
            return target;
        }
        var literal = unwrapGroups(self.forest, argument);
        while (self.forest.tag(literal) == .negate)
            literal = unwrapGroups(self.forest, self.forest.child(literal));
        const context = if (target == .float and self.isNumber(literal) and isDecimalFloat(self.spelling(literal))) target else null;
        const actual = try self.checkExpr(argument, context);
        if (actual != .integer and actual != .float) return self.fail(argument, .expected_numeric);
        return target;
    }

    fn mismatch(self: *ScalarChecker, node: Ast.NodeId, expected: ScalarType, actual: ScalarType) Error {
        const err = self.fail(node, .type_mismatch);
        self.diagnostic.expected = expected;
        self.diagnostic.actual = actual;
        return err;
    }

    fn namedValue(self: *ScalarChecker, declaration: Ast.NodeId, use: Ast.NodeId) Error!Value {
        const constants = self.constants.?;
        const evaluating = self.evaluating.?;
        if (constants[declaration.file][declaration.index]) |value| return value;
        if (evaluating[declaration.file][declaration.index]) return self.fail(use, .constant_cycle);
        if (self.constant_depth == 256) return self.fail(use, .constant_dependency_limit);
        evaluating[declaration.file][declaration.index] = true;
        self.constant_depth += 1;
        defer {
            evaluating[declaration.file][declaration.index] = false;
            self.constant_depth -= 1;
        }

        const initializer = self.forest.child(declaration);
        if (self.layout_resolver) |resolver| {
            resolver.locals.clearRetainingCapacity();
            if (try resolver.resolveExpr(initializer)) |problem| {
                self.layout_resolution_error = problem;
                return error.InvalidScalar;
            }
        }
        if (try self.untypedInteger(initializer)) |value| {
            constants[declaration.file][declaration.index] = .{ .integer = value };
            return constants[declaration.file][declaration.index].?;
        }
        const saved_return = self.return_type;
        const saved_loop_depth = self.loop_depth;
        const saved_defer = self.inside_defer;
        const saved_type_values = self.allow_type_values;
        defer {
            self.allow_type_values = saved_type_values;
            self.return_type = saved_return;
            self.loop_depth = saved_loop_depth;
            self.inside_defer = saved_defer;
        }
        self.return_type = null;
        self.loop_depth = 0;
        self.inside_defer = false;
        self.allow_type_values = true;
        const ty = try self.checkExpr(initializer, null);
        const value = try self.evaluateCheckedExpression(initializer);
        self.types[declaration.file][declaration.index] = ty;
        constants[declaration.file][declaration.index] = value;
        return value;
    }

    /// True when `node`'s subtree references a local declared outside it
    /// (parameters and locals of enclosing scopes) — such comptime code
    /// cannot be lifted into a synthetic compile-time procedure.
    fn referencesOuterLocal(self: *ScalarChecker, node: Ast.NodeId) bool {
        const root_span = self.forest.span(node);
        var stack: std.ArrayList(Ast.NodeId) = .empty;
        defer stack.deinit(self.allocator);
        stack.append(self.allocator, node) catch return false;
        while (stack.pop()) |current| {
            if (current.file == node.file and self.forest.tag(current) == .identifier) {
                if (self.bindings[current.file][current.index]) |binding| {
                    switch (self.forest.tag(binding)) {
                        .inferred_decl, .typed_decl, .parameter, .capture => {
                            const span = self.forest.span(binding);
                            const inside = binding.file == node.file and span.start >= root_span.start and span.end <= root_span.end;
                            if (!inside) return true;
                        },
                        else => {},
                    }
                }
            }
            switch (self.forest.data(current)) {
                .node_range => for (self.children(current)) |child| {
                    stack.append(self.allocator, child) catch return false;
                },
                .node => |child_index| stack.append(self.allocator, .{ .file = current.file, .index = child_index }) catch return false,
                .node_and_node => |pair| {
                    stack.append(self.allocator, .{ .file = current.file, .index = pair[0] }) catch return false;
                    stack.append(self.allocator, .{ .file = current.file, .index = pair[1] }) catch return false;
                },
                else => {},
            }
        }
        return false;
    }

    fn evaluateCheckedExpression(self: *ScalarChecker, expression: Ast.NodeId) Error!Value {
        const evaluate = self.evaluator orelse return self.fail(expression, .expected_integer_constant);
        // The evaluator receives per-file checked storage aliased over the
        // checker's live tables, so preparations it triggers (which fill
        // those tables) are visible to IR lowering during evaluation.
        const snapshot_files = try self.allocator.alloc(ScalarFile.File, self.forest.fileCount());
        for (0..self.forest.fileCount()) |file| {
            snapshot_files[file] = .{
                .bindings = self.bindings[file],
                .types = self.types[file],
                .coercions = self.coercions.?[file],
                .constants = self.constants.?[file],
                .field_indices = self.field_indices.?[file],
                .externals = self.externals[file],
            };
        }
        const snapshot: ScalarFile = .{
            .files = snapshot_files,
            .owned = false,
            .enums = self.enums,
            .record_types = self.record_types,
            .record_arena = null,
        };
        defer snapshot.deinit(self.allocator);
        return evaluate.evaluate(evaluate.context, self.allocator, self.constant_allocator, self.forest, snapshot, expression, .{
            .context = self,
            .prepare = prepareProcedure,
            .layout_size = computedLayoutSize,
            .construct_record = constructRecord,
            .construct_anon_record = constructAnonRecord,
            .intern_slice = internSliceType,
            .intern_pointer = internPointerType,
            .intern_array = internArrayType,
            .type_table = currentTypeTable,
        }) catch |err| switch (err) {
            error.InvalidScalar => return error.InvalidScalar,
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                const failure = self.fail(expression, .constant_execution);
                self.diagnostic.execution_error = err;
                return failure;
            },
        };
    }

    fn characterValue(self: *ScalarChecker, node: Ast.NodeId) Error!i128 {
        const text = self.spelling(node);
        const inner = text[1 .. text.len - 1];
        if (inner.len == 0) return self.fail(node, .invalid_character_literal);
        if (inner[0] != '\\') {
            const width = std.unicode.utf8ByteSequenceLength(inner[0]) catch
                return self.fail(node, .invalid_character_literal);
            if (inner.len != width) return self.fail(node, .invalid_character_literal);
            return std.unicode.utf8Decode(inner) catch return self.fail(node, .invalid_character_literal);
        }
        return switch (std.zig.string_literal.parseCharLiteral(text)) {
            .success => |value| value,
            .failure => self.fail(node, .invalid_character_literal),
        };
    }

    fn untypedInteger(self: *ScalarChecker, node: Ast.NodeId) Error!?i128 {
        const tag = self.forest.tag(node);
        switch (tag) {
            .identifier, .field_access => {
                const declaration = self.bindings[node.file][node.index] orelse return null;
                if (!self.isConstant(declaration)) return null;
                const value = try self.namedValue(declaration, node);
                return if (self.types[declaration.file][declaration.index] == null) value.integer else null;
            },
            .literal => {
                const token = self.forest.mainToken(node);
                if (self.forest.tokenTag(token) == .char_literal) return try self.characterValue(node);
                if (!self.isNumber(node)) return null;
                if (isDecimalFloat(self.spelling(node))) return null;
                return decodeInteger(self.spelling(node), false) catch |err| return self.fail(node, switch (err) {
                    error.InvalidInteger => .invalid_integer,
                    error.OutOfRange => .out_of_range,
                });
            },
            .grouped_expr => return self.untypedInteger(self.forest.child(node)),
            .negate => {
                const operand = try self.untypedInteger(self.forest.child(node)) orelse return null;
                const value, const overflow = @subWithOverflow(@as(i128, 0), operand);
                if (overflow != 0) return self.fail(node, .constant_overflow);
                return value;
            },
            .bit_not => {
                const operand = try self.untypedInteger(self.forest.child(node)) orelse return null;
                return ~operand;
            },
            .bit_and, .bit_or, .bit_xor, .shift_left, .shift_right => {
                const left = try self.untypedInteger(self.forest.pair(node)[0]) orelse return null;
                const right = try self.untypedInteger(self.forest.pair(node)[1]) orelse return null;
                return switch (tag) {
                    .bit_and => left & right,
                    .bit_or => left | right,
                    .bit_xor => left ^ right,
                    .shift_left => blk: {
                        if (right < 0 or right >= 127) return null;
                        break :blk left << @as(u7, @intCast(right));
                    },
                    .shift_right => blk: {
                        if (right < 0 or right >= 127) return null;
                        break :blk left >> @as(u7, @intCast(right));
                    },
                    else => unreachable,
                };
            },
            .add, .sub, .mul => {
                const left = try self.untypedInteger(self.forest.pair(node)[0]) orelse return null;
                const right = try self.untypedInteger(self.forest.pair(node)[1]) orelse return null;
                const value, const overflow = switch (tag) {
                    .add => @addWithOverflow(left, right),
                    .sub => @subWithOverflow(left, right),
                    .mul => @mulWithOverflow(left, right),
                    else => unreachable,
                };
                if (overflow != 0) return self.fail(node, .constant_overflow);
                return value;
            },
            .wrapping_add, .wrapping_sub, .wrapping_mul => {
                const left = try self.untypedInteger(self.forest.pair(node)[0]) orelse return null;
                const right = try self.untypedInteger(self.forest.pair(node)[1]) orelse return null;
                return switch (tag) {
                    .wrapping_add => left +% right,
                    .wrapping_sub => left -% right,
                    .wrapping_mul => left *% right,
                    else => unreachable,
                };
            },
            else => return null,
        }
    }

    fn checkExpr(self: *ScalarChecker, node: Ast.NodeId, expected: ?ScalarType) Error!ScalarType {
        if (self.isUnboundName(node, "none")) {
            const target = expected orelse return self.fail(node, .expected_optional);
            if (target != .optional and target != .fallible_optional) return self.fail(node, .expected_optional);
            self.types[node.file][node.index] = if (target == .fallible_optional) target.success().? else target;
            if (self.coercions) |coercions| coercions[node.file][node.index].success = target == .fallible_optional;
            if (self.constants) |constants| constants[node.file][node.index] = .absent;
            return target;
        }
        if (expected) |target| {
            const tag = self.forest.tag(node);
            const contextual = tag == .if_expr or tag == .match_expr or tag == .grouped_expr or tag == .comptime_expr or
                ((tag == .call or tag == .pipe) and self.isUnboundName(callSite(self.forest, node).callee, "fail"));
            if (!contextual and target.liftedPayload() != null) {
                var wrapped = target;
                const actual = try self.concreteType(node);
                while (wrapped.liftedPayload()) |payload| {
                    if (actual != null and std.meta.eql(actual.?, wrapped)) break;
                    wrapped = payload;
                }
                if (!std.meta.eql(wrapped, target)) {
                    _ = try self.checkExpr(node, wrapped);
                    if (self.coercions) |coercions| {
                        coercions[node.file][node.index] = .{
                            .present = target == .optional or (target == .fallible_optional and wrapped != .optional),
                            .success = target.success() != null,
                        };
                    }
                    return target;
                }
            }
        }
        if (try self.untypedInteger(node)) |value| {
            const target = expected orelse default_integer;
            const converted: Value = switch (target) {
                .integer => blk: {
                    if (!integerFits(target.integer, value)) return self.fail(node, .out_of_range);
                    break :blk .{ .integer = value };
                },
                .float => |kind| blk: {
                    const magnitude = @abs(value);
                    const precision: u8 = if (kind == .f32) 24 else 53;
                    if (magnitude != 0 and 128 - @clz(magnitude) - @ctz(magnitude) > precision)
                        return self.fail(node, .inexact_integer_to_float);
                    break :blk .{ .float = @floatFromInt(value) };
                },
                else => return self.mismatch(node, target, default_integer),
            };
            if (self.constants) |constants| constants[node.file][node.index] = converted;
            self.types[node.file][node.index] = target;
            return target;
        }
        const tag = self.forest.tag(node);
        const ty: ScalarType = switch (tag) {
            .identifier => blk: {
                const declaration = self.bindings[node.file][node.index] orelse {
                    const value = builtinType(self.spelling(node)) orelse return self.fail(node, .unsupported_syntax);
                    if (!self.allow_type_values) return self.fail(node, .compile_time_type_required);
                    self.constants.?[node.file][node.index] = .{ .type_value = value };
                    break :blk .meta_type;
                };
                break :blk try self.checkReference(node, declaration);
            },
            .grouped_expr => try self.checkExpr(self.forest.child(node), expected),
            .block => blk: {
                // Block expression: value is the tail expression, or unit
                // when the block falls through without one.
                const result = try self.checkBlock(node, true, expected);
                break :blk switch (result) {
                    .value => |value_ty| value_ty,
                    .returns => expected orelse return self.fail(node, .no_branch_value),
                    .falls_through => .unit,
                };
            },
            .comptime_expr => blk: {
                // Evaluate the operand at compile time (like a named
                // constant) and fold the result into the constants table;
                // IR lowering emits it as a literal.
                const operand = self.forest.child(node);
                const saved_return = self.return_type;
                const saved_loop_depth = self.loop_depth;
                const saved_defer = self.inside_defer;
                const saved_type_values = self.allow_type_values;
                defer {
                    self.allow_type_values = saved_type_values;
                    self.return_type = saved_return;
                    self.loop_depth = saved_loop_depth;
                    self.inside_defer = saved_defer;
                }
                self.allow_type_values = true;
                self.loop_depth = 0;
                self.inside_defer = false;
                self.return_type = null;
                const ty: ScalarType = if (self.forest.tag(operand) == .block) blk2: {
                    const result = try self.checkBlock(operand, true, expected);
                    break :blk2 switch (result) {
                        .value => |value_ty| value_ty,
                        .returns => return self.fail(node, .missing_block_value),
                        .falls_through => .unit,
                    };
                } else try self.checkExpr(operand, expected);
                self.types[operand.file][operand.index] = ty;
                if (self.evaluator != null and self.constants != null and !self.referencesOuterLocal(operand)) {
                    const value = try self.evaluateCheckedExpression(operand);
                    self.constants.?[node.file][node.index] = value;
                }
                break :blk ty;
            },
            .address_of => blk: {
                const place = unwrapGroups(self.forest, self.forest.child(node));
                const target = expected orelse return self.fail(node, .expected_single_pointer);
                if (target != .pointer) return self.fail(node, .expected_single_pointer);
                const pointer = self.record_types.pointer(@backingInt(target.pointer)).?;
                const pointee = fieldType(self.record_types, pointer.pointee) orelse return self.fail(node, .unsupported_syntax);
                const place_type = try self.checkExpr(self.forest.child(node), null);
                switch (self.forest.tag(place)) {
                    .identifier => {
                        if (!self.isMutableLocal(place) or place_type == .array) return self.fail(place, .expected_local_address);
                    },
                    .index => {
                        const base, const subscript = self.forest.pair(place);
                        if (self.forest.tag(unwrapGroups(self.forest, subscript)) == .range or place_type == .array)
                            return self.fail(place, .expected_local_address);
                        switch (self.types[base.file][base.index].?) {
                            .slice, .many_pointer => {},
                            .array => if (!self.isMutableLocal(unwrapGroups(self.forest, base)))
                                return self.fail(place, .expected_local_address),
                            else => return self.fail(place, .expected_local_address),
                        }
                    },
                    .field_access => {
                        // The field chain must be rooted at a mutable local record;
                        // array-valued fields stay unsupported like array elements.
                        if (place_type == .array) return self.fail(place, .expected_local_address);
                        var root = place;
                        while (self.forest.tag(root) == .field_access)
                            root = unwrapGroups(self.forest, self.forest.child(root));
                        if (self.forest.tag(root) != .identifier or !self.isMutableLocal(root))
                            return self.fail(place, .expected_local_address);
                    },
                    else => return self.fail(place, .expected_local_address),
                }
                if (!std.meta.eql(pointee, place_type)) return self.mismatch(place, pointee, place_type);
                break :blk target;
            },
            .dereference => blk: {
                const base = try self.checkExpr(self.forest.child(node), null);
                if (base != .pointer) return self.fail(self.forest.child(node), .expected_single_pointer);
                const pointer = self.record_types.pointer(@backingInt(base.pointer)).?;
                break :blk fieldType(self.record_types, pointer.pointee) orelse return self.fail(node, .unsupported_syntax);
            },
            .call, .pipe => (try self.checkCall(node, expected)) orelse return self.fail(node, .void_value),
            .enum_literal => try self.checkVariant(node, node, .{}, expected),
            .struct_literal => try self.checkRecordLiteral(node),
            .array_literal => blk: {
                const target = expected orelse return self.fail(node, .expected_array_context);
                if (target != .array) return self.fail(node, .expected_array_context);
                const descriptor = self.record_types.array(target.array).?;
                const elements = self.children(node);
                if (elements.len != descriptor.ty.len) {
                    const err = self.fail(node, .array_element_count);
                    self.diagnostic.argument_counts = .{ .expected = descriptor.ty.len, .actual = elements.len };
                    return err;
                }
                const element_type = self.elementType(target) orelse return self.fail(node, .unsupported_syntax);
                for (elements) |element| {
                    _ = try self.checkExpr(element, element_type);
                    try self.checkNotEscaping(element);
                }
                break :blk target;
            },
            .field_access => blk: {
                if (self.bindings[node.file][node.index]) |declaration| break :blk try self.checkReference(node, declaration);
                const base = try self.checkExpr(self.forest.child(node), null);
                if (base == .slice or base == .array or base == .string) {
                    if (!std.mem.eql(u8, self.memberName(node), "len")) return self.fail(node, .unknown_field);
                    break :blk .{ .integer = .u64 };
                }
                if (base != .record) return self.fail(self.forest.child(node), .expected_record_value);
                const descriptor = self.record_types.record(base.record).?;
                const index = fieldIndex(descriptor, self.memberName(node)) orelse return self.fail(node, .unknown_field);
                self.field_indices.?[node.file][node.index] = index;
                break :blk fieldType(self.record_types, descriptor.fields[index].type_id) orelse
                    return self.fail(node, .unsupported_syntax);
            },
            .index => blk: {
                const base, const index = self.forest.pair(node);
                const base_type = try self.checkExpr(base, null);
                const element = self.elementType(base_type) orelse return self.fail(base, .expected_indexable);
                const unwrapped = unwrapGroups(self.forest, index);
                if (self.forest.tag(unwrapped) == .range) {
                    if (base_type == .array) {
                        const place = unwrapGroups(self.forest, base);
                        if (self.forest.tag(place) != .identifier) return self.fail(base, .expected_local_array);
                        const binding = self.bindings[place.file][place.index] orelse return self.fail(base, .expected_local_array);
                        if (self.forest.tag(binding) != .inferred_decl and self.forest.tag(binding) != .typed_decl)
                            return self.fail(base, .expected_local_array);
                        _ = try self.checkRange(unwrapped);
                        break :blk .{ .slice = self.record_types.array(base_type.array).?.slice };
                    }
                    if (base_type != .slice and base_type != .string) return self.fail(node, .expected_indexable);
                    _ = try self.checkRange(unwrapped);
                    break :blk base_type;
                }
                const index_type = try self.checkExpr(index, null);
                if (index_type != .integer) return self.fail(index, .expected_integer);
                break :blk element;
            },
            .if_expr => switch (try self.checkIfExpr(node, expected)) {
                .value => |value| value,
                .returns => expected orelse return self.fail(node, .no_branch_value),
                .falls_through => unreachable,
            },
            .match_expr => switch (try self.checkMatch(node, true, expected)) {
                .value => |value| value,
                .returns => expected orelse return self.fail(node, .no_branch_value),
                .falls_through => unreachable,
            },
            .try_expr => blk: {
                if (self.inside_defer) return self.fail(node, .defer_control_transfer);
                const operand = try self.checkExpr(self.forest.child(node), null);
                const payload = operand.success() orelse return self.fail(node, .expected_fallible);
                if (self.return_type == null or self.return_type.?.success() == null)
                    return self.fail(node, .try_outside_fallible);
                break :blk payload;
            },
            .recover => blk: {
                const left, const right = self.forest.pair(node);
                const operand = try self.checkExpr(left, null);
                const payload = operand.success() orelse return self.fail(left, .expected_fallible);
                switch (self.forest.tag(right)) {
                    .return_stmt => try self.checkReturn(right),
                    .block => {
                        if (try self.checkBlock(right, true, payload) == .falls_through)
                            return self.fail(right, .missing_block_value);
                    },
                    else => _ = try self.checkExpr(right, payload),
                }
                break :blk payload;
            },
            .logical_not => blk: {
                _ = try self.checkExpr(self.forest.child(node), .boolean);
                break :blk .boolean;
            },
            .logical_and, .logical_or => blk: {
                _ = try self.checkExpr(self.forest.pair(node)[0], .boolean);
                _ = try self.checkExpr(self.forest.pair(node)[1], .boolean);
                break :blk .boolean;
            },
            .equal, .not_equal, .less_than, .less_or_equal, .greater_than, .greater_or_equal => blk: {
                const left, const right = self.forest.pair(node);
                const operand_type = (try self.concreteType(left)) orelse (try self.concreteType(right)) orelse
                    if (self.hasFloatLiteral(left) or self.hasFloatLiteral(right)) ScalarType{ .float = .f64 } else default_integer;
                const equality = tag == .equal or tag == .not_equal;
                if (operand_type != .integer and operand_type != .float and
                    !(equality and (operand_type == .boolean or operand_type == .string or operand_type == .enumeration)))
                    return self.fail(node, .expected_numeric);
                _ = try self.checkExpr(left, operand_type);
                _ = try self.checkExpr(right, operand_type);
                break :blk .boolean;
            },
            .add, .sub, .mul, .div, .mod => blk: {
                const operand_type = (try self.concreteType(node)) orelse expected orelse
                    if (self.hasFloatLiteral(node)) ScalarType{ .float = .f64 } else default_integer;
                if (operand_type != .integer and (operand_type != .float or tag == .mod))
                    return self.fail(node, .expected_numeric);
                _ = try self.checkExpr(self.forest.pair(node)[0], operand_type);
                _ = try self.checkExpr(self.forest.pair(node)[1], operand_type);
                break :blk operand_type;
            },
            .negate => blk: {
                const operand = try self.checkExpr(self.forest.child(node), expected);
                if (operand != .integer and operand != .float) return self.fail(node, .expected_numeric);
                break :blk operand;
            },
            .bit_not => blk: {
                const operand = try self.checkExpr(self.forest.child(node), expected);
                if (operand != .integer) return self.fail(node, .expected_numeric);
                break :blk operand;
            },
            .anon_record_type => blk: {
                if (!self.allow_type_values) return self.fail(node, .compile_time_type_required);
                // Validate names now; construction is deferred to evaluation
                // (field types may mention type parameters, as with
                // record_type_of arguments).
                var names: std.StringHashMapUnmanaged(void) = .empty;
                defer names.deinit(self.allocator);
                for (self.children(node)) |child| {
                    if (self.forest.tag(child) != .field) continue;
                    const name = self.spelling(child);
                    if (!validFieldName(name)) return self.fail(child, .invalid_computed_field_name);
                    if ((try names.getOrPut(self.allocator, name)).found_existing)
                        return self.fail(child, .duplicate_computed_field_name);
                    // Call-typed fields (SliceOf(T), PairOf(u64), ...): check
                    // as meta expressions so IR types are populated. Pure
                    // type-syntax fields are validated at evaluation time.
                    const field_children = self.children(child);
                    const field_type = field_children[field_children.len - 1];
                    if (self.forest.tag(field_type) == .call)
                        _ = try self.checkExpr(field_type, .meta_type);
                }
                break :blk .meta_type;
            },
            .bit_and, .bit_or, .bit_xor, .wrapping_add, .wrapping_sub, .wrapping_mul => blk: {
                const operand_type = (try self.concreteType(node)) orelse expected orelse default_integer;
                if (operand_type != .integer) return self.fail(node, .expected_numeric);
                _ = try self.checkExpr(self.forest.pair(node)[0], operand_type);
                _ = try self.checkExpr(self.forest.pair(node)[1], operand_type);
                break :blk operand_type;
            },
            .shift_left, .shift_right => blk: {
                const operand_type = (try self.concreteType(node)) orelse expected orelse default_integer;
                if (operand_type != .integer) return self.fail(node, .expected_numeric);
                _ = try self.checkExpr(self.forest.pair(node)[0], operand_type);
                const count_type = try self.checkExpr(self.forest.pair(node)[1], null);
                if (count_type != .integer) return self.fail(self.forest.pair(node)[1], .expected_numeric);
                break :blk operand_type;
            },
            .literal => blk: {
                const token = self.forest.mainToken(node);
                switch (self.forest.tokenTag(token)) {
                    .number_literal => {
                        const target = expected orelse ScalarType{ .float = .f64 };
                        if (target != .float) return self.mismatch(node, target, .{ .float = .f64 });
                        const value = try self.floatLiteral(node, target.float);
                        if (self.constants) |constants| constants[node.file][node.index] = .{ .float = value };
                        break :blk target;
                    },
                    .keyword_true, .keyword_false => break :blk .boolean,
                    .string_literal => {
                        var discard: std.Io.Writer.Discarding = .init(&.{});
                        const result = std.zig.string_literal.parseWrite(&discard.writer, self.spelling(node)) catch unreachable;
                        if (result == .failure) return self.fail(node, .invalid_string);
                        if (expected) |target| {
                            if (target == .slice and self.record_types.sliceElement(target.slice) == .u8)
                                break :blk target;
                        }
                        break :blk .string;
                    },
                    else => return self.fail(node, .unsupported_syntax),
                }
            },
            else => return self.fail(node, .unsupported_syntax),
        };
        if (ty == .meta_type and !self.allow_type_values) return self.fail(node, .compile_time_type_required);
        if (expected) |target| {
            if (!std.meta.eql(target, ty)) return self.mismatch(node, target, ty);
        }
        self.types[node.file][node.index] = ty;
        return ty;
    }

    fn checkReference(self: *ScalarChecker, node: Ast.NodeId, declaration: Ast.NodeId) Error!ScalarType {
        if (self.forest.tag(declaration) == .named_decl and self.forest.tag(self.forest.child(declaration)) == .struct_type) {
            if (!self.allow_type_values) return self.fail(node, .compile_time_type_required);
            const key: Ast.ScopedName = .{ .module = self.forest.nodeModule(declaration), .name = self.spelling(declaration) };
            const id = if (self.active_layouts) |layouts| layouts.namedRecord(key) else self.record_types.namedRecord(key);
            self.constants.?[node.file][node.index] = .{ .type_value = .{ .record = id orelse return self.fail(node, .unknown_record) } };
            return .meta_type;
        }
        if (self.isConstant(declaration)) self.constants.?[node.file][node.index] = try self.namedValue(declaration, node);
        return self.types[declaration.file][declaration.index] orelse self.fail(node, .unsupported_syntax);
    }
};

pub fn unwrapGroups(forest: *const Ast.Forest, expression: Ast.NodeId) Ast.NodeId {
    var node = expression;
    while (forest.tag(node) == .grouped_expr) node = forest.child(node);
    return node;
}

pub const CallArguments = struct {
    first: ?Ast.NodeId = null,
    explicit: []const Ast.NodeId = &.{},

    pub fn len(arguments: CallArguments) usize {
        return arguments.explicit.len + @intFromBool(arguments.first != null);
    }

    pub fn at(arguments: CallArguments, index: usize) Ast.NodeId {
        if (arguments.first) |first| return if (index == 0) first else arguments.explicit[index - 1];
        return arguments.explicit[index];
    }
};

pub fn callSite(forest: *const Ast.Forest, node: Ast.NodeId) struct { callee: Ast.NodeId, arguments: CallArguments } {
    const first, const target = if (forest.tag(node) == .pipe) blk: {
        const pair = forest.pair(node);
        break :blk .{ @as(?Ast.NodeId, pair[0]), unwrapGroups(forest, pair[1]) };
    } else .{ @as(?Ast.NodeId, null), node };
    if (forest.tag(target) == .call) {
        const parts = forest.children(target);
        return .{ .callee = unwrapGroups(forest, parts[0]), .arguments = .{ .first = first, .explicit = parts[1..] } };
    }
    return .{ .callee = target, .arguments = .{ .first = first } };
}

fn assignmentRoot(forest: *const Ast.Forest, expression: Ast.NodeId) Ast.NodeId {
    var node = unwrapGroups(forest, expression);
    while (forest.tag(node) == .field_access)
        node = unwrapGroups(forest, forest.child(node));
    return node;
}

test "collect top-level names and report duplicate name spans" {
    const allocator = std.testing.allocator;
    const sources = [_][:0]const u8{
        "import std.io; first :: later; later :: 42;",
        "later :: 1; later :: 2;",
    };

    for (sources, 0..) |source, case_index| {
        var tokens: Ast.TokenList = .empty;
        var lexer = @import("tokenizer.zig").Tokenizer.init(source);
        while (true) {
            const token = lexer.next();
            try tokens.append(allocator, token);
            if (token.tag == .eof) break;
        }

        var parser = @import("parser.zig").Parser.init(allocator, source, tokens.slice());
        defer parser.deinit();
        const root = try parser.parseProgram();
        const ast = parser.takeAst();
        const forest = try Ast.Forest.single(allocator, ast);

        defer {
            var owned = forest;
            owned.deinit(allocator);
        }
        _ = root;

        var names: TopLevelNames = .{};
        defer names.deinit(allocator);
        const duplicate = try names.collect(allocator, &forest);
        if (case_index == 0) {
            try std.testing.expectEqual(null, duplicate);
            const declarations = forest.children(forest.root(0));
            try std.testing.expectEqual(declarations[1], names.lookup("first").?);
            try std.testing.expectEqual(declarations[2], names.lookup("later").?);
            try std.testing.expectEqual(null, names.lookup("std"));
        } else {
            const spans = duplicate.?;
            try std.testing.expectEqual(Ast.Span{ .start = 0, .end = 5 }, spans.first);
            try std.testing.expectEqual(Ast.Span{ .start = 12, .end = 17 }, spans.repeated);
            try std.testing.expectEqual(null, names.lookup("later"));
        }
    }
}

test "resolve parameters, locals and forward calls in source order" {
    const allocator = std.testing.allocator;
    const sources = [_][:0]const u8{
        "increment :: (n: u64) -> u64 { next := add_one(n); return next; } add_one :: (value: u64) -> u64 { return value + 1; }",
        "increment :: () -> u64 { next := next + 1; return next; }",
        "increment :: (n: u64) -> u64 { n := n + 1; return n; }",
    };
    for (sources, 0..) |source, case_index| {
        var tokens: Ast.TokenList = .empty;
        var lexer = @import("tokenizer.zig").Tokenizer.init(source);
        while (true) {
            const token = lexer.next();
            try tokens.append(allocator, token);
            if (token.tag == .eof) break;
        }

        var parser = @import("parser.zig").Parser.init(allocator, source, tokens.slice());
        defer parser.deinit();
        const root = try parser.parseProgram();
        const ast = parser.takeAst();
        const forest = try Ast.Forest.single(allocator, ast);

        defer {
            var owned = forest;
            owned.deinit(allocator);
        }
        _ = root;

        var globals: TopLevelNames = .{};
        defer globals.deinit(allocator);
        try std.testing.expectEqual(null, try globals.collect(allocator, &forest));
        const procedure = forest.child(globals.lookup("increment").?);
        const result = try resolveProcedure(allocator, &forest, &globals, procedure);
        defer if (result == .bindings) freeBindings(allocator, result.bindings);

        switch (case_index) {
            0 => {
                try std.testing.expect(result == .bindings);
                const expected_tags = [_]Ast.Node.Tag{ .named_decl, .parameter, .inferred_decl };
                var found: usize = 0;
                for (result.bindings) |entries| for (entries) |binding| {
                    const declaration = binding orelse continue;
                    try std.testing.expect(found < expected_tags.len);
                    try std.testing.expectEqual(expected_tags[found], forest.tag(declaration));
                    found += 1;
                };
                try std.testing.expectEqual(expected_tags.len, found);
            },
            1 => try std.testing.expectEqual(Ast.Span{ .start = 33, .end = 37 }, result.unknown_name),
            2 => try std.testing.expectEqual(Ast.Span{ .start = 31, .end = 32 }, result.duplicate_name.repeated),
            else => unreachable,
        }
    }
}

test "scalar checking applies operand and destination types to integer literals" {
    const allocator = std.testing.allocator;
    const cases = [_]struct {
        source: [:0]const u8,
        diagnostic: ?@FieldType(ScalarDiagnostic, "kind") = null,
        problem: []const u8 = "",
    }{
        .{ .source = "f :: (n: u64) -> u64 { next := n + 1; return 1 + next; }" },
        .{ .source = "f :: () -> i8 { return -128; }" },
        .{ .source = "f :: () -> u8 { return 256; }", .diagnostic = .out_of_range, .problem = "256" },
        .{ .source = "f :: () -> u64 { return true; }", .diagnostic = .type_mismatch, .problem = "true" },
        .{ .source = "f :: () -> u64 { return 1 + later(255); } later :: (n: u8) -> u64 { return 0; }" },
        .{ .source = "f :: () -> u64 { return later(256); } later :: (n: u8) -> u64 { return 0; }", .diagnostic = .out_of_range, .problem = "256" },
        .{ .source = "f :: () -> u64 { return later(1, 2); } later :: (n: u8) -> u64 { return 0; }", .diagnostic = .argument_count, .problem = "later(1, 2)" },
        .{ .source = "f :: () -> u64 { return later(true); } later :: (n: u64) -> u64 { return n; }", .diagnostic = .type_mismatch, .problem = "true" },
        .{ .source = "f :: (n: u64) -> u64 { return n(); }", .diagnostic = .not_callable, .problem = "n" },
    };

    for (cases) |case| {
        var tokens: Ast.TokenList = .empty;
        var lexer = @import("tokenizer.zig").Tokenizer.init(case.source);
        while (true) {
            const token = lexer.next();
            try tokens.append(allocator, token);
            if (token.tag == .eof) break;
        }

        var parser = @import("parser.zig").Parser.init(allocator, case.source, tokens.slice());
        defer parser.deinit();
        const root = try parser.parseProgram();
        const ast = parser.takeAst();
        const forest = try Ast.Forest.single(allocator, ast);

        defer {
            var owned = forest;
            owned.deinit(allocator);
        }
        _ = root;

        var globals: TopLevelNames = .{};
        defer globals.deinit(allocator);
        try std.testing.expectEqual(null, try globals.collect(allocator, &forest));
        const procedure = forest.child(globals.lookup("f").?);
        const resolution = try resolveProcedure(allocator, &forest, &globals, procedure);
        try std.testing.expect(resolution == .bindings);
        defer freeBindings(allocator, resolution.bindings);

        const result = try checkScalarProcedure(allocator, &forest, procedure, resolution.bindings);
        defer if (result == .types) freePerFile(allocator, result.types);
        if (case.diagnostic) |kind| {
            try std.testing.expect(result == .diagnostic);
            const diagnostic = result.diagnostic;
            try std.testing.expectEqual(kind, diagnostic.kind);
            try std.testing.expectEqualStrings(case.problem, case.source[diagnostic.span.start..diagnostic.span.end]);
            if (kind == .type_mismatch) {
                try std.testing.expectEqual(ScalarType{ .integer = .u64 }, diagnostic.expected.?);
                try std.testing.expectEqual(ScalarType.boolean, diagnostic.actual.?);
            }
            if (kind == .argument_count) {
                try std.testing.expectEqual(@as(usize, 1), diagnostic.argument_counts.?.expected);
                try std.testing.expectEqual(@as(usize, 2), diagnostic.argument_counts.?.actual);
            }
        } else {
            try std.testing.expect(result == .types);
            for (forest.tree(forest.root(0)).nodes.items(.tag), result.types[0]) |tag, ty| {
                if (tag == .add or tag == .inferred_decl)
                    try std.testing.expectEqual(ScalarType{ .integer = .u64 }, ty.?);
            }
        }
    }
}

test "check all scalar procedures with shared signatures and independent locals" {
    const allocator = std.testing.allocator;
    const cases = [_][:0]const u8{
        "a :: (n: u8) -> u8 { return b(n); } b :: (n: u8) -> u8 { return a(n); }",
        "a :: (n: u8) -> u8 { return n; } b :: () -> u8 { return n; }",
        "a :: () -> u8 { return b(); } b :: () -> u8 { return 256; }",
    };
    for (cases, 0..) |source, index| {
        var tokens: Ast.TokenList = .empty;
        var lexer = @import("tokenizer.zig").Tokenizer.init(source);
        while (true) {
            const token = lexer.next();
            try tokens.append(allocator, token);
            if (token.tag == .eof) break;
        }
        var parser = @import("parser.zig").Parser.init(allocator, source, tokens.slice());
        defer parser.deinit();
        const root = try parser.parseProgram();
        const ast = parser.takeAst();
        const forest = try Ast.Forest.single(allocator, ast);

        defer {
            var owned = forest;
            owned.deinit(allocator);
        }
        _ = root;

        const result = try checkScalarFile(allocator, &forest);
        defer if (result == .file) result.file.deinit(allocator);
        switch (index) {
            0 => {
                try std.testing.expect(result == .file);
                const expected = ScalarType{ .integer = .u8 };
                var checked_calls: usize = 0;
                for (forest.tree(forest.root(0)).nodes.items(.tag), 0..) |tag, node| {
                    if (tag != .call) continue;
                    try std.testing.expectEqual(expected, result.file.typeOf(.{ .file = 0, .index = @intCast(node) }).?);
                    checked_calls += 1;
                }
                try std.testing.expectEqual(@as(usize, 2), checked_calls);
            },
            1 => {
                try std.testing.expect(result == .resolution_error);
                try std.testing.expect(result.resolution_error == .unknown_name);
                const span = result.resolution_error.unknown_name;
                try std.testing.expectEqualStrings("n", source[span.start..span.end]);
            },
            2 => {
                try std.testing.expect(result == .type_error);
                try std.testing.expectEqual(.out_of_range, result.type_error.kind);
                const span = result.type_error.span;
                try std.testing.expectEqualStrings("256", source[span.start..span.end]);
            },
            else => unreachable,
        }
    }
}
