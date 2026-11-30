# inkling-ikv

Pre-compiled `.ikv` KV-cache cartridges, instant multi-file stitching, and a live coding/document-search agent harness for **Thinking Machines' Inkling 2 Mini** (`inkling2_loop`), built on top of the engine in [`Hellblazer/erisinky`](https://github.com/Hellblazer/erisinky), a fork of [`Eriskii/erisinky`](https://github.com/Eriskii/erisinky), checked out as `../inkling-engine`.

- **Full write-up, interactive diagrams, and timelapse benchmarks:** [Pre-Processed KV Cartridges & Sparse Paging (`eriskii.net/research/inkling-ikv`)](https://eriskii.net/research/inkling-ikv)

Compile source files or document archives **once** (offline or while the GPU is idle) into content-hashed, 4 KiB-aligned `IKV1` cartridges on disk, then stitch whole files or arbitrary `sed`/`head`/`tail`/`cat` line ranges directly into live KV context in milliseconds — skipping full prompt prefill.

## When to Use What

| Goal | Command | Notes |
|---|---|---|
| **Coding agent on a real repo** *(recommended)* | `inkling-ikv tui --dir <repo> --sparse -c 262144 --pool-bits 4 --kv-bits 4 --effort 0.1` | `WHT-KV4` end-to-end (`M9`): `4.5×–54×` faster file reads, zero attribution blur (`6.0/6`), Seatbelt shell sandbox on by default. |
| **Multi-file document search (read-only)** | `inkling-ikv tui --dir <docs> --sparse -c 262016 --pool-bits 4 --kv-bits 4 --notools` | Exposes only `list_files` + `read_file`. Ingested 20 full essays (`118.1K` tok) in `9.35 s` (`25.5×` faster/byte than Sparse raw; `410 ms` vs `40.7 s` on a 42K-token glossary). |
| **Disk-tight archive / fast gist** | Add `--kv-bits 3` (keep `--pool-bits 4`) | `WHT-K3V2` on disk (`5.25 KiB/tok`, `6.10×` compression). Faster & 35% smaller on SSD, with softer verbatim proper-noun recall (`78/100` vs `89/100` on `KV4`). |
| **Short cold session (`< 70K`) without `.ikv`** | `inkling-ikv tui --dense -c 128000 --no-ikv` | Dense FP16 wins raw prefill & decode under ~70K when no cartridges exist. |
| **One-shot cartridge Q&A** | `inkling-ikv pack` + `inkling-ikv read --ikv a.ikv,b.ikv -p "..."` | Mounts and stitches standalone files behind any `--system` prompt at `seam = 0`. |

**Defaults & pitfalls:**
- Keep **`--pool-bits 4`** (live `WHT-KV4` pool) whenever mounting `.ikv` cartridges — `--pool-bits 3` double-quantizes 2-bit Values (`16.3×` worse slice KL).
- Keep **`--temp 1.0`** (Inkling's default) for agent loops; `--greedy` (`--temp 0`) tends to loop on overlapping slices and scored worst in `matrix_v2`.
- Keep **`--seam 0`** (cartridges strip an 8-token BOS sink prefix offline, halving blind stitch KL to `0.015`).

## Storage Codecs (`--kv-bits`)

| Flag | Codec | Bytes / Token (Global) | Compression vs FP16 | Best For |
|---|---|---:|---:|---|
| `--kv-bits 4` | `WHT_KV4` | `8.25 KiB/tok` | `3.88×` | **Recommended** for coding agents & exact entity/quote search (`M9`) |
| `--kv-bits 3` *(CLI default)* | `WHT_K3V2` | `5.25 KiB/tok` | **`6.10×`** | Archival disk savings & fast topical browsing (`M3`) |
| `--kv-bits 16` | `FP16` | `32.0 KiB/tok` | `1.00×` | Bit-exact roundtrip verification |

## Build & Usage

Requires macOS on Apple Silicon with Metal 4, Rust 1.95.0 (`rust-toolchain.toml` pins it), and a sibling checkout of `Hellblazer/erisinky` at `../inkling-engine`. The upstream `Eriskii/erisinky` does not build this crate: the TUI worker and the `.ikv` stitch helpers call the Result-returning waits (`CmdBufWait::wait_check`, `metal::wait_mode`, `Engine::wait_step_check`, `CmdLog::check_final`, and the `*_checked` calls on `Kv256kPool`) that the fork added. The oldest fork commit this crate builds against is `a10052b` (`Sampler::sample` returns an `Option`, `Engine::hgemm()` and `quad_hgemm()` are methods, and the dev-dependency turns on its `test-inject` feature); use the fork's `main`.

The failure-injection tests load the model and are `#[ignore]`d. Run them one at a time with the GGUF path in `INKLING_GGUF`. The `m5_` ones need the sparse backend (the M5 fp16 tensor path), so skip them on an M1 to M4:

```sh
INKLING_GGUF=<path>/Inkling-2-Mini-Q4_K_M.gguf cargo +1.95.0 test --release --locked -- --ignored --test-threads=1 --skip m5_ engine_failure_tests
```

```sh
git clone https://github.com/Hellblazer/erisinky ../inkling-engine
```

```sh
cargo build --release

# Interactive coding agent (live .shadow-ikv/ idle compiler + Seatbelt sandbox)
./target/release/inkling-ikv tui --dir /path/to/repo --sparse -c 262144 --pool-bits 4 --kv-bits 4

# Read-only document search (--notools: list_files + read_file only)
./target/release/inkling-ikv tui --dir /path/to/docs --sparse -c 262016 --pool-bits 4 --kv-bits 4 --notools

# Pack, inspect, and query standalone .ikv cartridges
./target/release/inkling-ikv pack -i ../inkling-engine/src/engine.rs -o engine.ikv --kv-bits 4
./target/release/inkling-ikv inspect engine.ikv
./target/release/inkling-ikv read --ikv engine.ikv,session.ikv -p "How does KV reservation work?"

# Verification & benchmarks
./target/release/inkling-ikv check -n 32 -c 8192
./target/release/inkling-ikv task-bench --effort 0.1 --with-kv4
```

### GPU memory on 24 GB machines

On a 24 GB Apple Silicon machine at the default GPU wired limit, `inkling-ikv check` (and other large runs, such as `task-bench` or a long `-c`) can exceed the GPU working set. The run then stops with a Metal out-of-memory error (`Insufficient Memory ... code 8`) instead of producing wrong output. Raise the limit for the run, or reduce `-c`:

```sh
sudo sysctl iogpu.wired_limit_mb=20480   # example: 20 GB for the GPU
./target/release/inkling-ikv check -n 32 -c 8192
sudo sysctl iogpu.wired_limit_mb=0       # back to the default (a reboot also resets it)
```

A run that stops this way ends without cleanup. The next `check` removes the leftover `/tmp/inkling_ikv_test_<pid>_*.ikv` files of processes that no longer exist, and the next `task-bench` does the same for its `/tmp/inkling_tb_<pid>_*.ikv` files. `task-bench` also keeps `--json` current after every finished run (`"complete": false` until the last task is done) when the target is a regular file or does not exist yet. A target that cannot be replaced (a symlink, `/dev/stdout`, a fifo) gets one document, written at the end.

### TUI Harness Commands & Options

Interactive slash commands: `/help`, `/tokens` (Dual Token Telemetry), `/shadow` (`.shadow-ikv/` status), `/pack-now`, `/mount <path>`, `/sparse`, `/dense`, `/sandbox [on|off]`, `/effort <f>`, `/temp <f>`, `/transcript`, `/clear`, `/quit`.

| Option | Description |
|---|---|
| `--dir PATH` / `--shadow PATH` | Workspace root & `.shadow-ikv/` cache path |
| `--sparse` / `--dense` | Live KV backend (`Kv256k-Sparse` 256K default vs. Dense FP16) |
| `--kv-bits 3\|4\|16` / `--pool-bits 3\|4` | On-disk `.ikv` codec & live sparse RAM pool codec (default pool `4`) |
| `--notools` | Read-only mode: expose only `list_files` and `read_file` |
| `--no-ikv` / `--no-slice-ikv` / `--no-shadow` | Control ablations: disable `.ikv`, disable `sed`/`head`/`tail` slicing, or pause background packing |
| `--sandbox` / `--no-sandbox` | macOS Seatbelt workdir-only no-net shell jail (default ON) |
| `--effort F` / `--temp T` / `--greedy` | Reasoning effort (TUI default `0.1`) and sampling temperature (TUI default `1.0`) |
| `-c, --ctx N` / `-n N` / `--plain` | Context ceiling, max tokens per turn, and line-based non-TUI REPL |

## Benchmarks Summary (Apple M5 Pro, 48 GB)

- **Multi-file Rust coding (`matrix_v2`):** `M3` finished fastest overall (`366.4 s` vs `467.7 s` Sparse control / `402.3 s` Dense control; `54×` faster 3-file read); `M9` (`WHT-KV4` end-to-end) achieved the lowest TTFT (`24.9 s`) and a clean `6.0/6` zero-warning patch.
- **Multi-file `--notools` document search (47-file Ziz archive):** `M9` read 20 files (`118.1K` tok) in `9.35 s` total wait (`25.5×` faster/byte than Sparse control `M4`, `12.5×` faster/byte than Dense control `M2`) with `A- (89/100)` factual accuracy; `M3` finished in `143.7 s` (`5.90 s` read wait, `B- 78/100`).
- **Hybrid `sed` / `tail` slicing:** EOF `tail` ran `8.9×` faster on dense (`KL 0.014`, `16/16` argmax); mid-file `sed` ran `3.04×` faster (`KL 0.020`, `16/16` argmax; `75.5K` tok across 25 live slices in `1.21 s`).
- **25-task multi-hop eval:** Sparse + CoT (`effort=0.1`) hit **`25/25 (100%)`**; blind `K3V2` `.ikv` hit `14/15` on real code at `29.7×` faster TTFT.

## License

Licensed under the **GNU General Public License v3.0 or later (`GPL-3.0-or-later`)** — Copyright (C) 2026 Eris. See [LICENSE](LICENSE) for the full text.

This license covers the source code only; Inkling 2 Mini model weights are not included in this repository and remain under their own terms.
