const std = @import("std");
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;
const Writer = std.Io.Writer;
const Tokenizer = @import("Tokenizer.zig");
const Token = Tokenizer.Token;
const Serializer = @import("Serializer.zig");
const Deserializer = @import("Deserializer.zig");
const root = @import("root.zig");
const deserializeLeaky = root.deserializeLeaky;
const Options = root.Options;

/// A type capable of (de)serializing any Zig Document.
pub const Dynamic = union(enum) {
    /// Used to deserialize Ziggy dictionaries and structs, see `kv.container_kind`.
    kv: Dictionary(Dynamic),
    @"union": Union,
    @"enum": []const u8,
    array: []const Dynamic,
    bytes: []const u8,
    integer: i64,
    float: f64,
    bool: bool,
    null,

    pub const Union = struct {
        tag: []const u8,
        value: *Dynamic,
    };

    pub const ziggy_options: Options(Dynamic) = .{
        .serialize = serializeDynamic,
        .deserialize = deserializeDynamic,
        .roles = .any,
    };
};

fn serializeDynamic(
    s: *const Serializer,
    value: Dynamic,
    indent_level: usize,
    depth: usize,
) Writer.Error!void {
    const w = s.writer;
    switch (value) {
        inline .bool, .integer, .float => |b| try w.print("{}", .{b}),
        .null => try w.writeAll("null"),
        .bytes => |b| try w.print(
            "\"{f}\"",
            .{std.zig.fmtString(b)},
        ),
        .@"enum" => |tag| try w.print(
            ".{s}",
            .{tag},
        ),
        .@"union" => |un| {
            try w.print(".{s}(", .{un.tag});
            try @TypeOf(un.value.*).ziggy_options.serialize.?(
                s,
                un.value.*,
                indent_level,
                depth + 1,
            );
            try w.writeAll(")");
        },
        .kv => |kv| try Dictionary(Dynamic).ziggy_options.serialize.?(
            s,
            kv,
            indent_level,
            depth,
        ),
        .array => |array| {
            try w.writeAll("[");
            for (array, 0..) |e, idx| {
                try @TypeOf(e).ziggy_options.serialize.?(s, e, indent_level, depth + 1);
                if (idx < array.len - 1) {
                    try w.writeAll(", ");
                }
            }
            try w.writeAll("]");
        },
    }
}

fn deserializeDynamic(
    d: *const Deserializer,
    first: Token,
    top_lvl: bool,
) Deserializer.Error!Dynamic {
    switch (first.tag) {
        .null => return .null,
        .true => return .{ .bool = true },
        .false => return .{ .bool = false },
        .integer_bin, .integer_oct, .integer_hex, .integer_dec => return .{
            .integer = try d.deserializeOne(i64, first, false),
        },
        .float, .pos_inf, .neg_inf, .nan => return .{
            .float = try d.deserializeOne(f64, first, false),
        },
        .bytes_no_escapes, .bytes_escapes_or_invalid, .bytes_line => return .{
            .bytes = try d.deserializeOne([]const u8, first, false),
        },
        .union_case => return .{
            .@"union" = .{
                .tag = blk: {
                    const raw = first.loc.slice(d.src)[1..]; // skip '.'
                    break :blk raw[0 .. raw.len - 1]; // skip '('
                },
                .value = blk: {
                    const value = try d.deserializeOne(*Dynamic, try d.next(), false);
                    const close = try d.next();
                    switch (close.tag) {
                        .rp => break :blk value,
                        else => return d.unexpected(close),
                    }
                },
            },
        },
        .identifier => if (top_lvl and d.peek() != .eof)
            return .{
                .kv = try d.deserializeOne(Dictionary(Dynamic), first, top_lvl),
            }
        else
            return .{ .@"enum" = first.loc.slice(d.src)[1..] },
        .dotlb, .lb => return .{
            .kv = try d.deserializeOne(Dictionary(Dynamic), first, top_lvl),
        },
        .lsb => {
            return .{
                .array = try d.deserializeOne([]const Dynamic, first, false),
            };
        },
        else => return d.unexpected(first),
    }
}

