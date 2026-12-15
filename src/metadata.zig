const std = @import("std");
const records = @import("records.zig");
const TypeId = records.TypeId;

pub const Range = extern struct {
    start: u32 = 0,
    count: u32 = 0,

    pub fn items(range: Range, comptime T: type, table: []const T) []const T {
        return table[range.start..][0..range.count];
    }
};

pub const Kind = enum(u32) { primitive, record, enumeration, single_pointer, many_pointer, slice, optional, fallible, array };

pub const WrapperTag = enum(u8) { empty_or_failed = 0, present_or_successful = 1 };

pub const Type = extern struct {
    size: u64,
    payload_offset: u64 = 0,
    alignment: u32,
    kind: Kind,
    name: Range = .{},
    members: Range = .{},
    /// Owning module index (0 for primitives/composites without a home).
    module: u64 = 0,
    related_type: TypeId = .boolean,
    element_count: u32 = 0,
    /// Type of the failure arm when kind is fallible.
    failure_type: TypeId = .boolean,

    pub fn tagType(ty: Type) ?TypeId {
        return switch (ty.kind) {
            .optional, .fallible => .u8,
            .enumeration => ty.related_type,
            else => null,
        };
    }
};

pub const Field = extern struct {
    offset: u64,
    size: u64,
    name: Range,
    type_id: TypeId,
    reserved: u32 = 0,
};

pub const Variant = extern struct {
    size: u64,
    alignment: u32,
    fields: Range,
    name: Range,
    reserved: u32 = 0,
};

pub const Tables = struct {
    types: []const Type,
    fields: []const Field,
    variants: []const Variant,
    names: []const u8,
    record_count: usize,
    enum_count: usize,
    pointer_count: usize,
    slice_count: usize,
    array_count: usize,
    wrapper_count: usize,

    pub fn findNamedType(table: Tables, name: []const u8) ?TypeId {
        if (name.len == 0) return null;
        const first_record = @backingInt(TypeId.record);
        const first_enum = first_record + table.record_count;
        const named_end = first_enum + table.enum_count;
        for (table.types[0..named_end], 0..) |ty, index| {
            if (!std.mem.eql(u8, name, ty.name.items(u8, table.names))) continue;
            if (index >= first_enum) return records.enumId(index - first_enum);
            return @fromBackingInt(@as(u32, @intCast(index)));
        }
        return if (std.mem.eql(u8, name, "string")) .string else null;
    }

    pub fn lookup(table: Tables, id: TypeId) ?*const Type {
        const raw = @backingInt(id);
        const first_record = @backingInt(TypeId.record);
        const records_end = first_record + table.record_count;
        const enums_end = records_end + table.enum_count;
        const pointers_end = enums_end + table.pointer_count;
        const slices_end = pointers_end + table.slice_count;
        const arrays_end = slices_end + table.array_count;
        const index = if (raw < first_record)
            raw
        else if (id == .string)
            arrays_end + table.wrapper_count
        else if (raw >= records.wrapper_base) blk: {
            const slot = raw - records.wrapper_base;
            if (slot >= table.wrapper_count) return null;
            break :blk arrays_end + slot;
        } else if (raw >= records.array_base) blk: {
            const slot = raw - records.array_base;
            if (slot >= table.array_count) return null;
            break :blk slices_end + slot;
        } else if (raw >= records.slice_base) blk: {
            const slot = raw - records.slice_base;
            if (slot >= table.slice_count) return null;
            break :blk pointers_end + slot;
        } else if (raw >= records.pointer_base) blk: {
            const slot = raw - records.pointer_base;
            if (slot >= table.pointer_count) return null;
            break :blk enums_end + slot;
        } else if (raw >= records.enum_base) blk: {
            const slot = raw - records.enum_base;
            if (slot >= table.enum_count) return null;
            break :blk records_end + slot;
        } else blk: {
            if (raw - first_record >= table.record_count) return null;
            break :blk raw;
        };
        return &table.types[index];
    }
};

const Error = std.mem.Allocator.Error || error{MetadataTooLarge};

