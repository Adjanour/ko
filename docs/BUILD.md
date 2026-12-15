# Kō build features: `build`, handlers, and `build.ko`

Kō has no make system and no separate build language. Building is part of
compilation: the *build program* — ordinary Kō procedures named `build`,
`type_decl_checked`, and `enum_decl_checked`, plus any helpers they call —
runs during compilation on the IR interpreter, inspects the checked type
tables through reflection host services, and submits new declarations with
`emit_source`. This document specifies where build code may live, how it is
invoked, what it may and may not reference, and what is deliberately not a
feature. For the compile-time model underneath (when code runs, `comptime`
forms, type values, evaluation budgets) see `docs/COMPTIME.md`; this file is
the build-facing contract.

## 1. You usually do not need a build file

Most programs need no build step at all, and constants never need a marker:

```ko
seed :: compute_seed();        // a named constant: evaluated during checking
total := comptime { 1 + 2 };   // only needed to force a non-constant context
```

Named constants and annotation calls (`PairOf(u64)` in type position) are
compile-time-evaluated by the same machinery whether or not you write
`comptime` anywhere — the *use site* demands a constant, so the compiler
evaluates it. The `comptime` marker exists for the cases the context does
not already decide: forcing evaluation inside a runtime procedure
(`comptime <expr>`, `comptime name :: …` procedures), and generation side
effects. See `docs/COMPTIME.md` §2.

## 2. Two placements for build code

### Inline (preferred for single-module programs)

Declare `build`, the handlers, their helpers, and top-level
`comptime { … }` blocks directly in the entry module
(`examples/inline_meta/main.ko` uses all of them in one file). Presence of
any of these names in the entry module opts **every** command — `run`,
`check`, `test`, `build`, `--emit-ir`, both native backends — into the
generation pipeline. No extra file, no special command.

### `build.ko` (separate file)

Pass a second file to `ko build`:

```sh
ko build main.ko build.ko
```

The build file holds `build` and/or the handlers (and helpers). Use it when
the build logic is large, shared, or should stay out of the entry module.
Top-level `comptime { … }` declarations in `build.ko` now dispatch too,
after `build` and after any inline entry-module comptime blocks, in source
order within each file. When both placements declare a name, the separate
`build.ko` declaration wins; inline declarations the metaprogram already
declares are skipped.

A third, older form splits declarations from runtime code:

```sh
ko build declarations.ko build.ko main.ko
```

(examples/metaprogramming). It remains supported; prefer the two forms
above for new code.

An empty `build :: () {}` in `build.ko` is still meaningful: it opts the
program into the pipeline, which is what makes the runtime reflection
lookup procedures callable (examples/reflection). Programs with no build
needs should have **no** build file — single-path `ko build main.ko` or
plain `ko run main.ko` is the whole story.

Reserved names in the entry module: `build`, `type_decl_checked`,
`enum_decl_checked` are taken by the pipeline when present. A runtime
procedure you meant as ordinary code cannot be named `build` in the entry
module.

## 3. The build program contract

The build program is a **single self-contained source** assembled by the
compiler, in this order:

1. Reflection host signatures (minus any the user already declared —
   redeclaring a host signature yourself is allowed and deduplicated).
2. Inline extractions from the entry module: the *build closure* — `build`,
   the handlers, top-level `comptime {}` blocks (rewritten as synthetic
   `__comptime_N` procedures), and declarations they transitively reference
   by name. Runtime-only declarations never join (their annotations may
   mention imported types the build program cannot resolve); `main` and
   test declarations never join either.
3. The separate metaprogram source (`build.ko`), with its comptime blocks
   likewise rewritten and blanked out of the text.
4. `emit_field` / `emit_source` signatures, if not user-declared.

Consequences, all verified behaviour:

- **No imports.** The build program is checked without an import graph:
  `import std.strings;` in `build.ko` does not resolve (record annotations
  from other modules fail as unknown types). Bring the helpers you need
  into the file (the local `Builder` in examples/metaprogramming_showcase
  is the pattern) or keep build helpers' annotations to scalars/strings.