pub fn Dictionary(comptime T: type) type {
    return struct {
        container_kind: enum { @"struct", dict },
        fields: std.StringArrayHashMapUnmanaged(T) = .empty,

        pub const empty: @This() = .{ .container_kind = .dict };
        pub const empty_struct: @This() = .{ .container_kind = .@"struct" };

        pub const Child = T;
        const Self = @This();
        pub const ziggy_options: Options(Self) = .{
            .serialize = serialize,
            .deserialize = deserialize,
            .roles = .{ .container = .{ .dict = Child } },
        };

        fn serialize(
            s: *const Serializer,
            value: Self,
            indent_level: usize,
            depth: usize,
        ) !void {
            const w = s.writer;
            const opts = s.opts;

            // only a map can have any key
            var kind = value.container_kind;
            for (value.fields.keys()) |key| if (!isFieldName(key)) {
                kind = .dict;
            };

            const item_count = value.fields.count();
            const omit_curlies = opts.omit_top_level_curlies and depth == 0 and
                kind == .@"struct" and item_count > 0;
            const indent = if (omit_curlies) indent_level else indent_level + 1;

            switch (kind) {
                .@"struct" => if (!omit_curlies) try w.writeAll(".{"),
                .dict => try w.writeAll("{"),
            }
            if (!omit_curlies) try s.indent(indent);

            var idx: usize = 1;
            var fields_it = value.fields.iterator();
            switch (kind) {
                .@"struct" => {
                    while (fields_it.next()) |entry| : (idx += 1) {
                        if (opts.whitespace == .minified) {
                            try w.print(".{s}=", .{entry.key_ptr.*});
                        } else {
                            try w.print(".{s} = ", .{entry.key_ptr.*});
                        }
                        try s.serializeOne(entry.value_ptr.*, indent, depth + 1);

                        if (idx < item_count) {
                            try w.writeAll(",");
                            try s.indent(indent);
                        }
                    }
                },
                .dict => {
                    while (fields_it.next()) |entry| : (idx += 1) {
                        if (opts.whitespace == .minified) {
                            try w.print("\"{f}\":", .{std.zig.fmtString(entry.key_ptr.*)});
                        } else {
                            try w.print("\"{f}\": ", .{std.zig.fmtString(entry.key_ptr.*)});
                        }
                        try s.serializeOne(entry.value_ptr.*, indent, depth + 1);
                        if (idx < item_count) {
                            try w.writeAll(",");
                            try s.indent(indent);
                        }
                    }
                },
            }
            if (!omit_curlies) {
                if (item_count > 0 and opts.whitespace != .minified) try w.writeAll(",");
                try s.indent(indent_level);
                try w.writeAll("}");
            }
        }

        fn deserialize(
            d: *const Deserializer,
            first: Token,
            top_lvl: bool,
        ) Deserializer.Error!Self {
            var result: Self = .empty_struct;
            var field_token = if (top_lvl and first.tag == .identifier)
                first
            else switch (first.tag) {
                .eod, .eof => {
                    d.meta.doc = .{ .lines = d.tokenizer.lines, .end = first.loc.end };
                    return if (top_lvl) result else d.unexpected(first);
                },
                .lb => return deserializeDict(d, first),
                .dotlb => try d.next(),
                else => return d.unexpected(first),
            };

            while (true) {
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
                        return result;
                    },
                    else => return d.unexpected(field_token),
                }
                const name = field_token.loc.slice(d.src)[1..]; // skip '.'

                const eql = try d.next();
                if (eql.tag != .eql) return d.unexpected(eql);

                const gop = try result.fields.getOrPut(d.gpa, name);
                if (gop.found_existing) return d.duplicateField(field_token);
                gop.value_ptr.* = try d.deserializeOne(T, try d.next(), false);
                const has_comma = d.peek() == .comma;
                if (has_comma) _ = try d.next();
                field_token = try d.next();
                if (!has_comma and field_token.tag == .identifier) {
                    return d.unexpected(field_token);
                }
                continue;
            }
            comptime unreachable;
        }

        fn deserializeDict(
            d: *const Deserializer,
            first: Token,
        ) Deserializer.Error!Self {
            assert(first.tag == .lb);
            var result: Self = .{ .container_kind = .dict };
            var field_token = try d.next();
            while (true) {
                switch (field_token.tag) {
                    .bytes_no_escapes, .bytes_escapes_or_invalid => {},
                    .rb => return result,
                    else => return d.unexpected(field_token),
                }

                const name = try d.deserializeOne([]const u8, field_token, false);

                const colon = try d.next();
                if (colon.tag != .colon) return d.unexpected(colon);

                const gop = try result.fields.getOrPut(d.gpa, name);
                if (gop.found_existing) return d.duplicateField(field_token);
                gop.value_ptr.* = try d.deserializeOne(T, try d.next(), false);
                const has_comma = d.peek() == .comma;
                if (has_comma) _ = try d.next();
                field_token = try d.next();
                if (!has_comma and field_token.tag != .rb) {
                    return d.unexpected(field_token);
                }
                continue;
            }
            comptime unreachable;
        }
    };
}

