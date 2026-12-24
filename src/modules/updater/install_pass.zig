//! The order an update is installed in, checked by the compiler: the file
//! that runs next can only be replaced by one whose size and hash matched
//! the signed manifest. `updater_core.downloadInternal` walks it, and the
//! functions that replace the file ask for `State(.ready)`, which no other
//! path gives out.

const ziglaws = @import("ziglaws");

const Id = enum { receiving, verified, unpacking, ready, installed, refused };
const Spec = ziglaws.Spec(Id);

const spec: Spec = .{
    .name = "update install",
    .entry = .receiving,
    .states = &.{
        .{
            .id = .receiving,
            .steps = &.{
                .{ .name = "write temp file" },
                .{ .name = "check size", .failures = &.{.{ .to = .refused }} },
                .{ .name = "check hash", .failures = &.{.{ .to = .refused }} },
            },
            .edges = &.{.{ .to = .verified }},
        },
        .{ .id = .verified, .edges = &.{ .{ .to = .unpacking }, .{ .to = .ready } } },
        .{
            .id = .unpacking,
            .steps = &.{.{ .name = "expand", .failures = &.{.{ .to = .refused }} }},
            .edges = &.{.{ .to = .ready }},
        },
        .{ .id = .ready, .steps = &.{.{ .name = "replace target" }}, .edges = &.{.{ .to = .installed }} },
        .{ .id = .installed, .terminal = true },
        .{ .id = .refused, .terminal = true },
    },
    .laws = &.{
        .{ .name = "hash-before-replace", .check = hashBeforeReplace, .witness = acceptWrongSize },
        .{ .name = "hash-before-expand", .check = hashBeforeExpand, .witness = acceptWrongSize },
    },
    // The types say it all: the pass has no loops to count.
    .track = false,
};

fn hashBeforeReplace(comptime s: Spec) ?[]const u8 {
    return if (s.alwaysBefore("check hash", "replace target")) null else "an unverified file can replace the app";
}

/// Unpacking is where a hostile file could do most, so it's checked first.
fn hashBeforeExpand(comptime s: Spec) ?[]const u8 {
    return if (s.alwaysBefore("check hash", "expand")) null else "an unverified file can reach the unpacker";
}

/// A size that doesn't match is let through, before the hash is looked at.
fn acceptWrongSize(comptime s: Spec) Spec {
    var steps = s.states[0].steps[0..3].*;
    steps[1].failures = &.{.{ .to = .verified }};
    const changed_steps = steps;
    var states = s.states[0..6].*;
    states[0].steps = &changed_steps;
    const changed = states;
    var out = s;
    out.states = &changed;
    return out;
}

pub const Pass = ziglaws.Machine(spec);

// The compiler checks both laws whenever `Pass` is used; these are what
// LAWS.md points to.
test "hash-before-replace" {
    _ = Pass;
}

test "hash-before-expand" {
    _ = Pass;
}
