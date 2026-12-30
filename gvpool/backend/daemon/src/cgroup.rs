//! One cgroup (version 2) per session: memory limit, CPU share,
//! freezer, kill.

use std::fs;
use std::io::{Error, Result};
use std::path::{Path, PathBuf};

#[derive(Default)]
pub struct Parent {
    dir: PathBuf,
    limits: bool,
    /// see `Parent::compress`
    pub compress: bool,
}

pub struct Group {
    pub dir: PathBuf,
    limits: bool,
    compress: bool,
}

/// CPU weights: a session that is being prepared must not slow down the one
/// that was just handed out, which is when a refill happens.
const REFILL: &str = "10";
const FULL: &str = "100";
/// 0: what is swapped out stays in memory, compressed, and what cannot be
/// compressed is not swapped out
const WRITEBACK: &str = "memory.zswap.writeback";

fn put(dir: &Path, file: &str, value: &str) -> Result<()> {
    let p = dir.join(file);
    fs::write(&p, value).map_err(|e| Error::new(e.kind(), format!("{}: {e}", p.display())))
}

impl Parent {
    /// Uses this process's own cgroup, which systemd has to delegate
    /// (`Delegate=yes`). A group with controllers for its children may not
    /// hold processes itself, so the daemon moves into a child of its own.
    pub fn own(limits: bool) -> Result<Parent> {
        let text = fs::read_to_string("/proc/self/cgroup")?;
        let path = text.lines().find_map(|l| l.strip_prefix("0::/")).ok_or_else(|| Error::other("no cgroup v2"))?;
        Parent::at(&Path::new("/sys/fs/cgroup").join(path), limits)
    }

    pub fn at(dir: &Path, limits: bool) -> Result<Parent> {
        let own = dir.join("daemon");
        fs::create_dir_all(&own)?;
        put(&own, "cgroup.procs", "0")?;
        if limits {
            put(dir, "cgroup.subtree_control", "+cpu +memory +pids")?;
        }
        // left over from a daemon that was killed
        for e in fs::read_dir(dir)?.flatten().filter(|e| e.file_name().to_string_lossy().starts_with("session-")) {
            Group { dir: e.path(), limits, compress: false }.remove();
        }
        Ok(Parent { dir: dir.into(), limits, compress: false })
    }

    /// From now on the kernel may compress what sessions do not use. Its zswap
    /// does that, for which there has to be a swap device; the setting that
    /// nothing is written to it is there since Linux 6.8.
    pub fn compress(&mut self) {
        let on = fs::read_to_string("/sys/module/zswap/parameters/enabled").is_ok_and(|s| s.trim() == "Y");
        let device = fs::read_to_string("/proc/swaps").is_ok_and(|s| s.lines().count() > 1);
        let kept = self.dir.join("daemon").join(WRITEBACK).exists();
        self.compress = on && device && kept;
        if !self.compress {
            eprintln!("gvpoold: memory is not compressed (zswap {on}, swap device {device}, never written to {kept})");
        }
    }

    /// `mem_mib`: the limit; `waiting_mib`: until `Group::lift` the group
    /// is slowed down when it wants more than this.
    pub fn group(&self, name: &str, mem_mib: u64, waiting_mib: u64) -> Result<Group> {
        let g = Group { dir: self.dir.join(format!("session-{name}")), limits: self.limits, compress: self.compress };
        fs::create_dir(&g.dir)?;
        if self.limits {
            put(&g.dir, "memory.max", &(mem_mib << 20).to_string())?;
            put(&g.dir, "memory.high", &(waiting_mib << 20).to_string())?;
            // What a browser has seen must not get to a disk: either no swap at
            // all, or compressed memory only. That counts towards the limit.
            if self.compress {
                put(&g.dir, WRITEBACK, "0")?;
            }
            match put(&g.dir, "memory.swap.max", if self.compress { "max" } else { "0" }) {
                Err(e) if e.kind() != std::io::ErrorKind::NotFound => return Err(e),
                _ => {}
            }
            // the whole session ends, not a part of it
            put(&g.dir, "memory.oom.group", "1")?;
            put(&g.dir, "pids.max", "4096")?;
            put(&g.dir, "cpu.weight", REFILL)?;
        }
        Ok(g)
    }
}

impl Group {
    pub fn freeze(&self, on: bool) -> Result<()> {
        put(&self.dir, "cgroup.freeze", if on { "1" } else { "0" })
    }

