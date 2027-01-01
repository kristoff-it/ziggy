const Deserializer = @This();

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const root = @import("root.zig");
const Tokenizer = @import("Tokenizer.zig");
const Token = Tokenizer.Token;
const Ast = @import("Ast.zig");
const schema = @import("schema");

gpa: Allocator,
src: [:0]const u8,
meta: *Meta,
opts: Options,
/// Don't access directly to consume tokens, use `Deserializer.next` as
/// that function will report byte strings with invalid escape sequences
/// automatically.
tokenizer: *Tokenizer,

pub const Options = struct {
    /// If set to `to_unescape` you will need to ensure the lifetime of `src`
    /// outlasts the result of calling `deserializeLeaky`.
    copy_strings: CopyStrings = .to_unescape,
    /// Allows you to parse a Ziggy Document embedded in another file, like
    /// SuperMD for example.
    ///
    /// See the doc comment of `Tokenizer.Delimiter` for more info.
    ///
    /// When expecting a delimiter, on successful deserialization, `meta.doc`
    /// will be populated with information about the length of the Ziggy
    /// Document that can help you with subsequent parsing operations.
    delimiter: Tokenizer.Delimiter = .none,
    pub const CopyStrings = enum {
        to_unescape,
        always,
    };
};

/// Metadata relative to a deserialization process.
/// All the data in this type will be filled out by the deserialization
/// function. Depending on the outcome and deserialization options provided,
/// different sections will be defined, leaving others set to `undefined`.
///
/// Make sure to learn which section is populated under which conditions.
pub const Meta = struct {
    /// On deserialization ERROR contains the location where the error happened,
    /// set to undefined otherwise.
    error_loc: Token.Loc,
    /// On deserialization ERROR, when the error is `MissingField`, contains the
    /// name of the first missing field encountered (points at static memory),
    /// set to undefined otherwise.
    missing_field_name: []const u8,
    /// On deserialization SUCCESS, when delimiter is not `.none`, set to
    /// undefined otherwise
    doc: Doc,

    pub const init: Meta = undefined;

    pub const Doc = struct {
        /// Number of newlines encountered while deserializing the Ziggy
        /// Document. This value is useful to compensate for the missing
        /// lines if you then need to report parsing errors in the outer
        /// document .
        lines: u32,
        /// Byte offset where the Ziggy Document ends.
        /// Includes the end delimiter.
        end: u32,
    };

    /// Implements the correct error reporting procedure for `deserializeLeaky`.
    /// You can use this function directly or copy some of its contents to
    /// make your own error reporting function.
    ///
    /// Asserts that `e` is not error.OutOfMemory
    pub fn reportErrors(
        meta: Meta,
        gpa: Allocator,
        /// The same options passed to deserialize(Leaky).
        opts: Options,
        /// Path to the Ziggy Document, null will show "<stdin>" instead.
        path: ?[]const u8,
        src: [:0]const u8,
        /// The error returned by deserialize(Leaky).
        e: Error,
        w: *Io.Writer,
    ) error{ OutOfMemory, WriteFailed }!void {
        const ast: Ast = try .init(gpa, src, .{ .delimiter = opts.delimiter });
        defer ast.deinit(gpa);

        if (ast.errors.len > 0) {
            for (ast.errors) |err| {
                const sel = err.main_location.getSelection(src);
                const lp = linePreview(src, err.main_location);
                try w.print("{s}:{}:{} {f}\n{f}\n", .{
                    path orelse "<stdin>",
                    sel.start.line,
                    sel.start.col,
                    err.tag,
                    lp,
                });
            }
            return;
        }

        const desc = switch (e) {
            error.OutOfMemory => unreachable, // handle elsewhere
            error.UnexpectedToken => "unexpected token",
            error.UnexpectedValue => "unexpected value",
            error.Overflow => "integer overflow",
            error.DuplicateField => "duplicate field",
            error.UnknownField => "unknown field",
            error.MissingField => "missing field",

            // Invalid escape sequences, etc. are always caught by the parser.
            error.InvalidEscapeSequence,
            error.InvalidControlByte,
            error.InvalidUtf8,
            => unreachable,
        };

        const sel = meta.error_loc.getSelection(src);
        try w.print("{s}:{}:{} {s}", .{
            path orelse "<stdin>",
            sel.start.line,
            sel.start.col,
            desc,
        });

        switch (e) {
            error.OutOfMemory => unreachable, // must be handled manually
            error.InvalidEscapeSequence,
            error.InvalidControlByte,
            error.InvalidUtf8,
            => unreachable, // handled above
            error.Overflow => {},
            error.UnexpectedToken,
            error.UnexpectedValue,
            error.DuplicateField,
            error.UnknownField,
            => {
                var tok_slice = meta.error_loc.slice(src);
                if (tok_slice.len == 0) {
                    tok_slice = "EOF";
                } else switch (e) {
                    error.DuplicateField,
                    error.UnknownField,
                    => tok_slice = switch (tok_slice[0]) {
                        '.' => switch (tok_slice[tok_slice.len - 1]) {
                            '(' => tok_slice[1 .. tok_slice.len - 1],
                            else => tok_slice[1..],
                        },
                        '"' => tok_slice[1 .. tok_slice.len - 1],
                        else => unreachable,
                    },
                    error.UnexpectedValue, error.UnexpectedToken => {},
                    else => unreachable,
                }
                try w.print(" '{s}'", .{tok_slice});
            },
            error.MissingField => {
                try w.print(" '{s}'", .{meta.missing_field_name});
            },
        }

        const lp = linePreview(src, meta.error_loc);
        try w.print("\n{f}", .{lp});
    }

    /// Same as reportErrors but as a formatter.
    pub fn reportErrorsFmt(
        meta: Meta,
        gpa: Allocator,
        opts: Options,
        path: ?[]const u8,
        src: [:0]const u8,
        e: Error,
    ) Fmt {
        return .{
            .gpa = gpa,
            .meta = meta,
            .opts = opts,
            .path = path,
            .src = src,
            .e = e,
        };
    }

    pub const Fmt = struct {
        gpa: Allocator,
        meta: Meta,
        opts: Options,
        path: ?[]const u8,
        src: [:0]const u8,
        e: Error,
        pub fn format(fmt: *const Fmt, w: *Io.Writer) !void {
            fmt.meta.reportErrors(
                fmt.gpa,
                fmt.opts,
                fmt.path,
                fmt.src,
                fmt.e,
                w,
            ) catch return error.WriteFailed;
        }
    };
};
pub const Error = error{
    OutOfMemory,
    UnexpectedToken,
    UnexpectedValue,

    Overflow,
    DuplicateField,
    UnknownField,
    MissingField,
} || NextError;

