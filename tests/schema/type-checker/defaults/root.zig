const std = @import("std");
const ziggy = @import("ziggy");

const Size = enum { small, big };
const Kind = union(enum) { big, custom: union(enum) { max: ?u32 }, list: []const u32 };
var int: ziggy.Dynamic = .{ .integer = 42 };

pub const RootOk = struct {
    f_missing: u32 = 1,
    f_int: u8 = 16,
    // optional schema fields can be non-optional in Zig
    f_opt: u32 = 5,
    f_null: u32 = 0,
    f_float: f32 = 0.1,
    f_nan: f64 = std.math.nan(f64),
    f_bool: bool = true,
    f_bytes: []const u8 = "a\nA",
    f_enum: Kind = .big,
    f_size: Size = .small,
    f_union: Kind = .{ .custom = .{ .max = 3 } },
    f_any: ziggy.Dynamic = .{ .@"union" = .{ .tag = "foo", .value = &int } },
    f_big: u64 = std.math.maxInt(u64),
    f_list: []const u32 = &.{ 1, 2 },
    f_list_union: []const Kind = &.{ .big, .{ .custom = .{ .max = 3 } } },
    f_list_empty: []const []const u8 = &.{},
    f_list_nested: []const []const u32 = &.{ &.{1}, &.{ 2, 3 } },
    f_union_list: Kind = .{ .list = &.{ 1, 2 } },
    f_multiline: []const u8 = "a\nb",
};

pub const RootErr = struct {
    f_missing: u32,
    f_int: u32 = 10,
    f_opt: ?u32 = null,
    f_null: ?u32 = 1,
    f_float: f32 = 0.2,
    f_nan: f32 = 0,
    f_bool: bool = false,
    f_bytes: []const u8 = "a",
    f_enum: Kind = .{ .custom = .{ .max = 3 } },
    f_size: Size = .big,
    f_union: Kind = .{ .custom = .{ .max = null } },
    f_any: ziggy.Dynamic = .{ .integer = 42 },
    f_big: u64 = std.math.maxInt(u64),
    f_list: []const u32 = &.{ 1, 3 },
    f_list_union: []const Kind = &.{.big},
    f_list_empty: []const []const u8 = &.{"a"},
    f_list_nested: []const []const u32 = &.{ &.{1}, &.{2} },
    f_union_list: Kind = .{ .list = &.{} },
    f_multiline: []const u8 = "a",
};
