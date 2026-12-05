# NET 27: VPNs and secure access: IPsec and IKEv2, NAT traversal, WireGuard, TLS VPNs and zero trust

*Part of the [networking plan](00_plan.md) · You need: [NET 08](08_application_protocols_dns_http_tls.md) (TLS 1.3 and certificates), [NET 09](09_network_security_firewalls_ips_dpi.md) (firewalls, NAT and the IPsec outline) and [NET 02](02_ip_routing_and_layer3.md) (MTU and path MTU)*

VPNs are where security and networking interviews meet, and companies that sell firewalls, VPN gateways or secure access services ask about them in depth: "how is an IPsec tunnel set up", "phase 1 is up and phase 2 is down, why", "why does my VPN break behind a hotel NAT", "WireGuard or IPsec", "what is zero trust and is it just a VPN". A weak answer recites the acronyms: "IKE negotiates, ESP encrypts, port 500". A strong answer walks the four IKEv2 messages and what each one proves, names the state each side holds (an IKE SA, and a child SA per traffic selector pair, each with an SPI), says exactly which notification each misconfiguration produces, explains why NAT forces ESP into UDP 4500 and how a NAT mapping is kept alive, and works out the MTU a tunnel leaves. Then it explains what a VPN gives you (access to a **network**) and why zero trust replaces that with access to an **application**, decided per request.

This tutorial builds that answer from real runs. Two VPN gateways, one of them behind a NAT router, run strongSwan's IKEv2 daemon and set up IPsec with certificates. The exchange is captured on both sides of the NAT. Three misconfigurations are made one at a time and the error each produces is read off. A tunnel is rekeyed and a peer is killed to watch dead peer detection. A laptop gets a virtual address from the gateway's pool. Then the same sites are joined with WireGuard. Two caveats up front, repeated in section 15: this VM's kernel has no IPsec transform and no WireGuard module, so ESP ran in strongSwan's user-space IPsec stack (`kernel-libipsec`) and WireGuard ran as `wireguard-go`. Both speak the same wire protocols as their kernel versions, and the packets on the wire are real.

**By the end you can:**

- describe an IPsec security association, the SPI, the two databases (policy and association), ESP against AH, and tunnel against transport mode;
- walk the four messages of IKEv2 (IKE_SA_INIT and IKE_AUTH) and say what each carries and what it proves;
- explain NAT detection, the move to UDP 4500, ESP-in-UDP and NAT keepalives;
- diagnose the classic failures from the notification: TS_UNACCEPTABLE (the "phase 2" failure), NO_PROPOSAL_CHOSEN and AUTHENTICATION_FAILED;
- explain rekeying with CREATE_CHILD_SA and dead peer detection, with real timings;
- explain remote access: configuration payloads, virtual IPs, split tunnelling and user authentication;
- explain WireGuard's handshake, its message sizes, cryptokey routing and roaming, and compare it with IPsec;
- place TLS (SSL) VPNs, and say why TCP inside TCP behaves badly;
- compute VPN overhead and the inner MTU, and verify it against a capture;
- define zero trust using NIST SP 800-207's terms (policy engine, policy administrator, enforcement point), and say how ZTNA and SASE differ from a VPN;
- outline the design of a VPN gateway that terminates tens of thousands of tunnels.

---

## 1. What a VPN has to do

Every VPN, whatever its brand, does three jobs, and the interview usually probes one of them:

1. **Authenticate the peers**: each side proves who it is, with certificates, a pre-shared key, or a user login.
2. **Agree on keys**: a key exchange (Diffie-Hellman) gives both sides fresh keys that an eavesdropper cannot compute, and that later key leaks cannot reveal (forward secrecy).
3. **Protect and steer packets**: decide which traffic goes into the tunnel, then encrypt, authenticate and encapsulate it.

Two deployment shapes cover most cases:

| Shape | Who the endpoints are | Typical protocol | What the interview asks |
|---|---|---|---|
| **Site to site** | Two gateways joining two networks | IPsec with IKEv2 | Selectors, routing, NAT, rekey, redundancy |
| **Remote access** | A laptop or phone and a gateway | IKEv2 with EAP, a TLS VPN, or WireGuard | Address assignment, user authentication, split tunnelling, scale |

The lab uses both, on this topology:

```mermaid
flowchart LR
  hA[hA 10.1.0.10] --- gwA[gwA 10.1.0.1 / 192.168.1.2]
  gwA --- NAT[NAT router 192.168.1.1 / 203.0.113.1]
  NAT --- gwB[gwB 203.0.113.2 / 10.2.0.1]
  gwB --- hB[hB 10.2.0.10]
```

`gwA` sits behind a NAT router, as a branch office or a home user would; `gwB` has a public address. Without a tunnel `hA` cannot reach `hB`, because nothing on the path routes `10.0.0.0/8`.

---

## 2. IPsec building blocks

IPsec protects IP packets using **security associations (SAs)**. An SA is one direction of protected traffic with its own keys, algorithms, sequence counter and lifetime, and it is named on the wire by a 32-bit **SPI** (security parameter index). A working tunnel therefore needs at least two SAs, one each way.

Two tables decide what happens to a packet:

- the **security policy database (SPD)** says which traffic must be protected, by matching addresses, protocols and ports (the **traffic selectors**);
- the **security association database (SAD)** holds the SAs: on transmit the policy points to an SA; on receive the SPI in the packet finds it.

Two protocols carry the data:

- **ESP** (encapsulating security payload) encrypts and authenticates the payload. This is what everyone uses.
- **AH** (authentication header) authenticates the packet including the outer IP header and encrypts nothing. Because it covers the outer addresses, it cannot survive NAT, and it is rarely deployed.

And two modes place them:

- **Tunnel mode** wraps the whole original packet in a new IP header (gateway to gateway). The lab uses this.
- **Transport mode** keeps the original IP header and protects only the payload (host to host, or inside another tunnel such as GRE or L2TP).

```mermaid
flowchart LR
  A[outer IP 20] --> B[UDP 8, only with NAT-T] --> C[ESP: SPI 4, sequence 4] --> D[IV] --> E[inner IP packet, encrypted] --> F[padding, pad length, next header] --> G[ICV, integrity tag]
```

The keys and SAs are not configured by hand in practice: **IKE** negotiates them.

---

## 3. IKEv2: four messages

IKEv2 (RFC 7296) normally sets up a tunnel in **four messages**, two request and response pairs:

| Exchange | Carries | Proves or yields |
|---|---|---|
| **IKE_SA_INIT** request and response | Proposals (SA), Diffie-Hellman public values (KE), nonces, NAT detection hashes | Shared keys for the **IKE SA**. Nothing is authenticated yet |
| **IKE_AUTH** request and response | Identities, certificates, the AUTH payload, the child SA proposal and traffic selectors | Each side proves its identity over the whole earlier exchange; the first **child SA** (the IPsec SAs) is created |

