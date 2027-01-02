//! gvp-inner: process 1 of a session, inside the gVisor sandbox.
//!
//! Starts the X server, the SOCKS relay and Tor Browser, manages the
//! browser's windows and talks to the bridge outside through descriptor 3.
//! Descriptor 4 is the only way to tor, and nobody answers there before the
//! window is given out. Nothing here is trusted by the outside, and nothing
//! here keeps the browser from tor: what it asks for before that waits in the
//! relay.

mod cursors;
mod files;
mod links;
mod panel;
mod sys;
mod wm;

use files::{Downloads, Incoming, Outgoing};
use links::Links;
use panel::Click;
use proto::{Decoder, Link, Msg};
use std::io::{BufRead, ErrorKind, Read, Write};
use std::mem::ManuallyDrop;
use std::os::fd::{AsRawFd, FromRawFd, RawFd};
use std::os::unix::fs::PermissionsExt;
use std::os::unix::net::UnixListener;
use std::path::Path;
use std::sync::mpsc;
use std::time::{Duration, Instant};
use wm::{Res, Wm};

const BRIDGE: RawFd = 3;
const TOR: RawFd = 4;
/// What the X server draws into; the outside has it, too.
const FRAME_BUFFER: RawFd = 5;
const FB_DIR: &str = "/run/qtb/fb";
const DISPLAY: &str = ":0";
/// Appears when the window is given out. Nothing of gvpool waits for it but
/// the stand-in for the browser in test/bench.
const GIVEN_OUT: &str = "/run/qtb/activated";
const SOCKS_DIR: &str = "/run/qtb/socks";
const SOCKS: &str = "/run/qtb/socks/socks.sock";
const CONTROL: &str = "/run/qtb/control.sock";
/// Set by gvpoold when the tor qube answers control connections beside SOCKS
/// ones: a connection that begins with a letter instead of 5.
const CONTROL_WANTED: &str = "GVP_TOR_CONTROL";
/// The number of the descriptor on which a relay tells the state of the
/// connection to the tor qube.
const STATE: &str = "GVP_TOR_STATE";
/// So long without one is worth a message.
const PATIENCE: Duration = Duration::from_millis(1500);
const NO_TOR: &str = "Waiting for the tor qube";
const NO_LINK: &str = "This link cannot be opened in another qube: it is too long, or none of http or https";
const STARTING_SAFER: &str = "Starting at the security level Safer";

const PREFS: &str = "/opt/tor-browser/Browser/TorBrowser/Data/Browser/profile.default/prefs.js";
/// The short names of onion sites that the browser knows: SecureDrop's
/// `NAME.securedrop.tor.onion`.
const NAMES: &str = "/opt/tor-browser/Browser/TorBrowser/Data/Browser/profile.default/onion-aliases.json";
const DAY: Duration = Duration::from_secs(86_400);
/// Set by gvpoold: the seconds after which it ends a session that is not
/// ready to wait.
const START_LIMIT: &str = "GVP_START_LIMIT";
/// Set by gvpoold: how large to draw, 96 is the usual size.
const DPI: &str = "GVP_DPI";
/// What a session may be later than that, and more.
const START_MARGIN: Duration = Duration::from_secs(5);
const SLIDER: &str = "browser.security_level.security_slider";
const CUSTOM: &str = "browser.security_level.security_custom";
const STANDARD: &str = "4";
const SAFER: &str = "2";
/// What Tor Browser's SecurityLevel.sys.mjs writes for its level Safer. If
/// this were not all of it, the browser would call the level "Custom".
const SAFER_SETTINGS: [(&str, &str); 11] = [
    (SLIDER, SAFER), ("browser.security_level.noscript_inited", "false"),
    ("javascript.options.ion", "false"), ("javascript.options.baselinejit", "false"), ("javascript.options.native_regexp", "false"),
    ("javascript.options.asmjs", "false"), ("javascript.options.wasm", "true"), ("mathml.disabled", "true"), ("svg.disabled", "false"),
    ("gfx.font_rendering.graphite.enabled", "false"), ("gfx.font_rendering.opentype_svg.enabled", "false"),
];

