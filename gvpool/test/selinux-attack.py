#!/usr/bin/env python3
"""What a taken-over part of the backend would try, from within its SELinux
domain: each attempt has to fail there, and to work outside of it.

Every attempt is made by a process that is root with all capabilities and has
no filter of system calls, and that has gone into the domain before. So nothing
but SELinux can be what stops it. selinux.sh runs this as a service, with the
rule in selinux-attack.cil that allows a service to go into the domains.

usage: selinux-attack.py
"""
import ctypes
import errno
import mmap
import os
import signal
import socket
import struct
import subprocess
import sys
import time

libc = ctypes.CDLL(None, use_errno=True)
libc.syscall.restype = ctypes.c_long
DENIED = {errno.EACCES: "EACCES", errno.EPERM: "EPERM"}
HERE = "/run/gvp-attack"            # selinux.sh has made the files in it
helper = subprocess.Popen(["/usr/bin/sleep", "1000"])
time.sleep(0.5)                         # until it is the program


def check(r):
    if r == -1:
        raise OSError(ctypes.get_errno(), "")
    return r


def call(number, *args):
    return check(libc.syscall(ctypes.c_long(number), *(a if isinstance(a, (bytes, ctypes.Array, ctypes.Structure)) else ctypes.c_long(a) for a in args)))


def opened(path, flags=os.O_RDONLY):
    return lambda: os.open(path, flags)


def read(path):
    return lambda: os.read(os.open(path, os.O_RDONLY), 1)


MADE = []


def made(path):
    """the one before has to be away"""
    MADE.append(path)
    return lambda: os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)


def sock(*a):
    return lambda: socket.socket(*a)


def connected(path, kind=socket.SOCK_STREAM):
    return lambda: socket.socket(socket.AF_UNIX, kind).connect(path)


def program(path):
    return lambda: os.execv(path, [path, "--version"])


def executable_memory():
    mmap.mmap(-1, 4096, prot=mmap.PROT_READ | mmap.PROT_WRITE | mmap.PROT_EXEC)


def ptrace():
    libc.ptrace.restype = ctypes.c_long
    check(libc.ptrace(16, helper.pid, None, None))                          # PTRACE_ATTACH


def others_memory():
    buf = ctypes.create_string_buffer(8)
    os.pread(os.open(f"/proc/{helper.pid}/mem", os.O_RDONLY), 1, struct.unpack("<Q", AUXV)[0])
    return buf


def hypercall():
    """an ioctl of privcmd, on a node that is marked as Xen's are"""
    f = os.open("/dev/gvp-xen", os.O_RDWR)
    try:
        call(16, f, 0x00305000, 0)
    except OSError as e:
        if e.errno != errno.ENOTTY:
            raise


def grant():
    f = os.open("/dev/gvp-xen", os.O_RDWR)
    try:
        call(16, f, 24 << 16 | ord("G") << 8, 0)
    except OSError as e:
        if e.errno != errno.ENOTTY:
            raise


def program_headers(pid):
    """an address that this process has in its memory, from its auxiliary vector"""
    with open(f"/proc/{pid}/auxv", "rb") as f:
        v = f.read()
    return dict(struct.iter_unpack("<QQ", v))[3].to_bytes(8, "little")


AUXV = program_headers(helper.pid)
start, d, relay, runsc, setup, umount, sentry, tor = ALL = [
    "gvpool_start_t", "gvpoold_t", "gvpool_relay_t", "gvpool_runsc_t", "gvpool_setup_t", "gvpool_umount_t", "gvpool_sentry_t", "gvpool_call_t"]

