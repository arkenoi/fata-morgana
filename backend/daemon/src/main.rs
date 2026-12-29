//! gvpoold: keeps started Tor Browsers waiting in the backend qube and shows
//! each through a proxy qube.
//!
//! A proxy connects (qrexec service gvp.Display) when the user has asked it for
//! a browser, learns the picture size and grants its pages. When dom0's GUI
//! daemon is connected to the proxy too, it says ACTIVATE; only then a waiting
//! session is taken, thawed and connected to tor. A session serves one proxy and is destroyed with the
//! connection. After the last used session the whole qube is given up
//! (`--recycle`), so that nothing outlives the sessions it saw.

mod cgroup;
mod link;
mod session;
mod surface;
mod tor;

use session::Session;
use std::collections::VecDeque;
use std::io::{Error, ErrorKind, Result};
use std::os::unix::fs::PermissionsExt;
use std::os::unix::net::UnixListener;
use std::path::PathBuf;
use std::process::Command;
use std::sync::{Condvar, Mutex, MutexGuard};
use std::time::{Duration, Instant};

pub struct Opts {
    pub width: u32,
    pub height: u32,
    pool: usize,
    max: usize,
    pub session_mib: u64,
    reserve_mib: u64,
    pub root: PathBuf,
    pub run: PathBuf,
    pub runsc: PathBuf,
    listen: PathBuf,
    pub tor_command: Vec<String>,
    pub tor_control: bool,
    recycle: Vec<String>,
    pub start_timeout: Duration,
    pub session_log: Option<PathBuf>,
    pub fake_grants: Option<PathBuf>,
    pub cgroup: cgroup::Parent,
}

const USAGE: &str = "usage: gvpoold --screen WxH [options]
  --screen WxH          size of dom0's screen
  --pool N              sessions kept waiting (1)
  --session-mib N       memory limit of a session (1500)
  --reserve-mib N       memory of the qube that is not for sessions (700)
  --max N               sessions at the same time, waiting ones included (as
                        many as the qube has memory for, and never more)
  --root DIR            root file system of the sessions (/usr/lib/gvpool/root)
  --run DIR             work directory, on tmpfs (/run/gvpool)
  --runsc FILE          gVisor (/usr/lib/gvpool/runsc)
  --listen SOCKET       where proxies connect (/run/gvpool/display.sock)
  --tor-command 'CMD'   run with the session's tor connection as stdin and stdout
                        (/usr/bin/qrexec-client-vm --use-stdin-socket @default qtb.SocksMux);
                        run again with qtb.SocksMux+again when that has ended
  --tor-control         the other end of that has a control port too (the tor
                        unikernel, not qtb-muxd): the browser shows circuits
  --recycle 'CMD'       run when the last used session has ended (nothing)
  --start-timeout S     (60)
  --session-log DIR     keep what sessions print; it can tell what was browsed
for tests:
  --cgroup DIR          cgroup to use instead of the own one
  --no-memory-limit     do without the memory and pids controllers
  --fake-grants DIR     files in DIR stand for granted pages";

