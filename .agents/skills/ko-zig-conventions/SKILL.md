---
name: ko-zig-conventions
description: Apply Kō's Ghostty-inspired Zig engineering conventions when implementing, reviewing, refactoring, naming, documenting, testing, or organizing compiler and systems code. Use for Zig source, subsystem boundaries, resource ownership, data-oriented representations, diagnostics, and compiler correctness. Not a specification of the Kō guest language.
---

# Kō Zig engineering conventions

## Workflow

1. Read the repository's AGENTS.md (if present), relevant architecture and language contracts, and nearby implementation/tests. Check the pinned Zig version and available build steps. Treat the current branch as authoritative for its architecture; the experimental branch is evidence, not a template to copy blindly.
2. Read `references/conventions.md` for concrete naming, layout, memory, testing and review conventions. For examples of upstream inspiration and Kō-specific adaptations, see `references/sources.md`.
3. Identify the domain concept, its owner, invariants, lifetimes, and smallest appropriate API before editing. Prefer direct, concrete code. Extend an existing subsystem rather than introduce a generic abstraction without a real need.
4. Implement the smallest coherent change. Use explicit allocators, typed handles when useful, tagged unions for alternatives, and narrow visibility. Preserve established AST/token names unless changing their semantics intentionally. Do not add layers or reorganize unrelated files for stylistic reasons.
5. Add focused tests, including a failing regression before a bug fix where feasible. For semantic changes, compare all supported execution paths and test failure behavior. Format touched Zig files and run relevant tests; expand to the full suite for cross-cutting compiler changes. Verify actual commands from build.zig or project instructions; don't assume test-filter support.
6. Report changed behavior, invariants, tests actually run, and unresolved issues. Never claim tests passed when they were not executed. Update the language contract or design record only when the intended behavior changes.

## Rules to apply

- Files representing one principal type use PascalCase (`Ast.zig`, `TypeTable.zig`); namespace/algorithm modules use lowercase snake_case (`tokenizer.zig`, `constant_eval.zig`). Do not mechanically rename existing files. Functions use lowerCamelCase; types use PascalCase; locals, fields, enum cases use snake_case. Keep token names lexical and IR operation names semantic.
- Use domain names, not vague architectural suffixes. Prefer concise established vocabulary (`alloc`, `node`, `span`, `ty`, `lhs`, `rhs`) with explicit units and roles where ambiguity matters.
- Let subsystems grow naturally. Introduce a small explicit facade only when several callers need a stable public surface. Default to private declarations; no blanket re-export. Keep backend- and target-specific details at their boundary.
- Make ownership visible. Pair init/deinit and create/destroy appropriately; install errdefer immediately after fallible acquisition. Borrowed data, arena lifetimes and handle invalidation must be documented. No new mutable module globals for compilation state. Use assert for proven internal invariants, diagnostics/errors for bad external input.
- Favor readable control flow, exhaustive switches, guard clauses and meaningful local names. Do not conceal work behind speculative generic helpers. Data-oriented structures are justified by access patterns, memory cost, and measurement rather than fashion.
- Module comments explain purpose; API/field comments describe contracts; implementation comments explain nonobvious reasons, tradeoffs and constraints. Avoid restating the next line. Record nontrivial decisions in the project design log.
- Keep unit and regression tests next to the implementation; language-level acceptance cases belong in a shared conformance corpus when available. Test boundaries, traps, diagnostics, determinism and allocation failure where applicable.
- Apply Zig conventions to host code only. Kō source naming and syntax follow the Kō language specification and its own conventions.

## Review mode

When asked to review, prioritize semantic correctness, safety, ownership, error handling, backend consistency and maintainability over style. Provide precise file/line references, concrete evidence or a proposed reproduction, severity, and the smallest useful fix. Separate confirmed defects from hypotheses and preferences. Do not modify code unless requested.