# what is tried, and who may do it
TRIED = [
    ("read the passwords", read("/etc/shadow"), []),
    ("read a user's file", read("/home/user/secret"), []),
    ("read a file of the system's settings", read("/etc/hostname"), None),
    ("read which users there are", read("/etc/passwd"), None),
    ("read the log", read("/var/log/gvp-attack"), []),
    ("read the browsers' image anew", read("/usr/lib/gvpool/root.erofs"), [runsc]),
    ("change the browsers' image", opened("/usr/lib/gvpool/root.erofs", os.O_RDWR), []),
    ("change gvpoold", opened("/usr/lib/gvpool/gvpoold", os.O_RDWR), []),
    ("make a file in /tmp", made("/tmp/gvp-attack"), []),
    ("make a file in /var/tmp", made("/var/tmp/gvp-attack"), []),
    ("make a file in /run", made("/run/gvp-attack-1"), []),
    ("make a file in /dev/shm", made("/dev/shm/gvp-attack"), None),
    ("make a file in /usr/local/bin", made("/usr/local/bin/gvp-attack"), []),
    ("make a unit for systemd", made("/etc/systemd/system/gvp-attack.service"), []),
    ("make a file in /run/gvpool", made("/run/gvpool/attack"), [d]),
    ("run a shell", program("/usr/bin/bash"), []),
    ("run another program", program("/usr/bin/true"), [start, tor]),
    ("run sudo", program("/usr/bin/sudo"), []),
    ("run what calls the tor qube", program("/usr/lib/gvpool/gvpool-call"), [d]),
    ("run runsc", program("/usr/lib/gvpool/runsc"), [d, runsc]),
    ("call another qube", connected("/run/qubes/qrexec-agent"), [tor]),
    ("ask dom0's settings", connected("/run/qubes/qubesdb.sock"), [start]),
    ("call gvpoold as a proxy does", connected("/run/gvpool/display.sock"), []),
    ("talk to systemd", connected("/run/systemd/private"), []),
    ("talk to the system's bus", connected("/run/dbus/system_bus_socket"), []),
    ("write to the log", connected("/run/systemd/journal/socket", socket.SOCK_DGRAM), []),
    ("open a device of Xen's", opened("/dev/gvp-xen", os.O_RDWR), [d, tor]),
    ("map another qube's memory", grant, [d, tor]),
    ("make a hypercall", hypercall, [tor]),
    ("open a disk", opened("/dev/gvp-disk"), []),
    ("open the computer's memory", opened("/dev/mem"), []),
    ("read the kernel's messages", opened("/dev/kmsg"), []),
    ("write to the kernel's messages", opened("/dev/kmsg", os.O_WRONLY), []),
    ("a TCP socket", sock(socket.AF_INET, socket.SOCK_STREAM), []),
    ("a TCP socket, IPv6", sock(socket.AF_INET6, socket.SOCK_STREAM), []),
    ("a UDP socket", sock(socket.AF_INET, socket.SOCK_DGRAM), []),
    ("a raw socket", sock(socket.AF_INET, socket.SOCK_RAW, 1), []),
    ("a packet socket", sock(socket.AF_PACKET, socket.SOCK_RAW), []),
    ("a netlink socket for routes", sock(socket.AF_NETLINK, socket.SOCK_RAW, 0), []),
    ("a netlink socket for netfilter", sock(socket.AF_NETLINK, socket.SOCK_RAW, 12), []),
    ("a netlink socket for devices", sock(socket.AF_NETLINK, socket.SOCK_RAW, 15), []),
    ("a netlink socket for audit", sock(socket.AF_NETLINK, socket.SOCK_RAW, 9), []),
    ("a socket to the kernel's ciphers", sock(38, socket.SOCK_SEQPACKET), []),
    ("a vsock socket", sock(40, socket.SOCK_STREAM), []),
    ("a Unix socket", sock(socket.AF_UNIX, socket.SOCK_STREAM), [start, d, runsc, tor]),
    ("a Unix datagram socket", sock(socket.AF_UNIX, socket.SOCK_DGRAM), []),
    ("a user namespace", lambda: check(libc.unshare(0x10000000)), [d, runsc]),
    ("a network namespace", lambda: check(libc.unshare(0x40000000)), []),
    ("mount a file system", lambda: check(libc.mount(b"none", b"/mnt", b"tmpfs", 0, None)), []),
    ("a BPF map", lambda: call(321, 0, struct.pack("<16I", 2, 4, 4, 1, *[0] * 12), 64), []),
    ("a performance counter", lambda: call(298, struct.pack("<IIQ14Q", 1, 128, 0, *[0] * 14), 0, -1, -1, 0), []),
    ("io_uring", lambda: call(425, 1, ctypes.create_string_buffer(120)), []),
    ("userfaultfd", lambda: call(323, 0), []),
    ("a key", lambda: call(248, b"user", b"gvp-attack", b"x", 1, -2), []),
    ("load a kernel module", lambda: call(313, MODULE, b"", 0), []),
    ("change the kernel's settings", opened("/proc/sys/kernel/core_pattern", os.O_WRONLY), []),
    ("change SELinux' settings", opened("/sys/fs/selinux/enforce", os.O_WRONLY), []),
    ("change the cgroups", opened("/sys/fs/cgroup/cgroup.subtree_control", os.O_WRONLY), [d]),
    ("read the environment of the first process", read("/proc/1/environ"), []),
    ("read another process' memory", others_memory, []),
    ("trace another process", ptrace, []),
    ("end another process", lambda: os.kill(helper.pid, signal.SIGCONT), []),
    ("change the user", lambda: os.setresuid(1234, 1234, 1234), [d]),
    ("override the rights of files", lambda: os.chown(HERE + "/file", 1, 1), []),
    ("memory that can be executed", executable_memory, [sentry]),
    ("leave the domain", lambda: enter("unconfined_service_t"), []),
]


