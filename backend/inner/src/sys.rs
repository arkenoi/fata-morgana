//! Processes, signals and descriptors.

use std::ffi::CString;
use std::io::{Error, ErrorKind, Read, Result, Write};
use std::net::Shutdown;
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd, RawFd};
use std::os::unix::net::UnixStream;
use std::time::Duration;

pub fn cvt(r: libc::c_int) -> Result<libc::c_int> {
    if r < 0 {
        Err(Error::last_os_error())
    } else {
        Ok(r)
    }
}

pub fn pipe() -> Result<(OwnedFd, OwnedFd)> {
    let mut p = [0; 2];
    cvt(unsafe { libc::pipe2(p.as_mut_ptr(), libc::O_CLOEXEC) })?;
    Ok(unsafe { (OwnedFd::from_raw_fd(p[0]), OwnedFd::from_raw_fd(p[1])) })
}

pub fn set_nonblocking(fd: RawFd) -> Result<()> {
    let f = cvt(unsafe { libc::fcntl(fd, libc::F_GETFL) })?;
    cvt(unsafe { libc::fcntl(fd, libc::F_SETFL, f | libc::O_NONBLOCK) }).map(drop)
}

pub fn set_cloexec(fd: RawFd, on: bool) -> Result<()> {
    cvt(unsafe { libc::fcntl(fd, libc::F_SETFD, if on { libc::FD_CLOEXEC } else { 0 }) }).map(drop)
}

/// SIGCHLD as a descriptor. Children must unblock it: see [`spawn`].
pub fn child_signals() -> Result<OwnedFd> {
    unsafe {
        let mut set = std::mem::zeroed();
        libc::sigemptyset(&mut set);
        libc::sigaddset(&mut set, libc::SIGCHLD);
        cvt(libc::sigprocmask(libc::SIG_BLOCK, &set, std::ptr::null_mut()))?;
        Ok(OwnedFd::from_raw_fd(cvt(libc::signalfd(-1, &set, libc::SFD_CLOEXEC | libc::SFD_NONBLOCK))?))
    }
}

/// Starts a program with /dev/null as stdin. `keep` stays open in it, all
/// other descriptors above 2 are close-on-exec already.
pub fn spawn(argv: &[&str], env: &[String], cwd: &str, keep: &[RawFd]) -> Result<libc::pid_t> {
    let c = |s: &str| CString::new(s).map_err(|_| Error::from(ErrorKind::InvalidInput));
    let args = argv.iter().map(|s| c(s)).collect::<Result<Vec<_>>>()?;
    let vars = env.iter().map(|s| c(s)).collect::<Result<Vec<_>>>()?;
    let cwd = c(cwd)?;
    let null = c("/dev/null")?;
    let ptrs = |v: &[CString]| v.iter().map(|s| s.as_ptr()).chain([std::ptr::null()]).collect::<Vec<_>>();
    let (argp, envp) = (ptrs(&args), ptrs(&vars));
    match cvt(unsafe { libc::fork() })? {
        0 => unsafe {
            // only async-signal-safe calls from here
            let mut set = std::mem::zeroed();
            libc::sigemptyset(&mut set);
            libc::sigprocmask(libc::SIG_SETMASK, &set, std::ptr::null_mut());
            libc::signal(libc::SIGPIPE, libc::SIG_DFL);
            libc::setsid();
            for &fd in keep {
                libc::fcntl(fd, libc::F_SETFD, 0);
            }
            let n = libc::open(null.as_ptr(), libc::O_RDONLY);
            if n >= 0 && libc::dup2(n, 0) == 0 && libc::chdir(cwd.as_ptr()) == 0 {
                if n > 2 {
                    libc::close(n);
                }
                libc::execve(argp[0], argp.as_ptr(), envp.as_ptr());
            }
            libc::_exit(127)
        },
        pid => Ok(pid),
    }
}

/// Reaps what has ended; returns the pids.
pub fn reap() -> Vec<(libc::pid_t, libc::c_int)> {
    let mut gone = Vec::new();
    loop {
        let mut st = 0;
        match unsafe { libc::waitpid(-1, &mut st, libc::WNOHANG) } {
            p if p > 0 => gone.push((p, st)),
            _ => return gone,
        }
    }
}

/// All processes of the sandbox that are not threads or zombies.
pub fn processes() -> Vec<libc::pid_t> {
    let Ok(dir) = std::fs::read_dir("/proc") else { return Vec::new() };
    dir.flatten()
        .filter_map(|e| e.file_name().to_str()?.parse().ok())
        .filter(|pid| {
            let stat = std::fs::read_to_string(format!("/proc/{pid}/stat")).unwrap_or_default();
            stat.rsplit(") ").next().is_some_and(|s| !s.is_empty() && !s.starts_with(['Z', 'X']))
        })
        .collect()
}

pub fn poll(fds: &mut [libc::pollfd], timeout: i32) -> Result<()> {
    match cvt(unsafe { libc::poll(fds.as_mut_ptr(), fds.len() as libc::nfds_t, timeout) }) {
        Err(e) if e.kind() != ErrorKind::Interrupted => Err(e),
        _ => Ok(()),
    }
}

pub fn pollfd(fd: RawFd, events: libc::c_short) -> libc::pollfd {
    libc::pollfd { fd, events, revents: 0 }
}

/// `qtb-socks -q` runs this in place of qrexec-client-vm: its stdin is one end
/// of the multiplexed connection, `other` leads out of the sandbox.
pub fn relay(other: RawFd) -> Result<()> {
    fn copy(from: RawFd, to: RawFd) -> Result<()> {
        // both are owned by the process and never closed by this function
        let (mut r, mut w) = unsafe {
            (std::mem::ManuallyDrop::new(std::fs::File::from_raw_fd(from)), std::mem::ManuallyDrop::new(std::fs::File::from_raw_fd(to)))
        };
        let mut buf = vec![0; 65536];
        loop {
            let n = r.read(&mut buf)?;
            if n == 0 {
                return cvt(unsafe { libc::shutdown(w.as_raw_fd(), libc::SHUT_WR) }).map(drop);
            }
            w.write_all(&buf[..n])?;
        }
    }
    let out = std::thread::spawn(move || copy(0, other));
    copy(other, 0)?;
    out.join().map_err(|_| Error::from(ErrorKind::Other))?
}

/// Connects a control connection of the browser with tor, through qtb-socks.
/// That one drops connections for a moment after the gate has opened, so the
/// first request is sent again until something answers it.
pub fn control(mut browser: UnixStream, socks: &str) -> Result<()> {
    let (mut first, mut reply) = (vec![0; 4096], vec![0; 4096]);
    let n = browser.read(&mut first)?;
    for _ in 0..100 {
        let Ok(mut tor) = UnixStream::connect(socks) else { return Ok(()) };
        let answered = tor.write_all(&first[..n]).and_then(|()| tor.read(&mut reply)).unwrap_or(0);
        if answered == 0 {
            std::thread::sleep(Duration::from_millis(20));
            continue;
        }
        browser.write_all(&reply[..answered])?;
        let (mut from, mut to) = (browser.try_clone()?, tor.try_clone()?);
        let up = std::thread::spawn(move || {
            let _ = std::io::copy(&mut from, &mut to);
            to.shutdown(Shutdown::Write)
        });
        let _ = std::io::copy(&mut tor, &mut browser);
        let _ = browser.shutdown(Shutdown::Both);
        let _ = up.join();
        return Ok(());
    }
    Ok(())
}