    /// For a session that is frozen: compresses all it has. The image, which
    /// others use as well, stays as it is.
    pub fn squeeze(&self) {
        if self.compress {
            let all = fs::read_to_string(self.dir.join("memory.current")).unwrap_or_default();
            // Older kernels do not know the first. EAGAIN: it was less in the
            // end, which it always is.
            for how in ["max", "200"] {
                match put(&self.dir, "memory.reclaim", &format!("{} swappiness={how}", all.trim())) {
                    Err(e) if e.kind() == std::io::ErrorKind::InvalidInput => {}
                    _ => return,
                }
            }
        }
    }

    pub fn full_share(&self) -> Result<()> {
        if self.limits { put(&self.dir, "cpu.weight", FULL) } else { Ok(()) }
    }

    /// From now on only the limit holds.
    pub fn lift(dir: &Path) -> Result<()> {
        put(dir, "memory.high", "max")
    }

    /// Is it about to get stuck, or to be ended? When what is not used is
    /// compressed, the limit itself says little: there is room as long as a
    /// good part is not compressed yet and the group does not wait for memory
    /// all the time. Measured with test/memory.py.
    pub fn nearly_full(dir: &Path, compress: bool) -> Result<bool> {
        let read = |f: &str| fs::read_to_string(dir.join(f));
        let number = |s: &str| s.trim().parse::<u64>().unwrap_or(u64::MAX);
        let (max, now, stat) = (number(&read("memory.max")?), number(&read("memory.current")?), read("memory.stat")?);
        let of = |k: &str| stat.lines().find_map(|l| l.strip_prefix(k)?.strip_prefix(' ')?.parse::<u64>().ok()).unwrap_or(0);
        // a kernel may be without it
        let stalled = read("memory.pressure").ok().and_then(|s| s.lines().find_map(|l| l.strip_prefix("full avg10=")?.split(' ').next()?.parse::<f32>().ok()));
        Ok(full(max, now, of("anon") + of("shmem"), of("file") - of("shmem").min(of("file")), stalled.unwrap_or(0.0), compress))
    }

    /// How many processes of the group its memory limit, or the qube's, has ended.
    pub fn oom_kills(&self) -> u64 {
        let text = fs::read_to_string(self.dir.join("memory.events")).unwrap_or_default();
        text.lines().find_map(|l| l.strip_prefix("oom_kill ")?.parse().ok()).unwrap_or(0)
    }

    /// CPU time used so far, microseconds
    pub fn cpu(&self) -> Result<u64> {
        let s = fs::read_to_string(self.dir.join("cpu.stat"))?;
        s.lines().find_map(|l| l.strip_prefix("usage_usec ")?.parse().ok()).ok_or_else(|| Error::other("no usage_usec"))
    }

    /// Kills everything in the group and removes it.
    pub fn remove(&self) {
        let _ = put(&self.dir, "cgroup.kill", "1");
        for _ in 0..500 {
            match fs::remove_dir(&self.dir) {
                Err(e) if e.raw_os_error() == Some(libc::EBUSY) => std::thread::sleep(std::time::Duration::from_millis(10)),
                Err(e) if e.kind() != std::io::ErrorKind::NotFound => return eprintln!("gvpoold: {}: {e}", self.dir.display()),
                _ => return,
            }
        }
        eprintln!("gvpoold: {} does not get empty", self.dir.display());
    }
}

/// `used`: what is not compressed; `cache`: what can be dropped; `stalled`:
/// percent of the last 10 seconds in which all processes waited for memory
fn full(max: u64, now: u64, used: u64, cache: u64, stalled: f32, compress: bool) -> bool {
    let percent = |n: u64| n as f32 * 100.0 / max as f32;
    stalled >= 10.0 || if compress { percent(now) >= 95.0 && percent(used) < 45.0 } else { percent(now - cache.min(now)) >= 90.0 }
}

#[cfg(test)]
mod tests {
    use super::full;

    #[test]
    fn a_warning_comes_before_the_end() {
        // measured: MiB of the limit, in use, not compressed; and the next tab
        assert!(!full(1200, 1196, 573, 25, 2.0, true)); // went on
        assert!(full(1200, 1200, 480, 25, 3.0, true)); // got stuck
        assert!(full(1200, 1200, 815, 25, 90.0, true)); // a file that is too large
        assert!(!full(900, 900, 466, 20, 1.0, true));
        assert!(full(900, 889, 385, 20, 5.0, true));
        assert!(!full(1200, 1037, 1010, 0, 0.0, false));
        assert!(full(1200, 1196, 1166, 0, 0.0, false));
        assert!(!full(1200, 1196, 900, 200, 0.0, false));
    }
}
