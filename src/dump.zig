const std = @import("std");
const Ast = @import("Ast.zig");
const ir = @import("ir.zig");
const sema = @import("sema.zig");
const Program = @import("interpreter.zig").Program;

pub fn ast(writer: *std.Io.Writer, tree: *const Ast) !void {
    const tags = tree.nodes.items(.tag);
    const tokens = tree.nodes.items(.main_token);
    const data = tree.nodes.items(.data);
    for (tags, data, tokens, tree.spans.items, 0..) |tag, payload, token, span, node| {
        try writer.print("{d}: {s} [{d}..{d}] token={d}", .{
            node, @tagName(tag), span.start, span.end, token,
        });
        if (tree.nodes.items(.is_test)[node])
            try writer.writeAll(" test")
        else if (tree.nodes.items(.is_extern)[node])
            try writer.writeAll(" extern")
        else if (tree.nodes.items(.visibility)[node] == .private)
            try writer.writeAll(" private");
        const token_start = tree.tokens.items(.start)[token];
        const token_end = tree.tokens.items(.end)[token];
        try writer.writeAll(" \"");
        try escapedString(writer, tree.source[token_start..token_end]);
        try writer.writeByte('"');
        switch (payload) {
            .none => {},
            .node => |child| try writer.print(" child={d}", .{child}),
            .node_and_node => |pair| try writer.print(" children={d},{d}", .{ pair[0], pair[1] }),
            .token => |end| try writer.print(" token_end={d}", .{end}),
            .node_range => |range| {
                try writer.writeAll(" children=");
                for (tree.extra_data.items[range.start..range.end], 0..) |child, index| {
                    if (index != 0) try writer.writeByte(',');
                    try writer.print("{d}", .{child});
                }
            },
        }
        try writer.writeByte('\n');
    }
}

pub fn procedure(writer: *std.Io.Writer, body: ir.Procedure) !void {
    return writeProcedure(writer, body, null);
}

pub fn module(writer: *std.Io.Writer, lowered: ir.Module) !void {
    for (lowered.procedures) |entry| {
        const name = lowered.program.forest.spelling(entry.declaration);
        if (entry.body) |body| {
            try writer.print("procedure {s}:\n", .{name});
            try writeProcedure(writer, body, lowered.program);
        } else {
            try writer.print("external {s}\n", .{name});
        }
    }
}

fn writeProcedure(writer: *std.Io.Writer, body: ir.Procedure, program: ?*const Program) !void {
    for (body.locals, 0..) |local, index| {
        try writer.print("local {d}: ", .{index});
        try scalarType(writer, local.ty);
        try writer.print(" (node {d}:{d})\n", .{ local.declaration.file, local.declaration.index });
    }
    for (body.blocks, 0..) |block, block_id| {
        try writer.print("block {d}:\n", .{block_id});
        const end = block.instructions.start + block.instructions.count;
        for (block.instructions.start..end) |value| {
            const instruction = body.instructions[value];
            try writer.print("  v{d}: ", .{value});
            try scalarType(writer, instruction.ty);
            try writer.writeAll(" = ");
            try writeOperation(writer, body, instruction.operation, program);
            try writer.print(" [{d}..{d}]\n", .{ instruction.span.start, instruction.span.end });
        }
        switch (block.terminator.operation) {
            .return_value => |value| try writer.print("  return v{d}\n", .{value}),
            .return_void => try writer.writeAll("  return\n"),
            .invalid_path => try writer.writeAll("  unreachable\n"),
            .jump => |target| try writer.print("  jump block {d}\n", .{target}),
            .branch => |branch| try writer.print(
                "  branch v{d} ? block {d} : block {d}\n",
                .{ branch.condition, branch.then_block, branch.else_block },
            ),
        }
    }
}