fn main() {
    let args: Vec<String> = std::env::args().collect();
    if args.first().is_some_and(|a| a.ends_with(links::HOST)) {
        if let Err(e) = links::host() {
            eprintln!("{}: {e}", links::HOST);
            std::process::exit(1);
        }
        return;
    }
    if args.get(1).is_some_and(|a| a == "--use-stdin-socket") {
        let state = std::env::var(STATE).ok().and_then(|n| n.parse().ok()).unwrap_or(-1);
        let _ = sys::relay(TOR, state);
        return;
    }
    if let Err(e) = session(&args) {
        eprintln!("gvp-inner: {e}");
        std::process::exit(1);
    }
}

fn start_x(size: &str) -> Res<libc::pid_t> {
    // It takes a directory, and writes a file with this name there.
    std::fs::create_dir_all(FB_DIR)?;
    std::os::unix::fs::symlink(format!("/proc/self/fd/{FRAME_BUFFER}"), format!("{FB_DIR}/Xvfb_screen0"))?;
    let (r, w) = sys::pipe()?;
    let fd = w.as_raw_fd().to_string();
    let argv = [
        "/gvp/lib/ld-linux-x86-64.so.2", "--library-path", "/gvp/lib", "/gvp/bin/Xvfb", DISPLAY, "-screen", "0", size, "-fbdir", FB_DIR,
        "-noreset", "-nolisten", "tcp", "-ac", "-s", "0", "-displayfd", &fd,
    ];
    let pid = sys::spawn(&argv, &["PATH=/usr/bin:/bin".into(), "HOME=/tmp".into()], "/", &[w.as_raw_fd(), FRAME_BUFFER])?;
    drop(w);
    // It writes number and line end separately, and gives up if it cannot.
    let mut said = String::new();
    std::io::BufReader::new(std::fs::File::from(r)).read_line(&mut said)?;
    if said.ends_with('\n') {
        Ok(pid)
    } else {
        Err("the X server did not start".into())
    }
}

fn start_browser(control: bool) -> Res<libc::pid_t> {
    let read = |f: &str| std::fs::read_to_string(f).map_err(|e| format!("{f}: {e}"));
    let mut env: Vec<String> = [
        "PATH=/usr/bin:/bin", "HOME=/home/user", "USER=user", "LOGNAME=user", "DISPLAY=:0",
        "TOR_SOCKS_IPC_PATH=/run/qtb/socks/socks.sock", "DBUS_SESSION_BUS_ADDRESS=disabled:",
    ].map(String::from).into();
    if control {
        env.extend(["TOR_SKIP_LAUNCH=1".into(), format!("TOR_CONTROL_IPC_PATH={CONTROL}")]);
    } else {
        env.push("TOR_PROVIDER=none".into());
    }
    env.extend(read("/etc/qtb/browser.env")?.lines().filter(|l| !l.is_empty()).map(String::from));
    let cmd = read("/etc/qtb/browser.cmd")?;
    let mut lines = cmd.lines().filter(|l| !l.is_empty());
    let cwd = lines.next().ok_or("browser.cmd is empty")?;
    Ok(sys::spawn(&lines.collect::<Vec<_>>(), &env, cwd, &[])?)
}

/// Fills a private directory from its template in the image. Times stay: the
/// browser takes files with other times for changed ones.
fn copy_tree(from: &Path, to: &Path) -> std::io::Result<()> {
    for e in std::fs::read_dir(from)? {
        let e = e?;
        let (src, dst, meta) = (e.path(), to.join(e.file_name()), e.metadata()?);
        if meta.is_dir() {
            std::fs::create_dir(&dst)?;
            copy_tree(&src, &dst)?;
        } else if meta.is_symlink() {
            std::os::unix::fs::symlink(std::fs::read_link(&src)?, &dst)?;
        } else {
            std::fs::copy(&src, &dst)?;
            std::fs::File::open(&dst)?.set_modified(meta.modified()?)?;
        }
    }
    Ok(())
}

