# Kō v0 grammar

The grammar below uses ISO-style Extended Backus-Naur Form (EBNF):

- `=` defines a production;
- `;` terminates a production;
- `,` means concatenation;
- `|` separates alternatives;
- `[ ... ]` denotes an optional element;
- `{ ... }` denotes zero or more repetitions;
- `( ... )` groups grammar elements;
- text in double quotes is a literal token.

`IDENTIFIER`, `NUMBER`, `STRING`, `CHAR`, `TERM`, and `EOF` are tokens
provided by the tokenizer. Keywords and operators written in double quotes
are literal tokens.

```ebnf
(* KŌ v0 GRAMMAR *)

(* TOP LEVEL *)

program = { declaration | TERM }, EOF ;

declaration = import_decl | named_decl ;

(* Standalone `TERM` tokens between top-level declarations are ignored. *)

import_decl = "import", path, TERM ;

path = IDENTIFIER, { ".", IDENTIFIER } ;


(* DIRECTIVES *)

directive = "#", IDENTIFIER, [ "(", [ args ], ")" ] ;


(* DATA DECLARATIONS *)

struct_expr = "struct", { directive }, "{", [ field_list ], "}" ;

enum_expr = "enum", { directive }, "{", [ variant_list ], "}" ;

field_list = field, { ",", field }, [ "," ] ;

field = { directive }, IDENTIFIER, ":", type ;

variant_list = variant, { ",", variant }, [ "," ] ;

variant = IDENTIFIER, [ "(", field_list, ")" ] ;


(* TYPES *)

type =
      "!", type
    | "?", type
    | "[", "]", type
    | "[", expression, "]", type
    | "*", type
    | "[", "*", "many", "]", type
    | path ;

(* `many` is contextual here: the tokenizer emits IDENTIFIER, and the
   parser recognizes the lexeme `many` only in this type form. *)


(* NAMED DECLARATIONS AND PROCEDURES *)

procedure = "(", [ param_list ], ")", [ "->", type ], block ;

named_decl =
    [ "private" | "test" ], IDENTIFIER, "::",
    ( struct_expr | enum_expr | procedure | expression, TERM ) ;

extern_decl =
    "extern", IDENTIFIER, "::", signature, TERM ;

signature = "(", [ param_list ], ")", [ "->", type ] ;

(* `private` and `test` are contextual identifiers recognized only in this
   position; `test` declarations must be zero-argument procedures (checked
   semantically). An `extern` declaration has an empty body by definition and
   is implemented by the host under the declared name. *)

param_list = param, { ",", param }, [ "," ] ;

param = IDENTIFIER, ":", type ;


(* BLOCKS AND STATEMENTS *)

block = "{", { statement }, [ expression ], "}" ;

statement = simple_statement, TERM | compound_statement ;

simple_statement = inferred_decl | typed_decl | assignment
    | defer_stmt | return_stmt | flow_stmt | expr_stmt ;

compound_statement = while_stmt | for_stmt | if_expr | match_expr ;

inferred_decl = IDENTIFIER, ":=", expression ;

typed_decl = IDENTIFIER, ":", type, "=", expression ;

assignment = postfix_expr, assign_op, expression ;

assign_op = "=" | "+=" | "-=" | "*=" | "/=" ;

defer_stmt = "defer", expression ;

return_stmt = "return", [ expression ] ;

flow_stmt = "break" | "continue" ;

expr_stmt = expression ;


(* CAPTURE AND LOOPS *)

capture = "|", IDENTIFIER, "|" ;

while_stmt = "while", expression, [ capture ], block ;

for_stmt = "for", for_pattern, "in", expression, block ;

for_pattern = IDENTIFIER, { ",", IDENTIFIER } ;


(* IF EXPRESSIONS *)

if_expr =
    "if", expression, [ capture ], block,
    [ "else", ( if_expr | block ) ] ;


(* MATCH EXPRESSIONS *)

match_expr =
    "match", expression, "{",
    [ match_arm, { ",", match_arm }, [ "," ] ],
    "}" ;

match_arm =
    pattern, [ "if", expression ], "=>",
    ( block | expression ) ;


(* PATTERNS *)

pattern = "_" | literal | "-", NUMBER | binding_name | variant_pattern ;

(* The tokenizer emits `_` as a dedicated underscore token. *)
binding_name = IDENTIFIER ;

variant_pattern = ".", IDENTIFIER, [ "(", [ pattern_list ], ")" ] ;

pattern_list = pattern, { ",", pattern }, [ "," ] ;


(* EXPRESSIONS *)

expression = recovery_expr ;

recovery_expr = pipe_expr, [ "or", fallback ] ;

fallback = return_fallback | flow_fallback | block | pipe_expr ;

return_fallback = "return", [ expression ] ;

flow_fallback = "break" | "continue" ;

pipe_expr = range_expr, { "|>", pipe_target } ;

range_expr = binary_expr, [ "..", binary_expr ] ;

pipe_target = postfix_expr ;

(* Recognition skeleton; the binding-power table below determines the AST. *)
binary_expr = unary_expr, { binary_op, unary_expr } ;

binary_op =
      "||"
    | "&&"
    | "=="
    | "!="
    | "<"
    | ">"
    | "<="
    | ">="
    | "+"
    | "-"
    | "*"
    | "/"
    | "%" ;

unary_expr = { unary_op }, postfix_expr ;

unary_op = "!" | "-" | "&" | "try" ;

postfix_expr = primary_expr, { postfix_part } ;

postfix_part =
      ".", IDENTIFIER
    | ".", "*"
    | "(", [ args ], ")"
    | "[", expression, "]" ;

primary_expr =
      IDENTIFIER
    | literal
    | "(", expression, ")"
    | enum_literal
    | struct_literal
    | array_literal
    | if_expr
    | match_expr ;


(* LITERALS AND CONSTRUCTION *)

enum_literal = ".", IDENTIFIER ;

array_literal = "[", [ args ], "]" ;

struct_literal = path, "{", [ struct_initializer_list ], "}" ;

struct_initializer_list =
    struct_initializer, { ",", struct_initializer }, [ "," ] ;

struct_initializer = IDENTIFIER, ":", expression ;

args = expression, { ",", expression }, [ "," ] ;

literal = NUMBER | STRING | CHAR | "true" | "false" ;
```

