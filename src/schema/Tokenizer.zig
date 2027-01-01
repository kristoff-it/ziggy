const Tokenizer = @This();
const std = @import("std");

idx: u32,

pub const init: Tokenizer = .{ .idx = 0 };

pub fn initFrom(src_idx: u32) Tokenizer {
    return .{ .idx = src_idx };
}

pub const Token = struct {
    tag: Tag,
    loc: Loc,

    pub const Tag = enum {
        invalid,
        root_sigil,
        union_kw,
        struct_kw,
        any_kw,
        int_kw,
        float_kw,
        slice_sigil,
        dict_sigil,
        bytes_kw,
        bool_kw,
        identifier,
        opt_int_kw,
        opt_float_kw,
        opt_slice_sigil,
        opt_dict_sigil,
        opt_bytes_kw,
        opt_bool_kw,
        opt_identifier,
        lb,
        rb,
        eq,
        colon,
        comma,
        doc_comment_line,
        eof,

        pub fn isExpr(t: Token.Tag) bool {
            return switch (t) {
                .any_kw,
                .bool_kw,
                .opt_bool_kw,
                .int_kw,
                .opt_int_kw,
                .float_kw,
                .opt_float_kw,
                .bytes_kw,
                .opt_bytes_kw,
                .slice_sigil,
                .opt_slice_sigil,
                .dict_sigil,
                .opt_dict_sigil,
                .identifier,
                .opt_identifier,
                => true,
                else => false,
            };
        }

        pub fn lexeme(self: Tag) []const u8 {
            return switch (self) {
                .invalid => "(invalid)",
                .root_sigil => "$",
                .union_kw => "union",
                .struct_kw => "struct",
                .any_kw => "any",
                .slice_sigil => "[]",
                .dict_sigil => "{:}",
                .comma => ",",
                .eq => "=",
                .colon => ":",
                .lb => "{",
                .rb => "}",
                .doc_comment_line => "(doc comment)",
                .bytes_kw => "bytes",
                .int_kw => "int",
                .float_kw => "float",
                .bool_kw => "bool",
                .identifier => "(identifier)",
                .opt_int_kw => "?int",
                .opt_float_kw => "?float",
                .opt_slice_sigil => "?[]",
                .opt_dict_sigil => "?{:}",
                .opt_bytes_kw => "?bytes",
                .opt_bool_kw => "?bool",
                .opt_identifier => "(optional identifier)",
                .eof => "EOF",
            };
        }
    };

    pub const Loc = struct {
        start: u32,
        end: u32,

        pub fn slice(loc: Loc, src: [:0]const u8) []const u8 {
            return src[loc.start..loc.end];
        }

        pub const Selection = struct {
            start: Position,
            end: Position,

            pub const Position = struct {
                line: u32,
                col: u32,
            };
        };

        pub fn getSelection(self: Loc, code: [:0]const u8) Selection {
            //TODO: ziglyph
            var selection: Selection = .{
                .start = .{ .line = 1, .col = 1 },
                .end = undefined,
            };

            for (code[0..self.start]) |c| {
                if (c == '\n') {
                    selection.start.line += 1;
                    selection.start.col = 1;
                } else selection.start.col += 1;
            }

            selection.end = selection.start;
            for (code[self.start..self.end]) |c| {
                if (c == '\n') {
                    selection.end.line += 1;
                    selection.end.col = 1;
                } else selection.end.col += 1;
            }
            return selection;
        }
    };
};

const State = enum {
    start,
    optional,
    optional_identifier,
    identifier,
    doc_comment_start,
    doc_comment,
    doc_comment_invalid,
};

