# NET 26: Internet architecture, CDNs and streaming: end-to-end design, caching, adaptive bitrate and congestion control

*Part of the [networking plan](00_plan.md) · You need: [NET 03](03_tcp_udp_and_transport.md) (TCP and congestion control), [NET 08](08_application_protocols_dns_http_tls.md) (DNS and HTTP), [NET 13](13_load_balancing_proxies_and_anycast.md) (load balancing and anycast) and [NET 14](14_queueing_qos_and_traffic_management.md) (queues and buffers)*

Most of what people do on the Internet today is fetch a cached object or watch a video, and both are shaped by one idea and two systems: the **end-to-end argument** that put intelligence at the edges, the **content delivery network (CDN)** that put the content there too, and **adaptive bitrate streaming** that lets a player cope with a network that offers no guarantees. Interviewers at cloud, CDN and platform companies use these to test whether you can reason about a whole system: "why is the Internet built like this", "how does a CDN decide where to serve from", "what happens when a popular object expires on a thousand edges at once", "why does the video drop to low quality when the buffer is full". A weak answer lists terms (cache, edge, bitrate ladder). A strong answer **connects the layers**: the cache's behaviour in a failure, the player's reaction to what the transport does, and the transport's reaction to the buffers on the path.

This tutorial builds that connection with five small experiments, run for real on this VM: a failing-hop file transfer that only an end-to-end check catches; a caching edge in front of a slow origin (hits, expiry, a 40-request stampede, and a dead origin); HLS video served over a shaped link to two adaptive bitrate rules; an AIMD fairness model; and kernel CUBIC, BBR and Reno through a bottleneck with a shallow and a deep buffer. Section 12 lists what was run, fetched, from memory and not run. One limit up front: the kernel here has no `netem`, so there is no added propagation delay and no emulated long-distance path, which matters for the congestion-control results and is called out where it does.

**By the end you can:**

- state the end-to-end argument, fate-sharing and the robustness principle, and say where real networks deliberately depart from them (middleboxes, NAT, CDNs);
- describe a CDN's parts (origin, edge, mid-tier) and the ways a client is sent to a server (DNS, anycast, redirects), with the trade-offs of each;
- explain HTTP caching: freshness, validation with ETag, `Cache-Control`, `Vary`, and what `no-store` and `no-cache` each mean;
- explain a cache stampede and the two standard defences, request coalescing and serving stale, and show them in a running system;
- reason about hit ratio against cache size for a popular-content workload, and about which server should hold which object when servers come and go;
- describe HLS (playlists, segments, a bitrate ladder) and two adaptation rules, with the metrics that grade a player;
- explain why AIMD converges to fairness, why short-RTT flows win, and how CUBIC and BBR differ in what they treat as a congestion signal;
- name the measurements you would collect for a CDN and for a player.

---

## 1. The end-to-end argument and the design principles

The Internet's central design choice is that **the network core is simple and the endpoints are smart.** Saltzer, Reed and Clark's *end-to-end argument* states it for functions such as reliability: a function that can be done correctly only with knowledge held at the endpoints should be done by the endpoints. The network may help (retransmitting at a lossy link makes things faster), but it cannot make the function correct on its own, so the endpoints must do it anyway.

The demonstration is short. A file crosses three connections through two relays. Every TCP connection delivers its bytes correctly. One relay has a faulty buffer and flips a single bit while it holds the data. No hop reports an error:

```python
# e2e.py: every hop reports success, the file is still wrong; only an end-to-end check notices (Saltzer, Reed and Clark)
import hashlib, os, socket, threading
data = os.urandom(200_000); want = hashlib.sha256(data).hexdigest()
def server(port, forward=None, flip=False):
    s = socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1); s.bind(("127.0.0.1", port)); s.listen(1)
    def run():
        c, _ = s.accept(); buf = b""
        while True:
            d = c.recv(65536)
            if not d: break
            buf += d                                   # TCP delivered these bytes correctly to this hop
        if flip: buf = buf[:100_000] + bytes([buf[100_000] ^ 1]) + buf[100_001:]     # a faulty buffer inside the relay flips one bit
        if forward:
            o = socket.create_connection(("127.0.0.1", forward)); o.sendall(buf); o.close()
        else: server.result = buf
        c.close(); s.close()
    t = threading.Thread(target=run); t.start(); return t
t3 = server(9103); t2 = server(9102, forward=9103, flip=True); t1 = server(9101, forward=9102)
c = socket.create_connection(("127.0.0.1", 9101)); c.sendall(data); c.close()
t1.join(); t2.join(); t3.join()
got = hashlib.sha256(server.result).hexdigest()
print("bytes sent %d, bytes received %d, every TCP connection closed cleanly" % (len(data), len(server.result)))
print("sender sha256   ", want[:16]); print("receiver sha256 ", got[:16], "-> %s" % ("match" if got == want else "MISMATCH: the end-to-end check catches what the hops could not"))
```

```text
bytes sent 200000, bytes received 200000, every TCP connection closed cleanly
sender sha256    105f566b02779c6d
receiver sha256  e61371bdade67b66 -> MISMATCH: the end-to-end check catches what the hops could not
```

Only the **end-to-end check** (a hash computed by the sender and compared by the receiver) notices. That is why applications that care (package managers, backups, large transfers) verify a hash even though TCP has a checksum. RFC 1958, the Internet's architectural principles document, states the rule as "everything else should be done at the fringes", and gives the related principles an interviewer expects you to know:

