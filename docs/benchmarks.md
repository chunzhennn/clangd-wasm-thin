# Benchmarks

## Setup

| | |
| --- | --- |
| CPU | 16 cores, 26 GB RAM, no other load |
| Browser | headless Chrome, fresh profile per run (no HTTP or V8 code cache) |
| Harness | [the demo](../demo/serve.mjs): `didOpen` a `main.cpp` that includes `<iostream> <string> <vector> <map> <algorithm>`, wait for the first `publishDiagnostics` |
| Measurement | `performance.now()` in the page, wall clock |
| Served from | localhost, so the numbers are instantiation + clangd, not network |

Everything below is a same-harness comparison: the three builds are dropped into the same
`public/wasm/` directories and measured by the same run, one at a time.

## Results

| | upstream `build.sh` | **this repo, JSPI** | **this repo, scoped Asyncify** |
| --- | --- | --- | --- |
| `clangd.wasm` | 121 MB | **36.9 MB** | **36.9 MB** |
| gzip −9 / brotli −9 | 24.9 MiB / — | **9.8 MiB / 8.0 MiB** | **9.8 MiB / 8.0 MiB** |
| `data` section | 77.7 MB | **18.5 MB** | **18.5 MB** |
| `code` section | 43.1 MB | **18.3 MB** | **18.3 MB** |
| `INITIAL_MEMORY` | 2 GiB | 512 MiB | 512 MiB |
| boot (`clangd ready`) | 630 ms | **180 ms** | **180 ms** |
| first diagnostic | 3.9 s | **2.1 s** | **2.1 s** |

The two variants are within a few KB of each other and identical in timing — scoped Asyncify is
not a slower fallback, it is the same build with a different suspend mechanism.

## Where the 121 MB went

```
121.0 MB  upstream build
 −46.7 MB  one copy of the sysroot instead of five, and no -sASSERTIONS
 − 5.2 MB  wasm-opt -Oz over the linked module
          = 69.1 MB  (un-scoped Asyncify)
 −21.1 MB  JSPI instead of un-scoped Asyncify
          = 48.0 MB  (JSPI, -Os, the whole clang builtin header directory)
 − 7.4 MB  only the Wasm builtin headers (272 files -> 35)
 − 2.1 MB  -Oz + ThinLTO instead of -Os (40.6 MB -> 38.5 MB)
 − 1.6 MB  the final wasm-opt -Oz pass (38.5 MB -> 36.9 MB)
          = 36.9 MB  (both variants)
```

## The first diagnostic is one preamble build

Of the 2.1 s, roughly 1.9 s is clangd preprocessing the five headers into an 11 MB PCH. Reopening
the same file takes about 0.1 s because clangd caches the preamble per file, so the cost is paid
once per file and not per edit.

## Reproducing

```bash
./scripts/build.sh && node demo/serve.mjs
# open http://localhost:8080/demo/, press "Analyze"
# log: "boot: 180 ms | first diagnostics: 2100 ms"
```

The demo prints both numbers; swap the payload under `public/wasm/` to compare another build.
