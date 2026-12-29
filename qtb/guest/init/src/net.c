/* net.c -- see net.h. */
#include "net.h"

#include "common.h"

#include <arpa/inet.h>
#include <errno.h>
#include <linux/neighbour.h>
#include <linux/netlink.h>
#include <linux/rtnetlink.h>
#include <net/if.h>
#include <stdio.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

/* The link-layer address every Qubes vif backend has (vif-route-qubes). */
static const unsigned char backend_mac[6] = { 0xfe, 0xff, 0xff, 0xff, 0xff, 0xff };

/* One request: header, the family-specific body, room for attributes. */
struct request {
    struct nlmsghdr hdr;
    union {
        struct ifaddrmsg addr;
        struct ndmsg neigh;
        struct ifinfomsg link;
        struct rtmsg route;
    } body;
    char attrs[64];
};

static void request_init(struct request *req, unsigned short type,
                         unsigned short flags, size_t body_len)
{
    memset(req, 0, sizeof(*req));
    req->hdr.nlmsg_len = (unsigned int)NLMSG_LENGTH(body_len);
    req->hdr.nlmsg_type = type;
    req->hdr.nlmsg_flags = (unsigned short)(NLM_F_REQUEST | NLM_F_ACK | flags);
    req->hdr.nlmsg_seq = 1;
}

static void request_attr(struct request *req, unsigned short type,
                         const void *data, unsigned short len)
{
    struct rtattr *rta =
        (struct rtattr *)(void *)((char *)req + NLMSG_ALIGN(req->hdr.nlmsg_len));

    /* The attribute area is sized for the largest request below; the
     * callers pass fixed-size payloads only. */
    rta->rta_type = type;
    rta->rta_len = (unsigned short)RTA_LENGTH(len);
    memcpy(RTA_DATA(rta), data, len);
    req->hdr.nlmsg_len = (unsigned int)(NLMSG_ALIGN(req->hdr.nlmsg_len) +
                                        RTA_ALIGN(rta->rta_len));
}

/* Send one request and wait for its acknowledgement. */
static int request_send(int fd, struct request *req)
{
    struct sockaddr_nl kernel = { .nl_family = AF_NETLINK };
    union {
        struct nlmsghdr hdr;
        char raw[1024];
    } reply;
    ssize_t n;

    if (sendto(fd, req, req->hdr.nlmsg_len, 0, (struct sockaddr *)&kernel,
               sizeof(kernel)) < 0)
        return -1;
    do {
        n = recv(fd, &reply, sizeof(reply), 0);
    } while (n < 0 && errno == EINTR);
    if (n < 0)
        return -1;
    if ((size_t)n < NLMSG_LENGTH(sizeof(struct nlmsgerr)) ||
        reply.hdr.nlmsg_type != NLMSG_ERROR) {
        errno = EPROTO;
        return -1;
    }
    /* An acknowledgement is an NLMSG_ERROR message with error 0. */
    errno = -((struct nlmsgerr *)NLMSG_DATA(&reply.hdr))->error;
    return errno ? -1 : 0;
}

unsigned int net_ifindex(const char *ifname)
{
    return if_nametoindex(ifname);
}

static int link_up(int fd, unsigned int index)
{
    struct request req;

    request_init(&req, RTM_NEWLINK, 0, sizeof(req.body.link));
    req.body.link.ifi_family = AF_UNSPEC;
    req.body.link.ifi_index = (int)index;
    req.body.link.ifi_flags = IFF_UP;
    req.body.link.ifi_change = IFF_UP;
    return request_send(fd, &req);
}

int net_link_up(const char *ifname)
{
    unsigned int index = if_nametoindex(ifname);
    int fd, r, saved;

    if (index == 0)
        return -1;
    fd = socket(AF_NETLINK, SOCK_RAW | SOCK_CLOEXEC, NETLINK_ROUTE);
    if (fd < 0)
        return -1;
    r = link_up(fd, index);
    saved = errno;
    (void)close(fd);
    errno = saved;
    return r;
}

int net_configure(const char *ifname, const char *ip, const char *gw,
                  const char **failed_step)
{
    static const unsigned short upsert = NLM_F_CREATE | NLM_F_REPLACE;
    struct in_addr ip_addr, gw_addr;
    struct request req;
    unsigned int index;
    int fd, saved;

    *failed_step = "parse-address";
    if (inet_pton(AF_INET, ip, &ip_addr) != 1 || inet_pton(AF_INET, gw, &gw_addr) != 1) {
        errno = EINVAL;
        return -1;
    }
    *failed_step = "find-interface";
    index = if_nametoindex(ifname);
    if (index == 0)
        return -1;
    *failed_step = "netlink-socket";
    fd = socket(AF_NETLINK, SOCK_RAW | SOCK_CLOEXEC, NETLINK_ROUTE);
    if (fd < 0)
        return -1;

    *failed_step = "address";
    request_init(&req, RTM_NEWADDR, upsert, sizeof(req.body.addr));
    req.body.addr.ifa_family = AF_INET;
    req.body.addr.ifa_prefixlen = 32;
    req.body.addr.ifa_scope = RT_SCOPE_UNIVERSE;
    req.body.addr.ifa_index = index;
    request_attr(&req, IFA_LOCAL, &ip_addr, sizeof(ip_addr));
    request_attr(&req, IFA_ADDRESS, &ip_addr, sizeof(ip_addr));
    if (request_send(fd, &req) < 0)
        goto fail;

    /* Before "link up", as setup-ip does: the entry is there when the first
     * packet leaves. Taking the link down flushes it; this function is run
     * again whenever a new interface appears. */
    *failed_step = "neighbour";
    request_init(&req, RTM_NEWNEIGH, upsert, sizeof(req.body.neigh));
    req.body.neigh.ndm_family = AF_INET;
    req.body.neigh.ndm_ifindex = (int)index;
    req.body.neigh.ndm_state = NUD_PERMANENT;
    request_attr(&req, NDA_DST, &gw_addr, sizeof(gw_addr));
    request_attr(&req, NDA_LLADDR, backend_mac, sizeof(backend_mac));
    if (request_send(fd, &req) < 0)
        goto fail;

    *failed_step = "link-up";
    if (link_up(fd, index) < 0)
        goto fail;

    /* Needs the link to be up (ENETDOWN otherwise). */
    *failed_step = "route";
    request_init(&req, RTM_NEWROUTE, upsert, sizeof(req.body.route));
    req.body.route.rtm_family = AF_INET;
    req.body.route.rtm_dst_len = 32;
    req.body.route.rtm_table = RT_TABLE_MAIN;
    req.body.route.rtm_protocol = RTPROT_STATIC;
    req.body.route.rtm_scope = RT_SCOPE_LINK;
    req.body.route.rtm_type = RTN_UNICAST;
    request_attr(&req, RTA_DST, &gw_addr, sizeof(gw_addr));
    request_attr(&req, RTA_OIF, &index, sizeof(index));
    if (request_send(fd, &req) < 0)
        goto fail;

    *failed_step = NULL;
    return close(fd);
fail:
    saved = errno;
    (void)close(fd);
    errno = saved;
    return -1;
}

int net_carrier(const char *ifname)
{
    char path[64], value[8];
    int n = snprintf(path, sizeof(path), "/sys/class/net/%s/carrier", ifname);

    if (n < 0 || (size_t)n >= sizeof(path))
        return 0;
    /* Reading fails with EINVAL while the interface is down. */
    return read_small_file(path, value, sizeof(value)) > 0 && value[0] == '1';
}
