//! ## What This Rule Does
//! Disallows trailing commas in function parameter lists.
//!
//! `zig fmt` uses the trailing comma to choose a layout: with one, each
//! parameter is placed on its own line; without one, the entire signature is
//! placed on a single line. This rule enforces single-line signatures.
//!
//! Function declarations, `extern` functions, and function types are checked.
//! Parameter lists that contain comments are ignored, since `zig fmt` always
//! adds a trailing comma to them.
//!
//! The auto-fix for this rule only removes the comma. Run `zig fmt` afterwards to
//! move the parameters onto a single line.
//!
//! ## Examples
//!
//! Examples of **incorrect** code for this rule:
//! ```zig
//! fn add(
//!     a: i32,
//!     b: i32,
//! ) i32 {
//!     return a + b;
//! }
//! ```
//!
//! Examples of **correct** code for this rule:
//! ```zig
//! fn add(a: i32, b: i32) i32 {
//!     return a + b;
//! }
//!
//! fn sub(
//!     a: i32,
//!     /// Subtracted from `a`.
//!     b: i32,
//! ) i32 {
//!     return a - b;
//! }
//! ```

const std = @import("std");
const util = @import("util");

const Semantic = @import("../../Semantic.zig");
const Ast = Semantic.Ast;
const Node = Ast.Node;
const TokenIndex = Ast.TokenIndex;

const _rule = @import("../rule.zig");
const Rule = _rule.Rule;
const NodeWrapper = _rule.NodeWrapper;
const Fix = @import("../fix.zig").Fix;
const LinterContext = @import("../lint_context.zig");

const Error = @import("../../Error.zig");
const Cow = util.Cow(false);

// Rule metadata
const NoTrailingParamComma = @This();
pub const meta: Rule.Meta = .{
    .name = "no-trailing-param-comma",
    .category = .style,
    .default = .off,
    .fix = Fix.Meta.safe_fix,
};

fn trailingCommaDiagnostic(ctx: *LinterContext, comma: TokenIndex) Error {
    var e = ctx.diagnostic("Function parameter list has a trailing comma.", .{ctx.spanT(comma)});
    e.help = Cow.static("Remove the comma, then run `zig fmt`.");
    return e;
}

pub fn runOnNode(_: *const NoTrailingParamComma, wrapper: NodeWrapper, ctx: *LinterContext) void {
    // `.fn_decl` is skipped because its prototype is a separate node
    switch (wrapper.node.tag) {
        .fn_proto, .fn_proto_multi, .fn_proto_one, .fn_proto_simple => {},
        else => return,
    }

    const ast = ctx.ast();
    var buf: [1]Node.Index = undefined;
    const fn_proto = ast.fullFnProto(&buf, wrapper.idx) orelse unreachable;

    var last_param: ?Ast.full.FnProto.Param = null;
    var params = fn_proto.iterate(ast);
    while (params.next()) |param| {
        if (param.first_doc_comment != null) return;
        last_param = param;
    }
    const last = last_param orelse return;

    // `anytype` and `...` are not expressions, so they do not have a type node
    const last_token = last.anytype_ellipsis3 orelse ast.lastToken(last.type_expr.?);
    const comma = last_token + 1;
    if (ast.tokenTag(comma) != .comma) return;
    if (hasCommentBetween(ctx, fn_proto.lparen, comma + 1)) return;

    ctx.reportWithFix(comma, trailingCommaDiagnostic(ctx, comma), &removeComma);
}

/// Is there a normal comment between two tokens? Doc comments are tokens, so they
/// are not included.
fn hasCommentBetween(ctx: *const LinterContext, first: TokenIndex, last: TokenIndex) bool {
    // sorted by position
    const comment_starts: []const u32 = ctx.semantic.comments().items(.start);
    const start = ctx.semantic.tokenSpan(first).end;
    const end = ctx.semantic.tokenSpan(last).start;

    const i = std.sort.lowerBound(u32, comment_starts, start, compareStarts);
    return i < comment_starts.len and comment_starts[i] < end;
}

