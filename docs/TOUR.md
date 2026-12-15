# A tour of Kō

## Declarations and variables

`::` introduces a named declaration such as a constant, procedure, or type.
Inside a procedure, `:=` creates a local with an inferred type. Write
`name: Type = value` when you want to specify the type. End ordinary
statements with a semicolon.

```ko
Bonus :: 2;

score :: (base: u64) -> u64 {
    total := base + Bonus;
    total += 1;
    return total;
}
```

## Records, enums, and loops

A `struct` groups named fields. An `enum` represents a choice, and each
variant may carry its own fields. Use `match` to handle the variants and
bind their fields. A `for` loop can walk an array, a slice, or a range
such as `0..10`, which ends before 10.

```ko
Event :: enum {
    Hit(bytes: u64),
    Miss,
}

total_bytes :: (events: []Event) -> u64 {
    total: u64 = 0;
    for event in events {
        match event {
            .Hit(bytes) => { total += bytes; },
            .Miss => {},
        }
    }
    return total;
}
```

`[4]u8` is an array of four bytes. `[]u8` is a slice with a runtime
length. `bytes[start..end]` makes a view from `start` up to `end`.
`*T` is a pointer to one `T`. Take the address of a local with `&value`
and dereference a pointer with `pointer.*`.

## Modules

A module is a file. With `main.ko` as the entry file, `import lib.math;`
loads `lib/math.ko` from the directory containing `main.ko`. The last
segment is the qualifier, so a caller writes `math.double(21)`. Top-level
declarations are available to direct importers by default. Prefix a
declaration with `private` to keep it within its own module.

The compiler ships with embedded modules. Import `std.io` for output and
whole-file I/O, `std.strings` for text operations, `std.mem` for arenas,
and `std.sort` for sorting and binary search on `u64` slices. For source
dependencies outside the import root, put `name=path/to/entry.ko` in
`ko.deps` next to the entry file. Paths in the manifest are relative to
that directory. See [imports and file scope](LANGUAGE.md#imports-and-file-scope)
for dependency resolution details.

## Absence and failure

Use `?T` for a value that may be absent and `!T` for an operation that may
fail with a message. Capture the present value of an optional with
`if value |item| { ... }`. For a fallible result, `try` propagates failure
from the current procedure, while `or` lets you supply a fallback.

```ko
import std.io;

first_line :: (path: string) -> !?string {
    lines := try io.read_lines(path);
    if lines.len == 0 { return none; }
    return lines[0];
}

main :: (path: string) -> !u64 {
    line := try first_line(path);
    if line |text| {
        io.print_line(text);
        return text.len;
    }
    return 0;
}
```

Here an empty file is a successful read with no first line. An unreadable
file propagates a failure. `text.len` counts bytes.

## Compile-time execution

When a constant or type annotation requires a compile-time value, the
compiler evaluates the procedure call while checking the program.
`PairOf(u64)` computes the type of a record with two `u64` fields.

```ko
PairOf :: (T: type) -> type {
    return record_type_of("first", T, "second", T);
}

PairU64 :: PairOf(u64);

main :: () -> u64 {
    pair := PairU64 { first: 20, second: 22 };
    return pair.first + pair.second;
}
```

Use an explicit `comptime` expression to request evaluation inside runtime
code. To generate declarations, put `emit_source` in a top-level
`comptime { ... }` block, a `build` procedure, or a checked declaration
handler. The compiler checks the generated declarations before running or
compiling the program.

The [inline example](../examples/inline_meta/main.ko) shows type computation
and source generation together. See [compile-time execution](COMPTIME.md)
and [build code](BUILD.md) for the complete rules.
