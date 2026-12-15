# Kō

Kō is a statically typed programming language with compile-time execution.
You can run a program from source or compile it to a native executable.
Ordinary Kō procedures can compute types during checking, and build code can
inspect checked declarations and generate new ones.

```ko
import std.io;

main :: () -> void {
    io.print_line("Hello from Kō");
}
```

## Start here

- [Getting started](docs/GETTING_STARTED.md) covers building the compiler, running a program, passing arguments, testing, and creating an executable.
- [Language tour](docs/TOUR.md) introduces declarations, modules, types, error handling, and compile-time execution through small programs.
- [Neovim setup](editor/README.md) covers highlighting, inline diagnostics, and commands for running and building the current file.

## Programs to explore

| Program | What it demonstrates |
| --- | --- |
| [Substring search](examples/grep/main.ko) | Read a file, filter lines, and return a count |
| [Access log analyzer](examples/access_log/README.md) | Parse records, aggregate requests, and rank paths |
| [JSON formatter](examples/json/main.ko) | Parse nested values across modules and format them |
| [Inline metaprogramming](examples/inline_meta/main.ko) | Compute a type, generate a procedure, and respond to checked declarations |

The [language reference](docs/LANGUAGE.md) specifies syntax and semantics.
The [grammar](docs/GRAMMAR.md), [compile-time reference](docs/COMPTIME.md),
and [build reference](docs/BUILD.md) provide more detail.