/// The caller owns the arena containing the read-only table data.
pub fn emit(allocator: std.mem.Allocator, layout: records.TargetLayout, semantic: records.TypeTable) Error!Tables {
    var builder: Builder = .{ .allocator = allocator };
    const first_record = @backingInt(TypeId.record);
    const total = first_record + @as(u64, semantic.records.len) + semantic.enums.len +
        semantic.pointers.len + semantic.slice_elements.len + semantic.arrays.len + semantic.wrappers.len + 1;
    const types = try allocator.alloc(Type, std.math.cast(usize, total) orelse return error.MetadataTooLarge);
    var i: usize = 0;
    while (i < first_record) : (i += 1) {
        const id: TypeId = @fromBackingInt(@as(u32, @intCast(i)));
        const size = layout.primitive(id);
        types[i] = .{
            .kind = .primitive,
            .size = size.size,
            .alignment = @intCast(size.alignment),
            .name = try builder.text(if (id == .boolean) "bool" else @tagName(id)),
        };
    }
    for (semantic.records) |record| {
        types[i] = .{
            .kind = .record,
            .size = record.size,
            .alignment = @intCast(record.alignment),
            .name = try builder.text(record.name),
            .members = try builder.addFields(record.fields),
            .module = record.module,
        };
        i += 1;
    }
    for (semantic.enums) |item| {
        const first = try offset(builder.variants.items.len);
        for (item.variants) |variant| {
            try builder.variants.append(allocator, .{
                .size = variant.size,
                .alignment = @intCast(variant.alignment),
                .fields = try builder.addFields(variant.fields),
                .name = try builder.text(variant.name),
            });
        }
        types[i] = .{
            .kind = .enumeration,
            .size = item.size,
            .alignment = @intCast(item.alignment),
            .name = try builder.text(item.name),
            .members = .{ .start = first, .count = try offset(item.variants.len) },
            .module = item.module,
            .related_type = item.tag_type,
            .payload_offset = item.payload_offset,
        };
        i += 1;
    }
    // Composites take their related record/enum's module (0 otherwise).
    const moduleOfRelated = struct {
        fn f(sem: records.TypeTable, id: TypeId) u64 {
            for (sem.records, 0..) |record, index| {
                if (records.recordId(index) == id) return record.module;
            }
            for (sem.enums, 0..) |item, index| {
                if (records.enumId(index) == id) return item.module;
            }
            return 0;
        }
    }.f;
    for (semantic.pointers) |pointer| {
        types[i] = .{
            .kind = if (pointer.kind == .single) .single_pointer else .many_pointer,
            .size = layout.pointer_size,
            .alignment = layout.pointer_alignment,
            .module = moduleOfRelated(semantic, pointer.pointee),
            .related_type = pointer.pointee,
        };
        i += 1;
    }
    for (semantic.slice_elements) |element| {
        types[i] = .{
            .kind = .slice,
            .size = 2 * @as(u64, layout.pointer_size),
            .alignment = layout.pointer_alignment,
            .module = moduleOfRelated(semantic, element),
            .related_type = element,
        };
        i += 1;
    }
    for (semantic.arrays) |array| {
        types[i] = .{
            .kind = .array,
            .size = array.layout.size,
            .alignment = @intCast(array.layout.alignment),
            .module = moduleOfRelated(semantic, array.ty.element),
            .related_type = array.ty.element,
            .element_count = array.ty.len,
        };
        i += 1;
    }
    for (semantic.wrappers) |wrapper| {
        types[i] = .{
            .kind = if (wrapper.ty.kind == .optional) .optional else .fallible,
            .size = wrapper.size,
            .alignment = @intCast(wrapper.alignment),
            .module = moduleOfRelated(semantic, wrapper.ty.payload),
            .related_type = wrapper.ty.payload,
            .payload_offset = wrapper.payload_offset,
            .failure_type = if (wrapper.ty.kind == .fallible) .string else .boolean,
        };
        i += 1;
    }
    types[i] = .{
        .kind = .primitive,
        .size = 2 * @as(u64, layout.pointer_size),
        .alignment = layout.pointer_alignment,
        .name = try builder.text("string"),
    };
    _ = try offset(builder.fields.items.len);
    _ = try offset(builder.variants.items.len);
    _ = try offset(builder.names.items.len);
    return .{
        .types = types,
        .fields = builder.fields.items,
        .variants = builder.variants.items,
        .names = builder.names.items,
        .record_count = semantic.records.len,
        .enum_count = semantic.enums.len,
        .pointer_count = semantic.pointers.len,
        .slice_count = semantic.slice_elements.len,
        .array_count = semantic.arrays.len,
        .wrapper_count = semantic.wrappers.len,
    };
}

const Builder = struct {
    allocator: std.mem.Allocator,
    fields: std.ArrayList(Field) = .empty,
    variants: std.ArrayList(Variant) = .empty,
    names: std.ArrayList(u8) = .empty,

    fn text(builder: *Builder, name: []const u8) Error!Range {
        const result = Range{ .start = try offset(builder.names.items.len), .count = try offset(name.len) };
        try builder.names.appendSlice(builder.allocator, name);
        return result;
    }

    fn addFields(builder: *Builder, fields: []const records.Field) Error!Range {
        const range = Range{ .start = try offset(builder.fields.items.len), .count = try offset(fields.len) };
        for (fields) |field| {
            try builder.fields.append(builder.allocator, .{
                .name = try builder.text(field.name),
                .offset = field.offset,
                .size = field.size,
                .type_id = field.type_id,
            });
        }
        return range;
    }
};

fn offset(value: usize) error{MetadataTooLarge}!u32 {
    return std.math.cast(u32, value) orelse error.MetadataTooLarge;
}
