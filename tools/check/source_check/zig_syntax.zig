//! Readings of a parsed Zig syntax tree that more than one check shares.

const std = @import("std");
const Ast = std.zig.Ast;

/// True when `node` is an `@import` call with one argument.
pub fn isImport(tree: *const Ast, node: Ast.Node.Index) bool {
    var params_buffer: [2]Ast.Node.Index = undefined;
    const params = tree.builtinCallParams(&params_buffer, node) orelse return false;
    return params.len == 1 and std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(node)), "@import");
}

/// The path in `@import("path.zig")`, or null for an import by module name or
/// any other expression.
pub fn importedFile(tree: *const Ast, node: Ast.Node.Index) ?[]const u8 {
    if (!isImport(tree, node)) return null;
    var params_buffer: [2]Ast.Node.Index = undefined;
    const argument = tree.builtinCallParams(&params_buffer, node).?[0];
    if (tree.nodeTag(argument) != .string_literal) return null;
    const literal = tree.tokenSlice(tree.nodeMainToken(argument));
    const path = literal[1 .. literal.len - 1];
    return if (std.mem.endsWith(u8, path, ".zig")) path else null;
}
