//! Files into and out of the session, in the format of Qubes' own
//! qubes.Filecopy (core-agent's qfile-agent and qfile-unpacker): a header and
//! the content for each file, an empty header at the end, and as the answer an
//! error number with a checksum of everything that was sent.
//!
//! The other qube sees the outcome of code that runs in here, next to the
//! browser, exactly as with any other qube it copies to or from.

use std::fs::File;
use std::io::{Read, Write};
use std::os::unix::fs::{MetadataExt, OpenOptionsExt};
use std::path::{Component, Path, PathBuf};
use std::time::{Duration, Instant};

const HEADER: usize = 32;
const MAX_NAME: usize = 16384;
const TYPE: u32 = libc::S_IFMT;
/// What may be copied in during one session. The files are in its memory,
/// and a session that needs more than its limit is ended with the browser.
pub const MAX_IN: u64 = 256 << 20;
pub const DOWNLOADS: &str = "/home/user/Downloads";
pub const INCOMING: &str = "/home/user/QubesIncoming";

/// The checksum of zlib and of Qubes' crc32.c.
#[derive(Clone, Copy, Default)]
pub struct Crc(u32);

impl Crc {
    pub fn add(&mut self, data: &[u8]) {
        const TABLE: [u32; 256] = {
            let (mut t, mut i) = ([0; 256], 0);
            while i < 256 {
                let (mut c, mut k) = (i as u32, 0);
                while k < 8 {
                    c = if c & 1 == 1 { 0xedb8_8320 ^ (c >> 1) } else { c >> 1 };
                    k += 1;
                }
                t[i] = c;
                i += 1;
            }
            t
        };
        self.0 = !data.iter().fold(!self.0, |c, b| TABLE[usize::from(c as u8 ^ b)] ^ (c >> 8));
    }
}

fn header(name: usize, mode: u32, len: u64, mtime: u32) -> Vec<u8> {
    let mut h = Vec::with_capacity(HEADER);
    h.extend((name as u32).to_le_bytes());
    h.extend(mode.to_le_bytes());
    h.extend(len.to_le_bytes());
    // access and modification time, each with nanoseconds
    [mtime, 0, mtime, 0].iter().for_each(|v| h.extend(v.to_le_bytes()));
    h
}

/// The path below `root`, if it stays there.
fn inside(root: &Path, name: &[u8]) -> Option<PathBuf> {
    let p = Path::new(std::str::from_utf8(name).ok()?);
    let ok = !name.contains(&0) && p.components().all(|c| matches!(c, Component::Normal(_)));
    (ok && p.components().next().is_some()).then(|| root.join(p))
}

fn errno(e: &std::io::Error) -> i32 {
    e.raw_os_error().unwrap_or(libc::EIO)
}

/// One qvm-copy into the session.
pub struct Incoming {
    dir: PathBuf,
    /// what may still come
    room: u64,
    crc: Crc,
    buf: Vec<u8>,
    file: Option<(File, PathBuf, u64)>,
    last: Vec<u8>,
    pub files: usize,
    pub source: String,
}

impl Incoming {
    /// `source`: the qube, as dom0 named it.
    pub fn new(root: &Path, source: &[u8], room: u64) -> Incoming {
        let ok = |b: &u8| b.is_ascii_alphanumeric() || b"-_".contains(b);
        let mut source: String = source.iter().filter(|b| ok(b)).map(|&b| char::from(b)).collect();
        if source.is_empty() {
            source = "unknown".into();
        }
        Incoming { dir: root.join(&source), room, crc: Crc::default(), buf: vec![], file: None, last: vec![], files: 0, source }
    }

    pub fn room(&self) -> u64 {
        self.room
    }

    /// Takes the next bytes. Some: it is over, and this is the answer.
    pub fn push(&mut self, data: &[u8]) -> Option<Vec<u8>> {
        self.buf.extend_from_slice(data);
        match self.unpack() {
            Ok(false) => None,
            Ok(true) => Some(self.answer(0)),
            Err(e) => {
                self.drop_partial();
                Some(self.answer(e))
            }
        }
    }

    /// The sender is gone. A file that has not arrived whole is removed.
    pub fn drop_partial(&mut self) {
        if let Some((_, path, _)) = self.file.take() {
            let _ = std::fs::remove_file(path);
        }
    }

    fn answer(&self, error: i32) -> Vec<u8> {
        let mut a = Vec::new();
        a.extend((error as u32).to_le_bytes());
        a.extend(0u32.to_le_bytes());
        a.extend(u64::from(self.crc.0).to_le_bytes());
        // which file it was, for the sender's message
        let name = &self.last[..self.last.len().min(1024)];
        a.extend((name.len() as u32).to_le_bytes());
        a.extend(name);
        a
    }

