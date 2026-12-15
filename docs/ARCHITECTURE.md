# Compiler architecture (rewrite foundations)

Responsibilities and invariants for the from-scratch rewrite on `main`.
The experimental branch (`parser/full-implementation`) is a behavioural
reference, not the architectural template: its zone violations (global
emitter state, whole-program rechecking, synthetic build-program
extraction by text) are known debt, catalogued here so the rewrite does
not inherit them by accident.

## Components and invariants

| Component | Responsibility | Invariant |
| --- | --- | --- |
| Source management | Files, spans, modules, diagnostic provenance | Every span resolves to exactly one source location; provenance survives generation (cf. F4 chunk remapping) |
| Tokenization | Source bytes → tokens | Total, span-exact, no backtracking surprises |
| Parsing | Tokens → data-oriented AST | Stable node identities; grammar and parser cannot diverge silently (cf. bare-block F3) |
| Name resolution | Stable declaration identities, semantic dependencies | Dependencies discovered semantically (AST references), never by identifier spelling in text (cf. build-closure fix) |
| Type system | Interning, identity, inference, checking | Equivalent constructed types have canonical identities under the stated equivalence (nominal vs structural, D2); IDs are never backing-store indices exposed to programmers |
| Compile-time execution | Staged computation, reflection, specialization | Availability, effects, cycles and limits are explicit; deterministic ordering; diagnostics owned by the diagnostic (D3) |
| Ownership analysis | Reference validity, lifetimes, escapes | Independent of metaprogramming; generated code checked by the same rules |
| Typed IR | Target-independent program semantics | Every op has defined semantics incl. traps; backends preserve them (cf. shift-overflow fixes) |
| Optimization | Semantics-preserving transforms | Trap/overflow behaviour is observable semantics, not to be optimized away differently per backend |
| Machine lowering | Layouts, ABI, instruction selection | No hidden state between compilations; per-compilation context objects |

## Cross-cutting invariants

- **Declaration identity** is stable for the whole compilation and does
  not depend on emission order of generated fragments beyond append-only
  growth (named IDs stable across waves; computed IDs documented
  unstable — D2). A rewrite should ideally make computed IDs stable too
  by interning structurally (the anonymous-record cache is the model).
- **Compilation context**: all mutable state lives in a per-compilation
  context object. The experimental emitter uses file-scope globals
  (`refl_*_off` in `x86_backend.zig`) — acceptable for a single-threaded
  CLI, not for a persistent compiler service.
- **Type checking ↔ layout ↔ compile-time execution are interdependent**
  (computed fields need evaluation; evaluation needs layouts; layouts
  need signatures). The dependency model should be explicit (phases with
  defined fixpoints and cycle diagnostics) rather than the experimental
  branch's interleaved passes.
- **Diagnostics** own their payloads (strings freed with the diagnostic),
  carry generation provenance, and never reference freed arenas.

## What to reuse from the experimental branch

- ABI decisions and instruction-encoding techniques (x86 emitter, LLVM
  text shapes, trap discipline) — selectively, after review.
- The conformance corpus and differential-test methodology wholesale.
- Reflection service *semantics* (kind predicates over raw IDs), not the
  raw-ID exposure itself.
