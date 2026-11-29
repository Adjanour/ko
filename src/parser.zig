const std = @import("std");
const tokenizer = @import("tokenizer.zig");
const Ast = @import("Ast.zig");
const Node = Ast.Node;
const NodeIndex = Ast.NodeIndex;
const TokenIndex = Ast.TokenIndex;

pub const ParseError = error{ UnexpectedToken, OutOfMemory };

pub const Parser = struct {
    tokens: Ast.TokenList.Slice, // must end with .eof
    nodes: Ast.NodeList = .empty,
    allocator: std.mem.Allocator,
    pos: TokenIndex = 0,
    source: [:0]const u8,

    fn peek(self: *const Parser) tokenizer.Token.Tag {
        return self.tokens.items(.tag)[self.pos];
    }

    // returns the index of the consumed token
    fn advance(self: *Parser) TokenIndex {
        const id = self.pos;
        if (self.pos + 1 < self.tokens.len) self.pos += 1;
        return id;
    }

    fn expect(self: *Parser, tag: tokenizer.Token.Tag) ParseError!TokenIndex {
        if (self.peek() != tag) return error.UnexpectedToken;
        return self.advance();
    }

    fn addNode(self: *Parser, node: Node) ParseError!NodeIndex {
        const id: NodeIndex = @intCast(self.nodes.len);
        try self.nodes.append(self.allocator, node);
        return id;
    }

    /// Returns the token index one past the path.
    fn parsePath(self: *Parser) ParseError!TokenIndex {
        _ = try self.expect(.identifier);
        while (self.peek() == .period) {
            _ = self.advance();
            _ = try self.expect(.identifier);
        }
        return self.pos;
    }

    fn parseImportDecl(self: *Parser) ParseError!NodeIndex {
        const main_token = try self.expect(.keyword_import);
        const end = try self.parsePath();
        return self.addNode(.{ .tag = .import_decl, .main_token = main_token, .data = .{ .token = end } });
    }

    fn parseDeclaration(self: *Parser) ParseError!NodeIndex {
        return switch (self.peek()) {
            .keyword_import => self.parseImportDecl(),
            // TODO: .identifier => named declarations
            else => error.UnexpectedToken,
        };
    }

    fn parseType(self: *Parser) ParseError!NodeIndex {
        const main_token = self.pos;
        const tag: Node.Tag = switch (self.peek()) {
            .identifier => {
                const end = try self.parsePath();
                return self.addNode(.{ .tag = .type_named, .main_token = main_token, .data = .{ .token = end } });
            },
            .question_mark => .type_optional,
            .bang => .type_error_union,
            .asterisk => .type_pointer,
            .l_bracket => blk: {
                _ = self.advance();
                if (self.peek() == .r_bracket) break :blk .type_slice;
                _ = try self.expect(.asterisk);
                const word = self.tokens.get(try self.expect(.identifier));
                if (!std.mem.eql(u8, self.source[word.start..word.end], "many")) return error.UnexpectedToken;
                if (self.peek() != .r_bracket) return error.UnexpectedToken;
                break :blk .type_many_pointer;
            },
            else => return error.UnexpectedToken,
        };
        _ = self.advance(); // the `?`, `!`, `*` or closing `]`
        const child = try self.parseType();
        return self.addNode(.{ .tag = tag, .main_token = main_token, .data = .{ .node = child } });
    }
};

test "?[*many]a.b" {
    const source = "?[*many]a.b";
    const tokens_from_source = [_]tokenizer.Token{
        .{ .tag = .question_mark, .start = 0, .end = 1 },
        .{ .tag = .l_bracket, .start = 1, .end = 2 },
        .{ .tag = .asterisk, .start = 2, .end = 3 },
        .{ .tag = .identifier, .start = 3, .end = 7 },
        .{ .tag = .r_bracket, .start = 7, .end = 8 },
        .{ .tag = .identifier, .start = 8, .end = 9 },
        .{ .tag = .period, .start = 9, .end = 10 },
        .{ .tag = .identifier, .start = 10, .end = 11 },
        .{ .tag = .eof, .start = 11, .end = 11 },
    };
    var tokens: Ast.TokenList = .empty;
    defer tokens.deinit(std.testing.allocator);
    for (tokens_from_source) |t| try tokens.append(std.testing.allocator, t);

    var p: Parser = .{ .tokens = tokens.slice(), .allocator = std.testing.allocator, .source = source };
    defer p.nodes.deinit(p.allocator);

    const root = try p.parseType();
    const s = p.nodes.slice();
    try std.testing.expectEqual(2, root);
    try std.testing.expectEqualSlices(Node.Tag, &.{ .type_named, .type_many_pointer, .type_optional }, s.items(.tag));
    try std.testing.expectEqual(8, s.items(.data)[0].token);
    try std.testing.expectEqual(1, s.items(.data)[root].node);
    _ = &Parser.parseDeclaration;
}

test "size" {
    std.debug.print("Token {}\n", .{@sizeOf(tokenizer.Token)});
}
