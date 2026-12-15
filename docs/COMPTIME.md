# Kō compile-time model and metaprogramming

Kō has one compile-time system with several spellings. This document describes
what runs when, where `comptime` may appear, how generation works, and the
limits that apply. It is the reference for everything `examples/inline_meta`,
`examples/metaprogramming_showcase`, `examples/reflection`, and the reflection
test suite exercise.

## 1. Mental model: two programs, one evaluator

Compilation involves up to two Kō programs:

1. **The runtime program** — the file graph reachable from the entry file.
   This is what ships (interpreted, IR, LLVM, or direct x86-64).
2. **The build program** — `build` and the checked-type handlers, plus any
   helpers they call. It runs *during compilation*, executed by the IR
   interpreter with reflection host services. It is never part of the
   runtime program, even when it textually lives in the entry file.

Both programs are checked by the same checker and executed by the same IR
interpreter. There is no tree-walking compile-time evaluator: constant
evaluation lowers the checked expression to IR (`ir.lowerExpression`) and
runs it, preparing callees on demand. The AST interpreter remains the
runtime/differential reference only.

Evaluation always happens under budgets (see §7), and type values
(`layout_size`, `record_type_of`, …) are executed through the checker's
preparation services, not by a separate comptime interpreter.

## 2. The four ways code runs at compile time

### 2.1 Implicit: constants and annotation calls

Named constants are evaluated during checking when first referenced:

```ko
answer :: sum(8);        // sum runs at compile time
```

Annotation calls — type-producing procedures used in `type` position — also
run during checking:

```ko
PairU64 :: PairOf(u64);                 // PairOf runs at compile time
Player :: struct { score: ScoreType() } // ScoreType() runs at compile time
```

Any procedure called from these contexts is executed by the IR evaluator,
with the checker's loop budget. No marker is needed — the *context* makes it
compile-time. This is the Zig-like inference: the compiler is smart about it
because the use site demands a constant.

### 2.2 `comptime <expr>` — explicit folding anywhere

```ko
seed := comptime {
    v: u64 = 0;
    for i in u64(1)..u64(6) { v += i; }
    v
};
```

The operand (expression or block with a tail value) is checked in a
compile-time context (type values allowed, no enclosing return/loop state),
evaluated during checking, and folded to a literal. Scalars
(integers, booleans, floats) and strings fold today; aggregate results are
`UnsupportedIrOperation` at lowering (use a named constant instead, whose
initializer is re-lowered per reference). An operand that references
enclosing locals cannot be lifted into a synthetic compile-time procedure
and does not fold (see §6).

`comptime` is a contextual word, not a keyword: a variable actually named
`comptime` still works wherever the next token cannot start an operand
(`x := comptime;`, `comptime.foo`, …).

### 2.3 `comptime { ... }` statements

A comptime block in statement position executes during checking **when it is
self-contained** (references no enclosing locals): the checker evaluates it
once, marks the statement in the constants table, and IR lowering compiles
it away. This is where generation from ordinary code goes:

```ko
comptime {
    emit_source("greeting :: \"hi\";");
}
```

When the block references enclosing locals, it is assumed to belong to
build/handler code (which already runs at compile time by dispatch): it
lowers inline and executes when the enclosing procedure is dispatched.
That split is deliberate — a runtime procedure's comptime block cannot
capture runtime locals that do not exist at compile time.

`emit_source` inside a comptime statement works in build contexts (the
checker host carries generation there). In a plain runtime check it fails
with a constant-execution diagnostic: generation needs the pipeline.

### 2.4 `comptime name :: (...) -> T { ... }` — comptime procedures

A procedure declaration marked `comptime` is compile-time-only in effect:
**every call to it folds during checking**, from any context, exactly like
`comptime <call>`:

```ko
comptime seed_of :: () -> u64 {
    v: u64 = 0;
    for i in u64(1)..u64(6) { v += i; }
    return v;
}

main :: () -> u64 { return seed_of(); }   // folds to 15 at compile time
```

Comptime procedure bodies may use type values (`layout_size`,
`record_type_of`, …) even with scalar signatures. The folded value is stored
at the call node; IR emits it as a literal and the AST interpreter
short-circuits to it, so all engines agree by construction. Calling a
comptime procedure from another comptime procedure folds transitively.

