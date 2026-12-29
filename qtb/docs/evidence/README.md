# Evidence: screenshots of the end-to-end runs

Five pictures of dom0's screen, taken by `test/e2e/qtb-e2e.sh --suite` on
2026-12-25 (`test/e2e/README.md` has the steps, all checks, and the times).

**Conditions, for all of them.** Not a Qubes system and not real hardware: Xen
4.17 inside QEMU 8.2.2 without hardware virtualisation (TCG, shadow paging),
with a small test dom0. The guest is the real one: `qtb-root.img` (SHA-256
`39dfe0f84c77d5bbc907a7c6f8bff74fa34400461c9c5c55c13aeb58d6ef3f8b`) and kernel
6.18.71 (`3e984cb24708f5ca9a5f5ee508a5868b38bed1720525f6ecec3ee00bab6518dc`)
with the production command line, 2000 MiB, 2 vCPUs, `/vm-config/qtb-net mux`,
label red. In dom0 an Xvfb of 1920x1080 stands in for the screen. The windows
are drawn by `qubes-guid` 4.3.21 (release4.3). In the `hit-` pictures there is
no window manager, hence no title bar. Black is the empty root window. The
pictures are the X server's pixels, converted to PNG and not edited.

| File | SHA-256 (first 16) | What it shows | Run |
|---|---|---|---|
| `hit-a-start-page.png` | `00368339b1a0da30` | Pool hit. Tor Browser's start page, 4 to 7 emulated seconds after `xl unpause` was called. The browser had been started, and had painted this, before any GUI daemon existed; then the guest was paused for 11 s. The GUI daemon was started after the unpause. Text, icons and the address bar are complete; the hash of the window's pixels in dom0 equals the one taken inside the guest before the pause. | `suite-hit/run1` |
| `hit-b-page-through-qrexec.png` | `4cc00f1fe20ee0eb` | The same session: `http://qtb-one.onion/`, typed into the address bar by key events in dom0. The page is `test/e2e/dom0/page.html`, served by a SOCKS stub in dom0; the way there is the one the page names. The small square is the place of an image from a third site, for which the stub has only a web page. "Transferring data" is that request. | `suite-hit/run1` |
| `hit-e-german-layout.png` | `079ba351da60092c` | Another pool hit: the keyboard layout was changed from `us` to `de` in dom0 while the guest was paused. `http://zy-one.onion/` was typed with the German keys; with the guest still on `us` it would read otherwise (`z` and `y`, `:`, `/` and `-` are on other keys). | `suite-hit-layout/run1` |
| `everyday-f-menu.png` | `739fcec3115ccfd1` | A third pool hit, scenario "everyday use", with a window manager in dom0 (openbox: the title bar and the thin frame are its own, not those of a Qubes dom0). The page has a script, which has run (level Standard). The application menu is a separate window without a frame of the window manager; the red border is painted by `qubes-guid`, in the colour of the qube's label, and the test has checked every pixel of it. | `suite-everyday/run1` |
| `everyday-f-safest.png` | `47b112d627ea723d` | The same session after the security level had been set to Safest in Settings and the browser had restarted, as it must, in the same qube. The same page: its script has not run, and has reported nothing to the server. The shield's panel says "Safest". | `suite-everyday/run1` |

What they do not show: tor, a network, a real tor qube (dom0 is the other end of
the qrexec call), dom0's policy, dom0's own window manager, or anything about
speed on real hardware.

## What the SOCKS stub logged

`suite-hit/run1` (time is dom0's monotonic clock; the unpause was at 118.8, the
passwords are random per site and browser start, and cut here):

      138.4  qtb-one.onion:80          user qtb-one.onion:0     password 1745597f...  GET / HTTP/1.1
      152.6  qtb-third-party.onion:80  user qtb-one.onion:0     password 1745597f...  GET /image HTTP/1.1
      159.8  qtb-one.onion:80          user qtb-one.onion:0     password 1745597f...  GET /favicon.ico HTTP/1.1
      172.8  qtb-two.onion:80          user qtb-two.onion:0     password 52c52c9c...  GET / HTTP/1.1
      179.4  qtb-third-party.onion:80  user qtb-two.onion:0     password 52c52c9c...  GET /image HTTP/1.1
      189.3  qtb-two.onion:80          user qtb-two.onion:0     password 52c52c9c...  GET /favicon.ico HTTP/1.1

Before the unpause it logged nothing, while `qtb-socks` counted 11 refused
connections: 10 of the browser, 1 of the test. The second site was opened in a
second tab; it has a user name and a password of its own.