The grammar describes expression categories and valid forms. The Pratt parser
uses the following precedence and associativity table for expression parsing.

Higher precedence values bind more tightly. All binary operators are
left-associative. There are currently no right-associative binary operators.

| Binding power | Operators | Fixity | Associativity |
|--------------:|-----------|--------|---------------|
| 10 | `||` | infix | left |
| 20 | `&&` | infix | left |
| 30 | `==`, `!=` | infix | left |
| 40 | `<`, `>`, `<=`, `>=` | infix | left |
| 50 | `+`, `-` | infix | left |
| 60 | `*`, `/`, `%` | infix | left |
| 70 | `!`, `-`, `&`, `try` | prefix | right-to-left nesting |
| 80 | `.`, `.*`, `(...)`, `[...]` | postfix | left-to-right chaining |

For a Pratt implementation using separate left and right binding powers, a
left-associative infix operator at precedence `p` uses `(left = p, right =
p + 1)`. A right-associative infix operator would use `(left = p, right =
p)`. Prefix operators parse their operand at precedence `70`; postfix
operators bind at `80` and therefore attach within the operand of a prefix
operator: `-foo().value` is `-(foo().value)`.

Pipeline and recovery are expression layers outside this binary table:

```text
binary expression  ->  range  ->  pipeline  ->  recovery (`or`)
```

Consequently, `a + b |> f or return fallback` groups as:

```text
(a + b |> f) or return fallback
```

## Normative parser and tokenizer contract

The EBNF and the following contextual rules jointly define the syntax. The
tokenizer and parser implement them; where a form is parsed but restricted
semantically (assignment targets, pointer places, lifetimes), the checker
enforces the restriction and `LANGUAGE.md` states the rule.

### Statement boundaries and newlines

- `TERM` is emitted only for an explicit `;`. Newlines, including those in comments, are whitespace. EOF never inserts a terminator.
- Imports, named constant expressions, local declarations, assignments, calls, `defer`, `return`, `break`, `continue`, and other ordinary expression statements require `TERM`. Procedure, struct and enum definitions and block-bodied loops do not. Empty statements are not supported. Commas remain mandatory between list elements.
- A standalone, unmodified `if` or `match` expression may omit its terminator. Parse the complete expression first (including `else` and any postfix/infix operators); omit `TERM` only if the entire expression is a bare `if` or `match`. A semicolon after either is allowed as an expression statement. Other expression statements require `TERM` except for a value-block tail as described below. A declaration or assignment always requires its own terminator, even when its right side is a block-bodied expression.
- The block production is a recognition skeleton: procedure and loop bodies accept statements only; value-capable branch and recovery blocks also permit one final unterminated expression. A final bare `if` or `match` in a value-capable block is classified as its tail, not as a compound statement. No speculative newline handling is needed. Contextual rules resolve this overlap.

### Block results

An unterminated final expression in a value-capable block supplies its value. A terminated expression is discarded; a block without a tail yields `void` on normal completion. Procedure bodies require explicit `return` for non-void results. Loop bodies do not accept a value tail. Branch blocks used in statement position may discard their result. In value contexts, `if` must have an `else`, and normally completing branches must yield compatible types; match exhaustiveness and branch types are semantic checks. Recovery blocks must yield a compatible value or transfer control. A branch transferring control need not yield a value. `return`, `break`, and `continue` used as recovery fallbacks are part of the enclosing expression and do not consume a separate semicolon.

### Contextual disambiguation