    fn take(&mut self, n: usize) -> Vec<u8> {
        let d: Vec<u8> = self.buf.drain(..n).collect();
        self.crc.add(&d);
        d
    }

    fn unpack(&mut self) -> Result<bool, i32> {
        loop {
            if let Some((_, _, left)) = &self.file {
                let n = (*left).min(self.buf.len() as u64) as usize;
                if n == 0 && *left > 0 {
                    return Ok(false);
                }
                let d = self.take(n);
                let (f, _, left) = self.file.as_mut().unwrap();
                f.write_all(&d).map_err(|e| errno(&e))?;
                *left -= n as u64;
                if *left == 0 {
                    self.file = None;
                    self.files += 1;
                }
                continue;
            }
            if self.buf.len() < HEADER {
                return Ok(false);
            }
            let word = |i: usize| u32::from_le_bytes(self.buf[i * 4..i * 4 + 4].try_into().unwrap());
            let (name, mode, len) = (word(0) as usize, word(1), u64::from(word(2)) | u64::from(word(3)) << 32);
            if name == 0 {
                self.take(HEADER);
                return Ok(true);
            }
            if name > MAX_NAME {
                return Err(libc::ENAMETOOLONG);
            }
            if self.buf.len() < HEADER + name {
                return Ok(false);
            }
            self.take(HEADER);
            self.last = self.take(name);
            // qfile-agent counts the zero byte at the end of a C string
            if self.last.last() == Some(&0) {
                self.last.pop();
            }
            let path = inside(&self.dir, &self.last).ok_or(libc::EILSEQ)?;
            std::fs::create_dir_all(&self.dir).map_err(|e| errno(&e))?;
            match mode & TYPE {
                // it comes twice, before and after what is in it
                libc::S_IFDIR if len == 0 => match std::fs::create_dir(&path) {
                    Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists && path.is_dir() => {}
                    r => r.map_err(|e| errno(&e))?,
                },
                libc::S_IFREG => {
                    self.room = self.room.checked_sub(len).ok_or(libc::ENOSPC)?;
                    let f = std::fs::OpenOptions::new().write(true).create_new(true).mode(0o600).open(&path).map_err(|e| errno(&e))?;
                    self.file = Some((f, path, len));
                }
                _ => return Err(libc::EPERM), // links, too
            }
        }
    }
}

/// One file on its way out.
pub struct Outgoing {
    pub path: PathBuf,
    file: File,
    left: u64,
    crc: Crc,
    /// header and name, or the end; goes first
    next: Vec<u8>,
    ended: bool,
    broken: bool,
    pub credit: usize,
    answer: Vec<u8>,
}

impl Outgoing {
    pub fn new(path: &Path, credit: usize) -> std::io::Result<Outgoing> {
        let file = std::fs::OpenOptions::new().read(true).custom_flags(libc::O_NOFOLLOW).open(path)?;
        let m = file.metadata()?;
        let name = path.file_name().ok_or(std::io::ErrorKind::InvalidInput)?.as_encoded_bytes();
        let mut next = header(name.len() + 1, libc::S_IFREG | 0o644, m.len(), m.mtime() as u32);
        next.extend(name);
        next.push(0); // as qfile-agent does
        Ok(Outgoing { path: path.into(), file, left: m.len(), crc: Crc::default(), next, ended: false, broken: false, credit, answer: vec![] })
    }

    /// Can [`Outgoing::piece`] go on now?
    pub fn pending(&self) -> bool {
        self.credit > 0 && !(self.ended && self.next.is_empty())
    }

    /// The next piece; None if there is none (now).
    pub fn piece(&mut self, max: usize) -> std::io::Result<Option<Vec<u8>>> {
        let max = max.min(self.credit);
        if !self.pending() {
            return Ok(None);
        }
        let mut d;
        if !self.next.is_empty() {
            d = self.next.drain(..self.next.len().min(max)).collect::<Vec<_>>();
        } else {
            d = vec![0; (max as u64).min(self.left) as usize];
            // a file that got shorter cannot be sent any more
            self.file.read_exact(&mut d)?;
            self.left -= d.len() as u64;
        }
        if self.next.is_empty() && self.left == 0 && !self.ended {
            self.ended = true;
            self.next = header(0, 0, 0, 0);
        }
        self.crc.add(&d);
        self.credit -= d.len();
        Ok(Some(d))
    }

