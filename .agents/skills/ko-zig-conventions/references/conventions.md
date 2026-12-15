# Kō systems engineering conventions

Version 0.1 — proposed house style, 2026-12-15. Inspired by Ghostty's Zig source and adapted to Kō's compiler; not an official Ghostty standard. Applies to Zig host implementation, not the Kō language itself. Existing language contracts, ABI requirements, and documented local invariants take precedence. Adopt incrementally; avoid cosmetic churn.

## 1. Philosophy

Model the problem directly. Prefer a few concrete mechanisms, explicit costs, observable invariants, and understandable lifetimes. Safety and semantic consistency outrank aesthetics. Organize by what code does, not by architectural labels. Add abstractions when a repeated requirement justifies them, not in anticipation of hypothetical uses.

## 2. Names

| Concept | Style | Example |
|---|---|---|
| Type / generic type constructor | PascalCase | `Ast`, `NodeIndex`, `TypeTable`, `Buffer` |
| Function / method | lowerCamelCase | `parseExpr`, `resolveType`, `emitObject` |
| Local / field / parameter | snake_case | `node_index`, `source_len`, `target_layout` |
| Enum / union tag | snake_case | `integer_literal`, `invalid_path` |
| Constant | use role and nearby style | `max_depth`, `default_options`; uppercase sparingly for conventional fixed constants |
| Type-centric file | PascalCase.zig | `Ast.zig`, `SourceGraph.zig` |
| Namespace / algorithm file | snake_case.zig | `tokenizer.zig`, `layout.zig`, `constant_eval.zig` |
| Directory | lowercase snake_case | `sema/`, `codegen/`, `comptime/` |

Use short names when meaning is local: `alloc`, `ty`, `lhs`, `rhs`, `idx`, `len`, `buf`. Distinguish a node index from a byte offset, an instruction from a value, and a declaration from a type. Use units when relevant (`size_bytes`, `alignment_bytes`). Use `is`/`has` for predicates when natural, `find` for optional discovery, `get` for access with a defined contract. Do not impose these verbs where domain vocabulary is clearer.

Preserve Kō's lexical token tags: `angle_bracket_left_angle_bracket_left` describes spelling; `shift_left` describes an operation. Don't collapse distinct representation layers into one naming convention. Don't rename existing `tokenizer.zig` or `parser.zig` just because a type lives inside it.

## 3. File and subsystem layout

A file can be a type (using a file-level struct where appropriate) or a namespace containing related types and functions. A single dominant type may warrant its own file; a cluster of small related types can stay together. Don't enforce arbitrary line limits.

Suggested eventual layout (not a migration checklist):

```text
src/
  main.zig            # CLI orchestration
  tokenizer.zig      # lexical analysis
  parser.zig         # syntax construction
  Ast.zig            # AST representation
  source/            # when source management grows
    main.zig
    SourceFile.zig
    Span.zig
  sema/              # when semantic analysis grows
    main.zig
    Scope.zig
    TypeTable.zig
    resolve.zig
    layout.zig
  comptime/
    main.zig
    eval.zig
    reflection.zig
  ir/
    main.zig
    Module.zig
    lower.zig
    verify.zig
  codegen/
    main.zig
    x86_64/
    llvm/
```

Kō main at the inspected checkpoint already has `Ast.zig`, `tokenizer.zig`, `parser.zig`, `main.zig`, and `example.ko`. Keep the small layout until a real responsibility grows. Where a subsystem has a public entry point, choose either `subsystem.zig` or `subsystem/main.zig` in context; don't add both merely to forward imports. Facades expose intentional names, not all internals. Maintain a clear dependency direction and avoid circular imports. A compiler can have interdependent semantic phases without requiring cyclic source modules.

## 4. File anatomy and formatting

Preferred order where appropriate: module documentation, file-type alias, grouped imports, local aliases/scoped log, constants and fields, related nested declarations, lifecycle, public operations, private helpers, tests. This is a default, not a rigid prescription: group declarations by meaning. Use `zig fmt`; let it control spacing. Avoid alignment games, decorative separators, and blanket alphabetical sorting. Group standard imports, external dependencies, neighboring subsystem imports, and aliases naturally. Do not add a logger to files that do not need logging.

Original illustrative example (not copied from Ghostty; not a prescribed refactor):

```zig
//! Owns the source bytes used by a compilation unit.
const SourceFile = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;

/// Source bytes remain valid until deinit.
bytes: []const u8,

pub fn init(alloc: Allocator, source: []const u8) !SourceFile {
    return .{ .bytes = try alloc.dupe(u8, source) };
}

pub fn deinit(self: *SourceFile, alloc: Allocator) void {
    alloc.free(self.bytes);
    self.* = undefined;
}

pub fn slice(self: *const SourceFile, start: usize, end: usize) []const u8 {
    std.debug.assert(start <= end and end <= self.bytes.len);
    return self.bytes[start..end];
}

test "SourceFile: owns a copy of source bytes" {
    const alloc = std.testing.allocator;
    var file = try SourceFile.init(alloc, "abc");
    defer file.deinit(alloc);
    try std.testing.expectEqualStrings("bc", file.slice(1, 3));
}
```

