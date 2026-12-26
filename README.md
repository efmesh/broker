# efmesh-broker (local test)

Part of EF Mesh (overview of all repos: `docs/HANDOVER.md` in efmesh-deploy). This repo is configuration and
tests only: mosquitto (logins, ACL, TLS listeners), haproxy (the 443 SNI fallback for camps) and the host
nftables ruleset. efmesh-stack runs it locally and efmesh-deploy installs it on the server; neither changes it.
License: GPL-3.0-or-later (`LICENSE`). Copyright (C) 2026 EF Mesh contributors.

**Tests need Docker** (`sh test/acl_run.sh`, `sh test/nft_test.sh`, `sh test/nft_published_test.sh`,
`sh test/cgnat_test.sh`, `sh test/sni443_test.sh`; details in the sections below). They read the plain test
passwords from the git-ignored `test/.<login>.pw` files (`efgw`, `ingest`, `sonoran`, `observer`, `camp`) and
the test certificate's key from the git-ignored `certs/server.key`, so a fresh clone must make its own first:
a random password per file, then fresh hashes with `mosquitto_passwd` in `config/passwd` (efgw, ingest,
sonoran), `config/passwd-camp` (camp-sherwood) and `test/passwd-observer` (observer), and a self-signed
certificate `certs/server.crt` + `certs/server.key` for `mqtt.local.test`, `camp-mqtt.local.test`, `localhost`
and `127.0.0.1`. The committed test certificate expires 2028-03-20; remake it with `sh test/make-cert.sh` (OpenSSL 3, named-curve P-256).
mosquitto config for EF Mesh: gateways (`efgw`) may only publish to `msh/EF/2/e/{MediumFast,forest-chat,Weather}/+`;
no subscribe, no PKI, no map/json, no other roots; `ingest` reads those 3 plus the trusted `msh/EFT/...` copies,
and is the ONLY login that writes the sanitized feed `msh/EFS/2/e/{3 channels}/+`; `sonoran` reads ONLY `msh/EFS`.
Gateway topics are NOT bound to client id: phone apps proxy as "Meshtastic{Apple,Android}MqttProxy-!node-<uuid>";
TLS listeners only; no notice logs (they record IP + node id).
Open: firmware behaviour when its own SUBSCRIBE is refused (bench with a real gateway; F4/PLAN 16).

## Ports and logins
| Port (TLS) | Logins (password file) | May write | Firewall |
|---|---|---|---|
| 8883 public | `efgw` (published in every gateway config), `ingest`, `sonoran` (`config/passwd`) | efgw: `msh/EF/2/e/{3 channels}/+`; ingest: `msh/EFS/2/e/{3 channels}/+`; sonoran: nothing | strict, ban sets `ban4`/`ban6` |
| 8884 trusted camps | `camp-*`, one per camp, never published (`config/passwd-camp`) | `msh/EFT/2/e/{3 channels}/+` | looser, own ban sets `camp_ban4`/`camp_ban6` |
| 443 -> 8885 camp fallback | `camp-*` (`config/passwd-camp`), only with SNI `camp-mqtt.<domain>` | same as 8884 | wide, no bans; per-source limits in haproxy |

443 is shared with the web site through an SNI router; 8885 is internal only (see "Port-443 fallback" below).

- Why two ports (efmesh-sim REPORT.md section 5): behind Starlink or carrier CGNAT up to 30 honest camp gateways share
  ONE public IPv4. The old 8883 limits (20 concurrent) locked out gateways 21-30, and any stranger behind the
  same shared address could earn a 1 h ban for every camp on it. Camps now use 8884 with their own limits and bans.
