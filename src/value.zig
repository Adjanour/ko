const std = @import("std");
const records = @import("records.zig");

pub const Value = union(enum) {
    integer: i128,
    float: f64,
    boolean: bool,
    string: []const u8,
    absent,
    failure,
    failure_message: []const u8,
    unit,
    type_value: @import("sema.zig").ScalarType,
    record: struct { type_id: records.TypeId, fields: []const Value },
    slice: Slice,
    array: struct { type_id: records.TypeId, elements: []const Value },
    pointer: struct {
        type_id: records.TypeId,
        address: usize = 0,
        /// Interpreter-backed pointers retain storage provenance. Foreign addresses have no view.
        view: ?Slice = null,
    },
    enumeration: struct { type_id: records.TypeId, variant: usize, payload: []const Value },

    pub const Slice = struct {
        type_id: records.TypeId,
        storage: []Value,
        start: usize = 0,
        len: usize,
        /// Subviews inherit this bit so they cannot mutate published compile-time storage.
        frozen: bool = false,

        pub fn init(type_id: records.TypeId, storage: []Value) Slice {
            return .{ .type_id = type_id, .storage = storage, .len = storage.len };
        }

        pub fn elements(slice: Slice) []Value {
            return slice.storage[slice.start..][0..slice.len];
        }

        pub fn subview(slice: Slice, begin: usize, end: usize) Slice {
            var view = slice;
            view.start += begin;
            view.len = end - begin;
            return view;
        }
    };

    pub fn copyInto(value: Value, allocator: std.mem.Allocator) std.mem.Allocator.Error!Value {
        var copier: Copier = .{ .allocator = allocator, .freeze = false };
        defer copier.slices.deinit(allocator);
        return copier.copy(value);
    }

    pub fn freezeInto(value: Value, allocator: std.mem.Allocator) std.mem.Allocator.Error!Value {
        var copier: Copier = .{ .allocator = allocator, .freeze = true };
        defer copier.slices.deinit(allocator);
        return copier.copy(value);
    }

    const Copier = struct {
        allocator: std.mem.Allocator,
        freeze: bool,
        slices: std.AutoHashMapUnmanaged([*]Value, []Value) = .empty,

        fn copy(self: *Copier, value: Value) std.mem.Allocator.Error!Value {
            return switch (value) {
                .string => |string| .{ .string = try self.allocator.dupe(u8, string) },
                .failure_message => |message| .{ .failure_message = try self.allocator.dupe(u8, message) },
                .record => |record| .{ .record = .{ .type_id = record.type_id, .fields = try self.copyValues(record.fields) } },
                .slice => |slice| .{ .slice = try self.copySlice(slice) },
                .array => |array| .{ .array = .{ .type_id = array.type_id, .elements = try self.copyValues(array.elements) } },
                .pointer => |pointer| blk: {
                    var result = pointer;
                    if (pointer.view) |view| result.view = try self.copySlice(view);
                    break :blk .{ .pointer = result };
                },
                .enumeration => |item| .{ .enumeration = .{
                    .type_id = item.type_id,
                    .variant = item.variant,
                    .payload = try self.copyValues(item.payload),
                } },
                else => value,
            };
        }

        fn copySlice(self: *Copier, slice: Slice) std.mem.Allocator.Error!Slice {
            var result = slice;
            result.frozen = self.freeze or slice.frozen;
            if (slice.storage.len == 0) return result;
            if (self.slices.get(slice.storage.ptr)) |storage| {
                result.storage = storage;
                return result;
            }
            result.storage = try self.allocator.alloc(Value, slice.storage.len);
            // Publish the backing allocation before copying elements. A nested value can refer to it.
            try self.slices.put(self.allocator, slice.storage.ptr, result.storage);
            for (result.storage, slice.storage) |*value, original| value.* = try self.copy(original);
            return result;
        }

        fn copyValues(self: *Copier, source: []const Value) std.mem.Allocator.Error![]Value {
            const values = try self.allocator.alloc(Value, source.len);
            for (values, source) |*value, original| value.* = try self.copy(original);
            return values;
        }
    };

    pub fn isFailure(value: Value) bool {
        return value == .failure or value == .failure_message;
    }

    pub fn eql(left: Value, right: Value) bool {
        return equal(left, right, null);
    }

    const SliceComparison = struct {
        left: Slice,
        right: Slice,
        previous: ?*const SliceComparison,
    };

    fn sameView(a: Slice, b: Slice) bool {
        return a.type_id == b.type_id and a.storage.ptr == b.storage.ptr and a.start == b.start and a.len == b.len;
    }

    fn equal(left: Value, right: Value, previous: ?*const SliceComparison) bool {
        if (std.meta.activeTag(left) != std.meta.activeTag(right)) return false;
        return switch (left) {
            .integer => |value| value == right.integer,
            .type_value => |ty| std.meta.eql(ty, right.type_value),
            .float => |value| value == right.float,
            .boolean => |value| value == right.boolean,
            .string => |value| std.mem.eql(u8, value, right.string),
            .failure_message => |value| std.mem.eql(u8, value, right.failure_message),
            .record => |value| value.type_id == right.record.type_id and eqlValues(value.fields, right.record.fields, previous),
            .array => |value| value.type_id == right.array.type_id and eqlValues(value.elements, right.array.elements, previous),
            .slice => |value| blk: {
                const other = right.slice;
                if (value.type_id != other.type_id or value.len != other.len) break :blk false;
                var cursor = previous;
                while (cursor) |pair| : (cursor = pair.previous) {
                    if (sameView(value, pair.left) and sameView(other, pair.right)) break :blk true;
                }
                const pair: SliceComparison = .{ .left = value, .right = other, .previous = previous };
                break :blk eqlValues(value.elements(), other.elements(), &pair);
            },
            .pointer => |value| value.type_id == right.pointer.type_id and
                (if (value.view) |left_view|
                    if (right.pointer.view) |right_view| sameView(left_view, right_view) else false
                else
                    right.pointer.view == null and value.address == right.pointer.address),
            .enumeration => |value| value.type_id == right.enumeration.type_id and
                value.variant == right.enumeration.variant and eqlValues(value.payload, right.enumeration.payload, previous),
            .absent, .failure, .unit => true,
        };
    }

    fn eqlValues(left: []const Value, right: []const Value, previous: ?*const SliceComparison) bool {
        if (left.len != right.len) return false;
        for (left, right) |a, b| if (!equal(a, b, previous)) return false;
        return true;
    }
};
