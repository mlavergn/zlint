//! ## What This Rule Does
//! Disallows `for` loops whose bodies are not wrapped in braces.
//!
//! When a loop and its body share a line, it is easy to miss that the body is
//! repeated, and adding a second statement to it rewrites the entire line in
//! diffs. Moving a body to its own line is not enough.
//!
//! The `else` of a loop must also be wrapped in braces, unless the loop's result
//! is used. `else if` and `else switch` do not need extra braces.
//!
//! The auto-fix for this rule only adds the missing braces. Run `zig fmt`
//! afterwards to move each body onto its own line.
//!
//! ## Examples
//!
//! Examples of **incorrect** code for this rule:
//! ```zig
//! fn foo(items: []Item) void {
//!     for (0..rounds) |_| file.write(mod.Preferences{ .library_directory = "/x" }, .refuse) catch return;
//!
//!     for (items) |item|
//!         item.deinit();
//!
//!     inline for (fields) |field| visit(field);
//!
//!     for (items) |item| if (item.ready) {
//!         item.run();
//!     };
//! }
//! ```
//!
//! Examples of **correct** code for this rule:
//! ```zig
//! fn foo(items: []Item) void {
//!     for (0..rounds) |_| {
//!         file.write(mod.Preferences{ .library_directory = "/x" }, .refuse) catch return;
//!     }
//!
//!     // `else` may be a plain value when the loop's result is used
//!     const found = for (items) |item| {
//!         if (item.ready) {
//!             break item;
//!         }
//!     } else null;
//! }
//! ```

const std = @import("std");
const ast_utils = @import("../ast_utils.zig");
const braces = @import("../braces.zig");
const _rule = @import("../rule.zig");

const Semantic = @import("../../Semantic.zig");
const Ast = Semantic.Ast;
const Node = Ast.Node;

const LinterContext = @import("../lint_context.zig");
const Rule = _rule.Rule;
const NodeWrapper = _rule.NodeWrapper;
const Fix = @import("../fix.zig").Fix;

const Error = @import("../../Error.zig");

// Rule metadata
const MultilineFor = @This();
pub const meta: Rule.Meta = .{
    .name = "multiline-for",
    .category = .style,
    .default = .off,
    .fix = Fix.Meta.safe_fix,
};

fn multilineForDiagnostic(ctx: *LinterContext, node: Node.Index, for_node: *const Ast.full.For, bodies: braces.BareBodies) Error {
    const then_body = bodies.then_body orelse {
        return braces.missingBracesDiagnostic(ctx, "Body of `else` must be wrapped in braces.", for_node.else_token.?, bodies.else_body.?);
    };
    // includes `inline` and labels
    const first = ctx.ast().firstToken(node);
    const else_body = bodies.else_body orelse {
        return braces.missingBracesDiagnostic(ctx, "Body of `for` loop must be wrapped in braces.", first, then_body);
    };
    return braces.missingBracesDiagnostic(ctx, "Bodies of `for` and `else` must be wrapped in braces.", first, else_body);
}

pub fn runOnNode(_: *const MultilineFor, wrapper: NodeWrapper, ctx: *LinterContext) void {
    switch (wrapper.node.tag) {
        .for_simple, .@"for" => {},
        else => return,
    }

    const ast = ctx.ast();
    const for_node = ast.fullFor(wrapper.idx) orelse unreachable;

    var bodies: braces.BareBodies = .{};
    if (!ast_utils.isBlock(ast, for_node.ast.then_expr)) {
        bodies.then_body = for_node.ast.then_expr;
    }
    if (for_node.ast.else_expr.unwrap()) |else_expr| {
        switch (ast.nodeTag(else_expr)) {
            .if_simple, .@"if", .@"switch", .switch_comma => {},
            else => if (!ast_utils.isBlock(ast, else_expr)) {
                bodies.else_body = else_expr;
            },
        }
    }
    if (bodies.then_body == null and bodies.else_body == null) return;

    switch (braces.Position.of(ctx, wrapper.idx)) {
        .statement => bodies.ends_statement = true,
        .discarded => {},
        // `else` is the loop's result. The loop's body never is.
        .whole_value, .else_if, .nested => {
            bodies.else_body = null;
            if (bodies.then_body == null) return;
        },
    }
    ctx.reportWithFix(bodies, multilineForDiagnostic(ctx, wrapper.idx, &for_node, bodies), &braces.addBraces);
}

