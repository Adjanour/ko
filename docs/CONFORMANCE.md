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
| `// EXPECT: output <int\|-> stdout="<escaped>"` | Exact program stdout (escapes `\n` `\t` `\r` `\\` `\"`); `-` skips the return-value check |
| `// EXPECT: trap [stderr]` | Runtime trap; optional exact stderr text after `trap` |
| `// EXPECT: reject` | Compile-time rejection (`SemanticError`) |

Optional suffixes on `run`/`output`/`trap`: `args=a,b,c` passes
comma-separated string arguments to `main`'s parameters (arguments may
not contain spaces or commas). Fallible `main` (`-> !u64`) is supported:
the payload is the compared value on every engine.

Categories mirror language areas: `syntax`, `types`, `arithmetic`,
`ownership`, `lifetimes`, `control-flow`, `pattern-matching`, `modules`,
`comptime`, `reflection`, `specialization`, `diagnostics`, `runtime`.
Add a case by dropping a file into the matching directory with an
`EXPECT` header; no registration needed (the runner walks the tree —
new categories must be added to the runner's category list in
`src/x86_backend.zig`).

## Runner (experimental branch)

`src/x86_backend.zig` test "conformance corpus agrees across interpreter
and direct backend" discovers cases by walking `conformance/<category>/`:
single `.ko` files, and directories containing `main.ko` for multi-file
(module/`ko.deps`) cases. Every case runs through the full generation
pipeline (`reflection.compileGraph`, with `ko.deps` discovery) on four
engines: the AST interpreter, the IR interpreter (`Image.runViaIr`), the
direct x86-64 backend (image → IR → object → `zig cc` link → execute),
and the LLVM backend (image → IR → LLVM text → `zig cc` link → execute).
The LLVM leg skips cases that call runtime reflection procedures —
those host procedures are undefined symbols on LLVM by design.

Case conventions for the runner: the oracle is the return value
(printed by the native shim, so native stdout expectations append
`"<value>\n"` to the program's own output) and/or captured stdout.
Interpreter legs capture stdout through the runtime file host; `args=`
values are passed as string parameters to the interpreters and as argv
to the native executables. `reject` accepts `SemanticError` or
`CompileError` from the pipeline.

## Adding cases

- Prefer the smallest program that isolates the behaviour.
- Negative cases (reject/trap) are first-class: rejecting an invalid
  program correctly matters as much as executing a valid one.
- If a case exposes an engine disagreement, fix the engine — the corpus
  is the specification, test expectations are not adjusted to match bugs.
- Semantics disputes are settled in `docs/DESIGN_DECISIONS.md` first;
  the corpus follows the decision.
