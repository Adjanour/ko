
# Kō v0 Annotated Grammar

> **Current status:** Implemented. The tokenizer, parser, semantic checker, and
> interpreter cover the grammar below, and typed IR lowering covers most of it
> (see `LANGUAGE.md` §24 for the remaining IR gaps). This document explains the
> canonical grammar in `GRAMMAR.md`; the EBNF there is the normative listing.

Current declaration and control-flow direction:

```ko
name :: value;
name := value;
Person :: struct {}
Color :: enum {}
parse :: (text: []u8) -> Result {}
for item in items {}
for i in 0..items.len {}
if find_user(id) |user| {}
while iterator.next() |item| {}
```

`func`, `let`, `mut`, and `as` are ordinary identifiers, not keywords. Ranges
are half-open. Pattern bindings inside `match` capture directly; `|name|` is
optional conditional capture.

## Reading the notation

Before the language itself, remember what the ISO-style EBNF operators mean:

```ebnf
A = B ;
```

means:

> A is defined as B.

Alternatives are separated with `|`:

```ebnf
A = B | C ;
```

means:

> either A or B.

```ebnf
[ X ]
```

means:

> zero or one X.

```ebnf
{ X }
```

means:

> zero or more X.

Square brackets mean zero or one occurrence. Braces mean zero or more
occurrences. A comma means concatenation:

```ebnf
A = "if", [ expression ], { ",", expression } ;
```

means:

> an `if`, optionally followed by an expression, followed by zero or more
> comma-expression pairs.

Parentheses group grammar expressions:

```ebnf
A = ( B | C ), D ;
```

means:

> B or C followed by D.

Quoted values such as:

```ebnf
"::"
"{"
"=>"
```

are actual tokens appearing in source code.

Names such as:

```ebnf
IDENTIFIER
NUMBER
STRING
TERM
EOF
```

are tokens produced by the lexer.

---

# 1. Program structure

```ebnf
(* A source file is a sequence of declarations. *)

program = { declaration }, EOF ;


(* Top-level declarations are imports or uniformly named declarations. *)

declaration = import_decl | named_decl ;

named_decl =
    [ "private" | "test" ], IDENTIFIER, "::",
    ( struct_expr | enum_expr | procedure | expression, TERM ) ;
```

`TERM` means an explicit semicolon. Imports and named expression declarations consume one; procedure, struct and enum definitions are self-delimiting. Standalone semicolons between top-level declarations are ignored.

`private` limits a declaration to its own module, and `test` declares a test procedure; both are contextual identifiers recognized only here, never keywords. Host-implemented procedures use a separate form with an empty body marker:

```ebnf
extern_decl = "extern", IDENTIFIER, "::", signature, TERM ;
```

---

# 2. Imports and paths

```ebnf
import_decl = "import", path, TERM ;


(* A path represents a qualified name.

   Examples:

       io
       std.io
       std.mem.Allocator *)

path = IDENTIFIER, { ".", IDENTIFIER } ;
```

An earlier rule:

```ebnf
"import" IDENTIFIER ( ".", IDENTIFIER )*
```

worked.

The improvement is simply factoring the path out because paths now occur elsewhere:

```ko
import std.io;
```

```ko
mem.Allocator
```

Instead of teaching the grammar what a qualified name looks like multiple times, we define it once.

---

# 3. Directives

```ebnf
(* Directives attach metadata to struct/enum declarations or fields.

   Examples:

       #repr(C)
       #align(8)
       #something(foo, bar) *)

directive = "#", IDENTIFIER, [ "(", [ args ], ")" ] ;
```

An earlier rule was:

```ebnf
directive = "#", IDENTIFIER, [ "(", expression, ")" ] ;
```

That only allowed:

```ko
#foo(x)
```

but not:

```ko
#foo(x, y)
```

Since we already need an argument-list grammar for function calls, we reuse it.

This is an important grammar-design principle:

> If two syntactic constructs genuinely have the same shape, try to describe that shape once.

---

# 4. Structs

```ebnf
struct_expr = "struct", { directive }, "{", [ field_list ], "}" ;


field_list = field, { ",", field }, [ "," ] ;


(* Directives are permitted on individual fields as well. *)

field = { directive }, IDENTIFIER, ":", type ;
```

Example:

```ko
Header :: struct #repr(C) {
    version: u32,
    length: u64,
}
```

