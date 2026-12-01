#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright (C) 2026 Hal Hildebrand

# Record lethe's `.ikv` check timings and its 25-task benchmark in one repeatable way, so a published number comes from a
# result file made the same way on every Mac (see perf/README.md).
#
#   tools/perf-record.sh [-m GGUF] [-o OUTDIR] [--bin PATH] [-r N] [--only A,B] [--expect-sha256 HEX] [--allow-raised-wired-limit] [--dry-run]
#   tools/perf-record.sh --summarize RUNDIR     read the logs of an earlier run again and rewrite its summary.json
#
# It builds nothing and changes no system setting. It writes OUTDIR/<host>-<UTC date>/ (default perf/results) holding
# facts.json, summary.json, runs.tsv, commands.tsv and the raw stdout and stderr of every run.
#
# Exit codes: 0 every run ok; 1 the script finished but a run failed, ran out of GPU memory or was not run (the
# summary says which); 2 iogpu.wired_limit_mb is not 0 and --allow-raised-wired-limit is not given; 3 another
# engine process is running; 64 usage; 66 a file is missing; 69 python3 is missing.
#
# Needs bash 3.2 or later and python3 (the one macOS ships is enough; only the standard library is used).
set -uo pipefail

NAME=lethe
SCRIPT=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/$(basename "${BASH_SOURCE[0]}")
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
DEFAULT_GGUF="$HOME/.lmstudio/models/lmstudio-community/Inkling-2-Mini-GGUF/Inkling-2-Mini-Q4_K_M.gguf"
# the engine names pgrep looks for (exact match); a running one makes the numbers wrong, and this script never kills one
ENGINE_NAMES="phlegethon lethe inkling"

GGUF=$DEFAULT_GGUF
OUT=$ROOT/perf/results
BIN=$ROOT/target/release/$NAME
REPS=3
ONLY=""
ALLOW_RAISED=0
EXPECT_SHA=""
DRY=0
SUMMARIZE=""

