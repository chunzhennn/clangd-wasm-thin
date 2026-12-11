# Internals

What changed relative to [clangd-in-browser](https://github.com/guyutongxue/clangd-in-browser),
why it is safe, and what did **not** work.

## 1. Sysroot and builtin header pruning

clangd resolves `#include <vector>` through a sysroot embedded in the module with
`--embed-file`. The released `wasi-sysroot` ships the same C++ headers five times, once per
target directory (`wasm32-wasi`, `wasm32-wasi-threads`, `wasm32-wasip1`,
`wasm32-wasip1-threads`, `wasm32-wasip2`) — 85 MB of text. Upstream embeds all of it, so all of
it becomes wasm data segments that the module loader parses at startup.

Only one copy is reachable, because clangd's `.clangd` file adds

```
-isystem/usr/include/wasm32-wasi/c++/v1
-isystem/usr/include
-isystem/usr/include/wasm32-wasi
```

so this build stages only `include/wasm32-wasi` (12.8 MB).

The other half is clang's own resource directory (`lib/clang/21/include`), which is a flat mix of
generic C/std headers and target intrinsics: x86 AVX/AVX-512/SSE, ARM NEON/SVE, PowerPC AltiVec,
Hexagon, MIPS, LoongArch, RISC-V, OpenCL, HLSL, CUDA/HIP. On `wasm32-wasi` none of those can be
included by anything, so they are simply dead weight — 7.65 MB of the directory is intrinsics, and
only the 35 generic headers (`stddef.h`, `stdarg.h`, `stdint.h`, `limits.h`, `float.h`,
`stdatomic.h`, …, plus `wasm_simd128.h`) are kept.

The data segments drop from 77.7 MB to 18.5 MB. Nothing reachable becomes unavailable: the
surviving tree matches the `-isystem` paths and the target's own builtin headers.

## 2. Memory

`-sINITIAL_MEMORY=512MB` (upstream: `2GB`) with `-sALLOW_MEMORY_GROWTH -sMAXIMUM_MEMORY=4GB`.
The module imports its memory (pthreads), so the host page has to provide a `SharedArrayBuffer` of
at least the declared initial size at instantiation time. 512 MiB is enough for clangd to start and
index a small workspace, and the heap grows on demand afterwards; 2 GiB up front is a hard
requirement that many devices cannot satisfy.

## 3. JSPI — and scoped Asyncify

`patches/wait-stdin.patch` turns clangd's blocking read into

```c
EM_ASYNC_JS(void, waitForStdin, (), { await Module.stdinReady(); })
```

which Emscripten implements in one of two ways:

- **JSPI** (`-sJSPI`, Emscripten maps it to `ASYNCIFY=2`): the engine itself can suspend a wasm
  stack on a JS promise. No instrumentation, no unwind buffer, nothing added to the hot path.
  Supported in Chrome/Edge 137+.
- **Asyncify** (`-sASYNCIFY`): the module is rewritten into a resumable state machine. Plain
  `-sASYNCIFY` does this to *every* function, because it conservatively assumes an indirect call
  could reach `waitForStdin()` from anywhere — that is the ~21 MB of extra code (43 MB code
  section) and the reason the unscoped build is slower on every request.

In clangd, `waitForStdin()` is only ever reached on one synchronous call chain:

```
main -> clangdMain -> ClangdLSPServer::run -> (PathMappingTransport::loop ->) JSONTransport::loop -> readLine -> waitForStdin
```

so `VARIANT=asyncify` adds `-sASYNCIFY_IGNORE_INDIRECT` and
`-sASYNCIFY_ADD='["main","*clangdMain*","*PathMappingTransport::loop*"]'` to instrument just
that chain. Under ThinLTO `clangdMain` and `ClangdLSPServer::run` are inlined into `main` (which
appears as `main`, not `__main_argc_argv`, in the wasm names section), so listing `"main"` is
essential; the wildcard entries keep it working when inlining differs between builds.

The scoped build lands within a few KB of JSPI in size and at the same boot and analysis times,
so it is a real fallback for engines without JSPI rather than a compromise.

## 4. `-Oz`, ThinLTO, and no clang-tidy static analyzer

- **Compile with `-Oz` and ThinLTO.** CMake's `MinSizeRel` passes `-Os`; overriding
  `CMAKE_C_FLAGS_MINSIZEREL`/`CMAKE_CXX_FLAGS_MINSIZEREL` to `"-Oz -DNDEBUG"` and enabling
  `-DLLVM_ENABLE_LTO=Thin` lets LLVM deduplicate and inline across translation units while
  optimizing for size. `-Wl,--thinlto-cache-dir=$BUILD/lto.cache` caches backend codegen, so
  switching variants relinks instead of recompiling.
- **`-DCLANG_TIDY_ENABLE_STATIC_ANALYZER=OFF`.** Setting only
  `-DCLANG_ENABLE_STATIC_ANALYZER=OFF` is not enough: clang-tidy checks its own CMake option and
  still pulls the static analyzer libraries into the link.

## 5. Smaller details

- `-sASSERTIONS` off (upstream leaves it on; it is a debugging aid).
- `-sSTACK_SIZE=256kB`, `-sPTHREAD_POOL_SIZE='Math.max(navigator.hardwareConcurrency, 8)'`
  (unchanged from upstream).
- `ccache` is wired into CMake (`CMAKE_{C,CXX}_COMPILER_LAUNCHER`) in both build scripts when it
  is installed.
- `scripts/03-optimize.sh` reports raw, gzip-9 and Brotli-9 sizes after the final `wasm-opt -Oz`.
- The glue and the wasm keep their file names (the glue spawns pthread workers with
  `new URL("clangd.js", import.meta.url)`); hash the directory if you need cache busting.

## Negative results

Things that sound like optimizations and are not, in this workload.

### `Release` (`-O2`) instead of `-Os`

A `-O2` build of the same clangd is both bigger (61 MB) and slower on the first analysis (3.4 s
instead of 2.6 s): V8 spends its time on baseline compilation and instruction cache, and a parser
that is dominated by template instantiation does not get that back from better codegen.

But the trend does not continue downwards either: `-Oz` + ThinLTO (36.9 MB) is a little slower on
cold start than `-Os` (48 MB), so at that point it is a size/latency tradeoff, not a free win.

### `wasm-opt -O3` instead of `-Oz`

Same build, different final pass: no faster, occasionally slower. Stick with `-Oz`.

### `--background-index=0`

clangd's background indexer starts right after the preamble ("Indexing c++23 standard library…").
Disabling it changed nothing measurable in the first diagnostic or in edits, so it stays on.

### `-sPROXY_TO_PTHREAD`

Idea: run `main()` on a pthread so the worker's JS main thread stays free. It breaks this
integration: the `FS.streams[0]` override that provides stdin is installed on the JS main thread's
filesystem, and the pthread that actually runs `clangd` has its own FS instance, so clangd sees no
input and dies with `Transport error: I/O error` right after `initialize`.

### Dropping the async stdin bridge entirely (SharedArrayBuffer + `Atomics.wait`)

Idea: let the worker really block on a `SharedArrayBuffer` ring buffer, with no JSPI and no
Asyncify. The build works and clangd starts, but every request then stalls for ~20 s: once
`main()` parks in `Atomics.wait`, the worker's JS main thread never returns to its event loop, and
Emscripten's cross-thread machinery (mailbox wake-ups, `Atomics.waitAsync`, `_proc_exit`
proxying) needs it. Use JSPI, or scoped Asyncify where JSPI is unavailable.

## Build system notes

- Two passes are unavoidable: pass 1 builds only the `clang-resource-headers` target to produce
  `build/lib/clang/21/include`, which must exist *before* the pass 2 `--embed-file` link.
- Switching `VARIANT` relinks using the cached ThinLTO backend artifacts (`$BUILD/lto.cache`)
  instead of recompiling.
- `ROOT` holds emsdk, wasi-sysroot, LLVM sources, the native tablegens, the build tree, the
  ThinLTO cache and Binaryen.
