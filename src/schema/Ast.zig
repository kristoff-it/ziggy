const Ast = @This();

const std = @import("std");
const Writer = std.Io.Writer;
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;
const ZiggyAst = @import("../Ast.zig");
const ZiggyTokenizer = @import("../Tokenizer.zig");
const Tokenizer = @import("Tokenizer.zig");
const Token = Tokenizer.Token;
const Loc = Token.Loc;
const log = std.log.scoped(.ast);

has_syntax_errors: bool,
nodes: []const Node,
errors: []const Error,
scopes: Scopes = .empty,
/// Default values, in the same order as their nodes.
defaults: []const ZiggyAst = &.{},

pub fn init(gpa: Allocator, src: [:0]const u8) !Ast {
    var p: Parser = .{ .gpa = gpa, .src = src };
    return p.parse();
}

pub fn deinit(ast: Ast, gpa: Allocator) void {
    gpa.free(ast.nodes);
    gpa.free(ast.errors);
    for (ast.defaults) |d| d.deinit(gpa);
    gpa.free(ast.defaults);
    for (ast.scopes.values()) |*v| {
        v.fields.deinit(gpa);
        v.types.deinit(gpa);
    }
    @constCast(&ast.scopes).deinit(gpa);
}

/// Validating a Ziggy Document AST is necessary to detect duplicate fields.
/// A Ziggy Document that doesn't have a specific schema can always be matched
/// with the default `$ = any` schema, which is what `validateDefault` makes
/// convenient to do.
///
/// Asserts that the document does not contain errors.
/// Caller owns returned memory.
pub fn validateDefault(
    gpa: Allocator,
    ziggy_ast: ZiggyAst,
    ziggy_src: [:0]const u8,
) ![]const ValidationError {
    return default.validate(gpa, default_src, ziggy_ast, ziggy_src);
}

/// Given a node index, returns a pointer to its first child or null.
/// Use this function in contexts where the node might not have children,
/// write the code explicitly otherwise (using asserts instead of branching).
///
/// If the child is present, its idx is `parent_idx + 1`.
/// if you're trying to get the type expression of a field, use `fieldTypeExpr`.
pub fn child(ast: *const Ast, parent_idx: u32) ?*const Node {
    assert(parent_idx < ast.nodes.len);
    const child_idx = parent_idx + 1;
    if (child_idx == ast.nodes.len) return null;
    const ch = &ast.nodes[child_idx];
    if (ch.parent_idx != parent_idx) return null;
    return ch;
}

const TypeExpr = struct {
    loc: Loc,
    it: Tokenizer,
};

/// Returns the type expression of a struct/union field.
/// In case of a payloadless union field, returns null.
pub inline fn fieldTypeExpr(ast: *const Ast, field_idx: u32) ?TypeExpr {
    assert(ast.nodes[field_idx].tag == .struct_field or
        ast.nodes[field_idx].tag == .union_field);

    const field_type_idx = field_idx + 1;
    if (field_type_idx < ast.nodes.len) {
        const type_node = ast.nodes[field_type_idx];
        if (type_node.parent_idx == field_idx) {
            assert(type_node.tag == .type_expr);
            return .{
                .loc = type_node.loc,
                .it = .{ .idx = type_node.loc.start },
            };
        }
    }

    assert(ast.nodes[field_idx].tag == .union_field);
    return null;
}

/// Returns the location of the default value of a struct field.
/// In case of a field without a default value, returns null.
pub fn fieldDefault(ast: *const Ast, field_idx: u32) ?Loc {
    if (ast.nodes[field_idx].tag != .struct_field) return null;
    assert(ast.nodes[field_idx + 1].tag == .type_expr);
    const default_idx = ast.nodes[field_idx + 1].next_idx;
    return if (default_idx == 0) null else ast.nodes[default_idx].loc;
}

/// Searches recursively upwards for `type_name` starting from `starting_scope`.
/// Returns the node_idx of the found container type. Its parent_idx is the new scope.
pub fn findContainerType(ast: *const Ast, starting_scope: u32, type_name: []const u8) ?u32 {
    return findContainerTypeImpl(ast.nodes, &ast.scopes, starting_scope, type_name);
}

pub const ContainerInfo = struct {
    name: Loc,
    kind: Kind,

    pub const Kind = enum { @"struct", @"union" };
};

/// Returns name and kind for a container type (struct or union).
pub fn containerInfo(ast: *const Ast, src: [:0]const u8, container_idx: u32) ContainerInfo {
    return containerInfoImpl(ast.nodes, src, container_idx);
}

pub const Scopes = std.AutoArrayHashMapUnmanaged(u32, struct {
    fields: std.StringArrayHashMapUnmanaged(struct {
        loc: Loc,
        idx: u32,
    }),
    types: std.StringArrayHashMapUnmanaged(u32),
});

pub const Error = struct {
    main_location: Loc,
    tag: union(enum) {
        unexpected_token,
        missing_root_expr,
        missing_token: []const u8,
        missing_terminal_type,
        field_after_decl,
        unbound_docs,
        duplicate_field_name: Loc, // the original
        duplicate_type_definition: u32, // node idx of the original
        /// same as duplicate_type_definition but when the collision
        /// happens with a name from an outer scope.
        type_name_collision: u32, // node idx of the original
        undeclared_identifier,
        infinite_loop_container: ContainerInfo.Kind,
        infinite_loop_field,
        empty_union,
        unreachable_type, // TODO
        default_syntax: @FieldType(ZiggyAst.Error, "tag"),
        unsupported_default,
        invalid_default: @FieldType(ValidationError, "tag"),

        pub fn format(t: @This(), w: *Writer) !void {
            switch (t) {
                .unexpected_token => {
                    try w.print("unexpected token", .{});
                },
                .missing_root_expr => {
                    try w.print("missing root type expression", .{});
                },
                .missing_token => |msg| {
                    try w.print("missing {s}", .{msg});
                },
                .missing_terminal_type => {
                    try w.print(
                        "type expressions must terminate in a struct/union name or a type keyword",
                        .{},
                    );
                },
                .field_after_decl => {
                    try w.print("fields must be above nested struct/union declarations", .{});
                },
                .unbound_docs => {
                    try w.print("doc comments can only be placed above type declarations or struct/union fields", .{});
                },
                .duplicate_field_name => {
                    try w.print("duplicate field name", .{});
                },
                .duplicate_type_definition => {
                    try w.print("duplicate type definition", .{});
                },
                .type_name_collision => {
                    try w.print("type name collides with one in an outer scope", .{});
                },
                .undeclared_identifier => {
                    try w.print("undeclared identifier", .{});
                },
                .infinite_loop_container => |kind| switch (kind) {
                    .@"struct" => try w.print("this struct is part of an infinite loop", .{}),
                    .@"union" => try w.print("all fields of this union lead to a type part of an infinite loop", .{}),
                },
                .infinite_loop_field => {
                    try w.print("this field leads to a type part of an infinite loop", .{});
                },
                .empty_union => {
                    try w.print("unions must have at least one field", .{});
                },
                .unreachable_type => {
                    try w.print("unreferenced nested type", .{});
                },
                .unsupported_default => {
                    try w.print("default values cannot contain dictionaries or structs", .{});
                },
                inline .default_syntax, .invalid_default => |tag| try tag.format(w),
            }
        }
    },
};

pub const Node = struct {
    tag: Tag,
    loc: Loc = undefined,
    // 0 = not present
    // To disambiguate doc comments that start at index zero, when the
    // field is set, it points at the second slash in `///` so you must
    // subtract 1 before retokenizing.
    docs_offset: u32 = 0,

    parent_idx: u32,
    next_idx: u32 = 0,

    /// MUST NOT be called on a node copied outside of 'nodes'.
    fn childIdx(n: *const Node, nodes: []const Node) ?u32 {
        assert(@intFromPtr(n) > @intFromPtr(nodes.ptr));
        const node_idx = n - nodes.ptr;
        assert(node_idx < nodes.len);
        if (node_idx == nodes.len - 1) return null;
        const maybe_child_idx: u32 = @intCast(node_idx + 1);
        const maybe_child = nodes[maybe_child_idx];
        return if (maybe_child.parent_idx == node_idx)
            maybe_child_idx
        else
            null;
    }

    pub const Tag = enum {
        root,
        root_expr,
        type_expr,
        default_value, // next sibling of a struct field's type_expr
        @"struct",
        struct_field,
        @"union",
        union_field,
    };
};