usage() { sed -n '/^#   tools\/perf-record.sh/,/^# Needs bash/p' "$SCRIPT" | sed 's/^# \{0,1\}//'; }
die() { local rc=$1; shift; echo "perf-record: $*" >&2; exit "$rc"; }
need_arg() { [ $# -ge 2 ] && [ -n "$2" ] || die 64 "$1 needs a value"; }
abspath() { case $1 in \~/*) set -- "$HOME/${1#\~/}" ;; esac; case $1 in /*) printf '%s\n' "$1" ;; *) printf '%s/%s\n' "$PWD" "$1" ;; esac; }

POS=0
while [ $# -gt 0 ]; do
  case $1 in
    -m|--gguf) need_arg "$@"; GGUF=$2; shift 2 ;;
    -o|--out) need_arg "$@"; OUT=$2; shift 2 ;;
    --bin) need_arg "$@"; BIN=$2; shift 2 ;;
    -r|--reps) need_arg "$@"; REPS=$2; shift 2 ;;
    --only) need_arg "$@"; ONLY=$2; shift 2 ;;
    --expect-sha256) need_arg "$@"; EXPECT_SHA=$2; shift 2 ;;
    --summarize) need_arg "$@"; SUMMARIZE=$2; shift 2 ;;
    --allow-raised-wired-limit) ALLOW_RAISED=1; shift ;;
    --dry-run) DRY=1; shift ;;
    -h|--help) usage; exit 0 ;;
    -*) die 64 "unknown option $1 (see --help)" ;;
    *) POS=$((POS + 1))
       case $POS in 1) GGUF=$1 ;; 2) OUT=$1 ;; *) die 64 "unexpected argument $1" ;; esac
       shift ;;
  esac
done
case $REPS in ''|*[!0-9]*|0) die 64 "-r needs a positive integer, got '$REPS'" ;; esac

command -v python3 >/dev/null 2>&1 || die 69 "python3 is required (the one macOS ships is enough)"

# ---------------------------------------------------------------------------------------------------------------------
# The Python half: facts, parsing the logs, the summary. Standard library only, and no syntax newer than Python 3.8.
# ---------------------------------------------------------------------------------------------------------------------
read -r -d '' PYSRC <<'PYEOF' || true
import hashlib, json, os, re, statistics, subprocess, sys
from datetime import datetime, timezone

E = os.environ


def run(cmd, cwd=None):
    """stdout of a read-only command, or None when it fails or is missing"""
    try:
        r = subprocess.run(cmd, cwd=cwd, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                           universal_newlines=True, timeout=60)
    except (OSError, subprocess.SubprocessError):
        return None
    return r.stdout.strip() if r.returncode == 0 else None


def now_utc():
    return datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def sha256_file(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        while True:
            b = f.read(8 << 20)
            if not b:
                break
            h.update(b)
    return h.hexdigest()


def write_json(path, obj):
    tmp = path + ".tmp"
    with open(tmp, "w") as f:
        json.dump(obj, f, indent=2)
        f.write("\n")
    os.replace(tmp, path)


# The GGUF hash is kept in the user's cache directory, keyed by real path, size and mtime, so it is computed once per
# file and shared by every perf-record script on this Mac.
CACHE = os.path.join(E.get("XDG_CACHE_HOME") or os.path.join(os.path.expanduser("~"), ".cache"),
                     "inkling-perf", "gguf-sha256.json")


def gguf_sha256(path, compute):
    real = os.path.realpath(path)
    st = os.stat(real)
    try:
        with open(CACHE) as f:
            cache = json.load(f)
    except (OSError, ValueError):
        cache = {}
    ent = cache.get(real)
    if isinstance(ent, dict) and ent.get("size") == st.st_size and ent.get("mtime_ns") == st.st_mtime_ns:
        return ent.get("sha256"), True
    if not compute:
        return None, False
    sys.stderr.write("perf-record: hashing %s (%.1f GiB); this is done once per size and mtime\n"
                     % (real, st.st_size / 2**30))
    sha = sha256_file(real)
    cache[real] = {"size": st.st_size, "mtime_ns": st.st_mtime_ns, "sha256": sha}
    try:
        os.makedirs(os.path.dirname(CACHE), exist_ok=True)
        write_json(CACHE, cache)
    except OSError as e:
        sys.stderr.write("perf-record: could not write the hash cache: %s\n" % e)
    return sha, False


def git_info(path):
    if not path or not os.path.isdir(path):
        return None
    head = run(["git", "-C", path, "rev-parse", "HEAD"])
    if head is None:
        return None
    path = run(["git", "-C", path, "rev-parse", "--show-toplevel"]) or path
    st = run(["git", "-C", path, "status", "--porcelain", "--untracked-files=no", "--", ".", ":(exclude)perf/results"])
    return {"path": path, "commit": head, "toplevel": path,
            "branch": run(["git", "-C", path, "rev-parse", "--abbrev-ref", "HEAD"]),
            "dirty": bool(st), "dirty_paths": len(st.splitlines()) if st else 0}


def power():
    out = run(["pmset", "-g", "batt"])
    if not out:
        return {"source": None, "raw": None}
    m = re.search(r"Now drawing from '([^']*)'", out)
    return {"source": m.group(1) if m else None, "raw": out}


def loadavg():
    return [round(x, 2) for x in os.getloadavg()]


def gpu_cores():
    out = run(["system_profiler", "SPDisplaysDataType", "-json"])
    try:
        return int(json.loads(out)["SPDisplaysDataType"][0]["sppci_cores"])
    except (TypeError, ValueError, KeyError, IndexError):
        return None


def sysctl(key):
    return run(["sysctl", "-n", key])


def intval(s):
    try:
        return int(s)
    except (TypeError, ValueError):
        return None


def collect(compute_hash):
    gguf = E["PR_GGUF"]
    binary = E["PR_BIN"]
    facts = {
        "schema": 1,
        "repo": E["PR_NAME"],
        "script_sha256": sha256_file(E["PR_SCRIPT"]),
        "reps": int(E["PR_REPS"]),
        "only": [x for x in E.get("PR_ONLY", "").split(",") if x],
        "host": {
            "name": E["PR_HOST"],
            "hw_model": sysctl("hw.model"),
            "chip": sysctl("machdep.cpu.brand_string"),
            "gpu_cores": gpu_cores(),
            "cpu_cores_performance": intval(sysctl("hw.perflevel0.logicalcpu")),
            "cpu_cores_efficiency": intval(sysctl("hw.perflevel1.logicalcpu")),
            "memory_bytes": intval(sysctl("hw.memsize")),
            "macos": run(["sw_vers", "-productVersion"]),
            "macos_build": run(["sw_vers", "-buildVersion"]),
        },
        "iogpu_wired_limit_mb": E["PR_WIRED"],
        "raised_wired_limit_allowed": E["PR_ALLOW_RAISED"] == "1",
        "repo_git": git_info(E["PR_ROOT"]),
        "rustc_version": run(["rustc", "--version"], cwd=E["PR_ROOT"]),
        "python_version": sys.version.split()[0],
        "env_removed_from_runs": [x for x in E.get("PR_STRIPPED", "").split("\n") if x],
    }
    sib = E.get("PR_SIBLING")
    if sib:
        facts["phlegethon_checkout_git"] = git_info(sib)
        facts["phlegethon_commit_pinned_by_release_workflow"] = E.get("PR_PINNED_REF") or None
    b = {"path": binary, "sha256": None, "size_bytes": None}
    b["built_from_git"] = git_info(os.path.dirname(os.path.realpath(binary)))
    bsib = os.path.join(os.path.dirname(b["built_from_git"]["toplevel"]), "phlegethon") if b["built_from_git"] and b["built_from_git"].get("toplevel") else None
    if sib and bsib and os.path.isdir(bsib):
        b["built_against_phlegethon_git"] = git_info(bsib)
    if os.path.isfile(binary):
        b["sha256"] = sha256_file(binary)
        b["size_bytes"] = os.path.getsize(binary)
    facts["binary"] = b
    g = {"path": gguf, "size_bytes": None, "sha256": None, "sha256_from_cache": None}
    if os.path.isfile(gguf):
        g["size_bytes"] = os.path.getsize(gguf)
        g["sha256"], g["sha256_from_cache"] = gguf_sha256(gguf, compute_hash)
    exp = E.get("PR_EXPECT_SHA", "").strip().lower()
    g["expected_sha256"] = exp or None
    g["sha256_matches_expected"] = (g["sha256"] == exp) if (exp and g["sha256"]) else None
    facts["gguf"] = g
    prompts = {}
    for p in [x for x in E.get("PR_PROMPTS", "").split("\n") if x]:
        prompts[p] = sha256_file(p) if os.path.isfile(p) else None
    if prompts:
        facts["prompt_files_sha256"] = prompts
    return facts


def cmd_facts_print():
    f = collect(False)
    f["dry_run"] = True
    f["power"] = power()
    f["load_average"] = loadavg()
    print(json.dumps(f, indent=2))


def cmd_facts_start(path):
    f = collect(True)
    p = power()
    f["started_utc"] = now_utc()
    f["power_start"] = p
    f["load_average_start"] = loadavg()
    write_json(path, f)
    if f["gguf"]["sha256_matches_expected"] is False:
        sys.stderr.write("perf-record: WARNING: the GGUF sha256 %s does not match the expected %s; recorded in facts.json\n"
                         % (f["gguf"]["sha256"], f["gguf"]["expected_sha256"]))


def cmd_facts_end(path):
    with open(path) as fh:
        f = json.load(fh)
    f["finished_utc"] = now_utc()
    f["power_end"] = power()
    f["load_average_end"] = loadavg()
    f["interrupted"] = E.get("PR_INTERRUPTED") == "1"
    f["iogpu_wired_limit_mb_end"] = E["PR_WIRED_END"]
    f["wired_limit_changed_during_run"] = E["PR_WIRED_END"] != E["PR_WIRED"]
    write_json(path, f)


# ---------------------------------------------------------------------------------------------------------------------
# Parsing. A parser returns (metrics, error, kind): kind is "ok", "oom" or "failed".
# ---------------------------------------------------------------------------------------------------------------------
OOM_RE = re.compile(r"out ?of ?memory|memory exhausted|insufficient memory|exceeds the working set|"
                    r"exceeds (?:the )?(?:available kv budget|memory cap|maxbufferlength)|cannot allocate|"
                    r"failed to allocate", re.I)
ERR_RE = re.compile(r"error|panic|fatal|abort|failed|assert", re.I)


def slug(s):
    return re.sub(r"[^a-z0-9]+", "_", s.lower()).strip("_")


def fl(s):
    return float(s.replace(",", ""))


RT_RE = re.compile(r"1-File FP16 roundtrip \((\d+) tok, ([\d.]+) MiB\): mean KL = ([\d.eE+-]+) \| worst KL = ([\d.eE+-]+) \| "
                   r"max \|dlogit\| = ([\d.eE+-]+) \| argmax (\d+)/(\d+) \| bit-exact (\d+)/(\d+) \[(\w+)\]")
ROW_RE = re.compile(r"^\s+(\d)\. (.+?)\s+\|\s+([\d.]+) M \|\s+([\d.]+) ms\s+([\d.]+)x \|\s+([\d.eE+-]+)\s+([\d.eE+-]+) \|\s+"
                    r"(\d+)/(\d+)\s*\| (\d)/3 \((\d)/6\)\s*$", re.M)
TOTAL_RE = re.compile(r"Total prompt = (\d+) tok")
CHECK_ERR_RE = re.compile(r"^.*\[ikv-check\] error.*$", re.M)


def parse_check(ctx):
    text = ctx["out"] + "\n" + ctx["err"]
    e = CHECK_ERR_RE.search(text)
    if e:
        return {}, e.group(0).strip()[:400], "failed"
    met = {}
    m = RT_RE.search(ctx["out"])
    if not m:
        return met, "no 'PART 0' 1-file round trip line in stdout", "failed"
    met.update({"roundtrip_tokens": int(m.group(1)), "roundtrip_mean_kl": fl(m.group(3)), "roundtrip_worst_kl": fl(m.group(4)),
                "roundtrip_argmax_ok": int(m.group(6)), "roundtrip_bit_exact": int(m.group(8)),
                "roundtrip_steps": int(m.group(9)), "roundtrip_pass": 1 if m.group(10) == "PASS" else 0})
    t = TOTAL_RE.search(ctx["out"])
    if t:
        met["multi_file_prompt_tokens"] = int(t.group(1))
    rows = ROW_RE.findall(ctx["out"])
    for r in rows:
        k = slug("%s %s" % (r[0], r[1]))
        met["ttft_ms." + k] = fl(r[3])
        met["speedup_x." + k] = fl(r[4])
        met["mean_kl." + k] = fl(r[5])
        met["worst_kl." + k] = fl(r[6])
        met["argmax_ok." + k] = int(r[7])
        met["needles_ok." + k] = int(r[9])
    if len(rows) != 8:
        return met, "expected 8 rows in the PART 2 table (ground truth and 7 modes), found %d" % len(rows), "failed"
    return met, None, "ok"


def parse_task_bench(ctx):
    path = os.path.join(ctx["dir"], "%s.r%d.json" % (ctx["name"], ctx["run"]))
    try:
        with open(path) as f:
            j = json.load(f)
    except (OSError, ValueError) as e:
        return {}, "no readable JSON report %s: %s" % (os.path.basename(path), e), "failed"
    o = j.get("overall", {})
    met = {"total_tasks": o.get("total_tasks"), "fp16_pass": o.get("fp16_pass"), "ikv_k3v2_pass": o.get("ikv_k3v2_pass"),
           "ikv_kv4_pass": o.get("ikv_kv4_pass"), "ikv_kv4_evaluated": o.get("ikv_kv4_evaluated"),
           "sparse_256k_pass": o.get("sparse_256k_pass"), "sparse_256k_evaluated": o.get("sparse_256k_evaluated"),
           "total_wall_sec": j.get("total_wall_sec")}
    for s in j.get("suites", []):
        k = "suite." + slug(s.get("name", "?")) + "."
        for f in ("base_tokens", "raw_ttft_ms", "k3v2_ttft_ms", "k3v2_ttft_speedup_x", "k3v2_pack_ms", "kv4_ttft_ms"):
            if f in s:
                met[k + f] = s[f]
    met = {k: v for k, v in met.items() if v is not None}
    if not j.get("complete"):
        return met, "the JSON report is incomplete (complete is false after %d task(s))" % len(j.get("tasks", [])), "failed"
    if not o.get("total_tasks"):
        return met, "the JSON report holds no tasks", "failed"
    return met, None, "ok"


PARSERS = {"check": parse_check, "task-bench": parse_task_bench}
HEADLINE = {
    "check": ["roundtrip_bit_exact", "ttft_ms.0_ground_truth_full_prefill", "ttft_ms.3_k3v2_standalone_seam_0",
              "speedup_x.3_k3v2_standalone_seam_0"],
    "task-bench": ["fp16_pass", "ikv_k3v2_pass", "ikv_kv4_pass", "sparse_256k_pass", "sparse_256k_evaluated", "total_wall_sec"],
}


def read_text(path):
    try:
        with open(path, errors="replace") as f:
            return f.read()
    except OSError:
        return ""


def error_line(out, err):
    """the line to show for a failed run: a memory line first, then any error-looking line, then the last stderr line"""
    for text in (err, out):
        for line in text.splitlines():
            if OOM_RE.search(line):
                return line.strip()[:400]
    for line in err.splitlines():
        if ERR_RE.search(line):
            return line.strip()[:400]
    for text in (err, out):
        lines = [x for x in text.splitlines() if x.strip()]
        if lines:
            return lines[-1].strip()[:400]
    return None


def median(vals):
    m = statistics.median(vals)
    if isinstance(m, float) and m == int(m) and all(isinstance(v, int) for v in vals):
        return int(m)
    return round(m, 4) if isinstance(m, float) else m


def cmd_summarize(d):
    rows = []
    with open(os.path.join(d, "runs.tsv")) as f:
        for line in f:
            p = line.rstrip("\n").split("\t")
            if len(p) < 9:
                continue
            rows.append({"name": p[0], "parser": p[1], "run": int(p[2]), "exit": p[3], "wall": p[4], "load": p[5],
                         "started": p[6], "note": p[7], "cmd": p[8]})
    order, by = [], {}
    for r in rows:
        if r["name"] not in by:
            by[r["name"]] = []
            order.append(r["name"])
        by[r["name"]].append(r)
    result = {}
    for name in order:
        runs_out = []
        for r in by[name]:
            base = "%s.r%d" % (name, r["run"])
            out = read_text(os.path.join(d, base + ".out"))
            err = read_text(os.path.join(d, base + ".err"))
            rec = {"run": r["run"], "started_utc": r["started"], "wall_s": intval(r["wall"]),
                   "load_1m_at_start": float(r["load"]) if re.match(r"^[\d.]+$", r["load"]) else None,
                   "exit_code": intval(r["exit"]), "stdout": base + ".out", "stderr": base + ".err",
                   "status": None, "error": None, "metrics": {}}
            if r["note"] != "-":
                rec["status"], rec["error"], rec["exit_code"] = "not-run", r["note"], None
                runs_out.append(rec)
                continue
            ctx = {"cmd": r["cmd"], "out": out, "err": err, "dir": d, "name": name, "run": r["run"]}
            met, perr, kind = PARSERS[r["parser"]](ctx)
            rec["metrics"] = met
            code = rec["exit_code"]
            if code != 0:
                rec["status"] = "oom" if OOM_RE.search(err + out) else "failed"
                rec["error"] = error_line(out, err) or "exit code %s" % code
            elif kind != "ok":
                rec["status"], rec["error"] = kind, perr
            else:
                rec["status"] = "ok"
            runs_out.append(rec)
        ok = [x for x in runs_out if x["status"] == "ok"]
        bad = [x["status"] for x in runs_out if x["status"] != "ok"]
        if len(ok) == len(runs_out):
            status = "ok"
        elif ok:
            status = "partial"
        elif all(s == "oom" for s in bad):
            status = "oom"
        elif all(s == "not-run" for s in bad):
            status = "not-run"
        else:
            status = "failed"
        keys = []
        for x in ok:
            for k in x["metrics"]:
                if k not in keys:
                    keys.append(k)
        metrics = {}
        for k in keys:
            vals = [x["metrics"][k] for x in ok if k in x["metrics"]]
            metrics[k] = {"values": vals, "median": median(vals), "n": len(vals)}
        result[name] = {"parser": by[name][0]["parser"], "command": by[name][0]["cmd"], "status": status,
                        "runs_ok": len(ok), "runs_total": len(runs_out), "metrics": metrics, "runs": runs_out}
    statuses = [v["status"] for v in result.values()]
    overall = "ok" if statuses and all(s == "ok" for s in statuses) else ("failed" if not statuses else "not-ok")
    summary = {"schema": 1, "repo": E.get("PR_NAME", os.path.basename(d)), "run_dir": os.path.basename(d.rstrip("/")),
               "facts": "facts.json", "overall_status": overall, "measurements": result}
    write_json(os.path.join(d, "summary.json"), summary)
    print("")
    print("%-22s %-8s %-5s %s" % ("measurement", "status", "ok", "median of the ok runs"))
    for name, v in result.items():
        head = []
        for k in HEADLINE.get(v["parser"], []):
            if k in v["metrics"]:
                head.append("%s=%s" % (k, v["metrics"][k]["median"]))
        print("%-22s %-8s %d/%-3d %s" % (name, v["status"], v["runs_ok"], v["runs_total"], "  ".join(head)))
        for x in v["runs"]:
            if x["status"] != "ok":
                print("    run %d: %s: %s" % (x["run"], x["status"], x["error"]))
    print("overall: %s (%s)" % (overall, os.path.join(d, "summary.json")))
    return 0 if overall == "ok" else 1


def main():
    c = sys.argv[1]
    if c == "facts-print":
        cmd_facts_print()
    elif c == "facts-start":
        cmd_facts_start(sys.argv[2])
    elif c == "facts-end":
        cmd_facts_end(sys.argv[2])
    elif c == "summarize":
        sys.exit(cmd_summarize(sys.argv[2]))
    else:
        sys.exit("unknown subcommand " + c)


main()
PYEOF
py() { python3 -I -c "$PYSRC" "$@"; }

if [ -n "$SUMMARIZE" ]; then
  [ -s "$SUMMARIZE/runs.tsv" ] || die 66 "$SUMMARIZE has no runs.tsv"
  PR_NAME=$NAME py summarize "$SUMMARIZE"; exit $?
fi

# ---------------------------------------------------------------------------------------------------------------------
# What is measured: name, parser, then the arguments after the binary. @DIR@ is the run directory, @RUN@ the repeat number.
# ---------------------------------------------------------------------------------------------------------------------
GGUF=$(abspath "$GGUF"); OUT=$(abspath "$OUT"); BIN=$(abspath "$BIN")
M_NAME=(); M_PARSER=(); M_ARGS=(); M_ON=()
add_m() {
  local n=${#M_NAME[@]} on=1
  M_NAME[n]=$1; M_PARSER[n]=$2; shift 2
  local IFS=$'\x1f'; M_ARGS[n]="$*"
  if [ -n "$ONLY" ]; then case ",$ONLY," in *",${M_NAME[n]},"*) ;; *) on=0 ;; esac; fi
  M_ON[n]=$on
}
# check: FP16 round trip, then 3 files stitched from .ikv cartridges against a full prefill, 7 modes, 32 decode steps
add_m check check check -n 32 -c 8192 -m "$GGUF"
# task-bench: the 25 long-context tasks in four modes (text, .ikv K3V2, .ikv KV4, sparse pool), as the README table was taken
add_m task-bench task-bench task-bench --effort 0.1 -n 1024 -c 49152 --with-kv4 --json "@DIR@/task-bench.r@RUN@.json" -m "$GGUF"
PROMPT_FILES=()
SIBLING=$ROOT/../phlegethon
PINNED_REF=$(sed -n 's/^ *PHLEGETHON_REF: *\([0-9a-f]\{40\}\).*/\1/p' "$ROOT/.github/workflows/release.yml" 2>/dev/null | head -n 1)

if [ -n "$ONLY" ]; then
  _old=$IFS; IFS=,; for _o in $ONLY; do
    _known=0; for _n in "${M_NAME[@]}"; do [ "$_n" = "$_o" ] && _known=1; done
    [ $_known = 1 ] || { IFS=$_old; die 64 "--only: unknown measurement '$_o' (known: ${M_NAME[*]})"; }
  done; IFS=$_old
fi
ANY=0; for _i in "${!M_NAME[@]}"; do [ "${M_ON[_i]}" = 1 ] && ANY=1; done
[ $ANY = 1 ] || die 64 "nothing selected to run"

# ---------------------------------------------------------------------------------------------------------------------
# Preflight: read-only checks. A real run exits on the first failure; --dry-run prints each verdict and exits 0.
# ---------------------------------------------------------------------------------------------------------------------
PRE_FAIL=0
fail() {   # fail EXIT-CODE MESSAGE: stop a real run, note it in a dry run
  if [ $DRY = 1 ]; then echo "preflight: WOULD REFUSE (exit $1): $2" >&2; PRE_FAIL=1; else die "$@"; fi
}

WIRED=$(sysctl -n iogpu.wired_limit_mb 2>/dev/null) || WIRED=unreadable
if [ "$WIRED" != 0 ]; then
  if [ "$ALLOW_RAISED" = 1 ]; then
    echo "preflight: iogpu.wired_limit_mb is $WIRED; --allow-raised-wired-limit given, recorded in facts.json" >&2
  elif [ "$WIRED" = unreadable ]; then
    fail 2 "cannot read iogpu.wired_limit_mb, so the default limit cannot be confirmed. Pass --allow-raised-wired-limit to record the run anyway."
  else
    fail 2 "iogpu.wired_limit_mb is $WIRED, not the default 0. Numbers at a raised limit are not what a user gets. Reset it (sudo sysctl iogpu.wired_limit_mb=0, or reboot) and run again, or pass --allow-raised-wired-limit to record this run as raised. This script changes no system setting."
  fi
else
  echo "preflight: iogpu.wired_limit_mb is 0 (default)" >&2
fi

engines_running() {
  local n pids found=""
  for n in $ENGINE_NAMES; do
    pids=$(pgrep -x "$n" 2>/dev/null | tr '\n' ' ')
    [ -n "$pids" ] && found="$found$n(pid ${pids% }) "
  done
  printf '%s' "${found% }"
}
RUNNING=$(engines_running)
if [ -n "$RUNNING" ]; then
  fail 3 "an engine process is running: $RUNNING. Only one engine may run at a time, and this script does not stop one. Stop it yourself and run again."
else
  echo "preflight: no engine process running ($ENGINE_NAMES)" >&2
fi

if [ ! -f "$GGUF" ]; then fail 66 "GGUF not found: $GGUF (the default is the LM Studio path; pass -m PATH for another)"; fi
if [ ! -x "$BIN" ]; then fail 66 "binary not found or not executable: $BIN (build it, or pass --bin PATH; this script builds nothing)"; fi
for _p in ${PROMPT_FILES[@]+"${PROMPT_FILES[@]}"}; do [ -f "$_p" ] || fail 66 "prompt file not found: $_p"; done

HOST=$(hostname -s 2>/dev/null | tr '[:upper:]' '[:lower:]' | tr -c 'a-z0-9.\n_-' '-')
[ -n "$HOST" ] || HOST=unknown
STAMP=$(date -u +%Y-%m-%d)
RUN_DIR=$OUT/$HOST-$STAMP
if [ $DRY = 0 ]; then
  _n=1; while [ -e "$RUN_DIR" ]; do _n=$((_n + 1)); RUN_DIR=$OUT/$HOST-$STAMP-$_n; done
fi

# INK_* and INKLING_* variables change which kernels run (INK_NO_HGEMM, INK_SKIP, ...): the runs go without them
STRIP=(); STRIPPED=""
for _v in $(env | sed -n 's/^\(INK_[A-Za-z0-9_]*\|INKLING_[A-Za-z0-9_]*\)=.*/\1/p'); do
  STRIP+=(-u "$_v"); STRIPPED="$STRIPPED$_v=${!_v}"$'\n'
done
[ -n "$STRIPPED" ] && echo "preflight: INK_*/INKLING_* variables are removed from the runs (listed in facts.json): $(printf '%s' "$STRIPPED" | tr '\n' ' ')" >&2

export PR_NAME=$NAME PR_SCRIPT=$SCRIPT PR_ROOT=$ROOT PR_GGUF=$GGUF PR_BIN=$BIN PR_REPS=$REPS PR_ONLY=$ONLY PR_HOST=$HOST
export PR_WIRED=$WIRED PR_ALLOW_RAISED=$ALLOW_RAISED PR_EXPECT_SHA=$EXPECT_SHA PR_STRIPPED=$STRIPPED PR_SIBLING=$SIBLING PR_PINNED_REF=$PINNED_REF
PR_PROMPTS=$(printf '%s\n' ${PROMPT_FILES[@]+"${PROMPT_FILES[@]}"}); export PR_PROMPTS

split_args() { local IFS=$'\x1f'; read -r -a ARGV <<< "$1"; }   # fills ARGV from a stored measurement
subst() { local a=$1; a=${a//@DIR@/$RUN_DIR}; a=${a//@RUN@/$2}; printf '%s' "$a"; }

# ---------------------------------------------------------------------------------------------------------------------
if [ $DRY = 1 ]; then
  echo "dry run: no model is loaded and nothing is written" >&2
  echo "run directory would be: $RUN_DIR" >&2
  echo "commands (each run $REPS times, one engine at a time, the INK_*/INKLING_* variables removed):" >&2
  for _i in "${!M_NAME[@]}"; do
    [ "${M_ON[_i]}" = 1 ] || continue
    split_args "${M_ARGS[_i]}"; _c="$BIN"
    for _a in "${ARGV[@]}"; do _a=$(subst "$_a" '<run>'); case $_a in *[[:space:]]*) _a=$(printf '%q' "$_a") ;; esac; _c="$_c $_a"; done
    printf '  %-14s %s\n' "${M_NAME[_i]}" "$_c" >&2
  done
  echo "facts (the GGUF sha256 is read from the cache when present and is not computed in a dry run):" >&2
  py facts-print
  [ $PRE_FAIL = 0 ] && echo "preflight: all checks pass" >&2 || echo "preflight: a real run would stop at the first refusal above" >&2
  exit 0
fi

mkdir -p "$RUN_DIR" || die 66 "cannot create $RUN_DIR"
PR_PROMPTS=""; export PR_PROMPTS
py facts-start "$RUN_DIR/facts.json" || die 1 "could not write facts.json"
: > "$RUN_DIR/runs.tsv"; : > "$RUN_DIR/commands.tsv"
echo "perf-record: $NAME, $REPS run(s) each, into $RUN_DIR" >&2

INTERRUPTED=0
trap 'INTERRUPTED=1' INT TERM

for _i in "${!M_NAME[@]}"; do
  [ "${M_ON[_i]}" = 1 ] || continue
  name=${M_NAME[_i]}
  r=1
  while [ $r -le "$REPS" ]; do
    [ $INTERRUPTED = 1 ] && break 2
    split_args "${M_ARGS[_i]}"
    argv=("$BIN")
    for _a in "${ARGV[@]}"; do argv+=("$(subst "$_a" "$r")"); done
    cmdline=$(printf '%q ' "${argv[@]}"); cmdline=${cmdline% }
    [ $r = 1 ] && printf '%s\t%s\n' "$name" "$cmdline" >> "$RUN_DIR/commands.tsv"
    started=$(date -u +%Y-%m-%dT%H:%M:%SZ)
    load=$(sysctl -n vm.loadavg | awk '{print $2}')
    note=-; rc=""; wall=0
    now_running=$(engines_running)
    if [ -n "$now_running" ]; then
      note="not run: an engine process was running: $now_running"
      : > "$RUN_DIR/$name.r$r.out"; : > "$RUN_DIR/$name.r$r.err"
      echo "perf-record: $name run $r skipped, $now_running" >&2
    else
      echo "perf-record: $name run $r/$REPS ..." >&2
      t0=$(date +%s)
      ( cd "$ROOT" && env ${STRIP[@]+"${STRIP[@]}"} "${argv[@]}" ) > "$RUN_DIR/$name.r$r.out" 2> "$RUN_DIR/$name.r$r.err"
      rc=$?
      wall=$(( $(date +%s) - t0 ))
      echo "perf-record: $name run $r exit $rc in ${wall}s" >&2
    fi
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$name" "${M_PARSER[_i]}" "$r" "$rc" "$wall" "$load" "$started" "$note" "$cmdline" >> "$RUN_DIR/runs.tsv"
    r=$((r + 1))
  done
done

WIRED_END=$(sysctl -n iogpu.wired_limit_mb 2>/dev/null) || WIRED_END=unreadable
PR_WIRED_END=$WIRED_END PR_INTERRUPTED=$INTERRUPTED py facts-end "$RUN_DIR/facts.json" || echo "perf-record: could not update facts.json" >&2
[ $INTERRUPTED = 1 ] && echo "perf-record: interrupted; the runs so far are summarised below" >&2
py summarize "$RUN_DIR"
rc=$?
[ $INTERRUPTED = 1 ] && rc=1
exit $rc
