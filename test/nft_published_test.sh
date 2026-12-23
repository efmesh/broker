#!/bin/sh
# deploy/nftables-efmesh.nft on the VPS-shaped path: mosquitto in Docker with PUBLISHED ports (-p 8883:8883 -p 8884:8884),
# reached over IPv4 (Docker DNAT) and IPv6 (docker-proxy), plus the log-rate cap. Runs on the Docker host
# (macOS + Colima). Private network efmpub-net (v4 + fd00:ef::/64); everything is removed on exit.
#
#   efmpub-host   docker:dind = the "VPS". Inside it: `docker run -p 8883:8883 eclipse-mosquitto:2` (repo config)
#   efmpub-fw     alpine+nftables sharing efmpub-host's netns: loads the ruleset into the "VPS" netns
#   efmpub-obs    observer subscriber (v4), counts what the broker accepted
#   efmpub-gw     normal gateway (v4): positive control and the "other IP"
#   efmpub-cap / -rate / -flood   v4 abusers;  efmpub-v6   v6 client (normal, then rate abuser, then flood)
#
# Usage: sh test/nft_published_test.sh      (exit 0 = all checks passed). Takes ~4 min.
set -u
cd "$(dirname "$0")/.." || exit 2
ROOT=$(pwd)
P=efmpub; NET=$P-net; IMG=efm-nft-tools:1; MOSQ=eclipse-mosquitto:2; H=$P-host
CA="--cafile /certs/server.crt --insecure"
pass=0; fail=0
ok(){ echo "PASS $1"; pass=$((pass+1)); }; bad(){ echo "FAIL $1"; fail=$((fail+1)); }; info(){ echo "INFO $1"; }
waitload(){ i=0; while :; do l=$(sysctl -n vm.loadavg 2>/dev/null | awk '{print int($2)}'); [ -z "$l" ] && return 0
  [ "$l" -lt 12 ] && return 0; i=$((i+1)); [ $i -gt 40 ] && { echo "ABORT: load $l >= 12 for 20 min"; exit 3; }
  echo "load $l >= 12, waiting 30 s"; sleep 30; done; }
drun(){ waitload; docker run "$@"; }
# Shared Mac (Colima VM 1 GiB): every container has an explicit --memory; this suite's total stays under 450 MB.
mem(){ case $1 in cap) echo 64m;; flood) echo 32m;; *) echo 16m;; esac; }   # dind 256 (holds the broker) + fw 24 + 4x16 + 64 + 32 = 440 MB   # wait for 1-min load < 12 before EVERY container start
CS="$H $P-fw $P-obs $P-gw $P-cap $P-rate $P-flood $P-v6"
cleanup(){ docker rm -f -v $CS >/dev/null 2>&1; docker network rm $NET >/dev/null 2>&1; [ -n "$RUN" ] && rm -rf "$RUN"; }
RUN=; cleanup; RUN=$(mktemp -d "$ROOT/.run-nft.XXXXXX") && chmod 755 "$RUN" || exit 2; trap cleanup EXIT INT TERM
RB=$(basename "$RUN")
sed -e 's#^acl_file .*#acl_file /x/acl#' -e 's#^password_file /mosquitto/config/passwd$#password_file /x/passwd#' config/mosquitto.conf > "$RUN/mosquitto.conf"
. test/testacl.sh; mk_test_acl "$RUN/acl"; mk_test_passwd "$RUN/passwd"   # + test-only observer and fake camp ids

waitload
docker image inspect $IMG >/dev/null 2>&1 || printf 'FROM alpine:3.22\nRUN apk add --no-cache nftables\n' | docker build -q -t $IMG - >/dev/null || exit 2
docker network create --ipv6 --subnet fd00:ef::/64 $NET >/dev/null || exit 2
# --memory: the Colima VM is small and shared; an OOM stays inside this container.
drun -d --name $H --privileged --memory 256m --network $NET -e DOCKER_TLS_CERTDIR= -v "$ROOT:/repo:ro" docker:dind >/dev/null || exit 2
i=0; until docker exec $H docker info >/dev/null 2>&1; do i=$((i+1)); [ $i -gt 45 ] && { echo "dind did not start"; exit 2; }; sleep 2; done
docker save $MOSQ | docker exec -i $H docker load -q >/dev/null || exit 2
waitload; docker exec $H docker run -d --name broker -p 8883:8883 -p 8884:8884 -v /repo/config:/mosquitto/config:ro -v /repo/certs:/mosquitto/certs:ro \
  -v /repo/$RB:/x:ro $MOSQ mosquitto -c /x/mosquitto.conf >/dev/null || exit 2
