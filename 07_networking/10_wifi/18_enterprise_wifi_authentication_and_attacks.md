# WF 18: Enterprise Wi-Fi authentication: 802.1X, EAP, RADIUS, certificates and the attacks that matter

*Part of the [networking plan](../00_plan.md) · You need: [WF 04](04_wifi_security.md) (WPA2, WPA3 and the 4-way handshake), [WF 05](05_wifi_roaming_and_radio_management.md) (roaming), [WF 15](15_wifi_multicast_privacy_onboarding_and_interworking.md) (onboarding and privacy) and [NET 09](../09_network_security_firewalls_ips_dpi.md) (security basics)*

Enterprise Wi-Fi is where a platform engineer meets identity. The access point does not know who a user is; it relays an exchange between a client and an authentication server and then enforces the answer. A weak answer to "how does WPA2-Enterprise work" recites "802.1X with RADIUS". A strong answer names the three roles, says which protocol runs on each hop (EAP over EAPOL on the radio link, EAP inside RADIUS from the AP to the server), says where the keys come from (the server and the client derive the same master key, and the AP receives it inside the Access-Accept), and says **what makes the whole thing secure or insecure in practice: whether the client validates the server's certificate.** Then it covers the operational parts that fill the on-call queue: certificate expiry, VLAN assignment, session disconnect, and transition-mode settings.

This tutorial is defensive. It explains how enterprise authentication is built and configured, shows a working lab (a wired 802.1X authenticator, a supplicant and a RADIUS server, all real `hostapd` and `wpa_supplicant` processes, with EAP-TLS and PEAP over RADIUS), and describes the known attacks by **what they are and how to defend against them**, without tooling or steps. The VM has no wireless hardware, so the lab uses the wired 802.1X driver. The authentication, RADIUS and certificate parts are identical to Wi-Fi; the radio-specific parts (4-way handshake, PMF, roaming) are explained and not run. Section 17 lists what was run, fetched, from memory and not run.

**By the end you can:**

- name the three 802.1X roles and the protocol on each link, and trace an EAP-TLS login packet by packet;
- explain what is inside the RADIUS Access-Request and Access-Accept, including the attributes that give a user a VLAN;
- choose between EAP-TLS, PEAP-MSCHAPv2, EAP-TTLS and EAP-FAST for a given environment, and say what TLS 1.3 (RFC 9190) changes;
- explain why server certificate validation is the central control, show what a client does when the CA does not match, and list the client settings that make it work;
- run the certificate checks that prevent the commonest outage, an expired RADIUS certificate;
- disconnect or re-authorise a session with RADIUS change of authorisation;
- describe how the master key reaches the AP, how roaming avoids a full re-authentication, and what WPA3-Enterprise changes;
- explain WPA3 transition mode and its downgrade risk, and the configuration that closes it;
- describe evil twin or rogue AP, KRACK, FragAttacks and Dragonblood at the level an interview expects, with the defence for each.

---

## 1. The picture

```mermaid
sequenceDiagram
  participant S as Supplicant (client)
  participant A as Authenticator (AP)
  participant R as RADIUS server
  S->>A: EAPOL-Start
  A->>S: EAP-Request / Identity
  S->>A: EAP-Response / Identity
  A->>R: Access-Request (EAP-Message)
  R->>A: Access-Challenge (EAP-Message)
  A->>S: EAP-Request (method data)
  S->>A: EAP-Response
  Note over S,R: repeats for the method, for example a TLS handshake
  R->>A: Access-Accept (EAP-Success, MSK, VLAN)
  A->>S: EAP-Success
  Note over S,A: 4-way handshake with keys derived from the MSK
```

| Hop | Protocol | What it carries |
|---|---|---|
| Client to AP | **EAPOL** (EAP over LAN, 802.1X) | EAP packets, before any data is allowed |
| AP to server | **RADIUS** (UDP 1812) | The same EAP packets inside an `EAP-Message` attribute, plus attributes about the session |
| AP controls | The port | Only EAPOL is passed until the server says accept; then the port is authorised |

The AP is a relay: it does not understand the EAP method (TLS, PEAP, ...). That is why a new method needs no AP change, and why the **server's behaviour** and the **client's validation** decide the security.

---

## 2. The lab

Two network namespaces joined by a virtual wire stand in for a client and an AP. Inside the AP namespace two `hostapd` processes run: one is the **authenticator** on the wire (driver `wired`), the other is a **RADIUS server** with a built-in EAP server (driver `none`), listening on loopback. The client runs `wpa_supplicant` with the wired driver. This is a different path from a normal AP-to-RADIUS-server deployment only in that both sit on one host.

