# NET 28: Linux host and virtual networking: netlink, policy routing, bridges, TUN and TAP, Open vSwitch, SR-IOV and DPUs

*Part of the [networking plan](00_plan.md) · You need: [NET 06](06_linux_network_stack.md) (the kernel's packet path), [NET 01](01_network_models_and_layer2.md) (switching and VLANs) and [NET 21](21_container_and_kubernetes_networking.md) (namespaces and veth in containers)*

Every server, access point, router and DPU in a modern network is a Linux host whose networking is assembled from software objects: network namespaces, virtual links, bridges, routing tables, rules and virtual switches, all configured through netlink. Platform and infrastructure interviews probe whether you can build and debug that assembly: "how does `ip` talk to the kernel", "a host has two uplinks and replies leave by the wrong one", "how does a VM's packet reach the wire", "what is a representor", "why is the first packet of a flow slow in Open vSwitch". A weak answer lists commands. A strong answer names the **object** that makes each decision (which routing table, which rule, which bridge forwarding entry, which OpenFlow rule, which cache entry), shows how to read that object's state, and says where the work moves when hardware takes over (SR-IOV, switchdev, DPUs).

This tutorial builds the assembly from real runs in this VM: a C program that speaks rtnetlink directly; a host with two uplinks that chooses one by source address and by firewall mark, including the classic bug that follows; a Linux bridge learning addresses; a TUN device answered by a user-space program; and Open vSwitch with explicit OpenFlow rules, its datapath cache and a trace. The kernel here is minimal (bridge, veth, TUN and IFB only; no bonding, macvlan, VRF device, VLAN filtering or OVS kernel module), so those parts are explained, and Open vSwitch ran with its user-space datapath. Section 13 says what was run and what was not.

**By the end you can:**

- explain netlink: the message header, request flags, ACKs and errors, dumps, attributes and notifications, and write a minimal rtnetlink client;
- build policy routing with several tables and rules, choose an uplink by source or by firewall mark, and explain why marked traffic needs source NAT;
- explain how a Linux bridge learns, floods and ages, and what VLAN filtering adds;
- explain TUN against TAP and how user-space VPNs and VM back ends use them;
- explain bonding modes, macvlan and ipvlan, the VRF device, and veth, and when to choose each;
- describe Open vSwitch's design (ovsdb, ovs-vswitchd, datapath, upcalls, megaflows), program it with OpenFlow and read its caches;
- describe VM networking from virtio-net through vhost to SR-IOV, and the switchdev and representor model behind SmartNICs and DPUs;
- debug a host's networking in a fixed order.

---

## 1. The objects, and how they are configured

```mermaid
flowchart TB
  U[ip, bridge, ovs-vsctl, NetworkManager, your daemon] -->|netlink messages| K[kernel]
  K --> NS[network namespace]
  NS --> D[devices: physical, veth, bridge, tun/tap, bond, macvlan, vrf]
  NS --> R[rules and routing tables]
  NS --> F[netfilter / nftables, conntrack]
  NS --> N[neighbour tables, bridge FDBs]
```

Everything in the figure lives **inside a network namespace**: devices, addresses, routes, rules, firewall state, sockets. A new namespace starts with only `lo`; a **veth pair** is the usual cable between two namespaces (a packet sent into one end comes out of the other). Containers ([NET 21](21_container_and_kubernetes_networking.md)) and every lab in this tutorial are built from those two pieces.

Nothing in the figure is configured by files or by `ioctl` any more: tools send **netlink** messages, and the kernel answers and also **broadcasts** what changed. Section 2 is that protocol.

---

## 2. Netlink

Netlink is a datagram socket family between user space and the kernel. `NETLINK_ROUTE` (rtnetlink) carries links, addresses, routes, rules, neighbours and qdiscs; Generic Netlink carries newer subsystems such as `nl80211` (Wi-Fi, [WF 10](10_wifi/10_linux_wireless_stack_and_openwrt.md)) and ethtool. What the kernel documentation sets out, in short:

- Every message starts with `nlmsghdr`: length, type, flags, sequence number and port ID. Types below 16 are control messages (`NLMSG_ERROR`, `NLMSG_DONE`).
- **Flags**: `NLM_F_REQUEST` on every request; `NLM_F_ACK` to get an answer on success (recommended for every request); `NLM_F_DUMP` for "all objects of this type"; `NLM_F_CREATE`, `NLM_F_EXCL` and `NLM_F_REPLACE` on create requests.
- **ACKs are errors with code 0**: an `NLMSG_ERROR` message whose error field is 0 means success. Without `NLM_F_ACK` the kernel says nothing on success.
- **Dumps** come back as several messages spread over several `recv()` calls and end with `NLMSG_DONE`. A dump is not an atomic snapshot: if the kernel sets `NLM_F_DUMP_INTR`, retry it.
- **Attributes** are type-length-value records, 4-byte aligned, in any order, possibly nested; a parser walks them all.
- **Notifications**: a socket that joins multicast groups receives a message for every change. Use a separate socket for them.
- **Buffers**: each datagram must be read whole; the documentation recommends 32 KB buffers for dumps.

A minimal rtnetlink client that dumps links, creates an address with an ACK, and listens for changes:

```c
// nlrt.c: rtnetlink by hand: dump links, add an address and read the ACK, listen for events
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <errno.h>
#include <net/if.h>
#include <arpa/inet.h>
#include <sys/socket.h>
#include <linux/netlink.h>
#include <linux/rtnetlink.h>

static int nl_open(unsigned groups) {
    int fd = socket(AF_NETLINK, SOCK_RAW | SOCK_CLOEXEC, NETLINK_ROUTE);
    struct sockaddr_nl sa = { .nl_family = AF_NETLINK, .nl_groups = groups };
    if (fd < 0 || bind(fd, (struct sockaddr *)&sa, sizeof sa) < 0) { perror("netlink"); exit(1); }
    return fd;
}

static void print_link(struct nlmsghdr *h, const char *tag) {
    struct ifinfomsg *ifi = NLMSG_DATA(h);
    int len = IFLA_PAYLOAD(h); const char *name = "?"; unsigned mtu = 0;
    for (struct rtattr *a = IFLA_RTA(ifi); RTA_OK(a, len); a = RTA_NEXT(a, len)) {   // attributes are type-length-value records
        if (a->rta_type == IFLA_IFNAME) name = RTA_DATA(a);
        if (a->rta_type == IFLA_MTU) mtu = *(unsigned *)RTA_DATA(a);
    }
    printf("%s ifindex %d %-6s mtu %-5u %s\n", tag, ifi->ifi_index, name, mtu, (ifi->ifi_flags & IFF_UP) ? "UP" : "DOWN");
}

static void dump_links(int fd) {
    struct { struct nlmsghdr h; struct ifinfomsg i; } req = {
        .h = { .nlmsg_len = NLMSG_LENGTH(sizeof(struct ifinfomsg)), .nlmsg_type = RTM_GETLINK,
               .nlmsg_flags = NLM_F_REQUEST | NLM_F_DUMP, .nlmsg_seq = 1 },
        .i = { .ifi_family = AF_UNSPEC } };
    send(fd, &req, req.h.nlmsg_len, 0);
    char buf[32768]; int parts = 0;
    for (;;) {                                           // a dump arrives as several datagrams, ended by NLMSG_DONE
        int n = recv(fd, buf, sizeof buf, 0); parts++;
        for (struct nlmsghdr *h = (void *)buf; NLMSG_OK(h, n); h = NLMSG_NEXT(h, n)) {
            if (h->nlmsg_type == NLMSG_DONE) { printf("(dump complete: %d datagram(s))\n", parts); return; }
            if (h->nlmsg_type == RTM_NEWLINK) print_link(h, "link");
        }
    }
}

static int add_addr(int fd, const char *ifname, const char *ip, int plen, unsigned seq) {
    struct { struct nlmsghdr h; struct ifaddrmsg a; char attrs[64]; } req;
    memset(&req, 0, sizeof req);
    req.h.nlmsg_len = NLMSG_LENGTH(sizeof(struct ifaddrmsg));
    req.h.nlmsg_type = RTM_NEWADDR;
    req.h.nlmsg_flags = NLM_F_REQUEST | NLM_F_ACK | NLM_F_CREATE | NLM_F_EXCL;    // ask for an ACK; fail if it exists
    req.h.nlmsg_seq = seq;
    req.a.ifa_family = AF_INET; req.a.ifa_prefixlen = plen; req.a.ifa_index = if_nametoindex(ifname);
    struct rtattr *rta = (void *)((char *)&req + NLMSG_ALIGN(req.h.nlmsg_len));
    rta->rta_type = IFA_LOCAL; rta->rta_len = RTA_LENGTH(4);
    inet_pton(AF_INET, ip, RTA_DATA(rta));
    req.h.nlmsg_len = NLMSG_ALIGN(req.h.nlmsg_len) + rta->rta_len;
    send(fd, &req, req.h.nlmsg_len, 0);
    char buf[4096]; int n = recv(fd, buf, sizeof buf, 0);
    struct nlmsghdr *h = (void *)buf;
    if (h->nlmsg_type == NLMSG_ERROR) {                // an ACK is an NLMSG_ERROR whose error is 0
        struct nlmsgerr *e = NLMSG_DATA(h);
        printf("RTM_NEWADDR %s/%d seq %u -> %s\n", ip, plen, h->nlmsg_seq, e->error ? strerror(-e->error) : "ACK (error 0)");
        return e->error;
    }
    return 0; (void)n;
}

static void monitor(int fd, int count) {
    char buf[8192];
    while (count > 0) {
        int n = recv(fd, buf, sizeof buf, 0);
        for (struct nlmsghdr *h = (void *)buf; NLMSG_OK(h, n) && count > 0; h = NLMSG_NEXT(h, n), count--) {
            if (h->nlmsg_type == RTM_NEWLINK) print_link(h, "event NEWLINK");
            else if (h->nlmsg_type == RTM_DELLINK) print_link(h, "event DELLINK");
            else if (h->nlmsg_type == RTM_NEWADDR || h->nlmsg_type == RTM_DELADDR) {
                struct ifaddrmsg *a = NLMSG_DATA(h); char ifn[IF_NAMESIZE] = "?"; if_indextoname(a->ifa_index, ifn);
                printf("event %s on %s, prefix length %d\n", h->nlmsg_type == RTM_NEWADDR ? "NEWADDR" : "DELADDR", ifn, a->ifa_prefixlen);
            } else count++;
        }
        fflush(stdout);
    }
}

int main(int argc, char **argv) {
    if (argc > 1 && !strcmp(argv[1], "dump")) dump_links(nl_open(0));
    else if (argc > 4 && !strcmp(argv[1], "add")) { int fd = nl_open(0); add_addr(fd, argv[2], argv[3], atoi(argv[4]), 10); add_addr(fd, argv[2], argv[3], atoi(argv[4]), 11); }
    else if (argc > 2 && !strcmp(argv[1], "monitor")) monitor(nl_open(RTMGRP_LINK | RTMGRP_IPV4_IFADDR), atoi(argv[2]));
    return 0;
}
```

```text
$ ./nlrt dump
link ifindex 1 lo     mtu 65536 DOWN
link ifindex 2 v1     mtu 1500  DOWN
link ifindex 3 v0     mtu 1500  UP
(dump complete: 2 datagram(s))
$ ./nlrt add v0 192.0.2.1 24   (sends the same request twice)
RTM_NEWADDR 192.0.2.1/24 seq 10 -> ACK (error 0)
RTM_NEWADDR 192.0.2.1/24 seq 11 -> File exists
$ ./nlrt monitor 4 &   then: ip link set v1 up; ip addr add 198.51.100.1/24 dev v1
event NEWLINK ifindex 2 v1     mtu 1500  UP
event NEWLINK ifindex 2 v1     mtu 1500  UP
event NEWLINK ifindex 3 v0     mtu 1500  UP
event NEWADDR on v1, prefix length 24
```

- The dump of three links came back in **two datagrams**, and the program had to keep reading until `NLMSG_DONE`.
- The same create request was sent twice: the first was answered with an **ACK** (error 0), the second with **EEXIST** because `NLM_F_EXCL` forbids replacing. That is the whole error model.
- The monitor received a `NEWLINK` for each state change (bringing `v1` up also changed `v0`'s carrier, its veth peer) and a `NEWADDR` for the new address. Routing daemons, network managers and container runtimes follow the system this way, instead of polling.

`ip monitor` and `ip -j` (JSON output) are the command-line views of the same messages. Libraries (`libmnl`, `libnl`, `pyroute2`) wrap the encoding, but interviews on platform roles do ask for the raw shape: header, flags, attributes, ACK.

---

## 3. Policy routing

A host normally has one routing table (`main`) and picks a route by destination. **Policy routing** adds more tables and an ordered list of **rules** that choose which table to consult, by source address, firewall mark, incoming interface, user ID and more. The classic use is a host or router with **two uplinks**.

The lab host has `up1` (address `10.11.0.2`, ISP 1) and `up2` (`10.12.0.2`, ISP 2). The main table's default route uses ISP 1; table 100's uses ISP 2. Two rules send traffic from ISP 2's address, and anything the firewall marks `2`, to table 100. An `nft` rule marks TCP to port 443:

```text
#!/bin/bash
# pbr.sh: a host with two uplinks; choose the uplink by source address and by a firewall mark
for n in h isp1 isp2 net; do ip netns del $n 2>/dev/null; done; sleep 0.2
for n in h isp1 isp2 net; do ip netns add $n; ip -n $n link set lo up; done
pair() { ip link add $3 type veth peer name $4; ip link set $3 netns $1; ip link set $4 netns $2; ip -n $1 link set $3 up; ip -n $2 link set $4 up; }
pair h isp1 up1 d1; ip -n h addr add 10.11.0.2/24 dev up1; ip -n isp1 addr add 10.11.0.1/24 dev d1
pair h isp2 up2 d2; ip -n h addr add 10.12.0.2/24 dev up2; ip -n isp2 addr add 10.12.0.1/24 dev d2
pair isp1 net e1 n1; ip -n isp1 addr add 172.16.1.1/24 dev e1; ip -n net addr add 172.16.1.2/24 dev n1
pair isp2 net e2 n2; ip -n isp2 addr add 172.16.2.1/24 dev e2; ip -n net addr add 172.16.2.2/24 dev n2
ip -n net addr add 198.51.100.10/32 dev lo                      # a server "on the Internet"
for i in 1 2; do ip netns exec isp$i sysctl -qw net.ipv4.ip_forward=1; ip -n isp$i route add 198.51.100.10/32 via 172.16.$i.2; done
ip -n net route add 10.11.0.0/24 via 172.16.1.1; ip -n net route add 10.12.0.0/24 via 172.16.2.1
# the host: main table uses ISP 1; table 100 uses ISP 2
ip -n h route add default via 10.11.0.1
ip -n h route add default via 10.12.0.1 table 100
ip -n h rule add from 10.12.0.2 lookup 100 priority 1000            # traffic sourced from ISP 2's address leaves by ISP 2
ip -n h rule add fwmark 0x2 lookup 100 priority 1001                 # anything the firewall marks 2 leaves by ISP 2
ip netns exec h nft add table ip m
ip netns exec h nft 'add chain ip m out { type route hook output priority mangle; }'
ip netns exec h nft add rule ip m out tcp dport 443 meta mark set 2
```

```text
$ ip rule
0:      from all lookup local
1000:   from 10.12.0.2 lookup 100
1001:   from all fwmark 0x2 lookup 100
32766:  from all lookup main
32767:  from all lookup default
$ ip route show table 100
default via 10.12.0.1 dev up2

$ ip route get: the decision for three different packets
  no source, no mark:   198.51.100.10 via 10.11.0.1 dev up1 src 10.11.0.2 uid 0
  source 10.12.0.2:     198.51.100.10 from 10.12.0.2 via 10.12.0.1 dev up2 table 100 uid 0
  mark 2:               198.51.100.10 via 10.12.0.1 dev up2 table 100 src 10.12.0.2 mark 2 uid 0

$ real traffic: 3 pings from each source, then a TCP connection to port 443; packets sent on each uplink
  ping, default source:  up1 +4  up2 +0
  ping from 10.12.0.2:   up1 +0  up2 +4
  server saw the connection from 10.11.0.2
  TCP to port 443:       up1 +0  up2 +5

$ the fix: source NAT on the second uplink (nft ... oifname "up2" masquerade), then the same connection
  server saw the connection from 10.12.0.2
```

Reading it:

- **`ip rule` is evaluated in priority order.** `local` (priority 0) first, then the two new rules, then `main` and `default`. `ip route get` shows the decision for one packet, including the table: the fastest way to answer "which way will this go?".
- **Source-based routing works as expected**: pings from `10.12.0.2` left by `up2` (a few more packets than pings are counted, the ARP exchange).
- **The mark-based route has a trap.** The TCP connection to port 443 left by `up2`, but the server saw it come from **`10.11.0.2`**, ISP 1's address. The source address was chosen when the socket connected, from the routing decision without a mark; the `nft` mark was applied afterwards, in the output hook, and only rerouted the packet. In a real network, ISP 2 would drop a packet with ISP 1's source address (anti-spoofing filters), and the reply would come back through ISP 1 even if it did not. The fix is **source NAT on each uplink** (`masquerade` on `up2`), after which the server saw `10.12.0.2`.
- **Reverse-path filtering** is the related host setting: with `rp_filter` in strict mode, a packet that arrives on an interface other than the one the host would use to reach its source is dropped, which also breaks asymmetric two-uplink set-ups. Loose mode, or rules that keep each flow on one uplink, fix it.

The same machinery implements **VRFs on Linux**: a VRF device owns a routing table, and a rule sends traffic from its enslaved interfaces to that table (the kernel here has no VRF device, so this is from memory). Routing daemons such as FRR install routes into these tables through netlink.

---

## 4. The Linux bridge

A Linux bridge is a software learning switch ([NET 01](01_network_models_and_layer2.md)): it records which port each source MAC arrived on (the **forwarding database**, FDB), forwards known destinations to one port, floods unknown and broadcast frames to all, and forgets entries after an ageing time. The lab: a bridge in one namespace, three hosts on three ports, and `a` pinging `b` while `c` listens:

```text
$ bridge fdb (learned entries) before any traffic
  (none)
$ a pings b (the ARP request is a broadcast, so the bridge floods it)
3 packets transmitted, 3 received, 0% packet loss, time 636ms
$ bridge fdb after
  02:00:00:00:00:01 on port pa
  02:00:00:00:00:02 on port pb
$ what c, the third port, received during that exchange
  to ff:ff:ff:ff:ff:ff  Who has 10.0.0.2? Tell 10.0.0.1
  (0 ICMP frames: once both MACs were learned, a and b talked port to port)
$ the learned entries' ageing timer (seconds); "ip link set br0 type bridge ageing_time" changes it
  300
$ ip -d link show br0 (selected fields)
forward_delay 1500 ageing_time 30000 stp_state 0 vlan_filtering 0
```

- Before traffic the FDB has no learned entries. After the ping it has `a` and `b`, each on its port.
- The only frame `c` received was the **ARP request**, a broadcast, which the bridge floods. The ARP reply taught the bridge `b`'s port, and from then on the ICMP traffic went port to port: `c` saw no ICMP at all.
- The ageing time is 300 seconds by default. A host that falls silent for longer is flooded to again until it speaks. (`ip -d link` shows `ageing_time` in hundredths of a second.)

Features to know, not run here:

- **VLAN filtering** (`vlan_filtering 1`) makes the bridge VLAN-aware: each port has a list of allowed VLAN IDs, one of them the untagged native VLAN (`pvid`), and the FDB is keyed on MAC and VLAN. This kernel was built without it. It is how one bridge carries many VLANs on an access point or a hypervisor without a sub-interface per VLAN.
- **STP** is off by default (`stp_state 0`), so a loop between two ports is not blocked.
- **Multicast snooping** limits multicast to the ports that joined, as switches do.
- **switchdev** offload (section 8) mirrors the bridge's FDB, VLAN and STP state into a switch ASIC, so the same commands configure hardware.

---

## 5. TUN and TAP

A **TUN** device delivers IP packets to a user-space program, and a **TAP** device delivers Ethernet frames. Each `read()` returns one packet and each `write()` injects one. That is how user-space VPNs work (both `wireguard-go` and strongSwan's user-space IPsec stack in [NET 27](27_vpns_ipsec_wireguard_and_zero_trust.md) ran on TUN), and how a hypervisor's emulated NIC hands frames to a VM (TAP, section 7). The program below opens `tun0` and answers pings itself:

```c
// tunecho.c: open a TUN device and answer pings from user space, the way a user-space VPN sees packets
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <fcntl.h>
#include <stdint.h>
#include <sys/ioctl.h>
#include <net/if.h>
#include <linux/if_tun.h>
#include <arpa/inet.h>

static uint16_t csum(const void *p, int n) {              // the Internet checksum (NET 24, drill 1)
    const uint8_t *b = p; uint32_t s = 0;
    for (; n > 1; n -= 2, b += 2) s += (b[0] << 8) | b[1];
    if (n) s += b[0] << 8;
    while (s >> 16) s = (s & 0xffff) + (s >> 16);
    return htons(~s & 0xffff);
}

int main(int argc, char **argv) {
    int fd = open("/dev/net/tun", O_RDWR);
    struct ifreq ifr = { .ifr_flags = IFF_TUN | IFF_NO_PI };   // TUN: IP packets, no extra header; TAP would give Ethernet frames
    strncpy(ifr.ifr_name, "tun0", IFNAMSIZ);
    if (fd < 0 || ioctl(fd, TUNSETIFF, &ifr) < 0) { perror("tun"); return 1; }
    printf("opened %s\n", ifr.ifr_name); fflush(stdout);
    int limit = argc > 1 ? atoi(argv[1]) : 3;
    uint8_t pkt[2048];
    while (limit > 0) {
        int n = read(fd, pkt, sizeof pkt);                     // one read returns one whole IP packet
        if (n < 28 || (pkt[0] >> 4) != 4) continue;
        int ihl = (pkt[0] & 15) * 4; uint8_t *icmp = pkt + ihl;
        char src[16], dst[16]; inet_ntop(AF_INET, pkt + 12, src, 16); inet_ntop(AF_INET, pkt + 16, dst, 16);
        printf("read %d bytes: %s -> %s proto %d", n, src, dst, pkt[9]);
        if (pkt[9] != 1 || icmp[0] != 8) { printf(" (ignored)\n"); continue; }
        uint8_t tmp[4]; memcpy(tmp, pkt + 12, 4); memcpy(pkt + 12, pkt + 16, 4); memcpy(pkt + 16, tmp, 4);   // swap addresses
        icmp[0] = 0; icmp[2] = icmp[3] = 0; uint16_t c = csum(icmp, n - ihl); memcpy(icmp + 2, &c, 2);       // echo reply
        pkt[10] = pkt[11] = 0; c = csum(pkt, ihl); memcpy(pkt + 10, &c, 2);
        if (write(fd, pkt, n) != n) perror("write");          // one write injects one packet into the kernel
        printf(", echo reply written\n"); fflush(stdout); limit--;
    }
    return 0;
}
```

```text
$ ip -d link show tun0 (type)
tun type tun pi off vnet_hdr off
$ ping -c 3 10.99.0.7   (no such host: the route sends it into tun0, and the program replies)
64 bytes from 10.99.0.7: icmp_seq=1 ttl=64 time=... ms
64 bytes from 10.99.0.7: icmp_seq=2 ttl=64 time=... ms
64 bytes from 10.99.0.7: icmp_seq=3 ttl=64 time=... ms
3 packets transmitted, 3 received, 0% packet loss, time 649ms
$ the program's output
opened tun0
read 84 bytes: 10.99.0.1 -> 10.99.0.7 proto 1, echo reply written
read 84 bytes: 10.99.0.1 -> 10.99.0.7 proto 1, echo reply written
read 84 bytes: 10.99.0.1 -> 10.99.0.7 proto 1, echo reply written
```

The kernel routed `10.99.0.0/24` into `tun0` because of the address on it, so pings to `10.99.0.7`, a host that exists nowhere, were read by the program as whole 84-byte IP packets. The program swapped the addresses, turned the echo request into an echo reply, fixed both checksums, and wrote it back. Every packet crossed the user and kernel boundary twice, which is why TUN-based data planes are slower than kernel ones: each packet costs a system call and a copy in each direction (multi-queue TUN and the `vnet_hdr` offload flags reduce the cost).

---

## 6. Other virtual devices

The kernel in this VM lacks these, so they are explained from documentation and practice (from memory, check before quoting):

| Device | What it does | Use it for | Watch out for |
|---|---|---|---|
| **veth** | A pair of linked interfaces | Joining namespaces (containers) | Every packet crosses the stack twice |
| **bridge** | A learning switch | VMs and containers on one L2 segment | Flooding, loops without STP |
| **bond** (and team) | Several NICs as one | Redundancy and more bandwidth | Mode must match the switch |
| **macvlan** | Child interfaces with their own MAC addresses on a parent | Containers directly on the LAN | Host and children cannot talk directly in the default mode; many MACs per port |
| **ipvlan** | Children sharing the parent's MAC (L2 or L3 mode) | Where the switch limits MACs per port | DHCP by MAC does not work per child |
| **VRF** | A device that owns a routing table | Several routing domains on one host | Sockets must bind to the VRF |
| **VLAN** (`type vlan`) | A tagged sub-interface | One VLAN per interface | Many sub-interfaces; use bridge VLAN filtering instead |
| **VXLAN, Geneve, GRE** | Tunnels ([NET 11](11_routing_protocols_and_datacenter_fabrics.md), [NET 25](25_wan_and_service_provider_networking.md)) | Overlays | MTU overhead |
| **ifb** | An intermediate device to shape ingress traffic | Ingress shaping with `tc` | Redirect configuration |

**Bonding modes**, a common question:

| Mode | Behaviour | Needs from the switch |
|---|---|---|
| `active-backup` | One link carries traffic, another takes over on failure | Nothing |
| `802.3ad` (LACP) | All links active, flows hashed across them, negotiated with LACP | LACP on the matching ports (or MLAG across two switches) |
| `balance-xor` | Static hash across links | A static port channel |
| `balance-alb` | Adaptive load balancing, including receive, by ARP manipulation | Nothing, but unusual behaviour on the wire |

A single flow uses one link in hash-based modes, so one TCP connection never exceeds one link's speed. That is the same point as ECMP in [NET 11](11_routing_protocols_and_datacenter_fabrics.md).

---

## 7. VM networking: virtio, vhost and SR-IOV

How a VM's packet reaches the wire, from slowest to fastest (from memory, check before quoting):

1. **Emulated NIC**: the hypervisor emulates a real device (e1000) register by register. Every register access traps. This is slow, kept only for compatibility.
2. **virtio-net**: a paravirtual device. The guest driver and the host share rings of descriptors (virtqueues), and the guest only notifies the host when there is work. The host back end originally ran in the VMM process (QEMU), connected to a TAP device.
3. **vhost-net**: the back end moves into a kernel thread that reads the virtqueues directly and writes to the TAP device, removing the trip through QEMU.
4. **vhost-user**: the back end is a user-space data plane such as OVS-DPDK, sharing the guest's memory; no kernel in the path.
5. **SR-IOV**: the NIC itself presents **virtual functions** (VFs), each a PCIe function with its own queues, passed straight into a VM. The NIC's internal switch forwards between VFs and the wire, and the host's CPU is no longer in the data path. The cost is flexibility: live migration and host-side policy are harder, because the host no longer sees the packets.

| Path | Host CPU per packet | Flexibility (policy, migration) |
|---|---|---|
| virtio + vhost-net + bridge or OVS | Some | High |
| virtio + vhost-user + OVS-DPDK | Less, on dedicated cores | High |
| SR-IOV VF | Close to none | Low unless the NIC switch is programmable |
| SR-IOV with switchdev and OVS offload, or a DPU | Close to none | High |

The last row is where the industry went, and it needs the representor model in section 8.

---

## 8. switchdev, representors, SmartNICs and DPUs

**switchdev**, in the kernel documentation's terms, is a driver model for devices with a switch that forwards packets without the kernel. The driver registers one netdev per switch port; ordinary Linux objects (bridges, bonds, VLANs, routes) are built on those netdevs; and the driver mirrors their state into the hardware. Bridge FDB entries, VLANs, STP states and routes are pushed to the ASIC; MAC addresses the hardware learns are reported back and shown as `offload` in `bridge fdb`; offloaded routes show an `offload` flag in `ip route`. The Linux objects stay the source of truth, so `ip` and `bridge` configure hardware.

A **SmartNIC or DPU** (NVIDIA BlueField, for example) applies the same idea to the switch inside a NIC that serves many VFs. Each port of the embedded switch gets a **representor** netdev in the controlling host (the PF in switchdev mode, or the DPU's own Arm cores):

- a packet sent on a representor is delivered to the function it represents (the VF), and a packet from that VF that matches **no offloaded rule** arrives on the representor, like the far end of a veth pair. Representors are the **slow path**;
- a `tc` flower rule on a representor, or an Open vSwitch flow that the datapath offloads, is programmed into the embedded switch, so matching packets go VF to wire in hardware (the **fast path**);
- bringing a representor up or down controls the VF's carrier.

This is how a cloud runs Open vSwitch policy for every VM without host CPU per packet: OVS (section 9) sees the first packet of each flow through the representors, decides, and installs an offloaded rule; the rest of the flow never reaches software. On a DPU the whole stack runs on the card, so the host does not even hold the policy, a stronger isolation boundary for multi-tenant clouds.

---

## 9. Open vSwitch

Open vSwitch (OVS) is a programmable virtual switch used in hypervisors, Kubernetes networking (OVN-Kubernetes) and DPUs. Its NSDI 2015 paper explains the design, in outline:

- **ovsdb-server** holds the configuration (bridges, ports, interfaces); **ovs-vswitchd** reads it, speaks OpenFlow to controllers, and runs the full **OpenFlow pipeline** of tables in user space.
- The **datapath** (a kernel module, the DPDK user-space datapath, or a hardware offload) does only fast cached lookups. A packet that misses the cache is sent up (an **upcall**) to ovs-vswitchd, which classifies it through the OpenFlow tables and installs a cache entry.
- The first cache was an exact-match **microflow** cache, one entry per connection, which collapsed under traffic with many short flows (port scans, for example). The **megaflow** cache fixed it: each entry matches only the header fields that the OpenFlow lookup actually consulted, with the rest wildcarded, so one entry covers many connections. Its lookup is a tuple space search, one hash lookup per distinct mask.

The lab runs OVS with its user-space (`netdev`) datapath, three namespaces as "VMs" on bridge `br-int`, first as a learning switch (`actions=NORMAL`), then with explicit rules: ARP flooded, IP forwarded by destination, and ICMP from `vm3` to `vm1` dropped:

```text
$ ovs-vsctl show
Bridge br-int
datapath_type: netdev
Port vm2-p
Port br-int
Port vm1-p
Port vm3-p

$ ovs-ofctl dump-flows br-int   (the default: one rule, action NORMAL = behave as a learning switch)
 priority=0 actions=NORMAL
2 packets transmitted, 2 received, 0% packet loss, time 1004ms

$ replace it with explicit OpenFlow rules: ARP anywhere; IP by destination; vm3 may not reach vm1 over ICMP
  vm2 -> vm1: 3 received
  vm3 -> vm1: 0 received
  vm3 -> vm2: 3 received
$ ovs-ofctl dump-flows br-int   (rules with their packet counts)
 n_packets=3, priority=200,icmp,in_port=3,nw_dst=10.5.0.1 actions=drop
 n_packets=4, priority=100,arp actions=FLOOD
 n_packets=3, priority=50,ip,nw_dst=10.5.0.1 actions=output:1
 n_packets=4, priority=50,ip,nw_dst=10.5.0.2 actions=output:2
 n_packets=1, priority=50,ip,nw_dst=10.5.0.3 actions=output:3
 n_packets=0, priority=0 actions=drop

$ ovs-appctl dpctl/show   (datapath port numbers are not the OpenFlow numbers)
port 2: vm1-p
port 3: vm2-p
port 4: vm3-p
  OpenFlow ports: vm1-p=1, vm2-p=2, vm3-p=3

$ ovs-appctl dpctl/dump-flows   (the datapath cache: megaflows, with only the fields the decision used)
in_port(2),eth_type(0x0800),ipv4(dst=10.5.0.2,frag=no), actions:3
in_port(3),eth_type(0x0800),ipv4(dst=10.5.0.1,frag=no), actions:2
in_port(3),eth_type(0x0800),ipv4(dst=10.5.0.3,frag=no), actions:4
in_port(4),eth_type(0x0800),ipv4(dst=10.5.0.1,proto=1,frag=no), actions:drop
in_port(4),eth_type(0x0800),ipv4(dst=10.5.0.2,proto=1,frag=no), actions:3

$ ovs-appctl ofproto/trace br-int in_port=3,icmp,nw_src=10.5.0.3,nw_dst=10.5.0.1
0. icmp,in_port=3,nw_dst=10.5.0.1, priority 200
Megaflow: recirc_id=0,eth,icmp,in_port=3,nw_dst=10.5.0.1,nw_frag=no
Datapath actions: drop
```

Reading it:

- **OpenFlow rules have priorities and counters.** The drop rule matched 3 packets, exactly the 3 pings `vm3` sent to `vm1`. The default `priority=0` drop rule matched nothing.
- **Datapath ports are numbered differently from OpenFlow ports**: `vm1-p` is OpenFlow port 1 and datapath port 2. Read `dpctl/show` before reading datapath flows.
- **Megaflows match only what was consulted.** Traffic from `vm2` (datapath port 3) to `vm1` was cached as "from port 3, IPv4, destination 10.5.0.1", with no protocol, because no rule about `vm2` looked at the protocol. Traffic from `vm3` (port 4) was cached **with** `proto=1`, because the drop rule for `vm3` examined it. One rule changed what the cache had to remember, and that is how rule design affects cache size.
- **`ofproto/trace`** runs a hypothetical packet through the OpenFlow tables and prints the rule that matched, the megaflow it would install and the datapath actions: the first tool to use when a flow does not do what you expect.

**OVN** builds on this: a northbound database describes logical switches, routers, ACLs and load balancers; `ovn-northd` compiles them into logical flows; and an `ovn-controller` on each host turns those into OpenFlow on the local OVS. It is the control plane of OpenStack and OVN-Kubernetes networks (from memory).

---

## 10. Debugging a host's networking

An order that works:

1. **Which namespace?** `ip netns identify <pid>`, or `nsenter -t <pid> -n`. Many "the network is broken" cases are the wrong namespace.
2. **Devices and links**: `ip -d -br link`, `ip -s link` (errors and drops per device), the device type, master and carrier.
3. **Addresses and neighbours**: `ip addr`, `ip neigh` (FAILED or INCOMPLETE entries mean ARP is not answered).
4. **The routing decision**: `ip rule`, then `ip route get <dst> from <src> iif <if> mark <m>`, which answers with the table and next hop.
5. **The firewall and NAT**: `nft list ruleset` with counters, `conntrack -L` (if installed).
6. **The L2 path**: `bridge fdb show`, `bridge vlan show`, `bridge link`.
7. **The virtual switch**: `ovs-vsctl show`, `ovs-ofctl dump-flows`, `ovs-appctl dpctl/dump-flows`, `ofproto/trace`.
8. **Packets**: `tcpdump -ni <if>` at each hop of the path, comparing where a packet is last seen.
9. **Kernel counters**: `nstat -az`, `ethtool -S` on real NICs, drop reasons ([NET 06](06_linux_network_stack.md), [NET 20](20_observability_time_and_troubleshooting_craft.md)).

---

## 11. Common mistakes

- **Polling `ip` output in a daemon** instead of listening to netlink notifications.
- **Not asking for an ACK**, so a failed netlink request goes unnoticed.
- **Ignoring `NLM_F_DUMP_INTR`**, so a dump taken during changes is trusted.
- **Marking packets for policy routing without source NAT**, as the lab showed.
- **Strict reverse-path filtering on a multi-homed host.**
- **Expecting a bond to make one TCP flow faster.**
- **Forgetting that macvlan children cannot reach their parent** in the default mode.
- **Reading OVS datapath flows with OpenFlow port numbers.**
- **Writing OpenFlow rules that match fields they do not need**, which multiplies megaflows.
- **Putting SR-IOV in for speed** and losing host policy and live migration without a plan (switchdev offload or a DPU).

---

## 12. Interview questions

**Q1. How does `ip addr add` reach the kernel?**
It sends an RTM_NEWADDR netlink message on a NETLINK_ROUTE socket with request, ACK and create flags and an IFA_LOCAL attribute; the kernel replies with an NLMSG_ERROR whose code is 0, or an error code.

**Q2. What is an ACK in netlink?**
An NLMSG_ERROR message with error 0. The kernel sends it only if the request carried NLM_F_ACK.

**Q3. How do you get all routes or links?**
A request with NLM_F_DUMP. The reply spans several messages and reads, ends with NLMSG_DONE, and may be marked NLM_F_DUMP_INTR if it was interrupted, in which case retry.

**Q4. How does a daemon learn that a link went down?**
It joins the rtnetlink multicast groups (link, address, route) and reads the notifications.

**Q5. What are netlink attributes?**
Type-length-value records, 4-byte aligned, possibly nested, in any order.

**Q6. Explain policy routing.**
Several routing tables, and ordered rules that choose a table by source, mark, incoming interface and more; `ip rule` lists them, and `ip route get` shows the decision.

**Q7. A host has two uplinks; traffic marked for the second leaves with the first's source address. Why?**
The source was chosen by the original routing decision; the mark only rerouted the packet later. Source NAT on each uplink, or source-based rules with sockets bound to the right address.

**Q8. What does rp_filter do and when does it hurt?**
It drops packets arriving on an interface the host would not use to reach their source. Strict mode breaks asymmetric multi-homing; use loose mode or keep flows symmetric.

**Q9. How does a Linux bridge decide where to send a frame?**
It looks up the destination MAC in its FDB (learned from source MACs per port, aged out after 300 s by default); unknown and broadcast destinations are flooded.

**Q10. What does VLAN filtering add to a bridge?**
Per-port allowed VLANs, a native (pvid) VLAN for untagged frames, and an FDB keyed by MAC and VLAN, so one bridge carries many VLANs.

**Q11. TUN against TAP?**
TUN carries IP packets (VPNs); TAP carries Ethernet frames (VM back ends, L2 VPNs). Each read or write is one packet.

**Q12. Why is a TUN-based VPN slower than a kernel one?**
Each packet crosses the user and kernel boundary with a system call and a copy in each direction.

**Q13. Which bonding mode would you use and why?**
LACP (802.3ad) where the switch supports it, for all links active and negotiated membership; active-backup where it does not. A single flow still uses one link.

**Q14. macvlan or ipvlan?**
macvlan gives each child its own MAC (simple, but many MACs on the port); ipvlan shares the parent's MAC (for switches that limit MACs), at the cost of DHCP by MAC.

**Q15. How does a VM's packet reach the wire with virtio and vhost-net?**
The guest posts descriptors on shared virtqueues; a vhost kernel thread takes them and writes to a TAP device, which a bridge or OVS forwards to the NIC.

**Q16. What does SR-IOV give and take away?**
Direct NIC queues per VM through virtual functions with near-zero host CPU; it takes away host-side policy and simple live migration unless the NIC switch is programmable.

**Q17. What is a representor?**
A host netdev for one port of a NIC's embedded switch; unmatched traffic from the VF arrives on it (slow path), and tc or OVS rules on it are offloaded to the hardware (fast path).

**Q18. What is switchdev?**
A driver model where each switch port is a netdev and the bridge, VLAN, STP and route state built on them is mirrored to the ASIC; hardware-learned entries show as offloaded.

**Q19. Why is the first packet of a flow slower in OVS?**
It misses the datapath cache and is sent up to ovs-vswitchd, which classifies it through the OpenFlow tables and installs a megaflow; later packets hit the cache.

**Q20. What is a megaflow, and why does rule design affect it?**
A cache entry that matches only the fields the OpenFlow lookup consulted. A rule that examines more fields forces more specific entries, as the lab's `proto=1` showed.

---

## 13. Scenarios and design questions

**S1. "Write a daemon that keeps a routing table in sync with link state."**
*Where to practise:* extend `nlrt.c` to add and remove a route when a link goes down and up.
*Approach:* a notification socket and a request socket, a full dump at start-up with retry on interruption, ACKs on every change, idempotent handling of events.

**S2. "A server with two ISPs: replies to clients on ISP 2 go out through ISP 1."**
*Where to practise:* the policy routing lab.
*Approach:* `ip route get` for the reply, source-based rules per uplink, connection marks to keep replies on the uplink of the request, source NAT, rp_filter.

**S3. "Containers on one host cannot reach each other after a network plugin change."**
*Where to practise:* the bridge lab, with a port removed from the bridge.
*Approach:* namespaces, veth ends and masters, the bridge FDB, the firewall (bridge netfilter), MTU.

**S4. "Design the data path for VMs on a cloud host with per-tenant security policy at 100 Gb/s."**
*Where to practise:* section 7 and 8 tables, and the OVS lab.
*Approach:* virtio with OVS-DPDK, or SR-IOV with switchdev offload of OVS flows, or a DPU; the slow path through representors; first-packet latency; flow table size; live migration.

**S5. "OVS CPU usage jumped after a new ACL was added."**
*Where to practise:* the OVS lab, adding a rule that matches on ports and watching `dpctl/dump-flows`.
*Approach:* megaflow count and masks, upcall rate, which fields the new rule consults, rewriting it to consult fewer fields.

**S6. "An access point's Linux image needs one SSID per VLAN and per-client isolation."**
*Where to practise:* the bridge lab, and the VLAN filtering description.
*Approach:* bridge VLAN filtering with the wireless interfaces as ports, a trunk uplink, isolation flags or per-station rules, multicast snooping.

**S7. "Bonded uplinks give only 10 Gb/s per transfer on a 2 x 10 Gb/s bond."**
*Where to practise:* the bonding table.
*Approach:* per-flow hashing, the hash policy, more flows or a faster link, and switch-side configuration.

---

## 14. Strong answers (outlines)

**S1.** (1) Two sockets; (2) dump at start, retry on interruption; (3) subscribe; (4) ACK every change; (5) idempotent events.
**S2.** (1) Trace the reply's decision; (2) per-uplink rules; (3) connection marks; (4) SNAT; (5) rp_filter.
**S3.** (1) Namespace; (2) veth and master; (3) FDB; (4) firewall; (5) MTU.
**S4.** (1) Options and their costs; (2) offload with representors; (3) first packet; (4) tables; (5) migration.
**S5.** (1) Megaflows and masks; (2) upcalls; (3) consulted fields; (4) rewrite.
**S6.** (1) VLAN-aware bridge; (2) trunk; (3) isolation; (4) multicast.
**S7.** (1) Per-flow hash; (2) policy; (3) flows or speed; (4) switch side.

---

## 15. Cheat sheet, sources and caveats

| Topic | Say this |
|---|---|
| Namespace | Holds devices, routes, rules, firewall and sockets; veth joins two |
| Netlink | Header, REQUEST/ACK/DUMP/CREATE/EXCL, ACK = error 0, dumps end with DONE, TLV attributes, multicast notifications |
| Policy routing | Tables plus ordered rules; `ip route get`; marks need SNAT |
| Bridge | FDB learn, flood unknown, age 300 s; VLAN filtering for many VLANs |
| TUN / TAP | IP packets / Ethernet frames to user space |
| Bond | LACP or active-backup; one flow, one link |
| VM I/O | Emulated, virtio, vhost-net, vhost-user, SR-IOV |
| switchdev | Port netdevs, state mirrored to the ASIC |
| Representor | Slow path and offload handle for a VF |
| OVS | ovsdb, vswitchd, datapath cache, upcalls, megaflows |

**Run fresh in this VM** (Linux 6.18 with bridge, veth, TUN and IFB; gcc 13; iproute2; nftables; tcpdump and tshark; Open vSwitch 3.3.9 with the user-space datapath; Python 3): the rtnetlink client (dump, ACK and EEXIST, notifications); the two-uplink policy routing host with source and mark rules, the source address trap and its fix; the bridge learning and flooding test; the TUN echo responder; Open vSwitch with NORMAL and with explicit OpenFlow rules, rule counters, datapath port numbering, megaflows and a trace. The output shown is from one clean run of all five parts.

**Fetched and read** (check the pages before quoting): the kernel's netlink introduction (header, flags, ACKs, dumps and interruption, attributes, extended ACK, notifications, buffer sizes); the kernel's switchdev documentation (port netdevs, FDB, VLAN, STP and route offload, the bridge as source of truth); the kernel's representor documentation (switchdev function, representor types, slow path, tc offload, link control, SR-IOV and SmartNICs); search results for the Open vSwitch NSDI 2015 paper and slides and Intel's OVS-DPDK classifier article (microflow and megaflow caches, tuple space search, exact match cache), read in summary only.

**From memory** (check before quoting): VRF device details; bridge VLAN filtering commands and behaviour; bonding modes; macvlan and ipvlan modes; virtio, vhost-net, vhost-user and SR-IOV details; OVN's components; rp_filter modes.

**Not run, and why:** this kernel has no bonding, macvlan, ipvlan, VRF, VLAN sub-interface or tunnel devices, no bridge VLAN filtering, and no Open vSwitch kernel module, and the VM has no NIC with SR-IOV, switchdev or a DPU. Those parts are explained, not run, and Open vSwitch ran with its user-space `netdev` datapath. No performance numbers are given, because none of these paths would represent a real host's data plane.

Earlier and later: [NET 06](06_linux_network_stack.md), [NET 07](07_zero_copy_networking.md), [NET 17](17_cloud_sdn_automation_and_labs.md), [NET 21](21_container_and_kubernetes_networking.md) and [NET 27](27_vpns_ipsec_wireguard_and_zero_trust.md); the [networking plan](00_plan.md) lists what comes next.
