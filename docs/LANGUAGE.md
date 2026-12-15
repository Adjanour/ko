
# Kō v0 Frontend Language Contract

**Status:** The tokenizer, parser, file-based imports, semantic checker, and interpreter support the subset described here. Compile-time evaluation, generated declarations, target layout, and reflection are available through the prototype build interface. Typed IR covers a subset of checked programs. Native code generation is pending.
**Scope:** Kō v0 syntax and its semantic and runtime contracts


Syntax changes should remain deliberate and justified by an implementation or language-design problem. Where a construct is parsed but its runtime behavior is not implemented, the relevant section records that boundary.

---

## 1. Lexical classes

### Keywords

```text
import
struct
enum
defer
return
break
continue
if
else
while
for
in
match
try
or
true
false
```

`many` is a contextual word in the many-item pointer form, not a global
keyword:

```ko
[*many]T
```

### Unreserved words

```text
func
let
mut
as
many
pub
const
union
```

These are ordinary identifiers. Kō does not reserve words solely for possible
future features.

### Predeclared identifiers

These are **not keywords**:

```text
u8 u16 u32 u64
i8 i16 i32 i64
f32 f64
bool string void type
none fail
```

The scalar names refer to builtin types. `void` denotes an omitted result and `type` denotes a compile-time type value. `none` and `fail(message)` construct absent and failed values in the contexts described in `15. These spellings are contextual identifiers rather than reserved keywords.

### Identifiers

```ebnf
IDENT ::= [A-Za-z_][A-Za-z0-9_]*
```

A lone `_` is tokenized separately as `UNDERSCORE`.

### Literals

```text
NUMBER
STRING
CHAR
```

The tokenizer emits one `NUMBER` token class for decimal, hexadecimal, binary,
fractional, and exponent forms. It does not decide whether a number is an
integer or floating-point value, nor does it choose a concrete type. Those are
later semantic decisions.

Numeric separators (`_`) must occur between digits. A base prefix or exponent
must be followed by at least one digit. Like Zig, the tokenizer preserves a
broad number-like span as `NUMBER`; the parser or literal-decoding stage
validates these spelling rules and reports malformed numbers.

A character literal denotes one Unicode scalar value. Its code point is an
untyped integer constant, so `'A'` fits in a `u8` and `'λ'` fits in a `u32`.
Character escapes include `'\n'`, `'\x2a'`, and `'\u{3bb}'`.

Examples:

```ko
123
0xFF
0b1010
1_000

1.5
2e10

"hello\n"

'x'
```

### Operators

```text
+  -  *  /  %
== != < > <= >=
&& || ! |
= += -= *= /=
|>
->
```

### Punctuation

```text
( ) { } [ ]
, : :: := ; . .. ..=
#
=>
?
```

`..` is the half-open range operator and `..=` its inclusive-end form.
Declaration syntax uses `::` for named constants,
types, and procedures, and `:=` for inferred local variables.

### Trivia

Whitespace and comments are discarded by the lexer. An initial UTF-8 byte order mark is skipped.

```ko
// line comment

/* block comment */

/* outer /* nested */ outer */
```

Block comments nest. An unterminated block comment is invalid.

### Lexer policy

The lexer uses **maximal munch**.

Examples:

```text
=> before =
>= before >
!= before !
|| before |
|> before |
```

---

## 2. Statement termination

Newlines are whitespace. A semicolon terminates an import, a named constant
initializer, a local declaration, an assignment, a deferred expression, a
return, a loop transfer, or an expression statement.

```ebnf
TERM ::= ";"
```

The top-level parser ignores standalone semicolons. A procedure, struct, or
enum declaration ends at its closing brace. A value-producing block can end
with an expression whose value becomes the block's result. This tail
expression ends at the closing brace.

---

## 3. Types

```ebnf
type ::=
      "!" type
    | "?" type
    | "[" "]" type
    | "[" expression "]" type
    | "*" type
    | "[" "*" "many" "]" type
    | path
    | path "(" args? ")"
```

Examples:

```ko
u64
math.Point

[]u8
[][]u8
[16]u8

?[]u8
!?[]u8

*Stats
[*many]u8
PairOf(u64)
```

The call form evaluates a type-producing procedure at compile time. The
prototype supports an entire computed annotation in a local, procedure
parameter, procedure return, or record field. Written optional and fallible
forms compose as described below, subject to the checker's supported type
combinations.

An array length is a compile-time integer from zero through the maximum `u32`.
The expression can refer to module-scope constants. A bare length literal uses
decimal notation, with an underscore allowed between adjacent digits.

### Type meanings

```ko
*T
```

Pointer to one object.

Pointer arithmetic is not permitted.

```ko
[]T
```

Slice containing a reference to contiguous elements together with a known length.

```ko
[N]T
```

Fixed-size array of `N` elements stored inline. The length is part of the type.

```ko
[*many]T
```

Many-item pointer.

The value carries no length. Indexing relies on validity guarantees supplied externally. General pointer arithmetic is outside the supported subset.

This form is intentionally more verbose than ordinary pointers because it represents a loss of bounds information.

```ko
?T
```

Optional value.

```ko
!T
```

Fallible value.

Types compose recursively:

```ko
!?[]u8
```

means a fallible optional slice.

---

## 4. Top-level declarations

```ebnf
program       ::= ( declaration | TERM )* EOF

