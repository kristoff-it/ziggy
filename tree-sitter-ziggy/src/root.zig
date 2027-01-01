/// Corresponds to `TSLanguage` in the tree-sitter runtime of your choice.
pub const Language = opaque {};

extern fn tree_sitter_ziggy() callconv(.c) *const Language;

/// Returns the tree-sitter language for Ziggy Documents.
pub const language = tree_sitter_ziggy;

test {
    _ = language();
}