/// The file of the short names, saying that the browser has last looked for a
/// newer list a day ago less `after`. None: it does not begin as the image's
/// build writes it.
///
/// Tor Browser (OnionAliasStore.sys.mjs, read in 16.0.4) asks SecureDrop's
/// site for a newer list when it starts, if "lastCheck" is more than a day
/// ago, and otherwise when that day is over. It asks once: without an answer
/// it keeps the list it has and asks again a day later. The image's file says
/// "never". So a browser asked while it was started, when it had no way to
/// tor, and its list was as old as the image.
///
/// With this the question is due at a time when the browser either waits
/// frozen, and asks as soon as it is woken, or has been given out already. It
/// checks the signature of what it gets itself, as any Tor Browser does, and
/// keeps the image's list if that fails.
fn names_due(file: &str, now_ms: u128, after: Duration) -> Option<String> {
    let rest = file.strip_prefix("{\"lastCheck\":")?;
    let digits = rest.bytes().take_while(u8::is_ascii_digit).count();
    if digits == 0 || !rest[digits..].starts_with([',', '}']) {
        return None;
    }
    let last = (now_ms + after.as_millis()).saturating_sub(DAY.as_millis());
    Some(format!("{{\"lastCheck\":{last}{}", &rest[digits..]))
}

/// See [`names_due`]. An image without the file has no short names.
fn set_names_due(after: Duration) -> Res<()> {
    let Ok(old) = std::fs::read_to_string(NAMES) else { return Ok(()) };
    let now = std::time::UNIX_EPOCH.elapsed()?.as_millis();
    let Some(new) = names_due(&old, now, after) else {
        eprintln!("gvp-inner: {NAMES} does not begin with the time of the last look: the short onion names stay as old as the image");
        return Ok(());
    };
    let time = std::fs::metadata(NAMES)?.modified()?;
    std::fs::write(NAMES, new)?;
    Ok(std::fs::File::open(NAMES)?.set_modified(time)?)
}

/// The last value of a setting in the browser's file, as it is written there.
fn setting<'a>(prefs: &'a str, name: &str) -> Option<&'a str> {
    let start = format!("user_pref(\"{name}\", ");
    prefs.lines().rev().find_map(|l| l.strip_prefix(start.as_str())?.strip_suffix(");"))
}

/// A session waits with a browser at the level Standard. That one has not
/// been used; it goes, with all it wrote, and one at Safer takes its place.
fn restart_safer(wm: &mut Wm, copies: &[(&str, &str)], own: &[libc::pid_t], control: bool) -> Res<libc::pid_t> {
    let end = Instant::now() + Duration::from_secs(10);
    loop {
        let old: Vec<_> = sys::processes().into_iter().filter(|p| !own.contains(p) && !is_relay(*p)).collect();
        for p in &old {
            unsafe { libc::kill(*p, libc::SIGKILL) };
        }
        if sys::reap().iter().any(|(p, _)| own.contains(p)) {
            return Err("the X server or qtb-socks ended".into());
        }
        wm.events()?;
        if old.is_empty() && !wm.has_windows() {
            break;
        }
        if Instant::now() > end {
            return Err("the waiting browser does not end".into());
        }
        std::thread::sleep(Duration::from_millis(5));
    }
    for (from, to) in copies {
        for e in std::fs::read_dir(to)? {
            let e = e?;
            if e.file_type()?.is_dir() { std::fs::remove_dir_all(e.path())? } else { std::fs::remove_file(e.path())? }
        }
        copy_tree(from.as_ref(), to.as_ref())?;
    }
    // The list of short names is the image's again, which was never looked
    // for: this browser asks at once, and its window is being given out.
    // the last line for a setting counts
    let mut prefs = std::fs::OpenOptions::new().append(true).open(PREFS).map_err(|e| format!("{PREFS}: {e}"))?;
    for (name, value) in SAFER_SETTINGS {
        writeln!(prefs, "user_pref(\"{name}\", {value});")?;
    }
    start_browser(control)
}

/// Qubes gives the layout as "layout+variant+options".
fn set_layout(layout: &[u8]) -> Res<()> {
    let ok = |b: &u8| b.is_ascii_alphanumeric() || b"+-_,:()".contains(b);
    if layout.is_empty() || !layout.iter().all(ok) {
        return Ok(());
    }
    let text = std::str::from_utf8(layout)?;
    let mut argv = vec!["/usr/bin/setxkbmap", "-display", DISPLAY];
    for (flag, v) in ["-layout", "-variant", "-option"].iter().zip(text.splitn(3, '+')) {
        if !v.is_empty() && !v.starts_with('-') {
            argv.extend([flag, v]);
        }
    }
    let pid = sys::spawn(&argv, &["PATH=/usr/bin:/bin".into()], "/", &[])?;
    let mut st = 0;
    sys::cvt(unsafe { libc::waitpid(pid, &mut st, 0) })?;
    if st != 0 {
        eprintln!("gvp-inner: setxkbmap failed for {text:?}");
    }
    Ok(())
}

