const std = @import("std");
const tokenizer = @import("tokenizer.zig");
const Ast = @This();

pub const NodeIndex = u32;
pub const TokenIndex = u32;
pub const TokenList = std.MultiArrayList(tokenizer.Token);
pub const NodeList = std.MultiArrayList(Node);

pub const Node = struct {
    tag: Tag,
    main_token: TokenIndex,
    data: Data,

    pub const Tag = enum(u8) {
        /// The root node, always at index 0 of `nodes`.
        ///
        /// The `data` field is `.extra_range`: a start and end into
        /// `extra_data`, listing the top-level declaration nodes.
        ///
        /// The `main_token` field is the first token of the source file.
        root,
        /// `lhs + rhs`.
        ///
        /// The `data` field is `.node_and_node`:
        ///   1. the left operand.
        ///   2. the right operand.
        ///
        /// The `main_token` field is the `+` token.
        add,
        /// `-expr`.
        ///
        /// The `data` field is `.node`: the operand.
        ///
        /// The `main_token` field is the `-` token.
        negate,
        /// An integer literal such as `42`.
        ///
        /// The `data` field is `.none`.
        ///
        /// The `main_token` field is the number literal token.
        integer,
        /// `import path;`.
        ///
        /// The `data` field is `.token`: one past the last token of the path.
        /// The `;` is not part of the path.
        ///
        /// The `main_token` field is the `import` token. The path starts at
        /// `main_token + 1`.
        import_decl,
        /// `lhs - rhs`.
        ///
        /// The `data` field is `.node_and_node`:
        ///   1. the left operand.
        ///   2. the right operand.
        ///
        /// The `main_token` field is the `-` token.
        sub,
        /// `lhs * rhs`.
        ///
        /// The `data` field is `.node_and_node`:
        ///   1. the left operand.
        ///   2. the right operand.
        ///
        /// The `main_token` field is the `-` token.
        mul,
        /// `lhs / rhs`.
        ///
        /// The `data` field is `.node_and_node`:
        ///   1. the left operand.
        ///   2. the right operand.
        ///
        /// The `main_token` field is the `/` token.
        div,
        /// A type error union, such as `!int`.
        ///
        /// The `data` field is `.node`: the error type.
        ///
        /// The `main_token` field is the `!` token.
        type_error_union,
        /// `?child`.
        ///
        /// The `data` field is `.node`: the child type.
        ///
        /// The `main_token` field is the `?` token.
        type_optional,
        /// A slice type, such as `[]int`.
        ///
        /// The `data` field is `.node`: the element type.
        ///
        /// The `main_token` field is the `[` token.
        type_slice,
        /// A pointer type, such as `*int`.
        ///
        /// The `data` field is `.node`: the pointed-to type.
        ///
        /// The `main_token` field is the `*` token.
        type_pointer,
        /// A many-pointer type, such as `[*many]`.
        ///
        /// The `data` field is `.node`: the pointed-to type.
        ///
        /// The `main_token` field is the `*` token.
        type_many_pointer,
        /// A named type, such as `Foo`.
        ///
        /// The `data` field is `.token`: one past the last token of the name.
        /// The `main_token` field is the first token of the name.
        type_named, // path: main_token ..< data.token
    };

    pub const Data = union {
        none: void,
        node: NodeIndex,
        node_and_node: struct { NodeIndex, NodeIndex },
        token: TokenIndex,
        extra_rage: struct { start: NodeIndex, end: NodeIndex },
    };
};

source: [:0]const u8, // owned by the caller
tokens: TokenList.Slice,
nodes: NodeList.Slice,
extra_data: []u32,

pub fn deinit(ast: *Ast, gpa: std.mem.Allocator) void {
    ast.tokens.deinit(gpa);
    ast.nodes.deinit(gpa);
    ast.* = undefined;
}
