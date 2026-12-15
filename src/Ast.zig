const std = @import("std");
const tokenizer = @import("tokenizer.zig");
const Ast = @This();

/// Source bytes and tokens are borrowed from the caller and must outlive this tree.
source: [:0]const u8,
tokens: TokenList.Slice,

/// Node zero is the program root. Each node has a span at the same index.
nodes: NodeList = .empty,
spans: std.ArrayList(Span) = .empty,
/// Child lists share this buffer. A node's list is addressed by its `NodeRange`.
extra_data: std.ArrayList(NodeIndex) = .empty,
/// Borrowed source ranges and import scopes. Module zero is the entry module.
source_files: []const SourceFile = &.{},
modules: []const Module = &.{},

pub const FileId = enum(u32) { _ };

/// A file-local node identity: `index` is a node index in `source_files[file]`'s
/// own tree (see `SourceGraph.files`), independent of any assembled numbering.
/// Index zero is that file's root; in an assembled tree it maps to the shared root.
pub const NodeId = struct {
    file: u32,
    index: u32,

    pub fn key(id: NodeId) u64 {
        return (@as(u64, id.file) << 32) | id.index;
    }

    pub fn fromKey(value: u64) NodeId {
        return .{ .file = @intCast(value >> 32), .index = @truncate(value) };
    }

    pub const Context = struct {
        pub fn hash(_: Context, id: NodeId) u64 {
            return std.hash.Wyhash.hash(0, std.mem.asBytes(&id));
        }
        pub fn eql(_: Context, a: NodeId, b: NodeId) bool {
            return a.file == b.file and a.index == b.index;
        }
    };
};

/// A file-local token identity, parallel to `NodeId`.
pub const TokenId = struct {
    file: u32,
    index: u32,
};