fn writeOperation(writer: *std.Io.Writer, body: ir.Procedure, op: ir.Instruction.Operation, program: ?*const Program) !void {
    switch (op) {
        .constant => |value| try writer.print("constant {d}", .{value}),
        .float => |value| try writer.print("constant {d}", .{value}),
        .boolean => |value| try writer.print("constant {}", .{value}),
        .string => |range| {
            try writer.writeAll("string \"");
            try escapedString(writer, body.string_bytes[range.start..][0..range.count]);
            try writer.writeByte('"');
        },
        .absent => try writer.writeAll("absent"),
        .parameter => |node| try writer.print("parameter node {d}:{d}", .{ node.file, node.index }),
        .type_value => |ty| {
            try writer.writeAll("type_value ");
            try scalarType(writer, ty);
        },
        .optional_type => |operand| try writer.print("optional_type v{d}", .{operand}),
        .fallible_type => |operand| try writer.print("fallible_type v{d}", .{operand}),
        .slice_type => |ctor| try writer.print("slice_type v{d}", .{ctor.operand}),
        .pointer_type => |ctor| try writer.print("pointer_type v{d}", .{ctor.operand}),
        .many_pointer_type => |ctor| try writer.print("many_pointer_type v{d}", .{ctor.operand}),
        .array_type => |ctor| try writer.print("array_type v{d}, v{d}", .{ ctor.elem, ctor.len }),
        .bytes_to_string => |operand| try writer.print("bytes_to_string v{d}", .{operand}),
        .trim => |operand| try writer.print("trim v{d}", .{operand}),
        .lowercase => |operand| try writer.print("lowercase v{d}", .{operand}),
        .layout_size => |layout| try writer.print("layout_size v{d}", .{layout.name}),
        .construct_record => |construct| {
            try writer.print("construct_record(", .{});
            for (body.operands[construct.arguments.start..][0..construct.arguments.count], 0..) |value, index| {
                if (index != 0) try writer.writeAll(", ");
                try writer.print("v{d}", .{value});
            }
            try writer.writeByte(')');
        },
        .anon_record_type => |ctor| {
            try writer.print("anon_record_type(", .{});
            for (body.operands[ctor.fields.start..][0..ctor.fields.count], 0..) |value, index| {
                if (index != 0) try writer.writeAll(", ");
                try writer.print("v{d}", .{value});
            }
            try writer.writeByte(')');
        },
        .load_local => |local| try writer.print("load local {d}", .{local}),
        .array_view => |local| try writer.print("array_view local {d}", .{local}),
        .address_of => |local| try writer.print("address_of local {d}", .{local}),
        .address_field => |address| {
            try writer.print("address_field local {d} fields [", .{address.local});
            for (body.field_paths[address.fields.start..][0..address.fields.count]) |field|
                try writer.print(" {d}", .{field});
            try writer.print(" ]", .{});
        },
        .address_index => |access| try writer.print("address_index v{d}, v{d}", .{ access.base, access.subscript }),
        .dereference => |pointer| try writer.print("dereference v{d}", .{pointer}),
        .check_pointer_write => |pointer| try writer.print("check_pointer_write v{d}", .{pointer}),
        .store_pointer => |store| try writer.print("store_pointer v{d}, v{d}", .{ store.pointer, store.value }),
        .store_local => |store| try writer.print("store local {d}, v{d}", .{ store.local, store.value }),
        .record => |record| {
            try writer.print("record {d}(", .{@backingInt(record.type_id)});
            for (body.operands[record.fields.start..][0..record.fields.count], 0..) |value, index| {
                if (index != 0) try writer.writeAll(", ");
                try writer.print("v{d}", .{value});
            }
            try writer.writeByte(')');
        },
        .array => |range| {
            try writer.writeAll("array(");
            for (body.operands[range.start..][0..range.count], 0..) |value, index| {
                if (index != 0) try writer.writeAll(", ");
                try writer.print("v{d}", .{value});
            }
            try writer.writeByte(')');
        },
        .enumeration => |enumeration| {
            try writer.print("enum {d} variant {d}(", .{ @backingInt(enumeration.type_id), enumeration.variant });
            for (body.operands[enumeration.payload.start..][0..enumeration.payload.count], 0..) |value, index| {
                if (index != 0) try writer.writeAll(", ");
                try writer.print("v{d}", .{value});
            }
            try writer.writeByte(')');
        },
        .variant_is => |variant| try writer.print("variant_is v{d}, {d}", .{ variant.value, variant.variant }),
        .enum_payload => |payload| try writer.print("enum_payload v{d}, {d}", .{ payload.value, payload.index }),
        .field => |field| {
            try writer.print("field v{d}, {d}", .{ field.base, field.index });
            if (program) |checked| {
                const member = ir.recordField(checked.checked.record_types, body.instructions[field.base].ty, field.index).?;
                try writer.print(" (.{s} at byte {d})", .{ member.name, member.offset });
            }
        },
        .field_update => |update| try writer.print("field_update v{d}, {d}, v{d}", .{ update.base, update.index, update.value }),
        .length => |base| try writer.print("length v{d}", .{base}),
        .index => |access| try writer.print("index v{d}, v{d}", .{ access.base, access.subscript }),
        .subslice => |slice| try writer.print("subslice v{d}, v{d}, v{d}", .{ slice.base, slice.begin, slice.end }),
        .fill_slice => |fill| try writer.print("fill_slice v{d}, v{d}", .{ fill.count, fill.initial }),
        .raw_data => |base| try writer.print("raw_data v{d}", .{base}),
        .slice_from_parts => |view| try writer.print("slice_from_parts v{d}, v{d}", .{ view.pointer, view.count }),
        .check_index_write => |access| try writer.print("check_index_write v{d}, v{d}", .{ access.base, access.subscript }),
        .store_index, .array_update => |store| try writer.print("{s} v{d}, v{d}, v{d}", .{ @tagName(op), store.base, store.subscript, store.value }),
        .call => |call| {
            if (program) |checked| {
                try writer.print("call {s}(", .{checked.forest.spelling(call.declaration)});
            } else {
                try writer.print("call node {d}:{d}(", .{ call.declaration.file, call.declaration.index });
            }
            for (body.operands[call.arguments.start..][0..call.arguments.count], 0..) |value, index| {
                if (index != 0) try writer.writeAll(", ");
                try writer.print("v{d}", .{value});
            }
            try writer.writeByte(')');
        },
        .equal, .not_equal, .less_than, .greater_than, .less_or_equal, .greater_or_equal, .add, .sub, .mul, .div, .mod, .bit_and, .bit_or, .bit_xor, .shift_left, .shift_right, .wrapping_add, .wrapping_sub, .wrapping_mul => |values| try writer.print(
            "{s} v{d}, v{d}",
            .{ @tagName(op), values[0], values[1] },
        ),
        .failure, .present, .success, .try_value, .is_failure, .is_present, .unwrap_success, .unwrap_optional, .numeric_cast, .logical_not, .negate, .bit_not => |value| try writer.print("{s} v{d}", .{ @tagName(op), value }),
    }
}