/// True if the tokenizer reads '.' followed by `key` as an identifier.
fn isFieldName(key: []const u8) bool {
    if (key.len == 0 or std.ascii.isDigit(key[0])) return false;
    for (key) |c| if (!std.ascii.isAlphanumeric(c) and c != '_') return false;
    return true;
}

pub fn ArrayList(T: type) type {
    return struct {
        list: std.ArrayList(T),

        const Self = @This();
        pub const empty: Self = .{ .list = .empty };
        pub const Child = T;
        pub const ziggy_options: root.Options(Self) = .{
            .roles = .{ .container = .{ .slice = Child } },

            .serialize = struct {
                fn serialize(
                    s: *const Serializer,
                    value: Self,
                    indent_level: usize,
                    depth: usize,
                ) std.Io.Writer.Error!void {
                    try s.serializeOne(value.list.items, indent_level, depth);
                }
            }.serialize,

            .deserialize = struct {
                fn deserialize(
                    d: *const Deserializer,
                    first: Tokenizer.Token,
                    top_lvl: bool,
                ) Deserializer.Error!Self {
                    const items = try d.deserializeOne([]Child, first, top_lvl);
                    return .{ .list = .fromOwnedSlice(items) };
                }
            }.deserialize,
        };
    };
}

test "basics" {
    const case =
        \\.foo = 1,
        \\.bar = 2,
    ;

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var meta: Deserializer.Meta = .init;
    var result = try deserializeLeaky(Dictionary(usize), arena, case, &meta, .{});
    try std.testing.expectEqual(1, result.fields.get("foo"));
    try std.testing.expectEqual(2, result.fields.get("bar"));
}

test "basics 2" {
    const case =
        \\{
        \\   "foo": "bar",
        \\   "bar": "baz",
        \\}
    ;

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var meta: Deserializer.Meta = .init;
    var result = try deserializeLeaky(Dictionary([]const u8), arena, case, &meta, .{});
    try std.testing.expectEqualStrings("bar", result.fields.get("foo").?);
    try std.testing.expectEqualStrings("baz", result.fields.get("bar").?);
}

