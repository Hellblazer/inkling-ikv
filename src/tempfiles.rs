//! Stale temp-file sweep for the command-line paths.
//!
//! `check` and `task-bench` pack cartridges into `/tmp/<prefix><pid>_*.ikv` and rely on
//! `TempFileGuard::drop` to remove them. A Metal failure ends the process through `fatal()` /
//! `std::process::abort()`, so no destructor runs and the files stay behind (26 files, 3.4 GB on
//! one 24 GB host). Every such file carries the pid of the process that created it, so the next
//! run can remove the ones whose creator is gone.

use std::path::Path;

/// Prefix of the files `check` creates (`/tmp/lethe_test_<pid>_<tag>.ikv`).
pub(crate) const CHECK_PREFIX: &str = "lethe_test_";
/// Prefix `check` used before the rename (`/tmp/inkling_ikv_test_<pid>_<tag>.ikv`). Nothing creates these any more; the
/// sweep still removes the ones a crashed run of an older build left behind.
pub(crate) const LEGACY_CHECK_PREFIX: &str = "inkling_ikv_test_";
/// Prefix of the files `task-bench` creates (`/tmp/inkling_tb_<pid>_<tag>.ikv`).
pub(crate) const TASK_BENCH_PREFIX: &str = "inkling_tb_";

/// True when a process with this pid exists. `EPERM` means it exists but is not ours.
pub(crate) fn pid_alive(pid: u32) -> bool {
    // pid 0 and pids above i32::MAX would signal a process group or wrap negative.
    if pid == 0 || pid > i32::MAX as u32 {
        return true;
    }
    // SAFETY: signal 0 only checks that the pid exists and may be signalled.
    let rc = unsafe { libc::kill(pid as libc::pid_t, 0) };
    rc == 0 || std::io::Error::last_os_error().raw_os_error() == Some(libc::EPERM)
}

/// Extracts the pid from `<prefix><pid>_<rest>.ikv`; `None` when the name has another shape.
fn embedded_pid(name: &str, prefix: &str) -> Option<u32> {
    let rest = name.strip_prefix(prefix)?;
    if !rest.ends_with(".ikv") {
        return None;
    }
    let (digits, tail) = rest.split_once('_')?;
    if tail.is_empty() || digits.is_empty() || !digits.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    digits.parse().ok()
}

/// Removes regular files `dir/<prefix><pid>_*.ikv` whose `pid` is not alive.
/// Returns `(files removed, bytes freed)`. Other names, directories and symlinks are left alone.
fn sweep_stale(dir: &Path, prefix: &str) -> (usize, u64) {
    let Ok(rd) = std::fs::read_dir(dir) else {
        return (0, 0);
    };
    let (mut n, mut bytes) = (0usize, 0u64);
    for ent in rd.flatten() {
        let name = ent.file_name();
        let Some(name) = name.to_str() else { continue };
        let Some(pid) = embedded_pid(name, prefix) else { continue };
        let Ok(md) = std::fs::symlink_metadata(ent.path()) else { continue };
        if !md.file_type().is_file() || pid_alive(pid) {
            continue;
        }
        if std::fs::remove_file(ent.path()).is_ok() {
            n += 1;
            bytes += md.len();
        }
    }
    (n, bytes)
}