impl Opts {
    fn parse(args: impl Iterator<Item = String>) -> std::result::Result<Opts, String> {
        let words = |s: &str| s.split_whitespace().map(String::from).collect::<Vec<_>>();
        let mut o = Opts {
            width: 0, height: 0, pool: 1, max: 0, session_mib: 1500, reserve_mib: 700, root: "/usr/lib/gvpool/root".into(), run: "/run/gvpool".into(),
            runsc: "/usr/lib/gvpool/runsc".into(), listen: "/run/gvpool/display.sock".into(),
            tor_command: words("/usr/bin/qrexec-client-vm --use-stdin-socket @default qtb.SocksMux"), tor_control: false, recycle: vec![],
            start_timeout: Duration::from_secs(60), session_log: None, fake_grants: None,
            cgroup: cgroup::Parent::default(),
        };
        let (mut cg, mut limits) = (None::<PathBuf>, true);
        let mut args = args;
        while let Some(a) = args.next() {
            if a == "--no-memory-limit" {
                limits = false;
                continue;
            }
            if a == "--tor-control" {
                o.tor_control = true;
                continue;
            }
            let v = args.next().ok_or(USAGE)?;
            let num = || v.parse::<u32>().map_err(|_| format!("{a}: {v:?} is not a number"));
            match a.as_str() {
                "--screen" => {
                    let size = v.split_once('x').and_then(|(w, h)| Some((w.parse().ok()?, h.parse().ok()?)));
                    (o.width, o.height) = size.ok_or(format!("--screen: {v:?} is not WxH"))?;
                }
                "--pool" => o.pool = num()? as usize,
                "--max" => o.max = num()? as usize,
                "--session-mib" => o.session_mib = num()?.into(),
                "--reserve-mib" => o.reserve_mib = num()?.into(),
                "--root" => o.root = v.into(),
                "--run" => o.run = v.into(),
                "--runsc" => o.runsc = v.into(),
                "--listen" => o.listen = v.into(),
                "--tor-command" => o.tor_command = words(&v),
                "--recycle" => o.recycle = words(&v),
                "--start-timeout" => o.start_timeout = Duration::from_secs(num()?.into()),
                "--session-log" => o.session_log = Some(v.into()),
                "--fake-grants" => o.fake_grants = Some(v.into()),
                "--cgroup" => cg = Some(v.into()),
                _ => return Err(USAGE.into()),
            }
        }
        if !(200..=proto::MAX_WIDTH).contains(&o.width) || !(100..=proto::MAX_HEIGHT).contains(&o.height) {
            return Err(format!("--screen is missing or out of range\n{USAGE}"));
        }
        if o.tor_command.is_empty() || o.session_mib == 0 {
            return Err(USAGE.into());
        }
        if limits {
            o.max = sessions(mem_total_mib().map_err(|e| format!("/proc/meminfo: {e}"))?, o.reserve_mib, o.session_mib, o.max)?;
        } else if o.max == 0 {
            o.max = 3;
        }
        o.pool = o.pool.min(o.max);
        let cg = match &cg {
            Some(d) => cgroup::Parent::at(d, limits),
            None => cgroup::Parent::own(limits),
        };
        o.cgroup = cg.map_err(|e| format!("cgroup: {e}"))?;
        Ok(o)
    }
}

fn mem_total_mib() -> Result<u64> {
    let s = std::fs::read_to_string("/proc/meminfo")?;
    let kib = s.lines().find_map(|l| l.strip_prefix("MemTotal:")?.trim().strip_suffix("kB")?.trim().parse::<u64>().ok());
    kib.map(|k| k / 1024).ok_or_else(|| Error::other("no MemTotal"))
}

/// How many sessions may exist at the same time, so that each can use its
/// whole limit. `wanted`: 0 for as many as possible.
fn sessions(total: u64, reserve: u64, each: u64, wanted: usize) -> std::result::Result<usize, String> {
    let fit = (total.saturating_sub(reserve) / each) as usize;
    if fit < wanted.max(1) {
        return Err(format!(
            "{} session(s) of {each} MiB and {reserve} MiB for the rest do not fit into {total} MiB; the qube needs {} MiB",
            wanted.max(1), reserve + each * wanted.max(1) as u64
        ));
    }
    Ok(if wanted == 0 { fit } else { wanted })
}

/// How long a proxy waits for the end of another's session when all are in
/// use: closing one window and opening the next must work.
const BUSY_AFTER: Duration = Duration::from_secs(5);
/// From a proxy's connection to its ACTIVATE; it waits only for dom0.
pub const PROXY_TIMEOUT: Duration = Duration::from_secs(60);

#[derive(Default)]
struct Pool {
    ready: VecDeque<Session>,
    count: Count,
}

