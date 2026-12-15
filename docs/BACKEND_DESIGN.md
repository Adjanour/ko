# Native backend and memory model

**Status:** design. The typed IR, its verifier, an executable IR interpreter,
target layouts, reflection tables, and a checker-enforced lifetime rule are in
place; no native emitter exists yet. This document fixes the decisions the
first emitter will be built against, in the order they become load-bearing.

## Starting assets

A backend does not start from the AST. It consumes `ir.Module` — verified,
typed, basic-block form with file-local `NodeId` identities — plus two
already-built tables:

- `records.TypeTable` gives target size, alignment, and field offsets for
  every semantic type per `records.TargetLayout` (the same layout reflection
  and `layout_size` queries use).
- `metadata.Tables` is the flat, backend-ready form of those layouts for
  runtime reflection; a native backend emits it as read-only data.

`src/ir_interpreter.zig` executes the same IR, which makes it the semantic
reference for every backend phase: the acceptance test for a new emitter is
that its output agrees with the IR interpreter (and the AST interpreter) on a
shared corpus.

## Strategy: an LLVM-text scaffold emitter first, then a direct backend

Writing a register allocator, an encoder, and an ELF writer before the ABI and
memory model are proven would entangle three hard problems. The phases are:

1. **LLVM IR text emitter.** Lower `ir.Module` to LLVM IR text and compile it
   with `zig cc` (the pinned Zig toolchain bundles Clang/LLD; no system C
   compiler is needed). This is the same target Odin and Zig feed internally
   via the LLVM API — we emit the text form and let `zig cc` assemble and link
   it while we prove the parts that are actually Kō-specific: type
   representations, layout offsets, aggregate passing, arena allocation,
   checked-operation traps, and the startup/exit contract. LLVM structs with
   explicit padding encode `TypeTable` layouts verbatim, and the alloca-slot
   frame model maps directly onto LLVM. Generating Zig or C source instead
   was rejected: Zig's optionals/error-unions/overflow modes differ from
   Kō's semantics and layouts, so the host compiler's model would fight ours;
   C invites padding, aliasing, and undefined-behavior bugs exactly where we
   need layout exactness.
2. **Direct x86-64 emitter.** Replace the LLVM text with machine code,
   reusing the ABI and memory decisions from phase 1 unchanged. Emit ELF
   relocatable objects and let `zig cc`/`ld` link, before considering a
   full executable writer. (Staying on the LLVM C API remains the fallback if
   optimization becomes the bottleneck; the textual scaffold keeps that door
   open without paying the dependency cost up front.)

First target: **x86-64 System V** (the development host). `TargetLayout`
already abstracts sizes and alignments, so a second target is a layout and
encoder change, not a redesign.

## Type representations (v1 ABI)

All representations derive from `TypeTable` layouts; nothing is guessed from
the host compiler's defaults. Aggregate LLVM types are emitted with explicit
padding fields so their sizes and offsets match the layout query exactly —
a mismatch is detectable by comparing against the layout numbers at emission
time instead of silently corrupting memory later.

| Kō type | Representation |
|---|---|
| `bool`, integers | same-width two's complement (`u8`/`i8` … `u64`/`i64`); `bool` is `0`/`1` |
| `f32`/`f64` | IEEE binary32/binary64 |
| `*T`, `[*many]T` | one pointer word; no length for many-item |
| `[]T`, `string` | two words: `{ base_ptr, len }`; `string` elements are bytes |
| `[N]T`, records | inline storage of layout size, fields at layout offsets |
| enums | tag field plus payload union at the enum layout's payload offset |
| `?T`, `!T`, `!?T` | `u8` tag at offset 0, payload at the wrapper's payload offset (existing layout rule) |

**Internal calling convention** (simpler than SysV classification, applied
uniformly so the direct backend needs no aggregate classification logic):

- Scalars (integers, floats, bools, pointers) pass in registers per SysV.
- Every non-scalar argument is passed by pointer to a caller-owned copy.
- A non-scalar result is returned through a hidden first pointer parameter
  (the System V `sret` shape); scalars return in `rax`/`xmm0`.

Externals cross the boundary with the real SysV ABI, so the emitter needs a
classification case per signature shape it accepts (`string` and slice
arguments arrive as two integer-class words; larger aggregates go by
reference with an `sret` pointer). Unsupported shapes are a codegen error
with a source span, never a guess.