const Parser = struct {
    gpa: Allocator,
    src: [:0]const u8,
    tokenizer: Tokenizer = .init,
    node_idx: u32 = 0,
    prev_loc: Loc = undefined,
    tok: Token = .{ .tag = .invalid, .loc = .{ .start = 0, .end = 0 } },
    has_syntax_errors: bool = false,
    docs_offset: u32 = 0,
    refs: std.ArrayList(Ref) = .empty,
    meta: std.ArrayList(NodeMeta) = .empty,

    scopes: Scopes = .empty,
    nodes: std.ArrayList(Node) = .empty,
    errors: std.ArrayList(Error) = .empty,
    defaults: std.ArrayList(ZiggyAst) = .empty,

    const Ref = struct {
        /// 0 means that this is a ref in the root expression
        /// in all other cases it should indicate a node id of
        /// type struct or union
        container_idx: u32,
        loc: Loc,
    };

    const NodeMeta = struct {
        node_idx: if (std.debug.runtime_safety) u32 else void,
        last_child_idx: u32 = 0,
        container_idx: u32 = 0,
        scope_slot: u32 = 0,

        // used only by container structs
        state: enum {
            container_head,
            container_fields,
            container_decls,
        } = .container_head,
    };

    fn deinit(p: *Parser) void {
        p.meta.deinit(p.gpa);
        p.nodes.deinit(p.gpa);
        p.errors.deinit(p.gpa);
        p.refs.deinit(p.gpa);
        for (p.defaults.items) |d| d.deinit(p.gpa);
        p.defaults.deinit(p.gpa);
        for (p.scopes.values()) |*v| {
            v.fields.deinit(p.gpa);
            v.types.deinit(p.gpa);
        }
        p.scopes.deinit(p.gpa);
    }

    fn findContainerType(p: *Parser, starting_scope: u32, type_name: []const u8) ?u32 {
        return findContainerTypeImpl(p.nodes.items, &p.scopes, starting_scope, type_name);
    }

    fn parse(p: *Parser) error{OutOfMemory}!Ast {
        defer p.deinit();

        p.consume();
        try p.addRoot();
        parse: switch (Node.Tag.root) {
            .root => {
                if (p.nodes.items.len == 1 and p.errors.items.len == 0) {
                    root: switch (p.tok.tag) {
                        .eof => {
                            try p.err(.{
                                .tag = .missing_root_expr,
                                .main_location = .{
                                    .start = p.prev_loc.end,
                                    .end = p.tok.loc.start,
                                },
                            });

                            return p.finalize();
                        },
                        .doc_comment_line => {
                            p.setDocs(p.tok.loc);
                            while (p.tok.tag == .doc_comment_line) : (p.consume()) {}
                            continue :root p.tok.tag;
                        },

                        .root_sigil => {
                            assert(p.node().tag == .root);
                            try p.addChild(.root_expr);
                            p.consume();
                        },

                        .eq,
                        .opt_slice_sigil,
                        .opt_dict_sigil,
                        .opt_identifier,
                        .opt_bytes_kw,
                        .opt_bool_kw,
                        .opt_int_kw,
                        .opt_float_kw,
                        .slice_sigil,
                        .dict_sigil,
                        .identifier,
                        .any_kw,
                        .bytes_kw,
                        .bool_kw,
                        .int_kw,
                        .float_kw,
                        => {
                            try p.err(.{
                                .tag = .{ .missing_token = "$" },
                                .main_location = .{
                                    .start = p.prev_loc.end,
                                    .end = p.tok.loc.start,
                                },
                            });
                            try p.addChild(.root_expr);
                            // intentional fallthrough
                        },
                        .struct_kw, .union_kw => {
                            try p.err(.{
                                .tag = .missing_root_expr,
                                .main_location = .{
                                    .start = p.prev_loc.end,
                                    .end = p.tok.loc.start,
                                },
                            });

                            const t: Node.Tag = if (p.tok.tag == .struct_kw) .@"struct" else .@"union";
                            try p.addChild(t);
                            continue :parse t;
                        },
                        else => {
                            try p.err(.{
                                .tag = .unexpected_token,
                                .main_location = p.tok.loc,
                            });

                            p.discardUntilDeclaration();
                            switch (p.tok.tag) {
                                else => unreachable,
                                .struct_kw => {
                                    try p.addChild(.@"struct");
                                    continue :parse .@"struct";
                                },
                                .union_kw => {
                                    try p.addChild(.@"union");
                                    continue :parse .@"union";
                                },
                                .eof => {
                                    return p.finalize();
                                },
                            }
                        },
                    }

                    switch (p.tok.tag) {
                        .eq => {
                            if (p.node().tag == .root) {
                                try p.addChild(.root_expr);
                            }
                            p.consume();
                        },
                        .opt_slice_sigil,
                        .opt_dict_sigil,
                        .opt_identifier,
                        .opt_bytes_kw,
                        .opt_bool_kw,
                        .opt_int_kw,
                        .opt_float_kw,
                        .slice_sigil,
                        .dict_sigil,
                        .identifier,
                        .any_kw,
                        .bytes_kw,
                        .bool_kw,
                        .int_kw,
                        .float_kw,
                        => {
                            try p.err(.{
                                .tag = .{ .missing_token = "=" },
                                .main_location = .{
                                    .start = p.prev_loc.end,
                                    .end = p.tok.loc.start,
                                },
                            });
                            // intentional fallthrough
                        },
                        else => {
                            assert(p.node().tag == .root_expr);
                            p.node().loc.end = p.prev_loc.end;
                            p.up();

                            try p.err(.{
                                .tag = .unexpected_token,
                                .main_location = p.tok.loc,
                            });

                            p.discardUntilDeclaration();
                            switch (p.tok.tag) {
                                else => unreachable,
                                .struct_kw => {
                                    try p.addChild(.@"struct");
                                    continue :parse .@"struct";
                                },
                                .union_kw => {
                                    try p.addChild(.@"union");
                                    continue :parse .@"union";
                                },
                                .eof => {
                                    return p.finalize();
                                },
                            }
                        },
                    }

                    assert(p.node().tag == .root_expr);
                    switch (p.tok.tag) {
                        .opt_slice_sigil,
                        .opt_dict_sigil,
                        .opt_identifier,
                        .opt_bytes_kw,
                        .opt_bool_kw,
                        .opt_int_kw,
                        .opt_float_kw,
                        .slice_sigil,
                        .dict_sigil,
                        .identifier,
                        .any_kw,
                        .bytes_kw,
                        .bool_kw,
                        .int_kw,
                        .float_kw,
                        => {
                            // type_expr will finalize the root_expr node
                            try p.addChild(.type_expr);
                            continue :parse .type_expr;
                        },
                        else => {
                            p.node().loc.end = p.prev_loc.end;
                            p.up();

                            try p.err(.{
                                .tag = .unexpected_token,
                                .main_location = p.tok.loc,
                            });

                            p.discardUntilDeclaration();
                            switch (p.tok.tag) {
                                else => unreachable,
                                .struct_kw => {
                                    try p.addChild(.@"struct");
                                    continue :parse .@"struct";
                                },
                                .union_kw => {
                                    try p.addChild(.@"union");
                                    continue :parse .@"union";
                                },
                                .eof => {
                                    return p.finalize();
                                },
                            }
                        },
                    }
                } else {
                    switch (p.tok.tag) {
                        .eof => return p.finalize(),
                        .struct_kw => {
                            try p.addChild(.@"struct");
                            continue :parse .@"struct";
                        },
                        .union_kw => {
                            try p.addChild(.@"union");
                            continue :parse .@"union";
                        },
                        else => {
                            try p.err(.{
                                .tag = .unexpected_token,
                                .main_location = p.tok.loc,
                            });
                            return p.finalize();
                        },
                    }
                }
            },
            .root_expr, .default_value => unreachable,
            .type_expr => {
                while (true) : (p.consume()) switch (p.tok.tag) {
                    .opt_slice_sigil, .opt_dict_sigil, .slice_sigil, .dict_sigil => continue,

                    .opt_identifier,
                    .opt_bytes_kw,
                    .opt_bool_kw,
                    .opt_int_kw,
                    .opt_float_kw,
                    .bytes_kw,
                    .int_kw,
                    .float_kw,
                    .bool_kw,
                    .any_kw,
                    .identifier,
                    => {
                        switch (p.tok.tag) {
                            .identifier, .opt_identifier => try p.ref(),
                            else => {},
                        }
                        p.node().loc.end = p.tok.loc.end;
                        p.consume();
                        break;
                    },

                    .eof => {
                        p.node().loc.end = p.tok.loc.end;
                        try p.err(.{
                            .tag = .missing_terminal_type,
                            .main_location = p.node().loc,
                        });
                        return p.finalize();
                    },

                    else => {
                        p.node().loc.end = p.prev_loc.end;
                        try p.err(.{
                            .tag = .missing_terminal_type,
                            .main_location = p.node().loc,
                        });
                        break;
                    },
                };

                p.up();
                switch (p.node().tag) {
                    .root_expr => {
                        p.node().loc.end = p.prev_loc.end;
                        p.up(); // root

                        discard: switch (p.tok.tag) {
                            else => {
                                try p.err(.{
                                    .tag = .unexpected_token,
                                    .main_location = p.tok.loc,
                                });
                                p.discardUntilDeclaration();
                                continue :discard p.tok.tag;
                            },
                            .doc_comment_line => {
                                p.setDocs(p.tok.loc);
                                while (p.tok.tag == .doc_comment_line) : (p.consume()) {}
                                continue :discard p.tok.tag;
                            },
                            .struct_kw => {
                                try p.addChild(.@"struct");
                                continue :parse .@"struct";
                            },
                            .union_kw => {
                                try p.addChild(.@"union");
                                continue :parse .@"union";
                            },
                            .eof => {
                                return p.finalize();
                            },
                        }
                    },
                    .union_field, .struct_field => {
                        if (p.node().tag == .struct_field and p.tok.tag == .eq) {
                            try p.defaultValue();
                        }
                        if (p.tok.tag == .comma) {
                            p.node().loc.end = p.tok.loc.end;
                            p.consume();
                        } else {
                            p.node().loc.end = p.prev_loc.end;
                            if (p.tok.tag == .identifier) {
                                try p.err(.{
                                    .tag = .{ .missing_token = "comma after field" },
                                    .main_location = p.prev_loc,
                                });
                            }
                        }
                        p.up(); // container element
                        continue :parse p.node().tag;
                    },
                    else => unreachable,
                }
            },
            .@"struct", .@"union" => {
                const m = p.getMeta();
                container: switch (m.state) {
                    .container_head => {
                        assert(p.tok.tag == .struct_kw or p.tok.tag == .union_kw);
                        assert(m.last_child_idx == 0);
                        p.consume();
                        switch (p.tok.tag) {
                            .identifier => p.consume(),
                            .lb => {
                                try p.err(.{
                                    .tag = .{ .missing_token = "identifier after container keyword" },
                                    .main_location = p.prev_loc,
                                });
                            },
                            else => {
                                p.node().loc.end = p.prev_loc.end;
                                p.up();

                                try p.err(.{
                                    .tag = .unexpected_token,
                                    .main_location = p.tok.loc,
                                });
                                p.discardUntilDeclaration();
                                switch (p.tok.tag) {
                                    else => unreachable,
                                    .struct_kw => {
                                        try p.addChild(.@"struct");
                                        continue :parse .@"struct";
                                    },
                                    .union_kw => {
                                        try p.addChild(.@"union");
                                        continue :parse .@"union";
                                    },
                                    .eof => {
                                        return p.finalize();
                                    },
                                }
                            },
                        }

                        switch (p.tok.tag) {
                            .lb => p.consume(),
                            else => {
                                p.node().loc.end = p.prev_loc.end;
                                p.up();

                                try p.err(.{
                                    .tag = .unexpected_token,
                                    .main_location = p.tok.loc,
                                });
                                p.discardUntilDeclaration();
                                switch (p.tok.tag) {
                                    else => unreachable,
                                    .struct_kw => {
                                        try p.addChild(.@"struct");
                                        continue :parse .@"struct";
                                    },
                                    .union_kw => {
                                        try p.addChild(.@"union");
                                        continue :parse .@"union";
                                    },
                                    .eof => {
                                        return p.finalize();
                                    },
                                }
                            },
                        }

                        if (p.tok.tag == .rb) {
                            try p.rejectDocs();
                            p.node().loc.end = p.tok.loc.end;
                            p.up();
                            p.consume();
                            discard: switch (p.tok.tag) {
                                else => {
                                    try p.err(.{
                                        .tag = .unexpected_token,
                                        .main_location = p.tok.loc,
                                    });
                                    p.discardUntilDeclaration();
                                    continue :discard p.tok.tag;
                                },
                                .rb => {
                                    try p.rejectDocs();
                                    continue :parse p.node().tag;
                                },
                                .doc_comment_line => {
                                    p.setDocs(p.tok.loc);
                                    while (p.tok.tag == .doc_comment_line) : (p.consume()) {}
                                    continue :discard p.tok.tag;
                                },
                                .struct_kw => {
                                    try p.addChild(.@"struct");
                                    continue :parse .@"struct";
                                },
                                .union_kw => {
                                    try p.addChild(.@"union");
                                    continue :parse .@"union";
                                },
                                .eof => {
                                    return p.finalize();
                                },
                            }
                        }

                        m.state = .container_fields;
                        continue :container .container_fields;
                    },

                    .container_fields,
                    .container_decls,
                    => switch (p.tok.tag) {
                        .doc_comment_line => {
                            p.setDocs(p.tok.loc);
                            while (p.tok.tag == .doc_comment_line) : (p.consume()) {}
                            continue :container m.state;
                        },
                        .identifier => {
                            switch (m.state) {
                                else => unreachable,
                                .container_decls => {
                                    try p.err(.{
                                        .tag = .field_after_decl,
                                        .main_location = p.tok.loc,
                                    });
                                },
                                .container_fields => {
                                    const gop = try p.scopes.getPtr(p.node_idx).?.fields.getOrPut(p.gpa, p.tok.loc.slice(p.src));
                                    if (gop.found_existing) {
                                        try p.err(.{
                                            .tag = .{ .duplicate_field_name = gop.value_ptr.loc },
                                            .main_location = p.tok.loc,
                                        });
                                    } else gop.value_ptr.* = .{
                                        .loc = p.tok.loc,
                                        .idx = @intCast(p.nodes.items.len),
                                    };
                                },
                            }

                            const t: Node.Tag = if (p.node().tag == .@"struct") .struct_field else .union_field;
                            try p.addChild(t);
                            continue :parse t;
                        },
                        .struct_kw, .union_kw => {
                            m.state = .container_decls;
                            const t: Node.Tag = if (p.tok.tag == .struct_kw) .@"struct" else .@"union";
                            try p.addChild(t);
                            continue :parse t;
                        },
                        .comma => {
                            try p.err(.{
                                .tag = .unexpected_token,
                                .main_location = p.tok.loc,
                            });
                            p.consume();
                            continue :container m.state;
                        },
                        .rb => {
                            p.node().loc.end = p.prev_loc.end;
                            p.up();
                            try p.rejectDocs();
                            p.consume();
                            continue :parse p.node().tag;
                        },
                        else => {
                            p.node().loc.end = p.prev_loc.end;
                            p.up();
                            try p.err(.{
                                .tag = .unexpected_token,
                                .main_location = p.tok.loc,
                            });

                            try p.rejectDocs();
                            p.discardUntilDeclaration();
                            switch (p.tok.tag) {
                                else => unreachable,
                                .struct_kw => {
                                    m.state = .container_decls;
                                    try p.addChild(.@"struct");
                                    continue :parse .@"struct";
                                },
                                .union_kw => {
                                    m.state = .container_decls;
                                    try p.addChild(.@"union");
                                    continue :parse .@"union";
                                },
                                .eof => {
                                    return p.finalize();
                                },
                            }
                        },
                    },
                }
            },

            .struct_field, .union_field => {
                assert(p.tok.tag == .identifier);
                p.consume();
                switch (p.tok.tag) {
                    .colon => p.consume(),

                    .opt_slice_sigil,
                    .opt_dict_sigil,
                    .opt_identifier,
                    .opt_bytes_kw,
                    .opt_bool_kw,
                    .opt_int_kw,
                    .opt_float_kw,
                    .slice_sigil,
                    .dict_sigil,
                    .bytes_kw,
                    .int_kw,
                    .float_kw,
                    .bool_kw,
                    .any_kw,
                    .identifier,
                    => {
                        try p.err(.{
                            .tag = .{ .missing_token = "colon after field name" },
                            .main_location = p.prev_loc,
                        });
                    },

                    .comma, .rb => {
                        if (p.node().tag == .struct_field) {
                            try p.err(.{
                                .tag = .{ .missing_token = "type expression after field name" },
                                .main_location = p.prev_loc,
                            });
                        }
                        p.node().loc.end = p.prev_loc.end;
                        p.up();
                        if (p.tok.tag == .comma) p.consume();
                        continue :parse p.node().tag;
                    },

                    .struct_kw, .union_kw => {
                        switch (p.node().tag) {
                            else => unreachable,
                            .struct_field => {
                                try p.err(.{
                                    .tag = .{ .missing_token = "type expression after field name" },
                                    .main_location = p.prev_loc,
                                });
                            },
                            .union_field => {
                                try p.err(.{
                                    .tag = .{ .missing_token = "comma after field" },
                                    .main_location = p.prev_loc,
                                });
                            },
                        }

                        p.node().loc.end = p.prev_loc.end;
                        p.up();
                        continue :parse p.node().tag;
                    },

                    else => {
                        p.node().loc.end = p.prev_loc.end;
                        p.up();
                        try p.err(.{
                            .tag = .unexpected_token,
                            .main_location = p.tok.loc,
                        });

                        try p.rejectDocs();
                        p.discardUntilDeclaration();
                        switch (p.tok.tag) {
                            else => unreachable,
                            .struct_kw, .union_kw => {
                                continue :parse .@"union";
                            },
                            .eof => {
                                return p.finalize();
                            },
                        }
                    },
                }

                switch (p.tok.tag) {
                    .opt_slice_sigil,
                    .opt_dict_sigil,
                    .opt_identifier,
                    .opt_bytes_kw,
                    .opt_bool_kw,
                    .opt_int_kw,
                    .opt_float_kw,
                    .slice_sigil,
                    .dict_sigil,
                    .bytes_kw,
                    .int_kw,
                    .float_kw,
                    .bool_kw,
                    .any_kw,
                    .identifier,
                    => {
                        try p.addChild(.type_expr);
                        continue :parse .type_expr;
                    },

                    .comma, .rb => {
                        try p.err(.{
                            .tag = .{ .missing_token = "type expression" },
                            .main_location = p.prev_loc,
                        });
                        p.node().loc.end = p.prev_loc.end;
                        p.up();
                        if (p.tok.tag == .comma) p.consume();
                        continue :parse p.node().tag;
                    },

                    .struct_kw, .union_kw => {
                        switch (p.node().tag) {
                            else => unreachable,
                            .struct_field => {
                                try p.err(.{
                                    .tag = .{ .missing_token = "type expression" },
                                    .main_location = p.prev_loc,
                                });
                            },
                            .union_field => {
                                try p.err(.{
                                    .tag = .{ .missing_token = "comma after field" },
                                    .main_location = p.prev_loc,
                                });
                            },
                        }

                        p.node().loc.end = p.prev_loc.end;
                        p.up();
                        continue :parse p.node().tag;
                    },

                    else => {
                        p.node().loc.end = p.prev_loc.end;
                        p.up();
                        try p.err(.{
                            .tag = .unexpected_token,
                            .main_location = p.tok.loc,
                        });

                        try p.rejectDocs();
                        p.discardUntilDeclaration();
                        switch (p.tok.tag) {
                            else => unreachable,
                            .struct_kw, .union_kw => {
                                continue :parse p.node().tag;
                            },
                            .eof => {
                                return p.finalize();
                            },
                        }
                    },
                }
            },
        }

        comptime unreachable;
    }

    fn defaultValue(p: *Parser) !void {
        assert(p.tok.tag == .eq);

        try p.defaults.ensureUnusedCapacity(p.gpa, 1);
        const value: ZiggyAst = try .initValue(p.gpa, p.src, .{
            .start = p.tok.loc.start,
            .end = p.tok.loc.end,
        });
        p.defaults.appendAssumeCapacity(value);

        if (value.errors.len > 0) {
            const e = value.errors[0];
            try p.err(.{
                .tag = .{ .default_syntax = e.tag },
                .main_location = .{ .start = e.main_location.start, .end = e.main_location.end },
            });
        } else for (value.nodes[1..]) |n| switch (n.tag) {
            .dict_h, .dict_v, .struct_h, .struct_v => {
                try p.err(.{
                    .tag = .unsupported_default,
                    .main_location = .{ .start = n.loc.start, .end = n.loc.end },
                });
                break;
            },
            else => {},
        };

        var end = value.nodes[0].loc.end;
        if (value.has_syntax_errors) {
            // continue after the field
            var t: ZiggyTokenizer = .{ .lines = 0, .delimiter = .none, .idx = end };
            end = while (true) {
                const tok = t.next(p.src, false);
                switch (tok.tag) {
                    .comma, .rb, .eof => break tok.loc.start,
                    else => {},
                }
            };
        } else {
            p.tok.loc = .{ .start = value.nodes[1].loc.start, .end = value.nodes[1].loc.end };
            try p.addChild(.default_value);
            p.node().loc.end = p.tok.loc.end;
            p.up();
        }
        p.tokenizer.idx = end;
        p.consume();
    }

    fn addRoot(p: *Parser) !void {
        assert(p.meta.items.len == 0);
        assert(p.nodes.items.len == 0);
        const gop = try p.scopes.getOrPut(p.gpa, 0);
        assert(!gop.found_existing);
        gop.value_ptr.* = .{ .fields = .empty, .types = .empty };

        try p.meta.append(p.gpa, .{
            .node_idx = if (std.debug.runtime_safety) 0 else {},
            .scope_slot = @intCast(gop.index),
        });
        try p.nodes.append(p.gpa, .{
            .tag = .root,
            .parent_idx = 0,
            .loc = .{ .start = 0, .end = @intCast(p.src.len) },
        });
    }

    fn consume(p: *Parser) void {
        p.prev_loc = p.tok.loc;
        p.tok = p.tokenizer.next(p.src);
        // log.debug("new tok: [{t}] '{s}'", .{ p.tok.tag, p.tok.loc.slice(p.src) });
    }

    fn node(p: *Parser) *Node {
        return &p.nodes.items[p.node_idx];
    }

    fn addChild(p: *Parser, tag: Node.Tag) !void {
        assert(p.nodes.items.len > 0);
        assert(p.meta.items.len > 0);
        assert(p.node().next_idx == 0);

        const parent_meta = p.getMeta();
        const parent_idx = p.node_idx;
        p.node_idx = @intCast(p.nodes.items.len);
        if (parent_meta.last_child_idx != 0) {
            const prev = &p.nodes.items[parent_meta.last_child_idx];
            assert(prev.next_idx == 0);
            prev.next_idx = p.node_idx;
        }
        parent_meta.last_child_idx = p.node_idx;

        const container_idx, const scope_slot: u32 = switch (tag) {
            .@"struct", .@"union" => blk: {
                add_to_parent_scope: {
                    var t: Tokenizer = .initFrom(p.tok.loc.end);
                    const name_tok = t.next(p.src);
                    if (name_tok.tag != .identifier) break :add_to_parent_scope;
                    const name = name_tok.loc.slice(p.src);
                    const gop = try p.scopes.values()[parent_meta.scope_slot].types.getOrPut(p.gpa, name);
                    if (gop.found_existing) {
                        try p.err(.{
                            .tag = .{ .duplicate_type_definition = gop.value_ptr.* },
                            .main_location = name_tok.loc,
                        });
                    } else gop.value_ptr.* = p.node_idx;
                }

                const gop = try p.scopes.getOrPut(p.gpa, p.node_idx);
                assert(!gop.found_existing);
                gop.value_ptr.* = .{ .fields = .empty, .types = .empty };
                break :blk .{ p.node_idx, @intCast(gop.index) };
            },
            else => .{ parent_meta.container_idx, parent_meta.scope_slot },
        };

        if (p.docs_offset != 0) assert(tag != .type_expr);
        try p.nodes.append(p.gpa, .{
            .tag = tag,
            .loc = .{ .start = p.tok.loc.start, .end = undefined },
            .parent_idx = parent_idx,
            .docs_offset = p.popDocs(),
        });
        try p.meta.append(p.gpa, .{
            .node_idx = if (std.debug.runtime_safety) p.node_idx else {},
            .container_idx = container_idx,
            .scope_slot = scope_slot,
        });
    }

    fn getMeta(p: *Parser) *NodeMeta {
        assert(p.nodes.items.len > 0);
        assert(p.meta.items.len > 0);
        const m = &p.meta.items[p.meta.items.len - 1];
        if (std.debug.runtime_safety) assert(m.node_idx == p.node_idx);
        return m;
    }

    fn up(p: *Parser) void {
        assert(p.meta.items.len > 1);
        assert(p.node().next_idx == 0);
        assert(p.node().loc.end != 0);
        assert(p.meta.pop().?.node_idx == if (std.debug.runtime_safety) p.node_idx else {});
        p.node_idx = p.node().parent_idx;
    }

    fn discardUntilDeclaration(p: *Parser) void {
        while (p.tok.tag != .struct_kw and
            p.tok.tag != .union_kw and
            p.tok.tag != .eof)
        {
            if (p.tok.tag == .doc_comment_line) {
                p.setDocs(p.tok.loc);
                while (p.tok.tag == .doc_comment_line) : (p.consume()) {}
            } else {
                p.docs_offset = 0;
                p.consume();
            }
        }
    }

    fn ref(p: *Parser) !void {
        assert(p.node().tag == .type_expr);
        const loc: Loc = switch (p.tok.tag) {
            .identifier => p.tok.loc,
            .opt_identifier => .{
                .start = p.tok.loc.start + 1, // skip '?'
                .end = p.tok.loc.end,
            },
            else => unreachable,
        };
        try p.refs.append(p.gpa, .{
            .container_idx = p.getMeta().container_idx,
            .loc = loc,
        });
    }

    fn err(p: *Parser, e: Error) !void {
        switch (e.tag) {
            .unbound_docs,
            .missing_token,
            .field_after_decl,
            .default_syntax,
            .unsupported_default,
            => {
                p.has_syntax_errors = true;
            },
            .unexpected_token => {
                p.has_syntax_errors = true;
                p.docs_offset = 0;
            },

            .missing_root_expr,
            .missing_terminal_type,
            .undeclared_identifier,
            .duplicate_field_name,
            .duplicate_type_definition,
            .type_name_collision,
            .infinite_loop_container,
            .infinite_loop_field,
            .empty_union,
            .unreachable_type,
            .invalid_default,
            => {},
        }
        return p.errors.append(p.gpa, e);
    }

    fn setDocs(p: *Parser, loc: Loc) void {
        assert(p.docs_offset == 0);
        p.docs_offset = loc.start + 1;
    }

    fn popDocs(p: *Parser) u32 {
        const offset = p.docs_offset;
        p.docs_offset = 0;
        return offset;
    }

    fn rejectDocs(p: *Parser) !void {
        if (p.docs_offset == 0) return;
        try p.err(.{
            .tag = .unbound_docs,
            .main_location = .{
                .start = p.docs_offset - 1,
                .end = p.docs_offset + 2,
            },
        });
    }

    fn finalize(p: *Parser) !Ast {
        while (p.node().tag != .root) {
            if (p.node().loc.end == 0) {
                p.node().loc.end = p.tok.loc.end;
            }
            p.up();
        }
        assert(p.meta.items.len == 1);

        if (p.docs_offset != 0) try p.err(.{
            .tag = .unbound_docs,
            .main_location = .{
                .start = p.docs_offset - 1,
                .end = p.docs_offset + 2,
            },
        });

        if (!p.has_syntax_errors) try p.validateIdentifiers();

        defer p.scopes = .empty;
        var ast: Ast = .{
            .has_syntax_errors = undefined,
            .nodes = try p.nodes.toOwnedSlice(p.gpa),
            .errors = &.{},
            .scopes = p.scopes,
            .defaults = try p.defaults.toOwnedSlice(p.gpa),
        };
        if (p.errors.items.len == 0) try p.validateDefaults(ast);
        ast.has_syntax_errors = p.has_syntax_errors;
        ast.errors = try p.errors.toOwnedSlice(p.gpa);
        return ast;
    }

    fn validateDefaults(p: *Parser, ast: Ast) !void {
        var idx: usize = 0;
        for (ast.nodes) |n| {
            if (n.tag != .default_value) continue;
            const value = ast.defaults[idx];
            idx += 1;

            const scope_idx = ast.nodes[n.parent_idx].parent_idx;
            const errors = try ast.validateExpr(p.gpa, p.src, scope_idx, n.parent_idx + 1, value, p.src);
            defer p.gpa.free(errors);
            for (errors) |e| try p.err(.{
                .tag = .{ .invalid_default = e.tag },
                .main_location = .{ .start = e.main_location.start, .end = e.main_location.end },
            });
        }
    }

    fn validateIdentifiers(p: *Parser) !void {
        assert(!p.has_syntax_errors);
        for (p.refs.items) |r| {
            const name = r.loc.slice(p.src);
            if (p.findContainerType(r.container_idx, name) == null) {
                try p.err(.{
                    .tag = .undeclared_identifier,
                    .main_location = r.loc,
                });
            }
        }

        for (p.scopes.keys()[1..]) |cidx| {
            const names = p.scopes.get(cidx).?.types.keys();
            var container_idx = cidx;
            while (true) {
                container_idx = p.nodes.items[container_idx].parent_idx;
                const scope = p.scopes.get(container_idx).?;
                for (names) |name| {
                    if (scope.types.get(name)) |orig| {
                        const start: u32 = @intCast(name.ptr - p.src.ptr);
                        try p.err(.{
                            .tag = .{ .type_name_collision = orig },
                            .main_location = .{
                                .start = start,
                                .end = @intCast(start + name.len),
                            },
                        });
                    }
                }
                if (container_idx == 0) break;
            }
        }

        if (p.errors.items.len > 0) return;

        var unexplored_paths: std.ArrayList(struct {
            field: FieldIterator.DirectContainerField,
            depth: u32,
            last_option: bool = true,
        }) = .empty;
        defer unexplored_paths.deinit(p.gpa);

        // key is container_idx
        var known_good_containers: std.AutoHashMapUnmanaged(u32, void) = .empty;
        defer known_good_containers.deinit(p.gpa);

        // key is a union container idx
        var loopy_unions: std.AutoHashMapUnmanaged(u32, std.ArrayList(struct {
            container_idx: u32,
            container_kind: ContainerInfo.Kind,
            container_name: Loc,
            field_name: Loc,
        })) = .empty;
        defer {
            var it = loopy_unions.iterator();
            while (it.next()) |entry| entry.value_ptr.deinit(p.gpa);
            loopy_unions.deinit(p.gpa);
        }

        // key is container_idx
        var dfs_path: std.AutoArrayHashMapUnmanaged(u32, struct {
            container_kind: ContainerInfo.Kind,
            container_name: Loc,
            outbound_field: Loc,
            last_option: bool, // always true for struct fields
        }) = .empty;
        defer dfs_path.deinit(p.gpa);

        const top_lvl_names = p.scopes.get(0).?.types;
        for (top_lvl_names.values()) |top_level_container_idx| {
            // log.debug("exploring top level type {}", .{top_level_container_idx});
            assert(unexplored_paths.items.len == 0);
            assert(dfs_path.entries.len == 0);

            if (known_good_containers.contains(top_level_container_idx)) continue;

            var fi: FieldIterator = .init(p.nodes.items, &p.scopes, p.src, top_level_container_idx);
            while (fi.nextDirectContainer()) |field| try unexplored_paths.append(p.gpa, .{
                .field = field,
                .depth = 0,
            });

            defer {
                // assert(dfs_path.entries.len == 1);
                dfs_path.shrinkRetainingCapacity(0);
            }

            explore: while (unexplored_paths.pop()) |ux| {
                dfs_path.shrinkRetainingCapacity(ux.depth);

                const source_container_idx = p.nodes.items[ux.field.node_idx].parent_idx;
                if (known_good_containers.contains(source_container_idx)) {
                    continue :explore;
                }

                const source_container = containerInfoImpl(p.nodes.items, p.src, source_container_idx);

                const gop_p = try dfs_path.getOrPut(p.gpa, source_container_idx);
                if (gop_p.found_existing) {
                    const suffix_keys = dfs_path.keys()[gop_p.index..];
                    const suffix = dfs_path.values()[gop_p.index..];
                    for (suffix_keys, suffix) |union_idx, step| {
                        // Don't report a loop if any step is a union that has not
                        // beeen exhausted yet or if it is already known to be good.
                        if (step.container_kind == .@"union" and (!step.last_option or
                            known_good_containers.contains(union_idx)))
                        {
                            log.debug("saving {} union steps for {}", .{ suffix.len, union_idx });
                            const gop_lu = try loopy_unions.getOrPut(p.gpa, union_idx);
                            if (!gop_lu.found_existing) gop_lu.value_ptr.* = .empty;
                            try gop_lu.value_ptr.ensureUnusedCapacity(p.gpa, suffix.len);
                            for (suffix_keys, suffix) |k, s| gop_lu.value_ptr.appendAssumeCapacity(.{
                                .container_idx = k,
                                .container_kind = s.container_kind,
                                .container_name = s.container_name,
                                .field_name = s.outbound_field,
                            });

                            continue :explore;
                        }
                    }

                    var loopy_containers: std.AutoArrayHashMapUnmanaged(u32, void) = .empty;
                    defer loopy_containers.deinit(p.gpa);
                    try loopy_containers.ensureUnusedCapacity(p.gpa, @intCast(suffix.len));
                    for (suffix_keys, suffix) |container_idx, step| {
                        const gop_lc = try loopy_containers.getOrPut(p.gpa, container_idx);
                        if (gop_lc.found_existing) continue;

                        try p.err(.{
                            .tag = .{ .infinite_loop_container = step.container_kind },
                            .main_location = step.container_name,
                        });

                        switch (step.container_kind) {
                            .@"struct" => {
                                try p.err(.{
                                    .tag = .infinite_loop_field,
                                    .main_location = step.outbound_field,
                                });
                            },
                            .@"union" => {
                                var kv = loopy_unions.fetchRemove(container_idx) orelse continue;
                                defer kv.value.deinit(p.gpa);
                                for (kv.value.items) |saved_step| {
                                    const gops = try loopy_containers.getOrPut(p.gpa, saved_step.container_idx);
                                    if (gops.found_existing) continue;
                                    try p.err(.{
                                        .tag = .{ .infinite_loop_container = saved_step.container_kind },
                                        .main_location = saved_step.container_name,
                                    });
                                    if (saved_step.container_kind == .@"struct") {
                                        try p.err(.{
                                            .tag = .infinite_loop_field,
                                            .main_location = saved_step.field_name,
                                        });
                                    }
                                }
                            },
                        }
                    }
                    return;
                }

                gop_p.value_ptr.* = .{
                    .container_kind = source_container.kind,
                    .container_name = source_container.name,
                    .outbound_field = ux.field.name_loc,
                    .last_option = ux.last_option,
                };

                // log.debug("field '{s}' ({}) of {t} {s} ({}) resolved to type ({})\n", .{
                //     ux.field.name_loc.slice(p.src),
                //     ux.field.node_idx,
                //     source_container.kind,
                //     source_container.name.slice(p.src),
                //     source_container_idx,
                //     ux.field.target_container_idx,
                // });

                var it = p.fieldIterator(ux.field.target_container_idx);
                switch (it.container_kind) {
                    .@"struct" => {
                        var first = true;
                        while (it.nextDirectContainer()) |field| {
                            try unexplored_paths.append(p.gpa, .{
                                .field = field,
                                .depth = @intCast(dfs_path.entries.len),
                                .last_option = first,
                            });
                            first = false;
                        }

                        if (first) {
                            for (dfs_path.keys(), dfs_path.values()) |container_idx, step| {
                                switch (step.container_kind) {
                                    .@"struct" => if (step.last_option) {
                                        try known_good_containers.put(p.gpa, container_idx, {});
                                    },
                                    .@"union" => {
                                        try known_good_containers.put(p.gpa, container_idx, {});
                                        _ = loopy_unions.remove(container_idx);
                                    },
                                }
                            }
                            continue :explore;
                        }
                    },
                    .@"union" => {
                        if (it.unionAnyTerminal()) {
                            try known_good_containers.put(p.gpa, ux.field.target_container_idx, {});
                            continue :explore;
                        }
                        var first = true;
                        while (it.nextDirectContainer()) |f| {
                            try unexplored_paths.append(p.gpa, .{
                                .field = f,
                                .depth = @intCast(dfs_path.entries.len),
                                .last_option = first,
                            });
                            first = false;
                        }

                        // no empty unions
                        if (first) return p.err(.{
                            .tag = .empty_union,
                            .main_location = ux.field.target_container_name,
                        });
                    },
                }
            }
        }

        // no loops detected, check for unreachable nested types
        // for (p.scopes.values()[1..]) |scope| {
        //     for (scope.values()) |container_idx| {
        //         if (!known_good_containers.contains(container_idx)) {
        //             try p.err(.{
        //                 .tag = .unreachable_type,
        //                 .main_location = containerInfo(p.nodes.items, p.src, container_idx).name,
        //             });
        //         }
        //     }
        // }
    }

    fn fieldIterator(p: *Parser, container_idx: u32) FieldIterator {
        return .init(p.nodes.items, &p.scopes, p.src, container_idx);
    }

    const FieldIterator = struct {
        nodes: []const Node,
        scopes: *const Scopes,
        src: [:0]const u8,
        container_kind: ContainerInfo.Kind,
        container_idx: u32,
        next_field_idx: u32,

        const DirectContainerField = struct {
            name_loc: Loc,
            node_idx: u32,
            target_container_name: Loc,
            target_container_idx: u32,
            // target_container_kind: ContainerKind,
        };

        fn init(
            nodes: []const Node,
            scopes: *const Scopes,
            src: [:0]const u8,
            container_idx: u32,
        ) FieldIterator {
            const container = &nodes[container_idx];
            const field_idx = if (container.childIdx(nodes)) |field_idx| switch (nodes[field_idx].tag) {
                .struct_field, .union_field => field_idx,
                else => 0,
            } else 0;

            return .{
                .nodes = nodes,
                .scopes = scopes,
                .src = src,
                .container_idx = container_idx,
                .next_field_idx = field_idx,
                .container_kind = switch (container.tag) {
                    .@"struct" => .@"struct",
                    .@"union" => .@"union",
                    else => unreachable,
                },
            };
        }

        fn nextDirectContainer(fi: *FieldIterator) ?DirectContainerField {
            while (fi.next_field_idx != 0) {
                const field = &fi.nodes[fi.next_field_idx];
                defer fi.next_field_idx = field.next_idx;

                switch (field.tag) {
                    else => unreachable,
                    .struct_field => assert(fi.container_kind == .@"struct"),
                    .union_field => assert(fi.container_kind == .@"union"),
                    .@"struct", .@"union" => {
                        fi.next_field_idx = 0;
                        return null;
                    },
                }

                const expr_idx = field.childIdx(fi.nodes) orelse continue;

                const expr = fi.nodes[expr_idx];
                var t: Tokenizer = .initFrom(expr.loc.start);
                const tok = t.next(fi.src);
                switch (tok.tag) {
                    else => continue,
                    .identifier => {
                        const target_idx = findContainerTypeImpl(
                            fi.nodes,
                            fi.scopes,
                            fi.container_idx,
                            tok.loc.slice(fi.src),
                        ).?;

                        const target_info = containerInfoImpl(fi.nodes, fi.src, target_idx);

                        const name_loc = blk: {
                            t.idx = field.loc.start;
                            const name_tok = t.next(fi.src);
                            assert(name_tok.tag == .identifier);
                            break :blk name_tok.loc;
                        };

                        return .{
                            .name_loc = name_loc,
                            .node_idx = fi.next_field_idx,
                            .target_container_idx = target_idx,
                            .target_container_name = target_info.name,
                            // .target_container_kind = target.kind,
                        };
                    },
                }
            } else return null;
        }

        fn unionAnyTerminal(fi: *const FieldIterator) bool {
            assert(fi.container_kind == .@"union");
            var field_idx = fi.next_field_idx;
            while (field_idx != 0) {
                const field = &fi.nodes[field_idx];
                field_idx = field.next_idx;
                switch (field.tag) {
                    else => unreachable,
                    .@"struct", .@"union" => return false,
                    .struct_field => unreachable,
                    .union_field => {
                        const expr_idx = field.childIdx(fi.nodes) orelse return true;
                        const expr = fi.nodes[expr_idx];
                        var t: Tokenizer = .initFrom(expr.loc.start);
                        switch (t.next(fi.src).tag) {
                            .identifier => continue,
                            else => return true,
                        }
                    },
                }
            } else return false;
        }
    };
};

