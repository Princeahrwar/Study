# NET 25: WAN and service provider networking: VRF, tunnels, MPLS, L3VPN, segment routing, IS-IS, PIM and RPKI

*Part of the [networking plan](00_plan.md) · You need: [NET 02](02_ip_routing_and_layer3.md) (IP and routing), [NET 11](11_routing_protocols_and_datacenter_fabrics.md) (BGP, OSPF, ECMP) and [NET 06](06_linux_network_stack.md) (where these features live in Linux)*

Every large company has a WAN, and every cloud and carrier is built on one. Interviewers at network-equipment and cloud companies ask about it to see whether you know how a packet crosses a provider network that is not the Internet's default: "what is a VRF", "how does an L3VPN keep two customers' overlapping addresses apart", "what does the label stack look like on each hop", "why segment routing". A weak answer recites expansions: "MPLS is label switching, VPN is a virtual private network". A strong answer says **what state each router holds and what each hop does to the packet**: the edge router (PE) holds one routing table per customer and pushes two labels; the core router (P) holds no customer state and only swaps the top label; the egress PE pops the inner label to pick the customer table. The strong answer then adds the failure behaviour: which protocol notices a link loss, which label goes stale, and what a route leak or a hijack does.

This tutorial builds that picture in the order a packet meets it: virtual routing tables (VRF), tunnels (GRE, IP-in-IP) and the MTU cost of every encapsulation, MPLS and LDP, L3VPN with BGP, IS-IS as the core protocol, segment routing, multicast with PIM, SD-WAN and LISP in outline, and Internet-scale safety with RPKI and route leaks. A four-router lab of real FRR daemons produces the IS-IS, LDP, BGP VPN, PIM and segment-routing output. The Linux kernel in the VM has no MPLS, VRF or GRE support, so the label forwarding itself is modelled in a small program and **labelled as a model**, and the VPN route in the lab was injected by a minimal BGP speaker. Section 16 says exactly what was run, fetched, from memory and not run.

**By the end you can:**

- explain what a VRF is, why overlapping customer prefixes need one, and what the RD and RT each do (they do different jobs);
- compute the overhead of GRE, IP-in-IP, MPLS and VXLAN and turn it into an inner MTU and a TCP MSS;
- describe an MPLS label (20-bit label, 3-bit traffic class, bottom-of-stack bit, 8-bit TTL) and the push, swap and pop operations, including penultimate hop popping;
- explain LDP: sessions, label bindings and why the labels have only local meaning;
- walk an L3VPN packet from a customer site to another with the label stack at every hop, and say which routers hold VRFs;
- run the IS-IS knobs an operator uses (metric, overload bit) and explain why IS-IS suits an MPLS or SR core;
- explain segment routing: node SID, adjacency SID, SRGB, and how a stack of SIDs steers traffic without per-flow state in the core;
- describe PIM sparse mode: the RP, the (*,G) and (S,G) state, Register and Register-Stop;
- place SD-WAN and LISP in one paragraph each;
- apply RFC 6811 origin validation (valid, invalid, not-found, maxLength, AS 0) and classify a route leak with the valley-free rule.

---

## 1. The picture to hold

A provider network has two kinds of router. **Provider edge (PE)** routers face customers; **provider (P)** routers sit in the core and only move traffic between PEs. Customer routers (CE) are outside the provider.

```mermaid
flowchart LR
  CE1[CE site A] --- PE1[PE r1: VRF RED]
  PE1 --- P2[P r2]
  PE1 --- P3[P r3]
  P2 --- PE4[PE r4: VRF RED]
  P3 --- PE4
  P2 --- P3
  PE4 --- CE4[CE site B]
```

The lab in this tutorial is exactly this shape: `r1` and `r4` are PEs, `r2` and `r3` are P routers, links have IS-IS metric 10, loopbacks are `192.168.0.N/32`. The route from `r1` to `r4` is metric 30 over two equal paths (via `r2` and via `r3`), which becomes the ECMP example in section 7.

Three layers of state keep everything apart:

| Layer | Who holds it | What it is |
|---|---|---|
| Underlay | Every router | IS-IS (or OSPF) routes to the loopbacks, plus transport labels (LDP or SR) |
| Customer routes | PEs only | A VRF per customer, with BGP carrying the routes between PEs |
| Packet | The packet itself | A label stack: outer = how to cross the core, inner = which customer table at the far end |

The core does not need to know any customer prefix. That is the whole point of the design, and the reason a provider can carry thousands of customers who all use `10.0.0.0/8`.

---

## 2. VRF: one router, many routing tables

A **VRF** (virtual routing and forwarding instance) is a separate routing table, and a set of interfaces bound to it, inside one router. A packet that arrives on an interface in VRF RED is looked up only in RED's table. Two VRFs can contain `10.1.1.0/24` and never collide.

What a VRF is **not**: it is not a VM, a container or a separate process. It is a table selector plus its own routes and often its own routing protocol instance. On Linux the same idea is a *VRF device* (a master device that owns a table) or, more heavily, a network namespace; Linux VRFs use policy-routing rules to pick the table by incoming interface. The lab VM's kernel has no VRF device support, so the VRF part of the VPN was not exercised here and a VRF-less lab shortcut was used (section 5).

What a VRF needs to be useful across a provider network is a way to **export** its routes to other PEs and **import** routes from them without mixing customers. That is the job of two BGP attributes (section 5).

---

## 3. Tunnels and the cost of every encapsulation

When there is no MPLS in the path, a provider or a company can carry customer traffic across an IP network by wrapping it in another IP packet. Two common wrappers:

- **IP-in-IP** (protocol 4): a new 20-byte IPv4 header in front of the original packet. No other state, no keys, no checksums.
- **GRE** (protocol 47): a 4-byte GRE header after the new IP header, so 24 bytes in total, plus 4 more if a key is present. GRE can carry any network protocol, which is why it carries IPv6 and multicast and is the usual base for a routing-protocol-capable tunnel.

MPLS and VXLAN are the other wrappers you meet. Their costs matter, because every one eats part of the link MTU. Here is the arithmetic, checked against real packets built with `scapy`:

```python
# overhead_mtu.py: encapsulation overhead and the MTU/MSS arithmetic, checked against scapy-built packets
from scapy.all import IP, GRE, UDP, TCP, Ether, Raw, raw
from scapy.contrib.mpls import MPLS
from scapy.layers.vxlan import VXLAN

OVERHEAD = {"GRE (no key)": 24, "GRE (with key)": 28, "IP-in-IP": 20, "MPLS, 1 label": 4, "MPLS, 2 labels (L3VPN)": 8,
            "MPLS, 3 labels": 12, "VXLAN over IPv4": 50}

def inner_mtu(link_mtu, name): return link_mtu - OVERHEAD[name]
def mss(mtu): return mtu - 40                       # IPv4 + TCP headers, no options

def measured(name):
    """Build a real packet carrying a 100-byte inner IP packet and return how many bytes the encapsulation added."""
    inner = IP(src="10.1.1.1", dst="10.4.4.4") / UDP(sport=1, dport=2) / Raw(b"x" * 72)       # 20+8+72 = 100 bytes
    base = len(raw(inner)); outer = IP(src="192.168.0.1", dst="192.168.0.4")
    if name == "GRE (no key)": p = outer / GRE() / inner
    elif name == "GRE (with key)": p = outer / GRE(key_present=1, key=7) / inner
    elif name == "IP-in-IP": p = IP(src="192.168.0.1", dst="192.168.0.4", proto=4) / inner
    elif name.startswith("MPLS"):
        n = int(name.split(",")[1].split()[0]); p = Ether() / MPLS(label=100, s=0 if n > 1 else 1)
        for i in range(1, n): p = p / MPLS(label=100 + i, s=1 if i == n - 1 else 0)
        return len(raw(p / inner)) - len(raw(Ether())) - base
    elif name.startswith("VXLAN"): p = Ether() / outer / UDP(sport=5000, dport=4789) / VXLAN(vni=10) / Ether() / inner; return len(raw(p)) - len(raw(Ether())) - base
    return len(raw(p)) - base

if __name__ == "__main__":
    print("%-24s %9s %9s  %s" % ("encapsulation", "formula", "measured", "inner MTU / MSS on a 1500 link"))
    for n in OVERHEAD:
        m = measured(n); print("%-24s %9d %9d  %d / %d%s" % (n, OVERHEAD[n], m, inner_mtu(1500, n), mss(inner_mtu(1500, n)), "" if m == OVERHEAD[n] else "  MISMATCH"))
    print("link MTU needed to carry a 1500-byte inner packet:")
    for n in ("GRE (no key)", "MPLS, 2 labels (L3VPN)", "VXLAN over IPv4"): print("  %-24s %d" % (n, 1500 + OVERHEAD[n]))
    print("stacked: GRE tunnel carried over an MPLS core with 2 labels: %d bytes" % (OVERHEAD["GRE (no key)"] + OVERHEAD["MPLS, 2 labels (L3VPN)"]))
```

```text
encapsulation              formula  measured  inner MTU / MSS on a 1500 link
GRE (no key)                    24        24  1476 / 1436
GRE (with key)                  28        28  1472 / 1432
IP-in-IP                        20        20  1480 / 1440
MPLS, 1 label                    4         4  1496 / 1456
MPLS, 2 labels (L3VPN)           8         8  1492 / 1452
MPLS, 3 labels                  12        12  1488 / 1448
VXLAN over IPv4                 50        50  1450 / 1410
link MTU needed to carry a 1500-byte inner packet:
  GRE (no key)             1524
  MPLS, 2 labels (L3VPN)   1508
  VXLAN over IPv4          1550
stacked: GRE tunnel carried over an MPLS core with 2 labels: 32 bytes
```

Read the table the way an interviewer wants: a 1500-byte link with a GRE tunnel gives an inner MTU of 1476 and a TCP MSS of 1436 (inner MTU minus 40 for IPv4 and TCP headers). VXLAN over IPv4 costs 50 bytes, which is why data-centre fabrics run jumbo frames underneath. An L3VPN with two labels costs only 8 bytes, which is why a link MTU of 1508 is enough to carry a customer's 1500-byte packets.

What goes wrong in production: the tunnel interface advertises 1500, a full-size packet gets the "do not fragment" bit set by TCP, the tunnel cannot send it, and the ICMP "fragmentation needed" message that would fix it is filtered somewhere. The symptom is **small packets work, large ones hang**, a path-MTU black hole. The fixes are to set the tunnel MTU explicitly, clamp the TCP MSS at the tunnel edge, and let ICMP type 3 code 4 through.

---

## 4. MPLS and LDP

**MPLS** forwards on a short **label** instead of looking up an IP address at every hop. The label sits between the layer-2 header and the IP header, in a 32-bit **label stack entry**:

| Bits | Field | Meaning |
|---|---|---|
| 20 | Label | The forwarding identifier at this hop |
| 3 | TC | Traffic class (formerly EXP), used for QoS |
| 1 | S | Bottom of stack: 1 on the last entry |
| 8 | TTL | Copied from or to the IP TTL |

A router does one of three things to a labelled packet: **push** a label (ingress), **swap** the top label for another (core), or **pop** it (egress or the hop before it). The label has only **local meaning**: router `r2` says "label 20 means the route to `192.168.0.4/32`", and `r1` is told that and uses 20 when sending to `r2`, but `r3` may use 20 for the same prefix and `r1` uses 21 for it itself. Labels are not global.

**LDP** (RFC 5036) is the protocol that spreads the bindings. Neighbours discover each other with hellos, open a TCP session between loopbacks, and then each router advertises "for prefix P I will accept label L". The labels follow the IP routes IS-IS already computed, which is why LDP is often called "following the IGP". Here is the lab's LDP after the network converged:

```text
$ show mpls ldp neighbor   (r2)
AF ID State Remote
ipv4 192.168.0.1 OPERATIONAL 192.168.0.1
ipv4 192.168.0.3 OPERATIONAL 192.168.0.3
ipv4 192.168.0.4 OPERATIONAL 192.168.0.4

$ show mpls ldp binding 192.168.0.4/32   (r1)
AF   Destination          Nexthop         Local Label Remote Label  In Use
ipv4 192.168.0.4/32       192.168.0.2     21          20               yes
ipv4 192.168.0.4/32       192.168.0.3     21          20               yes

$ show mpls ldp binding 192.168.0.4/32   (r2)
AF   Destination          Nexthop         Local Label Remote Label  In Use
ipv4 192.168.0.4/32       192.168.0.1     20          21                no
ipv4 192.168.0.4/32       192.168.0.3     20          20                no
ipv4 192.168.0.4/32       192.168.0.4     20          imp-null         yes

$ show mpls ldp binding 192.168.0.4/32   (r3)
AF   Destination          Nexthop         Local Label Remote Label  In Use
ipv4 192.168.0.4/32       192.168.0.1     20          21                no
ipv4 192.168.0.4/32       192.168.0.2     20          20                no
ipv4 192.168.0.4/32       192.168.0.4     20          imp-null         yes

$ show mpls ldp binding 192.168.0.4/32   (r4)
AF   Destination          Nexthop         Local Label Remote Label  In Use
ipv4 192.168.0.4/32       192.168.0.2     imp-null    20                no
ipv4 192.168.0.4/32       192.168.0.3     imp-null    20                no
```

Read it as a table. On `r1`, the binding for `192.168.0.4/32` has local label 21 (what `r1` tells others to use for it) and remote label 20 (what `r2` and `r3` told `r1` to use). Both neighbours are "in use", which is the label-level ECMP. On `r2`, the next hop `192.168.0.4` advertised **imp-null** (implicit null), and that is **penultimate hop popping**: the last core router pops the transport label so that `r4` does not have to do a label lookup and then an IP lookup, only the IP or inner-label lookup. `r4`'s own local label for itself is imp-null for the same reason.

LDP is simple, but it needs its own session state per neighbour and cannot do traffic engineering. Those two gaps are what segment routing (section 8) removes.

---

## 5. L3VPN: customer routes across the core

An **L3VPN** (RFC 4364) carries each customer's routes between PEs with **MP-BGP** and each customer's packets with **two labels**. Two attributes make it work, and they are often confused:

- **Route distinguisher (RD)**: 8 bytes prepended to a customer prefix so that identical prefixes from different customers are different BGP routes. A VPN-IPv4 address is 12 bytes: 8 of RD, 4 of IPv4. The RD only makes a route unique; it says nothing about who may see it.
- **Route target (RT)**: a BGP extended community that says which VRFs may import the route. A PE exports a route with RT `65000:1`, and any VRF that imports `65000:1` installs it. The RT is the policy that builds the VPN topology (full mesh, hub and spoke, shared services).

The PE also advertises a **VPN label** with the route: the label the packet must carry so that the egress PE knows which VRF to look in.

In the lab, `r1` and `r4` run real `bgpd` with an iBGP session between their loopbacks and `address-family ipv4 vpn`. The VRF itself could not be built (no kernel VRF support), so the route from `r4` was **injected** by a small BGP speaker I wrote that sends the exact UPDATE a PE would send; the real `bgpd` on `r1` received it and accepted it as valid and best. The result on `r1`:

```text
$ show bgp ipv4 vpn summary   (r1)
Neighbor V AS state/pfx: State/PfxRcd
192.168.0.4 4 65000 state/pfx: 2

$ show bgp ipv4 vpn   (r1, routes from the PE)
Route Distinguisher: 65000:4
*>i172.16.4.0/24    192.168.0.4                   100      0 i
    UN=192.168.0.4 EC{65000:1} label=1004 type=bgp, subtype=0
*>i172.16.44.0/24   192.168.0.4                   100      0 i
    UN=192.168.0.4 EC{65000:1} label=1005 type=bgp, subtype=0

Displayed  3 routes and 3 total paths

$ show bgp ipv4 vpn rd 65000:4 172.16.4.0/24   (r1)
BGP routing table entry for 65000:4:172.16.4.0/24, version 1
not allocated
Paths: (1 available, best #1)
  Not advertised to any peer
  Local
    192.168.0.4 from 192.168.0.4 (192.168.0.4)
      Origin IGP, localpref 100, valid, internal, best (First path received)
      Extended Community: RT:65000:1
      Remote label: 1004

$ tshark: the UPDATE as it was on the wire
Type: UPDATE Message (2)
Origin: IGP (0)
Local preference: 100
Route Target: 65000:1 [Transitive 2-Octet AS-Specific]
Subtype (AS2): Route Target (0x02)
Subsequent address family identifier (SAFI): Labeled VPN Unicast (128)
Next hop:  RD=0:0 IPv4=192.168.0.4
Prefix Length: 112
Label Stack: 1004 (bottom)
Route Distinguisher: 65000:4
MP Reach NLRI IPv4 prefix: 172.16.4.0
```

The first VPN route is `172.16.4.0/24` with RD `65000:4`, RT `65000:1` and VPN label 1004, and the BGP next hop is the loopback `192.168.0.4`, which IS-IS and LDP can reach. The summary counts three routes: the two shown from the injected PE plus `r1`'s own locally originated `172.16.1.0/24` in RD `65000:1`, which the lab output was filtered to leave out. The `tshark` part of the output is the UPDATE as it was on the wire.

The fields line up with the theory: SAFI 128 (labelled VPN unicast), a next hop that is an 8-byte zero RD followed by the IPv4 address, a prefix length of 112 bits (24 bits of label, 64 of RD, 24 of prefix), the label stack with the bottom bit marked, and the RT as an extended community.

The details to remember for an interview:

- Only PEs hold VRFs and VPN routes. P routers carry only the loopbacks and the transport labels.
- The BGP session between PEs is iBGP, usually via a route reflector so that PEs do not need a full mesh.
- A route is installed in a VRF only if the RT matches an import RT. A wrong RT is the commonest "the route is in BGP but not in the VRF" cause.
- If the PE cannot resolve the BGP next hop through the transport, the route is not usable (the "recursive next hop" check).

---