IKE_AUTH is already encrypted under the keys from IKE_SA_INIT, so the identities are hidden from an eavesdropper. After this, three more exchange types run inside the IKE SA: CREATE_CHILD_SA (new or rekeyed SAs), INFORMATIONAL (deletes, notifications and liveness checks), and, under load, a cookie exchange that makes an initiator prove its address before the responder keeps state.

IKEv1 is still met in older gear and in interview questions, which speak of **phase 1** (main or aggressive mode, building the ISAKMP SA) and **phase 2** (quick mode, building the IPsec SAs). In IKEv2 terms, phase 1 corresponds to the IKE SA and phase 2 to the child SAs; "phase 1 up, phase 2 down" means the IKE SA exists and the child SA failed.

The strongSwan configuration on `gwA` (certificates issued by a lab CA, AES-GCM with SHA-256 PRF and P-256 Diffie-Hellman, and a child SA covering `10.1.0.0/24` to `10.2.0.0/24`):

```text
connections {
  site {
    version = 2
    remote_addrs = 203.0.113.2
    proposals = aes128gcm16-prfsha256-ecp256
    dpd_delay = 5s
    local {
      auth = pubkey
      certs = gwA.pem
      id = gwA.lab
    }
    remote {
      auth = pubkey
      id = gwB.lab
    }
    children {
      net {
        local_ts = 10.1.0.0/24
        remote_ts = 10.2.0.0/24
        esp_proposals = aes128gcm16
        start_action = trap
        dpd_action = restart
      }
    }
  }
}
```

`start_action = trap` installs the policy only, so the **first matching packet triggers IKE**. The capture below starts with no tunnel at all; `hA` pings `hB`, and the exchange is recorded on both sides of the NAT router (frame lengths include the 14-byte Ethernet header):

```text
$ ip netns exec hA ping -c 5 10.2.0.10        (no tunnel yet: the first packet triggers IKE)
5 packets transmitted, 4 received, 20% packet loss, time 2062ms

$ the exchange as gwA sent it (inside the NAT) and as gwB received it (outside)
192.168.1.2    500 -> 500    306 bytes | 203.0.113.1    500 -> 500   IKE_SA_INIT MID=00 Initiator Request
203.0.113.2    500 -> 500    339 bytes | 203.0.113.2    500 -> 500   IKE_SA_INIT MID=00 Responder Response
192.168.1.2   4500 -> 4500   810 bytes | 203.0.113.1   4500 -> 4500  IKE_AUTH MID=01 Initiator Request
203.0.113.2   4500 -> 4500   737 bytes | 203.0.113.2   4500 -> 4500  IKE_AUTH MID=01 Responder Response
192.168.1.2   4500 -> 4500   162 bytes | 203.0.113.1   4500 -> 4500  ESP (SPI=0xc838f864)
203.0.113.2   4500 -> 4500   162 bytes | 203.0.113.2   4500 -> 4500  ESP (SPI=0x3d9a46fa)

$ top-level payloads of message 1 (IKE_SA_INIT request)
Payload: Security Association (33)
Payload: Key Exchange (34)
Payload: Nonce (40)
Payload: Notify (41) - NAT_DETECTION_SOURCE_IP
Payload: Notify (41) - NAT_DETECTION_DESTINATION_IP
Payload: Notify (41) - IKEV2_FRAGMENTATION_SUPPORTED
Payload: Notify (41) - SIGNATURE_HASH_ALGORITHMS
Payload: Notify (41) - REDIRECT_SUPPORTED

$ swanctl --list-sas (on gwA)
site: #1, ESTABLISHED, IKEv2, ebcddc871c4b99fc_i* f8a9fa06fc607b72_r
  local  'gwA.lab' @ 192.168.1.2[4500]
  remote 'gwB.lab' @ 203.0.113.2[4500]
  AES_GCM_16-128/PRF_HMAC_SHA2_256/ECP_256
  established 4s ago, rekeying in 13099s
  net: #2, reqid 1, INSTALLED, TUNNEL-in-UDP, ESP:AES_GCM_16-128
    installed 4s ago, rekeying in 3258s, expires in 3956s
    in  3d9a46fa,    336 bytes,     4 packets,     2s ago
    out c838f864,    336 bytes,     4 packets,     2s ago
    local  10.1.0.0/24
    remote 10.2.0.0/24
```

What to read in it:

- **Four IKE messages, then data.** IKE_SA_INIT, IKE_AUTH, then ESP. The first ping was lost while IKE ran (4 of 5 received): a trap-triggered tunnel drops or queues the packet that started it.
- **The SA payload, KE, nonce and the NAT detection notifications** are all in message 1, as the table says. The other notifications advertise options (fragmentation of IKE messages, signature hash algorithms, redirection).
- **The port changed from 500 to 4500 at IKE_AUTH**, the subject of the next section.
- **`--list-sas`** shows the IKE SA (two 8-byte SPIs, one chosen by each side), the child SA `net` with an inbound and an outbound SPI, the mode `TUNNEL-in-UDP`, and the selectors. Each direction has its own SPI and counters.

---

## 4. NAT traversal

Two things go wrong when ESP meets NAT. ESP has no ports, so a NAT router doing port translation has nothing to multiplex on, and many NATs drop it. And anything that authenticates the outer addresses (AH) breaks when they are rewritten. The answer, standardised for ESP in RFC 3948, is to **put ESP inside UDP** when a NAT is present.

How the peers find out: in IKE_SA_INIT each side sends **NAT_DETECTION_SOURCE_IP** and **NAT_DETECTION_DESTINATION_IP**, hashes of the addresses and ports it believes it is using. The receiver recomputes the hashes from the packet it actually received; a mismatch means something rewrote the header. In the capture, `gwA` sent from `192.168.1.2` and `gwB` received from `203.0.113.1`, so both detected the NAT, and from IKE_AUTH on they used **UDP 4500**.

Details worth saying:

- IKE and ESP share port 4500. IKE packets on 4500 start with four zero bytes (the **non-ESP marker**), which lines up with the ESP SPI field; an SPI is never zero, so the receiver can tell them apart.
- **NAT keepalives**, one-byte UDP packets, keep the NAT mapping from expiring when the tunnel is idle. RFC 3948's default is to send one when nothing else has gone out for 20 seconds. They are for the NAT only, not a liveness check.
- One shared port means one NAT mapping and one firewall rule: UDP 500 and 4500, plus ESP (protocol 50) if NAT-T is not in use.
- The ESP-in-UDP packet in the capture is 162 bytes on Ethernet, 148 bytes of IP, for an 84-byte ping. Section 10 accounts for every byte.

