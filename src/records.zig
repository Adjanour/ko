const std = @import("std");
const Ast = @import("Ast.zig");

pub const TypeId = enum(u32) {
    boolean,
    i8,
    i16,
    i32,
    i64,
    u8,
    u16,
    u32,
    u64,
    f32,
    f64,
    record,
    unit = 0x3fff_fffe,
    string = 0x3fff_ffff,
    _,
};

pub const enum_base = 0x4000_0000;
pub const pointer_base = 0x8000_0000;
pub const slice_base = 0xc000_0000;
pub const array_base = 0xd000_0000;
pub const wrapper_base = 0xe000_0000;

pub fn enumId(index: usize) TypeId {
    return @fromBackingInt(@as(u32, @intCast(index)) + enum_base);
}

pub fn recordId(index: usize) TypeId {
    return @fromBackingInt(@intCast(@as(u32, @intCast(index)) + @backingInt(TypeId.record)));
}

pub const Layout = struct { size: usize, alignment: usize };
pub const ArrayType = struct { element: TypeId, len: u32 };
pub const ArrayLayout = struct {
    ty: ArrayType,
    slice: TypeId,
    layout: Layout = .{ .size = 0, .alignment = 0 },
};

pub const TargetLayout = struct {
    integer_alignments: [4]u8,
    float_alignments: ?[2]u8 = null,
    pointer_size: u8 = @sizeOf(*u8),
    pointer_alignment: u8 = @alignOf(*u8),

    pub const native: TargetLayout = .{
        .integer_alignments = .{ @alignOf(u8), @alignOf(u16), @alignOf(u32), @alignOf(u64) },
        .float_alignments = .{ @alignOf(f32), @alignOf(f64) },
    };

    pub fn validate(target: TargetLayout) error{InvalidTargetLayout}!void {
        if (!std.math.isPowerOfTwo(target.pointer_size) or
            !std.math.isPowerOfTwo(target.pointer_alignment) or
            target.pointer_alignment > target.pointer_size) return error.InvalidTargetLayout;
        for (target.integer_alignments, 0..) |alignment, index| {
            const size = @as(u8, 1) << @as(u3, @intCast(index));
            if (!std.math.isPowerOfTwo(alignment) or alignment > size) return error.InvalidTargetLayout;
        }
        if (target.float_alignments) |alignments| {
            for (alignments, [_]u8{ 4, 8 }) |alignment, size| {
                if (!std.math.isPowerOfTwo(alignment) or alignment > size) return error.InvalidTargetLayout;
            }
        }
    }

    pub fn primitive(target: TargetLayout, kind: TypeId) Layout {
        const index: u2 = switch (kind) {
            .boolean => return .{ .size = 1, .alignment = 1 },
            .i8, .u8 => 0,
            .i16, .u16 => 1,
            .i32, .u32, .f32 => 2,
            .i64, .u64, .f64 => 3,
            else => unreachable,
        };
        const alignment = if (target.float_alignments != null and (kind == .f32 or kind == .f64))
            target.float_alignments.?[index - 2]
        else
            target.integer_alignments[index];
        return .{ .size = @as(usize, 1) << index, .alignment = alignment };
    }
};

pub const Field = struct {
    name: []const u8,
    offset: usize,
    size: usize,
    type_id: TypeId,
};

pub const FieldSpec = struct { name: []const u8, type_id: TypeId };

/// Lay out an unnamed record whose field types already have layouts.
pub fn layoutComputedRecord(
    allocator: std.mem.Allocator,
    target: TargetLayout,
    types: TypeTable,
    specs: []const FieldSpec,
) RecordLayouts.LayoutError!Descriptor {
    return layoutComputedFields(allocator, ReadyLayouts{ .target = target, .types = types }, specs);
}