This:

```ebnf
field_list = field, { ",", field }, [ "," ] ;
```

is worth recognizing as a common grammar pattern.

It says:

1. require one field,
2. then allow as many `, field` pairs as necessary,
3. then permit one final trailing comma.

Thus all of these work:

```ko
A :: struct {
    x: u64
}
```

```ko
A :: struct {
    x: u64,
}
```

```ko
A :: struct {
    x: u64,
    y: u64,
}
```

---

# 5. Enums

```ebnf
enum_expr = "enum", { directive }, "{", [ variant_list ], "}" ;


variant_list = variant, { ",", variant }, [ "," ] ;


variant = IDENTIFIER, [ "(", field_list, ")" ] ;
```

Examples:

```ko
State :: enum {
    Ready,
    Failed,
}
```

and:

```ko
Row :: enum {
    Valid(id: u64, amount: f64),
    Incomplete(reason: []u8),
    Corrupt,
}
```

Notice something useful here:

```ebnf
variant = IDENTIFIER, [ "(", field_list, ")" ] ;
```

means the grammar doesn't need separate rules for:

```ko
Corrupt
```

and:

```ko
Valid(id: u64)
```

The payload is simply optional.

---

# 6. Types

This is one of the biggest changes from the earlier grammar.

```ebnf
(* Types are recursive.

   That recursion is what makes constructions such as:

       [][]u8
       ?[]u8
       !?[]u8

   possible. *)

type =
      "!", type
    | "?", type
    | "[", "]", type
    | "[", expression, "]", type
    | "*", type
    | "[", "*", "many", "]", type
    | path ;
```

The fourth alternative is a fixed-size array type such as `[16]u8`: the length
is a compile-time integer expression, and the length is part of the type's
identity, unlike a slice.

Read this carefully.

Suppose we encounter:

```ko
[][]u8
```

The parser sees:

```text
[]
```

and applies:

```ebnf
"[", "]", type
```

But that `type` can itself again be:

```ebnf
"[", "]", type
```

Eventually it reaches:

```text
u8
```

which satisfies:

```ebnf
path
```

So structurally:

```text
slice
  slice
    u8
```

That is what **recursive grammar** means in practice.

---

## Type examples

```ko
u64
```

```text
path
```

---

```ko
[]u8
```

```text
slice
└── u8
```

---

```ko
[][]u8
```

```text
slice
└── slice
    └── u8
```

---

```ko
?[]u8
```

```text
optional
└── slice
    └── u8
```

---

```ko
!?[]u8
```

```text
error
└── optional
    └── slice
        └── u8
```

---

```ko
*Stats
```

single-item pointer.

---

```ko
[*many]u8
```

many-item pointer.

```ko
[16]u8
```

fixed array of sixteen `u8` elements, stored inline.

The grammar only recognizes these forms.

Questions such as:

> Can `*T` be incremented?

or:

> Can `[*many]T` implicitly become `[]T`?

are **not grammar questions**.

Those belong to semantic/type checking.

---

# 7. Procedures

```ebnf
procedure = "(", [ param_list ], ")", [ "->", type ], block ;


param_list = param, { ",", param }, [ "," ] ;


param = IDENTIFIER, ":", type ;
```

Examples:

```ko
run :: () {
}
```

No explicit return type means `void`. After `::`, `()` or an opening
parenthesis followed by `IDENTIFIER :` identifies a procedure; other
parenthesized forms are expressions. Procedure bodies require explicit
`return` for non-void results.

```ko
parse :: (line: []u8) -> Row {
}
```

```ko
read :: () -> !?[]u8 {
}
```

```ko
tally :: (row: Row, stats: Stats) {
}
```

---

## Why `!` belongs to the return type

An earlier grammar had:

```ebnf
procedure = "(", [ param_list ], ")", [ "!", type ], block ;
```

That made `!` a special property of functions.

But after making types recursive:

```ebnf
type = "!", type | path ;
```

we no longer need that special case.

This:

```ko
read :: () -> ![]u8
```

is simply:

```text
function returning:

    ![]u8
```

And this:

```ko
read :: () -> !?[]u8
```

also works naturally.

This is a good example of grammar becoming **smaller by finding the right abstraction**.

---

# 8. Blocks

```ebnf
block = "{", { statement }, [ expression ], "}" ;
```

Ordinary statements require semicolons, but block-bodied control flow is self-delimiting.

