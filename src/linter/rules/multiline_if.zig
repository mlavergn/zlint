//! ## What This Rule Does
//! Disallows single-line `if` statements and hard-to-read single-line `if`-`else`
//! expressions.
//!
//! When a condition and its body share a line, it is easy to miss that the body
//! is conditional, and adding a second statement to it rewrites the entire line
//! in diffs.
//!
//! ### Statements
//! The bodies of `if` statements must be wrapped in braces. Moving a body to its
//! own line is not enough. `else if` and `else switch` do not need extra braces.
//!
//! The auto-fix for this rule only adds the missing braces. Run `zig fmt`
//! afterwards to move each body onto its own line.
//!
//! ### Expressions
//! An `if`-`else` that produces a value may be written on a single line when it
//! is the entire value of a declaration, assignment, `return`, `break`, struct
//! field, or `switch` prong, or the entire type of a declaration, parameter, or
//! return value. When it is part of a larger expression, such as an operand or a
//! function argument, each branch must be a block or not fit on the same line as
//! the condition or `else` before it. These violations do not have an auto-fix.
//!
//! ## Examples
//!
//! Examples of **incorrect** code for this rule:
//! ```zig
//! fn foo(failed: bool, is_host: bool) !void {
//!     if (failed) return error.Failed;
//!
//!     if (is_host)
//!         connect()
//!     else
//!         listen();
//!
//!     const res = (if (is_host) ask(.host) else ask(.guest)) catch return;
//! }
//! ```
//!
//! Examples of **correct** code for this rule:
//! ```zig
//! fn foo(failed: bool, is_host: bool) !void {
//!     if (failed) {
//!         return error.Failed;
//!     }
//!
//!     if (is_host) {
//!         connect();
//!     } else {
//!         listen();
//!     }
//!
//!     const role: Role = if (is_host) .host else .guest;
//!     const res = ask(role) catch return;
//! }
//! ```

const std = @import("std");
const util = @import("util");
const _span = @import("../../span.zig");
const ast_utils = @import("../ast_utils.zig");
const _rule = @import("../rule.zig");

const Semantic = @import("../../Semantic.zig");
const Ast = Semantic.Ast;
const Node = Ast.Node;
const TokenIndex = Ast.TokenIndex;

const LinterContext = @import("../lint_context.zig");
const Rule = _rule.Rule;
const NodeWrapper = _rule.NodeWrapper;
const Fix = @import("../fix.zig").Fix;
const Span = _span.Span;
const LabeledSpan = _span.LabeledSpan;

const Error = @import("../../Error.zig");
const Cow = util.Cow(false);

// Rule metadata
const MultilineIf = @This();
pub const meta: Rule.Meta = .{
    .name = "multiline-if",
    .category = .style,
    .default = .off,
    .fix = Fix.Meta.safe_fix,
};

fn missingBracesDiagnostic(ctx: *LinterContext, if_node: *const Ast.full.If, bodies: BareBodies) Error {
    const then_body = bodies.then_body orelse {
        return missingBracesError(ctx, "Body of `else` must be wrapped in braces.", if_node.else_token, bodies.else_body.?);
    };
    const else_body = bodies.else_body orelse {
        return missingBracesError(ctx, "Body of `if` statement must be wrapped in braces.", if_node.ast.if_token, then_body);
    };
    return missingBracesError(ctx, "Bodies of `if` and `else` must be wrapped in braces.", if_node.ast.if_token, else_body);
}

fn missingBracesError(ctx: *LinterContext, comptime message: []const u8, first: TokenIndex, last_body: Node.Index) Error {
    // Starts at the keyword, not the body, so that disable directives placed
    // above the statement work when the body is on another line.
    const span = Span.new(ctx.semantic.tokenSpan(first).start, ctx.semantic.nodeSpan(last_body).end);
    var e = ctx.diagnostic(message, .{LabeledSpan.unlabeled(span)});
    e.help = Cow.static("Wrap each body in braces, then run `zig fmt`.");
    return e;
}

fn nestedExpressionDiagnostic(ctx: *LinterContext, node: Node.Index) Error {
    var e = ctx.diagnostic(
        "Single-line `if` expression is nested in a larger expression.",
        .{ctx.spanN(node)},
    );
    e.help = Cow.static("Store its result in a variable, or put each branch on its own line.");
    return e;
}