// Used by the Linter to register the rule so it can be run.
pub fn rule(self: *MultilineFor) Rule {
    return Rule.init(self);
}

const RuleTester = @import("../tester.zig");
test MultilineFor {
    const t = std.testing;

    var multiline_for = MultilineFor{};
    var runner = RuleTester.init(t.allocator, multiline_for.rule());
    defer runner.deinit();

    const pass = &[_][:0]const u8{
        \\fn foo() void {
        \\    for (0..rounds) |_| {
        \\        file.write(mod.Preferences{ .library_directory = "/x" }, .refuse) catch return;
        \\    }
        \\}
        ,
        "fn foo(xs: []const u32) void { for (xs) |x| { bar(x); } }",
        "fn foo(xs: []const u32) void { for (xs) |_| {} }",
        "fn foo(xs: []const u32) void { for (xs, 0..) |x, i| { bar(x, i); } else { baz(); } }",
        "fn foo(xs: []const u32) void { inline for (xs) |x| { bar(x); } }",
        "fn foo(xs: []const u32) void { outer: for (xs) |_| { break :outer; } }",
        "fn foo(xs: []const u32) void { for (xs) |_| blk: { break :blk; } }",
        "fn foo(xs: []const u32) void { defer for (xs) |x| { bar(x); }; }",
        // `else if` and `else switch`
        "fn foo(xs: []const u32, a: bool) void { for (xs) |x| { bar(x); } else if (a) { baz(); } }",
        \\fn foo(xs: []const u32, a: u32) void {
        \\    for (xs) |x| {
        \\        bar(x);
        \\    } else switch (a) {
        \\        else => {},
        \\    }
        \\}
        ,
        // `else` is a value
        \\fn foo(items: []const Item) void {
        \\    const found = for (items) |item| {
        \\        if (item.ready) {
        \\            break item;
        \\        }
        \\    } else null;
        \\    _ = found;
        \\}
        ,
        "fn foo(xs: []const u32) ?u32 { return for (xs) |x| { break x; } else null; }",
        "fn foo(xs: []const u32) u32 { return bar(for (xs) |x| { break x; } else 1); }",
        "fn foo(xs: []const u32, a: bool) u32 { return if (a) 1 else for (xs) |x| { break x; } else 2; }",
        // other loops and statements
        "fn foo() void { while (true) bar(); }",
        "fn foo(a: bool) void { if (a) bar(); }",
    };

    const fail = &[_][:0]const u8{
        \\fn foo() void {
        \\    for (0..rounds) |_| file.write(mod.Preferences{ .library_directory = "/x" }, .refuse) catch return;
        \\}
        ,
        // on separate lines, but no braces
        \\fn foo(items: []Item) void {
        \\    for (items) |item|
        \\        item.deinit();
        \\}
        ,
        "fn foo(xs: []const u32, ys: []u32) void { for (xs, ys) |x, *y| y.* = x; }",
        "fn foo(xs: []const u32) void { inline for (xs) |x| bar(x); }",
        "fn foo(xs: []const u32) void { outer: for (xs) |_| break :outer; }",
        // control flow as a body
        \\fn foo(items: []Item) void {
        \\    for (items) |item| if (item.ready) {
        \\        item.run();
        \\    };
        \\}
        ,
        \\fn foo(xs: []const u32) void {
        \\    for (xs) |x| switch (x) {
        \\        else => {},
        \\    };
        \\}
        ,
        // both loops are reported
        "fn foo(xs: []const u32) void { for (xs) |x| for (xs) |y| bar(x, y); }",
        // else
        "fn foo(xs: []const u32) void { for (xs) |x| bar(x) else baz(); }",
        "fn foo(xs: []const u32) void { for (xs) |x| { bar(x); } else baz(); }",
        "fn foo(xs: []const u32) void { for (xs) |x| bar(x) else { baz(); } }",
        "fn foo(xs: []const u32) void { defer for (xs) |x| { bar(x); } else baz(); }",
        // only the body is reported when `else` is a value
        "fn foo(xs: []const u32) ?u32 { return for (xs) |x| break x else null; }",
        // not in a block
        \\fn foo(xs: []const u32, a: u32) void {
        \\    switch (a) {
        \\        0 => for (xs) |x| bar(x),
        \\        else => {},
        \\    }
        \\}
        ,
        "fn foo(xs: []const u32) void { while (true) for (xs) |x| bar(x); }",
        "test { for (0..2) |i| try bar(i); }",
    };

    const fix = &[_]RuleTester.FixCase{
        .{
            .src =
            \\fn foo() void {
            \\    for (0..rounds) |_| file.write(mod.Preferences{ .library_directory = "/x" }, .refuse) catch return;
            \\}
            ,
            .expected =
            \\fn foo() void {
            \\    for (0..rounds) |_| { file.write(mod.Preferences{ .library_directory = "/x" }, .refuse) catch return; }
            \\}
            ,
        },
        .{
            .src = "fn foo(xs: []const u32) void { for (xs) |x| bar(x) else baz(); }",
            .expected = "fn foo(xs: []const u32) void { for (xs) |x| { bar(x); } else { baz(); } }",
        },
        .{
            .src = "fn foo(xs: []const u32) void { for (xs) |x| { bar(x); } else baz(); }",
            .expected = "fn foo(xs: []const u32) void { for (xs) |x| { bar(x); } else { baz(); } }",
        },
        .{
            .src = "fn foo(xs: []const u32) void { inline for (xs, 0..) |x, i| bar(x, i); }",
            .expected = "fn foo(xs: []const u32) void { inline for (xs, 0..) |x, i| { bar(x, i); } }",
        },
        // `else` is a value, so it is left alone
        .{
            .src = "fn foo(xs: []const u32) ?u32 { return for (xs) |x| break x else null; }",
            .expected = "fn foo(xs: []const u32) ?u32 { return for (xs) |x| { break x; } else null; }",
        },
        // semicolons that do not belong to the loop are kept
        .{
            .src = "fn foo(xs: []const u32) void { defer for (xs) |x| bar(x); }",
            .expected = "fn foo(xs: []const u32) void { defer for (xs) |x| { bar(x); }; }",
        },
        .{
            .src = "fn foo(xs: []const u32) void { while (true) for (xs) |x| bar(x); }",
            .expected = "fn foo(xs: []const u32) void { while (true) for (xs) |x| { bar(x); }; }",
        },
        .{
            .src = "fn foo(xs: []const u32, a: u32) void { switch (a) { 0 => for (xs) |x| bar(x), else => {} } }",
            .expected = "fn foo(xs: []const u32, a: u32) void { switch (a) { 0 => for (xs) |x| { bar(x); }, else => {} } }",
        },
        // statement in the `else` of another statement
        .{
            .src = "fn foo(xs: []const u32, a: bool) void { if (a) {} else for (xs) |x| bar(x); }",
            .expected = "fn foo(xs: []const u32, a: bool) void { if (a) {} else for (xs) |x| { bar(x); } }",
        },
        // bodies that must not be followed by a semicolon
        .{
            .src = "fn foo(xs: []const u32) void { for (xs) |x| if (x == 1) { bar(); }; }",
            .expected = "fn foo(xs: []const u32) void { for (xs) |x| { if (x == 1) { bar(); } } }",
        },
        .{
            .src = "fn foo(xs: []const u32) void { for (xs) |x| switch (x) { else => {} }; }",
            .expected = "fn foo(xs: []const u32) void { for (xs) |x| { switch (x) { else => {} } } }",
        },
        // comments are preserved
        .{
            .src =
            \\fn foo(xs: []const u32) void {
            \\    for (xs) |x| // one
            \\        bar(x) // two
            \\    ; // three
            \\}
            ,
            .expected =
            \\fn foo(xs: []const u32) void {
            \\    for (xs) |x| // one
            \\        { bar(x); } // two
            \\     // three
            \\}
            ,
        },
        // would be a syntax error if the body were a statement
        .{
            .src = "fn foo(xs: []const u32) void { for (xs) |x| switch (x) { else => c }.bar(); }",
            .expected = "fn foo(xs: []const u32) void { for (xs) |x| switch (x) { else => c }.bar(); }",
            .fails_lint = true,
        },
    };

    try runner
        .withPass(pass)
        .withFail(fail)
        .withFix(fix)
        .run();
}
