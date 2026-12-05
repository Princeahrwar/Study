# NET 29: Real-time media and NAT traversal: NAT behaviour, STUN, hole punching, TURN, ICE, RTP and jitter buffers

*Part of the [networking plan](00_plan.md) · You need: [NET 02](02_ip_routing_and_layer3.md) (NAT and PAT), [NET 03](03_tcp_udp_and_transport.md) (UDP and congestion control) and [NET 09](09_network_security_firewalls_ips_dpi.md) (connection tracking and the protocols NAT breaks)*

Video calls, voice over IP, game streaming and peer-to-peer apps all hit the same two problems. The two ends usually sit behind NATs and firewalls that do not accept unsolicited packets, so **finding a path** is hard. And the network delivers packets with varying delay and some loss, while audio must play out every 20 ms, so **playing smoothly** is hard. Interviews for calling, conferencing, gaming and edge-networking roles ask both: "how does WebRTC connect two browsers behind NATs", "what is a symmetric NAT and why does it need TURN", "what is in an RTP header", "how does a jitter buffer decide its size". A weak answer says "STUN finds your IP and TURN relays". A strong answer classifies NATs by **mapping** and **filtering** behaviour, says which combinations can be hole-punched and why, describes ICE as a prioritised search over candidate pairs, and treats the jitter buffer as a trade-off between delay and late loss, with numbers.

This tutorial builds all of it from real packets in network namespaces. A NAT router is built with `nft` in two modes: Linux's ordinary masquerade, and `masquerade random` (a new port for every destination). A STUN server and client written to RFC 8489 classify each mode. Two peers behind two NATs try to punch a direct path through a rendezvous server and fall back to relaying through it. The repeated runs expose a real Linux race, explained from the NAT's own connection table. Five seconds of RTP go through a relay that adds delay variation; a receiver computes the RFC 3550 jitter, and recorded arrival times are replayed through playout buffers of several sizes. The relay in this lab is a TURN-like model, not the TURN protocol, and section 14 lists everything that was and was not run.

**By the end you can:**

- classify a NAT by its mapping and filtering behaviour (RFC 4787), and say what a "cone" and a "symmetric" NAT are in those terms;
- describe a STUN Binding exchange, the message header, and why the mapped address is XOR-encoded;
- explain UDP hole punching, why it works between some NATs and not others, and the timing problem it can hit;
- describe TURN: allocations, permissions, channels, the cost of relaying, and when it is needed;
- compute ICE candidate and pair priorities, and explain how ICE picks a path;
- read an RTP header, compute the RFC 3550 interarrival jitter and the RTT from RTCP reports;
- size a jitter buffer from measured delays, and explain adaptive playout;
- outline WebRTC's stack (ICE, DTLS-SRTP, SCTP data channels), SIP, and real-time congestion control.

---

## 1. The problems

```mermaid
flowchart LR
  pA[peer A 192.168.10.2] --- natA[NAT A 100.64.1.2]
  natA --- inet((Internet))
  inet --- natB[NAT B 100.64.2.2]
  natB --- pB[peer B 192.168.20.2]
  inet --- S[STUN servers 198.51.100.1 and .2]
  inet --- R[rendezvous and relay 198.51.100.3]
```

Neither peer has a public address. Each NAT translates outgoing packets to its own address, and its firewall accepts incoming packets only as **replies** to something sent out. If A sends to B's public address unannounced, NAT B has no state for it and drops it. The lab confirms that last point before anything else: even with a route in place, a ping from the Internet side to `pA` gets no answer.

Three tools solve it, in this order of preference:

1. **Learn your public address and port** from outside (STUN), and give it to the other peer through a signalling channel (a server both can reach).
2. **Punch a hole**: both peers send to each other's public address at about the same time, so each NAT sees an outgoing packet and then accepts the other side's packets as replies.
3. **Relay** through a server both can reach (TURN) when punching cannot work.

ICE (section 6) runs all three systematically and picks the best path that works.

---

## 2. NAT behaviour: mapping and filtering

RFC 4787 replaced the old names (full cone, restricted cone, port-restricted cone, symmetric) with two independent properties:

- **Mapping**: when an internal address and port sends to several destinations, does it keep **one** external mapping (*endpoint-independent*), or get a new one per destination address (*address-dependent*) or per destination address and port (*address-and-port-dependent*)? The RFC requires endpoint-independent mapping.
- **Filtering**: which incoming packets does the NAT accept on a mapping? From anyone once the inside host has sent out (*endpoint-independent*), only from addresses it sent to (*address-dependent*), or only from the exact address and port it sent to (*address-and-port-dependent*).

Other requirements in the same RFC: UDP mappings must last at least two minutes (five recommended), outbound packets refresh them, NATs must support hairpinning (two inside hosts reaching each other through the public address), and a NAT must never "overload" a port by mapping two inside endpoints to the same external port.

A "symmetric NAT" in the old language is one with address-and-port-dependent mapping. That is the case that defeats hole punching.

---

## 3. STUN: learning the mapping

A STUN Binding request asks a server "what source address did my packet arrive from?". The answer is the client's **server-reflexive** address, the mapping its NAT created. The RFC 8489 details worth knowing:

- a 20-byte header: message type (Binding request `0x0001`, success response `0x0101`), length, the **magic cookie** `0x2112A442`, and a random 96-bit transaction ID that the response echoes;
- attributes as type-length-value records padded to 4 bytes;
- the address comes back in **XOR-MAPPED-ADDRESS**: the port is XORed with the top 16 bits of the cookie and an IPv4 address with the whole cookie, because some NATs rewrite anything in a payload that looks like their own address, which broke the original MAPPED-ADDRESS;
- over UDP the client retransmits, with the timeout starting at 500 ms or more and doubling, 7 requests in all by default;
- optional FINGERPRINT (a CRC-32 XORed with a constant) and MESSAGE-INTEGRITY let STUN share a port with media and be authenticated, which ICE relies on.

The lab's STUN server and client are a few dozen lines of Python following those rules, plus the RFC 5780 CHANGE-REQUEST attribute ("reply from your other address") to test filtering:

```python
# stun.py: a minimal STUN (RFC 8489) Binding server and client, enough to learn a NAT's mapping and filtering
import os, socket, struct, sys, select
COOKIE = 0x2112A442
def request(change_ip=False):
    tid = os.urandom(12)
    attrs = struct.pack("!HHI", 0x0003, 4, 0x04) if change_ip else b""      # CHANGE-REQUEST (RFC 5780): "answer from your other IP"
    return tid, struct.pack("!HHI", 0x0001, len(attrs), COOKIE) + tid + attrs
def xor_mapped(addr, port, tid):
    xport = port ^ (COOKIE >> 16)
    xaddr = struct.unpack("!I", socket.inet_aton(addr))[0] ^ COOKIE                # XOR so NATs that rewrite addresses in payloads miss it
    return struct.pack("!HHBBHI", 0x0020, 8, 0, 1, xport, xaddr)
def parse_mapped(msg):
    pos = 20
    while pos + 4 <= len(msg):
        t, l = struct.unpack("!HH", msg[pos:pos + 4])
        if t == 0x0020:
            _, fam, xport, xaddr = struct.unpack("!BBHI", msg[pos + 4:pos + 12])
            return socket.inet_ntoa(struct.pack("!I", xaddr ^ COOKIE)), xport ^ (COOKIE >> 16)
        pos += 4 + l + (-l % 4)
    return None
def serve(addrs, port=3478):
    socks = []
    for a in addrs:
        s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); s.bind((a, port)); socks.append(s)
    while True:
        r, _, _ = select.select(socks, [], [])
        for s in r:
            msg, peer = s.recvfrom(2048)
            if len(msg) < 20 or struct.unpack("!I", msg[4:8])[0] != COOKIE: continue
            tid = msg[8:20]; change = len(msg) >= 28 and struct.unpack("!HHI", msg[20:28]) == (0x0003, 4, 0x04)
            body = xor_mapped(peer[0], peer[1], tid)
            out = socks[1 - socks.index(s)] if change else s
            out.sendto(struct.pack("!HHI", 0x0101, len(body), COOKIE) + tid + body, peer)
def ask(sock, server, change_ip=False, timeout=1.0):
    tid, msg = request(change_ip)
    sock.sendto(msg, (server, 3478)); sock.settimeout(timeout)
    try:
        while True:
            data, src = sock.recvfrom(2048)
            if data[8:20] == tid: return parse_mapped(data), src[0]
    except socket.timeout:
        return None, None
if __name__ == "__main__":
    if sys.argv[1] == "serve": serve(sys.argv[2:])
    else:   # probe: one socket, two servers, then a reply requested from the other IP
        s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); s.bind(("0.0.0.0", 40000))
        m1, _ = ask(s, "198.51.100.1"); m2, _ = ask(s, "198.51.100.2")
        f = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); f.bind(("0.0.0.0", 40001))     # a separate socket for the filtering test
        m3, src = ask(f, "198.51.100.1", change_ip=True)
        print("  local address        %s:%d" % (sys.argv[2], 40000))
        print("  mapped, to server 1  %s:%d" % m1)
        print("  mapped, to server 2  %s:%d" % m2)
        print("  mapping behaviour    %s" % ("endpoint-independent (same mapping for both servers)" if m1 == m2 else "depends on the destination (a new mapping per server)"))
        print("  reply from the other server IP (port 40001): %s" % ("received from %s, so filtering is endpoint-independent" % src if m3 else "not received: the NAT drops packets from addresses this socket has not sent to"))
```

The NAT is built with `nft` in two modes (the full script also adds a stateful firewall that admits only replies):

```text
nft add rule ip nat post oifname wa masquerade           # "cone": keeps the source port when it can
nft add rule ip nat post oifname wa masquerade random    # "symmetric": a new random port for each new flow
```

The probe sends from one socket to two STUN servers to learn the **mapping** behaviour, and from a second socket asks server 1 to reply from server 2's address to learn the **filtering** behaviour:

```text
$ STUN probe from pA behind natA (cone NAT: nft masquerade)
  local address        192.168.10.2:40000
  mapped, to server 1  100.64.1.2:40000
  mapped, to server 2  100.64.1.2:40000
  mapping behaviour    endpoint-independent (same mapping for both servers)
  reply from the other server IP (port 40001): not received: the NAT drops packets from addresses this socket has not sent to

$ STUN probe from pA behind natA (symmetric NAT: nft masquerade random)
  local address        192.168.10.2:40000
  mapped, to server 1  100.64.1.2:51713
  mapped, to server 2  100.64.1.2:50665
  mapping behaviour    depends on the destination (a new mapping per server)
  reply from the other server IP (port 40001): not received: the NAT drops packets from addresses this socket has not sent to

$ the first exchange as tshark decodes it
  100.64.1.2   -> 198.51.100.1 type 0x0001
  198.51.100.1 -> 100.64.1.2   type 0x0101  XOR-MAPPED-ADDRESS 100.64.1.2:40000
```

- **Ordinary Linux masquerade** kept port 40000 for both servers: endpoint-independent mapping, in RFC 4787 terms.
- **`masquerade random`** gave a different random port per server: address-and-port-dependent mapping, the "symmetric" NAT. Its ports change on every run.
- **Filtering** was address-and-port-dependent in both modes: the reply from the other address was dropped, because the conntrack-based firewall admits only replies to flows that were sent. Ordinary Linux NAT is therefore what the old language calls a *port-restricted cone* NAT.
- The decoded response carries the mapping in XOR-MAPPED-ADDRESS, exactly as the client printed it.

One Linux detail found while building the test: masquerade keeps the source port only when the resulting connection tuple is free. A stray inbound packet that conntrack has already recorded can force a different port. Section 4 meets the same effect.

---

## 4. Hole punching, and a race

The rendezvous server tells each peer the other's public address as it saw it. Then both send to each other. Each NAT sees an outgoing packet toward the other peer's public address and port, creates the mapping and the firewall state, and accepts the other side's packets as replies. If that fails, the peers fall back to relaying through the same server:

```python
# peer.py <name>: register, try to punch a direct path to the other peer, fall back to the relay, then measure round trips
import socket, sys, time
name, server = sys.argv[1], ("198.51.100.3", 5000)
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); s.bind(("0.0.0.0", 50000))
s.sendto(("REG " + name).encode(), server)
s.settimeout(5); data, _ = s.recvfrom(2048)
_, ip, port = data.decode().split(); peer = (ip, int(port))
TTL = int(sys.argv[2]) if len(sys.argv) > 2 else 0
if TTL:                                                       # first punches die after TTL hops: they open our own NAT only
    s.setsockopt(socket.IPPROTO_IP, socket.IP_TTL, TTL)
    for _ in range(3): s.sendto(b"OPEN " + name.encode(), peer); time.sleep(0.1)
    s.setsockopt(socket.IPPROTO_IP, socket.IP_TTL, 64); time.sleep(0.3)
s.settimeout(0.1); direct = False; t_end = time.time() + 3
while time.time() < t_end and not direct:                     # both sides send at the same time, opening their own NAT's filter
    s.sendto(b"PUNCH " + name.encode(), peer)
    try:
        d, src = s.recvfrom(2048)
        if d.startswith(b"PUNCH") or d.startswith(b"ACK"):
            s.sendto(b"ACK " + name.encode(), src); direct, peer = True, src
    except socket.timeout: pass
if not direct:                                                # tell the other side we gave up, through the relay
    s.sendto(("RELAY %s GIVEUP" % name).encode(), server)
rtts = []
s.settimeout(1.0)
for i in range(5):
    t0 = time.time()
    if direct: s.sendto(("PING %d" % i).encode(), peer)
    else: s.sendto(("RELAY %s PING %d" % (name, i)).encode(), server)
    try:
        while True:
            d, src = s.recvfrom(2048); msg = d.decode()
            if msg.startswith("RELAYED "): msg = msg[8:]
            if msg.startswith("PING"):                        # answer the other peer's ping on the same path
                if direct: s.sendto(msg.replace("PING", "PONG").encode(), src)
                else: s.sendto(("RELAY %s %s" % (name, msg.replace("PING", "PONG"))).encode(), server)
            elif msg == "PONG %d" % i: rtts.append(time.time() - t0); break
    except socket.timeout: pass
print("  %s: peer's public address %s:%d, path %s, %d of 5 round trips answered" % (name, ip, int(port), "DIRECT (hole punched)" if direct else "RELAYED", len(rtts)))
```

```text
$ natA cone, natB cone, both punching at once with full TTL, 10 runs
  direct path in 0 of 10 runs
  one failing run: the peers' reports, then conntrack -L on each NAT
  A: peer's public address 100.64.2.2:50000, path RELAYED, 5 of 5 round trips answered
  B: peer's public address 100.64.1.2:50000, path RELAYED, 5 of 5 round trips answered
    natA: 192.168.10.2:50000 -> 100.64.2.2:50000   reply 100.64.2.2:50000 -> 100.64.1.2:50000  UNREPLIED
    natA: 100.64.2.2:14380 -> 100.64.1.2:50000   reply 100.64.1.2:50000 -> 100.64.2.2:14380  UNREPLIED
    natB: 192.168.20.2:50000 -> 100.64.1.2:50000   reply 100.64.1.2:50000 -> 100.64.2.2:14380  UNREPLIED
    natB: 100.64.1.2:50000 -> 100.64.2.2:50000   reply 100.64.2.2:50000 -> 100.64.1.2:50000  UNREPLIED
$ natA cone, natB cone, first punches with TTL 2
  A: peer's public address 100.64.2.2:50000, path DIRECT (hole punched), 5 of 5 round trips answered
  B: peer's public address 100.64.1.2:50000, path DIRECT (hole punched), 5 of 5 round trips answered
$ natA symmetric, natB cone, first punches with TTL 2
  A: peer's public address 100.64.2.2:50000, path RELAYED, 5 of 5 round trips answered
  B: peer's public address 100.64.1.2:20259, path RELAYED, 5 of 5 round trips answered
$ natA symmetric, natB symmetric, first punches with TTL 2
  A: peer's public address 100.64.2.2:43077, path RELAYED, 5 of 5 round trips answered
  B: peer's public address 100.64.1.2:25569, path RELAYED, 5 of 5 round trips answered
```