| Principle | Meaning | Where it shows up |
|---|---|---|
| **End-to-end** | Functions that need endpoint knowledge live at the endpoints | Reliability and ordering in TCP, integrity checks in applications |
| **Fate-sharing** | Keep a connection's state at the endpoints, so it dies only when an endpoint dies | A router reboot does not kill a TCP connection |
| **Robustness** | Be strict in what you send, tolerant in what you receive | Parsers that ignore unknown options (and the cost: ossification) |
| **Heterogeneity** | Expect links that differ by orders of magnitude in speed | One IP layer over Ethernet, Wi-Fi, satellite |
| **Scaling** | Designs must work for very many nodes and sites | Hierarchical addressing, BGP aggregation |
| **Simplicity** | Keep each function simple and do it one way | The narrow waist of IP |

The principles are a guide and the real Internet bends them, and an interview answer should say where: **NATs, firewalls and proxies** keep per-flow state inside the network (violating fate-sharing) and make new protocols hard to deploy, which is why QUIC runs over UDP and encrypts its headers; **CDNs** put content and TLS termination in the middle for performance; **middleboxes** rewrite or drop traffic they do not understand. The argument is a reason, not a law: it says where the function must finally live, and lets the network add performance help below it.

---

## 2. How a CDN is built

A CDN is a set of caches placed close to users, in front of an **origin** that holds the real content.

```mermaid
flowchart LR
  U[Client] -->|1 request routed to a nearby edge| E[Edge cache]
  E -->|2 miss| M[Mid-tier or regional cache]
  M -->|3 miss| O[Origin]
  O -->|4 object plus cache headers| M
  M --> E
  E -->|5 object| U
```

Why have tiers: a miss at one of thousands of edges would otherwise hit the origin. A **mid-tier** (shield) cache collapses the misses of many edges into one request to the origin. Three questions define a CDN's design:

1. **Request routing**: how does a client reach a good edge?
2. **Caching**: what is stored, for how long, and how are misses handled?
3. **Placement**: which edge or server holds which object?

**Request routing** has four common mechanisms:

| Mechanism | How | Good | Weakness |
|---|---|---|---|
| **DNS-based** | The CDN's authoritative DNS answers with the address of a chosen edge, based on the resolver's location and load | Fine control, can use load and health | Sees the resolver, not the client (EDNS client subnet helps); answers are cached for the TTL |
| **Anycast** | Many edges announce the same IP address and BGP routes each client to the nearest | Simple, fast failover, absorbs DDoS | Routing follows BGP, not load or latency, and a route change can break a connection mid-flow |
| **HTTP redirect** | The first server returns 302 to a better one | Per-request decisions | An extra round trip |
| **Client-side** | The player or application picks from a list of hosts using its own measurements | Uses real client measurements | Needs client logic; used by large video services |

Real CDNs combine them: anycast or DNS gets you to a region, and load balancing and consistent placement choose a server (section 6). [NET 13](13_load_balancing_proxies_and_anycast.md) covers anycast and load balancing in depth.

---

## 3. HTTP caching in a running edge

A cache obeys the **freshness** rules of RFC 9111. The response says how long it may be reused without asking: `Cache-Control: max-age=N` (and `s-maxage` for shared caches), or the older `Expires`. When it is stale the cache can **revalidate**: it sends a conditional request with the stored `ETag` in `If-None-Match`, and the origin answers `304 Not Modified` with no body if the object is unchanged. Points to say aloud:

- `no-store` forbids storing at all; `no-cache` allows storing but demands revalidation before each reuse. They are not the same.
- `Vary` lists request headers that are part of the cache key (for example `Accept-Encoding`). A careless `Vary: User-Agent` multiplies the number of stored copies and kills the hit ratio.
- Freshness without an explicit lifetime is a heuristic (a fraction of the time since `Last-Modified`), so set explicit lifetimes.

The lab: `nginx` as a caching edge in front of a slow origin written for this purpose (it waits 0.3 s per response, sends an `ETag` and `max-age=3`, and counts what it served). The edge configuration, with the stampede control left as a placeholder that the experiments switch:

```text
daemon off; pid /tmp/n26_edge.pid; error_log /tmp/n26_edge.err;
events {}
http {
  access_log off;
  proxy_cache_path /tmp/n26cache levels=1:2 keys_zone=edge:1m max_size=50m inactive=10m use_temp_path=off;
  server {
    listen 10.26.0.1:8082;
    add_header X-Cache $upstream_cache_status always;
    location / {
      proxy_pass http://127.0.0.1:9000;
      proxy_cache edge;
      proxy_cache_lock LOCK;
      proxy_cache_use_stale error timeout updating http_500 http_502 http_503;
      proxy_cache_background_update on;
      proxy_cache_revalidate on;
    }
  }
}
```

First, one object requested over time. The edge adds an `X-Cache` header reporting what it did:

```text
$ one object, requested over time (max-age=3 at the origin)
first request                status=200 X-Cache=MISS
again at once                status=200 X-Cache=HIT
after 1 s                    status=200 X-Cache=HIT
after 4 s (past max-age 3)   status=200 X-Cache=STALE
right after                  status=200 X-Cache=UPDATING
origin saw: 200=1 304=1
```