fn session(args: &[String]) -> Res<()> {
    let size = args.get(1).ok_or("usage: gvp-inner WIDTHxHEIGHTx24 [TEMPLATE:DIRECTORY...]")?;
    let copies = args[2..].iter().map(|a| a.split_once(':').ok_or("not TEMPLATE:DIRECTORY")).collect::<Result<Vec<_>, _>>()?;
    for fd in [BRIDGE, TOR, FRAME_BUFFER] {
        sys::set_cloexec(fd, true)?;
    }
    sys::set_nonblocking(BRIDGE)?;
    // both stay open as long as this process lives
    let mut bridge = ManuallyDrop::new(unsafe { std::fs::File::from_raw_fd(BRIDGE) });
    std::fs::create_dir_all(SOCKS_DIR)?;
    std::fs::create_dir_all("/tmp/.X11-unix")?;
    std::fs::set_permissions("/tmp/.X11-unix", std::fs::Permissions::from_mode(0o1777))?;

    let signals = sys::child_signals()?;
    let mut links = Links::new()?;
    let (x, mut wm) = std::thread::scope(|s| -> Res<_> {
        let copying = s.spawn(|| copies.iter().try_for_each(|(from, to)| copy_tree(from.as_ref(), to.as_ref())));
        let x = start_x(size)?;
        let wm = Wm::new(DISPLAY, std::env::var(DPI).ok().and_then(|s| s.parse().ok()).unwrap_or(96))?;
        copying.join().map_err(|_| "copying failed")??;
        Ok((x, wm))
    })?;
    let own = "/gvp/bin/gvp-inner";
    let (state, state_in) = sys::pipe()?;
    sys::set_nonblocking(state.as_raw_fd())?;
    let mut state = std::fs::File::from(state);
    // -g: a path that is there, so qtb-socks turns nothing away. What connects
    // before the window is given out waits with the call to the tor qube,
    // which nobody answers until then. A waiting browser asks for nothing; one
    // that is woken after its time asks for the short names before ACTIVATE
    // has come, and must not be refused: see names_due.
    let socks = sys::spawn(&["/usr/lib/qtb/qtb-socks", "-m", "mux", "-q", own, "-g", SOCKS_DIR, "-l", SOCKS],
        &[format!("{STATE}={}", state_in.as_raw_fd())], "/", &[TOR, state_in.as_raw_fd()])?;
    // since when the browser is without tor; only counts from the handout on
    let mut without_tor: Option<Instant> = None;
    let (mut tor_up, mut handed_out) = (false, false);
    let control = std::env::var_os(CONTROL_WANTED).is_some();
    let (identity, identity_in) = sys::pipe()?;
    sys::set_nonblocking(identity.as_raw_fd())?;
    let mut identity = std::fs::File::from(identity);
    let (active, wait) = mpsc::channel();
    if control {
        let listener = UnixListener::bind(CONTROL)?;
        std::thread::spawn(move || {
            // The browser asks for its circuits as soon as it starts, and
            // only paints until then. It waits in the queue of the listener.
            if wait.recv().is_ok() {
                let told = identity_in.as_raw_fd();
                listener.incoming().flatten().for_each(|c| drop(std::thread::spawn(move || sys::control(c, SOCKS, told))));
            }
        });
    }
    let limit = std::env::var(START_LIMIT).ok().and_then(|s| s.parse().ok()).unwrap_or(60);
    set_names_due(Duration::from_secs(limit) + START_MARGIN)?;
    let mut browser = start_browser(control)?;
    let (mut level, mut starting) = (STANDARD, false);
    let own_children = [std::process::id() as i32, x, socks];

    let mut files = Files::new();
    let mut input = Decoder::new(Link::BridgeToSession);
    let mut out: Vec<u8> = Vec::new();
    let mut buf = vec![0; 65536];
    loop {
        wm.events()?;
        if out.is_empty() {
            // Painting is only looked at when the last report is on its way,
            // so a slow bridge gets fewer and larger reports.
            wm.report_damage()?;
            wm.events()?;
        }
        // Asking the server for the damage can bring the next event along.
        // The socket is silent about that one, so it must not be slept over.
        let more = wm.damaged;
        if handed_out {
            // one piece at a time and only then, so the picture is not held up
            let idle = out.is_empty() && wm.out.is_empty();
            files.work(&mut wm, idle)?;
        }
        wm.out.drain(..).for_each(|m| m.encode(&mut out));
        if !out.is_empty() {
            match bridge.write(&out) {
                Ok(n) => drop(out.drain(..n)),
                Err(e) if e.kind() == ErrorKind::WouldBlock => {}
                Err(e) => return Err(format!("bridge: {e}").into()),
            }
        }
        let want = libc::POLLIN | if out.is_empty() { 0 } else { libc::POLLOUT };
        let mut fds = [
            sys::pollfd(BRIDGE, want), sys::pollfd(wm.fd(), libc::POLLIN), sys::pollfd(signals.as_raw_fd(), libc::POLLIN),
            sys::pollfd(state.as_raw_fd(), libc::POLLIN), sys::pollfd(if control { identity.as_raw_fd() } else { -1 }, libc::POLLIN),
            sys::pollfd(links.socket.as_raw_fd(), libc::POLLIN),
        ];
        let patience = without_tor.map(|t| PATIENCE.saturating_sub(t.elapsed()));
        let patience = patience.into_iter().chain(handed_out.then_some(Downloads::EVERY)).min();
        let more = more || files.more();
        sys::poll(&mut fds, if more && out.is_empty() { 0 } else { patience.map_or(-1, |p| p.as_millis() as i32 + 1) })?;

        if fds[3].revents != 0 {
            if let Ok(n @ 1..) = state.read(&mut buf) {
                tor_up = buf[n - 1] == b'+';
            }
        }

        if fds[0].revents & !libc::POLLOUT != 0 {
            match bridge.read(&mut buf) {
                Ok(0) => return Ok(()),
                Ok(n) => input.push(&buf[..n]),
                Err(e) if e.kind() == ErrorKind::WouldBlock => {}
                Err(e) => return Err(format!("bridge: {e}").into()),
            }
            while let Some(m) = input.pop().map_err(|e| format!("bad message {e:?}"))? {
                if m.ty == proto::SAFER {
                    if !handed_out && level != SAFER {
                        browser = restart_safer(&mut wm, &copies, &own_children, control)?;
                        (level, starting) = (SAFER, true);
                    }
                } else if m.ty == proto::ACTIVATE {
                    activate(&mut wm, &m)?;
                    let _ = active.send(());
                    handed_out = true;
                } else if m.ty == proto::LINK_REPLY {
                    say(&mut wm, match m.u(0) {
                        proto::LINK_UNASKED => "The link was not opened in another qube: no click or key came just before",
                        proto::LINK_FULL => "The link was not opened in another qube: too many are open already",
                        _ => "The link was not opened in another qube: refused",
                    })?;
                } else if !files.message(&mut wm, &m)? {
                    wm.message(&m)?;
                }
            }
        }
        if starting && wm.has_windows() {
            starting = false;
            wm.set_note(None)?;
        }
        if starting {
            wm.set_note(Some(STARTING_SAFER))?;
        } else if tor_up || !handed_out {
            without_tor = None;
            wm.set_note(None)?;
        } else if wm.note.is_none() && without_tor.get_or_insert_with(Instant::now).elapsed() >= PATIENCE {
            without_tor = None;
            wm.set_note(Some(NO_TOR))?;
        }
        if fds[4].revents != 0 && matches!(identity.read(&mut buf), Ok(1..)) {
            // The browser has cleared itself up already. A new sandbox does
            // that better, unless it would take something from the user:
            // files, or a level that was chosen in the browser.
            let prefs = std::fs::read_to_string(PREFS).unwrap_or_default();
            let as_begun = setting(&prefs, SLIDER) == Some(level) && setting(&prefs, CUSTOM) != Some("true");
            if as_begun && files.none() {
                wm.out.push(Msg::new(proto::RENEW, vec![]));
            }
        }
        if fds[5].revents != 0 {
            // one a round, so that many cannot keep the rest waiting
            if let Some(l) = links.take().filter(|_| handed_out) {
                match l {
                    Some(url) => wm.out.push(Msg::new(proto::LINK, url)),
                    None => say(&mut wm, NO_LINK)?,
                }
            }
        }
        if fds[2].revents != 0 {
            let _ = std::fs::File::from(signals.try_clone()?).read(&mut buf);
            for (pid, status) in sys::reap() {
                if pid == x || pid == socks {
                    return Err(format!("{} ended, status {status:#x}", if pid == x { "X server" } else { "qtb-socks" }).into());
                }
                if pid == browser {
                    eprintln!("gvp-inner: browser ended, status {status:#x}");
                }
            }
            // "Restart Tor Browser" starts the next one before it ends itself.
            if sys::processes().iter().all(|p| own_children.contains(p) || is_relay(*p)) {
                return Ok(());
            }
        }
    }
}

