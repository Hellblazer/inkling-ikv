# Performance records

`perf/results/` is where published numbers come from. A number in a README or a report is quoted from a `summary.json`
here, with the `facts.json` next to it, not from a hand run.

```sh
git clone https://github.com/Hellblazer/phlegethon ../phlegethon      # once; lethe builds against it
cargo +1.95.0 build --release --locked
tools/perf-record.sh -m /path/to/Inkling-2-Mini-Q4_K_M.gguf
```

The script builds nothing and changes no system setting. Defaults: `-m` is LM Studio's `Inkling-2-Mini-Q4_K_M.gguf`,
`--bin` is `target/release/lethe`, `-o` is `perf/results`, `-r` is 3. `--dry-run` prints the commands, the facts and
what a real run would refuse, and loads no model. `--only NAME[,NAME]` selects measurements. `--expect-sha256 HEX`
records whether the GGUF is the file you expect. `--summarize DIR` reads an earlier run's logs again and rewrites its
`summary.json`.

Each run writes `perf/results/<host>-<UTC date>/` (a `-2`, `-3` suffix if that name exists):

| File | Holds |
|---|---|
| `facts.json` | Mac model and chip, GPU cores, memory, macOS, `iogpu.wired_limit_mb`, lethe revision, the revision of the `../phlegethon` checkout and the one the release workflow pins, binary sha256, GGUF size and sha256, rustc, power source, load average at start and end |
| `summary.json` | Per measurement and per run: status, exit code, error line, every value, and the median of the runs that succeeded |
| `*.rN.out`, `*.rN.err` | Raw stdout and stderr of each run |
| `task-bench.rN.json` | The report `task-bench` wrote |
| `runs.tsv`, `commands.tsv` | Start time, 1-minute load, wall seconds and exact command of each run |

## What is measured

| Name | Command | Reports |
|---|---|---|
| `check` | `check -n 32 -c 8192` | FP16 round trip (KL, bit-exactness) and, for the ground truth and 7 `.ikv` modes, time to first token, speedup, KL and needles |
| `task-bench` | `task-bench --effort 0.1 -n 1024 --with-kv4` | passes of the 25 tasks per mode (text, K3V2, KV4, sparse where the Mac supports it), TTFT and pack time per suite |

Each measurement runs three times in a row. All values are kept, and the median is of the ok runs. The phlegethon
revision in `facts.json` is that of the checkout beside this one, which is what `cargo build` linked unless it changed
afterwards; the binary's sha256 is the real identity.

## Rules

- **Default GPU limit only.** If `iogpu.wired_limit_mb` is not 0 the script exits 2. `--allow-raised-wired-limit` runs
  anyway and records the limit in `facts.json`; say so wherever such a number is quoted. The script never changes the
  limit. On a 24 GB Mac at the default limit, `check` and `task-bench` can run out of GPU memory; that is recorded as
  `oom`, and it is the result a user at defaults gets.
- **One engine.** If a `phlegethon`, `lethe` or `inkling` process is running the script exits 3, and checks again before
  every run. It never stops a process.
- **`INK_*` and `INKLING_*` variables are removed** from the runs. The names and values are listed in `facts.json`.
- **A failed run is a result.** A nonzero exit, a Metal out-of-memory, or a `task-bench` report that says
  `complete: false` is recorded as `failed` or `oom` with the error line, and the script goes on. Exit code 0 means every
  run was ok, 1 that some were not, 2 and 3 are the refusals above, 64 usage, 66 a missing file.
- Quiet the Mac first: the load average is recorded.

The GGUF sha256 is computed once and kept in `~/.cache/inkling-perf/gguf-sha256.json`, keyed by path, size and mtime.

## Time

Estimated, not measured: `check` takes a minute or two a run. `task-bench` runs 25 tasks in up to four modes with up to
1,024 new tokens each, so expect tens of minutes a run (`-r 3` of both: one to two hours). `--only check` is the quick
record; `-r 1 --only task-bench` is one pass of the long one. A run that stalls is not stopped by the script; interrupt it
with Ctrl-C and the runs so far are summarized.