declaration   ::=
      import_decl
    | named_decl

import_decl   ::= "import" path TERM

path          ::= IDENT ( "." IDENT )*

named_decl    ::= ( "private" | "test" )? IDENT "::"
                  ( struct_expr | enum_expr | procedure | expression TERM )
                | "extern" IDENT "::" signature TERM
```

### Imports and file scope

```ko
import lib.math;

main :: () -> u64 {
    return math.double(21);
}
```

The directory containing the entry file is the import root. A dotted path
maps to one file with a `.ko` extension, so `lib.math` resolves to
`lib/math.ko` relative to that root. The last path segment is the local
qualifier. An import makes the target file's top-level declarations available
through that qualifier. It does not inject names into the importing scope or
re-export the target's imports. Top-level declarations are visible to direct
importers unless prefixed by `private`. Private declarations are visible
throughout their own module, including its generated files. `private` remains
an ordinary identifier outside that declaration position.

Unqualified top-level names resolve in their own file. A lexical value with
the same name as an import qualifier takes precedence in expressions.
Qualified procedure calls, constants, type annotations, and record literals
use `module.member`. Duplicate import qualifiers in one file are errors.
Canonical file paths identify modules, so a shared dependency is loaded once.
A cycle reports the closing import and the chain of files in the cycle.

The file-based run, check, IR, and two-input build commands load imports.
`ko check main.ko` checks the entire graph and reports diagnostics without
executing `main`. The AST command prints one file's syntax. The legacy
three-input build command still accepts separate declarations and runtime
files as one module.

A compilation can bind a dependency name to an explicit entry file.
For example, `--dep data=lib/data.ko` makes `import data;` load `lib/data.ko`
and `import data.decimal;` load `lib/decimal.ko`. A dependency's ordinary
relative imports resolve from its entry file's directory. A canonical file
cannot enter the same compilation through two incompatible roots.

A project can also declare its normal dependencies in a `ko.deps` file beside
the entry file, one `name=path` binding per line (`#` comments and blank lines
are ignored; paths are relative to the entry file's directory). The run, test,
check, IR, and graph build commands discover it automatically, and an explicit
`--dep` binding overrides a manifest entry with the same name. This is the
ordinary workflow for multi-file projects; `--dep` remains for ad-hoc roots.

There is deliberately **no package manager**: no registry, no downloading, no
version resolution, no lockfile generation. A dependency is a directory of
source files the programmer copied (vendored) into the project and bound by
path in `ko.deps`; updating it means updating those files deliberately.
Automating transitive dependency resolution automates dependency hell, and a
dependency is a liability the depending programmer owns. The counterweight is
a standard library shipped with the compiler (`std.*`, embedded in the
compiler binary and resolved automatically — `import std.mem;` needs no
binding; an explicit `std` dependency root, when declared, overrides the
embedded copy; see §20), so most programs need no third-party code at all.

### Access and tests

Odin's public-by-default packages inspired Kō's access policy. Kō uses the
contextual prefix `private`. There is no `pub` modifier. Exposed declarations
stay concise, and authors mark implementation details explicitly to keep
them out of importers' scopes.

`test name :: () -> bool { ... }` declares a private, zero-argument test.
Tests may also return `!bool` to report a failure message. `ko test main.ko`
checks the graph and runs its tests, including those in imported libraries,
without invoking `main`. A test passes when it returns `true`.

---

## 5. Directives

```ebnf
directive ::= "#" IDENT ( "(" args ")" )?
```

Directives are recognized after a struct or enum keyword and before a struct
field. Layout directives such as `repr(C)` have no implemented meaning yet.

Example:

```ko
Header :: struct #repr(C) {
    kind: u8,
}
```

---

## 6. Structs and enums

```ebnf
struct_expr ::= "struct" directive* "{" field_list? "}"

field_list ::= field ( "," field )* ","?

field ::= directive* IDENT ":" type
```

Example:

```ko
Stats :: struct {
    valid: u64,
    corrupt: u64,
    total: f64,
}
```

Enums:

```ebnf
enum_expr ::= "enum" directive* "{" variant_list? "}"

variant_list ::= variant ( "," variant )* ","?

variant ::= IDENT ( "(" param_list ")" )?
```

Example:

```ko
Row :: enum {
    Valid(id: u64, amount: f64),
    Incomplete(reason: []u8),
    Corrupt,
}
```

---

## 7. Procedures

```ebnf
procedure ::= signature block

signature ::= "(" param_list? ")" ( "->" type )?

param_list ::= param ( "," param )* ","?

param ::= IDENT ":" type
```

If the return type is omitted, it is `void`.
The current grammar has one return type and one return expression. Procedures do not yet return tuples or multiple independent values. Use a named struct when a procedure needs to return related values together.

An `extern` declaration supplies a signature for a runtime host function.
The host resolves it by name. The command-line interpreter provides
`read_text(path: string) -> !string` for reading file bytes. Extern declarations
cannot run during constant evaluation. Pass string arguments to the entry
procedure after `--`, as in `ko main.ko -- input.txt`.

Examples:

```ko
reset :: (s: Stats) {
    ...
}

parse :: (line: []u8) -> Row {
    ...
}

read :: () -> !?[]u8 {
    ...
}
```

---

## 8. Blocks and statements