- Separation is by login list: `per_listener_settings true`, each listener has its own `password_file`
  (both use the same `config/acl`). efgw/ingest are refused on 8884; **camp logins are refused on 8883** (my call:
  keeps camp traffic out of the public port's shared ban and makes "camp" mean "came in on 8884"). If a site's
  network blocks 8884, that one camp can be allowed on 8883 by copying its line from `passwd-camp` into
  `passwd` (it then shares the public limits). Topics are one shared space, so `ingest` on 8883 sees 8884 traffic.
- mosquitto 2.1 logs "per_listener_settings is deprecated (removed in 3.0)" at start. It is still the only stock
  way to scope logins per listener: auth plugins under a listener without it are global (tested on 2.1.4:
  efgw then got in on 8884). Revisit before mosquitto 3.
- Add a camp (on the server): a `user camp-<name>` block in the deployed ACL with three
  `topic write msh/EFT/2/e/<channel>/!<id>` lines per gateway node id of that camp, +
  `mosquitto_passwd passwd-camp camp-<name>`. Revoke: delete its line from `passwd-camp`. Camp blocks are
  deployment data, not template: `config/acl` ships NONE (the example `camp-sherwood` block moved to the test ACL,
  2026-12-22), so no server ever carries an example login.
- **Sanitized feed for Sonoran (`msh/EFS`)**: efmesh-ingest (`--sanitize-root EFS`) republishes accepted packets
  there (coarse positions, stripped NodeInfo, daily pseudonyms, decoded, opted-out nodes dropped). Only `ingest`
  may write it; `efgw` (`msh/EF`) and camps (`msh/EFT`) can't, so never add `msh/#` or `msh/+/...` write
  patterns. The `sonoran` login reads ONLY `msh/EFS` (no raw `msh/EF`/`msh/EFT`, no write, no PKI/squad/map/json)
  and logs in on 8883 only. Matches efmesh-stack's `config/broker/acl.stack` overlay and its `make verify`
  section 3; `acl_test.sh` checks the same cases (below).
- **Each camp login is bound to its own gateway node ids** (review 2026-12-22 M3): the last topic level is the
  gateway id that ingest trusts, so a leaked camp login can no longer post as another camp's (or a stage's)
  gateway. Camp gateways are known nodes, not phone proxies, so binding is possible here (the public `efgw`
  login can't be bound, see `config/acl`). Topic ACLs can't be bound to the MQTT client id instead, because
  firmware client ids are not under our control.
  - Residual risk: a leaked camp login can still forge packets from invented node ids under ITS OWN gateway id,
    which can push that one camp's stage towards Busy and skew its RF numbers. Ingest's per-gateway rate cap
    bounds the volume. Limit it further by: one login per camp, rotating that camp's password (and its ACL
    ids) whenever its node changes hands, and camp gateways on the EF build with broker TLS verification on
    (`USERPREFS_EF_MQTT_VERIFY_TLS`), because stock firmware does not verify the broker certificate and a
    hostile network can collect the login (see the firmware note under "Port-443 fallback").
  - Tests: `test/testacl.sh` builds the test ACL from `config/acl` plus the test-only `camp-sherwood` login bound
    to `!ca000001` and the suites' fake gateway ids; `acl_test.sh` checks that `camp-sherwood` is refused on another gateway's id (`!ca0000ff`) and on a
    public gateway's id, on every channel.

**Passwords (review L7).** `config/passwd` and `config/passwd-camp` hold TEST hashes only (efgw, ingest,
sonoran, camp-sherwood; plain test passwords in the gitignored `test/.<login>.pw`): production must create fresh passwords with `mosquitto_passwd` on the server and never reuse
these. The test-only `observer` login (reads `msh/#`) is not in `config/passwd`; tests add it from
`test/passwd-observer` (`mk_test_passwd` in `test/testacl.sh`). After the first start on the VPS, read
mosquitto's `warning` lines once and confirm they carry no client ids or addresses worth keeping.

