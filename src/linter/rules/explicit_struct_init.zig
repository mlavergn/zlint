//! ## What This Rule Does
//! Disallows struct initializers that do not name the type being initialized
//! when that type is not visible nearby.
//!
//! `.{ .field = value }` takes its type from wherever the result is used. For
//! function arguments, assignments, and returned values, that type is declared
//! somewhere else, so readers must go look it up to know what is being created.
//! `Foo{ .field = value }` keeps that context in the code.
//!
//! ### Ignored Initializers
//! Initializers are not reported when they are
//! - the value of a variable or field declaration, e.g. `const x: Foo = .{ .a = 1 }`
//! - nested in another struct or array initializer
//! - an argument to a builtin function, e.g. `@export`
//! - the operand of a `break`
//! - empty (`.{}`), since these may be tuples
//! - tuples, e.g. `.{ a, b }`
//!
//! :::info
//!
//! ZLint does not have type information, so it cannot tell when there is no type
//! to name. This happens when a parameter is `anytype`, or when a function
//! returns an unnamed `struct { ... }`. Give the struct a name, or add a
//! `// zlint-disable-next-line explicit-struct-init` comment.
//!
//! :::
//!
//! ## Examples
//!
//! Examples of **incorrect** code for this rule:
//! ```zig
//! fn addEntry(self: *Index, allocator: Allocator, tag: Tag) !Summary {
//!     try self.entries.put(allocator, tag, .{
//!         .tag = tag,
//!         .count = 1,
//!     });
//!
//!     self.last = .{ .tag = tag, .count = 1 };
//!
//!     return .{ .total = self.entries.count() };
//! }
//! ```
//!
//! Examples of **correct** code for this rule:
//! ```zig
//! fn addEntry(self: *Index, allocator: Allocator, tag: Tag) !Summary {
//!     try self.entries.put(allocator, tag, Entry{
//!         .tag = tag,
//!         .count = 1,
//!     });
//!
//!     self.last = Entry{ .tag = tag, .count = 1 };
//!
//!     // the type is already part of the declaration
//!     const summary: Summary = .{ .total = self.entries.count() };
//!
//!     // tuples do not have a type to name
//!     std.log.debug("{d} entries", .{summary.total});
//!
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
const ExplicitStructInit = @This();
pub const meta: Rule.Meta = .{
    .name = "explicit-struct-init",
    .category = .restriction,
    .default = .off,
};

/// Where an initializer's value ends up.
const Usage = enum {
    argument,
    assignment,
    returned,

    /// Returns `null` if initializers used this way should not be reported.
    fn of(ctx: *const LinterContext, node: Node.Index) ?Usage {
        const ast = ctx.ast();
        const links = ctx.links();

        // Look through expressions that evaluate to one of their operands.
        var child = node;
        while (links.getParent(child)) |parent| : (child = parent) {
            switch (ast.nodeTag(parent)) {
                .call, .call_comma, .call_one, .call_one_comma => return .argument,
                .assign => return .assignment,
                .@"return" => return .returned,

                .address_of, .grouped_expression, .@"comptime", .@"nosuspend" => {},
                .@"catch", .@"orelse" => {
                    if (child != ast.nodeData(parent).node_and_node[1]) return null;
                },
                .if_simple, .@"if" => {
                    const if_node = ast.fullIf(parent) orelse unreachable;
                    if (child == if_node.ast.cond_expr) return null;
                },
                .for_simple, .@"for" => {
                    const for_node = ast.fullFor(parent) orelse unreachable;
                    if (child.toOptional() != for_node.ast.else_expr) return null;
                },
                .while_simple, .while_cont, .@"while" => {
                    const while_node = ast.fullWhile(parent) orelse unreachable;
                    if (child.toOptional() != while_node.ast.else_expr) return null;
                },
                .switch_case, .switch_case_inline, .switch_case_one, .switch_case_inline_one => {
                    const case = ast.fullSwitchCase(parent) orelse unreachable;
                    if (child != case.ast.target_expr) return null;
                },
                .@"switch", .switch_comma => {
                    const switch_node = ast.fullSwitch(parent) orelse unreachable;
                    if (child == switch_node.ast.condition) return null;
                },
                else => return null,
            }
        }
        return null;
    }
};

fn explicitStructInitDiagnostic(ctx: *LinterContext, node: Node.Index, usage: Usage) Error {
    const ast = ctx.ast();
    // Only `.{`. Initializers can be very long.
    const span = Span.new(
        ctx.semantic.tokenSpan(ast.firstToken(node)).start,
        ctx.semantic.tokenSpan(ast.nodeMainToken(node)).end,
    );
    const message = switch (usage) {
        .argument => "Struct passed as an argument does not name its type.",
        .assignment => "Assigned struct does not name its type.",
        .returned => "Returned struct does not name its type.",
    };
    var e = ctx.diagnosticf("{s}", .{message}, .{LabeledSpan.unlabeled(span)});
    e.help = Cow.static("Write the type's name before the braces, e.g. `Foo{ ... }` instead of `.{ ... }`.");
    return e;
}

pub fn runOnNode(_: *const ExplicitStructInit, wrapper: NodeWrapper, ctx: *LinterContext) void {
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

    const usage = Usage.of(ctx, wrapper.idx) orelse return;
    ctx.report(explicitStructInitDiagnostic(ctx, wrapper.idx, usage));
}

// Used by the Linter to register the rule so it can be run.
pub fn rule(self: *ExplicitStructInit) Rule {
    return Rule.init(self);
}

const RuleTester = @import("../tester.zig");
test ExplicitStructInit {
    const t = std.testing;

    var explicit_struct_init = ExplicitStructInit{};
    var runner = RuleTester.init(t.allocator, explicit_struct_init.rule());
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
        "fn foo() Foo { return blk: { break :blk .{ .a = 1 }; }; }",
    };

    const fail = &[_][:0]const u8{
        // arguments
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
        "fn foo() void { bar(.{ .a = 1, }); }",
        "fn foo() void { bar(.{ .a = 1, .b = 2, .c = 3 }); }",
        "fn foo() void { bar(&.{ .a = 1 }); }",
        "const x = bar(.{ .a = 1 });",
        // assignments
        "fn foo(x: *Foo) void { x.* = .{ .a = 1 }; }",
        "fn foo(self: *Foo) void { self.items[0] = .{ .a = 1, .b = 2 }; }",
        // returned
        "fn foo() Foo { return .{ .a = 1 }; }",
        "fn foo() Foo { return (.{ .a = 1 }); }",
        "fn foo() Foo { return comptime .{ .a = 1 }; }",
        // only the outer initializer is reported
        "fn foo() void { bar(.{ .a = .{ .b = 1 } }); }",
        // through control flow
        "fn foo(a: bool) Foo { return if (a) .{ .a = 1 } else .{ .a = 2 }; }",
        "fn foo(x: ?Foo) Foo { return x orelse .{ .a = 1 }; }",
        "fn foo() void { bar(baz() catch .{ .a = 1 }); }",
        "fn foo(xs: []const Foo) Foo { return for (xs) |x| { break x; } else .{ .a = 1 }; }",
        "fn foo(it: *Iter) Foo { return while (it.next()) |x| { break x; } else .{ .a = 1 }; }",
        \\fn foo(self: *Foo, x: u32) void {
        \\    self.bar = switch (x) {
        \\        0 => .{ .a = 1 },
        \\        else => Bar{ .a = 2 },
        \\    };
        \\}
        ,
    };

    try runner
        .withPass(pass)
        .withFail(fail)
        .run();
}
