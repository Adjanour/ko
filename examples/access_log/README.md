# Access log analyzer

Summarize an Apache or Nginx access log in Common or Combined format.
The report counts requests by status class, adds response bytes, and lists
the ten busiest tracked paths with their request and server error counts.
Ties follow the order in which paths first appeared.

From the repository root, use the compiler built for the editor.

```sh
.zig-cache/ko-editor/bin/ko run examples/access_log/main.ko -- examples/access_log/sample.log
```

The sample has eleven accepted requests, two skipped lines, and 895 response
bytes, and demonstrates query-string grouping, a `-` byte field, a CRLF line
ending, and first-seen tie-breaking. The final bare number is the accepted
request count printed by the Kō runner. Substitute your own log path to
analyze actual traffic.

In Neovim, open `main.ko` and run `:KoRun sample.log`. Use `:KoBuild` for
LLVM or `:KoBuild!` for the direct x86-64 compiler. The resulting executable
takes the same log path as its only argument.

The parser reads the request, status, and byte fields. It accepts printable
ASCII paths beginning with `/`, drops the query string for grouping, and
counts a byte field of `-` as zero. A missing or invalid field counts as a
skipped line. Compressed logs need to be decompressed first.

The analyzer reads the entire file into memory. For very large logs, analyze
a bounded extract. The ranking tracks the first 4,096 distinct paths and
reports how many requests were excluded from that ranking. Status and byte
totals still cover every accepted request.