drun -d --name $P-fw --memory 24m --network container:$H --cap-add NET_ADMIN -v "$ROOT/deploy:/deploy:ro" $IMG sleep 1800 >/dev/null || exit 2
for c in obs gw cap rate flood v6; do
  drun -d --name $P-$c --memory $(mem $c) --network $NET -v "$ROOT/test:/t:ro" -v "$ROOT/certs:/certs:ro" $MOSQ sleep 1800 >/dev/null || exit 2
done
ip4(){ docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' $1; }
ip6(){ docker inspect -f '{{range .NetworkSettings.Networks}}{{.GlobalIPv6Address}}{{end}}' $1; }
HV4=$(ip4 $H); HV6=$(ip6 $H); INNER=$(docker exec $H docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' broker)
GWIP=$(ip4 $P-gw); CAPIP=$(ip4 $P-cap); RATEIP=$(ip4 $P-rate); FLOODIP=$(ip4 $P-flood); V6IP=$(ip6 $P-v6)
V6NET=$(echo "$V6IP" | awk -F: '{print $1":"$2"::"}')   # the /64 the ruleset keys v6 sources by (fd00:ef::/64 here)
echo "VPS $HV4 / $HV6 (broker container behind DNAT: $INNER); gw $GWIP cap $CAPIP rate $RATEIP flood $FLOODIP v6 $V6IP"
sleep 1
X(){ c=$1; shift; docker exec $P-$c sh -c "$*"; }
GW='-u efgw -P $(cat /t/.efgw.pw)'
# pub <container> <client-id> <payload> [timeout] [host]
pub(){ X "$1" "timeout ${4:-8} mosquitto_pub -h ${5:-$HV4} -p 8883 $CA $GW -i '$2' -t 'msh/EF/2/e/Weather/$2' -m '$3' -q 1" >/dev/null 2>&1; }
# cpub: same with the camp login on 8884
CAMP='-u camp-sherwood -P $(cat /t/.camp.pw)'
cpub(){ X "$1" "timeout ${4:-8} mosquitto_pub -h ${5:-$HV4} -p 8884 $CA $CAMP -i '$2' -t 'msh/EFT/2/e/Weather/$2' -m '$3' -q 1" >/dev/null 2>&1; }
X obs "nohup mosquitto_sub -h $HV4 -p 8883 $CA -u observer -P \$(cat /t/.observer.pw) -t 'msh/#' > /tmp/obs.log 2>&1 &"
sleep 2
got(){ X obs "grep -c -- '$1' /tmp/obs.log || true" 2>/dev/null; }
b4(){ docker exec $P-fw nft get element inet efmesh ban4 "{ $1 }" >/dev/null 2>&1; }
b6(){ docker exec $P-fw nft get element inet efmesh ban6 "{ $1 }" >/dev/null 2>&1; }
named(){ docker exec $P-fw nft list counter inet efmesh $1 | awk '/packets/{print $2}'; }
# Load the shipped ruleset + test-only probes: which destination address does the prerouting -150 hook see?
load(){ docker exec $P-fw sh -c "nft -f /deploy/nftables-efmesh.nft && nft insert rule inet efmesh broker ip daddr $INNER counter comment postdnat && nft insert rule inet efmesh broker ip daddr $HV4 counter comment prednat && nft insert rule inet efmesh broker ip6 daddr $HV6 counter comment v6host"; }
probe(){ docker exec $P-fw nft list chain inet efmesh broker | awk -v c="\"$1\"" '$0 ~ c {for(i=1;i<=NF;i++) if($i=="packets") print $(i+1)}'; }
X flood "head -c 300 /dev/urandom | tr -dc A-Za-z0-9 | head -c 200 > /tmp/p; awk -v p=\"fl-\$(cat /tmp/p)\" 'BEGIN{while(i++<20000)print p}' > /tmp/lines"
X v6 "head -c 300 /dev/urandom | tr -dc A-Za-z0-9 | head -c 200 > /tmp/p; awk -v p=\"f6-\$(cat /tmp/p)\" 'BEGIN{while(i++<20000)print p}' > /tmp/lines"
# flood <container> <id> <secs> <host>: QoS0 as fast as possible over 10 connections, input repeated for the whole
# window (one policed TCP flow backs off and never reaches the 400-drop ban allowance; see test/nft_test.sh)
flood(){ docker exec -i -e B=$4 -e ID=$2 -e SECS=$3 $P-$1 sh -s >/dev/null 2>&1 <<'EOF'
for k in $(seq 1 10); do ( (while cat /tmp/lines; do :; done) | timeout $SECS mosquitto_pub -h $B -p 8883 --cafile /certs/server.crt --insecure -u efgw -P "$(cat /t/.efgw.pw)" -i $ID-$k -t 'msh/EF/2/e/MediumFast/!f100d000' -l) & done; wait
EOF
}
# connloop <container> <host> <n>: n back-to-back MQTT connections; prints how many succeeded (stops after 4 failures)
connloop(){ X "$1" "s=0; f=0; for i in \$(seq 1 $3); do if timeout 3 mosquitto_pub -h $2 -p 8883 $CA $GW -i r\$i -t 'msh/EF/2/e/Weather/!r' -m rate-\$i -q 1 >/dev/null 2>&1; then s=\$((s+1)); else f=\$((f+1)); [ \$f -ge 4 ] && break; fi; done; echo \$s" 2>/dev/null; }
# gwloop <n> <tag>: the normal v4 gateway publishes once a second
gwloop(){ X gw "for i in \$(seq 1 $1); do timeout 5 mosquitto_pub -h $HV4 -p 8883 $CA $GW -i '!gw000001' -t 'msh/EF/2/e/Weather/!gw000001' -m $2-\$i -q 1 >/dev/null 2>&1; sleep 1; done"; }

echo "== 0. controls, no firewall: published port reachable over v4 (DNAT) and v6 (docker-proxy)"
pub gw '!gw000001' ctl-v4-pre; pub v6 '!gw000006' ctl-v6-pre 8 "$HV6"; sleep 1
[ "$(got ctl-v4-pre)" -ge 1 ] && ok "positive control: v4 gateway -> published 8883 -> observer" || { bad "v4 pipeline broken; nothing below is meaningful"; exit 1; }
[ "$(got ctl-v6-pre)" -ge 1 ] && ok "positive control: v6 gateway -> [$HV6]:8883 -> observer" || bad "v6 pipeline broken (v6 results below meaningless)"

echo "== 1. load ruleset into the VPS netns; does prerouting -150 see the traffic before DNAT?"
waitload
load || { bad "ruleset failed to load"; exit 1; }
pub gw '!gw000001' ctl-v4-post; pub v6 '!gw000006' ctl-v6-post 8 "$HV6"; sleep 1
[ "$(got ctl-v4-post)" -ge 1 ] && ok "normal v4 gateway publishes through the firewall" || bad "normal v4 gateway blocked"
[ "$(got ctl-v6-post)" -ge 1 ] && ok "normal v6 gateway publishes through the firewall" || bad "normal v6 gateway blocked"
cpub gw '!ca000004' ctl-camp-v4; cpub v6 '!ca000006' ctl-camp-v6 8 "$HV6"; sleep 1
[ "$(got ctl-camp-v4)" -ge 1 ] && ok "camp login on published 8884 (v4) publishes through the firewall" || bad "camp on published 8884 (v4) blocked"
[ "$(got ctl-camp-v6)" -ge 1 ] && ok "camp login on published 8884 (v6) publishes through the firewall" || bad "camp on published 8884 (v6) blocked"
a=$(probe prednat); b=$(probe postdnat); c=$(probe v6host)
info "probe counters: daddr=$HV4 (pre-DNAT) $a pkts, daddr=$INNER (post-DNAT) $b pkts, daddr=$HV6 $c pkts"
[ "${a:-0}" -gt 0 ] && [ "${b:-1}" = 0 ] && ok "hook sees v4 traffic BEFORE Docker's DNAT (dst still the VPS address)" || bad "hook is not pre-DNAT"
[ "${c:-0}" -gt 0 ] && ok "hook sees v6 traffic to the published port" || bad "v6 traffic not seen by the hook"

echo "== 2. v4 concurrency cap (48): 50 held connections from one IP to the published port"
docker exec -i -e B=$HV4 $P-cap sh -s > "$RUN/cap" 2>/dev/null <<'EOF'
for i in $(seq 1 50); do (timeout 14 mosquitto_sub -h $B -p 8883 --cafile /certs/server.crt --insecure -u efgw -P "$(cat /t/.efgw.pw)" -i cap$i -t 'nope/#' >/dev/null 2>&1 &); done
for s in 2 3 4; do sleep $s; awk '$3 ~ /:22B3$/ && $4=="01"' /proc/net/tcp | wc -l; done
EOF
n=$(tr '\n' ' ' < "$RUN/cap"); info "established at t=2/5/9 s: $n"; sleep 6
[ "$n" = "48 48 48 " ] && ok "concurrency cap: 48/50 established and held 9 s" || bad "concurrency cap: $n (want 48 48 48)"
b4 $CAPIP && bad "cap IP banned (should only be capped)" || ok "cap IP not banned"

echo "== 3. v4 connection-rate ban (30/min burst 60): 80 back-to-back connections"
s=$(connloop rate $HV4 80 | tr -d ' \n'); info "rate: $s succeeded before refusals"
[ "${s:-0}" -ge 55 ] && [ "${s:-0}" -le 75 ] && ok "rate limit: refused after $s connections" || bad "rate limit: $s succeeded (want ~60)"
b4 $RATEIP && ok "rate offender $RATEIP in ban4" || bad "rate offender not banned"
pub gw '!gw000001' ctl-after-rate; sleep 1
[ "$(got ctl-after-rate)" -ge 1 ] && ok "other v4 IP unaffected by the rate ban" || bad "other IP blocked after rate ban"

echo "== 4. v4 flood (20 s, 10 connections) while the normal gateway publishes 1/s"
waitload
X obs ': > /tmp/obs.log'
gwloop 15 during4 & G=$!
flood flood spam4 20 $HV4 & F=$!
tb=; for t in $(seq 1 20); do sleep 1; [ -z "$tb" ] && b4 $FLOODIP && tb=$t; done; wait $F; wait $G; sleep 2
info "v4 flood: $(got fl-) delivered; banned at ~${tb:-never} s"
[ -n "$tb" ] && ok "v4 flood source banned after ~$tb s" || bad "v4 flood source never banned"
g=$(got during4-); [ "$g" -ge 14 ] && ok "other v4 IP unaffected during flood: $g/15" || bad "other v4 IP affected: $g/15"
info "counters: banned_drop $(named banned_drop) throttle_drop $(named throttle_drop) conncap_drop $(named conncap_drop) ban_connrate $(named ban_connrate) ban_flood $(named ban_flood)"

echo "== 5. IPv6 (sources keyed by /64: every v6 client here shares $V6NET/64)"
waitload
load
pub v6 '!gw000006' ctl-v6-again 8 "$HV6"; sleep 1
[ "$(got ctl-v6-again)" -ge 1 ] && ok "normal v6 gateway OK after reload" || bad "normal v6 gateway blocked"
s=$(connloop v6 "$HV6" 80 | tr -d ' \n'); info "v6 rate: $s succeeded before refusals"
[ "${s:-0}" -ge 55 ] && [ "${s:-0}" -le 75 ] && ok "v6 rate limit: refused after $s connections" || bad "v6 rate limit: $s succeeded (want ~60)"
b6 "$V6NET" && ok "v6 rate offender's /64 ($V6NET) in ban6" || bad "v6 rate offender not in ban6"
pub gw '!gw000001' ctl-v4-during-v6ban; sleep 1
[ "$(got ctl-v4-during-v6ban)" -ge 1 ] && ok "v4 client unaffected by the v6 ban" || bad "v4 client blocked by v6 ban"
load   # clear the /64 ban so the same client can test the flood path
X obs ': > /tmp/obs.log'
gwloop 15 during6 & G=$!
flood v6 spam6 20 "$HV6" & F=$!
tb=; for t in $(seq 1 20); do sleep 1; [ -z "$tb" ] && b6 "$V6NET" && tb=$t; done; wait $F; wait $G; sleep 2
info "v6 flood: $(got f6-) delivered; banned at ~${tb:-never} s; ban_flood $(named ban_flood) throttle_drop $(named throttle_drop)"
[ -n "$tb" ] && ok "v6 flood source /64 banned after ~$tb s" || bad "v6 flood never banned"
g=$(got during6-); [ "$g" -ge 14 ] && ok "v4 client unaffected during v6 flood: $g/15" || bad "v4 client affected during v6 flood: $g/15"

echo "== 6. log-rate cap over 60 s (counters, since nft log output from a non-init netns is not visible)"
# Load: v4 SYN storm from an IP already at the 48-connection cap (conncap path, ~40 SYN/s), a connect loop
# that gets banned (connrate), and a publish flood that gets banned (flood). Each log rule may emit at most
# 3 (burst) + 6/min = 9 lines in 60 s, however many packets hit it.
waitload
load
docker exec -d -e B=$HV4 $P-cap sh -c 'for i in $(seq 1 48); do (timeout 80 mosquitto_sub -h $B -p 8883 --cafile /certs/server.crt --insecure -u efgw -P "$(cat /t/.efgw.pw)" -i hold$i -t nope/# >/dev/null 2>&1 &); done'
sleep 4; h=$(docker exec -i $P-cap sh -s <<'EOF2' | tr -d ' '
awk '$3 ~ /:22B3$/ && $4=="01"' /proc/net/tcp | wc -l
EOF2
)
info "storm IP holds $h connections before the storm"
docker exec -d -e B=$HV4 $P-cap sh -c 'end=$(($(date +%s)+60)); for j in $(seq 1 40); do (while [ $(date +%s) -lt $end ]; do nc -w 1 $B 8883 </dev/null >/dev/null 2>&1; done &); done'
docker exec -d -e B=$HV4 $P-rate sh -c 'end=$(($(date +%s)+60)); for j in $(seq 1 10); do (while [ $(date +%s) -lt $end ]; do nc -w 1 $B 8883 </dev/null >/dev/null 2>&1; done &); done'
flood flood spamlog 60 $HV4 &
F=$!
for t in 20 40 60; do sleep 20; info "t=${t}s log_conncap $(named log_conncap) (conncap_drop $(named conncap_drop)), log_connrate $(named log_connrate), log_flood $(named log_flood) (banned_drop $(named banned_drop))"; done
wait $F; sleep 2
lc=$(named log_conncap); lr=$(named log_connrate); lf=$(named log_flood); cd_=$(named conncap_drop); bd=$(named banned_drop)
[ "$cd_" -ge 1000 ] && ok "conncap rule hit $cd_ times in 60 s" || bad "conncap storm too weak: $cd_ hits (want >=1000)"
[ "$lc" -le 9 ] && [ "$lc" -ge 1 ] && ok "conncap log lines: $lc for $cd_ hits (cap 9 per first minute)" || bad "conncap log lines $lc (want 1..9)"
[ "$bd" -ge 1000 ] && ok "banned_drop $bd in 60 s (silent by design)" || info "banned_drop only $bd"
[ "$lr" -le 9 ] && [ "$lr" -ge 1 ] && ok "connrate log lines: $lr (<= 9)" || bad "connrate log lines $lr (want 1..9)"
[ "$lf" -le 9 ] && [ "$lf" -ge 1 ] && ok "flood log lines: $lf (<= 9)" || bad "flood log lines $lf (want 1..9)"
info "connrate/flood log rules only run on the packet that creates a ban (later packets stop at banned_drop), so their <=9 is structural; conncap is the one hit thousands of times"

echo "summary: $pass pass, $fail fail"; [ $fail -eq 0 ]