### 2.5 Top-level `comptime { ... }` declarations and `build` procedures

At the top level of the entry module,

```ko
comptime {
    // arbitrary compile-time statements, including emit_source(...)
}
```

runs during compilation, after the `build` procedure (in source order among
comptime declarations). This is the inline form of a build body — there is
no need for a separate `build.ko` file to get compile-time side effects.
Comptime declarations dispatch from the entry module and from a separate
`build.ko` (after `build`, entry-module blocks first, source order within
each file); see `docs/BUILD.md` for the placement contract.
Top-level comptime declarations only run when the pipeline runs (see §4);
in a plain single-file check via the library API they are skipped, and any
runtime references to their generated declarations then fail as unknown
names, which is the correct error.

Local declarations may also be marked: `comptime x := expr;` desugars to
`x := comptime expr;`.

## 3. Compile-time types

Type values flow through parameters/results annotated `type`:

```ko
PairOf :: (T: type) -> type {
    return record_type_of("first", T, "second", T);
}
```

Builtins available in type contexts:

- `record_type_of(name, T, ...)` — builds a computed record type from
  ordered field name/type pairs. Identity is structural: the constructor
  expression plus field names/types determine the type. An alias
  (`PairU64 :: PairOf(u64);`) preserves that identity. A written
  `struct { ... }` declaration is nominal and distinct even with identical
  fields. Computed records have layouts and reflection metadata but receive
  **no** `type_decl_checked` event (they have no declaration).