```ebnf
block ::= "{" statement* "}"

value_block ::= "{" statement* expression? "}"

statement ::=
      inferred_decl
    | typed_decl
    | assign_stmt
    | defer_stmt
    | return_stmt
    | flow_stmt
    | while_stmt
    | for_stmt
    | block_stmt
    | expr_stmt

block_stmt ::= block ";"?

inferred_decl ::= IDENT ":=" expression TERM

typed_decl ::= IDENT ":" type "=" expression TERM

assign_stmt ::= postfix assign_op expression TERM

assign_op ::= "=" | "+=" | "-=" | "*=" | "/="

defer_stmt ::= "defer" expression TERM

return_stmt ::= "return" expression? TERM

flow_stmt ::= ( "continue" | "break" ) TERM

expr_stmt ::= expression TERM | if_expr | match_expr
```

Examples:

```ko
count := 0;

total: u64 = 0;

GLOB_DATA :: "sleep";

parse_row :: (line: []u8) -> Row {
    return .Corrupt;
}

count += 1;

defer file.close();

return value;
```

Variables must be initialized when declared.

A bare block statement (`{ ... }`, optionally terminated by `;`)
introduces a nested scope: names declared inside are not visible after
it, and `defer`s registered inside run when the block exits (including
via `return`/`break`/`continue`). A block can also appear as an
expression (`return { x := 3; x + 4 };`): its value is the tail
expression, or unit when it falls through without one.

`::` is the named-declaration form for constants, types, and procedures.
`:=` declares a mutable local with an inferred type. `name: Type = value`
declares a mutable local with an explicit type.