const ReadyLayouts = struct {
    target: TargetLayout,
    types: TypeTable,

    fn fieldLayout(self: ReadyLayouts, id: TypeId) RecordLayouts.LayoutError!Layout {
        if (@backingInt(id) < @backingInt(TypeId.record)) return self.target.primitive(id);
        if (id == .unit) return .{ .size = 0, .alignment = 1 };
        if (id == .string)
            return .{ .size = 2 * @as(usize, self.target.pointer_size), .alignment = self.target.pointer_alignment };
        if (self.types.record(id)) |descriptor|
            return .{ .size = descriptor.size, .alignment = descriptor.alignment };
        if (self.types.enumeration(id)) |layout|
            return .{ .size = layout.size, .alignment = layout.alignment };
        if (self.types.pointer(@backingInt(id)) != null)
            return .{ .size = self.target.pointer_size, .alignment = self.target.pointer_alignment };
        if (self.types.sliceElement(id) != null)
            return .{ .size = 2 * @as(usize, self.target.pointer_size), .alignment = self.target.pointer_alignment };
        if (self.types.array(id)) |layout| {
            if (layout.layout.alignment != 0) return layout.layout;
            // Fallback-appended arrays may carry a zero layout: derive it.
            const element_layout = try self.fieldLayout(layout.ty.element);
            const size = std.math.mul(usize, element_layout.size, layout.ty.len) catch return error.RecordLayoutOverflow;
            return .{ .size = size, .alignment = element_layout.alignment };
        }
        const raw = @backingInt(id);
        if (raw >= wrapper_base) {
            const index = raw - wrapper_base;
            if (index < self.types.wrappers.len) {
                const wrapped = self.types.wrappers[index];
                if (wrapped.size != 0 or wrapped.alignment != 0)
                    return .{ .size = wrapped.size, .alignment = wrapped.alignment };
                // Not yet laid out in this table: compute from payload.
                const payload_layout = try self.fieldLayout(wrapped.ty.payload);
                const compare_layout = try self.fieldLayout(if (wrapped.ty.kind == .fallible) .string else wrapped.ty.payload);
                const content_size = @max(payload_layout.size, compare_layout.size);
                const end = try alignSize(wrapped.payload_offset + content_size, @max(payload_layout.alignment, compare_layout.alignment));
                return .{ .size = end, .alignment = @max(payload_layout.alignment, compare_layout.alignment) };
            }
        }
        return error.UnsupportedFieldType;
    }
};

/// Compute a wrapper's layout against a finished type table (mirrors
/// RecordLayouts.layoutOf's lazy computation), for wrappers appended
/// after the layout pass (computed-record fallback interning).
pub fn layoutWrapperReady(target: TargetLayout, types: TypeTable, wrapped: WrappedType) RecordLayouts.LayoutError!WrappedLayout {
    const ready: ReadyLayouts = .{ .target = target, .types = types };
    var payload = try ready.fieldLayout(wrapped.payload);
    if (wrapped.kind == .fallible) {
        const failure = try ready.fieldLayout(.string);
        payload.size = @max(payload.size, failure.size);
        payload.alignment = @max(payload.alignment, failure.alignment);
    }
    const offset = try alignSize(1, payload.alignment);
    const end = std.math.add(usize, offset, payload.size) catch return error.RecordLayoutOverflow;
    const size = try alignSize(end, payload.alignment);
    return .{ .ty = wrapped, .size = size, .alignment = payload.alignment, .payload_offset = offset };
}

fn layoutComputedFields(
    allocator: std.mem.Allocator,
    layouts: anytype,
    specs: []const FieldSpec,
) RecordLayouts.LayoutError!Descriptor {
    const fields = try allocator.alloc(Field, specs.len);
    var layout: RecordSize = .{};
    for (specs, fields) |spec, *field| {
        const field_layout = try layouts.fieldLayout(spec.type_id);
        field.* = .{
            .name = spec.name,
            .offset = try layout.addField(field_layout),
            .size = field_layout.size,
            .type_id = spec.type_id,
        };
    }
    return layout.descriptor("", fields);
}

pub const Descriptor = struct {
    name: []const u8,
    module: usize = 0,
    size: usize,
    alignment: usize,
    fields: []const Field,
};

pub const Pointer = struct {
    kind: enum { single, many },
    pointee: TypeId,
};

pub const EnumLayout = struct {
    name: []const u8,
    module: usize = 0,
    declaration: Ast.NodeId,
    size: usize,
    alignment: usize,
    tag_type: TypeId,
    payload_offset: usize,
    variants: []const Descriptor,
};

pub const WrappedType = struct {
    kind: enum { optional, fallible },
    payload: TypeId,
};

pub const WrappedLayout = struct {
    ty: WrappedType,
    size: usize = 0,
    alignment: usize = 0,
    payload_offset: usize = 0,
};

