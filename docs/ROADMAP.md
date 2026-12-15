# Roadmap

Milestones are dependency-ordered, not calendar deadlines. The roadmap
says where the project is going; `HANDOFF.md` says where it currently is.

- **M0 — Experimental reference checkpoint.** ✅ Done: Phase 1
  consolidation (shift-overflow traps on both native backends,
  cross-engine arithmetic conformance, float formatting boundaries,
  JSON non-finite handling, signed hash keys, diagnostic ownership),
  tagged `experimental-checkpoint-1`.
- **M1 — Independent conformance corpus.** In progress: 42 cases across
  13 categories (incl. multi-file `modules` with `ko.deps`, `reflection`
  runtime-lookup/handler/`compile_error` cases, argv/stdout/fallible-main
  cases) run through the full pipeline on four engines (AST interpreter,
  IR interpreter, direct x86, LLVM). Next increments: wider per-category
  coverage (diagnostic kinds/spans, import cycles, more escape shapes).
- **M2 — Rewrite foundations.** Source management, AST, declaration
  identities, types, dependencies — per `ARCHITECTURE.md` invariants.
- **M3 — Core language execution.** Procedures, aggregates, control
  flow, ownership, typed IR.
- **M4 — Native execution.** Correct code generation, ABI, differential
  validation against the conformance corpus.
- **M5 — Programmable compilation.** Compile-time execution, reflection,
  type construction, specialization (semantics in `COMPTIME.md`).
- **M6 — Systems programming validation.** Data-structure library from
  generated specializations (hash map, `examples/datastructures` Vec/Set/
  Queue done); tokenizer done (`examples/tokenizer`, returns `[]Token`
  streams); parser → bytecode VM → binary protocol are the successive
  Kō-written systems still ahead (see `EXPERIMENTS.md`).
- **M7 — Self-hosting feasibility.** Evaluate remaining gaps once M6
  programs exist; no premature deadline.

Deferred deliberately (revisit only on demonstrated need): quoting/
hygienic macros, dedicated generic syntax, computed-record events,
caching/incremental compilation, package ecosystem, additional target
architectures, optimization passes beyond semantics-preserving cleanup.
