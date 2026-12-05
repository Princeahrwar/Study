# WF 20: IoT and cellular radios around the AP: Bluetooth LE, 802.15.4, Thread and Matter, private LTE and 5G, CBRS and coexistence

*Part of the [networking plan](../00_plan.md) · You need: [WF 02](02_wifi_phy.md) (channels and OFDM), [WF 03](03_wifi_mac.md) (CSMA/CA and contention), [WF 11](11_rf_fundamentals_and_link_budget.md) (dBm, link budget and receiver sensitivity), [WF 15](15_wifi_multicast_privacy_onboarding_and_interworking.md) (onboarding, Passpoint and interworking) and [WF 17](17_wlan_design_and_capacity_planning.md) (channel plans and capacity)*

An enterprise access point is rarely only a Wi-Fi radio now. Many carry a Bluetooth LE radio for asset tags and location, an 802.15.4 radio for Zigbee or Thread sensors, and sit in buildings that also run a private LTE or 5G network. Interviews for Wi-Fi platform and AP firmware roles therefore ask: "your AP has three radios in 2.4 GHz, how do they not destroy each other", "which Zigbee channel do you pick", "why can a Thread sensor sleep for a year", "when would you put in private 5G instead of Wi-Fi", "what is CBRS and who is allowed to transmit". A weak answer names the technologies. A strong answer places each one in the spectrum, says how its MAC gets the medium, quantifies what Wi-Fi traffic does to it, and explains how an AP arbitrates radios it holds in one box.

This tutorial builds four small models and tests them: a channel map of Bluetooth LE, 802.15.4 and Wi-Fi channels 1, 6 and 11 in 2.4 GHz; Bluetooth LE advertising and scanning, giving discovery time and battery life; 802.15.4 CSMA-CA frame loss under Wi-Fi load on an overlapping channel, a clear channel, and with packet traffic arbitration (PTA) between co-located radios; and contention access against scheduled access, the difference that matters most when comparing Wi-Fi with private LTE or 5G. All four are **models** written for this tutorial; the VM has no radio, so no number here is a measurement of real devices. Section 12 separates what was run, what came from sources, and what is from memory.

**By the end you can:**

- place Bluetooth LE, 802.15.4 and Wi-Fi channels in the 2.4 GHz band and choose channels that avoid each other;
- explain Bluetooth LE advertising, scanning, connections and adaptive hopping, and estimate discovery time and battery life;
- describe 802.15.4, Zigbee, Thread and Matter, the Thread roles and what a border router does;
- explain why Wi-Fi hurts 802.15.4 more than the reverse, and quantify it;
- design coexistence inside one AP: channel choice, antenna isolation, filtering and PTA;
- explain private LTE and 5G (scheduled access, SIMs, core network), CBRS and its three tiers, and argue Wi-Fi against private 5G for a given site;
- say how Wi-Fi and cellular meet: offload, Wi-Fi calling, Passpoint and non-3GPP access to a 5G core.

---

## 1. The radios around an AP

| Radio | Band | Channel width | Typical rate | Medium access | IP? | Main uses |
|---|---|---|---|---|---|---|
| **Wi-Fi** (802.11) | 2.4, 5, 6 GHz | 20 to 320 MHz | Mbit/s to Gbit/s | CSMA/CA (contention), OFDMA triggers in Wi-Fi 6 and later | Yes | Data, voice, video |
| **Bluetooth LE** | 2.4 GHz (2402 to 2480 MHz) | 2 MHz spacing, 40 channels | 1 Mbit/s (2 Mbit/s and coded PHYs in BLE 5) | Advertising on 3 channels; connections hop over data channels | No (IPv6 over BLE exists but is rare) | Tags, beacons, wearables, commissioning |
| **802.15.4** (Zigbee, Thread) | 2.4 GHz channels 11 to 26 (also sub-GHz) | 2 MHz, 5 MHz spacing | 250 kbit/s | CSMA-CA | Thread yes (6LoWPAN), Zigbee no | Sensors, switches, locks, lights |
| **Wi-Fi HaLow** (802.11ah) | Sub-1 GHz | 1 to 16 MHz | Hundreds of kbit/s to Mbit/s | 802.11 MAC with power saving | Yes | Long-range IoT ([WF 14](14_wifi_amendments_and_special_phys.md)) |
| **LoRaWAN** | Sub-1 GHz | 125 to 500 kHz | Hundreds of bit/s to kbit/s | ALOHA, duty-cycle limits | No | Kilometre-range meters and sensors |
| **Private LTE and 5G** | Licensed, shared (CBRS 3550 to 3700 MHz) or local licences | 5 to 100 MHz | Mbit/s to Gbit/s | Scheduled by the base station | Yes, through a core network | Factories, ports, campuses, outdoor coverage |

Two splits matter in every answer. **Contention against scheduling**: Wi-Fi, Bluetooth advertising, 802.15.4 and LoRa all transmit when they decide to; LTE and 5G user equipment transmits only when the base station grants it time and frequency. **Who can hear whom**: a 20 MHz Wi-Fi receiver does not decode a 2 MHz 802.15.4 or Bluetooth signal, so it does not defer to it as it defers to another Wi-Fi frame. Most coexistence problems come from that second split.

---

## 2. One band, three technologies: the 2.4 GHz map

Bluetooth LE has 40 channels at 2 MHz spacing from 2402 to 2480 MHz; RF channel k sits at 2402 + 2k MHz. Three of them are **advertising channels**, numbered 37, 38 and 39 in the link layer, at 2402, 2426 and 2480 MHz, chosen to avoid Wi-Fi channels 1, 6 and 11. 802.15.4 has 16 channels in 2.4 GHz, numbered 11 to 26, 2 MHz wide with 5 MHz spacing, from 2405 MHz (channel 11) to 2480 MHz (channel 26). The model places all of them against 20 MHz Wi-Fi channels 1, 6 and 11:

```python
# spectrum_map.py: where BLE, 802.15.4 and Wi-Fi channels 1, 6 and 11 sit in the 2.4 GHz band, and which ones overlap
WIFI = {1: 2412, 6: 2437, 11: 2462}                          # 20 MHz OFDM channels: centre +/- 10 MHz
def wifi_hit(lo, hi): return [c for c, f in WIFI.items() if lo < f + 10 and hi > f - 10]
print("802.15.4 channels (centre = 2405 + 5 x (k - 11) MHz, 2 MHz wide):")
clear = []
for k in range(11, 27):
    f = 2405 + 5 * (k - 11); hit = wifi_hit(f - 1, f + 1)
    if not hit: clear.append(k)
    print("  %2d %d MHz  %s" % (k, f, "inside Wi-Fi channel %d" % hit[0] if hit else "clear of 1, 6 and 11"))
print("  clear of Wi-Fi 1/6/11:", clear)
print("BLE advertising channels (BLE channel k at 2402 + 2k MHz in RF order; advertising = 37, 38, 39):")
for name, f in (("37", 2402), ("38", 2426), ("39", 2480)):
    ov = [(c, min(f + 1, WIFI[c] + 10) - max(f - 1, WIFI[c] - 10)) for c in wifi_hit(f - 1, f + 1)]
    print("  %s %d MHz  %s" % (name, f, ", ".join("%d MHz of its 2 MHz inside Wi-Fi %d's edge" % (mhz, c) for c, mhz in ov) if ov else "in the gap between or beyond Wi-Fi 1/6/11"))
data = [2404 + 2 * i for i in range(11)] + [2428 + 2 * i for i in range(26)]      # the 37 data channels
print("BLE data channels overlapping Wi-Fi 1/6/11: %d of 37 -> the hop map should exclude them when those Wi-Fi channels are busy" % sum(1 for f in data if wifi_hit(f - 1, f + 1)))
```

```text
$ python3 spectrum_map.py
802.15.4 channels (centre = 2405 + 5 x (k - 11) MHz, 2 MHz wide):
  11 2405 MHz  inside Wi-Fi channel 1
  12 2410 MHz  inside Wi-Fi channel 1
  13 2415 MHz  inside Wi-Fi channel 1
  14 2420 MHz  inside Wi-Fi channel 1
  15 2425 MHz  clear of 1, 6 and 11
  16 2430 MHz  inside Wi-Fi channel 6
  17 2435 MHz  inside Wi-Fi channel 6
  18 2440 MHz  inside Wi-Fi channel 6
  19 2445 MHz  inside Wi-Fi channel 6
  20 2450 MHz  clear of 1, 6 and 11
  21 2455 MHz  inside Wi-Fi channel 11
  22 2460 MHz  inside Wi-Fi channel 11
  23 2465 MHz  inside Wi-Fi channel 11
  24 2470 MHz  inside Wi-Fi channel 11
  25 2475 MHz  clear of 1, 6 and 11
  26 2480 MHz  clear of 1, 6 and 11
  clear of Wi-Fi 1/6/11: [15, 20, 25, 26]
BLE advertising channels (BLE channel k at 2402 + 2k MHz in RF order; advertising = 37, 38, 39):
  37 2402 MHz  1 MHz of its 2 MHz inside Wi-Fi 1's edge
  38 2426 MHz  in the gap between or beyond Wi-Fi 1/6/11
  39 2480 MHz  in the gap between or beyond Wi-Fi 1/6/11
BLE data channels overlapping Wi-Fi 1/6/11: 31 of 37 -> the hop map should exclude them when those Wi-Fi channels are busy
```

**What to say from it:**