const NextError = error{ InvalidEscapeSequence, InvalidControlByte, InvalidUtf8 };

/// Returns the next token, consuming it.
/// When encountering a byte literal that contains invalid escape sequences,
/// sets the correct fields in `d.meta` and returns `error.InvalidEscapeSequence`.
pub fn next(d: *const Deserializer) NextError!Token {
    const tok = d.tokenizer.next(d.src, true);
    switch (tok.tag) {
        .bytes_escapes_or_invalid, .bytes_line_invalid, .comment_line => {
            if (d.tokenizer.first_invalid.start != 0) {
                d.meta.error_loc = d.tokenizer.first_invalid;
                return switch (d.src[d.tokenizer.first_invalid.start]) {
                    '\\' => error.InvalidEscapeSequence,
                    0...0x1f => error.InvalidControlByte,
                    else => error.InvalidUtf8,
                };
            }
        },
        else => {},
    }
    return tok;
}

/// Returns the next token tag, without consuming it.
pub fn peek(d: *const Deserializer) Token.Tag {
    var copy = d.tokenizer.*;
    return copy.next(d.src, true).tag;
}

/// Sets the right meta field and returns error.UnexpectedToken, to be used when
/// encountering an unexpected token in a custom deserialization function.
pub fn unexpected(d: *const Deserializer, tok: Token) Error {
    d.meta.error_loc = tok.loc;
    return error.UnexpectedToken;
}

/// Sets the right meta field and returns one of:
///
/// - error.UnexpectedToken
/// - error.UnexpectedValue
///
/// The return error depends whether the token found can represent (part
/// of) a value or not. To be used when attempting to parse a *value* and
/// encountering an unexpected token in a custom deserialization function.
pub fn unexpectedValue(d: *const Deserializer, tok: Token) Error {
    d.meta.error_loc = tok.loc;
    return switch (tok.tag) {
        // zig fmt: off
        .bytes_no_escapes, .bytes_escapes_or_invalid,
        .bytes_line,       .bytes_line_invalid,
        .dotlb,            .true,
        .false,            .float,
        .identifier,       .nan,
        .neg_inf,          .pos_inf,
        .null,             .union_case,
        .integer_bin,      .integer_oct,
        .integer_dec,      .integer_hex,
        .lb,
        // zig fmt: on
        => error.UnexpectedValue,
        else => error.UnexpectedToken,
    };
}

/// Sets the right meta field and returns error.Overflow, to be used when
/// encountering an integer overflow in a custom deserialization function.
pub fn overflow(d: *const Deserializer, tok: Token) Error {
    d.meta.error_loc = tok.loc;
    return error.Overflow;
}

/// Sets the right meta field and returns error.LengthMismatch, to be used when
/// deserializing a Zig array and encountering a Ziggy array of different length.
pub fn lengthMismatch(d: *const Deserializer, tok: Token) Error {
    d.meta.error_loc = tok.loc;
    return error.LengthMismatch;
}

/// Sets the right meta field and returns error.DuplicateField, to be used when
/// encountering a duplicate field in a custom deserialization function.
pub fn duplicateField(d: *const Deserializer, tok: Token) Error {
    d.meta.error_loc = tok.loc;
    return error.DuplicateField;
}

/// Sets the right meta field and returns error.UnknownField, to be used when
/// encountering an unkown field in a custom deserialization function.
pub fn unknownField(d: *const Deserializer, tok: Token) Error {
    d.meta.error_loc = tok.loc;
    return error.UnknownField;
}

/// Sets the right meta field and returns error.MissingField, to be used when
/// encountering a missing field in a custom deserialization function.
/// It's expected for `tok` to be the final token of the container:
///  - .rb for a struct or a dict
///  - .eod, .eof for a braceless struct
pub fn missingField(d: *const Deserializer, tok: Token, name: []const u8) Error {
    d.meta.error_loc = tok.loc;
    d.meta.missing_field_name = name;
    return error.MissingField;
}

/// Turns a Ziggy Document string into Zig types without having to go through an
/// AST first. This function can also be used to parse Ziggy Documents embedded
/// in other files, like SuperMD or HTML, see `Options.delimiter` for more info.
///
/// Since we don't build an AST when deserializing the Ziggy Document, any error
/// reported by this function (other than OutOfMemory) should not be immediately
/// shown to the user, instead:
///
/// 1. Build an AST and report any parsing error found.
/// 2. If the AST does not contain any parsing error, then show the error
///    returned by this function.
///
/// This will guarantee the highest level of quality of error reporting.
/// See `Meta.reportErrors` for a convenience function that implements this
/// process.
///
/// Given that the type passed in might have default values, it might be not
/// immediately obvious how to free an allocated value correctly, hence the
/// 'Leaky' suffix. For long running programs you will want to pass in an arena
/// allocator.
///
/// See `deserialize` for a convenient way of attaching an arena allocator to a
/// deserialized value.
pub fn deserializeLeaky(
    T: type,
    gpa: Allocator,
    src: [:0]const u8,
    meta: *Meta,
    opts: Options,
) Deserializer.Error!T {
    var tokenizer: Tokenizer = .init(opts.delimiter);
    var d: Deserializer = .{
        .gpa = gpa,
        .src = src,
        .meta = meta,
        .opts = opts,
        .tokenizer = &tokenizer,
    };

    const result = try d.deserializeOne(T, try d.next(), true);
    const end = tokenizer.next(src, true);
    switch (end.tag) {
        .eof => {},
        .eod => meta.doc = .{ .lines = tokenizer.lines, .end = end.loc.end },
        else => {
            meta.error_loc = end.loc;
            return error.UnexpectedToken;
        },
    }

    return result;
}