## 6. The label stack, hop by hop

Now put sections 4 and 5 together. This is the walk the interviewer wants on a whiteboard. The labels are the ones from the lab (`r2` advertised 20 to `r1`; the VPN label was 1004):

```python
# stack_snip.py: the label operations on one L3VPN packet, hop by hop (labels from the lab run in section 6)
VPN, LDP = {"r4": 1004}, {"r1": 21, "r2": 20, "r3": 20, "r4": "implicit-null"}
path = ["r1", "r2", "r4"]                      # r1 = ingress PE, r2 = P router, r4 = egress PE
stack = [VPN["r4"]]                             # the VPN label was learned in BGP and goes on first (bottom of stack)
print("r1 (ingress PE): IP packet in VRF RED; push VPN %d, then push LDP label %d (what r2 advertised for r4)" % (stack[0], LDP["r2"]))
stack.insert(0, LDP["r2"])
print("r2 (P router)  : sees stack %s; top label is its own; next hop r4 advertised implicit-null, so pop (penultimate hop popping)" % stack)
stack.pop(0)
print("r4 (egress PE) : sees stack %s; label %d selects VRF RED; pop and do an IP lookup in RED" % (stack, stack[0]))
```

```text
r1 (ingress PE): IP packet in VRF RED; push VPN 1004, then push LDP label 20 (what r2 advertised for r4)
r2 (P router)  : sees stack [20, 1004]; top label is its own; next hop r4 advertised implicit-null, so pop (penultimate hop popping)
r4 (egress PE) : sees stack [1004]; label 1004 selects VRF RED; pop and do an IP lookup in RED
```

```mermaid
sequenceDiagram
  participant CE as CE site A
  participant R1 as PE r1
  participant R2 as P r2
  participant R4 as PE r4
  CE->>R1: IP packet
  Note over R1: lookup in VRF RED, push 1004, push 20
  R1->>R2: [20, 1004] IP
  Note over R2: swap or pop: next hop gave implicit-null, so pop 20
  R2->>R4: [1004] IP
  Note over R4: label 1004 picks VRF RED, pop, IP lookup
  R4->>CE: IP packet
```

The kernel in the VM cannot forward labelled packets, so the label paths for the whole topology come from a model that takes the IS-IS topology and the lab's labels and prints what each link would carry. It also reproduces the failure behaviour from section 7:

```text
plain LDP, r1 to r4 (label stack on each link):
  r1 --[20]--> r2 --IP--> r4
  r1 --[20]--> r3 --IP--> r4
L3VPN, VPN label 1004 at the bottom:
  r1 --[20, 1004]--> r2 --[1004]--> r4
  r1 --[20, 1004]--> r3 --[1004]--> r4
cost r1->r2 raised to 100:
  r1 --[20]--> r3 --IP--> r4
r3 overloaded:
  r1 --[20]--> r2 --IP--> r4
segment routing: node SID of r4 = 16000 + 4 = 16004
  stack [16004]
    r1 --[16004]--> r2 --IP--> r4
    r1 --[16004]--> r3 --IP--> r4
  stack [16003, 16004]
    r1 --[16004]--> r3 --IP--> r4
  stack [16002, 16003, 16004]
    r1 --[16003, 16004]--> r2 --[16004]--> r3 --IP--> r4
```

The model's L3VPN lines match the lab: stack `[20, 1004]` on the first link, `[1004]` on the last. These lines are the model's, not a capture from a data plane, and section 16 says so.

---

## 7. IS-IS in the core

IS-IS is a link-state protocol like OSPF, but it runs directly over layer 2 (not IP), floods **LSPs** (link-state PDUs) and carries its data as **TLVs**, so adding a new feature, such as segment routing, is just another TLV. Those properties make it popular in provider cores. Key terms:

- **Levels**: L1 within an area, L2 between areas. The lab is level-2 only.
- **Wide metrics**: 24-bit link metrics instead of 6-bit. Always enable them in a modern network.
- **Point-to-point mode** on links: no designated router election, faster adjacency.
- **Overload bit**: a router sets it in its LSP to say "do not send transit traffic through me". It is the standard way to drain a router before maintenance.

The lab's neighbours, `r1`'s own LSP, and the routes to the far side:

```text
$ show isis neighbor   (r1)
Area CORE:
  System Id           Interface   L  State        Holdtime SNPA
 r2                  e12         2  Up            3        2020.2020.2020
 r3                  e13         2  Up            3        2020.2020.2020

$ show isis database detail r1.00-00   (r1)
r1.00-00             *    112   0x00000004  0xa141    1154    0/0/0
  Protocols Supported: IPv4
  Area Address: 49.0001
  Hostname: r1
  TE Router ID: 192.168.0.1
  Router Capability: 192.168.0.1 , D:0, S:0
  Extended Reachability: 0000.0000.0002.00 (Metric: 10)
  Extended Reachability: 0000.0000.0003.00 (Metric: 10)
  IPv4 Interface Address: 192.168.0.1
  Extended IP Reachability: 10.0.12.0/30 (Metric: 10)
  Extended IP Reachability: 10.0.13.0/30 (Metric: 10)
  Extended IP Reachability: 192.168.0.1/32 (Metric: 10)

$ show ip route isis   (r1, routes to the far side)
I>* 10.0.24.0/30 [115/20] via 10.0.12.2, e12, weight 1
I>* 10.0.34.0/30 [115/20] via 10.0.13.2, e13, weight 1
I>* 192.168.0.2/32 [115/20] via 10.0.12.2, e12, weight 1
--
I>* 192.168.0.4/32 [115/30] via 10.0.12.2, e12, weight 1
  *                         via 10.0.13.2, e13, weight 1

--- raise the cost of r1 -> r2 to 100
I>* 192.168.0.4/32 [115/30] via 10.0.13.2, e13, weight 1

--- restore it, then set the overload bit on r3
$ show isis database   (r1)
LSP ID                  PduLen  SeqNumber   Chksum  Holdtime  ATT/P/OL
r3.00-00                  132   0x00000005  0x4a08    1157    0/0/1
I>* 192.168.0.3/32 [115/20] via 10.0.13.2, e13, weight 1
I>* 192.168.0.4/32 [115/30] via 10.0.12.2, e12, weight 1
```

