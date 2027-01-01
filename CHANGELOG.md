# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [0.3.2] - 2027-01-02

### Fixed
- AArch64: a program with more than 1 MiB of machine code, which the IR limit of 65536 instructions allows, failed to compile with `BranchOutOfRange` when a conditional branch crossed it. Such programs are now compiled with longer branches. Code of programs that compiled before is unchanged.

## [0.3.1] - 2026-12-24

### Fixed
- Parse errors printed garbage instead of the offending name: the message was written after the source text had been freed.
- `run --check` hung on a program that never ends. The interpreter now runs first and reports `FuelExhausted`.
- `exec` ran `add` for an unknown operation and used 40 and 2 for arguments that were missing or not numbers. All of these are errors now, and the result goes to stdout instead of stderr.
- An unknown command, or none, exited with 0. Options a command does not use (`run --seed`, `dump --interp`) and extra arguments to `dump` and `exec` were ignored. Output that could not be written was not reported. All exit with 1 now.
- `1_0` was read as 10, and a negative hex literal outside the 64-bit range wrapped around. Both are errors.
- Running out of memory during liveness analysis, constant folding or interval building leaked memory.
- `emitter.Buffer` silently dropped bytes past its 4096-byte capacity, so truncated code could be run. `Buffer.finished` returns `error.CodeTooLarge` in that case. The engine behind `exec` also rejects empty code.

### Added
- Tests that fail every allocation in turn, and tests of the command line (messages and exit codes), both part of `zig build test`.

### Changed
- The README performance figures were measured again.

## [0.3.0] - 2026-12-22

### Added
- `exec_mem.CodePool`: executable chunks that stay mapped and are handed out as blocks, so loading a function maps nothing. W^X is kept: `MAP_JIT` with per-thread write toggling on macOS/AArch64; page-granular blocks switched RW then RX with `mprotect` elsewhere, so other blocks are never writable. Freed blocks are coalesced, reused lowest address first, and trap-filled on `map_jit`.
- `compiler.PooledFunction` and `compiler.jitPooled` load compiled code into a pool. `ExecMemory`, `JitFunction` and `jit` are unchanged.
- `bench` reports `pooled_compile_us`, `load_us` and `pooled_load_us`. On an Apple Silicon Mac (ReleaseFast) compile + load went from about 14 us to about 5 us, and load + unload of 64 bytes from about 6.4-7.9 us (fresh mapping) to about 0.42 us (pool).

### Fixed
- `ExecMemory.reserve` panicked with an integer overflow on capacities near `maxInt(usize)` (page rounding). It now returns `error.CodeTooLarge` for anything above 1 GiB (`exec_mem.max_capacity`).

## [0.2.0] - 2026-11-20

### Added
- Integer IR with labels, jumps, compare-and-branch, comparisons, shifts, bitwise operations and calls to host functions (up to six arguments), plus a structural verifier and a liveness-based use-before-definition check.
- Optimizer: constant folding with algebraic simplification, copy propagation, branch folding, unreachable code removal, jump and label cleanup, and dead-code elimination, iterated to a fixed point.
- Linear-scan register allocator with separate read/write positions, call-aware register classes (callee-saved registers for values live across calls), spilling of the furthest-ending interval, stack slot reuse and an allocation verifier.
- x86_64 (System V) and AArch64 (AAPCS64) code generators with stack frames, spill slots, callee-saved register handling, branch patching and parallel-move resolution for parameters and call arguments. Either target can be generated on any host.
- W^X executable memory: `MAP_JIT` with `pthread_jit_write_protect_np` and `sys_icache_invalidate` on macOS/AArch64; checked `mprotect` RW to RX elsewhere, with `__clear_cache` on AArch64.
- Reference interpreter with a fuel limit.
- Text IR parser with line-numbered diagnostics and literal operands.
- CLI subcommands: `run` (with `--check`, `--interp`, `--no-opt`, `--regs`), `dump` (disassembly-style listing for either target with register assignments), `fuzz` (differential testing, `--json`), `bench --json`, and `version`.
- Example programs in `examples/`.
- Tests: golden encodings for both instruction sets (cross-checked against `llvm-mc`), live page-protection checks, parser hostile-input tests, allocator verification under every register limit, and a differential test comparing interpreter, optimized interpreter and native code on random programs.

### Changed
- `JitEngine` now uses the W^X executable memory layer: protection changes are checked, the instruction cache is synchronized, and `loadCode` can be called more than once.
- `bench` reports compile-and-load time and JIT versus interpreter loop throughput in addition to call overhead.

### Fixed
- CI now pins `mlugg/setup-zig` to an existing commit (v2.2.1) and also runs ReleaseSafe tests, the example programs, the fuzzer and an aarch64-linux cross build.

## [0.1.0] - 2026-11-08

### Added
- Initial release of Obsidian: Dual-Target (x86_64 / AArch64) Micro-JIT Engine in Zig.
- Machine code emitter supporting arithmetic, immediate loads, and register operations for x86_64 and AArch64.
- Portable executable memory allocator using mmap and page-aligned mprotect.
- Native invocation harness achieving ~2.31 nanoseconds per JIT call.
- Comprehensive unit test suite covering instruction encoding and native function invocation.