---

## 5. When the tunnel does not come up

Most VPN tickets are configuration mismatches, and IKEv2 says which one in a notification. Each case below changes one setting on `gwB` and initiates from `gwA`:

```text
=== traffic selectors do not match (gwB expects 10.7.0.0/24, not 10.1.0.0/24)
$ swanctl --initiate --child net   (on gwA)
initiate failed: establishing CHILD_SA 'net' failed
[IKE] initiating IKE_SA site[1] to 203.0.113.2
[CFG] selected proposal: IKE:AES_GCM_16_128/PRF_HMAC_SHA2_256/ECP_256
[IKE] authentication of 'gwA.lab' (myself) with ECDSA_WITH_SHA256_DER successful
[IKE] establishing CHILD_SA net{2}
[ENC] generating IKE_AUTH request 1 [ IDi CERT N(INIT_CONTACT) CERTREQ IDr AUTH SA TSi TSr N(MOBIKE_SUP) N(ADD_4_ADDR) N(MULT_AUTH) N(EAP_ONLY) N(MSG_
[ENC] parsed IKE_AUTH response 1 [ IDr CERT AUTH N(MOBIKE_SUP) N(ADD_4_ADDR) N(TS_UNACCEPT) ]
[IKE] authentication of 'gwB.lab' with ECDSA_WITH_SHA256_DER successful
[IKE] IKE_SA site[1] established between 192.168.1.2[gwA.lab]...203.0.113.2[gwB.lab]
[IKE] received TS_UNACCEPTABLE notify, no CHILD_SA built
[IKE] failed to establish CHILD_SA, keeping IKE_SA
$ swanctl --list-sas   (on gwA)
site: #1, ESTABLISHED, IKEv2, 1b53b5631e2dce04_i* a9c4422916d5d197_r

=== no common proposal (gwB accepts only AES-256 with SHA-384 and P-384)
$ swanctl --initiate --child net   (on gwA)
initiate failed: establishing CHILD_SA 'net' failed
[IKE] initiating IKE_SA site[1] to 203.0.113.2
[ENC] parsed IKE_SA_INIT response 0 [ N(NO_PROP) ]
[IKE] received NO_PROPOSAL_CHOSEN notify error
$ swanctl --list-sas   (on gwA)
(no SAs)

=== gwB expects a different peer identity (gwC.lab)
$ swanctl --initiate --child net   (on gwA)
initiate failed: establishing CHILD_SA 'net' failed
[IKE] initiating IKE_SA site[1] to 203.0.113.2
[CFG] selected proposal: IKE:AES_GCM_16_128/PRF_HMAC_SHA2_256/ECP_256
[IKE] authentication of 'gwA.lab' (myself) with ECDSA_WITH_SHA256_DER successful
[IKE] establishing CHILD_SA net{2}
[ENC] generating IKE_AUTH request 1 [ IDi CERT N(INIT_CONTACT) CERTREQ IDr AUTH SA TSi TSr N(MOBIKE_SUP) N(ADD_4_ADDR) N(MULT_AUTH) N(EAP_ONLY) N(MSG_
[ENC] parsed IKE_AUTH response 1 [ N(AUTH_FAILED) ]
[IKE] received AUTHENTICATION_FAILED notify error
$ swanctl --list-sas   (on gwA)
(no SAs)
```

| Notification | Where it appears | Meaning | First thing to check |
|---|---|---|---|
| **TS_UNACCEPTABLE** | IKE_AUTH response; the IKE SA is up, no child SA | The traffic selectors do not match: the "proxy ID" mismatch | Local and remote subnets on both sides, and whether one side narrows them |
| **NO_PROPOSAL_CHOSEN** | IKE_SA_INIT response, nothing is up | No common algorithms (encryption, PRF, DH group) | The proposal lists, including the DH group |
| **AUTHENTICATION_FAILED** | IKE_AUTH response, nothing is up | The peer's identity, certificate, key or PSK was rejected | IDs, the trusted CA, certificate names and expiry, PSK |

The first case is the "phase 1 up, phase 2 down" question: strongSwan keeps the IKE SA (`failed to establish CHILD_SA, keeping IKE_SA`) and only the child SA fails. A proposal mismatch on the **child** SA (ESP algorithms or a PFS group) produces the same picture, with NO_PROPOSAL_CHOSEN inside IKE_AUTH. In a firewall product, the same three causes appear under vendor names (proxy IDs or crypto ACLs, IKE crypto profiles, peer IDs).

A triage order that works on any vendor:

1. Is IKE reaching the peer at all? UDP 500 and 4500 both ways, a capture on the outside interface.
2. Does IKE_SA_INIT complete? If not: proposals, or nothing is answering.
3. Does IKE_AUTH complete? If not: identities, certificates, PSK, clock (certificate validity).
4. Does the child SA come up? If not: selectors and ESP proposals.
5. Up but no traffic? Routing into the tunnel, the firewall policy on the inner traffic, NAT applied to traffic that should be exempt, MTU.

---

## 6. Rekeying and dead peer detection

SAs have lifetimes, by time and by volume, because a key should not encrypt unlimited data. IKEv2 replaces a child SA with **CREATE_CHILD_SA** carrying a REKEY_SA notification, and only then deletes the old one with an INFORMATIONAL exchange, so traffic never stops. Liveness is checked with an **empty INFORMATIONAL request**: if nothing has arrived from the peer for a while, send one, and if repeated retransmissions go unanswered, declare the peer dead (**dead peer detection**, DPD).

The lab rekeys by hand, then kills `gwB`'s IKE daemon without warning. `gwA` was configured with `dpd_delay = 5s`, a 1-second first retransmission timeout, a backoff base of 1.4 and 3 retries, so that the whole failure fits in a few seconds (strongSwan's defaults are far longer):

```text
$ CHILD_SAs before
  net: #2 INSTALLED
    in 1712038a
    out a2e2d6de
$ swanctl --rekey --child net
rekey completed successfully
$ CHILD_SAs after
  net: #2 DELETED
    in 1712038a
    out a2e2d6de
  net: #3 INSTALLED
    in 6f3ddc13
    out 0ca53faf
$ the rekey on the wire
  203.0.113.1  CREATE_CHILD_SA Initiator Request
  203.0.113.2  CREATE_CHILD_SA Responder Response
  203.0.113.1  INFORMATIONAL Initiator Request
  203.0.113.2  INFORMATIONAL Responder Response

$ kill gwB's IKE daemon (the peer vanishes without a goodbye) and wait
$ gwA's log, seconds after the peer vanished
    +3 s  sending DPD request
    +4 s  retransmit 1 of request with message ID 4
    +5 s  retransmit 2 of request with message ID 4
    +7 s  retransmit 3 of request with message ID 4
   +10 s  giving up after 3 retransmits
   +10 s  restarting CHILD_SA net
   +10 s  initiating IKE_SA site[2] to 203.0.113.2
   +11 s  retransmit 1 of request with message ID 0
   +12 s  retransmit 2 of request with message ID 0
   +14 s  retransmit 3 of request with message ID 0
   +17 s  giving up after 3 retransmits
```