`r1`'s LSP says exactly what the protocol floods: the neighbours with their metrics, the loopback and the connected prefixes. The route to `192.168.0.4/32` has metric 30 and **two next hops**, via `e12` and via `e13`, which is ECMP across the two equal paths. After raising the cost of `r1`-to-`r2` to 100 only the path via `r3` stays. After setting the overload bit on `r3` (the `ATT/P/OL` column shows `0/0/1`), `r1` still reaches `r3`'s own loopback at metric 20 (the bit stops *transit*, not reachability) but sends traffic for `192.168.0.4/32` only through `r2`. The last three lines of the output above show that result: the overloaded LSP with `0/0/1`, the route to `r3`'s loopback and the single next hop for `r4`.

IS-IS convergence is the sum of detection (hello timers or BFD), flooding the new LSP, running SPF and installing routes. In the lab the hello was 1 second and the LSP generation and SPF intervals were 1 second, which is far faster than defaults; in a production core, BFD detects failure in tens of milliseconds and fast reroute covers the gap.

---

## 8. Segment routing

**Segment routing** (RFC 8402) removes LDP: the IGP itself distributes the labels, and a packet is steered by a **list of segments** that the ingress router writes onto it. No per-flow or per-path state is needed in the core.

- **Prefix SID** (node SID): a global index. The label is the router's **SRGB** base plus the index. With SRGB 16000-23999 and index 4, the node SID of `r4` is 16004 on every router.
- **Adjacency SID**: a local label for one link, taken from the **SRLB** (15000-15999 in the lab). Using one forces the packet over exactly that link.
- **SRGB** must be the same range on all routers for the global labels to match, and that is the usual operational rule.

The lab's `r4` advertises the SRGB, SRLB, two adjacency SIDs and the prefix SID in its LSP, and `r1` turns them into routes:

```text
$ show isis database detail r4.00-00   (seen from r1: what r4 advertises)
Segment Routing: I:1 V:1, Global Block Base: 16000 Range: 8000
SR Local Block Base: 15000 Range: 1000
SR Algorithm:
Adjacency-SID: 15000, Weight: 0, Flags: F:0 B:0, V:1, L:1, S:0, P:0
Adjacency-SID: 15001, Weight: 0, Flags: F:0 B:0, V:1, L:1, S:0, P:0
Extended IP Reachability: 192.168.0.4/32 (Metric: 10)
SR Prefix-SID Index: 4, Algorithm: 0, Flags: NODE PHP
```

```text

$ show isis route   (r1)
 Prefix          Metric  Interface  Nexthop    Label(s)
 192.168.0.1/32  0       -          -          -
 192.168.0.2/32  20      e12        10.0.12.2  implicit-null
 192.168.0.3/32  20      e13        10.0.13.2  implicit-null
 192.168.0.4/32  30      e12        10.0.12.2  16004

$ show isis segment-routing node   (r1)
Area CORE:
 IS-IS L1 SR-Nodes:

 IS-IS L2 SR-Nodes:

 System ID       SRGB           SRLB           Algorithm  MSD
 --------------------------------------------------------------
 0000.0000.0001  16000 - 23999  15000 - 15999  SPF        0
 0000.0000.0002  16000 - 23999  15000 - 15999  SPF        0
 0000.0000.0003  16000 - 23999  15000 - 15999  SPF        0
 0000.0000.0004  16000 - 23999  15000 - 15999  SPF        0
```

For `192.168.0.4/32` the label is 16004 (16000 + 4), and for the adjacent routers `r2` and `r3` the label is `implicit-null`, which is penultimate hop popping again. The second ECMP next hop for `192.168.0.4/32` is not shown because the lab output was filtered to prefix rows. The model of the same topology shows how segment lists steer:

- stack `[16004]`: follow the IGP, both equal paths;
- stack `[16003, 16004]`: go to `r3` first and then to `r4`, which forces the `r3` path;
- stack `[16002, 16003, 16004]`: `r2`, then `r3`, then `r4`, a path the IGP would never choose.

That is segment routing's selling point: **traffic engineering with a header, not with state in the core**. Costs to mention: the stack grows with the path (the maximum stack depth a router can push is a real hardware limit), and it needs a controller or a PCE if the paths are computed centrally. SRv6 puts the segments in an IPv6 header instead; it was not run (the VM has no IPv6).

Order matters in this lab: segment routing was enabled **last**, because FRR's `zebra` could not program label routes without kernel MPLS and then dropped the IP ECMP routes it had installed. This is the lab's limit, not a feature of the protocol.

---

## 9. Multicast with PIM sparse mode

Multicast sends one stream to many receivers by copying it in the network. **PIM sparse mode** (RFC 7761) builds a tree on demand:

1. **Receivers** signal interest with IGMP on their LAN; the last-hop router sends a **(\*,G) Join** toward the **rendezvous point (RP)**, building a shared tree.
2. **A source** starts sending; its first-hop router encapsulates the packets in unicast **Register** messages to the RP.
3. The RP joins toward the source with an **(S,G) Join**, native traffic arrives, and the RP sends **Register-Stop** so the source's router stops encapsulating.
4. Receivers may then switch to the shortest-path tree with their own (S,G) Join.

In the lab `r2` is the RP for `224.0.0.0/4`, a source `10.1.1.10` sits behind `r1` and a receiver joined `239.1.1.1` behind `r4`. The state on each router, and the PIM messages seen at the RP:

```text
$ show ip pim rp-info   (r4)
RP address group/prefix-list OIF I am RP
192.168.0.2 224.0.0.0/4 e42 no Static ASM


--- a receiver joins 239.1.1.1 behind r4; no source yet
$ show ip mroute   (r4)
 Source  Group      Flags  Proto  Input  Output  TTL  Uptime
 *       239.1.1.1  SC     IGMP   e42    pimreg  1    00:00:04
                           IGMP          hr4     1

$ show ip mroute   (r2, the RP)
 Source  Group      Flags  Proto  Input  Output  TTL  Uptime
 *       239.1.1.1  S      PIM    lo     e24     1    00:00:04


--- a source starts behind r1
$ show ip mroute   (r1)
 Source     Group      Flags  Proto  Input  Output  TTL  Uptime
 10.1.1.10  239.1.1.1  SF     PIM    hr1    e12     1    00:00:05

$ show ip mroute   (r2, the RP)
 Source     Group      Flags  Proto  Input  Output  TTL  Uptime
 *          239.1.1.1  S      PIM    lo     e24     1    00:00:15
 10.1.1.10  239.1.1.1  ST     STAR   e21    e24     1    00:00:11

$ show ip mroute   (r4)
 Source     Group      Flags  Proto  Input  Output  TTL  Uptime
 *          239.1.1.1  SC     IGMP   e42    pimreg  1    00:00:15
                              IGMP          hr4     1
 10.1.1.10  239.1.1.1  S      STAR   e42    hr4     1    00:00:10

$ ip mroute   (r4 kernel)
(0.0.0.0,239.1.1.1)              Iif: e42        Oifs: pimreg e42 hr4  State: resolved
(10.1.1.10,239.1.1.1)            Iif: e42        Oifs: hr4  State: resolved

$ receiver
received 39 packets, first after 4.3 s

$ tshark: PIM messages seen at the RP (outer source, outer destination)
1 Hello 10.0.12.1 -> 224.0.0.13
1 Hello 10.0.12.2 -> 224.0.0.13
1 Hello 10.0.23.1 -> 224.0.0.13
1 Hello 10.0.23.2 -> 224.0.0.13
1 Hello 10.0.24.1 -> 224.0.0.13
1 Hello 10.0.24.2 -> 224.0.0.13
1 Join/Prune 10.0.12.2 -> 224.0.0.13
5 Join/Prune 10.0.24.2 -> 224.0.0.13
2 Register 10.1.1.1 -> 192.168.0.2
1 Register-Stop 192.168.0.2 -> 10.1.1.1
```

The receiver got 39 packets, the first after 4.3 seconds, which includes the join and registration time. `r4` holds the `(*,G)` entry with the output list `pimreg, hr4` and the `(S,G)` entry with input `e42` and output `hr4`. The `Register` and `Register-Stop` messages show the first two steps above. PIM needs a working unicast route to the source and the RP (**RPF**: reverse-path forwarding check); the lab only worked once the host subnets were advertised in IS-IS, which is the classic cause of "multicast does not flow".

---

## 10. SD-WAN and LISP in outline

These were not run; the lab has no controller and no tunnel router. What to know:

- **SD-WAN** replaces per-site router configuration with a **controller** that pushes policy and keys to edge devices. The edge devices build overlay tunnels (often IPsec or GRE) over any underlay (MPLS, broadband, LTE), measure each path's loss, delay and jitter, and steer each application over the best path. The interview angle: the data plane is ordinary tunnels and path probes; the new part is centralised policy and the application-aware path choice.
- **LISP** (RFC 9300) separates **who** from **where**: an endpoint identifier (EID) is mapped to a routing locator (RLOC) by a mapping system, and an ingress tunnel router encapsulates to the RLOC. It is the same idea as a VPN's next-hop lookup but with an on-demand mapping database instead of BGP. Use it as an example of an overlay with a pull-based control plane.

---

## 11. RPKI and route leaks

BGP trusts what neighbours say. Two protections address two different failures:

**Origin validation (RFC 6811)** uses signed **ROAs** (route origin authorisations) saying "AS X may originate prefix P up to length M". For a received route the result is:

- **Valid**: some ROA covers the prefix, the origin AS matches and the prefix is no longer than `maxLength`;
- **Invalid**: some ROA covers it but none matches (wrong origin or too specific);
- **Not found**: no ROA covers it.

A ROA for AS 0 means "nobody may originate this" and can only ever make covered routes invalid.

```python
# rov_snip.py: RFC 6811 origin validation in nine lines
import ipaddress
ROAS = [("192.0.2.0/24", 24, 64500), ("198.51.100.0/22", 24, 64501), ("203.0.113.0/24", 24, 0)]   # (prefix, maxLength, origin AS)
def validate(prefix, origin):
    p = ipaddress.ip_network(prefix); covered = False
    for rp, maxlen, asn in ROAS:
        if p.subnet_of(ipaddress.ip_network(rp)):                      # the ROA covers the route
            covered = True
            if asn == origin and asn != 0 and p.prefixlen <= maxlen: return "valid"
    return "invalid" if covered else "not-found"
for pre, a in [("192.0.2.0/24", 64500), ("192.0.2.0/24", 64666), ("192.0.2.0/25", 64500), ("198.51.100.0/24", 64501), ("203.0.113.0/24", 64500), ("10.0.0.0/8", 64500)]:
    print("%-18s origin AS%-6d %s" % (pre, a, validate(pre, a)))
```

```text
192.0.2.0/24       origin AS64500  valid
192.0.2.0/24       origin AS64666  invalid
192.0.2.0/25       origin AS64500  invalid
198.51.100.0/24    origin AS64501  valid
203.0.113.0/24     origin AS64500  invalid
10.0.0.0/8         origin AS64500  not-found
```

`192.0.2.0/25` from the right AS is still **invalid** because it is longer than the `maxLength` of 24: that is what stops a more-specific hijack. Origin validation does **not** check the path, so a hijacker who prepends the legitimate origin AS passes it.

**Route leaks (RFC 7908)** are a different failure: a route is announced beyond its intended scope, for instance a customer that re-announces one provider's routes to another provider (the "hairpin" leak). The path is real and the origin is right, so RPKI origin validation cannot see it. The classification rule is the **valley-free** property: along a path, relationships go up (customer to provider), at most one across (peer to peer), then down (provider to customer). A path that goes down and then up, or across two peers, is a leak.