The first request is a **MISS** (the edge fetched from the origin), the next two are **HITs** with no origin traffic. After the lifetime passes, the edge serves the **STALE** copy immediately and refreshes in the background (`proxy_cache_background_update`); a request during the refresh sees **UPDATING**. The origin's own counter shows what it saw: one full response (200) and **one conditional request answered 304**, so the refresh cost a header exchange, not another 20 KB.

---

## 4. The stampede, and serving stale when the origin is down

A popular object that is not in the cache (new, evicted, or just expired on every edge) creates a **cache stampede**: many simultaneous requests all miss and all go to the origin. The experiment sends 40 simultaneous requests for one cold object, first with request coalescing off, then on (`proxy_cache_lock`):

```text
$ 40 simultaneous requests, one cold object, proxy_cache_lock off
40 simultaneous requests for one cold object: {'MISS': 40}
origin saw: 200=40 304=0

$ 40 simultaneous requests, one cold object, proxy_cache_lock on
40 simultaneous requests for one cold object: {'MISS': 1, 'HIT': 39}
origin saw: 200=1 304=0
```

Without coalescing every request was a miss and **the origin served 40 copies of the same object**. With it, one request went to the origin and the other 39 waited and were answered from the cache: **one origin request instead of 40**. Multiply by the number of edges and by a viral object, and this is the difference between a CDN protecting an origin and a CDN attacking it. Mid-tier shielding applies the same idea across edges.

The same configuration serves stale content when the origin fails (`proxy_cache_use_stale error timeout`). With the origin stopped:

```text
$ the origin is stopped
origin stopped; /obj/2 (cached, expired): (200, 'STALE')
origin stopped; /obj/99 (never cached): (502, 'MISS')
```

The cached object is still served (**STALE**), and an object that was never cached fails with 502. This is *stale-if-error*, standardised as an HTTP cache extension (from memory): the cache trades freshness for availability, which is nearly always the right trade for static content and wrong for prices or inventory, so set it per content class.

---

## 5. Hit ratio, cache size and placement

How big should the cache be? For popular-content workloads, request frequency is skewed: a few objects get most requests, modelled by a **Zipf** distribution with exponent alpha (a larger alpha means a more skewed catalogue). The model below replays 200,000 requests against an LRU cache of different sizes, and checks the fast LRU against a plainly correct list-based one first:

```python
# lru_zipf.py: edge cache hit ratio against cache size, for a Zipf-popular catalogue, with an LRU cache
import random
from collections import OrderedDict
def zipf_stream(n_objects, alpha, n_req, seed):
    rnd = random.Random(seed); w = [1 / (i + 1) ** alpha for i in range(n_objects)]
    return rnd.choices(range(n_objects), weights=w, k=n_req)
def lru_hits(stream, size):
    c, hits = OrderedDict(), 0
    for k in stream:
        if k in c: hits += 1; c.move_to_end(k)
        else:
            c[k] = 1
            if len(c) > size: c.popitem(last=False)
    return hits / len(stream)
def lru_hits_naive(stream, size):                      # a plainly correct list-based version, to check the fast one
    c, hits = [], 0
    for k in stream:
        if k in c: hits += 1; c.remove(k)
        elif len(c) >= size: c.pop(0)
        c.append(k)
    return hits / len(stream)
N = 20000
assert all(abs(lru_hits(s, z) - lru_hits_naive(s, z)) < 1e-12 for s in [zipf_stream(300, 0.9, 3000, 7)] for z in (1, 10, 50, 299))
print("catalogue of %d objects, 200000 requests; hit ratio by cache size (percent of catalogue)" % N)
print("%-8s" % "alpha" + "".join("%8s" % ("%g%%" % p) for p in (0.1, 1, 5, 10, 25)))
for a in (0.7, 0.9, 1.1):
    s = zipf_stream(N, a, 200000, 1)
    print("%-8g" % a + "".join("%8.2f" % lru_hits(s, int(N * p / 100)) for p in (0.1, 1, 5, 10, 25)))
```

```text
catalogue of 20000 objects, 200000 requests; hit ratio by cache size (percent of catalogue)
alpha       0.1%      1%      5%     10%     25%
0.7         0.02    0.09    0.23    0.34    0.52
0.9         0.09    0.29    0.47    0.57    0.71
1.1         0.30    0.58    0.74    0.80    0.87
```

The numbers show the shape every capacity discussion needs: with a skewed workload (alpha 1.1) a cache holding **1 percent** of the catalogue already serves 58 percent of requests, and 10 percent serves 80; with a flat workload (alpha 0.7) the same cache serves 9 and 34. Hit ratio rises steeply and then flattens, so the cost of the next point of hit ratio keeps growing. Video-on-demand catalogues have a long tail, which is why CDNs use tiers and why the long tail is served from the mid-tier or origin. (The model is a synthetic workload, not a measurement of any real catalogue.)

**Placement**: within a cluster, which server holds an object? Hashing the URL modulo the number of servers moves almost everything when one server leaves. **Rendezvous hashing** (also called highest random weight) scores each (object, server) pair and takes the highest, so only the removed server's objects move:

```python
# rendezvous.py: which cache server holds an object? Hash (object, server) pairs and take the highest score
import hashlib
def score(obj, srv): return int.from_bytes(hashlib.sha256(("%s|%s" % (obj, srv)).encode()).digest()[:8], "big")
def owner(obj, servers): return max(servers, key=lambda s: score(obj, s))
servers = ["edge%d" % i for i in range(8)]; objs = ["video/%d.ts" % i for i in range(20000)]
before = {o: owner(o, servers) for o in objs}
left = [s for s in servers if s != "edge3"]
after = {o: owner(o, left) for o in objs}
moved = sum(1 for o in objs if before[o] != after[o]); on3 = sum(1 for o in objs if before[o] == "edge3")
print("objects per server:", sorted(__import__("collections").Counter(before.values()).values()))
print("edge3 removed: %d objects moved, %d of them were on edge3" % (moved, on3))
mod = {o: int(hashlib.sha256(o.encode()).hexdigest(), 16) % 8 for o in objs}; mod7 = {o: int(hashlib.sha256(o.encode()).hexdigest(), 16) % 7 for o in objs}
print("hash %% N for comparison: %d of %d objects moved when N goes 8 to 7" % (sum(1 for o in objs if mod[o] != mod7[o]), len(objs)))
```

```text
objects per server: [2401, 2474, 2475, 2492, 2503, 2525, 2528, 2602]
edge3 removed: 2401 objects moved, 2401 of them were on edge3
hash % N for comparison: 17464 of 20000 objects moved when N goes 8 to 7
```

Removing one of eight servers moved exactly the 2,401 objects that were on it, against 17,464 of 20,000 for `hash % N`. Consistent hashing on a ring gives the same property with a different structure; both are covered with a failure test in [NET 24](24_networking_coding_drills.md). In production a hot object is also **replicated** to more than one server, so a single popular file does not overload its owner.

---

## 6. Adaptive bitrate streaming

Video is delivered over plain HTTP, so it works through every cache and firewall that works for web traffic. **HLS** (RFC 8216) and **MPEG-DASH** split a video into short **segments** (here 2 seconds) and encode it at several bitrates, the **ladder**. A **master playlist** lists the variants with their `BANDWIDTH`; each **media playlist** lists the segments with `EXTINF` durations. The player downloads a segment at a time and **chooses a rung for each segment** from what it has measured.

The lab encodes 60 seconds of test video into three rungs with `ffmpeg`, splits it into 2-second segments, and serves it with `nginx` over a link shaped with a token-bucket filter. The master playlist (the link is shaped with a token-bucket filter, set by the run script below):

```text
#EXTM3U
#EXT-X-STREAM-INF:BANDWIDTH=330000,RESOLUTION=426x240
v240/index.m3u8
#EXT-X-STREAM-INF:BANDWIDTH=830000,RESOLUTION=640x360
v360/index.m3u8
#EXT-X-STREAM-INF:BANDWIDTH=1600000,RESOLUTION=854x480
v480/index.m3u8
```

The client is a small player: real HTTP downloads timed over the shaped link, a buffer that drains in real time, and a pluggable rule. Two rules are compared. The **throughput rule** picks the highest rung below 80 percent of a smoothed throughput estimate. The **buffer rule** ignores throughput and maps buffer level to a rung (below 4 s the lowest, below 8 s the middle, otherwise the top), the idea behind buffer-based adaptation:

```python
# abr.py: a small HLS client with two rate-adaptation rules, downloading real segments over a shaped link
import http.client, sys, time
HOST, PORT, SEG = "10.26.0.1", 8080, 2.0
LADDER = [("v240", 330e3), ("v360", 830e3), ("v480", 1600e3)]     # name, advertised BANDWIDTH
MAXBUF, STARTBUF, NSEG = 12.0, 4.0, 30

def throughput_rule(state):                      # pick the highest rung below 80 percent of a smoothed throughput estimate
    est = state["est"]
    ok = [i for i, (_, bw) in enumerate(LADDER) if bw <= 0.8 * est]
    return ok[-1] if ok else 0

def buffer_rule(state):                          # map the buffer level to a rung: low buffer lowest, full buffer highest
    b = state["buf"]
    if b < 4: return 0
    if b < 8: return 1
    return 2

def run(rule):
    c = http.client.HTTPConnection(HOST, PORT); buf, est, rebuf, stall_start = 0.0, LADDER[0][1], 0.0, None
    playing, picks, t0 = False, [], time.time()
    for n in range(NSEG):
        i = rule({"est": est, "buf": buf}); name = LADDER[i][0]; picks.append(i)
        t = time.time(); c.request("GET", "/%s/seg%03d.ts" % (name, n)); r = c.getresponse(); size = len(r.read()); dt = time.time() - t
        est = 0.5 * est + 0.5 * (8 * size / dt) if n else 8 * size / dt
        if playing:
            if dt > buf: rebuf += dt - buf; buf = 0.0
            else: buf -= dt
        buf += SEG
        if not playing and buf >= STARTBUF: playing = True
        if buf > MAXBUF:                         # the player stops fetching when the buffer is full
            time.sleep(buf - MAXBUF); buf = MAXBUF
    avg = sum(LADDER[i][1] for i in picks) / len(picks) / 1e3
    sw = sum(1 for a, b in zip(picks, picks[1:]) if a != b)
    print("%-10s rungs=%s  avg=%4.0f kbit/s  switches=%d  rebuffer=%.1f s" % (rule.__name__, "".join(str(i) for i in picks), avg, sw, rebuf))
run({"throughput": throughput_rule, "buffer": buffer_rule}[sys.argv[1]])
```

The link rate follows a schedule during each run, which makes the test a stress: 3 Mbit/s for 20 seconds, 0.4 Mbit/s for the next 20 (below the middle rung, just above the lowest), then 2 Mbit/s. The digits are the rung picked for each of the 30 segments (0 = 330 kbit/s, 1 = 830, 2 = 1600):