**Frames.** Naive but correct first: one stack slot per IR local
(size/alignment from the layout query) plus one slot per IR value id. Every
instruction stores its result to its slot; operands load from slots. No
register allocation until the direct backend is differentially correct —
register allocation is an optimization, not a correctness feature.

**Checked operations trap.** Integer overflow, division by zero, out-of-range
numeric casts, and bounds failures (index, subslice, slice construction)
lower to a call to a runtime trap routine, matching interpreter errors.
`invalid_path` terminators trap unconditionally. A `try` failure runs
deferred cleanup on its way out through an IR failure edge: lowering branches
on `is_failure` to a cleanup block that emits pending defers innermost-first
and returns the failure (success-wrapped when the operand's fallible type
differs from the procedure result type), with the success path continuing
through `try_value`. A backend must preserve that edge — it is the mechanism
that makes `defer`+`try` programs native-safe.

## Memory model: manual, arena-first, no GC

There is no garbage collector and no reference counting. Every allocation has
a named owner and a lifetime class; the backend's job is to place each class
correctly, not to discover lifetimes at runtime.

| Class | Contents | Owner | Lifetime ends | Backend placement |
|---|---|---|---|---|
| Activation | locals, addressed locals, local arrays/records, temporaries | declaring procedure | procedure return | stack frame slots |
| Arena (caller-controlled) | `fill_slice` storage, `read_text` results, other runtime allocation | the arena's owner (startup root arena in v0; a language arena value later) | arena reset/destroy | bump allocator blocks |
| Borrowed | procedure parameters (slices, pointers), foreign buffers | caller / foreign host | caller's responsibility | passed through, never freed by callee |
| Static | string literals, published constants, reflection tables | the program image | program exit | `.rodata` |

Rules that make this sound without a GC:

- **Activation references cannot escape** (checker-enforced, `LANGUAGE.md`
  §19). That is precisely the license to stack-allocate addressed locals and
  local arrays: no dangling pointers can be manufactured by checked programs,
  so a native backend never heap-allocates a local to be safe.
- **Copy semantics are explicit.** Assignment copies scalars bitwise and
  aggregates by value (memcpy between slots); slices, strings, and pointers
  copy only their header and share backing storage. Aliasing is therefore
  visible in the type: `[]T` may alias, `[N]T` and records do not.
