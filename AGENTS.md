# AGENTS.md: efmesh-broker (MQTT broker, 443 router and firewall config)

For people and AI agents. Contributing rules for every EF Mesh repo: `CONTRIBUTING.md` in the `efmesh/.github`
repo. Overview of all repos: `docs/HANDOVER.md` in efmesh-deploy.

## What this repo is

Configuration and tests only: mosquitto (`config/mosquitto.conf`, `config/acl`, password files), haproxy
(`config/haproxy.cfg`, the port-443 SNI fallback for camps) and the host nftables ruleset
(`deploy/nftables-efmesh.nft`, per-IP limits and ban sets). No application code.

## How it fits

Gateways (phones through the app, Wi-Fi nodes) publish here with the shared write-only `efgw` login on 8883;
trusted camps use their own `camp-*` logins on 8884 (or 443 with SNI `camp-mqtt.<domain>`). `efmesh-ingest`
reads, cleans and republishes a sanitized feed on `msh/EFS`, the only root Sonoran's read-only login sees.
`efmesh-stack` runs this config unchanged locally; `efmesh-deploy` installs it on the server.
`config/acl` is the single source of every topic rule.

## Commands (Docker; each suite stays under 450 MB of containers)

```sh
sh test/acl_run.sh            # verified 2026-12-30: "summary: 54 pass, 0 fail"
sh test/acl_run.sh flood_test.sh
sh test/nft_test.sh           # per-IP limits on 8883 (needs an nftables container)
sh test/nft_published_test.sh
sh test/cgnat_test.sh         # many camps behind one shared IPv4
sh test/sni443_test.sh        # the 443 camp fallback through haproxy
sh test/make-cert.sh          # remake the self-signed test certificate (OpenSSL 3, P-256)
```

Only `acl_run.sh` was rerun for this file. A fresh clone first makes its own git-ignored test passwords
(`test/.<login>.pw`) and test certificate key: README, first paragraph.

## Rules that must not break

- `efgw` may write **only** `msh/EF/2/e/{MediumFast,forest-chat,Weather}/+`: no subscribe, no PKI, no map or
  json topics, no other roots. Squad channels and DMs have no topic here, by design.
- Only `ingest` writes `msh/EFS`; `sonoran` reads only `msh/EFS` and writes nothing. Never add `msh/#` or
  `msh/+/...` write patterns.
- Camp blocks are deployment data: `config/acl` ships none (the test camp lives in the test ACL).
- TLS listeners only; no notice logs (they would record IP + node id).
- Committed hashes are **test** logins; production logins are made on the server (`efmesh-deploy`
  `sbin/efmesh-logins`) and `efmesh-guard` refuses test logins. Never commit a real password or key.
- A rule change needs a matching case in `test/acl_test.sh` (and efmesh-stack `make verify` section 3).

## Where to start reading

1. `README.md` ("Ports and logins", then each test section).
2. `config/acl`, `config/mosquitto.conf`, `config/haproxy.cfg`, `deploy/nftables-efmesh.nft`.
3. `test/acl_test.sh` (what is allowed and refused, case by case).
4. Why two ports and the limits: efmesh-sim `REPORT.md` section 5.
