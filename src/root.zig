pub const Ast = @import("Ast.zig");
pub const parser = @import("parser.zig");
pub const tokenizer = @import("tokenizer.zig");
pub const sema = @import("sema.zig");
pub const records = @import("records.zig");
pub const metadata = @import("metadata.zig");
pub const modules = @import("modules.zig");
pub const runtime = @import("runtime.zig");
pub const interpreter = @import("interpreter.zig");
pub const reflection = @import("reflection.zig");
pub const ir = @import("ir.zig");
pub const ir_interpreter = @import("ir_interpreter.zig");
pub const llvm_backend = @import("llvm_backend.zig");
pub const x86_backend = @import("x86_backend.zig");
pub const dump = @import("dump.zig");

pub const Parser = parser.Parser;
pub const ParseError = parser.ParseError;
pub const Diagnostic = parser.Diagnostic;

test {
    _ = @import("parser.zig");
    _ = sema;
    _ = interpreter;
    _ = reflection;
    _ = modules;
    _ = runtime;
    _ = ir;
    _ = ir_interpreter;
    _ = llvm_backend;
    _ = x86_backend;
    _ = dump;
}
