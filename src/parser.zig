const std = @import("std");
const tokenizer = @import("tokenizer.zig");
const Ast = @import("Ast.zig");
const Node = Ast.Node;
const NodeIndex = Ast.NodeIndex;
const TokenIndex = Ast.TokenIndex;

pub const ParseError = error{ UnexpectedToken, OutOfMemory };

pub const Diagnostic = struct {
    token: TokenIndex,
    span: Ast.Span,
    expected: ?tokenizer.Token.Tag,
    message: Message,

    pub const Message = enum {
        expected_token,
        expected_expression,
        invalid_many_pointer,
        expected_terminator,
        invalid_assignment_target,
        nesting_too_deep,

        pub fn text(message: Message) []const u8 {
            return switch (message) {
                .expected_token => "unexpected token; see expected for the required syntax",
                .expected_expression => "expected an expression",
                .invalid_many_pointer => "expected the contextual type marker `many`",
                .expected_terminator => "expected `;` after this statement",
                .invalid_assignment_target => "assignment target must be a postfix expression",
                .nesting_too_deep => "syntax nesting limit exceeded",
            };
        }
    };
};

pub const Parser = struct {
    tokens: Ast.TokenList.Slice,
    nodes: Ast.NodeList = .empty,
    spans: std.ArrayList(Ast.Span) = .empty,
    extra_data: std.ArrayList(NodeIndex) = .empty,
    diagnostics: std.ArrayList(Diagnostic) = .empty,
    allocator: std.mem.Allocator,
    token_cursor: TokenIndex = 0,
    nesting_depth: usize = 0,
    source: [:0]const u8,

    pub fn init(allocator: std.mem.Allocator, source: [:0]const u8, tokens: Ast.TokenList.Slice) Parser {
        return .{ .tokens = tokens, .allocator = allocator, .source = source };
    }

    pub fn deinit(self: *Parser) void {
        self.nodes.deinit(self.allocator);
        self.spans.deinit(self.allocator);
        self.extra_data.deinit(self.allocator);
        self.diagnostics.deinit(self.allocator);
    }

    /// Transfers ownership of the node storage to the AST. The caller keeps source and tokens alive.
    pub fn takeAst(self: *Parser) Ast {
        const ast: Ast = .{
            .source = self.source,
            .tokens = self.tokens,
            .nodes = self.nodes,
            .spans = self.spans,
            .extra_data = self.extra_data,
        };
        self.nodes = .empty;
        self.spans = .empty;
        self.extra_data = .empty;
        return ast;
    }

    /// Parses declarations into node zero and reports syntax errors in `diagnostics`.
    pub fn parseProgram(self: *Parser) ParseError!NodeIndex {
        if (self.tokens.len == 0 or self.peekAt(@intCast(self.tokens.len - 1)) != .eof)
            return self.fail(.expected_token, .eof);

        // Reserve index zero before parsing children so the AST root has a stable index.
        try self.nodes.append(self.allocator, .{
            .tag = .root,
            .main_token = 0,
            .data = .{ .node_range = .{ .start = 0, .end = 0 } },
        });
        const root: NodeIndex = 0;
        try self.spans.append(self.allocator, .{ .start = 0, .end = 0 });

        var declarations: std.ArrayList(NodeIndex) = .empty;
        defer declarations.deinit(self.allocator);
        while (self.peek() != .eof) {
            if (self.peek() == .term) {
                _ = self.advance();
                continue;
            }
            const declaration_start = self.token_cursor;
            const declaration = self.parseDeclaration() catch |err| switch (err) {
                error.UnexpectedToken => {
                    self.recoverFromDeclarationError(declaration_start);
                    continue;
                },
                error.OutOfMemory => return err,
            };
            try declarations.append(self.allocator, declaration);
            if (self.token_cursor == declaration_start) return self.fail(.expected_token, null);
        }

        const range = try self.appendChildren(declarations.items);
        self.nodes.items(.data)[root] = .{ .node_range = range };
        self.spans.items[root].end = @intCast(self.source.len);
        if (self.diagnostics.items.len != 0) return error.UnexpectedToken;
        return root;
    }

    fn recoverFromDeclarationError(self: *Parser, declaration_start: TokenIndex) void {
        while (true) {
            switch (self.peek()) {
                .eof => return,
                .term, .r_brace, .comma => {
                    _ = self.advance();
                    return;
                },
                .keyword_import, .identifier => {
                    // Leave a possible declaration starter for parseProgram.
                    // Retrying at the original token could repeat the same error forever.
                    if (self.token_cursor > declaration_start) return;
                },
                else => {},
            }
            _ = self.advance();
        }
    }

    fn parseDeclaration(self: *Parser) ParseError!NodeIndex {
        return switch (self.peek()) {
            .keyword_import => self.parseImportDeclaration(),
            .identifier => blk: {
                // Modifiers are contextual, which keeps existing declarations named private or test valid.
                const start = self.token_cursor;
                // Inline compile-time block: `comptime { ... }` at top level.
                // The block is extracted into a synthetic procedure and run
                // by the build pipeline (see reflection.compileInputs).
                if (std.mem.eql(u8, self.tokenText(start), "comptime") and self.peekAt(start + 1) == .l_brace) {
                    const comptime_token = try self.expect(.identifier);
                    const block = try self.parseBlock(true);
                    break :blk try self.addNodeWithSpanStart(
                        .comptime_decl,
                        comptime_token,
                        .{ .node = block },
                        self.tokens.items(.start)[start],
                    );
                }
                if (self.peekAt(start + 1) != .identifier or self.peekAt(start + 2) != .colon_colon)
                    break :blk self.parseNamedDeclaration();
                const modifier = self.tokenText(start);
                const is_test = std.mem.eql(u8, modifier, "test");
                if (std.mem.eql(u8, modifier, "extern")) {
                    _ = self.advance();
                    const name = try self.expect(.identifier);
                    _ = try self.expect(.colon_colon);
                    const procedure = try self.parseProcedure(true);
                    const declaration = try self.addNodeWithSpanStart(
                        .named_decl,
                        name,
                        .{ .node = procedure },
                        self.tokens.items(.start)[start],
                    );
                    self.nodes.items(.is_extern)[declaration] = true;
                    return declaration;
                }
                const is_comptime = std.mem.eql(u8, modifier, "comptime");
                if (!is_test and !is_comptime and !std.mem.eql(u8, modifier, "private")) break :blk self.parseNamedDeclaration();
                _ = self.advance();
                const declaration = try self.parseNamedDeclaration();
                if (!is_comptime) self.nodes.items(.visibility)[declaration] = .private;
                self.nodes.items(.is_test)[declaration] = is_test;
                self.nodes.items(.is_comptime)[declaration] = is_comptime;
                self.spans.items[declaration].start = self.tokens.items(.start)[start];
                break :blk declaration;
            },
            else => self.fail(.expected_token, .identifier),
        };
    }

    fn parseImportDeclaration(self: *Parser) ParseError!NodeIndex {
        const import_token = try self.expect(.keyword_import);
        const path_end = try self.parsePath();
        _ = try self.expect(.term);
        return self.addNode(.import_decl, import_token, .{ .token = path_end });
    }

    fn parseNamedDeclaration(self: *Parser) ParseError!NodeIndex {
        const name_token = try self.expect(.identifier);
        _ = try self.expect(.colon_colon);

        // Only `()` and `(name: Type` commit to a procedure; other parentheses start an expression.
        const definition = switch (self.peek()) {
            .keyword_struct => try self.parseStructType(.struct_type),
            .keyword_enum => try self.parseEnumType(),
            .l_paren => if (self.isProcedureSignature())
                try self.parseProcedure(false)
            else blk: {
                const expression = try self.parseExpression(true);
                _ = try self.expect(.term);
                break :blk expression;
            },
            else => blk: {
                const expression = try self.parseExpression(true);
                _ = try self.expect(.term);
                break :blk expression;
            },
        };
        return self.addNodeWithSpanStart(.named_decl, name_token, .{ .node = definition }, self.tokens.items(.start)[name_token]);
    }

    fn isProcedureSignature(self: *const Parser) bool {
        if (self.peek() != .l_paren) return false;
        const next = self.peekAt(self.token_cursor + 1);
        return next == .r_paren or
            (next == .identifier and self.peekAt(self.token_cursor + 2) == .colon);
    }

    fn parseProcedure(self: *Parser, is_extern: bool) ParseError!NodeIndex {
        const open_paren = try self.expect(.l_paren);
        var parameters: std.ArrayList(NodeIndex) = .empty;
        defer parameters.deinit(self.allocator);

        if (self.peek() != .r_paren) {
            while (true) {
                try parameters.append(self.allocator, try self.parseParameter());
                if (self.peek() != .comma) break;
                _ = self.advance();
                if (self.peek() == .r_paren) break;
            }
        }
        _ = try self.expect(.r_paren);
        const parameter_list = try self.addNodeWithChildren(.parameter_list, open_paren, parameters.items);

        var children: std.ArrayList(NodeIndex) = .empty;
        defer children.deinit(self.allocator);
        try children.append(self.allocator, parameter_list);
        if (self.peek() == .minus_angle_bracket_right) {
            const arrow = self.advance();
            const return_type = try self.parseType();
            try children.append(self.allocator, try self.addNode(.return_type, arrow, .{ .node = return_type }));
        }
        if (is_extern) {
            const terminator = try self.expect(.term);
            // An empty block keeps the signature and procedure node layout uniform.
            try children.append(self.allocator, try self.addNodeWithChildren(.block, terminator, &.{}));
        } else {
            try children.append(self.allocator, try self.parseBlock(false));
        }
        return self.addNodeWithChildren(.procedure, open_paren, children.items);
    }

    fn parseParameter(self: *Parser) ParseError!NodeIndex {
        const name = try self.expect(.identifier);
        _ = try self.expect(.colon);
        const parameter_type = try self.parseType();
        return self.addNode(.parameter, name, .{ .node = parameter_type });
    }

    fn parseStructType(self: *Parser, tag: Node.Tag) ParseError!NodeIndex {
        const struct_token = try self.expect(.keyword_struct);
        var children: std.ArrayList(NodeIndex) = .empty;
        defer children.deinit(self.allocator);

        while (self.peek() == .pound) {
            try children.append(self.allocator, try self.parseDirective());
        }
        _ = try self.expect(.l_brace);
        while (self.peek() != .r_brace and self.peek() != .eof) {
            const field_start = self.token_cursor;
            try children.append(self.allocator, try self.parseField());
            if (self.peek() == .r_brace) break;
            _ = try self.expect(.comma);
            if (self.peek() == .r_brace) break;
            if (self.token_cursor == field_start) return self.fail(.expected_token, .comma);
        }
        _ = try self.expect(.r_brace);
        return self.addNodeWithChildren(tag, struct_token, children.items);
    }

    /// Anonymous record type used as a type expression, e.g.
    /// `return struct { first: T, second: T };` in a type procedure.
    fn parseAnonRecordType(self: *Parser) ParseError!NodeIndex {
        return self.parseStructType(.anon_record_type);
    }

    fn parseEnumType(self: *Parser) ParseError!NodeIndex {
        const enum_token = try self.expect(.keyword_enum);
        var children: std.ArrayList(NodeIndex) = .empty;
        defer children.deinit(self.allocator);

        while (self.peek() == .pound) {
            try children.append(self.allocator, try self.parseDirective());
        }
        _ = try self.expect(.l_brace);
        while (self.peek() != .r_brace and self.peek() != .eof) {
            try children.append(self.allocator, try self.parseVariant());
            if (self.peek() == .r_brace) break;
            _ = try self.expect(.comma);
            if (self.peek() == .r_brace) break;
        }
        _ = try self.expect(.r_brace);
        return self.addNodeWithChildren(.enum_type, enum_token, children.items);
    }

    fn parseDirective(self: *Parser) ParseError!NodeIndex {
        const pound = try self.expect(.pound);
        _ = try self.expect(.identifier);
        var arguments: std.ArrayList(NodeIndex) = .empty;
        defer arguments.deinit(self.allocator);

        if (self.peek() == .l_paren) {
            _ = self.advance();
            try self.parseExpressionList(&arguments, .r_paren, true, true);
            _ = try self.expect(.r_paren);
        }
        return self.addNodeWithChildren(.directive, pound, arguments.items);
    }

    fn parseField(self: *Parser) ParseError!NodeIndex {
        const field_start = self.token_cursor;
        var children: std.ArrayList(NodeIndex) = .empty;
        defer children.deinit(self.allocator);
        while (self.peek() == .pound) {
            try children.append(self.allocator, try self.parseDirective());
        }
        const name = try self.expect(.identifier);
        _ = try self.expect(.colon);
        try children.append(self.allocator, try self.parseType());
        return self.addNodeWithSpanStart(.field, name, .{ .node_range = try self.appendChildren(children.items) }, self.tokens.items(.start)[field_start]);
    }

    fn parseVariant(self: *Parser) ParseError!NodeIndex {
        const name = try self.expect(.identifier);
        var fields: std.ArrayList(NodeIndex) = .empty;
        defer fields.deinit(self.allocator);
        if (self.peek() == .l_paren) {
            _ = self.advance();
            if (self.peek() == .r_paren) return self.fail(.expected_expression, .identifier);
            while (true) {
                try fields.append(self.allocator, try self.parseParameter());
                if (self.peek() != .comma) break;
                _ = self.advance();
                if (self.peek() == .r_paren) break;
            }
            _ = try self.expect(.r_paren);
        }
        return self.addNodeWithChildren(.variant, name, fields.items);
    }

    // Type syntax

    // Return the exclusive end so import and type nodes can refer to the original tokens.
    fn parsePath(self: *Parser) ParseError!TokenIndex {
        _ = try self.expect(.identifier);
        while (self.peek() == .period and self.peekAt(self.token_cursor + 1) == .identifier) {
            _ = self.advance();
            _ = self.advance();
        }
        return self.token_cursor;
    }

    fn isPathFollowedByBrace(self: *const Parser) bool {
        if (self.peek() != .identifier) return false;
        var lookahead: TokenIndex = self.token_cursor + 1;
        while (self.peekAt(lookahead) == .period and self.peekAt(lookahead + 1) == .identifier) {
            lookahead += 2;
        }
        return self.peekAt(lookahead) == .l_brace;
    }

    fn parseType(self: *Parser) ParseError!NodeIndex {
        try self.enterNesting();
        defer self.nesting_depth -= 1;
        const main_token = self.token_cursor;
        const tag: Node.Tag = switch (self.peek()) {
            .identifier => {
                const path_end = try self.parsePath();
                if (self.peek() == .l_paren) {
                    self.token_cursor = main_token;
                    var callee = try self.addNode(.identifier, self.advance(), .{ .none = {} });
                    while (self.token_cursor < path_end) {
                        const period = self.advance();
                        _ = self.advance();
                        callee = try self.addNodeWithSpanStart(.field_access, period, .{ .node = callee }, self.nodeSpan(callee).start);
                    }
                    return self.parseCallSuffix(callee);
                }
                return self.addNode(.type_named, main_token, .{ .token = path_end });
            },
            .keyword_struct => return self.parseAnonRecordType(),
            .question_mark => blk: {
                _ = self.advance();
                break :blk .type_optional;
            },
            .bang => blk: {
                _ = self.advance();
                break :blk .type_error_union;
            },
            .asterisk => blk: {
                _ = self.advance();
                break :blk .type_pointer;
            },
            .l_bracket => blk: {
                _ = self.advance();
                if (self.peek() == .r_bracket) {
                    _ = self.advance();
                    break :blk .type_slice;
                }
                if (self.peek() != .asterisk) {
                    const length = try self.parseExpression(false);
                    _ = try self.expect(.r_bracket);
                    const element = try self.parseType();
                    return self.addNode(.type_array, main_token, .{ .node_and_node = .{ length, element } });
                }
                _ = try self.expect(.asterisk);
                if (self.peek() != .identifier) return self.fail(.expected_token, .identifier);
                const many = self.token_cursor;
                if (!std.mem.eql(u8, self.tokenText(many), "many"))
                    return self.failAt(many, .invalid_many_pointer, null);
                _ = self.advance();
                _ = try self.expect(.r_bracket);
                break :blk .type_many_pointer;
            },
            else => return self.fail(.expected_token, .identifier),
        };
        const child = try self.parseType();
        return self.addNode(tag, main_token, .{ .node = child });
    }

    // Blocks and statements

    fn parseBlock(self: *Parser, allow_tail_expression: bool) ParseError!NodeIndex {
        try self.enterNesting();
        defer self.nesting_depth -= 1;
        const open_brace = try self.expect(.l_brace);
        var children: std.ArrayList(NodeIndex) = .empty;
        defer children.deinit(self.allocator);

        while (self.peek() != .r_brace and self.peek() != .eof) {
            const statement_start = self.token_cursor;
            const statement = self.parseStatement() catch |err| switch (err) {
                error.UnexpectedToken => {
                    self.recoverFromStatementError();
                    if (self.token_cursor == statement_start and self.peek() != .r_brace and self.peek() != .eof) _ = self.advance();
                    continue;
                },
                error.OutOfMemory => return err,
            };

            const statement_tag = self.nodeTag(statement);
            if (self.peek() == .r_brace and allow_tail_expression and !isStatementNode(statement_tag)) {
                const span = self.nodeSpan(statement);
                try children.append(self.allocator, try self.addNodeWithSpanStart(.block_tail, self.nodes.items(.main_token)[statement], .{ .node = statement }, span.start));
            } else if (!isStatementNode(statement_tag) and !isBareControl(statement_tag)) {
                return self.fail(.expected_terminator, .term);
            } else {
                try children.append(self.allocator, statement);
            }
            if (self.token_cursor == statement_start) return self.fail(.expected_token, .term);
        }
        _ = try self.expect(.r_brace);
        return self.addNodeWithChildren(.block, open_brace, children.items);
    }

    fn recoverFromStatementError(self: *Parser) void {
        while (self.peek() != .eof and self.peek() != .r_brace and self.peek() != .term and self.peek() != .comma) {
            _ = self.advance();
        }
        if (self.peek() == .term or self.peek() == .comma) _ = self.advance();
    }

    fn parseStatement(self: *Parser) ParseError!NodeIndex {
        return switch (self.peek()) {
            .l_brace => self.parseBlockStatement(),
            .keyword_while => self.parseWhile(),
            .keyword_for => self.parseFor(),
            .keyword_defer => self.parseDefer(),
            .keyword_return => self.parseReturn(true, true),
            .keyword_break => self.parseLoopControl(true, .break_stmt),
            .keyword_continue => self.parseLoopControl(true, .continue_stmt),
            .identifier => if (std.mem.eql(u8, self.tokenText(self.token_cursor), "comptime") and
                self.peekAt(self.token_cursor + 1) == .identifier and
                (self.peekAt(self.token_cursor + 2) == .colon_equal or self.peekAt(self.token_cursor + 2) == .colon))
                self.parseComptimeDeclaration()
            else if (self.peekAt(self.token_cursor + 1) == .colon_equal)
                self.parseInferredDeclaration()
            else if (self.peekAt(self.token_cursor + 1) == .colon)
                self.parseTypedDeclaration()
            else if (std.mem.eql(u8, self.tokenText(self.token_cursor), "comptime") and self.peekAt(self.token_cursor + 1) == .l_brace)
                self.parseComptimeStatement()
            else
                self.parseExpressionStatement(),
            else => self.parseExpressionStatement(),
        };
    }

    /// `comptime x := <expr>;` / `comptime x: T = <expr>;` — desugars to a
    /// local declaration whose initializer is a comptime expression.
    fn parseComptimeDeclaration(self: *Parser) ParseError!NodeIndex {
        const token = try self.expect(.identifier);
        const name = try self.expect(.identifier);
        if (self.peek() == .colon_equal) {
            _ = try self.expect(.colon_equal);
            const value = try self.parseExpression(true);
            const wrapped = try self.addNodeWithSpanStart(.comptime_expr, token, .{ .node = value }, self.tokens.items(.start)[token]);
            _ = try self.expect(.term);
            return self.addNode(.inferred_decl, name, .{ .node = wrapped });
        }
        _ = try self.expect(.colon);
        const ty = try self.parseType();
        _ = try self.expect(.equal);
        const value = try self.parseExpression(true);
        const wrapped = try self.addNodeWithSpanStart(.comptime_expr, token, .{ .node = value }, self.tokens.items(.start)[token]);
        _ = try self.expect(.term);
        return self.addNode(.typed_decl, name, .{ .node_and_node = .{ ty, wrapped } });
    }

    /// A bare block statement introduces a nested scope; an optional
    /// terminator is accepted after it (DESIGN_DECISIONS D4 superseded:
    /// generated-code scoping no longer needs the `if true {}` workaround).
    fn parseBlockStatement(self: *Parser) ParseError!NodeIndex {
        const block = try self.parseBlock(false);
        if (self.peek() == .term) _ = self.advance();
        return block;
    }

    fn parseComptimeStatement(self: *Parser) ParseError!NodeIndex {
        const token = try self.expect(.identifier);
        const block = try self.parseBlock(false);
        return self.addNode(.comptime_stmt, token, .{ .node = block });
    }

    fn parseInferredDeclaration(self: *Parser) ParseError!NodeIndex {
        const name = try self.expect(.identifier);
        _ = try self.expect(.colon_equal);
        const value = try self.parseExpression(true);
        _ = try self.expect(.term);
        return self.addNode(.inferred_decl, name, .{ .node = value });
    }

    fn parseTypedDeclaration(self: *Parser) ParseError!NodeIndex {
        const name = try self.expect(.identifier);
        _ = try self.expect(.colon);
        const ty = try self.parseType();
        _ = try self.expect(.equal);
        const value = try self.parseExpression(true);
        _ = try self.expect(.term);
        return self.addNode(.typed_decl, name, .{ .node_and_node = .{ ty, value } });
    }

    fn parseDefer(self: *Parser) ParseError!NodeIndex {
        const token = try self.expect(.keyword_defer);
        const value = try self.parseExpression(true);
        _ = try self.expect(.term);
        return self.addNode(.defer_stmt, token, .{ .node = value });
    }

    fn parseReturn(self: *Parser, require_terminator: bool, allow_struct_literal: bool) ParseError!NodeIndex {
        const token = try self.expect(.keyword_return);
        const value = if (isExpressionBoundary(self.peek())) null else try self.parseExpression(allow_struct_literal);
        if (require_terminator) _ = try self.expect(.term);
        return self.addNode(.return_stmt, token, if (value) |node| .{ .node = node } else .{ .none = {} });
    }

    fn parseLoopControl(self: *Parser, require_terminator: bool, tag: Node.Tag) ParseError!NodeIndex {
        const token = self.advance();
        if (require_terminator) _ = try self.expect(.term);
        return self.addNode(tag, token, .{ .none = {} });
    }

    fn parseWhile(self: *Parser) ParseError!NodeIndex {
        const token = try self.expect(.keyword_while);
        const condition = try self.parseExpression(false);
        var children: std.ArrayList(NodeIndex) = .empty;
        defer children.deinit(self.allocator);
        try children.append(self.allocator, condition);
        if (self.peek() == .pipe) try children.append(self.allocator, try self.parseCapture());
        try children.append(self.allocator, try self.parseBlock(false));
        return self.addNodeWithChildren(.while_stmt, token, children.items);
    }

    fn parseFor(self: *Parser) ParseError!NodeIndex {
        const token = try self.expect(.keyword_for);
        var bindings: std.ArrayList(NodeIndex) = .empty;
        defer bindings.deinit(self.allocator);
        const first_binding = self.token_cursor;
        while (true) {
            const name = try self.expect(.identifier);
            try bindings.append(self.allocator, try self.addNode(.pattern_binding, name, .{ .none = {} }));
            if (self.peek() != .comma) break;
            _ = self.advance();
        }
        const pattern = try self.addNodeWithChildren(.for_pattern, first_binding, bindings.items);
        _ = try self.expect(.keyword_in);
        const iterable = try self.parseExpression(false);
        const block = try self.parseBlock(false);
        return self.addNodeWithChildren(.for_stmt, token, &.{ pattern, iterable, block });
    }

    fn parseCapture(self: *Parser) ParseError!NodeIndex {
        const open_pipe = try self.expect(.pipe);
        // `|_|` is a discard capture: presence test without a binding.
        const name = if (self.peek() == .underscore) self.advance() else try self.expect(.identifier);
        _ = try self.expect(.pipe);
        return self.addNode(.capture, open_pipe, .{ .token = name });
    }

    fn parseExpressionStatement(self: *Parser) ParseError!NodeIndex {
        const left = try self.parseExpression(true);
        if (isAssignmentTag(self.peek())) {
            if (!isPostfixNode(self.nodeTag(left))) return self.fail(.invalid_assignment_target, null);
            const operator = self.advance();
            const right = try self.parseExpression(true);
            _ = try self.expect(.term);
            return self.addNodeWithSpanStart(.assignment, operator, .{ .node_and_node = .{ left, right } }, self.nodeSpan(left).start);
        }
        if (self.peek() == .term) {
            _ = self.advance();
            return self.addNodeWithSpanStart(.expr_stmt, self.nodes.items(.main_token)[left], .{ .node = left }, self.nodeSpan(left).start);
        }
        return left;
    }

    // Conditional and match expressions

    fn parseIfExpression(self: *Parser) ParseError!NodeIndex {
        const token = try self.expect(.keyword_if);
        const condition = try self.parseExpression(false);
        var children: std.ArrayList(NodeIndex) = .empty;
        defer children.deinit(self.allocator);
        try children.append(self.allocator, condition);
        if (self.peek() == .pipe) try children.append(self.allocator, try self.parseCapture());
        try children.append(self.allocator, try self.parseBlock(true));
        if (self.peek() == .keyword_else) {
            _ = self.advance();
            const else_node = if (self.peek() == .keyword_if)
                try self.parseIfExpression()
            else
                try self.parseBlock(true);
            try children.append(self.allocator, else_node);
        }
        return self.addNodeWithChildren(.if_expr, token, children.items);
    }

    fn parseMatchExpression(self: *Parser) ParseError!NodeIndex {
        const token = try self.expect(.keyword_match);
        var children: std.ArrayList(NodeIndex) = .empty;
        defer children.deinit(self.allocator);
        try children.append(self.allocator, try self.parseExpression(false));
        _ = try self.expect(.l_brace);
        while (self.peek() != .r_brace and self.peek() != .eof) {
            try children.append(self.allocator, try self.parseMatchArm());
            if (self.peek() == .r_brace) break;
            _ = try self.expect(.comma);
            if (self.peek() == .r_brace) break;
        }
        _ = try self.expect(.r_brace);
        return self.addNodeWithChildren(.match_expr, token, children.items);
    }

    fn parseMatchArm(self: *Parser) ParseError!NodeIndex {
        const pattern_start = self.token_cursor;
        const pattern = try self.parsePattern();
        var children: std.ArrayList(NodeIndex) = .empty;
        defer children.deinit(self.allocator);
        try children.append(self.allocator, pattern);
        if (self.peek() == .keyword_if) {
            _ = self.advance();
            try children.append(self.allocator, try self.parseExpression(true));
        }
        _ = try self.expect(.equal_angle_bracket_right);
        const value = if (self.peek() == .l_brace)
            try self.parseBlock(true)
        else
            try self.parseExpression(true);
        try children.append(self.allocator, value);
        return self.addNodeWithSpanStart(.match_arm, pattern_start, .{ .node_range = try self.appendChildren(children.items) }, self.tokens.items(.start)[pattern_start]);
    }

    // Patterns

    fn parsePattern(self: *Parser) ParseError!NodeIndex {
        try self.enterNesting();
        defer self.nesting_depth -= 1;
        return switch (self.peek()) {
            .underscore => self.addNode(.pattern_wildcard, self.advance(), .{ .none = {} }),
            .identifier => self.addNode(.pattern_binding, self.advance(), .{ .none = {} }),
            .number_literal, .char_literal => blk: {
                const literal = try self.addNode(.pattern_literal, self.advance(), .{ .none = {} });
                if (self.peek() == .period_period or self.peek() == .period_period_equal) {
                    const operator = self.advance();
                    const hi = try self.parsePatternBound();
                    break :blk try self.addNodeWithSpanStart(.pattern_range, operator, .{ .node_and_node = .{ literal, hi } }, self.nodeSpan(literal).start);
                }
                break :blk literal;
            },
            .string_literal, .keyword_true, .keyword_false => self.addNode(.pattern_literal, self.advance(), .{ .none = {} }),
            .minus => blk: {
                const minus = self.advance();
                const number = try self.expect(.number_literal);
                const literal = try self.addNode(.pattern_literal, number, .{ .none = {} });
                const negative = try self.addNode(.pattern_negative_number, minus, .{ .node = literal });
                if (self.peek() == .period_period or self.peek() == .period_period_equal) {
                    const operator = self.advance();
                    const hi = try self.parsePatternBound();
                    break :blk try self.addNodeWithSpanStart(.pattern_range, operator, .{ .node_and_node = .{ negative, hi } }, self.nodeSpan(negative).start);
                }
                break :blk negative;
            },
            .period => self.parseVariantPattern(),
            else => self.fail(.expected_expression, null),
        };
    }

    /// One bound of a range pattern: an optionally negated number/char literal.
    fn parsePatternBound(self: *Parser) ParseError!NodeIndex {
        if (self.peek() == .minus) {
            const minus = self.advance();
            const number = try self.expect(.number_literal);
            const literal = try self.addNode(.pattern_literal, number, .{ .none = {} });
            return self.addNode(.pattern_negative_number, minus, .{ .node = literal });
        }
        return switch (self.peek()) {
            .number_literal, .char_literal => self.addNode(.pattern_literal, self.advance(), .{ .none = {} }),
            else => self.fail(.expected_expression, null),
        };
    }

    fn parseVariantPattern(self: *Parser) ParseError!NodeIndex {
        const period = try self.expect(.period);
        _ = try self.expect(.identifier);
        var patterns: std.ArrayList(NodeIndex) = .empty;
        defer patterns.deinit(self.allocator);
        if (self.peek() == .l_paren) {
            _ = self.advance();
            try self.parsePatternList(&patterns, .r_paren, true);
            _ = try self.expect(.r_paren);
        }
        return self.addNodeWithChildren(.pattern_variant, period, patterns.items);
    }

    fn parsePatternList(
        self: *Parser,
        patterns: *std.ArrayList(NodeIndex),
        closing: tokenizer.Token.Tag,
        allow_empty: bool,
    ) ParseError!void {
        if (self.peek() == closing) {
            if (!allow_empty) return self.fail(.expected_expression, null);
            return;
        }
        while (true) {
            try patterns.append(self.allocator, try self.parsePattern());
            if (self.peek() != .comma) break;
            _ = self.advance();
            if (self.peek() == closing) break;
        }
    }

    // Expression precedence, from the outermost operators down to primary expressions.

    // Struct-literal eligibility is carried through the outer expression; delimited subexpressions opt back in.
    fn parseExpression(self: *Parser, allow_struct_literal: bool) ParseError!NodeIndex {
        try self.enterNesting();
        defer self.nesting_depth -= 1;
        return self.parseRecoveryExpression(allow_struct_literal);
    }

    // Recovery is deliberately a single optional layer: `a or b or c` is rejected unless grouped.
    fn parseRecoveryExpression(self: *Parser, allow_struct_literal: bool) ParseError!NodeIndex {
        const left = try self.parsePipeExpression(allow_struct_literal);
        if (self.peek() != .keyword_or) return left;

        const operator = self.advance();
        const right = try self.parseRecoveryFallback(allow_struct_literal);
        return self.addNodeWithSpanStart(.recover, operator, .{ .node_and_node = .{ left, right } }, self.nodeSpan(left).start);
    }

    fn parseRecoveryFallback(self: *Parser, allow_struct_literal: bool) ParseError!NodeIndex {
        return switch (self.peek()) {
            .keyword_return => self.parseReturn(false, allow_struct_literal),
            .keyword_break => self.parseLoopControl(false, .break_stmt),
            .keyword_continue => self.parseLoopControl(false, .continue_stmt),
            .l_brace => self.parseBlock(true),
            else => self.parsePipeExpression(allow_struct_literal),
        };
    }

    fn parsePipeExpression(self: *Parser, allow_struct_literal: bool) ParseError!NodeIndex {
        var left = try self.parseRangeExpression(allow_struct_literal);
        while (self.peek() == .pipe_angle_bracket_right) {
            const operator = self.advance();
            const target = try self.parsePostfixExpression(allow_struct_literal);
            left = try self.addNodeWithSpanStart(.pipe, operator, .{ .node_and_node = .{ left, target } }, self.nodeSpan(left).start);
        }
        return left;
    }

    fn parseRangeExpression(self: *Parser, allow_struct_literal: bool) ParseError!NodeIndex {
        const left = try self.parseBinaryExpression(allow_struct_literal, 0);
        if (self.peek() != .period_period and self.peek() != .period_period_equal) return left;
        const operator = self.advance();
        const right = try self.parseBinaryExpression(allow_struct_literal, 0);
        const node = try self.addNodeWithSpanStart(.range, operator, .{ .node_and_node = .{ left, right } }, self.nodeSpan(left).start);
        if (self.peek() == .period_period or self.peek() == .period_period_equal) return self.fail(.expected_token, null);
        return node;
    }

    const BinaryOperator = struct { tag: Node.Tag, precedence: u8 };

    fn binaryOperator(tag: tokenizer.Token.Tag) ?BinaryOperator {
        return switch (tag) {
            .pipe_pipe => .{ .tag = .logical_or, .precedence = 10 },
            .ampersand_ampersand => .{ .tag = .logical_and, .precedence = 20 },
            .pipe => .{ .tag = .bit_or, .precedence = 25 },
            .caret => .{ .tag = .bit_xor, .precedence = 26 },
            .ampersand => .{ .tag = .bit_and, .precedence = 27 },
            .equal_equal => .{ .tag = .equal, .precedence = 30 },
            .bang_equal => .{ .tag = .not_equal, .precedence = 30 },
            .angle_bracket_left => .{ .tag = .less_than, .precedence = 40 },
            .angle_bracket_right => .{ .tag = .greater_than, .precedence = 40 },
            .angle_bracket_left_equal => .{ .tag = .less_or_equal, .precedence = 40 },
            .angle_bracket_right_equal => .{ .tag = .greater_or_equal, .precedence = 40 },
            .angle_bracket_left_angle_bracket_left => .{ .tag = .shift_left, .precedence = 45 },
            .angle_bracket_right_angle_bracket_right => .{ .tag = .shift_right, .precedence = 45 },
            .plus => .{ .tag = .add, .precedence = 50 },
            .minus => .{ .tag = .sub, .precedence = 50 },
            .plus_percent => .{ .tag = .wrapping_add, .precedence = 50 },
            .minus_percent => .{ .tag = .wrapping_sub, .precedence = 50 },
            .asterisk => .{ .tag = .mul, .precedence = 60 },
            .asterisk_percent => .{ .tag = .wrapping_mul, .precedence = 60 },
            .slash => .{ .tag = .div, .precedence = 60 },
            .percent => .{ .tag = .mod, .precedence = 60 },
            else => null,
        };
    }

    // The right side uses precedence + 1, which makes equal-precedence operators left-associative.
    fn parseBinaryExpression(self: *Parser, allow_struct_literal: bool, min_precedence: u8) ParseError!NodeIndex {
        var left = try self.parseUnaryExpression(allow_struct_literal);
        while (binaryOperator(self.peek())) |binary_operator| {
            if (binary_operator.precedence < min_precedence) break;
            // `|` starts a capture (`if x |v| { ... }`), not bit-or, when
            // followed by `identifier | {`. A bit-or chain like `a | b | c`
            // has an identifier after the second pipe, not a brace.
            if (self.peek() == .pipe and
                (self.peekAt(self.token_cursor + 1) == .identifier or self.peekAt(self.token_cursor + 1) == .underscore) and
                self.peekAt(self.token_cursor + 2) == .pipe and
                self.peekAt(self.token_cursor + 3) == .l_brace) break;
            const operator = self.advance();
            const right = try self.parseBinaryExpression(allow_struct_literal, binary_operator.precedence + 1);
            left = try self.addNodeWithSpanStart(binary_operator.tag, operator, .{ .node_and_node = .{ left, right } }, self.nodeSpan(left).start);
        }
        return left;
    }

    fn parseUnaryExpression(self: *Parser, allow_struct_literal: bool) ParseError!NodeIndex {
        try self.enterNesting();
        defer self.nesting_depth -= 1;
        const tag: Node.Tag = switch (self.peek()) {
            .bang => .logical_not,
            .minus => .negate,
            .tilde => .bit_not,
            .ampersand => .address_of,
            .keyword_try => .try_expr,
            else => return self.parsePostfixExpression(allow_struct_literal),
        };
        const operator = self.advance();
        const operand = try self.parseUnaryExpression(allow_struct_literal);
        return self.addNode(tag, operator, .{ .node = operand });
    }

    fn parsePostfixExpression(self: *Parser, allow_struct_literal: bool) ParseError!NodeIndex {
        var expression = try self.parsePrimaryExpression(allow_struct_literal);
        while (true) {
            switch (self.peek()) {
                .period => {
                    const period = self.advance();
                    if (self.peek() == .asterisk) {
                        _ = self.advance();
                        expression = try self.addNodeWithSpanStart(.dereference, period, .{ .node = expression }, self.nodeSpan(expression).start);
                        continue;
                    }
                    _ = try self.expect(.identifier);
                    expression = try self.addNodeWithSpanStart(.field_access, period, .{ .node = expression }, self.nodeSpan(expression).start);
                },
                .l_paren => expression = try self.parseCallSuffix(expression),
                .l_bracket => {
                    const open = self.advance();
                    const index = try self.parseExpression(true);
                    _ = try self.expect(.r_bracket);
                    expression = try self.addNodeWithSpanStart(.index, open, .{ .node_and_node = .{ expression, index } }, self.nodeSpan(expression).start);
                },
                else => return expression,
            }
        }
    }

    fn parseCallSuffix(self: *Parser, callee: NodeIndex) ParseError!NodeIndex {
        const open_paren = try self.expect(.l_paren);
        var children: std.ArrayList(NodeIndex) = .empty;
        defer children.deinit(self.allocator);
        try children.append(self.allocator, callee);
        try self.parseExpressionList(&children, .r_paren, true, true);
        _ = try self.expect(.r_paren);
        return self.addNodeWithSpanStart(.call, open_paren, .{ .node_range = try self.appendChildren(children.items) }, self.nodeSpan(callee).start);
    }

    fn isComptimeOperandStart(self: *Parser, token: TokenIndex) bool {
        return switch (self.peekAt(token)) {
            .l_brace, .identifier, .number_literal, .string_literal, .char_literal, .keyword_true, .keyword_false, .keyword_if, .keyword_match, .keyword_struct, .keyword_enum, .l_paren, .l_bracket, .minus => true,
            else => false,
        };
    }

    fn parsePrimaryExpression(self: *Parser, allow_struct_literal: bool) ParseError!NodeIndex {
        return switch (self.peek()) {
            .identifier => blk: {
                // `comptime <expr>` evaluates at compile time. A plain
                // variable literally named `comptime` still works when the
                // next token cannot start an operand expression.
                const start = self.token_cursor;
                if (std.mem.eql(u8, self.tokenText(start), "comptime") and self.isComptimeOperandStart(start + 1)) {
                    const token = try self.expect(.identifier);
                    const operand = if (self.peek() == .l_brace)
                        try self.parseBlock(true)
                    else
                        try self.parseExpression(allow_struct_literal);
                    break :blk try self.addNode(.comptime_expr, token, .{ .node = operand });
                }
                if (allow_struct_literal and self.isPathFollowedByBrace())
                    break :blk self.parseStructLiteral();
                break :blk self.addNode(.identifier, self.advance(), .{ .none = {} });
            },
            .number_literal, .string_literal, .char_literal, .keyword_true, .keyword_false => self.addNode(.literal, self.advance(), .{ .none = {} }),
            .period => self.parseEnumLiteral(),
            .l_bracket => {
                const open = self.advance();
                var elements: std.ArrayList(NodeIndex) = .empty;
                defer elements.deinit(self.allocator);
                try self.parseExpressionList(&elements, .r_bracket, true, true);
                _ = try self.expect(.r_bracket);
                return self.addNodeWithChildren(.array_literal, open, elements.items);
            },
            .l_paren => self.parseGroupedExpression(),
            .l_brace => self.parseBlock(true),
            .keyword_if => self.parseIfExpression(),
            .keyword_match => self.parseMatchExpression(),
            .keyword_struct => self.parseAnonRecordType(),
            .invalid => self.fail(.expected_expression, null),
            else => self.fail(.expected_expression, null),
        };
    }

    fn parseGroupedExpression(self: *Parser) ParseError!NodeIndex {
        const open_paren = try self.expect(.l_paren);
        const expression = try self.parseExpression(true);
        _ = try self.expect(.r_paren);
        return self.addNode(.grouped_expr, open_paren, .{ .node = expression });
    }

    fn parseEnumLiteral(self: *Parser) ParseError!NodeIndex {
        const period = try self.expect(.period);
        _ = try self.expect(.identifier);
        return self.addNode(.enum_literal, period, .{ .none = {} });
    }

    fn parseStructLiteral(self: *Parser) ParseError!NodeIndex {
        const path_start = self.token_cursor;
        _ = try self.parsePath();
        _ = try self.expect(.l_brace);
        var initializers: std.ArrayList(NodeIndex) = .empty;
        defer initializers.deinit(self.allocator);
        while (self.peek() != .r_brace and self.peek() != .eof) {
            try initializers.append(self.allocator, try self.parseStructInitializer());
            if (self.peek() == .r_brace) break;
            _ = try self.expect(.comma);
            if (self.peek() == .r_brace) break;
        }
        _ = try self.expect(.r_brace);
        return self.addNodeWithChildren(.struct_literal, path_start, initializers.items);
    }

    fn parseStructInitializer(self: *Parser) ParseError!NodeIndex {
        const name = try self.expect(.identifier);
        _ = try self.expect(.colon);
        const value = try self.parseExpression(true);
        return self.addNode(.struct_initializer, name, .{ .node = value });
    }

    fn parseExpressionList(
        self: *Parser,
        expressions: *std.ArrayList(NodeIndex),
        closing: tokenizer.Token.Tag,
        allow_empty: bool,
        allow_trailing_comma: bool,
    ) ParseError!void {
        if (self.peek() == closing) {
            if (!allow_empty) return self.fail(.expected_expression, null);
            return;
        }
        while (true) {
            try expressions.append(self.allocator, try self.parseExpression(true));
            if (self.peek() != .comma) return;
            _ = self.advance();
            if (self.peek() == closing) {
                if (!allow_trailing_comma) return self.fail(.expected_expression, null);
                return;
            }
        }
    }

    // Token cursor and diagnostics

    fn peek(self: *const Parser) tokenizer.Token.Tag {
        return self.tokens.items(.tag)[self.token_cursor];
    }

    fn peekAt(self: *const Parser, index: TokenIndex) tokenizer.Token.Tag {
        const last: TokenIndex = @intCast(self.tokens.len - 1);
        return self.tokens.items(.tag)[@min(index, last)];
    }

    // Return the consumed token index and keep the cursor on EOF once reached.
    fn advance(self: *Parser) TokenIndex {
        const index = self.token_cursor;
        if (self.peek() != .eof) self.token_cursor += 1;
        return index;
    }

    fn fail(self: *Parser, message: Diagnostic.Message, expected: ?tokenizer.Token.Tag) ParseError {
        return self.failAt(self.token_cursor, message, expected);
    }

    fn failAt(
        self: *Parser,
        token_index: TokenIndex,
        message: Diagnostic.Message,
        expected: ?tokenizer.Token.Tag,
    ) ParseError {
        const diagnostic_token: TokenIndex = if (self.tokens.len == 0)
            0
        else
            @min(token_index, @as(TokenIndex, @intCast(self.tokens.len - 1)));
        const span: Ast.Span = if (self.tokens.len == 0)
            Ast.Span{ .start = @intCast(self.source.len), .end = @intCast(self.source.len) }
        else blk: {
            const token = self.tokens.get(diagnostic_token);
            break :blk .{ .start = token.start, .end = token.end };
        };
        self.diagnostics.append(self.allocator, .{
            .token = diagnostic_token,
            .span = span,
            .expected = expected,
            .message = message,
        }) catch return error.OutOfMemory;
        return error.UnexpectedToken;
    }

    fn enterNesting(self: *Parser) ParseError!void {
        if (self.nesting_depth >= 512) return self.fail(.nesting_too_deep, null);
        self.nesting_depth += 1;
    }

    fn expect(self: *Parser, tag: tokenizer.Token.Tag) ParseError!TokenIndex {
        if (self.peek() != tag) {
            const message: Diagnostic.Message = if (tag == .term) .expected_terminator else .expected_token;
            return self.fail(message, tag);
        }
        return self.advance();
    }

    // AST construction

    fn appendChildren(self: *Parser, children: []const NodeIndex) ParseError!Ast.NodeRange {
        // Variable-length child lists stay contiguous and nodes store only their range.
        const start: u32 = @intCast(self.extra_data.items.len);
        try self.extra_data.appendSlice(self.allocator, children);
        const end: u32 = @intCast(self.extra_data.items.len);
        return .{ .start = start, .end = end };
    }

    fn addNode(self: *Parser, tag: Node.Tag, main_token: TokenIndex, data: Node.Data) ParseError!NodeIndex {
        return self.addNodeWithSpanStart(tag, main_token, data, self.tokens.items(.start)[main_token]);
    }

    fn addNodeWithSpanStart(
        self: *Parser,
        tag: Node.Tag,
        main_token: TokenIndex,
        data: Node.Data,
        span_start: u32,
    ) ParseError!NodeIndex {
        const index: NodeIndex = @intCast(self.nodes.len);
        const span_end = if (self.token_cursor == 0)
            span_start
        else
            self.tokens.items(.end)[self.token_cursor - 1];
        try self.nodes.append(self.allocator, .{ .tag = tag, .main_token = main_token, .data = data });
        try self.spans.append(self.allocator, .{ .start = span_start, .end = span_end });
        return index;
    }

    fn addNodeWithChildren(
        self: *Parser,
        tag: Node.Tag,
        main_token: TokenIndex,
        children: []const NodeIndex,
    ) ParseError!NodeIndex {
        const range = try self.appendChildren(children);
        return self.addNode(tag, main_token, .{ .node_range = range });
    }

    fn nodeSpan(self: *const Parser, node: NodeIndex) Ast.Span {
        return self.spans.items[node];
    }

    fn nodeTag(self: *const Parser, node: NodeIndex) Node.Tag {
        return self.nodes.items(.tag)[node];
    }

    fn tokenText(self: *const Parser, index: TokenIndex) []const u8 {
        const token = self.tokens.get(index);
        return self.source[token.start..token.end];
    }
};

