//! Helpers for rules that require the bodies of control flow statements to be
//! wrapped in braces.

const util = @import("util");
const _span = @import("../span.zig");
const ast_utils = @import("ast_utils.zig");

const Semantic = @import("../Semantic.zig");
const Ast = Semantic.Ast;
const Node = Ast.Node;
const TokenIndex = Ast.TokenIndex;

const LinterContext = @import("lint_context.zig");
const Fix = @import("fix.zig").Fix;
const Span = _span.Span;
const LabeledSpan = _span.LabeledSpan;

const Error = @import("../Error.zig");
const Cow = util.Cow(false);

/// Where an `if` or loop is, and so what its branches may evaluate to.
pub const Position = enum {
    /// A statement. If its last body is not a block, then that body is followed
    /// by a semicolon that would be invalid after a block.
    statement,
    /// Parsed as an expression, but its result must be `void` or `noreturn`. For
    /// example, `defer if (x) y();`. Punctuation after it belongs to something
    /// else and is always required.
    discarded,
    /// The entire value of a declaration, assignment, etc.
    whole_value,
    /// The `else` of an `if` or loop whose result is used. For example, the
    /// second `if` in `x = if (a) b else if (c) d else e;`.
    else_if,
    /// Part of a larger expression.
    nested,

    pub fn of(ctx: *const LinterContext, node: Node.Index) Position {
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

/// Bodies of an `if` or loop that are missing braces. At least one is non-null
/// when reported.
pub const BareBodies = struct {
    then_body: ?Node.Index = null,
    else_body: ?Node.Index = null,
    /// `true` if a semicolon following the last body terminates the statement.
    ends_statement: bool = false,
};

pub fn missingBracesDiagnostic(ctx: *LinterContext, comptime message: []const u8, first: TokenIndex, last_body: Node.Index) Error {
    // Starts at the keyword, not the body, so that disable directives placed
    // above the statement work when the body is on another line.
    const span = Span.new(ctx.semantic.tokenSpan(first).start, ctx.semantic.nodeSpan(last_body).end);
    var e = ctx.diagnostic(message, .{LabeledSpan.unlabeled(span)});
    e.help = Cow.static("Wrap each body in braces, then run `zig fmt`.");
    return e;
}

/// Wraps each body in braces. Does not move them onto their own lines.
pub fn addBraces(bodies: BareBodies, builder: Fix.Builder) !Fix {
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