```text
interface=va
driver=wired
ieee8021x=1
eap_reauth_period=0
auth_server_addr=127.0.0.1
auth_server_port=1812
auth_server_shared_secret=s3cret
nas_identifier=lab-ap
logger_stdout=-1
logger_stdout_level=1
radius_das_port=3799
radius_das_client=127.0.0.1 s3cret
```

The RADIUS server, its user file (the attributes under `client.lab` give that identity a VLAN). The shared secret in `clients` is the same string as `auth_server_shared_secret`:

```text
interface=lo
driver=none
radius_server_clients=/home/claude/wf18/conf/clients
radius_server_auth_port=1812
eap_server=1
eap_user_file=/home/claude/wf18/conf/eap_users
ca_cert=/home/claude/wf18/pki/ca.pem
server_cert=/home/claude/wf18/pki/server.pem
private_key=/home/claude/wf18/pki/server.key
logger_stdout=-1
logger_stdout_level=1
```

```text
"client.lab" TLS
radius_accept_attr=64:d:13
radius_accept_attr=65:d:6
radius_accept_attr=81:s:20
"alice" PEAP
"alice" MSCHAPV2 "wonderland" [2]
```

A private certificate authority issued the server certificate (name `radius.lab`, usage server authentication) and the client certificate (usage client authentication), all created with `openssl`. The checks an operator runs on such certificates are scripted below, and are the same checks that prevent an expiry outage (section 7):

```python
# certs.py: the checks an operator runs on RADIUS and client certificates: issuer, usage, name, days left
import subprocess, datetime, sys
def info(path):
    g = lambda *a: subprocess.run(["openssl", "x509", "-in", path, "-noout", *a], capture_output=True, text=True).stdout.strip()
    end = datetime.datetime.strptime(g("-enddate").split("=")[1], "%b %d %H:%M:%S %Y %Z")
    eku = [l.strip() for l in g("-ext", "extendedKeyUsage,subjectAltName").split("\n")[1:] if l.strip()]
    return g("-subject").replace("subject=", ""), g("-issuer").replace("issuer=", ""), (end - datetime.datetime.utcnow()).days, eku
for p in sys.argv[1:]:
    s, i, days, eku = info(p)
    print("%-10s subject=%-14s issuer=%-14s days_left=%-3d %s" % (p.split("/")[-1], s, i, days, "; ".join(eku)))
```

```text
ca.pem     subject=CN = Lab Root CA issuer=CN = Lab Root CA days_left=29
server.pem subject=CN = server.lab issuer=CN = Lab Root CA days_left=29  TLS Web Server Authentication; X509v3 Subject Alternative Name:; DNS:radius.lab
client.pem subject=CN = client.lab issuer=CN = Lab Root CA days_left=29  TLS Web Client Authentication
```

---

## 3. EAP-TLS, packet by packet

EAP-TLS authenticates **both** sides with certificates: no password exists to guess, steal or phish, which is why it is the recommended method wherever clients can hold certificates (managed laptops and phones). The supplicant configuration:

```text
ctrl_interface=/tmp/wpa_sta
ap_scan=0
network={
  key_mgmt=IEEE8021X
  eap=TLS
  identity="client.lab"
  ca_cert="/home/claude/wf18/pki/ca.pem"
  client_cert="/home/claude/wf18/pki/client.pem"
  private_key="/home/claude/wf18/pki/client.key"
  eapol_flags=0
}
```

The EAP exchange on the wire (captured on the link with `tshark`): an Identity round trip, then repeated TLS records carried in EAP, then Success.

```text
$ EAP packets on the link, in order (tshark)
 1 Request Identity
 2 Response Identity
 3 Request TLS
 4 Response TLS
 5 Request TLS
 6 Response TLS
 7 Request TLS
 8 Response TLS
 9 Request TLS
10 Response TLS
11 Request TLS
12 Response TLS
13 Success
```

Packets 3 to 12 are the TLS handshake split into fragments: certificates are bigger than one EAP packet. The supplicant logs what it verified: the server certificate chain and the server name from the SAN.

```text
$ supplicant log (CTRL-EVENT lines)
CTRL-EVENT-EAP-METHOD EAP vendor 0 method 13 (TLS) selected
CTRL-EVENT-EAP-PEER-ALT depth=0 DNS:radius.lab
CTRL-EVENT-EAP-PEER-CERT depth=0 subject='/CN=server.lab'
CTRL-EVENT-EAP-SUCCESS EAP authentication completed successfully
```

On the authenticator side, the state moves from unauthorised to authorised:

```text
va: STA f2:a0:e5:fa:76:22 IEEE 802.1X: unauthorizing port
va: STA f2:a0:e5:fa:76:22 IEEE 802.1X: authorizing port
va: STA f2:a0:e5:fa:76:22 IEEE 802.1X: authenticated - EAP type: 13 (TLS)
```