/// Same as `deserializeLeaky` (make sure to read its description!) but it
/// bundles the return value with an arena allocator. You can then call `deinit`
/// on the returned value to free all allocated data.
pub fn deserialize(
    T: type,
    gpa: Allocator,
    src: [:0]const u8,
    meta: *Meta,
    opts: Options,
) Deserializer.Error!Value(T) {
    var result: Value(T) = undefined;
    result.arena_state = .init(gpa);
    errdefer result.deinit();

    result.value = try deserializeLeaky(T, result.arena_state.allocator(), src, meta, opts);
    return result;
}

pub fn Value(T: type) type {
    return struct {
        value: T,
        arena_state: std.heap.ArenaAllocator,

        pub fn deinit(v: @This()) void {
            v.arena_state.deinit();
        }
    };
}

/// Deserializes one full value of type `T`.
/// Does not check that the tokenizer has reached EOD/EOF.
///
/// If you're looking to deserialize an entire Ziggy Document, you probably
/// don't want to use this function. Use `root.deserializeLeaky` instead.
///
/// If you're implementing a custom deserialization function in `ziggy_options`,
/// you will probably want to call this function from the provided
/// `Deserializer` parameter to deserialize basic types.
pub fn deserializeOne(d: *const Deserializer, T: type, first: Token, top_lvl: bool) Error!T {
    switch (@typeInfo(T)) {
        .type,
        .void,
        .null,
        .noreturn,
        .undefined,
        .error_union,
        .error_set,
        .@"fn",
        .@"opaque",
        .frame,
        .@"anyframe",
        .enum_literal,
        .spirv,
        => @compileError("cannot deserialize " ++ @tagName(@typeInfo(T))),

        .bool => switch (first.tag) {
            .true => return true,
            .false => return false,
            else => return d.unexpectedValue(first),
        },
        .comptime_float, .float => switch (first.tag) {
            .integer_bin, .integer_oct, .integer_hex, .integer_dec => {
                return @floatFromInt(std.fmt.parseInt(i64, first.loc.slice(d.src), 0) catch {
                    // The token was already validated and parsing floats cannot overflow.
                    unreachable;
                });
            },
            .float => {
                return std.fmt.parseFloat(T, first.loc.slice(d.src)) catch {
                    // The token was already validated and parsing floats cannot overflow.
                    unreachable;
                };
            },
            .pos_inf => return std.math.inf(T),
            .neg_inf => return -std.math.inf(T),
            .nan => return std.math.nan(T),
            else => return d.unexpectedValue(first),
        },
        .comptime_int, .int => switch (first.tag) {
            .integer_bin, .integer_oct, .integer_hex, .integer_dec => {
                return std.fmt.parseInt(T, first.loc.slice(d.src), 0) catch |err| {
                    switch (err) {
                        error.InvalidCharacter => unreachable,
                        error.Overflow => return d.overflow(first),
                    }
                };
            },
            else => return d.unexpectedValue(first),
        },
        .optional => |info| switch (first.tag) {
            .null => return null,
            else => return try d.deserializeOne(info.child, first, top_lvl),
        },
        .@"enum" => {
            if (root.getOptions(T)) |opt| if (opt.deserialize) |des| {
                return des(d, first, top_lvl);
            };

            switch (first.tag) {
                .identifier => return std.meta.stringToEnum(T, first.loc.slice(d.src)[1..]) orelse
                    d.unknownField(first),
                else => return d.unexpectedValue(first),
            }
        },
        .@"union" => |info| {
            if (root.getOptions(T)) |opt| if (opt.deserialize) |des| {
                return des(d, first, top_lvl);
            };

            if (info.tag_type == null) @compileError("cannot deserialize untagged unions");
            switch (first.tag) {
                .identifier => {
                    const tag = first.loc.slice(d.src)[1..]; // skip '.'
                    inline for (info.field_names, info.field_types) |f_name, f_type| {
                        if (std.mem.eql(u8, f_name, tag)) {
                            if (f_type != void) return d.unexpectedValue(first);
                            return @unionInit(T, f_name, {});
                        }
                    } else return d.unknownField(first);
                },
                .union_case => {
                    const tag = blk: {
                        const raw = first.loc.slice(d.src)[1..]; // skip '.'
                        break :blk raw[0 .. raw.len - 1]; // skip '('
                    };

                    inline for (info.field_names, info.field_types) |f_name, f_type| {
                        if (std.mem.eql(u8, f_name, tag)) {
                            if (f_type == void) return d.unexpectedValue(first);
                            const value = @unionInit(
                                T,
                                f_name,
                                try d.deserializeOne(
                                    f_type,
                                    try d.next(),
                                    top_lvl,
                                ),
                            );

                            const tok = try d.next();
                            if (tok.tag != .rp) return d.unexpected(tok);
                            return value;
                        }
                    } else return d.unknownField(first);
                },
                else => return d.unexpectedValue(first),
            }
        },
        .array, .vector => |info| {
            var arr: T = undefined;

            if (first.tag != .lsb) return d.unexpectedValue(first);
            if (arr.len == 0) {
                const maybe_rsb = try d.next();
                return if (maybe_rsb.tag == .rsb) arr else d.lengthMismatch(maybe_rsb);
            }

            for (&arr, 0..) |*elem, idx| {
                const tok = try d.next();
                if (tok.tag == .rsb) {
                    return if (idx == arr.len - 1) arr else d.lengthMismatch(tok);
                }

                elem.* = try d.deserializeOne(
                    info.child,
                    try d.next(),
                    false,
                );

                switch (d.peek()) {
                    .comma => {
                        _ = try d.next();
                        continue;
                    },
                    .rsb => return if (idx == arr.len - 1) arr else d.lengthMismatch(next),
                    else => return d.unexpected(try d.next()),
                }
            }
            comptime unreachable;
        },
        .@"struct" => |info| {
            if (root.getOptions(T)) |opt| if (opt.deserialize) |des| {
                return des(d, first, top_lvl);
            };

            var seen: std.StaticBitSet(info.field_names.len) = .empty;
            var result: T = undefined;

            const skip_fields = if (root.getOptions(T)) |opts| opts.skip_fields else &.{};
            const loc_field = if (root.getOptions(T)) |opts| opts.loc_field else null;
            if (loc_field) |lf| {
                @field(result, @tagName(lf)).start = first.loc.start;
            }

            var field_token = if (top_lvl and first.tag == .identifier)
                first
            else switch (first.tag) {
                .eod, .eof => {
                    d.meta.doc = .{ .lines = d.tokenizer.lines, .end = first.loc.end };
                    if (top_lvl) {
                        try d.finalizeStruct(&result, info, &seen, first);
                        return result;
                    } else return d.unexpected(first);
                },
                .lb => return try d.deserializeDict(T, &result, info, &seen, first),
                .dotlb => try d.next(),
                else => return d.unexpectedValue(first),
            };

            outer: while (true) { // this is safe because we're filling `seen`
                switch (field_token.tag) {
                    .identifier => {},
                    .rb, .eod, .eof => {
                        if (first.tag == .identifier) switch (field_token.tag) {
                            // braceless top lvl struct
                            .eof => {},
                            .eod => d.meta.doc = .{
                                .lines = d.tokenizer.lines,
                                .end = field_token.loc.end,
                            },
                            else => return d.unexpected(field_token),
                        } else switch (field_token.tag) {
                            .rb => {},
                            else => return d.unexpected(field_token),
                        }

                        // done parsing the struct, see if we have any missing field
                        try d.finalizeStruct(&result, info, &seen, field_token);
                        return result;
                    },
                    else => return d.unexpected(field_token),
                }
                const name = field_token.loc.slice(d.src)[1..]; // skip '.'

                inline for (
                    info.field_names,
                    info.field_types,
                    info.field_attrs,
                    0..,
                ) |f_name, f_type, f_attrs, idx| {
                    // skip fields
                    @setEvalBranchQuota(100000);
                    if (comptime std.mem.indexOfScalar(
                        std.meta.FieldEnum(T),
                        skip_fields,
                        std.meta.stringToEnum(std.meta.FieldEnum(T), f_name).?,
                    ) != null) return d.unknownField(field_token);

                    // We skip seen fields to optimize the happy path
                    if (!seen.isSet(idx) and std.mem.eql(u8, f_name, name)) {
                        const eql = try d.next();
                        if (eql.tag != .eql) return d.unexpected(eql);

                        // Non-optional fields with a default value
                        // can decode null as the default value.
                        const first_value_tok = try d.next();
                        if (f_attrs.default_value_ptr != null and
                            @typeInfo(f_type) != .optional and first_value_tok.tag == .null)
                        {
                            const dv_ptr: *const f_type = @ptrCast(@alignCast(f_attrs.default_value_ptr));
                            @field(result, f_name) = dv_ptr.*;
                        } else {
                            @field(result, f_name) = try d.deserializeOne(
                                f_type,
                                first_value_tok,
                                false,
                            );
                        }

                        seen.set(idx);

                        const has_comma = d.peek() == .comma;
                        if (has_comma) _ = try d.next();
                        field_token = try d.next();
                        if (!has_comma and field_token.tag == .identifier) {
                            return d.unexpected(field_token);
                        }
                        continue :outer;
                    }
                } else {
                    // unhappy path, either an unknown field or a duplicate field
                    inline for (info.field_names, 0..) |f_name, idx| {
                        if (std.mem.eql(u8, f_name, name)) {
                            // duplicate
                            assert(seen.isSet(idx));
                            return d.duplicateField(field_token);
                        }
                    } else return d.unknownField(field_token);
                    comptime unreachable;
                }
            }
            comptime unreachable;
        },
        .pointer => |info| switch (info.size) {
            .c, .many => @compileError("cannot deserialize many or c-style pointers"),
            .one => {
                //`T` might be `*const Child`, so we use `*info.child`
                const ptr: *info.child = try d.gpa.create(info.child);
                errdefer d.gpa.destroy(ptr);

                ptr.* = try d.deserializeOne(info.child, first, top_lvl);
                return ptr;
            },
            .slice => switch (info.child) {
                u8 => {
                    switch (first.tag) {
                        .bytes_no_escapes,
                        .bytes_escapes_or_invalid,
                        .bytes_line,
                        .bytes_line_invalid,
                        => return d.parseBytes(T, first),
                        else => return d.unexpectedValue(first),
                    }
                },
                else => {
                    if (first.tag != .lsb) return d.unexpected(first);

                    var buf: std.ArrayList(info.child) = .empty;
                    errdefer buf.deinit(d.gpa);

                    while (true) {
                        const tok = try d.next();
                        if (tok.tag == .rsb) break;

                        try buf.append(d.gpa, try d.deserializeOne(
                            info.child,
                            tok,
                            false,
                        ));

                        switch (d.peek()) {
                            .comma => {
                                _ = try d.next();
                                continue;
                            },
                            .rsb => continue,
                            else => return d.unexpected(try d.next()),
                        }

                        comptime unreachable;
                    }

                    if (info.sentinel()) |s| {
                        return buf.toOwnedSliceSentinel(d.gpa, s);
                    } else {
                        return buf.toOwnedSlice(d.gpa);
                    }
                },
            },
        },
    }

    comptime unreachable;
}

