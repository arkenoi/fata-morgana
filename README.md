# Fata Morgana

Disposable Tor Browsers for Qubes OS R4.3 that are already waiting when you
click. The browser and tor are in different qubes, as with Whonix, but this is
built to be fast and convenient, and **it protects you less than Whonix does**.

**The browser side has never run on a real Qubes system.** It was built and
tested in a container and on an emulated Xen; each part's README says what
was tested and what was not.

## The parts

| | what it is |
|---|---|
| [`qtb/`](qtb/README.md) | One small qube per browser: a launcher OS of its own with nothing in it but Xorg, the Qubes agents and Tor Browser, kept ready by R4.3's preloaded disposables. |
| [gvpool](https://github.com/arkenoi/gvpool) | Many browsers in one backend qube, each in a gVisor sandbox and with a window qube of its own, a Mirage unikernel with 64 MiB. |
| [qubes-mirage-tor](https://github.com/arkenoi/qubes-mirage-tor) | The tor qube as a Mirage unikernel. `sys-whonix` can be used instead; the service for it is in [`qtb/torvm`](qtb/torvm/README.md). |

`qtb/` and gvpool are two ways to do the same thing; you need one of them, and
a tor qube:

* **`qtb/`** keeps browsers apart with Xen, as disposables always are. Every
  waiting or open browser costs the memory of a whole qube.
* **gvpool** needs less memory for several browsers, but they share a qube and
  its Linux kernel, with gVisor between that kernel and each browser.

gvpool also needs `qtb/` to be built: its sandboxes run the image
`qtb-root.img` that `qtb/build.sh` makes, and its Xen tests use qtb's bench.

What the browser and the tor qube say to each other, the service
`qtb.SocksMux`, is described in section 7 of
[`qtb/DESIGN.md`](qtb/DESIGN.md).

## Licence

MIT for this project's own files. A few patches and two files have the licence
of the code they come from, and the built image contains the work of many
others: see [THIRD-PARTY.md](THIRD-PARTY.md).