**The race.** With both peers punching at full TTL at the same moment, the direct path failed in all 10 runs of this frozen output (one earlier run of the same script did succeed: it is timing). The connection tables say why. In the failing run shown, A's first packet reached NAT B **before** B's own packet toward A had left. NAT B had no matching state, so it treated the packet as addressed to itself and recorded it as an unreplied flow to its own port 50000 (NAT B's second line). When B's packet then left, the tuple NAT B wanted (its port 50000 toward A's 50000) clashed with that entry, so it translated B's flow to **port 14380** instead (NAT B's first line, in the reply tuple). NAT A was expecting packets from B's port 50000. It recorded the packets arriving from port 14380 as a new flow to itself (NAT A's second line) and delivered none of them to A. Which NAT gets "poisoned" varies from run to run.

**The fix** used in practice: send the first punch packets with a **small TTL**, enough to leave your own NAT (creating its mapping and state) but too small to reach the other NAT. Then send normally. With TTL 2 (one hop to the NAT, one to the Internet router, where it expires) the direct path came up between two cone NATs.

**What cannot be punched.** With a symmetric NAT on either side, the mapping toward the other peer differs from the one the rendezvous server saw. The other peer sends to an address that does not exist in the NAT, and the punching side's packets arrive from an unexpected port and are filtered. Both those runs fell back to the relay. (Port prediction tricks sometimes work against NATs that assign ports sequentially; with random ports they cannot.)

| NAT A mapping | NAT B mapping | Direct path by punching? |
|---|---|---|
| Endpoint-independent | Endpoint-independent | Yes (needs the timing care above) |
| Endpoint-independent | Endpoint-dependent | Sometimes, if A's filtering is endpoint-independent; with Linux-style filtering, no |
| Endpoint-dependent | Endpoint-dependent | No: relay |

TCP hole punching exists too (simultaneous open), but it is less reliable through real NATs, which is one reason real-time media uses UDP (from memory).

---

## 5. TURN: relaying when nothing else works

The lab's relay is a model: it forwards text messages between registered peers. Real deployments use **TURN** (RFC 8656), a STUN extension:

- the client sends an **Allocate** request and receives a **relayed transport address** on the server. Peers send to that address and the server forwards to the client;
- the server relays only from peers the client has given a **permission** (CreatePermission or ChannelBind). Permissions expire after 5 minutes unless refreshed;
- data travels either in **Send and Data indications** (36 bytes of overhead per packet, unauthenticated) or, after a ChannelBind, in **ChannelData** messages with a 4-byte header, the efficient choice for voice;
- an allocation lasts 600 seconds by default and is refreshed by the client. Requests are authenticated with STUN's long-term credentials or third-party tokens.

The cost of TURN is the operator's bandwidth (every relayed byte passes through the server twice) and extra latency if the server is far from both peers. That is why ICE prefers any direct path, and why TURN servers are deployed close to users. TURN over TCP or TLS on port 443 is the last resort for networks that block UDP.

---

## 6. ICE: trying every path in order

ICE (RFC 8445) gathers **candidates** for each peer: **host** (local interface addresses), **server-reflexive** (from STUN), **relayed** (from TURN), and, during checks, **peer-reflexive** (an address the other peer saw that was not known before). Each has a priority:

`priority = 2^24 x type preference + 2^8 x local preference + (256 - component ID)`

with recommended type preferences host 126, peer-reflexive 110, server-reflexive 100 and relayed 0. Candidates are exchanged through signalling, every local candidate is paired with every remote one, and each **pair** gets a priority from the two candidates' priorities, G (the controlling agent's) and D (the controlled agent's):

`pair priority = 2^32 x min(G, D) + 2 x max(G, D) + (G > D ? 1 : 0)`

The agents then run **connectivity checks**, STUN Binding requests on each pair in priority order, and the **controlling** agent **nominates** one working pair per component. Applied to the lab's two peers:

```python
# ice.py: RFC 8445 candidate and pair priorities for the lab's two peers, and which pairs a connectivity check would find working
TYPE_PREF = {"host": 126, "srflx": 100, "relay": 0}           # recommended type preferences (peer-reflexive is 110)
def prio(kind, local_pref=65535, component=1): return (2 ** 24) * TYPE_PREF[kind] + (2 ** 8) * local_pref + (256 - component)
A = [("host", "192.168.10.2:50000"), ("srflx", "100.64.1.2:50000"), ("relay", "198.51.100.3:49170")]
B = [("host", "192.168.20.2:50000"), ("srflx", "100.64.2.2:50000"), ("relay", "198.51.100.3:49171")]
def pair_prio(g, d): return (2 ** 32) * min(g, d) + 2 * max(g, d) + (1 if g > d else 0)   # G: controlling side (A), D: controlled (B)
def works(a, b, nats):
    if "relay" in (a, b): return True                          # a relay is always reachable
    if a == "host" or b == "host": return False                # the two private networks cannot reach each other
    return nats == "cone/cone"                                 # reflexive to reflexive needs punchable NATs
print("candidates of A:"); [print("  %-6s %-22s priority %d" % (k, addr, prio(k))) for k, addr in A]
pairs = sorted(((pair_prio(prio(a), prio(b)), a, b) for a, _ in A for b, _ in B), reverse=True)
for nats in ("cone/cone", "symmetric/cone"):
    sel = next((a, b) for p, a, b in pairs if works(a, b, nats))
    print("checked in priority order (%s): first working pair %s -> %s" % (nats, sel[0], sel[1]))
print("pair order: " + ", ".join("%s-%s" % (a, b) for _, a, b in pairs))
```

```text
candidates of A:
  host   192.168.10.2:50000     priority 2130706431
  srflx  100.64.1.2:50000       priority 1694498815
  relay  198.51.100.3:49170     priority 16777215
checked in priority order (cone/cone): first working pair srflx -> srflx
checked in priority order (symmetric/cone): first working pair host -> relay
pair order: host-host, host-srflx, srflx-host, srflx-srflx, host-relay, relay-host, srflx-relay, relay-srflx, relay-relay
```

Host pairs come first but fail, because the two private networks cannot reach each other. Behind two cone NATs the first working pair is server-reflexive to server-reflexive, the punched path. With a symmetric NAT the reflexive pairs fail and a pair with a relayed candidate wins. Because checks are paced and run in parallel, ICE finds a working path in a few round trips per pair. **Trickle ICE** sends candidates as they are found instead of waiting for all of them, and keepalives on the selected pair hold the NAT mappings open, which RFC 4787's two-minute minimum makes necessary (from memory for the trickle and keepalive details).

---

## 7. RTP and RTCP

Once a path exists, media travels as **RTP** (RFC 3550). The fixed header is 12 bytes:

| Field | Bits | Meaning |
|---|---|---|
| Version, padding, extension, CSRC count | 2, 1, 1, 4 | Version is 2 |
| Marker, payload type | 1, 7 | Payload type 0 is G.711 u-law |
| Sequence number | 16 | Detects loss and reordering |
| Timestamp | 32 | Sampling instant in the media clock (8 kHz for G.711) |
| SSRC | 32 | Identifies the stream's source |

The sender in the lab sends 250 frames, 20 ms apart, with 160 bytes of audio each, so the timestamp advances by 160 per packet. They go through a relay that adds 10 ms plus a random queueing delay (mean 6 ms), with an occasional 40 to 90 ms burst (5% of packets) and 1% loss. The receiver computes the RFC 3550 **interarrival jitter**: for consecutive packets, `D = (Rj - Ri) - (Sj - Si)` compares the spacing on arrival with the spacing at the sender (both in timestamp units), and the estimate moves a sixteenth of the way towards each new `|D|`:

```python
# rtp_recv.py: receive RTP, compute RFC 3550 interarrival jitter and loss, and save arrivals for the playout analysis
import socket, struct, time, json
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); s.bind(("127.0.0.1", 6001)); s.settimeout(2)
arr, J, prev = [], 0.0, None
while True:
    try: data, _ = s.recvfrom(2048)
    except socket.timeout: break
    now = time.time(); _, _, seq, ts, ssrc = struct.unpack("!BBHII", data[:12])
    arr.append((seq, ts, now))
    r = now * 8000                                          # arrival time in RTP timestamp units (8 kHz)
    if prev is not None:
        D = (r - prev[1]) - (ts - prev[0])                  # D(i,j) = (Rj - Ri) - (Sj - Si)
        J += (abs(D) - J) / 16                              # J = J + (|D| - J) / 16
    prev = (ts, r)
seqs = [a[0] for a in arr]
print("  received %d of %d, lost %d, out of order %d" % (len(arr), max(seqs) + 1, max(seqs) + 1 - len(set(seqs)), sum(1 for a, b in zip(seqs, seqs[1:]) if b < a)))
print("  RFC 3550 interarrival jitter: %.0f timestamp units = %.1f ms" % (J, J / 8))
json.dump(arr, open("/home/claude/net29/out/arrivals.json", "w"))
```

```text
$ rtp_recv.py
  received 247 of 250, lost 3, out of order 20
  RFC 3550 interarrival jitter: 97 timestamp units = 12.2 ms
$ the first three packets as tshark decodes them (tshark -d udp.port==6001,rtp)
  version 2  payload type 0  seq   0  timestamp     0  SSRC 0x1234abcd
  version 2  payload type 0  seq   1  timestamp   160  SSRC 0x1234abcd
  version 2  payload type 0  seq   2  timestamp   320  SSRC 0x1234abcd
```

Three packets were lost, 20 arrived out of order (the random delays let later packets overtake earlier ones), and the jitter estimate was about 12 ms. `tshark` decodes the real packets with the expected version, payload type, sequence numbers, timestamps advancing by 160, and the SSRC.

**RTCP** reports carry these numbers back to the sender: receiver reports contain the fraction lost, the cumulative loss, the highest sequence number, the jitter, and two timestamps (LSR, the last sender report, and DLSR, the delay since receiving it). The sender computes the **round-trip time** as arrival time minus LSR minus DLSR. Senders use the reports to adapt bitrate, and operators use them for call quality monitoring.

---

## 8. The jitter buffer

The receiver must play a frame every 20 ms. A packet that arrives after its play time is as good as lost. A **jitter buffer** delays playout by a fixed or adaptive amount so most packets arrive in time. The recorded arrival times from the RTP run, replayed through several buffers:

```python
# playout.py: replay the recorded arrivals through playout buffers: how much is played late (lost), and how much delay is added
import json
arr = sorted(json.load(open("/home/claude/net29/out/arrivals.json")), key=lambda a: a[0])
first = min(a[2] - a[0] * 0.020 for a in arr)               # earliest arrival, normalised to the sender's 20 ms grid
delay = {seq: (t - seq * 0.020 - first) * 1000 for seq, ts, t in arr}   # each packet's extra delay over the fastest one, ms
N = 250
def fixed(buf_ms):
    late = sum(1 for d in delay.values() if d > buf_ms)      # arrived after its playout time
    return late, buf_ms
def adaptive(window=50, quantile=0.95, margin=5):           # every second, set the buffer from the last second's delays
    late, used, hist, buf = 0, [], [], 40.0
    for seq in range(N):
        if seq and seq % window == 0 and hist:
            hist.sort(); buf = hist[int(quantile * (len(hist) - 1))] + margin; hist = []
        if seq in delay:
            hist.append(delay[seq]); late += delay[seq] > buf
        used.append(buf)
    return late, sum(used) / len(used)
lost = N - len(delay)
print("%-28s %10s %14s %18s" % ("playout buffer", "late", "lost in total", "added delay (ms)"))
for b in (10, 20, 40, 80, 120):
    late, d = fixed(b); print("%-28s %10d %13.1f%% %18.0f" % ("fixed %d ms" % b, late, 100 * (late + lost) / N, d))
late, d = adaptive(); print("%-28s %10d %13.1f%% %18.0f" % ("adaptive (95th pct + 5 ms)", late, 100 * (late + lost) / N, d))
```

```text
playout buffer                     late  lost in total   added delay (ms)
fixed 10 ms                          59          24.8%                 10
fixed 20 ms                          28          12.4%                 20
fixed 40 ms                          16           7.6%                 40
fixed 80 ms                           5           3.2%                 80
fixed 120 ms                          0           1.2%                120
adaptive (95th pct + 5 ms)           21           9.6%                 36
```

- A 10 ms buffer lost about a quarter of the audio to lateness; 120 ms lost only the 1.2% the network dropped, but added 120 ms to every word.
- The curve is steep at first and then flat: going from 20 to 40 ms cut losses from 12.4% to 7.6%, and the last few late packets (the queueing bursts) cost a buffer several times larger.
- The simple adaptive buffer (the 95th percentile of the last second's delays, plus 5 ms) averaged 36 ms of delay and lost 9.6%, worse than a fixed 40 ms buffer here. It learns about a burst only after the burst has caused losses. Production jitter buffers (WebRTC's NetEQ, for example) adapt continuously, change delay during silences, and stretch or compress audio slightly to grow or shrink the buffer without gaps; packet loss concealment then hides what is still missing (from memory).

The design rule: one-way mouth-to-ear delay above about 150 ms starts to hurt conversation (ITU-T G.114's guidance, from memory), so the jitter buffer competes with network delay and codec delay for the same budget.

---

## 9. WebRTC, SIP and real-time congestion control

These were not run (no browser or SIP stack in the lab); from memory, check before quoting:

- **WebRTC** in a browser: ICE for the path; **DTLS** over the selected path to agree keys, then **SRTP** for media (keys from the DTLS handshake, fingerprints exchanged in signalling); **SCTP over DTLS** for data channels; everything multiplexed on one UDP port and demultiplexed by the first byte (STUN, DTLS, RTP and RTCP have distinct ranges). The signalling (how SDP offers and answers and candidates move between peers) is up to the application.
- **SIP** sets up calls between phones and servers. SDP inside SIP carries the media addresses and codecs, which is why NATs broke SIP (private addresses in the payload) and why SIP ALGs on routers often made it worse. Modern SIP clients use ICE or a media relay.
- **Real-time congestion control**: media cannot use TCP-style retransmission and backoff alone. Google Congestion Control (GCC), used in WebRTC, watches the **trend of one-way delay**: rising queueing delay means the bottleneck queue is growing, so the sender lowers its target bitrate before loss happens, and adds loss-based limits. The receiver or sender feeds back transport-wide arrival times for this. The encoder then changes bitrate, resolution or frame rate. Forward error correction and selective retransmission (NACK) repair loss where the latency budget allows.
- **Conferencing servers**: an **SFU** (selective forwarding unit) forwards each sender's streams to the other participants without decoding, often choosing between several qualities the sender produces (simulcast); an **MCU** mixes everything into one stream at a higher server cost.

---

## 10. Common mistakes

- **Describing NATs only as "cone" or "symmetric"** without separating mapping from filtering.
- **Assuming two cone NATs always punch**: timing matters, and so does a stray packet creating state first, as the lab showed.
- **Forgetting keepalives**, so the NAT mapping expires during a silent period of a call.
- **Treating TURN as a failure**: some share of real calls needs it, so plan its capacity and place it close to users.
- **Computing jitter as the standard deviation of delay**; RTCP's jitter is RFC 3550's smoothed interarrival difference.
- **Sizing a jitter buffer for the worst packet**, adding delay to every word to save a fraction of a percent.
- **Leaving SIP ALGs on**, which rewrite payloads and break calls.
- **Running real-time media over TCP**, where one loss stalls everything behind it.

---

## 11. Interview questions

**Q1. What are NAT mapping and filtering behaviours?**
Mapping: whether one inside endpoint keeps one external mapping for all destinations or gets one per destination. Filtering: which external sources may send in on a mapping. RFC 4787 requires endpoint-independent mapping.

**Q2. What is a symmetric NAT in those terms?**
One with address-and-port-dependent mapping: a new external port per destination. The lab's `masquerade random` behaved that way.

**Q3. What does a STUN Binding request return, and why XOR?**
The source address and port the server saw (the server-reflexive candidate), in XOR-MAPPED-ADDRESS, XORed with the magic cookie because some NATs rewrite address-like bytes in payloads.

**Q4. How do you test a NAT's mapping and filtering?**
Ask two servers from one socket and compare the mapped addresses (mapping); ask one server to reply from another address and see if it arrives (filtering).

**Q5. How does UDP hole punching work?**
Both peers learn each other's public mapping through a rendezvous server and send to it; each NAT's outgoing packet creates state that then admits the other's packets as replies.

**Q6. Why can simultaneous punching fail even between cone NATs?**
If one peer's packet reaches the other NAT before that NAT's own outgoing packet, the NAT records it as traffic for itself and may then map its own peer's flow to a different port; the lab saw this, and low-TTL opening packets fixed it.

**Q7. When is TURN needed?**
When a direct path cannot be made, typically with an address-dependent-mapping NAT on one side and strict filtering on the other, or when UDP is blocked.

**Q8. What does TURN cost?**
Server bandwidth for every relayed byte (in and out), extra latency if the server is far, and per-allocation state; ChannelData keeps per-packet overhead to 4 bytes.

**Q9. How does ICE choose a path?**
It gathers host, reflexive and relayed candidates, pairs them, orders pairs by a formula from candidate priorities, runs STUN checks in that order, and the controlling agent nominates a working pair.

**Q10. Give the ICE candidate priority formula.**
2^24 x type preference + 2^8 x local preference + (256 - component), with host 126, peer-reflexive 110, server-reflexive 100, relayed 0.

**Q11. What is a peer-reflexive candidate?**
An address learned during connectivity checks: the source of a check that matched no known candidate, typically a NAT mapping toward that peer.

**Q12. What is in an RTP header?**
Version, padding, extension, CSRC count, marker, payload type, 16-bit sequence number, 32-bit timestamp in the media clock, and the SSRC: 12 bytes.

**Q13. How is RTP jitter computed?**
D = (Rj - Ri) - (Sj - Si) in timestamp units for consecutive packets, and J moves a sixteenth of the way towards |D| each packet.

**Q14. How does RTCP give round-trip time?**
The receiver report carries LSR and DLSR; the sender computes arrival time - LSR - DLSR.

**Q15. How do you size a jitter buffer?**
From the delay distribution: the buffer trades added delay against late loss; in the lab 40 ms lost 7.6%, 80 ms 3.2%, 120 ms only network loss, at 40, 80 and 120 ms of delay.

**Q16. Why can an adaptive buffer do worse than a fixed one?**
It reacts after delay changes; bursts cause losses before it grows. Real ones adapt continuously and stretch audio to change size without gaps.

**Q17. What is in a WebRTC media connection?**
ICE for the path, DTLS for keys, SRTP for media, SCTP over DTLS for data, all on one UDP port.

**Q18. Why did NATs break SIP?**
SIP and SDP carry addresses in the payload, which are private behind a NAT; ALGs that rewrite them often break calls further.

**Q19. How does real-time congestion control differ from TCP's?**
It reacts to rising one-way delay before loss and changes the encoder's bitrate, instead of retransmitting and backing off.

**Q20. SFU or MCU?**
An SFU forwards streams without decoding (cheap, scalable, clients decode several); an MCU mixes into one stream (one decode per client, heavy server).

---

## 12. Scenarios and design questions

**S1. "Calls fail for some users at a hotel but work at home."**
*Where to practise:* the STUN probe and punching runs here, with the hotel modelled as `masquerade random`, then with UDP blocked by an `nft` rule.
*Approach:* classify the NAT, check whether a relay candidate was gathered, TURN over TCP or TLS 443 as a fallback, keepalive timing.

**S2. "Design the NAT traversal for a peer-to-peer game."**
*Where to practise:* `peer.py` and `rendezvous.py`.
*Approach:* signalling server, STUN, punching with low-TTL opening packets, a relay fallback with capacity planning, keepalives, measuring how often each path is used.

**S3. "Audio is choppy on Wi-Fi but fine on Ethernet."**
*Where to practise:* the jitter relay with more burst delay, and `playout.py`.
*Approach:* RTCP jitter and loss, Wi-Fi contention and power save ([WF 03](10_wifi/03_wifi_mac.md)), WMM voice priority, the jitter buffer's behaviour, FEC.

**S4. "Plan TURN capacity for 1 million daily calls."**
*Where to practise:* section 5's cost model.
*Approach:* the share of calls that need relay (measure it), bitrate per call, bandwidth in and out, regional placement, per-allocation state and port ranges.

**S5. "Choose the jitter buffer size for a conferencing app."**
*Where to practise:* `playout.py` with your own arrival traces.
*Approach:* the delay budget (about 150 ms mouth to ear), measured delay distributions, adaptive playout with time stretching, and loss concealment.

**S6. "Design a 50-person video conference."**
*Where to practise:* the SFU and MCU outline in section 9.
*Approach:* an SFU with simulcast, per-receiver layer selection, bandwidth estimation, server placement and cascading.

**S7. "SIP phones behind the office router lose audio in one direction."**
*Where to practise:* the NAT lab, with a SIP-like payload carrying a private address.
*Approach:* one-way audio from addresses in SDP, the SIP ALG, ICE or a media relay, keepalives.

---

## 13. Strong answers (outlines)

**S1.** (1) Classify the NAT; (2) relay candidates; (3) TCP or TLS fallback; (4) keepalives.
**S2.** (1) Signalling; (2) STUN; (3) low-TTL punching; (4) relay with capacity; (5) measure path types.
**S3.** (1) RTCP numbers; (2) Wi-Fi contention and power save; (3) WMM; (4) buffer; (5) FEC.
**S4.** (1) Relay share; (2) bitrate; (3) bandwidth both ways; (4) placement; (5) state.
**S5.** (1) Budget; (2) distribution; (3) adaptive with stretching; (4) concealment.
**S6.** (1) SFU; (2) simulcast; (3) layer selection; (4) estimation; (5) placement.
**S7.** (1) SDP addresses; (2) ALG; (3) ICE or relay; (4) keepalives.

---

## 14. Cheat sheet, sources and caveats

| Topic | Say this |
|---|---|
| NAT behaviour | Mapping (one per inside endpoint or per destination) and filtering (who may send in) |
| Symmetric NAT | Address-and-port-dependent mapping; cannot be punched, needs a relay |
| STUN | 20-byte header, cookie 0x2112A442, Binding, XOR-MAPPED-ADDRESS |
| Hole punching | Both send at once; beware the race; low-TTL opening packets |
| TURN | Allocate, permissions (5 min), ChannelData (4 bytes), 600 s lifetime |
| ICE | host 126, prflx 110, srflx 100, relay 0; pairs by min/max formula; controlling nominates |
| RTP | 12-byte header: seq, timestamp, SSRC, payload type |
| Jitter | D = (Rj - Ri) - (Sj - Si); J += (abs(D) - J) / 16 |
| RTCP RTT | A - LSR - DLSR |
| Jitter buffer | Delay against late loss; adaptive with time stretching |

**Run fresh in this VM** (network namespaces, `nft` masquerade with and without `random`, Python 3, `conntrack`, `tcpdump`, `tshark`): the unsolicited-inbound test; STUN mapping and filtering probes against both NAT modes with a decoded response; hole punching between two NATs, 10 repeated full-TTL runs with the conntrack tables of a failing one, low-TTL punching, and relay fallback for symmetric NATs; 250 RTP packets through a delay-adding relay with RFC 3550 jitter and a `tshark` decode; the playout analysis on those recorded arrivals; the ICE priority model. The output shown is from one clean run of all parts. Arrival times, random ports and race outcomes differ between runs.

**Fetched and read** (check the pages before quoting): RFC 4787 (mapping and filtering types, mapping timers, port overloading, hairpinning); RFC 8489 (header, cookie, transaction ID, Binding, XOR-MAPPED-ADDRESS encoding and its reason, FINGERPRINT, retransmission timers); RFC 8445 (candidate types, priority and pair priority formulas, type preferences, roles, checks, nomination); RFC 3550 (the header, the jitter estimator, report block fields, the RTT calculation); RFC 8656 (Allocate, permissions, indications and ChannelData, lifetimes, authentication).

**From memory** (check before quoting): the CHANGE-REQUEST attribute's encoding from RFC 5780; TCP hole punching; port prediction; trickle ICE and ICE keepalives; NetEQ, time stretching and loss concealment; the ITU-T G.114 delay guidance; WebRTC's DTLS-SRTP and SCTP stack and port multiplexing; SIP and ALGs; GCC; SFU and MCU.

**Not run, and why:** the relay is a model that forwards text, not the TURN protocol (no TURN server or client was installed); no browser, WebRTC stack, SIP stack, codec or real jitter buffer was run. The delay pattern in the RTP run is generated by the relay, not measured on a real network. All of it ran on one host, so absolute timings mean nothing beyond the comparisons made.

Earlier and later: [NET 02](02_ip_routing_and_layer3.md), [NET 03](03_tcp_udp_and_transport.md), [NET 09](09_network_security_firewalls_ips_dpi.md), [NET 26](26_internet_architecture_cdns_and_streaming.md) and [NET 27](27_vpns_ipsec_wireguard_and_zero_trust.md); the [networking plan](00_plan.md) lists what comes next.