- The rekey created child SA `#3` with **new SPIs** before deleting `#2`, and the wire shows exactly the two exchanges: CREATE_CHILD_SA, then INFORMATIONAL (the delete).
- After the kill, `gwA` sent a DPD request a few seconds later, retransmitted it with growing gaps, gave up, and, because `dpd_action = restart`, tried to build a new IKE SA, which also failed because nobody answers.
- With defaults the same sequence takes minutes, which is why production gateways tune DPD to the failover time they need, or rely on routing protocols or BFD over the tunnel for fast failover.

---

## 7. Remote access: addresses, users and split tunnels

A laptop does not bring a subnet; it needs an **address inside the corporate network**. IKEv2 provides one in IKE_AUTH with a **configuration payload**: the client sends a request (CPRQ) for an address, and the gateway replies (CPRP) with one from a pool, often with DNS servers and split-tunnel routes. The client then uses that **virtual IP** as the source of tunnelled traffic, and the gateway **narrows** the traffic selectors to that single address.

The lab turns `gwA` into a "laptop" that requests an address and `gwB` into a gateway with pool `10.3.0.0/24`:

```text
connections {
  ra {
    version = 2
    proposals = aes128gcm16-prfsha256-ecp256
    pools = staff
    local {
      auth = pubkey
      certs = gwB.pem
      id = gwB.lab
    }
    remote {
      auth = pubkey
      id = %any
    }
    children {
      corp {
        local_ts = 10.2.0.0/24
        esp_proposals = aes128gcm16
      }
    }
  }
}
pools {
  staff {
    addrs = 10.3.0.0/24
  }
}
```

```text
$ swanctl --initiate --child corp   (gwA acts as a laptop)
[ENC] generating IKE_AUTH request 1 [ ... CPRQ(ADDR) ... ]
[ENC] parsed IKE_AUTH response 1 [ ... CPRP(ADDR) ... ]
[IKE] installing new virtual IP 10.3.0.1
[IKE] CHILD_SA corp{1} established with SPIs 35cf7acb_i cde92a37_o and TS 10.3.0.1/32 === 10.2.0.0/24
initiate completed successfully
$ the address gwA now holds, and a ping to the corporate side sourced from it
ipsec0           UNKNOWN        10.3.0.1/32
2 packets transmitted, 2 received, 0% packet loss, time 1010ms
$ swanctl --list-sas   (on gwB, the gateway)
ra: #1, ESTABLISHED, IKEv2,
  remote 'gwA.lab' @ 203.0.113.1[4500] [10.3.0.1]
  corp: #1, reqid 1, INSTALLED, TUNNEL-in-UDP, ESP:AES_GCM_16-128
    local  10.2.0.0/24
    remote 10.3.0.1/32
```

The client received `10.3.0.1`, the child SA was narrowed to `10.3.0.1/32 === 10.2.0.0/24`, and a ping from the laptop reached the corporate host. The gateway shows the client's public address (the NAT router's) and its virtual IP side by side, which is the record an operator correlates with user logs.

What production adds:

- **User authentication**: a laptop's certificate proves the device, and **EAP** inside IKEv2 (EAP-TLS, or EAP-MSCHAPv2 against a directory) or SAML single sign-on proves the user. The gateway itself authenticates with a certificate the client must validate, exactly as in [WF 18](10_wifi/18_enterprise_wifi_authentication_and_attacks.md).
- **Split tunnelling**: send only corporate prefixes into the tunnel (smaller load, but traffic to the Internet bypasses corporate inspection) or everything (full inspection, more load and latency).
- **Posture**: checking the device (patched, disk encrypted, endpoint agent running) before or during the session. This is the bridge to zero trust (section 11).
- **Scale**: address pools, per-user policy, and many thousands of concurrent IKE SAs per gateway (section 12).

---

## 8. WireGuard

WireGuard is a deliberately small VPN protocol: one fixed cipher suite (ChaCha20-Poly1305, Curve25519, BLAKE2s), no negotiation, no certificates, public keys configured per peer, and a one-round-trip handshake based on the Noise IK pattern with an optional pre-shared key. Its protocol page fixes the message sizes: a 148-byte handshake initiation, a 92-byte response, a 64-byte cookie reply, and data messages with a 16-byte header and a 16-byte tag around a payload padded to 16 bytes.

The lab joins the same two sites with WireGuard (as `wireguard-go`, because the kernel module is absent):

```text
#!/bin/bash
# part4_wg.sh: the same two sites joined by WireGuard instead of IPsec
cd /home/claude/net27
pkill -f ipsec/charon; pkill wireguard-go; sleep 1; ./prog/topo.sh
umask 077; for g in gwA gwB; do wg genkey > out/$g.wgkey; wg pubkey < out/$g.wgkey > out/$g.wgpub; done
# the kernel here has no WireGuard module, so the same protocol runs in user space (wireguard-go) over a TUN device
./prog/wgns.sh start gwA; ./prog/wgns.sh start gwB; sleep 1
K=/home/claude/net27/out
ip netns exec nat tcpdump -ni na1 -w out/wg.pcap udp >/dev/null 2>&1 & sleep 1
./prog/wgns.sh gwB set wg0 listen-port 51820 private-key $K/gwB.wgkey peer $(cat out/gwA.wgpub) allowed-ips 10.1.0.0/24
./prog/wgns.sh gwA set wg0 private-key $K/gwA.wgkey peer $(cat out/gwB.wgpub) endpoint 203.0.113.2:51820 allowed-ips 10.2.0.0/24 persistent-keepalive 25
for g in gwA gwB; do ip -n $g link set wg0 up; done
ip -n gwA route add 10.2.0.0/24 dev wg0; ip -n gwB route add 10.1.0.0/24 dev wg0
sleep 1
echo '$ ip netns exec hA ping -c 3 10.2.0.10'
ip netns exec hA ping -c 3 -i 0.5 -W 2 10.2.0.10 | grep transmitted
sleep 1; pkill tcpdump; sleep 0.5
echo
echo '$ the packets on the wire (outside the NAT): UDP payload size and WireGuard message type'
tshark -r out/wg.pcap -T fields -e ip.src -e udp.srcport -e udp.dstport -e udp.length -e wg.type 2>/dev/null | head -6 | \
  awk -F'\t' '{t=($5==1)?"handshake initiation":($5==2)?"handshake response":($5==4)?"transport data":$5; printf "  %-12s %5s -> %-5s payload %3d bytes  %s\n",$1,$2,$3,$4-8,t}'
echo
echo '$ wg show wg0   (gwB learned gwA'"'"'s endpoint, the NAT router'"'"'s public address, from the handshake)'
./prog/wgns.sh gwB show wg0 | sed "s#$(cat out/gwB.wgpub)#<gwB public key>#; s#$(cat out/gwA.wgpub)#<gwA public key>#" | grep -vE "private key|^$|transfer|handshake"
echo
echo '$ cryptokey routing: hB pings hA from 10.9.9.9, outside the 10.2.0.0/24 that gwA allows for this peer'
ip -n hB addr add 10.9.9.9/32 dev hb0
ip netns exec gwA tcpdump -ni ga1 -w out/ga1.pcap udp >/dev/null 2>&1 &
ip netns exec gwA tcpdump -ni wg0 -w out/wg0.pcap >/dev/null 2>&1 & sleep 1
ip netns exec hB ping -c 2 -W 1 -I 10.9.9.9 10.1.0.10 | grep transmitted
sleep 1; pkill tcpdump; sleep 0.5
echo "  encrypted packets that reached gwA from the peer:     $(tshark -r out/ga1.pcap -Y 'wg.type==4' 2>/dev/null | wc -l)"
echo "  of those, decrypted packets gwA let out of the tunnel: $(tshark -r out/wg0.pcap -Y 'ip.src==10.9.9.9' 2>/dev/null | wc -l)"
```

