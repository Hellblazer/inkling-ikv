# lethe

Pre-compiled `.ikv` KV-cache cartridges, multi-file stitching, and a coding and document-search agent harness for Thinking Machines' Inkling 2 Mini (`inkling2_loop`) on Apple Silicon. It builds on the [`phlegethon`](https://github.com/Hellblazer/phlegethon) Metal engine.

Source files or document archives are compiled once, offline or while the GPU is idle, into content-hashed, 4 KiB-aligned `IKV1` cartridges on disk. A cartridge, or a `sed`/`head`/`tail`/`cat` line range of one, is then stitched into live KV context without prefilling the file again. The name is the river of forgetting, on the grounds that the tool exists so the model does not have to forget what it already read.

## Origin

This is a fork of [`Eriskii/inkling-ikv`](https://github.com/Eriskii/inkling-ikv) by Eris. The design, the `.ikv` format, the harness and the benchmarks are upstream's work; the full write-up is at [eriskii.net/research/inkling-ikv](https://eriskii.net/research/inkling-ikv). Copyright (C) 2026 Eris (upstream work). Changes in this fork: Copyright (C) 2026 Hal Hildebrand. Both under GPL-3.0-or-later; see [LICENSE](LICENSE) and [NOTICE](NOTICE). To follow upstream, add it as a remote (`git remote add upstream https://github.com/Eriskii/inkling-ikv`) and merge by hand; changes made here are not sent back to it.

What this fork adds:

- GPU failures are returned, not aborted. The TUI worker and the `.ikv` stitch helpers use the Result-returning waits of `phlegethon`, so a failed Metal command buffer is reported on the turn, and the TUI refuses further turns until `/clear`.
- Failure-injection tests that run against a real engine and make the n-th checked wait fail (see Tests).
- Type and lint guards in place of source-text pins: `clippy.toml` bans the aborting calls and `tests/no_raw_msg_send.rs` keeps `msg_send!` out of `src/`.
- `check` and `task-bench` remove the `/tmp` cartridge files that a crashed earlier run left behind, and `task-bench --json` is kept current after every task.

The package and binary are `lethe`. Model names, the `.ikv` extension and the `INKLING_*` environment variables keep their names, since they name the model and the format.

## Build

Requires macOS on Apple Silicon with Metal 4, Rust 1.95.0 (`rust-toolchain.toml` pins it), and a sibling checkout of `phlegethon` at `../phlegethon`:

```sh
git clone https://github.com/Hellblazer/phlegethon ../phlegethon
cargo +1.95.0 build --release --locked
```

Upstream's engine, [`Eriskii/erisinky`](https://github.com/Eriskii/erisinky), does not build this crate: the TUI worker and the stitch helpers call waits that return a `Result` (`CmdBufWait::wait_check`, `metal::wait_mode`, `Engine::wait_step_check`, `CmdLog::check_final`, and the `*_checked` calls on `Kv256kPool`), and the dev-dependency turns on the `test-inject` feature. Both come from the `phlegethon` fork. lethe needs `phlegethon` `main` at or after the commit that renamed the crate to `phlegethon`.

## Download a release

Each [release](https://github.com/Hellblazer/lethe/releases) has three files:

| File | What it is |
|---|---|
| `lethe` | The binary, for Apple Silicon. CI builds it on a Mac mini from the tagged commit. |
| `SHA256SUMS` | The sha256 of the binary. |
| `build-facts.json` | The lethe and phlegethon commits, the Rust toolchain and the build flags. |

The binary needs the same system as a source build: macOS on Apple Silicon with Metal 4.

1. Download the three files into one directory.
2. Check the hash. The command must print `lethe: OK`.
   ```sh
   shasum -a 256 -c SHA256SUMS
   ```
3. The binary is not signed with an Apple Developer ID and is not notarized, so macOS blocks it after a browser download. Remove the download flag and make the file executable:
   ```sh
   xattr -d com.apple.quarantine lethe
   chmod +x lethe
   ```
4. Get the model. The release does not contain it. lethe works with Inkling 2 Mini GGUF files; the default is LM Studio's `Inkling-2-Mini-Q4_K_M.gguf` (see Usage), and `-m` takes another path.
5. Run it as in [Usage](#usage), with `./lethe` in place of `./target/release/lethe`.

If launchd or another background job starts `lethe` and the model or the files it reads are on an external disk, give the binary Full Disk Access first (System Settings, Privacy & Security, Full Disk Access). Without it, the first read can wait without an error. macOS records the grant against the binary's path, so a copy in a new place needs its own grant.

## Usage

```sh
# Interactive coding agent (live .shadow-ikv/ idle compiler + Seatbelt sandbox)
./target/release/lethe tui --dir /path/to/repo --sparse -c 262144 --pool-bits 4 --kv-bits 4

# Read-only document search (--notools: list_files + read_file only)
./target/release/lethe tui --dir /path/to/docs --sparse -c 262016 --pool-bits 4 --kv-bits 4 --notools

# Pack, inspect, and query standalone .ikv cartridges
./target/release/lethe pack -i ../phlegethon/src/engine.rs -o engine.ikv --kv-bits 4
./target/release/lethe inspect engine.ikv
./target/release/lethe read --ikv engine.ikv,session.ikv -p "How does KV reservation work?"

# Verification and benchmarks
./target/release/lethe check -n 32 -c 8192
./target/release/lethe task-bench --effort 0.1 --with-kv4
```

The model defaults to LM Studio's `Inkling-2-Mini-Q4_K_M.gguf`; `-m` takes another path. `lethe --help` lists every command.

Which mode to use, as upstream recommends it for a 48 GB M5 Pro (the measurements behind it are in the last section; they have not been repeated here):

| Goal | Command |
|---|---|
| Coding agent on a repository | `tui --dir <repo> --sparse -c 262144 --pool-bits 4 --kv-bits 4 --effort 0.1` |
| Read-only document search | `tui --dir <docs> --sparse -c 262016 --pool-bits 4 --kv-bits 4 --notools` |
| Smaller cartridges on disk | the same, with `--kv-bits 3` and `--pool-bits 4` kept |
| Short cold session, no cartridges (upstream measured dense ahead below about 70K tokens) | `tui --dense -c 128000 --no-ikv` |
| One-shot question over cartridges | `pack`, then `read --ikv a.ikv,b.ikv -p "..."` |

Upstream's advice: keep `--pool-bits 4` whenever cartridges are mounted (`--pool-bits 3` quantizes the 2-bit values a second time; upstream measured the slice KL `16.3x` worse), keep `--temp 1.0`, the model's default, for agent loops (upstream saw greedy decoding loop on overlapping slices), and keep `--seam 0`, because cartridges strip an 8-token BOS sink prefix offline.

### Storage codecs (`--kv-bits`)

| Flag | Codec | Bytes per token (global) | Compression vs FP16 |
|---|---|---:|---:|
| `--kv-bits 4` | `WHT_KV4` | `8.25 KiB` | `3.88x` |
| `--kv-bits 3` (default) | `WHT_K3V2` | `5.25 KiB` | `6.10x` |
| `--kv-bits 16` | `FP16` | `32.0 KiB` | `1.00x` |

### TUI commands and options

Slash commands: `/help`, `/tokens` (dual token telemetry), `/shadow` (`.shadow-ikv/` status), `/pack-now`, `/mount <path>`, `/sparse`, `/dense`, `/sandbox [on|off]`, `/effort <f>`, `/temp <f>`, `/transcript`, `/clear`, `/quit`.

| Option | Description |
|---|---|
| `--dir PATH` / `--shadow PATH` | Workspace root and `.shadow-ikv/` cache path |
| `--sparse` / `--dense` | Live KV backend: `Kv256k-Sparse` (256K, default) or dense FP16 |
| `--kv-bits 3\|4\|16` / `--pool-bits 3\|4` | On-disk `.ikv` codec and live sparse pool codec (pool default `4`) |
| `--notools` | Read-only mode: only `list_files` and `read_file` |
| `--no-ikv` / `--no-slice-ikv` / `--no-shadow` | Ablations: no `.ikv`, no `sed`/`head`/`tail` slicing, no background packing |
| `--sandbox` / `--no-sandbox` | macOS Seatbelt shell jail, workdir only and no network (default on) |
| `--effort F` / `--temp T` / `--greedy` | Reasoning effort (TUI default `0.1`) and sampling temperature (TUI default `1.0`) |
| `-c, --ctx N` / `-n N` / `--plain` | Context ceiling, max tokens per turn, and a line-based REPL instead of the TUI |

### GPU memory on 24 GB machines

On a 24 GB Apple Silicon machine the GPU can use about 17.8 GiB by default, and the model takes 16.3 GiB. At that limit `lethe check -c 8192` and `task-bench` run out of memory: the run stops with a Metal out-of-memory error (`Insufficient Memory ... code 8`) instead of producing wrong output. Raise the limit to 20 GB for the run and keep the context at 49152 tokens or less. That is what `perf/results/hellmini-2026-12-01-wired20480*` ran on a 24 GB M5 Pro:

```sh
sudo sysctl iogpu.wired_limit_mb=20480   # example: 20 GB for the GPU
./target/release/lethe check -n 32 -c 8192
sudo sysctl iogpu.wired_limit_mb=0       # back to the default (a reboot also resets it)
```

A run that stops this way ends without cleanup. The next `check` removes the leftover `/tmp/lethe_test_<pid>_*.ikv` files of processes that no longer exist, and the next `task-bench` does the same for its `/tmp/lethe_tb_<pid>_*.ikv` files. `task-bench` also keeps `--json` current after every finished task (`"complete": false` until the last one is done) when the target is a regular file or does not exist yet. A target that cannot be replaced (a symlink, `/dev/stdout`, a fifo) gets one document, written at the end.

## Tests

```sh
cargo +1.95.0 test --release --locked
cargo +1.95.0 clippy --release --locked --all-targets
```

The failure-injection tests load the model and are `#[ignore]`d. Run them one at a time with the GGUF path in `INKLING_GGUF`. The `m5_` ones need the sparse backend (the M5 fp16 tensor path), so skip them on an M1 to M4:

```sh
INKLING_GGUF=<path>/Inkling-2-Mini-Q4_K_M.gguf cargo +1.95.0 test --release --locked -- --ignored --test-threads=1 --skip m5_ engine_failure_tests
```

## Related repositories

- [`Hellblazer/phlegethon`](https://github.com/Hellblazer/phlegethon): the Metal engine this tool links against, a fork of `Eriskii/erisinky`.
- [`Hellblazer/qwen-coprocessor-stack`](https://github.com/Hellblazer/qwen-coprocessor-stack): carries the review and test work for both forks and can serve the engine as an optional local backend. `lethe` is not part of that serving path.

## Measurements

Ours, with `Inkling-2-Mini-Q4_K_M.gguf` (sha256 `dac3702a…`), lethe `3b2802c` and phlegethon `f9819cb`, on two Macs: an M4 Max with 128 GB and an M5 Pro with 24 GB. Each number comes from 3 runs of `tools/perf-record.sh` (medians for times). The raw logs, the commands and the machine facts are in `perf/results/`.

The two Macs differ in memory as well as chip, and that changes the numbers. On the 24 GB M5 Pro both `check` and `task-bench` need the GPU memory limit raised (see [GPU memory on 24 GB machines](#gpu-memory-on-24-gb-machines)); the M5 Pro numbers below were taken with `iogpu.wired_limit_mb=20480`. Read the columns as two machines, not as M4 against M5.

Time to first token on a 5,828-token prompt, `check -n 32 -c 8192`:

| Mode | M4 Max, 128 GB | M5 Pro, 24 GB |
|---|---:|---:|
| Read the text (full prefill) | 6,082 ms | 3,663 ms |
| Load from `.ikv`, FP16 | 517 ms (11.8x) | 386 ms (9.6x) |
| Load from `.ikv`, K3V2 | 600 ms (10.6x) | 378 ms (9.7x) |
| FP16 round trip through `.ikv` | bit-exact | bit-exact |

25 graded long-context tasks, `task-bench --effort 0.1 -n 1024 -c 49152 --with-kv4` (the same score in all 3 runs on each Mac):

| Mode | M4 Max, 128 GB | M5 Pro, 24 GB |
|---|---:|---:|
| Read the text (FP16) | 24/25 | 24/25 |
| `.ikv` K3V2 | 20/25 | 17/25 |
| `.ikv` KV4 | 17/25 | 20/25 |
| Sparse pool | M5 only | 24/25 |
| Time to first token on the 46,223-token codebase suite, text against `.ikv` K3V2 | 56.1 s against 0.88 s | 35.2 s against 0.68 s |

The `.ikv` modes answer fewer questions than reading the text: they trade some accuracy for speed. For the engine's own prefill and decode speed, see phlegethon's README.

To measure your own Mac: build lethe with its `../phlegethon` checkout, then run `tools/perf-record.sh -m <path to the GGUF>`.

### Upstream's measurements

These are upstream's, taken on an Apple M5 Pro with 48 GB. They have not been repeated here. `benchmarks/` holds the recorded runs, kept as they were, old names included. `DESIGN.md` and `RESEARCH_NOTES.md` are upstream's too, with the repository and binary names updated.

- Multi-file Rust coding (`matrix_v2`): `M3` finished fastest overall (`366.4 s`, against `467.7 s` for the sparse control and `402.3 s` for the dense control; a three-file read was `54x` faster). `M9` (`WHT-KV4` end to end) had the lowest time to first token (`24.9 s`) and a clean `6.0/6` patch.
- Multi-file `--notools` document search over a 47-file archive: `M9` read 20 files (`118.1K` tokens) in `9.35 s` of total wait, `25.5x` faster per byte than the sparse control and `12.5x` faster than the dense control, with factual accuracy `89/100`. `M3` finished in `143.7 s` at `78/100`.
- Hybrid slicing: an end-of-file `tail` ran `8.9x` faster on dense (`KL 0.014`, `16/16` argmax); a mid-file `sed` ran `3.04x` faster (`KL 0.020`, `16/16` argmax; `75.5K` tokens across 25 live slices in `1.21 s`).
- 25-task multi-hop eval: sparse with chain-of-thought (`effort=0.1`) scored `25/25`; a blind `K3V2` `.ikv` scored `14/15` on real code at `29.7x` faster time to first token.

## License

Copyright (C) 2026 Eris (upstream work). Changes in this fork: Copyright (C) 2026 Hal Hildebrand. Both under the GNU General Public License v3.0 or later (`GPL-3.0-or-later`). See [LICENSE](LICENSE) for the full text and [NOTICE](NOTICE) for the notices.

This license covers the source code only; Inkling 2 Mini model weights are not included in this repository and remain under their own terms.
