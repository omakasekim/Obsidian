const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const exe = b.addExecutable(.{
        .name = "obsidian",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    b.installArtifact(exe);

    const unit_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const run_unit_tests = b.addRunArtifact(unit_tests);
    const test_step = b.step("test", "Run unit and command-line tests");
    test_step.dependOn(&run_unit_tests.step);

    // Command-line behaviour: arguments, exit code, and a part of the output
    // (stdout on success, stderr on failure).
    const files = b.addWriteFiles();
    const cases = [_]struct { args: []const []const u8, program: ?[]const u8 = null, code: u8 = 1, text: []const u8 }{
        .{ .args = &.{}, .text = "Usage:" },
        .{ .args = &.{"--help"}, .code = 0, .text = "Usage:" },
        .{ .args = &.{"bogus"}, .text = "unknown command 'bogus'" },
        .{ .args = &.{ "exec", "mul", "7", "6" }, .code = 0, .text = "execution: 42" },
        .{ .args = &.{ "exec", "div", "6", "3" }, .text = "unknown operation 'div'" },
        .{ .args = &.{ "exec", "mul", "6", "x" }, .text = "invalid integer argument 'x'" },
        .{ .args = &.{ "bench", "--count", "3" }, .text = "unknown option '--count'" },
        .{ .args = &.{ "run", "7", "--check" }, .program = "fn f(a) {\n ret a\n}\n", .code = 0, .text = "7\n" },
        .{ .args = &.{ "run", "1_0" }, .program = "fn f(a) {\n ret a\n}\n", .text = "invalid integer argument '1_0'" },
        .{ .args = &.{ "dump", "7" }, .program = "fn f(a) {\n ret a\n}\n", .text = "dump takes no arguments after the file" },
        .{ .args = &.{ "run", "1" }, .program = "fn f(a) {\n x = call nope(a)\n ret x\n}\n", .text = ":2: error: unknown function 'nope'" },
        .{ .args = &.{ "run", "1", "--check" }, .program = "fn f(a) {\nl:\n jmp l\n}\n", .text = "FuelExhausted" },
    };
    for (cases, 0..) |case, i| {
        const run = b.addRunArtifact(exe);
        for (case.args, 0..) |arg, k| {
            run.addArg(arg);
            if (k == 0) if (case.program) |text| run.addFileArg(files.add(b.fmt("case{d}.oir", .{i}), text));
        }
        run.expectExitCode(case.code);
        run.addCheck(if (case.code == 0) .{ .expect_stdout_match = case.text } else .{ .expect_stderr_match = case.text });
        test_step.dependOn(&run.step);
    }
}
