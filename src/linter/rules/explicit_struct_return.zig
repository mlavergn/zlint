//! ## What This Rule Does
//! Disallows returning struct initializers that do not name the type being
//! initialized.
//!
//! `return .{ .field = value }` takes its type from the function's signature.
//! The compiler always knows what that is, but in long functions the signature
//! is often off-screen, so readers must scroll back up to find out what is being
//! returned. `return Foo{ .field = value }` keeps that context in the code.
//!
//! This includes structs returned through control flow, such as `if` and `switch`
//! branches or a `break` out of a returned block or loop.
//!
//! ### Ignored Initializers
//! Initializers are not reported when they are
//! - the value of a variable or field declaration, e.g. `const x: Foo = .{ .a = 1 }`
//! - assigned to an existing variable or field, e.g. `self.foo = .{ .a = 1 }`
//! - an argument to a function or builtin, e.g.
//!   `dir.access(io, path, .{ .read = true })`, since the function being called
//!   provides context
//! - nested in another struct or array initializer
//! - the operand of a `break` whose block or loop is not itself returned
//! - empty (`.{}`), since these may be tuples
//! - tuples, e.g. `.{ a, b }`
//!
//! :::info
//!
//! ZLint does not have type information, so it cannot tell when there is no type
//! to name. This happens when a function returns an unnamed `struct { ... }`.
//! Give the struct a name, or suppress the rule with
//! `// zlint-disable-next-line explicit-struct-return`.
//!
//! :::
//!
//! ## Examples
//!
//! Examples of **incorrect** code for this rule:
//! ```zig
//! fn addEntry(self: *Index, allocator: Allocator, tag: Tag) !Summary {
//!     try self.entries.put(allocator, tag, .{ .tag = tag, .count = 1 });
//!
//!     return .{ .total = self.entries.count() };
//! }
//! ```
//!
//! Examples of **correct** code for this rule:
//! ```zig
//! fn addEntry(self: *Index, allocator: Allocator, tag: Tag) !Summary {
//!     // only returned structs need to name their type
//!     try self.entries.put(allocator, tag, .{ .tag = tag, .count = 1 });
//!     self.last = .{ .tag = tag, .count = 1 };
//!
//!     return Summary{ .total = self.entries.count() };
//! }
//!
//! fn summarize(self: *const Index) Summary {
//!     // the type is already part of the declaration
//!     const summary: Summary = .{ .total = self.entries.count() };
//!     return summary;
//! }
//! ```

const std = @import("std");
const util = @import("util");
const _span = @import("../../span.zig");
const _rule = @import("../rule.zig");

const Semantic = @import("../../Semantic.zig");
const Ast = Semantic.Ast;
const Node = Ast.Node;

const LinterContext = @import("../lint_context.zig");
const Rule = _rule.Rule;
const NodeWrapper = _rule.NodeWrapper;
const LabeledSpan = _span.LabeledSpan;
const Span = _span.Span;

const Error = @import("../../Error.zig");
const Cow = util.Cow(false);

// Rule metadata
const ExplicitStructReturn = @This();
pub const meta: Rule.Meta = .{
    .name = "explicit-struct-return",
    .category = .restriction,
    .default = .off,
};

/// Is `node` the value of a `return` statement?
fn isReturned(ctx: *const LinterContext, node: Node.Index) bool {
    const ast = ctx.ast();
    const links = ctx.links();

    // Look through expressions that evaluate to one of their operands.
    var child = node;
    while (links.getParent(child)) |parent| {
        var result = parent;
        switch (ast.nodeTag(parent)) {
            .@"return" => return true,

            .address_of, .grouped_expression, .@"comptime", .@"nosuspend" => {},
            .@"catch", .@"orelse" => {
                if (child != ast.nodeData(parent).node_and_node[1]) return false;
            },
            .if_simple, .@"if" => {
                const if_node = ast.fullIf(parent) orelse unreachable;
                if (child == if_node.ast.cond_expr) return false;
            },
            .for_simple, .@"for" => {
                const for_node = ast.fullFor(parent) orelse unreachable;
                if (child.toOptional() != for_node.ast.else_expr) return false;
            },
            .while_simple, .while_cont, .@"while" => {
                const while_node = ast.fullWhile(parent) orelse unreachable;
                if (child.toOptional() != while_node.ast.else_expr) return false;
            },
            .switch_case, .switch_case_inline, .switch_case_one, .switch_case_inline_one => {
                const case = ast.fullSwitchCase(parent) orelse unreachable;
                if (child != case.ast.target_expr) return false;
            },
            .@"switch", .switch_comma => {
                const switch_node = ast.fullSwitch(parent) orelse unreachable;
                if (child == switch_node.ast.condition) return false;
            },
            // `break` gives its operand to the block, loop, or switch it exits.
            .@"break" => result = breakTarget(ctx, parent) orelse return false,
            else => return false,
        }
        child = result;
    }
    return false;
}