```text
throughput_rule rungs=022222222222222211000000111112  avg=1124 kbit/s  switches=5  rebuffer=0.0 s
buffer_rule rungs=001112222222222221000101112222  avg=1141 kbit/s  switches=8  rebuffer=0.0 s
```

Reading the result without over-reading it: both rules reached the top rung within a few segments, both fell to the bottom rung when the link dropped, and neither stalled because the 12-second buffer absorbed the transition. The buffer rule switched more often (8 switches against 5) and ended with a slightly higher average (1141 against 1124 kbit/s). **This is a single run on one trace, a demonstration of the mechanics and not a benchmark of the two rules.** What the literature adds (from memory, check before quoting): throughput estimates are noisy on shared and on-off traffic, and buffer-based rules avoid depending on them but need care at startup; real players mix both, smooth switching to avoid visible flicker, and tune for the metrics below.

How a player is graded (the **quality of experience** metrics): **startup time**, **rebuffering** (time and count of stalls), **average bitrate**, **bitrate switches** (flicker), and a combination of them. A good answer picks the metric that the business cares about, and notes that they trade off: stalls are the worst experience, so a conservative rule gives up bitrate to avoid them.

Streaming details to mention: segment duration trades latency against efficiency (shorter segments start faster and adapt faster but cost more requests and lose compression efficiency); live streaming adds the playlist updating and an end-to-end latency budget; low-latency variants use partial segments and chunked transfer. Because every request is a cacheable HTTP object, **segments are what the CDN caches**, and a live event is a stampede by design (section 4).

---

## 7. Congestion control

Everything above rides on TCP (or QUIC), whose congestion control decides how fast it sends. The classic design is **AIMD**: increase the rate by a constant each round trip, and halve it on a congestion signal. Chiu and Jain showed why: only additive increase with multiplicative decrease converges to a *fair and efficient* point. The model runs two flows that start unequal on a shared link, with three rules, and prints Jain's fairness index (1.0 is perfectly fair):

```python
# aimd.py: why additive increase, multiplicative decrease converges to a fair share (Chiu and Jain), and why RTT matters
def run(inc, dec, x1, x2, cap=100.0, steps=400):
    for _ in range(steps):
        if x1 + x2 > cap: x1, x2 = dec(x1), dec(x2)        # both see the congestion signal
        else: x1, x2 = inc(x1), inc(x2)
    return x1, x2
jain = lambda a, b: (a + b) ** 2 / (2 * (a * a + b * b))
rules = {"AIAD (add 1, subtract 1)": (lambda x: x + 1, lambda x: max(x - 1, 0.1)),
         "MIMD (x1.05, x0.5)": (lambda x: x * 1.05, lambda x: x * 0.5),
         "AIMD (add 1, x0.5)": (lambda x: x + 1, lambda x: x * 0.5)}
print("two flows start at 5 and 80 on a 100-unit link; after 400 rounds:")
for name, (i, d) in rules.items():
    a, b = run(i, d, 5.0, 80.0); print("%-26s flow1=%6.1f flow2=%6.1f  Jain fairness=%.3f" % (name, a, b, jain(a, b)))
def rtt_run(rtt1, rtt2, cap=100.0, ticks=200000):      # one tick = 1 ms: a flow adds 1 unit per its own RTT and halves on a shared loss
    x1, x2, acc1, acc2 = 10.0, 10.0, 0, 0; tot1 = tot2 = 0.0
    for t in range(ticks):
        acc1 += 1; acc2 += 1
        if acc1 >= rtt1: x1 += 1; acc1 = 0
        if acc2 >= rtt2: x2 += 1; acc2 = 0
        if x1 + x2 > cap: x1 *= 0.5; x2 *= 0.5
        if t > ticks // 2: tot1 += x1; tot2 += x2
    return tot1 / tot2
print("AIMD with RTT 20 ms against 80 ms: the short-RTT flow gets %.1f times the share" % rtt_run(20, 80))
```

```text
two flows start at 5 and 80 on a 100-unit link; after 400 rounds:
AIAD (add 1, subtract 1)   flow1=  13.0 flow2=  88.0  Jain fairness=0.645
MIMD (x1.05, x0.5)         flow1=   3.0 flow2=  47.7  Jain fairness=0.562
AIMD (add 1, x0.5)         flow1=  26.0 flow2=  26.0  Jain fairness=1.000
AIMD with RTT 20 ms against 80 ms: the short-RTT flow gets 4.0 times the share
```

Only AIMD equalises the two flows. Additive steps keep the *difference* between flows while the total rises, and multiplicative decreases shrink the difference, so each cycle brings them closer. The second result is the RTT effect: with the same rule, the flow whose round trip is four times shorter gets four times the throughput, because it gets four times as many increase steps. **Throughput under AIMD is inversely proportional to RTT**, which is why long-distance flows are at a disadvantage on a shared bottleneck.

**What differs between algorithms** (from memory, with the BBR points from the paper the search returned):

- **Reno** is AIMD with loss as the signal. **CUBIC** (the Linux default) grows its window along a cubic curve independent of RTT and still treats loss as the signal.
- Loss-based schemes **fill the buffer** until it overflows. A big buffer then adds queuing delay (**bufferbloat**), a small one causes loss that wrongly cuts throughput.
- **BBR** estimates the bottleneck bandwidth and the minimum round-trip time, and paces at the estimated rate with about one bandwidth-delay product in flight, aiming to keep the pipe full and the queue empty.