fn isExpressionBoundary(tag: tokenizer.Token.Tag) bool {
    return switch (tag) {
        .term, .r_brace, .r_paren, .r_bracket, .comma, .eof => true,
        else => false,
    };
}

fn isStatementNode(tag: Node.Tag) bool {
    return switch (tag) {
        .inferred_decl,
        .typed_decl,
        .assignment,
        .defer_stmt,
        .return_stmt,
        .break_stmt,
        .continue_stmt,
        .expr_stmt,
        .while_stmt,
        .for_stmt,
        .comptime_stmt,
        => true,
        else => false,
    };
}

fn isBareControl(tag: Node.Tag) bool {
    return tag == .if_expr or tag == .match_expr or tag == .block;
}

fn isPostfixNode(tag: Node.Tag) bool {
    return switch (tag) {
        .identifier, .literal, .grouped_expr, .enum_literal, .struct_literal, .call, .field_access, .dereference, .index, .if_expr, .match_expr => true,
        else => false,
    };
}

fn isAssignmentTag(tag: tokenizer.Token.Tag) bool {
    return switch (tag) {
        .equal, .plus_equal, .minus_equal, .asterisk_equal, .slash_equal, .ampersand_equal, .pipe_equal, .caret_equal, .angle_bracket_left_angle_bracket_left_equal, .angle_bracket_right_angle_bracket_right_equal, .plus_percent_equal, .minus_percent_equal, .asterisk_percent_equal => true,
        else => false,
    };
}