/// Find the block, loop, or switch that a `break` exits. Labeled breaks resolve
/// by name; unlabeled ones exit the innermost loop.
fn breakTarget(ctx: *const LinterContext, break_node: Node.Index) ?Node.Index {
    const ast = ctx.ast();
    const links = ctx.links();
    const break_label = ast.nodeData(break_node).opt_token_and_opt_node[0].unwrap();

    var child = break_node;
    while (links.getParent(child)) |parent| : (child = parent) {
        const label: ?Ast.TokenIndex, const is_loop_body = switch (ast.nodeTag(parent)) {
            .block, .block_semicolon, .block_two, .block_two_semicolon => block: {
                const lbrace = ast.nodeMainToken(parent);
                const is_labeled = ast.isTokenPrecededByTags(lbrace, &.{ .identifier, .colon });
                break :block .{ if (is_labeled) lbrace - 2 else null, false };
            },
            .for_simple, .@"for" => loop: {
                const for_node = ast.fullFor(parent) orelse unreachable;
                break :loop .{ for_node.label_token, child == for_node.ast.then_expr };
            },
            .while_simple, .while_cont, .@"while" => loop: {
                const while_node = ast.fullWhile(parent) orelse unreachable;
                // Unlike a `for`'s inputs, a `while`'s condition is part of the loop.
                break :loop .{ while_node.label_token, child.toOptional() != while_node.ast.else_expr };
            },
            .@"switch", .switch_comma => .{ (ast.fullSwitch(parent) orelse unreachable).label_token, false },
            // Control flow cannot leave a function.
            .fn_decl => return null,
            else => continue,
        };

        if (break_label) |name| {
            const token = label orelse continue;
            if (std.mem.eql(u8, ctx.semantic.tokenSlice(name), ctx.semantic.tokenSlice(token))) return parent;
        } else if (is_loop_body) {
            return parent;
        }
    }
    return null;
}

fn explicitStructReturnDiagnostic(ctx: *LinterContext, node: Node.Index) Error {
    const ast = ctx.ast();
    // Only `.{`. Initializers can be very long.
    const span = Span.new(
        ctx.semantic.tokenSpan(ast.firstToken(node)).start,
        ctx.semantic.tokenSpan(ast.nodeMainToken(node)).end,
    );
    var e = ctx.diagnostic("Returned struct does not name its type.", .{LabeledSpan.unlabeled(span)});
    e.help = Cow.static("Write the type's name before the braces, e.g. `Foo{ ... }` instead of `.{ ... }`.");
    return e;
}

pub fn runOnNode(_: *const ExplicitStructReturn, wrapper: NodeWrapper, ctx: *LinterContext) void {
    switch (wrapper.node.tag) {
        .struct_init_dot, .struct_init_dot_comma => {},
        .struct_init_dot_two, .struct_init_dot_two_comma => {
            // `.{}` could be a tuple
            var buf: [2]Node.Index = undefined;
            const struct_init = ctx.ast().fullStructInit(&buf, wrapper.idx) orelse unreachable;
            if (struct_init.ast.fields.len == 0) return;
        },
        else => return,
    }

    if (!isReturned(ctx, wrapper.idx)) return;
    ctx.report(explicitStructReturnDiagnostic(ctx, wrapper.idx));
}

// Used by the Linter to register the rule so it can be run.
pub fn rule(self: *ExplicitStructReturn) Rule {
    return Rule.init(self);
}

