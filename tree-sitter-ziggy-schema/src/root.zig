/// Corresponds to `TSLanguage` in the tree-sitter runtime of your choice.
pub const Language = opaque {};

extern fn tree_sitter_ziggy_schema() callconv(.c) *const Language;

/// Returns the tree-sitter language for Ziggy Schemas.
pub const language = tree_sitter_ziggy_schema;

test {
    _ = language();
}