pub const TypeTable = struct {
    records: []const Descriptor,
    pointers: []const Pointer,
    enums: []const EnumLayout = &.{},
    slice_elements: []const TypeId = &.{},
    arrays: []const ArrayLayout = &.{},
    wrappers: []const WrappedLayout = &.{},
    /// Per-file annotation type tables, indexed by file-local node index.
    annotation_types: []const []const ?TypeId = &.{},

    /// Nominal declarations keep their source-order IDs as generation adds new declarations.
    pub fn namedRecords(self: TypeTable) []const Descriptor {
        for (self.records, 0..) |descriptor, index| {
            if (descriptor.name.len == 0) return self.records[0..index];
        }
        return self.records;
    }

    pub fn wrapped(self: TypeTable, id: TypeId) ?*const WrappedLayout {
        const index = std.math.sub(usize, @backingInt(id), wrapper_base) catch return null;
        if (index >= self.wrappers.len) return null;
        return &self.wrappers[index];
    }

    pub fn sliceElement(self: TypeTable, id: TypeId) ?TypeId {
        const index = std.math.sub(usize, @backingInt(id), slice_base) catch return null;
        if (index >= self.slice_elements.len) return null;
        return self.slice_elements[index];
    }

    pub fn array(self: TypeTable, id: TypeId) ?ArrayLayout {
        const index = std.math.sub(usize, @backingInt(id), array_base) catch return null;
        return if (index < self.arrays.len) self.arrays[index] else null;
    }

    pub fn enumeration(self: TypeTable, id: TypeId) ?*const EnumLayout {
        const index = std.math.sub(usize, @backingInt(id), enum_base) catch return null;
        if (index >= self.enums.len) return null;
        return &self.enums[index];
    }

    pub fn record(self: TypeTable, id: TypeId) ?*const Descriptor {
        const index = std.math.sub(usize, @backingInt(id), @backingInt(TypeId.record)) catch return null;
        if (index >= self.records.len) return null;
        return &self.records[index];
    }

    pub fn namedRecord(self: TypeTable, key: Ast.ScopedName) ?TypeId {
        for (self.namedRecords(), 0..) |descriptor, index| {
            if (descriptor.module == key.module and std.mem.eql(u8, descriptor.name, key.name)) return recordId(index);
        }
        return null;
    }

    pub fn pointer(self: TypeTable, id: usize) ?Pointer {
        const index = std.math.sub(usize, id, pointer_base) catch return null;
        if (index >= self.pointers.len) return null;
        return self.pointers[index];
    }
};

/// The caller supplies the nominal declarations in source order and owns the allocation arena.
pub fn check(allocator: std.mem.Allocator, target: TargetLayout, forest: *const Ast.Forest, declarations: []const Ast.NodeId) !TypeTable {
    var failure_node: Ast.NodeId = undefined;
    return checkWithDiagnostic(allocator, target, forest, declarations, &failure_node);
}

pub fn checkWithDiagnostic(
    allocator: std.mem.Allocator,
    target: TargetLayout,
    forest: *const Ast.Forest,
    declarations: []const Ast.NodeId,
    failure_node: *Ast.NodeId,
) !TypeTable {
    return checkTypes(allocator, target, forest, declarations, failure_node, false);
}

pub fn checkTypes(
    allocator: std.mem.Allocator,
    target: TargetLayout,
    forest: *const Ast.Forest,
    declarations: []const Ast.NodeId,
    failure_node: *Ast.NodeId,
    include_annotations: bool,
) !TypeTable {
    return checkTypesWithResolver(allocator, target, forest, declarations, failure_node, include_annotations, null);
}

pub const FieldTypeResolver = struct {
    context: *anyopaque,
    resolve: *const fn (*anyopaque, *RecordLayouts, Ast.NodeId) RecordLayouts.LayoutError!TypeId,
    array_length: *const fn (*anyopaque, *RecordLayouts, Ast.NodeId) RecordLayouts.LayoutError!u32,
    /// Resolve a named type that isn't a written record/enum declaration
    /// (e.g. a computed-record alias) to its TypeId, if it denotes one.
    resolve_named: ?*const fn (*anyopaque, *RecordLayouts, Ast.NodeId) RecordLayouts.LayoutError!?TypeId = null,
};