Test: `sh test/acl_run.sh` (starts the broker, runs `test/acl_test.sh` in a client container, removes both).
Shared Mac: every suite waits for 1-min load < 12 before each container start and gives every container an explicit
`--memory` (each suite's total under 450 MB: acl 112, nft 336, nft_published 440, cgnat 336, sni443 432).
Verified 2026-12-22: 54/54 after the msh/EFS + sonoran cases (efgw and a camp refused on msh/EFS with 135, ingest allowed, sonoran refused on msh/EF, msh/EFT and every write, sonoran receives msh/EFS as the positive control, sonoran refused on 8884). Earlier: 27/27 (after M3 binding), positive control first; covers the 8883/8884 login separation, camp writes only to
`msh/EFT`, efgw cannot write `msh/EFT`, neither login can read, anonymous and wrong passwords refused on both ports.
`sh test/acl_run.sh flood_test.sh` runs the broker flood measurement (no pass/fail).

## Host firewall in front of the broker (`deploy/nftables-efmesh.nft`)
mosquitto has no per-client rate limit, and the `efgw` login is public, so the VPS polices TCP 8883 and 8884 per
source IP with nftables (table `inet efmesh`, hook prerouting -150: works whether mosquitto runs natively or in
Docker with published ports). Only TCP 8883/8884/443 are matched; everything else, SSH included, is untouched (policy
accept). Each port has its own meters, counters and ban sets: a ban on one port never blocks the other.
Numbers are efmesh-sim's (REPORT.md section 5, `run_cgnat.py` PUBLIC_8883 / TRUSTED_8884); the TUNE table at the
top of the file lists them, each rule line carries `# TUNE <NAME>`:

| Limit (per source IP, v6 per /64) | 8883 public | 8884 camps | over it |
|---|---|---|---|
| concurrent connections | 48 | 64 | SYN dropped, no ban; checked first, so capped SYN retries can't earn a rate ban |
| new connections | 30/min, burst 60 | 60/min, burst 128 | **ban 1 h** |
| established bytes | 256,000 B/s, burst 1,024,000 | 512,000 B/s, burst 2,048,000 | excess dropped (throttle) |
| established packets | 1,000/s, burst 2,000 | 2,000/s, burst 4,000 | excess dropped (throttle) |
| throttle drops | 120/min, burst 400 | 600/min, burst 2,000 | flood: **ban 1 h** |

443 (web + camp fallback) has its own meters and **no ban sets**; see the TUNE table in "Port-443 fallback".

Log lines (max 6/min per reason, burst 3): `efmesh-ban-connrate`, `efmesh-ban-flood`, `efmesh-conncap` and the
`efmesh-camp-*` versions for 8884. Note: one policed TCP connection backs off below the byte cap and does not
reach the 400-drop flood ban (measured: 92 drops in 40 s); it stays throttled. Floods over several connections
are banned within seconds.

Install on the VPS (Ubuntu 24.04, as root):
```
apt-get install -y nftables
install -m 0644 deploy/nftables-efmesh.nft /etc/nftables.d/efmesh.nft   # mkdir -p /etc/nftables.d first
nft -c -f /etc/nftables.d/efmesh.nft && nft -f /etc/nftables.d/efmesh.nft   # check, then load
echo 'include "/etc/nftables.d/*.nft"' >> /etc/nftables.conf               # once: persist across reboots
systemctl enable --now nftables                                             # loads /etc/nftables.conf at boot
nft list table inet efmesh                                                  # verify
```
Ubuntu's default `/etc/nftables.conf` starts with `flush ruleset`; that is fine (it runs at boot, before
Docker/ufw add theirs), but never run `systemctl reload nftables` on a box where Docker or ufw manage rules,
because that flush wipes theirs: reload only this table with `nft -f /etc/nftables.d/efmesh.nft`.
Remove: `nft delete table inet efmesh`.

Operate:
```
nft list set inet efmesh ban4                                  # who is banned on 8883, with time left
nft list set inet efmesh camp_ban4                             # ... on 8884 (separate list)
nft delete element inet efmesh ban4 '{ 203.0.113.7 }'          # unban one IPv4
nft delete element inet efmesh ban6 '{ 2001:db8:1:2:: }'       # unban one IPv6 /64 (give the /64 base)
nft delete element inet efmesh camp_ban4 '{ 203.0.113.7 }'     # unban one IPv4 on 8884
nft flush set inet efmesh ban4                                 # unban everyone (8883; camp_ban4 for 8884)
nft add element inet efmesh trusted4 '{ 198.51.100.10 }'       # never limit, either port (ops/ingest); persist it in the file
nft list counters table inet efmesh                            # drops per limit; log_* = log lines actually emitted
journalctl -k | grep efmesh-                                   # rate-limited log lines
```
Reloading the file resets the meters and empties the ban list (the table is recreated). Runtime unbans/trusted
additions are not persisted; put permanent ones in the file.