const TestParser = struct {
    allocator: std.mem.Allocator,
    tokens: Ast.TokenList,
    parser: Parser,

    fn init(allocator: std.mem.Allocator, source: [:0]const u8) !TestParser {
        var tokens: Ast.TokenList = .empty;
        errdefer tokens.deinit(allocator);
        var lexer = tokenizer.Tokenizer.init(source);
        while (true) {
            const token = lexer.next();
            try tokens.append(allocator, token);
            if (token.tag == .eof) break;
        }
        const token_slice = tokens.slice();
        return .{
            .allocator = allocator,
            .tokens = tokens,
            .parser = Parser.init(allocator, source, token_slice),
        };
    }

    fn deinit(self: *TestParser) void {
        self.parser.deinit();
        self.tokens.deinit(self.allocator);
    }
};

test "parser accepts an empty source as an empty program" {
    var test_parser = try TestParser.init(std.testing.allocator, "");
    defer test_parser.deinit();
    const root = try test_parser.parser.parseProgram();
    try std.testing.expectEqual(@as(NodeIndex, 0), root);
    const range = test_parser.parser.nodes.items(.data)[root].node_range;
    try std.testing.expectEqual(range.start, range.end);
}

test "parser builds declarations, aggregate types, and procedures" {
    const source =
        \\import std.io;
        \\Point :: struct #repr(C) { x: u64, y: u64, }
        \\Color :: enum { Ready, Error(message: []u8), }
        \\add :: (a: u64, b: u64,) -> u64 {
        \\    result := a + b * 2;
        \\    return result;
        \\}
    ;
    var test_parser = try TestParser.init(std.testing.allocator, source);
    defer test_parser.deinit();

    const root = try test_parser.parser.parseProgram();
    try std.testing.expectEqual(@as(NodeIndex, 0), root);
    const root_range = test_parser.parser.nodes.items(.data)[root].node_range;
    const declarations = test_parser.parser.extra_data.items[root_range.start..root_range.end];
    try std.testing.expectEqual(@as(usize, 4), declarations.len);
    try std.testing.expectEqual(Node.Tag.import_decl, test_parser.parser.nodeTag(declarations[0]));
    try std.testing.expectEqual(Node.Tag.named_decl, test_parser.parser.nodeTag(declarations[1]));
    try std.testing.expectEqual(Node.Tag.named_decl, test_parser.parser.nodeTag(declarations[2]));
    try std.testing.expectEqual(Node.Tag.named_decl, test_parser.parser.nodeTag(declarations[3]));
    try std.testing.expectEqual(@as(u32, @intCast(source.len)), test_parser.parser.spans.items[root].end);
}