- **Arena allocation is the only dynamic allocation in v0.** The runtime
  provides a virtual-memory bump arena (in the reserve/commit style of
  Ginger Bill's allocation series): one large `PROT_NONE` reservation,
  committed in 1 MiB chunks with `mprotect` as the bump offset grows, so the
  arena never moves and reserving costs only address space. Aligned
  allocation, no individual free; reset rewinds the offset (decommitting
  pages to return memory/zero-fill is a future refinement once the language
  arena API exists). `fill_slice` and host functions such as `read_text`
  allocate from it. Freeing is coarse and deterministic: destroy/reset the
  arena (typically via `defer arena.free()` at scope exit, per the library
  arena direction in `LANGUAGE.md` §20). Using a slice after its arena is
  reset is a programmer error, documented as such; typed arena scopes are a
  future language feature, not a backend concern. In lifetime-generation
  terms (part 1 of the series) this makes the root arena the permanent
  generation, activation storage the scratch generation, and future
  language arenas the transient/cycle generations.
- **No destructors in v0.** Cleanup is `defer` only. Records and slices have
  no hidden finalizers for a backend to run.
- **Static storage is never written.** Published constants and frozen slice
  storage live in `.rodata`; the checker already rejects writes through known
  frozen views where trackable, and the OS protects the rest.
- **Foreign memory is borrowed memory.** A `[*many]T` from an extern may
  point anywhere; the backend checks only what the IR operation checks
  (bounds against tracked interpreter views do not exist natively — foreign
  many-item indexing is documented as relying on the caller's guarantee).

Startup creates the root arena, marshals `main`'s string arguments as slices
into `argv` storage, runs `main`, then mirrors the CLI result contract
(print integer/bool/string results; failure messages to stderr with a nonzero
exit), flushes, destroys the arena, and exits.

## Testing strategy

- **Differential corpus.** Every backend phase runs the same programs through
  the AST interpreter, the IR interpreter, and the native binary, comparing
  stdout and exit status (and trap-vs-result category for checked failures).
  The file-parser example is the end-to-end acceptance case at each phase.
- **Sanitizers where available.** LLVM-text tests compile through `zig cc`
  (optionally with `-fsanitize=address,undefined`), so layout and lifetime
  bugs fail loudly before they become silent corruption; the differential
  corpus remains the primary guard where sanitizers are unavailable.
- **Verified input only.** The backend runs `Procedure.verify` and checked-
  operand verification before emitting; unsupported operations are errors
  with spans, never partial output.
- **No artificial call-depth cap natively.** The interpreters cap recursion
  at 128 for safety; native code uses the real stack. Deep recursion
  overflowing the stack is a documented program behavior, not a backend bug.

## Phases and acceptance

| Phase | Deliverable | Acceptance |
|---|---|---|
| 0 | This design; IR failure edges for `try` past `defer` | done: `try` failure branches through deferred cleanup in IR, differential-tested |
| 1 | LLVM text emitter: scalars, control flow, calls; startup shim via `zig cc` | done: `src/llvm_backend.zig` emits LLVM text (all-spill allocas, checked arithmetic via overflow intrinsics + `@ko_check` traps, byte-storage wrappers, by-pointer non-scalar convention, scalar externals); `ko build --emit-llvm` prints it; differential tests compile with `zig cc` and run natively (factorial, fib, floats, optionals/fallibles, strings, overflow trap, scalar extern) |
| 2 | LLVM emitter: aggregates, slices, pointers, arena runtime, `read_text` | done: records/enums/arrays/slices/pointers emit at `TypeTable` layouts; the root arena reserves 256 MiB with `mmap(PROT_NONE)` and commits in 1 MiB chunks via `mprotect` (reserve/commit split, bump allocation, never moves); `read_text` is defined natively (arena-copied path, `fopen`/`fread` into arena, interpreter-compatible failure messages); `main` shim marshals string `argv` params; `ko build --native=<prog>` writes `<prog>.ll` and links with `zig cc`; file-parser runs natively printing `42` (differential-tested in `llvm_backend.zig`) |
| 3 | Direct x86-64 emitter: scalar subset, ELF objects, link via `zig cc` | done (scalar subset): `src/x86_backend.zig` hand-encodes x86-64 SysV code into ELF64 relocatables (all-spill frames, canonical 64-bit values, 128-bit checked arithmetic with syscall traps, syscall print helpers, PC32 relocations for externs/rodata); `ko build --native-x86=<prog>` writes `<prog>.o` and links with `zig cc`; factorial/fib/trap/signed/cast/bool/extern differential tests match the LLVM corpus stdout byte-for-byte. Floats and aggregates remain `UnsupportedIrOperation` here (LLVM backend covers them) |
| 4 | Direct emitter aggregates/pointers; reflection tables in `.rodata` | done: layout-sized slots, by-pointer/sret ABI, aggregate/enum/array/slice/string/wrapper/pointer ops, asm memcpy/memset/fill/memcmp/trim/lowercase helpers, VM arena runtime (mmap reserve + mprotect commit) in `.bss`-backed asm, native `read_text`/`write_text`/print externals over libc relocations, string-argv shim marshaling, and a reflection subset (`find_type`, `type_name`, `type_size`, `field_count`, `field_offset`) over `.rodata` descriptor tables; file-parser and reflection examples run natively on the direct emitter and print `42`/`208`. Floats were added afterwards (xmm SysV classes, f32/f64 arithmetic and comparisons with unordered semantics, range-checked casts, asm `print_f64`): csv_report runs direct-native too |
| 5 | Optimize only with evidence (register allocation, or reassess LLVM) | differential corpus still green; performance measured, not assumed |

## Open questions (decide at the phase that needs them)

- The language-level arena API: how an arena value is created, passed to
  `fill_slice`-style allocation, and reset (extends `LANGUAGE.md` §20).
- Debug information: spans exist on every IR instruction; emitting line
  programs or a sidecar map is deferred until the direct backend needs it.
- Targets beyond x86-64 SysV, and extern aggregate classification cases as
  they arise from real signatures.