```ko
{
    x := 10;
    y := 20;
}
```

A value-capable branch or recovery block can have a final expression without a semicolon. `{ 10 }` yields 10; `{ 10; }` discards it and yields void. Procedure and loop bodies accept statements only. See the canonical contract for the contextual classification of bare `if` and `match`.

---

# 9. Statements

```ebnf
statement = simple_statement, TERM | compound_statement ;

simple_statement = inferred_decl | typed_decl | assignment
    | defer_stmt | return_stmt | flow_stmt | expr_stmt ;

compound_statement = while_stmt | for_stmt | if_expr | match_expr ;
```

`if` and `match` are expressions that can also serve as self-delimiting compound statements.

Therefore:

```ko
x := if ready {
    10
} else {
    20
};
```

is legal.

Likewise:

```ko
result := match value {
    .Some(x) => x,
    .None    => 0,
};
```

The parser reuses the expression productions for these constructs in statement position.
An `if` used for a value requires an `else`; normally completing branches
must produce compatible values. These are semantic requirements.

---

# 10. Local bindings

```ebnf
inferred_decl = IDENTIFIER, ":=", expression ;

typed_decl = IDENTIFIER, ":", type, "=", expression ;
```

Examples:

```ko
x := 10;
```

```ko
x: u64 = 10;
```

```ko
x = 20;
```

This grammar also encodes one deliberate Kō property:

> There is no uninitialized local declaration.

There is no production for:

```ko
x: u64
```

because `=` and an expression are mandatory.

That is an example of a safety property partially enforced by syntax itself.

---

# 11. Assignment

```ebnf
assignment = postfix_expr, assign_op, expression ;


assign_op =
      "="
    | "+="
    | "-="
    | "*="
    | "/=" ;
```

Examples:

```ko
x = 10;
```

```ko
stats.valid += 1;
```

```ko
items[i] = value;
```

But there is an implementation subtlety here.

The parser should not decide this upfront by asking:

> Is the next thing an assignment or an expression?

Because both:

```ko
stats.valid
```

and:

```ko
stats.valid += 1;
```

begin identically.

Instead, parse the left-hand expression first.

If the next token is an assignment operator:

```text
=
+=
-=
*=
/=
```

then treat it as assignment.

Before constructing an assignment, require the parsed left side to have the
syntactic shape of `postfix_expr`. For example, `a + b = c` is rejected by
the parser. Later semantic analysis decides whether the left side is actually assignable.

For example:

```ko
foo() = 10;
```

may be syntactically parseable but semantically invalid.

This separation is important:

> Parsing asks, “What shape does this have?”

> Semantic analysis asks, “Does this shape make sense?”

---

# 12. Defer

```ebnf
defer_stmt = "defer", expression ;
```

Example:

```ko
defer file.close();
```

The deferred expression runs when execution leaves the enclosing block —
including through `return`, `break`, or `continue` — in reverse registration
order, and it is evaluated (not captured) at exit. The expression may be a
statement-form `if` or `match`; like other simple statements, a `defer`
requires its terminating semicolon. Because a deferred expression runs during
unwinding, the checker rejects `return`, `break`, `continue`, and `try`
inside it. Deferred expressions lower into IR on every block exit; a `try`
failure propagating past one has no IR failure edge yet (see `LANGUAGE.md` §24).

I would keep this narrower than:

```ebnf
"defer", statement
```

for the initial compiler.

Otherwise the grammar permits strange things like:

```ko
defer return x
```

or:

```ko
defer break
```

If Kō later wants:

```ko
defer {
    cleanup_a();
    cleanup_b();
}
```

we can deliberately extend this to:

```ebnf
defer_stmt = "defer", ( expression | block ) ;
```

rather than accidentally allowing every statement.

---

# 13. Return and loop flow

```ebnf
return_stmt = "return", [ expression ] ;


flow_stmt =
      "break"
    | "continue" ;
```

Examples:

```ko
return;
```

```ko
return value;
```

```ko
break;
```

```ko
continue;
```

Newlines are whitespace. `return` followed by a newline and `value;` is equivalent to `return value;`. Use `return;` to return without a value.

---

# 14. Captures

```ebnf
capture = "|", IDENTIFIER, "|" ;
```

Example:

```ko
while reader.next() |item| {
}
```

The grammar only tells us:

> a `|name|` capture may appear here.

What that capture *means* depends upon the expression's type.

That meaning belongs later in semantic analysis.

---

# 15. While

```ebnf
while_stmt = "while", expression, [ capture ], block ;
```

Examples:

```ko
while running {
    work();
}
```

and:

```ko
while reader.next() |line| {
    process(line);
}
```

and with a capture:

```ko
while reader.read_line() |line| {
    process(line);
}
```

Notice the composition:

```text
while
    read_line()
    |line|
{
}
```

Without a capture the condition must be boolean. With a capture it must
produce `?T`; the captured name has type `T` inside the body.

---

# 16. For loops

```ebnf
for_stmt = "for", for_pattern, "in", expression, block ;

for_pattern = IDENTIFIER, { ",", IDENTIFIER } ;
```

```ko
for item in items {
    process(item);
}

for i in 0..items.len {
    process(items[i]);
}
```

The range is half-open: the start is included and the end is excluded. Array
and slice loops may take a second binding for the index, element first:
`for item, index in items { … }` binds `item` to the element and `index`
(`u64`) to its position. Range loops always take exactly one binding.

---

# 17. If expressions

```ebnf
if_expr =
    "if", expression, [ capture ], block,
    [ "else", ( if_expr | block ) ] ;
```

Basic:

```ko
if ready {
    run();
}
```

With else:

```ko
if ready {
    run();
} else {
    wait();
}
```

Else-if:

```ko
if x < 0 {
    negative();
} else if x == 0 {
    zero();
} else {
    positive();
}
```

No special `"else if"` token is needed.

The grammar says:

```text
else

followed by either:

    another if expression

or:

    a block
```

So `else if` emerges naturally.

Conditional capture uses the same optional-payload rule as `while`:

```ko
if find_user(id) |user| {
    greet(user);
} else {
    report_missing_user();
}
```

---

# 18. Match expressions

```ebnf
match_expr =
    "match", expression, "{",
    [ match_arm, { ",", match_arm }, [ "," ] ],
    "}" ;


match_arm =
    pattern, [ "if", expression ], "=>",
    ( block | expression ) ;
```

Simple:

```ko
match state {
    .Ready  => run(),
    .Failed => stop(),
}
```

Block body:

```ko
match state {
    .Ready => {
        prepare();
        run();
    },

    .Failed => stop(),
}
```

Guard:

```ko
match row {
    .Valid(id, amount) if amount > 1000 => review(id),
    .Valid(id, _)                        => accept(id),
    .Corrupt                             => reject(),
}
```

Whether all variants have been handled is **not** a parser problem.

The parser merely records the arms.

The type checker / exhaustiveness checker later determines whether the match is complete.

---

# 19. Patterns

```ebnf
pattern =
      "_"
    | literal
    | "-", NUMBER
    | binding_name
    | variant_pattern ;

(* binding_name excludes the contextual wildcard `_`. *)
binding_name = IDENTIFIER ;


variant_pattern = ".", IDENTIFIER,
    [ "(", [ pattern_list ], ")" ] ;


pattern_list = pattern, { ",", pattern }, [ "," ] ;
```

This is significantly stronger than the earlier grammar:

```ebnf
pattern = [ "." ], IDENTIFIER ;
```

That earlier grammar made:

```ko
Corrupt
```

ambiguous.

Was it:

> bind whatever value exists here to a variable named `Corrupt`

or:

> match the enum variant `Corrupt`?

Now the syntax answers that immediately.

Binding:

```ko
x
```

Variant:

```ko
.Corrupt
```

Binding fields:

```ko
.Valid(id, amount)
```

Ignore something:

```ko
.Valid(id, _)
```

Nested patterns become possible because the payload contains **patterns**, not merely identifiers:

```ko
.Outer(.Inner(x))
```

That is why:

```ebnf
pattern_list = pattern, { ",", pattern }, [ "," ] ;
```

is preferable to the earlier form:

```ebnf
IDENTIFIER ( "," IDENTIFIER )*
```

---

# 20. Expressions: the important conceptual change

An earlier grammar said:

```ebnf
expression = [ prefix_op ], primary_expr ;
               ( infix_op expression )*
```

This was a very good first approximation.

But it has a fundamental problem.

Consider:

```ko
a - b - c
```

That recursive structure tends toward:

```text
a - (b - c)
```

while normal subtraction means:

```text
(a - b) - c
```

And:

```ko
a + b * c
```

needs `*` to bind more tightly than `+`.

Trying to encode all of that directly into one EBNF production becomes unpleasant.

So Kō uses a **Pratt parser** for expression precedence.

The grammar therefore describes expression *categories*, while a precedence table controls their binding.

---

# 21. Expression layers

Conceptually:

```ebnf
expression = recovery_expr ;


recovery_expr = pipe_expr, [ "or", fallback ] ;


pipe_expr = range_expr, { "|>", pipe_target } ;

range_expr = binary_expr, [ "..", binary_expr ] ;


(* `binary_expr` is handled by the Pratt engine.
   This production is conceptual; binary parsing uses the Pratt engine. *)

binary_expr = unary_expr, { binary_op, unary_expr } ;


unary_expr = { unary_op }, postfix_expr ;


postfix_expr = primary_expr, { postfix_part } ;


postfix_part =
      ".", IDENTIFIER
    | ".", "*"
    | "(", [ args ], ")"
    | "[", expression, "]" ;
```

Think of these as progressively building an expression outward.

---

# 22. Primary expressions

A primary expression is a base form to which postfix operations can attach.

```ebnf
primary_expr =
      IDENTIFIER
    | literal
    | "(", expression, ")"
    | enum_literal
    | struct_literal
    | array_literal
    | if_expr
    | match_expr ;
```

`array_literal = "[", [ args ], "]"` constructs a fixed array inline, as in
`values: [2]u64 = [10, 20];` — but only in a context that expects an array
type; the expected type is a semantic requirement, not a grammar one.

Examples:

```ko
x
```

```ko
42
```

```ko
"hello"
```

```ko
(x + y)
```

```ko
.Valid(10)
```

```ko
if condition { a } else { b }
```

```ko
match value { ... }
```

A primary is:

> something that can stand on its own before operators start attaching to it.

---

# 23. Postfix expressions

```ebnf
postfix_expr = primary_expr, { postfix_part } ;


postfix_part =
      ".", IDENTIFIER
    | ".", "*"
    | "(", [ args ], ")"
    | "[", expression, "]" ;
```

This rule solves several problems that the earlier grammar could not handle.

Start with:

```ko
parts
```

Then attach:

```text
.len
```

giving:

```ko
parts.len
```

Start with:

```ko
parts
```

attach:

```text
[0]
```

giving:

```ko
parts[0]
```

Start with:

```ko
foo
```

attach:

```text
()
```

then:

```text
.bar
```

then:

```text
(10)
```

then:

```text
[0]
```

producing:

```ko
foo().bar(10)[0]
```

All from:

```ebnf
primary_expr postfix_part*
```

This is an extremely useful parser pattern.

---

# 24. Function arguments

```ebnf
args = expression, { ",", expression }, [ "," ] ;
```

Examples:

```ko
foo(x)
```

```ko
foo(x, y)
```

```ko
foo(
    x,
    y,
)
```

The call itself comes from the postfix grammar:

```ebnf
"(" args? ")"
```

So:

```ko
foo()
```

contains no args.

---

# 25. Enum literals

```ebnf
enum_literal = ".", IDENTIFIER ;
```

Examples:

```ko
.Corrupt
```

```ko
.Valid(id, amount)
```

The variant name is the primary; `(id, amount)` is parsed by the ordinary
postfix call rule. This avoids two competing parse trees. Semantic analysis
recognizes the call as enum construction.

Notice the symmetry:

Pattern:

```ko
.Valid(id, amount)
```

Expression:

```ko
.Valid(id, amount)
```

They look the same in source, but occur in different parser contexts.

That is perfectly okay.

The parser already knows whether it is currently parsing a:

```text
pattern
```

or an:

```text
expression
```

---

# 26. Struct literals

```ebnf
struct_literal = path, "{", [ struct_initializer_list ], "}" ;


struct_initializer_list =
    struct_initializer, { ",", struct_initializer }, [ "," ] ;


struct_initializer = IDENTIFIER, ":", expression ;
```

Example:

```ko
Stats {
    valid: 0,
    review: 0,
    corrupt: 0,
    total: 0.0,
}
```

There is an intentional parser restriction here.

This:

```ko
if x == Point { x: 1 } {
}
```

is potentially difficult to distinguish visually and syntactically from the block beginning after an `if`.