fn containerInfoImpl(nodes: []const Node, src: [:0]const u8, container_idx: u32) ContainerInfo {
    assert(container_idx != 0);
    const container = nodes[container_idx];
    const container_kind: ContainerInfo.Kind = switch (container.tag) {
        .@"struct" => .@"struct",
        .@"union" => .@"union",
        else => unreachable,
    };
    var t: Tokenizer = .initFrom(container.loc.start);
    _ = t.next(src);
    const tok = t.next(src);
    assert(tok.tag == .identifier);
    const container_name_loc = tok.loc;
    return .{
        .name = container_name_loc,
        .kind = container_kind,
    };
}

/// Asserts that the Ast it's called on has no syntax errors that prevent
/// formatting from happening.
pub fn fmt(ast: Ast, src: [:0]const u8) Fmt {
    assert(!ast.has_syntax_errors);
    return .{ .nodes = ast.nodes, .defaults = ast.defaults, .src = src };
}

const Fmt = struct {
    nodes: []const Node,
    defaults: []const ZiggyAst,
    src: [:0]const u8,

    pub fn format(f: Fmt, w: *Writer) !void {
        assert(f.nodes.len > 0);
        assert(f.nodes[0].tag == .root);
        if (f.nodes.len == 1) return;

        var container_idx: u32 = if (f.nodes[1].tag == .root_expr) blk: {
            const expr = &f.nodes[f.nodes[1].childIdx(f.nodes).?];
            assert(expr.tag == .type_expr);
            try f.printDocs(&f.nodes[1], w, 0);
            try w.writeAll("$ = ");
            const expr_src = expr.loc.slice(f.src);
            var it = std.mem.tokenizeAny(u8, expr_src, " \t\r\n");
            while (it.next()) |tok| try w.writeAll(tok);
            const next_idx = f.nodes[1].next_idx;
            if (next_idx == 0) return;
            break :blk next_idx;
        } else 1;

        try w.writeAll("\n\n");
        var next_default: u32 = 0;
        var indent: u32 = 0;
        var direction: enum { enter, leave } = .enter;
        container: while (container_idx != 0) {
            const c = &f.nodes[container_idx];
            assert(c.tag == .@"struct" or c.tag == .@"union");

            direction: switch (direction) {
                .enter => {
                    const container_src = f.src[c.loc.start..]; // preserves null terminator
                    var t: Tokenizer = .init;
                    const container_kw = t.next(container_src);
                    assert(container_kw.tag == .struct_kw or container_kw.tag == .union_kw);
                    const name = t.next(container_src);
                    assert(name.tag == .identifier);
                    try f.printDocs(c, w, indent);
                    try w.splatByteAll(' ', indent * 4);
                    try w.print("{t} {s} {{", .{ c.tag, name.loc.slice(container_src) });
                    indent += 1;
                    var body_idx = c.childIdx(f.nodes) orelse {
                        direction = .leave;
                        continue :direction .leave;
                    };
                    try w.writeAll("\n");
                    var last_was_field = false;
                    while (body_idx != 0) {
                        const elem = &f.nodes[body_idx];
                        switch (elem.tag) {
                            else => unreachable,
                            .@"struct", .@"union" => {
                                if (last_was_field) try w.writeAll("\n");
                                direction = .enter;
                                container_idx = body_idx;
                                continue :container;
                            },
                            .struct_field, .union_field => {
                                const field_src = f.src[elem.loc.start..];
                                var field_t: Tokenizer = .init;
                                const field_name = field_t.next(field_src);
                                assert(field_name.tag == .identifier);
                                try f.printDocs(elem, w, indent);
                                try w.splatByteAll(' ', indent * 4);
                                if (elem.childIdx(f.nodes)) |expr_idx| {
                                    try w.print("{s}: ", .{field_name.loc.slice(field_src)});
                                    const expr_src = f.nodes[expr_idx].loc.slice(f.src);
                                    var it = std.mem.tokenizeAny(u8, expr_src, " \t\r\n");
                                    while (it.next()) |tok| try w.writeAll(tok);
                                    if (f.nodes[expr_idx].next_idx != 0) {
                                        const value = f.defaults[next_default];
                                        next_default += 1;
                                        try w.writeAll(" =");
                                        if (value.nodes[1].tag != .bytes_multiline) try w.writeByte(' ');
                                        try value.renderValue(f.src, indent, w);
                                    }
                                } else {
                                    try w.writeAll(field_name.loc.slice(field_src));
                                }

                                try w.writeAll(",\n");
                                if (elem.next_idx == 0) {
                                    direction = .leave;
                                    continue :direction .leave;
                                } else {
                                    const next_elem = f.nodes[elem.next_idx];
                                    const next_is_field = switch (next_elem.tag) {
                                        .struct_field, .union_field => true,
                                        else => false,
                                    };

                                    const next_start = if (next_elem.docs_offset != 0)
                                        next_elem.docs_offset
                                    else
                                        next_elem.loc.start;

                                    if (next_is_field and std.mem.count(
                                        u8,
                                        f.src[elem.loc.end..next_start],
                                        "\n",
                                    ) > 1) try w.writeAll("\n");
                                }

                                body_idx = elem.next_idx;
                                last_was_field = true;
                            },
                        }
                    }

                    direction = .leave;
                    continue :direction .leave;
                },
                .leave => {
                    indent -= 1;
                    if (c.childIdx(f.nodes) != null) try w.splatByteAll(' ', indent * 4);
                    try w.writeAll("}\n");

                    if (c.next_idx != 0) {
                        const next_elem = f.nodes[c.next_idx];
                        const next_start = if (next_elem.docs_offset != 0)
                            next_elem.docs_offset
                        else
                            next_elem.loc.start;
                        if (std.mem.count(u8, f.src[c.loc.end..next_start], "\n") > 1) {
                            try w.writeAll("\n");
                        }
                        direction = .enter;
                        container_idx = c.next_idx;
                        continue :container;
                    }

                    if (c.parent_idx == 0) return;
                    assert(direction == .leave);
                    container_idx = c.parent_idx;
                    continue :container;
                },
            }
        }
    }

    fn printDocs(f: Fmt, n: *const Node, w: *Writer, indent: u32) !void {
        if (n.docs_offset == 0) return;
        const docs_src = f.src[n.docs_offset - 1 ..];

        var t: Tokenizer = .init;
        while (true) {
            const tok = t.next(docs_src);
            if (tok.tag != .doc_comment_line) return;
            const line = std.mem.trimEnd(u8, tok.loc.slice(docs_src), " \t\r");
            try w.splatByteAll(' ', indent * 4);
            try w.print("{s}\n", .{line});
        }
    }
};