pub fn runOnNode(_: *const MultilineIf, wrapper: NodeWrapper, ctx: *LinterContext) void {
    switch (wrapper.node.tag) {
        .if_simple, .@"if" => {},
        else => return,
    }

    const ast = ctx.ast();
    const if_node = ast.fullIf(wrapper.idx) orelse unreachable;

    var bodies: BareBodies = .{};
    var has_else_if = false;
    if (!ast_utils.isBlock(ast, if_node.ast.then_expr)) {
        bodies.then_body = if_node.ast.then_expr;
    }
    if (if_node.ast.else_expr.unwrap()) |else_expr| {
        switch (ast.nodeTag(else_expr)) {
            .if_simple, .@"if" => has_else_if = true,
            .@"switch", .switch_comma => {},
            else => if (!ast_utils.isBlock(ast, else_expr)) {
                bodies.else_body = else_expr;
            },
        }
    }
    const has_bare_body = bodies.then_body != null or bodies.else_body != null;
    if (!has_bare_body and !has_else_if) return;

    switch (Position.of(ctx, wrapper.idx)) {
        .statement, .discarded => |position| {
            // `else if`s are checked when their own node is visited
            if (!has_bare_body) return;
            bodies.ends_statement = position == .statement;
            ctx.reportWithFix(bodies, missingBracesDiagnostic(ctx, &if_node, bodies), &addBraces);
        },
        .nested => if (hasInlineBranch(ctx, if_node)) {
            ctx.report(nestedExpressionDiagnostic(ctx, wrapper.idx));
        },
        .whole_value, .else_if => {},
    }
}

/// Where an `if` is, and so what its branches may evaluate to.
const Position = enum {
    /// A statement. If its last body is not a block, then that body is followed
    /// by a semicolon that would be invalid after a block.
    statement,
    /// Parsed as an expression, but its result must be `void` or `noreturn`. For
    /// example, `defer if (x) y();`. Punctuation after the `if` belongs to
    /// something else and is always required.
    discarded,
    /// The entire value of a declaration, assignment, etc.
    whole_value,
    /// The `else if` of an expression. Covered by the check on the first `if`.
    else_if,
    /// Part of a larger expression.
    nested,

    fn of(ctx: *const LinterContext, node: Node.Index) Position {
        const ast = ctx.ast();
        const links = ctx.links();

        // Set when the closest parent determines what kind of value `node` is.
        // It only applies if that value ends up being used, so keep looking.
        var value: ?Position = null;
        var is_statement = true;
        var child = node;
        while (links.getParent(child)) |parent| : (child = parent) {
            switch (ast.nodeTag(parent)) {
                .block, .block_semicolon, .block_two, .block_two_semicolon => {
                    return if (is_statement) .statement else .discarded;
                },
                .@"defer", .@"errdefer" => return .discarded,

                .if_simple, .@"if" => {
                    const parent_if = ast.fullIf(parent) orelse unreachable;
                    if (child == parent_if.ast.cond_expr) return value orelse .nested;
                    if (child == parent_if.ast.then_expr) {
                        is_statement = false;
                        value = value orelse .nested;
                    } else {
                        value = value orelse if (child == node) .else_if else .nested;
                    }
                },
                .for_simple, .@"for" => {
                    const parent_for = ast.fullFor(parent) orelse unreachable;
                    // loop bodies cannot produce values, even when the loop does
                    if (child == parent_for.ast.then_expr) return .discarded;
                    if (child.toOptional() != parent_for.ast.else_expr) return value orelse .nested;
                },
                .while_simple, .while_cont, .@"while" => {
                    const parent_while = ast.fullWhile(parent) orelse unreachable;
                    if (child == parent_while.ast.then_expr) return .discarded;
                    if (child.toOptional() != parent_while.ast.else_expr) return value orelse .nested;
                },
                .switch_case, .switch_case_inline, .switch_case_one, .switch_case_inline_one => {
                    const case = ast.fullSwitchCase(parent) orelse unreachable;
                    if (child != case.ast.target_expr) return value orelse .nested;
                    is_statement = false;
                    value = value orelse .whole_value;
                },
                .@"switch", .switch_comma => {
                    const parent_switch = ast.fullSwitch(parent) orelse unreachable;
                    if (child == parent_switch.ast.condition) return value orelse .nested;
                },
                .@"catch", .@"orelse" => {
                    // `foo() catch if (x) y();` discards the fallback's result
                    if (child != ast.nodeData(parent).node_and_node[1]) return value orelse .nested;
                    is_statement = false;
                    value = value orelse .nested;
                },
                .grouped_expression, .@"comptime", .@"nosuspend", .@"suspend" => is_statement = false,

                .struct_init,
                .struct_init_comma,
                .struct_init_dot,
                .struct_init_dot_comma,
                .struct_init_dot_two,
                .struct_init_dot_two_comma,
                .struct_init_one,
                .struct_init_one_comma,
                => {
                    var buf: [2]Node.Index = undefined;
                    const init = ast.fullStructInit(&buf, parent) orelse unreachable;
                    const is_type = init.ast.type_expr == child.toOptional();
                    return value orelse if (is_type) .nested else .whole_value;
                },

                .assign_mul,
                .assign_div,
                .assign_mod,
                .assign_add,
                .assign_sub,
                .assign_shl,
                .assign_shl_sat,
                .assign_shr,
                .assign_bit_and,
                .assign_bit_xor,
                .assign_bit_or,
                .assign_mul_wrap,
                .assign_add_wrap,
                .assign_sub_wrap,
                .assign_mul_sat,
                .assign_add_sat,
                .assign_sub_sat,
                .assign,
                .assign_destructure,
                .global_var_decl,
                .local_var_decl,
                .simple_var_decl,
                .aligned_var_decl,
                .container_field,
                .container_field_align,
                .container_field_init,
                .@"return",
                .@"break",
                .@"continue",
                // parameter and return types
                .fn_decl,
                .fn_proto,
                .fn_proto_multi,
                .fn_proto_one,
                .fn_proto_simple,
                // not linked to a parent. Semantic does not visit `asm` operands.
                .root,
                => return value orelse .whole_value,

                else => return value orelse .nested,
            }
        }
        return value orelse .whole_value;
    }
};