/// Traversal view over per-file trees. This is the identity consumers
/// (checker, interpreter, IR) work against: every node and token is addressed
/// by file-local `NodeId`/`TokenId`, and per-file `Ast` storage is reached
/// only through these accessors. Spans are rebased onto the assembled source
/// ranges in `source_files`, so diagnostic attribution by byte offset against
/// the concatenated graph source keeps working unchanged.
pub const Forest = struct {
    trees: []const Ast,
    source_files: []const SourceFile = &.{},
    modules: []const Module = &.{},
    /// Per-file converted child lists: `children_buffers[f][i]` is the `NodeId`
    /// of local extra-data entry `i` in file `f`. Materialized once at
    /// construction so `children` stays a zero-allocation slice return.
    children_buffers: []const []NodeId = &.{},
    /// Whether `deinit` owns the tree contents (single-file forests built by
    /// `single`) as opposed to borrowing them from a source graph.
    owned_trees: bool = false,

    pub fn init(allocator: std.mem.Allocator, trees: []const Ast, source_files: []const SourceFile, modules: []const Module) std.mem.Allocator.Error!Forest {
        const buffers = try allocator.alloc([]NodeId, trees.len);
        errdefer allocator.free(buffers);
        for (trees, 0..) |source_tree, file| {
            const buffer = try allocator.alloc(NodeId, source_tree.extra_data.items.len);
            for (buffer, source_tree.extra_data.items) |*id, local| id.* = .{ .file = @intCast(file), .index = local };
            buffers[file] = buffer;
        }
        return .{ .trees = trees, .source_files = source_files, .modules = modules, .children_buffers = buffers };
    }

    /// Wrap one parsed tree as a single-file forest, taking ownership of the
    /// tree's allocations (free with `deinit`).
    pub fn single(allocator: std.mem.Allocator, parsed: Ast) std.mem.Allocator.Error!Forest {
        const trees = try allocator.alloc(Ast, 1);
        errdefer allocator.free(trees);
        trees[0] = parsed;
        const source_files = try allocator.alloc(SourceFile, 1);
        errdefer allocator.free(source_files);
        source_files[0] = .{ .path = "<source>", .source = .{ .start = 0, .end = @intCast(parsed.source.len) }, .module = 0 };
        const modules = try allocator.alloc(Module, 1);
        errdefer allocator.free(modules);
        modules[0] = .{ .path = "<source>" };
        var forest = try init(allocator, trees, source_files, modules);
        forest.owned_trees = true;
        return forest;
    }

    pub fn deinit(forest: *Forest, allocator: std.mem.Allocator) void {
        for (forest.children_buffers) |buffer| allocator.free(buffer);
        if (forest.children_buffers.len != 0) allocator.free(forest.children_buffers);
        if (forest.owned_trees) {
            for (forest.trees) |owned| {
                var mutable_owned = owned;
                mutable_owned.tokens.deinit(allocator);
                mutable_owned.deinit(allocator);
            }
            allocator.free(forest.trees);
            allocator.free(forest.source_files);
            allocator.free(forest.modules);
        }
        forest.* = undefined;
    }

    pub fn tree(forest: *const Forest, id: NodeId) *const Ast {
        return &forest.trees[id.file];
    }

    pub fn treeOfToken(forest: *const Forest, token: TokenId) *const Ast {
        return &forest.trees[token.file];
    }

    pub fn fileCount(forest: *const Forest) usize {
        return forest.trees.len;
    }

    pub fn nodeCount(forest: *const Forest, file: u32) usize {
        return forest.trees[file].nodes.len;
    }

    pub fn root(forest: *const Forest, file: u32) NodeId {
        _ = forest;
        return .{ .file = file, .index = 0 };
    }

    pub fn tag(forest: *const Forest, id: NodeId) Node.Tag {
        return forest.tree(id).nodes.items(.tag)[id.index];
    }

    pub fn data(forest: *const Forest, id: NodeId) Node.Data {
        return forest.tree(id).nodes.items(.data)[id.index];
    }

    /// The `data.node` child, converted to a `NodeId` in the same file.
    pub fn child(forest: *const Forest, id: NodeId) NodeId {
        return .{ .file = id.file, .index = forest.data(id).node };
    }

    /// The `data.node_and_node` pair, converted to `NodeId`s in the same file.
    pub fn pair(forest: *const Forest, id: NodeId) struct { NodeId, NodeId } {
        const raw_pair = forest.data(id).node_and_node;
        return .{
            .{ .file = id.file, .index = raw_pair[0] },
            .{ .file = id.file, .index = raw_pair[1] },
        };
    }

    /// The `data.token` token, converted to a `TokenId` in the same file.
    pub fn tokenData(forest: *const Forest, id: NodeId) TokenId {
        return .{ .file = id.file, .index = forest.data(id).token };
    }

    pub fn children(forest: *const Forest, id: NodeId) []const NodeId {
        const range = forest.tree(id).nodes.items(.data)[id.index].node_range;
        return forest.children_buffers[id.file][range.start..range.end];
    }

    /// Assembled-range span of a node (local span rebased by its file's range),
    /// matching the offsets diagnostics have always carried.
    pub fn span(forest: *const Forest, id: NodeId) Span {
        const local = forest.tree(id).spans.items[id.index];
        if (forest.source_files.len == 0) return local;
        const base = forest.source_files[id.file].source.start;
        return .{ .start = base + local.start, .end = base + local.end };
    }

    /// The node's span in its own file's source bytes.
    pub fn localSpan(forest: *const Forest, id: NodeId) Span {
        return forest.tree(id).spans.items[id.index];
    }

    pub fn mainToken(forest: *const Forest, id: NodeId) TokenId {
        return .{ .file = id.file, .index = forest.tree(id).nodes.items(.main_token)[id.index] };
    }

    pub fn tokenTag(forest: *const Forest, token: TokenId) tokenizer.Token.Tag {
        return forest.treeOfToken(token).tokens.items(.tag)[token.index];
    }

    pub fn tokenSpan(forest: *const Forest, token: TokenId) Span {
        const source_tree = forest.treeOfToken(token);
        const item = source_tree.tokens.get(token.index);
        return .{ .start = item.start, .end = item.end };
    }

    pub fn tokenText(forest: *const Forest, token: TokenId) []const u8 {
        const source_tree = forest.treeOfToken(token);
        const item = source_tree.tokens.get(token.index);
        return source_tree.source[item.start..item.end];
    }

    /// Text of the token identifying a node (its main token).
    pub fn spelling(forest: *const Forest, id: NodeId) []const u8 {
        return forest.tokenText(forest.mainToken(id));
    }

    pub fn visibility(forest: *const Forest, id: NodeId) Node.Visibility {
        return forest.tree(id).nodes.items(.visibility)[id.index];
    }

    pub fn isTest(forest: *const Forest, id: NodeId) bool {
        return forest.tree(id).nodes.items(.is_test)[id.index];
    }

    pub fn isExtern(forest: *const Forest, id: NodeId) bool {
        return forest.tree(id).nodes.items(.is_extern)[id.index];
    }

    pub fn isComptime(forest: *const Forest, id: NodeId) bool {
        return forest.tree(id).nodes.items(.is_comptime)[id.index];
    }

    pub fn nodeModule(forest: *const Forest, id: NodeId) usize {
        if (forest.source_files.len == 0) return 0;
        return forest.source_files[id.file].module;
    }

    pub fn moduleOfFile(forest: *const Forest, file: u32) usize {
        if (forest.source_files.len == 0) return 0;
        return forest.source_files[file].module;
    }

    pub fn isVisibleFrom(forest: *const Forest, declaration: NodeId, module: usize) bool {
        return forest.visibility(declaration) == .public or forest.nodeModule(declaration) == module;
    }

    pub fn importedModule(forest: *const Forest, module: usize, alias: []const u8) ?usize {
        if (forest.modules.len == 0) return null;
        for (forest.modules[module].imports) |entry| {
            if (std.mem.eql(u8, entry.alias, alias)) return entry.module;
        }
        return null;
    }

    /// Resolve a token path within one file to a scoped name, mirroring the
    /// assembled-tree `Ast.scopedPath` (single name, or `alias.name`).
    pub fn scopedPath(forest: *const Forest, start: TokenId, end: TokenId) ?ScopedName {
        const module = forest.moduleOfFile(start.file);
        return switch (end.index - start.index) {
            1 => .{ .module = module, .name = forest.tokenText(start) },
            3 => blk: {
                const imported = forest.importedModule(module, forest.tokenText(start)) orelse break :blk null;
                const last: TokenId = .{ .file = start.file, .index = start.index + 2 };
                break :blk .{ .module = imported, .name = forest.tokenText(last) };
            },
            else => null,
        };
    }
};