pub const ValidationError = struct {
    main_location: ZiggyTokenizer.Token.Loc,
    tag: union(enum) {
        mismatch: struct {
            expected: []const u8,
            found: ZiggyAst.Node.Tag,
        },
        unknown_union_case,
        // union in ziggy document should be enum
        erroneous_union_case_value,
        // enum in ziggy document should be union
        missing_union_value: []const u8, // type expr of the missing value
        // 'field' can be both struct and dict fields
        duplicate_field,
        missing_field: []const u8, // name of the missing field
        unknown_field,

        pub fn format(t: @This(), w: *Writer) !void {
            switch (t) {
                .duplicate_field => {
                    try w.print("duplicate field", .{});
                },
                .unknown_union_case => {
                    try w.print("schema: unknown union case", .{});
                },
                .erroneous_union_case_value => {
                    try w.print("schema: union case with unexpected value", .{});
                },
                .missing_union_value => |value| {
                    try w.print("schema: missing union value of type {s}", .{value});
                },
                .unknown_field => {
                    try w.print("schema: unknown field", .{});
                },
                .missing_field => |name| {
                    try w.print("schema: missing field '{s}'", .{name});
                },
                .mismatch => |sm| {
                    try w.print("schema: expected {s} found {s}", .{
                        sm.expected,
                        switch (sm.found) {
                            .missing_value => unreachable,
                            .root => "(empty document)",
                            .braceless_struct => "braceless struct",
                            .struct_h, .struct_v, .struct_v_fixup, .struct_field => "struct",
                            .dict_h, .dict_v, .dict_field => "{:}",
                            .array_h, .array_v, .array_element => "[]",
                            .@"union" => "union",
                            .@"enum" => "enum",
                            .bytes_no_escapes, .bytes_escapes_or_invalid, .bytes_multiline => "bytes",
                            .integer => "int",
                            .float => "float",
                            .bool => "bool",
                            .null => "null",
                        },
                    });
                },
            }
        }
    },
};

/// Validates a Ziggy Document against a Ziggy Schema.
///
/// Asserts that the schema does not contain errors.
/// Asserts that the document does not contain errors.
/// Caller owns returned memory.
pub fn validate(
    schema_ast: Ast,
    gpa: Allocator,
    schema_src: [:0]const u8,
    ziggy_ast: ZiggyAst,
    ziggy_src: [:0]const u8,
) ![]const ValidationError {
    return schema_ast.validateExpr(gpa, schema_src, 0, 2, ziggy_ast, ziggy_src);
}

