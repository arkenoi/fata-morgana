# shellcheck shell=dash
# The hotplug script of the tor qube's network card: nothing answers behind it.
cat > /bench/vif <<'V'
#!/bin/sh
export PATH=/usr/lib/xen-4.17/bin:/usr/sbin:/usr/bin:/sbin:/bin
case $1 in
    online)
        ip link set "$vif" up
        ip addr add 10.138.0.1/32 dev "$vif"
        ip route add 10.137.0.9 dev "$vif"
        xenstore-write "$XENBUS_PATH/hotplug-status" connected ;;
esac
V
chmod 755 /bench/vif