fn spelling(tree: *const Ast, node: Ast.NodeIndex) []const u8 {
    const token = tree.tokens.get(tree.nodes.items(.main_token)[node]);
    return tree.source[token.start..token.end];
}

fn escapedString(writer: *std.Io.Writer, bytes: []const u8) !void {
    const digits = "0123456789abcdef";
    for (bytes) |byte| switch (byte) {
        '\n' => try writer.writeAll("\\n"),
        '\r' => try writer.writeAll("\\r"),
        '\t' => try writer.writeAll("\\t"),
        '"' => try writer.writeAll("\\\""),
        '\\' => try writer.writeAll("\\\\"),
        else => {
            if (byte < 32 or byte == 127) {
                try writer.writeAll("\\x");
                try writer.writeByte(digits[byte >> 4]);
                try writer.writeByte(digits[byte & 15]);
            } else {
                try writer.writeByte(byte);
            }
        },
    };
}

fn scalarType(writer: *std.Io.Writer, ty: sema.ScalarType) !void {
    switch (ty) {
        .integer => |kind| try writer.writeAll(@tagName(kind)),
        .float => |kind| try writer.writeAll(@tagName(kind)),
        .optional => |payload| {
            try writer.writeByte('?');
            try primitiveType(writer, payload);
        },
        .fallible => |payload| {
            try writer.writeByte('!');
            try primitiveType(writer, payload);
        },
        .fallible_optional => |payload| {
            try writer.writeAll("!?");
            try primitiveType(writer, payload);
        },
        .record => |id| try writer.print("record({d})", .{@backingInt(id)}),
        .enumeration => |id| try writer.print("enum({d})", .{@backingInt(id)}),
        .slice => |id| try writer.print("slice({d})", .{@backingInt(id)}),
        .array => |id| try writer.print("array({d})", .{@backingInt(id)}),
        .pointer => |id| try writer.print("pointer({d})", .{@backingInt(id)}),
        .many_pointer => |id| try writer.print("many_pointer({d})", .{@backingInt(id)}),
        else => try writer.writeAll(@tagName(ty)),
    }
}

fn primitiveType(writer: *std.Io.Writer, ty: sema.ScalarType.Primitive) !void {
    switch (ty) {
        .integer => |kind| try writer.writeAll(@tagName(kind)),
        .float => |kind| try writer.writeAll(@tagName(kind)),
        .record => |id| try writer.print("record({d})", .{@backingInt(id)}),
        .enumeration => |id| try writer.print("enum({d})", .{@backingInt(id)}),
        .slice => |id| try writer.print("slice({d})", .{@backingInt(id)}),
        .pointer => |id| try writer.print("pointer({d})", .{@backingInt(id)}),
        .many_pointer => |id| try writer.print("many_pointer({d})", .{@backingInt(id)}),
        else => try writer.writeAll(@tagName(ty)),
    }
}