test "map + union" {
    const case =
        \\.name = "zine",
        \\.dependencies = {
        \\    "gfm":  .remote(.{
        \\        .url = "https://github.com",
        \\        .hash = "123...",
        \\    }),
        \\    "super":  .local(.{
        \\        .path = "../super"
        \\    }),
        \\},
    ;

    const Project = struct {
        name: []const u8,
        dependencies: Dictionary(Dependency),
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

    var meta: Deserializer.Meta = .init;
    var result = try deserializeLeaky(Project, arena, case, &meta, .{});

    const gfm = result.dependencies.fields.get("gfm") orelse return error.Missing;
    try std.testing.expect(gfm == .remote);
    try std.testing.expectEqualStrings("https://github.com", gfm.remote.url);
    try std.testing.expectEqualStrings("123...", gfm.remote.hash);
    const super = result.dependencies.fields.get("super") orelse return error.Missing;
    try std.testing.expect(super == .local);
    try std.testing.expectEqualStrings("../super", super.local.path);
}

test "map + union stringify" {
    const case =
        \\.name = "zine",
        \\.dependencies = {
        \\    "gfm": .remote(.{
        \\        .url = "https://github.com",
        \\        .hash = "123...",
        \\    }),
        \\    "super": .local(.{
        \\        .path = "../super",
        \\    }),
        \\},
    ;

    const Project = struct {
        name: []const u8,
        dependencies: Dictionary(Dependency),
        pub const Dependency = union(enum) {
            remote: struct {
                url: []const u8,
                hash: []const u8,

                const Self = @This();
                pub const ziggy_options: root.Options(Self) = .{
                    .serialize = struct {
                        pub fn serialize(
                            s: *const Serializer,
                            value: Self,
                            indent_level: usize,
                            depth: usize,
                        ) !void {
                            const w = s.writer;
                            const opts = s.opts;

                            const omit_curlies = opts.omit_top_level_curlies and depth == 0;
                            const indent = if (omit_curlies) indent_level else indent_level + 1;
                            if (!omit_curlies) {
                                try w.writeAll(".{");
                                try s.indent(indent);
                            }
                            if (opts.whitespace == .minified) {
                                try w.writeAll(".url=");
                            } else {
                                try w.writeAll(".url = ");
                            }
                            try s.serializeOne(value.url, indent, depth + 1);
                            if (opts.whitespace == .minified) {
                                try w.writeAll(",");
                            } else {
                                try w.writeAll(",");
                                try s.indent(indent);
                            }
                            if (opts.whitespace == .minified) {
                                try w.writeAll(".hash=");
                            } else {
                                try w.writeAll(".hash = ");
                            }
                            try s.serializeOne(value.hash, indent, depth + 1);
                            if (!omit_curlies) {
                                if (opts.whitespace != .minified) try w.writeAll(",");
                                try s.indent(indent_level);
                                try w.writeAll("}");
                            }
                        }
                    }.serialize,
                };
            },
            local: struct {
                path: []const u8,
            },
        };
    };

    var deps: Dictionary(Project.Dependency) = .{ .container_kind = .dict };
    defer deps.fields.deinit(std.testing.allocator);
    try deps.fields.put(
        std.testing.allocator,
        "gfm",
        .{
            .remote = .{
                .url = "https://github.com",
                .hash = "123...",
            },
        },
    );
    try deps.fields.put(
        std.testing.allocator,
        "super",
        .{
            .local = .{
                .path = "../super",
            },
        },
    );
    const proj: Project = .{
        .name = "zine",
        .dependencies = deps,
    };
    var out: Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();

    try Serializer.serialize(proj, .{ .whitespace = .space_4 }, &out.writer);
    try std.testing.expectEqualStrings(case, out.written());
}

test "arraylist basics" {
    const case =
        \\.foo = [1,2,3],
        \\.bar = [4,5,6],
        \\.baz = "banana",
    ;
    const T = struct {
        foo: []const u16,
        bar: ArrayList(u32),
        baz: ArrayList(u8),
    };

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var meta: Deserializer.Meta = .init;
    const result = try deserializeLeaky(T, arena, case, &meta, .{});
    try std.testing.expectEqualSlices(u16, &.{ 1, 2, 3 }, result.foo);
    try std.testing.expectEqualSlices(u32, &.{ 4, 5, 6 }, result.bar.list.items);
    try std.testing.expectEqualStrings("banana", result.baz.list.items);
}

test "roundtrip dynamic" {
    const case =
        \\{
        \\    "foo": [1, 2, 3],
        \\    "bar": [4, 5, 6],
        \\    "baz": "banana",
        \\}
    ;

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var meta: Deserializer.Meta = .init;
    const result = try deserializeLeaky(Dynamic, arena, case, &meta, .{});

    var aw: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer aw.deinit();

    try root.serialize(result, .{}, &aw.writer);

    try std.testing.expectEqualStrings(case, aw.written());
}

test "escapes in keys" {
    const case =
        \\{
        \\    "a\"b": 1,
        \\    "c\\d\n\x01": 2,
        \\    "é": 3,
        \\}
    ;

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var meta: Deserializer.Meta = .init;
    const result = try deserializeLeaky(Dictionary(u32), arena, case, &meta, .{});
    try std.testing.expectEqual(1, result.fields.get("a\"b"));
    try std.testing.expectEqual(2, result.fields.get("c\\d\n\x01"));
    try std.testing.expectEqual(3, result.fields.get("é"));

    var aw: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer aw.deinit();
    try root.serialize(result, .{}, &aw.writer);
    try std.testing.expectEqualStrings(case, aw.written());

    try std.testing.expectError(
        error.DuplicateField,
        deserializeLeaky(Dictionary(u32), arena, "{ \"a\": 1, \"\\u0061\": 2 }", &meta, .{}),
    );
}

test "structs stay structs" {
    const cases: []const []const u8 = &.{
        ".a=.{.b=1,.c={\"d\":.{}}}",
        "{\"a\":.{.b=1},\"c\":{}}",
        "[.{.a=1}, {\"a\":1}]",
        ".a(.{.b=1})",
        ".{}",
        "{}",
    };

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    for (cases) |case| {
        const src = try arena.dupeSentinel(u8, case, 0);
        var meta: Deserializer.Meta = .init;
        const value = try deserializeLeaky(Dynamic, arena, src, &meta, .{});

        var aw: std.Io.Writer.Allocating = .init(arena);
        try root.serialize(value, .{ .whitespace = .minified }, &aw.writer);
        try std.testing.expectEqualStrings(case, aw.written());
    }

    // a key that can't be a field name needs a map
    var dict: Dictionary(u32) = .empty_struct;
    try dict.fields.put(arena, "a b", 1);
    var aw: std.Io.Writer.Allocating = .init(arena);
    try root.serialize(dict, .{ .whitespace = .minified }, &aw.writer);
    try std.testing.expectEqualStrings("{\"a b\":1}", aw.written());
}