```text
$ ip netns exec hA ping -c 3 10.2.0.10
3 packets transmitted, 3 received, 0% packet loss, time 1028ms

$ the packets on the wire (outside the NAT): UDP payload size and WireGuard message type
  203.0.113.1  43563 -> 51820 payload 148 bytes  handshake initiation
  203.0.113.2  51820 -> 43563 payload  92 bytes  handshake response
  203.0.113.1  43563 -> 51820 payload  32 bytes  transport data
  203.0.113.1  43563 -> 51820 payload 128 bytes  transport data
  203.0.113.2  51820 -> 43563 payload 128 bytes  transport data
  203.0.113.1  43563 -> 51820 payload 128 bytes  transport data

$ wg show wg0   (gwB learned gwA's endpoint, the NAT router's public address, from the handshake)
interface: wg0
  public key: <gwB public key>
  listening port: 51820
peer: <gwA public key>
  endpoint: 203.0.113.1:43563
  allowed ips: 10.1.0.0/24

$ cryptokey routing: hB pings hA from 10.9.9.9, outside the 10.2.0.0/24 that gwA allows for this peer
2 packets transmitted, 0 received, 100% packet loss, time 1004ms
  encrypted packets that reached gwA from the peer:     2
  of those, decrypted packets gwA let out of the tunnel: 0
```

Read it against the protocol:

- **148 and 92 bytes**, the initiation and the response, then a **32-byte** transport message with an empty payload. The responder may not send data until it has received a data packet from the initiator under the new keys, so the initiator sends an empty one to confirm them.
- **Data packets of 128 bytes** for an 84-byte ping: 16-byte header, 84 bytes padded to 96, and a 16-byte tag.
- **Roaming**: `gwB` was never told where `gwA` is. It learned the endpoint (the NAT router's public address and port) from the authenticated handshake, and it would update it if `gwA` moved. `persistent-keepalive` on the side behind NAT keeps the mapping alive, the same job as the IPsec keepalive.
- **Cryptokey routing**: each peer has a list of **allowed IPs**. On transmit it chooses the peer whose list contains the destination; on receive it drops any decrypted packet whose source is not in that peer's list. The last test proves it: two packets from the source `10.9.9.9` reached `gwA` correctly encrypted by a legitimate peer, and **none** left the tunnel, because `10.9.9.9` is not in `gwB`'s allowed IPs.
- **No unauthenticated state**: a WireGuard server does not answer unauthenticated packets at all, and under load replies with a cookie that the initiator must echo, so a scan of the port finds nothing.

**WireGuard or IPsec?**

| | IPsec with IKEv2 | WireGuard |
|---|---|---|
| Negotiation | Proposals, many algorithms | One fixed suite; a new version would replace it |
| Identity | Certificates, PSK, EAP for users | Static public keys per peer; user identity needs a layer on top |
| Interoperability | Every firewall, router and OS | Wide on hosts, less in network equipment |
| Code size and audit | Large | Small, designed to be auditable |
| Address assignment | Configuration payload | Static per peer, or a management layer |
| Hardware offload | Common in NICs and appliances | Less common |

The interview answer: IPsec when you need interoperability with existing gateways, certificate-based identity, standard compliance or hardware offload; WireGuard for simplicity, mesh overlays between hosts and fast roaming clients, with key distribution and user identity handled by a control plane on top (which is what commercial WireGuard-based products add).

---

## 9. TLS (SSL) VPNs

Remote-access products also offer VPNs over TLS. These were not run here (no TLS VPN server or client in the VM), so this section is from memory: check details before quoting.

- **Clientless** (browser) mode: the gateway is a reverse proxy that serves selected web applications through a portal. No tunnel and no client, but only for web-proxied applications.
- **Tunnel** (client) mode: a client builds a TLS connection to the gateway, authenticates the user, receives an address and routes, and sends IP packets inside the TLS connection, usually adding a **DTLS** (UDP) channel for the data when the network allows it.
- **Why the UDP channel matters**: tunnelling TCP inside a TCP connection stacks two retransmission and congestion loops. A loss on the outer connection stalls every inner connection and both layers' timers fire, which collapses throughput under loss ("TCP meltdown"). DTLS, ESP-in-UDP and WireGuard avoid it by carrying the inner packets over a datagram transport.
- **Why TLS VPNs exist anyway**: TCP 443 passes almost every firewall and proxy, where UDP 500/4500 may be blocked. Good clients try UDP first and fall back to TLS over TCP.

IPsec and TLS VPNs differ in the transport and in where the products came from, not in the three jobs of section 1. A newer option is tunnelling IP over HTTP/3 and QUIC (MASQUE); its status should be checked before you quote it.

---

## 10. Overhead, MTU and performance

Every tunnel shrinks the packet that fits. The model below adds the bytes for each tunnel type and finds the largest inner IPv4 packet that fits a 1500-byte link:

```python
# vpn_overhead.py: bytes each VPN adds to an inner IPv4 packet, and the largest inner packet that fits a link
def esp(inner, iv=8, icv=16, block=4, natt=True, outer_ip=20):
    """ESP tunnel mode (RFC 4303): SPI+seq 8, IV, payload, padding to the block size with 2 trailer bytes, ICV."""
    body = inner + 2
    pad = (-body) % block
    return outer_ip + (8 if natt else 0) + 8 + iv + body + pad + icv
def wireguard(inner, outer_ip=20):
    """WireGuard data message: 16-byte header, payload padded to 16, 16-byte tag, over UDP."""
    return outer_ip + 8 + 16 + inner + (-inner) % 16 + 16
def largest_inner(link_mtu, wrap):
    return max(n for n in range(68, link_mtu) if wrap(n) <= link_mtu)
cases = [("ESP AES-GCM, NAT-T", lambda n: esp(n)), ("ESP AES-GCM, no NAT", lambda n: esp(n, natt=False)),
         ("ESP AES-CBC + SHA-256", lambda n: esp(n, iv=16, icv=16, block=16, natt=False)), ("WireGuard over IPv4", wireguard),
         ("WireGuard over IPv6", lambda n: wireguard(n, outer_ip=40))]
print("%-24s %18s %18s" % ("tunnel", "84-byte ping ->", "largest inner, 1500"))
for name, f in cases: print("%-24s %18d %18d" % (name, f(84), largest_inner(1500, f)))
```

```text
tunnel                      84-byte ping -> largest inner, 1500
ESP AES-GCM, NAT-T                      148               1438
ESP AES-GCM, no NAT                     140               1446
ESP AES-CBC + SHA-256                   156               1438
WireGuard over IPv4                     156               1440
WireGuard over IPv6                     176               1408
```

And the same ping as the labs captured it:

```text
$ IP packet lengths of one 84-byte ping, as captured
  ESP AES-GCM with NAT-T (IPsec lab): 148 bytes
  WireGuard (WireGuard lab):          156 bytes
```

The model's 148 and 156 bytes match the captures. The working numbers: ESP with AES-GCM and NAT traversal costs 64 bytes on that ping and leaves about 1438 bytes for the inner packet. WireGuard over IPv4 leaves 1440, and its common default interface MTU of 1420 assumes an IPv6 outer header (1500 - 80). The failure when this is ignored is the same as in [NET 25](25_wan_and_service_provider_networking.md): small packets work and large ones hang, unless the tunnel's MTU is set, TCP MSS is clamped at the gateway, and ICMP "fragmentation needed" is allowed back. Many products also fragment before encryption to avoid fragmenting the outer ESP packets.

Data-plane performance points for a gateway (from memory, check before quoting):

- **The cipher choice matters**: AEAD modes (AES-GCM, ChaCha20-Poly1305) encrypt and authenticate in one pass, and AES-GCM runs fast on CPUs with AES instructions.
- **Per-SA ordering limits parallelism**: one SA has one sequence counter and one anti-replay window, so its packets tend to be processed on one core. One big tunnel can be limited to one core's speed, which is why gateways spread load across several SAs (several selectors, or a per-CPU SA extension) or use inline crypto offload in the NIC.
- **Anti-replay**: the receiver keeps a window of recent sequence numbers and drops duplicates or packets older than the window. Reordering in the network (or across cores) larger than the window causes valid packets to be dropped.

---

## 11. Zero trust, ZTNA and SASE

A VPN answers "may this device join the network?". Once joined, the device can usually reach much more than it needs, which is how one stolen credential becomes lateral movement. **Zero trust**, as NIST SP 800-207 frames it, removes the idea of a trusted internal network: every access to a **resource** is decided per request from the subject's identity, the device's state and the resource's policy, and the decision is enforced as close to the resource as possible. Its logical parts, by NIST's names:

- the **policy engine** (PE) makes the grant, deny or revoke decision;
- the **policy administrator** (PA) carries out the decision, telling the enforcement point to open or close the session;
- the **policy enforcement point** (PEP), a gateway or agent in the data path, enables, monitors and terminates the connection.

The PE and PA together form the policy decision point. A toy decision point, to make the idea concrete:

```python
# ztna.py: a zero-trust policy decision point: every request is decided from identity, device and resource, never from the network
POLICY = [  # (resource, groups allowed, device must be managed, minimum OS patch level)
    ("payroll-app", {"finance"}, True, 2026_11),
    ("wiki",        {"finance", "eng", "contractors"}, False, 0),
    ("build-farm",  {"eng"}, True, 2026_10)]
def decide(user_groups, device, resource):
    for res, groups, managed, patch in POLICY:
        if res != resource: continue
        if not user_groups & groups: return "deny: group"
        if managed and not device["managed"]: return "deny: unmanaged device"
        if device["patch"] < patch: return "deny: device not patched"
        return "allow (this session, re-checked on change)"
    return "deny: no rule"              # default deny: an unknown resource is never reachable
laptop = {"managed": True, "patch": 2026_11}; phone = {"managed": False, "patch": 2026_11}; old = {"managed": True, "patch": 2026_08}
for who, groups, dev, res in [("alice", {"finance"}, laptop, "payroll-app"), ("alice", {"finance"}, phone, "payroll-app"),
                              ("bob", {"eng"}, old, "build-farm"), ("carol", {"contractors"}, phone, "wiki"),
                              ("carol", {"contractors"}, phone, "build-farm"), ("bob", {"eng"}, laptop, "hr-db")]:
    print("%-6s %-12s %-12s -> %s" % (who, "managed" if dev["managed"] else "unmanaged", res, decide(groups, dev, res)))
```

```text
alice  managed      payroll-app  -> allow (this session, re-checked on change)
alice  unmanaged    payroll-app  -> deny: unmanaged device
bob    managed      build-farm   -> deny: device not patched
carol  unmanaged    wiki         -> allow (this session, re-checked on change)
carol  unmanaged    build-farm   -> deny: group
bob    managed      hr-db        -> deny: no rule
```

The rules are about groups, device state and the named application; no line mentions a subnet, and anything not named is denied. A real decision point adds continuous inputs (risk scores, threat intelligence, location, time) and re-evaluates sessions when they change.

- **ZTNA** (zero trust network access) is the product form: users reach **specific applications** through a broker or gateway after identity and posture checks, without being put on the network. Applications are often reached through outbound connections from a connector, so they need no inbound exposure at all.
- **SASE** (secure access service edge) delivers networking (SD-WAN) and security functions (secure web gateway, cloud access security broker, firewall as a service, ZTNA) from a cloud service close to the user, instead of backhauling traffic to a data centre. It is an architecture and market category; definitions vary by vendor.

The interview answer: a VPN gives network access, so security depends on what the network then allows; zero trust gives per-application access decided per request, and the VPN tunnel becomes one possible transport underneath, not the security boundary.

---

## 12. Design: a VPN gateway for tens of thousands of users

An outline to build a design answer on (no lab):

1. **Requirements**: concurrent tunnels, new tunnels per second at peak (Monday morning, or a failover that reconnects everyone), throughput per tunnel and in total, authentication methods, availability target.
2. **Control plane**: IKE processing is expensive (public-key operations and Diffie-Hellman), so tunnel setup rate is often the limit, not throughput. Use cookies and rate limits under load, spread IKE across cores, and keep user authentication (EAP, SAML, RADIUS) asynchronous so a slow directory does not stall the gateway.
3. **Data plane**: an SA table looked up by SPI, crypto on many cores or offloaded, flows spread across cores without breaking per-SA ordering, and anti-replay windows sized for that spread.
4. **Addresses and routing**: pools per region, returning routes for the pools into the network (or advertised dynamically), split-tunnel lists.
5. **High availability**: active-standby with SA state synchronisation (keys, sequence numbers, which must jump ahead after failover to avoid reuse), or active-active with clients spread by DNS or anycast and reconnecting on failure, which needs enough setup capacity for a reconnect storm.
6. **Observability**: per-tunnel state and counters, the notifications seen (section 5), DPD events, setup latency percentiles, user-to-address mapping for audit.
7. **Security**: certificate validation on clients, current algorithms, posture checks, and a path towards per-application access.

---

## 13. Common mistakes

- **Saying "IPsec uses port 500".** IKE uses UDP 500 and 4500; ESP is IP protocol 50, or UDP 4500 with NAT traversal.
- **Treating "phase 2 down" as a key problem.** It is nearly always mismatched selectors or child SA proposals; the IKE SA proves the keys and identities are fine.
- **Forgetting that each direction has its own SA and SPI.**
- **Blocking UDP 4500 or ESP at the firewall** and allowing only 500.
- **Ignoring the tunnel MTU**, giving a path-MTU black hole.
- **Putting a NAT rule in front of traffic that should go into the tunnel.** Traffic between the protected subnets usually needs a NAT exemption.
- **Running TCP inside TCP** without a UDP data channel.
- **Equating zero trust with "a better VPN".** It is per-resource, per-request access decided from identity and device state.
- **Assuming WireGuard identifies users.** It identifies keys; user identity, key distribution and revocation are a layer on top.

---

## 14. Interview questions

**Q1. What is an IPsec security association?**
One direction of protected traffic with its own keys, algorithms, sequence counter and lifetime, named by a 32-bit SPI. A tunnel needs at least one per direction.

**Q2. ESP or AH, tunnel or transport?**
ESP encrypts and authenticates and is what is deployed; AH only authenticates and covers the outer header, so it breaks under NAT. Tunnel mode wraps the whole packet (gateways); transport mode protects the payload (hosts).

**Q3. Walk the IKEv2 exchange.**
IKE_SA_INIT: proposals, Diffie-Hellman values, nonces and NAT detection, giving IKE SA keys. IKE_AUTH, encrypted: identities, certificates, AUTH over the earlier messages, and the first child SA with its selectors. Four messages.

**Q4. IKEv1 phase 1 and phase 2 in IKEv2 terms?**
Phase 1 builds the IKE (ISAKMP) SA, phase 2 the IPsec SAs. In IKEv2 the first child SA is built inside IKE_AUTH; more come from CREATE_CHILD_SA.

**Q5. Phase 1 is up, phase 2 is down. Why?**
Usually mismatched traffic selectors (proxy IDs), shown as TS_UNACCEPTABLE, or mismatched ESP or PFS proposals. The IKE SA existing proves identities and IKE keys are fine.

**Q6. What does NO_PROPOSAL_CHOSEN in IKE_SA_INIT mean?**
No common algorithm set for the IKE SA: encryption, PRF or Diffie-Hellman group.

**Q7. How does IKEv2 detect NAT, and what changes?**
Each side sends hashes of the addresses and ports it believes it uses; a mismatch with what arrived means NAT. The peers move to UDP 4500 and wrap ESP in UDP.

**Q8. Why does ESP need UDP to cross NAT?**
ESP has no ports for a NAT to translate and multiplex on; UDP gives it ports and a mapping the NAT understands.

**Q9. What keeps an idle NAT-T tunnel working?**
NAT keepalives, one-byte UDP packets sent when nothing else has gone out for about 20 seconds by default. They keep the NAT mapping, not liveness.

**Q10. How is a child SA rekeyed without dropping traffic?**
CREATE_CHILD_SA with REKEY_SA creates the new SAs first, then an INFORMATIONAL delete removes the old ones.

**Q11. How does dead peer detection work?**
When nothing has arrived for the DPD interval, send an empty INFORMATIONAL request, retransmit with backoff, and declare the peer dead after the retries fail; then clear, hold or restart, as configured.

**Q12. How does a remote client get an address?**
A configuration payload request in IKE_AUTH; the gateway answers with an address from a pool (and often DNS and routes) and narrows the selectors to that address.

**Q13. Explain WireGuard's handshake and cryptokey routing.**
A one-round-trip Noise IK handshake (148-byte initiation, 92-byte response) with fixed algorithms. Each peer has allowed IPs, used to choose the peer when sending and to filter decrypted packets' sources when receiving.

**Q14. WireGuard or IPsec for a new design?**
IPsec for interoperability, certificate identity and offload; WireGuard for simplicity, host meshes and roaming clients, with a control plane for keys and user identity.

**Q15. Why is TCP over TCP bad for a VPN?**
Two stacked retransmission and congestion loops: one outer loss stalls all inner flows and both timers fire. Use a datagram transport for the data.

**Q16. What is the inner MTU of an ESP-GCM tunnel with NAT-T on a 1500 link?**
About 1438 bytes for IPv4 (64 bytes of overhead on the lab's ping, verified in a capture). Set the tunnel MTU or clamp MSS, and allow ICMP.

**Q17. Why can one large IPsec tunnel be slow on a many-core gateway?**
One SA has one sequence counter and anti-replay window, so it tends to run on one core; spread across several SAs or offload.

**Q18. What is zero trust, in NIST's terms?**
No trusted network: each access to a resource is decided per request by a policy engine and administrator and enforced at an enforcement point, from identity, device and context.

**Q19. How is ZTNA different from a VPN?**
A VPN puts the device on a network; ZTNA brokers access to specific applications after identity and posture checks, often with no inbound exposure of the application.

**Q20. What is SASE?**
Networking (SD-WAN) and security services (web gateway, CASB, firewall, ZTNA) delivered from a cloud edge near users instead of a central data centre.

---

## 15. Scenarios and design questions

**S1. "A new branch tunnel shows phase 1 up and phase 2 down."**
*Where to practise:* the traffic selector case in section 5, with `swanctl --initiate` and the log.
*Approach:* read the notification, compare selectors and child proposals on both sides, check NAT exemptions, then routing.

**S2. "Remote users behind hotel Wi-Fi cannot connect; office users can."**
*Where to practise:* the NAT topology here, with UDP 4500 or 500 blocked by an `nft` rule on the NAT router.
*Approach:* NAT detection and port 4500, firewall rules on the path, a TLS fallback, keepalive timing for short NAT timeouts.

**S3. "Large file transfers over the VPN hang; small pages load."**
*Where to practise:* the overhead model in section 10, and a do-not-fragment ping through the lab tunnel.
*Approach:* compute the inner MTU, set the tunnel MTU or clamp MSS, allow ICMP, check fragmentation settings.

**S4. "After the primary gateway failed, users took ten minutes to reconnect."**
*Where to practise:* the DPD timings in section 6 with different settings.
*Approach:* DPD and retransmission timers, client reconnect behaviour, SA synchronisation or setup capacity on the standby, reconnect storm control.

**S5. "Design remote access for 50,000 employees."**
*Where to practise:* section 12, and the remote-access lab in section 7.
*Approach:* requirements, control-plane setup rate, data-plane parallelism, pools and routing, HA, user authentication and posture, a path to ZTNA.

**S6. "A contractor's laptop was compromised over the VPN and scanned internal servers. What changes?"**
*Where to practise:* the decision-point toy in section 11.
*Approach:* the cause (network-level access), segmentation, per-application access, posture and continuous evaluation, logging.

**S7. "Choose between IPsec and WireGuard to connect 2,000 Linux hosts across clouds."**
*Where to practise:* section 8's comparison, and both labs here.
*Approach:* key distribution and rotation, identity, NAT and roaming, throughput and offload, auditing and operability, the control plane you need either way.

---

## 16. Strong answers (outlines)

**S1.** (1) IKE SA up proves identities and IKE keys; (2) read TS_UNACCEPTABLE or NO_PROPOSAL_CHOSEN; (3) selectors and child proposals; (4) NAT exemption; (5) routing.
**S2.** (1) NAT detection; (2) UDP 500 and 4500 on the path; (3) keepalives against short NAT timeouts; (4) TLS fallback.
**S3.** (1) Overhead arithmetic; (2) DF ping; (3) MTU and MSS; (4) ICMP; (5) fragmentation before encryption.
**S4.** (1) Detection time; (2) client retry; (3) standby state and capacity; (4) staggered reconnect.
**S5.** (1) Numbers; (2) setup rate; (3) parallel data plane; (4) pools and routes; (5) HA; (6) identity and posture; (7) ZTNA path.
**S6.** (1) Network access was the flaw; (2) segment; (3) per-application access; (4) posture; (5) audit.
**S7.** (1) Key management; (2) identity; (3) NAT and roaming; (4) performance; (5) operations.

---

## 17. Cheat sheet, sources and caveats

| Topic | Say this |
|---|---|
| SA | One direction, its own keys and counters, named by an SPI |
| ESP / AH | ESP encrypts and authenticates; AH breaks under NAT |
| IKEv2 | IKE_SA_INIT (algorithms, DH, nonces, NAT-D), IKE_AUTH (identities, AUTH, first child SA): four messages |
| NAT-T | NAT-D hashes, move to UDP 4500, ESP in UDP, keepalives |
| Failures | TS_UNACCEPTABLE (selectors), NO_PROPOSAL_CHOSEN (algorithms), AUTHENTICATION_FAILED (identity) |
| Rekey | CREATE_CHILD_SA first, then delete the old SA |
| DPD | Empty INFORMATIONAL, backoff, give up, then act |
| Remote access | Configuration payload, virtual IP, narrowed selectors, EAP or SSO for users |
| WireGuard | 148/92-byte handshake, fixed suite, allowed IPs, roaming endpoints |
| MTU | ESP-GCM with NAT-T leaves about 1438; WireGuard over IPv4 1440, default MTU 1420 |
| Zero trust | PE and PA decide, PEP enforces, per request, no trusted network |

**Run fresh in this VM** (strongSwan 5.9.13 `charon` with the `kernel-libipsec` user-space ESP stack, `wireguard-go` 0.0.20230223 with `wg`, `nft`, `tcpdump`, `tshark`, `openssl`, Python 3, all in network namespaces): the IKEv2 exchange with ECDSA certificates and its capture inside and outside the NAT; the three misconfigurations and their notifications; a manual rekey and a dead peer detection run; a remote-access client receiving a virtual IP through a configuration payload; the WireGuard handshake, data and cryptokey-routing test; the overhead model checked against both captures; the zero-trust decision toy. The output shown is from one clean run of all parts in order.

**Fetched and read** (check the pages before quoting): RFC 7296 (the initial exchanges, CREATE_CHILD_SA and rekeying, INFORMATIONAL and liveness, traffic selector narrowing, cookies, the non-ESP marker on port 4500); RFC 3948 (UDP encapsulation of ESP, the shared port, the non-ESP marker, keepalive format and default timing, transport-mode checksum handling); the WireGuard protocol page (primitives, Noise IKpsk2, message sizes, timers, cookie reply, data format); search results describing NIST SP 800-207's components (policy engine, policy administrator, enforcement point) and tenets, read in summary only.

**From memory** (check before quoting): IKEv1 phase names and modes; AH and ESP header details beyond RFC 3948's points; TLS VPN modes, DTLS and the TCP-over-TCP explanation; MASQUE; AES-GCM performance claims; per-CPU SAs and inline offload; ZTNA and SASE as product categories; the HA and design outline.

**Not run, and why:** this VM's kernel has no IPsec transforms (`ip xfrm` rejects ESP), no WireGuard module and no bonding, VRF or tunnel devices, so ESP ran in strongSwan's user-space stack over a TUN device and WireGuard as `wireguard-go`. The wire protocols are the same, but performance numbers would not represent kernel or hardware data planes, so none are given. No TLS VPN, EAP user authentication, SAML, posture agent, ZTNA broker or high-availability pair was run. Timings in the DPD run use shortened timers (1-second first retransmission, 3 retries) and move by about a second between runs.

Earlier and later: [NET 08](08_application_protocols_dns_http_tls.md), [NET 09](09_network_security_firewalls_ips_dpi.md), [NET 25](25_wan_and_service_provider_networking.md) and [WF 18](10_wifi/18_enterprise_wifi_authentication_and_attacks.md); the [networking plan](00_plan.md) lists what comes next.
