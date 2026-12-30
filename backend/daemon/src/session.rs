//! One Tor Browser in one gVisor sandbox, from its start to its end.

use crate::cgroup::Group;
use crate::{surface, tor, Opts};
use proto::{Decoder, Link, Msg};
use std::collections::BTreeMap;
use std::ffi::CString;
use std::fs::{self, File};
use std::io::{Error, ErrorKind, Read, Result, Write};
use std::os::fd::AsRawFd;
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::{OpenOptionsExt, PermissionsExt};
use std::os::unix::net::UnixStream;
use std::os::unix::process::CommandExt;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::thread::JoinHandle;
use std::time::{Duration, Instant};

const USER: u32 = 1000;
/// Every session has user ids of its own in the backend qube, and all of its
/// processes run in a user namespace that knows no others, gVisor's own among
/// them. What breaks out of a sandbox is an unknown, unprivileged user there,
/// and a different one from the sessions beside it.
///
/// The image's files belong to root, who is nobody inside: a session can read
/// what everybody may read and write nothing. What the browser needs to write
/// to is a tmpfs in the sandbox, filled by gvp-inner.
const IDS: u32 = 65_536;
const PRIVATE: [(&str, &str); 2] = [("/gvp/private/home", "/home/user"), ("/gvp/private/data", "/opt/tor-browser/Browser/TorBrowser/Data")];
fn first_id(session: u64) -> u32 {
    (16 + (session % 4096) as u32) * IDS
}
/// The system calls that the X server, the browser and gvp-inner make. gVisor
/// answers every other with ENOSYS before its own code for it is reached. The
/// program in a session is always the same, so the list can be exact;
/// test/syscalls.sh compares it with what a session does, and has to run again
/// for every new Tor Browser.
const SYSCALLS: &str = include_str!("syscalls.txt");
/// Not needed in any test: what the C library can take in place of a call that
/// is in the list, or needs when a program ends itself.
const SPARE_SYSCALLS: [&str; 9] =
    ["fdatasync", "mkdirat", "mremap", "pipe", "renameat2", "restart_syscall", "tgkill", "unlinkat", "utimensat"];
/// Ready to wait: this many intervals in a row with less than this much CPU
/// time (as measured for qtb, see its guest/init/src/qtb-session.c), but not
/// later than the last figure after the first paint.
const QUIET_INTERVAL: Duration = Duration::from_millis(250);
const QUIET_CPU_US: u64 = 12_500;
const QUIET_COUNT: u32 = 4;
const QUIET_CAP: Duration = Duration::from_secs(20);

pub struct Session {
    pub id: u64,
    dir: PathBuf,
    group: Group,
    child: Child,
    pub ctl: UnixStream,
    pub input: Decoder,
    pub fb: File,
    /// where the session asks for its way to tor; nobody listens until it is handed out
    tor: Option<UnixStream>,
    tor_desk: Option<JoinHandle<()>>,
    /// the last message of each kind that describes the window
    pub window: BTreeMap<u32, Msg>,
}

fn json(s: &str) -> String {
    let esc: String = s.chars().flat_map(|c| if matches!(c, '"' | '\\') { vec!['\\', c] } else { vec![c] }).collect();
    format!("\"{esc}\"")
}

