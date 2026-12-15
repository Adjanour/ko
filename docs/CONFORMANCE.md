# Conformance suite

The conformance corpus under `conformance/` describes *the language*, not
any one compiler implementation. It is the contract both the experimental
compiler (`parser/full-implementation`) and the rewrite on `main` are
evaluated against: transfer the knowledge, not necessarily the code.

## Case format

Every case is a single `.ko` file whose first expectation comment declares
the outcome:

```ko
// EXPECT: run 42
main :: () -> u64 { return 42; }
```

Expectation kinds:

| Declaration | Meaning |
| --- | --- |
| `// EXPECT: run <int>` | `main` returning `<int>` (i128 decimal; cases return `u64` by convention) |
| `// EXPECT: trap [stderr]` | Runtime trap; optional exact stderr text after `trap` |
| `// EXPECT: reject` | Compile-time rejection (`SemanticError`) |

Categories mirror language areas: `syntax`, `types`, `arithmetic`,
`ownership`, `lifetimes`, `control-flow`, `pattern-matching`, `modules`,
`comptime`, `reflection`, `specialization`, `diagnostics`, `runtime`.
Add a case by dropping a file into the matching directory with an
`EXPECT` header; no registration needed (the runner walks the tree —
new categories must be added to the runner's category list in
`src/x86_backend.zig`).

## Runner (experimental branch)

`src/x86_backend.zig` test "conformance corpus agrees across interpreter
and direct backend" walks `conformance/<category>/*.ko` and checks each
case on **two engines**: the AST interpreter (`Program.run`) and the
direct x86-64 backend (emit → `zig cc` link → execute). IR-interpreter
and LLVM agreement for the same semantics is covered by the differential
corpus in `src/llvm_backend.zig` and the arithmetic differential tests;
reflection/pipeline cases (`comptime`, `reflection`, multi-file
`modules`) need the generation pipeline (`compileGraph`) and are **not
yet** in this runner — cases there currently use only single-file
programs whose outcomes don't need the pipeline (e.g. a comptime-folded
constant, a `compile_error`-free rejection). Extending the runner to the
pipeline and to multi-file module cases is future work, tracked here so
the gap is explicit rather than silent.

## Adding cases

- Prefer the smallest program that isolates the behaviour.
- Negative cases (reject/trap) are first-class: rejecting an invalid
  program correctly matters as much as executing a valid one.
- If a case exposes an engine disagreement, fix the engine — the corpus
  is the specification, test expectations are not adjusted to match bugs.
- Semantics disputes are settled in `docs/DESIGN_DECISIONS.md` first;
  the corpus follows the decision.
