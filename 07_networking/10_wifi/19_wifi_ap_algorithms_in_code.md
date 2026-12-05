# WF 19: Wi-Fi AP algorithms in code: rate control, airtime fairness, channel selection, steering and OFDMA allocation

*Part of the [networking plan](../00_plan.md) · You need: [WF 03](03_wifi_mac.md) (the MAC, rate adaptation and the performance anomaly), [WF 05](05_wifi_roaming_and_radio_management.md) (roaming and radio management), [WF 06](06_wifi6_6e_7_features.md) (OFDMA and resource units) and [WF 10](10_linux_wireless_stack_and_openwrt.md) (where code runs in the Linux stack)*

Earlier Wi-Fi tutorials explain what an access point decides: which rate to send at, whose turn it is, which channel to use, when to push a client to another AP, how to split a channel among users. Wi-Fi software and firmware interviews go one step further and ask you to **write the decision**: "design a rate control algorithm", "how would you make airtime fair", "pick a channel from these survey numbers", "how do you stop a client from ping-ponging", "allocate resource units for these stations". A weak answer describes the feature. A strong answer states the inputs the code really has, the timescale it runs on, the objective it maximises, a short algorithm, how it fails, and how you would test it against something you know is right.

This tutorial writes each of those decisions as a short model and tests it: Minstrel-style rate control on a fading channel against fixed rates and an oracle; Minstrel's average in fixed-point C as firmware keeps it; a deficit scheduler that shares airtime instead of frames, checked against the equal-airtime formula; hostapd-style channel scoring and a many-AP channel planner checked against brute force; a roaming decision with and without hysteresis; and an OFDMA resource-unit allocator checked against exhaustive search. The channel, the radio and the clients are **models**, written for this tutorial and labelled as such. The VM has no radio, so no number here is a measurement of real Wi-Fi. Section 12 separates what is run, what is from sources, and what is from memory.

**By the end you can:**

- say where each AP algorithm runs (firmware, driver, mac80211, hostapd, a controller), on what timescale and with what inputs;
- write a Minstrel-style rate controller: per-rate success averages, throughput by airtime, sampling and a retry chain;
- keep such statistics in fixed point, and check the error against floating point;
- explain the performance anomaly and implement airtime fairness with a deficit scheduler, and say what it cannot fix;
- score channels from survey data as hostapd does, plan channels for many APs, and judge a heuristic against the optimum;
- design a steering decision that does not ping-pong, and name the mechanisms that move a client;
- enumerate the RU layouts of a 20 MHz channel, allocate them to stations, and say when OFDMA saves airtime and when it does not;
- test such algorithms with oracles, invariants and recorded traces.

---

## 1. Where the algorithms live

| Decision | Runs in | Timescale | Inputs it really has | Objective |
|---|---|---|---|---|
| **Rate control** | Firmware or MAC hardware on offload chips; mac80211 (`minstrel_ht`) on SoftMAC drivers | Per frame; statistics every 100 ms or so | ACK or block-ack results per rate, retries | Delivered bits per airtime |
| **Airtime fairness and queueing** | mac80211's per-station queues, or firmware | Per scheduling round | Airtime each frame used | Equal (or weighted) airtime, low queueing delay |
| **OFDMA and MU scheduling** | Firmware (tight per-PPDU deadlines) | Per PPDU | Queue sizes, per-station rates, buffer status reports | Bits per airtime, fairness, latency |
| **Channel and power** | hostapd ACS at start, or a controller's RRM | Minutes to hours | Survey busy time, noise, neighbour scans | Least interference, without churning clients |
| **Steering** | AP software or controller | Seconds | RSSI readings, load, client capabilities | Clients on a good AP and band, few disruptive moves |

Two constraints shape the code wherever it runs. **Per-frame decisions have a budget of microseconds** and often no floating point, so they use precomputed tables and integer arithmetic (section 3). And the AP **sees only its own side**: it knows what it sent and whether an acknowledgement came back, not the client's SNR or what the client will do next. Every algorithm below is an estimate from that evidence.

---

## 2. Rate control: a Minstrel-style controller

The transmitter cannot measure the channel directly, so the practical approach, Minstrel's (ported to mac80211 from MadWifi, per the kernel wiki), is **statistical**. Keep a success probability per rate as an exponentially weighted moving average, updated every 100 ms. Estimate each rate's throughput from that probability and the time one attempt takes. Send most frames using a **retry chain** built from the best-throughput rate, the second best, the most reliable rate and finally the lowest. Spend a small share of frames **sampling** other rates, so the statistics follow the channel. The kernel source shows the details the model copies: the average gives the old value a weight of 96 out of 128, and in the throughput estimate a probability below 10% counts as zero and one above 90% is capped at 90%.

The model below has eight HT rates on a channel whose SNR is good for 2 seconds, fades for 2 seconds and recovers for 2. Each rate succeeds with a probability that depends on the SNR (a logistic curve, a model). It is compared with fixed rates and with an **oracle** that knows the SNR and always picks the best rate:

```python
# minstrel.py: Minstrel-style rate control on a channel that fades and recovers, against fixed rates and an oracle
import math, random
RATES = [6.5, 13, 19.5, 26, 39, 52, 58.5, 65]           # HT MCS 0-7, 20 MHz, one stream, Mbit/s
NEED  = [2, 5, 9, 11, 15, 18, 20, 21]                    # SNR (dB) where each rate succeeds half the time (a model)
FRAME_BITS, OVERHEAD_US = 12000, 100                     # 1500-byte frame; preamble, SIFS, ACK and backoff lumped together
def p_ok(snr, i): return 1 / (1 + math.exp(-(snr - NEED[i])))
def airtime(i): return FRAME_BITS / RATES[i] + OVERHEAD_US       # microseconds per attempt
def snr_at(t_ms): return 24 if t_ms < 2000 else 10 if t_ms < 4000 else 20      # a fade from 2 s to 4 s

class Minstrel:
    def __init__(s, rnd): s.rnd, s.prob, s.att, s.ok, s.chain = rnd, [0.5] * 8, [0] * 8, [0] * 8, [0, 0, 0, 0]
    def tput(s, i): p = s.prob[i]; return 0 if p < 0.1 else min(p, 0.9) / airtime(i)   # as in mac80211: ignore below 10%, cap at 90%
    def update(s):                                        # every 100 ms: fold this period into the averages, rebuild the chain
        for i in range(8):
            if s.att[i]: s.prob[i] = 0.75 * s.prob[i] + 0.25 * s.ok[i] / s.att[i]        # EWMA weight 96/128 on the old value
            s.att[i] = s.ok[i] = 0
        by_tp = sorted(range(8), key=s.tput, reverse=True)
        s.chain = [by_tp[0], by_tp[1], max(range(8), key=lambda i: s.prob[i]), 0]   # best, second best, most reliable, lowest
    def send(s, snr):                                     # one frame: walk the retry chain, two attempts per entry
        chain = list(s.chain)
        if s.rnd.random() < 0.1: chain[0] = s.rnd.randrange(8)    # about 10 percent of frames sample another rate first
        us = 0
        for i in chain:
            for _ in range(2):
                us += airtime(i); s.att[i] += 1
                if s.rnd.random() < p_ok(snr, i): s.ok[i] += 1; return us, True
        return us, False

def run(policy, seconds=6, seed=1, show=False):
    rnd, t, bits, m = random.Random(seed), 0.0, 0, Minstrel(random.Random(seed + 1))
    marks = [1900_000, 3900_000, 5900_000]
    next_update = 100_000
    while t < seconds * 1e6:
        snr = snr_at(t / 1000)
        if policy == "minstrel":
            if t >= next_update:
                m.update(); next_update += 100_000
                if show and marks and t >= marks[0]:
                    print("  t=%.1f s  SNR %2d dB  retry chain (MCS): %s" % (t / 1e6, snr, m.chain)); marks.pop(0)
            us, ok = m.send(snr)
        else:
            i = policy if isinstance(policy, int) else max(range(8), key=lambda k: p_ok(snr, k) / airtime(k))
            us, ok = airtime(i), rnd.random() < p_ok(snr, i)
        t += us; bits += FRAME_BITS if ok else 0
    return bits / (seconds * 1e6)
print("goodput over 6 s (good 2 s, fade 2 s, recovery 2 s), Mbit/s")
for name, pol in [("fixed MCS 7", 7), ("fixed MCS 3", 3), ("fixed MCS 0", 0), ("Minstrel-style", "minstrel"), ("oracle (knows the SNR)", "oracle")]:
    print("  %-24s %5.1f" % (name, run(pol)))
print("Minstrel-style over seeds 1-5: %s" % [round(run("minstrel", seed=k), 1) for k in range(1, 6)])
print("the retry chain near the end of each phase:")
run("minstrel", show=True)
```

```text
goodput over 6 s (good 2 s, fade 2 s, recovery 2 s), Mbit/s
  fixed MCS 7               17.2
  fixed MCS 3               16.1
  fixed MCS 0                6.2
  Minstrel-style            23.6
  oracle (knows the SNR)    28.1
Minstrel-style over seeds 1-5: [23.6, 23.5, 23.2, 23.4, 23.7]
the retry chain near the end of each phase:
  t=1.9 s  SNR 24 dB  retry chain (MCS): [7, 6, 1, 0]
  t=3.9 s  SNR 10 dB  retry chain (MCS): [2, 1, 0, 0]
  t=5.9 s  SNR 20 dB  retry chain (MCS): [5, 4, 0, 0]
```

Reading the result:

- **Every fixed rate loses somewhere.** MCS 7 is right in good conditions and collapses in the fade; MCS 0 never fails and never goes fast.
- **The Minstrel-style controller reached about 84% of the oracle** (23.6 against 28.1 Mbit/s), steadily across seeds (23.2 to 23.7). The gap is the price of not knowing the SNR: sampling frames that fail, and statistics that lag a change by a few 100 ms periods.
- **The retry chain follows the channel**: MCS 7 first in good conditions, MCS 2 in the fade, MCS 5 after recovery, with the lowest rate always last so a frame is rarely lost.
- **Throughput is by airtime, not by rate**: a rate is worth its success probability divided by the time one attempt takes, including the fixed overhead. Ranking by PHY rate alone overvalues fast rates when frames are short.

What production adds (from memory, check before quoting): `minstrel_ht` organises rates into groups (streams, width, guard interval) and samples between them; aggregation means one sample decides the fate of a whole A-MPDU, so sampling is rationed; many offload chips run rate control in firmware with the driver only reading statistics; and MU-MIMO and OFDMA need per-user rates chosen for a shared transmission.

---

## 3. Fixed point: the same average without floating point

Firmware on the radio's own processor often has no floating-point unit, and even where it has one, integer code is smaller and faster in the per-frame path. mac80211's Minstrel keeps probabilities as scaled integers and computes the average with integer arithmetic. A C version of that average, fed the same kind of success counts for 1000 periods, against the floating-point result:

```c
// ewma_fixed.c: Minstrel's probability average in integers, as firmware without an FPU would keep it
#include <stdio.h>
#include <stdint.h>
#include <math.h>
#define SCALE 12                                    // probabilities as fixed point: 1.0 == 1 << 12
#define FRAC(a, b) (((uint32_t)(a) << SCALE) / (b))
#define EWMA_LEVEL 96                               // weight of the old value, out of 128 (as in mac80211)
#define EWMA_DIV 128
static uint32_t ewma(uint32_t old, uint32_t cur) {
    int32_t diff = (int32_t)cur - (int32_t)old;
    return (uint32_t)((int32_t)old + (EWMA_DIV - EWMA_LEVEL) * diff / EWMA_DIV);
}
int main(void) {
    uint32_t p = FRAC(1, 2); double f = 0.5, worst = 0;
    unsigned seed = 1;
    for (int period = 0; period < 1000; period++) {                     // 1000 periods of 100 ms
        unsigned att = 20 + period % 7, ok = 0;
        for (unsigned i = 0; i < att; i++) { seed = seed * 1103515245u + 12345u; ok += ((seed >> 16) % 100) < (period < 500 ? 85u : 30u); }
        p = ewma(p, FRAC(ok, att)); f = 0.75 * f + 0.25 * (double)ok / att;
        double err = fabs((double)p / (1 << SCALE) - f); if (err > worst) worst = err;
        if (period == 499 || period == 999) printf("after %4d periods: integer %.4f, float %.4f\n", period + 1, (double)p / (1 << SCALE), f);
    }
    printf("largest difference over 1000 updates: %.5f (one step of the scale is %.5f)\n", worst, 1.0 / (1 << SCALE));
    return 0;
}
```

```text
after  500 periods: integer 0.8562, float 0.8564
after 1000 periods: integer 0.3223, float 0.3224
largest difference over 1000 updates: 0.00056 (one step of the scale is 0.00024)
```

The integer average stayed within 0.00056 of the floating-point one, about two steps of the 12-bit scale, and followed the change from 85% to 30% success without drifting. The interview points: choose the scale so the largest product does not overflow (here a difference under 4096 times a weight under 128), keep differences signed, and test the integer version against a floating-point reference over long runs, because truncation errors can build up.

---

## 4. Airtime fairness

The 802.11 MAC gives stations roughly **equal chances to transmit**, not equal time. A slow station's frames take far longer, so it holds most of the air and every station's throughput falls to roughly the slow one's: the **performance anomaly** (described in 2003, as the ATC 2017 paper recounts). That paper's fix, now in the Linux kernel, has two parts: per-station queues that remove bufferbloat at the Wi-Fi hop, and a **deficit-based airtime scheduler** at the AP that needs no client changes.

The model: four stations at 400, 300, 200 and 6.5 Mbit/s, with downlink traffic always waiting. First one frame per station per turn, then a deficit round robin in which each station earns the same airtime credit per turn and pays each frame's airtime:

```python
# airtime.py: the performance anomaly, and a deficit scheduler that shares airtime instead of frames
STATIONS = {"laptop": 400.0, "phone": 300.0, "tablet": 200.0, "old-iot": 6.5}   # PHY rate each one uses, Mbit/s
FRAME_BITS, OVERHEAD_US = 12000, 60

def tx_us(rate): return FRAME_BITS / rate + OVERHEAD_US

def round_robin(total_us=10_000_000):                     # one frame per station per turn (what plain DCF tends to)
    used = {s: 0.0 for s in STATIONS}; frames = {s: 0 for s in STATIONS}; t = 0.0
    while t < total_us:
        for s, r in STATIONS.items():
            us = tx_us(r); used[s] += us; frames[s] += 1; t += us
    return used, frames, t

def airtime_drr(total_us=10_000_000, quantum=300.0):      # deficit round robin where the cost of a frame is its airtime
    used = {s: 0.0 for s in STATIONS}; frames = {s: 0 for s in STATIONS}; deficit = {s: 0.0 for s in STATIONS}; t = 0.0
    while t < total_us:
        for s, r in STATIONS.items():
            deficit[s] += quantum                         # each turn a station earns the same airtime credit
            while deficit[s] > 0:                         # send while it has credit; a slow frame can drive it negative
                us = tx_us(r); deficit[s] -= us; used[s] += us; frames[s] += 1; t += us
    return used, frames, t

for name, f in [("one frame per turn", round_robin), ("airtime deficit round robin", airtime_drr)]:
    used, frames, t = f()
    print(name)
    for s in STATIONS:
        print("  %-8s %6.1f Mbit/s  airtime %5.1f%%" % (s, frames[s] * FRAME_BITS / t, 100 * used[s] / t))
    print("  total    %6.1f Mbit/s" % (sum(frames.values()) * FRAME_BITS / t))
# check: with equal airtime each station should get (its rate, after overhead) / number of stations
expect = {s: FRAME_BITS / tx_us(r) / len(STATIONS) for s, r in STATIONS.items()}
used, frames, t = airtime_drr()
worst = max(abs(frames[s] * FRAME_BITS / t - expect[s]) / expect[s] for s in STATIONS)
print("airtime scheduler against the equal-airtime formula: largest error %.2f%%" % (100 * worst))
```

```text
one frame per turn
  laptop      5.4 Mbit/s  airtime   4.1%
  phone       5.4 Mbit/s  airtime   4.5%
  tablet      5.4 Mbit/s  airtime   5.4%
  old-iot     5.4 Mbit/s  airtime  86.0%
  total      21.7 Mbit/s
airtime deficit round robin
  laptop     33.3 Mbit/s  airtime  25.0%
  phone      30.0 Mbit/s  airtime  25.0%
  tablet     25.0 Mbit/s  airtime  25.0%
  old-iot     1.6 Mbit/s  airtime  25.0%
  total      89.9 Mbit/s
airtime scheduler against the equal-airtime formula: largest error 0.03%
```

