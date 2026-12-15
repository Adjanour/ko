# Kō editor support

This directory contains the Tree-sitter grammar and Neovim filetype support for `.ko` files.

## Neovim

Open `examples/line_count/main.ko` and run `:KoRun main.ko import`. The program
counts its own import lines and prints `2`. Commands use the saved file as
the entry point and run from its directory. Escape spaces in arguments with a backslash.

| Command | Mapping | Action |
|---|---|---|
| `:KoCheck` | `<leader>kc` | Show compiler diagnostics inline |
| `:KoRun [args]` | `<leader>kr` | Interpret the program |
| `:KoRun! [args]` | | Run through the metaprogram build pipeline |
| `:KoBuild` | `<leader>kb` | Compile through LLVM into `ko-out/<stem>` |
| `:KoBuild!` | | Use the direct Linux x86-64 emitter |
| `:KoTest` | `<leader>kt` | Run the compiler's test command |

Saving triggers a check. Set `vim.g.ko_check_on_save = false` to disable it.
Use `vim.diagnostic.open_float()` to read details. Checks and regular runs
do not generate declarations — unless the entry file itself declares
`build`/handlers or a top-level `comptime {}` block, which opts every
command into the pipeline. Both builds and `:KoRun!` pass a sibling
`build.ko` when one exists, and otherwise use the single-path form.
Use `:KoBuild!` for the reflection example and `:KoBuild` for programs
using floats.

For a standalone project, save the following as `main.ko` in a new directory.
Run `:KoRun` or `:KoBuild`. The compiler embeds the standard library.

```ko
import std.io;

main :: () -> void {
    io.print_line("Hello from Kō");
}
```

Set `vim.g.ko_compiler` to an absolute path to override compiler selection.
The plugin looks in the checkout's `.zig-cache/ko-editor/bin/ko`, then
`zig-out/bin/ko`, then searches `PATH`. Rebuild after editing embedded library files.

For a local Neovim config, add:

```lua
vim.opt.rtp:prepend('/path/to/ko/editor/nvim')
```

## Tree-sitter

Build from the repository root on Linux. Regenerate the parser only after editing
`grammar.js`. Restart Neovim after replacing a loaded parser.

```sh
zig build --prefix .zig-cache/ko-editor
mkdir -p editor/nvim/parser
cd editor/tree-sitter-ko
tree-sitter generate
cc -shared -fPIC -O2 -Isrc src/parser.c -o ../nvim/parser/ko.so
```

The query directory links to the grammar's queries. Keep this runtime path first
so another installed parser or query set named `ko` cannot take precedence.
If your configuration does not start Tree-sitter automatically, use
`vim.treesitter.start()` in a `FileType` callback for `ko`.

The grammar follows `docs/LANGUAGE.md`. Keep it synchronized with that contract when syntax changes. The compiler remains authoritative for semantic errors and indentation is a presentation choice, not syntax.
