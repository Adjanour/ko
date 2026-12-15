# Kō design decisions

Decisions record *why* a mechanism was chosen over alternatives, with the
evidence that forced the choice. Experiments and measurements live in
`docs/EXPERIMENTS.md`; the language contract lives in `docs/LANGUAGE.md`,
`docs/COMPTIME.md`, and `docs/BUILD.md`.

## D1. Generic specialization: event-driven vs explicit (deferred)

**Question.** How should `HashMapOf(string, u64)`-style generic
instantiations get their procedures?

- **Model A (event-driven):** computed records dispatch
  `type_decl_checked` like written ones; handlers specialize automatically.
- **Model B (explicit):** a `comptime { GenerateHashMap(string, u64); }`
  block generates type + procedures together, programmer-directed.

Evidence so far: derivation-style generation (serializers, equality,
enum-to-string) works beautifully event-driven — the type exists first,
behaviour follows. Construction-style generation (a map type that exists
*in order to* have operations) fits explicit invocation better:
discoverability and control are higher, lifecycle is simpler.

**Decision: Model B adopted for construction-style generics** (actual
generic hash table in `examples/hashmap`: `generate_map` emits each
instantiation explicitly, keyed by concrete type names, with
`compile_error` for unsupported keys). Event-driven derivation (Model A)
remains the serializer pattern. Type constructors
(`slice_type`/`pointer_type`/`many_pointer_type`/`array_type`) were then
implemented anyway (they enable `HashMapOf(K, V)` as a computed type —
the hashmap storage type is now computed, methods still explicit);
computed-record events remain unimplemented pending a demonstrated need.
D2's ID-stability semantics are defined regardless, as handlers already
rely on named-id stability across waves.

## D2. Reflection ID stability across waves (defined)

Host `TypeId`s are assigned by declaration order during each layout pass.

- **Named types: stable across waves.** The graph is append-only
  (submissions append fragments; handwritten declarations never reorder),
  so a named record/enum keeps its id for the whole compilation. Handlers
  may capture named ids (e.g. via `emit_field`'s accumulated terms) and
  rely on them in the final program. Pinned by test "named type ids are
  stable across generation waves".
- **Computed records: not stable across waves.** Their ids are offset by
  the current named-record count, which grows as later waves add named
  types. Handlers must not cache computed ids across waves; within one
  wave (and in the final program) they are consistent.
- Ids handed to runtime code always come from the final tables, so
  runtime behaviour is unaffected either way.

## D3. `compile_error` message ownership

The diagnostic owns its message: copied into the compilation's backing
allocator at report time and freed by `GeneratedDiagnostic.deinit` after
printing (CLI printers do this). The generation arena cannot be used —
it is freed on the error path before the caller prints. (An earlier
page-allocator version leaked per failure; acceptable for a short-lived
CLI but wrong for a persistent compiler service.)

## D4. Bare blocks are statements (superseded)

Originally the Tree-sitter grammar listed `$.block` as a statement while
the real parser rejected bare blocks, and the decision was to align the
grammar to the parser. Superseded: bare blocks are now implemented
end to end (parser statement + block-expression primary, checker
scoping, IR lowered scopes with per-block defer frames, interpreter
block frames), because generated-code scoping with `if true { ... }`
served poorly and real programs (the tokenizer/data-structure
experiments) want plain lexical scopes. The Tree-sitter grammar lists
`$.block` as both a statement and an expression again, in sync.

## D5. Inline diagnostic source mapping (chunk remapping)

Inline extraction concatenates entry declarations into the build program,
so build-program offsets ≠ entry offsets (F4). Chosen fix: record
per-declaration `(build_offset, entry_offset, len)` chunks at extraction
time and remap generation sites (and build-check diagnostics) into entry
coordinates, flagged on the diagnostic. Separate `build.ko` diagnostics
keep the existing exact mechanism (metaprogram text is contiguous).

## D6. Build closure by AST references, not text

Closure extraction originally scanned declaration *text* for whole-word
name mentions. That over-approximates: a name in a comment or string
literal dragged runtime-only declarations (with import-dependent
annotations) into the import-less build program and broke unrelated
programs. Replaced with AST reference collection (identifier spellings +
named-type last segments per declaration subtree). Over-inclusion is now
limited to genuine syntactic references.

## D7. Float formatting: shortest round-trip in stdlib

`std.strings.append_f64` tries fractional precisions 0–17 (scaled-integer
formatting) and keeps the first that parses back to the identical `f64`;
magnitudes that overflow the scaled `u64` fall back to chunked integer
digit emission. No exponent notation. This unblocked serializer float
support (F11). Known limits: shortest-roundtrip is only as exact as
`parse_f64`'s accumulation; values ≥ 2^64 print integer-only
approximations in the fallback path.

## D8. Code-generation ergonomics are three problems, not one

F12 originally filed all string-building pain as "fundamentally
difficult". Split classification (adopted):

| Problem | Class |
| --- | --- |
| Deciding what code to generate | Fundamentally difficult |
| Identifier collisions in generated code | Tooling/language design |
| Escaping generated source strings | Representational friction |
| Repetitive syntax assembly | Expressible but awkward |
| Diagnostic provenance | Compiler engineering (F4/D5) |

Quotation/structured AST construction remains postponed until further
experiments show the awkwardness, not the difficulty, is the bottleneck.

## D9. Capture-syntax mitigations (adopted + accepted tradeoffs)

Review of capture (`if opt |v|`, `while next() |v|`) identified costs;
mitigations adopted:

- **Discard capture `|_|`** — presence test without inventing a name
  (parser accepts `_`, resolver doesn't declare it; all engines).
- **Characterization tests** pinning capture-vs-bitwise-or parsing
  (parser lookahead `|ident| {`; Tree-sitter GLR + `prec.dynamic`).
- **While-capture IR lowering** implemented (was interpreter-only;
  native code failed with `UnsupportedIrOperation`).

Accepted without change: binding invisible in `else` (hoist-default
idiom), no destructuring (use `match`), no capture chaining (use
`or return` guards), `|` glyph overload (documented precedence +
lookahead), copy semantics of the binding.

## D10. No `switch` statement; range patterns instead

Asked whether Kō should have a `switch`: decided no. `match` already
covers statement dispatch (block arms), adds value-yielding, payload
binding, guards, and checker-enforced exhaustiveness; a `switch` would
duplicate the mechanism with weaker guarantees (silent missing cases,
fallthrough hazards) and a statement-only form at odds with Kō's
expression orientation. The one genuine gap — threshold/range dispatch —
was closed by adding **range patterns** (`low..high`, exclusive end,
integer/char bounds) to `match`, including integer scrutinees
(previously enum-only). Range patterns don't contribute to exhaustiveness
coverage (a `_` arm is still required over unbounded integer domains),
keeping the coverage algorithm sound without interval arithmetic.