#[derive(Default)]
struct Count {
    /// proxies that are connected and have not got a session yet
    visitors: usize,
    /// those of them that want one now
    waiting: usize,
    active: usize,
    /// a session was in use
    used: bool,
    /// no more sessions: the qube is about to go
    closing: bool,
}

impl Count {
    /// Is it time to give up the qube? Not while a proxy is there: it was
    /// told that it gets a browser.
    fn spent(&self) -> bool {
        self.used && self.active == 0 && self.visitors == 0
    }
    fn wants_more(&self, ready: usize, o: &Opts) -> bool {
        ready < o.pool.max(self.waiting) && ready + self.active < o.max && !self.closing
    }
}

/// Why there is no session for a proxy.
pub enum Refusal {
    Busy,
    Other(Error),
}

pub struct Shared {
    pub o: Opts,
    pool: Mutex<Pool>,
    changed: Condvar,
}

impl Shared {
    fn lock(&self) -> MutexGuard<'_, Pool> {
        self.pool.lock().unwrap()
    }

    /// Starts sessions one after the other, so that a refill takes at most
    /// one CPU's worth of time from the session in use.
    fn fill(&self) -> ! {
        let (mut next, mut failures) = (1, 0);
        loop {
            let p = self.lock();
            let short = |p: &mut Pool| p.count.wants_more(p.ready.len(), &self.o);
            drop(self.changed.wait_while(p, |p| !short(p)).unwrap());
            let t = Instant::now();
            match Session::start(&self.o, next, &|| self.lock().count.waiting > 0) {
                Ok(s) => {
                    failures = 0;
                    let mut p = self.lock();
                    if p.count.closing {
                        drop(p);
                        s.end();
                    } else {
                        eprintln!("gvpoold: session {next} ready after {:.2} s, {:.2} s of CPU time", t.elapsed().as_secs_f32(), s.cpu_secs());
                        p.ready.push_back(s);
                        self.changed.notify_all();
                    }
                }
                Err(e) => {
                    failures += 1;
                    eprintln!("gvpoold: session {next}: {e}{}", if self.o.session_log.is_none() { " (see --session-log)" } else { "" });
                    std::thread::sleep(Duration::from_secs(1 << failures.min(5)));
                }
            }
            next += 1;
        }
    }

    /// A proxy is here. False: this qube is about to go.
    pub fn enter(&self) -> bool {
        let c = &mut self.lock().count;
        c.visitors += !c.closing as usize;
        !c.closing
    }

    /// It is gone without a session.
    pub fn leave(&self) {
        let mut p = self.lock();
        p.count.visitors -= 1;
        self.settle(p);
    }

    /// Takes a waiting session for a proxy that has entered, or waits for one.
    /// With a session the proxy is no visitor any more.
    pub fn take(&self) -> std::result::Result<Session, Refusal> {
        let mut p = self.lock();
        p.count.waiting += 1;
        self.changed.notify_all();
        let begin = Instant::now();
        let got = loop {
            if let Some(mut s) = p.ready.pop_front() {
                if s.alive() {
                    p.count.active += 1;
                    p.count.visitors -= 1;
                    p.count.used = true;
                    break Ok(s);
                }
                eprintln!("gvpoold: session {} died while waiting", s.id);
                s.end();
                continue;
            }
            let full = p.count.active >= self.o.max;
            let limit = if full { BUSY_AFTER } else { self.o.start_timeout * 2 };
            match limit.checked_sub(begin.elapsed()) {
                Some(left) => p = self.changed.wait_timeout(p, left).unwrap().0,
                None if full => break Err(Refusal::Busy),
                None => break Err(Refusal::Other(Error::new(ErrorKind::TimedOut, "no session"))),
            }
        };
        p.count.waiting -= 1;
        self.changed.notify_all();
        got
    }

    /// Ends a used session and, if it was the last one, everything.
    pub fn done(&self, s: Session) {
        eprintln!("gvpoold: session {} over", s.id);
        s.end();
        let mut p = self.lock();
        p.count.active -= 1;
        self.settle(p);
    }

    fn settle(&self, mut p: MutexGuard<'_, Pool>) {
        if p.count.spent() && !p.count.closing && !self.o.recycle.is_empty() {
            p.count.closing = true;
            p.ready.drain(..).for_each(Session::end);
            eprintln!("gvpoold: recycling");
            match Command::new(&self.o.recycle[0]).args(&self.o.recycle[1..]).status() {
                Ok(st) if st.success() => std::process::exit(0),
                r => eprintln!("gvpoold: {:?}: {r:?}", self.o.recycle),
            }
        }
        self.changed.notify_all();
    }
}