The lab: the same bottleneck (20 Mbit/s token bucket) with a shallow buffer and with a deep one, and one run with 1 percent random loss (emulated with an `nft` rule), 8 seconds each, with the algorithm chosen per connection by `iperf3 -C`:

```text
#!/bin/bash
# cc_run.sh <algo> <buffer_bytes> <loss%>: one 8-second iperf3 run, client to server, through a 20 Mbit/s token-bucket bottleneck
algo=$1; lim=$2; loss=$3
ip netns exec n26c tc qdisc replace dev vc root tbf rate 20mbit burst 32kb limit $lim
ip netns exec n26c nft delete table ip t 2>/dev/null
if [ "$loss" != "0" ]; then ip netns exec n26c nft add table ip t; ip netns exec n26c nft 'add chain ip t o { type filter hook output priority 0; }'; ip netns exec n26c nft add rule ip t o meta l4proto tcp numgen random mod 100 \< $loss drop; fi
pkill iperf3; ip netns exec n26s iperf3 -s -D >/dev/null 2>&1; sleep 0.5
ip netns exec n26c iperf3 -c 10.26.0.1 -t 8 -C $algo -J 2>/dev/null | python3 -c '
import json,sys
j=json.load(sys.stdin); e=j["end"]; s=e["streams"][0]["sender"]
print("%-6s buffer=%-8s loss=%-3s goodput=%5.1f Mbit/s  retransmits=%-5d mean_rtt=%6.1f ms" % (sys.argv[1], sys.argv[2], sys.argv[3]+"%", e["sum_received"]["bits_per_second"]/1e6, s["retransmits"], s.get("mean_rtt", 0)/1000))' $algo $lim $loss
ip netns exec n26c nft delete table ip t 2>/dev/null
```

```text
cubic  buffer=30000    loss=0%  goodput= 19.1 Mbit/s  retransmits=0     mean_rtt=   8.5 ms
bbr    buffer=30000    loss=0%  goodput= 19.1 Mbit/s  retransmits=138   mean_rtt=   8.6 ms
reno   buffer=30000    loss=0%  goodput= 19.1 Mbit/s  retransmits=0     mean_rtt=  10.9 ms
cubic  buffer=1000000  loss=0%  goodput= 19.2 Mbit/s  retransmits=0     mean_rtt=  48.3 ms
bbr    buffer=1000000  loss=0%  goodput= 19.1 Mbit/s  retransmits=0     mean_rtt=   8.8 ms
reno   buffer=1000000  loss=0%  goodput= 19.1 Mbit/s  retransmits=0     mean_rtt=  49.1 ms
cubic  buffer=100000   loss=1%  goodput= 19.1 Mbit/s  retransmits=10    mean_rtt=  27.2 ms
bbr    buffer=100000   loss=1%  goodput= 19.1 Mbit/s  retransmits=1627  mean_rtt=   7.8 ms
reno   buffer=100000   loss=1%  goodput= 19.1 Mbit/s  retransmits=78    mean_rtt=  23.7 ms
```

What the measurements show: all three algorithms fill the 20 Mbit/s pipe (about 19 Mbit/s of goodput). **The difference is the queue.** With the 1 MB buffer, CUBIC and Reno held the average round trip at about 48 and 49 ms while BBR held it at about 9 ms: the loss-based algorithms built a standing queue and BBR did not. In the shallow case BBR retransmitted 138 packets and CUBIC and Reno none, the cost of its probing against a small buffer, and with 1 percent random loss BBR retransmitted 1,627 packets against 10 for CUBIC and 78 for Reno while all three still reached the link rate: BBR does not back off on loss, which is its strength on lossy long paths and its cost in retransmissions. The numbers move a little from run to run (an earlier run gave 153 and 307 retransmissions in two of these cases), so quote the pattern and not the digits. What this lab **cannot** show: all the results have near-zero propagation delay (the kernel has no `netem`, so no delay could be added), and with 1 percent loss every algorithm still reached the link rate because the round trips were so short and recovery so quick. BBR's reported advantage under loss on long paths (the paper reports it staying near link speed up to about 5 percent loss on high-latency links, where CUBIC collapses) needs a high bandwidth-delay product, and was not reproduced here.

For streaming, the interplay matters: a player fetching segments creates **on-off traffic** (download a burst, idle, repeat), so the throughput it measures is the transport's behaviour on a short flow, not the capacity of the link. That is one reason a throughput rule can mis-estimate and a buffer rule is attractive.

---

## 8. Measurement

You cannot tune a CDN or a player you do not measure. The questions and the data:

| Question | Measure | Where |
|---|---|---|
| Is the cache effective? | Hit ratio by bytes and by requests, by content class; origin offload | Edge and mid-tier logs |
| Are users close? | Time to first byte, connect time, by client network and region | Real-user monitoring and synthetic probes |
| Is the tail bad? | **Percentiles** (p50, p95, p99), not averages | Any latency data |
| Is video good? | Startup time, rebuffer ratio, average bitrate, switches, failures | Player telemetry |
| Is the origin safe? | Origin request rate, requests per object, error rate, collapsed-request count | Origin and shield |
| Is routing right? | Share of traffic served from the best edge, anycast catchment | Edge logs plus routing data |