fn validateExpr(
    schema_ast: Ast,
    gpa: Allocator,
    schema_src: [:0]const u8,
    // where to start looking up the identifiers in the type expression
    scope_idx: u32,
    expr_idx: u32,
    ziggy_ast: ZiggyAst,
    ziggy_src: [:0]const u8,
) ![]const ValidationError {
    assert(schema_ast.errors.len == 0);
    assert(ziggy_ast.errors.len == 0);

    var type_expr_stack: std.ArrayList(Token) = .empty;
    try type_expr_stack.append(gpa, .{ .tag = .root_sigil, .loc = .{ .start = 0, .end = 0 } });
    defer type_expr_stack.deinit(gpa);
    var type_expr_idx: u32 = 1;

    var any_ziggy_start: ?*const ZiggyAst.Node = null;
    var scopes_stack: std.ArrayList(u32) = .empty;
    try scopes_stack.append(gpa, scope_idx);
    defer scopes_stack.deinit(gpa);

    var seen_fields_stack: std.ArrayList(union(enum) {
        @"struct": std.DynamicBitSetUnmanaged,
        dict: std.StringHashMapUnmanaged(void),
    }) = .empty;
    defer {
        for (seen_fields_stack.items) |*elem| switch (elem.*) {
            .@"struct" => |*s| s.deinit(gpa),
            .dict => |*d| d.deinit(gpa),
        };
        seen_fields_stack.deinit(gpa);
    }

    var errors: std.ArrayList(ValidationError) = .empty;
    defer errors.deinit(gpa);

    try schema_ast.loadExpr(gpa, schema_src, &type_expr_stack, expr_idx);
    if (type_expr_stack.items[type_expr_idx].tag == .any_kw) {
        any_ziggy_start = &ziggy_ast.nodes[0];
    }

    var ziggy_it = ziggy_ast.iterator();
    while (true) {
        const ev = ziggy_it.next();

        // std.debug.print("any_ziggy_start = {?*}\n", .{any_ziggy_start});
        // std.debug.print("expr idx = {}\n", .{type_expr_idx});
        // for (type_expr_stack.items, 0..) |expr, idx| {
        //     std.debug.print("expr[{}] = '{s}'\n", .{ idx, expr.loc.slice(schema_src) });
        // }
        // for (seen_fields_stack.items, 0..) |tag, idx| {
        //     std.debug.print("seen[{}] = {t}\n", .{ idx, tag });
        // }
        // std.debug.print("validate ev: {any}\n", .{ev});

        var expr = type_expr_stack.items[type_expr_idx];
        switch (ev) {
            .enter => |node| {
                switch (node.tag) {
                    .root, .missing_value => unreachable,
                    .null => {
                        switch (expr.tag) {
                            .any_kw,
                            .opt_slice_sigil,
                            .opt_dict_sigil,
                            .opt_identifier,
                            .opt_bytes_kw,
                            .opt_bool_kw,
                            .opt_int_kw,
                            .opt_float_kw,
                            => {},
                            else => {
                                try errors.append(gpa, .{
                                    .tag = .{
                                        .mismatch = .{
                                            .found = node.tag,
                                            .expected = expr.loc.slice(schema_src),
                                        },
                                    },
                                    .main_location = node.loc,
                                });
                                continue;
                            },
                        }
                    },
                    .bool => {
                        switch (expr.tag) {
                            .any_kw, .bool_kw, .opt_bool_kw => {},
                            else => {
                                try errors.append(gpa, .{
                                    .tag = .{
                                        .mismatch = .{
                                            .found = node.tag,
                                            .expected = expr.loc.slice(schema_src),
                                        },
                                    },
                                    .main_location = node.loc,
                                });
                                continue;
                            },
                        }
                    },
                    .integer => {
                        switch (expr.tag) {
                            .any_kw, .int_kw, .float_kw, .opt_int_kw, .opt_float_kw => {},
                            else => {
                                try errors.append(gpa, .{
                                    .tag = .{
                                        .mismatch = .{
                                            .found = node.tag,
                                            .expected = expr.loc.slice(schema_src),
                                        },
                                    },
                                    .main_location = node.loc,
                                });
                                continue;
                            },
                        }
                    },
                    .float => {
                        switch (expr.tag) {
                            .any_kw, .float_kw, .opt_float_kw => {},
                            else => {
                                try errors.append(gpa, .{
                                    .tag = .{
                                        .mismatch = .{
                                            .found = node.tag,
                                            .expected = expr.loc.slice(schema_src),
                                        },
                                    },
                                    .main_location = node.loc,
                                });
                                continue;
                            },
                        }
                    },
                    .bytes_no_escapes, .bytes_escapes_or_invalid, .bytes_multiline => {
                        switch (expr.tag) {
                            .any_kw, .bytes_kw, .opt_bytes_kw => {},
                            else => {
                                try errors.append(gpa, .{
                                    .tag = .{
                                        .mismatch = .{
                                            .found = node.tag,
                                            .expected = expr.loc.slice(schema_src),
                                        },
                                    },
                                    .main_location = node.loc,
                                });
                                continue;
                            },
                        }
                    },
                    .@"enum" => {
                        switch (expr.tag) {
                            .any_kw => {},
                            .identifier, .opt_identifier => {
                                const scope = scopes_stack.last().?;
                                const container_name = expr.loc.slice(schema_src);
                                const search_name = switch (expr.tag) {
                                    .identifier => container_name,
                                    .opt_identifier => container_name[1..], // skip '?'
                                    else => unreachable,
                                };
                                const container_idx = schema_ast.findContainerType(scope, search_name).?;
                                const info = containerInfoImpl(
                                    schema_ast.nodes,
                                    schema_src,
                                    container_idx,
                                );
                                switch (info.kind) {
                                    .@"struct" => {
                                        try errors.append(gpa, .{
                                            .tag = .{
                                                .mismatch = .{
                                                    .found = node.tag,
                                                    .expected = expr.loc.slice(schema_src),
                                                },
                                            },
                                            .main_location = node.loc,
                                        });
                                    },
                                    .@"union" => {
                                        const name_raw = node.loc.slice(ziggy_src);
                                        const name = name_raw[1..]; //skip '.'
                                        const field = schema_ast.scopes.get(container_idx).?.fields.get(name) orelse {
                                            try errors.append(gpa, .{
                                                .tag = .unknown_union_case,
                                                .main_location = node.loc,
                                            });
                                            continue;
                                        };

                                        const maybe_child_idx = field.idx + 1;
                                        if (maybe_child_idx < schema_ast.nodes.len and
                                            schema_ast.nodes[maybe_child_idx].parent_idx == field.idx)
                                        {
                                            const child_loc = schema_ast.nodes[maybe_child_idx].loc;
                                            try errors.append(gpa, .{
                                                .tag = .{ .missing_union_value = child_loc.slice(schema_src) },
                                                .main_location = node.loc,
                                            });
                                        }
                                    },
                                }
                            },
                            else => {
                                try errors.append(gpa, .{
                                    .tag = .{
                                        .mismatch = .{
                                            .found = node.tag,
                                            .expected = expr.loc.slice(schema_src),
                                        },
                                    },
                                    .main_location = node.loc,
                                });
                            },
                        }
                    },
                    .@"union" => {
                        switch (expr.tag) {
                            .any_kw => if (any_ziggy_start == null) {
                                any_ziggy_start = node;
                            },
                            .identifier, .opt_identifier => {
                                const scope = scopes_stack.last().?;
                                const container_name = expr.loc.slice(schema_src);
                                const search_name = switch (expr.tag) {
                                    .identifier => container_name,
                                    .opt_identifier => container_name[1..], // skip '?'
                                    else => unreachable,
                                };
                                const container_idx = schema_ast.findContainerType(scope, search_name).?;
                                const info = containerInfoImpl(schema_ast.nodes, schema_src, container_idx);
                                switch (info.kind) {
                                    .@"struct" => {
                                        try errors.append(gpa, .{
                                            .tag = .{
                                                .mismatch = .{
                                                    .found = .@"union",
                                                    .expected = expr.loc.slice(schema_src),
                                                },
                                            },
                                            .main_location = node.loc,
                                        });
                                        ziggy_it.skip();
                                        assert(ziggy_it.next() == .exit);
                                        continue;
                                    },
                                    .@"union" => {
                                        log.debug("union '{s}' -> {}", .{ search_name, container_idx });
                                        var t: ZiggyTokenizer = .{
                                            .lines = 0,
                                            .delimiter = .none,
                                            .idx = node.loc.start,
                                        };
                                        const name_tok = t.next(ziggy_src, true);
                                        assert(name_tok.tag == .union_case);
                                        const name_raw = name_tok.loc.slice(ziggy_src);
                                        const name = name_raw[1 .. name_raw.len - 1]; //skip '.' and '('
                                        const field = schema_ast.scopes.get(container_idx).?.fields.get(name) orelse {
                                            try errors.append(gpa, .{
                                                .tag = .unknown_union_case,
                                                .main_location = node.loc,
                                            });
                                            ziggy_it.skip();
                                            assert(ziggy_it.next() == .exit);
                                            continue;
                                        };

                                        const maybe_child_idx = field.idx + 1;
                                        assert(schema_ast.nodes.len >= maybe_child_idx);
                                        if (maybe_child_idx == schema_ast.nodes.len or
                                            schema_ast.nodes[maybe_child_idx].parent_idx != field.idx)
                                        {
                                            try errors.append(gpa, .{
                                                .tag = .erroneous_union_case_value,
                                                .main_location = node.loc,
                                            });
                                            ziggy_it.skip();
                                            assert(ziggy_it.next() == .exit);
                                            continue;
                                        }

                                        try schema_ast.loadExpr(
                                            gpa,
                                            schema_src,
                                            &type_expr_stack,
                                            maybe_child_idx,
                                        );

                                        type_expr_idx += 1;
                                        if (type_expr_stack.items[type_expr_idx].tag == .any_kw) {
                                            if (any_ziggy_start == null) any_ziggy_start = node;
                                        }

                                        if (any_ziggy_start == null) {
                                            try scopes_stack.append(gpa, container_idx);
                                        }
                                    },
                                }
                            },
                            else => {
                                try errors.append(gpa, .{
                                    .tag = .{
                                        .mismatch = .{
                                            .found = node.tag,
                                            .expected = expr.loc.slice(schema_src),
                                        },
                                    },
                                    .main_location = node.loc,
                                });
                                ziggy_it.skip();
                                assert(ziggy_it.next() == .exit);
                                continue;
                            },
                        }
                    },
                    .dict_h, .dict_v => {
                        try seen_fields_stack.append(gpa, .{ .dict = .empty });
                        switch (expr.tag) {
                            .any_kw, .dict_sigil, .opt_dict_sigil => {},
                            else => {
                                try errors.append(gpa, .{
                                    .tag = .{
                                        .mismatch = .{
                                            .found = node.tag,
                                            .expected = expr.loc.slice(schema_src),
                                        },
                                    },
                                    .main_location = node.loc,
                                });
                                ziggy_it.skip();
                                continue;
                            },
                        }
                    },
                    .braceless_struct, .struct_v, .struct_h, .struct_v_fixup => {
                        switch (expr.tag) {
                            .any_kw => {
                                // If we don't have precise schema information for this struct
                                // we just treat is as a dict, see the corresponding handling in
                                // the exit event case.
                                try seen_fields_stack.append(gpa, .{ .dict = .empty });
                            },
                            .identifier, .opt_identifier => {
                                const scope = scopes_stack.last().?;
                                const container_name = expr.loc.slice(schema_src);
                                const search_name = switch (expr.tag) {
                                    .identifier => container_name,
                                    .opt_identifier => container_name[1..], // skip '?'
                                    else => unreachable,
                                };

                                log.debug("search name = '{s}' scope = {}", .{ search_name, scope });
                                const container_idx = schema_ast.findContainerType(scope, search_name).?;
                                const info = containerInfoImpl(schema_ast.nodes, schema_src, container_idx);
                                switch (info.kind) {
                                    .@"union" => {
                                        try errors.append(gpa, .{
                                            .tag = .{
                                                .mismatch = .{
                                                    .found = node.tag,
                                                    .expected = expr.loc.slice(schema_src),
                                                },
                                            },
                                            .main_location = node.loc,
                                        });
                                        ziggy_it.skip();
                                        assert(ziggy_it.next() == .exit);
                                        continue;
                                    },
                                    .@"struct" => {
                                        log.debug("struct '{s}' -> {}", .{ search_name, container_idx });
                                        try scopes_stack.append(gpa, container_idx);
                                        const size = schema_ast.scopes.get(container_idx).?.fields.count();
                                        try seen_fields_stack.append(gpa, .{
                                            .@"struct" = try .initEmpty(gpa, size),
                                        });
                                    },
                                }
                            },
                            else => {
                                try errors.append(gpa, .{
                                    .tag = .{
                                        .mismatch = .{
                                            .found = node.tag,
                                            .expected = expr.loc.slice(schema_src),
                                        },
                                    },
                                    .main_location = node.loc,
                                });
                                ziggy_it.skip();
                                assert(ziggy_it.next() == .exit);
                                continue;
                            },
                        }
                    },
                    .dict_field, .struct_field => {
                        var t: ZiggyTokenizer = .{
                            .lines = 0,
                            .delimiter = .none,
                            .idx = node.loc.start,
                        };
                        const name_tok = t.next(ziggy_src, true);
                        const name_raw = name_tok.loc.slice(ziggy_src);
                        const name = switch (name_tok.tag) {
                            .identifier => name_raw[1..], // skip '.'
                            .bytes_no_escapes, .bytes_escapes_or_invalid => name_raw[1 .. name_raw.len - 1], // skip quotes
                            else => unreachable,
                        };
                        const seen = &seen_fields_stack.items[seen_fields_stack.items.len - 1];
                        switch (seen.*) {
                            .@"struct" => |*bits| {
                                assert(expr.tag != .any_kw);
                                const scope = schema_ast.scopes.get(scopes_stack.last().?).?;
                                const field_slot = scope.fields.getIndex(name) orelse {
                                    try errors.append(gpa, .{
                                        .tag = .unknown_field,
                                        .main_location = node.loc,
                                    });
                                    ziggy_it.skip();
                                    assert(ziggy_it.next() == .exit);
                                    continue;
                                };
                                if (bits.isSet(field_slot)) {
                                    try errors.append(gpa, .{
                                        .tag = .duplicate_field,
                                        .main_location = name_tok.loc,
                                    });
                                    ziggy_it.skip();
                                    assert(ziggy_it.next() == .exit);
                                    continue;
                                }
                                bits.set(field_slot);
                                if (expr.tag != .any_kw) {
                                    const field = scope.fields.values()[field_slot];
                                    const old_len = type_expr_stack.items.len;
                                    assert(type_expr_idx == old_len - 1);
                                    try schema_ast.loadExpr(gpa, schema_src, &type_expr_stack, field.idx + 1);
                                    assert(type_expr_stack.items.len > old_len);
                                    type_expr_idx += 1;
                                    if (type_expr_stack.items[type_expr_idx].tag == .any_kw) {
                                        if (any_ziggy_start == null) any_ziggy_start = node;
                                    }
                                }
                            },
                            .dict => |*map| {
                                if (expr.tag != .any_kw) {
                                    type_expr_idx += 1;
                                    if (type_expr_stack.items[type_expr_idx].tag == .any_kw) {
                                        if (any_ziggy_start == null) any_ziggy_start = node;
                                    }
                                }
                                const gop = try map.getOrPut(gpa, name);
                                if (gop.found_existing) {
                                    try errors.append(gpa, .{
                                        .tag = .duplicate_field,
                                        .main_location = name_tok.loc,
                                    });
                                }
                            },
                        }
                    },
                    .array_h, .array_v => {
                        switch (expr.tag) {
                            .any_kw, .slice_sigil, .opt_slice_sigil => {},
                            else => {
                                try errors.append(gpa, .{
                                    .tag = .{
                                        .mismatch = .{
                                            .found = node.tag,
                                            .expected = expr.loc.slice(schema_src),
                                        },
                                    },
                                    .main_location = node.loc,
                                });
                                ziggy_it.skip();
                                continue;
                            },
                        }
                    },
                    .array_element => {
                        if (expr.tag == .any_kw) {
                            if (any_ziggy_start == null) any_ziggy_start = node;
                        } else {
                            type_expr_idx += 1;
                        }
                    },
                }
            },
            .exit => |node| {
                switch (node.tag) {
                    .root,
                    .missing_value,
                    .null,
                    .integer,
                    .float,
                    .bool,
                    .bytes_no_escapes,
                    .bytes_escapes_or_invalid,
                    .bytes_multiline,
                    .@"enum",
                    => unreachable,
                    .dict_h, .dict_v => {
                        var discarded = seen_fields_stack.pop().?;
                        discarded.dict.deinit(gpa);
                    },
                    .braceless_struct, .struct_h, .struct_v, .struct_v_fixup => {
                        var seen = seen_fields_stack.pop().?;
                        switch (seen) {
                            .@"struct" => |*bits| {
                                const container_idx = scopes_stack.pop().?;
                                const scope = schema_ast.scopes.get(container_idx).?;
                                var it = bits.iterator(.{ .kind = .unset });
                                while (it.next()) |field_idx| {
                                    // Fields of outer type '?', '{:}' and '[]' can be omitted, and so can
                                    // fields that have a default value.
                                    const scope_field = scope.fields.values()[field_idx];
                                    const offset = schema_ast.nodes[scope_field.idx + 1].loc.start;
                                    switch (schema_src[offset]) {
                                        '?', '{', '[' => continue,
                                        else => if (schema_ast.fieldDefault(scope_field.idx) == null) try errors.append(gpa, .{
                                            .tag = .{
                                                .missing_field = scope_field.loc.slice(
                                                    schema_src,
                                                ),
                                            },
                                            .main_location = .{
                                                .start = node.loc.end - 1,
                                                .end = node.loc.end,
                                            },
                                        }),
                                    }
                                }
                                bits.deinit(gpa);
                            },
                            .dict => |*dict| {
                                // This can happen when we are inside of `any`. We don't have precise type
                                // information so we have to treat the struct as a dict.
                                dict.deinit(gpa);
                            },
                        }
                    },
                    .struct_field => {
                        const start = any_ziggy_start orelse {
                            type_expr_stack.items.len = type_expr_idx;
                            type_expr_idx -= 1;
                            continue;
                        };

                        assert(type_expr_stack.items[type_expr_idx].tag == .any_kw);
                        if (node == start) {
                            type_expr_stack.items.len = type_expr_idx;
                            any_ziggy_start = null;
                            type_expr_idx -= 1;
                        }
                    },
                    .@"union", .dict_field, .array_element => {
                        const start = any_ziggy_start orelse {
                            if (node.tag == .@"union") {
                                const container_idx = scopes_stack.pop().?;
                                assert(containerInfoImpl(schema_ast.nodes, schema_src, container_idx).kind == .@"union");

                                type_expr_stack.items.len = type_expr_idx;
                            }
                            type_expr_idx -= 1;
                            continue;
                        };

                        assert(type_expr_stack.items[type_expr_idx].tag == .any_kw);
                        if (node == start) {
                            any_ziggy_start = null;
                            type_expr_idx -= 1;
                        }
                    },
                    .array_h, .array_v => {},
                }
            },
            .done => {
                if (ziggy_ast.nodes.len == 1) switch (expr.tag) {
                    else => unreachable,
                    .root_sigil, .any_kw => {
                        // Empty file is ok
                    },
                    .slice_sigil,
                    .dict_sigil,
                    .bytes_kw,
                    .bool_kw,
                    .int_kw,
                    .float_kw,
                    .opt_slice_sigil,
                    .opt_dict_sigil,
                    .opt_bytes_kw,
                    .opt_bool_kw,
                    .opt_int_kw,
                    .opt_float_kw,
                    => {
                        try errors.append(gpa, .{
                            .tag = .{
                                .mismatch = .{
                                    .expected = expr.tag.lexeme(),
                                    .found = .root,
                                },
                            },
                            .main_location = .{ .start = 0, .end = 0 },
                        });
                    },
                    .opt_identifier, .identifier => {
                        const expr_src = expr.loc.slice(schema_src);
                        const container_name = switch (expr.tag) {
                            else => unreachable,
                            .identifier => expr_src,
                            .opt_identifier => expr_src[1..],
                        };

                        const container_scope = schema_ast.scopes.get(0).?;
                        if (container_scope.types.get(container_name)) |container_idx| {
                            switch (schema_ast.nodes[container_idx].tag) {
                                else => unreachable,
                                .@"struct" => {
                                    const scope = schema_ast.scopes.get(container_idx).?;
                                    for (scope.fields.values()) |scope_field| {
                                        const offset = schema_ast.nodes[scope_field.idx + 1].loc.start;
                                        switch (schema_src[offset]) {
                                            '?', '{', '[' => {},
                                            else => if (schema_ast.fieldDefault(scope_field.idx) == null) try errors.append(gpa, .{
                                                .tag = .{ .missing_field = scope_field.loc.slice(schema_src) },
                                                .main_location = .{ .start = 0, .end = 0 },
                                            }),
                                        }
                                    }
                                },
                                .@"union" => {
                                    try errors.append(gpa, .{
                                        .tag = .{
                                            .mismatch = .{
                                                .expected = container_name,
                                                .found = .root,
                                            },
                                        },
                                        .main_location = .{ .start = 0, .end = 0 },
                                    });
                                },
                            }
                        }
                    },
                };
                return errors.toOwnedSlice(gpa);
            },
        }
    }
}

fn loadExpr(
    schema_ast: Ast,
    gpa: Allocator,
    schema_src: [:0]const u8,
    stack: *std.ArrayList(Token),
    node_idx: u32,
) !void {
    var tokenizer: Tokenizer = .initFrom(schema_ast.nodes[node_idx].loc.start);
    log.debug("load expr start", .{});
    while (true) {
        const t = tokenizer.next(schema_src);
        log.debug("loadexpr: '{s}'", .{t.loc.slice(schema_src)});
        switch (t.tag) {
            .opt_slice_sigil,
            .opt_dict_sigil,
            .opt_identifier,
            .opt_bytes_kw,
            .opt_bool_kw,
            .opt_int_kw,
            .opt_float_kw,
            .slice_sigil,
            .dict_sigil,
            .identifier,
            .bytes_kw,
            .int_kw,
            .float_kw,
            .bool_kw,
            .any_kw,
            => {
                try stack.append(gpa, t);
            },
            else => break,
        }
    }
}

pub const ResolvedOffset = struct {
    scope_idx: u32,
    field_idx: u32,
    expr_it: Tokenizer,
    ziggy_idx: u32,
};