pub fn checkTypesWithResolver(
    allocator: std.mem.Allocator,
    target: TargetLayout,
    forest: *const Ast.Forest,
    declarations: []const Ast.NodeId,
    failure_node: *Ast.NodeId,
    include_annotations: bool,
    field_type_resolver: ?FieldTypeResolver,
) !TypeTable {
    try target.validate();
    if (declarations.len == 0 and !include_annotations and field_type_resolver == null) return error.ExpectedRecord;
    if (declarations.len != 0) failure_node.* = declarations[0];
    if (declarations.len >= enum_base - @backingInt(TypeId.record) - 1) return error.TooManyRecords;
    var names: std.HashMapUnmanaged(Ast.ScopedName, TypeId, Ast.ScopedName.Context, 80) = .empty;
    defer names.deinit(allocator);
    var record_nodes: std.ArrayList(Ast.NodeId) = .empty;
    defer record_nodes.deinit(allocator);
    var enum_nodes: std.ArrayList(Ast.NodeId) = .empty;
    defer enum_nodes.deinit(allocator);
    for (declarations) |declaration| {
        failure_node.* = declaration;
        if (forest.tag(declaration) != .named_decl) return error.ExpectedRecord;
        const name = forest.spelling(declaration);
        if (primitiveId(name) != null or std.mem.eql(u8, name, "void"))
            return error.ReservedTypeName;
        const entry = try names.getOrPut(allocator, .{ .module = forest.nodeModule(declaration), .name = name });
        if (entry.found_existing) return error.DuplicateRecord;
        switch (forest.tag(forest.child(declaration))) {
            .struct_type => {
                entry.value_ptr.* = recordId(record_nodes.items.len);
                try record_nodes.append(allocator, declaration);
            },
            .enum_type => {
                entry.value_ptr.* = enumId(enum_nodes.items.len);
                try enum_nodes.append(allocator, declaration);
            },
            else => return error.ExpectedRecord,
        }
    }
    const descriptors = try allocator.alloc(Descriptor, record_nodes.items.len);
    const enums = try allocator.alloc(EnumLayout, enum_nodes.items.len);
    const states = try allocator.alloc(RecordLayouts.State, record_nodes.items.len + enum_nodes.items.len);
    defer allocator.free(states);
    @memset(states, .pending);
    var layouts: RecordLayouts = .{
        .allocator = allocator,
        .target = target,
        .forest = forest,
        .declarations = record_nodes.items,
        .enum_declarations = enum_nodes.items,
        .names = names,
        .descriptors = descriptors,
        .enums = enums,
        .states = states,
        .failure_node = failure_node,
        .field_type_resolver = field_type_resolver,
    };
    defer layouts.pointer_ids.deinit(allocator);
    defer layouts.slice_ids.deinit(allocator);
    defer layouts.array_ids.deinit(allocator);
    defer layouts.wrapper_ids.deinit(allocator);
    defer layouts.computed_types.deinit(allocator);
    defer layouts.computed_records.deinit(allocator);
    for (record_nodes.items, 0..) |_, index| try layouts.resolve(index, 0);
    for (enum_nodes.items, 0..) |_, index| try layouts.resolveEnum(index, 0);
    layouts.resolve_computed_fields = false;
    const annotation_types = if (include_annotations) blk: {
        const per_file = try allocator.alloc([]?TypeId, forest.fileCount());
        for (0..forest.fileCount()) |file| {
            const nodes = try allocator.alloc(?TypeId, forest.nodeCount(@intCast(file)));
            @memset(nodes, null);
            per_file[file] = nodes;
            const tree_tags = forest.trees[file].nodes.items(.tag);
            for (tree_tags, 0..) |tag, index| switch (tag) {
                .type_slice, .type_array, .type_optional, .type_error_union, .type_pointer, .type_many_pointer => {
                    // Unresolvable here (e.g. element is a type parameter
                    // instantiated later): leave null; annotation() falls
                    // back to resolving/interning at check time.
                    nodes[index] = layouts.resolveType(.{ .file = @intCast(file), .index = @intCast(index) }) catch |err| switch (err) {
                        error.UnknownFieldType => null,
                        else => return err,
                    };
                },
                else => {},
            };
        }
        break :blk per_file;
    } else &.{};
    for (0..layouts.wrappers.items.len) |index| _ = try layouts.layoutOf(
        @fromBackingInt(wrapper_base + @as(u32, @intCast(index))),
        0,
    );
    for (0..layouts.arrays.items.len) |index| _ = try layouts.layoutOf(
        @fromBackingInt(array_base + @as(u32, @intCast(index))),
        0,
    );
    return .{
        .records = if (layouts.computed_records.items.len == 0)
            descriptors
        else
            try std.mem.concat(allocator, Descriptor, &.{ descriptors, layouts.computed_records.items }),
        .pointers = try layouts.pointers.toOwnedSlice(allocator),
        .enums = enums,
        .slice_elements = try layouts.slices.toOwnedSlice(allocator),
        .arrays = try layouts.arrays.toOwnedSlice(allocator),
        .wrappers = try layouts.wrappers.toOwnedSlice(allocator),
        .annotation_types = annotation_types,
    };
}

