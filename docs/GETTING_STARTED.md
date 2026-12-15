# Getting started with Kō

## Build the compiler

From the Kō checkout, use the Zig toolchain selected in
[`mise.toml`](../mise.toml). With mise installed, run `mise install` and
`mise exec -- zig build`. If that Zig toolchain is already on your
`PATH`, run `zig build`.

The compiler is at `zig-out/bin/ko`. The commands below assume a shell at
the checkout root and put that directory on `PATH` for the current shell.

```sh
export PATH="$PWD/zig-out/bin:$PATH"
```

## Write and run a program

Save this as `hello.ko`.

```ko
import std.io;

main :: (name: string) -> void {
    io.print_text("Hello, ");
    io.print_line(name);
}
```

```sh
ko check hello.ko
ko run hello.ko -- "Ada Lovelace"
```

The program prints `Hello, Ada Lovelace`. After `--`, each shell argument
becomes one string parameter to `main`. Quote values containing spaces.
Supply exactly as many arguments as `main` declares. Files opened by your
program using relative paths resolve from the working directory.

Use `ko check` while editing to check the source and its imports without
calling `main`. A successful check normally prints nothing.

## Add a test

Save this as `count.ko`.

```ko
double :: (value: u64) -> u64 {
    return value * 2;
}

test doubles_a_number :: () -> bool {
    return double(21) == 42;
}
```

```sh
ko test count.ko
```

A test passes when it returns `true`. You can also return `!bool` and use
`fail("message")` to explain a failed check. The test command runs tests
from the entry file and its imports. A file that only defines procedures
and tests can be checked and tested without a `main`.

## Build an executable

```sh
ko build --native=hello hello.ko
./hello "Ada Lovelace"
```

`--native` emits LLVM IR and invokes `zig cc` to link. On Linux x86-64,
`--native-x86` uses Kō's direct code emitter and still links with `zig cc`.
Pass arguments directly to the resulting executable.

```sh
ko build --native-x86=hello-x86 hello.ko
./hello-x86 "Ada Lovelace"
```

An ordinary program can build from a single entry file. If your project
puts source generation in a separate `build.ko`, pass that file as the
second path. See the [build reference](BUILD.md) for when each form runs.

## Run an existing project

```sh
ko run examples/grep/main.ko -- examples/grep/sample.txt error
ko run examples/access_log/main.ko -- examples/access_log/sample.log
```

These programs accept file paths relative to your shell's working directory.
Their final bare number is the value returned by `main`, printed by the
runner. For example, the search program returns the number of matched lines.

In Neovim, commands run from the saved file's directory. Open
`examples/access_log/main.ko` and run `:KoRun sample.log`. Use the same
buffer for `:KoCheck`, `:KoBuild`, and `:KoTest`. The
[editor guide](../editor/README.md) covers installation and shortcuts.