fn finalizeStruct(
    d: *const Deserializer,
    result: anytype,
    info: std.builtin.Type.Struct,
    seen: anytype,
    last: Token,
) Error!void {
    const loc_field = if (root.getOptions(@TypeOf(result.*))) |opts| opts.loc_field else null;
    if (loc_field) |lf| {
        @field(result, @tagName(lf)).end = d.tokenizer.idx;
    }

    inline for (
        info.field_names,
        info.field_types,
        info.field_attrs,
        0..,
    ) |f_name, f_type, f_attrs, idx| {
        if (loc_field) |lf| if (comptime std.mem.eql(u8, f_name, @tagName(lf))) continue;
        if (!seen.isSet(idx)) {
            if (f_attrs.default_value_ptr != null) {
                const dv_ptr: *const f_type = @ptrCast(@alignCast(f_attrs.default_value_ptr));
                @field(result, f_name) = dv_ptr.*;
                // @field(result, f_name) = f_attrs.defaultValue(f_type).?;
            } else {
                return d.missingField(last, f_name);
            }
        }
    }
}

inline fn deserializeDict(
    d: *const Deserializer,
    T: type,
    result: *T,
    info: std.builtin.Type.Struct,
    seen: anytype,
    first: Token,
) Error!T {
    assert(first.tag == .lb);
    const skip_fields = if (root.getOptions(T)) |opts| opts.skip_fields else &.{};

    var field_token = try d.next();
    outer: while (true) {
        switch (field_token.tag) {
            .bytes_no_escapes, .bytes_escapes_or_invalid => {},
            .rb => {
                try d.finalizeStruct(result, info, seen, field_token);
                return result.*;
            },
            else => return d.unexpected(field_token),
        }

        const has_escapes = field_token.tag == .bytes_escapes_or_invalid;
        const name = if (has_escapes) try d.parseBytes([]const u8, field_token) else blk: {
            const raw = field_token.loc.slice(d.src);
            break :blk raw[1 .. raw.len - 1];
        };
        defer if (has_escapes) d.gpa.free(name);

        inline for (info.field_names, info.field_types, 0..) |f_name, f_type, idx| {
            // skip fields
            @setEvalBranchQuota(100000);
            if (comptime std.mem.indexOfScalar(
                std.meta.FieldEnum(T),
                skip_fields,
                std.meta.stringToEnum(std.meta.FieldEnum(T), f_name).?,
            ) != null) return d.unknownField(field_token);

            // We skip seen fields to optimize the happy path
            if (!seen.isSet(idx) and std.mem.eql(u8, f_name, name)) {
                const colon = try d.next();
                if (colon.tag != .colon) return d.unexpected(colon);

                @field(result, f_name) = try d.deserializeOne(
                    f_type,
                    try d.next(),
                    false,
                );
                seen.set(idx);

                const has_comma = d.peek() == .comma;
                if (has_comma) _ = try d.next();
                field_token = try d.next();
                if (!has_comma and field_token.tag != .rb) {
                    return d.unexpected(field_token);
                }
                continue :outer;
            }
        } else {
            // unhappy path, either an unknown field or a duplicate field
            inline for (info.field_names, 0..) |f_name, idx| {
                if (std.mem.eql(u8, f_name, name)) {
                    // duplicate
                    assert(seen.isSet(idx));
                    return d.duplicateField(field_token);
                }
            } else return d.unknownField(field_token);
            comptime unreachable;
        }
    }
}