- With one frame per turn, **every station got 5.4 Mbit/s and the 6.5 Mbit/s device held 86% of the air.** That is the anomaly: the 400 Mbit/s laptop is paced by an IoT sensor.
- With the airtime scheduler, **each station held 25% of the air**, the fast stations got close to a quarter of their rate, the slow one 1.6 Mbit/s, and the total rose from 21.7 to 89.9 Mbit/s. The result matched the equal-airtime formula within 0.03%.
- The slow station is not starved: it gets exactly its share of time. That is the fairness argument to make: **equal time is fair**, because time is the shared resource.

What it cannot fix, and what to say about it:

- **Uplink**: the AP schedules only what it sends. Clients contend for the uplink themselves; with Wi-Fi 6 the AP can schedule uplink through **trigger frames** (OFDMA, section 7), but not legacy clients.
- **Weights**: products expose airtime policies per SSID or per client class (guest at 20%, say), which is the same scheduler with unequal credits.
- **Latency**: the scheduler decides whose turn it is; queue management (the ATC paper's first part) keeps each station's queue short, so a turn does not mean waiting behind seconds of buffered data.

---

## 5. Channel selection

### 5.1 One AP: scoring channels from a survey

hostapd's automatic channel selection, as its documentation and source comments describe it, collects **survey data** per channel (time on the channel, busy time, own transmit time, noise floor) and computes an **interference factor**: the busy share of the time not spent transmitting, multiplied by a factor that grows with the channel's noise floor relative to the lowest noise floor seen in the band. A wide channel is scored as the sum over the 20 MHz channels it covers. The model applies that form (current hostapd differs in detail; check the source before quoting the formula):

```python
# acs.py: (1) one AP scores channels from survey data; (2) a planner gives many APs channels, checked against brute force
import itertools, random
# (1) the survey form described for hostapd's ACS: busy share of the time not spent transmitting, scaled up by a noisy floor
SURVEY = {  # channel: (active ms, busy ms, own tx ms, noise floor dBm)
    36: (200, 120, 10, -95), 40: (200, 30, 0, -95), 44: (200, 35, 0, -90), 48: (200, 25, 0, -95),
    149: (200, 60, 0, -96), 153: (200, 20, 0, -96), 157: (200, 22, 0, -96), 161: (200, 90, 0, -96)}
min_nf = min(v[3] for v in SURVEY.values())
def factor(ch):
    active, busy, tx, nf = SURVEY[ch]
    return (busy - tx) / (active - tx) * 2 ** (nf - min_nf)
print("survey interference factor per 20 MHz channel (lower is better):")
print("  " + "  ".join("%d:%.2f" % (c, factor(c)) for c in SURVEY))
for width, groups in [(20, [[c] for c in SURVEY]), (40, [[36, 40], [44, 48], [149, 153], [157, 161]]), (80, [[36, 40, 44, 48], [149, 153, 157, 161]])]:
    best = min(groups, key=lambda g: sum(factor(c) for c in g))      # a wide channel pays for every 20 MHz it covers
    print("  best %d MHz choice: %s (sum %.2f)" % (width, best, sum(factor(c) for c in best)))

# (2) planning: APs that hear each other should not share a channel; weight = how loudly they hear each other
def building(n, seed):
    rnd = random.Random(seed); pos = [(rnd.uniform(0, 60), rnd.uniform(0, 30)) for _ in range(n)]
    w = {}
    for i, j in itertools.combinations(range(n), 2):
        d = max(3.0, ((pos[i][0] - pos[j][0]) ** 2 + (pos[i][1] - pos[j][1]) ** 2) ** 0.5)
        if d < 35: w[(i, j)] = (10 / d) ** 3.5         # received power falls off with distance (a path-loss exponent of 3.5)
    return w
def cost(assign, w): return sum(x for (i, j), x in w.items() if assign[i] == assign[j])
def greedy(n, w, chans):                               # most-interfered AP first, each takes its cheapest channel now
    load = {i: sum(x for (a, b), x in w.items() if i in (a, b)) for i in range(n)}
    assign = {}
    for i in sorted(range(n), key=lambda k: -load[k]):
        assign[i] = min(chans, key=lambda c: sum(x for (a, b), x in w.items() if i in (a, b) and assign.get(b if a == i else a) == c))
    return assign
def improve(assign, w, chans):                          # then move single APs while that lowers the total
    changed = True
    while changed:
        changed = False
        for i in assign:
            for c in chans:
                trial = dict(assign); trial[i] = c
                if cost(trial, w) < cost(assign, w) - 1e-12: assign, changed = trial, True
    return assign
def brute(n, w, chans): return min((dict(enumerate(a)) for a in itertools.product(chans, repeat=n)), key=lambda a: cost(a, w))
chans, n = [1, 6, 11], 10
res = {"greedy": [], "greedy + moves": []}
for seed in range(20):
    w = building(n, seed); best = cost(brute(n, w, chans), w); g = greedy(n, w, chans)
    res["greedy"].append(cost(g, w) / best if best else 1.0)
    res["greedy + moves"].append(cost(improve(g, w, chans), w) / best if best else 1.0)
print("10 APs, channels 1/6/11, 20 random buildings: cost relative to the brute-force optimum (3^10 plans)")
for k, v in res.items():
    print("  %-15s optimal in %2d of 20, worst %.2fx, mean %.2fx" % (k, sum(1 for x in v if x < 1 + 1e-9), max(v), sum(v) / len(v)))
```

```text
survey interference factor per 20 MHz channel (lower is better):
  36:1.16  40:0.30  44:11.20  48:0.25  149:0.30  153:0.10  157:0.11  161:0.45
  best 20 MHz choice: [153] (sum 0.10)
  best 40 MHz choice: [149, 153] (sum 0.40)
  best 80 MHz choice: [149, 153, 157, 161] (sum 0.96)
10 APs, channels 1/6/11, 20 random buildings: cost relative to the brute-force optimum (3^10 plans)
  greedy          optimal in  4 of 20, worst 1.46x, mean 1.11x
  greedy + moves  optimal in  4 of 20, worst 1.28x, mean 1.07x
```

- Channel 36 was busy 55% of the time and scored 1.16; channel 44 was busy only 17% but had a noise floor 6 dB above the band's best, and **scored 11.2**: the noise term is a power of two per dB, so a noisy channel is avoided hard.
- The best 80 MHz block was the upper one: **a wide channel inherits every 20 MHz piece's interference**, which is why ACS for 80 or 160 MHz often lands where a 20 MHz choice would not.

### 5.2 Many APs: a channel plan

A controller (or a cloud RRM service) assigns channels to all APs so that APs that hear each other loudly do not share one. That is a weighted graph colouring problem and is hard in general (NP-hard), so products use heuristics. The model places 10 APs in a 60 by 30 m building, weights each pair by how loudly they hear each other, and compares a greedy assignment (most-interfered AP first, each takes its cheapest channel), the same greedy plus single-AP moves, and the **brute-force optimum over all 3^10 plans**:

- greedy alone was optimal in 4 of 20 buildings, worst 1.46 times the optimum, mean 1.11 times;
- adding single-AP moves cut the worst to 1.28 times and the mean to 1.07 times.

At 10 APs brute force is possible, which is exactly why it is the test: the heuristic that will run on 500 APs is judged on cases where the true answer is known. Operational rules matter as much as the optimiser: every channel change disconnects or disrupts clients (channel switch announcements help clients that support them), so a planner changes channels rarely, only for a clear gain, and avoids DFS channels for APs that cannot tolerate a radar-forced move.

---

## 6. Steering

Moving a client to a better AP (or band) is valuable only if it is rare and right. The AP sees noisy RSSI readings: shadowing alone moves them by several dB from one reading to the next. The model walks a client from one AP to another over 60 seconds, with a reading every 100 ms carrying 4 dB of noise, and compares two policies:

```python
# steering.py: when should a client be moved to the other AP? A walk between two APs with noisy RSSI readings
import math, random
def rssi(d, rnd): return -40 - 35 * math.log10(max(d, 1)) + rnd.gauss(0, 4)     # path loss plus 4 dB of shadowing noise
def walk(policy, seed):
    rnd, serving, roams, weak, last_roam = random.Random(seed), 0, 0, 0, -99.0
    for k in range(600):                          # 60 s, a reading every 100 ms; the client walks from AP 0 (x=0) to AP 1 (x=30 m)
        t, x = k / 10, 30 * k / 600
        r = [rssi(x, rnd), rssi(30 - x, rnd)]
        other = 1 - serving
        if policy == "stronger":                  # move whenever the other AP reads stronger
            move = r[other] > r[serving]
        else:                                     # move only if weak here, clearly better there, and not moved in the last 3 s
            move = r[serving] < -70 and r[other] > r[serving] + 6 and t - last_roam > 3
        if move: serving, roams, last_roam = other, roams + 1, t
        weak += r[serving] < -75
    return roams, weak / 10
print("%-34s %8s %22s" % ("policy (mean of 20 walks)", "roams", "seconds below -75 dBm"))
for name, pol in [("move when the other is stronger", "stronger"), ("threshold, 6 dB margin, 3 s hold", "hysteresis")]:
    runs = [walk(pol, s) for s in range(20)]
    print("%-34s %8.1f %22.1f" % (name, sum(r[0] for r in runs) / 20, sum(r[1] for r in runs) / 20))
```

```text
policy (mean of 20 walks)             roams  seconds below -75 dBm
move when the other is stronger        60.7                   18.6
threshold, 6 dB margin, 3 s hold        3.7                   19.8
```

"Move whenever the other AP is stronger" roamed about **61 times in one walk**, nearly every time noise flipped the comparison, and each move costs a reassociation and lost packets ([WF 05](05_wifi_roaming_and_radio_management.md)). A threshold (only move when weak here), a **6 dB margin** (only to a clearly better AP) and a **3-second hold** cut it to about 4 moves, at the price of about one more second below -75 dBm. **Hysteresis and hold-down timers** are the standard answer, and the numbers to tune are the margin and the hold time.

How an AP actually moves a client, in order of politeness (from WF 05, and from memory for product details):

- **802.11k neighbour reports** tell the client where good APs are, so its own roam is faster.
- **802.11v BSS transition management** requests ask the client to move, optionally naming a target; well-behaved clients comply, others ignore it.
- **Band steering** by withholding probe responses on 2.4 GHz from dual-band clients, so they associate on 5 or 6 GHz.
- **Deauthentication** forces the issue and is the last resort: some clients penalise or blocklist an AP that kicks them.

---

## 7. OFDMA resource-unit allocation

With OFDMA ([WF 06](06_wifi6_6e_7_features.md)) the AP splits a PPDU into **resource units**. A 20 MHz HE channel carries at most nine 26-tone RUs, and also 52-, 106- and 242-tone RUs. The 242-tone RU is the whole channel, and the larger sizes exist for 40, 80 and 160 MHz. The allocator has to pick a **layout** (which RU sizes tile the channel) and **which station gets which RU**.

The model encodes the 20 MHz tiling rules: nine 26-tone slots, 52-tone RUs on fixed pairs, 106-tone RUs on the two halves, a centre slot that can only be a 26-tone RU, or the whole 242-tone channel. It counts the layouts, compares a greedy allocator with **exhaustive search** over layouts and assignments, and then asks when OFDMA is worth it at all:

```python
# ofdma.py: which RUs should a 20 MHz HE downlink use, and for whom? A greedy allocator checked against exhaustive search
import itertools, random
# A 20 MHz channel is 9 slots of 26 tones. Valid RUs: each 26-tone slot, 52-tone pairs (0-1, 2-3, 5-6, 7-8),
# 106-tone halves (0-3, 5-8), or the whole 242-tone channel. Slot 4, the centre, can only ever be a 26-tone RU.
DATA = {26: 24, 52: 48, 106: 102, 242: 234}            # data subcarriers per RU size
HALF = [[(26, 0), (26, 1), (26, 2), (26, 3)], [(52, 0), (26, 2), (26, 3)], [(26, 0), (26, 1), (52, 2)], [(52, 0), (52, 2)], [(106, 0)]]
def layouts():                                           # every way to tile the channel with RUs
    out = [[(242, 0)]]
    for left, right in itertools.product(HALF, HALF):
        out.append(left + [(26, 4)] + [(s, p + 5) for s, p in right])
        out.append(left + [(s, p + 5) for s, p in right])                # centre slot left empty
    return out
def capacity(size, bits_per_tone): return DATA[size] * bits_per_tone    # bits per symbol this station gets on that RU
def served(assign, queue, bpt):                                         # bits moved in one 100-symbol PPDU, capped by the queue
    got = {}
    for (size, _), sta in assign:
        if sta is not None: got[sta] = got.get(sta, 0) + capacity(size, bpt[sta]) * 100
    return sum(min(v, queue[s]) for s, v in got.items())
def exhaustive(queue, bpt):
    best = 0
    for lay in layouts():
        for who in itertools.product([None] + list(queue), repeat=len(lay)):
            if len([w for w in who if w is not None]) != len({w for w in who if w is not None}): continue   # one RU per station
            best = max(best, served(list(zip(lay, who)), queue, bpt))
    return best
def greedy(queue, bpt):                                   # size each station's need, then pick the layout that fits the most
    best = 0
    for lay in layouts():
        rus = sorted(lay, key=lambda r: -r[0]); stas = sorted(queue, key=lambda s: -min(queue[s], capacity(242, bpt[s]) * 100))
        best = max(best, served(list(zip(rus, stas + [None] * (len(rus) - len(stas)))), queue, bpt))
    return best
print("valid RU layouts in 20 MHz:", len(layouts()))
rnd, ratios = random.Random(7), []
for trial in range(30):
    stas = ["s%d" % i for i in range(rnd.randint(2, 4))]
    queue = {s: rnd.choice([800, 3000, 12000, 60000]) for s in stas}    # bits waiting: from a TCP ACK to a burst
    bpt = {s: rnd.choice([1, 2, 4, 6]) for s in stas}                   # bits per tone per symbol: BPSK 1/2 to 64-QAM 3/4, roughly
    ratios.append(greedy(queue, bpt) / exhaustive(queue, bpt))
print("greedy against exhaustive, 30 random cases with 2 to 4 stations: optimal in %d, worst %.2f, mean %.3f" % (sum(r > 0.9999 for r in ratios), min(ratios), sum(ratios) / len(ratios)))
# why OFDMA at all: eight stations each waiting for a small frame (about a TCP ACK), sent one by one or in one MU PPDU
SYMBOL_US, PREAMBLE_US, ACCESS_US = 13.6, 40, 60          # HE symbol with 0.8 us GI; preamble; contention and acknowledgement, lumped
bits, bpt, n = 800, 4, 8
su = n * (ACCESS_US + PREAMBLE_US + -(-bits // (234 * bpt)) * SYMBOL_US)          # each station alone on the whole channel
mu = ACCESS_US + PREAMBLE_US + 8 + -(-bits // (24 * bpt)) * SYMBOL_US             # one PPDU, eight 26-tone RUs (+8 us for HE-SIG-B, a guess)
print("8 stations x %d bits: one by one %.0f us, one OFDMA PPDU %.0f us (%.1fx less airtime)" % (bits, su, mu, su / mu))
bits = 60000
su = n * (ACCESS_US + PREAMBLE_US + -(-bits // (234 * bpt)) * SYMBOL_US)
mu = ACCESS_US + PREAMBLE_US + 8 + -(-bits // (24 * bpt)) * SYMBOL_US
print("8 stations x %d bits: one by one %.0f us, one OFDMA PPDU %.0f us (%.2fx)" % (bits, su, mu, su / mu))
```

```text
valid RU layouts in 20 MHz: 51
greedy against exhaustive, 30 random cases with 2 to 4 stations: optimal in 30, worst 1.00, mean 1.000
8 stations x 800 bits: one by one 909 us, one OFDMA PPDU 230 us (3.9x less airtime)
8 stations x 60000 bits: one by one 7872 us, one OFDMA PPDU 8608 us (0.91x)
```

- The tiling rules give **51 layouts**. Greedy (largest RU to the station with the most to send) **matched the exhaustive optimum in all 30 cases**. At 20 MHz with a few stations the problem is small, so that is the expected result. At 80 MHz there are up to 37 RUs and as many users, exhaustive search is impossible, and the allocator must run within each PPDU's deadline. That is why products use greedy allocators with fairness weights and limits on users per PPDU (from memory).
- **OFDMA pays when frames are small**. Eight stations with TCP-ACK-sized frames took 909 microseconds one at a time and 230 in one OFDMA PPDU, **3.9 times less airtime**, because the preamble and contention are paid once.
- **OFDMA can lose when frames are large**. Eight 60,000-bit frames took slightly longer in OFDMA (0.91 times). Eight 26-tone RUs carry 192 data tones against 234 for the whole channel, and the ninth RU was idle. The allocator must decide per PPDU whether to go multi-user.

The timing constants (symbol, preamble, access overhead, signalling) are a rough model, so use the ratios and not the microseconds.

---

## 8. Testing algorithms like these

The pattern in every section is the one to describe in an interview:

1. **An oracle or a formula**: the rate oracle that knows the SNR, the equal-airtime formula, brute-force channel plans, exhaustive RU search. Run the heuristic where the true answer is computable.
2. **Invariants**: airtime shares sum to 100%; a station never gets two RUs; no RU overlaps another; the retry chain always ends at the lowest rate.
3. **Seeds and distributions**: report results over many seeds (the Minstrel runs ranged 23.2 to 23.7), not one lucky run.
4. **Recorded traces**: replay real RSSI, survey and success logs from the field through the algorithm offline, so a change can be judged before it ships.
5. **Then the lab and the field** ([WF 09](09_wifi_testing.md)): conducted and over-the-air tests, then a canary rollout with telemetry.

---

## 9. Common mistakes

- **Ranking rates by PHY rate**, not by delivered bits per airtime.
- **Never sampling**, so rate control cannot find a better rate after the channel improves.
- **Floating point in a per-frame firmware path**, or fixed point without checking overflow and drift.
- **Equal frames instead of equal airtime**, which lets one slow client slow everyone.
- **Claiming airtime fairness fixes the uplink**, which the AP does not schedule for legacy clients.
- **Choosing a wide channel by its primary 20 MHz alone.**
- **Changing channels often** to chase small gains, disconnecting clients each time.
- **Steering on single RSSI readings**, which produces ping-pong.
- **Deauthenticating clients as the first steering tool.**
- **Using OFDMA for every PPDU**, including large single-user transfers where it costs airtime.
- **Judging a heuristic without an optimum or an oracle** to compare against.

---

## 10. Interview questions

**Q1. Design a rate control algorithm.**
Per-rate success averages from ACK results, throughput estimated as probability over attempt airtime, a retry chain (best, second, most reliable, lowest), a small share of frames sampling other rates, and statistics updated every 100 ms or so.

**Q2. Why not pick the rate from the RSSI?**
The transmitter does not know the receiver's SNR, interference differs at each end, and the success of a rate depends on more than signal strength. Statistics of real attempts measure what matters.

**Q3. Why does Minstrel sample, and what does it cost?**
Without sampling it cannot discover that a faster rate now works. Sampled frames sometimes fail, and with aggregation one sample risks a whole A-MPDU, so sampling is rationed.

**Q4. What is in the retry chain, and why end with the lowest rate?**
Best throughput, second best, most reliable, then the lowest rate as a last resort, so a frame that keeps failing is still likely to get through.

**Q5. How did the model's controller compare with an oracle?**
About 84% of the oracle's goodput (23.6 against 28.1 Mbit/s), above every fixed rate; the gap is sampling and statistics lag.

**Q6. How do you keep these statistics without floating point?**
Scaled integers (12 bits here), signed differences, an integer weighted average, overflow bounds checked, and a long-run comparison with a floating-point reference (0.00056 maximum difference here).

**Q7. What is the performance anomaly?**
Equal chances to transmit give a slow station most of the airtime, so every station's throughput falls towards the slowest; in the model all four got 5.4 Mbit/s and the slow one held 86% of the air.

**Q8. How do you implement airtime fairness?**
Per-station queues and a deficit round robin where each station earns equal airtime credit per round and pays each frame's airtime; the model gave each 25% and raised the total from 21.7 to 89.9 Mbit/s.

**Q9. Is giving the slow station 1.6 Mbit/s fair?**
Yes in airtime terms: it gets the same time as everyone; equal throughput would cost everyone else most of theirs.

**Q10. What can't AP airtime fairness fix?**
Uplink from clients that contend on their own, unless Wi-Fi 6 triggers schedule them; and queueing delay, which needs queue management too.

**Q11. How does hostapd's ACS score a channel?**
From survey data: the busy share of the time not spent transmitting, scaled up by the channel's noise floor relative to the band's lowest; wide channels sum the 20 MHz pieces.

**Q12. Why can a quiet channel score badly?**
A high noise floor: in the model a channel busy only 17% scored 11.2 because its noise was 6 dB above the best.

**Q13. How would you plan channels for 500 APs?**
A weighted interference graph from neighbour scans, a greedy assignment plus local moves, constraints (DFS, width), hysteresis against churn, and validation on small cases against brute force.

**Q14. How good was greedy channel planning against the optimum?**
Optimal in 4 of 20 buildings, mean 1.11 times the optimum; with single-AP moves, worst 1.28 and mean 1.07 times.

**Q15. How do you stop a client ping-ponging between APs?**
Require a weak current signal, a clear margin at the target (6 dB in the model) and a hold time between moves; roams fell from about 61 to 4 in the model.

**Q16. What are the ways to move a client?**
802.11k neighbour reports, 802.11v BSS transition requests, band steering by withholding probe responses, and deauthentication as a last resort.

**Q17. How many 26-tone RUs fit in 20 MHz, and what are the other sizes?**
Nine; 52, 106 and 242 tones in 20 MHz, and 484 and 996 for 40 and 80 MHz.

**Q18. When does OFDMA save airtime?**
With many small frames: in the model eight ACK-sized frames took 3.9 times less airtime in one MU PPDU. With large frames it can lose (0.91 times) because small RUs carry fewer data tones in total.

**Q19. How would you allocate RUs within a PPDU deadline at 80 MHz?**
A greedy allocator: candidate layouts, largest RUs to stations with the most to send weighted for fairness, a cap on users per PPDU, and a check that multi-user beats single-user for that PPDU.

**Q20. How do you test a scheduling or rate algorithm?**
Oracles and exact solutions on small cases, invariants, many seeds, replay of recorded field traces, then lab and canary deployment.

---

## 11. Scenarios and design questions

**S1. "Throughput collapses for everyone when one old device is busy."**
*Where to practise:* `airtime.py`, adding stations and rates.
*Approach:* identify the performance anomaly, check airtime per station from the AP's statistics, enable airtime fairness, raise minimum basic rates, and explain the uplink limit.

**S2. "Our rate control picks too low a rate after a microwave oven turns off."**
*Where to practise:* `minstrel.py` with an interference burst instead of a fade, and a lower sampling share.
*Approach:* sampling rate, average weight, update interval, statistics reset on large changes, and testing against an oracle.

**S3. "Design ACS for a home router with 2.4, 5 and 6 GHz."**
*Where to practise:* `acs.py` with your own survey numbers.
*Approach:* survey per band, width-aware scoring, DFS rules, a re-scan schedule with hysteresis, and keeping a working channel unless the gain is large.

**S4. "Plan channels for a 300-AP campus."**
*Where to practise:* the planner in `acs.py`, scaled up, and WF 17's design method.
*Approach:* interference graph, greedy plus moves, width and DFS constraints, change limits, validation by brute force on subsets.

**S5. "Clients keep hopping between two APs in a corridor."**
*Where to practise:* `steering.py`, with different margins and hold times.
*Approach:* thresholds, margin, hold-down, roaming aggressiveness on clients, and 11k/11v support.

**S6. "Implement Wi-Fi 6 downlink OFDMA scheduling."**
*Where to practise:* `ofdma.py`, extended to 40 MHz and a fairness weight.
*Approach:* the per-PPDU deadline, candidate layouts, greedy allocation, when to fall back to single-user, latency targets, and tests against exhaustive search on small cases.

**S7. "Port the rate control to firmware without an FPU."**
*Where to practise:* `ewma_fixed.c`.
*Approach:* scale choice, overflow bounds, signed arithmetic, lookup tables for airtime, and a long-run comparison with the floating-point version.

---

## 12. Strong answers (outlines)

**S1.** (1) Anomaly; (2) airtime per station; (3) airtime fairness; (4) basic rates; (5) uplink limits.
**S2.** (1) Sampling; (2) average weight and interval; (3) reset on change; (4) oracle test.
**S3.** (1) Survey; (2) width-aware score; (3) DFS; (4) hysteresis.
**S4.** (1) Graph; (2) greedy plus moves; (3) constraints; (4) change limits; (5) validation.
**S5.** (1) Threshold; (2) margin; (3) hold-down; (4) client side; (5) 11k/11v.
**S6.** (1) Deadline; (2) layouts; (3) greedy; (4) single-user fallback; (5) tests.
**S7.** (1) Scale; (2) overflow; (3) tables; (4) reference comparison.

---

## 13. Cheat sheet, sources and caveats

| Topic | Say this |
|---|---|
| Rate control | Success averages per rate, throughput by airtime, sampling, retry chain ending at the lowest rate |
| Minstrel numbers | Update every 100 ms, old value weighted 96/128, probability under 10% ignored, capped at 90% |
| Fixed point | Scaled integers, signed differences, overflow bounds, compare with float |
| Anomaly | Equal chances give the slow station the air |
| Airtime fairness | Deficit round robin on airtime; uplink needs triggers |
| ACS | Busy share scaled by noise floor; wide channels sum their pieces |
| Planning | Weighted graph colouring; greedy plus moves; judge against brute force on small cases |
| Steering | Threshold, margin, hold time; 11k, 11v, probe suppression, deauthentication last |
| RUs in 20 MHz | 9 x 26, 52, 106, 242 tones; 51 layouts under the model's rules |
| OFDMA | Wins with many small frames, can lose with large ones |

**Run fresh in this VM** (Python 3, gcc 13): the rate-control model with its oracle and seeds; the fixed-point average in C against floating point; the airtime model with its formula check; the survey scoring and the channel planner against brute force; the steering walk; the RU layout count, the greedy against exhaustive allocation, and the OFDMA airtime comparison. The output shown is from those runs. The channel, client and timing models are written for this tutorial, so the numbers show how the algorithms behave in the model, not what real Wi-Fi achieves.

**From search results, read in summary only** (check the pages before quoting): the kernel wiki and mac80211 source on Minstrel (port from MadWifi, the 100 ms update, the retry chain of best, second best and most reliable rates, the EWMA weight of 96 out of 128, the 10% and 90% bounds in the throughput estimate); the USENIX ATC 2017 paper "Ending the Anomaly" (bufferbloat and the anomaly as the two problems, a deficit-based airtime scheduler at the AP needing no client changes, implementation in Linux); the kernel wiki and hostapd source comments on survey-based ACS (busy, transmit and active time, noise floor relative to the band's minimum, summing for wide channels); RU references (nine 26-tone RUs in 20 MHz, the 52-, 106-, 242-, 484- and 996-tone sizes).

**From memory** (check before quoting): `minstrel_ht` rate groups; firmware rate control on offload chips; airtime policies per SSID; channel planning as NP-hard graph colouring and product heuristics; channel switch announcements and DFS behaviour; client reactions to 11v and deauthentication; the exact 20 MHz RU tiling and the allocation table; product OFDMA scheduling practice; the HE timing constants used in section 7.

**Not run, and why:** the VM has no radio and no `mac80211_hwsim`, so nothing here ran over the air or in mac80211; the algorithms run against models. No vendor firmware, controller or client behaviour was observed.

Earlier and later: [WF 03](03_wifi_mac.md), [WF 05](05_wifi_roaming_and_radio_management.md), [WF 06](06_wifi6_6e_7_features.md), [WF 09](09_wifi_testing.md), [WF 10](10_linux_wireless_stack_and_openwrt.md), [WF 16](16_wifi_interview_bank_and_troubleshooting.md) and [WF 17](17_wlan_design_and_capacity_planning.md); the [networking plan](../00_plan.md) lists what comes next.