- `optional_type(T)` — constructs `?T`.
- `fallible_type(T)` — constructs `!T`.
- `slice_type(T)`, `pointer_type(T)`, `many_pointer_type(T)`, `array_type(T, n)` —
  construct composite types (interned through the layout pass or the
  checker's type table), enabling computed records with composite fields.
- `layout_size("Name")` — the target size of a named type, usable while
  evaluating computed fields (e.g. choosing a field's type based on another
  type's size). Depending on the layout of the type currently being laid
  out is a `layout_dependency_cycle` error.

Scalar and record type names are themselves type values in these contexts.
Using a type value outside a compile-time context is a
`compile_time_type_required` error.

## 4. The generation pipeline

Generation runs when the entry module declares any of `build`,
`type_decl_checked`, `enum_decl_checked`, or a top-level `comptime` block
— for *every* command (`run`, `check`, `test`, `build`, all native modes),
not just `ko build`. A separate `build.ko` passed to `ko build` may add its
own `build`/handlers on top; on name collisions the separate file wins.

Phases, in order:

1. **Layouts.** Record/enum layouts for the whole graph are computed
   (computed-field type functions run here, via the evaluator).
2. **Build program check.** A synthetic program is assembled from, in
   order: reflection host signatures (see §5), extracted entry-module
   declarations in inline mode (the build closure: `build`, the handlers,
   comptime blocks rewritten as `__comptime_N` procedures, and declarations
   they transitively reference by name; `main` and test declarations never
   join),
   then the separate metaprogram source if any, then `emit_field` /
   `emit_source` declarations. Host signatures the user already declared
   are deduplicated. The build program is checked with the reflection
   host as its constant host.
3. **Dispatch.** `build` runs first, then each top-level `comptime`
   declaration in source order.
4. **Waves.** For each named record, `type_decl_checked(id, field_count)`
   is dispatched; for each named enum, `enum_decl_checked(id,
   variant_count)`. Submissions (`emit_source` strings) are appended to
   their target modules, the graph is rechecked (layouts recomputed,
   metadata rebuilt), and newly declared types get their own events.
   Waves repeat until quiescent, bounded by the generation limits (§7).
   Handler submissions land in the module that owns the declaration
   (`build` and top-level comptime blocks emit into the entry module).
5. **Final check.** The full graph plus generated fragments (and the
   reflection host signatures as a fragment, so runtime reflection calls
   resolve as externals) is checked as the runtime program. Generated
   declarations are ordinary declarations from here on.

Inline-mode constraints, all consequences of phase 2:

- Build/handler helpers must not reference generated declarations (they do
  not exist yet when the build program is checked).
- Build/handler signatures must not use cross-module record types (the
  build program has no import graph) — hence the local `Builder` in the
  examples. A separate `build.ko` has the same constraint for its own
  annotations.
- A runtime procedure named `build` in the entry module is therefore
  reserved for the pipeline.

### Lifecycle semantics

The pipeline is a fixed-point process with deterministic order:

- **Generated types get events.** A handler submission that declares a new
  named record/enum re-enters checking in the next wave and dispatches its
  own `type_decl_checked`/`enum_decl_checked` event then — handlers can
  build on handlers, in waves. Computed records never get an event (they
  have no declaration).
- **Handlers only see finished types.** Layouts and reflection metadata for
  the whole graph are complete before `build` runs; dispatch happens
  against checked types, never partially laid-out ones. A type submitted
  in wave *n* is fully laid out at the wave's recheck before its event in
  wave *n+1*.
- **Cycles terminate as errors, not hangs.** Constant/signature/layout
  dependency cycles are diagnosed (`constant_cycle`, `signature_cycle`,
  `layout_dependency_cycle`); runaway generation hits the wave/submission/
  byte limits and reports `GenerationLimitExceeded` at the generating
  site. There is no caching or incrementality: every compilation
  re-executes the pipeline from scratch.
- **Deterministic.** Per wave, records dispatch in declaration order, then
  enums; submissions apply in emission order. The build program has no
  host IO (its only services are reflection lookups and `emit_*`), so
  generation is a pure function of the checked program and target layout.
- **ID stability.** Named-type ids are stable across waves (the graph is
  append-only; ids follow declaration order). Computed-record ids are
  *not* stable across waves — they are offset by the current named count,
  which grows when later waves add named types — so handlers must not
  cache computed ids across waves. See `docs/DESIGN_DECISIONS.md` D2.
- **Diagnostics point at the generating code**: fragment index and offset
  within the fragment, plus the `emit_source` call site (`generated here`).

## 5. Reflection services

Two families of host procedures exist. Signatures are the ones in
`host_signatures` in `src/reflection.zig`.

**Runtime lookups** (callable from compiled programs; implemented by the
interpreter host, the direct x86-64 backend, and — via the same host
services — during build dispatch):

| Procedure | Result |
| --- | --- |
| `find_type(name)` | `?u64` host TypeId, `none` if unnamed/unknown |
| `type_name(id)`, `field_name(id, i)`, `variant_name(id, v)` | `string` |
| `type_size(id)`, `type_alignment(id)`, `enum_size(id)` | `u64` |
| `field_count(id)`, `field_offset(id, i)`, `field_size(id, i)`, `field_type(id, i)` | `u64` |
| `record_type()` | first record TypeId (11) |
| `pointer_pointee(id)`, `slice_element(id)` | related TypeId |
| `enum_type(index)` | TypeId of the index-th enum |
| `enum_tag_type(id)`, `enum_payload_offset(id)` | `u64` |
| `variant_count(id)`, `variant_field_count(id, v)` | `u64` |
| `variant_field_offset(id, v, i)`, `variant_field_type(id, v, i)` | `u64` |
| `wrapped_payload_type(id)`, `wrapped_payload_offset(id)` | `u64` |
| `type_tag(id)` | `?u64` tag type id, `none` if untagged |
| `failure_payload_type(id)` | `?u64` (`string` for fallibles) |
| `is_integer_type(id)`, `is_float_type(id)`, `is_signed_integer_type(id)`, `is_unsigned_integer_type(id)` | `bool` numeric kind predicates |
| `is_bool_type(id)`, `is_string_type(id)`, `is_record_type(id)`, `is_enum_type(id)`, `is_optional_type(id)`, `is_slice_type(id)`, `is_array_type(id)`, `is_pointer_type(id)` | `bool` kind predicates |
| `array_element(id)` | element TypeId of an array type |
| `variant_field_name(id, v, i)` | `string` payload field name |
| `type_module(id)` | owning module index of a type (`u64`; native on x86) |
| `module_import_name(from, to)` | `?string` alias under which module `from` imports module `to` (`""` if same, `none` if not imported; interpreter-host only) |

Ids are host `TypeId` backing values: primitives and records are sequential,
enums/pointers/slices/arrays/wrappers live in their category ranges
(`enum_type(0)` is `0x4000_0000`), and `"string"` is `TypeId.string`.
Compare ids for *identity* (two fields of the same type, a field whose type
is this record), but ask kind questions semantically — `is_integer_type(id)`
rather than `id == 5 || id == 8` — so handlers don't encode backing values.
Kind-mismatched or out-of-range lookups are `InvalidHostCall` in the
interpreter; on the direct backend they trap with `invalid host call`
(these signatures have no error channel). The LLVM backend does **not**
define these natively — programs using runtime reflection link only on
the interpreter and direct backend today.

**Build-time services** (only meaningful while the pipeline runs):

- `emit_source(source)` — submit module-scope declarations.
- `emit_field(id, index)` — appends a `+ field_size(id, index)` term to the
  synthetic `generated_field_bytes` procedure the pipeline accumulates.
- `compile_error(message)` — fails compilation with `message`, attributed
  to the calling site (the `@compileError` analogue, for rejecting
  unsupported types/shapes in handlers).

Ordinary constant evaluation **cannot** submit declarations: calling
`emit_source` from a named-constant initializer is an error (there is a
regression test pinning this). Generation belongs in `build`, handlers,
or comptime blocks/statements.

## 6. Evaluation rules and limits

- Everything compile-time runs on the IR interpreter with a shared loop
  budget (`loop_iterations`, default 10,000,000) across a whole compilation.
- Named-constant evaluation detects cycles (`constant_cycle`) and caps
  dependency depth (256).
- Generation is bounded: `generation_waves` (64), `submissions` (16,384),
  `generated_bytes` (16 MiB) — exceeding any is a `GenerationLimitExceeded`
  diagnostic attributed to the generating site.
- Comptime contexts (`comptime` expressions, comptime procedure bodies,
  constant initializers, annotations) allow type values and reset
  return/loop/defer state, mirroring named-constant evaluation.
- A comptime expression that references enclosing locals is not lifted and
  does not fold: IR lowering rejects it (`UnsupportedIrOperation`), so
  comptime expressions are for self-contained computation (or for calling
  comptime procedures). Comptime *statements* referencing enclosing locals
  lower inline instead — correct in build/handler code, where dispatch is
  already compile-time execution, and the documented escape hatch there.
- Folded values in IR are currently scalars and strings. Aggregate
  constants referenced by name are *re-lowered from their initializers*
  at each use (copy semantics), so records/slices as constants work
  through named constants even though a bare `comptime { ... }` returning
  one does not fold.

## 7. Worked example

`examples/inline_meta/main.ko` uses every form in one file:

- `Player.score`'s type is chosen by `ScoreType()` from `layout_size("Seed")`.
- `PairU64` is a computed record via `record_type_of`.
- A top-level `comptime {}` block finds primes by trial division and emits
  `primes()`.
- `type_decl_checked` generates `describe_Point`/`describe_Player` by
  inspecting field names/types (integer fields via `is_integer_type`;
  the optional field is skipped because its type is a wrapper, not an
  integer).
- `enum_decl_checked` emits `color_variant_count`/`color_pair_fields` and
  a generated `color_name` procedure (one match arm per variant, built
  from `variant_name`/`variant_field_count`), with its `emit_source`
  wrapped in a `comptime {}` statement.
- `main` calls the `comptime`-marked `seed_of()` (folded at its call site)
  and the generated procedures; total `2353` on every engine.

`examples/metaprogramming_showcase` is the same program in the classic
split form (`build.ko` holds the build proc and handlers), kept as the
reference for the separate-file style. `examples/reflection` is the
runtime-lookup consumer.

## 8. Tooling notes

- The editor Tree-sitter grammar covers all forms above (declarations,
  expressions, statements) and is regenerated with `tree-sitter generate`.
- `ko ast` dumps comptime nodes like any other declaration.
- The Neovim `:KoBuild` (LLVM) vs `:KoBuild!` (direct) split matters for
  runtime reflection today (§5): use direct for reflection programs.