/// Resolves an offset in a Ziggy document to a corresponding schema node, which
/// can then be used for providing documentation, goto definition, etc.
/// Returns `null` in case of resolution failure, which can happen if the Ziggy
/// document contains errors.
///
/// Asserts that the schema does not contain errors.
pub fn resolveZiggyOffset(
    schema_ast: Ast,
    schema_src: [:0]const u8,
    ziggy_ast: ZiggyAst,
    ziggy_src: [:0]const u8,
    ziggy_offset: u32,
) ?ResolvedOffset {
    assert(schema_ast.errors.len == 0);

    var scope_idx: u32 = 0;
    var type_expr_idx: u32 = 2; // root_expr
    var tokenizer: Tokenizer = .initFrom(schema_ast.nodes[type_expr_idx].loc.start);

    var ziggy_idx: u32 = 1;
    var ziggy_node = ziggy_ast.nodes[ziggy_idx];

    outer: while (true) {
        log.debug("resolve: scope_idx: {}, ziggy_idx: {} ({t}), schema_idx: {}\n", .{
            scope_idx,
            ziggy_idx,
            ziggy_node.tag,
            type_expr_idx,
        });

        if (ziggy_node.loc.start > ziggy_offset or ziggy_node.loc.end <= ziggy_offset) {
            return null;
        }

        const t = tokenizer.next(schema_src);
        switch (t.tag) {
            .slice_sigil, .opt_slice_sigil => switch (ziggy_node.tag) {
                .null => if (t.tag == .opt_slice_sigil) return .{
                    .scope_idx = scope_idx,
                    .field_idx = type_expr_idx - 1,
                    .expr_it = tokenizer,
                    .ziggy_idx = ziggy_idx,
                } else return null,
                .array_h, .array_v => {
                    var child_idx = ziggy_idx + 1;
                    if (child_idx == ziggy_ast.nodes.len or
                        ziggy_ast.nodes[child_idx].parent_idx != ziggy_idx) return .{
                        .scope_idx = scope_idx,
                        .field_idx = type_expr_idx - 1,
                        .expr_it = tokenizer,
                        .ziggy_idx = ziggy_idx,
                    };
                    while (child_idx != 0) {
                        const ch = ziggy_ast.nodes[child_idx];
                        defer child_idx = ch.next_idx;

                        log.debug("resolving array child {} [{s}] {any} ", .{
                            child_idx,
                            ch.loc.slice(ziggy_src),
                            ch.loc,
                        });

                        if (ch.loc.start <= ziggy_offset and ch.loc.end > ziggy_offset) {
                            const value_idx = child_idx + 1;
                            const value = ziggy_ast.nodes[value_idx];
                            // if (value.tag == .missing_value) return .{
                            //     .scope_idx = scope_idx,
                            //     .field_expr_idx = type_expr_idx,
                            //     .expr_it = tokenizer,
                            //     .ziggy_idx = ziggy_idx,
                            //     // .missing_value = true,
                            // };

                            ziggy_idx = value_idx;
                            ziggy_node = value;
                            continue :outer;
                        }
                    }

                    return .{
                        .scope_idx = scope_idx,
                        .field_idx = type_expr_idx - 1,
                        .expr_it = tokenizer,
                        .ziggy_idx = ziggy_idx,
                    };
                },
                else => return null,
            },
            .identifier, .opt_identifier => {
                if (t.tag == .opt_identifier and ziggy_node.tag == .null) return .{
                    .scope_idx = scope_idx,
                    .field_idx = type_expr_idx - 1,
                    .expr_it = tokenizer,
                    .ziggy_idx = ziggy_idx,
                };

                const container_name = t.loc.slice(schema_src);
                const container_idx = schema_ast.findContainerType(scope_idx, switch (t.tag) {
                    .identifier => container_name,
                    .opt_identifier => container_name[1..],
                    else => unreachable,
                }).?;
                const info = containerInfoImpl(schema_ast.nodes, schema_src, container_idx);

                switch (info.kind) {
                    .@"struct" => {
                        log.debug("resolve: struct! ziggy_tag = {t}", .{ziggy_node.tag});
                        switch (ziggy_node.tag) {
                            .braceless_struct, .struct_h, .struct_v => {
                                var field_idx = ziggy_idx + 1;
                                if (field_idx == ziggy_ast.nodes.len or
                                    ziggy_ast.nodes[field_idx].parent_idx != ziggy_idx)
                                {
                                    log.debug("resolve: empty struct", .{});
                                    return .{
                                        .scope_idx = container_idx,
                                        .field_idx = type_expr_idx,

                                        .expr_it = tokenizer,
                                        .ziggy_idx = ziggy_idx,
                                    };
                                }

                                while (field_idx != 0) {
                                    const ch = ziggy_ast.nodes[field_idx];
                                    defer field_idx = ch.next_idx;

                                    log.debug("evaluating [{s}]", .{ch.loc.slice(ziggy_src)});

                                    if (ch.loc.start <= ziggy_offset and ch.loc.end > ziggy_offset) {
                                        var name_t: ZiggyTokenizer = .{
                                            .lines = 0,
                                            .delimiter = .none,
                                            .idx = ch.loc.start,
                                        };
                                        const name_tok = name_t.next(ziggy_src, true);
                                        const name = blk: {
                                            assert(name_tok.tag == .identifier);
                                            switch (name_tok.tag) {
                                                .identifier => break :blk name_tok.loc.slice(ziggy_src)[1..], // skip the leading dot
                                                .bytes_no_escapes, .bytes_escapes_or_invalid => {
                                                    const raw = name_tok.loc.slice(ziggy_src);
                                                    break :blk raw[1 .. raw.len - 1]; // skip the quotes
                                                },
                                                else => unreachable,
                                            }
                                        };

                                        // const sep = name_t.next();
                                        // const value_start =  switch(sep.tag) {
                                        //     .colon, .eql => sep.loc.end,
                                        //     else => name_tok.loc.end,
                                        // };

                                        log.debug("resolve: field name: {s}\n", .{name});
                                        const schema_field = schema_ast.scopes.get(container_idx).?.fields.get(name) orelse return null;
                                        const value = ziggy_ast.nodes[field_idx + 1];

                                        // is the offset in the field or in the value?
                                        if (value.loc.start <= ziggy_offset and ch.loc.end > ziggy_offset) {
                                            log.debug("resolve: value hit", .{});

                                            type_expr_idx = schema_field.idx + 1;
                                            tokenizer = .{
                                                .idx = schema_ast.nodes[type_expr_idx].loc.start,
                                            };

                                            if (value.tag == .missing_value) return .{
                                                .scope_idx = container_idx,
                                                .field_idx = schema_field.idx,
                                                .expr_it = tokenizer,
                                                .ziggy_idx = field_idx + 1,
                                                // .missing_value = true,
                                            };

                                            scope_idx = container_idx;
                                            ziggy_idx = field_idx + 1;
                                            ziggy_node = value;

                                            log.debug("looping on value", .{});
                                            continue :outer;
                                        }

                                        log.debug("resolve: field hit", .{});
                                        return .{
                                            .scope_idx = container_idx,
                                            .field_idx = schema_field.idx,
                                            .expr_it = tokenizer,
                                            .ziggy_idx = field_idx,
                                        };
                                    }
                                }

                                log.debug("resolve: end of struct", .{});
                                return .{
                                    .scope_idx = container_idx,
                                    .field_idx = type_expr_idx - 1,
                                    .expr_it = tokenizer,
                                    .ziggy_idx = ziggy_idx,
                                };
                            },
                            else => return null,
                        }
                    },
                    .@"union" => switch (ziggy_node.tag) {
                        .@"union" => {
                            const name = blk: {
                                var name_t: ZiggyTokenizer = .{
                                    .lines = 0,
                                    .delimiter = .none,
                                    .idx = ziggy_node.loc.start,
                                };
                                const tok = name_t.next(ziggy_src, true);
                                assert(tok.tag == .union_case);
                                const raw = tok.loc.slice(ziggy_src);
                                break :blk raw[1 .. raw.len - 1]; // skip '.' and '('

                            };
                            const schema_field = schema_ast.scopes.get(container_idx).?.fields.get(name) orelse return null;

                            // is the offset in the field or in the value?
                            const value = ziggy_ast.nodes[ziggy_idx + 1];
                            if (value.loc.start <= ziggy_offset and ziggy_node.loc.end > ziggy_offset) {
                                if (value.tag == .missing_value) return .{
                                    .scope_idx = scope_idx,
                                    .field_idx = schema_field.idx,
                                    .expr_it = tokenizer,
                                    .ziggy_idx = ziggy_idx,
                                    // .missing_value = true,
                                };

                                log.debug("union value hit [{s}]", .{schema_field.loc.slice(schema_src)});

                                ziggy_idx += 1;
                                ziggy_node = value;
                                scope_idx = container_idx;
                                type_expr_idx = schema_field.idx + 1;
                                tokenizer = .{ .idx = schema_ast.nodes[type_expr_idx].loc.start };

                                log.debug("union value loop", .{});
                                continue :outer;
                            }

                            return .{
                                .scope_idx = scope_idx,
                                .field_idx = schema_field.idx,
                                .expr_it = tokenizer,
                                .ziggy_idx = ziggy_idx,
                            };
                        },
                        else => return null,
                    },
                }
            },
            .dict_sigil, .opt_dict_sigil => {
                switch (ziggy_node.tag) {
                    .null => if (t.tag == .opt_dict_sigil) return .{
                        .scope_idx = scope_idx,
                        .field_idx = type_expr_idx - 1,
                        .expr_it = tokenizer,
                        .ziggy_idx = ziggy_idx,
                    } else return null,
                    .dict_h, .dict_v => {
                        var field_idx = ziggy_idx + 1;
                        if (field_idx == ziggy_ast.nodes.len or
                            ziggy_ast.nodes[field_idx].parent_idx != ziggy_idx)
                        {
                            return null;
                        }

                        while (field_idx != 0) {
                            const ch = ziggy_ast.nodes[field_idx];
                            defer field_idx = ch.next_idx;

                            if (ch.loc.start <= ziggy_offset and ch.loc.end > ziggy_offset) {
                                // is the offset in the field or in the value?
                                const value = ziggy_ast.nodes[field_idx + 1];
                                if (value.loc.start <= ziggy_offset and ch.loc.end > ziggy_offset) {
                                    if (value.tag == .missing_value) return .{
                                        .scope_idx = scope_idx,
                                        .field_idx = type_expr_idx - 1,
                                        .expr_it = tokenizer,
                                        .ziggy_idx = ziggy_idx,
                                        // .missing_value = true,
                                    };

                                    ziggy_idx = field_idx + 1;
                                    ziggy_node = value;
                                    continue :outer;
                                }

                                return .{
                                    .scope_idx = scope_idx,
                                    .field_idx = type_expr_idx - 1,
                                    .expr_it = tokenizer,
                                    .ziggy_idx = ziggy_idx,
                                };
                            }
                        }
                        return .{
                            .scope_idx = scope_idx,
                            .field_idx = type_expr_idx - 1,
                            .expr_it = tokenizer,
                            .ziggy_idx = ziggy_idx,
                        };
                    },
                    else => return null,
                }
            },
            .opt_bytes_kw,
            .opt_bool_kw,
            .opt_int_kw,
            .opt_float_kw,
            .bytes_kw,
            .bool_kw,
            .int_kw,
            .float_kw,
            .any_kw,
            => return .{
                .scope_idx = scope_idx,
                .field_idx = type_expr_idx - 1,
                .expr_it = tokenizer,
                .ziggy_idx = ziggy_idx,
            },
            else => unreachable,
        }
    }
}

/// Collects doc comments into a writer.
/// Asserts that `docs_offset` is not 0.
pub fn collectDocs(src: [:0]const u8, docs_offset: u32, w: *Writer) Writer.Error!void {
    assert(docs_offset != 0);

    var t: Tokenizer = .initFrom(docs_offset - 1);
    while (true) {
        const tok = t.next(src);
        if (tok.tag != .doc_comment_line) break;
        try w.print("{s}\n", .{std.mem.trim(
            u8,
            tok.loc.slice(src)[3..],
            &std.ascii.whitespace,
        )});
    }
}

pub const default_src = "$ = any";
pub const default: Ast = .{
    .has_syntax_errors = false,
    .errors = &.{},
    .nodes = &.{
        .{
            .tag = .root,
            .parent_idx = 0,
            .loc = .{ .start = 0, .end = default_src.len },
        },
        .{
            .tag = .root_expr,
            .parent_idx = 0,
            .loc = .{ .start = 0, .end = default_src.len },
        },
        .{
            .tag = .type_expr,
            .parent_idx = 1,
            .loc = .{ .start = "$ = ".len, .end = default_src.len },
        },
    },
};

fn findContainerTypeImpl(
    nodes: []const Node,
    scopes: *const Scopes,
    starting_scope: u32,
    type_name: []const u8,
) ?u32 {
    var current_scope = starting_scope;
    while (true) {
        return scopes.get(current_scope).?.types.get( // starting_scope is not a scope?
            type_name,
        ) orelse {
            if (current_scope == 0) return null;
            current_scope = nodes[current_scope].parent_idx;
            continue;
        };
    }
}

test "basics" {
    const case =
        \\$ = Message
        \\
        \\struct Message {
        \\    id: bytes,
        \\    time: int,
        \\    custom: {:}any,
        \\}
        \\
    ;

    const ast = try Ast.init(std.testing.allocator, case);
    defer ast.deinit(std.testing.allocator);

    errdefer std.debug.print("errors: {any}\n\n nodes: {any}\n\n", .{ ast.errors, ast.nodes });
    try std.testing.expectEqual(0, ast.errors.len);
    try std.testing.expectFmt(case, "{f}", .{ast.fmt(case)});
}

test "basics - nesting" {
    const case =
        \\$ = Config
        \\
        \\struct Config {
        \\    level: LogLevel,
        \\}
        \\
        \\union LogLevel {
        \\    debug,
        \\    info,
        \\    warn,
        \\    error,
        \\}
        \\
    ;

    const ast = try Ast.init(std.testing.allocator, case);
    defer ast.deinit(std.testing.allocator);

    errdefer {
        std.debug.print("\n nodes: {any}\n\n", .{ast.nodes});
        for (ast.errors) |err| {
            const sel = err.main_location.getSelection(case);
            std.debug.print("{}:{} {f}\n", .{
                sel.start.line,
                sel.start.col,
                err.tag,
            });
        }
    }
    try std.testing.expectEqual(0, ast.errors.len);
    try std.testing.expectFmt(case, "{f}", .{ast.fmt(case)});
}

test "duplicate field" {
    const case =
        \\$ = Message
        \\
        \\struct Message {
        \\    custom: {:}any,
        \\    ida: bytes,
        \\    custom: {:}any,
        \\    idb: bytes,
        \\    custom: {:}any,
        \\}
        \\
    ;

    const ast = try Ast.init(std.testing.allocator, case);
    defer ast.deinit(std.testing.allocator);

    errdefer std.debug.print("errors: {any}\n\n nodes: {any}\n\n", .{ ast.errors, ast.nodes });
    try std.testing.expectEqual(2, ast.errors.len);
    try std.testing.expect(ast.errors[0].tag == .duplicate_field_name);
    try std.testing.expect(ast.errors[1].tag == .duplicate_field_name);
    try std.testing.expectFmt(case, "{f}", .{ast.fmt(case)});
}

test "docs" {
    const case =
        \\/// docs above root 1
        \\/// docs above root 2
        \\/// docs above root 3
        \\$ = Message
        \\
        \\/// docs above message 1
        \\/// docs above message 2
        \\/// docs above message 3
        \\struct Message {
        \\    /// docs above first field 1
        \\    /// docs above first field 2
        \\    /// docs above first field 3
        \\    id: bytes,
        \\    time: int,
        \\    /// docs above last field 1
        \\    /// docs above last field 2
        \\    /// docs above last field 3
        \\    custom: {:}any,
        \\}
        \\
    ;

    const ast = try Ast.init(std.testing.allocator, case);
    defer ast.deinit(std.testing.allocator);

    errdefer std.debug.print("errors: {any}\n\n nodes: {any}\n\n", .{ ast.errors, ast.nodes });
    try std.testing.expectEqual(0, ast.errors.len);
    try std.testing.expectFmt(case, "{f}", .{ast.fmt(case)});
}

test "nesting" {
    const case =
        \\$ = Message
        \\
        \\struct Message {
        \\    id: bytes,
        \\    time: int,
        \\    custom: {:}any,
        \\
        \\    struct Foo {}
        \\    struct Bar {}
        \\    struct Baz {}
        \\
        \\    struct Qix {
        \\        qox: int,
        \\        qax: bool,
        \\        qux: any,
        \\    }
        \\}
        \\
    ;

    const ast = try Ast.init(std.testing.allocator, case);
    defer ast.deinit(std.testing.allocator);

    errdefer std.debug.print("errors: {any}\n\n nodes: {any}\n\n", .{ ast.errors, ast.nodes });
    try std.testing.expectEqual(0, ast.errors.len);
    try std.testing.expectFmt(case, "{f}", .{ast.fmt(case)});
}

test "field after decl" {
    const case =
        \\$ = Message
        \\
        \\struct Message {
        \\    id: bytes,
        \\    time: int,
        \\    custom: {:}any,
        \\
        \\    struct Qix {
        \\        qox: int,
        \\        qax: bool,
        \\        qux: any,
        \\    }
        \\
        \\    whops: {:}any,
        \\
        \\    struct Qax {
        \\        qox: int,
        \\        qax: bool,
        \\        qux: any,
        \\    }
        \\}
        \\
    ;

    const ast = try Ast.init(std.testing.allocator, case);
    defer ast.deinit(std.testing.allocator);

    errdefer std.debug.print("errors: {any}\n\n nodes: {any}\n\n", .{ ast.errors, ast.nodes });
    try std.testing.expectEqual(1, ast.errors.len);
    try std.testing.expect(ast.errors[0].tag == .field_after_decl);
}

test "resolve simple struct field" {
    const ziggy_src =
        \\.{
        \\  .foo = "bar",   
        \\}
        \\
    ;

    const schema_src =
        \\$ = FooBar
        \\
        \\struct FooBar {
        \\  foo: bytes,  
        \\}
        \\
    ;

    const gpa = std.testing.allocator;

    const ziggy_ast: ZiggyAst = try .init(gpa, ziggy_src, .{});
    defer ziggy_ast.deinit(gpa);

    const schema_ast: Ast = try .init(gpa, schema_src);
    defer schema_ast.deinit(gpa);

    const resolved = schema_ast.resolveZiggyOffset(schema_src, ziggy_ast, ziggy_src, 7);
    try std.testing.expectEqual(4, resolved.?.field_idx);
}

test "resolve simple struct field - braceless" {
    const ziggy_src =
        \\.foo = "bar",   
        \\
    ;

    const schema_src =
        \\$ = FooBar
        \\
        \\struct FooBar {
        \\  foo: bytes,  
        \\}
        \\
    ;

    const gpa = std.testing.allocator;

    const ziggy_ast: ZiggyAst = try .init(gpa, ziggy_src, .{});
    defer ziggy_ast.deinit(gpa);

    const schema_ast: Ast = try .init(gpa, schema_src);
    defer schema_ast.deinit(gpa);

    const resolved = schema_ast.resolveZiggyOffset(schema_src, ziggy_ast, ziggy_src, 2);
    try std.testing.expectEqual(4, resolved.?.field_idx);
}

test "resolve value in struct" {
    const ziggy_src =
        \\.{
        \\  .foo = "bar",   
        \\}
        \\
    ;

    const schema_src =
        \\$ = FooBar
        \\
        \\struct FooBar {
        \\  foo: bytes,  
        \\}
        \\
    ;

    const gpa = std.testing.allocator;

    const ziggy_ast: ZiggyAst = try .init(gpa, ziggy_src, .{});
    defer ziggy_ast.deinit(gpa);

    const schema_ast: Ast = try .init(gpa, schema_src);
    defer schema_ast.deinit(gpa);

    const resolved = schema_ast.resolveZiggyOffset(schema_src, ziggy_ast, ziggy_src, 13);
    try std.testing.expectEqual(4, resolved.?.field_idx);
}

test "resolve value in nested struct - value" {
    const ziggy_src =
        \\.{
        \\  .foo = .{ .bar = 42 },   
        \\}
        \\
    ;

    const schema_src =
        \\$ = Foo
        \\
        \\struct Foo {
        \\  foo: Bar,
        \\
        \\  struct Bar {
        \\    bar: int,
        \\  }  
        \\}
        \\
    ;

    const gpa = std.testing.allocator;

    const ziggy_ast: ZiggyAst = try .init(gpa, ziggy_src, .{});
    defer ziggy_ast.deinit(gpa);

    const schema_ast: Ast = try .init(gpa, schema_src);
    defer schema_ast.deinit(gpa);

    const resolved = schema_ast.resolveZiggyOffset(schema_src, ziggy_ast, ziggy_src, 13);
    try std.testing.expectEqual(4, resolved.?.field_idx);
}