- After `IDENTIFIER ::`, `(` followed by `)` or `IDENTIFIER :` commits to a procedure; otherwise parse an expression. `()` is not a standalone expression in v0. `struct` and `enum` commit to their declaration forms.
- When parsing the outer expression of an `if`/`while` condition, `for` iterable, or `match` scrutinee, disable unparenthesized struct literals at that expression level, including binary operands, recovery and pipeline targets. The first eligible `{` starts the required body or arm list. Explicitly delimited subexpressions (parentheses, call arguments, indices) restore ordinary expression parsing; nested control-flow constructs apply their own header restriction. For example `if (x == Point { x: 1 }) { ... }` is valid. `or { ... }` owns its fallback block explicitly; it does not consume the subsequent control-flow body.
- In ordinary expression contexts, a qualified `path` immediately followed by `{` commits to a struct literal; otherwise parse the identifier and postfix field accesses normally. This is syntactic recognition, not type lookup.
- `.Variant` is a primary expression. Its arguments, if any, are parsed exactly once by the general postfix call rule; semantic analysis recognizes a variant constructor call. Pattern payloads remain part of the pattern grammar.
- For a statement beginning with `IDENTIFIER`, look ahead for `:=` or `:` to recognize a local declaration. Otherwise parse an expression, then inspect for an assignment operator. An assignment's left side must have the syntactic shape of `postfix_expr` (a parenthesized expression qualifies); assignability is checked semantically. Reject an unparenthesized binary/prefix/recovery/range/pipeline left side. Assignment is not an expression.
- `many` is contextual in `[*many]T`; `_` is a wildcard token in patterns. The tokenizer emits `many` as IDENTIFIER and `_` as its dedicated underscore token. `func`, `let`, `mut`, and `as` remain ordinary identifiers. A negative numeric pattern uses separate `-` and `NUMBER` tokens.
- `..`, `|>`, `||`, `&&`, `::`, `:=`, `->`, `=>` and compound operators must be recognized using longest match; numeric scanning must not swallow the `..` in `0..items.len`. Capture uses a single `|`, not `||` or `|>`.

### Deliberate v0 limits

`::` is top-level only; local initialized bindings use `:=` or `: T =`.
Directives are supported only after `struct`/`enum` and before fields.
Pointer operations are the prefix `&place` (address-of) and the postfix `p.*`
(dereference); there is no prefix `*` dereference and no pointer arithmetic.
Which places may be addressed (`&local`, `&local.field`, `&items[i]`) and the
lifetime/escape rule for activation references are semantic checks, defined in
`LANGUAGE.md` §19. Ordinary `a or b or c` and `a..b..c`
are rejected; explicit grouping is permitted syntactically. Comparisons use
left associativity; operand compatibility is checked semantically (there is
no special chained-comparison meaning). Pipeline targets are postfix
expressions; callable validity is semantic. For a call-shaped target, prepend
the piped value to its outermost call arguments; otherwise call the target
with that value. Range binds more weakly than binary operators and more
strongly than pipeline.

### Parser acceptance examples

| Source fragment | Expected result |
|---|---|
| `x := 10; y := 20;` | Two statements |
| `x := 10 y := 20` | Reject: missing terminator |
| `foo() bar()` | Reject: missing terminator |
| `f :: () {}` | Procedure declaration |
| `v :: (10 + 20);` | Expression declaration |
| `while running {}` | While with identifier condition |
| `for i in 0..items.len {}` | For with half-open range |
| `match state { .Ready => run() }` | Match on identifier |
| `.Valid(10)` | One postfix call on variant primary |
| `-foo().value` | Negation of field access |
| `a - b - c` | Left-associated subtraction |
| `a + b * c` | Addition with multiplication on right |
| `a + b..c |> f or return fallback` | Recovery of pipeline of range |
| `a or b or c` | Reject: ungrouped recovery chain |
| `a + b = c` | Reject: invalid syntactic assignment LHS |
| `foo() = x;` | Parse; semantic assignability check |
| `if ready { 10 } else { 20 }` | Value-producing if |
| `match x { -1 => 0, _ => 1 }` | Negative literal and wildcard patterns |
| `x := 1` | Reject as a statement: missing semicolon |
| `x := if ready { 10 } else { 20 };` | Declaration with value-producing branches |
| `x := if ready { 10; } else { 20; };` | Parse; branches yield void, not integers |
| `if ready { run(); } else { wait(); }` | Standalone control flow |
| `while running { work() }` | Reject: missing call semicolon |
| `x := read()\n or return .Failed;` | One statement; newline is whitespace |
| `x := data\n |> parse;` | One pipeline statement |
| `return\n value;` | Return with operand |
| `amount: *u64 = &outer.inner.amount;` | Address of a nested record field |
| `amount.* += 21;` | Dereference assignment through `.*` |
| `values: [2]u64 = [10, 20];` | Fixed array type and array literal |
| `; x := 1;` | Top-level standalone terminator is ignored |
| `defer if ready { cleanup(); };` | Deferred if statement; the `defer` terminator is required |
| `extern read_text :: (path: string) -> !string;` | Extern declaration |
| `private helper :: () -> u64 { return 1; }` | Module-private procedure |