/// Sweeps `/tmp` for stale files of one command's pattern and says so on stderr.
pub(crate) fn sweep_stale_tmp(prefix: &str) {
    let (n, bytes) = sweep_stale(Path::new("/tmp"), prefix);
    if n > 0 {
        eprintln!(
            "[tmp-sweep] removed {n} stale /tmp/{prefix}*.ikv file(s) ({:.2} GiB) left by dead processes",
            bytes as f64 / (1u64 << 30) as f64
        );
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A pid no process can hold: above every OS pid limit, below i32::MAX.
    const DEAD_PID: u32 = 2_000_000_000;

    fn scratch_dir(tag: &str) -> std::path::PathBuf {
        let d = std::env::temp_dir().join(format!("inkling_sweep_unit_{}_{tag}", std::process::id()));
        let _ = std::fs::remove_dir_all(&d);
        std::fs::create_dir_all(&d).unwrap();
        d
    }

    #[test]
    fn pid_alive_knows_self_and_dead() {
        assert!(pid_alive(std::process::id()));
        assert!(!pid_alive(DEAD_PID));
        // pid 1 exists and is not ours: kill(1, 0) fails with EPERM, which must count as alive.
        // Root may signal it (rc 0), so the EPERM branch is only reached by a non-root user.
        if unsafe { libc::geteuid() } != 0 {
            assert!(pid_alive(1), "EPERM must count as alive");
        }
    }

    #[test]
    fn embedded_pid_parses_only_the_exact_shape() {
        assert_eq!(embedded_pid("lethe_test_123_rt1_fp16.ikv", CHECK_PREFIX), Some(123));
        assert_eq!(embedded_pid("lethe_test_123_a_b_f0.ikv", CHECK_PREFIX), Some(123));
        assert_eq!(embedded_pid("lethe_test_abc_x.ikv", CHECK_PREFIX), None);
        assert_eq!(embedded_pid("lethe_test__x.ikv", CHECK_PREFIX), None);
        assert_eq!(embedded_pid("lethe_test_123.ikv", CHECK_PREFIX), None);
        assert_eq!(embedded_pid("lethe_test_123_x.txt", CHECK_PREFIX), None);
        assert_eq!(embedded_pid("inkling_tb_123_x.ikv", CHECK_PREFIX), None);
    }

    #[test]
    fn sweep_removes_dead_pid_files_and_keeps_live_and_other_patterns() {
        let d = scratch_dir("mix");
        let me = std::process::id();
        let dead = d.join(format!("lethe_test_{DEAD_PID}_rt1_fp16.ikv"));
        let dead2 = d.join(format!("lethe_test_{DEAD_PID}_x_f2.ikv"));
        let live = d.join(format!("lethe_test_{me}_rt1_fp16.ikv"));
        let other_pattern = d.join(format!("inkling_tb_{DEAD_PID}_x.ikv"));
        let other_ext = d.join(format!("lethe_test_{DEAD_PID}_x.txt"));
        let no_pid = d.join("lethe_test_notapid_x.ikv");
        let unrelated = d.join(format!("user_{DEAD_PID}_x.ikv"));
        for (p, n) in [
            (&dead, 100usize),
            (&dead2, 50),
            (&live, 7),
            (&other_pattern, 7),
            (&other_ext, 7),
            (&no_pid, 7),
            (&unrelated, 7),
        ] {
            std::fs::write(p, vec![0u8; n]).unwrap();
        }
        let dir_named_like = d.join(format!("lethe_test_{DEAD_PID}_dir.ikv"));
        std::fs::create_dir(&dir_named_like).unwrap();

        let (n, bytes) = sweep_stale(&d, CHECK_PREFIX);

        assert_eq!((n, bytes), (2, 150));
        assert!(!dead.exists() && !dead2.exists());
        assert!(live.exists(), "a live pid's file must survive");
        for keep in [&other_pattern, &other_ext, &no_pid, &unrelated] {
            assert!(keep.exists(), "{keep:?} is not a swept pattern");
        }
        assert!(dir_named_like.is_dir());
        let _ = std::fs::remove_dir_all(&d);
    }

    #[test]
    fn sweep_leaves_symlinks_alone() {
        let d = scratch_dir("link");
        let target = d.join("target.bin");
        std::fs::write(&target, b"x").unwrap();
        let link = d.join(format!("lethe_test_{DEAD_PID}_l.ikv"));
        std::os::unix::fs::symlink(&target, &link).unwrap();
        assert_eq!(sweep_stale(&d, CHECK_PREFIX), (0, 0));
        assert!(std::fs::symlink_metadata(&link).is_ok() && target.exists());
        let _ = std::fs::remove_dir_all(&d);
    }

    #[test]
    fn sweep_of_missing_dir_is_a_no_op() {
        let d = std::env::temp_dir().join(format!("inkling_sweep_unit_{}_absent", std::process::id()));
        assert_eq!(sweep_stale(&d, CHECK_PREFIX), (0, 0));
    }

    #[test]
    fn legacy_check_prefix_leftovers_are_still_swept() {
        let d = scratch_dir("legacy");
        let old = d.join(format!("inkling_ikv_test_{DEAD_PID}_rt1_fp16.ikv"));
        let new = d.join(format!("lethe_test_{DEAD_PID}_rt1_fp16.ikv"));
        std::fs::write(&old, b"x").unwrap();
        std::fs::write(&new, b"x").unwrap();
        assert_eq!(sweep_stale(&d, LEGACY_CHECK_PREFIX).0, 1);
        assert!(!old.exists() && new.exists(), "each prefix sweeps only its own files");
        assert_eq!(sweep_stale(&d, CHECK_PREFIX).0, 1);
        let _ = std::fs::remove_dir_all(&d);
    }

    #[test]
    fn task_bench_prefix_is_swept_independently() {
        let d = scratch_dir("tb");
        let tb = d.join(format!("inkling_tb_{DEAD_PID}_a_k3v2_f0.ikv"));
        let chk = d.join(format!("lethe_test_{DEAD_PID}_x.ikv"));
        std::fs::write(&tb, b"x").unwrap();
        std::fs::write(&chk, b"x").unwrap();
        assert_eq!(sweep_stale(&d, TASK_BENCH_PREFIX).0, 1);
        assert!(!tb.exists() && chk.exists());
        let _ = std::fs::remove_dir_all(&d);
    }
}