For v0, an unparenthesized struct literal is therefore forbidden at the outer expression level of `if`/`while` conditions, `for`
iterables, and `match` scrutinees. Parentheses, call arguments, and indices
restore ordinary expression parsing. The restriction propagates through
operators at the header level.

Write:

```ko
if (x == Point { x: 1 }) {
}
```

The canonical grammar explicitly documents these contextual restrictions
as normative rules outside its EBNF.

The parser can carry a context flag such as:

```text
allow_struct_literal
```

while parsing certain expressions.

This is similar to an important general lesson:

> Not every syntactic restriction needs to make the formal grammar grotesque.

Some are cleaner as parser-context rules.

---

# 27. Literals

```ebnf
literal =
      NUMBER
    | STRING
    | CHAR
    | "true"
    | "false" ;
```

The lexer determines whether source text such as:

```text
123
```

is a `NUMBER`.

The parser should not care whether it was:

```ko
123
0xff
0b1010
1_000
```

Those are all lexical representations of the same token class. The parser sees
`NUMBER`; later semantic analysis determines whether the value is integral or
floating-point and chooses its concrete type from context.

---

# 28. Unary expressions

```ebnf
unary_expr = { unary_op }, postfix_expr ;


unary_op =
      "!"
    | "-"
    | "&"
    | "try" ;
```

Examples:

```ko
!ready
```

```ko
-value
```

```ko
try read()
```

```ko
!-value
```

```ko
&count
```

```ko
&outer.inner.amount
```

The parser can conceptually build:

```text
Not(
    Negate(
        value
    )
)
```

Pointer operations have their own deliberate syntax, distinct from the type
grammar's `*T` and `[*many]T`:

- **Address-of** is the prefix operator `&place`, in the same unary family as
  `!` and `-`. Which places may be addressed — a mutable local, a field chain
  rooted in one (`&outer.inner.amount`), or an indexed element — is a semantic
  rule, as is the lifetime rule that activation references must not escape
  their procedure (`LANGUAGE.md` §19).
- **Dereference** is the postfix operator `p.*`, parsed with the other postfix
  parts, not a prefix `*p`. `p.*` reads the pointed-to object, and `p.* = v`
  writes it. There is deliberately no prefix dereference and no pointer
  arithmetic; multiplying an index by a stride happens implicitly in indexing.

---

# 29. Binary operators

```ebnf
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
```

But again:

> Binary parsing should use the Pratt binding-power table rather than follow this EBNF recursively.

Use Pratt binding powers.

---

# 30. Pratt precedence

The canonical binding powers, from lowest to highest, are:

```text
10   ||
20   &&
30   == !=
40   < > <= >=
50   + -
60   * / %
```

Prefix operators use binding power `70`:

```text
! - & try
```

binds tighter than binary operators.

Postfix operators use binding power `80`:

```text
.x    .*
(...)
[...]
```

binds tighter still.

So:

```ko
try foo().items[i] * 2 + 1
```

groups approximately as:

```text
(
    (
        try (
            foo()
                .items
                [i]
        )
        * 2
    )
    + 1
)
```

---

# 31. Pipeline expressions

```ebnf
pipe_expr = range_expr, { "|>", pipe_target } ;


pipe_target = postfix_expr ;
```

Examples:

```ko
line |> parse_row
```

means conceptually:

```ko
parse_row(line)
```

and:

```ko
line |> parse_row |> route
```

means:

```ko
route(parse_row(line))
```

A target may itself contain call arguments:

```ko
value |> process(config)
```

which becomes conceptually:

```ko
process(value, config)
```

The pipeline sits below range expressions, which sit below ordinary arithmetic
and boolean operators in precedence.

So:

```ko
x + 1 |> f
```

means:

```ko
f(x + 1)
```

not:

```ko
x + f(1)
```

---

# 32. Local error recovery

```ebnf
recovery_expr = pipe_expr, [ "or", fallback ] ;


fallback =
      return_fallback
    | flow_fallback
    | block
    | pipe_expr ;


return_fallback = "return", [ expression ] ;


flow_fallback =
      "break"
    | "continue" ;
```

Example:

```ko
id :=
    u64.parse(text)
    or return .Incomplete("bad id");
```

Why not write:

```ebnf
fallback = expression ;
```

and leave it there?

Because `expression` itself contains:

```text
... or fallback
```