const RuleTester = @import("../tester.zig");
test ExplicitStructReturn {
    const t = std.testing;

    var explicit_struct_return = ExplicitStructReturn{};
    var runner = RuleTester.init(t.allocator, explicit_struct_return.rule());
    defer runner.deinit();

    const pass = &[_][:0]const u8{
        // explicit
        \\fn foo(self: *Foo) !void {
        \\    try self.entries.put(allocator, tag, Entry{
        \\        .tag = tag,
        \\        .kind = rpm_type,
        \\        .count = entry_count,
        \\        .data = store[offset..end],
        \\    });
        \\}
        ,
        "fn foo() void { bar(Foo{ .a = 1 }); }",
        "fn foo() void { bar(&mod.Foo{ .a = 1 }); }",
        "fn foo(x: *Foo) void { x.* = Foo{ .a = 1 }; }",
        "fn foo() Foo { return Foo{ .a = 1, .b = 2, .c = 3 }; }",
        // arguments
        "fn foo(self: *Foo) !void { try self.tmp.dir.writeFile(std.testing.io, .{ .sub_path = name, .data = bytes }); }",
        "fn foo(self: *Foo) !void { try request.files.append(self.arena.allocator(), .{ .in = in, .out = self.signed }); }",
        "fn foo() !void { try place.tmp.dir.access(io, program, .{ .execute = true }); }",
        \\fn foo(self: *Foo) !void {
        \\    try self.entries.put(allocator, tag, .{
        \\        .tag = tag,
        \\        .kind = rpm_type,
        \\        .count = entry_count,
        \\        .data = store[offset..end],
        \\    });
        \\}
        ,
        "fn foo() void { bar(.{ .a = 1 }); }",
        "fn foo() void { bar(&.{ .a = 1 }); }",
        "fn foo() void { bar(baz() catch .{ .a = 1 }); }",
        "const x = bar(.{ .a = 1 });",
        "fn foo(self: *Foo) void { self.bar = baz(.{ .a = 1 }); }",
        "fn foo() Foo { return bar(.{ .a = 1 }); }",
        // assignments
        "fn foo(x: *Foo) void { x.* = .{ .a = 1 }; }",
        "fn foo(x: **const Foo) void { x.* = &.{ .a = 1 }; }",
        "fn foo(x: *Foo) void { x.* = baz() catch .{ .a = 1 }; }",
        "fn foo(self: *Foo) void { self.items[0] = .{ .a = 1, .b = 2 }; }",
        \\fn foo(self: *Foo, x: u32) void {
        \\    self.bar = switch (x) {
        \\        0 => .{ .a = 1 },
        \\        else => Bar{ .a = 2 },
        \\    };
        \\}
        ,
        // declarations
        "const x: Foo = .{ .a = 1 };",
        "const x = .{ .a = 1 };",
        "fn foo() void { var x: Foo = .{ .a = 1 }; bar(&x); }",
        "const x: Foo = if (a) .{ .a = 1 } else .{ .a = 2 };",
        "const Foo = struct { bar: Bar = .{ .a = 1 } };",
        // nested initializers
        "fn foo() void { bar(Foo{ .a = .{ .b = 1 } }); }",
        "fn foo() void { bar(&[_]Foo{ .{ .a = 1 }, .{ .a = 2 } }); }",
        "fn foo() void { bar(.{ .{ .a = 1 }, 2 }); }",
        // empty initializers
        "fn foo() void { bar(.{}); }",
        "fn foo(x: *Foo) void { x.* = .{}; }",
        "fn foo() Foo { return .{}; }",
        // tuples and arrays
        "fn foo() void { log.err(\"{s}\", .{Self.usage}); }",
        "fn foo() void { std.log.debug(\"{s} {d}\", .{ a, b }); }",
        "fn foo() [2]u32 { return .{ 1, 2 }; }",
        // builtins
        "comptime { @export(&foo, .{ .name = \"bar\" }); }",
        "fn foo() void { bar(@as(Foo, .{ .a = 1 })); }",
        // enum literals
        "fn foo() Foo { return .bar; }",
        // not the resulting value
        \\fn foo(x: Foo) u32 {
        \\    return switch (x) {
        \\        .{ .a = 1 } => 1,
        \\        else => 2,
        \\    };
        \\}
        ,
        // breaks that do not reach a return
        "const x: Foo = blk: { break :blk .{ .a = 1 }; };",
        "fn foo() void { const x: Foo = blk: { break :blk .{ .a = 1 }; }; bar(x); }",
        "fn foo(x: *Foo) void { x.* = blk: { break :blk .{ .a = 1 }; }; }",
        "fn foo() Foo { return bar(blk: { break :blk .{ .a = 1 }; }); }",
        "fn foo() Foo { return blk: { break :blk Foo{ .a = 1 }; }; }",
        "fn foo() Foo { return blk: { break :blk .{}; }; }",
        \\fn foo() Foo {
        \\    return outer: {
        \\        const x: Bar = inner: {
        \\            break :inner .{ .a = 1 };
        \\        };
        \\        break :outer Foo{ .bar = x };
        \\    };
        \\}
        ,
        // unlabeled breaks exit the innermost loop, not the returned block
        \\fn foo(xs: []const u32) Foo {
        \\    return blk: {
        \\        const x: ?Bar = for (xs) |_| {
        \\            break .{ .a = 1 };
        \\        } else null;
        \\        break :blk Foo{ .bar = x };
        \\    };
        \\}
        ,
        // `continue` gives its operand to the switch's condition
        \\fn foo(x: Bar) Foo {
        \\    return sw: switch (x) {
        \\        .a => continue :sw .{ .b = 1 },
        \\        .b => Foo{ .a = 1 },
        \\    };
        \\}
        ,
    };

    const fail = &[_][:0]const u8{
        "fn foo() Foo { return .{ .a = 1 }; }",
        "fn foo() Foo { return .{ .a = 1, }; }",
        "fn foo() Foo { return .{ .a = 1, .b = 2, .c = 3 }; }",
        \\fn foo() Foo {
        \\    return .{
        \\        .a = 1,
        \\        .b = 2,
        \\        .c = 3,
        \\    };
        \\}
        ,
        "fn foo() Foo { return (.{ .a = 1 }); }",
        "fn foo() *const Foo { return &.{ .a = 1 }; }",
        "fn foo() Foo { return comptime .{ .a = 1 }; }",
        // only the outer initializer is reported
        "fn foo() Foo { return .{ .a = .{ .b = 1 } }; }",
        // through control flow
        "fn foo(a: bool) Foo { return if (a) .{ .a = 1 } else .{ .a = 2 }; }",
        "fn foo(x: ?Foo) Foo { return x orelse .{ .a = 1 }; }",
        "fn foo() Foo { return baz() catch .{ .a = 1 }; }",
        "fn foo(xs: []const Foo) Foo { return for (xs) |x| { break x; } else .{ .a = 1 }; }",
        "fn foo(it: *Iter) Foo { return while (it.next()) |x| { break x; } else .{ .a = 1 }; }",
        \\fn foo(x: u32) Foo {
        \\    return switch (x) {
        \\        0 => .{ .a = 1 },
        \\        else => Foo{ .a = 2 },
        \\    };
        \\}
        ,
        // through breaks
        "fn foo() Foo { return blk: { break :blk .{ .a = 1 }; }; }",
        "fn foo() Foo { return blk: { break :blk .{ .a = 1, .b = 2, .c = 3 }; }; }",
        "fn foo(xs: []const u32) ?Foo { return for (xs) |x| { if (x > 1) break .{ .a = x }; } else null; }",
        "fn foo(it: *Iter) ?Foo { return while (it.next()) |x| { if (x > 1) break .{ .a = x }; } else null; }",
        "fn foo(x: u32) Foo { return sw: switch (x) { 0 => break :sw .{ .a = 1 }, else => Foo{ .a = 2 } }; }",
        \\fn foo(xs: []const u32) Foo {
        \\    return blk: {
        \\        for (xs) |x| {
        \\            if (x > 1) break :blk .{ .a = x };
        \\        }
        \\        break :blk Foo{ .a = 0 };
        \\    };
        \\}
        ,
        \\fn foo(a: bool) Foo {
        \\    return outer: {
        \\        break :outer inner: {
        \\            break :inner if (a) .{ .a = 1 } else Foo{ .a = 2 };
        \\        };
        \\    };
        \\}
        ,
        // a loop's `else` is not part of its body
        \\fn foo(xs: []const u32, ys: []const u32) ?Foo {
        \\    return for (xs) |_| {
        \\        for (ys) |_| {} else break .{ .a = 1 };
        \\    } else null;
        \\}
        ,
    };

    try runner
        .withPass(pass)
        .withFail(fail)
        .run();
}