/// A line in the panel.
fn say(wm: &mut Wm, text: &str) -> Res<()> {
    wm.panel.add(text.into(), None);
    wm.show_panel()
}

/// What was copied in, what is sent out, and what the panel says about it.
struct Files {
    downloads: Downloads,
    coming: Option<Incoming>,
    room: u64,
    going: Option<(u32, Outgoing)>,
}

fn name_of(p: &Path) -> String {
    p.file_name().unwrap_or_default().to_string_lossy().into_owned()
}

fn size(n: u64) -> String {
    match n {
        0..1_000 => format!("{n} bytes"),
        1_000..1_000_000 => format!("{} kB", n.div_ceil(1000)),
        _ => format!("{}.{} MB", n / 1_000_000, n / 100_000 % 10),
    }
}

impl Files {
    fn new() -> Files {
        Files { downloads: Downloads::new(files::DOWNLOADS), coming: None, room: files::MAX_IN, going: None }
    }

    /// Has there never been one, in either direction?
    fn none(&self) -> bool {
        let empty = std::fs::read_dir(files::DOWNLOADS).map_or(true, |mut d| d.next().is_none());
        empty && self.coming.is_none() && self.going.is_none() && self.room == files::MAX_IN
    }

    /// Is there something to send right away?
    fn more(&self) -> bool {
        self.going.as_ref().is_some_and(|(_, o)| o.pending())
    }

