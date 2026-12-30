#!/bin/sh
# process 1 of the sandbox: X server, browser, driver
mkdir -p /tmp/.X11-unix /run/qtb/socks; chmod 1777 /tmp/.X11-unix
Xvfb :0 -screen 0 1280x900x24 -fbdir /gvp/fb -noreset -nolisten tcp -ac -s 0 > /tmp/x.log 2>&1 &
i=0; while [ ! -S /tmp/.X11-unix/X0 ] && [ $i -lt 200 ]; do sleep 0.1; i=$((i+1)); done
python3 /lab/net.py &
exec python3 /lab/drive.py
