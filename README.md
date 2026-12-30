# Fata Morgana

Disposable Tor Browsers for Qubes OS R4.3 that are already waiting when you
click. The browser and tor are in different qubes, as with Whonix, but this is
built to be fast and convenient, and **it protects you less than Whonix does**.

**This is an experiment.** Since 2026-12-30 gvpool and the tor unikernel have
run on one real Qubes system, with ordinary and onion sites over the live Tor
network; `qtb/` has run only in a container and on an emulated Xen. Each part's
README and the release's notes say what was tested and what was not. Nobody
outside of the project has reviewed the tor client.

**To try it**, take the files of
[release v0.1.0](https://github.com/arkenoi/fata-morgana/releases/tag/v0.1.0);
the steps are in its notes. What it needs is a Qubes R4.3 machine with about
6 GB of memory to spare. The other ways to set it up are in
[gvpool's README](gvpool/README.md#installing).

## Files and links

A browser of the release, which is gvpool, is as closed off from your other
qubes as a disposable is. Besides text through Qubes' clipboard keys, three
things can cross, and dom0 asks you each time:

* **A file into a browser:** `qvm-copy` in any qube, or "Copy to other qube"
  in its file manager, with the window's own qube as the target. Its name,
  like `disp1234`, is in the window's title bar. The browser's upload dialog
  then finds the file in the folder `QubesIncoming`.
* **A download out of a browser:** when a download is complete, a strip at the
  lower edge of the window names it. "Send to qube..." there makes dom0 ask
  where to, and the file arrives as after `qvm-copy`. If you say no, or the
  other qube stops half way, the strip says that the file was not sent, and it
  can be sent again.
* **A link into another qube:** "Open in another qube..." in the menu of a
  link. That qube opens it **without tor**, unless it has tor of its own.
  Release v0.1.0 does not have this one yet.

**When the window is closed, everything in it is gone:** the browser, what it
has downloaded and what was copied into it. It does not ask about downloads
that were not sent.

The limits, and how your own policy in dom0 decides, are in gvpool's README
under [Files](gvpool/README.md#files) and
[Links to other qubes](gvpool/README.md#links-to-other-qubes).

## The parts

| | what it is |
|---|---|
| [`qtb/`](qtb/README.md) | One small qube per browser: a launcher OS of its own with nothing in it but Xorg, the Qubes agents and Tor Browser, kept ready by R4.3's preloaded disposables. |
| [`gvpool/`](gvpool/README.md) | Many browsers in one backend qube, each in a gVisor sandbox and with a window qube of its own, a Mirage unikernel with 64 MiB. |
| [qubes-mirage-tor](https://github.com/arkenoi/qubes-mirage-tor) | The tor qube as a Mirage unikernel, `core-tor-u`: one for all browsers, which keeps their circuits apart. gvpool's installer sets it up. `sys-whonix` can be used instead; the service for it is in [`qtb/torvm`](qtb/torvm/README.md). |

`qtb/` and gvpool are two ways to do the same thing; you need one of them, and
a tor qube:

* **`qtb/`** keeps browsers apart with Xen, as disposables always are. Every
  waiting or open browser costs the memory of a whole qube.
* **`gvpool/`** needs less memory for several browsers, but they share a qube and
  its Linux kernel, with gVisor between that kernel and each browser.

gvpool also needs `qtb/` to be built: its sandboxes run the image
`qtb-root.img` that `qtb/build.sh` makes, and its Xen tests use qtb's bench.

What the browser and the tor qube say to each other, the service
`qtb.SocksMux`, is described in section 7 of
[`qtb/DESIGN.md`](qtb/DESIGN.md).

## Licence

MIT for this project's own files. A few patches and two files have the licence
of the code they come from, and the built image contains the work of many
others: see [THIRD-PARTY.md](THIRD-PARTY.md) and
[`gvpool/THIRD-PARTY.md`](gvpool/THIRD-PARTY.md).
