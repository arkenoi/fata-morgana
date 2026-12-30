//! Links that the user opens in another qube.
//!
//! The browser's add-on (qubes-url-redirector) starts a program for each, as
//! WebExtensions' native messaging has it: a length of 32 bits and JSON on
//! stdin. That program is this one, too, under the name [`HOST`]. It leaves
//! the address in a named pipe, where process 1 finds it.

use crate::wm::Res;
use std::fs::File;
use std::io::{Read, Write};
use std::os::unix::fs::OpenOptionsExt;

/// the name that the add-on's manifest has for this program
pub const HOST: &str = "gvp-open-link";
const PIPE: &str = "/run/qtb/links";
const MAX_MESSAGE: u32 = 1 << 16;

/// The add-on's side: one message, one line in the pipe. A line of
/// proto::MAX_LINK bytes is written at once or not at all, so two never mix.
/// An empty one says that there was a link that cannot be sent.
pub fn host() -> Res<()> {
    let mut input = std::io::stdin().lock();
    let mut len = [0; 4];
    input.read_exact(&mut len)?;
    let len = u32::from_ne_bytes(len);
    if len > MAX_MESSAGE {
        return Err("the message is too long".into());
    }
    let mut text = vec![0; len as usize];
    input.read_exact(&mut text)?;
    let url = url_in(&text).map(|u| plain(&u)).filter(|u| proto::is_link(u)).unwrap_or_default();
    let mut pipe = std::fs::OpenOptions::new().write(true).custom_flags(libc::O_NONBLOCK).open(PIPE)?;
    Ok(pipe.write_all(&[url, vec![b'\n']].concat())?)
}

/// The value of "url", from what JSON.stringify makes of the add-on's
/// {vmname, url}. An address has no quotes or control characters, so the only
/// escape is that of the backslash.
fn url_in(text: &[u8]) -> Option<Vec<u8>> {
    const KEY: &[u8] = b"\"url\":\"";
    let start = text.windows(KEY.len()).position(|w| w == KEY)? + KEY.len();
    let (mut url, mut rest) = (Vec::new(), text[start..].iter());
    loop {
        match rest.next()? {
            b'"' => return Some(url),
            b'\\' if *rest.next()? == b'\\' => url.push(b'\\'),
            b'\\' => return None,
            c => url.push(*c),
        }
    }
}

/// Written so that no program of the other qube can take a part of it for
/// something else.
fn plain(url: &[u8]) -> Vec<u8> {
    url.iter().flat_map(|c| if *c > 0x7e || *c == b'\\' { format!("%{c:02X}").into_bytes() } else { vec![*c] }).collect()
}

/// Process 1's side.
pub struct Links {
    pub pipe: File,
    buf: Vec<u8>,
}

impl Links {
    pub fn new() -> Res<Links> {
        let path = std::ffi::CString::new(PIPE)?;
        crate::sys::cvt(unsafe { libc::mkfifo(path.as_ptr(), 0o600) })?;
        // for writing too: so it never ends
        let pipe = std::fs::OpenOptions::new().read(true).write(true).custom_flags(libc::O_NONBLOCK).open(PIPE)?;
        Ok(Links { pipe, buf: vec![] })
    }

    /// What has come: an address each, or None for one that cannot be sent.
    pub fn take(&mut self) -> Vec<Option<Vec<u8>>> {
        let mut d = [0; 65536];
        if let Ok(n) = self.pipe.read(&mut d) {
            self.buf.extend_from_slice(&d[..n]);
        }
        lines(&mut self.buf)
    }
}

fn lines(buf: &mut Vec<u8>) -> Vec<Option<Vec<u8>>> {
    let end = buf.iter().rposition(|b| *b == b'\n').map_or(0, |i| i + 1);
    let whole: Vec<u8> = buf.drain(..end).collect();
    if buf.len() > proto::MAX_LINK {
        buf.clear();
    }
    whole.split_inclusive(|b| *b == b'\n').map(|l| Some(l[..l.len() - 1].to_vec()).filter(|l| proto::is_link(l))).collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_address_comes_out_of_the_message() {
        let of = |s: &str| url_in(s.as_bytes()).map(|u| String::from_utf8(plain(&u)).unwrap());
        assert_eq!(of(r#"{"vmname":"@default","url":"https://a.example/b?c=d&e#f"}"#).unwrap(), "https://a.example/b?c=d&e#f");
        assert_eq!(of(r#"{"url":"https://a.example/?q=\\x","vmname":"@default"}"#).unwrap(), "https://a.example/?q=%5Cx");
        assert_eq!(of(r#"{"url":"https://a.example/é"}"#).unwrap(), "https://a.example/%C3%A9");
        for bad in [r#"{"url":"https://a.example/\n"}"#, r#"{"url":"https://a.exa"#, r#"{"url":5}"#, "", r#"{"url":"\"#] {
            assert_eq!(of(bad), None, "{bad}");
        }
    }

    #[test]
    fn lines_may_come_in_parts() {
        let mut b = b"https://a.example/\n\nhttp://b".to_vec();
        assert_eq!(lines(&mut b), [Some(b"https://a.example/".to_vec()), None]);
        b.extend(b".example/\nfile:///etc/passwd\n");
        assert_eq!(lines(&mut b), [Some(b"http://b.example/".to_vec()), None]);
        assert!(b.is_empty());
        b.extend(vec![b'x'; proto::MAX_LINK + 1]);
        assert!(lines(&mut b).is_empty() && b.is_empty());
    }
}
