const ziggy = @import("ziggy");

pub const RootOk = struct {
    a: ?ziggy.ArrayList(bool) = null,
    b: ?ziggy.Dictionary(bool) = null,
    c: ?bool = null,
};

pub const RootOk1 = struct {
    a: ?ziggy.ArrayList(bool) = .empty,
    b: ?ziggy.Dictionary(bool) = .{ .container_kind = .dict },
    c: ?bool = true,
};

pub const RootErr = struct {
    a: []bool,
    b: ziggy.Dictionary(bool),
    c: bool,
};

pub const RootErr1 = struct {
    a: ziggy.ArrayList(bool),
    b: ziggy.Dictionary(bool),
    c: bool,
};