---

## 4. RADIUS: what the AP and server say to each other

The same login, seen on the AP-to-server link. The EAP packets travel inside `EAP-Message` attributes; RADIUS packets are limited in size, so large EAP packets are split into 253-byte segments.

```text
$ tshark on the RADIUS link: packets by code
6 Access-Request
5 Access-Challenge
1 Access-Accept

$ the Access-Accept attributes
t=EAP-Message(79) l=6 Last Segment[1]
t=Vendor-Specific(26) l=58 vnd=Microsoft(311)
t=Vendor-Specific(26) l=58 vnd=Microsoft(311)
t=EAP-Key-Name(102) l=67 (binary)
t=Tunnel-Type(64) l=6 Tag=0x00 val=VLAN(13)
t=Tunnel-Medium-Type(65) l=6 Tag=0x00 val=IEEE-802(6)
t=Tunnel-Private-Group-Id(81) l=4 val=20
t=Message-Authenticator(80) l=18 (HMAC-MD5)

$ attributes the authenticator added to the Access-Request
t=Called-Station-Id(30) l=20 val=DE-82-37-13-8C-07:
t=Calling-Station-Id(31) l=19 val=F2-A0-E5-FA-76-22
t=Framed-MTU(12) l=6 val=1400
t=NAS-Identifier(32) l=8 val=lab-ap
t=NAS-Port-Type(61) l=6 val=Wireless-802.11(19)
t=Service-Type(6) l=6 val=Framed(2)
t=User-Name(1) l=12 val=client.lab
```

Read the three groups of attributes:

- **In the Access-Request**: who and where. `User-Name` (the identity from EAP), `Calling-Station-Id` (the client's MAC), `Called-Station-Id` (the AP/BSSID, usually with the SSID), `NAS-Identifier` or `NAS-IP-Address` (which AP), `NAS-Port-Type` (wireless 802.11), `Framed-MTU`. Servers write policy on these.
- **In the Access-Accept, the keys**: the two Microsoft vendor-specific attributes are `MS-MPPE-Send-Key` and `MS-MPPE-Recv-Key`, which together carry the **MSK** (master session key) to the AP, encrypted with the shared secret. The AP derives the PMK from it, and the 4-way handshake then keys the radio link. The server never sees the radio keys.
- **In the Access-Accept, the policy**: `Tunnel-Type=VLAN (13)`, `Tunnel-Medium-Type=IEEE-802 (6)` and `Tunnel-Private-Group-Id=20` tell the AP to put this user in VLAN 20. This is **dynamic VLAN assignment**. Other common policy attributes are `Filter-Id` (a named ACL), `Session-Timeout`, and vendor attributes for roles and bandwidth.

`Message-Authenticator` (HMAC-MD5) protects the packet, and the shared secret protects the key attributes. RADIUS over UDP with MD5 is old; the answer for untrusted paths is to carry RADIUS inside IPsec or use RADIUS over TLS (RADSEC, from memory), and to use long random shared secrets.

---

## 5. Choosing the EAP method

| Method | Server auth | Client auth | Needs a client cert? | Typical use |
|---|---|---|---|---|
| **EAP-TLS** | Certificate | Certificate | Yes | Managed devices, highest assurance |
| **PEAP-MSCHAPv2** | Certificate (client must validate it) | Password in a TLS tunnel | No | Legacy, directory passwords |
| **EAP-TTLS** | Certificate | Password in a TLS tunnel, any inner method | No | Wider inner-method choice |
| **EAP-FAST** | PAC or certificate | Tunnel with inner method | No | Cisco-centric deployments (from memory) |

The decision in an interview: **use EAP-TLS where you can issue and manage client certificates** (MDM, device management); use a tunnelled password method only where you cannot, and then the client's server-certificate validation is what protects the password. PEAP-MSCHAPv2's inner exchange is weak by modern standards if the tunnel is ever set up with the wrong server, which is why the next section matters. The same lab ran PEAP-MSCHAPv2 with the right CA:

```text
--- supplicant
CTRL-EVENT-EAP-METHOD EAP vendor 0 method 25 (PEAP) selected
CTRL-EVENT-EAP-PEER-ALT depth=0 DNS:radius.lab
CTRL-EVENT-EAP-PEER-CERT depth=0 subject='/CN=server.lab'
CTRL-EVENT-EAP-SUCCESS EAP authentication completed successfully
--- authenticator
RADIUS message: code=2 (Access-Accept) identifier=8 length=227
va: STA f2:a0:e5:fa:76:22 IEEE 802.1X: authorizing port
```

**TLS 1.3 and EAP-TLS (RFC 9190).** Identity privacy becomes mandatory (the client should not send a permanent name in the clear: use an anonymous outer identity); certificates are encrypted in TLS 1.3, so the privacy workaround from TLS 1.2 is no longer needed; session tickets allow resumption with forward secrecy; revocation checking is required for the chain; key derivation uses the TLS exporter instead of the TLS 1.2 PRF. Mixed-version deployments are a common source of failures: check the client and server TLS versions when a new OS release breaks logins.

---

## 6. Server certificate validation is the control

A tunnelled method sends the client's secret (a password or its hash) **inside the TLS tunnel to whoever the client believes the server is**. If the client does not check that the server certificate chains to the right CA **and** has the right name, any network that offers the same SSID can complete the tunnel and receive the credential. This is the mechanism behind the evil-twin attack on enterprise networks, and the defence is entirely on the client and its configuration.

The lab shows the correct behaviour: the same PEAP supplicant pointed at the wrong CA refuses to continue and sends **no inner authentication at all**.

```text
--- supplicant
CTRL-EVENT-EAP-FAILURE EAP authentication failed
CTRL-EVENT-EAP-METHOD EAP vendor 0 method 25 (PEAP) selected
CTRL-EVENT-EAP-PEER-ALT depth=0 DNS:radius.lab
CTRL-EVENT-EAP-PEER-CERT depth=0 subject='/CN=server.lab'
CTRL-EVENT-EAP-TLS-CERT-ERROR reason=1 depth=1 subject='/CN=Lab Root CA' err='self-signed certificate in certificate chain'
Certificate verification failed, error 19 (self-signed certificate in certificate chain) depth 1 for '/CN=Lab Root CA'
--- authenticator
RADIUS message: code=3 (Access-Reject) identifier=3 length=50
RADIUS server indicated WLAN-Reason-Code 23 in Access-Reject for f2:a0:e5:fa:76:22
va: STA f2:a0:e5:fa:76:22 IEEE 802.1X: unauthorizing port
```

The supplicant reports `self-signed certificate in certificate chain`, aborts the TLS handshake and the authenticator sees an Access-Reject. In the wrong-CA run the client logged 0 inner MSCHAPv2 exchanges; in the correct run it logged 2. The password was never offered to a server that failed validation.

The checklist that makes this real on a fleet:

- Pin the **CA** (a specific private CA or a short list of public CAs) and require the **server name** (`domain_suffix_match` in `wpa_supplicant`, or the server-name field in an MDM profile).
- Push the profile with **MDM**, so users are not asked "trust this certificate?", a prompt people click through.
- Do not use a public CA you do not control as the only anchor for names you do not control: pinning the name matters as much as pinning the CA.
- Prefer EAP-TLS, where the client also proves possession of a private key and there is no reusable password.
- Turn on identity privacy: an anonymous outer identity keeps usernames out of the clear.

---

## 7. Certificate lifecycle

Most enterprise-Wi-Fi outages are not attacks. They are an **expired RADIUS server certificate**, which makes every client fail validation at the same moment. The `certs.py` output in section 2 is the check: issuer, key usage, name and days left. Practices that prevent the outage:

- Monitor the days left on the **server certificate, the issuing CA and the clients' certificates**, and alert at 60, 30 and 14 days.
- Renew the server certificate **before** expiry with the same name and CA, so pinned clients keep working. If the CA changes, push the new trust anchor to clients first.
- Set the usage correctly: **server authentication** on the server certificate, **client authentication** on client ones. Some clients reject a mismatch.
- Check revocation: RFC 9190 requires revocation checking for the chain, with OCSP stapling at the server.
- Keep the CA key offline, use short-lived client certificates with automated enrolment (SCEP or EST, from memory), and have a documented process to revoke a lost device.

---

## 8. Dynamic VLAN and roles

The Access-Accept attributes in section 4 are the whole mechanism: the AP reads `Tunnel-Private-Group-Id` and places the station in that VLAN. What to know for an interview:

- The VLAN must exist on the AP's uplink, or the user authenticates and gets no connectivity (a common misconfiguration: "authenticated, no IP").
- The same SSID can place different users in different VLANs, which replaces one SSID per department.
- Roles and ACLs by name (`Filter-Id`) scale better than VLANs when there are many user groups. The policy engine, usually the RADIUS server, decides the attribute from group membership or a certificate field.
- Broadcast and multicast are per VLAN, so the VLAN choice also decides the multicast and airtime load.

---

## 9. Change of authorisation and disconnect

Authentication happens once; policy changes later. RADIUS **Dynamic Authorization (RFC 5176)** lets the server, or a policy system, talk to the AP: a **Disconnect-Request** (code 40) ends a session, and a **CoA-Request** (code 43) changes its authorisation, for example a new VLAN or ACL after a posture check. They go to **UDP 3799** on the AP, are authenticated with the shared secret, and identify the session by attributes such as `Calling-Station-Id`. The reply is an ACK or a NAK.

The lab sends a Disconnect-Request for the client that logged in with EAP-TLS. The script builds a standard RFC 5176 packet; the authenticator matches the session, drops the port to unauthorised and answers with a Disconnect-ACK:

```python
# das.py: send a RADIUS Disconnect-Request (RFC 5176) to the authenticator for one station
import socket, hashlib, struct, sys
secret = b"s3cret"; mac = sys.argv[1].upper().replace(":", "-").encode()
attrs = bytes([31, 2 + len(mac)]) + mac                       # Calling-Station-Id
pkt = bytes([40, 7]) + struct.pack("!H", 20 + len(attrs)) + b"\0" * 16 + attrs   # code 40 = Disconnect-Request
auth = hashlib.md5(pkt + secret).digest()                     # Request Authenticator = MD5(packet with zero authenticator + secret)
pkt = pkt[:4] + auth + attrs
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); s.settimeout(3); s.sendto(pkt, ("127.0.0.1", 3799))
r = s.recv(512); print("reply code", r[0], {41: "Disconnect-ACK", 42: "Disconnect-NAK"}.get(r[0], "?"))
```

```text
$ port state before
va: STA f2:a0:e5:fa:76:22 IEEE 802.1X: authorizing port
va: STA f2:a0:e5:fa:76:22 IEEE 802.1X: authenticated - EAP type: 13 (TLS)
$ python3 das.py f2:a0:e5:fa:76:22   (Disconnect-Request to UDP 3799)
reply code 41 Disconnect-ACK
$ authenticator log after
va: STA f2:a0:e5:fa:76:22 IEEE 802.1X: unauthorizing port
RADIUS DAS: Calling-Station-Id match
RADIUS DAS: Found a matching session f2:a0:e5:fa:76:22 - disconnecting
```

Operational points: the request must come from a configured client (address and secret), the firewall must allow UDP 3799 toward the AP, and a CoA that changes a VLAN may force the client to renew its address. Because the secret is MD5-based, restrict DAS to a management network.

---

## 10. Keys, roaming and WPA3-Enterprise

The MSK that arrived in the Access-Accept becomes the **PMK** on the AP, and the 4-way handshake derives the per-session keys from it with the two nonces. Authentication is therefore the slow part (a full EAP exchange is several round trips including a RADIUS hop), and roaming would be painful if every move repeated it. The standard answers (from memory, check before quoting):

- **PMK caching**: the client and AP remember the PMK for the same AP, so a return to a previous AP skips EAP.
- **Opportunistic key caching (OKC)** or **802.11r fast transition**: the PMK is derived or distributed so that the new AP can accept the client without contacting the RADIUS server (802.11r also shortens the handshake).
- **Session timeouts**: a `Session-Timeout` forces re-authentication, and too short a value creates load and roaming gaps.

**WPA3-Enterprise** keeps 802.1X and EAP but requires **protected management frames (PMF)** and offers an optional **192-bit security mode** with stronger cipher suites (GCMP-256, a 384-bit key-derivation, and certificates and TLS suites of matching strength). Its aim is to remove the weakest options (no TKIP, PMF always on), not to replace EAP. The things to say: same authentication architecture, mandatory PMF, a high-assurance mode for regulated networks.

---

## 11. WPA3 transition mode and what it risks

**Transition mode** lets WPA2 and WPA3 clients share one SSID so a network can be upgraded without breaking old devices. For personal networks that means WPA2-PSK and WPA3-SAE together; for enterprise it means WPA2-Enterprise and WPA3-Enterprise together, with PMF *optional*. The risk is the same in both: **the network is only as strong as its weakest allowed mode.** An attacker who can offer or force the weaker mode, or who can deauthenticate clients when PMF is optional, gets the weaker mode's protection, so a WPA3 client is not guaranteed WPA3 behaviour.

The defensive steps, in order:

1. Inventory the clients that really need the older mode and give them a **separate SSID or VLAN**.
2. Move everyone else to **WPA3-only** (SAE for personal, WPA3-Enterprise for 802.1X) with **PMF required** (`ieee80211w=2` in `hostapd`).
3. Where you must keep transition mode, enable PMF as **optional** at minimum, monitor for downgrade attempts with a wireless IDS, and set a retirement date.
4. Disable legacy options such as TKIP and WPA1.

A `hostapd` fragment for a WPA3-Enterprise-only SSID looks like this (not run: the VM has no radio, so this comes from the `hostapd` documentation and memory, check the option names for your version):

```text
ssid=corp
wpa=2
wpa_key_mgmt=WPA-EAP-SHA256
ieee80211w=2
rsn_pairwise=CCMP
ieee8021x=1
auth_server_addr=10.0.0.10
auth_server_shared_secret=<long random secret>
```

---

## 12. The attacks to know, and the defence for each

An interview rarely asks for exploit steps. It asks whether you know what the attack is, why it worked and what you would change. In the table, the defence is the answer.

| Attack | What it is | Why it worked | Defence |
|---|---|---|---|
| **Evil twin or rogue AP** | An AP that offers a trusted network's name to lure clients | Clients that do not validate the RADIUS server certificate, or open and PSK networks with no server identity | Validate the server certificate and name (section 6), use EAP-TLS, push profiles by MDM, run a **WIPS** that detects rogue and impersonating APs |
| **Deauthentication floods** | Forged management frames that disconnect clients | Management frames were unprotected in WPA2 | **PMF** (802.11w), required on WPA3; WIPS detection |
| **KRACK (2017)** | Replaying a handshake message makes a client reinstall an already-used key and reset nonce and replay counters | A flaw in how the 4-way handshake implementations handled retransmitted message 3 (a protocol-level specification weakness) | Patch **clients** (and APs for roaming functions); the fix is a patch, not a configuration |
| **Kr00k (2019, CVE-2019-15126)** | After a disassociation, frames still waiting in a vulnerable chip's transmit buffer went out encrypted with an all-zero key, so a nearby listener could decrypt them | A chip firmware bug in Broadcom and Cypress FullMac chips: the pairwise key was cleared on disassociation but the buffered frames were still sent; similar bugs were later found in other vendors' chips | Chip and device firmware patches on both clients and APs; PMF makes forced disassociation harder; TLS or VPN above the radio |
| **FragAttacks (2021)** | A family of design and implementation flaws in frame aggregation and fragmentation handling | Several were flaws in the standard itself, the rest in implementations | Firmware patches, TLS or VPN above the radio for sensitive traffic, and keeping APs updated |
| **Dragonblood (2019)** | Side-channel and downgrade weaknesses in WPA3's SAE handshake (and in EAP-pwd) | Early implementation and design choices in the password element derivation, and transition-mode downgrade | Patched implementations, the standard's revisions, WPA3-only where possible |
| **Offline password guessing** | Capturing a handshake or inner exchange and guessing the password | Weak passphrases and weak inner methods | EAP-TLS (no password), long random PSKs, SAE (resists offline guessing), MSCHAPv2 only inside a validated tunnel |

The pattern across the table is the useful answer: **authentication ties the client to the right server, management frames are protected, and the software is patched**. Two defences cover most of the list: certificate-based authentication with strict server validation, and PMF with WPA3-only networks.

**WIPS** (wireless intrusion prevention) is the monitoring layer: dedicated sensors or APs in monitor mode classify neighbouring devices as authorised, neighbour or rogue (an AP on your wired network, or a copy of your SSID), and either alert or contain. The interview points are false positives from neighbours, legal limits on containment, and the need to correlate with the wired side (a rogue AP is one that is on your network).

---

## 13. Common mistakes

- **Treating "802.1X" as the security.** The method and the client's server validation are the security; 802.1X is the framing.
- **Letting users accept the server certificate by clicking "trust".** Push the CA and server name in the profile.
- **Using PEAP-MSCHAPv2 without a CA and name pin.** That sends a credential hash to whoever answers.
- **Forgetting the RADIUS certificate expiry.** All clients fail at once.
- **A dynamic VLAN that is not trunked to the AP.** "Authenticated, no IP."
- **A weak or reused RADIUS shared secret,** or RADIUS over an untrusted path with no IPsec or RADSEC.
- **Leaving transition mode on indefinitely.** The weaker mode becomes the real security.
- **Blocking UDP 3799 and wondering why CoA does nothing.**
- **Using the same AP, same session timeout and same cache settings and being surprised by roaming delay.**

---

## 14. Interview questions

**Q1. Name the 802.1X roles and the protocol between each.**
Supplicant, authenticator (AP) and authentication server. EAPOL between supplicant and AP, RADIUS between the AP and server.

**Q2. Why does the AP not understand the EAP method?**
It relays EAP packets in `EAP-Message` attributes. Methods can change without an AP change, and the server and client decide the security.

**Q3. How does the AP get the key to start the 4-way handshake?**
The server sends the MSK in the Access-Accept (MS-MPPE key attributes, protected with the shared secret); the AP derives the PMK from it.

**Q4. EAP-TLS versus PEAP-MSCHAPv2?**
EAP-TLS authenticates both sides with certificates and has no password. PEAP authenticates the server with a certificate and the client with a password inside the tunnel, so the client's server validation is essential.

**Q5. What makes an evil twin against an enterprise network work, and what stops it?**
Clients that skip or are talked into skipping server certificate validation. Pin the CA and name, use MDM, prefer EAP-TLS, run a WIPS.

**Q6. What did the lab show when the CA did not match?**
The supplicant aborted the TLS handshake (`self-signed certificate in certificate chain`), the server saw a reject, and no inner authentication was ever sent.

**Q7. What are the key attributes in an Access-Accept for dynamic VLAN?**
`Tunnel-Type` = VLAN (13), `Tunnel-Medium-Type` = IEEE-802 (6) and `Tunnel-Private-Group-Id` = the VLAN ID.

**Q8. A user authenticates but gets no IP. First checks?**
Whether the assigned VLAN exists and is trunked to the AP, whether DHCP is available on it, and whether the attribute is what the AP expects.

**Q9. What is RADIUS change of authorisation?**
RFC 5176: the server sends a Disconnect-Request (40) or CoA-Request (43) to the AP on UDP 3799, identifying the session by attributes such as `Calling-Station-Id`; the AP answers ACK or NAK.

**Q10. How would you disconnect a compromised device now?**
Send a Disconnect-Request for its session, disable or revoke its credential so it cannot return, and confirm the port went unauthorised.

**Q11. Everyone suddenly cannot connect to the corporate SSID at 09:00. First suspect?**
An expired RADIUS server certificate (or CA). Check days left, then the client logs for certificate errors.

**Q12. What does RFC 9190 change for EAP-TLS?**
TLS 1.3: mandatory identity privacy, encrypted certificates, tickets for resumption with forward secrecy, mandatory revocation checking, exporter-based key derivation.

**Q13. How does a client roam without a full EAP exchange?**
PMK caching for a returning AP, and OKC or 802.11r fast transition so a new AP can accept the client without asking the server.

**Q14. What does WPA3-Enterprise change?**
PMF is mandatory, weaker options are removed, and an optional 192-bit mode uses stronger suites. The 802.1X and EAP structure stays.

**Q15. What is WPA3 transition mode and why is it a risk?**
WPA2 and WPA3 on one SSID. The network is only as strong as the weakest allowed mode, and PMF is optional, so downgrade and deauthentication are possible.

**Q16. How do you retire transition mode?**
Inventory legacy clients, move them to a separate SSID or VLAN, move the rest to WPA3-only with PMF required, then set a date.

**Q17. What is PMF and what does it stop?**
Protected management frames (802.11w) protect deauthentication and disassociation frames, which stops forged disconnects. It is required for WPA3.

**Q18. KRACK in two sentences.**
A flaw in the 4-way handshake handling let an attacker replay a handshake message and cause a key reinstall and nonce reset. It was fixed in clients and APs by patches.

**Q19. What is a WIPS and what are its limits?**
Sensors classify nearby devices as authorised, neighbour or rogue and alert or contain. Limits are neighbour false positives, legal limits on containment and the need for wired-side correlation.

**Q20. Why is the RADIUS shared secret important?**
It protects the key attributes and authenticates DAS messages; with MD5-based RADIUS it must be long and random, and the path should be IPsec or RADSEC if untrusted.

**Q21. What was Kr00k, and why is it a firmware lesson rather than a protocol one?**
On vulnerable chips the key was zeroed at disassociation while frames were still queued, so those frames left encrypted with an all-zero key. The 802.11 standard was not at fault: the state machine in the chip released the key before draining its queue. Fix by firmware; it leaked a few frames per disassociation, not the key itself.

---

## 15. Scenarios and design questions

**S1. "Design authentication for 5,000 employees and a guest network."**
*Where to practise:* the lab here, plus the `hostapd` and `wpa_supplicant` documentation.
*Approach:* EAP-TLS for managed devices with MDM-issued certificates, a separate path for unmanaged devices, dynamic VLAN or roles, guest on its own SSID with isolation, redundant RADIUS, certificate monitoring.

**S2. "All clients fail at once."**
*Where to practise:* use `certs.py` on a short-lived test certificate and watch the supplicant's logs.
*Approach:* check certificate expiry first, then the server logs for rejects, then the client errors; roll back or renew with the same name and CA.

**S3. "Users on the corporate SSID get no IP after the VLAN project."**
*Where to practise:* the Access-Accept attributes in the lab output.
*Approach:* verify the attribute values, the AP uplink trunk, DHCP scope and relay for the VLAN.

**S4. "A device is reported stolen; cut it off."**
*Where to practise:* the Disconnect-Request in section 9.
*Approach:* disconnect the session, revoke the certificate or disable the account, confirm via logs, and check CRL or OCSP behaviour.

**S5. "Plan the move from WPA2 to WPA3."**
*Where to practise:* inventory with the AP's association tables, then test PMF behaviour on a lab SSID.
*Approach:* inventory, test, separate legacy, WPA3-only with PMF required, a retirement date, monitoring.

**S6. "Security asks how you would detect a rogue AP."**
*Where to practise:* the AP's own scan results and wired-side tables, read as a WIPS would.
*Approach:* classify neighbours, correlate with the wired network, decide the response (alert or contain), and mention legal and false-positive limits.

**S7. "Roaming between floors takes a second and calls drop."**
*Where to practise:* compare association and handshake timing with and without caching, in WF 16's troubleshooting scenarios.
*Approach:* check PMK caching, OKC or 802.11r support, RADIUS latency, session timeout and client behaviour.

---

## 16. Strong answers (outlines)

**S1.** (1) Roles and methods; (2) EAP-TLS and MDM; (3) unmanaged path; (4) VLAN or roles; (5) RADIUS redundancy; (6) certificate monitoring.
**S2.** (1) Expiry; (2) server and client logs; (3) renew with the same name and CA; (4) add monitoring.
**S3.** (1) Attributes; (2) trunk; (3) DHCP; (4) client renew.
**S4.** (1) Disconnect; (2) revoke; (3) verify; (4) review CRL or OCSP.
**S5.** (1) Inventory; (2) test; (3) separate legacy; (4) PMF required; (5) retire.
**S6.** (1) Classify; (2) wired correlation; (3) response; (4) limits.
**S7.** (1) Caching; (2) fast transition; (3) RADIUS latency; (4) timeouts.

---

## 17. Cheat sheet and sources

| Topic | Say this |
|---|---|
| Roles | Supplicant, authenticator (relay), server |
| Links | EAPOL on the radio link, RADIUS (UDP 1812) to the server |
| Keys | MSK in Access-Accept, PMK on the AP, 4-way handshake |
| EAP-TLS | Mutual certificates, no password |
| PEAP | Password in a tunnel: the client must validate the server |
| The control | Pin the CA and server name, push by MDM |
| VLAN | Tunnel-Type 13, Medium-Type 6, Private-Group-Id |
| CoA | RFC 5176, UDP 3799, Disconnect (40), CoA (43) |
| Outage | Expired RADIUS certificate |
| WPA3 | PMF required; transition mode is as weak as its weakest mode |

**Run fresh in this VM** (`hostapd` and `wpa_supplicant` 2.10, `openssl` 3.0.13, `tshark`, Python 3): EAP-TLS login over the wired 802.1X driver, with a separate `hostapd` RADIUS server; the EAP packet sequence and the RADIUS exchange captured with `tshark` (6 requests, 5 challenges, 1 accept); the Access-Accept VLAN attributes; PEAP-MSCHAPv2 with the right CA and with the wrong CA (rejected before inner authentication); a Disconnect-Request answered by a Disconnect-ACK; and the certificate checks. The output shown comes from those runs.

**Fetched and read** (check the pages before quoting): RFC 9190 (EAP-TLS with TLS 1.3: identity privacy, tickets, revocation checking, exporter-based key derivation); RFC 5176 (message codes 40 to 45, UDP 3799, MD5-based request authentication, session-identifying attributes); a web search result list on WPA3 transition-mode downgrade (titles only, none read in full).

**From search results, read in summary only** (check before quoting): Kr00k, CVE-2019-15126, from ESET's white paper and pages and press coverage (all-zero key used for frames left in the transmit buffer after disassociation, Broadcom and Cypress FullMac chips, patched by the chip and device makers, related bugs found later in other vendors' chips).

**From memory** (check before quoting): EAP-FAST and EAP-TTLS details; RADSEC; PMK caching, OKC and 802.11r behaviour; the WPA3-Enterprise 192-bit suite list; the `hostapd` WPA3 fragment; the attack summaries for KRACK, FragAttacks and Dragonblood (conceptual, with no technical detail beyond that); SCEP and EST; WIPS classification terms.

**Not run, and why:** the VM has no wireless interface and no `mac80211_hwsim`, so no 802.11 association, 4-way handshake, PMF, roaming or WPA3 mode was exercised: the lab used the wired 802.1X driver, which shares the EAP and RADIUS parts and nothing else. No commercial RADIUS server, directory, MDM or WIPS was used. No attack was run or built. The attack section is descriptive and defensive only.

Earlier and later: [WF 04](04_wifi_security.md), [WF 05](05_wifi_roaming_and_radio_management.md), [WF 15](15_wifi_multicast_privacy_onboarding_and_interworking.md), [WF 16](16_wifi_interview_bank_and_troubleshooting.md), [NET 09](../09_network_security_firewalls_ips_dpi.md) and [NET 25](../25_wan_and_service_provider_networking.md); the [networking plan](../00_plan.md) lists what comes next.