fn parseBytes(
    d: *const Deserializer,
    T: type,
    first_token: Token,
) Error!T {
    const info = @typeInfo(T).pointer;
    assert(info.child == u8);
    assert(info.size == .slice);

    const src = first_token.loc.slice(d.src);
    switch (first_token.tag) {
        .bytes_no_escapes => {
            const bytes = src[1 .. src.len - 1];
            const sentinel = info.sentinel() orelse {
                switch (d.opts.copy_strings) {
                    .to_unescape => if (info.attrs.@"const")
                        return bytes
                    else
                        return d.gpa.dupe(u8, bytes),
                    .always => return d.gpa.dupe(u8, bytes),
                }
            };
            return d.gpa.dupeSentinel(u8, bytes, sentinel);
        },
        .bytes_escapes_or_invalid => {
            var aw: Io.Writer.Allocating = .init(d.gpa);
            errdefer aw.deinit();

            first_token.parseBytesWithEscapes(d.src, &aw.writer) catch {
                return error.OutOfMemory;
            };

            if (info.sentinel()) |sentinel| {
                return aw.toOwnedSliceSentinel(sentinel);
            } else {
                return aw.toOwnedSlice();
            }
        },
        .bytes_line => {
            var result: std.ArrayList(u8) = .empty;
            errdefer result.deinit(d.gpa);

            var current = first_token;
            while (current.tag == .bytes_line) {
                try result.appendSlice(d.gpa, current.loc.slice(d.src)[2..]);
                if (d.peek() != .bytes_line and d.peek() != .bytes_line_invalid) break;
                try result.append(d.gpa, '\n');
                current = try d.next();
            }

            if (info.sentinel()) |s| {
                return result.toOwnedSliceSentinel(d.gpa, s);
            } else {
                return result.toOwnedSlice(d.gpa);
            }
        },
        else => return d.unexpectedValue(first_token),
    }
}

pub const LinePreview = struct {
    code: []const u8,
    spaces: u32,
    carets: u32,

    pub fn format(lp: LinePreview, w: *Io.Writer) Io.Writer.Error!void {
        try w.print("|   {s}\n", .{lp.code});
        try w.writeAll("|   ");
        try w.splatByteAll(' ', lp.spaces);
        try w.splatByteAll('^', lp.carets);
        try w.writeAll("\n");
    }
};

pub fn linePreview(src: [:0]const u8, loc: Tokenizer.Token.Loc) LinePreview {
    const line_off = loc.line(src);
    // std.debug.print("line off = [{s}]\n", .{line_off.line});

    const line_trim_left = std.mem.trimStart(u8, line_off.line, &std.ascii.whitespace);
    const start_trim_left = line_off.start + line_off.line.len - line_trim_left.len;

    const caret_len = loc.end - loc.start;
    const caret_spaces_len = loc.start -| start_trim_left;

    const line_trim = std.mem.trimEnd(u8, line_trim_left, &std.ascii.whitespace);

    return .{
        .code = line_trim,
        .spaces = @intCast(caret_spaces_len),
        .carets = @intCast(caret_len),
    };
}

test "struct - basics" {
    const case =
        \\.foo = "bar",
        \\.bar = false,
    ;

    const Case = struct {
        foo: []const u8,
        bar: bool,
    };

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var meta: Meta = undefined;
    const c = try deserializeLeaky(Case, arena, case, &meta, .{});

    try std.testing.expectEqualStrings("bar", c.foo);
    try std.testing.expectEqual(false, c.bar);
}