fn oci_config(o: &Opts, dir: &std::path::Path) -> String {
    let fb = dir.join("fb");
    let mounts: &[(&str, &str, &str, &str)] = &[
        ("/proc", "proc", "proc", ""),
        ("/dev", "tmpfs", "tmpfs", r#""nosuid","mode=755""#),
        ("/dev/pts", "devpts", "devpts", r#""newinstance","ptmxmode=0666","mode=0620""#),
        ("/dev/shm", "tmpfs", "tmpfs", r#""nosuid","nodev","mode=1777""#),
        ("/sys", "sysfs", "sysfs", r#""ro""#),
        ("/run", "tmpfs", "tmpfs", r#""nosuid","nodev","mode=1777""#),
        ("/tmp", "tmpfs", "tmpfs", r#""nosuid","nodev","mode=1777""#),
        ("/gvp/fb", "bind", fb.to_str().unwrap_or(""), r#""bind","rw""#),
    ];
    let private = PRIVATE.iter().map(|(_, to)| (*to, "tmpfs", "tmpfs", r#""nosuid","nodev","mode=0700","uid=1000","gid=1000""#));
    let copies: Vec<String> = PRIVATE.iter().map(|(from, to)| json(&format!("{from}:{to}"))).collect();
    let mounts: Vec<String> = mounts.iter().copied().chain(private)
        .map(|(d, t, s, opt)| format!(r#"{{"destination":{},"type":{},"source":{},"options":[{opt}]}}"#, json(d), json(t), json(s)))
        .collect();
    let ns: Vec<String> = ["pid", "ipc", "uts", "mount", "network", "user"].iter().map(|n| format!(r#"{{"type":"{n}"}}"#)).collect();
    // the ids of the namespace that runsc runs in: see own_users
    let ids = format!(r#"{{"containerID":0,"hostID":0,"size":{IDS}}}"#);
    let calls: Vec<String> = SYSCALLS.lines().chain(SPARE_SYSCALLS).map(json).collect();
    format!(
        r#"{{"ociVersion":"1.0.2","hostname":"localhost","root":{{"path":{},"readonly":false}},
"process":{{"terminal":false,"user":{{"uid":{USER},"gid":{USER}}},"cwd":"/","args":["/gvp/bin/gvp-inner","{}x{}x24",{}],
"env":["PATH=/usr/bin:/bin"{}],"noNewPrivileges":true,"capabilities":{{}}}},
"mounts":[{}],"linux":{{"namespaces":[{}],"uidMappings":[{ids}],"gidMappings":[{ids}],
"seccomp":{{"defaultAction":"SCMP_ACT_ERRNO","defaultErrnoRet":{},"architectures":["SCMP_ARCH_X86_64"],"syscalls":[{{"names":[{}],"action":"SCMP_ACT_ALLOW"}}]}}}}}}"#,
        json(o.root.to_str().unwrap_or("")), o.width, o.height, copies.join(","), if o.tor_control { r#","GVP_TOR_CONTROL=1""# } else { "" }, mounts.join(","), ns.join(","),
        libc::ENOSYS, calls.join(",")
    )
}

/// A tmpfs for the frame buffer's file and nothing else: `/run`, which belongs
/// to the whole qube, would be as easy to fill as this. The session's memory
/// cgroup pays for its pages, because the session writes them.
fn mount_fb(dir: &Path, o: &Opts, owner: u32) -> Result<()> {
    let size = surface::FB_HEADER + 4 * u64::from(o.width) * u64::from(o.height) + 8192;
    let at = CString::new(dir.as_os_str().as_bytes())?;
    let options = CString::new(format!("size={size},nr_inodes=8,mode=0700,uid={owner},gid={owner}"))?;
    let r = unsafe { libc::mount(c"gvpool-fb".as_ptr(), at.as_ptr(), c"tmpfs".as_ptr(), libc::MS_NOSUID | libc::MS_NODEV, options.as_ptr().cast()) };
    if r == 0 { Ok(()) } else { Err(Error::other(format!("tmpfs for the frame buffer: {}", Error::last_os_error()))) }
}

/// Removes the directory of a session whose processes are gone.
pub fn remove_dir(dir: &Path) -> Result<()> {
    if let Ok(fb) = CString::new(dir.join("fb").as_os_str().as_bytes()) {
        // fails if it is not mounted
        unsafe { libc::umount2(fb.as_ptr(), libc::MNT_DETACH | libc::UMOUNT_NOFOLLOW) };
    }
    fs::remove_dir_all(dir)
}

/// gvpool.service keeps gvpoold and its helpers from the qube's OOM killer. A
/// session must not inherit that, or everything else in the qube goes first.
/// For between fork and exec: system calls only.
fn normal_oom_score() -> bool {
    unsafe {
        let f = libc::open(c"/proc/self/oom_score_adj".as_ptr(), libc::O_WRONLY | libc::O_CLOEXEC);
        f >= 0 && libc::write(f, c"0".as_ptr().cast(), 1) == 1 && libc::close(f) == 0
    }
}

/// Moves this process into a user namespace in which `map` ("0 FIRST COUNT")
/// are all the ids there are, as its root, and into a mount namespace that
/// belongs to that. gVisor needs a root to set a sandbox up; this one has no
/// rights in the qube.
/// For between fork and exec: system calls only.
fn own_users(map: &[u8]) -> bool {
    unsafe {
        let (mut go, mut st) = ([0; 2], 0);
        if libc::pipe2(go.as_mut_ptr(), libc::O_CLOEXEC) != 0 {
            return false;
        }
        // The map has to come from outside of the new namespace.
        let helper = libc::fork();
        if helper == 0 {
            libc::close(go[1]);
            let mut byte = 0u8;
            let ok = libc::read(go[0], (&raw mut byte).cast(), 1) == 1 && ["uid_map", "gid_map"].iter().all(|name| {
                let mut path = [0; 40];
                let _ = write!(&mut path[..39], "/proc/{}/{name}", libc::getppid());
                let f = libc::open(path.as_ptr().cast(), libc::O_WRONLY | libc::O_CLOEXEC);
                f >= 0 && libc::write(f, map.as_ptr().cast(), map.len()) == map.len() as isize
            });
            libc::_exit(!ok as i32);
        }
        let ok = helper > 0 && libc::unshare(libc::CLONE_NEWUSER | libc::CLONE_NEWNS) == 0 && libc::write(go[1], [0u8].as_ptr().cast(), 1) == 1;
        let error = *libc::__errno_location();
        libc::close(go[0]);
        libc::close(go[1]);
        let written = helper > 0 && libc::waitpid(helper, &mut st, 0) == helper && st == 0;
        if !ok {
            *libc::__errno_location() = error;
        }
        ok && written && libc::setgroups(0, std::ptr::null()) == 0 && libc::setresgid(0, 0, 0) == 0 && libc::setresuid(0, 0, 0) == 0
    }
}

impl Session {
    /// `urgent` tells whether somebody waits for a session.
    pub fn start(o: &Opts, id: u64, urgent: &dyn Fn() -> bool) -> Result<Session> {
        // stands in for the picture until that is there; opened here, because
        // an error after the spawn would leave the sandbox running
        let null = File::open("/dev/null")?;
        let dir = o.run.join(format!("session-{id}"));
        let _ = remove_dir(&dir);
        fs::create_dir_all(dir.join("fb"))?;
        fs::set_permissions(&dir, fs::Permissions::from_mode(0o711))?;
        let ids = first_id(id);
        fs::write(dir.join("config.json"), oci_config(o, &dir))?;
        // Where runsc keeps its state. Nothing outside of the sandbox reads it.
        let state = dir.join("runsc");
        fs::create_dir(&state)?;
        fs::set_permissions(&state, fs::Permissions::from_mode(0o700))?;
        std::os::unix::fs::chown(&state, Some(ids), Some(ids))?;

        let group = o.cgroup.group(&id.to_string(), o.session_mib, o.waiting_mib)?;
        let (ctl, ctl_in) = UnixStream::pair()?;
        let (tor, tor_in) = UnixStream::pair()?;
        let log = || -> Result<Stdio> {
            Ok(match &o.session_log {
                Some(d) => fs::OpenOptions::new().append(true).create(true).open(d.join(format!("session-{id}.log")))?.into(),
                None => Stdio::null(),
            })
        };
        let mut cmd = Command::new(&o.runsc);
        cmd.arg("--root").arg(&state)
            // Without directfs only the gofer touches files of the qube, and the
            // sandbox has neither capabilities nor system calls for them.
            .args(["--platform=systrap", "--network=none", "--ignore-cgroups", "--overlay2=root:memory", "--host-uds=none", "--directfs=false", "run", "-pass-fd=3:3", "-pass-fd=4:4", "-bundle"])
            .arg(&dir).arg(format!("gvp-{id}"))
            .stdin(Stdio::null()).stdout(log()?).stderr(log()?);
        let procs = fs::OpenOptions::new().write(true).open(group.dir.join("cgroup.procs"))?;
        let map = format!("0 {ids} {IDS}\n");
        let fds = [ctl_in.as_raw_fd(), tor_in.as_raw_fd(), procs.as_raw_fd()];
        unsafe {
            cmd.pre_exec(move || {
                // Into the cgroup first, so that nothing of the session is
                // ever outside. Then 3 and 4, by way of numbers that cannot
                // be in the way.
                let ok = libc::write(fds[2], c"0".as_ptr().cast(), 1) == 1 && normal_oom_score();
                let (a, b) = (libc::fcntl(fds[0], libc::F_DUPFD_CLOEXEC, 10), libc::fcntl(fds[1], libc::F_DUPFD_CLOEXEC, 10));
                if ok && a >= 0 && b >= 0 && libc::dup2(a, 3) == 3 && libc::dup2(b, 4) == 4 && own_users(map.as_bytes()) {
                    Ok(())
                } else {
                    Err(Error::last_os_error())
                }
            });
        }
        let mut spawn = || cmd.spawn().map_err(|e| Error::new(e.kind(), format!("{}: {e}", o.runsc.display())));
        let child = match mount_fb(&dir.join("fb"), o, ids + USER).and_then(|()| spawn()) {
            Ok(c) => c,
            Err(e) => {
                group.remove();
                let _ = remove_dir(&dir);
                return Err(e);
            }
        };
        drop((ctl_in, tor_in, procs));
        let mut s = Session {
            id, dir, group, child, ctl, input: Decoder::new(Link::SessionToBridge), fb: null,
            tor: Some(tor), tor_desk: None, window: BTreeMap::new(),
        };
        match s.prepare(o.start_timeout, urgent) {
            Ok(()) => Ok(s),
            Err(e) => {
                s.end();
                Err(e)
            }
        }
    }

    fn prepare(&mut self, limit: Duration, urgent: &dyn Fn() -> bool) -> Result<()> {
        self.wait_until_quiet(limit, urgent)?;
        // The session could have put a link or a FIFO there.
        self.fb = fs::OpenOptions::new().read(true).custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK).open(self.dir.join("fb/Xvfb_screen0"))?;
        if !self.fb.metadata()?.is_file() {
            return Err(Error::other("frame buffer is no file"));
        }
        self.group.freeze(true)?;
        self.ctl.set_nonblocking(true)
    }

    pub fn alive(&mut self) -> bool {
        matches!(self.child.try_wait(), Ok(None))
    }

    pub fn cgroup(&self) -> &std::path::Path {
        &self.group.dir
    }

    pub fn cpu_secs(&self) -> f32 {
        self.group.cpu().unwrap_or(0) as f32 / 1e6
    }

    fn wait_until_quiet(&mut self, limit: Duration, urgent: &dyn Fn() -> bool) -> Result<()> {
        let begin = Instant::now();
        let (mut painted, mut quiet, mut cpu, mut full_share) = (None::<Instant>, 0, 0, false);
        loop {
            // Beside busy browsers the small share could last until the limit.
            if !full_share && (begin.elapsed() > limit / 3 || urgent()) {
                self.group.full_share()?;
                full_share = true;
            }
            // Messages are read all the time, or painting would wait for us.
            let next = Instant::now() + QUIET_INTERVAL;
            while let Some(left) = next.checked_duration_since(Instant::now()).filter(|d| !d.is_zero()) {
                self.ctl.set_read_timeout(Some(left))?;
                let mut buf = [0; 16384];
                match self.ctl.read(&mut buf) {
                    Ok(0) => return Err(Error::other("session ended while starting")),
                    Ok(n) => self.input.push(&buf[..n]),
                    Err(e) if matches!(e.kind(), ErrorKind::WouldBlock | ErrorKind::Interrupted) => {}
                    Err(e) => return Err(e),
                }
                while let Some(m) = self.pop()? {
                    if m.ty == proto::READY {
                        painted = Some(Instant::now());
                    }
                }
            }
            let now = self.group.cpu()?;
            quiet = if painted.is_some() && now - cpu < QUIET_CPU_US { quiet + 1 } else { 0 };
            cpu = now;
            if quiet >= QUIET_COUNT || painted.is_some_and(|t| t.elapsed() > QUIET_CAP) {
                return Ok(());
            }
            if begin.elapsed() > limit {
                return Err(Error::new(ErrorKind::TimedOut, "session does not get ready"));
            }
        }
    }

    /// The next message, remembered if it describes the window.
    pub fn pop(&mut self) -> Result<Option<Msg>> {
        let m = self.input.pop().map_err(|e| Error::new(ErrorKind::InvalidData, format!("session sent {e:?}")))?;
        if let Some(m) = m.as_ref().filter(|m| matches!(m.ty, proto::CONFIGURE | proto::WMNAME | proto::CURSOR)) {
            self.window.insert(m.ty, m.clone());
        }
        Ok(m)
    }

    /// Lets the session run and opens its way to tor. Before this nothing
    /// reads the other end of its descriptor 4.
    pub fn hand_out(&mut self, o: &'static Opts) -> Result<()> {
        self.group.full_share()?;
        self.group.freeze(false)?;
        if let Some(desk) = self.tor.take() {
            let id = self.id;
            self.tor_desk = Some(std::thread::spawn(move || tor::serve(&o.tor_command, id, desk)));
        }
        Ok(())
    }

    /// Kills whatever is left and removes every trace.
    pub fn end(mut self) {
        self.group.remove();
        let _ = self.child.wait();
        if let Some(desk) = self.tor_desk.take() {
            let _ = desk.join(); // it ends with the session, and its call with it
        }
        if let Err(e) = remove_dir(&self.dir) {
            eprintln!("gvpoold: {}: {e}", self.dir.display());
        }
    }
}

/// Writes what fits; the rest stays in `out`.
pub fn flush(s: &mut UnixStream, out: &mut Vec<u8>) -> Result<()> {
    while !out.is_empty() {
        match s.write(out) {
            Ok(0) => return Err(ErrorKind::WriteZero.into()),
            Ok(n) => drop(out.drain(..n)),
            Err(e) if e.kind() == ErrorKind::WouldBlock => return Ok(()),
            Err(e) if e.kind() == ErrorKind::Interrupted => {}
            Err(e) => return Err(e),
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_frame_buffer_has_room_and_nothing_else() {
        let dir = std::env::temp_dir().join(format!("gvpoold-fb-{}", std::process::id()));
        let o = ["--screen", "800x600", "--no-memory-limit", "--cgroup", dir.join("cgroup").to_str().unwrap()].map(String::from);
        let o = Opts::parse(o.into_iter()).unwrap();
        fs::create_dir(dir.join("fb")).unwrap();
        let mounted = mount_fb(&dir.join("fb"), &o, 0);
        if mounted.is_ok() {
            fs::write(dir.join("fb/Xvfb_screen0"), vec![1; surface::FB_HEADER as usize + 800 * 600 * 4]).unwrap();
            assert_eq!(fs::write(dir.join("fb/more"), [1; 16384]).unwrap_err().kind(), ErrorKind::StorageFull);
            assert!((0..8).any(|n| File::create(dir.join(format!("fb/{n}"))).is_err()));
        } else {
            eprintln!("skipped, needs root: {mounted:?}");
        }
        remove_dir(&dir).unwrap();
    }

    #[test]
    fn a_session_does_not_inherit_the_oom_score() {
        let score = |normal: bool| {
            let mut cmd = Command::new("cat");
            cmd.arg("/proc/self/oom_score_adj");
            // 500 stands for the service's -900, which only root may set
            unsafe { cmd.pre_exec(move || {
                fs::write("/proc/self/oom_score_adj", "500")?;
                if !normal || normal_oom_score() { Ok(()) } else { Err(Error::last_os_error()) }
            }) };
            String::from_utf8(cmd.output().unwrap().stdout).unwrap()
        };
        assert_eq!((score(false).trim(), score(true).trim()), ("500", "0"));
    }
}
