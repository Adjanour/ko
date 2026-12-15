const list = item => optional(seq(item, repeat(seq(',', item)), optional(',')));

module.exports = grammar({
  name: 'ko',

  extras: $ => [/[\s\r\n]+/, $.line_comment],
  word: $ => $.identifier,
  conflicts: $ => [
    [$.module_path, $.expression],
    // `|` is both bitwise-or and capture opener (`|v|`); prec.dynamic on
    // the capture sequence resolves toward capture when the full
    // `|ident| {` shape is present (mirrors parser.zig lookahead).
    [$.while_statement, $.expression],
    [$.if_expression, $.expression],
    [$.declaration, $.expression],
    // A leading `{` block is a statement (bare block) or an expression
    // (block expression) depending on context; GLR resolves both.
    [$.statement, $.expression],
    [$.expression, $.comptime_expression],
    [$.expression, $.arm],
  ],

  rules: {
    source_file: $ => repeat(choice($.external, $.import_declaration, $.declaration, $.comptime_declaration, ";")),
    comptime_declaration: $ => seq('comptime', $.block),
    import_declaration: $ => seq('import', $.module_path, ';'),
    module_path: $ => seq($.identifier, repeat(seq('.', $.identifier))),
    declaration: $ => seq(optional(choice('private', 'test', 'comptime', 'extern')), $.identifier, '::', choice($.procedure, prec.dynamic(1, $.struct_type), $.enum_type, seq($.expression, ';'))),
    external: $ => seq('extern', $.identifier, '::', '(', optional($.parameters), ')', optional(seq('->', $.type)), ';'),
    directive: $ => seq('#', $.identifier, optional(seq('(', list($.expression), ')'))),
    variant: $ => seq($.identifier, optional(seq('(', list($.field), ')'))),
    local: $ => seq(optional('comptime'), $.identifier, choice(':=', seq(':', $.type, '=')), $.expression, ';'),
    procedure: $ => seq('(', optional($.parameters), ')', optional(seq('->', $.type)), $.block),
    parameters: $ => seq($.parameter, repeat(seq(',', $.parameter)), optional(',')),
    parameter: $ => seq($.identifier, ':', $.type),
    type: $ => choice(
      $.struct_type,
      seq($.module_path, optional(seq('(', list($.expression), ')'))),
      seq(choice('?', '!', '*'), $.type),
      seq('[', ']', $.type),
      seq('[', '*', 'many', ']', $.type),
      seq('[', $.expression, ']', $.type),
      seq('(', optional($.parameters), ')', optional(seq('->', $.type))),
    ),
    struct_type: $ => seq('struct', repeat($.directive), '{', list($.field), '}'),
    field: $ => seq(repeat($.directive), $.identifier, ':', $.type),
    enum_type: $ => seq('enum', repeat($.directive), '{', list($.variant), '}'),
    block: $ => seq('{', repeat(choice($.declaration, $.statement)), '}'),
    // Bare blocks are statements (nested scopes) and block expressions
    // are primaries. Kept in sync with parser.zig.
    statement: $ => choice($.block, $.local, $.while_statement, $.for_statement, $.return_statement, $.defer_statement, $.break_statement, $.continue_statement, $.assignment, seq($.expression, optional(';'))),

    while_statement: $ => seq('while', $.expression, optional(prec.dynamic(1, seq('|', choice($.identifier, '_'), '|'))), $.block),
    for_statement: $ => seq('for', $.identifier, repeat(seq(',', $.identifier)), 'in', $.expression, $.block),

    pattern: $ => choice($.identifier, seq(choice($.number, $.character, seq('-', $.number)), choice('..', '..='), choice($.number, $.character, seq('-', $.number))), $.literal, seq('-', $.number), seq('.', $.identifier, optional(seq('(', list($.pattern), ')'))), '_'),
    return_statement: $ => seq('return', optional($.expression), ';'),
    defer_statement: $ => seq('defer', $.statement),
    break_statement: $ => seq('break', ';'),
    continue_statement: $ => seq('continue', ';'),
    assignment: $ => seq($.expression, choice('=', '+=', '-=', '*=', '/=', '&=', '|=', '^=', '<<=', '>>=', '+%=', '-%=', '*%='), $.expression, ';'),
    expression: $ => choice($.binary_expression, $.unary_expression, $.call_expression, $.index_expression, $.field_expression, $.array_literal, $.struct_literal, $.struct_type, $.if_expression, $.match_expression, $.block, $.comptime_expression, $.literal, $.identifier, seq('.', $.identifier), seq('(', $.expression, ')')),
    comptime_expression: $ => seq('comptime', choice($.block, $.expression)),
    binary_expression: $ => choice(
      prec.right(1, seq($.expression, 'or', choice($.expression, $.block, 'break', 'continue', seq('return', optional($.expression))))),
      ...[['|>'], ['..', '..='], ['||'], ['&&'], ['|'], ['^'], ['&'], ['==', '!='], ['<', '>', '<=', '>='], ['<<', '>>'], ['+', '-', '+%', '-%'], ['*', '/', '%', '*%']]
        .map((ops, i) => prec.left(i + 2, seq($.expression, ops.length === 1 ? ops[0] : choice(...ops), $.expression))),
    ),
    unary_expression: $ => prec(14, seq(choice('!', '-', '&', '~', 'try'), $.expression)),
    call_expression: $ => prec.left(15, seq($.expression, '(', list($.expression), ')')),
    index_expression: $ => prec.left(15, seq($.expression, '[', $.expression, ']')),
    field_expression: $ => prec.left(15, seq($.expression, '.', choice($.identifier, '*'))),
    array_literal: $ => seq('[', list($.expression), ']'),
    struct_literal: $ => seq($.module_path, '{', list($.field_initializer), '}'),
    field_initializer: $ => seq($.identifier, ':', $.expression),
    if_expression: $ => seq('if', $.expression, optional(prec.dynamic(1, seq('|', choice($.identifier, '_'), '|'))), $.block, optional(seq('else', choice($.block, $.if_expression)))),
    arm: $ => seq($.pattern, optional(seq('if', $.expression)), '=>', choice($.block, $.expression)),
    match_expression: $ => seq('match', $.expression, '{', list($.arm), '}'),
    literal: $ => choice($.number, $.string, $.character, 'true', 'false', 'none'),
    number: _ => /(?:0[xX][0-9A-Fa-f_]+|0[bB][01_]+|[0-9][0-9_]*(?:\.[0-9_]+)?(?:[eE][+-]?[0-9_]+)?)/,
    string: _ => /"([^"\\]|\\.)*"/,
    character: _ => /'([^'\\]|\\.)*'/,
    identifier: _ => /[A-Za-z_][A-Za-z0-9_]*/,
    line_comment: _ => token(seq('//', /.*/)),
  },
});