Test: `sh test/nft_test.sh`, `sh test/nft_published_test.sh`, `sh test/cgnat_test.sh` (Docker; broker + an nftables
container in the broker's (or dind "VPS") network namespace + client containers on a private network, all removed
afterwards; each starts with positive controls and waits for 1-min load < 12).
Verified 2026-12-22 (Colima VM, Ubuntu 6.8 kernel, nft 1.1.3, mosquitto 2.1.4):
- `test/nft_test.sh` 17/17 (8883): cap 48/50 held, rate refusal after 61 connections (burst 60 + refill), in ban4;
  byte cap: 6,095,240 B passed in a 20 s window (limit rate*20 + bucket = 6,400,000; one policed window can carry a
  refilled bucket, so a short sample reads above 256,000 B/s); 10-connection flood banned in ~2 s, other IP 30/30.
- `test/cgnat_test.sh` 19/19: 30 camp gateways behind ONE address all connect to 8884 and all publish (no conncap,
  throttle or ban hits). A 10-connection public flood from that same address on 8883 is banned (ban4) in ~1 s; the
  address is NOT in camp_ban4, all 30 camp connections stay up and all 30 keep publishing, a new camp connection
  is accepted, and 8883 refuses the address. Reverse: an 8884 connect loop lands in camp_ban4 only; that address
  still publishes on 8883.
- `test/nft_published_test.sh` 25/25: the VPS shape. docker:dind plays the VPS, mosquitto runs inside it with
  `-p 8883:8883 -p 8884:8884`, and the ruleset is loaded into the dind netns. Probe counters show the prerouting
  -150 hook sees v4 packets with the VPS address as destination (pre-DNAT: 15 pkts) and none with the container
  address (post-DNAT: 0), so no DOCKER-USER/forward variant is needed. Published v6 (docker-proxy, INPUT path) is
  policed too; camp login reaches published 8884 over v4 and v6. v4: cap 48/50, rate ban after 61, flood ban ~1 s,
  other IP 15/15. v6 (fd00:ef::/64): rate ban after 61 lands in ban6 as the /64, flood ban ~1 s, v4 client 15/15.
  Log cap: 60 s SYN storm hit conncap 2,147 times -> 8 log lines (log_conncap; limit 9). nft `log` output itself
  is not visible from a non-init netns, so the counters stand in.
- Not proven: real kernel log text on the VPS (check `journalctl -k | grep efmesh-` once deployed), a real
  Starlink/carrier CGNAT path (the "shared address" here is one container; the sim's flapping phones, outages and
  stale conntrack entries are not reproduced), whether guest/carrier networks pass 8884 (test from a dish and two
  US carriers before the event), a public v6 /64 shared by unrelated users, Docker's nftables firewall backend
  (tested: iptables-nft, Docker 29), the 8884 byte/packet/flood-ban path (only its connect-rate ban was exercised),
  and 30 distinct camp logins (the test uses one camp login with 30 client ids; the firewall keys on address only).

## Port-443 fallback for camps (SNI router, `config/haproxy.cfg`)
Some hotel, event and cell networks pass only 80 and 443, so a camp gateway on 8884 can be blocked. Meshtastic
firmware's MQTT client is PubSubClient over raw TCP or TLS, with no WebSocket support, so a WebSocket listener
would only help browsers (not added). The fallback is **raw MQTT over TLS on 443, routed by SNI hostname**:

```
gateway --TLS, SNI camp-mqtt.<domain>--> :443 haproxy (TCP mode, passthrough) --> mosquitto :8885 (camp logins, ACL)
browser --TLS, any other SNI / none-----> :443 haproxy -------------------------> site :8443 (own cert; PROXY v2)
```
- haproxy never decrypts. mosquitto terminates TLS on 8885 with the broker cert and checks the camp login against
  `passwd-camp` with the same ACL as 8884: `efgw`, `ingest`, anonymous and wrong passwords are refused there. Any
  other SNI, no SNI, or no TLS at all (after a 5 s wait for a ClientHello) goes to the site.