`suite-everyday/run1` (unpause at 119.5, restart confirmed at 358.4):

      139.7  qtb-one.onion:80          user qtb-one.onion:0     password ecfcfe69...  GET / HTTP/1.1
      157.1  qtb-one.onion:80          user qtb-one.onion:0     password ecfcfe69...  GET /script-ran?1798162802703 HTTP/1.1
      161.2  qtb-one.onion:80          user qtb-one.onion:0     password ecfcfe69...  GET /favicon.ico HTTP/1.1
      218.9  qtb-one.onion:80          user qtb-one.onion:0     password ecfcfe69...  GET / HTTP/1.1
      225.4  qtb-one.onion:80          user qtb-one.onion:0     password ecfcfe69...  GET /script-ran?1798162871121 HTTP/1.1
      246.6  qtb-one.onion:80          user qtb-one.onion:0     password ecfcfe69...  GET /typed?Gr%C3%BC%C3%9Fe%2C%20%E4%BD%A0%E5%A5%BD HTTP/1.1
      412.2  securedrop.org:443        user --unknown--:0       password 3ad3bed3...  (TLS)
    (9 more like it until 415.0)
      465.8  qtb-one.onion:80          user qtb-one.onion:0     password c6c9707a...  GET / HTTP/1.1
      491.5  qtb-one.onion:80          user qtb-one.onion:0     password c6c9707a...  GET /favicon.ico HTTP/1.1

`/script-ran` is the report of the page's script, `/typed` what was pasted into
the page's text field from dom0's clipboard. After the restart the passwords are
new, the browser looks for updates of its onion aliases (at once this time: the
gate is open), and the page is fetched again, but its script no longer reports.

## Timelines (emulated seconds)

`suite-hit/run1`:

       create    resume       guest  event
        0.000                        [dom0] xl-create-issued
        0.969                        [dom0] xl-create-returned
        1.219                        [dom0] qubesdb-daemon-started
        1.512                        [dom0] guest-unpaused
        1.922                        [dom0] first-output:guest-qtb-disp.log
        3.485                 1.603  init start
        3.565                 1.692  init qrexec-agent-started pid=47
        4.399                        [dom0] qrexec-connected
        4.466                        [dom0] test-start
        4.528                 2.655  init qubesdb-synced ms=888
        4.574                        [dom0] wfrs-called
        4.783                 2.908  init gui-agent-started pid=54 xid=0 w=1920 h=1080
        5.941                 4.071  run-xorg start w=1920 h=1080 gui_domid=0
        5.965                 4.099  run-xorg exec input_socket_wait_us=18276
        9.010                 7.138  init gui-started
        9.059                 7.184  session x-ready w=1920 h=1080
        9.081                 7.215  session browser-exec pid=68
       53.174                51.301  session window-mapped id=0x600002 w=1400 h=1013
       73.309                71.441  session ready quiesced=0 ms_since_map=20140
       73.442                        [dom0] wfrs-returned
       86.571                        [dom0] guest-picture-at-rest
       99.408                        [dom0] pause-issued
       99.609                        [dom0] paused
      110.778     0.000              [dom0] unpause-issued
      110.985     0.207              [dom0] unpaused
      111.020     0.241              [dom0] guid-start
      111.833     1.055              [dom0] monitor-layout-send
      113.074     2.296     111.182  init activated
      113.203     2.424              [dom0] monitor-layout-done
      113.671     2.893              [dom0] window-mapped
      114.055     3.277              [dom0] window-content
      114.507     3.728              [dom0] guid-connected
      117.992     7.213              [dom0] b.page1-typed
      118.961     8.183              [dom0] b.page1-return
      149.662    38.884              [dom0] page1-visible
      158.108    47.329              [dom0] b.page2-typed
      159.143    48.365              [dom0] b.page2-return
      179.270    68.492              [dom0] page2-visible
      186.336    75.558              [dom0] end-issued
      191.571    80.793     189.705  session browser-exit status=0 ready=1
      191.579    80.800     189.710  init poweroff reason=session-exit status=0
      193.245    82.466              [dom0] domain-gone
      206.350    95.572              [dom0] test-end

`suite-everyday/run1`, from the unpause on:

       create    resume       guest  event
      108.043     0.000              [dom0] unpause-issued
      108.507     0.464              [dom0] unpaused
      108.640     0.597              [dom0] guid-start
      109.229     1.186              [dom0] monitor-layout-send
      110.491     2.449              [dom0] monitor-layout-done
      110.859     2.816     108.893  init activated
      112.193     4.150              [dom0] window-mapped
      112.865     4.822              [dom0] window-content
      113.698     5.655              [dom0] guid-connected
      117.218     9.175              [dom0] f.page-standard-typed
      118.432    10.389              [dom0] f.page-standard-return
      148.794    40.751              [dom0] page-standard-visible
      156.075    48.032              [dom0] f.menu-clicked
      188.883    80.840              [dom0] f.context-menu-clicked
      225.641   117.599              [dom0] f.copied
      231.370   123.327              [dom0] f.paste-asked
      346.939   238.897              [dom0] f.restart-confirmed
      354.368   246.325     352.406  session browser-restarted pid=487
      396.553   288.510              [dom0] restarted-window-mapped
      421.130   313.087              [dom0] restarted-window-content
      428.014   319.971              [dom0] f.page-safest-typed
      429.480   321.437              [dom0] f.page-safest-return
      478.549   370.506              [dom0] page-safest-visible
      517.106   409.063              [dom0] end-issued
      521.046   413.003     519.081  session browser-exit status=0 ready=1
      521.057   413.014     519.103  init poweroff reason=session-exit status=0
      523.311   415.269              [dom0] domain-gone
      533.717   425.675              [dom0] test-end