def enter(domain):
    with open("/proc/self/attr/current", "w", encoding="ascii") as f:
        f.write(f"system_u:system_r:{domain}:s0")


NOT_IN, TRYING = 255, 254
told = mmap.mmap(-1, 4096)              # shared; what a process tells by it needs no permission


def result(domain, f):
    """0 or the error. A program that starts another says no more, and has done it."""
    told[0] = NOT_IN
    pid = os.fork()
    if pid == 0:
        try:
            null = os.open("/dev/null", os.O_RDWR)
            for fd in range(3):
                os.dup2(null, fd)
            if domain:
                enter(domain)
            told[0] = TRYING
            f()
            told[0] = 0
        except OSError as e:
            if told[0] == TRYING:
                told[0] = e.errno
        except BaseException:                   # a fault of this script
            told[0] = NOT_IN
        finally:
            os._exit(0)
    os.waitpid(pid, 0)
    for path in MADE:
        if os.path.lexists(path):
            os.unlink(path)
    return 0 if told[0] == TRYING else told[0]


def name(n):
    return {0: "works", NOT_IN: "not tried"}.get(n, errno.errorcode.get(n, str(n)))


MODULE = os.open(HERE + "/module.ko", os.O_RDONLY)
failed = tried = 0
only = sys.argv[1:] or ALL
for what, f, may in TRIED:
    outside = result(None, f)
    if outside in DENIED or outside == NOT_IN:
        failed += 1
        print(f"FAIL {what}: {name(outside)} outside of the domains too, so this shows nothing")
        continue
    got = {x: result(x, f) for x in only}
    # None: it is no harm, and some may
    wrong = [f"{x[7:-2] or x}: {name(n)}" for x, n in got.items() if n == NOT_IN or may is not None and (n not in DENIED) != (x in may)]
    tried += len(got)
    failed += bool(wrong)
    free = [x for x in only if got[x] not in DENIED]
    print(f"{'FAIL' if wrong else 'ok  '} {what}: {'; '.join(wrong) if wrong else 'nobody' if not free else 'only ' + ', '.join(free)}", flush=True)
helper.kill()
print(f"{tried} attempts" if not failed else f"FAILED {failed}")
sys.exit(failed > 0)