- **No generated declarations.** Build helpers cannot reference code that
  `emit_source` will later submit — it does not exist yet when the build
  program is checked. Generated names become visible only in the final
  runtime check.
- **Host signatures the user redeclared win**, and are not duplicated.

## 4. Dispatch and submission

Order: `build` runs first, then top-level `comptime {}` declarations in
source order (entry module, then build file), then handler waves:
`type_decl_checked(id, field_count)` per named record and
`enum_decl_checked(id, variant_count)` per named enum. Each submission is
parsed and checked; newly declared named types dispatch their own events;
waves repeat until quiescent. Computed records (from `record_type_of`)
get layouts and reflection metadata but no declaration event.

Submission destinations: `build` and top-level comptime blocks emit into
the entry module (module zero; in the three-file form, the declarations
file); a handler emits into the module owning the declaration it was
dispatched for. Submitted text must be complete module-scope declarations.
Generated fragments use their destination module's names — a handler for a
type in module M may generate code that mentions M's types unqualified.

`emit_source` is a build-time-only service. Calling it from ordinary
constant evaluation is an error (pinned by regression test); generation
belongs in `build`, handlers, and comptime blocks/statements.

## 5. Limits

Generation is bounded (defaults in `CompileLimits`, `src/reflection.zig`):

| Limit | Default | Meaning |
| --- | --- | --- |
| `generation_waves` | 64 | handler/submission rounds |
| `submissions` | 16,384 | total `emit_source` calls |
| `generated_bytes` | 16 MiB | total submitted source |
| `loop_iterations` | 10,000,000 | shared compile-time loop budget |

Exceeding a limit is a `GenerationLimitExceeded` diagnostic attributed to
the generating site (`generated here` in the output), never a silent
truncation. Compile-time evaluation of constants/annotation calls shares
the loop budget across one compilation.

## 6. Diagnostics

Build-program errors are reported against `build.ko` (or the entry file,
for inline code) with the metaprogram offset preserved. Errors inside
generated fragments report the fragment index, the error within the
fragment, and the `emit_source` call site that produced it. Layout-phase
failures in the entry graph are reported against the entry file.

## 7. Examples map

| Example | Placement | What it shows |
| --- | --- | --- |
| `examples/inline_meta` | inline | build-block comptime, handler comptime statement, comptime proc, `layout_size` field choice, generated enum-to-string |
| `examples/metaprogramming_showcase` | `build.ko` | the classic split form; trial-division prime search in `build`, per-type generation in handlers |
| `examples/metaprogramming` | three-file | declarations/build/runtime split; handler generating into the types module |
| `examples/reflection` | empty `build.ko` | pipeline opt-in solely to enable runtime reflection lookups |
| everything else | none | single-path `ko run` / `ko build main.ko`; no stub build files |

## 8. Editor workflow

Neovim `:KoBuild`/`:KoBuild!`/`:KoRun!` pass a sibling `build.ko` only when
one exists beside the current file; otherwise they use the single-path
form, which also covers inline-metaprogramming files. See
`editor/README.md`.

## 9. Deliberately not features (current spec)

These are non-goals or open design questions, **not** implemented — listed
here so the current contract stays honest:

- **No build steps / shelling out.** There is no way for build code to run
  external commands, read arbitrary host files, or link foreign objects.
  Build code computes declarations from the checked program; that is all.
  (Runtime programs have `std.io` file access; build code does not.)
- **No caching or incrementality.** Every compilation re-runs the pipeline
  from scratch. If build times ever matter, a content-hash cache of
  generated fragments is the intended direction, not a make-like graph.
- **No package build hooks.** `ko.deps` dependencies are vendored by path
  (§20 of LANGUAGE.md); a dependency cannot ship its own `build` that runs
  for importers. Generation happens only from the entry module and its
  optional `build.ko`.
- **No cross-module build-program types.** Until the build program gains
  an import graph, build/build.ko annotations stay scalar/string-only and
  helpers are duplicated locally. Lifting this is a compiler change, not a
  usage workaround.
