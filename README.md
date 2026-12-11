# clangd.wasm-thin

**clangd 21 in the browser — 36.9 MB instead of 121 MB.**

[clangd](https://clangd.llvm.org) normally runs as a native process next to your editor.
[guyutongxue/clangd-in-browser](https://github.com/guyutongxue/clangd-in-browser) showed that it
can also run *inside* the browser as a WebAssembly module with pthreads, and that gives you real
C++ IntelliSense — real clang diagnostics, completion, go-to-definition — with no server at all.

The catch is the payload: the upstream `build.sh` produces a **121 MB** wasm (90 MB in the
older releases), needs a **2 GiB** `SharedArrayBuffer` up front, and instruments the whole
module with **Asyncify** just to make `read(0, …)` block.

This repo is a build of the same clangd 21 that fixes all three (and trims dead headers and
code with `-Oz` + ThinLTO), without changing a single line of clang's behaviour:

| | upstream `build.sh` | **clangd.wasm-thin** |
| --- | --- | --- |
| `clangd.wasm` | 121 MB | **36.9 MB** (−70%) |
| `clangd.wasm` (gzip −9 / brotli −9) | 24.9 MiB / — | **9.8 MiB / 8.0 MiB** |
| initial memory | 2 GiB | **512 MiB** |
| demo: boot → first diagnostic | 630 ms → 3.9 s | **180 ms → 2.1 s** |
| Asyncify instrumentation | every function | **none** (JSPI) / **stdin-wait chain** (fallback) |

Both variants come out at the same size and speed, so the choice is only about engine support:
JSPI needs Chrome/Edge 137+, the scoped Asyncify build runs everywhere. Measured with
[the demo](#try-it) on 16 cores, headless Chrome, fresh profile; see
[docs/benchmarks.md](docs/benchmarks.md) for the methodology and the size breakdown.

## What is different

### 1. One copy of the standard library + Wasm-only builtin headers (data: 77.7 MB → 18.5 MB)

clangd needs the C++ headers at runtime, so the build embeds a sysroot into the module with
`--embed-file`. The released `wasi-sysroot` ships **five** copies of the same C++ headers, one
under each target triple, 85 MB in total. Upstream embeds the whole directory, putting ~78 MB of
duplicate header text into the wasm data segments.

This build stages only `include/wasm32-wasi` (12.8 MB of C/C++ headers) and prunes clang's
builtin resource headers (`lib/clang/21/include`, 7.65 MB / 272 files) down to the 35 generic
C/std headers plus `wasm_simd128.h` (201 KB), dropping x86/ARM/PPC/Hexagon/MIPS/RISC-V/GPU
intrinsics that cannot be used on `wasm32-wasi`. The wasm data segments drop from **77.7 MB**
to **18.5 MB**. Nothing reachable is lost: the flags clangd is configured with point at the
surviving copy.

### 2. `INITIAL_MEMORY` is 512 MiB, not 2 GiB (memory)

`ALLOW_MEMORY_GROWTH` is still enabled (up to 4 GiB), so clangd can grow as much as it needs —
but a device no longer has to reserve a 2 GiB `SharedArrayBuffer` before it can start. On a
phone that is the difference between "opens" and "the tab reloads".

### 3. JSPI — and scoped Asyncify for non-JSPI browsers (code: 43.1 MB → 18.3 MB)

clangd's `JSONTransport` does a blocking `read()` on stdin. In a browser there is nothing to
block on, so upstream patches clangd to call into JavaScript and resumes the wasm stack once
input arrives. Upstream uses un-scoped **Asyncify**, which rewrites *every function* in the
module into a resumable state machine — ~21 MB of extra code, plus a state-machine check on
every call.

- **JSPI** (`-sJSPI`, Chrome/Edge 137+): the engine suspends the wasm stack directly on a JS
  promise. The same [`patches/wait-stdin.patch`](patches/wait-stdin.patch) works unchanged, with
  zero instrumentation.
- **Scoped Asyncify** (`VARIANT=asyncify`, for Firefox/Safari and engines without JSPI): instead
  of instrumenting every function, the build passes `-sASYNCIFY_IGNORE_INDIRECT` and
  `-sASYNCIFY_ADD` limited to the synchronous stdin-wait call chain (`main` → `clangdMain` →
  `Transport::loop`). That brings the Asyncify build down to **36.9 MB** — within a few KB of
  JSPI — and to the same boot and analysis times.

### 4. `-Oz`, ThinLTO, and no clang-tidy static analyzer

- `MinSizeRel` is overridden from `-Os` to `-Oz` (matching `wasm-opt -Oz`), and
  `-DLLVM_ENABLE_LTO=Thin` enables cross-TU inlining and dead-code elimination (with
  `-Wl,--thinlto-cache-dir` so switching variants relinks in ~78 seconds).
- `-DCLANG_TIDY_ENABLE_STATIC_ANALYZER=OFF` pairs with `-DCLANG_ENABLE_STATIC_ANALYZER=OFF` so
  clang-tidy does not pull static analyzer libraries back into the link.

## Build

Requirements: Linux x86_64, ~8 GB of disk, `git cmake ninja python3 curl` (plus `ccache` if you
want fast rebuilds — auto-detected), and patience — a from-scratch build is ~30–40 minutes
(toolchain download + LLVM compile). Subsequent variant builds take ~1.5 minutes because they
reuse the ThinLTO bitcode objects and LTO cache.

```bash
./scripts/build.sh                    # JSPI build  -> public/wasm/jspi/
VARIANT=asyncify ./scripts/build.sh   # fallback    -> public/wasm/asyncify/
```

Useful environment variables:

| variable | default | meaning |
| --- | --- | --- |
| `JOBS` | `nproc` | parallel compile jobs |
| `ROOT` | `./.build` | toolchain + build tree (keep it between runs) |
| `VARIANT` | `jspi` | `jspi` or `asyncify` |
| `INITIAL_MEMORY` | `512MB` | `-sINITIAL_MEMORY` |
| `EMSDK_VER`, `WASI_SDK_VER`, `LLVM_VER` | see [scripts/config.sh](scripts/config.sh) | toolchain versions |

Output: `public/wasm/$VARIANT/clangd.js` (glue, ES module) + `clangd.wasm`.

> Keep the glue and the wasm together. The glue spawns pthread workers with
> `new URL("clangd.js", import.meta.url)`, so the pair must keep its file names — if you serve
> them from a CDN, content-hash the **directory**, not the file names, or a stale glue will be
> paired with a new wasm and blow up with `LinkError: Import #9 "env" "_abort_js"`.

## Try it

```bash
node demo/serve.mjs        # http://localhost:8080/demo/
```

The demo is deliberately editor-free: a textarea, a hand-written `initialize`/`didOpen`
conversation, and the diagnostics clangd publishes. It prints the boot time and the time to the
first diagnostic, so it doubles as a quick benchmark. If both variants are built it picks JSPI
when the engine supports it (`?variant=asyncify` forces the fallback).

`demo/serve.mjs` sends the headers clangd needs, and that part is not optional:
clangd is a pthread build, so the page must be `crossOriginIsolated`, which requires

```
Cross-Origin-Opener-Policy: same-origin
Cross-Origin-Embedder-Policy: require-corp
```

on every response (HTML, worker, wasm). Without them `SharedArrayBuffer` is unavailable and the
module cannot start.

## Using the wasm in your own page

```js
const { default: createModule } = await import('./wasm/jspi/clangd.js');

const module = await createModule({
  thisProgram: '/usr/bin/clangd',
  stdin,          // () => byte | null   — see demo/worker.mjs
  stdinReady,     // async () => {}      — resolves when stdin has data
  stdout,         // (byte) => void
  stderr,         // (byte) => void
  locateFile: (path) => new URL(`./wasm/jspi/${path}`, import.meta.url).href
});

// write your workspace into clangd's in-memory filesystem
module.FS.mkdirTree('/home/web_user/workspace');
module.FS.writeFile('/home/web_user/workspace/main.cpp', source);
module.FS.writeFile(
  '/home/web_user/.clangd',
  JSON.stringify({
    CompileFlags: {
      Add: [
        '-isystem/usr/include/wasm32-wasi/c++/v1',
        '-isystem/usr/include',
        '-isystem/usr/include/wasm32-wasi'
      ]
    }
  })
);

module.callMain([]);   // suspends at the first stdin read; the LSP loop is now live
```

Then speak LSP over `stdin`/`stdout` with `Content-Length` framing. `demo/worker.mjs` is a
complete, commented implementation of that bridge (~200 lines) — it also shows the one subtle
part: queue each JSON-RPC message as **three chunks** (header, blank line, body), otherwise a
suspended read can end up waiting for input that is already queued.

## Performance notes

- **Cold start is one preamble build.** Almost all of the 2.1 s is clangd preprocessing the
  five standard headers into an 11 MB PCH. clangd caches the preamble per file, so opening the
  file again is ~0.1 s; a host application can also warm it up while the page is idle.
- **Smaller code is not automatically faster here.** `-O2` makes the module bigger *and* slower
  (V8 spends its time on baseline compilation), but going below `-Os` costs a little latency:
  `-Oz` + ThinLTO saved 23% of the payload for ~10% slower cold start. The file is a tradeoff,
  not a free win. Numbers are in [docs/internals.md](docs/internals.md#negative-results).

## Limitations

- JSPI needs Chrome/Edge 137+. Use `VARIANT=asyncify` for everything else (same 36.9 MB size
  and matching runtime performance thanks to scoped Asyncify).
- The preamble cache is per session. Every page load re-parses the headers (see above).
- `crossOriginIsolated` is mandatory (pthreads ⇒ `SharedArrayBuffer`).
- One clangd per tab; there is no `SharedWorker` sharing yet.
- The embedded sysroot is `wasm32-wasi` only — this is a *hosted* C++ toolchain for the
  editor's benefit, not a way to compile programs to run inside the page.

## Prior art

- [guyutongxue/clangd-in-browser](https://github.com/guyutongxue/clangd-in-browser) — the
  project this builds on; its `build.sh` and `wait_stdin.patch` are the starting point, and its
  [write-up](https://zhuanlan.zhihu.com/p/680612294) is the best explanation of why clangd needs
  a real filesystem and threads in the first place.
- [ConorBobbleHat/clangd-wasm](https://github.com/ConorBobbleHat/clangd-wasm),
  [nokotan/vscode-clangd](https://github.com/nokotan/vscode-clangd) — earlier wasm ports.
- [soedirgo/llvm-wasm](https://github.com/soedirgo/llvm-wasm) — how to build LLVM for wasm at all.
- [clangd/vscode-clangd#723](https://github.com/clangd/vscode-clangd/issues/723) — the
  "90 MB is the only drawback" thread that motivated the size work here.

## License

MIT. `patches/wait-stdin.patch` is derived from clangd-in-browser (MIT, © 2024 Guyutongxue);
LLVM itself is Apache-2.0 with LLVM exceptions.