test "struct - top level curlies" {
    const case =
        \\.{
        \\   .foo = "bar",
        \\   .bar = false,
        \\}
    ;

    const Case = struct {
        foo: []const u8,
        bar: bool,
    };

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var meta: Meta = undefined;
    const c = try deserializeLeaky(Case, arena, case, &meta, .{});

    try std.testing.expectEqualStrings("bar", c.foo);
    try std.testing.expectEqual(false, c.bar);
}

test "struct - optional comma" {
    const case =
        \\.foo = "bar",
        \\.bar = false
    ;

    const Case = struct {
        foo: []const u8,
        bar: bool,
    };

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var meta: Meta = undefined;
    const c = try deserializeLeaky(Case, arena, case, &meta, .{});

    try std.testing.expectEqualStrings("bar", c.foo);
    try std.testing.expectEqual(false, c.bar);
}

test "string" {
    const case =
        \\
        \\ "foo"
        \\
    ;

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var meta: Meta = undefined;
    const result = try deserializeLeaky([]const u8, arena, case, &meta, .{});

    try std.testing.expectEqualStrings("foo", result);
}

test "union" {
    const case =
        \\
        \\ .date("2020-07-06T00:00:00")
        \\
    ;

    const Case = union(enum) {
        date: [:0]const u8,
    };

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var meta: Meta = undefined;
    const result = try deserializeLeaky(Case, arena, case, &meta, .{});

    try std.testing.expectEqualStrings("2020-07-06T00:00:00", result.date);
}

test "int basics" {
    const case =
        \\
        \\ 1042
        \\
    ;

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var meta: Meta = undefined;
    const result = try deserializeLeaky(usize, arena, case, &meta, .{});

    try std.testing.expectEqual(1042, result);
}

test "float basics" {
    const case =
        \\
        \\ 10.42
        \\
    ;

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var meta: Meta = undefined;
    const result = try deserializeLeaky(f64, arena, case, &meta, .{});

    try std.testing.expectEqual(10.42, result);
}

test "float special values" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var meta: Meta = undefined;

    const case_pos_inf =
        \\
        \\ inf
        \\
    ;
    const result_pos_inf = try deserializeLeaky(f64, arena, case_pos_inf, &meta, .{});
    try std.testing.expect(std.math.isPositiveInf(result_pos_inf));

    const case_neg_inf =
        \\
        \\ -inf
        \\
    ;
    const result_neg_inf = try deserializeLeaky(f64, arena, case_neg_inf, &meta, .{});
    try std.testing.expect(std.math.isNegativeInf(result_neg_inf));

    const case_nan =
        \\
        \\ nan
        \\
    ;
    const result_nan = try deserializeLeaky(f64, arena, case_nan, &meta, .{});
    try std.testing.expect(std.math.isNan(result_nan));
}

test "array basics" {
    const case =
        \\
        \\ [1, 2, 3]
        \\
    ;

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var meta: Meta = undefined;
    const result = try deserializeLeaky([]usize, arena, case, &meta, .{});

    try std.testing.expectEqualSlices(usize, &.{ 1, 2, 3 }, result);
}

test "array trailing comma" {
    const case =
        \\
        \\ [1, 2, 3, ]
        \\
    ;

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var meta: Meta = undefined;
    const result = try deserializeLeaky([]usize, arena, case, &meta, .{});

    try std.testing.expectEqualSlices(usize, &.{ 1, 2, 3 }, result);
}

test "comments are ignored" {
    const case =
        \\.foo = "bar",
        \\// This is false because I say so
        \\.bar = false,
    ;

    const Case = struct {
        foo: []const u8,
        bar: bool,
    };
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var meta: Meta = undefined;
    const c = try deserializeLeaky(Case, arena, case, &meta, .{});
    try std.testing.expectEqualStrings("bar", c.foo);
    try std.testing.expectEqual(false, c.bar);
}

test "optional - string" {
    const case =
        \\
        \\ "foo"
        \\
    ;

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var meta: Meta = undefined;
    const result = try deserializeLeaky(?[]const u8, arena, case, &meta, .{});
    try std.testing.expectEqualStrings("foo", result.?);
}

test "optional - null" {
    const case =
        \\
        \\ null
        \\
    ;

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var meta: Meta = undefined;
    const result = try deserializeLeaky(?[]const u8, arena, case, &meta, .{});
    try std.testing.expect(result == null);
}

test "unions" {
    const case =
        \\.dep1 = .remote(.{
        \\    .url = "https://github.com",
        \\    .hash = "123...",
        \\}),
        \\.dep2 =  .local(.{
        \\    .path = "../super"
        \\}),
    ;

    const Project = struct {
        dep1: Dependency,
        dep2: Dependency,
        pub const Dependency = union(enum) {
            remote: struct {
                url: []const u8,
                hash: []const u8,
            },
            local: struct {
                path: []const u8,
            },
        };
    };

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var meta: Meta = undefined;
    const c = try deserializeLeaky(Project, arena, case, &meta, .{});
    try std.testing.expect(c.dep1 == .remote);
    try std.testing.expectEqualStrings("https://github.com", c.dep1.remote.url);
    try std.testing.expectEqualStrings("123...", c.dep1.remote.hash);
    try std.testing.expect(c.dep2 == .local);
    try std.testing.expectEqualStrings("../super", c.dep2.local.path);
}

test "multiline string" {
    const case =
        \\.outer = .{
        \\  .str =
        \\    \\fst
        \\    \\snd
        \\  ,
        \\}
    ;

    const Case = struct {
        outer: struct {
            str: []const u8,
        },
    };

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var meta: Meta = undefined;
    const c = try deserializeLeaky(Case, arena, case, &meta, .{});
    try std.testing.expectEqualStrings("fst\nsnd", c.outer.str);
}

test "braceless struct - frontmatter" {
    const case =
        \\---
        \\.foo = "bar",
        \\.bar = false,
        \\---
    ;

    const Case = struct {
        foo: []const u8,
        bar: bool,
    };

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var meta: Meta = undefined;
    const opts: Options = .{ .delimiter = .{ .dashes = 3 } };
    _ = try deserializeLeaky(Case, arena, case, &meta, opts);

    const lines: u32 = @intCast(std.mem.count(u8, case, "\n"));
    try std.testing.expectEqual(lines, meta.doc.lines);
    try std.testing.expectEqual(case.len, meta.doc.end);
}