test "parser uses the documented binary precedence and left associativity" {
    const source = "value :: 1 + 2 * 3 - 4;";
    var test_parser = try TestParser.init(std.testing.allocator, source);
    defer test_parser.deinit();

    _ = try test_parser.parser.parseProgram();
    const declaration = test_parser.parser.extra_data.items[0];
    const expression = test_parser.parser.nodes.items(.data)[declaration].node;
    try std.testing.expectEqual(Node.Tag.sub, test_parser.parser.nodeTag(expression));
    const subtraction = test_parser.parser.nodes.items(.data)[expression].node_and_node;
    try std.testing.expectEqual(Node.Tag.add, test_parser.parser.nodeTag(subtraction[0]));
    const addition = test_parser.parser.nodes.items(.data)[subtraction[0]].node_and_node;
    try std.testing.expectEqual(Node.Tag.literal, test_parser.parser.nodeTag(addition[0]));
    try std.testing.expectEqual(Node.Tag.mul, test_parser.parser.nodeTag(addition[1]));
}

test "parser handles control flow, patterns, captures, and block tails" {
    const source =
        \\run :: () {
        \\    if ready |value| { consume(value); } else { fallback(); }
        \\    for i, j in 0..items.len { consume(i, j); }
        \\    while running { tick(); }
        \\    match state {
        \\        .Ready => 1,
        \\        .Error(reason) if reason != 0 => { report(reason); 2 },
        \\        -1 => 3,
        \\        _ => 0,
        \\    };
        \\}
    ;
    var test_parser = try TestParser.init(std.testing.allocator, source);
    defer test_parser.deinit();
    _ = try test_parser.parser.parseProgram();
}