```python
# leak_snip.py: a path is valley-free if it climbs, crosses at most one peer link, then only descends
import re
CODE = {"c2p": "u", "p2c": "d", "p2p": "p"}      # hop from the origin outward: up to a provider, down to a customer, across to a peer
def valley_free(hops): return re.fullmatch(r"u*p?d*", "".join(CODE[h] for h in hops)) is not None
for name, h in [("normal: up, across, down", ["c2p", "p2p", "p2c"]), ("customer re-announces provider route to another provider", ["c2p", "p2c", "c2p"]),
                ("peer route sent on to another peer", ["p2p", "p2p"])]:
    print("%-55s %s" % (name, "ok" if valley_free(h) else "LEAK"))
```

```text
normal: up, across, down                                ok
customer re-announces provider route to another provider LEAK
peer route sent on to another peer                      LEAK
```

Defences are prefix and AS-path filters from the customer's registered data, maximum-prefix limits, and BGP roles with the only-to-customer attribute (a newer mechanism, from memory: check before quoting). Path validation (ASPA) is the newer proposal; its status should be checked before you claim it is deployed.

---

## 12. Common mistakes

- **Saying MPLS is a VPN.** MPLS is the forwarding mechanism; the VPN is BGP with VRFs on top.
- **Confusing RD and RT.** RD makes routes unique; RT decides who imports them.
- **Thinking labels are global.** LDP labels are local to each hop. Only SR prefix SIDs are global (index plus a common SRGB).
- **Forgetting the tunnel MTU,** which gives "small packets work, large ones hang".
- **Believing P routers need customer routes.** They need loopbacks and transport labels only.
- **Treating the overload bit as "router is down".** It blocks transit; the router's own prefixes stay reachable.
- **Assuming RPKI stops all hijacks and leaks.** It validates the origin, not the path.
- **Building PIM without checking RPF.** The source and the RP must be in the IGP.

---

## 13. Interview questions

**Q1. What is a VRF, and why do providers need it?**
A separate routing table and interface set in one router. It lets many customers with overlapping prefixes share one PE.

**Q2. RD versus RT?**
The RD (8 bytes) makes an otherwise identical prefix unique in BGP. The RT is an extended community that controls which VRFs import the route.

**Q3. Which routers hold VRFs?**
PEs only. P routers hold the IGP routes and transport labels, and CEs are outside the provider.

**Q4. Describe the label stack of an L3VPN packet.**
Inner label = VPN label learned in BGP, selects the VRF at the egress PE; outer label = transport label (LDP or SR) to reach the egress PE's loopback.

**Q5. What is penultimate hop popping?**
The last core router pops the transport label because the egress PE advertised implicit null, so the egress PE does only one lookup.

**Q6. What does an MPLS label stack entry contain?**
20-bit label, 3-bit traffic class, 1-bit bottom-of-stack flag, 8-bit TTL.

**Q7. What does LDP do, and what does it not do?**
It distributes label bindings for IGP prefixes over TCP sessions between neighbours. It does no traffic engineering and needs per-neighbour session state.

**Q8. Why is an LDP label different on each hop?**
Each router picks the label for incoming traffic and tells its neighbours; the label has only local meaning.

**Q9. GRE versus IP-in-IP?**
IP-in-IP is a bare second IP header (20 bytes). GRE adds 4 bytes (24 total, 28 with a key), carries any protocol including multicast and IPv6, and can carry routing-protocol traffic.

**Q10. A GRE tunnel works for pings but a download hangs. Why?**
A path-MTU black hole: full-size packets plus the tunnel header exceed the link MTU and the ICMP needing fragmentation is lost. Fix the tunnel MTU, clamp the MSS and allow ICMP.

**Q11. What is the IS-IS overload bit?**
A flag in a router's LSP that tells others not to use it for transit. It is used to drain a router before maintenance.

**Q12. Why do providers like IS-IS?**
It runs below IP, uses TLVs that make extension straightforward (SR, TE), scales well and is not tied to IP addressing.

**Q13. What is a node SID and how is its label computed?**
A global prefix index. Label = SRGB base + index, for example 16000 + 4 = 16004.

**Q14. Node SID versus adjacency SID?**
A node SID means "reach this router by the IGP shortest path" (ECMP allowed); an adjacency SID means "take exactly this link".

**Q15. How does SR do traffic engineering without state in the core?**
The ingress pushes a list of SIDs; each router only follows the top one. The path lives in the packet.

**Q16. What are the costs of SR?**
Stack depth limits in hardware, a controller or PCE to compute paths, and the SRGB must be consistent.

**Q17. Walk through PIM sparse mode setup.**
Receiver IGMP, (\*,G) Join to the RP, source Register to the RP, RP (S,G) Join, Register-Stop, optional switch to the shortest-path tree.

**Q18. What is RPF and why does multicast fail without it?**
Multicast packets are accepted only on the interface a unicast route toward the source would use; without the right route the packets are dropped.

**Q19. What do the three RPKI results mean, and what does maxLength do?**
Valid, invalid and not found as in section 11; maxLength limits how specific the announced prefix may be, which blocks more-specific hijacks.

**Q20. A customer leaks one provider's routes to another. What is it called, what catches it?**
A type 1 hairpin route leak (RFC 7908). Origin validation does not catch it; prefix and path filters, maximum-prefix limits and BGP roles do.

---

## 14. Scenarios and design questions

**S1. "Two customers both use 10.0.0.0/8. Design the provider side."**
*Where to practise:* the lab idea here (FRR with namespaces), and the FRR documentation for VRF and BGP VPN.
*Approach:* a VRF per customer on each PE, a distinct RD per VRF, import and export RTs for the topology, MP-BGP VPNv4 between PEs, LDP or SR transport, two-label forwarding; state what P routers hold.

**S2. "Pings across the tunnel work but large transfers stall."**
*Where to practise:* a GRE or VXLAN tunnel between two namespaces on a Linux box with an MTU set too high, using `ping -M do -s` to find the limit.
*Approach:* find the path MTU with do-not-fragment pings, compute the overhead, set the tunnel MTU, clamp the MSS and check that ICMP is not filtered.

**S3. "Drain a core router for maintenance with no traffic loss."**
*Where to practise:* the overload-bit experiment in section 7.
*Approach:* set the overload bit, wait for SPF to move traffic, verify with counters, then do the work; mention graceful shutdown for BGP and BFD for fast failure detection.