test "braceless struct no trailing comma - frontmatter" {
    const case =
        \\---
        \\.foo = "bar",
        \\.bar = false
        \\---
    ;

    const Case = struct {
        foo: []const u8,
        bar: bool,
    };

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var meta: Meta = undefined;
    const opts: Options = .{ .delimiter = .{ .dashes = 3 } };
    _ = try deserializeLeaky(Case, arena, case, &meta, opts);

    const lines: u32 = @intCast(std.mem.count(u8, case, "\n"));
    try std.testing.expectEqual(lines, meta.doc.lines);
    try std.testing.expectEqual(case.len, meta.doc.end);
}

test "struct - frontmatter" {
    const case =
        \\---
        \\.{
        \\    .foo = "Zig's New Relationship with LLVM",
        \\    .bar = false,
        \\}
        \\---
    ;

    const Case = struct {
        foo: []const u8,
        bar: bool,
    };

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var meta: Meta = undefined;
    const opts: Options = .{ .delimiter = .{ .dashes = 3 } };
    _ = try deserializeLeaky(Case, arena, case, &meta, opts);

    const lines: u32 = @intCast(std.mem.count(u8, case, "\n"));
    try std.testing.expectEqual(lines, meta.doc.lines);
    try std.testing.expectEqual(case.len, meta.doc.end);
}

test "struct - frontmatter plus markdown" {
    const case =
        \\---
        \\.{
        \\    .foo = "Zig's New Relationship with LLVM",
        \\    .bar = false,
        \\}
        \\---
        \\
        \\ bla bla bla
    ;

    const Case = struct {
        foo: []const u8,
        bar: bool,
    };

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var meta: Meta = undefined;
    const opts: Options = .{ .delimiter = .{ .dashes = 3 } };
    _ = try deserializeLeaky(Case, arena, case, &meta, opts);

    try std.testing.expectEqual(5, meta.doc.lines);
    try std.testing.expectEqual(77, meta.doc.end);
}

test "braceless struct no trailing comma - frontmatter + markdown" {
    const case =
        \\---
        \\.foo = "bar",
        \\.bar = false
        \\---
        \\
        \\aarst arst arst
        \\
        \\ arstarst
    ;

    const Case = struct {
        foo: []const u8,
        bar: bool,
    };

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var meta: Meta = undefined;
    const opts: Options = .{ .delimiter = .{ .dashes = 3 } };
    _ = try deserializeLeaky(Case, arena, case, &meta, opts);

    try std.testing.expectEqual(3, meta.doc.lines);
    try std.testing.expectEqual(34, meta.doc.end);
}

test "missing delimiter in markdown" {
    const case =
        \\---
        \\.foo = "bar",
        \\.bar = false
        \\
        \\aarst arst arst
        \\
        \\ arstarst
    ;

    const Case = struct {
        foo: []const u8,
        bar: bool,
    };

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var meta: Meta = undefined;
    const opts: Options = .{ .delimiter = .{ .dashes = 3 } };
    try std.testing.expectError(
        error.UnexpectedToken,
        deserializeLeaky(Case, arena, case, &meta, opts),
    );

    try std.testing.expectFmt(
        \\<stdin>:5:1 unexpected token
        \\|   aarst arst arst
        \\|   ^^^^^
        \\
        \\
    , "{f}", .{meta.reportErrorsFmt(arena, opts, null, case, error.UnexpectedToken)});
}

test "duplicate field + syntax error" {
    const case =
        \\---
        \\.foo = "bar",
        \\.foo = false
        \\
        \\aarst arst arst
        \\
        \\ arstarst
    ;

    const Case = struct {
        foo: []const u8,
        bar: bool,
    };

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var meta: Meta = undefined;
    const opts: Options = .{ .delimiter = .{ .dashes = 3 } };
    try std.testing.expectError(
        error.DuplicateField,
        deserializeLeaky(Case, arena, case, &meta, opts),
    );

    try std.testing.expectFmt(
        \\<stdin>:5:1 unexpected token
        \\|   aarst arst arst
        \\|   ^^^^^
        \\
        \\
    , "{f}", .{meta.reportErrorsFmt(arena, opts, null, case, error.DuplicateField)});
}

test "duplicate field in markdown" {
    const case =
        \\---
        \\.foo = "bar",
        \\.foo = false
        \\---
        \\aarst arst arst
        \\
        \\ arstarst
    ;

    const Case = struct {
        foo: []const u8,
        bar: bool,
    };

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var meta: Meta = undefined;
    const opts: Options = .{ .delimiter = .{ .dashes = 3 } };
    try std.testing.expectError(
        error.DuplicateField,
        deserializeLeaky(Case, arena, case, &meta, opts),
    );

    try std.testing.expectFmt(
        \\<stdin>:3:1 duplicate field 'foo'
        \\|   .foo = false
        \\|   ^^^^
        \\
    , "{f}", .{meta.reportErrorsFmt(arena, opts, null, case, error.DuplicateField)});
}

test "simple deserialization + deserialize" {
    const case =
        \\.foo = "bar",
        \\.bar = true,
    ;

    const Case = struct {
        foo: []const u8,
        bar: bool,
    };

    var meta: Meta = undefined;
    const opts: Options = .{};
    const result = try deserialize(Case, std.testing.allocator, case, &meta, opts);
    defer result.deinit();

    try std.testing.expectEqualStrings("bar", result.value.foo);
    try std.testing.expectEqual(true, result.value.bar);
}

