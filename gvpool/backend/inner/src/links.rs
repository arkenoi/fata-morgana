//! Links that the user opens in another qube.
//!
//! The browser's add-on (qubes-url-redirector) starts a program for each, as
//! WebExtensions' native messaging has it: a length of 32 bits and JSON on
//! stdin. That program is this one, too, under the name [`HOST`]. It sends the
//! address to a socket of process 1, one datagram for each.

use crate::wm::Res;
use std::io::Read;
use std::os::unix::net::UnixDatagram;

/// the name that the add-on's manifest has for this program
pub const HOST: &str = "gvp-open-link";
const SOCKET: &str = "/run/qtb/links";
/// sent in place of an address that cannot be opened elsewhere
const NONE: &[u8] = b"-";
const MAX_MESSAGE: u32 = 1 << 16;

/// The add-on's side: one message, one datagram.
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
    let url = url_in(&text).map(|u| plain(&u)).filter(|u| proto::is_link(u));
    let socket = UnixDatagram::unbound()?;
    socket.set_nonblocking(true)?;
    socket.send_to(url.as_deref().unwrap_or(NONE), SOCKET)?;
    Ok(())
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
    pub socket: UnixDatagram,
}

impl Links {
    pub fn new() -> Res<Links> {
        let socket = UnixDatagram::bind(SOCKET)?;
        socket.set_nonblocking(true)?;
        Ok(Links { socket })
    }

    /// The next that has come: an address, or None for one that cannot be sent.
    pub fn take(&mut self) -> Option<Option<Vec<u8>>> {
        let mut d = [0; proto::MAX_LINK + 1];
        let n = self.socket.recv(&mut d).ok()?;
        Some(Some(d[..n].to_vec()).filter(|l| proto::is_link(l)))
    }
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
    fn a_datagram_is_a_link() {
        let (a, socket) = UnixDatagram::pair().unwrap();
        socket.set_nonblocking(true).unwrap();
        let mut links = Links { socket };
        for d in [b"https://a.example/".as_slice(), NONE, b"file:///etc/passwd", &[b"http://a/".as_slice(), &[b'x'; 2 * proto::MAX_LINK]].concat()] {
            a.send(d).unwrap();
        }
        assert_eq!(links.take(), Some(Some(b"https://a.example/".to_vec())));
        assert_eq!([links.take(), links.take(), links.take()], [Some(None), Some(None), Some(None)]);
        assert_eq!(links.take(), None);
    }
}