test "parser parses the repository example program" {
    const embedded = @embedFile("example.ko");
    const source = try std.testing.allocator.allocSentinel(u8, embedded.len, 0);
    defer std.testing.allocator.free(source);
    @memcpy(source, embedded);
    var test_parser = try TestParser.init(std.testing.allocator, source);
    defer test_parser.deinit();

    _ = try test_parser.parser.parseProgram();
}

test "parser handles unary, postfix, pipeline, range, and recovery expressions" {
    const source = "value :: !-try source.read()[0] + 1..limit |> transform(extra) or return .Failed;";
    var test_parser = try TestParser.init(std.testing.allocator, source);
    defer test_parser.deinit();
    _ = try test_parser.parser.parseProgram();
}

fn findFirstTag(parser: *Parser, tag: Node.Tag) ?NodeIndex {
    for (parser.nodes.items(.tag), 0..) |candidate, index| {
        if (candidate == tag) return @intCast(index);
    }
    return null;
}

fn nodeChildren(parser: *Parser, node: NodeIndex) []const NodeIndex {
    const range = parser.nodes.items(.data)[node].node_range;
    return parser.extra_data.items[range.start..range.end];
}

test "parser disambiguates capture pipes from bitwise-or" {
    // Plain capture: second child of if_expr is the capture node.
    {
        var test_parser = try TestParser.init(std.testing.allocator, "f :: () -> u64 { if ready |v| { return v; } return 0; }");
        defer test_parser.deinit();
        _ = try test_parser.parser.parseProgram();
        const if_node = findFirstTag(&test_parser.parser, .if_expr).?;
        const children = nodeChildren(&test_parser.parser, if_node);
        try std.testing.expectEqual(Node.Tag.capture, test_parser.parser.nodeTag(children[1]));
    }
    // Bit-or chain in the condition: no capture child, condition is bit_or.
    {
        var test_parser = try TestParser.init(std.testing.allocator, "f :: () -> bool { if a | b | c { return true; } return false; }");
        defer test_parser.deinit();
        _ = try test_parser.parser.parseProgram();
        const if_node = findFirstTag(&test_parser.parser, .if_expr).?;
        const children = nodeChildren(&test_parser.parser, if_node);
        try std.testing.expectEqual(Node.Tag.bit_or, test_parser.parser.nodeTag(children[0]));
        try std.testing.expectEqual(Node.Tag.block, test_parser.parser.nodeTag(children[1]));
    }
    // Bit-or condition followed by a capture.
    {
        var test_parser = try TestParser.init(std.testing.allocator, "f :: () -> u64 { if a | b |v| { return v; } return 0; }");
        defer test_parser.deinit();
        _ = try test_parser.parser.parseProgram();
        const if_node = findFirstTag(&test_parser.parser, .if_expr).?;
        const children = nodeChildren(&test_parser.parser, if_node);
        try std.testing.expectEqual(Node.Tag.bit_or, test_parser.parser.nodeTag(children[0]));
        try std.testing.expectEqual(Node.Tag.capture, test_parser.parser.nodeTag(children[1]));
    }
    // Discard capture parses as a capture node.
    {
        var test_parser = try TestParser.init(std.testing.allocator, "f :: () -> u64 { if ready |_| { return 1; } return 0; }");
        defer test_parser.deinit();
        _ = try test_parser.parser.parseProgram();
        const if_node = findFirstTag(&test_parser.parser, .if_expr).?;
        const children = nodeChildren(&test_parser.parser, if_node);
        try std.testing.expectEqual(Node.Tag.capture, test_parser.parser.nodeTag(children[1]));
    }
}

