# Kō type-system design

**Status — implementation in progress.** The current language contract lives in [LANGUAGE.md](LANGUAGE.md) and [GRAMMAR.md](GRAMMAR.md). Syntax for the proposed features is open.

Kō uses one semantic type model for static checking, compile-time inspection, and runtime reflection. The checker resolves each declaration to a canonical type. Compile-time Kō code can query those types and submit generated code through a compiler message loop. Running Kō code can inspect the reflected subset through read-only descriptors generated during compilation.

## What to learn from Jai and Zig

**Jai: decide where a type comes from.** In Jonathan Blow’s [Polymorphic Procedures, part 1](https://www.youtube.com/watch?v=BwqeFrlSpuI&t=501s), `swap` uses `a: ^$T, b: ^T`: one argument establishes `T`, the other is checked against it. That makes a mismatch explainable without choosing a common type for both arguments. The [community notes on baking](https://pixeldroid.com/jailang/overview/Features/Polymorphic-procedures/#baking-polymorphs) show the complementary idea: explicitly select a concrete specialization instead of inferring it from a call. These are public examples, not a complete Jai specification.

**Zig: separate type context from compile-time execution.** Zig’s [result types](https://ziglang.org/documentation/0.17.1/#Result-Types) let a declaration, parameter, or field tell a literal what type to become. This is distinct from Zig’s result *locations*, which can also specify where a value is written. Zig’s [compile-time parameters](https://ziglang.org/documentation/0.17.1/#Compile-Time-Parameters) go further: a function can take a `type` and return a type; `anytype` instead infers a parameter’s type at the call site. Kō can implement expected types in the scalar checker and add general compile-time execution once it has an execution path.

**Recommendation:** Take Zig’s expected-type rule and Jai’s habit of making the source of an inferred type clear. Defer specialization until ordinary calls and type errors work. When generics return to the agenda, compare a generic `swap` and an arena-backed `List` in both models: who chooses the type, when is the body checked, and where does a mismatch point?

## Proposed v0 rules

### Names and type identity

- Collect same-file top-level names before checking bodies, so a procedure can call one defined later. Collecting a name does not evaluate its initializer; dependency cycles in constant values are a separate check.
- Resolve local declarations in source order and add a binding only after its initializer. Parameters are visible in the procedure body; nested blocks have their own scopes. An optional capture is visible only in the successful branch or loop body, and pattern bindings only in their match arm’s guard and body.
- Reject duplicate names within one scope, with a note pointing to the first declaration. Keep outer-scope shadowing and rebinding predeclared names open; Zig’s ban on shadowing is worth evaluating separately. Builtin types already live in the predeclared scope, not in the tokenizer’s keyword table.
- Identify named structs and enums by declaration, not by spelling or matching field lists. Identify `?T`, `!T`, `[]T`, `*T`, and `[*many]T` by constructor and child type. This says nothing about their ABI layout. In particular, don’t silently drop a slice’s length or invent a length for a many-item pointer.

### Inference and numeric compatibility

Use two operations: **infer** the type an expression provides, and **check** an expression against a type the context requires. An annotated binding, assignment, parameter, field, or return can supply an expected type. An inferred binding (`:=`) takes its initializer’s type and does not change type on later assignments.

Keep unsuffixed numbers uncommitted until context gives them a type. Start with identical concrete types and representable literals; don’t add automatic widening between distinct concrete numeric types in M5. For binary integer arithmetic, either concrete operand can supply the type of an untyped literal, so both `n + 1` and `1 + n` use `u64` when `n` is `u64`. With two untyped operands, such as `1 + 2`, use the expected integer type if one exists and otherwise apply the default at the binding. A concrete operand keeps its own type when the destination expects a different one. For an uncontextualized integer initializer such as `count := 0`, propose `i64` when it fits; otherwise require a type annotation. Check a signed literal’s full value, including its sign, before range checking. Decimal-to-binary float rounding, the default float type, and the eventual widening/cast policy need separate decisions. Ordinary integer arithmetic must not silently wrap, as the contract already requires.

### Absence, failure, and branch results

- `?T` means present or absent. A plain condition needs `bool`; optional capture takes a `?T` and introduces a `T`. It does not unwrap `!T`.
- `try` on `!T` yields `T` on success and propagates failure from a fallible procedure. For `!?[]u8`, one `try` leaves `?[]u8`; absence is not failure. Check this using injected signatures before choosing an error representation or adopting Zig’s inferred error sets.
- `work() or fallback` takes the success payload type from `work()`. A fallback that completes normally must supply a compatible value. A legal control transfer supplies no value: `return` is checked against the procedure’s return type, while `break` and `continue` require a loop. Track normal completion separately from `void`; a block that reaches its end without a tail is not an early return.
- Check value-producing `if`/`match` branches against the expected type when available. Otherwise start with agreement among normally completing branches rather than Zig’s full peer-type resolution. The `if` still needs an `else` in value context, and closed-enum matches still need exhaustiveness checks when enum checking lands.

## Read the rules through `example.ko`

| Example | Where the information comes from |
| --- | --- |
| `stats.total += 1` | The field is `f64`; the literal `1` is exactly representable as `f64`. No runtime `i64` is inferred and then silently converted. |
| `u64.parse(parts[0]) or return .Incomplete("invalid id")` | Assuming the API returns `!u64`, the success value is `u64`; `.Incomplete` is selected from `Row`, the enclosing procedure’s return type. It is a normal `Row` result, not an error value or a `u64` fallback. |
| `if vendor.first() \|first_byte\|` | Assuming `first()` returns `?u8`, `first_byte` is `u8` only inside the successful branch. |

These are design walkthroughs, not promises that M5 can check the whole file. The sample also needs library signatures, member lookup, enum constructors, and decisions about string literal types and mutability. In particular, don’t invent a rule that any `.Name` in an `!T` return, such as `return .ReadFailed`, denotes a failure before defining how errors are constructed and named.

## Semantic types and target layout

Intern semantic types in the compiler and refer to them by `TypeId`. A named type keeps its identity through name resolution. A constructed type reuses the identity of an existing constructor and child-type combination. AST nodes keep their source spans, and semantic side tables associate them with their types and symbols. Compile-time queries use those same semantic records.

Compute size, alignment, and field offsets through a layout query for the selected target. A build-time program runs on the build machine, so its own native layout can differ from the layout it queries for the target. For recursive types, declare the type identity early and diagnose by-value layout cycles when resolving layout. A pointer field can refer to the enclosing type because its layout does not require the enclosing type's size.

## Runtime introspection

Emit descriptors as read-only data in the executable. For the first prototype, use fixed-size records in a descriptor table and a separate contiguous field table. A struct descriptor holds its kind, size, alignment, and a field range. A field record holds a name reference, a byte offset, and the runtime ID of its type. Names can live in a shared string table indexed by byte offset and length. Target code reads the tables in place, with no startup decoding or allocation.

Assign dense runtime type IDs during emission for the types reachable from the requested reflection roots. A runtime ID indexes a descriptor in constant time, and iterating a struct's fields scans its field range in declaration order. Compiler `TypeId` values are internal, and runtime IDs are meaningful within the emitted image. Start with explicitly requested roots and include the descriptors needed to follow their field type references.

Named record and enum IDs follow declaration order across generation rounds.
Computed records follow the named records in each table, so their numeric IDs
are meaningful within that table. Type, field, and variant rows use fixed-width
values and index ranges into separate tables, including the name bytes.
A backend can emit these sections with its target byte order.

Optional and fallible layouts use a `u8` tag at byte offset zero. Tag zero
selects absence for an optional or the string error payload for a fallible.
Tag one selects the present or successful payload. Both payload arms begin at
the descriptor's payload offset. For `!?T`, the success arm contains the full
optional layout, including its own tag. The checker records implicit payload
construction for lowering.

The first runtime API exposes metadata enumeration and inspection. Reflective reads, writes, and calls need a separate design for typed values, bounds, alignment, and calling conventions. The public descriptor ABI, cross-image identity, and the eventual default reflection policy are open.

## Compile-time execution and the compiler message loop

Allow ordinary Kō procedures to run on the build machine with normal control flow, calls, and data structures. A build entry point can receive messages from the compiler and use compiler APIs to query declarations, report diagnostics, and submit generated declarations or bodies. It can compute using ordinary Kō values. Values that cross into the target program have to be representable in emitted code or data.

Prototype two message kinds, using provisional API names.

| Message | Information available |
| --- | --- |
| `type_decl_checked` | The declaration's identity and resolved member types. |
| `type_layout_ready` | The target size, alignment, and member offsets, alongside the checked type information. |

Messages expose read-only views of compiler state. Generated declarations enter name resolution and type checking through the normal compiler pipeline. Queue emitted work in submission order, resume suspended checks when their dependencies are ready, and report dependency cycles with the originating declarations or generation sites. Compilation reaches completion after the compiler has processed outstanding generation work and finalized the layouts required by code and reflection.

The current prototype runs ordinary Kō procedures as build-time code, dispatches checked record and enum declarations, supports target-layout queries, and queues generated source in compiler waves. Generated-source diagnostics carry both the failing fragment span and the `emit_source` call span in the metaprogram. `CompileLimits` bounds generation waves, submitted fragments, generated bytes, and cumulative compile-time loop iterations. Its defaults are 64 waves, 16,384 submissions, 16 MiB of generated bytes, and 10 million loop iterations shared across compile-time constants and message handlers. The interpreter also caps each call chain at 128 nested calls. A public message API and native backend handoff still need design and implementation.

### Running the prototype

```sh
zig build
zig-out/bin/ko build examples/metaprogramming/types.ko examples/metaprogramming/build.ko examples/metaprogramming/main.ko
```

The command checks the declarations, calls the optional zero-argument
`build :: ()` procedure once, and then dispatches the checked-type handlers.
The metaprogram submits module-scope source via `emit_source`. The command
checks the generated declarations with the runtime input and interprets `main`.
The example lays out `Bounds.endpoints` using `PairOf(u64)`. The checked-type
handler inspects the pair's fields through reflection and emits `sum_bounds`.
The runtime code constructs a `Bounds` value and calls that procedure to print
`42`.

Procedures can also return an optional type via `optional_type(T)`. Parameters of type
`type` are compile-time values. In a local annotation such as
`score: OptionalOf(u64)`, or in a procedure parameter or return annotation,
the checker evaluates the call and uses its result as the annotated type.
`optional_type(T)` constructs the same semantic type as a written optional
annotation. The call occupies the entire annotation.

Signature expressions resolve names in module scope. A call checks its callee's
signature on demand, so a type-producing procedure can be declared later in
the file. If checking a signature reaches a call that needs the same signature,
the checker reports a dependency cycle at that call. Procedure bodies are
checked separately, so ordinary runtime recursion can use a completed signature.
A record field can also call a type-producing procedure. The layout pass
evaluates the call and interns its result in the same type table used for
written field types. Field type helpers can use scalar values and call
`layout_size("Name")` to query a named type on the selected target while
resolving a field. If the query reaches a record already being laid out, the
checker reports a dependency cycle at the query. Checked-type handlers and
runtime reflection both see the resulting field layout.

Field type helpers are checked during the layout pass, so they can query
nominal types by name, but procedures that take or construct nominal values
still require completed semantic layouts.

### Constructing a record type

`record_type_of("first", T, "second", T)` takes one or more ordered field
name and type pairs. It returns a type value. A top-level constant such as
`PairU64 :: PairOf(u64);` can name that type for annotations and record
literals.

Within one compilation, a computed record's identity comes from the
constructor expression and the ordered field names and resolved type IDs.
Repeated evaluations of the same constructor with identical fields reuse a
type ID. A different constructor expression or a different field list produces
a distinct type. Aliases share the original type ID. Layout uses the target's
size and alignment rules, and reflection exposes the resulting fields and
offsets. The constructed record has no nominal name in the reflection table.

The constructor accepts scalar and record fields. When a nominal field calls
`PairOf`, the layout pass resolves the computed record's field layouts on
demand. A by-value reference to a record already being laid out reports a
cycle at the constructor call. Computed records appear in reflection through
their field type IDs. Checked-type events are sent for named declarations.

The standalone pair example can be run directly:

```sh
zig build
zig-out/bin/ko examples/metaprogramming/pair.ko
```

## First implementation slice and tests

Keep syntax immutable. Record resolved `SymbolId`s and expression `TypeId`s in side tables indexed by AST node; keep declaration spans on symbols for diagnostic notes. Start with one source file, procedure signatures, parameters, block scopes, `bool`, and fixed-width integers. Skip imports, ABI layout, generics, compile-time execution, and full control-flow analysis. Once scalar checking works, add optional capture and recovery using fixture signatures rather than a standard library.

The first acceptance case is `increment :: (n: u64) -> u64 { next := n + 1; return next; }`: `n` binds to the parameter, `next` binds to the local, and `1` acquires `u64` from `n`. Pair it with negative tests: use an unknown name, use a local before its declaration, read a branch local after its scope ends, repeat a declaration in one scope, initialize `u8` with `256` or `-1`, and return `true` from a `u64` procedure. Assert the failing span and, for a type mismatch, the expected and actual types. Then test a forward call and an arity mismatch before extending the feature set.


## First end-to-end reflection and metaprogramming test

After scalar checking and a minimal execution path work, define a `Player` struct with fields of different widths. A Kō build procedure receives its checked declaration, verifies its field names and types, and generates a procedure that reads those fields. The compiler checks the generated procedure and emits a descriptor for `Player`. The running program calls the generated procedure and walks `Player`'s field descriptors. Assert the field order, descriptor IDs, size, alignment, and offsets against the selected target layout. Check that a generated procedure with a type error produces a diagnostic at the generated code with a note pointing to its generation site, and that a generation dependency cycle produces a diagnostic.

## From checked syntax to IR

Use the same build inputs to inspect the runtime procedures:

```sh
zig-out/bin/ko build --emit-ir examples/metaprogramming/types.ko examples/metaprogramming/build.ko examples/metaprogramming/main.ko
```

Lowering turns checked source constructs into simpler operations a backend can consume. In the example, checking resolves `bounds.endpoints.second` to two field indices and a `u64` result. Lowering emits a field operation for `endpoints` and uses that result as the base of the next field operation. Each operation has a type and a source span. The next stage can use the type and field index to look up size, alignment, and offset in the selected target layout.

The instruction array also supplies value IDs. An instruction such as `add` refers to the IDs of its two inputs. Mutable locals use explicit loads and stores. A basic block groups instructions that execute in order and ends with a return, a jump, or a branch. The verifier checks that operands are available along every path that reaches their use. Module lowering also checks direct call signatures and record operands against the checked program.

`ir.lowerModule` starts at `main` and follows the declaration IDs in lowered calls. The generated `sum_bounds` enters the module through an ordinary resolved call. A referenced external gets an entry with its checked signature. The module borrows `reflection.Image.program` for declaration identities and target layouts, so consumers release the module before releasing the image. `Image.tables` provides the associated runtime reflection data.

Native code generation starts from those operations and layouts. A backend chooses how to pass `Bounds` across a call, how to represent its aggregate values, and which instructions implement the field reads and addition. For a memory-backed pair, the offset of `.second` locates the second load. For a pair already held in registers, a backend can select the corresponding value directly. The interpreter remains the executable reference for this example.

The IR is executable as well as inspectable. `src/ir_interpreter.zig` runs a lowered module directly — the same posture as Jai's bytecode interpreter, which exists primarily so the compiler can execute ordinary procedures at build time (for `#run`-style constant evaluation and metaprograms) while the final program is native code. Compile-time evaluation in Kō now runs on the IR end to end: the constant evaluator lowers the checked expression as a synthetic wrapper procedure (`ir.lowerExpression`), prepares and lowers every reachable callee, and executes the module with the checker's preparation services backing the compile-time builtins (`record_type_of`, `layout_size`, `optional_type`, type constants); metaprogram dispatch lowers the build program per entry and executes it through the same interpreter with the compiler services as host. There is no AST fallback in compile-time evaluation — expressions the IR cannot lower are constant-execution errors. The AST interpreter remains the runtime reference, and differential tests between the two executors cover arithmetic, recursion, branches, records, slices, pointers, fallible values, and external host calls. A `try` failure propagating past a deferred expression branches through cleanup blocks in the IR (defers run innermost-first, then the failure returns, success-wrapped to the procedure result type when needed), so that path is represented identically in both executors and is a prerequisite the backend design relies on.

## Pointer access and imports

Odin's checker treats a many-item pointer index as an addressable element of its pointee type (`src/check_expr.cpp`, `check_indexed_type`), while its import cycle search follows package and file import edges (`src/checker.cpp`, `find_import_path`). Zig interns pointer types with their size and qualifiers and represents imports as distinct semantic dependencies. Kō keeps the simpler v0 forms while preserving the same separation between type identity, addressable access, and dependency resolution.

For `p: [*many]T`, `p[i]` requires an integer index and denotes a place of type `T`. A many-item pointer carries no length. The interpreter tracks backing storage separately for pointers obtained with `raw_data` and uses it to check access and `slice_from_parts`. Foreign raw addresses require a memory-aware host or a native backend. Native lowering must multiply the index by the target stride and load or store at the target alignment. A slice `[]T` carries a length for bounds checks. A fixed array `[N]T` stores its elements inline and includes the length in its interned type identity. `&local` materializes distinct storage for a single-object pointer `*T`, and `p.*` reads or writes that object. `&record.field` addresses a field chain inside a local record; IR represents it as `address_field` over the local slot plus a root-first field-index path, which a backend lowers by adding each field's target offset. The lifetime rule is defined with the language: references into activation storage may be borrowed as arguments but must not be returned or stored into aggregates or containers, and the checker enforces it by tainting bindings initialized from such references (including through call results). `fill_slice` storage is caller-controlled allocation in the run's execution arena, so a backend allocates it from the caller's arena rather than the activation frame.

For `import a.b`, the source loader resolves `a/b.ko` relative to the entry file's directory. Canonical paths identify files, and the active dependency stack identifies cycles. Each file is parsed once and retains its own syntax tree, and semantic checking traverses those per-file trees directly through `Ast.Forest`, addressing nodes by file-local `NodeId`s (source file plus local node index) — there is no assembled mega-tree anymore. Backend-facing IR identities (procedure declarations, locals, call targets, parameters) are the same `NodeId`s. Diagnostic spans are rebased onto the assembled source ranges when reported, and there is a separate module table for the import scopes.

The checker resolves `b.member` in the imported module's top-level scope, applies visibility, and leaves ordinary record field access to the type checker. IR calls carry the resolved declaration ID across file boundaries. The graph build keeps each generated submission as its own parsed file. The zero-argument build procedure targets the entry module, and a checked-type event targets the module that owns its declaration. Submissions retain their emission spans for diagnostics.

## Runtime and the file-reader example

The compiler runs metaprograms while it can still add declarations. Runtime
starts when the checked program's entry procedure executes. The interpreter
currently implements arithmetic, control flow, allocation, and checked
accesses for that program. Its host provides file I/O through a checked
`extern` signature. A native implementation will have its own code generator
and runtime support for operations it delegates to helpers or the operating
system.

The spelling of a call does not decide its phase. For example, `type_name`
queries reflection from either the build program or the running program.
`emit_source` belongs to the build host. `read_text` is a runtime external,
and the constant evaluator rejects it. A dedicated syntax marker would make
sense for an operation that changes the evaluation phase.

The file-reader example exercises an explicit dependency root, imported
library tests, runtime file I/O, decimal validation, a writable slice that
stores parsed rows, and IR lowering of the same program. Its `app/ko.deps`
manifest declares the `data` root, so the normal commands need no `--dep`:

```sh
app=examples/file_parser/app/main.ko
zig-out/bin/ko "$app" -- examples/file_parser/input.txt
zig-out/bin/ko test "$app"
zig-out/bin/ko build --emit-ir "$app" examples/file_parser/app/build.ko
```

The reflection example is a minimal runtime consumer of the descriptor tables:
its `main` looks `Player` up with `find_type`, checks its name and size, and
sums its field offsets through the runtime query procedures.

```sh
zig-out/bin/ko build examples/reflection/main.ko examples/reflection/build.ko
# prints 208: field_count (2) * 100 + field offsets (0 + 8)
```