This declaration direction follows the syntax documented by [Odin's declaration
syntax](https://odin-lang.org/news/declaration-syntax/) and the Jai examples in
the [Jai Primer](https://github.com/BSVino/JaiPrimer/blob/master/JaiPrimer.md).

---

## 9. Mutation

Local variables are mutable by default:

```ko
x := value;
x = next_value;
```

Named declarations created with `::` are constants and cannot be reassigned.

A deferred expression runs when execution leaves its enclosing block,
including through `return`, `break`, or `continue`. A block runs its registered
expressions in reverse order. Each expression is evaluated at exit.

---

## 10. Control flow

### While

```ebnf
capture ::= "|" IDENT "|"

while_stmt ::= "while" expression capture? block
```

Example:

```ko
while reader.read_line() |line| {
    process(line);
}
```

When the expression produces `?T`, capture unwraps the present value.

The loop terminates when the optional is empty.

---

### If

`if` is an expression.

```ebnf
if_expr ::=
    "if" expression capture? value_block
    ( "else" ( if_expr | value_block ) )?
```

Examples:

```ko
if ready {
    run();
}
```

and:

```ko
if find_user(id) |user| {
    use(user);
} else {
    fallback();
}
```

Without a capture, the condition must be boolean. With a capture, the
condition must produce `?T`; the binding has type `T` and exists only in the
successful block. Error values are handled by `try` or `or`, not by conditional
capture.

A discard capture, `|_|`, tests presence without binding a value:

```ko
if maybe_ready |_| {
    prepare();
}
```

Idioms that cover the common shapes captures don't:

- **Value after the branch:** hoist a default and assign inside —
  `result := fallback; if opt |v| { result = v; }`
- **Guard/exit chains** (instead of nesting captures): in a procedure
  that can return, `v := opt or return default;` unwraps in one line.
- **Destructuring:** use `match` when you need payload fields bound
  separately; capture binds the whole `T`.

An `if` used as a value requires an `else` branch. A branch that reaches the
end must yield a compatible value. A branch that returns from the procedure
can omit a tail value.

---

### For

```ebnf
for_stmt ::= "for" for_pattern "in" expression block

for_pattern ::= IDENT ( "," IDENT )*
```

```ko
for item in items {
    process(item);
}

for i in 0..items.len {
    process(items[i]);
}
```

`a..b` is a half-open range: it contains `a` and excludes `b`.
`a..=b` is the inclusive form: it contains both `a` and `b` (the exclusive
limit used internally is `b + 1`, so an inclusive bound of the type's
maximum is a degenerate edge). The same two forms apply to slicing
(`s[1..=3]`). A range loop takes one binding, the current integer. Array and slice loops
take one binding (the current element), or two: `for element, index in items`
binds the element first and its `u64` index second. There is no index-first
form and no two-binding range form; use a separate counter if you need one.

---

### Match

```ebnf
match_expr ::=
    "match" expression "{"
        ( match_arm ( "," match_arm )* ","? )?
    "}"

match_arm ::=
    pattern
    ( "if" expression )?
    "=>"
    ( value_block | expression )
```

Example:

```ko
match row {
    .Valid(id, amount) => process(id, amount),
    .Incomplete(why)   => review(why),
    .Corrupt           => {},
}
```

The checker supports matches over closed enums and integers and requires
them to be exhaustive. Guards constrain when an arm matches, so a guarded
arm alone does not cover its pattern.

Integer matches use literal and range patterns (see Patterns below);
exhaustiveness over integers requires a `_` arm unless every value is
enumerated. There is no separate `switch` statement: `match` in statement
position (block arms) covers that role, and range patterns cover
threshold dispatch that would otherwise need `else if` chains.

---

## 11. Patterns

```ebnf
pattern ::=
      "_"
    | literal
    | "-" NUMBER
    | range_literal ( ".." | "..=" ) range_literal
    | IDENT
    | "." IDENT ( "(" pattern_list? ")" )?

range_literal ::= NUMBER | CHAR | "-" NUMBER

pattern_list ::= pattern ( "," pattern )* ","?
```

A bare identifier is a binding:

```ko
value
```

An enum variant requires a leading dot:

```ko
.Valid
.Valid(id, amount)
```

This avoids ambiguity between bindings and variant names.

A range pattern matches integers `low <= value < high` (same exclusive-end
semantics as range expressions). The inclusive form `low..=high` matches
`low <= value <= high`. Bounds are integer or character literals and must
satisfy `low < high` (or `low <= high` for the inclusive form); an
exclusive `high` may be exactly the type maximum plus one (the
full-range sentinel, e.g. `0..18446744073709551616` for `u64`), while an
inclusive `high` must fit the scrutinee type. Interval coverage from
literal and range rows can make an integer match exhaustive without a
`_` arm. Range patterns work at the top level of an
integer match and nested as enum payload patterns:

```ko
match score {
    90..101 => "A",
    80..90 => "B",
    _ => "F",
}

match c {
    '0'..'9' => digit(c),
    'a'..'z' => lower(c),
    _ => other(c),
}
```

---

## 12. Expressions

```ebnf
expression ::= pipe ( "or" fallback )?

fallback ::= "return" expression? | "continue" | "break" | value_block | pipe

pipe ::= range ( "|>" pipe_target )*

range ::= binary ( ( ".." | "..=" ) binary )?

pipe_target ::= postfix

binary ::= unary ( bin_op unary )*

unary ::= ( "!" | "-" | "&" | "try" )* postfix

postfix ::=
    primary
    (
        "." IDENT
      | "." "*"
      | "(" args? ")"
      | "[" expression "]"
    )*

primary ::=
      IDENT
    | literal
    | "(" expression ")"
    | enum_lit
    | struct_lit
    | array_lit
    | if_expr
    | match_expr

enum_lit ::= "." IDENT
array_lit ::= "[" args? "]"

args ::= expression ( "," expression )* ","?

literal ::= NUMBER | STRING | CHAR | "true" | "false"
```

A pipeline supplies its left-hand value as the target call's first argument.
`value |> f(other)` calls `f(value, other)`, and `value |> f` calls `f(value)`.
The input is evaluated once before the explicit arguments.

A variant with payload is a call on an enum literal, such as `.Valid(id, amount)`.
An expected enum type supplies the variant's type. Condition and iterable
headers reserve an unparenthesized `{` for the following block. Parentheses
allow a struct literal inside those expressions.

---

## 13. Operator precedence

From lowest to highest:

| Level | Operators | Associativity |
| --- | --- | --- |
| Recovery | `or` | One per unparenthesized expression |
| Pipeline | `\|>` | Left |
| Range | `..` `..=` | One per unparenthesized range expression |
| Boolean OR | `\|\|` | Left |
| Boolean AND | `&&` | Left |
| Bitwise OR | `\|` | Left |
| Bitwise XOR | `^` | Left |
| Bitwise AND | `&` | Left |
| Equality | `== !=` | Left |
| Comparison | `< > <= >=` | Left |
| Shift | `<< >>` | Left |
| Addition | `+ - +% -%` | Left |
| Multiplication | `* / % *%` | Left |
| Unary | `! - ~ try` | Right |
| Postfix | `.x`, `(...)`, `[...]` | Left |

Examples:

```ko
a + b * c
```

parses as:

```ko
a + (b * c)
```

and:

```ko
value + 1 |> transform
```

parses as:

```ko
transform(value + 1)
```

---

## 14. Pipeline operator

```ko
value |> f
```

is equivalent to:

```ko
f(value)
```

and:

```ko
value |> f(a, b)
```

is equivalent to:

```ko
f(value, a, b)
```

The operator expresses ordinary function application only.

It does not create an independent concurrency, streaming, or lazy-evaluation model.

---

## 15. Error handling

Fallible values use:

```ko
!T
```

In an optional context, `none` constructs an absent value. An expression
checked against `?T` or `!T` can supply a value of `T`, which becomes a present
or successful result. For `!?T`, `none` is a successful absence.
In a fallible context, `fail(message)` constructs a failure with a string
message. `try` propagates that failure to the caller.

`try` propagates the error:

```ko
file := try io.open(path);
```

Conceptually:

```text
!T -> T
```

on success, otherwise the enclosing function returns the error.

### Recovery with `or`

`or` handles failure locally.

Example:

```ko
id := parse_id(text) or return fail("invalid id");
```

The left-hand side must be a fallible expression.

On success, its payload becomes the expression value.

On failure, the fallback expression executes.

This deliberately separates two common intentions:

```ko
try operation()
```

means:

> propagate the failure.

while:

```ko
operation() or ...
```

means:

> handle the failure here.

`or` is not boolean OR.

Boolean OR is:

```ko
||
```

---

## 16. Struct literals

```ebnf
struct_lit ::= path "{" struct_init_list? "}"

struct_init_list ::= struct_init ( "," struct_init )* ","?

struct_init ::= IDENT ":" expression
```

Example:

```ko
Stats {
    valid: 0,
    corrupt: 0,
    total: 0.0,
}
```

To avoid ambiguity between block syntax and struct construction, an unparenthesized struct literal is not permitted directly in condition position.

Use:

```ko
if (make() == Point { x: 1, y: 2 }) {
    ...
}
```

rather than relying on ambiguous parsing.

---

## 17. Numeric literals and coercion

Unsuffixed numeric literals begin without a fixed concrete integer or floating-point type.

Their type is resolved from context when possible.

Examples:

```ko
x: u64 = 1;
amount < 0
stats.total += 1;
```

Implicit numeric conversion must never silently discard information.

Lossy or narrowing conversions require explicit conversion APIs.

Decimal floating-point literals round to the binary format required by their
context. A decimal literal without a concrete type context defaults to `f64`.
An untyped integer can become `f32` or `f64` implicitly when its value is exactly
representable. Arithmetic on concrete float values uses their declared precision.

An explicit numeric conversion uses `T(value)`, for example `u8(count)` or
`f32(total)`. Integer destinations check range after truncating a finite
floating-point input toward zero. Float destinations round to their declared
precision and reject conversions that turn a finite input into infinity.

---

## 18. Integer overflow

Ordinary integer arithmetic must never silently wrap.

In checked/debug execution, overflow traps.

Wrapping arithmetic is available only through explicit operators
(`+%`, `-%`, `*%`, and compound assignments `+%=` etc.), which compute
modulo 2^width of the LHS type and never trap. They are integer-only.

Silent C-style overflow is not part of the language contract: plain
`+`, `-`, `*` always trap on overflow.

Bitwise operators (`& | ^ ~ << >>`, plus compound assignments
`&= |= ^= <<= >>=`) are integer-only and checked like other arithmetic:
shift counts must be non-negative and below the LHS bit width, shift
results must fit the LHS type, and `>>` is arithmetic for signed types
and logical for unsigned types. Left shifts that would lose bits off
the top trap on every engine (verified by back-shift comparison).

---

## 19. Memory-facing frontend rules

| Type | Meaning |
| --- | --- |
| `[N]T` | Owns `N` contiguous elements. The length is part of the type. |
| `[]T` | Refers to contiguous elements and carries their length. |
| `*T` | Points to one object. |
| `[*many]T` | Points to contiguous elements. The value carries no length. |

```ko
sum :: (values: []u64) -> u64 {
    total := u64(0);
    for value in values {
        total += value;
    }
    return total;
}
```

An array literal takes its element type and length from its context. In
`samples: [3]u64 = [10, 20, 30];` exactly three elements are required.
Array assignment copies the array value. Arrays support `.len` and checked
indexing. A range index on a mutable local array creates a slice that shares
its storage. For example, `samples[0..2]` views the first two elements of
`samples`. Writes through the slice are visible through the array, and
assigning a new array value to `samples` updates what existing views see.
An ordinary copy of `samples` owns its own elements.

Each execution of a local declaration starts with its own storage. Array
slicing currently requires a local variable as its base. The lifetime rules for
references into local storage are defined below under "Lifetimes and
allocation".

Indexing a slice or string with `start..end` yields a view of the same type.
The bounds are half-open and must satisfy `0 <= start <= end <= value.len`.
String indices and bounds count bytes.

`string` and `[]u8` are distinct types on purpose. A `string` is an immutable
byte view (conceptually text); a `[]u8` is a mutable backing buffer. They are
not convertible implicitly: producing one from the other is an explicit copy
(`lowercase` preserves its input type; copying bytes into a fresh slice is
written out, e.g. in `std.mem.dup_bytes`). Building text mutably belongs to
`std.strings.Builder`, which owns a `[]u8` buffer and freezes it into a
`string` view with the `bytes_to_string(bytes)` builtin — a view, not a copy,
so the builder must not be mutated after freezing. String values themselves
never mutate, and a builder is never silently aliased as a string.

`fill_slice(count, initial)` constructs writable storage using an expected
slice type. In `rows: []u64 = fill_slice(count, 0);`, the annotation supplies
the element type. The interpreter allocates storage in the execution arena
and initializes each element with the supplied value. Slice elements can
be assigned, and subviews share the same backing storage. Slices published
as compile-time constants are read-only, including through subviews.
Strings are also read-only.

Many-item pointers are intended for low-level interfaces such as FFI. To cross
the boundary between a slice and a many-item pointer, write the expected result
type explicitly. Both views refer to the same storage.

```ko
samples: []u64 = fill_slice(4, 0);
data: [*many]u64 = raw_data(samples);
data[1] = 42;
first_two: []u64 = slice_from_parts(data, 2);
```

`trim(text)` and `lowercase(text)` are ASCII text builtins over a `string`
or `[]u8`, returning the same type as their argument. `trim` removes leading
and trailing space, tab, newline, and carriage-return bytes and returns a
view of the input; `lowercase` maps `A`–`Z` to `a`–`z` into fresh storage,
leaving the input untouched. Both compose in pipelines:

```ko
normalized := vendor |> trim |> lowercase;
```

Like every builtin, they are pipelinable: `|>` supplies the first argument,
so `values |> raw_data`, `data |> slice_from_parts(2)`, `3 |> fill_slice(0)`,
and `"msg" |> fail` all work, provided the context the builtin needs (an
expected slice, many-pointer, or fallible type, or a compile-time type
context for `record_type_of`/`layout_size`/`optional_type`) is present.
Numeric casts pipeline the same way (`value |> u64`).

`slice_from_parts` requires a length and the same element type as the pointer.
The interpreter checks that the requested length fits the backing storage it
tracks and preserves its read-only status. Raw addresses from a foreign host
report that pointer access is unavailable. General pointer arithmetic is outside
the executable grammar.

For a single-object pointer `*T`, `&local` takes the address of a mutable local
variable with a matching `*T` as its expected type. For example,
`address: *u64 = &count;` points to `count`. `address.*` reads the current value
of `count`, and `address.* = 42;` updates it. `&record.field` (including nested
field chains such as `&outer.inner.amount`) takes the address of a field of a
mutable local record. `&items[i]` takes the address of an
element of a slice, a many-item pointer backed by interpreter storage, or a
mutable local array. The address operation checks the index and preserves any
read-only status of the storage. A dereference can be read or assigned as a
whole object. Address-of currently excludes whole fixed arrays and array-valued
fields or elements.

### Lifetimes and allocation

References into a local variable's own storage — `&local`, `&local.field`, a
view of a local array, and elements of such views — are *activation references*.
Their storage lives until the declaring procedure returns. In the interpreter
the storage belongs to the caller-supplied execution arena; a native backend
allocates it in the activation frame. An activation reference may be borrowed
as a call argument and read or written locally, but it must not escape its
procedure: the checker rejects returning it, storing it into a record field,
enum payload, or array or slice element, storing it through another pointer,
field, or index, or filling a slice with it. References derived from procedure
parameters are not activation references; their storage belongs to the caller.

Storage created by `fill_slice` is caller-controlled allocation: it lives in
the execution arena the caller supplies, may be returned and stored freely, and
the caller controls its lifetime by controlling the arena that backs a run.
Slices and many-item pointers obtained from it share that lifetime. Foreign
addresses with no interpreter backing have no storage lifetime in the frontend;
a native backend or foreign host owns them.

Pointers are non-null by construction: there is no null/nil pointer literal,
and a `*T` value arises only from `&…`, from copying a valid pointer, or from
a foreign declaration. Absence of a pointer is spelled `?*T` (`none`, captured
with `if p |q|`), never a null `*T`. This is a deliberate trade: requiring
initializers everywhere (there are no uninitialized declarations) already
commits Kō to explicit initialization, and in exchange the common invalid
addresses in programs — out-of-bounds indexing, bad subslices, arithmetic
overflow — are checked operations, while the remaining unchecked forms
(`[*many]T` indexing) are visibly marked at the type. Procedures that return
pointers should return `?*T` or `!*T` when failure is possible, so validity
travels with the value instead of being a convention about null.

---

## 20. Arena allocation (`std.mem`)

`arena` is **not part of the frozen v0 frontend grammar**, and no lexical
arena construct is planned: allocation lifetime is a library concern,
expressed with ordinary values and `defer`. Previous forms such as
`arena as a { ... }` remain design experiments.

The standard library module `std.mem` (embedded in the compiler from
`src/std/mem.ko`, resolvable as `import std.mem;` with no binding; see
§Imports) provides a byte arena built on a
single `fill_slice` buffer — a grouped-element allocation: one backing
buffer, bump allocation from it, whole-buffer lifetime.

```ko
import std.mem;

Arena :: struct { buffer: []u8, offset: u64, peak: u64 }

init :: (capacity: u64) -> Arena
alloc_bytes :: (arena: *Arena, size: u64, align: u64) -> ?[]u8
dup_bytes :: (arena: *Arena, source: []u8) -> ?[]u8
reset :: (arena: *Arena) -> void
free :: (arena: *Arena) -> void
used :: (arena: Arena) -> u64
capacity :: (arena: Arena) -> u64
remaining :: (arena: Arena) -> u64
peak_used :: (arena: Arena) -> u64
```

`alloc_bytes` aligns the bump offset up to `align` (any value ≥ 1; `0` is
rejected as `none`), and returns `none` when the request does not fit —
exhaustion is an ordinary absent value, not a trap. `dup_bytes` copies into
arena storage. `reset` rewinds the offset to zero; every allocation made
before the reset is invalidated at that moment (later allocations reuse the
same bytes). `free` empties the arena (`offset` and capacity become zero):
in v0 the backing buffer belongs to the caller-supplied execution arena, so
`free` releases nothing to the operating system — actual reclamation happens
when that arena is reset or destroyed, which is the grouped-lifetime point.
`peak` is a retained high-water statistic across resets.

```ko
arena := mem.init(4096);
defer mem.free(&arena);
names := mem.alloc_bytes(&arena, 64, 8);
```

The arena is passed explicitly as `*Arena`; procedures copy it out, mutate
the copy, and write it back through the pointer (field assignment through a
dereferenced parameter is not an assignment target — see §19). There is no
implicit context object in v0: interception of a library's allocation is
achieved by the caller choosing which arena to hand it, and by the
interpreter/global arena the caller supplies to a run. If a future standard
library needs interceptable ambient services (allocator, logger, RNG) across
foreign boundaries, that must be a fixed-layout implicit parameter decided
in the language, not a library convention — and not adopted merely to save
parameter passing.

Typed allocation (`alloc` of `[]T` for arbitrary `T` from arena bytes) is
not part of v0: it would require reinterpreting byte storage at another
element type, which the language deliberately does not offer. `fill_slice`
remains the typed allocation primitive, backed by the execution arena.
Implementations may later fast-path bulk zero initialization over
commit-on-demand arena pages, where zeroed pages make the fill nearly free.

Process output lives in `std.io`: the host externals `print_text`,
`print_bytes`, `eprint_text`, and `eprint_bytes` (interpreter host writes to
the CLI's stdout/stderr writers; the native backend defines them over
`write(2)`) plus ordinary procedures built on them (`print_line`,
`println_u64`, `print_bool`, …). Output procedures return `void` and cannot
fail observably. `io.read_text(path)` returns `!string`, `io.write_text(path, text)`
returns `!void` and `io.read_lines(path)` returns `![]string`. File errors
include the path. Console input is unavailable. Pass arguments to `main` after `--`.

`strings.lines` splits LF and CRLF and preserves a lone CR. Empty input
has no lines and a final newline adds no extra line. `strings.join(parts, separator)`
places the separator between adjacent strings. `strings.starts_with` and
`strings.ends_with` compare byte sequences, including empty prefixes and suffixes.
`std.strings` also provides `Builder`, `split`, `index_of`, `contains`,
`parse_u64` and `parse_f64`. `std.sort`
provides in-place `sort_u64` and `binary_search_u64`. All are embedded like
`std.mem`. `!void` is a valid result type (fallible unit), so procedures
such as `write_text` can propagate failure with `try` in tail position:
`return try write_text(path, text);`.

---

## 21. AST contract

AST node vocabulary must correspond directly to grammar concepts.

The frontend uses a data-oriented AST representation.

Nodes are stored in a flat arena and reference other nodes using integer indices rather than heap pointers.

Conceptually:

```text
NodeId = u32
```

Source spans are stored separately from node payloads.

Conceptually:

```text
nodes : []Node
spans : []Span
```

with matching indices.

A source span is:

```text
start: u32
end:   u32
```

This keeps syntax nodes compact while preserving complete diagnostic information.

---

## 22. Diagnostics

Every parser diagnostic should contain at minimum:

```text
primary source span
short error message
expected syntax where meaningful
```

Example style:

```text
error: expected expression after `:=`

    value :=
             ^
```

Diagnostics should prefer teaching the programmer what the parser expected rather than merely reporting an internal parser state.

Recovery should attempt to synchronize around obvious boundaries such as:

```text
TERM
}
,
EOF
```

---

## 23. Parsing strategy

The parser is recursive descent for declarations, statements, blocks, types, and control-flow constructs.

Expressions use Pratt parsing.

Postfix operations are parsed as repeated extensions of a primary expression:

```ko
a.b()[0].c(x)
```

This must remain representable without special-case method-call productions.

Assignment is parsed only after a valid assignable postfix expression has been recognized.

Semantic analysis later validates whether the left-hand side is actually mutable and assignable.

---

## 24. Compile-time types and generation

A procedure parameter or result annotated `type` carries a compile-time type
value. Scalar and record type names can be used as type values. A named
declaration can alias the result of a type-producing procedure. A procedure
with a type parameter or result can be called during checking.

```ko
PairOf :: (T: type) -> type {
    return record_type_of("first", T, "second", T);
}

Bounds :: struct { endpoints: PairOf(u64) }
Endpoints :: PairOf(u64);

main :: () -> u64 {
    pair := Endpoints { first: 20, second: 22 };
    return pair.first + pair.second;
}
```

- `optional_type(T)` constructs the same optional type as `?T`.
- `fallible_type(T)` constructs the same fallible type as `!T`.
- `slice_type(T)`, `pointer_type(T)`, `many_pointer_type(T)`, and
  `array_type(T, n)` construct the corresponding composite type. These are
  the building blocks for computed records with composite fields, e.g.
  `HashMapOf :: (K: type, V: type) -> type { return record_type_of("keys", slice_type(K), ...); }`
  (see `examples/hashmap/main.ko`). Element types must have a host TypeId
  denotation (primitives, records, enums, and already-constructed composites).

Anonymous struct types are the readable spelling of the common case and
can appear anywhere a type is expected — in return position (`return
struct { first: T, second: T };`), in annotations, and nested as field
types. They construct a computed record with structural identity (like
`record_type_of` with the same fields) and are how generic utilities are
written in practice (`PairOf`, `HashMapOf`, `VecOf`).
- `record_type_of(name, T, ...)` accepts one or more ordered field name and
  type pairs. Its fields can be scalar or record types. Names must be distinct
  identifiers. The constructor expression and the ordered field names and
  type identities determine the resulting type. A type alias preserves that
  identity. A written record declaration has its own nominal identity.
- `layout_size("Name")` queries a type's target size while evaluating a
  computed field. A dependency on an unfinished enclosing layout is a
  compile-time error. Signature dependencies are checked separately from
  procedure bodies, including cycle detection.

`ko build declarations.ko build.ko main.ko` checks the declarations and
executes the optional zero-argument, void `build` procedure. It then calls
`type_decl_checked(id: u64, count: u64)` for named records and
`enum_decl_checked(id: u64, count: u64)` for named enums when those handlers
are defined. Handlers can inspect target layout and call `emit_source(source)`
to submit complete module-scope declarations. The compiler parses and checks
the submissions, dispatches events for newly declared nominal types, and
checks and interprets the final `main`. Anonymous computed records appear in
reflection without a declaration event of their own.

`ko build --emit-ir` performs those build steps and lowers the runtime
procedures reachable from `main`. It reports unsupported operations when a
checked program uses features outside the current IR subset. Slice construction,
indexing, element assignment, slicing, and iteration are represented in IR.
Deferred expressions lower onto each exit from their enclosing block: fallthrough,
`return`, `break`, `continue`, and `try` failure (which branches through a
cleanup block that runs the pending defers innermost-first before returning
the failure). The return value is computed before the deferred expressions
run. This command emits textual IR.

The lowered IR is also executable. Following the design Jai uses for its
bytecode — an intermediate representation that runs during compilation rather
than only describing the final program — `src/ir_interpreter.zig` executes a
lowered module directly (calls, control flow, aggregates, slices, and pointers
included), independently of the AST interpreter. Compile-time evaluation runs
on it end to end: named constants, annotation calls, and array lengths are
lowered as synthetic wrapper procedures and executed through the IR, with
compile-time builtins (`record_type_of`, `layout_size`, `optional_type`)
executed through the checker's preparation services; metaprogram `build`
procedures and checked-type handlers likewise dispatch through lowered IR.
There is no tree-walking fallback in compile-time evaluation. The AST
interpreter remains the reference for ordinary runtime execution and for
differential testing. The native backend plan — staged LLVM IR text emitter
first (compiled via the pinned `zig cc`), then a direct x86-64 backend, with
the manual arena-based memory model — is designed in `BACKEND_DESIGN.md`.

For a file graph, use `ko build main.ko build.ko`. The zero-argument build
procedure emits into the entry module. Source submitted from a checked-type
handler goes into the module that owns the corresponding declaration.

The same `build` procedure and handlers may instead live in the entry
module itself (inline metaprogramming, as in `examples/inline_meta`): when
the entry module declares `build`, `type_decl_checked`, or
`enum_decl_checked`, every command (`run`, `check`, `test`, `build`,
native backends) first runs the generation pipeline — the entry module's
build closure (`build`, handlers, comptime blocks, and what they
transitively reference; never `main` or test declarations) joins the build
program, whose submissions are then checked into the entry module. A separate
`build.ko` may still add its own declarations; names it declares take
precedence over extracted ones, and host signature declarations the user
already wrote are not duplicated. Inline build helpers must not reference
generated declarations or cross-module record types in annotations (the
build program is checked without the import graph), and a proc named
`build` in the entry module is therefore reserved for the pipeline.
Single-path `ko build main.ko` (no build file) is the inline form.

Compile-time code is marked with the contextual word `comptime`, usable
anywhere an expression or statement is:

- `comptime { ... }` at the top level is a compile-time declaration,
  executed by the pipeline (in source order, after `build`) — the inline
  form of a build procedure body, typically `emit_source`-ing generated
  declarations. Comptime declarations only run when the pipeline runs
  (inline entry module or `ko build`), from the entry module or a
  separate `build.ko`. The build-file contract is specified in
  `docs/BUILD.md`.
- `comptime <expr>` (including `comptime { ... }` blocks with a tail
  value) evaluates its operand during checking and folds the result to a
  constant (integers, booleans, floats, strings), like a named constant.
- `comptime { ... }` as a statement executes during checking when the
  block is self-contained (no references to enclosing locals); blocks
  that reference enclosing locals are only supported inside
  build/handler procedures, where they execute inline at dispatch.

Ordinary constant declarations and type-producing procedure calls in
annotations are compile-time-evaluated by the same machinery without any
marker. `emit_source` from ordinary const evaluation remains an error
(constants cannot submit declarations); generation belongs in `build`,
handlers, or comptime blocks.
Generated files use that module's existing import bindings and cannot
declare new imports. A generated-code diagnostic points to the fragment and
to the call that emitted it.

See [the type-system design](TYPE_SYSTEM_DESIGN.md) for compiler interfaces,
limits, and examples.

## 25. Deferred features

The following must not block the first frontend implementation:

```text
general generic specialization
macros
operator overloading
classes/inheritance
region/lifetime checking
arena escape analysis
full unsafe-block semantics
custom operators
user-defined implicit conversions
```

They may be revisited only when concrete language programs demonstrate the need.

---

## 26. Frontend implementation order

The contract should be implemented in this order:

```text
1. Token definitions
2. Lexer
3. Lexer tests
4. AST storage
5. Basic recursive-descent parser
6. Pratt expression parser
7. Parser tests
8. Source-span propagation
9. Diagnostic rendering
10. Name resolution
```

The type checker should not drive further syntax design until the parser can successfully represent non-trivial Kō programs.

---

# Freeze Rule

From this point forward:

> Syntax does not change merely because another spelling looks nicer.

A frontend syntax change should answer at least one concrete problem involving:

* ambiguity,
* implementation complexity,
* semantic inconsistency,
* safety,
* readability in real programs, or
* inability to express an intended language feature.

Otherwise, the existing rule wins.

The goal of v0 is not to discover the perfect syntax.

The goal is to build enough of Kō that its deeper ideas can be tested in real programs.