test "parser diagnoses invalid assignment targets and missing terminators" {
    const cases = [_]struct { source: [:0]const u8, message: Diagnostic.Message }{
        .{ .source = "run :: () { left + right = value; }", .message = .invalid_assignment_target },
        .{ .source = "run :: () { call() }", .message = .expected_terminator },
    };
    for (cases) |case| {
        var test_parser = try TestParser.init(std.testing.allocator, case.source);
        defer test_parser.deinit();
        try std.testing.expectError(error.UnexpectedToken, test_parser.parser.parseProgram());
        try std.testing.expectEqual(case.message, test_parser.parser.diagnostics.items[0].message);
        try std.testing.expect(Diagnostic.Message.text(case.message).len > 0);
        try std.testing.expect(test_parser.parser.diagnostics.items[0].span.start <= case.source.len);
    }
}

test "parser transfers its tree into an Ast with matching spans" {
    var test_parser = try TestParser.init(std.testing.allocator, "value :: 42;");
    defer test_parser.deinit();
    _ = try test_parser.parser.parseProgram();

    var ast = test_parser.parser.takeAst();
    defer ast.deinit(std.testing.allocator);
    try std.testing.expectEqual(ast.nodes.len, ast.spans.items.len);
    try std.testing.expect(ast.extra_data.items.len > 0);
}