pub const RecordLayouts = struct {
    const State = enum { pending, visiting, ready };
    pub const LayoutError = std.mem.Allocator.Error || error{
        InvalidComputedFieldType,
        RecursiveRecordLayout,
        RecordLayoutDepthExceeded,
        UnsupportedRecordMember,
        UnsupportedFieldType,
        UnknownFieldType,
        InvalidArrayLength,
        PrivateFieldType,
        TooManyTypes,
        DuplicateField,
        DuplicateVariant,
        DuplicatePayloadName,
        RecordLayoutOverflow,
    };
    allocator: std.mem.Allocator,
    target: TargetLayout,
    forest: *const Ast.Forest,
    declarations: []const Ast.NodeId,
    enum_declarations: []const Ast.NodeId,
    names: std.HashMapUnmanaged(Ast.ScopedName, TypeId, Ast.ScopedName.Context, 80),
    descriptors: []Descriptor,
    enums: []EnumLayout,
    states: []State,
    failure_node: *Ast.NodeId,
    field_type_resolver: ?FieldTypeResolver,
    resolve_computed_fields: bool = true,
    computed_types: std.AutoHashMapUnmanaged(Ast.NodeId, TypeId) = .empty,
    computed_records: std.ArrayList(Descriptor) = .empty,
    pointers: std.ArrayList(Pointer) = .empty,
    pointer_ids: std.AutoHashMapUnmanaged(Pointer, TypeId) = .empty,
    slices: std.ArrayList(TypeId) = .empty,
    slice_ids: std.AutoHashMapUnmanaged(TypeId, TypeId) = .empty,
    arrays: std.ArrayList(ArrayLayout) = .empty,
    array_ids: std.AutoHashMapUnmanaged(ArrayType, TypeId) = .empty,
    wrappers: std.ArrayList(WrappedLayout) = .empty,
    wrapper_ids: std.AutoHashMapUnmanaged(WrappedType, TypeId) = .empty,

    fn resolveType(self: *RecordLayouts, node: Ast.NodeId) LayoutError!TypeId {
        self.failure_node.* = node;
        const forest = self.forest;
        const tag = forest.tag(node);
        switch (tag) {
            .type_named => {
                const start = forest.mainToken(node);
                const end = forest.tokenData(node);
                const key = forest.scopedPath(start, end) orelse return error.UnknownFieldType;
                if (self.names.get(key)) |id| {
                    const raw = @backingInt(id);
                    // Written declarations get a visibility check; computed
                    // records (ids past the written range, cached by the
                    // resolver callback) were already visibility-checked.
                    if (raw >= enum_base) {
                        if (raw - enum_base < self.enum_declarations.len) {
                            const declaration = self.enum_declarations[raw - enum_base];
                            if (!forest.isVisibleFrom(declaration, forest.nodeModule(node))) return error.PrivateFieldType;
                        }
                    } else if (raw - @backingInt(TypeId.record) < self.declarations.len) {
                        const declaration = self.declarations[raw - @backingInt(TypeId.record)];
                        if (!forest.isVisibleFrom(declaration, forest.nodeModule(node))) return error.PrivateFieldType;
                    }
                    return id;
                }
                if (end.index == start.index + 1) {
                    if (primitiveId(key.name)) |id| return id;
                }
                // Computed-record aliases (and other type-valued constants)
                // are not written declarations: ask the resolver, cache.
                if (self.field_type_resolver) |resolver| {
                    if (resolver.resolve_named) |resolve_named| {
                        if (try resolve_named(resolver.context, self, node)) |id| {
                            try self.names.put(self.allocator, key, id);
                            return id;
                        }
                    }
                }
                return error.UnknownFieldType;
            },
            .type_pointer, .type_many_pointer => {
                const pointee = try self.resolveType(forest.child(node));
                const pointer: Pointer = .{ .kind = if (tag == .type_pointer) .single else .many, .pointee = pointee };
                if (self.pointer_ids.get(pointer)) |existing| return existing;
                const index = self.pointers.items.len;
                if (index >= slice_base - pointer_base) return error.TooManyTypes;
                const id: TypeId = @fromBackingInt(@as(u32, @intCast(index)) + pointer_base);
                try self.pointers.append(self.allocator, pointer);
                try self.pointer_ids.put(self.allocator, pointer, id);
                return id;
            },
            .type_slice => return self.internSlice(try self.resolveType(forest.child(node))),
            .type_array => {
                const length_node, const element_node = forest.pair(node);
                const len = if (forest.tag(length_node) == .literal)
                    arrayLength(forest.spelling(length_node)) catch {
                        self.failure_node.* = length_node;
                        return error.InvalidArrayLength;
                    }
                else if (self.field_type_resolver) |resolver|
                    try resolver.array_length(resolver.context, self, length_node)
                else {
                    self.failure_node.* = length_node;
                    return error.InvalidArrayLength;
                };
                const ty: ArrayType = .{ .element = try self.resolveType(element_node), .len = len };
                if (self.array_ids.get(ty)) |existing| return existing;
                const index = self.arrays.items.len;
                if (index >= wrapper_base - array_base) return error.TooManyTypes;
                const id: TypeId = @fromBackingInt(array_base + @as(u32, @intCast(index)));
                const slice = try self.internSlice(ty.element);
                try self.arrays.append(self.allocator, .{ .ty = ty, .slice = slice });
                try self.array_ids.put(self.allocator, ty, id);
                return id;
            },
            .type_optional, .type_error_union => {
                const payload = try self.resolveType(forest.child(node));
                const wrapped: WrappedType = .{ .kind = if (tag == .type_optional) .optional else .fallible, .payload = payload };
                return self.internWrapper(wrapped);
            },
            .call => {
                if (self.computed_types.get(node)) |id| return id;
                if (!self.resolve_computed_fields) return error.UnsupportedFieldType;
                const resolver = self.field_type_resolver orelse return error.UnsupportedFieldType;
                const id = try resolver.resolve(resolver.context, self, node);
                try self.computed_types.put(self.allocator, node, id);
                return id;
            },
            else => return error.UnsupportedFieldType,
        }
    }

    pub fn namedLayout(self: *RecordLayouts, key: Ast.ScopedName) LayoutError!Layout {
        const id = self.names.get(key) orelse primitiveId(key.name) orelse return error.UnknownFieldType;
        return self.layoutOf(id, 0);
    }

    pub fn namedRecord(self: *const RecordLayouts, key: Ast.ScopedName) ?TypeId {
        const id = self.names.get(key) orelse return null;
        return if (@backingInt(id) < enum_base) id else null;
    }

    pub fn appendComputedRecord(self: *RecordLayouts, specs: []const FieldSpec) LayoutError!TypeId {
        // Laying out a field can append other computed records first.
        const descriptor = try layoutComputedFields(self.allocator, self, specs);
        const index = self.descriptors.len + self.computed_records.items.len;
        if (index >= @backingInt(TypeId.string) - @backingInt(TypeId.record)) return error.TooManyTypes;
        try self.computed_records.append(self.allocator, descriptor);
        return recordId(index);
    }

    fn fieldLayout(self: *RecordLayouts, id: TypeId) LayoutError!Layout {
        return self.layoutOf(id, 0);
    }

    pub fn internPointer(self: *RecordLayouts, pointer: Pointer) LayoutError!TypeId {
        if (self.pointer_ids.get(pointer)) |existing| return existing;
        const index = self.pointers.items.len;
        if (index >= slice_base - pointer_base) return error.TooManyTypes;
        const id: TypeId = @fromBackingInt(@as(u32, @intCast(index)) + pointer_base);
        try self.pointers.append(self.allocator, pointer);
        try self.pointer_ids.put(self.allocator, pointer, id);
        return id;
    }

    pub fn internArray(self: *RecordLayouts, ty: ArrayType) LayoutError!TypeId {
        if (self.array_ids.get(ty)) |existing| return existing;
        const index = self.arrays.items.len;
        if (index >= wrapper_base - array_base) return error.TooManyTypes;
        const id: TypeId = @fromBackingInt(array_base + @as(u32, @intCast(index)));
        const slice = try self.internSlice(ty.element);
        try self.arrays.append(self.allocator, .{ .ty = ty, .slice = slice });
        try self.array_ids.put(self.allocator, ty, id);
        return id;
    }

    pub fn internSlice(self: *RecordLayouts, element: TypeId) LayoutError!TypeId {
        if (self.slice_ids.get(element)) |existing| return existing;
        const index = self.slices.items.len;
        if (index >= array_base - slice_base) return error.TooManyTypes;
        const id: TypeId = @fromBackingInt(slice_base + @as(u32, @intCast(index)));
        try self.slices.append(self.allocator, element);
        try self.slice_ids.put(self.allocator, element, id);
        return id;
    }

    pub fn internWrapper(self: *RecordLayouts, wrapped: WrappedType) LayoutError!TypeId {
        if (self.wrapper_ids.get(wrapped)) |existing| return existing;
        const index = self.wrappers.items.len;
        if (index > std.math.maxInt(u32) - wrapper_base) return error.TooManyTypes;
        const id: TypeId = @fromBackingInt(@as(u32, @intCast(index)) + wrapper_base);
        try self.wrappers.append(self.allocator, .{ .ty = wrapped });
        try self.wrapper_ids.put(self.allocator, wrapped, id);
        return id;
    }

    fn layoutOf(self: *RecordLayouts, kind: TypeId, depth: usize) LayoutError!Layout {
        const id = @backingInt(kind);
        if (depth == 256) return error.RecordLayoutDepthExceeded;
        const first_record = @backingInt(TypeId.record);
        if (kind == .unit) return .{ .size = 0, .alignment = 1 };
        if (id < first_record) return self.target.primitive(kind);
        if (id >= wrapper_base) {
            const index = id - wrapper_base;
            const wrapper = self.wrappers.items[index];
            if (wrapper.alignment != 0) return .{ .size = wrapper.size, .alignment = wrapper.alignment };
            var payload = try self.layoutOf(wrapper.ty.payload, depth + 1);
            if (wrapper.ty.kind == .fallible) {
                const failure = try self.layoutOf(.string, depth + 1);
                payload.size = @max(payload.size, failure.size);
                payload.alignment = @max(payload.alignment, failure.alignment);
            }
            const offset = try alignSize(1, payload.alignment);
            const end = std.math.add(usize, offset, payload.size) catch return error.RecordLayoutOverflow;
            const size = try alignSize(end, payload.alignment);
            self.wrappers.items[index] = .{
                .ty = wrapper.ty,
                .size = size,
                .alignment = payload.alignment,
                .payload_offset = offset,
            };
            return .{ .size = size, .alignment = payload.alignment };
        }
        if (id >= array_base) {
            const index = id - array_base;
            const array = self.arrays.items[index];
            if (array.layout.alignment != 0) return array.layout;
            const element = try self.layoutOf(array.ty.element, depth + 1);
            const size = std.math.mul(usize, element.size, array.ty.len) catch return error.RecordLayoutOverflow;
            const layout: Layout = .{ .size = size, .alignment = element.alignment };
            self.arrays.items[index].layout = layout;
            return layout;
        }
        if (kind == .string or id >= slice_base)
            return .{ .size = 2 * @as(usize, self.target.pointer_size), .alignment = self.target.pointer_alignment };
        if (id >= pointer_base)
            return .{ .size = self.target.pointer_size, .alignment = self.target.pointer_alignment };
        if (id >= enum_base) {
            const index = id - enum_base;
            try self.resolveEnum(index, depth + 1);
            const descriptor = self.enums[index];
            return .{ .size = descriptor.size, .alignment = descriptor.alignment };
        }
        const index = id - first_record;
        if (index >= self.descriptors.len) {
            const computed_index = index - self.descriptors.len;
            if (computed_index >= self.computed_records.items.len) return error.UnsupportedFieldType;
            const descriptor = self.computed_records.items[computed_index];
            return .{ .size = descriptor.size, .alignment = descriptor.alignment };
        }
        try self.resolve(index, depth + 1);
        const descriptor = self.descriptors[index];
        return .{ .size = descriptor.size, .alignment = descriptor.alignment };
    }

    fn resolve(self: *RecordLayouts, index: usize, depth: usize) LayoutError!void {
        switch (self.states[index]) {
            .ready => return,
            .visiting => return error.RecursiveRecordLayout,
            .pending => {},
        }
        if (depth == 256) return error.RecordLayoutDepthExceeded;
        self.states[index] = .visiting;
        const declaration = self.declarations[index];
        const members = self.forest.children(self.forest.child(declaration));
        self.descriptors[index] = try self.layoutFields(self.forest.spelling(declaration), members, false, depth);
        self.descriptors[index].module = self.forest.nodeModule(declaration);
        self.states[index] = .ready;
    }

    fn resolveEnum(self: *RecordLayouts, index: usize, depth: usize) LayoutError!void {
        const state = &self.states[self.descriptors.len + index];
        switch (state.*) {
            .ready => return,
            .visiting => return error.RecursiveRecordLayout,
            .pending => {},
        }
        if (depth == 256) return error.RecordLayoutDepthExceeded;
        state.* = .visiting;
        const forest = self.forest;
        const declaration = self.enum_declarations[index];
        const members = forest.children(forest.child(declaration));
        const variants = try self.allocator.alloc(Descriptor, members.len);
        var names: std.StringHashMapUnmanaged(void) = .empty;
        defer names.deinit(self.allocator);
        var payload_size: usize = 0;
        var payload_alignment: usize = 1;
        for (members, variants) |member, *variant| {
            self.failure_node.* = member;
            if (forest.tag(member) != .variant) return error.UnsupportedRecordMember;
            const name = forest.spelling(member);
            if ((try names.getOrPut(self.allocator, name)).found_existing) return error.DuplicateVariant;
            const payload_members = forest.children(member);
            variant.* = try self.layoutFields(name, payload_members, true, depth);
            payload_size = @max(payload_size, variant.size);
            payload_alignment = @max(payload_alignment, variant.alignment);
        }
        const tag_type: TypeId = if (members.len <= 256) .u8 else if (members.len <= 65_536) .u16 else .u32;
        const tag = self.target.primitive(tag_type);
        const payload_offset = try alignSize(tag.size, payload_alignment);
        const end = std.math.add(usize, payload_offset, payload_size) catch return error.RecordLayoutOverflow;
        const alignment = @max(tag.alignment, payload_alignment);
        self.enums[index] = .{
            .name = try self.allocator.dupe(u8, forest.spelling(declaration)),
            .module = forest.nodeModule(declaration),
            .declaration = declaration,
            .size = try alignSize(end, alignment),
            .alignment = alignment,
            .tag_type = tag_type,
            .payload_offset = payload_offset,
            .variants = variants,
        };
        state.* = .ready;
    }

    fn layoutFields(self: *RecordLayouts, type_name: []const u8, members: []const Ast.NodeId, payload: bool, depth: usize) LayoutError!Descriptor {
        const forest = self.forest;
        const allocator = self.allocator;
        const fields = try allocator.alloc(Field, members.len);
        var names: std.StringHashMapUnmanaged(void) = .empty;
        defer names.deinit(allocator);
        var record_size: RecordSize = .{};
        for (members, fields) |member, *field| {
            self.failure_node.* = member;
            const type_node = if (payload) forest.child(member) else blk: {
                if (forest.tag(member) != .field) return error.UnsupportedRecordMember;
                const field_children = forest.children(member);
                if (field_children.len != 1) return error.UnsupportedFieldType;
                break :blk field_children[0];
            };
            const kind = try self.resolveType(type_node);
            const name = forest.spelling(member);
            self.failure_node.* = member;
            if ((try names.getOrPut(allocator, name)).found_existing)
                return if (payload) error.DuplicatePayloadName else error.DuplicateField;
            const layout = try self.layoutOf(kind, depth);
            field.* = .{
                .name = try allocator.dupe(u8, name),
                .offset = try record_size.addField(layout),
                .size = layout.size,
                .type_id = kind,
            };
        }
        return record_size.descriptor(try allocator.dupe(u8, type_name), fields);
    }
};