/// Is a non-block branch entirely on the same line as the condition or `else`
/// before it? Checks each branch in an `else if` chain.
fn hasInlineBranch(ctx: *const LinterContext, first: Ast.full.If) bool {
    const ast = ctx.ast();
    var curr = first;
    while (true) {
        if (isInlineBranch(ctx, curr.ast.then_expr)) return true;
        const else_expr = curr.ast.else_expr.unwrap() orelse return false;
        curr = ast.fullIf(else_expr) orelse return isInlineBranch(ctx, else_expr);
    }
}

fn isInlineBranch(ctx: *const LinterContext, branch: Node.Index) bool {
    const ast = ctx.ast();
    if (ast_utils.isBlock(ast, branch)) return false;
    const start = ctx.semantic.tokenSpan(ast.firstToken(branch) - 1).end;
    const end = ctx.semantic.nodeSpan(branch).end;
    return std.mem.findScalar(u8, ast.source[start..end], '\n') == null;
}

/// Bodies of an `if` that are missing braces. At least one is non-null when
/// reported.
const BareBodies = struct {
    then_body: ?Node.Index = null,
    else_body: ?Node.Index = null,
    /// `true` if a semicolon following the last body terminates the `if`.
    ends_statement: bool = false,
};

fn addBraces(bodies: BareBodies, builder: Fix.Builder) !Fix {
    const ast = builder.ctx.ast();
    const source = ast.source;

    const first = bodies.then_body orelse bodies.else_body.?;
    const last = bodies.else_body orelse first;
    if (!canBeStatement(ast, first) or !canBeStatement(ast, last)) return builder.noop();

    const first_span = builder.ctx.semantic.nodeSpan(first);
    const last_span = builder.ctx.semantic.nodeSpan(last);

    // Move the statement's semicolon into the block, leaving any comments before
    // it where they are.
    var end = last_span.end;
    var after_last: []const u8 = "";
    const next_token = ast.lastToken(last) + 1;
    if (bodies.ends_statement and ast.tokenTag(next_token) == .semicolon) {
        const semicolon = builder.ctx.semantic.tokenSpan(next_token);
        after_last = source[last_span.end..semicolon.start];
        end = semicolon.end;
    }

    const span = Span.new(first_span.start, end);
    if (first == last) {
        return builder.replacef(span, "{{ {s}{s} }}{s}", .{
            first_span.snippet(source),
            terminator(ast, first),
            after_last,
        });
    }
    return builder.replacef(span, "{{ {s}{s} }}{s}{{ {s}{s} }}{s}", .{
        first_span.snippet(source),
        terminator(ast, first),
        source[first_span.end..last_span.start],
        last_span.snippet(source),
        terminator(ast, last),
        after_last,
    });
}