**S4. "Steer a critical flow over a low-latency path across the WAN."**
*Where to practise:* the segment lists in section 8 and the label-path model.
*Approach:* compute the path from the topology and metrics, express it as a SID list, push it at the ingress by policy, and name the stack-depth and controller costs; compare with RSVP-TE state.

**S5. "Multicast video does not reach receivers."**
*Where to practise:* the PIM lab in section 9.
*Approach:* check IGMP at the receiver, the RP mapping, RPF toward the RP and the source, (\*,G) and (S,G) state hop by hop, and TTL and boundaries.

**S6. "Someone announced our prefix and traffic is being pulled away."**
*Where to practise:* the validation snippet in section 11 and a public RPKI validator to see a real ROA.
*Approach:* identify whether it is a hijack (wrong origin or a more specific), publish ROAs with a tight maxLength, ask upstreams to filter, and say what RPKI will not catch.

**S7. "Choose between MPLS L3VPN, an SD-WAN and plain Internet VPNs for 200 branches."**
*Where to practise:* compare the section 3 overheads and section 10 outline with real vendor documents.
*Approach:* state requirements (SLA, loss tolerance, cost, speed of deployment, control), compare each on those, and say where each fails (cost and lead time for L3VPN, underlay quality for SD-WAN, no SLA for an Internet VPN).

---

## 15. Strong answers (outlines)

**S1 (overlapping customers).** (1) VRF per customer; (2) RD per VRF; (3) RT policy; (4) MP-BGP between PEs; (5) transport labels; (6) two-label walk; (7) what P routers do not hold.

**S2 (tunnel stall).** (1) Path-MTU black hole; (2) measure with DF pings; (3) overhead arithmetic; (4) MTU and MSS clamp; (5) ICMP.

**S3 (drain).** (1) Overload bit; (2) verify traffic moved; (3) BFD and graceful shutdown; (4) restore.

**S4 (steering).** (1) Compute path; (2) SID list; (3) policy at ingress; (4) depth and controller cost; (5) versus RSVP-TE.

**S5 (multicast).** (1) IGMP; (2) RP; (3) RPF; (4) state per hop; (5) TTL and boundaries.

**S6 (hijack).** (1) Classify; (2) ROA with tight maxLength; (3) upstream filters and monitoring; (4) what RPKI cannot see.

**S7 (choice).** (1) Requirements; (2) the three options on each; (3) failure modes; (4) a hybrid.

---

## 16. Sources and caveats

Cheat sheet first, then the honest accounting.

| Topic | Say this |
|---|---|
| VRF | Table selector with its own routes and interfaces |
| RD / RT | RD = uniqueness (8 bytes); RT = import and export policy |
| L3VPN labels | Inner = VPN label (VRF), outer = transport label to the PE |
| Label entry | 20 label, 3 TC, 1 S, 8 TTL; push, swap, pop |
| PHP | Implicit null makes the last core hop pop |
| LDP | Local labels, TCP sessions, no TE |
| SR | SID = SRGB base + index; adjacency SID from SRLB; no core state |
| IS-IS | LSPs with TLVs, wide metrics, overload bit |
| Overheads | GRE 24, GRE+key 28, IP-in-IP 20, MPLS 4 per label, VXLAN 50 |
| PIM-SM | (\*,G) to the RP, Register, (S,G), Register-Stop, RPF |
| RPKI | Valid, invalid, not found; maxLength; AS 0 |
| Route leak | Violates valley-free; origin validation does not see it |

**Run fresh in this VM** (FRR 8.4.4 daemons in four network namespaces, `scapy` 2.5, `tshark`, `networkx`, Python 3): IS-IS neighbours, LSPs, ECMP, the metric change and the overload bit; LDP sessions and bindings; real `bgpd` receiving and accepting VPNv4 UPDATEs, and `tshark` decoding of that UPDATE; PIM-SM with a source and a receiver, the mroute state and the Register and Register-Stop messages; IS-IS segment routing (SRGB, SRLB, prefix and adjacency SIDs, the route with label 16004). Also run: the overhead arithmetic against `scapy` packets (all seven match), origin validation against an independent integer version and the valley-free check against a regular expression on 20,000 random cases each (no mismatches), and the label-path model. The output shown comes from a replay of the final text.

**Fetched and read** (check the pages before quoting): RFC 7908 (the definition of a route leak and its six types); RFC 4364 (RD of 8 bytes, 12-byte VPN-IPv4 address, RT as an extended community, two-level label stack, VRFs only on PEs); RFC 6811 (covered, matched, valid, invalid and not-found, and AS 0 handling).

**From memory** (check before quoting): the MPLS label stack entry layout (RFC 3032); LDP's operation and port details (RFC 5036); segment routing terms and the SRGB and SRLB roles (RFC 8402) and IS-IS SR extensions (RFC 8667); PIM-SM message flow (RFC 7761); GRE and IP-in-IP header sizes (RFCs 2784 and 2003); LISP (RFC 9300); the only-to-customer attribute and ASPA status; SD-WAN as a vendor-varied term; typical BFD timers; hardware stack-depth limits.

**Not run, and why:** the VM kernel has no MPLS, VRF, GRE or IPv6 support and no physical NIC, so no label-switched packet was ever forwarded: the label paths in sections 6 and 8 come from a model built from the lab's IS-IS topology and real LDP and SR values, and are not a data-plane capture. No VRF existed, so the VPN route in section 5 was injected by a minimal BGP speaker written for this lab and not exported by a real VRF. The route reflector, RSVP-TE, SRv6, BGP-LS or PCE, SD-WAN controllers and LISP were not run. All timings are lab-scale, with 1-second timers, and say nothing about production convergence.

Earlier and later: [NET 02](02_ip_routing_and_layer3.md), [NET 06](06_linux_network_stack.md), [NET 11](11_routing_protocols_and_datacenter_fabrics.md) and [NET 24](24_networking_coding_drills.md); the [networking plan](00_plan.md) lists what comes next.