const RecordSize = struct {
    size: usize = 0,
    alignment: usize = 1,

    fn addField(self: *RecordSize, field: Layout) error{RecordLayoutOverflow}!usize {
        const offset = try alignSize(self.size, field.alignment);
        self.size = std.math.add(usize, offset, field.size) catch return error.RecordLayoutOverflow;
        self.alignment = @max(self.alignment, field.alignment);
        return offset;
    }

    fn descriptor(self: RecordSize, name: []const u8, fields: []const Field) error{RecordLayoutOverflow}!Descriptor {
        return .{
            .name = name,
            .size = try alignSize(self.size, self.alignment),
            .alignment = self.alignment,
            .fields = fields,
        };
    }
};

fn alignSize(size: usize, alignment: usize) error{RecordLayoutOverflow}!usize {
    const sum = std.math.add(usize, size, alignment - 1) catch return error.RecordLayoutOverflow;
    return sum & ~(alignment - 1);
}

fn arrayLength(bytes: []const u8) !u32 {
    var previous_was_digit = false;
    for (bytes) |byte| {
        if (byte == '_' and previous_was_digit) {
            previous_was_digit = false;
        } else if (std.ascii.isDigit(byte)) {
            previous_was_digit = true;
        } else {
            return error.InvalidCharacter;
        }
    }
    if (!previous_was_digit) return error.InvalidCharacter;
    return std.fmt.parseInt(u32, bytes, 10);
}

fn primitiveId(name: []const u8) ?TypeId {
    if (std.mem.eql(u8, name, "void")) return .unit;
    if (std.mem.eql(u8, name, "bool")) return .boolean;
    if (std.mem.eql(u8, name, "string")) return .string;
    const id = std.meta.stringToEnum(TypeId, name) orelse return null;
    return if (id != .boolean and @backingInt(id) < @backingInt(TypeId.record)) id else null;
}