pub fn next(t: *Tokenizer, src: [:0]const u8) Token {
    var tok: Token = .{
        .tag = undefined,
        .loc = .{
            .start = t.idx,
            .end = undefined,
        },
    };

    // defer std.debug.print("returning '{s}' {t} \n", .{ tok.loc.slice(src), tok.tag });
    state: switch (State.start) {
        .start => switch (src[t.idx]) {
            0 => {
                if (t.idx != src.len) {
                    t.idx += 1;
                    tok.tag = .invalid;
                    tok.loc.end = t.idx;
                    return tok;
                }
                tok.tag = .eof;
                tok.loc.start = @intCast(src.len);
                tok.loc.end = @intCast(src.len);
                return tok;
            },
            ' ', '\n', '\r', '\t' => {
                t.idx += 1;
                tok.loc.start += 1;
                continue :state .start;
            },
            '$' => {
                t.idx += 1;
                tok.tag = .root_sigil;
                tok.loc.end = t.idx;
                return tok;
            },
            ',' => {
                t.idx += 1;
                tok.tag = .comma;
                tok.loc.end = t.idx;
                return tok;
            },
            '=' => {
                t.idx += 1;
                tok.tag = .eq;
                tok.loc.end = t.idx;
                return tok;
            },
            ':' => {
                t.idx += 1;
                tok.tag = .colon;
                tok.loc.end = t.idx;
                return tok;
            },
            '[' => {
                t.idx += 1;
                if (src[t.idx] == ']') {
                    t.idx += 1;
                    tok.tag = .slice_sigil;
                    tok.loc.end = t.idx;
                    return tok;
                }

                tok.tag = .invalid;
                tok.loc.end = t.idx;
                return tok;
            },
            '{' => {
                t.idx += 1;
                if (src[t.idx] == ':') {
                    t.idx += 1;
                    if (src[t.idx] == '}') {
                        t.idx += 1;
                        tok.tag = .dict_sigil;
                        tok.loc.end = t.idx;
                        return tok;
                    }

                    tok.tag = .invalid;
                    tok.loc.end = t.idx;
                    return tok;
                }

                tok.tag = .lb;
                tok.loc.end = t.idx;
                return tok;
            },
            '}' => {
                t.idx += 1;
                tok.tag = .rb;
                tok.loc.end = t.idx;
                return tok;
            },
            '?' => {
                t.idx += 1;
                continue :state .optional;
            },
            'a'...'z', 'A'...'Z', '_' => {
                t.idx += 1;
                continue :state .identifier;
            },
            '/' => {
                t.idx += 1;
                continue :state .doc_comment_start;
            },
            else => {
                t.idx += 1;
                tok.tag = .invalid;
                tok.loc.end = t.idx;
                return tok;
            },
        },
        .optional => switch (src[t.idx]) {
            '[' => {
                t.idx += 1;
                if (src[t.idx] == ']') {
                    t.idx += 1;
                    tok.tag = .opt_slice_sigil;
                    tok.loc.end = t.idx;
                    return tok;
                }

                tok.tag = .invalid;
                tok.loc.end = t.idx;
                return tok;
            },
            '{' => {
                if (std.mem.startsWith(u8, src[t.idx..], "{:}")) {
                    t.idx += 3;
                    tok.tag = .opt_dict_sigil;
                    tok.loc.end = t.idx;
                    return tok;
                }

                tok.tag = .invalid;
                tok.loc.end = t.idx;
                return tok;
            },
            'a'...'z', 'A'...'Z', '_' => {
                t.idx += 1;
                continue :state .optional_identifier;
            },
            else => {
                tok.tag = .invalid;
                tok.loc.end = t.idx;
                return tok;
            },
        },
        .optional_identifier => switch (src[t.idx]) {
            'a'...'z', 'A'...'Z', '_', '0'...'9' => {
                t.idx += 1;
                continue :state .optional_identifier;
            },
            else => {
                tok.loc.end = t.idx;
                const slice = tok.loc.slice(src);
                if (std.mem.eql(u8, slice, "?bytes")) {
                    tok.tag = .opt_bytes_kw;
                } else if (std.mem.eql(u8, slice, "?bool")) {
                    tok.tag = .opt_bool_kw;
                } else if (std.mem.eql(u8, slice, "?int")) {
                    tok.tag = .opt_int_kw;
                } else if (std.mem.eql(u8, slice, "?float")) {
                    tok.tag = .opt_float_kw;
                } else if (std.mem.eql(u8, slice, "?struct")) {
                    tok.tag = .invalid;
                } else if (std.mem.eql(u8, slice, "?union")) {
                    tok.tag = .invalid;
                } else if (std.mem.eql(u8, slice, "?any")) {
                    tok.tag = .invalid;
                } else {
                    tok.tag = .opt_identifier;
                }
                return tok;
            },
        },
        .identifier => switch (src[t.idx]) {
            'a'...'z', 'A'...'Z', '_', '0'...'9' => {
                t.idx += 1;
                continue :state .identifier;
            },
            else => {
                tok.loc.end = t.idx;
                const slice = tok.loc.slice(src);
                if (std.mem.eql(u8, slice, "bytes")) {
                    tok.tag = .bytes_kw;
                } else if (std.mem.eql(u8, slice, "bool")) {
                    tok.tag = .bool_kw;
                } else if (std.mem.eql(u8, slice, "int")) {
                    tok.tag = .int_kw;
                } else if (std.mem.eql(u8, slice, "float")) {
                    tok.tag = .float_kw;
                } else if (std.mem.eql(u8, slice, "struct")) {
                    tok.tag = .struct_kw;
                } else if (std.mem.eql(u8, slice, "union")) {
                    tok.tag = .union_kw;
                } else if (std.mem.eql(u8, slice, "any")) {
                    tok.tag = .any_kw;
                } else {
                    tok.tag = .identifier;
                }
                return tok;
            },
        },
        .doc_comment_start => switch (src[t.idx]) {
            '/' => {
                if (!std.mem.startsWith(u8, src[t.idx..], "//")) {
                    tok.tag = .invalid;
                    tok.loc.end = t.idx;
                    return tok;
                }

                t.idx += 1;
                continue :state .doc_comment;
            },
            else => {
                tok.tag = .invalid;
                tok.loc.end = t.idx;
                return tok;
            },
        },
        .doc_comment => switch (src[t.idx]) {
            0, '\n' => {
                if (src[t.idx] == 0 and t.idx != src.len) continue :state .doc_comment_invalid;
                tok.tag = .doc_comment_line;
                tok.loc.end = t.idx;
                t.idx += @intFromBool(src[t.idx] != 0);
                return tok;
            },
            '\r' => {
                if (src[t.idx + 1] != '\n') continue :state .doc_comment_invalid;
                t.idx += 1;
                continue :state .doc_comment;
            },
            // All other control bytes except '\t'.
            0x1...'\t' - 1, '\n' + 1...'\r' - 1, '\r' + 1...0x1f => {
                continue :state .doc_comment_invalid;
            },
            else => |byte| {
                const len = std.unicode.utf8ByteSequenceLength(byte) catch {
                    continue :state .doc_comment_invalid;
                };
                if (src.len - t.idx < len or
                    !std.unicode.utf8ValidateSlice(src[t.idx..][0..len]))
                {
                    continue :state .doc_comment_invalid;
                }
                t.idx += len;
                continue :state .doc_comment;
            },
        },
        .doc_comment_invalid => {
            tok.tag = .invalid;
            tok.loc = .{ .start = t.idx, .end = t.idx + 1 };
            // the rest of the line is still a comment
            t.idx = @intCast(std.mem.findScalarPos(u8, src, t.idx, '\n') orelse src.len);
            return tok;
        },
    }

    comptime unreachable;
}