test "resolve value in nested struct" {
    const ziggy_src =
        \\.{
        \\  .foo = .{ .bar = 42 },   
        \\}
        \\
    ;

    const schema_src =
        \\$ = Foo
        \\
        \\struct Foo {
        \\  foo: Bar,
        \\
        \\  struct Bar {
        \\    bar: int,
        \\  }  
        \\}
        \\
    ;

    const gpa = std.testing.allocator;

    const ziggy_ast: ZiggyAst = try .init(gpa, ziggy_src, .{});
    defer ziggy_ast.deinit(gpa);

    const schema_ast: Ast = try .init(gpa, schema_src);
    defer schema_ast.deinit(gpa);

    const resolved = schema_ast.resolveZiggyOffset(schema_src, ziggy_ast, ziggy_src, 16);
    try std.testing.expectEqual(7, resolved.?.field_idx);
}

test "resolve value in dict" {
    const ziggy_src =
        \\{
        \\  "foo" = "bar",   
        \\}
        \\
    ;

    const schema_src =
        \\$ = {:}bytes
        \\
    ;

    const gpa = std.testing.allocator;

    const ziggy_ast: ZiggyAst = try .init(gpa, ziggy_src, .{});
    defer ziggy_ast.deinit(gpa);

    const schema_ast: Ast = try .init(gpa, schema_src);
    defer schema_ast.deinit(gpa);

    const resolved = schema_ast.resolveZiggyOffset(schema_src, ziggy_ast, ziggy_src, 5);
    try std.testing.expectEqual(1, resolved.?.field_idx);
}

test "resolve value in dict value" {
    const ziggy_src =
        \\{
        \\  "foo" = .{ .bar = 42 },   
        \\}
        \\
    ;

    const schema_src =
        \\$ = {:}Foo
        \\
        \\struct Foo {
        \\  bar: int   
        \\}
    ;

    const gpa = std.testing.allocator;

    const ziggy_ast: ZiggyAst = try .init(gpa, ziggy_src, .{});
    defer ziggy_ast.deinit(gpa);

    const schema_ast: Ast = try .init(gpa, schema_src);
    defer schema_ast.deinit(gpa);

    const resolved = schema_ast.resolveZiggyOffset(schema_src, ziggy_ast, ziggy_src, 16);
    try std.testing.expectEqual(4, resolved.?.field_idx);
}

test "validate structs" {
    const schema_src =
        \\$ = Foo
        \\
        \\struct Foo {
        \\  bar: Bar,
        \\  baz: Baz,
        \\  bax: bool,
        \\
        \\  struct Bar { qux: int }   
        \\  struct Baz { qix: int }   
        \\}
    ;

    const cases: []const [2][:0]const u8 = &.{
        .{
            \\.bar = .{ .qux = 42 },
            \\.baz = .{ .qix = 0 },
            \\.bax = true,
            ,
            "",
        },
        .{
            \\.bar = .{},
            \\.baz = .{ .qix = false },
            \\.bax = true,
            ,
            \\9:10 schema: missing field 'qux'
            \\29:34 schema: expected int found bool
            \\
            ,
        },
        .{
            \\.bar = .{ .qux = 42 },
            ,
            \\21:22 schema: missing field 'baz'
            \\21:22 schema: missing field 'bax'
            \\
            ,
        },
        .{
            \\.bar = .{},
            \\.baz = .{ .qqx = .{ .bar = 123 } },
            \\.bax = true,
            ,
            \\9:10 schema: missing field 'qux'
            \\22:44 schema: unknown field
            \\45:46 schema: missing field 'qix'
            \\
            ,
        },
        .{
            \\.bar = .{},
            \\.bar = .{},
            ,
            \\9:10 schema: missing field 'qux'
            \\12:16 duplicate field
            \\22:23 schema: missing field 'baz'
            \\22:23 schema: missing field 'bax'
            \\
            ,
        },
    };

    const gpa = std.testing.allocator;

    const schema_ast: Ast = try .init(gpa, schema_src);
    defer schema_ast.deinit(gpa);

    for (cases) |case| {
        errdefer std.debug.print("{s}\n", .{case[0]});
        const ziggy_ast: ZiggyAst = try .init(gpa, case[0], .{});
        defer ziggy_ast.deinit(gpa);

        try std.testing.expectEqual(0, ziggy_ast.errors.len);

        const errors = try schema_ast.validate(gpa, schema_src, ziggy_ast, case[0]);
        defer gpa.free(errors);

        var aw: std.Io.Writer.Allocating = .init(gpa);
        defer aw.deinit();

        for (errors) |err| {
            try aw.writer.print("{}:{} {f}\n", .{
                err.main_location.start,
                err.main_location.end,
                err.tag,
            });
        }
        try std.testing.expectEqualStrings(case[1], aw.written());
    }
}

test "validate slices" {
    const schema_src =
        \\$ = Foo
        \\
        \\struct Foo {
        \\  bar: bool,
        \\  baz: []bool,
        \\  bax: [][]bool,
        \\  bor: [][]Bar,
        \\  boz: []Bar,
        \\
        \\  struct Bar { qux: []int }   
        \\}
    ;

    const cases: []const [2][:0]const u8 = &.{
        .{
            \\.bar = false,
            \\.baz = [true, false, false],
            \\.bax = [[true], [false, true], []],
            \\.bor = [[.{.qux = [10, 20]}], [.{.qux = []}], []],
            \\.boz = [.{.qux = [10]}, .{.qux = [10, 20, 30]}, .{.qux = []}],
            ,
            "",
        },
    };

    const gpa = std.testing.allocator;

    const schema_ast: Ast = try .init(gpa, schema_src);
    defer schema_ast.deinit(gpa);

    for (cases) |case| {
        errdefer std.debug.print("{s}\n", .{case[0]});
        const ziggy_ast: ZiggyAst = try .init(gpa, case[0], .{});
        defer ziggy_ast.deinit(gpa);

        try std.testing.expectEqual(0, ziggy_ast.errors.len);

        const errors = try schema_ast.validate(gpa, schema_src, ziggy_ast, case[0]);
        defer gpa.free(errors);

        var aw: std.Io.Writer.Allocating = .init(gpa);
        defer aw.deinit();

        for (errors) |err| {
            try aw.writer.print("{}:{} {f}\n", .{
                err.main_location.start,
                err.main_location.end,
                err.tag,
            });
        }
        try std.testing.expectEqualStrings(case[1], aw.written());
    }
}

test "validate dicts" {
    const schema_src =
        \\$ = Foo
        \\
        \\struct Foo {
        \\  bar: bool,
        \\  baz: {:}bool,
        \\  bax: {:}{:}bool,
        \\  bor: {:}{:}Bar,
        \\  boz: {:}Bar,
        \\
        \\  struct Bar { qux: {:}int }   
        \\}
    ;

    const cases: []const [2][:0]const u8 = &.{
        .{
            \\.bar = false,
            \\.baz = {"foo": true, "bar": false, "baz": false},
            \\.bax = {"a": {"x": true}, "b": {"x": false, "y": true}, "c": {}},
            \\.bor = {"a": {"x": .{.qux = {"q": 10, "p": 20}}}, "b": {"x": .{.qux = {}}}, "c": {}},
            \\.boz = {"a": .{.qux = {"x": 10}}, "b": .{.qux = {"x": 10, "y": 20, "z": 30}}, "c": .{.qux = {}}},
            ,
            "",
        },
    };

    const gpa = std.testing.allocator;

    const schema_ast: Ast = try .init(gpa, schema_src);
    defer schema_ast.deinit(gpa);

    for (cases) |case| {
        errdefer std.debug.print("{s}\n", .{case[0]});
        const ziggy_ast: ZiggyAst = try .init(gpa, case[0], .{});
        defer ziggy_ast.deinit(gpa);

        try std.testing.expectEqual(0, ziggy_ast.errors.len);

        const errors = try schema_ast.validate(gpa, schema_src, ziggy_ast, case[0]);
        defer gpa.free(errors);

        var aw: std.Io.Writer.Allocating = .init(gpa);
        defer aw.deinit();

        for (errors) |err| {
            try aw.writer.print("{}:{} {f}\n", .{
                err.main_location.start,
                err.main_location.end,
                err.tag,
            });
        }
        try std.testing.expectEqualStrings(case[1], aw.written());
    }
}

test "validate unions" {
    const schema_src =
        \\$ = Foo
        \\
        \\struct Foo {
        \\  bar: bool,
        \\  baz: {:}bool,
        \\  bax: {:}{:}bool,
        \\  bor: {:}{:}Bar,
        \\  boz: {:}Bar,
        \\
        \\  union Bar { qux: {:}int }   
        \\}
    ;

    const cases: []const [2][:0]const u8 = &.{
        .{
            \\.bar = false,
            \\.baz = {"foo": true, "bar": false, "baz": false},
            \\.bax = {"a": {"x": true}, "b": {"x": false, "y": true}, "c": {}},
            \\.bor = {"a": {"x": .qux({"q": 10, "p": 20})}, "b": {"x": .qux({})}, "c": {}},
            \\.boz = {"a": .qux({"x": 10}), "b": .qux({"x": 10, "y": 20, "z": 30}), "c": .qux({})},
            ,
            "",
        },
        .{
            \\.bar = false,
            \\.baz = {},
            \\.bax = 30,
            \\.bor = "wrong",
            \\.boz = {"a": .qux({"x": false}), "b": .qux({"x": 10, "y": "wrong", "z": 30}), "c": .qux({})},
            ,
            \\32:34 schema: expected {:} found int
            \\43:50 schema: expected {:} found bytes
            \\76:81 schema: expected int found bool
            \\110:117 schema: expected int found bytes
            \\
            ,
        },
        .{
            \\.bar = false,
            \\.baz = {},
            \\.bax = {},
            \\.bor = {"a": {"x": .qux(false)}, "b": {"x": .qux}, "c": {"x": "banana"}},
            \\.boz = {},
            ,
            \\60:65 schema: expected {:} found bool
            \\80:84 schema: missing union value of type {:}int
            \\98:106 schema: expected Bar found bytes
            \\
            ,
        },
        .{
            \\.bar = .qux(1),
            \\.baz = {"a": .qux(.qux(1))},
            \\.bax = {},
            \\.bor = {},
            \\.boz = {},
            ,
            \\7:14 schema: expected bool found union
            \\29:42 schema: expected bool found union
            \\
            ,
        },
    };

    const gpa = std.testing.allocator;

    const schema_ast: Ast = try .init(gpa, schema_src);
    defer schema_ast.deinit(gpa);

    for (cases) |case| {
        errdefer std.debug.print("{s}\n", .{case[0]});
        const ziggy_ast: ZiggyAst = try .init(gpa, case[0], .{});
        defer ziggy_ast.deinit(gpa);

        try std.testing.expectEqual(0, ziggy_ast.errors.len);

        const errors = try schema_ast.validate(gpa, schema_src, ziggy_ast, case[0]);
        defer gpa.free(errors);

        var aw: std.Io.Writer.Allocating = .init(gpa);
        defer aw.deinit();

        for (errors) |err| {
            try aw.writer.print("{}:{} {f}\n", .{
                err.main_location.start,
                err.main_location.end,
                err.tag,
            });
        }
        try std.testing.expectEqualStrings(case[1], aw.written());
    }
}

test "validate default schema" {
    const schema_src = default_src;
    const cases: []const [2][:0]const u8 = &.{
        .{
            \\100
            ,
            "",
        },
        .{
            \\3.14
            ,
            "",
        },
        .{
            \\null
            ,
            "",
        },
        .{
            \\false
            ,
            "",
        },
        .{
            \\true
            ,
            "",
        },
        .{
            \\"banana"
            ,
            "",
        },
        .{
            \\.banana
            ,
            "",
        },
        .{
            \\[ 1, false, true, null, .qux, .bar({"a": 10, "b": [.{.true = true}]}),]
            ,
            "",
        },
        .{
            \\.bar = [false, null, 10, "banana", .{.foo = "bar"}, {"any": "field"}],
            \\.baz = {"foo": true, "bar": false, "baz": false},
            \\.bax = {"a": {"x": true}, "b": {"x": false, "y": true}, "c": {}},
            \\.bor = {"a": {"x": .qux({"q": 10, "p": 20})}, "b": {"x": .qux({})}, "c": {}},
            \\.boz = {"a": .qux({"x": 10}), "b": .qux({"x": 10, "y": 20, "z": 30}), "c": .qux({})},
            ,
            "",
        },
        .{
            \\{ "foo": 42, "foo": 42,}
            ,
            \\13:18 duplicate field
            \\
            ,
        },
        .{
            \\.bar = [],
            \\.bar = {},
            ,
            \\11:15 duplicate field
            \\
            ,
        },
        .{
            \\.bar = {"foo": 42, "foo": 42},
            ,
            \\19:24 duplicate field
            \\
            ,
        },
    };

    const gpa = std.testing.allocator;

    const schema_ast: Ast = try .init(gpa, schema_src);
    defer schema_ast.deinit(gpa);

    for (cases) |case| {
        errdefer std.debug.print("{s}\n", .{case[0]});
        const ziggy_ast: ZiggyAst = try .init(gpa, case[0], .{});
        defer ziggy_ast.deinit(gpa);

        try std.testing.expectEqual(0, ziggy_ast.errors.len);

        const errors = try schema_ast.validate(gpa, schema_src, ziggy_ast, case[0]);
        defer gpa.free(errors);

        var aw: std.Io.Writer.Allocating = .init(gpa);
        defer aw.deinit();

        for (errors) |err| {
            try aw.writer.print("{}:{} {f}\n", .{
                err.main_location.start,
                err.main_location.end,
                err.tag,
            });
        }
        try std.testing.expectEqualStrings(case[1], aw.written());
    }
}

test "validate nested any" {
    const schema_src =
        \\$ = Foo
        \\
        \\struct Foo {
        \\  bar: any,
        \\  baz: {:}any,
        \\  bax: {:}{:}any,
        \\  bor: {:}{:}Bar,
        \\  boz: {:}Bar,
        \\
        \\  union Bar { qux: {:}any }   
        \\}
    ;

    const cases: []const [2][:0]const u8 = &.{
        .{
            \\.bar = [false, null, 10, "banana", .{.foo = "bar"}, {"any": "field"}],
            \\.baz = {"foo": true, "bar": false, "baz": false},
            \\.bax = {"a": {"x": true}, "b": {"x": false, "y": true}, "c": {}},
            \\.bor = {"a": {"x": .qux({"q": 10, "p": 20})}, "b": {"x": .qux({})}, "c": {}},
            \\.boz = {"a": .qux({"x": 10}), "b": .qux({"x": 10, "y": 20, "z": 30}), "c": .qux({})},
            ,
            "",
        },
        .{
            \\.bar = {"foo": true, "foo": 10, "foo": "banana"},
            \\.baz = {"foo": true, "foo": 10, "foo": "banana"},
            \\.bax = {"a": {"x": true}, "b": {"x": false, "y": true}, "c": {}},
            \\.bor = {"a": {"x": .qux({"aa": 10, "aa": 20})}, "b": {"x": .qux("banana"), "y": 1, "y": 2}, "c": {}},
            \\.boz = {"a": .qux({"x": 10}), "b": .qux({"x": 10, "y": 20, "z": 30}), "c": .qux({})},
            ,
            \\21:26 duplicate field
            \\32:37 duplicate field
            \\71:76 duplicate field
            \\82:87 duplicate field
            \\201:205 duplicate field
            \\230:238 schema: expected {:} found bytes
            \\246:247 schema: expected Bar found int
            \\249:252 duplicate field
            \\254:255 schema: expected Bar found int
            \\
            ,
        },
    };

    const gpa = std.testing.allocator;

    const schema_ast: Ast = try .init(gpa, schema_src);
    defer schema_ast.deinit(gpa);

    for (cases) |case| {
        errdefer std.debug.print("{s}\n", .{case[0]});
        const ziggy_ast: ZiggyAst = try .init(gpa, case[0], .{});
        defer ziggy_ast.deinit(gpa);

        try std.testing.expectEqual(0, ziggy_ast.errors.len);

        const errors = try schema_ast.validate(gpa, schema_src, ziggy_ast, case[0]);
        defer gpa.free(errors);

        var aw: std.Io.Writer.Allocating = .init(gpa);
        defer aw.deinit();

        for (errors) |err| {
            try aw.writer.print("{}:{} {f}\n", .{
                err.main_location.start,
                err.main_location.end,
                err.tag,
            });
        }
        try std.testing.expectEqualStrings(case[1], aw.written());
    }
}