test "parser handles contextual many pointers and rejects other markers" {
    var valid = try TestParser.init(std.testing.allocator, "[*many]u8");
    defer valid.deinit();
    const type_node = try valid.parser.parseType();
    try std.testing.expectEqual(Node.Tag.type_many_pointer, valid.parser.nodeTag(type_node));

    var invalid = try TestParser.init(std.testing.allocator, "[*few]u8");
    defer invalid.deinit();
    try std.testing.expectError(error.UnexpectedToken, invalid.parser.parseType());
    try std.testing.expectEqual(.invalid_many_pointer, invalid.parser.diagnostics.items[0].message);
    try std.testing.expectEqual(@as(u32, 2), invalid.parser.diagnostics.items[0].span.start);
    try std.testing.expectEqual(@as(u32, 5), invalid.parser.diagnostics.items[0].span.end);
}

test "parentheses re-enable struct literals in a control-flow condition" {
    const source = "run :: () { if (Point { x: 1 }.x == 1) { work(); } }";
    var test_parser = try TestParser.init(std.testing.allocator, source);
    defer test_parser.deinit();
    _ = try test_parser.parser.parseProgram();
}

test "parser rejects unparenthesized struct literals in control-flow headers" {
    const source = "run :: () { if Point { x: 1 } { work(); } }";
    var test_parser = try TestParser.init(std.testing.allocator, source);
    defer test_parser.deinit();
    try std.testing.expectError(error.UnexpectedToken, test_parser.parser.parseProgram());
}

test "parser rejects chained recovery and range operators" {
    const sources = [_][:0]const u8{
        "value :: first or second or third;",
        "value :: 0..1..2;",
    };
    for (sources) |source| {
        var test_parser = try TestParser.init(std.testing.allocator, source);
        defer test_parser.deinit();
        try std.testing.expectError(error.UnexpectedToken, test_parser.parser.parseProgram());
    }
}