test "basics" {
    const case =
        \\$ = Frontmatter
        \\
        \\struct Frontmatter {
        \\    title: bytes      
        \\}
    ;

    // zig fmt: off
    const expected: []const Token.Tag = &.{
        .root_sigil, .eq, .identifier,
        
        .struct_kw, .identifier, .lb,
            .identifier, .colon, .bytes_kw,
        .rb,
    };
    // zig fmt: on

    var t: Tokenizer = .init;

    for (expected, 0..) |e, idx| {
        errdefer std.debug.print("failed at index: {}\n", .{idx});
        const tok = t.next(case);
        errdefer std.debug.print("bad token: {any}\n", .{tok});
        try std.testing.expectEqual(e, tok.tag);
    }

    try std.testing.expectEqual(t.next(case).tag, .eof);
}

test "more" {
    const case =
        \\$ = Message
        \\
        \\struct Message {
        \\    id: UUID,
        \\    time: int,
        \\    payload: Payload,
        \\    
        \\    union UUID {
        \\        uuid: bytes,
        \\    }
        \\}
        \\
        \\
        \\union Payload {
        \\    command: Command,
        \\    notification: Notification,
        \\}
        \\
        \\struct Command {
        \\    id: Id,
        \\    sender: bytes,
        \\    roles: []bytes,
        \\    /// Optional metadata. 
        \\    extra: ?{:}bytes,
        \\
        \\    union Id {
        \\        clear_chat,
        \\        send_message,
        \\    }
        \\}
    ;

    // zig fmt: off
    const expected: []const Token.Tag = &.{
        .root_sigil, .eq, .identifier,
        
        .struct_kw, .identifier, .lb,
            .identifier, .colon, .identifier, .comma,
            .identifier, .colon, .int_kw, .comma,
            .identifier, .colon, .identifier, .comma,
            
            .union_kw, .identifier, .lb,
                .identifier, .colon, .bytes_kw, .comma,
            .rb,
        .rb,
        
        .union_kw, .identifier, .lb,
            .identifier, .colon, .identifier, .comma,
            .identifier, .colon, .identifier, .comma,
        .rb,

        
        .struct_kw, .identifier, .lb,
            .identifier, .colon, .identifier, .comma,
            .identifier, .colon, .bytes_kw, .comma,
            .identifier, .colon, .slice_sigil, .bytes_kw, .comma,
            .doc_comment_line,
            .identifier, .colon, .opt_dict_sigil, .bytes_kw, .comma,
            
            .union_kw, .identifier, .lb,
                .identifier, .comma, 
                .identifier, .comma, 
            .rb,
        .rb,
    };
    // zig fmt: on

    var t: Tokenizer = .init;

    for (expected, 0..) |e, idx| {
        errdefer std.debug.print("failed at index: {} \n---\n{s}\n---\n", .{ idx, case[t.idx..] });
        const tok = t.next(case);
        errdefer std.debug.print("bad token: {any}\n", .{tok});
        try std.testing.expectEqual(e, tok.tag);
    }
    try std.testing.expectEqual(t.next(case).tag, .eof);
}
test "sigil errors" {
    const case =
        \\[{:}
        \\[]]
        \\[{:}]
        \\[[]]
        \\{[]}
        \\{:[]}
        \\{[]:}
        \\{:[]:}
        \\{:[]
        \\{:{:}
        \\{:{:}}
        \\{:{:}:}
    ;

    // zig fmt: off
    const expected: []const Token.Tag = &.{
        .invalid, .dict_sigil,
        .slice_sigil, .invalid,
        .invalid, .dict_sigil, .invalid,
        .invalid, .slice_sigil, .invalid,
        .lb, .slice_sigil, .rb,
        .invalid, .slice_sigil, .rb,
        .lb, .slice_sigil, .colon, .rb,
        .invalid, .slice_sigil, .colon, .rb,
        .invalid, .slice_sigil,
        .invalid, .dict_sigil,
        .invalid, .dict_sigil, .rb,
        .invalid, .dict_sigil, .colon, .rb,
    };
    // zig fmt: on

    var t: Tokenizer = .init;

    for (expected, 0..) |e, idx| {
        errdefer std.debug.print("failed at index: {} \n---\n{s}\n---\n", .{ idx, case[t.idx..] });
        const tok = t.next(case);
        errdefer std.debug.print("bad token: {any}\n", .{tok});
        try std.testing.expectEqual(e, tok.tag);
    }
    try std.testing.expectEqual(t.next(case).tag, .eof);
}

// test "fuzz" {
//     const Context = struct {
//         fn testOne(_: @This(), input: []const u8) anyerror!void {
//             const src = try std.testing.allocator.dupeZ(u8, input);
//             defer std.testing.allocator.free(src);

//             if (@import("builtin").fuzz) std.debug.print("---begin---\n{s}\n-------\n", .{input});
//             var t: Tokenizer = .{};
//             while (true) {
//                 if (t.next(src).tag == .eof) break;
//             }
//         }
//     };
//     try std.testing.fuzz(Context{}, Context.testOne, .{});
// }

test "zero bytes" {
    const case = "$ = int\n\x00\nstruct";
    const expected: []const Token.Tag = &.{
        .root_sigil, .eq,        .int_kw,
        .invalid,    .struct_kw, .eof,
    };

    var t: Tokenizer = .init;
    for (expected) |e| try std.testing.expectEqual(e, t.next(case).tag);
}

test "invalid bytes in doc comments" {
    const invalid: []const [:0]const u8 = &.{
        "\x00", "\x01", "\x1f", "\r", "\r\r", // control bytes
        "\xc3", "\xff", "\x80", "\xc3b", "\xe2\x82", "\xed\xa0\x80", // UTF-8
    };
    for (invalid) |bytes| for ([_][]const u8{ " c", "" }) |rest| {
        errdefer std.debug.print("{any} '{s}'\n", .{ bytes, rest });
        var buf: [32]u8 = undefined;
        const src = try std.fmt.bufPrintSentinel(&buf, "/// a {s}{s}\nint", .{ bytes, rest }, 0);
        if (rest.len == 0 and std.mem.eql(u8, bytes, "\r")) continue; // a line ending

        var t: Tokenizer = .init;
        const tok = t.next(src);
        try std.testing.expectEqual(.invalid, tok.tag);
        try std.testing.expectEqual(Token.Loc{ .start = 6, .end = 7 }, tok.loc);
        try std.testing.expectEqual(.int_kw, t.next(src).tag);
        try std.testing.expectEqual(.eof, t.next(src).tag);
    };

    for ([_][:0]const u8{ "/// a\tb \x7f", "/// é€😀\r\n", "///" }) |src| {
        var t: Tokenizer = .init;
        try std.testing.expectEqual(.doc_comment_line, t.next(src).tag);
        try std.testing.expectEqual(.eof, t.next(src).tag);
    }
}