- **802.15.4 channels 15, 20, 25 and 26 fall between or above Wi-Fi 1, 6 and 11.** Every other 15.4 channel sits inside a Wi-Fi channel: 11 to 14 inside 1, 16 to 19 inside 6, 21 to 24 inside 11. This is the first coexistence decision for a Zigbee or Thread network next to Wi-Fi.
- **Channels 25 and 26 have a catch**: in the US they must run at reduced transmit power, and some deployments and radios avoid 26 for that reason. In Europe Wi-Fi channel 13 is allowed, and a 1, 5, 9, 13 Wi-Fi plan moves the gaps.
- **BLE advertising channels 38 and 39 are clear; 37 sits on the lower edge of Wi-Fi channel 1** (1 MHz of its 2 MHz in the model, more in practice because Wi-Fi's spectrum mask does not stop at 10 MHz). Measurements in the literature still find 37 and 38 affected by Wi-Fi.
- **Bluetooth data connections cannot avoid Wi-Fi by placement**: 31 of the 37 data channels overlap Wi-Fi 1, 6 or 11. They avoid it in time and frequency with **adaptive frequency hopping**: the central device keeps a channel map and removes channels that keep failing, down to a minimum of 2 used channels in BLE (from memory, check before quoting).

```mermaid
flowchart LR
  subgraph band["2.4 GHz band, 2400 to 2483.5 MHz"]
    W1["Wi-Fi 1<br/>2402 to 2422"] --- G1["gap: 15.4 ch 15,<br/>BLE adv 38"] --- W6["Wi-Fi 6<br/>2427 to 2447"] --- G2["gap: 15.4 ch 20"] --- W11["Wi-Fi 11<br/>2452 to 2472"] --- G3["above: 15.4 ch 25, 26,<br/>BLE adv 39"]
  end
```

---

## 3. Bluetooth LE

### 3.1 Advertising, scanning and discovery

A BLE device that wants to be found **advertises**: every advertising interval it sends one short packet on each of channels 37, 38 and 39 in turn. The advertising interval is set by the device (from 20 ms up to about 10 s in BLE 4 and 5, from memory), and the controller adds a random **advDelay** of 0 to 10 ms to every interval so that two advertisers with the same interval do not collide forever. A **scanner** listens on one advertising channel for a scan window every scan interval, rotating channels. Discovery happens when an advertising packet lands on the channel the scanner is listening to, inside its window.

The model sets a 100 ms advertising interval and a 100 ms scan interval, and varies the scan window:

```python
# ble_discovery.py: how long until a scanner hears an advertiser, and what advertising costs a coin cell (a model)
import random
def discover(adv_ms, scan_interval, scan_window, rnd):
    t_adv = rnd.uniform(0, adv_ms); t_scan0 = rnd.uniform(0, scan_interval)     # random phases
    t = t_adv
    for ev in range(10000):
        t += adv_ms + rnd.uniform(0, 10)          # each event follows the last by the interval plus advDelay (0-10 ms, random)
        for i, ch in enumerate((37, 38, 39)):                                    # one advertising event = one packet on each channel
            tx = t + i * 0.4
            k = int((tx - t_scan0) // scan_interval)
            if k < 0: continue
            if ch == (37, 38, 39)[k % 3] and tx - t_scan0 - k * scan_interval < scan_window:   # scanner listens on one channel per interval
                return tx
    return None
rnd = random.Random(20)
print("advertising every 100 ms; scanner interval 100 ms, rotating channels; 2000 trials each")
for window in (10, 30, 100):
    lat = sorted(discover(100, 100, window, rnd) for _ in range(2000))
    print("  scan window %3d ms (%3d%% duty): median %4.0f ms, 95th percentile %5.0f ms" % (window, window, lat[1000], lat[1900]))
# energy: three ~0.4 ms transmissions at ~8 mA per event plus a sleep current of 2 uA (rough figures for a small BLE chip)
for adv_ms in (100, 1000, 5000):
    avg_ua = 3 * 0.4 * 8000 / adv_ms + 2.0
    print("  advertising every %4d ms: about %5.1f uA average, %5.0f days on a 230 mAh coin cell" % (adv_ms, avg_ua, 230000 / avg_ua / 24))
```

```text
$ python3 ble_discovery.py
advertising every 100 ms; scanner interval 100 ms, rotating channels; 2000 trials each
  scan window  10 ms ( 10% duty): median 1081 ms, 95th percentile  2061 ms
  scan window  30 ms ( 30% duty): median  607 ms, 95th percentile  1643 ms
  scan window 100 ms (100% duty): median  158 ms, 95th percentile   201 ms
  advertising every  100 ms: about  98.0 uA average,    98 days on a 230 mAh coin cell
  advertising every 1000 ms: about  11.6 uA average,   826 days on a 230 mAh coin cell
  advertising every 5000 ms: about   3.9 uA average,  2445 days on a 230 mAh coin cell
```

**Reading it:**

- **Discovery is a probability, not a time.** A scanner listening 10% of the time found the advertiser in about 1.1 s at the median and 2.1 s at the 95th percentile; listening all the time cut that to 158 ms and 201 ms. Even continuous scanning is not instant, because the scanner listens on one channel at a time and the advertiser's three packets go out a fraction of a millisecond apart.
- **The two sides trade battery for latency differently.** The advertiser's cost is its interval: 100 ms costs about 98 µA average in the model, 1 s about 12 µA, 5 s about 4 µA, where the sleep current starts to dominate. A coin cell (230 mAh) goes from about three months to years, though real batteries also lose charge on the shelf and in the cold. The scanner, usually mains powered (an AP, a phone on charge), can afford a long window; a phone on battery cannot.
- **An AP's BLE radio as a scanner** is what location and asset-tracking systems use: it reports advertising packets with their RSSI, and the server estimates position from several APs. Tags that advertise every second are found within a few seconds by a scanner with a modest window, which is why the tag's interval, not the AP, sets location update rates.

### 3.2 Connections

After discovery, a central (phone, gateway) connects to a peripheral (sensor, wearable). The two then meet at **connection events** every connection interval (7.5 ms to 4 s, from memory); the peripheral may skip events up to its **peripheral latency** to save power, and the link is declared lost after the **supervision timeout**. Each event uses the next data channel in the hopping sequence, with the channel map removing bad channels. Connection parameters are the BLE equivalent of a Wi-Fi power-save negotiation: short intervals give low latency and high power, long ones the reverse.

BLE 5 added the 2 Mbit/s PHY (shorter airtime, so less exposure to Wi-Fi), the coded PHY (long range at 125 or 500 kbit/s) and extended advertising, where the three primary channels carry a pointer and the payload goes on a data channel. Bluetooth 5.1 added direction finding (angle of arrival and departure) and 6.0 channel sounding for distance; both matter to AP-based location (from memory, check before quoting).

---

## 4. 802.15.4, Zigbee, Thread and Matter

### 4.1 802.15.4

802.15.4 defines the PHY and MAC: in 2.4 GHz, O-QPSK at 250 kbit/s on 2 MHz channels; a frame of at most 127 bytes; **unslotted CSMA-CA** (wait a random number of 320 µs backoff periods, clear channel assessment for 128 µs, back off longer if busy, give up after a few busy assessments); acknowledgements and a few retries. A full frame takes about 4.3 ms on air, more than ten times a short Wi-Fi frame. That long, low-power frame is why 802.15.4 suffers from Wi-Fi: Wi-Fi does not hear it and starts transmitting on top of it.

### 4.2 Zigbee

Zigbee puts its own network and application layers on 802.15.4: a **coordinator** forms the network, **routers** relay, **end devices** sleep and talk through a parent. Zigbee is not IP, so it needs a gateway that translates to the rest of the network, and every vendor's gateway speaks to its own cloud or app. That lack of IP and of a common application model is what Thread and Matter set out to fix.

### 4.3 Thread

Thread is IPv6 over 802.15.4. **6LoWPAN** compresses IPv6, UDP and ICMP headers and fragments packets to fit 127-byte frames; mesh links are set up and maintained by Mesh Link Establishment (MLE), and the network forms and heals itself, electing a leader automatically. Thread carries UDP only; TCP is not supported in the base stack (from search results; Thread 1.3 border routers add some TCP support, check before quoting). Roles:

| Role | What it does |
|---|---|
| **Leader** | One per partition; keeps the registry of router IDs and decides which router-eligible devices become routers. Its state is copied in the other routers, so a new leader takes over if it fails |
| **Router** | Forwards packets, keeps the mesh, serves end devices as their parent |
| **REED** (router-eligible end device) | Runs as an end device but can be promoted to router when the mesh needs it |
| **FED / MED** (full or minimal end device) | Radio always on; talks only to its parent |
| **SED** (sleepy end device) | Radio off most of the time; wakes to poll its parent, which buffers its messages |
| **Border router** | Connects the Thread mesh to Wi-Fi or Ethernet as a stub IPv6 router |

**The sleepy end device is the battery story.** A door sensor that wakes every few seconds to poll its parent, and otherwise keeps its radio off, lasts a year or more on a coin cell; the cost is that nobody can reach it between polls. A router must keep its radio on, so routers are mains-powered devices: plugs, bulbs, hubs, and APs with a 15.4 radio.

**The border router** is where an AP with a 15.4 radio earns its place. It gives the Thread mesh its own IPv6 prefix, configures prefixes and routes so hosts on each side can reach the other, forwards unicast only to and from the Thread prefix, and publishes mDNS/DNS-SD records on the infrastructure side on behalf of Thread devices so phones and controllers can discover them. Several border routers on one mesh give redundancy.

### 4.4 Matter

Matter is an application layer over IPv6 that runs on Thread, Wi-Fi or Ethernet, with a common data model (clusters for on/off, level, temperature and so on), device attestation certificates, and commissioning usually over BLE: the phone finds the new device by its BLE advertisement, proves possession of its setup code, and hands it Thread or Wi-Fi credentials. Groups use IPv6 multicast. For an AP engineer the consequences are concrete: IPv6 must work on the client VLAN, mDNS must reach the controllers ([WF 15](15_wifi_multicast_privacy_onboarding_and_interworking.md)), and a 15.4 radio in the AP can be a Thread border router.

```mermaid
flowchart LR
  phone["Phone or controller<br/>(Wi-Fi client)"] -- "IPv6, mDNS" --> ap["AP: Wi-Fi radio<br/>+ 15.4 radio<br/>(Thread border router)"]
  ap -- "IPv6 routing,<br/>prefix advertised" --> lan["Wired LAN / Internet"]
  ap -- "6LoWPAN over 15.4" --> r1["Thread router<br/>(smart plug)"]
  r1 --> r2["Thread router<br/>(light)"]
  r1 --> sed1["Sleepy end device<br/>(door sensor, polls parent)"]
  r2 --> sed2["Sleepy end device<br/>(thermostat sensor)"]
```

---

## 5. Coexistence: what Wi-Fi does to 802.15.4, and PTA

### 5.1 The asymmetry

Wi-Fi in 2.4 GHz may transmit up to about +30 dBm on 20 or 22 MHz; 802.15.4 up to about +20 dBm on 2 MHz, and most devices far less. Wi-Fi treats a non-Wi-Fi signal as busy only above an energy-detect threshold (about -62 dBm in 20 MHz, from memory), far above the level at which a 15.4 receiver works. So a 15.4 device performing CCA hears the Wi-Fi and backs off, but a Wi-Fi station does not hear the 15.4 frame and starts transmitting during it. The 15.4 frame, at 4.3 ms, is long enough to be hit.

### 5.2 The model

Wi-Fi is modelled as bursts of 1.5 ms (one TXOP) with random gaps, so that the channel is busy a given share of the time. An 802.15.4 frame does unslotted CSMA-CA and up to three retries. Three cases: 15.4 channel 17, inside Wi-Fi channel 6; channel 20, between 6 and 11; and channel 17 with PTA, where a co-located Wi-Fi radio holds off while the 15.4 radio is granted the air:

```python
# coexist.py: 802.15.4 frame loss under Wi-Fi load, on an overlapping channel, a clear channel, and with PTA arbitration (a model)
import random
def wifi_bursts(duty, horizon, rnd, burst=1.5):
    """Wi-Fi as on/off bursts of 1.5 ms (one TXOP); gaps exponential so that busy time / total time = duty."""
    t, out = rnd.expovariate(1.0) * 5, []
    gap = burst * (1 - duty) / duty if duty > 0 else 1e9
    while t < horizon:
        out.append((t, t + burst)); t += burst + rnd.expovariate(1.0 / gap)
    return out
def busy(bursts, a, b): return any(s < b and e > a for s, e in bursts)
def send_154(bursts, t, rnd, overlap, pta):
    """One 802.15.4 frame with unslotted CSMA-CA (CCA 0.128 ms, backoff units of 0.32 ms) and up to 3 retries."""
    frame = 4.3                                                    # 127-byte frame plus preamble at 250 kbps, about 4.3 ms
    for attempt in range(4):                                       # 1 try + macMaxFrameRetries = 3
        be = 3
        for nb in range(5):                                        # macMaxCSMABackoffs = 4, so 5 CCAs at most
            t += rnd.randrange(2 ** be) * 0.32
            if overlap and not pta and busy(bursts, t, t + 0.128): be = min(be + 1, 5); continue
            break
        else:
            return False, "channel access failure"
        t += 0.128
        # Wi-Fi does not hear a 2 MHz 15.4 signal at its own carrier-sense level, so it starts on top of it
        if overlap and not pta and busy(bursts, t, t + frame): t += frame + 0.9; continue   # wait for the ACK that never comes
        return True, "ok"
    return False, "no ACK after 3 retries"
rnd = random.Random(7)
print("%-32s %6s %6s %6s %6s" % ("Wi-Fi airtime on its channel ->", "10%", "30%", "50%", "70%"))
for name, overlap, pta in (("15.4 ch 17 (inside Wi-Fi 6)", True, False), ("15.4 ch 20 (between 6 and 11)", False, False), ("ch 17 + PTA (co-located radios)", True, True)):
    row = []
    for duty in (0.1, 0.3, 0.5, 0.7):
        lost = 0
        for i in range(3000):
            b = wifi_bursts(duty, 200, rnd); ok, why = send_154(b, rnd.uniform(0, 100), rnd, overlap, pta)
            lost += not ok
        row.append("%5.1f%%" % (100.0 * lost / 3000))
    print("%-32s %s" % (name, " ".join(row)))
print("PTA cost: each granted 15.4 frame (~5 ms with CCA and ACK) is airtime the co-located Wi-Fi radio does not get;")
for rate in (1, 10, 50):
    print("  %3d frames/s -> Wi-Fi loses %4.1f%% of its airtime" % (rate, rate * 5.0 / 10))
```

```text
$ python3 coexist.py
Wi-Fi airtime on its channel ->     10%    30%    50%    70%
15.4 ch 17 (inside Wi-Fi 6)        0.5%  24.7%  79.9%  98.5%
15.4 ch 20 (between 6 and 11)      0.0%   0.0%   0.0%   0.0%
ch 17 + PTA (co-located radios)    0.0%   0.0%   0.0%   0.0%
PTA cost: each granted 15.4 frame (~5 ms with CCA and ACK) is airtime the co-located Wi-Fi radio does not get;
    1 frames/s -> Wi-Fi loses  0.5% of its airtime
   10 frames/s -> Wi-Fi loses  5.0% of its airtime
   50 frames/s -> Wi-Fi loses 25.0% of its airtime
```

**What to say from it:**

- **On an overlapping channel loss climbs steeply with Wi-Fi load**: 0.5% of frames lost after retries at 10% Wi-Fi airtime, about 25% at 30%, 80% at 50% and almost all at 70%. Retries help at light load and are useless at heavy load, because each retry is as likely to be hit. Real numbers depend on distance and power (a distant Wi-Fi network may be below the 15.4 receiver's interference margin), but the shape is the one field studies report.
- **The right channel fixes most of it**: on channel 20 the model loses nothing. In reality adjacent-channel leakage, Wi-Fi on non-standard channels and 40 MHz Wi-Fi in 2.4 GHz still cost something, so the first step is an energy scan of all 16 channels before forming the network.
- **When the radios are in one box, channel choice is not enough.** Two radios centimetres apart see each other at very high power: the Wi-Fi transmitter's out-of-band noise and the 15.4 receiver's blocking limit decide whether they can work at once even on separate channels. Designers buy isolation with antenna placement and polarisation (often 20 to 40 dB is the target, from memory), and with band filters.
- **PTA** (packet traffic arbitration) wires the radios together: each radio raises a request line before transmitting or receiving, gives a priority, and an arbiter (often in the Wi-Fi chip) grants one. In the model it removes loss entirely, and the cost moves to Wi-Fi: each granted 15.4 exchange of about 5 ms is airtime the Wi-Fi radio gives up, 5% at 10 frames per second and 25% at 50. Real arbiters use priorities (a 15.4 ACK or a BLE connection event outranks a Wi-Fi bulk frame; a Wi-Fi voice frame may outrank a 15.4 data frame) and only block Wi-Fi transmissions on the same band.

### 5.3 Inside one AP: the checklist

1. **Channel plan across radios**: 15.4 on 15, 20, 25 or 26 against the Wi-Fi plan; BLE advertising mostly survives; move 2.4 GHz Wi-Fi to 20 MHz.
2. **Isolation**: antennas apart and cross-polarised, filters on the IoT radio, measured desensitisation of each receiver while the other transmits at full power.
3. **PTA or a coexistence interface** with priorities set per traffic type, and statistics on grants and denials.
4. **Scan duty**: a BLE scanner listening 100% on a radio that shares an antenna or front end with Wi-Fi takes time from it; schedule scanning around Wi-Fi activity.
5. **Test**: conducted tests with a 15.4 or BLE tester while Wi-Fi runs at full load ([WF 09](09_wifi_testing.md)), then packet error rate in a loaded building.

---

## 6. Private LTE and 5G, and CBRS

### 6.1 What a private cellular network is

A private LTE or 5G network has the same parts as a carrier's: **base stations** (eNodeB in LTE, gNB in 5G NR), a **core network** (EPC in LTE; in 5G the AMF for access and mobility, SMF for sessions, UPF for the user plane, AUSF and UDM for authentication and subscribers), and **user equipment** with SIMs or eSIMs. The difference is who owns it: an enterprise or integrator runs it on a campus, often with the core on site so traffic stays local.

Three properties make it different from Wi-Fi:

- **Scheduled access.** The base station decides, every millisecond or less, which device sends and receives on which resource blocks. Devices do not contend, so there are no collisions and latency stays bounded as load rises.
- **SIM-based identity.** Authentication is AKA with keys in the SIM, not 802.1X with certificates or passwords, and devices are provisioned per SIM.
- **Mobility and range.** Handover between cells is controlled by the network, and higher transmit power and licensed or shared spectrum give larger cells outdoors.

### 6.2 Contention against scheduling, in numbers

The model runs N saturated stations on one channel, first with Wi-Fi style CSMA/CA (binary exponential backoff from a contention window of 16 slots, collisions costing a full frame time), then with a scheduler that grants turns in order and spends 15% of the channel on control:

```python
# csma_vs_sched.py: N saturated stations on one channel, Wi-Fi style contention against a scheduler that grants slots (a model)
import random
SLOT, DIFS, FRAME, ACK = 9, 34, 300, 44            # microseconds: slot, AIFS-like wait, one data PPDU, SIFS + ACK
def csma(n, rnd, frames=20000):
    cw = [16] * n; bo = [rnd.randrange(16) for _ in range(n)]; t = ok = coll = 0; last = [0.0] * n; gaps = []
    while ok < frames:
        m = min(bo); t += DIFS + m * SLOT; bo = [b - m for b in bo]
        tx = [i for i in range(n) if bo[i] == 0]
        if len(tx) == 1:
            i = tx[0]; t += FRAME + ACK; ok += 1; gaps.append(t - last[i]); last[i] = t; cw[i] = 16
        else:
            t += FRAME + ACK; coll += 1                                 # everybody waits out the ACK timeout
            for i in tx: cw[i] = min(cw[i] * 2, 1024)
        for i in tx: bo[i] = rnd.randrange(cw[i])
    gaps.sort()
    return ok * FRAME / t, coll / (ok + coll), gaps[len(gaps) // 2], gaps[int(len(gaps) * 0.99)]
def scheduled(n, overhead=0.15):
    # the base station tells every UE when to send: no collisions, no backoff, a fixed share for control channels
    cycle = n * FRAME / (1 - overhead)
    return 1 - overhead, 0.0, cycle, cycle
rnd = random.Random(5)
print("%3s | %-40s | %s" % ("N", "contention (CSMA/CA, CWmin 16)", "scheduled (15% control overhead)"))
print("%3s | %6s %6s %10s %10s   | %6s %10s" % ("", "eff", "coll", "p50 gap", "p99 gap", "eff", "gap"))
for n in (2, 5, 10, 20, 50):
    e, c, p50, p99 = csma(n, rnd); se, _, g, _ = scheduled(n)
    print("%3d | %5.0f%% %5.0f%% %8.1fms %8.1fms   | %5.0f%% %8.1fms" % (n, 100 * e, 100 * c, p50 / 1000, p99 / 1000, 100 * se, g / 1000))
```

```text
$ python3 csma_vs_sched.py
  N | contention (CSMA/CA, CWmin 16)           | scheduled (15% control overhead)
    |    eff   coll    p50 gap    p99 gap   |    eff        gap
  2 |    68%     6%      0.8ms      2.9ms   |    85%      0.7ms
  5 |    64%    15%      1.3ms     18.5ms   |    85%      1.8ms
 10 |    59%    21%      2.0ms     54.8ms   |    85%      3.5ms
 20 |    55%    28%      2.7ms    170.9ms   |    85%      7.1ms
 50 |    48%    37%      4.3ms    567.0ms   |    85%     17.6ms
```

**What to say from it:**

- **Efficiency falls with contention**: from 68% of the air carrying data with 2 stations to 48% with 50, as the share of collided transmissions rises from 6% to 37%. The scheduler's efficiency does not depend on N.
- **The tail is the real difference.** The median gap between one station's successful frames under contention stays small (4.3 ms with 50 stations, less than the scheduler's 17.6 ms, because the winner of a contention round often wins the next one too). The 99th percentile grows from 2.9 ms to 567 ms. A scheduled network gives every station its turn every cycle, so the gap is fixed. Industrial control, AGVs and voice care about the tail, which is the strongest argument for scheduled access.
- **Wi-Fi is not stuck here.** Wi-Fi 6 trigger-based uplink OFDMA lets the AP schedule clients, and Wi-Fi 7 adds restricted target wake time for latency-sensitive traffic ([WF 12](12_wifi7_eht_and_mlo.md)). The model's CSMA is legacy Wi-Fi; a Wi-Fi 6 network with triggers behaves partly like the scheduled case, as long as clients support it and no legacy clients contend.

### 6.3 CBRS

In the US, CBRS is the 150 MHz band from 3550 to 3700 MHz, governed by Part 96 of the FCC rules, and shared in **three tiers** coordinated by a Spectrum Access System (SAS):

| Tier | Who | Where in the band | Protection |
|---|---|---|---|
| **Incumbent Access** | Federal users (notably Navy radar), fixed satellite earth stations in 3600 to 3650 MHz, and for a limited period grandfathered wireless broadband licensees | Whole band | Protected from both tiers below |
| **Priority Access (PAL)** | Licences won at auction, per county | 3550 to 3650 MHz | Protected from GAA; must protect and accept interference from incumbents |
| **General Authorized Access (GAA)** | Anyone with certified equipment, licensed by rule | Whole band, wherever no higher tier is using it; at least 80 MHz reserved for GAA | None; must accept interference from higher tiers |

**How a radio gets on the air.** A CBRS base station (a CBSD) must be certified, register with a SAS (directly or through a domain proxy that manages many), and request a **grant** for a frequency range and power. It then sends **heartbeats**; if the SAS suspends or terminates the grant, or the heartbeat fails, the radio must stop transmitting within a set time. **Environmental Sensing Capability (ESC)** networks of sensors near the coast detect incumbent radar and tell the SAS, which moves or silences GAA and PAL users in that area. The user pays the SAS administrator a fee but needs no licence for GAA.

```mermaid
sequenceDiagram
  participant C as CBSD (private LTE/5G cell)
  participant DP as Domain proxy (optional)
  participant S as SAS
  participant E as ESC sensors
  C->>DP: registration (location, height, category, FCC ID)
  DP->>S: registration request
  S-->>DP: CBSD ID
  DP->>S: spectrum inquiry, grant request (frequency, max EIRP)
  S-->>DP: grant (frequency range, power)
  loop every heartbeat interval
    DP->>S: heartbeat
    S-->>DP: transmit authorised (or suspended)
  end
  E->>S: incumbent radar detected near the site
  S-->>DP: heartbeat response: grant suspended
  DP->>C: stop transmitting on that range
```

Other countries use other models: local licences in Germany (3.7 to 3.8 GHz), the UK's shared access licences, Japan's local 5G, and so on (from memory, check before quoting). The shape repeats: spectrum set aside for local networks, with a coordinator or regulator deciding who transmits where.

### 6.4 Wi-Fi or private 5G?

| Question | Points to Wi-Fi | Points to private LTE/5G |
|---|---|---|
| Devices | Laptops, phones, IoT with Wi-Fi only | Devices with cellular modems; rugged handhelds, AGVs, sensors with SIMs |
| Coverage | Indoors, many small cells | Large outdoor areas, yards, ports, mines, few large cells |
| Latency tail | Best effort; Wi-Fi 6/7 scheduling helps | Bounded by the scheduler |
| Mobility | Fast roaming with 802.11r, depends on clients | Network-controlled handover |
| Spectrum | Unlicensed, shared with neighbours | Licensed or coordinated (CBRS PAL), or GAA with no protection |
| Cost and skills | Low; IT teams know it | Higher: core, SIMs, RAN planning, SAS fees, cellular skills |
| Throughput per device | Very high | High, usually below Wi-Fi 6/7 for laptops |

**The usual answer is both**: Wi-Fi for people and IT devices indoors, private cellular for outdoor coverage, moving machines and devices whose latency tail matters, with the two joined at the network and identity layers.

---

## 7. Where Wi-Fi and cellular meet

- **Offload and Passpoint.** Phones join Wi-Fi automatically using SIM-based EAP methods (EAP-SIM, EAP-AKA') through Passpoint, so a carrier or a private network can push traffic onto Wi-Fi without users typing passwords ([WF 15](15_wifi_multicast_privacy_onboarding_and_interworking.md)).
- **Wi-Fi calling.** The phone builds an IPsec tunnel over any Wi-Fi to the operator's ePDG and carries IMS voice through it ([NET 27](../27_vpns_ipsec_wireguard_and_zero_trust.md) for IPsec). Problems are usually NAT keepalives, MTU, and DSCP not being honoured.
- **Wi-Fi as 5G access.** The 5G core accepts Wi-Fi through the N3IWF for untrusted Wi-Fi (the device builds an IPsec tunnel) and through the TNGF for trusted Wi-Fi, so one subscription and one policy cover both (from memory, check before quoting).
- **Cellular in unlicensed bands.** LTE-LAA and 5G NR-U transmit in 5 and 6 GHz with listen-before-talk, contending like Wi-Fi does; a site may find cellular signals on its Wi-Fi channels.

---

## 8. Common mistakes

- **Forming a Zigbee or Thread network on the default channel** without an energy scan and without looking at the Wi-Fi plan.
- **Assuming CSMA protects 802.15.4 from Wi-Fi**: it protects Wi-Fi's frames from 15.4, not the other way round.
- **Assuming separate channels are enough inside one AP**, ignoring desensitisation from a transmitter centimetres away.
- **Treating PTA as free**: every grant is Wi-Fi airtime lost.
- **Quoting BLE discovery as a fixed time** rather than a distribution set by advertising interval and scan duty.
- **Choosing a BLE advertising interval for latency** without counting the battery cost, or for battery without counting location update rate.
- **Putting a Thread device that sleeps where a router is needed**, or expecting to reach a sleepy end device instantly.
- **Running Matter on a network that blocks IPv6 or mDNS** between VLANs.
- **Treating CBRS GAA as guaranteed spectrum**: it can be moved or suspended when an incumbent or PAL holder appears.
- **Arguing Wi-Fi against 5G on peak throughput** rather than on devices, coverage, latency tail, mobility and cost.

---

## 9. Interview questions

**Q1. Which 802.15.4 channels avoid Wi-Fi 1, 6 and 11?**
15, 20, 25 and 26; 11 to 14 sit inside Wi-Fi 1, 16 to 19 inside 6 and 21 to 24 inside 11. In the US 25 and 26 must use reduced power.

**Q2. Where are the BLE advertising channels and why there?**
Channels 37, 38 and 39 at 2402, 2426 and 2480 MHz, placed to avoid Wi-Fi 1, 6 and 11; 37 still touches the edge of Wi-Fi 1.

**Q3. How does BLE avoid Wi-Fi once connected?**
Adaptive frequency hopping: the central keeps a channel map and drops channels that fail, hopping over the remaining data channels each connection event.

**Q4. What decides how long BLE discovery takes?**
Advertising interval plus the random 0 to 10 ms advDelay on one side, scan interval and window on the other. In the model a 10% scan duty gave about 1.1 s median and 2.1 s at the 95th percentile; continuous scanning 158 ms and 201 ms.

**Q5. What does the advertising interval cost?**
Energy per event divided by the interval plus sleep current: about 98 µA at 100 ms against 12 µA at 1 s in the model, months against years on a coin cell.

**Q6. Why does Wi-Fi hurt 802.15.4 more than the reverse?**
Wi-Fi transmits more power and only defers to non-Wi-Fi energy above a high threshold, so it does not hear 15.4 frames; the 15.4 frame is about 4.3 ms long, so a Wi-Fi burst often lands inside it; and 15.4 does defer to Wi-Fi.

**Q7. How much does Wi-Fi load hurt 15.4 on an overlapping channel?**
In the model, frames lost after three retries went from 0.5% at 10% Wi-Fi airtime to 25% at 30% and 80% at 50%; on a clear channel, nothing.

**Q8. What is PTA?**
Packet traffic arbitration: co-located radios request the air through request, priority and grant lines, and an arbiter gives it to one at a time by priority. It removes collisions between them at the cost of the other radio's airtime.

**Q9. How do you make three radios work in one AP?**
Channel planning across them, antenna isolation and filters, measured desensitisation, PTA with priorities per traffic type, scheduled scanning, and conducted tests under full Wi-Fi load.

**Q10. Zigbee against Thread?**
Both on 802.15.4. Zigbee has its own non-IP network and application layers and needs a translating gateway. Thread carries IPv6 with 6LoWPAN, so devices are addressable and a border router routes to them.

**Q11. Name the Thread roles.**
Leader, router, REED, full and minimal end devices, sleepy end devices that poll their parent, and border routers.

**Q12. Why can a Thread sensor last a year on a coin cell?**
It is a sleepy end device: its radio is off most of the time and it wakes to poll its parent, which buffers its messages. The price is that it cannot be reached between polls.

**Q13. What does a Thread border router do?**
Acts as a stub IPv6 router: advertises a prefix for the mesh, sets up routes so hosts on both sides reach each other, forwards unicast for the Thread prefix, and publishes mDNS/DNS-SD records for Thread devices on the infrastructure side.

**Q14. What is Matter, and what does it need from the Wi-Fi network?**
An IPv6 application layer with a common device model over Thread, Wi-Fi or Ethernet, commissioned usually over BLE. It needs IPv6, multicast and mDNS to work between controllers and devices.

**Q15. What makes private 5G different from Wi-Fi?**
Scheduled access instead of contention, SIM-based authentication, a core network, network-controlled handover, and licensed or coordinated spectrum.

**Q16. Why does scheduling matter for latency?**
Contention lets the tail grow with the number of stations; in the model the 99th percentile gap went from 2.9 ms to 567 ms between 2 and 50 stations, while a scheduler gave every station a fixed turn.

**Q17. Explain CBRS.**
3550 to 3700 MHz in the US under Part 96, shared in three tiers (incumbents, PAL licences in 3550 to 3650 MHz, GAA licensed by rule with at least 80 MHz reserved), coordinated by a SAS, with ESC sensors detecting incumbents.

**Q18. What must a CBRS radio do before transmitting?**
Be certified, register with a SAS (directly or via a domain proxy), get a grant for a frequency range and power, and keep heartbeating; stop when the grant is suspended or the heartbeat fails.

**Q19. When would you recommend private 5G over Wi-Fi?**
Large outdoor or industrial areas, moving machines needing handover and a bounded latency tail, devices with cellular modems, and an owner who can run a core and SIMs. Usually alongside Wi-Fi, not instead.

**Q20. How do Wi-Fi and cellular interwork?**
Passpoint with SIM-based EAP for automatic joining, Wi-Fi calling over IPsec to an ePDG, N3IWF and TNGF to bring Wi-Fi into a 5G core, and LAA and NR-U in unlicensed bands.

---

## 10. Scenarios and design questions

**S1. "Zigbee sensors drop off whenever the office gets busy."**
*Where to practise:* `coexist.py`, varying Wi-Fi airtime and moving the 15.4 channel.
*Approach:* find the 15.4 channel and the Wi-Fi plan, compare with the overlap map, energy-scan, look at Wi-Fi 2.4 GHz utilisation by hour, check whether Wi-Fi runs 40 MHz in 2.4 GHz, then move the 15.4 network or the Wi-Fi channel.

**S2. "Our AP has Wi-Fi 2.4 GHz, BLE and 802.15.4 radios. Design their coexistence."**
*Where to practise:* `coexist.py` with PTA, `spectrum_map.py` for the plan.
*Approach:* channel plan across the three, isolation budget and desense tests, PTA with priorities (15.4 ACKs and BLE connection events high, Wi-Fi voice high, bulk low), scan scheduling, counters for grants and denials, conducted and over-the-air tests.

**S3. "Asset tags take too long to show up on the location map."**
*Where to practise:* `ble_discovery.py`, varying advertising interval and scan window.
*Approach:* separate tag interval, AP scan duty and server reporting interval; find which dominates; trade tag battery against update rate; check channel 37 interference near Wi-Fi channel 1.

**S4. "Make our AP a Thread border router for a Matter rollout."**
*Where to practise:* the Thread diagram and section 4; [NET 18](../18_ipv6_in_depth.md) for prefixes and router advertisements.
*Approach:* the 15.4 radio and channel, prefix delegation or a ULA, route advertisement to the LAN, mDNS/DNS-SD proxying across VLANs, several border routers for redundancy, firewall rules for Matter traffic.

**S5. "A factory asks whether to use Wi-Fi 6 or private 5G for AGVs."**
*Where to practise:* `csma_vs_sched.py`, adding stations and comparing the tail.
*Approach:* device support, coverage area, the latency tail AGVs tolerate, handover behaviour, spectrum (CBRS PAL or GAA), cost and operations; often private 5G for AGVs and Wi-Fi for everything else, with Wi-Fi 6 triggers as the middle option.

**S6. "Our CBRS cells stop transmitting for an hour some afternoons."**
*Where to practise:* the SAS sequence in section 6.3.
*Approach:* check the SAS logs for grant suspensions, ESC detections of incumbents, PAL holders activating, heartbeat failures from network outages to the SAS or domain proxy; plan alternative channels and a Wi-Fi fallback.

**S7. "Wi-Fi calling fails at one site while data works."**
*Where to practise:* [NET 27](../27_vpns_ipsec_wireguard_and_zero_trust.md) for IPsec and NAT-T.
*Approach:* IPsec to the ePDG (UDP 500 and 4500 allowed?), NAT keepalives and timeouts, MTU and fragmentation, DSCP marking and WMM mapping, DNS for the ePDG name.

---

## 11. Strong answers (outlines)

**S1.** (1) Channels; (2) overlap map; (3) energy scan; (4) Wi-Fi load by hour; (5) move a channel.
**S2.** (1) Plan; (2) isolation; (3) PTA priorities; (4) scan scheduling; (5) counters and tests.
**S3.** (1) Three intervals; (2) dominant one; (3) battery trade; (4) channel 37.
**S4.** (1) Radio and channel; (2) prefix; (3) routes; (4) mDNS; (5) redundancy and firewall.
**S5.** (1) Devices; (2) coverage; (3) latency tail; (4) handover; (5) spectrum and cost; (6) both.
**S6.** (1) SAS logs; (2) ESC; (3) PAL; (4) heartbeat path; (5) fallback.
**S7.** (1) IPsec ports; (2) keepalives; (3) MTU; (4) DSCP and WMM; (5) DNS.

---

## 12. Cheat sheet, sources and caveats

| Topic | Say this |
|---|---|
| BLE channels | 40 at 2402 + 2k MHz; advertising 37, 38, 39 at 2402, 2426, 2480 MHz |
| 15.4 channels | 11 to 26 at 2405 + 5(k - 11) MHz, 2 MHz wide, 250 kbit/s; clear of Wi-Fi 1/6/11: 15, 20, 25, 26 |
| BLE discovery | Interval plus advDelay against scan window; a distribution, not a number |
| Thread | IPv6 over 15.4 with 6LoWPAN, UDP; leader, router, REED, SED polling a parent; border router as stub router with mDNS |
| Matter | IPv6 application layer over Thread or Wi-Fi, commissioned over BLE |
| Coexistence | Wi-Fi does not hear 15.4; channel choice, isolation, PTA (costs Wi-Fi airtime) |
| Scheduled access | No collisions, bounded tail; the model's p99 went 2.9 to 567 ms under contention |
| CBRS | 3550 to 3700 MHz, Part 96; incumbents, PAL (3550 to 3650), GAA (at least 80 MHz); SAS, ESC, CBSD grants and heartbeats |
| Interworking | Passpoint with EAP-SIM/AKA', Wi-Fi calling to an ePDG, N3IWF and TNGF |

**Run fresh in this VM** (Python 3): the 2.4 GHz channel map; the BLE discovery simulation and battery estimate; the 802.15.4 CSMA-CA loss model with and without PTA; the contention against scheduling model. The output shown is from those runs. The radio, traffic and energy figures in the models (1.5 ms Wi-Fi bursts, 8 mA transmit current, 2 µA sleep current, 15% scheduler overhead, collisions costing a full frame) are assumptions written for this tutorial, so the numbers show how the mechanisms behave, not what real devices achieve.

**From search results, read in summary only** (check the pages before quoting): Bluetooth LE's 40 channels at 2 MHz spacing from 2402 to 2480 MHz, f = 2402 + 2k, and the advertising channels 37, 38 and 39 at 2402, 2426 and 2480 MHz chosen to avoid Wi-Fi 1, 6 and 11, with studies still finding 37 and 38 affected by Wi-Fi (Silicon Labs documentation, the IoT-Scan and contact-tracing papers on arXiv); 802.15.4 channels 11 to 26 at 2405 to 2480 MHz, 2 MHz wide with 5 MHz spacing, 250 kbit/s O-QPSK, which channels overlap Wi-Fi 1, 6 and 11, Wi-Fi at up to +30 dBm against 15.4 at up to +20 dBm, and reduced power on channels 25 and 26 in the US (Nordic and Silicon Labs documentation, an arXiv survey on cross-technology interference); Thread's roles, the leader's router-ID registry, sleepy end devices polling their parent, 6LoWPAN header compression and UDP only, and the border router as a stub IPv6 router that sets up prefixes and routes and publishes mDNS/DNS-SD (Silicon Labs OpenThread documentation, Google's Matter primer, the Matter handbook, the Thread Group's border router white paper); CBRS as 3550 to 3700 MHz under Part 96, the three tiers coordinated by a SAS, incumbents, PAL in 3550 to 3650 MHz, GAA licensed by rule with at least 80 MHz, ESC, and certified CBSDs that talk to a SAS (FCC pages, the eCFR text of Part 96, the Federal Register, Cambium's FAQ).

**From memory** (check before quoting): BLE advertising interval limits, advDelay of 0 to 10 ms, connection interval range, the adaptive hopping minimum of 2 channels, BLE 5, 5.1 and 6.0 features; 802.15.4 CSMA-CA parameters (320 µs backoff period, 128 µs CCA, macMaxCSMABackoffs 4, macMaxFrameRetries 3, BE 3 to 5); Wi-Fi's -62 dBm energy-detect level; Thread 1.3 TCP support; Matter commissioning and attestation details; PTA signals and priorities; antenna isolation targets; 5G core functions; CBRS registration, grant and heartbeat details and domain proxies; other countries' local spectrum rules; ePDG, N3IWF and TNGF; LAA and NR-U.

**Not run, and why:** the VM has no Bluetooth, 802.15.4, Wi-Fi or cellular radio, no Thread stack and no 5G core, so nothing here ran over the air or in a real stack; the mechanisms run as models. A follow-up could run OpenThread's simulator (`ot-cli` nodes on a simulated radio) and an open-source 5G core with a simulated RAN, which need more installation than this tutorial warranted.

Earlier and later: [WF 02](02_wifi_phy.md), [WF 03](03_wifi_mac.md), [WF 09](09_wifi_testing.md), [WF 11](11_rf_fundamentals_and_link_budget.md), [WF 14](14_wifi_amendments_and_special_phys.md), [WF 15](15_wifi_multicast_privacy_onboarding_and_interworking.md), [WF 17](17_wlan_design_and_capacity_planning.md) and [WF 19](19_wifi_ap_algorithms_in_code.md); this is the last Wi-Fi tutorial of the second audit, and the [networking plan](../00_plan.md) lists what comes next.
