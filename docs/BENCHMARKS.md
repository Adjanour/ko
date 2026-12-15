# Benchmarks

Repeatable micro-benchmarks: `benchmarks/run.sh [repeats]` builds the
compiler into a temp prefix and times (best of N) the interpreter run,
the direct-x86 compile (emit + `zig cc` link), and the native run of
representative examples. Numbers below are from this machine
(2026-12-15, Zig 0.17.0), best of 3.

| example | interpreter run | x86 compile | x86 run |
| --- | --- | --- | --- |
| hashmap | 701 ms | 752 ms | 3 ms |
| datastructures | 469 ms | 520 ms | 2 ms |
| tokenizer | 43 ms | 212 ms | 2 ms |
| serialize | 314 ms | 361 ms | 2 ms |
| file_parser | 23 ms | 94 ms | 2 ms |

Reading the numbers:

- Interpreter "run" times are dominated by compiler startup (parse,
  check, generation pipeline) for the small examples — the actual
  interpreted work is milliseconds. `tokenizer`/`file_parser` (~25–45 ms)
  vs `hashmap` (~700 ms) tracks pipeline + generation cost (computed
  types, emitted procedures) more than execution.
- Native compile time is dominated by the `zig cc` link step, not
  emission; the emitter itself is a small fraction.
- Native run times here are at the process-spawn floor (~2 ms); the
  example workloads are too small to measure execution differences.
  Real execution benchmarking needs larger inputs (e.g. tokenizing a
  whole source tree) — future work, noted here so these numbers are
  not over-read.

Methodology notes for future runs: keep the best-of-N protocol and the
same example set so trends are comparable; record machine and Zig
version with each table; separate startup from execution before drawing
conclusions about interpreter or emitter speed.