fn compareStarts(target: u32, comment_start: u32) std.math.Order {
    return std.math.order(target, comment_start);
}

fn removeComma(comma: TokenIndex, builder: Fix.Builder) !Fix {
    return builder.delete(builder.spanCovering(.token, comma));
}

// Used by the Linter to register the rule so it can be run.
pub fn rule(self: *NoTrailingParamComma) Rule {
    return Rule.init(self);
}

const RuleTester = @import("../tester.zig");
test NoTrailingParamComma {
    const t = std.testing;

    var no_trailing_param_comma = NoTrailingParamComma{};
    var runner = RuleTester.init(t.allocator, no_trailing_param_comma.rule());
    defer runner.deinit();

    const pass = &[_][:0]const u8{
        "fn ok() void {}",
        "fn ok(a: i32) i32 { return a; }",
        "fn ok(a: i32, b: i32) i32 { return a + b; }",
        "fn ok(a: anytype) void { _ = a; }",
        "extern fn printf(fmt: [*:0]const u8, ...) c_int;",
        "const F = *const fn (i32, i32) void;",
        // on multiple lines, but without a trailing comma
        \\fn ok(
        \\    a: i32,
        \\    b: i32
        \\) i32 {
        \\    return a + b;
        \\}
        ,
        // `zig fmt` always adds a trailing comma when there are comments
        \\fn ok(
        \\    /// left
        \\    a: i32,
        \\    b: i32,
        \\) i32 {
        \\    return a + b;
        \\}
        ,
        \\fn ok(
        \\    a: i32, // left
        \\    b: i32,
        \\) i32 {
        \\    return a + b;
        \\}
        ,
        \\fn ok(
        \\    a: i32,
        \\    b: i32, // right
        \\) i32 {
        \\    return a + b;
        \\}
        ,
        \\fn ok(
        \\    a: i32,
        \\    b: i32,
        \\    // c: i32,
        \\) i32 {
        \\    return a + b;
        \\}
        ,
        // not parameter lists
        \\const x = add(
        \\    1,
        \\    2,
        \\);
        ,
        \\const Foo = struct {
        \\    a: i32,
        \\    b: i32,
        \\};
        ,
    };

    const fail = &[_][:0]const u8{
        \\fn bad(
        \\    a: i32,
        \\    b: i32,
        \\) i32 {
        \\    return a + b;
        \\}
        ,
        "fn bad(a: i32,) i32 { return a; }",
        "fn bad(a: i32, b: anytype,) void { _ = .{ a, b }; }",
        "extern fn bad(a: i32, b: i32,) callconv(.c) i32;",
        "const F = *const fn (i32, i32,) void;",
        // comments outside of the parameter list
        \\// before
        \\fn bad(
        \\    a: i32,
        \\    b: i32,
        \\) i32 { // after
        \\    return a + b;
        \\}
        ,
        // only the inner list is a violation
        "fn bad(f: *const fn (i32, i32,) void) void { f(1, 2); }",
    };

    const fix = &[_]RuleTester.FixCase{
        .{
            .src =
            \\fn bad(
            \\    a: i32,
            \\    b: i32,
            \\) i32 {
            \\    return a + b;
            \\}
            ,
            .expected =
            \\fn bad(
            \\    a: i32,
            \\    b: i32
            \\) i32 {
            \\    return a + b;
            \\}
            ,
        },
        .{
            .src = "fn bad(a: anytype,) void { _ = a; }",
            .expected = "fn bad(a: anytype) void { _ = a; }",
        },
        // nested violations are fixed in a single pass
        .{
            .src = "fn bad(f: *const fn (i32, i32,) void,) void { f(1, 2); }",
            .expected = "fn bad(f: *const fn (i32, i32) void) void { f(1, 2); }",
        },
    };

    try runner
        .withPass(pass)
        .withFail(fail)
        .withFix(fix)
        .run();
}