    fn work(&mut self, wm: &mut Wm, idle: bool) -> Res<()> {
        let mut changed = false;
        for (path, len) in self.downloads.look() {
            wm.panel.add(format!("Downloaded: {} ({})", name_of(&path), size(len)), Some(path));
            changed = true;
        }
        for c in std::mem::take(&mut wm.clicks) {
            changed = true;
            match c {
                // One that is being sent goes on without its line.
                Click::Close(id) => wm.panel.close(id),
                Click::Send(_) if self.going.is_some() => changed = false,
                Click::Send(id) => {
                    let Some(l) = wm.panel.line(id) else { continue };
                    let Some(path) = l.send.take() else { continue };
                    match Outgoing::new(&path, proto::FILE_WINDOW) {
                        Ok(o) => {
                            l.text = format!("Sending {}: choose the qube in the window that dom0 shows", name_of(&path));
                            wm.out.push(Msg::new(proto::OUT_BEGIN, vec![]));
                            self.going = Some((id, o));
                        }
                        Err(e) => l.text = format!("{} cannot be read: {e}", name_of(&path)),
                    }
                }
            }
        }
        if let Some((_, o)) = self.going.as_mut().filter(|_| idle) {
            match o.piece(proto::MAX_FILE_DATA) {
                Ok(Some(d)) => wm.out.push(Msg::new(proto::OUT_DATA, d)),
                Ok(None) => {}
                Err(_) => {
                    o.give_up();
                    wm.out.push(Msg::new(proto::OUT_DATA, vec![]));
                }
            }
        }
        if changed {
            wm.show_panel()?;
        }
        Ok(())
    }