fn main() {
    let o = Opts::parse(std::env::args().skip(1)).unwrap_or_else(|e| {
        eprintln!("{e}");
        std::process::exit(2);
    });
    if let Err(e) = run(o) {
        eprintln!("gvpoold: {e}");
        std::process::exit(1);
    }
}

fn run(o: Opts) -> Result<()> {
    for f in [&o.runsc, &o.root.join("gvp/bin/gvp-inner")] {
        std::fs::metadata(f).map_err(|e| Error::new(e.kind(), format!("{}: {e}", f.display())))?;
    }
    std::fs::create_dir_all(o.run.join("runsc"))?;
    if let Some(d) = &o.session_log {
        std::fs::create_dir_all(d)?;
    }
    // What a daemon that was killed left behind; its processes went with
    // their cgroups already. (runsc/null-netns is a mount of gVisor's that
    // all sandboxes share; it stays.)
    let stale = |e: &std::fs::DirEntry, prefix: &str| e.file_name().to_string_lossy().starts_with(prefix);
    for e in std::fs::read_dir(&o.run)?.flatten().filter(|e| stale(e, "session-")) {
        std::fs::remove_dir_all(e.path())?;
    }
    for e in std::fs::read_dir(o.run.join("runsc"))?.flatten().filter(|e| stale(e, "gvp-") || stale(e, "runsc-gvp-")) {
        std::fs::remove_file(e.path())?;
    }
    let _ = std::fs::remove_file(&o.listen);
    let listener = UnixListener::bind(&o.listen)?;
    // qrexec-agent connects as root; nobody else has business here
    std::fs::set_permissions(&o.listen, std::fs::Permissions::from_mode(0o600))?;
    let shared: &'static Shared = Box::leak(Box::new(Shared { o, pool: Mutex::default(), changed: Condvar::new() }));
    std::thread::spawn(|| shared.fill());
    eprintln!("gvpoold: listening; {} waiting session(s), {} at most, {} MiB each", shared.o.pool, shared.o.max, shared.o.session_mib);
    for proxy in listener.incoming() {
        let proxy = proxy?;
        std::thread::spawn(move || match link::serve(shared, proxy) {
            Ok(()) => {}
            Err(e) => eprintln!("gvpoold: proxy: {e}"),
        });
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn sessions_fit_into_memory() {
        assert_eq!(sessions(3900, 700, 1500, 0), Ok(2));
        assert_eq!(sessions(3699, 700, 1500, 0), Ok(1));
        assert_eq!(sessions(3900, 700, 1500, 1), Ok(1));
        assert!(sessions(3900, 700, 1500, 3).is_err());
        assert!(sessions(2000, 700, 1500, 0).is_err());
        assert!(sessions(500, 700, 1500, 0).is_err());
    }

    #[test]
    fn the_qube_is_given_up_after_the_last_browser_and_not_under_a_visitor() {
        let mut c = Count { visitors: 1, ..Count::default() };
        assert!(!c.spent());
        c.visitors = 0; // it went away unused: nothing to clean up
        assert!(!c.spent());
        (c.active, c.used) = (1, true);
        assert!(!c.spent());
        (c.active, c.visitors) = (0, 1); // closed while the next one was asked for
        assert!(!c.spent());
        c.visitors = 0;
        assert!(c.spent());
    }
}