/// Expressions that start with a control flow keyword or a block, but continue
/// after it (e.g. `switch (x) { ... }.foo()`), are parsed differently when they
/// are statements.
fn canBeStatement(ast: *const Ast, body: Node.Index) bool {
    switch (ast.nodeTag(body)) {
        .if_simple,
        .@"if",
        .for_simple,
        .@"for",
        .while_simple,
        .while_cont,
        .@"while",
        .@"switch",
        .switch_comma,
        => return true,
        else => {},
    }
    const first = ast.firstToken(body);
    return switch (ast.tokenTag(first)) {
        .keyword_if,
        .keyword_for,
        .keyword_while,
        .keyword_inline,
        .keyword_switch,
        .l_brace,
        => false,
        .identifier => ast.tokenTag(first + 1) != .colon,
        else => true,
    };
}

/// Text needed to terminate `body` when it is used as a statement.
fn terminator(ast: *const Ast, body: Node.Index) []const u8 {
    if (!needsSemicolon(ast, body)) return "";
    // Multiline string literals extend to the end of the line, so a semicolon
    // placed directly after one would become part of the string.
    return if (ast.tokenTag(ast.lastToken(body)) == .multiline_string_literal_line) "\n;" else ";";
}

/// Mirrors how `std.zig.Parse` parses statements.
fn needsSemicolon(ast: *const Ast, body: Node.Index) bool {
    var curr = body;
    while (true) {
        const then_expr, const else_expr = switch (ast.nodeTag(curr)) {
            .block, .block_semicolon, .block_two, .block_two_semicolon => return false,
            .@"switch", .switch_comma => return false,
            .@"comptime", .@"nosuspend", .@"suspend" => {
                return !ast_utils.isBlock(ast, ast.nodeData(curr).node);
            },
            .if_simple, .@"if" => blk: {
                const node = ast.fullIf(curr) orelse unreachable;
                break :blk .{ node.ast.then_expr, node.ast.else_expr };
            },
            .for_simple, .@"for" => blk: {
                const node = ast.fullFor(curr) orelse unreachable;
                break :blk .{ node.ast.then_expr, node.ast.else_expr };
            },
            .while_simple, .while_cont, .@"while" => blk: {
                const node = ast.fullWhile(curr) orelse unreachable;
                break :blk .{ node.ast.then_expr, node.ast.else_expr };
            },
            else => return true,
        };
        curr = else_expr.unwrap() orelse return !ast_utils.isBlock(ast, then_expr);
    }
}

// Used by the Linter to register the rule so it can be run.
pub fn rule(self: *MultilineIf) Rule {
    return Rule.init(self);
}