Here `slice` is an internal precondition-based access API, not a validator for arbitrary user input. Choose a checked API if bounds are untrusted. `undefined` after deinit is only suitable when subsequent access is invalid and no idempotence contract exists. Examples are illustrative and have not been compiled against Kō's pinned toolchain.

## 5. State, memory and errors

- Use concrete structs to own state. Put mutable compilation state inside a compilation/emitter instance rather than module globals. Pass dependencies explicitly. Avoid service locators.
- Explicitly distinguish borrowed slices from owned allocations. Document lifetime, mutation, transfer and invalidation of pointers/slices/handles; don't assume a copy of a struct deep-copies backing storage.
- Prefer allocator parameters for unmanaged containers; store an allocator where a type's API needs one throughout its lifetime. Use the same allocator to release memory. Use arenas for phase/compilation-scoped data only when lifetimes agree; document who resets/destroys the arena. Do not let a diagnostic point into a freed arena.
- Install `errdefer` immediately after each successful fallible acquisition until ownership transfers. Use `defer` for local cleanup. Match value initialization with `deinit`, heap allocation with `destroy` where appropriate. If initialization is partial, clean up exactly the initialized resources.
- Model alternatives with tagged unions and exhaustive switches. Return errors for recoverable failure; use optionals for absence when absence is not itself an error. Distinguish invalid source from internal invariant violations. Assert only preconditions/invariants the caller or implementation guarantees. Do not silently discard errors or use `unreachable` for malformed guest input.
- Use narrow explicit error sets when they provide a useful stable contract; don't force them when inference is clearer. Diagnostics should carry structured provenance and ownership, not just strings. Report errors at a suitable boundary; avoid logging the same error repeatedly.

## 6. Data-oriented compiler design

Kō already uses indexed nodes, token indices, and `std.MultiArrayList` in `Ast.zig`. Preserve and improve those representations based on access patterns. Use compact typed/index handles when they improve density, locality, or identity. Validate sentinel values and bounds; consider whether handles remain valid through reallocation, phases or generation waves. Define nominal and structural type identity before interning. Store hot data together or separately depending on actual traversal patterns. Measure before optimizing. Avoid forcing every data structure into a structure-of-arrays layout.

Keep source representation, AST, checked types, IR and machine lowering distinct. Token tags describe spelling; AST expresses syntax; IR expresses operations. Specify arithmetic, traps, and lifetime semantics independent of machine instructions. Type/decl dependencies should use resolved identities, not name-string heuristics. Keep x86 opcodes, ABI rules, and target layouts out of frontend logic. Prefer small helpers for repeated, well-defined instruction encodings; validate encoding and execution with focused regressions.

## 7. Code readability and documentation

Prefer straightforward loops and switches, guard clauses, local helper functions, and clear ownership boundaries over elaborate abstraction. Avoid unnecessary indirection, generic Manager/Service/Factory names, artificial interfaces, or wrappers around one trivial call. Don't split code only to make files shorter. Make control-flow and data-flow costs visible. Introduce comptime specialization when it solves a real problem; inspect generated code when cost or correctness matters.

Use `//!` for module purpose, `///` for API and important field contracts, `//` for why an implementation does something nonobvious. Explain units, invariants, provenance, ownership, failure and tradeoffs where relevant. Link authoritative specifications when implementing external formats or algorithms. Explain intentional performance trade-offs and measure them. Avoid comments that merely narrate syntax or announce sections. Keep design rationale and experimental evidence in their designated docs rather than duplicating long essays in every source file.

## 8. Tests and change discipline

Write local unit tests near code; group meaningful checks by behavior. Name tests by subsystem and behavior, e.g. `test "Tokenizer: excludes the end offset"`. Use `std.testing.allocator` when appropriate and exercise cleanup. Use focused fixtures; test malformed input, min/max values, empty inputs and failure cases, not only happy paths. Add a regression for each fixed bug. Prefer tests that assert concrete outputs/diagnostics to aggregate-only totals.

Use an independent conformance corpus for Kō programs when available: expected value/output, compile rejection, trap or generated output. Compare applicable AST interpreter, IR interpreter, LLVM and direct x86 engines in the reference implementation; compare main only when it implements the contract. Do not assume all features exist on every engine. Use explicit expected semantics, not one backend as an infallible oracle. Verify generated source, diagnostics, memory ownership and determinism. Include boundary tests for arithmetic and count width.

Format touched Zig files with `zig fmt` and run supported targeted test steps, then full `zig build test` for semantic/cross-cutting changes if available. Read pinned Zig/toolchain and build options first. Don't claim success from inspection alone. Keep commits focused; avoid unrelated file renaming and formatting. Document compatibility-breaking decisions. Benchmark representative workloads with repeatable commands when claiming performance gains.

## 9. Review criteria (in order)

1. Does this implement the documented semantics, including failure cases?
2. Are ownership, bounds, initialization, aliasing and resource cleanup correct?
3. Are dependencies, state and public interfaces clear and appropriately narrow?
4. Is execution deterministic where required; do supported engines agree?
5. Are tests meaningful, and were relevant checks actually run?
6. Are names, comments, layout and formatting consistent with the subsystem?

Treat style deviations as low priority unless they obscure a correctness issue. Record decisions and limitations; do not invent future features or force large refactors in the name of style.
