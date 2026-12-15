# Metaprogramming experiments and friction log

Three experiments run against the existing metaprogramming primitives, in
order, adding language/compiler features only where an experiment proved
necessity. Each friction entry is classified:

- **Fundamentally difficult** — inherent to the problem.
- **Missing primitive** — the compiler lacks a necessary capability.
- **Expressible but awkward** — the capability exists; using it is painful.

## Experiment 1: automatic serialization (`examples/serialize`)

A `type_decl_checked`/`enum_decl_checked` handler pair generates a
`<Type>_to_json` procedure per record/enum, into the type's own module,
using only reflection lookups + `emit_source`. Runtime code calls the
generated procedures; no runtime reflection is involved in the output.

| Case | Result |
| --- | --- |
| Primitive fields (bool/int/string) | Works. Needed semantic predicates (F1) and a `compile_error` for floats (F2, F11). |
| Nested records | Works (`Address` inside `Person`) via `type_name` + naming convention. |
| Optional fields | Works via `is_optional_type` + `wrapped_payload_type` (new predicates, F1). |
| Arrays and slices | Works via `is_slice_type`/`is_array_type` + `slice_element`/`array_element` (array_element was missing, F1). Depth-suffixed temporaries because bare blocks aren't statements (F3). |
| Enums with payloads | Works; needed `variant_field_name` (was missing, F1). Externally-tagged JSON: `{"Pair":{"first":5,...}}`. |
| Recursive types through pointers | Works (`Node.next: ?*Node`); construction must live in arena storage — `&local` chains are (correctly) rejected by the lifetime checker (F7). |
| Unsupported types (float, fallible) | Rejected at compile time with a precise message via the new `compile_error` host procedure (F2). |
| Cross-module records | Works (F6/F8 fixed): `Address` lives in `geo`, `Person` in `model`; the handler qualifies via `type_module` + `module_import_name` (`geo.Address_to_json(...)`) and `compile_error`s if the target module isn't imported. |

Verified identical output (JSON + return 217) on the AST interpreter, LLVM
native, and direct x86. Guest tests in `main.ko`; x86 test in
`src/x86_backend.zig`.

### Bugs this experiment found

- **x86 signed add/sub of negative values trapped as false overflow**
  (zero-extended operands in the 128-bit range check). Fixed with proper
  sign-extension; regression test `signed add and subtract of negative
  values do not trap`. Classification: compiler bug, found only because a
  generated serializer exercised `i64` arithmetic the corpus hadn't.
- (Previous experiment, enum-to-string, similarly found the match-tail
  IR lowering bug — see HANDOFF.)

## Experiment 2: generic hash map (`examples/hashmap`)

The aspirational `HashMapOf(string, u64)` computed type cannot be built
today — there is no `slice_type(T)` (or pointer/array) type constructor
for `record_type_of`, and computed records receive no checked-type
event, so no handler could specialize procedures for them (F9).
**Model B (explicit instantiation) works and is implemented** in
`examples/hashmap`: a compile-time `generate_map(key_ty, val_ty, ...)`
procedure emits a real open-addressing hash table (power-of-two capacity,
linear probing, growth at 70% load with rehash) per instantiation —
`StringU64Map` and `U64StringMap` are both generated and exercised,
including growth past initial capacity. Generated code obeys the normal
ownership pattern (`*Map` copy-out/write-back, arena-backed slices).
Verified interpreted + native (111). See DESIGN_DECISIONS D1.

Hashing initially exposed a language gap (F13): Kō had no bitwise
operators and no wrapping arithmetic (all ops checked), so FNV/splitmix
were inexpressible and a prime-modulus polynomial hash was used instead.
Bitwise operators were then added to the language (see F13 resolution
below) and the example now uses FNV-1a-fold/splitmix-style mixing with
mask indexing, still reducing modulo a prime to stay in checked range
(no wrapping multiply exists).

## Experiment 3: adversarial metaprogramming

Existing test suite coverage (in `src/reflection.zig`) plus additions:

| Attack | Outcome | Where |
| --- | --- | --- |
| Handler generates a type that triggers itself | Bounded by `generation_waves`; `GenerationLimitExceeded` at the generating site | "compile limits stop generation when another wave is required" |
| Handler generates a type whose handler generates more | Bounded likewise; duplicate-name submissions identified by record + submission index | "generated records receive checked-declaration messages in later waves", "a duplicate emitted in a later wave…" |
| Two emitters submit the same declaration | Duplicate diagnostic (build vs handler) | new: "build and handler emitting the same declaration conflict" |
| Generated source has a type error | Fragment index + offset + `generated here` site | "graph build diagnostics keep the generated offset and emission site" |
| Generated procedure violates ownership | Rejected by the normal lifetime checker (`local_reference_escape`) | new: "generated code cannot violate lifetime ownership rules" |
| Metaprogram allocates/loops excessively | Shared loop budget + byte/submission limits, all as attributed diagnostics | limit tests (1518–1605) |
| Unsupported type in handler | Clean `compile_error(message)` at the call site | new: "compile_error reports…" |
| Identical input compiled twice | Deterministic: same result, descriptor/table sizes, file count | new: "identical inputs compile deterministically" |
| Querying an unfinished layout | `layout_dependency_cycle` | "a field type function cannot query its own unfinished record layout" |

Generated code is checked by exactly the same rules as handwritten code —
metaprogramming is not an escape hatch from the safety guarantees.

## Friction log

- **F1 (missing primitive, fixed).** Handlers needed kind questions the
  host couldn't answer semantically: bool/string/record/enum/optional/
  slice/array/pointer kinds, signedness, `array_element`,
  `variant_field_name`. Added as host procedures (interpreter + native
  x86; LLVM undefined by design, as with all runtime lookups).
- **F2 (missing primitive, fixed).** No way to fail compilation with a
  message from a handler. Added `compile_error(message)` (Zig's
  `@compileError` analogue): diagnostic carries the message and the
  generating site; error path only.
- **F3 (grammar divergence, resolved by aligning grammar to parser).**
  Bare blocks were in the Tree-sitter grammar but rejected by the real
  parser. Grammar now matches the parser (DESIGN_DECISIONS D4); generated
  code scopes temporaries with `if true { ... }` + depth suffixes.
- **F4 (compiler bug, fixed).** Inline-extraction generation sites were
  misattributed (single-constant rebasing). Fixed with per-declaration
  offset chunks remapped to entry coordinates (DESIGN_DECISIONS D5);
  inline build-check errors now report exact entry `file:line:col`.
- **F5 (by design).** `&param` is rejected: parameters are immutable
  locals-by-copy. Copy-to-local then address (`e := expr; &e`) is the
  established idiom (cf. `std.mem`). No change.
- **F6 (missing primitive, fixed).** Handlers fire for stdlib types too,
  and fragments land in the std module where user aliases (`strings.`)
  don't exist. Added `type_module(id)` (interpreter + native x86);
  handlers can now filter/qualify by owning module.
- **F7 (by design, with a gap).** Lifetime rules reject `&local` stored
  into other locals and slices of local arrays stored into records;
  arena storage (`fill_slice`) is the sanctioned pattern. Gap: field
  assignment through a slice index (`nodes[0].next = ...`) is not an
  assignment target — whole-element assignment is the workaround.
- **F8 (missing primitive, fixed).** No qualified type names: a handler
  could not name `geo.Address_to_json` from another module. Added
  `module_import_name(from, to) -> ?string` (interpreter host; handlers
  run there) — the serializer now qualifies cross-module calls and
  `compile_error`s when the target module isn't imported (F6/F8 case in
  the case table above now passes with `geo.Address`).
- **F9 (missing primitives, resolved).** `slice_type`/`pointer_type`/
  `many_pointer_type`/`array_type` constructors implemented (layout/table
  interning, computed records accept composite fields, computed aliases
  resolve in annotations via a resolver callback). `HashMapOf(K, V)` now
  exists as a computed type; procedures still come from explicit
  instantiation (Model B, DESIGN_DECISIONS D1) since computed records get
  no checked-type event.