const RuleTester = @import("../tester.zig");
test MultilineIf {
    const t = std.testing;

    var multiline_if = MultilineIf{};
    var runner = RuleTester.init(t.allocator, multiline_if.rule());
    defer runner.deinit();

    const pass = &[_][:0]const u8{
        // braces
        \\fn foo(a: bool) void {
        \\    if (a) {
        \\        bar();
        \\    }
        \\}
        ,
        \\fn foo(a: bool, b: ?u32) void {
        \\    if (a) {
        \\        bar();
        \\    } else if (b) |c| {
        \\        baz(c);
        \\    } else {
        \\        bar();
        \\    }
        \\}
        ,
        "fn foo(a: bool) void { if (a) {} else {} }",
        "fn foo(a: bool) void { if (a) blk: { break :blk; } }",
        "fn foo(a: bool) void { defer if (a) { bar(); }; }",
        \\fn foo() void {
        \\    if (bar()) |a| {
        \\        baz(a);
        \\    } else |err| switch (err) {
        \\        else => {},
        \\    }
        \\}
        ,
        // entire value
        "const x = if (a) 1 else 2;",
        "const x = (if (a) 1 else 2);",
        "const x = comptime if (a) 1 else 2;",
        "const x = if (a) 1 else if (b) 2 else 3;",
        "const x: if (a) u8 else u16 = 1;",
        "const x = Foo{ .a = if (b) 1 else 2 };",
        "const Foo = struct { a: u32 = if (b) 1 else 2 };",
        "fn foo(a: bool) u32 { return if (a) 1 else 2; }",
        "fn foo(comptime a: bool) if (a) u8 else u16 { return 1; }",
        "fn foo(a: bool) void { var x: u32 = 1; x += if (a) 1 else 2; }",
        "fn foo(a: bool) void { const x, const y = if (a) .{ 1, 2 } else .{ 3, 4 }; }",
        "fn foo(a: bool) u32 { return blk: { break :blk if (a) 1 else 2; }; }",
        \\fn foo(a: bool, b: u32) u32 {
        \\    return switch (b) {
        \\        0 => if (a) 1 else 2,
        \\        else => 3,
        \\    };
        \\}
        ,
        // nested, but each branch is on its own line
        \\const x = foo(if (a)
        \\    1
        \\else if (b)
        \\    2
        \\else
        \\    3);
        ,
        \\const x = foo(if (a) .{
        \\    .b = 1,
        \\} else .{
        \\    .b = 2,
        \\});
        ,
        \\const x = foo(if (a) blk: {
        \\    break :blk 1;
        \\} else blk: {
        \\    break :blk 2;
        \\});
        ,
    };

    const fail = &[_][:0]const u8{
        // statements
        \\fn foo(self: *Foo, failed: bool) void {
        \\    if (failed) self.outbox_failed = true;
        \\}
        ,
        \\fn foo(self: *Foo) !void {
        \\    if (!try Self.isNewer(self.allocator, self.io, placed, self.config.version)) return;
        \\}
        ,
        "fn foo(a: bool) void { if (a) bar() else baz(); }",
        // on separate lines, but no braces
        \\fn foo(a: bool) void {
        \\    if (a)
        \\        bar();
        \\}
        ,
        // only one body is missing braces
        \\fn foo(a: bool) void {
        \\    if (a) {
        \\        bar();
        \\    } else baz();
        \\}
        ,
        \\fn foo(a: bool) void {
        \\    if (a) bar() else {
        \\        baz();
        \\    }
        \\}
        ,
        // each part of the chain is reported
        \\fn foo(a: bool, b: bool) void {
        \\    if (a) bar() else if (b) baz() else bang();
        \\}
        ,
        // expressions with discarded results
        "fn foo(a: bool) void { defer if (a) bar(); }",
        "fn foo(xs: []const u32) void { for (xs) |x| if (x == 1) bar(); }",
        "fn foo(xs: []const u32) ?u32 { return for (xs) |x| if (x == 1) break x; }",
        "fn foo(a: bool) void { bar() catch |e| if (a) baz(e); }",
        \\fn foo(a: bool, b: u32) void {
        \\    switch (b) {
        \\        0 => if (a) bar(),
        \\        else => {},
        \\    }
        \\}
        ,
        // nested in a larger expression
        \\fn foo(is_host: bool) void {
        \\    _ = (if (is_host) socket.ask(bool, .{ .op = .forgetHost }) else socket.ask(bool, .{ .op = .forget })) catch |err| switch (err) {
        \\        else => return,
        \\    };
        \\}
        ,
        "const x = foo(if (a) 1 else 2);",
        "const x = 1 + if (a) 1 else 2;",
        "const x = .{ if (a) 1 else 2, 3 };",
        "const x = if (if (a) b else c) 1 else 2;",
        "const x = if (a) (if (b) 1 else 2) else 3;",
        "const x = (if (a) Foo else Bar){ .b = 1 };",
        // only the last branch is inline
        \\const x = foo(if (a)
        \\    1
        \\else if (b)
        \\    2
        \\else 3);
    };

    const fix = &[_]RuleTester.FixCase{
        .{
            .src = "fn foo(a: bool) void { if (a) return; }",
            .expected = "fn foo(a: bool) void { if (a) { return; } }",
        },
        .{
            .src = "fn foo(a: bool) void { if (a) x = 1 else x = 2; }",
            .expected = "fn foo(a: bool) void { if (a) { x = 1; } else { x = 2; } }",
        },
        .{
            .src = "fn foo(a: bool) void { if (a) bar() else {} }",
            .expected = "fn foo(a: bool) void { if (a) { bar(); } else {} }",
        },
        .{
            .src = "fn foo(a: bool) void { if (a) {} else bar(); }",
            .expected = "fn foo(a: bool) void { if (a) {} else { bar(); } }",
        },
        // payloads
        .{
            .src = "fn foo() void { if (bar()) |a| baz(a) else |e| return e; }",
            .expected = "fn foo() void { if (bar()) |a| { baz(a); } else |e| { return e; } }",
        },
        // every part of the chain is fixed in a single pass
        .{
            .src = "fn foo(a: bool, b: bool) void { if (a) bar() else if (b) baz() else bang(); }",
            .expected = "fn foo(a: bool, b: bool) void { if (a) { bar(); } else if (b) { baz(); } else { bang(); } }",
        },
        // semicolons that do not belong to the `if` are kept
        .{
            .src = "fn foo(a: bool) void { defer if (a) bar(); }",
            .expected = "fn foo(a: bool) void { defer if (a) { bar(); }; }",
        },
        .{
            .src = "fn foo(xs: []const u32) void { for (xs) |x| if (x == 1) bar() else baz(); }",
            .expected = "fn foo(xs: []const u32) void { for (xs) |x| if (x == 1) { bar(); } else { baz(); }; }",
        },
        .{
            .src = "fn foo(a: bool, b: u32) void { switch (b) { 0 => if (a) bar(), else => {} } }",
            .expected = "fn foo(a: bool, b: u32) void { switch (b) { 0 => if (a) { bar(); }, else => {} } }",
        },
        // bodies that must not be followed by a semicolon
        .{
            .src = "fn foo(a: bool, xs: []const u32) void { if (a) for (xs) |x| { bar(x); }; }",
            .expected = "fn foo(a: bool, xs: []const u32) void { if (a) { for (xs) |x| { bar(x); } } }",
        },
        .{
            .src = "fn foo(a: bool, b: u32) void { if (a) switch (b) { else => {} } else bar(); }",
            .expected = "fn foo(a: bool, b: u32) void { if (a) { switch (b) { else => {} } } else { bar(); } }",
        },
        .{
            .src = "fn foo(a: bool, xs: []const u32) void { if (a) {} else for (xs) |x| { bar(x); } }",
            .expected = "fn foo(a: bool, xs: []const u32) void { if (a) {} else { for (xs) |x| { bar(x); } } }",
        },
        // comments are preserved
        .{
            .src =
            \\fn foo(a: bool) void {
            \\    if (a) // one
            \\        bar() // two
            \\    else // three
            \\        baz() // four
            \\    ; // five
            \\}
            ,
            .expected =
            \\fn foo(a: bool) void {
            \\    if (a) // one
            \\        { bar(); } // two
            \\    else // three
            \\        { baz(); } // four
            \\     // five
            \\}
            ,
        },
        // semicolon must not become part of the string
        .{
            .src =
            \\fn foo(a: bool) []const u8 {
            \\    if (a) return
            \\        \\bar
            \\    ;
            \\}
            ,
            .expected =
            \\fn foo(a: bool) []const u8 {
            \\    if (a) { return
            \\        \\bar
            \\; }
            \\    
            \\}
            ,
        },
        // no fix for expressions
        .{
            .src = "const x = foo(if (a) 1 else 2);",
            .expected = "const x = foo(if (a) 1 else 2);",
            .fails_lint = true,
        },
        // would be a syntax error if the body were a statement
        .{
            .src = "fn foo(a: bool, b: u32) void { if (a) switch (b) { else => c }.bar(); }",
            .expected = "fn foo(a: bool, b: u32) void { if (a) switch (b) { else => c }.bar(); }",
            .fails_lint = true,
        },
    };

    try runner
        .withPass(pass)
        .withFail(fail)
        .withFix(fix)
        .run();
}