- Why haproxy, not nginx stream + `ssl_preread`: both route on SNI without decrypting, but haproxy can apply
  per-source limits to just the camp route (a stick table tracked only when the SNI is the camp hostname). nginx
  stream `limit_conn` applies to the whole listening server, web and camp alike.
- Why a separate 8885 and not 8884: every 443 connection reaches mosquitto from haproxy's address, so behind
  8884's per-IP nftables rules all 443 camps would count as one source (64 connections in total, one ban for all).
  8885 has no per-IP limits, so it is **never reachable from outside**, by two independent layers:
  - `config/mosquitto.conf` binds it to loopback: `listener 8885 127.0.0.1`. haproxy reaches it on the same host
    (native), or from inside mosquitto's network namespace (Docker: run haproxy with
    `network_mode: service:<mosquitto>`; never publish 8885).
  - `deploy/nftables-efmesh.nft` drops TCP 8885 arriving on any interface but `lo` (counter `internal_drop`),
    so a changed bind or a published Docker port still exposes nothing.
  The per-source limits for this route are in haproxy, which sees the real address.
- Settings come from the environment (defaults in `config/haproxy.cfg`): `CAMP_SNI` (`camp-mqtt.efmesh.com`),
  `MQTT_CAMP_ADDR` (`127.0.0.1:8885`), `SITE_ADDR` (`127.0.0.1:8443`). The site placeholder is `config/site/`
  (nginx on 8443, `proxy_protocol`, its own cert). haproxy logs warnings only, no per-connection lines (mosquitto
  doesn't log addresses either).
- Certificates: mosquitto's cert must carry `camp-mqtt.<domain>` as a SAN (the test cert now has
  `camp-mqtt.local.test` next to `mqtt.local.test`); the site uses its own cert for `<domain>`/`www.<domain>`.
  Before deploying: DNS A/AAAA for `camp-mqtt.<domain>` to the VPS (not done here).

**Camp gateway settings for the fallback** (MQTT module): address `camp-mqtt.efmesh.com:443`, TLS enabled,
username `camp-<name>`, its password, root `msh/EFT`. The `:443` is required: with TLS on, the firmware defaults to
8883 and only a `host:port` address overrides it (`PubSubConfig`, `src/mqtt/MQTT.cpp` ~282-288). Use the hostname,
never an IP: the hostname is what selects the camp route (an IP sends the gateway to the web site).

**443 limits and the trade-off.** nftables cannot see SNI, so it cannot treat the camp hostname differently from
browsers, and one address on 443 may be a whole event/hotel/carrier NAT. So 443 gets wide limits that never ban;
the camp hostname is limited per source in haproxy; and the real control for camps is the per-camp login.

| Limit (per source IP, v6 per /64) | where | value | over it |
|---|---|---|---|
| concurrent connections, all 443 (`WEB_MAX_CONN_PER_IP`) | nftables | 1,024 | SYN dropped, no ban |
| new connections, all 443 (`WEB_NEWCONN_*`) | nftables | 1,200/min, burst 1,200 | SYN dropped, no ban |
| inbound bytes, all 443 (`WEB_BYTES_*`) | nftables | 4,000,000 B/s, burst 16,000,000 | throttle (downloads not limited) |
| inbound packets, all 443 (`WEB_PKTS_*`) | nftables | 8,000/s, burst 16,000 | throttle |
| concurrent camp connections (`SNI443_CAMP_MAX_CONN`) | haproxy `st_camp` | 64 (as 8884) | closed before mosquitto, no ban |
| new camp connections (`SNI443_CAMP_CONN_PER_MIN`) | haproxy `st_camp` | 128 per 60 s window | closed, no ban |
| all connections on 443 | haproxy | 10,000 (frontend), 20,000 (process) | queued by the kernel |

Trade-off: 443 has no ban, so a flood from one address is only capped (1,024 connections, 20 new/s), never shut
out, and the camp route only rejects while a source is over its limit. A stolen camp login can be used from
anywhere on 443 just as on 8884: revoke it in `passwd-camp`. Log prefix `efmesh-web-conncap`; counters
`web_conncap_drop`, `web_connrate_drop`, `web_throttle_drop`; haproxy table: `echo 'show table st_camp' | socat
stdio <stats socket>` (no stats socket is configured by default).