- **F13 (missing primitive, resolved).** Kō initially had no bitwise
  operators and no wrapping arithmetic. Both were added end-to-end
  (tokenizer, parser precedence incl. capture-lookahead disambiguation,
  checker, AST/IR interpreters, both native backends): bitwise ops are
  checked (integer-only, shift counts < bit width, results must fit,
  `>>` arithmetic-for-signed/logical-for-unsigned, left-shift bit loss
  traps via back-shift verification on both native backends); wrapping
  `+% -% *%` (+ compounds) wrap modulo 2^width with no trap. The hashmap
  now hashes with true FNV-1a/splitmix64 in wrapping arithmetic. A
  systematic differential test (interpreter vs direct x86 vs LLVM over
  all int types × ops × signs + trap agreement) covers them and caught
  real divergences during development (x86 int→int cast wrapping,
  x86 wrapping-mul direction, LLVM shift-count narrowing).
- **F10 (compiler bugs, fixed).** Match-tail IR lowering (previous
  experiment) and x86 signed add/sub range checks (this one). Both found
  by generated code exercising paths handwritten examples hadn't.
- **F14 (diagnostic ownership, fixed).** `compile_error` messages are
  owned by the diagnostic (backing-allocator copy freed by
  `GeneratedDiagnostic.deinit` after printing) — no process-lifetime
  leak on repeated failures in a persistent compiler service.
- **F11 (stdlib gap, fixed).** `std.strings` gained `append_f64`
  (shortest-roundtrip precision search; DESIGN_DECISIONS D7);
  serializers now support float fields. Known limits there.
- **F12 (mixed; split per review, see DESIGN_DECISIONS D8).** Deciding
  what code to generate is fundamentally difficult; identifier collisions
  (depth-suffixed temporaries), string escaping, and repetitive syntax
  assembly are representational/tooling friction (the serialize handlers
  are roughly 3× the size of the generated code); diagnostic provenance
  was a compiler-engineering problem, fixed via chunk remapping (D5).
  Quotation/AST construction remains postponed until further experiments
  show the awkwardness is the bottleneck.

## Phase 1 consolidation (2026-12-15)

Correctness pass over the checklist from the consolidated review:

- **Left-shift overflow (both native backends):** `shl` silently
  truncated; both now verify via back-shift comparison (x86 and LLVM),
  matching interpreter traps. Regression cases in both differential
  tests (i64 2^62<<1, u64 max<<1, count>=width, negative counts).
- **Cross-engine arithmetic conformance:** differential test now covers
  interpreter vs direct x86 over all int types × ops × signs
  (incl. bitwise, shifts, wrapping) plus trap agreement, and a curated
  LLVM leg. Found and fixed during development: x86 negative→unsigned
  cast wrapping, x86 wrapping-mul `imul` direction, LLVM shift-count
  narrowing conversion.
- **Float formatting:** scientific fallback for tiny magnitudes
  (incl. subnormals, best-effort 17 significant digits), negative zero
  renders `0`, round-trip guest tests.
- **JSON non-finite:** serializers emit `null` for NaN/±Inf
  (`jsonrt.append_json_f64`), guest-tested.
- **Hash map keys:** signed and narrow integer keys supported
  (`hash_i64` magnitude hashing, widening casts); a third instantiation
  (`i64 -> u64`, incl. i64::MIN) is guest-tested.
- **Diagnostic ownership:** see F14.

Remaining known limitations are recorded in the friction log; this
state is tagged as the experimental reference checkpoint.

## M6 seed: foundational data structures (`examples/datastructures`)