pub const SourceFile = struct {
    path: []const u8,
    source: Span,
    module: usize,
};

pub const Module = struct {
    path: []const u8,
    imports: []const Import = &.{},

    pub const Import = struct {
        alias: []const u8,
        module: usize,
    };
};

pub const ScopedName = struct {
    module: usize,
    name: []const u8,

    pub const Context = struct {
        pub fn hash(_: Context, key: ScopedName) u64 {
            return std.hash.Wyhash.hash(key.module, key.name);
        }

        pub fn eql(_: Context, a: ScopedName, b: ScopedName) bool {
            return a.module == b.module and std.mem.eql(u8, a.name, b.name);
        }
    };
};

pub fn moduleAt(ast: *const Ast, offset: u32) usize {
    const file = ast.fileAt(offset) orelse return 0;
    return ast.source_files[@backingInt(file)].module;
}

pub fn fileAt(ast: *const Ast, offset: u32) ?FileId {
    if (ast.source_files.len == 0) return null;
    var end = ast.source_files.len;
    var start: usize = 0;
    while (start < end) {
        const middle = start + (end - start) / 2;
        if (ast.source_files[middle].source.start <= offset)
            start = middle + 1
        else
            end = middle;
    }
    return @fromBackingInt(@intCast(start -| 1));
}

pub fn nodeModule(ast: *const Ast, node: NodeIndex) usize {
    return ast.moduleAt(ast.spans.items[node].start);
}

pub fn isVisibleFrom(ast: *const Ast, declaration: NodeIndex, module: usize) bool {
    return ast.nodes.items(.visibility)[declaration] == .public or ast.nodeModule(declaration) == module;
}

