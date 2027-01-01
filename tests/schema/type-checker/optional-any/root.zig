const ziggy = @import("ziggy");

pub const RootOk = struct {
    a: ?ziggy.Dynamic = null,
    b: ziggy.Dynamic,
    c: []const ?ziggy.Dynamic = &.{},
};

pub const RootOk1 = struct {
    a: ziggy.Dynamic = .null,
    b: ziggy.Dynamic,
    c: []const ziggy.Dynamic = &.{},
};

pub const RootErrMissing = struct {
    a: ?ziggy.Dynamic,
    b: ziggy.Dynamic,
    c: []const ziggy.Dynamic = &.{},
};

pub const RootErrType = struct {
    a: ?u32 = null,
    b: ?ziggy.Dynamic,
    c: []const ?bool = &.{},
};