**Firmware TLS client (source reading of `~/code/efmesh-firmware`, no hardware):**
- ESP32 sends SNI. `MQTT.h` uses `WiFiClientSecure` (arduino-esp32 3.3.12 `NetworkClientSecure`). The hostname goes
  PubSubClient `connect(domain, port)` -> `NetworkClientSecure::connect(host, port)` -> `start_ssl_client(..., host,
  ...)` -> `mbedtls_ssl_set_hostname(host)` (`ssl_client.cpp` ~309), which mbedTLS sends as SNI. `parseHostAndPort`
  cuts `:443` off by writing a NUL, and `c_str()` is what is passed, so the SNI is the bare hostname. With an IP as
  address the SNI would be the IP text, which routes to the site.
- nRF52 (and anything without WiFi): no TLS MQTT. `MQTT_SUPPORTS_TLS` is defined only when `HAS_WIFI` and
  `<WiFiClientSecure.h>` exist; nRF52 has `HAS_WIFI 0`, its Ethernet variants (e.g. RAK4631 + RAK13800) use plain
  `EthernetClient`, and `isValidConfig` rejects `tls_enabled` ("unsupported on this node"). Those can only reach a
  TLS broker through the phone client proxy. RP2040/RP2350 Pico W have `HAS_WIFI 1`, so TLS depends on arduino-pico's
  `WiFiClientSecure` (BearSSL), whose framework is not installed here: unverified. Linux native: no
  `WiFiClientSecure` in its libdeps, so no TLS.
- **Security note: gateways do not verify the broker certificate.** `MQTT::reconnect` calls
  `mqttClientTLS.setInsecure()` (~line 551), which sets `MBEDTLS_SSL_VERIFY_NONE` (`ssl_client.cpp` ~203): no chain
  and no hostname check. TLS still hides traffic from passive sniffing, but anyone who can intercept the network
  (a hostile hotel/event Wi-Fi, exactly where 443 is used) can pose as the broker and collect the camp login.
  Mitigations: one revocable login per camp, data is advisory; a real fix needs a firmware change (CA pin or
  `setCACertBundle`), not done here.

Test: `sh test/sni443_test.sh` (Docker: mosquitto, haproxy:3.2-alpine in mosquitto's netns (the VPS shape),
nginx:alpine site with a throwaway cert made by the test, nftables in that same netns, clients; all removed
afterwards; waits for load < 12 before each container start). Since 2026-12-22 (review M4) it also checks that a
camp login straight to the broker's address:8885 does not connect (loopback bind), and that with a decoy listener
on the broker's own address:8885 (reachable before nftables, as a control) the firewall drops 8885 from outside
while haproxy's loopback path still works: 27/27. Verified 2026-12-22, 24/24, positive control first: a camp login through SNI
`camp-mqtt.local.test:443`, with the broker cert verified by hostname, publishes to `msh/EFT/...` and the `ingest`
subscriber on 8883 receives it (all 3 channels; `msh/EF` and PKI refused); `efgw`, `ingest`, anonymous and a wrong
camp password are refused there; a camp publish with SNI `other.local.test`, `local.test` or an IP reaches no
broker; other SNI, no SNI and plain HTTP reach the site; GET `https://local.test/` and `www` return the page with
the site cert verified; 30 camp gateways behind one address hold 30 connections on 443 and all 30 publish, with the
443 nftables rules loaded and 0 drops; 70 camp connections from another address: haproxy keeps 64 up, 64 publish,
the first address's 30 stay up, and the site keeps serving (the 6 refused clients keep retrying and stay
refused). Run twice, 24/24 both. Existing suites re-run with the 8885 listener and 443 rules in place: acl 23/23,
nft 17/17, published 25/25, cgnat 19/19.
Not proven: real gateways on 443 (no hardware), real hotel/event/carrier networks, nRF52 via phone proxy, DNS and
ACME certs for the real domain, the nftables 443 caps themselves (only "honest traffic is not dropped" was
measured), haproxy's per-minute camp limit (only the concurrency cap was exercised), and IPv6 on 443.

