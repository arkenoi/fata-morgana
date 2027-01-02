#!/bin/bash
# Do the windows of dom0's services open on a Wayland desktop (KWin, as in the preview of Qubes 4.4)? They run without the session's environment
echo start ; time timeout 400 dnf install -yq --setopt=install_weak_deps=False kwin-wayland xorg-x11-server-Xwayland xset zenity xrdb xauth xhost procps-ng dbus-daemon dbus-tools libcap dbus-daemon mesa-dri-drivers mesa-libEGL mesa-libgbm git util-linux findutils xwininfo >/tmp/dnf.log 2>&1 || tail -5 /tmp/dnf.log
cat /etc/fedora-release ; rpm -q kwin-wayland kwin xorg-x11-server-Xwayland zenity gtk4
getcap /usr/bin/kwin_wayland ; setcap -r /usr/bin/kwin_wayland ; useradd -m -u 1000 user ; mkdir -p -m 700 /run/user/1000 /tmp/.X11-unix ; chown user /run/user/1000 ; chmod 1777 /tmp/.X11-unix
cat >/tmp/session.sh <<'S'
export XDG_RUNTIME_DIR=/run/user/1000 KWIN_COMPOSE=Q QT_LOGGING_RULES="*=false" HOME=/home/user XDG_SESSION_TYPE=wayland
dbus-daemon --session --address=unix:path=/run/user/1000/bus --fork
export DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/1000/bus
cd ; exec kwin_wayland_wrapper --virtual --xwayland --no-lockscreen 'sh -c "env >/tmp/session.env ; sleep 600"'
S
setpriv --reuid=user --regid=user --init-groups bash /tmp/session.sh >/tmp/kwin.log 2>&1 & 
echo installed ; for _ in $(seq 40) ; do [ -s /tmp/session.env ] && break ; sleep 1 ; done ; sleep 3
grep -E 'DISPLAY|XAUTH|XDG_RUN' /tmp/session.env || tail -20 /tmp/kwin.log ; ls -la /run/user/1000 /tmp/.X11-unix ; ps ax | grep -E '[X]wayland|[k]win'
. lab-wl/ref ; git clone -q https://github.com/arkenoi/liteqube /lq ; git -C /lq checkout -q "$LITEQUBE"
# qrexec's way: the user's name, and nothing of the session
bare() { setpriv --reuid=user --regid=user --init-groups env -i HOME=/home/user USER=user LOGNAME=user PATH=/usr/local/bin:/usr/bin:/bin "$@" ; }
tail -5 /tmp/kwin.log ; echo "=== xset without anything" ; bare DISPLAY=:0 timeout 8 xset q 2>&1 | head -2
echo "=== xset with XAUTHORITY" ; bare DISPLAY=:0 "$(grep ^XAUTHORITY /tmp/session.env)" timeout 8 xset q 2>&1 | head -2
echo "=== zenity without anything" ; bare DISPLAY=:0 timeout 5 zenity --question --text=x ; echo "status $? (124: it stood there for 5 seconds)"
echo "=== zenity with XDG_RUNTIME_DIR" ; bare DISPLAY=:0 XDG_RUNTIME_DIR=/run/user/1000 timeout 5 zenity --question --text=x ; echo "status $?"
echo "=== liteqube.ConfirmServer" ; printf '%s\n' core-vpn host:22 SHA256:aa | bare QREXEC_REMOTE_DOMAIN=core-keys timeout 8 bash /lq/1.Base/default/dom0/etc/qubes-rpc/liteqube.ConfirmServer ssh ; echo "status $?"
pkill -9 -u user ; sleep 1 ; exit 0