pub fn importedModule(ast: *const Ast, module: usize, alias: []const u8) ?usize {
    if (ast.modules.len == 0) return null;
    for (ast.modules[module].imports) |entry| {
        if (std.mem.eql(u8, entry.alias, alias)) return entry.module;
    }
    return null;
}

pub fn tokenText(ast: *const Ast, index: TokenIndex) []const u8 {
    const token = ast.tokens.get(index);
    return ast.source[token.start..token.end];
}

pub fn scopedPath(ast: *const Ast, start: TokenIndex, end: TokenIndex) ?ScopedName {
    const module = ast.moduleAt(ast.tokens.items(.start)[start]);
    return switch (end - start) {
        1 => .{ .module = module, .name = ast.tokenText(start) },
        3 => .{
            .module = ast.importedModule(module, ast.tokenText(start)) orelse return null,
            .name = ast.tokenText(start + 2),
        },
        else => null,
    };
}

pub fn deinit(ast: *Ast, allocator: std.mem.Allocator) void {
    ast.nodes.deinit(allocator);
    ast.spans.deinit(allocator);
    ast.extra_data.deinit(allocator);
    ast.* = undefined;
}

pub const NodeIndex = u32;
pub const TokenIndex = u32;
pub const TokenList = std.MultiArrayList(tokenizer.Token);
pub const NodeList = std.MultiArrayList(Node);

/// A half-open byte range in the source, covering the complete node.
pub const Span = struct {
    start: u32,
    end: u32,
};

/// A half-open range into `Ast.extra_data`, whose entries are node indices.
pub const NodeRange = struct {
    start: u32,
    end: u32,
};

pub const Node = struct {
    pub const Visibility = enum { public, private };

    tag: Tag,
    visibility: Visibility = .public,
    is_test: bool = false,
    is_extern: bool = false,
    is_comptime: bool = false,
    /// The token that identifies the node, such as an operator or declaration name.
    main_token: TokenIndex,
    data: Data,

    pub const Tag = enum(u8) {
        // Program and declarations
        root,
        import_decl,
        named_decl,
        comptime_decl,
        comptime_expr,
        comptime_stmt,

        // Primary and postfix expressions
        identifier,
        literal,
        grouped_expr,
        enum_literal,
        struct_literal,
        array_literal,
        struct_initializer,
        call,
        field_access,
        index,

        // Type expressions
        type_named,
        type_optional,
        type_error_union,
        type_slice,
        type_array,
        type_pointer,
        type_many_pointer,

        // Aggregate and procedure definitions
        directive,
        struct_type,
        anon_record_type,
        enum_type,
        field,
        variant,
        procedure,
        parameter_list,
        parameter,
        return_type,

        // Blocks, statements, and control flow
        block,
        block_tail,
        inferred_decl,
        typed_decl,
        assignment,
        defer_stmt,
        return_stmt,
        break_stmt,
        continue_stmt,
        expr_stmt,
        while_stmt,
        for_stmt,
        for_pattern,
        if_expr,
        capture,
        match_expr,
        match_arm,

        // Patterns
        pattern_wildcard,
        pattern_binding,
        pattern_literal,
        pattern_negative_number,
        pattern_range,
        pattern_variant,

        // Operators
        logical_not,
        negate,
        bit_not,
        address_of,
        dereference,
        try_expr,
        logical_or,
        logical_and,
        equal,
        not_equal,
        less_than,
        greater_than,
        less_or_equal,
        greater_or_equal,
        add,
        sub,
        mul,
        div,
        mod,
        bit_and,
        bit_or,
        bit_xor,
        shift_left,
        shift_right,
        wrapping_add,
        wrapping_sub,
        wrapping_mul,
        range,
        pipe,
        recover,
    };

    /// The enclosing node tag determines the meaning and order of the payload.
    pub const Data = union(enum) {
        none: void,
        /// A single child node.
        node: NodeIndex,
        /// Two ordered children, used by binary expressions and assignments.
        node_and_node: struct { NodeIndex, NodeIndex },
        /// For captures, the binding name. For imports and named types, the exclusive path end.
        /// The path starts after the import keyword or at the named type's main token.
        token: TokenIndex,
        /// An ordered child list stored in `Ast.extra_data`.
        node_range: NodeRange,
    };
};