Two cautions: **bytes and requests give different hit ratios** (a few large objects dominate bytes), and **averages hide the tail** that users complain about. Reading list for depth (titles from memory, check before relying on them): Saltzer, Reed and Clark, "End-to-End Arguments in System Design"; Clark, "The Design Philosophy of the DARPA Internet Protocols"; Chiu and Jain on fairness; the BBR article in ACM Queue (fetched below); the Akamai consistent hashing paper (Karger and others); and a buffer-based adaptation paper from the Netflix work (Huang and others).

---

## 9. Common mistakes

- **"TCP guarantees the data is correct."** It guarantees delivery between two hops of one connection; an end-to-end check is what verifies the object.
- **Confusing `no-cache` with `no-store`.**
- **No request coalescing,** so a popular miss becomes an origin outage.
- **Caching with `Vary: User-Agent` or per-user cookies in the key,** which collapses the hit ratio.
- **Reporting only request hit ratio** when the question is about bandwidth.
- **Hashing by modulo,** so a server change reshuffles the cache.
- **Judging an ABR rule by one run,** or by bitrate alone.
- **Treating buffers as free.** Deep buffers under loss-based congestion control add latency.
- **Assuming anycast picks the lowest-latency edge.** It follows routing policy.

---

## 10. Interview questions

**Q1. State the end-to-end argument and give an example.**
A function that needs endpoint knowledge to be correct must be implemented at the endpoints; the network can only help performance. Example: a file hash check catches corruption inside a relay that TCP never saw.

**Q2. What is fate-sharing?**
Keep connection state in the endpoints so it is lost only when an endpoint fails, not when a router does.

**Q3. Where does the real Internet depart from end-to-end?**
NATs, firewalls, proxies and CDNs keep state or terminate connections in the middle, and middleboxes make protocol changes hard; QUIC's encrypted headers respond to that.

**Q4. Why a mid-tier cache?**
It collapses the misses of many edges into one request to the origin, protecting it and raising the effective hit ratio.

**Q5. Compare DNS-based routing and anycast for a CDN.**
DNS gives control by load and location but sees the resolver and caches answers. Anycast is simple and fails over fast but follows BGP and can move a client mid-connection.

**Q6. `no-cache` versus `no-store`?**
`no-cache` stores but revalidates before reuse; `no-store` forbids storing.

**Q7. What happens when a cached object expires?**
The cache revalidates with `If-None-Match`; a 304 refreshes it without the body. In the lab one refresh cost one 304.

**Q8. What is a cache stampede and how is it prevented?**
Many simultaneous misses for one object hit the origin. Request coalescing (the lab went from 40 origin requests to 1), a shield tier, and serving stale while refreshing.

**Q9. When should a cache serve stale on error?**
For static content where availability matters more than freshness; not for prices or inventory. Set it per content class.

**Q10. Why does `Vary` matter for hit ratio?**
Each distinct value of a varied header is a separate cached copy; a high-cardinality header like User-Agent destroys sharing.

**Q11. How does hit ratio depend on cache size?**
Steeply at first and then flattening, set by how skewed the popularity is: in the model, 1 percent of the catalogue served 58 percent of requests at alpha 1.1 and 9 percent at alpha 0.7.

**Q12. Why rendezvous or consistent hashing instead of modulo?**
Removing one server should move only its objects; modulo moved 17,464 of 20,000 in the test, rendezvous moved the 2,401 that were on the removed server.

**Q13. What does an HLS master playlist contain?**
Variants with `BANDWIDTH` (and optional resolution and codecs), each pointing to a media playlist that lists segments with `EXTINF` durations.

**Q14. Throughput-based versus buffer-based adaptation?**
Throughput rules pick a rung from a smoothed bandwidth estimate; buffer rules map buffer level to a rung. The first reacts fast but depends on a noisy estimate, the second avoids the estimate but needs care at startup and can switch more.

**Q15. What metrics grade a streaming player?**
Startup time, rebuffering, average bitrate and switches; they trade off, and stalls hurt most.