test "this crashed at some point" {
    const schema_src =
        \\$ = Foo
        \\
        \\struct Foo {
        \\    baz: {:}Bar,
        \\        
        \\    union Bar {
        \\        /// Bar.qux description
        \\        qux: bytes,
        \\        /// Bar.quix description
        \\        qix: int,
        \\        qax,
        \\    }
        \\}
    ;

    const cases: []const [2][:0]const u8 = &.{
        .{
            \\.{
            \\    .baz = .{},
            \\}
            ,
            \\14:17 schema: expected {:} found struct
            \\
            ,
        },
    };

    const gpa = std.testing.allocator;

    const schema_ast: Ast = try .init(gpa, schema_src);
    defer schema_ast.deinit(gpa);

    for (cases) |case| {
        errdefer std.debug.print("{s}\n", .{case[0]});
        const ziggy_ast: ZiggyAst = try .init(gpa, case[0], .{});
        defer ziggy_ast.deinit(gpa);

        try std.testing.expectEqual(0, ziggy_ast.errors.len);

        const errors = try schema_ast.validate(gpa, schema_src, ziggy_ast, case[0]);
        defer gpa.free(errors);

        var aw: std.Io.Writer.Allocating = .init(gpa);
        defer aw.deinit();

        for (errors) |err| {
            try aw.writer.print("{}:{} {f}\n", .{
                err.main_location.start,
                err.main_location.end,
                err.tag,
            });
        }
        try std.testing.expectEqualStrings(case[1], aw.written());
    }
}

test "optionals - basics" {
    const schema_src =
        \\$ = ?bool
    ;

    const cases: []const [2][:0]const u8 = &.{
        .{ "null", "" },
        .{ "true", "" },
        .{ "false", "" },
        .{
            "20",
            \\0:2 schema: expected ?bool found int
            \\
            ,
        },
        .{
            "[null, null]",
            \\0:12 schema: expected ?bool found []
            \\
            ,
        },
    };

    const gpa = std.testing.allocator;

    const schema_ast: Ast = try .init(gpa, schema_src);
    defer schema_ast.deinit(gpa);

    for (cases) |case| {
        errdefer std.debug.print("{s}\n", .{case[0]});
        const ziggy_ast: ZiggyAst = try .init(gpa, case[0], .{});
        defer ziggy_ast.deinit(gpa);

        try std.testing.expectEqual(0, ziggy_ast.errors.len);

        const errors = try schema_ast.validate(gpa, schema_src, ziggy_ast, case[0]);
        defer gpa.free(errors);

        var aw: std.Io.Writer.Allocating = .init(gpa);
        defer aw.deinit();

        for (errors) |err| {
            try aw.writer.print("{}:{} {f}\n", .{
                err.main_location.start,
                err.main_location.end,
                err.tag,
            });
        }
        try std.testing.expectEqualStrings(case[1], aw.written());
    }
}

test "optionals - structs" {
    const schema_src =
        \\$ = ?Foo
        \\struct Foo {
        \\  bar: ?bytes,
        \\  baz: ?Bar,   
        \\
        \\  struct Bar { quix: ?int }
        \\}
    ;

    const cases: []const [2][:0]const u8 = &.{
        .{ "null", "" },
        .{ "", "" }, // optional has payload, but struct is default struct
        .{
            \\.bar = null,
            \\.baz = null,
            ,
            \\
            ,
        },
        .{
            \\.bar = "banana",
            \\.baz = null,
            ,
            \\
            ,
        },
        .{
            \\.bar = 30,
            \\.baz = null,
            ,
            \\7:9 schema: expected ?bytes found int
            \\
            ,
        },
        .{
            \\.bar = null,
            \\.baz = .{ .quix = null },
            ,
            \\
            ,
        },
    };

    const gpa = std.testing.allocator;

    const schema_ast: Ast = try .init(gpa, schema_src);
    defer schema_ast.deinit(gpa);

    for (cases) |case| {
        errdefer std.debug.print("{s}\n", .{case[0]});
        const ziggy_ast: ZiggyAst = try .init(gpa, case[0], .{});
        defer ziggy_ast.deinit(gpa);

        try std.testing.expectEqual(0, ziggy_ast.errors.len);

        const errors = try schema_ast.validate(gpa, schema_src, ziggy_ast, case[0]);
        defer gpa.free(errors);

        var aw: std.Io.Writer.Allocating = .init(gpa);
        defer aw.deinit();

        for (errors) |err| {
            try aw.writer.print("{}:{} {f}\n", .{
                err.main_location.start,
                err.main_location.end,
                err.tag,
            });
        }
        try std.testing.expectEqualStrings(case[1], aw.written());
    }
}

test "optionals - slices" {
    const schema_src =
        \\$ = Foo
        \\struct Foo {
        \\  one: ?[]bytes,
        \\  two: []?bytes,
        \\  three: ?[]Bar,   
        \\  four: []?Bar,   
        \\
        \\  struct Bar { quix: ?int }
        \\}
    ;

    const cases: []const [2][:0]const u8 = &.{
        .{
            \\.one = null,
            \\.two = [],
            \\.three = null,
            \\.four = [],
            ,
            \\
            ,
        },
        .{
            \\.one = null,
            \\.two = null,
            \\.three = null,
            \\.four = null,
            ,
            \\20:24 schema: expected [] found null
            \\49:53 schema: expected [] found null
            \\
            ,
        },
        .{
            \\.one = ["a", "b", "c", null, "d"],
            \\.two = [],
            \\.three = null,
            \\.four = [],
            ,
            \\23:27 schema: expected bytes found null
            \\
            ,
        },
        .{
            \\.one = ["a", "b", "c",],
            \\.two = ["a", null, "c", null],
            \\.three = null,
            \\.four = [],
            ,
            \\
            ,
        },
        .{
            \\.one = ["a", "b", "c",],
            \\.two = ["a", null, "c", null],
            \\.three = [.{ .quix = null}, .{.quix = 40}],
            \\.four = [],
            ,
            \\
            ,
        },
        .{
            \\.one = ["a", "b", "c",],
            \\.two = ["a", null, "c", null],
            \\.three = [.{ .quix = 30}, .{.quix = 40 }, null],
            \\.four = [],
            ,
            \\98:102 schema: expected Bar found null
            \\
            ,
        },
        .{
            \\.one = ["a", "b", "c",],
            \\.two = ["a", null, "c", null],
            \\.three = [.{ .quix = null}, .{.quix = 40}],
            \\.four = [.{ .quix = null}, null, .{ .quix = 40}],
            ,
            \\
            ,
        },
    };

    const gpa = std.testing.allocator;

    const schema_ast: Ast = try .init(gpa, schema_src);
    defer schema_ast.deinit(gpa);

    for (cases) |case| {
        errdefer std.debug.print("{s}\n", .{case[0]});
        const ziggy_ast: ZiggyAst = try .init(gpa, case[0], .{});
        defer ziggy_ast.deinit(gpa);

        try std.testing.expectEqual(0, ziggy_ast.errors.len);

        const errors = try schema_ast.validate(gpa, schema_src, ziggy_ast, case[0]);
        defer gpa.free(errors);

        var aw: std.Io.Writer.Allocating = .init(gpa);
        defer aw.deinit();

        for (errors) |err| {
            try aw.writer.print("{}:{} {f}\n", .{
                err.main_location.start,
                err.main_location.end,
                err.tag,
            });
        }
        try std.testing.expectEqualStrings(case[1], aw.written());
    }
}

test "default values" {
    const case =
        \\$ = Root
        \\
        \\struct Root {
        \\    a: int = -0x10,
        \\    b: float = 1,
        \\    c: ?float = -inf,
        \\    d: bool = true,
        \\    /// docs
        \\    e: bytes = "a, } \" \u0041",
        \\    f: ?[]int = null,
        \\    g: Kind = .small,
        \\    h: ?Kind = .big(.b("x")),
        \\    i: any = .foo(.bar(1)),
        \\    k: []int = [],
        \\    l: ?[]Kind = [.small, .big(.b("]"))],
        \\    m: []bytes = [
        \\        "a",
        \\        "b",
        \\    ],
        \\    n: bytes =
        \\        \\a, }
        \\        \\"b"
        \\    ,
        \\    o: [][]int = [[1, 2], []],
        \\    p: any = .foo([.bar([
        \\        1,
        \\    ])]),
        \\    j: int,
        \\
        \\    union Kind {
        \\        small,
        \\        big: Nested,
        \\
        \\        union Nested {
        \\            b: ?bytes,
        \\        }
        \\    }
        \\}
        \\
    ;

    const gpa = std.testing.allocator;
    const ast = try Ast.init(gpa, case);
    defer ast.deinit(gpa);
    try std.testing.expectEqual(0, ast.errors.len);
    try std.testing.expectFmt(case, "{f}", .{ast.fmt(case)});

    const docs: []const struct { [:0]const u8, []const u8 } = &.{
        .{ ".j = 1", "" },
        .{ ".j = 1, .a = 5", "" },
        .{ ".j = 1, .a = null", "schema: expected int found null" },
        .{ ".a = 5", "schema: missing field 'j'" },
        .{ "", "schema: missing field 'j'" },
    };
    for (docs) |doc| {
        const ziggy_ast: ZiggyAst = try .init(gpa, doc[0], .{});
        defer ziggy_ast.deinit(gpa);
        const errors = try ast.validate(gpa, case, ziggy_ast, doc[0]);
        defer gpa.free(errors);
        try std.testing.expectEqual(@intFromBool(doc[1].len > 0), errors.len);
        for (errors) |err| try std.testing.expectFmt(doc[1], "{f}", .{err.tag});
    }
}

test "default values - errors" {
    const unsupported = "default values cannot contain dictionaries or structs";
    const cases: []const [3][]const u8 = &.{
        // default value, location, error
        .{ "int = 1.5,", "1.5", "schema: expected int found float" },
        .{ "int = null,", "null", "schema: expected int found null" },
        .{ "[]int = 1,", "1", "schema: expected [] found int" },
        .{ "?K = \"a\",", "\"a\"", "schema: expected ?K found bytes" },
        .{ "int = .b(1),", ".b(1)", "schema: expected int found union" },
        .{ "K = .c,", ".c", "schema: unknown union case" },
        .{ "K = .b,", ".b", "schema: missing union value of type int" },
        .{ "K = .a(1),", ".a(1)", "schema: union case with unexpected value" },
        .{ "K = .b(true),", "true", "schema: expected int found bool" },
        .{ "S = .a,", ".a", "schema: expected S found enum" },
        .{ "int = ,", "=", "missing following value" },
        .{ "int = nope,", "nope", "unexpected token" },
        .{ "bytes = \"a\\q\",", "\\", "invalid escape sequence" },
        .{ "K = .b(1,", "1", "missing token: ')' after union value" },
        .{ "K = .b(1 2),", "1", "missing token: ')' after union value" },
        .{ "[]int = [1, true],", "true", "schema: expected int found bool" },
        .{ "[]int = [1 2],", "1", "missing token: ',' after array value" },
        .{ "[]K = [.a, .c],", ".c", "schema: unknown union case" },
        .{ "K = [.a],", "[.a]", "schema: expected K found []" },
        .{ "[][]int = [[1], [true]],", "true", "schema: expected int found bool" },
        .{ "K = .b([1]),", "[1]", "schema: expected int found []" },
        .{ "S = .{ .a = 1, },", ".{ .a = 1, }", unsupported },
        .{ "any = [.b({})],", "{}", unsupported },
        .{ "int = 1 g: int,", "1", "missing comma after field" },
    };

    const gpa = std.testing.allocator;
    for (cases) |case| {
        errdefer std.debug.print("case: {s}\n", .{case[0]});
        const src = try std.fmt.allocPrintSentinel(
            gpa,
            "$ = Root struct Root {{ f: {s} }} union K {{ a, b: int }} struct S {{}}",
            .{case[0]},
            0,
        );
        defer gpa.free(src);
        const ast = try Ast.init(gpa, src);
        defer ast.deinit(gpa);
        try std.testing.expectEqual(1, ast.errors.len);
        try std.testing.expectEqualStrings(case[1], ast.errors[0].main_location.slice(src));
        try std.testing.expectFmt(case[2], "{f}", .{ast.errors[0].tag});
    }
}

test "default values - fmt" {
    const src =
        \\$ = R struct R {
        \\ a: K=.b( .c(
        \\ 1 ) ), c: []K=[.d ,.b(.c( 1))
        \\ ], d: []int = [1,2 , ], b: int =2 }
        \\union K { b: L, d } union L { c: int }
    ;
    const gpa = std.testing.allocator;
    const ast = try Ast.init(gpa, src);
    defer ast.deinit(gpa);
    try std.testing.expectEqual(0, ast.errors.len);

    const fields = ast.scopes.get(ast.findContainerType(0, "R").?).?.fields;
    const b = ast.nodes[fields.get("b").?.idx];
    try std.testing.expectEqualStrings("b: int =2", b.loc.slice(src));

    try std.testing.expectFmt(
        \\$ = R
        \\
        \\struct R {
        \\    a: K = .b(.c(1)),
        \\    c: []K = [.d, .b(.c(1))],
        \\    d: []int = [
        \\        1,
        \\        2,
        \\    ],
        \\    b: int = 2,
        \\}
        \\union K {
        \\    b: L,
        \\    d,
        \\}
        \\union L {
        \\    c: int,
        \\}
        \\
    , "{f}", .{ast.fmt(src)});
}

test "optionals - dicts" {
    const schema_src =
        \\$ = Foo
        \\struct Foo {
        \\  one: ?{:}bytes,
        \\  two: {:}?bytes,
        \\  three: ?{:}Bar,   
        \\  four: {:}?Bar,   
        \\
        \\  struct Bar { quix: ?{:}?int }
        \\}
    ;

    const cases: []const [2][:0]const u8 = &.{
        .{
            \\.one = null,
            \\.two = {},
            \\.three = null,
            \\.four = {},
            ,
            \\
            ,
        },
        .{
            \\.one = null,
            \\.two = null,
            \\.three = null,
            \\.four = null,
            ,
            \\20:24 schema: expected {:} found null
            \\49:53 schema: expected {:} found null
            \\
            ,
        },
        .{
            \\.one = {"a": "b", "c": "d", "x": null},
            \\.two = {},
            \\.three = null,
            \\.four = {},
            ,
            \\33:37 schema: expected bytes found null
            \\
            ,
        },
        .{
            \\.one = {"a": "b", "c": "d"},
            \\.two = {"a": null, "b": "c"},
            \\.three = null,
            \\.four = {},
            ,
            \\
            ,
        },
        .{
            \\.one = {"a": "b", "c": "d"},
            \\.two = {"a": null, "b": "c"},
            \\.three = { "a": .{ .quix = {"foo": null}}, "b": .{.quix = {"bar": 40}}},
            \\.four = {},
            ,
            \\
            ,
        },
        .{
            \\.one = {"a": "b", "c": "d"},
            \\.two = {"a": null, "b": "c"},
            \\.three = { "a": .{ .quix = {"foo": null}}, "b": null},
            \\.four = {},
            ,
            \\107:111 schema: expected Bar found null
            \\
            ,
        },
        .{
            \\.one = {"a": "b", "c": "d"},
            \\.two = {"a": null, "b": "c"},
            \\.three = { "a": .{ .quix = {"foo": null}}, "b": .{.quix = {"bar": 40}}},
            \\.four = { "a": .{ .quix = null}, "b": null, "c": .{ .quix = {"x": 10}}},
            ,
            \\
            ,
        },
    };

    const gpa = std.testing.allocator;

    const schema_ast: Ast = try .init(gpa, schema_src);
    defer schema_ast.deinit(gpa);

    for (cases) |case| {
        errdefer std.debug.print("{s}\n", .{case[0]});
        const ziggy_ast: ZiggyAst = try .init(gpa, case[0], .{});
        defer ziggy_ast.deinit(gpa);

        try std.testing.expectEqual(0, ziggy_ast.errors.len);

        const errors = try schema_ast.validate(gpa, schema_src, ziggy_ast, case[0]);
        defer gpa.free(errors);

        var aw: std.Io.Writer.Allocating = .init(gpa);
        defer aw.deinit();

        for (errors) |err| {
            try aw.writer.print("{}:{} {f}\n", .{
                err.main_location.start,
                err.main_location.end,
                err.tag,
            });
        }
        try std.testing.expectEqualStrings(case[1], aw.written());
    }
}

test "validate required fields when the document is empty" {
    const schema_src =
        \\$ = Root
        \\
        \\struct Root {
        \\    a: float,
        \\    b: ?int,
        \\}
    ;

    const ziggy_src: [:0]const u8 = "";
    const gpa = std.testing.allocator;

    const ziggy_ast: ZiggyAst = try .init(gpa, ziggy_src, .{});
    defer ziggy_ast.deinit(gpa);

    const schema_ast: Ast = try .init(gpa, schema_src);
    defer schema_ast.deinit(gpa);

    const errors = try schema_ast.validate(gpa, schema_src, ziggy_ast, ziggy_src);
    defer gpa.free(errors);

    try std.testing.expectEqual(1, errors.len);
    try std.testing.expect(errors[0].tag == .missing_field);
    try std.testing.expectEqualStrings("a", errors[0].tag.missing_field);
}