    /// The file could not be read to its end.
    pub fn give_up(&mut self) {
        (self.ended, self.broken) = (true, true);
        self.next.clear();
    }

    /// More of the answer. An empty piece: the call is over; then the result.
    pub fn answered(&mut self, d: &[u8]) -> Option<Result<(), String>> {
        if !d.is_empty() {
            if self.answer.len() < 4096 {
                self.answer.extend_from_slice(d);
            }
            return None;
        }
        if self.broken {
            return Some(Err("it changed on the way".into()));
        }
        if self.answer.is_empty() {
            return Some(Err("refused".into()));
        }
        if self.answer.len() < 16 {
            return Some(Err("the other qube gave no answer".into()));
        }
        let error = i32::from_le_bytes(self.answer[..4].try_into().unwrap());
        let crc = u64::from_le_bytes(self.answer[8..16].try_into().unwrap());
        Some(match error {
            0 if crc == u64::from(self.crc.0) && self.ended && self.next.is_empty() => Ok(()),
            0 => Err("it did not arrive undamaged".into()),
            libc::EEXIST => Err("a file of that name is there already".into()),
            e => Err(std::io::Error::from_raw_os_error(e).to_string()),
        })
    }
}

/// Notices files in the download directory when they are complete: not empty,
/// not one the browser still writes to, and not changed for a second.
pub struct Downloads {
    dir: PathBuf,
    seen: Vec<(PathBuf, u64, i64, bool)>,
    looked: Instant,
}

impl Downloads {
    pub const EVERY: Duration = Duration::from_secs(1);

    pub fn new(dir: &str) -> Downloads {
        Downloads { dir: dir.into(), seen: vec![], looked: Instant::now() }
    }

