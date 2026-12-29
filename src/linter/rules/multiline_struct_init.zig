//! ## What This Rule Does
//! Requires struct initializers with many fields to be written with one field
//! per line.
//!
//! Long single-line initializers are hard to scan, and adding, removing, or
//! changing a field rewrites the entire line in diffs.
//!
//! This rule reports initializers that have more than `max_fields` fields and no
//! trailing comma. `zig fmt` uses the trailing comma to choose a layout: with
//! one, each field is placed on its own line; without one, `zig fmt` joins
//! all fields onto a single line, even if they were written on separate lines
//! (unless there are comments between them).
//!
//! The auto-fix for this rule only inserts the missing comma. Run `zig fmt`
//! afterwards to move each field onto its own line.
//!
//! ### Options
//! `max_fields` is the largest number of fields an initializer may have before a
//! trailing comma is required. It defaults to `3`.
//!
//! ```json
//! {
//!   "rules": {
//!     "multiline-struct-init": ["warn", { "max_fields": 3 }]
//!   }
//! }
//! ```
//!
//! ## Examples
//!
//! Examples of **incorrect** code for this rule:
//! ```zig
//! const a: Rect = .{ .x = 0, .y = 0, .width = 10, .height = 20 };
//!
//! // `zig fmt` will collapse this into a single line
//! const b: Rect = .{
//!     .x = 0,
//!     .y = 0,
//!     .width = 10,
//!     .height = 20
//! };
//! ```
//!
//! Examples of **correct** code for this rule:
//! ```zig
//! const a: Rect = .{
//!     .x = 0,
//!     .y = 0,
//!     .width = 10,
//!     .height = 20,
//! };
//!
//! // does not have more than `max_fields` fields
//! const b: Point = .{ .x = 0, .y = 0 };
//! ```

const std = @import("std");
const util = @import("util");
const _rule = @import("../rule.zig");
const _span = @import("../../span.zig");

const Semantic = @import("../../Semantic.zig");
const Ast = Semantic.Ast;
const Node = Ast.Node;

const LinterContext = @import("../lint_context.zig");
const Rule = _rule.Rule;
const NodeWrapper = _rule.NodeWrapper;
const Fix = @import("../fix.zig").Fix;
const Span = _span.Span;

const Error = @import("../../Error.zig");
const Cow = util.Cow(false);

/// Initializers with more fields than this must have a trailing comma.
max_fields: u32 = 3,

// Rule metadata
const MultilineStructInit = @This();
pub const meta: Rule.Meta = .{
    .name = "multiline-struct-init",
    .category = .style,
    .default = .off,
    .fix = Fix.Meta.safe_fix,
};

fn multilineStructInitDiagnostic(ctx: *LinterContext, node: Node.Index, num_fields: usize) Error {
    var e = ctx.diagnosticf(
        "Struct initializer with {d} fields should have one field per line.",
        .{num_fields},
        .{ctx.spanN(node)},
    );
    e.help = Cow.static("Add a trailing comma after the last field, then run `zig fmt`.");
    return e;
}

pub fn runOnNode(self: *const MultilineStructInit, wrapper: NodeWrapper, ctx: *LinterContext) void {
    switch (wrapper.node.tag) {
        // `_comma` variants already have a trailing comma
        .struct_init,
        .struct_init_dot,
        .struct_init_dot_two,
        .struct_init_one,
        => {},
        else => return,
    }

    var buf: [2]Node.Index = undefined;
    const struct_init = ctx.ast().fullStructInit(&buf, wrapper.idx) orelse unreachable;
    const num_fields = struct_init.ast.fields.len;
    // `.{}` has nowhere to put a comma
    if (num_fields == 0 or num_fields <= self.max_fields) return;

    ctx.reportWithFix(
        wrapper.idx,
        multilineStructInitDiagnostic(ctx, wrapper.idx, num_fields),
        &insertTrailingComma,
    );
}

fn insertTrailingComma(node: Node.Index, builder: Fix.Builder) !Fix {
    const ast = builder.ctx.ast();
    const rbrace = ast.lastToken(node);
    const last = rbrace - 1;
    // Multiline string literals extend to the end of the line, so a comma placed
    // directly after one would become part of the string.
    const offset = if (ast.tokenTag(last) == .multiline_string_literal_line)
        builder.spanCovering(.token, rbrace).start
    else
        builder.spanCovering(.token, last).end;

    return builder.replace(Span.sized(offset, 0), Cow.static(","));
}

// Used by the Linter to register the rule so it can be run.
pub fn rule(self: *MultilineStructInit) Rule {
    return Rule.init(self);
}