Vec (doubling growth), hash set (open addressing via the hashmap
pattern), and ring-buffer queue, each as a computed record
(`VecOf`/`SetOf`/`QueueOf` anonymous structs) with procedures emitted
by explicit-instantiation generators — the largest generated-code
exercise so far. Verified identical (1218) on interpreter, LLVM, and
direct x86, with guest tests for growth, dedupe, FIFO wrap/empty.

Friction found:

- Optional values have no fallback operator in expressions (`or` is
  fallible-only) and don't compare against payloads (`opt != 1`
  rejected): dequeue-style code needs `if … |v|` captures throughout.
  Expressible, but the idiom asymmetry (fallible `or` vs optional
  capture) is a recurring papercut.
- Generator boilerplate dominates: three generators × string-building
  is most of the file. This is F12 measured again at larger scale —
  the awkwardness is in *assembly*, not in deciding the algorithms.

Next M6 increments: tokenizer (Project 2) on top of these containers.

## M6 Project 2: tokenizer (`examples/tokenizer`)

A scanner returning a real `[]Token` stream (kind/start/len/line per
token), built on a growable arena-backed token list — the same
copy-out/write-back `*T` pattern as the Vec in the data-structures
experiment. `main(path)` tokenizes a file argument, prints
"<Kind> <text>" per token and returns the token count. Character
classes are inclusive range patterns (`'0'..='9'`); longest-match
operators include `..=`. Verified identical output (26 tokens on
`sample.ko`) on interpreter, LLVM, and direct x86; guest tests assert
on the returned stream itself (kinds, texts, spans, lines, comment
skipping, escapes, `1..2` vs `3.25`, a real file round-trip).

Friction found:

- Enum equality (`kind == .Ident`) is rejected by the LLVM backend
  (non-scalar operand) — match-based kind checks are the workaround.
  Equality on enums is expressible in the language and should work in
  both native backends; recorded as a backend gap.
- The first version returned a packed magic checksum from `main`
  instead of exercising the stream; replaced with file-arg main +
  stream-returning `scan` + stream assertions (superior test shape,
  same cross-engine lock via the printed stream).

## Backlog batch (bare blocks, inclusive ranges, fallible_type, runner)

- **Bare blocks** implemented end to end (statement + block
  expressions), superseding D4: scoped declarations, per-block defer
  frames, `break`/`return` propagation through nested blocks verified
  on all engines; scope escape (`y` used after its block) rejected.
- **Inclusive ranges `..=`** added for patterns (with interval
  coverage), slices, and range loops, reusing `.range`/
  `.pattern_range` nodes distinguished by the operator token. The
  hi == type-max loop edge is degenerate (limit wraps); documented.
- **`fallible_type(T)`** constructor added symmetrically to
  `optional_type(T)`. Exercise exposed a real bug: wrapper aliases
  (`Result :: FallibleOf(u64)`) never interned their layout, so both
  native backends failed with UnsupportedIrOperation while the
  interpreter worked. Fixed by interning wrapper layouts when the
  checker resolves wrapper-valued aliases/annotations, and in
  `resolveNamedType` for the layouts pass.
- **Conformance runner** widened: `args=` argv for `main` string
  parameters on all four engines, `stdout="..."` output expectations
  (interpreter legs capture via the runtime file host; native
  expectation appends the printed return value), `output -` for
  unchecked/unit returns, fallible-`main` cases. 42 cases total.

## Metrics (this machine, direct-backend builds incl. `zig cc` link)

| Experiment | Compile+link wall time | Peak child RSS* | Native binary | Generated source |
| --- | --- | --- | --- | --- |
| serialize | 0.20 s | 45.8 MiB | 26,608 B | ~2.1 KB (4 procs) |
| hashmap spike | 0.06 s | 45.8 MiB | 13,544 B | ~0.65 KB (3 procs) |
| inline_meta (baseline) | 0.11 s | 45.8 MiB | 11,696 B | ~0.5 KB |

\* Peak RSS is the compiler process high-water mark (max over children);
the floor is dominated by compiler startup, so per-experiment deltas are
inside the noise at this scale. Compile-time loop budget (10M) was never
approached by these experiments.