    /// New files, with their sizes.
    pub fn look(&mut self) -> Vec<(PathBuf, u64)> {
        if self.looked.elapsed() < Self::EVERY {
            return vec![];
        }
        self.looked = Instant::now();
        let mut now = Vec::new();
        let mut new = Vec::new();
        for e in std::fs::read_dir(&self.dir).into_iter().flatten().flatten() {
            let (path, Ok(m)) = (e.path(), e.metadata()) else { continue };
            if !m.is_file() || m.len() == 0 || path.extension().is_some_and(|x| x == "part") {
                continue;
            }
            let (len, time) = (m.len(), m.mtime() * 1_000_000_000 + m.mtime_nsec());
            let old = self.seen.iter().find(|s| s.0 == path);
            let told = old.is_some_and(|s| s.3);
            let settled = old.is_some_and(|s| (s.1, s.2) == (len, time));
            if settled && !told {
                new.push((path.clone(), len));
            }
            now.push((path, len, time, told || settled));
        }
        self.seen = now;
        new
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    struct Tmp(PathBuf);
    impl Tmp {
        fn new(n: &str) -> Tmp {
            let d = std::env::temp_dir().join(format!("gvp-files-{n}-{}", std::process::id()));
            let _ = std::fs::remove_dir_all(&d);
            std::fs::create_dir(&d).unwrap();
            Tmp(d)
        }
    }
    impl Drop for Tmp {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.0);
        }
    }
    fn entry(name: &str, mode: u32, data: &[u8]) -> Vec<u8> {
        [header(name.len() + 1, mode, data.len() as u64, 5), name.into(), vec![0], data.into()].concat()
    }
    const REG: u32 = libc::S_IFREG | 0o644;
    const DIR: u32 = libc::S_IFDIR | 0o755;
    fn end() -> Vec<u8> {
        header(0, 0, 0, 0)
    }
    /// error and checksum of an answer
    fn result(a: &[u8]) -> (i32, u64) {
        (i32::from_le_bytes(a[..4].try_into().unwrap()), u64::from_le_bytes(a[8..16].try_into().unwrap()))
    }

    #[test]
    fn checksum_is_the_usual_one() {
        let mut c = Crc::default();
        c.add(b"1234");
        c.add(b"56789");
        assert_eq!(c.0, 0xcbf4_3926);
    }

    #[test]
    fn a_directory_comes_in_whatever_the_pieces() {
        let all = [entry("d", DIR, b""), entry("d/a", REG, b"hello"), entry("d/empty", REG, b""), entry("d", DIR, b""), end()].concat();
        let mut crc = Crc::default();
        crc.add(&all);
        for step in [1, 7, 33, 4096] {
            let t = Tmp::new(&format!("in{step}"));
            let mut i = Incoming::new(&t.0, b"work", 5);
            let mut answers: Vec<_> = all.chunks(step).filter_map(|c| i.push(c)).collect();
            assert_eq!(answers.len(), 1);
            assert_eq!(result(&answers.pop().unwrap()), (0, u64::from(crc.0)));
            assert_eq!(std::fs::read(t.0.join("work/d/a")).unwrap(), b"hello");
            assert_eq!(std::fs::read(t.0.join("work/d/empty")).unwrap(), b"");
            assert_eq!((i.files, i.room()), (2, 0));
        }
    }

    #[test]
    fn nothing_gets_out_of_its_directory_or_over_the_limit() {
        for (bad, error) in [
            (entry("../x", REG, b"x"), libc::EILSEQ), (entry("/x", REG, b"x"), libc::EILSEQ), (entry("a/../../x", REG, b"x"), libc::EILSEQ),
            (entry("a\0b", REG, b"x"), libc::EILSEQ), (entry("..", DIR, b""), libc::EILSEQ),
            (entry("l", libc::S_IFLNK | 0o777, b"/etc"), libc::EPERM), (entry("big", REG, &[0; 11]), libc::ENOSPC),
            (header(MAX_NAME + 1, REG, 0, 0), libc::ENAMETOOLONG),
        ] {
            let t = Tmp::new("bad");
            let a = Incoming::new(&t.0.join("in"), b"../work", 10).push(&bad).unwrap();
            assert_eq!(result(&a).0, error, "{bad:?}");
            assert!(!t.0.join("x").exists() && !t.0.join("in/x").exists() && !t.0.join("in/work/big").exists());
        }
        // the same file twice; and one whose sender goes away
        let t = Tmp::new("twice");
        let one = [entry("a", REG, b"1"), end()].concat();
        assert_eq!(result(&Incoming::new(&t.0, b"w", 9).push(&one).unwrap()).0, 0);
        assert_eq!(result(&Incoming::new(&t.0, b"w", 9).push(&one).unwrap()).0, libc::EEXIST);
        let mut i = Incoming::new(&t.0, b"w", 9);
        assert!(i.push(&entry("b", REG, b"1234")[..HEADER + 3]).is_none());
        i.drop_partial();
        assert!(!t.0.join("w/b").exists());
    }

    #[test]
    fn what_goes_out_can_come_in() {
        let t = Tmp::new("out");
        let data: Vec<u8> = (0..100_000u32).map(|i| (i * 7) as u8).collect();
        for (name, data) in [("report.pdf", &data[..]), ("empty", b"")] {
            let from = t.0.join(name);
            std::fs::write(&from, data).unwrap();
            let mut o = Outgoing::new(&from, 1000).unwrap();
            let mut i = Incoming::new(&t.0, b"in", 1 << 20);
            let mut answer = None;
            while answer.is_none() {
                match o.piece(16384).unwrap() {
                    Some(d) => answer = i.push(&d),
                    None => o.credit += 1000, // it waits for that
                }
            }
            assert_eq!(std::fs::read(t.0.join("in").join(name)).unwrap(), data);
            let a = answer.unwrap();
            assert!(o.answered(&a[..5]).is_none() && o.answered(&a[5..]).is_none());
            assert_eq!(o.answered(b""), Some(Ok(())));
        }
        let mut o = Outgoing::new(&t.0.join("report.pdf"), 1000).unwrap();
        assert_eq!(o.answered(b""), Some(Err("refused".into())));
        o.answered(&[0; 20]);
        assert!(o.answered(b"").unwrap().is_err()); // "all well" before all was sent
        // a file that gets shorter
        let mut o = Outgoing::new(&t.0.join("report.pdf"), 1 << 20).unwrap();
        std::fs::write(t.0.join("report.pdf"), b"short").unwrap();
        o.piece(16384).unwrap();
        assert!(o.piece(16384).is_err());
        o.give_up();
        assert!(!o.pending());
        assert_eq!(o.answered(b""), Some(Err("it changed on the way".into())));
    }

    #[test]
    fn only_finished_downloads_are_offered_and_once() {
        let t = Tmp::new("dl");
        let mut d = Downloads::new(t.0.to_str().unwrap());
        let mut look = || {
            d.looked -= Downloads::EVERY;
            d.look()
        };
        std::fs::write(t.0.join("a.pdf"), b"").unwrap(); // the browser keeps the name free
        std::fs::write(t.0.join("a.xyz.pdf.part"), b"12").unwrap();
        assert!(look().is_empty() && look().is_empty());
        std::fs::rename(t.0.join("a.xyz.pdf.part"), t.0.join("a.pdf")).unwrap();
        assert!(look().is_empty());
        assert_eq!(look(), [(t.0.join("a.pdf"), 2)]);
        assert!(look().is_empty());
    }
}
