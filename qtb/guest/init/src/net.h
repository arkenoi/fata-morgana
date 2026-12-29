/*
 * net.h -- uplink configuration for network mode "tcp" (DESIGN.md section 7).
 *
 * What stock Qubes does in /usr/lib/qubes/setup-ip, minus the default route
 * and DNS: the only thing reachable at layer 3 is the gateway (the tor qube)
 * itself. See docs: research note "net", section A.3.
 */
#ifndef QTB_NET_H
#define QTB_NET_H

#define QTB_UPLINK_IF "eth0"

/* Interface index, or 0 if there is no such interface (yet). */
unsigned int net_ifindex(const char *ifname);

/*
 * The four rtnetlink operations, each idempotent:
 *   address <ip>/32 on the interface
 *   permanent neighbour <gw> -> fe:ff:ff:ff:ff:ff (the fixed MAC of every
 *     Qubes vif backend), so that no ARP round trip is needed
 *   link up
 *   host route <gw>/32, scope link
 * No default route, no DNS. Returns 0, or -1 with errno set and *failed_step
 * pointing at a static name of the step that failed.
 */
int net_configure(const char *ifname, const char *ip, const char *gw,
                  const char **failed_step);

/* Set IFF_UP on an interface. Returns 0, or -1 with errno set. */
int net_link_up(const char *ifname);

/* 1 if the interface reports a carrier, 0 if not (or on any error). */
int net_carrier(const char *ifname);

#endif