    /// false: the message is not about files
    fn message(&mut self, wm: &mut Wm, m: &Msg) -> Res<bool> {
        match m.ty {
            proto::IN_BEGIN => self.coming = Some(Incoming::new(files::INCOMING.as_ref(), &m.body, self.room)),
            proto::IN_DATA => {
                let Some(i) = self.coming.as_mut() else { return Ok(true) };
                let answer = if m.body.is_empty() {
                    i.drop_partial();
                    Some(vec![])
                } else {
                    wm.out.push(Msg::words(proto::IN_ACK, &[m.body.len() as u32]));
                    i.push(&m.body)
                };
                if let Some(a) = answer {
                    wm.out.push(Msg::new(proto::IN_REPLY, a));
                    self.room = i.room();
                    if i.files > 0 {
                        let what = if i.files == 1 { "1 file".into() } else { format!("{} files", i.files) };
                        wm.panel.add(format!("{what} from {}, in the folder {}/{}", i.source, files::INCOMING, i.source), None);
                        wm.show_panel()?;
                    }
                    self.coming = None;
                }
            }
            proto::OUT_ACK => {
                if let Some((_, o)) = &mut self.going {
                    o.credit = (o.credit + m.u(0) as usize).min(proto::FILE_WINDOW);
                }
            }
            proto::OUT_REPLY => {
                if let Some(r) = self.going.as_mut().and_then(|(_, o)| o.answered(&m.body)) {
                    let (id, o) = self.going.take().unwrap();
                    if let Some(l) = wm.panel.line(id) {
                        match r {
                            Ok(()) => l.text = format!("{} was sent", name_of(&o.path)),
                            Err(why) => {
                                l.text = format!("{} was not sent: {why}", name_of(&o.path));
                                l.send = Some(o.path);
                            }
                        }
                        wm.show_panel()?;
                    }
                }
            }
            _ => return Ok(false),
        }
        Ok(true)
    }
}

fn is_relay(pid: libc::pid_t) -> bool {
    std::fs::read(format!("/proc/{pid}/cmdline")).is_ok_and(|c| c.split(|b| *b == 0).nth(1) == Some(b"--use-stdin-socket"))
}

fn activate(wm: &mut Wm, m: &Msg) -> Res<()> {
    set_layout(&m.body)?;
    wm.keyboard_changed()?;
    if !std::path::Path::new(GIVEN_OUT).exists() {
        std::fs::write(GIVEN_OUT, b"")?;
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_browser_looks_for_new_names_when_it_has_a_way() {
        let image = r#"{"lastCheck":0,"channels":[{"name":"SecureDropTorOnion2021","mappings":[["a.securedrop.tor.onion","b.onion"]],"currentTimestamp":1789068733}]}"#;
        let now = 1_798_653_600_000; // 2026-12-30 18:00 UTC
        let new = names_due(image, now, Duration::from_secs(65)).unwrap();
        assert_eq!(new, image.replacen(":0,", ":1798567265000,", 1));
        // what the browser makes of it: the time until it asks, from a start two seconds later
        let last: u128 = new["{\"lastCheck\":".len()..].split(',').next().unwrap().parse().unwrap();
        assert_eq!(DAY.as_millis() - (now + 2000 - last), 63_000);
        // again, as after "Tor Browser (Safer)" would be if the file stayed
        assert_eq!(names_due(&new, now + 1000, Duration::from_secs(65)).unwrap(), image.replacen(":0,", ":1798567266000,", 1));
        assert_eq!(names_due(r#"{"lastCheck":12}"#, now, Duration::ZERO).unwrap(), r#"{"lastCheck":1798567200000}"#);
        // a clock before 1971
        assert_eq!(names_due(image, 5, Duration::from_secs(1)).unwrap(), image);
    }

    #[test]
    fn a_file_of_names_in_another_form_stays() {
        for f in ["", "{}", r#"{"channels":[],"lastCheck":0}"#, r#"{ "lastCheck": 0, "channels": [] }"#, r#"{"lastCheck":,"channels":[]}"#,
            r#"{"lastCheck":0"#, r#"{"lastCheck":0x10}"#, r#"{"lastCheck":-1,"channels":[]}"#, r#"{"lastCheck":"0"}"#, r#"{"lastCheck":1.5}"#, r#"{"lastChecked":0}"#] {
            assert_eq!(names_due(f, 1_798_653_600_000, Duration::from_secs(65)), None, "{f}");
        }
    }

    #[test]
    fn the_last_line_of_a_setting_counts() {
        let p = "user_pref(\"a\", 4);\nuser_pref(\"ab\", 1);\n// user_pref(\"a\", 9);\nuser_pref(\"a\", 2);\n";
        assert_eq!(setting(p, "a"), Some("2"));
        assert_eq!(setting(p, "ab"), Some("1"));
        assert_eq!(setting(p, "b"), None);
    }
}