**Q16. Why does AIMD converge to fairness?**
Additive increase keeps the difference between flows and multiplicative decrease shrinks it, so each cycle narrows the gap; AIAD and MIMD do not (the model's fairness index was 1.0 for AIMD and below 0.65 for the others).

**Q17. Why do short-RTT flows win?**
They get more increase steps per second, so throughput under AIMD scales as 1 over RTT (4 to 1 in the model for a 4 to 1 RTT ratio).

**Q18. What is bufferbloat?**
Excess queuing delay from deep buffers filled by loss-based congestion control. In the lab, CUBIC and Reno held about 48 to 49 ms against about 9 ms for BBR through a deep buffer.

**Q19. How does BBR differ from CUBIC?**
It estimates bottleneck bandwidth and minimum RTT and paces at that rate to keep the queue short, where CUBIC grows until loss. BBR can retransmit more against small buffers, as in the shallow-buffer run.

**Q20. How do you measure a CDN?**
Hit ratio by bytes and requests, origin offload, time to first byte and tail percentiles by region, and for video the quality metrics.

---

## 11. Scenarios and design questions

**S1. "Design a CDN for a video service."**
*Where to practise:* the edge and origin labs here, and the NET 13 anycast material.
*Approach:* edge, mid-tier and origin; routing by DNS or anycast plus load-aware server choice; consistent placement with hot-object replication; coalescing and stale-while-revalidate; capacity from the hit-ratio curve; telemetry.

**S2. "A new episode launches and the origin falls over."**
*Where to practise:* the stampede experiment in section 4.
*Approach:* pre-warm the cache, enable request coalescing and a shield tier, serve stale, rate-limit the origin, and watch collapsed-request counts.

**S3. "Hit ratio dropped after a release."**
*Where to practise:* `curl -D -` against a caching proxy while changing request headers.
*Approach:* look at cache-key changes (`Vary`, query strings, cookies), TTL changes and eviction, compare bytes against requests.

**S4. "Videos start slowly and stall on mobile."**
*Where to practise:* the player in section 6 with a different rate schedule.
*Approach:* startup rung and buffer target, segment duration, ladder spacing, throughput-estimate smoothing, and CDN time to first byte on mobile networks.

**S5. "Pick the congestion control for a data-centre service and for a long-haul transfer."**
*Where to practise:* `iperf3 -C` runs as in section 7; the BBR article.
*Approach:* match the algorithm to the path (buffers, loss, RTT), measure latency under load as well as throughput, and be explicit about what a test without delay cannot show.

**S6. "Two services share a link and one is starved."**
*Where to practise:* the AIMD model with different RTTs.
*Approach:* RTT unfairness, different congestion control algorithms sharing a queue, and per-flow fairness through scheduling (see NET 14).

**S7. "Explain why TCP's checksum is not enough for a backup system."**
*Where to practise:* the end-to-end check in section 1.
*Approach:* hops and buffers can corrupt data after the checksum; store and verify a strong hash end to end, and re-verify at rest.

---

## 12. Strong answers (outlines)

**S1.** (1) Tiers; (2) routing; (3) placement; (4) coalescing and stale; (5) capacity; (6) telemetry.
**S2.** (1) Pre-warm; (2) coalescing and shield; (3) stale; (4) origin protection.
**S3.** (1) Cache key; (2) TTL; (3) eviction; (4) bytes against requests.
**S4.** (1) Startup; (2) ladder and segments; (3) estimator; (4) CDN latency.
**S5.** (1) Path properties; (2) measure latency under load; (3) limits of the test.
**S6.** (1) RTT; (2) algorithm mix; (3) scheduling.
**S7.** (1) Corruption after the checksum; (2) hash end to end; (3) re-verify.

---

## 13. Cheat sheet, sources and caveats

| Topic | Say this |
|---|---|
| End-to-end | Put the function where the knowledge is; the network only helps performance |
| Fate-sharing | State in the endpoints |
| CDN | Edge, mid-tier shield, origin; DNS or anycast routing |
| Freshness | `max-age`, revalidate with `ETag` and 304; `no-cache` is not `no-store` |
| Stampede | Coalesce requests, shield, serve stale |
| Hit ratio | Steep then flat; set by popularity skew |
| Placement | Rendezvous or consistent hashing, replicate hot objects |
| HLS | Master and media playlists, segments, a ladder |
| ABR | Throughput rule or buffer rule; judge by startup, stalls, bitrate, switches |
| AIMD | Converges to fair; throughput is proportional to 1 over RTT |
| BBR | Bandwidth and min RTT, short queue; CUBIC fills buffers |

**Run fresh in this VM** (nginx, `ffmpeg` 6.1, `iperf3`, `tc` token bucket, `nft`, Python 3): the failing-relay file transfer; the caching edge in front of the slow origin (miss, hit, stale, update, 304 revalidation, the 40-request stampede with and without coalescing, stale served with the origin stopped); HLS encoding and delivery over a shaped link to the two player rules; the LRU and Zipf model (checked against a list-based LRU), the rendezvous placement test, and the AIMD fairness and RTT models; kernel CUBIC, BBR and Reno through the bottleneck. The output shown is from those runs.

**Fetched and read** (check the pages before quoting): RFC 1958 (end-to-end functions "at the fringes", fate-sharing, robustness, heterogeneity, scaling); RFC 9111 (freshness order, `no-store` against `no-cache`, `Vary`, validation and 304, the `Age` header); RFC 8216 (media and master playlists, `EXTINF`, `BANDWIDTH`, target duration); the BBR article in ACM Queue (the two estimates, the operating point, bufferbloat, probing gains, ProbeRTT, and the reported results).

**From memory** (check before quoting): the end-to-end argument paper's title and framing; fate-sharing's origin in Clark's paper; Chiu and Jain's fairness result; CUBIC's growth function; stale-if-error as a cache extension; EDNS client subnet; how real CDNs combine routing mechanisms; buffer-based adaptation literature and QoE metric definitions; the Zipf model's relevance to real catalogues; the reading list.

**Not run, and why:** the kernel here has no `netem`, so no added propagation delay: no long-haul, high bandwidth-delay-product or lossy-path behaviour was reproduced, and the loss run (1 percent) had round trips under a few milliseconds. The ABR comparison is one run on one trace. The caching edge is `nginx` against a Python origin, not a production CDN, with no geographic routing, anycast or real video catalogue. The hit-ratio curves come from a synthetic Zipf workload.

Earlier and later: [NET 03](03_tcp_udp_and_transport.md), [NET 08](08_application_protocols_dns_http_tls.md), [NET 13](13_load_balancing_proxies_and_anycast.md), [NET 14](14_queueing_qos_and_traffic_management.md), [NET 24](24_networking_coding_drills.md) and [NET 25](25_wan_and_service_provider_networking.md); the [networking plan](00_plan.md) lists what comes next.