const RuleTester = @import("../tester.zig");
test MultilineStructInit {
    const t = std.testing;

    var multiline_struct_init = MultilineStructInit{};
    var runner = RuleTester.init(t.allocator, multiline_struct_init.rule());
    defer runner.deinit();

    const pass = &[_][:0]const u8{
        // at or below the limit
        "const x: Foo = .{};",
        "const x = Foo{};",
        "const x: Foo = .{ .a = 1 };",
        "const x = Foo{ .a = 1 };",
        "const x: Foo = .{ .a = 1, .b = 2 };",
        "const x: Foo = .{ .a = 1, .b = 2, .c = 3 };",
        "const x = Foo{ .a = 1, .b = 2, .c = 3 };",
        // trailing comma
        \\const x: Foo = .{
        \\    .a = 1,
        \\    .b = 2,
        \\    .c = 3,
        \\    .d = 4,
        \\};
        ,
        \\const x = Foo{
        \\    .a = 1,
        \\    .b = 2,
        \\    .c = 3,
        \\    .d = 4,
        \\};
        ,
        // nested fields do not count towards the parent's total
        "const x: Foo = .{ .a = .{ .b = 1, .c = 2 }, .d = .{ .e = 3, .f = 4 } };",
        // not struct initializers
        "const x = .{ 1, 2, 3, 4, 5 };",
        "const x = [_]u32{ 1, 2, 3, 4, 5 };",
        "const Foo = struct { a: u32, b: u32, c: u32, d: u32 };",
        "const x = foo(1, 2, 3, 4, 5);",
    };

    const fail = &[_][:0]const u8{
        \\fn parse(allocator: Allocator) !Frame {
        \\    return .{ .avcc = try out.toOwnedSlice(allocator), .sps = found.sps, .pps = found.pps, .keyframe = keyframe };
        \\}
        ,
        "const x = Foo{ .a = 1, .b = 2, .c = 3, .d = 4 };",
        // spans several lines, but zig fmt will collapse it
        \\const x: Foo = .{
        \\    .a = 1,
        \\    .b = 2,
        \\    .c = 3,
        \\    .d = 4
        \\};
        ,
        // only the inner initializer is a violation
        \\const x: Foo = .{
        \\    .inner = .{ .a = 1, .b = 2, .c = 3, .d = 4 },
        \\};
    };

    const fix = &[_]RuleTester.FixCase{
        .{
            .src = "const x: Foo = .{ .a = 1, .b = 2, .c = 3, .d = 4 };",
            .expected = "const x: Foo = .{ .a = 1, .b = 2, .c = 3, .d = 4, };",
        },
        .{
            .src = "const x = Foo{ .a = 1, .b = 2, .c = 3, .d = bar() };",
            .expected = "const x = Foo{ .a = 1, .b = 2, .c = 3, .d = bar(), };",
        },
        // nested violations are fixed in a single pass
        .{
            .src = "const x: Foo = .{ .a = 1, .b = 2, .c = 3, .d = .{ .a = 1, .b = 2, .c = 3, .d = 4 } };",
            .expected = "const x: Foo = .{ .a = 1, .b = 2, .c = 3, .d = .{ .a = 1, .b = 2, .c = 3, .d = 4, }, };",
        },
        // comma goes before trailing comments
        .{
            .src =
            \\const x: Foo = .{
            \\    .a = 1,
            \\    .b = 2,
            \\    .c = 3,
            \\    .d = 4 // four
            \\};
            ,
            .expected =
            \\const x: Foo = .{
            \\    .a = 1,
            \\    .b = 2,
            \\    .c = 3,
            \\    .d = 4, // four
            \\};
            ,
        },
        // comma must not become part of the string
        .{
            .src =
            \\const x: Foo = .{ .a = 1, .b = 2, .c = 3, .d =
            \\    \\four
            \\};
            ,
            .expected =
            \\const x: Foo = .{ .a = 1, .b = 2, .c = 3, .d =
            \\    \\four
            \\,};
            ,
        },
    };

    // Runs first because each run overwrites the rule's snapshot.
    {
        var strict = MultilineStructInit{ .max_fields = 0 };
        var strict_runner = RuleTester.init(t.allocator, strict.rule());
        defer strict_runner.deinit();
        try strict_runner
            .withPass(&.{ "const x: Foo = .{};", "const x = Foo{};", "const x: Foo = .{ .a = 1, };" })
            .withFail(&.{ "const x: Foo = .{ .a = 1 };", "const x = Foo{ .a = 1 };", "const x: Foo = .{ .a = 1, .b = 2 };" })
            .run();
    }

    try runner
        .withPass(pass)
        .withFail(fail)
        .withFix(fix)
        .run();
}