That makes the recursive relationship less constrained and makes implementation harder to reason about.

Instead, the fallback expression drops back to `pipe_expr`.

That gives `or` a clear low precedence. An ordinary unparenthesized chain
`a or b or c` is rejected; use explicit grouping if needed.

For example:

```ko
a + b or fallback
```

means:

```text
(a + b) or fallback
```

---

# 33. Expression statements

Finally:

```ebnf
expr_stmt = expression ;
```

That permits:

```ko
foo();
```

```ko
line |> process;
```

or other expressions to appear for their effects.

Semantic analysis may later reject expressions that make no sense as discarded values if Kō chooses to enforce such a rule.

---

# 34. Complete grammar

The complete ISO-style EBNF grammar is maintained in the canonical
[GRAMMAR.md](GRAMMAR.md). This annotated document explains the grammar
section by section, so the complete production listing is not duplicated here.

# 35. Pratt binding powers

The parser uses this table rather than trying to encode precedence through
recursive EBNF. These are the same binding powers specified in `GRAMMAR.md`:

| Binding power | Operators | Fixity | Associativity |
|-------------:|-----------|--------|---------------|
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
p)`. There are currently no right-associative binary operators.

Pipeline sits outside the normal binary Pratt table:

```text
binary expression
        ↓
range
        ↓
pipeline
        ↓
or recovery
```

So the rough precedence hierarchy is:

```text
or                       weakest
|
|>
|
..
|
||
|
&&
|
== !=
|
< > <= >=
|
+ -
|
* / %
|
! - & try
|
.x  .*  (...)  [...]         strongest
```

---

# 36. How the grammar evolved

The earlier grammar was a valid initial model. Its evolution reflects the
language features and implementation constraints added over time:

```text
Original
    ↓
Can describe simple programs

Add recursive types
    ↓
Can represent real Kō types

Add postfix expressions
    ↓
Can represent real program expressions

Introduce Pratt parsing
    ↓
Correct precedence and associativity

Separate patterns from expressions
    ↓
Matching becomes unambiguous

Make if/match expressions
    ↓
Control flow composes with expressions

Require explicit TERM
    ↓
Newlines become whitespace

Add explicit mutation/assignment
    ↓
Grammar matches actual programs
```

In Kō, the initial grammar identified the main syntactic categories:

```text
function
struct
statement
expression
```

Examples and implementation constraints then exposed the structure required
inside those categories.

---

# 37. Implementation invariants and design principles

### 1. Grammar recursion models recursive syntax

```ebnf
type = "?", type | path ;
```

is why:

```ko
???u64
```

could theoretically parse.

The grammar itself recursively constructs the syntax tree.

---

### 2. Postfix parsing is repeated extension

For:

```ko
foo().bar[0]
```

no separate rules are needed for:

```text
function_call
method_call
index_method_call
function_index_method_call
...
```

The parser starts with:

```text
foo
```

and repeatedly attach postfix operations.

This is one of the most important simplifications in the grammar.

---

### 3. Parsing and semantic validity are different

The parser may successfully understand:

```ko
5 = x;
```

as assignment-shaped syntax.

Semantic analysis then says:

> integer literal `5` is not assignable.

Grammar productions should not encode the entire type system.

---

### 4. Pratt parsing is part of the parser, not really the EBNF

The EBNF specifies:

```text
these operators exist here
```

The Pratt parser specifies:

```text
how strongly they bind
```

That distinction is reflected in the `parseExpression(min_bp)` implementation.

---

### 5. The AST should reflect meaning, not punctuation

For:

```ko
foo.bar[0]
```

the AST does not need nodes for:

```text
.
[
]
```

Those tokens told the parser how to construct:

```text
Index(
    Field(
        Identifier("foo"),
        "bar"
    ),
    Integer(0)
)
```

The **source syntax disappears into structure**.

That is ultimately what the parser is doing:

```text
tokens
   ↓
recognize grammatical relationships
   ↓
AST
```

The grammar is the contract in between.

---

# 38. Normative implementation contract

The following rules are shared with the canonical grammar. They resolve
contextual decisions that cannot be read from isolated productions alone.

The EBNF and the following contextual rules jointly define the planned syntax.
They are requirements for the tokenizer/parser, not claims about the current implementation.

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
Pointer operation syntax is deferred. Ordinary `a or b or c` and `a..b..c`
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