test "numeric literals" {
    const case =
        \\.bin = 0b00_11_00_111,
        \\.oct = 0o0777,
        \\.hex = 0xffff24,
        \\.hex1 = 0x1,
        \\.float1 = 0.10214e+10,
        \\.float2 = 0.10214e-10,
        \\.float3 = 0.10214E10,
        \\.float4 = 0e10,
        \\.float5 = 10e10,
    ;

    const Case = struct {
        bin: u32,
        oct: u32,
        hex: u32,
        hex1: u32,
        float1: f32,
        float2: f32,
        float3: f32,
        float4: f32,
        float5: f32,
    };

    const opts: Options = .{};
    var meta: Meta = undefined;
    const result = deserialize(Case, std.testing.allocator, case, &meta, opts) catch |err| {
        std.debug.print("\n{f}\n\n", .{
            meta.reportErrorsFmt(std.testing.allocator, opts, null, case, err),
        });

        return err;
    };
    defer result.deinit();

    try std.testing.expectEqual(0b00_11_00_111, result.value.bin);
    try std.testing.expectEqual(0o0777, result.value.oct);
    try std.testing.expectEqual(0xffff24, result.value.hex);
    try std.testing.expectEqual(0x1, result.value.hex1);
    try std.testing.expectApproxEqRel(0.10214e+10, result.value.float1, 0.1);
    try std.testing.expectApproxEqRel(0.10214e-10, result.value.float2, 0.1);
    try std.testing.expectApproxEqRel(0.10214E10, result.value.float3, 0.1);
    try std.testing.expectApproxEqRel(0e10, result.value.float4, 0.1);
    try std.testing.expectApproxEqRel(10e10, result.value.float5, 0.1);
}

test "invalid escapes" {
    const case =
        \\.foo = "bar\z",
    ;

    const Case = struct {
        foo: []const u8,
    };

    var meta: Meta = undefined;
    const opts: Options = .{};

    try std.testing.expectError(
        error.InvalidEscapeSequence,
        deserialize(Case, std.testing.allocator, case, &meta, opts),
    );

    try std.testing.expectFmt(
        \\<stdin>:1:12 invalid escape sequence
        \\|   .foo = "bar\z",
        \\|              ^
        \\
        \\
    , "{f}", .{meta.reportErrorsFmt(
        std.testing.allocator,
        opts,
        null,
        case,
        error.InvalidEscapeSequence,
    )});
}
test "invalid escapes in dict key" {
    const case =
        \\{"foo\x0z": 1},
    ;

    const Case = struct {
        foo: []const u8,
    };

    var meta: Meta = undefined;
    const opts: Options = .{};

    try std.testing.expectError(
        error.InvalidEscapeSequence,
        deserialize(Case, std.testing.allocator, case, &meta, opts),
    );

    try std.testing.expectFmt(
        \\<stdin>:1:6 invalid escape sequence
        \\|   {"foo\x0z": 1},
        \\|        ^^^
        \\
        \\<stdin>:1:15 unexpected token
        \\|   {"foo\x0z": 1},
        \\|                 ^
        \\
        \\
    , "{f}", .{meta.reportErrorsFmt(
        std.testing.allocator,
        opts,
        null,
        case,
        error.InvalidEscapeSequence,
    )});
}

test "empty struct" {
    const Vector = struct { x: f32 = 1, z: ?f32 = null };
    const Action = union(enum) { move: Vector };
    const Case = struct {
        a: Vector = .{},
        b: Action = .{ .move = .{} },
        c: []const Vector = &.{},
        d: root.Dictionary(Vector) = .empty,
        e: root.Dictionary(Vector) = .empty,
        f: struct { required: ?u32 } = .{ .required = null },
    };

    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var meta: Meta = .init;
    const result = try deserializeLeaky(
        Case,
        arena,
        \\.a = .{},
        \\.b = .move(.{}),
        \\.c = [.{}, .{ .x = 2 }, .{}],
        \\.d = { "k": .{} },
        \\.e = .{},
    ,
        &meta,
        .{},
    );
    try std.testing.expectEqual(Vector{}, result.a);
    try std.testing.expectEqual(Vector{}, result.b.move);
    try std.testing.expectEqualSlices(Vector, &.{ .{}, .{ .x = 2 }, .{} }, result.c);
    try std.testing.expectEqual(Vector{}, result.d.fields.get("k").?);
    try std.testing.expectEqual(0, result.e.fields.count());
    _ = try deserializeLeaky(Vector, arena, ".{}", &meta, .{});
    _ = try deserializeLeaky(*root.Dynamic, arena, ".a = .{}", &meta, .{});

    const errors: []const struct { [:0]const u8, Error } = &.{
        .{ ".f = .{}", error.MissingField },
        .{ ".a = .{,}", error.UnexpectedToken },
        .{ ".a = .{", error.UnexpectedToken },
        .{ ".a = .{]", error.UnexpectedToken },
    };
    for (errors) |case| try std.testing.expectError(
        case[1],
        deserializeLeaky(Case, arena, case[0], &meta, .{}),
    );
}

test "escapes in dict key" {
    const Case = struct { a: u32, b: u32 };
    var meta: Meta = .init;
    try std.testing.expectEqual(Case{ .a = 1, .b = 2 }, try deserializeLeaky(
        Case,
        std.testing.allocator,
        \\{ "\x61": 1, "\u0062": 2 }
    ,
        &meta,
        .{},
    ));
    try std.testing.expectError(error.DuplicateField, deserializeLeaky(
        Case,
        std.testing.allocator,
        \\{ "a": 1, "\x61": 2 }
    ,
        &meta,
        .{},
    ));
}

test "missing commas" {
    const Struct = struct { a: u32, b: u32 };
    const Dictionary = root.Dictionary(u32);

    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const cases: []const struct { [:0]const u8, []const u8 } = &.{
        .{ ".a = 1 .b = 2", ".b" },
        .{ ".{ .a = 1 .b = 2 }", ".b" },
        .{ "{ \"a\": 1 \"b\": 2 }", "\"b\"" },
    };
    inline for (.{ Struct, Dictionary, root.Dynamic }) |T| for (cases) |case| {
        errdefer std.debug.print("{s} {s}\n", .{ @typeName(T), case[0] });
        var meta: Meta = .init;
        try std.testing.expectError(
            error.UnexpectedToken,
            deserializeLeaky(T, arena, case[0], &meta, .{}),
        );
        try std.testing.expectEqualStrings(case[1], meta.error_loc.slice(case[0]));
    };
}

test "missing comma in array" {
    const case = "[1, 2 3]";
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();

    var meta: Meta = .init;
    try std.testing.expectError(
        error.UnexpectedToken,
        deserializeLeaky([]const u32, arena_state.allocator(), case, &meta, .{}),
    );
    try std.testing.expectEqualStrings("3", meta.error_loc.slice(case));
}
