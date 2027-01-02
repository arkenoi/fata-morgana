//! Where SELinux is in use, gvpoold calls the tor qube through this program. The
//! right to call other qubes belongs to this file's mark (selinux/gvpool.cil) and
//! not to any program that gvpoold starts: a gvpoold that was taken over can make
//! this one call, and no other.
//!
//! So it trusts nothing that it gets from gvpoold: the service is one of two, and
//! no environment is passed on. It is a program and not a script, since the one who
//! starts a script can put another in its place: with a filter of system calls of
//! its own it decides what the shell gets when it opens the file.
use std::ffi::CStr;
use std::os::unix::ffi::OsStrExt;

const CLIENT: &CStr = c"/usr/bin/qrexec-client-vm";

fn service(name: &[u8]) -> Option<&'static CStr> {
    [c"qtb.SocksMux", c"qtb.SocksMux+again"].into_iter().find(|s| s.to_bytes() == name)
}

fn main() {
    let args: Vec<_> = std::env::args_os().skip(1).collect();
    let Some(service) = (if let [one] = &args[..] { service(one.as_bytes()) } else { None }) else {
        eprintln!("gvpool-call: qtb.SocksMux or qtb.SocksMux+again, and nothing else");
        std::process::exit(2);
    };
    let argv = [CLIENT.as_ptr(), c"--use-stdin-socket".as_ptr(), c"@default".as_ptr(), service.as_ptr(), std::ptr::null()];
    let env = [c"PATH=/usr/bin".as_ptr(), std::ptr::null()];
    // SAFETY: two lists of strings that live as long as the program, each with its end.
    unsafe { libc::execve(CLIENT.as_ptr(), argv.as_ptr(), env.as_ptr()) };
    eprintln!("gvpool-call: {}: {}", CLIENT.to_string_lossy(), std::io::Error::last_os_error());
    std::process::exit(127);
}

#[cfg(test)]
mod tests {
    use super::service;

    #[test]
    fn two_services_and_no_other() {
        assert!(service(b"qtb.SocksMux").is_some() && service(b"qtb.SocksMux+again").is_some());
        for other in ["", "qtb.SocksMux+", "qtb.SocksMux+x", "qubes.Filecopy", "qtb.SocksMux "] {
            assert!(service(other.as_bytes()).is_none(), "{other}");
        }
    }
}
